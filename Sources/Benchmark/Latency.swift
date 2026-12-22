@_spi(EventDriver) import Event
@_spi(PlatformSystem) import Platform

// Round-trip latency over a single connection: the client timestamps every
// request/response pair and the echo side answers it. Percentiles are more
// interesting than the mean here: the loop is cooperative, so a single slow
// wakeup shows up in p99, not in the average.

private func microseconds(_ duration: Duration) -> Double {
    return Double(duration.components.seconds) * 1e6
        + Double(duration.components.attoseconds) / 1e12
}

func benchmarkLatency(
    messages: Int,
    deadline: Duration?
) async {
    let loop = Loop()
    let pair = try! createSocketPair()

    let echo = Task {
        var buffer = UniqueArray<UInt8>(repeating: 0, count: 64)
        while true {
            do {
                try await loop.wait(
                    for: pair.server,
                    event: .read,
                    deadline: deadline.map { .now.advanced(by: $0) })
            } catch {
                break
            }
            var count = 0
            do {
                var span = buffer.mutableSpan
                count = try Platform.read(pair.server, to: &span)
            } catch {
                break
            }
            guard count > 0 else {
                break
            }
            do {
                try await loop.wait(
                    for: pair.server,
                    event: .write,
                    deadline: deadline.map { .now.advanced(by: $0) })
            } catch {
                break
            }
            do {
                _ = try Platform.write(
                    pair.server,
                    buffer.span.extracting(0..<count))
            } catch {
                break
            }
        }
    }

    let client = Task { () -> [Double] in
        var samples = [Double]()
        samples.reserveCapacity(messages)
        var buffer = UniqueArray<UInt8>(repeating: 0, count: 64)
        let payload = UniqueArray<UInt8>(copying: [0x2A])

        for _ in 0..<messages {
            let start = ContinuousClock.now
            do {
                try await loop.wait(
                    for: pair.client,
                    event: .write,
                    deadline: deadline.map { .now.advanced(by: $0) })
            } catch {
                break
            }
            do {
                _ = try Platform.write(pair.client, payload.span)
            } catch {
                break
            }
            do {
                try await loop.wait(
                    for: pair.client,
                    event: .read,
                    deadline: deadline.map { .now.advanced(by: $0) })
            } catch {
                break
            }
            var count = 0
            do {
                var span = buffer.mutableSpan
                count = try Platform.read(pair.client, to: &span)
            } catch {
                break
            }
            guard count > 0 else {
                break
            }
            samples.append(microseconds(ContinuousClock.now - start))
        }
        await loop.terminate()
        return samples
    }

    await loop.run(pollerTimeout: .zero)
    let samples = (await client.value).sorted()
    _ = await echo.value

    let label = "latency \(messages)\(deadline == nil ? "" : " (deadline)")"
    if samples.isEmpty {
        print("\(label): no samples")
    } else {
        let p50 = samples[samples.count / 2]
        let p99 = samples[Int(Double(samples.count) * 0.99)]
        print(
            "\(label): p50 \(Int(p50)) µs, p99 \(Int(p99)) µs,"
                + " max \(Int(samples.last!)) µs")
    }

}

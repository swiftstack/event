@_spi(EventDriver) import Event
@_spi(PlatformSystem) import Platform

let iterations = 100_000

@MainActor
func communicate() async {
    let message = UniqueArray<UInt8>(copying: "Hello, World!".utf8)

    let sv = try! createSocketPair()

    Task {
        for _ in 0..<iterations {
            try await loop.wait(
                for: sv.client,
                event: .write,
                deadline: .now.advanced(by: .milliseconds(10))
            )
            do {
                _ = try Platform.write(sv.client, message.span)
            } catch {
                break
            }
        }
    }

    Task {
        var buffer = UniqueArray<UInt8>(
            repeating: 0,
            count: message.count)
        for _ in 0..<iterations {
            try await loop.wait(
                for: sv.server,
                event: .read,
                deadline: .now.advanced(by: .milliseconds(10))
            )
            do {
                var span = buffer.mutableSpan
                _ = try Platform.read(sv.server, to: &span)
            } catch {
                break
            }
        }
        var equal = true
        for index in 0..<message.count where buffer[index] != message[index] {
            equal = false
            break
        }
        precondition(equal)
        await loop.terminate()
    }

    await loop.run(pollerTimeout: .zero)
    let isTerminated = loop.state == .idle
    precondition(isTerminated, "loop wasn't terminated")
}

// macOS m2m: 52451 ops/s
// container: 26455 ops/s
await benchmark(name: "Event") {
    await communicate()
}

print("")
print("Round-trip latency (10k messages)")
await benchmarkLatency(messages: 10_000, deadline: nil)
await benchmarkLatency(messages: 10_000, deadline: .seconds(1))

print("")
print("High-load server (100k round trips)")
for connections in [16, 64, 256] {
    await benchmarkServer(
        connections: connections,
        totalMessages: 100_000,
        deadline: nil)
    await benchmarkServer(
        connections: connections,
        totalMessages: 100_000,
        deadline: .seconds(1))
}

print("")
print("Scattered wakeups (100k round trips)")
for connections in [16, 64, 256] {
    await benchmarkScatteredServer(
        connections: connections,
        totalMessages: 100_000,
        deadline: nil)
    await benchmarkScatteredServer(
        connections: connections,
        totalMessages: 100_000,
        deadline: .seconds(1))
}

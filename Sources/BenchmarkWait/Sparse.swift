import Event
@_spi(PlatformSystem) import Platform

private func processCPUTime() -> Double {
    var usage = rusage()
    #if os(Linux)
    getrusage(Int32(RUSAGE_SELF.rawValue), &usage)
    #else
    getrusage(RUSAGE_SELF, &usage)
    #endif
    let user = Double(usage.ru_utime.tv_sec)
        + Double(usage.ru_utime.tv_usec) / 1_000_000
    let system = Double(usage.ru_stime.tv_sec)
        + Double(usage.ru_stime.tv_usec) / 1_000_000
    return user + system
}

func benchmarkWaitIdle(
    connections: Int,
    wall: Duration,
    deadlineDuration: Duration?
) async {
    var pairs = [SocketPair]()
    pairs.reserveCapacity(connections)
    for _ in 0..<connections {
        pairs.append(try! createSocketPair())
    }

    var waiters = [Task<Bool, Never>]()
    waiters.reserveCapacity(connections)
    for pair in pairs {
        waiters.append(Task {
            do {
                if let deadlineDuration {
                    try await pair.client.wait(
                        for: .read,
                        deadline: .now.advanced(by: deadlineDuration))
                } else {
                    try await pair.client.wait(for: .read)
                }
                return true
            } catch EventError.cancelled {
                return false
            } catch {
                return false
            }
        })
    }

    try? await Task.sleep(for: .milliseconds(10))
    let cpuStart = processCPUTime()
    let wallStart = ContinuousClock.now
    try? await Task.sleep(for: wall)
    let cpuUsed = processCPUTime() - cpuStart
    let elapsed = seconds(ContinuousClock.now - wallStart)

    for waiter in waiters {
        waiter.cancel()
    }
    for waiter in waiters {
        _ = await waiter.value
    }

    let label = deadlineDuration == nil ? "no deadline" : "5s deadline"
    print(
        "  \(connections) conns, \(label):"
            + " cpu \(Int(cpuUsed * 1_000_000)) µs"
            + " over \(Int(elapsed * 1_000)) ms wall")
}

func benchmarkWaitCancelLatency(iterations: Int) async {
    let pair = try! createSocketPair()
    var samples = [Double]()
    samples.reserveCapacity(iterations)

    for _ in 0..<iterations {
        let waiter = Task {
            do {
                try await pair.client.wait(for: .read)
                return false
            } catch EventError.cancelled {
                return true
            } catch {
                return false
            }
        }
        try? await Task.sleep(for: .microseconds(100))
        let start = ContinuousClock.now
        waiter.cancel()
        let wasCanceled = await waiter.value
        precondition(wasCanceled, "wait should be canceled")
        samples.append(microseconds(ContinuousClock.now - start))
    }

    samples.sort()
    let p50 = samples[samples.count / 2]
    let p99 = samples[Int(Double(samples.count) * 0.99)]
    print(
        "  cancellation (\(iterations) waits):"
            + " p50 \(Int(p50)) µs, p99 \(Int(p99)) µs,"
            + " max \(Int(samples.last!)) µs")
}

func benchmarkWaitWakeLatency(iterations: Int) async {
    let pair = try! createSocketPair()
    let bytes: [UInt8] = [1]
    var buffer = UniqueArray<UInt8>(repeating: 0, count: 1)
    var samples = [Double]()
    samples.reserveCapacity(iterations)

    for _ in 0..<iterations {
        let waiter = Task {
            do {
                try await pair.client.wait(for: .read)
                return true
            } catch {
                return false
            }
        }
        try? await Task.sleep(for: .microseconds(100))
        let start = ContinuousClock.now
        do {
            _ = try Platform.write(pair.server, bytes.span)
        } catch {
            preconditionFailure("write failed")
        }
        let ready = await waiter.value
        precondition(ready, "wait should be ready")
        samples.append(microseconds(ContinuousClock.now - start))
        do {
            var span = buffer.mutableSpan
            _ = try Platform.read(pair.client, to: &span)
        } catch {
            preconditionFailure("read failed")
        }
    }

    samples.sort()
    let p50 = samples[samples.count / 2]
    let p99 = samples[Int(Double(samples.count) * 0.99)]
    print(
        "  wake (\(iterations) waits):"
            + " p50 \(Int(p50)) µs, p99 \(Int(p99)) µs,"
            + " max \(Int(samples.last!)) µs")
}

@_spi(EventDriver) import Event
@_spi(PlatformSystem) import Platform

let iterations = 100_000

@MainActor
func communicate() async {
    let message = [UInt8]("Hello, World!".utf8)

    let sv = try! createSocketPair()

    Task {
        for _ in 0..<iterations {
            try await loop.wait(
                for: sv.client,
                event: .write,
                deadline: .now.advanced(by: .milliseconds(10))
            )
            write(sv.client.rawValue, message, message.count)
        }
    }

    Task {
        var buffer = [UInt8](repeating: 0, count: message.count)
        for _ in 0..<iterations {
            try await loop.wait(
                for: sv.server,
                event: .read,
                deadline: .now.advanced(by: .milliseconds(10))
            )
            read(sv.server.rawValue, &buffer, message.count)
        }
        precondition(buffer == message)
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

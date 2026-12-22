@_spi(EventDriver) import Event
import Platform

let iterations = 100_000

@MainActor
func communicate() async {
    let message = [UInt8]("Hello, World!".utf8)

    let sv = try! createSocketPair()

    Task {
        for _ in 0..<iterations {
            try await loop.wait(
                for: sv.0,
                event: .write,
                deadline: .now.advanced(by: .milliseconds(10))
            )
            write(sv.0.rawValue, message, message.count)
        }
    }

    Task {
        var buffer = [UInt8](repeating: 0, count: message.count)
        for _ in 0..<iterations {
            try await loop.wait(
                for: sv.1,
                event: .read,
                deadline: .now.advanced(by: .milliseconds(10))
            )
            read(sv.1.rawValue, &buffer, message.count)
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

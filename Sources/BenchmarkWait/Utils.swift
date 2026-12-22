@_spi(PlatformSystem) import Platform

let iterations = 100_000

#if os(Linux)
let SOCK_STREAM = Int32(Platform.SOCK_STREAM.rawValue)
#endif

final class SocketPair: @unchecked Sendable {
    let client: Descriptor
    let server: Descriptor

    init(client: consuming Descriptor, server: consuming Descriptor) {
        self.client = client
        self.server = server
    }
}

func createSocketPair() throws -> SocketPair {
    var sv: (Int32, Int32) = (-1, -1)
    try withUnsafeMutableBytes(of: &sv) { buffer in
        let buffer = buffer.baseAddress?.assumingMemoryBound(to: Int32.self)
        try system { socketpair(PF_LOCAL, SOCK_STREAM, 0, buffer) }
    }
    return SocketPair(
        client: Descriptor(owning: sv.0)!,
        server: Descriptor(owning: sv.1)!)
}

func benchmark(
    name: StaticString,
    _ body: () async -> Void
) async {
    let start = ContinuousClock.now
    await body()
    let elapsed = start.duration(to: .now)
    let seconds = Double(elapsed.components.seconds)
        + Double(elapsed.components.attoseconds) / 1e18
    let throughput = Double(iterations) / seconds
    print("\(name): \(Int(throughput)) ops/s")
}

func seconds(_ duration: Duration) -> Double {
    return Double(duration.components.seconds)
        + Double(duration.components.attoseconds) / 1e18
}

func microseconds(_ duration: Duration) -> Double {
    return Double(duration.components.seconds) * 1e6
        + Double(duration.components.attoseconds) / 1e12
}

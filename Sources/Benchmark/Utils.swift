import Event
import Platform

#if os(Linux)
let SOCK_STREAM = Int32(Platform.SOCK_STREAM.rawValue)
#endif

func createSocketPair() throws -> (Descriptor, Descriptor) {
    let zero = Descriptor(rawValue: 0)!
    var sv: (Descriptor, Descriptor) = (zero, zero)
    try withUnsafeMutableBytes(of: &sv) { buffer in
        let buffer = buffer.baseAddress?.assumingMemoryBound(to: Int32.self)
        try system { socketpair(PF_LOCAL, SOCK_STREAM, 0, buffer) }
    }
    return sv
}

func benchmark(
    name: StaticString,
    _ body: () async -> Void
) async {
    let start = ContinuousClock.now
    await body()
    let elapsed = start.duration(to: .now)
    let seconds = Double(elapsed.components.seconds) +
    Double(elapsed.components.attoseconds) / 1e18
    let throughput = Double(iterations) / seconds
    print("\(name): \(Int(throughput)) ops/s")
}

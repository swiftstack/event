import Synchronization

// Wraps `Mutex` in a class so release builds do not reference the metadata of
// an internal state type from clients that move or destroy a public owner.
// Swift 6.4/6.5 emit internal nominal type descriptors as local symbols, which
// breaks linking when `@frozen` `Mutex` operations are inlined across modules.
final class LockedState<Value: ~Copyable>: @unchecked Sendable {
    private let mutex: Mutex<Value>

    init(_ value: consuming sending Value) {
        mutex = Mutex(value)
    }

    borrowing func withLock<Result: ~Copyable, E: Swift.Error>(
        _ body: (inout sending Value) throws(E) -> sending Result
    ) throws(E) -> sending Result {
        return try mutex.withLock(body)
    }
}

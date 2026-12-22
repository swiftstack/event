@_spi(PlatformSystem) import Platform

public enum IOEvent: Sendable {
    case read, write
}

@_spi(EventDriver)
public struct IOEventMask: OptionSet, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public init(read: Bool = false, write: Bool = false) {
        var rawValue: UInt8 = 0
        if read { rawValue |= Self.read.rawValue }
        if write { rawValue |= Self.write.rawValue }
        self.init(rawValue: rawValue)
    }

    public static let read = IOEventMask(rawValue: 1 << 0)
    public static let write = IOEventMask(rawValue: 1 << 1)
}

protocol PollerProtocol: ~Copyable {
    var descriptor: Descriptor { get }
    mutating func poll(
        deadline: Instant?,
        into events: inout MutableSpan<Event>
    ) throws -> Int
    mutating func add(
        socket: Int32,
        event: IOEvent,
        mask: IOEventMask)
    mutating func remove(
        socket: Int32,
        event: IOEvent,
        remaining: IOEventMask)
}

extension PollerProtocol {
    mutating func clear(socket: Int32) {
        remove(socket: socket, event: .read, remaining: [])
        remove(socket: socket, event: .write, remaining: [])
    }
}

@_spi(EventDriver)
extension Poller {
    public borrowing func isEqual(to other: borrowing Poller) -> Bool {
        descriptor.rawValue == other.descriptor.rawValue
    }
}

import Platform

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

protocol PollerProtocol {
    var descriptor: Descriptor { get }
    mutating func poll(deadline: Instant?) throws -> ArraySlice<Event>
    mutating func add(
        socket: Descriptor,
        event: IOEvent,
        mask: IOEventMask)
    mutating func remove(
        socket: Descriptor,
        event: IOEvent,
        remaining: IOEventMask)
}

extension PollerProtocol {
    mutating func clear(socket: Descriptor) {
        remove(socket: socket, event: .read, remaining: [])
        remove(socket: socket, event: .write, remaining: [])
    }
}

extension Poller: Equatable {
    public static func == (lhs: Poller, rhs: Poller) -> Bool {
        return lhs.descriptor == rhs.descriptor
    }
}

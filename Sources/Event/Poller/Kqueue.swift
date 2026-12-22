#if os(macOS) || os(iOS)

import Platform

@_spi(EventDriver)
public typealias Poller = Kqueue
@_spi(EventDriver)
public typealias Event = kevent

extension Descriptor {
    @_spi(EventDriver)
    public static var maxLimit: Int {
        return Int(OPEN_MAX)
    }
}

@_spi(EventDriver)
extension Event {
    enum Action {
        case add, delete
    }

    init(descriptor: Descriptor, type: IOEvent, action: Action) {
        let filter: Int32
        switch type {
        case .read: filter = EVFILT_READ
        case .write: filter = EVFILT_WRITE
        }
        let flags: Int32
        switch action {
        case .add: flags = EV_ADD
        case .delete: flags = EV_DELETE
        }
        self.init(
            ident: UInt(descriptor.rawValue),
            filter: Int16(filter),
            flags: UInt16(flags),
            fflags: 0,
            data: 0,
            udata: nil)
    }

    public var descriptor: Descriptor {
        return Descriptor(rawValue: Int32(self.ident))!
    }
}

@_spi(EventDriver)
public struct TypeOptions: OptionSet, Sendable {
    public let rawValue: Int16

    public init(rawValue: Int16) {
        self.rawValue = rawValue
    }

    public static let read = TypeOptions(rawValue: Int16(EVFILT_READ))
    public static let write = TypeOptions(rawValue: Int16(EVFILT_WRITE))
}

private struct FlagOptions: OptionSet, Sendable {
    let rawValue: UInt16

    static let add = FlagOptions(rawValue: UInt16(EV_ADD))
    static let delete = FlagOptions(rawValue: UInt16(EV_DELETE))
    static let oneShot = FlagOptions(rawValue: UInt16(EV_ONESHOT))

    static let error = FlagOptions(rawValue: UInt16(EV_ERROR))
    static let eof = FlagOptions(rawValue: UInt16(EV_EOF))
}

@_spi(EventDriver)
extension Event {
    public var typeOptions: TypeOptions {
        return TypeOptions(rawValue: self.filter)
    }

    fileprivate var flagOptions: FlagOptions {
        return FlagOptions(rawValue: self.flags)
    }

    public var isError: Bool {
        return flagOptions.contains(.error)
    }

    var isEOF: Bool {
        return flagOptions.contains(.eof)
    }
}

@_spi(EventDriver)
public struct Kqueue: PollerProtocol {
    var descriptor: Descriptor
    var events: [Event]
    var changes: [Event]

    var pollSize = 256

    public init() {
        let fd = kqueue()
        guard let descriptor = Descriptor(rawValue: fd) else {
            fatalError("kqueue init failed")
        }
        descriptor.flags |= FD_CLOEXEC
        self.descriptor = descriptor

        self.events = [Event](repeating: Event(), count: pollSize)
        self.changes = [Event]()
    }

    public mutating func poll(deadline: Instant?) throws -> ArraySlice<Event> {
        var count: Int32 = -1

        while count < 0 {
            if let deadline = deadline {
                var timeout = deadline.timeoutSinceNow
                count = kevent(
                    descriptor.rawValue,
                    changes, Int32(changes.count),
                    &events, Int32(events.count),
                    &timeout)
            } else {
                count = kevent(
                    descriptor.rawValue,
                    changes, Int32(changes.count),
                    &events, Int32(events.count),
                    nil)
            }

            changes = []

            guard count >= 0 || errno == EINTR else {
                throw SystemError()
            }
        }

        return events.prefix(upTo: Int(count))
    }

    public mutating func add(
        socket: Descriptor,
        event: IOEvent,
        mask _: IOEventMask
    ) {
        let change = Event(descriptor: socket, type: event, action: .add)
        changes.append(change)
    }

    public mutating func remove(
        socket: Descriptor,
        event: IOEvent,
        remaining _: IOEventMask
    ) {
        let change = Event(descriptor: socket, type: event, action: .delete)
        changes.append(change)
    }
}

#endif

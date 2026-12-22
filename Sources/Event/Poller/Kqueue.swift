#if os(macOS) || os(iOS)

@_spi(PlatformSystem) import Platform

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

    init(descriptor: Int32, type: IOEvent, action: Action) {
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
            ident: UInt(descriptor),
            filter: Int16(filter),
            flags: UInt16(flags),
            fflags: 0,
            data: 0,
            udata: nil)
    }

    public var descriptor: Int32 {
        return Int32(self.ident)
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
public struct Kqueue: ~Copyable, PollerProtocol {
    var descriptor: Descriptor

    public init() {
        let fd = kqueue()
        guard let descriptor = Descriptor(owning: fd) else {
            fatalError("kqueue init failed")
        }
        descriptor.flags |= FD_CLOEXEC
        self.descriptor = descriptor
    }

    public mutating func poll(
        deadline: Instant?,
        into events: inout MutableSpan<Event>
    ) throws -> Int {
        var count: Int32 = -1

        while count < 0 {
            count = events.withUnsafeMutableBufferPointer { buffer in
                if let deadline = deadline {
                    var timeout = deadline.timeoutSinceNow
                    return kevent(
                        descriptor.rawValue,
                        nil,
                        0,
                        buffer.baseAddress,
                        Int32(buffer.count),
                        &timeout)
                }
                return kevent(
                    descriptor.rawValue,
                    nil,
                    0,
                    buffer.baseAddress,
                    Int32(buffer.count),
                    nil)
            }

            guard count >= 0 || errno == EINTR else {
                throw SystemError()
            }
        }

        return Int(count)
    }

    private mutating func submit(_ change: Event) {
        var change = change
        var timeout = timespec(tv_sec: 0, tv_nsec: 0)
        _ = kevent(
            descriptor.rawValue,
            &change,
            1,
            nil,
            0,
            &timeout)
    }

    public mutating func add(
        socket: Int32,
        event: IOEvent,
        mask _: IOEventMask
    ) {
        submit(Event(descriptor: socket, type: event, action: .add))
    }

    public mutating func remove(
        socket: Int32,
        event: IOEvent,
        remaining _: IOEventMask
    ) {
        submit(Event(descriptor: socket, type: event, action: .delete))
    }
}

#endif

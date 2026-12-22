#if os(Linux)

import CEpoll
import Platform

@_spi(EventDriver)
public typealias Poller = Epoll
@_spi(EventDriver)
public typealias Event = epoll_event

extension Descriptor {
    @_spi(EventDriver)
    public static var maxLimit: Int {
        var rlim = rlimit()
        guard getrlimit(Int32(RLIMIT_NOFILE.rawValue), &rlim) >= 0 else {
            return 0
        }
        return Int(rlim.rlim_max)
    }
}

@_spi(EventDriver)
extension Event {
    init(descriptor: Descriptor, mask: IOEventMask) {
        var events: UInt32 = 0
        if mask.contains(.read) { events |= EPOLLIN.rawValue }
        if mask.contains(.write) { events |= EPOLLOUT.rawValue }
        let data = epoll_data_t(fd: descriptor.rawValue)
        self.init(events: events, data: data)
    }

    public var descriptor: Descriptor {
        return Descriptor(rawValue: self.data.fd)!
    }
}

@_spi(EventDriver)
public struct TypeOptions: OptionSet, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let read = TypeOptions(rawValue: EPOLLIN.rawValue)
    public static let write = TypeOptions(rawValue: EPOLLOUT.rawValue)

    fileprivate static let error = TypeOptions(rawValue: EPOLLERR.rawValue)
    fileprivate static let hup = TypeOptions(rawValue: EPOLLHUP.rawValue)
    fileprivate static let rdhup = TypeOptions(rawValue: EPOLLRDHUP.rawValue)
}

@_spi(EventDriver)
extension Event {
    public var typeOptions: TypeOptions {
        return TypeOptions(rawValue: self.events)
    }

    public var isError: Bool {
        return typeOptions.contains(.error) || typeOptions.contains(.hup)
    }

    var isEOF: Bool {
        return typeOptions.contains(.rdhup)
    }
}

@_spi(EventDriver)
public struct Epoll: PollerProtocol {
    var descriptor: Descriptor
    var events: [Event]

    var pollSize = 256

    public init() {
        let fd = epoll_create1(Int32(EPOLL_CLOEXEC))
        guard let descriptor = Descriptor(rawValue: fd) else {
            fatalError("epoll init failed")
        }
        self.descriptor = descriptor

        self.events = [Event](repeating: Event(), count: pollSize)
    }

    public mutating func poll(deadline: Instant?) throws -> ArraySlice<Event> {
        var count: Int32 = -1
        while count < 0 {
            count = epoll_wait(
                descriptor.rawValue,
                &events, Int32(events.count),
                deadline?.timeoutSinceNow ?? -1)
            guard count >= 0 || errno == EINTR else {
                throw SystemError()
            }
        }
        return events.prefix(upTo: Int(count))
    }

    public mutating func add(
        socket: Descriptor,
        event _: IOEvent,
        mask: IOEventMask
    ) {
        var event = Event(descriptor: socket, mask: mask)
        let result = epoll_ctl(
            descriptor.rawValue,
            EPOLL_CTL_ADD,
            socket.rawValue,
            &event)
        if result < 0, errno == EEXIST {
            _ = epoll_ctl(
                descriptor.rawValue,
                EPOLL_CTL_MOD,
                socket.rawValue,
                &event)
        }
    }

    public mutating func remove(
        socket: Descriptor,
        event _: IOEvent,
        remaining: IOEventMask
    ) {
        var event = Event(descriptor: socket, mask: remaining)
        let operation = remaining.isEmpty
            ? EPOLL_CTL_DEL
            : EPOLL_CTL_MOD
        _ = epoll_ctl(
            descriptor.rawValue,
            operation,
            socket.rawValue,
            &event)
    }
}

#endif

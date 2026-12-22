#if os(Linux)

@_spi(PlatformSystem) import Platform
import Synchronization

@_spi(EventDriver)
public typealias Poller = Epoll
@_spi(EventDriver)
public typealias Event = epoll_event

@_spi(EventDriver)
extension Event {
    public var token: PollToken {
        return PollToken(rawValue: self.data.u64)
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
public struct Epoll: ~Copyable, PollerProtocol, Sendable {
    var descriptor: Descriptor
    let registrations: LockedState<PollRegistrations>

    public init() {
        do {
            self.descriptor = try Platform.makeEpoll(
                flags: Int32(EPOLL_CLOEXEC))
        } catch {
            fatalError("epoll init failed")
        }
        self.registrations = LockedState(PollRegistrations())
    }

    private func maskBits(_ mask: IOEventMask) -> UInt32 {
        var events: UInt32 = 0
        if mask.contains(.read) { events |= EPOLLIN.rawValue }
        if mask.contains(.write) { events |= EPOLLOUT.rawValue }
        return events
    }

    public func poll(
        deadline: Instant?,
        into events: inout MutableSpan<Event>
    ) throws -> Int {
        var count: Int32 = -1
        while count < 0 {
            count = Platform.epollWait(
                descriptor,
                into: &events,
                timeout: deadline?.timeoutSinceNow ?? -1)
            guard count >= 0 || Platform.interrupted() else {
                throw SystemError()
            }
        }
        return Int(count)
    }

    public func add(
        handle: Descriptor.Handle,
        token: PollToken,
        event _: IOEvent,
        mask: IOEventMask
    ) {
        registrations.withLock { registrations in
            registrations.insert(token: token, handle: handle)
        }
        let eventMask = maskBits(mask)
        let result = Platform.epollControl(
            descriptor,
            operation: EPOLL_CTL_ADD,
            target: handle,
            mask: eventMask)
        if result < 0, errno == EEXIST {
            _ = Platform.epollControl(
                descriptor,
                operation: EPOLL_CTL_MOD,
                target: handle,
                mask: eventMask)
        }
    }

    public func remove(
        token: PollToken,
        event _: IOEvent,
        remaining: IOEventMask
    ) {
        let handle: Descriptor.Handle?
        if remaining.isEmpty {
            handle = registrations.withLock { registrations in
                registrations.remove(token: token)
            }
        } else {
            handle = registrations.withLock { registrations in
                registrations.handle(for: token)
            }
        }
        guard let handle else {
            return
        }
        let operation = remaining.isEmpty
            ? EPOLL_CTL_DEL
            : EPOLL_CTL_MOD
        _ = Platform.epollControl(
            descriptor,
            operation: operation,
            target: handle,
            mask: maskBits(remaining))
    }
}

#endif

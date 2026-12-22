#if os(macOS) || os(iOS)

@_spi(PlatformSystem) import Platform
import Synchronization

@_spi(EventDriver)
public typealias Poller = Kqueue
@_spi(EventDriver)
public typealias Event = kevent

@_spi(EventDriver)
extension Event {
    public var token: PollToken {
        guard let udata = self.udata else {
            return PollToken(rawValue: 0)
        }
        return PollToken(rawValue: UInt64(UInt(bitPattern: udata)))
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
public struct Kqueue: ~Copyable, PollerProtocol, Sendable {
    var descriptor: Descriptor
    let registrations: LockedState<PollRegistrations>

    public init() {
        do {
            self.descriptor = try Platform.makeKqueue()
        } catch {
            fatalError("kqueue init failed")
        }
        descriptor.flags |= FD_CLOEXEC
        self.registrations = LockedState(PollRegistrations())
    }

    private func filter(for event: IOEvent) -> Int16 {
        switch event {
        case .read: return Int16(EVFILT_READ)
        case .write: return Int16(EVFILT_WRITE)
        }
    }

    public func poll(
        deadline: Instant?,
        into events: inout MutableSpan<Event>
    ) throws -> Int {
        var count: Int32 = -1

        while count < 0 {
            count = Platform.keventWait(
                descriptor,
                into: &events,
                timeout: deadline?.timeoutSinceNow)

            guard count >= 0 || Platform.interrupted() else {
                throw SystemError()
            }
        }

        return Int(count)
    }

    public func add(
        handle: Descriptor.Handle,
        token: PollToken,
        event: IOEvent,
        mask _: IOEventMask
    ) {
        registrations.withLock { registrations in
            registrations.insert(token: token, handle: handle)
        }
        _ = Platform.keventSubmit(
            descriptor,
            target: handle,
            filter: filter(for: event),
            flags: UInt16(EV_ADD))
    }

    public func remove(
        token: PollToken,
        event: IOEvent,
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
        _ = Platform.keventSubmit(
            descriptor,
            target: handle,
            filter: filter(for: event),
            flags: UInt16(EV_DELETE))
    }
}

#endif

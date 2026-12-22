#if os(macOS) || os(iOS)

@_spi(PlatformSystem) import Platform
import Synchronization

@_spi(EventDriver)
public typealias Poller = Kqueue
@_spi(EventDriver)
public typealias Event = kevent

extension Event: @retroactive @unchecked Sendable {}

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

struct KqueueState: ~Copyable {
    var changes = UniqueArray<Event>()
}

@_spi(EventDriver)
public struct Kqueue: ~Copyable, PollerProtocol, Sendable {
    var descriptor: Descriptor
    let state: LockedState<KqueueState>

    public init() {
        do {
            self.descriptor = try Platform.makeKqueue()
        } catch {
            fatalError("kqueue init failed")
        }
        descriptor.flags |= FD_CLOEXEC
        self.state = LockedState(KqueueState())
    }

    private func filter(for event: IOEvent) -> Int16 {
        switch event {
        case .read: return Int16(EVFILT_READ)
        case .write: return Int16(EVFILT_WRITE)
        }
    }

    private func takeChanges() -> UniqueArray<Event> {
        var changes = UniqueArray<Event>()
        state.withLock { current in
            swap(&changes, &current.changes)
        }
        return changes
    }

    public func poll(
        deadline: Instant?,
        into events: inout MutableSpan<Event>
    ) throws -> Int {
        var changes = takeChanges()
        var count: Int32 = -1

        while count < 0 {
            count = Platform.keventWait(
                descriptor,
                changes: changes.span,
                into: &events,
                timeout: deadline?.timeoutSinceNow)
            changes.removeAll()

            guard count >= 0 || Platform.interrupted() else {
                throw SystemError()
            }
        }

        return Int(count)
    }

    public func add(
        handle: Descriptor.Handle,
        event: IOEvent,
        mask _: IOEventMask
    ) {
        let change = Platform.keventChange(
            target: handle,
            filter: filter(for: event),
            flags: UInt16(EV_ADD))
        state.withLock { current in
            current.changes.append(change)
        }
    }

    public func remove(
        handle: Descriptor.Handle,
        event: IOEvent,
        remaining _: IOEventMask
    ) {
        let change = Platform.keventChange(
            target: handle,
            filter: filter(for: event),
            flags: UInt16(EV_DELETE))
        state.withLock { current in
            current.changes.append(change)
        }
    }

    public func flush() {
        let changes = takeChanges()
        guard !changes.isEmpty else {
            return
        }
        _ = Platform.keventSubmit(descriptor, changes: changes.span)
    }
}

#endif

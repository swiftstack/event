import Platform

public actor Loop {
    var poller = Poller()
    var eventHandlers = EventHandlers()
    var timers = UniqueArray<Timer>()
    var pendingCount = 0
    var nextWaiterID: UInt64 = 0

    public internal(set) var state: State = .idle

    public enum State: Sendable {
        case idle, running, terminating
    }

    struct Waiter {
        var continuation: UnsafeContinuation<Void, Swift.Error>
        var id: UInt64
    }

    /// Pending waits with a deadline, sorted by it. The loop polls no longer
    /// than the first one and expires the prefix after every poll.
    struct Timer {
        var deadline: Instant
        var descriptor: Descriptor
        var event: IOEvent
        var id: UInt64
    }

    struct EventHandlers: ~Copyable {
        let eventHandlers: UnsafeMutableBufferPointer<Loop.DescriptorHandlers>

        init() {
            eventHandlers = UnsafeMutableBufferPointer.allocate(
                repeating: DescriptorHandlers(),
                count: Descriptor.maxLimit)
        }

        deinit {
            eventHandlers.deallocate()
        }
    }

    struct DescriptorHandlers {
        var read: Waiter?
        var write: Waiter?

        var isEmpty: Bool { read == nil && write == nil }
    }

    public init() {}

    public enum Error: Swift.Error {
        case descriptorAlreadyInUse
        case timeout
        case terminated
    }

    // FIXME: [Concurrency] adapt using custom executors
    public func run(pollerTimeout: Duration = .milliseconds(2)) async {
        precondition(state == .idle, "loop is already running")
        state = .running

        do {
            while state == .running {
                try poll(deadline: pollDeadline(within: pollerTimeout))
                expire(now: .now)
                await Task.yield()
            }
        } catch {
            logger.error("poll error: \(error)")
        }
        state = .idle
        cancelPending()
    }

    private func poll(deadline: Instant) throws {
        let events = try poller.poll(deadline: deadline)
        if events.count != 0 {
            scheduleReady(events)
        }
    }

    public func terminate() {
        state = .terminating
    }

    func scheduleReady(_ events: ArraySlice<Event>) {
        for event in events {
            let pair = eventHandlers[event.descriptor]

            guard !pair.isEmpty else { continue }

            if event.typeOptions.contains(.read), let handler = pair.read {
                removeContinuation(for: event.descriptor, event: .read)
                handler.continuation.resume(returning: ())
            }

            if event.typeOptions.contains(.write), let handler = pair.write {
                removeContinuation(for: event.descriptor, event: .write)
                handler.continuation.resume(returning: ())
            }
        }
    }

    public func wait(
        for socket: Descriptor,
        event: IOEvent,
        deadline: Instant?
    ) async throws {
        let id = nextWaiterID
        nextWaiterID &+= 1
        try await withUnsafeThrowingContinuation { continuation in
            guard insertContinuation(
                Waiter(continuation: continuation, id: id),
                for: socket,
                event: event) else {
                return
            }
            if let deadline {
                insertTimer(Timer(
                    deadline: deadline,
                    descriptor: socket,
                    event: event,
                    id: id))
            }
        }
    }

    /// Sleeps no longer than the closest deadline, so a waiter cannot miss
    /// its timeout by more than one poll.
    func pollDeadline(within pollerTimeout: Duration) -> Instant {
        let limit = Instant.now.advanced(by: pollerTimeout)
        guard !timers.isEmpty else {
            return limit
        }
        return min(limit, timers[0].deadline)
    }

    func insertTimer(_ timer: Timer) {
        var index = timers.count
        while index > 0, timers[index - 1].deadline > timer.deadline {
            index -= 1
        }
        timers.insert(timer, at: index)
    }

    func removeTimer(id: UInt64) {
        for i in 0..<timers.count where timers[i].id == id {
            timers.remove(at: i)
            return
        }
    }

    func expire(now: Instant) {
        var expired = 0
        while expired < timers.count, timers[expired].deadline <= now {
            expired += 1
        }
        guard expired > 0 else {
            return
        }
        // Detach the prefix first: resuming may re-enter and remove timers.
        let batch = UniqueArray(
            capacity: expired,
            copying: timers.span.extracting(0..<expired))
        timers.removeSubrange(0..<expired)

        for i in 0..<batch.count {
            let timer = batch[i]
            let waiter: Waiter?
            switch timer.event {
            case .read: waiter = eventHandlers[timer.descriptor].read
            case .write: waiter = eventHandlers[timer.descriptor].write
            }
            guard let waiter, waiter.id == timer.id else {
                continue
            }
            removeContinuation(for: timer.descriptor, event: timer.event)
            waiter.continuation.resume(throwing: Error.timeout)
        }
    }

    @discardableResult
    func insertContinuation(
        _ waiter: Waiter,
        for descriptor: Descriptor,
        event: IOEvent
    ) -> Bool {
        switch event {
        case .read:
            guard eventHandlers[descriptor].read == nil else {
                waiter.continuation.resume(throwing: Error.descriptorAlreadyInUse)
                return false
            }
            eventHandlers[descriptor].read = waiter
        case .write:
            guard eventHandlers[descriptor].write == nil else {
                waiter.continuation.resume(throwing: Error.descriptorAlreadyInUse)
                return false
            }
            eventHandlers[descriptor].write = waiter
        }
        pendingCount += 1
        poller.add(socket: descriptor, event: event)
        return true
    }

    func removeContinuation(for descriptor: Descriptor, event: IOEvent) {
        let id: UInt64
        switch event {
        case .read:
            guard let waiter = eventHandlers[descriptor].read else { return }
            id = waiter.id
            eventHandlers[descriptor].read = nil
        case .write:
            guard let waiter = eventHandlers[descriptor].write else { return }
            id = waiter.id
            eventHandlers[descriptor].write = nil
        }
        pendingCount -= 1
        poller.remove(socket: descriptor, event: event)
        removeTimer(id: id)
    }

    /// Resumes everything still waiting when the loop stops, so a terminated
    /// loop cannot leave callers suspended forever.
    func cancelPending() {
        timers.removeAll()
        guard pendingCount > 0 else {
            return
        }
        for raw in 0..<Descriptor.maxLimit {
            let descriptor = Descriptor(rawValue: Int32(raw))!
            let pair = eventHandlers[descriptor]
            if pair.isEmpty {
                continue
            }
            if let read = pair.read {
                poller.remove(socket: descriptor, event: .read)
                read.continuation.resume(throwing: Error.terminated)
            }
            if let write = pair.write {
                poller.remove(socket: descriptor, event: .write)
                write.continuation.resume(throwing: Error.terminated)
            }
            eventHandlers[descriptor] = DescriptorHandlers()
        }
        pendingCount = 0
    }
}

public let loop: Loop = .init()

extension Loop.EventHandlers {
    typealias Watchers = Loop.DescriptorHandlers

    subscript(_ descriptor: Descriptor) -> Watchers {
        get { eventHandlers[Int(descriptor.rawValue)] }
        set { eventHandlers[Int(descriptor.rawValue)] = newValue }
    }
}

extension UnsafeMutableBufferPointer where Element == Loop.DescriptorHandlers {
    typealias Watchers = Loop.DescriptorHandlers

    static func allocate(
        repeating element: Watchers,
        count: Int
    ) -> UnsafeMutableBufferPointer<Watchers> {
        let pointer = UnsafeMutablePointer<Watchers>.allocate(capacity: count)
        pointer.initialize(repeating: element, count: count)

        return UnsafeMutableBufferPointer(
            start: pointer,
            count: Descriptor.maxLimit)
    }
}

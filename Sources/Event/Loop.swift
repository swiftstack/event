@_spi(PlatformSystem) import Platform
import Synchronization
import _Concurrency
import Log

public enum EventError: Swift.Error, Sendable {
    case descriptorAlreadyInUse
    case timeout
    case terminated
    case cancelled
}

@_spi(EventDriver)
public struct Loop: ~Copyable, Sendable {
    private let mutex: LockedState<LoopState>
    private let poller: Poller
    private let wakeup: Pipe

    public init() {
        mutex = LockedState(LoopState())
        poller = Poller()
        wakeup = Loop.makeWakeup()
        let wakeupHandle = wakeup.read.handle
        poller.add(
            handle: wakeupHandle,
            event: .read,
            mask: .read)
    }

    private static func makeWakeup() -> Pipe {
        do {
            return try Platform.makePipe()
        } catch {
            fatalError("wakeup pipe init failed")
        }
    }

    public enum State: Sendable {
        case idle, running, terminating
    }

    public typealias Error = EventError

    public var state: State {
        mutex.withLock { $0.state }
    }

    // FIXME: [Concurrency] adapt using custom executors
    public borrowing func run(
        pollerTimeout: Duration = .milliseconds(2)
    ) async {
        mutex.withLock { state in
            precondition(state.state == .idle, "loop is already running")
            state.state = .running
            state.signalWakeup = pollerTimeout != .zero
        }

        var pollEvents = UniqueArray<Event>(repeating: Event(), count: 256)
        var wakeupBuffer = UniqueArray<UInt8>(repeating: 0, count: 64)
        while true {
            applyCommands()

            var completions = UniqueArray<Completion>()
            var deadline = Instant.now
            var pollEpoch: UInt64 = 0
            var isRunning = true
            let shouldPoll = mutex.withLock { state -> Bool in
                guard state.state == .running else {
                    isRunning = false
                    return false
                }
                guard state.commands.isEmpty else {
                    return false
                }
                deadline = state.pollDeadline(within: pollerTimeout)
                pollEpoch = state.commandEpoch
                state.driverWaiting = true
                return true
            }
            if !isRunning {
                break
            }
            if !shouldPoll {
                continue
            }

            var count = 0
            do {
                count = try poll(deadline: deadline, into: &pollEvents)
            } catch {
                mutex.withLock { state in
                    state.driverWaiting = false
                    state.state = .idle
                }
                logger.error("poll error")
                break
            }
            drainWakeup(&wakeupBuffer)

            let keepGoing = mutex.withLock { state -> Bool in
                state.driverWaiting = false
                guard state.state == .running else { return false }
                if state.commandEpoch == pollEpoch {
                    if count > 0 {
                        state.handle(
                            events: pollEvents,
                            count: count,
                            completions: &completions)
                    }
                }
                state.expire(now: .now, completions: &completions)
                return state.state == .running
            }

            resume(&completions)
            if !keepGoing {
                break
            }
            await Task.yield()
        }

        var canceled = UniqueArray<Completion>()
        mutex.withLock { state in
            state.state = .idle
            state.driverWaiting = false
            state.signalWakeup = true
            state.cancelPending(completions: &canceled)
        }
        applyCommands()
        poller.flush()
        resume(&canceled)
    }

    public borrowing func terminate() async {
        let shouldSignal = mutex.withLock { state -> Bool in
            state.state = .terminating
            return state.driverWaiting && state.signalWakeup
        }
        if shouldSignal {
            signalWakeup()
        }
    }

    public borrowing func wait(
        for socket: borrowing Descriptor,
        event: IOEvent,
        deadline: Instant?
    ) async throws {
        let handle = socket.handle
        let id = allocateWaiterID()
        try await withUnsafeThrowingContinuation { continuation in
            let result = enqueue(
                for: handle,
                event: event,
                deadline: deadline,
                id: id,
                continuation: continuation,
                autoStart: false)
            if let failure = result.failure {
                continuation.resume(throwing: failure)
            }
        }
    }

    func allocateWaiterID() -> UInt64 {
        mutex.withLock { state in
            let id = state.nextWaiterID
            state.nextWaiterID &+= 1
            return id
        }
    }

    func enqueue(
        for handle: Descriptor.Handle,
        event: IOEvent,
        deadline: Instant?,
        id: UInt64,
        continuation: UnsafeContinuation<Void, Swift.Error>,
        autoStart: Bool
    ) -> (
        failure: Loop.Error?,
        startDriver: Bool,
        signal: Bool
    ) {
        let token = PollToken(rawValue: handle.token)
        let result = mutex.withLock { state
            -> (failure: Loop.Error?, startDriver: Bool, signal: Bool) in
            if Task.isCancelled {
                return (.cancelled, false, false)
            }
            if state.eventHandlers.contains(token, event: event) {
                return (.descriptorAlreadyInUse, false, false)
            }
            state.eventHandlers.insert(
                Waiter(
                    continuation: continuation,
                    id: id,
                    handle: handle),
                for: token,
                event: event)
            state.pendingCount += 1
            state.queue(.add(
                handle: handle,
                event: event,
                mask: state.eventHandlers.mask(for: token)))
            if let deadline {
                state.insertTimer(Timer(
                    deadline: deadline,
                    token: token,
                    event: event,
                    id: id))
            }
            let shouldSignal = state.driverWaiting && state.signalWakeup
            if autoStart && !state.autoDriverRunning {
                state.autoDriverRunning = true
                return (nil, true, shouldSignal)
            }
            return (nil, false, shouldSignal)
        }
        if result.failure == nil, result.signal {
            signalWakeup()
        }
        return result
    }

    func cancelWaiter(id: UInt64) {
        var completions = UniqueArray<Completion>()
        var canceled = false
        var shouldSignal = false
        mutex.withLock { state in
            if let pending = state.eventHandlers.takeWaiter(id: id) {
                if let timerIndex = pending.timerIndex {
                    state.removeTimer(at: timerIndex)
                }
                state.pendingCount -= 1
                state.queue(.remove(
                    handle: pending.waiter.handle,
                    event: pending.event,
                    remaining: state.eventHandlers.mask(
                        for: pending.token)))
                completions.append(Completion(
                    waiter: consume pending.waiter,
                    error: .cancelled))
                canceled = true
                shouldSignal = state.driverWaiting && state.signalWakeup
            }
        }
        if canceled, shouldSignal {
            signalWakeup()
        }
        resume(&completions)
    }

    func driveAuto() {
        var pollEvents = UniqueArray<Event>(repeating: Event(), count: 256)
        var wakeupBuffer = UniqueArray<UInt8>(repeating: 0, count: 64)
        while true {
            applyCommands()

            var deadline: Instant?
            var pollEpoch: UInt64 = 0
            let shouldPoll = mutex.withLock { state -> Bool in
                guard state.commands.isEmpty else {
                    return false
                }
                deadline = state.autoPollDeadline()
                pollEpoch = state.commandEpoch
                state.driverWaiting = true
                return true
            }
            if !shouldPoll {
                continue
            }

            var count = 0
            var pollError = false
            do {
                count = try poll(deadline: deadline, into: &pollEvents)
            } catch {
                pollError = true
            }
            drainWakeup(&wakeupBuffer)

            var completions = UniqueArray<Completion>()
            mutex.withLock { state in
                state.driverWaiting = false
                if pollError {
                    state.cancelPending(completions: &completions)
                } else {
                    if state.commandEpoch == pollEpoch {
                        if count > 0 {
                            state.handle(
                                events: pollEvents,
                                count: count,
                                completions: &completions)
                        }
                    }
                    state.expire(now: .now, completions: &completions)
                }
            }
            if pollError {
                applyCommands()
                poller.flush()
                resume(&completions)
                logger.error("poll error")
                continue
            }
            resume(&completions)
        }
    }

    private borrowing func signalWakeup() {
        var byte: UInt8 = 1
        withUnsafeBytes(of: &byte) { raw in
            guard let address = raw.baseAddress else {
                return
            }
            let pointer = address.assumingMemoryBound(to: UInt8.self)
            let bytes = Span<UInt8>(_unsafeStart: pointer, count: 1)
            do {
                _ = try Platform.write(wakeup.write, bytes)
            } catch {}
        }
    }

    private borrowing func drainWakeup(
        _ buffer: inout UniqueArray<UInt8>
    ) {
        while true {
            do {
                var span = buffer.mutableSpan
                _ = try Platform.read(wakeup.read, to: &span)
            } catch {
                return
            }
        }
    }

    private borrowing func applyCommands() {
        var commands = UniqueArray<PollerCommand>()
        mutex.withLock { state in
            swap(&commands, &state.commands)
        }
        guard !commands.isEmpty else { return }

        for index in 0..<commands.count {
            switch commands[index] {
            case .add(let handle, let event, let mask):
                poller.add(
                    handle: handle,
                    event: event,
                    mask: mask)
            case .remove(let handle, let event, let remaining):
                poller.remove(
                    handle: handle,
                    event: event,
                    remaining: remaining)
            }
        }
    }

    private borrowing func poll(
        deadline: Instant?,
        into events: inout UniqueArray<Event>
    ) throws -> Int {
        var span = events.mutableSpan
        return try poller.poll(deadline: deadline, into: &span)
    }

    private borrowing func resume(
        _ completions: inout UniqueArray<Completion>
    ) {
        while !completions.isEmpty {
            let completion = completions.removeLast()
            if let error = completion.error {
                completion.waiter.continuation.resume(throwing: error)
            } else {
                completion.waiter.continuation.resume(returning: ())
            }
        }
    }
}

@_spi(EventDriver)
public let loop: Loop = .init()

// MARK: - State

struct Waiter: ~Copyable {
    var continuation: UnsafeContinuation<Void, Swift.Error>
    var id: UInt64
    var handle: Descriptor.Handle
}

/// Pending waits with a deadline, kept as a min-heap by deadline.
struct Timer: Copyable {
    var deadline: Instant
    var token: PollToken
    var event: IOEvent
    var id: UInt64
}

struct Completion: ~Copyable {
    var waiter: Waiter
    var error: Loop.Error?

    init(waiter: consuming Waiter, error: Loop.Error?) {
        self.waiter = waiter
        self.error = error
    }
}

struct Pending: ~Copyable {
    var token: PollToken
    var event: IOEvent
    var timerIndex: Int?
    var waiter: Waiter

    init(
        token: PollToken,
        event: IOEvent,
        timerIndex: Int? = nil,
        waiter: consuming Waiter
    ) {
        self.token = token
        self.event = event
        self.timerIndex = timerIndex
        self.waiter = waiter
    }
}

enum PollerCommand: Copyable {
    case add(
        handle: Descriptor.Handle,
        event: IOEvent,
        mask: IOEventMask)
    case remove(
        handle: Descriptor.Handle,
        event: IOEvent,
        remaining: IOEventMask)
}

struct LoopState: ~Copyable {
    var eventHandlers = EventHandlers()
    var timers = UniqueArray<Timer>()
    var commands = UniqueArray<PollerCommand>()
    var commandEpoch: UInt64 = 0
    var pendingCount = 0
    var nextWaiterID: UInt64 = 0
    var state: Loop.State = .idle
    var autoDriverRunning = false
    var driverWaiting = false
    var signalWakeup = true
}

// MARK: - Poll and expire

extension LoopState {
    mutating func queue(_ command: PollerCommand) {
        commands.append(command)
        commandEpoch &+= 1
    }

    mutating func handle(
        events: borrowing UniqueArray<Event>,
        count: Int,
        completions: inout UniqueArray<Completion>
    ) {
        guard count != 0 else { return }

        for index in 0..<count {
            let event = events[index]
            let token = event.token

            if event.typeOptions.contains(.read) {
                if let waiter = detachWaiter(
                    for: token,
                    event: .read
                ) {
                    completions.append(Completion(
                        waiter: consume waiter,
                        error: nil))
                }
            }

            if event.typeOptions.contains(.write) {
                if let waiter = detachWaiter(
                    for: token,
                    event: .write
                ) {
                    completions.append(Completion(
                        waiter: consume waiter,
                        error: nil))
                }
            }
        }
    }

    mutating func expire(
        now: Instant,
        completions: inout UniqueArray<Completion>
    ) {
        while !timers.isEmpty, timers[0].deadline <= now {
            let timer = timers[0]
            removeTimer(at: 0)
            if let waiter = detachWaiter(
                for: timer.token,
                event: timer.event,
                matching: timer.id
            ) {
                completions.append(Completion(
                    waiter: consume waiter,
                    error: .timeout))
            }
        }
    }

    mutating func detachWaiter(
        for token: PollToken,
        event: IOEvent,
        matching id: UInt64? = nil
    ) -> Waiter? {
        guard let info = eventHandlers.waiterInfo(
            for: token,
            event: event
        ), id == nil || info.id == id else {
            return nil
        }
        guard let waiter = eventHandlers.takeWaiter(
            for: token,
            event: event,
            id: info.id
        ) else {
            return nil
        }
        if let timerIndex = info.timerIndex {
            removeTimer(at: timerIndex)
        }
        pendingCount -= 1
        queue(.remove(
            handle: waiter.handle,
            event: event,
            remaining: eventHandlers.mask(for: token)))
        return waiter
    }

    mutating func cancelPending(
        completions: inout UniqueArray<Completion>
    ) {
        timers.removeAll()
        guard pendingCount > 0 else { return }

        var pending = eventHandlers.drain()
        while !pending.isEmpty {
            let item = pending.removeLast()
            queue(.remove(
                handle: item.waiter.handle,
                event: item.event,
                remaining: []))
            completions.append(Completion(
                waiter: consume item.waiter,
                error: .terminated))
        }
        pendingCount = 0
    }
}

// MARK: - Timer heap

extension LoopState {
    mutating func pollDeadline(within pollerTimeout: Duration) -> Instant {
        let limit = Instant.now.advanced(by: pollerTimeout)
        guard !timers.isEmpty else {
            return limit
        }
        return min(limit, timers[0].deadline)
    }

    func autoPollDeadline() -> Instant? {
        guard !timers.isEmpty else {
            return nil
        }
        return timers[0].deadline
    }

    private func timerBefore(_ lhs: Timer, _ rhs: Timer) -> Bool {
        lhs.deadline < rhs.deadline
    }

    private mutating func setTimerIndex(
        for timer: Timer,
        index: Int?
    ) {
        eventHandlers.setTimerIndex(
            index,
            for: timer.token,
            event: timer.event,
            id: timer.id)
    }

    private mutating func swapTimers(_ i: Int, _ j: Int) {
        timers.swapAt(i, j)
        setTimerIndex(for: timers[i], index: i)
        setTimerIndex(for: timers[j], index: j)
    }

    private mutating func siftUp(_ index: Int) {
        var child = index
        while child > 0 {
            let parent = (child - 1) >> 1
            guard timerBefore(timers[child], timers[parent]) else {
                break
            }
            swapTimers(child, parent)
            child = parent
        }
    }

    private mutating func siftDown(_ index: Int) {
        var parent = index
        while true {
            let left = (parent << 1) &+ 1
            guard left < timers.count else {
                break
            }
            let right = left &+ 1
            var child = left
            if right < timers.count,
                timerBefore(timers[right], timers[left]) {
                child = right
            }
            guard timerBefore(timers[child], timers[parent]) else {
                break
            }
            swapTimers(child, parent)
            parent = child
        }
    }

    mutating func insertTimer(_ timer: Timer) {
        timers.append(timer)
        let index = timers.count - 1
        setTimerIndex(for: timer, index: index)
        siftUp(index)
    }

    mutating func removeTimer(at index: Int) {
        setTimerIndex(for: timers[index], index: nil)
        let last = timers.count - 1
        if index == last {
            timers.removeLast()
            return
        }
        timers.swapAt(index, last)
        setTimerIndex(for: timers[index], index: index)
        timers.removeLast()
        siftUp(index)
        siftDown(index)
    }
}

// MARK: - Event handlers

struct EventHandlers: ~Copyable {
    struct Slot: ~Copyable {
        var key: PollToken?
        var tombstone = false
        var readID: UInt64?
        var writeID: UInt64?
        var readTimerIndex: Int?
        var writeTimerIndex: Int?
        var read: Waiter?
        var write: Waiter?
    }

    var slots: UniqueArray<Slot>
    var count = 0
    var tombstones = 0

    init(capacity: Int = 16) {
        slots = UniqueArray(minimumCapacity: capacity)
        for _ in 0..<capacity {
            slots.append(Slot())
        }
    }

    private func hash(_ token: PollToken) -> Int {
        return Int(truncatingIfNeeded: token.rawValue) &* 2_654_435_761
    }

    private func findOccupied(_ token: PollToken) -> Int? {
        let mask = slots.count - 1
        var index = hash(token) & mask
        while true {
            if slots[index].key == nil {
                if slots[index].tombstone {
                    index = (index + 1) & mask
                    continue
                }
                return nil
            }
            if slots[index].key == token {
                return index
            }
            index = (index + 1) & mask
        }
    }

    private func findInsertIndex(_ token: PollToken) -> Int {
        let mask = slots.count - 1
        var index = hash(token) & mask
        var firstTombstone: Int?
        while true {
            if slots[index].key == nil {
                if slots[index].tombstone {
                    if firstTombstone == nil {
                        firstTombstone = index
                    }
                    index = (index + 1) & mask
                    continue
                }
                return firstTombstone ?? index
            }
            index = (index + 1) & mask
        }
    }

    private mutating func ensureCapacity() {
        if (count + tombstones + 1) * 4 < slots.count * 3 {
            return
        }
        if count * 2 < slots.count, tombstones > 0 {
            rehash(to: slots.count)
        } else {
            rehash(to: slots.count * 2)
        }
    }

    private mutating func rehash(to capacity: Int) {
        var old = UniqueArray<Slot>()
        swap(&slots, &old)
        slots = UniqueArray(minimumCapacity: capacity)
        for _ in 0..<capacity {
            slots.append(Slot())
        }

        let oldCount = count
        count = 0
        tombstones = 0

        for i in 0..<old.count {
            guard old[i].key != nil, !old[i].tombstone else {
                continue
            }
            var read: Waiter? = nil
            var write: Waiter? = nil
            swap(&old[i].read, &read)
            swap(&old[i].write, &write)

            let key = old[i].key!
            let readID = old[i].readID
            let writeID = old[i].writeID
            let index = findInsertIndex(key)
            slots[index].key = key
            slots[index].tombstone = false
            slots[index].readID = readID
            slots[index].writeID = writeID
            slots[index].read = consume read
            slots[index].write = consume write
            count += 1
        }
        assert(count == oldCount)
    }

    mutating func contains(
        _ token: PollToken,
        event: IOEvent
    ) -> Bool {
        guard let index = findOccupied(token) else {
            return false
        }
        switch event {
        case .read: return slots[index].readID != nil
        case .write: return slots[index].writeID != nil
        }
    }

    mutating func insert(
        _ waiter: consuming Waiter,
        for token: PollToken,
        event: IOEvent
    ) {
        let id = waiter.id
        if let index = findOccupied(token) {
            switch event {
            case .read:
                precondition(slots[index].readID == nil)
                slots[index].readID = id
                slots[index].read = consume waiter
            case .write:
                precondition(slots[index].writeID == nil)
                slots[index].writeID = id
                slots[index].write = consume waiter
            }
            return
        }

        ensureCapacity()
        let index = findInsertIndex(token)
        if slots[index].tombstone {
            tombstones -= 1
        }
        slots[index].key = token
        slots[index].tombstone = false
        count += 1
        switch event {
        case .read:
            slots[index].readID = id
            slots[index].read = consume waiter
        case .write:
            slots[index].writeID = id
            slots[index].write = consume waiter
        }
    }

    mutating func mask(for token: PollToken) -> IOEventMask {
        guard let index = findOccupied(token) else {
            return IOEventMask()
        }
        return IOEventMask(
            read: slots[index].readID != nil,
            write: slots[index].writeID != nil)
    }

    mutating func waiterInfo(
        for token: PollToken,
        event: IOEvent
    ) -> (id: UInt64, timerIndex: Int?)? {
        guard let index = findOccupied(token) else {
            return nil
        }
        switch event {
        case .read:
            guard let id = slots[index].readID else { return nil }
            return (id, slots[index].readTimerIndex)
        case .write:
            guard let id = slots[index].writeID else { return nil }
            return (id, slots[index].writeTimerIndex)
        }
    }

    mutating func setTimerIndex(
        _ timerIndex: Int?,
        for token: PollToken,
        event: IOEvent,
        id: UInt64
    ) {
        guard let index = findOccupied(token) else {
            return
        }
        switch event {
        case .read:
            if slots[index].readID == id {
                slots[index].readTimerIndex = timerIndex
            }
        case .write:
            if slots[index].writeID == id {
                slots[index].writeTimerIndex = timerIndex
            }
        }
    }

    mutating func takeWaiter(
        for token: PollToken,
        event: IOEvent,
        id: UInt64
    ) -> Waiter? {
        guard let index = findOccupied(token) else {
            return nil
        }
        var result: Waiter? = nil
        switch event {
        case .read:
            guard slots[index].readID == id else { return nil }
            swap(&slots[index].read, &result)
            slots[index].readID = nil
            slots[index].readTimerIndex = nil
        case .write:
            guard slots[index].writeID == id else { return nil }
            swap(&slots[index].write, &result)
            slots[index].writeID = nil
            slots[index].writeTimerIndex = nil
        }
        if slots[index].readID == nil && slots[index].writeID == nil {
            slots[index].key = nil
            slots[index].tombstone = true
            count -= 1
            tombstones += 1
        }
        return result
    }

    mutating func takeWaiter(id: UInt64) -> Pending? {
        for index in 0..<slots.count {
            guard let key = slots[index].key else { continue }
            let event: IOEvent
            let timerIndex: Int?
            if slots[index].readID == id {
                event = .read
                timerIndex = slots[index].readTimerIndex
            } else if slots[index].writeID == id {
                event = .write
                timerIndex = slots[index].writeTimerIndex
            } else {
                continue
            }
            var waiter: Waiter? = nil
            switch event {
            case .read:
                swap(&slots[index].read, &waiter)
                slots[index].readID = nil
                slots[index].readTimerIndex = nil
            case .write:
                swap(&slots[index].write, &waiter)
                slots[index].writeID = nil
                slots[index].writeTimerIndex = nil
            }
            if slots[index].readID == nil && slots[index].writeID == nil {
                slots[index].key = nil
                slots[index].tombstone = true
                count -= 1
                tombstones += 1
            }
            guard let waiter else { return nil }
            return Pending(
                token: key,
                event: event,
                timerIndex: timerIndex,
                waiter: consume waiter)
        }
        return nil
    }

    mutating func drain() -> UniqueArray<Pending> {
        var result = UniqueArray<Pending>()
        for i in 0..<slots.count {
            guard slots[i].key != nil, !slots[i].tombstone else {
                continue
            }
            let token = slots[i].key!
            if slots[i].readID != nil {
                var waiter: Waiter? = nil
                swap(&slots[i].read, &waiter)
                if let waiter {
                    result.append(Pending(
                        token: token,
                        event: .read,
                        waiter: consume waiter))
                }
            }
            if slots[i].writeID != nil {
                var waiter: Waiter? = nil
                swap(&slots[i].write, &waiter)
                if let waiter {
                    result.append(Pending(
                        token: token,
                        event: .write,
                        waiter: consume waiter))
                }
            }
            slots[i].key = nil
            slots[i].tombstone = false
            slots[i].readID = nil
            slots[i].writeID = nil
            slots[i].readTimerIndex = nil
            slots[i].writeTimerIndex = nil
        }
        count = 0
        tombstones = 0
        return result
    }
}

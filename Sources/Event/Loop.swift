import Platform
import Foundation

public actor Loop {
    var poller = Poller()
    var eventHandlers = EventHandlers()

    public internal(set) var state: State = .idle

    public enum State: Sendable {
        case idle, running, terminating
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
        var read: UnsafeContinuation<Void, Swift.Error>?
        var write: UnsafeContinuation<Void, Swift.Error>?

        var isEmpty: Bool { read == nil && write == nil }
    }

    public enum Error: Swift.Error {
        case descriptorAlreadyInUse
    }

    public init() {}

    // FIXME: [Concurrency] adapt using custom executors
    public func run(pollerTimeout: Duration = .milliseconds(2)) async {
        precondition(state == .idle, "loop is already running")
        state = .running

        do {
            while state == .running {
                try await loop.poll(deadline: .now.advanced(by: pollerTimeout))
                await Task.yield()
            }
        } catch {
            logger.error("poll error: \(error)")
        }
        state = .idle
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
                handler.resume(returning: ())
            }

            if event.typeOptions.contains(.write), let handler = pair.write {
                removeContinuation(for: event.descriptor, event: .write)
                handler.resume(returning: ())
            }
        }
    }

    public func wait(
        for socket: Descriptor,
        event: IOEvent,
        deadline: Instant?
    ) async throws {
        try await withUnsafeThrowingContinuation { continuation in
            insertContinuation(
                continuation,
                for: socket,
                event: event,
                deadline: deadline)
        }
    }

    func insertContinuation(
        _ handler: UnsafeContinuation<Void, Swift.Error>,
        for descriptor: Descriptor,
        event: IOEvent,
        deadline: Instant?
    ) {
        switch event {
        case .read:
            guard eventHandlers[descriptor].read == nil else {
                handler.resume(throwing: Error.descriptorAlreadyInUse)
                return
            }
            eventHandlers[descriptor].read = handler
        case .write:
            guard eventHandlers[descriptor].write == nil else {
                handler.resume(throwing: Error.descriptorAlreadyInUse)
                return
            }
            eventHandlers[descriptor].write = handler
        }
        poller.add(socket: descriptor, event: event)
    }

    func removeContinuation(for descriptor: Descriptor, event: IOEvent) {
        switch event {
        case .read: eventHandlers[descriptor].read = nil
        case .write: eventHandlers[descriptor].write = nil
        }
        poller.remove(socket: descriptor, event: event)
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

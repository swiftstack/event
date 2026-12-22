@_spi(PlatformSystem) import Platform

public enum IOEvent: Sendable {
    case read, write
}

@_spi(EventDriver)
public struct PollToken: Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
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

struct PollRegistration: Copyable {
    var token: UInt64 = 0
    var handle: Descriptor.Handle?
    var tombstone = false
}

struct PollRegistrations: ~Copyable {
    var slots: UniqueArray<PollRegistration>
    var count = 0
    var tombstones = 0

    init(capacity: Int = 16) {
        slots = UniqueArray(minimumCapacity: capacity)
        for _ in 0..<capacity {
            slots.append(PollRegistration())
        }
    }

    private func hash(_ token: UInt64) -> Int {
        return Int(truncatingIfNeeded: token) &* 2_654_435_761
    }

    private func find(_ token: UInt64) -> Int? {
        let mask = slots.count - 1
        var index = hash(token) & mask
        while true {
            if slots[index].handle != nil {
                if slots[index].token == token {
                    return index
                }
            } else if !slots[index].tombstone {
                return nil
            }
            index = (index + 1) & mask
        }
    }

    private func findInsert(_ token: UInt64) -> Int {
        let mask = slots.count - 1
        var index = hash(token) & mask
        var firstTombstone: Int?
        while true {
            if slots[index].handle != nil {
                if slots[index].token == token {
                    return index
                }
            } else if slots[index].tombstone {
                if firstTombstone == nil {
                    firstTombstone = index
                }
            } else {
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
        var old = UniqueArray<PollRegistration>()
        swap(&slots, &old)
        slots = UniqueArray(minimumCapacity: capacity)
        for _ in 0..<capacity {
            slots.append(PollRegistration())
        }

        let oldCount = count
        count = 0
        tombstones = 0

        for index in 0..<old.count {
            guard let handle = old[index].handle else {
                continue
            }
            let token = old[index].token
            let target = findInsert(token)
            slots[target].token = token
            slots[target].handle = handle
            slots[target].tombstone = false
            count += 1
        }
        assert(count == oldCount)
    }

    mutating func insert(
        token: PollToken,
        handle: Descriptor.Handle
    ) {
        if let index = find(token.rawValue) {
            slots[index].handle = handle
            return
        }
        ensureCapacity()
        let index = findInsert(token.rawValue)
        if slots[index].tombstone {
            tombstones -= 1
        }
        slots[index].token = token.rawValue
        slots[index].handle = handle
        slots[index].tombstone = false
        count += 1
    }

    func handle(for token: PollToken) -> Descriptor.Handle? {
        guard let index = find(token.rawValue) else {
            return nil
        }
        return slots[index].handle
    }

    mutating func remove(
        token: PollToken
    ) -> Descriptor.Handle? {
        guard let index = find(token.rawValue) else {
            return nil
        }
        let handle = slots[index].handle
        slots[index].token = 0
        slots[index].handle = nil
        slots[index].tombstone = true
        count -= 1
        tombstones += 1
        return handle
    }
}

protocol PollerProtocol: ~Copyable {
    var descriptor: Descriptor { get }
    func poll(
        deadline: Instant?,
        into events: inout MutableSpan<Event>
    ) throws -> Int
    func add(
        handle: Descriptor.Handle,
        token: PollToken,
        event: IOEvent,
        mask: IOEventMask)
    func remove(
        token: PollToken,
        event: IOEvent,
        remaining: IOEventMask)
}

@_spi(EventDriver)
extension Poller {
    public borrowing func isEqual(to other: borrowing Poller) -> Bool {
        descriptor.handle.token == other.descriptor.handle.token
    }
}

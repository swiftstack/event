import Testing
@_spi(PlatformSystem) import Platform
@testable import Event

#if os(Linux)
let SOCK_STREAM = Int32(Platform.SOCK_STREAM.rawValue)
#endif

extension Int {
    var ms: Instant.Duration { .milliseconds(self) }
}

final class SocketPair: @unchecked Sendable {
    let client: Descriptor
    let server: Descriptor

    init(client: consuming Descriptor, server: consuming Descriptor) {
        self.client = client
        self.server = server
    }
}

func createSocketPair() throws -> SocketPair {
    var sv: (Int32, Int32) = (-1, -1)
    try withUnsafeMutableBytes(of: &sv) { buffer in
        let buffer = buffer.baseAddress?.assumingMemoryBound(to: Int32.self)
        try system { socketpair(PF_LOCAL, SOCK_STREAM, 0, buffer) }
    }
    return SocketPair(
        client: Descriptor(owning: sv.0)!,
        server: Descriptor(owning: sv.1)!)
}

private func write(
    _ descriptor: borrowing Descriptor,
    _ bytes: [UInt8]
) throws -> Int {
    return try Platform.write(descriptor, bytes.span)
}

private func read(
    _ descriptor: borrowing Descriptor,
    into buffer: inout UniqueArray<UInt8>
) throws -> Int {
    var span = buffer.mutableSpan
    return try Platform.read(descriptor, to: &span)
}

private func matches(
    _ buffer: borrowing UniqueArray<UInt8>,
    _ expected: [UInt8]
) -> Bool {
    guard buffer.count == expected.count else {
        return false
    }
    for index in 0..<expected.count
        where buffer[index] != expected[index] {
        return false
    }
    return true
}

extension EventTests {

    @Test("event")
    func event() async throws {
        let message = [UInt8]("test".utf8)
        let sv = try createSocketPair()

        try await sv.client.wait(for: .write, deadline: .now + 10.ms)
        _ = try write(sv.client, message)
        try await sv.server.wait(for: .read, deadline: .now + 10.ms)

        var buffer = UniqueArray<UInt8>(
            repeating: 0,
            count: message.count)
        _ = try read(sv.server, into: &buffer)
        let isExpected = matches(buffer, message)
        #expect(isExpected)
    }

    @Test("event from another task")
    func eventFromAnotherTask() async throws {
        let message = [UInt8]("test".utf8)
        let sv = try createSocketPair()

        let writer = Task {
            try await sv.client.wait(for: .write, deadline: .now + 10.ms)
            _ = try write(sv.client, message)
        }

        let reader = Task {
            try await sv.server.wait(for: .read, deadline: .now + 10.ms)
            var buffer = UniqueArray<UInt8>(
                repeating: 0,
                count: message.count)
            _ = try read(sv.server, into: &buffer)
            let isExpected = matches(buffer, message)
            #expect(isExpected)
        }

        try await writer.value
        try await reader.value
    }

    @Test("descriptor wait ready")
    func descriptorWaitReady() async throws {
        let sv = try createSocketPair()
        _ = try write(sv.client, [42])

        try await sv.server.wait(for: .read, deadline: .now + 100.ms)
    }

    @Test("descriptor wait timeout")
    func descriptorWaitTimeout() async throws {
        let sv = try createSocketPair()
        do {
            try await sv.client.wait(for: .read, deadline: .now + 5.ms)
            Issue.record("wait should time out")
        } catch EventError.timeout {
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test("descriptor wait cancellation")
    func descriptorWaitCancellation() async throws {
        let sv = try createSocketPair()
        let waiter = Task {
            try await sv.client.wait(for: .read, deadline: nil)
        }
        try await Task.sleep(for: .milliseconds(5))
        waiter.cancel()
        do {
            try await waiter.value
            Issue.record("wait should be canceled")
        } catch EventError.cancelled {
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test("descriptor wait read and write")
    func descriptorWaitReadAndWrite() async throws {
        let sv = try createSocketPair()
        let writer = Task {
            try await sv.client.wait(for: .write, deadline: .now + 100.ms)
        }
        let reader = Task {
            try await sv.client.wait(for: .read, deadline: .now + 100.ms)
        }

        try await writer.value
        _ = try write(sv.server, [7])
        try await reader.value
    }

    @Test("descriptor wait survives fd reuse")
    func descriptorWaitFDReuse() async throws {
        for _ in 0..<16 {
            let old = try createSocketPair()
            do {
                try await old.client.wait(
                    for: .read,
                    deadline: .now + 5.ms)
                Issue.record("old wait should time out")
            } catch EventError.timeout {
            }
            try old.client.close()
            try old.server.close()

            let fresh = try createSocketPair()
            do {
                try await fresh.client.wait(
                    for: .read,
                    deadline: .now + 5.ms)
                Issue.record("fresh wait should time out")
            } catch EventError.timeout {
            }
            try fresh.client.close()
            try fresh.server.close()
        }
    }

    @Test("descriptor wait without deadline")
    func descriptorWaitWithoutDeadline() async throws {
        let sv = try createSocketPair()
        let reader = Task {
            try await sv.server.wait(for: .read)
        }
        try await Task.sleep(for: .milliseconds(5))
        _ = try write(sv.client, [9])
        try await reader.value
    }

    @Test("descriptor wait immediate cancellation")
    func descriptorWaitImmediateCancellation() async throws {
        let sv = try createSocketPair()
        for _ in 0..<100 {
            let waiter = Task {
                try await sv.client.wait(
                    for: .read,
                    deadline: .now + 100.ms)
            }
            waiter.cancel()
            do {
                try await waiter.value
                Issue.record("wait should be canceled")
            } catch EventError.cancelled {
            } catch EventError.timeout {
                Issue.record("cancellation was lost")
            } catch {
                Issue.record("unexpected error: \(error)")
            }
        }
    }

    @Test("descriptor wait concurrent cancellations")
    func descriptorWaitConcurrentCancellations() async throws {
        let count = 32
        var pairs = [SocketPair]()
        pairs.reserveCapacity(count)
        for _ in 0..<count {
            pairs.append(try createSocketPair())
        }

        var waiters = [Task<Void, Swift.Error>]()
        waiters.reserveCapacity(count)
        for pair in pairs {
            waiters.append(Task {
                try await pair.client.wait(for: .read, deadline: nil)
            })
        }

        try await Task.sleep(for: .milliseconds(5))
        for waiter in waiters {
            waiter.cancel()
        }
        for waiter in waiters {
            do {
                try await waiter.value
                Issue.record("wait should be canceled")
            } catch EventError.cancelled {
            } catch {
                Issue.record("unexpected error: \(error)")
            }
        }
    }

    @Test("descriptor wait concurrent readiness")
    func descriptorWaitConcurrentReadiness() async throws {
        let count = 16
        var pairs = [SocketPair]()
        pairs.reserveCapacity(count)
        for _ in 0..<count {
            pairs.append(try createSocketPair())
        }

        var waiters = [Task<Bool, Never>]()
        waiters.reserveCapacity(count)
        for pair in pairs {
            waiters.append(Task {
                do {
                    try await pair.client.wait(
                        for: .read,
                        deadline: .now + 200.ms)
                    return true
                } catch EventError.timeout {
                    return false
                } catch {
                    Issue.record("unexpected error: \(error)")
                    return false
                }
            })
        }

        try await Task.sleep(for: .milliseconds(5))
        for (index, pair) in pairs.enumerated() where index % 2 == 0 {
            _ = try write(pair.server, [1])
        }
        for (index, waiter) in waiters.enumerated() {
            let ready = await waiter.value
            #expect(ready == (index % 2 == 0))
        }
    }
}

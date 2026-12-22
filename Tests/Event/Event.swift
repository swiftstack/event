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

extension EventTests {

    @Test("event")
    func event() async throws {
        let message = "test"
        let sv = try createSocketPair()

        try await sv.client.wait(for: .write, deadline: .now + 10.ms)
        _ = write(sv.client.rawValue, message, message.count)
        try await sv.server.wait(for: .read, deadline: .now + 10.ms)

        var buffer = [UInt8](repeating: 0, count: message.count)
        _ = read(sv.server.rawValue, &buffer, message.count)
        #expect(String(decoding: buffer, as: UTF8.self) == message)
    }

    @Test("event from another task")
    func eventFromAnotherTask() async throws {
        let message = "test"
        let sv = try createSocketPair()

        let writer = Task {
            try await sv.client.wait(for: .write, deadline: .now + 10.ms)
            _ = write(sv.client.rawValue, message, message.count)
        }

        let reader = Task {
            try await sv.server.wait(for: .read, deadline: .now + 10.ms)
            var buffer = [UInt8](repeating: 0, count: message.count)
            _ = read(sv.server.rawValue, &buffer, message.count)
            #expect(String(decoding: buffer, as: UTF8.self) == message)
        }

        try await writer.value
        try await reader.value
    }

    @Test("descriptor wait ready")
    func descriptorWaitReady() async throws {
        let sv = try createSocketPair()
        var byte: UInt8 = 42
        _ = write(sv.client.rawValue, &byte, 1)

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
        var byte: UInt8 = 7
        _ = write(sv.server.rawValue, &byte, 1)
        try await reader.value
    }

    @Test("descriptor wait without deadline")
    func descriptorWaitWithoutDeadline() async throws {
        let sv = try createSocketPair()
        let reader = Task {
            try await sv.server.wait(for: .read)
        }
        try await Task.sleep(for: .milliseconds(5))
        var byte: UInt8 = 9
        _ = write(sv.client.rawValue, &byte, 1)
        try await reader.value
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
        var byte: UInt8 = 1
        for (index, pair) in pairs.enumerated() where index % 2 == 0 {
            _ = write(pair.server.rawValue, &byte, 1)
        }
        for (index, waiter) in waiters.enumerated() {
            let ready = await waiter.value
            #expect(ready == (index % 2 == 0))
        }
    }
}

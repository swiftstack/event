import Testing
import Platform
@testable import Event

#if os(Linux)
let SOCK_STREAM = Int32(Platform.SOCK_STREAM.rawValue)
#endif

extension Int {
    var ms: Instant.Duration { .milliseconds(self) }
}

func createSocketPair() throws -> (Descriptor, Descriptor) {
    let zero = Descriptor(rawValue: 0)!
    var sv: (Descriptor, Descriptor) = (zero, zero)

    try withUnsafeMutableBytes(of: &sv) { buffer in
        let buffer = buffer.baseAddress?.assumingMemoryBound(to: Int32.self)
        try system { socketpair(PF_LOCAL, SOCK_STREAM, 0, buffer) }
    }
    return sv
}

extension EventTests {

    @Test("event")
    func event() async throws {
        let message = "test"
        let sv = try createSocketPair()

        try await sv.0.wait(for: .write, deadline: .now + 10.ms)
        _ = write(sv.0.rawValue, message, message.count)
        try await sv.1.wait(for: .read, deadline: .now + 10.ms)

        var buffer = [UInt8](repeating: 0, count: message.count)
        _ = read(sv.1.rawValue, &buffer, message.count)
        #expect(String(decoding: buffer, as: UTF8.self) == message)
    }

    @Test("event from another task")
    func eventFromAnotherTask() async throws {
        let message = "test"
        let sv = try createSocketPair()

        let writer = Task {
            try await sv.0.wait(for: .write, deadline: .now + 10.ms)
            _ = write(sv.0.rawValue, message, message.count)
        }

        let reader = Task {
            try await sv.1.wait(for: .read, deadline: .now + 10.ms)
            var buffer = [UInt8](repeating: 0, count: message.count)
            _ = read(sv.1.rawValue, &buffer, message.count)
            #expect(String(decoding: buffer, as: UTF8.self) == message)
        }

        try await writer.value
        try await reader.value
    }

    @Test("descriptor wait ready")
    func descriptorWaitReady() async throws {
        let sv = try createSocketPair()
        var byte: UInt8 = 42
        _ = write(sv.0.rawValue, &byte, 1)

        try await sv.1.wait(for: .read, deadline: .now + 100.ms)
    }

    @Test("descriptor wait timeout")
    func descriptorWaitTimeout() async throws {
        let sv = try createSocketPair()
        do {
            try await sv.0.wait(for: .read, deadline: .now + 5.ms)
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
            try await sv.0.wait(for: .read, deadline: nil)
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
            try await sv.0.wait(for: .write, deadline: .now + 100.ms)
        }
        let reader = Task {
            try await sv.0.wait(for: .read, deadline: .now + 100.ms)
        }

        try await writer.value
        var byte: UInt8 = 7
        _ = write(sv.1.rawValue, &byte, 1)
        try await reader.value
    }

    @Test("descriptor wait without deadline")
    func descriptorWaitWithoutDeadline() async throws {
        let sv = try createSocketPair()
        let reader = Task {
            try await sv.1.wait(for: .read)
        }
        try await Task.sleep(for: .milliseconds(5))
        var byte: UInt8 = 9
        _ = write(sv.0.rawValue, &byte, 1)
        try await reader.value
    }
}

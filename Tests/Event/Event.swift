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

        Task {
            // wait for "can write" event
            try await loop.wait(
                for: sv.0,
                event: .write,
                deadline: .now + 10.ms)

            write(sv.0.rawValue, message, message.count)

            // wait for "can read" event
            try await loop.wait(for: sv.1, event: .read, deadline: .now + 10.ms)

            var buffer = [UInt8](repeating: 0, count: message.count)
            read(sv.1.rawValue, &buffer, message.count)

            #expect(String(decoding: buffer, as: UTF8.self) == message)

            await loop.terminate()
        }

        await loop.run()
        #expect(loop.state == .idle, "loop wasn't terminated")
    }

    @Test("event from another task")
    func eventFromAnotherTask() async throws {
        let message = "test"
        let sv = try createSocketPair()

        Task {
            // wait for "can write" event
            try await loop.wait(
                for: sv.0,
                event: .write,
                deadline: .now + 10.ms)

            write(sv.0.rawValue, message, message.count)
        }

        Task {
            // wait for "can read" event
            try await loop.wait(for: sv.1, event: .read, deadline: .now + 10.ms)

            var buffer = [UInt8](repeating: 0, count: message.count)
            read(sv.1.rawValue, &buffer, message.count)

            #expect(String(decoding: buffer, as: UTF8.self) == message)

            await loop.terminate()
        }

        await loop.run()
        #expect(loop.state == .idle, "loop wasn't terminated")
    }

    @Test("timeout")
    func timeout() async throws {
        let loop = Loop()
        let sv = try createSocketPair()

        let waiter = Task {
            do {
                try await loop.wait(
                    for: sv.0,
                    event: .read,
                    deadline: .now + 5.ms)
                await loop.terminate()
                return false
            } catch Loop.Error.timeout {
                await loop.terminate()
                return true
            } catch {
                await loop.terminate()
                return false
            }
        }

        await loop.run(pollerTimeout: .milliseconds(1))
        #expect(await waiter.value, "wait did not time out")
    }

    @Test("terminate pending waiter")
    func terminatePending() async throws {
        let loop = Loop()
        let sv = try createSocketPair()

        let waiter = Task {
            do {
                try await loop.wait(
                    for: sv.0,
                    event: .read,
                    deadline: nil)
                return false
            } catch Loop.Error.terminated {
                return true
            } catch {
                return false
            }
        }

        let runner = Task {
            await loop.run(pollerTimeout: .milliseconds(1))
        }
        try await Task.sleep(for: .milliseconds(5))
        await loop.terminate()
        await runner.value
        #expect(await waiter.value, "pending wait was not canceled")
    }

}

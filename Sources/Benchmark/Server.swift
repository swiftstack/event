@_spi(EventDriver) import Event
import Platform
import Synchronization

// A high-load server simulation: many socket pairs echo traffic through the
// loop concurrently, and every connection performs the same number of
// request/response round trips. Two modes are measured: without deadlines and
// with a per-wait deadline, which exercises the loop's timer list on every
// wait.

private let payload: [UInt8] = (0..<128).map { UInt8(truncatingIfNeeded: $0) }

private func echo(
    _ loop: borrowing Loop,
    _ socket: Descriptor,
    _ messages: Int,
    _ deadline: Duration?
) async -> Int {
    var buffer = [UInt8](repeating: 0, count: payload.count)
    var completed = 0
    for _ in 0..<messages {
        do {
            try await loop.wait(
                for: socket,
                event: .read,
                deadline: deadline.map { .now.advanced(by: $0) })
        } catch {
            break
        }
        let count = read(socket.rawValue, &buffer, buffer.count)
        guard count > 0 else {
            break
        }
        do {
            try await loop.wait(
                for: socket,
                event: .write,
                deadline: deadline.map { .now.advanced(by: $0) })
        } catch {
            break
        }
        _ = write(socket.rawValue, buffer, count)
        completed += 1
    }
    return completed
}

private func client(
    _ loop: borrowing Loop,
    _ socket: Descriptor,
    _ messages: Int,
    _ deadline: Duration?
) async -> Int {
    var buffer = [UInt8](repeating: 0, count: payload.count)
    var completed = 0
    for _ in 0..<messages {
        do {
            try await loop.wait(
                for: socket,
                event: .write,
                deadline: deadline.map { .now.advanced(by: $0) })
        } catch {
            break
        }
        _ = write(socket.rawValue, payload, payload.count)
        do {
            try await loop.wait(
                for: socket,
                event: .read,
                deadline: deadline.map { .now.advanced(by: $0) })
        } catch {
            break
        }
        let count = read(socket.rawValue, &buffer, buffer.count)
        guard count > 0 else {
            break
        }
        completed += 1
    }
    return completed
}

private func finish(
    _ state: borrowing Mutex<(remaining: Int, completed: Int)>,
    _ loop: borrowing Loop,
    _ completed: Int
) async {
    let isLast = state.withLock { value -> Bool in
        value.remaining -= 1
        value.completed += completed
        return value.remaining == 0
    }
    if isLast {
        await loop.terminate()
    }
}

func benchmarkServer(
    connections: Int,
    totalMessages: Int,
    deadline: Duration?
) async {
    let loop = Loop()
    let perConnection = max(1, totalMessages / connections)
    let state = Mutex((remaining: 2 * connections, completed: 0))

    var pairs = UniqueArray<(Descriptor, Descriptor)>()
    pairs.reserveCapacity(connections)
    for _ in 0..<connections {
        pairs.append(try! createSocketPair())
    }

    let start = ContinuousClock.now

    for i in 0..<pairs.count {
        let pair = pairs[i]
        _ = Task {
            _ = await echo(loop, pair.1, perConnection, deadline)
            await finish(state, loop, 0)
        }
        _ = Task {
            let completed = await client(loop, pair.0, perConnection, deadline)
            await finish(state, loop, completed)
        }
    }

    // The loop is not expected to hang, but a missing wakeup must not wedge
    // the whole benchmark.
    let watchdog = Task {
        do {
            try await Task<Never, Never>.sleep(for: .seconds(30))
        } catch {
            return
        }
        await loop.terminate()
    }

    await loop.run(pollerTimeout: .zero)
    watchdog.cancel()

    let elapsed = ContinuousClock.now - start
    let seconds = Double(elapsed.components.seconds)
        + Double(elapsed.components.attoseconds) / 1e18
    let completed = state.withLock { $0.completed }
    let megabytes = Double(completed * payload.count) / seconds / 1_048_576

    print(
        "\(connections) conns\(deadline == nil ? "" : " (deadline)"):"
            + " \(Int(Double(completed) / seconds)) rt/s,"
            + " \(Int(megabytes)) MB/s")

    for i in 0..<pairs.count {
        close(pairs[i].0.rawValue)
        close(pairs[i].1.rawValue)
    }
}

@_spi(EventDriver) import Event
import Platform
import Synchronization

// Stress continuation lookup with many connections whose wakeups are
// deliberately not in descriptor order. Each connection has a deterministic
// wake rank (a seeded permutation), sleeps for a rank-dependent number of
// nanoseconds every few rounds, and sends a payload whose size depends on both
// the connection and the round.

private let scatteredPayloadSizes = [1, 8, 64, 128, 256, 512]
private let scatteredMaxPayload = 512

private func seconds(_ duration: Duration) -> Double {
    return Double(duration.components.seconds)
        + Double(duration.components.attoseconds) / 1e18
}

private func makeWakeRanks(count: Int, seed: UInt64) -> [Int] {
    var order = Array(0..<count)
    var state = seed
    if count > 1 {
        for i in stride(from: count - 1, through: 1, by: -1) {
            state = state &* 6_364_136_223_846_793_005
                &+ 1_442_695_040_888_963_407
            let j = Int((state >> 33) % UInt64(i + 1))
            order.swapAt(i, j)
        }
    }
    var ranks = [Int](repeating: 0, count: count)
    for rank in 0..<count {
        ranks[order[rank]] = rank
    }
    return ranks
}

private func payloadSize(connection: Int, round: Int) -> Int {
    let key = UInt64(connection) &* 0x9E37_79B9_7F4A_7C15
        &+ UInt64(round) &* 0xBF58_476D_1CE4_E5B9
    let mixed = key ^ (key >> 29)
    let index = Int(mixed % UInt64(scatteredPayloadSizes.count))
    return scatteredPayloadSizes[index]
}

@inline(always)
private func patternByte(
    connection: Int,
    round: Int,
    index: Int
) -> UInt8 {
    return UInt8(
        truncatingIfNeeded: connection &* 31 &+ round &* 17 &+ index)
}

private func waitReady(
    _ loop: borrowing Loop,
    _ socket: Descriptor,
    _ event: IOEvent,
    deadline: Duration?
) async -> Bool {
    do {
        try await loop.wait(
            for: socket,
            event: event,
            deadline: deadline.map { .now.advanced(by: $0) })
        return true
    } catch {
        return false
    }
}

private func readExact(
    _ loop: borrowing Loop,
    _ socket: Descriptor,
    into buffer: inout UniqueArray<UInt8>,
    count: Int,
    deadline: Duration?
) async -> Bool {
    var received = 0
    while received < count {
        guard await waitReady(loop, socket, .read, deadline: deadline) else {
            return false
        }
        do {
            var span = buffer.mutableSpan
            var tail = span._mutatingExtracting(droppingFirst: received)
            let bytes = try read(socket, to: &tail)
            guard bytes > 0 else {
                return false
            }
            received += bytes
        } catch {
            return false
        }
    }
    return true
}

private func writeExact(
    _ loop: borrowing Loop,
    _ socket: Descriptor,
    _ buffer: borrowing UniqueArray<UInt8>,
    count: Int,
    deadline: Duration?
) async -> Bool {
    var sent = 0
    while sent < count {
        guard await waitReady(loop, socket, .write, deadline: deadline) else {
            return false
        }
        do {
            let bytes = try write(socket, buffer.span.extracting(sent..<count))
            guard bytes > 0 else {
                return false
            }
            sent += bytes
        } catch {
            return false
        }
    }
    return true
}

private func scatteredEcho(
    _ loop: borrowing Loop,
    _ socket: Descriptor,
    connection: Int,
    messages: Int,
    deadline: Duration?
) async {
    var buffer = UniqueArray<UInt8>(
        repeating: 0,
        count: scatteredMaxPayload)
    for round in 0..<messages {
        let size = payloadSize(connection: connection, round: round)
        guard await readExact(
            loop,
            socket,
            into: &buffer,
            count: size,
            deadline: deadline) else {
            return
        }
        guard await writeExact(
            loop,
            socket,
            buffer,
            count: size,
            deadline: deadline) else {
            return
        }
    }
}

private func scatteredClient(
    _ loop: borrowing Loop,
    _ socket: Descriptor,
    connection: Int,
    messages: Int,
    deadline: Duration?,
    wakeRank: Int,
    connections: Int,
    staggerNanoseconds: Int,
    rephaseInterval: Int
) async -> (messages: Int, bytes: Int) {
    var send = UniqueArray<UInt8>(
        repeating: 0,
        count: scatteredMaxPayload)
    var receive = UniqueArray<UInt8>(
        repeating: 0,
        count: scatteredMaxPayload)
    var completed = 0
    var totalBytes = 0

    for round in 0..<messages {
        if round % rephaseInterval == 0 {
            let turn = round / rephaseInterval
            let phase = (wakeRank &+ turn &* 37) % connections
            let delay = phase * staggerNanoseconds
            if delay > 0 {
                try? await Task<Never, Never>.sleep(
                    for: .nanoseconds(delay))
            }
        }

        let size = payloadSize(connection: connection, round: round)
        for index in 0..<size {
            send[index] = patternByte(
                connection: connection,
                round: round,
                index: index)
        }
        guard await writeExact(
            loop,
            socket,
            send,
            count: size,
            deadline: deadline) else {
            break
        }
        guard await readExact(
            loop,
            socket,
            into: &receive,
            count: size,
            deadline: deadline) else {
            break
        }
        for index in 0..<size {
            precondition(
                receive[index] == send[index],
                "payload mismatch: connection \(connection),"
                    + " round \(round), byte \(index)")
        }
        completed += 1
        totalBytes += size
    }
    return (completed, totalBytes)
}

private func finishScattered(
    _ state: borrowing Mutex<(remaining: Int, completed: Int, bytes: Int)>,
    _ loop: borrowing Loop,
    completed: Int,
    bytes: Int
) async {
    let isLast = state.withLock { value -> Bool in
        value.remaining -= 1
        value.completed += completed
        value.bytes += bytes
        return value.remaining == 0
    }
    if isLast {
        await loop.terminate()
    }
}

func benchmarkScatteredServer(
    connections: Int,
    totalMessages: Int,
    deadline: Duration?,
    seed: UInt64 = 0x5EED,
    staggerNanoseconds: Int = 500,
    rephaseInterval: Int = 16
) async {
    let loop = Loop()
    let perConnection = max(1, totalMessages / connections)
    let ranks = makeWakeRanks(count: connections, seed: seed)
    let state = Mutex((remaining: 2 * connections, completed: 0, bytes: 0))

    var pairs = UniqueArray<(Descriptor, Descriptor)>()
    pairs.reserveCapacity(connections)
    for _ in 0..<connections {
        pairs.append(try! createSocketPair())
    }

    var expectedBytes = 0
    for connection in 0..<connections {
        for round in 0..<perConnection {
            expectedBytes += payloadSize(
                connection: connection,
                round: round)
        }
    }

    let start = ContinuousClock.now

    for i in 0..<pairs.count {
        let pair = pairs[i]
        let connection = i
        let rank = ranks[i]
        _ = Task {
            await scatteredEcho(
                loop,
                pair.1,
                connection: connection,
                messages: perConnection,
                deadline: deadline)
            await finishScattered(
                state,
                loop,
                completed: 0,
                bytes: 0)
        }
        _ = Task {
            let result = await scatteredClient(
                loop,
                pair.0,
                connection: connection,
                messages: perConnection,
                deadline: deadline,
                wakeRank: rank,
                connections: connections,
                staggerNanoseconds: staggerNanoseconds,
                rephaseInterval: rephaseInterval)
            await finishScattered(
                state,
                loop,
                completed: result.messages,
                bytes: result.bytes)
        }
    }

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
    let totals = state.withLock { $0 }
    let expectedMessages = connections * perConnection
    precondition(
        totals.completed == expectedMessages,
        "scattered benchmark incomplete:"
            + " \(totals.completed)/\(expectedMessages) round trips")
    precondition(
        totals.bytes == expectedBytes,
        "scattered benchmark byte mismatch:"
            + " \(totals.bytes)/\(expectedBytes) bytes")

    let elapsedSeconds = seconds(elapsed)
    let megabytes = Double(totals.bytes) / elapsedSeconds / 1_048_576
    let suffix = deadline == nil ? "" : " (deadline)"
    print(
        "\(connections) conns scattered\(suffix):"
            + " \(Int(Double(totals.completed) / elapsedSeconds)) rt/s,"
            + " \(Int(megabytes)) MB/s")

    for i in 0..<pairs.count {
        close(pairs[i].0.rawValue)
        close(pairs[i].1.rawValue)
    }
}

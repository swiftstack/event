import Event
@_spi(PlatformSystem) import Platform

// All workloads wait through the public `Descriptor.wait` API, which runs the
// automatic dedicated-thread event driver. No explicit `Loop` is created.

// MARK: - Single connection

@MainActor
func communicateWait() async {
    let message = UniqueArray<UInt8>(copying: "Hello, World!".utf8)
    let pair = try! createSocketPair()

    let writer = Task {
        for _ in 0..<iterations {
            do {
                try await pair.client.wait(
                    for: .write,
                    deadline: .now + .milliseconds(10))
                _ = try Platform.write(pair.client, message.span)
            } catch {
                break
            }
        }
    }

    let reader = Task {
        var buffer = UniqueArray<UInt8>(
            repeating: 0,
            count: message.count)
        var received = 0
        for _ in 0..<iterations {
            do {
                try await pair.server.wait(
                    for: .read,
                    deadline: .now + .milliseconds(10))
                var span = buffer.mutableSpan
                let count = try Platform.read(pair.server, to: &span)
                guard count > 0 else {
                    break
                }
                received += count
            } catch {
                break
            }
        }
        precondition(received == iterations * message.count)
    }

    await writer.value
    await reader.value
}

// MARK: - Round-trip latency

func benchmarkWaitLatency(
    messages: Int,
    deadline: Duration?
) async {
    let pair = try! createSocketPair()

    let echo = Task {
        var buffer = UniqueArray<UInt8>(repeating: 0, count: 64)
        while true {
            do {
                try await pair.server.wait(
                    for: .read,
                    deadline: deadline.map { .now.advanced(by: $0) })
            } catch {
                break
            }
            var count = 0
            do {
                var span = buffer.mutableSpan
                count = try Platform.read(pair.server, to: &span)
            } catch {
                break
            }
            guard count > 0 else {
                break
            }
            do {
                try await pair.server.wait(
                    for: .write,
                    deadline: deadline.map { .now.advanced(by: $0) })
            } catch {
                break
            }
            do {
                _ = try Platform.write(
                    pair.server,
                    buffer.span.extracting(0..<count))
            } catch {
                break
            }
        }
    }

    var samples = [Double]()
    samples.reserveCapacity(messages)
    var buffer = UniqueArray<UInt8>(repeating: 0, count: 64)
    let payload = UniqueArray<UInt8>(copying: [0x2A])

    for _ in 0..<messages {
        let start = ContinuousClock.now
        do {
            try await pair.client.wait(
                for: .write,
                deadline: deadline.map { .now.advanced(by: $0) })
        } catch {
            break
        }
        do {
            _ = try Platform.write(pair.client, payload.span)
        } catch {
            break
        }
        do {
            try await pair.client.wait(
                for: .read,
                deadline: deadline.map { .now.advanced(by: $0) })
        } catch {
            break
        }
        do {
            var span = buffer.mutableSpan
            let count = try Platform.read(pair.client, to: &span)
            guard count > 0 else {
                break
            }
        } catch {
            break
        }
        samples.append(microseconds(ContinuousClock.now - start))
    }

    echo.cancel()
    _ = await echo.value

    samples.sort()
    let label = "latency \(messages)\(deadline == nil ? "" : " (deadline)")"
    if samples.isEmpty {
        print("\(label): no samples")
    } else {
        let p50 = samples[samples.count / 2]
        let p99 = samples[Int(Double(samples.count) * 0.99)]
        print(
            "\(label): p50 \(Int(p50)) µs, p99 \(Int(p99)) µs,"
                + " max \(Int(samples.last!)) µs")
    }
}

// MARK: - High-load server

private let serverPayload: [UInt8] =
    (0..<128).map { UInt8(truncatingIfNeeded: $0) }

private func echoWait(
    _ socket: borrowing Descriptor,
    _ messages: Int,
    _ deadline: Duration?
) async -> Int {
    var buffer = UniqueArray<UInt8>(
        repeating: 0,
        count: serverPayload.count)
    var completed = 0
    for _ in 0..<messages {
        do {
            try await socket.wait(
                for: .read,
                deadline: deadline.map { .now.advanced(by: $0) })
        } catch {
            break
        }
        var count = 0
        do {
            var span = buffer.mutableSpan
            count = try Platform.read(socket, to: &span)
        } catch {
            break
        }
        guard count > 0 else {
            break
        }
        do {
            try await socket.wait(
                for: .write,
                deadline: deadline.map { .now.advanced(by: $0) })
        } catch {
            break
        }
        do {
            _ = try Platform.write(
                socket,
                buffer.span.extracting(0..<count))
        } catch {
            break
        }
        completed += 1
    }
    return completed
}

private func clientWait(
    _ socket: borrowing Descriptor,
    _ messages: Int,
    _ deadline: Duration?
) async -> Int {
    var buffer = UniqueArray<UInt8>(
        repeating: 0,
        count: serverPayload.count)
    var completed = 0
    for _ in 0..<messages {
        do {
            try await socket.wait(
                for: .write,
                deadline: deadline.map { .now.advanced(by: $0) })
        } catch {
            break
        }
        do {
            _ = try Platform.write(socket, serverPayload.span)
        } catch {
            break
        }
        do {
            try await socket.wait(
                for: .read,
                deadline: deadline.map { .now.advanced(by: $0) })
        } catch {
            break
        }
        var count = 0
        do {
            var span = buffer.mutableSpan
            count = try Platform.read(socket, to: &span)
        } catch {
            break
        }
        guard count > 0 else {
            break
        }
        completed += 1
    }
    return completed
}

func benchmarkWaitServer(
    connections: Int,
    totalMessages: Int,
    deadline: Duration?
) async {
    let perConnection = max(1, totalMessages / connections)
    var pairs = [SocketPair]()
    pairs.reserveCapacity(connections)
    for _ in 0..<connections {
        pairs.append(try! createSocketPair())
    }

    let start = ContinuousClock.now
    var echoTasks = [Task<Int, Never>]()
    var clientTasks = [Task<Int, Never>]()
    echoTasks.reserveCapacity(connections)
    clientTasks.reserveCapacity(connections)
    for pair in pairs {
        echoTasks.append(Task {
            await echoWait(pair.server, perConnection, deadline)
        })
        clientTasks.append(Task {
            await clientWait(pair.client, perConnection, deadline)
        })
    }

    var completed = 0
    for task in clientTasks {
        completed += await task.value
    }
    for task in echoTasks {
        _ = await task.value
    }

    let elapsed = ContinuousClock.now - start
    let duration = seconds(elapsed)
    let megabytes = Double(completed * serverPayload.count) / duration / 1_048_576
    print(
        "\(connections) conns\(deadline == nil ? "" : " (deadline)"):"
            + " \(Int(Double(completed) / duration)) rt/s,"
            + " \(Int(megabytes)) MB/s")
}

// MARK: - Scattered wakeups

private let scatteredPayloadSizes = [1, 8, 64, 128, 256, 512]
private let scatteredMaxPayload = 512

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
    _ socket: borrowing Descriptor,
    _ event: IOEvent,
    deadline: Duration?
) async -> Bool {
    do {
        try await socket.wait(
            for: event,
            deadline: deadline.map { .now.advanced(by: $0) })
        return true
    } catch {
        return false
    }
}

private func readExact(
    _ socket: borrowing Descriptor,
    into buffer: inout UniqueArray<UInt8>,
    count: Int,
    deadline: Duration?
) async -> Bool {
    var received = 0
    while received < count {
        guard await waitReady(socket, .read, deadline: deadline) else {
            return false
        }
        do {
            var span = buffer.mutableSpan
            var tail = span._mutatingExtracting(droppingFirst: received)
            let bytes = try Platform.read(socket, to: &tail)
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
    _ socket: borrowing Descriptor,
    _ buffer: borrowing UniqueArray<UInt8>,
    count: Int,
    deadline: Duration?
) async -> Bool {
    var sent = 0
    while sent < count {
        guard await waitReady(socket, .write, deadline: deadline) else {
            return false
        }
        do {
            let bytes = try Platform.write(
                socket,
                buffer.span.extracting(sent..<count))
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
    _ socket: borrowing Descriptor,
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
            socket,
            into: &buffer,
            count: size,
            deadline: deadline) else {
            return
        }
        guard await writeExact(
            socket,
            buffer,
            count: size,
            deadline: deadline) else {
            return
        }
    }
}

private func scatteredClient(
    _ socket: borrowing Descriptor,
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
            socket,
            send,
            count: size,
            deadline: deadline) else {
            break
        }
        guard await readExact(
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

func benchmarkWaitScatteredServer(
    connections: Int,
    totalMessages: Int,
    deadline: Duration?
) async {
    let perConnection = max(1, totalMessages / connections)
    let ranks = makeWakeRanks(count: connections, seed: 0xC0FFEE)
    var pairs = [SocketPair]()
    pairs.reserveCapacity(connections)
    for _ in 0..<connections {
        pairs.append(try! createSocketPair())
    }

    let start = ContinuousClock.now
    var echoTasks = [Task<Void, Never>]()
    var clientTasks = [Task<(messages: Int, bytes: Int), Never>]()
    echoTasks.reserveCapacity(connections)
    clientTasks.reserveCapacity(connections)
    for (connection, pair) in pairs.enumerated() {
        echoTasks.append(Task {
            await scatteredEcho(
                pair.server,
                connection: connection,
                messages: perConnection,
                deadline: deadline)
        })
        let rank = ranks[connection]
        clientTasks.append(Task {
            await scatteredClient(
                pair.client,
                connection: connection,
                messages: perConnection,
                deadline: deadline,
                wakeRank: rank,
                connections: connections,
                staggerNanoseconds: 200,
                rephaseInterval: 13)
        })
    }

    var completed = 0
    var totalBytes = 0
    for task in clientTasks {
        let result = await task.value
        completed += result.messages
        totalBytes += result.bytes
    }
    for task in echoTasks {
        await task.value
    }

    let elapsed = ContinuousClock.now - start
    let duration = seconds(elapsed)
    let megabytes = Double(totalBytes) / duration / 1_048_576
    print(
        "\(connections) conns scattered\(deadline == nil ? "" : " (deadline)"):"
            + " \(Int(Double(completed) / duration)) rt/s,"
            + " \(Int(megabytes)) MB/s")
}

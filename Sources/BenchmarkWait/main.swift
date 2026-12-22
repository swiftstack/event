import Event

print("Descriptor.wait (automatic driver)")
await benchmark(name: "Event (wait)") {
    await communicateWait()
}

print("")
print("Round-trip latency (10k messages, wait)")
await benchmarkWaitLatency(messages: 10_000, deadline: nil)
await benchmarkWaitLatency(messages: 10_000, deadline: .seconds(1))

print("")
print("High-load server (100k round trips, wait)")
for connections in [16, 64, 256] {
    await benchmarkWaitServer(
        connections: connections,
        totalMessages: 100_000,
        deadline: nil)
    await benchmarkWaitServer(
        connections: connections,
        totalMessages: 100_000,
        deadline: .seconds(1))
}

print("")
print("Scattered wakeups (100k round trips, wait)")
for connections in [16, 64, 256] {
    await benchmarkWaitScatteredServer(
        connections: connections,
        totalMessages: 100_000,
        deadline: nil)
    await benchmarkWaitScatteredServer(
        connections: connections,
        totalMessages: 100_000,
        deadline: .seconds(1))
}

print("")
print("Idle waiters (64 conns, 1s wall)")
await benchmarkWaitIdle(
    connections: 64,
    wall: .seconds(1),
    deadlineDuration: nil)
await benchmarkWaitIdle(
    connections: 64,
    wall: .seconds(1),
    deadlineDuration: .seconds(5))

print("")
print("Cancellation latency while driver sleeps")
await benchmarkWaitCancelLatency(iterations: 2_000)

print("")
print("Wake latency while driver sleeps")
await benchmarkWaitWakeLatency(iterations: 2_000)

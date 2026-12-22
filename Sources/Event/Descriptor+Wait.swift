import Platform

private let descriptorRuntime = Loop()

extension Descriptor {
    public func wait(
        for event: IOEvent,
        deadline: Instant? = nil
    ) async throws {
        let socket = self
        let id = descriptorRuntime.allocateWaiterID()
        try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { continuation in
                let result = descriptorRuntime.enqueue(
                    for: socket,
                    event: event,
                    deadline: deadline,
                    id: id,
                    continuation: continuation,
                    autoStart: true)
                if let failure = result.failure {
                    continuation.resume(throwing: failure)
                } else if result.startDriver {
                    Task {
                        await descriptorRuntime.driveAuto()
                    }
                }
            }
        } onCancel: {
            descriptorRuntime.cancelWaiter(
                for: socket,
                event: event,
                id: id)
        }
    }
}

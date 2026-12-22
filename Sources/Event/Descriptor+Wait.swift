@_spi(PlatformSystem) import Platform
import _Concurrency

private let descriptorRuntime = Loop()

extension Descriptor {
    public borrowing func wait(
        for event: IOEvent,
        deadline: Instant? = nil
    ) async throws {
        let handle = self.handle
        let id = descriptorRuntime.allocateWaiterID()
        try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { continuation in
                let result = descriptorRuntime.enqueue(
                    for: handle,
                    event: event,
                    deadline: deadline,
                    id: id,
                    continuation: continuation,
                    autoStart: true)
                if let failure = result.failure {
                    continuation.resume(throwing: failure)
                } else if result.startDriver {
                    Platform.Thread.detach {
                        descriptorRuntime.driveAuto()
                    }
                }
            }
        } onCancel: {
            descriptorRuntime.cancelWaiter(id: id)
        }
    }
}

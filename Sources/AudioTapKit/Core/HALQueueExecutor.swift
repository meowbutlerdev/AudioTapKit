import Dispatch
import Foundation

/// Dedicated serial DispatchQueue executor that isolates all blocking CoreAudio C HAL calls
/// away from Swift Concurrency's cooperative thread pool and the MainActor.
///
/// Invariant:
/// - Never invokes HAL calls synchronously from the cooperative pool.
/// - Detects reentrant dispatch via `DispatchSpecificKey` to prevent serial-queue deadlocks.
package final class HALQueueExecutor: Sendable {
    private static let queueKey = DispatchSpecificKey<Bool>()

    private let queue: DispatchQueue

    package init(label: String = "dev.audiotapkit.hal", qos: DispatchQoS = .userInitiated) {
        let q = DispatchQueue(label: label, qos: qos)
        q.setSpecific(key: Self.queueKey, value: true)
        self.queue = q
    }

    /// Returns `true` when the current execution context is running on a `HALQueueExecutor` queue.
    package static var isOnHALQueue: Bool {
        DispatchQueue.getSpecific(key: Self.queueKey) == true
    }

    /// Executes a synchronous throwing CoreAudio HAL closure on the dedicated serial HAL queue
    /// and bridges the result non-blockingly into Swift Concurrency.
    package func run<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let result = try operation()
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Executes a synchronous non-throwing CoreAudio HAL closure on the dedicated serial HAL queue.
    package func run<T: Sendable>(
        _ operation: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                let result = operation()
                continuation.resume(returning: result)
            }
        }
    }

    /// Dispatches a fire-and-forget HAL work item onto the dedicated serial queue.
    /// Useful for CoreAudio property listener callbacks and `deinit` cleanup.
    package func enqueue(_ operation: @escaping @Sendable () -> Void) {
        queue.async(execute: operation)
    }
}

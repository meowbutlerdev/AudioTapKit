import Foundation

/// Coordinates automatic recovery when `coreaudiod` crashes or restarts (Trap 4).
///
/// Invariant:
/// - Immediately invalidates dead HAL handles WITHOUT calling `AudioDeviceStop` or `Destroy*`.
/// - Rebuilds the Tap -> Aggregate -> IOProc chain with exponential backoff.
package actor DaemonRecoveryManager {
    private var isRecovering = false

    package init() {}

    /// Runs recovery once (coalescing overlapping `kAudioHardwarePropertyServiceRestarted` notifications).
    @discardableResult
    package func recover(
        maxAttempts: Int,
        initialBackoff: Duration,
        invalidateDeadHandles: @Sendable () async -> Void,
        rebuildChain: @Sendable () async throws -> Void,
        emitEvent: @Sendable (TapEvent) -> Void
    ) async -> Bool {
        guard !isRecovering else { return false }
        isRecovering = true
        defer { isRecovering = false }

        emitEvent(.daemonRestartDetected)
        await invalidateDeadHandles()

        var delay = initialBackoff
        var lastErrorDescription = "Unknown error"

        for attempt in 1...max(1, maxAttempts) {
            if attempt > 1 {
                try? await Task.sleep(for: delay)
                delay = delay * 2
            }

            if Task.isCancelled {
                return false
            }

            do {
                try await rebuildChain()
                emitEvent(.daemonRestartRecovered(attempt: attempt))
                return true
            } catch is CancellationError {
                return false
            } catch {
                if Task.isCancelled {
                    return false
                }
                lastErrorDescription = error.localizedDescription
            }
        }

        let exhausted = AudioTapError.daemonRecoveryExhausted(
            attempts: maxAttempts,
            lastError: lastErrorDescription
        )
        emitEvent(.daemonRestartFailed(error: exhausted))
        return false
    }
}

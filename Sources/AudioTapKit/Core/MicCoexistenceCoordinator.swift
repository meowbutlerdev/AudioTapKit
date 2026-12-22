import Foundation

/// Serializes physical microphone startup with an active system audio tap to prevent Trap 3
/// (macOS CoreAudio infinite hang when `AudioDeviceStart` is invoked on a physical microphone
/// while a private aggregate tap device is running).
package actor MicCoexistenceCoordinator {
    package init() {}

    /// Executes `operation` (which starts a physical microphone input device) while safely
    /// pausing the system tap IOProc before `operation` and resuming it immediately afterward,
    /// even if `operation` throws.
    package func coordinate<T: Sendable>(
        pauseTap: @Sendable () async throws -> Void,
        resumeTap: @Sendable () async throws -> Void,
        emitEvent: @Sendable (TapEvent) -> Void,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        emitEvent(.microphoneCoexistenceTransition(phase: .pausingTap))
        try await pauseTap()

        emitEvent(.microphoneCoexistenceTransition(phase: .startingMicrophone))

        let result: Result<T, Error>
        do {
            let value = try await operation()
            result = .success(value)
        } catch {
            result = .failure(error)
        }

        emitEvent(.microphoneCoexistenceTransition(phase: .resumingTap))
        do {
            try await resumeTap()
        } catch {
            // If operation succeeded, surface resume failure; if operation failed, preserve original error.
            if case .success = result {
                throw error
            }
        }
        emitEvent(.microphoneCoexistenceTransition(phase: .completed))

        return try result.get()
    }
}

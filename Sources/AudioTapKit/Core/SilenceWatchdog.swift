import Foundation

/// Monitors drained PCM chunks for sustained exact-zero silence immediately after session start.
///
/// Defends against Trap 2: macOS TCC silently returns `noErr` and streams all-zero buffers when
/// System Audio Recording permission is denied. Without depending on private TCC symbols,
/// `SilenceWatchdog` detects sustained exact-zero frames and distinguishes permission-denied
/// silent failure from active audio playback.
package struct SilenceWatchdog: Sendable, Equatable {
    package static let permissionRemediation =
        "No non-zero audio detected. Grant permission in System Settings > Privacy & Security > Screen & System Audio Recording, verify NSAudioCaptureUsageDescription is in Info.plist, and confirm the target app is outputting audio."

    package let thresholdSeconds: Double
    package private(set) var consecutiveZeroSeconds: Double = 0
    package private(set) var hasDetectedSignal: Bool = false
    package private(set) var hasEmittedWarning: Bool = false

    package init(threshold: Duration) {
        let components = threshold.components
        self.thresholdSeconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    /// Inspects an incoming `AudioChunk` and returns a `TapEvent` if a state transition occurred.
    package mutating func observe(_ chunk: AudioChunk) -> TapEvent? {
        guard chunk.frameCount > 0 else { return nil }

        if chunk.peakAmplitude > 0 {
            consecutiveZeroSeconds = 0
            if !hasDetectedSignal {
                hasDetectedSignal = true
                return .audioSignalDetected
            }
            return nil
        }

        // Exact-zero chunk
        guard !hasDetectedSignal else {
            return nil
        }

        consecutiveZeroSeconds += chunk.durationSeconds
        if !hasEmittedWarning && consecutiveZeroSeconds >= thresholdSeconds {
            hasEmittedWarning = true
            let duration = Duration.seconds(consecutiveZeroSeconds)
            return .suspectedPermissionDeniedOrSilent(
                consecutiveZeroDuration: duration,
                remediation: Self.permissionRemediation
            )
        }

        return nil
    }

    /// Observes an interval where zero frames were delivered by CoreAudio at all
    /// (observed on newer macOS releases when System Audio Recording permission is denied).
    package mutating func observeNoFrames(elapsedSeconds: Double) -> TapEvent? {
        guard elapsedSeconds > 0, !hasDetectedSignal, !hasEmittedWarning else {
            return nil
        }

        consecutiveZeroSeconds += elapsedSeconds
        if consecutiveZeroSeconds >= thresholdSeconds {
            hasEmittedWarning = true
            let duration = Duration.seconds(consecutiveZeroSeconds)
            return .suspectedPermissionDeniedOrSilent(
                consecutiveZeroDuration: duration,
                remediation: Self.permissionRemediation
            )
        }

        return nil
    }

    /// Resets watchdog state (e.g., after a `coreaudiod` daemon restart rebuild).
    package mutating func reset() {
        consecutiveZeroSeconds = 0
        hasDetectedSignal = false
        hasEmittedWarning = false
    }
}

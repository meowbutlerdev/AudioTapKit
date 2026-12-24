import Foundation

/// Diagnostic and lifecycle events emitted by `AudioTapSession.events`.
public enum TapEvent: Sendable, Equatable {
    /// Phase of a microphone coexistence transition.
    public enum MicrophoneTransitionPhase: String, Sendable, Equatable {
        case pausingTap
        case startingMicrophone
        case resumingTap
        case completed
    }

    /// Session successfully started capturing audio.
    case started(target: TapTarget, sampleRate: Double, channels: UInt32)

    /// Session stopped cleanly.
    case stopped

    /// Sustained exact-zero audio detected right after start (classic symptom of denied
    /// macOS System Audio Recording permission or a completely silent target).
    case suspectedPermissionDeniedOrSilent(
        consecutiveZeroDuration: Duration,
        remediation: String
    )

    /// First non-zero audio signal observed (clears silent-failure suspicion).
    case audioSignalDetected

    /// Lock-free ring buffer dropped frames on the real-time thread instead of blocking.
    case ringBufferOverrun(droppedFrames: UInt64, totalDroppedFrames: UInt64)

    /// Microphone coexistence coordinator paused/resumed the system tap around a mic start.
    case microphoneCoexistenceTransition(phase: MicrophoneTransitionPhase)

    /// `coreaudiod` restart detected; dead HAL handles were invalidated without destroy calls.
    case daemonRestartDetected

    /// Tap chain was successfully rebuilt after a `coreaudiod` restart.
    case daemonRestartRecovered(attempt: Int)

    /// Automatic recovery after a `coreaudiod` restart failed.
    case daemonRestartFailed(error: AudioTapError)

    /// Target process list was dynamically refreshed (e.g., new browser helper spawned).
    case targetProcessesUpdated(pids: [pid_t], objectIDs: [UInt32])

    /// System default output audio device changed.
    ///
    /// - Note: When `TapConfiguration.autoFollowDefaultOutputDevice` is `false` (default), the active
    ///   aggregate device remains bound to the default output device that was active when the session
    ///   started. Enable `autoFollowDefaultOutputDevice` to rebuild onto the new output device
    ///   automatically without closing `audioChunks` or `events`.
    case defaultOutputDeviceChanged(deviceUID: String)

    /// Active tap chain was cleanly rebuilt onto the new system default output device
    /// when `TapConfiguration.autoFollowDefaultOutputDevice` is `true`.
    case defaultOutputDeviceSwitched(deviceUID: String, sampleRate: Double, channels: UInt32)

    /// Automatic rebuild after a default output device change failed; the session has stopped.
    case defaultOutputDeviceSwitchFailed(deviceUID: String, error: AudioTapError)
}

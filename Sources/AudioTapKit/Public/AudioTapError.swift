import Foundation

/// Structured, self-remediating error type for AudioTapKit.
///
/// Every error carries a stable machine-readable `code`, an optional CoreAudio `osStatus`,
/// a human-readable `cause`, and an actionable `remediation` guide.
public struct AudioTapError: Error, LocalizedError, CustomStringConvertible, Sendable, Equatable {
    /// Machine-readable error code suitable for logging, CLI JSON output, and agent self-recovery.
    public enum Code: String, Sendable, Equatable, Codable {
        case unsupportedOSVersion = "ATK_UNSUPPORTED_OS"
        case sandboxNotSupported = "ATK_SANDBOX_NOT_SUPPORTED"
        case invalidConfiguration = "ATK_INVALID_CONFIGURATION"
        case invalidState = "ATK_INVALID_STATE"
        case targetProcessNotFound = "ATK_TARGET_PROCESS_NOT_FOUND"
        case defaultOutputDeviceUnavailable = "ATK_NO_DEFAULT_OUTPUT_DEVICE"
        case tapCreationFailed = "ATK_TAP_CREATION_FAILED"
        case aggregateDeviceCreationFailed = "ATK_AGGREGATE_CREATION_FAILED"
        case ioProcCreationFailed = "ATK_IOPROC_CREATION_FAILED"
        case ioProcStartFailed = "ATK_IOPROC_START_FAILED"
        case ioProcStopFailed = "ATK_IOPROC_STOP_FAILED"
        case ringBufferAllocationFailed = "ATK_RING_BUFFER_ALLOC_FAILED"
        case daemonRecoveryExhausted = "ATK_DAEMON_RECOVERY_EXHAUSTED"
        case microphoneCoexistenceViolation = "ATK_MIC_COEXISTENCE_VIOLATION"
        case halOperationFailed = "ATK_HAL_OPERATION_FAILED"
    }

    public let code: Code
    public let osStatus: Int32?
    public let cause: String
    public let remediation: String

    public init(
        code: Code,
        osStatus: Int32? = nil,
        cause: String,
        remediation: String
    ) {
        self.code = code
        self.osStatus = osStatus
        self.cause = cause
        self.remediation = remediation
    }

    public var errorDescription: String? {
        description
    }

    public var description: String {
        if let osStatus {
            return "[\(code.rawValue)] (OSStatus \(osStatus)) \(cause) — Remediation: \(remediation)"
        }
        return "[\(code.rawValue)] \(cause) — Remediation: \(remediation)"
    }

    // MARK: - Factory Constructors

    public static func unsupportedOSVersion(current: String) -> AudioTapError {
        AudioTapError(
            code: .unsupportedOSVersion,
            cause: "CoreAudio Process Tap requires macOS 14.4 or later (current: \(current)).",
            remediation: "Upgrade to macOS 14.4+ or guard tap usage with `if #available(macOS 14.4, *)`."
        )
    }

    public static func sandboxNotSupported() -> AudioTapError {
        AudioTapError(
            code: .sandboxNotSupported,
            cause: "AudioHardwareCreateProcessTap is not permitted inside the macOS App Sandbox.",
            remediation: "Disable com.apple.security.app-sandbox in your entitlements and distribute outside the Mac App Store (Developer ID / CLI / local agent)."
        )
    }

    public static func invalidConfiguration(_ detail: String) -> AudioTapError {
        AudioTapError(
            code: .invalidConfiguration,
            cause: "Invalid TapConfiguration: \(detail)",
            remediation: "Ensure sampleRate > 0, channels is 1 or 2, ringBufferCapacityBytes >= 1024, maxRecoveryAttempts >= 1, silenceWarningAfter/recoveryInitialBackoff/drainInterval > 0, and processListDebounce >= 0."
        )
    }

    package static func invalidConfiguration(
        _ detail: String,
        causePrefix: String,
        remediation: String
    ) -> AudioTapError {
        AudioTapError(
            code: .invalidConfiguration,
            cause: "\(causePrefix): \(detail)",
            remediation: remediation
        )
    }

    public static func invalidState(_ detail: String) -> AudioTapError {
        AudioTapError(
            code: .invalidState,
            cause: "Invalid AudioTapSession state transition: \(detail)",
            remediation: "Call `start()` only on a new idle session (create a new AudioTapSession after `stop()`), and call `coordinateMicrophoneStart` only while running."
        )
    }

    public static func targetProcessNotFound(target: String) -> AudioTapError {
        AudioTapError(
            code: .targetProcessNotFound,
            cause: "No active CoreAudio process matched target '\(target)'.",
            remediation: "Ensure the target application is running and has initialized audio, or use `.systemAudio` to capture all system output."
        )
    }

    public static func defaultOutputDeviceUnavailable(status: Int32? = nil) -> AudioTapError {
        AudioTapError(
            code: .defaultOutputDeviceUnavailable,
            osStatus: status,
            cause: "Could not resolve the system default output audio device UID.",
            remediation: "Verify an active audio output device is connected in System Settings > Sound."
        )
    }

    public static func tapCreationFailed(status: Int32) -> AudioTapError {
        AudioTapError(
            code: .tapCreationFailed,
            osStatus: status,
            cause: "AudioHardwareCreateProcessTap failed with OSStatus \(status).",
            remediation: "Verify NSAudioCaptureUsageDescription is present in Info.plist, the app is not sandboxed, and System Audio Recording permission is granted in System Settings > Privacy & Security > Screen & System Audio Recording."
        )
    }

    public static func aggregateDeviceCreationFailed(status: Int32) -> AudioTapError {
        AudioTapError(
            code: .aggregateDeviceCreationFailed,
            osStatus: status,
            cause: "AudioHardwareCreateAggregateDevice failed with OSStatus \(status).",
            remediation: "Confirm the default output device is still online and retry; previously created tap handles have been rolled back."
        )
    }

    public static func ioProcCreationFailed(status: Int32) -> AudioTapError {
        AudioTapError(
            code: .ioProcCreationFailed,
            osStatus: status,
            cause: "AudioDeviceCreateIOProcID failed with OSStatus \(status).",
            remediation: "Ensure the aggregate device is valid and not invalidated by a coreaudiod restart; created HAL handles have been rolled back."
        )
    }

    public static func ioProcStartFailed(status: Int32) -> AudioTapError {
        AudioTapError(
            code: .ioProcStartFailed,
            osStatus: status,
            cause: "AudioDeviceStart failed with OSStatus \(status).",
            remediation: "Check whether another exclusive audio device or microphone conflict occurred; created HAL handles have been rolled back."
        )
    }

    public static func ioProcStopFailed(status: Int32) -> AudioTapError {
        AudioTapError(
            code: .ioProcStopFailed,
            osStatus: status,
            cause: "AudioDeviceStop failed with OSStatus \(status).",
            remediation: "Ensure AudioDeviceStop is never called from the IOProc real-time thread."
        )
    }

    public static func ringBufferAllocationFailed() -> AudioTapError {
        AudioTapError(
            code: .ringBufferAllocationFailed,
            cause: "Failed to allocate C11 SPSC ring buffer or real-time IOProc context.",
            remediation: "Reduce ringBufferCapacityBytes in TapConfiguration and ensure available system memory."
        )
    }

    public static func daemonRecoveryExhausted(attempts: Int, lastError: String) -> AudioTapError {
        AudioTapError(
            code: .daemonRecoveryExhausted,
            cause: "Failed to rebuild audio tap after coreaudiod restart across \(attempts) attempt(s): \(lastError)",
            remediation: "Check `coreaudiod` health with `audiotap-cli doctor` and restart the session manually."
        )
    }

    public static func microphoneCoexistenceViolation(_ detail: String) -> AudioTapError {
        AudioTapError(
            code: .microphoneCoexistenceViolation,
            cause: "Microphone coexistence invariant violated: \(detail)",
            remediation: "Always wrap physical microphone activation inside `session.coordinateMicrophoneStart { ... }` while a system audio tap is active."
        )
    }

    public static func halOperationFailed(operation: String, status: Int32) -> AudioTapError {
        AudioTapError(
            code: .halOperationFailed,
            osStatus: status,
            cause: "CoreAudio HAL operation '\(operation)' failed with OSStatus \(status).",
            remediation: "Inspect OSStatus and verify CoreAudio device state via `audiotap-cli doctor --json`."
        )
    }
}

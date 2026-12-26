import Foundation

/// Configuration parameters for `AudioTapSession`.
public struct TapConfiguration: Sendable, Equatable {
    /// Controls whether tapped audio continues playing to the system output device.
    public enum MuteBehavior: Sendable, Equatable, Hashable {
        /// Tapped audio plays normally to the output device while being captured (default).
        case unmuted

        /// Tapped audio is muted on the output device while the tap is active
        /// (`CATapMuteBehavior.mutedWhenTapped`), useful for audio redirection pipelines.
        case mutedWhenTapped
    }

    /// Expected/fallback sample rate in Hz (default: 48,000 Hz).
    ///
    /// CoreAudio Process Tap captures at the default output device's native sample rate without
    /// automatic resampling; this value is used as a fallback if the HAL reports 0 Hz.
    public var sampleRate: Double

    /// Number of Float32 channels (`1` for mono mixdown or `2` for stereo mixdown; default: `2`).
    public var channels: UInt32

    /// Minimum capacity of the lock-free C11 SPSC ring buffer in bytes.
    /// Rounded up to the next power of two (default: 524,288 bytes ≈ 1.36s at 48 kHz stereo Float32).
    public var ringBufferCapacityBytes: Int

    /// Duration of continuous exact-zero frames after session start before emitting
    /// `TapEvent.suspectedPermissionDeniedOrSilent` (default: 2 seconds).
    public var silenceWarningAfter: Duration

    /// Whether to automatically invalidate dead HAL handles and rebuild the tap chain
    /// when `coreaudiod` restarts (default: `true`).
    public var autoRecoverOnDaemonRestart: Bool

    /// Maximum exponential-backoff attempts when rebuilding after a `coreaudiod` restart.
    public var maxRecoveryAttempts: Int

    /// Initial backoff delay before the first `coreaudiod` recovery attempt.
    public var recoveryInitialBackoff: Duration

    /// Polling interval for the background consumer drain loop (default: 5 ms).
    public var drainInterval: Duration

    /// Debounce interval before re-resolving browser helper processes after
    /// `kAudioHardwarePropertyProcessObjectList` notifications (default: 200 ms).
    public var processListDebounce: Duration

    /// Whether to output audio chunks as interleaved or planar Float32.
    public var outputLayout: AudioChunk.Layout

    /// Whether to automatically tear down and rebuild the active aggregate device when the
    /// system default output audio device changes (default: `false`).
    ///
    /// When `false`, `TapEvent.defaultOutputDeviceChanged` is emitted while the active aggregate
    /// device remains bound to the output device that was active when the session started.
    /// When `true`, `AudioTapSession` debounces output-device changes, cleanly tears down the
    /// previous HAL chain in reverse order, rebuilds on the new default output device while
    /// preserving stream continuity (`sequenceNumber`), and emits
    /// `TapEvent.defaultOutputDeviceSwitched` (or `.defaultOutputDeviceSwitchFailed`).
    public var autoFollowDefaultOutputDevice: Bool

    /// Debounce interval before rebuilding the tap chain after a default output device change
    /// when `autoFollowDefaultOutputDevice` is `true` (default: 250 ms).
    public var defaultOutputSwitchDebounce: Duration

    /// Controls whether tapped audio plays to the output device or is muted while captured (default: `.unmuted`).
    public var muteBehavior: MuteBehavior

    public init(
        sampleRate: Double = 48_000,
        channels: UInt32 = 2,
        ringBufferCapacityBytes: Int = 524_288,
        silenceWarningAfter: Duration = .seconds(2),
        autoRecoverOnDaemonRestart: Bool = true,
        maxRecoveryAttempts: Int = 5,
        recoveryInitialBackoff: Duration = .milliseconds(200),
        drainInterval: Duration = .milliseconds(5),
        processListDebounce: Duration = .milliseconds(200),
        outputLayout: AudioChunk.Layout = .interleaved,
        autoFollowDefaultOutputDevice: Bool = false,
        defaultOutputSwitchDebounce: Duration = .milliseconds(250),
        muteBehavior: MuteBehavior = .unmuted
    ) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.ringBufferCapacityBytes = ringBufferCapacityBytes
        self.silenceWarningAfter = silenceWarningAfter
        self.autoRecoverOnDaemonRestart = autoRecoverOnDaemonRestart
        self.maxRecoveryAttempts = maxRecoveryAttempts
        self.recoveryInitialBackoff = recoveryInitialBackoff
        self.drainInterval = drainInterval
        self.processListDebounce = processListDebounce
        self.outputLayout = outputLayout
        self.autoFollowDefaultOutputDevice = autoFollowDefaultOutputDevice
        self.defaultOutputSwitchDebounce = defaultOutputSwitchDebounce
        self.muteBehavior = muteBehavior
    }

    public func validate() throws(AudioTapError) {
        if sampleRate <= 0 || !sampleRate.isFinite {
            throw .invalidConfiguration("sampleRate must be a positive finite number (got \(sampleRate)).")
        }
        if channels != 1 && channels != 2 {
            throw .invalidConfiguration("channels must be 1 (mono) or 2 (stereo) for CoreAudio Process Tap (got \(channels)).")
        }
        if ringBufferCapacityBytes < 1024 {
            throw .invalidConfiguration("ringBufferCapacityBytes must be at least 1024 (got \(ringBufferCapacityBytes)).")
        }
        if maxRecoveryAttempts < 1 {
            throw .invalidConfiguration("maxRecoveryAttempts must be at least 1.")
        }
        if silenceWarningAfter <= .zero {
            throw .invalidConfiguration("silenceWarningAfter must be greater than zero.")
        }
        if recoveryInitialBackoff <= .zero {
            throw .invalidConfiguration("recoveryInitialBackoff must be greater than zero.")
        }
        if drainInterval <= .zero {
            throw .invalidConfiguration("drainInterval must be greater than zero.")
        }
        if processListDebounce < .zero {
            throw .invalidConfiguration("processListDebounce must be non-negative.")
        }
        if defaultOutputSwitchDebounce < .zero {
            throw .invalidConfiguration("defaultOutputSwitchDebounce must be non-negative.")
        }
    }
}

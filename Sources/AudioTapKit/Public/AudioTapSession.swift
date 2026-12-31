import Foundation

/// Main public entry point for capturing macOS system or per-application audio via CoreAudio Process Tap.
///
/// Guarantees all 5 CoreAudio runtime trap defenses structurally:
/// 1. Real-time lock-free C11 SPSC ring buffer (`CAudioTapRT`) with zero allocations on the IOProc thread.
/// 2. Silent permission-denied detection (`SilenceWatchdog`).
/// 3. Physical microphone coexistence without CoreAudio deadlocks (`coordinateMicrophoneStart`).
/// 4. Master-clock aggregate sync, multi-process browser helper resolution, and `coreaudiod` restart recovery.
/// 5. Dedicated serial `HALQueueExecutor` and Swift 6 `~Copyable` strict reverse-order teardown.
///
/// - Note: An `AudioTapSession` is single-use. Once `stop()` completes, its `audioChunks` and `events`
///   streams finish permanently; create a new `AudioTapSession` to capture again.
public final class AudioTapSession: Sendable {
    /// Lifecycle state of an `AudioTapSession`.
    public enum State: Sendable, Equatable {
        case idle
        case starting
        case running
        case recovering
        case stopped
    }

    /// Stream of captured Float32 PCM audio chunks.
    public let audioChunks: AsyncStream<AudioChunk>

    /// Stream of diagnostic and lifecycle events.
    public let events: AsyncStream<TapEvent>

    public let target: TapTarget
    public let configuration: TapConfiguration

    private let stateActor: SessionActor

    /// Creates a new `AudioTapSession` backed by the live macOS CoreAudio HAL (`macOS 14.4+`).
    @available(macOS 14.4, *)
    public convenience init(
        target: TapTarget,
        configuration: TapConfiguration = TapConfiguration()
    ) {
        self.init(
            target: target,
            configuration: configuration,
            backend: LiveCoreAudioBackend(),
            executor: HALQueueExecutor(),
            processResolver: ProcessTreeResolver()
        )
    }

    /// Creates a new `AudioTapSession` with an injectable `HALBackend` and `ProcessTreeResolver`
    /// (used for deterministic testing and internal HAL instrumentation).
    package init(
        target: TapTarget,
        configuration: TapConfiguration = TapConfiguration(),
        backend: any HALBackend,
        executor: HALQueueExecutor = HALQueueExecutor(),
        processResolver: ProcessTreeResolver = ProcessTreeResolver()
    ) {
        self.target = target
        self.configuration = configuration

        var chunkCont: AsyncStream<AudioChunk>.Continuation!
        self.audioChunks = AsyncStream(bufferingPolicy: .bufferingNewest(256)) { cont in
            chunkCont = cont
        }

        var eventCont: AsyncStream<TapEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .bufferingNewest(128)) { cont in
            eventCont = cont
        }

        self.stateActor = SessionActor(
            target: target,
            configuration: configuration,
            backend: backend,
            executor: executor,
            processResolver: processResolver,
            chunkContinuation: chunkCont,
            eventContinuation: eventCont
        )
    }

    /// Current lifecycle state of the session.
    public var state: State {
        get async { await stateActor.currentState }
    }

    /// Starts audio capture on the dedicated HAL queue and begins draining PCM chunks.
    ///
    /// May only be called while the session is `.idle`. If `start()` throws before capture
    /// begins, the session returns to `.idle` so you may retry; after `stop()`, create a new session.
    public func start() async throws {
        try await stateActor.start()
    }

    /// Stops audio capture in strict reverse HAL order, cancels background tasks, and finishes streams.
    public func stop() async {
        await stateActor.stop()
    }

    /// Safely starts a physical microphone input device while this system audio tap is active
    /// by pausing the tap IOProc on `HALQueueExecutor`, running `operation`, and resuming the tap.
    public func coordinateMicrophoneStart<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await stateActor.coordinateMicrophoneStart(operation)
    }

    package func setOnEarlyFormatNotificationRetained(_ hook: (@Sendable () -> Void)?) async {
        await stateActor.setOnEarlyFormatNotificationRetained(hook)
    }
}

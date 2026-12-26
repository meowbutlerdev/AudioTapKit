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
}

// MARK: - Internal Session Actor

/// Box holding a `~Copyable` `OwnedHALHandles` instance on the HAL queue.
///
/// Invariant: All accesses to `handles` are performed exclusively inside `HALQueueExecutor.run`
/// or `HALQueueExecutor.enqueue`, which execute on a serial `DispatchQueue`.
private final class HALHandleSlot: @unchecked Sendable {
    private var handles: OwnedHALHandles?

    func store(_ newHandles: consuming OwnedHALHandles) {
        handles = consume newHandles
    }

    var activeTapID: HALObjectID? {
        handles?.tap.tapObjectID
    }

    func pauseIOProc(using backend: any HALBackend) throws {
        try handles?.pauseIOProc(using: backend)
    }

    func resumeIOProc(using backend: any HALBackend) throws {
        try handles?.resumeIOProc(using: backend)
    }

    func teardown(using backend: any HALBackend) {
        if let existing = handles.take() {
            existing.teardown(using: backend)
        }
    }

    func invalidateWithoutDestroy(using backend: any HALBackend) {
        if let existing = handles.take() {
            let deadIOProc = existing.ioProc
            existing.invalidateWithoutDestroy()
            backend.discardDeadIOProc(ioProc: deadIOProc)
        }
    }
}

private actor SessionActor {
    private let target: TapTarget
    private let configuration: TapConfiguration
    private let backend: any HALBackend
    private let executor: HALQueueExecutor
    private let processResolver: ProcessTreeResolver
    private let chunkContinuation: AsyncStream<AudioChunk>.Continuation
    private let eventContinuation: AsyncStream<TapEvent>.Continuation

    private let micCoordinator = MicCoexistenceCoordinator()
    private let recoveryManager = DaemonRecoveryManager()
    private let handleSlot = HALHandleSlot()

    private var state: AudioTapSession.State = .idle
    private var bufferBox: RTBufferBox?
    private var drainLoop: DrainLoop?
    private var drainCleanupTask: Task<UInt64, Never>?
    private var listenerToken: HALListenerToken?
    private var processDebounceTask: Task<Void, Never>?
    private var outputSwitchDebounceTask: Task<Void, Never>?
    private var outputSwitchTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var isSwitchingOutputDevice: Bool = false
    private var isCoordinatingMicrophone: Bool = false
    private var pendingOutputDeviceSwitch: Bool = false
    private var currentMasterClockDeviceUID: String?
    private var lastResolvedObjectIDs: [HALObjectID] = []
    private var nextSequenceNumber: UInt64 = 0

    init(
        target: TapTarget,
        configuration: TapConfiguration,
        backend: any HALBackend,
        executor: HALQueueExecutor,
        processResolver: ProcessTreeResolver,
        chunkContinuation: AsyncStream<AudioChunk>.Continuation,
        eventContinuation: AsyncStream<TapEvent>.Continuation
    ) {
        self.target = target
        self.configuration = configuration
        self.backend = backend
        self.executor = executor
        self.processResolver = processResolver
        self.chunkContinuation = chunkContinuation
        self.eventContinuation = eventContinuation
    }

    deinit {
        // Safety net if the session is released without an explicit `await session.stop()`.
        processDebounceTask?.cancel()
        outputSwitchDebounceTask?.cancel()
        outputSwitchTask?.cancel()
        recoveryTask?.cancel()
        drainLoop?.cancel()
        let box = bufferBox
        box?.setActive(false)
        let token = listenerToken
        let backendRef = backend
        let slot = handleSlot
        executor.enqueue {
            withExtendedLifetime(box) {
                if let token {
                    backendRef.removeSystemListeners(token: token)
                }
                slot.teardown(using: backendRef)
            }
        }
        chunkContinuation.finish()
        eventContinuation.finish()
    }

    var currentState: AudioTapSession.State {
        state
    }

    func start() async throws {
        guard state == .idle else {
            throw AudioTapError.invalidState("Cannot start session from state \(state).")
        }
        try configuration.validate()

        state = .starting

        do {
            let (_, effectiveSampleRate, effectiveChannels) = try await buildAndStartChain()
            guard state == .starting else {
                throw AudioTapError.invalidState("Session was stopped while starting.")
            }
            try await installListeners()
            guard state == .starting else {
                throw AudioTapError.invalidState("Session was stopped while starting.")
            }
            state = .running
            eventContinuation.yield(
                .started(
                    target: target,
                    sampleRate: effectiveSampleRate,
                    channels: effectiveChannels
                )
            )
        } catch {
            await cleanupAfterFailedStart()
            if state == .starting {
                state = .idle
            }
            throw error
        }
    }

    func stop() async {
        guard state != .stopped && state != .idle else {
            return
        }
        state = .stopped

        processDebounceTask?.cancel()
        processDebounceTask = nil
        outputSwitchDebounceTask?.cancel()
        outputSwitchDebounceTask = nil
        pendingOutputDeviceSwitch = false
        let activeSwitch = outputSwitchTask
        outputSwitchTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil

        if let activeSwitch {
            activeSwitch.cancel()
            await activeSwitch.value
        }

        if let token = listenerToken {
            listenerToken = nil
            let backendRef = backend
            await executor.run {
                backendRef.removeSystemListeners(token: token)
            }
        }

        // 1. Disable RT writes & tear down HAL chain in strict reverse order on HAL queue
        bufferBox?.setActive(false)
        let backendRef = backend
        let slot = handleSlot
        await executor.run {
            slot.teardown(using: backendRef)
        }

        // 2. Stop consumer drain loop and free C11 ring buffer safely
        await stopDrainLoopAndDestroyBuffer()

        eventContinuation.yield(.stopped)
        chunkContinuation.finish()
        eventContinuation.finish()
    }

    func coordinateMicrophoneStart<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard state == .running else {
            throw AudioTapError.invalidState("Session must be running before coordinating microphone start (current: \(state)).")
        }
        guard !isSwitchingOutputDevice else {
            throw AudioTapError.invalidState("Cannot coordinate microphone start while switching default output device.")
        }
        guard !isCoordinatingMicrophone else {
            throw AudioTapError.invalidState("Microphone coexistence transition is already in progress.")
        }

        isCoordinatingMicrophone = true
        defer {
            isCoordinatingMicrophone = false
            if pendingOutputDeviceSwitch, state == .running {
                scheduleImmediateOutputDeviceSwitch()
            }
        }

        let backendRef = backend
        let exec = executor
        let slot = handleSlot
        let eventCont = eventContinuation

        return try await micCoordinator.coordinate(
            pauseTap: {
                try await exec.run {
                    try slot.pauseIOProc(using: backendRef)
                }
            },
            resumeTap: {
                try await exec.run {
                    try slot.resumeIOProc(using: backendRef)
                }
            },
            emitEvent: { event in
                eventCont.yield(event)
            },
            operation: operation
        )
    }

    // MARK: - Chain Construction & Listeners

    @discardableResult
    private func buildAndStartChain() async throws -> (deviceUID: String, sampleRate: Double, channels: UInt32) {
        let backendRef = backend
        let resolver = processResolver
        let targetRef = target
        let config = configuration
        let slot = handleSlot

        let (defaultUID, resolved, actualFormat, newBufferBox): (String, ResolvedTapTarget, HALStreamFormat, RTBufferBox) =
            try await executor.run {
                let defaultUID = try backendRef.defaultOutputDeviceUID()
                let processes = try backendRef.listAudioProcesses()
                let resolved = try resolver.resolve(target: targetRef, audioProcesses: processes)

                let tapSpec = HALTapSpec(
                    target: targetRef,
                    processObjectIDs: resolved.processObjectIDs,
                    isExclusive: resolved.isExclusive,
                    sampleRate: config.sampleRate,
                    channels: config.channels,
                    muteBehavior: config.muteBehavior
                )

                var createdBox: RTBufferBox?
                let handles = try OwnedHALHandles.createAndStart(
                    using: backendRef,
                    tapSpec: tapSpec,
                    masterClockDeviceUID: defaultUID,
                    rtContextProvider: { streamFormat in
                        let effectiveChannels = streamFormat.channels > 0 ? streamFormat.channels : config.channels
                        let box = try RTBufferBox(
                            capacityBytes: config.ringBufferCapacityBytes,
                            channels: effectiveChannels,
                            isNonInterleaved: streamFormat.isNonInterleaved
                        )
                        createdBox = box
                        return box.rtContext
                    }
                )

                let format = handles.streamFormat
                slot.store(handles)
                return (defaultUID, resolved, format, createdBox!)
            }

        currentMasterClockDeviceUID = defaultUID
        lastResolvedObjectIDs = resolved.processObjectIDs
        bufferBox = newBufferBox

        let effectiveSampleRate = actualFormat.sampleRate > 0 ? actualFormat.sampleRate : configuration.sampleRate
        let effectiveChannels = actualFormat.channels > 0 ? actualFormat.channels : configuration.channels

        drainLoop = DrainLoop(
            bufferBox: newBufferBox,
            sampleRate: effectiveSampleRate,
            channels: effectiveChannels,
            layout: configuration.outputLayout,
            drainInterval: configuration.drainInterval,
            silenceWarningAfter: configuration.silenceWarningAfter,
            startingSequence: nextSequenceNumber,
            chunkContinuation: chunkContinuation,
            eventContinuation: eventContinuation
        )

        return (defaultUID, effectiveSampleRate, effectiveChannels)
    }

    private func installListeners() async throws {
        if let existingToken = listenerToken {
            listenerToken = nil
            let backendRef = backend
            await executor.run {
                backendRef.removeSystemListeners(token: existingToken)
            }
        }

        let backendRef = backend
        let onProcessListChanged: @Sendable () -> Void = { [weak self] in
            Task { await self?.handleProcessListChanged() }
        }
        let onDefaultOutputChanged: @Sendable () -> Void = { [weak self] in
            Task { await self?.handleDefaultOutputChanged() }
        }
        let onServiceRestarted: @Sendable () -> Void = { [weak self] in
            Task { await self?.handleServiceRestarted() }
        }
        let token = try await executor.run {
            try backendRef.installSystemListeners(
                onProcessListChanged: onProcessListChanged,
                onDefaultOutputChanged: onDefaultOutputChanged,
                onServiceRestarted: onServiceRestarted
            )
        }
        listenerToken = token
    }

    private func stopDrainLoopAndDestroyBuffer() async {
        if let existingCleanup = drainCleanupTask {
            _ = await existingCleanup.value
            return
        }
        guard drainLoop != nil || bufferBox != nil else { return }
        let loop = drainLoop
        let box = bufferBox
        drainLoop = nil
        bufferBox = nil

        let cleanup = Task<UInt64, Never> {
            let finalSeq: UInt64
            if let loop {
                finalSeq = await loop.stopAndWait()
            } else {
                finalSeq = 0
            }
            box?.destroy()
            return finalSeq
        }
        drainCleanupTask = cleanup
        let seq = await cleanup.value
        if seq > nextSequenceNumber {
            nextSequenceNumber = seq
        }
        drainCleanupTask = nil
    }

    private func cleanupChainOnly() async {
        bufferBox?.setActive(false)
        let backendRef = backend
        let slot = handleSlot
        await executor.run {
            slot.teardown(using: backendRef)
        }
        await stopDrainLoopAndDestroyBuffer()
    }

    private func cleanupAfterFailedStart() async {
        if let token = listenerToken {
            listenerToken = nil
            let backendRef = backend
            await executor.run {
                backendRef.removeSystemListeners(token: token)
            }
        }
        await cleanupChainOnly()
    }

    // MARK: - Dynamic HAL Event Handlers

    private func handleProcessListChanged() {
        guard state == .running else { return }
        switch target {
        case .systemAudio:
            return
        case .application, .applications, .process, .excluding:
            break
        }

        processDebounceTask?.cancel()
        let debounce = configuration.processListDebounce
        processDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await self?.refreshTargetProcesses()
        }
    }

    private func refreshTargetProcesses() async {
        guard state == .running else { return }

        let backendRef = backend
        let resolver = processResolver
        let targetRef = target
        let slot = handleSlot
        let previousIDs = lastResolvedObjectIDs

        let updated: ResolvedTapTarget? = await executor.run {
            guard let tapID = slot.activeTapID else { return nil }
            guard let processes = try? backendRef.listAudioProcesses() else { return nil }
            guard let resolved = try? resolver.resolve(target: targetRef, audioProcesses: processes) else {
                return nil
            }
            guard resolved.processObjectIDs != previousIDs else { return nil }
            do {
                try backendRef.updateTapProcesses(
                    tapID: tapID,
                    processObjectIDs: resolved.processObjectIDs,
                    isExclusive: resolved.isExclusive
                )
                return resolved
            } catch {
                return nil
            }
        }

        if let updated {
            lastResolvedObjectIDs = updated.processObjectIDs
            eventContinuation.yield(
                .targetProcessesUpdated(pids: updated.matchedPIDs, objectIDs: updated.processObjectIDs)
            )
        }
    }

    private func handleDefaultOutputChanged() async {
        guard state == .running else { return }
        let backendRef = backend
        let newUID: String? = await executor.run {
            try? backendRef.defaultOutputDeviceUID()
        }
        guard let newUID else { return }
        eventContinuation.yield(.defaultOutputDeviceChanged(deviceUID: newUID))

        guard configuration.autoFollowDefaultOutputDevice else { return }
        guard newUID != currentMasterClockDeviceUID else { return }

        // Keep debounce cancellation separate from active rebuild ownership.
        outputSwitchDebounceTask?.cancel()
        let debounce = configuration.defaultOutputSwitchDebounce
        outputSwitchDebounceTask = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard !Task.isCancelled else { return }
            await self?.scheduleImmediateOutputDeviceSwitch()
        }
    }

    private func scheduleImmediateOutputDeviceSwitch() {
        guard state == .running else { return }
        // Acquire switch ownership synchronously BEFORE any suspension point.
        if isSwitchingOutputDevice || isCoordinatingMicrophone {
            pendingOutputDeviceSwitch = true
            return
        }
        isSwitchingOutputDevice = true
        pendingOutputDeviceSwitch = false
        outputSwitchTask = Task { [weak self] in
            await self?.runOutputDeviceSwitchLoop()
        }
    }

    private func runOutputDeviceSwitchLoop() async {
        defer {
            isSwitchingOutputDevice = false
            outputSwitchTask = nil
        }

        while state == .running && !Task.isCancelled {
            if isCoordinatingMicrophone {
                pendingOutputDeviceSwitch = true
                return
            }

            let backendRef = backend
            let latestUID: String? = await executor.run {
                try? backendRef.defaultOutputDeviceUID()
            }
            guard state == .running, !Task.isCancelled else { return }
            guard let targetUID = latestUID, targetUID != currentMasterClockDeviceUID else {
                if pendingOutputDeviceSwitch {
                    pendingOutputDeviceSwitch = false
                    continue
                }
                return
            }
            if isCoordinatingMicrophone {
                pendingOutputDeviceSwitch = true
                return
            }

            pendingOutputDeviceSwitch = false
            processDebounceTask?.cancel()
            processDebounceTask = nil

            // 1. Cleanly tear down the active HAL chain in strict reverse order while keeping system listeners intact.
            await cleanupChainOnly()
            guard state == .running, !Task.isCancelled else { return }

            // 2. Rebuild the tap & aggregate device on the new default output device.
            do {
                let (switchedUID, effectiveSampleRate, effectiveChannels) = try await buildAndStartChain()
                guard state == .running, !Task.isCancelled else {
                    await cleanupChainOnly()
                    return
                }
                eventContinuation.yield(
                    .defaultOutputDeviceSwitched(
                        deviceUID: switchedUID,
                        sampleRate: effectiveSampleRate,
                        channels: effectiveChannels
                    )
                )
            } catch {
                guard state == .running else { return }
                await cleanupAfterFailedStart()
                state = .stopped
                let tapError = (error as? AudioTapError) ?? .halOperationFailed(
                    operation: "defaultOutputDeviceSwitch",
                    status: -1
                )
                eventContinuation.yield(.defaultOutputDeviceSwitchFailed(deviceUID: targetUID, error: tapError))
                eventContinuation.yield(.stopped)
                chunkContinuation.finish()
                eventContinuation.finish()
                return
            }

            if !pendingOutputDeviceSwitch {
                return
            }
        }
    }

    private func handleServiceRestarted() async {
        guard state == .running else { return }
        outputSwitchDebounceTask?.cancel()
        outputSwitchDebounceTask = nil
        pendingOutputDeviceSwitch = false
        let activeSwitch = outputSwitchTask
        outputSwitchTask = nil
        if let activeSwitch {
            activeSwitch.cancel()
            await activeSwitch.value
        }
        guard state == .running else { return }
        guard configuration.autoRecoverOnDaemonRestart else {
            state = .stopped
            processDebounceTask?.cancel()
            processDebounceTask = nil
            eventContinuation.yield(.daemonRestartDetected)
            await invalidateDeadChainWithoutDestroy()
            eventContinuation.yield(.stopped)
            chunkContinuation.finish()
            eventContinuation.finish()
            return
        }

        state = .recovering
        let maxAttempts = configuration.maxRecoveryAttempts
        let initialBackoff = configuration.recoveryInitialBackoff
        let manager = recoveryManager
        let eventCont = eventContinuation

        recoveryTask = Task { [weak self] in
            let recovered = await manager.recover(
                maxAttempts: maxAttempts,
                initialBackoff: initialBackoff,
                invalidateDeadHandles: { [weak self] in
                    await self?.invalidateDeadChainWithoutDestroy()
                },
                rebuildChain: { [weak self] in
                    guard let self else { throw CancellationError() }
                    try await self.rebuildChainIfRecovering()
                },
                emitEvent: { event in
                    eventCont.yield(event)
                }
            )
            await self?.finishRecovery(recovered: recovered)
        }
    }

    private func rebuildChainIfRecovering() async throws {
        guard state == .recovering, !Task.isCancelled else {
            throw CancellationError()
        }
        _ = try await buildAndStartChain()
        guard state == .recovering, !Task.isCancelled else {
            await cleanupAfterFailedStart()
            throw CancellationError()
        }
        try await installListeners()
    }

    private func finishRecovery(recovered: Bool) {
        recoveryTask = nil
        guard state == .recovering else { return }
        if recovered {
            state = .running
        } else {
            state = .stopped
            eventContinuation.yield(.stopped)
            chunkContinuation.finish()
            eventContinuation.finish()
        }
    }

    /// Discards dead HAL handles after `coreaudiod` restart WITHOUT calling `AudioDeviceStop` or `Destroy*`.
    private func invalidateDeadChainWithoutDestroy() async {
        bufferBox?.setActive(false)
        let deadToken = listenerToken
        listenerToken = nil
        let backendRef = backend
        let slot = handleSlot
        await executor.run {
            if let deadToken {
                backendRef.discardDeadSystemListeners(token: deadToken)
            }
            slot.invalidateWithoutDestroy(using: backendRef)
        }
        await stopDrainLoopAndDestroyBuffer()
    }
}

import Foundation

/// Box holding a `~Copyable` `OwnedHALHandles` instance on the HAL queue.
///
/// Invariant: All accesses to `handles` are performed exclusively inside `HALQueueExecutor.run`
/// or `HALQueueExecutor.enqueue`, which execute on a serial `DispatchQueue`.
final class HALHandleSlot: @unchecked Sendable {
    private var handles: OwnedHALHandles?
    private var formatReadSequence: UInt64 = 0

    func store(_ newHandles: consuming OwnedHALHandles) {
        precondition(handles == nil, "HALHandleSlot.store called while previous OwnedHALHandles were still active.")
        handles = consume newHandles
        formatReadSequence = 0
    }

    func nextFormatReadSequence() -> UInt64 {
        formatReadSequence &+= 1
        return formatReadSequence
    }

    var activeTapID: HALObjectID? {
        handles?.tap.tapObjectID
    }

    var activeAggregateDeviceID: HALObjectID? {
        handles?.aggregate.deviceID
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

actor SessionActor {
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
    private var deviceFormatListener: (deviceID: HALObjectID, token: HALListenerToken)?
    private var processDebounceTask: Task<Void, Never>?
    private var outputSwitchDebounceTask: Task<Void, Never>?
    private var outputSwitchTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var isSwitchingOutputDevice: Bool = false
    private var isCoordinatingMicrophone: Bool = false
    private var isInstallingDeviceFormatListener: Bool = false
    private var pendingDeviceFormatRefresh: Bool = false
    private var pendingOutputDeviceSwitch: Bool = false
    private var pendingProcessRefreshAfterRecovery: Bool = false
    private var currentMasterClockDeviceUID: String?
    private var currentSampleRate: Double = 0
    private var lastAppliedFormatRefreshSequence: UInt64 = 0
    private var onEarlyFormatNotificationRetained: (@Sendable () -> Void)?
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
        let formatListener = deviceFormatListener
        let backendRef = backend
        let slot = handleSlot
        executor.enqueue {
            withExtendedLifetime(box) {
                if let formatListener {
                    backendRef.removeDeviceFormatListener(deviceID: formatListener.deviceID, token: formatListener.token)
                }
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

    func setOnEarlyFormatNotificationRetained(_ hook: (@Sendable () -> Void)?) {
        onEarlyFormatNotificationRetained = hook
    }

    func start() async throws {
        guard state == .idle else {
            throw AudioTapError.invalidState("Cannot start session from state \(state).")
        }
        try configuration.validate()

        state = .starting

        do {
            let (_, _, effectiveChannels) = try await buildAndStartChain()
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
                    sampleRate: currentSampleRate,
                    channels: effectiveChannels
                )
            )
            if target != .systemAudio {
                await refreshTargetProcesses()
            }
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
        pendingProcessRefreshAfterRecovery = false
        let activeSwitch = outputSwitchTask
        outputSwitchTask = nil
        let activeRecovery = recoveryTask
        recoveryTask = nil

        if let activeSwitch {
            activeSwitch.cancel()
            await activeSwitch.value
        }

        if let activeRecovery {
            activeRecovery.cancel()
            await activeRecovery.value
        }

        if let token = listenerToken {
            listenerToken = nil
            let backendRef = backend
            await executor.run {
                backendRef.removeSystemListeners(token: token)
            }
        }

        // 1. Remove device format listener, disable RT writes & tear down HAL chain in strict reverse order
        let formatListener = deviceFormatListener
        deviceFormatListener = nil
        bufferBox?.setActive(false)
        let backendRef = backend
        let slot = handleSlot
        await executor.run {
            if let formatListener {
                backendRef.removeDeviceFormatListener(deviceID: formatListener.deviceID, token: formatListener.token)
            }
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
        let loopRef = drainLoop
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
                    if let aggregateID = slot.activeAggregateDeviceID,
                       let refreshed = try? backendRef.deviceInputStreamFormat(deviceID: aggregateID),
                       refreshed.sampleRate > 0,
                       refreshed.sampleRate.isFinite {
                        loopRef?.updateSampleRate(refreshed.sampleRate)
                    }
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
                let resolved: ResolvedTapTarget
                if targetRef == .systemAudio {
                    resolved = ResolvedTapTarget(processObjectIDs: [], matchedPIDs: [], isExclusive: true)
                } else {
                    let processes = try backendRef.listAudioProcesses()
                    resolved = try resolver.resolve(target: targetRef, audioProcesses: processes)
                }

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

        let initialSampleRate = actualFormat.sampleRate > 0 ? actualFormat.sampleRate : configuration.sampleRate
        let effectiveChannels = actualFormat.channels > 0 ? actualFormat.channels : configuration.channels
        currentSampleRate = initialSampleRate
        lastAppliedFormatRefreshSequence = 0

        let createdLoop = DrainLoop(
            bufferBox: newBufferBox,
            sampleRate: initialSampleRate,
            channels: effectiveChannels,
            layout: configuration.outputLayout,
            drainInterval: configuration.drainInterval,
            silenceWarningAfter: configuration.silenceWarningAfter,
            startingSequence: nextSequenceNumber,
            chunkContinuation: chunkContinuation,
            eventContinuation: eventContinuation
        )
        drainLoop = createdLoop

        let onFormatChanged: @Sendable () -> Void = { [weak self] in
            Task { await self?.handleAggregateFormatChanged() }
        }
        isInstallingDeviceFormatListener = true
        pendingDeviceFormatRefresh = false
        defer { isInstallingDeviceFormatListener = false }
        do {
            // Subscribe-and-refresh handshake: install the device format listener and immediately
            // re-read the live sample rate on the HAL queue so any rate shift between chain creation
            // and listener installation is reconciled.
            let installed: (deviceID: HALObjectID, token: HALListenerToken, refreshedRate: Double?)? = try await executor.run {
                guard let aggregateID = slot.activeAggregateDeviceID else { return nil }
                let token = try backendRef.installDeviceFormatListener(
                    deviceID: aggregateID,
                    onFormatChanged: onFormatChanged
                )
                let refreshed: Double?
                if let format = try? backendRef.deviceInputStreamFormat(deviceID: aggregateID),
                   format.sampleRate > 0,
                   format.sampleRate.isFinite {
                    refreshed = format.sampleRate
                } else {
                    refreshed = nil
                }
                return (aggregateID, token, refreshed)
            }
            if let installed {
                deviceFormatListener = (installed.deviceID, installed.token)
                isInstallingDeviceFormatListener = false
                if let refreshedRate = installed.refreshedRate,
                   drainLoop === createdLoop,
                   lastAppliedFormatRefreshSequence == 0 {
                    currentSampleRate = refreshedRate
                    createdLoop.updateSampleRate(refreshedRate)
                }
                if pendingDeviceFormatRefresh {
                    pendingDeviceFormatRefresh = false
                    await refreshActiveSampleRate(
                        expectedLoop: createdLoop,
                        expectedAggregateID: installed.deviceID
                    )
                }
            }
        } catch {
            isInstallingDeviceFormatListener = false
            pendingDeviceFormatRefresh = false
            await cleanupChainOnly()
            throw error
        }

        return (defaultUID, currentSampleRate, effectiveChannels)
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
        isInstallingDeviceFormatListener = false
        pendingDeviceFormatRefresh = false
        let formatListener = deviceFormatListener
        deviceFormatListener = nil
        bufferBox?.setActive(false)
        let backendRef = backend
        let slot = handleSlot
        await executor.run {
            if let formatListener {
                backendRef.removeDeviceFormatListener(deviceID: formatListener.deviceID, token: formatListener.token)
            }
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
        switch target {
        case .systemAudio:
            return
        case .application, .applications, .process, .excluding:
            break
        }
        if state == .recovering {
            pendingProcessRefreshAfterRecovery = true
            return
        }
        guard state == .running else { return }

        processDebounceTask?.cancel()
        let debounce = configuration.processListDebounce
        processDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await self?.refreshTargetProcesses()
        }
    }

    private enum ProcessRefreshOutcome: Sendable {
        case unchanged
        case updated(ResolvedTapTarget)
        case failed
    }

    private func refreshTargetProcesses(retryAttempt: Int = 0, allowRecovering: Bool = false) async {
        guard state == .running || (allowRecovering && state == .recovering) else { return }

        let backendRef = backend
        let resolver = processResolver
        let targetRef = target
        let slot = handleSlot
        let previousIDs = lastResolvedObjectIDs

        let outcome: ProcessRefreshOutcome = await executor.run {
            guard let tapID = slot.activeTapID else { return .unchanged }
            guard let processes = try? backendRef.listAudioProcesses() else { return .failed }
            guard let resolved = try? resolver.resolve(target: targetRef, audioProcesses: processes) else {
                return .unchanged
            }
            guard resolved.processObjectIDs != previousIDs else { return .unchanged }
            do {
                try backendRef.updateTapProcesses(
                    tapID: tapID,
                    processObjectIDs: resolved.processObjectIDs,
                    isExclusive: resolved.isExclusive
                )
                return .updated(resolved)
            } catch {
                return .failed
            }
        }

        switch outcome {
        case .updated(let updated):
            lastResolvedObjectIDs = updated.processObjectIDs
            eventContinuation.yield(
                .targetProcessesUpdated(pids: updated.matchedPIDs, objectIDs: updated.processObjectIDs)
            )
        case .failed:
            // For .excluding targets, retry transient HAL update failures with bounded backoff
            // instead of silently failing open and continuing to capture excluded processes.
            if case .excluding = target, retryAttempt < 3 {
                if state == .running {
                    let nextAttempt = retryAttempt + 1
                    processDebounceTask?.cancel()
                    processDebounceTask = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(100))
                        guard !Task.isCancelled else { return }
                        await self?.refreshTargetProcesses(retryAttempt: nextAttempt)
                    }
                } else if allowRecovering && state == .recovering {
                    pendingProcessRefreshAfterRecovery = true
                }
            }
        case .unchanged:
            break
        }
    }

    private func handleAggregateFormatChanged() async {
        guard state == .running || state == .starting || state == .recovering else { return }
        if isInstallingDeviceFormatListener {
            pendingDeviceFormatRefresh = true
            onEarlyFormatNotificationRetained?()
            return
        }
        guard let expectedLoop = drainLoop,
              let expectedAggregateID = deviceFormatListener?.deviceID else {
            return
        }
        await refreshActiveSampleRate(
            expectedLoop: expectedLoop,
            expectedAggregateID: expectedAggregateID
        )
    }

    private func refreshActiveSampleRate(
        expectedLoop: DrainLoop,
        expectedAggregateID: HALObjectID
    ) async {
        let backendRef = backend
        let slot = handleSlot
        let result: (rate: Double, sequence: UInt64)? = await executor.run {
            guard slot.activeAggregateDeviceID == expectedAggregateID,
                  let format = try? backendRef.deviceInputStreamFormat(deviceID: expectedAggregateID),
                  format.sampleRate > 0,
                  format.sampleRate.isFinite else {
                return nil
            }
            return (format.sampleRate, slot.nextFormatReadSequence())
        }
        guard let result,
              (state == .running || state == .starting || state == .recovering),
              drainLoop === expectedLoop,
              result.sequence > lastAppliedFormatRefreshSequence else {
            return
        }
        lastAppliedFormatRefreshSequence = result.sequence
        currentSampleRate = result.rate
        expectedLoop.updateSampleRate(result.rate)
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
                let (switchedUID, _, effectiveChannels) = try await buildAndStartChain()
                guard state == .running, !Task.isCancelled else {
                    await cleanupChainOnly()
                    return
                }
                eventContinuation.yield(
                    .defaultOutputDeviceSwitched(
                        deviceUID: switchedUID,
                        sampleRate: currentSampleRate,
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
        do {
            try await installListeners()
        } catch {
            await cleanupChainOnly()
            throw error
        }
        guard state == .recovering, !Task.isCancelled else {
            await cleanupAfterFailedStart()
            throw CancellationError()
        }
        if target != .systemAudio {
            await refreshTargetProcesses(allowRecovering: true)
        }
    }

    private func finishRecovery(recovered: Bool) {
        recoveryTask = nil
        guard state == .recovering else { return }
        if recovered {
            state = .running
            if pendingProcessRefreshAfterRecovery {
                pendingProcessRefreshAfterRecovery = false
                processDebounceTask?.cancel()
                processDebounceTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { return }
                    await self?.refreshTargetProcesses(retryAttempt: 1)
                }
            }
        } else {
            pendingProcessRefreshAfterRecovery = false
            state = .stopped
            eventContinuation.yield(.stopped)
            chunkContinuation.finish()
            eventContinuation.finish()
        }
    }

    /// Discards dead HAL handles after `coreaudiod` restart WITHOUT calling `AudioDeviceStop` or `Destroy*`.
    private func invalidateDeadChainWithoutDestroy() async {
        isInstallingDeviceFormatListener = false
        pendingDeviceFormatRefresh = false
        bufferBox?.setActive(false)
        let deadToken = listenerToken
        listenerToken = nil
        let deadFormatListener = deviceFormatListener
        deviceFormatListener = nil
        let backendRef = backend
        let slot = handleSlot
        await executor.run {
            if let deadFormatListener {
                backendRef.discardDeadDeviceFormatListener(token: deadFormatListener.token)
            }
            if let deadToken {
                backendRef.discardDeadSystemListeners(token: deadToken)
            }
            slot.invalidateWithoutDestroy(using: backendRef)
        }
        await stopDrainLoopAndDestroyBuffer()
    }
}

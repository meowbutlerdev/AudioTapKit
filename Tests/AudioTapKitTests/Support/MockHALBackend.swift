import AudioTapKit
import CAudioTapRT
import CoreAudio
import Foundation
import Synchronization

/// Deterministic CoreAudio HAL simulator for testing all 5 runtime traps without live hardware or TCC permissions.
final class MockHALBackend: HALBackend, @unchecked Sendable {
    enum Operation: Equatable, Sendable {
        case defaultOutputDeviceUID
        case listAudioProcesses
        case createProcessTap
        case createAggregateDevice(HALAggregateSpec)
        case deviceInputStreamFormat(HALObjectID)
        case createIOProc(HALObjectID)
        case startIOProc(HALObjectID)
        case stopIOProc(HALObjectID)
        case destroyIOProc(HALObjectID)
        case destroyAggregateDevice(HALObjectID)
        case destroyProcessTap(HALObjectID)
        case updateTapProcesses(HALObjectID, [HALObjectID], Bool)
        case startPhysicalMicrophone
    }

    enum FailStage: Sendable {
        case createProcessTap
        case createAggregateDevice
        case createIOProc
        case startIOProc
    }

    private struct State {
        var operations: [Operation] = []
        var createdTapSpecs: [HALTapSpec] = []
        var offHALQueueViolations: [String] = []
        var mainThreadViolations: [String] = []
        var deadHandleDestroyViolations: [String] = []

        var nextObjectID: HALObjectID = 100
        var nextIOProcAddress: UInt = 0x1000

        var defaultOutputUID: String = "BuiltInSpeakerDevice"
        var processes: [HALProcessInfo] = []
        var streamFormat: HALStreamFormat = .init(sampleRate: 48_000, channels: 2, isNonInterleaved: false)

        var activeTapIDs: Set<HALObjectID> = []
        var activeAggregateIDs: Set<HALObjectID> = []
        var activeIOProcs: [HALObjectID: HALIOProcToken] = [:]
        var runningDevices: Set<HALObjectID> = []

        var deadObjectIDs: Set<HALObjectID> = []
        var deadListenerTokens: Set<HALListenerToken> = []
        var deadDeviceFormatListenerTokens: Set<HALListenerToken> = []
        var discardedDeadIOProcCount: Int = 0
        var discardedDeadListenerCount: Int = 0
        var discardedDeadDeviceFormatListenerCount: Int = 0
        var attachedRTContext: OpaquePointer?

        var failStage: FailStage?
        var remainingStartFailures: Int = 0
        var remainingListenerInstallFailures: Int = 0
        var remainingDeviceFormatListenerInstallFailures: Int = 0
        var remainingUpdateTapProcessesFailures: Int = 0
        var createTapDelay: Duration? = nil
        var createTapGate: (entered: DispatchSemaphore, release: DispatchSemaphore)? = nil
        var onDeviceFormatInstallRefresh: (@Sendable () -> Void)? = nil

        var listeners: [HALListenerToken: (
            onProcessListChanged: @Sendable () -> Void,
            onDefaultOutputChanged: @Sendable () -> Void,
            onServiceRestarted: @Sendable () -> Void
        )] = [:]
        var deviceFormatListeners: [HALListenerToken: (deviceID: HALObjectID, onFormatChanged: @Sendable () -> Void)] = [:]
    }

    private let lock = NSLock()
    private var state = State()

    init(
        defaultOutputUID: String = "BuiltInSpeakerDevice",
        processes: [HALProcessInfo] = [],
        streamFormat: HALStreamFormat = .init(sampleRate: 48_000, channels: 2, isNonInterleaved: false)
    ) {
        state.defaultOutputUID = defaultOutputUID
        state.processes = processes
        state.streamFormat = streamFormat
    }

    // MARK: - Inspection & Configuration

    var recordedOperations: [Operation] {
        withLock { state.operations }
    }

    var createdTapSpecs: [HALTapSpec] {
        withLock { state.createdTapSpecs }
    }

    var offHALQueueViolations: [String] {
        withLock { state.offHALQueueViolations }
    }

    var mainThreadViolations: [String] {
        withLock { state.mainThreadViolations }
    }

    var deadHandleDestroyViolations: [String] {
        withLock { state.deadHandleDestroyViolations }
    }

    var activeTapCount: Int {
        withLock { state.activeTapIDs.count }
    }

    var activeAggregateCount: Int {
        withLock { state.activeAggregateIDs.count }
    }

    var isAnyTapIOProcRunning: Bool {
        withLock { !state.runningDevices.isEmpty }
    }

    var discardedDeadIOProcCount: Int {
        withLock { state.discardedDeadIOProcCount }
    }

    var discardedDeadListenerCount: Int {
        withLock { state.discardedDeadListenerCount }
    }

    var discardedDeadDeviceFormatListenerCount: Int {
        withLock { state.discardedDeadDeviceFormatListenerCount }
    }

    func setCreateTapDelay(_ delay: Duration?) {
        withLock { state.createTapDelay = delay }
    }

    func setCreateTapGate(entered: DispatchSemaphore, release: DispatchSemaphore) {
        withLock { state.createTapGate = (entered, release) }
    }

    func setFailStage(_ stage: FailStage?) {
        withLock { state.failStage = stage }
    }

    func setRemainingStartFailures(_ count: Int) {
        withLock { state.remainingStartFailures = count }
    }

    func setRemainingListenerInstallFailures(_ count: Int) {
        withLock { state.remainingListenerInstallFailures = count }
    }

    func setRemainingDeviceFormatListenerInstallFailures(_ count: Int) {
        withLock { state.remainingDeviceFormatListenerInstallFailures = count }
    }

    func setOnDeviceFormatInstallRefresh(_ hook: (@Sendable () -> Void)?) {
        withLock { state.onDeviceFormatInstallRefresh = hook }
    }

    func setRemainingUpdateTapProcessesFailures(_ count: Int) {
        withLock { state.remainingUpdateTapProcessesFailures = count }
    }

    func setProcesses(_ processes: [HALProcessInfo]) {
        withLock { state.processes = processes }
    }

    func setDefaultOutputUID(_ uid: String) {
        withLock { state.defaultOutputUID = uid }
    }

    func setStreamFormat(_ format: HALStreamFormat) {
        withLock { state.streamFormat = format }
    }

    func resetRecordedOperations() {
        withLock { state.operations.removeAll() }
    }

    // MARK: - Trap Simulation Helpers

    /// Simulates Trap 3: starting a physical microphone input device while a system tap IOProc is running.
    /// Throws `microphoneCoexistenceViolation` (representing CoreAudio infinite hang) if any tap IOProc is running.
    func simulatePhysicalMicrophoneStart() throws {
        try withLock {
            if !state.runningDevices.isEmpty {
                throw AudioTapError.microphoneCoexistenceViolation(
                    "Physical microphone AudioDeviceStart invoked while private aggregate tap device \(state.runningDevices) was still running!"
                )
            }
            state.operations.append(.startPhysicalMicrophone)
        }
    }

    /// Simulates Trap 4: `coreaudiod` daemon crash/restart.
    /// Marks all currently live `AudioObjectID`s as dead and fires `onServiceRestarted`.
    func simulateDaemonRestart() {
        let callbacks: [@Sendable () -> Void] = withLock {
            state.deadObjectIDs.formUnion(state.activeTapIDs)
            state.deadObjectIDs.formUnion(state.activeAggregateIDs)
            state.deadListenerTokens.formUnion(state.listeners.keys)
            state.deadDeviceFormatListenerTokens.formUnion(state.deviceFormatListeners.keys)
            state.activeTapIDs.removeAll()
            state.activeAggregateIDs.removeAll()
            state.activeIOProcs.removeAll()
            state.runningDevices.removeAll()
            state.attachedRTContext = nil
            return state.listeners.values.map(\.onServiceRestarted)
        }
        for cb in callbacks {
            cb()
        }
    }

    /// Triggers `kAudioHardwarePropertyProcessObjectList` listener.
    func triggerProcessListChanged() {
        let callbacks: [@Sendable () -> Void] = withLock {
            state.listeners.values.map(\.onProcessListChanged)
        }
        for cb in callbacks {
            cb()
        }
    }

    /// Triggers `kAudioHardwarePropertyDefaultOutputDevice` listener.
    func triggerDefaultOutputDeviceChanged(newUID: String) {
        let callbacks: [@Sendable () -> Void] = withLock {
            state.defaultOutputUID = newUID
            return state.listeners.values.map(\.onDefaultOutputChanged)
        }
        for cb in callbacks {
            cb()
        }
    }

    /// Updates `streamFormat` and triggers active device format listeners (simulating Bluetooth A2DP <-> HFP).
    func triggerDeviceFormatChanged(newFormat: HALStreamFormat) {
        let callbacks: [@Sendable () -> Void] = withLock {
            state.streamFormat = newFormat
            return state.deviceFormatListeners.values.map(\.onFormatChanged)
        }
        for cb in callbacks {
            cb()
        }
    }

    /// Injects interleaved Float32 samples into the currently attached RT context (simulating CoreAudio IOProc).
    @discardableResult
    func injectInterleavedFrames(_ samples: [Float], channels: UInt32 = 2, hostTime: UInt64 = 1_000) -> Bool {
        let ctx = withLock { state.attachedRTContext }
        guard let ctx else { return false }

        var mutableSamples = samples
        return mutableSamples.withUnsafeMutableBytes { raw in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: channels,
                    mDataByteSize: UInt32(raw.count),
                    mData: raw.baseAddress
                )
            )
            var now = AudioTimeStamp()
            now.mHostTime = hostTime
            var inputTime = AudioTimeStamp()
            inputTime.mHostTime = hostTime
            var outData = AudioBufferList()
            var outTime = AudioTimeStamp()

            let status = atk_rt_ioproc(0, &now, &abl, &inputTime, &outData, &outTime, UnsafeMutableRawPointer(ctx))
            return status == noErr
        }
    }

    // MARK: - HALBackend Conformance

    func defaultOutputDeviceUID() throws -> String {
        withLock {
            recordThreadAudit("defaultOutputDeviceUID")
            state.operations.append(.defaultOutputDeviceUID)
            return state.defaultOutputUID
        }
    }

    func listAudioProcesses() throws -> [HALProcessInfo] {
        withLock {
            recordThreadAudit("listAudioProcesses")
            state.operations.append(.listAudioProcesses)
            return state.processes
        }
    }

    func createProcessTap(spec: HALTapSpec) throws -> HALTapHandle {
        let (delay, gate) = withLock { () -> (Duration?, (entered: DispatchSemaphore, release: DispatchSemaphore)?) in
            let g = state.createTapGate
            state.createTapGate = nil
            return (state.createTapDelay, g)
        }
        if let gate {
            gate.entered.signal()
            gate.release.wait()
        }
        if let delay {
            let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
            if seconds > 0 {
                Thread.sleep(forTimeInterval: seconds)
            }
        }
        return try withLock {
            recordThreadAudit("createProcessTap")
            state.operations.append(.createProcessTap)
            state.createdTapSpecs.append(spec)
            if state.failStage == .createProcessTap {
                throw AudioTapError.tapCreationFailed(status: -50)
            }
            let id = state.nextObjectID
            state.nextObjectID += 1
            state.activeTapIDs.insert(id)
            return HALTapHandle(tapObjectID: id, tapUUID: "mock-tap-\(id)")
        }
    }

    func createAggregateDevice(spec: HALAggregateSpec) throws -> HALAggregateHandle {
        try withLock {
            recordThreadAudit("createAggregateDevice")
            state.operations.append(.createAggregateDevice(spec))
            if state.failStage == .createAggregateDevice {
                throw AudioTapError.aggregateDeviceCreationFailed(status: -51)
            }
            let id = state.nextObjectID
            state.nextObjectID += 1
            state.activeAggregateIDs.insert(id)
            return HALAggregateHandle(deviceID: id, uid: spec.uid)
        }
    }

    func deviceInputStreamFormat(deviceID: HALObjectID) throws -> HALStreamFormat {
        let (format, hook): (HALStreamFormat, (@Sendable () -> Void)?) = withLock {
            recordThreadAudit("deviceInputStreamFormat")
            state.operations.append(.deviceInputStreamFormat(deviceID))
            let activeHook: (@Sendable () -> Void)?
            if !state.deviceFormatListeners.isEmpty, let pending = state.onDeviceFormatInstallRefresh {
                state.onDeviceFormatInstallRefresh = nil
                activeHook = pending
            } else {
                activeHook = nil
            }
            return (state.streamFormat, activeHook)
        }
        hook?()
        return format
    }

    func createIOProc(deviceID: HALObjectID, rtContext: OpaquePointer) throws -> HALIOProcToken {
        try withLock {
            recordThreadAudit("createIOProc")
            state.operations.append(.createIOProc(deviceID))
            if state.failStage == .createIOProc {
                throw AudioTapError.ioProcCreationFailed(status: -52)
            }
            let token = HALIOProcToken(rawAddress: state.nextIOProcAddress)
            state.nextIOProcAddress += 8
            state.activeIOProcs[deviceID] = token
            state.attachedRTContext = rtContext
            return token
        }
    }

    func startIOProc(deviceID: HALObjectID, ioProc: HALIOProcToken) throws {
        try withLock {
            recordThreadAudit("startIOProc")
            state.operations.append(.startIOProc(deviceID))
            if state.failStage == .startIOProc {
                throw AudioTapError.ioProcStartFailed(status: -53)
            }
            if state.remainingStartFailures > 0 {
                state.remainingStartFailures -= 1
                throw AudioTapError.ioProcStartFailed(status: -54)
            }
            state.runningDevices.insert(deviceID)
        }
    }

    func stopIOProc(deviceID: HALObjectID, ioProc: HALIOProcToken) throws {
        withLock {
            recordThreadAudit("stopIOProc")
            if state.deadObjectIDs.contains(deviceID) {
                state.deadHandleDestroyViolations.append("stopIOProc(\(deviceID))")
            }
            state.operations.append(.stopIOProc(deviceID))
            state.runningDevices.remove(deviceID)
        }
    }

    func destroyIOProc(deviceID: HALObjectID, ioProc: HALIOProcToken) throws {
        withLock {
            recordThreadAudit("destroyIOProc")
            if state.deadObjectIDs.contains(deviceID) {
                state.deadHandleDestroyViolations.append("destroyIOProc(\(deviceID))")
            }
            state.operations.append(.destroyIOProc(deviceID))
            state.activeIOProcs.removeValue(forKey: deviceID)
            state.attachedRTContext = nil
        }
    }

    func destroyAggregateDevice(deviceID: HALObjectID) throws {
        withLock {
            recordThreadAudit("destroyAggregateDevice")
            if state.deadObjectIDs.contains(deviceID) {
                state.deadHandleDestroyViolations.append("destroyAggregateDevice(\(deviceID))")
            }
            state.operations.append(.destroyAggregateDevice(deviceID))
            state.activeAggregateIDs.remove(deviceID)
        }
    }

    func destroyProcessTap(tapID: HALObjectID) throws {
        withLock {
            recordThreadAudit("destroyProcessTap")
            if state.deadObjectIDs.contains(tapID) {
                state.deadHandleDestroyViolations.append("destroyProcessTap(\(tapID))")
            }
            state.operations.append(.destroyProcessTap(tapID))
            state.activeTapIDs.remove(tapID)
        }
    }

    func updateTapProcesses(
        tapID: HALObjectID,
        processObjectIDs: [HALObjectID],
        isExclusive: Bool
    ) throws {
        try withLock {
            recordThreadAudit("updateTapProcesses")
            state.operations.append(.updateTapProcesses(tapID, processObjectIDs, isExclusive))
            if state.remainingUpdateTapProcessesFailures > 0 {
                state.remainingUpdateTapProcessesFailures -= 1
                throw AudioTapError.halOperationFailed(operation: "updateTapProcesses(Mock)", status: -56)
            }
        }
    }

    func installSystemListeners(
        onProcessListChanged: @escaping @Sendable () -> Void,
        onDefaultOutputChanged: @escaping @Sendable () -> Void,
        onServiceRestarted: @escaping @Sendable () -> Void
    ) throws -> HALListenerToken {
        try withLock {
            recordThreadAudit("installSystemListeners")
            if state.remainingListenerInstallFailures > 0 {
                state.remainingListenerInstallFailures -= 1
                throw AudioTapError.halOperationFailed(operation: "AddListener(Mock)", status: -55)
            }
            let token = HALListenerToken()
            state.listeners[token] = (onProcessListChanged, onDefaultOutputChanged, onServiceRestarted)
            return token
        }
    }

    func removeSystemListeners(token: HALListenerToken) {
        withLock {
            recordThreadAudit("removeSystemListeners")
            if state.deadListenerTokens.contains(token) {
                state.deadHandleDestroyViolations.append("removeSystemListeners(\(token.id))")
            }
            state.listeners.removeValue(forKey: token)
        }
    }

    func discardDeadIOProc(ioProc: HALIOProcToken) {
        withLock {
            recordThreadAudit("discardDeadIOProc")
            state.discardedDeadIOProcCount += 1
        }
    }

    func discardDeadSystemListeners(token: HALListenerToken) {
        withLock {
            recordThreadAudit("discardDeadSystemListeners")
            state.listeners.removeValue(forKey: token)
            state.discardedDeadListenerCount += 1
        }
    }

    func installDeviceFormatListener(
        deviceID: HALObjectID,
        onFormatChanged: @escaping @Sendable () -> Void
    ) throws -> HALListenerToken {
        try withLock {
            recordThreadAudit("installDeviceFormatListener")
            if state.remainingDeviceFormatListenerInstallFailures > 0 {
                state.remainingDeviceFormatListenerInstallFailures -= 1
                throw AudioTapError.halOperationFailed(operation: "AddDeviceFormatListener(Mock)", status: -57)
            }
            let token = HALListenerToken()
            state.deviceFormatListeners[token] = (deviceID, onFormatChanged)
            return token
        }
    }

    func removeDeviceFormatListener(deviceID: HALObjectID, token: HALListenerToken) {
        withLock {
            recordThreadAudit("removeDeviceFormatListener")
            if state.deadDeviceFormatListenerTokens.contains(token) || state.deadObjectIDs.contains(deviceID) {
                state.deadHandleDestroyViolations.append("removeDeviceFormatListener(\(deviceID))")
            }
            state.deviceFormatListeners.removeValue(forKey: token)
        }
    }

    func discardDeadDeviceFormatListener(token: HALListenerToken) {
        withLock {
            recordThreadAudit("discardDeadDeviceFormatListener")
            state.deviceFormatListeners.removeValue(forKey: token)
            state.discardedDeadDeviceFormatListenerCount += 1
        }
    }

    // MARK: - Internal Helpers

    private func recordThreadAudit(_ name: String) {
        if !HALQueueExecutor.isOnHALQueue {
            state.offHALQueueViolations.append(name)
        }
        if Thread.isMainThread {
            state.mainThreadViolations.append(name)
        }
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

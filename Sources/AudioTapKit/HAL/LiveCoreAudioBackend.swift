import CAudioTapRT
import CoreAudio
import Dispatch
import Foundation

/// Live macOS 14.4+ CoreAudio HAL backend implementing `AudioHardwareCreateProcessTap`,
/// private master-clock Aggregate Device creation with tap drift compensation,
/// pure-C `AudioDeviceCreateIOProcID` registration (`atk_rt_ioproc`), and system listeners.
@available(macOS 14.4, *)
package final class LiveCoreAudioBackend: HALBackend, @unchecked Sendable {
    private struct ListenerRegistration {
        let queue: DispatchQueue
        let processListAddress: AudioObjectPropertyAddress
        let processListBlock: AudioObjectPropertyListenerBlock
        let defaultOutputAddress: AudioObjectPropertyAddress
        let defaultOutputBlock: AudioObjectPropertyListenerBlock
        let serviceRestartedAddress: AudioObjectPropertyAddress
        let serviceRestartedBlock: AudioObjectPropertyListenerBlock
    }

    private struct DeviceFormatListenerRegistration {
        let deviceID: HALObjectID
        let clockDeviceID: HALObjectID?
        let queue: DispatchQueue
        let nominalSampleRateAddress: AudioObjectPropertyAddress
        let nominalSampleRateBlock: AudioObjectPropertyListenerBlock
        let streamFormatAddress: AudioObjectPropertyAddress
        let streamFormatBlock: AudioObjectPropertyListenerBlock
        let clockNominalSampleRateAddress: AudioObjectPropertyAddress?
        let clockNominalSampleRateBlock: AudioObjectPropertyListenerBlock?
    }

    private let stateLock = NSLock()
    private var listeners: [HALListenerToken: ListenerRegistration] = [:]
    private var deviceFormatListeners: [HALListenerToken: DeviceFormatListenerRegistration] = [:]
    private var aggregateClockDevices: [HALObjectID: HALObjectID] = [:]
    private var ioProcs: [HALIOProcToken: AudioDeviceIOProcID] = [:]
    private var nextIOProcTokenID: UInt = 1

    package init() {}

    // MARK: - Device & Process Queries

    package func defaultOutputDeviceUID() throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        guard status == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else {
            throw AudioTapError.defaultOutputDeviceUnavailable(status: status)
        }

        return try readCFStringProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceUID
        )
    }

    package func listAudioProcesses() throws -> [HALProcessInfo] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        let sizeStatus = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        )
        guard sizeStatus == noErr else {
            throw AudioTapError.halOperationFailed(
                operation: "kAudioHardwarePropertyProcessObjectList(size)",
                status: sizeStatus
            )
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return [] }

        var objectIDs = [AudioObjectID](repeating: 0, count: count)
        let dataStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &objectIDs
        )
        guard dataStatus == noErr else {
            throw AudioTapError.halOperationFailed(
                operation: "kAudioHardwarePropertyProcessObjectList(data)",
                status: dataStatus
            )
        }

        let actualCount = min(objectIDs.count, Int(dataSize) / MemoryLayout<AudioObjectID>.size)
        var results: [HALProcessInfo] = []
        results.reserveCapacity(actualCount)

        for objID in objectIDs.prefix(actualCount) {
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let pidStatus = AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &pidSize, &pid)
            guard pidStatus == noErr, pid > 0 else { continue }

            let bundleID = try? readCFStringProperty(
                objectID: objID,
                selector: kAudioProcessPropertyBundleID
            )

            var runningOutput: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            var runningAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectGetPropertyData(objID, &runningAddr, 0, nil, &runningSize, &runningOutput)

            let ppid = HALProcessUtility.liveParentPID(of: pid) ?? 0
            results.append(
                HALProcessInfo(
                    objectID: objID,
                    pid: pid,
                    parentPID: ppid,
                    bundleID: bundleID?.isEmpty == true ? nil : bundleID,
                    isRunningOutput: runningOutput != 0
                )
            )
        }

        return results
    }

    // MARK: - 4-Stage HAL Chain Construction

    package func createProcessTap(spec: HALTapSpec) throws -> HALTapHandle {
        let tapDescription: CATapDescription
        if spec.isExclusive {
            if spec.isMono {
                tapDescription = CATapDescription(monoGlobalTapButExcludeProcesses: spec.processObjectIDs)
            } else {
                tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: spec.processObjectIDs)
            }
        } else {
            if spec.isMono {
                tapDescription = CATapDescription(monoMixdownOfProcesses: spec.processObjectIDs)
            } else {
                tapDescription = CATapDescription(stereoMixdownOfProcesses: spec.processObjectIDs)
            }
        }

        tapDescription.uuid = UUID()
        switch spec.muteBehavior {
        case .unmuted:
            tapDescription.muteBehavior = .unmuted
        case .mutedWhenTapped:
            tapDescription.muteBehavior = .mutedWhenTapped
        }
        tapDescription.isPrivate = true

        var tapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(tapDescription, &tapID)
        guard status == noErr, tapID != AudioObjectID(kAudioObjectUnknown) else {
            throw AudioTapError.tapCreationFailed(status: status)
        }

        return HALTapHandle(
            tapObjectID: tapID,
            tapUUID: tapDescription.uuid.uuidString
        )
    }

    package func createAggregateDevice(spec: HALAggregateSpec) throws -> HALAggregateHandle {
        let subDevices: [[String: Any]] = [
            [
                kAudioSubDeviceUIDKey as String: spec.masterClockDeviceUID
            ]
        ]

        let tapList: [[String: Any]] = [
            [
                kAudioSubTapUIDKey as String: spec.tapUUID,
                kAudioSubTapDriftCompensationKey as String: spec.driftCompensation
            ]
        ]

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: spec.name,
            kAudioAggregateDeviceUIDKey as String: spec.uid,
            kAudioAggregateDeviceMainSubDeviceKey as String: spec.masterClockDeviceUID,
            kAudioAggregateDeviceClockDeviceKey as String: spec.masterClockDeviceUID,
            kAudioAggregateDeviceIsPrivateKey as String: spec.isPrivate,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceSubDeviceListKey as String: subDevices,
            kAudioAggregateDeviceTapListKey as String: tapList
        ]

        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID != AudioObjectID(kAudioObjectUnknown) else {
            throw AudioTapError.aggregateDeviceCreationFailed(status: status)
        }

        if let clockID = deviceID(forUID: spec.masterClockDeviceUID) {
            stateLock.lock()
            aggregateClockDevices[aggregateID] = clockID
            stateLock.unlock()
        }

        return HALAggregateHandle(deviceID: aggregateID, uid: spec.uid)
    }

    package func deviceInputStreamFormat(deviceID: HALObjectID) throws -> HALStreamFormat {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var dataSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &dataSize,
            &asbd
        )
        guard status == noErr else {
            throw AudioTapError.halOperationFailed(
                operation: "kAudioDevicePropertyStreamFormat",
                status: status
            )
        }

        let isFloat32PCM = asbd.mFormatID == kAudioFormatLinearPCM
            && (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && asbd.mBitsPerChannel == 32
        guard isFloat32PCM, (1...64).contains(asbd.mChannelsPerFrame) else {
            throw AudioTapError.halOperationFailed(
                operation: "kAudioDevicePropertyStreamFormat(unsupported formatID=\(asbd.mFormatID), flags=\(asbd.mFormatFlags), bits=\(asbd.mBitsPerChannel), channels=\(asbd.mChannelsPerFrame))",
                status: kAudioDeviceUnsupportedFormatError
            )
        }

        // Prefer the live hardware clock nominal sample rate (master sub-device, then aggregate device)
        // over the tap's cached input stream ASBD, which can remain stale at 48 kHz when Bluetooth
        // headsets switch from A2DP (48 kHz) to HFP (24 kHz) mid-session.
        stateLock.lock()
        let clockDeviceID = aggregateClockDevices[deviceID]
        stateLock.unlock()
        let effectiveSampleRate = clockDeviceID.flatMap { nominalSampleRate(of: $0) }
            ?? nominalSampleRate(of: deviceID)
            ?? asbd.mSampleRate

        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        return HALStreamFormat(
            sampleRate: effectiveSampleRate,
            channels: asbd.mChannelsPerFrame,
            isNonInterleaved: isNonInterleaved
        )
    }

    package func createIOProc(deviceID: HALObjectID, rtContext: OpaquePointer) throws -> HALIOProcToken {
        var ioProcID: AudioDeviceIOProcID?
        // Pure C function pointer `atk_rt_ioproc` completely eliminates Swift/ObjC runtime calls on RT thread.
        let status = AudioDeviceCreateIOProcID(
            deviceID,
            atk_rt_ioproc,
            UnsafeMutableRawPointer(rtContext),
            &ioProcID
        )
        guard status == noErr, let ioProcID else {
            throw AudioTapError.ioProcCreationFailed(status: status)
        }
        stateLock.lock()
        let token = HALIOProcToken(rawAddress: nextIOProcTokenID)
        nextIOProcTokenID += 1
        ioProcs[token] = ioProcID
        stateLock.unlock()
        return token
    }

    package func startIOProc(deviceID: HALObjectID, ioProc: HALIOProcToken) throws {
        stateLock.lock()
        let procID = ioProcs[ioProc]
        stateLock.unlock()
        guard let procID else {
            throw AudioTapError.ioProcStartFailed(status: kAudioHardwareBadObjectError)
        }
        let status = AudioDeviceStart(deviceID, procID)
        guard status == noErr else {
            throw AudioTapError.ioProcStartFailed(status: status)
        }
    }

    // MARK: - Strict Reverse-Order Teardown Primitives

    package func stopIOProc(deviceID: HALObjectID, ioProc: HALIOProcToken) throws {
        stateLock.lock()
        let procID = ioProcs[ioProc]
        stateLock.unlock()
        guard let procID else {
            throw AudioTapError.ioProcStopFailed(status: kAudioHardwareBadObjectError)
        }
        let status = AudioDeviceStop(deviceID, procID)
        guard status == noErr else {
            throw AudioTapError.ioProcStopFailed(status: status)
        }
    }

    package func destroyIOProc(deviceID: HALObjectID, ioProc: HALIOProcToken) throws {
        stateLock.lock()
        let procID = ioProcs.removeValue(forKey: ioProc)
        stateLock.unlock()
        guard let procID else { return }
        let status = AudioDeviceDestroyIOProcID(deviceID, procID)
        guard status == noErr else {
            throw AudioTapError.halOperationFailed(operation: "AudioDeviceDestroyIOProcID", status: status)
        }
    }

    package func destroyAggregateDevice(deviceID: HALObjectID) throws {
        stateLock.lock()
        aggregateClockDevices.removeValue(forKey: deviceID)
        stateLock.unlock()
        let status = AudioHardwareDestroyAggregateDevice(deviceID)
        guard status == noErr else {
            throw AudioTapError.halOperationFailed(operation: "AudioHardwareDestroyAggregateDevice", status: status)
        }
    }

    package func destroyProcessTap(tapID: HALObjectID) throws {
        let status = AudioHardwareDestroyProcessTap(tapID)
        guard status == noErr else {
            throw AudioTapError.halOperationFailed(operation: "AudioHardwareDestroyProcessTap", status: status)
        }
    }

    // MARK: - Dynamic Tap Process Update

    package func updateTapProcesses(
        tapID: HALObjectID,
        processObjectIDs: [HALObjectID],
        isExclusive: Bool
    ) throws {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyDescription,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var unmanagedDesc: Unmanaged<CATapDescription>?
        var size = UInt32(MemoryLayout<Unmanaged<CATapDescription>?>.size)
        let getStatus = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &unmanagedDesc)
        guard getStatus == noErr, let existingDesc = unmanagedDesc?.takeRetainedValue() else {
            throw AudioTapError.halOperationFailed(operation: "kAudioTapPropertyDescription(get)", status: getStatus)
        }

        existingDesc.processes = processObjectIDs
        existingDesc.isExclusive = isExclusive

        let setStatus = withExtendedLifetime(existingDesc) {
            var updatedRef: Unmanaged<CATapDescription> = Unmanaged.passUnretained(existingDesc)
            let setSize = UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size)
            return AudioObjectSetPropertyData(tapID, &address, 0, nil, setSize, &updatedRef)
        }
        guard setStatus == noErr else {
            throw AudioTapError.halOperationFailed(operation: "kAudioTapPropertyDescription(set)", status: setStatus)
        }
    }

    // MARK: - System Property Listeners (Off Main Queue)

    package func installSystemListeners(
        onProcessListChanged: @escaping @Sendable () -> Void,
        onDefaultOutputChanged: @escaping @Sendable () -> Void,
        onServiceRestarted: @escaping @Sendable () -> Void
    ) throws -> HALListenerToken {
        let listenerQueue = DispatchQueue(label: "dev.audiotapkit.hal.listeners", qos: .utility)
        let systemObject = AudioObjectID(kAudioObjectSystemObject)

        var processListAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let processListBlock: AudioObjectPropertyListenerBlock = { _, _ in
            onProcessListChanged()
        }

        var defaultOutputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defaultOutputBlock: AudioObjectPropertyListenerBlock = { _, _ in
            onDefaultOutputChanged()
        }

        var serviceRestartedAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyServiceRestarted,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let serviceRestartedBlock: AudioObjectPropertyListenerBlock = { _, _ in
            onServiceRestarted()
        }

        let s1 = AudioObjectAddPropertyListenerBlock(systemObject, &processListAddress, listenerQueue, processListBlock)
        guard s1 == noErr else {
            throw AudioTapError.halOperationFailed(operation: "AddListener(ProcessObjectList)", status: s1)
        }

        let s2 = AudioObjectAddPropertyListenerBlock(systemObject, &defaultOutputAddress, listenerQueue, defaultOutputBlock)
        guard s2 == noErr else {
            AudioObjectRemovePropertyListenerBlock(systemObject, &processListAddress, listenerQueue, processListBlock)
            throw AudioTapError.halOperationFailed(operation: "AddListener(DefaultOutputDevice)", status: s2)
        }

        let s3 = AudioObjectAddPropertyListenerBlock(systemObject, &serviceRestartedAddress, listenerQueue, serviceRestartedBlock)
        guard s3 == noErr else {
            AudioObjectRemovePropertyListenerBlock(systemObject, &defaultOutputAddress, listenerQueue, defaultOutputBlock)
            AudioObjectRemovePropertyListenerBlock(systemObject, &processListAddress, listenerQueue, processListBlock)
            throw AudioTapError.halOperationFailed(operation: "AddListener(ServiceRestarted)", status: s3)
        }

        let token = HALListenerToken()
        let registration = ListenerRegistration(
            queue: listenerQueue,
            processListAddress: processListAddress,
            processListBlock: processListBlock,
            defaultOutputAddress: defaultOutputAddress,
            defaultOutputBlock: defaultOutputBlock,
            serviceRestartedAddress: serviceRestartedAddress,
            serviceRestartedBlock: serviceRestartedBlock
        )

        stateLock.lock()
        listeners[token] = registration
        stateLock.unlock()

        return token
    }

    package func removeSystemListeners(token: HALListenerToken) {
        stateLock.lock()
        let registration = listeners.removeValue(forKey: token)
        stateLock.unlock()

        guard let reg = registration else { return }
        let systemObject = AudioObjectID(kAudioObjectSystemObject)

        var addr1 = reg.processListAddress
        AudioObjectRemovePropertyListenerBlock(systemObject, &addr1, reg.queue, reg.processListBlock)

        var addr2 = reg.defaultOutputAddress
        AudioObjectRemovePropertyListenerBlock(systemObject, &addr2, reg.queue, reg.defaultOutputBlock)

        var addr3 = reg.serviceRestartedAddress
        AudioObjectRemovePropertyListenerBlock(systemObject, &addr3, reg.queue, reg.serviceRestartedBlock)
    }

    package func discardDeadIOProc(ioProc: HALIOProcToken) {
        stateLock.lock()
        ioProcs.removeValue(forKey: ioProc)
        stateLock.unlock()
    }

    package func discardDeadSystemListeners(token: HALListenerToken) {
        stateLock.lock()
        listeners.removeValue(forKey: token)
        stateLock.unlock()
    }

    package func installDeviceFormatListener(
        deviceID: HALObjectID,
        onFormatChanged: @escaping @Sendable () -> Void
    ) throws -> HALListenerToken {
        let listenerQueue = DispatchQueue(label: "dev.audiotapkit.hal.device-format", qos: .utility)

        var nominalSampleRateAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let nominalSampleRateBlock: AudioObjectPropertyListenerBlock = { _, _ in
            onFormatChanged()
        }

        var streamFormatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let streamFormatBlock: AudioObjectPropertyListenerBlock = { _, _ in
            onFormatChanged()
        }

        let s1 = AudioObjectAddPropertyListenerBlock(
            deviceID,
            &nominalSampleRateAddress,
            listenerQueue,
            nominalSampleRateBlock
        )
        guard s1 == noErr else {
            throw AudioTapError.halOperationFailed(operation: "AddListener(NominalSampleRate)", status: s1)
        }

        let s2 = AudioObjectAddPropertyListenerBlock(
            deviceID,
            &streamFormatAddress,
            listenerQueue,
            streamFormatBlock
        )
        guard s2 == noErr else {
            AudioObjectRemovePropertyListenerBlock(
                deviceID,
                &nominalSampleRateAddress,
                listenerQueue,
                nominalSampleRateBlock
            )
            throw AudioTapError.halOperationFailed(operation: "AddListener(StreamFormat)", status: s2)
        }

        stateLock.lock()
        let clockDeviceID = aggregateClockDevices[deviceID]
        stateLock.unlock()

        var installedClockID: HALObjectID?
        var clockNominalAddress: AudioObjectPropertyAddress?
        var clockNominalBlock: AudioObjectPropertyListenerBlock?
        if let clockDeviceID, clockDeviceID != deviceID {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { _, _ in
                onFormatChanged()
            }
            if AudioObjectAddPropertyListenerBlock(clockDeviceID, &addr, listenerQueue, block) == noErr {
                installedClockID = clockDeviceID
                clockNominalAddress = addr
                clockNominalBlock = block
            }
        }

        let token = HALListenerToken()
        let registration = DeviceFormatListenerRegistration(
            deviceID: deviceID,
            clockDeviceID: installedClockID,
            queue: listenerQueue,
            nominalSampleRateAddress: nominalSampleRateAddress,
            nominalSampleRateBlock: nominalSampleRateBlock,
            streamFormatAddress: streamFormatAddress,
            streamFormatBlock: streamFormatBlock,
            clockNominalSampleRateAddress: clockNominalAddress,
            clockNominalSampleRateBlock: clockNominalBlock
        )

        stateLock.lock()
        deviceFormatListeners[token] = registration
        stateLock.unlock()

        return token
    }

    package func removeDeviceFormatListener(deviceID: HALObjectID, token: HALListenerToken) {
        stateLock.lock()
        let registration = deviceFormatListeners.removeValue(forKey: token)
        stateLock.unlock()

        guard let reg = registration else { return }
        var addr1 = reg.nominalSampleRateAddress
        AudioObjectRemovePropertyListenerBlock(deviceID, &addr1, reg.queue, reg.nominalSampleRateBlock)

        var addr2 = reg.streamFormatAddress
        AudioObjectRemovePropertyListenerBlock(deviceID, &addr2, reg.queue, reg.streamFormatBlock)

        if let clockID = reg.clockDeviceID,
           var clockAddr = reg.clockNominalSampleRateAddress,
           let clockBlock = reg.clockNominalSampleRateBlock {
            AudioObjectRemovePropertyListenerBlock(clockID, &clockAddr, reg.queue, clockBlock)
        }
    }

    package func discardDeadDeviceFormatListener(token: HALListenerToken) {
        stateLock.lock()
        if let reg = deviceFormatListeners.removeValue(forKey: token) {
            aggregateClockDevices.removeValue(forKey: reg.deviceID)
        }
        stateLock.unlock()
    }

    // MARK: - HAL Property Helpers

    private func deviceID(forUID uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID: CFString = uid as CFString
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &cfUID) { uidPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                uidPtr,
                &dataSize,
                &deviceID
            )
        }
        guard status == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }
        return deviceID
    }

    private func nominalSampleRate(of deviceID: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var dataSize = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &dataSize,
            &rate
        )
        guard status == noErr, rate > 0, rate.isFinite else {
            return nil
        }
        return rate
    }

    // MARK: - CFString Helper

    private func readCFStringProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedString: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)

        let status = AudioObjectGetPropertyData(
            objectID,
            &address,
            0,
            nil,
            &dataSize,
            &unmanagedString
        )
        guard status == noErr, let cfStr = unmanagedString?.takeRetainedValue() else {
            throw AudioTapError.halOperationFailed(operation: "readCFStringProperty(\(selector))", status: status)
        }
        return cfStr as String
    }
}

import Foundation

/// CoreAudio `AudioObjectID` alias (`UInt32`) usable across HAL abstractions and mocks.
package typealias HALObjectID = UInt32

/// Snapshot of a CoreAudio process object and its OS process metadata.
package struct HALProcessInfo: Sendable, Equatable, Hashable, Codable {
    package let objectID: HALObjectID
    package let pid: pid_t
    package let parentPID: pid_t
    package let bundleID: String?
    package let isRunningOutput: Bool

    package init(
        objectID: HALObjectID,
        pid: pid_t,
        parentPID: pid_t = 0,
        bundleID: String?,
        isRunningOutput: Bool = true
    ) {
        self.objectID = objectID
        self.pid = pid
        self.parentPID = parentPID
        self.bundleID = bundleID
        self.isRunningOutput = isRunningOutput
    }
}

/// Specification for creating a CoreAudio Process Tap.
package struct HALTapSpec: Sendable, Equatable {
    package let target: TapTarget
    /// Resolved CoreAudio `AudioObjectID`s of processes to include or exclude.
    package let processObjectIDs: [HALObjectID]
    /// `true` for `.systemAudio` and `.excluding(bundleIDs:)`, `false` for `.application` / `.applications` / `.process`.
    package let isExclusive: Bool
    package let sampleRate: Double
    package let channels: UInt32
    package let isMono: Bool
    package let muteBehavior: TapConfiguration.MuteBehavior

    package init(
        target: TapTarget,
        processObjectIDs: [HALObjectID],
        isExclusive: Bool,
        sampleRate: Double,
        channels: UInt32,
        muteBehavior: TapConfiguration.MuteBehavior = .unmuted
    ) {
        self.target = target
        self.processObjectIDs = processObjectIDs
        self.isExclusive = isExclusive
        self.sampleRate = sampleRate
        self.channels = channels
        self.isMono = channels == 1
        self.muteBehavior = muteBehavior
    }
}

/// Specification for creating the private CoreAudio Aggregate Device hosting the tap.
package struct HALAggregateSpec: Sendable, Equatable {
    package let name: String
    package let uid: String
    package let tapUUID: String
    package let masterClockDeviceUID: String
    package let isPrivate: Bool
    package let driftCompensation: Bool

    package init(
        name: String,
        uid: String,
        tapUUID: String,
        masterClockDeviceUID: String,
        isPrivate: Bool = true,
        driftCompensation: Bool = true
    ) {
        self.name = name
        self.uid = uid
        self.tapUUID = tapUUID
        self.masterClockDeviceUID = masterClockDeviceUID
        self.isPrivate = isPrivate
        self.driftCompensation = driftCompensation
    }
}

/// Handle representing a live CoreAudio Process Tap.
package struct HALTapHandle: Sendable, Equatable {
    package let tapObjectID: HALObjectID
    package let tapUUID: String

    package init(tapObjectID: HALObjectID, tapUUID: String) {
        self.tapObjectID = tapObjectID
        self.tapUUID = tapUUID
    }
}

/// Handle representing a live CoreAudio Aggregate Device.
package struct HALAggregateHandle: Sendable, Equatable {
    package let deviceID: HALObjectID
    package let uid: String

    package init(deviceID: HALObjectID, uid: String) {
        self.deviceID = deviceID
        self.uid = uid
    }
}

/// Opaque token identifying a registered CoreAudio IOProc.
///
/// Invariant: wraps either a raw CoreAudio `AudioDeviceIOProcID` (opaque pointer address)
/// or a mock identifier. Access is serialized exclusively through `HALQueueExecutor`.
package struct HALIOProcToken: Sendable, Equatable, Hashable {
    package let rawAddress: UInt

    package init(rawAddress: UInt) {
        self.rawAddress = rawAddress
    }
}

/// Physical input stream format reported by the aggregate device.
package struct HALStreamFormat: Sendable, Equatable {
    package let sampleRate: Double
    package let channels: UInt32
    package let isNonInterleaved: Bool

    package init(sampleRate: Double, channels: UInt32, isNonInterleaved: Bool) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.isNonInterleaved = isNonInterleaved
    }
}

/// Opaque token for installed CoreAudio system property listeners.
package struct HALListenerToken: Sendable, Equatable, Hashable {
    package let id: UUID

    package init(id: UUID = UUID()) {
        self.id = id
    }
}

/// Abstraction over macOS CoreAudio HAL APIs enabling deterministic unit testing
/// of all 5 CoreAudio runtime traps without requiring live audio hardware or TCC permissions.
///
/// Contract: Every method on `HALBackend` is synchronous and MUST be invoked on `HALQueueExecutor`.
package protocol HALBackend: Sendable {
    /// Returns the UID string of the current system default output audio device.
    func defaultOutputDeviceUID() throws -> String

    /// Lists all CoreAudio process objects currently registered with the HAL.
    func listAudioProcesses() throws -> [HALProcessInfo]

    /// Step 1: Creates a CoreAudio Process Tap (`AudioHardwareCreateProcessTap`).
    func createProcessTap(spec: HALTapSpec) throws -> HALTapHandle

    /// Step 2: Creates a private Aggregate Device (`AudioHardwareCreateAggregateDevice`)
    /// with master clock set to the default output device and tap drift compensation enabled.
    func createAggregateDevice(spec: HALAggregateSpec) throws -> HALAggregateHandle

    /// Queries the input stream format of the aggregate device.
    func deviceInputStreamFormat(deviceID: HALObjectID) throws -> HALStreamFormat

    /// Step 3: Registers the pure-C real-time IOProc (`AudioDeviceCreateIOProcID`)
    /// pointing directly to `rtContext` (`atk_rt_context_t *`).
    func createIOProc(deviceID: HALObjectID, rtContext: OpaquePointer) throws -> HALIOProcToken

    /// Step 4: Starts the IOProc (`AudioDeviceStart`).
    func startIOProc(deviceID: HALObjectID, ioProc: HALIOProcToken) throws

    /// Teardown Step 1: Stops the IOProc (`AudioDeviceStop`).
    func stopIOProc(deviceID: HALObjectID, ioProc: HALIOProcToken) throws

    /// Teardown Step 2: Destroys the IOProc ID (`AudioDeviceDestroyIOProcID`).
    func destroyIOProc(deviceID: HALObjectID, ioProc: HALIOProcToken) throws

    /// Teardown Step 3: Destroys the Aggregate Device (`AudioHardwareDestroyAggregateDevice`).
    func destroyAggregateDevice(deviceID: HALObjectID) throws

    /// Teardown Step 4: Destroys the Process Tap (`AudioHardwareDestroyProcessTap`).
    func destroyProcessTap(tapID: HALObjectID) throws

    /// Updates the process list on an active tap (used when browser helpers spawn/exit).
    func updateTapProcesses(
        tapID: HALObjectID,
        processObjectIDs: [HALObjectID],
        isExclusive: Bool
    ) throws

    /// Installs system-level CoreAudio property listeners.
    func installSystemListeners(
        onProcessListChanged: @escaping @Sendable () -> Void,
        onDefaultOutputChanged: @escaping @Sendable () -> Void,
        onServiceRestarted: @escaping @Sendable () -> Void
    ) throws -> HALListenerToken

    /// Removes previously installed system-level CoreAudio property listeners.
    func removeSystemListeners(token: HALListenerToken)

    /// Releases local bookkeeping for an IOProc token invalidated by a `coreaudiod` restart
    /// WITHOUT calling any CoreAudio HAL stop or destroy API.
    func discardDeadIOProc(ioProc: HALIOProcToken)

    /// Releases local bookkeeping for a system listener token invalidated by a `coreaudiod` restart
    /// WITHOUT calling `AudioObjectRemovePropertyListenerBlock`.
    func discardDeadSystemListeners(token: HALListenerToken)

    /// Installs device-level CoreAudio property listeners on the active aggregate device
    /// for dynamic sample-rate or input stream format changes (e.g., Bluetooth A2DP <-> HFP).
    func installDeviceFormatListener(
        deviceID: HALObjectID,
        onFormatChanged: @escaping @Sendable () -> Void
    ) throws -> HALListenerToken

    /// Removes previously installed device-level format listeners from `deviceID`.
    func removeDeviceFormatListener(deviceID: HALObjectID, token: HALListenerToken)

    /// Releases local bookkeeping for a device format listener token invalidated by a `coreaudiod`
    /// restart WITHOUT calling `AudioObjectRemovePropertyListenerBlock`.
    func discardDeadDeviceFormatListener(token: HALListenerToken)
}

extension HALBackend {
    package func discardDeadIOProc(ioProc: HALIOProcToken) {}
    package func discardDeadSystemListeners(token: HALListenerToken) {}
    package func installDeviceFormatListener(
        deviceID: HALObjectID,
        onFormatChanged: @escaping @Sendable () -> Void
    ) throws -> HALListenerToken {
        HALListenerToken()
    }
    package func removeDeviceFormatListener(deviceID: HALObjectID, token: HALListenerToken) {}
    package func discardDeadDeviceFormatListener(token: HALListenerToken) {}
}

import Foundation

/// Non-copyable (`~Copyable`) ownership wrapper around a live CoreAudio Process Tap chain.
///
/// Structural invariants enforced at compile time and runtime:
/// 1. **No double-destroy**: `teardown(using:)` and `invalidateWithoutDestroy()` are `consuming`,
///    making double-release a compile-time error in Swift 6.
/// 2. **Strict reverse-order teardown**: Always executes in exact order:
///    `1. stopIOProc` -> `2. destroyIOProc` -> `3. destroyAggregateDevice` -> `4. destroyProcessTap`.
/// 3. **Atomic creation rollback**: If any step during construction fails, all previously created
///    handles are immediately rolled back in reverse order so no orphan Aggregate Device remains.
/// 4. **Safe `coreaudiod` restart handling**: `invalidateWithoutDestroy()` discards dead handles
///    without calling `AudioDeviceStop` or `AudioHardwareDestroy*`.
package struct OwnedHALHandles: ~Copyable {
    package let tap: HALTapHandle
    package let aggregate: HALAggregateHandle
    package let ioProc: HALIOProcToken
    package let streamFormat: HALStreamFormat
    package private(set) var isRunning: Bool

    private init(
        tap: HALTapHandle,
        aggregate: HALAggregateHandle,
        ioProc: HALIOProcToken,
        streamFormat: HALStreamFormat,
        isRunning: Bool
    ) {
        self.tap = tap
        self.aggregate = aggregate
        self.ioProc = ioProc
        self.streamFormat = streamFormat
        self.isRunning = isRunning
    }

    /// Builds the full 4-stage HAL chain (Tap -> Aggregate -> IOProc -> Start) with guaranteed
    /// reverse-order rollback on failure at any stage.
    ///
    /// - Important: Must be called on `HALQueueExecutor`.
    package static func createAndStart(
        using backend: any HALBackend,
        tapSpec: HALTapSpec,
        aggregateName: String = "AudioTapKit Private Aggregate",
        masterClockDeviceUID: String,
        rtContextProvider: (HALStreamFormat) throws -> OpaquePointer
    ) throws -> OwnedHALHandles {
        // Stage 1: Process Tap
        let tap = try backend.createProcessTap(spec: tapSpec)

        // Stage 2: Private Aggregate Device with Master Clock + Drift Compensation
        let aggregateSpec = HALAggregateSpec(
            name: aggregateName,
            uid: "dev.audiotapkit.aggregate.\(UUID().uuidString)",
            tapUUID: tap.tapUUID,
            masterClockDeviceUID: masterClockDeviceUID,
            isPrivate: true,
            driftCompensation: true
        )

        let aggregate: HALAggregateHandle
        do {
            aggregate = try backend.createAggregateDevice(spec: aggregateSpec)
        } catch {
            try? backend.destroyProcessTap(tapID: tap.tapObjectID)
            throw error
        }

        // Query stream format and obtain RT context pointer
        let streamFormat: HALStreamFormat
        let rtContext: OpaquePointer
        do {
            streamFormat = try backend.deviceInputStreamFormat(deviceID: aggregate.deviceID)
            rtContext = try rtContextProvider(streamFormat)
        } catch {
            try? backend.destroyAggregateDevice(deviceID: aggregate.deviceID)
            try? backend.destroyProcessTap(tapID: tap.tapObjectID)
            throw error
        }

        // Stage 3: IOProc Registration
        let ioProc: HALIOProcToken
        do {
            ioProc = try backend.createIOProc(deviceID: aggregate.deviceID, rtContext: rtContext)
        } catch {
            try? backend.destroyAggregateDevice(deviceID: aggregate.deviceID)
            try? backend.destroyProcessTap(tapID: tap.tapObjectID)
            throw error
        }

        // Stage 4: Start IOProc
        do {
            try backend.startIOProc(deviceID: aggregate.deviceID, ioProc: ioProc)
        } catch {
            try? backend.destroyIOProc(deviceID: aggregate.deviceID, ioProc: ioProc)
            try? backend.destroyAggregateDevice(deviceID: aggregate.deviceID)
            try? backend.destroyProcessTap(tapID: tap.tapObjectID)
            throw error
        }

        return OwnedHALHandles(
            tap: tap,
            aggregate: aggregate,
            ioProc: ioProc,
            streamFormat: streamFormat,
            isRunning: true
        )
    }

    /// Pauses the IOProc (e.g., before starting a physical microphone input device).
    /// Must be called on `HALQueueExecutor`.
    package mutating func pauseIOProc(using backend: any HALBackend) throws {
        guard isRunning else { return }
        try backend.stopIOProc(deviceID: aggregate.deviceID, ioProc: ioProc)
        isRunning = false
    }

    /// Resumes a previously paused IOProc.
    /// Must be called on `HALQueueExecutor`.
    package mutating func resumeIOProc(using backend: any HALBackend) throws {
        guard !isRunning else { return }
        try backend.startIOProc(deviceID: aggregate.deviceID, ioProc: ioProc)
        isRunning = true
    }

    /// Consumes these handles and tears down all HAL resources in strict reverse order:
    /// `1. stopIOProc` -> `2. destroyIOProc` -> `3. destroyAggregateDevice` -> `4. destroyProcessTap`.
    ///
    /// Must be called on `HALQueueExecutor`.
    package consuming func teardown(using backend: any HALBackend) {
        if isRunning {
            try? backend.stopIOProc(deviceID: aggregate.deviceID, ioProc: ioProc)
        }
        try? backend.destroyIOProc(deviceID: aggregate.deviceID, ioProc: ioProc)
        try? backend.destroyAggregateDevice(deviceID: aggregate.deviceID)
        try? backend.destroyProcessTap(tapID: tap.tapObjectID)
    }

    /// Consumes dead handles after a `coreaudiod` daemon restart WITHOUT calling any
    /// `AudioDeviceStop` or `AudioHardwareDestroy*` HAL API.
    package consuming func invalidateWithoutDestroy() {
        // Intentionally performs zero HAL calls on invalidated AudioObjectIDs.
    }
}

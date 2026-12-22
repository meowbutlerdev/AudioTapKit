import AudioTapKit
import CAudioTapRT
import Foundation
import Testing

@Suite("Teardown Order, ~Copyable Ownership & HAL Queue Isolation Tests")
struct TeardownAndDeadlockTests {

    @Test("Normal teardown executes in exact reverse order: stopIOProc -> destroyIOProc -> destroyAggregate -> destroyTap")
    func exactReverseTeardownOrder() async throws {
        let executor = HALQueueExecutor()
        let mock = MockHALBackend()
        let ring = atk_ring_create(4096, 8)!
        let rtCtx = atk_rt_context_create(ring, 2, false)!
        defer {
            atk_rt_context_destroy(rtCtx)
            atk_ring_destroy(ring)
        }

        let ctxAddr = UInt(bitPattern: rtCtx)

        try await executor.run {
            let tapSpec = HALTapSpec(
                target: .systemAudio,
                processObjectIDs: [],
                isExclusive: true,
                sampleRate: 48_000,
                channels: 2
            )
            let handles = try OwnedHALHandles.createAndStart(
                using: mock,
                tapSpec: tapSpec,
                masterClockDeviceUID: "BuiltInSpeakerDevice",
                rtContextProvider: { _ in OpaquePointer(bitPattern: ctxAddr)! }
            )
            mock.resetRecordedOperations()
            handles.teardown(using: mock)
        }

        let ops = mock.recordedOperations
        #expect(ops.count == 4)
        #expect(ops[0] == .stopIOProc(101))
        #expect(ops[1] == .destroyIOProc(101))
        #expect(ops[2] == .destroyAggregateDevice(101))
        #expect(ops[3] == .destroyProcessTap(100))

        #expect(mock.activeTapCount == 0)
        #expect(mock.activeAggregateCount == 0)
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)
    }

    @Test("Creation failure at Stage 3 (createIOProc) rolls back Aggregate and Tap in reverse order")
    func rollbackOnStage3Failure() async {
        let executor = HALQueueExecutor()
        let mock = MockHALBackend()
        mock.setFailStage(.createIOProc)
        let ring = atk_ring_create(4096, 8)!
        let rtCtx = atk_rt_context_create(ring, 2, false)!
        defer {
            atk_rt_context_destroy(rtCtx)
            atk_ring_destroy(ring)
        }
        let ctxAddr = UInt(bitPattern: rtCtx)

        do {
            try await executor.run {
                let tapSpec = HALTapSpec(
                    target: .systemAudio,
                    processObjectIDs: [],
                    isExclusive: true,
                    sampleRate: 48_000,
                    channels: 2
                )
                _ = try OwnedHALHandles.createAndStart(
                    using: mock,
                    tapSpec: tapSpec,
                    masterClockDeviceUID: "BuiltInSpeakerDevice",
                    rtContextProvider: { _ in OpaquePointer(bitPattern: ctxAddr)! }
                )
            }
            Issue.record("Expected createIOProc failure")
        } catch let error as AudioTapError {
            #expect(error.code == .ioProcCreationFailed)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        let ops = mock.recordedOperations
        // Expect createTap -> createAggregate -> deviceInputStreamFormat -> createIOProc -> destroyAggregate -> destroyTap
        #expect(ops.suffix(2) == [.destroyAggregateDevice(101), .destroyProcessTap(100)])
        #expect(mock.activeTapCount == 0)
        #expect(mock.activeAggregateCount == 0)
    }

    @Test("Creation failure at Stage 4 (startIOProc) rolls back IOProc, Aggregate, and Tap in reverse order")
    func rollbackOnStage4Failure() async {
        let executor = HALQueueExecutor()
        let mock = MockHALBackend()
        mock.setFailStage(.startIOProc)
        let ring = atk_ring_create(4096, 8)!
        let rtCtx = atk_rt_context_create(ring, 2, false)!
        defer {
            atk_rt_context_destroy(rtCtx)
            atk_ring_destroy(ring)
        }
        let ctxAddr = UInt(bitPattern: rtCtx)

        do {
            try await executor.run {
                let tapSpec = HALTapSpec(
                    target: .systemAudio,
                    processObjectIDs: [],
                    isExclusive: true,
                    sampleRate: 48_000,
                    channels: 2
                )
                _ = try OwnedHALHandles.createAndStart(
                    using: mock,
                    tapSpec: tapSpec,
                    masterClockDeviceUID: "BuiltInSpeakerDevice",
                    rtContextProvider: { _ in OpaquePointer(bitPattern: ctxAddr)! }
                )
            }
            Issue.record("Expected startIOProc failure")
        } catch let error as AudioTapError {
            #expect(error.code == .ioProcStartFailed)
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        let ops = mock.recordedOperations
        #expect(ops.suffix(3) == [
            .destroyIOProc(101),
            .destroyAggregateDevice(101),
            .destroyProcessTap(100)
        ])
        #expect(mock.activeTapCount == 0)
        #expect(mock.activeAggregateCount == 0)
    }

    @Test("Aggregate device spec enforces private mode, master clock UID, and tap drift compensation")
    func aggregateDeviceSpecInvariants() async throws {
        let executor = HALQueueExecutor()
        let mock = MockHALBackend(defaultOutputUID: "AirPodsPro-BT-UID")
        let ring = atk_ring_create(4096, 8)!
        let rtCtx = atk_rt_context_create(ring, 2, false)!
        defer {
            atk_rt_context_destroy(rtCtx)
            atk_ring_destroy(ring)
        }
        let ctxAddr = UInt(bitPattern: rtCtx)

        try await executor.run {
            let uid = try mock.defaultOutputDeviceUID()
            let tapSpec = HALTapSpec(
                target: .systemAudio,
                processObjectIDs: [],
                isExclusive: true,
                sampleRate: 48_000,
                channels: 2
            )
            let handles = try OwnedHALHandles.createAndStart(
                using: mock,
                tapSpec: tapSpec,
                masterClockDeviceUID: uid,
                rtContextProvider: { _ in OpaquePointer(bitPattern: ctxAddr)! }
            )
            handles.teardown(using: mock)
        }

        let createdSpec = mock.recordedOperations.compactMap { op -> HALAggregateSpec? in
            if case .createAggregateDevice(let spec) = op { return spec }
            return nil
        }.first

        #expect(createdSpec != nil)
        #expect(createdSpec?.masterClockDeviceUID == "AirPodsPro-BT-UID")
        #expect(createdSpec?.isPrivate == true)
        #expect(createdSpec?.driftCompensation == true)
    }

    @Test("invalidateWithoutDestroy consumes dead handles with zero HAL destroy calls")
    func invalidateWithoutDestroyMakesZeroCalls() async throws {
        let executor = HALQueueExecutor()
        let mock = MockHALBackend()
        let ring = atk_ring_create(4096, 8)!
        let rtCtx = atk_rt_context_create(ring, 2, false)!
        defer {
            atk_rt_context_destroy(rtCtx)
            atk_ring_destroy(ring)
        }
        let ctxAddr = UInt(bitPattern: rtCtx)

        try await executor.run {
            let tapSpec = HALTapSpec(
                target: .systemAudio,
                processObjectIDs: [],
                isExclusive: true,
                sampleRate: 48_000,
                channels: 2
            )
            let handles = try OwnedHALHandles.createAndStart(
                using: mock,
                tapSpec: tapSpec,
                masterClockDeviceUID: "BuiltInSpeakerDevice",
                rtContextProvider: { _ in OpaquePointer(bitPattern: ctxAddr)! }
            )
            mock.resetRecordedOperations()
            handles.invalidateWithoutDestroy()
        }

        #expect(mock.recordedOperations.isEmpty)
        #expect(mock.deadHandleDestroyViolations.isEmpty)
    }

    @Test("HALQueueExecutor runs all operations off main thread and on dedicated HAL queue")
    func halQueueIsolation() async {
        let executor = HALQueueExecutor()
        #expect(!HALQueueExecutor.isOnHALQueue)

        let (onHAL, isMain) = await executor.run {
            (HALQueueExecutor.isOnHALQueue, Thread.isMainThread)
        }
        #expect(onHAL == true)
        #expect(isMain == false)
    }
}

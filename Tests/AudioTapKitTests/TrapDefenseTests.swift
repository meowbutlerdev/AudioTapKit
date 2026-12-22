import AudioTapKit
import Foundation
import Testing

@Suite("5-Trap CoreAudio Defense Integration Tests")
struct TrapDefenseTests {

    @Test("Trap 2: Sustained exact-zero frames emit suspectedPermissionDeniedOrSilent, then signal emits audioSignalDetected")
    func silenceWatchdogDetectsPermissionDeniedAndRecovery() async throws {
        let mock = MockHALBackend()
        let config = TapConfiguration(
            sampleRate: 48_000,
            channels: 2,
            ringBufferCapacityBytes: 65_536,
            silenceWarningAfter: .milliseconds(50),
            drainInterval: .milliseconds(2)
        )
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        let eventTask = Task { () -> [TapEvent] in
            var collected: [TapEvent] = []
            for await event in session.events {
                collected.append(event)
                if case .audioSignalDetected = event {
                    break
                }
            }
            return collected
        }

        try await session.start()

        // Inject 60ms of exact-zero stereo audio (2880 frames = 5760 Float32 zeros at 48 kHz)
        let silentBatch = [Float](repeating: 0.0, count: 960 * 2) // 20ms per batch
        for i in 0..<4 {
            mock.injectInterleavedFrames(silentBatch, channels: 2, hostTime: UInt64(i + 1) * 1000)
            try await Task.sleep(for: .milliseconds(5))
        }

        // Now inject real non-zero audio signal
        let audibleBatch = [Float](repeating: 0.25, count: 480 * 2)
        mock.injectInterleavedFrames(audibleBatch, channels: 2, hostTime: 10_000)

        let events = await eventTask.value
        await session.stop()

        let sawSilenceWarning = events.contains { event in
            if case .suspectedPermissionDeniedOrSilent(_, let remediation) = event {
                return remediation.contains("Screen & System Audio Recording")
            }
            return false
        }
        let sawSignalDetected = events.contains(.audioSignalDetected)

        #expect(sawSilenceWarning)
        #expect(sawSignalDetected)
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)
    }

    @Test("Trap 3: Starting physical mic without coordination fails, while coordinateMicrophoneStart follows pause -> startMic -> resume")
    func microphoneCoexistencePreventsInfiniteHang() async throws {
        let mock = MockHALBackend()
        let config = TapConfiguration(drainInterval: .milliseconds(5))
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)
        try await session.start()

        // 1. Direct uncoordinated mic start while tap is running MUST fail (simulating CoreAudio hang)
        do {
            try mock.simulatePhysicalMicrophoneStart()
            Issue.record("Uncoordinated mic start should have triggered coexistence violation")
        } catch let error as AudioTapError {
            #expect(error.code == .microphoneCoexistenceViolation)
        }

        // 2. Coordinated mic start MUST succeed with exact [stopIOProc -> startPhysicalMicrophone -> startIOProc] order
        mock.resetRecordedOperations()
        let micStarted: Bool = try await session.coordinateMicrophoneStart {
            try mock.simulatePhysicalMicrophoneStart()
            return true
        }
        #expect(micStarted == true)

        let ops = mock.recordedOperations
        #expect(ops.count == 3)
        if case .stopIOProc = ops[0] {} else { Issue.record("Expected stopIOProc first, got \(ops[0])") }
        #expect(ops[1] == .startPhysicalMicrophone)
        if case .startIOProc = ops[2] {} else { Issue.record("Expected startIOProc last, got \(ops[2])") }
        #expect(mock.isAnyTapIOProcRunning == true)

        await session.stop()
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)
    }

    @Test("Trap 4: coreaudiod restart invalidates dead handles with ZERO destroy calls and rebuilds chain")
    func daemonRestartRecoveryWithoutDeadDestroy() async throws {
        let mock = MockHALBackend()
        // Fail the first rebuild start attempt to verify exponential backoff retry succeeds on attempt 2
        let config = TapConfiguration(
            autoRecoverOnDaemonRestart: true,
            maxRecoveryAttempts: 3,
            recoveryInitialBackoff: .milliseconds(10),
            drainInterval: .milliseconds(5)
        )
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        let recoveryTask = Task { () -> [TapEvent] in
            var collected: [TapEvent] = []
            for await event in session.events {
                collected.append(event)
                if case .daemonRestartRecovered = event {
                    break
                }
            }
            return collected
        }

        try await session.start()
        #expect(mock.activeTapCount == 1)
        #expect(mock.activeAggregateCount == 1)

        // Consume a chunk before restart so we can verify monotonic sequenceNumber across recovery
        let preRestartChunkTask = Task { () -> AudioChunk? in
            for await chunk in session.audioChunks {
                return chunk
            }
            return nil
        }
        mock.injectInterleavedFrames([0.2, -0.2, 0.3, -0.3], channels: 2, hostTime: 11_111)
        let preRestartChunk = await preRestartChunkTask.value
        #expect(preRestartChunk?.sequenceNumber == 0)

        // Inject 1 transient failure on rebuild, then simulate coreaudiod crash/restart
        mock.setRemainingStartFailures(1)
        mock.simulateDaemonRestart()

        let events = await recoveryTask.value

        #expect(events.contains(.daemonRestartDetected))
        #expect(events.contains(.daemonRestartRecovered(attempt: 2)))
        #expect(mock.deadHandleDestroyViolations.isEmpty)
        #expect(mock.discardedDeadIOProcCount == 1)
        #expect(mock.discardedDeadListenerCount == 1)
        #expect(mock.activeTapCount == 1)
        #expect(mock.activeAggregateCount == 1)
        #expect(mock.isAnyTapIOProcRunning == true)

        // Verify audio flows on the rebuilt chain with monotonically increasing sequenceNumber
        let chunkTask = Task { () -> AudioChunk? in
            for await chunk in session.audioChunks {
                return chunk
            }
            return nil
        }
        mock.injectInterleavedFrames([0.4, -0.4, 0.5, -0.5], channels: 2, hostTime: 55_555)
        let recoveredChunk = await chunkTask.value
        #expect(recoveredChunk != nil)
        #expect(recoveredChunk?.frameCount == 2)
        #expect((recoveredChunk?.sequenceNumber ?? 0) > (preRestartChunk?.sequenceNumber ?? 0))

        await session.stop()
        #expect(mock.deadHandleDestroyViolations.isEmpty)
        #expect(mock.offHALQueueViolations.isEmpty)
    }

    @Test("Trap 1: Ring buffer overrun drops non-blockingly and emits ringBufferOverrun event with exact drop count")
    func ringBufferOverrunReportedWithoutBlocking() async throws {
        let mock = MockHALBackend()
        // Small 1024-byte ring buffer (128 stereo Float32 frames) + slow drain interval to force overrun
        let config = TapConfiguration(
            sampleRate: 48_000,
            channels: 2,
            ringBufferCapacityBytes: 1024,
            drainInterval: .milliseconds(40)
        )
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        let overrunTask = Task { () -> TapEvent? in
            for await event in session.events {
                if case .ringBufferOverrun = event {
                    return event
                }
            }
            return nil
        }

        try await session.start()

        // Fill buffer completely (128 frames) then overflow with 64 frames immediately
        let fill = [Float](repeating: 0.1, count: 128 * 2)
        let overflow = [Float](repeating: 0.2, count: 64 * 2)
        mock.injectInterleavedFrames(fill, channels: 2, hostTime: 100)
        mock.injectInterleavedFrames(overflow, channels: 2, hostTime: 200)

        let event = await overrunTask.value
        await session.stop()

        guard case .ringBufferOverrun(let dropped, let total) = event else {
            Issue.record("Expected ringBufferOverrun event, got \(String(describing: event))")
            return
        }
        #expect(dropped == 64)
        #expect(total == 64)
    }

    @Test("Trap 2 (Zero-Frame Starvation): Zero frames arriving after start emits suspectedPermissionDeniedOrSilent")
    func zeroFrameStarvationTriggersSilenceWarning() async throws {
        let mock = MockHALBackend()
        let config = TapConfiguration(
            sampleRate: 48_000,
            channels: 2,
            silenceWarningAfter: .milliseconds(40),
            drainInterval: .milliseconds(5)
        )
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        let warningTask = Task { () -> TapEvent? in
            for await event in session.events {
                if case .suspectedPermissionDeniedOrSilent = event {
                    return event
                }
            }
            return nil
        }

        try await session.start()
        // Inject ZERO frames (simulating macOS TCC denial delivering 0 callbacks)
        let event = await warningTask.value
        await session.stop()

        guard case .suspectedPermissionDeniedOrSilent(_, let remediation) = event else {
            Issue.record("Expected suspectedPermissionDeniedOrSilent on 0-frame starvation")
            return
        }
        #expect(remediation.contains("Screen & System Audio Recording"))
    }
}

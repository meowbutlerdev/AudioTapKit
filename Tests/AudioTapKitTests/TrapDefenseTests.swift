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

        // 2. Coordinated mic start MUST succeed with exact [stopIOProc -> startPhysicalMicrophone -> startIOProc -> deviceInputStreamFormat] order
        mock.resetRecordedOperations()
        let micStarted: Bool = try await session.coordinateMicrophoneStart {
            try mock.simulatePhysicalMicrophoneStart()
            return true
        }
        #expect(micStarted == true)

        let ops = mock.recordedOperations
        #expect(ops.count == 4)
        if case .stopIOProc = ops[0] {} else { Issue.record("Expected stopIOProc first, got \(ops[0])") }
        #expect(ops[1] == .startPhysicalMicrophone)
        if case .startIOProc = ops[2] {} else { Issue.record("Expected startIOProc third, got \(ops[2])") }
        if case .deviceInputStreamFormat = ops[3] {} else { Issue.record("Expected deviceInputStreamFormat refresh last, got \(ops[3])") }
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
        #expect(mock.discardedDeadDeviceFormatListenerCount == 1)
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

    @Test("Default output device change with autoFollowDefaultOutputDevice: false emits event without rebuilding")
    func defaultOutputChangeDoesNotRebuildByDefault() async throws {
        let mock = MockHALBackend(defaultOutputUID: "BuiltInSpeakerDevice")
        let config = TapConfiguration(
            drainInterval: .milliseconds(5),
            autoFollowDefaultOutputDevice: false
        )
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        let eventTask = Task { () -> TapEvent? in
            for await event in session.events {
                if case .defaultOutputDeviceChanged = event {
                    return event
                }
            }
            return nil
        }

        try await session.start()
        mock.resetRecordedOperations()

        mock.triggerDefaultOutputDeviceChanged(newUID: "AirPodsProDevice")
        let event = await eventTask.value
        try await Task.sleep(for: .milliseconds(30))

        #expect(event == .defaultOutputDeviceChanged(deviceUID: "AirPodsProDevice"))
        // Should only query defaultOutputDeviceUID, never tear down or recreate the tap
        #expect(mock.recordedOperations == [.defaultOutputDeviceUID])
        #expect(mock.activeTapCount == 1)
        #expect(mock.activeAggregateCount == 1)

        await session.stop()
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)
    }

    @Test("Default output device auto-follow debounces switches, tears down in reverse order, and preserves sequence continuity")
    func defaultOutputAutoFollowRebuildsCleanlyWithDebounce() async throws {
        let mock = MockHALBackend(
            defaultOutputUID: "BuiltInSpeakerDevice",
            streamFormat: HALStreamFormat(sampleRate: 48_000, channels: 2, isNonInterleaved: false)
        )
        let config = TapConfiguration(
            drainInterval: .milliseconds(5),
            autoFollowDefaultOutputDevice: true,
            defaultOutputSwitchDebounce: .milliseconds(40)
        )
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        let switchEventTask = Task { () -> [TapEvent] in
            var collected: [TapEvent] = []
            for await event in session.events {
                collected.append(event)
                if case .defaultOutputDeviceSwitched = event {
                    break
                }
            }
            return collected
        }

        try await session.start()

        // Consume a chunk on the initial 48 kHz device
        let preSwitchChunkTask = Task { () -> AudioChunk? in
            for await chunk in session.audioChunks {
                return chunk
            }
            return nil
        }
        mock.injectInterleavedFrames([0.2, -0.2, 0.3, -0.3], channels: 2, hostTime: 1_000)
        let preSwitchChunk = await preSwitchChunkTask.value
        #expect(preSwitchChunk?.sampleRate == 48_000)
        #expect(preSwitchChunk?.sequenceNumber == 0)

        mock.resetRecordedOperations()

        // Simulate rapid Bluetooth switch (HFP -> A2DP 44.1 kHz) within the debounce window
        mock.triggerDefaultOutputDeviceChanged(newUID: "AirPodsHFP")
        try await Task.sleep(for: .milliseconds(10))
        mock.setStreamFormat(HALStreamFormat(sampleRate: 44_100, channels: 2, isNonInterleaved: false))
        mock.triggerDefaultOutputDeviceChanged(newUID: "AirPodsA2DP")

        let events = await switchEventTask.value
        #expect(events.contains(.defaultOutputDeviceChanged(deviceUID: "AirPodsHFP")))
        #expect(events.contains(.defaultOutputDeviceChanged(deviceUID: "AirPodsA2DP")))
        #expect(events.contains(.defaultOutputDeviceSwitched(deviceUID: "AirPodsA2DP", sampleRate: 44_100, channels: 2)))

        // Verify strict reverse-order teardown of the old chain followed by a single rebuild on AirPodsA2DP
        let ops = mock.recordedOperations
        let createAggSpecs: [HALAggregateSpec] = ops.compactMap {
            if case .createAggregateDevice(let spec) = $0 { return spec }
            return nil
        }
        #expect(createAggSpecs.count == 1)
        #expect(createAggSpecs[0].masterClockDeviceUID == "AirPodsA2DP")

        let stopIdx = ops.firstIndex { if case .stopIOProc = $0 { return true }; return false }
        let destroyIOIdx = ops.firstIndex { if case .destroyIOProc = $0 { return true }; return false }
        let destroyAggIdx = ops.firstIndex { if case .destroyAggregateDevice = $0 { return true }; return false }
        let destroyTapIdx = ops.firstIndex { if case .destroyProcessTap = $0 { return true }; return false }
        let recreateTapIdx = ops.firstIndex { $0 == .createProcessTap }
        #expect(stopIdx != nil && destroyIOIdx != nil && destroyAggIdx != nil && destroyTapIdx != nil && recreateTapIdx != nil)
        if let s = stopIdx, let dio = destroyIOIdx, let dagg = destroyAggIdx, let dtap = destroyTapIdx, let rtap = recreateTapIdx {
            #expect(s < dio && dio < dagg && dagg < dtap && dtap < rtap)
        }

        // Verify audio continues on the rebuilt 44.1 kHz chain with monotonically increasing sequenceNumber
        let postSwitchChunkTask = Task { () -> AudioChunk? in
            for await chunk in session.audioChunks {
                return chunk
            }
            return nil
        }
        mock.injectInterleavedFrames([0.5, -0.5, 0.6, -0.6], channels: 2, hostTime: 9_000)
        let postSwitchChunk = await postSwitchChunkTask.value
        #expect(postSwitchChunk?.sampleRate == 44_100)
        #expect((postSwitchChunk?.sequenceNumber ?? 0) > (preSwitchChunk?.sequenceNumber ?? 0))

        await session.stop()
        #expect(mock.activeTapCount == 0)
        #expect(mock.activeAggregateCount == 0)
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)
        #expect(mock.deadHandleDestroyViolations.isEmpty)
    }

    @Test("Default output device auto-follow failure emits defaultOutputDeviceSwitchFailed and stops cleanly")
    func defaultOutputAutoFollowFailureStopsCleanly() async throws {
        let mock = MockHALBackend(defaultOutputUID: "BuiltInSpeakerDevice")
        let config = TapConfiguration(
            drainInterval: .milliseconds(5),
            autoFollowDefaultOutputDevice: true,
            defaultOutputSwitchDebounce: .milliseconds(10)
        )
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        let eventsTask = Task { () -> [TapEvent] in
            var collected: [TapEvent] = []
            for await event in session.events {
                collected.append(event)
            }
            return collected
        }

        try await session.start()
        mock.setFailStage(.createAggregateDevice)
        mock.triggerDefaultOutputDeviceChanged(newUID: "BrokenBluetoothDevice")

        let events = await eventsTask.value
        let sawFailure = events.contains { event in
            if case .defaultOutputDeviceSwitchFailed(let uid, let error) = event {
                return uid == "BrokenBluetoothDevice" && error.code == .aggregateDeviceCreationFailed
            }
            return false
        }

        #expect(sawFailure)
        #expect(events.contains(.stopped))
        #expect(await session.state == .stopped)
        #expect(mock.activeTapCount == 0)
        #expect(mock.activeAggregateCount == 0)
        #expect(mock.isAnyTapIOProcRunning == false)
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)
    }

    @Test("Default output device switch during coordinateMicrophoneStart is deferred until mic start finishes")
    func outputSwitchDeferredDuringMicrophoneCoordination() async throws {
        let mock = MockHALBackend(defaultOutputUID: "BuiltInSpeakerDevice")
        let config = TapConfiguration(
            drainInterval: .milliseconds(5),
            autoFollowDefaultOutputDevice: true,
            defaultOutputSwitchDebounce: .zero
        )
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        let switchEventTask = Task { () -> TapEvent? in
            for await event in session.events {
                if case .defaultOutputDeviceSwitched = event {
                    return event
                }
            }
            return nil
        }

        try await session.start()

        let micResult: Bool = try await session.coordinateMicrophoneStart {
            // Trigger output switch while tap is paused for microphone startup
            mock.triggerDefaultOutputDeviceChanged(newUID: "AirPodsProDevice")
            try await Task.sleep(for: .milliseconds(30))
            // Physical mic start must STILL succeed because rebuild was deferred
            try mock.simulatePhysicalMicrophoneStart()
            return true
        }
        #expect(micResult == true)

        let switchedEvent = await switchEventTask.value
        #expect(switchedEvent == .defaultOutputDeviceSwitched(deviceUID: "AirPodsProDevice", sampleRate: 48_000, channels: 2))
        #expect(mock.activeTapCount == 1)
        #expect(mock.activeAggregateCount == 1)
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)

        await session.stop()
    }

    @Test("Zero-debounce consecutive output switches do not cancel in-flight rebuild and settle on latest device")
    func zeroDebounceConsecutiveOutputSwitchesSettleOnLatest() async throws {
        let mock = MockHALBackend(defaultOutputUID: "BuiltInSpeakerDevice")
        let config = TapConfiguration(
            drainInterval: .milliseconds(5),
            autoFollowDefaultOutputDevice: true,
            defaultOutputSwitchDebounce: .zero
        )
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        let finalSwitchTask = Task { () -> TapEvent? in
            for await event in session.events {
                if case .defaultOutputDeviceSwitched(let uid, _, _) = event, uid == "FinalStudioDisplay" {
                    return event
                }
            }
            return nil
        }

        try await session.start()
        mock.setCreateTapDelay(.milliseconds(25))

        // Fire first switch and then a second switch while the first rebuild is in flight
        mock.triggerDefaultOutputDeviceChanged(newUID: "IntermediateAirPods")
        try await Task.sleep(for: .milliseconds(5))
        mock.triggerDefaultOutputDeviceChanged(newUID: "FinalStudioDisplay")

        let event = await finalSwitchTask.value
        #expect(event == .defaultOutputDeviceSwitched(deviceUID: "FinalStudioDisplay", sampleRate: 48_000, channels: 2))
        #expect(mock.activeTapCount == 1)
        #expect(mock.activeAggregateCount == 1)
        #expect(mock.isAnyTapIOProcRunning == true)

        // Verify audio still flows after settling
        mock.setCreateTapDelay(nil)
        let chunkTask = Task { () -> AudioChunk? in
            for await chunk in session.audioChunks {
                return chunk
            }
            return nil
        }
        mock.injectInterleavedFrames([0.3, -0.3, 0.4, -0.4], channels: 2, hostTime: 12_000)
        let chunk = await chunkTask.value
        #expect(chunk != nil)

        await session.stop()
        #expect(mock.activeTapCount == 0)
        #expect(mock.activeAggregateCount == 0)
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)
    }

    @Test("Trap 4: coreaudiod recovery cleans up HAL chain when installSystemListeners fails before retrying")
    func daemonRecoveryCleansUpChainWhenListenerInstallFails() async throws {
        let mock = MockHALBackend()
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
        mock.setRemainingListenerInstallFailures(1)
        mock.simulateDaemonRestart()

        let events = await recoveryTask.value
        #expect(events.contains(.daemonRestartDetected))
        #expect(events.contains(.daemonRestartRecovered(attempt: 2)))
        #expect(mock.activeTapCount == 1)
        #expect(mock.activeAggregateCount == 1)
        #expect(mock.isAnyTapIOProcRunning == true)

        await session.stop()
        #expect(mock.activeTapCount == 0)
        #expect(mock.activeAggregateCount == 0)
        #expect(mock.deadHandleDestroyViolations.isEmpty)
        #expect(mock.offHALQueueViolations.isEmpty)
    }

    @Test("Trap 4: stop() awaits in-flight coreaudiod recovery before returning with zero leaked handles")
    func stopAwaitsInFlightDaemonRecovery() async throws {
        final class AtomicFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var flag = false

            var value: Bool {
                lock.lock()
                defer { lock.unlock() }
                return flag
            }

            func setTrue() {
                lock.lock()
                flag = true
                lock.unlock()
            }
        }

        let mock = MockHALBackend()
        let config = TapConfiguration(
            autoRecoverOnDaemonRestart: true,
            maxRecoveryAttempts: 3,
            recoveryInitialBackoff: .milliseconds(5),
            drainInterval: .milliseconds(5)
        )
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        try await session.start()

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        mock.setCreateTapGate(entered: entered, release: release)
        mock.simulateDaemonRestart()

        // Wait deterministically until recoveryTask has entered createProcessTap().
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                entered.wait()
                continuation.resume()
            }
        }

        let stopCompleted = AtomicFlag()
        let stopTask = Task {
            await session.stop()
            stopCompleted.setTrue()
        }

        // While createProcessTap() is still gated, stop() must remain pending awaiting recoveryTask.
        try await Task.sleep(for: .milliseconds(25))
        #expect(stopCompleted.value == false)

        release.signal()
        await stopTask.value

        #expect(stopCompleted.value == true)
        #expect(await session.state == .stopped)
        #expect(mock.activeTapCount == 0)
        #expect(mock.activeAggregateCount == 0)
        #expect(mock.isAnyTapIOProcRunning == false)
        #expect(mock.deadHandleDestroyViolations.isEmpty)
        #expect(mock.offHALQueueViolations.isEmpty)
    }

    @Test("Trap 4 + Exclusion: failed exclusion refresh during recovery retries after transitioning to running")
    func excludingRecoveryFailureRetriesAfterTransitionToRunning() async throws {
        let initialProcess = HALProcessInfo(
            objectID: 1001,
            pid: 1001,
            bundleID: "com.example.other",
            isRunningOutput: true
        )
        let mock = MockHALBackend(processes: [initialProcess])
        let config = TapConfiguration(
            autoRecoverOnDaemonRestart: true,
            maxRecoveryAttempts: 3,
            recoveryInitialBackoff: .milliseconds(5),
            drainInterval: .milliseconds(5)
        )
        let session = AudioTapSession(
            target: .excluding(bundleIDs: ["com.example.secret"]),
            configuration: config,
            backend: mock
        )

        let eventsTask = Task { () -> [TapEvent] in
            var collected: [TapEvent] = []
            for await event in session.events {
                collected.append(event)
                if case .targetProcessesUpdated(let pids, let objectIDs) = event,
                   pids == [777], objectIDs == [777] {
                    break
                }
            }
            return collected
        }

        try await session.start()

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        mock.setCreateTapGate(entered: entered, release: release)
        mock.simulateDaemonRestart()

        // Wait until recovery rebuild has already enumerated processes and entered createProcessTap().
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                entered.wait()
                continuation.resume()
            }
        }

        // A new excluded process launches during recovery, and the immediate post-rebuild update fails once.
        let secretProcess = HALProcessInfo(
            objectID: 777,
            pid: 777,
            bundleID: "com.example.secret",
            isRunningOutput: true
        )
        mock.setProcesses([initialProcess, secretProcess])
        mock.setRemainingUpdateTapProcessesFailures(1)
        release.signal()

        let events = await eventsTask.value
        #expect(events.contains(.daemonRestartDetected))
        #expect(events.contains(.daemonRestartRecovered(attempt: 1)))
        #expect(events.contains(.targetProcessesUpdated(pids: [777], objectIDs: [777])))

        let appliedExclusion = mock.recordedOperations.contains { op in
            if case .updateTapProcesses(_, let ids, let isExclusive) = op {
                return ids == [777] && isExclusive
            }
            return false
        }
        #expect(appliedExclusion)

        await session.stop()
        #expect(mock.activeTapCount == 0)
        #expect(mock.activeAggregateCount == 0)
        #expect(mock.deadHandleDestroyViolations.isEmpty)
        #expect(mock.offHALQueueViolations.isEmpty)
    }

    @Test("System audio target skips listAudioProcesses HAL enumeration on startup")
    func systemAudioSkipsProcessListEnumeration() async throws {
        let mock = MockHALBackend()
        let session = AudioTapSession(target: .systemAudio, backend: mock)
        try await session.start()
        #expect(!mock.recordedOperations.contains(.listAudioProcesses))
        await session.stop()
    }

    @Test("Trap 3 + Bluetooth HFP: coordinateMicrophoneStart refreshes chunk sampleRate when device switches from 48 kHz to 24 kHz")
    func coordinateMicrophoneStartRefreshesDynamicSampleRate() async throws {
        let mock = MockHALBackend(
            defaultOutputUID: "AirPodsProDevice",
            streamFormat: HALStreamFormat(sampleRate: 48_000, channels: 2, isNonInterleaved: false)
        )
        let config = TapConfiguration(drainInterval: .milliseconds(2))
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)
        try await session.start()

        let firstChunkTask = Task { () -> AudioChunk? in
            for await chunk in session.audioChunks { return chunk }
            return nil
        }
        mock.injectInterleavedFrames([0.2, -0.2, 0.3, -0.3], channels: 2, hostTime: 1_000)
        let firstChunk = await firstChunkTask.value
        #expect(firstChunk?.sampleRate == 48_000)

        try await session.coordinateMicrophoneStart {
            try mock.simulatePhysicalMicrophoneStart()
            mock.setStreamFormat(HALStreamFormat(sampleRate: 24_000, channels: 2, isNonInterleaved: false))
        }

        let hfpChunkTask = Task { () -> AudioChunk? in
            for await chunk in session.audioChunks { return chunk }
            return nil
        }
        mock.injectInterleavedFrames([0.4, -0.4, 0.5, -0.5], channels: 2, hostTime: 2_000)
        let hfpChunk = await hfpChunkTask.value
        #expect(hfpChunk?.sampleRate == 24_000)

        await session.stop()
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)
        #expect(mock.deadHandleDestroyViolations.isEmpty)
    }

    @Test("Dynamic sample-rate change on active aggregate device updates chunk sampleRate via device format listener")
    func deviceFormatListenerUpdatesSampleRateMidStream() async throws {
        let mock = MockHALBackend(
            defaultOutputUID: "AirPodsProDevice",
            streamFormat: HALStreamFormat(sampleRate: 48_000, channels: 2, isNonInterleaved: false)
        )
        let config = TapConfiguration(drainInterval: .milliseconds(2))
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)
        try await session.start()

        mock.triggerDeviceFormatChanged(newFormat: HALStreamFormat(sampleRate: 24_000, channels: 2, isNonInterleaved: false))
        let downshiftChunk = try await waitForChunkSampleRate(
            session: session,
            mock: mock,
            expectedRate: 24_000,
            startingHostTime: 3_000
        )
        #expect(downshiftChunk?.sampleRate == 24_000)

        mock.triggerDeviceFormatChanged(newFormat: HALStreamFormat(sampleRate: 48_000, channels: 2, isNonInterleaved: false))
        let upshiftChunk = try await waitForChunkSampleRate(
            session: session,
            mock: mock,
            expectedRate: 48_000,
            startingHostTime: 50_000
        )
        #expect(upshiftChunk?.sampleRate == 48_000)

        await session.stop()
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)
        #expect(mock.deadHandleDestroyViolations.isEmpty)
    }

    @Test("Device format listener installation failure rolls back HAL chain and drain loop cleanly")
    func deviceFormatListenerInstallFailureRollsBackChainCleanly() async throws {
        let mock = MockHALBackend()
        mock.setRemainingDeviceFormatListenerInstallFailures(1)
        let config = TapConfiguration(drainInterval: .milliseconds(5))
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        do {
            try await session.start()
            Issue.record("Expected start() to fail when device format listener installation fails")
        } catch let error as AudioTapError {
            #expect(error.code == .halOperationFailed)
        }

        #expect(await session.state == .idle)
        #expect(mock.activeTapCount == 0)
        #expect(mock.activeAggregateCount == 0)
        #expect(mock.isAnyTapIOProcRunning == false)
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)
        #expect(mock.deadHandleDestroyViolations.isEmpty)
    }

    @Test("Format notification arriving before deviceFormatListener is published is retained and reconciled")
    func formatNotificationBeforeListenerPublicationIsRetained() async throws {
        let mock = MockHALBackend(
            defaultOutputUID: "AirPodsProDevice",
            streamFormat: HALStreamFormat(sampleRate: 48_000, channels: 2, isNonInterleaved: false)
        )
        let config = TapConfiguration(drainInterval: .milliseconds(2))
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        // Fire a 48 kHz -> 24 kHz notification right after the subscribe-and-refresh read on the
        // HAL queue, while SessionActor is still suspended awaiting executor.run (before
        // deviceFormatListener is published), and wait deterministically on an actor checkpoint.
        let retained = DispatchSemaphore(value: 0)
        await session.setOnEarlyFormatNotificationRetained {
            retained.signal()
        }
        mock.setOnDeviceFormatInstallRefresh {
            mock.triggerDeviceFormatChanged(
                newFormat: HALStreamFormat(sampleRate: 24_000, channels: 2, isNonInterleaved: false)
            )
            let waitResult = retained.wait(timeout: .now() + .seconds(2))
            #expect(waitResult == .success)
        }

        let startedEventTask = Task { () -> TapEvent? in
            for await event in session.events {
                if case .started = event {
                    return event
                }
            }
            return nil
        }

        try await session.start()

        let startedEvent = await startedEventTask.value
        #expect(startedEvent == .started(target: .systemAudio, sampleRate: 24_000, channels: 2))

        let firstChunkTask = Task { () -> AudioChunk? in
            for await chunk in session.audioChunks { return chunk }
            return nil
        }
        mock.injectInterleavedFrames([0.2, -0.2, 0.3, -0.3], channels: 2, hostTime: 10_000)
        let firstChunk = await firstChunkTask.value
        #expect(firstChunk?.sampleRate == 24_000)

        await session.stop()
        #expect(mock.offHALQueueViolations.isEmpty)
        #expect(mock.mainThreadViolations.isEmpty)
        #expect(mock.deadHandleDestroyViolations.isEmpty)
    }

    private func waitForChunkSampleRate(
        session: AudioTapSession,
        mock: MockHALBackend,
        expectedRate: Double,
        startingHostTime: UInt64,
        timeout: Duration = .seconds(2)
    ) async throws -> AudioChunk? {
        try await withThrowingTaskGroup(of: AudioChunk?.self) { group in
            group.addTask {
                for await chunk in session.audioChunks {
                    if chunk.sampleRate == expectedRate {
                        return chunk
                    }
                }
                return nil
            }
            group.addTask {
                let deadline = ContinuousClock.now + timeout
                var hostTime = startingHostTime
                while !Task.isCancelled && ContinuousClock.now < deadline {
                    mock.injectInterleavedFrames([0.1, -0.1, 0.2, -0.2], channels: 2, hostTime: hostTime)
                    hostTime += 1_000
                    try await Task.sleep(for: .milliseconds(5))
                }
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

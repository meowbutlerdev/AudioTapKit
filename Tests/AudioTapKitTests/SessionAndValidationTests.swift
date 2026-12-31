import AudioTapKit
import Foundation
import Testing

@Suite("Session Lifecycle, Configuration Validation & Edge-Case Tests")
struct SessionAndValidationTests {

    @Test("TapConfiguration.validate rejects invalid sampleRate, channels, capacity, and recovery attempts")
    func configurationValidationBounds() {
        #expect(throws: AudioTapError.self) {
            try TapConfiguration(sampleRate: 0).validate()
        }
        #expect(throws: AudioTapError.self) {
            try TapConfiguration(sampleRate: .nan).validate()
        }
        #expect(throws: AudioTapError.self) {
            try TapConfiguration(channels: 0).validate()
        }
        #expect(throws: AudioTapError.self) {
            try TapConfiguration(channels: 4).validate()
        }
        #expect(throws: AudioTapError.self) {
            try TapConfiguration(ringBufferCapacityBytes: 512).validate()
        }
        #expect(throws: AudioTapError.self) {
            try TapConfiguration(maxRecoveryAttempts: 0).validate()
        }
        #expect(throws: AudioTapError.self) {
            try TapConfiguration(silenceWarningAfter: .zero).validate()
        }
        #expect(throws: AudioTapError.self) {
            try TapConfiguration(recoveryInitialBackoff: .zero).validate()
        }
        #expect(throws: AudioTapError.self) {
            try TapConfiguration(drainInterval: .zero).validate()
        }
        #expect(throws: AudioTapError.self) {
            try TapConfiguration(processListDebounce: .milliseconds(-1)).validate()
        }
        #expect(throws: AudioTapError.self) {
            try TapConfiguration(defaultOutputSwitchDebounce: .milliseconds(-1)).validate()
        }

        // Valid mono and stereo configs pass (including zero debounce)
        #expect(throws: Never.self) {
            try TapConfiguration(
                sampleRate: 44_100,
                channels: 1,
                processListDebounce: .zero,
                autoFollowDefaultOutputDevice: true,
                defaultOutputSwitchDebounce: .zero
            ).validate()
            try TapConfiguration(sampleRate: 48_000, channels: 2).validate()
        }
    }

    @Test("stop() is idempotent and restarting a stopped session throws invalidState")
    func stopIdempotencyAndSingleUseSession() async throws {
        let mock = MockHALBackend()
        let session = AudioTapSession(target: .systemAudio, backend: mock)

        try await session.start()
        #expect(await session.state == .running)

        await session.stop()
        #expect(await session.state == .stopped)

        // Second stop() must be a safe no-op
        await session.stop()
        #expect(await session.state == .stopped)

        // Calling start() on a stopped session must throw invalidState instead of silently producing dead streams
        do {
            try await session.start()
            Issue.record("Expected invalidState when restarting a stopped session")
        } catch let error as AudioTapError {
            #expect(error.code == .invalidState)
        }
    }

    @Test("stop() called concurrently while start() is in flight prevents zombie running state and cleans up handles")
    func stopDuringStartPreventsZombieSession() async throws {
        let mock = MockHALBackend()
        mock.setCreateTapDelay(.milliseconds(40))
        let session = AudioTapSession(target: .systemAudio, backend: mock)

        let startTask = Task {
            try await session.start()
        }

        // Wait briefly so start() has entered .starting and is executing createProcessTap on HAL queue
        try await Task.sleep(for: .milliseconds(10))
        await session.stop()

        do {
            try await startTask.value
            Issue.record("Expected start() to throw invalidState when stopped mid-start")
        } catch let error as AudioTapError {
            #expect(error.code == .invalidState)
        }

        #expect(await session.state == .stopped)
        #expect(mock.activeTapCount == 0)
        #expect(mock.activeAggregateCount == 0)
        #expect(mock.isAnyTapIOProcRunning == false)
    }

    @Test("started event reports actual device sample rate and channel count")
    func startedEventReportsActualDeviceFormat() async throws {
        let mock = MockHALBackend(
            streamFormat: HALStreamFormat(sampleRate: 44_100, channels: 1, isNonInterleaved: false)
        )
        let config = TapConfiguration(sampleRate: 48_000, channels: 2)
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        let startedTask = Task { () -> TapEvent? in
            for await event in session.events {
                if case .started = event {
                    return event
                }
            }
            return nil
        }

        try await session.start()
        let event = await startedTask.value
        await session.stop()

        guard case .started(_, let sampleRate, let channels) = event else {
            Issue.record("Expected .started event, got \(String(describing: event))")
            return
        }
        #expect(sampleRate == 44_100)
        #expect(channels == 1)
    }

    @Test("coordinateMicrophoneStart resumes tap and preserves original error when mic closure throws")
    func micCoexistenceResumesTapOnThrow() async throws {
        struct SampleMicFailure: Error, Equatable {}

        let mock = MockHALBackend()
        let session = AudioTapSession(target: .systemAudio, backend: mock)
        try await session.start()

        mock.resetRecordedOperations()
        do {
            _ = try await session.coordinateMicrophoneStart {
                throw SampleMicFailure()
            }
            Issue.record("Expected SampleMicFailure to propagate")
        } catch is SampleMicFailure {
            // Expected
        }

        let ops = mock.recordedOperations
        #expect(ops.count == 3)
        if case .stopIOProc = ops[0] {} else { Issue.record("Expected stopIOProc first, got \(ops[0])") }
        if case .startIOProc = ops[1] {} else { Issue.record("Expected startIOProc resume, got \(ops[1])") }
        if case .deviceInputStreamFormat = ops[2] {} else { Issue.record("Expected deviceInputStreamFormat refresh, got \(ops[2])") }
        #expect(mock.isAnyTapIOProcRunning == true)

        await session.stop()
    }

    @Test("ProcessTreeResolver handles duplicate PIDs in CoreAudio process list without crashing")
    func duplicatePIDDoesNotCrash() throws {
        let audioProcesses: [HALProcessInfo] = [
            .init(objectID: 10, pid: 500, parentPID: 1, bundleID: "com.example.App"),
            .init(objectID: 11, pid: 500, parentPID: 1, bundleID: "com.example.App"),
            .init(objectID: 12, pid: 501, parentPID: 500, bundleID: nil)
        ]

        let resolver = ProcessTreeResolver(nodes: [
            .init(pid: 500, parentPID: 1, bundleID: "com.example.App"),
            .init(pid: 501, parentPID: 500, bundleID: nil)
        ])

        let resolved = try resolver.resolve(
            target: .application(bundleID: "com.example.App"),
            audioProcesses: audioProcesses
        )
        #expect(Set(resolved.processObjectIDs) == Set([10, 11, 12]))
    }

    @Test("AudioChunk planar conversion and signal metrics are accurate")
    func audioChunkMetricsAndPlanarConversion() {
        let interleaved: [Float] = [1.0, -1.0, 0.5, -0.5, 0.0, 0.0]
        let planar = AudioChunk.interleavedToPlanar(interleaved, channels: 2, frameCount: 3)
        #expect(planar == [1.0, 0.5, 0.0, -1.0, -0.5, 0.0])

        let silentChunk = AudioChunk(
            samples: [0, 0, 0, 0],
            frameCount: 2,
            channels: 2,
            sampleRate: 48_000,
            hostTime: 0,
            sequenceNumber: 0
        )
        #expect(silentChunk.isExactZero == true)
        #expect(silentChunk.peakAmplitude == 0)
        #expect(silentChunk.rmsEnergy == 0)

        let activeChunk = AudioChunk(
            samples: [0.5, -0.5, 0.5, -0.5],
            frameCount: 2,
            channels: 2,
            sampleRate: 48_000,
            hostTime: 1,
            sequenceNumber: 1
        )
        #expect(activeChunk.isExactZero == false)
        #expect(activeChunk.peakAmplitude == 0.5)
        #expect(abs(activeChunk.rmsEnergy - 0.5) < 0.0001)
    }

    @Test("TapConfiguration.muteBehavior defaults to .unmuted and forwards .mutedWhenTapped across start and output switches")
    func muteBehaviorForwardedToHALAndPreservedOnSwitch() async throws {
        #expect(TapConfiguration().muteBehavior == .unmuted)

        let mock = MockHALBackend(defaultOutputUID: "BuiltInSpeakerDevice")
        let config = TapConfiguration(
            drainInterval: .milliseconds(5),
            autoFollowDefaultOutputDevice: true,
            defaultOutputSwitchDebounce: .milliseconds(20),
            muteBehavior: .mutedWhenTapped
        )
        let session = AudioTapSession(target: .systemAudio, configuration: config, backend: mock)

        let switchedTask = Task { () -> Bool in
            for await event in session.events {
                if case .defaultOutputDeviceSwitched(let uid, _, _) = event, uid == "AirPodsProUID" {
                    return true
                }
            }
            return false
        }

        try await session.start()
        mock.triggerDefaultOutputDeviceChanged(newUID: "AirPodsProUID")
        let switched = await switchedTask.value
        await session.stop()

        #expect(switched == true)
        #expect(mock.createdTapSpecs.count == 2)
        #expect(mock.createdTapSpecs.allSatisfy { $0.muteBehavior == .mutedWhenTapped })
    }
}

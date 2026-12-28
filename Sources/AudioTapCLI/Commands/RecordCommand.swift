import AudioTapKit
import AVFoundation
import Foundation

enum RecordCommand {
    /// Lightweight AVAudioEngine microphone probe used by `record --with-mic`
    /// to verify Trap 3 (`coordinateMicrophoneStart`) against real macOS hardware.
    private final class MicCaptureProbe: @unchecked Sendable {
        private let engine = AVAudioEngine()
        private let lock = NSLock()
        private var framesCaptured: Int = 0
        private var peakAmplitude: Float = 0
        private var started = false

        func start() throws {
            let inputNode = engine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                throw AudioTapError.microphoneCoexistenceViolation(
                    "No active physical microphone input device detected (channels: \(format.channelCount), sampleRate: \(format.sampleRate))."
                )
            }
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                guard let self, let channelData = buffer.floatChannelData else { return }
                let count = Int(buffer.frameLength)
                var localPeak: Float = 0
                let samples = channelData[0]
                for i in 0..<count {
                    let v = abs(samples[i])
                    if v > localPeak { localPeak = v }
                }
                self.lock.lock()
                self.framesCaptured += count
                if localPeak > self.peakAmplitude {
                    self.peakAmplitude = localPeak
                }
                self.lock.unlock()
            }
            try engine.start()
            started = true
        }

        func stopAndSummary() -> (frames: Int, peak: Float) {
            if started {
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
                started = false
            }
            lock.lock()
            let result = (framesCaptured, peakAmplitude)
            lock.unlock()
            return result
        }
    }

    struct MicCoexistenceReport: Codable, Sendable, Equatable {
        let started: Bool
        let framesCaptured: Int
        let peakAmplitude: Float
        let transitionPhases: [String]
    }

    struct RecordReport: Codable, Sendable, Equatable {
        let target: String
        let outputPath: String
        let durationSeconds: Double
        let sampleRate: Double
        let channels: UInt32
        let totalFrames: Int
        let peakAmplitude: Float
        let droppedFrames: UInt64
        let silenceWarningTriggered: Bool
        let signalDetected: Bool
        let microphoneCoexistence: MicCoexistenceReport?
    }

    struct RecordArguments: Equatable, Sendable {
        let target: TapTarget
        let durationSeconds: Double
        let outputPath: String
        let withMic: Bool
        let followOutput: Bool

        private static let valueFlags: Set<String> = [
            "--target", "--duration", "--output"
        ]
        private static let booleanFlags: Set<String> = [
            "--with-mic", "--follow-output", "--json"
        ]
        private static let knownFlags: Set<String> = valueFlags.union(booleanFlags)

        static func parse(_ args: [String]) throws(AudioTapError) -> RecordArguments {
            let cliRemediation = "Run `audiotap-cli --help` to see supported `record` options."
            var idx = 0
            while idx < args.count {
                let arg = args[idx]
                if valueFlags.contains(arg) {
                    idx += 2
                } else if booleanFlags.contains(arg) {
                    idx += 1
                } else {
                    throw .invalidConfiguration(
                        "Unknown option or unexpected argument '\(arg)'.",
                        causePrefix: "Invalid CLI argument",
                        remediation: cliRemediation
                    )
                }
            }

            let targetRaw = try CLIOutput.requiredFlagValue("--target", in: args, knownFlags: knownFlags) ?? "system"
            let durationRaw = try CLIOutput.requiredFlagValue("--duration", in: args, knownFlags: knownFlags) ?? "5"
            guard let durationSeconds = Double(durationRaw), durationSeconds > 0, durationSeconds.isFinite else {
                throw .invalidConfiguration(
                    "--duration must be a positive finite number of seconds (got '\(durationRaw)').",
                    causePrefix: "Invalid CLI argument",
                    remediation: cliRemediation
                )
            }
            let outputPath = try CLIOutput.requiredFlagValue("--output", in: args, knownFlags: knownFlags) ?? "out.wav"
            guard !outputPath.isEmpty else {
                throw .invalidConfiguration(
                    "--output must be a non-empty file path.",
                    causePrefix: "Invalid CLI argument",
                    remediation: cliRemediation
                )
            }

            let target: TapTarget
            if targetRaw.lowercased() == "system" {
                target = .systemAudio
            } else if let pid = pid_t(targetRaw) {
                target = .process(pid: pid)
            } else {
                target = .application(bundleID: targetRaw)
            }

            return RecordArguments(
                target: target,
                durationSeconds: durationSeconds,
                outputPath: outputPath,
                withMic: args.contains("--with-mic"),
                followOutput: args.contains("--follow-output")
            )
        }
    }

    static func run(args: [String], asJSON: Bool) async throws {
        guard #available(macOS 14.4, *) else {
            let v = ProcessInfo.processInfo.operatingSystemVersionString
            throw AudioTapError.unsupportedOSVersion(current: v)
        }

        let parsed = try RecordArguments.parse(args)
        let target = parsed.target
        let durationSeconds = parsed.durationSeconds
        let outputPath = parsed.outputPath
        let withMic = parsed.withMic
        let followOutput = parsed.followOutput

        let config = TapConfiguration(
            sampleRate: 48_000,
            channels: 2,
            silenceWarningAfter: .seconds(min(2.0, max(0.5, durationSeconds * 0.5))),
            autoFollowDefaultOutputDevice: followOutput
        )

        let outputURL = URL(fileURLWithPath: outputPath)
        // Validate and open the output WAV file before starting the CoreAudio tap
        // so invalid paths fail immediately rather than after the full recording duration.
        let wavWriter = try WAVStreamWriter(
            url: outputURL,
            sampleRate: UInt32(config.sampleRate),
            channels: UInt16(config.channels)
        )

        let session = AudioTapSession(target: target, configuration: config)
        do {
            try await session.start()
        } catch {
            try? wavWriter.finalize()
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }

        let stopWaitFlag = StopWaitCoordinator()

        let statsTask = Task { () -> (UInt64, Bool, Bool, [String], AudioTapError?) in
            var dropped: UInt64 = 0
            var silenceWarned = false
            var signalDetected = false
            var micPhases: [String] = []
            var switchError: AudioTapError?
            for await event in session.events {
                switch event {
                case .ringBufferOverrun(let delta, _):
                    dropped += delta
                case .suspectedPermissionDeniedOrSilent:
                    silenceWarned = true
                case .audioSignalDetected:
                    signalDetected = true
                case .microphoneCoexistenceTransition(let phase):
                    micPhases.append(phase.rawValue)
                case .defaultOutputDeviceSwitchFailed(_, let error):
                    switchError = error
                    await stopWaitFlag.signalStop()
                case .stopped:
                    await stopWaitFlag.signalStop()
                    return (dropped, silenceWarned, signalDetected, micPhases, switchError)
                default:
                    break
                }
            }
            return (dropped, silenceWarned, signalDetected, micPhases, switchError)
        }

        let captureTask = Task { () throws -> (Int, Double, UInt32, Float) in
            do {
                var totalFrames = 0
                var outputSampleRate = config.sampleRate
                var outputChannels = config.channels
                var converter: AudioChunkConverter?
                var peak: Float = 0
                var lastHostTime: UInt64 = 0
                var lastSequenceNumber: UInt64 = 0

                for await chunk in session.audioChunks {
                    if converter == nil {
                        outputSampleRate = chunk.sampleRate
                        outputChannels = chunk.channels
                        wavWriter.updateFormat(sampleRate: UInt32(outputSampleRate), channels: UInt16(outputChannels))
                        converter = try AudioChunkConverter(
                            targetFormat: .init(
                                sampleRate: outputSampleRate,
                                channels: outputChannels,
                                layout: .interleaved
                            )
                        )
                    }

                    let normalized = try converter!.convert(chunk)
                    try wavWriter.append(samples: normalized.samples)
                    totalFrames += normalized.frameCount
                    lastHostTime = chunk.hostTime
                    lastSequenceNumber = chunk.sequenceNumber
                    let chunkPeak = normalized.peakAmplitude
                    if chunkPeak > peak {
                        peak = chunkPeak
                    }
                }
                if let trailing = try converter?.finish(
                    hostTime: lastHostTime,
                    sequenceNumber: lastSequenceNumber &+ 1
                ) {
                    try wavWriter.append(samples: trailing.samples)
                    totalFrames += trailing.frameCount
                    let chunkPeak = trailing.peakAmplitude
                    if chunkPeak > peak {
                        peak = chunkPeak
                    }
                }
                try wavWriter.finalize()
                return (totalFrames, outputSampleRate, outputChannels, peak)
            } catch {
                await stopWaitFlag.signalStop()
                throw error
            }
        }

        let micProbe = withMic ? MicCaptureProbe() : nil
        var micStarted = false
        let micSummary: (frames: Int, peak: Float)?
        do {
            if let micProbe {
                // Brief delay so system tap is actively streaming before starting physical microphone
                try await Task.sleep(for: .milliseconds(300))
                try await session.coordinateMicrophoneStart {
                    try micProbe.start()
                }
                micStarted = true
            }

            await stopWaitFlag.wait(for: .seconds(durationSeconds))
            micSummary = micProbe?.stopAndSummary()
            await session.stop()
        } catch {
            _ = micProbe?.stopAndSummary()
            await session.stop()
            _ = try? await captureTask.value
            _ = await statsTask.value
            throw error
        }

        let (totalFrames, actualRate, actualChannels, peak) = try await captureTask.value
        let (droppedFrames, silenceWarned, signalDetected, micPhases, switchError) = await statsTask.value

        if let switchError {
            throw switchError
        }

        let micReport: MicCoexistenceReport? = micSummary.map { summary in
            MicCoexistenceReport(
                started: micStarted,
                framesCaptured: summary.frames,
                peakAmplitude: summary.peak,
                transitionPhases: micPhases
            )
        }

        let report = RecordReport(
            target: target.displayDescription,
            outputPath: outputPath,
            durationSeconds: durationSeconds,
            sampleRate: actualRate,
            channels: actualChannels,
            totalFrames: totalFrames,
            peakAmplitude: peak,
            droppedFrames: droppedFrames,
            silenceWarningTriggered: silenceWarned,
            signalDetected: signalDetected,
            microphoneCoexistence: micReport
        )

        if asJSON {
            CLIOutput.printJSON(report)
        } else {
            print("Recorded \(totalFrames) frames to \(outputPath)")
            print("  Target:          \(report.target)")
            print("  Format:          \(Int(report.sampleRate)) Hz, \(report.channels)ch Float32")
            print("  Peak Amplitude:  \(String(format: "%.4f", report.peakAmplitude))")
            print("  Dropped Frames:  \(report.droppedFrames)")
            print("  Silence Warning: \(report.silenceWarningTriggered ? "YES (check System Audio Recording permission)" : "no")")
            if let mic = report.microphoneCoexistence {
                print("  Mic Coexistence: started=\(mic.started), frames=\(mic.framesCaptured), peak=\(String(format: "%.4f", mic.peakAmplitude))")
            }
        }
    }
}

private actor StopWaitCoordinator {
    private var signaled = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait(for duration: Duration) async {
        guard !signaled else { return }
        let sleepTask = Task {
            try? await Task.sleep(for: duration)
            self.signalStop()
        }
        await withCheckedContinuation { cont in
            if signaled {
                cont.resume()
            } else {
                continuation = cont
            }
        }
        sleepTask.cancel()
    }

    func signalStop() {
        signaled = true
        if let cont = continuation {
            continuation = nil
            cont.resume()
        }
    }
}



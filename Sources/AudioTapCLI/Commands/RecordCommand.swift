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

        static func parse(_ args: [String]) throws(AudioTapError) -> RecordArguments {
            let targetRaw = CLIOutput.flagValue("--target", in: args) ?? "system"
            let durationRaw = CLIOutput.flagValue("--duration", in: args) ?? "5"
            guard let durationSeconds = Double(durationRaw), durationSeconds > 0, durationSeconds.isFinite else {
                throw AudioTapError.invalidConfiguration("--duration must be a positive finite number of seconds (got '\(durationRaw)').")
            }
            let outputPath = CLIOutput.flagValue("--output", in: args) ?? "out.wav"
            guard !outputPath.isEmpty else {
                throw AudioTapError.invalidConfiguration("--output must be a non-empty file path.")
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
            var totalFrames = 0
            var outputSampleRate = config.sampleRate
            var outputChannels = config.channels
            var lockedFormat = false
            var converter: ChunkFormatConverter?
            var peak: Float = 0

            for await chunk in session.audioChunks {
                if !lockedFormat {
                    outputSampleRate = chunk.sampleRate
                    outputChannels = chunk.channels
                    wavWriter.updateFormat(sampleRate: UInt32(outputSampleRate), channels: UInt16(outputChannels))
                    lockedFormat = true
                }

                let samplesToWrite: [Float]
                let framesToWrite: Int
                if chunk.sampleRate != outputSampleRate || chunk.channels != outputChannels {
                    if converter == nil || converter?.inputSampleRate != chunk.sampleRate || converter?.inputChannels != chunk.channels {
                        converter = try ChunkFormatConverter(
                            inputSampleRate: chunk.sampleRate,
                            inputChannels: chunk.channels,
                            outputSampleRate: outputSampleRate,
                            outputChannels: outputChannels
                        )
                    }
                    let converted = try converter!.convert(interleavedSamples: chunk.samples, frameCount: chunk.frameCount)
                    samplesToWrite = converted.samples
                    framesToWrite = converted.frameCount
                } else {
                    samplesToWrite = chunk.samples
                    framesToWrite = chunk.frameCount
                }

                try wavWriter.append(samples: samplesToWrite)
                totalFrames += framesToWrite
                let chunkPeak = samplesToWrite.reduce(Float(0)) { max($0, abs($1)) }
                if chunkPeak > peak {
                    peak = chunkPeak
                }
            }
            try wavWriter.finalize()
            return (totalFrames, outputSampleRate, outputChannels, peak)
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
            captureTask.cancel()
            statsTask.cancel()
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

/// Resamples/remixes interleaved Float32 chunks when `--follow-output` switches to a device
/// with a different native sample rate or channel count, keeping a single valid WAV stream.
private final class ChunkFormatConverter {
    let inputSampleRate: Double
    let inputChannels: UInt32
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter

    init(
        inputSampleRate: Double,
        inputChannels: UInt32,
        outputSampleRate: Double,
        outputChannels: UInt32
    ) throws {
        guard let inFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: inputSampleRate,
            channels: AVAudioChannelCount(inputChannels),
            interleaved: true
        ),
        let outFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: outputSampleRate,
            channels: AVAudioChannelCount(outputChannels),
            interleaved: true
        ),
        let conv = AVAudioConverter(from: inFmt, to: outFmt) else {
            throw AudioTapError.invalidConfiguration(
                "Could not initialize audio format converter from \(inputSampleRate) Hz/\(inputChannels)ch to \(outputSampleRate) Hz/\(outputChannels)ch."
            )
        }
        self.inputSampleRate = inputSampleRate
        self.inputChannels = inputChannels
        self.inputFormat = inFmt
        self.outputFormat = outFmt
        self.converter = conv
    }

    func convert(interleavedSamples: [Float], frameCount: Int) throws -> (samples: [Float], frameCount: Int) {
        guard frameCount > 0 else { return ([], 0) }
        guard let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: inputFormat,
            frameCapacity: AVAudioFrameCount(frameCount)
        ) else {
            throw AudioTapError.invalidConfiguration("Failed to allocate input conversion buffer.")
        }
        inputBuffer.frameLength = AVAudioFrameCount(frameCount)

        let bytesToCopy = interleavedSamples.count * MemoryLayout<Float>.size
        interleavedSamples.withUnsafeBytes { raw in
            if let src = raw.baseAddress,
               let dst = inputBuffer.mutableAudioBufferList.pointee.mBuffers.mData {
                memcpy(dst, src, bytesToCopy)
            }
        }

        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(max(1, Int(ceil(Double(frameCount) * ratio)) + 16))
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: outputCapacity
        ) else {
            throw AudioTapError.invalidConfiguration("Failed to allocate output conversion buffer.")
        }

        let inputBox = OneShotPCMInputBox(inputBuffer)
        var nsError: NSError?
        let status = converter.convert(to: outputBuffer, error: &nsError) { _, outStatus in
            if let buffer = inputBox.take() {
                outStatus.pointee = .haveData
                return buffer
            }
            outStatus.pointee = .noDataNow
            return nil
        }

        if status == .error {
            throw AudioTapError.halOperationFailed(
                operation: "AVAudioConverter.convert(\(nsError?.localizedDescription ?? "unknown"))",
                status: Int32(nsError?.code ?? -1)
            )
        }

        let outFrames = Int(outputBuffer.frameLength)
        let outSampleCount = outFrames * Int(outputFormat.channelCount)
        guard outSampleCount > 0,
              let outPtr = outputBuffer.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
            return ([], 0)
        }
        let convertedSamples = Array(UnsafeBufferPointer(start: outPtr, count: outSampleCount))
        return (convertedSamples, outFrames)
    }
}

/// Transfers a single `AVAudioPCMBuffer` into `AVAudioConverter`'s synchronous `@Sendable` input block
/// without triggering Swift 6 strict-concurrency capture errors on SDKs where `AVAudioPCMBuffer` is non-`Sendable`.
private final class OneShotPCMInputBox: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(_ buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}

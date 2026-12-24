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

    private struct MicCoexistenceReport: Codable, Sendable {
        let started: Bool
        let framesCaptured: Int
        let peakAmplitude: Float
        let transitionPhases: [String]
    }

    private struct RecordReport: Codable, Sendable {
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

    static func run(args: [String], asJSON: Bool) async throws {
        guard #available(macOS 14.4, *) else {
            let v = ProcessInfo.processInfo.operatingSystemVersionString
            throw AudioTapError.unsupportedOSVersion(current: v)
        }

        let targetRaw = CLIOutput.flagValue("--target", in: args) ?? "system"
        let durationRaw = CLIOutput.flagValue("--duration", in: args) ?? "5"
        guard let durationSeconds = Double(durationRaw), durationSeconds > 0, durationSeconds.isFinite else {
            throw AudioTapError.invalidConfiguration("--duration must be a positive finite number of seconds (got '\(durationRaw)').")
        }
        let outputPath = CLIOutput.flagValue("--output", in: args) ?? "out.wav"
        let withMic = args.contains("--with-mic")
        let followOutput = args.contains("--follow-output")

        let target: TapTarget
        if targetRaw.lowercased() == "system" {
            target = .systemAudio
        } else if let pid = pid_t(targetRaw) {
            target = .process(pid: pid)
        } else {
            target = .application(bundleID: targetRaw)
        }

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

        let statsTask = Task { () -> (UInt64, Bool, Bool, [String]) in
            var dropped: UInt64 = 0
            var silenceWarned = false
            var signalDetected = false
            var micPhases: [String] = []
            for await event in session.events {
                switch event {
                case .ringBufferOverrun(_, let total):
                    dropped = total
                case .suspectedPermissionDeniedOrSilent:
                    silenceWarned = true
                case .audioSignalDetected:
                    signalDetected = true
                case .microphoneCoexistenceTransition(let phase):
                    micPhases.append(phase.rawValue)
                case .stopped:
                    return (dropped, silenceWarned, signalDetected, micPhases)
                default:
                    break
                }
            }
            return (dropped, silenceWarned, signalDetected, micPhases)
        }

        let captureTask = Task { () throws -> (Int, Double, UInt32, Float) in
            var totalFrames = 0
            var sampleRate = config.sampleRate
            var channels = config.channels
            var peak: Float = 0

            for await chunk in session.audioChunks {
                sampleRate = chunk.sampleRate
                channels = chunk.channels
                wavWriter.updateFormat(sampleRate: UInt32(sampleRate), channels: UInt16(channels))
                try wavWriter.append(samples: chunk.samples)
                totalFrames += chunk.frameCount
                let chunkPeak = chunk.peakAmplitude
                if chunkPeak > peak {
                    peak = chunkPeak
                }
            }
            try wavWriter.finalize()
            return (totalFrames, sampleRate, channels, peak)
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

            try await Task.sleep(for: .seconds(durationSeconds))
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
        let (droppedFrames, silenceWarned, signalDetected, micPhases) = await statsTask.value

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

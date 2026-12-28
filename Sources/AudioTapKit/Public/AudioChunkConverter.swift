import AVFoundation
import Foundation

extension AudioChunk {
    /// Copies this chunk's Float32 PCM samples into a newly allocated `AVAudioPCMBuffer`.
    ///
    /// Preserves `sampleRate`, `channels`, and `layout` (interleaved vs. non-interleaved/planar).
    public func toAVAudioPCMBuffer() throws(AudioTapError) -> AVAudioPCMBuffer {
        let chunkRemediation = "Ensure AudioChunk has finite sampleRate > 0, channels >= 1, non-negative frameCount, and samples.count >= frameCount * channels."
        guard sampleRate > 0, sampleRate.isFinite else {
            throw .invalidConfiguration("AudioChunk sampleRate must be positive and finite (got \(sampleRate)).", causePrefix: "Invalid AudioChunk", remediation: chunkRemediation)
        }
        guard channels >= 1 else {
            throw .invalidConfiguration("AudioChunk channels must be at least 1 (got \(channels)).", causePrefix: "Invalid AudioChunk", remediation: chunkRemediation)
        }
        guard frameCount >= 0 else {
            throw .invalidConfiguration("AudioChunk frameCount must be non-negative (got \(frameCount)).", causePrefix: "Invalid AudioChunk", remediation: chunkRemediation)
        }
        let (expectedSampleCount, overflow) = frameCount.multipliedReportingOverflow(by: Int(channels))
        guard !overflow, samples.count >= expectedSampleCount else {
            throw .invalidConfiguration(
                overflow
                    ? "AudioChunk frameCount * channels overflows Int (frameCount=\(frameCount), channels=\(channels))."
                    : "AudioChunk samples count (\(samples.count)) is smaller than frameCount * channels (\(expectedSampleCount)).",
                causePrefix: "Invalid AudioChunk",
                remediation: chunkRemediation
            )
        }
        guard let frameLengthUInt32 = AVAudioFrameCount(exactly: frameCount) else {
            throw .invalidConfiguration("AudioChunk frameCount (\(frameCount)) exceeds AVAudioFrameCount.max.", causePrefix: "Invalid AudioChunk", remediation: chunkRemediation)
        }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: layout == .interleaved
        ) else {
            throw .invalidConfiguration(
                "Could not create AVAudioFormat for \(sampleRate) Hz, \(channels)ch, layout=\(layout).",
                causePrefix: "Invalid AudioChunk",
                remediation: chunkRemediation
            )
        }

        let capacity = max(frameLengthUInt32, 1)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw .invalidConfiguration("Failed to allocate AVAudioPCMBuffer for \(frameCount) frames.", causePrefix: "Invalid AudioChunk", remediation: chunkRemediation)
        }
        buffer.frameLength = frameLengthUInt32

        guard frameCount > 0 else {
            return buffer
        }

        switch layout {
        case .interleaved:
            let bytesToCopy = expectedSampleCount * MemoryLayout<Float>.size
            samples.withUnsafeBytes { raw in
                if let src = raw.baseAddress,
                   let dst = buffer.mutableAudioBufferList.pointee.mBuffers.mData {
                    memcpy(dst, src, bytesToCopy)
                }
            }

        case .planar:
            guard let channelData = buffer.floatChannelData else {
                throw .invalidConfiguration("Allocated planar AVAudioPCMBuffer has no floatChannelData.")
            }
            let bytesPerChannel = frameCount * MemoryLayout<Float>.size
            samples.withUnsafeBufferPointer { raw in
                guard let base = raw.baseAddress else { return }
                for ch in 0..<Int(channels) {
                    memcpy(channelData[ch], base.advanced(by: ch * frameCount), bytesPerChannel)
                }
            }
        }

        return buffer
    }
}

/// Resamples and remixes `AudioChunk` streams to a target Float32 PCM format using Apple's
/// built-in `AVFoundation` (`AVAudioConverter`) with zero external dependencies.
///
/// Designed for local AI transcription pipelines (for example, 16 kHz mono Whisper / MLX / CoreML
/// models) and mid-stream format changes when `TapConfiguration.autoFollowDefaultOutputDevice`
/// switches between output devices with different native sample rates.
///
/// Thread-safe: internal `AVAudioConverter` state is serialized via a lock.
public final class AudioChunkConverter: @unchecked Sendable {
    /// Target Float32 PCM output format for `AudioChunkConverter`.
    public struct TargetFormat: Sendable, Equatable, Hashable {
        public let sampleRate: Double
        public let channels: UInt32
        public let layout: AudioChunk.Layout

        public init(
            sampleRate: Double,
            channels: UInt32,
            layout: AudioChunk.Layout = .interleaved
        ) {
            self.sampleRate = sampleRate
            self.channels = channels
            self.layout = layout
        }

        /// Standard 16 kHz mono Float32 PCM format expected by Whisper and most local speech-to-text models.
        public static let whisper16kMono = TargetFormat(
            sampleRate: 16_000,
            channels: 1,
            layout: .interleaved
        )
    }

    private struct InputKey: Equatable {
        let sampleRate: Double
        let channels: UInt32
        let layout: AudioChunk.Layout
    }

    public let targetFormat: TargetFormat

    private let outputFormat: AVAudioFormat
    private let lock = NSLock()
    private var cachedInputKey: InputKey?
    private var converter: AVAudioConverter?

    /// Creates a converter targeting `targetFormat`.
    ///
    /// Throws `AudioTapError.invalidConfiguration` if `sampleRate` is not positive/finite
    /// or `channels` is less than 1.
    public init(targetFormat: TargetFormat) throws(AudioTapError) {
        let formatRemediation = "Ensure TargetFormat.sampleRate is a positive finite number and TargetFormat.channels >= 1."
        guard targetFormat.sampleRate > 0, targetFormat.sampleRate.isFinite else {
            throw .invalidConfiguration(
                "TargetFormat.sampleRate must be a positive finite number (got \(targetFormat.sampleRate)).",
                causePrefix: "Invalid TargetFormat",
                remediation: formatRemediation
            )
        }
        guard targetFormat.channels >= 1 else {
            throw .invalidConfiguration(
                "TargetFormat.channels must be at least 1 (got \(targetFormat.channels)).",
                causePrefix: "Invalid TargetFormat",
                remediation: formatRemediation
            )
        }
        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetFormat.sampleRate,
            channels: AVAudioChannelCount(targetFormat.channels),
            interleaved: targetFormat.layout == .interleaved
        ) else {
            throw .invalidConfiguration(
                "Could not construct output AVAudioFormat for \(targetFormat.sampleRate) Hz, \(targetFormat.channels)ch.",
                causePrefix: "Invalid TargetFormat",
                remediation: formatRemediation
            )
        }

        self.targetFormat = targetFormat
        self.outputFormat = outFormat
    }

    /// Converts `chunk` into `targetFormat`, automatically adapting if the incoming chunk's
    /// sample rate, channel count, or layout changes mid-stream.
    public func convert(_ chunk: AudioChunk) throws(AudioTapError) -> AudioChunk {
        let chunkRemediation = "Ensure AudioChunk has channels >= 1, non-negative frameCount, and samples.count >= frameCount * channels."
        guard chunk.frameCount >= 0 else {
            throw .invalidConfiguration("AudioChunk frameCount must be non-negative (got \(chunk.frameCount)).", causePrefix: "Invalid AudioChunk", remediation: chunkRemediation)
        }
        guard chunk.frameCount > 0 else {
            return AudioChunk(
                samples: [],
                frameCount: 0,
                channels: targetFormat.channels,
                sampleRate: targetFormat.sampleRate,
                layout: targetFormat.layout,
                hostTime: chunk.hostTime,
                sequenceNumber: chunk.sequenceNumber
            )
        }
        guard chunk.channels >= 1 else {
            throw .invalidConfiguration("AudioChunk channels must be at least 1 (got \(chunk.channels)).", causePrefix: "Invalid AudioChunk", remediation: chunkRemediation)
        }
        let (expectedSampleCount, overflow) = chunk.frameCount.multipliedReportingOverflow(by: Int(chunk.channels))
        guard !overflow, chunk.samples.count >= expectedSampleCount else {
            throw .invalidConfiguration(
                overflow
                    ? "AudioChunk frameCount * channels overflows Int (frameCount=\(chunk.frameCount), channels=\(chunk.channels))."
                    : "AudioChunk samples count (\(chunk.samples.count)) is smaller than frameCount * channels (\(expectedSampleCount)).",
                causePrefix: "Invalid AudioChunk",
                remediation: chunkRemediation
            )
        }

        // Fast path when sample rate and channel count already match.
        if chunk.sampleRate == targetFormat.sampleRate && chunk.channels == targetFormat.channels {
            lock.lock()
            if let existing = converter {
                existing.reset()
                converter = nil
                cachedInputKey = nil
            }
            lock.unlock()

            if chunk.layout == targetFormat.layout {
                return chunk
            }
            let convertedSamples: [Float]
            switch (chunk.layout, targetFormat.layout) {
            case (.interleaved, .planar):
                convertedSamples = AudioChunk.interleavedToPlanar(
                    chunk.samples,
                    channels: Int(chunk.channels),
                    frameCount: chunk.frameCount
                )
            case (.planar, .interleaved):
                convertedSamples = AudioChunk.planarToInterleaved(
                    chunk.samples,
                    channels: Int(chunk.channels),
                    frameCount: chunk.frameCount
                )
            default:
                convertedSamples = chunk.samples
            }
            return AudioChunk(
                samples: convertedSamples,
                frameCount: chunk.frameCount,
                channels: targetFormat.channels,
                sampleRate: targetFormat.sampleRate,
                layout: targetFormat.layout,
                hostTime: chunk.hostTime,
                sequenceNumber: chunk.sequenceNumber
            )
        }

        let inputBuffer = try chunk.toAVAudioPCMBuffer()

        lock.lock()
        defer { lock.unlock() }

        let key = InputKey(sampleRate: chunk.sampleRate, channels: chunk.channels, layout: chunk.layout)
        let activeConverter: AVAudioConverter
        if cachedInputKey == key, let existing = converter {
            activeConverter = existing
        } else {
            guard let created = AVAudioConverter(from: inputBuffer.format, to: outputFormat) else {
                throw .invalidConfiguration(
                    "Could not initialize AVAudioConverter from \(chunk.sampleRate) Hz/\(chunk.channels)ch to \(targetFormat.sampleRate) Hz/\(targetFormat.channels)ch."
                )
            }
            if inputBuffer.format.channelCount > outputFormat.channelCount {
                created.downmix = true
            }
            cachedInputKey = key
            converter = created
            activeConverter = created
        }

        let ratio = outputFormat.sampleRate / inputBuffer.format.sampleRate
        let outputCapacity = AVAudioFrameCount(max(1, Int(ceil(Double(chunk.frameCount) * ratio)) + 16))
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: outputCapacity
        ) else {
            throw .invalidConfiguration("Failed to allocate output AVAudioPCMBuffer for conversion.")
        }

        let inputBox = OneShotPCMInputBox(inputBuffer)
        var nsError: NSError?
        let status = activeConverter.convert(to: outputBuffer, error: &nsError) { _, outStatus in
            if let buffer = inputBox.take() {
                outStatus.pointee = .haveData
                return buffer
            }
            outStatus.pointee = .noDataNow
            return nil
        }

        if status == .error {
            throw .halOperationFailed(
                operation: "AVAudioConverter.convert(\(nsError?.localizedDescription ?? "unknown"))",
                status: Int32(nsError?.code ?? -1)
            )
        }

        let outFrames = Int(outputBuffer.frameLength)
        guard outFrames > 0 else {
            return AudioChunk(
                samples: [],
                frameCount: 0,
                channels: targetFormat.channels,
                sampleRate: targetFormat.sampleRate,
                layout: targetFormat.layout,
                hostTime: chunk.hostTime,
                sequenceNumber: chunk.sequenceNumber
            )
        }

        let outSamples = try extractSamples(from: outputBuffer, frameCount: outFrames)
        return AudioChunk(
            samples: outSamples,
            frameCount: outFrames,
            channels: targetFormat.channels,
            sampleRate: targetFormat.sampleRate,
            layout: targetFormat.layout,
            hostTime: chunk.hostTime,
            sequenceNumber: chunk.sequenceNumber
        )
    }

    /// Drains any trailing resampled frames buffered inside `AVAudioConverter` at the end of a
    /// finite stream by signaling `.endOfStream`, then resets internal converter state.
    ///
    /// Call this after the input `AsyncStream<AudioChunk>` completes (for example, before
    /// finalizing a WAV file or completing a finite transcription buffer). Returns `nil` when
    /// no active resampler exists or no trailing frames remain.
    public func finish(
        hostTime: UInt64 = 0,
        sequenceNumber: UInt64 = 0
    ) throws(AudioTapError) -> AudioChunk? {
        lock.lock()
        defer { lock.unlock() }

        guard let activeConverter = converter else {
            return nil
        }

        defer {
            activeConverter.reset()
            converter = nil
            cachedInputKey = nil
        }

        let drainChunkCapacity: AVAudioFrameCount = 4_096
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: drainChunkCapacity
        ) else {
            throw .invalidConfiguration("Failed to allocate output AVAudioPCMBuffer for end-of-stream drain.")
        }

        let channelCount = Int(targetFormat.channels)
        var totalFrames = 0
        var interleavedSamples = [Float]()
        var planarChannels = targetFormat.layout == .planar
            ? Array(repeating: [Float](), count: channelCount)
            : []

        while true {
            outputBuffer.frameLength = 0
            var nsError: NSError?
            let status = activeConverter.convert(to: outputBuffer, error: &nsError) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }

            if status == .error {
                throw .halOperationFailed(
                    operation: "AVAudioConverter.finish(\(nsError?.localizedDescription ?? "unknown"))",
                    status: Int32(nsError?.code ?? -1)
                )
            }

            let frames = Int(outputBuffer.frameLength)
            if frames > 0 {
                switch targetFormat.layout {
                case .interleaved:
                    guard let ptr = outputBuffer.audioBufferList.pointee.mBuffers.mData?
                        .assumingMemoryBound(to: Float.self) else {
                        throw .halOperationFailed(operation: "AVAudioPCMBuffer.interleavedRead", status: -1)
                    }
                    interleavedSamples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: frames * channelCount))

                case .planar:
                    guard let channelData = outputBuffer.floatChannelData else {
                        throw .halOperationFailed(operation: "AVAudioPCMBuffer.planarRead", status: -1)
                    }
                    for ch in 0..<channelCount {
                        planarChannels[ch].append(contentsOf: UnsafeBufferPointer(start: channelData[ch], count: frames))
                    }
                }
                totalFrames += frames
            }

            if status == .endOfStream || frames == 0 {
                break
            }
        }

        guard totalFrames > 0 else {
            return nil
        }

        let finalSamples: [Float]
        switch targetFormat.layout {
        case .interleaved:
            finalSamples = interleavedSamples
        case .planar:
            var merged = [Float]()
            merged.reserveCapacity(totalFrames * channelCount)
            for ch in 0..<channelCount {
                merged.append(contentsOf: planarChannels[ch])
            }
            finalSamples = merged
        }

        return AudioChunk(
            samples: finalSamples,
            frameCount: totalFrames,
            channels: targetFormat.channels,
            sampleRate: targetFormat.sampleRate,
            layout: targetFormat.layout,
            hostTime: hostTime,
            sequenceNumber: sequenceNumber
        )
    }

    /// Resets the internal `AVAudioConverter` resampler state.
    public func reset() {
        lock.lock()
        converter?.reset()
        lock.unlock()
    }

    private func extractSamples(
        from outputBuffer: AVAudioPCMBuffer,
        frameCount: Int
    ) throws(AudioTapError) -> [Float] {
        switch targetFormat.layout {
        case .interleaved:
            let totalCount = frameCount * Int(targetFormat.channels)
            guard let ptr = outputBuffer.audioBufferList.pointee.mBuffers.mData?
                .assumingMemoryBound(to: Float.self) else {
                throw .halOperationFailed(operation: "AVAudioPCMBuffer.interleavedRead", status: -1)
            }
            return Array(UnsafeBufferPointer(start: ptr, count: totalCount))

        case .planar:
            guard let channelData = outputBuffer.floatChannelData else {
                throw .halOperationFailed(operation: "AVAudioPCMBuffer.planarRead", status: -1)
            }
            var planar = [Float]()
            planar.reserveCapacity(frameCount * Int(targetFormat.channels))
            for ch in 0..<Int(targetFormat.channels) {
                planar.append(contentsOf: UnsafeBufferPointer(start: channelData[ch], count: frameCount))
            }
            return planar
        }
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

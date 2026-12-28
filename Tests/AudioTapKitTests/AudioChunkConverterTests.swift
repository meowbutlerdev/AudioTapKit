import AudioTapKit
import AVFoundation
import Foundation
import Testing

@Suite("AudioChunkConverter & AVAudioPCMBuffer Conversion Tests")
struct AudioChunkConverterTests {

    private func makeSineInterleaved(
        frequency: Double = 440,
        sampleRate: Double,
        channels: UInt32,
        frameCount: Int,
        amplitude: Float = 0.5
    ) -> [Float] {
        var samples = [Float](repeating: 0, count: frameCount * Int(channels))
        for frame in 0..<frameCount {
            let value = amplitude * Float(sin(2.0 * Double.pi * frequency * Double(frame) / sampleRate))
            for ch in 0..<Int(channels) {
                samples[frame * Int(channels) + ch] = value
            }
        }
        return samples
    }

    // MARK: - AudioChunk.toAVAudioPCMBuffer & Layout Helpers

    @Test("AudioChunk.planarToInterleaved round-trips with interleavedToPlanar")
    func planarInterleavedRoundTrip() {
        let interleaved: [Float] = [1.0, -1.0, 0.5, -0.5, 0.25, -0.25]
        let planar = AudioChunk.interleavedToPlanar(interleaved, channels: 2, frameCount: 3)
        #expect(planar == [1.0, 0.5, 0.25, -1.0, -0.5, -0.25])

        let restored = AudioChunk.planarToInterleaved(planar, channels: 2, frameCount: 3)
        #expect(restored == interleaved)
    }

    @Test("AudioChunk.toAVAudioPCMBuffer preserves interleaved Float32 format and samples")
    func interleavedChunkToAVAudioPCMBuffer() throws {
        let samples: [Float] = [0.25, -0.25, 0.5, -0.5, 0.75, -0.75]
        let chunk = AudioChunk(
            samples: samples,
            frameCount: 3,
            channels: 2,
            sampleRate: 48_000,
            layout: .interleaved,
            hostTime: 100,
            sequenceNumber: 7
        )

        let buffer = try chunk.toAVAudioPCMBuffer()
        #expect(buffer.format.sampleRate == 48_000)
        #expect(buffer.format.channelCount == 2)
        #expect(buffer.format.isInterleaved == true)
        #expect(buffer.frameLength == 3)

        let ptr = try #require(buffer.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self))
        let copied = Array(UnsafeBufferPointer(start: ptr, count: samples.count))
        #expect(copied == samples)
    }

    @Test("AudioChunk.toAVAudioPCMBuffer preserves planar Float32 channels accurately")
    func planarChunkToAVAudioPCMBuffer() throws {
        let planar: [Float] = [0.1, 0.2, 0.3, -0.1, -0.2, -0.3]
        let chunk = AudioChunk(
            samples: planar,
            frameCount: 3,
            channels: 2,
            sampleRate: 44_100,
            layout: .planar,
            hostTime: 200,
            sequenceNumber: 8
        )

        let buffer = try chunk.toAVAudioPCMBuffer()
        #expect(buffer.format.sampleRate == 44_100)
        #expect(buffer.format.channelCount == 2)
        #expect(buffer.format.isInterleaved == false)
        #expect(buffer.frameLength == 3)

        let channelData = try #require(buffer.floatChannelData)
        let left = Array(UnsafeBufferPointer(start: channelData[0], count: 3))
        let right = Array(UnsafeBufferPointer(start: channelData[1], count: 3))
        #expect(left == [0.1, 0.2, 0.3])
        #expect(right == [-0.1, -0.2, -0.3])
    }

    // MARK: - AudioChunkConverter

    @Test("AudioChunkConverter.whisper16kMono resamples 48 kHz stereo to 16 kHz mono and preserves signal")
    func whisper16kMonoResampling() throws {
        let converter = try AudioChunkConverter(targetFormat: .whisper16kMono)
        #expect(converter.targetFormat.sampleRate == 16_000)
        #expect(converter.targetFormat.channels == 1)
        #expect(converter.targetFormat.layout == .interleaved)

        let chunkFrames = 4_800 // 100 ms at 48 kHz
        let totalInputChunks = 5
        var totalOutputFrames = 0
        var lastOutput: AudioChunk?

        for seq in 0..<totalInputChunks {
            let inputSamples = makeSineInterleaved(sampleRate: 48_000, channels: 2, frameCount: chunkFrames)
            let inputChunk = AudioChunk(
                samples: inputSamples,
                frameCount: chunkFrames,
                channels: 2,
                sampleRate: 48_000,
                layout: .interleaved,
                hostTime: UInt64(12_345 + seq),
                sequenceNumber: UInt64(42 + seq)
            )

            let output = try converter.convert(inputChunk)
            #expect(output.sampleRate == 16_000)
            #expect(output.channels == 1)
            #expect(output.layout == .interleaved)
            #expect(output.hostTime == UInt64(12_345 + seq))
            #expect(output.sequenceNumber == UInt64(42 + seq))
            #expect(output.samples.count == output.frameCount)
            totalOutputFrames += output.frameCount
            lastOutput = output
        }

        // 500 ms at 16 kHz = 8,000 frames (allow small resampler priming latency)
        #expect(totalOutputFrames >= 7_800 && totalOutputFrames <= 8_100)
        #expect((lastOutput?.rmsEnergy ?? 0) > 0.2)
    }

    @Test("AudioChunkConverter fast-path handles matching format and layout-only conversion")
    func fastPathMatchingAndLayoutConversion() throws {
        let converter = try AudioChunkConverter(
            targetFormat: .init(sampleRate: 48_000, channels: 2, layout: .planar)
        )

        let interleavedChunk = AudioChunk(
            samples: [1.0, -1.0, 0.5, -0.5],
            frameCount: 2,
            channels: 2,
            sampleRate: 48_000,
            layout: .interleaved,
            hostTime: 50,
            sequenceNumber: 1
        )
        let planarOut = try converter.convert(interleavedChunk)
        #expect(planarOut.layout == .planar)
        #expect(planarOut.samples == [1.0, 0.5, -1.0, -0.5])
        #expect(planarOut.hostTime == 50)
        #expect(planarOut.sequenceNumber == 1)

        // Already matching layout returns identical chunk
        let passThrough = try converter.convert(planarOut)
        #expect(passThrough == planarOut)
    }

    @Test("AudioChunkConverter adapts seamlessly to mid-stream input format changes")
    func adaptsToMidStreamFormatChange() throws {
        let converter = try AudioChunkConverter(targetFormat: .whisper16kMono)

        let chunk48k = AudioChunk(
            samples: makeSineInterleaved(sampleRate: 48_000, channels: 2, frameCount: 2_400),
            frameCount: 2_400,
            channels: 2,
            sampleRate: 48_000,
            layout: .interleaved,
            hostTime: 1,
            sequenceNumber: 0
        )
        let out1 = try converter.convert(chunk48k)
        #expect(out1.sampleRate == 16_000)
        #expect(out1.channels == 1)
        #expect(out1.frameCount > 0)

        // Simulate AirPods switch to 24 kHz mono
        let chunk24k = AudioChunk(
            samples: makeSineInterleaved(sampleRate: 24_000, channels: 1, frameCount: 1_200),
            frameCount: 1_200,
            channels: 1,
            sampleRate: 24_000,
            layout: .interleaved,
            hostTime: 2,
            sequenceNumber: 1
        )
        let out2 = try converter.convert(chunk24k)
        #expect(out2.sampleRate == 16_000)
        #expect(out2.channels == 1)
        #expect(out2.frameCount > 0)
        #expect(out2.sequenceNumber == 1)

        converter.reset()
        let emptyOut = try converter.convert(
            AudioChunk(samples: [], frameCount: 0, channels: 2, sampleRate: 48_000, hostTime: 3, sequenceNumber: 2)
        )
        #expect(emptyOut.frameCount == 0)
        #expect(emptyOut.sampleRate == 16_000)
        #expect(emptyOut.channels == 1)
        #expect(emptyOut.sequenceNumber == 2)
    }

    @Test("AudioChunkConverter rejects invalid target sampleRate and channel count")
    func rejectsInvalidTargetFormat() {
        for badRate in [0.0, -16_000.0, .nan, .infinity] {
            do {
                _ = try AudioChunkConverter(targetFormat: .init(sampleRate: badRate, channels: 1))
                Issue.record("Expected invalidConfiguration for sampleRate \(badRate)")
            } catch {
                #expect(error.code == .invalidConfiguration)
            }
        }

        do {
            _ = try AudioChunkConverter(targetFormat: .init(sampleRate: 16_000, channels: 0))
            Issue.record("Expected invalidConfiguration for channels == 0")
        } catch {
            #expect(error.code == .invalidConfiguration)
        }
    }

    @Test("AudioChunkConverter rejects truncated sample buffers on fast-path layout conversion instead of trapping")
    func rejectsTruncatedSamplesOnFastPath() throws {
        let toPlanar = try AudioChunkConverter(
            targetFormat: .init(sampleRate: 48_000, channels: 2, layout: .planar)
        )
        let truncatedInterleaved = AudioChunk(
            samples: [0.1],
            frameCount: 2,
            channels: 2,
            sampleRate: 48_000,
            layout: .interleaved,
            hostTime: 0,
            sequenceNumber: 0
        )

        do {
            _ = try toPlanar.convert(truncatedInterleaved)
            Issue.record("Expected invalidConfiguration for truncated interleaved samples")
        } catch {
            #expect(error.code == .invalidConfiguration)
        }

        let toInterleaved = try AudioChunkConverter(
            targetFormat: .init(sampleRate: 48_000, channels: 2, layout: .interleaved)
        )
        let truncatedPlanar = AudioChunk(
            samples: [0.1, 0.2],
            frameCount: 2,
            channels: 2,
            sampleRate: 48_000,
            layout: .planar,
            hostTime: 0,
            sequenceNumber: 1
        )

        do {
            _ = try toInterleaved.convert(truncatedPlanar)
            Issue.record("Expected invalidConfiguration for truncated planar samples")
        } catch {
            #expect(error.code == .invalidConfiguration)
        }
    }

    @Test("AudioChunkConverter and toAVAudioPCMBuffer reject overflowing frameCount * channels without trapping")
    func rejectsOverflowingSampleCount() throws {
        let converter = try AudioChunkConverter(targetFormat: .whisper16kMono)
        let overflowingChunk = AudioChunk(
            samples: [],
            frameCount: Int.max,
            channels: 2,
            sampleRate: 48_000,
            layout: .interleaved,
            hostTime: 0,
            sequenceNumber: 0
        )

        do {
            _ = try overflowingChunk.toAVAudioPCMBuffer()
            Issue.record("Expected invalidConfiguration for overflowing toAVAudioPCMBuffer")
        } catch {
            #expect(error.code == .invalidConfiguration)
        }

        do {
            _ = try converter.convert(overflowingChunk)
            Issue.record("Expected invalidConfiguration for overflowing convert")
        } catch {
            #expect(error.code == .invalidConfiguration)
        }
    }

    @Test("AudioChunkConverter downmixes distinct stereo channels into mono without dropping right channel")
    func downmixesRightOnlyStereoToMono() throws {
        let converter = try AudioChunkConverter(targetFormat: .whisper16kMono)
        let frameCount = 4_800 // 100 ms at 48 kHz
        var rightOnlyStereo = [Float](repeating: 0, count: frameCount * 2)
        for frame in 0..<frameCount {
            rightOnlyStereo[frame * 2] = 0.0 // Left channel silent
            rightOnlyStereo[frame * 2 + 1] = 0.5 * Float(sin(2.0 * Double.pi * 440.0 * Double(frame) / 48_000.0))
        }

        let inputChunk = AudioChunk(
            samples: rightOnlyStereo,
            frameCount: frameCount,
            channels: 2,
            sampleRate: 48_000,
            layout: .interleaved,
            hostTime: 10,
            sequenceNumber: 1
        )

        let out = try converter.convert(inputChunk)
        #expect(out.channels == 1)
        #expect(out.sampleRate == 16_000)
        // With downmix = true, right-only 0.5 amplitude mixes to ~0.25; with downmix = false it drops to 0.0.
        #expect(out.peakAmplitude > 0.15)
        #expect(out.rmsEnergy > 0.1)
    }

    @Test("AudioChunkConverter.finish drains trailing resampled frames and resets state cleanly")
    func finishDrainsTrailingResampledFrames() throws {
        let converter = try AudioChunkConverter(targetFormat: .whisper16kMono)

        // Calling finish() before any resampling returns nil.
        #expect(try converter.finish() == nil)

        let frameCount = 4_800 // 100 ms at 48 kHz -> 1,600 frames at 16 kHz
        let inputChunk = AudioChunk(
            samples: makeSineInterleaved(sampleRate: 48_000, channels: 2, frameCount: frameCount),
            frameCount: frameCount,
            channels: 2,
            sampleRate: 48_000,
            layout: .interleaved,
            hostTime: 100,
            sequenceNumber: 5
        )

        let converted = try converter.convert(inputChunk)
        let trailing = try converter.finish(hostTime: 101, sequenceNumber: 6)

        let drained = try #require(trailing)
        #expect(drained.sampleRate == 16_000)
        #expect(drained.channels == 1)
        #expect(drained.layout == .interleaved)
        #expect(drained.hostTime == 101)
        #expect(drained.sequenceNumber == 6)
        #expect(drained.frameCount > 0)
        #expect(drained.samples.count == drained.frameCount)
        #expect(converted.frameCount + drained.frameCount == 1_600)

        // Subsequent finish() returns nil because state was reset.
        #expect(try converter.finish() == nil)
    }

    @Test("AudioChunkConverter clears stale resampler state when switching to fast-path matching format")
    func clearsStaleConverterOnFastPathSwitch() throws {
        let converter = try AudioChunkConverter(
            targetFormat: .init(sampleRate: 48_000, channels: 2, layout: .interleaved)
        )

        // First convert a 44.1 kHz chunk so an internal AVAudioConverter is created and primed.
        let chunk44k = AudioChunk(
            samples: makeSineInterleaved(sampleRate: 44_100, channels: 2, frameCount: 2_205),
            frameCount: 2_205,
            channels: 2,
            sampleRate: 44_100,
            layout: .interleaved,
            hostTime: 1,
            sequenceNumber: 0
        )
        _ = try converter.convert(chunk44k)

        // Switch to 48 kHz stereo (matches targetFormat -> hits fast path).
        let chunk48k = AudioChunk(
            samples: makeSineInterleaved(sampleRate: 48_000, channels: 2, frameCount: 480),
            frameCount: 480,
            channels: 2,
            sampleRate: 48_000,
            layout: .interleaved,
            hostTime: 2,
            sequenceNumber: 1
        )
        let out = try converter.convert(chunk48k)
        #expect(out == chunk48k)

        // finish() must return nil instead of draining stale 44.1 kHz frames.
        #expect(try converter.finish() == nil)
    }
}

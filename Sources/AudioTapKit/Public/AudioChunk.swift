import Foundation

/// Immutable, `Sendable` chunk of Float32 PCM audio drained from the lock-free ring buffer.
public struct AudioChunk: Sendable, Equatable {
    /// Sample layout in `samples`.
    public enum Layout: Sendable, Equatable {
        /// Samples stored as `[L0, R0, L1, R1, ...]`.
        case interleaved
        /// Samples stored contiguously per channel: `[L0..Ln-1, R0..Rn-1, ...]`.
        case planar
    }

    /// Float32 PCM samples laid out according to `layout`.
    public let samples: [Float]

    /// Number of audio frames (`samples.count / Int(channels)`).
    public let frameCount: Int

    /// Channel count.
    public let channels: UInt32

    /// Sample rate in Hz.
    public let sampleRate: Double

    /// Memory layout of `samples`.
    public let layout: Layout

    /// CoreAudio host timestamp (Mach absolute time ticks) associated with this chunk.
    public let hostTime: UInt64

    /// Monotonically increasing sequence number within the session (starting at 0).
    public let sequenceNumber: UInt64

    public init(
        samples: [Float],
        frameCount: Int,
        channels: UInt32,
        sampleRate: Double,
        layout: Layout = .interleaved,
        hostTime: UInt64,
        sequenceNumber: UInt64
    ) {
        self.samples = samples
        self.frameCount = frameCount
        self.channels = channels
        self.sampleRate = sampleRate
        self.layout = layout
        self.hostTime = hostTime
        self.sequenceNumber = sequenceNumber
    }

    /// Duration of this chunk in seconds.
    public var durationSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(frameCount) / sampleRate
    }

    /// Maximum absolute sample amplitude across all samples in this chunk.
    public var peakAmplitude: Float {
        var peak: Float = 0
        for sample in samples {
            let absVal = abs(sample)
            if absVal > peak {
                peak = absVal
            }
        }
        return peak
    }

    /// Root-mean-square (RMS) energy across all samples in this chunk.
    public var rmsEnergy: Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Double = 0
        for sample in samples {
            let v = Double(sample)
            sumSq += v * v
        }
        return Float(sqrt(sumSq / Double(samples.count)))
    }

    /// Returns `true` if every sample in this chunk is identically `0.0`.
    public var isExactZero: Bool {
        for sample in samples where sample != 0 {
            return false
        }
        return true
    }

    /// Converts interleaved Float32 samples into planar layout (or returns `samples` as-is if already planar).
    public static func interleavedToPlanar(_ interleaved: [Float], channels: Int, frameCount: Int) -> [Float] {
        guard channels > 1, frameCount > 0 else { return interleaved }
        var planar = [Float](repeating: 0, count: frameCount * channels)
        for frame in 0..<frameCount {
            let base = frame * channels
            for ch in 0..<channels {
                planar[ch * frameCount + frame] = interleaved[base + ch]
            }
        }
        return planar
    }

    /// Converts planar Float32 samples (`[L0..Ln-1, R0..Rn-1, ...]`) into interleaved layout (`[L0, R0, L1, R1, ...]`).
    public static func planarToInterleaved(_ planar: [Float], channels: Int, frameCount: Int) -> [Float] {
        guard channels > 1, frameCount > 0 else { return planar }
        var interleaved = [Float](repeating: 0, count: frameCount * channels)
        for frame in 0..<frameCount {
            let base = frame * channels
            for ch in 0..<channels {
                interleaved[base + ch] = planar[ch * frameCount + frame]
            }
        }
        return interleaved
    }
}

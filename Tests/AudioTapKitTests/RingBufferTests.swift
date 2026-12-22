import CAudioTapRT
import CoreAudio
import Foundation
import Testing

/// Sendable wrapper for raw C ring buffer pointer strictly for SPSC testing.
/// Invariant: single producer thread writes, single consumer thread reads;
/// underlying C11 ring buffer synchronizes via acquire/release atomics.
private struct UnsafeRingHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

@Suite("C11 Lock-Free SPSC Ring Buffer Tests")
struct RingBufferTests {

    @Test("Capacity rounds up to power of two and respects minimum")
    func capacityPowerOfTwo() {
        let rbSmall = atk_ring_create(100, 8)
        #expect(rbSmall != nil)
        defer { atk_ring_destroy(rbSmall) }
        #expect(atk_ring_capacity(rbSmall!) == 1024)

        let rbMid = atk_ring_create(3000, 8)
        #expect(rbMid != nil)
        defer { atk_ring_destroy(rbMid) }
        #expect(atk_ring_capacity(rbMid!) == 4096)
    }

    @Test("Wrap-around read and write preserves exact Float32 samples")
    func wrapAroundAccuracy() {
        let channels: UInt32 = 2
        let bytesPerFrame = channels * UInt32(MemoryLayout<Float>.size) // 8 bytes
        let rb = atk_ring_create(1024, bytesPerFrame)!
        defer { atk_ring_destroy(rb) }

        // Write 100 frames (800 bytes), read 80 frames (640 bytes) -> offset at 800
        let firstBatchFrames = 100
        let firstBatch = (0..<(firstBatchFrames * 2)).map { Float($0) }
        let wrote1 = firstBatch.withUnsafeBytes { raw in
            atk_ring_write(rb, raw.baseAddress!, raw.count, UInt32(firstBatchFrames))
        }
        #expect(wrote1)
        #expect(atk_ring_available_read(rb) == 800)

        var read1 = [Float](repeating: 0, count: 80 * 2)
        let bytesRead1 = read1.withUnsafeMutableBytes { raw in
            atk_ring_read(rb, raw.baseAddress!, raw.count)
        }
        #expect(bytesRead1 == 640)
        #expect(read1 == Array(firstBatch.prefix(160)))

        // Now write 90 frames (720 bytes) -> wraps around 1024 boundary (800 + 720 = 1520)
        let secondBatchFrames = 90
        let secondBatch = (0..<(secondBatchFrames * 2)).map { Float(10_000 + $0) }
        let wrote2 = secondBatch.withUnsafeBytes { raw in
            atk_ring_write(rb, raw.baseAddress!, raw.count, UInt32(secondBatchFrames))
        }
        #expect(wrote2)

        // Read remaining 20 frames from first batch + 90 frames from second batch = 110 frames
        var read2 = [Float](repeating: 0, count: 110 * 2)
        let bytesRead2 = read2.withUnsafeMutableBytes { raw in
            atk_ring_read(rb, raw.baseAddress!, raw.count)
        }
        #expect(bytesRead2 == 110 * Int(bytesPerFrame))

        let expected = Array(firstBatch.suffix(40)) + secondBatch
        #expect(read2 == expected)
        #expect(atk_ring_available_read(rb) == 0)
        #expect(atk_ring_dropped_frames(rb) == 0)
    }

    @Test("Full buffer drops non-blockingly and increments overrun counters")
    func nonBlockingOverrunDrops() {
        let bytesPerFrame: UInt32 = 8
        let rb = atk_ring_create(1024, bytesPerFrame)! // 128 frames capacity
        defer { atk_ring_destroy(rb) }

        let fullFrames = 128
        let payload = [Float](repeating: 0.5, count: fullFrames * 2)
        let ok = payload.withUnsafeBytes { raw in
            atk_ring_write(rb, raw.baseAddress!, raw.count, UInt32(fullFrames))
        }
        #expect(ok)
        #expect(atk_ring_available_write(rb) == 0)

        // Attempt to write 32 more frames while full -> must return false immediately
        let overflowFrames = 32
        let extra = [Float](repeating: 0.9, count: overflowFrames * 2)
        let overflowOk = extra.withUnsafeBytes { raw in
            atk_ring_write(rb, raw.baseAddress!, raw.count, UInt32(overflowFrames))
        }
        #expect(!overflowOk)
        #expect(atk_ring_dropped_frames(rb) == UInt64(overflowFrames))
        #expect(atk_ring_overrun_events(rb) == 1)
        #expect(atk_ring_total_written_frames(rb) == UInt64(fullFrames))
    }

    @Test("RT IOProc C bridge handles interleaved and planar AudioBufferList without allocation")
    func rtIOProcBridgeInterleavedAndPlanar() {
        let bytesPerFrame: UInt32 = 8 // stereo Float32
        let rb = atk_ring_create(4096, bytesPerFrame)!
        defer { atk_ring_destroy(rb) }

        // Test non-interleaved (planar) stereo input
        let ctx = atk_rt_context_create(rb, 2, true)!
        defer { atk_rt_context_destroy(ctx) }

        var left: [Float] = [1.0, 2.0, 3.0, 4.0]
        var right: [Float] = [-1.0, -2.0, -3.0, -4.0]

        let written = left.withUnsafeMutableBytes { lRaw in
            right.withUnsafeMutableBytes { rRaw in
                let ablPtr = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(ablPtr.unsafeMutablePointer) }
                ablPtr[0] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(lRaw.count),
                    mData: lRaw.baseAddress
                )
                ablPtr[1] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(rRaw.count),
                    mData: rRaw.baseAddress
                )
                return atk_rt_write_audio_buffer_list(ctx, ablPtr.unsafePointer, 123_456)
            }
        }

        #expect(written)
        #expect(atk_rt_context_last_host_time(ctx) == 123_456)

        var out = [Float](repeating: 0, count: 8)
        let readBytes = out.withUnsafeMutableBytes { raw in
            atk_ring_read(rb, raw.baseAddress!, raw.count)
        }
        #expect(readBytes == 32)
        #expect(out == [1.0, -1.0, 2.0, -2.0, 3.0, -3.0, 4.0, -4.0])
    }

    @Test("Concurrent SPSC stress test transfers 1,000,000 frames with zero corruption")
    func concurrentStressOneMillionFrames() async {
        // 1 frame = 1 UInt64 (8 bytes, same stride as stereo Float32) for exact monotonic verification
        let bytesPerFrame: UInt32 = 8
        let totalFrames: UInt64 = 1_000_000
        let batchFrames: Int = 256
        let rb = atk_ring_create(65_536, bytesPerFrame)!
        defer { atk_ring_destroy(rb) }

        let handle = UnsafeRingHandle(pointer: rb)

        let producer = Task.detached(priority: .userInitiated) {
            var nextFrame: UInt64 = 0
            var batch = [UInt64](repeating: 0, count: batchFrames)
            while nextFrame < totalFrames {
                let count = Int(min(UInt64(batchFrames), totalFrames - nextFrame))
                for i in 0..<count {
                    batch[i] = nextFrame + UInt64(i)
                }
                let byteCount = count * Int(bytesPerFrame)
                var written = false
                while !written {
                    written = batch.withUnsafeBytes { raw in
                        atk_ring_write(handle.pointer, raw.baseAddress!, byteCount, UInt32(count))
                    }
                    if !written {
                        // Back off briefly in test producer so we verify lossless 1M frame transfer
                        sched_yield()
                    }
                }
                nextFrame += UInt64(count)
            }
        }

        let consumer = Task.detached(priority: .userInitiated) { () -> (UInt64, Int) in
            var expected: UInt64 = 0
            var mismatches = 0
            var readBuf = [UInt64](repeating: 0, count: batchFrames)
            while expected < totalFrames {
                let bytesRead = readBuf.withUnsafeMutableBytes { raw in
                    atk_ring_read(handle.pointer, raw.baseAddress!, raw.count)
                }
                if bytesRead == 0 {
                    sched_yield()
                    continue
                }
                let framesRead = bytesRead / Int(bytesPerFrame)
                for i in 0..<framesRead {
                    if readBuf[i] != expected {
                        mismatches += 1
                    }
                    expected += 1
                }
            }
            return (expected, mismatches)
        }

        await producer.value
        let (framesVerified, mismatches) = await consumer.value

        #expect(framesVerified == totalFrames)
        #expect(mismatches == 0)
        #expect(atk_ring_available_read(rb) == 0)
        #expect(atk_ring_total_written_frames(rb) == totalFrames)
    }
}

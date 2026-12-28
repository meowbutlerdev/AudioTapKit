import CAudioTapRT
import Foundation
import os

/// Sendable ownership box for the C11 SPSC ring buffer and RT IOProc context.
///
/// Invariant:
/// - Producer writes occur exclusively inside the CoreAudio RT IOProc thread via C11 acquire/release atomics.
/// - Consumer reads occur exclusively inside a single `DrainLoop` background task.
/// - `destroy()` is called strictly AFTER `OwnedHALHandles.teardown` (or `invalidateWithoutDestroy`)
///   and AFTER the `DrainLoop` task has exited, guaranteeing zero use-after-free.
final class RTBufferBox: @unchecked Sendable {
    /// Establishes a TSan-visible happens-before edge across GCD <-> Swift Concurrency handoffs
    /// (`libswift_Concurrency.dylib` is not TSan-instrumented on macOS). Never touched on the RT thread.
    private static let handoffLock = OSAllocatedUnfairLock()

    let ring: OpaquePointer
    let rtContext: OpaquePointer
    let channels: UInt32
    let bytesPerFrame: UInt32

    private var isDestroyed = false

    init(
        capacityBytes: Int,
        channels: UInt32,
        isNonInterleaved: Bool
    ) throws(AudioTapError) {
        guard channels >= 1 else {
            throw .ringBufferAllocationFailed()
        }
        let (bytesPerFrame, overflow) = channels.multipliedReportingOverflow(by: UInt32(MemoryLayout<Float>.size))
        guard !overflow else {
            throw .ringBufferAllocationFailed()
        }
        guard let ring = atk_ring_create(capacityBytes, bytesPerFrame) else {
            throw .ringBufferAllocationFailed()
        }
        guard let ctx = atk_rt_context_create(ring, channels, isNonInterleaved) else {
            atk_ring_destroy(ring)
            throw .ringBufferAllocationFailed()
        }
        self.ring = ring
        self.rtContext = ctx
        self.channels = channels
        self.bytesPerFrame = bytesPerFrame
        Self.synchronizeHandoff()
    }

    static func synchronizeHandoff() {
        handoffLock.withLock {}
    }

    func setActive(_ active: Bool) {
        atk_rt_context_set_active(rtContext, active)
    }

    func droppedFrames() -> UInt64 {
        atk_ring_dropped_frames(ring)
    }

    func lastHostTime() -> UInt64 {
        atk_rt_context_last_host_time(rtContext)
    }

    func readInterleaved(into buffer: inout [Float]) -> Int {
        let maxBytes = buffer.count * MemoryLayout<Float>.size
        let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return atk_ring_read(ring, base, maxBytes)
        }
        return bytesRead / MemoryLayout<Float>.size
    }

    func destroy() {
        Self.synchronizeHandoff()
        guard !isDestroyed else { return }
        isDestroyed = true
        atk_rt_context_destroy(rtContext)
        atk_ring_destroy(ring)
    }

    deinit {
        destroy()
    }
}

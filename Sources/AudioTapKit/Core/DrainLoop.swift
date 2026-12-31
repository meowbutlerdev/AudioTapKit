import Foundation
import os

/// Asynchronous consumer loop that drains the C11 lock-free SPSC ring buffer into
/// `AsyncStream<AudioChunk>`, checks overrun counters, and feeds `SilenceWatchdog`.
final class DrainLoop: Sendable {
    private let task: Task<UInt64, Never>
    private let sampleRateLock: OSAllocatedUnfairLock<Double>

    init(
        bufferBox: RTBufferBox,
        sampleRate: Double,
        channels: UInt32,
        layout: AudioChunk.Layout,
        drainInterval: Duration,
        silenceWarningAfter: Duration,
        startingSequence: UInt64 = 0,
        chunkContinuation: AsyncStream<AudioChunk>.Continuation,
        eventContinuation: AsyncStream<TapEvent>.Continuation
    ) {
        let rateLock = OSAllocatedUnfairLock(initialState: sampleRate)
        self.sampleRateLock = rateLock
        self.task = Task.detached(priority: .userInitiated) { () -> UInt64 in
            RTBufferBox.synchronizeHandoff()
            let maxReadFrames = 4096
            var scratch = [Float](repeating: 0, count: maxReadFrames * Int(channels))
            var sequence = startingSequence
            var lastObservedDrops: UInt64 = bufferBox.droppedFrames()
            var watchdog = SilenceWatchdog(threshold: silenceWarningAfter)
            let clock = ContinuousClock()
            var lastPollInstant = clock.now

            while !Task.isCancelled {
                // 1. Check RT overrun counter
                let currentDrops = bufferBox.droppedFrames()
                if currentDrops > lastObservedDrops {
                    let delta = currentDrops - lastObservedDrops
                    lastObservedDrops = currentDrops
                    eventContinuation.yield(
                        .ringBufferOverrun(droppedFrames: delta, totalDroppedFrames: currentDrops)
                    )
                }

                // 2. Drain available frames
                let samplesRead = bufferBox.readInterleaved(into: &scratch)
                if samplesRead > 0 {
                    lastPollInstant = clock.now
                    let frameCount = samplesRead / Int(channels)
                    let interleavedSlice = Array(scratch.prefix(samplesRead))
                    let outputSamples: [Float]
                    switch layout {
                    case .interleaved:
                        outputSamples = interleavedSlice
                    case .planar:
                        outputSamples = AudioChunk.interleavedToPlanar(
                            interleavedSlice,
                            channels: Int(channels),
                            frameCount: frameCount
                        )
                    }

                    let currentSampleRate = rateLock.withLock { $0 }
                    let chunk = AudioChunk(
                        samples: outputSamples,
                        frameCount: frameCount,
                        channels: channels,
                        sampleRate: currentSampleRate,
                        layout: layout,
                        hostTime: bufferBox.lastHostTime(),
                        sequenceNumber: sequence
                    )
                    sequence += 1

                    if let event = watchdog.observe(chunk) {
                        eventContinuation.yield(event)
                    }

                    chunkContinuation.yield(chunk)
                    // Immediately check if more buffered data is waiting before sleeping
                    continue
                }

                // 3. No frames arrived: track wall-clock starvation (e.g., newer macOS TCC denial)
                let now = clock.now
                let elapsed = lastPollInstant.duration(to: now)
                lastPollInstant = now
                let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                if let event = watchdog.observeNoFrames(elapsedSeconds: elapsedSeconds) {
                    eventContinuation.yield(event)
                }

                do {
                    try await Task.sleep(for: drainInterval)
                } catch {
                    break
                }
            }

            // Final overrun check on shutdown
            let finalDrops = bufferBox.droppedFrames()
            if finalDrops > lastObservedDrops {
                eventContinuation.yield(
                    .ringBufferOverrun(
                        droppedFrames: finalDrops - lastObservedDrops,
                        totalDroppedFrames: finalDrops
                    )
                )
            }

            RTBufferBox.synchronizeHandoff()
            return sequence
        }
    }

    func updateSampleRate(_ newSampleRate: Double) {
        guard newSampleRate > 0, newSampleRate.isFinite else { return }
        sampleRateLock.withLock { $0 = newSampleRate }
    }

    func cancel() {
        task.cancel()
    }

    @discardableResult
    func stopAndWait() async -> UInt64 {
        task.cancel()
        return await task.value
    }
}

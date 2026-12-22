# AGENTS.md — AudioTapKit Development Guide

## Build & Verification Commands

- Build (0 warnings required): `swift build`
- Full deterministic test suite (no audio permissions needed): `swift test`
- Thread Sanitizer check (0 data races): `swift test --sanitize=thread`
- CLI diagnostics: `swift run audiotap-cli doctor --json`

## Architecture Boundaries

- `Sources/CAudioTapRT/`: Pure C11 real-time layer (`spsc_ring_buffer.c`, `rt_ioproc_bridge.c`).
- `Sources/AudioTapKit/HAL/`: `package`-scoped `HALBackend` protocol + `LiveCoreAudioBackend` (`@available(macOS 14.4, *)`).
- `Sources/AudioTapKit/Core/`: `package`-scoped `HALQueueExecutor`, `~Copyable` `OwnedHALHandles`, `ProcessTreeResolver`, `SilenceWatchdog`, `MicCoexistenceCoordinator`, `DaemonRecoveryManager`, `RTBufferBox`, and `DrainLoop`.
- `Sources/AudioTapKit/Public/`: Small `Sendable` public API (`AudioTapSession`, `TapTarget`, `TapConfiguration`, `AudioChunk`, `TapEvent`, `AudioTapError`).
- `Sources/AudioTapCLI/`: Modular CLI (`AudioTapCLI.swift`, `Commands/DoctorCommand.swift`, `Commands/ListAppsCommand.swift`, `Commands/RecordCommand.swift`, `Support/WAVStreamWriter.swift`).
- `Tests/AudioTapKitTests/Support/MockHALBackend.swift`: Deterministic 5-trap HAL simulator.

## Non-Negotiable Invariants

1. **Real-Time Thread Rule (`CAudioTapRT`)**: Never introduce `malloc`, `free`, locks (`os_unfair_lock`, `pthread_mutex`, `NSLock`), `DispatchQueue.async`, `NSLog`/`print`, Objective-C messaging, Swift runtime calls, `Task {}`, or `actor` entry inside `atk_ring_write`, `atk_rt_write_audio_buffer_list`, or `atk_rt_ioproc`.
2. **HAL Queue Isolation**: Every `HALBackend` call must execute exclusively on `HALQueueExecutor`—never directly on the Swift cooperative thread pool or main thread.
3. **Strict Reverse-Order Teardown**: `OwnedHALHandles.teardown(using:)` must always execute in exact order:
   `1. stopIOProc` → `2. destroyIOProc` → `3. destroyAggregateDevice` → `4. destroyProcessTap`.
   Mid-creation failure must roll back earlier stages in reverse order.
4. **Dead Daemon Handles**: After `kAudioHardwarePropertyServiceRestarted`, always consume handles via `invalidateWithoutDestroy()`—never call `stopIOProc` or `destroy*` on invalidated `AudioObjectID`s.
5. **Testing Guard**: Never disable tests (`@Test(.disabled())`) or weaken `MockHALBackend` order/thread/trap assertions. Keep Swift 6 strict concurrency warnings at 0.
6. **SPM Distribution Guard**: Never add `.unsafeFlags` to `Package.swift` targets, as SwiftPM rejects versioned external dependencies containing unsafe build flags.

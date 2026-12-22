# Contributing to AudioTapKit

Thank you for your interest in contributing to `AudioTapKit`! This project defends against subtle macOS CoreAudio HAL runtime traps, so all contributions must preserve its real-time safety and concurrency invariants.

## Development Requirements

- macOS 14.4 or later (macOS 15+ recommended for CI parity)
- Swift 6.0+ / Xcode 16+

## Before Opening a Pull Request

Run all three verification commands locally and ensure **zero warnings** and **zero data races**:

```bash
swift build
swift test
swift test --sanitize=thread
```

## Architecture & Non-Negotiable Invariants

1. **Real-Time Safety (`Sources/CAudioTapRT/`)**: Never introduce heap allocations (`malloc`/`free`), locks (`os_unfair_lock`, `pthread_mutex`, `NSLock`), logging, Objective-C messaging, or Swift runtime calls inside `atk_ring_write`, `atk_rt_write_audio_buffer_list`, or `atk_rt_ioproc`.
2. **HAL Queue Isolation**: Every `HALBackend` call must run exclusively on `HALQueueExecutor`—never directly on the Swift cooperative thread pool or `MainActor`.
3. **Strict Reverse-Order Teardown**: `OwnedHALHandles.teardown(using:)` must always execute in exact order:
   `stopIOProc` → `destroyIOProc` → `destroyAggregateDevice` → `destroyProcessTap`.
4. **Dead Daemon Handles**: After `kAudioHardwarePropertyServiceRestarted`, always discard dead handles via `invalidateWithoutDestroy()` without calling `stopIOProc` or `destroy*`.
5. **SPM Distribution Compatibility**: Never add `.unsafeFlags` to `Package.swift` targets, as SwiftPM rejects versioned external dependencies that contain unsafe flags.
6. **Public API Surface**: Keep internal HAL and core types `package`-scoped; expose only deliberate, `Sendable` public APIs under `Sources/AudioTapKit/Public/`.

## Reporting Bugs

When filing an issue, please include:
- Output of `swift run audiotap-cli doctor --json` (redacting any private device/app names if needed)
- macOS version and Swift toolchain version (`swift --version`)
- Minimal reproduction steps and any `AudioTapError` code/OSStatus observed

## Pull Request Process

1. Fork the repository and create a descriptive branch from `main`.
2. Add or update deterministic unit tests in `Tests/AudioTapKitTests/` (using `MockHALBackend` where applicable) so your change is verified in CI without requiring live audio permissions.
3. Update `README.md`, `README.ko.md`, and `CHANGELOG.md` if your change affects public APIs or behavior.
4. Open a pull request describing the motivation, design trade-offs, and verification results.

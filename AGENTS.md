# AGENTS.md

## Project Overview
- **Purpose:** Zero-dependency macOS 14.4+ Swift 6 library and CLI (`audiotap-cli`) for capturing system or per-app audio via CoreAudio Process Tap (`CATapDescription`) without virtual audio drivers or HAL runtime traps.
- **Tech Stack:** Swift 6.0 (strict concurrency), C11 (`CAudioTapRT`), Swift Package Manager (`swift-tools-version: 6.0`), macOS 14.4+ runtime (CI runs on `macos-15`).
- **Entry Points:**
  - `Sources/AudioTapKit/Public/AudioTapSession.swift` — Public capture session API and lifecycle orchestration.
  - `Sources/CAudioTapRT/rt_ioproc_bridge.c` — C11 real-time IOProc bridge and lock-free SPSC ring buffer entry.
  - `Sources/AudioTapCLI/AudioTapCLI.swift` — `audiotap-cli` command dispatcher (`doctor`, `list-apps`, `record`).

## Commands
Run these commands to verify changes before finishing any task:
- **Install:** `swift package resolve` (zero external dependencies)
- **Build (strict warnings):** `swift build -Xswiftc -warnings-as-errors` (standard build: `swift build`)
- **Test:** `swift test` (single test/suite: `swift test --filter <TestName>`)
- **Thread Sanitizer:** `swift test --sanitize=thread`
- **CLI Diagnostics:** `swift run audiotap-cli doctor --json`
- **Lint & Format:** None configured; compiler warnings are enforced as errors in CI (`swift build -Xswiftc -warnings-as-errors`).

## Architecture & Conventions
- **Layering & Access Control:** `Sources/CAudioTapRT/` (pure C11 RT layer) ← `Sources/AudioTapKit/HAL/` (`package`-scoped `HALBackend` + `LiveCoreAudioBackend`) ← `Sources/AudioTapKit/Core/` (`package`-scoped `HALQueueExecutor`, `~Copyable` `OwnedHALHandles`, recovery/watchdog/drain loops) ← `Sources/AudioTapKit/Public/` (minimal `Sendable` public API).
- **Real-Time Thread Safety:** Inside `atk_ring_write`, `atk_rt_write_audio_buffer_list`, and `atk_rt_ioproc`, strictly avoid heap allocations (`malloc`/`free`), locks (`os_unfair_lock`, `pthread_mutex`, `NSLock`), `DispatchQueue.async`, logging, Objective-C messaging, Swift runtime calls, `Task {}`, or actor entry.
- **HAL Queue Isolation:** Every `HALBackend` call must run exclusively on `HALQueueExecutor`—never on the Swift cooperative thread pool or `MainActor`.
- **Teardown & Dead Daemon Invariants:** `OwnedHALHandles.teardown(using:)` must execute strictly in order: `1. stopIOProc` → `2. destroyIOProc` → `3. destroyAggregateDevice` → `4. destroyProcessTap` (rolling back partial creation in reverse order). After `kAudioHardwarePropertyServiceRestarted`, discard dead `AudioObjectID`s via `invalidateWithoutDestroy()` without calling `stopIOProc` or `destroy*`.
- **Commits & Docs:** Follow Conventional Commits (`feat:`, `fix:`, `perf:`, `deprecated:`, `removed:`, `security:`, `docs:`, etc.). Branch off `main`. Update `README.md` and `README.ko.md` when public APIs, CLI flags, or behavior change; do not manually edit version numbers or `CHANGELOG.md` (managed automatically by Release Please).

## Boundaries
- **Always:**
  - Run `swift build -Xswiftc -warnings-as-errors`, `swift test`, and `swift test --sanitize=thread` before concluding.
  - Keep changes scoped to the requested task; avoid unrelated refactoring.
  - Add or update deterministic tests in `Tests/AudioTapKitTests/` using `MockHALBackend` so CI passes without audio permissions.
  - Read existing sibling modules before creating new patterns.
  - Keep `skills/audiotapkit/SKILL.md` in sync whenever public APIs, CLI flags, entitlements, or breaking behaviors change.
- **Ask First:**
  - Adding any external SwiftPM dependency (library is intentionally zero-dependency).
  - Modifying public `Sendable` API signatures under `Sources/AudioTapKit/Public/` or `.github/workflows/ci.yml`.
  - Deleting files or changing entitlements/sandbox assumptions or license/security policies.
- **Never:**
  - Add `.unsafeFlags` to `Package.swift` targets (breaks SwiftPM versioned external dependencies).
  - Disable tests (`@Test(.disabled())`) or weaken `MockHALBackend` order/thread/trap assertions.
  - Commit secrets, `.build/` artifacts, or debug logs.

## Further Context
Additional references:
- Public user integration cheatsheet (for external consumers, not repo development): `skills/audiotapkit/SKILL.md`
- See `CONTRIBUTING.md` for contributor rules and `SECURITY.md` for security handling.

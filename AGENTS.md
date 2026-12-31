# AGENTS.md

## Project Overview
- **Purpose:** Zero-dependency macOS 14.4+ Swift 6 library and CLI (`audiotap-cli`) for capturing system or per-app audio via CoreAudio Process Tap (`CATapDescription`) without virtual audio drivers or HAL runtime traps.
- **Tech Stack:** Swift 6.0 (strict concurrency), C11 (`CAudioTapRT`), Swift Package Manager (`swift-tools-version: 6.0`), macOS 14.4+ runtime (CI runs on `macos-26`).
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
- **Actor Reentrancy & Async Ordering:** Across every `await` boundary in `SessionActor` (especially `await executor.run`), guard shared state against actor reentrancy, chain replacement (`drainLoop === expectedLoop`), and out-of-order continuation resume (use monotonic sequence numbers or serialized loops rather than assuming FIFO resume).
- **Teardown & Dead Daemon Invariants:** `OwnedHALHandles.teardown(using:)` must execute strictly in order: `1. stopIOProc` → `2. destroyIOProc` → `3. destroyAggregateDevice` → `4. destroyProcessTap` (rolling back partial creation in reverse order). After `kAudioHardwarePropertyServiceRestarted`, discard dead `AudioObjectID`s via `invalidateWithoutDestroy()` without calling `stopIOProc` or `destroy*`.
- **Branching & Releases:** `main` is the single long-lived branch (both latest development and release branch) and is protected. Always cut a short-lived branch from `main` (e.g., `feat/...`, `fix/...`) and merge via Pull Request after the required `verify` CI check passes.
- **Commits & Versioning:** Follow Conventional Commits (`feat:`, `fix:`, `perf:`, `deprecated:`, `removed:`, `security:`, `docs:`, etc.). Versions (`Sources/AudioTapCLI/AudioTapCLI.swift`, `.release-please-manifest.json`) and `CHANGELOG.md` are automated by Release Please (`.github/workflows/release-please.yml`) on `main` (`include-v-in-tag: false` for SwiftPM).
- **Docs Links:** For links to files, sections, or images within this repository in public markdown docs, use absolute GitHub URLs instead of relative paths so they do not break outside GitHub. External third-party URLs (e.g., Swift Package Index, official docs) should keep their own direct URLs.

## Boundaries
- **Always:**
  - Create a dedicated branch from up-to-date `main` before making edits; keep `main` always releasable.
  - Run `swift build -Xswiftc -warnings-as-errors`, `swift test`, and `swift test --sanitize=thread` before concluding.
  - Self-review the final diff for concurrency reentrancy, state-transition gaps, and stale-state overwrites before proposing commits.
  - Keep changes scoped to the requested task; avoid unrelated refactoring.
  - Add or update deterministic tests in `Tests/AudioTapKitTests/` using `MockHALBackend` so CI passes without audio permissions—use explicit checkpoints/semaphores or bounded polling instead of fixed `Thread.sleep` / `Task.sleep` delays.
  - Read existing sibling modules before creating new patterns.
  - Keep `README.md`, all localized README variants (`README.*.md`, if present), and `skills/audiotapkit/SKILL.md` in sync whenever public APIs, CLI flags, entitlements, or breaking behaviors change.
- **Ask First:**
  - Adding any external SwiftPM dependency (library is intentionally zero-dependency).
  - Modifying public `Sendable` API signatures under `Sources/AudioTapKit/Public/` or `.github/workflows/ci.yml`.
  - Deleting files or changing entitlements/sandbox assumptions or license/security policies.
- **Never:**
  - Push or commit directly to `main` (branch protection is enabled; all changes must go through a PR).
  - Manually edit version numbers, `// x-release-please-version` markers, or `CHANGELOG.md` (managed automatically by Release Please).
  - Add `.unsafeFlags` to `Package.swift` targets (breaks SwiftPM versioned external dependencies).
  - Disable tests (`@Test(.disabled())`) or weaken `MockHALBackend` order/thread/trap assertions.
  - Commit secrets, `.build/` artifacts, or debug logs.

## Skills & Further Context
Load internal development skills under `.agents/skills/` only when performing their specific workflow:
- `modify-rt-c-layer` — Modifying C11 lock-free SPSC ring buffer or `AudioDeviceIOProc` bridge under `Sources/CAudioTapRT/`
- `extend-hal-and-trap-defenses` — Extending CoreAudio HAL orchestration, teardown/rollback, or trap defenses under `Sources/AudioTapKit/HAL/` and `Core/`
- `update-public-api-and-cli` — Updating public `Sendable` APIs under `Sources/AudioTapKit/Public/` or `audiotap-cli` under `Sources/AudioTapCLI/`

Additional references:
- Public user integration cheatsheet (for external consumers, not repo development): `skills/audiotapkit/SKILL.md`
- See [CONTRIBUTING.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/CONTRIBUTING.md) and [SECURITY.md](https://github.com/meowbutlerdev/AudioTapKit/blob/main/SECURITY.md).

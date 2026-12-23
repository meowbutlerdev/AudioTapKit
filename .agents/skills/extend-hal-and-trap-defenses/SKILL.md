---
name: extend-hal-and-trap-defenses
description: >
  Extends or fixes CoreAudio HAL orchestration and runtime trap defenses under `Sources/AudioTapKit/HAL/` and `Sources/AudioTapKit/Core/`.
  Use when modifying `HALBackend`, `LiveCoreAudioBackend`, `OwnedHALHandles`, `HALQueueExecutor`, `SilenceWatchdog`, `MicCoexistenceCoordinator`, `DaemonRecoveryManager`, `ProcessTreeResolver`, or `DrainLoop`.
  Do not use for C11 ring-buffer internals (`Sources/CAudioTapRT/`) or external user integration guides.
---

# Extend HAL Layer & CoreAudio Trap Defenses

## Goal
Implement or refine CoreAudio HAL operations and trap defenses with deterministic `MockHALBackend` coverage, strict HAL queue isolation, and zero resource leaks or deadlocks.

## Prerequisites
- Read `Sources/AudioTapKit/HAL/HALBackend.swift`, `Sources/AudioTapKit/Core/OwnedHALHandles.swift`, and `Tests/AudioTapKitTests/Support/MockHALBackend.swift`.
- Read `Tests/AudioTapKitTests/TeardownAndDeadlockTests.swift` and `Tests/AudioTapKitTests/TrapDefenseTests.swift` to see how invariants are asserted.

## Workflow
1. **Update protocol & live backend:** Add or adjust `package`-scoped methods in `Sources/AudioTapKit/HAL/HALBackend.swift` and implement them in `Sources/AudioTapKit/HAL/LiveCoreAudioBackend.swift`.
2. **Enforce core invariants:** Route every `HALBackend` call through `HALQueueExecutor`; preserve reverse-order teardown (`stopIOProc` → `destroyIOProc` → `destroyAggregateDevice` → `destroyProcessTap`) and creation rollback in `OwnedHALHandles`; use `invalidateWithoutDestroy()` after `coreaudiod` restarts.
3. **Mirror behavior in `MockHALBackend`:** Update `Tests/AudioTapKitTests/Support/MockHALBackend.swift` so new operations record queue/thread assertions and failure/trap injection hooks.
4. **Add deterministic tests:** Cover the new path and failure modes in `Tests/AudioTapKitTests/TrapDefenseTests.swift`, `TeardownAndDeadlockTests.swift`, or `ProcessTreeResolverTests.swift` without requiring live macOS audio permissions.

## Constraints
- Never invoke `HALBackend` directly on the Swift cooperative thread pool or `MainActor`.
- Never call `stopIOProc` or `destroy*` on dead handles after `kAudioHardwarePropertyServiceRestarted`.
- Never rely on private Apple TCC APIs for permission checks.
- Keep HAL and Core types `package`-scoped; do not weaken existing `MockHALBackend` assertions or disable tests.

## Verification Checklist
- [ ] `swift build -Xswiftc -warnings-as-errors` passes with zero warnings.
- [ ] `swift test` passes all deterministic suites (`TrapDefenseTests`, `TeardownAndDeadlockTests`, `ProcessTreeResolverTests`, `SessionAndValidationTests`).
- [ ] `swift test --sanitize=thread` passes with zero data races.

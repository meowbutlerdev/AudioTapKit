# Defending Against CoreAudio Runtime Traps

How `AudioTapKit` structurally eliminates the five production failure modes of macOS CoreAudio Process Tap.

## Overview

`AudioHardwareCreateProcessTap` enables driverless system and per-app audio capture on macOS 14.4+, but direct HAL usage exposes applications to five subtle runtime traps that often only surface in production. `AudioTapKit` addresses each trap architecturally rather than relying on caller discipline.

## Trap 1: Real-Time Audio Thread Deadlines

CoreAudio invokes `AudioDeviceIOProc` on a hard real-time thread. Calling into Swift or Objective-C (ARC retain/release, existential boxing, `Task {}`, locks, or heap allocation) risks priority inversions and audible glitches.

- **Defense:** `CAudioTapRT` implements the IOProc callback (`atk_rt_ioproc`) and lock-free SPSC ring buffer (`spsc_ring_buffer.c`) in pure C11 with zero allocations, zero locks, and zero Swift/ObjC runtime calls.
- **Overflow behavior:** If the consumer lags behind, frames are dropped non-blockingly on the real-time thread and surfaced via ``TapEvent/ringBufferOverrun(droppedFrames:totalDroppedFrames:)``.

## Trap 2: Silent Permission-Denied Failures

When System Audio Recording permission is denied, macOS may still allow `AudioHardwareCreateProcessTap` to succeed while silently delivering all-zero PCM buffers.

- **Defense:** A silence watchdog monitors consecutive exact-zero frames right after ``AudioTapSession/start()`` without touching private TCC APIs.
- **Signal:** If exact-zero audio persists beyond ``TapConfiguration/silenceWarningAfter``, `AudioTapKit` emits ``TapEvent/suspectedPermissionDeniedOrSilent(consecutiveZeroDuration:remediation:)``. Once non-zero signal arrives, it emits ``TapEvent/audioSignalDetected``.

## Trap 3: Physical Microphone Coexistence Stalls

Starting a physical microphone capture (`AVAudioEngine` / `AUHAL`) while a Process Tap IOProc is active can stall or corrupt audio routing on macOS.

- **Defense:** ``AudioTapSession/coordinateMicrophoneStart(_:)`` serializes microphone startup with HAL transitions: it pauses the tap IOProc, executes the caller's microphone startup closure, and resumes the tap (even if the closure throws), emitting ``TapEvent/microphoneCoexistenceTransition(phase:)`` along the way.

## Trap 4: Clock Drift, Browser Helpers, Output Switches, and `coreaudiod` Restarts

Long-running captures face four environmental shifts:

1. **Clock drift:** `AudioTapKit` binds a private Aggregate Device to the system default output device as master clock and enables tap drift compensation.
2. **Multi-process apps (Chromium/Electron):** Browser audio frequently originates from helper/renderer child processes. `AudioTapKit` resolves the full process tree for ``TapTarget/application(bundleID:)`` and ``TapTarget/excluding(bundleIDs:)`` and refreshes the tap when `kAudioHardwarePropertyProcessObjectList` changes, emitting ``TapEvent/targetProcessesUpdated(pids:objectIDs:)``.
3. **`coreaudiod` restarts:** When `kAudioHardwarePropertyServiceRestarted` fires, `AudioTapKit` invalidates dead `AudioObjectID` handles without calling `destroy*`, emits ``TapEvent/daemonRestartDetected``, and rebuilds with exponential backoff when ``TapConfiguration/autoRecoverOnDaemonRestart`` is enabled.
4. **Default output switches:** When ``TapConfiguration/autoFollowDefaultOutputDevice`` is enabled, output changes (e.g., AirPods connect/disconnect) trigger serialized teardown and rebuild on the new output device.

## Trap 5: HAL Queue Deadlocks and Partial Teardown Leaks

Calling `AudioDeviceStop` or HAL teardown APIs from the wrong queue or in the wrong order can deadlock `coreaudiod` or leak private Aggregate Devices until reboot.

- **Defense:** Every HAL call is serialized on a dedicated `HALQueueExecutor` off the Swift cooperative thread pool and `MainActor`.
- **Strict reverse-order teardown:** Owned HAL handles are modeled with Swift 6 noncopyable (`~Copyable`) ownership and torn down strictly in reverse creation order: `stopIOProc` → `destroyIOProc` → `destroyAggregateDevice` → `destroyProcessTap`, with automatic rollback on partial creation failures.

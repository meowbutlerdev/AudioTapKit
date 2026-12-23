---
name: modify-rt-c-layer
description: >
  Safely modifies the pure C11 real-time audio layer (`Sources/CAudioTapRT/`), including the lock-free SPSC ring buffer and `AudioDeviceIOProc` bridge.
  Use when editing `spsc_ring_buffer.c`, `rt_ioproc_bridge.c`, or headers under `Sources/CAudioTapRT/include/`.
  Do not use for Swift HAL orchestration (`Sources/AudioTapKit/HAL/` or `Core/`) or external consumer integration questions.
---

# Modify Real-Time C11 Audio Layer (`CAudioTapRT`)

## Goal
Update the C11 lock-free SPSC ring buffer or `AudioDeviceIOProc` bridge while preserving hard real-time safety, C11 `<stdatomic.h>` memory ordering, and zero Thread Sanitizer races.

## Prerequisites
- Read `Sources/CAudioTapRT/spsc_ring_buffer.c` and `Sources/CAudioTapRT/rt_ioproc_bridge.c` (plus headers in `Sources/CAudioTapRT/include/`).
- Read `Sources/AudioTapKit/Core/RTBufferBox.swift` and `Tests/AudioTapKitTests/RingBufferTests.swift` to understand Swift bridging and existing stress tests.

## Workflow
1. **Plan RT-safe data path:** Keep any allocation/deallocation strictly in lifecycle functions (`atk_ring_create`/`destroy`, `atk_rt_context_create`/`destroy`), never in `atk_ring_write`, `atk_rt_write_audio_buffer_list`, or `atk_rt_ioproc`.
2. **Edit C11 implementation & headers:** Maintain acquire/release atomic ordering (`memory_order_acquire` / `memory_order_release`) for SPSC indices and active flags, fixed stack buffers (`ATK_INTERLEAVE_SCRATCH_FLOATS`) for planar-to-interleaved conversion, and non-blocking overrun drop accounting.
3. **Update Swift bridge if ABI changed:** Reflect any C header signature changes in `Sources/AudioTapKit/Core/RTBufferBox.swift` and `Sources/AudioTapKit/HAL/LiveCoreAudioBackend.swift`.
4. **Add deterministic stress tests:** Extend `Tests/AudioTapKitTests/RingBufferTests.swift` for wraparound, overrun, planar conversion, and concurrent producer/consumer edge cases.

## Constraints
- Never introduce `malloc`/`calloc`/`free`, locks (`os_unfair_lock`, `pthread_mutex`, `NSLock`), logging, Objective-C messaging, or Swift runtime calls inside `atk_ring_write`, `atk_rt_write_audio_buffer_list`, or `atk_rt_ioproc`.
- Never add `.unsafeFlags` to `CAudioTapRT` in `Package.swift`.
- Keep `cLanguageStandard: .c11` compatibility with zero compiler warnings.

## Verification Checklist
- [ ] `swift build -Xswiftc -warnings-as-errors` passes with zero warnings.
- [ ] `swift test --filter RingBufferTests` passes.
- [ ] `swift test --sanitize=thread` passes with zero data races.

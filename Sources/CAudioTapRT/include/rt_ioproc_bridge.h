#ifndef AUDIOTAPKIT_RT_IOPROC_BRIDGE_H
#define AUDIOTAPKIT_RT_IOPROC_BRIDGE_H

#include "spsc_ring_buffer.h"
#include <CoreAudio/CoreAudio.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque real-time IOProc bridge context passed via `inClientData`.
///
/// Real-time safety contract:
/// - `atk_rt_ioproc` and `atk_rt_write_audio_buffer_list` are strictly lock-free,
///   zero-allocation, and invoke zero Swift/Objective-C runtime functions.
typedef struct atk_rt_context atk_rt_context_t;

/// Allocates a real-time IOProc context referencing an existing SPSC ring buffer.
/// Caller retains ownership of `ring` and MUST keep it alive until after
/// `AudioDeviceDestroyIOProcID` completes and `atk_rt_context_destroy` is called.
atk_rt_context_t * _Nullable atk_rt_context_create(
    atk_ring_buffer_t * _Nonnull ring,
    uint32_t channels,
    bool is_non_interleaved
);

/// Frees the real-time IOProc context. Safe to pass NULL.
/// MUST only be called after the IOProc has been stopped and destroyed.
void atk_rt_context_destroy(atk_rt_context_t * _Nullable ctx);

/// Enables or disables writing inside the IOProc callback without tearing down the context.
void atk_rt_context_set_active(atk_rt_context_t * _Nonnull ctx, bool active);

/// Returns whether the RT context is currently active.
bool atk_rt_context_is_active(const atk_rt_context_t * _Nonnull ctx);

/// Returns the most recent CoreAudio host timestamp observed in the IOProc.
uint64_t atk_rt_context_last_host_time(const atk_rt_context_t * _Nonnull ctx);

/// Returns the cumulative number of IOProc invocations observed.
uint64_t atk_rt_context_callback_count(const atk_rt_context_t * _Nonnull ctx);

/// RT-safe helper that extracts Float32 PCM frames from a CoreAudio `AudioBufferList`
/// (supporting both interleaved single-buffer and non-interleaved planar multi-buffer layouts)
/// and writes interleaved Float32 frames into the SPSC ring buffer.
///
/// Zero heap allocations, zero locks, zero Objective-C/Swift calls.
bool atk_rt_write_audio_buffer_list(
    atk_rt_context_t * _Nonnull ctx,
    const AudioBufferList * _Nonnull input_data,
    uint64_t host_time
);

/// Pure C `AudioDeviceIOProc` function pointer suitable for `AudioDeviceCreateIOProcID`.
/// Using a pure C function pointer completely eliminates Objective-C block capture and
/// Swift ARC retain/release traffic on the CoreAudio real-time thread.
OSStatus atk_rt_ioproc(
    AudioObjectID inDevice,
    const AudioTimeStamp * _Nonnull inNow,
    const AudioBufferList * _Nonnull inInputData,
    const AudioTimeStamp * _Nonnull inInputTime,
    AudioBufferList * _Nonnull outOutputData,
    const AudioTimeStamp * _Nonnull inOutputTime,
    void * _Nullable inClientData
);

#ifdef __cplusplus
}
#endif

#endif /* AUDIOTAPKIT_RT_IOPROC_BRIDGE_H */

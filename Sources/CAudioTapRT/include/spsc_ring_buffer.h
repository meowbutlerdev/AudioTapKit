#ifndef AUDIOTAPKIT_SPSC_RING_BUFFER_H
#define AUDIOTAPKIT_SPSC_RING_BUFFER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque lock-free Single-Producer Single-Consumer (SPSC) byte ring buffer.
///
/// Real-time safety contract:
/// - `atk_ring_create`, `atk_ring_destroy`, and `atk_ring_reset` MUST ONLY be called
///   off the real-time audio thread (when producer and consumer are stopped for reset/destroy).
/// - `atk_ring_write` is strictly wait-free / lock-free, performs zero heap allocations,
///   and is safe to call from a CoreAudio IOProc real-time thread.
/// - `atk_ring_read` is lock-free and safe to call from a single consumer thread.
typedef struct atk_ring_buffer atk_ring_buffer_t;

/// Allocates a new SPSC ring buffer.
///
/// @param min_capacity_bytes Minimum desired capacity in bytes. Rounded up to the
///        next power of two (minimum 1024 bytes).
/// @param bytes_per_frame Frame stride in bytes (e.g., channels * sizeof(float)).
///        Used to ensure reads never split a frame across calls.
/// @return Newly allocated ring buffer, or NULL on allocation failure / invalid arguments.
atk_ring_buffer_t * _Nullable atk_ring_create(size_t min_capacity_bytes, uint32_t bytes_per_frame);

/// Frees all memory owned by the ring buffer. Safe to pass NULL.
void atk_ring_destroy(atk_ring_buffer_t * _Nullable rb);

/// Resets read/write indices and counters to zero.
/// MUST only be called when neither producer nor consumer is running.
void atk_ring_reset(atk_ring_buffer_t * _Nonnull rb);

/// Producer-side (RT-safe) write.
///
/// Copies `byte_count` bytes into the ring buffer without blocking or allocating.
/// If insufficient free space exists, drops the entire write atomically, increments
/// `dropped_frames` by `frame_count` and `overrun_events` by 1, and returns `false`.
bool atk_ring_write(
    atk_ring_buffer_t * _Nonnull rb,
    const void * _Nonnull data,
    size_t byte_count,
    uint32_t frame_count
);

/// Consumer-side read.
///
/// Reads up to `max_bytes` (aligned down to `bytes_per_frame` when non-zero)
/// into `dst`. Returns the exact number of bytes read (0 if empty).
size_t atk_ring_read(
    atk_ring_buffer_t * _Nonnull rb,
    void * _Nonnull dst,
    size_t max_bytes
);

/// Returns the actual power-of-two capacity in bytes.
size_t atk_ring_capacity(const atk_ring_buffer_t * _Nonnull rb);

/// Returns the configured frame stride in bytes.
uint32_t atk_ring_bytes_per_frame(const atk_ring_buffer_t * _Nonnull rb);

/// Returns the number of bytes currently available for reading.
size_t atk_ring_available_read(const atk_ring_buffer_t * _Nonnull rb);

/// Returns the number of bytes currently available for writing.
size_t atk_ring_available_write(const atk_ring_buffer_t * _Nonnull rb);

/// Returns the cumulative number of audio frames dropped due to buffer overrun.
uint64_t atk_ring_dropped_frames(const atk_ring_buffer_t * _Nonnull rb);

/// Returns the cumulative number of overrun events.
uint64_t atk_ring_overrun_events(const atk_ring_buffer_t * _Nonnull rb);

/// Returns the cumulative number of audio frames successfully written.
uint64_t atk_ring_total_written_frames(const atk_ring_buffer_t * _Nonnull rb);

#ifdef __cplusplus
}
#endif

#endif /* AUDIOTAPKIT_SPSC_RING_BUFFER_H */

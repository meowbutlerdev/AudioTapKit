#include "spsc_ring_buffer.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define ATK_CACHE_LINE_SIZE 64
#define ATK_MIN_CAPACITY 1024U

struct atk_ring_buffer {
    uint8_t *buffer;
    size_t capacity;
    size_t mask;
    uint32_t bytes_per_frame;

    /* Separate cache line for producer-owned write index and counters */
    _Alignas(ATK_CACHE_LINE_SIZE) _Atomic uint64_t write_index;
    _Atomic uint64_t dropped_frames;
    _Atomic uint64_t overrun_events;
    _Atomic uint64_t total_written_frames;

    /* Separate cache line for consumer-owned read index */
    _Alignas(ATK_CACHE_LINE_SIZE) _Atomic uint64_t read_index;
};

static size_t atk_next_power_of_two(size_t value) {
    if (value <= ATK_MIN_CAPACITY) {
        return ATK_MIN_CAPACITY;
    }
    /* Guard against overflow when rounding up */
    if (value > ((size_t)1 << (sizeof(size_t) * 8 - 1))) {
        return 0;
    }
    size_t power = ATK_MIN_CAPACITY;
    while (power < value) {
        power <<= 1;
    }
    return power;
}

atk_ring_buffer_t *atk_ring_create(size_t min_capacity_bytes, uint32_t bytes_per_frame) {
    size_t capacity = atk_next_power_of_two(min_capacity_bytes);
    if (capacity == 0) {
        return NULL;
    }

    atk_ring_buffer_t *rb = NULL;
    if (posix_memalign((void **)&rb, ATK_CACHE_LINE_SIZE, sizeof(atk_ring_buffer_t)) != 0 || rb == NULL) {
        return NULL;
    }
    memset(rb, 0, sizeof(atk_ring_buffer_t));

    uint8_t *buf = (uint8_t *)calloc(capacity, sizeof(uint8_t));
    if (buf == NULL) {
        free(rb);
        return NULL;
    }

    rb->buffer = buf;
    rb->capacity = capacity;
    rb->mask = capacity - 1;
    rb->bytes_per_frame = bytes_per_frame;

    atomic_init(&rb->write_index, 0);
    atomic_init(&rb->read_index, 0);
    atomic_init(&rb->dropped_frames, 0);
    atomic_init(&rb->overrun_events, 0);
    atomic_init(&rb->total_written_frames, 0);

    return rb;
}

void atk_ring_destroy(atk_ring_buffer_t *rb) {
    if (rb == NULL) {
        return;
    }
    free(rb->buffer);
    rb->buffer = NULL;
    free(rb);
}

void atk_ring_reset(atk_ring_buffer_t *rb) {
    atomic_store_explicit(&rb->write_index, 0, memory_order_relaxed);
    atomic_store_explicit(&rb->read_index, 0, memory_order_relaxed);
    atomic_store_explicit(&rb->dropped_frames, 0, memory_order_relaxed);
    atomic_store_explicit(&rb->overrun_events, 0, memory_order_relaxed);
    atomic_store_explicit(&rb->total_written_frames, 0, memory_order_relaxed);
}

bool atk_ring_write(
    atk_ring_buffer_t *rb,
    const void *data,
    size_t byte_count,
    uint32_t frame_count
) {
    if (byte_count == 0) {
        return true;
    }

    const uint64_t w = atomic_load_explicit(&rb->write_index, memory_order_relaxed);
    const uint64_t r = atomic_load_explicit(&rb->read_index, memory_order_acquire);
    const size_t used = (size_t)(w - r);
    const size_t available = rb->capacity - used;

    if (byte_count > available) {
        atomic_fetch_add_explicit(&rb->dropped_frames, (uint64_t)frame_count, memory_order_relaxed);
        atomic_fetch_add_explicit(&rb->overrun_events, 1, memory_order_relaxed);
        return false;
    }

    const size_t write_pos = (size_t)(w & (uint64_t)rb->mask);
    const size_t first_chunk = rb->capacity - write_pos;

    if (byte_count <= first_chunk) {
        memcpy(rb->buffer + write_pos, data, byte_count);
    } else {
        memcpy(rb->buffer + write_pos, data, first_chunk);
        memcpy(rb->buffer, (const uint8_t *)data + first_chunk, byte_count - first_chunk);
    }

    atomic_store_explicit(&rb->write_index, w + (uint64_t)byte_count, memory_order_release);
    atomic_fetch_add_explicit(&rb->total_written_frames, (uint64_t)frame_count, memory_order_relaxed);
    return true;
}

size_t atk_ring_read(
    atk_ring_buffer_t *rb,
    void *dst,
    size_t max_bytes
) {
    if (max_bytes == 0) {
        return 0;
    }

    const uint64_t r = atomic_load_explicit(&rb->read_index, memory_order_relaxed);
    const uint64_t w = atomic_load_explicit(&rb->write_index, memory_order_acquire);
    const size_t available = (size_t)(w - r);

    size_t to_read = available < max_bytes ? available : max_bytes;
    if (rb->bytes_per_frame > 0) {
        to_read = (to_read / rb->bytes_per_frame) * rb->bytes_per_frame;
    }

    if (to_read == 0) {
        return 0;
    }

    const size_t read_pos = (size_t)(r & (uint64_t)rb->mask);
    const size_t first_chunk = rb->capacity - read_pos;

    if (to_read <= first_chunk) {
        memcpy(dst, rb->buffer + read_pos, to_read);
    } else {
        memcpy(dst, rb->buffer + read_pos, first_chunk);
        memcpy((uint8_t *)dst + first_chunk, rb->buffer, to_read - first_chunk);
    }

    atomic_store_explicit(&rb->read_index, r + (uint64_t)to_read, memory_order_release);
    return to_read;
}

size_t atk_ring_capacity(const atk_ring_buffer_t *rb) {
    return rb->capacity;
}

uint32_t atk_ring_bytes_per_frame(const atk_ring_buffer_t *rb) {
    return rb->bytes_per_frame;
}

size_t atk_ring_available_read(const atk_ring_buffer_t *rb) {
    const uint64_t r = atomic_load_explicit(&rb->read_index, memory_order_acquire);
    const uint64_t w = atomic_load_explicit(&rb->write_index, memory_order_acquire);
    if (w <= r) {
        return 0;
    }
    const uint64_t diff = w - r;
    return diff > rb->capacity ? rb->capacity : (size_t)diff;
}

size_t atk_ring_available_write(const atk_ring_buffer_t *rb) {
    return rb->capacity - atk_ring_available_read(rb);
}

uint64_t atk_ring_dropped_frames(const atk_ring_buffer_t *rb) {
    return atomic_load_explicit(&rb->dropped_frames, memory_order_relaxed);
}

uint64_t atk_ring_overrun_events(const atk_ring_buffer_t *rb) {
    return atomic_load_explicit(&rb->overrun_events, memory_order_relaxed);
}

uint64_t atk_ring_total_written_frames(const atk_ring_buffer_t *rb) {
    return atomic_load_explicit(&rb->total_written_frames, memory_order_relaxed);
}

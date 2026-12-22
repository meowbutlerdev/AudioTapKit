#include "rt_ioproc_bridge.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/* Fixed stack scratch buffer for planar-to-interleaved conversion (zero malloc). */
#define ATK_INTERLEAVE_SCRATCH_FLOATS 2048U

struct atk_rt_context {
    atk_ring_buffer_t *ring;
    uint32_t channels;
    bool is_non_interleaved;

    _Atomic uint32_t active;
    _Atomic uint64_t last_host_time;
    _Atomic uint64_t callback_count;
};

atk_rt_context_t *atk_rt_context_create(
    atk_ring_buffer_t *ring,
    uint32_t channels,
    bool is_non_interleaved
) {
    if (ring == NULL || channels == 0) {
        return NULL;
    }

    atk_rt_context_t *ctx = (atk_rt_context_t *)calloc(1, sizeof(atk_rt_context_t));
    if (ctx == NULL) {
        return NULL;
    }

    ctx->ring = ring;
    ctx->channels = channels;
    ctx->is_non_interleaved = is_non_interleaved;
    atomic_init(&ctx->active, 1U);
    atomic_init(&ctx->last_host_time, 0ULL);
    atomic_init(&ctx->callback_count, 0ULL);
    return ctx;
}

void atk_rt_context_destroy(atk_rt_context_t *ctx) {
    if (ctx == NULL) {
        return;
    }
    free(ctx);
}

void atk_rt_context_set_active(atk_rt_context_t *ctx, bool active) {
    atomic_store_explicit(&ctx->active, active ? 1U : 0U, memory_order_release);
}

bool atk_rt_context_is_active(const atk_rt_context_t *ctx) {
    return atomic_load_explicit(&ctx->active, memory_order_acquire) != 0U;
}

uint64_t atk_rt_context_last_host_time(const atk_rt_context_t *ctx) {
    return atomic_load_explicit(&ctx->last_host_time, memory_order_acquire);
}

uint64_t atk_rt_context_callback_count(const atk_rt_context_t *ctx) {
    return atomic_load_explicit(&ctx->callback_count, memory_order_relaxed);
}

bool atk_rt_write_audio_buffer_list(
    atk_rt_context_t *ctx,
    const AudioBufferList *input_data,
    uint64_t host_time
) {
    if (input_data == NULL || input_data->mNumberBuffers == 0) {
        return true;
    }

    atomic_store_explicit(&ctx->last_host_time, host_time, memory_order_release);

    const uint32_t channels = ctx->channels;
    const size_t bytes_per_frame = (size_t)channels * sizeof(float);

    if (!ctx->is_non_interleaved || input_data->mNumberBuffers == 1) {
        const AudioBuffer *buf = &input_data->mBuffers[0];
        if (buf->mData == NULL || buf->mDataByteSize == 0) {
            return true;
        }
        const uint32_t frame_count = (uint32_t)(buf->mDataByteSize / bytes_per_frame);
        if (frame_count == 0) {
            return true;
        }
        const size_t aligned_bytes = (size_t)frame_count * bytes_per_frame;
        return atk_ring_write(ctx->ring, buf->mData, aligned_bytes, frame_count);
    }

    /* Non-interleaved (planar) Float32 buffers -> interleave via fixed stack buffer. */
    const uint32_t buffer_count = input_data->mNumberBuffers;
    const uint32_t effective_channels = buffer_count < channels ? buffer_count : channels;
    const AudioBuffer *first_buf = &input_data->mBuffers[0];
    if (first_buf->mData == NULL || first_buf->mDataByteSize == 0) {
        return true;
    }

    const uint32_t total_frames = (uint32_t)(first_buf->mDataByteSize / sizeof(float));
    if (total_frames == 0) {
        return true;
    }

    const uint32_t max_frames_per_chunk = ATK_INTERLEAVE_SCRATCH_FLOATS / channels;
    if (max_frames_per_chunk == 0) {
        return false;
    }

    float scratch[ATK_INTERLEAVE_SCRATCH_FLOATS];
    uint32_t frame_offset = 0;
    bool all_written = true;

    while (frame_offset < total_frames) {
        uint32_t chunk_frames = total_frames - frame_offset;
        if (chunk_frames > max_frames_per_chunk) {
            chunk_frames = max_frames_per_chunk;
        }

        for (uint32_t f = 0; f < chunk_frames; ++f) {
            const uint32_t src_index = frame_offset + f;
            for (uint32_t ch = 0; ch < channels; ++ch) {
                float sample = 0.0f;
                if (ch < effective_channels) {
                    const AudioBuffer *ch_buf = &input_data->mBuffers[ch];
                    if (ch_buf->mData != NULL &&
                        (size_t)(src_index + 1) * sizeof(float) <= ch_buf->mDataByteSize) {
                        sample = ((const float *)ch_buf->mData)[src_index];
                    }
                }
                scratch[f * channels + ch] = sample;
            }
        }

        const size_t chunk_bytes = (size_t)chunk_frames * bytes_per_frame;
        if (!atk_ring_write(ctx->ring, scratch, chunk_bytes, chunk_frames)) {
            all_written = false;
        }

        frame_offset += chunk_frames;
    }

    return all_written;
}

OSStatus atk_rt_ioproc(
    AudioObjectID inDevice,
    const AudioTimeStamp *inNow,
    const AudioBufferList *inInputData,
    const AudioTimeStamp *inInputTime,
    AudioBufferList *outOutputData,
    const AudioTimeStamp *inOutputTime,
    void *inClientData
) {
    (void)inDevice;
    (void)outOutputData;
    (void)inOutputTime;

    if (inClientData == NULL) {
        return noErr;
    }

    atk_rt_context_t *ctx = (atk_rt_context_t *)inClientData;
    atomic_fetch_add_explicit(&ctx->callback_count, 1ULL, memory_order_relaxed);

    if (atomic_load_explicit(&ctx->active, memory_order_acquire) == 0U) {
        return noErr;
    }

    uint64_t host_time = 0ULL;
    if (inInputTime != NULL && inInputTime->mHostTime != 0ULL) {
        host_time = inInputTime->mHostTime;
    } else if (inNow != NULL) {
        host_time = inNow->mHostTime;
    }

    (void)atk_rt_write_audio_buffer_list(ctx, inInputData, host_time);
    return noErr;
}

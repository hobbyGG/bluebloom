#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct BBAdaptiveEncoder BBAdaptiveEncoder;

// Normal EDR HQ rows use a constant payload size and vary the encoded duration.
enum { kBBAdaptivePayload = 656, kBBAdaptiveMaxTiers = 4 };
typedef struct {
    uint32_t frames;
    uint32_t tiers;
    uint32_t kbps[kBBAdaptiveMaxTiers];  // fastest first
} BBAdaptiveFormat;

BBAdaptiveEncoder *bb_adaptive_create(uint32_t rate, bool r2, BBAdaptiveFormat *format);
void bb_adaptive_destroy(BBAdaptiveEncoder *encoder);
// One block of packed stereo S24LE. Returns 0 while accumulating PCM, -1 on failure.
// When a packet is ready, samples is its duration in frames for the host-mode RTP timestamp.
int32_t bb_adaptive_encode(BBAdaptiveEncoder *encoder, uint32_t tier, const uint8_t *pcm, size_t bytes,
                           uint8_t *out, size_t capacity, uint32_t *samples);

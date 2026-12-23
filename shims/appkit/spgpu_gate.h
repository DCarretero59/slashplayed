// Pure-C lock-free 64-bit packed state machine for spgpu.m and unbiased GPU stats sampling.
// Kept free of Apple/ObjC headers so it can be compiled and stress-tested under ThreadSanitizer
// on Linux as well as inside libspAppKit.m and GpuBackgroundHarness.m on macOS/iOS/visionOS.
#ifndef SP_GPU_GATE_H
#define SP_GPU_GATE_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

enum {
    SP_GPU_ACTIVE = 0,
    SP_GPU_DRAINING = 1,
    SP_GPU_PAUSED = 2,
};

// Packed 64-bit atomic gate layout:
//   bits  0..1  (2 bits):  state (SP_GPU_ACTIVE=0, SP_GPU_DRAINING=1, SP_GPU_PAUSED=2)
//   bits  2..17 (16 bits): in_commit (threads currently inside commit_orig + ring record)
//   bits 18..33 (16 bits): in_enqueue (threads currently inside enqueue_orig)
//   bits 34..57 (24 bits): enqueued_open (explicitly enqueued CBs not yet committed)
#define SP_GPU_STATE_MASK       0x3ULL
#define SP_GPU_IN_COMMIT_SHIFT  2
#define SP_GPU_IN_COMMIT_MASK   0xFFFFULL
#define SP_GPU_ONE_COMMIT       (1ULL << SP_GPU_IN_COMMIT_SHIFT)
#define SP_GPU_IN_ENQ_SHIFT     18
#define SP_GPU_IN_ENQ_MASK      0xFFFFULL
#define SP_GPU_ONE_ENQ          (1ULL << SP_GPU_IN_ENQ_SHIFT)
#define SP_GPU_OPEN_SHIFT       34
#define SP_GPU_OPEN_MASK        0xFFFFFFULL
#define SP_GPU_ONE_OPEN         (1ULL << SP_GPU_OPEN_SHIFT)
#define SP_GPU_OPEN_FIELD_MASK  (SP_GPU_OPEN_MASK << SP_GPU_OPEN_SHIFT)

#define SP_GPU_RING_SIZE 256u

static inline int sp_gpu_word_state(uint64_t w) {
    return (int)(w & SP_GPU_STATE_MASK);
}

static inline uint32_t sp_gpu_word_in_commit(uint64_t w) {
    return (uint32_t)((w >> SP_GPU_IN_COMMIT_SHIFT) & SP_GPU_IN_COMMIT_MASK);
}

static inline uint32_t sp_gpu_word_in_enqueue(uint64_t w) {
    return (uint32_t)((w >> SP_GPU_IN_ENQ_SHIFT) & SP_GPU_IN_ENQ_MASK);
}

static inline uint32_t sp_gpu_word_open_enqueued(uint64_t w) {
    return (uint32_t)((w >> SP_GPU_OPEN_SHIFT) & SP_GPU_OPEN_MASK);
}

// Atomically transitions state bits from `expected_state` to `new_state` while preserving all
// concurrent counter fields. Returns true iff the transition occurred.
static inline bool sp_gpu_gate_transition_state(_Atomic uint64_t *gate,
                                                int expected_state,
                                                int new_state,
                                                bool clear_open) {
    uint64_t w = atomic_load_explicit(gate, memory_order_acquire);
    for (;;) {
        if (sp_gpu_word_state(w) != expected_state) return false;
        uint64_t next = (w & ~SP_GPU_STATE_MASK) | ((uint64_t)new_state & SP_GPU_STATE_MASK);
        if (clear_open) next &= ~SP_GPU_OPEN_FIELD_MASK;
        if (atomic_compare_exchange_weak_explicit(gate, &w, next,
                                                  memory_order_acq_rel, memory_order_acquire)) {
            return true;
        }
    }
}

// Unbiased 1-in-16 Fibonacci-hashed sampler for command buffer GPU timing. Avoids phase-locking
// onto a fixed command-buffer position within 16..24 CB/frame cycles.
#define SP_STATS_GPU_SAMPLE_STRIDE 16
static inline bool sp_stats_should_sample_cb(uint64_t seq) {
    return ((seq * 0x9e3779b97f4a7c15ULL) >> 60) == 0;
}

#endif

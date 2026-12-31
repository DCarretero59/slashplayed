// The decisions of spaside.m, in plain C so the companion's tests can check them (BackgroundMemoryTests).
#ifndef SP_ASIDE_POLICY_H
#define SP_ASIDE_POLICY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define SP_ASIDE_MB (1ULL << 20)
#define SP_ASIDE_MARGIN (256 * SP_ASIDE_MB)  // how far under the background limit to end up
#define SP_ASIDE_CLOSE (128 * SP_ASIDE_MB)    // this near the background limit it can't wait for the background
#define SP_ASIDE_MOST (1536 * SP_ASIDE_MB)   // never more than this at once
#define SP_ASIDE_ROOM (64 * SP_ASIDE_MB)     // left free when bringing memory back

// Whether the limit seen at launch is really a lower one than the limit in the foreground (highest: the
// highest limit seen, not the one now, which may have fallen already). Two readings of the same limit differ
// by what was allocated between them, so a small difference says nothing.
static inline bool sp_aside_limit_drops(uint64_t lowest, uint64_t highest) {
    return lowest >= 1024 * SP_ASIDE_MB && highest > lowest + 256 * SP_ASIDE_MB;
}

// How much has to leave the footprint before the app is held to the lowest limit, with a chosen margin.
// 0: there's room.
static inline uint64_t sp_aside_need_margin(uint64_t footprint, uint64_t lowest, uint64_t highest, uint64_t margin) {
    if (!sp_aside_limit_drops(lowest, highest)) return 0;
    if (margin >= lowest) return 0;
    uint64_t goal = lowest - margin;
    if (footprint <= goal) return 0;
    return footprint - goal < SP_ASIDE_MOST ? footprint - goal : SP_ASIDE_MOST;
}

// How much has to leave the footprint before the app is held to the lowest limit. 0: there's room.
static inline uint64_t sp_aside_need(uint64_t footprint, uint64_t lowest, uint64_t highest) {
    return sp_aside_need_margin(footprint, lowest, highest, SP_ASIDE_MARGIN);
}

// Whether to get under it already as the scene stops being active, before it's in the background.
static inline bool sp_aside_too_close(uint64_t footprint, uint64_t lowest, uint64_t highest) {
    return sp_aside_need_margin(footprint, lowest, highest, SP_ASIDE_CLOSE) > 0;
}

// The next of n sizes, largest first and starting at i, to take when `left` bytes are still wanted: the
// smallest one that covers all of it, or the largest when none does. So little more than needed is copied.
static inline size_t sp_aside_pick(const uint64_t *sizes, size_t n, size_t i, uint64_t left) {
    while (i + 1 < n && sizes[i + 1] >= left) i++;
    return i;
}

// A pixel format's block: width and height in pixels, and bytes. false: one that isn't copied (combined
// depth and stencil, and formats the client has no use for). The numbers are MTLPixelFormat's.
static inline bool sp_aside_block(unsigned long format, uint32_t *side, uint32_t *bytes) {
    static const struct { uint16_t first, last; uint8_t side, bytes; } formats[] = {
        {1, 1, 1, 1},       // A8
        {10, 14, 1, 1},     // R8
        {20, 25, 1, 2},     // R16
        {30, 34, 1, 2},     // RG8
        {40, 43, 1, 2},     // 16-bit packed
        {53, 55, 1, 4},     // R32
        {60, 65, 1, 4},     // RG16
        {70, 74, 1, 4},     // RGBA8
        {80, 81, 1, 4},     // BGRA8
        {90, 94, 1, 4},     // 32-bit packed
        {103, 105, 1, 8},   // RG32
        {110, 115, 1, 8},   // RGBA16
        {123, 125, 1, 16},  // RGBA32
        {130, 131, 4, 8},   // BC1
        {132, 135, 4, 16},  // BC2, BC3
        {140, 141, 4, 8},   // BC4
        {142, 143, 4, 16},  // BC5
        {150, 153, 4, 16},  // BC6H, BC7
        {250, 250, 1, 2},   // Depth16
        {252, 252, 1, 4},   // Depth32Float
        {253, 253, 1, 1},   // Stencil8
    };
    for (size_t i = 0; i < sizeof formats / sizeof *formats; i++)
        if (format >= formats[i].first && format <= formats[i].last) {
            *side = formats[i].side;
            *bytes = formats[i].bytes;
            return true;
        }
    return false;
}

#endif

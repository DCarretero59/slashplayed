// Pure-C portable capture-mode and idle-throttle policy for shims/appkit/sphover.m.
// Kept free of Apple/ObjC headers so it can be unit- and sanitizer-tested on Linux.
#ifndef SP_HOVER_POLICY_H
#define SP_HOVER_POLICY_H

#include <stdbool.h>
#include <stdint.h>

typedef enum {
    SP_HOVER_MODE_BLIT = 0,
    SP_HOVER_MODE_TILE = 1,
} sp_hover_capture_mode;

// Chooses strip capture mode per drawable texture:
// - When the drawable's texture is already readable (framebufferOnly == false, e.g. WoW Forever
//   clears framebufferOnly after setLayer:), always use the 3-row blit copy (~23 KB vs opening an
//   extra full-framebuffer render pass).
// - When the drawable keeps framebufferOnly == true and SP_HOVER_BLIT / fallback isn't forced, use
//   the tile-memory framebuffer-fetch pass to preserve TBDR lossless framebuffer compression.
static inline sp_hover_capture_mode sp_hover_choose_capture_mode(bool tex_framebuffer_only,
                                                                 bool force_blit) {
    return (tex_framebuffer_only && !force_blit) ? SP_HOVER_MODE_TILE : SP_HOVER_MODE_BLIT;
}

// Returns true when an idle iOS/iPadOS frame can skip strip capture before querying drawable
// metadata. Full-rate capture resumes immediately during testing, keyboard open, recent input
// boost, or strip transitions (neither absent nor steady).
static inline bool sp_hover_should_skip_idle(bool testing,
                                             bool kb_open,
                                             bool boosted,
                                             bool strip_absent,
                                             bool strip_steady,
                                             uint64_t seq) {
    if (testing || kb_open || boosted) return false;
    if (strip_absent) return (seq & 7ULL) != 0;   // 1 in 8 frames while no strip is present
    if (strip_steady) return (seq & 3ULL) != 0;   // 1 in 4 frames during steady idle gameplay
    return false;
}

#endif

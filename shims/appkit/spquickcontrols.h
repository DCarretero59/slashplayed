// In-game touch menu Quick Controls policy shared by the AppKit shim (spevent.m, spthermal.m) and
// the companion's unit tests (apps/companion/Tests/QuickControlsTests.swift). Header-only static
// inline helpers with no UIKit or Metal dependencies so libspAppKit exports no extra symbols and
// macOS unit tests exercise the exact production math, routing, formatting, and persistence logic.
//
// Privacy: nothing here reads UIPasteboard or logs clipboard text, lengths, counts, or state.
#ifndef SP_QUICKCONTROLS_H
#define SP_QUICKCONTROLS_H

#include <math.h>
#include <stdint.h>

// Capacity for Frame Rate cap options passed to sp_thermal_cap_options, and the Automatic sentinel.
// Kept decoupled from spthermal.h because spevent.m includes this header before spthermal.m defines
// SP_THERMAL_API as static in the libspAppKit.m unity build; spthermal.m enforces parity via _Static_assert.
#define SP_QC_MAX_CAP_OPTIONS 5
#define SP_QC_FPS_AUTO (-2)

typedef struct {
    double x;
    double y;
} sp_qc_point;

typedef struct {
    double width;
    double height;
} sp_qc_size;

// Cursor and mouselook state mirrored from spevent.m for deterministic Center Cursor updates.
typedef struct {
    sp_qc_point mouse;           // AppKit game-window coordinates (origin bottom-left of game rect)
    sp_qc_point pointer;         // last UIKit pointer position in AppKit game-window coordinates
    sp_qc_point pointer_offset;  // sp_mouse - sp_pointer while apart on AssistiveTouch, else (0, 0)
    int pointer_by_mouse;        // 1 if pointer last came from a mouse/hover/raw touch, else 0
    int pointer_inside;          // 1 if a mouse/trackpad pointer is currently over the game view
    int mouse_frozen;            // 1 while CGAssociateMouseAndMouseCursorPosition(false) mouselook is active
    int mouse_buttons;           // nonzero while any mouse button is held down
    int assistive_mouse;         // 1 on iPhone (AssistiveTouch pointer), 0 on iPad
    int post_mouse_moved;        // output: 1 if caller should post a zero-delta SPMouseMoved event
    int applied;                 // output: 1 if game_size was valid and cursor centered
} sp_qc_cursor_state;

typedef enum {
    SP_QC_PASTE_CMD_V = 0,   // post Cmd+V (focused box, forbidden/unmeasurable box, or !focus_known)
    SP_QC_PASTE_IGNORE = 1,  // Command already held, or in-game strip missing (debounce) / Return pending
} sp_qc_paste_action;

static inline double sp_qc_clamp_coord(double v, double limit) {
    if (!isfinite(limit) || limit <= 0.0) return 0.0;
    if (isnan(v)) return limit * 0.5;
    if (v < 0.0) return 0.0;
    if (v > limit) return limit;
    return v;
}

// Clamps `p` to [0, size.width] x [0, size.height]. Returns (0, 0) for non-positive/non-finite bounds,
// and maps NaN coordinates to the midpoint of valid bounds.
static inline sp_qc_point sp_qc_clamp_point(sp_qc_point p, sp_qc_size size) {
    sp_qc_point out = { sp_qc_clamp_coord(p.x, size.width), sp_qc_clamp_coord(p.y, size.height) };
    return out;
}

// Computes the center of the game view in AppKit window coordinates (origin bottom-left of sp_game_rect).
// Returns 1 on valid positive finite bounds and writes (width/2, height/2) to `*out`; returns 0 and
// writes (0, 0) on empty, negative, or non-finite dimensions.
static inline int sp_qc_center_point(sp_qc_size size, sp_qc_point *_Nullable out) {
    if (!isfinite(size.width) || !isfinite(size.height) || size.width <= 0.0 || size.height <= 0.0) {
        if (out) {
            out->x = 0.0;
            out->y = 0.0;
        }
        return 0;
    }
    if (out) {
        out->x = size.width * 0.5;
        out->y = size.height * 0.5;
    }
    return 1;
}

// Returns 1 when Center Cursor can safely update cursor state for `st` and `game_size`, else 0:
// - Requires valid positive finite `game_size` bounds.
// - Disabled while any mouse button is held (`mouse_buttons != 0`, unlocked or frozen) so a button
//   release never relocates onto screen center instead of where the press started.
// - Disabled on iPadOS while a real hardware pointer is actively hovering unlocked (`!mouse_frozen &&
//   pointer_inside && !assistive_mouse`), where UIKit owns the pointer position and splitting sp_mouse
//   from sp_pointer would snap back on the next move or misplace an immediate click.
static inline int sp_qc_can_center_cursor(const sp_qc_cursor_state *_Nullable st, sp_qc_size game_size) {
    if (!st || !sp_qc_center_point(game_size, NULL)) return 0;
    if (st->mouse_buttons != 0) return 0;
    if (!st->mouse_frozen && st->pointer_inside && !st->assistive_mouse) return 0;
    return 1;
}

// Centers the virtual cursor inside `game_size` while respecting spevent.m's mouselook, button,
// Dynamic Island exclusion, and iPhone AssistiveTouch offset invariants:
// - When sp_qc_can_center_cursor() is 0 (invalid bounds, any held mouse button, or unlocked hovering
//   iPad hardware pointer), leaves cursor state untouched and returns 0.
// - While mouselook is active with no button held (`mouse_frozen`), centers `mouse`, clears
//   `pointer_offset`, leaves `pointer` untouched, and sets `post_mouse_moved = 0` so no delta impulse
//   spins the camera.
// - While unlocked and an iPhone AssistiveTouch mouse is actively hovering (`assistive_mouse &&
//   pointer_inside && pointer_by_mouse`), keeps `pointer` in place and sets `pointer_offset` using
//   spevent.m's 0.5 pt threshold so the next pointer motion resumes smoothly from center.
// - Otherwise (touch, gamepad, or non-hovering pointer), clears `pointer_offset` to (0, 0) so
//   Dynamic Island strip exclusion (`!sp_apart()`) stays intact, and updates `pointer = center` when
//   `!pointer_inside`.
// - Requests a zero-delta `SPMouseMoved` (`post_mouse_moved = 1`) whenever unlocked.
static inline int sp_qc_center_cursor(sp_qc_cursor_state *_Nullable st, sp_qc_size game_size) {
    if (!st) return 0;
    if (!sp_qc_can_center_cursor(st, game_size)) {
        st->applied = 0;
        st->post_mouse_moved = 0;
        return 0;
    }
    sp_qc_point center;
    sp_qc_center_point(game_size, &center);
    st->applied = 1;
    st->mouse = center;
    if (st->mouse_frozen) {
        st->pointer_offset.x = 0.0;
        st->pointer_offset.y = 0.0;
        st->post_mouse_moved = 0;
        return 1;
    }
    if (st->assistive_mouse && st->pointer_inside && st->pointer_by_mouse &&
        isfinite(st->pointer.x) && isfinite(st->pointer.y)) {
        sp_qc_point clamped = sp_qc_clamp_point(st->pointer, game_size);
        st->pointer_offset.x = fabs(center.x - clamped.x) < 0.5 ? 0.0 : center.x - st->pointer.x;
        st->pointer_offset.y = fabs(center.y - clamped.y) < 0.5 ? 0.0 : center.y - st->pointer.y;
    } else {
        st->pointer_offset.x = 0.0;
        st->pointer_offset.y = 0.0;
        if (!st->pointer_inside) {
            st->pointer = center;
            st->pointer_by_mouse = 0;
        }
    }
    st->post_mouse_moved = 1;
    return 1;
}

// Decides whether the touch edit menu's system Paste action posts Cmd+V after caching the prompt-free
// clipboard read (`sp_clipboard_keep_paste`, which spkeyboard.m's Paste button also reuses via
// `sp_clipboard_kept_if_unchanged`):
// - Never synthesizes Return: SPKeyboard.lua cannot distinguish "no box focused" from a focused
//   forbidden, hidden, or unmeasurable edit box, and synthesizing Return could submit an active box
//   or confirm an Enter-accepting popup dialog.
// - If Command is already held (hardware Cmd+V routed to paste:), ignore to avoid double paste.
// - In game (`focus_known`), while the focus strip is missing (during sphover.m's 30-frame debounce
//   while SPKeyboard is still considered active) or a Return is pending/settling, ignore rather than
//   sending Cmd+V into stale focus (matching spkeyboard.m's sp_kb_focus_allows_paste).
// - Otherwise (in game with a live strip and no pending Return, or when `!focus_known` on login and
//   character screens or once the 30-frame debounce has declared the strip gone), post Cmd+V directly.
static inline sp_qc_paste_action sp_qc_paste_route(
    int command_held,
    int focus_known,
    int strip_missing,
    int return_pending) {
    if (command_held) return SP_QC_PASTE_IGNORE;
    if (focus_known && (strip_missing || return_pending)) return SP_QC_PASTE_IGNORE;
    return SP_QC_PASTE_CMD_V;
}

#ifdef __OBJC__
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Persists a Frame Rate cap preset (SP_QC_FPS_AUTO, 30, 40, or 60; a legacy 48 becomes 40) or
// removes the key for Unlimited (0) or invalid values, matching apps/client/spsettings.swift.
static inline void sp_qc_persist_fps_cap(NSUserDefaults *_Nullable defaults, int64_t raw_cap, NSString *_Nullable key) {
    if (!defaults || !key.length) return;
    if (raw_cap == 48) raw_cap = 40;
    if (raw_cap == SP_QC_FPS_AUTO || raw_cap == 30 || raw_cap == 40 || raw_cap == 60)
        [defaults setInteger:(NSInteger)raw_cap forKey:key];
    else
        [defaults removeObjectForKey:key];
}

// Persists Thermal Saver (YES sets true, NO removes the key), matching apps/client/spsettings.swift.
static inline void sp_qc_persist_saver(NSUserDefaults *_Nullable defaults, BOOL enabled, NSString *_Nullable key) {
    if (!defaults || !key.length) return;
    if (enabled) [defaults setBool:YES forKey:key];
    else [defaults removeObjectForKey:key];
}

static inline NSString *sp_qc_fps_option_title(int cap) {
    if (cap == SP_QC_FPS_AUTO) return @"Automatic";
    return cap > 0 ? [NSString stringWithFormat:@"%d fps", cap] : @"Unlimited";
}

// Submenu label for Frame Rate inside the touch menu's Display submenu, surfacing inactive
// SP_HOVER_OFF dev runs, active Thermal Saver throttling, Low Power Mode, cadence fallback,
// Automatic's active 60/40 rate, and active SP_FPS_CAP env overrides.
static inline NSString *sp_qc_frame_rate_menu_title(int user_cap, int effective_fps, int thermal_cap,
                                                    BOOL low_power_capped,
                                                    BOOL inactive, BOOL env_override) {
    if (inactive) return @"Frame Rate (Inactive)";
    if (thermal_cap > 0 && effective_fps > 0 && (user_cap <= 0 || effective_fps < user_cap))
        return [NSString stringWithFormat:@"Frame Rate: %d fps (Thermal)", effective_fps];
    if (low_power_capped && effective_fps > 0)
        return env_override
            ? [NSString stringWithFormat:@"Frame Rate: %d fps (Low Power Mode, Env)", effective_fps]
            : [NSString stringWithFormat:@"Frame Rate: %d fps (Low Power Mode)", effective_fps];
    if ((user_cap > 0 && effective_fps > 0 && effective_fps < user_cap) ||
        (user_cap == SP_QC_FPS_AUTO && effective_fps > 0 && effective_fps < 40))
        return env_override
            ? [NSString stringWithFormat:@"Frame Rate: %d fps (Fallback, Env)", effective_fps]
            : [NSString stringWithFormat:@"Frame Rate: %d fps (Fallback)", effective_fps];
    if (user_cap == SP_QC_FPS_AUTO) {
        int shown = effective_fps == 40 ? 40 : 60;
        return env_override
            ? [NSString stringWithFormat:@"Frame Rate: Automatic (%d fps, Env)", shown]
            : [NSString stringWithFormat:@"Frame Rate: Automatic (%d fps)", shown];
    }
    NSString *base = user_cap > 0 ? [NSString stringWithFormat:@"Frame Rate: %d fps", user_cap]
                                  : @"Frame Rate: Unlimited";
    return env_override ? [base stringByAppendingString:@" (Env)"] : base;
}

static inline NSString *sp_qc_thermal_saver_title(BOOL enabled, BOOL inactive, BOOL env_override) {
    if (inactive) return @"Thermal Saver (Inactive)";
    NSString *base = enabled ? @"Thermal Saver: On" : @"Thermal Saver: Off";
    return env_override ? [base stringByAppendingString:@" (Env)"] : base;
}

NS_ASSUME_NONNULL_END
#endif

#endif

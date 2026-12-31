// Frame-rate cap and Thermal Saver policy shared by the AppKit shim (spthermal.m, spevent.m's
// live quick controls), the launcher's Settings sheet (apps/client/spsettings.swift, through
// spswift.h), and the companion's unit tests (ThermalReliefTests.swift, QuickControlsTests.swift).
// Pure C with no UIKit or Metal dependencies so macOS unit tests compile and exercise the exact
// code that runs on device.
#ifndef SP_THERMAL_H
#define SP_THERMAL_H

#include <stdint.h>

#ifndef SP_THERMAL_API
#define SP_THERMAL_API extern
#endif

// Separate linkage macro for iOS/iPadOS-only quick-control policy helpers so visionOS unity builds
// can silence unused-function warnings on just these three functions without hiding dead code in the
// rest of spthermal_policy.c.
#ifndef SP_THERMAL_QUICK_API
#define SP_THERMAL_QUICK_API SP_THERMAL_API
#endif

// NSUserDefaults keys (device-wide Display settings, like sp_scale).
#define SP_FPS_CAP_KEY "sp_fps_cap"
#define SP_THERMAL_SAVER_KEY "sp_thermal_saver"

// Sentinel stored in NSUserDefaults ("sp_fps_cap") for "Automatic" on 120 Hz ProMotion iPhones
// (60 fps where frames are cheap, 40 fps where they aren't). Negative so it never collides with
// positive FPS caps or sp_thermal_parse_env_fps_cap's -1 "unset/invalid" sentinel; older versions
// normalize any unknown value to 0 (Unlimited).
#define SP_FPS_CAP_AUTO (-2)

// Automatic frame-rate switching thresholds (ProMotion iPhones only). CPU energy per frame follows
// DVFS clock, heat, and P/E core placement (the same crowd swings 21-63 mJ/frame, and efficiency
// cores lower it further), whereas CPU instructions per frame (ri_instructions) follow the scene's
// work alone at every rate: ~43-75 M in quiet places (at 60 or 40 fps), 75-90 M in between, and
// 110-190 M in crowds. GPU ms/frame also cannot separate them because iOS scales GPU clocks to fill
// the frame.
// - Drop 60 -> 40 when the 5 s rolling average exceeds 80 M instructions/frame, or when >10% of
//   frames in those 5 s are late at 60 (>19 ms gap, <=500 ms).
// - Return 40 -> 60 after 15 s continuously below 68 M instructions/frame (12 M hysteresis band).
//   If 60 is left again within 60 s, the return wait doubles up to 5 min, resetting to 15 s after
//   60 holds for 60 s.
// - Suppress switching while loading, in the background, or for 5 s after either ends; start at 60.
#define SP_THERMAL_AUTO_DROP_MINSTR 80.0
#define SP_THERMAL_AUTO_RETURN_MINSTR 68.0
#define SP_THERMAL_AUTO_DROP_WINDOW_S 5.0
#define SP_THERMAL_AUTO_LATE_FRAC 0.10
#define SP_THERMAL_AUTO_LATE_SPREAD 0.7  // ...with at least half that in 4 of the 5 s: a burst can touch 3 of them
#define SP_THERMAL_AUTO_RETURN_FIRST_S 15.0
#define SP_THERMAL_AUTO_RETURN_MAX_S 300.0
#define SP_THERMAL_AUTO_HELD_S 60.0
#define SP_THERMAL_AUTO_GRACE_S 5.0
#define SP_THERMAL_AUTO_LATE_60_NS 19000000ULL  // >19 ms misses 60 Hz (16.67 ms + ~2.3 ms jitter)
#define SP_THERMAL_AUTO_STALL_NS 500000000ULL   // >500 ms gap is a loading screen or pause, not late
#define SP_THERMAL_AUTO_MIN_FPS 10.0            // <10 fps in a ~1 s look indicates loading or stall
#define SP_THERMAL_AUTO_DROP_RING 8             // ~1 s sample ring covering the 5 s drop window

// Thermal Saver step-down targets and recovery hysteresis.
#define SP_THERMAL_SERIOUS_FPS 30
#define SP_THERMAL_CRITICAL_FPS 20
#define SP_THERMAL_RECOVERY_FPS 40
#define SP_THERMAL_COOLDOWN_NS (30ULL * 1000000000ULL)

// Individual in-flight drawable tracking table size (CAMetalLayer holds 2-3 drawables at once).
#define SP_THERMAL_PENDING_SLOTS 16

// Start-of-frame cap pacer (Option B): rolling peak work window, late-frame backoff,
// session-disable guards, and per-stats-window input-sample-to-shown latency collector.
#define SP_THERMAL_PACER_WINDOW 16
#define SP_THERMAL_PACER_BACKOFF_FRAMES 4
#define SP_THERMAL_PACER_STARVATION_LIMIT 3
#define SP_THERMAL_PACER_LATE_WINDOW 60       // held frames per evaluation window (~2 s at 30 fps)
#define SP_THERMAL_PACER_LATE_THRESHOLD 3     // >= 5% (3/60) late held frames marks a bad window
#define SP_THERMAL_PACER_BAD_WINDOWS_LIMIT 2  // 2 consecutive bad windows disable holds for the session
#define SP_THERMAL_PACER_STUCK_INFLIGHT_LIMIT 8  // held frames in a row with inflight >= max_drawables
#define SP_THERMAL_PACER_STALE_TOKEN_S 1.0    // active token older than max(1 s, 15 steps) while presenting
#define SP_THERMAL_PACER_MARGIN_S 0.0045
#define SP_THERMAL_LATENCY_CAP 2048

// Uneven-rhythm cadence guard: evaluate 60 display-eligible gaps per window and require 2 consecutive
// bad windows (120 gaps, ~3 s) before falling back to the next lower even rate, so short bursts
// never trigger a fallback. After Low Power Mode turns off, ignore the first 5 seconds so ProMotion
// has time to leave 60 Hz before judging 40 fps.
//
// iOS also takes the rate away for a moment by itself, on a cool phone with nothing to do, so a rate that
// failed is tried again: 5 s later, then after twice the last wait each time, up to 5 minutes. A try the
// screen doesn't follow costs little, about 3 s in which 40 fps is shown on 60 Hz steps. A rate that held
// for a minute starts at 5 s again.
#define SP_THERMAL_CADENCE_WINDOW 60
#define SP_THERMAL_CADENCE_BAD_WINDOWS 2
#define SP_THERMAL_LOW_POWER_GRACE_S 5.0
#define SP_THERMAL_COVER_LONGEST_S 60.0  // the guard judges again after this even if a cover's end was never told
#define SP_THERMAL_RETRY_FIRST_S 5.0
#define SP_THERMAL_RETRY_LONGEST_S 300.0
#define SP_THERMAL_RETRY_HELD_S 60.0

// Mirrors NSProcessInfoThermalState (0..3) without pulling in Foundation.
typedef enum {
    SP_THERMAL_NOMINAL = 0,
    SP_THERMAL_FAIR = 1,
    SP_THERMAL_SERIOUS = 2,
    SP_THERMAL_CRITICAL = 3,
} sp_thermal_level;

typedef enum {
    SP_THERMAL_PRESENT_RELATIVE = 0,  // presentDrawable: or presentDrawable:afterMinimumDuration:
    SP_THERMAL_PRESENT_AT_TIME = 1,   // presentDrawable:atTime:
} sp_thermal_present_mode;

typedef enum {
    SP_THERMAL_PACE_PASSTHROUGH_AT_TIME = 0,  // presentAtTime:arg_s (safe: no pending drawables, clears floor)
    SP_THERMAL_PACE_AFTER_MIN_DURATION = 1,   // presentAfterMinimumDuration:arg_s
    SP_THERMAL_PACE_DEFER = 2,                // hold in FIFO until earlier pending drawables complete
} sp_thermal_pace_action;

// Per-rate bitmask for uneven-rhythm fallback (40 -> 30). 60, 30, and 20 are never replaced.
#define SP_THERMAL_FAILED_40 (1u << 0)

typedef struct {
    int user_fps_cap;          // 0 = Unlimited, SP_FPS_CAP_AUTO = Automatic, else frames per second
    int auto_rate;             // 60 (default) or 40 when Automatic is active on a 120 Hz iPhone
    int saver_enabled;         // 0 = off (default), 1 = on
    int display_max_hz;        // panel refresh rate in Hz (120 on ProMotion iPhone/iPad, 60 otherwise)
    int is_phone;              // 1 on iPhone, 0 on iPad / Vision Pro
    int phone_high_refresh;    // 1 if CADisableMinimumFrameDurationOnPhone is enabled, else 0
    int low_power_mode;        // 1 while NSProcessInfo.lowPowerModeEnabled is true
    sp_thermal_level level;    // latest observed thermal level
    int thermal_cap;           // 0 = none, 40 = 120 Hz recovery, 30 = serious, 20 = critical
    unsigned int failed_rates; // bitmask of SP_THERMAL_FAILED_40
    double retry_wait_s;       // the wait after the last failure; 0 before the first, or after a new pick
    double retry_at_s;         // when the failed rate is tried again, on presentedTime's clock
    double retried_s;          // when it last was; 0 for never
    int cooldown_active;       // 1 while waiting SP_THERMAL_COOLDOWN_NS before stepping up
    uint64_t cooldown_since_ns;
    double last_presented_s;   // latest actual hardware MTLDrawable.presentedTime (0 until reported)
    uint64_t next_present_id;  // monotonic generator for individual outstanding drawable IDs
    uint64_t pending_ids[SP_THERMAL_PENDING_SLOTS];  // 0 = empty; nonzero = outstanding drawable ID
    int pending_count;         // total outstanding paced drawables (slotted + overflow)
    int pending_overflow;      // outstanding drawables beyond SP_THERMAL_PENDING_SLOTS
} sp_thermal_state;

// Maximum number of Frame Rate cap options offered in Settings and the in-game quick menu
// (Unlimited, Automatic, 60, 40, and 30 fps — up to 5 if a persisted 60 is shown on a 120 Hz iPhone).
#define SP_THERMAL_MAX_CAP_OPTIONS 5

// Settings presets accepted in NSUserDefaults: SP_FPS_CAP_AUTO (-2), 30, 40, 60, or 0 (Unlimited);
// a legacy saved 48 maps to 40 (not Unlimited). Takes full-width 64-bit NSInteger/Int so
// out-of-range plist values neither trap in Swift nor truncate in C.
SP_THERMAL_API int sp_thermal_normalize_fps_cap(int64_t raw);

// Writes the selectable Frame Rate cap presets (in descending order: 0 = Unlimited, Automatic on
// 120 Hz iPhone, 60, 40, 30) appropriate for `display_max_hz` and `is_phone` into `out_caps`
// (up to `out_capacity`), returning the number written:
// - 120 Hz ProMotion iPhone: 0, SP_FPS_CAP_AUTO, 40, 30 (Unlimited stays at 60 fps on iPhone)
// - 120 Hz ProMotion iPad: 0, 60, 40, 30
// - 60 Hz iPhone and iPad: 0, 30
// Automatic is never shown on iPads or 60 Hz iPhones, even if persisted in `current_cap`. Other
// valid persisted presets (`current_cap` 40 or 60) not in the native set stay visible.
SP_THERMAL_QUICK_API int sp_thermal_cap_options(int display_max_hz, int is_phone, int64_t current_cap,
                                                int *out_caps, int out_capacity);

// Returns 1 when Automatic mode is selected AND supported on this device (120 Hz ProMotion iPhone),
// else 0 (a saved Automatic on iPad, 60 Hz iPhone, or Vision Pro acts as Unlimited).
SP_THERMAL_API int sp_thermal_is_automatic_active(const sp_thermal_state *st);

// Panel cadence ceiling in Hz. ProMotion iPhones report 120 Hz and support 40 Hz (every 3rd
// refresh); Unlimited on an iPhone is held to 60 fps regardless of
// CADisableMinimumFrameDurationOnPhone (see sp_thermal_unlimited_cap).
SP_THERMAL_API int sp_thermal_effective_display_hz(int screen_max_hz, int is_phone, int phone_high_refresh_enabled);

// Implicit FPS cap applied when user_fps_cap is Unlimited (0): 60 on an iPhone with
// CADisableMinimumFrameDurationOnPhone enabled and a > 60 Hz screen (so Unlimited never draws 120
// on a phone), else 0 (without the key, Core Animation already holds iPhone to 60 Hz).
SP_THERMAL_API int sp_thermal_unlimited_cap(int display_max_hz, int is_phone, int phone_high_refresh_enabled);

// The rate to ask an iPhone's screen for (spscreenrate.m): 40 while a 40 fps cap is in effect on a
// > 60 Hz iPhone (not in Low Power Mode), else 0. Without the wish the screen stays on 60 Hz steps.
SP_THERMAL_API int sp_thermal_screen_rate(const sp_thermal_state *st);

// Updates device idiom and CADisableMinimumFrameDurationOnPhone state on `st`. Returns 1 if the
// effective FPS cap changed, else 0.
SP_THERMAL_API int sp_thermal_set_device_caps(sp_thermal_state *st, int is_phone, int phone_high_refresh_enabled);

// Updates Low Power Mode state on `st`. While enabled on a >= 120 Hz ProMotion iPhone, a 40 fps cap
// runs at 30 fps without marking 40 failed; turning it off restores 40 fps. Returns 1 if effective
// FPS changed, else 0.
SP_THERMAL_API int sp_thermal_set_low_power_mode(sp_thermal_state *st, int low_power_enabled);

// Returns 1 when Low Power Mode is currently stepping a ProMotion iPhone's 40 fps cap down to
// 30 fps, else 0.
SP_THERMAL_API int sp_thermal_is_low_power_capped(const sp_thermal_state *st);

// Dev environment overrides (apps/client/run.sh): SP_FPS_CAP ("0" for Unlimited, or 15..240) and
// SP_THERMAL_SAVER ("1"/"true"/"on"/"yes" or "0"/"false"/"off"/"no"). Return -1 when unset or invalid.
SP_THERMAL_API int sp_thermal_parse_env_fps_cap(const char *env);
SP_THERMAL_API int sp_thermal_parse_env_bool(const char *env);

// Precedence: dev env override > Settings (NSUserDefaults) > default (0 = Unlimited / off).
// When source_out is non-NULL, sets *source_out to "SP_FPS_CAP"/"SP_THERMAL_SAVER", "Settings", or "default".
SP_THERMAL_API int sp_thermal_resolve_fps_cap(const char *env, int64_t defaults_cap, const char **source_out);
SP_THERMAL_API int sp_thermal_resolve_saver(const char *env, int defaults_on, const char **source_out);

// Initializes state for a game session at the device's current thermal level and effective display Hz.
SP_THERMAL_API void sp_thermal_init(sp_thermal_state *st, int user_fps_cap, int saver_enabled,
                                    sp_thermal_level initial_level, int display_max_hz);

// Updates effective display Hz (e.g. when a window moves across displays). Returns 1 if effective FPS changed.
SP_THERMAL_API int sp_thermal_set_display_hz(sp_thermal_state *st, int display_max_hz);

// Updates user_fps_cap live mid-session (normalized to 0, 30, 40, or 60) without disturbing Thermal
// Saver state. Returns 1 if the effective FPS cap changed, else 0.
SP_THERMAL_QUICK_API int sp_thermal_set_user_fps_cap(sp_thermal_state *st, int64_t raw_fps_cap);

// Toggles Thermal Saver live mid-session at `current_level` and monotonic timestamp `now_ns`.
// Disabling clears thermal_cap and any active cooldown immediately; enabling evaluates `current_level`
// as at launch (Nominal/Fair stay uncapped, Serious caps at 30 fps, Critical at 20 fps); calling with
// the current enabled state advances thermal state via sp_thermal_update without resetting hysteresis.
// Returns 1 if the effective FPS cap changed, else 0.
SP_THERMAL_QUICK_API int sp_thermal_set_saver_enabled(sp_thermal_state *st, int saver_enabled,
                                                      sp_thermal_level current_level, uint64_t now_ns);

// Advances the state machine for thermal level `new_level` at monotonic timestamp `now_ns`.
// Steps down immediately when thermal pressure rises; requires SP_THERMAL_COOLDOWN_NS before stepping
// back up so borderline sessions do not oscillate. On displays >= 120 Hz, cooling from Serious to Fair
// steps to a 40 fps recovery cap; on <= 60 Hz displays (where 40 fps has no native divisor), Fair holds
// 30 fps until Nominal. Returns 1 if the effective FPS cap changed, else 0.
SP_THERMAL_API int sp_thermal_update(sp_thermal_state *st, sp_thermal_level new_level, uint64_t now_ns);

// Active presentation cap in fps (0 = Unlimited): the stricter of user_fps_cap and Thermal Saver's cap.
SP_THERMAL_API int sp_thermal_effective_fps(const sp_thermal_state *st);

// Returns 1 when Thermal Saver is actively capping presentation below the user's Frame Rate setting
// (including when the user's setting is Unlimited), else 0.
SP_THERMAL_API int sp_thermal_is_thermal_capped(const sp_thermal_state *st);

// Whether presentDrawable* must stay on the serialized pacing path: either an active cap is set, or
// earlier deferred atTime: drawables have not finished draining to Metal yet after a live uncap.
SP_THERMAL_API int sp_thermal_should_intercept(int has_active_cap, int has_deferred);

// Quantized display cadence interval in seconds (ceil(hz / fps) / hz when fps <= hz, else 1 / fps),
// or 0 when uncapped.
SP_THERMAL_API double sp_thermal_cadence_step(int effective_fps, int display_max_hz);

// Minimum previous-frame display duration (seconds) for presentAfterMinimumDuration:, or 0 when uncapped.
// Subtracts a small vsync margin (at most 2.5 ms and at most 1/4 of a display refresh or cadence step) so
// ProMotion (120 Hz), 90 Hz, and 60 Hz displays hit exact refresh multiples cleanly.
SP_THERMAL_API double sp_thermal_present_duration(int effective_fps, int display_max_hz);

// Evaluates a scheduled drawable present on the client's layer (invoked in Metal command-buffer schedule
// order, serialized with any deferred FIFO drain):
// - If `has_earlier_deferred` is nonzero and `can_track` is nonzero, returns SP_THERMAL_PACE_DEFER to
//   preserve strict FIFO presentation order across all selectors.
// - For SP_THERMAL_PRESENT_RELATIVE (`value_s` is client min duration or 0), returns
//   SP_THERMAL_PACE_AFTER_MIN_DURATION with `*arg_out = max(min_dur_s, value_s)`.
// - For SP_THERMAL_PRESENT_AT_TIME (`value_s` is requested host uptime seconds):
//   - Invalid timestamps or `!can_track` return SP_THERMAL_PACE_AFTER_MIN_DURATION (`min_dur_s`).
//   - When `pending_count == 0`, returns SP_THERMAL_PACE_PASSTHROUGH_AT_TIME (`value_s`) if `value_s`
//     clears `last_presented_s + step_s` (or no recent presentation exists), else
//     SP_THERMAL_PACE_AFTER_MIN_DURATION (`min_dur_s`).
//   - When `pending_count > 0`, returns SP_THERMAL_PACE_AFTER_MIN_DURATION (`min_dur_s`) if
//     `value_s <= max(now_s, recent_presented_s + step_s)` (guaranteed never to present early even if
//     every pending predecessor is discarded), else SP_THERMAL_PACE_DEFER until pending drawables finish.
SP_THERMAL_API sp_thermal_pace_action sp_thermal_schedule_present(
    sp_thermal_state *st, sp_thermal_present_mode mode, double value_s, double now_s,
    int has_earlier_deferred, int can_track, double *arg_out);

// Registers an individual outstanding paced drawable at schedule/present time and returns its nonzero
// tracking ID for sp_thermal_on_presented.
SP_THERMAL_API uint64_t sp_thermal_begin_present(sp_thermal_state *st);

// Records completion (from MTLDrawable.addPresentedHandler: or drawable guard dealloc if skipped) for
// `present_id`. Removes only that drawable's outstanding entry (idempotent for slotted duplicates) and
// updates st->last_presented_s when `presented_s` is finite and > 0.
SP_THERMAL_API void sp_thermal_on_presented(sp_thermal_state *st, uint64_t present_id, double presented_s);

// Clears all presentation timing state (last presented time and outstanding drawable set), e.g. on
// layer detach/replace or when releasing back to Unlimited. Preserves next_present_id monotonically.
SP_THERMAL_API void sp_thermal_reset_timing(sp_thermal_state *st);

// Human-readable name matching spstats.m ("nominal", "fair", "SERIOUS", "CRITICAL").
SP_THERMAL_API const char *sp_thermal_level_name(sp_thermal_level level);

// ---- Start-of-frame cap pacer and input-to-shown latency stats ----

typedef enum {
    SP_CAP_QUEUE_OFF = 0,  // default: presentation-only pacing (exact baseline behavior)
    SP_CAP_QUEUE_ON = 1,   // SP_CAP_QUEUE=1: adaptive start-of-frame holds enabled
    SP_CAP_QUEUE_AB = 2,   // SP_CAP_QUEUE=ab: alternate not-held / held per stats window
} sp_thermal_cap_queue_mode;

typedef enum {
    SP_PACER_DISABLE_NONE = 0,
    SP_PACER_DISABLE_STARVATION = 1,      // repeated nil nextDrawable while capped
    SP_PACER_DISABLE_SUSTAINED_LATE = 2,  // sustained missed vsyncs on held frames
    SP_PACER_DISABLE_INFLIGHT_STUCK = 3,  // leaked token or inflight count stuck >= max_drawables
} sp_thermal_pacer_disable_reason;

typedef struct {
    double work_ring[SP_THERMAL_PACER_WINDOW];       // recent input-to-GPU-end times minus nextDrawable wait (s)
    int work_count;
    int work_idx;
    double overshoot_ring[SP_THERMAL_PACER_WINDOW];  // recent sleep wake overshoots: actual - asked (s)
    int overshoot_count;
    int overshoot_idx;
    double prev_presented_s;    // previous actual hardware presentedTime (for late-frame detection)
    int backoff_frames;         // remaining frames to skip holding after a late frame or starvation
    int valid_presents;         // count of valid presented+GPUEndTime samples seen since reset
    int frames_since_present;   // frames started since the last valid presented callback
    int starvation_count;       // nil-drawable events while capped & active
    int held_window_total;      // held frames presented in current evaluation window
    int held_window_late;       // late held frames in current evaluation window
    int bad_windows;            // consecutive bad held-frame evaluation windows
    int stuck_inflight_frames;  // starts after a held frame, in a row, with inflight >= max_drawables
    int held_last_frame;        // 1 if the last frame start slept, until the next in-flight check reads it
    int disabled;               // 1 after a session-disable guard trips (sticky for the session)
    sp_thermal_pacer_disable_reason disable_reason;
} sp_thermal_pacer_state;

typedef struct {
    float samples_ms[SP_THERMAL_LATENCY_CAP];
    int count;
    int total_seen;  // total latency samples recorded in this window (may exceed cap)
    float holds_ms[SP_THERMAL_LATENCY_CAP];
    int hold_count;
    int hold_total_seen;
    int was_held;    // 1 if start-of-frame holds were enabled for this window, else 0
} sp_thermal_latency_stats;

// Parses SP_CAP_QUEUE: off by default (SP_CAP_QUEUE_OFF when unset, "0", or unrecognized);
// "1"/"true"/"on"/"yes" -> SP_CAP_QUEUE_ON; "ab" (case-insensitive) -> SP_CAP_QUEUE_AB.
SP_THERMAL_API sp_thermal_cap_queue_mode sp_thermal_parse_cap_queue_mode(const char *env);

// Resets pacer timing state (on uncap, layer attach/detach, background, or AB flip). Preserves
// `disabled` only when `keep_disabled` is nonzero.
SP_THERMAL_API void sp_thermal_pacer_reset(sp_thermal_pacer_state *p, int keep_disabled);

// Records one presented frame's hardware timestamps (from MTLDrawable.addPresentedHandler:).
// `was_held` is nonzero if the pacer actually slept before this frame's input sample. Detects late
// frames (gap > step + 0.5 vsync) for immediate backoff, updates the rolling-max frame work window,
// and trips SP_PACER_DISABLE_SUSTAINED_LATE if held frames keep missing vsync across consecutive
// windows. Returns 1 if this call newly disabled the pacer for the session, else 0.
SP_THERMAL_API int sp_thermal_pacer_on_presented(sp_thermal_pacer_state *p,
                                                 double presented_s, double gpu_end_s,
                                                 double input_s, double nd_s,
                                                 double step_s, int display_max_hz,
                                                 int was_held);

// Marks this frame as held for the next in-flight check, and records sleep wake overshoot
// (max(0, actual_s - asked_s)) from a start-of-frame hold so future holds subtract the worst
// overshoot of the last SP_THERMAL_PACER_WINDOW holds.
SP_THERMAL_API void sp_thermal_pacer_on_hold(sp_thermal_pacer_state *p, double overshoot_s);

// Records drawable starvation (nil nextDrawable while capped and active): backs off immediately,
// and latches `disabled = 1` after SP_THERMAL_PACER_STARVATION_LIMIT occurrences. Returns 1 if this
// call newly disabled the pacer for the session, else 0.
SP_THERMAL_API int sp_thermal_pacer_on_starvation(sp_thermal_pacer_state *p);

// Checks in-flight drawable count health while holding is active: trips
// SP_PACER_DISABLE_INFLIGHT_STUCK if `inflight_drawables >= max_drawables` at
// SP_THERMAL_PACER_STUCK_INFLIGHT_LIMIT checks in a row that follow a held frame (one that wasn't
// held leaves the count as it is: without holds a full queue is normal), or if the oldest un-retired
// drawable token has aged past max(SP_THERMAL_PACER_STALE_TOKEN_S, 15 * step_s) while frames are
// actively presenting. Returns 1 if this call newly disabled the pacer for the session, else 0.
SP_THERMAL_API int sp_thermal_pacer_check_inflight(sp_thermal_pacer_state *p,
                                                   int inflight_drawables, int max_drawables,
                                                   double oldest_token_age_s,
                                                   double now_s, double last_presented_s,
                                                   double step_s);

// Plain-English description of why the pacer disabled itself for the session.
SP_THERMAL_API const char *sp_thermal_pacer_disable_reason_text(sp_thermal_pacer_disable_reason reason);

// Computes how long (seconds) to hold before sampling input for the next frame so it finishes just
// in time for its target vsync with a short queue. `inflight_drawables` is the count of drawables
// acquired from the client's layer and not yet shown or dropped (bounded by `max_drawables`).
// Always returns 0.0 when disabled, uncapped, warming up, in backoff, missing presented callbacks,
// or when the frame has no slack; never exceeds `step_s`.
SP_THERMAL_API double sp_thermal_pacer_hold_duration(sp_thermal_pacer_state *p,
                                                     double now_s, double last_presented_s,
                                                     int inflight_drawables, int max_drawables,
                                                     double step_s);

// Records one input-sample-to-shown latency sample (milliseconds) into the current stats window.
SP_THERMAL_API void sp_thermal_latency_record(sp_thermal_latency_stats *s, double latency_ms);

// Records one frame's actual hold duration (milliseconds, including 0.0 when no hold occurred).
SP_THERMAL_API void sp_thermal_latency_record_hold(sp_thermal_latency_stats *s, double hold_ms);

// Worst sleep wake overshoot recorded in the pacer's rolling window (seconds, or 0 if none).
SP_THERMAL_API double sp_thermal_pacer_max_overshoot(const sp_thermal_pacer_state *p);

// Copies out `src` into `out` and resets `src` for the next window (with `next_was_held`).
// Intended to run under sp_thermal_lock with O(count) memcpy and zero sorting.
SP_THERMAL_API void sp_thermal_latency_detach(sp_thermal_latency_stats *src,
                                              sp_thermal_latency_stats *out,
                                              int next_was_held);

// Sorts and summarizes a detached window snapshot outside any lock. Returns the latency sample
// count (0 if empty).
SP_THERMAL_API int sp_thermal_latency_summarize(sp_thermal_latency_stats *snap,
                                                double *median_ms_out, double *p95_ms_out,
                                                double *median_hold_ms_out);

// ---- Shown-frame gap buckets (`cap shown:`) and uneven-rhythm fallback ----

typedef enum {
    SP_THERMAL_GAP_NONE = 0,      // first frame or pause > 0.5 s (ignored)
    SP_THERMAL_GAP_ON_TIME = 1,   // within step_s +/- tolerance
    SP_THERMAL_GAP_EARLY = 2,     // < step_s - tolerance
    SP_THERMAL_GAP_ONE_LATE = 3,  // (step_s + tolerance, step_s + vsync + tolerance]
    SP_THERMAL_GAP_LATER = 4,     // > step_s + vsync + tolerance
} sp_thermal_shown_bucket;

typedef struct {
    int on_time;
    int early;
    int one_late;
    int later;
    int target_fps;
} sp_thermal_shown_stats;

typedef struct {
    double prev_presented_s;
    double ignore_until_s;  // monotonic seconds until which cadence guard skips fallback checks
    int win_on_time;
    int win_early;
    int win_late;
    int bad_windows;
    int prev_game_late;  // 1 if previous frame was late through the game's fault (suppresses next early gap)
    unsigned int covers;  // the sp_thermal_covers over the game now, kept by a reset with their ignore_until_s
} sp_thermal_cadence_guard;

// What iOS puts over the game while the game goes on drawing.
typedef enum {
    SP_THERMAL_COVER_MENU = 1u,      // the two-finger menu
    SP_THERMAL_COVER_INACTIVE = 2u,  // the scene isn't active: Control Center, Notification Center, the app switcher, a prompt
} sp_thermal_covers;

// Tolerance around the target cadence step for shown-frame gap classification (min(2.5 ms, 0.25 vsync)).
SP_THERMAL_API double sp_thermal_shown_tolerance(int display_max_hz);

// Next lower even refresh rate for uneven-rhythm fallback (40 -> 30, else 0).
SP_THERMAL_API int sp_thermal_next_lower_even_fps(int fps);

// Classifies a gap between consecutive shown frames against `step_s` and `display_max_hz`.
SP_THERMAL_API sp_thermal_shown_bucket sp_thermal_classify_shown_gap(double gap_s, double step_s,
                                                                     int display_max_hz);

// Resets cadence-guard tracking (preserves st->failed_rates and its next try).
SP_THERMAL_API void sp_thermal_cadence_reset(sp_thermal_cadence_guard *g);

// Suppresses cadence-guard fallback evaluation until `now_s + duration_s` (e.g. 5 s after Low Power
// Mode turns off so ProMotion has time to switch from 60 Hz to 40 Hz), resetting partial window counts.
SP_THERMAL_API void sp_thermal_cadence_ignore_for(sp_thermal_cadence_guard *g, double now_s, double duration_s);

// Something of iOS's is over the game now (up = 1), or gone. While it's there iOS runs a ProMotion screen on 60 Hz
// steps whatever was asked for, or shows the game's frames late, so a 40 fps cap's are shown for 33.3 ms: that says
// nothing about whether the screen can do 40, and 40 isn't given up for it. Judging begins anew once nothing is over
// the game and the screen has had time to switch back.
SP_THERMAL_API void sp_thermal_cadence_cover(sp_thermal_cadence_guard *g, sp_thermal_covers what, int up, double now_s);

// Copies out `src` into `out` and zeros `src` for the next stats window.
SP_THERMAL_API void sp_thermal_shown_detach(sp_thermal_shown_stats *src, sp_thermal_shown_stats *out);

// Observes one hardware-presented frame while capped: records its shown-gap bucket into `shown`
// (when non-NULL) and checks for sustained uneven display rhythm on fallback-eligible rates (40).
// A late frame counts against the display only when valid `gpu_end_s` finished at least `margin_s`
// (at least SP_THERMAL_PACER_MARGIN_S) before the target refresh; an early gap immediately after a
// game-late frame does not count either. Missing GPU timestamps never trigger a fallback by
// themselves. Returns 1 iff a fallback triggered (setting SP_THERMAL_FAILED_40 on `st` and filling
// optional out parameters), else 0.
SP_THERMAL_API int sp_thermal_cadence_observe(sp_thermal_cadence_guard *g, sp_thermal_state *st,
                                              sp_thermal_shown_stats *shown,
                                              double presented_s, double gpu_end_s,
                                              double margin_s,
                                              int *from_fps_out, int *to_fps_out,
                                              int *on_time_out, int *early_out, int *late_out);

// Forgets a failed rate once its wait is over (SP_THERMAL_RETRY_FIRST_S and on), so the cap has it again and the
// cadence guard judges it anew. `now_s` is on presentedTime's clock. Returns 1 iff the effective rate changed.
SP_THERMAL_API int sp_thermal_retry_failed_rate(sp_thermal_state *st, double now_s);

// ---- Automatic 60 <-> 40 fps rate switching (ProMotion iPhones only) ----

typedef enum {
    SP_THERMAL_AUTO_REASON_NONE = 0,
    SP_THERMAL_AUTO_REASON_INSTR_HIGH = 1,   // 60 -> 40: 5 s avg CPU M instructions/frame > SP_THERMAL_AUTO_DROP_MINSTR
    SP_THERMAL_AUTO_REASON_LATE_FRAMES = 2,  // 60 -> 40: >10% late frames at 60 over 5 s, spread over 4 of them
    SP_THERMAL_AUTO_REASON_INSTR_LOW = 3,    // 40 -> 60: CPU M instructions/frame < SP_THERMAL_AUTO_RETURN_MINSTR for return_wait_s
} sp_thermal_auto_reason;

typedef struct {
    double dt_s;              // sample duration (s)
    uint64_t instructions;    // process CPU instructions in this sample, 0 if !instructions_valid
    uint64_t frames;          // frames shown in this sample
    uint64_t late_frames;     // frames > 19 ms (and <= 500 ms) in this sample
    int instructions_valid;   // 1 if instructions counter advanced validly, 0 otherwise
} sp_thermal_auto_sample;

typedef struct {
    int rate;             // 60 (default at launch) or 40
    int in_pause;         // 1 while loading or backgrounded
    int returned_to_60;   // 1 after a 40 -> 60 return (arms doubling backoff if 60 is left within 60 s)
    int low_active;       // 1 while a continuous < 68 M instructions/frame streak is underway at 40 fps
    double grace_until_s; // monotonic s until which switching is suppressed (5 s after launch/loading/bg)
    double entered_60_s;  // monotonic s when 60 was last entered
    double return_wait_s; // sustained low-work duration needed for 40 -> 60 (15..300 s)
    double low_since_s;   // monotonic s when the current < 68 M instructions/frame streak began
    int ring_count;       // populated entries in ring (0..SP_THERMAL_AUTO_DROP_RING)
    int ring_head;        // next write slot in ring
    sp_thermal_auto_sample ring[SP_THERMAL_AUTO_DROP_RING];
} sp_thermal_auto_state;

// Initializes Automatic state at `now_s`: starts at 60 fps with a 5 s post-launch grace period and
// the initial 15 s return wait.
SP_THERMAL_API void sp_thermal_auto_init(sp_thermal_auto_state *a, double now_s);

// Marks entry into or exit from a paused state (loading or background). Entering clears accumulated
// windows; leaving starts a 5 s grace period from `now_s`.
SP_THERMAL_API void sp_thermal_auto_set_paused(sp_thermal_auto_state *a, int paused, double now_s);

// Advances the Automatic state machine with one ~1 s sample at monotonic time `now_s`.
// Returns 1 iff `a->rate` changed (60 -> 40 or 40 -> 60), populating optional `reason_out`,
// `metric_out` (M instructions/frame for instruction reasons, late % for
// SP_THERMAL_AUTO_REASON_LATE_FRAMES), and `window_s_out` (elapsed seconds for the trigger).
SP_THERMAL_API int sp_thermal_auto_observe(sp_thermal_auto_state *a, double now_s, double dt_s,
                                           uint64_t frames, uint64_t late_frames,
                                           uint64_t instructions, int instructions_valid, int paused,
                                           sp_thermal_auto_reason *reason_out,
                                           double *metric_out, double *window_s_out);

#endif

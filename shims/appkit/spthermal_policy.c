// Pure C implementation of frame-rate cap and Thermal Saver policy (spthermal.h).
// Compiled into the launcher (build-launcher.sh) and companion unit tests (project.yml), and
// #included with SP_THERMAL_API=static in shims/appkit/spthermal.m so libspAppKit exports no extra symbols.
#include "spthermal.h"

#include <ctype.h>
#include <errno.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#define SP_THERMAL_OVERFLOW_BIT (1ULL << 63)

static sp_thermal_level sp_thermal_clamp_level(sp_thermal_level level) {
    int v = (int)level;
    if (v < SP_THERMAL_NOMINAL) return SP_THERMAL_NOMINAL;
    if (v > SP_THERMAL_CRITICAL) return SP_THERMAL_CRITICAL;
    return (sp_thermal_level)v;
}

// Whether cap `a` is stricter (lower FPS) than cap `b`, where 0 means uncapped (infinity).
static int sp_thermal_cap_stricter(int a, int b) {
    return a > 0 && (b <= 0 || a < b);
}

static int sp_thermal_target_for_level(sp_thermal_level level, int currently_throttled, int display_max_hz) {
    switch (level) {
    case SP_THERMAL_CRITICAL: return SP_THERMAL_CRITICAL_FPS;
    case SP_THERMAL_SERIOUS: return SP_THERMAL_SERIOUS_FPS;
    case SP_THERMAL_FAIR:
        if (!currently_throttled) return 0;
        // 40 fps divides 120 Hz evenly (3 refreshes). On <= 60 Hz displays, 40 fps quantizes to
        // 30 fps anyway, so hold 30 fps at Fair until Nominal rather than reporting a spurious 40 fps
        // step. (On 120 Hz displays where 40 fps proves uneven, failed_rates maps 40 -> 30.)
        return display_max_hz >= 120 ? SP_THERMAL_RECOVERY_FPS : SP_THERMAL_SERIOUS_FPS;
    case SP_THERMAL_NOMINAL:
    default: return 0;
    }
}

static double sp_thermal_present_margin(double step_s, int display_max_hz) {
    double hz = display_max_hz > 0 ? (double)display_max_hz : 60.0;
    double margin = 0.25 / hz;
    if (margin > 0.0025) margin = 0.0025;
    if (margin > step_s * 0.25) margin = step_s * 0.25;
    return margin;
}

SP_THERMAL_API int sp_thermal_normalize_fps_cap(int64_t raw) {
    if (raw == SP_FPS_CAP_AUTO) return SP_FPS_CAP_AUTO;
    if (raw == 48) return 40;
    return (raw == 30 || raw == 40 || raw == 60) ? (int)raw : 0;
}

SP_THERMAL_QUICK_API int sp_thermal_cap_options(int display_max_hz, int is_phone, int64_t current_cap,
                                                int *out_caps, int out_capacity) {
    if (!out_caps || out_capacity <= 0) return 0;
    int norm_current = sp_thermal_normalize_fps_cap(current_cap);
    int high_refresh = display_max_hz >= 120;
    int phone = is_phone ? 1 : 0;
    int n = 0;
    if (n < out_capacity) out_caps[n++] = 0;
    if (high_refresh && phone && n < out_capacity) out_caps[n++] = SP_FPS_CAP_AUTO;
    if (((high_refresh && !phone) || norm_current == 60) && n < out_capacity) out_caps[n++] = 60;
    if ((high_refresh || norm_current == 40) && n < out_capacity) out_caps[n++] = 40;
    if (n < out_capacity) out_caps[n++] = 30;
    return n;
}

SP_THERMAL_API int sp_thermal_is_automatic_active(const sp_thermal_state *st) {
    return (st && st->user_fps_cap == SP_FPS_CAP_AUTO && st->is_phone && st->display_max_hz >= 120) ? 1 : 0;
}

SP_THERMAL_API int sp_thermal_effective_display_hz(int screen_max_hz, int is_phone, int phone_high_refresh_enabled) {
    (void)is_phone;
    (void)phone_high_refresh_enabled;
    return screen_max_hz > 0 ? screen_max_hz : 60;
}

SP_THERMAL_API int sp_thermal_unlimited_cap(int display_max_hz, int is_phone, int phone_high_refresh_enabled) {
    int hz = display_max_hz > 0 ? display_max_hz : 60;
    return (is_phone && phone_high_refresh_enabled && hz > 60) ? 60 : 0;
}

SP_THERMAL_API int sp_thermal_set_device_caps(sp_thermal_state *st, int is_phone, int phone_high_refresh_enabled) {
    if (!st) return 0;
    int prev_effective = sp_thermal_effective_fps(st);
    st->is_phone = is_phone ? 1 : 0;
    st->phone_high_refresh = phone_high_refresh_enabled ? 1 : 0;
    return sp_thermal_effective_fps(st) != prev_effective ? 1 : 0;
}

SP_THERMAL_API int sp_thermal_set_low_power_mode(sp_thermal_state *st, int low_power_enabled) {
    if (!st) return 0;
    int prev_effective = sp_thermal_effective_fps(st);
    st->low_power_mode = low_power_enabled ? 1 : 0;
    return sp_thermal_effective_fps(st) != prev_effective ? 1 : 0;
}

static int sp_thermal_streq_ci(const char *a, const char *b) {
    while (*a && *b) {
        if (tolower((unsigned char)*a) != tolower((unsigned char)*b)) return 0;
        a++;
        b++;
    }
    return *a == '\0' && *b == '\0';
}

SP_THERMAL_API int sp_thermal_parse_env_fps_cap(const char *env) {
    if (!env || !*env) return -1;
    if (sp_thermal_streq_ci(env, "auto") || sp_thermal_streq_ci(env, "automatic"))
        return SP_FPS_CAP_AUTO;
    // Reject leading whitespace or signs so only clean non-negative decimals match.
    if (!isdigit((unsigned char)env[0])) return -1;
    errno = 0;
    char *end = NULL;
    long v = strtol(env, &end, 10);
    if (errno || !end || *end != '\0') return -1;
    if (v == 0) return 0;
    if (v >= 15 && v <= 240) return (int)v;
    return -1;
}

SP_THERMAL_API int sp_thermal_parse_env_bool(const char *env) {
    if (!env || !*env) return -1;
    if (sp_thermal_streq_ci(env, "1") || sp_thermal_streq_ci(env, "true") ||
        sp_thermal_streq_ci(env, "on") || sp_thermal_streq_ci(env, "yes"))
        return 1;
    if (sp_thermal_streq_ci(env, "0") || sp_thermal_streq_ci(env, "false") ||
        sp_thermal_streq_ci(env, "off") || sp_thermal_streq_ci(env, "no"))
        return 0;
    return -1;
}

SP_THERMAL_API int sp_thermal_resolve_fps_cap(const char *env, int64_t defaults_cap, const char **source_out) {
    int env_cap = sp_thermal_parse_env_fps_cap(env);
    if (env_cap != -1) {
        if (source_out) *source_out = "SP_FPS_CAP";
        return env_cap;
    }
    int saved = sp_thermal_normalize_fps_cap(defaults_cap);
    if (saved != 0) {
        if (source_out) *source_out = "Settings";
        return saved;
    }
    if (source_out) *source_out = "default";
    return 0;
}

SP_THERMAL_API int sp_thermal_resolve_saver(const char *env, int defaults_on, const char **source_out) {
    int env_on = sp_thermal_parse_env_bool(env);
    if (env_on >= 0) {
        if (source_out) *source_out = "SP_THERMAL_SAVER";
        return env_on;
    }
    if (defaults_on) {
        if (source_out) *source_out = "Settings";
        return 1;
    }
    if (source_out) *source_out = "default";
    return 0;
}

SP_THERMAL_API void sp_thermal_init(sp_thermal_state *st, int user_fps_cap, int saver_enabled,
                                    sp_thermal_level initial_level, int display_max_hz) {
    if (!st) return;
    memset(st, 0, sizeof *st);
    st->user_fps_cap = (user_fps_cap > 0 || user_fps_cap == SP_FPS_CAP_AUTO) ? user_fps_cap : 0;
    st->auto_rate = 60;
    st->saver_enabled = saver_enabled ? 1 : 0;
    st->display_max_hz = display_max_hz > 0 ? display_max_hz : 60;
    st->level = sp_thermal_clamp_level(initial_level);
    if (st->saver_enabled) {
        // Apply immediate relief if the device is already hot at launch; nominal/fair start uncapped.
        st->thermal_cap = sp_thermal_target_for_level(st->level, 0, st->display_max_hz);
    }
}

static void sp_thermal_forget_failed_rates(sp_thermal_state *st) {
    st->failed_rates = 0;
    st->retry_wait_s = 0.0;
    st->retry_at_s = 0.0;
    st->retried_s = 0.0;
}

SP_THERMAL_API int sp_thermal_set_display_hz(sp_thermal_state *st, int display_max_hz) {
    if (!st) return 0;
    int prev_effective = sp_thermal_effective_fps(st);
    int new_hz = display_max_hz > 0 ? display_max_hz : 60;
    if (new_hz != st->display_max_hz) sp_thermal_forget_failed_rates(st);
    st->display_max_hz = new_hz;
    if (st->saver_enabled && st->thermal_cap == SP_THERMAL_RECOVERY_FPS && st->display_max_hz < 120) {
        // Moved from a 120 Hz screen to a <= 60 Hz screen while in 40 fps recovery: align cap to 30 fps.
        st->thermal_cap = SP_THERMAL_SERIOUS_FPS;
    }
    return sp_thermal_effective_fps(st) != prev_effective;
}

SP_THERMAL_QUICK_API int sp_thermal_set_user_fps_cap(sp_thermal_state *st, int64_t raw_fps_cap) {
    if (!st) return 0;
    int prev_effective = sp_thermal_effective_fps(st);
    int norm = sp_thermal_normalize_fps_cap(raw_fps_cap);
    if (norm != st->user_fps_cap) st->auto_rate = 60;
    st->user_fps_cap = norm;
    sp_thermal_forget_failed_rates(st);
    return sp_thermal_effective_fps(st) != prev_effective ? 1 : 0;
}

SP_THERMAL_QUICK_API int sp_thermal_set_saver_enabled(sp_thermal_state *st, int saver_enabled,
                                                      sp_thermal_level current_level, uint64_t now_ns) {
    if (!st) return 0;
    int enabled = saver_enabled ? 1 : 0;
    int prev_effective = sp_thermal_effective_fps(st);
    if (enabled == st->saver_enabled) return sp_thermal_update(st, current_level, now_ns);
    st->saver_enabled = enabled;
    st->level = sp_thermal_clamp_level(current_level);
    st->cooldown_active = 0;
    st->cooldown_since_ns = 0;
    st->thermal_cap = enabled ? sp_thermal_target_for_level(st->level, 0, st->display_max_hz) : 0;
    return sp_thermal_effective_fps(st) != prev_effective ? 1 : 0;
}

static int sp_thermal_apply_failed_rates(int fps, unsigned int failed_rates) {
    if (fps == 40 && (failed_rates & SP_THERMAL_FAILED_40)) fps = 30;
    return fps;
}

static int sp_thermal_base_effective_fps(const sp_thermal_state *st) {
    if (!st) return 0;
    int u = 0;
    if (sp_thermal_is_automatic_active(st)) {
        // Automatic at 60 presents identically to Unlimited (no pacing unless phone_high_refresh
        // caps at 60); at 40 it presents identically to the 40 fps cap.
        u = st->auto_rate == 40
                ? 40
                : sp_thermal_unlimited_cap(st->display_max_hz, st->is_phone, st->phone_high_refresh);
    } else if (st->user_fps_cap > 0) {
        u = st->user_fps_cap;
    } else {
        u = sp_thermal_unlimited_cap(st->display_max_hz, st->is_phone, st->phone_high_refresh);
    }
    int t = st->saver_enabled ? st->thermal_cap : 0;
    int eff = 0;
    if (u <= 0) eff = t;
    else if (t <= 0) eff = u;
    else eff = u < t ? u : t;
    return sp_thermal_apply_failed_rates(eff, st->failed_rates);
}

SP_THERMAL_API int sp_thermal_is_low_power_capped(const sp_thermal_state *st) {
    if (!st || !st->low_power_mode || !st->is_phone || st->display_max_hz < 120) return 0;
    return sp_thermal_base_effective_fps(st) == 40 ? 1 : 0;
}

SP_THERMAL_API int sp_thermal_effective_fps(const sp_thermal_state *st) {
    int eff = sp_thermal_base_effective_fps(st);
    if (eff == 40 && sp_thermal_is_low_power_capped(st)) return 30;
    return eff;
}

SP_THERMAL_API int sp_thermal_screen_rate(const sp_thermal_state *st) {
    if (!st || !st->is_phone || st->display_max_hz <= 60) return 0;
    return sp_thermal_effective_fps(st) == 40 ? 40 : 0;
}

SP_THERMAL_API int sp_thermal_is_thermal_capped(const sp_thermal_state *st) {
    if (!st || !st->saver_enabled || st->thermal_cap <= 0) return 0;
    if (sp_thermal_is_automatic_active(st))
        return st->auto_rate == 40 ? (st->thermal_cap < 40) : 1;
    return st->user_fps_cap <= 0 || st->thermal_cap < st->user_fps_cap;
}

SP_THERMAL_API int sp_thermal_should_intercept(int has_active_cap, int has_deferred) {
    return (has_active_cap != 0 || has_deferred != 0) ? 1 : 0;
}

SP_THERMAL_API int sp_thermal_update(sp_thermal_state *st, sp_thermal_level new_level, uint64_t now_ns) {
    if (!st) return 0;
    sp_thermal_level prev_level = st->level;
    int prev_effective = sp_thermal_effective_fps(st);
    st->level = sp_thermal_clamp_level(new_level);

    if (!st->saver_enabled) {
        st->thermal_cap = 0;
        st->cooldown_active = 0;
        st->cooldown_since_ns = 0;
        return 0;
    }

    int target = sp_thermal_target_for_level(st->level, st->thermal_cap > 0, st->display_max_hz);
    if (sp_thermal_cap_stricter(target, st->thermal_cap)) {
        // Thermal pressure escalated: step down immediately.
        st->thermal_cap = target;
        st->cooldown_active = 0;
        st->cooldown_since_ns = 0;
    } else if (target == st->thermal_cap) {
        // Returned to the level matching our active cap (e.g. brief fair -> serious spike): cancel step-up wait.
        st->cooldown_active = 0;
        st->cooldown_since_ns = 0;
    } else {
        // Cooler than our active cap: hold through a full cooldown before stepping up.
        // If temperature ticked upward during cooldown (e.g. nominal -> fair), restart the timer.
        if (!st->cooldown_active || st->level > prev_level) {
            st->cooldown_active = 1;
            st->cooldown_since_ns = now_ns;
        }
        if (now_ns >= st->cooldown_since_ns && now_ns - st->cooldown_since_ns >= SP_THERMAL_COOLDOWN_NS) {
            st->thermal_cap = target;
            st->cooldown_active = 0;
            st->cooldown_since_ns = 0;
        }
    }
    return sp_thermal_effective_fps(st) != prev_effective;
}

SP_THERMAL_API double sp_thermal_cadence_step(int effective_fps, int display_max_hz) {
    if (effective_fps <= 0) return 0.0;
    int hz = display_max_hz > 0 ? display_max_hz : 60;
    if (effective_fps <= hz) {
        int refreshes = (hz + effective_fps - 1) / effective_fps;
        return (double)refreshes / (double)hz;
    }
    return 1.0 / (double)effective_fps;
}

SP_THERMAL_API double sp_thermal_present_duration(int effective_fps, int display_max_hz) {
    if (effective_fps <= 0) return 0.0;
    double step_s = sp_thermal_cadence_step(effective_fps, display_max_hz);
    // Subtract a small vsync margin so CoreAnimation hits the intended refresh multiple (e.g. 2/3/4
    // refreshes at 120 Hz for 60/40/30 fps, and 2 refreshes at 60 Hz for 30 fps) instead of missing a
    // vsync by microseconds.
    return step_s - sp_thermal_present_margin(step_s, display_max_hz);
}

SP_THERMAL_API void sp_thermal_reset_timing(sp_thermal_state *st) {
    if (!st) return;
    st->last_presented_s = 0.0;
    memset(st->pending_ids, 0, sizeof st->pending_ids);
    st->pending_count = 0;
    st->pending_overflow = 0;
}

SP_THERMAL_API uint64_t sp_thermal_begin_present(sp_thermal_state *st) {
    if (!st) return 0;
    uint64_t id = (st->next_present_id + 1) & ~SP_THERMAL_OVERFLOW_BIT;
    if (id == 0) id = 1;
    st->next_present_id = id;
    int slotted = 0;
    for (int i = 0; i < SP_THERMAL_PENDING_SLOTS; i++) {
        if (st->pending_ids[i] == 0) {
            st->pending_ids[i] = id;
            slotted = 1;
            break;
        }
    }
    if (!slotted) {
        st->pending_overflow++;
        id |= SP_THERMAL_OVERFLOW_BIT;
    }
    st->pending_count++;
    return id;
}

SP_THERMAL_API void sp_thermal_on_presented(sp_thermal_state *st, uint64_t present_id, double presented_s) {
    if (!st) return;
    if (present_id != 0) {
        if (present_id & SP_THERMAL_OVERFLOW_BIT) {
            if (st->pending_overflow > 0) {
                st->pending_overflow--;
                if (st->pending_count > 0) st->pending_count--;
            }
        } else {
            for (int i = 0; i < SP_THERMAL_PENDING_SLOTS; i++) {
                if (st->pending_ids[i] == present_id) {
                    st->pending_ids[i] = 0;
                    if (st->pending_count > 0) st->pending_count--;
                    break;
                }
            }
        }
    }
    if (!isfinite(presented_s) || presented_s <= 0.0) return;
    if (presented_s > st->last_presented_s) st->last_presented_s = presented_s;
}

SP_THERMAL_API sp_thermal_pace_action sp_thermal_schedule_present(
    sp_thermal_state *st, sp_thermal_present_mode mode, double value_s, double now_s,
    int has_earlier_deferred, int can_track, double *arg_out) {
    if (arg_out) *arg_out = 0.0;
    if (!st) {
        if (arg_out) *arg_out = value_s;
        return mode == SP_THERMAL_PRESENT_AT_TIME ? SP_THERMAL_PACE_PASSTHROUGH_AT_TIME
                                                  : SP_THERMAL_PACE_AFTER_MIN_DURATION;
    }

    int fps = sp_thermal_effective_fps(st);
    if (fps <= 0) {
        sp_thermal_reset_timing(st);
        if (arg_out) *arg_out = (isfinite(value_s) && value_s > 0.0) ? value_s : 0.0;
        return mode == SP_THERMAL_PRESENT_AT_TIME ? SP_THERMAL_PACE_PASSTHROUGH_AT_TIME
                                                  : SP_THERMAL_PACE_AFTER_MIN_DURATION;
    }

    double step_s = sp_thermal_cadence_step(fps, st->display_max_hz);
    double min_dur_s = sp_thermal_present_duration(fps, st->display_max_hz);

    if (has_earlier_deferred && can_track) return SP_THERMAL_PACE_DEFER;

    if (mode == SP_THERMAL_PRESENT_RELATIVE) {
        double dur = min_dur_s;
        if (isfinite(value_s) && value_s > dur) dur = value_s;
        if (arg_out) *arg_out = dur;
        return SP_THERMAL_PACE_AFTER_MIN_DURATION;
    }

    // SP_THERMAL_PRESENT_AT_TIME:
    if (!isfinite(value_s) || value_s <= 0.0 || !isfinite(now_s) || !can_track) {
        if (arg_out) *arg_out = min_dur_s;
        return SP_THERMAL_PACE_AFTER_MIN_DURATION;
    }

    double recent_presented_s = 0.0;
    if (st->last_presented_s > 0.0 && fabs(now_s - st->last_presented_s) < 2.0)
        recent_presented_s = st->last_presented_s;
    double floor_s = recent_presented_s > 0.0 ? recent_presented_s + step_s : 0.0;

    // While earlier drawables are still awaiting hardware presentation, convert immediately to
    // afterMinimumDuration: only when value_s <= max(now_s, recent_presented_s + step_s) (so it can
    // never show early even if every pending predecessor is discarded). Any strictly later future
    // target defers until pending drawables finish so its real deadline and cadence are both exact.
    if (st->pending_count > 0) {
        double earliest_s = floor_s > now_s ? floor_s : now_s;
        if (value_s <= earliest_s) {
            if (arg_out) *arg_out = min_dur_s;
            return SP_THERMAL_PACE_AFTER_MIN_DURATION;
        }
        return SP_THERMAL_PACE_DEFER;
    }

    if (floor_s > 0.0 && value_s < floor_s) {
        if (arg_out) *arg_out = min_dur_s;
        return SP_THERMAL_PACE_AFTER_MIN_DURATION;
    }

    if (arg_out) *arg_out = value_s;
    return SP_THERMAL_PACE_PASSTHROUGH_AT_TIME;
}

SP_THERMAL_API const char *sp_thermal_level_name(sp_thermal_level level) {
    switch (level) {
    case SP_THERMAL_NOMINAL: return "nominal";
    case SP_THERMAL_FAIR: return "fair";
    case SP_THERMAL_SERIOUS: return "SERIOUS";
    case SP_THERMAL_CRITICAL: return "CRITICAL";
    }
    return "?";
}

// ---- Start-of-frame cap pacer and input-to-shown latency stats ----

SP_THERMAL_API sp_thermal_cap_queue_mode sp_thermal_parse_cap_queue_mode(const char *env) {
    if (!env || !*env) return SP_CAP_QUEUE_OFF;
    if (sp_thermal_streq_ci(env, "ab")) return SP_CAP_QUEUE_AB;
    return sp_thermal_parse_env_bool(env) == 1 ? SP_CAP_QUEUE_ON : SP_CAP_QUEUE_OFF;
}

SP_THERMAL_API void sp_thermal_pacer_reset(sp_thermal_pacer_state *p, int keep_disabled) {
    if (!p) return;
    int disabled = keep_disabled ? p->disabled : 0;
    sp_thermal_pacer_disable_reason reason = keep_disabled ? p->disable_reason : SP_PACER_DISABLE_NONE;
    memset(p, 0, sizeof *p);
    p->disabled = disabled;
    p->disable_reason = reason;
}

static int sp_thermal_pacer_trip_disable(sp_thermal_pacer_state *p, sp_thermal_pacer_disable_reason reason) {
    if (!p || p->disabled) return 0;
    p->disabled = 1;
    p->disable_reason = reason;
    return 1;
}

SP_THERMAL_API int sp_thermal_pacer_on_presented(sp_thermal_pacer_state *p,
                                                 double presented_s, double gpu_end_s,
                                                 double input_s, double nd_s,
                                                 double step_s, int display_max_hz,
                                                 int was_held) {
    if (!p || !isfinite(presented_s) || presented_s <= 0.0) return 0;
    p->frames_since_present = 0;

    int is_late = 0;
    double tol = sp_thermal_shown_tolerance(display_max_hz);
    if (p->prev_presented_s > 0.0 && presented_s > p->prev_presented_s) {
        double gap = presented_s - p->prev_presented_s;
        if (step_s > 0.0 && gap > step_s + tol) {
            is_late = 1;
            p->backoff_frames = SP_THERMAL_PACER_BACKOFF_FRAMES;
        }
    }
    if (presented_s > p->prev_presented_s) p->prev_presented_s = presented_s;

    double work = 0.0;
    int work_valid = 0;
    if (isfinite(gpu_end_s) && gpu_end_s > 0.0 && isfinite(input_s) && input_s > 0.0) {
        double blocked = (isfinite(nd_s) && nd_s > 0.0) ? nd_s : 0.0;
        double w = gpu_end_s - input_s - blocked;
        if (w > 0.0 && w < 0.25) {
            work = w;
            work_valid = 1;
            p->work_ring[p->work_idx] = w;
            p->work_idx = (p->work_idx + 1) % SP_THERMAL_PACER_WINDOW;
            if (p->work_count < SP_THERMAL_PACER_WINDOW) p->work_count++;
            if (p->valid_presents < 1000000) p->valid_presents++;
        }
    }

    if (was_held && !p->disabled && step_s > 0.0 && work_valid) {
        double max_overshoot = 0.0;
        for (int i = 0; i < p->overshoot_count; i++) {
            if (p->overshoot_ring[i] > max_overshoot) max_overshoot = p->overshoot_ring[i];
        }
        // Only evaluate held frames whose own work + margin + measured overshoot would have fitted
        // inside step_s; frames too heavy for the step by themselves count neither as good nor bad.
        if (work + SP_THERMAL_PACER_MARGIN_S + max_overshoot <= step_s) {
            p->held_window_total++;
            if (is_late) p->held_window_late++;
            if (p->held_window_total >= SP_THERMAL_PACER_LATE_WINDOW) {
                if (p->held_window_late >= SP_THERMAL_PACER_LATE_THRESHOLD) {
                    p->bad_windows++;
                } else {
                    p->bad_windows = 0;
                }
                p->held_window_total = 0;
                p->held_window_late = 0;
                if (p->bad_windows >= SP_THERMAL_PACER_BAD_WINDOWS_LIMIT)
                    return sp_thermal_pacer_trip_disable(p, SP_PACER_DISABLE_SUSTAINED_LATE);
            }
        }
    }
    return 0;
}

SP_THERMAL_API void sp_thermal_pacer_on_hold(sp_thermal_pacer_state *p, double overshoot_s) {
    if (!p) return;
    p->held_last_frame = 1;
    if (!isfinite(overshoot_s)) return;
    if (overshoot_s < 0.0) overshoot_s = 0.0;
    if (overshoot_s > 0.020) overshoot_s = 0.020;  // clamp stalls (e.g. preemption/debugger) to 20 ms
    p->overshoot_ring[p->overshoot_idx] = overshoot_s;
    p->overshoot_idx = (p->overshoot_idx + 1) % SP_THERMAL_PACER_WINDOW;
    if (p->overshoot_count < SP_THERMAL_PACER_WINDOW) p->overshoot_count++;
}

SP_THERMAL_API int sp_thermal_pacer_on_starvation(sp_thermal_pacer_state *p) {
    if (!p) return 0;
    p->backoff_frames = SP_THERMAL_PACER_BACKOFF_FRAMES;
    p->starvation_count++;
    if (p->starvation_count >= SP_THERMAL_PACER_STARVATION_LIMIT)
        return sp_thermal_pacer_trip_disable(p, SP_PACER_DISABLE_STARVATION);
    return 0;
}

SP_THERMAL_API int sp_thermal_pacer_check_inflight(sp_thermal_pacer_state *p,
                                                   int inflight_drawables, int max_drawables,
                                                   double oldest_token_age_s,
                                                   double now_s, double last_presented_s,
                                                   double step_s) {
    if (!p || p->disabled || step_s <= 0.0) return 0;
    int was_held = p->held_last_frame;
    p->held_last_frame = 0;
    int cap_q = max_drawables > 0 ? max_drawables : 3;
    // Only evaluate while frames are actively presenting (never during a loading screen or pause).
    int actively_presenting = isfinite(now_s) && isfinite(last_presented_s) &&
                              last_presented_s > 0.0 && now_s >= last_presented_s &&
                              (now_s - last_presented_s) <= step_s * 2.0;
    if (!actively_presenting) {
        p->stuck_inflight_frames = 0;
        return 0;
    }
    if (inflight_drawables >= cap_q) {
        // A full queue is only suspicious if a hold should have shortened it. Slow frames (a world loading) stay in the
        // peak work for a whole ring, nothing is held meanwhile, and the queue fills up as it does without the pacer.
        if (was_held) p->stuck_inflight_frames++;
        if (p->stuck_inflight_frames >= SP_THERMAL_PACER_STUCK_INFLIGHT_LIMIT)
            return sp_thermal_pacer_trip_disable(p, SP_PACER_DISABLE_INFLIGHT_STUCK);
    } else {
        p->stuck_inflight_frames = 0;
    }
    double stale_limit = step_s * 15.0;
    if (stale_limit < SP_THERMAL_PACER_STALE_TOKEN_S) stale_limit = SP_THERMAL_PACER_STALE_TOKEN_S;
    if (isfinite(oldest_token_age_s) && oldest_token_age_s > stale_limit)
        return sp_thermal_pacer_trip_disable(p, SP_PACER_DISABLE_INFLIGHT_STUCK);
    return 0;
}

SP_THERMAL_API const char *sp_thermal_pacer_disable_reason_text(sp_thermal_pacer_disable_reason reason) {
    switch (reason) {
    case SP_PACER_DISABLE_STARVATION: return "repeated drawable starvation";
    case SP_PACER_DISABLE_SUSTAINED_LATE: return "sustained late frames while held";
    case SP_PACER_DISABLE_INFLIGHT_STUCK: return "in-flight drawable count stuck";
    case SP_PACER_DISABLE_NONE:
    default: return "unknown";
    }
}

SP_THERMAL_API double sp_thermal_pacer_hold_duration(sp_thermal_pacer_state *p,
                                                     double now_s, double last_presented_s,
                                                     int inflight_drawables, int max_drawables,
                                                     double step_s) {
    if (!p || p->disabled) return 0.0;
    if (step_s <= 0.0 || !isfinite(now_s) || !isfinite(last_presented_s) || last_presented_s <= 0.0)
        return 0.0;
    if (p->valid_presents < 3 || p->work_count <= 0) return 0.0;
    if (p->frames_since_present > 6) return 0.0;
    p->frames_since_present++;

    if (p->backoff_frames > 0) {
        p->backoff_frames--;
        return 0.0;
    }
    // No recent presentation (loading screen, pause, or stalled driver): do not hold.
    if (now_s < last_presented_s || now_s - last_presented_s > step_s * 2.0) return 0.0;

    double max_work = 0.0;
    for (int i = 0; i < p->work_count; i++) {
        if (p->work_ring[i] > max_work) max_work = p->work_ring[i];
    }
    double max_overshoot = 0.0;
    for (int i = 0; i < p->overshoot_count; i++) {
        if (p->overshoot_ring[i] > max_overshoot) max_overshoot = p->overshoot_ring[i];
    }
    int cap_q = max_drawables > 0 ? max_drawables : 3;
    int q = inflight_drawables < 0 ? 0 : (inflight_drawables > cap_q ? cap_q : inflight_drawables);
    double need = max_work + SP_THERMAL_PACER_MARGIN_S + max_overshoot;
    double next_target = last_presented_s + step_s * (double)(q + 1);
    double hold = (next_target - need) - now_s;
    if (hold < 0.0005) return 0.0;
    if (hold > step_s) hold = step_s;
    return hold;
}

SP_THERMAL_API void sp_thermal_latency_record(sp_thermal_latency_stats *s, double latency_ms) {
    if (!s || !isfinite(latency_ms) || latency_ms <= 0.0 || latency_ms > 2000.0) return;
    int idx = s->total_seen;
    s->total_seen++;
    if (s->count < SP_THERMAL_LATENCY_CAP) {
        s->samples_ms[s->count++] = (float)latency_ms;
    } else {
        s->samples_ms[idx % SP_THERMAL_LATENCY_CAP] = (float)latency_ms;
    }
}

SP_THERMAL_API void sp_thermal_latency_record_hold(sp_thermal_latency_stats *s, double hold_ms) {
    if (!s || !isfinite(hold_ms) || hold_ms < 0.0 || hold_ms > 2000.0) return;
    int idx = s->hold_total_seen;
    s->hold_total_seen++;
    if (s->hold_count < SP_THERMAL_LATENCY_CAP) {
        s->holds_ms[s->hold_count++] = (float)hold_ms;
    } else {
        s->holds_ms[idx % SP_THERMAL_LATENCY_CAP] = (float)hold_ms;
    }
}

SP_THERMAL_API double sp_thermal_pacer_max_overshoot(const sp_thermal_pacer_state *p) {
    if (!p) return 0.0;
    double max_o = 0.0;
    for (int i = 0; i < p->overshoot_count; i++) {
        if (p->overshoot_ring[i] > max_o) max_o = p->overshoot_ring[i];
    }
    return max_o;
}

SP_THERMAL_API void sp_thermal_latency_detach(sp_thermal_latency_stats *src,
                                              sp_thermal_latency_stats *out,
                                              int next_was_held) {
    if (!src || !out) return;
    out->count = src->count;
    out->total_seen = src->total_seen;
    out->hold_count = src->hold_count;
    out->hold_total_seen = src->hold_total_seen;
    out->was_held = src->was_held;
    if (src->count > 0)
        memcpy(out->samples_ms, src->samples_ms, (size_t)src->count * sizeof(float));
    if (src->hold_count > 0)
        memcpy(out->holds_ms, src->holds_ms, (size_t)src->hold_count * sizeof(float));
    src->count = 0;
    src->total_seen = 0;
    src->hold_count = 0;
    src->hold_total_seen = 0;
    src->was_held = next_was_held ? 1 : 0;
}

static int sp_thermal_cmp_float(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return (x > y) - (x < y);
}

static double sp_thermal_percentile_sorted(const float *sorted, int n, double p) {
    if (n <= 0) return 0.0;
    double idx = p * (double)(n - 1);
    int lo = (int)floor(idx), hi = (int)ceil(idx);
    return lo == hi ? (double)sorted[lo]
                    : (double)sorted[lo] + ((double)sorted[hi] - (double)sorted[lo]) * (idx - (double)lo);
}

SP_THERMAL_API int sp_thermal_latency_summarize(sp_thermal_latency_stats *snap,
                                                double *median_ms_out, double *p95_ms_out,
                                                double *median_hold_ms_out) {
    if (median_ms_out) *median_ms_out = 0.0;
    if (p95_ms_out) *p95_ms_out = 0.0;
    if (median_hold_ms_out) *median_hold_ms_out = 0.0;
    if (!snap || snap->count <= 0) return 0;
    qsort(snap->samples_ms, (size_t)snap->count, sizeof(float), sp_thermal_cmp_float);
    if (median_ms_out) *median_ms_out = sp_thermal_percentile_sorted(snap->samples_ms, snap->count, 0.50);
    if (p95_ms_out) *p95_ms_out = sp_thermal_percentile_sorted(snap->samples_ms, snap->count, 0.95);
    if (median_hold_ms_out && snap->hold_count > 0) {
        qsort(snap->holds_ms, (size_t)snap->hold_count, sizeof(float), sp_thermal_cmp_float);
        *median_hold_ms_out = sp_thermal_percentile_sorted(snap->holds_ms, snap->hold_count, 0.50);
    }
    return snap->count;
}

// ---- Shown-frame gap buckets (`cap shown:`) and uneven-rhythm fallback ----

SP_THERMAL_API double sp_thermal_shown_tolerance(int display_max_hz) {
    double hz = display_max_hz > 0 ? (double)display_max_hz : 60.0;
    double tol = 0.25 / hz;
    if (tol > 0.0025) tol = 0.0025;
    return tol;
}

SP_THERMAL_API int sp_thermal_next_lower_even_fps(int fps) {
    return fps == 40 ? 30 : 0;
}

SP_THERMAL_API sp_thermal_shown_bucket sp_thermal_classify_shown_gap(double gap_s, double step_s,
                                                                     int display_max_hz) {
    if (!isfinite(gap_s) || gap_s <= 0.0 || gap_s > 0.5 || !isfinite(step_s) || step_s <= 0.0)
        return SP_THERMAL_GAP_NONE;
    double hz = display_max_hz > 0 ? (double)display_max_hz : 60.0;
    double vsync = 1.0 / hz;
    double tol = sp_thermal_shown_tolerance(display_max_hz);
    if (gap_s < step_s - tol) return SP_THERMAL_GAP_EARLY;
    if (gap_s <= step_s + tol) return SP_THERMAL_GAP_ON_TIME;
    if (gap_s <= step_s + vsync + tol) return SP_THERMAL_GAP_ONE_LATE;
    return SP_THERMAL_GAP_LATER;
}

SP_THERMAL_API void sp_thermal_cadence_reset(sp_thermal_cadence_guard *g) {
    if (!g) return;
    unsigned int covers = g->covers;
    double until_s = covers ? g->ignore_until_s : 0.0;
    memset(g, 0, sizeof *g);
    g->covers = covers;
    g->ignore_until_s = until_s;
}

SP_THERMAL_API void sp_thermal_cadence_ignore_for(sp_thermal_cadence_guard *g, double now_s, double duration_s) {
    if (!g || !isfinite(now_s) || !isfinite(duration_s) || duration_s <= 0.0) return;
    double until_s = now_s + duration_s;
    g->prev_presented_s = 0.0;
    g->win_on_time = 0;
    g->win_early = 0;
    g->win_late = 0;
    g->bad_windows = 0;
    g->prev_game_late = 0;
    if (until_s > g->ignore_until_s) g->ignore_until_s = until_s;
}

SP_THERMAL_API void sp_thermal_cadence_cover(sp_thermal_cadence_guard *g, sp_thermal_covers what, int up, double now_s) {
    if (!g || !isfinite(now_s)) return;
    unsigned int was = g->covers;
    g->covers = up ? was | what : was & ~(unsigned int)what;
    if (up) return sp_thermal_cadence_ignore_for(g, now_s, SP_THERMAL_COVER_LONGEST_S);
    if (g->covers || !was) return;  // something else is still over it, or nothing was
    sp_thermal_cadence_reset(g);  // the longer wait it began with
    sp_thermal_cadence_ignore_for(g, now_s, SP_THERMAL_LOW_POWER_GRACE_S);
}

SP_THERMAL_API void sp_thermal_shown_detach(sp_thermal_shown_stats *src, sp_thermal_shown_stats *out) {
    if (!src || !out) return;
    *out = *src;
    memset(src, 0, sizeof *src);
}

static void sp_thermal_fail_rate(sp_thermal_state *st, unsigned int rate, double now_s) {
    double wait_s = st->retry_wait_s * 2.0;
    if (wait_s <= 0.0 || now_s - st->retried_s >= SP_THERMAL_RETRY_HELD_S) wait_s = SP_THERMAL_RETRY_FIRST_S;
    if (wait_s > SP_THERMAL_RETRY_LONGEST_S) wait_s = SP_THERMAL_RETRY_LONGEST_S;
    st->failed_rates |= rate;
    st->retry_wait_s = wait_s;
    st->retry_at_s = now_s + wait_s;
}

SP_THERMAL_API int sp_thermal_retry_failed_rate(sp_thermal_state *st, double now_s) {
    if (!st || !st->failed_rates || !isfinite(now_s) || now_s < st->retry_at_s) return 0;
    int prev_effective = sp_thermal_effective_fps(st);
    st->failed_rates = 0;
    st->retried_s = now_s;
    return sp_thermal_effective_fps(st) != prev_effective ? 1 : 0;
}

SP_THERMAL_API int sp_thermal_cadence_observe(sp_thermal_cadence_guard *g, sp_thermal_state *st,
                                              sp_thermal_shown_stats *shown,
                                              double presented_s, double gpu_end_s,
                                              double margin_s,
                                              int *from_fps_out, int *to_fps_out,
                                              int *on_time_out, int *early_out, int *late_out) {
    if (!g || !st || !isfinite(presented_s) || presented_s <= 0.0) return 0;
    double prev_pt = g->prev_presented_s;
    if (presented_s > g->prev_presented_s) g->prev_presented_s = presented_s;
    if (prev_pt <= 0.0 || presented_s <= prev_pt) return 0;

    int eff = sp_thermal_effective_fps(st);
    if (eff <= 0) return 0;

    double gap_s = presented_s - prev_pt;
    double step_s = sp_thermal_cadence_step(eff, st->display_max_hz);
    sp_thermal_shown_bucket bucket = sp_thermal_classify_shown_gap(gap_s, step_s, st->display_max_hz);
    if (bucket == SP_THERMAL_GAP_NONE) {
        g->prev_game_late = 0;
        return 0;
    }

    if (shown) {
        shown->target_fps = eff;
        switch (bucket) {
        case SP_THERMAL_GAP_ON_TIME: shown->on_time++; break;
        case SP_THERMAL_GAP_EARLY: shown->early++; break;
        case SP_THERMAL_GAP_ONE_LATE: shown->one_late++; break;
        case SP_THERMAL_GAP_LATER: shown->later++; break;
        case SP_THERMAL_GAP_NONE: break;
        }
    }

    int next_fps = sp_thermal_next_lower_even_fps(eff);
    if (next_fps <= 0) {
        g->prev_game_late = 0;
        return 0;
    }

    if (g->ignore_until_s > 0.0) {
        if (presented_s < g->ignore_until_s) {
            g->prev_game_late = 0;
            return 0;
        }
        g->ignore_until_s = 0.0;
    }

    // Only blame a late frame on the display if GPU finished with at least `req_margin` to spare
    // before the target refresh (defaulting to SP_THERMAL_PACER_MARGIN_S = 4.5 ms, plus any measured
    // pacer overshoot). On iOS, DVFS often lets GPU finish 1-3 ms before refresh (~92% busy);
    // those frames and missing GPU timestamps must not trigger a display fallback. Likewise, an
    // early gap immediately after a game-late frame is suppressed.
    double req_margin = (isfinite(margin_s) && margin_s > SP_THERMAL_PACER_MARGIN_S)
                            ? margin_s
                            : SP_THERMAL_PACER_MARGIN_S;
    int this_game_late = 0;
    if (bucket == SP_THERMAL_GAP_ON_TIME) {
        g->win_on_time++;
    } else if (bucket == SP_THERMAL_GAP_EARLY) {
        if (!g->prev_game_late) g->win_early++;
    } else {
        int gpu_finished_early =
            (isfinite(gpu_end_s) && gpu_end_s > 0.0 && gpu_end_s <= prev_pt + step_s - req_margin) ? 1 : 0;
        if (gpu_finished_early) {
            g->win_late++;
        } else {
            this_game_late = 1;
        }
    }
    g->prev_game_late = this_game_late;

    int win_total = g->win_on_time + g->win_early + g->win_late;
    if (win_total < SP_THERMAL_CADENCE_WINDOW) return 0;

    int on_time = g->win_on_time;
    int early = g->win_early;
    int late = g->win_late;
    g->win_on_time = 0;
    g->win_early = 0;
    g->win_late = 0;

    if (on_time < SP_THERMAL_CADENCE_WINDOW / 2) {
        g->bad_windows++;
        if (g->bad_windows >= SP_THERMAL_CADENCE_BAD_WINDOWS) {
            if (eff == 40) sp_thermal_fail_rate(st, SP_THERMAL_FAILED_40, presented_s);
            int resolved = sp_thermal_apply_failed_rates(eff, st->failed_rates);
            g->bad_windows = 0;
            g->prev_game_late = 0;
            if (from_fps_out) *from_fps_out = eff;
            if (to_fps_out) *to_fps_out = resolved;
            if (on_time_out) *on_time_out = on_time;
            if (early_out) *early_out = early;
            if (late_out) *late_out = late;
            return 1;
        }
    } else {
        g->bad_windows = 0;
    }
    return 0;
}

// ---- Automatic 60 <-> 40 fps rate switching (ProMotion iPhones only) ----

static void sp_thermal_auto_clear_windows(sp_thermal_auto_state *a) {
    a->ring_count = 0;
    a->ring_head = 0;
    a->low_active = 0;
    a->low_since_s = 0.0;
}

SP_THERMAL_API void sp_thermal_auto_init(sp_thermal_auto_state *a, double now_s) {
    if (!a) return;
    memset(a, 0, sizeof *a);
    double t = isfinite(now_s) ? now_s : 0.0;
    a->rate = 60;
    a->entered_60_s = t;
    a->grace_until_s = t + SP_THERMAL_AUTO_GRACE_S;
    a->return_wait_s = SP_THERMAL_AUTO_RETURN_FIRST_S;
}

SP_THERMAL_API void sp_thermal_auto_set_paused(sp_thermal_auto_state *a, int paused, double now_s) {
    if (!a) return;
    double t = isfinite(now_s) ? now_s : 0.0;
    if (paused) {
        a->in_pause = 1;
        sp_thermal_auto_clear_windows(a);
    } else if (a->in_pause) {
        a->in_pause = 0;
        double until = t + SP_THERMAL_AUTO_GRACE_S;
        if (until > a->grace_until_s) a->grace_until_s = until;
        sp_thermal_auto_clear_windows(a);
    }
}

SP_THERMAL_API int sp_thermal_auto_observe(sp_thermal_auto_state *a, double now_s, double dt_s,
                                           uint64_t frames, uint64_t late_frames,
                                           uint64_t instructions, int instructions_valid, int paused,
                                           sp_thermal_auto_reason *reason_out,
                                           double *metric_out, double *window_s_out) {
    if (reason_out) *reason_out = SP_THERMAL_AUTO_REASON_NONE;
    if (metric_out) *metric_out = 0.0;
    if (window_s_out) *window_s_out = 0.0;
    if (!a || !isfinite(now_s) || !isfinite(dt_s)) return 0;

    // Treat zero/tiny frame rates (loading screens, stalls, non-positive intervals) as paused.
    int effective_paused = paused || dt_s <= 0.0 || frames == 0 ||
                           ((double)frames / dt_s < SP_THERMAL_AUTO_MIN_FPS);
    if (effective_paused) {
        sp_thermal_auto_set_paused(a, 1, now_s);
        return 0;
    }
    if (a->in_pause) {
        // First clean tick after loading or background: arm the 5 s grace period and skip this
        // boundary sample so partial-stall frames never skew the post-grace window.
        sp_thermal_auto_set_paused(a, 0, now_s);
        return 0;
    }
    if (now_s < a->grace_until_s) {
        sp_thermal_auto_clear_windows(a);
        return 0;
    }

    int instr_ok = (instructions_valid && instructions > 0) ? 1 : 0;
    uint64_t clamped_late = late_frames > frames ? frames : late_frames;

    if (a->rate == 60) {
        // Once 60 has held for a full minute after a return, reset the return backoff to 15 s.
        if (a->returned_to_60 && now_s - a->entered_60_s >= SP_THERMAL_AUTO_HELD_S) {
            a->return_wait_s = SP_THERMAL_AUTO_RETURN_FIRST_S;
            a->returned_to_60 = 0;
        }

        sp_thermal_auto_sample *slot = &a->ring[a->ring_head];
        slot->dt_s = dt_s;
        slot->instructions = instr_ok ? instructions : 0;
        slot->frames = frames;
        slot->late_frames = clamped_late;
        slot->instructions_valid = instr_ok;
        a->ring_head = (a->ring_head + 1) % SP_THERMAL_AUTO_DROP_RING;
        if (a->ring_count < SP_THERMAL_AUTO_DROP_RING) a->ring_count++;

        // Walk backwards across the most recent 5 s of clean samples.
        double total_dt = 0.0, late_dt = 0.0, instr_dt = 0.0, total_instr = 0.0;
        uint64_t total_frames = 0, total_late = 0, instr_frames = 0;
        for (int i = 0; i < a->ring_count; i++) {
            int idx = (a->ring_head - 1 - i + SP_THERMAL_AUTO_DROP_RING) % SP_THERMAL_AUTO_DROP_RING;
            const sp_thermal_auto_sample *s = &a->ring[idx];
            total_dt += s->dt_s;
            total_frames += s->frames;
            total_late += s->late_frames;
            if ((double)s->late_frames > SP_THERMAL_AUTO_LATE_FRAC / 2 * (double)s->frames) late_dt += s->dt_s;
            if (s->instructions_valid) {
                instr_dt += s->dt_s;
                instr_frames += s->frames;
                total_instr += (double)s->instructions;
            }
            if (total_dt >= SP_THERMAL_AUTO_DROP_WINDOW_S - 1e-6) break;
        }
        if (total_dt < SP_THERMAL_AUTO_DROP_WINDOW_S - 1e-6 || total_frames == 0) return 0;

        sp_thermal_auto_reason reason = SP_THERMAL_AUTO_REASON_NONE;
        double metric = 0.0;
        if (instr_dt >= SP_THERMAL_AUTO_DROP_WINDOW_S - 1e-6 && instr_frames > 0) {
            double avg_minstr = (total_instr / (double)instr_frames) / 1e6;
            if (avg_minstr > SP_THERMAL_AUTO_DROP_MINSTR) {
                reason = SP_THERMAL_AUTO_REASON_INSTR_HIGH;
                metric = avg_minstr;
            }
        }
        if (reason == SP_THERMAL_AUTO_REASON_NONE) {
            double late_frac = (double)total_late / (double)total_frames;
            // Late second after second, not in one burst: iOS pulling down the notifications or turning the
            // screen makes a second or so of late frames, which 40 fps does nothing for.
            if (late_frac > SP_THERMAL_AUTO_LATE_FRAC && late_dt > SP_THERMAL_AUTO_LATE_SPREAD * total_dt) {
                reason = SP_THERMAL_AUTO_REASON_LATE_FRAMES;
                metric = late_frac * 100.0;
            }
        }
        if (reason == SP_THERMAL_AUTO_REASON_NONE) return 0;

        // If 60 was left again within 60 s of returning, double the next return wait (up to 5 min).
        if (a->returned_to_60 && now_s - a->entered_60_s < SP_THERMAL_AUTO_HELD_S) {
            double next_wait = a->return_wait_s * 2.0;
            if (next_wait < SP_THERMAL_AUTO_RETURN_FIRST_S) next_wait = SP_THERMAL_AUTO_RETURN_FIRST_S;
            if (next_wait > SP_THERMAL_AUTO_RETURN_MAX_S) next_wait = SP_THERMAL_AUTO_RETURN_MAX_S;
            a->return_wait_s = next_wait;
        } else {
            a->return_wait_s = SP_THERMAL_AUTO_RETURN_FIRST_S;
        }
        a->rate = 40;
        sp_thermal_auto_clear_windows(a);
        if (reason_out) *reason_out = reason;
        if (metric_out) *metric_out = metric;
        if (window_s_out) *window_s_out = total_dt;
        return 1;
    }

    // Currently at 40 fps: return to 60 once instructions stay below 68 M/frame for return_wait_s.
    // Without instruction readings, stay at 40 (only late frames at 60 can decide drops).
    if (!instr_ok) {
        a->low_active = 0;
        a->low_since_s = 0.0;
        return 0;
    }
    double minstr_frame = ((double)instructions / (double)frames) / 1e6;
    if (minstr_frame < SP_THERMAL_AUTO_RETURN_MINSTR) {
        if (!a->low_active) {
            a->low_active = 1;
            a->low_since_s = now_s - dt_s;
        }
        double held_s = now_s - a->low_since_s;
        double need_s = a->return_wait_s > 0.0 ? a->return_wait_s : SP_THERMAL_AUTO_RETURN_FIRST_S;
        if (held_s >= need_s - 1e-6) {
            a->rate = 60;
            a->entered_60_s = now_s;
            a->returned_to_60 = 1;
            sp_thermal_auto_clear_windows(a);
            if (reason_out) *reason_out = SP_THERMAL_AUTO_REASON_INSTR_LOW;
            if (metric_out) *metric_out = minstr_frame;
            if (window_s_out) *window_s_out = held_s;
            return 1;
        }
    } else {
        a->low_active = 0;
        a->low_since_s = 0.0;
    }
    return 0;
}

// Pure C formatting, severity mapping, and preference resolution for the Performance Overlay (sphud.h).
// Compiled into the companion unit tests (apps/companion/project.yml) and #included with SP_HUD_API=static
// in shims/appkit/sphud.m so libspAppKit exports no extra symbols. Zero heap allocations; all numeric
// formatting uses integer arithmetic so client setlocale() calls cannot alter decimal separators.
#include "sphud.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

// Clamp snprintf's return value to the actual bytes written (excluding NUL) and guarantee NUL termination.
static size_t sp_hud_finish_snprintf(char *buf, size_t cap, int n) {
    if (n < 0) {
        buf[0] = '\0';
        return 0;
    }
    if ((size_t)n >= cap) {
        buf[cap - 1] = '\0';
        return cap - 1;
    }
    return (size_t)n;
}

static sp_hud_severity sp_hud_clamp_severity(sp_hud_severity severity) {
    int v = (int)severity;
    if (v < SP_HUD_SEVERITY_NOMINAL) return SP_HUD_SEVERITY_NOMINAL;
    if (v > SP_HUD_SEVERITY_CRITICAL) return SP_HUD_SEVERITY_CRITICAL;
    return (sp_hud_severity)v;
}

SP_HUD_API int sp_hud_resolve_enabled(const char *env, int defaults_on, const char **source_out) {
    int env_on = sp_thermal_parse_env_bool(env);
    if (env_on >= 0) {
        if (source_out) *source_out = "SP_PERF_HUD";
        return env_on;
    }
    if (defaults_on) {
        if (source_out) *source_out = "Settings";
        return 1;
    }
    if (source_out) *source_out = "default";
    return 0;
}

SP_HUD_API sp_hud_severity sp_hud_thermal_severity(sp_thermal_level level) {
    int v = (int)level;
    if (v <= SP_THERMAL_NOMINAL) return SP_HUD_SEVERITY_NOMINAL;
    if (v == SP_THERMAL_FAIR) return SP_HUD_SEVERITY_FAIR;
    if (v == SP_THERMAL_SERIOUS) return SP_HUD_SEVERITY_SERIOUS;
    return SP_HUD_SEVERITY_CRITICAL;
}

SP_HUD_API const char *sp_hud_thermal_label(sp_hud_severity severity) {
    switch (sp_hud_clamp_severity(severity)) {
    case SP_HUD_SEVERITY_NOMINAL: return "Nominal";
    case SP_HUD_SEVERITY_FAIR: return "Fair";
    case SP_HUD_SEVERITY_SERIOUS: return "Serious";
    case SP_HUD_SEVERITY_CRITICAL: return "Critical";
    }
    return "Nominal";
}

SP_HUD_API sp_hud_rgb sp_hud_severity_color(sp_hud_severity severity) {
    // Apple dark-mode system colors for crisp legibility on a dark translucent pill.
    switch (sp_hud_clamp_severity(severity)) {
    case SP_HUD_SEVERITY_NOMINAL: return (sp_hud_rgb){0x30, 0xD1, 0x58};   // systemGreen
    case SP_HUD_SEVERITY_FAIR: return (sp_hud_rgb){0xFF, 0xD6, 0x0A};      // systemYellow
    case SP_HUD_SEVERITY_SERIOUS: return (sp_hud_rgb){0xFF, 0x9F, 0x0A};   // systemOrange
    case SP_HUD_SEVERITY_CRITICAL: return (sp_hud_rgb){0xFF, 0x45, 0x3A};  // systemRed
    }
    return (sp_hud_rgb){0x30, 0xD1, 0x58};
}

SP_HUD_API int sp_hud_compute_fps(uint64_t prev_frames, uint64_t curr_frames,
                                  uint64_t prev_ns, uint64_t curr_ns, double *fps_out) {
    if (fps_out) *fps_out = 0.0;
    if (curr_ns <= prev_ns || curr_frames < prev_frames) return 0;
    uint64_t dt_ns = curr_ns - prev_ns;
    if (dt_ns < SP_HUD_MIN_SAMPLE_NS || dt_ns > SP_HUD_MAX_SAMPLE_NS) return 0;
    if (fps_out) *fps_out = (double)(curr_frames - prev_frames) * 1e9 / (double)dt_ns;
    return 1;
}

SP_HUD_API size_t sp_hud_format_fps(double fps, int valid, char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    if (!valid || !isfinite(fps) || fps < 0.0) {
        return sp_hud_finish_snprintf(buf, cap, snprintf(buf, cap, "-- fps"));
    }
    int rounded = fps >= 999.0 ? 999 : (int)lround(fps);
    return sp_hud_finish_snprintf(buf, cap, snprintf(buf, cap, "%d fps", rounded));
}

SP_HUD_API size_t sp_hud_format_cap(int cap_fps, sp_hud_cap_kind kind, char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    if (cap_fps <= 0 || (kind != SP_HUD_CAP_USER && kind != SP_HUD_CAP_THERMAL)) {
        buf[0] = '\0';
        return 0;
    }
    int clamped = cap_fps > 999 ? 999 : cap_fps;
    if (kind == SP_HUD_CAP_THERMAL) {
        return sp_hud_finish_snprintf(buf, cap, snprintf(buf, cap, "Thermal %d", clamped));
    }
    return sp_hud_finish_snprintf(buf, cap, snprintf(buf, cap, "%d cap", clamped));
}

SP_HUD_API size_t sp_hud_format_memory(uint64_t bytes, char *buf, size_t cap) {
    if (!buf || cap == 0) return 0;
    if (bytes == 0) {
        return sp_hud_finish_snprintf(buf, cap, snprintf(buf, cap, "-- MB"));
    }
    // Overflow-safe binary MiB rounding, consistent with spstats.m (phys_footprint >> 20).
    uint64_t mib = (bytes >> 20) + (((bytes & ((1ULL << 20) - 1)) >= (1ULL << 19)) ? 1ULL : 0ULL);
    if (mib == 0) {
        return sp_hud_finish_snprintf(buf, cap, snprintf(buf, cap, "<1 MB"));
    }
    if (mib < 1024ULL) {
        return sp_hud_finish_snprintf(buf, cap, snprintf(buf, cap, "%llu MB", (unsigned long long)mib));
    }
    // Overflow-safe integer tenths of GiB so formatting never depends on LC_NUMERIC.
    uint64_t gib = bytes >> 30;
    uint64_t rem = bytes & ((1ULL << 30) - 1);
    uint64_t tenths = (rem * 10ULL + (1ULL << 29)) >> 30;
    if (tenths >= 10ULL) {
        gib++;
        tenths -= 10ULL;
    }
    if (gib > 999ULL) {
        gib = 999ULL;
        tenths = 9ULL;
    }
    return sp_hud_finish_snprintf(buf, cap, snprintf(buf, cap, "%llu.%llu GB",
                                                     (unsigned long long)gib, (unsigned long long)tenths));
}

SP_HUD_API void sp_hud_format_summary(const sp_hud_sample *sample, sp_hud_summary *out) {
    if (!out) return;
    memset(out, 0, sizeof *out);

    sp_hud_sample fallback;
    if (!sample) {
        memset(&fallback, 0, sizeof fallback);
        fallback.thermal = SP_THERMAL_NOMINAL;
        sample = &fallback;
    }

    sp_hud_format_fps(sample->fps, sample->fps_valid, out->fps_text, sizeof out->fps_text);
    size_t cap_len = sp_hud_format_cap(sample->cap_fps, sample->cap_kind, out->cap_text, sizeof out->cap_text);
    out->has_cap = cap_len > 0 ? 1 : 0;
    out->cap_kind = out->has_cap ? sample->cap_kind : SP_HUD_CAP_NONE;
    sp_hud_format_memory(sample->memory_bytes, out->mem_text, sizeof out->mem_text);

    out->severity = sp_hud_thermal_severity(sample->thermal);
    out->dot_color = sp_hud_severity_color(out->severity);
    sp_hud_finish_snprintf(out->thermal_text, sizeof out->thermal_text,
                           snprintf(out->thermal_text, sizeof out->thermal_text, "%s",
                                    sp_hud_thermal_label(out->severity)));

    // UTF-8 middle dot (U+00B7) separates fields concisely on one line.
    if (out->has_cap) {
        sp_hud_finish_snprintf(out->pill_text, sizeof out->pill_text,
                               snprintf(out->pill_text, sizeof out->pill_text,
                                        "%s \xC2\xB7 %s \xC2\xB7 %s \xC2\xB7 %s",
                                        out->fps_text, out->cap_text, out->mem_text, out->thermal_text));
    } else {
        sp_hud_finish_snprintf(out->pill_text, sizeof out->pill_text,
                               snprintf(out->pill_text, sizeof out->pill_text,
                                        "%s \xC2\xB7 %s \xC2\xB7 %s",
                                        out->fps_text, out->mem_text, out->thermal_text));
    }
}

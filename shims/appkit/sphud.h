// Formatting, thermal severity mapping, and preference resolution for the opt-in iOS/iPadOS
// Performance Overlay HUD pill. Shared by the AppKit shim (shims/appkit/sphud.m), the launcher's
// Settings sheet (apps/client/spsettings.swift, through spswift.h), and the companion's unit tests
// (apps/companion/Tests/PerfHudTests.swift). Pure C with zero UIKit, Foundation, or Metal
// dependencies and zero heap allocations.
#ifndef SP_HUD_H
#define SP_HUD_H

#include <stddef.h>
#include <stdint.h>

#include "spthermal.h"

#ifndef SP_HUD_API
#define SP_HUD_API extern
#endif

// NSUserDefaults key (device-wide Display setting on iPhone and iPad, alongside sp_fps_cap and sp_thermal_saver).
#define SP_PERF_HUD_KEY "sp_perf_hud"

// Sample interval bounds for sp_hud_compute_fps (100 ms to 10 s): rejects rapid duplicate ticks and
// long suspend/load gaps so the pill never flashes a division spike or a stale averaged rate.
#define SP_HUD_MIN_SAMPLE_NS (100ULL * 1000000ULL)
#define SP_HUD_MAX_SAMPLE_NS (10ULL * 1000000000ULL)

// Fixed buffer capacities (including NUL terminator).
#define SP_HUD_FPS_TEXT_MAX 16      // e.g. "120 fps", "-- fps"
#define SP_HUD_CAP_TEXT_MAX 20      // e.g. "Thermal 30", "30 cap", ""
#define SP_HUD_MEM_TEXT_MAX 16      // e.g. "3.8 GB", "850 MB", "<1 MB", "-- MB"
#define SP_HUD_THERMAL_TEXT_MAX 16  // e.g. "Nominal", "Fair", "Serious", "Critical"
#define SP_HUD_PILL_TEXT_MAX 96     // combined single-line summary

// Active frame-rate cap badge kind.
typedef enum {
    SP_HUD_CAP_NONE = 0,     // uncapped
    SP_HUD_CAP_USER = 1,     // Display > Frame Rate cap (e.g. "30 cap")
    SP_HUD_CAP_THERMAL = 2,  // Thermal Saver step-down below user's setting (e.g. "Thermal 30")
} sp_hud_cap_kind;

// Color-coded thermal indicator severity.
typedef enum {
    SP_HUD_SEVERITY_NOMINAL = 0,   // green
    SP_HUD_SEVERITY_FAIR = 1,      // yellow
    SP_HUD_SEVERITY_SERIOUS = 2,   // orange
    SP_HUD_SEVERITY_CRITICAL = 3,  // red
} sp_hud_severity;

// 8-bit sRGB color for the thermal indicator dot and warning tint.
typedef struct {
    uint8_t r;
    uint8_t g;
    uint8_t b;
} sp_hud_rgb;

// Raw metrics sampled for one ~1 Hz HUD refresh.
typedef struct {
    double fps;                // measured FPS (ignored unless fps_valid != 0)
    int fps_valid;             // 0 before the first valid interval or when presents aren't hooked
    int cap_fps;               // active presentation cap in fps (<= 0 when uncapped)
    sp_hud_cap_kind cap_kind;  // SP_HUD_CAP_NONE, SP_HUD_CAP_USER, or SP_HUD_CAP_THERMAL
    uint64_t memory_bytes;     // task_vm_info.phys_footprint in bytes (0 when unavailable)
    sp_thermal_level thermal;  // current thermal level (clamped defensively to nominal..critical)
} sp_hud_sample;

// Formatted, fixed-buffer HUD snapshot produced with zero heap allocations.
typedef struct {
    char fps_text[SP_HUD_FPS_TEXT_MAX];
    char cap_text[SP_HUD_CAP_TEXT_MAX];
    char mem_text[SP_HUD_MEM_TEXT_MAX];
    char thermal_text[SP_HUD_THERMAL_TEXT_MAX];
    char pill_text[SP_HUD_PILL_TEXT_MAX];
    int has_cap;               // 1 if cap_text is non-empty, else 0
    sp_hud_cap_kind cap_kind;  // normalized cap kind (SP_HUD_CAP_NONE when has_cap == 0)
    sp_hud_severity severity;  // clamped thermal severity
    sp_hud_rgb dot_color;      // sRGB color matching severity
} sp_hud_summary;

// Precedence: dev env override (SP_PERF_HUD) > Settings (NSUserDefaults sp_perf_hud) > default (0, off).
// When source_out is non-NULL, sets *source_out to "SP_PERF_HUD", "Settings", or "default".
SP_HUD_API int sp_hud_resolve_enabled(const char *env, int defaults_on, const char **source_out);

// Maps a thermal level to HUD severity, clamping negative values to Nominal and above-Critical values
// fail-safe to Critical.
SP_HUD_API sp_hud_severity sp_hud_thermal_severity(sp_thermal_level level);

// Display label for a thermal severity ("Nominal", "Fair", "Serious", or "Critical"). Never NULL.
SP_HUD_API const char *sp_hud_thermal_label(sp_hud_severity severity);

// Dark-mode sRGB indicator color for a thermal severity (green, yellow, orange, or red).
SP_HUD_API sp_hud_rgb sp_hud_severity_color(sp_hud_severity severity);

// Computes live FPS over a monotonic sample interval. Returns 1 and writes *fps_out (when non-NULL)
// if curr_frames >= prev_frames and (curr_ns - prev_ns) is within [SP_HUD_MIN_SAMPLE_NS, SP_HUD_MAX_SAMPLE_NS];
// otherwise returns 0 and sets *fps_out = 0.0.
SP_HUD_API int sp_hud_compute_fps(uint64_t prev_frames, uint64_t curr_frames,
                                  uint64_t prev_ns, uint64_t curr_ns, double *fps_out);

// Bounded, always NUL-terminated formatters (no heap allocation, locale-independent). Each returns
// the number of bytes written excluding the NUL terminator (0 when buf == NULL or cap == 0).
SP_HUD_API size_t sp_hud_format_fps(double fps, int valid, char *buf, size_t cap);
SP_HUD_API size_t sp_hud_format_cap(int cap_fps, sp_hud_cap_kind kind, char *buf, size_t cap);
SP_HUD_API size_t sp_hud_format_memory(uint64_t bytes, char *buf, size_t cap);

// Formats a complete HUD summary from `sample` (or safe defaults when sample == NULL) into `out`.
SP_HUD_API void sp_hud_format_summary(const sp_hud_sample *sample, sp_hud_summary *out);

#endif

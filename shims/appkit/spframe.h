// What limits a frame: the arithmetic behind spstats.m's "stats:", "frames:", and "gap:" lines. Pure C, no
// Apple headers, so FrameStatsTests runs the same code on made-up intervals. spframe.m collects the facts.
#ifndef SP_FRAME_H
#define SP_FRAME_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---- GPU time

// A look times every command buffer of this many whole frames in a row. The last SPF_TAIL frames are only
// there for what they ran beside the measured ones: a client has up to three frames in flight.
#define SPF_LOOK_FRAMES 10
#define SPF_TAIL 2

typedef struct {
    double start, end;  // the buffer's GPUStartTime and GPUEndTime, seconds
    uint32_t frame;     // which of the look's frames committed it
    bool present;       // it presents that frame
} spf_interval;

typedef struct {
    double window;  // seconds looked at: from the first frame's end to the last measured one's,
    double busy;    // of those, the ones with at least one buffer on the GPU (never more than window),
    double sum;     // and the buffers' times added up (more than busy when they overlap)
    double span;    // per measured frame, first buffer's start to last buffer's end, added up
    uint32_t frames;
} spf_gpu;

static inline int spf_by_start(const void *a, const void *b) {
    double x = ((const spf_interval *)a)->start, y = ((const spf_interval *)b)->start;
    return (x > y) - (x < y);
}

// Adds one look to *out; false (and nothing added) when it holds too few whole frames. Sorts v.
static inline bool spf_add_look(spf_interval *v, int n, spf_gpu *out) {
    uint32_t frames = 0;
    for (int i = 0; i < n; i++) if (v[i].present && v[i].frame + 1 > frames) frames = v[i].frame + 1;
    if (frames < SPF_TAIL + 2) return false;
    uint32_t last = frames - 1 - SPF_TAIL;
    double from = 0, to = 0;
    for (int i = 0; i < n; i++) {
        if (v[i].present && v[i].frame == 0) from = v[i].end;
        if (v[i].present && v[i].frame == last) to = v[i].end;
    }
    if (from <= 0 || to <= from) return false;
    double span = 0;
    for (uint32_t f = 1; f <= last; f++) {
        double a = 0, b = 0;
        for (int i = 0; i < n; i++) {
            if (v[i].frame != f) continue;
            if (!a || v[i].start < a) a = v[i].start;
            if (v[i].end > b) b = v[i].end;
        }
        span += b - a;
    }
    qsort(v, (size_t)n, sizeof *v, spf_by_start);
    double busy = 0, sum = 0, reached = from;
    for (int i = 0; i < n; i++) {
        double a = v[i].start < from ? from : v[i].start, b = v[i].end > to ? to : v[i].end;
        if (b <= a) continue;
        sum += b - a;
        if (b <= reached) continue;
        busy += b - (a > reached ? a : reached);
        reached = b;
    }
    out->window += to - from, out->busy += busy, out->sum += sum, out->span += span, out->frames += last;
    return true;
}

// ---- pacing

// Gaps between presents: up to 17, 25, 34, and 50 ms, and over.
#define SPF_BUCKETS 5
#define SPF_SLOW_NS 50000000ull
#define SPF_LONG_NS 150000000ull
static inline int spf_bucket(uint64_t gap_ns) {
    return gap_ns <= 17000000 ? 0 : gap_ns <= 25000000 ? 1 : gap_ns <= 34000000 ? 2 : gap_ns <= SPF_SLOW_NS ? 3 : 4;
}

// ---- why a gap was long

typedef enum {
    SPF_AWAY, SPF_MEMORY, SPF_GPU, SPF_MAIN, SPF_PRESENTER, SPF_DRAWABLE, SPF_FILES, SPF_WAITING, SPF_MIXED, SPF_CAUSES
} spf_cause;
static const char *const spf_cause_names[SPF_CAUSES] = {
    "app away", "memory", "gpu busy", "main busy", "presenter busy", "no drawable", "file reads", "main waiting", "mixed"
};

typedef struct {
    double gap, gpu, main_cpu, presenter_cpu, drawable;  // ms; gpu: how far into the gap the frame before kept it busy
    double read_mb, grown_mb;  // since a look at most 100 ms before the gap: disk reads, and the footprint's growth
    bool away, warned;         // a scene or app change, or a memory warning, in the gap
} spf_gap;

// The best guess: whatever was going on for most of the gap, the longest first.
static inline spf_cause spf_why(const spf_gap *g) {
    if (g->away) return SPF_AWAY;
    if (g->warned) return SPF_MEMORY;
    double most = g->gap / 2;
    spf_cause why = SPF_CAUSES;
    if (g->gpu > most) most = g->gpu, why = SPF_GPU;
    if (g->main_cpu > most) most = g->main_cpu, why = SPF_MAIN;
    if (g->presenter_cpu > most) why = SPF_PRESENTER;
    if (why != SPF_CAUSES) return why;
    // Waiting for a drawable while the GPU is busy is the GPU's doing, so this comes after it.
    if (g->drawable >= g->gap / 2) return SPF_DRAWABLE;
    if (g->read_mb >= 1) return SPF_FILES;
    if (g->grown_mb >= 64) return SPF_MEMORY;
    return g->main_cpu < g->gap / 2 && g->presenter_cpu < g->gap / 4 ? SPF_WAITING : SPF_MIXED;
}

// ---- the lines. "?" where nothing measured it: a 0 in the log is a real 0.

typedef struct { char s[16]; } spf_text;
static inline spf_text spf_num(bool measured, double v, int digits) {
    spf_text t = {"?"};
    if (measured) snprintf(t.s, sizeof t.s, "%.*f", digits, v);
    return t;
}

typedef struct {
    bool valid;            // true when ri_energy_nj advanced over a positive window
    double mw;             // average CPU power over the window, mW
    double mj_frame;       // CPU energy per frame, mJ/frame (0 when frames == 0)
    bool fast_valid;       // true when ri_penergy_nj advanced over a positive window
    double fast_mw;        // average fast-core CPU power over the window, mW
    double fast_mj_frame;  // fast-core CPU energy per frame, mJ/frame (0 when frames == 0)
} spf_energy;

// Process CPU energy over a window from two rusage_info_v6 snapshots (ri_energy_nj, ri_penergy_nj).
// Returns valid=false when proc_pid_rusage failed, the window has non-positive length, or a counter
// didn't advance (including going backwards).
static inline spf_energy spf_compute_energy(bool ok, uint64_t prev_nj, uint64_t cur_nj,
                                            uint64_t prev_pnj, uint64_t cur_pnj,
                                            double secs, uint64_t frames) {
    spf_energy e = {0};
    if (!ok || !(secs > 0)) return e;
    uint64_t d_nj = cur_nj > prev_nj ? cur_nj - prev_nj : 0;
    uint64_t d_pnj = cur_pnj > prev_pnj ? cur_pnj - prev_pnj : 0;
    if (d_nj > 0) {
        double mj = (double)d_nj / 1e6;
        e.valid = true;
        e.mw = mj / secs;
        e.mj_frame = frames > 0 ? mj / (double)frames : 0;
    }
    if (d_pnj > 0) {
        double pmj = (double)d_pnj / 1e6;
        e.fast_valid = true;
        e.fast_mw = pmj / secs;
        e.fast_mj_frame = frames > 0 ? pmj / (double)frames : 0;
    }
    return e;
}

typedef struct {
    double secs;
    uint64_t frames, bucket[SPF_BUCKETS], causes[SPF_CAUSES];
    spf_gpu gpu;
    uint32_t looks;
    double drawable_ms, drawable_main_ms, drawable_worst_ms;
    bool cpu_known, presenter_is_main;
    double cpu_ms, fast_ms, runnable_ms, main_ms, presenter_ms;
    double instructions, cycles, fast_instructions, fast_cycles;  // 0: this device doesn't say
    spf_energy energy;
    int main_priority, main_qos;
    uint32_t main_core[16];
} spf_window;

// The stats line's GPU part. Its share is of the time looked at, so it can't pass 100%.
static inline void spf_gpu_text(const spf_window *w, uint64_t buffers, char *out, size_t size) {
    const spf_gpu *g = &w->gpu;
    bool m = g->frames > 0;
    snprintf(out, size, "gpu busy %s%% (%s ms/frame, %llu buffers)", spf_num(m, m ? g->busy / g->window * 100 : 0, 0).s,
             spf_num(m, m ? g->busy * 1e3 / g->frames : 0, 1).s, (unsigned long long)buffers);
}

static inline void spf_append(char *out, size_t size, const char *more) {
    size_t n = strlen(out);
    if (n + 1 < size) snprintf(out + n, size - n, "%s", more);
}

static inline void spf_frames_text(const spf_window *w, char *out, size_t size) {
    const spf_gpu *g = &w->gpu;
    bool m = g->frames > 0, f = w->frames > 0, c = f && w->cpu_known, fast = w->cpu_known && w->cpu_ms > 0;
    double n = f ? (double)w->frames : 1, slow_ms = w->cpu_ms - w->fast_ms;
    double wait = w->runnable_ms > w->cpu_ms ? w->runnable_ms - w->cpu_ms : 0;
    char t[256];
    snprintf(out, size, "frames: <=17 ms %llu, <=25 %llu, <=34 %llu, <=50 %llu, over %llu", (unsigned long long)w->bucket[0],
             (unsigned long long)w->bucket[1], (unsigned long long)w->bucket[2], (unsigned long long)w->bucket[3],
             (unsigned long long)w->bucket[4]);
    snprintf(t, sizeof t, " | gpu span %s ms, overlap %sx (%u looks)", spf_num(m, m ? g->span * 1e3 / g->frames : 0, 1).s,
             spf_num(m && g->busy > 0, g->busy > 0 ? g->sum / g->busy : 0, 1).s, w->looks);
    spf_append(out, size, t);
    snprintf(t, sizeof t, " | nextDrawable %s ms/frame (main %s), longest %.0f", spf_num(f, w->drawable_ms / n, 1).s,
             spf_num(f, w->drawable_main_ms / n, 1).s, w->drawable_worst_ms);
    spf_append(out, size, t);
    snprintf(t, sizeof t, " | cpu ms/frame: main %s, presenter %s, all %s, waiting for a core %s", spf_num(c, w->main_ms / n, 1).s,
             w->presenter_is_main ? "= main" : spf_num(c, w->presenter_ms / n, 1).s, spf_num(c, w->cpu_ms / n, 1).s,
             spf_num(c, wait / n, 1).s);
    spf_append(out, size, t);
    // Which cores the CPU time ran on, their clock, and instructions per cycle: more work shows in the first
    // figure, the same work on slower cores in the others.
    double fc = w->fast_cycles, sc = w->cycles - fc, fi = w->fast_instructions, si = w->instructions - fi;
    bool hot = fast && w->fast_ms > 0 && fc > 0, cool = fast && slow_ms > 0 && sc > 0;
    snprintf(t, sizeof t, " | %s M instructions/frame, %s%% of cpu time on fast cores (%s GHz, %s per cycle), slow %s GHz, %s",
             spf_num(c && w->instructions > 0, w->instructions / 1e6 / n, 1).s,
             spf_num(fast, fast ? w->fast_ms / w->cpu_ms * 100 : 0, 0).s,
             spf_num(hot, hot ? fc / w->fast_ms / 1e6 : 0, 2).s, spf_num(hot, hot ? fi / fc : 0, 1).s,
             spf_num(cool, cool ? sc / slow_ms / 1e6 : 0, 2).s, spf_num(cool, cool ? si / sc : 0, 1).s);
    spf_append(out, size, t);
    snprintf(t, sizeof t, " | main priority %d, qos 0x%x, on cores", w->main_priority, (unsigned)w->main_qos);
    spf_append(out, size, t);
    uint64_t seen = 0;
    for (int i = 0; i < 16; i++) seen += w->main_core[i];
    if (!seen) spf_append(out, size, " ?");
    for (int i = 0; i < 16; i++) {
        if (!w->main_core[i]) continue;
        snprintf(t, sizeof t, " %d:%.0f%%", i, 100.0 * w->main_core[i] / seen);
        spf_append(out, size, t);
    }
    if (w->energy.valid && w->energy.fast_valid) {
        snprintf(t, sizeof t, " | cpu energy %.0f mW (%s mJ/frame), fast %.0f mW (%s mJ/frame)",
                 w->energy.mw, spf_num(f, w->energy.mj_frame, 1).s,
                 w->energy.fast_mw, spf_num(f, w->energy.fast_mj_frame, 1).s);
        spf_append(out, size, t);
    } else if (w->energy.valid) {
        snprintf(t, sizeof t, " | cpu energy %.0f mW (%s mJ/frame)",
                 w->energy.mw, spf_num(f, w->energy.mj_frame, 1).s);
        spf_append(out, size, t);
    } else if (w->energy.fast_valid) {
        snprintf(t, sizeof t, " | cpu energy fast %.0f mW (%s mJ/frame)",
                 w->energy.fast_mw, spf_num(f, w->energy.fast_mj_frame, 1).s);
        spf_append(out, size, t);
    }
    bool any = false;
    for (int i = 0; i < SPF_CAUSES; i++) {
        if (!w->causes[i]) continue;
        snprintf(t, sizeof t, "%s%s %llu", any ? ", " : " | gaps: ", spf_cause_names[i], (unsigned long long)w->causes[i]);
        spf_append(out, size, t);
        any = true;
    }
}

static inline void spf_gap_text(const spf_gap *g, double ago, char *out, size_t size) {
    snprintf(out, size, "gap: %.0f ms, %s | gpu %.0f, main cpu %.0f, presenter cpu %.0f, nextDrawable %.0f ms | read %.1f MB, "
             "footprint %+.0f MB | %.1f s ago", g->gap, spf_cause_names[spf_why(g)], g->gpu, g->main_cpu, g->presenter_cpu,
             g->drawable, g->read_mb, g->grown_mb, ago);
}

#endif

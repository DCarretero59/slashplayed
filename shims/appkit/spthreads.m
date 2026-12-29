// Periodic per-thread CPU, fast-core share, wakeup/context-switch, non-main stack report, and
// optional jittered main-thread sampling:
//   SP_THREAD_REPORT=<seconds> (1: 30, clamped 5..600), off by default.
//   SP_MAIN_SAMPLES=<n> (1: 60, clamped 1..240; requires SP_THREAD_REPORT), off by default.
// #included by spstats.m.
//
// Off, there's one getenv at sp_stats_start: no thread, no semaphore, and no memory allocated.
// On, a utility-QoS thread wakes every interval (sooner if the app leaves active play), diffs
// per-thread CPU time (THREAD_EXTENDED_INFO) and P/E cluster times (PROC_PIDTHREADCOUNTS) plus
// task context switches (TASK_EVENTS_INFO) and wakeups (RUSAGE_INFO_V6), and briefly samples
// the top SPTR_TOP_SAMPLE busiest non-main threads with sp_stack_sample (spstack.h). Threads without a name
// are mostly workqueue threads, so it also says which dispatch queues they were seen on (spqueues.h).
// When SP_MAIN_SAMPLES is also set, it takes n jittered samples of the main thread spread over
// each report interval and appends a compact private summary (running by image, waiting calls,
// top 12 non-client leaves with the first shim frame above each, client leaf count + top 8
// image+offset leaves, and main's fast/slow clock, IPC, instructions/frame, and energy/frame).
//
// Safety rules (same as sphitch.m / spstack.h):
// - Never suspend self or the hitch watcher ("sp hitch"); never suspend main unless
//   SP_MAIN_SAMPLES is on, and never while the hitch watcher is sampling main.
// - Pre-allocate and pre-touch all buffers before any thread_suspend.
// - Between thread_suspend and thread_resume: only Mach kernel calls and pre-touched memory;
//   no malloc, no locks, no dladdr, no logging, no ObjC.
// - Raise self QoS to USER_INTERACTIVE during any sampling call so this thread cannot be
//   preempted by a lower-priority thread while holding a target stopped; restore UTILITY after.
// - Abort sampling immediately if the app leaves active play mid-report, and cap samples in both
//   count and stopped time (per sample and cumulative per report).
// - Stacks go straight to stderr (Documents/spconsole.log), never os_log: private log only.

#include <stdlib.h>
#include "spqueues.h"

extern int proc_pidinfo(int pid, int flavor, uint64_t arg, void *buffer, int buffersize);

enum {
    SPTR_PROC_PIDTHREADCOUNTS = 34,
    SPTR_MAX_THREADS = 256,
    SPTR_LIST_MAX = 16,
    SPTR_TOP_SAMPLE = 3,
    SPTR_SAMPLES = 6,
    SPTR_PRINT_FRAMES = 8,
    SPTR_SYM_CACHE = 512,
    SPTR_TEXT = 24 << 10,
    SPTR_MAIN_DEFAULT_SAMPLES = 60,
    SPTR_MAIN_MAX_SAMPLES = 240,
    SPTR_MAIN_TOP_IMAGES = 16,
    SPTR_MAIN_TOP_WAIT = 8,
    SPTR_MAIN_TOP_LEAVES = 12,
    SPTR_MAIN_TOP_CLIENT = 8,
};

#define SPTR_SAMPLE_EVERY_NS     5000000ull   // 5 ms between non-main sample rounds
#define SPTR_SAMPLE_BUDGET_NS    80000000ull  // 80 ms hard wall-time cap per non-main burst
#define SPTR_STOP_BUDGET_NS      2000000ull   // 2 ms hard cumulative stopped-time cap per non-main burst
#define SPTR_MAIN_SAMPLE_CAP_NS  500000ull    // 500 us hard stopped-time cap per main sample
#define SPTR_MAIN_STOP_BUDGET_NS 5000000ull   // 5000 us (5 ms) hard cumulative stopped-time cap per report

typedef struct {
    uint64_t instructions;
    uint64_t cycles;
    uint64_t user_time_mach;
    uint64_t system_time_mach;
    uint64_t energy_nj;
} sptr_ptcd;

typedef struct {
    uint16_t ptc_len;
    uint16_t ptc_reserved0;
    uint32_t ptc_reserved1;
    sptr_ptcd ptc_counts[2];  // [0]: fast (P) cores, [1]: slow (E) cores
} sptr_ptc;

typedef struct {
    uint64_t tid;
    uint64_t cpu_ns;
    uint64_t fast_mach;
    uint64_t slow_mach;
    BOOL ptc_ok;
} sptr_prev;

typedef struct {
    uint64_t tid;
    uint64_t delta_ns;
    uint64_t fast_delta;
    uint64_t slow_delta;
    BOOL ptc_ok;
    int32_t pri;
    char name[MAXTHREADNAMESIZE];
} sptr_curr;

typedef struct {
    char name[MAXTHREADNAMESIZE];
    int count;
    uint64_t delta_ns;
    uint64_t fast_delta;
    uint64_t slow_delta;
    BOOL ptc_ok;
    int32_t max_pri;
} sptr_group;

typedef struct {
    int n;
    BOOL waiting;
    uint64_t held;
    uintptr_t pcs[SP_STACK_FRAMES];
} sptr_sample;

typedef struct {
    thread_act_t port;
    uint64_t tid;
    uint64_t delta_ns;
    char name[MAXTHREADNAMESIZE];
    int nsamples;
    BOOL dead;
    sptr_sample samples[SPTR_SAMPLES];
} sptr_target;

typedef struct {
    uintptr_t pc;
    char image[64];
    char sym[128];
    char name[192];
    uintptr_t offset;
    BOOL is_client;
    BOOL is_shim;
} sptr_sym;

typedef struct {
    char image[64];
    int count;
} sptr_main_img;

typedef struct {
    char image[64];
    char sym[128];
    char shim_image[64];
    char shim_sym[128];
    uintptr_t offset;
    int count;
} sptr_main_leaf;

typedef struct {
    uintptr_t pc;
    char image[64];
    uintptr_t offset;
    int count;
} sptr_main_client_leaf;

// Allocated and pre-touched inside sptr_watch ONLY when SP_MAIN_SAMPLES is enabled.
typedef struct {
    sptr_sample samples[SPTR_MAIN_MAX_SAMPLES];
    int nsamples;
    int skipped_hitch;
    uint64_t total_held;
    uint64_t worst_held;
    BOOL cap_sample_hit;
    BOOL cap_total_hit;
    uint64_t rng;
    // Scratch aggregation buffers used only during formatting (main running).
    sptr_main_img images[SPTR_MAIN_MAX_SAMPLES];
    sptr_main_leaf leaves[SPTR_MAIN_MAX_SAMPLES];
    sptr_main_leaf waits[SPTR_MAIN_MAX_SAMPLES];
    sptr_main_client_leaf client_leaves[SPTR_MAIN_MAX_SAMPLES];
    uint64_t held_sorted[SPTR_MAIN_MAX_SAMPLES];
} sptr_main_state;

// Allocated once inside sptr_watch when SP_THREAD_REPORT is enabled; never allocated when off.
typedef struct {
    uint8_t page[SP_STACK_PAGE] __attribute__((aligned(16)));
    sptr_prev prev[SPTR_MAX_THREADS];
    int nprev;
    sptr_prev next_prev[SPTR_MAX_THREADS];
    sptr_curr curr[SPTR_MAX_THREADS];
    sptr_group groups[SPTR_MAX_THREADS];
    sptr_target targets[SPTR_TOP_SAMPLE];
    sptr_sym syms[SPTR_SYM_CACHE];
    int nsyms;
    char text[SPTR_TEXT];
    uint64_t last_frames;
    uint64_t last_ns;
    uint64_t last_csw;
    BOOL csw_known;
    uint64_t last_int_wkup;
    uint64_t last_idle_wkup;
    BOOL wkup_known;
    sptr_ptcd prev_main_ptc[2];
    BOOL prev_main_ptc_ok;
    sptr_ptcd main_ptc_delta[2];
    BOOL main_ptc_delta_ok;
    spqu_survey queues;
} sptr_state;

static double sptr_interval_s;           // 0: off
static int sptr_main_samples;            // 0: off
static double sptr_second = 1e9;         // tests shorten this
static uint64_t sptr_min_sample_ns = 0;  // 0: auto (0.5% of a core over the interval)
static uint64_t sptr_main_sample_cap_ns = SPTR_MAIN_SAMPLE_CAP_NS;
static uint64_t sptr_main_stop_budget_ns = SPTR_MAIN_STOP_BUDGET_NS;
static const char *sptr_test_client_image;  // test override; NULL in production
static const char *sptr_test_shim_image;    // test override; NULL in production
static dispatch_semaphore_t sptr_wake;   // NULL when off
static void (*sptr_mid_hook)(void);      // test hook called mid-sampling; NULL in production
static void (*sptr_main_mid_hook)(int nsamples);  // test hook called after each main sample

static void sptr_wake_signal(void) {
    if (sptr_wake) dispatch_semaphore_signal(sptr_wake);
}

// Interval in seconds from the env var; 0 for off. "1" selects the 30 s default.
static double sptr_parse(const char *v) {
    double s = v ? atof(v) : 0;
    if (!(s > 0)) return 0;
    return s == 1 ? 30 : s < 5 ? 5 : s > 600 ? 600 : s;
}

// Main-thread samples per report from SP_MAIN_SAMPLES; 0 for off. "1" selects the 60 default.
static int sptr_parse_main_samples(const char *v) {
    if (!v || !*v) return 0;
    char *end = NULL;
    long n = strtol(v, &end, 10);
    if (end == v || n <= 0) return 0;
    if (n == 1) return SPTR_MAIN_DEFAULT_SAMPLES;
    return n > SPTR_MAIN_MAX_SAMPLES ? SPTR_MAIN_MAX_SAMPLES : (int)n;
}

static BOOL sptr_away(uint64_t since) {
    if (!sp_NSApp || sp_gpu_is_paused()) return YES;
    if ((atomic_load_explicit(&sp_stats_mode, memory_order_acquire) & 3) != SP_MODE_ACTIVE) return YES;
    return since && atomic_load_explicit(&sp_frame_away_ns, memory_order_relaxed) >= since;
}

// Sleeps for `seconds` (scaled by sptr_second), waking early if mode changes.
static BOOL sptr_rest(uint32_t mode, double seconds) {
    dispatch_time_t end = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * sptr_second));
    for (;;) {
        if (atomic_load_explicit(&sp_stats_mode, memory_order_acquire) != mode) return YES;
        if (dispatch_semaphore_wait(sptr_wake, end))
            return atomic_load_explicit(&sp_stats_mode, memory_order_acquire) != mode;
    }
}

typedef struct { char *s; size_t n, size; } sptr_text;

__attribute__((format(printf, 2, 3))) static void sptr_add(sptr_text *t, const char *fmt, ...) {
    if (t->n + 1 >= t->size) return;
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(t->s + t->n, t->size - t->n, fmt, ap);
    va_end(ap);
    if (n > 0) t->n = MIN(t->n + (size_t)n, t->size - 1);
}

static const sptr_sym *sptr_pc_lookup(sptr_state *st, uintptr_t pc) {
    for (int i = 0; i < st->nsyms; i++) {
        if (st->syms[i].pc == pc) return &st->syms[i];
    }
    int slot = st->nsyms < SPTR_SYM_CACHE ? st->nsyms++ : (int)(pc % SPTR_SYM_CACHE);
    sptr_sym *e = &st->syms[slot];
    e->pc = pc;
    Dl_info info;
    if (!sp_frame_dladdr((void *)pc, &info) || !info.dli_fname) {
        snprintf(e->image, sizeof e->image, "?");
        snprintf(e->sym, sizeof e->sym, "?");
        e->offset = 0;
        e->is_client = NO;
        e->is_shim = NO;
        snprintf(e->name, sizeof e->name, "0x%lx", (unsigned long)pc);
        return e;
    }
    const char *slash = strrchr(info.dli_fname, '/');
    const char *base = slash ? slash + 1 : info.dli_fname;
    snprintf(e->image, sizeof e->image, "%s", base);
    snprintf(e->sym, sizeof e->sym, "%s", info.dli_sname ?: "?");
    e->offset = pc - (uintptr_t)info.dli_fbase;
    e->is_client = (strncmp(base, "wow-", 4) == 0) ||
                   (sptr_test_client_image && strcmp(base, sptr_test_client_image) == 0);
    e->is_shim = (strncmp(base, "libsp", 5) == 0) ||
                 (sptr_test_shim_image && strcmp(base, sptr_test_shim_image) == 0);
    snprintf(e->name, sizeof e->name, "%s+0x%lx (%s)", e->image, (unsigned long)e->offset, e->sym);
    return e;
}

static const char *sptr_sym_lookup(sptr_state *st, uintptr_t pc) {
    return sptr_pc_lookup(st, pc)->name;
}

static BOOL sptr_sample_equal(const sptr_sample *a, const sptr_sample *b) {
    if (a->waiting != b->waiting) return NO;
    int na = MIN(a->n, SPTR_PRINT_FRAMES), nb = MIN(b->n, SPTR_PRINT_FRAMES);
    if (na != nb) return NO;
    if (na > 0 && a->pcs[0] != b->pcs[0]) return NO;
    for (int i = 2; i < na; i++) {
        if (a->pcs[i] != b->pcs[i]) return NO;
    }
    return YES;
}

static void sptr_format_target(sptr_state *st, sptr_text *t, const sptr_target *tg) {
    if (!tg->nsamples) return;
    int waiting = 0;
    for (int i = 0; i < tg->nsamples; i++) waiting += tg->samples[i].waiting;
    sptr_add(t, "\n  samples: %s (%d sample%s, %d waiting)",
             tg->name, tg->nsamples, tg->nsamples == 1 ? "" : "s", waiting);

    int kind[SPTR_SAMPLES], count[SPTR_SAMPLES] = {0}, order[SPTR_SAMPLES], kinds = 0;
    for (int i = 0; i < tg->nsamples; i++) {
        int k = 0;
        while (k < i && !sptr_sample_equal(&tg->samples[k], &tg->samples[i])) k++;
        kind[i] = k;
        if (!count[k]++) order[kinds++] = k;
    }
    for (int i = 1; i < kinds; i++) {
        for (int j = i; j > 0 && count[order[j]] > count[order[j - 1]]; j--) {
            int o = order[j];
            order[j] = order[j - 1];
            order[j - 1] = o;
        }
    }
    for (int i = 0; i < kinds; i++) {
        const sptr_sample *s = &tg->samples[order[i]];
        sptr_add(t, "\n    %dx %s:", count[order[i]], s->waiting ? "waiting" : "running");
        int lim = MIN(s->n, SPTR_PRINT_FRAMES);
        if (lim > 0) {
            sptr_add(t, "\n      0 %s", sptr_sym_lookup(st, s->pcs[0]));
            if (s->n < 3 || s->pcs[1] != s->pcs[2]) {
                sptr_add(t, " < %s", sptr_sym_lookup(st, s->pcs[1]));
            }
        }
        for (int f = 2; f < lim; f++) {
            sptr_add(t, "\n      %d %s", f - 1, sptr_sym_lookup(st, s->pcs[f]));
        }
    }
}

static uint64_t sptr_diff_u64(uint64_t cur, uint64_t prev) {
    return cur >= prev ? cur - prev : 0;
}

static void sptr_format_main_clock(const sptr_state *st, sptr_text *t, uint64_t frames) {
    if (!st->main_ptc_delta_ok) return;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    double to_ms = (double)tb.numer / tb.denom / 1e6;
    const sptr_ptcd *f = &st->main_ptc_delta[0];
    const sptr_ptcd *s = &st->main_ptc_delta[1];
    double fast_ms = (double)(f->user_time_mach + f->system_time_mach) * to_ms;
    double slow_ms = (double)(s->user_time_mach + s->system_time_mach) * to_ms;
    double tot_ms = fast_ms + slow_ms;
    bool f_hot = fast_ms > 0 && f->cycles > 0;
    bool s_hot = slow_ms > 0 && s->cycles > 0;
    uint64_t tot_instr = f->instructions + s->instructions;
    uint64_t tot_energy = f->energy_nj + s->energy_nj;

    sptr_add(t, "\n  main: fast %s GHz, %s per cycle (%.0f%%), slow %s GHz, %s per cycle (%.0f%%)",
             spf_num(f_hot, f_hot ? (double)f->cycles / fast_ms / 1e6 : 0, 2).s,
             spf_num(f_hot, f_hot ? (double)f->instructions / (double)f->cycles : 0, 1).s,
             tot_ms > 0 ? 100.0 * fast_ms / tot_ms : 0.0,
             spf_num(s_hot, s_hot ? (double)s->cycles / slow_ms / 1e6 : 0, 2).s,
             spf_num(s_hot, s_hot ? (double)s->instructions / (double)s->cycles : 0, 1).s,
             tot_ms > 0 ? 100.0 * slow_ms / tot_ms : 0.0);
    if (frames > 0 && tot_instr > 0) {
        sptr_add(t, ", %.1f M instructions/frame", (double)tot_instr / 1e6 / (double)frames);
    } else if (tot_instr > 0) {
        sptr_add(t, ", %.1f M instructions", (double)tot_instr / 1e6);
    }
    if (tot_energy > 0) {
        if (frames > 0) {
            sptr_add(t, ", %.1f mJ/frame", (double)tot_energy / 1e6 / (double)frames);
        } else {
            sptr_add(t, ", %.1f mJ", (double)tot_energy / 1e6);
        }
    }
}

static void sptr_format_main_summary(sptr_state *st, sptr_main_state *mst, sptr_text *t) {
    if (!mst) return;
    int n = mst->nsamples;
    int running = 0, waiting = 0;
    for (int i = 0; i < n; i++) {
        if (mst->samples[i].waiting) waiting++;
        else running++;
        mst->held_sorted[i] = mst->samples[i].held;
    }
    // Insertion sort held times for median.
    for (int i = 1; i < n; i++) {
        uint64_t key = mst->held_sorted[i];
        int j = i - 1;
        while (j >= 0 && mst->held_sorted[j] > key) {
            mst->held_sorted[j + 1] = mst->held_sorted[j];
            j--;
        }
        mst->held_sorted[j + 1] = key;
    }
    uint64_t med_held = n > 0 ? mst->held_sorted[n / 2] : 0;

    sptr_add(t, "\n  main samples: %d (%d running, %d waiting) | stopped %.0f us median, %.0f us max, %.0f us total (cap %llu us/sample, %llu us/report)",
             n, running, waiting, med_held / 1e3, mst->worst_held / 1e3, mst->total_held / 1e3,
             (unsigned long long)(sptr_main_sample_cap_ns / 1000ull),
             (unsigned long long)(sptr_main_stop_budget_ns / 1000ull));
    if (mst->skipped_hitch > 0) sptr_add(t, ", %d skipped (hitch)", mst->skipped_hitch);
    if (mst->cap_sample_hit) sptr_add(t, " [sample cap hit]");
    if (mst->cap_total_hit) sptr_add(t, " [report cap hit]");
    if (n == 0) return;

    int nimg = 0, nwait = 0, nleaf = 0, nclient = 0, client_running = 0;
    for (int i = 0; i < n; i++) {
        const sptr_sample *s = &mst->samples[i];
        if (s->n <= 0) continue;
        // Copy leaf info out of the cache before looking up caller frames (which may evict slots).
        sptr_sym leaf = *sptr_pc_lookup(st, s->pcs[0]);

        if (s->waiting) {
            const char *wimg = leaf.is_client ? "client" : leaf.image;
            const char *wsym = leaf.is_client ? "?" : leaf.sym;
            uintptr_t woff = (strcmp(wsym, "?") == 0) ? leaf.offset : 0;
            int k = -1;
            for (int j = 0; j < nwait; j++) {
                if (strcmp(mst->waits[j].image, wimg) == 0 &&
                    strcmp(mst->waits[j].sym, wsym) == 0 &&
                    mst->waits[j].offset == woff) { k = j; break; }
            }
            if (k < 0 && nwait < SPTR_MAIN_MAX_SAMPLES) {
                k = nwait++;
                memset(&mst->waits[k], 0, sizeof mst->waits[k]);
                snprintf(mst->waits[k].image, sizeof mst->waits[k].image, "%s", wimg);
                snprintf(mst->waits[k].sym, sizeof mst->waits[k].sym, "%s", wsym);
                mst->waits[k].offset = woff;
            }
            if (k >= 0) mst->waits[k].count++;
            continue;
        }

        // Running sample: aggregate by image.
        const char *img_label = leaf.is_client ? "client" : leaf.image;
        int ik = -1;
        for (int j = 0; j < nimg; j++) {
            if (strcmp(mst->images[j].image, img_label) == 0) { ik = j; break; }
        }
        if (ik < 0 && nimg < SPTR_MAIN_MAX_SAMPLES) {
            ik = nimg++;
            snprintf(mst->images[ik].image, sizeof mst->images[ik].image, "%s", img_label);
            mst->images[ik].count = 0;
        }
        if (ik >= 0) mst->images[ik].count++;

        if (leaf.is_client) {
            client_running++;
            int ck = -1;
            for (int j = 0; j < nclient; j++) {
                if (mst->client_leaves[j].pc == s->pcs[0]) { ck = j; break; }
            }
            if (ck < 0 && nclient < SPTR_MAIN_MAX_SAMPLES) {
                ck = nclient++;
                mst->client_leaves[ck].pc = s->pcs[0];
                snprintf(mst->client_leaves[ck].image, sizeof mst->client_leaves[ck].image, "%s", leaf.image);
                mst->client_leaves[ck].offset = leaf.offset;
                mst->client_leaves[ck].count = 0;
            }
            if (ck >= 0) mst->client_leaves[ck].count++;
        } else {
            // Non-client running leaf: find the first frame of our shims above it (unless the leaf itself is a shim).
            char simg[64] = {0}, ssym[128] = {0};
            if (!leaf.is_shim) {
                for (int f = 1; f < s->n; f++) {
                    if (f == 2 && s->pcs[1] == s->pcs[2]) continue;
                    const sptr_sym *caller = sptr_pc_lookup(st, s->pcs[f]);
                    if (caller->is_shim) {
                        snprintf(simg, sizeof simg, "%s", caller->image);
                        snprintf(ssym, sizeof ssym, "%s", caller->sym);
                        break;
                    }
                }
            }
            uintptr_t loff = (strcmp(leaf.sym, "?") == 0) ? leaf.offset : 0;
            int lk = -1;
            for (int j = 0; j < nleaf; j++) {
                if (strcmp(mst->leaves[j].image, leaf.image) == 0 &&
                    strcmp(mst->leaves[j].sym, leaf.sym) == 0 &&
                    mst->leaves[j].offset == loff &&
                    strcmp(mst->leaves[j].shim_image, simg) == 0 &&
                    strcmp(mst->leaves[j].shim_sym, ssym) == 0) { lk = j; break; }
            }
            if (lk < 0 && nleaf < SPTR_MAIN_MAX_SAMPLES) {
                lk = nleaf++;
                memset(&mst->leaves[lk], 0, sizeof mst->leaves[lk]);
                snprintf(mst->leaves[lk].image, sizeof mst->leaves[lk].image, "%s", leaf.image);
                snprintf(mst->leaves[lk].sym, sizeof mst->leaves[lk].sym, "%s", leaf.sym);
                snprintf(mst->leaves[lk].shim_image, sizeof mst->leaves[lk].shim_image, "%s", simg);
                snprintf(mst->leaves[lk].shim_sym, sizeof mst->leaves[lk].shim_sym, "%s", ssym);
                mst->leaves[lk].offset = loff;
            }
            if (lk >= 0) mst->leaves[lk].count++;
        }
    }

    // Sort and print running by image.
    for (int i = 1; i < nimg; i++) {
        sptr_main_img key = mst->images[i];
        int j = i - 1;
        while (j >= 0 && mst->images[j].count < key.count) { mst->images[j + 1] = mst->images[j]; j--; }
        mst->images[j + 1] = key;
    }
    if (running > 0) {
        sptr_add(t, "\n  main running by image (%d):", running);
        int lim = MIN(nimg, SPTR_MAIN_TOP_IMAGES);
        int other = 0;
        for (int i = 0; i < nimg; i++) {
            if (i < lim) {
                sptr_add(t, "%s %s %d (%.0f%%)", i ? "," : "", mst->images[i].image,
                         mst->images[i].count, 100.0 * mst->images[i].count / (double)running);
            } else {
                other += mst->images[i].count;
            }
        }
        if (other > 0) sptr_add(t, ", other %d", other);
    }

    // Sort and print waiting calls.
    for (int i = 1; i < nwait; i++) {
        sptr_main_leaf key = mst->waits[i];
        int j = i - 1;
        while (j >= 0 && mst->waits[j].count < key.count) { mst->waits[j + 1] = mst->waits[j]; j--; }
        mst->waits[j + 1] = key;
    }
    if (waiting > 0) {
        sptr_add(t, "\n  main waiting (%d):", waiting);
        int lim = MIN(nwait, SPTR_MAIN_TOP_WAIT);
        int other = 0;
        for (int i = 0; i < nwait; i++) {
            if (i < lim) {
                if (strcmp(mst->waits[i].sym, "?") != 0) {
                    sptr_add(t, "%s %s (%s) %d", i ? "," : "", mst->waits[i].sym, mst->waits[i].image, mst->waits[i].count);
                } else {
                    sptr_add(t, "%s %s+0x%lx %d", i ? "," : "", mst->waits[i].image, (unsigned long)mst->waits[i].offset, mst->waits[i].count);
                }
            } else {
                other += mst->waits[i].count;
            }
        }
        if (other > 0) sptr_add(t, ", other %d", other);
    }

    // Sort and print top 12 non-client running leaves (with first shim frame above each when present).
    for (int i = 1; i < nleaf; i++) {
        sptr_main_leaf key = mst->leaves[i];
        int j = i - 1;
        while (j >= 0 && mst->leaves[j].count < key.count) { mst->leaves[j + 1] = mst->leaves[j]; j--; }
        mst->leaves[j + 1] = key;
    }
    if (nleaf > 0) {
        sptr_add(t, "\n  main non-client leaves (running, top %d):", SPTR_MAIN_TOP_LEAVES);
        int lim = MIN(nleaf, SPTR_MAIN_TOP_LEAVES);
        for (int i = 0; i < lim; i++) {
            const sptr_main_leaf *l = &mst->leaves[i];
            if (strcmp(l->sym, "?") != 0) {
                sptr_add(t, "\n    %3dx %s (%s)", l->count, l->image, l->sym);
            } else {
                sptr_add(t, "\n    %3dx %s+0x%lx (?)", l->count, l->image, (unsigned long)l->offset);
            }
            if (l->shim_image[0]) {
                sptr_add(t, " via %s (%s)", l->shim_image, l->shim_sym);
            }
        }
    }

    // Sort and print client running count + top 8 image+offset leaves.
    for (int i = 1; i < nclient; i++) {
        sptr_main_client_leaf key = mst->client_leaves[i];
        int j = i - 1;
        while (j >= 0 && mst->client_leaves[j].count < key.count) { mst->client_leaves[j + 1] = mst->client_leaves[j]; j--; }
        mst->client_leaves[j + 1] = key;
    }
    if (client_running > 0) {
        sptr_add(t, "\n  main client: %d running (top %d leaves):", client_running, SPTR_MAIN_TOP_CLIENT);
        int lim = MIN(nclient, SPTR_MAIN_TOP_CLIENT);
        for (int i = 0; i < lim; i++) {
            const sptr_main_client_leaf *c = &mst->client_leaves[i];
            sptr_add(t, "\n    %3dx %s+0x%lx", c->count, c->image, (unsigned long)c->offset);
        }
    }
}

// The unnamed threads' time by queue. The counts are there so several reports can be added up: a burst alone
// has few of them. `group_ns` is what those threads used over the whole interval.
static void sptr_format_queues(const spqu_survey *q, sptr_text *t, uint64_t group_ns, uint64_t frames) {
    if (!q->looks) return;
    sptr_add(t, "\n  queues of the unnamed threads: %d running in %d looks over %.0f ms (%.1f ms cpu)",
             q->seen, q->looks, q->took_ns / 1e6, q->cpu_ns / 1e6);
    for (int i = 0; i < q->nrows; i++) {
        const spqu_row *r = &q->rows[i];
        double share = (double)r->seen / q->seen;
        sptr_add(t, "\n    %4dx %3.0f%%", r->seen, 100 * share);
        if (frames) sptr_add(t, " ~%.2f ms/f", share * group_ns / 1e6 / (double)frames);
        if (r->lo == r->hi) sptr_add(t, " pri %d %s", r->hi, r->label);
        else sptr_add(t, " pri %d-%d %s", r->lo, r->hi, r->label);
    }
}

static void sptr_say(sptr_text *t) {
    if (t->n + 2 > t->size) memcpy(t->s + t->size - 8, " (cut)", 7), t->n = t->size - 2;
    t->s[t->n++] = '\n';
    t->s[t->n] = 0;
    fputs(t->s, stderr);
}

// Reads current thread and task counters into st->next_prev / st->curr.
// If `emit` is NO, only establishes the baseline (no target ports kept, no report emitted).
static void sptr_take_snapshot(sptr_state *st, double secs, uint64_t self_tid, uint64_t main_tid,
                               BOOL emit, unsigned *out_total_threads, int *out_ncurr,
                               int *out_ntargets, uint64_t *out_csw_delta, BOOL *out_csw_ok,
                               uint64_t *out_int_delta, uint64_t *out_idle_delta, BOOL *out_wkup_ok) {
    int pid = getpid();

    task_events_info_data_t ev;
    mach_msg_type_number_t ce = TASK_EVENTS_INFO_COUNT;
    BOOL csw_ok = task_info(mach_task_self(), TASK_EVENTS_INFO, (task_info_t)&ev, &ce) == KERN_SUCCESS;
    uint64_t csw_now = csw_ok ? (uint64_t)(uint32_t)ev.csw : 0;
    *out_csw_ok = csw_ok && st->csw_known;
    *out_csw_delta = *out_csw_ok ? (uint32_t)(csw_now - st->last_csw) : 0;
    if (csw_ok) { st->last_csw = csw_now; st->csw_known = YES; }

    struct rusage_info_v6 ru;
    memset(&ru, 0, sizeof ru);
    BOOL wkup_ok = proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)&ru) == 0;
    *out_wkup_ok = wkup_ok && st->wkup_known;
    *out_int_delta = (*out_wkup_ok && ru.ri_interrupt_wkups >= st->last_int_wkup)
                         ? ru.ri_interrupt_wkups - st->last_int_wkup : 0;
    *out_idle_delta = (*out_wkup_ok && ru.ri_pkg_idle_wkups >= st->last_idle_wkup)
                          ? ru.ri_pkg_idle_wkups - st->last_idle_wkup : 0;
    if (wkup_ok) {
        st->last_int_wkup = ru.ri_interrupt_wkups;
        st->last_idle_wkup = ru.ri_pkg_idle_wkups;
        st->wkup_known = YES;
    }

    thread_act_array_t threads = NULL;
    mach_msg_type_number_t n = 0;
    if (task_threads(mach_task_self(), &threads, &n) != KERN_SUCCESS) {
        *out_total_threads = 0;
        *out_ncurr = 0;
        *out_ntargets = 0;
        return;
    }
    *out_total_threads = n;

    void *presenter = atomic_load_explicit(&sp_frame_presenter, memory_order_relaxed);
    // Minimum CPU in the interval to justify stack-sampling a thread: 0.5% of a core (or test override).
    uint64_t min_ns = sptr_min_sample_ns ? sptr_min_sample_ns
                                         : (uint64_t)(secs * 5000000.0);  // 0.5% of secs in ns

    int nnext = 0, ncurr = 0, ntargets = 0;
    for (int k = 0; k < SPTR_TOP_SAMPLE; k++) {
        st->targets[k].port = MACH_PORT_NULL;
        st->targets[k].delta_ns = 0;
        st->targets[k].nsamples = 0;
        st->targets[k].dead = NO;
    }

    for (mach_msg_type_number_t i = 0; i < n; i++) {
        thread_act_t port = threads[i];
        thread_identifier_info_data_t ident;
        thread_extended_info_data_t x;
        mach_msg_type_number_t ci = THREAD_IDENTIFIER_INFO_COUNT;
        mach_msg_type_number_t cx = THREAD_EXTENDED_INFO_COUNT;

        if (nnext < SPTR_MAX_THREADS &&
            thread_info(port, THREAD_IDENTIFIER_INFO, (thread_info_t)&ident, &ci) == KERN_SUCCESS &&
            thread_info(port, THREAD_EXTENDED_INFO, (thread_info_t)&x, &cx) == KERN_SUCCESS) {
            uint64_t cpu_ns = x.pth_user_time + x.pth_system_time;
            uint64_t prev_cpu = 0, prev_fast = 0, prev_slow = 0;
            BOOL prev_ptc = NO;
            int found_prev = 0;
            for (int k = 0; k < st->nprev; k++) {
                if (st->prev[k].tid == ident.thread_id) {
                    prev_cpu = st->prev[k].cpu_ns;
                    prev_fast = st->prev[k].fast_mach;
                    prev_slow = st->prev[k].slow_mach;
                    prev_ptc = st->prev[k].ptc_ok;
                    found_prev = 1;
                    break;
                }
            }
            uint64_t delta_ns = (!emit || !found_prev) ? cpu_ns : (cpu_ns >= prev_cpu ? cpu_ns - prev_cpu : 0);

            // proc_pidinfo(PROC_PIDTHREADCOUNTS) walks the task's threads by tid in the kernel (O(N)),
            // so only query threads that used >= 0.1 ms in this interval (carrying forward idle threads'
            // previous counts). Keeps 100+ thread snapshots well under 1 ms even on E-cores.
            BOOL is_main = (ident.thread_id == main_tid);
            BOOL ptc_ok = prev_ptc;
            uint64_t fast_m = prev_fast, slow_m = prev_slow;
            sptr_ptc ptc;
            BOOL ptc_queried = NO;
            if ((!emit && (cpu_ns >= 100000ull || (is_main && sptr_main_samples > 0))) ||
                (emit && (delta_ns >= 100000ull || (is_main && sptr_main_samples > 0)))) {
                memset(&ptc, 0, sizeof ptc);
                int pret = proc_pidinfo(pid, SPTR_PROC_PIDTHREADCOUNTS, ident.thread_id, &ptc, sizeof ptc);
                ptc_ok = pret >= (int)(8 + 2 * sizeof(sptr_ptcd)) && ptc.ptc_len >= 2;
                ptc_queried = ptc_ok;
                fast_m = ptc_ok ? ptc.ptc_counts[0].user_time_mach + ptc.ptc_counts[0].system_time_mach : 0;
                slow_m = ptc_ok ? ptc.ptc_counts[1].user_time_mach + ptc.ptc_counts[1].system_time_mach : 0;
            }
            if (is_main && sptr_main_samples > 0) {
                if (ptc_queried) {
                    if (emit && st->prev_main_ptc_ok) {
                        for (int cidx = 0; cidx < 2; cidx++) {
                            st->main_ptc_delta[cidx].instructions = sptr_diff_u64(ptc.ptc_counts[cidx].instructions, st->prev_main_ptc[cidx].instructions);
                            st->main_ptc_delta[cidx].cycles = sptr_diff_u64(ptc.ptc_counts[cidx].cycles, st->prev_main_ptc[cidx].cycles);
                            st->main_ptc_delta[cidx].user_time_mach = sptr_diff_u64(ptc.ptc_counts[cidx].user_time_mach, st->prev_main_ptc[cidx].user_time_mach);
                            st->main_ptc_delta[cidx].system_time_mach = sptr_diff_u64(ptc.ptc_counts[cidx].system_time_mach, st->prev_main_ptc[cidx].system_time_mach);
                            st->main_ptc_delta[cidx].energy_nj = sptr_diff_u64(ptc.ptc_counts[cidx].energy_nj, st->prev_main_ptc[cidx].energy_nj);
                        }
                        st->main_ptc_delta_ok = YES;
                    } else {
                        st->main_ptc_delta_ok = NO;
                    }
                    st->prev_main_ptc[0] = ptc.ptc_counts[0];
                    st->prev_main_ptc[1] = ptc.ptc_counts[1];
                    st->prev_main_ptc_ok = YES;
                } else if (emit) {
                    st->main_ptc_delta_ok = NO;
                }
            }

            st->next_prev[nnext++] = (sptr_prev){ident.thread_id, cpu_ns, fast_m, slow_m, ptc_ok};

            if (emit) {
                BOOL f_ok = ptc_ok && (prev_ptc || !found_prev || prev_cpu < 100000ull);
                uint64_t fast_d = (f_ok && fast_m >= prev_fast) ? fast_m - prev_fast : 0;
                uint64_t slow_d = (f_ok && slow_m >= prev_slow) ? slow_m - prev_slow : 0;

                BOOL is_self = (ident.thread_id == self_tid);
                BOOL presents = !is_main && !x.pth_name[0] && presenter &&
                                pthread_from_mach_thread_np(port) == (pthread_t)presenter;
                const char *tname = is_main ? "main"
                                  : x.pth_name[0] ? x.pth_name
                                  : presents ? "presenter"
                                  : "?";

                sptr_curr *c = &st->curr[ncurr++];
                c->tid = ident.thread_id;
                c->delta_ns = delta_ns;
                c->fast_delta = fast_d;
                c->slow_delta = slow_d;
                c->ptc_ok = f_ok && (fast_d + slow_d > 0);
                c->pri = x.pth_curpri;
                snprintf(c->name, sizeof c->name, "%s", tname);

                // Select top SPTR_TOP_SAMPLE busiest non-main threads (never self or hitch watcher).
                if (!is_main && !is_self && delta_ns >= min_ns && strcmp(tname, "sp hitch") != 0) {
                    int pos = -1;
                    for (int k = 0; k < SPTR_TOP_SAMPLE; k++) {
                        if (k >= ntargets || delta_ns > st->targets[k].delta_ns) { pos = k; break; }
                    }
                    if (pos >= 0) {
                        if (ntargets == SPTR_TOP_SAMPLE && st->targets[SPTR_TOP_SAMPLE - 1].port != MACH_PORT_NULL) {
                            mach_port_deallocate(mach_task_self(), st->targets[SPTR_TOP_SAMPLE - 1].port);
                        }
                        if (pos < SPTR_TOP_SAMPLE - 1) {
                            memmove(&st->targets[pos + 1], &st->targets[pos],
                                    sizeof st->targets[0] * (size_t)(SPTR_TOP_SAMPLE - 1 - pos));
                        }
                        if (ntargets < SPTR_TOP_SAMPLE) ntargets++;
                        st->targets[pos].port = port;
                        st->targets[pos].tid = ident.thread_id;
                        st->targets[pos].delta_ns = delta_ns;
                        snprintf(st->targets[pos].name, sizeof st->targets[pos].name, "%s", tname);
                        st->targets[pos].nsamples = 0;
                        st->targets[pos].dead = NO;
                        port = MACH_PORT_NULL;  // ownership transferred to targets[pos]
                    }
                }
            }
        }
        if (port != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), port);
    }

    vm_deallocate(mach_task_self(), (vm_address_t)threads, n * sizeof *threads);
    memcpy(st->prev, st->next_prev, (size_t)nnext * sizeof st->prev[0]);
    st->nprev = nnext;
    *out_ncurr = ncurr;
    *out_ntargets = ntargets;
}

static void sptr_release_targets(sptr_state *st, int ntargets) {
    for (int i = 0; i < ntargets; i++) {
        if (st->targets[i].port != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), st->targets[i].port);
            st->targets[i].port = MACH_PORT_NULL;
        }
    }
}

static uint64_t sptr_xorshift64(uint64_t *state) {
    uint64_t x = *state;
    if (!x) x = 0x9e3779b97f4a7c15ull;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *state = x;
    return x;
}

static void sptr_sample_main_once(sptr_state *st, sptr_main_state *mst, thread_act_t main_port,
                                  uint64_t interval_start) {
    if (!mst || main_port == MACH_PORT_NULL) return;
    if (mst->nsamples >= sptr_main_samples || mst->nsamples >= SPTR_MAIN_MAX_SAMPLES) return;
    if (mst->cap_sample_hit || mst->cap_total_hit) return;
    if (mst->total_held >= sptr_main_stop_budget_ns) { mst->cap_total_hit = YES; return; }
    if (sptr_away(interval_start)) return;
    if (atomic_load_explicit(&sp_hitch_want, memory_order_acquire) != 0) {
        mst->skipped_hitch++;
        return;
    }
    if (atomic_exchange_explicit(&sp_main_sampling, YES, memory_order_acquire)) {
        mst->skipped_hitch++;
        return;
    }
    if (atomic_load_explicit(&sp_hitch_want, memory_order_acquire) != 0 || sptr_away(interval_start)) {
        atomic_store_explicit(&sp_main_sampling, NO, memory_order_release);
        mst->skipped_hitch++;
        return;
    }

    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    thread_basic_info_data_t bi;
    mach_msg_type_number_t cb = THREAD_BASIC_INFO_COUNT;
    BOOL ok = thread_info(main_port, THREAD_BASIC_INFO, (thread_info_t)&bi, &cb) == KERN_SUCCESS;
    int n = 0;
    uint64_t held = 0;
    sptr_sample *s = &mst->samples[mst->nsamples];
    if (ok) {
        s->waiting = (bi.run_state == TH_STATE_WAITING || bi.run_state == TH_STATE_UNINTERRUPTIBLE);
        s->held = 0;
        n = sp_stack_sample(main_port, s->pcs, st->page, &held);
    }
    atomic_store_explicit(&sp_main_sampling, NO, memory_order_release);
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);

    if (n > 0) {
        s->n = n;
        s->held = held;
        mst->nsamples++;
        mst->total_held += held;
        if (held > mst->worst_held) mst->worst_held = held;
        if (held >= sptr_main_sample_cap_ns) mst->cap_sample_hit = YES;
        if (mst->total_held >= sptr_main_stop_budget_ns) mst->cap_total_hit = YES;
    }
}

static void sptr_report_once(sptr_state *st, sptr_main_state *mst, uint64_t self_tid, uint64_t main_tid) {
    uint64_t report_start = sp_frame_now();
    if (sptr_away(report_start)) return;

    uint64_t cpu_start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    uint64_t total_frames = atomic_load_explicit(&sp_stats_frames, memory_order_relaxed);
    uint64_t frames = total_frames - st->last_frames;
    double secs = (report_start - st->last_ns) / 1e9;
    st->last_frames = total_frames;
    st->last_ns = report_start;
    if (secs <= 0.05) return;

    unsigned total_threads = 0;
    int ncurr = 0, ntargets = 0;
    uint64_t csw_delta = 0, int_delta = 0, idle_delta = 0;
    BOOL csw_ok = NO, wkup_ok = NO;
    sptr_take_snapshot(st, secs, self_tid, main_tid, YES,
                       &total_threads, &ncurr, &ntargets,
                       &csw_delta, &csw_ok, &int_delta, &idle_delta, &wkup_ok);
    uint64_t cpu_after_snap = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);

    // Brief sampling burst on the top non-main targets (bounded in count, wall time, and stop time).
    uint64_t worst_held = 0, total_held = 0;
    int total_samples = 0;
    BOOL aborted = NO;
    if (ntargets > 0 && !sptr_away(report_start)) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        uint64_t burst_start = sp_frame_now();
        for (int r = 0; r < SPTR_SAMPLES; r++) {
            if (r == 1 && sptr_mid_hook) sptr_mid_hook();
            if (sptr_away(report_start)) { aborted = YES; break; }
            uint64_t round_start = sp_frame_now();
            if (round_start - burst_start >= SPTR_SAMPLE_BUDGET_NS) break;
            if (total_held >= SPTR_STOP_BUDGET_NS) break;

            int alive = 0;
            for (int t = 0; t < ntargets; t++) {
                sptr_target *tg = &st->targets[t];
                if (tg->dead || tg->port == MACH_PORT_NULL) continue;
                if (sptr_away(report_start)) { aborted = YES; break; }
                if (total_held >= SPTR_STOP_BUDGET_NS) break;

                thread_basic_info_data_t bi;
                mach_msg_type_number_t cb = THREAD_BASIC_INFO_COUNT;
                if (thread_info(tg->port, THREAD_BASIC_INFO, (thread_info_t)&bi, &cb) != KERN_SUCCESS) {
                    tg->dead = YES;
                    continue;
                }
                alive++;
                sptr_sample *s = &tg->samples[tg->nsamples];
                s->waiting = (bi.run_state == TH_STATE_WAITING || bi.run_state == TH_STATE_UNINTERRUPTIBLE);
                s->held = 0;
                s->n = sp_stack_sample(tg->port, s->pcs, st->page, &s->held);
                if (s->n > 0) {
                    tg->nsamples++;
                    total_samples++;
                    total_held += s->held;
                    if (s->held > worst_held) worst_held = s->held;
                } else {
                    tg->dead = YES;
                }
            }
            if (aborted || !alive) break;
            if (r + 1 < SPTR_SAMPLES) {
                uint64_t next = round_start + SPTR_SAMPLE_EVERY_NS;
                uint64_t now = sp_frame_now();
                if (next > now && next - burst_start < SPTR_SAMPLE_BUDGET_NS) {
                    usleep((useconds_t)((next - now) / 1000 + 1));
                }
            }
        }
        pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    }
    sptr_release_targets(st, ntargets);
    // As a utility thread the looks would wait for a core exactly when the threads they're after are busy.
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    spqu_look(&st->queues, main_tid, ^BOOL { return sptr_away(report_start); });
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    if (aborted || sptr_away(report_start)) return;

    // Aggregate per thread name and format (all threads running, no locks held).
    uint64_t cpu_fmt_start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    int ngroups = 0;
    for (int i = 0; i < ncurr; i++) {
        const sptr_curr *c = &st->curr[i];
        int g = -1;
        for (int k = 0; k < ngroups; k++) {
            if (strcmp(st->groups[k].name, c->name) == 0) { g = k; break; }
        }
        if (g < 0) {
            g = ngroups++;
            memset(&st->groups[g], 0, sizeof st->groups[g]);
            snprintf(st->groups[g].name, sizeof st->groups[g].name, "%s", c->name);
            st->groups[g].max_pri = c->pri;
        }
        st->groups[g].count++;
        st->groups[g].delta_ns += c->delta_ns;
        if (c->ptc_ok) {
            st->groups[g].fast_delta += c->fast_delta;
            st->groups[g].slow_delta += c->slow_delta;
            st->groups[g].ptc_ok = YES;
        }
        if (c->pri > st->groups[g].max_pri) st->groups[g].max_pri = c->pri;
    }

    // Insertion sort descending by CPU delta.
    for (int i = 1; i < ngroups; i++) {
        sptr_group key = st->groups[i];
        int j = i - 1;
        while (j >= 0 && st->groups[j].delta_ns < key.delta_ns) {
            st->groups[j + 1] = st->groups[j];
            j--;
        }
        st->groups[j + 1] = key;
    }

    // Format the report (all threads running, no locks held).
    sptr_text t = {st->text, 0, sizeof st->text};
    sptr_add(&t, "[sp:AppKit] threads: %.1f s (%llu frames, %.1f fps) | %u threads",
             secs, frames, frames / secs, total_threads);
    if (total_threads > SPTR_MAX_THREADS) sptr_add(&t, " (%d tracked)", SPTR_MAX_THREADS);
    if (csw_ok) sptr_add(&t, " | csw %.0f/s", csw_delta / secs);
    if (wkup_ok) sptr_add(&t, ", wakeups %.0f/s (idle %.0f/s)", int_delta / secs, idle_delta / secs);

    int listed = 0;
    int other_threads = 0;
    uint64_t other_ns = 0;
    for (int i = 0; i < ngroups; i++) {
        const sptr_group *g = &st->groups[i];
        double ms = g->delta_ns / 1e6;
        double pct = ms / (secs * 10.0);
        double ms_per_frame = frames ? ms / (double)frames : 0;
        if (listed < SPTR_LIST_MAX && (pct >= 0.1 || ms_per_frame >= 0.01 || listed == 0)) {
            char label[80];
            if (g->count > 1) snprintf(label, sizeof label, "%s (x%d)", g->name, g->count);
            else snprintf(label, sizeof label, "%s", g->name);
            if (frames) {
                sptr_add(&t, "\n  %-32s %6.2f ms/f (%5.1f%%)", label, ms_per_frame, pct);
            } else {
                sptr_add(&t, "\n  %-32s %6.2f ms   (%5.1f%%)", label, ms, pct);
            }
            if (g->ptc_ok && (g->fast_delta + g->slow_delta) > 0) {
                double fast_pct = 100.0 * (double)g->fast_delta / (double)(g->fast_delta + g->slow_delta);
                sptr_add(&t, " fast %3.0f%%", fast_pct);
            } else {
                sptr_add(&t, " fast   ?");
            }
            sptr_add(&t, " pri %2d", g->max_pri);
            listed++;
        } else {
            other_threads += g->count;
            other_ns += g->delta_ns;
        }
    }
    if (other_threads > 0) {
        double ms = other_ns / 1e6;
        double pct = ms / (secs * 10.0);
        if (frames) sptr_add(&t, "\n  other %-26d %6.2f ms/f (%5.1f%%)", other_threads, ms / (double)frames, pct);
        else sptr_add(&t, "\n  other %-26d %6.2f ms   (%5.1f%%)", other_threads, ms, pct);
    }

    for (int i = 0; i < ngroups; i++) {
        if (!strcmp(st->groups[i].name, "?")) sptr_format_queues(&st->queues, &t, st->groups[i].delta_ns, frames);
    }
    for (int i = 0; i < ntargets; i++) {
        sptr_format_target(st, &t, &st->targets[i]);
    }
    if (mst && sptr_main_samples > 0) {
        sptr_format_main_clock(st, &t, frames);
        sptr_format_main_summary(st, mst, &t);
    }

    uint64_t cpu_fmt_end = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    double report_cpu_ms = ((cpu_after_snap - cpu_start) + (cpu_fmt_end - cpu_fmt_start)) / 1e6;
    sptr_add(&t, "\n  cost: %.2f ms cpu (outside samples and queues) | %d sample%s (stopped %.0f us max, %.0f us total)",
             report_cpu_ms, total_samples, total_samples == 1 ? "" : "s",
             worst_held / 1e3, total_held / 1e3);
    sptr_say(&t);
}

static void *sptr_watch(void *unused) {
    (void)unused;
    pthread_setname_np("sp threads");
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);

    sptr_state *st = NULL;
    if (posix_memalign((void **)&st, 16, sizeof *st) != 0 || !st) return NULL;
    memset(st, 0, sizeof *st);
    // Pre-touch stack copy page and sample buffers so no first-touch fault occurs during thread_suspend.
    memset(st->page, 1, sizeof st->page);
    memset(st->targets, 1, sizeof st->targets);
    for (int i = 0; i < SPTR_TOP_SAMPLE; i++) st->targets[i].port = MACH_PORT_NULL;
    // Resolve sp_frame_dladdr's one-time dlsym lookup up front so the first report stays under 1 ms.
    char warm[64];
    sp_frame_name((uintptr_t)&sptr_watch, warm, sizeof warm);
    if (!spqu_ready()) fputs("[sp:AppKit] threads: this system doesn't say where a queue's label is, so no queues\n", stderr);

    sptr_main_state *mst = NULL;
    if (sptr_main_samples > 0) {
        if (posix_memalign((void **)&mst, 16, sizeof *mst) == 0 && mst) {
            // Pre-touch main sample buffers so no first-touch fault occurs during thread_suspend.
            memset(mst, 1, sizeof *mst);
            mst->nsamples = 0;
            mst->skipped_hitch = 0;
            mst->total_held = 0;
            mst->worst_held = 0;
            mst->cap_sample_hit = NO;
            mst->cap_total_hit = NO;
            mst->rng = sp_frame_now() ^ (uintptr_t)mst;
        }
    }

    uint64_t self_tid = 0, main_tid = 0;
    pthread_threadid_np(pthread_self(), &self_tid);
    if (sp_frame_main) pthread_threadid_np(sp_frame_main, &main_tid);
    thread_act_t main_port = sp_frame_main ? pthread_mach_thread_np(sp_frame_main) : MACH_PORT_NULL;

    // Establish initial baseline without emitting a report.
    st->last_frames = atomic_load_explicit(&sp_stats_frames, memory_order_relaxed);
    st->last_ns = sp_frame_now();
    unsigned dummy_u = 0;
    int dummy_i = 0, dummy_t = 0;
    uint64_t d1 = 0, d2 = 0, d3 = 0;
    BOOL b1 = NO, b2 = NO;
    sptr_take_snapshot(st, 0, self_tid, main_tid, NO, &dummy_u, &dummy_i, &dummy_t, &d1, &b1, &d2, &d3, &b2);

    for (;;) {
        uint32_t mode = atomic_load_explicit(&sp_stats_mode, memory_order_acquire);
        if ((mode & 3) != SP_MODE_ACTIVE || !sp_NSApp || sp_gpu_is_paused()) {
            sptr_rest(mode, 1.0);
            // Reset baseline when returning to active play so background time isn't mixed in.
            st->last_frames = atomic_load_explicit(&sp_stats_frames, memory_order_relaxed);
            st->last_ns = sp_frame_now();
            sptr_take_snapshot(st, 0, self_tid, main_tid, NO, &dummy_u, &dummy_i, &dummy_t, &d1, &b1, &d2, &d3, &b2);
            continue;
        }
        BOOL cut = NO;
        if (mst && sptr_main_samples > 0) {
            mst->nsamples = 0;
            mst->skipped_hitch = 0;
            mst->total_held = 0;
            mst->worst_held = 0;
            mst->cap_sample_hit = NO;
            mst->cap_total_hit = NO;

            int target_n = sptr_main_samples;
            double slot = sptr_interval_s / (double)target_n;
            uint64_t interval_start = sp_frame_now();
            for (int k = 0; k < target_n && !cut; k++) {
                // Stratified jitter in [0.1, 0.9] of slot k avoids locking onto frame cadence.
                double u = 0.1 + 0.8 * ((double)(sptr_xorshift64(&mst->rng) >> 11) * (1.0 / 9007199254740992.0));
                double sample_at = ((double)k + u) * slot;
                double now_s = (double)(sp_frame_now() - interval_start) / sptr_second;
                double wait_s = sample_at - now_s;
                if (wait_s > 0) cut = sptr_rest(mode, wait_s);
                if (cut || sptr_away(interval_start)) { cut = YES; break; }
                sptr_sample_main_once(st, mst, main_port, interval_start);
                if (sptr_main_mid_hook) sptr_main_mid_hook(mst->nsamples);
                if (sptr_away(interval_start)) { cut = YES; break; }
            }
            if (!cut) {
                double now_s = (double)(sp_frame_now() - interval_start) / sptr_second;
                double rem_s = sptr_interval_s - now_s;
                if (rem_s > 0) cut = sptr_rest(mode, rem_s);
            }
            if (cut || sptr_away(interval_start)) {
                mst->nsamples = 0;
                st->last_frames = atomic_load_explicit(&sp_stats_frames, memory_order_relaxed);
                st->last_ns = sp_frame_now();
                sptr_take_snapshot(st, 0, self_tid, main_tid, NO, &dummy_u, &dummy_i, &dummy_t, &d1, &b1, &d2, &d3, &b2);
                continue;
            }
        } else {
            cut = sptr_rest(mode, sptr_interval_s);
            if (cut || sptr_away(0)) {
                st->last_frames = atomic_load_explicit(&sp_stats_frames, memory_order_relaxed);
                st->last_ns = sp_frame_now();
                sptr_take_snapshot(st, 0, self_tid, main_tid, NO, &dummy_u, &dummy_i, &dummy_t, &d1, &b1, &d2, &d3, &b2);
                continue;
            }
        }
        sptr_report_once(st, mst, self_tid, main_tid);
    }
    return NULL;
}

// Called from sp_stats_start on the main thread.
static void sptr_start(void) {
    double s = sptr_parse(getenv("SP_THREAD_REPORT"));
    int ms = sptr_parse_main_samples(getenv("SP_MAIN_SAMPLES"));
    if (s <= 0) {
        if (ms > 0) {
            fprintf(stderr, "[sp:AppKit] threads: SP_MAIN_SAMPLES=%d ignored because SP_THREAD_REPORT is off\n", ms);
        }
        return;
    }
    sptr_interval_s = s;
    sptr_main_samples = ms;
    sptr_wake = dispatch_semaphore_create(0);
    pthread_t t;
    if (pthread_create(&t, NULL, sptr_watch, NULL) != 0) {
        sptr_interval_s = 0;
        sptr_main_samples = 0;
        sptr_wake = nil;
        return;
    }
    pthread_detach(t);
    if (ms > 0) {
        fprintf(stderr, "[sp:AppKit] threads: reporting every %.0f s (top %d non-main sampled, up to %d samples each; main: %d jittered samples/report, cap %llu us/sample, %llu us/report)\n",
                s, SPTR_TOP_SAMPLE, SPTR_SAMPLES, ms,
                (unsigned long long)(SPTR_MAIN_SAMPLE_CAP_NS / 1000ull),
                (unsigned long long)(SPTR_MAIN_STOP_BUDGET_NS / 1000ull));
    } else {
        fprintf(stderr, "[sp:AppKit] threads: reporting every %.0f s (top %d non-main sampled, up to %d samples each)\n",
                s, SPTR_TOP_SAMPLE, SPTR_SAMPLES);
    }
}

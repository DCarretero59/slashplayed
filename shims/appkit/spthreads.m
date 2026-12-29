// Periodic per-thread CPU, fast-core share, wakeup/context-switch, and non-main stack report:
// SP_THREAD_REPORT=<seconds> (1: 30), off by default. #included by spstats.m.
//
// Off, there's one getenv at sp_stats_start: no thread, no semaphore, and no memory allocated.
// On, a utility-QoS thread wakes every interval (sooner if the app leaves active play), diffs
// per-thread CPU time (THREAD_EXTENDED_INFO) and P/E cluster times (PROC_PIDTHREADCOUNTS) plus
// task context switches (TASK_EVENTS_INFO) and wakeups (RUSAGE_INFO_V6), and briefly samples
// the top SPTR_TOP_SAMPLE busiest non-main threads with sp_stack_sample (spstack.h).
//
// Safety rules (same as sphitch.m / spstack.h):
// - Never suspend self, main, or the hitch watcher ("sp hitch").
// - Pre-allocate and pre-touch all buffers before any thread_suspend.
// - Between thread_suspend and thread_resume: only Mach kernel calls and pre-touched memory;
//   no malloc, no locks, no dladdr, no logging, no ObjC.
// - Raise self QoS to USER_INTERACTIVE during the sampling burst so this thread cannot be
//   preempted by a lower-priority thread while holding a target stopped; restore UTILITY after.
// - Abort sampling immediately if the app leaves active play mid-report, and cap samples in both
//   count and time (wall time and cumulative stopped time).
// - Stacks go straight to stderr (Documents/spconsole.log), never os_log: private log only.

#include <stdlib.h>

extern int proc_pidinfo(int pid, int flavor, uint64_t arg, void *buffer, int buffersize);

enum {
    SPTR_PROC_PIDTHREADCOUNTS = 34,
    SPTR_MAX_THREADS = 256,
    SPTR_LIST_MAX = 16,
    SPTR_TOP_SAMPLE = 3,
    SPTR_SAMPLES = 6,
    SPTR_PRINT_FRAMES = 8,
    SPTR_SYM_CACHE = 128,
    SPTR_TEXT = 24 << 10,
};

#define SPTR_SAMPLE_EVERY_NS  5000000ull   // 5 ms between sample rounds
#define SPTR_SAMPLE_BUDGET_NS 80000000ull  // 80 ms hard wall-time cap per burst
#define SPTR_STOP_BUDGET_NS   2000000ull   // 2 ms hard cumulative stopped-time cap per report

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
    char name[192];
} sptr_sym;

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
} sptr_state;

static double sptr_interval_s;           // 0: off
static double sptr_second = 1e9;         // tests shorten this
static uint64_t sptr_min_sample_ns = 0;  // 0: auto (0.5% of a core over the interval)
static dispatch_semaphore_t sptr_wake;   // NULL when off
static void (*sptr_mid_hook)(void);      // test hook called mid-sampling; NULL in production

static void sptr_wake_signal(void) {
    if (sptr_wake) dispatch_semaphore_signal(sptr_wake);
}

// Interval in seconds from the env var; 0 for off. "1" selects the 30 s default.
static double sptr_parse(const char *v) {
    double s = v ? atof(v) : 0;
    if (!(s > 0)) return 0;
    return s == 1 ? 30 : s < 5 ? 5 : s > 600 ? 600 : s;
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

static const char *sptr_sym_lookup(sptr_state *st, uintptr_t pc) {
    for (int i = 0; i < st->nsyms; i++) {
        if (st->syms[i].pc == pc) return st->syms[i].name;
    }
    int slot = st->nsyms < SPTR_SYM_CACHE ? st->nsyms++ : (int)(pc % SPTR_SYM_CACHE);
    st->syms[slot].pc = pc;
    sp_frame_name(pc, st->syms[slot].name, sizeof st->syms[slot].name);
    return st->syms[slot].name;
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
            BOOL ptc_ok = prev_ptc;
            uint64_t fast_m = prev_fast, slow_m = prev_slow;
            if ((!emit && cpu_ns >= 100000ull) || (emit && delta_ns >= 100000ull)) {
                sptr_ptc ptc;
                memset(&ptc, 0, sizeof ptc);
                int pret = proc_pidinfo(pid, SPTR_PROC_PIDTHREADCOUNTS, ident.thread_id, &ptc, sizeof ptc);
                ptc_ok = pret >= (int)(8 + 2 * sizeof(sptr_ptcd)) && ptc.ptc_len >= 2;
                fast_m = ptc_ok ? ptc.ptc_counts[0].user_time_mach + ptc.ptc_counts[0].system_time_mach : 0;
                slow_m = ptc_ok ? ptc.ptc_counts[1].user_time_mach + ptc.ptc_counts[1].system_time_mach : 0;
            }

            st->next_prev[nnext++] = (sptr_prev){ident.thread_id, cpu_ns, fast_m, slow_m, ptc_ok};

            if (emit) {
                BOOL f_ok = ptc_ok && (prev_ptc || !found_prev || prev_cpu < 100000ull);
                uint64_t fast_d = (f_ok && fast_m >= prev_fast) ? fast_m - prev_fast : 0;
                uint64_t slow_d = (f_ok && slow_m >= prev_slow) ? slow_m - prev_slow : 0;

                BOOL is_main = (ident.thread_id == main_tid);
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

static void sptr_report_once(sptr_state *st, uint64_t self_tid, uint64_t main_tid) {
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

    for (int i = 0; i < ntargets; i++) {
        sptr_format_target(st, &t, &st->targets[i]);
    }

    uint64_t cpu_fmt_end = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    double report_cpu_ms = ((cpu_after_snap - cpu_start) + (cpu_fmt_end - cpu_fmt_start)) / 1e6;
    sptr_add(&t, "\n  cost: %.2f ms cpu (outside samples) | %d sample%s (stopped %.0f us max, %.0f us total)",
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

    uint64_t self_tid = 0, main_tid = 0;
    pthread_threadid_np(pthread_self(), &self_tid);
    if (sp_frame_main) pthread_threadid_np(sp_frame_main, &main_tid);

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
        BOOL cut = sptr_rest(mode, sptr_interval_s);
        if (cut || sptr_away(0)) {
            st->last_frames = atomic_load_explicit(&sp_stats_frames, memory_order_relaxed);
            st->last_ns = sp_frame_now();
            sptr_take_snapshot(st, 0, self_tid, main_tid, NO, &dummy_u, &dummy_i, &dummy_t, &d1, &b1, &d2, &d3, &b2);
            continue;
        }
        sptr_report_once(st, self_tid, main_tid);
    }
    return NULL;
}

// Called from sp_stats_start on the main thread.
static void sptr_start(void) {
    double s = sptr_parse(getenv("SP_THREAD_REPORT"));
    if (s <= 0) return;
    sptr_interval_s = s;
    sptr_wake = dispatch_semaphore_create(0);
    pthread_t t;
    if (pthread_create(&t, NULL, sptr_watch, NULL) != 0) {
        sptr_interval_s = 0;
        sptr_wake = nil;
        return;
    }
    pthread_detach(t);
    fprintf(stderr, "[sp:AppKit] threads: reporting every %.0f s (top %d non-main sampled, up to %d samples each)\n",
            s, SPTR_TOP_SAMPLE, SPTR_SAMPLES);
}

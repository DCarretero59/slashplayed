// The hitch watcher: SP_HITCH_STACKS=<ms> (1: 80), off by default. #included by spstats.m. A "gap:" line says the
// main thread was busy for 200 ms; this says with what. The stall report (spuikit.m) needs 3 s without a pump.
//
// Off, there's one getenv at the start and no thread. On, nothing is added to a normal frame either: the watcher
// sleeps until the last present is as old as the threshold, and looks again. When it still is the last one, the
// frame is late, and the main thread is stopped and read (spstack.h) every SPHI_EVERY_NS until the next present or
// SPHI_SAMPLES times. The present hook then hands over the gap's figures (spframe.m, the path every gap over
// 50 ms takes already), and only then, with the main thread running, are names looked up and lines written.
//
// Not a hitch: anything before NSApp, or with the GPU gate closed or an app or scene change in the gap (the
// background, the way back, Control Center). A process that was suspended wakes with an old last present: the
// scene's events, not the gate, tell that one, since the watcher slept through the gate's closing.
//
// Its stacks have the client's offsets in them (image+offset, as the stall report's): for a private log only.

enum { SPHI_SAMPLES = 16, SPHI_PCS = 6, SPHI_TEXT = 24 << 10 };
#define SPHI_EVERY_NS 10000000ull

// Enough for the bursts seen (6 in 26 s), and an end to what a session of loading screens can write.
static uint32_t sphi_per_minute = 20, sphi_per_session = 120;  // not const: the test lowers them
static uint64_t sphi_minute_ns = 60000000000ull;

typedef struct {
    int n;
    BOOL waiting;  // in the kernel, not on a core or ready for one
    uint64_t held;
    uintptr_t pcs[SP_STACK_FRAMES];
} sphi_sample;

static uint64_t sphi_threshold_ns;  // 0: off
static uint64_t sphi_worst_held;    // this session's longest stop

// The threshold in ms from the variable's value; 0 for off. Under 50 a gap has no figures (SPF_SLOW_NS).
static double sphi_parse(const char *v) {
    double ms = v ? atof(v) : 0;
    if (!(ms > 0)) return 0;
    return ms == 1 ? 80 : ms < SPF_SLOW_NS / 1e6 ? SPF_SLOW_NS / 1e6 : ms > 2000 ? 2000 : ms;
}

// ---- text, all of it with the main thread running

typedef struct { char *s; size_t n, size; } sphi_text;
__attribute__((format(printf, 2, 3))) static void sphi_add(sphi_text *t, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(t->s + t->n, t->size - t->n, fmt, ap);
    va_end(ap);
    if (n > 0) t->n = MIN(t->n + (size_t)n, t->size - 1);
}

static void sphi_add_pc(sphi_text *t, uintptr_t pc) {
    char s[256];
    sp_frame_name(pc, s, sizeof s);
    sphi_add(t, "%s", s);
}

// Equal: the same callers in the same state. The pc and lr differ between two looks at one loop, so they're
// listed under the stack instead of telling stacks apart.
static BOOL sphi_equal(const sphi_sample *a, const sphi_sample *b) {
    return a->n == b->n && a->waiting == b->waiting && (a->n < 3 || !memcmp(a->pcs + 2, b->pcs + 2, sizeof a->pcs[0] * (a->n - 2)));
}

static void sphi_stacks(sphi_text *t, const sphi_sample *v, int n) {
    int kind[SPHI_SAMPLES], count[SPHI_SAMPLES] = {0}, order[SPHI_SAMPLES], kinds = 0;
    for (int i = 0; i < n; i++) {
        int k = 0;
        while (k < i && !sphi_equal(&v[k], &v[i])) k++;
        kind[i] = k;
        if (!count[k]++) order[kinds++] = k;
    }
    for (int i = 1; i < kinds; i++)  // the most seen first, and of those the earliest
        for (int j = i; j > 0 && count[order[j]] > count[order[j - 1]]; j--) {
            int o = order[j];
            order[j] = order[j - 1], order[j - 1] = o;
        }
    const sphi_sample *first = &v[order[0]];
    for (int i = 0; i < kinds; i++) {
        const sphi_sample *s = &v[order[i]];
        sphi_add(t, "\n  %dx %s in", count[order[i]], s->waiting ? "waiting" : "running");
        int listed = 0, more = 0;
        for (int a = 0; a < n; a++) {
            if (kind[a] != order[i]) continue;
            int same = 0;
            BOOL seen = NO;
            for (int b = 0; b < n; b++) {
                if (kind[b] != order[i] || v[b].pcs[0] != v[a].pcs[0] || v[b].pcs[1] != v[a].pcs[1]) continue;
                if (b < a) seen = YES;
                same++;
            }
            if (seen) continue;
            if (listed == SPHI_PCS) { more += same; continue; }
            listed++;
            sphi_add(t, "\n     %dx ", same);
            sphi_add_pc(t, v[a].pcs[0]);
            // Who called a function that keeps no frame. In one that does, only where its last call returned to.
            if (s->n < 3 || v[a].pcs[1] != s->pcs[2]) {
                sphi_add(t, " < ");
                sphi_add_pc(t, v[a].pcs[1]);
            }
        }
        if (more) sphi_add(t, "\n     %dx elsewhere in it", more);
        // Most stacks of a hitch end the same way: the outer frames are written once.
        int shared = 0;
        while (i && shared < s->n - 2 && shared < first->n - 2 && s->pcs[s->n - 1 - shared] == first->pcs[first->n - 1 - shared]) shared++;
        for (int f = 2; f < s->n - shared; f++) {
            sphi_add(t, "\n    %2d ", f - 1);
            sphi_add_pc(t, s->pcs[f]);
        }
        if (shared) sphi_add(t, "\n    then the first stack's from %d", first->n - 1 - shared);
    }
}

// Straight to stderr, so to Documents/spconsole.log: os_log cuts a line this long, and is no place for offsets.
static void sphi_say(sphi_text *t) {
    if (t->n + 2 > t->size) memcpy(t->s + t->size - 8, " (cut)", 7), t->n = t->size - 2;
    t->s[t->n++] = '\n', t->s[t->n] = 0;
    fputs(t->s, stderr);
}

typedef struct { uint64_t user, system; } sphi_cpu;

// The gap's record. gap: what the present hook measured, NULL when it had no turn to.
static void sphi_report(const spf_gap *gap, uint64_t last, uint64_t end, const sphi_sample *v, int n, sphi_cpu a, sphi_cpu b) {
    static char s[SPHI_TEXT];
    sphi_text t = {s, 0, sizeof s};
    int waiting = 0;
    uint64_t held = 0;
    for (int i = 0; i < n; i++) waiting += v[i].waiting, held = MAX(held, v[i].held);
    if (gap)
        sphi_add(&t, "[sp:AppKit] hitch: %.0f ms, %s | main cpu %.0f, gpu %.0f, nextDrawable %.0f ms | read %.1f MB, footprint %+.0f MB%s",
                gap->gap, spf_cause_names[spf_why(gap)], gap->main_cpu, gap->gpu, gap->drawable, gap->read_mb, gap->grown_mb,
                gap->warned ? ", memory warning" : "");
    else
        sphi_add(&t, "[sp:AppKit] hitch: about %.0f ms | main cpu ?", (end - last) / 1e6);
    // The Metal shim's (libspMetal), which counts libraries only with this on. A pipeline shows in the stacks.
    static unsigned (*libraries)(uint64_t, uint64_t *);
    if (!libraries) libraries = (unsigned (*)(uint64_t, uint64_t *))dlsym(RTLD_DEFAULT, "sp_metal_libraries_since");
    uint64_t took = 0;
    unsigned made = libraries ? libraries(last, &took) : 0;
    if (made) sphi_add(&t, " | %u Metal librar%s made, %.1f ms", made, made == 1 ? "y" : "ies", took / 1e6);
    sphi_add(&t, " | %d sample%s%s from %.0f ms on, %d waiting", n, n == 1 ? "" : "s", n == SPHI_SAMPLES ? " (the most)" : "",
            sphi_threshold_ns / 1e6, waiting);
    if (n > 1) sphi_add(&t, ", between them user %.0f and system %.0f ms", (b.user - a.user) / 1e6, (b.system - a.system) / 1e6);
    sphi_add(&t, " | stopped %.0f us at most (%.0f this session) | %.1f s ago", held / 1e3, sphi_worst_held / 1e3, (sp_frame_now() - end) / 1e9);
    sphi_stacks(&t, v, n);
    sphi_say(&t);
}

// ---- the watcher

// Its CPU time so far, and whether it's waiting. Read before it's stopped, to keep the stop short.
static BOOL sphi_look(thread_act_t main_thread, sphi_cpu *cpu) {
    thread_basic_info_data_t b;
    mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
    if (thread_info(main_thread, THREAD_BASIC_INFO, (thread_info_t)&b, &n)) return NO;
    cpu->user = b.user_time.seconds * 1000000000ull + b.user_time.microseconds * 1000ull;
    cpu->system = b.system_time.seconds * 1000000000ull + b.system_time.microseconds * 1000ull;
    return b.run_state == TH_STATE_WAITING || b.run_state == TH_STATE_UNINTERRUPTIBLE;
}

static BOOL sphi_away(uint64_t last) {
    return !sp_NSApp || sp_gpu_is_paused() || atomic_load_explicit(&sp_frame_away_ns, memory_order_relaxed) >= last;
}

static void sphi_sleep_until(uint64_t t) {
    uint64_t now = sp_frame_now();
    if (t > now) usleep((useconds_t)((t - now) / 1000 + 1));
}

static void *sphi_watch(void *unused) {
    (void)unused;
    pthread_setname_np("sp hitch");
    // As urgent as the main thread: with less, it could lose its core while it holds that thread stopped.
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    static sphi_sample v[SPHI_SAMPLES];
    static uint8_t page[SP_STACK_PAGE] __attribute__((aligned(16)));
    memset(v, 1, sizeof v), memset(page, 1, sizeof page);  // so no first touch while the main thread is stopped
    thread_act_t main_thread = pthread_mach_thread_np(sp_frame_main);
    uint64_t done = 0;  // the present whose gap is dealt with
    uint64_t minute = sp_frame_now();
    uint32_t in_minute = 0, in_session = 0, missed = 0;
    for (;;) {
        uint64_t last = atomic_load_explicit(&sp_stats_last_ns, memory_order_relaxed), now = sp_frame_now();
        if (now - minute >= sphi_minute_ns) {
            if (missed) fprintf(stderr, "[sp:AppKit] hitch: %u more in that minute, not sampled\n", missed);
            minute = now, in_minute = missed = 0;
        }
        if (!last || last == done || now < last + sphi_threshold_ns) {
            sphi_sleep_until((!last || last == done ? now : last) + sphi_threshold_ns);
            continue;
        }
        done = last;
        if (sphi_away(last)) continue;
        if (in_minute >= sphi_per_minute) {
            if (!missed++) fprintf(stderr, "[sp:AppKit] hitch: %u in a minute, the most: no more until it's over\n", in_minute);
            continue;
        }
        atomic_store_explicit(&sp_hitch_want, last, memory_order_release);
        int n = 0;
        BOOL away = NO;
        sphi_cpu first = {0}, latest = {0};
        uint64_t end = now;
        while (atomic_load_explicit(&sp_stats_last_ns, memory_order_relaxed) == last && !(away = sphi_away(last))) {
            uint64_t next = sp_frame_now() + SPHI_EVERY_NS;
            if (n < SPHI_SAMPLES) {
                sphi_sample *s = &v[n];
                sphi_cpu cpu = latest;
                s->waiting = sphi_look(main_thread, &cpu);
                if (!atomic_exchange_explicit(&sp_main_sampling, YES, memory_order_acquire)) {
                    s->n = sp_stack_sample(main_thread, s->pcs, page, &s->held);
                    atomic_store_explicit(&sp_main_sampling, NO, memory_order_release);
                } else {
                    s->n = 0;
                    s->held = 0;
                }
                // One that may be of the next frame doesn't count, but its stop does.
                if (s->n) sphi_worst_held = MAX(sphi_worst_held, s->held);
                if (s->n && atomic_load_explicit(&sp_stats_last_ns, memory_order_relaxed) == last) {
                    if (!n++) first = cpu;
                    latest = cpu;
                }
            }
            sphi_sleep_until(next);
            end = sp_frame_now();
        }
        // The present hook's figures come right after its time. None when two threads presented at once.
        const spf_gap *gap = NULL;
        for (int i = 0; i < 40 && !away && !gap; i++) {
            if (atomic_load_explicit(&sp_hitch_facts.from, memory_order_acquire) == last) gap = &sp_hitch_facts.gap;
            else usleep(500);
        }
        if (n && !away && !(gap && gap->away)) {
            in_minute++, in_session++;
            if (gap) end = last + (uint64_t)(gap->gap * 1e6);
            sphi_report(gap, last, end, v, n, first, latest);
        }
        atomic_store_explicit(&sp_hitch_want, 0, memory_order_release);
        if (in_session >= sphi_per_session) {
            fprintf(stderr, "[sp:AppKit] hitch: %u this session, the most: no more until the next launch\n", in_session);
            return NULL;
        }
    }
}

// From sp_stats_start, on the main thread.
static void sphi_start(void) {
    double ms = sphi_parse(getenv("SP_HITCH_STACKS"));
    if (ms <= 0) return;
    sphi_threshold_ns = (uint64_t)(ms * 1e6);
    pthread_t t;
    if (pthread_create(&t, NULL, sphi_watch, NULL)) return;
    pthread_detach(t);
    fprintf(stderr, "[sp:AppKit] hitch: watching for frames over %.0f ms (at most %u a minute, %u a session)\n", ms,
            sphi_per_minute, sphi_per_session);
}

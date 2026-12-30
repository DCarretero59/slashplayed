// SP_WAIT_REPORT=1, off by default: how often the client's threads put each other to sleep and wake each other, and
// what that costs, as one "waits:" line a stats window (docs/internals/shims.md says how to read it).
//
// Off, none of this runs: the loader binds the client's __ulock_wait and __ulock_wake to the kernel's, as ever. On,
// the launcher (apps/client/spguestlaunch.m) binds those two imports, and nobody else's, to the two calls below.
// They pass every call on unchanged, whatever its operation and flags, and hand back what the kernel answered,
// errno included. They only count.
//
// Each thread counts in a block of its own that no other thread writes, so there's no lock and no cache line that
// the workers pass around. One call in SPW_LOOK, picked at random so it can't keep step with the frame, is measured
// more closely: the thread's CPU time around it, less what reading that clock costs, and for a wait that was woken,
// when the wake was made (each thread keeps its last few), which tells how long the woken thread waited to run.
#ifndef SP_WAIT_H
#define SP_WAIT_H
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

// XNU's bsd/sys/ulock.h, which no SDK has.
extern int __ulock_wait(uint32_t operation, void *addr, uint64_t value, uint32_t timeout_us);
extern int __ulock_wake(uint32_t operation, void *addr, uint64_t wake_value);
enum {
    SPW_COMPARE = 1, SPW_COMPARE_SHARED = 3, SPW_COMPARE64 = 5, SPW_COMPARE64_SHARED = 6,  // the operations, low byte
    SPW_WAKE_ALL = 0x100,
    SPW_NO_ERRNO = 0x1000000,  // answers -errno instead of setting it
};

enum { SPW_THREADS = 256, SPW_LOOK = 16, SPW_LAST = 8, SPW_SLEEP_NS = 2000 };
enum { SPW_SLEPT, SPW_CHANGED, SPW_WOKE, SPW_NOBODY, SPW_KINDS };  // two kinds of wait, and two of wake
enum { SPW_LENGTHS = 7 };
static const uint32_t spw_edges_us[SPW_LENGTHS - 1] = {2, 5, 10, 20, 50, 200};

// What's counted, all of it only ever growing.
enum {
    SPW_CALLS,                                 // of each kind
    SPW_LOOKS = SPW_CALLS + SPW_KINDS,         // of each kind: calls measured closely
    SPW_CPU = SPW_LOOKS + SPW_KINDS,           // of each kind: the thread's CPU time in those, ns
    SPW_OFF = SPW_CPU + SPW_KINDS,             // in measured wakes: time not running, ns
    SPW_LENGTH,                                // waits by how long they lasted
    SPW_TIMED_OUT = SPW_LENGTH + SPW_LENGTHS,  // waits that ended so
    SPW_FAILED,                                // waits and wakes the kernel refused or a signal ended
    SPW_TO_ALL,                                // wakes meant for every waiter
    SPW_OTHER,                                 // calls that aren't a compare and wait, or its wake
    SPW_RUNS,                                  // measured waits whose wake was found
    SPW_RUN_LEAST,                             // from that wake to running, ns: the least and the most it can be
    SPW_RUN_MOST,
    SPW_RUN_LONG,                              // of those, over 50 us at the least
    SPW_COUNTS
};

typedef struct {
    // This thread's last wakes: where, and when. A line of its own, which only a measured wait of another thread reads.
    struct { _Atomic uintptr_t addr; _Atomic uint64_t at; } last[SPW_LAST] __attribute__((aligned(128)));
    _Atomic uint64_t n[SPW_COUNTS] __attribute__((aligned(128)));
    _Atomic int group;
    uint32_t wakes, random, names;
} spw_thread;

enum { SPW_REST, SPW_MAIN, SPW_HIGH, SPW_GROUPS };
static spw_thread spw_threads[SPW_THREADS];  // untouched, so no memory, until a thread takes its block
static _Atomic uint32_t spw_taken;           // may pass SPW_THREADS: those aren't counted
static spw_thread spw_none;                  // theirs, never written
static _Thread_local spw_thread *spw_mine;

static inline uint64_t spw_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static inline uint64_t spw_cpu(void) { return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID); }
// Only its own thread writes a count, so a load and a store do.
static inline void spw_add(spw_thread *t, int what, uint64_t by) {
    atomic_store_explicit(&t->n[what], atomic_load_explicit(&t->n[what], memory_order_relaxed) + by, memory_order_relaxed);
}

// The client names its threads from inside, maybe after their first wait: so the first few measured calls ask again.
static void spw_name(spw_thread *t) {
    char name[64] = "";
    t->names++;
    if (pthread_main_np()) atomic_store_explicit(&t->group, SPW_MAIN, memory_order_relaxed);
    else if (!pthread_getname_np(pthread_self(), name, sizeof name) && !strncmp(name, "ThreadPool High", 15))
        atomic_store_explicit(&t->group, SPW_HIGH, memory_order_relaxed);
}

static __attribute__((noinline)) spw_thread *spw_first(void) {
    uint32_t i = atomic_fetch_add_explicit(&spw_taken, 1, memory_order_relaxed);
    spw_thread *t = i < SPW_THREADS ? &spw_threads[i] : &spw_none;
    if (t != &spw_none) {
        t->random = (i * 2654435761u) | 1;
        spw_name(t);
    }
    return spw_mine = t;
}

// Whether to measure this one.
static inline bool spw_look(spw_thread *t) {
    uint32_t x = t->random;
    x ^= x << 13, x ^= x >> 17, x ^= x << 5;
    t->random = x;
    if (x >> 8 & (SPW_LOOK - 1)) return false;
    if (t->names < 16 && atomic_load_explicit(&t->group, memory_order_relaxed) == SPW_REST) spw_name(t);
    return true;
}

// The CPU time between `before` and `after`, less a reading of the clock (`empty` to `before`), taken on the same
// core just now. A single one may come out below zero, the clock's step being 42 ns: the sum is what's right.
static inline uint64_t spw_spent(uint64_t empty, uint64_t before, uint64_t after) {
    return (after - before) - (before - empty);
}

static inline bool spw_compares(uint32_t operation) {
    uint32_t op = operation & 0xff;
    return op == SPW_COMPARE || op == SPW_COMPARE_SHARED || op == SPW_COMPARE64 || op == SPW_COMPARE64_SHARED;
}

// How long before `now` somebody woke `addr`, after `since`: false when that isn't found. With several waiters at one
// address, or a wake just as this thread got going, more than one wake may be its own: the latest gives the least it
// can have waited to run, the earliest the most.
static bool spw_since_wake(uintptr_t addr, uint64_t since, uint64_t now, uint64_t *least, uint64_t *most) {
    uint32_t threads = atomic_load_explicit(&spw_taken, memory_order_relaxed);
    uint64_t latest = 0, earliest = UINT64_MAX;
    for (uint32_t i = 0; i < threads && i < SPW_THREADS; i++)
        for (int k = 0; k < SPW_LAST; k++) {
            uint64_t at = atomic_load_explicit(&spw_threads[i].last[k].at, memory_order_acquire);
            if (at < since || at > now || (at <= latest && at >= earliest)) continue;
            if (atomic_load_explicit(&spw_threads[i].last[k].addr, memory_order_acquire) != addr) continue;
            if (atomic_load_explicit(&spw_threads[i].last[k].at, memory_order_relaxed) != at) continue;
            if (at > latest) latest = at;
            if (at < earliest) earliest = at;
        }
    *least = now - latest, *most = now - earliest;
    return latest != 0;
}

__attribute__((visibility("default"))) int sp_ulock_wait(uint32_t operation, void *addr, uint64_t value, uint32_t timeout_us) {
    int saved = errno;
    spw_thread *t = spw_mine ?: spw_first();
    if (t == &spw_none) {
        errno = saved;
        return __ulock_wait(operation, addr, value, timeout_us);
    }
    // Read before the kernel does, which gives the same answer for either: so a value that changes in between, some
    // 0.1 us, counts as a wait under 2 us. The client has just read it too, so this can't be the read that crashes.
    bool compares = spw_compares(operation), wide = (operation & 0xff) >= SPW_COMPARE64, changed = false;
    if (compares && addr && !((uintptr_t)addr & (wide ? 7 : 3)))
        changed = wide ? atomic_load_explicit((_Atomic uint64_t *)addr, memory_order_relaxed) != value
                       : atomic_load_explicit((_Atomic uint32_t *)addr, memory_order_relaxed) != (uint32_t)value;
    bool look = spw_look(t);
    uint64_t c0 = look ? spw_cpu() : 0, c1 = look ? spw_cpu() : 0, start = spw_now();
    errno = saved;
    int r = __ulock_wait(operation, addr, value, timeout_us);
    saved = errno;
    uint64_t end = spw_now(), c2 = look ? spw_cpu() : 0;
    int error = r >= 0 ? 0 : operation & SPW_NO_ERRNO ? -r : saved;
    // It takes a sleep over 2 us to end: past that the value had changed back before the kernel looked.
    int kind = changed && !error && end - start < SPW_SLEEP_NS ? SPW_CHANGED : SPW_SLEPT;
    spw_add(t, SPW_CALLS + kind, 1);
    if (!compares) spw_add(t, SPW_OTHER, 1);
    if (kind == SPW_SLEPT) {
        int k = 0;
        while (k < SPW_LENGTHS - 1 && end - start >= spw_edges_us[k] * 1000ull) k++;
        spw_add(t, SPW_LENGTH + k, 1);
        if (error) spw_add(t, error == ETIMEDOUT ? SPW_TIMED_OUT : SPW_FAILED, 1);
    }
    if (look) {
        spw_add(t, SPW_LOOKS + kind, 1);
        spw_add(t, SPW_CPU + kind, spw_spent(c0, c1, c2));
        uint64_t least, most;
        if (kind == SPW_SLEPT && !error && end - start >= SPW_SLEEP_NS && spw_since_wake((uintptr_t)addr, start, end, &least, &most)) {
            spw_add(t, SPW_RUNS, 1);
            spw_add(t, SPW_RUN_LEAST, least);
            spw_add(t, SPW_RUN_MOST, most);
            if (least > 50000) spw_add(t, SPW_RUN_LONG, 1);
        }
    }
    errno = saved;
    return r;
}

__attribute__((visibility("default"))) int sp_ulock_wake(uint32_t operation, void *addr, uint64_t wake_value) {
    int saved = errno;
    spw_thread *t = spw_mine ?: spw_first();
    if (t == &spw_none) {
        errno = saved;
        return __ulock_wake(operation, addr, wake_value);
    }
    bool look = spw_look(t);
    uint64_t start = spw_now();
    // Before the call: the woken thread may be running before this one is back. No time while the address changes.
    uint32_t k = t->wakes++ % SPW_LAST;
    atomic_store_explicit(&t->last[k].at, 0, memory_order_relaxed);
    atomic_store_explicit(&t->last[k].addr, (uintptr_t)addr, memory_order_release);
    atomic_store_explicit(&t->last[k].at, start, memory_order_release);
    uint64_t c0 = look ? spw_cpu() : 0, c1 = look ? spw_cpu() : 0;
    errno = saved;
    int r = __ulock_wake(operation, addr, wake_value);
    uint64_t c2 = look ? spw_cpu() : 0, end = look ? spw_now() : 0;
    saved = errno;
    int error = r >= 0 ? 0 : operation & SPW_NO_ERRNO ? -r : saved;
    int kind = error == ENOENT ? SPW_NOBODY : SPW_WOKE;
    if (kind == SPW_NOBODY) atomic_store_explicit(&t->last[k].at, 0, memory_order_relaxed);  // it was nobody's wake
    spw_add(t, SPW_CALLS + kind, 1);
    if (operation & SPW_WAKE_ALL) spw_add(t, SPW_TO_ALL, 1);
    if (!spw_compares(operation)) spw_add(t, SPW_OTHER, 1);
    if (error && error != ENOENT) spw_add(t, SPW_FAILED, 1);
    if (look) {
        uint64_t cpu = spw_spent(c0, c1, c2);
        spw_add(t, SPW_LOOKS + kind, 1);
        spw_add(t, SPW_CPU + kind, cpu);
        spw_add(t, SPW_OFF, end - start - cpu - 2 * (c1 - c0));  // less the clock's own readings
    }
    errno = saved;
    return r;
}

// What an import of the client's is to bind to instead, NULL: what it always does. Only asked with SP_WAIT_REPORT set.
__attribute__((visibility("default"))) void *sp_wait_symbol(const char *name) {
    if (!strcmp(name, "___ulock_wait")) return (void *)sp_ulock_wait;
    if (!strcmp(name, "___ulock_wake")) return (void *)sp_ulock_wake;
    return NULL;
}

// The share of a whole in percent, and a kind's CPU time a call in us.
static double spw_part(int64_t n, int64_t of) { return of > 0 ? 100.0 * n / of : 0; }
static double spw_each(const int64_t *n, int kind) {
    return n[SPW_LOOKS + kind] ? n[SPW_CPU + kind] / 1e3 / n[SPW_LOOKS + kind] : 0;
}

static void spw_group_text(const char *name, const int64_t *n, int threads, uint64_t frames, char *out, size_t size) {
    int64_t slept = n[SPW_CALLS + SPW_SLEPT], waits = slept + n[SPW_CALLS + SPW_CHANGED];
    int64_t nobody = n[SPW_CALLS + SPW_NOBODY], wakes = nobody + n[SPW_CALLS + SPW_WOKE];
    if (!waits && !wakes) {
        snprintf(out, size, " | %s: none", name);
        return;
    }
    double cpu = 0;
    char each[SPW_KINDS][16];  // "-": none was measured
    for (int k = 0; k < SPW_KINDS; k++) {
        cpu += spw_each(n, k) * n[SPW_CALLS + k] / 1e3;
        snprintf(each[k], sizeof each[k], n[SPW_LOOKS + k] ? "%.2f" : "-", spw_each(n, k));
    }
    char lengths[64] = "", run[80] = "";
    for (int k = 0; k < SPW_LENGTHS; k++)
        snprintf(lengths + strlen(lengths), sizeof lengths - strlen(lengths), "%s%.0f", k ? "/" : "", spw_part(n[SPW_LENGTH + k], slept));
    if (n[SPW_RUNS])
        snprintf(run, sizeof run, ", woken to running %.1f-%.1f us (%.0f%% over 50)", n[SPW_RUN_LEAST] / 1e3 / n[SPW_RUNS],
                 n[SPW_RUN_MOST] / 1e3 / n[SPW_RUNS], spw_part(n[SPW_RUN_LONG], n[SPW_RUNS]));
    int64_t looks = n[SPW_LOOKS + SPW_WOKE] + n[SPW_LOOKS + SPW_NOBODY];
    snprintf(out, size, " | %s x%d: %.1f waits (%.0f%% changed; %s%%, %.0f%% timed out), %.1f wakes (%.0f%% nobody, %.0f%% all), "
             "cpu %.3f ms (wait %s, changed %s, wake %s, nobody %s us) + %.3f off core in wakes%s",
             name, threads, (double)waits / frames, spw_part(n[SPW_CALLS + SPW_CHANGED], waits), lengths, spw_part(n[SPW_TIMED_OUT], slept),
             (double)wakes / frames, spw_part(nobody, wakes), spw_part(n[SPW_TO_ALL], wakes), cpu / frames, each[SPW_SLEPT],
             each[SPW_CHANGED], each[SPW_WOKE], each[SPW_NOBODY],
             looks && n[SPW_OFF] > 0 ? n[SPW_OFF] / 1e6 / looks * wakes / frames : 0, run);
}

// Since the last call, a frame. One thread's (the stats'). Without a frame the counts are only taken off the next.
__attribute__((visibility("default"))) void sp_wait_report(uint64_t frames, void (*say)(const char *)) {
    static uint64_t before[SPW_THREADS][SPW_COUNTS];
    int64_t sum[SPW_GROUPS][SPW_COUNTS] = {{0}};
    int threads[SPW_GROUPS] = {0};
    uint32_t taken = atomic_load_explicit(&spw_taken, memory_order_relaxed);
    for (uint32_t i = 0; i < taken && i < SPW_THREADS; i++) {
        int g = atomic_load_explicit(&spw_threads[i].group, memory_order_relaxed);
        bool any = false;
        for (int k = 0; k < SPW_COUNTS; k++) {
            uint64_t now = atomic_load_explicit(&spw_threads[i].n[k], memory_order_relaxed);
            sum[g][k] += (int64_t)(now - before[i][k]);
            any |= now != before[i][k];
            before[i][k] = now;
        }
        threads[g] += any;
    }
    if (!frames) return;
    static const int order[SPW_GROUPS] = {SPW_MAIN, SPW_HIGH, SPW_REST};
    static const char *const names[SPW_GROUPS] = {[SPW_MAIN] = "main", [SPW_HIGH] = "High", [SPW_REST] = "rest"};
    char line[1600] = "waits: a frame, lengths <2/5/10/20/50/200/more us";
    int64_t other = 0, failed = 0;
    for (int o = 0; o < SPW_GROUPS; o++) {
        int g = order[o];
        size_t at = strlen(line);
        spw_group_text(names[g], sum[g], threads[g], frames, line + at, sizeof line - at);
        other += sum[g][SPW_OTHER], failed += sum[g][SPW_FAILED];
    }
    size_t at = strlen(line);
    if (other) at += (size_t)snprintf(line + at, sizeof line - at, " | %lld of another kind", other);
    if (failed) at += (size_t)snprintf(line + at, sizeof line - at, " | %lld failed", failed);
    if (taken > SPW_THREADS) snprintf(line + at, sizeof line - at, " | %u threads not counted", taken - SPW_THREADS);
    say(line);
}
#endif

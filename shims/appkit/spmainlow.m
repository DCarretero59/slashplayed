// A main thread that starts each frame on the slow cores and finishes on the fast ones if it has to, for SP_CLOCK_TRIAL.
// #included by spstats.m, before spclock.m.
//
// The main thread takes the utility class, which keeps it on the slow cores. A thread of our own raises it with a class
// override when a frame's work has gone on for a while, and the main thread ends that itself when it next waits for a
// drawable: from there on the frame's done and there's nothing to be late for. "Work" is what lies between two such waits,
// so a loading screen, a hitch, or a lock that's held for long has the main thread raised within one frame's time, and it
// stays so until a drawable is asked for again.
//
// It can't be left low. Another override holds it up from before its class goes down until the watcher runs, and again
// from before the watcher ends until the class is back: only the main thread can change its class, and it may be a while
// before it gets to it, in the background above all.
//
// An override works at once on the kernel's side (thread_policy.c), but a thread that never waits may stay on its core for
// the rest of its turn, about 7 ms on a Mac. The client's main thread waits for its workers all the time.
#include <pthread/qos.h>
#include "spmainlow.h"

static _Atomic BOOL spml_running;             // one load for each drawable when it's off
static _Atomic uint64_t spml_since;           // when this frame's work began, 0 while it waits for a drawable
static _Atomic(pthread_override_t) spml_raised;  // the watcher's override, ended by whoever takes it from here
static _Atomic uint32_t spml_after_us, spml_period_us;
static _Atomic uint32_t spml_frames, spml_raises;
static pthread_override_t spml_hold;          // the stats thread's, like the next
static pthread_t spml_watcher;

static void spml_end(void) {
    pthread_override_t o = atomic_exchange(&spml_raised, NULL);
    if (o) pthread_override_qos_class_end_np(o);
}

// From spgpu.m, around the client's wait for a drawable, on the main thread.
static void spml_waits(BOOL begins) {
    if (!atomic_load_explicit(&spml_running, memory_order_relaxed) || !pthread_main_np()) return;
    uint64_t now = sp_frame_now();
    if (!begins) {
        atomic_store(&spml_since, now);
        return;
    }
    uint64_t since = atomic_exchange(&spml_since, 0);
    spml_end();
    if (!since) return;
    atomic_fetch_add_explicit(&spml_frames, 1, memory_order_relaxed);
    double after = atomic_load_explicit(&spml_after_us, memory_order_relaxed) / 1e3;
    after = spml_adapt(after, atomic_load_explicit(&spml_period_us, memory_order_relaxed) / 1e3, (now - since) / 1e6);
    atomic_store_explicit(&spml_after_us, (uint32_t)(after * 1e3), memory_order_relaxed);
}

static void spml_sleep_until(uint64_t ns) {
    uint64_t now = sp_frame_now();
    if (ns <= now) return;
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    mach_wait_until(mach_absolute_time() + (ns - now) * tb.denom / tb.numer);
}

static void *spml_watch(void *unused) {
    (void)unused;
    pthread_setname_np("sp main raise");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    uint64_t raised = 0;  // the frame that has been
    while (atomic_load(&spml_running)) {
        uint64_t since = atomic_load(&spml_since), now = sp_frame_now();
        uint64_t after = atomic_load_explicit(&spml_after_us, memory_order_relaxed) * 1000ull;
        if (since && since != raised && now >= since + after) {
            raised = since;
            atomic_fetch_add_explicit(&spml_raises, 1, memory_order_relaxed);
            spml_end();
            atomic_store(&spml_raised, pthread_override_qos_class_start_np(sp_frame_main, QOS_CLASS_USER_INTERACTIVE, 0));
            if (atomic_load(&spml_since) != since) spml_end();  // done in the meantime
        }
        // No other frame can begin before now, nor be raised before that and its time.
        spml_sleep_until(since && since != raised ? since + after : now + MAX(after, 2000000));
    }
    return NULL;
}

// On the stats thread, in this order: hold, lower the class, run; hold, stop, give the class back, let go.
static void spml_hold_up(void) {
    if (!spml_hold) spml_hold = pthread_override_qos_class_start_np(sp_frame_main, QOS_CLASS_USER_INTERACTIVE, 0);
}
static void spml_let_go(void) {
    if (spml_hold) pthread_override_qos_class_end_np(spml_hold);
    spml_hold = NULL;
}
static BOOL spml_run(int fps) {
    double period = 1000. / fps;
    atomic_store(&spml_period_us, (uint32_t)(period * 1e3));
    atomic_store(&spml_after_us, (uint32_t)(0.6 * period * 1e3));
    atomic_store(&spml_frames, 0), atomic_store(&spml_raises, 0);
    atomic_store(&spml_since, sp_frame_now());  // as if a frame had just begun, however far it is
    atomic_store(&spml_running, YES);
    if (pthread_create(&spml_watcher, NULL, spml_watch, NULL)) {
        atomic_store(&spml_running, NO), spml_watcher = NULL;
        return NO;
    }
    return YES;
}
static void spml_stop(void) {
    atomic_store(&spml_running, NO);
    if (spml_watcher) pthread_join(spml_watcher, NULL);
    spml_watcher = NULL;
    spml_end();
}

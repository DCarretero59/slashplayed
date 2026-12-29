// SP_CLOCK_TRIAL=1, a measuring tool, off by default: how much energy does it save on a phone to have the client's threads
// on the slow cores, and are frames late for it? #included by spstats.m, after spthreads.m, whose counters it reads, and
// after sppool.m and spmainlow.m, which do the moving.
//
// It began as a hunt for what lowers the fast cores' clock, hence the name: under a 40 fps cap in a crowded place they
// run at about 4 GHz waiting for memory. Nothing an app may say about its threads did that on a phone. What did save power
// was not to use those cores. So each stats window has one policy or none (spclock.h), and a "clock trial:" line after
// its stats: and frames: lines says which.
//
// The stats thread does it all. What it changed is read back from the kernel after it's undone, and until it reads as
// before, no other policy starts.
//
// What the kernel's source says about undoing decides how it's done (thread_policy_set in xnu's thread_policy.c): any
// thread policy but the class itself takes a thread out of the QoS system for good. So the main thread only changes its
// class, which only it can do.
#include <sys/resource.h>
#include "spclock.h"

static void sp_thermal_shown_peek(int *late, int *shown);  // spthermal.m
static BOOL sp_stats_rest(uint32_t mode, double seconds);

enum { SPCK_UNDO_TRIES = 5, SPCK_UNLIMITED_FPS = 60 };
static _Atomic double spck_main_wait = 2e9;  // ns; the main thread changes its class between two pumps, a loading screen can be this long

typedef struct { sptr_ptcd main[2], pool[2]; BOOL main_ok, pool_ok; uint64_t all_nj; } spck_counts;

static int spck_on;  // 0: off; otherwise the first policy. Set before the stats thread starts
static spck_plan spck_state;
static sppl_pool spck_pool, spck_others[2];
static const char *const spck_other_names[2] = {"ThreadPool Mid", "ThreadPool Low"};
static BOOL spck_commits_changed;
static BOOL spck_main_changed;
static int spck_undo_left, spck_undo_tries;  // the policy that isn't all undone yet, 0 for none
static spck_counts spck_before, spck_after;
static BOOL spck_left;       // the policy on now was left for late frames
static BOOL spck_slipped;    // or because the main thread's class changed under it
static int spck_cap;         // the cap as the window began, 0 for none
static BOOL spck_cap_moved;  // it's another one since
static BOOL spck_low_power;  // seen on at any look
static uint64_t spck_main_tid;
static qos_class_t spck_main_class;  // the main thread's, its place in it, and the kernel's priority for it, as found
static int spck_main_relative, spck_main_priority;
static _Atomic BOOL spck_main_lower;  // what the main thread is to have, whenever it gets to it

// ---- frames without a cap, which spthermal.m doesn't follow

static _Atomic BOOL spck_unlimited;  // this window has no cap
static os_unfair_lock spck_shown_lock = OS_UNFAIR_LOCK_INIT;
static double spck_shown_last;       // under the lock, like the next two
static int spck_shown_late, spck_shown_all;
static _Atomic uint32_t spck_presents_from;  // the class of the thread that presents

static void spck_shown(double at) {
    os_unfair_lock_lock(&spck_shown_lock);
    int gap = at > 0 && spck_shown_last > 0 ? spck_gap_at_60(at - spck_shown_last) : SPCK_NO_FRAME;
    if (at > spck_shown_last) spck_shown_last = at;
    if (gap != SPCK_NO_FRAME) spck_shown_all++, spck_shown_late += gap == SPCK_LATE;
    os_unfair_lock_unlock(&spck_shown_lock);
}

// From sphover.m's present hooks, for the client's layer. It only listens: the frame is presented as it would be.
static void spck_present(id<MTLDrawable> drawable) {
    if (!spck_on) return;
    atomic_store_explicit(&spck_presents_from, qos_class_self(), memory_order_relaxed);
    if (atomic_load_explicit(&spck_unlimited, memory_order_relaxed))
        [drawable addPresentedHandler:^(id<MTLDrawable> d) { spck_shown(d.presentedTime); }];
}

static void spck_peek(int *late, int *shown) {
    if (!atomic_load_explicit(&spck_unlimited, memory_order_relaxed)) {
        sp_thermal_shown_peek(late, shown);
        return;
    }
    os_unfair_lock_lock(&spck_shown_lock);
    *late = spck_shown_late, *shown = spck_shown_all;
    os_unfair_lock_unlock(&spck_shown_lock);
}

// ---- what the threads used

static BOOL spck_add_counts(uint64_t tid, sptr_ptcd sum[2]) {
    sptr_ptc c = {0};
    int got = proc_pidinfo(getpid(), SPTR_PROC_PIDTHREADCOUNTS, tid, &c, sizeof c);
    if (got < (int)(8 + 2 * sizeof(sptr_ptcd)) || c.ptc_len < 2) return NO;
    for (int i = 0; i < 2; i++) {
        sum[i].instructions += c.ptc_counts[i].instructions, sum[i].cycles += c.ptc_counts[i].cycles;
        sum[i].user_time_mach += c.ptc_counts[i].user_time_mach, sum[i].system_time_mach += c.ptc_counts[i].system_time_mach;
        sum[i].energy_nj += c.ptc_counts[i].energy_nj;
    }
    return YES;
}

static spck_counts spck_read_counts(void) {
    __block spck_counts c = {0};
    __block int threads = 0, read = 0;
    c.main_ok = spck_add_counts(spck_main_tid, c.main);
    sppl_each(SPPL_NAME, ^(thread_act_t port, uint64_t tid, const thread_extended_info_data_t *x) {
        (void)port, (void)x;
        threads++, read += spck_add_counts(tid, c.pool);
    });
    c.pool_ok = threads && read == threads;
    struct rusage_info_v6 r = {0};
    if (!proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&r)) c.all_nj = r.ri_energy_nj;
    return c;
}

static double spck_nj(const sptr_ptcd a[2], const sptr_ptcd b[2]) {
    return (double)(b[0].energy_nj - a[0].energy_nj) + (double)(b[1].energy_nj - a[1].energy_nj);
}

// "all 31.2 mJ/frame, 6.0 of it neither": the app's, and what's neither the main thread's nor the pool's.
static NSString *spck_rest_text(const spck_counts *a, const spck_counts *b, uint64_t frames) {
    double all = (double)b->all_nj - (double)a->all_nj;
    if (!frames || all <= 0 || !a->main_ok || !b->main_ok || !a->pool_ok || !b->pool_ok) return @"all ?";
    return [NSString stringWithFormat:@"all %.1f mJ/frame, %.1f of it neither", all / 1e6 / frames,
            (all - spck_nj(a->main, b->main) - spck_nj(a->pool, b->pool)) / 1e6 / frames];
}

// "main 15.2 ms/frame, 86% fast at 4.11 GHz, 1.1 per cycle, 19.7 mJ/frame"
static NSString *spck_counts_text(const char *who, BOOL ok, const sptr_ptcd a[2], const sptr_ptcd b[2], uint64_t frames) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    double ms[2], per_ms = (double)tb.numer / tb.denom / 1e6;
    for (int i = 0; i < 2; i++) {
        uint64_t was = a[i].user_time_mach + a[i].system_time_mach, now = b[i].user_time_mach + b[i].system_time_mach;
        if (now < was || b[i].cycles < a[i].cycles || b[i].instructions < a[i].instructions || b[i].energy_nj < a[i].energy_nj)
            ok = NO;  // a pool thread ended and another took its place
        ms[i] = (now - was) * per_ms;
    }
    if (!ok || !frames || ms[0] + ms[1] <= 0) return [NSString stringWithFormat:@"%s ?", who];
    double cycles = b[0].cycles - a[0].cycles, instructions = b[0].instructions - a[0].instructions;
    double mj = (b[0].energy_nj - a[0].energy_nj + b[1].energy_nj - a[1].energy_nj) / 1e6;
    return [NSString stringWithFormat:@"%s %.1f ms/frame, %.0f%% fast at %s GHz, %s per cycle, %s mJ/frame", who, (ms[0] + ms[1]) / frames,
            100 * ms[0] / (ms[0] + ms[1]), spf_num(ms[0] > 0 && cycles > 0, ms[0] > 0 ? cycles / ms[0] / 1e6 : 0, 2).s,
            spf_num(cycles > 0, cycles > 0 ? instructions / cycles : 0, 1).s, spf_num(mj > 0, mj / frames, 1).s];
}

// ---- the main thread's class

// On the main thread. It does what's wanted now, not when it was asked for, so a late one can't undo an undo.
static void spck_main_do(void) {
    BOOL lower = atomic_load_explicit(&spck_main_lower, memory_order_acquire);
    pthread_set_qos_class_self_np(lower ? QOS_CLASS_UTILITY : spck_main_class, lower ? 0 : spck_main_relative);
}

static BOOL spck_main_has(qos_class_t qos, int relative) {
    qos_class_t q = QOS_CLASS_UNSPECIFIED;
    int r = 0;
    return !pthread_get_qos_class_np(sp_frame_main, &q, &r) && q == qos && r == relative;
}

static BOOL spck_main_set(BOOL lower) {
    atomic_store_explicit(&spck_main_lower, lower, memory_order_release);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    // A block of the run loop's, not the main queue's: libdispatch gives the thread its old class back after those.
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
        spck_main_do();
        dispatch_semaphore_signal(done);
    });
    CFRunLoopWakeUp(CFRunLoopGetMain());
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)spck_main_wait));
    return lower ? spck_main_has(QOS_CLASS_UTILITY, 0) : spck_main_has(spck_main_class, spck_main_relative);
}

static BOOL spck_never;  // what's in the way of a policy won't change in this run

static NSString *spck_main_low(int fps) {
    spck_main_class = QOS_CLASS_UNSPECIFIED, spck_main_relative = 0;
    pthread_get_qos_class_np(sp_frame_main, &spck_main_class, &spck_main_relative);
    spck_never = spck_main_class == QOS_CLASS_UNSPECIFIED;
    if (spck_never) return @"the main thread has no class to give back (SP_MAIN_QOS=1 keeps it)";
    thread_extended_info_data_t x;
    if (!sppl_info(pthread_mach_thread_np(sp_frame_main), &x)) return @"the main thread's priority can't be read";
    spck_main_priority = x.pth_priority;
    spck_main_changed = YES;
    spml_hold_up();
    if (!spck_main_set(YES)) return @"the main thread didn't take the class";
    if (!spml_run(fps)) return @"no thread to raise the main thread with";
    spml_let_go();
    return nil;
}

// NO: it stays held up, on the fast cores, until this is called again and succeeds.
static BOOL spck_main_back(void) {
    spml_hold_up();
    spml_stop();
    if (!spck_main_set(NO)) return NO;
    spml_let_go();
    thread_extended_info_data_t x;
    thread_act_t port = pthread_mach_thread_np(sp_frame_main);
    return sppl_info(port, &x) && sppl_has(port, x.pth_policy, spck_main_priority);
}

// ---- the rest: what still keeps a fast core busy once the main thread and the pool have left them

// libspMetal's, which has its own way to change it and back at once. NO: it can't here.
static BOOL spck_commits(BOOL low) {
    static BOOL (*set)(BOOL);
    if (!set) set = (BOOL (*)(BOOL))dlsym(RTLD_DEFAULT, "sp_metal_commits_low");
    return set && set(low);
}

static NSString *spck_rest_low(int priority) {
    for (int i = 0; i < 2; i++) {
        NSString *problem = sppl_lower(&spck_others[i], spck_other_names[i], priority);
        if (!problem || problem == SPPL_NONE) continue;  // the client makes these when it needs them
        spck_never = spck_others[i].never;
        return problem;
    }
    // The client has made its queue long before the first policy, so this won't change.
    if (!spck_commits(YES)) return spck_never = YES, @"Metal's commit queue can't be changed";
    spck_commits_changed = YES;
    return nil;
}

// ---- on and off

// Why the policy isn't on, or nil. What it did before it failed is still to be undone.
static NSString *spck_apply(const spck_policy *p, int fps) {
    NSString *problem = p->pool ? sppl_lower(&spck_pool, SPPL_NAME, p->pool) : nil;
    spck_never = p->pool && spck_pool.never;
    if (!problem && p->rest_low) problem = spck_rest_low(p->pool);
    return problem ?: p->main_low ? spck_main_low(fps) : nil;
}

// Undoes whatever is still changed; YES once the kernel says all of it is as it was. Safe to call again.
static BOOL spck_undo(void) {
    if (spck_commits_changed) spck_commits(NO), spck_commits_changed = NO;
    BOOL pools = sppl_restore(&spck_pool);
    for (int i = 0; i < 2; i++) if (!sppl_restore(&spck_others[i])) pools = NO;
    if (spck_main_changed && spck_main_back()) spck_main_changed = NO;
    return pools && !spck_main_changed;
}

// ---- the windows, on the stats thread

static void spck_look(void) {
    if (spck_cap != sp_thermal_current_effective_fps()) spck_cap_moved = YES;
    if (NSProcessInfo.processInfo.lowPowerModeEnabled) spck_low_power = YES;
}

static void spck_window_begin(void) {
    spck_cap = sp_thermal_current_effective_fps(), spck_cap_moved = spck_low_power = spck_left = spck_slipped = NO;
    atomic_store_explicit(&spck_unlimited, !spck_cap, memory_order_relaxed);
    os_unfair_lock_lock(&spck_shown_lock);
    spck_shown_late = spck_shown_all = 0;
    os_unfair_lock_unlock(&spck_shown_lock);
    spck_look();
    spck_before = spck_read_counts();
}

// sp_stats_rest with a look every second, baseline or not, so both have the same wakeups. YES ends the window: the app's
// mode changed, or the policy on now is to be left at once.
static BOOL spck_rest(uint32_t mode, double seconds) {
    for (double left = seconds; left > 0; left -= 1) {
        if (sp_stats_rest(mode, MIN(left, 1))) return YES;
        spck_look();
        if (!spck_state.now) continue;
        int late, shown;
        spck_peek(&late, &shown);
        if (spck_cap_moved || spck_low_power) return YES;
        if (spck_main_changed && !spck_main_has(QOS_CLASS_UTILITY, 0)) return spck_slipped = YES;
        if (spck_leave(late, spck_cap ?: SPCK_UNLIMITED_FPS)) return spck_left = YES;
    }
    return NO;
}

// Before the window's lines, which start the counts again and take a while: the policy is undone first of all.
static spck_window spck_window_end(double secs, BOOL play) {
    spck_look();
    // The tests' second is shorter.
    spck_window w = {.secs = secs * 1e9 / sp_stats_second, .fps = spck_cap_moved ? 0 : spck_cap ?: SPCK_UNLIMITED_FPS,
                     .left = spck_left, .slipped = spck_slipped, .play = play && !spck_low_power};
    spck_peek(&w.late, &w.shown);
    spck_after = spck_read_counts();
    if (spck_state.now && !spck_undo()) spck_undo_left = spck_state.now, spck_undo_tries = 0;
    return w;
}

// Turns the next policy on, or the one after it when that one can't be used; returns the one that's on. One that only can't be
// for now (no pool yet, or a thread with a waiting one's priority) has its next turn like any other.
static int spck_begin(int next, const spck_window *w, NSMutableString *line) {
    for (int tried = 0; next && tried < SPCK_COUNT; tried++) {
        NSString *problem = spck_apply(&spck_policies[next], w->fps);
        if (!problem) return next;
        [line appendFormat:@" | %d \"%s\" can't be used%s: %@", next, spck_policies[next].name, spck_never ? "" : " this time", problem];
        if (spck_never) spck_drop(&spck_state, next);
        spck_state.now = 0;
        if (!spck_undo()) {
            spck_undo_left = next, spck_undo_tries = 0;
            return 0;
        }
        next = spck_next(&spck_state, w);
    }
    return spck_state.now = 0;
}

// After the window's lines: its own, and the next window's policy.
static void spck_turn(const spck_window *w, uint64_t frames, BOOL playing) {
    int was = spck_state.now;
    NSMutableString *line = [NSMutableString stringWithFormat:@"clock trial: %d \"%s\", %.1f s, cap %d fps, late %d of %d", was,
                             spck_policies[was].name, w->secs, w->fps, w->late, w->shown];
    if (w->shown) [line appendFormat:@" (%.1f%%)", 100.0 * w->late / w->shown];
    if (w->fps && !spck_cap) [line appendString:@", no cap"];
    [line appendFormat:@" | %@ | %@ | %@ | presents from 0x%x",
     spck_counts_text("main", spck_before.main_ok && spck_after.main_ok, spck_before.main, spck_after.main, frames),
     spck_counts_text("pool", spck_before.pool_ok && spck_after.pool_ok, spck_before.pool, spck_after.pool, frames),
     spck_rest_text(&spck_before, &spck_after, frames), atomic_load_explicit(&spck_presents_from, memory_order_relaxed)];
    if (spck_policies[was].main_low)
        [line appendFormat:@" | main raised in %u of %u frames, now after %.1f ms", atomic_load(&spml_raises), atomic_load(&spml_frames),
         atomic_load(&spml_after_us) / 1e3];

    // A baseline that isn't one: something of the last policy is still on. The turn isn't used up.
    if (!was && spck_undo_left) {
        if (spck_undo()) {
            spck_undo_left = 0;
            [line appendString:@" | undone now | next: 0 \"baseline\""];
        } else if (playing && ++spck_undo_tries >= SPCK_UNDO_TRIES) {
            // Not in the background, where the main thread may not run at all.
            spck_on = 0;
            [line appendString:@" | STOPPED: a policy couldn't be undone, start the app again"];
        } else {
            [line appendString:@" | NOT all undone yet | next: 0 \"baseline\""];
        }
        sp_stats_say(line.UTF8String);
        return;
    }
    int next = spck_next(&spck_state, w);
    if (was) {
        if (w->slipped) [line appendString:@" | LEFT: the main thread's class changed, not used again"];
        else if (w->left || spck_too_late(w->late, w->shown))
            [line appendFormat:@" | LEFT: too many late frames, %s", spck_state.dropped[was] ? "not used again" : "tried once more"];
        [line appendString:spck_undo_left ? @" | NOT all undone yet" : @" | undone"];
    } else if (!next) {
        const char *unfit = spck_unfit(w);
        [line appendFormat:@" | no policy next: %s", unfit ?: "none is left"];
    } else {
        next = spck_begin(next, w, line);
    }
    [line appendFormat:@" | next: %d \"%s\"", next, spck_policies[next].name];
    sp_stats_say(line.UTF8String);
}

// On the main thread, before the stats thread starts.
static void spck_start(void) {
    const char *v = getenv("SP_CLOCK_TRIAL"), *queue = getenv("SP_CAP_QUEUE");
    int first = spck_parse(v);
    if (!first) return;
    if (queue && !strcasecmp(queue, "ab")) {
        sp_stats_say("clock trial: off, SP_CAP_QUEUE=ab changes the same windows");
        return;
    }
    spck_main_tid = sppl_tid(pthread_mach_thread_np(pthread_self()));
    spck_state.turn = spck_on = first;
    sp_stats_say([NSString stringWithFormat:@"clock trial: on, %d policies, the first \"%s\", every other window a baseline",
                  SPCK_COUNT, spck_policies[first].name].UTF8String);
}

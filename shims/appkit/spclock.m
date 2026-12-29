// SP_CLOCK_TRIAL=1, a measuring tool, off by default: does anything an app may say about its own threads bring the
// fast cores' clock down under a frame rate cap? #included by spstats.m, after spthreads.m, whose counters it reads.
//
// A crowded place at a 40 fps cap has the iPhone's fast cores at about 4 GHz waiting for memory, for twice the power the
// same work takes at under 2 GHz. So each stats window has one policy or none (spclock.h), and a "clock trial:" line
// after its stats: and frames: lines says which.
//
// What the kernel's source says about undoing decides what's here (thread_policy_set in xnu's thread_policy.c). Any
// thread policy but the class itself, the latency and throughput tiers too, takes a thread out of the QoS system for
// good. So the main thread only changes its class, which only it can do; the tier is the whole app's, which leaves every
// thread's class alone; and the pool's priority is only touched when those threads have no class to lose, as the
// client's own pthread_setschedparam leaves them. The latency tier isn't used: it makes every timer in the app coarser,
// the audio's and the frame pacer's included.
//
// The stats thread does it all. What it changed is remembered and read back from the kernel after it's undone, and
// until it reads as before, no other policy starts.
#include <mach/task_policy.h>
#include <pthread/qos.h>
#include "spclock.h"

static void sp_thermal_shown_peek(int *late, int *shown);  // spthermal.m
static BOOL sp_stats_rest(uint32_t mode, double seconds);

#define SPCK_POOL "ThreadPool High"
enum { SPCK_POOL_MOST = 8, SPCK_UNDO_TRIES = 5 };
#define SPCK_MAIN_WAIT_S 2.0  // the main thread changes its class between two pumps; a loading screen can be this long

typedef struct {
    uint64_t tid;
    int policy, priority;  // libpthread's, as the client set them
    int kernel_policy;     // the kernel's name for that policy
    BOOL changed;
} spck_thread;

typedef struct { sptr_ptcd main[2], pool[2]; BOOL main_ok, pool_ok; } spck_counts;

static int spck_on;  // 0: off; otherwise the first policy. Set before the stats thread starts
static spck_plan spck_state;
static spck_thread spck_pool[SPCK_POOL_MOST];
static int spck_pools;
static struct task_qos_policy spck_tier_was;
static BOOL spck_tier_changed, spck_main_changed;
static int spck_undo_left, spck_undo_tries;  // the policy that isn't all undone yet, 0 for none
static spck_counts spck_before, spck_after;
static BOOL spck_left;       // the policy on now was left for late frames
static BOOL spck_slipped;    // or because the main thread's class changed under it
static int spck_cap;         // the cap as the window began, 0 once it changed
static BOOL spck_low_power;  // seen on at any look
static uint64_t spck_main_tid;
static qos_class_t spck_main_class;  // the main thread's, and its place in it, as the stats thread found them
static int spck_main_relative;
static _Atomic BOOL spck_main_lower;  // what the main thread is to have, whenever it gets to it

// ---- what the threads have

static BOOL spck_info(thread_act_t port, thread_extended_info_data_t *x) {
    mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    return thread_info(port, THREAD_EXTENDED_INFO, (thread_info_t)x, &n) == KERN_SUCCESS;
}

static uint64_t spck_tid(thread_act_t port) {
    thread_identifier_info_data_t id;
    mach_msg_type_number_t n = THREAD_IDENTIFIER_INFO_COUNT;
    return thread_info(port, THREAD_IDENTIFIER_INFO, (thread_info_t)&id, &n) == KERN_SUCCESS ? id.thread_id : 0;
}

static void spck_each_pool_thread(void (^use)(thread_act_t port, uint64_t tid, const thread_extended_info_data_t *x)) {
    thread_act_array_t list = NULL;
    mach_msg_type_number_t n = 0;
    if (task_threads(mach_task_self(), &list, &n) != KERN_SUCCESS) return;
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        thread_extended_info_data_t x;
        if (spck_info(list[i], &x) && !strncmp(x.pth_name, SPCK_POOL, strlen(SPCK_POOL))) use(list[i], spck_tid(list[i]), &x);
        mach_port_deallocate(mach_task_self(), list[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)list, n * sizeof *list);
}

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
    spck_each_pool_thread(^(thread_act_t port, uint64_t tid, const thread_extended_info_data_t *x) {
        (void)port, (void)x;
        threads++, read += spck_add_counts(tid, c.pool);
    });
    c.pool_ok = threads && read == threads;
    return c;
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
    pthread_set_qos_class_self_np(lower ? QOS_CLASS_DEFAULT : spck_main_class, lower ? 0 : spck_main_relative);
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
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SPCK_MAIN_WAIT_S * sp_stats_second)));
    return lower ? spck_main_has(QOS_CLASS_DEFAULT, 0) : spck_main_has(spck_main_class, spck_main_relative);
}

// ---- on and off

static BOOL spck_tier_get(struct task_qos_policy *q) {
    mach_msg_type_number_t n = TASK_QOS_POLICY_COUNT;
    boolean_t standard = FALSE;
    return task_policy_get(mach_task_self(), TASK_BASE_QOS_POLICY, (task_policy_t)q, &n, &standard) == KERN_SUCCESS && !standard;
}

static BOOL spck_tier_set(const struct task_qos_policy *q) {
    struct task_qos_policy want = *q, has;
    return task_policy_set(mach_task_self(), TASK_BASE_QOS_POLICY, (task_policy_t)&want, TASK_QOS_POLICY_COUNT) == KERN_SUCCESS &&
           spck_tier_get(&has) && has.task_latency_qos_tier == want.task_latency_qos_tier &&
           has.task_throughput_qos_tier == want.task_throughput_qos_tier;
}

// Whether the kernel has that for the thread. A thread that holds a lock a higher one waits for has that one's priority
// until it lets go, so a wrong one is read again for a while.
static BOOL spck_thread_has(thread_act_t port, int policy, int priority) {
    for (int i = 0; i < 20; i++) {
        thread_extended_info_data_t x;
        if (!spck_info(port, &x)) return NO;
        if (x.pth_policy == policy && x.pth_priority == priority) return YES;
        usleep(1000);
    }
    return NO;
}

// Why the pool's priority couldn't be set, or nil.
static NSString *spck_pool_lower(int priority) {
    __block NSString *problem = nil;
    spck_pools = 0;
    spck_each_pool_thread(^(thread_act_t port, uint64_t tid, const thread_extended_info_data_t *x) {
        if (problem) return;
        if (!tid || spck_pools == SPCK_POOL_MOST) { problem = @"more pool threads than expected"; return; }
        pthread_t t = pthread_from_mach_thread_np(port);
        struct sched_param param;
        int policy;
        qos_class_t qos = QOS_CLASS_UNSPECIFIED;
        if (!t || pthread_getschedparam(t, &policy, &param)) { problem = @"a pool thread is ending"; return; }
        if (pthread_get_qos_class_np(t, &qos, NULL) || qos != QOS_CLASS_UNSPECIFIED) {
            problem = [NSString stringWithFormat:@"a pool thread has a class (0x%x), which couldn't be given back", (unsigned)qos];
            return;
        }
        spck_thread *s = &spck_pool[spck_pools++];
        *s = (spck_thread){tid, policy, param.sched_priority, x->pth_policy, YES};
        param.sched_priority = priority;
        if (pthread_setschedparam(t, policy, &param) || !spck_thread_has(port, x->pth_policy, priority))
            problem = @"a pool thread's priority wasn't taken";
    });
    return problem ?: spck_pools ? problem : @"no pool threads";
}

// Every pool thread that was changed and still lives has what it had. One the client has set since is the client's.
static BOOL spck_pool_restore(int priority) {
    __block BOOL all = YES;
    __block uint32_t seen = 0;
    spck_each_pool_thread(^(thread_act_t port, uint64_t tid, const thread_extended_info_data_t *x) {
        (void)x;
        for (int i = 0; i < spck_pools; i++) {
            spck_thread *s = &spck_pool[i];
            if (s->tid != tid || !s->changed) continue;
            seen |= 1u << i;
            pthread_t t = pthread_from_mach_thread_np(port);
            struct sched_param param;
            int policy;
            if (!t || pthread_getschedparam(t, &policy, &param)) continue;  // ending
            if (policy != s->policy || (param.sched_priority != priority && param.sched_priority != s->priority)) {
                s->changed = NO;
                continue;
            }
            param.sched_priority = s->priority;
            if (!pthread_setschedparam(t, s->policy, &param) && spck_thread_has(port, s->kernel_policy, s->priority))
                s->changed = NO;
            else
                all = NO;
        }
    });
    for (int i = 0; i < spck_pools; i++) if (!(seen & 1u << i)) spck_pool[i].changed = NO;  // it has ended
    if (all) spck_pools = 0;
    return all;
}

// Why the policy isn't on, or nil. What it did before it failed is still to be undone.
static NSString *spck_apply(const spck_policy *p) {
    if (p->main == SPCK_MAIN_DEFAULT) {
        spck_main_class = QOS_CLASS_UNSPECIFIED, spck_main_relative = 0;
        pthread_get_qos_class_np(sp_frame_main, &spck_main_class, &spck_main_relative);
        if (spck_main_class == QOS_CLASS_UNSPECIFIED) return @"the main thread has no class to give back (SP_MAIN_QOS=1 keeps it)";
        spck_main_changed = YES;
        if (!spck_main_set(YES)) return @"the main thread didn't take the class";
    }
    if (p->pool) {
        NSString *problem = spck_pool_lower(p->pool);
        if (problem) return problem;
    }
    if (p->tier) {
        if (!spck_tier_get(&spck_tier_was)) return @"the app's tier can't be read";
        spck_tier_changed = YES;
        struct task_qos_policy q = spck_tier_was;
        q.task_throughput_qos_tier = THROUGHPUT_QOS_TIER_0 + p->tier;
        if (!spck_tier_set(&q)) return @"the app's tier wasn't taken";
    }
    return nil;
}

// Undoes whatever is still changed; YES once the kernel says all of it is as it was. Safe to call again.
static BOOL spck_undo(const spck_policy *p) {
    if (spck_pools) spck_pool_restore(p->pool);
    if (spck_tier_changed && spck_tier_set(&spck_tier_was)) spck_tier_changed = NO;
    if (spck_main_changed && spck_main_set(NO)) spck_main_changed = NO;
    return !spck_pools && !spck_tier_changed && !spck_main_changed;
}

// ---- the windows, on the stats thread

static void spck_look(void) {
    if (spck_cap != sp_thermal_current_effective_fps()) spck_cap = 0;
    if (NSProcessInfo.processInfo.lowPowerModeEnabled) spck_low_power = YES;
}

static void spck_window_begin(void) {
    spck_cap = sp_thermal_current_effective_fps(), spck_low_power = spck_left = spck_slipped = NO;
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
        sp_thermal_shown_peek(&late, &shown);
        if (!spck_cap || spck_low_power) return YES;
        if (spck_main_changed && !spck_main_has(QOS_CLASS_DEFAULT, 0)) return spck_slipped = YES;
        if (spck_leave(late, spck_cap)) return spck_left = YES;
    }
    return NO;
}

// Before the window's lines, which start the counts again and take a while: the policy is undone first of all.
static spck_window spck_window_end(double secs, BOOL play) {
    spck_look();
    // The tests' second is shorter.
    spck_window w = {.secs = secs * 1e9 / sp_stats_second, .fps = spck_cap, .left = spck_left || spck_slipped, .play = play && !spck_low_power};
    sp_thermal_shown_peek(&w.late, &w.shown);
    spck_after = spck_read_counts();
    if (spck_state.now && !spck_undo(&spck_policies[spck_state.now])) spck_undo_left = spck_state.now, spck_undo_tries = 0;
    return w;
}

// Turns the next policy on, or the one after it when that one can't be used here; returns the one that's on.
static int spck_begin(int next, const spck_window *w, NSMutableString *line) {
    while (next) {
        NSString *problem = spck_apply(&spck_policies[next]);
        if (!problem) return next;
        [line appendFormat:@" | %d \"%s\" can't be used: %@", next, spck_policies[next].name, problem];
        spck_drop(&spck_state, next);
        spck_state.now = 0;
        if (!spck_undo(&spck_policies[next])) {
            spck_undo_left = next, spck_undo_tries = 0;
            return 0;
        }
        next = spck_next(&spck_state, w);
    }
    return 0;
}

// After the window's lines: its own, and the next window's policy.
static void spck_turn(const spck_window *w, uint64_t frames, BOOL playing) {
    int was = spck_state.now;
    NSMutableString *line = [NSMutableString stringWithFormat:@"clock trial: %d \"%s\", %.1f s, cap %d fps, late %d of %d", was,
                             spck_policies[was].name, w->secs, w->fps, w->late, w->shown];
    if (w->shown) [line appendFormat:@" (%.1f%%)", 100.0 * w->late / w->shown];
    [line appendFormat:@" | %@ | %@",
     spck_counts_text("main", spck_before.main_ok && spck_after.main_ok, spck_before.main, spck_after.main, frames),
     spck_counts_text("pool", spck_before.pool_ok && spck_after.pool_ok, spck_before.pool, spck_after.pool, frames)];

    // A baseline that isn't one: something of the last policy is still on. The turn isn't used up.
    if (!was && spck_undo_left) {
        if (spck_undo(&spck_policies[spck_undo_left])) {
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
        if (spck_state.dropped[was]) [line appendFormat:@" | LEFT: %s, not used again",
                                              spck_slipped ? "the main thread's class changed" : "too many late frames"];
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
    spck_main_tid = spck_tid(pthread_mach_thread_np(pthread_self()));
    spck_state.turn = spck_on = first;
    sp_stats_say([NSString stringWithFormat:@"clock trial: on, %d policies, the first \"%s\", every other window a baseline; needs a frame rate cap",
                  SPCK_COUNT, spck_policies[first].name].UTF8String);
}

// SP_POOL_CORES=1, off by default: under a frame rate cap, the client's five "ThreadPool High" threads run at the utility
// class's priority, which keeps them on the slow cores. #included by spstats.m, after spthreads.m.
//
// They do a part of every frame that has time to spare under a cap, and the client gives them nearly the main thread's
// priority, so iOS runs a third of it on the fast cores, at several times the energy. They get their own priority back
// whenever the time isn't there: loading, a hitch, late frames, no cap, Low Power Mode, or another app in front
// (sppool.h has the rules).
//
// Setting a thread's priority takes it out of its class for good, so only threads that have none are touched, as the
// client's own pthread_setschedparam leaves these.
#include <os/lock.h>
#include "sppool.h"

#define SPPL_NAME "ThreadPool High"
#define SPPL_PRIORITY 20  // the kernel's for the utility class
enum { SPPL_MOST = 8 };

typedef struct {
    uint64_t tid;
    int policy, priority;  // libpthread's, as the client set them
    int kernel_policy;     // the kernel's name for that policy
} sppl_thread;

typedef struct {
    sppl_thread was[SPPL_MOST];  // the threads that are lowered
    int count, priority;         // how many, and to what
    const char *name;            // of which pool
    BOOL never;                  // they couldn't be, and that won't change
} sppl_pool;

// ---- the threads' priorities; one caller at a time for each sppl_pool

static BOOL sppl_info(thread_act_t port, thread_extended_info_data_t *x) {
    mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    return thread_info(port, THREAD_EXTENDED_INFO, (thread_info_t)x, &n) == KERN_SUCCESS;
}

static uint64_t sppl_tid(thread_act_t port) {
    thread_identifier_info_data_t id;
    mach_msg_type_number_t n = THREAD_IDENTIFIER_INFO_COUNT;
    return thread_info(port, THREAD_IDENTIFIER_INFO, (thread_info_t)&id, &n) == KERN_SUCCESS ? id.thread_id : 0;
}

static void sppl_each(const char *name, void (^use)(thread_act_t port, uint64_t tid, const thread_extended_info_data_t *x)) {
    thread_act_array_t list = NULL;
    mach_msg_type_number_t n = 0;
    if (task_threads(mach_task_self(), &list, &n) != KERN_SUCCESS) return;
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        thread_extended_info_data_t x;
        if (sppl_info(list[i], &x) && !strncmp(x.pth_name, name, strlen(name))) use(list[i], sppl_tid(list[i]), &x);
        mach_port_deallocate(mach_task_self(), list[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)list, n * sizeof *list);
}

// Whether the kernel has that for the thread. A thread that holds a lock a higher one waits for has that one's priority
// until it lets go, so a wrong one is read again for a while.
static BOOL sppl_has(thread_act_t port, int policy, int priority) {
    for (int i = 0; i < 20; i++) {
        thread_extended_info_data_t x;
        if (!sppl_info(port, &x)) return NO;
        if (x.pth_policy == policy && x.pth_priority == priority) return YES;
        usleep(1000);
    }
    return NO;
}

static NSString *const SPPL_NONE = @"no pool threads";

// Why the pool with that name couldn't be lowered, or nil. What was done before that is in *p, for sppl_restore.
static NSString *sppl_lower(sppl_pool *p, const char *name, int priority) {
    __block NSString *problem = nil;
    p->count = 0, p->priority = priority, p->name = name, p->never = NO;
    sppl_each(name, ^(thread_act_t port, uint64_t tid, const thread_extended_info_data_t *x) {
        if (problem) return;
        if (p->count == SPPL_MOST) { problem = @"more pool threads than expected", p->never = YES; return; }
        pthread_t t = pthread_from_mach_thread_np(port);
        struct sched_param param;
        int policy;
        qos_class_t qos = QOS_CLASS_UNSPECIFIED;
        if (!tid || !t || pthread_getschedparam(t, &policy, &param)) { problem = @"a pool thread is ending"; return; }
        if (pthread_get_qos_class_np(t, &qos, NULL) || qos != QOS_CLASS_UNSPECIFIED) {
            problem = [NSString stringWithFormat:@"a pool thread has a class (0x%x), which couldn't be given back", (unsigned)qos];
            p->never = YES;
            return;
        }
        if (param.sched_priority <= priority) return;  // low already
        p->was[p->count++] = (sppl_thread){tid, policy, param.sched_priority, x->pth_policy};
        param.sched_priority = priority;
        if (pthread_setschedparam(t, policy, &param) || !sppl_has(port, x->pth_policy, priority))
            problem = @"a pool thread's priority wasn't taken";
    });
    return problem ?: p->count ? nil : SPPL_NONE;
}

// YES once every lowered thread that still lives has what it had. One the client has set since is the client's, and
// stays. Those it couldn't give back stay in *p, for another try.
static BOOL sppl_restore(sppl_pool *p) {
    sppl_pool was = *p;
    __block int left = 0;
    if (!was.count) return YES;
    sppl_each(was.name, ^(thread_act_t port, uint64_t tid, const thread_extended_info_data_t *x) {
        (void)x;
        for (int i = 0; i < was.count; i++) {
            const sppl_thread *s = &was.was[i];
            if (s->tid != tid) continue;
            pthread_t t = pthread_from_mach_thread_np(port);
            struct sched_param param;
            int policy;
            if (!t || pthread_getschedparam(t, &policy, &param)) return;  // ending
            if (policy != s->policy || (param.sched_priority != was.priority && param.sched_priority != s->priority)) return;
            param.sched_priority = s->priority;
            if (pthread_setschedparam(t, s->policy, &param) || !sppl_has(port, s->kernel_policy, s->priority)) p->was[left++] = *s;
            return;
        }
    });
    p->count = left;
    return !left;
}

// ---- SP_POOL_CORES

static _Atomic BOOL sppl_on;  // set before the first frame; off again if it can't be done here
static os_unfair_lock sppl_lock = OS_UNFAIR_LOCK_INIT;
static sppl_state sppl_now;            // under the lock
static dispatch_queue_t sppl_queue;    // the threads are only touched here, in the order of the steps
static dispatch_source_t sppl_timer;   // on while the pool is low
static sppl_pool sppl_lowered;         // sppl_queue's, like the next two
static double sppl_low_since;
static int sppl_refusals;
enum { SPPL_REFUSALS_SAID = 3 };

static double sppl_seconds(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

static BOOL sppl_allowed(void) {
    return sp_thermal_current_effective_fps() > 0 && (atomic_load_explicit(&sp_stats_mode, memory_order_acquire) & 3) == SP_MODE_ACTIVE &&
           !NSProcessInfo.processInfo.lowPowerModeEnabled;
}

// Most of what can be in the way passes by itself: the client has no pool yet, one of its threads is ending, or has a
// waiting one's priority for a moment. That's tried again after the wait that late frames have.
static void sppl_not_lowered(NSString *problem) {
    if (sppl_lowered.never) sppl_on = NO;
    sppl_restore(&sppl_lowered);  // sppl_tick goes on with what's left
    os_unfair_lock_lock(&sppl_lock);
    sppl_refused(&sppl_now, sppl_seconds());
    int wait = sppl_now.wait;
    os_unfair_lock_unlock(&sppl_lock);
    if (!sppl_on) sp_stats_say([NSString stringWithFormat:@"pool: left as it is: %@", problem].UTF8String);
    else if (++sppl_refusals <= SPPL_REFUSALS_SAID)
        sp_stats_say([NSString stringWithFormat:@"pool: not lowered, again in %d s: %@", wait, problem].UTF8String);
}

static void sppl_apply(sppl_step step, const char *why) {
    if (step == SPPL_KEEP) return;
    dispatch_async(sppl_queue, ^{
        if (step == SPPL_LOWER && sppl_on) {
            NSString *problem = sppl_lowered.count && !sppl_restore(&sppl_lowered) ? @"not all of it has its own priority back yet" : nil;
            if (!problem && sppl_allowed()) problem = sppl_lower(&sppl_lowered, SPPL_NAME, SPPL_PRIORITY);
            if (problem) {
                sppl_not_lowered(problem);
            } else if (sppl_lowered.count) {
                sppl_low_since = sppl_seconds();
                sp_stats_say([NSString stringWithFormat:@"pool: %d threads to the slow cores", sppl_lowered.count].UTF8String);
            }
        } else if (step == SPPL_RAISE && sppl_lowered.count) {
            BOOL all = sppl_restore(&sppl_lowered);
            sp_stats_say([NSString stringWithFormat:@"pool: its own priority again after %.0f s: %s%s", sppl_seconds() - sppl_low_since, why,
                          all ? "" : ", NOT all of it yet"].UTF8String);
        }
    });
}

// Every quarter of a second while it's low, and on for as long as a thread hasn't its own priority back.
static void sppl_tick(void) {
    BOOL allowed = sppl_allowed();
    os_unfair_lock_lock(&sppl_lock);
    sppl_step step = sppl_look(&sppl_now, sppl_seconds(), allowed);
    BOOL low = sppl_now.low;
    os_unfair_lock_unlock(&sppl_lock);
    sppl_apply(step, allowed ? "no frame" : "no cap, not in front, or Low Power Mode");
    dispatch_async(sppl_queue, ^{
        if (!low && sppl_lowered.count) sppl_restore(&sppl_lowered);
        if (!low && !sppl_lowered.count) dispatch_source_set_timer(sppl_timer, DISPATCH_TIME_FOREVER, 0, 0);
    });
}

// From spthermal.m, for each frame shown under a cap, on whatever thread Metal says so.
static void sp_pool_shown(BOOL late, int fps) {
    if (!sppl_on) return;
    os_unfair_lock_lock(&sppl_lock);
    sppl_step step = sppl_frame(&sppl_now, sppl_seconds(), fps, late);
    os_unfair_lock_unlock(&sppl_lock);
    if (step == SPPL_KEEP) return;
    sppl_apply(step, "late frames");
    if (step == SPPL_LOWER)
        dispatch_async(sppl_queue, ^{
            uint64_t every = SPPL_STALL_MS * NSEC_PER_MSEC;
            if (sppl_on || sppl_lowered.count) dispatch_source_set_timer(sppl_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)every), every, every / 5);
        });
}

// The app's mode changed: not a quarter of a second later.
static void sppl_mode_changed(void) {
    if (sppl_on) dispatch_async(sppl_queue, ^{ sppl_tick(); });
}

static void sppl_start(void) {
    const char *v = getenv("SP_POOL_CORES");
    if (!v || strcmp(v, "1")) return;
    sppl_queue = dispatch_queue_create("sp pool", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    sppl_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sppl_queue);
    dispatch_source_set_event_handler(sppl_timer, ^{ sppl_tick(); });
    dispatch_source_set_timer(sppl_timer, DISPATCH_TIME_FOREVER, 0, 0);
    dispatch_resume(sppl_timer);
    sppl_on = YES;
    sp_stats_say("pool: on the slow cores whenever a frame rate cap holds (SP_POOL_CORES)");
}

// The client's worker pool on the slow cores (sppool.m, SP_POOL_CORES) on the Mac, with the real stats path (spstats.m)
// and spuikit.m, on a toy client of our own with five "ThreadPool High" threads that have a priority and no class. The
// shown frames are made up; the priorities are the kernel's. Built as threads.m is; one case per process:
//   ./pool <rules|off|holds|late|stall|background|nocap|lowpower|client|gone|classes|nopool|nottaken|stays>
#import <UIKit/UIKit.h>
#include <objc/runtime.h>
#include <stdatomic.h>

#define NSApplication SPThreadTestApplication
#define NSAlert SPThreadTestAlert
@interface NSApplication : NSObject
@end
@implementation NSApplication
@end
@interface NSAlert : NSObject
@end
@implementation NSAlert
@end
static id sp_NSApp;
static void sp_stub_log(const char *what) { fprintf(stderr, "%s\n", what); }

static int toy_main(int argc, char **argv, NSString *principal, NSString *delegate) {
    (void)argc; (void)argv; (void)principal; (void)delegate;
    for (;;) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1e9, false);
}
#define UIApplicationMain toy_main
#include "../spuikit.m"
#undef UIApplicationMain
#undef NSApplication
#undef NSAlert

static _Atomic BOOL gate_closed;
static void sp_gpu_enter_background(void) {}
static void sp_gpu_enter_foreground(void) {}
static BOOL sp_gpu_is_paused(void) { return gate_closed; }
static NSUInteger sp_gpu_release_completed(void) { return 0; }
static void sp_aside_leave_margin(uint64_t margin) { (void)margin; }
static void sp_aside_leave_early(uint64_t margin) { (void)margin; }
static uint64_t sp_stay_aside_margin(void) { return 0; }
static void sp_aside_forget(void) {}
static void sp_stay_scene(spstay_event event) { (void)event; }
static void sp_aside_note_limit(void) {}
static void sp_loading_attach(void) {}
static void sp_window_scene_connected(void) {}
static void sp_scene_connect_late(void) {}
static UIViewController *sp_make_root_view_controller(void) { return nil; }
static _Atomic int cap = 40;
static void flow_one(void);
static int sp_thermal_current_effective_fps(void) { flow_one(); return cap; }
static void sp_thermal_poll(void) {}
static void sp_thermal_on_state_change(void) {}
static BOOL sp_thermal_take_latency_line(char *out, size_t size) { (void)out; (void)size; return NO; }
static BOOL sp_thermal_take_shown_line(char *out, size_t size) { (void)out; (void)size; return NO; }
static void sp_thermal_shown_peek(int *late, int *shown) { *late = *shown = 0; }  // the trial's (spclock.m), off here
static int sp_thermal_auto_wanted(void) { return 0; }
static void sp_thermal_note_present_gap(uint64_t gap_ns) { (void)gap_ns; }
static void sp_thermal_auto_tick(uint64_t total_frames, int is_active_mode) { (void)total_frames; (void)is_active_mode; }
#include <os/log.h>
#define os_proc_available_memory test_available
size_t test_available(void) { return 0; }
// The priority a pool thread is asked to have and doesn't get, as when another's is lent to it just then; 0 for none.
static _Atomic int not_taken[5];
static int pool_index(pthread_t t);
static int test_setschedparam(pthread_t t, int policy, const struct sched_param *p) {
    int i = pool_index(t);
    return i >= 0 && p->sched_priority == not_taken[i] ? 0 : pthread_setschedparam(t, policy, p);
}
#define pthread_setschedparam test_setschedparam
#include "held.h"
static bool held_up(pthread_t t) { (void)t; return false; }
#include "../spstats.m"
#undef pthread_setschedparam
#undef sleep

static FILE *out;
static char log_path[PATH_MAX];
static NSString *log_text(void) {
    fflush(stderr);
    return [NSString stringWithContentsOfFile:@(log_path) encoding:NSUTF8StringEncoding error:nil] ?: @"";
}

#define CHECK(is, ...) do { \
    BOOL ok = !!(is);  /* once: the steps move on */ \
    fprintf(out, __VA_ARGS__); \
    fprintf(out, "%s\n", ok ? "" : ": FAIL"); \
    if (!ok) { fputs(log_text().UTF8String, out); exit(1); } \
} while (0)



// Everything that's waited for is an event, with a limit no loaded machine reaches; a quick one never waits it out.
enum { POOL = 5, LIMIT_S = 60, OWN = 46, CLIENTS = 40 };
static pthread_t pool[POOL];
static _Atomic int pool_ready;
static _Atomic BOOL pool_end[POOL], pool_classes, one_class, low_power;

static int kernel_priority(pthread_t t) {
    thread_extended_info_data_t x;
    mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    return thread_info(pthread_mach_thread_np(t), THREAD_EXTENDED_INFO, (thread_info_t)&x, &n) ? -1 : x.pth_priority;
}
static int pool_index(pthread_t t) {
    for (int i = 0; i < POOL; i++) if (t == pool[i]) return i;
    return -1;
}
static BOOL all_at(int priority) {
    for (int i = 0; i < POOL; i++) if (!pool_end[i] && kernel_priority(pool[i]) != priority) return NO;
    return YES;
}
static BOOL comes(BOOL (^is)(void)) {
    for (uint64_t end = sp_frame_now() + LIMIT_S * 1000000000ull; sp_frame_now() < end; usleep(2000)) if (is()) return YES;
    return is();
}
// What the frames and mode changes so far have asked for is done: there's no time to allow for.
// A mode's change is a look first, which puts what it finds behind itself: hence twice.
static void settle(void) { for (int i = 0; i < 2 && sppl_queue; i++) dispatch_sync(sppl_queue, ^{}); }

static BOOL is_low_power(id self, SEL _cmd) { (void)self, (void)_cmd; return low_power; }

static void *pool_main(void *arg) {
    int i = (int)(intptr_t)arg;
    char name[32];
    snprintf(name, sizeof name, "ThreadPool High %d", i);
    pthread_setname_np(name);
    if (pool_classes || (one_class && i == 3)) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    } else {
        struct sched_param p;
        int policy;
        pthread_getschedparam(pthread_self(), &policy, &p);
        p.sched_priority = OWN;
        pthread_setschedparam(pthread_self(), policy, &p);
    }
    pool_ready++;
    while (!pool_end[i]) usleep(1000);
    return NULL;
}

static _Atomic BOOL pool_later;
static void make_pool(void) {
    for (int i = 0; i < POOL; i++) pthread_create(&pool[i], NULL, pool_main, (void *)(intptr_t)i);
    CHECK(comes(^BOOL { return pool_ready == POOL; }), "the pool");
}

static void start(const char *on) {
    if (on) setenv("SP_POOL_CORES", on, 1);
    else unsetenv("SP_POOL_CORES");
    if (!pool_later) make_pool();
    Method m = class_getInstanceMethod(object_getClass(NSProcessInfo.processInfo), @selector(isLowPowerModeEnabled));
    method_setImplementation(m, (IMP)is_low_power);
    sp_NSApp = [NSObject new];
    sp_stats_second = 1e12;  // no stats lines
    sp_uikit_start();
}
static BOOL logged(NSString *s) { return [log_text() containsString:s]; }
static void frames(int n, BOOL late) { for (int i = 0; i < n; i++) sp_pool_shown(late, 40); }

// Frames in time from here on, on a thread of their own, until `flow` is off. The shim asks for the cap just before it
// looks when the last one was, and gets one then as well: on a loaded machine this thread may not run for a while.
static _Atomic BOOL flow;
static _Atomic int flowed;
static void flow_one(void) { if (flow) frames(1, NO), flowed++; }
static void *flow_main(void *unused) {
    (void)unused;
    for (;; usleep(25000)) flow_one();
    return NULL;
}
// Lines that begin so. Under Xcode the os_log copy of each is in stderr too, behind a date.
static int times(NSString *s) { return (int)[log_text() componentsSeparatedByString:[@"\n[sp:AppKit] " stringByAppendingString:s]].count - 1; }
static void wait_is_over(void) {
    os_unfair_lock_lock(&sppl_lock);
    sppl_now.not_before = 0;
    os_unfair_lock_unlock(&sppl_lock);
}
static void lower(void) {
    pthread_t t;
    flow = YES;
    pthread_create(&t, NULL, flow_main, NULL);
    frames(80, NO);
    // The 80th frame may have been the other thread's, and the change not asked for yet when this one is done.
    CHECK(comes(^BOOL { return all_at(20); }), "two seconds of frames in time: at 20");
    settle();
}

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "";
    out = fdopen(dup(STDOUT_FILENO), "w");
    setvbuf(out, NULL, _IONBF, 0);

    held_look(out);
    if (!strcmp(mode, "rules")) {
        sppl_state s = {0};
        double t = 100;
#define FRAMES(n, late) ({ sppl_step r = SPPL_KEEP; for (int i = 0; i < (n) && r == SPPL_KEEP; i++) r = sppl_frame(&s, t += 0.025, 40, late); r; })
        CHECK(FRAMES(79, NO) == SPPL_KEEP && FRAMES(1, NO) == SPPL_LOWER, "the 80th frame in time");
        CHECK(FRAMES(200, NO) == SPPL_KEEP && s.low, "stays");
        CHECK(FRAMES(1, YES) == SPPL_KEEP && FRAMES(1, YES) == SPPL_KEEP && FRAMES(40, NO) == SPPL_KEEP, "two late ones are let go");
        CHECK(FRAMES(2, YES) == SPPL_KEEP && FRAMES(20, NO) == SPPL_KEEP && FRAMES(1, YES) == SPPL_RAISE && !s.low, "three of 40 aren't");
        double raised = t;
        CHECK(FRAMES(390, NO) == SPPL_KEEP, "10 s of its own priority");
        CHECK(FRAMES(20, NO) == SPPL_LOWER && t - raised >= 10 && t - raised < 10.1, "then low again");
        CHECK(FRAMES(3, YES) == SPPL_RAISE && s.wait == 20, "20 s the second time");
        for (int i = 0; i < 9; i++) {
            s.not_before = 0;
            (void)FRAMES(80, NO);
            (void)FRAMES(3, YES);
        }
        CHECK(s.wait == SPPL_WAIT_MOST_S, "5 minutes at most");
        s.not_before = 0;
        CHECK(FRAMES(80, NO) == SPPL_LOWER && FRAMES(2500, NO) == SPPL_KEEP && !s.wait, "a good minute forgets that");
        CHECK(FRAMES(3, YES) == SPPL_RAISE && s.wait == 10, "10 s again");
        s = (sppl_state){0};
        CHECK(FRAMES(80, NO) == SPPL_LOWER && sppl_look(&s, t + 0.2, YES) == SPPL_KEEP, "0.2 s without a frame");
        CHECK(sppl_look(&s, t + 0.25, YES) == SPPL_RAISE && !s.low, "0.25 s");
        CHECK(FRAMES(79, NO) == SPPL_KEEP && FRAMES(1, NO) == SPPL_LOWER, "no wait after that but two good seconds");
        CHECK(sppl_look(&s, t, NO) == SPPL_RAISE && sppl_look(&s, t, NO) == SPPL_KEEP, "not allowed any more, once");
        for (int i = 0; i < 79; i++) sppl_frame(&s, t, 40, NO);
        CHECK(sppl_frame(&s, t, 30, NO) == SPPL_KEEP && s.good == 1, "another cap counts from the start");
        CHECK(sppl_frame(&s, t, 0, NO) == SPPL_KEEP, "no cap");
        return 0;
    }

    snprintf(log_path, sizeof log_path, "%s/sp-pool-test-%d.log", getenv("TMPDIR") ?: "/tmp", getpid());
    FILE *logf = fopen(log_path, "w+");
    if (!logf) return 2;
    dup2(fileno(logf), STDERR_FILENO);
    setvbuf(stderr, NULL, _IONBF, 0);
    pool_classes = !strcmp(mode, "classes");

    if (!strcmp(mode, "off")) {
        start(NULL);
        frames(400, NO);
        usleep(100000);
        CHECK(all_at(OWN) && !sppl_queue && !sppl_timer && !sppl_now.good && !logged(@"pool: "), "nothing is made, counted, or changed");
    } else if (pool_classes) {
        start("1");
        frames(80, NO);
        settle();
        CHECK(logged(@"left as it is: a pool thread has a class"), "said so");
        CHECK(!sppl_on, "and off");
        for (int i = 0; i < POOL; i++) {
            qos_class_t q = QOS_CLASS_UNSPECIFIED;
            pthread_get_qos_class_np(pool[i], &q, NULL);
            CHECK(q == QOS_CLASS_USER_INITIATED, "thread %d keeps its class", i);
        }
    } else if (!strcmp(mode, "nopool")) {
        // The cap holds before the client has made its pool.
        pool_later = YES;
        start("1");
        frames(80, NO);
        settle();
        CHECK(sppl_on && logged(@"pool: not lowered, again in 10 s: no pool threads"), "said so, and still on");
        make_pool();
        frames(400, NO);
        settle();
        CHECK(all_at(OWN), "not before the wait is over");
        wait_is_over();
        frames(80, NO);
        settle();
        CHECK(all_at(20), "then low");
    } else if (!strcmp(mode, "nottaken")) {
        start("1");
        not_taken[3] = 20;
        for (int i = 1; i <= 5; i++) {
            frames(80, NO);
            settle();
            CHECK(sppl_on && all_at(OWN) && !sppl_lowered.count, "refused %d times: all have their own again", i);
            CHECK(sppl_now.wait == 10 << (i - 1), "and %d s to wait", 10 << (i - 1));
            wait_is_over();
        }
        CHECK(times(@"pool: not lowered, again in ") == 3 && logged(@"again in 40 s: a pool thread's priority wasn't taken"), "said three times");
        // And another that doesn't get its own back then, until later: the timer goes on by itself.
        not_taken[2] = OWN;
        frames(80, NO);
        settle();
        CHECK(sppl_lowered.count == 1 && kernel_priority(pool[2]) == 20 && !sppl_now.low, "one is left behind");
        CHECK(kernel_priority(pool[0]) == OWN && kernel_priority(pool[4]) == OWN, "the others aren't");
        not_taken[2] = not_taken[3] = 0;
        CHECK(comes(^BOOL { return all_at(OWN); }), "it gets its own as soon as that can be had");
        wait_is_over();
        frames(80, NO);
        settle();
        CHECK(all_at(20), "and all are low the next time");
    } else if (!strcmp(mode, "stays")) {
        // Off for good, but one that was lowered before that was found out can't have its own back at once.
        one_class = YES;
        not_taken[2] = OWN;
        start("1");
        frames(80, NO);
        settle();
        CHECK(!sppl_on && logged(@"left as it is: a pool thread has a class"), "off");
        CHECK(kernel_priority(pool[2]) == 20 && kernel_priority(pool[0]) == OWN, "thread 2 is left behind");
        not_taken[2] = 0;
        CHECK(comes(^BOOL { return kernel_priority(pool[2]) == OWN; }), "and gets its own as soon as that can be had");
    } else {
        start("1");
        lower();
        if (!strcmp(mode, "holds")) {
            usleep(1500000);
            CHECK(all_at(20) && !logged(@"again after"), "stays low while the frames come");
            CHECK(logged(@"pool: 5 threads to the slow cores"), "said so");
        } else if (!strcmp(mode, "late")) {
            frames(3, YES);
            settle();
            CHECK(all_at(OWN), "its own priority after three late frames");
            CHECK(logged(@"own priority again after ") && logged(@" s: late frames"), "said so");
            frames(400, NO);
            settle();
            CHECK(all_at(OWN), "not low again for 10 s");
            wait_is_over();
            frames(80, NO);
            settle();
            CHECK(all_at(20), "then low");
        } else if (!strcmp(mode, "stall")) {
            flow = NO;
            CHECK(comes(^BOOL { return all_at(OWN) && logged(@"no frame"); }), "its own priority without a frame");
            int before = flowed;
            flow = YES;
            CHECK(comes(^BOOL { return all_at(20); }) && flowed - before >= 80, "low again after two seconds of frames: %d", flowed - before);
        } else if (!strcmp(mode, "background")) {
            sp_stats_set_mode(SP_MODE_BACKGROUND);
            settle();
            CHECK(all_at(OWN), "its own priority at once");
            frames(80, NO);
            usleep(400000);
            settle();
            CHECK(all_at(OWN), "and it stays there");
            sp_stats_set_mode(SP_MODE_ACTIVE);
            CHECK(comes(^BOOL { return all_at(20); }), "low again in front");
        } else if (!strcmp(mode, "nocap") || !strcmp(mode, "lowpower")) {
            if (!strcmp(mode, "nocap")) cap = 0;
            else low_power = YES;
            CHECK(comes(^BOOL { return all_at(OWN); }), "its own priority");
        } else if (!strcmp(mode, "client")) {
            struct sched_param p;
            int policy;
            pthread_getschedparam(pool[3], &policy, &p);
            p.sched_priority = CLIENTS;
            CHECK(!pthread_setschedparam(pool[3], policy, &p), "the client's own %d", CLIENTS);
            frames(3, YES);
            settle();
            for (int i = 0; i < POOL; i++) CHECK(kernel_priority(pool[i]) == (i == 3 ? CLIENTS : OWN), "thread %d", i);
        } else if (!strcmp(mode, "gone")) {
            pool_end[2] = YES;
            pthread_join(pool[2], NULL);
            frames(3, YES);
            settle();
            CHECK(all_at(OWN) && !logged(@"NOT all"), "the other four");
        } else {
            fprintf(out, "no case %s\n", mode);
            return 2;
        }
    }
    unlink(log_path);
    return 0;
}

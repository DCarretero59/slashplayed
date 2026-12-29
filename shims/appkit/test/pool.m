// The client's worker pool on the slow cores (sppool.m, SP_POOL_CORES) on the Mac, with the real stats path (spstats.m)
// and spuikit.m, on a toy client of our own with five "ThreadPool High" threads that have a priority and no class. The
// shown frames are made up; the priorities are the kernel's. Built as threads.m is; one case per process:
//   ./pool <rules|off|holds|late|stall|background|nocap|lowpower|client|gone|classes>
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
static uint64_t sp_stay_aside_margin(void) { return 0; }
static void sp_aside_forget(void) {}
static void sp_stay_scene(spstay_event event) { (void)event; }
static void sp_aside_note_limit(void) {}
static void sp_loading_attach(void) {}
static void sp_window_scene_connected(void) {}
static void sp_scene_connect_late(void) {}
static UIViewController *sp_make_root_view_controller(void) { return nil; }
static _Atomic int cap = 40;
static int sp_thermal_current_effective_fps(void) { return cap; }
static void sp_thermal_poll(void) {}
static void sp_thermal_on_state_change(void) {}
static BOOL sp_thermal_take_latency_line(char *out, size_t size) { (void)out; (void)size; return NO; }
static BOOL sp_thermal_take_shown_line(char *out, size_t size) { (void)out; (void)size; return NO; }
static void sp_thermal_shown_peek(int *late, int *shown) { *late = *shown = 0; }  // the trial's (spclock.m), off here
#include <os/log.h>
#define os_proc_available_memory test_available
size_t test_available(void) { return 0; }
#include "../spstats.m"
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



enum { POOL = 5 };
static pthread_t pool[POOL];
static _Atomic BOOL pool_end[POOL], pool_classes, low_power;

static int kernel_priority(pthread_t t) {
    thread_extended_info_data_t x;
    mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    return thread_info(pthread_mach_thread_np(t), THREAD_EXTENDED_INFO, (thread_info_t)&x, &n) ? -1 : x.pth_priority;
}
static BOOL all_at(int priority) {
    for (int i = 0; i < POOL; i++) if (!pool_end[i] && kernel_priority(pool[i]) != priority) return NO;
    return YES;
}
static BOOL soon(double seconds, BOOL (^is)(void)) {
    for (uint64_t end = sp_frame_now() + (uint64_t)(seconds * 1e9); sp_frame_now() < end; usleep(2000)) if (is()) return YES;
    return is();
}
static BOOL is_low_power(id self, SEL _cmd) { (void)self, (void)_cmd; return low_power; }

static void *pool_main(void *arg) {
    int i = (int)(intptr_t)arg;
    char name[32];
    snprintf(name, sizeof name, "ThreadPool High %d", i);
    pthread_setname_np(name);
    if (pool_classes) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    } else {
        struct sched_param p;
        int policy;
        pthread_getschedparam(pthread_self(), &policy, &p);
        p.sched_priority = 46;
        pthread_setschedparam(pthread_self(), policy, &p);
    }
    while (!pool_end[i]) usleep(1000);
    return NULL;
}

static void start(const char *on) {
    if (on) setenv("SP_POOL_CORES", on, 1);
    else unsetenv("SP_POOL_CORES");
    for (int i = 0; i < POOL; i++) pthread_create(&pool[i], NULL, pool_main, (void *)(intptr_t)i);
    usleep(50000);
    Method m = class_getInstanceMethod(object_getClass(NSProcessInfo.processInfo), @selector(isLowPowerModeEnabled));
    method_setImplementation(m, (IMP)is_low_power);
    sp_NSApp = [NSObject new];
    sp_stats_second = 1e12;  // no stats lines
    sp_uikit_start();
}
static BOOL logged(NSString *s) { return [log_text() containsString:s]; }
static void frames(int n, BOOL late) { for (int i = 0; i < n; i++) sp_pool_shown(late, 40); }

// Frames in time from here on, on a thread of their own, until `flow` is off.
static _Atomic BOOL flow;
static void *flow_main(void *unused) {
    (void)unused;
    for (;; usleep(25000)) if (flow) frames(1, NO);
    return NULL;
}
static void lower(void) {
    pthread_t t;
    flow = YES;
    pthread_create(&t, NULL, flow_main, NULL);
    frames(80, NO);
    CHECK(soon(1, ^BOOL { return all_at(20); }), "two seconds of frames in time: at 20");
}

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "";
    out = fdopen(dup(STDOUT_FILENO), "w");
    setvbuf(out, NULL, _IONBF, 0);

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
        CHECK(all_at(46) && !sppl_queue && !sppl_timer && !sppl_now.good && !logged(@"pool: "), "nothing is made, counted, or changed");
    } else if (pool_classes) {
        start("1");
        frames(80, NO);
        CHECK(soon(1, ^BOOL { return logged(@"left as it is: a pool thread has a class"); }), "said so");
        CHECK(!sppl_on, "and off");
        for (int i = 0; i < POOL; i++) {
            qos_class_t q = QOS_CLASS_UNSPECIFIED;
            pthread_get_qos_class_np(pool[i], &q, NULL);
            CHECK(q == QOS_CLASS_USER_INITIATED, "thread %d keeps its class", i);
        }
    } else {
        start("1");
        lower();
        if (!strcmp(mode, "holds")) {
            usleep(1500000);
            CHECK(all_at(20) && !logged(@"again after"), "stays low while the frames come");
            CHECK(logged(@"pool: 5 threads to the slow cores"), "said so");
        } else if (!strcmp(mode, "late")) {
            frames(3, YES);
            CHECK(soon(0.2, ^BOOL { return all_at(46); }), "its own priority after three late frames");
            CHECK(soon(0.2, ^BOOL { return logged(@"again after 0 s: late frames"); }), "said so");
            frames(400, NO);
            usleep(100000);
            CHECK(all_at(46), "not low again for 10 s");
            os_unfair_lock_lock(&sppl_lock);
            sppl_now.not_before = 0;
            os_unfair_lock_unlock(&sppl_lock);
            frames(80, NO);
            CHECK(soon(1, ^BOOL { return all_at(20); }), "then low");
        } else if (!strcmp(mode, "stall")) {
            flow = NO;
            CHECK(soon(0.7, ^BOOL { return all_at(46); }) && soon(0.2, ^BOOL { return logged(@"no frame"); }), "its own priority without a frame");
            flow = YES;
            CHECK(!soon(1.5, ^BOOL { return !all_at(46); }), "for two seconds of frames");
            CHECK(soon(1.5, ^BOOL { return all_at(20); }), "then low");
        } else if (!strcmp(mode, "background")) {
            sp_stats_set_mode(SP_MODE_BACKGROUND);
            CHECK(soon(0.15, ^BOOL { return all_at(46); }), "its own priority at once");
            frames(80, NO);
            usleep(400000);
            CHECK(all_at(46), "and it stays there");
            sp_stats_set_mode(SP_MODE_ACTIVE);
            CHECK(soon(4, ^BOOL { return all_at(20); }), "low again in front");
        } else if (!strcmp(mode, "nocap") || !strcmp(mode, "lowpower")) {
            if (!strcmp(mode, "nocap")) cap = 0;
            else low_power = YES;
            CHECK(soon(0.7, ^BOOL { return all_at(46); }), "its own priority");
        } else if (!strcmp(mode, "client")) {
            struct sched_param p;
            int policy;
            pthread_getschedparam(pool[3], &policy, &p);
            p.sched_priority = 40;
            CHECK(!pthread_setschedparam(pool[3], policy, &p), "the client's own 40");
            frames(3, YES);
            CHECK(soon(0.3, ^BOOL { return kernel_priority(pool[0]) == 46 && kernel_priority(pool[4]) == 46; }), "the rest at 46");
            CHECK(kernel_priority(pool[3]) == 40, "40 stays");
        } else if (!strcmp(mode, "gone")) {
            pool_end[2] = YES;
            usleep(50000);
            frames(3, YES);
            CHECK(soon(0.3, ^BOOL { return all_at(46); }) && !logged(@"NOT all"), "the other four");
        } else {
            fprintf(out, "no case %s\n", mode);
            return 2;
        }
    }
    unlink(log_path);
    return 0;
}

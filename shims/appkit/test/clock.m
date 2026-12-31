// The trial of the client's threads on the slow cores (spclock.m and spmainlow.m, SP_CLOCK_TRIAL) on the Mac, with the real
// stats path (spstats.m) and spuikit.m, on a toy client of our own: a main thread with a class and five "ThreadPool High"
// threads with a priority of their own, and a few of the other pools'. The shown frames are made up; the classes and priorities are the kernel's.
// Built as threads.m is; one case per process:
//   ./clock <schedule|adapt|off|round|raise|late|client|lent|slipped|gone|classes|noclass|background|stuck|unlimited|lowpower|latebase|capchange|ab|feature|nopool|nometal>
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
static int sp_thermal_current_effective_fps(void) { return cap; }
static void sp_thermal_poll(void) {}
static void sp_thermal_on_state_change(void) {}
static BOOL sp_thermal_take_latency_line(char *out, size_t size) { (void)out; (void)size; return NO; }
static void sp_thermal_shown_peek(int *late, int *shown);
static BOOL sp_thermal_take_shown_line(char *out, size_t size) { (void)out; (void)size; return NO; }
static int sp_thermal_auto_wanted(void) { return 0; }
static void sp_thermal_note_present_gap(uint64_t gap_ns) { (void)gap_ns; }
static void sp_thermal_auto_tick(uint64_t total_frames, int is_active_mode) { (void)total_frames; (void)is_active_mode; }
#include <os/log.h>
#include <sys/resource.h>
extern int proc_pidinfo(int pid, int flavor, uint64_t arg, void *buffer, int buffersize);
extern int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);
static BOOL fake_no_counters(void) {
    const char *v = getenv("SP_TEST_NO_COUNTERS");
    return v && *v && strcmp(v, "0") != 0;
}
int test_proc_pidinfo(int pid, int flavor, uint64_t arg, void *buf, int size) {
    if (flavor == 34 && fake_no_counters()) return 0;
    return proc_pidinfo(pid, flavor, arg, buf, size);
}
int test_proc_pid_rusage(int pid, int flavor, rusage_info_t *buf) {
    int r = proc_pid_rusage(pid, flavor, buf);
    if (!r && flavor == RUSAGE_INFO_V6 && fake_no_counters()) {
        struct rusage_info_v6 *v6 = (struct rusage_info_v6 *)buf;
        v6->ri_instructions = v6->ri_cycles = v6->ri_energy_nj = 0;
        v6->ri_pinstructions = v6->ri_pcycles = v6->ri_penergy_nj = 0;
    }
    return r;
}
#define proc_pidinfo test_proc_pidinfo
#define proc_pid_rusage test_proc_pid_rusage
#define os_proc_available_memory test_available
size_t test_available(void) { return 0; }
#include "held.h"
#include "../spstats.m"
#undef sleep
static bool held_up(pthread_t t) { return t == sp_frame_main && (spml_hold || atomic_load(&spml_raised)); }

static FILE *out;
static char log_path[PATH_MAX];
static NSString *log_text(void) {
    fflush(stderr);
    return [NSString stringWithContentsOfFile:@(log_path) encoding:NSUTF8StringEncoding error:nil] ?: @"";
}

#define CHECK(is, ...) do { \
    BOOL ok = !!(is); /* once: spck_next moves on */ \
    fprintf(out, __VA_ARGS__); \
    fprintf(out, "%s\n", ok ? "" : ": FAIL"); \
    if (!ok) { fputs(log_text().UTF8String, out); exit(1); } \
} while (0)


// ---- what the kernel says, read by the test itself

// Everything that's waited for is an event, with a limit no loaded machine reaches; a quick one never waits it out.
enum { POOL = 5, LIMIT_S = 120 };
static _Atomic int pool_ready;
static pthread_t pool[POOL];
static _Atomic BOOL pool_end[POOL];
static _Atomic BOOL pool_classes, pool_locks;
static pthread_mutex_t shared = PTHREAD_MUTEX_INITIALIZER;

static int kernel_priority(pthread_t t) {
    thread_extended_info_data_t x;
    mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    return thread_info(pthread_mach_thread_np(t), THREAD_EXTENDED_INFO, (thread_info_t)&x, &n) ? -1 : x.pth_priority;
}
static int stored_priority(pthread_t t) {
    struct sched_param p;
    int policy;
    return pthread_getschedparam(t, &policy, &p) ? -1 : p.sched_priority;
}
static qos_class_t class_of(pthread_t t) {
    qos_class_t q = QOS_CLASS_UNSPECIFIED;
    pthread_get_qos_class_np(t, &q, NULL);
    return q;
}
static qos_class_t main_was;

// The client's other pools, and libspMetal's switch (spcommit.m has its own test, commit.m).
enum { OTHERS = 3 };
static const struct { const char *name; int has; } others[OTHERS] = {{"ThreadPool Mid 0", 39}, {"ThreadPool Low 0", 31}, {"ThreadPool Low 1", 10}};
static pthread_t other[OTHERS];
static _Atomic BOOL commits_low, no_commits;
__attribute__((visibility("default"))) BOOL sp_metal_commits_low(BOOL low) {
    commits_low = low && !no_commits;
    return !no_commits;
}
static int main_priority_was;

static NSString *wrong(int policy) {
    const spck_policy *p = &spck_policies[policy];
    int now = kernel_priority(sp_frame_main);
    if (class_of(sp_frame_main) != (p->main_low ? QOS_CLASS_UTILITY : main_was))
        return [NSString stringWithFormat:@"main's class 0x%x", class_of(sp_frame_main)];
    if (now != main_priority_was && !(p->main_low && now == 20)) return [NSString stringWithFormat:@"main's priority %d, was %d", now, main_priority_was];
    for (int i = 0; i < POOL && !pool_classes; i++) {
        if (pool_end[i]) continue;
        int has = p->pool ?: 46;
        if (kernel_priority(pool[i]) != has || stored_priority(pool[i]) != has)
            return [NSString stringWithFormat:@"pool thread %d at %d", i, kernel_priority(pool[i])];
    }
    for (int i = 0; i < OTHERS && other[i]; i++) {
        int has = p->rest_low ? MIN(others[i].has, 20) : others[i].has;
        if (kernel_priority(other[i]) != has || stored_priority(other[i]) != has)
            return [NSString stringWithFormat:@"%s at %d", others[i].name, kernel_priority(other[i])];
    }
    if (commits_low != p->rest_low) return commits_low ? @"commits are low" : @"commits aren't low";
    return nil;
}

// On the stats thread: every second of a policy, and at every window's end, a baseline's too.
static _Atomic int looks, looks_at[SPCK_COUNT + 1], late_in[SPCK_COUNT + 1];
static _Atomic BOOL check_looks = YES;
static char bad_look[200];  // the first look that was wrong
static _Atomic BOOL bad;
static _Atomic int park;    // the policy at whose first look the stats thread stops, for the main thread to do something then
static _Atomic int parked;
static void sp_thermal_shown_peek(int *late, int *shown) {
    int policy = spck_state.now;
    looks++, looks_at[policy]++;
    *shown = 1200, *late = late_in[policy];
    NSString *w = check_looks ? wrong(policy) : nil;
    // A thread has a waiting one's priority for as long as it holds its lock.
    for (int i = 0; w && i < 20; i++) usleep(1000), w = wrong(policy);
    if (w && !bad) snprintf(bad_look, sizeof bad_look, "policy %d: %s", policy, w.UTF8String), bad = YES;
    while (policy && park == policy) parked = policy, usleep(500);
    parked = 0;
}

static _Atomic BOOL low_power;
static double shown_at = 1;  // without a cap, the frames' own times: a second's worth at each look, at 60 fps
static _Atomic BOOL late_from_1;    // at 30 instead, from the first look at policy 1
static _Atomic int looks_too_late;  // looks at a policy that had to end already: how soon it did, whatever the machine's load
static BOOL is_low_power(id self, SEL _cmd) {
    (void)self, (void)_cmd;
    if (pthread_main_np()) return low_power;
    static BOOL slow;
    if (late_from_1 && spck_state.now == 1) slow = YES;
    for (int i = 0; i < (slow ? 30 : 60) && !cap; i++) spck_shown(shown_at += slow ? 1. / 30 : 1. / 60);
    if (spck_state.now && (cap != spck_cap || spck_shown_late > SPCK_UNLIMITED_FPS * SPCK_FRAMES_S / 20)) looks_too_late++;
    return low_power;
}

// ---- the toy client

static void *pool_main(void *arg) {
    int i = (int)(intptr_t)arg;
    char name[32];
    snprintf(name, sizeof name, "ThreadPool High %d", i);
    pthread_setname_np(name);
    if (pool_classes) {
        pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    } else {
        struct sched_param p;
        int policy;
        pthread_getschedparam(pthread_self(), &policy, &p);
        p.sched_priority = 46;
        pthread_setschedparam(pthread_self(), policy, &p);
    }
    pool_ready++;
    while (!pool_end[i]) {
        BOOL locked = pool_locks && !i;
        if (locked) pthread_mutex_lock(&shared);
        usleep(locked ? 9000 : 1000);
        if (locked) pthread_mutex_unlock(&shared), usleep(3000);
    }
    return NULL;
}

static void *other_main(void *arg) {
    int i = (int)(intptr_t)arg, policy;
    pthread_setname_np(others[i].name);
    struct sched_param p;
    pthread_getschedparam(pthread_self(), &policy, &p);
    p.sched_priority = others[i].has;
    pthread_setschedparam(pthread_self(), policy, &p);
    pool_ready++;
    for (;;) usleep(1000);
    return NULL;
}

// Waits for what pool thread 0 holds most of the time, above it.
static void *waiter_main(void *unused) {
    (void)unused;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    for (;;) {
        pthread_mutex_lock(&shared);
        pthread_mutex_unlock(&shared);
        usleep(500);
    }
    return NULL;
}

// The windows' lines. Under Xcode the os_log copy of each is in stderr too, behind a date.
static NSArray<NSString *> *lines(void) {
    return [[log_text() componentsSeparatedByString:@"\n"] filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"SELF BEGINSWITH '[sp:AppKit] clock trial: ' AND NOT SELF CONTAINS 'clock trial: o'"]];
}
static BOOL logged(NSString *s) { return [log_text() containsString:s]; }

// Without a pump: the main thread does nothing else.
static BOOL until(BOOL (^done)(void)) {
    for (uint64_t end = sp_frame_now() + LIMIT_S * 1000000000ull; sp_frame_now() < end; usleep(2000)) if (done()) return YES;
    return done();
}

static BOOL pool_later;
static void make_pool(void) {
    for (int i = 0; i < POOL; i++) pthread_create(&pool[i], NULL, pool_main, (void *)(intptr_t)i);
    for (int i = 0; i < OTHERS; i++) pthread_create(&other[i], NULL, other_main, (void *)(intptr_t)i);
    CHECK(until(^BOOL { return pool_ready == POOL + OTHERS; }), "the pools");
}

static void start(const char *trial) {
    if (trial) setenv("SP_CLOCK_TRIAL", trial, 1);
    else unsetenv("SP_CLOCK_TRIAL");
    if (!pool_later) make_pool();
    Method m = class_getInstanceMethod(object_getClass(NSProcessInfo.processInfo), @selector(isLowPowerModeEnabled));
    method_setImplementation(m, (IMP)is_low_power);
    main_was = class_of(pthread_self()), main_priority_was = kernel_priority(pthread_self());
    sp_NSApp = [NSObject new];
    sp_stats_second = 0.02e9;  // a window's 30 s pass in 0.6
    sp_uikit_start();
    sp_stats_set_mode(SP_MODE_ACTIVE);
}

static void pump(void) {
    // Work on the main queue at every pump, as UIKit has: a class set from there wouldn't stay.
    dispatch_async(dispatch_get_main_queue(), ^{ (void)sp_frame_now(); });
    sp_uikit_pump(NO);
    spml_waits(YES);  // for a drawable
    usleep(2000);
    spml_waits(NO);
    sp_stats_frame(nil);
}
static BOOL pump_until(double seconds, BOOL (^done)(void)) {
    for (uint64_t end = sp_frame_now() + (uint64_t)(seconds * 1e9); sp_frame_now() < end;) {
        if (done()) return YES;
        pump();
    }
    return done();
}
// The policy of every window so far, "0 1 0 2".
static NSString *order(void) {
    NSMutableArray *all = [NSMutableArray array];
    for (NSString *l in lines()) {
        NSRange r = [l rangeOfString:@"clock trial: "];
        [all addObject:[NSString stringWithFormat:@"%d", [l substringFromIndex:NSMaxRange(r)].intValue]];
    }
    return [all componentsJoinedByString:@" "];
}
static BOOL comes(BOOL (^done)(void)) { return pump_until(LIMIT_S, done); }
static BOOL windows(NSUInteger n) { return comes(^BOOL { return lines().count >= n; }); }
// At the policy's first look, and there until go(): what the main thread does next is done while it's on.
static BOOL on(int policy) {
    park = policy;
    return comes(^BOOL { return parked == policy; });
}
static void go(void) { park = 0; }

@interface ToyDrawable : NSObject {
@public
    int handlers;
}
@end
@implementation ToyDrawable
- (void)addPresentedHandler:(id)handler { (void)handler, handlers++; }
@end

#define CLEAN() CHECK(!bad, "every look as the kernel has it %s", bad ? bad_look : "")

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "";
    out = fdopen(dup(STDOUT_FILENO), "w");
    setvbuf(out, NULL, _IONBF, 0);
    held_look(out);

    if (!strcmp(mode, "schedule")) {
        CHECK(!spck_parse(NULL) && !spck_parse("") && !spck_parse("0") && !spck_parse("-1") && !spck_parse("4") && !spck_parse("1x") &&
              !spck_parse("ab"), "off, or not a policy");
        CHECK(spck_parse("1") == 1 && spck_parse("3") == 3, "the first policy");
        CHECK(SPCK_COUNT == 3, "three, for three rounds in ten minutes");
        const spck_window good = {.secs = 31, .fps = 40, .late = 3, .shown = 1240, .play = true};
        spck_plan p = {.turn = 1};
        int want[] = {1, 0, 2, 0, 3, 0, 1, 0};
        for (int i = 0; i < 8; i++) CHECK(spck_next(&p, &good) == want[i], "window %d: %d", i + 1, want[i]);
        p = (spck_plan){.turn = 3};
        CHECK(spck_next(&p, &good) == 3 && !spck_next(&p, &good) && spck_next(&p, &good) == 1, "from 3, round the end");
        // Exactly 5% stays, a frame more goes.
        spck_window w = good;
        w.shown = 1200, w.late = 60;
        p = (spck_plan){.now = 2, .turn = 1};
        CHECK(!spck_next(&p, &w) && !p.late[2] && !p.dropped[2], "5%% late stays");
        w.late = 61, p.now = 2;
        CHECK(!spck_next(&p, &w) && !p.dropped[2], "61 of 1200 once may be the screen's doing");
        p.now = 2;
        CHECK(!spck_next(&p, &w) && p.dropped[2], "twice, and it's dropped");
        CHECK(!spck_leave(60, 40) && spck_leave(61, 40) && !spck_leave(90, 60) && spck_leave(91, 60), "at once past a whole window's 5%%");
        CHECK(spck_next(&p, &good) == 1 && !spck_next(&p, &good) && spck_next(&p, &good) == 3, "2 isn't used again");
        p.now = 1;
        w = good, w.left = true, w.shown = 1300, w.late = 61;
        CHECK(!spck_next(&p, &w) && p.late[1] == 1 && !p.dropped[1], "one that was left counts, whatever the window's share");
        p.now = 1;
        CHECK(!spck_next(&p, &w) && p.dropped[1], "and is dropped the second time");
        w = good, w.slipped = true, p = (spck_plan){.now = 2, .turn = 1};
        CHECK(!spck_next(&p, &w) && p.dropped[2], "one that didn't hold is dropped at once");
        CHECK(spck_gap_at_60(1. / 60) == SPCK_IN_TIME && spck_gap_at_60(1. / 120) == SPCK_IN_TIME && spck_gap_at_60(2. / 60) == SPCK_LATE &&
              spck_gap_at_60(3. / 120) == SPCK_IN_TIME && spck_gap_at_60(0.6) == SPCK_NO_FRAME && spck_gap_at_60(-1) == SPCK_NO_FRAME, "gaps without a cap");
        // A baseline that won't do keeps the turn.
        spck_window no[] = {good, good, good, good, good};
        no[0].play = false, no[1].fps = 0, no[2].secs = 12, no[3].shown = 100, no[4].late = 100;
        p = (spck_plan){.turn = 2};
        for (int i = 0; i < 5; i++) CHECK(spck_unfit(&no[i]) && !spck_next(&p, &no[i]) && p.turn == 2, "%s", spck_unfit(&no[i]));
        CHECK(spck_next(&p, &good) == 2, "then the turn it had");
        for (int i = 1; i <= SPCK_COUNT; i++) spck_drop(&p, i);
        p.now = 0;
        CHECK(!spck_next(&p, &good) && !spck_next(&p, &good), "none left, only baselines");
        return 0;
    }

    if (!strcmp(mode, "adapt")) {
        double p = 25, a = 15;
        for (int i = 0; i < 200; i++) a = spml_adapt(a, p, 15);
        CHECK(a == 15, "frames with time to spare: at 60%% of it, never later");
        CHECK(spml_adapt(15, p, 19) == 15, "76%% of the time used: as it is");
        CHECK(spml_adapt(15, p, 22) == 12.5 && spml_adapt(15, p, 30) == 12.5, "88%% and more: sooner");
        CHECK(spml_adapt(1, p, 30) == 0, "at the frame's start at the soonest");
        CHECK(spml_adapt(15, p, 5000) == 15, "a loading screen says nothing");
        // A frame's work is 12 ms on a fast core and 1.6 times that on a slow one: at 60 fps it's soon raised in time.
        p = 1000. / 60, a = 0.6 * p;
        double work = 0, worst = 0;
        for (int i = 0; i < 1000; i++) {
            work = a * 1.6 >= 0 && 12 * 1.6 > a ? a + 12 - a / 1.6 : 12 * 1.6;
            if (i > 10 && work > worst) worst = work;
            a = spml_adapt(a, p, work);
        }
        CHECK(worst < 0.9 * p && a > 0.15 * p, "60 fps: %.1f of %.1f ms at worst, raised after %.1f", worst, p, a);
        return 0;
    }

    snprintf(log_path, sizeof log_path, "%s/sp-clock-test-%d.log", getenv("TMPDIR") ?: "/tmp", getpid());
    FILE *logf = fopen(log_path, "w+");
    if (!logf) return 2;
    dup2(fileno(logf), STDERR_FILENO);
    setvbuf(stderr, NULL, _IONBF, 0);
    unsetenv("SP_CAP_QUEUE");

    if (!strcmp(mode, "off")) {
        start(NULL);
        CHECK(comes(^BOOL { return [log_text() componentsSeparatedByString:@"stats: "].count > 4; }), "four windows");
        CHECK(!spck_on && !looks && !logged(@"clock trial"), "no look, no line");
        CHECK(!wrong(0), "nothing changed");
    } else if (!strcmp(mode, "round")) {
        start("1");
        CHECK(windows(10), "ten windows");
        CHECK([order() hasPrefix:@"0 1 0 2 0 3 0 1 0 2"], "A B A C A D: %s", order().UTF8String);
        CLEAN();
        for (int i = 1; i <= SPCK_COUNT; i++) CHECK(looks_at[i] > 5, "policy %d looked at %d times", i, looks_at[i]);
        CHECK(!logged(@"can't be used") && !logged(@"NOT all undone") && !logged(@"LEFT"), "all used, all undone");
        NSString *l = lines()[3];
        CHECK([l hasPrefix:@"[sp:AppKit] clock trial: 2 \"main low, pool utility\", "] && [l containsString:@"cap 40 fps, late 0 of 1200 (0.0%) | main "] &&
              [l containsString:@" | main raised in "] && [l hasSuffix:@"| undone | next: 0 \"baseline\""], "the line: %s", l.UTF8String);
        CHECK([lines()[5] containsString:@"clock trial: 3 \"all but audio low\", "] && [lines()[5] containsString:@" | main raised in "], "and %s", [lines()[5] UTF8String]);
        // A virtual Mac (GitHub's) gives no per-thread P/E counters or energy counters: read them directly so a
        // real Mac still fails if the shim stops reading them, and one without them checks for "?".
        uint64_t main_tid = 0;
        pthread_threadid_np(NULL, &main_tid);
        sptr_ptc ptc = {0};
        int got = proc_pidinfo(getpid(), SPTR_PROC_PIDTHREADCOUNTS, main_tid, &ptc, sizeof ptc);
        BOOL has_ptc = got >= (int)(8 + 2 * sizeof(sptr_ptcd)) && ptc.ptc_len >= 2 &&
            (ptc.ptc_counts[0].user_time_mach + ptc.ptc_counts[0].system_time_mach +
             ptc.ptc_counts[1].user_time_mach + ptc.ptc_counts[1].system_time_mach) > 0;
        struct rusage_info_v6 ru = {0};
        BOOL has_energy = proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&ru) == 0 && ru.ri_energy_nj > 0;
        if (has_ptc) {
            CHECK(![l containsString:@"main ?"] && ![l containsString:@"pool ?"], "with main and pool counters");
            if (has_energy) CHECK(![l containsString:@"all ?"], "with energy counter");
            else CHECK([l containsString:@"all ?"], "without energy counter: all ?");
        } else {
            CHECK([l containsString:@"main ?"] && [l containsString:@"pool ?"] && [l containsString:@"all ?"],
                  "without thread counters: main ?, pool ?, all ?");
        }
        CHECK(!spml_running && !spml_raised && !spml_hold, "no override is left");
    } else if (!strcmp(mode, "raise")) {
        start("2");
        CHECK(on(2) && spml_running, "the main thread is low");
        check_looks = NO;
        // A frame that's done in time is never raised. The time is the watcher's, so a loaded machine may take too long: the
        // rest is up to the frame.
        BOOL done = NO;
        for (int i = 0; i < 200 && !done; i++) {
            spml_waits(YES), usleep(30000);
            uint32_t before = spml_raises;
            uint64_t t = sp_frame_now(), left = atomic_load(&spml_after_us) * 1000ull;
            spml_waits(NO);  // no sleep: a thread this low oversleeps by more than a frame's time
            while (sp_frame_now() - t < 3000000) {}
            BOOL low = kernel_priority(pthread_self()) == 20;
            spml_waits(YES);
            if (sp_frame_now() - t >= left) continue;
            CHECK(low, "a frame begins at 20");
            usleep(30000);
            CHECK(kernel_priority(pthread_self()) == 20 && spml_raises == before, "and waits there");
            done = YES;
        }
        CHECK(done, "one frame of 3 ms in 200");
        // One that isn't is, after the time it says, and only until it waits again. Soon after, once in a while at least.
        double soonest = 1e9;
        for (int i = 0; i < 200 && soonest > 45; i++) {
            atomic_store(&spml_after_us, 15000);  // spml_adapt has its own test
            uint64_t from = sp_frame_now(), at = 0;
            spml_waits(NO);
            while (sp_frame_now() - from < LIMIT_S * 1000000000ull && !at) if (kernel_priority(pthread_self()) == main_priority_was) at = sp_frame_now();
            CHECK(at && at - from >= 15000000, "raised after %.1f ms", (at - from) / 1e6);
            soonest = MIN(soonest, (at - from) / 1e6);
            if (!i) usleep(100000);  // a hitch, a loading screen, a lock it holds
            CHECK(kernel_priority(pthread_self()) == main_priority_was, "and stays so for as long as it takes");
            spml_waits(YES);
            CHECK(kernel_priority(pthread_self()) == 20, "low again once it waits");
        }
        CHECK(soonest <= 45, "%.1f ms at the soonest, of 15", soonest);
        go();
        check_looks = YES;
        CHECK(windows(4), "two more windows");
        CLEAN();
    } else if (!strcmp(mode, "late")) {
        late_in[1] = 61;
        start("1");
        CHECK(windows(14), "fourteen windows");
        CHECK([order() hasPrefix:@"0 1 0 2 0 3 0 1 0 2 0 3 0 2"], "1 has a second go, and no third: %s", order().UTF8String);
        CLEAN();
        CHECK(looks_at[1] == 4, "left at the first look, both times: %d", looks_at[1]);
        CHECK([lines()[1] containsString:@"LEFT: too many late frames, tried once more | undone"], "%s", [lines()[1] UTF8String]);
        CHECK([lines()[7] containsString:@"LEFT: too many late frames, not used again | undone"], "%s", [lines()[7] UTF8String]);
        CHECK(![lines()[2] containsString:@"too short"], "a whole baseline after it");
    } else if (!strcmp(mode, "client")) {
        // The client sets a priority of its own while a policy is on: it's the client's.
        start("1");
        CHECK(on(1), "pool utility is on");
        check_looks = NO;
        struct sched_param p;
        int policy;
        pthread_getschedparam(pool[3], &policy, &p);
        p.sched_priority = 40;
        CHECK(!pthread_setschedparam(pool[3], policy, &p), "the client's 40");
        go();
        CHECK(windows(2), "the policy's end");
        CHECK(kernel_priority(pool[3]) == 40 && kernel_priority(pool[0]) == 46 && kernel_priority(pool[4]) == 46, "40 stays, the rest at 46");
        CHECK(!logged(@"NOT all undone"), "undone");
    } else if (!strcmp(mode, "lent")) {
        // A pool thread with a lock that a higher one waits for has that one's priority: read again, not taken for a refusal.
        pool_locks = YES;
        pthread_t waiter;
        pthread_create(&waiter, NULL, waiter_main, NULL);
        start("1");
        CHECK(windows(6), "six windows");
        CHECK([order() hasPrefix:@"0 1 0 2 0 3"] && !logged(@"can't be used") && !logged(@"NOT all undone"), "used and undone: %s", order().UTF8String);
    } else if (!strcmp(mode, "slipped")) {
        start("2");
        CHECK(on(2), "the main thread is low");
        check_looks = NO;
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
        go();
        CHECK(windows(4), "the policy's end");
        CHECK([lines()[1] containsString:@"LEFT: the main thread's class changed, not used again"], "%s", [lines()[1] UTF8String]);
        CHECK(class_of(pthread_self()) == main_was, "its own class again");
    } else if (!strcmp(mode, "gone")) {
        start("1");
        CHECK(on(1), "pool utility is on");
        pool_end[3] = YES;
        pthread_join(pool[3], NULL);
        go();
        CHECK(windows(5), "the policy after it");
        CHECK([order() hasPrefix:@"0 1 0 2 0"] && !logged(@"NOT all undone") && !logged(@"can't be used"), "four threads do: %s", order().UTF8String);
        CLEAN();
    } else if (!strcmp(mode, "classes")) {
        // Setting a priority would take these threads' class for good.
        pool_classes = YES;
        start("1");
        CHECK(windows(5), "five windows");
        for (int i = 0; i < POOL; i++) CHECK(class_of(pool[i]) == QOS_CLASS_UTILITY, "pool thread %d keeps its class", i);
        CHECK([order() hasPrefix:@"0 0 0 0 0"] && logged(@"a pool thread has a class") && logged(@"none is left"), "neither is used: %s", order().UTF8String);
        CLEAN();
    } else if (!strcmp(mode, "noclass")) {
        // Without SP_MAIN_QOS=1 the client's own call has taken the main thread's class.
        struct sched_param p;
        int policy;
        pthread_getschedparam(pthread_self(), &policy, &p);
        p.sched_priority = 47;
        pthread_setschedparam(pthread_self(), policy, &p);
        start("1");
        CHECK(main_was == QOS_CLASS_UNSPECIFIED, "no class");
        CHECK(windows(5), "five windows");
        CHECK([order() hasPrefix:@"0 1 0 1 0"] && logged(@"SP_MAIN_QOS=1"), "only 1 is used: %s", order().UTF8String);
        CLEAN();
    } else if (!strcmp(mode, "background")) {
        start("2");
        CHECK(on(2), "the policy is on");
        check_looks = NO;
        sp_stats_set_mode(SP_MODE_BACKGROUND);
        spck_main_wait = 0.04e9;  // the main thread doesn't run there
        go();
        CHECK(until(^BOOL { return logged(@"NOT all undone yet"); }), "the window ends");
        CHECK(kernel_priority(pool[0]) == 46, "the pool is undone all the same");
        CHECK(class_of(pthread_self()) == QOS_CLASS_UTILITY, "the main thread can't be yet");
        CHECK(kernel_priority(pthread_self()) == main_priority_was, "but it's held up until then");
        sp_stats_set_mode(SP_MODE_ACTIVE);
        for (int i = 0; i < 10; i++) pump();
        CHECK(class_of(pthread_self()) == main_was, "its first pump gives the class back");
        spck_main_wait = 2e9;
        CHECK(comes(^BOOL { return logged(@"undone now"); }), "the undo is read back");
        check_looks = YES;
        CHECK(on(3), "and the next policy has its turn");
        CLEAN();
    } else if (!strcmp(mode, "stuck")) {
        start("2");
        CHECK(on(2), "the policy is on");
        check_looks = NO;
        spck_main_wait = 0.04e9;
        go();
        CHECK(until(^BOOL { return logged(@"STOPPED: a policy couldn't be undone"); }), "a main thread that never gets to it ends the trial");
        CHECK(!looks_at[1] && !looks_at[3], "no other policy was started");
        CHECK(kernel_priority(pthread_self()) == main_priority_was, "and it's held up all the while");
        NSUInteger n = lines().count;
        for (int i = 0; i < 500; i++) pump();
        CHECK(lines().count == n && !wrong(0), "no more lines, and the late undo still comes");
    } else if (!strcmp(mode, "unlimited")) {
        // Without a cap the trial counts the frames itself, against 60 Hz.
        cap = 0;
        start("1");
        CHECK(windows(5), "five windows");
        CHECK([order() hasPrefix:@"0 1 0 2 0"], "%s", order().UTF8String);
        CHECK([lines()[1] containsString:@"cap 60 fps, late 0 of "] && [lines()[1] containsString:@"%), no cap |"], "%s", [lines()[1] UTF8String]);
        late_from_1 = YES;
        CHECK(comes(^BOOL { return logged(@"LEFT"); }) && looks_too_late <= 4, "every other refresh missed: left %d looks later", looks_too_late);
        NSString *left = [lines() filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF CONTAINS 'LEFT'"]][0];
        CHECK([left containsString:@"trial: 1 "] && [left containsString:@"LEFT: too many late frames, tried once more | undone"], "%s", left.UTF8String);
        CHECK(comes(^BOOL { return logged(@"no policy next: late frames without a policy"); }), "and none starts on that");
        // It only listens, and only without a cap.
        ToyDrawable *d = [ToyDrawable new];
        spck_present((id)d);
        CHECK(d->handlers == 1, "a handler without a cap");
        cap = 40;
        CHECK(comes(^BOOL { return !spck_unlimited; }), "a cap");
        spck_present((id)d);
        CHECK(d->handlers == 1, "none with one");
    } else if (!strcmp(mode, "feature")) {
        setenv("SP_POOL_CORES", "1", 1);
        start("1");
        CHECK(!sppl_on && !logged(@"SP_POOL_CORES"), "a trial's baselines have the pool as it was");
    } else if (!strcmp(mode, "lowpower") || !strcmp(mode, "latebase")) {
        low_power = !strcmp(mode, "lowpower"), late_in[0] = !strcmp(mode, "latebase") ? 61 : 0;
        start("1");
        CHECK(windows(3), "three windows");
        CHECK([order() hasPrefix:@"0 0 0"] && logged(@"no policy next: "), "baselines only: %s", [lines()[0] UTF8String]);
        CLEAN();
        low_power = NO, late_in[0] = 0;
        CHECK(on(1), "then it begins");
    } else if (!strcmp(mode, "capchange")) {
        start("1");
        CHECK(on(1), "the first policy is on");
        cap = 30;
        go();
        CHECK(windows(2) && looks_too_late <= 4, "the policy ends at once, %d looks later", looks_too_late);
        CHECK(!logged(@"LEFT") && [lines()[1] containsString:@"cap 0 fps"], "%s", [lines()[1] UTF8String]);
        CHECK(on(2), "a 30 fps baseline, then the next policy");
        CLEAN();
    } else if (!strcmp(mode, "nopool")) {
        // The first windows end before the client has made its pool: that's no reason to do without the policies later.
        pool_later = YES, check_looks = NO;
        start("1");
        CHECK(windows(2), "two windows");
        CHECK([order() hasPrefix:@"0 0"] && [lines()[0] containsString:@"1 \"pool utility\" can't be used this time: no pool threads"] &&
              [lines()[0] containsString:@"2 \"main low, pool utility\" can't be used this time"], "none yet: %s", [lines()[0] UTF8String]);
        make_pool();
        check_looks = YES;
        CHECK(on(1), "one");
        CHECK(on(2), "and the other, later");
        CLEAN();
    } else if (!strcmp(mode, "nometal")) {
        // Metal takes no commit queue of ours: the third policy isn't used, and what it had lowered before it knew is undone.
        no_commits = YES;
        start("3");
        CHECK(windows(6), "six windows");
        CHECK([order() hasPrefix:@"0 1 0 2 0 1"] && [lines()[0] containsString:@"3 \"all but audio low\" can't be used: Metal's commit queue can't be changed"],
              "the other two: %s", order().UTF8String);
        CHECK(!logged(@"NOT all undone"), "all undone");
        CLEAN();
    } else if (!strcmp(mode, "ab")) {
        setenv("SP_CAP_QUEUE", "ab", 1);
        start("1");
        pump_until(1.5, ^BOOL { return NO; });
        CHECK(!looks && !spck_on && logged(@"clock trial: off, SP_CAP_QUEUE=ab"), "off beside another a/b");
    } else {
        fprintf(out, "no case %s\n", mode);
        return 2;
    }
    unlink(log_path);
    return 0;
}

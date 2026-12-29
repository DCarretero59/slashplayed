// The periodic thread reporter (spthreads.m, SP_THREAD_REPORT) on the Mac, with the real stats/frame
// path (spstats.m, spframe.m) and spuikit.m, on a toy client of our own. Built as hitch.m is, for Mac
// Catalyst with a UIApplicationMain of our own; one case per process:
//   clang -target arm64-apple-ios26.0-macabi -isysroot "$SDK" -iframework "$SDK/System/iOSSupport/System/Library/Frameworks"
//     -fobjc-arc -O1 -framework UIKit -framework Foundation -framework Metal shims/appkit/test/threads.m -o threads
//   ./threads <parse|off|report|malloc|churn|many|background|sample|cost>
#import <UIKit/UIKit.h>
#include <malloc/malloc.h>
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
static int sp_thermal_current_effective_fps(void) { return 0; }
static void sp_thermal_poll(void) {}
static void sp_thermal_on_state_change(void) {}
static BOOL sp_thermal_take_latency_line(char *out, size_t size) { (void)out; (void)size; return NO; }
static BOOL sp_thermal_take_shown_line(char *out, size_t size) { (void)out; (void)size; return NO; }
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

#define CHECK(ok, ...) do { \
    fprintf(out, __VA_ARGS__); \
    fprintf(out, "%s\n", (ok) ? "" : ": FAIL"); \
    if (!(ok)) { fputs(log_text().UTF8String, out); exit(1); } \
} while (0)

static NSArray<NSString *> *reports(void) {
    NSMutableArray *all = [NSMutableArray array];
    NSMutableString *r = nil;
    for (NSString *line in [log_text() componentsSeparatedByString:@"\n"]) {
        if ([line containsString:@"] threads: "] && [line containsString:@" frames,"]) {
            r = [line mutableCopy];
            [all addObject:r];
        } else if (r && [line hasPrefix:@"  "]) {
            [r appendFormat:@"\n%@", line];
        } else {
            r = nil;
        }
    }
    return all;
}

static double cost_ms_from(NSString *rep) {
    NSRange r = [rep rangeOfString:@"cost: "];
    if (!r.length) return -1;
    return [rep substringFromIndex:NSMaxRange(r)].doubleValue;
}

static void boot(const char *env_val) {
    if (env_val) setenv("SP_THREAD_REPORT", env_val, 1);
    else unsetenv("SP_THREAD_REPORT");
    unsetenv("SP_HITCH_STACKS");
    unsetenv("SP_MEMORY_TAGS");
    sp_NSApp = [NSObject new];
    sp_stats_second = 1e12;  // keep sp_stats_watch quiet during short tests
    sp_uikit_start();
}

static void drive_frames(int count, useconds_t frame_us) {
    for (int i = 0; i < count; i++) {
        sp_uikit_pump(NO);
        usleep(frame_us);
        sp_stats_frame(nil);
    }
}

static _Atomic BOOL stop_workers;
static volatile uint64_t burn_sink;

__attribute__((noinline)) void toy_worker_leaf(void) {
    for (int i = 0; i < 4000; i++) burn_sink += (uint64_t)i * 2654435761ull;
}

static void *burn_worker(void *arg) {
    const char *name = (const char *)arg;
    pthread_setname_np(name);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    while (!atomic_load_explicit(&stop_workers, memory_order_relaxed)) {
        toy_worker_leaf();
    }
    return NULL;
}

static void *malloc_worker(void *arg) {
    (void)arg;
    pthread_setname_np("toy malloc worker");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    while (!atomic_load_explicit(&stop_workers, memory_order_relaxed)) {
        void *p = malloc(256 + (burn_sink & 4095));
        if (p) {
            memset(p, 0x5a, 64);
            free(p);
        }
        burn_sink++;
    }
    return NULL;
}

static void *ephemeral_worker(void *arg) {
    (void)arg;
    pthread_setname_np("toy ephemeral");
    for (int i = 0; i < 30; i++) toy_worker_leaf();
    return NULL;
}

static void *churn_driver(void *arg) {
    (void)arg;
    pthread_setname_np("toy churn driver");
    while (!atomic_load_explicit(&stop_workers, memory_order_relaxed)) {
        pthread_t batch[4];
        int made = 0;
        for (int i = 0; i < 4; i++) {
            if (pthread_create(&batch[made], NULL, ephemeral_worker, NULL) == 0) made++;
        }
        for (int i = 0; i < made; i++) pthread_join(batch[i], NULL);
    }
    return NULL;
}

static pthread_mutex_t sleep_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t sleep_cv = PTHREAD_COND_INITIALIZER;
static BOOL sleep_done;

static void *sleep_worker(void *arg) {
    const char *name = (const char *)arg;
    if (name) pthread_setname_np(name);
    pthread_mutex_lock(&sleep_mu);
    while (!sleep_done) pthread_cond_wait(&sleep_cv, &sleep_mu);
    pthread_mutex_unlock(&sleep_mu);
    return NULL;
}

static BOOL has_thread_named(const char *target) {
    thread_act_array_t list = NULL;
    mach_msg_type_number_t n = 0;
    BOOL found = NO;
    if (task_threads(mach_task_self(), &list, &n) == KERN_SUCCESS) {
        for (mach_msg_type_number_t i = 0; i < n; i++) {
            thread_extended_info_data_t x;
            mach_msg_type_number_t cx = THREAD_EXTENDED_INFO_COUNT;
            if (thread_info(list[i], THREAD_EXTENDED_INFO, (thread_info_t)&x, &cx) == KERN_SUCCESS &&
                strcmp(x.pth_name, target) == 0) {
                found = YES;
            }
            mach_port_deallocate(mach_task_self(), list[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)list, n * sizeof *list);
    }
    return found;
}

static _Atomic int mid_hook_fired;
static void trigger_background_mid_report(void) {
    if (atomic_exchange(&mid_hook_fired, 1) == 0) {
        gate_closed = YES;
        sp_stats_set_mode(SP_MODE_BACKGROUND);
    }
}

static BOOL wait_for_reports(NSUInteger want, int max_frames) {
    for (int i = 0; i < max_frames; i++) {
        sp_uikit_pump(NO);
        usleep(15000);
        sp_stats_frame(nil);
        if (reports().count >= want) return YES;
    }
    return reports().count >= want;
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: threads <parse|off|report|malloc|churn|many|background|sample|cost>\n");
        return 2;
    }
    const char *mode = argv[1];
    out = fdopen(dup(STDOUT_FILENO), "w");
    setvbuf(out, NULL, _IONBF, 0);

    if (strcmp(mode, "parse") == 0) {
        CHECK(sptr_parse(NULL) == 0, "null -> off");
        CHECK(sptr_parse("") == 0, "empty -> off");
        CHECK(sptr_parse("0") == 0, "0 -> off");
        CHECK(sptr_parse("-10") == 0, "negative -> off");
        CHECK(sptr_parse("nope") == 0, "non-number -> off");
        CHECK(sptr_parse("1") == 30, "1 -> 30 s default");
        CHECK(sptr_parse("2") == 5, "under 5 clamped to 5 s");
        CHECK(sptr_parse("45") == 45, "45 -> 45 s");
        CHECK(sptr_parse("9999") == 600, "over 600 clamped to 600 s");
        return 0;
    }

    snprintf(log_path, sizeof log_path, "%s/sp-threads-test-%d.log", getenv("TMPDIR") ?: "/tmp", getpid());
    FILE *logf = fopen(log_path, "w+");
    if (!logf) return 2;
    dup2(fileno(logf), STDERR_FILENO);
    setvbuf(stderr, NULL, _IONBF, 0);

    if (strcmp(mode, "off") == 0) {
        boot(NULL);
        drive_frames(20, 10000);
        CHECK(sptr_interval_s == 0, "interval is 0 when off");
        CHECK(sptr_wake == nil, "no semaphore allocated when off");
        CHECK(!has_thread_named("sp threads"), "no sp threads thread when off");
        CHECK(reports().count == 0, "no report lines when off");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "report") == 0 || strcmp(mode, "sample") == 0) {
        sptr_second = 5e7;  // 5 s interval -> 250 ms real time
        boot("5");
        pthread_t w1, w2;
        pthread_create(&w1, NULL, burn_worker, (void *)"toy worker burn");
        pthread_create(&w2, NULL, sleep_worker, (void *)"toy worker idle");
        BOOL got = wait_for_reports(1, 80);
        atomic_store(&stop_workers, YES);
        pthread_mutex_lock(&sleep_mu); sleep_done = YES; pthread_cond_broadcast(&sleep_cv); pthread_mutex_unlock(&sleep_mu);
        pthread_join(w1, NULL);
        pthread_join(w2, NULL);

        NSArray<NSString *> *reps = reports();
        CHECK(got && reps.count >= 1, "at least one report emitted");
        NSString *rep = reps.firstObject;
        if (strcmp(mode, "sample") == 0) {
            fprintf(out, "%s\n", rep.UTF8String);
            unlink(log_path);
            return 0;
        }
        CHECK([rep containsString:@"csw "] && [rep containsString:@"wakeups "], "has csw and wakeups");
        CHECK([rep containsString:@"main"], "lists main thread");
        CHECK([rep containsString:@"toy worker burn"], "lists busy worker thread");
        CHECK([rep containsString:@"fast "], "includes fast-core share column");
        CHECK([rep containsString:@"samples: toy worker burn"], "samples busiest non-main thread");
        CHECK([rep containsString:@"toy_worker_leaf"], "stack names busy worker function");
        CHECK(![rep containsString:@"samples: main"], "never samples main thread");
        double cost = cost_ms_from(rep);
        CHECK(cost >= 0 && cost < 1.0, "report CPU outside samples under 1 ms (%.3f ms)", cost);
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "malloc") == 0) {
        sptr_second = 4e7;  // 5 s -> 200 ms
        boot("5");
        pthread_t w;
        pthread_create(&w, NULL, malloc_worker, NULL);
        BOOL got = wait_for_reports(2, 100);
        atomic_store(&stop_workers, YES);
        pthread_join(w, NULL);
        CHECK(got, "sampled malloc-heavy worker without deadlock");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "churn") == 0) {
        sptr_second = 4e7;
        sptr_min_sample_ns = 100000ull;  // sample even short-lived threads
        boot("5");
        pthread_t d;
        pthread_create(&d, NULL, churn_driver, NULL);
        BOOL got = wait_for_reports(3, 140);
        atomic_store(&stop_workers, YES);
        pthread_join(d, NULL);
        CHECK(got && reports().count >= 3, "survived rapid thread creation/exit during read and sampling");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "many") == 0) {
        sptr_second = 5e7;
        boot("5");
        const int N = 120;
        pthread_t *ts = calloc(N, sizeof *ts);
        for (int i = 0; i < N; i++) {
            pthread_create(&ts[i], NULL, sleep_worker, (void *)(i < 60 ? "toy pool" : NULL));
        }
        pthread_t burner;
        pthread_create(&burner, NULL, burn_worker, (void *)"toy hot worker");
        BOOL got = wait_for_reports(1, 100);
        atomic_store(&stop_workers, YES);
        pthread_mutex_lock(&sleep_mu); sleep_done = YES; pthread_cond_broadcast(&sleep_cv); pthread_mutex_unlock(&sleep_mu);
        pthread_join(burner, NULL);
        for (int i = 0; i < N; i++) pthread_join(ts[i], NULL);
        free(ts);

        NSArray<NSString *> *reps = reports();
        CHECK(got && reps.count >= 1, "report emitted with 120+ threads");
        NSString *rep = reps.firstObject;
        NSRange tr = [rep rangeOfString:@"| "];
        int nthreads = tr.length ? [rep substringFromIndex:NSMaxRange(tr)].intValue : 0;
        CHECK(nthreads >= 120, "reported real thread count >= 120 (got %d)", nthreads);
        double cost = cost_ms_from(rep);
        CHECK(cost >= 0 && cost < 1.0, "120+ thread report CPU under 1 ms (%.3f ms)", cost);
        CHECK(rep.length < SPTR_TEXT, "output bounded");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "background") == 0) {
        sptr_second = 4e7;  // 200 ms interval
        sptr_mid_hook = trigger_background_mid_report;
        boot("5");
        pthread_t w;
        pthread_create(&w, NULL, burn_worker, (void *)"toy bg worker");

        // Wait until the mid-report hook fires (report started and entered background mid-sampling).
        for (int i = 0; i < 80 && !atomic_load(&mid_hook_fired); i++) {
            sp_uikit_pump(NO);
            usleep(15000);
            sp_stats_frame(nil);
        }
        CHECK(atomic_load(&mid_hook_fired) == 1, "mid-report background hook fired");
        usleep(80000);
        CHECK(reports().count == 0, "aborted mid-report emitted no partial report");

        // Return to foreground active play and verify reporting resumes cleanly.
        sptr_mid_hook = NULL;
        gate_closed = NO;
        sp_stats_set_mode(SP_MODE_ACTIVE);
        BOOL got = wait_for_reports(1, 100);
        atomic_store(&stop_workers, YES);
        pthread_join(w, NULL);
        CHECK(got && reports().count >= 1, "reporting resumed cleanly after returning to foreground");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "cost") == 0) {
        // Measure process CPU over 2 seconds of 60 fps frames with 60 threads (5 busy, 55 idle),
        // with SP_THREAD_REPORT either off or on (every 5 s, shortened to 0.5 s so 3-4 reports run).
        const char *env = getenv("SP_THREAD_REPORT");
        BOOL is_on = env && atof(env) > 0;
        if (is_on) sptr_second = 1e8;  // 5 s -> 500 ms so 3+ full reports run during the 2 s window
        boot(is_on ? "5" : NULL);

        const int NIDLE = 55;
        pthread_t *idle = calloc(NIDLE, sizeof *idle);
        for (int i = 0; i < NIDLE; i++) pthread_create(&idle[i], NULL, sleep_worker, (void *)"toy idle");
        pthread_t busy[3];
        for (int i = 0; i < 3; i++) pthread_create(&busy[i], NULL, burn_worker, (void *)"toy busy");
        usleep(30000);

        struct rusage_info_v6 r0, r1;
        memset(&r0, 0, sizeof r0);
        memset(&r1, 0, sizeof r1);
        proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&r0);
        uint64_t t0 = sp_frame_now();
        drive_frames(120, 16000);  // ~2.0 s at ~60 fps
        uint64_t t1 = sp_frame_now();
        proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&r1);

        atomic_store(&stop_workers, YES);
        pthread_mutex_lock(&sleep_mu); sleep_done = YES; pthread_cond_broadcast(&sleep_cv); pthread_mutex_unlock(&sleep_mu);
        for (int i = 0; i < 3; i++) pthread_join(busy[i], NULL);
        for (int i = 0; i < NIDLE; i++) pthread_join(idle[i], NULL);
        free(idle);

        NSArray<NSString *> *reps = reports();
        double max_cost = 0;
        for (NSString *rep in reps) {
            double c = cost_ms_from(rep);
            if (c > max_cost) max_cost = c;
        }
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        double to_ms = (double)tb.numer / tb.denom / 1e6;
        double proc_cpu_ms = ((r1.ri_user_time - r0.ri_user_time) + (r1.ri_system_time - r0.ri_system_time)) * to_ms;
        fprintf(out, "mode=%s wall=%.2fs reports=%lu max_report_cpu=%.3fms proc_cpu=%.1fms\n",
                is_on ? "ON " : "OFF", (t1 - t0) / 1e9, (unsigned long)reps.count, max_cost, proc_cpu_ms);
        unlink(log_path);
        return 0;
    }

    fprintf(stderr, "unknown mode: %s\n", mode);
    unlink(log_path);
    return 2;
}

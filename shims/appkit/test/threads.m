// The periodic thread reporter (spthreads.m, SP_THREAD_REPORT) on the Mac, with the real stats/frame
// path (spstats.m, spframe.m) and spuikit.m, on a toy client of our own. Built as hitch.m is, for Mac
// Catalyst with a UIApplicationMain of our own; one case per process:
//   clang -target arm64-apple-ios26.0-macabi -isysroot "$SDK" -iframework "$SDK/System/iOSSupport/System/Library/Frameworks"
//     -fobjc-arc -O1 -framework UIKit -framework Foundation -framework Metal shims/appkit/test/threads.m -o threads
//   ./threads <parse|off|report|malloc|churn|many|background|sample|cost|labels|queues|queues-gone>
#import <UIKit/UIKit.h>
#include <malloc/malloc.h>
#include <stdatomic.h>
#include <sys/mman.h>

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
static int sp_thermal_current_effective_fps(void) { return 0; }
static void sp_thermal_poll(void) {}
static void sp_thermal_on_state_change(void) {}
static BOOL sp_thermal_take_latency_line(char *out, size_t size) { (void)out; (void)size; return NO; }
static void sp_thermal_shown_peek(int *late, int *shown) { *late = *shown = 0; }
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
#include "sleep.h"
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
    unsetenv("SP_MAIN_SAMPLES");
    unsetenv("SP_HITCH_STACKS");
    unsetenv("SP_MEMORY_TAGS");
    sp_NSApp = [NSObject new];
    sp_stats_second = 1e12;  // keep sp_stats_watch quiet during short tests
    sp_uikit_start();
}

static void boot_main(const char *report_val, const char *main_val) {
    if (report_val) setenv("SP_THREAD_REPORT", report_val, 1);
    else unsetenv("SP_THREAD_REPORT");
    if (main_val) setenv("SP_MAIN_SAMPLES", main_val, 1);
    else unsetenv("SP_MAIN_SAMPLES");
    unsetenv("SP_HITCH_STACKS");
    unsetenv("SP_MEMORY_TAGS");
    sp_NSApp = [NSObject new];
    sp_stats_second = 1e12;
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

__attribute__((noinline)) void toy_main_burn(int iters) {
    for (int i = 0; i < iters; i++) burn_sink += (uint64_t)i * 11400714819323198485ull;
}

static void *volatile malloc_sink;
__attribute__((noinline)) void toy_shim_malloc(int iters) {
    for (int i = 0; i < iters; i++) {
        void *p = malloc(128 + ((size_t)i & 1023));
        malloc_sink = p;
        if (p) {
            memset(p, 0x3c, 64);
            free(p);
        }
        burn_sink++;
    }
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

static void trigger_background_mid_main(int nsamples) {
    if (nsamples >= 2 && atomic_exchange(&mid_hook_fired, 1) == 0) {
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
        fprintf(stderr, "usage: threads <parse|off|report|malloc|churn|many|background|sample|cost|labels|queues|queues-gone>\n");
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
        CHECK(sptr_parse_main_samples(NULL) == 0, "main null -> off");
        CHECK(sptr_parse_main_samples("") == 0, "main empty -> off");
        CHECK(sptr_parse_main_samples("0") == 0, "main 0 -> off");
        CHECK(sptr_parse_main_samples("-5") == 0, "main negative -> off");
        CHECK(sptr_parse_main_samples("abc") == 0, "main non-number -> off");
        CHECK(sptr_parse_main_samples("1") == 60, "main 1 -> 60 default");
        CHECK(sptr_parse_main_samples("30") == 30, "main 30 -> 30");
        CHECK(sptr_parse_main_samples("999") == SPTR_MAIN_MAX_SAMPLES, "main over max clamped");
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

    if (strcmp(mode, "labels") == 0) {
        CHECK(spqu_ready(), "the main queue's label is where libdispatch says");
        char got[SPQU_LABEL];
        // At the end of the last readable page, a label that ends there is read, and one that doesn't is refused.
        size_t page = (size_t)getpagesize();
        char *two = mmap(NULL, 2 * page, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        mprotect(two + page, page, PROT_NONE);
        strcpy(two + page - 11, "toy.at.end");
        BOOL read = spqu_text((uint64_t)(two + page - 11), got);
        CHECK(read && !strcmp(got, "toy.at.end"), "a label up to the page's end (%s)", got);
        memset(two + page - 11, 'x', 11);
        CHECK(!spqu_text((uint64_t)(two + page - 11), got), "text that runs off the page is refused");
        CHECK(!spqu_text((uint64_t)(two + page), got) && !spqu_text(0, got), "an address that can't be read is refused");
        CHECK(!spqu_text((uint64_t)"", got) && !spqu_text((uint64_t)"toy\x01", got) && !spqu_text((uint64_t)"to\xc3\xa9", got),
              "what isn't plain text is refused");
        char longer[200];
        memset(longer, 'y', sizeof longer - 1), longer[199] = 0;
        CHECK(spqu_text((uint64_t)longer, got) && strlen(got) == SPQU_LABEL - 1, "a long label is cut");
        // A slot with nothing in it, with a queue that has no label, and one that can't be read.
        uint64_t slot = 0;
        spqu_name((uint64_t)&slot, got);
        CHECK(!strcmp(got, "(between jobs)"), "no queue (%s)", got);
        dispatch_queue_t bare = dispatch_queue_create(NULL, NULL);
        slot = (uint64_t)(uintptr_t)(__bridge void *)bare;
        spqu_name((uint64_t)&slot, got);
        CHECK(!strcmp(got, "(no label)"), "a queue without a label (%s)", got);
        slot = (uint64_t)(two + page);
        spqu_name((uint64_t)&slot, got);
        CHECK(!strcmp(got, "(no label)"), "a queue that's gone (%s)", got);
        // More queues than rows: the rest are counted together.
        spqu_survey *s = calloc(1, sizeof *s);
        for (int i = 0; i < SPQU_ROWS + 5; i++) snprintf(got, sizeof got, "toy.%d", i), spqu_count(s, got, 20 + i);
        CHECK(s->nrows == SPQU_ROWS && s->seen == SPQU_ROWS + 5, "every look is counted");
        CHECK(!strcmp(s->rows[SPQU_ROWS - 1].label, "(others)") && s->rows[SPQU_ROWS - 1].seen == 6, "the rest share a row");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "queues") == 0 || strcmp(mode, "queues-gone") == 0) {
        BOOL gone = strcmp(mode, "queues-gone") == 0;
        sptr_second = 5e7;
        boot("5");
        dispatch_group_t all = dispatch_group_create();
        // Two queues, one busy three times as long as the other, and a thread with a name, which isn't theirs.
        __block uint64_t sum = 0;
        void (^spin)(uint64_t) = ^(uint64_t ns) {
            for (uint64_t end = sp_frame_now() + ns; sp_frame_now() < end;) sum++;
        };
        for (int k = 0; k < 2; k++) {
            dispatch_queue_t q = dispatch_queue_create(k ? "toy.seldom" : "toy.often", NULL);
            dispatch_group_async(all, q, ^{
                while (!atomic_load(&stop_workers)) spin(k ? 1000000 : 3000000), usleep(k ? 3000 : 1000);
            });
        }
        pthread_t named;
        pthread_create(&named, NULL, burn_worker, (void *)"toy worker burn");
        // Queues made, used and freed as fast as they go, so many are read as they disappear.
        if (gone) for (int k = 0; k < 3; k++) dispatch_group_async(all, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            while (!atomic_load(&stop_workers)) @autoreleasepool {
                dispatch_group_t one = dispatch_group_create();
                for (int i = 0; i < 8; i++) {
                    char *name = strdup("toy.gone");
                    dispatch_queue_t q = dispatch_queue_create(name, NULL);
                    memset(name, 1, strlen(name)), free(name);  // libdispatch keeps its own copy
                    dispatch_group_async(one, q, ^{ spin(20000); });
                }
                dispatch_group_wait(one, DISPATCH_TIME_FOREVER);
            }
        });
        BOOL got = wait_for_reports(gone ? 4 : 2, 400);
        atomic_store(&stop_workers, YES);
        pthread_join(named, NULL);
        dispatch_group_wait(all, DISPATCH_TIME_FOREVER);
        CHECK(got, "reports emitted");
        int often = 0, seldom = 0, dead = 0, odd = 0;
        for (NSString *rep in reports()) {
            NSRange at = [rep rangeOfString:@"queues of the unnamed threads: "];
            CHECK(at.length, "each report has the queues");
            for (NSString *line in [[rep substringFromIndex:at.location] componentsSeparatedByString:@"\n"]) {
                if ([line hasSuffix:@" toy.often"]) often += line.intValue;
                else if ([line hasSuffix:@" toy.seldom"]) seldom += line.intValue;
                else if ([line hasSuffix:@" toy.gone"]) dead += line.intValue;
                else if ([line containsString:@"x "] && [line containsString:@"% ~"] && [line containsString:@"toy"]) odd++;
            }
        }
        CHECK(!odd, "no broken labels");
        if (gone) CHECK(dead > 0, "queues that come and go are named (%d)", dead);
        else CHECK(often > seldom && seldom > 0, "the busier queue is seen more (%d and %d)", often, seldom);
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

    if (strcmp(mode, "main-no-report") == 0) {
        boot_main(NULL, "60");
        drive_frames(15, 10000);
        CHECK(sptr_interval_s == 0 && sptr_main_samples == 0, "disabled when SP_THREAD_REPORT is off");
        CHECK(sptr_wake == nil, "no semaphore allocated");
        CHECK(!has_thread_named("sp threads"), "no sp threads thread");
        CHECK([log_text() containsString:@"SP_MAIN_SAMPLES=60 ignored because SP_THREAD_REPORT is off"],
              "logged warning when SP_MAIN_SAMPLES set without SP_THREAD_REPORT");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "main-report") == 0 || strcmp(mode, "main-sample") == 0) {
        sptr_second = 6e7;  // 5 s interval -> 300 ms real time
        boot_main("5", "20");
        uint64_t deadline = sp_frame_now() + 2500000000ull;
        NSString *rep = nil;
        // One that's all written ("cost:" is its last line) and got all its samples: a stop that the machine itself drew
        // out, as a virtual Mac does, ends a report's sampling early, as it should, and two or three samples may miss the burn.
        while (sp_frame_now() < deadline && (![rep containsString:@"\n  cost: "] || [rep containsString:@"[sample cap hit]"])) {
            sp_uikit_pump(NO);
            uint64_t b0 = sp_frame_now();
            while (sp_frame_now() - b0 < 4000000ull) toy_main_burn(20000);
            usleep(1500);
            sp_stats_frame(nil);
            rep = reports().lastObject;
        }
        CHECK(rep, "main-report emitted a report");
        if (strcmp(mode, "main-sample") == 0) {
            fprintf(out, "%s\n", rep.UTF8String);
            unlink(log_path);
            return 0;
        }
        // A virtual Mac (GitHub's) gives no per-thread P/E counters: read them directly so a real Mac still fails
        // if the shim stops reporting clock, IPC, and instructions, and one without them checks for "fast   ?".
        uint64_t main_tid = 0;
        pthread_threadid_np(NULL, &main_tid);
        sptr_ptc ptc = {0};
        int got = proc_pidinfo(getpid(), SPTR_PROC_PIDTHREADCOUNTS, main_tid, &ptc, sizeof ptc);
        BOOL has_ptc = got >= (int)(8 + 2 * sizeof(sptr_ptcd)) && ptc.ptc_len >= 2;
        BOOL has_instr = has_ptc && (ptc.ptc_counts[0].instructions + ptc.ptc_counts[1].instructions) > 0;
        if (has_ptc) {
            CHECK([rep containsString:@"main: fast "] && [rep containsString:@" per cycle"], "has main clock and IPC");
            if (has_instr) CHECK([rep containsString:@"M instructions/frame"], "has main instructions/frame");
            else CHECK(![rep containsString:@"M instructions/frame"], "without instruction counter: no M instructions/frame");
        } else {
            CHECK([rep containsString:@"fast   ?"], "without thread counters: fast ?");
            CHECK(![rep containsString:@"main: fast "] && ![rep containsString:@"M instructions/frame"],
                  "without thread counters: no main clock or instructions line");
        }
        CHECK([rep containsString:@"main samples: "] && [rep containsString:@"running,"] && [rep containsString:@"waiting)"],
              "has main samples running/waiting counts");
        CHECK([rep containsString:@"cap 500 us/sample, 5000 us/report"], "states per-sample and per-report caps");
        CHECK([rep containsString:@"main running by image ("], "has running by image breakdown");
        CHECK([rep containsString:@"main non-client leaves (running, top 12):"], "has non-client leaves");
        CHECK([rep containsString:@"toy_main_burn"], "names main burn leaf");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "main-client-shim") == 0) {
        // Treat this test binary as the client -> running samples grouped under "client" with image+offset leaves.
        const char *slash = strrchr(argv[0], '/');
        const char *self_img = slash ? slash + 1 : argv[0];
        sptr_second = 6e7;
        sptr_test_client_image = self_img;
        boot_main("5", "20");
        uint64_t deadline = sp_frame_now() + 2500000000ull;
        while (sp_frame_now() < deadline && reports().count < 1) {
            sp_uikit_pump(NO);
            uint64_t b0 = sp_frame_now();
            while (sp_frame_now() - b0 < 6000000ull) toy_main_burn(20000);
            sp_stats_frame(nil);
        }
        NSArray<NSString *> *reps = reports();
        CHECK(reps.count >= 1, "client classification report emitted");
        NSString *rep = reps.firstObject;
        CHECK([rep containsString:@"client "], "client samples grouped as client in image breakdown");
        NSString *prefix = [NSString stringWithFormat:@"%s+0x", self_img];
        CHECK([rep containsString:@"main client: "] && [rep containsString:prefix],
              "client section prints count and image+offset leaves");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "main-shim-above") == 0) {
        // Treat this test binary as a shim while main hammers malloc/free -> non-client malloc leaves show "via <imgname> (toy_shim_malloc)".
        const char *slash = strrchr(argv[0], '/');
        const char *self_img = slash ? slash + 1 : argv[0];
        sptr_second = 6e7;
        sptr_test_shim_image = self_img;
        boot_main("5", "30");
        uint64_t deadline = sp_frame_now() + 2500000000ull;
        while (sp_frame_now() < deadline && reports().count < 1) {
            sp_uikit_pump(NO);
            uint64_t b0 = sp_frame_now();
            while (sp_frame_now() - b0 < 6000000ull) toy_shim_malloc(500);
            sp_stats_frame(nil);
        }
        NSArray<NSString *> *reps = reports();
        CHECK(reps.count >= 1, "shim-above report emitted");
        NSString *rep = reps.firstObject;
        NSString *via = [NSString stringWithFormat:@" via %s (toy_shim_malloc)", self_img];
        CHECK([rep containsString:via], "non-client leaf attributes first shim frame above it");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "main-malloc") == 0) {
        sptr_second = 4e7;  // 200 ms
        boot_main("5", "30");
        uint64_t deadline = sp_frame_now() + 3000000000ull;
        while (sp_frame_now() < deadline && reports().count < 2) {
            sp_uikit_pump(NO);
            toy_shim_malloc(1000);
            sp_stats_frame(nil);
        }
        CHECK(reports().count >= 2, "sampled malloc-heavy main thread across 2 reports without deadlock");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "main-hitch") == 0) {
        sptr_second = 5e7;  // 250 ms
        atomic_store_explicit(&sp_hitch_want, 12345ull, memory_order_release);
        boot_main("5", "15");
        BOOL got = wait_for_reports(1, 80);
        atomic_store_explicit(&sp_hitch_want, 0, memory_order_release);
        NSArray<NSString *> *reps = reports();
        CHECK(got && reps.count >= 1, "report emitted while hitch watcher active");
        NSString *rep = reps.firstObject;
        CHECK([rep containsString:@"main samples: 0 (0 running, 0 waiting)"], "took 0 main samples while hitch watcher active");
        CHECK([rep containsString:@"skipped (hitch)"], "recorded hitch skips");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "main-caps") == 0) {
        sptr_second = 5e7;
        sptr_main_stop_budget_ns = 1;  // 1 ns cap: first sample trips total budget
        boot_main("5", "20");
        BOOL got = wait_for_reports(1, 80);
        NSArray<NSString *> *reps = reports();
        CHECK(got && reps.count >= 1, "report emitted with tiny stop cap");
        NSString *rep = reps.firstObject;
        CHECK([rep containsString:@"main samples: 1 ("], "stopped after 1 sample once cap tripped");
        CHECK([rep containsString:@"[report cap hit]"], "flagged report cap hit");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "main-background") == 0) {
        sptr_second = 6e7;
        sptr_main_mid_hook = trigger_background_mid_main;
        boot_main("5", "20");
        for (int i = 0; i < 80 && !atomic_load(&mid_hook_fired); i++) {
            sp_uikit_pump(NO);
            toy_main_burn(40000);
            usleep(5000);
            sp_stats_frame(nil);
        }
        CHECK(atomic_load(&mid_hook_fired) == 1, "mid-interval background hook fired during main sampling");
        usleep(100000);
        CHECK(reports().count == 0, "aborted mid-interval emitted no partial report");

        sptr_main_mid_hook = NULL;
        gate_closed = NO;
        sp_stats_set_mode(SP_MODE_ACTIVE);
        BOOL got = wait_for_reports(1, 100);
        CHECK(got && reports().count >= 1, "main sampling resumed cleanly after returning to foreground");
        unlink(log_path);
        return 0;
    }

    if (strcmp(mode, "main-bench") == 0) {
        // Synthetic ~60 fps loop: fixed deterministic CPU work + fixed 6 ms sleep (no sleep
        // compensation, so any main-thread stop shows directly in both work_ms and frame_ms).
        // Usage: ./threads main-bench <0|60> <secs>
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        const char *ms_val = argc >= 3 ? argv[2] : "0";
        double run_s = argc >= 4 ? atof(argv[3]) : 2.5;
        if (run_s < 1.0) run_s = 1.0;
        if (atoi(ms_val) > 0) {
            // Scale 30 s report interval to 80% of run_s so a full 60-sample report always finishes in the window.
            sptr_second = ((run_s * 0.80) / 30.0) * 1e9;
            boot_main("30", ms_val);
        } else {
            boot_main(NULL, NULL);
        }

        int burn_iters = 5000000;
        int cap_frames = (int)(run_s * 200.0) + 64;
        double *ft = calloc((size_t)cap_frames, sizeof *ft);
        double *wt = calloc((size_t)cap_frames, sizeof *wt);
        // Warmup 10 frames.
        for (int i = 0; i < 10; i++) {
            sp_uikit_pump(NO);
            toy_main_burn(burn_iters);
            toy_shim_malloc(200);
            usleep(6000);
            sp_stats_frame(nil);
        }
        uint64_t bench_start = sp_frame_now();
        uint64_t bench_ns = (uint64_t)(run_s * 1e9);
        int nframes = 0;
        while (sp_frame_now() - bench_start < bench_ns && nframes < cap_frames) {
            uint64_t f0 = sp_frame_now();
            sp_uikit_pump(NO);
            toy_main_burn(burn_iters);
            toy_shim_malloc(200);
            uint64_t w1 = sp_frame_now();
            usleep(6000);
            sp_stats_frame(nil);
            uint64_t f1 = sp_frame_now();
            wt[nframes] = (double)(w1 - f0) / 1e6;
            ft[nframes] = (double)(f1 - f0) / 1e6;
            nframes++;
        }
        for (int i = 1; i < nframes; i++) {
            double kf = ft[i], kw = wt[i];
            int jf = i - 1, jw = i - 1;
            while (jf >= 0 && ft[jf] > kf) { ft[jf + 1] = ft[jf]; jf--; }
            ft[jf + 1] = kf;
            while (jw >= 0 && wt[jw] > kw) { wt[jw + 1] = wt[jw]; jw--; }
            wt[jw + 1] = kw;
        }
        NSArray<NSString *> *reps = reports();
        NSString *stopped_line = @"(none)";
        for (NSString *rep in reps) {
            for (NSString *line in [rep componentsSeparatedByString:@"\n"]) {
                if ([line containsString:@"main samples:"]) stopped_line = line;
            }
        }
        fprintf(out, "main_samples=%s frames=%d work_med=%.3f frame_med=%.3f p95=%.3f max=%.3f reports=%lu | %s\n",
                ms_val, nframes, wt[nframes / 2], ft[nframes / 2], ft[(int)(nframes * 0.95)], ft[nframes - 1],
                (unsigned long)reps.count, stopped_line.UTF8String);
        free(ft);
        free(wt);
        unlink(log_path);
        return 0;
    }

    fprintf(stderr, "unknown mode: %s\n", mode);
    unlink(log_path);
    return 2;
}

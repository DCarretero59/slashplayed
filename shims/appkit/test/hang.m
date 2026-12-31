// Pausing the game's hang watcher in the background (sphang.m, sphang.h, SP_HANG_PAUSE) on the Mac,
// with the real stats path (spstats.m) and spuikit.m, on a toy client of our own. Built as pool.m is,
// one case per process:
//   ./hang <rules|spin|ticks|busy|malloc|quit_during|quit_after|two_trips|dead|sigstop|timeout|real_hang|log_mode|missing|off|refuse_mutex|refuse_unfair|refuse_pipe|allow_calls|malloc_zone|bench_one>
#import <UIKit/UIKit.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <sys/select.h>
#include <sys/wait.h>
#include <unistd.h>

extern int __ulock_wait(uint32_t operation, void *addr, uint64_t value, uint32_t timeout);
extern int __ulock_wake(uint32_t operation, void *addr, uint64_t wake_value);

#define NSApplication SPHangTestApplication
#define NSAlert SPHangTestAlert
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
static BOOL sp_thermal_take_shown_line(char *out, size_t size) { (void)out; (void)size; return NO; }
static void sp_thermal_shown_peek(int *late, int *shown) { *late = *shown = 0; }
static int sp_thermal_auto_wanted(void) { return 0; }
static void sp_thermal_note_present_gap(uint64_t gap_ns) { (void)gap_ns; }
static void sp_thermal_auto_tick(uint64_t total_frames, int is_active_mode) { (void)total_frames; (void)is_active_mode; }
#include <os/log.h>
#define os_proc_available_memory test_available
size_t test_available(void) { return 0; }
#include "../spstats.m"

static FILE *out;
static char log_path[PATH_MAX];
static NSString *log_text(void) {
    fflush(stderr);
    return [NSString stringWithContentsOfFile:@(log_path) encoding:NSUTF8StringEncoding error:nil] ?: @"";
}

#define CHECK(is, ...) do { \
    BOOL ok = !!(is); \
    fprintf(out, __VA_ARGS__); \
    fprintf(out, "%s\n", ok ? "" : ": FAIL"); \
    if (!ok) { fputs(log_text().UTF8String, out); exit(1); } \
} while (0)

static int suspend_count_of(pthread_t t) {
    thread_basic_info_data_t b;
    mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
    if (thread_info(pthread_mach_thread_np(t), THREAD_BASIC_INFO, (thread_info_t)&b, &n) != KERN_SUCCESS) return -1;
    return b.suspend_count;
}

static uint64_t thread_cpu_ns(pthread_t t) {
    thread_extended_info_data_t x;
    mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    if (thread_info(pthread_mach_thread_np(t), THREAD_EXTENDED_INFO, (thread_info_t)&x, &n) != KERN_SUCCESS) return 0;
    return x.pth_user_time + x.pth_system_time;
}

static BOOL wait_until(double limit_s, BOOL (^pred)(void)) {
    double end = sp_hang_now() + limit_s;
    while (sp_hang_now() < end) {
        if (pred()) return YES;
        usleep(5000);
    }
    return pred();
}

static void emit_frames(int count, useconds_t step_us) {
    for (int i = 0; i < count; i++) {
        sp_stats_frame(nil);
        if (step_us) usleep(step_us);
    }
}

static void set_report_window(double s) {
    sp_hang_ensure_init();
    os_unfair_lock_lock(&sp_hang_lock);
    sp_hang_state.cfg.report_after_s = s;
    os_unfair_lock_unlock(&sp_hang_lock);
}

// ---- Case 1: pure-C state machine rules on a synthetic clock (sphang.h)

static void case_rules(void) {
    CHECK(sphang_parse_mode(NULL) == SPHANG_MODE_PAUSE, "unset -> pause");
    CHECK(sphang_parse_mode("") == SPHANG_MODE_PAUSE, "empty -> pause");
    CHECK(sphang_parse_mode("1") == SPHANG_MODE_PAUSE, "1 -> pause");
    CHECK(sphang_parse_mode("0") == SPHANG_MODE_OFF, "0 -> off");
    CHECK(sphang_parse_mode("log") == SPHANG_MODE_LOG, "log -> log");

    sphang h;
    char buf[192];

    // Normal trip: pause, return, require >= 30 frames AND >= 1.0 s, then 60 s CPU report.
    sphang_init(&h, SPHANG_MODE_PAUSE);
    CHECK(sphang_enter_background(&h, 10.0) == SPHANG_ACT_TRY_SUSPEND, "bg requests try");
    CHECK(!sphang_suspend_result(&h, 10.0, SPHANG_TRY_PAUSED), "paused needs no retry");
    sphang_set_where(&h, "__semwait_signal");
    CHECK(h.suspended && h.phase == SPHANG_PAUSED, "state paused");
    CHECK(sphang_enter_foreground(&h, 71.0, 1000, true, 5000000) == SPHANG_ACT_NONE, "fg enters returning");
    CHECK(h.phase == SPHANG_RETURNING && h.suspended, "still suspended on return");
    // 30 frames in 0.5 s: not yet 1 s.
    CHECK(sphang_check_resume(&h, 71.5, 1030) == SPHANG_ACT_NONE, "30 frames before 1 s waits");
    // 1.2 s with only 29 frames: not yet 30 frames.
    CHECK(sphang_check_resume(&h, 72.2, 1029) == SPHANG_ACT_NONE, "29 frames after 1 s waits");
    // Both >= 30 frames and >= 1.0 s: resumes!
    CHECK(sphang_check_resume(&h, 72.2, 1030) == SPHANG_ACT_RESUME, "30 frames and 1.2 s resumes");
    sphang_did_resume(&h, false);
    CHECK(!h.suspended && h.phase == SPHANG_IDLE, "idle after resume");
    sphang_trip_text(&h, buf, sizeof buf);
    CHECK(strstr(buf, "hang watcher: paused 62.2 s (in __semwait_signal), resumed 1.2 s after return (30 frames)") != NULL,
          "trip line: %s", buf);
    // 60 s CPU report
    CHECK(!sphang_check_cpu_report(&h, 130.9), "no cpu report before 60 s");
    CHECK(sphang_check_cpu_report(&h, 131.0), "cpu report at 60 s");
    CHECK(!sphang_check_cpu_report(&h, 132.0), "cpu report fires once");
    sphang_cpu_text(60.0, true, 125000000ULL, buf, sizeof buf);
    CHECK(strcmp(buf, "hang watcher: 60 s after return, CPU time 0.12 s") == 0 ||
          strcmp(buf, "hang watcher: 60 s after return, CPU time 0.13 s") == 0,
          "cpu line: %s", buf);

    // 10 s safety cap with 0 frames.
    sphang_init(&h, SPHANG_MODE_PAUSE);
    sphang_enter_background(&h, 10.0);
    sphang_suspend_result(&h, 10.0, SPHANG_TRY_PAUSED);
    sphang_enter_foreground(&h, 20.0, 500, true, 0);
    CHECK(sphang_check_resume(&h, 29.9, 500) == SPHANG_ACT_NONE, "stays paused at 9.9 s");
    CHECK(sphang_check_resume(&h, 30.0, 500) == SPHANG_ACT_RESUME, "resumes at 10.0 s cap");
    sphang_did_resume(&h, false);
    sphang_trip_text(&h, buf, sizeof buf);
    CHECK(strstr(buf, "resumed after 10.0 s limit (0 frames)") != NULL, "cap line: %s", buf);

    // Second trip starting before resume must NOT call try_suspend again.
    sphang_init(&h, SPHANG_MODE_PAUSE);
    CHECK(sphang_enter_background(&h, 10.0) == SPHANG_ACT_TRY_SUSPEND, "trip 1 bg");
    sphang_suspend_result(&h, 10.0, SPHANG_TRY_PAUSED);
    sphang_enter_foreground(&h, 20.0, 100, true, 0);
    CHECK(h.phase == SPHANG_RETURNING && h.suspended, "returning from trip 1");
    CHECK(sphang_enter_background(&h, 20.3) == SPHANG_ACT_NONE, "trip 2 does NOT suspend again");
    CHECK(h.phase == SPHANG_PAUSED && h.suspended, "still one suspend outstanding");
    sphang_enter_foreground(&h, 30.0, 105, true, 0);
    CHECK(sphang_check_resume(&h, 31.0, 135) == SPHANG_ACT_RESUME, "resumes after trip 2");
    sphang_did_resume(&h, false);
    CHECK(!h.suspended, "single suspend given back");

    // Busy retries: 19 retries, 20th gives up.
    sphang_init(&h, SPHANG_MODE_PAUSE);
    sphang_enter_background(&h, 10.0);
    for (int i = 0; i < SPHANG_RETRY_MAX - 1; i++)
        CHECK(sphang_suspend_result(&h, 10.0 + i * 0.05, SPHANG_TRY_BUSY), "retry %d", i + 1);
    CHECK(!sphang_suspend_result(&h, 11.0, SPHANG_TRY_BUSY), "gives up on 20th");
    CHECK(!h.suspended && h.phase == SPHANG_SKIPPED && h.why == SPHANG_WHY_BUSY, "skipped busy");
    sphang_set_where(&h, "__psynch_mutexwait");
    CHECK(sphang_enter_foreground(&h, 20.0, 0, true, 0) == SPHANG_ACT_LOG_TRIP, "logs skipped trip");
    sphang_trip_text(&h, buf, sizeof buf);
    CHECK(strstr(buf, "last seen in __psynch_mutexwait after 20 tries") != NULL, "busy line: %s", buf);

    // Log mode: never suspends, logs trip + arms 60 s CPU watch.
    sphang_init(&h, SPHANG_MODE_LOG);
    CHECK(sphang_enter_background(&h, 10.0) == SPHANG_ACT_NONE, "log mode bg touches nothing");
    CHECK(!h.suspended, "log mode never suspends");
    CHECK(sphang_enter_foreground(&h, 30.0, 0, true, 100) == SPHANG_ACT_LOG_TRIP, "log mode logs trip");
    CHECK(h.cpu_watch_active, "log mode arms cpu report");
    sphang_trip_text(&h, buf, sizeof buf);
    CHECK(strstr(buf, "SP_HANG_PAUSE=log") != NULL, "log line: %s", buf);

    // Terminate while paused and while returning.
    sphang_init(&h, SPHANG_MODE_PAUSE);
    sphang_enter_background(&h, 10.0);
    sphang_suspend_result(&h, 10.0, SPHANG_TRY_PAUSED);
    CHECK(sphang_terminate(&h, 15.0, 0) == SPHANG_ACT_RESUME, "terminate resumes paused");
    sphang_did_resume(&h, false);
    CHECK(!h.suspended, "resumed on terminate");

    // Off mode: does nothing.
    sphang_init(&h, SPHANG_MODE_OFF);
    CHECK(sphang_enter_background(&h, 10.0) == SPHANG_ACT_NONE, "off bg");
    CHECK(sphang_enter_foreground(&h, 20.0, 0, true, 0) == SPHANG_ACT_NONE, "off fg");
}

// ---- Toy heartbeat watcher: sleeps 20 ms, checks heartbeat age, spins 400 ms if stale (> 0.25 s).

typedef struct {
    _Atomic uint64_t heartbeat_ns;
    _Atomic int stop;
    _Atomic int ready;
    _Atomic int spins;
    _Atomic uint64_t ticks;
    double limit_s;
    double spin_s;
} toy_watcher;

static void *toy_watcher_main(void *arg) {
    toy_watcher *w = (toy_watcher *)arg;
    pthread_setname_np(SPHANG_THREAD_NAME);
    atomic_store(&w->ready, 1);
    while (!atomic_load(&w->stop)) {
        usleep(20000);
        if (atomic_load(&w->stop)) break;
        atomic_fetch_add(&w->ticks, 1);
        uint64_t hb = atomic_load(&w->heartbeat_ns);
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        if (hb && (double)(now - hb) / 1e9 > w->limit_s) {
            atomic_fetch_add(&w->spins, 1);
            uint64_t end = now + (uint64_t)(w->spin_s * 1e9);
            volatile uint64_t acc = 0;
            while (!atomic_load(&w->stop) && clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) < end) {
                for (int i = 0; i < 4096; i++) acc += (uint64_t)i * 3u;
            }
            (void)acc;
            // Reset heartbeat after one report burst so subsequent checks start fresh.
            atomic_store(&w->heartbeat_ns, clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW));
        }
    }
    return NULL;
}

static void start_watcher(pthread_t *t, toy_watcher *w, double limit_s, double spin_s) {
    memset(w, 0, sizeof *w);
    w->limit_s = limit_s;
    w->spin_s = spin_s;
    atomic_store(&w->heartbeat_ns, clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW));
    pthread_create(t, NULL, toy_watcher_main, w);
    wait_until(2.0, ^BOOL{ return atomic_load(&w->ready) != 0; });
    usleep(30000);  // ensure it is in usleep (WAITING)
}

static void stop_watcher(pthread_t t, toy_watcher *w) {
    atomic_store(&w->stop, 1);
    pthread_join(t, NULL);
}

// ---- Case 2: heartbeat watcher spins without pause (SP_HANG_PAUSE=0) and doesn't with pause (default)

static void run_spin_trial(BOOL expect_spin) {
    toy_watcher w;
    pthread_t t;
    start_watcher(&t, &w, 0.25, 0.35);
    set_report_window(0.25);

    uint64_t cpu0 = thread_cpu_ns(t);
    // Enter background: main loop stops updating heartbeat for 0.45 s (> 0.25 s limit).
    sp_hang_enter_background();
    if (!expect_spin) CHECK(suspend_count_of(t) == 1, "paused watcher has suspend_count 1");
    usleep(450000);

    // Return to foreground: main loop resumes updating heartbeat and presenting frames!
    sp_hang_enter_foreground();
    double t0 = sp_hang_now();
    for (int i = 0; i < 35 || (sp_hang_now() - t0) < 1.15; i++) {
        atomic_store(&w.heartbeat_ns, clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW));
        sp_stats_frame(nil);
        usleep(33000);
    }
    // Keep heartbeating briefly so any spin would have happened and the CPU report fires.
    for (int i = 0; i < 12; i++) {
        atomic_store(&w.heartbeat_ns, clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW));
        usleep(30000);
    }
    uint64_t cpu_delta = thread_cpu_ns(t) - cpu0;
    int spins = atomic_load(&w.spins);
    stop_watcher(t, &w);

    if (expect_spin) {
        CHECK(spins >= 1, "without pause, watcher spun (%d spins, %.1f ms CPU)", spins, cpu_delta / 1e6);
        CHECK(cpu_delta > 150000000ULL, "without pause, CPU > 150 ms (got %.1f ms)", cpu_delta / 1e6);
    } else {
        CHECK(spins == 0, "with pause, watcher did not spin (%d spins, %.1f ms CPU)", spins, cpu_delta / 1e6);
        CHECK(cpu_delta < 50000000ULL, "with pause, CPU < 50 ms (got %.1f ms)", cpu_delta / 1e6);
        CHECK(wait_until(2.0, ^{ return [log_text() containsString:@"hang watcher: paused"]; }), "trip logged");
        CHECK(wait_until(2.0, ^{ return [log_text() containsString:@"after return, CPU time"]; }), "cpu report logged");
    }
}

static void case_spin(void) {
    // Default mode (pause) in this process; SP_HANG_PAUSE=0 tested via case_spin_off.
    const char *env = getenv("SP_HANG_PAUSE");
    BOOL off = (env && !strcmp(env, "0"));
    run_spin_trial(off);
}

// ---- Case 3: watcher counting its own ticks freezes while paused and resumes after return

static void case_ticks(void) {
    toy_watcher w;
    pthread_t t;
    start_watcher(&t, &w, 60.0, 0.01);

    sp_hang_enter_background();
    CHECK(suspend_count_of(t) == 1, "suspended in background");
    uint64_t t_bg0 = atomic_load(&w.ticks);
    usleep(250000);
    uint64_t t_bg1 = atomic_load(&w.ticks);
    CHECK(t_bg1 == t_bg0, "0 ticks while paused (%llu -> %llu)", (unsigned long long)t_bg0, (unsigned long long)t_bg1);

    sp_hang_enter_foreground();
    // 10 frames in 0.2 s: must STILL be suspended!
    emit_frames(10, 20000);
    CHECK(suspend_count_of(t) == 1, "still suspended after 10 frames / 0.2 s");
    // 25 more frames over 1.0 s: now >= 30 frames and >= 1.0 s -> resumed!
    emit_frames(25, 40000);
    CHECK(wait_until(2.0, ^BOOL{ return suspend_count_of(t) == 0; }), "resumed after >=30 frames & >=1 s");
    uint64_t t_fg0 = atomic_load(&w.ticks);
    toy_watcher *wp = &w;
    CHECK(wait_until(2.0, ^BOOL{ return atomic_load(&wp->ticks) > t_fg0 + 3; }), "ticks advance again after resume");
    stop_watcher(t, &w);
}

// ---- Case 4: busy thread (never waiting) is left alone after 5 tries

static _Atomic int busy_stop;
static _Atomic int busy_ready;
static void *busy_main(void *arg) {
    (void)arg;
    pthread_setname_np(SPHANG_THREAD_NAME);
    atomic_store(&busy_ready, 1);
    volatile uint64_t x = 0;
    while (!atomic_load(&busy_stop)) x++;
    (void)x;
    return NULL;
}

static void case_busy(void) {
    pthread_t t;
    pthread_create(&t, NULL, busy_main, NULL);
    wait_until(2.0, ^BOOL{ return atomic_load(&busy_ready) != 0; });
    usleep(10000);

    sp_hang_enter_background();
    // Wait for all 20 tries (20 * 50 ms = 1.0 s) to finish.
    CHECK(wait_until(3.0, ^{
        os_unfair_lock_lock(&sp_hang_lock);
        BOOL done = (sp_hang_state.phase == SPHANG_SKIPPED);
        os_unfair_lock_unlock(&sp_hang_lock);
        return done;
    }), "gave up after retries");
    CHECK(suspend_count_of(t) == 0, "busy thread left unsuspended");
    sp_hang_enter_foreground();
    CHECK(wait_until(2.0, ^{ return [log_text() containsString:@"last seen in the game's code after 20 tries"]; }),
          "logged busy reason (the game's code)");

    atomic_store(&busy_stop, 1);
    pthread_join(t, NULL);
}

// ---- Case 5: tight malloc/free loop with a lock: 200 suspend rounds, zero deadlocks

static _Atomic int malloc_stop;
static _Atomic int malloc_ready;
static pthread_mutex_t malloc_mu = PTHREAD_MUTEX_INITIALIZER;
static void *malloc_main(void *arg) {
    (void)arg;
    pthread_setname_np(SPHANG_THREAD_NAME);
    atomic_store(&malloc_ready, 1);
    while (!atomic_load(&malloc_stop)) {
        pthread_mutex_lock(&malloc_mu);
        void *p = malloc(128);
        if (p) {
            memset(p, 0x5a, 128);
            free(p);
        }
        pthread_mutex_unlock(&malloc_mu);
    }
    return NULL;
}

static void case_malloc(void) {
    pthread_t t;
    pthread_create(&t, NULL, malloc_main, NULL);
    wait_until(2.0, ^BOOL{ return atomic_load(&malloc_ready) != 0; });
    thread_act_t port = pthread_mach_thread_np(t);

    sp_hang_ensure_init();
    for (int i = 0; i < 200; i++) {
        sphang_try_result r = sp_hang_try_suspend_port(port, NULL, NULL);
        // Exercise BOTH malloc and the mutex immediately: if we held the thread inside either, this deadlocks!
        void *q = malloc(256);
        free(q);
        pthread_mutex_lock(&malloc_mu);
        pthread_mutex_unlock(&malloc_mu);
        if (r == SPHANG_TRY_PAUSED) thread_resume(port);
        usleep(200);
    }
    CHECK(suspend_count_of(t) == 0, "no leftover suspend after 200 malloc rounds");
    atomic_store(&malloc_stop, 1);
    pthread_join(t, NULL);
}

// ---- Case 6: quit during a background trip

static void case_quit_during(void) {
    toy_watcher w;
    pthread_t t;
    start_watcher(&t, &w, 60.0, 0.01);

    sp_hang_enter_background();
    CHECK(suspend_count_of(t) == 1, "suspended in background");
    sp_hang_will_terminate();
    CHECK(suspend_count_of(t) == 0, "resumed immediately on quit during trip");
    stop_watcher(t, &w);  // proves pthread_join does not hang
    CHECK([log_text() containsString:@"resumed on quit"], "logged resumed on quit");
}

// ---- Case 7: quit right after return (while SPHANG_RETURNING)

static void case_quit_after(void) {
    toy_watcher w;
    pthread_t t;
    start_watcher(&t, &w, 60.0, 0.01);

    sp_hang_enter_background();
    CHECK(suspend_count_of(t) == 1, "suspended in background");
    sp_hang_enter_foreground();
    emit_frames(5, 10000);
    CHECK(suspend_count_of(t) == 1, "still suspended before 30 frames / 1 s");
    sp_hang_will_terminate();
    CHECK(suspend_count_of(t) == 0, "resumed immediately on quit right after return");
    stop_watcher(t, &w);
    CHECK([log_text() containsString:@"resumed on quit"], "logged resumed on quit");
}

// ---- Case 8: two quick trips before the first resumes — never double-suspends

static void case_two_trips(void) {
    toy_watcher w;
    pthread_t t;
    start_watcher(&t, &w, 60.0, 0.01);

    sp_hang_enter_background();
    CHECK(suspend_count_of(t) == 1, "trip 1 suspend_count == 1");
    sp_hang_enter_foreground();
    emit_frames(5, 10000);
    CHECK(suspend_count_of(t) == 1, "still suspended between trips");

    // Second trip starts before resume!
    sp_hang_enter_background();
    CHECK(suspend_count_of(t) == 1, "trip 2 did NOT double-suspend (suspend_count == 1)");
    usleep(100000);
    sp_hang_enter_foreground();
    emit_frames(35, 35000);
    CHECK(wait_until(2.0, ^BOOL{ return suspend_count_of(t) == 0; }), "single suspend given back after trip 2");
    stop_watcher(t, &w);
}

// ---- Case 9: thread ends during a trip (dead port is not an error)

static _Atomic int dead_ready;
static _Atomic int dead_stop;
static void *dead_main(void *arg) {
    (void)arg;
    pthread_setname_np(SPHANG_THREAD_NAME);
    atomic_store(&dead_ready, 1);
    while (!atomic_load(&dead_stop)) usleep(20000);
    return NULL;
}

static void case_dead(void) {
    pthread_t t;
    pthread_create(&t, NULL, dead_main, NULL);
    wait_until(2.0, ^BOOL{ return atomic_load(&dead_ready) != 0; });
    usleep(30000);
    thread_act_t port = pthread_mach_thread_np(t);

    sp_hang_enter_background();
    CHECK(suspend_count_of(t) == 1, "suspended before thread exit");
    // Let the thread exit and join so sp_hang_port becomes a genuine dead Mach port name.
    atomic_store(&dead_stop, 1);
    thread_resume(port);
    pthread_join(t, NULL);

    sp_hang_enter_foreground();
    emit_frames(35, 35000);
    CHECK(wait_until(2.0, ^{ return [log_text() containsString:@"thread ended before resume"]; }),
          "dead port handled cleanly");
    os_unfair_lock_lock(&sp_hang_lock);
    BOOL clean = !sp_hang_state.suspended && sp_hang_port == MACH_PORT_NULL;
    os_unfair_lock_unlock(&sp_hang_lock);
    CHECK(clean, "state cleared after dead port");
}

// ---- Case 10: process itself stopped (SIGSTOP) and continued (SIGCONT) during trip

static void case_sigstop(void) {
    toy_watcher w;
    pthread_t t;
    start_watcher(&t, &w, 60.0, 0.01);

    sp_hang_enter_background();
    CHECK(suspend_count_of(t) == 1, "suspended before SIGSTOP");

    pid_t me = getpid();
    pid_t child = fork();
    CHECK(child >= 0, "fork helper for SIGSTOP/SIGCONT");
    if (child == 0) {
        usleep(30000);
        kill(me, SIGSTOP);
        usleep(150000);
        kill(me, SIGCONT);
        _exit(0);
    }
    int status = 0;
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}

    CHECK(suspend_count_of(t) == 1, "still suspended right after SIGCONT");
    sp_hang_enter_foreground();
    emit_frames(35, 35000);
    CHECK(wait_until(2.0, ^BOOL{ return suspend_count_of(t) == 0; }), "resumed cleanly after SIGSTOP/SIGCONT");
    uint64_t t0 = atomic_load(&w.ticks);
    toy_watcher *wp = &w;
    CHECK(wait_until(2.0, ^BOOL{ return atomic_load(&wp->ticks) > t0 + 3; }), "ticks advance after SIGCONT");
    stop_watcher(t, &w);
}

// ---- Case 11: 10 s limit when no frame comes after return (real 10.0 s default)

static void case_timeout(void) {
    toy_watcher w;
    pthread_t t;
    start_watcher(&t, &w, 60.0, 0.01);

    sp_hang_enter_background();
    CHECK(suspend_count_of(t) == 1, "suspended in background");
    sp_hang_enter_foreground();
    // Deliver 0 frames. Must still be suspended at 2 s, and resumed by 11.5 s (10.0 s cap).
    usleep(1500000);
    CHECK(suspend_count_of(t) == 1, "still suspended at 1.5 s with 0 frames");
    CHECK(wait_until(10.5, ^BOOL{ return suspend_count_of(t) == 0; }), "resumed at 10 s cap with 0 frames");
    CHECK(wait_until(2.0, ^{ return [log_text() containsString:@"resumed after 10.0 s limit (0 frames)"]; }),
          "logged 10 s limit");
    stop_watcher(t, &w);
}

// ---- Case 12: real hang in front is still seen (outside a trip, watcher is never touched)

static void case_real_hang(void) {
    toy_watcher w;
    pthread_t t;
    start_watcher(&t, &w, 0.20, 0.05);

    // Stay in foreground: never enter background, just stop heartbeating for 0.45 s.
    CHECK(suspend_count_of(t) == 0, "unsuspended in foreground");
    usleep(450000);
    CHECK(atomic_load(&w.spins) >= 1, "real foreground hang detected (%d)", atomic_load(&w.spins));
    stop_watcher(t, &w);
}

// ---- Case 13: SP_HANG_PAUSE=log touches nothing and reports both trip and post-return CPU

static void case_log_mode(void) {
    toy_watcher w;
    pthread_t t;
    start_watcher(&t, &w, 60.0, 0.01);
    set_report_window(0.25);

    sp_hang_enter_background();
    CHECK(suspend_count_of(t) == 0, "log mode never suspends");
    uint64_t t0 = atomic_load(&w.ticks);
    toy_watcher *wp = &w;
    CHECK(wait_until(1.0, ^BOOL{ return atomic_load(&wp->ticks) > t0 + 3; }), "watcher keeps ticking in log mode");
    sp_hang_enter_foreground();
    CHECK(wait_until(2.0, ^{ return [log_text() containsString:@"SP_HANG_PAUSE=log"]; }), "logged log mode");
    CHECK(wait_until(2.0, ^{ return [log_text() containsString:@"after return, CPU time"]; }), "logged cpu time in log mode");
    stop_watcher(t, &w);
}

// ---- Case 14: no WatchdogThread exists — does nothing and says so once

static void case_missing(void) {
    sp_hang_enter_background();
    sp_hang_enter_foreground();
    sp_hang_enter_background();
    sp_hang_enter_foreground();
    NSString *log = log_text();
    NSUInteger count = 0;
    for (NSString *line in [log componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:@"[sp:AppKit] hang watcher: no WatchdogThread found"]) count++;
    }
    CHECK(count == 1, "logged missing thread exactly once (count %lu)", (unsigned long)count);
}

// ---- Case 15: SP_HANG_PAUSE=0 touches nothing and logs nothing

static void case_off(void) {
    toy_watcher w;
    pthread_t t;
    start_watcher(&t, &w, 60.0, 0.01);

    sp_hang_enter_background();
    CHECK(suspend_count_of(t) == 0, "off mode never suspends");
    uint64_t t0 = atomic_load(&w.ticks);
    toy_watcher *wp = &w;
    CHECK(wait_until(1.0, ^BOOL{ return atomic_load(&wp->ticks) > t0 + 3; }), "watcher keeps ticking in off mode");
    sp_hang_enter_foreground();
    usleep(100000);
    CHECK(![log_text() containsString:@"hang watcher:"], "off mode logs nothing");
    stop_watcher(t, &w);
}

// ---- Case 16: refused waits (contended pthread mutex, os_unfair_lock, blocking pipe read)

static pthread_mutex_t ref_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int ref_ready;
static void *ref_mutex_main(void *arg) {
    (void)arg;
    pthread_setname_np(SPHANG_THREAD_NAME);
    atomic_store(&ref_ready, 1);
    pthread_mutex_lock(&ref_mu);
    pthread_mutex_unlock(&ref_mu);
    return NULL;
}

static void case_refuse_mutex(void) {
    pthread_mutex_lock(&ref_mu);
    pthread_t t;
    pthread_create(&t, NULL, ref_mutex_main, NULL);
    wait_until(2.0, ^BOOL{ return atomic_load(&ref_ready) != 0; });
    usleep(30000);

    sp_hang_enter_background();
    CHECK(wait_until(3.0, ^{
        os_unfair_lock_lock(&sp_hang_lock);
        BOOL done = (sp_hang_state.phase == SPHANG_SKIPPED);
        os_unfair_lock_unlock(&sp_hang_lock);
        return done;
    }), "refused contended pthread mutex after 20 tries");
    CHECK(suspend_count_of(t) == 0, "mutex waiter never suspended");
    sp_hang_enter_foreground();
    CHECK(wait_until(2.0, ^{ return [log_text() containsString:@"last seen in __psynch_mutexwait after 20 tries"]; }),
          "logged __psynch_mutexwait refusal");

    pthread_mutex_unlock(&ref_mu);
    pthread_join(t, NULL);
}

static os_unfair_lock ref_ufl = OS_UNFAIR_LOCK_INIT;
static void *ref_unfair_main(void *arg) {
    (void)arg;
    pthread_setname_np(SPHANG_THREAD_NAME);
    atomic_store(&ref_ready, 1);
    os_unfair_lock_lock(&ref_ufl);
    os_unfair_lock_unlock(&ref_ufl);
    return NULL;
}

static void case_refuse_unfair(void) {
    atomic_store(&ref_ready, 0);
    os_unfair_lock_lock(&ref_ufl);
    pthread_t t;
    pthread_create(&t, NULL, ref_unfair_main, NULL);
    wait_until(2.0, ^BOOL{ return atomic_load(&ref_ready) != 0; });
    usleep(30000);

    sp_hang_enter_background();
    CHECK(wait_until(3.0, ^{
        os_unfair_lock_lock(&sp_hang_lock);
        BOOL done = (sp_hang_state.phase == SPHANG_SKIPPED);
        os_unfair_lock_unlock(&sp_hang_lock);
        return done;
    }), "refused contended os_unfair_lock after 20 tries");
    CHECK(suspend_count_of(t) == 0, "os_unfair_lock waiter never suspended");
    sp_hang_enter_foreground();
    CHECK(wait_until(2.0, ^{
        NSString *l = log_text();
        return (BOOL)([l containsString:@"last seen in __ulock_wait2 after 20 tries"] ||
                      [l containsString:@"last seen in __ulock_wait after 20 tries"]);
    }), "logged __ulock_wait* refusal for os_unfair_lock");

    os_unfair_lock_unlock(&ref_ufl);
    pthread_join(t, NULL);
}

static int ref_pipe[2];
static void *ref_pipe_main(void *arg) {
    (void)arg;
    pthread_setname_np(SPHANG_THREAD_NAME);
    atomic_store(&ref_ready, 1);
    char ch;
    (void)read(ref_pipe[0], &ch, 1);
    return NULL;
}

static void case_refuse_pipe(void) {
    atomic_store(&ref_ready, 0);
    CHECK(pipe(ref_pipe) == 0, "pipe created");
    pthread_t t;
    pthread_create(&t, NULL, ref_pipe_main, NULL);
    wait_until(2.0, ^BOOL{ return atomic_load(&ref_ready) != 0; });
    usleep(30000);

    sp_hang_enter_background();
    CHECK(wait_until(3.0, ^{
        os_unfair_lock_lock(&sp_hang_lock);
        BOOL done = (sp_hang_state.phase == SPHANG_SKIPPED);
        os_unfair_lock_unlock(&sp_hang_lock);
        return done;
    }), "refused blocking pipe read after 20 tries");
    CHECK(suspend_count_of(t) == 0, "pipe reader never suspended");
    sp_hang_enter_foreground();
    CHECK(wait_until(2.0, ^{ return [log_text() containsString:@"last seen in read after 20 tries"]; }),
          "logged read refusal");

    char byte = 'x';
    (void)write(ref_pipe[1], &byte, 1);
    pthread_join(t, NULL);
    close(ref_pipe[0]);
    close(ref_pipe[1]);
}

// ---- Case 17: all accepted sleep/wait calls are suspended and named in the log

typedef enum {
    ALLOW_NANOSLEEP,
    ALLOW_USLEEP,
    ALLOW_COND_TIMEDWAIT,
    ALLOW_DISPATCH_SEMA,
    ALLOW_SELECT,
    ALLOW_ULOCK_CMP,
} allow_kind;

static _Atomic int allow_ready;
static _Atomic int allow_stop;
static pthread_mutex_t allow_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t allow_cv = PTHREAD_COND_INITIALIZER;
static dispatch_semaphore_t allow_sema;
static _Atomic uint32_t allow_ulock_val;

static void *allow_worker(void *arg) {
    allow_kind k = (allow_kind)(intptr_t)arg;
    pthread_setname_np(SPHANG_THREAD_NAME);
    atomic_store(&allow_ready, 1);
    switch (k) {
    case ALLOW_NANOSLEEP: {
        struct timespec ts = { .tv_sec = 0, .tv_nsec = 400000000 };
        while (!atomic_load(&allow_stop)) nanosleep(&ts, NULL);
        break;
    }
    case ALLOW_USLEEP:
        while (!atomic_load(&allow_stop)) usleep(400000);
        break;
    case ALLOW_COND_TIMEDWAIT: {
        pthread_mutex_lock(&allow_mu);
        while (!atomic_load(&allow_stop)) {
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_sec += 2;
            pthread_cond_timedwait(&allow_cv, &allow_mu, &ts);
        }
        pthread_mutex_unlock(&allow_mu);
        break;
    }
    case ALLOW_DISPATCH_SEMA:
        while (!atomic_load(&allow_stop))
            dispatch_semaphore_wait(allow_sema, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
        break;
    case ALLOW_SELECT: {
        while (!atomic_load(&allow_stop)) {
            struct timeval tv = { .tv_sec = 0, .tv_usec = 400000 };
            select(0, NULL, NULL, NULL, &tv);
        }
        break;
    }
    case ALLOW_ULOCK_CMP:
        while (!atomic_load(&allow_stop)) {
            __ulock_wait(SPHANG_UL_COMPARE_AND_WAIT, (void *)&allow_ulock_val, 42, 0);
        }
        break;
    }
    return NULL;
}

static void check_allowed_call(allow_kind k, const char *label, const char *expect_prefix) {
    atomic_store(&allow_ready, 0);
    atomic_store(&allow_stop, 0);
    atomic_store(&allow_ulock_val, 42);
    if (k == ALLOW_DISPATCH_SEMA) allow_sema = dispatch_semaphore_create(0);

    pthread_t t;
    pthread_create(&t, NULL, allow_worker, (void *)(intptr_t)k);
    wait_until(2.0, ^BOOL{ return atomic_load(&allow_ready) != 0; });
    usleep(40000);

    sp_hang_ensure_init();
    const char *stub = NULL;
    uintptr_t pc = 0;
    thread_act_t port = pthread_mach_thread_np(t);
    sphang_try_result res = sp_hang_try_suspend_port(port, &stub, &pc);
    CHECK(res == SPHANG_TRY_PAUSED && stub != NULL && strncmp(stub, expect_prefix, strlen(expect_prefix)) == 0,
          "%s suspended (res=%d, stub=%s)", label, res, stub ?: "(null)");
    CHECK(suspend_count_of(t) == 1, "%s suspend_count == 1", label);
    thread_resume(port);
    CHECK(suspend_count_of(t) == 0, "%s resumed cleanly", label);

    atomic_store(&allow_stop, 1);
    if (k == ALLOW_COND_TIMEDWAIT) {
        pthread_mutex_lock(&allow_mu);
        pthread_cond_signal(&allow_cv);
        pthread_mutex_unlock(&allow_mu);
    } else if (k == ALLOW_DISPATCH_SEMA) {
        dispatch_semaphore_signal(allow_sema);
    } else if (k == ALLOW_ULOCK_CMP) {
        atomic_store(&allow_ulock_val, 43);
        __ulock_wake(SPHANG_UL_COMPARE_AND_WAIT | 0x100, (void *)&allow_ulock_val, 0);
    }
    pthread_join(t, NULL);
}

static void case_allow_calls(void) {
    check_allowed_call(ALLOW_NANOSLEEP, "nanosleep", "__semwait_signal");
    check_allowed_call(ALLOW_USLEEP, "usleep", "__semwait_signal");
    check_allowed_call(ALLOW_COND_TIMEDWAIT, "pthread_cond_timedwait", "__psynch_cvwait");
    check_allowed_call(ALLOW_DISPATCH_SEMA, "dispatch_semaphore_wait(timeout)", "semaphore_timedwait_trap");
    check_allowed_call(ALLOW_SELECT, "select", "__select");
    check_allowed_call(ALLOW_ULOCK_CMP, "__ulock_wait(UL_COMPARE_AND_WAIT)", "__ulock_wait");
}

// ---- Case 18: custom malloc zone lock held while waiting on a contended lock (200 trips, no freeze)

static pthread_mutex_t cz_zone_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t cz_inner_lock = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int cz_watcher_blocked;
static _Atomic int cz_stop;
static malloc_zone_t *cz_backing;
static malloc_zone_t cz_zone;

static size_t cz_size(malloc_zone_t *z, const void *ptr) {
    (void)z;
    return cz_backing->size(cz_backing, ptr);
}
static void *cz_malloc(malloc_zone_t *z, size_t sz) {
    (void)z;
    pthread_mutex_lock(&cz_zone_lock);
    if (atomic_load(&cz_watcher_blocked) == 1) {
        // Watcher path: holding malloc's zone lock, now block on a contended mutex!
        atomic_store(&cz_watcher_blocked, 2);
        pthread_mutex_lock(&cz_inner_lock);
        pthread_mutex_unlock(&cz_inner_lock);
    }
    void *p = cz_backing->malloc(cz_backing, sz);
    pthread_mutex_unlock(&cz_zone_lock);
    return p;
}
static void cz_free(malloc_zone_t *z, void *ptr) {
    (void)z;
    pthread_mutex_lock(&cz_zone_lock);
    cz_backing->free(cz_backing, ptr);
    pthread_mutex_unlock(&cz_zone_lock);
}

static void *cz_watcher_main(void *arg) {
    (void)arg;
    pthread_setname_np(SPHANG_THREAD_NAME);
    while (!atomic_load(&cz_stop)) {
        if (atomic_load(&cz_watcher_blocked) == 1) {
            void *p = malloc_zone_malloc(&cz_zone, 64);
            if (p) malloc_zone_free(&cz_zone, p);
        } else {
            usleep(500);
        }
    }
    return NULL;
}

static void case_malloc_zone(void) {
    cz_backing = malloc_create_zone(0, 0);
    memset(&cz_zone, 0, sizeof cz_zone);
    cz_zone.version = 10;
    cz_zone.zone_name = "sp_hang_test_zone";
    cz_zone.size = cz_size;
    cz_zone.malloc = cz_malloc;
    cz_zone.free = cz_free;
    malloc_zone_register(&cz_zone);

    sp_hang_ensure_init();
    pthread_t t;
    pthread_create(&t, NULL, cz_watcher_main, NULL);
    thread_act_t port = pthread_mach_thread_np(t);

    for (int i = 0; i < 200; i++) {
        pthread_mutex_lock(&cz_inner_lock);
        atomic_store(&cz_watcher_blocked, 1);
        // Wait until watcher holds cz_zone_lock and is blocked inside cz_inner_lock (__psynch_mutexwait).
        wait_until(2.0, ^BOOL{ return atomic_load(&cz_watcher_blocked) == 2; });
        usleep(500);

        // Attempt to suspend the watcher while it holds malloc's zone lock and waits on a mutex.
        sphang_try_result res = sp_hang_try_suspend_port(port, NULL, NULL);
        CHECK(res == SPHANG_TRY_BUSY, "trip %d: refused watcher holding zone lock (res=%d)", i + 1, res);

        // Release inner lock so watcher can finish and release cz_zone_lock, then main allocates
        // through the same custom zone. If watcher had been suspended, main would deadlock here!
        atomic_store(&cz_watcher_blocked, 0);
        pthread_mutex_unlock(&cz_inner_lock);

        void *p = malloc_zone_malloc(&cz_zone, 64);
        CHECK(p != NULL, "trip %d: main allocated through custom zone without freeze", i + 1);
        malloc_zone_free(&cz_zone, p);
    }

    atomic_store(&cz_stop, 1);
    pthread_join(t, NULL);
    malloc_zone_unregister(&cz_zone);
    malloc_destroy_zone(cz_backing);
}

// ---- Case 19: single bench trial (prints watcher CPU ms to stdout for A/B harness)

static void case_bench_one(void) {
    toy_watcher w;
    pthread_t t;
    start_watcher(&t, &w, 0.25, 0.35);

    uint64_t cpu0 = thread_cpu_ns(t);
    sp_hang_enter_background();
    usleep(450000);
    sp_hang_enter_foreground();
    double t0 = sp_hang_now();
    for (int i = 0; i < 35 || (sp_hang_now() - t0) < 1.15; i++) {
        atomic_store(&w.heartbeat_ns, clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW));
        sp_stats_frame(nil);
        usleep(33000);
    }
    for (int i = 0; i < 6; i++) {
        atomic_store(&w.heartbeat_ns, clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW));
        usleep(30000);
    }
    uint64_t cpu_delta = thread_cpu_ns(t) - cpu0;
    int spins = atomic_load(&w.spins);
    stop_watcher(t, &w);
    fprintf(out, "BENCH cpu_ms=%.3f spins=%d\n", (double)cpu_delta / 1e6, spins);
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    out = fdopen(dup(STDOUT_FILENO), "w");
    snprintf(log_path, sizeof log_path, "%s/sp-hang-%d.log", getenv("TMPDIR") ?: "/tmp", getpid());
    if (!freopen(log_path, "w", stderr)) return 2;
    const char *mode = argv[1];
    if (!strcmp(mode, "rules")) case_rules();
    else if (!strcmp(mode, "spin")) case_spin();
    else if (!strcmp(mode, "ticks")) case_ticks();
    else if (!strcmp(mode, "busy")) case_busy();
    else if (!strcmp(mode, "malloc")) case_malloc();
    else if (!strcmp(mode, "quit_during")) case_quit_during();
    else if (!strcmp(mode, "quit_after")) case_quit_after();
    else if (!strcmp(mode, "two_trips")) case_two_trips();
    else if (!strcmp(mode, "dead")) case_dead();
    else if (!strcmp(mode, "sigstop")) case_sigstop();
    else if (!strcmp(mode, "timeout")) case_timeout();
    else if (!strcmp(mode, "real_hang")) case_real_hang();
    else if (!strcmp(mode, "log_mode")) case_log_mode();
    else if (!strcmp(mode, "missing")) case_missing();
    else if (!strcmp(mode, "off")) case_off();
    else if (!strcmp(mode, "refuse_mutex")) case_refuse_mutex();
    else if (!strcmp(mode, "refuse_unfair")) case_refuse_unfair();
    else if (!strcmp(mode, "refuse_pipe")) case_refuse_pipe();
    else if (!strcmp(mode, "allow_calls")) case_allow_calls();
    else if (!strcmp(mode, "malloc_zone")) case_malloc_zone();
    else if (!strcmp(mode, "bench_one")) case_bench_one();
    else { fprintf(out, "unknown mode: %s\n", mode); return 2; }
    unlink(log_path);
    fflush(out);
    return 0;
}

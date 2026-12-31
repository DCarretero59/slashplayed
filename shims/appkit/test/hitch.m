// The hitch watcher (sphitch.m) on the Mac, with the real present path (spstats.m, spframe.m), the real start
// (spuikit.m), and a toy client: its frames, and what it does in the long ones, are all made here. Built as
// wait.m is, for Mac Catalyst with a UIApplicationMain of our own; one case per process:
//   clang -target arm64-apple-ios26.0-macabi -isysroot "$SDK" -iframework "$SDK/System/iOSSupport/System/Library/Frameworks"
//     -fobjc-arc -O1 -framework UIKit -framework Foundation -framework Metal shims/appkit/test/hitch.m -o hitch
//   ./hitch <burn|wait|malloc|normal|away|caps|samples|stall|off|parse|memory>    # exits 1 with a line on stdout on a failure
//   SP_HITCH_STACKS=1 ./hitch cost                    # and without it: prints a frame's and the watcher's cost
// The toy times its own gaps, so a Mac that's late with a frame can't fail a case by itself.
#import <UIKit/UIKit.h>
#include <malloc/malloc.h>
#include <spawn.h>
#include <stdatomic.h>

#define NSApplication SPHitchTestApplication
#define NSAlert SPHitchTestAlert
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
static void sp_stay_scene(spstay_event event) {}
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
#define os_proc_available_memory test_available
size_t test_available(void) { return 0; }
#include "sleep.h"
#include "../spstats.m"
#undef sleep

// As libspMetal's: found with dlsym.
static unsigned libraries;
__attribute__((visibility("default"))) unsigned sp_metal_libraries_since(uint64_t since, uint64_t *took) {
    *took = 12500000;
    return libraries;
}

static FILE *out;
#define CHECK(ok, ...) do { fprintf(out, __VA_ARGS__); fprintf(out, "%s\n", (ok) ? "" : ": FAIL"); if (!(ok)) { fputs(log_text().UTF8String, out); exit(1); } } while (0)

static char log_path[PATH_MAX];
static NSString *log_text(void) { return [NSString stringWithContentsOfFile:@(log_path) encoding:NSUTF8StringEncoding error:nil] ?: @""; }
// The records: from each "hitch: <figure>" to the next line that isn't indented.
static NSArray<NSString *> *records(void) {
    NSMutableArray *all = [NSMutableArray array];
    NSMutableString *r = nil;
    for (NSString *line in [log_text() componentsSeparatedByString:@"\n"]) {
        if ([line containsString:@"] hitch: "] && [line containsString:@" samples from "]) [all addObject:r = [line mutableCopy]];
        else if ([line containsString:@"] hitch: "] && [line containsString:@" sample from "]) [all addObject:r = [line mutableCopy]];
        else if ([line containsString:@" (the most) from "]) [all addObject:r = [line mutableCopy]];
        else if (r && [line hasPrefix:@"  "]) [r appendFormat:@"\n%@", line];
        else r = nil;
    }
    return all;
}
static int number(NSString *s, NSString *before) {
    NSRange r = [s rangeOfString:before];
    return r.length ? [s substringFromIndex:NSMaxRange(r)].intValue : -1;
}
static int samples(NSString *r) {
    NSRange e = [r rangeOfString:@" sample"], b = [r rangeOfString:@"| " options:NSBackwardsSearch range:NSMakeRange(0, e.location)];
    return [r substringFromIndex:NSMaxRange(b)].intValue;
}

// ---- the toy client

static double longest;     // the toy's own gaps, ms
static int over;           // and how many passed the threshold
static uint64_t presented;
static void present(void) {
    sp_stats_frame(nil);
    uint64_t now = sp_stats_last_ns;
    if (presented) {
        double ms = (now - presented) / 1e6;
        longest = MAX(longest, ms);
        if (ms > 80) over++;
    }
    presented = now;
}
static void frames(int n) {
    for (int i = 0; i < n; i++) {
        sp_uikit_pump(NO);
        usleep(15000);
        present();
    }
}
// Long enough for a record to be written: the figures' wait, and symbols looked up.
static void settle(void) { frames(20); }
static void wait_record(NSUInteger before) {
    uint64_t end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 3000000000ull;
    while (records().count <= before && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < end) frames(1);
    frames(5);
}

// Measure this machine's actual wakeup period for SPHI_EVERY_NS (10 ms), so hitch durations give the
// watcher enough ticks to collect samples on slow or virtualized Macs without weakening assertions.
static double tick_ms = 10;
static void measure_tick(void) {
    double v[9];
    for (int i = 0; i < 9; i++) {
        uint64_t t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        usleep((useconds_t)(SPHI_EVERY_NS / 1000));
        v[i] = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t) / 1e6;
    }
    for (int i = 1; i < 9; i++)
        for (int j = i; j > 0 && v[j] < v[j - 1]; j--) { double tmp = v[j]; v[j] = v[j - 1]; v[j - 1] = tmp; }
    tick_ms = MAX(10.0, v[4]);
}
static int enough_ms(int base_ms, int want_samples) {
    int need = (int)(80 + (want_samples + 3) * tick_ms);
    return MAX(base_ms, MIN(need, 2500));
}

static volatile uint64_t sink;
__attribute__((noinline)) void toy_burn_leaf(uint64_t until, uint64_t cpu_until, uint64_t cap) {
    while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < until ||
           (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) < cpu_until && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < cap))
        for (int i = 0; i < 2000; i++) sink += i * sink + 1;
}
__attribute__((noinline)) void toy_burn(int ms) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    toy_burn_leaf(now + (uint64_t)ms * 1000000ull, cpu + (uint64_t)(ms * 850000ull), now + (uint64_t)ms * 3000000ull);
    sink++;  // no tail call
}
__attribute__((noinline)) void toy_blocked(int ms) {
    dispatch_semaphore_wait(dispatch_semaphore_create(0), dispatch_time(DISPATCH_TIME_NOW, ms * NSEC_PER_MSEC));
    sink++;
}
// As deep as a real client's stack, which is what a stop's length depends on.
__attribute__((noinline)) void toy_deep(int frames, int ms) {
    volatile char room[200];
    room[frames] = 0;
    if (frames) toy_deep(frames - 1, ms); else toy_burn(ms);
    sink += room[frames];
}
// Every malloc lock held while computing, as a thread stopped inside malloc has them: anything the watcher
// allocates now waits for this thread, and with it stopped, for good.
__attribute__((noinline)) void toy_in_malloc(int ms) {
    malloc_zone_t *zone = malloc_default_zone();
    zone->introspect->force_lock(zone);
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    toy_burn_leaf(now + (uint64_t)ms * 1000000ull, cpu + (uint64_t)(ms * 850000ull), now + (uint64_t)ms * 3000000ull);
    zone->introspect->force_unlock(zone);
}

static NSString *one(int gap, NSUInteger before) {
    wait_record(before);
    NSArray *all = records();
    CHECK(all.count >= 1 && (int)all.count <= over, "%lu records of %d long gaps", (unsigned long)all.count, over);
    // The one made: on a busy Mac there may be others.
    NSString *best = nil;
    for (NSString *r in all) if (abs(number(r, @"hitch: ") - gap) <= abs(number(best ?: @"hitch: 0", @"hitch: ") - gap)) best = r;
    CHECK(number(best, @"hitch: ") >= gap - 1, "the gap, %d ms", number(best, @"hitch: "));
    return best;
}

static void burn(void) {
    int base = enough_ms(150, 3);
    for (int step = 0; step < 3; step++) {
        int ms = base + step * 55;
        libraries = step == 2 ? 2 : 0;
        NSUInteger before = records().count;
        uint64_t cpu0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
        toy_burn(ms);
        double burned_cpu_ms = (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu0) / 1e6;
        present();
        NSString *r = one(ms, before);
        fprintf(out, "%s\n", r.UTF8String);
        CHECK([r containsString:@"main busy"], "busy");
        CHECK(number(r, @"main cpu ") > burned_cpu_ms * 0.6, "main cpu %d of %.0f ms", number(r, @"main cpu "), burned_cpu_ms);
        CHECK(samples(r) >= 3 && samples(r) <= SPHI_SAMPLES, "%d samples", samples(r));
        NSString *stack = [r substringFromIndex:[r rangeOfString:@"running in"].location];
        CHECK([stack containsString:@"(toy_burn_leaf)"] && [stack containsString:@"(toy_burn)"] && [stack containsString:@"(burn)"],
              "the function and its callers are named");
        CHECK(number(r, @"\n  ") >= samples(r) - number(r, @"ms on, ") - 2, "equal stacks are counted together");
        CHECK([r containsString:@"2 Metal libraries made, 12.5 ms"] == (step == 2), "libraries");
    }
}

static void wait_case(void) {
    int ms = enough_ms(200, 4);
    NSUInteger before = records().count;
    toy_blocked(ms);
    present();
    NSString *r = one(ms, before);
    fprintf(out, "%s\n", r.UTF8String);
    CHECK([r containsString:@"main waiting"] && number(r, @"main cpu ") < 40, "waiting, main cpu %d ms", number(r, @"main cpu "));
    CHECK(number(r, @"ms on, ") >= samples(r) - 1, "%d of %d samples waiting", number(r, @"ms on, "), samples(r));
    CHECK([r containsString:@"x waiting in"] && [r containsString:@"(toy_blocked)"], "where");
}

static void in_malloc(void) {
    int ms = enough_ms(200, 3);
    for (int i = 0; i < 5; i++) {
        NSUInteger before = records().count;
        toy_in_malloc(ms);
        present();
        wait_record(before);
    }
    int named = 0;
    for (NSString *r in records()) named += [r containsString:@"(toy_in_malloc)"] && samples(r) >= 3;
    CHECK(named == 5, "%d of 5 hitches with malloc locked, each sampled in it", named);
}

static void even(void) {
    frames(240);
    int n = (int)records().count;
    CHECK(n <= over, "%d records in 240 frames, of which %d were late by the toy's own clock (longest %.0f ms)", n, over, longest);
    CHECK(atomic_load(&sp_hitch_facts.from) == 0 || over, "no figures handed over");
}

static void note(NSNotificationName name) { [NSNotificationCenter.defaultCenter postNotificationName:name object:nil]; }

static void away(void) {
    // The gate closed while the scene is away, and a slow first frame after it opens.
    gate_closed = YES;
    note(UISceneDidEnterBackgroundNotification);
    usleep(300000);
    note(UISceneWillEnterForegroundNotification);
    gate_closed = NO;
    usleep(200000);
    present();
    settle();
    CHECK((int)records().count <= over - 1, "background and back: %lu records", (unsigned long)records().count);
    // The gate alone, with no event yet (the drain, before the notification).
    int was = over, had = (int)records().count;
    gate_closed = YES;
    usleep(300000);
    gate_closed = NO;
    present();
    settle();
    CHECK((int)records().count - had <= over - was - 1, "a closed gate: %lu records", (unsigned long)records().count - had);
    // Suspended so soon that the watcher never saw the gate closed.
    was = over, had = (int)records().count;
    char cmd[64];
    snprintf(cmd, sizeof cmd, "sleep 0.7; kill -CONT %d", getpid());
    char *argv[] = {"sh", "-c", cmd, NULL};
    pid_t child;
    CHECK(posix_spawn(&child, "/bin/sh", NULL, NULL, argv, (char *[]){NULL}) == 0, "the one that wakes it");
    present();
    note(UISceneDidEnterBackgroundNotification);
    kill(getpid(), SIGSTOP);
    usleep(150000);
    present();
    waitpid(child, NULL, 0);
    settle();
    CHECK(longest > 600, "suspended, a gap of %.0f ms", longest);
    int new = 0;
    for (NSString *r in records()) new += number(r, @"hitch: ") > 600;
    CHECK(new == 0, "suspended: %d records", new);
    // And it still sees a real one.
    int ms = enough_ms(200, 3);
    NSUInteger before = records().count;
    toy_burn(ms);
    present();
    CHECK([one(ms, before) containsString:@"(toy_burn)"], "a hitch after coming back");
}

static void caps(void) {
    for (int i = 0; i < 6; i++) { toy_burn(100); present(); frames(8); }
    CHECK(records().count == 3, "%lu records with 3 a minute", (unsigned long)records().count);
    CHECK([log_text() containsString:@"hitch: 3 in a minute, the most"], "it says so");
    for (uint64_t end = sp_frame_now() + sphi_minute_ns; sp_frame_now() < end;) frames(5);
    CHECK([log_text() containsString:@"more in that minute, not sampled"], "and how many it left out");
    for (int i = 0; i < 4; i++) { toy_burn(100); present(); frames(8); }
    CHECK(records().count == 5, "%lu records with 5 a session", (unsigned long)records().count);
    CHECK([log_text() containsString:@"hitch: 5 this session, the most"], "it says so");
    CHECK(sp_hitch_want == 0, "and nothing is asked of the present hook any more");
}

typedef struct {
    uint64_t after;
    _Atomic int ticks;
    _Atomic BOOL stop;
} peer_timer;

// Runs the same SPHI_EVERY_NS sleep at the watcher's QoS alongside a burn, so `most` knows how many sample
// intervals this machine actually delivered under load (a held or virtual Mac coalesces usleep much further).
static void *peer_timer_main(void *arg) {
    peer_timer *pt = arg;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    while (!atomic_load_explicit(&pt->stop, memory_order_relaxed)) {
        sphi_sleep_until(sp_frame_now() + SPHI_EVERY_NS);
        if (sp_frame_now() >= pt->after) atomic_fetch_add_explicit(&pt->ticks, 1, memory_order_relaxed);
    }
    return NULL;
}

static void most(void) {
    int base_ms = enough_ms(600, SPHI_SAMPLES + 4);
    NSUInteger recs_before = records().count;
    uint64_t start = sp_frame_now();
    peer_timer pt = {.after = start + sphi_threshold_ns};
    pthread_t peer;
    CHECK(pthread_create(&peer, NULL, peer_timer_main, &pt) == 0, "peer timer");
    // Burn at least base_ms and until the machine has had enough SPHI_EVERY_NS ticks past the threshold to reach
    // SPHI_SAMPLES (capped under the 3 s stall watchdog).
    for (;;) {
        toy_burn(50);
        uint64_t elapsed_ms = (sp_frame_now() - start) / 1000000ull;
        if (elapsed_ms >= (uint64_t)base_ms &&
            (atomic_load_explicit(&pt.ticks, memory_order_relaxed) >= SPHI_SAMPLES + 6 || elapsed_ms >= 2400)) break;
    }
    int ticks = atomic_load_explicit(&pt.ticks, memory_order_relaxed);
    int ms = (int)((sp_frame_now() - start) / 1000000ull);
    atomic_store_explicit(&pt.stop, YES, memory_order_relaxed);
    present();
    pthread_join(peer, NULL);
    NSString *r = one(ms, recs_before);
    int got = samples(r);
    CHECK(got <= SPHI_SAMPLES, "%d samples, never over %d", got, SPHI_SAMPLES);
    if (ticks >= SPHI_SAMPLES + 4) {
        CHECK(got == SPHI_SAMPLES && [r containsString:@"16 samples (the most)"], "%d samples of %d ms (%d timer ticks)", got, ms, ticks);
    } else {
        int want = MAX(1, ticks / 2);
        CHECK(got >= want, "%d samples of %d ms (%d timer ticks, expected at least %d)", got, ms, ticks, want);
    }
    CHECK([log_text() lengthOfBytesUsingEncoding:NSUTF8StringEncoding] < 2 * SPHI_TEXT, "bounded");
    // The worst a record can hold: every stack another, at full depth. Cut, and still whole lines to the end.
    static sphi_sample v[SPHI_SAMPLES];
    for (int i = 0; i < SPHI_SAMPLES; i++) {
        v[i].n = SP_STACK_FRAMES;
        for (int f = 0; f < SP_STACK_FRAMES; f++) v[i].pcs[f] = (uintptr_t)toy_burn + 4 * (i * 64 + f);
    }
    size_t before = log_text().length;
    sphi_report(NULL, presented, presented + 1, v, SPHI_SAMPLES, (sphi_cpu){0}, (sphi_cpu){0});
    size_t wrote = log_text().length - before;
    CHECK(wrote <= SPHI_TEXT && [log_text() hasSuffix:@"\n"], "the longest record is %zu bytes", wrote);
}

// The stall report beside it, which stops the same thread with the same walk.
static void stall(void) {
    NSUInteger before = records().count;
    toy_burn(7000);
    present();
    CHECK([one(7000, before) containsString:@"(toy_burn)"], "the hitch");
    NSString *text = log_text();
    NSRange r = [text rangeOfString:@"main thread hasn't pumped events for 3 s:"];
    CHECK(r.length && [[text substringFromIndex:r.location] containsString:@"(toy_burn)\n"], "the stall report names it too");
}

static BOOL watching(void) {
    thread_act_array_t t;
    mach_msg_type_number_t n;
    BOOL found = NO;
    if (task_threads(mach_task_self(), &t, &n)) return NO;
    for (unsigned i = 0; i < n; i++) {
        char name[64] = "";
        pthread_t p = pthread_from_mach_thread_np(t[i]);
        if (p) pthread_getname_np(p, name, sizeof name);
        found |= !strcmp(name, "sp hitch");
    }
    return found;
}

static void off(void) {
    toy_burn(200);
    present();
    settle();
    CHECK(!watching() && !sphi_threshold_ns && !sp_hitch_want && !sp_hitch_facts.from, "no watcher, and nothing asked of the hook");
    CHECK(![log_text() containsString:@"hitch:"], "nothing written");
}

static void parse(void) {
    CHECK(sphi_parse(NULL) == 0 && sphi_parse("") == 0 && sphi_parse("0") == 0 && sphi_parse("-5") == 0 && sphi_parse("nan") == 0 &&
          sphi_parse("yes") == 0, "off");
    CHECK(sphi_parse("1") == 80 && sphi_parse("120") == 120, "the default and a value");
    CHECK(sphi_parse("5") == 50 && sphi_parse("1e9") == 2000, "the floor and the ceiling");
}

// spstats.m's "memory parts:" line, one with each "stats:" line: from the stats' own thread, so it comes with the main
// thread stuck, in front and in the background alike.
static void memory(void) {
    for (int k = 0; k < 3; k++) {
        if (k == 1) gate_closed = YES, note(UISceneDidEnterBackgroundNotification);
        if (k == 2) note(UISceneWillEnterForegroundNotification), gate_closed = NO;
        NSUInteger from = log_text().length;
        // Not a pump, so the main thread logs nothing itself. Longer than two windows on a busy Mac: the stats' thread comes last.
        usleep(3500000);
        for (int i = 0; i < 100 && ![[log_text() substringFromIndex:from] containsString:@"] memory parts: "]; i++) usleep(100000);
        NSArray<NSString *> *lines = [[log_text() substringFromIndex:from] componentsSeparatedByString:@"\n"];
        int parts = 0, stats = 0;
        for (NSString *l in lines) {
            if ([l hasPrefix:@"[sp:AppKit] stats: "]) stats++;
            if (![l hasPrefix:@"[sp:AppKit] memory parts: "]) continue;
            parts++;
            CHECK(number(l, @"footprint ") > 0 && number(l, @"internal ") > 0, "%s", l.UTF8String);
            CHECK(![l containsString:@"stats: "] && ![l containsString:@"peak"], "nothing the summaries look for");
        }
        CHECK(parts >= 1 && abs(parts - stats) <= 1, "%s: %d lines with %d of the stats'", k == 1 ? "background" : "in front", parts, stats);
    }
    enum { N = 20000 };
    task_vm_info_data_t vm;
    char line[320];
    uint64_t t = sp_frame_now();
    for (int i = 0; i < N; i++) spm_read(&vm), spm_text(&vm, "", line, sizeof line);
    fprintf(out, "one look: %.1f us\n", (sp_frame_now() - t) / 1e3 / N);
}

// The stats' lines (both kinds) from there on.
static NSArray<NSString *> *window_lines(NSUInteger from) {
    NSMutableArray *found = [NSMutableArray array];
    for (NSString *l in [[log_text() substringFromIndex:from] componentsSeparatedByString:@"\n"])
        if ([l hasPrefix:@"[sp:AppKit] stats: "] || [l hasPrefix:@"[sp:AppKit] short window: "]) [found addObject:l];
    return found;
}

// Up to 10 s for that many: the stats' thread has the lowest priority, so it may take a while to run.
static NSArray<NSString *> *wait_lines(NSUInteger from, NSUInteger n) {
    for (int i = 0; i < 1000 && window_lines(from).count < n; i++) usleep(10000);
    return window_lines(from);
}

// SP_MEMORY_TAGS' look: due while the app is inactive, it waits for a window that was active all through, and comes once.
static void tags(void) {
    note(UIApplicationWillResignActiveNotification);
    usleep(2500000);  // due by now
    NSUInteger from = log_text().length;
    CHECK([wait_lines(from, 2).lastObject containsString:@" s inactive"], "inactive windows");
    CHECK(![log_text() containsString:@"memory tags: "], "none while inactive");
    from = log_text().length;
    note(UIApplicationDidBecomeActiveNotification);
    NSString *(^since)(void) = ^{ return [log_text() substringFromIndex:from]; };
    for (int i = 0; i < 1500 && ![since() containsString:@"memory tags: "]; i++) usleep(10000);
    NSRange look = [since() rangeOfString:@"memory tags: "], active = [since() rangeOfString:@" s active"];
    CHECK(look.length && active.length && active.location < look.location, "after an active window");
    NSUInteger after = log_text().length;
    wait_lines(after, 2);
    int looks = 0;  // by the line's start: under Xcode os_log's copy is in there too
    for (NSString *l in [log_text() componentsSeparatedByString:@"\n"])
        looks += [l hasPrefix:@"[sp:AppKit] memory tags: "] && [l containsString:@"after the first frame, all: "];
    CHECK(looks == 1, "%d look", looks);
    for (NSString *l in window_lines(after)) CHECK([l containsString:@" s active"] && ![l containsString:@" late)"], "%s", l.UTF8String);
}

// A stats window ends when the app goes inactive and when it's back, and says which it was.
static void windows(void) {
    frames(80);
    NSUInteger from = log_text().length;
    note(UIApplicationWillResignActiveNotification);
    NSString *l = wait_lines(from, 1).firstObject;
    CHECK([l containsString:@" s active"] && [l containsString:@"stats: "], "%s", l.UTF8String);
    frames(80);  // it still draws under Control Center
    from = log_text().length;
    note(UIApplicationDidBecomeActiveNotification);
    l = wait_lines(from, 1).firstObject;
    CHECK([l containsString:@" s inactive"] && ![l containsString:@"stats: 0.0 fps"], "%s", l.UTF8String);

    // The background, with nothing drawn: a rate of 0, and no "frames:" line to divide by it.
    frames(80);
    from = log_text().length;
    note(UIApplicationDidEnterBackgroundNotification);
    wait_lines(from, 1);
    usleep(1300000);
    from = log_text().length;
    note(UIApplicationDidBecomeActiveNotification);
    l = wait_lines(from, 1).firstObject;
    CHECK([l containsString:@"stats: 0.0 fps"] && [l containsString:@" s background"], "%s", l.UTF8String);
    CHECK(![[log_text() substringFromIndex:from] containsString:@"] frames: "], "no frames line");

    // Kept running in the background (spstay.m): whole windows of it, one after the other, that claim no play.
    frames(80);
    from = log_text().length;
    sp_stats_second = 0.05e9;  // the 30 s pass in 1.5
    note(UIApplicationDidEnterBackgroundNotification);
    NSArray<NSString *> *kept = wait_lines(from, 3);
    CHECK(kept.count >= 3, "%lu windows", (unsigned long)kept.count);
    for (NSUInteger k = 1; k < kept.count; k++)
        CHECK([kept[k] containsString:@"stats: 0.0 fps, worst 0 ms, 0 over 50 ms | gpu busy ?% (? ms/frame, 0 buffers) | "] &&
                  [kept[k] containsString:@" s background, "], "%s", kept[k].UTF8String);
    NSString *since = [log_text() substringFromIndex:from];
    NSRange first = [since rangeOfString:kept.count > 1 ? kept[1] : @"?"];
    CHECK(first.length && ![[since substringFromIndex:first.location] containsString:@"] frames: "], "no frames line");
    sp_stats_second = 1e9;
    note(UIApplicationDidBecomeActiveNotification);

    // In and out quickly: no rate from a sliver of time, every frame in one window, and no mode claimed for a mix.
    uint64_t before = sp_stats_read_total_frames();
    from = log_text().length;
    for (int k = 0; k < 40; k++) {
        note(k & 1 ? UIApplicationDidBecomeActiveNotification : UIApplicationWillResignActiveNotification);
        if (k % 4 == 0) present();
        if (k % 8 == 0) usleep(20000);
    }
    usleep(500000);
    from = log_text().length;
    note(UIApplicationDidBecomeActiveNotification);  // already: not a change
    usleep(500000);
    CHECK(window_lines(from).count == 0, "the same mode again ends nothing");
    frames(80);
    note(UIApplicationWillResignActiveNotification);
    wait_lines(from, 1);
    CHECK(sp_stats_read_total_frames() == before + 90, "the toy's frames");
    int shorts = 0;
    for (NSString *s in window_lines(0)) {
        CHECK(![s containsString:@"inf"] && ![s containsString:@"nan"], "%s", s.UTF8String);
        if ([s containsString:@"short window: "]) shorts++;
        else {
            NSRange r = [s rangeOfString:@"stats: "];
            CHECK([s substringFromIndex:NSMaxRange(r)].doubleValue < 120, "%s", s.UTF8String);
        }
    }
    CHECK(shorts >= 1, "short windows are said without a rate");

    // The display's side: said when it changes, not when it's first known or the same.
    from = log_text().length;
    sp_shown_set(0, sp_shown_size(CGSizeMake(951, 669)), sp_shown_size(CGSizeMake(1902, 1338)));
    sp_shown_set(0, sp_shown_size(CGSizeMake(951, 669)), sp_shown_size(CGSizeMake(1902, 1338)));
    CHECK(![[log_text() substringFromIndex:from] containsString:@"display changed"], "nothing changed");
    sp_shown_set(1, sp_shown_size(CGSizeMake(951, 669)), sp_shown_size(CGSizeMake(1902, 1338)));
    CHECK([[log_text() substringFromIndex:from] containsString:@"lifecycle: display changed, was capture off, window 951x669, drawable 1902x1338 | "],
          "%s", [log_text() substringFromIndex:from].UTF8String);
    CHECK([sp_shown() isEqual:@"capture on, window 951x669, drawable 1902x1338"] && !sp_shown_size(CGSizeMake(NAN, 5)), "%s", sp_shown().UTF8String);

    // The battery: a line for each step, none for the first reading or for brightness, and nothing said of what isn't given.
    sp_power_set(-1, 0, -1);
    CHECK(sp_power().length == 0, "nothing given");
    from = log_text().length;
    sp_power_set(810, 1, 59);
    sp_power_set(810, 1, 40);
    CHECK([sp_power() isEqual:@", battery 81% unplugged, brightness 40%"], "%s", sp_power().UTF8String);
    CHECK(![[log_text() substringFromIndex:from] containsString:@"battery: "], "no step yet");
    sp_power_set(800, 1, 40);
    CHECK([[log_text() substringFromIndex:from] containsString:@"battery: was battery 81% unplugged, now battery 80% unplugged, brightness 40%\n"],
          "%s", [log_text() substringFromIndex:from].UTF8String);
    sp_power_set(-1, 0, 40);
    CHECK([sp_power() isEqual:@", brightness 40%"], "%s", sp_power().UTF8String);
}

static uint64_t instructions(void) {
    struct rusage_info_v6 r;
    proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&r);
    return r.ri_instructions;
}
static uint64_t watcher_cpu(void) {
    thread_act_array_t t;
    mach_msg_type_number_t n;
    uint64_t ns = 0;
    task_threads(mach_task_self(), &t, &n);
    for (unsigned i = 0; i < n; i++) {
        thread_extended_info_data_t x;
        mach_msg_type_number_t c = THREAD_EXTENDED_INFO_COUNT;
        if (!thread_info(t[i], THREAD_EXTENDED_INFO, (thread_info_t)&x, &c) && !strcmp(x.pth_name, "sp hitch"))
            ns = x.pth_user_time + x.pth_system_time;
    }
    return ns;
}
static void cost(void) {
    enum { N = 200000 };
    for (int round = 0; round < 3; round++) {
        uint64_t i = instructions(), t = sp_frame_now();
        for (int k = 0; k < N; k++) sp_stats_frame(nil);
        t = sp_frame_now() - t, i = instructions() - i;
        fprintf(out, "present hook: %.0f ns, %.0f instructions a frame\n", (double)t / N, (double)i / N);
    }
    frames(5);
    uint64_t c = watcher_cpu(), n = sp_stats_frames, t = sp_frame_now();
    frames(600);
    t = sp_frame_now() - t, n = sp_stats_frames - n;
    fprintf(out, "watcher: %.2f us a frame over %llu frames, %.4f%% of a core (%d late)\n", (watcher_cpu() - c) / 1e3 / n, n,
            100.0 * (watcher_cpu() - c) / t, over);
    for (int k = 0; k < 15; k++) { toy_deep(45, 200); present(); frames(10); }
    fprintf(out, "15 hitches of 200 ms, 45 frames deep: longest stop %.1f us\n", sphi_worst_held / 1e3);
    fprintf(out, "each one's longest, us:");
    for (NSString *r in records()) fprintf(out, " %d", number(r, @"| stopped "));
    fputs("\n", out);
}

int main(int argc, char **argv) {
    NSString *mode = argc > 1 ? @(argv[1]) : @"";
    alarm(60);  // a deadlock
    out = fdopen(dup(1), "w");
    setvbuf(out, NULL, _IOLBF, 0);
    snprintf(log_path, sizeof log_path, "%s/hitch-%d.log", getenv("TMPDIR") ?: "/tmp", getpid());
    int fd = open(log_path, O_RDWR | O_CREAT | O_TRUNC | O_APPEND, 0600);
    if (fd < 0 || dup2(fd, 2) < 0) { perror("log"); return 2; }
    NSDictionary *modes = @{@"burn": @1, @"wait": @1, @"malloc": @1, @"normal": @1, @"away": @1, @"caps": @1, @"samples": @1, @"stall": @1, @"off": @0,
                            @"parse": @0, @"memory": @0, @"windows": @0, @"tags": @0, @"cost": @2};
    NSNumber *kind = modes[mode];
    if (!kind) { fprintf(out, "usage: %s <%s>\n", argv[0], [modes.allKeys componentsJoinedByString:@"|"].UTF8String); return 2; }
    if (kind.intValue == 1) setenv("SP_HITCH_STACKS", "1", 1);
    if (kind.intValue == 0) unsetenv("SP_HITCH_STACKS");
    if ([mode isEqual:@"caps"]) sphi_per_minute = 3, sphi_per_session = 5, sphi_minute_ns = 6000000000;
    if ([mode isEqual:@"memory"] || [mode isEqual:@"tags"]) sp_stats_second = 0.05e9;  // the stats' 30 s pass in 1.5
    if ([mode isEqual:@"tags"]) setenv("SP_MEMORY_TAGS", "2", 1), alarm(120);  // several windows, on that thread
    @autoreleasepool {
        measure_tick();
        sp_uikit_start();
        // A hitch before NSApp is there: not one.
        frames(3);
        toy_burn(120);
        present();
        frames(5);
        CHECK(records().count == 0, "nothing before NSApp");
        // From here on a long gap is a record, so from here on they're counted, in the quiet frames too.
        over = 0, longest = 0;
        sp_NSApp = [NSObject new];
        frames(10);
        if ([mode isEqual:@"burn"]) burn();
        else if ([mode isEqual:@"wait"]) wait_case();
        else if ([mode isEqual:@"malloc"]) in_malloc();
        else if ([mode isEqual:@"normal"]) even();
        else if ([mode isEqual:@"away"]) away();
        else if ([mode isEqual:@"caps"]) caps();
        else if ([mode isEqual:@"samples"]) most();
        else if ([mode isEqual:@"stall"]) stall();
        else if ([mode isEqual:@"off"]) off();
        else if ([mode isEqual:@"parse"]) parse();
        else if ([mode isEqual:@"memory"]) memory();
        else if ([mode isEqual:@"windows"]) windows();
        else if ([mode isEqual:@"tags"]) tags();
        else cost();
    }
    unlink(log_path);
    exit(0);
}

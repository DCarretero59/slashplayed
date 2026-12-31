// Play-session stats for triage. #included in the generated libspAppKit.m (gen_stubs.py
// EXTRA_INCLUDES), before sphover.m, whose present hooks call sp_stats_frame.
//
// Every 30 s, and when the app goes inactive, to the background, or comes back, three lines. "stats:":
// frames presented and the worst gap between two, how many gaps ran over 50 ms, how busy the GPU was and its
// time per frame, CPU (100 = one core, and the busiest three threads over the window), the footprint jetsam
// counts (and its peak), what's left before the app's limit, the thermal state, the display's side, and the
// window's length and the app's mode in it. "frames:" (spframe.h, facts from spframe.m): what a frame's time
// went to. "memory parts:" (../system/spmemory.h): what the footprint is made of. A gap over 150 ms gets a
// "gap:" line of its own, up to 5 s later. How to read them: docs/internals/shims.md.
// Lifecycle changes (scene activation, background, memory warnings, thermal and low-power
// changes) are logged as they happen. With SP_HOVER_OFF=1 the presents aren't hooked and fps reads 0.
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <stdatomic.h>
#include <time.h>

#include "spframe.m"
#include "../system/spmemtags.h"

extern size_t os_proc_available_memory(void);

// Its own lines, "[sp:AppKit] stats: …" and "[sp:AppKit] lifecycle: …", as sploading.m's: not through
// sp_stub_log, whose "stub hit:" is for the client's calls into stubs, which these aren't.
static void sp_stats_say(const char *s) {
    os_log(OS_LOG_DEFAULT, "[sp:AppKit] %{public}s", s);
    fprintf(stderr, "[sp:AppKit] %s\n", s);
}

static _Atomic uint64_t sp_stats_frames, sp_stats_slow, sp_stats_worst_ns, sp_stats_last_ns;
#if !TARGET_OS_VISION
// Monotonic presented-frame counter shared with sphud.m (~1 Hz deltas without extra per-frame work).
static uint64_t sp_stats_read_total_frames(void) {
    return atomic_load_explicit(&sp_stats_frames, memory_order_relaxed);
}

// Whether the process has already received a memory warning or has less than 256 MiB of jetsam
// headroom left (os_proc_available_memory() returns 0 when no limit applies, e.g. on macOS).
static BOOL sp_memory_under_pressure(void) {
    if (atomic_load_explicit(&sp_frame_warned_ns, memory_order_relaxed) != 0) return YES;
    size_t avail = os_proc_available_memory();
    return avail > 0 && avail < (256u << 20);
}
#endif

static void sp_hang_frame(void);  // sphang.m

static void sp_stats_frame(id<MTLCommandBuffer> cb) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t last = atomic_exchange(&sp_stats_last_ns, now);
    atomic_fetch_add_explicit(&sp_stats_frames, 1, memory_order_relaxed);
    sp_hang_frame();
    sp_frame_present(cb, now, last);
    if (!last) return;
    uint64_t gap = now - last;
    sp_thermal_note_present_gap(gap);
    if (gap > 50000000) sp_stats_slow++;
    uint64_t worst = sp_stats_worst_ns;
    while (gap > worst && !atomic_compare_exchange_weak(&sp_stats_worst_ns, &worst, gap)) {}
}

static const char *sp_stats_thermal(void) {
    switch (NSProcessInfo.processInfo.thermalState) {
    case NSProcessInfoThermalStateNominal: return "nominal";
    case NSProcessInfoThermalStateFair: return "fair";
    case NSProcessInfoThermalStateSerious: return "SERIOUS";
    case NSProcessInfoThermalStateCritical: return "CRITICAL";
    }
    return "?";
}

// Footprint (and its peak), what's left before the limit, thermal state, and active frame-rate cap.
static NSString *sp_stats_state(void) {
    task_vm_info_data_t vm;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) != KERN_SUCCESS) memset(&vm, 0, sizeof vm);
    int cap = sp_thermal_current_effective_fps();
    NSString *cap_str = cap > 0 ? [NSString stringWithFormat:@", cap %d fps", cap] : @"";
    return [NSString stringWithFormat:@"footprint %llu MB (peak %llu), %zu MB left | thermal %s%s%@",
        vm.phys_footprint >> 20, vm.ledger_phys_footprint_peak >> 20, os_proc_available_memory() >> 20,
        sp_stats_thermal(), NSProcessInfo.processInfo.lowPowerModeEnabled ? ", low power" : "", cap_str];
}

// ---- the display's side: what could make the same frame cost more after the app was interrupted
//
// Whether the scene is captured (recorded, mirrored), its window's size, and the client's drawable's. Read on the
// main thread at scene and app changes and once a window, never in a frame; other threads read the copy. A
// change is logged when it's seen: capture at once (a trait change), the sizes at the latest a window later
// (spwindow.m and the Metal shim's nextDrawable log theirs as they happen).

static CALayer *sp_hover_metal_layer;  // sphover.m: the client's, on the main thread
static _Atomic int sp_shown_capture = -1;                     // -1 unknown, 0 off, 1 on
static _Atomic uint64_t sp_shown_window, sp_shown_drawable;  // width << 32 | height; 0 unknown

static uint64_t sp_shown_size(CGSize s) {
    if (!(s.width >= 1 && s.height >= 1 && s.width < 1e6 && s.height < 1e6)) return 0;
    return (uint64_t)llround(s.width) << 32 | (uint64_t)llround(s.height);
}

static NSString *sp_shown_text(int capture, uint64_t window, uint64_t drawable) {
    NSString *(^size)(uint64_t) = ^(uint64_t v) {
        return v ? [NSString stringWithFormat:@"%ux%u", (unsigned)(v >> 32), (unsigned)v] : @"?";
    };
    return [NSString stringWithFormat:@"capture %s, window %@, drawable %@", capture < 0 ? "?" : capture ? "on" : "off",
            size(window), size(drawable)];
}

static NSString *sp_shown(void) {
    return sp_shown_text(atomic_load_explicit(&sp_shown_capture, memory_order_relaxed),
                         atomic_load_explicit(&sp_shown_window, memory_order_relaxed),
                         atomic_load_explicit(&sp_shown_drawable, memory_order_relaxed));
}

// The copy's new values, and a line when something known became something else.
static void sp_shown_set(int capture, uint64_t window, uint64_t drawable) {
    int c = atomic_exchange_explicit(&sp_shown_capture, capture, memory_order_relaxed);
    uint64_t w = atomic_exchange_explicit(&sp_shown_window, window, memory_order_relaxed);
    uint64_t d = atomic_exchange_explicit(&sp_shown_drawable, drawable, memory_order_relaxed);
    if ((c >= 0 && c != capture) || (w && w != window) || (d && d != drawable))
        sp_stats_say([NSString stringWithFormat:@"lifecycle: display changed, was %@ | %@", sp_shown_text(c, w, d),
                      sp_stats_state()].UTF8String);
}

// Main thread.
static void sp_shown_refresh(void) {
    UIWindow *window = sp_window;
    int capture = -1;
    if (window) {
        static __weak UIWindow *watched;
        if (watched != window) {
            watched = window;
            [window registerForTraitChanges:@[UITraitSceneCaptureState.class]
                                withHandler:^(id<UITraitEnvironment> env, UITraitCollection *before) { sp_shown_refresh(); }];
        }
        UISceneCaptureState state = window.traitCollection.sceneCaptureState;
        capture = state == UISceneCaptureStateActive ? 1 : state == UISceneCaptureStateInactive ? 0 : -1;
    }
    CALayer *layer = sp_hover_metal_layer;
    CGSize drawable = [layer respondsToSelector:@selector(drawableSize)] ? [[layer valueForKey:@"drawableSize"] CGSizeValue] : CGSizeMake(0, 0);
    sp_shown_set(capture, sp_shown_size(window.bounds.size), sp_shown_size(drawable));
}

// ---- what a session costs the battery: its level, whether it's charging, and the screen's brightness
//
// Read on the main thread as a window starts, and only then: UIKit may ask another process for them, and there's
// no wake-up of our own for it. What the system doesn't give (Vision Pro's brightness) is left out.

static _Atomic int sp_power_level = -1;   // tenths of a percent; -1 not given, as below
static _Atomic int sp_power_state;        // a UIDeviceBatteryState, 0 unknown
static _Atomic int sp_power_bright = -1;  // percent

// ", battery 81% unplugged, brightness 59%", or as much of it as there is.
static NSString *sp_power_text(int level, int state, int bright) {
    static const char *states[] = {"", " unplugged", " charging", " full"};
    NSMutableString *out = [NSMutableString string];
    if (level >= 0) [out appendFormat:@", battery %g%%%s", level / 10.0, state >= 0 && state <= 3 ? states[state] : ""];
    if (bright >= 0) [out appendFormat:@", brightness %d%%", bright];
    return out;
}

static NSString *sp_power(void) {
    return sp_power_text(atomic_load_explicit(&sp_power_level, memory_order_relaxed),
                         atomic_load_explicit(&sp_power_state, memory_order_relaxed),
                         atomic_load_explicit(&sp_power_bright, memory_order_relaxed));
}

// The copy's new values, and a line when the level moved or the charger came or went: the level goes in steps, so
// the time between two of them is what gives percent an hour.
static void sp_power_set(int level, int state, int bright) {
    int l = atomic_exchange_explicit(&sp_power_level, level, memory_order_relaxed);
    int s = atomic_exchange_explicit(&sp_power_state, state, memory_order_relaxed);
    atomic_store_explicit(&sp_power_bright, bright, memory_order_relaxed);
    if (l >= 0 && level >= 0 && (l != level || s != state))
        sp_stats_say([NSString stringWithFormat:@"battery: was%@, now%@", [sp_power_text(l, s, -1) substringFromIndex:1],
                      [sp_power_text(level, state, bright) substringFromIndex:1]].UTF8String);
}

// Main thread.
static void sp_power_refresh(void) {
    UIDevice *device = UIDevice.currentDevice;
    if (!device.batteryMonitoringEnabled) device.batteryMonitoringEnabled = YES;
    float level = device.batteryLevel;  // -1 when unknown
    int bright = -1;
#if !TARGET_OS_VISION
    UIScreen *screen = sp_window.windowScene.screen;
    if (screen) bright = (int)lround(screen.brightness * 100);
#endif
    sp_power_set(level >= 0 ? (int)lroundf(level * 1000) : -1, (int)device.batteryState, bright);
}

// ---- the windows: 30 s, or less when the app goes inactive, to the background, or comes back

enum { SP_MODE_ACTIVE, SP_MODE_INACTIVE, SP_MODE_BACKGROUND };
static const char *const sp_mode_names[] = {"active", "inactive", "background"};
static _Atomic uint32_t sp_stats_mode;       // changes so far << 2 | the mode now; the main thread writes it
static _Atomic uint64_t sp_stats_mode_at;    // when it last changed
static dispatch_semaphore_t sp_stats_wake;   // made before the thread and the observers
static double sp_stats_second = 1e9;         // the tests' is shorter
#define SP_WINDOW_LEAST 1.0                  // seconds: under this a rate says nothing

// Main thread. Only a store and a signal: the stats thread ends its window when it gets to run.
static void sptr_wake_signal(void);
static void sppl_mode_changed(void);
static void sp_stats_set_mode(uint32_t mode) {
    uint32_t was = atomic_load_explicit(&sp_stats_mode, memory_order_relaxed);
    if ((was & 3) == mode) return;
    atomic_store_explicit(&sp_stats_mode_at, sp_frame_now(), memory_order_relaxed);
    atomic_store_explicit(&sp_stats_mode, ((was >> 2) + 1) << 2 | mode, memory_order_release);
    dispatch_semaphore_signal(sp_stats_wake);
    sptr_wake_signal();
    sppl_mode_changed();
}

// Sleeps that many seconds; YES at once when the mode isn't `mode` any more.
static BOOL sp_stats_rest(uint32_t mode, double seconds) {
    dispatch_time_t end = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * sp_stats_second));
    for (;;) {
        if (atomic_load_explicit(&sp_stats_mode, memory_order_acquire) != mode) return YES;
        if (dispatch_semaphore_wait(sp_stats_wake, end)) return atomic_load_explicit(&sp_stats_mode, memory_order_acquire) != mode;
    }
}

// from and to: the mode's word at the window's start and end. One change ends a window, so it was all in the mode
// it began with, but for the time the thread took to notice; more than one before it did, and it's mixed.
static void sp_stats_line(double secs, spf_window *w, uint32_t from, uint32_t to) {
    // Only called on sp_stats_watch's single thread; compute delta from the monotonic counter so
    // sphud.m can sample the same counter independently with zero extra per-frame atomic writes.
    static uint64_t last_frames;
    uint64_t total_frames = atomic_load_explicit(&sp_stats_frames, memory_order_relaxed);
    uint64_t frames = total_frames - last_frames;
    last_frames = total_frames;
    uint64_t slow = atomic_exchange(&sp_stats_slow, 0);
    uint64_t worst = atomic_exchange(&sp_stats_worst_ns, 0);
    uint64_t cbs = atomic_exchange(&sp_stats_cbs, 0);
    static char gpu[96], line[1024];
    sp_frame_top top[3] = {{0}};
    w->frames = frames;
    static uint32_t decompressed;
    task_vm_info_data_t vm = {0};
    BOOL known = spm_read(&vm);
    uint32_t pages = (uint32_t)vm.decompressions - decompressed;
    if (known) decompressed = (uint32_t)vm.decompressions;
    uint32_t changes = (to >> 2) - (from >> 2);
    const char *mode = changes > 1 ? "mixed" : sp_mode_names[from & 3];
    double late = changes ? (sp_frame_now() - atomic_load_explicit(&sp_stats_mode_at, memory_order_relaxed)) / 1e9 : 0;
    unsigned threads = sp_frame_window(secs, w, top);
    if (secs < SP_WINDOW_LEAST) {  // everything above is read, so the next window starts clean
        sp_stats_say([NSString stringWithFormat:@"short window: %.2f s %s, %llu frames, worst %llu ms, %llu over 50 ms", secs, mode,
                     frames, worst / 1000000, slow].UTF8String);
        return;
    }
    spf_gpu_text(w, cbs, gpu, sizeof gpu);
    NSMutableString *cpu = [NSMutableString stringWithFormat:@"cpu %s%% (%u threads",
                            spf_num(w->cpu_known, w->cpu_ms / (secs * 10), 0).s, threads];
    for (int k = 0; k < 3 && top[k].share >= 0.5; k++)
        [cpu appendFormat:@"%s %s %.0f%%", k ? "," : ":", top[k].name, top[k].share];
    sp_stats_say([NSString stringWithFormat:@"stats: %.1f fps, worst %llu ms, %llu over 50 ms | %s | %@) | %@ | %@ | %.1f s %s%@, %@ pages decompressed%@",
                 frames / secs, worst / 1000000, slow, gpu, cpu, sp_stats_state(), sp_shown(), secs, mode,
                 late >= 0.5 ? [NSString stringWithFormat:@" (ended %.1f s late)", late] : @"",
                 known ? @(pages) : @"?", sp_power()].UTF8String);
    if (!frames) return;
    spf_frames_text(w, line, sizeof line);
    sp_stats_say(line);
    char cap_lat[128];
    if (sp_thermal_take_latency_line(cap_lat, sizeof cap_lat))
        sp_stats_say(cap_lat);
    char cap_shown[160];
    if (sp_thermal_take_shown_line(cap_shown, sizeof cap_shown))
        sp_stats_say(cap_shown);
}

static uint32_t sp_stats_window_mode;  // the stats thread's own: the mode's word as the last window ended
static bool sp_stats_same_mode(void) { return atomic_load_explicit(&sp_stats_mode, memory_order_acquire) == sp_stats_window_mode; }

// What the footprint is made of. On sp_stats_watch's thread only: nothing here waits for a lock the client takes,
// but for the look SP_MEMORY_TAGS asks for (spmemtags.h), which is only for a window that was active all through.
static void sp_stats_memory(double secs, uint32_t from, uint32_t to) {
    sp_stats_window_mode = to;
    BOOL play = from == to && (to & 3) == SP_MODE_ACTIVE;
    spm_window(atomic_load_explicit(&sp_stats_frames, memory_order_relaxed), secs >= SP_WINDOW_LEAST,
               play ? sp_stats_same_mode : NULL, sp_stats_say);
}

// The whole phone's power, when SP_POWER_METER asks for it: the launcher's (apps/client/sppower.m), since it's what
// talks to the helper that can read the battery's gauge. A short window's readings go into the next one's line.
static void sp_stats_meter(double secs) {
    static void (*window)(double, void (*)(const char *));
    static BOOL looked;
    if (!looked) looked = YES, window = getenv("SP_POWER_METER") ? dlsym(RTLD_DEFAULT, "sp_power_window") : NULL;
    if (window && secs >= SP_WINDOW_LEAST) window(secs, sp_stats_say);
}

// How often the client's threads slept and woke each other, when SP_WAIT_REPORT asks for it (shims/system/spwait.h).
static void sp_stats_waits(uint64_t frames) {
    static void (*report)(uint64_t, void (*)(const char *));
    static BOOL looked;
    if (!looked) {
        const char *on = getenv("SP_WAIT_REPORT");
        looked = YES, report = on && !strcmp(on, "1") ? dlsym(RTLD_DEFAULT, "sp_wait_report") : NULL;
    }
    if (report) report(frames, sp_stats_say);
}

// The gaps over 150 ms since the last call: eight at most, and how many more there were.
static void sp_stats_gaps(void) {
    spf_gap g;
    uint64_t at;
    char line[256];
    while (sp_frame_next_gap(&g, &at)) {
        spf_gap_text(&g, (sp_frame_now() - at) / 1e9, line, sizeof line);
        sp_stats_say(line);
    }
    uint32_t more = atomic_exchange(&sp_gap_missed, 0);
    if (more) sp_stats_say([NSString stringWithFormat:@"gap: %u more over 150 ms", more].UTF8String);
}

// Every scene, its state, and its windows (hidden, alpha, frame), for app and scene events: once the
// window vanished after the headset was off a while, though the scene reported active.
static NSString *sp_stats_scenes(void) {
    static const char *states[] = {"foreground active", "foreground inactive", "background"};
    NSMutableString *out = [NSMutableString string];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        long st = scene.activationState;
        [out appendFormat:@"\n    scene %p %s, session %@", scene, st >= 0 && st <= 2 ? states[st] : "unattached",
                          [scene.session.persistentIdentifier substringToIndex:8]];
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows)
            [out appendFormat:@"\n      window %p%s%s alpha %.2f frame %@ layer sublayers %lu", w,
                              w.hidden ? " HIDDEN" : "", w.isKeyWindow ? " key" : "", w.alpha,
                              NSStringFromCGRect(w.frame), (unsigned long)w.rootViewController.view.layer.sublayers.count];
    }
    return out.length ? out : @"\n    no connected scenes";
}

// Wait-free coordination so sphitch.m and spthreads.m never suspend the main thread at the same time.
// Main never touches this flag, so it cannot deadlock even if main is stopped inside a lock.
static _Atomic BOOL sp_main_sampling;

#include "sphitch.m"
#include "spthreads.m"
#include "sppool.m"
#include "spmainlow.m"
#include "spclock.m"
#include "sphang.m"

static void *sp_stats_watch(void *unused) {
    (void)unused;
    // A trial's thread has to be on time to leave a policy, with the client's threads at any priority.
    pthread_set_qos_class_self_np(spck_on ? QOS_CLASS_USER_INITIATED : QOS_CLASS_BACKGROUND, 0);
    uint64_t last = sp_frame_now();
    spf_window w = {0};
    sp_frame_top top[3] = {{0}};
    sp_frame_window(0, &w, top);  // where the first window starts
    uint32_t mode = atomic_load_explicit(&sp_stats_mode, memory_order_acquire);
    for (;;) {
        w = (spf_window){0};
        dispatch_async(dispatch_get_main_queue(), ^{ sp_shown_refresh(), sp_power_refresh(); });
        BOOL cut = NO;
        if (spck_on) spck_window_begin();
        for (int i = 0; i < 6 && !cut; i++) @autoreleasepool {
            sp_look_arm();
            cut = spck_on ? spck_rest(mode, 1) : sp_stats_rest(mode, 1);  // SPF_LOOK_FRAMES frames, down to about 12 fps, and the GPU done with them
            if (sp_look_take(&w.gpu)) w.looks++;
            if (sp_thermal_auto_wanted()) {
                sp_thermal_auto_tick(atomic_load_explicit(&sp_stats_frames, memory_order_relaxed),
                                     (mode & 3) == SP_MODE_ACTIVE);
                for (int j = 0; j < 4 && !cut; j++) {
                    cut = spck_on ? spck_rest(mode, 1) : sp_stats_rest(mode, 1);
                    if (sp_thermal_auto_wanted())
                        sp_thermal_auto_tick(atomic_load_explicit(&sp_stats_frames, memory_order_relaxed),
                                             (mode & 3) == SP_MODE_ACTIVE);
                }
            } else {
                if (!cut) cut = spck_on ? spck_rest(mode, 4) : sp_stats_rest(mode, 4);
            }
            sp_stats_gaps();
        }
        // Before the figures: a change after this ends the next window at once.
        uint32_t next = atomic_load_explicit(&sp_stats_mode, memory_order_acquire);
        if (cut && sp_thermal_auto_wanted())
            sp_thermal_auto_tick(atomic_load_explicit(&sp_stats_frames, memory_order_relaxed),
                                 (next & 3) == SP_MODE_ACTIVE);
        uint64_t now = sp_frame_now();
        double secs = (now - last) / 1e9;
        @autoreleasepool {
            sp_thermal_poll();
            BOOL playing = (next & 3) == SP_MODE_ACTIVE;
            spck_window trial = {0};
            if (spck_on) trial = spck_window_end(secs, playing && mode == next);
            sp_stats_line(secs, &w, mode, next);
            sp_stats_memory(secs, mode, next);
            sp_stats_meter(secs);
            sp_stats_waits(secs >= SP_WINDOW_LEAST ? w.frames : 0);
            if (spck_on) spck_turn(&trial, w.frames, playing);
        }
        last = now, mode = next;
    }
    return NULL;
}

static void sp_stats_start(void) {
    static BOOL started;
    if (started) return;
    started = YES;
    sp_frame_main = pthread_self();  // the client's main thread: spuikit.m starts UIKit on it
    // Apple requires reading thermalState before registering for NSProcessInfoThermalStateDidChangeNotification.
    (void)NSProcessInfo.processInfo.thermalState;
    sp_stats_wake = dispatch_semaphore_create(0);
    spck_start();
    pthread_t t;
    pthread_create(&t, NULL, sp_stats_watch, NULL);
    pthread_detach(t);
    sphi_start();
    sptr_start();
    sp_hang_start();
    if (!spck_on) sppl_start();  // a trial's baselines have the pool as it was
    NSSet *thermal = [NSSet setWithObjects:NSProcessInfoThermalStateDidChangeNotification,
                                           NSProcessInfoPowerStateDidChangeNotification, nil];
    NSDictionary<NSNotificationName, NSString *> *events = @{
        UIApplicationWillResignActiveNotification: @"app will resign active",
        UIApplicationDidBecomeActiveNotification: @"app did become active",
        UIApplicationDidEnterBackgroundNotification: @"app entered background",
        UIApplicationWillEnterForegroundNotification: @"app will enter foreground",
        UIApplicationDidReceiveMemoryWarningNotification: @"MEMORY WARNING",
        UIApplicationWillTerminateNotification: @"app will terminate",
        UISceneWillConnectNotification: @"scene will connect",
        UISceneDidDisconnectNotification: @"scene disconnected",
        UISceneDidActivateNotification: @"scene activated",
        UISceneWillDeactivateNotification: @"scene will deactivate",
        UISceneDidEnterBackgroundNotification: @"scene entered background",
        UISceneWillEnterForegroundNotification: @"scene will enter foreground",
        NSProcessInfoThermalStateDidChangeNotification: @"thermal state changed",
        NSProcessInfoPowerStateDidChangeNotification: @"low power mode changed",
    };
    NSDictionary<NSNotificationName, NSNumber *> *modes = @{
        UIApplicationWillResignActiveNotification: @(SP_MODE_INACTIVE),
        UIApplicationDidBecomeActiveNotification: @(SP_MODE_ACTIVE),
        UIApplicationDidEnterBackgroundNotification: @(SP_MODE_BACKGROUND),
    };
    for (NSNotificationName name in events) {
        NSNumber *mode = modes[name];
        NSString *what = events[name];
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil
                                                    usingBlock:^(NSNotification *note) {
            if (mode) sp_stats_set_mode(mode.unsignedIntValue);
            sp_aside_note_limit();
            BOOL warning = [name isEqual:UIApplicationDidReceiveMemoryWarningNotification];
            if (![thermal containsObject:name])
                atomic_store_explicit(warning ? &sp_frame_warned_ns : &sp_frame_away_ns, sp_frame_now(), memory_order_relaxed);
            if ([thermal containsObject:name]) sp_thermal_on_state_change();
            if (warning)
                sp_memory_pressure_relief("memory warning");
            BOOL ui = ![thermal containsObject:name];  // those two may come on any thread
            if (ui) sp_shown_refresh();
            sp_stats_say([NSString stringWithFormat:@"lifecycle: %@ | %@ | %@%@", what, sp_stats_state(), sp_shown(),
                         ui ? sp_stats_scenes() : @""].UTF8String);
        }];
    }
}

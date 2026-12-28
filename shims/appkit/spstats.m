// Play-session stats for triage. #included in the generated libspAppKit.m (gen_stubs.py
// EXTRA_INCLUDES), before sphover.m, whose present hooks call sp_stats_frame.
//
// Every 30 s three lines. "stats:": frames presented and the worst gap between two, how many gaps ran over
// 50 ms, how busy the GPU was and its time per frame, CPU (100 = one core, and the busiest three threads
// over the window), the footprint jetsam counts (and its peak), what's left before the app's limit, and the
// thermal state. "frames:" (spframe.h, facts from spframe.m): what a frame's time went to. "memory
// parts:" (../system/spmemory.h): what the footprint is made of. A gap over 150 ms gets a "gap:" line of its
// own, up to 5 s later. How to read them: docs/internals/shims.md.
// Lifecycle changes (scene activation, background, memory warnings, thermal and low-power
// changes) are logged as they happen. With SP_HOVER_OFF=1 the presents aren't hooked and fps reads 0.
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <stdatomic.h>
#include <time.h>

#include "spframe.m"
#include "../system/spmemory.h"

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
#endif

static void sp_stats_frame(id<MTLCommandBuffer> cb) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t last = atomic_exchange(&sp_stats_last_ns, now);
    atomic_fetch_add_explicit(&sp_stats_frames, 1, memory_order_relaxed);
    sp_frame_present(cb, now, last);
    if (!last) return;
    uint64_t gap = now - last;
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

// What the footprint is made of. On sp_stats_watch's thread only: nothing here waits for a lock the client takes.
static void sp_stats_memory(void) {
    task_vm_info_data_t vm;
    char line[320];
    if (!spm_read(&vm)) return;
    spm_text(&vm, "", line, sizeof line);
    sp_stats_say(line);
}

static void sp_stats_line(double secs, spf_window *w) {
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
    unsigned threads = sp_frame_window(secs, w, top);
    spf_gpu_text(w, cbs, gpu, sizeof gpu);
    NSMutableString *cpu = [NSMutableString stringWithFormat:@"cpu %s%% (%u threads",
                            spf_num(w->cpu_known, w->cpu_ms / (secs * 10), 0).s, threads];
    for (int k = 0; k < 3 && top[k].share >= 0.5; k++)
        [cpu appendFormat:@"%s %s %.0f%%", k ? "," : ":", top[k].name, top[k].share];
    sp_stats_say([NSString stringWithFormat:@"stats: %.1f fps, worst %llu ms, %llu over 50 ms | %s | %@) | %@", frames / secs,
                 worst / 1000000, slow, gpu, cpu, sp_stats_state()].UTF8String);
    if (!frames) return;
    spf_frames_text(w, line, sizeof line);
    sp_stats_say(line);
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

static BOOL sp_stay_quiet(void);  // spstay.m

static void *sp_stats_watch(void *unused) {
    (void)unused;
    pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);
    uint64_t last = sp_frame_now();
    spf_window w = {0};
    sp_frame_top top[3] = {{0}};
    sp_frame_window(0, &w, top);  // where the first window starts
    for (;;) {
        w = (spf_window){0};
        for (int i = 0; i < 6; i++) @autoreleasepool {
            sp_look_arm();
            sleep(1);  // SPF_LOOK_FRAMES frames, down to about 12 fps, and the GPU done with them
            if (sp_look_take(&w.gpu)) w.looks++;
            sleep(4);
            sp_stats_gaps();
        }
        uint64_t now = sp_frame_now();
        @autoreleasepool {
            sp_thermal_poll();
            if (sp_stay_quiet() && atomic_load(&sp_stats_last_ns) < last) {
                sp_frame_window(0, &w, top);  // away for all of it: no figures, and none carried over
            } else {
                sp_stats_line((now - last) / 1e9, &w);
                sp_stats_memory();
            }
        }
        last = now;
    }
    return NULL;
}

#include "sphitch.m"

static void sp_stats_start(void) {
    static BOOL started;
    if (started) return;
    started = YES;
    sp_frame_main = pthread_self();  // the client's main thread: spuikit.m starts UIKit on it
    // Apple requires reading thermalState before registering for NSProcessInfoThermalStateDidChangeNotification.
    (void)NSProcessInfo.processInfo.thermalState;
    pthread_t t;
    pthread_create(&t, NULL, sp_stats_watch, NULL);
    pthread_detach(t);
    sphi_start();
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
    for (NSNotificationName name in events) {
        NSString *what = events[name];
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil
                                                    usingBlock:^(NSNotification *note) {
            sp_aside_note_limit();
            BOOL warning = [name isEqual:UIApplicationDidReceiveMemoryWarningNotification];
            if (![thermal containsObject:name])
                atomic_store_explicit(warning ? &sp_frame_warned_ns : &sp_frame_away_ns, sp_frame_now(), memory_order_relaxed);
            if ([name isEqual:NSProcessInfoThermalStateDidChangeNotification]) sp_thermal_on_state_change();
            if (warning)
                sp_memory_pressure_relief("memory warning");
            sp_stats_say([NSString stringWithFormat:@"lifecycle: %@ | %@%@", what, sp_stats_state(),
                         [thermal containsObject:name] ? @"" : sp_stats_scenes()].UTF8String);
        }];
    }
}

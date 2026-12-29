// SP_STAY_CONNECTED: keeps the game connected for a few minutes while the player is in another app. An experiment,
// off by default, iPhone and iPad only. #included in the generated libspAppKit.m (gen_stubs.py EXTRA_INCLUDES)
// after spstats.m.
//
// iOS suspends an app about 30 s after it leaves the screen, and a suspended game answers nobody, so the server
// drops it. An app that's playing audio isn't suspended. So with SP_STAY_CONNECTED=awake the AudioToolbox shim
// plays silence (sp_audio_silence) from just before the game leaves the screen until the player is back or one of
// spstay.h's reasons ends it, after 5 minutes at most. Then iOS suspends the game, as it does without this.
//
// Only the process stays awake. The GPU gate (spgpu.m) is closed as always, so the client's render threads are
// parked at it and the main thread stays in UIKit: the client's own loop doesn't run. Whether its network threads
// answer the server without it is what this is here to find out, so the log says for each trip how long the game
// was kept running, what ended that, how much memory was left, and what became of each server connection ("away:"
// lines, no addresses). The stats' windows go on beside them, marked background: footprint, memory left, and
// battery are theirs to say.
//
// Why the client's loop doesn't run too: docs/internals/shims.md, "Staying connected".
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <sys/resource.h>
#include <time.h>

#include "spstay.h"

#if TARGET_OS_VISION
static void sp_stay_scene(spstay_event event) { (void)event; }
static uint64_t sp_stay_aside_margin(void) { return SP_ASIDE_MARGIN; }
#else

static spstay sp_stay_trip;  // all of it on the main thread, which is in UIKit's run loop while away
static spstay_links sp_stay_links;
static spstay_facts sp_stay_left;  // when it began
static uint32_t sp_stay_warnings;
static spstay_pressure sp_stay_pressure;
static BOOL sp_stay_interrupted, sp_stay_seen_available;
static dispatch_source_t sp_stay_timer, sp_stay_fast_timer, sp_stay_pressure_src;
static double sp_stay_next_line, sp_stay_returned;
static int sp_stay_battery_left;
static uint64_t sp_stay_footprint_left;

#define SP_STAY_MAX_LINKS 144  // as many as spsystem.c tracks, and the last ones closed
#define SP_STAY_LINE_S 30.0   // a line this often while kept running: the only ones there are if iOS ends the game
#define SP_STAY_AFTER_S 15.0  // connections are looked at this long after the return: one that the server gave up
                              // on while the game was suspended only then says so

static void sp_stay_say(NSString *s) {
    sp_stats_say([@"away: " stringByAppendingString:s].UTF8String);
}

static double sp_stay_now(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e9; }  // runs on in sleep

static BOOL sp_stay_silence(BOOL on) {
    static BOOL (*f)(BOOL);
    if (!f) f = (BOOL (*)(BOOL))dlsym(RTLD_DEFAULT, "sp_audio_silence");
    return f ? f(on) : !on;
}

static int sp_stay_read_links(sp_net_link *out, int max) {
    static int (*f)(sp_net_link *, int);
    if (!f) f = (int (*)(sp_net_link *, int))dlsym(RTLD_DEFAULT, "sp_net_links");
    return f ? f(out, max) : -1;
}

// Another app is playing audio of its own (not one that mixes, as a game does). iOS tells only apps in front when
// that changes, so it's asked.
static BOOL sp_stay_other_audio(void) {
    id session = [NSClassFromString(@"AVAudioSession") valueForKey:@"sharedInstance"];
    return [[session valueForKey:@"secondaryAudioShouldBeSilencedHint"] boolValue];
}

// In percent; -1: not known. spstats.m has turned monitoring on by then. Its own copy is up to 30 s old.
static int sp_stay_battery(void) {
    float level = UIDevice.currentDevice.batteryLevel;
    return level < 0 ? -1 : (int)lroundf(level * 100);
}

// Bytes left before the background's limit. On fast 4 Hz checks (with_footprint = NO), only os_proc_available_memory()
// is called. Once any non-zero reading or limit has been seen, 0 means 0 bytes left (at/over limit), not unknown.
static uint64_t sp_stay_room_now(BOOL with_footprint) {
    uint64_t left = sp_aside_available();
    if (left) sp_stay_seen_available = YES;
    uint64_t lowest = sp_aside_lowest;
    uint64_t room = (left || sp_stay_seen_available || lowest) ? left : UINT64_MAX;
    if (with_footprint && lowest) {
        uint64_t footprint = sp_aside_footprint();
        room = MIN(room, lowest > footprint ? lowest - footprint : 0);
    }
    return room;
}

static spstay_facts sp_stay_facts(void) {
    struct rusage u = {0};
    getrusage(RUSAGE_SELF, &u);
    NSProcessInfoThermalState thermal = NSProcessInfo.processInfo.thermalState;
    return (spstay_facts){
        .now = sp_stay_now(),
        .cpu = u.ru_utime.tv_sec + u.ru_stime.tv_sec + (u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6,
        .links = spstay_links_open(&sp_stay_links),
        .room = sp_stay_room_now(YES),
        .warnings = sp_stay_warnings,
        .pressure = sp_stay_pressure,
        .interrupted = sp_stay_interrupted,
        .serious = thermal == NSProcessInfoThermalStateSerious,
        .critical = thermal == NSProcessInfoThermalStateCritical,
        .low_power = NSProcessInfo.processInfo.lowPowerModeEnabled,
        .other_audio = sp_stay_other_audio(),
    };
}

// The connections as they are now, with a line for each that closed since the last look.
static void sp_stay_look(const char *since, double at) {
    sp_net_link now[SP_STAY_MAX_LINKS];
    int n = sp_stay_read_links(now, SP_STAY_MAX_LINKS);
    if (n < 0) return;
    unsigned closed = spstay_links_update(&sp_stay_links, now, n, sp_stay_now() - sp_stay_trip.left);
    for (int k = 0; k < sp_stay_links.n; k++)
        if (closed & (1u << k))
            sp_stay_say([NSString stringWithFormat:@"server connection #%d closed %.0f s after %s, by %s", k + 1, at, since,
                         sp_stay_links.at[k].by_game ? "the game" : "the server or the network"]);
}

static NSString *sp_stay_links_line(void) {
    char text[512];
    spstay_links_text(&sp_stay_links, text, sizeof text);
    return [@"server connections: " stringByAppendingString:@(text)];
}

static NSString *sp_stay_mem_line(uint64_t room, uint32_t warnings, spstay_pressure pressure) {
    char text[128];
    spstay_memory_text(room, warnings, pressure, text, sizeof text);
    return @(text);
}

static void sp_stay_end_fast_timer(void) {
    if (sp_stay_fast_timer) dispatch_source_cancel(sp_stay_fast_timer);
    sp_stay_fast_timer = nil;
}

static void sp_stay_rest(double now, uint64_t room) {
    sp_stay_end_fast_timer();
    sp_stay_say([NSString stringWithFormat:@"no longer kept running after %.0f s: %s (%@) | %@", now - sp_stay_trip.left,
                 spstay_why_text(sp_stay_trip.why), sp_stay_mem_line(room, sp_stay_trip.warnings, sp_stay_pressure),
                 sp_stay_links_line()]);
    sp_stay_silence(NO);
    // The background task's time (about 30 s) only runs down once nothing else keeps the app running. Stopped later
    // than it would have ended anyway, the game is suspended now, not another 30 s on.
    if (now - sp_stay_trip.left >= 25) sp_bg_task_end(UIApplication.sharedApplication, "no longer kept running");
}

static void sp_stay_end_timer(void) {
    sp_stay_end_fast_timer();
    if (sp_stay_timer) dispatch_source_cancel(sp_stay_timer);
    sp_stay_timer = nil;
}

static void sp_stay_fast_tick(void) {
    if (!sp_stay_trip.away || !sp_stay_trip.awake) return sp_stay_end_fast_timer();
    double now = sp_stay_now();
    uint64_t room = sp_stay_room_now(NO);
    if (spstay_check_memory(&sp_stay_trip, now, room, sp_stay_warnings, sp_stay_pressure) != SPSTAY_GO)
        sp_stay_rest(now, room);
}

// Start the lightweight 4 Hz os_proc_available_memory() timer once a warning has been seen.
static void sp_stay_sync_fast_timer(void) {
    BOOL want = sp_stay_trip.away && sp_stay_trip.awake && spstay_poll_interval(&sp_stay_trip) < SPSTAY_POLL_NORMAL;
    if (!want) return sp_stay_end_fast_timer();
    if (sp_stay_fast_timer) return;
    uint64_t step = (uint64_t)(SPSTAY_POLL_WARNED * NSEC_PER_SEC);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)step), step, step / 5);
    dispatch_source_set_event_handler(timer, ^{ sp_stay_fast_tick(); });
    sp_stay_fast_timer = timer;
    dispatch_resume(timer);
}

static void sp_stay_tick(void) {
    double now = sp_stay_now();
    if (!sp_stay_trip.away) {
        if (!sp_stay_returned) return;
        sp_stay_look("coming back", now - sp_stay_returned);
        if (now - sp_stay_returned < SP_STAY_AFTER_S) return;
        sp_stay_say([NSString stringWithFormat:@"%.0f s after coming back | %@", now - sp_stay_returned, sp_stay_links_line()]);
        sp_stay_returned = 0;
        sp_stay_end_timer();
        return;
    }
    sp_stay_look("leaving", now - sp_stay_trip.left);
    spstay_facts f = sp_stay_facts();
    if (spstay_tick(&sp_stay_trip, &f) != SPSTAY_GO) return sp_stay_rest(f.now, f.room);
    sp_stay_sync_fast_timer();
    if (!sp_stay_trip.awake || now - sp_stay_trip.left < sp_stay_next_line) return;
    sp_stay_next_line += SP_STAY_LINE_S;
    sp_stay_say([NSString stringWithFormat:@"%.0f s, still running | CPU time %.1f s | %@ | %@", now - sp_stay_trip.left,
                 f.cpu - sp_stay_left.cpu, sp_stay_mem_line(f.room, sp_stay_trip.warnings, sp_stay_pressure),
                 sp_stay_links_line()]);
}

static void sp_stay_begin_timer(void) {
    sp_stay_end_timer();
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(timer, ^{ sp_stay_tick(); });
    sp_stay_timer = timer;
    dispatch_resume(timer);
    sp_stay_sync_fast_timer();
}

// About to leave, maybe: Control Center and a notification look the same. The silence starts here, in front, where
// iOS lets any app start audio; if the player doesn't leave, it stops when the scene is active again.
static void sp_stay_leaving(void) {
    if (sp_stay_trip.away) return;
    sp_stay_warnings = 0;
    sp_net_link now[SP_STAY_MAX_LINKS];
    spstay_links_begin(&sp_stay_links, now, MAX(sp_stay_read_links(now, SP_STAY_MAX_LINKS), 0));
    spstay_facts f = sp_stay_facts();
    if (spstay_against(&f) == SPSTAY_GO) sp_stay_silence(YES);
}

static void sp_stay_leave(void) {
    if (sp_stay_trip.away) return;
    sp_net_link now[SP_STAY_MAX_LINKS];
    int n = sp_stay_read_links(now, SP_STAY_MAX_LINKS), web = 0;
    for (int i = 0; i < n; i++) web += now[i].open && now[i].web;
    spstay_links_begin(&sp_stay_links, now, MAX(n, 0));
    sp_stay_left = sp_stay_facts();
    sp_stay_battery_left = sp_stay_battery();
    sp_stay_footprint_left = sp_aside_footprint();
    sp_stay_next_line = SP_STAY_LINE_S;
    sp_stay_returned = 0;
    spstay_why why = spstay_leave(&sp_stay_trip, &sp_stay_left);
    if (why == SPSTAY_GO && !sp_stay_silence(YES)) spstay_stop(&sp_stay_trip, why = SPSTAY_NO_AUDIO, sp_stay_left.now);
    if (why != SPSTAY_GO) sp_stay_silence(NO);
    NSString *what = why == SPSTAY_GO ? [NSString stringWithFormat:@"kept running for up to %.0f s", SPSTAY_LIMIT]
                                      : [NSString stringWithFormat:@"not kept running: %s", spstay_why_text(why)];
    sp_stay_say([NSString stringWithFormat:@"left, %@ (%@) | mode awake | %d server connections, %d for downloads%s", what,
                 sp_stay_mem_line(sp_stay_left.room, sp_stay_trip.warnings, sp_stay_pressure),
                 sp_stay_links.n, web, n < 0 ? " (not tracked: SP_NET_TUNE=0)" : ""]);
    sp_stay_begin_timer();
}

static void sp_stay_back(void) {
    if (!sp_stay_trip.away) return;
    sp_stay_end_fast_timer();
    sp_stay_look("leaving", sp_stay_now() - sp_stay_trip.left);
    spstay_facts f = sp_stay_facts();
    double awake = spstay_back(&sp_stay_trip, f.now);
    char text[256];
    spstay_back_text(&sp_stay_trip, f.now, awake, text, sizeof text);
    sp_stay_say([NSString stringWithFormat:@"%s | mode awake | CPU time %.1f s | battery %d%% -> %d%% | footprint %llu -> %llu MB (min %@) | %@",
                 text, f.cpu - sp_stay_left.cpu, sp_stay_battery_left, sp_stay_battery(), sp_stay_footprint_left >> 20,
                 sp_aside_footprint() >> 20,
                 sp_stay_mem_line(sp_stay_trip.room_min, sp_stay_trip.warnings, sp_stay_trip.max_pressure),
                 sp_stay_links_line()]);
    sp_stay_returned = f.now;
}

static BOOL sp_stay_on(void) {
    static int on = -1;
    if (on >= 0) return on;
    const char *mode = getenv("SP_STAY_CONNECTED") ?: "0";
    on = !strcmp(mode, "awake");
    if (!on && strcmp(mode, "0")) sp_stay_say(@"SP_STAY_CONNECTED has only one mode, awake: off");
    if (!on) return NO;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        (void)note;
        sp_stay_warnings++;
        if (sp_stay_trip.away) sp_stay_tick();
    }];
    [nc addObserverForName:@"AVAudioSessionInterruptionNotification" object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        sp_stay_interrupted = [note.userInfo[@"AVAudioSessionInterruptionTypeKey"] longValue] == 1;  // began
        if (sp_stay_trip.away) sp_stay_tick();
    }];
    sp_stay_pressure_src = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
        DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
        dispatch_get_main_queue());
    dispatch_source_set_event_handler(sp_stay_pressure_src, ^{
        unsigned long data = dispatch_source_get_data(sp_stay_pressure_src);
        if (data & DISPATCH_MEMORYPRESSURE_CRITICAL) sp_stay_pressure = SPSTAY_PRESSURE_CRITICAL;
        else if (data & DISPATCH_MEMORYPRESSURE_WARN) {
            sp_stay_pressure = SPSTAY_PRESSURE_WARN;
            sp_stay_warnings++;
        } else if (data & DISPATCH_MEMORYPRESSURE_NORMAL) {
            sp_stay_pressure = SPSTAY_PRESSURE_NORMAL;
        }
        if (sp_stay_trip.away) sp_stay_tick();
    });
    dispatch_resume(sp_stay_pressure_src);
    return YES;
}

// Wider target margin for sp_aside_leave when SP_STAY_CONNECTED=awake is enabled, unchanged (256 MB) when off.
static uint64_t sp_stay_aside_margin(void) {
    return sp_stay_on() ? SPSTAY_ASIDE_MARGIN : SP_ASIDE_MARGIN;
}

// From the scene delegate (spuikit.m).
static void sp_stay_scene(spstay_event event) {
    if (!sp_stay_on()) return;
    switch (event) {
    case SPSTAY_LEAVING: return sp_stay_leaving();
    case SPSTAY_LEFT: return sp_stay_leave();
    case SPSTAY_COMING: return sp_stay_back();
    case SPSTAY_BACK:
        sp_stay_back();
        sp_stay_silence(NO);
        sp_stay_interrupted = NO;  // an interruption doesn't always report its end
        sp_stay_warnings = 0;
        return;
    }
}
#endif

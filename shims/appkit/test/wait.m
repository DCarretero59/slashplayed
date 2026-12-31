// The launcher's wait (sp_uikit_wait) and the coroutine under it, spuikit.m itself, on the Mac: built for Mac
// Catalyst for UIKit's headers, with a UIApplicationMain of our own that only runs the run loop, so it needs
// no window server or Simulator. One case per process, since the coroutine starts once:
//   clang -target arm64-apple-ios26.0-macabi -isysroot "$SDK" -iframework "$SDK/System/iOSSupport/System/Library/Frameworks"
//     -fobjc-arc -O1 -framework UIKit -framework Foundation shims/appkit/test/wait.m -o wait   (SDK: the macOS one)
//   ./wait <idle|ports|inside|busy|flag|queue|held>       # exits 1 with a line on stdout when the case fails
// Every limit is on what the machine's load can't fail by itself: counts, CPU time, and waits' ends with
// seconds of slack.
#import <UIKit/UIKit.h>
#include <stdatomic.h>

// Catalyst loads AppKit on the Mac. Keep our stubs and their categories off its classes.
#define NSApplication SPWaitTestApplication
#define NSAlert SPWaitTestAlert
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
// This harness has no scene or GPU work. A foreground app throughout the wait, but for "held".
static BOOL gate_closed;
static void sp_gpu_enter_background(void) {}
static void sp_gpu_enter_foreground(void) {}
static BOOL sp_gpu_is_paused(void) { return gate_closed; }
static NSUInteger sp_gpu_release_completed(void) { return 0; }
static void sp_aside_leave_margin(uint64_t margin) { (void)margin; }
static void sp_aside_leave_early(uint64_t margin) { (void)margin; }
static uint64_t sp_stay_aside_margin(void) { return 0; }
static void sp_aside_forget(void) {}
static void sp_stay_scene(spstay_event event) {}
static void sp_hang_will_terminate(void) {}
static void sp_stats_start(void) {}
static void sp_loading_attach(void) {}
static void sp_window_scene_connected(void) {}
static void sp_scene_connect_late(void) {}
static UIViewController *sp_make_root_view_controller(void) { return nil; }

static double seconds(clockid_t clock) { return clock_gettime_nsec_np(clock) / 1e9; }
static double now(void) { return seconds(CLOCK_UPTIME_RAW); }

#define CHECK(ok, ...) do { printf(__VA_ARGS__); printf("%s\n", (ok) ? "" : ": FAIL"); if (!(ok)) exit(1); } while (0)

static int turns;
static void count_turn(CFRunLoopObserverRef o, CFRunLoopActivity a, void *info) { turns++; }

// Nothing to do: the wait sleeps until it's over (a poll every 5 ms turned the loop 200 times a second).
static void idle(void) {
    CFRunLoopAddObserver(CFRunLoopGetMain(), CFRunLoopObserverCreate(NULL, kCFRunLoopAfterWaiting, true, 0, count_turn, NULL),
                         kCFRunLoopCommonModes);
    double t = now();
    for (int i = 0; i < 20; i++) sp_uikit_wait(0.1);
    t = now() - t;
    CHECK(t >= 1.99 && t < 12, "20 waits of 0.1 s took %.3f s", t);
    CHECK(turns <= 60, "%d run loop turns with nothing to do", turns);
}

// Four mach ports at 120 Hz (display links are ports like these): every message is served. Each port holds one
// message, so one not served before the next is sent is lost, as a display link's frame is.
#define PORTS 4
static atomic_int sent;
static int served;
static void port_fired(CFMachPortRef port, void *msg, CFIndex size, void *info) { served++; }
static void ports(void) {
    static mach_port_t names[PORTS];
    for (int i = 0; i < PORTS; i++) {
        CFMachPortRef port = CFMachPortCreate(NULL, port_fired, NULL, NULL);
        names[i] = CFMachPortGetPort(port);
        mach_port_limits_t one = {1};
        mach_port_set_attributes(mach_task_self(), names[i], MACH_PORT_LIMITS_INFO, (mach_port_info_t)&one, MACH_PORT_LIMITS_INFO_COUNT);
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(NULL, port, 0), kCFRunLoopCommonModes);
    }
    static atomic_int offered;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        for (;; usleep(8333))
            for (int i = 0; i < PORTS; i++) {
                mach_msg_header_t m = {.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_MAKE_SEND, 0), .msgh_size = sizeof m,
                                       .msgh_remote_port = names[i]};
                offered++;
                if (mach_msg(&m, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof m, 0, 0, 0, 0) == KERN_SUCCESS) sent++;
            }
    });
    for (int i = 0; i < 20; i++) sp_uikit_wait(0.1);
    CHECK(offered > 200, "%d messages in 2 s", offered);
    CHECK(served > offered * 0.8, "%d of %d served", served, offered);
}

// From UIKit's side, where the pump can't switch: the wait sleeps its time out, and doesn't spin.
static void inside(void) {
    static double took, cpu;
    dispatch_async(dispatch_get_main_queue(), ^{
        double t = now(), c = seconds(CLOCK_THREAD_CPUTIME_ID);
        sp_uikit_wait(0.5);
        took = now() - t, cpu = seconds(CLOCK_THREAD_CPUTIME_ID) - c;
    });
    sp_uikit_wait(0.01);
    CHECK(took >= 0.5 && took < 5, "a wait inside UIKit took %.3f s", took);
    CHECK(cpu < 0.1, "and %.4f s of CPU", cpu);
}

// A slow main queue (20 ms of work, 25 ms apart) and a timer that's always late: each wait still ends. (Work that
// never lets the run loop get to its sleep keeps the main thread for good: the coroutine switches back there.)
static void spin(CFRunLoopTimerRef timer, void *info) { usleep(1000); }
static void busy(void) {
    CFRunLoopAddTimer(CFRunLoopGetMain(), CFRunLoopTimerCreate(NULL, 0, 0.002, 0, 0, spin, NULL), kCFRunLoopCommonModes);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        for (;; usleep(25000)) dispatch_sync(dispatch_get_main_queue(), ^{ usleep(20000); });
    });
    double t = now();
    for (int i = 0; i < 10; i++) sp_uikit_wait(0.1);
    t = now() - t;
    CHECK(t >= 0.99 && t < 8, "10 waits of 0.1 s on a busy main thread took %.3f s", t);
}

// What the launcher's loops wait for, set on another thread and on the main queue, ends them within a step.
static void flag(BOOL main) {
    static atomic_bool done;
    static _Atomic double at;
    double worst = 0;
    for (int i = 0; i < 10; i++) {
        done = false;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (70 + 13 * i) * NSEC_PER_MSEC),
                       main ? dispatch_get_main_queue() : dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            at = now();
            done = true;
        });
        for (double end = now() + 10; !done && now() < end;) sp_uikit_wait(0.05);
        if (!done) CHECK(NO, "the flag never ended the wait");
        worst = MAX(worst, now() - at);
    }
    CHECK(worst < 2, "the wait ended %.1f ms after its flag at worst", worst * 1e3);
}

// While the GPU gate is closed (the background, and up to 5 s of the return while spaside.m refills), the client's
// loop doesn't run at all, however often UIKit's turns: what it would commit on the main thread is dropped.
// Main-queue blocks and timers do run, the client's own too: they're the run loop's, not the client's loop.
static void held(void) {
    static int pumps, pumps_at_close, held_turns;
    static double opened;
    CFRunLoopAddObserver(CFRunLoopGetMain(), CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting, true, 0,
        ^(CFRunLoopObserverRef o, CFRunLoopActivity a) { held_turns += gate_closed; }), kCFRunLoopCommonModes);
    dispatch_async(dispatch_get_main_queue(), ^{
        gate_closed = YES;
        pumps_at_close = pumps;
        for (int i = 1; i <= 50; i++)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, i * 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                if (i < 50) return;
                gate_closed = NO;
                opened = now();
            });
    });
    double back = 0;
    int during = 0;
    for (double end = now() + 20; !back && now() < end; pumps++) {
        sp_uikit_pump(NO);  // as the client's nextEventMatchingMask:
        if (gate_closed) during++;
        if (opened) back = now();
    }
    CHECK(during == 0, "the client's loop ran %d times with the gate closed", during);
    CHECK(back && pumps - pumps_at_close <= 1, "and %d times before it opened", pumps - pumps_at_close);
    CHECK(held_turns > 3, "UIKit's loop turned %d times meanwhile", held_turns);
    CHECK(back - opened < 5, "the client went on %.3f s after it opened", back - opened);
}

int main(int argc, char **argv) {
    NSString *mode = argc > 1 ? @(argv[1]) : @"";
    alarm(60);  // a wait that hangs
    @autoreleasepool {
        sp_uikit_start();
        if ([mode isEqual:@"idle"]) idle();
        else if ([mode isEqual:@"ports"]) ports();
        else if ([mode isEqual:@"inside"]) inside();
        else if ([mode isEqual:@"busy"]) busy();
        else if ([mode isEqual:@"flag"]) flag(NO);
        else if ([mode isEqual:@"queue"]) flag(YES);
        else if ([mode isEqual:@"held"]) held();
        else { fprintf(stderr, "usage: %s <idle|ports|inside|busy|flag|queue|held>\n", argv[0]); exit(2); }
    }
    exit(0);
}

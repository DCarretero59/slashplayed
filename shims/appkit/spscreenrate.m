// Asks iOS for the screen rate a 40 fps cap needs. #included in spthermal.m.
//
// A CAMetalLayer's presents alone leave an iPhone's ProMotion screen on 60 Hz steps: a 40 fps cap then
// shows every frame for 33.3 ms, 30 fps. An app's wish for a rate goes through a CADisplayLink's
// preferredFrameRateRange. This one draws nothing: while such a cap is on it ticks at the cap's rate on a
// thread of its own (main is the game's), and says in the log what iOS granted, and again when that
// changes: iOS can take the rate away for a while. The presents land on that rate by themselves, and
// spthermal.m's `cap shown:` line counts how evenly.
//
// The class comes by name because this library doesn't link QuartzCore, which UIKit always brings.
enum { SP_SCREEN_RATE_SAYS = 60 };  // lines a run, whatever the screen does

__attribute__((visibility("hidden")))
@interface SPScreenRate : NSObject {
@public
    _Atomic int _fps;  // set by main while the link is paused
    int _seen;         // the rate being counted; the link's thread only, like the rest
    int _ticks;
    double _first;
    double _said;      // what the log has as granted; 0 for nothing yet
    int _says;
}
- (void)tick:(CADisplayLink *)link;
@end

@implementation SPScreenRate
- (void)tick:(CADisplayLink *)link {
    int fps = atomic_load_explicit(&_fps, memory_order_acquire);
    double now = link.timestamp;
    if (fps != _seen) {
        _seen = fps;
        _ticks = 0;
        _first = now;
        _said = 0;
        return;
    }
    _ticks++;
    if (now - _first < 2) return;
    double got = _ticks / (now - _first);
    _ticks = 0;
    _first = now;
    if (fabs(got - _said) < 3 || _says >= SP_SCREEN_RATE_SAYS) return;
    _said = got;
    _says++;
    sp_thermal_say([NSString stringWithFormat:@"asked the screen for %d fps, got %.1f", fps, got]);
}
@end

static void sp_screen_rate_apply(int fps) {  // main only
    static SPScreenRate *target;
    static CADisplayLink *link;
    if (!fps) {
        link.paused = YES;
        return;
    }
    if (!link) {
        target = [SPScreenRate new];
        // From the game's own scene, so it's about the screen the game is on.
        id scene = sp_window.windowScene;
        SEL make = @selector(displayLinkWithTarget:selector:);
        if ([scene respondsToSelector:make])
            link = ((CADisplayLink *(*)(id, SEL, id, SEL))objc_msgSend)(scene, make, target, @selector(tick:));
        if (!link) link = [(id)objc_getClass("CADisplayLink") displayLinkWithTarget:target selector:@selector(tick:)];
        if (!link) return;
        link.paused = YES;
        CADisplayLink *ours = link;
        NSThread *thread = [[NSThread alloc] initWithBlock:^{
            [ours addToRunLoop:NSRunLoop.currentRunLoop forMode:NSDefaultRunLoopMode];
            for (;;) @autoreleasepool {
                [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.distantFuture];
            }
        }];
        thread.name = @"sp screen rate";
        [thread start];
    }
    link.paused = YES;
    atomic_store_explicit(&target->_fps, fps, memory_order_release);
    link.preferredFrameRateRange = (CAFrameRateRange){fps, fps, fps};
    link.paused = NO;
}

// 40, or 0 for no wish. Called with sp_thermal_lock held, on any thread: it only hands the wish to
// main, and only when it changed.
static void sp_screen_rate_want(int fps) {
    static _Atomic int wanted;
    if (atomic_exchange_explicit(&wanted, fps, memory_order_relaxed) == fps) return;
    dispatch_async(dispatch_get_main_queue(), ^{ sp_screen_rate_apply(fps); });
}

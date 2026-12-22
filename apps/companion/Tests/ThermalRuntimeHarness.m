// Test-only macOS harness that compiles production shims/appkit/spthermal.m verbatim so
// QuickControlsTests can exercise real lock-free atomic transitions, deferred FIFO draining,
// mid-handler live uncap re-draining, and live quick-control updates deterministically.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <os/log.h>

typedef NS_ENUM(NSInteger, SPTestUserInterfaceIdiom) {
    SPTestUserInterfaceIdiomPhone = 0,
    SPTestUserInterfaceIdiomPad = 1,
};

#define UIUserInterfaceIdiomPhone SPTestUserInterfaceIdiomPhone

@interface SPTestScreen : NSObject
@property (nonatomic) NSInteger maximumFramesPerSecond;
@end
@implementation SPTestScreen
@end

@interface SPTestWindowScene : NSObject
@property (nonatomic, strong) SPTestScreen *screen;
@end
@implementation SPTestWindowScene
@end

@interface SPTestWindow : NSObject
@property (nonatomic, strong) SPTestWindowScene *windowScene;
@end
@implementation SPTestWindow
@end

@interface SPTestUIDevice : NSObject
@property (class, readonly) SPTestUIDevice *currentDevice;
@property (nonatomic) SPTestUserInterfaceIdiom userInterfaceIdiom;
@end
@implementation SPTestUIDevice
+ (SPTestUIDevice *)currentDevice {
    static SPTestUIDevice *dev;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dev = [SPTestUIDevice new];
        dev.userInterfaceIdiom = SPTestUserInterfaceIdiomPad;
    });
    return dev;
}
@end

#define UIDevice SPTestUIDevice

static SPTestWindow *sp_window;

// Include spthermal.m BEFORE ThermalRuntimeHarness.h so SP_THERMAL_API=static applies to the
// first inclusion of spthermal.h (matching libspAppKit.m's unity build).
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#include "../../../shims/appkit/spthermal.m"
#pragma clang diagnostic pop

#import "ThermalRuntimeHarness.h"

@implementation SPTestThermalDrawable {
    NSMutableArray<void (^)(id<MTLDrawable>)> *_presentedHandlers;
}

- (instancetype)initWithLabel:(NSString *)label layer:(id)layer {
    if ((self = [super init])) {
        _label = [label copy];
        _layer = layer;
        _presentedHandlers = [NSMutableArray new];
    }
    return self;
}

- (BOOL)respondsToSelector:(SEL)aSelector {
    if (aSelector == @selector(addPresentedHandler:) && self.onRespondsToAddPresented) {
        void (^hook)(void) = self.onRespondsToAddPresented;
        self.onRespondsToAddPresented = nil;
        hook();
    }
    return [super respondsToSelector:aSelector];
}

- (void)addPresentedHandler:(void (^)(id<MTLDrawable>))block {
    if (block) [_presentedHandlers addObject:[block copy]];
}

- (void)completePresentedAtTime:(double)presentedTime {
    self.presentedTime = presentedTime;
    NSArray<void (^)(id<MTLDrawable>)> *handlers = [_presentedHandlers copy];
    [_presentedHandlers removeAllObjects];
    for (void (^block)(id<MTLDrawable>) in handlers) {
        block((id<MTLDrawable>)self);
    }
}

- (void)present {
    if (self.onPresent) {
        self.onPresent(self.label, @"present",
                       atomic_load_explicit(&sp_thermal_intercept_active, memory_order_acquire));
    }
}

- (void)presentAtTime:(CFTimeInterval)presentationTime {
    (void)presentationTime;
    if (self.onPresent) {
        self.onPresent(self.label, @"presentAtTime:",
                       atomic_load_explicit(&sp_thermal_intercept_active, memory_order_acquire));
    }
}

- (void)presentAfterMinimumDuration:(CFTimeInterval)duration {
    (void)duration;
    if (self.onPresent) {
        self.onPresent(self.label, @"presentAfterMinimumDuration:",
                       atomic_load_explicit(&sp_thermal_intercept_active, memory_order_acquire));
    }
}

@end

@implementation SPTestThermalCommandBuffer {
    NSMutableArray<void (^)(id<MTLCommandBuffer>)> *_scheduledHandlers;
}

- (instancetype)init {
    if ((self = [super init])) {
        _status = MTLCommandBufferStatusScheduled;
        _scheduledHandlers = [NSMutableArray new];
    }
    return self;
}

- (void)addScheduledHandler:(void (^)(id<MTLCommandBuffer>))block {
    if (block) [_scheduledHandlers addObject:[block copy]];
}

- (void)fireScheduled {
    NSArray<void (^)(id<MTLCommandBuffer>)> *handlers = [_scheduledHandlers copy];
    [_scheduledHandlers removeAllObjects];
    for (void (^block)(id<MTLCommandBuffer>) in handlers) {
        block((id<MTLCommandBuffer>)self);
    }
}

@end

@implementation SPThermalRuntimeHarness

+ (void)resetWithDisplayHz:(NSInteger)hz {
    dispatch_sync(sp_thermal_present_queue(), ^{
        [sp_thermal_deferred_queue removeAllObjects];
    });
    os_unfair_lock_lock(&sp_thermal_lock);
    memset(&sp_thermal_st, 0, sizeof sp_thermal_st);
    sp_thermal_started = NO;
    sp_thermal_timing_gen = 0;
    sp_thermal_last_poll_ns = 0;
    sp_thermal_deferred_count = 0;
    sp_thermal_live_cap_set = NO;
    sp_thermal_live_cap = 0;
    sp_thermal_live_saver_set = NO;
    sp_thermal_live_saver = 0;
    sp_thermal_cap_from_env = NO;
    sp_thermal_saver_from_env = NO;
    atomic_store_explicit(&sp_thermal_intercept_active, 0, memory_order_release);
    atomic_store_explicit(&sp_thermal_cooldown_deadline_ns, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_cached_fps, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_cached_cap_packed, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_cached_hz, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_feature_active, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_client_layer, NULL, memory_order_relaxed);
    os_unfair_lock_unlock(&sp_thermal_lock);

    SPTestScreen *screen = [SPTestScreen new];
    screen.maximumFramesPerSecond = hz;
    SPTestWindowScene *scene = [SPTestWindowScene new];
    scene.screen = screen;
    SPTestWindow *win = [SPTestWindow new];
    win.windowScene = scene;
    sp_window = win;
}

+ (void)attachLayer:(id)layer {
    sp_thermal_attach_layer((CALayer *)layer);
}

+ (void)detachLayer:(id)layer {
    sp_thermal_detach_layer((CALayer *)layer);
}

+ (void)applyUserFpsCap:(int)cap {
    sp_thermal_apply_user_fps_cap(cap);
}

+ (void)applySaverEnabled:(BOOL)enabled {
    sp_thermal_apply_saver_enabled(enabled);
}

+ (BOOL)interceptPresentCommandBuffer:(SPTestThermalCommandBuffer *)cb
                             drawable:(SPTestThermalDrawable *)drawable
                                 mode:(sp_thermal_present_mode)mode
                     explicitDuration:(BOOL)explicitDur
                                value:(double)value {
    return sp_thermal_intercept_present(cb, drawable, sp_thermal_match_client_layer(drawable),
                                        mode, explicitDur, value);
}

+ (void)quickStatusWithUserCap:(int *)userCapOut
                       saverOn:(int *)saverOnOut
                  effectiveFps:(int *)effectiveFpsOut
                    thermalCap:(int *)thermalCapOut
                      inactive:(int *)inactiveOut
                        capEnv:(int *)capEnvOut
                      saverEnv:(int *)saverEnvOut
                       options:(int *)optionsOut
                      capacity:(int)optionsCapacity
                   optionCount:(int *)optionCountOut {
    sp_thermal_quick_status(userCapOut, saverOnOut, effectiveFpsOut, thermalCapOut,
                            inactiveOut, capEnvOut, saverEnvOut,
                            optionsOut, optionsCapacity, optionCountOut);
}

+ (int)interceptActiveFlag {
    return atomic_load_explicit(&sp_thermal_intercept_active, memory_order_acquire);
}

+ (int)deferredCount {
    os_unfair_lock_lock(&sp_thermal_lock);
    int n = sp_thermal_deferred_count;
    os_unfair_lock_unlock(&sp_thermal_lock);
    return n;
}

+ (int)effectiveFps {
    return sp_thermal_current_effective_fps();
}

+ (double)nowSeconds {
    return (double)sp_thermal_now_ns() / 1e9;
}

+ (void)flushPresentQueue {
    dispatch_sync(sp_thermal_present_queue(), ^{});
}

@end

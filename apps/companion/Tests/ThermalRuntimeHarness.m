// Test-only macOS harness that compiles production shims/appkit/spthermal.m verbatim so
// QuickControlsTests can exercise real lock-free atomic transitions, deferred FIFO draining,
// mid-handler live uncap re-draining, and live quick-control updates deterministically.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <os/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>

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

// Test hooks for deterministic virtual clock, sleep observation, and lifecycle guards.
#define SP_THERMAL_TEST_HOOKS 1
static BOOL sp_in_uikit;
static _Atomic int sp_test_gpu_paused;
static _Atomic int sp_test_vclock_enabled;
static _Atomic uint64_t sp_test_vclock_ns;
static _Atomic int sp_test_sleep_count;
static double sp_test_last_sleep_s;
static double sp_test_total_sleep_s;
static double sp_test_sleep_overshoot_s;
static int sp_test_phone_high_refresh;
static _Atomic int sp_test_low_power_mode;
static _Atomic int sp_test_screen_rate;
static _Atomic int sp_test_instr_readable = 1;
static _Atomic uint64_t sp_test_instructions;

static void sp_screen_rate_want(int fps) { atomic_store(&sp_test_screen_rate, fps); }

static BOOL sp_thermal_read_instructions(uint64_t *instructions_out) {
    if (!atomic_load_explicit(&sp_test_instr_readable, memory_order_acquire)) return NO;
    if (instructions_out) *instructions_out = atomic_load_explicit(&sp_test_instructions, memory_order_acquire);
    return YES;
}

static BOOL sp_gpu_is_paused(void) {
    return atomic_load_explicit(&sp_test_gpu_paused, memory_order_acquire) != 0;
}

static uint64_t sp_thermal_now_ns(void) {
    if (atomic_load_explicit(&sp_test_vclock_enabled, memory_order_acquire))
        return atomic_load_explicit(&sp_test_vclock_ns, memory_order_acquire);
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void sp_thermal_sleep_seconds(double s) {
    if (!(s > 0.0)) return;
    atomic_fetch_add_explicit(&sp_test_sleep_count, 1, memory_order_relaxed);
    sp_test_last_sleep_s = s;
    sp_test_total_sleep_s += s;
    if (atomic_load_explicit(&sp_test_vclock_enabled, memory_order_acquire)) {
        double total = s + (sp_test_sleep_overshoot_s > 0.0 ? sp_test_sleep_overshoot_s : 0.0);
        atomic_fetch_add_explicit(&sp_test_vclock_ns, (uint64_t)(total * 1e9), memory_order_acq_rel);
        return;
    }
    uint64_t ns = (uint64_t)(s * 1e9);
    struct timespec ts = { .tv_sec = (time_t)(ns / 1000000000ULL), .tv_nsec = (long)(ns % 1000000000ULL) };
    nanosleep(&ts, NULL);
}

// Include spthermal.m BEFORE ThermalRuntimeHarness.h so SP_THERMAL_API=static applies to the
// first inclusion of spthermal.h (matching libspAppKit.m's unity build).
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
// sppool.m's: what it's told about each shown frame.
static int sp_test_pool_frames, sp_test_pool_late, sp_test_pool_fps;
static void sp_pool_shown(BOOL late, int fps) { sp_test_pool_frames++, sp_test_pool_late += late, sp_test_pool_fps = fps; }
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
    [self resetWithDisplayHz:hz isPhone:NO phoneHighRefresh:NO];
}

+ (void)resetWithDisplayHz:(NSInteger)hz isPhone:(BOOL)isPhone phoneHighRefresh:(BOOL)phoneHighRefresh {
    dispatch_sync(sp_thermal_present_queue(), ^{
        [sp_thermal_deferred_queue removeAllObjects];
    });
    os_unfair_lock_lock(&sp_thermal_lock);
    memset(&sp_thermal_st, 0, sizeof sp_thermal_st);
    memset(&sp_thermal_auto, 0, sizeof sp_thermal_auto);
    sp_thermal_auto_gen++;
    sp_thermal_pacer_reset(&sp_thermal_pacer, 0);
    memset(&sp_thermal_latency, 0, sizeof sp_thermal_latency);
    memset(&sp_thermal_cadence, 0, sizeof sp_thermal_cadence);
    memset(&sp_thermal_shown, 0, sizeof sp_thermal_shown);
    sp_test_pool_frames = sp_test_pool_late = sp_test_pool_fps = 0;
    sp_thermal_cap_mode = SP_CAP_QUEUE_OFF;
    sp_thermal_started = NO;
    sp_thermal_timing_gen = 0;
    sp_thermal_last_poll_ns = 0;
    sp_thermal_deferred_count = 0;
    sp_thermal_clear_inflight_locked();
    sp_thermal_next_token_id = 0;
    sp_thermal_max_drawables = 3;
    sp_thermal_last_published_fps = 0;
    sp_thermal_main_input_ns = 0;
    sp_thermal_main_input_valid = NO;
    sp_thermal_main_was_held = NO;
    sp_thermal_last_paced_seq = UINT64_MAX;
    sp_thermal_live_cap_set = NO;
    sp_thermal_live_cap = 0;
    sp_thermal_live_saver_set = NO;
    sp_thermal_live_saver = 0;
    sp_thermal_cap_from_env = NO;
    sp_thermal_saver_from_env = NO;
    atomic_store_explicit(&sp_thermal_intercept_active, 0, memory_order_release);
    atomic_store_explicit(&sp_thermal_cap_pacing_active, 0, memory_order_release);
    atomic_store_explicit(&sp_thermal_cap_queue_holding, 0, memory_order_release);
    atomic_store_explicit(&sp_thermal_drawable_seq, 0, memory_order_release);
    atomic_store_explicit(&sp_thermal_cooldown_deadline_ns, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_cached_fps, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_cached_cap_packed, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_cached_hz, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_feature_active, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_auto_active, 0, memory_order_release);
    atomic_store_explicit(&sp_thermal_auto_late_60, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_auto_stalls, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_client_layer, NULL, memory_order_relaxed);
    os_unfair_lock_unlock(&sp_thermal_lock);

    sp_in_uikit = NO;
    atomic_store_explicit(&sp_loading_presented, 1, memory_order_relaxed);
    atomic_store_explicit(&sp_test_gpu_paused, 0, memory_order_release);
    atomic_store_explicit(&sp_test_vclock_enabled, 0, memory_order_release);
    atomic_store_explicit(&sp_test_vclock_ns, 0, memory_order_release);
    atomic_store_explicit(&sp_test_sleep_count, 0, memory_order_relaxed);
    sp_test_last_sleep_s = 0.0;
    sp_test_total_sleep_s = 0.0;
    sp_test_sleep_overshoot_s = 0.0;
    sp_test_phone_high_refresh = phoneHighRefresh ? 1 : 0;
    atomic_store_explicit(&sp_test_low_power_mode, 0, memory_order_release);
    atomic_store(&sp_test_screen_rate, 0);
    atomic_store_explicit(&sp_test_instr_readable, 1, memory_order_release);
    atomic_store_explicit(&sp_test_instructions, 0, memory_order_release);
    SPTestUIDevice.currentDevice.userInterfaceIdiom = isPhone ? SPTestUserInterfaceIdiomPhone : SPTestUserInterfaceIdiomPad;

    SPTestScreen *screen = [SPTestScreen new];
    screen.maximumFramesPerSecond = hz;
    SPTestWindowScene *scene = [SPTestWindowScene new];
    scene.screen = screen;
    SPTestWindow *win = [SPTestWindow new];
    win.windowScene = scene;
    sp_window = win;
}

+ (int)screenRateWanted {
    return atomic_load(&sp_test_screen_rate);
}

+ (void)setLowPowerMode:(BOOL)enabled {
    atomic_store_explicit(&sp_test_low_power_mode, enabled ? 1 : 0, memory_order_release);
    sp_thermal_on_state_change();
}

+ (int)lowPowerCapped {
    os_unfair_lock_lock(&sp_thermal_lock);
    int capped = sp_thermal_is_low_power_capped(&sp_thermal_st);
    os_unfair_lock_unlock(&sp_thermal_lock);
    return capped;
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
    sp_thermal_quick_status(userCapOut, saverOnOut, effectiveFpsOut, thermalCapOut, NULL,
                            inactiveOut, capEnvOut, saverEnvOut,
                            optionsOut, optionsCapacity, optionCountOut);
}

+ (int)interceptActiveFlag {
    return atomic_load_explicit(&sp_thermal_intercept_active, memory_order_acquire);
}

+ (int)capPacingActiveFlag {
    return atomic_load_explicit(&sp_thermal_cap_pacing_active, memory_order_acquire);
}

+ (int)capQueueHoldingFlag {
    return atomic_load_explicit(&sp_thermal_cap_queue_holding, memory_order_acquire);
}

+ (int)pacerDisabledFlag {
    os_unfair_lock_lock(&sp_thermal_lock);
    int d = sp_thermal_pacer.disabled;
    os_unfair_lock_unlock(&sp_thermal_lock);
    return d;
}

+ (sp_thermal_pacer_disable_reason)pacerDisableReason {
    os_unfair_lock_lock(&sp_thermal_lock);
    sp_thermal_pacer_disable_reason r = sp_thermal_pacer.disable_reason;
    os_unfair_lock_unlock(&sp_thermal_lock);
    return r;
}

+ (int)inflightDrawables {
    os_unfair_lock_lock(&sp_thermal_lock);
    int n = sp_thermal_inflight_drawables;
    os_unfair_lock_unlock(&sp_thermal_lock);
    return n;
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

+ (void)flushForBackground {
    sp_thermal_flush_for_background();
}

+ (void)setVirtualClockEnabled:(BOOL)enabled {
    atomic_store_explicit(&sp_test_vclock_enabled, enabled ? 1 : 0, memory_order_release);
}

+ (void)setVirtualTimeSeconds:(double)seconds {
    uint64_t ns = seconds > 0.0 ? (uint64_t)(seconds * 1e9) : 0;
    atomic_store_explicit(&sp_test_vclock_ns, ns, memory_order_release);
}

+ (void)advanceVirtualTimeSeconds:(double)delta {
    if (delta > 0.0)
        atomic_fetch_add_explicit(&sp_test_vclock_ns, (uint64_t)(delta * 1e9), memory_order_acq_rel);
}

+ (void)setSleepOvershootSeconds:(double)overshoot {
    sp_test_sleep_overshoot_s = overshoot;
}

+ (void)setLoadingPresented:(BOOL)presented {
    atomic_store_explicit(&sp_loading_presented, presented ? 1 : 0, memory_order_release);
}

+ (void)setGpuPaused:(BOOL)paused {
    atomic_store_explicit(&sp_test_gpu_paused, paused ? 1 : 0, memory_order_release);
}

+ (void)setInUIKit:(BOOL)inUIKit {
    sp_in_uikit = inUIKit;
}

+ (void)setCapQueueMode:(sp_thermal_cap_queue_mode)mode {
    os_unfair_lock_lock(&sp_thermal_lock);
    sp_thermal_cap_mode = mode;
    int held = mode == SP_CAP_QUEUE_ON ? 1 : 0;
    atomic_store_explicit(&sp_thermal_cap_queue_holding, held, memory_order_release);
    sp_thermal_latency.was_held = held;
    os_unfair_lock_unlock(&sp_thermal_lock);
}

+ (void)onNextDrawable:(id)drawable layer:(id)layer waitSeconds:(double)waitSeconds {
    uint64_t ns = waitSeconds > 0.0 ? (uint64_t)(waitSeconds * 1e9) : 0;
    sp_thermal_on_next_drawable(layer, drawable, ns);
}

+ (void)paceFrameStart {
    sp_thermal_pace_frame_start();
}

+ (void)noteDrawableStarvation {
    sp_thermal_note_drawable_starvation();
}

+ (int)sleepCount {
    return atomic_load_explicit(&sp_test_sleep_count, memory_order_relaxed);
}

+ (double)lastSleepSeconds {
    return sp_test_last_sleep_s;
}

+ (double)totalSleepSeconds {
    return sp_test_total_sleep_s;
}

+ (void)resetSleepStats {
    atomic_store_explicit(&sp_test_sleep_count, 0, memory_order_relaxed);
    sp_test_last_sleep_s = 0.0;
    sp_test_total_sleep_s = 0.0;
}

+ (nullable NSString *)takeLatencyLine {
    char buf[128];
    if (!sp_thermal_take_latency_line(buf, sizeof buf)) return nil;
    return [NSString stringWithUTF8String:buf];
}

+ (NSString *)poolFrames {
    return [NSString stringWithFormat:@"%d frames, %d late, %d fps", sp_test_pool_frames, sp_test_pool_late, sp_test_pool_fps];
}

+ (nullable NSString *)takeShownLine {
    char buf[160];
    if (!sp_thermal_take_shown_line(buf, sizeof buf)) return nil;
    return [NSString stringWithUTF8String:buf];
}

+ (void)setInstructionsReadable:(BOOL)readable {
    atomic_store_explicit(&sp_test_instr_readable, readable ? 1 : 0, memory_order_release);
}

+ (void)setInstructions:(uint64_t)instructions {
    atomic_store_explicit(&sp_test_instructions, instructions, memory_order_release);
}

+ (void)addMillionsOfInstructions:(double)millions {
    if (millions > 0.0)
        atomic_fetch_add_explicit(&sp_test_instructions, (uint64_t)(millions * 1e6), memory_order_acq_rel);
}

+ (void)notePresentGapNs:(uint64_t)gapNs {
    sp_thermal_note_present_gap(gapNs);
}

+ (void)autoTickWithTotalFrames:(uint64_t)totalFrames activeMode:(BOOL)activeMode {
    sp_thermal_auto_tick(totalFrames, activeMode ? 1 : 0);
}

+ (int)autoWantedFlag {
    return sp_thermal_auto_wanted();
}

+ (int)autoCurrentRate {
    os_unfair_lock_lock(&sp_thermal_lock);
    int r = sp_thermal_auto.rate;
    os_unfair_lock_unlock(&sp_thermal_lock);
    return r;
}

+ (double)autoReturnWaitSeconds {
    os_unfair_lock_lock(&sp_thermal_lock);
    double w = sp_thermal_auto.return_wait_s;
    os_unfair_lock_unlock(&sp_thermal_lock);
    return w;
}

@end

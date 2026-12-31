// Frame-rate cap and Thermal Saver runtime integration in the AppKit shim. #included in the
// generated libspAppKit.m (gen_stubs.py EXTRA_INCLUDES) before spstats.m and sphover.m.
//
// Reads Settings > Display (NSUserDefaults "sp_fps_cap" and "sp_thermal_saver", iOS/iPadOS only) and
// dev overrides ($SP_FPS_CAP, $SP_THERMAL_SAVER) lazily when the client attaches its CAMetalLayer
// (after the start screen and Settings sheet close, so changes take effect on the game started right
// away), and supports live mid-session updates from the iPhone/iPad touch edit menu (spevent.m) that
// persist to NSUserDefaults and re-evaluate the active cap immediately with zero restart. With both
// settings at their defaults, hot paths perform only lock-free atomic loads with zero
// locks, ObjC dispatch, or syscalls. When a cap is active on the client's layer, sphover.m intercepts
// all three presentDrawable* selectors and paces each committed command buffer when Metal schedules it
// (via addScheduledHandler:, serialized on a dedicated present queue with individual in-flight drawable
// tracking via addPresentedHandler: and a FIFO deferred queue for future atTime: deadlines), leaving
// backing scale, coordinates, cursor alignment, and Metal drawable dimensions untouched.
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

extern int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);  // libproc.h (macOS SDK only)

#define SP_THERMAL_API static
#if TARGET_OS_VISION
#define SP_THERMAL_QUICK_API static __attribute__((unused))
#else
#define SP_THERMAL_QUICK_API static
#endif
#include "spthermal_policy.c"
#if !TARGET_OS_VISION
#include "spquickcontrols.h"
_Static_assert(SP_QC_MAX_CAP_OPTIONS == SP_THERMAL_MAX_CAP_OPTIONS, "cap option capacity matches spthermal.h");
_Static_assert(SP_QC_FPS_AUTO == SP_FPS_CAP_AUTO, "auto cap sentinel matches spthermal.h");
#endif

static os_unfair_lock sp_thermal_lock = OS_UNFAIR_LOCK_INIT;
static sp_thermal_state sp_thermal_st;
static sp_thermal_auto_state sp_thermal_auto;
static uint64_t sp_thermal_auto_gen;  // bumped under sp_thermal_lock on Automatic start/reset
static sp_thermal_pacer_state sp_thermal_pacer;
static sp_thermal_latency_stats sp_thermal_latency;
static sp_thermal_cadence_guard sp_thermal_cadence;
static sp_thermal_shown_stats sp_thermal_shown;
static sp_thermal_cap_queue_mode sp_thermal_cap_mode = SP_CAP_QUEUE_OFF;
static BOOL sp_thermal_started;
static uint64_t sp_thermal_timing_gen;    // bumped under sp_thermal_lock on layer attach/detach and uncap
static uint64_t sp_thermal_last_poll_ns;  // monotonic floor preventing stale concurrent poll overwrites
static int sp_thermal_deferred_count;     // mirrors sp_thermal_deferred_queue.count under sp_thermal_lock
static int sp_thermal_inflight_drawables; // drawables handed out by nextDrawable and not yet shown/dropped
static int sp_thermal_max_drawables = 3;  // client layer's maximumDrawableCount (read on attach)
#define SP_THERMAL_INFLIGHT_SLOTS 8
static struct { uint64_t id; double created_s; } sp_thermal_inflight_slots[SP_THERMAL_INFLIGHT_SLOTS];
static uint64_t sp_thermal_next_token_id;
static int sp_thermal_last_published_fps; // tracks effective-fps transitions to reset pacer windows cleanly
static uint64_t sp_thermal_main_input_ns; // main-thread input sample timestamp for the upcoming drawable
static BOOL sp_thermal_main_input_valid;
static BOOL sp_thermal_main_was_held;     // YES if the pacer actually slept before main_input_ns
static uint64_t sp_thermal_last_paced_seq = UINT64_MAX;  // main-thread-only: once-per-frame gate
static char sp_thermal_drawable_key;      // associated-object key tying SPThermalDrawableToken to drawable
#if !TARGET_OS_VISION
// Live session quick-control overrides (under sp_thermal_lock) so pre-attach quick-control picks
// persist into first attach and menu labels distinguish active dev env overrides from live picks.
static BOOL sp_thermal_live_cap_set;
static int sp_thermal_live_cap;
static BOOL sp_thermal_live_saver_set;
static int sp_thermal_live_saver;
static BOOL sp_thermal_cap_from_env;
static BOOL sp_thermal_saver_from_env;
#endif

// Lock-free cache read on hot paths (Metal present thread, nextDrawable, and main-thread event pump).
static _Atomic int sp_thermal_intercept_active;          // 1 when effective fps > 0 or deferred drawables remain
static _Atomic int sp_thermal_cap_pacing_active;         // 1 only when effective fps > 0 (zero-cost uncapped check)
static _Atomic int sp_thermal_cap_queue_holding;         // 1 when start-of-frame holds are active (SP_CAP_QUEUE=1 or ab held window)
static _Atomic uint64_t sp_thermal_drawable_seq;         // incremented on main when nextDrawable returns a client-layer drawable
static _Atomic uint64_t sp_thermal_cooldown_deadline_ns; // 0 unless a step-up cooldown is pending
static _Atomic int sp_thermal_cached_fps;                // effective fps for spstats.m
static _Atomic uint32_t sp_thermal_cached_cap_packed;    // (fps | (thermal_capped << 16)) for sphud.m
static _Atomic int sp_thermal_cached_hz;                 // effective display Hz for zero-lock screen checks
static _Atomic int sp_thermal_feature_active;            // 1 when user cap > 0, Automatic active, or Thermal Saver enabled
static _Atomic int sp_thermal_auto_active;               // 1 only when Automatic is active on a 120 Hz ProMotion iPhone
static _Atomic uint64_t sp_thermal_auto_late_60;         // monotonic count of >19 ms (<=500 ms) client present gaps
static _Atomic uint64_t sp_thermal_auto_stalls;          // monotonic count of >500 ms client present gaps
static _Atomic(void *) sp_thermal_client_layer;          // pointer-equality filter only; retained by sphover.m

// Defined in sploading.m (or stubbed by ThermalRuntimeHarness.m).
static _Atomic int sp_loading_presented;

static void sp_thermal_drain_deferred_async(void);

static void sp_thermal_say(NSString *s) {
    os_log(OS_LOG_DEFAULT, "[sp:AppKit] thermal: %{public}s", s.UTF8String);
    fprintf(stderr, "[sp:AppKit] thermal: %s\n", s.UTF8String);
}

#if TARGET_OS_VISION
static void sp_screen_rate_want(int fps) { (void)fps; }
#elif !defined(SP_THERMAL_TEST_HOOKS)
#include "spscreenrate.m"
#endif

#ifndef SP_THERMAL_TEST_HOOKS
static uint64_t sp_thermal_now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void sp_thermal_sleep_seconds(double s) {
    if (!(s > 0.0)) return;
    uint64_t ns = (uint64_t)(s * 1e9);
    struct timespec ts = { .tv_sec = (time_t)(ns / 1000000000ULL), .tv_nsec = (long)(ns % 1000000000ULL) };
    nanosleep(&ts, NULL);
}

static BOOL sp_thermal_read_instructions(uint64_t *instructions_out) {
    struct rusage_info_v6 r;
    memset(&r, 0, sizeof r);
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&r) != 0) return NO;
    if (instructions_out) *instructions_out = r.ri_instructions;
    return YES;
}
#endif

static sp_thermal_level sp_thermal_current_level(void) {
    switch (NSProcessInfo.processInfo.thermalState) {
    case NSProcessInfoThermalStateNominal: return SP_THERMAL_NOMINAL;
    case NSProcessInfoThermalStateFair: return SP_THERMAL_FAIR;
    case NSProcessInfoThermalStateSerious: return SP_THERMAL_SERIOUS;
    case NSProcessInfoThermalStateCritical: return SP_THERMAL_CRITICAL;
    }
    return SP_THERMAL_NOMINAL;
}

static int sp_thermal_current_low_power(void) {
#ifdef SP_THERMAL_TEST_HOOKS
    return atomic_load_explicit(&sp_test_low_power_mode, memory_order_acquire) ? 1 : 0;
#else
    return NSProcessInfo.processInfo.lowPowerModeEnabled ? 1 : 0;
#endif
}

static void sp_thermal_device_caps(int *is_phone_out, int *high_refresh_out) {
#if TARGET_OS_VISION
    if (is_phone_out) *is_phone_out = 0;
    if (high_refresh_out) *high_refresh_out = 0;
#elif defined(SP_THERMAL_TEST_HOOKS)
    if (is_phone_out) *is_phone_out = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone ? 1 : 0;
    if (high_refresh_out) *high_refresh_out = sp_test_phone_high_refresh ? 1 : 0;
#else
    static int is_phone, high_refresh;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        is_phone = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone ? 1 : 0;
        high_refresh = [[NSBundle.mainBundle objectForInfoDictionaryKey:@"CADisableMinimumFrameDurationOnPhone"] boolValue] ? 1 : 0;
    });
    if (is_phone_out) *is_phone_out = is_phone;
    if (high_refresh_out) *high_refresh_out = high_refresh;
#endif
}

static int sp_thermal_read_display_hz(void) {
#if TARGET_OS_VISION
    // visionOS has no UIScreen refresh query; 90 Hz is the nominal rate for dev SP_FPS_CAP overrides.
    return sp_thermal_effective_display_hz(90, 0, 0);
#else
    int is_phone = 0, high_refresh = 0;
    sp_thermal_device_caps(&is_phone, &high_refresh);
    NSInteger raw = sp_window.windowScene ? sp_window.windowScene.screen.maximumFramesPerSecond : 0;
    return sp_thermal_effective_display_hz((int)raw, is_phone, high_refresh);
#endif
}

// Resolves a CAMetalDrawable's owning layer outside sp_thermal_lock (avoids ObjC dispatch under the
// unfair lock) and fails closed (NULL) for any drawable without a layer.
static void *sp_thermal_drawable_layer(id drawable) {
    if (!drawable || ![drawable respondsToSelector:@selector(layer)]) return NULL;
    return (__bridge void *)[(id)drawable layer];
}

// Resolves a drawable's owning layer and returns it iff it matches the client's active CAMetalLayer.
// Shared once per present by sphover.m for both client-layer frame counting and Thermal Saver pacing.
static void *sp_thermal_match_client_layer(id drawable) {
    void *layer = sp_thermal_drawable_layer(drawable);
    return (layer && layer == atomic_load_explicit(&sp_thermal_client_layer, memory_order_relaxed)) ? layer : NULL;
}

static dispatch_queue_t sp_thermal_present_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        q = dispatch_queue_create("com.strawdynamics.slashplayed.thermal.present", attr);
    });
    return q;
}

static void sp_thermal_clear_inflight_locked(void) {
    sp_thermal_inflight_drawables = 0;
    memset(sp_thermal_inflight_slots, 0, sizeof sp_thermal_inflight_slots);
}

static void sp_thermal_log_pacer_disabled(sp_thermal_pacer_disable_reason reason) {
    if (reason == SP_PACER_DISABLE_NONE) return;
    sp_thermal_say([NSString stringWithFormat:@"cap pacer disabled for session (%s)",
                    sp_thermal_pacer_disable_reason_text(reason)]);
}

// Associated with each client-layer drawable returned by nextDrawable while capped. Ties main's
// input sample timestamp, nextDrawable wait, and whether the frame was held directly to the
// drawable (so a separate presenter thread always sees the exact frame's metadata) and decrements
// sp_thermal_inflight_drawables exactly once on presentation, skip, or drawable dealloc.
__attribute__((visibility("hidden")))
@interface SPThermalDrawableToken : NSObject {
@public
    uint64_t _gen;
    uint64_t _tokenId;
    double _inputS;
    double _ndS;
    BOOL _wasHeld;
    _Atomic int _active;
}
- (instancetype)initWithGen:(uint64_t)gen tokenId:(uint64_t)tokenId
                     inputS:(double)inputS ndS:(double)ndS wasHeld:(BOOL)wasHeld;
- (void)retire;
@end

@implementation SPThermalDrawableToken
- (instancetype)initWithGen:(uint64_t)gen tokenId:(uint64_t)tokenId
                     inputS:(double)inputS ndS:(double)ndS wasHeld:(BOOL)wasHeld {
    if ((self = [super init])) {
        _gen = gen;
        _tokenId = tokenId;
        _inputS = inputS;
        _ndS = ndS;
        _wasHeld = wasHeld;
        atomic_init(&_active, 1);
    }
    return self;
}
- (void)retire {
    if (atomic_exchange_explicit(&_active, 0, memory_order_acq_rel) != 0) {
        os_unfair_lock_lock(&sp_thermal_lock);
        if (sp_thermal_timing_gen == _gen) {
            if (sp_thermal_inflight_drawables > 0) sp_thermal_inflight_drawables--;
            if (_tokenId) {
                for (int i = 0; i < SP_THERMAL_INFLIGHT_SLOTS; i++) {
                    if (sp_thermal_inflight_slots[i].id == _tokenId) {
                        sp_thermal_inflight_slots[i].id = 0;
                        sp_thermal_inflight_slots[i].created_s = 0.0;
                        break;
                    }
                }
            }
        }
        os_unfair_lock_unlock(&sp_thermal_lock);
    }
}
- (void)dealloc {
    [self retire];
}
@end

static BOOL sp_thermal_publish_locked(void);

static void sp_pool_shown(BOOL late, int fps);  // sppool.m
static void sp_thermal_finish_present(uint64_t gen, uint64_t present_id, double pt,
                                      double gpu_end_s, SPThermalDrawableToken *token) {
    if (token) [token retire];
    double input_s = token ? token->_inputS : 0.0;
    double nd_s = token ? token->_ndS : 0.0;
    int was_held = (token && token->_wasHeld) ? 1 : 0;
    BOOL should_drain = NO;
    int fell_back = 0, retried_fps = 0;
    double retry_wait_s = 0.0;
    int shown_fps = 0;  // set once this frame's gap is counted
    BOOL shown_late = NO;
    int fb_from = 0, fb_to = 0, fb_on = 0, fb_early = 0, fb_late = 0;
    sp_thermal_pacer_disable_reason disabled_reason = SP_PACER_DISABLE_NONE;
    os_unfair_lock_lock(&sp_thermal_lock);
    if (sp_thermal_timing_gen == gen) {
        sp_thermal_on_presented(&sp_thermal_st, present_id, pt);
        int eff = sp_thermal_started ? sp_thermal_effective_fps(&sp_thermal_st) : 0;
        if (eff > 0 && pt > 0.0) {
            double step_s = sp_thermal_cadence_step(eff, sp_thermal_st.display_max_hz);
            if (sp_thermal_cap_mode != SP_CAP_QUEUE_OFF && !sp_thermal_pacer.disabled) {
                if (sp_thermal_pacer_on_presented(&sp_thermal_pacer, pt, gpu_end_s, input_s, nd_s,
                                                  step_s, sp_thermal_st.display_max_hz, was_held)) {
                    disabled_reason = sp_thermal_pacer.disable_reason;
                    atomic_store_explicit(&sp_thermal_cap_queue_holding, 0, memory_order_release);
                }
            }
            if (input_s > 0.0 && pt >= input_s && (pt - input_s) < 2.0) {
                sp_thermal_latency_record(&sp_thermal_latency, (pt - input_s) * 1000.0);
            }
            double cadence_margin = SP_THERMAL_PACER_MARGIN_S + sp_thermal_pacer_max_overshoot(&sp_thermal_pacer);
            int late = sp_thermal_shown.one_late + sp_thermal_shown.later;
            int in_time = sp_thermal_shown.on_time + sp_thermal_shown.early;
            fell_back = sp_thermal_cadence_observe(&sp_thermal_cadence, &sp_thermal_st, &sp_thermal_shown,
                                                   pt, gpu_end_s, cadence_margin,
                                                   &fb_from, &fb_to, &fb_on, &fb_early, &fb_late);
            shown_late = sp_thermal_shown.one_late + sp_thermal_shown.later != late;
            if (shown_late || sp_thermal_shown.on_time + sp_thermal_shown.early != in_time) shown_fps = eff;
            if (fell_back) {
                sp_thermal_pacer_reset(&sp_thermal_pacer, 1);
                if (sp_thermal_publish_locked()) should_drain = YES;
            } else if (sp_thermal_retry_failed_rate(&sp_thermal_st, pt)) {
                retried_fps = sp_thermal_effective_fps(&sp_thermal_st);
                if (sp_thermal_publish_locked()) should_drain = YES;
            }
            retry_wait_s = sp_thermal_st.retry_wait_s;
        }
    }
    if (sp_thermal_deferred_count > 0) should_drain = YES;
    os_unfair_lock_unlock(&sp_thermal_lock);
    if (shown_fps) sp_pool_shown(shown_late, shown_fps);
    if (disabled_reason != SP_PACER_DISABLE_NONE) sp_thermal_log_pacer_disabled(disabled_reason);
    if (fell_back) {
        sp_thermal_say([NSString stringWithFormat:@"display not following %d fps (on time %d/%d, early %d, late %d); falling back to %d fps for %.0f s",
                        fb_from, fb_on, SP_THERMAL_CADENCE_WINDOW, fb_early, fb_late, fb_to, retry_wait_s]);
    }
    if (retried_fps)
        sp_thermal_say([NSString stringWithFormat:@"trying %d fps again after %.0f s", retried_fps, retry_wait_s]);
    if (should_drain) sp_thermal_drain_deferred_async();
}

// Single-shot completion guard captured by addPresentedHandler:. Reports hardware presentedTime on
// normal presentation, or clears the drawable's pending slot on dealloc if skipped without firing.
__attribute__((visibility("hidden")))
@interface SPThermalPresentGuard : NSObject {
    uint64_t _gen;
    uint64_t _presentId;
    SPThermalDrawableToken *_token;
    _Atomic int _completed;
}
- (instancetype)initWithGen:(uint64_t)gen presentId:(uint64_t)presentId
                      token:(SPThermalDrawableToken *)token;
- (void)completeWithPresentedTime:(double)pt gpuEndTime:(double)gpuEndS;
@end

@implementation SPThermalPresentGuard
- (instancetype)initWithGen:(uint64_t)gen presentId:(uint64_t)presentId
                      token:(SPThermalDrawableToken *)token {
    if ((self = [super init])) {
        _gen = gen;
        _presentId = presentId;
        _token = token;
        atomic_init(&_completed, 0);
    }
    return self;
}
- (void)completeWithPresentedTime:(double)pt gpuEndTime:(double)gpuEndS {
    if (atomic_exchange_explicit(&_completed, 1, memory_order_acq_rel) != 0) return;
    sp_thermal_finish_present(_gen, _presentId, pt, gpuEndS, _token);
    _token = nil;
}
- (void)dealloc {
    if (atomic_exchange_explicit(&_completed, 1, memory_order_acq_rel) == 0)
        sp_thermal_finish_present(_gen, _presentId, 0.0, 0.0, _token);
}
@end

// FIFO entry owned exclusively by sp_thermal_present_queue() for future atTime: requests (and any
// subsequent drawables behind them) waiting for earlier in-flight drawables to finish presenting.
__attribute__((visibility("hidden")))
@interface SPThermalDeferredPresent : NSObject {
@public
    id<MTLDrawable> _drawable;
    id<MTLCommandBuffer> _cb;
    SPThermalDrawableToken *_token;
    sp_thermal_present_mode _mode;
    BOOL _explicitDur;
    double _value;
    uint64_t _gen;
}
- (instancetype)initWithDrawable:(id<MTLDrawable>)drawable cb:(id<MTLCommandBuffer>)cb
                           token:(SPThermalDrawableToken *)token
                            mode:(sp_thermal_present_mode)mode explicitDur:(BOOL)explicitDur
                           value:(double)value gen:(uint64_t)gen;
@end

@implementation SPThermalDeferredPresent
- (instancetype)initWithDrawable:(id<MTLDrawable>)drawable cb:(id<MTLCommandBuffer>)cb
                           token:(SPThermalDrawableToken *)token
                            mode:(sp_thermal_present_mode)mode explicitDur:(BOOL)explicitDur
                           value:(double)value gen:(uint64_t)gen {
    if ((self = [super init])) {
        _drawable = drawable;
        _cb = cb;
        _token = token;
        _mode = mode;
        _explicitDur = explicitDur;
        _value = value;
        _gen = gen;
    }
    return self;
}
@end

// Owned exclusively by sp_thermal_present_queue(); sp_thermal_deferred_count mirrors its count under
// sp_thermal_lock so completion callbacks never miss a newly appended item.
static NSMutableArray<SPThermalDeferredPresent *> *sp_thermal_deferred_queue;

static void sp_thermal_track_presented(id drawable, id<MTLCommandBuffer> cb,
                                       SPThermalDrawableToken *token, uint64_t gen,
                                       uint64_t present_id) {
    SPThermalPresentGuard *guard = [[SPThermalPresentGuard alloc] initWithGen:gen presentId:present_id
                                                                        token:token];
    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
        double gpu_end = 0.0;
        if (cb && [cb respondsToSelector:@selector(GPUEndTime)] &&
            cb.status == MTLCommandBufferStatusCompleted) {
            gpu_end = cb.GPUEndTime;
        }
        [guard completeWithPresentedTime:presented.presentedTime gpuEndTime:gpu_end];
    }];
}

static void sp_thermal_present_original(id<MTLDrawable> drawable, sp_thermal_present_mode mode,
                                        BOOL explicit_dur, double value) {
    if (mode == SP_THERMAL_PRESENT_AT_TIME)
        [drawable presentAtTime:value];
    else if (explicit_dur)
        [drawable presentAfterMinimumDuration:value];
    else
        [drawable present];
}

static void sp_thermal_present_paced(id<MTLDrawable> drawable, sp_thermal_pace_action action, double arg) {
    if (action == SP_THERMAL_PACE_PASSTHROUGH_AT_TIME)
        [drawable presentAtTime:arg];
    else
        [drawable presentAfterMinimumDuration:arg];
}

// Must be called with sp_thermal_lock held. Publishes the single atomic interception flag read on the
// render fast path so cap changes and deferred-queue transitions never produce a torn snapshot.
static void sp_thermal_sync_intercept_locked(void) {
    int has_cap = sp_thermal_started && sp_thermal_effective_fps(&sp_thermal_st) > 0 ? 1 : 0;
    int has_deferred = sp_thermal_deferred_count > 0 ? 1 : 0;
    atomic_store_explicit(&sp_thermal_intercept_active,
                          sp_thermal_should_intercept(has_cap, has_deferred),
                          memory_order_release);
}

// Runs exclusively on sp_thermal_present_queue(). Hands every ready (or orphaned) deferred FIFO entry
// to Metal in strict FIFO order and returns how many were presented. Callers commit the returned count
// via sp_thermal_commit_drain() only after any current drawable has also been handed to Metal, so
// sp_thermal_intercept_active cannot clear while a deferred or serialized present is still in flight.
static int sp_thermal_drain_deferred_items_on_q(void) {
    if (!sp_thermal_deferred_queue) return 0;
    int drained = 0;
    while (sp_thermal_deferred_queue.count > 0) {
        SPThermalDeferredPresent *item = sp_thermal_deferred_queue[0];
        BOOL can_track = [item->_drawable respondsToSelector:@selector(addPresentedHandler:)];
        BOOL orphaned = NO;
        sp_thermal_pace_action action = SP_THERMAL_PACE_DEFER;
        double arg = 0.0;
        uint64_t track_gen = 0;
        uint64_t track_id = 0;

        os_unfair_lock_lock(&sp_thermal_lock);
        if (!sp_thermal_started ||
            sp_thermal_timing_gen != item->_gen ||
            sp_thermal_effective_fps(&sp_thermal_st) <= 0) {
            orphaned = YES;
        } else {
            double now_s = (double)sp_thermal_now_ns() / 1e9;
            action = sp_thermal_schedule_present(&sp_thermal_st, item->_mode, item->_value, now_s,
                                                 0, can_track ? 1 : 0, &arg);
            if (action != SP_THERMAL_PACE_DEFER && can_track) {
                track_id = sp_thermal_begin_present(&sp_thermal_st);
                track_gen = sp_thermal_timing_gen;
            }
        }
        os_unfair_lock_unlock(&sp_thermal_lock);

        if (!orphaned && action == SP_THERMAL_PACE_DEFER) break;
        [sp_thermal_deferred_queue removeObjectAtIndex:0];
        if (orphaned) {
            if (item->_token) [item->_token retire];
            sp_thermal_present_original(item->_drawable, item->_mode, item->_explicitDur, item->_value);
        } else {
            if (track_id) sp_thermal_track_presented(item->_drawable, item->_cb, item->_token, track_gen, track_id);
            else if (item->_token) [item->_token retire];
            sp_thermal_present_paced(item->_drawable, action, arg);
        }
        drained++;
    }
    return drained;
}

static void sp_thermal_commit_drain(int drained) {
    if (drained <= 0) return;
    os_unfair_lock_lock(&sp_thermal_lock);
    sp_thermal_deferred_count = sp_thermal_deferred_count > drained ? sp_thermal_deferred_count - drained : 0;
    sp_thermal_sync_intercept_locked();
    os_unfair_lock_unlock(&sp_thermal_lock);
}

static void sp_thermal_drain_deferred_async(void) {
    dispatch_async(sp_thermal_present_queue(), ^{
        @autoreleasepool {
            int drained = sp_thermal_drain_deferred_items_on_q();
            sp_thermal_commit_drain(drained);
        }
    });
}

// Runs exclusively on sp_thermal_present_queue() from a committed command buffer's addScheduledHandler:.
static void sp_thermal_handle_scheduled_on_q(id<MTLDrawable> drawable, id<MTLCommandBuffer> cb,
                                             SPThermalDrawableToken *token, void *layer,
                                             sp_thermal_present_mode mode, BOOL explicit_dur, double value) {
    int drained = sp_thermal_drain_deferred_items_on_q();
    BOOL has_deferred = sp_thermal_deferred_queue && sp_thermal_deferred_queue.count > 0;
    BOOL can_track = [drawable respondsToSelector:@selector(addPresentedHandler:)];

    BOOL use_original = NO;
    sp_thermal_pace_action action = SP_THERMAL_PACE_AFTER_MIN_DURATION;
    double arg = 0.0;
    uint64_t track_gen = 0;
    uint64_t track_id = 0;
    uint64_t defer_gen = 0;

    os_unfair_lock_lock(&sp_thermal_lock);
    if (!sp_thermal_started ||
        layer != atomic_load_explicit(&sp_thermal_client_layer, memory_order_relaxed) ||
        sp_thermal_effective_fps(&sp_thermal_st) <= 0) {
        use_original = YES;
    } else {
        double now_s = (double)sp_thermal_now_ns() / 1e9;
        action = sp_thermal_schedule_present(&sp_thermal_st, mode, value, now_s,
                                             has_deferred ? 1 : 0, can_track ? 1 : 0, &arg);
        if (action == SP_THERMAL_PACE_DEFER) {
            sp_thermal_deferred_count = (sp_thermal_deferred_count > drained ? sp_thermal_deferred_count - drained : 0) + 1;
            drained = 0;
            sp_thermal_sync_intercept_locked();
            defer_gen = sp_thermal_timing_gen;
        } else if (can_track) {
            track_id = sp_thermal_begin_present(&sp_thermal_st);
            track_gen = sp_thermal_timing_gen;
        }
    }
    os_unfair_lock_unlock(&sp_thermal_lock);

    if (use_original) {
        // An uncap or layer swap may have occurred after the initial drain above stopped under the
        // previous cap; re-drain any remaining deferred drawables before presenting this drawable so
        // it can never overtake older FIFO entries.
        if (sp_thermal_deferred_queue && sp_thermal_deferred_queue.count > 0)
            drained += sp_thermal_drain_deferred_items_on_q();
        if (token) [token retire];
        sp_thermal_present_original(drawable, mode, explicit_dur, value);
        sp_thermal_commit_drain(drained);
    } else if (action == SP_THERMAL_PACE_DEFER) {
        if (!sp_thermal_deferred_queue) sp_thermal_deferred_queue = [NSMutableArray new];
        [sp_thermal_deferred_queue addObject:[[SPThermalDeferredPresent alloc] initWithDrawable:drawable
                                                                                             cb:cb
                                                                                          token:token
                                                                                           mode:mode
                                                                                    explicitDur:explicit_dur
                                                                                          value:value
                                                                                            gen:defer_gen]];
    } else {
        if (track_id) sp_thermal_track_presented(drawable, cb, token, track_gen, track_id);
        else if (token) [token retire];
        sp_thermal_present_paced(drawable, action, arg);
        sp_thermal_commit_drain(drained);
    }
}

// Must be called with sp_thermal_lock held. Returns YES if deferred items should be drained after unlock.
static BOOL sp_thermal_publish_locked(void) {
    BOOL should_drain = NO;
    int fps = sp_thermal_effective_fps(&sp_thermal_st);
    if (fps <= 0) {
        sp_thermal_timing_gen++;
        sp_thermal_reset_timing(&sp_thermal_st);
        sp_thermal_pacer_reset(&sp_thermal_pacer, 1);
        sp_thermal_cadence_reset(&sp_thermal_cadence);
        sp_thermal_clear_inflight_locked();
        sp_thermal_main_input_valid = NO;
        sp_thermal_main_was_held = NO;
        should_drain = sp_thermal_deferred_count > 0;
    } else if (fps != sp_thermal_last_published_fps) {
        // A thermal step, cap change, or display Hz transition resets pacer evaluation windows
        // without clearing a sticky session disable.
        sp_thermal_pacer_reset(&sp_thermal_pacer, 1);
        sp_thermal_cadence_reset(&sp_thermal_cadence);
    }
    sp_thermal_last_published_fps = fps;
    sp_screen_rate_want(sp_thermal_started ? sp_thermal_screen_rate(&sp_thermal_st) : 0);
    atomic_store_explicit(&sp_thermal_cap_pacing_active, (sp_thermal_started && fps > 0) ? 1 : 0, memory_order_release);
    atomic_store_explicit(&sp_thermal_cached_fps, fps, memory_order_relaxed);
    uint32_t packed_fps = fps > 0 ? (uint32_t)(fps > 0xFFFF ? 0xFFFF : fps) : 0u;
    uint32_t packed_thermal = (packed_fps > 0 && sp_thermal_is_thermal_capped(&sp_thermal_st)) ? 1u : 0u;
    atomic_store_explicit(&sp_thermal_cached_cap_packed, packed_fps | (packed_thermal << 16), memory_order_relaxed);
    atomic_store_explicit(&sp_thermal_cached_hz, sp_thermal_st.display_max_hz, memory_order_relaxed);
    int unlimited_cap = sp_thermal_unlimited_cap(sp_thermal_st.display_max_hz, sp_thermal_st.is_phone,
                                                 sp_thermal_st.phone_high_refresh);
    int auto_active = (sp_thermal_started && sp_thermal_is_automatic_active(&sp_thermal_st)) ? 1 : 0;
    atomic_store_explicit(&sp_thermal_auto_active, auto_active, memory_order_release);
    atomic_store_explicit(&sp_thermal_feature_active,
                          (sp_thermal_st.user_fps_cap > 0 || auto_active || sp_thermal_st.saver_enabled || unlimited_cap > 0) ? 1 : 0,
                          memory_order_relaxed);
    uint64_t deadline = 0;
    if (sp_thermal_st.cooldown_active) {
        deadline = sp_thermal_st.cooldown_since_ns + SP_THERMAL_COOLDOWN_NS;
        if (deadline == 0) deadline = 1;
    }
    atomic_store_explicit(&sp_thermal_cooldown_deadline_ns, deadline, memory_order_relaxed);
    sp_thermal_sync_intercept_locked();
    return should_drain;
}

static NSString *sp_thermal_transition_message(const sp_thermal_state *st, int new_fps) {
    const char *level = sp_thermal_level_name(st->level);
    if (st->thermal_cap > 0 && new_fps > 0 && new_fps < st->thermal_cap)
        return [NSString stringWithFormat:@"state %s -> %d fps (Frame Rate setting)", level, new_fps];
    if (st->thermal_cap == SP_THERMAL_RECOVERY_FPS)
        return [NSString stringWithFormat:@"state %s -> capping at %d fps (Thermal Saver recovery)", level, new_fps];
    if (st->thermal_cap > 0)
        return [NSString stringWithFormat:@"state %s -> capping at %d fps (Thermal Saver)", level, new_fps];
    if (new_fps > 0)
        return [NSString stringWithFormat:@"state %s -> %d fps (Thermal Saver released)", level, new_fps];
    return [NSString stringWithFormat:@"state %s -> uncapped (Thermal Saver released)", level];
}

// Re-evaluates Thermal Saver against the current NSProcessInfo thermal state and monotonic clock.
// Safe to call from any thread (notification queue, stats timer, or render thread). Samples monotonic
// time and thermalState outside sp_thermal_lock (zero ObjC calls under the unfair lock) and discards
// out-of-order stale samples via sp_thermal_last_poll_ns.
static void sp_thermal_poll(void) {
    @autoreleasepool {
        uint64_t now = sp_thermal_now_ns();
        sp_thermal_level level = sp_thermal_current_level();
        int lp = sp_thermal_current_low_power();
        sp_thermal_state snap;
        int thermal_changed = 0, lp_changed = 0, new_fps = 0;
        BOOL should_drain = NO;
        os_unfair_lock_lock(&sp_thermal_lock);
        if (sp_thermal_started && now >= sp_thermal_last_poll_ns) {
            sp_thermal_last_poll_ns = now;
            int prev_lp = sp_thermal_st.low_power_mode;
            lp_changed = sp_thermal_set_low_power_mode(&sp_thermal_st, lp);
            thermal_changed = sp_thermal_update(&sp_thermal_st, level, now);
            should_drain = sp_thermal_publish_locked();
            if (prev_lp && !lp && sp_thermal_effective_fps(&sp_thermal_st) == 40) {
                sp_thermal_cadence_ignore_for(&sp_thermal_cadence, (double)now / 1e9,
                                              SP_THERMAL_LOW_POWER_GRACE_S);
            }
            if (thermal_changed || lp_changed) {
                snap = sp_thermal_st;
                new_fps = sp_thermal_effective_fps(&snap);
            }
        }
        os_unfair_lock_unlock(&sp_thermal_lock);
        if (should_drain) sp_thermal_drain_deferred_async();
        if (lp_changed) {
            if (lp && sp_thermal_is_low_power_capped(&snap)) {
                sp_thermal_say(@"low power mode on -> 30 fps (40 fps paused)");
            } else if (!lp && new_fps == 40) {
                sp_thermal_say(@"low power mode off -> 40 fps (5 s cadence grace)");
            }
        }
        if (thermal_changed) sp_thermal_say(sp_thermal_transition_message(&snap, new_fps));
    }
}

static void sp_thermal_on_state_change(void) {
    sp_thermal_poll();
}

// Called on the main thread from sp_window_track_scene (spwindow.m) so moving a scene across displays
// updates the refresh ceiling even when the window's point size does not change. Returns after one
// relaxed atomic load when both settings are at their defaults, and takes no lock when Hz is unchanged.
static void sp_thermal_refresh_display_hz(void) {
    if (!atomic_load_explicit(&sp_thermal_feature_active, memory_order_relaxed)) return;
    int cached = atomic_load_explicit(&sp_thermal_cached_hz, memory_order_relaxed);
    if (!cached) return;
    // Throttle screen refresh queries to at most 2 Hz so active caps don't hit UIKit on every pump.
    static uint64_t last_check_ns;
    uint64_t now = sp_thermal_now_ns();
    if (now - last_check_ns < 500000000ULL) return;
    last_check_ns = now;
    int hz = sp_thermal_read_display_hz();
    if (hz == cached) return;
    sp_thermal_state snap;
    int changed = 0, new_fps = 0;
    BOOL should_drain = NO;
    os_unfair_lock_lock(&sp_thermal_lock);
    if (sp_thermal_started && hz != sp_thermal_st.display_max_hz) {
        changed = sp_thermal_set_display_hz(&sp_thermal_st, hz);
        should_drain = sp_thermal_publish_locked();
        if (changed) {
            snap = sp_thermal_st;
            new_fps = sp_thermal_effective_fps(&snap);
        }
    }
    os_unfair_lock_unlock(&sp_thermal_lock);
    if (should_drain) sp_thermal_drain_deferred_async();
    if (changed) sp_thermal_say(sp_thermal_transition_message(&snap, new_fps));
}

// Called on the main thread from -[NSView setLayer:] when the client replaces or removes its layer,
// so a drawable from the departing layer cannot mutate timing state after the swap.
static void sp_thermal_detach_layer(CALayer *old) {
    if (!old) return;
    BOOL should_drain = NO;
    os_unfair_lock_lock(&sp_thermal_lock);
    if (atomic_load_explicit(&sp_thermal_client_layer, memory_order_relaxed) == (__bridge void *)old) {
        atomic_store_explicit(&sp_thermal_client_layer, NULL, memory_order_relaxed);
        sp_thermal_timing_gen++;
        sp_thermal_reset_timing(&sp_thermal_st);
        sp_thermal_pacer_reset(&sp_thermal_pacer, 1);
        sp_thermal_cadence_reset(&sp_thermal_cadence);
        sp_thermal_clear_inflight_locked();
        sp_thermal_main_input_valid = NO;
        sp_thermal_main_was_held = NO;
        should_drain = sp_thermal_deferred_count > 0;
    }
    os_unfair_lock_unlock(&sp_thermal_lock);
    if (should_drain) sp_thermal_drain_deferred_async();
}

// Resolves configured settings outside sp_thermal_lock (avoids holding os_unfair_lock across cfprefsd).
// On visionOS Settings hides these controls, so persisted defaults are ignored and only dev env
// overrides (SP_FPS_CAP, SP_THERMAL_SAVER) apply.
static void sp_thermal_read_config(int *cap_out, const char **cap_src, int *saver_out, const char **saver_src) {
#if TARGET_OS_VISION
    int64_t saved_cap = 0;
    int saved_saver = 0;
#else
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    int64_t saved_cap = (int64_t)[defaults integerForKey:@SP_FPS_CAP_KEY];
    int saved_saver = [defaults boolForKey:@SP_THERMAL_SAVER_KEY] ? 1 : 0;
#endif
    *cap_out = sp_thermal_resolve_fps_cap(getenv("SP_FPS_CAP"), saved_cap, cap_src);
    *saver_out = sp_thermal_resolve_saver(getenv("SP_THERMAL_SAVER"), saved_saver, saver_src);
}

// Called from sp_hover_attach when SP_HOVER_OFF=1 disables present hooks, so logs note why an active
// Frame Rate cap or Thermal Saver setting is not taking effect.
static void sp_thermal_note_hover_off(void) {
    static BOOL noted;
    if (noted) return;
    noted = YES;
    int cap = 0, saver = 0;
    const char *cap_src = NULL, *saver_src = NULL;
    sp_thermal_read_config(&cap, &cap_src, &saver, &saver_src);
    if (cap != 0 || saver)
        sp_thermal_say(@"frame rate cap and Thermal Saver inactive (SP_HOVER_OFF)");
}

// Something of iOS's went over the game, or is gone: the two-finger menu, or whatever makes the scene inactive while
// the game goes on drawing.
static void sp_thermal_covered(sp_thermal_covers what, BOOL up) {
    os_unfair_lock_lock(&sp_thermal_lock);
    sp_thermal_cadence_cover(&sp_thermal_cadence, what, up, (double)sp_thermal_now_ns() / 1e9);
    os_unfair_lock_unlock(&sp_thermal_lock);
}

#if !TARGET_OS_VISION
static void sp_thermal_menu(BOOL up) { sp_thermal_covered(SP_THERMAL_COVER_MENU, up); }  // spevent.m
#endif

static void sp_thermal_watch_scene(void) {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:@"UISceneWillDeactivateNotification" object:nil queue:nil
                usingBlock:^(NSNotification *note) { (void)note; sp_thermal_covered(SP_THERMAL_COVER_INACTIVE, YES); }];
    [nc addObserverForName:@"UISceneDidActivateNotification" object:nil queue:nil
                usingBlock:^(NSNotification *note) { (void)note; sp_thermal_covered(SP_THERMAL_COVER_INACTIVE, NO); }];
}

// Called on the main thread from sp_hover_attach whenever the client attaches (or replaces, after
// backgrounding) its CAMetalLayer. Initializes settings on the first attach so changes made on the
// start screen's Settings sheet apply immediately to the game started next.
static void sp_thermal_attach_layer(CALayer *layer) {
    int is_phone = 0, high_refresh = 0;
    sp_thermal_device_caps(&is_phone, &high_refresh);
    int hz = sp_thermal_read_display_hz();
    int max_drawables = 3;
    if ([layer respondsToSelector:@selector(maximumDrawableCount)]) {
        NSInteger md = [[layer valueForKey:@"maximumDrawableCount"] integerValue];
        if (md >= 2 && md <= 8) max_drawables = (int)md;
    }
    int cap = 0, saver = 0;
    const char *cap_src = NULL, *saver_src = NULL;
    if (!sp_thermal_started) sp_thermal_read_config(&cap, &cap_src, &saver, &saver_src);
    uint64_t now = sp_thermal_now_ns();
    sp_thermal_level init_level = sp_thermal_current_level();
    int init_lp = sp_thermal_current_low_power();

    sp_thermal_state snap;
    BOOL first_start = NO;
    BOOL should_drain = NO;
    int hz_changed = 0;
    os_unfair_lock_lock(&sp_thermal_lock);
    // Publish layer identity and reset timing state (bumping generation) together under the lock.
    atomic_store_explicit(&sp_thermal_client_layer, (__bridge void *)layer, memory_order_relaxed);
    sp_thermal_timing_gen++;
    sp_thermal_reset_timing(&sp_thermal_st);
    sp_thermal_pacer_reset(&sp_thermal_pacer, 1);
    sp_thermal_cadence_reset(&sp_thermal_cadence);
    sp_thermal_clear_inflight_locked();
    sp_thermal_max_drawables = max_drawables;
    sp_thermal_main_input_valid = NO;
    sp_thermal_main_was_held = NO;
    should_drain = sp_thermal_deferred_count > 0;
    if (!sp_thermal_started) {
        sp_thermal_cap_mode = sp_thermal_parse_cap_queue_mode(getenv("SP_CAP_QUEUE"));
        int init_held = sp_thermal_cap_mode == SP_CAP_QUEUE_ON ? 1 : 0;
        atomic_store_explicit(&sp_thermal_cap_queue_holding, init_held, memory_order_release);
        sp_thermal_latency.was_held = init_held;
#if !TARGET_OS_VISION
        if (sp_thermal_live_cap_set) {
            cap = sp_thermal_live_cap;
            cap_src = "quick control";
            sp_thermal_cap_from_env = NO;
        } else {
            sp_thermal_cap_from_env = (cap_src && strcmp(cap_src, "SP_FPS_CAP") == 0);
        }
        if (sp_thermal_live_saver_set) {
            saver = sp_thermal_live_saver;
            saver_src = "quick control";
            sp_thermal_saver_from_env = NO;
        } else {
            sp_thermal_saver_from_env = (saver_src && strcmp(saver_src, "SP_THERMAL_SAVER") == 0);
        }
#endif
        sp_thermal_init(&sp_thermal_st, cap, saver, init_level, hz);
        sp_thermal_set_device_caps(&sp_thermal_st, is_phone, high_refresh);
        sp_thermal_set_low_power_mode(&sp_thermal_st, init_lp);
        sp_thermal_auto_init(&sp_thermal_auto, (double)now / 1e9);
        sp_thermal_auto_gen++;
        sp_thermal_last_poll_ns = now;
        sp_thermal_started = YES;
        if (sp_thermal_publish_locked()) should_drain = YES;
        snap = sp_thermal_st;
        first_start = YES;
    } else {
        sp_thermal_set_device_caps(&sp_thermal_st, is_phone, high_refresh);
        sp_thermal_set_low_power_mode(&sp_thermal_st, init_lp);
        hz_changed = sp_thermal_set_display_hz(&sp_thermal_st, hz);
        if (sp_thermal_publish_locked()) should_drain = YES;
        if (hz_changed) snap = sp_thermal_st;
    }
    os_unfair_lock_unlock(&sp_thermal_lock);
    if (should_drain) sp_thermal_drain_deferred_async();

    if (first_start) {
        static dispatch_once_t once;  // a test starts it more than once
        dispatch_once(&once, ^{ sp_thermal_watch_scene(); });
        int eff = sp_thermal_effective_fps(&snap);
        NSString *cap_str = cap == SP_FPS_CAP_AUTO
            ? [NSString stringWithFormat:@"Automatic (%s)", cap_src]
            : (cap > 0 ? [NSString stringWithFormat:@"%d fps (%s)", cap, cap_src]
                       : [NSString stringWithFormat:@"Unlimited (%s)", cap_src]);
        NSString *saver_str = [NSString stringWithFormat:@"%s (%s)", saver ? "on" : "off", saver_src];
        NSString *startup_msg;
        if (snap.thermal_cap > 0) {
            startup_msg = [NSString stringWithFormat:@"frame rate cap %@, Thermal Saver %@, display %d Hz -> capping at %d fps (state %s)",
                           cap_str, saver_str, hz, eff, sp_thermal_level_name(snap.level)];
        } else if (cap == SP_FPS_CAP_AUTO && !sp_thermal_is_automatic_active(&snap)) {
            startup_msg = [NSString stringWithFormat:@"frame rate cap %@, Thermal Saver %@, display %d Hz -> Unlimited (ProMotion iPhone required)",
                           cap_str, saver_str, hz];
        } else if (cap <= 0 && eff > 0) {
            startup_msg = [NSString stringWithFormat:@"frame rate cap %@, Thermal Saver %@, display %d Hz -> holding %d fps ceiling on iPhone",
                           cap_str, saver_str, hz, eff];
        } else {
            startup_msg = [NSString stringWithFormat:@"frame rate cap %@, Thermal Saver %@, display %d Hz",
                           cap_str, saver_str, hz];
        }
        sp_thermal_say(startup_msg);
    } else {
        if (hz_changed) sp_thermal_say(sp_thermal_transition_message(&snap, sp_thermal_effective_fps(&snap)));
        sp_thermal_poll();
    }
}

// Effective cap for spstats.m's state summary (0 when uncapped or before the game attaches a layer).
static int sp_thermal_current_effective_fps(void) {
    return atomic_load_explicit(&sp_thermal_cached_fps, memory_order_relaxed);
}

#if !TARGET_OS_VISION
// Atomic lock-free snapshot of active cap FPS (0 when uncapped) and whether Thermal Saver owns it (sphud.m).
static int sp_thermal_current_cap_info(int *thermal_capped_out) {
    uint32_t packed = atomic_load_explicit(&sp_thermal_cached_cap_packed, memory_order_relaxed);
    int fps = (int)(packed & 0xFFFFu);
    if (thermal_capped_out) *thermal_capped_out = (fps > 0 && (packed >> 16) != 0) ? 1 : 0;
    return fps;
}
#endif

static void sp_thermal_check_cooldown(void) {
    uint64_t deadline = atomic_load_explicit(&sp_thermal_cooldown_deadline_ns, memory_order_relaxed);
    if (__builtin_expect(deadline != 0, 0) && sp_thermal_now_ns() >= deadline) sp_thermal_poll();
}

#if !TARGET_OS_VISION
// Main-thread snapshot for the touch edit menu's Display submenu (spevent.m). Refreshes effective
// display Hz (even while both settings are at their defaults) so moving between built-in and external
// displays always presents accurate Frame Rate options, and surfaces SP_HOVER_OFF inactivity and dev
// env overrides cleanly.
static void sp_thermal_quick_status(int *user_cap_out, int *saver_on_out, int *effective_fps_out,
                                    int *thermal_cap_out, int *low_power_capped_out,
                                    int *inactive_out, int *cap_env_out, int *saver_env_out,
                                    int *options_out, int options_capacity, int *option_count_out) {
    sp_thermal_check_cooldown();
    int hz = sp_thermal_read_display_hz();
    int lp = sp_thermal_current_low_power();
    int user_cap = 0, saver_on = 0, eff = 0, thermal_cap = 0, lp_capped = 0;
    int inactive = getenv("SP_HOVER_OFF") != NULL ? 1 : 0;
    int cap_env = 0, saver_env = 0;
    BOOL started = NO, should_drain = NO;
    BOOL live_cap_set = NO, live_saver_set = NO;
    int live_cap = 0, live_saver = 0;
    int hz_changed = 0;
    sp_thermal_state snap;

    os_unfair_lock_lock(&sp_thermal_lock);
    started = sp_thermal_started;
    if (started) {
        if (hz != sp_thermal_st.display_max_hz) {
            hz_changed = sp_thermal_set_display_hz(&sp_thermal_st, hz);
            should_drain = sp_thermal_publish_locked();
        }
        if (lp != sp_thermal_st.low_power_mode) {
            int prev_lp = sp_thermal_st.low_power_mode;
            sp_thermal_set_low_power_mode(&sp_thermal_st, lp);
            if (sp_thermal_publish_locked()) should_drain = YES;
            if (prev_lp && !lp && sp_thermal_effective_fps(&sp_thermal_st) == 40) {
                sp_thermal_cadence_ignore_for(&sp_thermal_cadence, (double)sp_thermal_now_ns() / 1e9,
                                              SP_THERMAL_LOW_POWER_GRACE_S);
            }
        }
        user_cap = (sp_thermal_st.user_fps_cap == SP_FPS_CAP_AUTO && !sp_thermal_is_automatic_active(&sp_thermal_st))
                       ? 0
                       : sp_thermal_st.user_fps_cap;
        saver_on = sp_thermal_st.saver_enabled;
        eff = sp_thermal_effective_fps(&sp_thermal_st);
        thermal_cap = sp_thermal_is_thermal_capped(&sp_thermal_st) ? sp_thermal_st.thermal_cap : 0;
        lp_capped = sp_thermal_is_low_power_capped(&sp_thermal_st);
        hz = sp_thermal_st.display_max_hz;
        cap_env = sp_thermal_cap_from_env ? 1 : 0;
        saver_env = sp_thermal_saver_from_env ? 1 : 0;
        if (hz_changed) snap = sp_thermal_st;
    } else {
        live_cap_set = sp_thermal_live_cap_set;
        live_cap = sp_thermal_live_cap;
        live_saver_set = sp_thermal_live_saver_set;
        live_saver = sp_thermal_live_saver;
    }
    os_unfair_lock_unlock(&sp_thermal_lock);

    if (should_drain) sp_thermal_drain_deferred_async();
    if (hz_changed) sp_thermal_say(sp_thermal_transition_message(&snap, sp_thermal_effective_fps(&snap)));

    if (!started) {
        const char *cap_src = NULL, *saver_src = NULL;
        sp_thermal_read_config(&user_cap, &cap_src, &saver_on, &saver_src);
        if (live_cap_set) {
            user_cap = live_cap;
            cap_env = 0;
        } else {
            cap_env = (cap_src && strcmp(cap_src, "SP_FPS_CAP") == 0) ? 1 : 0;
        }
        if (live_saver_set) {
            saver_on = live_saver;
            saver_env = 0;
        } else {
            saver_env = (saver_src && strcmp(saver_src, "SP_THERMAL_SAVER") == 0) ? 1 : 0;
        }
        int is_phone = 0;
        sp_thermal_device_caps(&is_phone, NULL);
        if (user_cap == SP_FPS_CAP_AUTO && !(is_phone && hz >= 120)) user_cap = 0;
        lp_capped = (lp && is_phone && hz >= 120 && user_cap == 40) ? 1 : 0;
        eff = lp_capped ? 30 : (user_cap == SP_FPS_CAP_AUTO ? 0 : user_cap);
        thermal_cap = 0;
    }

    if (user_cap_out) *user_cap_out = user_cap;
    if (saver_on_out) *saver_on_out = saver_on;
    if (effective_fps_out) *effective_fps_out = eff;
    if (thermal_cap_out) *thermal_cap_out = thermal_cap;
    if (low_power_capped_out) *low_power_capped_out = lp_capped;
    if (inactive_out) *inactive_out = inactive;
    if (cap_env_out) *cap_env_out = cap_env;
    if (saver_env_out) *saver_env_out = saver_env;
    if (options_out && options_capacity > 0) {
        int is_phone = 0;
        sp_thermal_device_caps(&is_phone, NULL);
        int n = sp_thermal_cap_options(hz, is_phone, (int64_t)user_cap, options_out, options_capacity);
        if (option_count_out) *option_count_out = n;
    } else if (option_count_out) {
        *option_count_out = 0;
    }
}

// Live mid-session Frame Rate cap change from the touch edit menu: persists to NSUserDefaults and
// re-evaluates spthermal's active cap immediately with zero restart.
static void sp_thermal_apply_user_fps_cap(int cap) {
    int norm = sp_thermal_normalize_fps_cap((int64_t)cap);
    sp_qc_persist_fps_cap(NSUserDefaults.standardUserDefaults, (int64_t)norm, @SP_FPS_CAP_KEY);
    int hz = sp_thermal_read_display_hz();
    uint64_t now = sp_thermal_now_ns();
    BOOL has_env = sp_thermal_parse_env_fps_cap(getenv("SP_FPS_CAP")) != -1;

    sp_thermal_state snap;
    BOOL started = NO, should_drain = NO;
    int prev_eff = 0, new_eff = 0;
    os_unfair_lock_lock(&sp_thermal_lock);
    sp_thermal_live_cap_set = YES;
    sp_thermal_live_cap = norm;
    sp_thermal_cap_from_env = NO;
    started = sp_thermal_started;
    if (started) {
        prev_eff = sp_thermal_effective_fps(&sp_thermal_st);
        sp_thermal_set_display_hz(&sp_thermal_st, hz);
        sp_thermal_set_user_fps_cap(&sp_thermal_st, (int64_t)norm);
        sp_thermal_auto_init(&sp_thermal_auto, (double)now / 1e9);
        sp_thermal_auto_gen++;
        sp_thermal_cadence_reset(&sp_thermal_cadence);
        new_eff = sp_thermal_effective_fps(&sp_thermal_st);
        should_drain = sp_thermal_publish_locked();
        if (prev_eff != new_eff && sp_thermal_deferred_count > 0)
            should_drain = YES;
        snap = sp_thermal_st;
    }
    os_unfair_lock_unlock(&sp_thermal_lock);
    if (should_drain) sp_thermal_drain_deferred_async();

    NSString *cap_str = sp_qc_fps_option_title(norm);
    const char *env_note = has_env ? ", SP_FPS_CAP override at next launch" : "";
    if (started) {
        if (sp_thermal_is_thermal_capped(&snap)) {
            sp_thermal_say([NSString stringWithFormat:@"quick control: frame rate cap %@ (active cap %d fps, Thermal Saver%s)",
                            cap_str, new_eff, env_note]);
        } else {
            sp_thermal_say([NSString stringWithFormat:@"quick control: frame rate cap %@ (display %d Hz%s)",
                            cap_str, snap.display_max_hz, env_note]);
        }
    } else {
        sp_thermal_say([NSString stringWithFormat:@"quick control: frame rate cap %@ (saved%s%s)",
                        cap_str, getenv("SP_HOVER_OFF") ? ", inactive: SP_HOVER_OFF" : "", env_note]);
    }
}

// Live mid-session Thermal Saver toggle from the touch edit menu: persists to NSUserDefaults and
// re-evaluates spthermal immediately at the device's current thermal state with zero restart.
static void sp_thermal_apply_saver_enabled(BOOL enabled) {
    sp_qc_persist_saver(NSUserDefaults.standardUserDefaults, enabled, @SP_THERMAL_SAVER_KEY);
    int hz = sp_thermal_read_display_hz();
    uint64_t now = sp_thermal_now_ns();
    sp_thermal_level level = sp_thermal_current_level();
    BOOL has_env = sp_thermal_parse_env_bool(getenv("SP_THERMAL_SAVER")) >= 0;

    sp_thermal_state snap;
    BOOL started = NO, should_drain = NO;
    int prev_eff = 0, new_eff = 0;
    os_unfair_lock_lock(&sp_thermal_lock);
    sp_thermal_live_saver_set = YES;
    sp_thermal_live_saver = enabled ? 1 : 0;
    sp_thermal_saver_from_env = NO;
    started = sp_thermal_started;
    if (started) {
        prev_eff = sp_thermal_effective_fps(&sp_thermal_st);
        uint64_t use_now = now;
        sp_thermal_level use_level = level;
        if (now >= sp_thermal_last_poll_ns) {
            sp_thermal_last_poll_ns = now;
        } else {
            use_now = sp_thermal_last_poll_ns;
            use_level = sp_thermal_st.level;
        }
        sp_thermal_set_display_hz(&sp_thermal_st, hz);
        sp_thermal_set_saver_enabled(&sp_thermal_st, enabled ? 1 : 0, use_level, use_now);
        new_eff = sp_thermal_effective_fps(&sp_thermal_st);
        should_drain = sp_thermal_publish_locked();
        if (prev_eff != new_eff && sp_thermal_deferred_count > 0)
            should_drain = YES;
        snap = sp_thermal_st;
    }
    os_unfair_lock_unlock(&sp_thermal_lock);
    if (should_drain) sp_thermal_drain_deferred_async();

    const char *env_note = has_env ? ", SP_THERMAL_SAVER override at next launch" : "";
    if (started) {
        NSString *eff_str = sp_qc_fps_option_title(new_eff);
        if (enabled && snap.thermal_cap > 0) {
            sp_thermal_say([NSString stringWithFormat:@"quick control: Thermal Saver on (state %s -> active cap %d fps%s)",
                            sp_thermal_level_name(snap.level), new_eff, env_note]);
        } else if (enabled) {
            sp_thermal_say([NSString stringWithFormat:@"quick control: Thermal Saver on (state %s, active cap %@%s)",
                            sp_thermal_level_name(snap.level), eff_str, env_note]);
        } else {
            sp_thermal_say([NSString stringWithFormat:@"quick control: Thermal Saver off (active cap %@%s)",
                            eff_str, env_note]);
        }
    } else {
        sp_thermal_say([NSString stringWithFormat:@"quick control: Thermal Saver %s (saved%s%s)",
                        enabled ? "on" : "off", getenv("SP_HOVER_OFF") ? ", inactive: SP_HOVER_OFF" : "", env_note]);
    }
}
#endif

// Drains any deferred frame-paced drawables synchronously before backgrounding so none call
// -[MTLDrawable present*] after sceneDidEnterBackground: returns, and resets pacing state so
// the first frame after foreground resume isn't skewed by the background pause.
static void sp_thermal_flush_for_background(void) {
    if (!atomic_load_explicit(&sp_thermal_feature_active, memory_order_acquire) &&
        !atomic_load_explicit(&sp_thermal_intercept_active, memory_order_acquire))
        return;
    double now_s = (double)sp_thermal_now_ns() / 1e9;
    BOOL should_drain = NO;
    os_unfair_lock_lock(&sp_thermal_lock);
    if (sp_thermal_started) {
        sp_thermal_timing_gen++;
        sp_thermal_reset_timing(&sp_thermal_st);
        sp_thermal_pacer_reset(&sp_thermal_pacer, 1);
        sp_thermal_cadence_reset(&sp_thermal_cadence);
        sp_thermal_auto_set_paused(&sp_thermal_auto, 1, now_s);
        sp_thermal_clear_inflight_locked();
        sp_thermal_main_input_valid = NO;
        sp_thermal_main_was_held = NO;
        should_drain = sp_thermal_deferred_count > 0;
        sp_thermal_sync_intercept_locked();
    }
    os_unfair_lock_unlock(&sp_thermal_lock);
    if (should_drain) {
        dispatch_sync(sp_thermal_present_queue(), ^{
            @autoreleasepool {
                int drained = sp_thermal_drain_deferred_items_on_q();
                sp_thermal_commit_drain(drained);
            }
        });
    }
}

// Called on the main thread at the top of -[NSApplication nextEventMatchingMask:...] (spevent.m).
// Uncapped fast path is one relaxed atomic load with zero locks or syscalls. While capped, runs at
// most once per frame boundary (the first pump on main after main's nextDrawable returned a
// client-layer drawable): holds briefly when SP_CAP_QUEUE is active (1 or ab held window), measures
// any sleep overshoot, and records the input-sample timestamp for the upcoming drawable.
static void sp_thermal_pace_frame_start(void) {
    if (__builtin_expect(!atomic_load_explicit(&sp_thermal_cap_pacing_active, memory_order_relaxed), 1))
        return;
    if (!pthread_main_np() || sp_in_uikit || sp_gpu_is_paused()) return;
    if (!atomic_load_explicit(&sp_loading_presented, memory_order_relaxed)) return;

    uint64_t seq = atomic_load_explicit(&sp_thermal_drawable_seq, memory_order_acquire);
    if (seq == sp_thermal_last_paced_seq) return;
    sp_thermal_last_paced_seq = seq;

    BOOL holding = atomic_load_explicit(&sp_thermal_cap_queue_holding, memory_order_acquire) != 0;
    double hold_s = 0.0;
    sp_thermal_pacer_disable_reason disabled_reason = SP_PACER_DISABLE_NONE;
    if (holding) {
        double now_s = (double)sp_thermal_now_ns() / 1e9;
        os_unfair_lock_lock(&sp_thermal_lock);
        int eff = sp_thermal_started ? sp_thermal_effective_fps(&sp_thermal_st) : 0;
        if (eff > 0 && !sp_thermal_pacer.disabled) {
            double step_s = sp_thermal_cadence_step(eff, sp_thermal_st.display_max_hz);
            double oldest_age = 0.0;
            for (int i = 0; i < SP_THERMAL_INFLIGHT_SLOTS; i++) {
                if (sp_thermal_inflight_slots[i].id != 0 && now_s > sp_thermal_inflight_slots[i].created_s) {
                    double age = now_s - sp_thermal_inflight_slots[i].created_s;
                    if (age > oldest_age) oldest_age = age;
                }
            }
            if (sp_thermal_pacer_check_inflight(&sp_thermal_pacer, sp_thermal_inflight_drawables,
                                                sp_thermal_max_drawables, oldest_age,
                                                now_s, sp_thermal_st.last_presented_s, step_s)) {
                disabled_reason = sp_thermal_pacer.disable_reason;
                atomic_store_explicit(&sp_thermal_cap_queue_holding, 0, memory_order_release);
            } else {
                hold_s = sp_thermal_pacer_hold_duration(&sp_thermal_pacer, now_s,
                                                        sp_thermal_st.last_presented_s,
                                                        sp_thermal_inflight_drawables,
                                                        sp_thermal_max_drawables, step_s);
            }
        }
        os_unfair_lock_unlock(&sp_thermal_lock);
        if (disabled_reason != SP_PACER_DISABLE_NONE) sp_thermal_log_pacer_disabled(disabled_reason);
    }

    double actual_hold_s = 0.0;
    double overshoot_s = 0.0;
    if (hold_s > 0.0) {
        uint64_t before_ns = sp_thermal_now_ns();
        sp_thermal_sleep_seconds(hold_s);
        uint64_t after_ns = sp_thermal_now_ns();
        actual_hold_s = after_ns > before_ns ? (double)(after_ns - before_ns) / 1e9 : 0.0;
        overshoot_s = actual_hold_s > hold_s ? (actual_hold_s - hold_s) : 0.0;
    }

    uint64_t input_ns = sp_thermal_now_ns();
    os_unfair_lock_lock(&sp_thermal_lock);
    if (hold_s > 0.0) sp_thermal_pacer_on_hold(&sp_thermal_pacer, overshoot_s);
    sp_thermal_latency_record_hold(&sp_thermal_latency, actual_hold_s * 1000.0);
    sp_thermal_main_input_ns = input_ns;
    sp_thermal_main_input_valid = YES;
    sp_thermal_main_was_held = actual_hold_s > 0.0 ? YES : NO;
    os_unfair_lock_unlock(&sp_thermal_lock);
}

// Called from spgpu.m right after -[CAMetalLayer nextDrawable] returns a non-nil drawable.
// Uncapped fast path is one relaxed atomic load. While capped, ties main's input timestamp and
// nextDrawable wait directly to `drawable` via an associated SPThermalDrawableToken and advances
// main's frame-boundary sequence so the next event pump on main starts a new frame.
static void sp_thermal_on_next_drawable(id layer, id drawable, uint64_t nd_ns) {
    if (__builtin_expect(!atomic_load_explicit(&sp_thermal_cap_pacing_active, memory_order_relaxed), 1))
        return;
    if (!layer || !drawable) return;
    if ((__bridge void *)layer != atomic_load_explicit(&sp_thermal_client_layer, memory_order_relaxed))
        return;

    uint64_t gen = 0, tok_id = 0;
    double input_s = 0.0;
    double nd_s = (double)nd_ns / 1e9;
    BOOL was_held = NO;
    double now_s = atomic_load_explicit(&sp_thermal_cap_queue_holding, memory_order_relaxed)
                   ? (double)sp_thermal_now_ns() / 1e9 : 0.0;
    os_unfair_lock_lock(&sp_thermal_lock);
    gen = sp_thermal_timing_gen;
    if (sp_thermal_main_input_valid) {
        input_s = (double)sp_thermal_main_input_ns / 1e9;
        was_held = sp_thermal_main_was_held;
        sp_thermal_main_input_valid = NO;
        sp_thermal_main_was_held = NO;
    }
    sp_thermal_inflight_drawables++;
    if (now_s > 0.0) {
        tok_id = ++sp_thermal_next_token_id;
        if (tok_id == 0) tok_id = ++sp_thermal_next_token_id;
        for (int i = 0; i < SP_THERMAL_INFLIGHT_SLOTS; i++) {
            if (sp_thermal_inflight_slots[i].id == 0) {
                sp_thermal_inflight_slots[i].id = tok_id;
                sp_thermal_inflight_slots[i].created_s = now_s;
                break;
            }
        }
    }
    os_unfair_lock_unlock(&sp_thermal_lock);

    SPThermalDrawableToken *tok = [[SPThermalDrawableToken alloc] initWithGen:gen tokenId:tok_id
                                                                       inputS:input_s ndS:nd_s
                                                                      wasHeld:was_held];
    objc_setAssociatedObject(drawable, &sp_thermal_drawable_key, tok, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (pthread_main_np()) {
        atomic_fetch_add_explicit(&sp_thermal_drawable_seq, 1, memory_order_release);
    }
}

// Called from spgpu.m when nextDrawable returns nil while foreground-active and capped.
static void sp_thermal_note_drawable_starvation(void) {
    if (__builtin_expect(!atomic_load_explicit(&sp_thermal_cap_pacing_active, memory_order_relaxed), 1))
        return;
    sp_thermal_pacer_disable_reason disabled_reason = SP_PACER_DISABLE_NONE;
    os_unfair_lock_lock(&sp_thermal_lock);
    if (sp_thermal_cap_mode != SP_CAP_QUEUE_OFF && sp_thermal_pacer_on_starvation(&sp_thermal_pacer)) {
        disabled_reason = sp_thermal_pacer.disable_reason;
        atomic_store_explicit(&sp_thermal_cap_queue_holding, 0, memory_order_release);
    }
    os_unfair_lock_unlock(&sp_thermal_lock);
    if (disabled_reason != SP_PACER_DISABLE_NONE) sp_thermal_log_pacer_disabled(disabled_reason);
}

// Called once per stats window from spstats.m (background thread). Detaches samples under
// sp_thermal_lock (flips SP_CAP_QUEUE=ab cleanly at the window boundary unless disabled), then
// sorts and formats outside the lock so main and present threads are never blocked by qsort.
static BOOL sp_thermal_take_latency_line(char *out, size_t size) {
    if (!out || size == 0) return NO;
    sp_thermal_latency_stats snap;
    os_unfair_lock_lock(&sp_thermal_lock);
    int cur_held = atomic_load_explicit(&sp_thermal_cap_queue_holding, memory_order_relaxed);
    int next_held = cur_held;
    if (sp_thermal_pacer.disabled) {
        next_held = 0;
        atomic_store_explicit(&sp_thermal_cap_queue_holding, 0, memory_order_release);
    } else if (sp_thermal_cap_mode == SP_CAP_QUEUE_AB && sp_thermal_latency.count > 0) {
        next_held = cur_held ? 0 : 1;
        atomic_store_explicit(&sp_thermal_cap_queue_holding, next_held, memory_order_release);
        sp_thermal_pacer_reset(&sp_thermal_pacer, 1);
    }
    sp_thermal_latency_detach(&sp_thermal_latency, &snap, next_held);
    os_unfair_lock_unlock(&sp_thermal_lock);

    double med = 0.0, p95 = 0.0, med_hold = 0.0;
    int n = sp_thermal_latency_summarize(&snap, &med, &p95, &med_hold);
    if (n <= 0) return NO;
    snprintf(out, size, "cap latency: %s, median %.1f ms, p95 %.1f ms, hold %.1f ms (%d frames)",
             snap.was_held ? "held" : "not held", med, p95, med_hold, n);
    return YES;
}

// The window's shown frames so far, and how many of them were late, without starting the count again (spclock.m).
static void sp_thermal_shown_peek(int *late, int *shown) {
    os_unfair_lock_lock(&sp_thermal_lock);
    sp_thermal_shown_stats s = sp_thermal_shown;
    os_unfair_lock_unlock(&sp_thermal_lock);
    *late = s.one_late + s.later;
    *shown = s.on_time + s.early + *late;
}

// Called once per stats window from spstats.m (background thread), separate from `cap latency:`.
// Reports actual shown-frame gap buckets (on time, early, one refresh late, later) while a cap is on.
static BOOL sp_thermal_take_shown_line(char *out, size_t size) {
    if (!out || size == 0) return NO;
    sp_thermal_shown_stats snap;
    os_unfair_lock_lock(&sp_thermal_lock);
    sp_thermal_shown_detach(&sp_thermal_shown, &snap);
    os_unfair_lock_unlock(&sp_thermal_lock);
    int total = snap.on_time + snap.early + snap.one_late + snap.later;
    if (total <= 0) return NO;
    snprintf(out, size, "cap shown: %d fps, on time %d, early %d, 1 late %d, later %d (%d gaps)",
             snap.target_fps, snap.on_time, snap.early, snap.one_late, snap.later, total);
    return YES;
}

// Lock-free check for spstats.m: 1 only when Automatic is active on a 120 Hz ProMotion iPhone.
static int sp_thermal_auto_wanted(void) {
    return atomic_load_explicit(&sp_thermal_auto_active, memory_order_relaxed);
}

// Called from sp_stats_frame on each client-layer present. Single predicted-not-taken atomic load
// when Automatic is not active; otherwise counts >19 ms late frames and >500 ms loading/stall gaps.
static void sp_thermal_note_present_gap(uint64_t gap_ns) {
    if (__builtin_expect(!atomic_load_explicit(&sp_thermal_auto_active, memory_order_relaxed), 1))
        return;
    if (gap_ns > SP_THERMAL_AUTO_STALL_NS) {
        atomic_fetch_add_explicit(&sp_thermal_auto_stalls, 1, memory_order_relaxed);
    } else if (gap_ns > SP_THERMAL_AUTO_LATE_60_NS) {
        atomic_fetch_add_explicit(&sp_thermal_auto_late_60, 1, memory_order_relaxed);
    }
}

// Called ~1 Hz off the main thread by sp_stats_watch (and by ThermalRuntimeHarness) only while
// Automatic is active. Reads the process's CPU instruction counter outside sp_thermal_lock, feeds
// the pure-C policy in spthermal_policy.c, publishes any 60 <-> 40 switch, and logs each switch once.
static void sp_thermal_auto_tick(uint64_t total_frames, int is_active_mode) {
    if (!atomic_load_explicit(&sp_thermal_auto_active, memory_order_acquire)) return;

    static uint64_t prev_gen;
    static uint64_t prev_ns, prev_frames, prev_late, prev_stalls, prev_instructions;
    static BOOL has_baseline, has_prev_instructions;

    uint64_t now_ns = sp_thermal_now_ns();
    uint64_t late_now = atomic_load_explicit(&sp_thermal_auto_late_60, memory_order_relaxed);
    uint64_t stalls_now = atomic_load_explicit(&sp_thermal_auto_stalls, memory_order_relaxed);
    uint64_t instr_now = 0;
    BOOL instr_read_ok = sp_thermal_read_instructions(&instr_now);
    int loading = !atomic_load_explicit(&sp_loading_presented, memory_order_relaxed);
    int gpu_paused = sp_gpu_is_paused() ? 1 : 0;

    int switched = 0, new_rate = 0, eff_fps = 0;
    sp_thermal_auto_reason reason = SP_THERMAL_AUTO_REASON_NONE;
    double metric = 0.0, window_s = 0.0;
    BOOL should_drain = NO;

    os_unfair_lock_lock(&sp_thermal_lock);
    if (sp_thermal_started && sp_thermal_is_automatic_active(&sp_thermal_st)) {
        if (!has_baseline || prev_gen != sp_thermal_auto_gen) {
            prev_gen = sp_thermal_auto_gen;
            prev_ns = now_ns;
            prev_frames = total_frames;
            prev_late = late_now;
            prev_stalls = stalls_now;
            prev_instructions = instr_now;
            has_prev_instructions = instr_read_ok;
            has_baseline = YES;
            if (!is_active_mode || loading || gpu_paused)
                sp_thermal_auto_set_paused(&sp_thermal_auto, 1, (double)now_ns / 1e9);
        } else {
            double now_s = (double)now_ns / 1e9;
            double dt_s = now_ns > prev_ns ? (double)(now_ns - prev_ns) / 1e9 : 0.0;
            uint64_t d_frames = total_frames >= prev_frames ? total_frames - prev_frames : 0;
            uint64_t d_late = late_now >= prev_late ? late_now - prev_late : 0;
            uint64_t d_stalls = stalls_now >= prev_stalls ? stalls_now - prev_stalls : 0;
            int instr_valid = (instr_read_ok && has_prev_instructions && instr_now > prev_instructions) ? 1 : 0;
            uint64_t d_instr = instr_valid ? (instr_now - prev_instructions) : 0;
            int paused = (!is_active_mode || loading || gpu_paused || d_stalls > 0) ? 1 : 0;

            prev_ns = now_ns;
            prev_frames = total_frames;
            prev_late = late_now;
            prev_stalls = stalls_now;
            if (instr_read_ok) {
                prev_instructions = instr_now;
                has_prev_instructions = YES;
            } else {
                has_prev_instructions = NO;
            }

            switched = sp_thermal_auto_observe(&sp_thermal_auto, now_s, dt_s, d_frames, d_late,
                                               d_instr, instr_valid, paused,
                                               &reason, &metric, &window_s);
            if (switched) {
                new_rate = sp_thermal_auto.rate;
                sp_thermal_st.auto_rate = new_rate;
                eff_fps = sp_thermal_effective_fps(&sp_thermal_st);
                should_drain = sp_thermal_publish_locked();
            }
        }
    }
    os_unfair_lock_unlock(&sp_thermal_lock);

    if (should_drain) sp_thermal_drain_deferred_async();
    if (switched) {
        NSString *detail;
        switch (reason) {
        case SP_THERMAL_AUTO_REASON_INSTR_HIGH:
            detail = [NSString stringWithFormat:@"%.0f M instructions a frame over %.0f s", metric, window_s];
            break;
        case SP_THERMAL_AUTO_REASON_LATE_FRAMES:
            detail = [NSString stringWithFormat:@"%.0f%% late frames over %.0f s", metric, window_s];
            break;
        case SP_THERMAL_AUTO_REASON_INSTR_LOW:
            detail = [NSString stringWithFormat:@"%.0f M instructions a frame for %.0f s", metric, window_s];
            break;
        case SP_THERMAL_AUTO_REASON_NONE:
        default:
            detail = @"policy";
            break;
        }
        int from_rate = new_rate == 40 ? 60 : 40;
        if (eff_fps > 0 && eff_fps < new_rate) {
            sp_thermal_say([NSString stringWithFormat:@"automatic: %d -> %d fps (%@, held at %d fps)",
                            from_rate, new_rate, detail, eff_fps]);
        } else {
            sp_thermal_say([NSString stringWithFormat:@"automatic: %d -> %d fps (%@)",
                            from_rate, new_rate, detail]);
        }
    }
}

// Intercepts a presentDrawable* call when a cap is active on the client's layer or earlier deferred
// atTime: drawables are still draining to Metal after an uncap (`client_layer` is pre-matched by
// sphover.m via sp_thermal_match_client_layer so the drawable's layer is queried at most once per
// present). Zero locks, zero syscalls, and zero ObjC dispatch when uncapped and drained (returns NO
// so the caller runs the original IMP). When intercepted, defers the pacing decision to cb's
// addScheduledHandler: so uncommitted buffers never enter tracking state and command buffers are paced
// in Metal's actual enqueue/schedule order.
static BOOL sp_thermal_intercept_present(id cb, id drawable, void *client_layer,
                                         sp_thermal_present_mode mode, BOOL explicit_dur, double value) {
    sp_thermal_check_cooldown();
    if (!atomic_load_explicit(&sp_thermal_intercept_active, memory_order_acquire)) return NO;
    if (!client_layer) return NO;
    if (![cb respondsToSelector:@selector(addScheduledHandler:)] ||
        ![drawable respondsToSelector:@selector(presentAfterMinimumDuration:)])
        return NO;
    if (mode == SP_THERMAL_PRESENT_AT_TIME && ![drawable respondsToSelector:@selector(presentAtTime:)])
        return NO;
    if (mode == SP_THERMAL_PRESENT_RELATIVE && !explicit_dur && ![drawable respondsToSelector:@selector(present)])
        return NO;

    SPThermalDrawableToken *tok = objc_getAssociatedObject(drawable, &sp_thermal_drawable_key);
    id<MTLDrawable> d = (id<MTLDrawable>)drawable;
    [(id<MTLCommandBuffer>)cb addScheduledHandler:^(id<MTLCommandBuffer> scheduled) {
        if (scheduled.status == MTLCommandBufferStatusError) {
            if (tok) [tok retire];
            return;
        }
        dispatch_sync(sp_thermal_present_queue(), ^{
            @autoreleasepool {
                sp_thermal_handle_scheduled_on_q(d, scheduled, tok, client_layer, mode, explicit_dur, value);
            }
        });
    }];
    return YES;
}

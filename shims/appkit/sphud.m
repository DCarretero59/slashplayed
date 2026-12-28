// Opt-in in-game Performance & Thermal HUD overlay on iPhone and iPad. #included in the generated
// libspAppKit.m (gen_stubs.py EXTRA_INCLUDES) after spthermal.m, spstats.m, and sploading.m, and
// before sphover.m (whose sp_hover_attach calls sp_hud_attach) and spkeyboard.m (which reports login
// Keyboard button visibility and iPhone keyboard zoom state).
//
// Reads Settings > Display > Performance Overlay (NSUserDefaults "sp_perf_hud", default off) and dev
// override ($SP_PERF_HUD) lazily when the client attaches its Metal layer (after the start screen and
// Settings sheet close). When off (default), installs zero views, timers, or observers. When on, draws
// a compact, non-interactive translucent pill anchored top-center inside the root view's corner-adapted
// safe-area region (UIViewLayoutRegion, clearing WoW's top-left player frame and top-right minimap,
// iPhone's Dynamic Island, iPadOS 26 window controls, and the top-right login Keyboard button), at
// zPosition 500 (above the game's CAMetalLayer and under the loading screen and custom cursor). Hides
// while iPhone keyboard zoom transforms the root view so the pill never magnifies or clips. Uses a flat
// translucent view rather than UIVisualEffectView so WindowServer does not run a per-frame blur pass
// over the live Metal drawable, updates at ~1 Hz on dispatch_get_main_queue() (disarmed while
// backgrounded), remains strictly read-only with respect to Thermal Saver and Metal pacing, and skips
// UIKit label/color writes whenever formatted values are unchanged. Compiled out on visionOS.

#if TARGET_OS_VISION
static void sp_hud_attach(void) {}
#else

#include <mach/mach.h>
#include <time.h>

// Must precede the first inclusion of sphud.h in libspAppKit.m (same pattern as spthermal.m) so
// libspAppKit exports no extra C symbols.
#define SP_HUD_API static
#include "sphud_format.c"

static void sp_hud_say(NSString *s) {
    os_log(OS_LOG_DEFAULT, "[sp:AppKit] hud: %{public}s", s.UTF8String);
    fprintf(stderr, "[sp:AppKit] hud: %s\n", s.UTF8String);
}

static UIColor *sp_hud_uicolor(sp_hud_rgb c, CGFloat alpha) {
    return [UIColor colorWithRed:c.r / 255.0 green:c.g / 255.0 blue:c.b / 255.0 alpha:alpha];
}

// Compact capsule pill. Completely non-interactive so touches, chords, hover, and pointer events pass
// straight through to SPInputView underneath with zero hit-testing overhead. Exposed to VoiceOver as a
// single read-only static-text element backed by summary->pill_text rather than seven subviews.
__attribute__((visibility("hidden")))
@interface SPPerfHudView : UIView {
    UIView *_dotView;
    UILabel *_fpsLabel;
    UIView *_capBadge;
    UILabel *_capLabel;
    UILabel *_memLabel;
    UILabel *_thermalLabel;
    sp_hud_summary _last;
    BOOL _hasLast;
}
- (void)applySummary:(const sp_hud_summary *)summary;
@end

@implementation SPPerfHudView

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitStaticText;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.74];
    self.clipsToBounds = YES;
    self.layer.borderWidth = 0.5;
    self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    self.layer.allowsGroupOpacity = NO;
    // Above the client's CAMetalLayer (0) and the login Keyboard button (1); below look highlights
    // (1000), the loading screen (1500), and the custom cursor (2000).
    self.layer.zPosition = 500;

    _dotView = [[UIView alloc] initWithFrame:CGRectZero];
    _dotView.userInteractionEnabled = NO;
    _dotView.isAccessibilityElement = NO;
    _dotView.translatesAutoresizingMaskIntoConstraints = NO;
    _dotView.layer.cornerRadius = 3.5;

    _fpsLabel = [self sp_makeLabelWithFont:[UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold]
                                     color:[UIColor colorWithWhite:1.0 alpha:0.95]];

    _capBadge = [[UIView alloc] initWithFrame:CGRectZero];
    _capBadge.userInteractionEnabled = NO;
    _capBadge.isAccessibilityElement = NO;
    _capBadge.translatesAutoresizingMaskIntoConstraints = NO;
    _capBadge.layer.cornerRadius = 4.5;
    _capBadge.clipsToBounds = YES;
    _capBadge.hidden = YES;

    _capLabel = [self sp_makeLabelWithFont:[UIFont monospacedDigitSystemFontOfSize:10 weight:UIFontWeightSemibold]
                                     color:[UIColor colorWithWhite:1.0 alpha:0.90]];
    [_capBadge addSubview:_capLabel];
    [NSLayoutConstraint activateConstraints:@[
        [_capLabel.topAnchor constraintEqualToAnchor:_capBadge.topAnchor constant:1],
        [_capLabel.bottomAnchor constraintEqualToAnchor:_capBadge.bottomAnchor constant:-1],
        [_capLabel.leadingAnchor constraintEqualToAnchor:_capBadge.leadingAnchor constant:5],
        [_capLabel.trailingAnchor constraintEqualToAnchor:_capBadge.trailingAnchor constant:-5],
    ]];

    UILabel *sep1 = [self sp_makeSeparator];
    _memLabel = [self sp_makeLabelWithFont:[UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightMedium]
                                     color:[UIColor colorWithWhite:1.0 alpha:0.84]];
    UILabel *sep2 = [self sp_makeSeparator];
    _thermalLabel = [self sp_makeLabelWithFont:[UIFont systemFontOfSize:11 weight:UIFontWeightMedium]
                                         color:[UIColor colorWithWhite:1.0 alpha:0.86]];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        _dotView, _fpsLabel, _capBadge, sep1, _memLabel, sep2, _thermalLabel
    ]];
    stack.userInteractionEnabled = NO;
    stack.isAccessibilityElement = NO;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 5;
    stack.layoutMargins = UIEdgeInsetsMake(4, 8, 4, 8);
    stack.layoutMarginsRelativeArrangement = YES;
    [self addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [_dotView.widthAnchor constraintEqualToConstant:7],
        [_dotView.heightAnchor constraintEqualToConstant:7],
        [stack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
    ]];
    return self;
}

- (UILabel *)sp_makeLabelWithFont:(UIFont *)font color:(UIColor *)color {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectZero];
    l.userInteractionEnabled = NO;
    l.isAccessibilityElement = NO;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    l.font = font;
    l.textColor = color;
    l.lineBreakMode = NSLineBreakByClipping;
    [l setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
    return l;
}

- (UILabel *)sp_makeSeparator {
    UILabel *s = [self sp_makeLabelWithFont:[UIFont systemFontOfSize:11 weight:UIFontWeightMedium]
                                      color:[UIColor colorWithWhite:1.0 alpha:0.40]];
    s.text = @"\u00B7";
    return s;
}

// Belt-and-suspenders passthrough alongside userInteractionEnabled = NO.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    return nil;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return NO;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat radius = self.bounds.size.height * 0.5;
    if (fabs(self.layer.cornerRadius - radius) > 0.01) self.layer.cornerRadius = radius;
}

- (void)applySummary:(const sp_hud_summary *)summary {
    if (!summary) return;
    if (!_hasLast || strcmp(_last.fps_text, summary->fps_text) != 0) {
        _fpsLabel.text = @(summary->fps_text);
    }
    if (!_hasLast || _last.has_cap != summary->has_cap) {
        _capBadge.hidden = !summary->has_cap;
    }
    if (summary->has_cap) {
        if (!_hasLast || strcmp(_last.cap_text, summary->cap_text) != 0) {
            _capLabel.text = @(summary->cap_text);
        }
        if (!_hasLast || !_last.has_cap || _last.cap_kind != summary->cap_kind) {
            if (summary->cap_kind == SP_HUD_CAP_THERMAL) {
                _capBadge.backgroundColor = [UIColor colorWithRed:1.0 green:159.0 / 255.0 blue:10.0 / 255.0 alpha:0.24];
                _capLabel.textColor = [UIColor colorWithRed:1.0 green:179.0 / 255.0 blue:64.0 / 255.0 alpha:1.0];
            } else {
                _capBadge.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
                _capLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.88];
            }
        }
    }
    if (!_hasLast || strcmp(_last.mem_text, summary->mem_text) != 0) {
        _memLabel.text = @(summary->mem_text);
    }
    if (!_hasLast || _last.severity != summary->severity || strcmp(_last.thermal_text, summary->thermal_text) != 0) {
        UIColor *dot = sp_hud_uicolor(summary->dot_color, 1.0);
        _dotView.backgroundColor = dot;
        _thermalLabel.text = @(summary->thermal_text);
        // Nominal stays neutral white while Fair/Serious/Critical adopt their warning tint.
        _thermalLabel.textColor = summary->severity == SP_HUD_SEVERITY_NOMINAL
            ? [UIColor colorWithWhite:1.0 alpha:0.86]
            : dot;
    }
    if (!_hasLast || strcmp(_last.pill_text, summary->pill_text) != 0) {
        self.accessibilityLabel = @(summary->pill_text);
    }
    _last = *summary;
    _hasLast = YES;
}

@end

// sp_hud_checked, sp_hud_enabled, and sp_hud_hover_off are initialized once on the main thread
// (client coroutine inside sp_hud_attach) before dispatching to dispatch_get_main_queue(); all other
// HUD state is touched exclusively on dispatch_get_main_queue() (UIKit coroutine).
static BOOL sp_hud_checked;
static BOOL sp_hud_enabled;
static BOOL sp_hud_hover_off;
static SPPerfHudView *sp_hud_view;
static dispatch_source_t sp_hud_timer;
static BOOL sp_hud_observers_installed;
static BOOL sp_hud_paused;
static BOOL sp_hud_zoom_hidden;
static __weak UIButton *sp_hud_kb_button;
static NSLayoutConstraint *sp_hud_kb_avoid_constraint;
static BOOL sp_hud_have_baseline;
static uint64_t sp_hud_prev_frames;
static uint64_t sp_hud_prev_ns;

static uint64_t sp_hud_read_memory_bytes(void) {
    task_vm_info_data_t vm;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) != KERN_SUCCESS) return 0;
    return (uint64_t)vm.phys_footprint;
}

static void sp_hud_render(BOOL allow_fps_sample) {
    if (!sp_hud_view) return;

    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t now_frames = sp_stats_read_total_frames();

    double fps = 0.0;
    int fps_valid = 0;
    if (allow_fps_sample && !sp_hud_hover_off && sp_hud_have_baseline) {
        uint64_t dt_ns = now_ns > sp_hud_prev_ns ? now_ns - sp_hud_prev_ns : 0;
        // Ignore a spurious rapid tick (< 100 ms) without clobbering the baseline.
        if (now_ns > sp_hud_prev_ns && now_frames >= sp_hud_prev_frames && dt_ns < SP_HUD_MIN_SAMPLE_NS) {
            return;
        }
        fps_valid = sp_hud_compute_fps(sp_hud_prev_frames, now_frames, sp_hud_prev_ns, now_ns, &fps);
    }
    sp_hud_prev_frames = now_frames;
    sp_hud_prev_ns = now_ns;
    sp_hud_have_baseline = YES;

    int thermal_capped = 0;
    int cap_fps = sp_thermal_current_cap_info(&thermal_capped);
    sp_hud_sample sample = {
        .fps = fps,
        .fps_valid = fps_valid,
        .cap_fps = cap_fps,
        .cap_kind = cap_fps > 0 ? (thermal_capped ? SP_HUD_CAP_THERMAL : SP_HUD_CAP_USER) : SP_HUD_CAP_NONE,
        .memory_bytes = sp_hud_read_memory_bytes(),
        .thermal = sp_thermal_current_level(),
    };
    sp_hud_summary summary;
    sp_hud_format_summary(&sample, &summary);
    [sp_hud_view applySummary:&summary];
}

static void sp_hud_arm_timer(BOOL active) {
    if (!sp_hud_timer) return;
    if (active) {
        dispatch_source_set_timer(sp_hud_timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC),
                                  NSEC_PER_SEC,
                                  100ULL * NSEC_PER_MSEC);
    } else {
        dispatch_source_set_timer(sp_hud_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
    }
}

static void sp_hud_pause(void) {
    if (sp_hud_paused) return;
    sp_hud_paused = YES;
    sp_hud_have_baseline = NO;
    sp_hud_arm_timer(NO);
}

static void sp_hud_resume(void) {
    if (!sp_hud_paused) return;
    sp_hud_paused = NO;
    sp_hud_have_baseline = NO;
    sp_hud_render(NO);
    sp_hud_arm_timer(YES);
}

static void sp_hud_update_kb_avoidance(void) {
    if (sp_hud_kb_avoid_constraint) {
        sp_hud_kb_avoid_constraint.active = NO;
        sp_hud_kb_avoid_constraint = nil;
    }
    UIButton *btn = sp_hud_kb_button;
    if (!sp_hud_view || !sp_hud_view.superview || !btn || btn.hidden || btn.superview != sp_hud_view.superview) {
        return;
    }
    // Keep clear of the top-trailing login Keyboard button in narrow iPad windows (higher priority than
    // centerX so the pill slides left before compressing any label).
    sp_hud_kb_avoid_constraint =
        [sp_hud_view.trailingAnchor constraintLessThanOrEqualToAnchor:btn.leadingAnchor constant:-8];
    sp_hud_kb_avoid_constraint.active = YES;
}

// Called from spkeyboard.m whenever the login Keyboard button shows, hides, or leaves the hierarchy.
static void sp_hud_set_kb_button(UIButton *button) {
    sp_hud_kb_button = button;
    sp_hud_update_kb_avoidance();
}

// Called from spkeyboard.m when iPhone keyboard zoom transforms SPInputView, so the HUD pill hides
// instead of magnifying or shifting off-screen while typing.
static void sp_hud_set_keyboard_zoomed(BOOL zoomed) {
    sp_hud_zoom_hidden = zoomed;
    if (sp_hud_view) sp_hud_view.hidden = zoomed;
}

static void sp_hud_attach_on_main(void) {
    UIView *host = sp_window.rootViewController.view;
    if (!host) return;
    if (!sp_hud_view) sp_hud_view = [[SPPerfHudView alloc] initWithFrame:CGRectZero];
    if (sp_hud_view.superview != host) {
        [sp_hud_view removeFromSuperview];
        [host addSubview:sp_hud_view];
        // Vertical corner adaptation clears iPadOS 26 window controls cleanly in windowed mode while
        // keeping the top-center safe-area position on full-screen iPad and landscape iPhone (clear of
        // WoW's top-left player frame, top-right minimap, and Dynamic Island). Priority order:
        // Required bounds & Keyboard-button clearance (1000) > label width (750) > centering (250).
        UILayoutGuide *guide = [host layoutGuideForLayoutRegion:
            [UIViewLayoutRegion safeAreaLayoutRegionWithCornerAdaptation:UIViewLayoutRegionAdaptivityAxisVertical]];
        NSLayoutConstraint *centerX = [sp_hud_view.centerXAnchor constraintEqualToAnchor:guide.centerXAnchor];
        centerX.priority = UILayoutPriorityDefaultLow;
        [NSLayoutConstraint activateConstraints:@[
            [sp_hud_view.topAnchor constraintEqualToAnchor:guide.topAnchor constant:12],
            centerX,
            [sp_hud_view.leadingAnchor constraintGreaterThanOrEqualToAnchor:guide.leadingAnchor constant:12],
            [sp_hud_view.trailingAnchor constraintLessThanOrEqualToAnchor:guide.trailingAnchor constant:-12],
        ]];
        sp_hud_update_kb_avoidance();
    }
    sp_hud_view.hidden = sp_hud_zoom_hidden || !CGAffineTransformIsIdentity(host.transform);
    if (!sp_hud_observers_installed) {
        sp_hud_observers_installed = YES;
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        for (NSNotificationName name in @[UIApplicationDidEnterBackgroundNotification, UISceneDidEnterBackgroundNotification]) {
            [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                if (n.object && [n.object isKindOfClass:UIScene.class] &&
                    sp_window.windowScene && n.object != sp_window.windowScene) return;
                sp_hud_pause();
            }];
        }
        for (NSNotificationName name in @[UIApplicationWillEnterForegroundNotification,
                                          UISceneWillEnterForegroundNotification,
                                          UISceneDidActivateNotification,
                                          UIApplicationDidBecomeActiveNotification]) {
            [nc addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                if (n.object && [n.object isKindOfClass:UIScene.class] &&
                    sp_window.windowScene && n.object != sp_window.windowScene) return;
                sp_hud_resume();
            }];
        }
    }
    if (!sp_hud_timer) {
        sp_hud_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sp_hud_timer, ^{
            if (!sp_hud_paused && sp_hud_view.window) sp_hud_render(YES);
        });
        BOOL backgrounded = UIApplication.sharedApplication.applicationState == UIApplicationStateBackground;
        sp_hud_paused = backgrounded;
        sp_hud_render(NO);
        sp_hud_arm_timer(!backgrounded);
        dispatch_resume(sp_hud_timer);
    }
}

// Called on the main thread from sp_hover_attach when the client attaches (or replaces) its
// CAMetalLayer. Resolves SP_PERF_HUD / NSUserDefaults once so changes made on the start screen's
// Settings sheet apply right away, and returns immediately with zero UIKit or timer overhead when
// disabled (the default).
static void sp_hud_attach(void) {
    if (!sp_hud_checked) {
        sp_hud_checked = YES;
        sp_hud_hover_off = getenv("SP_HOVER_OFF") != NULL;
        int saved = [NSUserDefaults.standardUserDefaults boolForKey:@SP_PERF_HUD_KEY] ? 1 : 0;
        const char *src = NULL;
        sp_hud_enabled = sp_hud_resolve_enabled(getenv("SP_PERF_HUD"), saved, &src) != 0;
        if (sp_hud_enabled) {
            sp_hud_say([NSString stringWithFormat:@"Performance Overlay on (%s%s)", src,
                        sp_hud_hover_off ? ", FPS unavailable with SP_HOVER_OFF" : ""]);
        }
    }
    if (!sp_hud_enabled) return;
    dispatch_async(dispatch_get_main_queue(), ^{ sp_hud_attach_on_main(); });
}

#endif

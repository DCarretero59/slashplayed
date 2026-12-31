import XCTest

/// Frame-rate cap and Thermal Saver policy (shims/appkit/spthermal_policy.c), shared by the AppKit
/// shim (spthermal.m) and the device Settings sheet (apps/client/spsettings.swift).
final class ThermalReliefTests: XCTestCase {
    private static let sec: UInt64 = 1_000_000_000
    private static let cooldown = UInt64(SP_THERMAL_COOLDOWN_NS)

    // MARK: - Settings defaults, normalization, display rate, and precedence

    func testDefaultsPreserveExistingBehavior() throws {
        let defaults = try scratchDefaults()

        var capSource: UnsafePointer<CChar>?
        let cap = sp_thermal_resolve_fps_cap(nil, Int64(defaults.integer(forKey: SP_FPS_CAP_KEY)), &capSource)
        XCTAssertEqual(cap, 0)
        XCTAssertEqual(capSource.map(String.init(cString:)), "default")

        var saverSource: UnsafePointer<CChar>?
        let saver = sp_thermal_resolve_saver(nil, defaults.bool(forKey: SP_THERMAL_SAVER_KEY) ? 1 : 0, &saverSource)
        XCTAssertEqual(saver, 0)
        XCTAssertEqual(saverSource.map(String.init(cString:)), "default")
    }

    func testSettingsNormalizationHandles64BitValuesSafely() throws {
        let defaults = try scratchDefaults()

        var source: UnsafePointer<CChar>?
        for valid in [60, 40, 30] {
            let normalized = Int(sp_thermal_normalize_fps_cap(Int64(valid)))
            XCTAssertEqual(normalized, valid)
            defaults.set(normalized, forKey: SP_FPS_CAP_KEY)
            let resolved = sp_thermal_resolve_fps_cap(nil, Int64(defaults.integer(forKey: SP_FPS_CAP_KEY)), &source)
            XCTAssertEqual(resolved, Int32(valid))
            XCTAssertEqual(source.map(String.init(cString:)), "Settings")
        }

        // Legacy saved 48 migrates to 40 (not Unlimited).
        XCTAssertEqual(sp_thermal_normalize_fps_cap(48), 40)
        defaults.set(48, forKey: SP_FPS_CAP_KEY)
        XCTAssertEqual(sp_thermal_resolve_fps_cap(nil, Int64(defaults.integer(forKey: SP_FPS_CAP_KEY)), &source), 40)
        XCTAssertEqual(source.map(String.init(cString:)), "Settings")

        defaults.removeObject(forKey: SP_FPS_CAP_KEY)
        XCTAssertEqual(sp_thermal_resolve_fps_cap(nil, Int64(defaults.integer(forKey: SP_FPS_CAP_KEY)), &source), 0)
        XCTAssertEqual(source.map(String.init(cString:)), "default")

        // Out-of-range and 64-bit values must normalize to 0 without trapping or truncating into a preset.
        let low32Is30 = (Int64(1) << 32) | 30
        let low32Is48 = (Int64(1) << 32) | 48
        let invalidValues: [Int64] = [-10, 0, 1, 24, 45, 90, 120, 999, Int64.max, Int64.min, low32Is30, low32Is48]
        for invalid in invalidValues {
            XCTAssertEqual(sp_thermal_normalize_fps_cap(invalid), 0, "expected 0 for \(invalid)")
            XCTAssertEqual(sp_thermal_resolve_fps_cap(nil, invalid, &source), 0)
            XCTAssertEqual(source.map(String.init(cString:)), "default")
        }

        // Stored Int.max in UserDefaults must survive full-width read and normalize to 0.
        defaults.set(Int.max, forKey: SP_FPS_CAP_KEY)
        XCTAssertEqual(sp_thermal_normalize_fps_cap(Int64(defaults.integer(forKey: SP_FPS_CAP_KEY))), 0)

        defaults.set(true, forKey: SP_THERMAL_SAVER_KEY)
        XCTAssertEqual(sp_thermal_resolve_saver(nil, defaults.bool(forKey: SP_THERMAL_SAVER_KEY) ? 1 : 0, &source), 1)
        XCTAssertEqual(source.map(String.init(cString:)), "Settings")

        defaults.removeObject(forKey: SP_THERMAL_SAVER_KEY)
        XCTAssertEqual(sp_thermal_resolve_saver(nil, defaults.bool(forKey: SP_THERMAL_SAVER_KEY) ? 1 : 0, &source), 0)
        XCTAssertEqual(source.map(String.init(cString:)), "default")
    }

    func testEffectiveDisplayHzAndIPhoneUnlimitedCeiling() {
        // ProMotion iPhone reports 120 Hz panel cadence with or without CADisableMinimumFrameDurationOnPhone.
        XCTAssertEqual(sp_thermal_effective_display_hz(120, 1, 0), 120)
        XCTAssertEqual(sp_thermal_effective_display_hz(120, 1, 1), 120)
        XCTAssertEqual(sp_thermal_effective_display_hz(60, 1, 0), 60)
        // iPad keeps its reported refresh rate.
        XCTAssertEqual(sp_thermal_effective_display_hz(120, 0, 0), 120)
        XCTAssertEqual(sp_thermal_effective_display_hz(60, 0, 0), 60)
        // Unknown or zero falls back to 60 Hz.
        XCTAssertEqual(sp_thermal_effective_display_hz(0, 0, 0), 60)
        XCTAssertEqual(sp_thermal_effective_display_hz(-1, 1, 0), 60)

        // Unlimited on iPhone stays at 60 fps regardless of CADisableMinimumFrameDurationOnPhone:
        // without the key Core Animation holds 60 Hz (0 = zero interception); with the key we cap at 60.
        XCTAssertEqual(sp_thermal_unlimited_cap(120, 1, 0), 0)
        XCTAssertEqual(sp_thermal_unlimited_cap(120, 1, 1), 60)
        XCTAssertEqual(sp_thermal_unlimited_cap(60, 1, 1), 0)
        XCTAssertEqual(sp_thermal_unlimited_cap(120, 0, 0), 0)
        XCTAssertEqual(sp_thermal_unlimited_cap(120, 0, 1), 0)

        var st = sp_thermal_state()
        sp_thermal_init(&st, 0, 0, SP_THERMAL_NOMINAL, 120)
        XCTAssertEqual(sp_thermal_set_device_caps(&st, 1, 1), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 60, "Unlimited on 120 Hz iPhone with key must stay at 60 fps")
        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 40), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 0), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 60)

        // Shipping Info.plist must NOT enable CADisableMinimumFrameDurationOnPhone.
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plist = try? String(contentsOf: repoRoot.appendingPathComponent("apps/client/Info.plist"), encoding: .utf8)
        XCTAssertNotNil(plist)
        XCTAssertFalse(plist?.contains("CADisableMinimumFrameDurationOnPhone") ?? true)
    }

    // With the two-finger menu open, iOS shows a 40 fps cap's frames on 60 Hz steps: on an iPhone with an A20 Pro
    // the cap fell back to 30 about five seconds after the menu opened, every time.
    func testAMenuOverTheGameDoesntCostThe40FpsCap() {
        var st = sp_thermal_state()
        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_set_device_caps(&st, 1, 1)
        var g = sp_thermal_cadence_guard()
        sp_thermal_cadence_reset(&g)
        var t = 10.0
        func shown(_ gap: Double, for seconds: Double) -> Bool {
            let end = t + seconds
            while t < end {
                let prev = t
                t += gap
                if sp_thermal_cadence_observe(&g, &st, nil, t, prev + 0.012, SP_THERMAL_PACER_MARGIN_S,
                                              nil, nil, nil, nil, nil) == 1 { return true }
            }
            return false
        }
        XCTAssertFalse(shown(1.0 / 40, for: 5))
        sp_thermal_cadence_cover(&g, SP_THERMAL_COVER_MENU, 1, t)
        XCTAssertFalse(shown(1.0 / 30, for: 20), "the menu is up")
        sp_thermal_cadence_cover(&g, SP_THERMAL_COVER_MENU, 0, t)
        XCTAssertFalse(shown(1.0 / 30, for: 4), "the screen is switching back")
        XCTAssertFalse(shown(1.0 / 40, for: 5))
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)

        // Opened and closed at once, and a screen that stays on 60 Hz steps: it's judged again after 5 s.
        sp_thermal_cadence_cover(&g, SP_THERMAL_COVER_MENU, 1, t)
        sp_thermal_cadence_cover(&g, SP_THERMAL_COVER_MENU, 0, t)
        let closed = t
        XCTAssertTrue(shown(1.0 / 30, for: 20))
        XCTAssertEqual(t - closed, 9, accuracy: 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        // Control Center over the open menu, and the menu gone first: the guard waits for both. A change of rate
        // meanwhile (a reset) doesn't make it forget what's over the game.
        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_set_device_caps(&st, 1, 1)
        g = sp_thermal_cadence_guard()
        sp_thermal_cadence_cover(&g, SP_THERMAL_COVER_MENU, 1, t)
        sp_thermal_cadence_cover(&g, SP_THERMAL_COVER_INACTIVE, 1, t)
        sp_thermal_cadence_cover(&g, SP_THERMAL_COVER_MENU, 0, t)
        sp_thermal_cadence_reset(&g)
        XCTAssertFalse(shown(1.0 / 30, for: 20), "Control Center is still over it")
        sp_thermal_cadence_cover(&g, SP_THERMAL_COVER_INACTIVE, 0, t)
        XCTAssertFalse(shown(1.0 / 30, for: 4))
        XCTAssertTrue(shown(1.0 / 30, for: 20))

        // The scene becoming active, as it does at the start, with nothing over it before: no wait.
        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_set_device_caps(&st, 1, 1)
        g = sp_thermal_cadence_guard()
        sp_thermal_cadence_cover(&g, SP_THERMAL_COVER_INACTIVE, 0, t)
        let active = t
        XCTAssertTrue(shown(1.0 / 30, for: 20))
        XCTAssertEqual(t - active, 4, accuracy: 1)

        // A menu whose end is never told doesn't switch the guard off for good.
        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_set_device_caps(&st, 1, 1)
        g = sp_thermal_cadence_guard()
        sp_thermal_cadence_cover(&g, SP_THERMAL_COVER_MENU, 1, t)
        XCTAssertTrue(shown(1.0 / 30, for: 70))
    }

    func testCadenceAndLowPowerModeFor40Fps() {
        // 40 fps on 120 Hz ProMotion uses 3/120 s (25.0 ms).
        let step40 = sp_thermal_cadence_step(40, 120)
        XCTAssertEqual(step40, 3.0 / 120.0, accuracy: 1e-6)
        let dur40 = sp_thermal_present_duration(40, 120)
        XCTAssertEqual(dur40, (3.0 / 120.0) - (0.25 / 120.0), accuracy: 1e-6)
        XCTAssertLessThan(dur40, step40)

        // SP_FPS_CAP accepts 40.
        var source: UnsafePointer<CChar>?
        XCTAssertEqual(sp_thermal_resolve_fps_cap("40", 0, &source), 40)
        XCTAssertEqual(source.map(String.init(cString:)), "SP_FPS_CAP")

        // Low Power Mode on a 120 Hz ProMotion iPhone steps a 40 fps cap to 30 without marking 40 failed,
        // stops asking the screen for 40 Hz, and restores 40 fps when Low Power Mode turns off.
        var st = sp_thermal_state()
        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_set_device_caps(&st, 1, 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
        XCTAssertEqual(sp_thermal_screen_rate(&st), 40)
        XCTAssertEqual(sp_thermal_is_low_power_capped(&st), 0)

        XCTAssertEqual(sp_thermal_set_low_power_mode(&st, 1), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(sp_thermal_is_low_power_capped(&st), 1)
        XCTAssertEqual(st.failed_rates, 0, "Low Power Mode must not mark 40 fps as failed")
        XCTAssertEqual(sp_thermal_screen_rate(&st), 0)

        XCTAssertEqual(sp_thermal_set_low_power_mode(&st, 0), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
        XCTAssertEqual(sp_thermal_is_low_power_capped(&st), 0)
        XCTAssertEqual(sp_thermal_screen_rate(&st), 40)

        // Cadence guard ignores the first 5 s after Low Power Mode turns off, then evaluates normally.
        var g = sp_thermal_cadence_guard()
        sp_thermal_cadence_reset(&g)
        sp_thermal_cadence_ignore_for(&g, 10.0, SP_THERMAL_LOW_POWER_GRACE_S)
        var t = 10.0
        for _ in 0..<145 {  // ~4.8 s of 60 Hz steps (33.3 ms) inside the 5 s grace window
            let prev = t
            t += 1.0 / 30.0
            XCTAssertEqual(sp_thermal_cadence_observe(&g, &st, nil, t, prev + 0.012, SP_THERMAL_PACER_MARGIN_S, nil, nil, nil, nil, nil), 0)
        }
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40, "60 Hz steps during 5 s grace must not mark 40 failed")

        // After the 5 s grace expires, sustained 60 Hz steps DO trigger fallback to 30.
        var fellBack = false
        for _ in 0..<140 {
            let prev = t
            t += 1.0 / 30.0
            if sp_thermal_cadence_observe(&g, &st, nil, t, prev + 0.012, SP_THERMAL_PACER_MARGIN_S, nil, nil, nil, nil, nil) == 1 {
                fellBack = true
                break
            }
        }
        XCTAssertTrue(fellBack)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        // Low Power Mode leaves 30 fps, Unlimited, 60 Hz phones, and iPads unchanged.
        sp_thermal_init(&st, 30, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_set_device_caps(&st, 1, 0)
        XCTAssertEqual(sp_thermal_set_low_power_mode(&st, 1), 0)
        XCTAssertEqual(sp_thermal_is_low_power_capped(&st), 0)

        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_set_device_caps(&st, 0, 0)  // iPad
        XCTAssertEqual(sp_thermal_set_low_power_mode(&st, 1), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
        XCTAssertEqual(sp_thermal_is_low_power_capped(&st), 0)
    }

    func testUnevenRhythmFallbackAndBurstImmunity() {
        let margin = SP_THERMAL_PACER_MARGIN_S

        // 1. 40 fps on a 60 Hz-quantized screen (alternating 16.7 / 33.3 ms) with GPU finishing
        // well before target refresh falls back to 30 fps.
        var st = sp_thermal_state()
        var g = sp_thermal_cadence_guard()
        var shown = sp_thermal_shown_stats()
        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_cadence_reset(&g)
        var t = 1.0
        var fromFps: Int32 = 0, toFps: Int32 = 0
        var fellBackAt = -1
        for i in 0..<140 {
            let prev = t
            let gap = (i % 2 == 0) ? (1.0 / 60.0) : (2.0 / 60.0)
            t += gap
            let gpuEnd = prev + 0.012  // 13 ms before 25 ms refresh (> 4.5 ms margin)
            if sp_thermal_cadence_observe(&g, &st, &shown, t, gpuEnd, margin, &fromFps, &toFps, nil, nil, nil) == 1 {
                fellBackAt = i
                break
            }
        }
        XCTAssertGreaterThanOrEqual(fellBackAt, Int(SP_THERMAL_CADENCE_WINDOW * SP_THERMAL_CADENCE_BAD_WINDOWS) - 1)
        XCTAssertEqual(fromFps, 40)
        XCTAssertEqual(toFps, 30)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(shown.on_time, 0)
        XCTAssertGreaterThan(shown.early, 0)
        XCTAssertGreaterThan(shown.one_late, 0)

        // 2. GPU finishing 1-3 ms before refresh (iOS DVFS ~92% busy) must NOT trigger fallback.
        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_cadence_reset(&g)
        t = 1.0
        for _ in 0..<200 {
            let prev = t
            t += 1.0 / 30.0
            let gpuEnd = prev + 0.023  // 2 ms before 25 ms refresh (< 4.5 ms margin)
            XCTAssertEqual(sp_thermal_cadence_observe(&g, &st, nil, t, gpuEnd, margin, nil, nil, nil, nil, nil), 0,
                           "GPU finishing 2 ms before refresh must not trigger display fallback")
        }
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)

        // 4. Missing GPU timestamps (gpu_end_s == 0) must NOT trigger fallback on their own.
        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_cadence_reset(&g)
        t = 1.0
        for i in 0..<200 {
            t += (i % 2 == 0) ? (1.0 / 60.0) : (2.0 / 60.0)
            XCTAssertEqual(sp_thermal_cadence_observe(&g, &st, nil, t, 0.0, margin, nil, nil, nil, nil, nil), 0,
                           "missing GPU timestamps must not trigger fallback")
        }
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)

        // 5. Early gap immediately after a game-late frame must NOT count against display.
        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_cadence_reset(&g)
        t = 1.0
        for i in 0..<200 {
            let prev = t
            if i % 2 == 0 {
                // Game-late frame (GPU finished after 25 ms refresh)
                t += 1.0 / 30.0
                XCTAssertEqual(sp_thermal_cadence_observe(&g, &st, nil, t, prev + 0.029, margin, nil, nil, nil, nil, nil), 0)
            } else {
                // Following early gap caused by predecessor's lateness
                t += 1.0 / 60.0
                XCTAssertEqual(sp_thermal_cadence_observe(&g, &st, nil, t, prev + 0.010, margin, nil, nil, nil, nil, nil), 0)
            }
        }
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)

        // 6. Short disturbance (45 frames of alternating 16.7 / 33.3 ms surrounded by steady 25 ms) must NOT fall back.
        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_cadence_reset(&g)
        t = 1.0
        for i in 0..<240 {
            let prev = t
            let inBurst = (i >= 40 && i < 85)
            let gap = inBurst ? ((i % 2 == 0) ? (1.0 / 60.0) : (2.0 / 60.0)) : 0.025
            t += gap
            XCTAssertEqual(sp_thermal_cadence_observe(&g, &st, nil, t, prev + 0.012, margin, nil, nil, nil, nil, nil), 0,
                           "short disturbance at frame \(i) must not trigger fallback")
        }
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)

        // 7. Per-rate fallback isolation: iPad, cap 60, Thermal Saver on.
        // Serious -> 30; Fair -> 40 recovery; 40 proves uneven -> falls back to 30; Nominal -> restores 60 (NOT 30!).
        sp_thermal_init(&st, 60, 1, SP_THERMAL_NOMINAL, 120)
        sp_thermal_cadence_reset(&g)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 60)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_SERIOUS, 10 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 20 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 20 * Self.sec + Self.cooldown), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
        t = 1.0
        var recoveredFallback = false
        for _ in 0..<140 {
            let prev = t
            t += 1.0 / 30.0
            if sp_thermal_cadence_observe(&g, &st, nil, t, prev + 0.012, margin, &fromFps, &toFps, nil, nil, nil) == 1 {
                recoveredFallback = true
                break
            }
        }
        XCTAssertTrue(recoveredFallback)
        XCTAssertEqual(fromFps, 40)
        XCTAssertEqual(toFps, 30)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        // Cool to Nominal: Thermal Saver releases, and 60 fps MUST be restored (never replaced by 40's fallback).
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 60 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 60 * Self.sec + Self.cooldown), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 60, "60 fps must never be replaced when only 40 failed")
    }

    /// iOS took 40 Hz away for a moment on a cool phone: 40 comes back by itself, after a longer wait each time the
    /// screen still doesn't follow, and after a short one again once it has held.
    func testAFailedRateIsTriedAgain() {
        var st = sp_thermal_state()
        var g = sp_thermal_cadence_guard()
        sp_thermal_init(&st, 40, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_set_device_caps(&st, 1, 0)
        sp_thermal_cadence_reset(&g)
        var t = 100.0
        /// Frames on 60 Hz steps until 40 is given up; when that was.
        func fail() -> Double {
            for _ in 0..<130 {
                let prev = t
                t += 1.0 / 30.0
                if sp_thermal_cadence_observe(&g, &st, nil, t, prev + 0.012, SP_THERMAL_PACER_MARGIN_S,
                                              nil, nil, nil, nil, nil) == 1 { return t }
            }
            XCTFail("40 fps wasn't given up")
            return t
        }
        XCTAssertEqual(sp_thermal_retry_failed_rate(&st, t), 0, "nothing has failed")
        for wait in [5.0, 10, 20, 40, 80, 160, 300, 300] {
            let failed = fail()
            XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
            XCTAssertEqual(sp_thermal_screen_rate(&st), 0)
            XCTAssertEqual(st.retry_wait_s, wait)
            XCTAssertEqual(sp_thermal_retry_failed_rate(&st, failed + wait - 0.1), 0, "too early after \(wait) s")
            XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
            t = failed + wait
            XCTAssertEqual(sp_thermal_retry_failed_rate(&st, t), 1)
            XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
            XCTAssertEqual(sp_thermal_screen_rate(&st), 40)
            sp_thermal_cadence_reset(&g)
        }

        // It holds for a minute: the next failure is a new one.
        for _ in 0..<Int(60 * 40) {
            let prev = t
            t += 0.025
            XCTAssertEqual(sp_thermal_cadence_observe(&g, &st, nil, t, prev + 0.012, SP_THERMAL_PACER_MARGIN_S,
                                                      nil, nil, nil, nil, nil), 0)
        }
        _ = fail()
        XCTAssertEqual(st.retry_wait_s, 5)

        // A new pick in the menu has 40 at once, and the first wait again.
        t += 5
        XCTAssertEqual(sp_thermal_retry_failed_rate(&st, t), 1)
        sp_thermal_cadence_reset(&g)
        _ = fail()
        XCTAssertEqual(st.retry_wait_s, 10)
        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 40), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
        sp_thermal_cadence_reset(&g)
        _ = fail()
        XCTAssertEqual(st.retry_wait_s, 5)

        // In Low Power Mode the wait ends without a change of rate; 40 is back once that mode is off.
        XCTAssertEqual(sp_thermal_set_low_power_mode(&st, 1), 0)
        XCTAssertEqual(sp_thermal_retry_failed_rate(&st, t + 5), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(sp_thermal_set_low_power_mode(&st, 0), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
    }

    func testEnvironmentOverridesBeatSettings() {
        var source: UnsafePointer<CChar>?

        // SP_FPS_CAP=0 explicitly overrides a persisted cap back to Unlimited.
        XCTAssertEqual(sp_thermal_resolve_fps_cap("0", 30, &source), 0)
        XCTAssertEqual(source.map(String.init(cString:)), "SP_FPS_CAP")

        // Dev override accepts 15..240 inclusive.
        for valid in ["15", "20", "120", "240"] {
            XCTAssertEqual(sp_thermal_resolve_fps_cap(valid, 60, &source), Int32(valid)!)
            XCTAssertEqual(source.map(String.init(cString:)), "SP_FPS_CAP")
        }

        // Invalid and overflowing SP_FPS_CAP values fall back to Settings.
        for bogus in ["", " ", " 30", "-30", "+30", "14", "241", "30fps", "abc", "99999999999999999999999"] {
            XCTAssertEqual(sp_thermal_parse_env_fps_cap(bogus), -1, "expected invalid: \(bogus)")
            XCTAssertEqual(sp_thermal_resolve_fps_cap(bogus, 40, &source), 40)
            XCTAssertEqual(source.map(String.init(cString:)), "Settings")
        }

        for truthy in ["1", "true", "TRUE", "on", "Yes"] {
            XCTAssertEqual(sp_thermal_resolve_saver(truthy, 0, &source), 1)
            XCTAssertEqual(source.map(String.init(cString:)), "SP_THERMAL_SAVER")
        }
        for falsy in ["0", "false", "OFF", "no"] {
            XCTAssertEqual(sp_thermal_resolve_saver(falsy, 1, &source), 0)
            XCTAssertEqual(source.map(String.init(cString:)), "SP_THERMAL_SAVER")
        }
        for bogus in ["", "maybe", "2"] {
            XCTAssertEqual(sp_thermal_parse_env_bool(bogus), -1)
            XCTAssertEqual(sp_thermal_resolve_saver(bogus, 1, &source), 1)
            XCTAssertEqual(source.map(String.init(cString:)), "Settings")
        }
    }

    func testThermalLevelNames() {
        XCTAssertEqual(String(cString: sp_thermal_level_name(SP_THERMAL_NOMINAL)), "nominal")
        XCTAssertEqual(String(cString: sp_thermal_level_name(SP_THERMAL_FAIR)), "fair")
        XCTAssertEqual(String(cString: sp_thermal_level_name(SP_THERMAL_SERIOUS)), "SERIOUS")
        XCTAssertEqual(String(cString: sp_thermal_level_name(SP_THERMAL_CRITICAL)), "CRITICAL")
        XCTAssertEqual(String(cString: sp_thermal_level_name(sp_thermal_level(rawValue: 99))), "?")
    }

    // MARK: - Thermal Saver state machine and hysteresis

    func testSaverDisabledNeverAltersUserCap() {
        for userCap: Int32 in [0, 60, 40, 30] {
            var st = sp_thermal_state()
            sp_thermal_init(&st, userCap, 0, SP_THERMAL_NOMINAL, 120)
            XCTAssertEqual(sp_thermal_effective_fps(&st), userCap)

            for (idx, level) in [SP_THERMAL_FAIR, SP_THERMAL_SERIOUS, SP_THERMAL_CRITICAL, SP_THERMAL_NOMINAL].enumerated() {
                let changed = sp_thermal_update(&st, level, UInt64(idx + 1) * 60 * Self.sec)
                XCTAssertEqual(changed, 0)
                XCTAssertEqual(sp_thermal_effective_fps(&st), userCap)
            }
        }
    }

    func testDisablingSaverWhileThrottledClearsThrottleState() {
        var st = sp_thermal_state()
        sp_thermal_init(&st, 0, 1, SP_THERMAL_SERIOUS, 60)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_SERIOUS_FPS)

        st.saver_enabled = 0
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_SERIOUS, 10 * Self.sec), 0)
        XCTAssertEqual(st.thermal_cap, 0)
        XCTAssertEqual(st.cooldown_active, 0)
    }

    func testThermalSaverStepDownAndHysteresisOn120HzDisplay() {
        var st = sp_thermal_state()
        sp_thermal_init(&st, 0, 1, SP_THERMAL_NOMINAL, 120)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)

        // Initial warm-up to fair does not throttle prematurely.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 10 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)

        // Serious steps down immediately to 30 fps; Critical to 20 fps.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_SERIOUS, 20 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_SERIOUS_FPS)

        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_CRITICAL, 30 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_CRITICAL_FPS)

        // Cooling Critical -> Serious holds 20 fps for cooldown, then steps up to 30 fps.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_SERIOUS, 40 * Self.sec), 0)
        XCTAssertEqual(st.cooldown_active, 1)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_SERIOUS, 40 * Self.sec + Self.cooldown - 1), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_CRITICAL_FPS)

        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_SERIOUS, 40 * Self.sec + Self.cooldown), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_SERIOUS_FPS)
        XCTAssertEqual(st.cooldown_active, 0)

        // Brief dip to fair and spike back to serious cancels cooldown with zero oscillation.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 100 * Self.sec), 0)
        XCTAssertEqual(st.cooldown_active, 1)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_SERIOUS, 115 * Self.sec), 0)
        XCTAssertEqual(st.cooldown_active, 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_SERIOUS_FPS)

        // Sustained cooling to fair on 120 Hz steps up to 40 fps recovery cap after cooldown.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 120 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 120 * Self.sec + Self.cooldown), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_RECOVERY_FPS)

        // Staying at fair holds 40 fps rather than ping-ponging to uncapped.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 240 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_RECOVERY_FPS)

        // Reaching nominal releases the thermal cap completely after cooldown.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 250 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 250 * Self.sec + Self.cooldown), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)
    }

    func testThermalSaverOn60HzIPhoneHolds30AtFairAndReleasesAtNominal() {
        var st = sp_thermal_state()
        sp_thermal_init(&st, 0, 1, SP_THERMAL_NOMINAL, 60)

        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_SERIOUS, 10 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        // Cooling to fair on a 60 Hz display holds 30 fps (no spurious 40 fps transition).
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 20 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 20 * Self.sec + Self.cooldown), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        // Reaching nominal releases back to Unlimited after cooldown.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 60 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 60 * Self.sec + Self.cooldown), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)
    }

    func testCriticalToNominalDirectRecoveryReleasesAfterOneCooldown() {
        for hz: Int32 in [60, 120] {
            var st = sp_thermal_state()
            sp_thermal_init(&st, 0, 1, SP_THERMAL_CRITICAL, hz)
            XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_CRITICAL_FPS)

            XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 10 * Self.sec), 0)
            XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 10 * Self.sec + Self.cooldown - 1), 0)
            XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_CRITICAL_FPS)

            XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 10 * Self.sec + Self.cooldown), 1)
            XCTAssertEqual(sp_thermal_effective_fps(&st), 0)
        }
    }

    func testMovingFrom120HzTo60HzDuringRecoveryAlignsCap() {
        var st = sp_thermal_state()
        sp_thermal_init(&st, 0, 1, SP_THERMAL_SERIOUS, 120)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 10 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 10 * Self.sec + Self.cooldown), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)

        XCTAssertEqual(sp_thermal_set_display_hz(&st, 60), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
    }

    func testWarmingAndNonMonotonicTimestampDuringCooldown() {
        var st = sp_thermal_state()
        sp_thermal_init(&st, 0, 1, SP_THERMAL_CRITICAL, 120)

        // Starts cooldown at t=10 s.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 10 * Self.sec), 0)
        XCTAssertEqual(st.cooldown_active, 1)

        // Non-monotonic timestamp (< cooldown_since_ns) must not underflow and release cooldown early.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 5 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_CRITICAL_FPS)

        // Warms back up to fair halfway through -> restarts cooldown from t=25 s.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 25 * Self.sec), 0)
        XCTAssertEqual(st.cooldown_since_ns, 25 * Self.sec)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 40 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_CRITICAL_FPS)

        // Full 30 s at fair steps cleanly to 40 fps on 120 Hz.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 55 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_RECOVERY_FPS)
    }

    func testInitWhileAlreadyHotAppliesImmediateRelief() {
        var serious = sp_thermal_state()
        sp_thermal_init(&serious, 0, 1, SP_THERMAL_SERIOUS, 60)
        XCTAssertEqual(sp_thermal_effective_fps(&serious), SP_THERMAL_SERIOUS_FPS)

        var critical = sp_thermal_state()
        sp_thermal_init(&critical, 0, 1, SP_THERMAL_CRITICAL, 60)
        XCTAssertEqual(sp_thermal_effective_fps(&critical), SP_THERMAL_CRITICAL_FPS)

        var fair = sp_thermal_state()
        sp_thermal_init(&fair, 0, 1, SP_THERMAL_FAIR, 60)
        XCTAssertEqual(sp_thermal_effective_fps(&fair), 0)
    }

    func testThermalSaverRespectsStricterUserCapThroughFairAndNominal() {
        var st = sp_thermal_state()
        sp_thermal_init(&st, 30, 1, SP_THERMAL_NOMINAL, 120)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        // Serious cap is also 30 -> no effective cap change.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_SERIOUS, 10 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        // Critical steps down below the user's 30 fps cap to 20 fps.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_CRITICAL, 20 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 20)

        // Cooling Critical -> Fair restores the user's 30 fps cap (since 30 < 40 recovery).
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 30 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 30 * Self.sec + Self.cooldown), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        // Cooling Fair -> Nominal clears thermal_cap without emitting a spurious effective-FPS change.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 80 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 80 * Self.sec + Self.cooldown), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(st.thermal_cap, 0)
    }

    // MARK: - Presentation cadence math (60, 90, and 120 Hz)

    func testPresentDurationTargetsExactRefreshMultiples() {
        XCTAssertEqual(sp_thermal_present_duration(0, 120), 0.0)
        XCTAssertEqual(sp_thermal_present_duration(-1, 60), 0.0)

        // 120 Hz ProMotion: 60 / 40 / 30 / 20 fps -> 2 / 3 / 4 / 6 refreshes.
        let r120 = 1.0 / 120.0
        for (fps, refreshes) in [(60, 2), (40, 3), (30, 4), (20, 6)] {
            let d = sp_thermal_present_duration(Int32(fps), 120)
            XCTAssertGreaterThan(d, Double(refreshes - 1) * r120, "120 Hz @ \(fps) fps too short")
            XCTAssertLessThan(d, Double(refreshes) * r120, "120 Hz @ \(fps) fps risks missing vsync")
        }

        // 60 Hz display: 60 -> 1 refresh, 40 & 30 -> 2 refreshes (steady 30 fps), 20 -> 3.
        let r60 = 1.0 / 60.0
        for (fps, refreshes) in [(60, 1), (40, 2), (30, 2), (20, 3)] {
            let d = sp_thermal_present_duration(Int32(fps), 60)
            XCTAssertGreaterThan(d, Double(refreshes - 1) * r60, "60 Hz @ \(fps) fps too short")
            XCTAssertLessThan(d, Double(refreshes) * r60, "60 Hz @ \(fps) fps risks missing vsync")
        }

        // 90 Hz display: 60 & 45 -> 2 refreshes (45 fps), 40 & 30 -> 3 refreshes (30 fps), 20 -> 5 refreshes (18 fps).
        let r90 = 1.0 / 90.0
        for (fps, refreshes) in [(60, 2), (45, 2), (40, 3), (30, 3), (20, 5)] {
            let d = sp_thermal_present_duration(Int32(fps), 90)
            XCTAssertGreaterThan(d, Double(refreshes - 1) * r90, "90 Hz @ \(fps) fps too short")
            XCTAssertLessThan(d, Double(refreshes) * r90, "90 Hz @ \(fps) fps risks missing vsync")
        }

        // Unknown refresh rate falls back to 60 Hz, and very high dev caps stay positive below 1/fps.
        XCTAssertEqual(sp_thermal_present_duration(30, 0), sp_thermal_present_duration(30, 60), accuracy: 1e-9)
        let fast = sp_thermal_present_duration(240, 120)
        XCTAssertGreaterThan(fast, 0.0)
        XCTAssertLessThan(fast, 1.0 / 240.0)
    }

    func testSchedulePresentHoldsExactQuantizedCadenceOver100Frames() {
        // Simulates a fast client calling presentDrawable:atTime: across 60, 90, and 120 Hz grids from
        // multiple off-grid start offsets (0, 1, 4, and 7.5 ms) and verifies exact refresh gaps and zero
        // drift over 100 frames.
        let cases: [(hz: Int32, fps: Int32, expectedRefreshes: Int)] = [
            (120, 60, 2), (120, 40, 3), (120, 30, 4), (120, 20, 6),
            (60, 60, 1), (60, 40, 2), (60, 30, 2), (60, 20, 3),
            (90, 45, 2), (90, 40, 3), (90, 30, 3),
        ]
        for c in cases {
            let r = 1.0 / Double(c.hz)
            let wantStep = Double(c.expectedRefreshes) * r
            for offset in [0.000, 0.001, 0.004, 0.0075] {
                var st = sp_thermal_state()
                sp_thermal_init(&st, c.fps, 0, SP_THERMAL_NOMINAL, c.hz)
                var now = 100.0
                var prevVsync = 0
                var presentedTimes = [Double]()

                for i in 0..<100 {
                    let req = i == 0 ? 100.0 + offset : now + offset
                    var arg = 0.0
                    let action = sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, req, now, 0, 1, &arg)
                    XCTAssertNotEqual(action, SP_THERMAL_PACE_DEFER)
                    let id = sp_thermal_begin_present(&st)
                    let vsync: Int
                    if i == 0 || action == SP_THERMAL_PACE_PASSTHROUGH_AT_TIME {
                        vsync = Int(ceil((arg - 1e-9) / r))
                    } else {
                        XCTAssertEqual(action, SP_THERMAL_PACE_AFTER_MIN_DURATION)
                        XCTAssertGreaterThan(arg, 0.0)
                        vsync = Int(ceil((Double(prevVsync) * r + arg - 1e-9) / r))
                    }
                    if i > 0 {
                        XCTAssertEqual(vsync - prevVsync, c.expectedRefreshes,
                                       "gap mismatch at frame \(i) offset \(offset) for \(c.hz) Hz @ \(c.fps) fps")
                    }
                    prevVsync = vsync
                    now = Double(vsync) * r
                    presentedTimes.append(now)
                    sp_thermal_on_presented(&st, id, now)
                }
                let avgStep = (presentedTimes.last! - presentedTimes.first!) / Double(presentedTimes.count - 1)
                XCTAssertEqual(avgStep, wantStep, accuracy: 0.0001,
                               "drift at offset \(offset) for \(c.hz) Hz @ \(c.fps) fps")
            }
        }
    }

    func testLateDrawablePreventsAtTimeBypass() {
        // Regression test (60 Hz @ 30 fps): Frame 0 requested at 100.001 misses its deadline and presents
        // late at 100.03333 (refresh 2). Frame 1 requesting 100.050 (refresh 3 = 16.7 ms later) must NOT
        // pass through unchecked — both when Frame 0 has already reported its late presentedTime AND when
        // Frame 0 is still pending on the GPU.
        let hz: Int32 = 60
        let fps: Int32 = 30
        let r = 1.0 / Double(hz)
        let latePresented = 100.0 + 2.0 * r
        let vsyncLate = Int(round(latePresented / r))

        // Case A: Frame 0 has already reported its late presentedTime.
        var st = sp_thermal_state()
        sp_thermal_init(&st, fps, 0, SP_THERMAL_NOMINAL, hz)
        var arg = 0.0
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 100.001, 100.000, 0, 1, &arg),
                       SP_THERMAL_PACE_PASSTHROUGH_AT_TIME)
        let id0 = sp_thermal_begin_present(&st)
        sp_thermal_on_presented(&st, id0, latePresented)
        XCTAssertEqual(st.pending_count, 0)

        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 100.050, latePresented + 0.001, 0, 1, &arg),
                       SP_THERMAL_PACE_AFTER_MIN_DURATION, "must not pass through 16.7 ms after a late drawable")
        XCTAssertEqual(Int(ceil((latePresented + arg - 1e-9) / r)) - vsyncLate, 2)

        // Case B: Frame 0 is still in flight when Frame 1 (100.050) is scheduled -> defers until Frame 0
        // finishes, then sees Frame 0's late presentedTime and clamps to afterMinimumDuration:.
        var inflight = sp_thermal_state()
        sp_thermal_init(&inflight, fps, 0, SP_THERMAL_NOMINAL, hz)
        _ = sp_thermal_schedule_present(&inflight, SP_THERMAL_PRESENT_AT_TIME, 100.001, 100.000, 0, 1, &arg)
        let inflightId0 = sp_thermal_begin_present(&inflight)
        XCTAssertEqual(sp_thermal_schedule_present(&inflight, SP_THERMAL_PRESENT_AT_TIME, 100.050, 100.005, 0, 1, &arg),
                       SP_THERMAL_PACE_DEFER, "future atTime: while predecessor is pending must defer")
        sp_thermal_on_presented(&inflight, inflightId0, latePresented)
        XCTAssertEqual(sp_thermal_schedule_present(&inflight, SP_THERMAL_PRESENT_AT_TIME, 100.050, latePresented + 0.001, 0, 1, &arg),
                       SP_THERMAL_PACE_AFTER_MIN_DURATION)
        XCTAssertEqual(Int(ceil((latePresented + arg - 1e-9) / r)) - vsyncLate, 2)

        // Case C: Once Frame 0 presents on time (refresh 1) and Frame 1 requests 100.120, passthrough works.
        var safe = sp_thermal_state()
        sp_thermal_init(&safe, fps, 0, SP_THERMAL_NOMINAL, hz)
        _ = sp_thermal_schedule_present(&safe, SP_THERMAL_PRESENT_AT_TIME, 100.001, 100.000, 0, 1, &arg)
        let safeId = sp_thermal_begin_present(&safe)
        sp_thermal_on_presented(&safe, safeId, 100.0 + r)
        XCTAssertEqual(sp_thermal_schedule_present(&safe, SP_THERMAL_PRESENT_AT_TIME, 100.120, 100.020, 0, 1, &arg),
                       SP_THERMAL_PACE_PASSTHROUGH_AT_TIME)
        XCTAssertEqual(arg, 100.120, accuracy: 1e-9)
    }

    func testEarlierEnqueuedBufferRunningFirstCannotBypassCap() {
        // Regression test (60 Hz @ 30 fps): last frame presented at 100.000. Buffer A encoded atTime:100.050
        // first, while Buffer B encoded presentDrawable: later but was enqueued ahead of A so Metal schedules
        // B first. Schedule-time pacing runs B first (presents at 100.03333), defers A while B is pending,
        // and then clamps A to afterMinimumDuration: so A presents at 100.06667 (full 2-refresh gap, never 16.7 ms).
        let hz: Int32 = 60
        let fps: Int32 = 30
        let r = 1.0 / Double(hz)
        var st = sp_thermal_state()
        sp_thermal_init(&st, fps, 0, SP_THERMAL_NOMINAL, hz)
        let prevId = sp_thermal_begin_present(&st)
        sp_thermal_on_presented(&st, prevId, 100.000)

        var arg = 0.0
        // B (enqueued earlier) is scheduled first via relative present.
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_RELATIVE, 0.0, 100.005, 0, 1, &arg),
                       SP_THERMAL_PACE_AFTER_MIN_DURATION)
        let idB = sp_thermal_begin_present(&st)
        let bVsync = Int(ceil((100.000 + arg - 1e-9) / r))
        let bPresented = Double(bVsync) * r  // 100.03333

        // A (atTime:100.050) is scheduled second while B is still pending -> defers instead of passing through.
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 100.050, 100.006, 0, 1, &arg),
                       SP_THERMAL_PACE_DEFER)

        // B presents at 100.03333 -> draining A re-evaluates against B's actual presentedTime and clamps to 2 refreshes.
        sp_thermal_on_presented(&st, idB, bPresented)
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 100.050, bPresented + 0.001, 0, 1, &arg),
                       SP_THERMAL_PACE_AFTER_MIN_DURATION)
        let aVsync = Int(ceil((bPresented + arg - 1e-9) / r))
        XCTAssertEqual(aVsync - bVsync, 2, "A must wait full 2 refreshes (33.3 ms) after B, never 16.7 ms")
    }

    func testDiscardedFarFuturePredecessorDoesNotAdvanceLaterTarget() {
        // Regression test (60 Hz @ 30 fps): last frame presented at 100.000. Pending A targets 103.000,
        // B requests 103.100, and C requests plain presentDrawable: behind B. B and C defer in strict FIFO.
        let hz: Int32 = 60
        let fps: Int32 = 30
        let r = 1.0 / Double(hz)

        func makeQueued() -> (sp_thermal_state, UInt64) {
            var st = sp_thermal_state()
            sp_thermal_init(&st, fps, 0, SP_THERMAL_NOMINAL, hz)
            let p0 = sp_thermal_begin_present(&st)
            sp_thermal_on_presented(&st, p0, 100.000)

            var arg = 0.0
            XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 103.000, 100.001, 0, 1, &arg),
                           SP_THERMAL_PACE_PASSTHROUGH_AT_TIME)
            XCTAssertEqual(arg, 103.000, accuracy: 1e-9)
            let idA = sp_thermal_begin_present(&st)

            // B (103.100) defers while A is pending; C (relative) behind B also defers to preserve FIFO order.
            XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 103.100, 100.005, 0, 1, &arg),
                           SP_THERMAL_PACE_DEFER)
            XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_RELATIVE, 0.0, 100.006, 1, 1, &arg),
                           SP_THERMAL_PACE_DEFER)
            return (st, idA)
        }

        var arg = 0.0
        // Subcase 1: A is discarded before presentation (presentedTime == 0.0) at 100.010.
        // B must still present at its requested 103.100 (NOT advance 3 s early to 100.100!), and C drains
        // behind B as afterMinimumDuration: once B is handed to WindowServer.
        var (stDiscard, idADiscard) = makeQueued()
        sp_thermal_on_presented(&stDiscard, idADiscard, 0.0)
        XCTAssertEqual(stDiscard.pending_count, 0)
        XCTAssertEqual(sp_thermal_schedule_present(&stDiscard, SP_THERMAL_PRESENT_AT_TIME, 103.100, 100.010, 0, 1, &arg),
                       SP_THERMAL_PACE_PASSTHROUGH_AT_TIME, "discarding A must not advance B to 100.100")
        XCTAssertEqual(arg, 103.100, accuracy: 1e-9)
        _ = sp_thermal_begin_present(&stDiscard)
        XCTAssertEqual(sp_thermal_schedule_present(&stDiscard, SP_THERMAL_PRESENT_RELATIVE, 0.0, 100.010, 0, 1, &arg),
                       SP_THERMAL_PACE_AFTER_MIN_DURATION)
        XCTAssertGreaterThan(arg, r)
        XCTAssertLessThan(arg, 2.0 * r)

        // Subcase 2: A presents on time at 103.000 -> B preserves its exact 103.100 deadline (100 ms gap).
        var (stOnTime, idAOnTime) = makeQueued()
        sp_thermal_on_presented(&stOnTime, idAOnTime, 103.000)
        XCTAssertEqual(sp_thermal_schedule_present(&stOnTime, SP_THERMAL_PRESENT_AT_TIME, 103.100, 103.001, 0, 1, &arg),
                       SP_THERMAL_PACE_PASSTHROUGH_AT_TIME)
        XCTAssertEqual(arg, 103.100, accuracy: 1e-9)

        // Subcase 3: A presents late at 103.08333 (16.7 ms before B) -> B clamps to afterMinimumDuration: (2 refreshes).
        var (stLate, idALate) = makeQueued()
        let lateA = 103.0 + 5.0 * r  // 103.08333
        sp_thermal_on_presented(&stLate, idALate, lateA)
        XCTAssertEqual(sp_thermal_schedule_present(&stLate, SP_THERMAL_PRESENT_AT_TIME, 103.100, lateA + 0.001, 0, 1, &arg),
                       SP_THERMAL_PACE_AFTER_MIN_DURATION)
        XCTAssertEqual(Int(ceil((lateA + arg - 1e-9) / r)) - Int(round(lateA / r)), 2)
    }

    func testOutOfOrderCompletionAndOverflowTracking() {
        let hz: Int32 = 60
        let fps: Int32 = 30
        var st = sp_thermal_state()
        sp_thermal_init(&st, fps, 0, SP_THERMAL_NOMINAL, hz)
        var arg = 0.0

        // Two concurrent pending drawables; newer id2 completes first while older id1 remains pending.
        let id1 = sp_thermal_begin_present(&st)
        let id2 = sp_thermal_begin_present(&st)
        XCTAssertEqual(st.pending_count, 2)
        sp_thermal_on_presented(&st, id2, 100.01667)
        XCTAssertEqual(st.pending_count, 1, "completing newer id2 must leave older id1 pending")
        // Duplicate completion for id2 is idempotent and must not clear id1.
        sp_thermal_on_presented(&st, id2, 100.01667)
        XCTAssertEqual(st.pending_count, 1)
        // Future atTime: clearing id2's floor must still defer while id1 is pending.
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 100.100, 100.020, 0, 1, &arg),
                       SP_THERMAL_PACE_DEFER)
        // Once id1 finishes, pending_count drops to 0 and slow passthrough succeeds.
        sp_thermal_on_presented(&st, id1, 100.03333)
        XCTAssertEqual(st.pending_count, 0)
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 100.100, 100.035, 0, 1, &arg),
                       SP_THERMAL_PACE_PASSTHROUGH_AT_TIME)

        // Overflow beyond SP_THERMAL_PENDING_SLOTS stays exact and immune to duplicate slotted callbacks.
        var many = sp_thermal_state()
        sp_thermal_init(&many, fps, 0, SP_THERMAL_NOMINAL, hz)
        var ids = [UInt64]()
        for _ in 0..<(Int(SP_THERMAL_PENDING_SLOTS) + 2) {
            ids.append(sp_thermal_begin_present(&many))
        }
        XCTAssertEqual(many.pending_count, SP_THERMAL_PENDING_SLOTS + 2)
        XCTAssertEqual(many.pending_overflow, 2)
        sp_thermal_on_presented(&many, ids[0], 100.016)
        sp_thermal_on_presented(&many, ids[0], 100.016)
        XCTAssertEqual(many.pending_count, SP_THERMAL_PENDING_SLOTS + 1)
        XCTAssertEqual(many.pending_overflow, 2)
        for id in ids.dropFirst().reversed() {
            sp_thermal_on_presented(&many, id, 100.050)
        }
        XCTAssertEqual(many.pending_count, 0)
        XCTAssertEqual(many.pending_overflow, 0)
    }

    func testSchedulePresentEdgeCases() {
        var st = sp_thermal_state()
        sp_thermal_init(&st, 0, 0, SP_THERMAL_NOMINAL, 120)
        st.last_presented_s = 100.0
        var arg = 0.0

        // Uncapped passes through and resets timing state.
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 100.005, 100.005, 0, 1, &arg),
                       SP_THERMAL_PACE_PASSTHROUGH_AT_TIME)
        XCTAssertEqual(arg, 100.005, accuracy: 1e-9)
        XCTAssertEqual(st.last_presented_s, 0.0)

        // Relative presents preserve longer client durations and safely clamp NaN/short durations to min_dur.
        sp_thermal_init(&st, 30, 0, SP_THERMAL_NOMINAL, 60)
        let minDur30 = sp_thermal_present_duration(30, 60)
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_RELATIVE, 0.0, 100.0, 0, 1, &arg),
                       SP_THERMAL_PACE_AFTER_MIN_DURATION)
        XCTAssertEqual(arg, minDur30, accuracy: 1e-9)
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_RELATIVE, Double.nan, 100.0, 0, 1, &arg),
                       SP_THERMAL_PACE_AFTER_MIN_DURATION)
        XCTAssertEqual(arg, minDur30, accuracy: 1e-9)
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_RELATIVE, 0.100, 100.0, 0, 1, &arg),
                       SP_THERMAL_PACE_AFTER_MIN_DURATION)
        XCTAssertEqual(arg, 0.100, accuracy: 1e-9)

        // Fast pipelined atTime: <= max(now_s, last_presented_s + step_s) while a predecessor is pending
        // converts immediately to afterMinimumDuration: without deferring (cannot present early).
        let id0 = sp_thermal_begin_present(&st)
        sp_thermal_on_presented(&st, id0, 100.000)
        let id1 = sp_thermal_begin_present(&st)
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 100.020, 100.005, 0, 1, &arg),
                       SP_THERMAL_PACE_AFTER_MIN_DURATION)
        XCTAssertEqual(arg, minDur30, accuracy: 1e-9)
        sp_thermal_on_presented(&st, id1, 100.03333)

        // Invalid/non-positive/non-finite atTime: timestamps and !can_track fall back to afterMinimumDuration:.
        for bad in [0.0, -1.0, Double.nan, Double.infinity] {
            XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, bad, 100.040, 0, 1, &arg),
                           SP_THERMAL_PACE_AFTER_MIN_DURATION)
            XCTAssertEqual(arg, minDur30, accuracy: 1e-9)
        }
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 100.500, 100.040, 0, 0, &arg),
                       SP_THERMAL_PACE_AFTER_MIN_DURATION)
        XCTAssertEqual(arg, minDur30, accuracy: 1e-9)

        // After a > 2 s pause (backgrounding), stale last_presented_s does not stall the next frame.
        XCTAssertEqual(sp_thermal_schedule_present(&st, SP_THERMAL_PRESENT_AT_TIME, 105.008, 105.000, 0, 1, &arg),
                       SP_THERMAL_PACE_PASSTHROUGH_AT_TIME)
        XCTAssertEqual(arg, 105.008, accuracy: 1e-9)

        // Aborted drawable with presentedTime == 0 clears pending_count without overwriting last_presented_s.
        let beforePresented = st.last_presented_s
        let abortId = sp_thermal_begin_present(&st)
        sp_thermal_on_presented(&st, abortId, 0.0)
        XCTAssertEqual(st.pending_count, 0)
        XCTAssertEqual(st.last_presented_s, beforePresented)
    }

    func testNegativeEnumValueClampsToNominal() {
        var st = sp_thermal_state()
        sp_thermal_init(&st, 0, 1, sp_thermal_level(rawValue: UInt32(bitPattern: -1)), 60)
        XCTAssertEqual(st.level, SP_THERMAL_NOMINAL)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)
    }

    // MARK: - Log summary compatibility

    func testStatsAndThermalLinesSummarizeCleanly() throws {
        // Include >5 trailing lines so the thermal: line cannot appear in `last lines:`, proving the
        // `events:` filter matched it directly.
        let log = """
            22:12:26 [sp:AppKit] thermal: state SERIOUS -> capping at 30 fps (Thermal Saver)
            22:12:26 [sp:AppKit] lifecycle: thermal state changed | footprint 4006 MB (peak 4335), 2100 MB left | thermal SERIOUS, low power, cap 30 fps
            22:12:56 [sp:AppKit] stats: 29.4 fps, worst 34 ms, 0 over 50 ms | gpu 120% (40.8 ms/frame, 1800 buffers) | cpu 45% (57 threads: ? 14%) | footprint 3900 MB (peak 4335), 2200 MB left | thermal SERIOUS, low power, cap 30 fps
            22:12:57 [sp:Metal] stub hit: -[CAMetalLayer nextDrawable] #600 1902x1338 -> ok
            22:12:58 [sp:Metal] stub hit: -[CAMetalLayer nextDrawable] #1200 1902x1338 -> ok
            22:12:59 [sp:Metal] stub hit: -[CAMetalLayer nextDrawable] #1800 1902x1338 -> ok
            22:13:00 [sp:Metal] stub hit: -[CAMetalLayer nextDrawable] #2400 1902x1338 -> ok
            22:13:01 [sp:Metal] stub hit: -[CAMetalLayer nextDrawable] #3000 1902x1338 -> ok
            """
        let summary = DeviceLogs.summarize(log, name: "spconsole.log")
        // Distinct measured FPS (29.4) vs cap (30) proves the summary parses measured FPS, not the cap suffix.
        XCTAssertTrue(summary.contains("29.4 fps average, 29.4 lowest 30 s, worst frame 34 ms, 0 frames over 50 ms"), summary)
        XCTAssertTrue(summary.contains("footprint peak 4335 MB, least left 2200 MB, thermal SERIOUS"), summary)

        let eventsStart = try XCTUnwrap(summary.range(of: "  events:\n"))
        let lastStart = try XCTUnwrap(summary.range(of: "\n  last lines:"))
        let eventsSection = String(summary[eventsStart.upperBound..<lastStart.lowerBound])
        XCTAssertTrue(eventsSection.contains("thermal: state SERIOUS -> capping at 30 fps (Thermal Saver)"), eventsSection)
        XCTAssertTrue(eventsSection.contains("lifecycle: thermal state changed"), eventsSection)
    }

    // MARK: - Automatic 60 <-> 40 fps rate switching (ProMotion iPhones only)

    func testAutomaticSettingRoundTripAndDeviceGating() throws {
        let defaults = try scratchDefaults()

        // SP_FPS_CAP_AUTO (-2) round-trips through normalize, UserDefaults, and resolve.
        XCTAssertEqual(sp_thermal_normalize_fps_cap(Int64(SP_FPS_CAP_AUTO)), SP_FPS_CAP_AUTO)
        defaults.set(Int(SP_FPS_CAP_AUTO), forKey: SP_FPS_CAP_KEY)
        var source: UnsafePointer<CChar>?
        XCTAssertEqual(sp_thermal_resolve_fps_cap(nil, Int64(defaults.integer(forKey: SP_FPS_CAP_KEY)), &source), SP_FPS_CAP_AUTO)
        XCTAssertEqual(source.map(String.init(cString:)), "Settings")

        // SP_FPS_CAP=auto / automatic env override resolves to SP_FPS_CAP_AUTO.
        XCTAssertEqual(sp_thermal_parse_env_fps_cap("auto"), SP_FPS_CAP_AUTO)
        XCTAssertEqual(sp_thermal_parse_env_fps_cap("AUTOMATIC"), SP_FPS_CAP_AUTO)
        XCTAssertEqual(sp_thermal_resolve_fps_cap("auto", 30, &source), SP_FPS_CAP_AUTO)
        XCTAssertEqual(source.map(String.init(cString:)), "SP_FPS_CAP")

        // Active ONLY on 120 Hz ProMotion iPhones; acts as Unlimited on iPads and 60 Hz iPhones.
        var st = sp_thermal_state()
        sp_thermal_init(&st, SP_FPS_CAP_AUTO, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_set_device_caps(&st, 1, 0)
        XCTAssertEqual(sp_thermal_is_automatic_active(&st), 1)
        XCTAssertEqual(st.auto_rate, 60)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0, "Automatic at 60 presents identically to Unlimited")
        XCTAssertEqual(sp_thermal_screen_rate(&st), 0)

        // At 40 on ProMotion iPhone: identical to 40 fps cap, including Low Power Mode, Thermal Saver, and failed 40.
        st.auto_rate = 40
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
        XCTAssertEqual(sp_thermal_screen_rate(&st), 40)

        XCTAssertEqual(sp_thermal_set_low_power_mode(&st, 1), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(sp_thermal_is_low_power_capped(&st), 1)
        XCTAssertEqual(sp_thermal_set_low_power_mode(&st, 0), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)

        // Failed 40 falls back to 30 and retries after wait.
        st.failed_rates = SP_THERMAL_FAILED_40
        st.retry_at_s = 100.0
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(sp_thermal_retry_failed_rate(&st, 100.0), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)

        // Thermal Saver Serious (30) and Critical (20) win over Automatic at 40 or 60.
        XCTAssertEqual(sp_thermal_set_saver_enabled(&st, 1, SP_THERMAL_SERIOUS, 10 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(sp_thermal_is_thermal_capped(&st), 1)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_CRITICAL, 11 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 20)

        // On iPad (120 Hz) and 60 Hz iPhone, a saved Automatic acts as Unlimited even if auto_rate were 40.
        sp_thermal_init(&st, SP_FPS_CAP_AUTO, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_set_device_caps(&st, 0, 0)
        st.auto_rate = 40
        XCTAssertEqual(sp_thermal_is_automatic_active(&st), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)

        sp_thermal_init(&st, SP_FPS_CAP_AUTO, 0, SP_THERMAL_NOMINAL, 60)
        sp_thermal_set_device_caps(&st, 1, 0)
        st.auto_rate = 40
        XCTAssertEqual(sp_thermal_is_automatic_active(&st), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)
    }

    func testAutomaticPolicyThresholdsAndBothDirections() {
        var a = sp_thermal_auto_state()
        sp_thermal_auto_init(&a, 0.0)
        XCTAssertEqual(a.rate, 60)
        XCTAssertEqual(a.return_wait_s, 15.0, accuracy: 1e-9)

        func instr(_ frames: UInt64, _ minstrPerFrame: Double) -> UInt64 {
            UInt64(Double(frames) * minstrPerFrame * 1_000_000.0)
        }

        var reason = SP_THERMAL_AUTO_REASON_NONE
        var metric = 0.0
        var winS = 0.0

        // First 5 s after launch are grace: even 150 M instructions/frame must not drop 60 -> 40.
        for s in 1...4 {
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 60, 0, instr(60, 150.0), 1, 0, &reason, &metric, &winS), 0)
            XCTAssertEqual(a.rate, 60)
        }

        // Exact boundary 80.0 M instructions/frame for 5 s must NOT drop (requires strictly > 80.0).
        for s in 5...9 {
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 60, 0, instr(60, 80.0), 1, 0, &reason, &metric, &winS), 0)
            XCTAssertEqual(a.rate, 60)
        }

        // Above 80 M instructions/frame over 5 s (4s@80 + 1s@100 = 84.0 M/frame > 80) drops 60 -> 40.
        XCTAssertEqual(sp_thermal_auto_observe(&a, 10.0, 1.0, 60, 0, instr(60, 100.0), 1, 0, &reason, &metric, &winS), 1)
        XCTAssertEqual(a.rate, 40)
        XCTAssertEqual(reason, SP_THERMAL_AUTO_REASON_INSTR_HIGH)
        XCTAssertEqual(metric, 84.0, accuracy: 1e-6)
        XCTAssertEqual(winS, 5.0, accuracy: 1e-6)

        // At 40 fps: exact boundary 68.0 M instructions/frame must NOT count toward return (requires strictly < 68.0).
        for s in 11...30 {
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 40, 0, instr(40, 68.0), 1, 0, &reason, &metric, &winS), 0)
            XCTAssertEqual(a.rate, 40)
        }

        // 14 s of 55 M instructions/frame is not enough; a single 72 M spike resets the streak.
        for s in 31...44 {
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 40, 0, instr(40, 55.0), 1, 0, &reason, &metric, &winS), 0)
        }
        XCTAssertEqual(sp_thermal_auto_observe(&a, 45.0, 1.0, 40, 0, instr(40, 72.0), 1, 0, &reason, &metric, &winS), 0)
        XCTAssertEqual(a.rate, 40)

        // Full 15 s continuously < 68 M instructions/frame returns 40 -> 60 on the 15th second.
        for s in 46...59 {
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 40, 0, instr(40, 55.0), 1, 0, &reason, &metric, &winS), 0)
            XCTAssertEqual(a.rate, 40)
        }
        XCTAssertEqual(sp_thermal_auto_observe(&a, 60.0, 1.0, 40, 0, instr(40, 55.0), 1, 0, &reason, &metric, &winS), 1)
        XCTAssertEqual(a.rate, 60)
        XCTAssertEqual(reason, SP_THERMAL_AUTO_REASON_INSTR_LOW)
        XCTAssertEqual(metric, 55.0, accuracy: 1e-6)
        XCTAssertEqual(winS, 15.0, accuracy: 1e-6)
    }

    func testAutomaticPolicyDoublingWaitAndOneMinuteReset() {
        var a = sp_thermal_auto_state()
        sp_thermal_auto_init(&a, 0.0)
        var t = 5.0  // past initial 5 s grace

        func runSeconds(_ n: Int, frames: UInt64, minstrPerFrame: Double) -> Int32 {
            var switched: Int32 = 0
            let perSec = UInt64(Double(frames) * minstrPerFrame * 1_000_000.0)
            for _ in 0..<n {
                t += 1.0
                if sp_thermal_auto_observe(&a, t, 1.0, frames, 0, perSec, 1, 0, nil, nil, nil) == 1 {
                    switched = 1
                }
            }
            return switched
        }

        // First drop 60 -> 40 (5 s crowd at 130 M/frame): initial return wait stays 15 s.
        XCTAssertEqual(runSeconds(5, frames: 60, minstrPerFrame: 130.0), 1)
        XCTAssertEqual(a.rate, 40)
        XCTAssertEqual(a.return_wait_s, 15.0, accuracy: 1e-9)

        // Return 40 -> 60 after 15 s quiet (55 M/frame).
        XCTAssertEqual(runSeconds(15, frames: 40, minstrPerFrame: 55.0), 1)
        XCTAssertEqual(a.rate, 60)

        // Leave 60 within 60 s -> wait doubles: 30, 60, 120, 240, 300, 300 (capped at 5 min).
        let expectedWaits = [30.0, 60.0, 120.0, 240.0, 300.0, 300.0]
        for expected in expectedWaits {
            XCTAssertEqual(runSeconds(5, frames: 60, minstrPerFrame: 130.0), 1)
            XCTAssertEqual(a.rate, 40)
            XCTAssertEqual(a.return_wait_s, expected, accuracy: 1e-9)
            XCTAssertEqual(runSeconds(Int(expected) - 1, frames: 40, minstrPerFrame: 55.0), 0)
            XCTAssertEqual(a.rate, 40)
            XCTAssertEqual(runSeconds(1, frames: 40, minstrPerFrame: 55.0), 1)
            XCTAssertEqual(a.rate, 60)
        }

        // Hold 60 for a full minute (60 s quiet), then drop -> wait resets back to 15 s.
        XCTAssertEqual(runSeconds(60, frames: 60, minstrPerFrame: 55.0), 0)
        XCTAssertEqual(a.return_wait_s, 15.0, accuracy: 1e-9)
        XCTAssertEqual(runSeconds(5, frames: 60, minstrPerFrame: 130.0), 1)
        XCTAssertEqual(a.rate, 40)
        XCTAssertEqual(a.return_wait_s, 15.0, accuracy: 1e-9)
    }

    // Pulling down the notifications, or turning the phone, makes about a second of frames late. On an iPhone with an
    // A20 Pro that alone was more than 10% of 5 s, so Automatic went to 40 fps for 15 s to 7 minutes in a quiet place.
    func testAutomaticKeeps60ForASecondOfLateFrames() {
        func drops(late: [UInt64]) -> Bool {
            var a = sp_thermal_auto_state()
            sp_thermal_auto_init(&a, 0.0)
            var t = 5.0
            for n in [0, 0, 0, 0, 0] + late + [0, 0, 0, 0, 0] {
                t += 1.0
                if sp_thermal_auto_observe(&a, t, 1.0, 60, n, 60 * 50_000_000, 1, 0, nil, nil, nil) == 1 { return true }
            }
            return false
        }
        XCTAssertFalse(drops(late: [50]), "one bad second")
        XCTAssertFalse(drops(late: [25, 30]), "the same, across two looks")
        XCTAssertFalse(drops(late: [6, 50, 6]), "1.4 s, across three")
        XCTAssertFalse(drops(late: [1, 40, 2, 1, 2]), "with the usual few around it")
        // The GPU or the CPU not keeping up is late second after second.
        XCTAssertTrue(drops(late: [7, 7, 7, 7, 7]))
        XCTAssertTrue(drops(late: [20, 20, 20, 20]))
    }

    func testAutomaticPolicySteadyInstructionsInvariantToHeatAndClock() {
        // In a crowd (~130 M instructions/frame), lowering CPU energy (e.g. efficiency-core placement
        // or DVFS clock drop) must NOT return Automatic to 60 fps, and in a quiet scene (~55 M/frame)
        // thermal state changes (with Thermal Saver off) must NOT drop Automatic to 40 fps.
        var st = sp_thermal_state()
        sp_thermal_init(&st, SP_FPS_CAP_AUTO, 0, SP_THERMAL_NOMINAL, 120)
        sp_thermal_set_device_caps(&st, 1, 0)

        var a = sp_thermal_auto_state()
        sp_thermal_auto_init(&a, 0.0)

        // Quiet 55 M/frame at 60 fps stays at 60 across nominal -> fair -> serious (Thermal Saver off).
        let quiet60 = UInt64(60.0 * 55.0 * 1_000_000.0)
        for s in 5...20 {
            let level = s < 10 ? SP_THERMAL_NOMINAL : (s < 15 ? SP_THERMAL_FAIR : SP_THERMAL_SERIOUS)
            XCTAssertEqual(sp_thermal_update(&st, level, UInt64(s) * Self.sec), 0)
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 60, 0, quiet60, 1, 0, nil, nil, nil), 0)
            XCTAssertEqual(a.rate, 60)
        }

        // Crowded 130 M/frame: after 2 s the 5 s rolling average (3x55 + 2x130 = 85 M/frame > 80)
        // drops 60 -> 40, and it stays at 40 across 30 s even as heat cools to nominal.
        let crowd60 = UInt64(60.0 * 130.0 * 1_000_000.0)
        let crowd40 = UInt64(40.0 * 130.0 * 1_000_000.0)
        XCTAssertEqual(sp_thermal_auto_observe(&a, 21.0, 1.0, 60, 0, crowd60, 1, 0, nil, nil, nil), 0)
        XCTAssertEqual(sp_thermal_auto_observe(&a, 22.0, 1.0, 60, 0, crowd60, 1, 0, nil, nil, nil), 1)
        XCTAssertEqual(a.rate, 40)
        st.auto_rate = 40
        for s in 23...55 {
            XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, UInt64(s) * Self.sec), 0)
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 40, 0, crowd40, 1, 0, nil, nil, nil), 0)
            XCTAssertEqual(a.rate, 40)
            XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
        }
    }

    func testAutomaticPolicyLoadingBackgroundGraceAndMissingInstructionsAndEdgeFrames() {
        var a = sp_thermal_auto_state()
        sp_thermal_auto_init(&a, 0.0)
        var reason = SP_THERMAL_AUTO_REASON_NONE
        var metric = 0.0

        // Missing instructions (0 or !valid): 10% exact late frames (6/60) over 5 s does NOT drop; >10% (7/60) DOES drop.
        for s in 5...9 {
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 60, 6, 0, 0, 0, &reason, &metric, nil), 0)
            XCTAssertEqual(a.rate, 60)
        }
        XCTAssertEqual(sp_thermal_auto_observe(&a, 10.0, 1.0, 60, 7, 0, 0, 0, &reason, &metric, nil), 1)
        XCTAssertEqual(a.rate, 40)
        XCTAssertEqual(reason, SP_THERMAL_AUTO_REASON_LATE_FRAMES)
        XCTAssertGreaterThan(metric, 10.0)

        // At 40 with instructions missing (or 0): stays at 40 (never returns blindly).
        for s in 11...40 {
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 40, 0, 0, 0, 0, nil, nil, nil), 0)
            XCTAssertEqual(a.rate, 40)
        }

        // Loading / background pause clears low-work streak and enforces 5 s grace on resume.
        let quiet40 = UInt64(40.0 * 55.0 * 1_000_000.0)
        for s in 41...50 {
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 40, 0, quiet40, 1, 0, nil, nil, nil), 0)
        }
        // Enter pause (e.g. loading screen or background) at s=51..52.
        XCTAssertEqual(sp_thermal_auto_observe(&a, 51.0, 1.0, 0, 0, 0, 0, 1, nil, nil, nil), 0)
        XCTAssertEqual(sp_thermal_auto_observe(&a, 52.0, 1.0, 3, 0, 100_000_000, 1, 0, nil, nil, nil), 0)  // <10 fps = loading
        // Resume at s=53: arms 5 s grace (until 58.0); s=54..57 are grace and don't count.
        for s in 53...57 {
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 40, 0, quiet40, 1, 0, nil, nil, nil), 0)
            XCTAssertEqual(a.rate, 40)
        }
        // Now 14 s post-grace (58..71) still at 40, 15th s (72) returns to 60.
        for s in 58...71 {
            XCTAssertEqual(sp_thermal_auto_observe(&a, Double(s), 1.0, 40, 0, quiet40, 1, 0, nil, nil, nil), 0)
            XCTAssertEqual(a.rate, 40)
        }
        XCTAssertEqual(sp_thermal_auto_observe(&a, 72.0, 1.0, 40, 0, quiet40, 1, 0, &reason, nil, nil), 1)
        XCTAssertEqual(a.rate, 60)
        XCTAssertEqual(reason, SP_THERMAL_AUTO_REASON_INSTR_LOW)

        // Edge frames: NaN/zero dt/late > frames/zero instructions never crash or corrupt state.
        XCTAssertEqual(sp_thermal_auto_observe(&a, Double.nan, 1.0, 60, 0, quiet40, 1, 0, nil, nil, nil), 0)
        XCTAssertEqual(sp_thermal_auto_observe(&a, 73.0, 0.0, 60, 0, quiet40, 1, 0, nil, nil, nil), 0)
        XCTAssertEqual(sp_thermal_auto_observe(&a, 74.0, 1.0, 60, 999, 0, 1, 0, nil, nil, nil), 0)
        XCTAssertEqual(sp_thermal_auto_observe(nil, 75.0, 1.0, 60, 0, quiet40, 1, 0, nil, nil, nil), 0)
    }
}

import XCTest

/// In-game touch menu Quick Controls: live Frame Rate cap and Thermal Saver updates, NSUserDefaults
/// persistence, refresh-rate-filtered cap options, cursor-centering math/bounds/state transitions,
/// prompt-free Paste handoff routing, and privacy/platform invariants (shims/appkit/spthermal_policy.c,
/// shims/appkit/spquickcontrols.h, shims/appkit/spthermal.m, shims/appkit/spevent.m, and
/// shims/appkit/spclipboard.m).
final class QuickControlsTests: XCTestCase {
    private static let sec: UInt64 = 1_000_000_000
    private static let cooldown = UInt64(SP_THERMAL_COOLDOWN_NS)

    private func capOptions(hz: Int32, isPhone: Int32 = 0, currentCap: Int64) -> [Int32] {
        var buf = [Int32](repeating: -1, count: Int(SP_THERMAL_MAX_CAP_OPTIONS))
        let count = Int(sp_thermal_cap_options(hz, isPhone, currentCap, &buf, Int32(buf.count)))
        return Array(buf.prefix(count))
    }

    // MARK: - Live Frame Rate cap and Thermal Saver mid-session updates

    func testLiveUserFpsCapUpdatesAndNormalization() {
        var st = sp_thermal_state()
        sp_thermal_init(&st, 0, 0, SP_THERMAL_NOMINAL, 120)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)

        // Switching across presets updates effective FPS immediately and reports change accurately.
        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 60), 1)
        XCTAssertEqual(st.user_fps_cap, 60)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 60)
        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 60), 0, "re-selecting active preset is a no-op")

        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 40), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)

        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 30), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 0), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)

        // Out-of-range and 64-bit truncated values normalize safely to 0 (Unlimited).
        let low32Is30 = (Int64(1) << 32) | 30
        for bad: Int64 in [-1, 15, 45, 120, Int64.max, Int64.min, low32Is30] {
            XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 30), 1)
            XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, bad), 1)
            XCTAssertEqual(st.user_fps_cap, 0, "expected normalization to 0 for \(bad)")
            XCTAssertEqual(sp_thermal_effective_fps(&st), 0)
        }

        // Switching live away from a non-preset dev env override (SP_FPS_CAP=45) works cleanly.
        sp_thermal_init(&st, 45, 0, SP_THERMAL_NOMINAL, 120)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 45)
        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 30), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        // Null state pointer fails closed.
        XCTAssertEqual(sp_thermal_set_user_fps_cap(nil, 30), 0)
    }

    func testLiveUserFpsCapRespectsActiveThermalSaverAndRecovery() {
        var st = sp_thermal_state()
        sp_thermal_init(&st, 0, 1, SP_THERMAL_SERIOUS, 120)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        // Start a step-up cooldown toward Fair (40 fps recovery on 120 Hz).
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 10 * Self.sec), 0)
        XCTAssertEqual(st.cooldown_active, 1)

        // Setting user cap to 60 while thermally capped at 30 keeps effective cap at 30 and preserves cooldown.
        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 60), 0)
        XCTAssertEqual(st.user_fps_cap, 60)
        XCTAssertEqual(st.thermal_cap, 30)
        XCTAssertEqual(st.cooldown_active, 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        // Cooldown completes to 40 fps recovery, then Nominal releases to the user's live 60 fps cap.
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 10 * Self.sec + Self.cooldown), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)

        // Choosing a stricter 30 fps user cap during 40 fps recovery takes effect immediately.
        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 30), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        // Raising user cap back to 60 returns to the active 40 fps thermal recovery cap, then 60 at Nominal.
        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 60), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 60 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_NOMINAL, 60 * Self.sec + Self.cooldown), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 60)
    }

    func testLiveThermalSaverToggleOnAndOffMidSession() {
        // 1. Turning Thermal Saver ON while Nominal or Fair does not throttle prematurely.
        var st = sp_thermal_state()
        sp_thermal_init(&st, 0, 0, SP_THERMAL_NOMINAL, 120)
        XCTAssertEqual(sp_thermal_set_saver_enabled(&st, 1, SP_THERMAL_NOMINAL, 5 * Self.sec), 0)
        XCTAssertEqual(st.saver_enabled, 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)

        sp_thermal_init(&st, 0, 0, SP_THERMAL_FAIR, 120)
        XCTAssertEqual(sp_thermal_set_saver_enabled(&st, 1, SP_THERMAL_FAIR, 5 * Self.sec), 0)
        XCTAssertEqual(st.saver_enabled, 1)
        XCTAssertEqual(st.thermal_cap, 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)

        // 2. Turning Thermal Saver ON while already Serious caps immediately at 30 fps and supports cooldown recovery.
        sp_thermal_init(&st, 0, 0, SP_THERMAL_NOMINAL, 120)
        XCTAssertEqual(sp_thermal_set_saver_enabled(&st, 1, SP_THERMAL_SERIOUS, 10 * Self.sec), 1)
        XCTAssertEqual(st.level, SP_THERMAL_SERIOUS)
        XCTAssertEqual(st.thermal_cap, SP_THERMAL_SERIOUS_FPS)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)

        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_FAIR, 20 * Self.sec), 0)
        XCTAssertEqual(st.cooldown_active, 1)
        // Re-asserting saver enabled=1 while already enabled preserves the in-progress cooldown instead of resetting it.
        XCTAssertEqual(sp_thermal_set_saver_enabled(&st, 1, SP_THERMAL_FAIR, 35 * Self.sec), 0)
        XCTAssertEqual(st.cooldown_active, 1)
        XCTAssertEqual(st.cooldown_since_ns, 20 * Self.sec)
        XCTAssertEqual(sp_thermal_set_saver_enabled(&st, 1, SP_THERMAL_FAIR, 20 * Self.sec + Self.cooldown), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_RECOVERY_FPS)

        // 3. Turning Thermal Saver OFF while throttled clears thermal_cap and cooldown immediately, restoring user cap.
        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 60), 0)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_CRITICAL, 70 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_CRITICAL_FPS)
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_SERIOUS, 80 * Self.sec), 0)
        XCTAssertEqual(st.cooldown_active, 1)

        XCTAssertEqual(sp_thermal_set_saver_enabled(&st, 0, SP_THERMAL_SERIOUS, 85 * Self.sec), 1)
        XCTAssertEqual(st.saver_enabled, 0)
        XCTAssertEqual(st.thermal_cap, 0)
        XCTAssertEqual(st.cooldown_active, 0)
        XCTAssertEqual(st.cooldown_since_ns, 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 60)

        // 4. Turning Thermal Saver ON while Critical overrides a 30 fps user cap down to 20 fps.
        sp_thermal_init(&st, 30, 0, SP_THERMAL_NOMINAL, 60)
        XCTAssertEqual(sp_thermal_set_saver_enabled(&st, 1, SP_THERMAL_SERIOUS, 10 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(sp_thermal_set_saver_enabled(&st, 0, SP_THERMAL_SERIOUS, 12 * Self.sec), 0)
        XCTAssertEqual(sp_thermal_set_saver_enabled(&st, 1, SP_THERMAL_CRITICAL, 15 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), SP_THERMAL_CRITICAL_FPS)

        // Turning OFF with Unlimited user cap releases completely to 0.
        XCTAssertEqual(sp_thermal_set_user_fps_cap(&st, 0), 0)
        XCTAssertEqual(sp_thermal_set_saver_enabled(&st, 0, SP_THERMAL_CRITICAL, 20 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 0)

        // Null state pointer fails closed.
        XCTAssertEqual(sp_thermal_set_saver_enabled(nil, 1, SP_THERMAL_CRITICAL, 0), 0)
    }

    // MARK: - Persistence through NSUserDefaults

    func testQuickControlPersistenceMatchesSettingsAndRoundTrips() throws {
        let defaults = try scratchDefaults()

        let capKey = SP_FPS_CAP_KEY
        let saverKey = SP_THERMAL_SAVER_KEY
        var source: UnsafePointer<CChar>?

        // Valid presets persist as integers and resolve as "Settings".
        for preset: Int64 in [60, 40, 30] {
            sp_qc_persist_fps_cap(defaults, preset, capKey)
            XCTAssertEqual(defaults.object(forKey: capKey) as? Int, Int(preset))
            let resolved = sp_thermal_resolve_fps_cap(nil, Int64(defaults.integer(forKey: capKey)), &source)
            XCTAssertEqual(resolved, Int32(preset))
            XCTAssertEqual(source.map(String.init(cString:)), "Settings")
        }

        // Legacy 48 persists as 40 (not Unlimited).
        sp_qc_persist_fps_cap(defaults, 48, capKey)
        XCTAssertEqual(defaults.object(forKey: capKey) as? Int, 40)

        // Unlimited (0) removes the key cleanly rather than leaving a stale integer.
        sp_qc_persist_fps_cap(defaults, 0, capKey)
        XCTAssertNil(defaults.object(forKey: capKey))
        XCTAssertEqual(sp_thermal_resolve_fps_cap(nil, Int64(defaults.integer(forKey: capKey)), &source), 0)
        XCTAssertEqual(source.map(String.init(cString:)), "default")

        // Invalid and 64-bit-truncated caps also clear the key cleanly.
        let low32Is60 = (Int64(1) << 32) | 60
        for invalid: Int64 in [-10, 15, 45, 120, low32Is60] {
            sp_qc_persist_fps_cap(defaults, 30, capKey)
            sp_qc_persist_fps_cap(defaults, invalid, capKey)
            XCTAssertNil(defaults.object(forKey: capKey), "invalid cap \(invalid) should clear key")
        }

        // Thermal Saver sets true for ON and removes the key for OFF.
        sp_qc_persist_saver(defaults, true, saverKey)
        XCTAssertEqual(defaults.object(forKey: saverKey) as? Bool, true)
        XCTAssertEqual(sp_thermal_resolve_saver(nil, defaults.bool(forKey: saverKey) ? 1 : 0, &source), 1)
        XCTAssertEqual(source.map(String.init(cString:)), "Settings")

        sp_qc_persist_saver(defaults, false, saverKey)
        XCTAssertNil(defaults.object(forKey: saverKey))
        XCTAssertEqual(sp_thermal_resolve_saver(nil, defaults.bool(forKey: saverKey) ? 1 : 0, &source), 0)
        XCTAssertEqual(source.map(String.init(cString:)), "default")

        // Nil defaults or empty keys are harmless no-ops.
        sp_qc_persist_fps_cap(nil, 30, capKey)
        sp_qc_persist_fps_cap(defaults, 30, "")
        sp_qc_persist_saver(nil, true, saverKey)
        sp_qc_persist_saver(defaults, true, "")
    }

    // MARK: - Refresh-rate-filtered cap menu options and titles

    func testRefreshRateFilteredCapMenuOptions() {
        // 120 Hz ProMotion iPad (with or without key): Unlimited, 60, 40, 30.
        for key: Int32 in [0, 1] {
            let ipad120 = sp_thermal_effective_display_hz(120, 0, key)
            XCTAssertEqual(ipad120, 120)
            XCTAssertEqual(capOptions(hz: ipad120, isPhone: 0, currentCap: 0), [0, 60, 40, 30])
            XCTAssertEqual(capOptions(hz: ipad120, isPhone: 0, currentCap: 30), [0, 60, 40, 30])
            XCTAssertEqual(capOptions(hz: ipad120, isPhone: 0, currentCap: 60), [0, 60, 40, 30])
            // Legacy saved 48 normalizes to 40, so 48 never appears.
            XCTAssertEqual(capOptions(hz: ipad120, isPhone: 0, currentCap: 48), [0, 60, 40, 30])
        }

        // 120 Hz ProMotion iPhone (with or without key): Unlimited, Automatic, 40, 30 (Unlimited stays at 60).
        for key: Int32 in [0, 1] {
            let iphone120 = sp_thermal_effective_display_hz(120, 1, key)
            XCTAssertEqual(iphone120, 120)
            XCTAssertEqual(capOptions(hz: iphone120, isPhone: 1, currentCap: 0), [0, SP_FPS_CAP_AUTO, 40, 30])
            XCTAssertEqual(capOptions(hz: iphone120, isPhone: 1, currentCap: Int64(SP_FPS_CAP_AUTO)), [0, SP_FPS_CAP_AUTO, 40, 30])
            XCTAssertEqual(capOptions(hz: iphone120, isPhone: 1, currentCap: 40), [0, SP_FPS_CAP_AUTO, 40, 30])
            XCTAssertEqual(capOptions(hz: iphone120, isPhone: 1, currentCap: 48), [0, SP_FPS_CAP_AUTO, 40, 30])
            // Persisted 60 from an iPad backup stays visible on a 120 Hz iPhone.
            XCTAssertEqual(capOptions(hz: iphone120, isPhone: 1, currentCap: 60), [0, SP_FPS_CAP_AUTO, 60, 40, 30])
        }

        // Automatic is NEVER shown on iPads or 60 Hz iPhones, even if persisted in currentCap.
        XCTAssertEqual(capOptions(hz: 120, isPhone: 0, currentCap: Int64(SP_FPS_CAP_AUTO)), [0, 60, 40, 30])
        XCTAssertEqual(capOptions(hz: 60, isPhone: 1, currentCap: Int64(SP_FPS_CAP_AUTO)), [0, 30])
        XCTAssertEqual(capOptions(hz: 60, isPhone: 0, currentCap: Int64(SP_FPS_CAP_AUTO)), [0, 30])

        // 60 Hz iPhone and 60 Hz iPad (with or without key): Unlimited and 30.
        for isPhone: Int32 in [0, 1] {
            for key: Int32 in [0, 1] {
                let hz60 = sp_thermal_effective_display_hz(60, isPhone, key)
                XCTAssertEqual(hz60, 60)
                XCTAssertEqual(capOptions(hz: hz60, isPhone: isPhone, currentCap: 0), [0, 30])
                XCTAssertEqual(capOptions(hz: hz60, isPhone: isPhone, currentCap: 30), [0, 30])
            }
        }

        // A preset persisted on a 120 Hz display (60 or 40; legacy 48 -> 40) remains visible on a 60 Hz screen.
        XCTAssertEqual(capOptions(hz: 60, isPhone: 0, currentCap: 60), [0, 60, 30])
        XCTAssertEqual(capOptions(hz: 60, isPhone: 1, currentCap: 48), [0, 40, 30])
        XCTAssertEqual(capOptions(hz: 60, isPhone: 0, currentCap: 40), [0, 40, 30])

        // Non-preset, negative, and 64-bit-truncated caps are ignored on 60 Hz screens.
        let low32Is40 = (Int64(1) << 32) | 40
        let low32Is48 = (Int64(1) << 32) | 48
        for bad: Int64 in [-1, 45, 90, 120, low32Is40, low32Is48] {
            XCTAssertEqual(capOptions(hz: 60, isPhone: 1, currentCap: bad), [0, 30])
        }

        // Unknown/zero/negative refresh rates fall back safely to <= 60 Hz options.
        XCTAssertEqual(capOptions(hz: 0, isPhone: 0, currentCap: 0), [0, 30])
        XCTAssertEqual(capOptions(hz: -60, isPhone: 1, currentCap: 0), [0, 30])

        // Buffer capacity bounds and NULL output safety.
        XCTAssertEqual(sp_thermal_cap_options(120, 0, 0, nil, 4), 0)
        var small = [Int32](repeating: -1, count: 4)
        XCTAssertEqual(sp_thermal_cap_options(120, 0, 0, &small, 0), 0)
        XCTAssertEqual(small, [-1, -1, -1, -1])
        XCTAssertEqual(sp_thermal_cap_options(120, 0, 0, &small, 2), 2)
        XCTAssertEqual(small, [0, 60, -1, -1])
    }

    func testSettingsAndQuickControlsShowIdenticalChoicesPerDeviceKind() {
        withCleanStandardDefaults {
            let configs: [(hz: Int, isPhone: Bool, key: Bool, expected: [Int32])] = [
                (120, true, false, [0, SP_FPS_CAP_AUTO, 40, 30]),
                (120, true, true, [0, SP_FPS_CAP_AUTO, 40, 30]),
                (60, true, false, [0, 30]),
                (60, true, true, [0, 30]),
                (120, false, false, [0, 60, 40, 30]),
                (120, false, true, [0, 60, 40, 30]),
                (60, false, false, [0, 30]),
                (60, false, true, [0, 30]),
            ]
            for cfg in configs {
                SPThermalRuntimeHarness.reset(withDisplayHz: cfg.hz, isPhone: cfg.isPhone, phoneHighRefresh: cfg.key)
                let layer = NSObject()
                SPThermalRuntimeHarness.attachLayer(layer)
                var userCap: Int32 = 0, saverOn: Int32 = 0, effFps: Int32 = 0, thermalCap: Int32 = 0
                var inactive: Int32 = 0, capEnv: Int32 = 0, saverEnv: Int32 = 0
                var opts = [Int32](repeating: -1, count: Int(SP_THERMAL_MAX_CAP_OPTIONS))
                var count: Int32 = 0
                SPThermalRuntimeHarness.quickStatus(
                    withUserCap: &userCap, saverOn: &saverOn, effectiveFps: &effFps, thermalCap: &thermalCap,
                    inactive: &inactive, capEnv: &capEnv, saverEnv: &saverEnv,
                    options: &opts, capacity: Int32(opts.count), optionCount: &count
                )
                let quickMenu = Array(opts.prefix(Int(count)))
                let effHz = sp_thermal_effective_display_hz(Int32(cfg.hz), cfg.isPhone ? 1 : 0, cfg.key ? 1 : 0)
                let settingsMenu = capOptions(hz: effHz, isPhone: cfg.isPhone ? 1 : 0, currentCap: 0)
                XCTAssertEqual(quickMenu, cfg.expected, "quick menu mismatch for \(cfg)")
                XCTAssertEqual(settingsMenu, quickMenu, "Settings and quick controls must match for \(cfg)")

                // Unlimited on 120 Hz iPhone with key must stay capped at 60 fps in runtime too.
                if cfg.isPhone && cfg.hz == 120 && cfg.key {
                    XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 60)
                    XCTAssertEqual(
                        sp_qc_frame_rate_menu_title(0, 60, 0, false, false, false),
                        "Frame Rate: Unlimited"
                    )
                } else {
                    XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 0)
                }
            }

            // Low Power Mode, cadence fallback, and Automatic show the active rate and reason in the Display menu.
            XCTAssertEqual(sp_qc_fps_option_title(SP_QC_FPS_AUTO), "Automatic")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(SP_QC_FPS_AUTO, 0, 0, false, false, false), "Frame Rate: Automatic (60 fps)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(SP_QC_FPS_AUTO, 60, 0, false, false, false), "Frame Rate: Automatic (60 fps)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(SP_QC_FPS_AUTO, 40, 0, false, false, false), "Frame Rate: Automatic (40 fps)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(SP_QC_FPS_AUTO, 60, 0, false, false, true), "Frame Rate: Automatic (60 fps, Env)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(SP_QC_FPS_AUTO, 40, 0, false, false, true), "Frame Rate: Automatic (40 fps, Env)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(SP_QC_FPS_AUTO, 30, 0, true, false, false), "Frame Rate: 30 fps (Low Power Mode)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(SP_QC_FPS_AUTO, 30, 0, false, false, false), "Frame Rate: 30 fps (Fallback)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(SP_QC_FPS_AUTO, 30, 30, false, false, false), "Frame Rate: 30 fps (Thermal)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(SP_QC_FPS_AUTO, 40, 0, false, true, false), "Frame Rate (Inactive)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(40, 30, 0, true, false, false), "Frame Rate: 30 fps (Low Power Mode)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(40, 30, 0, true, false, true), "Frame Rate: 30 fps (Low Power Mode, Env)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(40, 30, 0, false, false, false), "Frame Rate: 30 fps (Fallback)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(40, 30, 0, false, false, true), "Frame Rate: 30 fps (Fallback, Env)")
            XCTAssertEqual(sp_qc_frame_rate_menu_title(40, 30, 30, false, false, false), "Frame Rate: 30 fps (Thermal)")
        }
    }

    func testAutomaticRuntimeHarnessFullCycleAndOtherChoicesUnchanged() {
        withCleanStandardDefaults {
            // Persist Automatic via quick-control persistence helper and verify round-trip.
            sp_qc_persist_fps_cap(UserDefaults.standard, Int64(SP_QC_FPS_AUTO), SP_FPS_CAP_KEY)
            XCTAssertEqual(UserDefaults.standard.integer(forKey: SP_FPS_CAP_KEY), Int(SP_QC_FPS_AUTO))

            // 1. ProMotion iPhone (120 Hz): full 60 -> 40 -> 60 runtime cycle.
            SPThermalRuntimeHarness.reset(withDisplayHz: 120, isPhone: true, phoneHighRefresh: false)
            SPThermalRuntimeHarness.setVirtualClockEnabled(true)
            SPThermalRuntimeHarness.setVirtualTimeSeconds(100.0)
            SPThermalRuntimeHarness.setInstructionsReadable(true)
            SPThermalRuntimeHarness.setInstructions(1_000_000_000)

            let layer = NSObject()
            SPThermalRuntimeHarness.attachLayer(layer)

            // Starts at 60: presents identically to Unlimited (zero interception, zero screen-rate wish).
            XCTAssertEqual(SPThermalRuntimeHarness.autoWantedFlag(), 1)
            XCTAssertEqual(SPThermalRuntimeHarness.autoCurrentRate(), 60)
            XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 0)
            XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 0)
            XCTAssertEqual(SPThermalRuntimeHarness.capPacingActiveFlag(), 0)
            XCTAssertEqual(SPThermalRuntimeHarness.screenRateWanted(), 0)

            // Baseline tick at t=100, then grace ticks (t=101..104, < 105.0) with heavy work must NOT drop.
            var totalFrames: UInt64 = 0
            SPThermalRuntimeHarness.autoTick(withTotalFrames: totalFrames, activeMode: true)
            for _ in 0..<4 {
                SPThermalRuntimeHarness.advanceVirtualTimeSeconds(1.0)
                totalFrames += 60
                SPThermalRuntimeHarness.addMillions(ofInstructions:60.0 * 140.0)
                SPThermalRuntimeHarness.autoTick(withTotalFrames: totalFrames, activeMode: true)
                XCTAssertEqual(SPThermalRuntimeHarness.autoCurrentRate(), 60)
            }

            // 5 s heavy post-grace (t=105..109, 130 M instructions/frame) drops 60 -> 40 on the 5th second and engages 40 fps pacing.
            for i in 1...5 {
                SPThermalRuntimeHarness.advanceVirtualTimeSeconds(1.0)
                totalFrames += 60
                SPThermalRuntimeHarness.addMillions(ofInstructions:60.0 * 130.0)
                SPThermalRuntimeHarness.autoTick(withTotalFrames: totalFrames, activeMode: true)
                if i < 5 {
                    XCTAssertEqual(SPThermalRuntimeHarness.autoCurrentRate(), 60)
                }
            }
            XCTAssertEqual(SPThermalRuntimeHarness.autoCurrentRate(), 40)
            XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 40)
            XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 1)
            XCTAssertEqual(SPThermalRuntimeHarness.capPacingActiveFlag(), 1)
            XCTAssertEqual(SPThermalRuntimeHarness.screenRateWanted(), 40)

            // Quick status reports Automatic with active 40 fps.
            var userCap: Int32 = 0, saverOn: Int32 = 0, effFps: Int32 = 0, thermalCap: Int32 = 0
            var inactive: Int32 = 0, capEnv: Int32 = 0, saverEnv: Int32 = 0
            var opts = [Int32](repeating: -1, count: Int(SP_THERMAL_MAX_CAP_OPTIONS))
            var count: Int32 = 0
            SPThermalRuntimeHarness.quickStatus(
                withUserCap: &userCap, saverOn: &saverOn, effectiveFps: &effFps, thermalCap: &thermalCap,
                inactive: &inactive, capEnv: &capEnv, saverEnv: &saverEnv,
                options: &opts, capacity: Int32(opts.count), optionCount: &count
            )
            XCTAssertEqual(userCap, SP_FPS_CAP_AUTO)
            XCTAssertEqual(effFps, 40)
            XCTAssertEqual(sp_qc_frame_rate_menu_title(userCap, effFps, thermalCap, false, false, false),
                           "Frame Rate: Automatic (40 fps)")

            // 15 s quiet (55 M instructions/frame at 40 fps) returns 40 -> 60 and restores zero-interception Unlimited presentation.
            for i in 1...15 {
                SPThermalRuntimeHarness.advanceVirtualTimeSeconds(1.0)
                totalFrames += 40
                SPThermalRuntimeHarness.addMillions(ofInstructions:40.0 * 55.0)
                SPThermalRuntimeHarness.autoTick(withTotalFrames: totalFrames, activeMode: true)
                if i < 15 {
                    XCTAssertEqual(SPThermalRuntimeHarness.autoCurrentRate(), 40)
                }
            }
            XCTAssertEqual(SPThermalRuntimeHarness.autoCurrentRate(), 60)
            XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 0)
            XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 0)
            XCTAssertEqual(SPThermalRuntimeHarness.capPacingActiveFlag(), 0)
            XCTAssertEqual(SPThermalRuntimeHarness.screenRateWanted(), 0)

            // 2. Saved Automatic on iPad (120 Hz) or 60 Hz iPhone acts as Unlimited and keeps Automatic off.
            for (hz, isPhone) in [(120, false), (60, true)] {
                SPThermalRuntimeHarness.reset(withDisplayHz: hz, isPhone: isPhone, phoneHighRefresh: false)
                SPThermalRuntimeHarness.attachLayer(NSObject())
                XCTAssertEqual(SPThermalRuntimeHarness.autoWantedFlag(), 0)
                XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 0)
                XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 0)
                SPThermalRuntimeHarness.quickStatus(
                    withUserCap: &userCap, saverOn: &saverOn, effectiveFps: &effFps, thermalCap: &thermalCap,
                    inactive: &inactive, capEnv: &capEnv, saverEnv: &saverEnv,
                    options: &opts, capacity: Int32(opts.count), optionCount: &count
                )
                XCTAssertEqual(userCap, 0, "saved Automatic on non-ProMotion-iPhone must show as Unlimited")
            }

            // 3. Nothing changes with Unlimited, 40, or 30: autoWanted stays 0 and ticks are no-ops.
            for choice: Int32 in [0, 40, 30] {
                SPThermalRuntimeHarness.reset(withDisplayHz: 120, isPhone: true, phoneHighRefresh: false)
                SPThermalRuntimeHarness.setVirtualClockEnabled(true)
                SPThermalRuntimeHarness.setVirtualTimeSeconds(200.0)
                sp_qc_persist_fps_cap(UserDefaults.standard, Int64(choice), SP_FPS_CAP_KEY)
                SPThermalRuntimeHarness.attachLayer(NSObject())
                XCTAssertEqual(SPThermalRuntimeHarness.autoWantedFlag(), 0)
                XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), choice)
                SPThermalRuntimeHarness.advanceVirtualTimeSeconds(10.0)
                SPThermalRuntimeHarness.addMillions(ofInstructions:60.0 * 140.0)
                SPThermalRuntimeHarness.autoTick(withTotalFrames: 600, activeMode: true)
                XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), choice)
            }
        }
    }

    private func withCleanStandardDefaults(_ body: () throws -> Void) rethrows {
        func clean() { [SP_FPS_CAP_KEY, SP_THERMAL_SAVER_KEY].forEach { UserDefaults.standard.removeObject(forKey: $0) } }
        clean()
        defer { clean() }
        try body()
    }

    func testThermalInterceptPredicateAndLiveUncapState() {
        // Single-flag interception predicate truth table used by sp_thermal_sync_intercept_locked.
        XCTAssertEqual(sp_thermal_should_intercept(0, 0), 0)
        XCTAssertEqual(sp_thermal_should_intercept(1, 0), 1)
        XCTAssertEqual(sp_thermal_should_intercept(0, 1), 1, "must keep intercepting while deferred drawables remain")
        XCTAssertEqual(sp_thermal_should_intercept(1, 1), 1)
    }

    func testThermalRuntimeLiveUncapMidHandlerRaceRedrainsDeferredBeforeCurrent() {
        withCleanStandardDefaults {
            SPThermalRuntimeHarness.reset(withDisplayHz: 60)
            let layer = NSObject()
            SPThermalRuntimeHarness.attachLayer(layer)
            XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 0, "default Unlimited should not intercept")

            // Enable 30 fps live mid-session -> single atomic interception flag flips to 1.
            SPThermalRuntimeHarness.applyUserFpsCap(30)
            XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 30)
            XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 1)

            var presented: [(label: String, selector: String, interceptActive: Int32)] = []
            let now = SPThermalRuntimeHarness.nowSeconds()

            // Frame A: atTime: with no earlier pending drawables -> passes through immediately and stays pending.
            let cbA = SPTestThermalCommandBuffer()
            let drawA = SPTestThermalDrawable(label: "A", layer: layer)
            drawA.onPresent = { label, sel, active in presented.append((label, sel, active)) }
            XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(cbA, drawable: drawA, mode: SP_THERMAL_PRESENT_AT_TIME, explicitDuration: false, value: now + 0.001))
            cbA.fireScheduled()
            XCTAssertEqual(presented.map(\.label), ["A"])
            XCTAssertEqual(presented.last?.selector, "presentAtTime:")

            // Frame B: strictly future atTime: while A is pending -> defers onto sp_thermal_deferred_queue.
            let cbB = SPTestThermalCommandBuffer()
            let drawB = SPTestThermalDrawable(label: "B", layer: layer)
            drawB.onPresent = { label, sel, active in presented.append((label, sel, active)) }
            XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(cbB, drawable: drawB, mode: SP_THERMAL_PRESENT_AT_TIME, explicitDuration: false, value: now + 5.0))
            cbB.fireScheduled()
            XCTAssertEqual(presented.map(\.label), ["A"], "B must stay deferred while A is pending")
            XCTAssertEqual(SPThermalRuntimeHarness.deferredCount(), 1)
            XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 1)

            // Frame C: intercepted while capped. Its scheduled handler first runs initial drain (which stops
            // because 30 fps cap is still active and A is still pending), then checks addPresentedHandler:
            // right before acquiring sp_thermal_lock. Trigger live uncap at that exact boundary to verify:
            //   1. sp_thermal_intercept_active stays 1 after applyUserFpsCap(0) while B is still queued,
            //   2. C's use_original branch re-drains B BEFORE presenting C (["A", "B", "C"]),
            //   3. sp_thermal_intercept_active stays 1 during both B's and C's Metal handoff, and
            //   4. sp_thermal_intercept_active drops to 0 only after commit_drain finishes.
            let cbC = SPTestThermalCommandBuffer()
            let drawC = SPTestThermalDrawable(label: "C", layer: layer)
            var activeRightAfterUncap: Int32 = -1
            drawC.onRespondsToAddPresented = {
                SPThermalRuntimeHarness.applyUserFpsCap(0)
                activeRightAfterUncap = SPThermalRuntimeHarness.interceptActiveFlag()
            }
            drawC.onPresent = { label, sel, active in presented.append((label, sel, active)) }
            XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(cbC, drawable: drawC, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0))
            cbC.fireScheduled()
            SPThermalRuntimeHarness.flushPresentQueue()

            XCTAssertEqual(activeRightAfterUncap, 1, "live uncap must keep intercept flag 1 while B is undrained")
            XCTAssertEqual(presented.map(\.label), ["A", "B", "C"], "C must never overtake deferred B on mid-handler uncap")
            XCTAssertEqual(presented[1].selector, "presentAtTime:")
            XCTAssertEqual(presented[1].interceptActive, 1, "intercept flag must stay 1 until B has been handed to Metal")
            XCTAssertEqual(presented[2].selector, "present")
            XCTAssertEqual(presented[2].interceptActive, 1, "intercept flag must stay 1 until C has been handed to Metal")
            XCTAssertEqual(SPThermalRuntimeHarness.deferredCount(), 0)
            XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 0, "intercept flag must drop to 0 once drained")

            // Frame D arrives after drain completes -> fast-path returns false (zero interception).
            let cbD = SPTestThermalCommandBuffer()
            let drawD = SPTestThermalDrawable(label: "D", layer: layer)
            XCTAssertFalse(SPThermalRuntimeHarness.interceptPresent(cbD, drawable: drawD, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0))

            drawA.completePresented(atTime: now + 0.01667)
            SPThermalRuntimeHarness.flushPresentQueue()
            SPThermalRuntimeHarness.detachLayer(layer)
        }
    }

    func testThermalRuntimeAsyncUncapDrainClearsInterceptOnlyAfterMetalHandoff() {
        withCleanStandardDefaults {
            SPThermalRuntimeHarness.reset(withDisplayHz: 60)
            let layer = NSObject()
            SPThermalRuntimeHarness.attachLayer(layer)
            SPThermalRuntimeHarness.applyUserFpsCap(30)

            var presented: [(label: String, interceptActive: Int32)] = []
            let now = SPThermalRuntimeHarness.nowSeconds()

            let cbA = SPTestThermalCommandBuffer()
            let drawA = SPTestThermalDrawable(label: "A", layer: layer)
            drawA.onPresent = { label, _, active in presented.append((label, active)) }
            XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(cbA, drawable: drawA, mode: SP_THERMAL_PRESENT_AT_TIME, explicitDuration: false, value: now + 0.001))
            cbA.fireScheduled()

            let cbB = SPTestThermalCommandBuffer()
            let drawB = SPTestThermalDrawable(label: "B", layer: layer)
            drawB.onPresent = { label, _, active in presented.append((label, active)) }
            XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(cbB, drawable: drawB, mode: SP_THERMAL_PRESENT_AT_TIME, explicitDuration: false, value: now + 5.0))
            cbB.fireScheduled()
            XCTAssertEqual(SPThermalRuntimeHarness.deferredCount(), 1)

            // Live uncap with no Frame C: async drain presents B while intercept flag is still 1, then clears it.
            SPThermalRuntimeHarness.applyUserFpsCap(0)
            SPThermalRuntimeHarness.flushPresentQueue()

            XCTAssertEqual(presented.map(\.label), ["A", "B"])
            XCTAssertEqual(presented[1].interceptActive, 1, "intercept flag must stay 1 while B is handed to Metal")
            XCTAssertEqual(SPThermalRuntimeHarness.deferredCount(), 0)
            XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 0)

            let cbC = SPTestThermalCommandBuffer()
            let drawC = SPTestThermalDrawable(label: "C", layer: layer)
            XCTAssertFalse(SPThermalRuntimeHarness.interceptPresent(cbC, drawable: drawC, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0))

            drawA.completePresented(atTime: now + 0.01667)
            SPThermalRuntimeHarness.flushPresentQueue()
            SPThermalRuntimeHarness.detachLayer(layer)
        }
    }

    func testThermalRuntimePreAttachLivePickAndQuickStatus() {
        withCleanStandardDefaults {
            SPThermalRuntimeHarness.reset(withDisplayHz: 120)
            // Selecting 60 fps and Thermal Saver before the client attaches its CAMetalLayer carries into first attach.
            SPThermalRuntimeHarness.applyUserFpsCap(60)
            SPThermalRuntimeHarness.applySaverEnabled(true)

            var userCap: Int32 = -1, saverOn: Int32 = -1, eff: Int32 = -1, thermalCap: Int32 = -1
            var inactive: Int32 = -1, capEnv: Int32 = -1, saverEnv: Int32 = -1, optCount: Int32 = 0
            var opts = [Int32](repeating: -1, count: Int(SP_THERMAL_MAX_CAP_OPTIONS))
            SPThermalRuntimeHarness.quickStatus(withUserCap: &userCap, saverOn: &saverOn, effectiveFps: &eff,
                                                thermalCap: &thermalCap, inactive: &inactive, capEnv: &capEnv,
                                                saverEnv: &saverEnv, options: &opts, capacity: Int32(opts.count),
                                                optionCount: &optCount)
            XCTAssertEqual(userCap, 60)
            XCTAssertEqual(saverOn, 1)
            XCTAssertEqual(Array(opts.prefix(Int(optCount))), [0, 60, 40, 30])

            let layer = NSObject()
            SPThermalRuntimeHarness.attachLayer(layer)
            let expectedEff: Int32
            switch ProcessInfo.processInfo.thermalState {
            case .critical: expectedEff = SP_THERMAL_CRITICAL_FPS
            case .serious: expectedEff = SP_THERMAL_SERIOUS_FPS
            default: expectedEff = 60
            }
            XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), expectedEff)
            XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 1)

            SPThermalRuntimeHarness.applyUserFpsCap(0)
            SPThermalRuntimeHarness.applySaverEnabled(false)
            SPThermalRuntimeHarness.flushPresentQueue()
            XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 0)
            XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 0)
            SPThermalRuntimeHarness.detachLayer(layer)
        }
    }

    func testMenuTitleFormatting() {
        XCTAssertEqual(sp_qc_fps_option_title(0), "Unlimited")
        XCTAssertEqual(sp_qc_fps_option_title(60), "60 fps")
        XCTAssertEqual(sp_qc_fps_option_title(40), "40 fps")
        XCTAssertEqual(sp_qc_fps_option_title(30), "30 fps")

        XCTAssertEqual(sp_qc_frame_rate_menu_title(0, 0, 0, false, false, false), "Frame Rate: Unlimited")
        XCTAssertEqual(sp_qc_frame_rate_menu_title(60, 60, 0, false, false, false), "Frame Rate: 60 fps")
        XCTAssertEqual(sp_qc_frame_rate_menu_title(30, 30, 30, false, false, false), "Frame Rate: 30 fps")
        XCTAssertEqual(sp_qc_frame_rate_menu_title(0, 30, 30, false, false, false), "Frame Rate: 30 fps (Thermal)")
        XCTAssertEqual(sp_qc_frame_rate_menu_title(60, 40, 40, false, false, false), "Frame Rate: 40 fps (Thermal)")
        XCTAssertEqual(sp_qc_frame_rate_menu_title(30, 20, 20, false, false, false), "Frame Rate: 20 fps (Thermal)")
        XCTAssertEqual(sp_qc_frame_rate_menu_title(45, 45, 0, false, false, true), "Frame Rate: 45 fps (Env)")
        XCTAssertEqual(sp_qc_frame_rate_menu_title(0, 0, 0, false, false, true), "Frame Rate: Unlimited (Env)")
        XCTAssertEqual(sp_qc_frame_rate_menu_title(30, 30, 0, false, true, false), "Frame Rate (Inactive)")

        XCTAssertEqual(sp_qc_thermal_saver_title(true, false, false), "Thermal Saver: On")
        XCTAssertEqual(sp_qc_thermal_saver_title(false, false, false), "Thermal Saver: Off")
        XCTAssertEqual(sp_qc_thermal_saver_title(true, false, true), "Thermal Saver: On (Env)")
        XCTAssertEqual(sp_qc_thermal_saver_title(false, false, true), "Thermal Saver: Off (Env)")
        XCTAssertEqual(sp_qc_thermal_saver_title(true, true, false), "Thermal Saver (Inactive)")
    }

    // MARK: - Cursor centering math, bounds clamping, and mouselook/input state transitions

    func testCursorCenterPointAndBoundsClamping() {
        // iPad full-screen bounds and iPhone Dynamic-Island-trimmed game rect.
        var center = sp_qc_point(x: -1, y: -1)
        XCTAssertEqual(sp_qc_center_point(sp_qc_size(width: 1194, height: 834), &center), 1)
        XCTAssertEqual(center.x, 597.0, accuracy: 1e-9)
        XCTAssertEqual(center.y, 417.0, accuracy: 1e-9)

        XCTAssertEqual(sp_qc_center_point(sp_qc_size(width: 819, height: 402), &center), 1)
        XCTAssertEqual(center.x, 409.5, accuracy: 1e-9)
        XCTAssertEqual(center.y, 201.0, accuracy: 1e-9)

        // NULL out pointer still validates bounds cleanly.
        XCTAssertEqual(sp_qc_center_point(sp_qc_size(width: 800, height: 600), nil), 1)
        XCTAssertEqual(sp_qc_center_point(sp_qc_size(width: 0, height: 600), nil), 0)

        // Invalid/degenerate bounds return 0 and reset output to (0, 0).
        let invalidSizes = [
            sp_qc_size(width: 0, height: 0),
            sp_qc_size(width: 0, height: 402),
            sp_qc_size(width: 819, height: 0),
            sp_qc_size(width: -819, height: 402),
            sp_qc_size(width: 819, height: -402),
            sp_qc_size(width: .nan, height: 402),
            sp_qc_size(width: 819, height: .nan),
            sp_qc_size(width: .infinity, height: 402),
            sp_qc_size(width: 819, height: -.infinity),
        ]
        for size in invalidSizes {
            center = sp_qc_point(x: 99, y: 99)
            XCTAssertEqual(sp_qc_center_point(size, &center), 0)
            XCTAssertEqual(center.x, 0.0)
            XCTAssertEqual(center.y, 0.0)
        }

        // Clamping covers interior, negative, over-max, Inf, NaN, and degenerate bounds.
        let bounds = sp_qc_size(width: 819, height: 402)
        let inside = sp_qc_clamp_point(sp_qc_point(x: 120, y: 300), bounds)
        XCTAssertEqual(inside.x, 120.0, accuracy: 1e-9)
        XCTAssertEqual(inside.y, 300.0, accuracy: 1e-9)

        let low = sp_qc_clamp_point(sp_qc_point(x: -55, y: -.infinity), bounds)
        XCTAssertEqual(low.x, 0.0)
        XCTAssertEqual(low.y, 0.0)

        let high = sp_qc_clamp_point(sp_qc_point(x: 1500, y: .infinity), bounds)
        XCTAssertEqual(high.x, 819.0)
        XCTAssertEqual(high.y, 402.0)

        let nanPt = sp_qc_clamp_point(sp_qc_point(x: .nan, y: .nan), bounds)
        XCTAssertEqual(nanPt.x, 409.5, accuracy: 1e-9)
        XCTAssertEqual(nanPt.y, 201.0, accuracy: 1e-9)

        let zeroClamp = sp_qc_clamp_point(sp_qc_point(x: 50, y: 50), sp_qc_size(width: 0, height: -10))
        XCTAssertEqual(zeroClamp.x, 0.0)
        XCTAssertEqual(zeroClamp.y, 0.0)
    }

    func testCursorCenteringRespectsMouselookButtonsAndInputModes() {
        let iphoneGame = sp_qc_size(width: 819, height: 402)
        let ipadGame = sp_qc_size(width: 1194, height: 834)

        // 1. Touch/gamepad idle (pointer outside, drifted corner cursor and stale offset):
        // centers mouse and pointer, clears offset so Dynamic Island strip exclusion stays intact,
        // and requests a zero-delta SPMouseMoved.
        var idle = sp_qc_cursor_state(
            mouse: sp_qc_point(x: 12, y: 8),
            pointer: sp_qc_point(x: 700, y: 390),
            pointer_offset: sp_qc_point(x: -688, y: -382),
            pointer_by_mouse: 1,
            pointer_inside: 0,
            mouse_frozen: 0,
            mouse_buttons: 0,
            assistive_mouse: 1,
            post_mouse_moved: 0,
            applied: 0
        )
        XCTAssertEqual(sp_qc_can_center_cursor(&idle, iphoneGame), 1)
        XCTAssertEqual(sp_qc_center_cursor(&idle, iphoneGame), 1)
        XCTAssertEqual(idle.applied, 1)
        XCTAssertEqual(idle.mouse.x, 409.5, accuracy: 1e-9)
        XCTAssertEqual(idle.mouse.y, 201.0, accuracy: 1e-9)
        XCTAssertEqual(idle.pointer.x, 409.5, accuracy: 1e-9)
        XCTAssertEqual(idle.pointer.y, 201.0, accuracy: 1e-9)
        XCTAssertEqual(idle.pointer_offset.x, 0.0)
        XCTAssertEqual(idle.pointer_offset.y, 0.0)
        XCTAssertEqual(idle.pointer_by_mouse, 0)
        XCTAssertEqual(idle.post_mouse_moved, 1)

        // 2. Mouselook active with no button held (mouse_frozen == 1, mouse_buttons == 0): centers mouse
        // anchor, clears offset, preserves pointer, and MUST NOT post SPMouseMoved (avoids spinning camera).
        var frozen = sp_qc_cursor_state(
            mouse: sp_qc_point(x: 50, y: 60),
            pointer: sp_qc_point(x: 300, y: 250),
            pointer_offset: sp_qc_point(x: -250, y: -190),
            pointer_by_mouse: 1,
            pointer_inside: 1,
            mouse_frozen: 1,
            mouse_buttons: 0,
            assistive_mouse: 1,
            post_mouse_moved: 1,
            applied: 0
        )
        XCTAssertEqual(sp_qc_can_center_cursor(&frozen, iphoneGame), 1)
        XCTAssertEqual(sp_qc_center_cursor(&frozen, iphoneGame), 1)
        XCTAssertEqual(frozen.applied, 1)
        XCTAssertEqual(frozen.mouse.x, 409.5, accuracy: 1e-9)
        XCTAssertEqual(frozen.mouse.y, 201.0, accuracy: 1e-9)
        XCTAssertEqual(frozen.pointer.x, 300.0, accuracy: 1e-9)
        XCTAssertEqual(frozen.pointer.y, 250.0, accuracy: 1e-9)
        XCTAssertEqual(frozen.pointer_offset.x, 0.0)
        XCTAssertEqual(frozen.pointer_offset.y, 0.0)
        XCTAssertEqual(frozen.post_mouse_moved, 0)

        // Mouselook active WITH a button held (mouse_frozen == 1, mouse_buttons != 0): disabled so the
        // button-up event is never stamped with relocated center coordinates.
        var frozenHeld = sp_qc_cursor_state(
            mouse: sp_qc_point(x: 50, y: 60),
            pointer: sp_qc_point(x: 300, y: 250),
            pointer_offset: sp_qc_point(x: -250, y: -190),
            pointer_by_mouse: 1,
            pointer_inside: 1,
            mouse_frozen: 1,
            mouse_buttons: 1,
            assistive_mouse: 1,
            post_mouse_moved: 1,
            applied: 1
        )
        XCTAssertEqual(sp_qc_can_center_cursor(&frozenHeld, iphoneGame), 0)
        XCTAssertEqual(sp_qc_center_cursor(&frozenHeld, iphoneGame), 0)
        XCTAssertEqual(frozenHeld.applied, 0)
        XCTAssertEqual(frozenHeld.mouse.x, 50.0, accuracy: 1e-9)
        XCTAssertEqual(frozenHeld.mouse.y, 60.0, accuracy: 1e-9)
        XCTAssertEqual(frozenHeld.pointer.x, 300.0, accuracy: 1e-9)
        XCTAssertEqual(frozenHeld.pointer.y, 250.0, accuracy: 1e-9)
        XCTAssertEqual(frozenHeld.post_mouse_moved, 0)

        // 3. Button held while unlocked (touch or AssistiveTouch): disabled and returns 0, leaving both
        // mouse and pointer untouched so a stationary button release is never relocated onto screen center.
        var heldTouch = sp_qc_cursor_state(
            mouse: sp_qc_point(x: 20, y: 30),
            pointer: sp_qc_point(x: 20, y: 30),
            pointer_offset: sp_qc_point(x: 0, y: 0),
            pointer_by_mouse: 0,
            pointer_inside: 0,
            mouse_frozen: 0,
            mouse_buttons: 1,
            assistive_mouse: 1,
            post_mouse_moved: 1,
            applied: 1
        )
        XCTAssertEqual(sp_qc_can_center_cursor(&heldTouch, iphoneGame), 0)
        XCTAssertEqual(sp_qc_center_cursor(&heldTouch, iphoneGame), 0)
        XCTAssertEqual(heldTouch.applied, 0)
        XCTAssertEqual(heldTouch.mouse.x, 20.0, accuracy: 1e-9)
        XCTAssertEqual(heldTouch.mouse.y, 30.0, accuracy: 1e-9)
        XCTAssertEqual(heldTouch.pointer.x, 20.0, accuracy: 1e-9)
        XCTAssertEqual(heldTouch.pointer.y, 30.0, accuracy: 1e-9)
        XCTAssertEqual(heldTouch.post_mouse_moved, 0)

        // 4. iPhone AssistiveTouch actively hovering: preserves real pointer, computes exact offset to center.
        var assistive = sp_qc_cursor_state(
            mouse: sp_qc_point(x: 100, y: 50),
            pointer: sp_qc_point(x: 100, y: 50),
            pointer_offset: sp_qc_point(x: 0, y: 0),
            pointer_by_mouse: 1,
            pointer_inside: 1,
            mouse_frozen: 0,
            mouse_buttons: 0,
            assistive_mouse: 1,
            post_mouse_moved: 0,
            applied: 0
        )
        XCTAssertEqual(sp_qc_can_center_cursor(&assistive, iphoneGame), 1)
        XCTAssertEqual(sp_qc_center_cursor(&assistive, iphoneGame), 1)
        XCTAssertEqual(assistive.mouse.x, 409.5, accuracy: 1e-9)
        XCTAssertEqual(assistive.mouse.y, 201.0, accuracy: 1e-9)
        XCTAssertEqual(assistive.pointer.x, 100.0, accuracy: 1e-9)
        XCTAssertEqual(assistive.pointer.y, 50.0, accuracy: 1e-9)
        XCTAssertEqual(assistive.pointer_offset.x, 309.5, accuracy: 1e-9)
        XCTAssertEqual(assistive.pointer_offset.y, 151.0, accuracy: 1e-9)
        XCTAssertEqual(assistive.post_mouse_moved, 1)

        // AssistiveTouch hovering with an unlocked button held is also disabled (no relocated release).
        assistive.mouse = sp_qc_point(x: 100, y: 50)
        assistive.pointer_offset = sp_qc_point(x: 0, y: 0)
        assistive.mouse_buttons = 1
        XCTAssertEqual(sp_qc_can_center_cursor(&assistive, iphoneGame), 0)
        XCTAssertEqual(sp_qc_center_cursor(&assistive, iphoneGame), 0)
        XCTAssertEqual(assistive.mouse.x, 100.0, accuracy: 1e-9)
        XCTAssertEqual(assistive.mouse.y, 50.0, accuracy: 1e-9)
        XCTAssertEqual(assistive.pointer.x, 100.0, accuracy: 1e-9)
        XCTAssertEqual(assistive.post_mouse_moved, 0)
        assistive.mouse_buttons = 0

        // AssistiveTouch pointer within 0.5 pt of center snaps offset to zero (matching sp_set_apart).
        assistive.pointer = sp_qc_point(x: 409.7, y: 200.8)
        XCTAssertEqual(sp_qc_center_cursor(&assistive, iphoneGame), 1)
        XCTAssertEqual(assistive.pointer_offset.x, 0.0)
        XCTAssertEqual(assistive.pointer_offset.y, 0.0)

        // AssistiveTouch pointer parked over Dynamic Island strip (x = -30) still centers cleanly.
        assistive.pointer = sp_qc_point(x: -30, y: 201)
        XCTAssertEqual(sp_qc_center_cursor(&assistive, iphoneGame), 1)
        XCTAssertEqual(assistive.pointer_offset.x, 439.5, accuracy: 1e-9)
        XCTAssertEqual(assistive.pointer_offset.y, 0.0)

        // Non-finite AssistiveTouch pointer falls back cleanly without producing NaN offset.
        assistive.pointer = sp_qc_point(x: .nan, y: 100)
        XCTAssertEqual(sp_qc_center_cursor(&assistive, iphoneGame), 1)
        XCTAssertEqual(assistive.pointer_offset.x, 0.0)
        XCTAssertEqual(assistive.pointer_offset.y, 0.0)

        // 5. iPad real hardware pointer actively hovering (unlocked): UIKit owns the system pointer, so
        // Center Cursor is disabled, returns 0, and leaves mouse aligned with pointer (never splitting
        // clicks from the visible cursor).
        var ipadHover = sp_qc_cursor_state(
            mouse: sp_qc_point(x: 80, y: 90),
            pointer: sp_qc_point(x: 80, y: 90),
            pointer_offset: sp_qc_point(x: 0, y: 0),
            pointer_by_mouse: 1,
            pointer_inside: 1,
            mouse_frozen: 0,
            mouse_buttons: 0,
            assistive_mouse: 0,
            post_mouse_moved: 1,
            applied: 1
        )
        XCTAssertEqual(sp_qc_can_center_cursor(&ipadHover, ipadGame), 0)
        XCTAssertEqual(sp_qc_center_cursor(&ipadHover, ipadGame), 0)
        XCTAssertEqual(ipadHover.applied, 0)
        XCTAssertEqual(ipadHover.post_mouse_moved, 0)
        XCTAssertEqual(ipadHover.mouse.x, 80.0, accuracy: 1e-9)
        XCTAssertEqual(ipadHover.mouse.y, 90.0, accuracy: 1e-9)
        XCTAssertEqual(ipadHover.pointer.x, 80.0, accuracy: 1e-9)
        XCTAssertEqual(ipadHover.pointer.y, 90.0, accuracy: 1e-9)

        // 6. Invalid view size or nil state reports disabled, leaves state untouched, and returns 0.
        var bad = idle
        bad.post_mouse_moved = 1
        bad.applied = 1
        XCTAssertEqual(sp_qc_can_center_cursor(&bad, sp_qc_size(width: 0, height: 834)), 0)
        XCTAssertEqual(sp_qc_center_cursor(&bad, sp_qc_size(width: 0, height: 834)), 0)
        XCTAssertEqual(bad.applied, 0)
        XCTAssertEqual(bad.post_mouse_moved, 0)
        XCTAssertEqual(bad.mouse.x, idle.mouse.x)
        XCTAssertEqual(bad.mouse.y, idle.mouse.y)
        XCTAssertEqual(sp_qc_can_center_cursor(nil, ipadGame), 0)
        XCTAssertEqual(sp_qc_center_cursor(nil, ipadGame), 0)
    }

    // MARK: - Touch edit menu Paste routing

    func testPasteRoutingCoversAllFocusAndKeyboardStates() {
        // Command held (hardware Cmd+V) always ignores to prevent double paste.
        XCTAssertEqual(sp_qc_paste_route(1, 0, 0, 0), SP_QC_PASTE_IGNORE)
        XCTAssertEqual(sp_qc_paste_route(1, 1, 0, 0), SP_QC_PASTE_IGNORE)
        XCTAssertEqual(sp_qc_paste_route(1, 1, 1, 1), SP_QC_PASTE_IGNORE)

        // Login/character screens (and hidden UI once sphover.m's 30-frame debounce clears focus_known):
        // direct prompt-free Cmd+V.
        XCTAssertEqual(sp_qc_paste_route(0, 0, 0, 0), SP_QC_PASTE_CMD_V)
        XCTAssertEqual(sp_qc_paste_route(0, 0, 1, 0), SP_QC_PASTE_CMD_V)
        XCTAssertEqual(sp_qc_paste_route(0, 0, 0, 1), SP_QC_PASTE_CMD_V)
        XCTAssertEqual(sp_qc_paste_route(0, 0, 1, 1), SP_QC_PASTE_CMD_V)

        // In game with live strip and no pending Return: direct prompt-free Cmd+V (works for measurable
        // boxes AND forbidden/unmeasurable focused boxes; never synthesizes Return).
        XCTAssertEqual(sp_qc_paste_route(0, 1, 0, 0), SP_QC_PASTE_CMD_V)

        // In game while strip is missing during debounce or a Return is pending/settling: ignore rather
        // than sending Cmd+V into stale focus.
        XCTAssertEqual(sp_qc_paste_route(0, 1, 1, 0), SP_QC_PASTE_IGNORE)
        XCTAssertEqual(sp_qc_paste_route(0, 1, 0, 1), SP_QC_PASTE_IGNORE)
        XCTAssertEqual(sp_qc_paste_route(0, 1, 1, 1), SP_QC_PASTE_IGNORE)
    }

    // MARK: - Privacy, platform guards, and triage log summary invariants

    func testPrivacyPlatformGuardsAndTriageLogSummary() throws {
        let repo = ClientAssemblyTests.repo
        let qcHeader = try String(contentsOf: repo.appending(path: "shims/appkit/spquickcontrols.h"), encoding: .utf8)
        let clipboardImpl = try String(contentsOf: repo.appending(path: "shims/appkit/spclipboard.m"), encoding: .utf8)
        let eventImpl = try String(contentsOf: repo.appending(path: "shims/appkit/spevent.m"), encoding: .utf8)
        let keyboardImpl = try String(contentsOf: repo.appending(path: "shims/appkit/spkeyboard.m"), encoding: .utf8)
        let thermalImpl = try String(contentsOf: repo.appending(path: "shims/appkit/spthermal.m"), encoding: .utf8)

        func stripLineComments(_ s: String) -> String {
            s.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
        }

        func extractBlock(signature: String, in source: String) -> String? {
            guard let start = source.range(of: signature),
                  let openBrace = source.range(of: "{", range: start.upperBound..<source.endIndex) else { return nil }
            var depth = 0
            var idx = openBrace.lowerBound
            while idx < source.endIndex {
                let ch = source[idx]
                if ch == "{" { depth += 1 }
                else if ch == "}" {
                    depth -= 1
                    if depth == 0 { return String(source[start.lowerBound...idx]) }
                }
                idx = source.index(after: idx)
            }
            return nil
        }

        // spquickcontrols.h never touches UIPasteboard and never logs anything.
        let qcCode = stripLineComments(qcHeader)
        for forbidden in ["UIPasteboard", "os_log(", "fprintf(", "NSLog(", "sp_stub_log(", "sp_keyboard_say(", "sp_thermal_say("] {
            XCTAssertFalse(qcCode.contains(forbidden), "spquickcontrols.h must not contain \(forbidden)")
        }

        // Full clipboard & Paste call path never logs clipboard contents, lengths, or cache/change status.
        let clipCode = stripLineComments(clipboardImpl)
        let keepBody = try XCTUnwrap(
            extractBlock(signature: "static void sp_clipboard_keep_paste(void)", in: clipCode),
            "missing sp_clipboard_keep_paste in spclipboard.m"
        )
        for forbidden in ["sp_clipboard_say(", "os_log(", "fprintf(", "NSLog(", ".length"] {
            XCTAssertFalse(keepBody.contains(forbidden), "sp_clipboard_keep_paste must only log fixed once-message (\(forbidden))")
        }
        let keptBody = try XCTUnwrap(
            extractBlock(signature: "static NSString *sp_clipboard_kept_if_unchanged", in: clipCode),
            "missing sp_clipboard_kept_if_unchanged in spclipboard.m"
        )
        for forbidden in ["sp_clipboard_say(", "SP_CLIPBOARD_ONCE(", "os_log(", "fprintf(", "NSLog(", ".length"] {
            XCTAssertFalse(keptBody.contains(forbidden), "sp_clipboard_kept_if_unchanged must not log or inspect lengths (\(forbidden))")
        }
        let readBody = try XCTUnwrap(
            extractBlock(signature: "static NSString *sp_pb_read(void)", in: clipCode),
            "missing sp_pb_read in spclipboard.m"
        )
        XCTAssertTrue(readBody.contains("SP_CLIPBOARD_ONCE(\"the game read the clipboard\")"))
        XCTAssertTrue(readBody.contains("sp_clipboard_kept_if_unchanged("))
        for forbidden in ["sp_clipboard_say(", "a new copy", "edit menu's paste", ".length"] {
            XCTAssertFalse(readBody.contains(forbidden), "sp_pb_read must not log clipboard cache/change status (\(forbidden))")
        }

        // spevent.m's paste: and spkeyboard.m's sp_paste never inspect or log clipboard contents or lengths,
        // paste: never synthesizes Return (only calls sp_keyboard_forget on Cmd+V), and editMenuInteraction:
        // gates Center Cursor via sp_can_center_cursor().
        let eventCode = stripLineComments(eventImpl)
        let menuBody = try XCTUnwrap(
            extractBlock(signature: "- (UIMenu *)editMenuInteraction:(UIEditMenuInteraction *)interaction", in: eventCode),
            "missing editMenuInteraction: in spevent.m"
        )
        XCTAssertTrue(menuBody.contains("sp_can_center_cursor()"))
        XCTAssertTrue(menuBody.contains("UIMenuElementAttributesDisabled"))
        let pasteBody = try XCTUnwrap(
            extractBlock(signature: "- (void)paste:(id)sender", in: eventCode),
            "missing paste: in spevent.m"
        )
        XCTAssertTrue(pasteBody.contains("sp_qc_paste_route("))
        XCTAssertFalse(pasteBody.contains("sp_keyboard_menu("), "paste: must never synthesize Return via sp_keyboard_menu")
        let cmdVBranch = try XCTUnwrap(
            extractBlock(signature: "if (route == SP_QC_PASTE_CMD_V)", in: pasteBody),
            "missing Cmd+V branch in paste:"
        )
        XCTAssertTrue(cmdVBranch.contains("sp_keyboard_forget()"))
        for forbidden in ["UIPasteboard", ".string", ".length", "sp_pb_kept"] {
            XCTAssertFalse(pasteBody.contains(forbidden), "spevent.m paste: must not inspect or log clipboard contents (\(forbidden))")
        }
        let kbPasteBody = try XCTUnwrap(
            extractBlock(signature: "- (void)sp_paste", in: stripLineComments(keyboardImpl)),
            "missing sp_paste in spkeyboard.m"
        )
        XCTAssertTrue(kbPasteBody.contains("sp_clipboard_kept_if_unchanged("))
        for forbidden in ["sp_stub_log(", "os_log(", "fprintf(", "NSLog(", ".length"] {
            XCTAssertFalse(kbPasteBody.contains(forbidden), "spkeyboard.m sp_paste must not log directly (\(forbidden))")
        }

        // spthermal.m persists NSUserDefaults strictly before acquiring sp_thermal_lock and uses a
        // single atomic sp_thermal_intercept_active flag with acquire/release ordering.
        let thermalCode = stripLineComments(thermalImpl)
        XCTAssertTrue(thermalCode.contains("_Static_assert(SP_QC_MAX_CAP_OPTIONS == SP_THERMAL_MAX_CAP_OPTIONS"))
        for sig in [
            "static void sp_thermal_apply_user_fps_cap(",
            "static void sp_thermal_apply_saver_enabled(",
        ] {
            let fnBody = try XCTUnwrap(extractBlock(signature: sig, in: thermalCode), "missing \(sig) in spthermal.m")
            let persistIdx = try XCTUnwrap(fnBody.range(of: "NSUserDefaults.standardUserDefaults")?.lowerBound,
                                           "\(sig) must persist to NSUserDefaults")
            let lockIdx = try XCTUnwrap(fnBody.range(of: "os_unfair_lock_lock(&sp_thermal_lock)")?.lowerBound,
                                        "\(sig) must acquire sp_thermal_lock")
            XCTAssertLessThan(persistIdx, lockIdx, "\(sig) must persist NSUserDefaults before taking sp_thermal_lock")
        }
        let syncBody = try XCTUnwrap(
            extractBlock(signature: "static void sp_thermal_sync_intercept_locked(void)", in: thermalCode),
            "missing sp_thermal_sync_intercept_locked in spthermal.m"
        )
        XCTAssertTrue(syncBody.contains("sp_thermal_intercept_active") && syncBody.contains("memory_order_release"))
        let interceptBody = try XCTUnwrap(
            extractBlock(signature: "static BOOL sp_thermal_intercept_present(", in: thermalCode),
            "missing sp_thermal_intercept_present in spthermal.m"
        )
        XCTAssertTrue(interceptBody.contains("sp_thermal_intercept_active") && interceptBody.contains("memory_order_acquire"))

        // Quick-control thermal log lines surface in DeviceLogs.summarize events: section.
        let log = """
            22:15:01 [sp:AppKit] thermal: quick control: frame rate cap 30 fps (display 120 Hz)
            22:15:05 [sp:AppKit] thermal: quick control: Thermal Saver on (state SERIOUS -> active cap 30 fps)
            22:15:30 [sp:AppKit] stats: 30.0 fps, worst 34 ms, 0 over 50 ms | gpu 45% (15.0 ms/frame, 900 buffers) | cpu 40% (57 threads: ? 12%) | footprint 3200 MB (peak 3500), 2500 MB left | thermal SERIOUS, cap 30 fps
            22:15:31 [sp:Metal] stub hit: -[CAMetalLayer nextDrawable] #600 1902x1338 -> ok
            22:15:32 [sp:Metal] stub hit: -[CAMetalLayer nextDrawable] #1200 1902x1338 -> ok
            22:15:33 [sp:Metal] stub hit: -[CAMetalLayer nextDrawable] #1800 1902x1338 -> ok
            22:15:34 [sp:Metal] stub hit: -[CAMetalLayer nextDrawable] #2400 1902x1338 -> ok
            22:15:35 [sp:Metal] stub hit: -[CAMetalLayer nextDrawable] #3000 1902x1338 -> ok
            """
        let summary = DeviceLogs.summarize(log, name: "spconsole.log")
        let eventsStart = try XCTUnwrap(summary.range(of: "  events:\n"))
        let lastStart = try XCTUnwrap(summary.range(of: "\n  last lines:"))
        let eventsSection = String(summary[eventsStart.upperBound..<lastStart.lowerBound])
        XCTAssertTrue(eventsSection.contains("thermal: quick control: frame rate cap 30 fps"), eventsSection)
        XCTAssertTrue(eventsSection.contains("thermal: quick control: Thermal Saver on"), eventsSection)
    }
}

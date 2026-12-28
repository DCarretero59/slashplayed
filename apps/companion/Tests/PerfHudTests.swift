import XCTest

/// Opt-in Performance Overlay formatting, severity/color mapping, preference precedence, and
/// bounded-buffer safety (shims/appkit/sphud_format.c), shared by the AppKit shim (sphud.m) and
/// the device Settings sheet (apps/client/spsettings.swift).
final class PerfHudTests: XCTestCase {
    private static let ms: UInt64 = 1_000_000
    private static let sec: UInt64 = 1_000_000_000
    private static let mib: UInt64 = 1 << 20
    private static let gib: UInt64 = 1 << 30

    private func stringFromTuple<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let ptr = raw.bindMemory(to: CChar.self).baseAddress!
            return String(cString: ptr)
        }
    }

    // MARK: - Settings defaults, persistence, and environment precedence

    func testDefaultsOffAndUserDefaultsRoundTrip() throws {
        let suite = "com.strawdynamics.slashplayed.tests.perfhud.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var source: UnsafePointer<CChar>?
        let initial = sp_hud_resolve_enabled(nil, defaults.bool(forKey: SP_PERF_HUD_KEY) ? 1 : 0, &source)
        XCTAssertEqual(initial, 0)
        XCTAssertEqual(source.map(String.init(cString:)), "default")

        defaults.set(true, forKey: SP_PERF_HUD_KEY)
        let enabled = sp_hud_resolve_enabled(nil, defaults.bool(forKey: SP_PERF_HUD_KEY) ? 1 : 0, &source)
        XCTAssertEqual(enabled, 1)
        XCTAssertEqual(source.map(String.init(cString:)), "Settings")

        defaults.removeObject(forKey: SP_PERF_HUD_KEY)
        let reset = sp_hud_resolve_enabled(nil, defaults.bool(forKey: SP_PERF_HUD_KEY) ? 1 : 0, &source)
        XCTAssertEqual(reset, 0)
        XCTAssertEqual(source.map(String.init(cString:)), "default")
    }

    func testEnvironmentOverrideBeatsSettings() {
        var source: UnsafePointer<CChar>?

        for truthy in ["1", "true", "TRUE", "on", "Yes"] {
            XCTAssertEqual(sp_hud_resolve_enabled(truthy, 0, &source), 1)
            XCTAssertEqual(source.map(String.init(cString:)), "SP_PERF_HUD")
        }
        for falsy in ["0", "false", "OFF", "no"] {
            XCTAssertEqual(sp_hud_resolve_enabled(falsy, 1, &source), 0)
            XCTAssertEqual(source.map(String.init(cString:)), "SP_PERF_HUD")
        }
        for bogus in ["", " ", "2", "maybe", " 1"] {
            XCTAssertEqual(sp_hud_resolve_enabled(bogus, 1, &source), 1)
            XCTAssertEqual(source.map(String.init(cString:)), "Settings")
            XCTAssertEqual(sp_hud_resolve_enabled(bogus, 0, &source), 0)
            XCTAssertEqual(source.map(String.init(cString:)), "default")
        }
        // NULL source_out is safe.
        XCTAssertEqual(sp_hud_resolve_enabled("1", 0, nil), 1)
    }

    // MARK: - FPS sampling and formatting

    func testComputeFpsIntervalsAndSafety() {
        var fps = -1.0

        XCTAssertEqual(sp_hud_compute_fps(100, 158, 10 * Self.sec, 11 * Self.sec, &fps), 1)
        XCTAssertEqual(fps, 58.0, accuracy: 1e-6)

        XCTAssertEqual(sp_hud_compute_fps(200, 200, 10 * Self.sec, 11 * Self.sec, &fps), 1)
        XCTAssertEqual(fps, 0.0, accuracy: 1e-6)

        XCTAssertEqual(sp_hud_compute_fps(0, 60, 0, 500 * Self.ms, &fps), 1)
        XCTAssertEqual(fps, 120.0, accuracy: 1e-6)

        // Exact min (100 ms) and max (10 s) boundaries are accepted.
        XCTAssertEqual(sp_hud_compute_fps(0, 6, 1000, 1000 + UInt64(SP_HUD_MIN_SAMPLE_NS), &fps), 1)
        XCTAssertEqual(fps, 60.0, accuracy: 1e-6)
        XCTAssertEqual(sp_hud_compute_fps(0, 300, 1000, 1000 + UInt64(SP_HUD_MAX_SAMPLE_NS), &fps), 1)
        XCTAssertEqual(fps, 30.0, accuracy: 1e-6)

        // Too short (< 100 ms), too long (> 10 s), backwards time, equal time, and frame regression fail closed.
        fps = 42.0
        XCTAssertEqual(sp_hud_compute_fps(0, 6, 1000, 1000 + UInt64(SP_HUD_MIN_SAMPLE_NS) - 1, &fps), 0)
        XCTAssertEqual(fps, 0.0)

        fps = 42.0
        XCTAssertEqual(sp_hud_compute_fps(0, 300, 1000, 1000 + UInt64(SP_HUD_MAX_SAMPLE_NS) + 1, &fps), 0)
        XCTAssertEqual(fps, 0.0)

        XCTAssertEqual(sp_hud_compute_fps(10, 20, 5 * Self.sec, 5 * Self.sec, &fps), 0)
        XCTAssertEqual(sp_hud_compute_fps(10, 20, 5 * Self.sec, 4 * Self.sec, &fps), 0)
        XCTAssertEqual(sp_hud_compute_fps(20, 10, 4 * Self.sec, 5 * Self.sec, &fps), 0)

        // NULL fps_out is safe.
        XCTAssertEqual(sp_hud_compute_fps(0, 60, 0, Self.sec, nil), 1)
    }

    func testFormatFpsRoundingClampingAndInvalid() {
        var buf = [CChar](repeating: 0, count: Int(SP_HUD_FPS_TEXT_MAX))

        let validCases: [(Double, String)] = [
            (0.0, "0 fps"),
            (-0.0, "0 fps"),
            (0.5.nextDown, "0 fps"),
            (0.5, "1 fps"),
            (29.4, "29 fps"),
            (29.5, "30 fps"),
            (58.2, "58 fps"),
            (119.8, "120 fps"),
            (999.0, "999 fps"),
            (2500.0, "999 fps"),
            (Double.greatestFiniteMagnitude, "999 fps"),
        ]
        for (value, expected) in validCases {
            let n = sp_hud_format_fps(value, 1, &buf, buf.count)
            XCTAssertEqual(String(cString: buf), expected)
            XCTAssertEqual(n, expected.utf8.count)
        }

        // Invalid flag or non-finite/negative values format cleanly as "-- fps".
        for bad in [-1.0, -0.01, Double.nan, Double.infinity, -Double.infinity] {
            let n = sp_hud_format_fps(bad, 1, &buf, buf.count)
            XCTAssertEqual(String(cString: buf), "-- fps")
            XCTAssertEqual(n, 6)
        }
        let unprimed = sp_hud_format_fps(60.0, 0, &buf, buf.count)
        XCTAssertEqual(String(cString: buf), "-- fps")
        XCTAssertEqual(unprimed, 6)
    }

    // MARK: - Cap badge formatting and Thermal Saver ownership

    func testFormatCapBadges() {
        var buf = [CChar](repeating: 0, count: Int(SP_HUD_CAP_TEXT_MAX))

        XCTAssertEqual(sp_hud_format_cap(30, SP_HUD_CAP_USER, &buf, buf.count), 6)
        XCTAssertEqual(String(cString: buf), "30 cap")

        XCTAssertEqual(sp_hud_format_cap(60, SP_HUD_CAP_USER, &buf, buf.count), 6)
        XCTAssertEqual(String(cString: buf), "60 cap")

        XCTAssertEqual(sp_hud_format_cap(30, SP_HUD_CAP_THERMAL, &buf, buf.count), 10)
        XCTAssertEqual(String(cString: buf), "Thermal 30")

        XCTAssertEqual(sp_hud_format_cap(20, SP_HUD_CAP_THERMAL, &buf, buf.count), 10)
        XCTAssertEqual(String(cString: buf), "Thermal 20")

        XCTAssertEqual(sp_hud_format_cap(1500, SP_HUD_CAP_THERMAL, &buf, buf.count), 11)
        XCTAssertEqual(String(cString: buf), "Thermal 999")

        // Uncapped or invalid kind writes an empty string.
        for (cap, kind) in [
            (0, SP_HUD_CAP_USER),
            (-30, SP_HUD_CAP_THERMAL),
            (30, SP_HUD_CAP_NONE),
            (30, sp_hud_cap_kind(rawValue: 99)),
        ] {
            let n = sp_hud_format_cap(Int32(cap), kind, &buf, buf.count)
            XCTAssertEqual(n, 0)
            XCTAssertEqual(String(cString: buf), "")
        }
    }

    func testThermalCapOwnershipPolicy() {
        var st = sp_thermal_state()

        // Unlimited + Thermal Saver off -> not thermal-capped.
        sp_thermal_init(&st, 0, 0, SP_THERMAL_SERIOUS, 120)
        XCTAssertEqual(sp_thermal_is_thermal_capped(&st), 0)

        // Unlimited + Thermal Saver on at Serious (30 fps) -> thermal-capped.
        sp_thermal_init(&st, 0, 1, SP_THERMAL_SERIOUS, 120)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(sp_thermal_is_thermal_capped(&st), 1)

        // User 60 fps + Thermal Saver on at Serious (30 fps) -> thermal-capped (30 < 60).
        sp_thermal_init(&st, 60, 1, SP_THERMAL_SERIOUS, 120)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(sp_thermal_is_thermal_capped(&st), 1)

        // User 30 fps + Thermal Saver on at Serious (30 fps) -> user cap already equals 30.
        sp_thermal_init(&st, 30, 1, SP_THERMAL_SERIOUS, 120)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(sp_thermal_is_thermal_capped(&st), 0)

        // User 30 fps + Thermal Saver escalates to Critical (20 fps) -> thermal-capped (20 < 30).
        XCTAssertEqual(sp_thermal_update(&st, SP_THERMAL_CRITICAL, 10 * Self.sec), 1)
        XCTAssertEqual(sp_thermal_effective_fps(&st), 20)
        XCTAssertEqual(sp_thermal_is_thermal_capped(&st), 1)

        // 120 Hz Fair recovery (40 fps): thermal-capped under user 60, user-capped under user 30.
        sp_thermal_init(&st, 60, 1, SP_THERMAL_SERIOUS, 120)
        _ = sp_thermal_update(&st, SP_THERMAL_FAIR, 10 * Self.sec)
        _ = sp_thermal_update(&st, SP_THERMAL_FAIR, 10 * Self.sec + UInt64(SP_THERMAL_COOLDOWN_NS))
        XCTAssertEqual(sp_thermal_effective_fps(&st), 40)
        XCTAssertEqual(sp_thermal_is_thermal_capped(&st), 1)

        st.user_fps_cap = 30
        XCTAssertEqual(sp_thermal_effective_fps(&st), 30)
        XCTAssertEqual(sp_thermal_is_thermal_capped(&st), 0)

        XCTAssertEqual(sp_thermal_is_thermal_capped(nil), 0)
    }

    // MARK: - Memory formatting

    func testFormatMemoryRangesAndBoundaries() {
        var buf = [CChar](repeating: 0, count: Int(SP_HUD_MEM_TEXT_MAX))

        let cases: [(UInt64, String)] = [
            (0, "-- MB"),
            (1, "<1 MB"),
            (512 * 1024 - 1, "<1 MB"),
            (512 * 1024, "1 MB"),
            (512 * Self.mib, "512 MB"),
            (850 * Self.mib, "850 MB"),
            (1023 * Self.mib, "1023 MB"),
            // 1023.5 MiB transitions cleanly to 1.0 GB (never "1024 MB" or "0.9 GB").
            (1023 * Self.mib + 512 * 1024, "1.0 GB"),
            (Self.gib, "1.0 GB"),
            (UInt64(3.8 * Double(Self.gib)), "3.8 GB"),
            (UInt64(4.09 * Double(Self.gib)), "4.1 GB"),
            // Carry from 0.96 GiB into next whole GB.
            (15 * Self.gib + UInt64(0.96 * Double(Self.gib)), "16.0 GB"),
            // Extreme values clamp cleanly without unsigned overflow.
            (1000 * Self.gib, "999.9 GB"),
            (UInt64.max, "999.9 GB"),
        ]
        for (bytes, expected) in cases {
            let n = sp_hud_format_memory(bytes, &buf, buf.count)
            XCTAssertEqual(String(cString: buf), expected, "mismatch for \(bytes) bytes")
            XCTAssertEqual(n, expected.utf8.count)
        }
    }

    // MARK: - Thermal severity, label, and color mapping

    func testThermalSeverityLabelsAndDistinctColors() {
        let levels: [(sp_thermal_level, sp_hud_severity, String)] = [
            (SP_THERMAL_NOMINAL, SP_HUD_SEVERITY_NOMINAL, "Nominal"),
            (SP_THERMAL_FAIR, SP_HUD_SEVERITY_FAIR, "Fair"),
            (SP_THERMAL_SERIOUS, SP_HUD_SEVERITY_SERIOUS, "Serious"),
            (SP_THERMAL_CRITICAL, SP_HUD_SEVERITY_CRITICAL, "Critical"),
        ]

        var seenColors = Set<UInt32>()
        for (level, expectedSev, expectedLabel) in levels {
            let sev = sp_hud_thermal_severity(level)
            XCTAssertEqual(sev, expectedSev)
            XCTAssertEqual(String(cString: sp_hud_thermal_label(sev)), expectedLabel)
            let c = sp_hud_severity_color(sev)
            let packed = (UInt32(c.r) << 16) | (UInt32(c.g) << 8) | UInt32(c.b)
            seenColors.insert(packed)
        }
        XCTAssertEqual(seenColors.count, 4, "each thermal severity must map to a distinct RGB color")

        // Verify semantic hues: Nominal=green, Fair=yellow, Serious=orange, Critical=red.
        let green = sp_hud_severity_color(SP_HUD_SEVERITY_NOMINAL)
        XCTAssertGreaterThan(green.g, green.r)
        XCTAssertGreaterThan(green.g, green.b)

        let yellow = sp_hud_severity_color(SP_HUD_SEVERITY_FAIR)
        XCTAssertEqual(yellow.r, 0xFF)
        XCTAssertGreaterThan(yellow.g, 0xC0)
        XCTAssertLessThan(yellow.b, 0x40)

        let orange = sp_hud_severity_color(SP_HUD_SEVERITY_SERIOUS)
        XCTAssertEqual(orange.r, 0xFF)
        XCTAssertGreaterThan(orange.g, 0x70)
        XCTAssertLessThan(orange.g, yellow.g)
        XCTAssertLessThan(orange.b, 0x40)

        let red = sp_hud_severity_color(SP_HUD_SEVERITY_CRITICAL)
        XCTAssertEqual(red.r, 0xFF)
        XCTAssertLessThan(red.g, 0x60)
        XCTAssertLessThan(red.b, 0x60)

        // Out-of-range enum values fail safely: negative -> Nominal, > Critical -> Critical.
        let negLevel = sp_thermal_level(rawValue: UInt32(bitPattern: -1))
        XCTAssertEqual(sp_hud_thermal_severity(negLevel), SP_HUD_SEVERITY_NOMINAL)
        let highLevel = sp_thermal_level(rawValue: 99)
        XCTAssertEqual(sp_hud_thermal_severity(highLevel), SP_HUD_SEVERITY_CRITICAL)

        let negSev = sp_hud_severity(rawValue: UInt32(bitPattern: -5))
        XCTAssertEqual(String(cString: sp_hud_thermal_label(negSev)), "Nominal")
        XCTAssertEqual(sp_hud_severity_color(negSev).g, green.g)

        let highSev = sp_hud_severity(rawValue: 42)
        XCTAssertEqual(String(cString: sp_hud_thermal_label(highSev)), "Critical")
        XCTAssertEqual(sp_hud_severity_color(highSev).r, red.r)
        XCTAssertEqual(sp_hud_severity_color(highSev).g, red.g)
    }

    // MARK: - Complete summary formatting and safe defaults

    func testFormatSummaryScenariosAndSafeDefaults() {
        var out = sp_hud_summary()

        // Uncapped normal play.
        var normal = sp_hud_sample(
            fps: 58.2,
            fps_valid: 1,
            cap_fps: 0,
            cap_kind: SP_HUD_CAP_NONE,
            memory_bytes: UInt64(3.8 * Double(Self.gib)),
            thermal: SP_THERMAL_NOMINAL
        )
        sp_hud_format_summary(&normal, &out)
        XCTAssertEqual(stringFromTuple(out.fps_text), "58 fps")
        XCTAssertEqual(stringFromTuple(out.cap_text), "")
        XCTAssertEqual(out.has_cap, 0)
        XCTAssertEqual(out.cap_kind, SP_HUD_CAP_NONE)
        XCTAssertEqual(stringFromTuple(out.mem_text), "3.8 GB")
        XCTAssertEqual(stringFromTuple(out.thermal_text), "Nominal")
        XCTAssertEqual(out.severity, SP_HUD_SEVERITY_NOMINAL)
        XCTAssertEqual(stringFromTuple(out.pill_text), "58 fps · 3.8 GB · Nominal")

        // User Frame Rate cap.
        var userCap = sp_hud_sample(
            fps: 30.0,
            fps_valid: 1,
            cap_fps: 30,
            cap_kind: SP_HUD_CAP_USER,
            memory_bytes: 2 * Self.gib + 512 * Self.mib,
            thermal: SP_THERMAL_FAIR
        )
        sp_hud_format_summary(&userCap, &out)
        XCTAssertEqual(out.has_cap, 1)
        XCTAssertEqual(out.cap_kind, SP_HUD_CAP_USER)
        XCTAssertEqual(stringFromTuple(out.cap_text), "30 cap")
        XCTAssertEqual(stringFromTuple(out.pill_text), "30 fps · 30 cap · 2.5 GB · Fair")

        // Thermal Saver active step-down.
        var thermalCap = sp_hud_sample(
            fps: 29.7,
            fps_valid: 1,
            cap_fps: 30,
            cap_kind: SP_HUD_CAP_THERMAL,
            memory_bytes: UInt64(4.1 * Double(Self.gib)),
            thermal: SP_THERMAL_SERIOUS
        )
        sp_hud_format_summary(&thermalCap, &out)
        XCTAssertEqual(out.has_cap, 1)
        XCTAssertEqual(out.cap_kind, SP_HUD_CAP_THERMAL)
        XCTAssertEqual(stringFromTuple(out.cap_text), "Thermal 30")
        XCTAssertEqual(stringFromTuple(out.pill_text), "30 fps · Thermal 30 · 4.1 GB · Serious")

        // Inconsistent cap (cap_fps == 0 with SP_HUD_CAP_THERMAL) normalizes to uncapped.
        var inconsistent = sp_hud_sample(
            fps: 60.0,
            fps_valid: 0,
            cap_fps: 0,
            cap_kind: SP_HUD_CAP_THERMAL,
            memory_bytes: UInt64(4.2 * Double(Self.gib)),
            thermal: SP_THERMAL_CRITICAL
        )
        sp_hud_format_summary(&inconsistent, &out)
        XCTAssertEqual(out.has_cap, 0)
        XCTAssertEqual(out.cap_kind, SP_HUD_CAP_NONE)
        XCTAssertEqual(stringFromTuple(out.pill_text), "-- fps · 4.2 GB · Critical")

        // NULL sample yields safe defaults; NULL out is a safe no-op.
        sp_hud_format_summary(nil, &out)
        XCTAssertEqual(stringFromTuple(out.fps_text), "-- fps")
        XCTAssertEqual(stringFromTuple(out.cap_text), "")
        XCTAssertEqual(out.has_cap, 0)
        XCTAssertEqual(out.cap_kind, SP_HUD_CAP_NONE)
        XCTAssertEqual(stringFromTuple(out.mem_text), "-- MB")
        XCTAssertEqual(stringFromTuple(out.thermal_text), "Nominal")
        XCTAssertEqual(out.severity, SP_HUD_SEVERITY_NOMINAL)
        XCTAssertEqual(stringFromTuple(out.pill_text), "-- fps · -- MB · Nominal")

        sp_hud_format_summary(&normal, nil)
        sp_hud_format_summary(nil, nil)
    }

    // MARK: - Bounded-buffer safety (no overflows, always NUL-terminated)

    func testBoundedBufferSafetyWithCanaries() {
        let canary = CChar(bitPattern: 0xA5)

        // NULL buffer and zero capacity must never crash or report nonzero length.
        XCTAssertEqual(sp_hud_format_fps(60.0, 1, nil, 16), 0)
        XCTAssertEqual(sp_hud_format_cap(30, SP_HUD_CAP_THERMAL, nil, 16), 0)
        XCTAssertEqual(sp_hud_format_memory(3 * Self.gib, nil, 16), 0)

        for cap in [0, 1, 2, 4, 6, 8, 12] {
            let guardBytes = 8
            var storage = [CChar](repeating: canary, count: cap + guardBytes)

            func assertCanariesAndTermination(_ written: Int, label: String) {
                if cap == 0 {
                    XCTAssertEqual(written, 0, label)
                    XCTAssertTrue(storage.allSatisfy { $0 == canary }, "\(label): wrote into 0-cap buffer")
                    return
                }
                XCTAssertLessThan(written, cap, "\(label): written must leave room for NUL")
                XCTAssertEqual(storage[written], 0, "\(label): missing NUL terminator at written index")
                let str = storage.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                XCTAssertEqual(str.utf8.count, written, "\(label): returned length must match strlen")
                for i in cap..<(cap + guardBytes) {
                    XCTAssertEqual(storage[i], canary, "\(label): canary corrupted at byte \(i)")
                }
            }

            storage = [CChar](repeating: canary, count: cap + guardBytes)
            let fpsLen = storage.withUnsafeMutableBufferPointer { sp_hud_format_fps(120.0, 1, $0.baseAddress, cap) }
            assertCanariesAndTermination(fpsLen, label: "fps cap=\(cap)")

            storage = [CChar](repeating: canary, count: cap + guardBytes)
            let capLen = storage.withUnsafeMutableBufferPointer { sp_hud_format_cap(30, SP_HUD_CAP_THERMAL, $0.baseAddress, cap) }
            assertCanariesAndTermination(capLen, label: "cap cap=\(cap)")

            storage = [CChar](repeating: canary, count: cap + guardBytes)
            let memLen = storage.withUnsafeMutableBufferPointer { sp_hud_format_memory(UInt64(3.8 * Double(Self.gib)), $0.baseAddress, cap) }
            assertCanariesAndTermination(memLen, label: "mem cap=\(cap)")
        }
    }
}

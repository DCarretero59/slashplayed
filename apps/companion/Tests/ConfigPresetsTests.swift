import Darwin
import XCTest

/// Per-device WTF/Config.wtf CVar manager (apps/client/spconfig.h & spconfig.m):
/// allowlisted Gamepad Mode and Graphics Preset parsing, formatting preservation,
/// preset detection, missing WTF/ creation, symlink refusal, and atomic write durability.
final class ConfigPresetsTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConfigPresetsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // Resolve /var -> /private/var once so test assertions compare real paths cleanly.
        tempDir = base.resolvingSymlinksInPath()
    }

    override func tearDownWithError() throws {
        if let tempDir {
            // Restore write permissions in case a test made a subdirectory read-only.
            if let enumerator = FileManager.default.enumerator(at: tempDir, includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator {
                    _ = chmod(url.path, 0o755)
                }
            }
            _ = chmod(tempDir.path, 0o755)
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func configPath(_ relative: String = "WTF/Config.wtf") -> String {
        tempDir.appendingPathComponent(relative).path
    }

    private func writeRaw(_ path: String, data: Data) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func writeRaw(_ path: String, text: String) throws {
        try writeRaw(path, data: Data(text.utf8))
    }

    private func readRaw(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    private func inodeOf(_ path: String) throws -> UInt64 {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return st.st_ino
    }

    // MARK: - Allowlist & Privacy

    func testAllowlistExcludesAccountAndUnrelatedCVars() {
        let allowlist = Set(sp_config_allowlisted_cvars().map { $0.lowercased() })
        XCTAssertEqual(allowlist.count, 31)
        XCTAssertTrue(allowlist.contains("gamepadenable"))
        for key in sp_config_graphics_cvars() {
            XCTAssertTrue(allowlist.contains(key.lowercased()), "missing graphics CVar \(key)")
        }
        for key in sp_config_network_cvars() {
            XCTAssertTrue(allowlist.contains(key.lowercased()), "missing network CVar \(key)")
        }
        for sensitive in ["accountname", "accountlist", "realmname", "portal", "textlocale", "audiolocale"] {
            XCTAssertFalse(allowlist.contains(sensitive), "allowlist must never contain \(sensitive)")
        }

        let sample = """
        SET portal "us"
        SET accountName "player@example.com"
        SET accountList "WoW1|WoW2|"
        SET realmName "Test Realm"
        SET GamePadEnable "1"
        SET renderScale "0.75"
        """
        let parsed = sp_config_parse_managed(sample)
        XCTAssertEqual(parsed, ["GamePadEnable": "1", "RenderScale": "0.75"])
        XCTAssertNil(parsed["accountName"])
        XCTAssertNil(parsed["accountList"])
        XCTAssertNil(parsed["realmName"])
        XCTAssertNil(parsed["portal"])
    }

    func testRejectsNonAllowlistedKeysAndUnsafeValues() {
        var problem: NSString?
        XCTAssertNil(sp_config_apply_updates("", ["accountName": "x"], nil, &problem))
        XCTAssertNotNil(problem)

        problem = nil
        XCTAssertNil(sp_config_apply_updates("", ["portal": "eu"], nil, &problem))
        XCTAssertNotNil(problem)

        // Values with quotes, newlines, spaces, or control chars are refused.
        for bad in ["", "1\nSET portal \"eu\"", "1\" extra", " 1", "1 ", "1\r", "1\\0", String(repeating: "1", count: 33)] {
            problem = nil
            XCTAssertNil(sp_config_apply_updates("", ["GamePadEnable": bad], nil, &problem), "should reject \(bad.debugDescription)")
            XCTAssertNotNil(problem)
        }

        // Conflicting case-variant keys in the same updates map are rejected.
        problem = nil
        XCTAssertNil(sp_config_apply_updates("", ["RenderScale": "0.5", "renderscale": "1.0"], nil, &problem))
        XCTAssertNotNil(problem)

        // Rejected file updates must NOT create missing WTF/ directories as a side effect.
        let missingWTF = tempDir.appendingPathComponent("uncreated/WTF")
        let target = missingWTF.appendingPathComponent("Config.wtf").path
        problem = nil
        XCTAssertFalse(sp_config_update_file(target, ["accountName": "nope"], nil, &problem))
        XCTAssertNotNil(problem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingWTF.path))
    }

    // MARK: - Parsing & Format Preservation

    func testPreservesCommentsQuotesOrderingIndentationAndLineEndings() throws {
        // Mix of comments, blank lines, unrelated CVars with escaped quotes, CRLF endings,
        // UTF-8 BOM, indented SET line, and unquoted value.
        let original = "\u{FEFF}"
            + "# User config header\r\n"
            + "// Keep this comment untouched\r\n"
            + "\r\n"
            + "SET portal \"eu\"\r\n"
            + "SET accountName \"user@example.com\"\r\n"
            + "SET customQuote \"hello \\\"world\\\"\"\r\n"
            + "# SET GamePadEnable \"1\"\r\n"
            + "  set gamepadenable 0\r\n"
            + "SET soundVolume \"0.4\""  // intentionally no trailing newline

        // Commented-out SET GamePadEnable "1" must not override the active unquoted 0.
        XCTAssertFalse(sp_config_gamepad_enabled_in_text(original))

        var problem: NSString?
        let updated = try XCTUnwrap(sp_config_apply_updates(original, ["GamePadEnable": "1"], ["GamePadEnable"], &problem))
        XCTAssertNil(problem)

        let expected = "\u{FEFF}"
            + "# User config header\r\n"
            + "// Keep this comment untouched\r\n"
            + "\r\n"
            + "SET portal \"eu\"\r\n"
            + "SET accountName \"user@example.com\"\r\n"
            + "SET customQuote \"hello \\\"world\\\"\"\r\n"
            + "# SET GamePadEnable \"1\"\r\n"
            + "  SET GamePadEnable \"1\"\r\n"
            + "SET soundVolume \"0.4\""
        XCTAssertEqual(updated, expected)
        XCTAssertTrue(sp_config_gamepad_enabled_in_text(updated))

        // Appending a new CVar to a CRLF file with no trailing newline inserts CRLF before appending.
        let appended = try XCTUnwrap(sp_config_apply_updates(updated, ["graphicsQuality": "5"], ["graphicsQuality"], &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(appended, expected + "\r\nSET graphicsQuality \"5\"\r\n")
    }

    func testDuplicateCVarsLastWinsOnReadAndDeduplicatedOnUpdate() throws {
        let original = """
        SET portal "us"
        SET GamePadEnable "0"
        SET renderScale "0.5"
        SET GamePadEnable "1"
        SET RenderScale "0.75"
        """ + "\n"

        let parsed = sp_config_parse_managed(original)
        XCTAssertEqual(parsed["GamePadEnable"], "1")
        XCTAssertEqual(parsed["RenderScale"], "0.75")
        XCTAssertTrue(sp_config_gamepad_enabled_in_text(original))

        // Updating only GamePadEnable deduplicates GamePadEnable while leaving RenderScale lines untouched.
        var problem: NSString?
        let updated = try XCTUnwrap(sp_config_apply_updates(original, ["GamePadEnable": "0"], ["GamePadEnable"], &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(updated, """
        SET portal "us"
        SET GamePadEnable "0"
        SET renderScale "0.5"
        SET RenderScale "0.75"
        """ + "\n")
        XCTAssertFalse(sp_config_gamepad_enabled_in_text(updated))
    }

    func testMalformedLinesIgnoredWithoutCorruption() throws {
        let original = """
        SET portal "us"
        SET GamePadEnable "1
        SET RenderScale "0.5" extra_junk
        SET graphicsQuality
        """ + "\n"

        XCTAssertEqual(sp_config_parse_managed(original), [:])
        XCTAssertFalse(sp_config_gamepad_enabled_in_text(original))

        var problem: NSString?
        let updated = try XCTUnwrap(sp_config_apply_updates(original, ["GamePadEnable": "1"], ["GamePadEnable"], &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(updated, original + "SET GamePadEnable \"1\"\n")
        XCTAssertTrue(sp_config_gamepad_enabled_in_text(updated))
    }

    func testNonUTF8BytesInUnrelatedLinesRoundTripLosslessly() throws {
        // Contains ISO-8859-1 byte 0xE9 ('é') in a comment/unrelated CVar.
        var raw = Data("SET realmName \"Caf".utf8)
        raw.append(0xE9)
        raw.append(Data("\"\nSET GamePadEnable \"0\"\n".utf8))

        let path = configPath()
        try writeRaw(path, data: raw)

        var problem: NSString?
        XCTAssertFalse(sp_config_read_gamepad_file(path, &problem))
        XCTAssertNil(problem)

        XCTAssertTrue(sp_config_set_gamepad_file(path, true, &problem))
        XCTAssertNil(problem)

        let after = try Data(contentsOf: URL(fileURLWithPath: path))
        var expected = Data("SET realmName \"Caf".utf8)
        expected.append(0xE9)
        expected.append(Data("\"\nSET GamePadEnable \"1\"\n".utf8))
        XCTAssertEqual(after, expected)
    }

    // MARK: - Gamepad Mode Toggle

    func testGamepadReadDoesNotCreateFileAndToggleUpdatesCleanly() throws {
        let path = configPath()
        let wtfDir = tempDir.appendingPathComponent("WTF").path

        var problem: NSString?
        XCTAssertFalse(sp_config_read_gamepad_file(path, &problem))
        XCTAssertNil(problem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtfDir), "reading missing Config.wtf must not create WTF/")

        // Toggle ON creates WTF/ and writes SET GamePadEnable "1".
        XCTAssertTrue(sp_config_set_gamepad_file(path, true, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(sp_config_read_gamepad_file(path, &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(try readRaw(path), "SET GamePadEnable \"1\"\n")

        // Toggle OFF updates in place to SET GamePadEnable "0".
        XCTAssertTrue(sp_config_set_gamepad_file(path, false, &problem))
        XCTAssertNil(problem)
        XCTAssertFalse(sp_config_read_gamepad_file(path, &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(try readRaw(path), "SET GamePadEnable \"0\"\n")

        // Non-"1" values read as disabled.
        for val in ["0", "2", "", "true", "yes"] {
            XCTAssertFalse(sp_config_gamepad_enabled_in_text("SET GamePadEnable \"\(val)\"\n"), "unexpected true for \(val)")
        }
    }

    // MARK: - Graphics Presets

    func testPresetMetadataAndDefinitions() {
        XCTAssertEqual(sp_graphics_preset_name(.custom), "Custom")
        XCTAssertEqual(sp_graphics_preset_name(.battery), "Battery / Handheld")
        XCTAssertEqual(sp_graphics_preset_name(.endurance), "Cool 60 (Endurance)")
        XCTAssertEqual(sp_graphics_preset_name(.balanced), "Balanced")
        XCTAssertEqual(sp_graphics_preset_name(.high), "High")

        XCTAssertEqual(sp_graphics_preset_slug(.custom), "custom")
        XCTAssertEqual(sp_graphics_preset_slug(.battery), "battery")
        XCTAssertEqual(sp_graphics_preset_slug(.endurance), "endurance")
        XCTAssertEqual(sp_graphics_preset_slug(.balanced), "balanced")
        XCTAssertEqual(sp_graphics_preset_slug(.high), "high")

        XCTAssertEqual(sp_graphics_preset_from_slug("battery"), .battery)
        XCTAssertEqual(sp_graphics_preset_from_slug("ENDURANCE"), .endurance)
        XCTAssertEqual(sp_graphics_preset_from_slug("BALANCED"), .balanced)
        XCTAssertEqual(sp_graphics_preset_from_slug("High"), .high)
        XCTAssertEqual(sp_graphics_preset_from_slug("custom"), .custom)
        XCTAssertEqual(sp_graphics_preset_from_slug("ultra"), .custom)
        XCTAssertEqual(sp_graphics_preset_from_slug(nil), .custom)

        XCTAssertTrue(sp_config_preset_cvars(.custom).isEmpty)
        let graphicsKeys = Set(sp_config_graphics_cvars())
        XCTAssertEqual(graphicsKeys.count, 28)
        for preset in [SPGraphicsPreset.battery, .endurance, .balanced, .high] {
            let cvars = sp_config_preset_cvars(preset)
            XCTAssertEqual(Set(cvars.keys), graphicsKeys)
        }
    }

    func testApplyAndDetectEveryPresetAndCustom() throws {
        let path = configPath()
        let seed = """
        # Keep me
        SET portal "us"
        SET renderScale "0.5"
        SET GamePadEnable "1"
        """ + "\n"
        try writeRaw(path, text: seed)

        var problem: NSString?
        // Only renderScale is set -> Custom.
        XCTAssertEqual(sp_config_read_preset_file(path, &problem), .custom)
        XCTAssertNil(problem)

        // Applying .custom is a no-op.
        XCTAssertTrue(sp_config_apply_preset_file(path, .custom, &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(try readRaw(path), seed)

        // Cycle through Battery, Endurance, Balanced, High, and back to Battery.
        for preset in [SPGraphicsPreset.battery, .endurance, .balanced, .high, .battery] {
            XCTAssertTrue(sp_config_apply_preset_file(path, preset, &problem))
            XCTAssertNil(problem)
            XCTAssertEqual(sp_config_read_preset_file(path, &problem), preset)
            XCTAssertNil(problem)

            // GamePadEnable and unrelated lines remain intact, with no duplicate RenderScale lines.
            let content = try readRaw(path)
            XCTAssertTrue(content.contains("# Keep me\n"))
            XCTAssertTrue(content.contains("SET portal \"us\"\n"))
            XCTAssertTrue(content.contains("SET GamePadEnable \"1\"\n"))
            let renderLines = content.split(separator: "\n").filter { $0.lowercased().contains("renderscale") }
            XCTAssertEqual(renderLines.count, 1, "expected exactly one RenderScale line")
        }

        // Changing any single graphics CVar turns detection back to Custom.
        XCTAssertTrue(sp_config_update_file(path, ["graphicsShadowQuality": "2"], nil, &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(sp_config_read_preset_file(path, &problem), .custom)
        XCTAssertNil(problem)
    }

    func testPresetDetectionHandlesWoWFloatAndDefaultOmissionQuirks() throws {
        // WoW often rewrites RenderScale with 6 decimals ("0.750000") and MSAAQuality with ",0" ("0,0", "1,0"),
        // and omits default RenderScale ("1") or MSAAQuality ("0") when saving Config.wtf.
        var problem: NSString?
        let balancedText = try XCTUnwrap(sp_config_apply_updates("", sp_config_preset_cvars(.balanced), sp_config_graphics_cvars(), &problem))
        XCTAssertNil(problem)

        let wowFormattedBalanced = balancedText
            .replacingOccurrences(of: "SET RenderScale \"0.75\"", with: "SET RenderScale \"0.750000\"")
            .replacingOccurrences(of: "SET MSAAQuality \"0\"", with: "SET MSAAQuality \"0,0\"")
        XCTAssertEqual(sp_config_detect_preset_in_text(wowFormattedBalanced), .balanced)

        // Omitting default MSAAQuality ("0") on Balanced still matches Balanced.
        let omittedMSAABalanced = balancedText.replacingOccurrences(of: "SET MSAAQuality \"0\"\n", with: "")
        XCTAssertEqual(sp_config_detect_preset_in_text(omittedMSAABalanced), .balanced)

        // High with RenderScale omitted (default 1.0) and MSAAQuality as "1,0" still matches High.
        let highText = try XCTUnwrap(sp_config_apply_updates("", sp_config_preset_cvars(.high), sp_config_graphics_cvars(), &problem))
        let wowHigh = highText
            .replacingOccurrences(of: "SET RenderScale \"1.0\"\n", with: "")
            .replacingOccurrences(of: "SET MSAAQuality \"1\"", with: "SET MSAAQuality \"1,0\"")
        XCTAssertEqual(sp_config_detect_preset_in_text(wowHigh), .high)

        // Omitting MSAAQuality on High (where expected is "1") must NOT match High.
        let missingHighMSAA = highText.replacingOccurrences(of: "SET MSAAQuality \"1\"\n", with: "")
        XCTAssertEqual(sp_config_detect_preset_in_text(missingHighMSAA), .custom)

        // Non-zero secondary MSAA mode ("1,1") or garbage RenderScale ("1.0abc") must return Custom.
        let badMSAA = highText.replacingOccurrences(of: "SET MSAAQuality \"1\"", with: "SET MSAAQuality \"1,1\"")
        XCTAssertEqual(sp_config_detect_preset_in_text(badMSAA), .custom)

        let badRender = balancedText.replacingOccurrences(of: "SET RenderScale \"0.75\"", with: "SET RenderScale \"0.75abc\"")
        XCTAssertEqual(sp_config_detect_preset_in_text(badRender), .custom)

        // Explicitly empty RenderScale "" is NOT treated as absent default 1.0.
        let emptyRender = highText.replacingOccurrences(of: "SET RenderScale \"1.0\"", with: "SET RenderScale \"\"")
        XCTAssertEqual(sp_config_detect_preset_in_text(emptyRender), .custom)

        // Removing a core graphics* CVar must return Custom.
        let missingViewDist = highText.replacingOccurrences(of: "SET graphicsViewDistance \"6\"\n", with: "")
        // On High, graphicsViewDistance defaults to 6 so WoW omits it on exit; High still matches.
        XCTAssertEqual(sp_config_detect_preset_in_text(missingViewDist), .high)

        // Removing a non-default core CVar (graphicsGroundClutter=5, default 6) must return Custom.
        let missingClutter = highText.replacingOccurrences(of: "SET graphicsGroundClutter \"5\"\n", with: "")
        XCTAssertEqual(sp_config_detect_preset_in_text(missingClutter), .custom)

        // Empty / nil Config.wtf must always return Custom.
        XCTAssertEqual(sp_config_detect_preset_in_text(nil), .custom)
        XCTAssertEqual(sp_config_detect_preset_in_text(""), .custom)
        XCTAssertEqual(sp_config_detect_preset_in_text("SET portal \"us\"\n"), .custom)
    }

    func testPresetDetectionHandlesSixDecimalFloatsAndAllDefaultOmissionsAcrossFlavors() throws {
        // WoW (observed on TBC/Classic and Retail) can serialize numeric graphics CVars with 6 decimals.
        let sixDecimalBalanced = """
        SET graphicsQuality "5.000000"
        SET RenderScale "0.750000"
        SET ResampleQuality "3.000000"
        SET graphicsShadowQuality "1.000000"
        SET shadowBlendCascades "0.000000"
        SET shadowRt "0.000000"
        SET graphicsLiquidDetail "1.000000"
        SET graphicsParticleDensity "2.000000"
        SET graphicsSpellDensity "2.000000"
        SET graphicsSSAO "1.000000"
        SET graphicsDepthEffects "0.000000"
        SET graphicsComputeEffects "0.000000"
        SET volumeFogLevel "0.000000"
        SET giQuality "1.000000"
        SET graphicsOutlineMode "1.000000"
        SET graphicsProjectedTextures "1.000000"
        SET graphicsViewDistance "4.000000"
        SET farclip "3500.000000"
        SET horizonClip "4000.000000"
        SET graphicsEnvironmentDetail "4.000000"
        SET graphicsGroundClutter "3.000000"
        SET MSAAQuality "0.000000,0"
        SET ffxAntiAliasingMode "1.000000"
        SET GxMaxFrameLatency "2.000000"
        SET useMaxFPS "1.000000"
        SET maxFPS "60.000000"
        SET useMaxFPSBk "1.000000"
        SET maxFPSBk "15.000000"
        """ + "\n"
        XCTAssertEqual(sp_config_detect_preset_in_text(sixDecimalBalanced), .balanced)

        // Non-integer fraction or invalid coverage suffix must be rejected as Custom.
        let fractionalShadow = sixDecimalBalanced.replacingOccurrences(
            of: "SET graphicsShadowQuality \"1.000000\"",
            with: "SET graphicsShadowQuality \"1.500000\""
        )
        XCTAssertEqual(sp_config_detect_preset_in_text(fractionalShadow), .custom)

        let badCoverage = sixDecimalBalanced.replacingOccurrences(
            of: "SET MSAAQuality \"0.000000,0\"",
            with: "SET MSAAQuality \"0.000000,1\""
        )
        XCTAssertEqual(sp_config_detect_preset_in_text(badCoverage), .custom)

        // High preset after Retail/Classic drops EVERY compiled-in default still uniquely matches High.
        let postExitRetailHigh = """
        SET graphicsQuality "7"
        SET graphicsParticleDensity "3"
        SET graphicsSSAO "2"
        SET graphicsDepthEffects "1"
        SET graphicsComputeEffects "1"
        SET volumeFogLevel "1"
        SET graphicsGroundClutter "5"
        SET MSAAQuality "1,0"
        SET maxFPS "0"
        SET maxFPSBk "15"
        """ + "\n"
        XCTAssertEqual(sp_config_detect_preset_in_text(postExitRetailHigh), .high)
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitRetailHigh, "retail"), .high)
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitRetailHigh, "classic_era"), .high)
        // On Forever, ViewDistance and EnvironmentDetail default to 5 (not 6), so omitting them is Custom.
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitRetailHigh, "forever"), .custom)

        // Setting a previously-omitted default CVar to a non-default value flips High back to Custom.
        XCTAssertEqual(sp_config_detect_preset_in_text(postExitRetailHigh + "SET graphicsShadowQuality \"4\"\n"), .custom)

        // Forever post-exit Balanced: Forever defaults graphicsQuality=5, ResampleQuality=3, shadowRt=0,
        // graphicsProjectedTextures=1, MSAAQuality=0, and useMaxFPSBk=1, so omitting them still matches Balanced.
        let postExitForeverBalanced = """
        SET RenderScale "0.750000"
        SET graphicsShadowQuality "1"
        SET shadowBlendCascades "0"
        SET graphicsLiquidDetail "1"
        SET graphicsParticleDensity "2"
        SET graphicsSpellDensity "2"
        SET graphicsSSAO "1"
        SET graphicsDepthEffects "0"
        SET graphicsComputeEffects "0"
        SET volumeFogLevel "0"
        SET giQuality "1"
        SET graphicsOutlineMode "1"
        SET graphicsViewDistance "4"
        SET farclip "3500"
        SET horizonClip "4000"
        SET graphicsEnvironmentDetail "4"
        SET graphicsGroundClutter "3"
        SET ffxAntiAliasingMode "1"
        SET GxMaxFrameLatency "2"
        SET useMaxFPS "1"
        SET maxFPS "60"
        SET maxFPSBk "15"
        """ + "\n"
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitForeverBalanced, "forever"), .balanced)
        // On Retail, graphicsQuality defaults to 6 (not 5), so omitting it must NOT match Balanced.
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitForeverBalanced, "retail"), .custom)
        // Explicit mismatched graphicsQuality flips Forever Balanced back to Custom.
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitForeverBalanced + "SET graphicsQuality \"6\"\n", "forever"), .custom)

        // Forever post-exit High: Forever defaults RenderScale=1, Shadow=3, Liquid=2, ParticleDensity=3,
        // and GroundClutter=5, leaving High's Forever-non-default CVars on disk.
        let postExitForeverHigh = """
        SET graphicsQuality "7"
        SET graphicsSSAO "2"
        SET graphicsDepthEffects "1"
        SET graphicsComputeEffects "1"
        SET volumeFogLevel "1"
        SET graphicsViewDistance "6"
        SET graphicsEnvironmentDetail "6"
        SET MSAAQuality "1"
        SET maxFPS "0"
        SET maxFPSBk "15"
        """ + "\n"
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitForeverHigh, "forever"), .high)
        // On Retail, ParticleDensity defaults to 4 and GroundClutter to 6, so omitting them is Custom.
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitForeverHigh, "retail"), .custom)
        // Mutating an omitted Forever default flips High back to Custom.
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitForeverHigh + "SET graphicsParticleDensity \"4\"\n", "forever"), .custom)
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitForeverHigh + "SET graphicsGroundClutter \"6\"\n", "forever"), .custom)

        // Empty Forever Config.wtf must still detect as Custom (never mistaken for Balanced or High).
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor("", "forever"), .custom)
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor("SET portal \"us\"\n", "forever"), .custom)

        // Classic-engine flavors (classic_era, anniversary, classic) strip unknown graphicsViewDistance,
        // giQuality, and shadowRt on exit.
        let postExitClassicBattery = """
        SET graphicsQuality "2"
        SET RenderScale "0.500000"
        SET graphicsShadowQuality "0"
        SET shadowBlendCascades "0"
        SET graphicsLiquidDetail "0"
        SET graphicsParticleDensity "1"
        SET graphicsSpellDensity "0"
        SET graphicsSSAO "0"
        SET graphicsDepthEffects "0"
        SET graphicsComputeEffects "0"
        SET volumeFogLevel "0"
        SET graphicsOutlineMode "0"
        SET farclip "1500"
        SET horizonClip "2000"
        SET graphicsEnvironmentDetail "1"
        SET graphicsGroundClutter "1"
        SET GxMaxFrameLatency "2"
        SET useMaxFPS "1"
        SET maxFPS "60"
        SET maxFPSBk "8"
        """ + "\n"
        for classicFlavor in ["classic_era", "anniversary", "classic"] {
            XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitClassicBattery, classicFlavor), .battery, classicFlavor)
            // An explicit mismatched graphicsViewDistance still yields Custom even on Classic.
            XCTAssertEqual(
                sp_config_detect_preset_in_text_for_flavor(postExitClassicBattery + "SET graphicsViewDistance \"9\"\n", classicFlavor),
                .custom,
                classicFlavor
            )
        }
        // On Retail (default 6) and Forever (default 5), graphicsViewDistance IS registered, so missing "1" is Custom.
        for mainlineFlavor in ["retail", "forever"] {
            XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(postExitClassicBattery, mainlineFlavor), .custom, mainlineFlavor)
        }

        // Cool 60 (Endurance) round-trip and Classic-stripped detection.
        var problem: NSString?
        let enduranceText = try XCTUnwrap(sp_config_apply_updates("", sp_config_preset_cvars(.endurance), sp_config_graphics_cvars(), &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(enduranceText, "forever"), .endurance)
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(enduranceText, "retail"), .endurance)
        let classicEndurance = enduranceText
            .replacingOccurrences(of: "SET graphicsViewDistance \"3\"\n", with: "")
            .replacingOccurrences(of: "SET giQuality \"0\"\n", with: "")
            .replacingOccurrences(of: "SET shadowRt \"0\"\n", with: "")
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(classicEndurance, "classic_era"), .endurance)
        XCTAssertEqual(sp_config_detect_preset_in_text_for_flavor(classicEndurance, "forever"), .custom)
    }

    func testRawUTF8BOMPreservedOnDiskAndSkipsNoOpRewrite() throws {
        let bom = Data([0xEF, 0xBB, 0xBF])
        let path = configPath()
        var initial = bom
        initial.append(Data("SET portal \"us\"\nSET GamePadEnable \"0\"\n".utf8))
        try writeRaw(path, data: initial)

        let inodeBefore = try inodeOf(path)
        var problem: NSString?

        // No-op write must recognize exact byte equality (including raw BOM) and skip rewriting.
        XCTAssertTrue(sp_config_set_gamepad_file(path, false, &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(try inodeOf(path), inodeBefore)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), initial)

        // Real update must preserve the exact raw UTF-8 BOM prefix on disk.
        XCTAssertTrue(sp_config_set_gamepad_file(path, true, &problem))
        XCTAssertNil(problem)
        var expected = bom
        expected.append(Data("SET portal \"us\"\nSET GamePadEnable \"1\"\n".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), expected)
        XCTAssertTrue(sp_config_read_gamepad_file(path, &problem))
        XCTAssertNil(problem)

        // BOM-only 3-byte file also preserves its BOM when appending a CVar.
        let bomOnlyPath = configPath("bom_only/WTF/Config.wtf")
        try writeRaw(bomOnlyPath, data: bom)
        XCTAssertTrue(sp_config_set_gamepad_file(bomOnlyPath, true, &problem))
        XCTAssertNil(problem)
        var expectedBomOnly = bom
        expectedBomOnly.append(Data("SET GamePadEnable \"1\"\n".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: bomOnlyPath)), expectedBomOnly)

        // Repeated UTF-8 BOMs (EF BB BF EF BB BF) must preserve every BOM prefix on both no-op and update.
        let doubleBomPath = configPath("double_bom/WTF/Config.wtf")
        var doubleInitial = bom
        doubleInitial.append(bom)
        doubleInitial.append(Data("SET portal \"us\"\nSET GamePadEnable \"0\"\n".utf8))
        try writeRaw(doubleBomPath, data: doubleInitial)

        let doubleInode = try inodeOf(doubleBomPath)
        XCTAssertTrue(sp_config_set_gamepad_file(doubleBomPath, false, &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(try inodeOf(doubleBomPath), doubleInode, "no-op on repeated BOM must not rewrite")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: doubleBomPath)), doubleInitial)

        XCTAssertTrue(sp_config_set_gamepad_file(doubleBomPath, true, &problem))
        XCTAssertNil(problem)
        var expectedDouble = bom
        expectedDouble.append(bom)
        expectedDouble.append(Data("SET portal \"us\"\nSET GamePadEnable \"1\"\n".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: doubleBomPath)), expectedDouble)

        // Single or repeated UTF-8 BOM followed by a managed first line and legacy non-UTF-8 bytes
        // later in the file: the ISO-8859-1 fallback must decode the body after the BOM(s) so
        // line 1 is parsed and updated in place, and writes must restore exact BOM and legacy bytes.
        for bomRepeat in [1, 2] {
            let docs = tempDir.appendingPathComponent("bom_legacy_\(bomRepeat)").path
            let foreverCfg = (docs as NSString).appendingPathComponent("_forever_/WTF/Config.wtf")
            var prefix = Data()
            for _ in 0..<bomRepeat { prefix.append(bom) }
            var legacyTail = Data("SET realmName \"Caf".utf8)
            legacyTail.append(contentsOf: [0xE9])  // Latin-1 'é', invalid UTF-8
            legacyTail.append(Data("\"\n".utf8))

            var legacyInitial = prefix
            legacyInitial.append(Data("SET GamePadEnable \"0\"\n".utf8))
            legacyInitial.append(legacyTail)
            try writeRaw(foreverCfg, data: legacyInitial)

            // Forever defaults GamePadEnable to 1, so reading false proves line 1 was parsed.
            var gp: ObjCBool = true
            var preset: SPGraphicsPreset = .high
            XCTAssertTrue(sp_config_read_state_in_root(docs, "forever", &gp, &preset, &problem))
            XCTAssertNil(problem)
            XCTAssertFalse(gp.boolValue, "explicit first-line GamePadEnable \"0\" must override Forever default (bomRepeat=\(bomRepeat))")
            XCTAssertEqual(preset, .custom)

            // No-op write must recognize exact byte equality (BOM + ISO-8859-1 body) and skip rewriting.
            let legacyInode = try inodeOf(foreverCfg)
            XCTAssertTrue(sp_config_set_gamepad_in_root(docs, "forever", false, &problem))
            XCTAssertNil(problem)
            XCTAssertEqual(try inodeOf(foreverCfg), legacyInode)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: foreverCfg)), legacyInitial)

            // Toggling ON must update line 1 in place (no duplicate appended) and preserve BOM(s) and 0xE9.
            XCTAssertTrue(sp_config_set_gamepad_in_root(docs, "forever", true, &problem))
            XCTAssertNil(problem)
            var legacyExpected = prefix
            legacyExpected.append(Data("SET GamePadEnable \"1\"\n".utf8))
            legacyExpected.append(legacyTail)
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: foreverCfg)), legacyExpected)
            XCTAssertTrue(sp_config_read_state_in_root(docs, "forever", &gp, &preset, &problem))
            XCTAssertNil(problem)
            XCTAssertTrue(gp.boolValue)
        }
    }

    func testOutputExceedingMaxFileBytesRejectedWithoutModifyingExistingFile() throws {
        // File just under SPConfigMaxFileBytes passes read, but appending SET GamePadEnable "1"\n exceeds cap.
        let nearMaxPath = configPath("near_max/WTF/Config.wtf")
        var payload = Data(repeating: UInt8(ascii: "#"), count: Int(SPConfigMaxFileBytes) - 4)
        payload.append(Data("\n\n\n\n".utf8))
        XCTAssertEqual(payload.count, Int(SPConfigMaxFileBytes))
        try writeRaw(nearMaxPath, data: payload)

        let inodeBefore = try inodeOf(nearMaxPath)
        var problem: NSString?
        XCTAssertNotNil(sp_config_read_managed_file(nearMaxPath, &problem))
        XCTAssertNil(problem)

        // Appending pushes output past SPConfigMaxFileBytes -> must fail and leave original file intact.
        XCTAssertFalse(sp_config_set_gamepad_file(nearMaxPath, true, &problem))
        XCTAssertNotNil(problem)
        XCTAssertEqual(try inodeOf(nearMaxPath), inodeBefore)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: nearMaxPath)), payload)
        // Next read still succeeds.
        problem = nil
        XCTAssertNotNil(sp_config_read_managed_file(nearMaxPath, &problem))
        XCTAssertNil(problem)

        // Same-size in-place update at exact SPConfigMaxFileBytes still succeeds.
        let exactPath = configPath("exact_max/WTF/Config.wtf")
        let line = Data("SET GamePadEnable \"0\"\n".utf8)
        var exact = Data(repeating: UInt8(ascii: "#"), count: Int(SPConfigMaxFileBytes) - line.count - 1)
        exact.append(UInt8(ascii: "\n"))
        exact.append(line)
        XCTAssertEqual(exact.count, Int(SPConfigMaxFileBytes))
        try writeRaw(exactPath, data: exact)

        problem = nil
        XCTAssertTrue(sp_config_set_gamepad_file(exactPath, true, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(sp_config_read_gamepad_file(exactPath, &problem))
        XCTAssertNil(problem)
    }

    // MARK: - Symlink Refusal & Special Files

    func testRefusesSymlinkConfigFileExistingAndDangling() throws {
        let victim = tempDir.appendingPathComponent("victim.txt")
        try "DO NOT TOUCH\n".write(to: victim, atomically: true, encoding: .utf8)

        let wtf = tempDir.appendingPathComponent("WTF", isDirectory: true)
        try FileManager.default.createDirectory(at: wtf, withIntermediateDirectories: true)
        let link = wtf.appendingPathComponent("Config.wtf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim)

        var problem: NSString?
        XCTAssertNil(sp_config_read_managed_file(link.path, &problem))
        XCTAssertNotNil(problem)

        problem = nil
        XCTAssertFalse(sp_config_set_gamepad_file(link.path, true, &problem))
        XCTAssertNotNil(problem)
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "DO NOT TOUCH\n")

        // Dangling symlink must also be refused and never create the target.
        let danglingTarget = tempDir.appendingPathComponent("should-not-exist.txt")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: danglingTarget)

        problem = nil
        XCTAssertNil(sp_config_read_managed_file(link.path, &problem))
        XCTAssertNotNil(problem)

        problem = nil
        XCTAssertFalse(sp_config_apply_preset_file(link.path, .battery, &problem))
        XCTAssertNotNil(problem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: danglingTarget.path))
    }

    func testRefusesSymlinkWTFDirectoryAndFlavorFolder() throws {
        let outside = tempDir.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideConfig = outside.appendingPathComponent("Config.wtf")
        try "SET GamePadEnable \"1\"\n".write(to: outsideConfig, atomically: true, encoding: .utf8)

        let symlinkWTF = tempDir.appendingPathComponent("WTF")
        try FileManager.default.createSymbolicLink(at: symlinkWTF, withDestinationURL: outside)
        let throughLink = symlinkWTF.appendingPathComponent("Config.wtf").path

        var problem: NSString?
        XCTAssertNil(sp_config_read_managed_file(throughLink, &problem))
        XCTAssertNotNil(problem)

        problem = nil
        XCTAssertFalse(sp_config_set_gamepad_file(throughLink, false, &problem))
        XCTAssertNotNil(problem)
        XCTAssertEqual(try String(contentsOf: outsideConfig, encoding: .utf8), "SET GamePadEnable \"1\"\n")

        // Root-anchored flavor helpers must refuse symlinks at Documents, _<flavor>_, WTF, and Config.wtf.
        let docs = tempDir.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)

        let outsideGame = tempDir.appendingPathComponent("outside_game", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideGame.appendingPathComponent("WTF"), withIntermediateDirectories: true)
        try "SET GamePadEnable \"1\"\n".write(to: outsideGame.appendingPathComponent("WTF/Config.wtf"), atomically: true, encoding: .utf8)

        let linkedFlavor = docs.appendingPathComponent("_retail_")
        try FileManager.default.createSymbolicLink(at: linkedFlavor, withDestinationURL: outsideGame)

        var gamepad: ObjCBool = false
        var preset: SPGraphicsPreset = .custom
        problem = nil
        XCTAssertFalse(sp_config_read_state_in_root(docs.path, "retail", &gamepad, &preset, &problem))
        XCTAssertNotNil(problem)

        problem = nil
        XCTAssertFalse(sp_config_set_gamepad_in_root(docs.path, "retail", false, &problem))
        XCTAssertNotNil(problem)
        XCTAssertEqual(try String(contentsOf: outsideGame.appendingPathComponent("WTF/Config.wtf"), encoding: .utf8),
                       "SET GamePadEnable \"1\"\n")

        // Trailing slash on a symlinked Documents root must still be refused.
        let docsLink = tempDir.appendingPathComponent("DocsLink")
        try FileManager.default.createSymbolicLink(at: docsLink, withDestinationURL: docs)
        problem = nil
        XCTAssertFalse(sp_config_read_state_in_root(docsLink.path + "/", "classic_era", &gamepad, &preset, &problem))
        XCTAssertNotNil(problem)

        // Trailing "/." and ".." segments must never bypass O_NOFOLLOW on either path or rooted APIs.
        problem = nil
        XCTAssertNil(sp_config_read_managed_file(symlinkWTF.path + "/./Config.wtf", &problem))
        XCTAssertNotNil(problem)
        problem = nil
        XCTAssertFalse(sp_config_set_gamepad_file(symlinkWTF.path + "/./Config.wtf", false, &problem))
        XCTAssertNotNil(problem)
        problem = nil
        XCTAssertFalse(sp_config_read_state_in_root(docsLink.path + "/.", "classic_era", &gamepad, &preset, &problem))
        XCTAssertNotNil(problem)
        problem = nil
        XCTAssertFalse(sp_config_set_gamepad_in_root(docs.path + "/../Documents", "classic_era", true, &problem))
        XCTAssertNotNil(problem)

        // Step 2 (s == 1): symlinked WTF and regular-file WTF inside a real Documents/_<flavor>_/ folder.
        let realClassic = docs.appendingPathComponent("_classic_era_", isDirectory: true)
        try FileManager.default.createDirectory(at: realClassic, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: realClassic.appendingPathComponent("WTF"), withDestinationURL: outside)

        problem = nil
        XCTAssertFalse(sp_config_read_state_in_root(docs.path, "classic_era", &gamepad, &preset, &problem))
        XCTAssertNotNil(problem)
        problem = nil
        XCTAssertFalse(sp_config_set_gamepad_in_root(docs.path, "classic_era", false, &problem))
        XCTAssertNotNil(problem)
        problem = nil
        XCTAssertFalse(sp_config_apply_preset_in_root(docs.path, "classic_era", .battery, &problem))
        XCTAssertNotNil(problem)
        var removed: ObjCBool = true
        problem = nil
        XCTAssertFalse(sp_config_remove_in_root(docs.path, "classic_era", &removed, &problem))
        XCTAssertNotNil(problem)
        XCTAssertFalse(removed.boolValue)
        XCTAssertEqual(try String(contentsOf: outsideConfig, encoding: .utf8), "SET GamePadEnable \"1\"\n")

        let realAnniv = docs.appendingPathComponent("_anniversary_", isDirectory: true)
        try FileManager.default.createDirectory(at: realAnniv, withIntermediateDirectories: true)
        try "not a dir".write(to: realAnniv.appendingPathComponent("WTF"), atomically: true, encoding: .utf8)
        problem = nil
        XCTAssertFalse(sp_config_read_state_in_root(docs.path, "anniversary", &gamepad, &preset, &problem))
        XCTAssertNotNil(problem)
        problem = nil
        XCTAssertFalse(sp_config_set_gamepad_in_root(docs.path, "anniversary", true, &problem))
        XCTAssertNotNil(problem)

        // Invalid flavor names must be rejected cleanly.
        for badFlavor in ["", "../etc", "retail/sub", "Retail", "a-b", String(repeating: "a", count: 33)] {
            problem = nil
            XCTAssertFalse(sp_config_set_gamepad_in_root(docs.path, badFlavor, true, &problem), "should reject \(badFlavor)")
            XCTAssertNotNil(problem)
        }
    }

    func testRefusesNonRegularBinaryAndOversizedFiles() throws {
        // Directory at Config.wtf path.
        let dirConfig = tempDir.appendingPathComponent("case1/WTF/Config.wtf", isDirectory: true)
        try FileManager.default.createDirectory(at: dirConfig, withIntermediateDirectories: true)
        var problem: NSString?
        XCTAssertNil(sp_config_read_managed_file(dirConfig.path, &problem))
        XCTAssertNotNil(problem)
        problem = nil
        XCTAssertFalse(sp_config_set_gamepad_file(dirConfig.path, true, &problem))
        XCTAssertNotNil(problem)

        // FIFO at Config.wtf path must not block and must be refused.
        let fifoDir = tempDir.appendingPathComponent("case2/WTF", isDirectory: true)
        try FileManager.default.createDirectory(at: fifoDir, withIntermediateDirectories: true)
        let fifoPath = fifoDir.appendingPathComponent("Config.wtf").path
        XCTAssertEqual(mkfifo(fifoPath, 0o644), 0)
        problem = nil
        XCTAssertNil(sp_config_read_managed_file(fifoPath, &problem))
        XCTAssertNotNil(problem)
        problem = nil
        XCTAssertFalse(sp_config_set_gamepad_file(fifoPath, true, &problem))
        XCTAssertNotNil(problem)

        // Binary file with NUL byte must be refused.
        let binPath = configPath("case3/WTF/Config.wtf")
        try writeRaw(binPath, data: Data([0x53, 0x45, 0x54, 0x00, 0x0A]))
        problem = nil
        XCTAssertNil(sp_config_read_managed_file(binPath, &problem))
        XCTAssertNotNil(problem)
        problem = nil
        XCTAssertFalse(sp_config_set_gamepad_file(binPath, true, &problem))
        XCTAssertNotNil(problem)

        // Oversized file (> SPConfigMaxFileBytes) must be refused.
        let bigPath = configPath("case4/WTF/Config.wtf")
        let oversized = Data(repeating: UInt8(ascii: "#"), count: Int(SPConfigMaxFileBytes) + 1)
        try writeRaw(bigPath, data: oversized)
        problem = nil
        XCTAssertNil(sp_config_read_managed_file(bigPath, &problem))
        XCTAssertNotNil(problem)
        problem = nil
        XCTAssertFalse(sp_config_set_gamepad_file(bigPath, true, &problem))
        XCTAssertNotNil(problem)
    }

    // MARK: - Root-Anchored Lifecycle & Atomic Write Durability

    func testRootAnchoredCreatesFlavorAndWTFFoldersAndReadsState() throws {
        let docs = tempDir.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)

        var gamepad: ObjCBool = true
        var preset: SPGraphicsPreset = .high
        var problem: NSString?

        // Retail and Classic default GamePadEnable to 0 when Config.wtf is missing; reading creates nothing.
        XCTAssertTrue(sp_config_read_state_in_root(docs.path, "retail", &gamepad, &preset, &problem))
        XCTAssertNil(problem)
        XCTAssertFalse(gamepad.boolValue)
        XCTAssertEqual(preset, .custom)
        XCTAssertFalse(FileManager.default.fileExists(atPath: docs.appendingPathComponent("_retail_").path))

        // Forever defaults GamePadEnable to 1 when Config.wtf is missing (or when omitted on save);
        // reading must reflect true without creating _forever_/.
        gamepad = false
        XCTAssertTrue(sp_config_read_state_in_root(docs.path, "forever", &gamepad, &preset, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(gamepad.boolValue)
        XCTAssertEqual(preset, .custom)
        XCTAssertFalse(FileManager.default.fileExists(atPath: docs.appendingPathComponent("_forever_").path))
        XCTAssertTrue(sp_config_gamepad_enabled_in_text_for_flavor("", "forever"))
        XCTAssertFalse(sp_config_gamepad_enabled_in_text_for_flavor("", "retail"))
        XCTAssertFalse(sp_config_gamepad_enabled_in_text_for_flavor("", "classic_era"))

        // Applying a preset and toggling Gamepad Mode OFF on Forever writes SET GamePadEnable "0" and reads back false.
        XCTAssertTrue(sp_config_apply_preset_in_root(docs.path, "forever", .balanced, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(sp_config_set_gamepad_in_root(docs.path, "forever", false, &problem))
        XCTAssertNil(problem)

        XCTAssertTrue(sp_config_read_state_in_root(docs.path, "forever", &gamepad, &preset, &problem))
        XCTAssertNil(problem)
        XCTAssertFalse(gamepad.boolValue)
        XCTAssertEqual(preset, .balanced)

        // Toggling Gamepad Mode back ON on Forever writes SET GamePadEnable "1" and reads back true.
        XCTAssertTrue(sp_config_set_gamepad_in_root(docs.path, "forever", true, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(sp_config_read_state_in_root(docs.path, "forever", &gamepad, &preset, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(gamepad.boolValue)
        XCTAssertEqual(preset, .balanced)
    }

    func testCellularNetworkCVarsAreOrthogonalToGraphicsPresets() throws {
        let docs = tempDir.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)

        var problem: NSString?
        var fastLoading: ObjCBool = true
        var ipv6: ObjCBool = true
        // Missing Config.wtf reads both cellular toggles as false without creating _forever_/.
        XCTAssertTrue(sp_config_read_network_state_in_root(docs.path, "forever", &fastLoading, &ipv6, &problem))
        XCTAssertNil(problem)
        XCTAssertFalse(fastLoading.boolValue)
        XCTAssertFalse(ipv6.boolValue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: docs.appendingPathComponent("_forever_").path))

        // Apply Cool 60 (Endurance), then toggle both cellular CVars ON: preset detection stays .endurance.
        XCTAssertTrue(sp_config_apply_preset_in_root(docs.path, "forever", .endurance, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(sp_config_set_fast_loading_in_root(docs.path, "forever", true, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(sp_config_set_ipv6_in_root(docs.path, "forever", true, &problem))
        XCTAssertNil(problem)

        XCTAssertTrue(sp_config_read_network_state_in_root(docs.path, "forever", &fastLoading, &ipv6, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(fastLoading.boolValue)
        XCTAssertTrue(ipv6.boolValue)

        var gamepad: ObjCBool = false
        var preset: SPGraphicsPreset = .custom
        XCTAssertTrue(sp_config_read_state_in_root(docs.path, "forever", &gamepad, &preset, &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(preset, .endurance)

        // Toggle both OFF and confirm preset stays .endurance.
        XCTAssertTrue(sp_config_set_fast_loading_in_root(docs.path, "forever", false, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(sp_config_set_ipv6_in_root(docs.path, "forever", false, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(sp_config_read_network_state_in_root(docs.path, "forever", &fastLoading, &ipv6, &problem))
        XCTAssertNil(problem)
        XCTAssertFalse(fastLoading.boolValue)
        XCTAssertFalse(ipv6.boolValue)
        XCTAssertTrue(sp_config_read_state_in_root(docs.path, "forever", &gamepad, &preset, &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(preset, .endurance)
    }

    func testAtomicReplacementChangesInodeLeavesNoTempFilesAndSurvivesReadOnlyDir() throws {
        let path = configPath()
        let wtfDir = tempDir.appendingPathComponent("WTF", isDirectory: true)
        try writeRaw(path, text: "SET portal \"us\"\nSET GamePadEnable \"0\"\n")

        let inodeBefore = try inodeOf(path)
        var problem: NSString?

        // Byte-identical update skips unnecessary rewrite (inode unchanged).
        XCTAssertTrue(sp_config_set_gamepad_file(path, false, &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(try inodeOf(path), inodeBefore)

        // Real change writes sibling temp file and atomically replaces Config.wtf (new inode).
        XCTAssertTrue(sp_config_set_gamepad_file(path, true, &problem))
        XCTAssertNil(problem)
        let inodeAfter = try inodeOf(path)
        XCTAssertNotEqual(inodeAfter, inodeBefore)

        // No leftover temp files in WTF/.
        let entries = try FileManager.default.contentsOfDirectory(atPath: wtfDir.path)
        XCTAssertEqual(entries, ["Config.wtf"])

        // When WTF/ is read-only, atomic write fails cleanly and leaves Config.wtf intact.
        let snapshot = try readRaw(path)
        XCTAssertEqual(chmod(wtfDir.path, 0o555), 0)
        defer { _ = chmod(wtfDir.path, 0o755) }

        problem = nil
        XCTAssertFalse(sp_config_apply_preset_file(path, .high, &problem))
        XCTAssertNotNil(problem)
        XCTAssertEqual(try readRaw(path), snapshot)
        XCTAssertEqual(try inodeOf(path), inodeAfter)
    }

    func testConcurrentUpdatesRemainConsistentWithNoTempLeftovers() throws {
        let path = configPath()
        let wtfDir = tempDir.appendingPathComponent("WTF", isDirectory: true)
        try writeRaw(path, text: "SET portal \"us\"\n")

        let group = DispatchGroup()
        let queue = DispatchQueue(label: "ConfigPresetsTests.concurrent", attributes: .concurrent)
        let errorLock = NSLock()
        var failures: [String] = []

        for i in 0..<24 {
            group.enter()
            queue.async {
                defer { group.leave() }
                var problem: NSString?
                let ok: Bool
                if i % 2 == 0 {
                    ok = sp_config_set_gamepad_file(path, (i / 2) % 2 == 0, &problem)
                } else {
                    let presets: [SPGraphicsPreset] = [.battery, .endurance, .balanced, .high]
                    ok = sp_config_apply_preset_file(path, presets[i % presets.count], &problem)
                }
                if !ok {
                    errorLock.lock()
                    failures.append((problem as String?) ?? "unknown")
                    errorLock.unlock()
                }
            }
        }
        group.wait()

        XCTAssertTrue(failures.isEmpty, "concurrent updates failed: \(failures)")
        let content = try readRaw(path)
        XCTAssertTrue(content.contains("SET portal \"us\"\n"))
        var problem: NSString?
        XCTAssertNotEqual(sp_config_read_preset_file(path, &problem), .custom)
        XCTAssertNil(problem)
        let entries = try FileManager.default.contentsOfDirectory(atPath: wtfDir.path)
        XCTAssertEqual(entries, ["Config.wtf"])
    }

    // MARK: - Launch-Time Alignment, First-Run RenderScale, & External Conflict Detection

    func testLaunchTimeRegionTransformPreservesNonUTF8PresetAndGamepad() throws {
        let docs = tempDir.appendingPathComponent("Documents", isDirectory: true)
        let retailConfig = docs.appendingPathComponent("_retail_/WTF/Config.wtf")
        var raw = Data("SET realmName \"Caf".utf8)
        raw.append(0xE9)  // ISO-8859-1 byte
        raw.append(Data("\"\n".utf8))
        try writeRaw(retailConfig.path, data: raw)

        var problem: NSString?
        XCTAssertTrue(sp_config_apply_preset_in_root(docs.path, "retail", .balanced, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(sp_config_set_gamepad_in_root(docs.path, "retail", true, &problem))
        XCTAssertNil(problem)

        // Simulate launcher.m's game_region rewrite through sp_config_transform_in_root: must NOT wipe
        // the non-UTF-8 file, preset, or Gamepad Mode.
        let choice = ["Region": "eu", "Text": "deDE", "Speech": "deDE", "Source": "picked"]
        XCTAssertTrue(sp_config_transform_in_root(docs.path, "retail", { text, existed, writeOut in
            var set: NSArray?
            let next = sp_config_with_region(existed ? text : nil, choice, &set)
            writeOut.pointee = ObjCBool((set?.count ?? 0) > 0)
            return next
        }, &problem))
        XCTAssertNil(problem)

        var gamepad: ObjCBool = false
        var preset: SPGraphicsPreset = .custom
        XCTAssertTrue(sp_config_read_state_in_root(docs.path, "retail", &gamepad, &preset, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(gamepad.boolValue)
        XCTAssertEqual(preset, .balanced)

        let afterData = try Data(contentsOf: retailConfig)
        XCTAssertTrue(afterData.contains(0xE9), "non-UTF-8 byte must survive launch-time region rewrite")
        let latin1 = try XCTUnwrap(String(data: afterData, encoding: .isoLatin1))
        XCTAssertTrue(latin1.contains("SET portal \"eu\"\n"))
        XCTAssertTrue(latin1.contains("SET textLocale \"deDE\"\n"))
        XCTAssertTrue(latin1.contains("SET audioLocale \"deDE\"\n"))
    }

    func testFirstRunRenderScaleSeedAndResetAgreement() throws {
        let docs = tempDir.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)

        var seeded: ObjCBool = false
        var problem: NSString?

        // Fresh install with no Config.wtf seeds RenderScale "0.5".
        XCTAssertTrue(sp_config_seed_default_renderscale_in_root(docs.path, "classic_era", &seeded, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(seeded.boolValue)
        XCTAssertEqual(sp_config_read_managed_in_root(docs.path, "classic_era", &problem)?["RenderScale"], "0.5")

        // Second seed call with RenderScale already present is a no-op.
        XCTAssertTrue(sp_config_seed_default_renderscale_in_root(docs.path, "classic_era", &seeded, &problem))
        XCTAssertNil(problem)
        XCTAssertFalse(seeded.boolValue)

        // Reset removes Config.wtf cleanly; second reset reports removed = false.
        var removed: ObjCBool = false
        XCTAssertTrue(sp_config_remove_in_root(docs.path, "classic_era", &removed, &problem))
        XCTAssertNil(problem)
        XCTAssertTrue(removed.boolValue)
        XCTAssertTrue(sp_config_remove_in_root(docs.path, "classic_era", &removed, &problem))
        XCTAssertNil(problem)
        XCTAssertFalse(removed.boolValue)

        // High preset whose default RenderScale (1.0) was omitted by WoW must NOT be overwritten with 0.5!
        let highConfig = docs.appendingPathComponent("_retail_/WTF/Config.wtf")
        try writeRaw(highConfig.path, text: """
        SET graphicsQuality "7"
        SET graphicsParticleDensity "3"
        SET graphicsSSAO "2"
        SET graphicsDepthEffects "1"
        SET graphicsComputeEffects "1"
        SET volumeFogLevel "1"
        SET graphicsGroundClutter "5"
        SET MSAAQuality "1"
        SET maxFPS "0"
        SET maxFPSBk "15"
        """ + "\n")
        var gamepad: ObjCBool = false
        var preset: SPGraphicsPreset = .custom
        XCTAssertTrue(sp_config_read_state_in_root(docs.path, "retail", &gamepad, &preset, &problem))
        XCTAssertEqual(preset, .high)

        XCTAssertTrue(sp_config_seed_default_renderscale_in_root(docs.path, "retail", &seeded, &problem))
        XCTAssertNil(problem)
        XCTAssertFalse(seeded.boolValue, "High preset with omitted RenderScale must not be overwritten with 0.5")
        XCTAssertTrue(sp_config_read_state_in_root(docs.path, "retail", &gamepad, &preset, &problem))
        XCTAssertEqual(preset, .high)
    }

    func testExternalEditConflictDetectedOnCreateUpdateAndPersistentRace() throws {
        let docs = tempDir.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let wtfDir = docs.appendingPathComponent("_retail_/WTF", isDirectory: true)
        let configURL = wtfDir.appendingPathComponent("Config.wtf")

        // Case A: Creation race (RENAME_EXCL) — external process creates Config.wtf before commit;
        // retry merges both the external edit and our update instead of clobbering.
        var createAttempts = 0
        var problem: NSString?
        XCTAssertTrue(sp_config_transform_in_root(docs.path, "retail", { text, existed, writeOut in
            createAttempts += 1
            if createAttempts == 1 {
                XCTAssertFalse(existed)
                try? FileManager.default.createDirectory(at: wtfDir, withIntermediateDirectories: true)
                try? "SET customExternal \"from_files\"\n".write(to: configURL, atomically: true, encoding: .utf8)
            } else {
                XCTAssertTrue(existed)
                XCTAssertTrue(text.contains("SET customExternal \"from_files\""))
            }
            writeOut.pointee = true
            return sp_config_apply_updates(text, ["GamePadEnable": "1"], ["GamePadEnable"], nil)
        }, &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(createAttempts, 2)
        let afterCreate = try readRaw(configURL.path)
        XCTAssertTrue(afterCreate.contains("SET customExternal \"from_files\"\n"))
        XCTAssertTrue(afterCreate.contains("SET GamePadEnable \"1\"\n"))

        // Case B: Update race (fstatat snapshot verification) — external process replaces Config.wtf
        // between read and rename; retry preserves external edit and applies our update.
        var updateAttempts = 0
        XCTAssertTrue(sp_config_transform_in_root(docs.path, "retail", { text, existed, writeOut in
            updateAttempts += 1
            XCTAssertTrue(existed)
            if updateAttempts == 1 {
                try? "SET customExternal \"updated_externally\"\nSET GamePadEnable \"1\"\n".write(to: configURL, atomically: true, encoding: .utf8)
            } else {
                XCTAssertTrue(text.contains("SET customExternal \"updated_externally\""))
            }
            writeOut.pointee = true
            return sp_config_apply_updates(text, ["GamePadEnable": "0"], ["GamePadEnable"], nil)
        }, &problem))
        XCTAssertNil(problem)
        XCTAssertEqual(updateAttempts, 2)
        let afterUpdate = try readRaw(configURL.path)
        XCTAssertTrue(afterUpdate.contains("SET customExternal \"updated_externally\"\n"))
        XCTAssertTrue(afterUpdate.contains("SET GamePadEnable \"0\"\n"))

        // Case C: Persistent conflict on every attempt fails cleanly without clobbering latest external edit.
        var raceAttempts = 0
        problem = nil
        XCTAssertFalse(sp_config_transform_in_root(docs.path, "retail", { text, _, writeOut in
            raceAttempts += 1
            try? "SET customExternal \"race_\(raceAttempts)\"\n".write(to: configURL, atomically: true, encoding: .utf8)
            writeOut.pointee = true
            return sp_config_apply_updates(text, ["GamePadEnable": "1"], ["GamePadEnable"], nil)
        }, &problem))
        XCTAssertEqual(raceAttempts, 3)
        XCTAssertNotNil(problem)
        XCTAssertEqual(try readRaw(configURL.path), "SET customExternal \"race_3\"\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: wtfDir.path), ["Config.wtf"])
    }
}

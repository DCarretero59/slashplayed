import XCTest
import Darwin

/// Unit tests for `AddonSync`: Mac → Device delta planning (skipping unchanged files, updating changed
/// ones, preserving built-in `SPKeyboard`, `SPMovie`, and `SPHover`), `.bak` and `Config.wtf` exclusion,
/// WoW account-folder resolution, flavor-mismatch and single-addon guards, byte-oriented Lua 5.1
/// `EllesmereUIDB.ppUIScale` / `ppUIScaleAuto` preservation round-trips, descriptor-anchored symlink and
/// special-file refusal (including ancestors and retry-time swaps), atomic snapshots, safe running-client
/// waits, privacy sanitization, same-kind mirror device attribution, and cancellation.
final class AddonSyncTests: XCTestCase {
    private func makeTempDir(_ prefix: String = "sp-addonsync-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    @discardableResult
    private func writeFile(_ root: URL, _ relative: String, _ content: String, date: Date? = nil) throws -> URL {
        let url = root.appending(path: relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
        if let date {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        return url
    }

    // MARK: - Delta Planning & Protected Built-In Addons

    /// Delta planning skips unchanged files (same size, mtime within 1 s, such as large unchanged voiceover
    /// audio packs), copies missing/resized/re-dated files, skips hidden `.git` / Finder metadata throughout
    /// addon folders, and always preserves Slashplayed's built-in `SPKeyboard`, `SPMovie`, and `SPHover`
    /// folders regardless of case.
    func testMacToDeviceDeltaPlanningAndProtectedAddons() throws {
        let root = try makeTempDir()
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        let voiceAudio = String(repeating: "A", count: 4096)
        try writeFile(root, "_forever_/Interface/AddOns/VoiceOverPack/VoiceOverPack.toc", "## Title: VoiceOver\n", date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/VoiceOverPack/audio/line001.ogg", voiceAudio, date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/VoiceOverPack/audio/line002.ogg", voiceAudio, date: baseDate)

        try writeFile(root, "_forever_/Interface/AddOns/Details/Details.lua", "local v = 2 -- longer", date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/Details/Config.lua", "abcd", date: baseDate.addingTimeInterval(120))
        try writeFile(root, "_forever_/Interface/AddOns/Details/NewModule.lua", "return {}", date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/Details/empty.lua", "", date: baseDate)
        // Nested hidden repo metadata inside an addon folder MUST be skipped.
        try writeFile(root, "_forever_/Interface/AddOns/Details/.git/HEAD", "ref: refs/heads/main\n", date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/Details/.pkgmeta", "package-as: Details\n", date: baseDate)

        // Built-in Slashplayed addons in varied case: MUST be preserved untouched.
        try writeFile(root, "_forever_/Interface/AddOns/SPKeyboard/SPKeyboard.lua", "override", date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/spmovie/SPMovie.lua", "override", date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/SpHoVeR/SPHover.lua", "override", date: baseDate)

        // Addon whose name merely starts with a protected prefix: MUST be synced.
        try writeFile(root, "_forever_/Interface/AddOns/SPKeyboardHelper/init.lua", "ok", date: baseDate)

        // Metadata and stray top-level files: MUST be skipped.
        try writeFile(root, "_forever_/Interface/AddOns/.DS_Store", "junk", date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/Details/.DS_Store", "junk", date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/Details/._Details.lua", "appledouble", date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/__MACOSX/foo.lua", "junk", date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/.git/HEAD", "ref", date: baseDate)
        try writeFile(root, "_forever_/Interface/AddOns/README.txt", "stray top-level file", date: baseDate)

        let deviceFiles: [String: (size: Int64, date: Date)] = [
            "_forever_/Interface/AddOns/VoiceOverPack/VoiceOverPack.toc": (Int64("## Title: VoiceOver\n".utf8.count), baseDate),
            "_forever_/Interface/AddOns/VoiceOverPack/audio/line001.ogg": (Int64(voiceAudio.utf8.count), baseDate.addingTimeInterval(0.4)),
            "_forever_/Interface/AddOns/VoiceOverPack/audio/line002.ogg": (Int64(voiceAudio.utf8.count), baseDate.addingTimeInterval(-0.4)),
            "_forever_/Interface/AddOns/Details/Details.lua": (Int64(10), baseDate),
            "_forever_/Interface/AddOns/Details/Config.lua": (Int64(4), baseDate),
            "_forever_/Interface/AddOns/SPKeyboard/SPKeyboard.lua": (Int64(1), baseDate.addingTimeInterval(-999)),
        ]

        let plan = try AddonSync.planMacToDevice(
            flavor: .forever,
            sourceRoot: root,
            includeAddons: true,
            includeSavedVariables: false,
            keepDestinationUIScale: true,
            deviceFiles: deviceFiles)

        XCTAssertEqual(plan.skippedUnchangedAddons, 3)
        XCTAssertEqual(Set(plan.skippedProtectedAddons), Set(["SPKeyboard", "spmovie", "SpHoVeR"]))
        XCTAssertEqual(plan.changedAddonNames, ["Details", "SPKeyboardHelper"])

        let byDest = Dictionary(uniqueKeysWithValues: plan.copies.map { ($0.destination, $0) })
        XCTAssertEqual(Set(byDest.keys), Set([
            "Documents/_forever_/Interface/AddOns/Details/Details.lua",
            "Documents/_forever_/Interface/AddOns/Details/Config.lua",
            "Documents/_forever_/Interface/AddOns/Details/NewModule.lua",
            "Documents/_forever_/Interface/AddOns/Details/empty.lua",
            "Documents/_forever_/Interface/AddOns/SPKeyboardHelper/init.lua",
        ]))
        XCTAssertEqual(byDest["Documents/_forever_/Interface/AddOns/Details/Details.lua"]?.reason, .size(device: 10))
        XCTAssertEqual(byDest["Documents/_forever_/Interface/AddOns/Details/Config.lua"]?.reason, .date(device: baseDate))
        XCTAssertEqual(byDest["Documents/_forever_/Interface/AddOns/Details/NewModule.lua"]?.reason, .missing)
        XCTAssertEqual(byDest["Documents/_forever_/Interface/AddOns/Details/empty.lua"]?.size, 0)

        let expectedGrowth = Int64("local v = 2 -- longer".utf8.count - 10)
            + 0
            + Int64("return {}".utf8.count)
            + 0
            + Int64("ok".utf8.count)
        XCTAssertEqual(plan.copyGrowth, expectedGrowth)
    }

    // MARK: - SavedVariables `.bak` Exclusion, `Config.wtf` Safety, & Newer-on-Destination Tracking

    /// Only flat `*.lua` files inside `WTF/Account/<acct>/SavedVariables/` are synced. `.bak` files,
    /// `Config.wtf`, caches, hidden files, and subdirectories are strictly excluded; overwriting a newer
    /// destination SavedVariables file is tracked in `newerOnDestinationSavedVariablesCount`.
    func testSavedVariablesExcludesBakConfigWtfAndTracksNewerDestinationFiles() throws {
        let root = try makeTempDir()
        let t = Date(timeIntervalSince1970: 1_800_000_000)

        try writeFile(root, "WTF/Config.wtf", "SET portal \"us\"\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/config-cache.wtf", "SET x 1\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/bindings-cache.wtf", "bind\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/macros-cache.txt", "macro\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/SavedVariables/EllesmereUI.lua", "EllesmereUIDB = {}\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/SavedVariables/EllesmereUI.lua.bak", "backup\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/SavedVariables/Details.LUA.BAK", "backup2\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/SavedVariables/Old.bak", "backup3\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/SavedVariables/Details.lua", "DetailsDB = {}\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/SavedVariables/Config.wtf", "never\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/SavedVariables/.hidden.lua", "hidden\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/SavedVariables/._Details.lua", "appledouble\n", date: t)
        try writeFile(root, "WTF/Account/123456#1/SavedVariables/Nested/Extra.lua", "nested\n", date: t)

        // Device already has a NEWER Details.lua (played more recently on iPad).
        let deviceFiles: [String: (size: Int64, date: Date)] = [
            "_retail_/WTF/Account/123456#1/SavedVariables/Details.lua": (Int64("DetailsDB = { v = 99 }\n".utf8.count), t.addingTimeInterval(3600)),
        ]

        let plan = try AddonSync.planMacToDevice(
            flavor: .retail,
            sourceRoot: root,
            includeAddons: false,
            includeSavedVariables: true,
            keepDestinationUIScale: true,
            deviceFiles: deviceFiles)

        XCTAssertEqual(plan.copies.map(\.destination), [
            "Documents/_retail_/WTF/Account/123456#1/SavedVariables/Details.lua",
            "Documents/_retail_/WTF/Account/123456#1/SavedVariables/EllesmereUI.lua",
        ])
        XCTAssertEqual(plan.copies.map(\.displayName), [
            "SavedVariables/Details.lua",
            "SavedVariables/EllesmereUI.lua",
        ])
        XCTAssertEqual(plan.newerOnDestinationSavedVariablesCount, 1)
        XCTAssertTrue(plan.summaryLogLine.contains("1 newer on destination"), plan.summaryLogLine)
        XCTAssertFalse(plan.summaryLogLine.contains("123456#1"), plan.summaryLogLine)
        for copy in plan.copies {
            XCTAssertFalse(copy.displayName.contains("123456#1"), copy.displayName)
        }
    }

    // MARK: - Account-Folder Resolution

    /// Tests all account-folder resolution cases: empty device fallback, single differently named device
    /// account auto-detection, exact/case-insensitive match among multiple accounts, recency + SavedVariables
    /// preference, flavor isolation, direct snapshot folders, and unsafe device account filtering.
    func testAccountFolderResolution() throws {
        let t1 = Date(timeIntervalSince1970: 1_800_000_000)
        let t2 = t1.addingTimeInterval(3600)
        let t3 = t1.addingTimeInterval(7200)

        XCTAssertEqual(
            AddonSync.resolveDeviceAccount(in: [:], flavor: .forever, preferredSourceAccount: "MACACCT#1"),
            "MACACCT#1")

        let configOnly: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Config.wtf": (50, t1),
        ]
        XCTAssertEqual(
            AddonSync.resolveDeviceAccount(in: configOnly, flavor: .forever, preferredSourceAccount: "MACACCT#1"),
            "MACACCT#1")

        let singleDiff: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Account/DEVACCT#2/SavedVariables/Foo.lua": (100, t1),
        ]
        XCTAssertEqual(
            AddonSync.resolveDeviceAccount(in: singleDiff, flavor: .forever, preferredSourceAccount: "MACACCT#1"),
            "DEVACCT#2")

        let multiMatch: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Account/OTHER#9/SavedVariables/Foo.lua": (100, t3),
            "_forever_/WTF/Account/macacct#1/SavedVariables/Foo.lua": (100, t1),
        ]
        XCTAssertEqual(
            AddonSync.resolveDeviceAccount(in: multiMatch, flavor: .forever, preferredSourceAccount: "MACACCT#1"),
            "macacct#1")

        let multiNoMatch: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Account/NOSV#1/config-cache.wtf": (50, t3),
            "_forever_/WTF/Account/OLDER#2/SavedVariables/A.lua": (50, t1),
            "_forever_/WTF/Account/NEWER#3/SavedVariables/A.lua": (50, t2),
        ]
        XCTAssertEqual(
            AddonSync.resolveDeviceAccount(in: multiNoMatch, flavor: .forever, preferredSourceAccount: "MACACCT#1"),
            "NEWER#3")

        // Unsafe device account segments (backslash, traversal) are ignored.
        let unsafeDeviceAccounts: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Account/bad\\acct/SavedVariables/A.lua": (50, t3),
            "_forever_/WTF/Account/../SavedVariables/B.lua": (50, t3),
            "_forever_/WTF/Account/SAFE#1/SavedVariables/A.lua": (50, t1),
        ]
        XCTAssertEqual(
            AddonSync.deviceAccounts(in: unsafeDeviceAccounts, flavor: .forever).map(\.name),
            ["SAFE#1"])

        // Flavor isolation: `_retail_` account does NOT leak into `_forever_`.
        let otherFlavorOnly: [String: (size: Int64, date: Date)] = [
            "_retail_/WTF/Account/RETAILACCT#1/SavedVariables/A.lua": (50, t3),
        ]
        XCTAssertEqual(
            AddonSync.resolveDeviceAccount(in: otherFlavorOnly, flavor: .forever, preferredSourceAccount: "FOREVERACCT#1"),
            "FOREVERACCT#1")
        XCTAssertNil(
            AddonSync.resolveDeviceAccount(in: otherFlavorOnly, flavor: .forever, preferredSourceAccount: nil))

        // Direct snapshot folder (no WTF/Account/<acct>): uses device's account when present, errors if absent.
        let snapshotDir = try makeTempDir("sp-snapshot-src")
        try writeFile(snapshotDir, "Details.lua", "DetailsDB = { x = 1 }\n", date: t2)

        let planWithDeviceAcct = try AddonSync.planMacToDevice(
            flavor: .forever,
            sourceRoot: snapshotDir,
            includeAddons: false,
            includeSavedVariables: true,
            keepDestinationUIScale: true,
            deviceFiles: singleDiff)
        XCTAssertEqual(planWithDeviceAcct.resolvedTargetAccount, "DEVACCT#2")
        XCTAssertEqual(planWithDeviceAcct.copies.map(\.destination), [
            "Documents/_forever_/WTF/Account/DEVACCT#2/SavedVariables/Details.lua",
        ])

        XCTAssertThrowsError(try AddonSync.planMacToDevice(
            flavor: .forever,
            sourceRoot: snapshotDir,
            includeAddons: false,
            includeSavedVariables: true,
            keepDestinationUIScale: true,
            deviceFiles: [:])
        ) { error in
            XCTAssertEqual(error as? AddonSync.SyncError, .missingTargetAccount(flavor: Flavor.forever.name))
        }
    }

    // MARK: - SourceLayout Resolution, Flavor-Mismatch, Single Addon, & Account Inference

    func testSourceLayoutResolutionFlavorGuardsAndAccountInference() throws {
        let root = try makeTempDir()
        let t = Date(timeIntervalSince1970: 1_800_000_000)

        try writeFile(root, "_retail_/Interface/AddOns/MyAddon/MyAddon.toc", "## Title: MyAddon\n", date: t)
        try writeFile(root, "_retail_/Interface/AddOns/MyAddon/MyAddon.lua", "local x = 1\n", date: t)
        try writeFile(root, "_retail_/WTF/Account/100#1/SavedVariables/MyAddon.lua", "MyAddonDB = {}\n", date: t)

        // 1. From WoW install root
        let fromInstall = try AddonSync.SourceLayout.resolve(picked: root, flavor: .retail)
        XCTAssertEqual(fromInstall.addonsDirectory?.lastPathComponent, "AddOns")
        XCTAssertEqual(fromInstall.wtfDirectory?.lastPathComponent, "WTF")

        // 2. From flavor folder directly
        let fromFlavor = try AddonSync.SourceLayout.resolve(picked: root.appending(path: "_retail_"), flavor: .retail)
        XCTAssertEqual(fromFlavor.addonsDirectory?.lastPathComponent, "AddOns")
        XCTAssertEqual(fromFlavor.wtfDirectory?.lastPathComponent, "WTF")

        // 3. Flavor mismatch refused (picking `_retail_` while Classic Era is selected)
        XCTAssertThrowsError(try AddonSync.SourceLayout.resolve(picked: root.appending(path: "_retail_"), flavor: .classicEra)) { error in
            XCTAssertEqual(error as? AddonSync.SyncError, .flavorMismatch(found: Flavor.retail.name, selected: Flavor.classicEra.name))
        }
        // Snapshot folder for `_forever_` refused when Retail is selected
        let foreverSnap = root.appending(path: "SavedVariables-forever-20261208-120000", directoryHint: .isDirectory)
        try writeFile(foreverSnap, "Foo.lua", "FooDB = {}\n", date: t)
        XCTAssertThrowsError(try AddonSync.SourceLayout.resolve(picked: foreverSnap, flavor: .retail)) { error in
            XCTAssertEqual(error as? AddonSync.SyncError, .flavorMismatch(found: Flavor.forever.name, selected: Flavor.retail.name))
        }

        // 4. Direct `WTF/Account/100#1/SavedVariables` folder infers account `100#1` for a fresh device!
        let svFolder = root.appending(path: "_retail_/WTF/Account/100#1/SavedVariables")
        let fromSV = try AddonSync.SourceLayout.resolve(picked: svFolder, flavor: .retail)
        XCTAssertNil(fromSV.addonsDirectory)
        XCTAssertEqual(fromSV.directSavedVariablesDirectory?.lastPathComponent, "SavedVariables")
        XCTAssertEqual(fromSV.inferredSourceAccount, "100#1")
        let planFromSV = try AddonSync.planMacToDevice(
            flavor: .retail, sourceRoot: svFolder, includeAddons: false, includeSavedVariables: true,
            keepDestinationUIScale: false, deviceFiles: [:])
        XCTAssertEqual(planFromSV.resolvedTargetAccount, "100#1")

        // 5. Picking a single addon folder (`Details/` containing `.toc` + `.lua`) is NEVER misclassified as SavedVariables!
        let singleAddon = try makeTempDir("sp-single-addon")
        try writeFile(singleAddon, "Details.toc", "## Title: Details\n", date: t)
        try writeFile(singleAddon, "Details.lua", "local addon = {}\n", date: t)
        let singleLayout = try AddonSync.SourceLayout.resolve(picked: singleAddon, flavor: .retail)
        XCTAssertNil(singleLayout.directSavedVariablesDirectory, "a single addon folder with a .toc must not be treated as SavedVariables")
        XCTAssertNil(singleLayout.addonsDirectory)
    }

    // MARK: - EllesmereUI.lua Byte-Oriented Lua 5.1 Preservation Round-Trips

    /// Preserves both `ppUIScale` and `ppUIScaleAuto` from destination while handling Unicode combining marks
    /// immediately after quotes, assignments inside uncalled functions / `if` / `for` blocks / `local`s,
    /// dotted properties, comments, nested tables, and idempotent round-trips.
    func testPreserveEllesmereUIScaleHandlesUnicodeCombiningMarksBlocksCommentsAndIdempotency() {
        let source = """
        -- Header comment mentioning ["ppUIScale"] = 9.99
        local function decoy()
        \tEllesmereUIDB = {
        \t\t["ppUIScale"] = 8.88,
        \t}
        end
        if false then
        \tEllesmereUIDB = { ["ppUIScale"] = 7.77 }
        end
        for i = 1, 1 do
        \tEllesmereUIDB = { ["ppUIScale"] = 6.66 }
        end
        local EllesmereUIDB = { ["ppUIScale"] = 5.55 }
        Other.EllesmereUIDB = {
        \t["ppUIScale"] = 2.0,
        }
        EllesmereUI_Other = {
        \t["combining"] = "\u{0301}accented string with \\"quotes\\" and {braces}",
        \t["ppUIScale"] = 1.0,
        }
        EllesmereUIDB = {
        \t["profileKeys"] = {
        \t\t["Hero - Realm"] = "Default",
        \t},
        \t["accent"] = "\u{0301}combining mark right after opening quote",
        \t["ppUIScale"] = 0.5333333333333333,
        \t["ppUIScaleAuto"] = true,
        \t["profiles"] = {
        \t\t["Default"] = {
        \t\t\t["ppUIScale"] = 0.99,
        \t\t\t["note"] = "literal [\\"ppUIScale\\"] = 0.11 { }",
        \t\t\t["block"] = [[-- not a comment
        \t\t\t["ppUIScale"] = 0.22
        \t\t\t]],
        \t\t\t--[[ block comment ["ppUIScale"] = 0.33 ]]
        \t\t\t["barScale"] = 1.25,
        \t\t},
        \t},
        }
        """

        let destination = """
        local function decoyDest()
        \tEllesmereUIDB = { ["ppUIScale"] = 0.99 }
        end
        EllesmereUIDB = {
        \t["accent"] = "\u{0301}dest combining",
        \t["ppUIScale"] = 0.7111111111111111,
        \t["ppUIScaleAuto"] = false,
        \t["profiles"] = {
        \t\t["Default"] = {
        \t\t\t["barScale"] = 0.8,
        \t\t},
        \t},
        }
        """

        let merged = AddonSync.preserveEllesmereUIScale(source: source, destination: destination)
        XCTAssertEqual(merged.status, .preserved)
        XCTAssertTrue(merged.didModify)
        XCTAssertEqual(merged.preservedKeys, ["ppUIScale", "ppUIScaleAuto"])
        XCTAssertTrue(merged.text.contains("\t[\"ppUIScale\"] = 0.7111111111111111,\n"))
        XCTAssertTrue(merged.text.contains("\t[\"ppUIScaleAuto\"] = false,\n"))
        XCTAssertTrue(merged.text.contains("\t\t\t[\"barScale\"] = 1.25,\n"))
        // Decoys, dotted table, nested table, comments, and strings untouched.
        XCTAssertTrue(merged.text.contains("\t\t[\"ppUIScale\"] = 8.88,\n"))
        XCTAssertTrue(merged.text.contains("Other.EllesmereUIDB = {\n\t[\"ppUIScale\"] = 2.0,\n}"))
        XCTAssertTrue(merged.text.contains("\t\t\t[\"ppUIScale\"] = 0.99,\n"))
        XCTAssertTrue(merged.text.contains("-- Header comment mentioning [\"ppUIScale\"] = 9.99"))

        // Idempotent second round-trip.
        let second = AddonSync.preserveEllesmereUIScale(source: merged.text, destination: destination)
        XCTAssertEqual(second.status, .preserved)
        XCTAssertFalse(second.didModify)
        XCTAssertEqual(second.text, merged.text)
    }

    /// Inserts missing keys (including CRLF, single-line tables, empty tables with BOM, duplicate keys with
    /// partner removal on the same line), leaves source unchanged when destination has neither key, and
    /// flags unparseable / non-scalar files rather than silently overwriting UI scale.
    func testPreserveEllesmereUIScaleEdgeFormsAndUnparseableRefusal() {
        let destBoth = "EllesmereUIDB = {\n\t['ppUIScale'] = 0.64,\n\tppUIScaleAuto = false,\n}\n"

        // 1. Source lacks both keys AND lacks a trailing comma; CRLF line endings.
        let sourceNoKeys = "EllesmereUIDB = {\r\n\t[\"bar\"] = 1\r\n}\r\n"
        let inserted = AddonSync.preserveEllesmereUIScale(source: sourceNoKeys, destination: destBoth)
        XCTAssertEqual(inserted.status, .preserved)
        XCTAssertEqual(
            inserted.text,
            "EllesmereUIDB = {\r\n\t[\"bar\"] = 1,\r\n\t[\"ppUIScale\"] = 0.64,\r\n\t[\"ppUIScaleAuto\"] = false,\r\n}\r\n")

        // 2. Single-line CRLF table insertion.
        let singleLineCRLF = "EllesmereUIDB = { [\"bar\"] = 1 }\r\n"
        let singleInserted = AddonSync.preserveEllesmereUIScale(source: singleLineCRLF, destination: destBoth)
        XCTAssertEqual(singleInserted.status, .preserved)
        XCTAssertTrue(singleInserted.text.contains("[\"bar\"] = 1,"))
        XCTAssertTrue(singleInserted.text.contains("[\"ppUIScale\"] = 0.64,\r\n"))
        XCTAssertTrue(singleInserted.text.contains("[\"ppUIScaleAuto\"] = false,\r\n"))

        // 3. Empty table `EllesmereUIDB = {}` with UTF-8 BOM.
        let emptySource = "\u{FEFF}EllesmereUIDB = {}\n"
        let fromEmpty = AddonSync.preserveEllesmereUIScale(source: emptySource, destination: destBoth)
        XCTAssertEqual(fromEmpty.status, .preserved)
        XCTAssertTrue(fromEmpty.text.hasPrefix("\u{FEFF}EllesmereUIDB = {"))
        XCTAssertTrue(fromEmpty.text.contains("[\"ppUIScale\"] = 0.64,"))
        XCTAssertTrue(fromEmpty.text.contains("[\"ppUIScaleAuto\"] = false,"))

        // 4. Duplicate `ppUIScale` keys + partner `ppUIScaleAuto` removed on the SAME line.
        let dupSameLine = "EllesmereUIDB = { [\"ppUIScale\"] = 0.50, [\"ppUIScaleAuto\"] = true, [\"ppUIScale\"] = 0.53 }\n"
        let destScaleOnly = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.71,\n}\n"
        let deduped = AddonSync.preserveEllesmereUIScale(source: dupSameLine, destination: destScaleOnly)
        XCTAssertEqual(deduped.status, .preserved)
        XCTAssertEqual(deduped.preservedKeys, ["ppUIScale"])
        XCTAssertTrue(deduped.text.contains("[\"ppUIScale\"] = 0.71"))
        XCTAssertFalse(deduped.text.contains("0.50"))
        XCTAssertFalse(deduped.text.contains("ppUIScaleAuto"))

        // 5. Destination has NEITHER key -> `.noDestinationScale`, source untouched.
        let srcBoth = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.53,\n\t[\"ppUIScaleAuto\"] = true,\n}\n"
        let destNeither = "EllesmereUIDB = {\n\t[\"profiles\"] = {},\n}\n"
        let untouched = AddonSync.preserveEllesmereUIScale(source: srcBoth, destination: destNeither)
        XCTAssertEqual(untouched.status, .noDestinationScale)
        XCTAssertFalse(untouched.didModify)
        XCTAssertEqual(untouched.text, srcBoth)

        // 6. Reset destination (`EllesmereUIDB = nil` or empty file) -> `.noDestinationScale` (no scale to keep).
        let destResetNil = AddonSync.preserveEllesmereUIScale(source: srcBoth, destination: "EllesmereUIDB = nil\n")
        XCTAssertEqual(destResetNil.status, .noDestinationScale)
        XCTAssertFalse(destResetNil.didModify)
        XCTAssertEqual(destResetNil.text, srcBoth)

        let destEmpty = AddonSync.preserveEllesmereUIScale(source: srcBoth, destination: "-- blank\n")
        XCTAssertEqual(destEmpty.status, .noDestinationScale)
        XCTAssertFalse(destEmpty.didModify)

        // 7. Malformed Lua, function-only decoy, non-table assignment, computed keys, missing separators,
        //    and non-scalar expressions MUST return `.unparseable`!
        let malformed = AddonSync.preserveEllesmereUIScale(source: srcBoth, destination: "EllesmereUIDB = { \"unterminated\n}")
        guard case .unparseable = malformed.status else { return XCTFail("expected unparseable for malformed Lua") }

        let decoyOnly = AddonSync.preserveEllesmereUIScale(source: srcBoth, destination: "local function f() EllesmereUIDB = { ppUIScale = 0.7 } end")
        guard case .unparseable = decoyOnly.status else { return XCTFail("expected unparseable for function-only decoy") }

        let nonTableDest = AddonSync.preserveEllesmereUIScale(source: srcBoth, destination: "EllesmereUIDB = getDB()\n")
        guard case .unparseable = nonTableDest.status else { return XCTFail("expected unparseable for non-table EllesmereUIDB assignment") }

        let nonScalar = AddonSync.preserveEllesmereUIScale(source: srcBoth, destination: "EllesmereUIDB = { ppUIScale = getScale() }")
        guard case .unparseable = nonScalar.status else { return XCTFail("expected unparseable for non-scalar value") }

        let computedKey = AddonSync.preserveEllesmereUIScale(source: srcBoth, destination: "EllesmereUIDB = { [\"ppUI\" .. \"Scale\"] = 0.71 }\n")
        guard case .unparseable = computedKey.status else { return XCTFail("expected unparseable for computed bracketed key") }

        let missingCommaInSource = AddonSync.preserveEllesmereUIScale(
            source: "EllesmereUIDB = { [\"ppUIScale\"] = 0.53 [\"bar\"] = 1 }\n",
            destination: destBoth)
        guard case .unparseable = missingCommaInSource.status else { return XCTFail("expected unparseable for missing separator in incoming table") }

        let missingCommaAfterTable = AddonSync.preserveEllesmereUIScale(
            source: "EllesmereUIDB = { [\"a\"] = {} [\"ppUIScale\"] = 0.53 }\n",
            destination: destBoth)
        guard case .unparseable = missingCommaAfterTable.status else { return XCTFail("expected unparseable for missing separator after nested table") }

        let invalidNum = AddonSync.preserveEllesmereUIScale(source: srcBoth, destination: "EllesmereUIDB = { ppUIScale = 123abc }\n")
        guard case .unparseable = invalidNum.status else { return XCTFail("expected unparseable for invalid Lua number") }

        let unaryPlus = AddonSync.preserveEllesmereUIScale(source: srcBoth, destination: "EllesmereUIDB = { ppUIScale = +0.7 }\n")
        guard case .unparseable = unaryPlus.status else { return XCTFail("expected unparseable for Lua 5.1 invalid unary plus") }
    }

    // MARK: - Descriptor-Anchored Symlink, Ancestor, Special-File, & Retry-Safety Refusal

    /// Refuses symbolic links at every level (including ancestors of the chosen folder, top-level addons,
    /// nested addon files, SavedVariables files, account directories), refuses FIFOs, and rejects unsafe paths.
    func testSymlinkAncestorSpecialFileAndUnsafePathRefusal() throws {
        let outside = try makeTempDir("sp-outside")
        let secret = try writeFile(outside, "secret.txt", "do-not-copy")
        let secretDir = outside.appending(path: "secret-dir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
        try writeFile(secretDir, "Interface/AddOns/Good/a.lua", "secret")

        let fm = FileManager.default

        // 1. Symlinked ANCESTOR of the chosen source folder (real leaf inside symlinked parent!).
        let ancestorHolder = try makeTempDir("sp-ancestor-holder")
        let realChild = secretDir.appending(path: "Interface", directoryHint: .isDirectory)
        let linkedParent = ancestorHolder.appending(path: "linked-parent")
        try fm.createSymbolicLink(at: linkedParent, withDestinationURL: secretDir)
        let throughSymlinkAncestor = linkedParent.appending(path: realChild.lastPathComponent, directoryHint: .isDirectory)
        XCTAssertThrowsError(try AddonSync.SourceLayout.resolve(picked: throughSymlinkAncestor, flavor: .retail)) { error in
            guard case AddonSync.SyncError.symlinkRefused = error else {
                return XCTFail("expected symlinkRefused for symlinked ancestor, got \(error)")
            }
        }

        // 2. Symlinked source root leaf.
        XCTAssertThrowsError(try AddonSync.SourceLayout.resolve(picked: linkedParent, flavor: .retail)) { error in
            guard case AddonSync.SyncError.symlinkRefused = error else {
                return XCTFail("expected symlinkRefused, got \(error)")
            }
        }

        // 3. Symlinked top-level addon folder.
        let dir2 = try makeTempDir("sp-link-addon-dir")
        let addons2 = dir2.appending(path: "Interface/AddOns", directoryHint: .isDirectory)
        try fm.createDirectory(at: addons2, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: addons2.appending(path: "EvilAddon"), withDestinationURL: secretDir)
        XCTAssertThrowsError(try AddonSync.scanAddons(in: addons2)) { error in
            guard case AddonSync.SyncError.symlinkRefused = error else {
                return XCTFail("expected symlinkRefused, got \(error)")
            }
        }

        // 4. Symlinked nested file inside an addon folder.
        let dir3 = try makeTempDir("sp-link-addon-file")
        let addonSub = dir3.appending(path: "Interface/AddOns/GoodAddon/sub", directoryHint: .isDirectory)
        try fm.createDirectory(at: addonSub, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: addonSub.appending(path: "leak.lua"), withDestinationURL: secret)
        XCTAssertThrowsError(try AddonSync.planMacToDevice(
            flavor: .retail, sourceRoot: dir3, includeAddons: true, includeSavedVariables: false,
            keepDestinationUIScale: false, deviceFiles: [:])) { error in
            guard case AddonSync.SyncError.symlinkRefused = error else {
                return XCTFail("expected symlinkRefused, got \(error)")
            }
        }

        // 5. Symlinked `.lua` file inside SavedVariables (never leaks account ID).
        let dir4 = try makeTempDir("sp-link-sv-file")
        let sv4 = dir4.appending(path: "WTF/Account/PRIVATE_ACCT#9/SavedVariables", directoryHint: .isDirectory)
        try fm.createDirectory(at: sv4, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: sv4.appending(path: "Leak.lua"), withDestinationURL: secret)
        XCTAssertThrowsError(try AddonSync.planMacToDevice(
            flavor: .retail, sourceRoot: dir4, includeAddons: false, includeSavedVariables: true,
            keepDestinationUIScale: false, deviceFiles: [:])) { error in
            guard case AddonSync.SyncError.symlinkRefused = error else {
                return XCTFail("expected symlinkRefused, got \(error)")
            }
            XCTAssertFalse(error.localizedDescription.contains("PRIVATE_ACCT#9"), error.localizedDescription)
        }

        // 6. Symlinked account directory inside WTF/Account/ (never leaks account ID).
        let dir5 = try makeTempDir("sp-link-acct-dir")
        let acctParent = dir5.appending(path: "WTF/Account", directoryHint: .isDirectory)
        try fm.createDirectory(at: acctParent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: acctParent.appending(path: "SECRET_ACCT#7"), withDestinationURL: secretDir)
        XCTAssertThrowsError(try AddonSync.localAccounts(in: dir5.appending(path: "WTF"))) { error in
            guard case AddonSync.SyncError.symlinkRefused = error else {
                return XCTFail("expected symlinkRefused, got \(error)")
            }
            XCTAssertFalse(error.localizedDescription.contains("SECRET_ACCT#7"), error.localizedDescription)
        }

        // 7. Special file (FIFO) inside an addon folder is refused cleanly instead of hanging.
        let dir6 = try makeTempDir("sp-fifo")
        let fifoAddon = dir6.appending(path: "Interface/AddOns/FifoAddon", directoryHint: .isDirectory)
        try fm.createDirectory(at: fifoAddon, withIntermediateDirectories: true)
        XCTAssertEqual(mkfifo(fifoAddon.appending(path: "pipe.lua").path, 0o600), 0)
        XCTAssertThrowsError(try AddonSync.scanAddons(in: dir6.appending(path: "Interface/AddOns"))) { error in
            guard case AddonSync.SyncError.unsupportedFileType = error else {
                return XCTFail("expected unsupportedFileType, got \(error)")
            }
        }

        // 8. Unsafe device paths (`..`, absolute, backslash).
        for unsafe in ["../etc/passwd", "/etc/passwd", "Documents/_retail_/WTF\\evil.lua", "Documents/_retail_/../secret"] {
            XCTAssertThrowsError(try AddonSync.validateSafeRelativePath(unsafe), unsafe) { error in
                guard case AddonSync.SyncError.unsafeDevicePath = error else {
                    return XCTFail("expected unsafeDevicePath for \(unsafe), got \(error)")
                }
            }
        }
    }

    /// Verifies post-plan subdirectory symlink swap refusal, post-await `EllesmereUI.lua` symlink swap refusal,
    /// immutable private staging during `copyFile` retries, and symlinked backup-ancestor refusal.
    func testDescriptorAnchoredStagingDefeatsPostPlanSwapsAndRetryRaces() async throws {
        let outside = try makeTempDir("sp-outside-async")
        let secret = try writeFile(outside, "secret.txt", "TOP-SECRET")
        let outsideSub = outside.appending(path: "sub", directoryHint: .isDirectory)
        try writeFile(outsideSub, "main.lua", "TOP-SECRET")
        let fm = FileManager.default
        let t = Date(timeIntervalSince1970: 1_800_000_000)

        // 1. Subdirectory swapped for a symlink AFTER planning -> refused before opening file!
        let srcDir1 = try makeTempDir("sp-subdir-swap")
        try writeFile(srcDir1, "Interface/AddOns/MyAddon/sub/main.lua", "clean", date: t)
        let plan1 = try AddonSync.planMacToDevice(
            flavor: .retail, sourceRoot: srcDir1, includeAddons: true, includeSavedVariables: false,
            keepDestinationUIScale: false, deviceFiles: [:])
        let subDir = srcDir1.appending(path: "Interface/AddOns/MyAddon/sub")
        try fm.removeItem(at: subDir)
        try fm.createSymbolicLink(at: subDir, withDestinationURL: outsideSub)

        do {
            _ = try await AddonSync.executePush(
                plan: plan1,
                fetchFile: { _, _, _ in XCTFail("should not fetch") },
                copyFile: { _, _, _ in XCTFail("must not copy through symlinked subdirectory") })
            XCTFail("expected symlinkRefused")
        } catch AddonSync.SyncError.symlinkRefused {
            // Expected
        }

        // 2. Source `EllesmereUI.lua` swapped for a symlink DURING awaited `fetchFile` -> refused!
        let srcDir2 = try makeTempDir("sp-await-swap")
        let svFile = try writeFile(srcDir2, "WTF/Account/1#1/SavedVariables/EllesmereUI.lua",
                                   "EllesmereUIDB = { ppUIScale = 0.5 }\n", date: t.addingTimeInterval(10))
        let plan2 = try AddonSync.planMacToDevice(
            flavor: .retail, sourceRoot: srcDir2, includeAddons: false, includeSavedVariables: true,
            keepDestinationUIScale: true,
            deviceFiles: ["_retail_/WTF/Account/1#1/SavedVariables/EllesmereUI.lua": (40, t)])
        do {
            _ = try await AddonSync.executePush(
                plan: plan2,
                fetchFile: { _, dest, _ in
                    try Data("EllesmereUIDB = { ppUIScale = 0.7 }\n".utf8).write(to: dest)
                    // Swap source while fetchFile was awaited!
                    try fm.removeItem(at: svFile)
                    try fm.createSymbolicLink(at: svFile, withDestinationURL: secret)
                },
                copyFile: { _, _, _ in XCTFail("must not copy swapped EllesmereUI.lua") })
            XCTFail("expected symlinkRefused")
        } catch AddonSync.SyncError.symlinkRefused {
            // Expected
        }

        // 3. `copyFile` receives a private staged copy (NOT original `item.source`), so swapping the
        //    original source to a symlink during a `devicectl` retry never leaks the symlink target!
        let srcDir3 = try makeTempDir("sp-retry-safe")
        let origFile = try writeFile(srcDir3, "Interface/AddOns/Pack/data.lua", "ORIGINAL-SAFE", date: t)
        let plan3 = try AddonSync.planMacToDevice(
            flavor: .retail, sourceRoot: srcDir3, includeAddons: true, includeSavedVariables: false,
            keepDestinationUIScale: false, deviceFiles: [:])
        var seenOnRetry: String?
        _ = try await AddonSync.executePush(
            plan: plan3,
            fetchFile: { _, _, _ in },
            copyFile: { uploadURL, _, _ in
                XCTAssertNotEqual(uploadURL.standardizedFileURL.path, origFile.standardizedFileURL.path,
                                  "executePush must pass a private staged file, not the mutable original path")
                // Mutate original path to a symlink mid-transfer, then re-read uploadURL (simulating a retry).
                try fm.removeItem(at: origFile)
                try fm.createSymbolicLink(at: origFile, withDestinationURL: secret)
                seenOnRetry = try String(contentsOf: uploadURL, encoding: .utf8)
            })
        XCTAssertEqual(seenOnRetry, "ORIGINAL-SAFE")

        // 4. Symlinked ancestor of backupParent on Device → Mac snapshot pull -> refused without creating dirs.
        let linkParent = try makeTempDir("sp-link-backup-anc")
        let linkedAnc = linkParent.appending(path: "linked-anc")
        try fm.createSymbolicLink(at: linkedAnc, withDestinationURL: outside)
        do {
            _ = try await AddonSync.executePullSnapshot(
                flavor: .retail, sourceDeviceName: "iPhone",
                backupParent: linkedAnc.appending(path: "nested-backups"), timestamp: t,
                deviceFiles: ["_retail_/WTF/Account/111#1/SavedVariables/Foo.lua": (10, t)],
                fetchFile: { _, _, _ in XCTFail("must not fetch into symlinked backup ancestor") })
            XCTFail("expected symlinkRefused")
        } catch AddonSync.SyncError.symlinkRefused {
            // Expected
        }
    }

    // MARK: - End-to-End Push, Atomic Snapshots, Same-Second Uniqueness, & Cross-Device Mirror

    /// End-to-end Mac → Device push preserves destination `EllesmereUIDB.ppUIScale` / `ppUIScaleAuto`,
    /// checks same-length edits even within 1 s, bumps mtime past destination, skips redundant upload when
    /// merged bytes match, and refuses to overwrite when scale preservation is on and Lua is unparseable.
    func testExecutePushEllesmereScaleSameSecondSafeguardAndMergeFailureRefusal() async throws {
        let srcDir = try makeTempDir("sp-push-scale")
        let tDest = Date(timeIntervalSince1970: 1_800_000_000)

        // Exact same byte length AND same timestamp as destLua! Toggle ON MUST still inspect & merge it!
        let incomingLua = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.53,\n\t[\"ppUIScaleAuto\"] = true,\n\t[\"layout\"] = \"new\",\n}\n"
        let destLua = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.71,\n\t[\"ppUIScaleAuto\"] = false,\n\t[\"layout\"] = \"old\",\n}\n"
        // Make incoming and destination identical length & timestamp (< 1 s apart) for the safeguard test:
        let incomingSameLen = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.53,\n\t[\"ppUIScaleAuto\"] = true,\n\t[\"tag\"] = \"NEW!\",\n}\n"
        let destSameLen     = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.71,\n\t[\"ppUIScaleAuto\"] = true,\n\t[\"tag\"] = \"OLD!\",\n}\n"
        XCTAssertEqual(incomingSameLen.utf8.count, destSameLen.utf8.count)

        try writeFile(srcDir, "WTF/Account/MAC_ID#1/SavedVariables/EllesmereUI.lua", incomingSameLen, date: tDest)
        let planSameLen = try AddonSync.planMacToDevice(
            flavor: .forever, sourceRoot: srcDir, includeAddons: false, includeSavedVariables: true,
            keepDestinationUIScale: true,
            deviceFiles: ["_forever_/WTF/Account/IPAD_ID#2/SavedVariables/EllesmereUI.lua": (Int64(destSameLen.utf8.count), tDest)])
        XCTAssertEqual(planSameLen.copies.count, 1, "must still inspect EllesmereUI.lua even when size and mtime match")

        var uploadedSameLen: String?
        let resSameLen = try await AddonSync.executePush(
            plan: planSameLen,
            fetchFile: { _, dest, _ in try Data(destSameLen.utf8).write(to: dest) },
            copyFile: { src, _, _ in uploadedSameLen = try String(contentsOf: src, encoding: .utf8) })
        XCTAssertEqual(resSameLen.copiedFiles, 1)
        XCTAssertTrue(uploadedSameLen?.contains("[\"ppUIScale\"] = 0.71,") == true)
        XCTAssertTrue(uploadedSameLen?.contains("[\"tag\"] = \"NEW!\",") == true)

        // Now test standard merge + mtime bump + idempotent skip + toggle OFF + unparseable refusal.
        let tSrc = tDest.addingTimeInterval(300)
        try writeFile(srcDir, "WTF/Account/MAC_ID#1/SavedVariables/EllesmereUI.lua", incomingLua, date: tSrc)
        try writeFile(srcDir, "WTF/Account/MAC_ID#1/SavedVariables/Details.lua", "DetailsDB = { a = 1 }\n", date: tSrc)
        let deviceFiles: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Account/IPAD_ID#2/SavedVariables/EllesmereUI.lua": (Int64(destLua.utf8.count), tDest),
        ]

        let planOn = try AddonSync.planMacToDevice(
            flavor: .forever, sourceRoot: srcDir, includeAddons: false, includeSavedVariables: true,
            keepDestinationUIScale: true, deviceFiles: deviceFiles)
        var uploadedContents: [String: String] = [:]
        var uploadedDates: [String: Date] = [:]
        let resultOn = try await AddonSync.executePush(
            plan: planOn,
            fetchFile: { path, dest, _ in
                XCTAssertEqual(path, "Documents/_forever_/WTF/Account/IPAD_ID#2/SavedVariables/EllesmereUI.lua")
                try Data(destLua.utf8).write(to: dest)
            },
            copyFile: { src, dest, _ in
                uploadedContents[dest] = try String(contentsOf: src, encoding: .utf8)
                let attrs = try FileManager.default.attributesOfItem(atPath: src.path)
                uploadedDates[dest] = attrs[.modificationDate] as? Date
            })

        XCTAssertEqual(resultOn.copiedFiles, 2)
        XCTAssertEqual(resultOn.preservedEllesmereScaleKeys, ["ppUIScale", "ppUIScaleAuto"])
        let pushedEllesmere = try XCTUnwrap(uploadedContents["Documents/_forever_/WTF/Account/IPAD_ID#2/SavedVariables/EllesmereUI.lua"])
        XCTAssertTrue(pushedEllesmere.contains("[\"ppUIScale\"] = 0.71,"))
        XCTAssertTrue(pushedEllesmere.contains("[\"ppUIScaleAuto\"] = false,"))
        XCTAssertTrue(pushedEllesmere.contains("[\"layout\"] = \"new\","))
        let pushedDate = try XCTUnwrap(uploadedDates["Documents/_forever_/WTF/Account/IPAD_ID#2/SavedVariables/EllesmereUI.lua"])
        XCTAssertGreaterThanOrEqual(pushedDate.timeIntervalSince(tDest), 1.0)

        // Subsequent sync where destination already has merged bytes -> skips upload cleanly!
        let deviceAfter: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Account/IPAD_ID#2/SavedVariables/EllesmereUI.lua": (Int64(pushedEllesmere.utf8.count), pushedDate),
            "_forever_/WTF/Account/IPAD_ID#2/SavedVariables/Details.lua": (Int64("DetailsDB = { a = 1 }\n".utf8.count), tSrc),
        ]
        let planSecond = try AddonSync.planMacToDevice(
            flavor: .forever, sourceRoot: srcDir, includeAddons: false, includeSavedVariables: true,
            keepDestinationUIScale: true, deviceFiles: deviceAfter)
        let resultSecond = try await AddonSync.executePush(
            plan: planSecond,
            fetchFile: { _, dest, _ in try Data(pushedEllesmere.utf8).write(to: dest) },
            copyFile: { _, dest, _ in XCTFail("expected skip when merged bytes match destination, got \(dest)") })
        XCTAssertEqual(resultSecond.copiedFiles, 0)
        XCTAssertTrue(resultSecond.skippedMatchingEllesmereUI)

        // Unparseable destination EllesmereUI.lua with toggle ON -> fails BEFORE uploading ANY file (not even
        // alphabetically earlier AddOns or SavedVariables like AaaFirst.lua)!
        try writeFile(srcDir, "WTF/Account/MAC_ID#1/SavedVariables/AaaFirst.lua", "Aaa = 1\n", date: tSrc)
        let planWithEarlier = try AddonSync.planMacToDevice(
            flavor: .forever, sourceRoot: srcDir, includeAddons: false, includeSavedVariables: true,
            keepDestinationUIScale: true, deviceFiles: deviceFiles)
        var uploadedBeforeFailure: [String] = []
        do {
            _ = try await AddonSync.executePush(
                plan: planWithEarlier,
                fetchFile: { _, dest, _ in try Data([0xFF, 0xFE, 0x00]).write(to: dest) },
                copyFile: { _, dest, _ in uploadedBeforeFailure.append(dest) })
            XCTFail("expected PartialFailure wrapping uiScalePreservationFailed")
        } catch let failure as AddonSync.PartialFailure {
            XCTAssertTrue(uploadedBeforeFailure.isEmpty, "must fail EllesmereUI merge before uploading any file: \(uploadedBeforeFailure)")
            XCTAssertEqual(failure.completedFiles, 0)
            guard case AddonSync.SyncError.uiScalePreservationFailed = failure.underlying else {
                return XCTFail("expected uiScalePreservationFailed, got \(failure.underlying)")
            }
        }
        try FileManager.default.removeItem(at: srcDir.appending(path: "WTF/Account/MAC_ID#1/SavedVariables/AaaFirst.lua"))

        // Toggle OFF -> does NOT fetch destination EllesmereUI.lua and uploads incoming verbatim.
        let planOff = try AddonSync.planMacToDevice(
            flavor: .forever, sourceRoot: srcDir, includeAddons: false, includeSavedVariables: true,
            keepDestinationUIScale: false, deviceFiles: deviceFiles)
        var offUploaded: [String: String] = [:]
        let resultOff = try await AddonSync.executePush(
            plan: planOff,
            fetchFile: { _, _, _ in XCTFail("must not fetch destination EllesmereUI.lua when toggle is off") },
            copyFile: { src, dest, _ in offUploaded[dest] = try String(contentsOf: src, encoding: .utf8) })
        XCTAssertEqual(resultOff.copiedFiles, 2)
        XCTAssertEqual(offUploaded["Documents/_forever_/WTF/Account/IPAD_ID#2/SavedVariables/EllesmereUI.lua"], incomingLua)
    }

    /// Atomic snapshot pulls leave no stray `backupParent` on empty device, publish unique `-2` names on
    /// same-second pulls, and cross-device mirrors handle fresh target accounts, identical merged
    /// `EllesmereUI.lua` skips, and exact `.source` vs `.target` device attribution.
    func testAtomicSnapshotPullAndCrossDeviceMirror() async throws {
        let holder = try makeTempDir("sp-backups-holder")
        let missingParent = holder.appending(path: "NotCreatedYet", directoryHint: .isDirectory)
        let t1 = Date(timeIntervalSince1970: 1_800_000_000)
        let t2 = t1.addingTimeInterval(600)

        // 1. Empty device does NOT create missing `backupParent`!
        do {
            _ = try await AddonSync.executePullSnapshot(
                flavor: .forever, sourceDeviceName: "iPhone", backupParent: missingParent, timestamp: t2,
                deviceFiles: [:],
                fetchFile: { _, _, _ in XCTFail("must not fetch") })
            XCTFail("expected noSavedVariablesOnDevice")
        } catch AddonSync.SyncError.noSavedVariablesOnDevice {
            XCTAssertFalse(FileManager.default.fileExists(atPath: missingParent.path),
                           "backupParent must not be created when device has no SavedVariables")
        }

        let iphoneEllesmere = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.78,\n\t[\"ppUIScaleAuto\"] = false,\n\t[\"theme\"] = \"dark\",\n}\n"
        let ipadEllesmere = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.62,\n\t[\"ppUIScaleAuto\"] = true,\n\t[\"theme\"] = \"light\",\n}\n"
        let unchangedSV = "BigDB = { 1, 2, 3 }\n"
        let changedSV = "PlaterDB = { v = 2 }\n"

        let iphoneFiles: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Config.wtf": (20, t2),
            "_forever_/WTF/Account/IPHONE_ACCT#1/SavedVariables/EllesmereUI.lua": (Int64(iphoneEllesmere.utf8.count), t2),
            "_forever_/WTF/Account/IPHONE_ACCT#1/SavedVariables/EllesmereUI.lua.bak": (99, t2),
            "_forever_/WTF/Account/IPHONE_ACCT#1/SavedVariables/BigDB.lua": (Int64(unchangedSV.utf8.count), t1),
            "_forever_/WTF/Account/IPHONE_ACCT#1/SavedVariables/Plater.lua": (Int64(changedSV.utf8.count), t2),
        ]
        let iphonePayload: [String: String] = [
            "Documents/_forever_/WTF/Account/IPHONE_ACCT#1/SavedVariables/EllesmereUI.lua": iphoneEllesmere,
            "Documents/_forever_/WTF/Account/IPHONE_ACCT#1/SavedVariables/BigDB.lua": unchangedSV,
            "Documents/_forever_/WTF/Account/IPHONE_ACCT#1/SavedVariables/Plater.lua": changedSV,
        ]

        // 2. Two same-second snapshot pulls produce distinct directories (`...` and `...-2`) without mixing!
        let snap1 = try await AddonSync.executePullSnapshot(
            flavor: .forever, sourceDeviceName: "iPhone", backupParent: missingParent, timestamp: t2,
            deviceFiles: iphoneFiles,
            fetchFile: { path, dest, _ in
                let content = try XCTUnwrap(iphonePayload[path])
                try Data(content.utf8).write(to: dest)
            })
        let snap2 = try await AddonSync.executePullSnapshot(
            flavor: .forever, sourceDeviceName: "iPhone", backupParent: missingParent, timestamp: t2,
            deviceFiles: iphoneFiles,
            fetchFile: { path, dest, _ in
                let content = try XCTUnwrap(iphonePayload[path])
                try Data(content.utf8).write(to: dest)
            })
        XCTAssertEqual(snap1.pulledFiles, 3)
        XCTAssertNotEqual(snap1.snapshotDirectory, snap2.snapshotDirectory)
        XCTAssertTrue(snap2.snapshotDirectory.lastPathComponent.hasSuffix("-2"))
        XCTAssertFalse(snap1.snapshotDirectory.path.contains("IPHONE_ACCT#1"))
        let savedNames = try FileManager.default.contentsOfDirectory(atPath: snap1.snapshotDirectory.path).sorted()
        XCTAssertEqual(savedNames, ["BigDB.lua", "EllesmereUI.lua", "Plater.lua"])

        // 3. Cross-device mirror (iPhone -> iPad with Keep destination UI scale ON)
        let ipadFiles: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Account/IPAD_ACCT#9/SavedVariables/EllesmereUI.lua": (Int64(ipadEllesmere.utf8.count), t1),
            "_forever_/WTF/Account/IPAD_ACCT#9/SavedVariables/BigDB.lua": (Int64(unchangedSV.utf8.count), t1),
        ]
        var mirroredToIPad: [String: String] = [:]
        let mirror = try await AddonSync.executeCrossDeviceMirror(
            flavor: .forever, sourceDeviceName: "iPhone", keepDestinationUIScale: true,
            sourceDeviceFiles: iphoneFiles, targetDeviceFiles: ipadFiles,
            fetchFromSource: { path, dest, _ in try Data(XCTUnwrap(iphonePayload[path]).utf8).write(to: dest) },
            fetchFromTarget: { _, dest, _ in try Data(ipadEllesmere.utf8).write(to: dest) },
            copyToTarget: { src, dest, _ in mirroredToIPad[dest] = try String(contentsOf: src, encoding: .utf8) })
        XCTAssertEqual(mirror.copiedFiles, 2)
        XCTAssertEqual(mirror.skippedUnchangedFiles, 1)
        let mirroredEllesmere = try XCTUnwrap(mirroredToIPad["Documents/_forever_/WTF/Account/IPAD_ACCT#9/SavedVariables/EllesmereUI.lua"])
        XCTAssertTrue(mirroredEllesmere.contains("[\"ppUIScale\"] = 0.62,"))
        XCTAssertTrue(mirroredEllesmere.contains("[\"ppUIScaleAuto\"] = true,"))
        XCTAssertTrue(mirroredEllesmere.contains("[\"theme\"] = \"dark\","))

        // 4. Mirror when target already holds merged EllesmereUI.lua -> skips redundant upload!
        let ipadAlreadyMerged: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Account/IPAD_ACCT#9/SavedVariables/EllesmereUI.lua": (Int64(mirroredEllesmere.utf8.count), t2),
            "_forever_/WTF/Account/IPAD_ACCT#9/SavedVariables/BigDB.lua": (Int64(unchangedSV.utf8.count), t1),
            "_forever_/WTF/Account/IPAD_ACCT#9/SavedVariables/Plater.lua": (Int64(changedSV.utf8.count), t2),
        ]
        let mirrorSkip = try await AddonSync.executeCrossDeviceMirror(
            flavor: .forever, sourceDeviceName: "iPhone", keepDestinationUIScale: true,
            sourceDeviceFiles: iphoneFiles, targetDeviceFiles: ipadAlreadyMerged,
            fetchFromSource: { path, dest, _ in try Data(XCTUnwrap(iphonePayload[path]).utf8).write(to: dest) },
            fetchFromTarget: { _, dest, _ in try Data(mirroredEllesmere.utf8).write(to: dest) },
            copyToTarget: { _, dest, _ in XCTFail("expected identical merged EllesmereUI.lua to skip, got \(dest)") })
        XCTAssertEqual(mirrorSkip.copiedFiles, 0)
        XCTAssertTrue(mirrorSkip.skippedMatchingEllesmereUI)

        // 5. Mirror to a fresh target device with NO account folder yet -> falls back to source account name!
        let freshPlan = try AddonSync.planCrossDeviceMirror(
            flavor: .forever, sourceDeviceName: "iPhone", keepDestinationUIScale: true,
            sourceDeviceFiles: iphoneFiles, targetDeviceFiles: [:])
        XCTAssertEqual(freshPlan.targetAccount, "IPHONE_ACCT#1")
        XCTAssertEqual(freshPlan.items.count, 3)

        // 6. Exact `.source` vs `.target` device attribution even when both devices are iPads!
        do {
            _ = try await AddonSync.executeCrossDeviceMirror(
                plan: freshPlan,
                fetchFromSource: { _, _, _ in throw Device.AppMissing(noun: "iPad") },
                fetchFromTarget: { _, _, _ in },
                copyToTarget: { _, _, _ in })
            XCTFail("expected PartialFailure")
        } catch let failure as AddonSync.PartialFailure {
            XCTAssertEqual(failure.failedSide, .source)
        }
        do {
            _ = try await AddonSync.executeCrossDeviceMirror(
                plan: freshPlan,
                fetchFromSource: { path, dest, _ in try Data(XCTUnwrap(iphonePayload[path]).utf8).write(to: dest) },
                fetchFromTarget: { _, _, _ in },
                copyToTarget: { _, _, _ in throw Device.AppMissing(noun: "iPad") })
            XCTFail("expected PartialFailure")
        } catch let failure as AddonSync.PartialFailure {
            XCTAssertEqual(failure.failedSide, .target)
        }
    }

    // MARK: - Running Client Wait Logic

    /// Verifies `waitUntilClientStopped` returns immediately when stopped, polls without `SIGKILL` until
    /// the client exits, fails loudly when `clientPID()` fails, and propagates cancellation unwrapped.
    func testWaitUntilClientStoppedBehavior() async throws {
        // 1. Already stopped -> returns false immediately, never calls onWaiting.
        let didWaitStopped = try await AddonSync.waitUntilClientStopped(
            deviceName: "iPad",
            pollInterval: .zero,
            clientPID: { nil },
            onWaiting: { _ in XCTFail("must not wait when client isn't running") },
            sleep: { _ in XCTFail("must not sleep when client isn't running") })
        XCTAssertFalse(didWaitStopped)

        // 2. Running for two polls, then closes -> notifies once (awaited before sleep) and returns true.
        var polls = 0
        let notified = Locked<[Int]>([])
        let didWaitRunning = try await AddonSync.waitUntilClientStopped(
            deviceName: "iPad",
            pollInterval: .zero,
            clientPID: {
                polls += 1
                return polls <= 2 ? 4242 : nil
            },
            onWaiting: { pid in notified.withLock { $0.append(pid) } },
            sleep: { _ in })
        XCTAssertTrue(didWaitRunning)
        XCTAssertEqual(polls, 3)
        XCTAssertEqual(notified.value, [4242])

        // 3. Missing `runningProcesses` key in devicectl JSON -> throws ProcessListingUnavailable (never empty []).
        XCTAssertThrowsError(try Device.parseRunningProcesses(from: [:])) { err in
            XCTAssertTrue(err is Device.ProcessListingUnavailable)
        }
        XCTAssertThrowsError(try Device.parseRunningProcesses(from: ["runningProcesses": "not-an-array"])) { err in
            XCTAssertTrue(err is Device.ProcessListingUnavailable)
        }
        XCTAssertEqual(try Device.parseRunningProcesses(from: ["runningProcesses": []]).count, 0)

        // 3. Failed PID lookup -> fails loudly (never silently treats error as stopped!).
        do {
            try await AddonSync.waitUntilClientStopped(
                deviceName: "iPad",
                pollInterval: .zero,
                clientPID: { throw Failure("process list failed") },
                sleep: { _ in })
            XCTFail("expected clientProcessCheckFailed")
        } catch let AddonSync.SyncError.clientProcessCheckFailed(deviceName, _) {
            XCTAssertEqual(deviceName, "iPad")
        }

        // 4. Cancellation while waiting -> throws CancellationError unwrapped.
        let waiting = expectation(description: "entered wait state")
        let task = Task {
            try await AddonSync.waitUntilClientStopped(
                deviceName: "iPad",
                pollInterval: .seconds(30),
                clientPID: { 999 },
                onWaiting: { _ in waiting.fulfill() })
        }
        await fulfillment(of: [waiting], timeout: 5)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
    }

    // MARK: - Real Mid-Transfer Cancellation (Push, Snapshot Pull, & Mirror)

    /// Cancelling mid-transfer inside `executePush`, `executePullSnapshot` (after 1st completed fetch),
    /// and `executeCrossDeviceMirror` rethrows `CancellationError` unwrapped, stops remaining files, and
    /// leaves ZERO partial snapshot folder or staging directory behind!
    func testMidTransferCancellationAcrossPushSnapshotPullAndMirror() async throws {
        let t = Date(timeIntervalSince1970: 1_800_000_000)

        // 1. Mid-transfer cancellation during Push
        let srcDir = try makeTempDir("sp-cancel-push")
        try writeFile(srcDir, "Interface/AddOns/Pack/a.lua", "1", date: t)
        try writeFile(srcDir, "Interface/AddOns/Pack/b.lua", "2", date: t)
        try writeFile(srcDir, "Interface/AddOns/Pack/c.lua", "3", date: t)
        let pushPlan = try AddonSync.planMacToDevice(
            flavor: .classicEra, sourceRoot: srcDir, includeAddons: true, includeSavedVariables: false,
            keepDestinationUIScale: false, deviceFiles: [:])

        let pushCopied = Locked(0)
        let pushStarted = expectation(description: "push first file started")
        let pushTask = Task {
            try await AddonSync.executePush(
                plan: pushPlan,
                fetchFile: { _, _, _ in },
                copyFile: { _, _, _ in
                    let n = pushCopied.withLock { $0 += 1; return $0 }
                    if n == 1 {
                        pushStarted.fulfill()
                        try await Task.sleep(for: .seconds(30))
                    }
                })
        }
        await fulfillment(of: [pushStarted], timeout: 5)
        pushTask.cancel()
        do {
            _ = try await pushTask.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertEqual(pushCopied.value, 1)

        // 2. Mid-transfer cancellation during Snapshot Pull AFTER first file completes -> leaves ZERO partial snapshot!
        let backupParent = try makeTempDir("sp-cancel-pull")
        let svFiles: [String: (size: Int64, date: Date)] = [
            "_classic_era_/WTF/Account/1#1/SavedVariables/A.lua": (10, t),
            "_classic_era_/WTF/Account/1#1/SavedVariables/B.lua": (10, t),
            "_classic_era_/WTF/Account/1#1/SavedVariables/C.lua": (10, t),
        ]
        let pullCount = Locked(0)
        let secondStarted = expectation(description: "snapshot second file started")
        let pullTask = Task {
            try await AddonSync.executePullSnapshot(
                flavor: .classicEra, sourceDeviceName: "iPad", backupParent: backupParent, timestamp: t,
                deviceFiles: svFiles,
                fetchFile: { _, dest, _ in
                    let n = pullCount.withLock { $0 += 1; return $0 }
                    if n == 1 {
                        try Data("first".utf8).write(to: dest)
                    } else {
                        secondStarted.fulfill()
                        try await Task.sleep(for: .seconds(30))
                    }
                })
        }
        await fulfillment(of: [secondStarted], timeout: 5)
        pullTask.cancel()
        do {
            _ = try await pullTask.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertEqual(pullCount.value, 2)
        // Crucial: NO partial snapshot directory and NO leftover `.sp-snapshot-*` staging dir!
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: backupParent.path)
        XCTAssertEqual(leftovers, [], "cancelled snapshot pull must leave no partial or staging directory")

        // 3. Mid-transfer cancellation during Cross-Device Mirror
        let mirrorCopied = Locked(0)
        let mirrorSecond = expectation(description: "mirror second file started")
        let mirrorTask = Task {
            try await AddonSync.executeCrossDeviceMirror(
                flavor: .classicEra, sourceDeviceName: "iPhone", keepDestinationUIScale: false,
                sourceDeviceFiles: svFiles, targetDeviceFiles: [:],
                fetchFromSource: { _, dest, _ in try Data("payload".utf8).write(to: dest) },
                fetchFromTarget: { _, _, _ in },
                copyToTarget: { _, _, _ in
                    let n = mirrorCopied.withLock { $0 += 1; return $0 }
                    if n == 2 {
                        mirrorSecond.fulfill()
                        try await Task.sleep(for: .seconds(30))
                    }
                })
        }
        await fulfillment(of: [mirrorSecond], timeout: 5)
        mirrorTask.cancel()
        do {
            _ = try await mirrorTask.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertEqual(mirrorCopied.value, 2)
    }

    // MARK: - Privacy Redaction, Fixed CommandFailed Errors, Clamping, & Retry Action Wording

    /// Verifies WoW account IDs are redacted across bare paths, quoted/embedded strings, truncated stderr,
    /// bare account literals, `Signing.Problem`, and fixed `CommandFailed` SavedVariables messages, and
    /// verifies `Device.connectionDroppedProblem` supports sync-specific retry wording.
    func testPrivacyRedactionFixedCommandFailedClampingAndRetryWording() async throws {
        let acct = "SECRET_98765#1"

        // Direct redactor tests: bare, space-preceded, quoted, truncated stderr, and bare literal.
        let samples = [
            "Documents/_forever_/WTF/Account/\(acct)/SavedVariables/EllesmereUI.lua",
            "Failed to copy WTF/Account/\(acct)/SavedVariables/Foo.lua",
            "Could not open 'WTF/Account/\(acct)/SavedVariables/Foo.lua' (ENOENT)",
            "\"WTF/Account/\(acct)/SavedVariables/Foo.lua\"",
            "…truncated… Account/\(acct)/SavedVariables/Foo.lua failed",
            "Unexpected error mentioning bare \(acct) directly",
        ]
        for sample in samples {
            let cleaned = AddonSync.sanitizePathForLog(sample, redacting: [acct])
            XCTAssertFalse(cleaned.contains(acct), "account leaked in: \(cleaned)")
            XCTAssertTrue(cleaned.contains("<account>"), "expected <account> marker in: \(cleaned)")
        }

        // CommandFailed on SavedVariables NEVER echoes raw stderr (even an unrelated unknown account!).
        let cmdFail = CommandFailed(
            command: "xcrun devicectl device copy",
            result: CommandResult(status: 1, stdout: Data(),
                                  stderr: "ERROR: failed for OTHER_UNKNOWN_ACCT#99 in SavedVariables"))
        let svFailure = AddonSync.PartialFailure(
            operation: "Syncing addons and profiles",
            failedLabel: "SavedVariables/Beta.lua",
            failedSide: .target,
            underlying: cmdFail,
            completedFiles: 1, totalFiles: 2,
            completedBytes: 250, totalBytes: 200, // merged file grew larger than planned total
            redactedAccounts: [acct])
        XCTAssertFalse(svFailure.failureMessage.contains("OTHER_UNKNOWN_ACCT#99"), svFailure.failureMessage)
        XCTAssertTrue(svFailure.failureMessage.contains("exited with status 1"), svFailure.failureMessage)
        // Clamped bytes: never reports "250 bytes of 200 bytes".
        XCTAssertFalse(svFailure.failureMessage.contains("250"), svFailure.failureMessage)

        // Signing.Problem inside PartialFailure is also sanitized and uses sync retry wording.
        let ipad = Device(name: "iPad", udid: "ipad-test", kind: .iPad)
        let dropProblem = ipad.connectionDroppedProblem(during: "a copy to the iPad", onUSB: false,
                                                        retryAction: "try syncing again")
        XCTAssertTrue(dropProblem.message.contains("try syncing again"), dropProblem.message)
        XCTAssertFalse(dropProblem.message.contains("press Play again"), dropProblem.message)

        let taintedProblem = Signing.Problem(title: "Error for \(acct)", message: "Dropped on WTF/Account/\(acct)/SavedVariables/X.lua", isConnectionDrop: true)
        let probFailure = AddonSync.PartialFailure(
            operation: "Syncing addons and profiles",
            failedLabel: "SavedVariables/X.lua",
            underlying: taintedProblem,
            completedFiles: 1, totalFiles: 2, completedBytes: 50, totalBytes: 100,
            redactedAccounts: [acct])
        XCTAssertFalse(probFailure.failureTitle?.contains(acct) == true)
        XCTAssertFalse(probFailure.failureMessage.contains(acct))

        // End-to-end drop progress monotonicity & privacy.
        let srcDir = try makeTempDir("sp-partial")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        try writeFile(srcDir, "WTF/Account/\(acct)/SavedVariables/Alpha.lua", "Alpha = 1\n", date: t)
        try writeFile(srcDir, "WTF/Account/\(acct)/SavedVariables/Beta.lua", "Beta = 2\n", date: t)
        let plan = try AddonSync.planMacToDevice(
            flavor: .retail, sourceRoot: srcDir, includeAddons: false, includeSavedVariables: true,
            keepDestinationUIScale: false, deviceFiles: [:])

        let progressEvents = Locked<[AddonSync.Progress]>([])
        var calls = 0
        do {
            _ = try await AddonSync.executePush(
                plan: plan,
                onProgress: { p in progressEvents.withLock { $0.append(p) } },
                fetchFile: { _, _, _ in },
                copyFile: { _, dest, onDrop in
                    calls += 1
                    if calls == 2 {
                        onDrop(Device.DropEvent(udid: "u", noun: "iPad", kind: .iPad,
                                                operation: "a copy to the iPad", attempt: 1, maxAttempts: 4,
                                                phase: .retrying(nextAttempt: 2)))
                        throw Failure("devicectl failed for \(dest)")
                    }
                })
            XCTFail("expected PartialFailure")
        } catch let failure as AddonSync.PartialFailure {
            XCTAssertEqual(failure.completedFiles, 1)
            XCTAssertEqual(failure.totalFiles, 2)
            XCTAssertEqual(failure.failedSide, .target)
            XCTAssertFalse(failure.failureMessage.contains(acct), failure.failureMessage)
            XCTAssertTrue(failure.failureMessage.contains("WTF/Account/<account>/SavedVariables/Beta.lua"), failure.failureMessage)
        }
        let events = progressEvents.value
        XCTAssertTrue(events.contains { $0.retrying != nil })
        let sequences = events.map(\.sequence)
        XCTAssertEqual(sequences, sequences.sorted())
        XCTAssertEqual(Set(sequences).count, sequences.count)
        for event in events {
            XCTAssertFalse(event.detailLine().contains(acct))
        }
    }

    // MARK: - Post-Exit Replanning, Empty Source Refusal, Cancel Scoping, & Privacy Hardening

    /// Verifies that when Slashplayed is running on the target device and writes a brand-new `EllesmereUI.lua`
    /// while closing, both `runPushWorkflow` and `runMirrorWorkflow` refresh the destination listing, replan,
    /// enable scale preservation, and keep the just-saved UI scale rather than overwriting it.
    func testPostExitReplanPreservesNewlySavedEllesmereScaleInPushAndMirror() async throws {
        let t1 = Date(timeIntervalSince1970: 1_800_000_000)
        let t2 = t1.addingTimeInterval(300)
        let macLua = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.53,\n\t[\"ppUIScaleAuto\"] = true,\n\t[\"theme\"] = \"mac\",\n}\n"
        let deviceSavedOnExitLua = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.68,\n\t[\"ppUIScaleAuto\"] = false,\n\t[\"theme\"] = \"fresh\",\n}\n"

        // 1. Mac -> Device workflow: target starts with NO EllesmereUI.lua; writes one during wait.
        let srcDir = try makeTempDir("sp-replan-push")
        try writeFile(srcDir, "WTF/Account/MAC_ACCT#1/SavedVariables/EllesmereUI.lua", macLua, date: t2)

        var targetFiles: [String: (size: Int64, date: Date)] = [:]
        var pidPolls = 0
        var planFlags: [Bool] = []
        var pushed: [String: String] = [:]
        let pushOutcome = try await AddonSync.runPushWorkflow(
            targetDeviceName: "iPad",
            pollInterval: .zero,
            listTargetFiles: { targetFiles },
            makePlan: { files in
                try AddonSync.planMacToDevice(
                    flavor: .forever, sourceRoot: srcDir, includeAddons: false, includeSavedVariables: true,
                    keepDestinationUIScale: true, deviceFiles: files)
            },
            onPlanned: { _, replanned in planFlags.append(replanned) },
            clientPID: {
                pidPolls += 1
                return pidPolls == 1 ? 5150 : nil
            },
            sleep: { _ in
                // Player exited WoW (which created its first account & EllesmereUI.lua) and closed Slashplayed.
                targetFiles["_forever_/WTF/Account/IPAD_FRESH#7/SavedVariables/EllesmereUI.lua"] =
                    (Int64(deviceSavedOnExitLua.utf8.count), t2.addingTimeInterval(5))
            },
            fetchFile: { _, dest, _ in try Data(deviceSavedOnExitLua.utf8).write(to: dest) },
            copyFile: { src, dest, _ in pushed[dest] = try String(contentsOf: src, encoding: .utf8) })

        XCTAssertEqual(planFlags, [false, true], "must replan after Slashplayed closes")
        guard case .synced(let finalPushPlan, let pushResult) = pushOutcome else {
            return XCTFail("expected .synced outcome")
        }
        XCTAssertEqual(finalPushPlan.resolvedTargetAccount, "IPAD_FRESH#7")
        XCTAssertTrue(finalPushPlan.destinationHasEllesmereUI)
        XCTAssertEqual(pushResult.preservedEllesmereScaleKeys, ["ppUIScale", "ppUIScaleAuto"])
        let pushedText = try XCTUnwrap(pushed["Documents/_forever_/WTF/Account/IPAD_FRESH#7/SavedVariables/EllesmereUI.lua"])
        XCTAssertTrue(pushedText.contains("[\"ppUIScale\"] = 0.68,"))
        XCTAssertTrue(pushedText.contains("[\"ppUIScaleAuto\"] = false,"))
        XCTAssertTrue(pushedText.contains("[\"theme\"] = \"mac\","))

        // 2. Device -> Device mirror workflow: target starts empty, writes EllesmereUI.lua on exit.
        let sourceDeviceFiles: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Account/IPHONE#1/SavedVariables/EllesmereUI.lua": (Int64(macLua.utf8.count), t2),
        ]
        var mirrorTargetFiles: [String: (size: Int64, date: Date)] = [:]
        var mirrorPidPolls = 0
        var mirrorReplanned: [Bool] = []
        var mirrored: [String: String] = [:]
        let mirrorOutcome = try await AddonSync.runMirrorWorkflow(
            flavor: .forever, sourceDeviceName: "iPhone", targetDeviceName: "iPad",
            keepDestinationUIScale: true, pollInterval: .zero,
            listSourceFiles: { sourceDeviceFiles },
            listTargetFiles: { mirrorTargetFiles },
            onPlanned: { _, replanned in mirrorReplanned.append(replanned) },
            clientPID: {
                mirrorPidPolls += 1
                return mirrorPidPolls == 1 ? 6262 : nil
            },
            sleep: { _ in
                mirrorTargetFiles["_forever_/WTF/Account/IPAD_FRESH#7/SavedVariables/EllesmereUI.lua"] =
                    (Int64(deviceSavedOnExitLua.utf8.count), t2.addingTimeInterval(5))
            },
            fetchFromSource: { _, dest, _ in try Data(macLua.utf8).write(to: dest) },
            fetchFromTarget: { _, dest, _ in try Data(deviceSavedOnExitLua.utf8).write(to: dest) },
            copyToTarget: { src, dest, _ in mirrored[dest] = try String(contentsOf: src, encoding: .utf8) })

        XCTAssertEqual(mirrorReplanned, [false, true])
        guard case .mirrored(let finalMirrorPlan, let mirrorResult) = mirrorOutcome else {
            return XCTFail("expected .mirrored outcome")
        }
        XCTAssertEqual(finalMirrorPlan.targetAccount, "IPAD_FRESH#7")
        XCTAssertEqual(mirrorResult.preservedEllesmereScaleKeys, ["ppUIScale", "ppUIScaleAuto"])
        let mirroredText = try XCTUnwrap(mirrored["Documents/_forever_/WTF/Account/IPAD_FRESH#7/SavedVariables/EllesmereUI.lua"])
        XCTAssertTrue(mirroredText.contains("[\"ppUIScale\"] = 0.68,"))
        XCTAssertTrue(mirroredText.contains("[\"ppUIScaleAuto\"] = false,"))
        XCTAssertTrue(mirroredText.contains("[\"theme\"] = \"mac\","))
    }

    /// Covers Round 2 findings: main-window Cancel scoping, empty-source refusal, direct account folder
    /// resolution + privacy-safe errors, symlink offending-component accuracy, atomic snapshot rollback
    /// wording, mirror pre-upload merge failure, and exact `replacedNewerFiles` tracking.
    func testCancelScopingEmptySourcePrivacyAndRollbackInvariants() async throws {
        // 1. Main-window Cancel ONLY stops ClientLauncher during Play/launch, never during sync/snapshot/mirror.
        XCTAssertFalse(AddonSync.shouldStopLauncherOnCancel(isRunning: false, activeLaunch: false))
        XCTAssertTrue(AddonSync.shouldStopLauncherOnCancel(isRunning: true, activeLaunch: false))
        XCTAssertTrue(AddonSync.shouldStopLauncherOnCancel(isRunning: false, activeLaunch: true))

        // 2. Cancelling each workflow while waiting for Slashplayed propagates CancellationError without writing.
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let srcDir = try makeTempDir("sp-wf-cancel")
        try writeFile(srcDir, "WTF/Account/A1#1/SavedVariables/Foo.lua", "Foo = 1\n", date: t)

        let pushWaitExp = expectation(description: "push workflow waiting")
        let pushWorkflowTask = Task {
            try await AddonSync.runPushWorkflow(
                targetDeviceName: "iPad", pollInterval: .seconds(30),
                listTargetFiles: { [:] },
                makePlan: { files in
                    try AddonSync.planMacToDevice(
                        flavor: .classicEra, sourceRoot: srcDir, includeAddons: false, includeSavedVariables: true,
                        keepDestinationUIScale: false, deviceFiles: files)
                },
                clientPID: { 777 },
                onWaitingForClient: { _ in pushWaitExp.fulfill() },
                fetchFile: { _, _, _ in },
                copyFile: { _, _, _ in XCTFail("must not upload when cancelled while waiting") })
        }
        await fulfillment(of: [pushWaitExp], timeout: 5)
        pushWorkflowTask.cancel()
        do { _ = try await pushWorkflowTask.value; XCTFail("expected CancellationError") } catch is CancellationError {}

        let mirrorWaitExp = expectation(description: "mirror workflow waiting")
        let mirrorWorkflowTask = Task {
            try await AddonSync.runMirrorWorkflow(
                flavor: .classicEra, sourceDeviceName: "iPhone", targetDeviceName: "iPad",
                keepDestinationUIScale: false, pollInterval: .seconds(30),
                listSourceFiles: { ["_classic_era_/WTF/Account/A1#1/SavedVariables/Foo.lua": (Int64(8), t)] },
                listTargetFiles: { [:] },
                clientPID: { 888 },
                onWaitingForClient: { _ in mirrorWaitExp.fulfill() },
                fetchFromSource: { _, _, _ in XCTFail("must not fetch when cancelled while waiting") },
                fetchFromTarget: { _, _, _ in },
                copyToTarget: { _, _, _ in XCTFail("must not copy when cancelled while waiting") })
        }
        await fulfillment(of: [mirrorWaitExp], timeout: 5)
        mirrorWorkflowTask.cancel()
        do { _ = try await mirrorWorkflowTask.value; XCTFail("expected CancellationError") } catch is CancellationError {}

        // 3. Fresh install with ONLY WTF/Config.wtf throws invalidSource instead of falsely claiming "up to date".
        let configOnlyDir = try makeTempDir("sp-config-only")
        try writeFile(configOnlyDir, "WTF/Config.wtf", "SET portal \"US\"\n", date: t)
        XCTAssertThrowsError(try AddonSync.planMacToDevice(
            flavor: .retail, sourceRoot: configOnlyDir, includeAddons: true, includeSavedVariables: true,
            keepDestinationUIScale: true, deviceFiles: [:])) { err in
            guard case AddonSync.SyncError.invalidSource = err else {
                return XCTFail("expected invalidSource for empty Config.wtf-only folder, got \(err)")
            }
        }

        // 4. Direct `…/WTF/Account/<acct>` resolution & privacy-safe error when missing/symlinked or space-named.
        let wowRoot = try makeTempDir("sp-direct-acct")
        let secretAcct = "TOP_SECRET 42#1"
        try writeFile(wowRoot, "_retail_/WTF/Account/\(secretAcct)/SavedVariables/Bagnon.lua", "Bagnon = {}\n", date: t)
        let acctFolder = wowRoot.appending(path: "_retail_/WTF/Account/\(secretAcct)", directoryHint: .isDirectory)
        let resolvedAcct = try AddonSync.SourceLayout.resolve(picked: acctFolder, flavor: .retail)
        XCTAssertEqual(resolvedAcct.directSavedVariablesDirectory?.lastPathComponent, "SavedVariables")
        XCTAssertEqual(resolvedAcct.inferredSourceAccount, secretAcct)

        // UI path redactor hides space-containing account names completely.
        let uiRedacted = AddonSync.sanitizeFilesystemPath(acctFolder.appending(path: "SavedVariables").path)
        XCTAssertFalse(uiRedacted.contains(secretAcct), uiRedacted)
        XCTAssertTrue(uiRedacted.contains("WTF/Account/<account>/SavedVariables"), uiRedacted)
        XCTAssertEqual(AddonSync.safeDisplayName(for: acctFolder), "<account>")

        // Missing `…/WTF/Account/<secret>` never leaks the account name in SyncError.invalidSource.
        let missingAcct = wowRoot.appending(path: "_retail_/WTF/Account/LEAKED_999#1", directoryHint: .isDirectory)
        XCTAssertThrowsError(try AddonSync.SourceLayout.resolve(picked: missingAcct, flavor: .retail)) { err in
            XCTAssertFalse(err.localizedDescription.contains("LEAKED_999#1"), err.localizedDescription)
            XCTAssertTrue(err.localizedDescription.contains("<account>"), err.localizedDescription)
        }

        // Status-only CommandFailed redaction for sync file listings (before any account names are known).
        let listingErr = CommandFailed(
            command: "xcrun devicectl device info files",
            result: CommandResult(status: 1, stdout: Data(), stderr: "truncated … 887766#2/SavedVariables/Foo.lua"))
        let safeListing = AddonSync.sanitizeDeviceError(listingErr, redactCommandStderr: true)
        XCTAssertFalse(safeListing.contains("887766#2"), safeListing)
        XCTAssertEqual(safeListing, "xcrun devicectl device info files exited with status 1")

        // Ancestor symlink reports the symlinked ancestor ("LinkedAncestor"), not the leaf ("Backups").
        let ancHolder = try makeTempDir("sp-anc-sym")
        let realTarget = ancHolder.appending(path: "RealTarget", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        let symAncestor = ancHolder.appending(path: "LinkedAncestor", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: symAncestor, withDestinationURL: realTarget)
        let leafUnderSym = symAncestor.appending(path: "Backups", directoryHint: .isDirectory)
        do {
            _ = try await AddonSync.executePullSnapshot(
                flavor: .retail, sourceDeviceName: "iPad", backupParent: leafUnderSym, timestamp: t,
                deviceFiles: ["_retail_/WTF/Account/1#1/SavedVariables/A.lua": (5, t)],
                fetchFile: { _, _, _ in })
            XCTFail("expected symlinkRefused")
        } catch let AddonSync.SyncError.symlinkRefused(path) {
            XCTAssertEqual(path, "LinkedAncestor")
        }

        // 5. Failed snapshot rollback message does NOT claim files won't need copying again and leaves zero staging.
        let snapParent = try makeTempDir("sp-snap-rollback")
        var fetchedCount = 0
        do {
            _ = try await AddonSync.executePullSnapshot(
                flavor: .retail, sourceDeviceName: "iPad", backupParent: snapParent, timestamp: t,
                deviceFiles: [
                    "_retail_/WTF/Account/1#1/SavedVariables/A.lua": (5, t),
                    "_retail_/WTF/Account/1#1/SavedVariables/B.lua": (5, t),
                ],
                fetchFile: { _, dest, _ in
                    fetchedCount += 1
                    if fetchedCount == 1 {
                        try Data("ok".utf8).write(to: dest)
                    } else {
                        throw Failure("simulated drop")
                    }
                })
            XCTFail("expected PartialFailure")
        } catch let failure as AddonSync.PartialFailure {
            XCTAssertTrue(failure.isAtomicRollback)
            XCTAssertNil(failure.confirmedFraction, "rolled-back snapshot must not show a partial progress bar")
            XCTAssertTrue(failure.failureMessage.contains("discarded"), failure.failureMessage)
            XCTAssertFalse(failure.failureMessage.contains("won't need to be copied again"), failure.failureMessage)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: snapParent.path), [])

        // 6. Cross-device mirror fails EllesmereUI merge BEFORE writing earlier AaaFirst.lua, and does NOT
        //    count identical skipped EllesmereUI.lua in `replacedNewerFiles`.
        let ellSrc = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.53,\n\t[\"theme\"] = \"shared\",\n}\n"
        let ellDst = "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.71,\n\t[\"theme\"] = \"shared\",\n}\n"
        let mirrorSrcFiles: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Account/S#1/SavedVariables/AaaFirst.lua": (8, t),
            "_forever_/WTF/Account/S#1/SavedVariables/EllesmereUI.lua": (Int64(ellSrc.utf8.count), t),
        ]
        let mirrorDstFiles: [String: (size: Int64, date: Date)] = [
            "_forever_/WTF/Account/D#2/SavedVariables/EllesmereUI.lua": (Int64(ellDst.utf8.count), t.addingTimeInterval(60)),
        ]
        var mirrorUploadedBeforeFail: [String] = []
        do {
            _ = try await AddonSync.executeCrossDeviceMirror(
                flavor: .forever, sourceDeviceName: "iPhone", keepDestinationUIScale: true,
                sourceDeviceFiles: mirrorSrcFiles, targetDeviceFiles: mirrorDstFiles,
                fetchFromSource: { path, dest, _ in
                    try Data((path.hasSuffix("EllesmereUI.lua") ? ellSrc : "Aaa = 1\n").utf8).write(to: dest)
                },
                fetchFromTarget: { _, dest, _ in try Data("EllesmereUIDB = { ppUIScale = bad() }".utf8).write(to: dest) },
                copyToTarget: { _, dest, _ in mirrorUploadedBeforeFail.append(dest) })
            XCTFail("expected PartialFailure")
        } catch let failure as AddonSync.PartialFailure {
            XCTAssertTrue(mirrorUploadedBeforeFail.isEmpty, "mirror must fail merge before uploading any file")
            XCTAssertEqual(failure.completedFiles, 0)
            guard case AddonSync.SyncError.uiScalePreservationFailed = failure.underlying else {
                return XCTFail("expected uiScalePreservationFailed, got \(failure.underlying)")
            }
        }

        // When destination EllesmereUI.lua is newer (bumped mtime) and merged bytes match destination,
        // `AaaFirst.lua` uploads while `EllesmereUI.lua` skips -> `replacedNewerFiles` MUST be 0!
        let exactMirror = try await AddonSync.executeCrossDeviceMirror(
            flavor: .forever, sourceDeviceName: "iPhone", keepDestinationUIScale: true,
            sourceDeviceFiles: mirrorSrcFiles, targetDeviceFiles: mirrorDstFiles,
            fetchFromSource: { path, dest, _ in
                try Data((path.hasSuffix("EllesmereUI.lua") ? ellSrc : "Aaa = 1\n").utf8).write(to: dest)
            },
            fetchFromTarget: { _, dest, _ in try Data(ellDst.utf8).write(to: dest) },
            copyToTarget: { _, _, _ in })
        XCTAssertEqual(exactMirror.copiedFiles, 1)
        XCTAssertTrue(exactMirror.skippedMatchingEllesmereUI)
        XCTAssertEqual(exactMirror.replacedNewerFiles, 0)

        // 7. Repeat no-op sync/mirror when ONLY EllesmereUI.lua is planned (with bumped mtime) and merged
        //    bytes already match destination -> MUST NOT ask player to close a running Slashplayed app!
        let noopPushSrc = try makeTempDir("sp-noop-ell-push")
        try writeFile(noopPushSrc, "WTF/Account/S#1/SavedVariables/EllesmereUI.lua", ellSrc, date: t)
        let noopPushOutcome = try await AddonSync.runPushWorkflow(
            targetDeviceName: "iPad", pollInterval: .zero,
            listTargetFiles: { mirrorDstFiles },
            makePlan: { files in
                try AddonSync.planMacToDevice(
                    flavor: .forever, sourceRoot: noopPushSrc, includeAddons: false, includeSavedVariables: true,
                    keepDestinationUIScale: true, deviceFiles: files)
            },
            clientPID: { 9001 },
            onWaitingForClient: { _ in XCTFail("must not ask player to close running game for an identical repeat EllesmereUI sync") },
            fetchFile: { _, dest, _ in try Data(ellDst.utf8).write(to: dest) },
            copyFile: { _, _, _ in XCTFail("must not upload when merged EllesmereUI.lua already matches") })
        guard case .synced(_, let noopPushRes) = noopPushOutcome else { return XCTFail("expected .synced(0)") }
        XCTAssertEqual(noopPushRes.copiedFiles, 0)
        XCTAssertTrue(noopPushRes.skippedMatchingEllesmereUI)
        XCTAssertEqual(noopPushRes.preservedEllesmereScaleKeys, ["ppUIScale"])

        let noopMirrorOutcome = try await AddonSync.runMirrorWorkflow(
            flavor: .forever, sourceDeviceName: "iPhone", targetDeviceName: "iPad",
            keepDestinationUIScale: true, pollInterval: .zero,
            listSourceFiles: { ["_forever_/WTF/Account/S#1/SavedVariables/EllesmereUI.lua": (Int64(ellSrc.utf8.count), t)] },
            listTargetFiles: { mirrorDstFiles },
            clientPID: { 9002 },
            onWaitingForClient: { _ in XCTFail("must not ask player to close running game for an identical repeat EllesmereUI mirror") },
            fetchFromSource: { _, dest, _ in try Data(ellSrc.utf8).write(to: dest) },
            fetchFromTarget: { _, dest, _ in try Data(ellDst.utf8).write(to: dest) },
            copyToTarget: { _, _, _ in XCTFail("must not upload when merged EllesmereUI.lua already matches") })
        guard case .mirrored(_, let noopMirrorRes) = noopMirrorOutcome else { return XCTFail("expected .mirrored(0)") }
        XCTAssertEqual(noopMirrorRes.copiedFiles, 0)
        XCTAssertTrue(noopMirrorRes.skippedMatchingEllesmereUI)
        XCTAssertEqual(noopMirrorRes.preservedEllesmereScaleKeys, ["ppUIScale"])
    }
}

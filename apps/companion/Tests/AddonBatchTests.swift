import XCTest
import Darwin

/// Folder-batched addon sync tests (`AddonSync.executePush` / `runPushWorkflow`) against `fake-devicectl.c`
/// via `PlayHarness`. Covers call counts and Mac timing on a 454-addon / 27,857-file tree, single-addon
/// 28,000-file trees, bad filenames (spaces, NFC/NFD Unicode, case-only collisions, deep nesting, empty,
/// oversized), file/folder collisions, missing/cut/nested batch arrivals, existing-file loss detection,
/// short listings, drops + repeat-drop fallback + corrupt same-size/date recovery, symlinks/FIFOs/mutating
/// sources, Mac & device disk full, game opened mid-sync, cancellation, and leftover staging cleanup.
@MainActor
final class AddonBatchTests: PlayHarness {
    private static let addonsDir = "Documents/_forever_/Interface/AddOns"
    private static let folderCall = "copy to " + addonsDir
    private static let listCall = "info files " + addonsDir + " -r"

    private var savedLimits: (Int, Int64, Int, Duration)!

    override func setUp() async throws {
        try await super.setUp()
        savedLimits = (AddonSync.addonBatchFiles, AddonSync.addonBatchBytes, AddonSync.addonBatchLeast, AddonSync.missingFileRecheckWait)
        AddonSync.missingFileRecheckWait = .milliseconds(1)
        AddonSync.AddonJournal.Store.forget()
        AddonSync.resetStagingBaseDirectory()
        // Fake device needs app installed so devicectl container lookup succeeds.
        try write("devices/\(Self.phone)/app", "1")
        try FileManager.default.createDirectory(at: device("Documents"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: device("Library"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        (AddonSync.addonBatchFiles, AddonSync.addonBatchBytes, AddonSync.addonBatchLeast, AddonSync.missingFileRecheckWait) = savedLimits
        AddonSync.resetStagingBaseDirectory()
        AddonSync.AddonJournal.Store.forget()
        try await super.tearDown()
    }

    private var fakeDevice: Device { Device(name: "Test iPhone", udid: Self.phone, kind: .iPhone) }

    private func writeSource(_ root: URL, _ relative: String, _ content: String, date: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws {
        try writeSource(root, relative, Data(content.utf8), date: date)
    }

    private func writeSource(_ root: URL, _ relative: String, _ data: Data, date: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws {
        let url = root.appending(path: relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func clearCallsLog() throws {
        try? FileManager.default.removeItem(at: home.appending(path: "calls.log"))
        try? FileManager.default.removeItem(at: home.appending(path: "ended.log"))
    }

    private func readCalls() -> [String] {
        (try? String(contentsOf: home.appending(path: "calls.log"), encoding: .utf8))?
            .split(separator: "\n").map(String.init) ?? []
    }

    private func setControl(_ name: String, _ value: String?) throws {
        let url = home.appending(path: name)
        if let value {
            try Data(value.utf8).write(to: url)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func runPush(
        source: URL,
        flavor: Flavor = .forever,
        includeAddons: Bool = true,
        includeSavedVariables: Bool = false,
        keepScale: Bool = false,
        useTemporaryTrial: Bool = true,
        onProgress: (@Sendable (AddonSync.Progress) -> Void)? = nil,
        onCopyFolder: (@Sendable (URL, String) -> Void)? = nil,
        onListFolder: (@Sendable (String, TimeInterval) -> Void)? = nil
    ) async throws -> (outcome: AddonSync.PushWorkflowOutcome, calls: [String], seconds: TimeInterval) {
        try clearCallsLog()
        let dev = fakeDevice
        let journal = AddonSync.AddonJournal.Store(udid: dev.udid)
        let t0 = ProcessInfo.processInfo.systemUptime
        let copyTmp: (@Sendable (URL, String, String, @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Void)?
        let listTmp: (@Sendable (String, String, @escaping @Sendable (Device.DropEvent) -> Void) async throws -> [String: (size: Int64, date: Date)])?
        if useTemporaryTrial {
            copyTmp = { @Sendable localDir, dest, domainID, onDrop in
                try await dev.copy(localDir, to: dest, domain: .temporary(domainID), onDrop: onDrop)
            }
            listTmp = { @Sendable subdir, domainID, onDrop in
                try await dev.files(in: subdir, recursive: true, domain: .temporary(domainID), onDrop: onDrop)
            }
        } else {
            copyTmp = nil
            listTmp = nil
        }
        let outcome = try await AddonSync.runPushWorkflow(
            targetDeviceName: dev.name,
            pollInterval: .zero,
            journalStore: journal,
            listTargetFiles: {
                try await dev.files(in: "Documents", recursive: true)
            },
            makePlan: { deviceFiles in
                try AddonSync.planMacToDevice(
                    flavor: flavor,
                    sourceRoot: source,
                    includeAddons: includeAddons,
                    includeSavedVariables: includeSavedVariables,
                    keepDestinationUIScale: keepScale,
                    deviceFiles: deviceFiles,
                    dirtyDestinations: journal.load().dirty)
            },
            clientPID: { try await dev.clientPID() },
            onProgress: onProgress,
            copyFolder: { localDir, dest, onDrop in
                onCopyFolder?(localDir, dest)
                try await dev.copy(localDir, to: dest, onDrop: onDrop)
            },
            listFolder: { subdir, onDrop in
                let lt0 = ProcessInfo.processInfo.systemUptime
                let res = try await dev.files(in: subdir, recursive: true, onDrop: onDrop)
                onListFolder?(subdir, ProcessInfo.processInfo.systemUptime - lt0)
                return res
            },
            copyToTemporary: copyTmp,
            listTemporary: listTmp,
            fetchFile: { path, localDest, onDrop in
                try await dev.fetch(path, to: localDest, onDrop: onDrop)
            },
            copyFile: { localSrc, dest, onDrop in
                try await dev.copy(localSrc, to: dest, onDrop: onDrop)
            })
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        return (outcome, readCalls(), elapsed)
    }

    private func deviceTreeSnapshot(under sub: String = "Documents") throws -> [String: (Data, Int)] {
        let base = device(sub)
        guard FileManager.default.fileExists(atPath: base.path) else { return [:] }
        var out: [String: (Data, Int)] = [:]
        let fm = FileManager.default
        for rel in (fm.enumerator(atPath: base.path)?.compactMap { $0 as? String } ?? []).sorted() {
            let url = base.appending(path: rel)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let attrs = try fm.attributesOfItem(atPath: url.path)
            let mtime = Int(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0).rounded())
            out[rel] = (try Data(contentsOf: url), mtime)
        }
        return out
    }

    // MARK: 1. Equivalence, Addon Grouping, Protected Addons, SavedVariables, & Progress

    func testBatchesMatchSingleCallsAndKeepAddonsTogether() async throws {
        let src = root.appending(path: "src-equiv")
        let t = Date(timeIntervalSince1970: 1_800_000_000)

        // 4 addons: A(5 files), B(6 files), C(6 files), D(5 files) = 22 addon files.
        // Plus protected SPKeyboard (must be skipped) and SavedVariables (must go one by one).
        for (addon, count) in [("AddonA", 5), ("AddonB", 6), ("AddonC", 6), ("AddonD", 5)] {
            for i in 0..<count {
                try writeSource(src, "_forever_/Interface/AddOns/\(addon)/sub/f\(String(format: "%02d", i)).lua",
                                "-- \(addon) file \(i)\n", date: t)
            }
        }
        try writeSource(src, "_forever_/Interface/AddOns/SPKeyboard/SPKeyboard.lua", "bad override", date: t)
        try writeSource(src, "_forever_/WTF/Account/SECRET_ACCT#9/SavedVariables/Details.lua", "DetailsDB = { ok = true }\n", date: t)
        try writeSource(src, "_forever_/WTF/Account/SECRET_ACCT#9/SavedVariables/EllesmereUI.lua",
                        "EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.50,\n\t[\"layout\"] = \"mac\",\n}\n", date: t.addingTimeInterval(60))

        // Seed protected SPKeyboard and destination EllesmereUI.lua on device.
        try write(device("Documents/_forever_/Interface/AddOns/SPKeyboard/SPKeyboard.lua"), data: Data("built-in".utf8))
        try write(device("Documents/_forever_/WTF/Account/DEV_SECRET#1/SavedVariables/EllesmereUI.lua"),
                  data: Data("EllesmereUIDB = {\n\t[\"ppUIScale\"] = 0.72,\n\t[\"layout\"] = \"old\",\n}\n".utf8))
        try keepPhone()

        // Single-file baseline.
        AddonSync.addonBatchFiles = 0
        let single = try await runPush(source: src, includeAddons: true, includeSavedVariables: true, keepScale: true)
        guard case .synced(_, let singleRes) = single.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(singleRes.copiedFiles, 24)
        XCTAssertEqual(single.calls.filter { $0.hasPrefix("copy to " + Self.addonsDir + "/") }.count, 22)
        let singleSnap = try deviceTreeSnapshot()

        // Batched run with small limits: 1 single, 4 first batch, then <=10 per batch.
        try putPhoneBack()
        AddonSync.AddonJournal.Store.forget()
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)
        let progressSeen = Locked<[AddonSync.Progress]>([])
        let batched = try await runPush(
            source: src, includeAddons: true, includeSavedVariables: true, keepScale: true,
            onProgress: { p in progressSeen.withLock { $0.append(p) } })
        guard case .synced(_, let batchRes) = batched.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(batchRes.copiedFiles, 24)
        XCTAssertEqual(batchRes.preservedEllesmereScaleKeys, ["ppUIScale"])
        XCTAssertEqual(batchRes.skippedProtectedAddons, ["SPKeyboard"])

        // Compare device files: identical bytes (EllesmereUI mtime is bumped to `now`, so compare all addon files exact).
        let batchSnap = try deviceTreeSnapshot()
        XCTAssertEqual(Set(batchSnap.keys), Set(singleSnap.keys))
        for (path, (data, mtime)) in singleSnap {
            let (bData, bMtime) = try XCTUnwrap(batchSnap[path], path)
            XCTAssertEqual(bData, data, path)
            if path.contains("Interface/AddOns/") {
                XCTAssertEqual(bMtime, mtime, path)
            }
        }
        // Built-in SPKeyboard untouched.
        XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/SPKeyboard/SPKeyboard.lua"), "built-in")
        // SavedVariables went one by one AFTER addon copies.
        XCTAssertEqual(batched.calls.filter { $0.contains("SavedVariables/Details.lua") }.count, 1)
        XCTAssertEqual(batched.calls.filter { $0.contains("SavedVariables/EllesmereUI.lua") }.count, 2) // fetch + copy
        // Far fewer addon copy calls than 22.
        let addonFolderCalls = batched.calls.filter { $0 == Self.folderCall || $0.hasPrefix(Self.folderCall + "/Addon") && !$0.hasSuffix(".lua") }
        XCTAssertGreaterThanOrEqual(addonFolderCalls.count, 3)
        XCTAssertLessThan(batched.calls.filter { $0.hasPrefix("copy to " + Self.addonsDir) }.count, 10)

        // Progress moved smoothly and monotonically.
        let snapshots = progressSeen.value
        XCTAssertFalse(snapshots.isEmpty)
        XCTAssertEqual(snapshots.map(\.sequence), Array(1...snapshots.count))
        for i in 1..<snapshots.count {
            XCTAssertGreaterThanOrEqual(snapshots[i].completedFiles, snapshots[i - 1].completedFiles)
        }
        XCTAssertEqual(snapshots.last?.completedFiles, 24)
        // No account names anywhere in progress labels or pipeline logs.
        for s in snapshots {
            XCTAssertFalse(s.currentLabel?.contains("SECRET_ACCT") == true)
            XCTAssertFalse(s.currentLabel?.contains("DEV_SECRET") == true)
        }
        for line in pipeline.log {
            XCTAssertFalse(line.contains("SECRET_ACCT"), line)
            XCTAssertFalse(line.contains("DEV_SECRET"), line)
        }

        // Second sync does zero copies (only checks EllesmereUI or upToDate for addons-only).
        let second = try await runPush(source: src, includeAddons: true, includeSavedVariables: false)
        guard case .upToDate = second.outcome else { return XCTFail("expected upToDate on second sync") }
        XCTAssertEqual(second.calls.filter { $0.hasPrefix("copy to ") }.count, 0)
    }

    /// A new file with its date, in the four calls it takes: Foundation's way costs the two tests of 28,000 files seconds.
    private func writeDated(_ data: Data, _ path: String, _ date: Date) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { throw Failure("\(path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        let at = timespec(tv_sec: Int(date.timeIntervalSince1970), tv_nsec: 0)
        guard data.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == data.count, futimens(fd, [at, at]) == 0 else {
            throw Failure("\(path): \(String(cString: strerror(errno)))")
        }
    }

    // MARK: 2. Scale Test & Benchmark: 454 Addon Folders, 27,857 Files

    func testLargeTree454Addons28000FilesCallsAndTiming() async throws {
        let src = root.appending(path: "src-454")
        let addonsRoot = src.appending(path: "_forever_/Interface/AddOns")
        let fm = FileManager.default
        let t = Date(timeIntervalSince1970: 1_800_000_000)

        // Build 454 addon folders totaling exactly 27,857 files:
        // 453 folders with 60 files each (27,180) + 1 folder with 677 files = 27,857 files.
        let payload = Data(repeating: 0x61, count: 256)
        var totalCreated = 0
        for a in 0..<454 {
            let folder = addonsRoot.appending(path: String(format: "Addon_%03d", a))
            let sub = folder.appending(path: "data")
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            let count = (a == 453) ? 677 : 60
            for f in 0..<count {
                try writeDated(payload, (f == 0 ? folder : sub).path + String(format: "/f_%04d.lua", f), t)
                totalCreated += 1
            }
        }
        XCTAssertEqual(totalCreated, 27_857)

        // Measure peak temporary staging size and whole-folder listing count/time across batches.
        let peakStagingBytes = Locked<Int64>(0)
        let listingStats = Locked<(wholeCount: Int, wholeSec: TimeInterval, addonCount: Int, addonSec: TimeInterval)>((0, 0, 0, 0))
        let addonsDir = Self.addonsDir
        (AddonSync.addonBatchFiles, AddonSync.addonBatchBytes, AddonSync.addonBatchLeast) = (1024, 32_000_000, 8)
        let batched = try await runPush(source: src, includeAddons: true, includeSavedVariables: false, onCopyFolder: { dir, _ in
            var size: Int64 = 0
            if let en = FileManager.default.enumerator(atPath: dir.path) {
                for case let rel as String in en {
                    let p = dir.appending(path: rel).path
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: p),
                       attrs[.type] as? FileAttributeType == .typeRegular,
                       let sz = (attrs[.size] as? NSNumber)?.int64Value {
                        size += sz
                    }
                }
            }
            peakStagingBytes.withLock { if size > $0 { $0 = size } }
        }, onListFolder: { subdir, elapsed in
            listingStats.withLock {
                if subdir == addonsDir {
                    $0.wholeCount += 1
                    $0.wholeSec += elapsed
                } else {
                    $0.addonCount += 1
                    $0.addonSec += elapsed
                }
            }
        })

        guard case .synced(_, let res) = batched.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(res.copiedFiles, 27_857)
        XCTAssertEqual(res.copiedBytes, Int64(27_857 * 256))
        // Before: 27,857 single copy calls (+ 2 overhead = 27,859). After: ~64 calls (including 3 trial calls)!
        XCTAssertLessThan(batched.calls.count, 90, "expected <90 devicectl calls, got \(batched.calls.count)")
        XCTAssertLessThanOrEqual(peakStagingBytes.value, AddonSync.addonBatchBytes)
        XCTAssertGreaterThan(peakStagingBytes.value, 0)

        let second = try await runPush(source: src, includeAddons: true, includeSavedVariables: false)
        guard case .upToDate = second.outcome else { return XCTFail("expected upToDate on repeat sync") }
        XCTAssertEqual(second.calls.filter { $0.hasPrefix("copy to ") }.count, 0)

        let ls = listingStats.value
        let benchLine = "BENCH_454_ADDONS: limit=\(AddonSync.addonBatchFiles) files=\(totalCreated) calls=\(batched.calls.count) mac_sec=\(String(format: "%.2f", batched.seconds)) peak_stage_bytes=\(peakStagingBytes.value) whole_lists=\(ls.wholeCount) whole_list_sec=\(String(format: "%.2f", ls.wholeSec)) addon_lists=\(ls.addonCount) addon_list_sec=\(String(format: "%.2f", ls.addonSec)) repeat_calls=\(second.calls.count)\n"
        if let outPath = ProcessInfo.processInfo.environment["SP_BENCH_OUT"] {
            let url = URL(fileURLWithPath: outPath)
            if let fh = try? FileHandle(forWritingTo: url) {
                _ = try? fh.seekToEnd()
                fh.write(Data(benchLine.utf8))
                try? fh.close()
            } else {
                try? Data(benchLine.utf8).write(to: url)
            }
        }
        print(benchLine)
    }

    // MARK: 3. 28,000 Files in One Addon

    func test28000FilesInOneAddon() async throws {
        let src = root.appending(path: "src-mega")
        let addonDir = src.appending(path: "_forever_/Interface/AddOns/MegaAddon")
        let fm = FileManager.default
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = Data("x".utf8)
        // Spread across 28 subfolders of 1,000 files each.
        for s in 0..<28 {
            let sub = addonDir.appending(path: String(format: "part_%02d", s))
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            for f in 0..<1000 {
                try writeDated(payload, sub.path + String(format: "/f_%04d.ogg", f), t)
            }
        }

        (AddonSync.addonBatchFiles, AddonSync.addonBatchBytes, AddonSync.addonBatchLeast) = (1024, 32_000_000, 8)
        let run = try await runPush(source: src, includeAddons: true, includeSavedVariables: false)
        guard case .synced(_, let res) = run.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(res.copiedFiles, 28_000)
        XCTAssertLessThan(run.calls.count, 90, "expected <90 calls for 28k files in one addon, got \(run.calls.count)")
        // After file 0 creates MegaAddon, batches should target MegaAddon directly.
        XCTAssertGreaterThan(run.calls.filter { $0 == "copy to \(Self.addonsDir)/MegaAddon" }.count, 25)
        print("BENCH_ONE_ADDON: files=28000 calls=\(run.calls.count) mac_sec=\(String(format: "%.2f", run.seconds))")
    }

    // MARK: 4. Bad Names: Spaces, NFC/NFD Unicode, Case-Only Collisions, Deep Folders, Empty, & Oversized

    func testBadNamesSpacesUnicodeCaseDeepEmptyAndOversized() async throws {
        let src = root.appending(path: "src-names")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        (AddonSync.addonBatchFiles, AddonSync.addonBatchBytes, AddonSync.addonBatchLeast) = (20, 4096, 4)

        // Spaces, NFC & NFD Unicode, deep folder (16 levels), empty files, and oversized file (>4096 bytes).
        try writeSource(src, "_forever_/Interface/AddOns/My Cool Addon/sub dir/my file (1).lua", "space ok", date: t)
        try writeSource(src, "_forever_/Interface/AddOns/My Cool Addon/empty1.lua", "", date: t)
        try writeSource(src, "_forever_/Interface/AddOns/My Cool Addon/empty2.lua", "", date: t)
        try writeSource(src, "_forever_/Interface/AddOns/Caf\u{00E9} NFC/r\u{00E9}sum\u{00E9}.lua", "nfc ok", date: t)
        try writeSource(src, "_forever_/Interface/AddOns/Cafe\u{0301} NFD/re\u{0301}sume\u{0301}.lua", "nfd ok", date: t)
        let deepPath = (1...16).map { String(format: "d%02d", $0) }.joined(separator: "/")
        try writeSource(src, "_forever_/Interface/AddOns/DeepAddon/\(deepPath)/leaf.lua", "deep ok", date: t)
        for i in 0..<8 {
            try writeSource(src, "_forever_/Interface/AddOns/DeepAddon/f\(i).lua", "small \(i)", date: t)
        }
        try writeSource(src, "_forever_/Interface/AddOns/OversizedAddon/big.ogg", Data(repeating: 0x42, count: 6000), date: t)
        for i in 0..<6 {
            try writeSource(src, "_forever_/Interface/AddOns/OversizedAddon/s\(i).lua", "s\(i)", date: t)
        }

        // Force fake-devicectl to return NFD in directory listings while Mac has NFC!
        try setControl("unicode_form", "NFD")
        let run = try await runPush(source: src, includeAddons: true, includeSavedVariables: false)
        guard case .synced(_, let res) = run.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(res.copiedFiles, 21)
        // Oversized file went singly!
        XCTAssertTrue(run.calls.contains("copy to \(Self.addonsDir)/OversizedAddon/big.ogg"))
        XCTAssertEqual(try Data(contentsOf: device("Documents/_forever_/Interface/AddOns/OversizedAddon/big.ogg")).count, 6000)
        XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/My Cool Addon/empty1.lua"), "")
        XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/DeepAddon/\(deepPath)/leaf.lua"), "deep ok")
        XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/My Cool Addon/sub dir/my file (1).lua"), "space ok")

        // Case-only collision in the same Plan (as if scanned on a case-sensitive volume, staged into a
        // case-insensitive $TMPDIR): batching must split them so neither collides in staging.
        let caseSrc = root.appending(path: "src-case")
        try writeSource(caseSrc, "Interface/AddOns/CaseAddon/a.lua", "a", date: t)
        try writeSource(caseSrc, "Interface/AddOns/CaseAddon/b.lua", "b", date: t)
        let addonsRoot = caseSrc.appending(path: "Interface/AddOns")
        var syntheticCopies: [AddonSync.PlannedCopy] = []
        for i in 0..<10 {
            let name = i == 5 ? "Foo.lua" : (i == 6 ? "foo.lua" : "f\(i).lua")
            let backing = (i == 6) ? "b.lua" : "a.lua"
            syntheticCopies.append(AddonSync.PlannedCopy(
                source: addonsRoot.appending(path: "CaseAddon/\(backing)"),
                sourceRoot: addonsRoot,
                sourceRelativeComponents: ["CaseAddon", backing],
                destination: "\(Self.addonsDir)/CaseAddon/\(name)",
                displayName: "CaseAddon/\(name)",
                kind: .addon(name: "CaseAddon"),
                size: 1, replacing: 0, reason: .missing, sourceDate: t))
        }
        // Override sourceRelativeComponents for indices 5 & 6 to collide case-insensitively on a case-insensitive
        // staging dir while using distinct backing files? We test batch splitting directly: put 2 files with
        // identical lowercased relative components in the plan (only possible on case-sensitive source volumes);
        // our batcher must never stage both in the same batch directory!
        let copies = syntheticCopies
        let addonsDir = Self.addonsDir
        let seenBatches = Locked<[[String]]>([])
        let batcher = AddonSync.AddonFolderBatcher(
            presentDeviceFiles: [:],
            copyFolder: { dir, _, _ in
                let rels = (FileManager.default.enumerator(atPath: dir.path)?.compactMap { $0 as? String } ?? [])
                    .filter { $0.hasSuffix(".lua") }
                seenBatches.withLock { $0.append(rels) }
            },
            listFolder: { _, _ in
                var out: [String: (size: Int64, date: Date)] = [:]
                for c in copies {
                    let rel = String(c.destination.dropFirst(addonsDir.count + 1))
                    out[rel] = (1, t)
                }
                return out
            })
        let casePlan = AddonSync.Plan(
            flavor: .forever, copies: copies,
            skippedUnchangedAddons: 0, skippedUnchangedSavedVariables: 0,
            newerOnDestinationSavedVariablesCount: 0, changedAddonNames: ["CaseAddon"],
            scannedAddonNames: ["CaseAddon"], skippedProtectedAddons: [],
            resolvedSourceAccount: nil, resolvedTargetAccount: nil,
            targetDeviceAccountCount: 0, destinationHasEllesmereUI: false, destinationEllesmereDate: nil)
        let caseRes = try await AddonSync.executePush(
            plan: casePlan, folderBatcher: batcher,
            fetchFile: { _, _, _ in }, copyFile: { _, _, _ in })
        XCTAssertEqual(caseRes.copiedFiles, 10)
        // No single batch directory should ever contain two entries with the same lowercased path.
        for b in seenBatches.value {
            XCTAssertEqual(Set(b.map { $0.lowercased() }).count, b.count)
        }
    }

    // MARK: 5. File-over-Folder & Folder-over-File Collisions

    func testFileAndFolderCollisions() async throws {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)

        // 5a. Device has a folder `Collide/entry/old.lua`, Mac has regular file `Collide/entry`.
        let src1 = root.appending(path: "src-col1")
        for i in 0..<8 {
            try writeSource(src1, "_forever_/Interface/AddOns/Collide/f\(i).lua", "ok \(i)", date: t)
        }
        try writeSource(src1, "_forever_/Interface/AddOns/Collide/entry", "i am a file", date: t)
        try write(device("Documents/_forever_/Interface/AddOns/Collide/entry/old.lua"), data: Data("keep me".utf8))

        do {
            _ = try await runPush(source: src1)
            XCTFail("expected PartialFailure on file-over-folder collision")
        } catch let failure as AddonSync.PartialFailure {
            XCTAssertEqual(failure.failedLabel, "Collide/entry")
            // Existing file inside the folder must NOT be deleted!
            XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/Collide/entry/old.lua"), "keep me")
        }

        // 5b. Reverse: Device has regular file `Collide2/leaf`, Mac has `Collide2/leaf/child.lua`.
        let src2 = root.appending(path: "src-col2")
        for i in 0..<8 {
            try writeSource(src2, "_forever_/Interface/AddOns/Collide2/f\(i).lua", "ok \(i)", date: t)
        }
        try writeSource(src2, "_forever_/Interface/AddOns/Collide2/leaf/child.lua", "child", date: t)
        try write(device("Documents/_forever_/Interface/AddOns/Collide2/leaf"), data: Data("existing file".utf8))

        do {
            _ = try await runPush(source: src2)
            XCTFail("expected PartialFailure on folder-over-file collision")
        } catch let failure as AddonSync.PartialFailure {
            XCTAssertEqual(failure.failedLabel, "Collide2/leaf/child.lua")
            XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/Collide2/leaf"), "existing file")
        }
    }

    // MARK: 6. Missing Arrivals, Cut Files, Nested Folder, & Same-Size Date Skip

    func testMissingArrivalsCutFilesNestedAndFallback() async throws {
        let src = root.appending(path: "src-arrive")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<18 {
            try writeSource(src, "_forever_/Interface/AddOns/Pack/f\(String(format: "%02d", i)).lua",
                            "content \(String(format: "%02d", i))!", date: t)
        }
        try keepPhone()
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)

        for mode in ["lose f03", "cut f03", "lose ", "nested"] {
            try putPhoneBack()
            AddonSync.AddonJournal.Store.forget()
            try setControl("folder", mode)
            // Disable the temporary-domain pre-check here so we directly exercise post-batch verification
            // and fallback on Interface/AddOns/ itself.
            let run = try await runPush(source: src, useTemporaryTrial: false)
            guard case .synced(_, let res) = run.outcome else { return XCTFail("expected synced for \(mode)") }
            XCTAssertEqual(res.copiedFiles, 18, mode)
            for i in 0..<18 {
                let name = String(format: "f%02d.lua", i)
                XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/Pack/\(name)"),
                               "content \(String(format: "%02d", i))!", "\(mode) \(name)")
            }
            if mode == "lose " || mode == "nested" {
                // Disabled batching after first folder produced 0 arrivals.
                XCTAssertEqual(run.calls.filter { $0 == Self.folderCall || $0 == "copy to \(Self.addonsDir)/Pack" }.count, 1, mode)
            }
        }
        try setControl("folder", nil)

        // Same-size file with a newer date on Mac: if batch silently skips it (lose), date check catches it
        // and single-file fallback writes the new content!
        try writeSource(src, "_forever_/Interface/AddOns/Pack/f03.lua", "UPDATED 03!", date: t.addingTimeInterval(600))
        try setControl("folder", "lose f03")
        // Also add 10 more files so a batch runs.
        for i in 18..<28 {
            try writeSource(src, "_forever_/Interface/AddOns/Pack/f\(String(format: "%02d", i)).lua", "new \(i)", date: t)
        }
        let dateRun = try await runPush(source: src)
        guard case .synced(_, let dateRes) = dateRun.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(dateRes.copiedFiles, 11)
        XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/Pack/f03.lua"), "UPDATED 03!")
    }

    // MARK: 7. Existing Device Files Deleted by Folder Copy -> Stop & Fail Clearly

    func testExistingDeviceFilesDeletedByFolderStopsAndFails() async throws {
        let src = root.appending(path: "src-clear")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        // NewAddonA has 2 files and NewAddonB has 8 so batch 1 (4 files) spans both addons and
        // targets Interface/AddOns/, where SPKeyboard and OldAddon live.
        for i in 0..<2 {
            try writeSource(src, "_forever_/Interface/AddOns/NewAddonA/f\(String(format: "%02d", i)).lua", "newA \(i)", date: t)
        }
        for i in 0..<8 {
            try writeSource(src, "_forever_/Interface/AddOns/NewAddonB/f\(String(format: "%02d", i)).lua", "newB \(i)", date: t)
        }
        // Pre-existing protected addon & another addon on device.
        try write(device("Documents/_forever_/Interface/AddOns/SPKeyboard/SPKeyboard.lua"), data: Data("built-in".utf8))
        try write(device("Documents/_forever_/Interface/AddOns/OldAddon/keep.lua"), data: Data("keep".utf8))
        try keepPhone()
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)

        for mode in ["clear", "clear Something went wrong"] {
            try putPhoneBack()
            AddonSync.AddonJournal.Store.forget()
            try setControl("folder", mode)
            do {
                // Disable the temporary-domain pre-check here so we directly exercise Interface/AddOns/
                // post-batch loss detection (the temporary-domain trial is tested separately below).
                _ = try await runPush(source: src, useTemporaryTrial: false)
                XCTFail("expected existingFilesMissingAfterBatch for \(mode)")
            } catch let failure as AddonSync.PartialFailure {
                guard case AddonSync.SyncError.existingFilesMissingAfterBatch(let count) = failure.underlying else {
                    return XCTFail("expected existingFilesMissingAfterBatch, got \(failure.underlying)")
                }
                XCTAssertGreaterThanOrEqual(count, 2)
                XCTAssertTrue(failure.failureMessage.contains("aren't listed after a folder copy"), failure.failureMessage)
                XCTAssertTrue(pipeline.log.contains { $0.contains("aren't listed after a folder copy") })
            }
        }
    }

    // MARK: 8. Short Listing (Truncated Answer) Retries Once, Then Falls Back

    func testShortListingRetriesOnceThenFallsBack() async throws {
        let src = root.appending(path: "src-short")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<14 {
            try writeSource(src, "_forever_/Interface/AddOns/ShortPack/f\(String(format: "%02d", i)).lua", "short \(i)", date: t)
        }
        try keepPhone()
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)

        // Find the call number of the first post-batch listing.
        let probe = try await runPush(source: src)
        let firstListCall = try XCTUnwrap(probe.calls.firstIndex { $0.hasPrefix("info files " + Self.addonsDir) }) + 1

        // Single truncated listing -> retried once and healed cleanly with 0 extra single copies!
        try putPhoneBack()
        AddonSync.AddonJournal.Store.forget()
        try setControl("short", "\(firstListCall) \(firstListCall) f02")
        let healed = try await runPush(source: src)
        guard case .synced(_, let hRes) = healed.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(hRes.copiedFiles, 14)
        XCTAssertFalse(healed.calls.contains("copy to \(Self.addonsDir)/ShortPack/f02.lua"))

        // Persistent truncated listing (2 calls) -> f02 falls back to single-file copy and succeeds!
        try putPhoneBack()
        AddonSync.AddonJournal.Store.forget()
        try setControl("short", "\(firstListCall) \(firstListCall + 1) f02")
        let fallback = try await runPush(source: src)
        guard case .synced(_, let fRes) = fallback.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(fRes.copiedFiles, 14)
        XCTAssertTrue(fallback.calls.contains("copy to \(Self.addonsDir)/ShortPack/f02.lua"))
    }

    // MARK: 9. Drops Mid-Batch, Repeat-Drop Fallback, & Corrupt Same-Size/Date Recovery

    func testDropsMidBatchRetryRepeatDropFallbackAndCorruptSameSizeDate() async throws {
        let src = root.appending(path: "src-drop")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<16 {
            try writeSource(src, "_forever_/Interface/AddOns/DropPack/f\(String(format: "%02d", i)).lua",
                            "real-bytes-\(String(format: "%02d", i))", date: t)
        }
        try keepPhone()
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)

        // 9a. Transient drop mid-batch recovers automatically.
        try setControl("folder", "stop 2 Connection interrupted")
        let recovered = try await runPush(source: src, useTemporaryTrial: false)
        guard case .synced(_, let recRes) = recovered.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(recRes.copiedFiles, 16)
        XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/DropPack/f03.lua"), "real-bytes-03")

        // 9b. Exhausted drop mid-batch leaves f03 CORRUPT with exact same size and same mtime!
        try putPhoneBack()
        AddonSync.AddonJournal.Store.forget()
        let firstFolderCall = try XCTUnwrap(recovered.calls.firstIndex { $0 == "copy to \(Self.addonsDir)/DropPack" }) + 1
        try before(call: firstFolderCall, "printf 'stop-corrupt 2 Connection interrupted' > folder")
        try setControl("fault", "\(firstFolderCall + 1) \(firstFolderCall + 20) Connection interrupted")

        do {
            _ = try await runPush(source: src, useTemporaryTrial: false)
            XCTFail("expected drop PartialFailure")
        } catch let failure as AddonSync.PartialFailure {
            XCTAssertEqual(failure.completedFiles, 1) // only file 0 was confirmed before batch 1 dropped
            XCTAssertTrue((failure.underlying as? Signing.Problem)?.isConnectionDrop == true)
        }
        // Verify f03 on device really IS all zeros with exact same size & date as Mac!
        let corruptBytes = try Data(contentsOf: device("Documents/_forever_/Interface/AddOns/DropPack/f03.lua"))
        XCTAssertEqual(corruptBytes, Data(count: "real-bytes-03".utf8.count))
        let journal = AddonSync.AddonJournal.Store(udid: Self.phone).load()
        XCTAssertTrue(journal.batchDroppedBefore)
        XCTAssertTrue(journal.dirty.contains("\(Self.addonsDir)/DropPack/f03.lua"))

        // Next sync: f01, f02, and corrupt f03 were all dirty with matching size & date on device, so
        // each goes singly as empty+real (calls 3..8). Call 9 is the first folder batch (f04..f07):
        // drop all 4 of its retries (calls 9..16 including app checks) and verify it falls back to
        // single files (never stuck!) and overwrites corrupt f03 with real bytes!
        try setControl("folder", nil)
        try setControl("fault", "9 16 Connection interrupted") // drops on folder copy attempts
        let next = try await runPush(source: src, useTemporaryTrial: false)
        guard case .synced(_, let nextRes) = next.outcome else { return XCTFail("expected synced after fallback") }
        XCTAssertGreaterThanOrEqual(nextRes.copiedFiles, 13)
        // Corrupt file was overwritten with real bytes!
        XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/DropPack/f03.lua"), "real-bytes-03")
        XCTAssertEqual(next.calls.filter { $0 == "copy to \(Self.addonsDir)/DropPack/f03.lua" }.count, 2,
                       "expected empty-file + real-file copy for dirty same-size/date file")
        XCTAssertTrue(AddonSync.AddonJournal.Store(udid: Self.phone).load().isEmpty)

        // Third sync is completely up to date.
        let third = try await runPush(source: src)
        guard case .upToDate = third.outcome else { return XCTFail("expected upToDate") }
    }

    // MARK: 10. Symlinks, Special Files, Disappearing, & Changing Sources While Staging

    func testSymlinkSpecialFileDisappearingAndChangingDuringStaging() async throws {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)

        // 10a. Symlink swapped in after planning -> refused unwrapped!
        let outside = root.appending(path: "outside-secret.txt")
        try Data("SECRET".utf8).write(to: outside)
        let src1 = root.appending(path: "src-sym")
        for i in 0..<8 {
            try writeSource(src1, "_forever_/Interface/AddOns/SymPack/f\(i).lua", "ok \(i)", date: t)
        }
        let plan1 = try AddonSync.planMacToDevice(
            flavor: .forever, sourceRoot: src1, includeAddons: true, includeSavedVariables: false,
            keepDestinationUIScale: false, deviceFiles: [:])
        let targetFile = src1.appending(path: "_forever_/Interface/AddOns/SymPack/f3.lua")
        try FileManager.default.removeItem(at: targetFile)
        try FileManager.default.createSymbolicLink(at: targetFile, withDestinationURL: outside)
        let batcher = AddonSync.AddonFolderBatcher(
            presentDeviceFiles: [:],
            copyFolder: { _, _, _ in XCTFail("must not copy batch containing symlink") },
            listFolder: { _, _ in [:] })
        do {
            _ = try await AddonSync.executePush(plan: plan1, folderBatcher: batcher,
                                                fetchFile: { _, _, _ in }, copyFile: { _, _, _ in })
            XCTFail("expected symlinkRefused")
        } catch AddonSync.SyncError.symlinkRefused {}

        // 10b. Special file (FIFO) swapped in after planning -> unsupportedFileType unwrapped!
        try FileManager.default.removeItem(at: targetFile)
        XCTAssertEqual(mkfifo(targetFile.path, 0o600), 0)
        do {
            _ = try await AddonSync.executePush(plan: plan1, folderBatcher: batcher,
                                                fetchFile: { _, _, _ in }, copyFile: { _, _, _ in })
            XCTFail("expected unsupportedFileType")
        } catch AddonSync.SyncError.unsupportedFileType {}

        // 10c. File disappearing before staging -> PartialFailure!
        try FileManager.default.removeItem(at: targetFile)
        do {
            _ = try await AddonSync.executePush(plan: plan1, folderBatcher: batcher,
                                                fetchFile: { _, _, _ in }, copyFile: { _, _, _ in })
            XCTFail("expected PartialFailure for disappearing file")
        } catch let failure as AddonSync.PartialFailure {
            XCTAssertEqual(failure.completedFiles, 1)
            guard case AddonSync.SyncError.invalidSource = failure.underlying else {
                return XCTFail("expected invalidSource, got \(failure.underlying)")
            }
        }

        // 10d. File changing size/content after planning -> updated content arrives and verifies cleanly!
        try writeSource(src1, "_forever_/Interface/AddOns/SymPack/f3.lua", "longer updated content!", date: t.addingTimeInterval(30))
        let dev = fakeDevice
        let changedRes = try await AddonSync.executePush(
            plan: plan1,
            folderBatcher: AddonSync.AddonFolderBatcher(
                presentDeviceFiles: [:],
                copyFolder: { dir, dest, onDrop in try await dev.copy(dir, to: dest, onDrop: onDrop) },
                listFolder: { sub, onDrop in try await dev.files(in: sub, recursive: true, onDrop: onDrop) }),
            fetchFile: { p, d, onDrop in try await dev.fetch(p, to: d, onDrop: onDrop) },
            copyFile: { s, d, onDrop in try await dev.copy(s, to: d, onDrop: onDrop) })
        XCTAssertEqual(changedRes.copiedFiles, 8)
        XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/SymPack/f3.lua"), "longer updated content!")
    }

    // MARK: 11. Mac Full Disk & Device Full Disk

    func testMacDiskFullAndDeviceDiskFull() async throws {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)

        // 11a. Mac temp volume too small for a batch of 100 KB files, but big enough for 1 file at a time.
        let image = root.appending(path: "small-addon.dmg")
        let volume = root.appending(path: "small-addon-vol")
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        try TestShell.check("/usr/bin/hdiutil", ["create", "-size", "4m", "-fs", "HFS+", "-volname", "sp-addon-small", "-quiet", image.path], mergingStderr: true)
        try TestShell.check("/usr/bin/hdiutil", ["attach", image.path, "-mountpoint", volume.path, "-nobrowse", "-quiet"], mergingStderr: true)
        defer { _ = try? TestShell.check("/usr/bin/hdiutil", ["detach", volume.path, "-force", "-quiet"], mergingStderr: true) }

        let stageDir = volume.appending(path: "stage")
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        AddonSync.stagingBaseDirectory = stageDir

        let src = root.appending(path: "src-full")
        for i in 0..<14 {
            try writeSource(src, "_forever_/Interface/AddOns/FullPack/f\(String(format: "%02d", i)).dat",
                            Data(repeating: UInt8(i), count: 100_000), date: t)
        }
        let free = try XCTUnwrap(FileManager.default.attributesOfFileSystem(forPath: volume.path)[.systemFreeSize] as? NSNumber).intValue
        try Data(count: max(0, free - 650_000)).write(to: volume.appending(path: "filler"))

        let macFullRun = try await runPush(source: src)
        guard case .synced(_, let mfRes) = macFullRun.outcome else { return XCTFail("expected synced after Mac disk fallback") }
        XCTAssertEqual(mfRes.copiedFiles, 14)
        // Batch 1 (4 files = 400 KB) fit; Batch 2 (9 files = 900 KB) hit ENOSPC and fell back to single files!
        XCTAssertEqual(macFullRun.calls.filter { $0 == "copy to \(Self.addonsDir)/FullPack" }.count, 1)
        XCTAssertTrue(pipeline.log.contains { $0.contains("couldn't stage") })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stageDir.path), [])
        AddonSync.resetStagingBaseDirectory()

        // 11b. Device disk full partway through a batch -> falls back, fails cleanly, resumes once room freed.
        try FileManager.default.removeItem(at: device("Documents/_forever_"))
        AddonSync.AddonJournal.Store.forget()
        try setControl("room", "650000") // fits 6 files of 100 KB, fails on 7th
        do {
            _ = try await runPush(source: src)
            XCTFail("expected PartialFailure on device disk full")
        } catch let failure as AddonSync.PartialFailure {
            XCTAssertGreaterThanOrEqual(failure.completedFiles, 5)
            XCTAssertLessThan(failure.completedFiles, 14)
        }
        try setControl("room", nil)
        let resumed = try await runPush(source: src)
        guard case .synced(_, let resRes) = resumed.outcome else { return XCTFail("expected synced once room freed") }
        XCTAssertGreaterThan(resRes.copiedFiles, 0)
        for i in 0..<14 {
            let d = try Data(contentsOf: device("Documents/_forever_/Interface/AddOns/FullPack/f\(String(format: "%02d", i)).dat"))
            XCTAssertEqual(d, Data(repeating: UInt8(i), count: 100_000))
        }
    }

    // MARK: 12. Game Opened Mid-Sync, Cancellation, & Leftover Staging Cleanup

    func testGameOpenedDuringSyncCancellationAndLeftoverCleanup() async throws {
        let src = root.appending(path: "src-misc")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<18 {
            try writeSource(src, "_forever_/Interface/AddOns/PlayPack/f\(String(format: "%02d", i)).lua", "play \(i)", date: t)
        }
        try write(device("Documents/_forever_/Interface/AddOns/SPKeyboard/SPKeyboard.lua"), data: Data("v1".utf8))
        try keepPhone()
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)

        // 12a. Game opened mid-sync (writes pid & updates built-in SPKeyboard) during batch 1.
        let spkbPath = device("Documents/_forever_/Interface/AddOns/SPKeyboard/SPKeyboard.lua").path
        let pidPath = home.appending(path: "\(Self.phone)/pid").path
        try before(call: 7, "printf '1234' > '\(pidPath)'; printf 'v2-from-launcher' > '\(spkbPath)'")
        let midOpen = try await runPush(source: src)
        guard case .synced(_, let moRes) = midOpen.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(moRes.copiedFiles, 18)
        XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/SPKeyboard/SPKeyboard.lua"), "v2-from-launcher")

        // 12b. Cancellation during a batch propagates CancellationError, cleans staging, and next sync finishes.
        try putPhoneBack()
        AddonSync.AddonJournal.Store.forget()
        let started = home.appending(path: "cancel-started")
        try before(call: 7, "touch '\(started.path)'; sleep 1")
        let task = Task {
            try await self.runPush(source: src)
        }
        while !FileManager.default.fileExists(atPath: started.path) {
            try await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {}
        let afterCancel = try await runPush(source: src)
        guard case .synced = afterCancel.outcome else { return XCTFail("expected synced after cancel") }
        for i in 0..<18 {
            XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/PlayPack/f\(String(format: "%02d", i)).lua"), "play \(i)")
        }

        // 12c. Leftover dead-PID staging directories are cleaned up; live-PID and unrelated ones stay.
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let stageTest = root.appending(path: "stage-cleanup")
        try FileManager.default.createDirectory(at: stageTest, withIntermediateDirectories: true)
        AddonSync.stagingBaseDirectory = stageTest
        let id = UUID().uuidString
        let kept = ["sp-addonsync-push-\(getpid())-\(id)", "sp-addonsync-push-1-\(id)", "other-dir"]
        let dead = "sp-addonsync-push-\(gone.processIdentifier)-\(id)"
        for name in kept + [dead] {
            try FileManager.default.createDirectory(at: stageTest.appending(path: name), withIntermediateDirectories: true)
        }
        AddonSync.removeLeftoverPushStagingDirectories()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stageTest.path).sorted(), kept.sorted())
    }

    // MARK: 13. Temporary-Domain Merge Trial (Passes, Fails Safely on clear/nested/lose/error, Skipped When Small)

    func testTemporaryDomainTrialPassesFailsSafelyAndSkipsWhenSmall() async throws {
        let src = root.appending(path: "src-trial")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<12 {
            try writeSource(src, "_forever_/Interface/AddOns/TrialPack/f\(String(format: "%02d", i)).lua", "trial \(i)", date: t)
        }
        try write(device("Documents/_forever_/Interface/AddOns/SPKeyboard/SPKeyboard.lua"), data: Data("built-in".utf8))
        try write(device("Documents/_forever_/Interface/AddOns/OldAddon/keep.lua"), data: Data("keep".utf8))
        try keepPhone()
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)

        // 13a. Trial passes: 2 temp copies + 1 temp list, then folder batches run on Interface/AddOns.
        let passRun = try await runPush(source: src)
        guard case .synced(_, let passRes) = passRun.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(passRes.copiedFiles, 12)
        XCTAssertEqual(passRun.calls.filter { $0 == "copy to temp:trial" }.count, 2)
        XCTAssertEqual(passRun.calls.filter { $0 == "info files temp:trial -r" }.count, 1)
        XCTAssertGreaterThanOrEqual(passRun.calls.filter { $0 == "copy to \(Self.addonsDir)/TrialPack" }.count, 2)

        // 13b. clear, nested, lose, and temporary-domain error: Interface/AddOns is NEVER touched by a
        // folder copy, existing addons stay intact, and all 12 files sync singly without failing!
        for (control, value) in [("folder", "clear"), ("folder", "nested"), ("folder", "lose "), ("temp_error", "temporary domain unsupported")] {
            try putPhoneBack()
            AddonSync.AddonJournal.Store.forget()
            try setControl("folder", nil)
            try setControl("temp_error", nil)
            try setControl(control, value)
            let run = try await runPush(source: src)
            guard case .synced(_, let res) = run.outcome else { return XCTFail("expected single-file fallback success for \(control)=\(value)") }
            XCTAssertEqual(res.copiedFiles, 12, "\(control)=\(value)")
            // Zero folder copies to Interface/AddOns or TrialPack!
            XCTAssertFalse(run.calls.contains(Self.folderCall), "\(control)=\(value)")
            XCTAssertFalse(run.calls.contains("copy to \(Self.addonsDir)/TrialPack"), "\(control)=\(value)")
            // Existing device-only addons completely untouched!
            XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/SPKeyboard/SPKeyboard.lua"), "built-in", "\(control)=\(value)")
            XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/OldAddon/keep.lua"), "keep", "\(control)=\(value)")
            for i in 0..<12 {
                XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/TrialPack/f\(String(format: "%02d", i)).lua"), "trial \(i)")
            }
        }
        try setControl("folder", nil)
        try setControl("temp_error", nil)

        // 13c. Fewer files than a batch (4 files = 1 single + 3 remaining < addonBatchLeast=4): NO trial!
        try putPhoneBack()
        AddonSync.AddonJournal.Store.forget()
        let smallSrc = root.appending(path: "src-small-trial")
        for i in 0..<4 {
            try writeSource(smallSrc, "_forever_/Interface/AddOns/SmallPack/f\(i).lua", "s\(i)", date: t)
        }
        let smallRun = try await runPush(source: smallSrc)
        guard case .synced(_, let smallRes) = smallRun.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(smallRes.copiedFiles, 4)
        XCTAssertEqual(smallRun.calls.filter { $0.contains("temp:") }.count, 0, "must not run temporary trial when fewer files than a batch")
    }

    // MARK: 14. Two Short Listings of Existing File Then Full 3rd Listing Continues Without False Alarm

    func testTwoShortListingsThenFullOneContinues() async throws {
        let src = root.appending(path: "src-recheck")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<2 {
            try writeSource(src, "_forever_/Interface/AddOns/RecheckA/f\(i).lua", "a\(i)", date: t)
        }
        for i in 0..<8 {
            try writeSource(src, "_forever_/Interface/AddOns/RecheckB/f\(i).lua", "b\(i)", date: t)
        }
        try write(device("Documents/_forever_/Interface/AddOns/OldAddon/keep.lua"), data: Data("keep".utf8))
        try keepPhone()
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)

        let probe = try await runPush(source: src, useTemporaryTrial: false)
        let firstListCall = try XCTUnwrap(probe.calls.firstIndex { $0 == Self.listCall }) + 1

        // Two consecutive short listings omitting OldAddon, then 3rd listing returns full list -> succeeds!
        try putPhoneBack()
        AddonSync.AddonJournal.Store.forget()
        try setControl("short", "\(firstListCall) \(firstListCall + 1) OldAddon")
        let run = try await runPush(source: src, useTemporaryTrial: false)
        guard case .synced(_, let res) = run.outcome else { return XCTFail("expected synced after 3rd listing") }
        XCTAssertEqual(res.copiedFiles, 10)
        XCTAssertEqual(text("Documents/_forever_/Interface/AddOns/OldAddon/keep.lua"), "keep")
        // Verify 3 listings ran for batch 1 (first short, second short, and 3rd full after wait);
        // batch 2 only touches RecheckB (now present on device) so it lists RecheckB directly.
        XCTAssertEqual(run.calls.filter { $0 == Self.listCall }.count, 3)
    }

    // MARK: 15. Journal Cleanup: batchDroppedBefore Cleared After Good Batch & Deleted-Addon Dirty Pruned

    func testJournalClearsBatchDroppedAfterGoodBatchAndPrunesDeletedAddonDirty() async throws {
        let src = root.appending(path: "src-journal")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<12 {
            try writeSource(src, "_forever_/Interface/AddOns/KeepPack/f\(String(format: "%02d", i)).lua", "k\(i)", date: t)
        }
        (AddonSync.addonBatchFiles, AddonSync.addonBatchLeast) = (10, 4)

        let store = AddonSync.AddonJournal.Store(udid: Self.phone)
        let deletedForever = "\(Self.addonsDir)/DeletedAddon/gone.lua"
        let otherFlavor = "Documents/_retail_/Interface/AddOns/RetailAddon/stay.lua"
        store.save(AddonSync.AddonJournal(dirty: [deletedForever, otherFlavor], batchDroppedBefore: true))

        // Track whether batchDroppedBefore clears right after the first whole batch arrives.
        let clearedAfterFirstBatch = Locked(false)
        let batchCount = Locked(0)
        let run = try await runPush(source: src, onListFolder: { _, _ in
            let n = batchCount.withLock { $0 += 1; return $0 }
            if n == 2 {
                // By the time batch 2's listing runs, batch 1 arrived whole and cleared batchDroppedBefore.
                if !store.load().batchDroppedBefore {
                    clearedAfterFirstBatch.value = true
                }
            }
        })
        guard case .synced(_, let res) = run.outcome else { return XCTFail("expected synced") }
        XCTAssertEqual(res.copiedFiles, 12)
        XCTAssertTrue(clearedAfterFirstBatch.value, "batchDroppedBefore should clear after a batch arrives whole")

        let after = store.load()
        XCTAssertFalse(after.batchDroppedBefore)
        XCTAssertFalse(after.dirty.contains(deletedForever), "deleted addon dirty entry for synced flavor should be pruned")
        XCTAssertTrue(after.dirty.contains(otherFlavor), "other flavor's dirty entry must be preserved")

        // Also verify an up-to-date sync prunes a stale deleted-addon dirty entry for that flavor.
        store.save(AddonSync.AddonJournal(dirty: [deletedForever, otherFlavor], batchDroppedBefore: true))
        let upToDateRun = try await runPush(source: src)
        guard case .upToDate = upToDateRun.outcome else { return XCTFail("expected upToDate") }
        let afterUpToDate = store.load()
        XCTAssertFalse(afterUpToDate.batchDroppedBefore)
        XCTAssertFalse(afterUpToDate.dirty.contains(deletedForever))
        XCTAssertTrue(afterUpToDate.dirty.contains(otherFlavor))
    }

    // MARK: 16. Device.parseISO8601UTC Exact Parity With ISO8601DateFormatter

    func testParseISO8601UTCMatchesFormatterExactly() {
        let iso = ISO8601DateFormatter()
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        func formatterDate(_ s: String) -> Date? {
            isoFrac.date(from: s) ?? iso.date(from: s)
        }

        // 1. All 1,000 millisecond values (.000 ... .999).
        for ms in 0..<1000 {
            let s = String(format: "2026-12-28T23:59:59.%03dZ", ms)
            XCTAssertEqual(Device.parseISO8601UTC(s), formatterDate(s), s)
        }

        // 2. Leap days, year ends, epoch, and boundary dates.
        let edgeCases = [
            "1970-01-01T00:00:00Z",
            "1970-01-01T00:00:00.000Z",
            "1999-12-31T23:59:59Z",
            "1999-12-31T23:59:59.999Z",
            "2000-02-29T12:34:56Z",
            "2000-02-29T12:34:56.789Z",
            "2024-02-29T00:00:00.001Z",
            "2025-12-31T23:59:59Z",
            "2026-01-01T00:00:00.000Z",
            "2400-02-29T23:59:59.500Z",
        ]
        for s in edgeCases {
            XCTAssertEqual(Device.parseISO8601UTC(s), formatterDate(s), s)
        }

        // 3. 3,000 deterministic pseudo-random dates (whole-second and 3-digit millisecond forms).
        var rng: UInt64 = 0x51A5_410D_C0DE_1234
        func nextRand() -> UInt64 {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return rng >> 16
        }
        let calendar = Calendar(identifier: .gregorian)
        var utc = calendar
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        for i in 0..<3000 {
            let secs = Int64(nextRand() % 3_500_000_000) // 1970..2080
            let baseDate = Date(timeIntervalSince1970: Double(secs))
            let comps = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: baseDate)
            let s: String
            if i % 2 == 0 {
                let ms = Int(nextRand() % 1000)
                s = String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
                           comps.year!, comps.month!, comps.day!, comps.hour!, comps.minute!, comps.second!, ms)
            } else {
                s = String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
                           comps.year!, comps.month!, comps.day!, comps.hour!, comps.minute!, comps.second!)
            }
            XCTAssertEqual(Device.parseISO8601UTC(s), formatterDate(s), s)
        }

        // 4. Impossible dates fall back to ISO8601DateFormatter (which rolls over e.g. Feb 30 -> Mar 2),
        //    so `parseISO8601UTC(s) ?? formatterDate(s)` matches `formatterDate(s)` exactly.
        let impossible = [
            "2025-02-29T00:00:00Z",
            "2025-02-30T12:00:00.000Z",
            "1900-02-29T00:00:00Z",
            "2100-02-29T00:00:00Z",
            "2025-04-31T00:00:00Z",
            "2025-06-31T00:00:00.123Z",
            "2025-13-01T00:00:00Z",
            "2025-00-10T00:00:00Z",
            "2025-01-00T00:00:00Z",
            "2025-01-01T24:00:00Z",
        ]
        for s in impossible {
            XCTAssertNil(Device.parseISO8601UTC(s), s)
            XCTAssertEqual(Device.parseISO8601UTC(s) ?? formatterDate(s), formatterDate(s), s)
        }

        // 5. Non-3-digit fractional seconds must fall back to formatter (parseISO8601UTC returns nil).
        for s in ["2025-01-01T00:00:00.5Z", "2025-01-01T00:00:00.50Z", "2025-01-01T00:00:00.123456Z", "2025-01-01T00:00:00+02:00"] {
            XCTAssertNil(Device.parseISO8601UTC(s), "must fall back to ISO8601DateFormatter for \(s)")
        }
    }
}

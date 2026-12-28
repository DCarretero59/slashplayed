import XCTest

/// The CDN indexes sent a folder at a time (GameFiles.sendIndexes, Transfer.run), through Play against made-up
/// devices (PlayHarness). What a real devicectl does with a folder is assumed (fake-devicectl.py says what), and what
/// it might do instead is tried here: whatever that is, the device ends with what one call a file gives it.
@MainActor
final class IndexBatchTests: PlayHarness {
    private static let folder = "copy to " + GameFiles.indexFolder
    private static let listing = "info files " + GameFiles.indexFolder

    override func setUp() async throws {
        try await super.setUp()
        let limits = (GameFiles.indexBatchFiles, GameFiles.indexBatchBytes, GameFiles.indexBatchLeast)
        addTeardownBlock { @MainActor in
            (GameFiles.indexBatchFiles, GameFiles.indexBatchBytes, GameFiles.indexBatchLeast) = limits
        }
        (GameFiles.indexBatchFiles, GameFiles.indexBatchLeast) = (10, 4)
        if Self.joined != nil { return }
        copying(true)
        try await settle()
    }

    private nonisolated static func name(_ n: Int) -> String { String(format: "%02x", n) + String(repeating: "b", count: 30) + ".index" }
    private func onDevice(_ n: Int, on udid: String = PlayHarness.phone) -> String? { text("\(GameFiles.indexFolder)/\(Self.name(n))", on: udid) }

    /// New CDN indexes on the Mac, `count` of them from `first`, each of another size, and, with `patch`, a new
    /// archive after them, so a copy marker goes too.
    private func addIndexes(_ count: Int, from first: Int = 0, patch: Bool = true) throws {
        for n in first..<first + count {
            try write("mac/Data/indices/" + Self.name(n), "index \(n) " + String(repeating: "x", count: n))
        }
        if patch { try write("mac/Data/data/data.000", "build 1, patched", age: 80_000) }
    }

    private func singles(_ played: Played) -> Int { played.calls.filter { $0.hasPrefix(Self.folder + "/") }.count }

    /// Nothing under Documents/ but what the Mac has, each file whole.
    private func assertWhole(_ count: Int, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        for n in 0..<count {
            XCTAssertEqual(onDevice(n), "index \(n) " + String(repeating: "x", count: n), "\(message) \(n)", file: file, line: line)
        }
        XCTAssertEqual(text("Documents/Data/data/data.000"), "build 1, patched", message, file: file, line: line)
        XCTAssertNil(text("Library/spcopying.txt"), message, file: file, line: line)
        XCTAssertEqual(GameFiles.CopyJournal.Store(udid: Self.phone).load(), .init(), message, file: file, line: line)
    }

    /// The same device, dates and all, as with a call for each; and nothing left to do after.
    func testBatchesLeaveWhatSingleCallsDo() async throws {
        try addIndexes(33)
        try keepPhone()
        GameFiles.indexBatchFiles = 0
        let one = try await play()
        XCTAssertNil(one.failure)
        XCTAssertEqual(singles(one), 33)
        let right = try files(dates: true)
        assertWhole(33)

        try putPhoneBack()
        GameFiles.indexBatchFiles = 10
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(try files(dates: true), right)
        // One by itself, a small folder, two whole ones, and one of the last eight.
        XCTAssertEqual(singles(played), 1)
        XCTAssertEqual(played.count(Self.folder), 4)
        XCTAssertEqual(played.count(Self.listing), 4)
        // All before the marker, and the store after it.
        let marker = try XCTUnwrap(played.calls.firstIndex(of: "copy to " + GameFiles.copyMarker))
        XCTAssertLessThan(try XCTUnwrap(played.calls.lastIndex { $0.hasPrefix(Self.folder) }), marker)
        XCTAssertGreaterThan(try XCTUnwrap(played.calls.firstIndex(of: "copy to Documents/Data/data/data.000")), marker)
        XCTAssertTrue(pipeline.steps.contains { $0.detail?.contains("34 files") == true }, "\(pipeline.steps)")

        let after = try await play()
        XCTAssertEqual(after.calls, PlayTests.nothingToDo)
        // The folders made for them are gone from this Mac.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: GameFiles.stagingFolder.path).filter { $0.hasPrefix("indexes-") }, [])
    }

    func testAFewOrLargeOnesGoByThemselves() async throws {
        try addIndexes(4)
        let few = try await play()
        XCTAssertEqual(few.count(Self.folder), 0)
        XCTAssertEqual(singles(few), 4)
        // One over the limit alone, the rest around it together.
        try addIndexes(12, from: 4)
        try write("mac/Data/indices/" + Self.name(9), String(repeating: "x", count: 5000))
        GameFiles.indexBatchBytes = 4000
        let large = try await play()
        XCTAssertNil(large.failure)
        XCTAssertEqual(large.count(Self.folder), 2)
        XCTAssertEqual(singles(large), 2)
        XCTAssertEqual(onDevice(9)?.count, 5000)
    }

    /// Whatever a folder turns out to do on a device, without an error, no file is taken for sent.
    func testFilesThatDontArriveAreSentOneByOne() async throws {
        try addIndexes(31)
        try keepPhone()
        // (what goes wrong, the calls for one file each, the folders)
        for (what, alone, folders) in [("lose 05", 2, 4), ("cut 05", 2, 4), ("lose ", 31, 1), ("cut ", 31, 1), ("nested", 31, 1)] {
            try putPhoneBack()
            try self.folders(what)
            let played = try await play()
            XCTAssertNil(played.failure, what)
            XCTAssertTrue(played.launched, what)
            assertWhole(31, what)
            XCTAssertEqual(singles(played), alone, what)
            XCTAssertEqual(played.count(Self.folder), folders, what)
            XCTAssertTrue(pipeline.log.contains { $0.contains("didn't show up as they should") }, what)
            let after = try await play()
            XCTAssertEqual(after.calls, PlayTests.nothingToDo, what)
        }
    }

    /// Files a listing leaves out cost another question, and if it still does, a call each: never a wrong file.
    func testAListingThatLeavesSomeOut() async throws {
        try addIndexes(31)
        try keepPhone()
        let first = try await play().calls.firstIndex(of: Self.listing)! + 1
        for what in ["03", "none", "empty"] {
            for twice in [false, true] {
                try putPhoneBack()
                try short(first...first + (twice ? 1 : 0), what)
                let played = try await play()
                XCTAssertNil(played.failure, what)
                assertWhole(31, what)
                // One not listed goes by itself. With no answer at all the two known to be there (the first,
                // and the install's own) go again too, and no more folders do.
                XCTAssertEqual(singles(played), !twice ? 1 : what == "03" ? 2 : 33, "\(what) \(twice)")
            }
        }
    }

    /// One a stop left unsure is on the device at its right size already, so its size there doesn't say it came.
    func testAnUnsureOneOfTheRightSizeIsSentAgain() async throws {
        try addIndexes(31)
        try write(device("\(GameFiles.indexFolder)/\(Self.name(5))"), data: Data("half of 5xxxx".utf8), age: 500)
        XCTAssertEqual("half of 5xxxx".count, "index 5 xxxxx".count)
        var journal = GameFiles.CopyJournal()
        journal.markDirty([GameFiles.indexFolder + "/" + Self.name(5)])
        GameFiles.CopyJournal.Store(udid: Self.phone).save(journal)
        try folders("lose 05")
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(singles(played), 2)
        assertWhole(31)
    }

    /// A folder that fails for any reason but a drop: every file by itself for the rest of the copy.
    func testAFolderThatFailsIsSentOneByOne() async throws {
        try addIndexes(31)
        try keepPhone()
        let calls = try await play().calls
        let folder = calls.firstIndex(of: Self.folder)! + 1
        // The folder's own call; or its listing's, and then the two indexes known to be there go again too.
        for (first, alone) in [(folder, 31), (folder + 1, 33)] {
            try putPhoneBack()
            try fail(first...first + 2, "The operation couldn't be completed.")  // all of Device.retrying's tries
            let played = try await play()
            XCTAssertNil(played.failure)
            assertWhole(31)
            XCTAssertEqual(singles(played), alone)
            XCTAssertTrue(pipeline.log.contains { $0.contains("couldn't send 4 CDN indexes together") })
        }
    }

    /// The connection gone partway through a folder: tried again if it comes back, and otherwise the next Play sends
    /// that folder and the ones after it, and nothing a finished one had.
    func testADropMidway() async throws {
        try addIndexes(31)
        try keepPhone()
        let calls = try await play().calls
        let second = calls.indices.filter { calls[$0] == Self.folder }[1] + 1
        try putPhoneBack()
        try folders("stop 3 Connection interrupted")
        let back = try await play()
        XCTAssertNil(back.failure)
        XCTAssertEqual(singles(back), 1)
        XCTAssertEqual(back.count(Self.folder), 5)
        XCTAssertEqual(drops.value, [.retrying(nextAttempt: 2), .recovered(attempt: 2)])
        assertWhole(31)

        try putPhoneBack()
        try before(call: second, "echo 'stop 4 Connection interrupted' | tr -d '\\n' > folder")
        try fail(second + 1...second + 500, "Connection interrupted")
        let stopped = try await play()
        XCTAssertTrue(stopped.failure?.contains("Lost the connection") == true, stopped.failure ?? "")
        XCTAssertTrue(stopped.failure?.contains("5 of 32 files") == true, stopped.failure ?? "")
        let journal = GameFiles.CopyJournal.Store(udid: Self.phone).load()
        XCTAssertEqual(journal.copiedStamps.count, 5)
        XCTAssertEqual(journal.dirty, Set((5..<15).map { GameFiles.indexFolder + "/" + Self.name($0) }))
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertEqual(next.count(Self.folder), 3)  // of the 26 left, one by itself, 4, 10, 10, and the last one
        XCTAssertEqual(singles(next), 2)
        assertWhole(31)
    }

    /// Folders that never get through, each time as a drop: one Play stops, the next sends its files by themselves.
    func testFoldersThatAlwaysDropDontStopEveryPlay() async throws {
        try addIndexes(31)
        try keepPhone()
        let folder = try await play().calls.firstIndex(of: Self.folder)! + 1
        try putPhoneBack()
        try fail(folder...folder + 500, "Connection interrupted")
        let stopped = try await play()
        XCTAssertNotNil(stopped.failure)
        try fail(folder...folder + 7, "Connection interrupted")  // four tries, and the app list each drop asks for
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertEqual(singles(next), 30)
        assertWhole(31)
    }

    /// Every call of the copy fails once, as a drop or otherwise, and stays that way: the next Play makes it good.
    func testACopyCutShortAtEveryCall() async throws {
        try addIndexes(24)
        try keepPhone()
        let calls = try await play().calls
        let right = try files()
        let first = calls.firstIndex { $0.hasPrefix(Self.folder) }!, last = calls.lastIndex { $0.hasPrefix("copy to ") }!
        XCTAssertEqual(calls[first...last].filter { $0 == Self.folder }.count, 3)
        for n in first + 1...last + 1 {
            for text in ["Connection interrupted", "Something else went wrong"] {
                let what = "\(text) at \(calls[n - 1])"
                try putPhoneBack()
                try fail(n...n + 500, text)
                let stopped = try await play()
                XCTAssertNotNil(stopped.failure, what)
                XCTAssertFalse(stopped.launched, what)
                // Nothing the journal has as sent is missing or wrong.
                for (path, stamp) in GameFiles.CopyJournal.Store(udid: Self.phone).load().copiedStamps {
                    XCTAssertEqual(try? Data(contentsOf: device(path)).count, Int(stamp.size), "\(what): \(path)")
                }
                let next = try await play()
                XCTAssertNil(next.failure, what)
                XCTAssertEqual(try files(), right, what)
            }
        }
    }

    /// Cancelled while a folder goes: what earlier ones had stays, and the next Play finishes.
    func testACancel() async throws {
        try addIndexes(31)
        let started = home.appending(path: "started")
        // The first folder's call: the 12 of a Play with nothing to do, less the list and the lock, and one index.
        try before(call: PlayTests.nothingToDo.count - 2 + 2 + 2, "touch started; sleep 1")
        let played = try await play(during: {
            while self.pipeline.isBusy, !FileManager.default.fileExists(atPath: started.path) { try await Task.sleep(for: .milliseconds(2)) }
            self.pipeline.cancel()
        })
        XCTAssertFalse(played.launched)
        XCTAssertGreaterThan(played.count(Self.folder), 0, "\(played.calls)")
        let journal = GameFiles.CopyJournal.Store(udid: Self.phone).load()
        XCTAssertEqual(journal.dirty.count, 4)
        XCTAssertFalse(journal.copiedStamps.isEmpty)
        for path in journal.copiedStamps.keys { XCTAssertNotNil(text(path), path) }
        let next = try await play()
        XCTAssertNil(next.failure)
        assertWhole(31)
    }

    /// Battle.net replaces an index, deletes one, and adds one while their folder goes: planned again, as ever.
    func testBattleNetChangingThemMidway() async throws {
        try addIndexes(31)
        try keepPhone()
        let folder = try await play().calls.firstIndex(of: Self.folder)! + 1
        try putPhoneBack()
        let indices = mac.appending(path: "Data/indices").path
        try before(call: folder, """
            printf 'index 3 changed' > '\(indices)/\(Self.name(3))'
            rm '\(indices)/\(Self.name(5))'
            printf 'index 31 new' > '\(indices)/\(Self.name(31))'
            """)
        let quiet = GameFiles.quietPeriod
        GameFiles.quietPeriod = 0
        defer { GameFiles.quietPeriod = quiet }
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
        XCTAssertEqual(onDevice(3), "index 3 changed")
        XCTAssertEqual(onDevice(31), "index 31 new")
        XCTAssertEqual(onDevice(4), "index 4 xxxx")
        let next = try await play()
        XCTAssertEqual(next.calls, PlayTests.nothingToDo)
    }

    /// The window's progress: a drop shows while it's waited out, and each folder counts when it has arrived.
    func testProgress() async throws {
        let folder = root.appending(path: "progress")
        let copies = try (0..<15).map { n in
            let url = folder.appending(path: Self.name(n))
            try write(url, data: Data(count: 100))
            return GameFiles.Copy(source: url, destination: GameFiles.indexFolder + "/" + Self.name(n), size: 100, replacing: 0,
                                  sourceDate: GameFiles.fileStamp(url)?.date)
        }
        func drop(_ phase: Device.DropEvent.Phase) -> Device.DropEvent {
            .init(udid: Self.phone, noun: "iPhone", kind: .iPhone, operation: "a copy to the iPhone", attempt: 1, maxAttempts: 4, phase: phase)
        }
        let seen = Locked<[GameFiles.Transfer.Progress]>([])
        let result = try await GameFiles.Transfer.run(copies, tickInterval: .zero, onProgress: { p in seen.withLock { $0.append(p) } },
                                                      indexes: .init(send: { files, onDrop, onCommandStart in
            onCommandStart()
            onDrop(drop(.retrying(nextAttempt: 2)))
            onDrop(drop(.recovered(attempt: 2)))
        }, list: { _ in
            Dictionary(uniqueKeysWithValues: copies.map { ($0.source.lastPathComponent, ($0.size, $0.sourceDate!)) })
        }), copyFile: { _, _, _ in })
        XCTAssertEqual(result.copiedFiles, 15)
        XCTAssertEqual(result.copiedBytes, 1500)
        XCTAssertEqual(seen.value.map(\.completedFiles), [0, 1, 1, 1, 5, 5, 5, 15])
        XCTAssertEqual(seen.value.map { $0.retrying != nil }, [false, false, true, false, false, true, false, false])
        XCTAssertEqual(seen.value.map(\.sequence), Array(1...8))
        XCTAssertTrue(GameFiles.Transfer.progressDetail(seen.value[2], rate: 1).contains("trying again (2 of 4)"))
    }

    // MARK: A folder that deletes what the device had

    /// The device's folder emptied by a folder sent there: every index is there again when the copy is marked done,
    /// for a first copy, and for a patch whose plan left most of them alone.
    func testAFolderThatClearsTheDevices() async throws {
        try addIndexes(31)
        try keepPhone()
        for (what, had) in [("clear", 0), ("clear", 24), ("clear Something else went wrong", 24)] {
            let message = "\(what), \(had) there"
            try putPhoneBack()
            for n in 0..<had {
                try FileManager.default.copyItem(at: mac.appending(path: "Data/indices/" + Self.name(n)), to: device("\(GameFiles.indexFolder)/\(Self.name(n))"))
            }
            try folders(what)
            let played = try await play()
            XCTAssertNil(played.failure, message)
            XCTAssertTrue(played.launched, message)
            assertWhole(31, message)
            XCTAssertNotNil(text("\(GameFiles.indexFolder)/\(String(repeating: "a", count: 32)).index"), message)
            XCTAssertEqual(played.count(Self.folder), what == "clear" ? 1 : 3, message)  // or each of Device.retrying's tries
            let marker = try XCTUnwrap(played.calls.firstIndex(of: "copy to " + GameFiles.copyMarker))
            XCTAssertLessThan(try XCTUnwrap(played.calls.lastIndex { $0.hasPrefix(Self.folder) }), marker, message)
            XCTAssertTrue(pipeline.log.contains { $0.contains("that were on the device aren't listed") }, message)
            let next = try await play()
            XCTAssertEqual(next.calls, PlayTests.nothingToDo, message)
        }
        // And the connection drops each time: that Play stops, and the next one finishes.
        try putPhoneBack()
        for n in 0..<24 {
            try FileManager.default.copyItem(at: mac.appending(path: "Data/indices/" + Self.name(n)), to: device("\(GameFiles.indexFolder)/\(Self.name(n))"))
        }
        try folders("clear Connection interrupted")
        let stopped = try await play()
        XCTAssertNotNil(stopped.failure)
        try folders("clear Connection interrupted")
        let next = try await play()
        XCTAssertNil(next.failure)
        assertWhole(31)
    }

    /// A listing that only leaves out ones that were there costs a call for each, once.
    func testAListingWithoutTheOnesThere() async throws {
        try addIndexes(31)
        let first = try await play().calls.firstIndex(of: Self.listing)! + 1
        try addIndexes(12, from: 31, patch: false)
        try keepPhone()
        try short(first...first + 1, "0")
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(singles(played), 1 + 16 + 7)  // the first, those not listed, and the rest without folders
        assertWhole(43)
        let next = try await play()
        XCTAssertEqual(next.calls, PlayTests.nothingToDo)
    }

    // MARK: A full disk

    /// The device fills up partway through a folder: Play says what it says without folders, and finishes once
    /// there's room.
    func testTheDeviceFillsUp() async throws {
        try addIndexes(31)
        try keepPhone()
        let used = try FileManager.default.subpathsOfDirectory(atPath: device("Documents").path).reduce(0) { sum, path in
            var isFolder: ObjCBool = false
            let url = device("Documents/" + path)
            _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
            return try sum + (isFolder.boolValue ? 0 : Data(contentsOf: url).count)
        }
        var said: [String] = []
        for batch in [0, 10] {
            GameFiles.indexBatchFiles = batch
            try putPhoneBack()
            try room(used + 143)  // the first folder, some of the second, and part of a file
            let full = try await play()
            said.append(try XCTUnwrap(full.failure))
            XCTAssertFalse(full.launched)
            XCTAssertEqual(full.count(Self.folder) > 0, batch > 0)
            for (path, stamp) in GameFiles.CopyJournal.Store(udid: Self.phone).load().copiedStamps {
                XCTAssertEqual(try Data(contentsOf: device(path)).count, Int(stamp.size), path)
            }
            try room(nil)
            let next = try await play()
            XCTAssertNil(next.failure)
            assertWhole(31)
        }
        XCTAssertEqual(said[0], said[1])
        XCTAssertTrue(said[0].contains("copied before the failure and won't be copied again"), said[0])
    }

    /// The Mac's temporary folder on a small volume without clones: folders go while their copies fit there, and
    /// then every file goes by itself, from where it is.
    func testTheMacFillsUp() async throws {
        let image = root.appending(path: "small.dmg"), volume = root.appending(path: "small")
        try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
        try TestShell.check("/usr/bin/hdiutil", ["create", "-size", "4m", "-fs", "HFS+", "-volname", "sp-small", "-quiet", image.path], mergingStderr: true)
        try TestShell.check("/usr/bin/hdiutil", ["attach", image.path, "-mountpoint", volume.path, "-nobrowse", "-quiet"], mergingStderr: true)
        defer { _ = try? TestShell.check("/usr/bin/hdiutil", ["detach", volume.path, "-force", "-quiet"], mergingStderr: true) }
        GameFiles.stagingFolder = volume.appending(path: "staging")
        for n in 0..<31 { try write(mac.appending(path: "Data/indices/" + Self.name(n)), data: Data(repeating: UInt8(n), count: 100_000)) }
        // Room for the first folder's copies and not the second's.
        let free = try XCTUnwrap(FileManager.default.attributesOfFileSystem(forPath: volume.path)[.systemFreeSize] as? NSNumber).intValue
        try Data(count: free - 700_000).write(to: volume.appending(path: "filler"))
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(played.count(Self.folder), 1)
        XCTAssertEqual(singles(played), 1 + 26)
        XCTAssertTrue(pipeline.log.contains { $0.contains("couldn't send 10 CDN indexes together") }, pipeline.log.joined(separator: "\n"))
        for n in 0..<31 { XCTAssertEqual(try Data(contentsOf: device("\(GameFiles.indexFolder)/\(Self.name(n))")), Data(repeating: UInt8(n), count: 100_000)) }
        XCTAssertEqual(try leftovers(), [])
        let next = try await play()
        XCTAssertEqual(next.calls, PlayTests.nothingToDo)
    }

    // MARK: A killed companion

    private func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: GameFiles.stagingFolder.path).filter { $0.hasPrefix("indexes-") }
    }

    /// The companion killed around a folder's calls, for real: another process plays, and SIGKILL ends it.
    func testAKilledCompanion() async throws {
        try addIndexes(31)
        try keepPhone()
        for (when, call) in [("before", Self.folder), ("during", Self.folder), ("after", Self.folder), ("before", Self.listing), ("after", Self.listing)] {
            let what = "\(when) \(call)"
            try putPhoneBack()
            try await playUntilKilled(when, 2, call, test: "testPlayInAnotherProcess")
            // Only the first index and the first folder count as sent; the second folder is unsure.
            let journal = GameFiles.CopyJournal.Store(udid: Self.phone).load()
            XCTAssertEqual(Set(journal.copiedStamps.keys), Set((0..<5).map { GameFiles.indexFolder + "/" + Self.name($0) }), what)
            XCTAssertEqual(journal.dirty, Set((5..<15).map { GameFiles.indexFolder + "/" + Self.name($0) }), what)
            XCTAssertEqual(try leftovers().count, call == Self.folder ? 1 : 0, what)
            let next = try await play()
            XCTAssertNil(next.failure, what)
            assertWhole(31, what)
            XCTAssertEqual(try leftovers(), [], what)
            let last = try await play()
            XCTAssertEqual(last.calls, PlayTests.nothingToDo, what)
        }
    }

    /// The Play testAKilledCompanion kills.
    func testPlayInAnotherProcess() async throws {
        try XCTSkipIf(Self.joined == nil, "only for testAKilledCompanion")
        try await play()
    }

    /// Only this app's folders go, and only once their companion has.
    func testOnlyLeftoverFoldersAreDeleted() throws {
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let id = UUID().uuidString
        let kept = ["indexes-\(getpid())-\(id)", "indexes-1-\(id)", "indexes-\(gone.processIdentifier)", "indexes-\(gone.processIdentifier)-\(id)x", "indexes-mine", "config-ab"]
        for name in kept + ["indexes-\(gone.processIdentifier)-\(id)"] {
            try write(GameFiles.stagingFolder.appending(path: name + "/indices/a.index"), data: Data())
        }
        GameFiles.removeLeftoverIndexFolders()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: GameFiles.stagingFolder.path).filter { $0.hasPrefix("indexes-") || $0 == "config-ab" }.sorted(), kept.sorted())
    }

    func testTwoGames() async throws {
        games([.classicEra, .anniversary])
        try installOnMac([.classicEra, .anniversary], build: 1)
        try addIndexes(31)
        _ = try await GameInstall.read()
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(played.count(Self.folder), 4)
        assertWhole(31)
    }

    /// With copying off none of them go; a copy that stopped is finished anyway, in batches too.
    func testCopyingOff() async throws {
        try addIndexes(31)
        try keepPhone()
        copying(false)
        let off = try await play()
        XCTAssertNil(off.failure)
        XCTAssertEqual(off.calls.filter { $0.hasPrefix(Self.folder) }, [])
        try putPhoneBack()
        try write(device(GameFiles.copyMarker), data: Data("copying\n".utf8))
        let finishing = try await play()
        XCTAssertNil(finishing.failure)
        XCTAssertEqual(finishing.count(Self.folder), 4)
        assertWhole(31)
    }

    /// The calls of a first copy with as many indexes as a real store has, and of one after a patch, both ways, with
    /// the limits as shipped. Opt-in (TEST_RUNNER_SP_COUNT_CALLS=1): a call a file is a minute or two here.
    func testCallsOfARealStoresIndexes() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SP_COUNT_CALLS"] == "1")
        (GameFiles.indexBatchFiles, GameFiles.indexBatchLeast) = (128, 8)
        func add(_ range: Range<Int>) throws {
            for n in range { try write("mac/Data/indices/" + String(format: "%04x", n) + String(repeating: "c", count: 28) + ".index", "index \(n)") }
        }
        try keepPhone()
        for (what, range) in [("first copy", 0..<1509), ("after a patch", 1509..<1545)] {
            try add(range)
            if what == "after a patch" { try keepAgain() }
            var results: [[String: String]] = []
            for batch in [0, 128] {
                try putPhoneBack()
                GameFiles.indexBatchFiles = batch
                let played = try await play()
                XCTAssertNil(played.failure)
                results.append(try files(dates: true))
                print("CALLS \(what), \(batch == 0 ? "one by one" : "batched"): \(played.calls.count) calls, \(played.calls.filter { $0.contains(GameFiles.indexFolder) }.count) for the indexes, \(String(format: "%.1f", played.seconds)) s here")
            }
            XCTAssertEqual(results[0], results[1])
        }
    }

    /// The phone as it is now is the one put back from here on.
    private func keepAgain() throws {
        try FileManager.default.removeItem(at: root.appending(path: "kept"))
        try keepPhone()
    }
}

import CryptoKit
import XCTest

/// A Play whose copy doesn't fit on the device (Pipeline.checkSpace): the store that's there loses nothing, whatever the
/// launcher deletes at its next start, and what the message says to do works.
@MainActor
final class NoRoomTests: PlayHarness {
    private typealias Store = SyntheticGameStore
    private let era = Flavor.classicEra, tbc = Flavor.anniversary, mop = Flavor.classic
    private var made: Store!
    private var phone: Device { Device(name: Self.phone, udid: Self.phone, kind: .iPhone) }
    private var store: URL { device("Documents/Data/data") }
    private let list = "Library/spdelete.txt"

    override func setUp() async throws {
        try await super.setUp()
        copying(true)
        let savings = GameStoreCompactor.defaultMinSavingsBytes
        let disk = GameStoreCompactor.defaultDisk
        GameStoreCompactor.defaultMinSavingsBytes = 0  // The indexes alone outweigh what so small a store saves.
        addTeardownBlock { @MainActor in
            GameStoreCompactor.defaultMinSavingsBytes = savings
            GameStoreCompactor.defaultDisk = disk
            Pairing.space = { 900_000_000_000 }
        }
        // Each game's blocks in archives of its own, so unticking one frees some.
        made = try Store(root: root.appending(path: "made"), seed: 7, foreverBytes: 300_000, archiveCap: 100_000, apart: true)
    }

    /// The three games' blocks mixed in every archive, as Battle.net leaves them: compacting pays, and needs fewer archives.
    private func mixed() throws {
        made = try Store(root: root.appending(path: "mixed"), seed: 7, foreverBytes: 300_000, archiveCap: 100_000, three: true)
        phone.setCompactsGameFiles(true)
        let cap = GameStoreCompactor.defaultMaxArchiveBytes
        GameStoreCompactor.defaultMaxArchiveBytes = 100_000
        addTeardownBlock { GameStoreCompactor.defaultMaxArchiveBytes = cap }
    }

    /// The Mac's install, and the games ticked for the phone.
    private func use(_ onMac: [Flavor], ticked: [Flavor], build: Int = 1) async throws {
        let all: [(flavor: Flavor, product: String, build: Int)] = [(era, Store.forever, build), (tbc, Store.retail, 3), (mop, Store.third, 5)]
        try await useStore(made, all.filter { onMac.contains($0.flavor) })
        games(ticked)
        try await openCompanion()
    }

    /// Leaves the phone room for `bytes` more than it holds now: what's deleted there makes more.
    private func reportFree(_ bytes: Int64) throws {
        let data = home.appending(path: "\(Self.phone)/data/Documents")
        let used: @Sendable () -> Int64 = {
            var sum: Int64 = 0
            for case let url as URL in FileManager.default.enumerator(at: data, includingPropertiesForKeys: [.fileSizeKey]) ?? .init() {
                sum += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
            return sum
        }
        // Less the 10 GB the launcher's figures add, plus the 2 GB the companion leaves free.
        let before = used()
        Pairing.space = { bytes + before - used() - 10_000_000_000 + 2_000_000_000 }
    }

    /// What of `blocks` the game wouldn't find on the phone, as it looks: through each bucket's newest index.
    private func lost(_ blocks: [Store.Block]) throws -> Int {
        let index = try GameStore.readIndexes(device("Documents"))
        return try blocks.filter { b in
            guard let at = index[b.prefix], let h = try? FileHandle(forReadingFrom: store.appending(path: String(format: "data.%03d", at.archive))) else { return true }
            defer { try? h.close() }
            try h.seek(toOffset: UInt64(at.offset))
            var block = try h.read(upToCount: Int(at.size)) ?? Data()
            guard block.count == Int(at.size) else { return true }
            if block.prefix(4) != Data("BLTE".utf8) { block = Data(block.dropFirst(30)) }
            return Array(Insecure.MD5.hash(data: block.prefix(12 + 24 * 2))) != b.key
        }.count
    }

    private func indexes() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: store.path).filter { $0.hasSuffix(".idx") }.sorted() }

    /// Plays without the room, then opens Slashplayed on the phone, which must leave `blocks` and the indexes there.
    @discardableResult
    private func playWithoutRoom(keeping blocks: [Store.Block], file: StaticString = #filePath, line: UInt = #line) async throws -> Played {
        XCTAssertEqual(try lost(blocks), 0, file: file, line: line)
        let before = try indexes()
        let played = try await play()
        XCTAssertFalse(played.launched, file: file, line: line)
        XCTAssertEqual(played.failure?.contains("more on the"), true, played.failure ?? "it fit", file: file, line: line)
        XCTAssertFalse(played.calls.contains { $0.hasPrefix("copy to Documents/") }, file: file, line: line)
        XCTAssertNil(text(GameFiles.copyMarker), file: file, line: line)
        try openOnPhone()
        let gone = Set(before).subtracting(try indexes())
        XCTAssertEqual(gone.count, 0, "indexes deleted: \(gone.sorted())", file: file, line: line)
        XCTAssertEqual(try lost(blocks), 0, "of \(blocks.count) blocks", file: file, line: line)
        return played
    }

    private func firstCopy() async throws {
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
    }

    func testAPatchKeepsTheOldIndexes() async throws {
        try await use([era], ticked: [era])
        try await firstCopy()
        let old = made.wanted()
        try made.patch(bytes: 150_000)
        try await use([era], ticked: [era], build: 2)
        try reportFree(0)
        try await playWithoutRoom(keeping: old)
    }

    func testAWholeStoreToBeCompactedKeepsItsArchives() async throws {
        try mixed()
        phone.setCompactsGameFiles(false)
        try await use([era, tbc], ticked: [era])
        try await firstCopy()
        phone.setCompactsGameFiles(true)
        try reportFree(0)
        try await playWithoutRoom(keeping: made.wanted())
        XCTAssertTrue(pipeline.log.contains { $0.contains("compacted store for") }, "nothing was compacted")
    }

    func testAnArchiveOnlyTheOldIndexesUseIsKept() async throws {
        phone.setCompactsGameFiles(false)
        try await use([era, tbc], ticked: [era])
        try await firstCopy()
        let old = made.wanted()
        try made.vacate(1)
        XCTAssertFalse(made.wanted().contains { $0.archive == 1 })
        try await use([era, tbc], ticked: [era], build: 2)
        try reportFree(0)
        try await playWithoutRoom(keeping: old)
    }

    /// The compacted store with its unused blocks doesn't fit, nor does one packed again.
    func testACompactedStoreThatDoesntFitEitherWay() async throws {
        try mixed()
        try await use([era, tbc], ticked: [era])
        try await firstCopy()
        let old = made.wanted()
        try made.patch(bytes: 20_000)
        try await use([era, tbc], ticked: [era], build: 2)
        // Less than anything new takes.
        try reportFree(-1_000_000)
        try await playWithoutRoom(keeping: old)
        XCTAssertTrue(pipeline.log.contains { $0.contains("so it's packed again") }, "nothing was kept")
        try reportFree(10_000_000)
        try await firstCopy()
        XCTAssertEqual(try lost(made.wanted()), 0)
    }

    /// An earlier list is replaced by an empty one, though nothing is copied.
    func testAnEarlierListDoesntStay() async throws {
        try await use([era], ticked: [era])
        try await firstCopy()
        let old = made.wanted()
        try made.patch(bytes: 150_000)
        try await use([era], ticked: [era], build: 2)
        try reportFree(0)
        try write(device(list), data: Data("Documents/Data/data/data.000\n".utf8))
        try await playWithoutRoom(keeping: old)
        // Not in any listing.
        try write(device(list), data: Data("Documents/Data/data/data.000\n".utf8))
        try short(1...500, "spdelete")
        try await playWithoutRoom(keeping: old)
    }

    // MARK: What the message says to do

    /// One game for another, in two steps: untick the new one, play, tick it again.
    private func untickPlayTick() async throws {
        games([era])
        try await openCompanion()
        try await firstCopy()
        XCTAssertEqual(try lost(made.wanted()), 0)
        games([era, mop])
        try await openCompanion()
        try await firstCopy()
        XCTAssertEqual(try lost(made.wanted() + made.wanted(Store.third)), 0)
        XCTAssertNil(text(GameFiles.copyMarker))
    }

    func testUntickPlayTickMakesRoom() async throws {
        phone.setCompactsGameFiles(false)
        try await use([era, tbc, mop], ticked: [era, tbc])
        try await firstCopy()
        games([era, mop])
        try await openCompanion()
        try reportFree(60_000)
        try await playWithoutRoom(keeping: made.wanted())
        try await untickPlayTick()
    }

    /// A compacted store is replaced archive by archive, so what an unticked game took is counted already: it isn't said
    /// that unticking makes room for the new one, only that the others then play.
    func testNoRoomInACompactedStore() async throws {
        try mixed()
        try await use([era, tbc, mop], ticked: [era])
        try await firstCopy()
        games([era, mop])
        try await openCompanion()
        try reportFree(20_000)
        let played = try await playWithoutRoom(keeping: made.wanted())
        XCTAssertEqual(played.failure?.contains("or untick a game in Settings"), true, played.failure ?? "")
        XCTAssertEqual(played.failure?.contains("games you unticked"), false, played.failure ?? "")
        games([era])
        try await openCompanion()
        try await firstCopy()
        try reportFree(10_000_000)
        try await untickPlayTick()
    }

    /// The only game changed for another, which nothing can be unticked for: with the Mac's own indexes on the phone, the
    /// old one's archives go when Slashplayed is opened, and the new one fits.
    func testOpeningSlashplayedMakesRoom() async throws {
        phone.setCompactsGameFiles(false)
        try await use([era, tbc], ticked: [tbc])
        try await firstCopy()
        games([era])
        try await openCompanion()
        try reportFree(60_000)
        let shared = Set(made.wanted().map(\.archive))
        let played = try await playWithoutRoom(keeping: made.wanted(Store.retail).filter { shared.contains($0.archive) })
        XCTAssertEqual(played.failure?.contains("is freed when Slashplayed next opens there: open it on the iPhone, then press Play here again"), true, played.failure ?? "")
        try await firstCopy()
        XCTAssertEqual(try lost(made.wanted()), 0)
    }

    /// The same, with anything about the store on the phone not the Mac's: nothing is deleted, and doing what the message
    /// says makes the room.
    func testNothingIsFreedFromAnotherStore() async throws {
        phone.setCompactsGameFiles(false)
        try await use([era, tbc, mop], ticked: [era, tbc])
        try await firstCopy()
        try keepPhone()
        let all = made.wanted() + made.wanted(Store.retail), index = try indexes()[4]
        let info = "Documents/.build.info", rows = try XCTUnwrap(text(info))
        let spoil: [(String, () throws -> Void)] = [
            ("an index of the game's own", { try self.write(self.store.appending(path: "0000000001.idx"), data: Data("old".utf8)) }),
            ("an index that isn't the Mac's", {
                let h = try FileHandle(forWritingTo: self.store.appending(path: index))
                try h.seekToEnd()
                try h.write(contentsOf: Data([0]))
                try h.close()
            }),
            ("another build of a ticked game", {
                let key = try XCTUnwrap(GameStore.BuildInfo(rows)?.byProduct[self.era.product]?["Build Key"])
                try self.write(self.device(info), data: Data(rows.replacingOccurrences(of: key, with: String(repeating: "ab", count: 16)).utf8), age: 0)
            }),
            ("a copy that stopped", { try self.write(self.device(GameFiles.copyMarker), data: Data(GameFiles.copyMarkerCopying.utf8)) }),
        ]
        games([era, mop])
        try await openCompanion()
        for (what, change) in [("", {})] + spoil {
            try putPhoneBack()
            try change()
            try reportFree(60_000)
            let played = try await play()
            XCTAssertEqual(played.failure?.contains("more on the"), true, what)
            XCTAssertEqual(pipeline.pendingFree > 0, what.isEmpty, what)
            try? openOnPhone()
            if !what.isEmpty { XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.path).filter { $0.hasPrefix("data.") }.count, Set(all.map(\.archive)).count, what) }
            guard !what.isEmpty else { continue }
            XCTAssertEqual(played.failure?.contains("untick the game you just added too and press Play"), true, "\(what): \(played.failure ?? "")")
            try await untickPlayTick()
            games([era, mop])
            try await openCompanion()
        }
    }

    // MARK: A list from an earlier sync

    /// The phone with both games' store, a list on it that names one's archives (it was unticked, and Slashplayed hasn't
    /// been opened there since), and that game ticked again, with a patch of the other to copy.
    private func listWaits() async throws -> (old: [Store.Block], new: [Store.Block]) {
        phone.setCompactsGameFiles(false)
        try await use([era, tbc], ticked: [era, tbc])
        try await firstCopy()
        games([era])
        try await openCompanion()
        let unticked = try await play { $0.copyGameFiles() }
        XCTAssertNil(unticked.failure)
        XCTAssertEqual(text(list)?.contains("Documents/Data/data/data."), true,
                       "the list: \(text(list) ?? "none")\nthe calls:\n\(unticked.calls.joined(separator: "\n"))")
        let old = made.wanted()
        try made.patch(bytes: 40_000)
        try await use([era, tbc], ticked: [era, tbc], build: 2)
        try keepPhone()
        kept = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.contains(Self.phone) }
        return (old, made.wanted() + made.wanted(Store.retail))
    }
    private var kept: [String: Any] = [:]

    /// The phone and what this Mac remembers of it, as listWaits left them.
    private func again() throws {
        try putPhoneBack()
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.contains(Self.phone) { UserDefaults.standard.removeObject(forKey: key) }
        for (key, value) in kept { UserDefaults.standard.set(value, forKey: key) }
    }

    /// The calls of a whole copy from there, from its first look at the phone's files to its last file: every third of
    /// them, from `part`, as the tests that go through them take a while.
    private func calls(_ part: Int) async throws -> [Int] {
        let whole = try await play { $0.copyGameFiles() }
        XCTAssertNil(whole.failure)
        let first = try XCTUnwrap(whole.calls.firstIndex(of: "info files Documents -r"))
        let last = try XCTUnwrap(whole.calls.lastIndex { $0.hasPrefix("copy to ") })
        return stride(from: first + part, through: last, by: 3).map { $0 + 1 }
    }

    /// The copy stops before any of its calls, and Slashplayed is opened on the phone, which acts on the list there
    /// first, whatever the marker says and with no game picked.
    private func stops(_ part: Int) async throws {
        let (old, new) = try await listWaits()
        for n in try await calls(part) {
            try again()
            try fail(n...(n + 500), "Something else went wrong")
            let stopped = try await play { $0.copyGameFiles() }
            XCTAssertNotNil(stopped.failure, "\(n)")
            let marker = text(GameFiles.copyMarker)
            try? openOnPhone()
            if marker == GameFiles.copyMarkerDone { XCTAssertEqual(try lost(new), 0, "\(n): said to be done") }
            if marker == nil { XCTAssertEqual(try lost(old), 0, "\(n): not begun") }
            let next = try await play()
            XCTAssertNil(next.failure, "\(n)")
            XCTAssertTrue(next.launched, "\(n)")
            XCTAssertEqual(try lost(new), 0, "\(n)")
        }
    }
    func testACopyThatStopsOverAnEarlierList1() async throws { try await stops(0) }
    func testACopyThatStopsOverAnEarlierList2() async throws { try await stops(1) }
    func testACopyThatStopsOverAnEarlierList3() async throws { try await stops(2) }

    /// Slashplayed is opened on the phone while the copy goes on.
    private func opens(_ part: Int) async throws {
        let (_, new) = try await listWaits()
        // Another Mac's list, which this one knows of only from the listing.
        if part == 2 { XCTAssertNotNil(kept.removeValue(forKey: GameFiles.deleteListKey(Self.phone))) }
        for n in try await calls(part) {
            try again()
            try before(call: n, "./devicectl devicectl device process launch --device \(Self.phone) >/dev/null 2>&1; true")
            let played = try await play { $0.copyGameFiles() }
            XCTAssertNil(played.failure, "\(n)")
            XCTAssertNotEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying)
            try openOnPhone()
            XCTAssertEqual(try lost(new), 0, "\(n)")
        }
    }
    func testOpeningSlashplayedDuringACopyOverAnEarlierList1() async throws { try await opens(0) }
    func testOpeningSlashplayedDuringACopyOverAnEarlierList2() async throws { try await opens(1) }
    func testOpeningSlashplayedDuringACopyOverAnEarlierList3() async throws { try await opens(2) }

    // MARK: Not enough free space on this Mac to compact

    /// Short of space on this Mac on a first copy: stops before copying anything, then packs and finishes once space is freed.
    func testMacShortOfSpaceOnFirstCopyStopsAndThenRecovers() async throws {
        try mixed()
        try await use([era, tbc], ticked: [era])
        var disk = GameStoreCompactor.Disk()
        disk.freeBytes = { _ in 1_000 }
        GameStoreCompactor.defaultDisk = disk

        let stopped = try await play()
        XCTAssertFalse(stopped.launched)
        let failure = try XCTUnwrap(stopped.failure)
        XCTAssertTrue(failure.contains("Not enough free space on this Mac"), failure)
        XCTAssertTrue(failure.contains("free on this Mac"), failure)
        XCTAssertTrue(failure.contains("Free space on this Mac and press Play again"), failure)
        XCTAssertTrue(failure.contains("Copy Game Files from This Mac"), failure)
        XCTAssertTrue(failure.contains("Compact Shared Game Files"), failure)
        XCTAssertFalse(stopped.calls.contains { $0.hasPrefix("copy to Documents/Data/data/") }, "\(stopped.calls)")
        XCTAssertNil(text(GameFiles.copyMarker))

        // Space freed on this Mac: Play packs and finishes.
        GameStoreCompactor.defaultDisk = GameStoreCompactor.Disk()
        try await firstCopy()
        XCTAssertTrue(pipeline.log.contains { $0.contains("compacted store for") })
        XCTAssertEqual(try lost(made.wanted()), 0)
    }

    /// Device already has the raw archives: packing fails for lack of Mac space, but only the patch's changes go, so Play goes on.
    func testMacShortOfSpaceWithRawArchivesAlreadyOnDeviceGoesOn() async throws {
        try mixed()
        phone.setCompactsGameFiles(false)
        try await use([era, tbc], ticked: [era])
        try await firstCopy()

        phone.setCompactsGameFiles(true)
        try made.patch(bytes: 20_000)
        try await use([era, tbc], ticked: [era], build: 2)
        var disk = GameStoreCompactor.Disk()
        disk.freeBytes = { _ in 1_000 }
        GameStoreCompactor.defaultDisk = disk

        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
        XCTAssertTrue(pipeline.log.contains { $0.contains("falling back to uncompacted Mac archives") })
        XCTAssertEqual(try lost(made.wanted()), 0)
    }

    /// A copy that stopped partway finishes in both cases: raw archives mostly there (goes on despite low Mac space),
    /// compacted cache still intact (reuses cache with no new space), and cache gone with most raw archives missing
    /// (stops with the Mac-space message until space is freed, then packs and finishes).
    func testMacShortOfSpaceFinishingStoppedCopy() async throws {
        try mixed()
        // Case 1: raw copy stopped near the end (most raw archives already on the phone).
        phone.setCompactsGameFiles(false)
        try await use([era, tbc], ticked: [era])
        try await firstCopy()
        phone.setCompactsGameFiles(true)
        try made.patch(bytes: 20_000)
        try await use([era, tbc], ticked: [era], build: 2)
        try write(device(GameFiles.copyMarker), data: Data(GameFiles.copyMarkerCopying.utf8))
        var full = GameStoreCompactor.Disk()
        full.freeBytes = { _ in 1_000 }
        GameStoreCompactor.defaultDisk = full

        let rawResumed = try await play()
        XCTAssertNil(rawResumed.failure)
        XCTAssertTrue(rawResumed.launched)
        XCTAssertEqual(try lost(made.wanted()), 0)

        // Case 2: compacted copy stopped partway while the cache is still intact -> reuses cache even with Mac full.
        GameStoreCompactor.defaultDisk = GameStoreCompactor.Disk()
        try await firstCopy()
        try write(device(GameFiles.copyMarker), data: Data(GameFiles.copyMarkerCopying.utf8))
        GameStoreCompactor.defaultDisk = full
        let cacheResumed = try await play()
        XCTAssertNil(cacheResumed.failure)
        XCTAssertTrue(cacheResumed.launched)
        XCTAssertEqual(try lost(made.wanted()), 0)

        // Case 3: compacted copy stopped partway, cache is gone -> stops until space is freed, then packs and finishes.
        try? FileManager.default.removeItem(at: Paths.compactedStore)
        try? FileManager.default.removeItem(at: store)
        try write(device(GameFiles.copyMarker), data: Data(GameFiles.copyMarkerCopying.utf8))
        let blocked = try await play()
        XCTAssertFalse(blocked.launched)
        let failure = try XCTUnwrap(blocked.failure)
        XCTAssertTrue(failure.contains("Not enough free space on this Mac"), failure)
        XCTAssertTrue(failure.contains("stopped before it finished"), failure)
        XCTAssertTrue(failure.contains("Compact Shared Game Files"), failure)
        XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying)

        GameStoreCompactor.defaultDisk = GameStoreCompactor.Disk()
        try await firstCopy()
        XCTAssertEqual(try lost(made.wanted()), 0)
    }

    /// Packing that runs out of space midway (ENOSPC during write) counts as short of space on this Mac.
    func testMacRunsOutOfSpaceMidwayPackingStops() async throws {
        try mixed()
        try await use([era, tbc], ticked: [era])
        let writes = Locked(0)
        var disk = GameStoreCompactor.Disk()
        disk.write = { handle, bytes in
            let n = writes.withLock { $0 += 1; return $0 }
            if n >= 2 { throw POSIXError(.ENOSPC) }
            try handle.write(contentsOf: bytes)
        }
        GameStoreCompactor.defaultDisk = disk

        let stopped = try await play()
        XCTAssertFalse(stopped.launched)
        XCTAssertEqual(stopped.failure?.contains("Not enough free space on this Mac"), true, stopped.failure ?? "it ran")
        XCTAssertFalse(stopped.calls.contains { $0.hasPrefix("copy to Documents/Data/data/") }, "\(stopped.calls)")
        XCTAssertNil(text(GameFiles.copyMarker))
    }

    /// Other compaction errors (not out of space) keep today's fallback to the uncompacted Mac archives.
    func testOtherCompactionErrorStillFallsBack() async throws {
        try mixed()
        try await use([era, tbc], ticked: [era])
        var disk = GameStoreCompactor.Disk()
        disk.write = { _, _ in throw POSIXError(.EIO) }
        GameStoreCompactor.defaultDisk = disk

        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
        XCTAssertTrue(pipeline.log.contains { $0.contains("falling back to uncompacted Mac archives") })
        XCTAssertEqual(try lost(made.wanted()), 0)
    }

    /// Copy Everything Again and BuiltOnStore.wholeSince both stop cleanly when this Mac is short of space,
    /// leaving the device untouched and finishing once space is freed.
    func testCopyAgainAndWholeSinceWhenMacShortOfSpace() async throws {
        try mixed()
        try await use([era, tbc], ticked: [era])
        try await firstCopy()
        var full = GameStoreCompactor.Disk()
        full.freeBytes = { _ in 1_000 }

        // Copy Everything Again: stops without touching the device, keeps journal.again, finishes once space is freed.
        GameStoreCompactor.defaultDisk = full
        let device = try XCTUnwrap(pipeline.devices.first { $0.udid == Self.phone })
        let againBlocked = try await play { $0.copyEverythingAgain(on: device) }
        XCTAssertFalse(againBlocked.launched)
        XCTAssertEqual(againBlocked.failure?.contains("Not enough free space on this Mac"), true, againBlocked.failure ?? "")
        XCTAssertNil(text(GameFiles.copyMarker))
        XCTAssertTrue(pipeline.copyingAgain(device))

        GameStoreCompactor.defaultDisk = GameStoreCompactor.Disk()
        try await firstCopy()
        XCTAssertFalse(pipeline.copyingAgain(device))
        XCTAssertEqual(try lost(made.wanted()), 0)

        // BuiltOnStore.wholeSince: forces a fresh whole pack; stops when Mac is short of space, finishes once freed.
        try made.patch(bytes: 20_000)
        try await use([era, tbc], ticked: [era], build: 2)
        let builtOn = BuiltOnStore(udid: Self.phone)
        builtOn.sent(builtOn: true)
        XCTAssertEqual(builtOn.gameSaysDamaged(), .sendsWhole)
        GameStoreCompactor.defaultDisk = full
        let wholeBlocked = try await play()
        XCTAssertFalse(wholeBlocked.launched)
        XCTAssertEqual(wholeBlocked.failure?.contains("Not enough free space on this Mac"), true, wholeBlocked.failure ?? "")
        XCTAssertNil(text(GameFiles.copyMarker))
        XCTAssertNotNil(builtOn.wholeSince)

        GameStoreCompactor.defaultDisk = GameStoreCompactor.Disk()
        try await firstCopy()
        XCTAssertFalse(builtOn.isThere)
        XCTAssertEqual(try lost(made.wanted()), 0)
    }

    /// Short of space on this Mac while finishing a stopped copy: turning off Compact Shared Game Files lets Play
    /// finish with the uncompacted Mac archives and nothing lost.
    func testMacShortOfSpaceTurningOffCompactFinishes() async throws {
        try mixed()
        try await use([era, tbc], ticked: [era])
        try write(device(GameFiles.copyMarker), data: Data(GameFiles.copyMarkerCopying.utf8))
        var full = GameStoreCompactor.Disk()
        full.freeBytes = { _ in 1_000 }
        GameStoreCompactor.defaultDisk = full

        let blocked = try await play()
        XCTAssertFalse(blocked.launched)
        let failure = try XCTUnwrap(blocked.failure)
        XCTAssertTrue(failure.contains("Not enough free space on this Mac"), failure)
        XCTAssertTrue(failure.contains("Compact Shared Game Files"), failure)

        let device = try XCTUnwrap(pipeline.devices.first { $0.udid == Self.phone })
        pipeline.setCompactsGameFiles(false, for: device)
        let finished = try await play()
        XCTAssertNil(finished.failure)
        XCTAssertTrue(finished.launched)
        XCTAssertNil(text(GameFiles.copyMarker))
        XCTAssertEqual(try lost(made.wanted()), 0)
    }
}

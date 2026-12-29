import XCTest

/// Play with every game of the Mac's on the device: the kept whole store (GameStoreCompactor.prepareWhole) as the
/// companion uses it, from a made-up store, on a made-up device (PlayHarness).
@MainActor
final class WholeStorePlayTests: PlayHarness {
    private typealias Compactor = GameStoreCompactor
    private var made: SyntheticGameStore!
    private var kept: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: Paths.wholeStore.path)) ?? []).sorted() }

    override func setUp() async throws {
        try await super.setUp()
        copying(true)
        made = try SyntheticGameStore(root: root.appending(path: "made"), seed: 51, foreverBytes: 700_000, archiveCap: 110_000)
        try putOnMac()
        try await openCompanion()
        let first = try await play()
        XCTAssertNil(first.failure)
        XCTAssertEqual(try unreadable(), 0)
    }

    /// The made-up store as the Mac's, last written to `age` ago.
    private func putOnMac(age: TimeInterval = 90_000) throws {
        let fm = FileManager.default, data = mac.appending(path: "Data/data")
        // Battle.net's dates are the store's own: only one written just now is dated here.
        try fm.removeItem(at: data)
        try fm.copyItem(at: made.data, to: data)
        for name in try fm.contentsOfDirectory(atPath: data.path) {
            let url = data.appending(path: name), stamp = try XCTUnwrap(GameFiles.fileStamp(made.data.appending(path: name)))
            let date = age == 0 ? Date() : stamp.date.addingTimeInterval(-200 * 86_400)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
    }

    private func unreadable() throws -> Int {
        try [SyntheticGameStore.forever, SyntheticGameStore.retail].reduce(0) {
            try $0 + FakeDevice.unreadable(in: device("Documents/Data/data"), made, $1)
        }
    }
    /// The archives a Play after a patch sent. It lists the device's old indexes to delete too.
    private func archives(_ played: Played) throws -> [String] {
        try sent(played, deleting: true).filter { $0.contains("/data/data.") }.map { ($0 as NSString).lastPathComponent }
    }
    /// The first archive of a set's own: the one after the Mac's last.
    private var added: String {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: mac.appending(path: "Data/data").path)) ?? []
        return String(format: "data.%03d", names.compactMap { $0.wholeMatch(of: /data\.([0-9]{3})/).flatMap { Int($0.1) } }.max()! + 1)
    }

    /// One archive, and the set is one.
    private func sendsOne(_ played: Played, line: UInt = #line) throws {
        let all = try archives(played)
        XCTAssertEqual(all.count, 1, "\(all) \(kept)", line: line)
    }

    /// With nothing new it's the twelve calls it was, and the set is only looked at.
    func testAPlayWithNothingNew() async throws {
        XCTAssertEqual(kept.count, 1)
        let before = try files(dates: true), was = kept
        let nothing = try await play()
        XCTAssertEqual(nothing.calls, PlayTests.nothingToDo)
        XCTAssertEqual(nothing.calls.count, 12)
        XCTAssertEqual(try files(dates: true), before)
        // The indexes aren't read: these can't be.
        let data = mac.appending(path: "Data/data")
        let indexes = try FileManager.default.contentsOfDirectory(atPath: data.path).filter { $0.hasSuffix(".idx") }.map { data.appending(path: $0) }
        for url in indexes { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path) }
        let again = try await play()
        XCTAssertEqual(again.calls, PlayTests.nothingToDo)
        XCTAssertEqual(kept, was)
    }

    /// A patch goes as one new archive and the indexes; the next too. The device ends with every block.
    func testAPatch() async throws {
        for _ in 0..<2 {
            let had = Set(try FileManager.default.contentsOfDirectory(atPath: made.data.path).filter { $0.hasPrefix("data.") })
            try made.patch(bytes: 20_000)
            try putOnMac()
            let played = try await play()
            XCTAssertTrue(played.launched)
            try sendsOne(played)
            XCTAssertFalse(had.contains(try archives(played)[0]))
            XCTAssertEqual(try unreadable(), 0)
            XCTAssertEqual(kept.count, 1)
            let nothing = try await play()
            XCTAssertEqual(nothing.calls, PlayTests.nothingToDo)
        }
    }

    /// The game can't read a set built on the last one: it's sent the Mac's own files at the next Play, and after every
    /// later patch, by a companion opened again too.
    func testAGameThatCantReadTheAddedArchive() async throws {
        try made.patch(bytes: 20_000)
        try putOnMac()
        try says(Self.damaged)
        let new = "Documents/Data/data/" + added
        let failed = try await play()
        XCTAssertTrue(failed.launched)
        XCTAssertEqual(failed.failure?.contains("Press Play with Copy Game Files on"), true, failed.failure ?? "it worked")
        XCTAssertTrue(FileManager.default.fileExists(atPath: device(new).path))
        try says(nil)
        try await openCompanion()
        let macs = { try FileManager.default.contentsOfDirectory(atPath: self.mac.appending(path: "Data/data").path).filter { $0.hasPrefix("data.") }.sorted() }
        for patch in 0..<3 {
            if patch > 0 {
                try made.patch(bytes: 20_000)
                try putOnMac()
            }
            let played = try await play()
            XCTAssertNil(played.failure)
            XCTAssertTrue(played.launched)
            XCTAssertEqual(try unreadable(), 0)
            try openOnPhone()
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: device("Documents/Data/data").path).filter { $0.hasPrefix("data.") }.sorted(), try macs(), "patch \(patch)")
            XCTAssertEqual(try unreadable(), 0)
            let nothing = try await play()
            XCTAssertEqual(nothing.calls, PlayTests.nothingToDo)
        }
    }

    /// Damaged with the Mac's own files too: building on them wasn't why, so a patch goes as its blocks again. The way out
    /// is Copy Everything Again.
    func testAGameThatCantReadTheMacsFilesEither() async throws {
        let store = BuiltOnStore(udid: Self.phone)
        try says(Self.damaged)
        let first = try await play()
        XCTAssertEqual(first.failure?.contains("Copy Everything Again…"), true, first.failure ?? "it worked")
        XCTAssertNil(store.wholeSince)
        try made.patch(bytes: 20_000)
        try putOnMac()
        for (n, whole) in [true, false].enumerated() {
            let played = try await play()
            XCTAssertEqual(played.failure?.contains("Copy Everything Again…"), !whole, played.failure ?? "it worked")
            XCTAssertEqual(store.wholeSince != nil, whole, "\(n)")
        }
        try says(nil)
        try made.patch(bytes: 20_000)
        try putOnMac()
        let next = try await play()
        XCTAssertNil(next.failure)
        let went = try archives(next)
        XCTAssertTrue(went.contains(added), "\(went)")
        XCTAssertEqual(try unreadable(), 0)
    }

    /// Another way of quitting says nothing about the store.
    func testAnotherAlertChangesNothing() async throws {
        try made.patch(bytes: 20_000)
        try putOnMac()
        try says(#"CFUserNotificationCreate: "World of Warcraft" / "ERROR #137 (0x85100089) File I/O error." (no alert server here: shown to nobody, never answered)"#)
        let played = try await play()
        XCTAssertEqual(played.failure?.contains("Press Play to try again."), true, played.failure ?? "it worked")
        XCTAssertNil(BuiltOnStore(udid: Self.phone).wholeSince)
        XCTAssertTrue(BuiltOnStore(udid: Self.phone).isThere)
    }

    /// Another device gets the same set, not one of its own.
    func testTwoDevices() async throws {
        try made.patch(bytes: 20_000)
        try putOnMac()
        let patched = try await play(), was = kept
        try sendsOne(patched)
        try addDevice(Self.tablet, type: "iPad", model: "iPad16,1")
        games([.classicEra], on: Self.tablet)
        Device(name: "", udid: Self.tablet, kind: .iPad).setCopiesGameFiles(true)
        try setConnected(false, Self.phone)
        try Self.writeBuild(Device(name: "", udid: "", kind: .iPad))
        try await openCompanion()
        let second = try await play()
        XCTAssertNil(second.failure)
        XCTAssertEqual(kept, was)
        for product in [SyntheticGameStore.forever, SyntheticGameStore.retail] {
            XCTAssertEqual(try FakeDevice.unreadable(in: device("Documents/Data/data", on: Self.tablet), made, product), 0)
        }
    }

    /// A device short of room for the added archive gets the Mac's store as it is, and doesn't fail.
    func testADeviceShortOfRoom() async throws {
        // The second reuses what the first freed, which the set doesn't.
        for _ in 0..<2 { try made.patch(bytes: 300_000) }
        try putOnMac()
        // Room for the Mac's own files and little more, and nothing iOS could clear.
        let there = device("Documents/Data/data"), data = mac.appending(path: "Data/data")
        let size = { (url: URL) in (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0 }
        let growth = try FileManager.default.contentsOfDirectory(atPath: data.path).reduce(Int64(0)) {
            $0 + max(size(data.appending(path: $1)) - size(there.appending(path: $1)), 0)
        }
        try write(device("Library/spfree.txt"), data: Data("1\n1\n".utf8))
        Pairing.space = { 2_000_000_000 + growth + 20_000 }
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
        let copied = try archives(played), new = added
        XCTAssertFalse(copied.contains(new), "\(new) of \(copied): \(pipeline.log.suffix(25))")
        XCTAssertTrue(pipeline.log.contains { $0.contains("has no room for the") }, "\(growth): \(pipeline.log.suffix(25))")
        XCTAssertGreaterThan(try archives(played).count, 0)
        XCTAssertEqual(try unreadable(), 0)
        Pairing.space = { 900_000_000_000 }
        // It's what the next one is built on.
        try made.patch(bytes: 10_000)
        try putOnMac()
        let next = try await play()
        try sendsOne(next)
        XCTAssertEqual(try unreadable(), 0)
    }

    /// A Mac short of space: the set goes, and the Mac's own files are sent, the added archive deleted from the device.
    func testAMacShortOfSpace() async throws {
        try made.patch(bytes: 20_000)
        try putOnMac()
        try await play()
        let extra = "Documents/Data/data/" + added
        XCTAssertTrue(FileManager.default.fileExists(atPath: device(extra).path))
        pipeline.dropWholeStore()
        XCTAssertEqual(kept.count, 1)
        Compactor.minWholeFreeBytes = .max
        pipeline.dropWholeStore()
        XCTAssertEqual(kept, [])
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(kept, [])
        XCTAssertEqual(try unreadable(), 0)
        try openOnPhone()
        XCTAssertFalse(FileManager.default.fileExists(atPath: device(extra).path))
        XCTAssertEqual(try unreadable(), 0)
        // A Play finds it as well as the look between Plays.
        Compactor.minWholeFreeBytes = 0
        try await play()
        XCTAssertEqual(kept.count, 1)
        Compactor.minWholeFreeBytes = .max
        try await play()
        XCTAssertEqual(kept, [])
    }

    /// The set goes with the last device that's sent it: copying off, a game more on the Mac that isn't ticked, the
    /// device gone, or the game.
    func testTheSetGoesWhenNothingUsesIt() async throws {
        func gone(_ why: String, _ change: () async throws -> Void) async throws {
            if kept.isEmpty { try await play() }
            XCTAssertEqual(kept.count, 1, why)
            pipeline.dropWholeStore()
            XCTAssertEqual(kept.count, 1, why)
            try await change()
            pipeline.dropWholeStore()
            XCTAssertEqual(kept, [], why)
        }
        try await gone("copying off") { copying(false) }
        copying(true)
        try await gone("a game not ticked") {
            try installOnMac([.classicEra, .anniversary], build: 1)
            try putOnMac()
            _ = try await GameInstall.read()
        }
        games([.classicEra, .anniversary])
        try await gone("the device gone") {
            try setConnected(false, Self.phone)
            try addDevice(Self.tablet, type: "iPad", model: "iPad16,1")
            await pipeline.refreshDevices()
            XCTAssertFalse(pipeline.devices.contains { $0.udid == Self.phone })
        }
        try setConnected(true, Self.phone)
        await pipeline.refreshDevices()
        try await gone("the game gone") {
            try FileManager.default.removeItem(at: mac)
            _ = try await GameInstall.read()
        }
    }

    /// Battle.net replacing a game's app isn't the game gone.
    func testAGameBeingUpdatedKeepsTheSet() async throws {
        try FileManager.default.removeItem(at: Flavor.classicEra.clientExecutable(in: mac))
        try write("mac/Data/data/data.000", "half an update", age: 0)
        _ = try await GameInstall.read()
        pipeline.dropWholeStore()
        XCTAssertEqual(kept.count, 1)
    }

    /// Battle.net at work on the store: nothing is built until it's done.
    func testAStoreBeingWritten() async throws {
        (GameFiles.quietPeriod, GameFiles.quietPoll) = (3600, .milliseconds(20))
        let was = kept
        try made.patch(bytes: 20_000)
        try putOnMac(age: 0)
        var waited = false
        let played = try await play(during: {
            while self.pipeline.isBusy, !waited {
                if self.pipeline.steps.contains(where: { $0.state == .active && $0.title.hasPrefix("Waiting for Battle.net") }) {
                    waited = true
                    XCTAssertEqual(self.kept, was)
                    try self.made.patch(bytes: 5_000)
                    try self.putOnMac()
                }
                try await Task.sleep(for: .milliseconds(2))
            }
        })
        XCTAssertNil(played.failure)
        XCTAssertTrue(waited)
        try sendsOne(played)
        XCTAssertEqual(try unreadable(), 0)
    }

    /// Cancelled while the set is rebuilt: it stops there, nothing goes, and the next Play is as if it hadn't been.
    func testCancel() async throws {
        try made.patch(bytes: 300_000)
        try putOnMac()
        let before = try files(dates: true), was = kept
        let played = try await play(during: {
            while self.pipeline.isBusy {
                if self.kept.contains(where: { $0.contains(".building-") }) { return self.pipeline.cancel() }
                await Task.yield()
            }
        })
        XCTAssertFalse(played.launched)
        XCTAssertEqual(played.failure?.hasPrefix("Cancelled"), true)
        XCTAssertEqual(try files(dates: true), before)
        // The build itself stopped: it wasn't left to finish behind the cancelled Play.
        XCTAssertEqual(kept, was)
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertEqual(try unreadable(), 0)
    }

    // MARK: With Copy Everything Again, and copies that don't fit

    private var phone: Device { Device(name: Self.phone, udid: Self.phone, kind: .iPhone) }
    private var asked: Date? { GameFiles.CopyJournal.Store(udid: Self.phone).load().again }
    private func again() async throws -> Played {
        let phone = try XCTUnwrap(pipeline.devices.first { $0.udid == Self.phone })
        return try await play { $0.copyEverythingAgain(on: phone) }
    }
    private func data() throws -> [String: String] { try files().filter { $0.key.hasPrefix("Documents/Data/") } }
    private func patch(_ bytes: Int) throws {
        try made.patch(bytes: bytes)
        try putOnMac()
    }
    /// The phone with an archive the companion added.
    private func withAdded() async throws -> String {
        try patch(20_000)
        try sendsOne(try await play())
        XCTAssertTrue(FileManager.default.fileExists(atPath: device("Documents/Data/data/" + added).path))
        return "Documents/Data/data/" + added
    }
    /// A copy without a start, so Slashplayed isn't opened and its delete list waits.
    private func copyOnly() async throws {
        let played = try await play { $0.copyGameFiles() }
        XCTAssertNil(played.failure)
    }
    /// Leaves the phone room for `bytes`.
    private func leave(_ bytes: Int64) throws {
        try write(device("Library/spfree.txt"), data: Data("1\n1\n".utf8))
        Pairing.space = { 2_000_000_000 + bytes }
    }

    /// Damage in the kept set doesn't go again: what does is the Mac's own store, and the next patch builds on that.
    func testCopyEverythingAgainStartsTheSetOver() async throws {
        let extra = try await withAdded()
        let set = try XCTUnwrap(FileManager.default.enumerator(at: Paths.wholeStore, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL })
        for url in set + (try data().keys.map { device($0) }) where url.lastPathComponent.hasPrefix("data.") {
            let date = try XCTUnwrap(GameFiles.fileStamp(url)).date
            try Data(Data(contentsOf: url).map { ~$0 }).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        XCTAssertGreaterThan(try unreadable(), 0)
        let played = try await again()
        XCTAssertNil(played.failure)
        XCTAssertNil(asked)
        try openOnPhone()
        XCTAssertEqual(try unreadable(), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: device(extra).path))
        XCTAssertEqual(kept.count, 1)
        let nothing = try await play()
        XCTAssertEqual(try sent(nothing), [])
        try patch(10_000)
        try sendsOne(try await play())
        XCTAssertEqual(try unreadable(), 0)
    }

    /// Stopped, then Battle.net patches the games, and something that doesn't copy by itself finishes it: with a set of the
    /// store as it is now, so the next Play has nothing to send. With copying off since, it's the Mac's own files.
    func testFinishingCopyEverythingAgain() async throws {
        _ = try await withAdded()
        try keepPhone()
        let calls = try await again().calls
        let stop = try XCTUnwrap(calls.firstIndex { $0.hasPrefix("copy to Documents/Data/data/data.") }) + 6
        for off in [false, true] {
            try putPhoneBack()
            GameFiles.CopyJournal.Store(udid: Self.phone).save(.init())
            try fail(stop...(stop + 500), "Something else went wrong")
            let stopped = try await again()
            XCTAssertNotNil(stopped.failure)
            XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying)
            try patch(20_000)
            copying(!off)
            let finished = try await play { $0.installForSetup(on: self.phone) }
            XCTAssertNil(finished.failure)
            XCTAssertNil(asked)
            XCTAssertEqual(try unreadable(), 0)
            try openOnPhone()
            XCTAssertEqual(try unreadable(), 0)
            let next = try await play()
            XCTAssertTrue(next.launched)
            XCTAssertEqual(try sent(next), [], "copying off: \(off)")
            XCTAssertEqual(try unreadable(), 0)
            copying(true)
        }
    }

    /// Nothing the phone's store reads is listed when a copy doesn't fit, from a set or from the Mac's own files, and the
    /// message doesn't call the added archives a game's.
    func testNothingIsLostWithoutRoom() async throws {
        let extra = try await withAdded(), there = try data()
        for short in [false, true] {
            Compactor.minWholeFreeBytes = short ? .max : 0
            try patch(5_000)
            // The Mac's own archives haven't come to that number, or it would be one of them.
            XCTAssertEqual("Documents/Data/data/" + added, extra)
            try leave(0)
            let played = try await play()
            XCTAssertFalse(played.launched)
            XCTAssertEqual(played.failure?.contains("of old game data there is freed only after this copy."), true, played.failure ?? "it fit")
            XCTAssertEqual(played.failure?.contains("unticked"), false)
            try openOnPhone()
            XCTAssertEqual(try data(), there, "short: \(short)")
        }
        Pairing.space = { 900_000_000_000 }
        let fits = try await play()
        XCTAssertNil(fits.failure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: device(extra).path))
        XCTAssertEqual(try unreadable(), 0)

        // The added archive is listed and Slashplayed not opened since: with the Mac's own indexes there, it can go.
        Compactor.minWholeFreeBytes = 0
        try await play()
        let second = try await withAdded()
        Compactor.minWholeFreeBytes = .max
        try await copyOnly()
        XCTAssertTrue(FileManager.default.fileExists(atPath: device(second).path))
        try FileManager.default.removeItem(at: device("Documents/Data/data/data.003"))
        let before = try data()
        try leave(0)
        let played = try await play()
        XCTAssertEqual(played.failure?.contains("of old game data there is freed when Slashplayed next opens there"), true, played.failure ?? "it fit")
        try openOnPhone()
        XCTAssertEqual(try data(), before.filter { $0.key != second })
    }

    /// A list with an added archive still waits when a new one of the same name goes, and Slashplayed is opened, which
    /// acts on the list, before the first file, an index, or the last list: the new archive stays.
    func testAWaitingListDoesntTakeANewArchive() async throws {
        let extra = try await withAdded()
        Compactor.minWholeFreeBytes = .max
        try await copyOnly()
        XCTAssertEqual(text("Library/spdelete.txt")?.contains(extra), true)
        Compactor.minWholeFreeBytes = 0
        try await copyOnly()
        XCTAssertEqual(text("Library/spdelete.txt")?.contains(extra), true)
        try patch(10_000)
        try keepPhone()
        let calls = try await play { $0.copyGameFiles() }.calls
        XCTAssertTrue(calls.contains("copy to " + extra), "\(calls)")
        let store = calls.indices.filter { calls[$0].hasPrefix("copy to Documents/Data/data/") }
        for n in [store.first!, store.last!, try XCTUnwrap(calls.lastIndex(of: Self.sendsList))] {
            try putPhoneBack()
            GameFiles.CopyJournal.Store(udid: Self.phone).save(.init())
            try before(call: n + 1, "./devicectl devicectl device process launch --device \(Self.phone) >/dev/null 2>&1; true")
            let played = try await play { $0.copyGameFiles() }
            XCTAssertNil(played.failure, calls[n])
            XCTAssertEqual(try unreadable(), 0, calls[n])
            try openOnPhone()
            XCTAssertEqual(try unreadable(), 0, calls[n])
        }
    }
}

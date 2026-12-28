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
        Pairing.free = 2_000_000_000 + growth + 20_000
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
        let copied = try archives(played), new = added
        XCTAssertFalse(copied.contains(new), "\(new) of \(copied): \(pipeline.log.suffix(25))")
        XCTAssertTrue(pipeline.log.contains { $0.contains("has no room for the") }, "\(growth): \(pipeline.log.suffix(25))")
        XCTAssertGreaterThan(try archives(played).count, 0)
        XCTAssertEqual(try unreadable(), 0)
        Pairing.free = Pairing.plentyFree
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
}

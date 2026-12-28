import XCTest

/// The dates a compacted store's files get, through the real plan: a sync skips a file whose name, size,
/// and date a device already has, so a file whose bytes changed must never have an earlier one's.
final class GameStoreDatesTests: XCTestCase {
    private let cap = 300_000

    private func build(_ mac: SyntheticGameStore, _ cache: URL) throws -> URL {
        try GameStoreCompactor.prepare(root: mac.root, products: [SyntheticGameStore.forever], cacheBase: cache,
                                       maxArchiveBytes: cap, minFreeMarginBytes: -1).dataDir
    }

    private func stamps(_ dir: URL) throws -> [String: GameFiles.Transfer.Stamp] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).reduce(into: [:]) {
            $0[$1] = GameFiles.fileStamp(dir.appending(path: $1))
        }
    }

    /// Battle.net moves blocks without a new build, so .build.info keeps its date: every changed file is sent.
    func testMovedBlocksReachTheDeviceWhenBuildInfoKeepsItsDate() async throws {
        for seed in 1...3 {
            let dir = try scratchFolder("dates"), cache = dir.appending(path: "cache")
            let mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: UInt64(seed))
            let device = try FakeDevice(root: dir.appending(path: "device"))
            try await device.sync(mac, build(mac, cache))
            XCTAssertEqual(try device.unreadable(mac), 0)
            for step in 1...4 {
                try mac.move(1)
                try await device.sync(mac, build(mac, cache))
                XCTAssertTrue(device.markedDone)
                XCTAssertEqual(try device.unreadable(mac), 0, "seed \(seed), step \(step)")
            }
        }
    }

    /// Bytes that change where they are, with every block in the same place: only the bytes can tell.
    func testABlockRepairedInPlaceReachesTheDevice() async throws {
        let dir = try scratchFolder("dates"), cache = dir.appending(path: "cache")
        let mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 10)
        let device = try FakeDevice(root: dir.appending(path: "device"))
        // The last block of an archive in the middle, far from its first bytes.
        let block = try XCTUnwrap(mac.wanted().filter { $0.archive == 2 }.max { $0.offset < $1.offset })
        let good = try mac.bytes(of: block)
        try mac.overwrite(block, at: block.size - 40, with: Data(count: 40))
        try await device.sync(mac, build(mac, cache))
        try mac.overwrite(block, at: 0, with: good)
        XCTAssertEqual(try device.unreadable(mac), 1)
        try mac.touchIndexes(newBuild: false)
        try await device.sync(mac, build(mac, cache))
        XCTAssertEqual(try device.unreadable(mac), 0)
    }

    /// The same with the cache deleted between builds, so nothing remembers an earlier date, and with a
    /// second device that missed some of the builds.
    func testNoMemoryOfEarlierDatesIsNeeded() async throws {
        let dir = try scratchFolder("dates"), cache = dir.appending(path: "cache")
        let mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 4)
        let often = try FakeDevice(root: dir.appending(path: "often")), rarely = try FakeDevice(root: dir.appending(path: "rarely"))
        for step in 0..<6 {
            if step > 0 { try mac.move(2) }
            try? FileManager.default.removeItem(at: cache)
            let compacted = try build(mac, cache)
            try await often.sync(mac, compacted)
            XCTAssertEqual(try often.unreadable(mac), 0)
            if step % 3 == 0 {
                try await rarely.sync(mac, compacted)
                XCTAssertEqual(try rarely.unreadable(mac), 0)
            }
        }
    }

    /// A date says what's in the file and nothing else: not when it was built, .build.info's date (a clock
    /// that went back), or what was cached.
    func testTheSameBytesAlwaysGetTheSameDate() async throws {
        let dir = try scratchFolder("dates"), cache = dir.appending(path: "cache")
        let mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 5)
        let device = try FakeDevice(root: dir.appending(path: "device"))
        let first = try build(mac, cache), was = try stamps(first)
        try await device.sync(mac, first)
        try FileManager.default.removeItem(at: cache)
        try FileManager.default.setAttributes([.modificationDate: mac.clock.addingTimeInterval(-400 * 86_400)],
                                              ofItemAtPath: mac.root.appending(path: ".build.info").path)
        let second = try build(mac, cache)
        XCTAssertEqual(try stamps(second), was)
        let sent = try await device.sync(mac, second)
        XCTAssertEqual(sent.store, [:])
        XCTAssertEqual(Set(was.values.map(\.date)).count, was.count, "each file has other bytes, so another date")
    }

    /// The dates are whole seconds (a copy may round them), and before any .build.info: an index dated after
    /// the device's counts as one the device's own client wrote (GameFiles.plan).
    func testDatesAreWholeSecondsBeforeAnyBuildInfo() throws {
        let dir = try scratchFolder("dates")
        let mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 6)
        for (name, stamp) in try stamps(build(mac, dir.appending(path: "cache"))) {
            let seconds = stamp.date.timeIntervalSince1970
            XCTAssertEqual(seconds, seconds.rounded(), name)
            XCTAssertTrue(GameStoreCompactor.contentDates.contains(stamp.date), name)
        }
        XCTAssertLessThan(GameStoreCompactor.contentDates.upperBound, Date(timeIntervalSince1970: 1_400_000_000))
    }

    /// A copy that stopped, then moved blocks with .build.info's date kept, then the copy finished.
    func testACopyCutShortThenChangedBlocks() async throws {
        let dir = try scratchFolder("dates"), cache = dir.appending(path: "cache")
        let mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 7)
        let base = dir.appending(path: "device")
        try await FakeDevice(root: base).sync(mac, build(mac, cache))
        try mac.move(3)
        let halfway = try build(mac, cache), files = try await FakeDevice(root: base).plan(mac, halfway).copies.count
        var stopped: [FakeDevice] = []
        for cut in 0..<files {
            let copy = dir.appending(path: "cut-\(cut)")
            try FileManager.default.copyItem(at: base, to: copy)
            let device = try FakeDevice(root: copy), sync = try await device.sync(mac, halfway, stopAfter: cut)
            XCTAssertFalse(sync.finished)
            stopped.append(device)
        }
        try mac.move(3)
        let next = try build(mac, cache)
        for (cut, device) in stopped.enumerated() {
            try await device.sync(mac, next)
            XCTAssertEqual(try device.unreadable(mac), 0, "stopped after \(cut) of \(files) files")
        }
    }

    /// A store an earlier version left partly unreadable, with its cache still there: the next sync replaces
    /// every file, since none of its dates can be trusted, and nothing after that.
    func testAStoreFromBeforeTheseDatesIsRepairedOnce() async throws {
        let dir = try scratchFolder("dates"), cache = dir.appending(path: "cache"), fm = FileManager.default
        let mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 8)
        let device = try FakeDevice(root: dir.appending(path: "device"))
        // As the earlier version had it: the old format's cache, every file with .build.info's date.
        func oldBuild() throws -> URL {
            let dataDir = try build(mac, cache), info = try XCTUnwrap(GameFiles.fileStamp(mac.root.appending(path: ".build.info")))
            for name in try fm.contentsOfDirectory(atPath: dataDir.path) {
                try fm.setAttributes([.modificationDate: info.date], ofItemAtPath: dataDir.appending(path: name).path)
            }
            let ready = dataDir.deletingLastPathComponent().appending(path: "ready.json")
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: ready)) as? [String: Any])
            json["formatVersion"] = 1
            try JSONSerialization.data(withJSONObject: json).write(to: ready)
            return dataDir
        }
        try await device.sync(mac, oldBuild())
        while try device.unreadable(mac) == 0 {
            try mac.move(1)
            try await device.sync(mac, oldBuild())
        }
        XCTAssertTrue(device.markedDone, "nothing said so")

        let repaired = try build(mac, cache), sent = try await device.sync(mac, repaired)
        XCTAssertEqual(Set(sent.store.keys), Set(try fm.contentsOfDirectory(atPath: repaired.path)))
        XCTAssertEqual(try device.unreadable(mac), 0)
        let after = try await device.sync(mac, build(mac, cache))
        XCTAssertEqual(after.store, [:])
    }

    /// Between a compacted store and the Mac's own archives, whose names are the same, every file goes.
    func testSwitchingBetweenCompactedAndWholeArchives() async throws {
        let dir = try scratchFolder("dates"), cache = dir.appending(path: "cache")
        let mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 9)
        let device = try FakeDevice(root: dir.appending(path: "device"))
        for compact in [true, false, true, false] {
            try await device.sync(mac, compact ? build(mac, cache) : nil)
            XCTAssertEqual(try device.unreadable(mac), 0, "compacted: \(compact)")
        }
    }
}

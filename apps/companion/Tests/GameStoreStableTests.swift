import CryptoKit
import XCTest

/// Rebuilding a compacted store on the last build (GameStoreCompactor's `Base`): what a sync then sends, and
/// that whatever goes wrong ends in a build packed whole, or in the last one still there.
final class GameStoreStableTests: XCTestCase {
    private typealias Compactor = GameStoreCompactor
    private let cap = 150_000
    private var dir: URL!, cache: URL!, mac: SyntheticGameStore!

    override func setUpWithError() throws {
        dir = try scratchFolder("stable")
        cache = dir.appending(path: "cache")
        // More archives than any compacted store of it, as on a real Mac.
        mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 21, archiveCap: 110_000)
    }

    @discardableResult
    private func build(_ products: [String] = [SyntheticGameStore.forever], in cache: URL? = nil, margin: Int64 = -1,
                       packAll: Bool = false, disk: Compactor.Disk = .init()) throws -> Compactor.Result {
        // A few writes to an archive, as a real one has, so the steps between them are tried too.
        var disk = disk
        disk.chunkBytes = 60_000
        return try Compactor.prepare(root: mac.root, products: products, cacheBase: cache ?? self.cache, maxArchiveBytes: cap,
                                     minFreeMarginBytes: margin, packAll: packAll, disk: disk)
    }

    private func device(_ name: String = "device") throws -> FakeDevice { try FakeDevice(root: dir.appending(path: name)) }

    /// Every block a build should have is in it as the Mac has it, nothing else was left in the cache, and its
    /// archives have the shape of a build packed whole.
    private func assertGood(_ r: Compactor.Result, _ message: String = "", products: [String] = [SyntheticGameStore.forever],
                            damaged: Int = 0, file: StaticString = #filePath, line: UInt = #line) throws {
        for p in products { XCTAssertEqual(try FakeDevice.unreadable(in: r.dataDir, mac, p), 0, message, file: file, line: line) }
        XCTAssertEqual(r.damagedBlocks, damaged, message, file: file, line: line)
        let folder = r.dataDir.deletingLastPathComponent()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path),
                       [folder.lastPathComponent], message, file: file, line: line)
        let sizes = try sizes(r.dataDir)
        XCTAssertEqual(sizes.count, r.archiveCount, message, file: file, line: line)
        for size in sizes.dropLast() {
            XCTAssertGreaterThanOrEqual(Double(size), Double(cap) * Compactor.minKeptShare, message, file: file, line: line)
        }
    }

    private func sizes(_ dataDir: URL) throws -> [Int64] {
        try FileManager.default.contentsOfDirectory(atPath: dataDir.path).filter { $0.hasPrefix("data.") }.sorted()
            .map { try XCTUnwrap(GameFiles.fileStamp(dataDir.appending(path: $0))).size }
    }

    /// The cache as it is, somewhere else (clones, so it's quick).
    private func copyOfCache(_ name: String) throws -> URL {
        let to = dir.appending(path: name)
        try FileManager.default.copyItem(at: cache, to: to)
        return to
    }

    // MARK: What's sent

    func testAPatchSendsItsBlocksAndNotTheStore() async throws {
        let device = try device()
        let first = try await device.sync(mac, build().dataDir)
        XCTAssertGreaterThan(first.archives.count, 6)
        for (bytes, kept) in [(5_000, true), (30_000, true), (400_000, false)] {
            let had = Set(mac.wanted().map(\.prefix))
            try mac.patch(bytes: bytes)
            let new = mac.wanted().filter { !had.contains($0.prefix) }.reduce(Int64(0)) { $0 + Int64($1.size) }
            let r = try build(), sent = try await device.sync(mac, r.dataDir)
            try assertGood(r, "\(bytes)")
            XCTAssertEqual(try device.unreadable(mac), 0)
            XCTAssertEqual(r.keptArchives > 0, kept, "\(bytes)")
            // At most: the new blocks, the last archive written again with them, and the archives' headers.
            if kept { XCTAssertLessThanOrEqual(sent.archiveBytes, new + Int64(Double(cap) * Compactor.minKeptShare) + 2 * 480) }
        }
    }

    /// Indexes rewritten with nothing changed in them send nothing but themselves: no archive.
    func testRewrittenIndexesSendNoArchive() async throws {
        let device = try device()
        try await device.sync(mac, build().dataDir)
        for newBuild in [true, false] {
            try mac.touchIndexes(newBuild: newBuild)
            let r = try build(), sent = try await device.sync(mac, r.dataDir)
            try assertGood(r)
            XCTAssertEqual(sent.archives, [])
            XCTAssertEqual(sent.store.count, 2, "the two indexes with a new name")
        }
        try mac.move(5)
        let r = try build(), sent = try await device.sync(mac, r.dataDir)
        XCTAssertEqual(sent.archives, [], "moved blocks are the same blocks")
        XCTAssertEqual(try device.unreadable(mac), 0)
        try assertGood(r)
    }

    /// Months of patches, with a second device that's only synced now and then: every block is right on both at
    /// each step, the archives stay as even and as few as allowed, unused blocks are packed away past 10%, and no
    /// two versions of a file ever have the same name, size, and date.
    func testManyPatches() async throws {
        let often = try device("often"), rarely = try device("rarely")
        var seen: [String: SHA256.Digest] = [:], packed = 0, sentBytes: Int64 = 0, packedWhole: Int64 = 0
        for step in 0..<24 {
            if step > 0 { try step % 4 == 3 ? mac.move(3) : mac.patch(bytes: 9_000) }
            let r = try build()
            try assertGood(r, "step \(step)")
            XCTAssertLessThanOrEqual(Double(r.unusedBytes), Double(r.totalBytes) * Compactor.maxUnusedShare)
            if step > 0 && r.keptArchives == 0 { packed += 1 }
            for (name, date) in try FileManager.default.contentsOfDirectory(atPath: r.dataDir.path).map({ name in
                (name, try XCTUnwrap(GameFiles.fileStamp(r.dataDir.appending(path: name))))
            }) {
                let digest = SHA256.hash(data: try Data(contentsOf: r.dataDir.appending(path: name)))
                if let was = seen.updateValue(digest, forKey: "\(name) \(date)") { XCTAssertEqual(was, digest, name) }
            }
            let sent = try await often.sync(mac, r.dataDir)
            if step > 0 { (sentBytes, packedWhole) = (sentBytes + sent.archiveBytes, packedWhole + r.totalBytes) }
            XCTAssertEqual(try often.unreadable(mac), 0, "step \(step)")
            if step % 7 == 6 {
                try await rarely.sync(mac, r.dataDir)
                XCTAssertEqual(try rarely.unreadable(mac), 0, "step \(step)")
            }
        }
        XCTAssertTrue((1...4).contains(packed), "packed \(packed) times")
        XCTAssertLessThan(sentBytes, packedWhole / 3)
    }

    /// Past 10% unused, everything is packed again, exactly as a first build packs it.
    func testPacksEverythingPastTheUnusedLimit() async throws {
        var r = try build()
        repeat {
            try mac.patch(bytes: 15_000)
            r = try build()
        } while r.keptArchives > 0
        XCTAssertEqual(r.unusedBytes, 0)
        try assertGood(r)
        let fresh = try build(in: dir.appending(path: "fresh"))
        XCTAssertEqual(try stamps(r.dataDir), try stamps(fresh.dataDir))
    }

    private func stamps(_ dir: URL) throws -> [String: GameFiles.Transfer.Stamp] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).reduce(into: [:]) {
            $0[$1] = GameFiles.fileStamp(dir.appending(path: $1))
        }
    }

    /// The copy to the device stopped at every file, then finished, by the same build or by the next patch's.
    func testACopyStoppedAtEveryFile() async throws {
        let base = try device("base")
        try await base.sync(mac, build().dataDir)
        try mac.patch(bytes: 50_000)
        let r = try build()
        XCTAssertGreaterThan(r.keptArchives, 0)
        let files = try await base.plan(mac, r.dataDir).copies.count
        var stopped: [FakeDevice] = []
        for cut in 0..<files {
            let copy = dir.appending(path: "cut-\(cut)")
            try FileManager.default.copyItem(at: base.root, to: copy)
            let device = try FakeDevice(root: copy)
            try await device.sync(mac, r.dataDir, stopAfter: cut)
            if cut % 2 == 0 { try await device.sync(mac, r.dataDir) ; XCTAssertEqual(try device.unreadable(mac), 0, "cut \(cut)") }
            else { stopped.append(device) }
        }
        try mac.patch(bytes: 5_000)
        let next = try build()
        XCTAssertGreaterThan(next.keptArchives, 0)
        for device in stopped {
            try await device.sync(mac, next.dataDir)
            XCTAssertTrue(device.markedDone)
            XCTAssertEqual(try device.unreadable(mac), 0, device.root.lastPathComponent)
        }
    }

    /// The device's own client wrote in an archive that's kept: that one is sent again.
    func testAnArchiveChangedOnTheDeviceIsSentAgain() async throws {
        let device = try device()
        try await device.sync(mac, build().dataDir)
        let archive = device.store.appending(path: "data.001"), h = try FileHandle(forUpdating: archive)
        try h.seek(toOffset: 9_000)
        try h.write(contentsOf: Data(count: 5_000))
        try h.close()
        XCTAssertGreaterThan(try device.unreadable(mac), 0)
        try mac.touchIndexes()
        let sent = try await device.sync(mac, build().dataDir)
        XCTAssertEqual(sent.archives, ["data.001"])
        XCTAssertEqual(try device.unreadable(mac), 0)
    }

    // MARK: What a build won't build on

    /// A kept archive or index that was changed, cut short, or lost: everything is packed again.
    func testADamagedLastBuildIsNotBuiltOn() throws {
        try build()
        let good = try copyOfCache("good"), name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: good.path).first)
        try mac.patch(bytes: 5_000)
        func overwrite(_ url: URL) throws {
            let h = try FileHandle(forUpdating: url)
            try h.seek(toOffset: 700)
            try h.write(contentsOf: Data(count: 90))
            try h.close()
        }
        // An index that says its blocks are a few bytes further on, with its size and date as they were.
        func misplace(_ url: URL) throws {
            let date = try XCTUnwrap(GameFiles.fileStamp(url)).date
            var bytes = try Data(contentsOf: url)
            for entry in 0..<(Int(bytes[0x20]) | Int(bytes[0x21]) << 8) / 18 { bytes[0x28 + entry * 18 + 13] ^= 4 }
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        func shorten(_ url: URL) throws {
            // With its date put back, so only the size says so.
            let date = try XCTUnwrap(GameFiles.fileStamp(url)).date, h = try FileHandle(forUpdating: url)
            try h.truncate(atOffset: h.seekToEnd() - 1_000)
            try h.close()
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        let index = "0300000021.idx"
        let cases: [(String, (URL) throws -> Void)] = [
            ("nothing", { _ in }),
            ("an archive changed", { try overwrite($0.appending(path: "data/data.001")) }),
            ("an archive cut short", { try shorten($0.appending(path: "data/data.002")) }),
            ("an archive missing", { try FileManager.default.removeItem(at: $0.appending(path: "data/data.000")) }),
            ("an index changed", { try misplace($0.appending(path: "data/\(index)")) }),
            ("an index missing", { try FileManager.default.removeItem(at: $0.appending(path: "data/\(index)")) }),
            ("ready.json cut short", { url in
                let ready = url.appending(path: "ready.json")
                try Data(contentsOf: ready).dropLast(20).write(to: ready)
            }),
        ]
        for (what, damage) in cases {
            try? FileManager.default.removeItem(at: cache)
            try FileManager.default.copyItem(at: good, to: cache)
            try damage(cache.appending(path: name))
            let r = try build()
            XCTAssertEqual(r.keptArchives > 0, what == "nothing", what)
            try assertGood(r, what)
        }
        // The same for a build of the store as it is: a damaged one isn't reused.
        let current = try build()
        XCTAssertTrue(current.fromCache)
        try shorten(current.dataDir.appending(path: "data.001"))
        let again = try build()
        XCTAssertFalse(again.fromCache)
        try assertGood(again)
    }

    /// A build of an earlier version isn't built on. One packed whole is the same bytes, so nothing is sent.
    func testAnOlderFormatIsPackedAgain() async throws {
        let device = try device()
        for version in [1, 2] {
            let r = try build(), ready = r.dataDir.deletingLastPathComponent().appending(path: "ready.json")
            try await device.sync(mac, r.dataDir)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: ready)) as? [String: Any])
            json["formatVersion"] = version
            json["files"] = nil
            json["damaged"] = nil
            json["unusedBytes"] = nil
            try JSONSerialization.data(withJSONObject: json).write(to: ready)
            let same = try build()
            XCTAssertFalse(same.fromCache)
            XCTAssertEqual(same.keptArchives, 0)
            let sent = try await device.sync(mac, same.dataDir)
            XCTAssertEqual(sent.store, [:])
        }
    }

    /// Two devices with different games take turns: each build is packed whole for its own games.
    func testAnotherSetOfGames() async throws {
        let both = [SyntheticGameStore.retail, SyntheticGameStore.forever]
        try build()
        try mac.patch(bytes: 5_000)
        let two = try build(both)
        XCTAssertEqual(two.keptArchives, 0)
        try assertGood(two, products: both)
        try mac.patch(SyntheticGameStore.retail, bytes: 5_000)
        let more = try build(both.reversed())
        XCTAssertGreaterThan(more.keptArchives, 0, "the order they're named in doesn't matter")
        try assertGood(more, products: both)
        let one = try build()
        XCTAssertEqual(one.keptArchives, 0)
        try assertGood(one)
    }

    func testAVolumeWithoutClones() throws {
        try build()
        try mac.patch(bytes: 5_000)
        var disk = Compactor.Disk()
        disk.clone = { _, _ in throw POSIXError(.ENOTSUP) }
        let r = try build(disk: disk)
        XCTAssertEqual(r.keptArchives, 0)
        try assertGood(r)
        // A clone that loses the date is no use either: the date is what the device compares.
        try mac.patch(bytes: 5_000)
        disk.clone = { from, to in try Data(contentsOf: from).write(to: to) }
        XCTAssertEqual(try build(disk: disk).keptArchives, 0)
    }

    /// Never more archives than the Mac's own store has.
    func testTooManyArchives() throws {
        mac = try SyntheticGameStore(root: dir.appending(path: "few"), seed: 22, archiveCap: 1_000_000)
        try build()
        try mac.patch(bytes: 5_000)
        let r = try build()
        XCTAssertEqual(r.keptArchives, 0)
        try assertGood(r)
    }

    // MARK: Damaged blocks

    /// A block that doesn't match its key is copied as the Mac has it, and never kept: repaired on the Mac, it's
    /// repaired on the device. One that's damaged on the Mac after a good copy leaves the good one.
    func testABlockDamagedThenRepaired() async throws {
        let device = try device()
        let block = mac.wanted().filter { !$0.paired }[20], good = try mac.bytes(of: block)
        for at in [10, 24, 45, block.size - 20] {  // the local header, its checksum, the BLTE header, a chunk
            try? FileManager.default.removeItem(at: cache)
            try mac.overwrite(block, at: at, with: Data([good[at] ^ 0xFF]))
            let bad = try build()
            XCTAssertEqual(bad.damagedBlocks, 1, "byte \(at)")
            try await device.sync(mac, bad.dataDir)
            try mac.overwrite(block, at: 0, with: good)
            try mac.touchIndexes(newBuild: false)
            let r = try build()
            XCTAssertGreaterThan(r.keptArchives, 0)
            try assertGood(r, "byte \(at)")
            try await device.sync(mac, r.dataDir)
            XCTAssertEqual(try device.unreadable(mac), 0, "byte \(at)")
        }
        try mac.overwrite(block, at: 300, with: Data(count: 40))
        try mac.touchIndexes(newBuild: false)
        let kept = try build()
        XCTAssertEqual(kept.damagedBlocks, 0)
        try mac.overwrite(block, at: 0, with: good)
        XCTAssertEqual(try FakeDevice.unreadable(in: kept.dataDir, mac), 0)
    }

    // MARK: Stopped and full

    /// A built store, then patched, with few archives: the tests that stop a build at each of its steps make it
    /// again for each.
    private func smallPatchedStore() throws {
        mac = try SyntheticGameStore(root: dir.appending(path: "small"), seed: 23, foreverBytes: 450_000, archiveCap: 110_000)
        try build()
        try mac.patch(bytes: 5_000)
    }

    /// Whether to try a step: every one but the 13 indexes in the middle, which the same lines write.
    private func isTried(_ step: String) -> Bool {
        guard step.hasSuffix(".idx") else { return !step.hasPrefix("delete") }
        return ["00", "07", "0f"].contains(step.split(separator: " ")[1].prefix(2))
    }

    /// The steps of a build on the last one, and of one packed whole beside it.
    private func steps(packAll: Bool) throws -> [String] {
        var steps: [String] = [], disk = Compactor.Disk()
        disk.willChange = { steps.append($0) }
        let copy = try copyOfCache("steps-\(packAll)")
        try build(in: copy, packAll: packAll, disk: disk)
        return steps
    }

    /// Killed before any change to the cache: there's always a whole build in it, and the next Play ends right.
    func testKilledAtEveryStep() throws {
        try smallPatchedStore()
        for packAll in [false, true] {
            let work = try copyOfCache("kill-\(packAll)")
            var states: [(String, URL)] = [], disk = Compactor.Disk()
            disk.willChange = { step in
                guard self.isTried(step) || step.hasPrefix("delete") else { return }
                let to = self.dir.appending(path: "killed-\(packAll)-\(states.count)")
                try FileManager.default.copyItem(at: work, to: to)
                states.append((step, to))
            }
            try build(in: work, packAll: packAll, disk: disk)
            XCTAssertTrue(states.contains { $0.0 == "publish" } && states.contains { $0.0.hasPrefix("delete") })
            for (step, state) in states {
                let whole = try FileManager.default.contentsOfDirectory(atPath: state.path).filter { !$0.contains(".building-") }
                XCTAssertGreaterThanOrEqual(whole.count, 1, step)
                for name in whole { XCTAssertEqual(try stamps(state.appending(path: "\(name)/data")).count, try manifestFiles(state.appending(path: name)), step) }
                let r = try build(in: state)
                XCTAssertTrue(r.keptArchives > 0 || r.fromCache, step)
                try assertGood(r, "killed before: \(step)")
                try FileManager.default.removeItem(at: state)
            }
        }
    }

    private func manifestFiles(_ build: URL) throws -> Int {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: build.appending(path: "ready.json"))) as? [String: Any]
        return try XCTUnwrap(json?["files"] as? [String: Any]).count
    }

    /// Cancelled at every step: nothing is published, nothing is left over, and the last build is still there.
    func testCancelledAtEveryStep() throws {
        try smallPatchedStore()
        let before = try FileManager.default.contentsOfDirectory(atPath: cache.path)
        for packAll in [false, true] {
            for (n, step) in try steps(packAll: packAll).enumerated() where isTried(step) {
                var disk = Compactor.Disk(), at = 0
                disk.willChange = { _ in
                    defer { at += 1 }
                    if at == n { throw CancellationError() }
                }
                XCTAssertThrowsError(try build(packAll: packAll, disk: disk), step) { XCTAssertTrue($0 is CancellationError, "\(step): \($0)") }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), before, step)
            }
        }
        let r = try build()
        XCTAssertGreaterThan(r.keptArchives, 0)
        try assertGood(r)
    }

    /// A real cancelled task stops the build too, not only the steps above.
    func testACancelledTask() async throws {
        try build()
        try mac.patch(bytes: 5_000)
        let (root, cache, cap) = (mac.root, cache!, cap), writes = Locked(0)
        let task = Task.detached {
            var disk = Compactor.Disk()
            disk.chunkBytes = 20_000
            disk.willChange = { if $0.hasPrefix("write data.") { withUnsafeCurrentTask { $0?.cancel() } } }
            disk.write = { handle, bytes in
                writes.withLock { $0 += 1 }
                try handle.write(contentsOf: bytes)
            }
            _ = try GameStoreCompactor.prepare(root: root, products: [SyntheticGameStore.forever], cacheBase: cache,
                                               maxArchiveBytes: cap, minFreeMarginBytes: -1, packAll: true, disk: disk)
        }
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(writes.value, 1)
        XCTAssertGreaterThan(try build().keptArchives, 0)
    }

    /// The disk full at any one write: a build packed whole, or the same one, is published in its place.
    func testDiskFullAtEveryWrite() throws {
        try smallPatchedStore()
        for packAll in [false, true] {
            for (n, step) in try steps(packAll: packAll).enumerated() where isTried(step) {
                let work = try copyOfCache("full-\(packAll)-\(n)")
                var disk = Compactor.Disk(), at = 0
                disk.willChange = { _ in
                    defer { at += 1 }
                    if at == n { throw CocoaError(.fileWriteOutOfSpace) }
                }
                let r = try build(in: work, packAll: packAll, disk: disk)
                XCTAssertEqual(r.keptArchives, 0, step)
                try assertGood(r, "full at: \(step)")
                try FileManager.default.removeItem(at: work)
            }
        }
    }

    /// The write itself failing, while the next chunk is being read: half of it is there, and the build isn't.
    func testAWriteThatFailsHalfway() throws {
        try smallPatchedStore()
        let writes = try steps(packAll: true).filter { $0.hasPrefix("write data.") }.count
        XCTAssertGreaterThan(writes, 6)
        for n in 0..<writes {
            let work = try copyOfCache("half-\(n)"), done = Locked(0)
            var disk = Compactor.Disk()
            disk.write = { handle, bytes in
                let at = done.withLock { $0 += 1; return $0 - 1 }
                guard at == n else { return try handle.write(contentsOf: bytes) }
                try handle.write(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[..<(bytes.count / 2)]))
                throw POSIXError(.ENOSPC)
            }
            let r = try build(in: work, packAll: true, disk: disk)
            XCTAssertGreaterThan(done.value, n + 1)
            try assertGood(r, "write \(n)")
            try FileManager.default.removeItem(at: work)
        }
        // One that isn't for space ends the build, with the last one still there.
        let before = try FileManager.default.contentsOfDirectory(atPath: cache.path)
        var disk = Compactor.Disk()
        disk.write = { _, _ in throw POSIXError(.EIO) }
        XCTAssertThrowsError(try build(packAll: true, disk: disk)) { XCTAssertEqual(($0 as? POSIXError)?.code, .EIO, "\($0)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), before)
    }

    /// A disk that stays full, with less than a build held by the last one: it fails, and the last build stays.
    func testADiskThatStaysFull() throws {
        try build()
        let before = try copyOfCache("before"), name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: before.path).first)
        try mac.patch(bytes: 5_000)
        var disk = Compactor.Disk(), free: Int64 = 1 << 40
        disk.freeBytes = { _ in free }
        disk.willChange = { step in
            guard step.hasPrefix("write") else { return }
            free = 1_000
            throw CocoaError(.fileWriteOutOfSpace)
        }
        XCTAssertThrowsError(try build(margin: 5_000_000, disk: disk)) { XCTAssertTrue($0 is Compactor.NoMacSpace, "\($0)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), [name])
        XCTAssertEqual(try stamps(cache.appending(path: "\(name)/data")), try stamps(before.appending(path: "\(name)/data")))
        XCTAssertGreaterThan(try build().keptArchives, 0)
    }

    /// How much room there is decides what's done: both builds side by side, the last one given up first (all
    /// a rebuild ever needed), or, without room for that, an error with the last build still there.
    func testRoomForOneBuildOrTwo() throws {
        let first = try build(), margin: Int64 = 1_000_000, name = first.cacheKey
        try mac.patch(bytes: 5_000)
        let needed = try Compactor.analyze(root: mac.root, products: [SyntheticGameStore.forever]).compactedBytes + margin
        // Free space as a disk with this much gives it: more once the last build is deleted.
        func attempt(free: Int64, clones: Bool, _ label: String) throws -> (Compactor.Result?, lastBuildKeptUntilPublished: Bool) {
            let work = try copyOfCache("room-\(label)")
            var disk = Compactor.Disk(), kept = false
            let there = { FileManager.default.fileExists(atPath: work.appending(path: name).path) }
            disk.freeBytes = { _ in free + (there() ? 0 : first.totalBytes) }
            if !clones { disk.clone = { _, _ in throw POSIXError(.ENOTSUP) } }
            disk.willChange = { if $0 == "publish" { kept = there() } }
            let r = try? build(in: work, margin: margin, disk: disk)
            if let r { try assertGood(r, label) } else { XCTAssertTrue(there(), label) }
            return (r, kept)
        }
        let small = try attempt(free: margin + 1_400_000, clones: true, "room to add")
        XCTAssertGreaterThan(try XCTUnwrap(small.0).keptArchives, 0)
        let two = try attempt(free: needed, clones: false, "room for two")
        XCTAssertEqual(two.0?.keptArchives, 0)
        XCTAssertTrue(two.lastBuildKeptUntilPublished)
        // What a rebuild needed before it could keep anything: enough once the last build is gone.
        let one = try attempt(free: needed - first.totalBytes, clones: true, "room for one")
        XCTAssertEqual(one.0?.keptArchives, 0)
        XCTAssertFalse(one.lastBuildKeptUntilPublished)
        let none = try attempt(free: needed - first.totalBytes - 500_000, clones: true, "no room")
        XCTAssertNil(none.0)
    }

    /// For a device without room for the unused blocks: the same games packed whole, the cached build replaced.
    func testPackingWhatWasKept() throws {
        try build()
        try mac.patch(bytes: 20_000)
        let kept = try build()
        XCTAssertGreaterThan(kept.unusedBytes, 0)
        let packed = try build(packAll: true)
        XCTAssertEqual(packed.cacheKey, kept.cacheKey)
        XCTAssertEqual(packed.unusedBytes, 0)
        XCTAssertLessThan(packed.totalBytes, kept.totalBytes)
        try assertGood(packed)
        XCTAssertTrue(try build(packAll: true).fromCache)
        XCTAssertTrue(try build().fromCache)
    }

    // MARK: The Mac's store changing

    /// Battle.net writes to the store at any step of a build: what's published is the store as it is after.
    func testTheMacsStoreChangesDuringABuild() throws {
        try smallPatchedStore()
        for n in 0..<(try steps(packAll: false).count) where n % 4 == 0 {
            let work = try copyOfCache("changing-\(n)")
            var disk = Compactor.Disk(), at = 0, published = false
            disk.willChange = { step in
                defer { at += 1 }
                if step == "publish" { published = true }
                if at == n && !published { try self.mac.patch(bytes: 4_000) }
            }
            try assertGood(try build(in: work, disk: disk), "changed at step \(n)")
            try FileManager.default.removeItem(at: work)
        }
        // One that never stops changing: no build, and the last one is still there.
        let before = try FileManager.default.contentsOfDirectory(atPath: cache.path)
        var disk = Compactor.Disk()
        disk.willChange = { if $0 == "write ready.json" { try self.mac.touchIndexes() } }
        XCTAssertThrowsError(try build(disk: disk)) { XCTAssertTrue($0 is Compactor.StillChanging, "\($0)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), before)
    }
}

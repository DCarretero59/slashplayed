import CryptoKit
import XCTest

/// Sending a patch to a device that has all of the Mac's games (`GameStoreCompactor.prepareWhole`).
final class WholeStoreTests: XCTestCase {
    private typealias C = GameStoreCompactor
    private let cap = 110_000, both = [SyntheticGameStore.forever, SyntheticGameStore.retail]
    private var dir: URL!, cache: URL!, mac: SyntheticGameStore!

    override func setUpWithError() throws {
        dir = try scratchFolder("whole")
        cache = dir.appending(path: "sent")
        let staging = GameFiles.stagingFolder
        GameFiles.stagingFolder = dir.appending(path: "staging")
        addTeardownBlock { GameFiles.stagingFolder = staging }
        mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 31, archiveCap: 110_000)
    }

    @discardableResult
    private func build(held: Int64 = .max, free: Int64 = -1, startOver: Bool = false, since: Date? = nil,
                       disk: C.Disk = .init()) throws -> C.Result {
        try C.prepareWhole(root: mac.root, cacheBase: cache, maxArchiveBytes: cap, maxHeldBytes: held, minFreeBytes: free,
                           startOver: startOver, packedSince: since, disk: disk)
    }
    /// What a set takes on this Mac: its added archives, and what Battle.net has overwritten in the others since.
    private func held(_ r: C.Result) throws -> Int64 {
        try archives(r.dataDir).reduce(Int64(0)) { sum, name in
            let url = r.dataDir.appending(path: name), size = try XCTUnwrap(GameFiles.fileStamp(url)).size
            let ranges = C.rewritten(mac.data.appending(path: name), url)
            return sum + (ranges.map { $0.reduce(Int64(0)) { $0 + Int64(min($1.upperBound, Int(size)) - min($1.lowerBound, Int(size))) } } ?? size)
        }
    }
    private func archives(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("data.") }.sorted()
    }
    private func device(_ name: String = "device") throws -> FakeDevice { try FakeDevice(root: dir.appending(path: name)) }
    private func bad(_ d: FakeDevice) throws -> Int { try both.reduce(0) { try $0 + d.unreadable(mac, $1) } }
    private func bad(_ r: C.Result) throws -> Int { try both.reduce(0) { try $0 + FakeDevice.unreadable(in: r.dataDir, mac, $1) } }
    private func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: cache.path)) ?? []).sorted() }
    private func newBytes(_ change: () throws -> Void) throws -> Int64 {
        let had = Set(both.flatMap { mac.wanted($0) }.map(\.prefix))
        try change()
        return both.flatMap { mac.wanted($0) }.filter { !had.contains($0.prefix) }.reduce(0) { $0 + Int64($1.size) }
    }

    /// The first set is what a device that was sent the Mac's own store has: nothing goes.
    func testTheFirstSetIsWhatTheDeviceHas() async throws {
        let d = try device()
        let whole = try await d.sync(mac, nil)
        XCTAssertGreaterThan(whole.archives.count, 15)
        let r = try build(), sent = try await d.sync(mac, r.dataDir)
        XCTAssertEqual(sent.store, [:])
        XCTAssertEqual(try bad(d), 0)
        XCTAssertTrue(try build().fromCache)
        let bytes = try newBytes { try mac.patch(bytes: 20_000) }
        let next = try build(), after = try await d.sync(mac, next.dataDir)
        XCTAssertEqual(next.keptArchives, r.archiveCount)
        XCTAssertLessThanOrEqual(after.archiveBytes, bytes + 480 * 2)
        XCTAssertEqual(try bad(d), 0)
    }

    /// Many patches of both games, moves, and rewritten indexes; one device always synced, one now and then.
    func testManyPatches() async throws {
        let often = try device("often"), rarely = try device("rarely")
        for d in [often, rarely] { try await d.sync(mac, nil) }
        var seen: [String: SHA256.Digest] = [:], cleared = 0, restarts = 0, added = 0, macs = Set<String>()
        for step in 0..<40 {
            switch step % 5 {
            case 0 where step > 0: try mac.move(4, both[step / 5 % 2])
            case 3: try mac.touchIndexes(newBuild: step % 2 == 0)
            default: if step > 0 { try mac.patch(both[step % 2], bytes: 24_000) }
            }
            for name in try FileManager.default.contentsOfDirectory(atPath: mac.data.path) {
                macs.insert("\(name) \(try XCTUnwrap(GameFiles.fileStamp(mac.data.appending(path: name))))")
            }
            let r = try build(held: 700_000), takes = try held(r)
            XCTAssertEqual(try bad(r), 0, "step \(step)")
            XCTAssertEqual(r.damagedBlocks, 0)
            XCTAssertEqual(names().count, 1)
            // The headers of the archives added, and the end of a rewritten one's last page, aside.
            XCTAssertLessThanOrEqual(takes, 720_000, "step \(step)")
            if step > 0 && r.keptArchives == 0 { restarts += 1 }
            if r.archiveCount - r.keptArchives > 4 && r.keptArchives > 0 { cleared += 1 }
            added = max(added, r.addedArchives)
            // The added ones are indexed to their very end, as the Mac's are.
            var end: [Int: Int] = [:]
            for e in try C.readFullIndexes(in: r.dataDir).entriesByKey.values.joined() { end[e.archive] = max(end[e.archive] ?? 0, e.offset + Int(e.size)) }
            for name in try archives(r.dataDir) {
                let stamp = try XCTUnwrap(GameFiles.fileStamp(r.dataDir.appending(path: name)))
                if C.contentDates.contains(stamp.date) { XCTAssertEqual(end[Int(name.suffix(3))!], Int(stamp.size), "\(name) step \(step)") }
            }
            for name in try FileManager.default.contentsOfDirectory(atPath: r.dataDir.path) {
                let url = r.dataDir.appending(path: name), stamp = try XCTUnwrap(GameFiles.fileStamp(url))
                let digest = SHA256.hash(data: try Data(contentsOf: url))
                if C.contentDates.contains(stamp.date) { XCTAssertEqual(stamp.date, C.contentDate(digest), "\(name) isn't dated by its bytes") }
                else { XCTAssertTrue(macs.contains("\(name) \(stamp)"), "\(name) isn't the Mac's as it ever was") }
                if let was = seen.updateValue(digest, forKey: "\(name) \(stamp)") { XCTAssertEqual(was, digest, name) }
            }
            try await often.sync(mac, r.dataDir)
            XCTAssertEqual(try bad(often), 0, "step \(step)")
            if step % 9 == 8 { try await rarely.sync(mac, r.dataDir); XCTAssertEqual(try bad(rarely), 0, "step \(step)") }
        }
        XCTAssertGreaterThan(cleared, 0)
        XCTAssertGreaterThan(added, 2)
        XCTAssertEqual(restarts, 0)
        // Back to the Mac's own files: what they don't replace is deleted.
        try await often.sync(mac, nil)
        XCTAssertEqual(try bad(often), 0)
        let left = try FileManager.default.contentsOfDirectory(atPath: often.store.path).filter { $0.hasPrefix("data.") }.count
        XCTAssertEqual(left, try FileManager.default.contentsOfDirectory(atPath: mac.data.path).filter { $0.hasPrefix("data.") }.count)
    }

    /// A block damaged on the Mac when it was cloned, then repaired: in its place, in another, with and without a
    /// change to the indexes.
    func testARepairedBlockIsSent() async throws {
        for paired in [false, true] { for how in ["in place", "in place, no index", "moved"] {
            cache = dir.appending(path: "sent-\(paired)-\(how)")
            mac = try SyntheticGameStore(root: dir.appending(path: "mac-\(paired)-\(how)"), seed: 32, archiveCap: 110_000)
            let d = try device("d-\(paired)-\(how)"), b = mac.wanted().filter { $0.paired == paired }[17], good = try mac.bytes(of: b)
            try mac.overwrite(b, at: 60, with: Data([good[60] ^ 0xFF]))
            try await d.sync(mac, nil)
            try await d.sync(mac, build().dataDir)
            try mac.overwrite(b, at: 0, with: good)
            switch how {
            case "in place": try mac.touchIndexes(newBuild: false)
            case "moved": try mac.move(both.count * 100)
            default: break
            }
            let r = try build()
            XCTAssertGreaterThan(r.keptArchives, 0)
            XCTAssertEqual(try bad(r), 0, "\(paired) \(how)")
            let sent = try await d.sync(mac, r.dataDir)
            XCTAssertEqual(try bad(d), 0, "\(paired) \(how)")
            XCTAssertLessThan(sent.archives.count, 3)
        } }
    }

    /// Where Battle.net wrote is found: exactly the pages it wrote, whatever the archive's date says.
    func testRewrittenRanges() throws {
        let a = dir.appending(path: "a"), b = dir.appending(path: "b")
        try Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7 >> 3) }).write(to: a)
        XCTAssertEqual(clonefile(a.path, b.path, 0), 0)
        XCTAssertEqual(C.rewritten(a, b), [])
        let h = try FileHandle(forUpdating: a)
        for at in [3, 700_000, 1_999_990] { try h.seek(toOffset: UInt64(at)); try h.write(contentsOf: Data([1, 2, 3])) }
        try h.synchronize()
        try h.close()
        let ranges = try XCTUnwrap(C.rewritten(a, b)), x = try Data(contentsOf: a), y = try Data(contentsOf: b)
        for i in x.indices where x[i] != y[i] { XCTAssertTrue(ranges.contains { $0.contains(i) }, "\(i)") }
        XCTAssertLessThan(ranges.reduce(0) { $0 + $1.count }, 200_000)
    }

    /// No room for the new blocks: the Mac's store as it is, which takes none.
    func testWithoutRoom() async throws {
        var disk = C.Disk()
        try build()
        try mac.patch(bytes: 30_000)
        disk.freeBytes = { _ in 1_000 }
        let r = try build(free: 0, disk: disk)
        XCTAssertEqual(r.keptArchives, 0)
        XCTAssertEqual(try bad(r), 0)
        XCTAssertEqual(names().count, 1)
        let d = try device()
        try await d.sync(mac, nil)
        let sent = try await d.sync(mac, r.dataDir)
        XCTAssertEqual(sent.store, [:], "it's the Mac's own store")
    }

    /// Stopped, killed (the folder it was writing left there), or failed at every step, of a first set and of a rebuild:
    /// what's there afterwards is a build that gives every block.
    func testStoppedAtEveryStep() async throws {
        for rebuild in [false, true] {
            if rebuild { try build(); try mac.patch(bytes: 8_000) }
            let start = dir.appending(path: "start-\(rebuild)")
            if rebuild { try FileManager.default.copyItem(at: cache, to: start) }
            func reset() throws {
                try? FileManager.default.removeItem(at: cache)
                if rebuild { try FileManager.default.copyItem(at: start, to: cache) }
            }
            var steps = 0, disk = C.Disk()
            disk.willChange = { _ in steps += 1 }
            try reset(); try build(disk: disk)
            let all = steps
            XCTAssertGreaterThan(all, 20)
            for (kind, stride) in [("cancel", 3), ("full", 4), ("kill", 3)] {
                for stop in Swift.stride(from: 1, through: all, by: stride) {
                    try reset()
                    var n = 0, left: URL?
                    disk.willChange = { _ in
                        n += 1
                        guard n == stop || kind == "full" && n > stop && n < stop + 2 else { return }
                        if kind == "kill", let half = self.names().first(where: { $0.contains(".building-") }) {
                            left = self.cache.appending(path: half + "x")
                            try? FileManager.default.copyItem(at: self.cache.appending(path: half), to: left!)
                        }
                        if kind == "full" { throw POSIXError(.ENOSPC) }
                        throw CancellationError()
                    }
                    _ = try? build(disk: disk)
                    for name in names() where !name.contains(".building-") {
                        let index = try? C.readFullIndexes(in: cache.appending(path: name + "/data"))
                        XCTAssertEqual(index?.versions.count, 16, "\(kind) \(stop)")
                    }
                    let r = try build()
                    XCTAssertEqual(try bad(r), 0, "\(kind) \(stop)")
                    XCTAssertEqual(names().count, 1, "\(kind) \(stop)")
                }
            }
        }
    }

    /// Battle.net writes while the first set or a rebuild is made.
    func testBattleNetWritesMeanwhile() throws {
        for rebuild in [false, true] {
            for at in ["keep data.004", "keep 0", "write ready.json", "publish"] {
                cache = dir.appending(path: "during-\(rebuild)-\(at)")
                if rebuild { try build(); try mac.patch(bytes: 5_000) }
                var done = false, disk = C.Disk()
                disk.willChange = { what in
                    guard !done, what.hasPrefix(at) else { return }
                    done = true
                    try! self.mac.patch(bytes: 5_000)
                }
                let r = try build(disk: disk)
                if at == "publish" {
                    // After the last look: a whole build of the store as it was, and the next one follows.
                    XCTAssertEqual(try bad(build()), 0)
                } else { XCTAssertEqual(try bad(r), 0, "\(rebuild) \(at)") }
            }
            cache = dir.appending(path: "always-\(rebuild)")
            var disk = C.Disk()
            disk.willChange = { if $0 == "write ready.json" { try! self.mac.patch(bytes: 2_000) } }
            XCTAssertThrowsError(try build(disk: disk)) { XCTAssertTrue($0 is C.StillChanging) }
        }
    }

    /// The device's client wrote in an archive, made one of its own, or wrote an index.
    func testTheDevicesClientWrote() async throws {
        let d = try device()
        try await d.sync(mac, nil)
        try build()
        try mac.patch(bytes: 5_000)
        let r = try build(), n = String(format: "data.%03d", r.archiveCount)
        try await d.sync(mac, r.dataDir)
        let h = try FileHandle(forUpdating: d.store.appending(path: "data.003"))
        try h.seek(toOffset: 9_000); try h.write(contentsOf: Data(count: 3_000)); try h.close()
        try Data(count: 50_000).write(to: d.store.appending(path: n))
        let same = try await d.sync(mac, build().dataDir)
        XCTAssertEqual(same.archives, ["data.003"])
        XCTAssertEqual(try bad(d), 0)
        try mac.patch(bytes: 90_000)
        let sent = try await d.sync(mac, build().dataDir)
        XCTAssertFalse(sent.archives.contains("data.003"))
        XCTAssertEqual(try bad(d), 0)
        // An index newer than any of the Mac's: the store stays as it is, as today.
        let index = try C.readFullIndexes(in: d.store).newestNames[4]!
        try FileManager.default.copyItem(at: d.store.appending(path: index), to: d.store.appending(path: "0400000fff.idx"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 3_000_000_000)], ofItemAtPath: d.store.appending(path: "0400000fff.idx").path)
        for from in [nil, try build().dataDir] {
            let plan = try await d.plan(mac, from)
            XCTAssertEqual(plan.storeKept, .deviceWrote(1))
            XCTAssertFalse(plan.copies.contains(where: GameFiles.isStore))
        }
    }

    /// One game ticked off and on again: nothing of the other is left on the device in between.
    func testSwitchingGames() async throws {
        let d = try device()
        try await d.sync(mac, build().dataDir)
        try mac.patch(bytes: 30_000)
        try await d.sync(mac, build().dataDir)
        let one = try C.prepare(root: mac.root, products: [SyntheticGameStore.forever], cacheBase: dir.appending(path: "compacted"),
                                maxArchiveBytes: cap, minFreeMarginBytes: -1)
        try await d.sync(mac, one.dataDir)
        XCTAssertEqual(try d.unreadable(mac), 0)
        XCTAssertEqual(try archives(d.store).count, one.archiveCount)
        try await d.sync(mac, build().dataDir)
        XCTAssertEqual(try bad(d), 0)
    }

    /// A device without room for the added archives gets the Mac's store as it is, and the next patch builds on that.
    func testStartingOver() async throws {
        let d = try device()
        try await d.sync(mac, build().dataDir)
        try mac.patch(bytes: 60_000)
        let r = try build()
        XCTAssertGreaterThan(r.addedArchives, 0)
        XCTAssertGreaterThan(r.unusedBytes, 30_000)
        try await d.sync(mac, r.dataDir)
        let over = try build(startOver: true)
        XCTAssertEqual([over.addedArchives, Int(over.unusedBytes), names().count], [0, 0, 1])
        XCTAssertFalse(over.fromCache)
        XCTAssertTrue(try build(startOver: true).fromCache)
        try await d.sync(mac, over.dataDir)
        XCTAssertEqual(try bad(d), 0)
        XCTAssertEqual(try archives(d.store), try archives(mac.data))
        try mac.patch(bytes: 5_000)
        XCTAssertGreaterThan(try build().keptArchives, 0)
    }

    /// For a device that's sent everything again, nothing of a set from before that was asked for: neither the archives
    /// added to it nor its clones. One started since is used, until the Mac's store changes.
    func testStartedSince() throws {
        try build()
        try mac.patch(bytes: 60_000)
        let old = try build()
        XCTAssertGreaterThan(old.addedArchives, 0)
        for name in try archives(old.dataDir) {
            let url = old.dataDir.appending(path: name), date = try XCTUnwrap(GameFiles.fileStamp(url)).date
            try Data(Data(contentsOf: url).map { ~$0 }).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        // Nothing shows it: without the request it's used.
        XCTAssertTrue(try build().fromCache)
        let asked = Date()
        XCTAssertTrue(C.hasWhole(root: mac.root, cacheBase: cache))
        XCTAssertFalse(C.hasWhole(root: mac.root, cacheBase: cache, packedSince: asked))
        let fresh = try build(since: asked)
        XCTAssertFalse(fresh.fromCache)
        XCTAssertEqual([fresh.addedArchives, try bad(fresh), names().count], [0, 0, 1])
        for name in try archives(mac.data) { XCTAssertEqual(try Data(contentsOf: fresh.dataDir.appending(path: name)), try Data(contentsOf: mac.archive(Int(name.suffix(3))!)), name) }
        XCTAssertTrue(try build(since: asked).fromCache)
        XCTAssertTrue(C.hasWhole(root: mac.root, cacheBase: cache, packedSince: asked))
        XCTAssertFalse(try build(since: Date()).fromCache)
        // A patch before it's done: started again, not built on.
        try mac.patch(bytes: 5_000)
        let next = try build(since: asked)
        XCTAssertEqual([next.addedArchives, try bad(next)], [0, 0])
        // Built on one started since, a set isn't.
        try mac.patch(bytes: 5_000)
        XCTAssertGreaterThan(try build().addedArchives, 0)
        XCTAssertFalse(try build(since: asked).fromCache)
    }

    /// Short of space, a set isn't made, and one that's there goes, whether a Play or a look in between finds it.
    func testAMacShortOfSpace() throws {
        var disk = C.Disk(), free: Int64 = 1_000_000
        disk.freeBytes = { _ in free }
        try build(free: 1_000_000, disk: disk)
        XCTAssertNil(C.dropWhole(isUsed: true, cacheBase: cache, minFreeBytes: 1_000_000, disk: disk))
        XCTAssertEqual(names().count, 1)
        free -= 1
        XCTAssertThrowsError(try build(free: 1_000_000, disk: disk)) { XCTAssertTrue($0 is C.NoWholeSet) }
        XCTAssertEqual(names(), [])
        XCTAssertThrowsError(try build(free: 1_000_000, disk: disk))
        free += 1
        try build(free: 1_000_000, disk: disk)
        free -= 1
        XCTAssertNotNil(C.dropWhole(isUsed: true, cacheBase: cache, minFreeBytes: 1_000_000, disk: disk))
        XCTAssertEqual(names(), [])
        XCTAssertNil(C.dropWhole(isUsed: true, cacheBase: cache, minFreeBytes: 1_000_000, disk: disk), "nothing left to say")
        // What's written leaves that much free too.
        free = 1_020_000 + 17 * 65_536
        try build(free: 1_000_000, disk: disk)
        try mac.patch(bytes: 40_000)
        XCTAssertEqual(try build(free: 1_000_000, disk: disk).addedArchives, 0)
    }

    /// The room a set leaves is what Battle.net can write, so it's what's really free, not what macOS might clear.
    func testTheSpaceThatCounts() throws {
        let free = try XCTUnwrap(C.unusedBytes(at: dir))
        let all = try XCTUnwrap(FileManager.default.attributesOfFileSystem(forPath: dir.path)[.systemFreeSize] as? Int64)
        XCTAssertLessThan(abs(free - all), 2_000_000_000)
        XCTAssertGreaterThan(C.minWholeFreeBytes, 25_200_000_000)
        XCTAssertLessThanOrEqual(C.maxWholeHeldBytes, 12_000_000_000)
    }

    func testASetNothingUsesIsDeleted() throws {
        XCTAssertNil(C.dropWhole(isUsed: false, cacheBase: cache))
        try build()
        XCTAssertNil(C.dropWhole(isUsed: true, cacheBase: cache, minFreeBytes: 0))
        XCTAssertNotNil(C.dropWhole(isUsed: false, cacheBase: cache, minFreeBytes: 0))
        XCTAssertEqual(names(), [])
        XCTAssertEqual(try archives(mac.data).count, mac.wanted().map(\.archive).max()! + 1)
    }

    /// Nor is it in a backup, which would hold all of it.
    func testNotBackedUp() throws {
        try build()
        XCTAssertEqual(try URL(fileURLWithPath: cache.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    /// A Play with nothing new asks for the set by its name alone: no index is read, and nothing is written.
    func testNothingNewReadsNoIndex() throws {
        let made = try build()
        XCTAssertTrue(C.hasWhole(root: mac.root, cacheBase: cache))
        let index = try C.readFullIndexes(mac.root).newestNames.values.map { mac.data.appending(path: $0) }
        for url in index { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path) }
        var disk = C.Disk()
        disk.willChange = { XCTFail($0) }
        let again = try build(disk: disk)
        XCTAssertTrue(again.fromCache)
        XCTAssertEqual(again.dataDir, made.dataDir)
        for url in index { try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        try mac.touchIndexes(newBuild: false)
        XCTAssertFalse(C.hasWhole(root: mac.root, cacheBase: cache))
    }

    /// The first set is the Mac's indexes, dates and all: they're looked at again before they're built on.
    func testADamagedSetIsStartedOver() throws {
        for fault in ["index", "archive", "manifest"] {
            cache = dir.appending(path: "sent-\(fault)")
            let r = try build(), name = fault == "archive" ? "data.004" : try C.readFullIndexes(in: r.dataDir).newestNames[6]!
            let url = fault == "manifest" ? r.dataDir.deletingLastPathComponent().appending(path: "ready.json") : r.dataDir.appending(path: name)
            let date = try XCTUnwrap(GameFiles.fileStamp(url)).date, h = try FileHandle(forUpdating: url)
            try h.seek(toOffset: 700)
            try h.write(contentsOf: Data([1, 2, 3, 4, 5]))
            try h.close()
            // An index is told by its bytes even when its date says nothing.
            if fault == "index" { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path) }
            try mac.patch(bytes: 5_000)
            let next = try build()
            XCTAssertEqual(next.keptArchives, 0, fault)
            XCTAssertEqual(try bad(next), 0, fault)
        }
    }

    /// Archives past the Mac's last have headers of their own, right for their place and in the right index.
    func testTheHeadersOfAddedArchives() throws {
        try build()
        try mac.patch(bytes: 5_000)
        let r = try build(), last = String(format: "data.%03d", r.archiveCount - 1)
        XCTAssertFalse(try archives(mac.data).contains(last))
        let header = try [UInt8](Data(contentsOf: r.dataDir.appending(path: last)).prefix(480)), index = try C.readFullIndexes(in: r.dataDir)
        var keys = Set<GameStore.KeyPrefix>()
        for i in 0..<16 {
            let h = Array(header[(i * 30)..<(i * 30 + 30)]), key = GameStore.KeyPrefix(h[7..<16].reversed())
            h.withUnsafeBufferPointer { p in
                XCTAssertEqual(h[22..<26].reversed().reduce(0) { $0 << 8 | UInt32($1) }, C.checksumA(p))
                XCTAssertEqual(h[26..<30].reversed().reduce(0) { $0 << 8 | UInt32($1) }, C.checksumB(p, archive: r.archiveCount - 1, offset: i * 30))
            }
            XCTAssertEqual(index.entriesByKey[key], [.init(bucket: i, archive: r.archiveCount - 1, offset: i * 30, size: 30)])
            let x = h[7..<16].reduce(0, ^)
            XCTAssertEqual((Int((x & 15) ^ (x >> 4)) + 1) & 15, i)
            keys.insert(key)
        }
        XCTAssertEqual(keys.count, 16)
    }

    // MARK: Real disks

    /// A small disk of its own, as `format`, unmounted after the test.
    private func image(_ format: String, megabytes: Int) throws -> URL {
        let file = dir.appending(path: "\(UUID().uuidString).dmg"), at = dir.appending(path: "disk-\(UUID().uuidString.prefix(8))")
        try TestShell.check("/usr/bin/hdiutil", ["create", "-size", "\(megabytes)m", "-fs", format, "-volname", "sp-test", file.path])
        try TestShell.check("/usr/bin/hdiutil", ["attach", file.path, "-nobrowse", "-mountpoint", at.path])
        addTeardownBlock { _ = try? TestShell.check("/usr/bin/hdiutil", ["detach", at.path, "-force"]) }
        return at
    }

    /// The game on a disk that isn't APFS, or on another than the companion's: there's no set, before any index is read.
    func testAVolumeWithoutClones() throws {
        let hfs = try image("HFS+", megabytes: 40), here = cache!
        for (root, set) in [(hfs.appending(path: "mac"), hfs.appending(path: "sent")), (hfs.appending(path: "mac"), here), (mac.root, hfs.appending(path: "other"))] {
            if root != mac.root, !FileManager.default.fileExists(atPath: root.path) { try FileManager.default.copyItem(at: mac.root, to: root) }
            var disk = C.Disk()
            disk.willChange = { XCTFail($0) }
            XCTAssertThrowsError(try C.prepareWhole(root: root, cacheBase: set, maxArchiveBytes: cap, minFreeBytes: -1, disk: disk)) {
                guard case C.NoWholeSet.volume = $0 else { return XCTFail("\($0)") }
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: set.path), [])
        }
    }

    /// The Mac's disk full while a rebuild writes: the Mac's store as it is, or no set, and never half of one.
    func testAFullDisk() async throws {
        let disk = try image("APFS", megabytes: 80), fm = FileManager.default
        mac = try SyntheticGameStore(root: disk.appending(path: "mac"), seed: 33, foreverBytes: 3_000_000, archiveCap: 400_000)
        cache = disk.appending(path: "sent")
        let d = try device()
        try await d.sync(mac, nil)
        try build()
        try mac.patch(bytes: 1_500_000)
        // All of it taken, then a little given back at a time.
        var fillers: [URL] = []
        for size in [400_000, 16_384, 4_096] {
            while true {
                let file = disk.appending(path: "filler-\(fillers.count)")
                do { try Data(repeating: 7, count: size).write(to: file) } catch { try? fm.removeItem(at: file); break }
                fillers.append(file)
            }
        }
        var whole = 0, none = 0
        for _ in 0..<12 {
            if let r = try? build() {
                XCTAssertEqual(try bad(r), 0)
                XCTAssertEqual(names().count, 1)
                if r.addedArchives > 0 { break }
                whole += 1
                try await d.sync(mac, r.dataDir)
            } else {
                none += 1
                for name in names() where !name.contains(".building-") {
                    XCTAssertEqual(try C.readFullIndexes(in: cache.appending(path: name + "/data")).versions.count, 16)
                }
                try await d.sync(mac, nil)
            }
            XCTAssertEqual(try bad(d), 0)
            var given = 0
            while given < 400_000, let file = fillers.popLast() {
                given += Int(GameFiles.fileStamp(file)?.size ?? 0)
                try fm.removeItem(at: file)
            }
        }
        XCTAssertGreaterThan(whole + none, 0)
        for file in fillers { try fm.removeItem(at: file) }
        // APFS gives a deleted file's space back a moment later.
        for _ in 0..<500 where (C.unusedBytes(at: disk) ?? 0) < 8_000_000 { try await Task.sleep(for: .milliseconds(20)) }
        try mac.patch(bytes: 20_000)
        let r = try build()
        XCTAssertGreaterThan(r.addedArchives, 0)
        XCTAssertEqual(try bad(r), 0)
    }

    // MARK: Devices

    /// Both devices share the one set; a copy stopped at any file is finished by the next.
    func testACopyStopped() async throws {
        let base = try device("base")
        try await base.sync(mac, nil)
        try build()
        try mac.patch(bytes: 30_000)
        let r = try build(), files = try await base.plan(mac, r.dataDir).copies.count
        try mac.patch(SyntheticGameStore.retail, bytes: 5_000)
        var stopped: [FakeDevice] = []
        for cut in 0..<files {
            let copy = dir.appending(path: "cut-\(cut)")
            try FileManager.default.copyItem(at: base.root, to: copy)
            stopped.append(try FakeDevice(root: copy))
            // The Mac's own indexes are only read for which are stale.
            try await stopped[cut].sync(mac, r.dataDir, stopAfter: cut)
        }
        let next = try build()
        for (i, d) in stopped.enumerated() {
            try await d.sync(mac, i % 3 == 2 ? nil : next.dataDir)
            XCTAssertTrue(d.markedDone)
            XCTAssertEqual(try bad(d), 0, "\(i)")
        }
    }
}

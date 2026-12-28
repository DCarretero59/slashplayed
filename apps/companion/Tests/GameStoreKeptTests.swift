import XCTest

/// A compacted build made on the last one is a store like the Mac's own, and isn't published unless its files
/// say so when they're read back (GameStoreCompactor's `readBack`).
final class GameStoreKeptTests: XCTestCase {
    private typealias Compactor = GameStoreCompactor
    private typealias Entry = (key: GameStore.KeyPrefix, archive: Int, offset: Int, size: UInt32)
    private let forever = SyntheticGameStore.forever
    private var dir: URL!, mac: SyntheticGameStore!

    override func setUpWithError() throws {
        dir = try scratchFolder("kept")
        mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 41, foreverBytes: 700_000, archiveCap: 110_000)
    }

    private func build(disk: Compactor.Disk = .init()) throws -> Compactor.Result {
        try Compactor.prepare(root: mac.root, products: [forever], cacheBase: dir.appending(path: "cache"), maxArchiveBytes: 150_000,
                              minFreeMarginBytes: -1, disk: disk)
    }

    /// The bytes of a store's archives that no index entry is for.
    private func unindexed(_ store: URL) throws -> Int {
        var end: [Int: [Range<Int>]] = [:], unindexed = 0
        for entries in try Compactor.readFullIndexes(in: store).entriesByKey.values {
            let e = entries.min { $0.offset < $1.offset }!
            end[e.archive, default: []].append(e.offset..<(e.offset + Int(e.size)))
        }
        for (n, extents) in end {
            var at = 0
            for e in extents.sorted(by: { $0.lowerBound < $1.lowerBound }) {
                unindexed += e.lowerBound - at
                at = e.upperBound
            }
            unindexed += Int(try XCTUnwrap(GameFiles.fileStamp(store.appending(path: String(format: "data.%03d", n)))).size) - at
        }
        return unindexed
    }

    /// Blocks a patch drops stay in the indexes, an archive's last one too, so there's no hole in the store; one
    /// that comes back is there already.
    func testDroppedBlocksStayIndexed() async throws {
        let device = try FakeDevice(root: dir.appending(path: "device"))
        let first = try build()
        try await device.sync(mac, first.dataDir)
        let index = try Compactor.readFullIndexes(in: first.dataDir), blocks = mac.blocks[forever]!
        let last = blocks.max { index.entriesByKey[$0.prefix]!.filter { $0.archive == 0 }.map(\.offset).max() ?? 0
            < index.entriesByKey[$1.prefix]!.filter { $0.archive == 0 }.map(\.offset).max() ?? 0 }!
        let dropped = [last] + blocks.filter { $0 != last && index.entriesByKey[$0.prefix]![0].archive < 3 }.prefix(3)
        try mac.drop(dropped)
        let after = try build()
        XCTAssertGreaterThan(after.keptArchives, 2)
        XCTAssertGreaterThanOrEqual(after.unusedBytes, dropped.reduce(0) { $0 + Int64($1.size) })
        XCTAssertEqual(try unindexed(after.dataDir), 0)
        try await device.sync(mac, after.dataDir)
        XCTAssertEqual(try device.unreadable(mac), 0)

        try mac.restore(dropped)
        let again = try build()
        XCTAssertEqual(try unindexed(again.dataDir), 0)
        let sync = try await device.sync(mac, again.dataDir)
        XCTAssertEqual(try device.unreadable(mac), 0)
        // Only the archive with the new encoding file.
        XCTAssertEqual(sync.store.keys.filter { $0.hasPrefix("data.") }.count, 1)
    }

    /// A block that wasn't whole, dropped, repaired on the Mac, and used again: the repaired one goes.
    func testADroppedBlockThatWasDamaged() throws {
        let block = mac.blocks[forever]![12], good = try mac.bytes(of: block)
        try mac.overwrite(block, at: block.size - 20, with: Data("not whole".utf8))
        XCTAssertEqual(try build().damagedBlocks, 1)
        try mac.drop([block])
        XCTAssertEqual(try build().damagedBlocks, 0)
        try mac.overwrite(block, at: 0, with: good)
        try mac.restore([block])
        let r = try build()
        XCTAssertGreaterThan(r.keptArchives, 0)
        XCTAssertEqual(try FakeDevice.unreadable(in: r.dataDir, mac), 0)
    }

    /// A few dual-indexed blocks have a real header: moved, it's made right for the new place like any other.
    func testDualIndexedBlocksWithAHeader() throws {
        let some = try mac.wanted().filter { try $0.paired && mac.bytes(of: $0).prefix(30).contains { $0 != 0 } }
        XCTAssertGreaterThan(some.count, 1)
        let r = try build()
        XCTAssertEqual(r.damagedBlocks, 0)
        XCTAssertEqual(try FakeDevice.unreadable(in: r.dataDir, mac), 0)
    }

    /// The Mac has a block dual-indexed that it had once: it's written again, and only that one is indexed.
    func testABlockIndexedInAnotherWay() throws {
        XCTAssertEqual(try build().keptArchives, 0)
        var block = try XCTUnwrap(mac.blocks[forever]!.first { !$0.paired })
        try mac.drop([block])
        block.paired = true
        try mac.restore([block])
        let r = try build()
        XCTAssertGreaterThan(r.keptArchives, 0)
        XCTAssertEqual(try FakeDevice.unreadable(in: r.dataDir, mac), 0)
        XCTAssertEqual(try Compactor.readFullIndexes(in: r.dataDir).entriesByKey[block.prefix]?.count, 2)
    }

    /// Whatever is wrong with a build on the last one, it's noticed before that's published, and everything is
    /// packed instead.
    func testAMisbuiltStoreIsNotPublished() throws {
        _ = try build()
        let base = dir.appending(path: "base")
        try FileManager.default.copyItem(at: dir.appending(path: "cache"), to: base)
        try mac.patch(bytes: 5_000)
        let wanted = Set(mac.wanted().map(\.prefix))

        /// Rewrites the first index `change` changes, with right checksums.
        func rewrite(_ store: URL, _ change: (inout [Entry]) -> Bool) throws {
            let index = try Compactor.readFullIndexes(in: store)
            for bucket in 0..<16 {
                var entries = index.entriesByKey.flatMap { key, found in
                    found.filter { $0.bucket == bucket }.map { (key: key, archive: $0.archive, offset: $0.offset, size: $0.size) as Entry }
                }.sorted { ($0.key.high, $0.key.low, $0.offset) < ($1.key.high, $1.key.low, $1.offset) }
                guard change(&entries) else { continue }
                return try Compactor.encodeIndexV7(bucket: bucket, entries: entries).write(to: store.appending(path: index.newestNames[bucket]!))
            }
            XCTFail("nothing to change")
        }
        func single(_ entries: [Entry], where fits: (Entry) -> Bool = { _ in true }) -> Int? {
            entries.indices.first { i in
                wanted.contains(entries[i].key) && entries.filter { $0.key == entries[i].key }.count == 1 && fits(entries[i])
            }
        }
        func overwrite(_ url: URL, at offset: Int) throws {
            let h = try FileHandle(forUpdating: url)
            defer { try? h.close() }
            try h.seek(toOffset: UInt64(offset))
            let byte = try XCTUnwrap(h.read(upToCount: 1))[0]
            try h.seek(toOffset: UInt64(offset))
            try h.write(contentsOf: Data([byte ^ 0xFF]))
        }
        let faults: [(String, (URL) throws -> Void)] = [
            ("a block missing", { try rewrite($0) { e in single(e).map { e.remove(at: $0) } != nil } }),
            ("two blocks swapped", { try rewrite($0) { e in
                guard let a = single(e), let b = single(e, where: { $0.key != e[a].key }) else { return false }
                (e[a].archive, e[a].offset, e[b].archive, e[b].offset) = (e[b].archive, e[b].offset, e[a].archive, e[a].offset)
                return true
            } }),
            ("a block a byte off", { try rewrite($0) { e in single(e).map { e[$0].offset += 1 } != nil } }),
            ("another size", { try rewrite($0) { e in single(e).map { e[$0].size -= 1 } != nil } }),
            ("past the end", { try rewrite($0) { e in single(e).map { e[$0].offset = 149_990 } != nil } }),
            ("an archive there isn't", { try rewrite($0) { e in single(e).map { e[$0].archive = 40 } != nil } }),
            ("an index's byte", { store in
                try overwrite(store.appending(path: Compactor.readFullIndexes(in: store).newestNames[5]!), at: 0x28 + 40)
            }),
            ("a kept archive cut short", { store in
                let h = try FileHandle(forWritingTo: store.appending(path: "data.000"))
                try h.truncate(atOffset: h.seekToEnd() - 1)
                try h.close()
            }),
            ("a kept block's header", { store in
                let e = try Compactor.readFullIndexes(in: store).entriesByKey.first { $0.value[0].archive == 1 && $0.value[0].offset >= 480 && wanted.contains($0.key) }!
                try overwrite(store.appending(path: "data.001"), at: e.value.map(\.offset).min()! + 40)
            }),
        ]
        for (name, fault) in [("none", { _ in })] + faults {
            try FileManager.default.removeItem(at: dir.appending(path: "cache"))
            try FileManager.default.copyItem(at: base, to: dir.appending(path: "cache"))
            var disk = Compactor.Disk(), done = 0
            let cache = dir.appending(path: "cache")
            disk.willChange = { step in
                guard step == "read back" else { return }
                let building = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: cache.path).first { $0.contains(".building-") })
                try fault(cache.appending(path: "\(building)/data"))
                done += 1
            }
            let r = try build(disk: disk)
            XCTAssertEqual(done, 1, name)
            XCTAssertEqual(r.keptArchives > 0, name == "none", name)
            XCTAssertEqual(try FakeDevice.unreadable(in: r.dataDir, mac), 0, name)
        }
    }
}

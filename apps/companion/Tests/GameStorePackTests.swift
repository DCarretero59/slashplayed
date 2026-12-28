import CryptoKit
import XCTest

/// Packing a whole store: chunks are read, checked, hashed, and written at the same time, and none of that may
/// show in the result. A plain packer here, one block after another, says what every byte should be.
final class GameStorePackTests: XCTestCase {
    private struct Packed: Equatable {
        var files: [String: Data] = [:]
        var damaged: [String] = []
    }

    private func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

    /// The store as it should be packed: blocks in the order of the Mac's archives, each archive filled as far
    /// as it goes, with the Mac's own archive headers.
    private func expected(_ mac: SyntheticGameStore, cap: Int, damaged: Set<GameStore.KeyPrefix>) throws -> Packed {
        var out = Packed(), archives: [Data] = []
        var entries = [[(key: GameStore.KeyPrefix, archive: Int, offset: Int, size: UInt32)]](repeating: [], count: 16)
        func open() throws {
            let header = try Data(contentsOf: mac.archive(archives.count)).prefix(480)
            for i in 0..<16 {
                let key = Data(header[(i * 30 + 7)..<(i * 30 + 16)].reversed())
                entries[i].append((GameStore.KeyPrefix(key), archives.count, i * 30, 30))
            }
            archives.append(Data(header))
        }
        try open()
        for b in mac.wanted().sorted(by: { ($0.archive, $0.offset) < ($1.archive, $1.offset) }) {
            if archives.last!.count + b.size > cap && archives.last!.count > 480 { try open() }
            let archive = archives.count - 1, offset = archives[archive].count
            var bytes = try mac.bytes(of: b)
            if !bytes.prefix(30).allSatisfy({ $0 == 0 }) {
                let sum = [UInt8](bytes.prefix(30)).withUnsafeBufferPointer { GameStoreCompactor.checksumB($0, archive: archive, offset: offset) }
                bytes.replaceSubrange(26..<30, with: le32(sum))
            }
            archives[archive] += bytes
            let folded = b.key[0..<9].reduce(0, ^), bucket = Int((folded & 15) ^ (folded >> 4))
            entries[bucket].append((b.prefix, archive, offset, UInt32(b.size)))
            if b.paired { entries[bucket].append((b.prefix, archive, offset + 30, UInt32(b.size - 30))) }
        }
        for (n, bytes) in archives.enumerated() { out.files[String(format: "data.%03d", n)] = bytes }
        for name in try FileManager.default.contentsOfDirectory(atPath: mac.data.path) where name.hasSuffix(".idx") {
            let bucket = Int(name.prefix(2), radix: 16)!
            let sorted = entries[bucket].sorted { ($0.key.high, $0.key.low, $0.offset) < ($1.key.high, $1.key.low, $1.offset) }
            out.files[name] = GameStoreCompactor.encodeIndexV7(bucket: bucket, entries: sorted)
        }
        out.damaged = damaged.map { String(format: "%016llx%02x", $0.high, $0.low) }.sorted()
        return out
    }

    func testEveryByteIsAsPackedOneBlockAtATime() throws {
        var rng = SyntheticGameStore.RNG(state: 77)
        for seed in 1...10 as ClosedRange<UInt64> {
            let dir = try scratchFolder("pack-\(seed)")
            // Archives small enough that a chunk is from more of them than may be open at once, some of the time.
            let mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: seed, foreverBytes: 500_000,
                                             archiveCap: [20_000, 60_000, 200_000].randomElement(using: &rng)!)
            if seed % 2 == 0 { try mac.patch(bytes: 60_000) }
            var damaged: Set<GameStore.KeyPrefix> = []
            for _ in 0..<Int(seed % 4) {
                let b = mac.blocks[SyntheticGameStore.forever]!.randomElement(using: &rng)!
                try mac.overwrite(b, at: b.size - 9, with: Data("not whole".utf8))
                damaged.insert(b.prefix)
            }
            let cap = Int.random(in: 100_000...300_000, using: &rng)
            let want = try expected(mac, cap: cap, damaged: damaged)
            // From smaller than most blocks to all of it at once.
            for chunk in [3_000, Int.random(in: 10_000...90_000, using: &rng), 16 << 20] {
                var disk = GameStoreCompactor.Disk()
                disk.chunkBytes = chunk
                let r = try GameStoreCompactor.prepare(root: mac.root, products: [SyntheticGameStore.forever],
                                                       cacheBase: dir.appending(path: "cache-\(chunk)"), maxArchiveBytes: cap,
                                                       minFreeMarginBytes: -1, disk: disk)
                let label = "seed \(seed), chunks of \(chunk)"
                let names = try FileManager.default.contentsOfDirectory(atPath: r.dataDir.path)
                XCTAssertEqual(Set(names), Set(want.files.keys), label)
                for name in names {
                    let url = r.dataDir.appending(path: name), bytes = try Data(contentsOf: url)
                    XCTAssertTrue(bytes == want.files[name], "\(label): \(name)")
                    XCTAssertEqual(GameFiles.fileStamp(url)?.date, GameStoreCompactor.contentDate(SHA256.hash(data: bytes)), "\(label): \(name)")
                }
                let ready = try JSONSerialization.jsonObject(with: Data(contentsOf: r.dataDir.deletingLastPathComponent().appending(path: "ready.json")))
                XCTAssertEqual((ready as? [String: Any])?["damaged"] as? [String], want.damaged, label)
                XCTAssertEqual(r.totalBytes, want.files.values.reduce(0) { $0 + Int64($1.count) }, label)
            }
        }
    }

    /// An archive that ends before a block does stops the build, wherever in a chunk that is, and names it.
    func testASourceArchiveCutShort() throws {
        let dir = try scratchFolder("short")
        let mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 5, foreverBytes: 500_000, archiveCap: 60_000)
        let last = try XCTUnwrap(mac.blocks[SyntheticGameStore.forever]!.filter { $0.archive == 2 }.max { $0.offset < $1.offset })
        let h = try FileHandle(forWritingTo: mac.archive(2))
        try h.truncate(atOffset: UInt64(last.offset + last.size - 1))
        try h.close()
        for chunk in [3_000, 50_000, 16 << 20] {
            var disk = GameStoreCompactor.Disk()
            disk.chunkBytes = chunk
            let cache = dir.appending(path: "cache-\(chunk)")
            XCTAssertThrowsError(try GameStoreCompactor.prepare(root: mac.root, products: [SyntheticGameStore.forever], cacheBase: cache,
                                                                maxArchiveBytes: 150_000, minFreeMarginBytes: -1, disk: disk)) {
                XCTAssertTrue("\($0)".contains("data.002 ended early at offset \(last.offset)"), "\($0)")
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), [])
        }
    }

    /// Progress only grows, and ends at everything.
    func testProgress() throws {
        let dir = try scratchFolder("progress")
        let mac = try SyntheticGameStore(root: dir.appending(path: "mac"), seed: 6, foreverBytes: 500_000)
        var disk = GameStoreCompactor.Disk()
        disk.chunkBytes = 30_000
        let seen = Locked<[GameStoreCompactor.Progress]>([])
        try GameStoreCompactor.prepare(root: mac.root, products: [SyntheticGameStore.forever], cacheBase: dir.appending(path: "cache"),
                                       maxArchiveBytes: 150_000, minFreeMarginBytes: -1, disk: disk) { p in seen.withLock { $0.append(p) } }
        XCTAssertGreaterThan(seen.value.count, 10)
        for (a, b) in zip(seen.value, seen.value.dropFirst()) {
            XCTAssertTrue(a.bytesWritten <= b.bytesWritten && a.blocksWritten <= b.blocksWritten && a.archivesWritten <= b.archivesWritten)
        }
        let last = try XCTUnwrap(seen.value.last)
        XCTAssertEqual(last.bytesWritten, last.totalBytes)
        XCTAssertEqual(last.blocksWritten, mac.wanted().count)
        XCTAssertEqual(last.totalBytes, mac.wanted().reduce(0) { $0 + Int64($1.size) })
    }
}

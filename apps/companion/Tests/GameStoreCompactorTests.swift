import XCTest
import zlib

/// Unit tests for `GameStoreCompactor` (CASC v7 local block checksums, index encoding,
/// single-flavor compaction with regular 30-byte headers + `pair_30` dual entries + config keys,
/// cache reuse/invalidation, and `GameFiles.plan` / `Transfer.validateSnapshot` integration).
final class GameStoreCompactorTests: XCTestCase {
    private func key(_ n: UInt8, salt: UInt8 = 0x5A) -> [UInt8] {
        [n] + (1..<16).map { UInt8($0) ^ n ^ salt }
    }

    private func hex(_ b: [UInt8]) -> String {
        b.map { String(format: "%02x", $0) }.joined()
    }

    private func be32(_ v: UInt32) -> Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * (3 - $0))) })
    }

    private func le32(_ v: UInt32) -> Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) })
    }

    /// Builds a valid 30-byte CASC local data header with exact ChecksumA & ChecksumB for `(archive, offset)`.
    private func makeBlock(ekey16: [UInt8], payload: Data, archive: Int, offset: Int) -> Data {
        let totalSize = UInt32(30 + payload.count)
        var hdr = [UInt8](repeating: 0, count: 30)
        for i in 0..<16 { hdr[i] = ekey16[15 - i] }
        hdr[16] = UInt8(truncatingIfNeeded: totalSize)
        hdr[17] = UInt8(truncatingIfNeeded: totalSize >> 8)
        hdr[18] = UInt8(truncatingIfNeeded: totalSize >> 16)
        hdr[19] = UInt8(truncatingIfNeeded: totalSize >> 24)
        hdr[20] = 0; hdr[21] = 0
        let cA = hdr.withUnsafeBufferPointer { GameStoreCompactor.checksumA($0) }
        hdr[22] = UInt8(truncatingIfNeeded: cA)
        hdr[23] = UInt8(truncatingIfNeeded: cA >> 8)
        hdr[24] = UInt8(truncatingIfNeeded: cA >> 16)
        hdr[25] = UInt8(truncatingIfNeeded: cA >> 24)
        let cB = hdr.withUnsafeBufferPointer { GameStoreCompactor.checksumB($0, archive: archive, offset: offset) }
        hdr[26] = UInt8(truncatingIfNeeded: cB)
        hdr[27] = UInt8(truncatingIfNeeded: cB >> 8)
        hdr[28] = UInt8(truncatingIfNeeded: cB >> 16)
        hdr[29] = UInt8(truncatingIfNeeded: cB >> 24)
        return Data(hdr) + payload
    }

    private func plainBLTE(_ text: String) -> Data {
        Data("BLTE".utf8) + be32(0) + Data("N".utf8) + Data(text.utf8)
    }

    private func encodingFile(_ pages: [[[UInt8]]]) -> Data {
        let espec = Data([0])
        var d = Data("EN".utf8) + Data([1, 16, 16]) + Data([0, 1, 0, 1]) + be32(UInt32(pages.count)) + be32(0)
            + Data([0]) + be32(UInt32(espec.count))
        d += espec
        for _ in pages { d += Data(count: 32) }
        for (i, keys) in pages.enumerated() {
            var page = Data([UInt8(keys.count)]) + Data(count: 5) + Data(key(0xD0 + UInt8(i)))
            for k in keys { page += Data(k) }
            page += Data(count: 1024 - page.count)
            d += page
        }
        return d
    }

    /// Creates a realistic shared two-product store (`wowf` + `wow`) with interleaved blocks across
    /// 4 archives, including regular 30-byte header blocks, `pair_30` dual-entry blocks, config-only
    /// keys (`vfs-root`), per-product folders (`Data/wowf`, `Data/wow`), and `Data/ecache`.
    private func makeSharedStore() throws -> (root: URL, wowfPayloads: [GameStore.KeyPrefix: String], wowfConfigKey: GameStore.KeyPrefix, wowfPair30Key: GameStore.KeyPrefix, retailOnlyKey: GameStore.KeyPrefix) {
        let root = FileManager.default.temporaryDirectory.appending(path: "sp-compact-test-\(UUID().uuidString)")
        let dataDir = root.appending(path: "Data/data")
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "Data/wowf"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "Data/wow"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "Data/ecache"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        var archives: [Int: Data] = [0: Data(), 1: Data(), 2: Data(), 3: Data()]
        var buckets = [[(key: GameStore.KeyPrefix, archive: Int, offset: Int, size: UInt32)]](repeating: [], count: 16)

        func addRegular(_ k16: [UInt8], payload: Data, archive: Int, bucket: Int) {
            let off = archives[archive]!.count
            let blk = makeBlock(ekey16: k16, payload: payload, archive: archive, offset: off)
            archives[archive]!.append(blk)
            buckets[bucket].append((GameStore.KeyPrefix(k16.prefix(9)), archive, off, UInt32(blk.count)))
        }

        func addPair30(_ k16: [UInt8], payload: Data, archive: Int, bucket: Int) {
            let off = archives[archive]!.count
            let outerSize = UInt32(30 + payload.count)
            archives[archive]!.append(Data(count: 30) + payload)
            let kp = GameStore.KeyPrefix(k16.prefix(9))
            buckets[bucket].append((kp, archive, off, outerSize))
            buckets[bucket].append((kp, archive, off + 30, UInt32(payload.count)))
        }

        // Interleave Retail (`wow`) bloat blocks across all 4 archives with Forever (`wowf`) blocks.
        let retailBloat = String(repeating: "R", count: 8000)
        let retailOnlyK = key(0x70)
        for i: UInt8 in 0..<4 {
            let rk = i == 0 ? retailOnlyK : key(0x70 + i)
            addRegular(rk, payload: plainBLTE(retailBloat), archive: Int(i), bucket: Int(i))
        }

        let k1 = key(0x11), k2 = key(0x22), k3 = key(0x33), kPair = key(0x44), kVfs = key(0x55)
        let kEncF = key(0xA1), kEncR = key(0xA2)
        addRegular(k1, payload: plainBLTE("forever-block-1-payload"), archive: 1, bucket: 1)
        addRegular(k2, payload: plainBLTE("forever-block-2-payload-" + String(repeating: "X", count: 1500)), archive: 2, bucket: 2)
        addRegular(k3, payload: plainBLTE("forever-block-3-payload"), archive: 3, bucket: 3)
        addPair30(kPair, payload: plainBLTE("forever-pair30-payload-" + String(repeating: "P", count: 900)), archive: 3, bucket: 4)
        addRegular(kVfs, payload: plainBLTE("forever-vfs-config-key"), archive: 2, bucket: 5)

        let encF = encodingFile([[k1, k2], [k3, kPair]])
        let encR = encodingFile([[retailOnlyK, key(0x71), key(0x72), key(0x73)]])
        addRegular(kEncF, payload: Data("BLTE".utf8) + be32(0) + Data("N".utf8) + encF, archive: 0, bucket: 10)
        addRegular(kEncR, payload: Data("BLTE".utf8) + be32(0) + Data("N".utf8) + encR, archive: 0, bucket: 11)

        for (arch, bytes) in archives {
            try bytes.write(to: dataDir.appending(path: String(format: "data.%03d", arch)))
        }
        for bucket in 0..<16 {
            let sorted = buckets[bucket].sorted { a, b in
                if a.key.high != b.key.high { return a.key.high < b.key.high }
                if a.key.low != b.key.low { return a.key.low < b.key.low }
                return a.offset < b.offset
            }
            let idx = GameStoreCompactor.encodeIndexV7(bucket: bucket, entries: sorted)
            try idx.write(to: dataDir.appending(path: String(format: "%02x%08x.idx", bucket, 0x20 + bucket)))
        }
        // Add volatile/Mac-only files inside Data/data and per-product folders.
        try Data("shmem-mac".utf8).write(to: dataDir.appending(path: "shmem"))
        try Data("lru-mac".utf8).write(to: dataDir.appending(path: "0000000000000018.lru"))
        try Data("wf".utf8).write(to: root.appending(path: "Data/wowf/0000000001.idx"))
        try Data("rt".utf8).write(to: root.appending(path: "Data/wow/0000000001.idx"))
        try Data("ec".utf8).write(to: root.appending(path: "Data/ecache/0000000001.idx"))

        let buildF = hex(key(0xC1)), buildR = hex(key(0xC2))
        for (bk, uid, enc, vfs) in [(buildF, "wowf", kEncF, kVfs), (buildR, "wow", kEncR, nil as [UInt8]?)] {
            let dir = root.appending(path: "Data/config/\(bk.prefix(2))/\(bk.dropFirst(2).prefix(2))")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var text = "# Build Config\nbuild-uid = \(uid)\nencoding = \(hex(key(0xEE))) \(hex(enc))\n"
            if let vfs { text += "vfs-root = \(hex(key(0xEF))) \(hex(vfs))\n" }
            try text.write(to: dir.appending(path: bk), atomically: true, encoding: .utf8)
        }

        try """
            Branch!STRING:0|Active!DEC:1|Build Key!HEX:16|Version!STRING:0|Product!STRING:0
            us|1|\(buildF)|1.60.1.71542|wowf
            us|1|\(buildR)|12.1.7.71586|wow

            """.write(to: root.appending(path: ".build.info"), atomically: true, encoding: .utf8)

        let payloads: [GameStore.KeyPrefix: String] = [
            GameStore.KeyPrefix(k1.prefix(9)): "forever-block-1-payload",
            GameStore.KeyPrefix(k2.prefix(9)): "forever-block-2-payload-" + String(repeating: "X", count: 1500),
            GameStore.KeyPrefix(k3.prefix(9)): "forever-block-3-payload",
            GameStore.KeyPrefix(kVfs.prefix(9)): "forever-vfs-config-key",
        ]
        return (root, payloads, GameStore.KeyPrefix(kVfs.prefix(9)),
                GameStore.KeyPrefix(kPair.prefix(9)), GameStore.KeyPrefix(retailOnlyK.prefix(9)))
    }

    func testCompactsSingleProductPreservingChecksumsPair30AndConfigKeys() throws {
        let fixture = try makeSharedStore()
        let cacheBase = FileManager.default.temporaryDirectory.appending(path: "sp-compact-cache-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: cacheBase) }

        // Force rollover across multiple archives with a small maxArchiveBytes (3 KB).
        let result = try GameStoreCompactor.prepare(
            root: fixture.root,
            products: ["wowf"],
            cacheBase: cacheBase,
            maxArchiveBytes: 3000,
            minFreeMarginBytes: -1
        )
        XCTAssertFalse(result.fromCache)
        XCTAssertGreaterThanOrEqual(result.archiveCount, 2, "Should split across multiple archives under 3 KB cap")
        XCTAssertEqual(result.keyCount, 6)  // k1, k2, k3, kPair, kVfs, kEncF
        XCTAssertEqual(result.pair30Count, 1)

        // Mount a synthetic store root pointing at the compacted Data/data + original configs/.build.info
        // so GameStore.readIndexes, GameStore.readFile, and GameStore.archives validate it end to end!
        let verifyRoot = FileManager.default.temporaryDirectory.appending(path: "sp-compact-verify-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: verifyRoot) }
        try FileManager.default.createDirectory(at: verifyRoot.appending(path: "Data"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture.root.appending(path: ".build.info"), to: verifyRoot.appending(path: ".build.info"))
        try FileManager.default.copyItem(at: fixture.root.appending(path: "Data/config"), to: verifyRoot.appending(path: "Data/config"))
        try FileManager.default.copyItem(at: result.dataDir, to: verifyRoot.appending(path: "Data/data"))

        // 1. Verify all 16 .idx files pass header hash, per-entry rolling hash, key ordering, and 64 KiB padding.
        let full = try GameStoreCompactor.readFullIndexes(verifyRoot)
        for bucket in 0..<16 {
            let name = try XCTUnwrap(full.newestNames[bucket])
            let raw = try Data(contentsOf: verifyRoot.appending(path: "Data/data/\(name)"))
            XCTAssertEqual(raw.count % 0x10000, 0, "\(name) must be 64 KiB aligned")
            XCTAssertGreaterThanOrEqual(raw.count, 0x10000)
            raw.withUnsafeBytes { buf in
                let p = buf.bindMemory(to: UInt8.self)
                let hdrHash = UInt32(p[4]) | UInt32(p[5]) << 8 | UInt32(p[6]) << 16 | UInt32(p[7]) << 24
                let calcHdr = GameStoreCompactor.hashlittle2(UnsafeBufferPointer(rebasing: p[8..<24])).c
                XCTAssertEqual(hdrHash, calcHdr, "\(name) hdr_hash mismatch")

                let es = Int(UInt32(p[0x20]) | UInt32(p[0x21]) << 8 | UInt32(p[0x22]) << 16 | UInt32(p[0x23]) << 24)
                let storedEntriesHash = UInt32(p[0x24]) | UInt32(p[0x25]) << 8 | UInt32(p[0x26]) << 16 | UInt32(p[0x27]) << 24
                var pc: UInt32 = 0, pb: UInt32 = 0
                for q in stride(from: 0x28, to: 0x28 + es, by: 18) {
                    (pc, pb) = GameStoreCompactor.hashlittle2(UnsafeBufferPointer(rebasing: p[q..<(q + 18)]), pc: pc, pb: pb)
                }
                XCTAssertEqual(storedEntriesHash, pc, "\(name) entries_hash mismatch")
            }
        }

        // 2. Verify GameStore.archives finds 100% of wowf's keys and ZERO Retail-only keys exist.
        let usage = try GameStore.archives(root: verifyRoot, products: ["wowf"])
        XCTAssertEqual(usage.found["wowf"]?.found, 4)
        XCTAssertEqual(usage.found["wowf"]?.total, 4)
        XCTAssertNil(full.entriesByKey[fixture.retailOnlyKey], "Retail-only blocks must be excluded")
        XCTAssertNotNil(full.entriesByKey[fixture.wowfConfigKey], "Config-only vfs-root key must be preserved")

        // 3. Verify every regular block decodes identically AND its ChecksumA + ChecksumB match its NEW (archive, offset)!
        let idx = try GameStore.readIndexes(verifyRoot)
        for (kp, expected) in fixture.wowfPayloads {
            let loc = try XCTUnwrap(idx[kp])
            let archData = try Data(contentsOf: verifyRoot.appending(path: String(format: "Data/data/data.%03d", loc.archive)))
            let blk = archData[loc.offset..<(loc.offset + Int(loc.size))]
            let decoded = try GameStore.blte(Data(blk.dropFirst(30)))
            XCTAssertEqual(String(data: decoded, encoding: .utf8), expected)

            Array(blk.prefix(30)).withUnsafeBufferPointer { ptr in
                let storedA = UInt32(ptr[22]) | UInt32(ptr[23]) << 8 | UInt32(ptr[24]) << 16 | UInt32(ptr[25]) << 24
                let storedB = UInt32(ptr[26]) | UInt32(ptr[27]) << 8 | UInt32(ptr[28]) << 16 | UInt32(ptr[29]) << 24
                XCTAssertEqual(storedA, GameStoreCompactor.checksumA(ptr), "ChecksumA mismatch after compaction")
                XCTAssertEqual(storedB, GameStoreCompactor.checksumB(ptr, archive: loc.archive, offset: loc.offset),
                               "ChecksumB must be recomputed for new (archive=\(loc.archive), offset=\(loc.offset))")
            }
        }

        // 4. Verify pair_30 block kept BOTH entries (outer 30-zero-header + inner direct BLTE) and decodes cleanly.
        let pairEntries = try XCTUnwrap(full.entriesByKey[fixture.wowfPair30Key])
        XCTAssertEqual(pairEntries.count, 2)
        XCTAssertEqual(pairEntries[0].archive, pairEntries[1].archive)
        XCTAssertEqual(pairEntries[1].offset, pairEntries[0].offset + 30)
        XCTAssertEqual(pairEntries[0].size, pairEntries[1].size + 30)
        let pairArch = try Data(contentsOf: verifyRoot.appending(path: String(format: "Data/data/data.%03d", pairEntries[0].archive)))
        let outerSlice = pairArch[pairEntries[0].offset..<(pairEntries[0].offset + Int(pairEntries[0].size))]
        XCTAssertEqual(Data(outerSlice.prefix(30)), Data(count: 30))
        let innerSlice = pairArch[pairEntries[1].offset..<(pairEntries[1].offset + Int(pairEntries[1].size))]
        let pairDecoded = try GameStore.blte(Data(innerSlice))
        XCTAssertEqual(String(data: pairDecoded, encoding: .utf8),
                       "forever-pair30-payload-" + String(repeating: "P", count: 900))

        // 5. Verify every archive starts with 16 valid sentinel headers (480 bytes).
        for a in 0..<result.archiveCount {
            let archData = try Data(contentsOf: verifyRoot.appending(path: String(format: "Data/data/data.%03d", a)))
            XCTAssertGreaterThanOrEqual(archData.count, 480)
            for i in 0..<16 {
                let rec = Array(archData[(i * 30)..<((i + 1) * 30)])
                rec.withUnsafeBufferPointer { ptr in
                    let storedA = UInt32(ptr[22]) | UInt32(ptr[23]) << 8 | UInt32(ptr[24]) << 16 | UInt32(ptr[25]) << 24
                    let storedB = UInt32(ptr[26]) | UInt32(ptr[27]) << 8 | UInt32(ptr[28]) << 16 | UInt32(ptr[29]) << 24
                    XCTAssertEqual(storedA, GameStoreCompactor.checksumA(ptr))
                    XCTAssertEqual(storedB, GameStoreCompactor.checksumB(ptr, archive: a, offset: i * 30))
                }
            }
        }
    }

    func testCacheReuseAndInvalidationOnMacPatch() throws {
        let fixture = try makeSharedStore()
        let cacheBase = FileManager.default.temporaryDirectory.appending(path: "sp-compact-cache-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: cacheBase) }

        let first = try GameStoreCompactor.prepare(root: fixture.root, products: ["wowf"],
                                                   cacheBase: cacheBase, maxArchiveBytes: 3000, minFreeMarginBytes: -1)
        XCTAssertFalse(first.fromCache)

        let second = try GameStoreCompactor.prepare(root: fixture.root, products: ["wowf"],
                                                    cacheBase: cacheBase, maxArchiveBytes: 3000, minFreeMarginBytes: -1)
        XCTAssertTrue(second.fromCache)
        XCTAssertEqual(second.cacheKey, first.cacheKey)
        XCTAssertEqual(second.dataDir, first.dataDir)

        // Simulate a Battle.net patch writing a newer bucket-00 index on the Mac.
        let oldIdx = fixture.root.appending(path: "Data/data/0000000020.idx")
        let newIdx = fixture.root.appending(path: "Data/data/0000000021.idx")
        try FileManager.default.copyItem(at: oldIdx, to: newIdx)

        let third = try GameStoreCompactor.prepare(root: fixture.root, products: ["wowf"],
                                                   cacheBase: cacheBase, maxArchiveBytes: 3000, minFreeMarginBytes: -1)
        XCTAssertFalse(third.fromCache)
        XCTAssertNotEqual(third.cacheKey, first.cacheKey)
        // Old sibling cache directory should be pruned automatically.
        let entries = try FileManager.default.contentsOfDirectory(atPath: cacheBase.path)
        XCTAssertEqual(entries, [third.cacheKey])
    }

    func testGameFilesPlanUsesCompactedDirSkipsUnchosenFlavorAndValidatesSnapshot() async throws {
        let fixture = try makeSharedStore()
        // Add a recent _forever_/Logs file so unplayedSincePatch does not hold the store.
        let logDir = fixture.root.appending(path: "_forever_/Logs")
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: logDir.appending(path: "Client.log"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: logDir.appending(path: "Client.log").path)

        let cacheBase = FileManager.default.temporaryDirectory.appending(path: "sp-compact-plan-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: cacheBase) }
        let compacted = try GameStoreCompactor.prepare(root: fixture.root, products: ["wowf"],
                                                       cacheBase: cacheBase, maxArchiveBytes: 100_000, minFreeMarginBytes: -1)
        XCTAssertEqual(compacted.archiveCount, 1)

        let device = Device(name: "Test iPad", udid: "compact-test-ipad", kind: .iPad)
        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        // Device currently holds an older streamed store with 4 archives (0..3) and old bucket-00 index.
        let deviceDocs: [String: (size: Int64, date: Date)] = [
            "Data/data/data.000": (500, oldDate),
            "Data/data/data.001": (500, oldDate),
            "Data/data/data.002": (500, oldDate),
            "Data/data/data.003": (500, oldDate),
            "Data/data/0000000010.idx": (65536, oldDate),
        ]

        let buildKeyF = hex(key(0xC1))
        let plan = try await GameFiles.plan(
            [.forever], on: device, copy: true, builds: [],
            clients: ["wowf": buildKeyF],
            compactedDataDir: compacted.dataDir,
            installRoot: fixture.root,
            installedFlavors: [.forever],
            holdsDataSubset: true,
            macRegionSnapshot: { nil },
            macInstall: { true },
            listFiles: { sub, _ in sub == "Documents" ? deviceDocs : [:] }
        )

        XCTAssertNil(plan.storeKept)
        let dests = Set(plan.copies.map(\.destination))
        // Compacted archive 0 and compacted indexes are scheduled; unchosen Retail folder & shmem are skipped.
        XCTAssertTrue(dests.contains("Documents/Data/data/data.000"))
        XCTAssertFalse(dests.contains("Documents/Data/data/data.001"))
        XCTAssertFalse(dests.contains("Documents/Data/data/shmem"))
        XCTAssertTrue(dests.contains("Documents/Data/wowf/0000000001.idx"))
        XCTAssertFalse(dests.contains("Documents/Data/wow/0000000001.idx"))
        XCTAssertTrue(dests.contains("Documents/Data/ecache/0000000001.idx"))
        // Old index and extra archives (1, 2, 3) are marked for deletion.
        XCTAssertTrue(plan.staleIndexes.contains("Documents/Data/data/0000000010.idx"))
        XCTAssertEqual(Set(plan.unusedArchives), [
            "Documents/Data/data/data.001",
            "Documents/Data/data/data.002",
            "Documents/Data/data/data.003",
        ])

        // Snapshot validation must be clean on untouched Mac store, and detect a new Mac .idx added mid-copy.
        XCTAssertTrue(GameFiles.Transfer.validateSnapshot(plan.storeSnapshot).isEmpty)
        let addedIdx = fixture.root.appending(path: "Data/data/00000000ff.idx")
        try Data("new".utf8).write(to: addedIdx)
        let diff = GameFiles.Transfer.validateSnapshot(plan.storeSnapshot)
        XCTAssertEqual(diff.added, ["Documents/Data/data/00000000ff.idx"])
    }

    /// Opt-in verification against a real Mac World of Warcraft install (read-only): validates
    /// `GameStoreCompactor.analyze`, all 16 real `.idx` checksums, and ChecksumA/B on real blocks.
    /// Run with `TEST_RUNNER_SP_VERIFY_COMPACT=1`.
    func testOptInAnalyzeAndVerifyRealMacInstall() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SP_VERIFY_COMPACT"] == "1" else {
            throw XCTSkip("set SP_VERIFY_COMPACT=1 to verify against /Applications/World of Warcraft")
        }
        let root = URL(fileURLWithPath: env["SP_INSTALL"] ?? "/Applications/World of Warcraft")
        let analysis = try GameStoreCompactor.analyze(root: root, products: ["wowf"])
        XCTAssertGreaterThan(analysis.keyCount, 500_000)
        XCTAssertGreaterThan(analysis.savingsBytes, GameStoreCompactor.defaultMinSavingsBytes)
        print("real wowf analysis: keys=\(analysis.keyCount), pair30=\(analysis.pair30Count), " +
              "compacted=\(analysis.compactedBytes / 1_000_000_000) GB, " +
              "raw=\(analysis.sourceArchiveBytes / 1_000_000_000) GB, " +
              "savings=\(analysis.savingsBytes / 1_000_000_000) GB")
    }
}

import CryptoKit
import Foundation

/// Builds a compacted local CASC v7 store (`Data/data/data.000..data.NNN` and `00..0f.idx`)
/// containing only the blocks used by a chosen subset of products (for example Forever alone out of
/// a shared Retail + Forever install: ~51 GB instead of ~147 GB, with zero in-game streaming).
///
/// Format invariants verified byte-for-byte against Blizzard's local CASC v7 storage:
/// - Each archive begins with 16 × 30-byte archive sentinel records (`0x000..<0x1E0`), indexed in
///   buckets `0x00..0x0F`.
/// - Regular blocks carry a 30-byte local data header (`ekey_rev[16]`, `size_le[4]`, `flags[2]`,
///   `ChecksumA[4]`, `ChecksumB[4]`) followed by BLTE data. Moving a block to a new `(archive, offset)`
///   preserves `ChecksumA` (`hashlittle2(hdr[0..<22], seed: 0x3D6BE971).c`) and recomputes
///   `ChecksumB` for the new `(archive, offset)`.
/// - Dual-indexed headerless (`pair_30`) blocks have two entries `(off, size)` (30 zero bytes + BLTE)
///   and `(off + 30, size - 30)` (direct BLTE); both entries and the exact payload are preserved.
/// - Each v7 `.idx` file is sorted by 9-byte key prefix (for `pair_30`, outer entry first), carries
///   Jenkins `hashlittle2` header and iterative per-entry checksums, and is zero-padded to a 64 KiB
///   boundary.
enum GameStoreCompactor {
    /// Minimum bytes saved before compaction is used automatically over direct archive copying.
    static let defaultMinSavingsBytes: Int64 = 4_000_000_000

    /// Maximum compacted `data.NNN` size (safely below the 30-bit CASC archive offset limit `0x4000_0000`).
    static let defaultMaxArchiveBytes: Int = 1_073_000_000

    /// Free-space safety margin kept on the Mac volume when building the compacted cache.
    static let macFreeMarginBytes: Int64 = 5_000_000_000

    private static let archiveHeaderBytes = 16 * 30  // 480 bytes
    /// 2: the files are dated by their content. Every file of a build from before that has .build.info's date,
    /// which says nothing about it, so those builds are never reused.
    private static let cacheFormatVersion = 2

    /// The dates generated files get: one second of these 2^28 for each content (`contentDate`).
    ///
    /// A sync skips a file whose name, size, and date the device already has, and a rebuilt file often keeps
    /// its size (indexes are padded to 64 KiB; a moved block changes no archive's length). Its date has to
    /// tell the two apart for every version any device may still hold, so it's made from the file's bytes and
    /// nothing else: no clock, no .build.info (Battle.net moves blocks without touching it), and no record of
    /// earlier dates, which a deleted cache would lose. Two versions of a file share a date once in 2^28.
    ///
    /// They're whole seconds, since a copy may round them, and all in 2001-2010: before any .build.info, as
    /// an index dated after the device's counts as one the device's own client wrote (GameFiles.plan), and
    /// before any file of the game's (local v7 stores are newer), so no archive of the Mac's own has one.
    static let contentDates = Date(timeIntervalSince1970: 1_000_000_000)...Date(timeIntervalSince1970: 1_268_435_455)

    /// Blizzard's static 16-entry lookup table for CASC local data header ChecksumB.
    private static let checksumBTable: [UInt32] = [
        0x049396b8, 0x72a82a9b, 0xee626cca, 0x9917754f,
        0x15de40b1, 0xf5a8a9b6, 0x421eac7e, 0xa9d55c9a,
        0x317fd40c, 0x04faf80d, 0x3d6be971, 0x52933cfd,
        0x27f64b7d, 0xc6f5c11b, 0xd5757e3a, 0x6c388745,
    ]

    /// Fallback 13-byte tail for synthesized archive sentinel keys (used only if a source archive has
    /// no valid sentinel header of its own, such as in synthetic unit tests).
    private static let defaultSentinelTail: [UInt8] = [
        0xf1, 0x44, 0x04, 0x6b, 0x77, 0x92, 0x90, 0xea, 0x91, 0xfd, 0x51, 0x87, 0x24,
    ]

    struct IndexEntry: Equatable, Sendable {
        var bucket: Int
        var archive: Int
        var offset: Int
        var size: UInt32
    }

    struct FullIndexes: Sendable {
        var versions: [Int: Int]
        var newestNames: [Int: String]
        var entriesByKey: [GameStore.KeyPrefix: [IndexEntry]]
    }

    struct Analysis: Sendable {
        var products: [String]
        var buildKeys: [String: String]
        var cdnKeys: [String: String]
        var keyCount: Int
        var pair30Count: Int
        var compactedBytes: Int64
        var sourceArchiveBytes: Int64
        var sourceArchives: Set<Int>
        var indexVersions: [Int: Int]
        var cacheKey: String

        var savingsBytes: Int64 { max(0, sourceArchiveBytes - compactedBytes) }
    }

    struct Progress: Equatable, Sendable {
        var bytesWritten: Int64
        var totalBytes: Int64
        var archivesWritten: Int
        var totalBlocks: Int
        var blocksWritten: Int

        var fractionCompleted: Double {
            totalBytes > 0 ? min(1, max(0, Double(bytesWritten) / Double(totalBytes))) : 1
        }
    }

    struct Result: Equatable, Sendable {
        /// Directory holding the compacted `data.000..data.NNN` and `00..0f.idx` files.
        var dataDir: URL
        var archiveCount: Int
        var totalBytes: Int64
        var keyCount: Int
        var pair30Count: Int
        var fromCache: Bool
        var cacheKey: String
    }

    private struct ReadyManifest: Codable {
        var formatVersion: Int
        var cacheKey: String
        var products: [String]
        var archiveCount: Int
        var totalBytes: Int64
        var keyCount: Int
        var pair30Count: Int
    }

    private struct BlockPlan {
        var key: GameStore.KeyPrefix
        var bucket: Int
        var srcArchive: Int
        var srcOffset: Int
        var size: UInt32
        var isPair30: Bool
    }

    private struct OutIndexEntry {
        var key: GameStore.KeyPrefix
        var archive: Int
        var offset: Int
        var size: UInt32
    }

    // MARK: Checksums (Bob Jenkins lookup3 hashlittle2 & CASC ChecksumA/B)

    @inline(__always)
    private static func rot(_ x: UInt32, _ k: UInt32) -> UInt32 {
        (x << k) | (x >> (32 &- k))
    }

    /// Bob Jenkins' `hashlittle2` (little-endian), matching Blizzard's CASC `.idx` header, `.idx`
    /// per-entry rolling checksum, and `data.NNN` block header `ChecksumA`.
    static func hashlittle2(_ bytes: UnsafeBufferPointer<UInt8>, pc: UInt32 = 0, pb: UInt32 = 0) -> (c: UInt32, b: UInt32) {
        var length = bytes.count
        var a: UInt32 = 0xdeadbeef &+ UInt32(truncatingIfNeeded: length) &+ pc
        var b: UInt32 = a
        var c: UInt32 = a &+ pb
        var i = 0

        @inline(__always)
        func u32(_ o: Int) -> UInt32 {
            UInt32(bytes[o]) | (UInt32(bytes[o + 1]) << 8) | (UInt32(bytes[o + 2]) << 16) | (UInt32(bytes[o + 3]) << 24)
        }

        while length > 12 {
            a &+= u32(i)
            b &+= u32(i + 4)
            c &+= u32(i + 8)
            a &-= c; a ^= rot(c, 4);  c &+= b
            b &-= a; b ^= rot(a, 6);  a &+= c
            c &-= b; c ^= rot(b, 8);  b &+= a
            a &-= c; a ^= rot(c, 16); c &+= b
            b &-= a; b ^= rot(a, 19); a &+= c
            c &-= b; c ^= rot(b, 4);  b &+= a
            length -= 12
            i += 12
        }

        if length > 0 {
            var tail: (UInt32, UInt32, UInt32) = (0, 0, 0)
            withUnsafeMutableBytes(of: &tail) { dst in
                for k in 0..<length { dst[k] = bytes[i + k] }
            }
            a &+= UInt32(littleEndian: tail.0)
            b &+= UInt32(littleEndian: tail.1)
            c &+= UInt32(littleEndian: tail.2)
            c ^= b; c &-= rot(b, 14)
            a ^= c; a &-= rot(c, 11)
            b ^= a; b &-= rot(a, 25)
            c ^= b; c &-= rot(b, 16)
            a ^= c; a &-= rot(c, 4)
            b ^= a; b &-= rot(a, 14)
            c ^= b; c &-= rot(b, 24)
        }

        return (c, b)
    }

    static func hashlittle2(_ data: Data, pc: UInt32 = 0, pb: UInt32 = 0) -> (c: UInt32, b: UInt32) {
        data.withUnsafeBytes { raw in
            hashlittle2(raw.bindMemory(to: UInt8.self), pc: pc, pb: pb)
        }
    }

    /// Local CASC block header `ChecksumA`: `hashlittle2(hdr[0..<22], pc: 0x3D6BE971, pb: 0).c`.
    static func checksumA(_ header: UnsafeBufferPointer<UInt8>) -> UInt32 {
        precondition(header.count >= 22)
        return hashlittle2(UnsafeBufferPointer(rebasing: header[0..<22]), pc: 0x3D6BE971, pb: 0).c
    }

    /// Local CASC block header `ChecksumB` for the first 26 bytes placed at `(archive, offset)`.
    static func checksumB(_ header: UnsafeBufferPointer<UInt8>, archive: Int, offset: Int) -> UInt32 {
        precondition(header.count >= 26)
        let offVal = UInt32(offset & 0x3FFF_FFFF) | (UInt32(archive & 3) << 30)
        let off30 = offVal &+ 0x1E
        let encoded = checksumBTable[Int(off30 & 0xF)] ^ off30
        let enc0 = UInt8(truncatingIfNeeded: encoded)
        let enc1 = UInt8(truncatingIfNeeded: encoded >> 8)
        let enc2 = UInt8(truncatingIfNeeded: encoded >> 16)
        let enc3 = UInt8(truncatingIfNeeded: encoded >> 24)

        var h0: UInt8 = 0, h1: UInt8 = 0, h2: UInt8 = 0, h3: UInt8 = 0
        for i in 0..<26 {
            switch (UInt32(i) &+ offVal) & 3 {
            case 0: h0 ^= header[i]
            case 1: h1 ^= header[i]
            case 2: h2 ^= header[i]
            default: h3 ^= header[i]
            }
        }
        let x0 = h0 ^ enc0, x1 = h1 ^ enc1, x2 = h2 ^ enc2, x3 = h3 ^ enc3
        let shift = Int((0x1A &+ offVal) & 3)
        let lane: (Int) -> UInt8 = { k in
            switch (k + shift) & 3 {
            case 0: return x0
            case 1: return x1
            case 2: return x2
            default: return x3
            }
        }
        return UInt32(lane(0)) | (UInt32(lane(1)) << 8) | (UInt32(lane(2)) << 16) | (UInt32(lane(3)) << 24)
    }

    /// The date of a generated file with these bytes (`contentDates`).
    static func contentDate(_ digest: SHA256.Digest) -> Date {
        let number = digest.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return contentDates.lowerBound.addingTimeInterval(TimeInterval(number >> 4))
    }

    // MARK: Index & Encoding Analysis

    /// Reads the newest v7 `.idx` of each bucket `0x00..0x0F`, preserving duplicate entries for
    /// dual-indexed (`pair_30`) blocks.
    static func readFullIndexes(_ root: URL) throws -> FullIndexes {
        try readFullIndexes(in: root.appending(path: "Data/data"))
    }

    static func readFullIndexes(in dir: URL) throws -> FullIndexes {
        var newest: [Int: (version: Int, name: String)] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path)
            where name.hasSuffix(".idx") && name.count == 14 {
            guard let bucket = Int(name.prefix(2), radix: 16),
                  let version = Int(name.dropFirst(2).prefix(8), radix: 16) else { continue }
            if let have = newest[bucket], have.version >= version { continue }
            newest[bucket] = (version, name)
        }
        var entriesByKey: [GameStore.KeyPrefix: [IndexEntry]] = [:]
        var versions: [Int: Int] = [:]
        var newestNames: [Int: String] = [:]
        for (bucket, item) in newest.sorted(by: { $0.key < $1.key }) {
            versions[bucket] = item.version
            newestNames[bucket] = item.name
            let b = try Data(contentsOf: dir.appending(path: item.name))
            try b.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let p = raw.bindMemory(to: UInt8.self)
                guard p.count >= 0x28, le16(p, 8) == 7,
                      p[12] == 4, p[13] == 5, p[14] == 9, p[15] == 30 else {
                    throw Failure("\(item.name) in the game install isn't a local v7 index Slashplayed can compact.")
                }
                let n = Int(le32(p, 0x20))
                guard 0x28 + n <= p.count else {
                    throw Failure("\(item.name) in the game install is cut short.")
                }
                entriesByKey.reserveCapacity(entriesByKey.count + n / 18)
                for q in stride(from: 0x28, to: 0x28 + n - 17, by: 18) {
                    var location: UInt64 = 0
                    for i in 0..<5 { location = location << 8 | UInt64(p[q + 9 + i]) }
                    let entry = IndexEntry(
                        bucket: bucket,
                        archive: Int(location >> 30),
                        offset: Int(location & ((1 << 30) - 1)),
                        size: le32(p, q + 14)
                    )
                    entriesByKey[GameStore.KeyPrefix(p[q..<(q + 9)]), default: []].append(entry)
                }
            }
        }
        return FullIndexes(versions: versions, newestNames: newestNames, entriesByKey: entriesByKey)
    }

    /// Analyzes the selected products on `root` without copying any data, returning exact compacted
    /// vs raw archive sizes and the deterministic cache key.
    static func analyze(root: URL, products: [String]) throws -> Analysis {
        let full = try readFullIndexes(root)
        let collected = try collectBlocks(root: root, products: products, full: full)
        return buildAnalysis(root: root, products: products, full: full, collected: collected)
    }

    /// Returns a ready cached compacted store for `(root, products)` if its fingerprint still matches,
    /// or nil when compaction has not yet been built or the Mac install changed since.
    static func cached(root: URL, products: [String], cacheBase: URL = Paths.compactedStore) -> Result? {
        guard let analysis = try? analyze(root: root, products: products) else { return nil }
        return loadValidCache(analysis: analysis, cacheBase: cacheBase)
    }

    /// Prepares (or reuses a matching cached) compacted CASC v7 store for `products` under `cacheBase`.
    /// Checks `Task.checkCancellation()` regularly during the copy and publishes atomically only once
    /// every archive and `.idx` file is complete.
    static func prepare(
        root: URL,
        products: [String],
        cacheBase: URL = Paths.compactedStore,
        maxArchiveBytes: Int = defaultMaxArchiveBytes,
        minFreeMarginBytes: Int64 = macFreeMarginBytes,
        onProgress: (@Sendable (Progress) -> Void)? = nil
    ) throws -> Result {
        let full = try readFullIndexes(root)
        let collected = try collectBlocks(root: root, products: products, full: full)
        let analysis = buildAnalysis(root: root, products: products, full: full, collected: collected)

        if let hit = loadValidCache(analysis: analysis, cacheBase: cacheBase) {
            return hit
        }

        let fm = FileManager.default
        try fm.createDirectory(at: cacheBase, withIntermediateDirectories: true)

        // Check Mac disk headroom before staging a fresh compacted store (accounting for any old
        // sibling caches we can safely clear first so an update doesn't require 2× disk space).
        pruneSiblingCaches(in: cacheBase, keeping: analysis.cacheKey)
        if minFreeMarginBytes >= 0, let free = availableBytes(at: cacheBase) {
            let needed = analysis.compactedBytes + minFreeMarginBytes
            if free < needed {
                let fmt = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
                throw Failure("Not enough free space on this Mac to compact the game files (need \(fmt(needed)), have \(fmt(free))).")
            }
        }

        let finalDir = cacheBase.appending(path: analysis.cacheKey)
        let buildDir = cacheBase.appending(path: "\(analysis.cacheKey).building-\(UUID().uuidString.prefix(8))")
        let outDataDir = buildDir.appending(path: "data")
        try fm.createDirectory(at: outDataDir, withIntermediateDirectories: true)
        defer {
            if fm.fileExists(atPath: buildDir.path) {
                try? fm.removeItem(at: buildDir)
            }
        }

        // Sort blocks by (srcArchive, srcOffset) so each source archive is opened once and read sequentially.
        let blocks = collected.blocks.sorted { ($0.srcArchive, $0.srcOffset) < ($1.srcArchive, $1.srcOffset) }
        let totalBlockBytes = blocks.reduce(Int64(0)) { $0 + Int64($1.size) }

        var outBuckets = [[OutIndexEntry]](repeating: [], count: 16)
        let srcDataDir = root.appending(path: "Data/data")

        var dstArch = 0
        var dstOff = 0
        var dstHandle: FileHandle?
        var writeBuf = Data()
        writeBuf.reserveCapacity(4 << 20)  // 4 MiB buffered output
        var totalOutputBytes: Int64 = 0
        var dstHash = SHA256()
        var dates: [String: Date] = [:]  // file name -> contentDate

        func flushWriteBuf() throws {
            guard !writeBuf.isEmpty, let h = dstHandle else { return }
            try h.write(contentsOf: writeBuf)
            dstHash.update(data: writeBuf)
            writeBuf.removeAll(keepingCapacity: true)
        }

        func closeDstArchive() throws {
            try flushWriteBuf()
            try dstHandle?.close()
            dstHandle = nil
            dates[String(format: "data.%03d", dstArch)] = contentDate(dstHash.finalize())
            dstHash = SHA256()
        }

        func openDstArchive(_ index: Int) throws {
            let url = outDataDir.appending(path: String(format: "data.%03d", index))
            guard fm.createFile(atPath: url.path, contents: nil) else {
                throw Failure("Couldn't create compacted archive \(url.lastPathComponent).")
            }
            dstHandle = try FileHandle(forWritingTo: url)
            let (sentinelBytes, sentinelKeys) = makeArchiveSentinels(index: index, srcDataDir: srcDataDir)
            writeBuf.append(sentinelBytes)
            dstOff = archiveHeaderBytes
            totalOutputBytes += Int64(archiveHeaderBytes)
            for bucket in 0..<16 {
                outBuckets[bucket].append(OutIndexEntry(
                    key: sentinelKeys[bucket],
                    archive: index,
                    offset: bucket * 30,
                    size: 30
                ))
            }
        }

        try openDstArchive(dstArch)

        var currentSrcArch = -1
        var srcHandle: FileHandle?
        defer {
            try? srcHandle?.close()
            try? dstHandle?.close()
        }

        var readBuf = [UInt8]()
        var bytesWritten: Int64 = 0
        var lastReportedBytes: Int64 = 0
        let reportStride: Int64 = 16 << 20  // 16 MiB

        onProgress?(Progress(bytesWritten: 0, totalBytes: totalBlockBytes, archivesWritten: 0,
                             totalBlocks: blocks.count, blocksWritten: 0))

        for (blockIdx, block) in blocks.enumerated() {
            if (blockIdx & 1023) == 0 {
                try Task.checkCancellation()
            }

            let blockSize = Int(block.size)
            if dstOff + blockSize > maxArchiveBytes && dstOff > archiveHeaderBytes {
                try closeDstArchive()
                dstArch += 1
                try openDstArchive(dstArch)
            }

            if block.srcArchive != currentSrcArch {
                try srcHandle?.close()
                let srcURL = srcDataDir.appending(path: String(format: "data.%03d", block.srcArchive))
                srcHandle = try FileHandle(forReadingFrom: srcURL)
                currentSrcArch = block.srcArchive
            }

            guard let sh = srcHandle else {
                throw Failure("Missing source archive handle for data.\(String(format: "%03d", block.srcArchive)).")
            }
            try sh.seek(toOffset: UInt64(block.srcOffset))
            let chunk = try sh.read(upToCount: blockSize) ?? Data()
            guard chunk.count == blockSize else {
                throw Failure("Source archive data.\(String(format: "%03d", block.srcArchive)) ended early at offset \(block.srcOffset).")
            }

            let placedOffset = dstOff
            if !block.isPair30 && blockSize >= 30 {
                if readBuf.count < blockSize { readBuf = [UInt8](repeating: 0, count: blockSize) }
                chunk.copyBytes(to: &readBuf, count: blockSize)
                patchChecksumBIfNeeded(&readBuf, count: blockSize, archive: dstArch, offset: placedOffset)
                writeBuf.append(contentsOf: readBuf.prefix(blockSize))
            } else {
                writeBuf.append(chunk)
            }

            if writeBuf.count >= (4 << 20) {
                try flushWriteBuf()
            }

            outBuckets[block.bucket].append(OutIndexEntry(
                key: block.key,
                archive: dstArch,
                offset: placedOffset,
                size: block.size
            ))
            if block.isPair30 && block.size >= 30 {
                outBuckets[block.bucket].append(OutIndexEntry(
                    key: block.key,
                    archive: dstArch,
                    offset: placedOffset + 30,
                    size: block.size - 30
                ))
            }

            dstOff += blockSize
            totalOutputBytes += Int64(blockSize)
            bytesWritten += Int64(blockSize)

            if bytesWritten - lastReportedBytes >= reportStride {
                lastReportedBytes = bytesWritten
                try Task.checkCancellation()
                onProgress?(Progress(bytesWritten: bytesWritten, totalBytes: totalBlockBytes,
                                     archivesWritten: dstArch + 1, totalBlocks: blocks.count,
                                     blocksWritten: blockIdx + 1))
            }
        }

        try srcHandle?.close()
        srcHandle = nil
        try closeDstArchive()
        let archiveCount = dstArch + 1

        // Write all 16 sorted, checksummed, 64 KiB-padded v7 .idx files.
        for bucket in 0..<16 {
            try Task.checkCancellation()
            let version = full.versions[bucket] ?? 1
            let name = String(format: "%02x%08x.idx", bucket, version)
            let sortedEntries = outBuckets[bucket].sorted { a, b in
                if a.key.high != b.key.high { return a.key.high < b.key.high }
                if a.key.low != b.key.low { return a.key.low < b.key.low }
                // For pair_30 entries sharing a key, Blizzard places the outer (smaller offset, larger size) first.
                return a.offset < b.offset
            }
            let idxData = encodeIndexV7(bucket: bucket, entries: sortedEntries)
            let url = outDataDir.appending(path: name)
            try idxData.write(to: url, options: .atomic)
            totalOutputBytes += Int64(idxData.count)
            dates[name] = contentDate(SHA256.hash(data: idxData))
        }

        // Date every generated archive and index by its content, so interrupted copies and several devices
        // match by exact (size, date) without re-sending, and never match a file that changed.
        for (name, date) in dates {
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: outDataDir.appending(path: name).path)
        }

        let manifest = ReadyManifest(
            formatVersion: cacheFormatVersion,
            cacheKey: analysis.cacheKey,
            products: analysis.products,
            archiveCount: archiveCount,
            totalBytes: totalOutputBytes,
            keyCount: analysis.keyCount,
            pair30Count: analysis.pair30Count
        )
        let manifestData = try JSONEncoder().encode(manifest)
        try manifestData.write(to: buildDir.appending(path: "ready.json"), options: .atomic)

        if fm.fileExists(atPath: finalDir.path) {
            try fm.removeItem(at: finalDir)
        }
        try fm.moveItem(at: buildDir, to: finalDir)

        onProgress?(Progress(bytesWritten: totalBlockBytes, totalBytes: totalBlockBytes,
                             archivesWritten: archiveCount, totalBlocks: blocks.count,
                             blocksWritten: blocks.count))

        return Result(
            dataDir: finalDir.appending(path: "data"),
            archiveCount: archiveCount,
            totalBytes: totalOutputBytes,
            keyCount: analysis.keyCount,
            pair30Count: analysis.pair30Count,
            fromCache: false,
            cacheKey: analysis.cacheKey
        )
    }

    // MARK: Binary Format Helpers

    /// Encodes a Blizzard CASC v7 local `.idx` file with exact Jenkins header/entry checksums and
    /// 64 KiB zero-padding.
    static func encodeIndexV7(bucket: Int, entries: [(key: GameStore.KeyPrefix, archive: Int, offset: Int, size: UInt32)]) -> Data {
        encodeIndexV7(bucket: bucket, entries: entries.map {
            OutIndexEntry(key: $0.key, archive: $0.archive, offset: $0.offset, size: $0.size)
        })
    }

    private static func encodeIndexV7(bucket: Int, entries: [OutIndexEntry]) -> Data {
        let entriesSize = entries.count * 18
        let rawLen = 0x28 + entriesSize
        let paddedLen = max(0x10000, ((rawLen + 0xFFFF) / 0x10000) * 0x10000)
        var out = Data(count: paddedLen)

        out.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            // Header size = 16 at 0x00, version = 7 at 0x08, bucket at 0x0A, extra = 0 at 0x0B,
            // sizeBytes = 4, offsetBytes = 5, keyBytes = 9, offsetBits = 30 at 0x0C..0x0F,
            // archiveMax = 0x0000_00FF_C000_0000 at 0x10..0x17.
            putLE32(p, 0x00, 16)
            putLE16(p, 0x08, 7)
            p[0x0A] = UInt8(truncatingIfNeeded: bucket)
            p[0x0B] = 0
            p[0x0C] = 4
            p[0x0D] = 5
            p[0x0E] = 9
            p[0x0F] = 30
            putLE64(p, 0x10, 0x0000_00FF_C000_0000)

            let hdrHash = hashlittle2(UnsafeBufferPointer(rebasing: p[0x08..<0x18]), pc: 0, pb: 0).c
            putLE32(p, 0x04, hdrHash)

            var pc: UInt32 = 0
            var pb: UInt32 = 0
            var q = 0x28
            for e in entries {
                var h = e.key.high
                for i in stride(from: 7, through: 0, by: -1) {
                    p[q + i] = UInt8(truncatingIfNeeded: h)
                    h >>= 8
                }
                p[q + 8] = e.key.low
                let loc = (UInt64(e.archive) << 30) | UInt64(e.offset & 0x3FFF_FFFF)
                p[q + 9]  = UInt8(truncatingIfNeeded: loc >> 32)
                p[q + 10] = UInt8(truncatingIfNeeded: loc >> 24)
                p[q + 11] = UInt8(truncatingIfNeeded: loc >> 16)
                p[q + 12] = UInt8(truncatingIfNeeded: loc >> 8)
                p[q + 13] = UInt8(truncatingIfNeeded: loc)
                putLE32(p, q + 14, e.size)

                let next = hashlittle2(UnsafeBufferPointer(rebasing: p[q..<(q + 18)]), pc: pc, pb: pb)
                pc = next.c
                pb = next.b
                q += 18
            }

            putLE32(p, 0x20, UInt32(entriesSize))
            putLE32(p, 0x24, pc)
        }
        return out
    }

    /// Recomputes `ChecksumB` in-place when `buf[0..<30]` is a valid non-zero CASC 30-byte local
    /// data header (verified via `ChecksumA`). Headerless or zero-header blocks are untouched.
    static func patchChecksumBIfNeeded(_ buf: inout [UInt8], count: Int, archive: Int, offset: Int) {
        guard count >= 30 else { return }
        // Fast skip for raw BLTE or 30-byte zero-padded headers.
        if buf[0] == UInt8(ascii: "B") && buf[1] == UInt8(ascii: "L") &&
            buf[2] == UInt8(ascii: "T") && buf[3] == UInt8(ascii: "E") {
            return
        }
        var allZero = true
        for i in 0..<30 { if buf[i] != 0 { allZero = false; break } }
        if allZero { return }

        let (validA, newB): (Bool, UInt32) = buf.withUnsafeBufferPointer { ptr in
            let storedA = le32(ptr, 22)
            let calcA = checksumA(ptr)
            guard storedA == calcA else { return (false, 0) }
            return (true, checksumB(ptr, archive: archive, offset: offset))
        }
        guard validA else { return }
        buf[26] = UInt8(truncatingIfNeeded: newB)
        buf[27] = UInt8(truncatingIfNeeded: newB >> 8)
        buf[28] = UInt8(truncatingIfNeeded: newB >> 16)
        buf[29] = UInt8(truncatingIfNeeded: newB >> 24)
    }

    /// Builds the 16 × 30-byte (480-byte) archive header sentinel block for `data.<index>`. Reuses
    /// the source store's own valid sentinel block for `data.<index>` when present; otherwise
    /// synthesizes valid checksummed sentinel headers.
    private static func makeArchiveSentinels(index: Int, srcDataDir: URL) -> (Data, [GameStore.KeyPrefix]) {
        let srcURL = srcDataDir.appending(path: String(format: "data.%03d", index))
        if let fh = try? FileHandle(forReadingFrom: srcURL) {
            defer { try? fh.close() }
            if let hdr = try? fh.read(upToCount: archiveHeaderBytes), hdr.count == archiveHeaderBytes {
                var keys: [GameStore.KeyPrefix] = []
                keys.reserveCapacity(16)
                var valid = true
                hdr.withUnsafeBytes { raw in
                    let p = raw.bindMemory(to: UInt8.self)
                    for i in 0..<16 {
                        let base = i * 30
                        let rec = UnsafeBufferPointer(rebasing: p[base..<(base + 30)])
                        let sz = le32(rec, 16)
                        let flags = le16(rec, 20)
                        if sz != 30 || flags != 1 ||
                            le32(rec, 22) != checksumA(rec) ||
                            le32(rec, 26) != checksumB(rec, archive: index, offset: base) {
                            valid = false
                            break
                        }
                        var ekey = [UInt8](repeating: 0, count: 9)
                        for k in 0..<9 { ekey[k] = rec[15 - k] }
                        keys.append(GameStore.KeyPrefix(ekey))
                    }
                }
                if valid && keys.count == 16 {
                    return (hdr, keys)
                }
            }
        }

        // Synthesize 16 valid sentinel headers when the source archive didn't carry Blizzard's own.
        var out = Data(count: archiveHeaderBytes)
        var keys: [GameStore.KeyPrefix] = []
        keys.reserveCapacity(16)
        let archLo = UInt8(index & 0xFF)
        let archHi = UInt8((index >> 8) & 0xFF)
        out.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in 0..<16 {
                let base = i * 30
                var ekey = [UInt8](repeating: 0, count: 16)
                ekey[0] = UInt8((i ^ (index & 0xFF)) & 0xFF)
                ekey[1] = archLo
                ekey[2] = archHi
                for k in 0..<13 { ekey[3 + k] = defaultSentinelTail[k] }
                for k in 0..<16 { p[base + k] = ekey[15 - k] }
                putLE32(p, base + 16, 30)
                putLE16(p, base + 20, 1)
                let slice = UnsafeBufferPointer(rebasing: p[base..<(base + 30)])
                let cA = checksumA(slice)
                putLE32(p, base + 22, cA)
                let cB = checksumB(slice, archive: index, offset: base)
                putLE32(p, base + 26, cB)
                keys.append(GameStore.KeyPrefix(ekey.prefix(9)))
            }
        }
        return (out, keys)
    }

    // MARK: Key Collection & Caching

    private struct Collected {
        var buildKeys: [String: String]
        var cdnKeys: [String: String]
        var blocks: [BlockPlan]
        var pair30Count: Int
        var sourceArchives: Set<Int>
    }

    private static func collectBlocks(root: URL, products: [String], full: FullIndexes) throws -> Collected {
        let info = try GameStore.buildInfo(root)
        var wantedKeys = Set<GameStore.KeyPrefix>()
        var buildKeys: [String: String] = [:]
        var cdnKeys: [String: String] = [:]

        for product in products.sorted() {
            guard let row = info[product], let buildKey = row["Build Key"], !buildKey.isEmpty else {
                throw Failure("The game install's .build.info has no build for \(product).")
            }
            buildKeys[product] = buildKey
            let build = try GameStore.config(root, buildKey)
            collectConfigKeys(build, into: &wantedKeys, index: full.entriesByKey)

            if let cdnKey = row["CDN Key"], cdnKey.count > 4 {
                cdnKeys[product] = cdnKey
                if let cdn = try? GameStore.config(root, cdnKey) {
                    collectConfigKeys(cdn, into: &wantedKeys, index: full.entriesByKey)
                }
            }

            guard let encodingKey = build["encoding"], encodingKey.count >= 2 else {
                throw Failure("\(product)'s build config names no encoding file.")
            }
            let encodingData = try readEncodingFile(root: root, full: full, hex: encodingKey[1])
            try GameStore.forEachEncodedKey(encodingData) { key in
                if full.entriesByKey[key] != nil { wantedKeys.insert(key) }
            }
            // Also scan the encoding file's EKey pages (table 2) in case any standalone EKeys exist.
            try forEachEKeyTableKey(encodingData) { key in
                if full.entriesByKey[key] != nil { wantedKeys.insert(key) }
            }
        }

        var blocks: [BlockPlan] = []
        blocks.reserveCapacity(wantedKeys.count)
        var pair30Count = 0
        var sourceArchives = Set<Int>()

        for key in wantedKeys {
            guard let entries = full.entriesByKey[key], !entries.isEmpty else { continue }
            if entries.count == 2 {
                let sorted = entries.sorted { $0.offset < $1.offset }
                if sorted[0].archive == sorted[1].archive &&
                    sorted[1].offset == sorted[0].offset + 30 &&
                    sorted[0].size == sorted[1].size + 30 {
                    blocks.append(BlockPlan(
                        key: key,
                        bucket: sorted[0].bucket,
                        srcArchive: sorted[0].archive,
                        srcOffset: sorted[0].offset,
                        size: sorted[0].size,
                        isPair30: true
                    ))
                    pair30Count += 1
                    sourceArchives.insert(sorted[0].archive)
                    continue
                }
            }
            // Single-entry key (or fallback: pick the latest entry matching GameStore.readIndexes).
            let chosen = entries.last!
            blocks.append(BlockPlan(
                key: key,
                bucket: chosen.bucket,
                srcArchive: chosen.archive,
                srcOffset: chosen.offset,
                size: chosen.size,
                isPair30: false
            ))
            sourceArchives.insert(chosen.archive)
        }

        return Collected(
            buildKeys: buildKeys,
            cdnKeys: cdnKeys,
            blocks: blocks,
            pair30Count: pair30Count,
            sourceArchives: sourceArchives
        )
    }

    private static func collectConfigKeys(
        _ config: [String: [String]],
        into wanted: inout Set<GameStore.KeyPrefix>,
        index: [GameStore.KeyPrefix: [IndexEntry]]
    ) {
        for values in config.values {
            for value in values where value.count == 32 {
                guard let raw = hexBytes(value), raw.count >= 9 else { continue }
                let prefix = GameStore.KeyPrefix(raw.prefix(9))
                if index[prefix] != nil { wanted.insert(prefix) }
            }
        }
    }

    private static func readEncodingFile(root: URL, full: FullIndexes, hex: String) throws -> Data {
        guard let keyBytes = hexBytes(hex), keyBytes.count >= 9,
              let entries = full.entriesByKey[GameStore.KeyPrefix(keyBytes.prefix(9))],
              let first = entries.first else {
            throw Failure("The game install's indexes don't have \(hex).")
        }
        let url = root.appending(path: String(format: "Data/data/data.%03d", first.archive))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(first.offset))
        let raw = try handle.read(upToCount: Int(first.size)) ?? Data()
        guard raw.count == Int(first.size) else {
            throw Failure("\(url.lastPathComponent) is shorter than its index says.")
        }
        if raw.count >= 4 && raw.prefix(4) == Data("BLTE".utf8) {
            return try GameStore.blte(raw)
        }
        guard raw.count > 30 else {
            throw Failure("\(url.lastPathComponent) is shorter than its index says.")
        }
        return try GameStore.blte(raw.dropFirst(30))
    }

    /// Scans the encoding file's EKey-spec pages (the second table, after CKey pages) for any
    /// standalone encoded keys not already listed in CKey pages.
    private static func forEachEKeyTableKey(_ encoding: Data, _ body: (GameStore.KeyPrefix) throws -> Void) throws {
        let enc = Data(encoding)
        guard enc.count >= 22, enc[0] == UInt8(ascii: "E"), enc[1] == UInt8(ascii: "N") else { return }
        let ckeyLen = Int(enc[3]), ekeyLen = Int(enc[4])
        let cpageSize = (Int(enc[5]) << 8 | Int(enc[6])) * 1024
        let epageSize = (Int(enc[7]) << 8 | Int(enc[8])) * 1024
        let cpages = Int(be32(enc, 9)), epages = Int(be32(enc, 13)), espec = Int(be32(enc, 18))
        guard ekeyLen >= 9, epages > 0, epageSize > 0 else { return }
        let cStart = 22 + espec + cpages * (ckeyLen + 16)
        let eStart = cStart + cpages * cpageSize + epages * (ekeyLen + 16)
        guard eStart + epages * epageSize <= enc.count else { return }
        let entryLen = ekeyLen + 9
        try enc.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            for page in 0..<epages {
                var q = eStart + page * epageSize
                let end = q + epageSize
                while q + entryLen <= end {
                    let especIdx = UInt32(b[q + ekeyLen]) << 24 | UInt32(b[q + ekeyLen + 1]) << 16 |
                        UInt32(b[q + ekeyLen + 2]) << 8 | UInt32(b[q + ekeyLen + 3])
                    if especIdx == 0xFFFF_FFFF { break }
                    try body(GameStore.KeyPrefix(b[q..<(q + 9)]))
                    q += entryLen
                }
            }
        }
    }

    private static func buildAnalysis(
        root: URL,
        products: [String],
        full: FullIndexes,
        collected: Collected
    ) -> Analysis {
        let fm = FileManager.default
        let dataDir = root.appending(path: "Data/data")
        let sortedProducts = products.sorted()

        let blockBytes = collected.blocks.reduce(Int64(0)) { $0 + Int64($1.size) }
        let estArchives = max(1, Int((blockBytes + Int64(defaultMaxArchiveBytes) - 1) / Int64(defaultMaxArchiveBytes)))
        let estIndexBytes = Int64((collected.blocks.count + collected.pair30Count + estArchives * 16) * 18 + 16 * 65536)
        let compactedBytes = blockBytes + Int64(estArchives * archiveHeaderBytes) + estIndexBytes

        var sourceArchiveBytes: Int64 = 0
        for a in collected.sourceArchives {
            let p = dataDir.appending(path: String(format: "data.%03d", a)).path
            if let sz = (try? fm.attributesOfItem(atPath: p)[.size] as? NSNumber)?.int64Value {
                sourceArchiveBytes += sz
            }
        }

        // Fingerprint: format version + products + build/CDN keys + newest .idx names/sizes/mtimes.
        var hasher = SHA256()
        hasher.update(data: Data("sp-compact-v\(cacheFormatVersion)\n".utf8))
        for p in sortedProducts {
            hasher.update(data: Data("p:\(p):\(collected.buildKeys[p] ?? ""):\(collected.cdnKeys[p] ?? "")\n".utf8))
        }
        for bucket in 0..<16 {
            guard let name = full.newestNames[bucket] else { continue }
            let attrs = try? fm.attributesOfItem(atPath: dataDir.appending(path: name).path)
            let sz = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            hasher.update(data: Data("i:\(name):\(sz):\(Int64(mtime))\n".utf8))
        }
        let digest = hasher.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
        let label = sortedProducts.joined(separator: "-")
        let cacheKey = "\(label)-\(digest)"

        return Analysis(
            products: sortedProducts,
            buildKeys: collected.buildKeys,
            cdnKeys: collected.cdnKeys,
            keyCount: collected.blocks.count,
            pair30Count: collected.pair30Count,
            compactedBytes: compactedBytes,
            sourceArchiveBytes: sourceArchiveBytes,
            sourceArchives: collected.sourceArchives,
            indexVersions: full.versions,
            cacheKey: cacheKey
        )
    }

    private static func loadValidCache(analysis: Analysis, cacheBase: URL) -> Result? {
        let fm = FileManager.default
        let dir = cacheBase.appending(path: analysis.cacheKey)
        let readyURL = dir.appending(path: "ready.json")
        guard let data = try? Data(contentsOf: readyURL),
              let manifest = try? JSONDecoder().decode(ReadyManifest.self, from: data),
              manifest.formatVersion == cacheFormatVersion,
              manifest.cacheKey == analysis.cacheKey,
              manifest.archiveCount > 0 else { return nil }
        let dataDir = dir.appending(path: "data")
        // Verify every archive and all 16 .idx files still exist on disk.
        for i in 0..<manifest.archiveCount {
            guard fm.fileExists(atPath: dataDir.appending(path: String(format: "data.%03d", i)).path) else {
                return nil
            }
        }
        for bucket in 0..<16 {
            let ver = analysis.indexVersions[bucket] ?? 1
            let name = String(format: "%02x%08x.idx", bucket, ver)
            guard fm.fileExists(atPath: dataDir.appending(path: name).path) else { return nil }
        }
        return Result(
            dataDir: dataDir,
            archiveCount: manifest.archiveCount,
            totalBytes: manifest.totalBytes,
            keyCount: manifest.keyCount,
            pair30Count: manifest.pair30Count,
            fromCache: true,
            cacheKey: analysis.cacheKey
        )
    }

    private static func pruneSiblingCaches(in cacheBase: URL, keeping cacheKey: String) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: cacheBase.path) else { return }
        for item in items where item != cacheKey {
            try? fm.removeItem(at: cacheBase.appending(path: item))
        }
    }

    private static func availableBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                        .volumeAvailableCapacityKey])
        if let v = values?.volumeAvailableCapacityForImportantUsage, v > 0 { return v }
        if let v = values?.volumeAvailableCapacity, v > 0 { return Int64(v) }
        return nil
    }

    // MARK: Byte Utilities

    private static func hexBytes(_ hex: String) -> [UInt8]? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let hi = hexNibble(chars[i]), let lo = hexNibble(chars[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
        }
        return out
    }

    @inline(__always)
    private static func hexNibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    @inline(__always)
    private static func be32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(d[o]) << 24 | UInt32(d[o + 1]) << 16 | UInt32(d[o + 2]) << 8 | UInt32(d[o + 3])
    }

    @inline(__always)
    private static func le16(_ p: UnsafeBufferPointer<UInt8>, _ o: Int) -> UInt16 {
        UInt16(p[o]) | (UInt16(p[o + 1]) << 8)
    }

    @inline(__always)
    private static func le32(_ p: UnsafeBufferPointer<UInt8>, _ o: Int) -> UInt32 {
        UInt32(p[o]) | (UInt32(p[o + 1]) << 8) | (UInt32(p[o + 2]) << 16) | (UInt32(p[o + 3]) << 24)
    }

    @inline(__always)
    private static func putLE16(_ p: UnsafeMutableBufferPointer<UInt8>, _ o: Int, _ v: UInt16) {
        p[o] = UInt8(truncatingIfNeeded: v)
        p[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
    }

    @inline(__always)
    private static func putLE32(_ p: UnsafeMutableBufferPointer<UInt8>, _ o: Int, _ v: UInt32) {
        p[o] = UInt8(truncatingIfNeeded: v)
        p[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
        p[o + 2] = UInt8(truncatingIfNeeded: v >> 16)
        p[o + 3] = UInt8(truncatingIfNeeded: v >> 24)
    }

    @inline(__always)
    private static func putLE64(_ p: UnsafeMutableBufferPointer<UInt8>, _ o: Int, _ v: UInt64) {
        for i in 0..<8 { p[o + i] = UInt8(truncatingIfNeeded: v >> (8 * i)) }
    }
}

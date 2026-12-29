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
///
/// A rebuild after a patch keeps the last build's archives as they are, byte for byte, and adds the new
/// blocks in new ones (`Base`), so a sync sends those and the indexes, not the whole store again. Anything
/// that doesn't fit that packs everything, as a first build does.
///
/// For a device with every game of the Mac's there's nothing to leave out, but the same is done to its
/// archives as they were last sent (`prepareWhole`).
enum GameStoreCompactor {
    /// Minimum bytes saved before compaction is used automatically over direct archive copying.
    /// (A var for the tests.)
    static var defaultMinSavingsBytes: Int64 = 4_000_000_000

    /// Maximum compacted `data.NNN` size (safely below the 30-bit CASC archive offset limit `0x4000_0000`).
    static var defaultMaxArchiveBytes: Int = 1_073_000_000

    /// Free-space safety margin kept on the Mac volume when building the compacted cache.
    static let macFreeMarginBytes: Int64 = 5_000_000_000

    private static let archiveHeaderBytes = 16 * 30  // 480 bytes
    /// 2: the files are dated by their content. Every file of a build from before that has .build.info's date,
    /// which says nothing about it, so those builds are never reused. 3: ready.json lists the files and the
    /// blocks that weren't whole, which building on a build takes. A build packed whole has the same bytes, so
    /// the same dates, in 2 and 3: rebuilding one sends nothing.
    private static let cacheFormatVersion = 3

    /// How much of a build's archives may be blocks no longer used, against the used ones, before everything
    /// is packed again. The device holds them too.
    static let maxUnusedShare = 0.10

    /// The smallest archive a rebuild keeps, as a share of the largest allowed. Only the last archive written
    /// can be smaller, and the next rebuild with something to add writes it again, filled up. So a build that
    /// was added to for months has the shape of one packed whole: full archives, and one of any size at the
    /// end. The Mac's own store is no more even than that (141 archives of 645 to 1074 MB on one install).
    static let minKeptShare = 0.6

    /// The most space the whole store's set (`prepareWhole`) may take on this Mac, when it's built: what its clones
    /// hold that Battle.net has overwritten since, and the archives added to it. Past that, half of it is cleared,
    /// by sending some of the Mac's archives again. The device's copy is larger than the Mac's by about half as much.
    ///
    /// Over two years of patches like one month's on one install (32 GB of new blocks, in the archives where that
    /// month's were), today's copies send 1655 GB. With 4 GB here it's 335, with 8 GB 174, with 12 GB 114, with
    /// 16 GB 94, and with 24 GB 72: past 12 GB, each GB held saves less than one in twenty of what's left.
    static let maxWholeHeldBytes: Int64 = 12_000_000_000

    /// The set is only kept while this much is free. A clone makes Battle.net's own update need room for what it
    /// overwrites, not just for what it adds, so an update that writes less than this never fails for the set.
    /// All that Battle.net wrote in that month was at most 25 GB.
    /// (A var for the tests.)
    static var minWholeFreeBytes: Int64 = 30_000_000_000

    /// The highest archive number: three digits in its name, for the client and a sync alike (an index has room
    /// for 1023).
    static let maxArchiveNumber = 999

    /// The Mac's store changed under every attempt to build from it.
    struct StillChanging: Error {}

    /// This Mac doesn't have enough free space to pack the compacted store (`need` includes the safety margin).
    struct NoMacSpace: LocalizedError, Equatable, Sendable {
        var need: Int64
        var have: Int64
        var errorDescription: String? {
            let fmt = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
            return "Not enough free space on this Mac to compact the game files (need \(fmt(need)), have \(fmt(have)))."
        }
    }

    /// The disk `prepare` writes to by default. (A var for the tests.)
    static var defaultDisk = Disk()

    /// How many times a build starts over when the Mac's store changed under it.
    private static let maxAttempts = 3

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
        /// Archives the last build had too, unchanged, and the bytes of blocks no longer used in them.
        var keptArchives = 0
        var unusedBytes: Int64 = 0
        /// Blocks copied as the Mac has them though their bytes don't match their key.
        var damagedBlocks = 0
        /// Archives of the whole store's set that aren't the Mac's.
        var addedArchives = 0
        /// Made on the last build, not packed whole: it has archives and indexes no game wrote or packed alone, which a
        /// game on a device has to read (BuiltOnStore).
        var builtOn = false
    }

    /// The disk a build is written to: replaced in tests, to fill it, or to stop or look at any step.
    struct Disk {
        var freeBytes: (URL) -> Int64? = GameStoreCompactor.availableBytes
        /// Copies a file without copying its bytes, or fails (a volume other than APFS).
        var clone: (URL, URL) throws -> Void = { from, to in
            guard clonefile(from.path, to.path, 0) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        /// How much is written at once, but for a larger block, which goes by itself. Two of these are in memory.
        var chunkBytes = 16 << 20
        /// Writes a chunk of an archive.
        var write: @Sendable (FileHandle, UnsafeRawBufferPointer) throws -> Void = { try $0.write(contentsOf: $1) }
        /// Called before each change to the cache folder.
        var willChange: (String) throws -> Void = { _ in }
    }

    private struct ReadyManifest: Codable {
        struct File: Codable, Equatable {
            var size: Int64
            var date: Double
        }

        var formatVersion: Int
        var cacheKey: String
        var products: [String]
        var archiveCount: Int
        var totalBytes: Int64
        var keyCount: Int
        var pair30Count: Int
        /// Every file as it was published: a build with a changed one is never used.
        var files: [String: File]
        /// The keys (hex) whose bytes didn't match them when copied, so a rebuild reads them again.
        var damaged: [String]
        var unusedBytes: Int64
        /// Of the whole store's set (`prepareWhole`): the archives the companion wrote. The others are clones of the
        /// Mac's, whose blocks nobody checked. And the indexes' SHA-256, as the Mac's own have its dates.
        var own: [Int]?
        var indexHashes: [String: String]?
        /// When packing it began, if it was packed whole (`prepareWhole`: started from the Mac's store as it is); nil when
        /// it was made on the last build.
        var packed: Date?
    }

    private struct BlockPlan {
        var key: GameStore.KeyPrefix
        var bucket: Int
        var srcArchive: Int
        var srcOffset: Int
        var size: UInt32
        var isPair30: Bool

        /// Its index entries in the Mac's store.
        var macEntries: [IndexEntry] {
            [IndexEntry(bucket: bucket, archive: srcArchive, offset: srcOffset, size: size)]
                + (isPair30 ? [IndexEntry(bucket: bucket, archive: srcArchive, offset: srcOffset + 30, size: size - 30)] : [])
        }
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

    /// The newest index file of each bucket in `dir`.
    private static func newestIndexes(in dir: URL) throws -> [Int: (version: Int, name: String)] {
        var newest: [Int: (version: Int, name: String)] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path)
            where name.hasSuffix(".idx") && name.count == 14 {
            guard let bucket = Int(name.prefix(2), radix: 16),
                  let version = Int(name.dropFirst(2).prefix(8), radix: 16) else { continue }
            if let have = newest[bucket], have.version >= version { continue }
            newest[bucket] = (version, name)
        }
        return newest
    }

    static func readFullIndexes(in dir: URL) throws -> FullIndexes {
        let newest = try newestIndexes(in: dir)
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
        let key = try sourceKey(root: root, products: products)
        let full = try readFullIndexes(root)
        let collected = try collectBlocks(root: root, products: products, full: full)
        return buildAnalysis(root: root, products: products, full: full, collected: collected, cacheKey: key)
    }

    /// Returns a ready cached compacted store for `(root, products)` if its fingerprint still matches,
    /// or nil when compaction has not yet been built or the Mac install changed since.
    /// With `packedSince`, only one packed whole since then.
    static func cached(root: URL, products: [String], cacheBase: URL = Paths.compactedStore, packedSince: Date? = nil) -> Result? {
        guard let analysis = try? analyze(root: root, products: products) else { return nil }
        return loadValidCache(analysis.cacheKey, cacheBase: cacheBase, packedSince: packedSince)
    }

    /// Prepares (or reuses a matching cached) compacted CASC v7 store for `products` under `cacheBase`.
    /// Checks `Task.checkCancellation()` regularly during the copy and publishes atomically only once
    /// every archive and `.idx` file is complete. `packAll` packs everything unless the cached build has no
    /// unused blocks: for a device without the room they take. `packedSince` packs everything unless the cached
    /// build was packed whole since then: for a device that's sent everything again (GameFiles.CopyJournal.again).
    static func prepare(
        root: URL,
        products: [String],
        cacheBase: URL = Paths.compactedStore,
        maxArchiveBytes: Int = defaultMaxArchiveBytes,
        minFreeMarginBytes: Int64 = macFreeMarginBytes,
        packAll: Bool = false,
        packedSince: Date? = nil,
        disk: Disk = defaultDisk,
        onProgress: (@Sendable (Progress) -> Void)? = nil
    ) throws -> Result {
        try whileUnchanged(root: root, products: products) { key in
            let full = try readFullIndexes(root)
            let collected = try collectBlocks(root: root, products: products, full: full)
            let analysis = buildAnalysis(root: root, products: products, full: full, collected: collected, cacheKey: key)
            let builder = Builder(root: root, cacheBase: cacheBase, maxArchiveBytes: maxArchiveBytes,
                                  minFreeMarginBytes: minFreeMarginBytes, disk: disk, onProgress: onProgress,
                                  indexVersions: full.versions, blocks: collected.blocks, analysis: analysis)
            if let hit = loadValidCache(key, cacheBase: cacheBase, packedSince: packedSince), !packAll || hit.unusedBytes == 0 {
                // The build before it is still there when the companion quit just after publishing this one.
                try? prune(cacheBase, disk) { $0 != key }
                return hit
            }
            return try builder.build(packAll: packAll || packedSince != nil)
        }
    }

    /// Runs `build` with the key of the Mac's store as it is now, and again when the store changed under it.
    private static func whileUnchanged(root: URL, products: [String], _ build: (String) throws -> Result) throws -> Result {
        for _ in 0..<maxAttempts {
            // Battle.net can write to the store while it's read: a build that saw some of it before a change
            // and some after is thrown away and started again.
            let before = try sourceKey(root: root, products: products)
            do {
                return try build(before)
            } catch let e as CancellationError {
                throw e
            } catch {
                if (try? sourceKey(root: root, products: products)) == before { throw error }
            }
        }
        throw StillChanging()
    }

    // MARK: Every game

    /// What the products of a build of every block the Mac's indexes name are called.
    private static let everything = ["every-block"]

    /// Why the Mac's own files are sent instead of a set of them.
    enum NoWholeSet: LocalizedError {
        case volume, lowSpace(Int64)
        var errorDescription: String? {
            switch self {
            case .volume: "the game isn't on this Mac's own APFS volume, where a copy of a file takes no space"
            case .lowSpace(let free): "this Mac has \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free, under the \(ByteCountFormatter.string(fromByteCount: minWholeFreeBytes, countStyle: .file)) it keeps for Battle.net"
            }
        }
    }

    /// The Mac's store as a device that has all of its games gets it. The first time it's the store as it is: clones of
    /// its archives and indexes, with their dates, so just what a copy from the Mac's own folder sends, and nothing for
    /// a device that has that. Once Battle.net has changed it, it's the same archives still, the blocks they lack in
    /// new ones, and new indexes: a patch is sent as its blocks, not as the archives it wrote in.
    ///
    /// Throws when there can't be one (`NoWholeSet`, a full disk, …), and the Mac's own files are to be sent. Whatever is
    /// wrong with the last set starts it over, which takes no space. `startOver` does that unless the set is the Mac's
    /// store as it is already: for a device without room for the added archives. `packedSince` does unless the set was
    /// started since then, as `prepare`'s: for a device that's sent everything again, whose damage may have come from the
    /// set. Its clones too: the Mac's own archives may have been put right since. `cacheBase` is this set's alone.
    static func prepareWhole(
        root: URL,
        cacheBase: URL = Paths.wholeStore,
        maxArchiveBytes: Int = defaultMaxArchiveBytes,
        maxHeldBytes: Int64 = maxWholeHeldBytes,
        minFreeBytes: Int64 = minWholeFreeBytes,
        startOver: Bool = false,
        packedSince: Date? = nil,
        disk: Disk = Disk(freeBytes: unusedBytes),
        onProgress: (@Sendable (Progress) -> Void)? = nil
    ) throws -> Result {
        try FileManager.default.createDirectory(at: cacheBase, withIntermediateDirectories: true)
        // Asked first: a Mac that can't have a set shouldn't have its indexes read at every Play to find out.
        guard canClone(from: root.appending(path: "Data/data"), to: cacheBase) else { throw NoWholeSet.volume }
        if let free = disk.freeBytes(cacheBase), free < minFreeBytes {
            try? prune(cacheBase, disk) { _ in true }
            throw NoWholeSet.lowSpace(free)
        }
        // A Time Machine backup would hold all of it, whatever it takes here.
        var folder = cacheBase, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        return try whileUnchanged(root: root, products: everything) { key in
            if let hit = loadValidCache(key, cacheBase: cacheBase, packedSince: packedSince), !startOver || hit.addedArchives == 0 {
                try? prune(cacheBase, disk) { $0 != key }
                return hit
            }
            let full = try readFullIndexes(root)
            let collected = try collectBlocks(root: root, products: everything, full: full)
            let analysis = buildAnalysis(root: root, products: everything, full: full, collected: collected, cacheKey: key)
            return try Builder(root: root, cacheBase: cacheBase, maxArchiveBytes: maxArchiveBytes, minFreeMarginBytes: minFreeBytes,
                               disk: disk, onProgress: onProgress, indexVersions: full.versions, blocks: collected.blocks,
                               analysis: analysis).buildWhole(startOver: startOver || packedSince != nil, maxHeldBytes: maxHeldBytes)
        }
    }

    /// Whether the set is there for the Mac's store as it is now. Reads no index.
    static func hasWhole(root: URL, cacheBase: URL = Paths.wholeStore, packedSince: Date? = nil) -> Bool {
        (try? sourceKey(root: root, products: everything)).flatMap { loadValidCache($0, cacheBase: cacheBase, packedSince: packedSince) } != nil
    }

    /// Whether there's a set at all, whatever it was made from.
    static var hasAnyWhole: Bool { !contents(Paths.wholeStore).isEmpty }

    /// Deletes the set when no device is sent it any more (`isUsed`), or this Mac is short of space. Why, if it did.
    static func dropWhole(isUsed: Bool, cacheBase: URL = Paths.wholeStore, minFreeBytes: Int64 = minWholeFreeBytes,
                          disk: Disk = Disk(freeBytes: unusedBytes)) -> String? {
        guard !contents(cacheBase).isEmpty else { return nil }
        let free = disk.freeBytes(cacheBase) ?? .max
        guard !isUsed || free < minFreeBytes else { return nil }
        try? prune(cacheBase, disk) { _ in true }
        return isUsed ? NoWholeSet.lowSpace(free).localizedDescription : "no device is sent all of this Mac's games"
    }

    /// The bytes free on the volume, without what macOS could clear for it: Battle.net may not count on that.
    static func unusedBytes(at url: URL) -> Int64? {
        var s = statfs()
        return statfs(url.path, &s) == 0 ? Int64(s.f_bavail) * Int64(s.f_bsize) : nil
    }

    private static func canClone(from: URL, to: URL) -> Bool {
        var a = stat(), b = stat()
        guard stat(from.path, &a) == 0, stat(to.path, &b) == 0, a.st_dev == b.st_dev else { return false }
        return (try? to.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true
    }

    private static func contents(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    /// Deletes the builds in `cacheBase` that are `unwanted`.
    private static func prune(_ cacheBase: URL, _ disk: Disk, _ unwanted: (String) -> Bool) throws {
        for name in contents(cacheBase) where unwanted(name) {
            try disk.willChange("delete \(name)")
            try? FileManager.default.removeItem(at: cacheBase.appending(path: name))
        }
    }

    /// The build's folder name, which says what it was made from (`cacheKey(...)`), as the Mac's store is now.
    private static func sourceKey(root: URL, products: [String]) throws -> String {
        let info = try GameStore.buildInfo(root)
        let keys = { (column: String) in
            products.reduce(into: [String: String]()) { $0[$1] = info[$1]?[column] ?? "" }
        }
        return cacheKey(root: root, products: products.sorted(), buildKeys: keys("Build Key"), cdnKeys: keys("CDN Key"),
                        newestNames: try newestIndexes(in: root.appending(path: "Data/data")).mapValues(\.name))
    }

    /// One build of `blocks` into `cacheBase`.
    private struct Builder {
        var root: URL
        var cacheBase: URL
        var maxArchiveBytes: Int
        var minFreeMarginBytes: Int64
        var disk: Disk
        var onProgress: (@Sendable (Progress) -> Void)?
        var indexVersions: [Int: Int]
        var blocks: [BlockPlan]
        var analysis: Analysis

        private struct SourceChanged: Error {}
        private struct TooManyArchives: Error {}

        private var isEverything: Bool { analysis.products == GameStoreCompactor.everything }
        private var srcDataDir: URL { root.appending(path: "Data/data") }

        /// `prepareWhole`'s: on the last set, or the Mac's store as it is.
        func buildWhole(startOver: Bool, maxHeldBytes: Int64) throws -> Result {
            // What a build that was killed left: only space.
            try prune { $0.contains(".building-") }
            if !startOver, let base = lastWhole(cacheBase: cacheBase, wanted: blocks, maxArchiveBytes: maxArchiveBytes,
                                                maxHeldBytes: maxHeldBytes, srcDataDir: srcDataDir),
               hasRoom(for: base.newBytes + indexBytes) {
                do {
                    return try write(on: base)
                } catch let e where !(e is CancellationError || e is SourceChanged) {
                    // Too many archives, no space, a block that isn't right when it's read back, …
                }
            }
            return try write(on: macsOwn())
        }

        /// The Mac's store as it is, every file of it to be cloned.
        private func macsOwn() throws -> Base {
            let archives = macArchives(srcDataDir)
            var base = Base(dataDir: srcDataDir, archives: [:], keys: Set(blocks.map(\.key)), buckets: [], unusedBytes: 0,
                            freeNumbers: [], nextNumber: archives.count, newBytes: 0, indexes: [:])
            // Every archive with a block in it, and none missing between two others.
            guard blocks.allSatisfy({ $0.srcArchive < archives.count }) else { throw Failure("The Mac's store lacks an archive.") }
            for (n, file) in archives.enumerated() { base.archives[String(format: "data.%03d", n)] = file }
            for item in try newestIndexes(in: srcDataDir).values {
                guard let s = GameFiles.fileStamp(srcDataDir.appending(path: item.name)) else { throw SourceChanged() }
                base.indexes![item.name] = .init(size: s.size, date: s.date.timeIntervalSince1970)
            }
            guard base.indexes!.count == 16 else { throw Failure("The Mac's store doesn't have 16 indexes.") }
            return base
        }

        /// Builds on the last build when that can be, or packs everything. The last build stays until the new
        /// one is published, unless there's only room for one.
        func build(packAll: Bool) throws -> Result {
            try FileManager.default.createDirectory(at: cacheBase, withIntermediateDirectories: true)
            // What a build that was killed left: only space.
            try prune { $0.contains(".building-") }
            if !packAll, let base = lastBuild(products: analysis.products, cacheBase: cacheBase, wanted: blocks,
                                              maxArchiveBytes: maxArchiveBytes),
               hasRoom(for: base.newBytes + indexBytes) {
                do {
                    return try write(on: base)
                } catch let e where !(e is CancellationError || e is SourceChanged) {
                    // A volume without clones, too many archives, no space, …: pack everything instead.
                }
            }
            if hasRoom(for: analysis.compactedBytes) {
                do {
                    return try write(on: nil)
                } catch let e where isOutOfSpace(e) {
                    if others().isEmpty { throw noRoom() }
                    // Something else took the space the last build could give back.
                }
            }
            try makeRoom()
            do {
                return try write(on: nil)
            } catch let e where isOutOfSpace(e) {
                throw noRoom()
            }
        }

        /// Deletes the other builds for the space they hold, if that's enough: otherwise they stay.
        private func makeRoom() throws {
            let held = others().reduce(Int64(0)) { $0 + allocatedBytes(cacheBase.appending(path: $1)) }
            guard hasRoom(for: analysis.compactedBytes - held) else { throw noRoom() }
            try prune { _ in true }
            guard hasRoom(for: analysis.compactedBytes) else { throw noRoom() }
        }

        private func noRoom() -> NoMacSpace {
            NoMacSpace(need: analysis.compactedBytes + max(0, minFreeMarginBytes), have: disk.freeBytes(cacheBase) ?? 0)
        }

        /// Whether `bytes` more leave the margin free (yes when that isn't known, or isn't asked).
        private func hasRoom(for bytes: Int64) -> Bool {
            guard minFreeMarginBytes >= 0, let free = disk.freeBytes(cacheBase) else { return true }
            return free >= bytes + minFreeMarginBytes
        }

        private var indexBytes: Int64 { Int64(blocks.count + analysis.pair30Count) * 18 + 17 * 65_536 }

        private func others() -> [String] { contents(cacheBase) }

        private func prune(_ unwanted: (String) -> Bool) throws { try GameStoreCompactor.prune(cacheBase, disk, unwanted) }

        /// Writes the build next to the others and publishes it: `base`'s archives as they are and the blocks
        /// it doesn't have in new ones, or every block (`base` nil).
        private func write(on base: Base?) throws -> Result {
            let fm = FileManager.default, began = Date()
            let finalDir = cacheBase.appending(path: analysis.cacheKey)
            let buildDir = cacheBase.appending(path: "\(analysis.cacheKey).building-\(UUID().uuidString.prefix(8))")
            let outDataDir = buildDir.appending(path: "data")
            defer { try? fm.removeItem(at: buildDir) }
            try disk.willChange("create the folder")
            try fm.createDirectory(at: outDataDir, withIntermediateDirectories: true)

            var files: [String: ReadyManifest.File] = [:]
            func publishable(_ name: String) throws {
                guard let stamp = GameFiles.fileStamp(outDataDir.appending(path: name)) else {
                    throw Failure("Couldn't read back the compacted \(name).")
                }
                files[name] = .init(size: stamp.size, date: stamp.date.timeIntervalSince1970)
            }

            let kept = (base?.archives ?? [:]).merging(base?.indexes ?? [:]) { archive, _ in archive }
            for (name, was) in kept.sorted(by: { $0.key < $1.key }) {
                try Task.checkCancellation()
                try disk.willChange("keep \(name)")
                let from = base!.renewed.contains(name) ? srcDataDir : base!.dataDir
                try disk.clone(from.appending(path: name), outDataDir.appending(path: name))
                try publishable(name)
                guard files[name] == was else { throw Failure("\(name) of the last compacted build changed.") }
            }
            var outBuckets = base?.buckets ?? [[OutIndexEntry]](repeating: [], count: 16)

            // Sort blocks by (srcArchive, srcOffset) so each source archive is opened once and read sequentially.
            let blocks = self.blocks.filter { base?.keys.contains($0.key) != true }
                .sorted { ($0.srcArchive, $0.srcOffset) < ($1.srcArchive, $1.srcOffset) }
            let totalBlockBytes = blocks.reduce(Int64(0)) { $0 + Int64($1.size) }

            /// The archive being written, hashed for its date as it's written.
            var dst: (name: String, handle: FileHandle, hash: SHA256)?
            var damaged: [String] = [], added = base?.own ?? []

            func closeArchive() throws {
                guard let done = dst else { return }
                // On the disk before the build that names it is published: later builds keep this archive.
                try done.handle.synchronize()
                try done.handle.close()
                try setDate(contentDate(done.hash.finalize()), of: done.name)
                dst = nil
            }

            func setDate(_ date: Date, of name: String) throws {
                try disk.willChange("date \(name)")
                try fm.setAttributes([.modificationDate: date], ofItemAtPath: outDataDir.appending(path: name).path)
                try publishable(name)
            }

            func openArchive(_ number: Int) throws {
                let name = String(format: "data.%03d", number), url = outDataDir.appending(path: name)
                // A rebuild has no more archives than the Mac's store: their headers are then the game's own,
                // and a later sync can have one deleted from the device (GameFiles.unusedArchives).
                // The whole store's set needs more: their headers are made as the game's are (makeArchiveSentinels).
                if isEverything ? number > maxArchiveNumber : base != nil && !fm.fileExists(atPath: srcDataDir.appending(path: name).path) {
                    throw TooManyArchives()
                }
                added.append(number)
                try disk.willChange("create \(name)")
                guard fm.createFile(atPath: url.path, contents: nil) else {
                    throw Failure("Couldn't create compacted archive \(name).")
                }
                dst = (name, try FileHandle(forWritingTo: url), SHA256())
            }

            // The numbers `base` left free first (the small last archive it writes again), then the next ones.
            var numbers = base?.freeNumbers ?? [], next = base?.nextNumber ?? 0
            // Numbers to write again share what there is to write: none may be missing between two others.
            let maxArchiveBytes = numbers.count > 1 && isEverything
                ? min(self.maxArchiveBytes, archiveHeaderBytes + Int(totalBlockBytes) / numbers.count) : self.maxArchiveBytes
            func nextNumber() -> Int {
                if !numbers.isEmpty { return numbers.removeFirst() }
                next += 1
                return next - 1
            }

            // Where every block goes, before any is read: the archives one after another, each a chunk at a time.
            var chunks: [Chunk] = []
            if base == nil || !blocks.isEmpty {
                chunks.append(Chunk(archive: nextNumber(), offset: 0, size: archiveHeaderBytes, limit: disk.chunkBytes, isFirst: true))
            }
            for (i, block) in blocks.enumerated() {
                let size = Int(block.size), end = chunks[chunks.count - 1].end
                if end + size > maxArchiveBytes && end > archiveHeaderBytes {
                    chunks.append(Chunk(archive: nextNumber(), offset: 0, size: archiveHeaderBytes, limit: disk.chunkBytes, isFirst: true))
                } else if !chunks[chunks.count - 1].takes(block) {
                    chunks.append(Chunk(archive: chunks[chunks.count - 1].archive, offset: end, size: 0, limit: disk.chunkBytes, isFirst: false))
                }
                chunks[chunks.count - 1].add(block, at: i)
            }

            var sources: [Int: FileHandle] = [:]
            defer {
                for h in sources.values { try? h.close() }
                try? dst?.handle.close()
            }
            var bytesWritten: Int64 = 0, newArchives = 1
            onProgress?(Progress(bytesWritten: 0, totalBytes: totalBlockBytes, archivesWritten: 0,
                                 totalBlocks: blocks.count, blocksWritten: 0))

            // A chunk is written and hashed while the next one is read and checked, so there are two in memory.
            var (filled, spare) = (ChunkBuffer(usual: disk.chunkBytes), ChunkBuffer(usual: disk.chunkBytes))
            for i in 0..<(chunks.isEmpty ? 0 : chunks.count + 1) {
                try Task.checkCancellation()
                // The pool: what Foundation autoreleases would otherwise stay until the whole build is done.
                try autoreleasepool {
                    let written = i > 0 ? chunks[i - 1] : nil, read = i < chunks.count ? chunks[i] : nil
                    if let written {
                        if written.isFirst { try openArchive(written.archive) }
                        try disk.willChange("write \(dst!.name)")
                    }
                    if let read {
                        spare.resize(read.size)
                        if read.isFirst {
                            let (bytes, keys) = makeArchiveSentinels(index: read.archive, srcDataDir: srcDataDir)
                            bytes.copyBytes(to: spare.bytes)
                            for bucket in 0..<16 {
                                outBuckets[bucket].append(OutIndexEntry(key: keys[bucket], archive: read.archive, offset: bucket * 30, size: 30))
                            }
                        }
                        for (n, h) in sources where !read.sources.contains(n) {
                            try h.close()
                            sources[n] = nil
                        }
                        for n in read.sources where sources[n] == nil {
                            sources[n] = try FileHandle(forReadingFrom: srcDataDir.appending(path: String(format: "data.%03d", n)))
                        }
                    }

                    let open = sources.mapValues(\.fileDescriptor)
                    let reads = read?.reads ?? [], target = spare.bytes, source = UnsafeRawBufferPointer(filled.bytes)
                    let writeFailure = Locked<Error?>(nil), readFailure = Locked<Error?>(nil), bad = Locked<[GameStore.KeyPrefix]>([])
                    let handle = dst?.handle
                    var hash = dst?.hash ?? SHA256()
                    withUnsafeMutablePointer(to: &hash) { hash in
                        DispatchQueue.concurrentPerform(iterations: reads.count + 2) { job in
                            if job == 0 {
                                guard written != nil, let handle else { return }
                                do { try disk.write(handle, source) } catch { writeFailure.value = error }
                            } else if job == 1 {
                                if written != nil { hash.pointee.update(bufferPointer: source) }
                            } else {
                                do {
                                    let damaged = try copy(blocks[reads[job - 2].blocks], from: open, to: target, of: read!, at: reads[job - 2].offset)
                                    if !damaged.isEmpty { bad.withLock { $0 += damaged } }
                                } catch { readFailure.value = error }
                            }
                        }
                    }
                    if let failure = writeFailure.value ?? readFailure.value { throw failure }
                    damaged += bad.value.map(hexKey)

                    if let written {
                        dst!.hash = hash
                        if i == chunks.count || read!.isFirst { try closeArchive() }
                        if written.isFirst && i > 1 { newArchives += 1 }
                        bytesWritten += blocks[written.blocks].reduce(Int64(0)) { $0 + Int64($1.size) }
                        onProgress?(Progress(bytesWritten: bytesWritten, totalBytes: totalBlockBytes,
                                             archivesWritten: newArchives, totalBlocks: blocks.count,
                                             blocksWritten: written.blocks.upperBound))
                    }
                    if let read {
                        var offset = read.firstBlockOffset
                        for block in blocks[read.blocks] {
                            outBuckets[block.bucket].append(OutIndexEntry(key: block.key, archive: read.archive, offset: offset, size: block.size))
                            if block.isPair30 && block.size >= 30 {
                                outBuckets[block.bucket].append(OutIndexEntry(key: block.key, archive: read.archive, offset: offset + 30, size: block.size - 30))
                            }
                            offset += Int(block.size)
                        }
                    }
                    swap(&filled, &spare)
                }
            }
            // No archive may be missing between two others.
            guard numbers.isEmpty else { throw TooManyArchives() }
            let archiveCount = next

            // Write all 16 sorted, checksummed, 64 KiB-padded v7 .idx files.
            for bucket in 0..<16 where base?.indexes == nil {
                try Task.checkCancellation()
                let version = indexVersions[bucket] ?? 1
                let name = String(format: "%02x%08x.idx", bucket, version)
                let sortedEntries = outBuckets[bucket].sorted { a, b in
                    if a.key.high != b.key.high { return a.key.high < b.key.high }
                    if a.key.low != b.key.low { return a.key.low < b.key.low }
                    // For pair_30 entries sharing a key, Blizzard places the outer (smaller offset, larger size) first.
                    return a.offset < b.offset
                }
                let idxData = encodeIndexV7(bucket: bucket, entries: sortedEntries)
                try disk.willChange("write \(name)")
                try idxData.write(to: outDataDir.appending(path: name), options: .atomic)
                try setDate(contentDate(SHA256.hash(data: idxData)), of: name)
            }

            // The Mac's own files, every one unchanged, have nothing of the companion's to be read back.
            if base != nil && base?.indexes == nil {
                try disk.willChange("read back")
                try readBack(outDataDir, archives: archiveCount, damaged: Set(damaged))
            }

            let totalBytes = files.values.reduce(Int64(0)) { $0 + $1.size }
            let manifest = ReadyManifest(
                formatVersion: cacheFormatVersion,
                cacheKey: analysis.cacheKey,
                products: analysis.products,
                archiveCount: archiveCount,
                totalBytes: totalBytes,
                keyCount: analysis.keyCount,
                pair30Count: analysis.pair30Count,
                files: files,
                damaged: damaged.sorted(),
                unusedBytes: base?.unusedBytes ?? 0,
                own: isEverything ? added.sorted() : nil,
                indexHashes: !isEverything ? nil : try files.keys.filter { $0.hasSuffix(".idx") }.reduce(into: [:]) {
                    $0![$1] = hex(SHA256.hash(data: try Data(contentsOf: outDataDir.appending(path: $1))))
                },
                // The Mac's store as it is (macsOwn, the one with its indexes) has nothing of an earlier set either.
                packed: base == nil || base?.indexes != nil ? began : nil
            )
            let ready = buildDir.appending(path: "ready.json")
            try disk.willChange("write ready.json")
            try JSONEncoder().encode(manifest).write(to: ready)
            try syncToDisk(ready)

            // The blocks came from the store these indexes describe only if it's still the same one.
            try Task.checkCancellation()
            guard try sourceKey(root: root, products: analysis.products) == analysis.cacheKey else { throw SourceChanged() }

            try disk.willChange("publish")
            if fm.fileExists(atPath: finalDir.path) {
                // A damaged build of the same store, or one with unused blocks: swapped, so there's always one.
                if renamex_np(buildDir.path, finalDir.path, UInt32(RENAME_SWAP)) != 0 {
                    try fm.removeItem(at: finalDir)
                    try fm.moveItem(at: buildDir, to: finalDir)
                }
            } else {
                try fm.moveItem(at: buildDir, to: finalDir)
            }
            // Only one build is kept. What can't be deleted now is at the next build.
            try? prune { $0 != analysis.cacheKey }

            onProgress?(Progress(bytesWritten: totalBlockBytes, totalBytes: totalBlockBytes,
                                 archivesWritten: newArchives, totalBlocks: blocks.count,
                                 blocksWritten: blocks.count))

            return Result(
                dataDir: finalDir.appending(path: "data"),
                archiveCount: archiveCount,
                totalBytes: totalBytes,
                keyCount: analysis.keyCount,
                pair30Count: analysis.pair30Count,
                fromCache: false,
                cacheKey: analysis.cacheKey,
                keptArchives: base?.indexes == nil ? (base?.archives.count ?? 0) - (base?.renewed.count ?? 0) : 0,
                unusedBytes: manifest.unusedBytes,
                damagedBlocks: damaged.count,
                addedArchives: manifest.own?.count ?? 0,
                builtOn: manifest.packed == nil
            )
        }

        /// The Mac's archives a chunk may be from: they're open together, and an app may have 256 files open.
        private static let maxSources = 16

        /// A piece of an archive written at once (Disk.chunkBytes): its header if it's the first, then blocks.
        private struct Chunk {
            var archive: Int
            var offset: Int
            var size: Int
            let limit: Int
            var isFirst: Bool
            var blocks = 0..<0
            /// Blocks to read in one go, next to each other in the Mac's store, and where they go in the archive:
            /// a 16th of a chunk at most, so there are enough to share out over the cores.
            struct Read {
                var blocks: Range<Int>
                var offset: Int
                var size: Int
            }
            var reads: [Read] = []
            private(set) var sources: Set<Int> = []
            private var next = (srcArchive: -1, srcOffset: 0)

            var end: Int { offset + size }
            var firstBlockOffset: Int { offset + (isFirst ? archiveHeaderBytes : 0) }

            init(archive: Int, offset: Int, size: Int, limit: Int, isFirst: Bool) {
                (self.archive, self.offset, self.size, self.limit, self.isFirst) = (archive, offset, size, limit, isFirst)
            }

            func takes(_ block: BlockPlan) -> Bool {
                size + Int(block.size) <= limit && (sources.count < maxSources || sources.contains(block.srcArchive))
            }

            mutating func add(_ block: BlockPlan, at i: Int) {
                let bytes = Int(block.size)
                if next == (block.srcArchive, block.srcOffset), reads[reads.count - 1].size + bytes <= limit / 16 {
                    reads[reads.count - 1].blocks = reads[reads.count - 1].blocks.lowerBound..<(i + 1)
                    reads[reads.count - 1].size += bytes
                } else {
                    reads.append(Read(blocks: i..<(i + 1), offset: end, size: bytes))
                }
                next = (block.srcArchive, block.srcOffset + bytes)
                sources.insert(block.srcArchive)
                blocks = (blocks.isEmpty ? i : blocks.lowerBound)..<(i + 1)
                size += bytes
            }
        }

        /// Memory for a chunk, kept for the next one unless a large block made it large.
        private final class ChunkBuffer {
            private(set) var bytes = UnsafeMutableRawBufferPointer(start: nil, count: 0)
            private var memory = UnsafeMutableRawBufferPointer(start: nil, count: 0)
            private let usual: Int

            init(usual: Int) { self.usual = usual }

            func resize(_ size: Int) {
                if size > memory.count || memory.count > usual {
                    memory.deallocate()
                    memory = .allocate(byteCount: max(size, usual), alignment: 16_384)
                }
                bytes = UnsafeMutableRawBufferPointer(rebasing: memory[..<size])
            }

            deinit { memory.deallocate() }
        }

        /// Reads blocks that are next to each other in the Mac's store into their place in `chunk`, `offset` in its
        /// archive, with their headers made right for it. Returns the keys of those that aren't whole (`isWhole`).
        private func copy(_ blocks: ArraySlice<BlockPlan>, from sources: [Int: Int32], to buffer: UnsafeMutableRawBufferPointer,
                          of chunk: Chunk, at offset: Int) throws -> [GameStore.KeyPrefix] {
            let first = blocks.first!, name = String(format: "data.%03d", first.srcArchive)
            let size = blocks.reduce(0) { $0 + Int($1.size) }
            let target = UnsafeMutableRawBufferPointer(rebasing: buffer[(offset - chunk.offset)..<(offset - chunk.offset + size)])
            guard let source = sources[first.srcArchive] else { throw Failure("Missing source archive handle for \(name).") }
            var done = 0
            while done < size {
                let n = pread(source, target.baseAddress! + done, size - done, off_t(first.srcOffset + done))
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard n > 0 else {
                    let short = blocks.first { $0.srcOffset + Int($0.size) > first.srcOffset + done }!
                    throw Failure("Source archive \(name) ended early at offset \(short.srcOffset).")
                }
                done += n
            }
            var damaged: [GameStore.KeyPrefix] = [], at = 0
            for block in blocks {
                let bytes = UnsafeMutableRawBufferPointer(rebasing: target[at..<(at + Int(block.size))])
                // A dual-indexed block's header is zeros, but for a few of the game's, which have a real one.
                patchChecksumBIfNeeded(bytes.bindMemory(to: UInt8.self), archive: chunk.archive, offset: offset + at)
                if !isWhole(UnsafeRawBufferPointer(bytes), key: block.key, archive: chunk.archive, offset: offset + at) {
                    damaged.append(block.key)
                }
                at += Int(block.size)
            }
            return damaged
        }

        /// Reads a build on the last one back from its files, as the game would find it, and fails unless it holds
        /// what a store packed whole would: nothing the build kept in memory is used but the list of blocks.
        /// Every index is sound, every block is found through them once, no two share a byte or pass their
        /// archive's end, and each starts with the header of its key, size, and place. The bytes after that were
        /// checked as they were written, in this build or the one that wrote the archive, which hasn't changed.
        private func readBack(_ dataDir: URL, archives: Int, damaged: Set<String>) throws {
            struct Entry {
                var key: GameStore.KeyPrefix
                var archive: Int
                var offset: Int
                var size: Int
            }
            var extents: [[Range<Int>]] = Array(repeating: [], count: archives)
            var places: [(entry: Entry, checked: Bool)] = []
            places.reserveCapacity(blocks.count)
            let byBucket = Dictionary(grouping: blocks, by: \.bucket)
            for bucket in 0..<16 {
                try Task.checkCancellation()
                let name = String(format: "%02x%08x.idx", bucket, indexVersions[bucket] ?? 1)
                func bad(_ why: String) -> Failure { Failure("The compacted \(name) \(why).") }
                let entries = try Data(contentsOf: dataDir.appending(path: name)).withUnsafeBytes { raw -> [Entry] in
                    let p = raw.bindMemory(to: UInt8.self)
                    guard p.count >= 0x28, Int(p[10]) == bucket,
                          le32(p, 4) == hashlittle2(UnsafeBufferPointer(rebasing: p[8..<24])).c else { throw bad("has a wrong header") }
                    let bytes = Int(le32(p, 0x20))
                    guard bytes % 18 == 0, 0x28 + bytes <= p.count else { throw bad("is cut short") }
                    var out: [Entry] = [], hash: (c: UInt32, b: UInt32) = (0, 0)
                    out.reserveCapacity(bytes / 18)
                    for q in stride(from: 0x28, to: 0x28 + bytes, by: 18) {
                        hash = hashlittle2(UnsafeBufferPointer(rebasing: p[q..<(q + 18)]), pc: hash.c, pb: hash.b)
                        let at = p[(q + 9)..<(q + 14)].reduce(0) { $0 << 8 | Int($1) }
                        out.append(Entry(key: GameStore.KeyPrefix(p[q..<(q + 9)]), archive: at >> 30, offset: at & 0x3FFF_FFFF, size: Int(le32(p, q + 14))))
                    }
                    guard hash.c == le32(p, 0x24) else { throw bad("has a wrong checksum") }
                    return out
                }
                let wanted = (byBucket[bucket] ?? []).sorted { ($0.key.high, $0.key.low) < ($1.key.high, $1.key.low) }
                var next = 0, i = 0
                while i < entries.count {
                    let e = entries[i]
                    var end = i + 1
                    while end < entries.count, entries[end].key == e.key { end += 1 }
                    guard end == entries.count || (e.key.high, e.key.low) < (entries[end].key.high, entries[end].key.low) else { throw bad("is out of order") }
                    let isPair = end == i + 2 && entries[i + 1].archive == e.archive && entries[i + 1].offset == e.offset + 30
                        && entries[i + 1].size + 30 == e.size
                    guard end == i + 1 || isPair, extents.indices.contains(e.archive) else { throw bad("has an entry in a wrong place") }
                    extents[e.archive].append(e.offset..<(e.offset + e.size))
                    if next < wanted.count, wanted[next].key == e.key {
                        guard Int(wanted[next].size) == e.size, wanted[next].isPair30 == isPair else { throw bad("has a block of another size") }
                        places.append((e, !damaged.contains(hexKey(e.key))))
                        next += 1
                    }
                    i = end
                }
                guard next == wanted.count else { throw bad("lacks a block") }
            }

            var handles: [FileHandle] = []
            defer { for h in handles { try? h.close() } }
            for (n, extents) in extents.enumerated() {
                let name = String(format: "data.%03d", n)
                handles.append(try FileHandle(forReadingFrom: dataDir.appending(path: name)))
                let size = Int(try handles[n].seekToEnd()), sorted = extents.sorted { $0.lowerBound < $1.lowerBound }
                guard sorted.prefix(16) == (0..<16).map({ ($0 * 30)..<($0 * 30 + 30) })[...], sorted.last!.upperBound <= size,
                      zip(sorted, sorted.dropFirst()).allSatisfy({ $0.upperBound <= $1.lowerBound }) else {
                    throw Failure("The compacted \(name) has blocks in wrong places.")
                }
            }

            places.sort { ($0.entry.archive, $0.entry.offset) < ($1.entry.archive, $1.entry.offset) }
            let files = handles.map(\.fileDescriptor), all = places, share = 1_000, wrong = Locked<Entry?>(nil)
            for group in stride(from: 0, to: all.count, by: 64 * share) {
                try Task.checkCancellation()
                let shares = (min(all.count - group, 64 * share) + share - 1) / share
                DispatchQueue.concurrentPerform(iterations: shares) { n in
                    var start = [UInt8](repeating: 0, count: 4_096)
                    for (e, checked) in all[(group + n * share)..<min(all.count, group + (n + 1) * share)] where checked {
                        func read(_ count: Int) -> Bool { pread(files[e.archive], &start, count, off_t(e.offset)) == count }
                        var count = min(e.size, 4_096), isRight = read(count)
                        if isRight, let header = start.withUnsafeBytes({ blteHeaderSize($0) }), 30 + header > count, 30 + header <= e.size {
                            count = 30 + header
                            start = [UInt8](repeating: 0, count: count)
                            isRight = read(count)
                        }
                        if !isRight || !start.withUnsafeBytes({
                            startsRight(UnsafeRawBufferPointer(rebasing: $0[..<count]), size: e.size, key: e.key, archive: e.archive, offset: e.offset)
                        }) { wrong.value = e }
                    }
                }
                if let e = wrong.value {
                    throw Failure(String(format: "The block at %d in the compacted data.%03d isn't the one its index says.", e.offset, e.archive))
                }
            }
        }

        /// Has a file, and everything written before it, on the disk itself, so a power cut can't leave a
        /// published build with archives that never got there.
        private func syncToDisk(_ url: URL) throws {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            if fcntl(handle.fileDescriptor, F_FULLFSYNC) != 0 { try handle.synchronize() }
        }
    }

    private static func isOutOfSpace(_ error: Error) -> Bool {
        var next: NSError? = error as NSError
        while let e = next {
            if e.domain == NSPOSIXErrorDomain && (e.code == Int(ENOSPC) || e.code == Int(EDQUOT)) { return true }
            if e.domain == NSCocoaErrorDomain && e.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
            next = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private static func allocatedBytes(_ folder: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey]
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys))
        return (files?.allObjects as? [URL] ?? []).reduce(Int64(0)) {
            $0 + Int64((try? $1.resourceValues(forKeys: keys))?.totalFileAllocatedSize ?? 0)
        }
    }

    // MARK: Building on the last build

    /// What a rebuild takes over from the last build of the same games.
    private struct Base {
        var dataDir: URL
        /// The archives kept, as they were published.
        var archives: [String: ReadyManifest.File]
        /// The keys of the blocks in them that are still used, their index entries (the archives' sentinels
        /// too), and the bytes of the ones that aren't.
        var keys: Set<GameStore.KeyPrefix>
        var buckets: [[OutIndexEntry]]
        var unusedBytes: Int64
        /// The archive numbers to write again, and the first new one.
        var freeNumbers: [Int]
        var nextNumber: Int
        /// The bytes to write.
        var newBytes: Int64
        /// Of the whole store's set: the kept archives the companion wrote, the ones to clone from the Mac's store as
        /// they are there now, and the indexes to clone when nothing is to be written (the Mac's own).
        var own: [Int] = []
        var renewed: Set<String> = []
        var indexes: [String: ReadyManifest.File]?
    }

    /// A published build that's still as it was written: its manifest, if every file has the size and the
    /// date it had then. (Its date is made from its bytes, and writing to a file changes it.)
    private static func intactManifest(_ dir: URL) -> ReadyManifest? {
        guard let data = try? Data(contentsOf: dir.appending(path: "ready.json")),
              let manifest = try? JSONDecoder().decode(ReadyManifest.self, from: data),
              manifest.formatVersion == cacheFormatVersion, manifest.cacheKey == dir.lastPathComponent,
              manifest.archiveCount > 0, manifest.files.count == manifest.archiveCount + 16 else { return nil }
        let dataDir = dir.appending(path: "data")
        for i in 0..<manifest.archiveCount where manifest.files[String(format: "data.%03d", i)] == nil { return nil }
        for (name, file) in manifest.files {
            guard let stamp = GameFiles.fileStamp(dataDir.appending(path: name)),
                  stamp.size == file.size, stamp.date.timeIntervalSince1970 == file.date else { return nil }
        }
        return manifest
    }

    /// The last build of exactly these products, if a new build of `wanted` can be made on it; nil when
    /// everything is to be packed. A block stays where it is when it has the same key and size there (a key is
    /// the MD5 of its block's header, which holds the MD5 of every chunk, so it's the same bytes), and its bytes
    /// matched the key when they were copied (`isWhole`).
    private static func lastBuild(products: [String], cacheBase: URL, wanted: [BlockPlan], maxArchiveBytes: Int) -> Base? {
        for name in contents(cacheBase) where !name.contains(".building-") {
            let dir = cacheBase.appending(path: name)
            if let manifest = intactManifest(dir), manifest.products == products {
                return base(on: manifest, dataDir: dir.appending(path: "data"), wanted: wanted, maxArchiveBytes: maxArchiveBytes)
            }
        }
        return nil
    }

    /// `lastBuild` of the whole store's set; nil when it's to be started over.
    private static func lastWhole(cacheBase: URL, wanted: [BlockPlan], maxArchiveBytes: Int, maxHeldBytes: Int64, srcDataDir: URL) -> Base? {
        for dir in contents(cacheBase).filter({ !$0.contains(".building-") }).map({ cacheBase.appending(path: $0) }) {
            guard let manifest = intactManifest(dir), let own = manifest.own else { continue }
            let dataDir = dir.appending(path: "data")
            return base(on: manifest, dataDir: dataDir, wanted: wanted, maxArchiveBytes: maxArchiveBytes, whole:
                Whole(own: Set(own), manifest: manifest, dataDir: dataDir, srcDataDir: srcDataDir, maxHeldBytes: maxHeldBytes))
        }
        return nil
    }

    /// The Mac's archives, by number, up to the first it lacks.
    private static func macArchives(_ srcDataDir: URL) -> [ReadyManifest.File] {
        var out: [ReadyManifest.File] = []
        while let s = GameFiles.fileStamp(srcDataDir.appending(path: String(format: "data.%03d", out.count))) {
            out.append(.init(size: s.size, date: s.date.timeIntervalSince1970))
        }
        return out
    }

    /// Where a rebuild finds or puts every block: the archives' sizes, each wanted block's entries (nil: to be
    /// written), the numbers to write again, and the archives to take from the Mac's store as they are now.
    private struct Layout {
        var sizes: [Int64]
        var places: [[IndexEntry]?]
        var free: [Int] = []
        var renewed: [Int: ReadyManifest.File] = [:]

        /// Whether a block is the last thing in its archive.
        func ends(_ e: IndexEntry) -> Bool { Int64(e.offset) + Int64(e.size) == sizes[e.archive] }

        /// Drops the last archives, of the `own` ones and those to be written again, that nothing used is in: no
        /// number may be missing between two others.
        mutating func dropLast(_ own: Set<Int>) {
            let used = Set(places.lazy.compactMap { $0?[0].archive })
            while let n = sizes.indices.last, n > 0, own.contains(n) || free.contains(n), !used.contains(n) {
                sizes.removeLast()
                free.removeAll { $0 == n }
            }
        }

        /// Has archive `n` written again.
        mutating func rewrite(_ n: Int) {
            free.append(n)
            for i in places.indices where places[i]?[0].archive == n { places[i] = nil }
        }
    }

    /// What the whole store's set is rebuilt from, and how much of it is kept.
    private struct Whole {
        var own: Set<Int>
        var manifest: ReadyManifest
        var dataDir: URL
        var srcDataDir: URL
        var maxHeldBytes: Int64

        func fit(_ l: inout Layout, wanted: [BlockPlan], maxArchiveBytes: Int) {
            let macs = macArchives(srcDataDir), changed = overwritten()
            for i in unsound(wanted, l.places, changed) { l.places[i] = nil }
            // With something to write, the last archive written is filled up. The Mac's stay as they are.
            if l.places.contains(where: { $0 == nil }), let n = own.min(by: { (l.sizes[$0], $0) < (l.sizes[$1], $1) }),
               Double(l.sizes[n]) < Double(maxArchiveBytes) * minKeptShare { l.rewrite(n) }

            /// What each archive takes on this Mac, but for the ones to be written.
            var held = l.sizes.indices.map { n in
                own.contains(n) ? l.free.contains(n) ? 0 : l.sizes[n]
                    : min(l.sizes[n], (changed[n] ?? []).reduce(Int64(0)) { $0 + Int64(min($1.upperBound, Int(l.sizes[n])) - min($1.lowerBound, Int(l.sizes[n]))) })
            }
            func total() -> Int64 {
                held.reduce(0, +) + zip(wanted, l.places).reduce(Int64(0)) { $0 + ($1.1 == nil ? Int64($1.0.size) : 0) }
            }
            // Too much: the archives that give back the most are replaced, a clone by the Mac's of that number as it is
            // now (no space here, and the blocks added since that are in it leave the added archives), an added one by
            // what's still used of it.
            if total() > maxHeldBytes {
                let last = l.places.indices.filter { i in l.places[i].map { own.contains($0[0].archive) && l.ends($0[0]) } ?? false }
                    .map { (i: $0, place: l.places[$0]!) }
                while total() > maxHeldBytes / 2 {
                    var gain = l.sizes.indices.map { own.contains($0) && held[$0] > 0 ? held[$0] - Int64(archiveHeaderBytes) : held[$0] }
                    for (b, place) in zip(wanted, l.places) {
                        if let n = place?[0].archive, own.contains(n) { gain[n] -= Int64(b.size) }
                        // Not one that's the Mac's as it is already.
                        if place.map({ own.contains($0[0].archive) }) ?? true, gain.indices.contains(b.srcArchive),
                           !own.contains(b.srcArchive), held[b.srcArchive] > 0 { gain[b.srcArchive] += Int64(b.size) }
                    }
                    guard let n = gain.indices.max(by: { gain[$0] < gain[$1] }), gain[n] > 0 else { break }
                    held[n] = 0
                    if own.contains(n) || n >= macs.count {
                        l.rewrite(n)
                    } else {
                        l.renewed[n] = macs[n]
                        l.sizes[n] = macs[n].size
                    }
                    for (i, b) in wanted.enumerated() where l.renewed[b.srcArchive] != nil || l.places[i]?[0].archive == n {
                        l.places[i] = l.renewed[b.srcArchive] == nil ? nil : b.macEntries
                    }
                }
                l.dropLast(own)
                // An archive is indexed to its very end, as the Mac's are: an added one that stays keeps its last block,
                // unless that's the last of the Mac's archive too.
                for (i, place) in last where l.sizes.indices.contains(place[0].archive) && !l.free.contains(place[0].archive) {
                    if let now = l.places[i], now[0].archive != place[0].archive {
                        if l.ends(now[0]) { l.rewrite(place[0].archive) } else { l.places[i] = place }
                    }
                }
            }
            l.dropLast(own)
            l.free.sort()
        }

        /// Where the Mac's archives aren't their clones any more, by number.
        private func overwritten() -> [Int: [Range<Int>]] {
            var out: [Int: [Range<Int>]] = [:]
            for n in 0..<manifest.archiveCount where !own.contains(n) {
                let name = String(format: "data.%03d", n), was = manifest.files[name]!, mac = srcDataDir.appending(path: name)
                let now = GameFiles.fileStamp(mac)
                if now?.size == was.size, now?.date.timeIntervalSince1970 == was.date { continue }
                out[n] = rewritten(mac, dataDir.appending(path: name)) ?? [0..<Int.max]
            }
            return out
        }

        /// The wanted blocks to write again though the clones have them. Nobody checked the Mac's archives, and a block
        /// that Battle.net repaired has the key and size of the damaged one in the clone. So a block stays only if
        /// it's the very bytes the Mac's store has now, as good as a copy of that, or if it's whole.
        private func unsound(_ wanted: [BlockPlan], _ places: [[IndexEntry]?], _ changed: [Int: [Range<Int>]]) -> [Int] {
            var check: [Int: [(i: Int, at: IndexEntry)]] = [:]
            for (i, entries) in places.enumerated() {
                guard let at = entries?.first, !own.contains(at.archive) else { continue }
                if wanted[i].srcArchive == at.archive, wanted[i].srcOffset == at.offset {
                    guard let ranges = changed[at.archive] else { continue }
                    // The first range that ends after the block starts.
                    var low = 0, high = ranges.count
                    while low < high {
                        let mid = (low + high) / 2
                        if ranges[mid].upperBound > at.offset { high = mid } else { low = mid + 1 }
                    }
                    if low == ranges.count || ranges[low].lowerBound >= at.offset + Int(at.size) { continue }
                }
                check[at.archive, default: []].append((i, at))
            }
            let bad = Locked<[Int]>([]), archives = Array(check)
            DispatchQueue.concurrentPerform(iterations: archives.count) { k in
                let (n, blocks) = archives[k]
                let fd = open(dataDir.appending(path: String(format: "data.%03d", n)).path, O_RDONLY)
                defer { if fd >= 0 { close(fd) } }
                var out: [Int] = []
                for (i, at) in blocks.sorted(by: { $0.at.offset < $1.at.offset }) {
                    var bytes = [UInt8](repeating: 0, count: Int(at.size))
                    if pread(fd, &bytes, bytes.count, off_t(at.offset)) != bytes.count || !bytes.withUnsafeBytes({
                        GameStoreCompactor.isWhole($0, key: wanted[i].key, archive: n, offset: at.offset)
                    }) { out.append(i) }
                }
                bad.withLock { $0 += out }
            }
            return bad.value
        }
    }

    /// Where two files' bytes aren't the same ones on the disk: what was written to one since the other was cloned from
    /// it. Nil when the volume doesn't say.
    static func rewritten(_ a: URL, _ b: URL) -> [Range<Int>]? {
        func extents(_ url: URL) -> [(range: Range<Int>, place: Int64)]? {
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            let size = Int(lseek(fd, 0, SEEK_END))
            var out: [(range: Range<Int>, place: Int64)] = [], at = 0
            while at < size {
                var l = log2phys()
                (l.l2p_contigbytes, l.l2p_devoffset) = (off_t(size - at), off_t(at))
                guard fcntl(fd, F_LOG2PHYS_EXT, &l) != -1, l.l2p_contigbytes > 0 else { return nil }
                out.append((at..<(at + Int(l.l2p_contigbytes)), l.l2p_devoffset))
                at += Int(l.l2p_contigbytes)
            }
            return out
        }
        guard let x = extents(a), let y = extents(b) else { return nil }
        var out: [Range<Int>] = [], i = 0, j = 0, at = 0
        func add(_ r: Range<Int>) {
            if let last = out.last, last.upperBound == r.lowerBound { out[out.count - 1] = last.lowerBound..<r.upperBound } else { out.append(r) }
        }
        while i < x.count, j < y.count {
            let end = min(x[i].range.upperBound, y[j].range.upperBound)
            if x[i].place - Int64(x[i].range.lowerBound) != y[j].place - Int64(y[j].range.lowerBound) { add(at..<end) }
            at = end
            if x[i].range.upperBound == end { i += 1 }
            if y[j].range.upperBound == end { j += 1 }
        }
        if let end = [x, y].compactMap({ $0.last?.range.upperBound }).max(), end > at { add(at..<end) }
        return out
    }

    private static func base(on manifest: ReadyManifest, dataDir: URL, wanted: [BlockPlan], maxArchiveBytes: Int, whole: Whole? = nil) -> Base? {
        // The indexes say where everything is, so they're read back whole: small, and dated by their bytes.
        for (name, file) in manifest.files where name.hasSuffix(".idx") {
            guard let bytes = try? Data(contentsOf: dataDir.appending(path: name)),
                  manifest.indexHashes.map({ $0[name] == hex(SHA256.hash(data: bytes)) })
                      ?? (contentDate(SHA256.hash(data: bytes)).timeIntervalSince1970 == file.date) else { return nil }
        }
        guard let index = try? readFullIndexes(in: dataDir), index.versions.count == 16 else { return nil }
        let sizes = (0..<manifest.archiveCount).map { manifest.files[String(format: "data.%03d", $0)]!.size }
        let damaged = Set(manifest.damaged)

        /// `block`'s entries in the last build if it can stay there.
        func place(_ block: BlockPlan) -> [IndexEntry]? {
            guard let found = index.entriesByKey[block.key]?.sorted(by: { $0.offset < $1.offset }),
                  found.count == (block.isPair30 ? 2 : 1), let at = found.first,
                  at.size == block.size, at.bucket == block.bucket, at.offset >= archiveHeaderBytes,
                  sizes.indices.contains(at.archive), Int64(at.offset) + Int64(at.size) <= sizes[at.archive],
                  damaged.isEmpty || !damaged.contains(hexKey(block.key)) else { return nil }
            if block.isPair30 {
                guard found[1].archive == at.archive, found[1].offset == at.offset + 30, found[1].size + 30 == at.size else { return nil }
            }
            return found
        }

        var layout = Layout(sizes: sizes, places: wanted.map(place))
        if let whole {
            whole.fit(&layout, wanted: wanted, maxArchiveBytes: maxArchiveBytes)
        } else if layout.places.contains(where: { $0 == nil }) {
            // With something to write, the archives that aren't full enough to keep go into it (minKeptShare).
            for n in sizes.indices where Double(sizes[n]) < Double(maxArchiveBytes) * minKeptShare { layout.rewrite(n) }
        }
        let places = layout.places, kept = layout.sizes.indices.filter { !layout.free.contains($0) }
        guard !kept.isEmpty else { return nil }

        var base = Base(dataDir: dataDir, archives: [:], keys: [], buckets: Array(repeating: [], count: 16), unusedBytes: 0,
                        freeNumbers: layout.free, nextNumber: layout.sizes.count, newBytes: 0)
        var used: Int64 = 0
        for (block, entries) in zip(wanted, places) {
            guard let entries else {
                base.newBytes += Int64(block.size)
                continue
            }
            base.keys.insert(block.key)
            used += Int64(block.size)
            for e in entries { base.buckets[e.bucket].append(OutIndexEntry(key: block.key, archive: e.archive, offset: e.offset, size: e.size)) }
        }
        var sentinels = 0
        // A renewed archive holds what it does on the Mac now, not what the last build's indexes say.
        for n in layout.renewed.keys {
            for (bucket, key) in makeArchiveSentinels(index: n, srcDataDir: whole!.srcDataDir).1.enumerated() {
                base.buckets[bucket].append(OutIndexEntry(key: key, archive: n, offset: bucket * 30, size: 30))
                sentinels += 1
            }
        }
        let same = Set(kept).subtracting(layout.renewed.keys)
        let written = Set(zip(wanted, places).lazy.filter { $0.1 == nil }.map(\.0.key))
        for (key, entries) in index.entriesByKey {
            // A block no longer used stays in the indexes, so the build is a store like the Mac's own, filled
            // from end to end with indexed blocks, some of them another game's. Not one that wasn't whole: it
            // would be taken as good if it were used again, since the new build's list doesn't have it.
            if !base.keys.contains(key), !written.contains(key), damaged.isEmpty || !damaged.contains(hexKey(key)) {
                for e in entries where e.offset >= archiveHeaderBytes && same.contains(e.archive) {
                    base.buckets[e.bucket].append(OutIndexEntry(key: key, archive: e.archive, offset: e.offset, size: e.size))
                }
            }
            for e in entries where e.offset < archiveHeaderBytes && same.contains(e.archive) {
                base.buckets[e.bucket].append(OutIndexEntry(key: key, archive: e.archive, offset: e.offset, size: e.size))
                sentinels += 1
            }
        }
        guard sentinels == kept.count * 16 else { return nil }
        for n in kept {
            let name = String(format: "data.%03d", n)
            base.archives[name] = layout.renewed[n] ?? manifest.files[name]
            if layout.renewed[n] != nil { base.renewed.insert(name) }
        }
        if let whole {
            base.own = kept.filter { whole.own.contains($0) }
            // How much larger the set is than the Mac's store.
            base.unusedBytes = max(0, layout.sizes.indices.reduce(base.newBytes) { $0 + (layout.free.contains($1) ? 0 : layout.sizes[$1]) }
                - macArchives(whole.srcDataDir).reduce(Int64(0)) { $0 + $1.size })
            return base
        }
        base.unusedBytes = kept.reduce(Int64(0)) { $0 + sizes[$1] - Int64(archiveHeaderBytes) } - used
        guard base.unusedBytes >= 0, Double(base.unusedBytes) <= Double(used + base.newBytes) * maxUnusedShare else { return nil }
        return base
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
    private static func hexKey(_ key: GameStore.KeyPrefix) -> String { String(format: "%016llx%02x", key.high, key.low) }

    /// Whether a block as written at `(archive, offset)` is all there and its key's: it starts right
    /// (`startsRight`), the key is the MD5 of the whole of it when it has no BLTE header, and every chunk
    /// matches the MD5 the header has for it.
    static func isWhole(_ block: UnsafeRawBufferPointer, key: GameStore.KeyPrefix, archive: Int, offset: Int) -> Bool {
        guard startsRight(block, size: block.count, key: key, archive: archive, offset: offset),
              let header = blteHeaderSize(block) else { return false }
        let blte = UnsafeRawBufferPointer(rebasing: block[30...])
        if header == 0 { return GameStore.KeyPrefix(Array(Insecure.MD5.hash(data: blte).prefix(9))) == key }
        var at = header
        for entry in stride(from: 12, to: header, by: 24) {
            let size = be32(blte, entry)
            guard Insecure.MD5.hash(data: UnsafeRawBufferPointer(rebasing: blte[at..<(at + size)]))
                .elementsEqual(blte[(entry + 8)..<(entry + 24)]) else { return false }
            at += size
        }
        return true
    }

    /// Whether the start of a block of `size` bytes, its headers at least, is right for its key and place: the
    /// local header (or 30 zero bytes) for its key, size, and place, the key as the MD5 of the BLTE header,
    /// and that header's chunks as long as the block. Without a BLTE header, the key says nothing yet.
    private static func startsRight(_ start: UnsafeRawBufferPointer, size: Int, key: GameStore.KeyPrefix, archive: Int, offset: Int) -> Bool {
        guard size > 38, let header = blteHeaderSize(start) else { return false }
        let p = start.bindMemory(to: UInt8.self)
        if !p[0..<30].allSatisfy({ $0 == 0 }) {
            let local = UnsafeBufferPointer(rebasing: p[0..<30])
            guard GameStore.KeyPrefix(local[7..<16].reversed()) == key, Int(le32(local, 16)) == size,
                  le32(local, 22) == checksumA(local), le32(local, 26) == checksumB(local, archive: archive, offset: offset)
            else { return false }
        }
        if header == 0 { return true }
        guard header >= 12, 30 + header <= start.count else { return false }
        let blte = UnsafeRawBufferPointer(rebasing: start[30..<(30 + header)])
        guard 12 + (be32(blte, 8) & 0xFF_FFFF) * 24 == header,
              GameStore.KeyPrefix(Array(Insecure.MD5.hash(data: blte).prefix(9))) == key else { return false }
        return stride(from: 12, to: header, by: 24).reduce(30 + header) { $0 + be32(blte, $1) } == size
    }

    /// The size of a block's BLTE header (0: it has none, and is one chunk), or nil when it isn't BLTE.
    private static func blteHeaderSize(_ start: UnsafeRawBufferPointer) -> Int? {
        guard start.count >= 38, be32(start, 30) == 0x424C_5445 else { return nil }
        return be32(start, 34)
    }

    private static func be32(_ p: UnsafeRawBufferPointer, _ at: Int) -> Int {
        Int(p[at]) << 24 | Int(p[at + 1]) << 16 | Int(p[at + 2]) << 8 | Int(p[at + 3])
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
    static func patchChecksumBIfNeeded(_ buf: UnsafeMutableBufferPointer<UInt8>, archive: Int, offset: Int) {
        guard buf.count >= 30 else { return }
        // Fast skip for raw BLTE or 30-byte zero-padded headers.
        if buf[0] == UInt8(ascii: "B") && buf[1] == UInt8(ascii: "L") &&
            buf[2] == UInt8(ascii: "T") && buf[3] == UInt8(ascii: "E") {
            return
        }
        if (0..<30).allSatisfy({ buf[$0] == 0 }) { return }

        let header = UnsafeBufferPointer(buf), validA = le32(header, 22) == checksumA(header)
        guard validA else { return }
        let newB = checksumB(header, archive: archive, offset: offset)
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

        // One past the Mac's last, made as Blizzard's are. On one install, each of the 141 archives' keys end in the same
        // bytes, after the archive's number (two bytes) and the one byte under 16 that has the key's own bucket be
        // the one before the header's.
        if index > 0, let fh = try? FileHandle(forReadingFrom: srcDataDir.appending(path: "data.000")) {
            defer { try? fh.close() }
            if let first = try? fh.read(upToCount: archiveHeaderBytes), first.count == archiveHeaderBytes {
                var out = Data(), keys: [GameStore.KeyPrefix] = []
                for i in 0..<16 {
                    var key = (0..<16).map { first[15 - $0] }
                    (key[0], key[1], key[2]) = (0, UInt8(index & 0xFF), UInt8(index >> 8))
                    let x = key[0..<9].reduce(0, ^)
                    key[0] = UInt8(((i + 15) & 15) ^ Int((x & 15) ^ (x >> 4)))
                    var header = Array(key.reversed()) + [UInt8](repeating: 0, count: 14)
                    header.withUnsafeMutableBufferPointer { p in
                        putLE32(p, 16, 30)
                        putLE16(p, 20, 1)
                        putLE32(p, 22, checksumA(UnsafeBufferPointer(p)))
                        putLE32(p, 26, checksumB(UnsafeBufferPointer(p), archive: index, offset: i * 30))
                    }
                    out.append(contentsOf: header)
                    keys.append(GameStore.KeyPrefix(key.prefix(9)))
                }
                return (out, keys)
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

        if products == everything {
            // Whatever the indexes name, in a build or not: all that a copy of the Mac's own files has.
            wantedKeys = Set(full.entriesByKey.lazy.filter { $0.value.contains { $0.offset >= archiveHeaderBytes } }.map(\.key))
        }
        for product in products.sorted() where products != everything {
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
        collected: Collected,
        cacheKey: String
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

    /// Fingerprint: format version + products + build/CDN keys + newest .idx names/sizes/mtimes.
    private static func cacheKey(root: URL, products sortedProducts: [String], buildKeys: [String: String],
                                 cdnKeys: [String: String], newestNames: [Int: String]) -> String {
        let fm = FileManager.default
        let dataDir = root.appending(path: "Data/data")
        var hasher = SHA256()
        hasher.update(data: Data("sp-compact-v\(cacheFormatVersion)\n".utf8))
        for p in sortedProducts {
            hasher.update(data: Data("p:\(p):\(buildKeys[p] ?? ""):\(cdnKeys[p] ?? "")\n".utf8))
        }
        for bucket in 0..<16 {
            guard let name = newestNames[bucket] else { continue }
            let attrs = try? fm.attributesOfItem(atPath: dataDir.appending(path: name).path)
            let sz = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            hasher.update(data: Data("i:\(name):\(sz):\(Int64(mtime))\n".utf8))
        }
        if sortedProducts == everything {
            // Scan and Repair can put a block right where it is, and touch no index.
            for (n, file) in macArchives(dataDir).enumerated() {
                hasher.update(data: Data("a:\(n):\(file.size):\(file.date)\n".utf8))
            }
        }
        let digest = hasher.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
        return "\(sortedProducts.joined(separator: "-"))-\(digest)"
    }

    private static func loadValidCache(_ cacheKey: String, cacheBase: URL, packedSince: Date? = nil) -> Result? {
        let dir = cacheBase.appending(path: cacheKey)
        guard let manifest = intactManifest(dir) else { return nil }
        if let packedSince, (manifest.packed ?? .distantPast) < packedSince { return nil }
        return Result(
            dataDir: dir.appending(path: "data"),
            archiveCount: manifest.archiveCount,
            totalBytes: manifest.totalBytes,
            keyCount: manifest.keyCount,
            pair30Count: manifest.pair30Count,
            fromCache: true,
            cacheKey: cacheKey,
            unusedBytes: manifest.unusedBytes,
            damagedBlocks: manifest.damaged.count,
            addedArchives: manifest.own?.count ?? 0,
            builtOn: manifest.packed == nil
        )
    }

    static func availableBytes(at url: URL) -> Int64? {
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

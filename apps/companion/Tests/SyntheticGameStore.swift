import CryptoKit
import XCTest

/// A Mac install made of our own random bytes, with two games in one store as Battle.net keeps them: blocks
/// named by the MD5 of their BLTE header, holes reused before an archive grows, and a new version of each
/// index a change touches. Used by the tests of what a sync sends (`FakeDevice`).
final class SyntheticGameStore {
    struct Block: Equatable {
        var key: [UInt8], archive: Int, offset: Int, size: Int, paired: Bool
        var prefix: GameStore.KeyPrefix { GameStore.KeyPrefix(key.prefix(9)) }
    }

    struct RNG: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static let forever = "wowf", retail = "wow", third = "wow_third"
    let root: URL
    var blocks: [String: [Block]] = [forever: [], retail: []]
    private(set) var encodings: [String: Block] = [:]
    private(set) var buildKeys: [String: String] = [:]
    /// When Battle.net last changed the install (its .build.info).
    var clock = Date(timeIntervalSince1970: 1_790_000_000)
    private var rng: RNG
    private let archiveCap: Int
    private var products: [String] { blocks.keys.sorted() }
    private var sentinels: [Block] = [], ends: [Int] = [], holes: [(archive: Int, offset: Int, size: Int)] = []
    private var versions = [Int](repeating: 0x20, count: 16), changedBuckets = Set(0..<16), changedArchives: Set<Int> = []

    /// `three`: a third game too. `apart`: also three, each one's blocks in archives of its own but for the first and last.
    init(root: URL, seed: UInt64 = 1, foreverBytes: Int = 1_200_000, archiveCap: Int = 400_000, three: Bool = false, apart: Bool = false) throws {
        self.root = root
        self.archiveCap = archiveCap
        rng = RNG(state: seed)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        if three || apart { blocks[Self.third] = [] }
        var bytes = 0
        while bytes < foreverBytes {
            bytes += try add(Self.forever).size
            if !apart { _ = try add(Self.retail) }
            if three { _ = try add(Self.third) }
        }
        if apart {
            for product in [Self.retail, Self.third] {
                bytes = 0
                while bytes < foreverBytes { bytes += try add(product).size }
            }
        }
        for product in [Self.forever, Self.retail, Self.third] where blocks[product] != nil { try writeEncoding(product) }
        try commit()
        // Played on the Mac since every update these tests make, so nothing holds the store back (Unplayed).
        let logs = root.appending(path: "_forever_/Logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data("log".utf8).write(to: logs.appending(path: "Client.log"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 4_000_000_000)],
                                              ofItemAtPath: logs.appending(path: "Client.log").path)
    }

    var data: URL { root.appending(path: "Data/data") }
    func archive(_ n: Int) -> URL { data.appending(path: String(format: "data.%03d", n)) }
    /// Every block a game needs, its encoding file's included.
    func wanted(_ product: String = forever) -> [Block] { blocks[product]! + [encodings[product]!] }

    func bytes(of b: Block) throws -> Data {
        let h = try FileHandle(forReadingFrom: archive(b.archive))
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(b.offset))
        return try h.read(upToCount: b.size) ?? Data()
    }

    // MARK: What Battle.net does to it

    /// A patch: `bytes` or more of a game's blocks replaced by new ones, and a new build.
    func patch(_ product: String = forever, bytes: Int) throws {
        var done = 0
        while done < bytes {
            let i = Int.random(in: 0..<blocks[product]!.count, using: &rng)
            free(blocks[product]!.remove(at: i))
            done += try add(product).size
        }
        try writeEncoding(product)
        try commit()
    }

    /// Moves blocks to other places, as when Battle.net packs the store. No game gets a new build, so
    /// .build.info keeps its date.
    func move(_ count: Int, _ product: String = forever) throws {
        for _ in 0..<count {
            let i = Int.random(in: 0..<blocks[product]!.count, using: &rng)
            try move(at: i, product)
        }
        try commit(newBuild: false)
    }

    /// A patch that leaves none of a game's blocks in one archive.
    func vacate(_ archive: Int, _ product: String = forever) throws {
        for i in blocks[product]!.indices where blocks[product]![i].archive == archive { try move(at: i, product) }
        holes.removeAll()
        try writeEncoding(product)
        try commit()
    }

    private func move(at i: Int, _ product: String) throws {
        let old = blocks[product]![i], raw = try bytes(of: old)
        holes.removeAll()
        blocks[product]![i] = try place(raw.dropFirst(30), key: old.key, paired: old.paired)
        free(old)
    }

    /// A patch that only drops blocks, and one that brings back what it dropped. They keep their places.
    func drop(_ dropped: [Block], _ product: String = forever) throws {
        blocks[product]!.removeAll { dropped.contains($0) }
        changedBuckets.formUnion(dropped.map { bucket($0.key) })
        try writeEncoding(product)
        try commit()
    }

    func restore(_ dropped: [Block], _ product: String = forever) throws {
        blocks[product]! += dropped
        changedBuckets.formUnion(dropped.map { bucket($0.key) })
        try writeEncoding(product)
        try commit()
    }

    /// Rewrites two indexes with nothing in them changed.
    func touchIndexes(newBuild: Bool = true) throws {
        changedBuckets.formUnion([3, 10])
        try commit(newBuild: newBuild)
    }

    /// Overwrites bytes inside a block, where they are.
    func overwrite(_ b: Block, at offset: Int, with bytes: Data) throws {
        let h = try FileHandle(forUpdating: archive(b.archive))
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(b.offset + offset))
        try h.write(contentsOf: bytes)
    }

    // MARK: Writing it

    private func be(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * (n - 1 - $0))) } }
    private func le(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
    private func hex(_ b: some Sequence<UInt8>) -> String { b.map { String(format: "%02x", $0) }.joined() }
    private func bucket(_ key: [UInt8]) -> Int { let x = key[0..<9].reduce(0, ^); return Int((x & 15) ^ (x >> 4)) }
    private func free(_ b: Block) { holes.append((b.archive, b.offset, b.size)); changedBuckets.insert(bucket(b.key)) }

    private func localHeader(_ key: [UInt8], size: Int, flags: Int, archive: Int, offset: Int) -> [UInt8] {
        var h = Array(key.reversed()) + le(size, 4) + le(flags, 2) + [UInt8](repeating: 0, count: 8)
        h.replaceSubrange(22..<26, with: le(Int(h.withUnsafeBufferPointer { GameStoreCompactor.checksumA($0) }), 4))
        h.replaceSubrange(26..<30, with: le(Int(h.withUnsafeBufferPointer {
            GameStoreCompactor.checksumB($0, archive: archive, offset: offset)
        }), 4))
        return h
    }

    private func add(_ product: String) throws -> Block {
        var payload = Data(count: Int.random(in: 1_000...16_000, using: &rng))
        payload.withUnsafeMutableBytes { raw in
            for i in stride(from: 0, to: raw.count - 7, by: 8) { raw.storeBytes(of: rng.next(), toByteOffset: i, as: UInt64.self) }
        }
        let b = try put(payload, paired: rng.next() % 3 == 0)
        blocks[product]!.append(b)
        return b
    }

    private func put(_ payload: Data, paired: Bool) throws -> Block {
        // Two chunks, as real blocks of more than one have.
        let chunks = [payload.prefix(payload.count / 2), payload.suffix(payload.count - payload.count / 2)].map { Data("N".utf8) + $0 }
        var blte = Data("BLTE".utf8)
        blte += be(12 + 24 * chunks.count, 4) + [0x0F] + be(chunks.count, 3)
        for c in chunks { blte += be(c.count, 4) + be(c.count - 1, 4) + Array(Insecure.MD5.hash(data: c)) }
        let key = Array(Insecure.MD5.hash(data: blte))
        for c in chunks { blte += c }
        return try place(blte, key: key, paired: paired)
    }

    private func place(_ blte: Data, key: [UInt8], paired: Bool) throws -> Block {
        let size = 30 + blte.count
        var at = (archive: -1, offset: 0)
        if let i = holes.firstIndex(where: { $0.size >= size }) {
            at = (holes[i].archive, holes[i].offset)
            holes[i] = (at.archive, at.offset + size, holes[i].size - size)
        } else {
            if ends.isEmpty || ends.last! + size > archiveCap { try newArchive() }
            at = (ends.count - 1, ends.last!)
            ends[at.archive] += size
        }
        let h = try FileHandle(forUpdating: archive(at.archive))
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(at.offset))
        // Most dual-indexed blocks have zeros for a header, but not all.
        try h.write(contentsOf: (paired && key[0] % 8 != 0 ? [UInt8](repeating: 0, count: 30)
            : localHeader(key, size: size, flags: 0, archive: at.archive, offset: at.offset)) + blte)
        changedArchives.insert(at.archive)
        changedBuckets.insert(bucket(key))
        return Block(key: key, archive: at.archive, offset: at.offset, size: size, paired: paired)
    }

    private func newArchive() throws {
        let n = ends.count
        var bytes = Data()
        for i in 0..<16 {
            var key = [UInt8](repeating: 0x11, count: 16)
            key[0] = UInt8(i ^ n); key[1] = UInt8(n); key[2] = UInt8(i)
            bytes += localHeader(key, size: 30, flags: 1, archive: n, offset: i * 30)
            sentinels.append(Block(key: key, archive: n, offset: i * 30, size: 30, paired: false))
        }
        try bytes.write(to: archive(n))
        ends.append(bytes.count)
        changedArchives.insert(n)
        changedBuckets = Set(0..<16)
    }

    private func writeEncoding(_ product: String) throws {
        if let old = encodings[product] { free(old) }
        let keys = blocks[product]!.map(\.key), perPage = 100, pages = (keys.count + perPage - 1) / perPage
        var d = Data("EN".utf8)
        d += [1, 16, 16, 0, 4, 0, 4] + be(pages, 4) + be(0, 4) + [0] + be(1, 4) + [UInt8](repeating: 0, count: 1 + pages * 32)
        for p in 0..<pages {
            var page = Data()
            for k in keys[(p * perPage)..<min(keys.count, (p + 1) * perPage)] { page += [1, 0, 0, 0, 0, 0] + k + k }
            d += page + Data(count: 4096 - page.count)
        }
        encodings[product] = try put(d, paired: false)
    }

    /// Writes the indexes that changed as new versions, and the builds. `newBuild`: .build.info gets a new date.
    private func commit(newBuild: Bool = true) throws {
        let fm = FileManager.default
        clock += 86_400
        var entries = [[(key: GameStore.KeyPrefix, archive: Int, offset: Int, size: UInt32)]](repeating: [], count: 16)
        for b in products.flatMap(wanted) {
            let q = bucket(b.key)
            entries[q].append((b.prefix, b.archive, b.offset, UInt32(b.size)))
            if b.paired { entries[q].append((b.prefix, b.archive, b.offset + 30, UInt32(b.size - 30))) }
        }
        for s in sentinels { entries[s.offset / 30].append((s.prefix, s.archive, s.offset, 30)) }
        for q in changedBuckets {
            let name = { String(format: "%02x%08x.idx", q, self.versions[q]) }
            try? fm.removeItem(at: data.appending(path: name()))
            versions[q] += 1
            let sorted = entries[q].sorted { ($0.key.high, $0.key.low, $0.offset) < ($1.key.high, $1.key.low, $1.offset) }
            try GameStoreCompactor.encodeIndexV7(bucket: q, entries: sorted).write(to: data.appending(path: name()))
            try date(data.appending(path: name()), clock)
        }
        for a in changedArchives { try date(archive(a), clock) }
        (changedArchives, changedBuckets) = ([], [])
        guard newBuild else { return }
        var info = "Branch!STRING:0|Active!DEC:1|Build Key!HEX:16|Version!STRING:0|Product!STRING:0\n"
        for product in products {
            let encoding = hex(encodings[product]!.key)
            let text = "# Build Config\nbuild-uid = \(product)\nencoding = \(encoding) \(encoding)\n"
            let key = hex(Insecure.MD5.hash(data: Data(text.utf8))), url = root.appending(path: "Data/" + GameFiles.configPath(key))
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
            try date(url, clock)
            buildKeys[product] = key
            info += "us|1|\(key)|1.0.0.1|\(product)\n"
        }
        try info.write(to: root.appending(path: ".build.info"), atomically: true, encoding: .utf8)
        try date(root.appending(path: ".build.info"), clock)
    }

    private func date(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}

/// A device's container in a folder. What a sync sends is decided by `GameFiles.plan` itself, from this
/// folder's listing, and nothing else: files arrive whole, in the plan's order, with the Mac's date cut to
/// whole seconds, and the launcher's deletions happen once the sync finished.
final class FakeDevice {
    struct Sync {
        /// The store's files sent (names in Data/data/) and their sizes.
        var store: [String: Int64] = [:]
        var plan: GameFiles.Plan
        var finished: Bool
        var archives: [String] { store.keys.filter { $0.hasPrefix("data.") }.sorted() }
        var archiveBytes: Int64 { store.filter { $0.key.hasPrefix("data.") }.values.reduce(0, +) }
        var bytes: Int64 { store.values.reduce(0, +) }
    }

    let root: URL
    private let device: Device
    private let journal: GameFiles.CopyJournal.Store

    init(root: URL, name: String = "iPad") throws {
        self.root = root
        device = Device(name: name, udid: "fake-\(root.lastPathComponent)", kind: .iPad)
        journal = .init(udid: device.udid, suiteName: root.appending(path: "journal").path)
        for dir in ["Documents", "Library"] {
            try FileManager.default.createDirectory(at: root.appending(path: dir), withIntermediateDirectories: true)
        }
    }

    var store: URL { root.appending(path: "Documents/Data/data") }
    var markedDone: Bool {
        (try? String(contentsOf: root.appending(path: GameFiles.copyMarker), encoding: .utf8)) != GameFiles.copyMarkerCopying
    }

    private func list(_ dir: String) -> [String: (size: Int64, date: Date)] {
        let base = root.appending(path: dir), fm = FileManager.default
        var out: [String: (size: Int64, date: Date)] = [:]
        for case let path as String in fm.enumerator(atPath: base.path) ?? .init() {
            guard let a = try? fm.attributesOfItem(atPath: base.appending(path: path).path),
                  a[.type] as? FileAttributeType == .typeRegular else { continue }
            out[path] = ((a[.size] as! NSNumber).int64Value, a[.modificationDate] as! Date)
        }
        return out
    }

    /// `compacted` nil: the Mac's own archives, all of them (which of them a subset needs is read from the
    /// person's real install, not `installRoot`).
    func plan(_ mac: SyntheticGameStore, _ compacted: URL?) async throws -> GameFiles.Plan {
        // Not the companion's own, which a Play on this Mac, or another run of these tests, may be using.
        let staging = GameFiles.stagingFolder
        GameFiles.stagingFolder = root.appending(path: "staging")
        defer { GameFiles.stagingFolder = staging }
        let key = mac.buildKeys[SyntheticGameStore.forever]!
        let line = BlizzardCDN.buildInfoLine(
            product: SyntheticGameStore.forever,
            version: .init(region: "us", buildConfig: key, cdnConfig: "", keyRing: "", buildID: "1", versionsName: "1.0.0.1", productConfig: ""),
            cdns: .init(path: "tpr/wow", hosts: "example.invalid", servers: ""), tags: "")
        return try await GameFiles.plan(
            [.forever], on: device, copy: true,
            builds: [.init(product: SyntheticGameStore.forever, buildKey: key, line: line, configs: [:])],
            clients: [SyntheticGameStore.forever: key], compactedDataDir: compacted, journal: journal,
            installRoot: mac.root, installedFlavors: [.forever], holdsDataSubset: compacted != nil,
            macRegionSnapshot: { nil }, macInstall: { true },
            listFiles: { dir, _ in self.list(dir ?? "") },
            fetchBuildInfo: { to in try FileManager.default.copyItem(at: self.root.appending(path: "Documents/.build.info"), to: to) })
    }

    /// One Play's copy. `stopAfter`: the cable is pulled after that many files, with half of the next one there.
    @discardableResult
    func sync(_ mac: SyntheticGameStore, _ compacted: URL?, stopAfter: Int? = nil) async throws -> Sync {
        let plan = try await plan(mac, compacted), fm = FileManager.default
        XCTAssertNil(plan.storeKept)
        var sync = Sync(plan: plan, finished: true)
        func write(_ copy: GameFiles.Copy, half: Bool = false) throws {
            let to = root.appending(path: copy.destination)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: to)
            if half {
                let all = try Data(contentsOf: copy.source)
                try all.prefix(all.count / 2).write(to: to)
                return
            }
            try fm.copyItem(at: copy.source, to: to)
            let date = try XCTUnwrap(fm.attributesOfItem(atPath: copy.source.path)[.modificationDate] as? Date)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))],
                                 ofItemAtPath: to.path)
        }
        for (i, copy) in plan.copies.enumerated() {
            if i == stopAfter {
                try write(copy, half: true)
                sync.finished = false
                return sync
            }
            try write(copy)
            if copy.destination.hasPrefix("Documents/Data/data/") {
                sync.store[(copy.destination as NSString).lastPathComponent] = copy.size
            }
        }
        if let done = plan.markDone { try write(done) }
        for path in plan.deletions { try? fm.removeItem(at: root.appending(path: path)) }
        return sync
    }

    /// How many of the game's blocks the device's store doesn't give back as the Mac has them: found through
    /// the newest indexes, as the client does, with a valid header for where they are.
    func unreadable(_ mac: SyntheticGameStore, _ product: String = SyntheticGameStore.forever) throws -> Int {
        try Self.unreadable(in: store, mac, product)
    }

    /// The same, of the archives and indexes in `store`.
    static func unreadable(in store: URL, _ mac: SyntheticGameStore, _ product: String = SyntheticGameStore.forever) throws -> Int {
        let index = try GameStoreCompactor.readFullIndexes(in: store)
        // Whole archives, compared as Data: this runs after most steps of most tests, unoptimized.
        var device: [Int: Data] = [:], source: [Int: Data] = [:]
        return try mac.wanted(product).filter { b in
            guard let found = index.entriesByKey[b.prefix]?.sorted(by: { $0.offset < $1.offset }),
                  found.count == (b.paired ? 2 : 1), Int(found[0].size) == b.size,
                  !b.paired || found[1].offset == found[0].offset + 30 && Int(found[1].size) == b.size - 30 else { return true }
            let at = found[0]
            if device[at.archive] == nil {
                device[at.archive] = (try? Data(contentsOf: store.appending(path: String(format: "data.%03d", at.archive)))) ?? Data()
            }
            if source[b.archive] == nil { source[b.archive] = try Data(contentsOf: mac.archive(b.archive)) }
            guard at.offset + b.size <= device[at.archive]!.count else { return true }
            let got = device[at.archive]![at.offset..<(at.offset + b.size)], want = source[b.archive]![b.offset..<(b.offset + b.size)]
            // The header's first 26 bytes don't depend on where the block is; its last four do.
            guard got.prefix(26) == want.prefix(26), got.dropFirst(30) == want.dropFirst(30) else { return true }
            let end = Array(got.dropFirst(26).prefix(4))
            if want.prefix(30).allSatisfy({ $0 == 0 }) { return end != [0, 0, 0, 0] }
            let sum = Array(got.prefix(30)).withUnsafeBufferPointer { GameStoreCompactor.checksumB($0, archive: at.archive, offset: at.offset) }
            return end != (0..<4).map { UInt8(truncatingIfNeeded: sum >> (8 * $0)) }
        }.count
    }
}

extension XCTestCase {
    /// A folder of the test's own, deleted after it.
    func scratchFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "sp-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

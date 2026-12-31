import CryptoKit
import Network
import XCTest
import zlib

/// BlizzardCDN against a made-up CDN served from memory: builds whose version rows, configs, encoding
/// file, install manifest, archive index, and universal client are made here from our own bytes, in the
/// CDN's formats. No Blizzard file is read, except by the opt-in comparison at the end.
final class BlizzardCDNTests: XCTestCase {
    static let exePath = "World of Warcraft Classic.app/Contents/MacOS/World of Warcraft Classic"

    /// The CDN's files by host and path, served with ranges, and what was asked for.
    final class FakeCDN: @unchecked Sendable {
        private let lock = NSLock()
        private var files: [String: Data] = [:]
        private(set) var requests: [(path: String, bytes: Int)] = []

        subscript(path: String) -> Data? {
            get { lock.withLock { files[path] } }
            set { lock.withLock { files[path] = newValue } }
        }

        func reset() { lock.withLock { requests = [] } }

        /// Bytes served for paths with this prefix.
        func bytes(_ prefix: String) -> Int { lock.withLock { requests.filter { $0.path.hasPrefix(prefix) }.map(\.bytes).reduce(0, +) } }

        var fetch: BlizzardCDN.Fetch {
            { [self] url, range in
                let path = (url.host() ?? "") + url.path()
                guard let data = self[path] else { throw BlizzardCDN.NotFound(url: url) }
                let out = range.map { Data(data[$0.clamped(to: 0..<data.count)]) } ?? data
                lock.withLock { requests.append((path, out.count)) }
                return out
            }
        }
    }

    /// One build on the CDN: its keys and the client's arm64 slice.
    struct Build {
        var buildConfig: String, cdnConfig: String
        var exeKey: String
        var arm64: Data
        var encodingKey: String
        /// The encoding file's pages, its last chunk.
        var encodingPagesBytes: Int
    }

    private func md5(_ d: Data) -> Data { Data(Insecure.MD5.hash(data: d)) }
    private func be(_ v: Int, _ n: Int) -> Data { Data((0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * (n - 1 - $0))) }) }
    private func le32(_ v: Int) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) }) }

    private func zlibCompress(_ input: Data) -> Data {
        var length = compressBound(uLong(input.count))
        var out = [UInt8](repeating: 0, count: Int(length))
        let bytes = [UInt8](input)
        precondition(compress(&out, &length, bytes, uLong(bytes.count)) == Z_OK)
        return Data(out.prefix(Int(length)))
    }

    /// Bytes that look a little like code: compressible but not uniform.
    private func filler(_ count: Int, seed: UInt32) -> Data {
        var x = seed &* 2_654_435_761 | 1
        return Data((0..<count).map { i in
            x ^= x << 13; x ^= x >> 17; x ^= x << 5
            return i % 3 == 0 ? UInt8(truncatingIfNeeded: x) : UInt8(i % 7)
        })
    }

    /// A chunked BLTE file of `parts`, each stored (N) or zlib (Z); its encoded key is its header's MD5.
    private func blte(_ parts: [(mode: Character, content: Data)]) -> (key: String, data: Data) {
        let chunks = parts.map { p in p.mode == "Z" ? Data("Z".utf8) + zlibCompress(p.content) : Data("N".utf8) + p.content }
        var header = Data("BLTE".utf8) + be(12 + 24 * chunks.count, 4) + Data([0x0F]) + be(chunks.count, 3)
        for (c, p) in zip(chunks, parts) { header += be(c.count, 4) + be(p.content.count, 4) + md5(c) }
        return (md5(header).hex, chunks.reduce(header, +))
    }

    /// A universal file: an x86_64 slice, then the arm64 one at a 16 KB boundary.
    private func universal(arm64: Data, x86: Data) -> Data {
        let armOffset = (4096 + x86.count + 0x3FFF) & ~0x3FFF
        var d = be(0xCAFE_BABE, 4) + be(2, 4)
        d += be(0x0100_0007, 4) + be(3, 4) + be(4096, 4) + be(x86.count, 4) + be(12, 4)
        d += be(0x0100_000C, 4) + be(0, 4) + be(armOffset, 4) + be(arm64.count, 4) + be(14, 4)
        d += Data(count: 4096 - d.count) + x86
        return d + Data(count: armOffset - d.count) + arm64
    }

    /// Puts a build of product `product` on `cdn`: its executable loose, or (`loose` false) in the second
    /// of two archives. The encoding file's pages are one stored chunk, as Retail's are.
    /// `client` is the arm64 slice (nil uses filler). PlayTests also uses this to serve its games' clients.
    /// The executable is in chunks of `chunk` bytes. If `mangle` changes the encoded file, we use the
    /// changed header's MD5 as its key.
    @discardableResult
    func addBuild(_ cdn: FakeCDN, seed: UInt32, loose: Bool = true, client: Data? = nil,
                  chunk: Int = 8192, mangle: ((inout Data) -> Void)? = nil) -> Build {
        func put(_ kind: String, _ key: String, _ data: Data) { cdn["cdn.test/tpr/wow/" + BlizzardCDN.path(kind, key)] = data }
        let arm64 = client ?? filler(50_000, seed: seed), exe = universal(arm64: arm64, x86: filler(300_000, seed: seed + 1))
        let exeContentKey = md5(exe)
        var exeBlob = blte(stride(from: 0, to: exe.count, by: chunk).enumerated().map { i, at in
            (i % 2 == 0 ? "Z" : "N", Data(exe[at..<min(at + chunk, exe.count)]))
        })
        if let mangle {
            let header = exeBlob.data.dropFirst(4).prefix(4).reduce(0) { $0 << 8 | Int($1) }
            mangle(&exeBlob.data)
            exeBlob.key = md5(exeBlob.data.prefix(header)).hex
        }

        // The install manifest (unchunked): the client for the US and for China, and a Windows file.
        let tags = ["OSX", "Windows", "US", "CN"]
        let entries: [(String, Data, Set<String>)] = [
            (Self.exePath.replacingOccurrences(of: "/", with: "\\"), exeContentKey, ["OSX", "US"]),
            (Self.exePath.replacingOccurrences(of: "/", with: "\\"), md5(Data("china \(seed)".utf8)), ["OSX", "CN"]),
            ("Wow.exe", md5(Data("windows \(seed)".utf8)), ["Windows", "US"]),
        ]
        var manifest = Data("IN".utf8) + Data([1, 16]) + be(tags.count, 2) + be(entries.count, 4)
        for tag in tags {
            let mask = entries.enumerated().reduce(UInt8(0)) { $0 | ($1.element.2.contains(tag) ? 0x80 >> UInt8($1.offset) : 0) }
            manifest += Data(tag.utf8) + Data([0]) + be(1, 2) + Data([mask])
        }
        for (name, key, _) in entries { manifest += Data(name.utf8) + Data([0]) + key + be(1234, 4) }
        let installBlob = Data("BLTE".utf8) + be(0, 4) + Data("N".utf8) + manifest
        put("data", md5(installBlob).hex, installBlob)

        // The encoding file: the client's key among 1500 others, in 1 KB pages (58 of them).
        let pairs = ([(exeContentKey, Data(hex: exeBlob.key)!)] + (0..<1500).map { (md5(Data("c\(seed).\($0)".utf8)), md5(Data("e\(seed).\($0)".utf8))) })
            .sorted { $0.0.lexicographicallyPrecedes($1.0) }
        var pages: [Data] = [], firstKeys: [Data] = []
        for (ck, ek) in pairs {
            let e = Data([1]) + be(100, 5) + ck + ek
            if pages.isEmpty || pages[pages.count - 1].count + e.count > 1024 { pages.append(Data()); firstKeys.append(ck) }
            pages[pages.count - 1] += e
        }
        pages = pages.map { $0 + Data(count: 1024 - $0.count) }
        let espec = Data("z\0".utf8)
        let head = Data("EN".utf8) + Data([1, 16, 16]) + be(1, 2) + be(1, 2) + be(pages.count, 4) + be(0, 4) + Data([0]) + be(espec.count, 4)
        let index = zip(firstKeys, pages).reduce(Data()) { $0 + $1.0 + md5($1.1) }
        let encoding = blte([("N", head), ("Z", espec), ("Z", index), ("N", pages.reduce(Data(), +))])
        put("data", encoding.key, encoding.data)

        // The client, loose or in an archive.
        var archives: [String] = []
        if loose {
            put("data", exeBlob.key, exeBlob.data)
        } else {
            for (n, holds) in [(0, false), (1, true)] {
                let name = md5(Data("archive \(seed) \(n)".utf8)).hex
                let other = (md5(Data("other \(n)".utf8)), filler(100, seed: 9))
                let stored = holds ? [other, (Data(hex: exeBlob.key)!, exeBlob.data)] : [other]
                var archive = Data(), block = Data()
                for (key, data) in stored {
                    block += key + be(data.count, 4) + be(archive.count, 4)
                    archive += data
                }
                put("data", name, archive)
                let footer = Data(count: 8) + Data([1, 0, 0, 4, 4, 4, 16, 8]) + le32(stored.count) + Data(count: 8)
                put("data", name + ".index", block + Data(count: 4096 - block.count) + Data(count: 24) + footer)
                archives.append(name)
            }
        }

        let cdnConfig = Data("# CDN Configuration\n\narchives = \(archives.joined(separator: " "))\n".utf8)
        let buildConfig = Data(("# Build Configuration\n\ninstall = \(md5(manifest).hex) \(md5(installBlob).hex)\n"
                                + "install-size = \(manifest.count) \(installBlob.count)\n"
                                + "encoding = \(md5(Data("enc".utf8)).hex) \(encoding.key)\n").utf8)
        put("config", md5(cdnConfig).hex, cdnConfig)
        put("config", md5(buildConfig).hex, buildConfig)
        return Build(buildConfig: md5(buildConfig).hex, cdnConfig: md5(cdnConfig).hex, exeKey: exeBlob.key, arm64: arm64,
                     encodingKey: encoding.key, encodingPagesBytes: pages.count * 1024)
    }

    /// Makes `build` the patch service's current one for `product`.
    private func publish(_ cdn: FakeCDN, _ product: String, _ build: Build) {
        cdn["service.test/\(product)/versions"] = Data("""
            Region!STRING:0|BuildConfig!HEX:16|CDNConfig!HEX:16|KeyRing!HEX:16|BuildId!DEC:4|VersionsName!String:0|ProductConfig!HEX:16
            ## seqn = 7
            eu|\(String(repeating: "0", count: 32))|\(build.cdnConfig)||1|1.0.0.1|
            us|\(build.buildConfig)|\(build.cdnConfig)||4321|1.2.3.4321|\(String(repeating: "e", count: 32))

            """.utf8)
        cdn["service.test/\(product)/cdns"] = Data("""
            Name!STRING:0|Path!STRING:0|Hosts!STRING:0|Servers!STRING:0|ConfigPath!STRING:0
            ## seqn = 3
            us|tpr/wow|cdn.test other.test|http://other.test/?maxhosts=8 https://cdn.test/?maxhosts=4&fallback=1 https://other.test/?fallback=1|tpr/configs/data

            """.utf8)
    }

    private func client(_ cdn: FakeCDN, partial: Int = 1 << 20) -> BlizzardCDN {
        let cache = FileManager.default.temporaryDirectory.appending(path: "sp-cdn-tests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: cache) }
        var c = BlizzardCDN(cache: cache, fetch: cdn.fetch, patchService: { _ in URL(string: "https://service.test")! })
        c.partialChunkBytes = partial
        return c
    }

    // MARK: Tests

    func testClientIsTheArm64SliceFetchedInPart() async throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 1)
        publish(cdn, "wow_test", build)
        let result = try await client(cdn).client(product: "wow_test", region: "us", executable: Self.exePath)
        XCTAssertEqual(try Data(contentsOf: result.slice), build.arm64)
        XCTAssertEqual(result.version, BlizzardCDN.Version(region: "us", buildConfig: build.buildConfig, cdnConfig: build.cdnConfig,
                                                           keyRing: "", buildID: "4321", versionsName: "1.2.3.4321",
                                                           productConfig: String(repeating: "e", count: 32)))
        XCTAssertEqual(result.buildConfig["encoding"]?.last, build.encodingKey)
        // Only the chunks covering the slice (and the header and first chunk) were fetched, not the x86 half.
        let exe = try XCTUnwrap(cdn["cdn.test/tpr/wow/" + BlizzardCDN.path("data", build.exeKey)])
        let fetched = cdn.bytes("cdn.test/tpr/wow/" + BlizzardCDN.path("data", build.exeKey))
        XCTAssertGreaterThan(exe.count, 250_000)
        XCTAssertLessThan(fetched, 100_000)
    }

    func testSecondRunFetchesNothingFromTheCDN() async throws {
        let cdn = FakeCDN()
        publish(cdn, "wow_test", addBuild(cdn, seed: 2))
        let c = client(cdn)
        let first = try await c.client(product: "wow_test", region: "us", executable: Self.exePath)
        cdn.reset()
        let again = try await c.client(product: "wow_test", region: "us", executable: Self.exePath)
        XCTAssertEqual(again.slice, first.slice)
        XCTAssertEqual(cdn.bytes("cdn.test"), 0)
        XCTAssertGreaterThan(cdn.bytes("service.test"), 0)
    }

    func testClientInAnArchive() async throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 3, loose: false)
        publish(cdn, "wow_test", build)
        let result = try await client(cdn).client(product: "wow_test", region: "us", executable: Self.exePath)
        XCTAssertEqual(try Data(contentsOf: result.slice), build.arm64)
    }

    func testEncodingPageReadAloneAndChecked() async throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 4)
        publish(cdn, "wow_test", build)
        let encodingPath = "cdn.test/tpr/wow/" + BlizzardCDN.path("data", build.encodingKey)
        let result = try await client(cdn, partial: 0).client(product: "wow_test", region: "us", executable: Self.exePath)
        XCTAssertEqual(try Data(contentsOf: result.slice), build.arm64)
        // The header probe, the header and index chunks, the mode byte, and one 1 KB page, of 58 KB.
        XCTAssertLessThan(cdn.bytes(encodingPath), BlizzardCDN.headerProbe + 4096)

        // A page that doesn't match the index's checksum is refused.
        var encoding = try XCTUnwrap(cdn[encodingPath])
        for i in (encoding.count - build.encodingPagesBytes)..<encoding.count { encoding[i] ^= 0x55 }
        cdn[encodingPath] = encoding
        do {
            _ = try await client(cdn, partial: 0).client(product: "wow_test", region: "us", executable: Self.exePath)
            XCTFail("a corrupt encoding page was read")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("checksum"), error.localizedDescription)
        }
    }

    func testCorruptChunkIsRefused() async throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 5)
        publish(cdn, "wow_test", build)
        let path = "cdn.test/tpr/wow/" + BlizzardCDN.path("data", build.exeKey)
        var exe = try XCTUnwrap(cdn[path])
        exe[exe.count - 10] ^= 0xFF
        cdn[path] = exe
        do {
            _ = try await client(cdn).client(product: "wow_test", region: "us", executable: Self.exePath)
            XCTFail("a corrupt chunk was decoded")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("checksum"), error.localizedDescription)
        }
    }

    func testANewBuildPrunesTheOldOne() async throws {
        let cdn = FakeCDN()
        let old = addBuild(cdn, seed: 6), other = addBuild(cdn, seed: 7)
        publish(cdn, "wow_test", old)
        publish(cdn, "wow_other", other)
        let c = client(cdn)
        let oldSlice = try await c.client(product: "wow_test", region: "us", executable: Self.exePath).slice
        let otherSlice = try await c.client(product: "wow_other", region: "us", executable: Self.exePath).slice

        let new = addBuild(cdn, seed: 8)
        publish(cdn, "wow_test", new)
        let newSlice = try await c.client(product: "wow_test", region: "us", executable: Self.exePath).slice
        let names = try FileManager.default.contentsOfDirectory(atPath: c.cache.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldSlice.path))
        XCTAssertFalse(names.contains { $0.hasPrefix(old.buildConfig) || $0.hasPrefix(old.encodingKey) })
        XCTAssertTrue(FileManager.default.fileExists(atPath: newSlice.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherSlice.path))
        XCTAssertTrue(names.contains(other.buildConfig))
    }

    func testServersAreTheRegionsHTTPSOnes() async throws {
        let cdn = FakeCDN()
        publish(cdn, "wow_test", addBuild(cdn, seed: 9))
        let servers = try await client(cdn).connected(product: "wow_test", region: "us").servers
        XCTAssertEqual(servers.map(\.absoluteString), ["https://cdn.test/tpr/wow", "https://other.test/tpr/wow"])
        do {
            _ = try await client(cdn).version(product: "wow_test", region: "u.s")
            XCTFail("a region that isn't a host name label went into a URL")
        } catch {}
    }

    func testArm64SliceOfEachKindOfMachO() throws {
        let arm = filler(100, seed: 10)
        let fat = universal(arm64: arm, x86: filler(50, seed: 11))
        let range = try BlizzardCDN.arm64Slice(fat.prefix(4096), fileSize: fat.count)
        XCTAssertEqual(fat[range], arm)
        // FAT_MAGIC_64, with an arm64e entry first, which `lipo -thin arm64` doesn't take.
        var fat64 = be(0xCAFE_BABF, 4) + be(2, 4)
        fat64 += be(0x0100_000C, 4) + be(2, 4) + be(4096, 8) + be(10, 8) + be(14, 4) + be(0, 4)
        fat64 += be(0x0100_000C, 4) + be(0, 4) + be(8192, 8) + be(20, 8) + be(14, 4) + be(0, 4)
        XCTAssertEqual(try BlizzardCDN.arm64Slice(fat64, fileSize: 8212), 8192..<8212)
        let thin = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0, 0, 0x01]) + Data(count: 24)
        XCTAssertEqual(try BlizzardCDN.arm64Slice(thin, fileSize: 5000), 0..<5000)
        XCTAssertThrowsError(try BlizzardCDN.arm64Slice(Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0, 0, 0x01]), fileSize: 8))
    }

    func testExecutableKeyFollowsTheRegion() throws {
        let us = md5(Data("us".utf8)), cn = md5(Data("cn".utf8))
        let name = Self.exePath.replacingOccurrences(of: "/", with: "\\")
        let entries = [BlizzardCDN.InstallEntry(name: name, ckey: cn, size: 1, tags: ["OSX", "CN"]),
                       BlizzardCDN.InstallEntry(name: name, ckey: us, size: 1, tags: ["OSX", "US", "EU"]),
                       BlizzardCDN.InstallEntry(name: name, ckey: md5(Data("win".utf8)), size: 1, tags: ["Windows", "US"])]
        XCTAssertEqual(try BlizzardCDN.executableKey(entries, path: Self.exePath, region: "us"), us)
        XCTAssertEqual(try BlizzardCDN.executableKey(entries, path: Self.exePath, region: "eu"), us)
        XCTAssertEqual(try BlizzardCDN.executableKey(entries, path: Self.exePath, region: "cn"), cn)
        XCTAssertThrowsError(try BlizzardCDN.executableKey(entries, path: Self.exePath, region: "kr"))  // two candidates
        XCTAssertThrowsError(try BlizzardCDN.executableKey(entries, path: "Other.app/Contents/MacOS/Other", region: "us"))
    }

    /// A .build.info written from the patch service's rows has Battle.net's header and a row laid out as an
    /// install's, the install's own columns empty, and reads back as the rows it was made from.
    func testBuildInfoFromServiceRows() throws {
        let key = String(repeating: "a1", count: 16), cdnKey = String(repeating: "b2", count: 16), ring = String(repeating: "c3", count: 16)
        let version = BlizzardCDN.Version(region: "us", buildConfig: key, cdnConfig: cdnKey, keyRing: ring, buildID: "1",
                                          versionsName: "12.1.5.1", productConfig: "")
        let cdns = BlizzardCDN.CDNs(path: "tpr/wow", hosts: "a.example b.example", servers: "https://a.example/?maxhosts=4")
        let line = BlizzardCDN.buildInfoLine(product: "wow", version: version, cdns: cdns, tags: "OSX enUS text?")
        XCTAssertEqual(line, "us|1|\(key)|\(cdnKey)|||tpr/wow|a.example b.example|https://a.example/?maxhosts=4|OSX enUS text?|||12.1.5.1|\(ring)|wow")
        let text = GameStore.buildInfoText([line])
        XCTAssertEqual(text.split(separator: "\n").first,
                       "Branch!STRING:0|Active!DEC:1|Build Key!HEX:16|CDN Key!HEX:16|Install Key!HEX:16|IM Size!DEC:4|CDN Path!STRING:0|"
                       + "CDN Hosts!STRING:0|CDN Servers!STRING:0|Tags!STRING:0|Armadillo!STRING:0|Last Activated!STRING:0|"
                       + "Version!STRING:0|KeyRing!HEX:16|Product!STRING:0")
        let row = try XCTUnwrap(GameStore.BuildInfo(text)?.byProduct["wow"])
        XCTAssertEqual(row["Build Key"], key)
        XCTAssertEqual(row["KeyRing"], ring)
        XCTAssertEqual(row["Branch"], "us")
        XCTAssertEqual(row["CDN Servers"], cdns.servers)
        XCTAssertEqual(row["Install Key"], "")
        // A device's newer row for the product is kept over it, as for the Mac's rows.
        let newer = text.replacingOccurrences(of: "12.1.5.1", with: "12.1.5.2")
        XCTAssertEqual(GameStore.deviceBuildInfo(mac: text, device: newer).newer, ["wow"])
    }

    /// `connected` keeps the region's cdns row, for .build.info.
    func testConnectedKeepsTheCDNRow() async throws {
        let cdn = BlizzardCDN(cache: FileManager.default.temporaryDirectory, fetch: { url, _ in
            guard url.lastPathComponent == "cdns" else { throw BlizzardCDN.NotFound(url: url) }
            return Data("Name!STRING:0|Path!STRING:0|Hosts!STRING:0|Servers!STRING:0|ConfigPath!STRING:0\n## seqn = 1\n"
                        .appending("us|tpr/wow|h1 h2|http://h1/?x=1 https://h2/?x=2|tpr/configs/data\n").utf8)
        })
        let connected = try await cdn.connected(product: "wow", region: "us")
        XCTAssertEqual(connected.cdns, BlizzardCDN.CDNs(path: "tpr/wow", hosts: "h1 h2", servers: "http://h1/?x=1 https://h2/?x=2"))
        XCTAssertEqual(connected.servers, [URL(string: "https://h2/tpr/wow")!])
    }

    // MARK: The launcher's port (apps/client/spcdn.m)

    final class Box: @unchecked Sendable {
        var data: Data?
        var problem: String?
    }

    /// `fetch` as the launcher's SPFetch: blocking, a 404 reported as SPCDNNotFound.
    static func launcherFetch(_ fetch: @escaping BlizzardCDN.Fetch) -> SPFetch {
        { url, range, problem in
            let done = DispatchSemaphore(value: 0), box = Box()
            Task.detached {
                do {
                    box.data = try await fetch(url, range.length > 0 ? range.location..<(range.location + range.length) : nil)
                } catch is BlizzardCDN.NotFound {
                    box.problem = SPCDNNotFound
                } catch {
                    box.problem = error.localizedDescription
                }
                done.signal()
            }
            done.wait()
            if box.data == nil { problem.pointee = box.problem as NSString? }
            return box.data
        }
    }

    /// What became of a streamed request (its number from 0, its range, the body): the bytes that arrive, and
    /// why it ended if it didn't end whole.
    typealias Fate = (_ request: Int, _ url: URL, _ range: NSRange, _ body: Data) -> (Data, String?)

    /// `fetch` as the launcher's SPStream, in pieces of `piece` bytes.
    static func launcherStream(_ fetch: @escaping SPFetch, piece: Int = 1000, asked: Asked = Asked(), fate: Fate? = nil) -> SPStream {
        { url, range, take, problem in
            asked.ranges.append(range)
            guard var body = fetch(url, range, problem) else { return false }
            var why: String?
            if let fate { (body, why) = fate(asked.ranges.count - 1, url, range, body) }
            for at in stride(from: 0, to: body.count, by: piece) {
                let bytes = [UInt8](body[(body.startIndex + at)..<min(body.startIndex + at + piece, body.endIndex)])
                if !take(bytes, bytes.count) { why = "stopped"; break }
            }
            if let why { problem.pointee = why as NSString }
            return why == nil
        }
    }

    /// The ranges streamed.
    final class Asked { var ranges: [NSRange] = [] }

    /// The launcher's port on `cdn`: the servers it takes from the cdns table, and the slice it writes or
    /// why it couldn't. A failure has to leave the file that was there, and no run may use what others left
    /// (a slice cut short, grown, with a byte wrong, or another build's), or leave anything of its own.
    private func launcherSlice(_ cdn: FakeCDN, _ product: String, _ build: Build, piece: Int = 1000, asked: Asked = Asked(),
                               fate: Fate? = nil) throws
        -> (servers: [URL], slice: Data?, problem: String?, tags: [String]?) {
        let cdns = String(decoding: try XCTUnwrap(cdn["service.test/\(product)/cdns"]), as: UTF8.self)
        let servers = sp_cdn_servers(try XCTUnwrap(sp_table_row(cdns, "Name", "us")))
        let dir = FileManager.default.temporaryDirectory.appending(path: "sp-cdn-port-\(UUID().uuidString)")
        let out = dir.appending(path: "x.arm64"), before = Data("the slice before".utf8)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var flipped = build.arm64
        flipped[flipped.count / 2] ^= 1
        let files = ["x.arm64": before, "x.arm64.part": Data(build.arm64.prefix(20_000)), "x.arm64.aaaaaa.part": build.arm64 + Data([0]),
                     "x.arm64.bbbbbb.part": flipped, "x.arm64.cccccc.part": filler(90_000, seed: 1)]
        for (name, data) in files { try data.write(to: dir.appending(path: name)) }
        var problem: NSString?
        var tags: NSArray?
        let fetch = Self.launcherFetch(cdn.fetch)
        let ok = sp_cdn_slice(servers, build.buildConfig, build.cdnConfig, Self.exePath, "us", fetch,
                              Self.launcherStream(fetch, piece: piece, asked: asked, fate: fate), out.path, &tags, &problem)
        let written = try Data(contentsOf: out)
        if !ok { XCTAssertEqual(written, before, "a failed download changed the file") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), files.keys.sorted())
        return (servers, ok ? written : nil, problem as String?, tags as? [String])
    }

    func testLauncherPortFetchesTheSameSlice() async throws {
        let cdn = FakeCDN()
        let loose = addBuild(cdn, seed: 21), archived = addBuild(cdn, seed: 22, loose: false)
        publish(cdn, "wow_test", loose)
        publish(cdn, "wow_archived", archived)
        let expected = try await client(cdn).connected(product: "wow_test", region: "us").servers
        cdn.reset()
        let port = try launcherSlice(cdn, "wow_test", loose)
        XCTAssertEqual(port.servers, expected)
        XCTAssertEqual(port.slice, loose.arm64, port.problem ?? "")
        // The install manifest's tag names come back, for the launcher's check of the locales a build ships.
        XCTAssertEqual(port.tags, ["OSX", "Windows", "US", "CN"])
        // In part, as the companion's: not the x86 half.
        XCTAssertLessThan(cdn.bytes("cdn.test/tpr/wow/" + BlizzardCDN.path("data", loose.exeKey)), 100_000)
        let inArchive = try launcherSlice(cdn, "wow_archived", archived)
        XCTAssertEqual(inArchive.slice, archived.arm64, inArchive.problem ?? "")
    }

    /// Nothing fetched outlives the call. The launcher makes it from main(), whose autorelease pool never
    /// drains, and then runs the game in the same process: whatever is only autoreleased here stays in the
    /// game's footprint (it was 170 to 200 MB).
    func testLauncherPortLeavesNothingInTheCallersPool() throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 26)
        publish(cdn, "wow_test", build)
        let cdns = String(decoding: try XCTUnwrap(cdn["service.test/wow_test/cdns"]), as: UTF8.self)
        let servers = sp_cdn_servers(try XCTUnwrap(sp_table_row(cdns, "Name", "us")))
        let fetch = Self.launcherFetch(cdn.fetch), served = Counter(), freed = Counter()
        let counted: SPFetch = { url, range, problem in
            guard let d = fetch(url, range, problem) else { return nil }
            let copy = UnsafeMutableRawPointer.allocate(byteCount: max(d.count, 1), alignment: 1)
            d.copyBytes(to: copy.assumingMemoryBound(to: UInt8.self), count: d.count)
            served.add(d.count)
            return Data(referencing: NSData(bytesNoCopy: copy, length: d.count) { p, n in
                p.deallocate()
                freed.add(n)
            })
        }
        let out = FileManager.default.temporaryDirectory.appending(path: "sp-cdn-pool-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        for gone in [false, true] {
            if gone { cdn["cdn.test/tpr/wow/" + BlizzardCDN.path("data", build.exeKey)] = nil }
            autoreleasepool {
                var problem: NSString?
                var tags: NSArray?
                let ok = sp_cdn_slice(servers, build.buildConfig, build.cdnConfig, Self.exePath, "us", counted,
                                      Self.launcherStream(counted), out.path, &tags, &problem)
                XCTAssertEqual(ok, !gone)
                XCTAssertGreaterThan(served.requests, 0)
                XCTAssertEqual(freed.requests, served.requests, "bodies still held when sp_cdn_slice returns")
                XCTAssertEqual(freed.bytes, served.bytes)
                // What it does give back outlives its own pool.
                XCTAssertEqual(tags as? [String], ["OSX", "Windows", "US", "CN"])
                XCTAssertEqual((problem as String?)?.contains("doesn't have the client"), gone ? true : nil)
            }
        }
    }

    func testLauncherPortRefusesACorruptChunk() throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 23)
        publish(cdn, "wow_test", build)
        let path = "cdn.test/tpr/wow/" + BlizzardCDN.path("data", build.exeKey)
        var exe = try XCTUnwrap(cdn[path])
        exe[exe.count - 10] ^= 0xFF
        cdn[path] = exe
        let port = try launcherSlice(cdn, "wow_test", build)
        XCTAssertNil(port.slice)
        XCTAssertTrue(port.problem?.contains("checksum") == true, port.problem ?? "")
    }

    /// Chunks of any size, whatever pieces they arrive in, loose or in an archive.
    func testLauncherPortTakesAnyChunkSize() throws {
        for (n, (chunk, piece)) in [(64, 1000), (333, 1), (8192, 8192), (8191, 65_536), (1 << 20, 7777)].enumerated() {
            let cdn = FakeCDN()
            let build = addBuild(cdn, seed: 40 + UInt32(n), loose: n % 2 == 0, chunk: chunk)
            publish(cdn, "wow_test", build)
            let port = try launcherSlice(cdn, "wow_test", build, piece: piece)
            XCTAssertEqual(port.slice, build.arm64, "chunks of \(chunk) in pieces of \(piece): \(port.problem ?? "")")
        }
    }

    /// A request that drops is followed by one for the rest: from the first chunk not written yet, on the next
    /// server (here one that doesn't have the file), so nothing that arrived whole is asked for again.
    func testLauncherPortGoesOnAfterDrops() throws {
        try sideBySide([0.1, 0.5, 0.95]) { at in
            let cdn = FakeCDN()
            let build = self.addBuild(cdn, seed: 30, chunk: 1000)
            self.publish(cdn, "wow_test", build)
            let asked = Asked()
            var drops = 0, arrived = 0
            let port = try self.launcherSlice(cdn, "wow_test", build, asked: asked) { _, _, _, body in
                let keep = drops < 3 ? max(1500, Int(Double(body.count) * at)) : body.count
                if drops < 3 { drops += 1 }
                arrived += min(keep, body.count)
                return (body.prefix(keep), keep < body.count ? "dropped" : nil)
            }
            XCTAssertEqual(port.slice, build.arm64, port.problem ?? "")
            XCTAssertEqual(drops, 3)
            let run = asked.ranges[0]
            XCTAssertTrue(zip(asked.ranges, asked.ranges.dropFirst()).allSatisfy { $0.location <= $1.location && NSMaxRange($1) == NSMaxRange(run) })
            XCTAssertLessThanOrEqual(arrived, run.length + 3 * 1100, "more than the chunk a drop cut was sent again")
        }
    }

    /// Wrong bytes from one server, then right ones: the chunk is asked for again, and only the right one is kept.
    func testLauncherPortTakesABadChunkFromAnotherTry() throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 31, chunk: 1000)
        publish(cdn, "wow_test", build)
        let asked = Asked()
        let port = try launcherSlice(cdn, "wow_test", build, asked: asked) { request, _, _, body in
            var body = body
            if request == 0 { body[body.startIndex + body.count / 2] ^= 0xFF }
            return (body, nil)
        }
        XCTAssertEqual(port.slice, build.arm64, port.problem ?? "")
        XCTAssertGreaterThan(asked.ranges[1].location, asked.ranges[0].location)
    }

    /// Tries that bring nothing new end it: a body that's always short, and a server that always refuses.
    func testLauncherPortGivesUpWithNoProgress() throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 32)
        publish(cdn, "wow_test", build)
        try sideBySide([(100, nil, "cut short"), (0, "HTTP 500", "HTTP 500")] as [(Int, String?, String)]) { keep, why, says in
            let asked = Asked()
            let port = try self.launcherSlice(cdn, "wow_test", build, asked: asked) { _, _, _, body in (body.prefix(keep), why) }
            XCTAssertNil(port.slice)
            XCTAssertTrue(port.problem?.contains(says) == true, port.problem ?? "")
            XCTAssertEqual(asked.ranges.count, 3)
        }
    }

    /// Chunk tables that lie, each under a key that matches it: refused with a reason, never by asking for the
    /// memory or the place they claim.
    func testLauncherPortRefusesATableThatLies() throws {
        func set(_ value: UInt32, at: Int) -> (inout Data) -> Void {
            { d in withUnsafeBytes(of: value.bigEndian) { d.replaceSubrange(at..<(at + 4), with: $0) } }
        }
        func count(_ d: Data) -> Int { Int(d[9]) << 16 | Int(d[10]) << 8 | Int(d[11]) }
        let cases: [(String, (inout Data) -> Void)] = [
            ("a header of 4 GB", set(.max, at: 4)),
            ("16 million chunks", { d in d.replaceSubrange(9..<12, with: [0xFF, 0xFF, 0xFF]) }),
            ("no chunks", { d in d.replaceSubrange(9..<12, with: [0, 0, 0]) }),
            ("a first chunk of 4 GB", set(.max, at: 12)),
            ("a first chunk that decodes to 4 GB", set(.max, at: 16)),
            ("a last chunk of 4 GB", { d in set(.max, at: 12 + 24 * (count(d) - 1))(&d) }),
            ("a last chunk that's empty", { d in set(0, at: 12 + 24 * (count(d) - 1))(&d) }),
            ("a last chunk that decodes to 4 GB", { d in set(.max, at: 16 + 24 * (count(d) - 1))(&d) }),
            ("a last chunk that decodes to nothing", { d in set(0, at: 16 + 24 * (count(d) - 1))(&d) }),
            ("every chunk of 4 GB", { d in for i in 0..<count(d) { set(.max, at: 12 + 24 * i)(&d); set(.max, at: 16 + 24 * i)(&d) } }),
        ]
        for (n, (name, mangle)) in cases.enumerated() {
            let cdn = FakeCDN()
            let build = addBuild(cdn, seed: 50 + UInt32(n), mangle: mangle)
            publish(cdn, "wow_test", build)
            let port = try launcherSlice(cdn, "wow_test", build)
            XCTAssertNil(port.slice, name)
            XCTAssertNotNil(port.problem, name)
        }
    }

    func testLauncherPortClearsStoppedDownloads() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sp-cdn-parts-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        XCTAssertNil(sp_slice_parts_clear(dir.path))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // classic's stamp went before a download that never finished, so nothing would ever use its slice again.
        for name in ["retail.arm64", "spbuild-retail", "retail.arm64.part", "retail.arm64.a1B2c3.part", "classic.arm64", ".dat.nosync1"] {
            try Data("x".utf8).write(to: dir.appending(path: name))
        }
        let line = try XCTUnwrap(sp_slice_parts_clear(dir.path))
        for name in ["retail.arm64.part", "retail.arm64.a1B2c3.part", "classic.arm64", ".dat.nosync1"] { XCTAssertTrue(line.contains(name), line) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["retail.arm64", "spbuild-retail"])
        XCTAssertNil(sp_slice_parts_clear(dir.path))
    }

    /// Two downloads of one file at once (a second copy of the app, say): neither puts the other's unfinished file
    /// in place.
    func testLauncherPortTwoDownloadsAtOnce() throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 33, chunk: 1000)
        publish(cdn, "wow_test", build)
        let servers = sp_cdn_servers(try XCTUnwrap(sp_table_row(String(decoding: try XCTUnwrap(cdn["service.test/wow_test/cdns"]), as: UTF8.self), "Name", "us")))
        let out = FileManager.default.temporaryDirectory.appending(path: "sp-cdn-two-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: out) }
        let half = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0), over = DispatchSemaphore(value: 0)
        func download(_ stream: @escaping SPStream) -> Bool {
            var problem: NSString?
            return sp_cdn_slice(servers, build.buildConfig, build.cdnConfig, Self.exePath, "us", Self.launcherFetch(cdn.fetch), stream, out.path,
                                nil, &problem)
        }
        let whole = Self.launcherStream(Self.launcherFetch(cdn.fetch))
        // The second stops halfway until the first is done.
        let second: SPStream = { url, range, take, problem in
            var arrived = 0
            return whole(url, range, { bytes, n in
                if arrived < range.length / 2, arrived + n >= range.length / 2 { half.signal(); goOn.wait() }
                arrived += n
                return take(bytes, n)
            }, problem)
        }
        var began = false
        XCTAssertTrue(download { url, range, take, problem in
            if !began {
                began = true
                Thread { XCTAssertTrue(download(second)); over.signal() }.start()
                half.wait()
            }
            return whole(url, range, take, problem)
        })
        XCTAssertEqual(try Data(contentsOf: out), build.arm64)
        goOn.signal()
        over.wait()
        XCTAssertEqual(try Data(contentsOf: out), build.arm64)
    }

    static var clock: UInt64 = 0

    /// A download that only crawls ends, so a person with a game that works gets to Play Anyway: after 10 minutes
    /// on one chunk, or 30 in all. Time the app spent suspended isn't counted.
    func testLauncherPortEndsACrawl() throws {
        let was = sp_cdn_clock
        defer { sp_cdn_clock = was }
        sp_cdn_clock = { BlizzardCDNTests.clock }
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 34, chunk: 1000)
        publish(cdn, "wow_test", build)
        // `seconds` pass before each piece of `piece` bytes.
        func slice(piece: Int, seconds: @escaping (Int) -> UInt64) throws -> (slice: Data?, problem: String?, took: UInt64, tries: Int) {
            let start = Self.clock, whole = Self.launcherFetch(cdn.fetch), asked = Asked()
            var pieces = 0
            let out = FileManager.default.temporaryDirectory.appending(path: "sp-cdn-crawl-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: out) }
            let stream = Self.launcherStream(whole, piece: piece, asked: asked)
            let servers = [URL(string: "https://cdn.test/tpr/wow")!]
            var problem: NSString?
            let ok = sp_cdn_slice(servers, build.buildConfig, build.cdnConfig, Self.exePath, "us", whole, { url, range, take, why in
                stream(url, range, { bytes, n in
                    BlizzardCDNTests.clock += seconds(pieces)
                    pieces += 1
                    return take(bytes, n)
                }, why)
            }, out.path, nil, &problem)
            return (ok ? try Data(contentsOf: out) : nil, problem as String?, Self.clock - start, asked.ranges.count)
        }
        let trickle = try slice(piece: 1) { _ in 10 }  // a chunk is hundreds of pieces
        XCTAssertNil(trickle.slice)
        XCTAssertEqual(trickle.tries, 3)  // 10 minutes each
        XCTAssertLessThan(trickle.took, 1830)
        let slow = try slice(piece: 100) { _ in 10 }  // every chunk comes in time, but not all of them
        XCTAssertNil(slow.slice)
        XCTAssertTrue(slow.problem?.contains("too long") == true, slow.problem ?? "")
        XCTAssertEqual(slow.tries, 1)
        XCTAssertLessThan(slow.took, 1830)
        let away = try slice(piece: 1000) { $0 == 5 ? 100_000 : 1 }  // a day in the background
        XCTAssertEqual(away.slice, build.arm64, away.problem ?? "")
    }

    /// What the server below answers: the body's `length` is what it promises, and `hold` leaves the connection open
    /// after `body`, silent.
    struct Answer {
        var status = 206
        var length: Int
        var body: Data
        var headers = ""
        var hold = false
    }

    private let teardowns = NSLock()  // servers may be started side by side

    /// An HTTP server on 127.0.0.1, one request a connection: `answer` is given its path and range.
    private func serve(_ answer: @escaping @Sendable (String, Range<Int>?) -> Answer) throws -> URL {
        let listener = try NWListener(using: .tcp, on: .any), ready = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "sp-cdn-server")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { c in
            c.start(queue: queue)
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { request, _, _, _ in
                let text = String(decoding: request ?? Data(), as: UTF8.self)
                let path = text.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let range = text.firstMatch(of: /[Rr]ange: bytes=(\d+)-(\d+)/).map { Int($0.1)!..<(Int($0.2)! + 1) }
                let a = answer(path, range)
                let head = "HTTP/1.1 \(a.status) X\r\nContent-Length: \(a.length)\r\n\(a.headers)Connection: close\r\n\r\n"
                if a.hold { c.send(content: Data(head.utf8) + a.body, completion: .idempotent); return }
                c.send(content: Data(head.utf8) + a.body, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            }
        }
        listener.start(queue: queue)
        teardowns.withLock { addTeardownBlock { listener.cancel() } }
        XCTAssertEqual(ready.wait(timeout: .now() + 10), .success)
        return URL(string: "http://127.0.0.1:\(try XCTUnwrap(listener.port).rawValue)")!
    }

    /// The whole chain over the device's own requests, with the server's first answer for the slice wrong: the next
    /// one makes it right, and when every answer is wrong the file that was there stays. What the redirect leads to
    /// is checked like anything else.
    func testLauncherSessionSurvivesABadServer() throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 35, chunk: 1000)
        publish(cdn, "wow_test", build)
        let exe = "/tpr/wow/" + BlizzardCDN.path("data", build.exeKey)
        typealias Fault = @Sendable (Data, Range<Int>) -> Answer  // the file, and the range asked for
        let faults: [(String, always: Bool, Fault)] = [
            ("200, the whole file", false, { d, _ in Answer(status: 200, length: d.count, body: d) }),
            ("416", true, { _, _ in Answer(status: 416, length: 0, body: Data()) }),
            ("206, another range", true, { d, r in Answer(length: r.count, body: d.prefix(r.count)) }),
            ("a length too short", false, { d, r in Answer(length: r.count / 2, body: d[r]) }),
            ("a length too long", false, { d, r in Answer(length: r.count * 2, body: d[r]) }),
            ("gzip that isn't", false, { d, r in Answer(length: r.count, body: d[r], headers: "Content-Encoding: gzip\r\n") }),
            ("a compressed body, not said", false, { d, r in
                let z = try! (Data(d[r]) as NSData).compressed(using: .zlib) as Data
                return Answer(length: z.count, body: z)
            }),
            ("a stall at the start", false, { d, r in Answer(length: r.count, body: Data(), hold: true) }),
            ("a stall halfway", false, { d, r in Answer(length: r.count, body: d[r].prefix(r.count / 2), hold: true) }),
            ("a redirect to the file", true, { _, _ in Answer(status: 302, length: 0, body: Data(), headers: "Location: /moved\r\n") }),
            ("a redirect to a page", false, { _, _ in Answer(status: 302, length: 0, body: Data(), headers: "Location: /page\r\n") }),
        ]
        // At once: each has a server and a file of its own, and most of it is the client waiting to try again.
        let all = faults.flatMap { f in (f.always ? [false, true] : [false]).map { (name: f.0, every: $0, fault: f.2) } }
        try sideBySide(all) { name, every, fault in
            let asked = Counter()
            let base = try self.serve { path, range in
                if path == "/page" { return Answer(status: 200, length: 5, body: Data("hello".utf8)) }
                let path = path == "/moved" ? exe : path, moved = path != exe
                guard let d = cdn["cdn.test" + path] else { return Answer(status: 404, length: 0, body: Data()) }
                guard let range = range?.clamped(to: 0..<d.count) else { return Answer(status: 200, length: d.count, body: d) }
                if !moved, range.count > 20_000 || asked.requests > 0, range.upperBound == d.count {
                    asked.add(range.count)
                    if every && !name.contains("redirect") || asked.requests == 1 { return fault(d, range) }
                }
                return Answer(length: range.count, body: d[range])
            }
            let out = FileManager.default.temporaryDirectory.appending(path: "sp-cdn-bad-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: out) }
            let before = Data("the slice before".utf8)
            try before.write(to: out)
            var problem: NSString?
            let ok = sp_cdn_slice([base.appending(path: "tpr/wow")], build.buildConfig, build.cdnConfig, Self.exePath, "us",
                                  sp_cdn_session(nil, 1, nil), sp_cdn_stream(1, nil), out.path, nil, &problem)
            let fails = every && !name.contains("redirect")
            XCTAssertEqual(ok, !fails, "\(name): \(problem ?? "")")
            XCTAssertEqual(try Data(contentsOf: out), fails ? before : build.arm64, name)
            XCTAssertGreaterThan(asked.requests, 0, name)
        }
    }

    /// The device's own stream (URLSession): the body in order, a drop after what arrived, nothing of a body
    /// that isn't the range asked for, and a progress that never goes back.
    func testLauncherSessionStreams() throws {
        let body = filler(300_000, seed: 60)
        let base = try serve { path, _ in
            switch path {
            case "/whole": Answer(length: body.count, body: body)
            case "/dropped": Answer(length: body.count, body: body.prefix(100_000))
            case "/unranged": Answer(status: 200, length: body.count, body: body)
            default: Answer(status: 404, length: 0, body: Data())
            }
        }
        var progress: [UInt64] = [], fetched: [UInt64] = []
        let stream = sp_cdn_stream(5) { progress.append($0) }, range = NSRange(location: 0, length: body.count)
        func run(_ path: String, stopAfter: Int = .max) -> (ok: Bool, got: Data, problem: String?) {
            var got = Data(), problem: NSString?
            let ok = stream(base.appending(path: path), range, { bytes, n in
                got.append(bytes, count: n)
                return got.count < stopAfter
            }, &problem)
            return (ok, got, problem as String?)
        }
        let whole = run("whole")
        XCTAssertTrue(whole.ok, whole.problem ?? "")
        XCTAssertEqual(whole.got, body)
        let dropped = run("dropped")
        XCTAssertFalse(dropped.ok)
        XCTAssertTrue(dropped.problem?.contains(NSURLErrorDomain) == true, dropped.problem ?? "")
        XCTAssertEqual(dropped.got, body.prefix(dropped.got.count))
        let unranged = run("unranged")
        XCTAssertEqual(unranged.problem, "HTTP 200")
        XCTAssertTrue(unranged.got.isEmpty)
        XCTAssertEqual(run("missing").problem, SPCDNNotFound)
        let stopped = run("whole", stopAfter: 1)
        XCTAssertFalse(stopped.ok)
        XCTAssertLessThan(stopped.got.count, body.count + 1)
        var problem: NSString?
        XCTAssertGreaterThanOrEqual(progress.last ?? 0, UInt64(body.count))
        XCTAssertEqual(progress, progress.sorted())
        // The fetch, off the main thread's pump: a drop's bytes stay in its progress too.
        let fetch = sp_cdn_session(nil, 5) { fetched.append($0) }
        XCTAssertNil(fetch(base.appending(path: "dropped"), range, &problem))
        XCTAssertEqual(fetch(base.appending(path: "whole"), range, &problem), body)
        XCTAssertGreaterThanOrEqual(fetched.last ?? 0, UInt64(body.count))
        XCTAssertEqual(fetched, fetched.sorted())
    }

    func testLauncherPortSaysWhenTheClientIsGone() throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 24)
        publish(cdn, "wow_test", build)
        cdn["cdn.test/tpr/wow/" + BlizzardCDN.path("data", build.exeKey)] = nil
        let port = try launcherSlice(cdn, "wow_test", build)
        XCTAssertNil(port.slice)
        XCTAssertTrue(port.problem?.contains("doesn't have the client") == true, port.problem ?? "")
    }

    /// An update on the device writes the configs of the new build's row as the companion does
    /// (GameFiles.build, from configData): the same bytes at config/ab/cd/<key>, fetched only when the file
    /// there isn't that config, and refused when the CDN's bytes don't match the key.
    func testLauncherPortStoresConfigsAsTheCompanion() async throws {
        let cdn = FakeCDN()
        let build = addBuild(cdn, seed: 25)
        publish(cdn, "wow_test", build)
        let companion = try await client(cdn).connected(product: "wow_test", region: "us")
        let cdns = String(decoding: try XCTUnwrap(cdn["service.test/wow_test/cdns"]), as: UTF8.self)
        let servers = sp_cdn_servers(try XCTUnwrap(sp_table_row(cdns, "Name", "us")))
        let data = FileManager.default.temporaryDirectory.appending(path: "sp-cdn-configs-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: data) }
        let fetch = Self.launcherFetch(cdn.fetch)
        for key in [build.buildConfig, build.cdnConfig] {
            var fetched: UInt64 = 0
            var problem: NSString?
            XCTAssertTrue(sp_cdn_store_config(servers, key, fetch, data.path, &fetched, &problem), problem as String? ?? "")
            let written = try Data(contentsOf: data.appending(path: "config/\(key.prefix(2))/\(key.dropFirst(2).prefix(2))/\(key)"))
            let expected = try await companion.configData(key)
            XCTAssertEqual(written, expected)
            XCTAssertEqual(fetched, UInt64(expected.count))
            // Already there: nothing fetched.
            cdn.reset()
            XCTAssertTrue(sp_cdn_store_config(servers, key, fetch, data.path, &fetched, &problem))
            XCTAssertEqual(fetched, 0)
            XCTAssertEqual(cdn.bytes(""), 0)
        }
        // A file there that isn't the config is replaced.
        let path = data.appending(path: "config/\(build.buildConfig.prefix(2))/\(build.buildConfig.dropFirst(2).prefix(2))/\(build.buildConfig)")
        try Data("not it".utf8).write(to: path)
        var fetched: UInt64 = 0
        var problem: NSString?
        XCTAssertTrue(sp_cdn_store_config(servers, build.buildConfig, fetch, data.path, &fetched, &problem))
        XCTAssertGreaterThan(fetched, 0)
        // The CDN's bytes that don't match the key aren't written.
        let bad = String(repeating: "d4", count: 16)
        cdn["cdn.test/tpr/wow/" + BlizzardCDN.path("config", bad)] = Data("something else".utf8)
        XCTAssertFalse(sp_cdn_store_config(servers, bad, fetch, data.path, &fetched, &problem))
        XCTAssertTrue(problem?.contains("doesn't match") == true, problem as String? ?? "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: data.appending(path: "config/d4/d4/\(bad)").path))
    }

    /// The .build.info an update on the device writes is the one the companion writes for that build
    /// (BlizzardCDN.buildInfoLine under GameStore.buildInfoText; GameStore.deviceBuildInfo with the device's
    /// other rows), its Tags kept from the device's row.
    func testLauncherPortWritesTheCompanionsBuildInfo() throws {
        func version(_ n: String, ring: String = "") -> BlizzardCDN.Version {
            BlizzardCDN.Version(region: "us", buildConfig: String(repeating: n, count: 32), cdnConfig: String(repeating: "c", count: 32),
                                keyRing: ring, buildID: "1", versionsName: "1.15.9.\(n == "a" ? "69722" : "70003")", productConfig: "")
        }
        let cdns = BlizzardCDN.CDNs(path: "tpr/wow", hosts: "h1.example h2.example", servers: "http://h1.example/?x=1 https://h2.example/?x=2")
        let tags = "OSX arm64 EU? enGB speech?:OSX arm64 EU? enGB text?"
        let old = BlizzardCDN.buildInfoLine(product: "wow_classic_era", version: version("a"), cdns: cdns, tags: tags)
        let new = version("b")
        let expected = GameStore.buildInfoText([BlizzardCDN.buildInfoLine(product: "wow_classic_era", version: new, cdns: cdns, tags: tags)])
        // The service's rows, as the launcher has them.
        let versionRow = ["Region": "us", "BuildConfig": new.buildConfig, "CDNConfig": new.cdnConfig, "KeyRing": new.keyRing,
                          "BuildId": "1", "VersionsName": new.versionsName, "ProductConfig": ""]
        let cdnsRow = ["Name": "us", "Path": cdns.path, "Hosts": cdns.hosts, "Servers": cdns.servers, "ConfigPath": "tpr/configs/data"]
        func device(_ existing: String?) -> String {
            sp_build_info_with(existing, "wow_classic_era", "us", nil, versionRow, cdnsRow)
        }
        XCTAssertEqual(device(GameStore.buildInfoText([old])), expected)
        // Another product's row stays where it was; the result is the companion's for both builds.
        let retail = BlizzardCDN.buildInfoLine(product: "wow", version: version("e", ring: String(repeating: "f", count: 32)),
                                               cdns: cdns, tags: tags)
        let both = GameStore.buildInfoText([retail, old])
        let mac = GameStore.buildInfoText([retail, BlizzardCDN.buildInfoLine(product: "wow_classic_era", version: new, cdns: cdns, tags: tags)])
        XCTAssertEqual(device(both), mac)
        XCTAssertEqual(device(both), GameStore.deviceBuildInfo(mac: mac, device: both).text)
        // No .build.info, or no row for the product: a row at the end, with the default Tags.
        let defaultTags = "OSX x86_64 US? acct-USA? geoip-US? enUS speech?:OSX x86_64 US? acct-USA? geoip-US? enUS text?"
        let fresh = GameStore.buildInfoText([BlizzardCDN.buildInfoLine(product: "wow_classic_era", version: new, cdns: cdns, tags: defaultTags)])
        XCTAssertEqual(device(nil), fresh)
        XCTAssertEqual(device(GameStore.buildInfoText([retail])),
                       GameStore.buildInfoText([retail, BlizzardCDN.buildInfoLine(product: "wow_classic_era", version: new, cdns: cdns,
                                                                                    tags: defaultTags)]))
        // A device file in another column order is laid out in Battle.net's, by name.
        let table = try XCTUnwrap(GameStore.BuildInfo(both))
        let columns = GameStore.buildInfoColumns.reversed()
        let reordered = ([columns.map { "\($0.name)!\($0.type)" }.joined(separator: "|")]
                         + table.lines.map { l in columns.map { table.row(l)[$0.name] ?? "" }.joined(separator: "|") })
            .map { $0 + "\n" }.joined()
        XCTAssertEqual(device(reordered), mac)
    }

    /// The row an image made on the device keeps beside it (update's sp_build_info_with with no existing
    /// rows) goes into the game data's .build.info on any launch whose row isn't the image's build: what
    /// the update itself would have written, with the device's Tags and other products' rows kept (#36: a
    /// launch that stopped before the client loaded, or game data emptied under the image).
    func testLauncherPortWritesAnImagesKeptRow() throws {
        func version(_ n: String) -> BlizzardCDN.Version {
            BlizzardCDN.Version(region: "us", buildConfig: String(repeating: n, count: 32), cdnConfig: String(repeating: "c", count: 32),
                                keyRing: "", buildID: "1", versionsName: "1.15.9.\(n == "a" ? "69722" : "70003")", productConfig: "")
        }
        let cdns = BlizzardCDN.CDNs(path: "tpr/wow", hosts: "h1.example", servers: "http://h1.example/?x=1")
        let cdnsRow = ["Name": "us", "Path": cdns.path, "Hosts": cdns.hosts, "Servers": cdns.servers]
        let new = version("b")
        let versionRow = ["Region": "us", "BuildConfig": new.buildConfig, "CDNConfig": new.cdnConfig, "KeyRing": new.keyRing,
                          "VersionsName": new.versionsName]
        let kept = sp_build_info_with(nil, "wow_classic_era", "us", nil, versionRow, cdnsRow)
        let stamp = "Product!STRING:0|Branch!STRING:0|Build Key!HEX:16|Version!STRING:0\n"
            + "wow_classic_era|us|\(new.buildConfig)|\(new.versionsName)\n"
        func heal(_ existing: String?, kept: String? = kept, stamp: String = stamp) -> (String?, String?) {
            var why: NSString?
            let text = sp_build_info_for_image(existing, "wow_classic_era", kept, stamp, nil, &why)
            return (text, why as String?)
        }
        // No .build.info at all (an install into an empty container): the row the update would have written.
        XCTAssertEqual(heal(nil).0, sp_build_info_with(nil, "wow_classic_era", "us", nil, versionRow, cdnsRow))
        XCTAssertNil(heal(nil).1)
        // Another build's row, another product beside it, and the device's own Tags: as the update writes it.
        let tags = "OSX arm64 EU? enGB speech?:OSX arm64 EU? enGB text?"
        let retail = BlizzardCDN.buildInfoLine(product: "wow", version: version("e"), cdns: cdns, tags: tags)
        let old = GameStore.buildInfoText([retail, BlizzardCDN.buildInfoLine(product: "wow_classic_era", version: version("a"),
                                                                             cdns: cdns, tags: tags)])
        XCTAssertEqual(heal(old).0, sp_build_info_with(old, "wow_classic_era", "us", nil, versionRow, cdnsRow))
        // Already the image's build: nothing to write, nothing to say.
        let current = try XCTUnwrap(heal(old).0)
        XCTAssertNil(heal(current).0)
        XCTAssertNil(heal(current).1)
        // Nothing kept, or another build's row kept: nothing written, and the log says why.
        XCTAssertNil(heal(nil, kept: nil).0)
        XCTAssertNotNil(heal(nil, kept: nil).1)
        let other = sp_build_info_with(nil, "wow_classic_era", "us", nil, ["BuildConfig": version("a").buildConfig, "CDNConfig": "c"], cdnsRow)
        XCTAssertNil(heal(nil, kept: other).0)
        XCTAssertNotNil(heal(nil, kept: other).1)
    }

    func testLauncherPortComparesVersionsAsTheCompanion() {
        let pairs = [("1.15.9.70003", "1.15.9.69722"), ("1.15.9.69722", "1.15.9.70003"), ("1.15.9", "1.15.9.0"), ("1.15.10.1", "1.15.9.9"),
                     ("12.0.1.1", "1.15.9.70003"), ("1.15.9.70003", "1.15.9.70003"), ("1.15.x", "1.15.9"), ("", "1.0"), ("2", "1.9")]
        for (a, b) in pairs {
            XCTAssertEqual(sp_version_newer(a, b), GameStore.isVersion(a, newerThan: b), "\(a) vs \(b)")
        }
    }

    /// Opt-in, local only (reads an installed client, fetches from Blizzard's CDN): the arm64
    /// slice of the installed build from the CDN must equal `lipo -thin arm64` of the installed
    /// executable. Uses the install's build (the CDN's current one once Battle.net has updated it), and
    /// says whether it's current. Run the tests with TEST_RUNNER_SP_COMPARE_CDN=1 (SP_INSTALL as for
    /// build.sh; TEST_RUNNER_SP_COMPARE_FLAVOR=retail or anniversary for another game than Classic Era,
    /// Retail being the one whose encoding pages are read in part). Nothing it fetches is kept: its cache
    /// is in $TMPDIR and deleted.
    func testSliceMatchesTheInstalledClient() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SP_COMPARE_CDN"] == "1" else { throw XCTSkip("set SP_COMPARE_CDN=1 to compare with the installed client") }
        let install = URL(fileURLWithPath: env["SP_INSTALL"] ?? "/Applications/World of Warcraft")
        let flavor = try XCTUnwrap(Flavor(rawValue: env["SP_COMPARE_FLAVOR"] ?? "classic_era"))
        let row = try XCTUnwrap(try GameStore.buildInfo(install)[flavor.product])
        let buildKey = try XCTUnwrap(row["Build Key"]), cdnKey = try XCTUnwrap(row["CDN Key"])
        let region = try XCTUnwrap(row["Branch"]).lowercased()

        let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-cdn-compare-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let counted = Counter()
        let cdn = BlizzardCDN(cache: scratch.appending(path: "cdn"), fetch: { url, range in
            let data = try await BlizzardCDN.session(url, range)
            counted.add(data.count)
            return data
        })
        let current = try await cdn.version(product: flavor.product, region: region)
        print("cdn compare: installed \(row["Version"] ?? "?"), current \(current.versionsName)"
              + (current.buildConfig == buildKey ? "" : " (the install isn't the current build)"))
        let start = Date()
        let connected = try await cdn.connected(product: flavor.product, region: region)
        let slice = try await connected.slice(product: flavor.product, region: region, buildConfig: buildKey,
                                              cdnConfig: cdnKey, executable: flavor.clientPath).slice
        print("cdn compare: \(counted.bytes) bytes in \(counted.requests) requests, \(String(format: "%.1f", Date().timeIntervalSince(start))) s")

        let thinned = scratch.appending(path: "thin")
        try await Shell.run(ClientAssembly.xcrun, ["lipo", "-thin", "arm64", flavor.clientExecutable(in: install).path,
                                                   "-output", thinned.path])
        let ours = try Data(contentsOf: slice), lipo = try Data(contentsOf: thinned)
        XCTAssertEqual(ours.count, lipo.count)
        XCTAssertTrue(ours == lipo, "the CDN's arm64 slice differs from lipo -thin arm64 of the installed client")

        // The launcher's port (apps/client/spcdn.m) with the device's own fetch (URLSession), on its own
        // thread as on the device: the same bytes.
        let port = scratch.appending(path: "port")
        let servers = connected.servers
        let portStart = Date()
        let problem: String? = await withCheckedContinuation { done in
            Thread {
                var problem: NSString?
                let fetch = sp_cdn_session(nil, 20, nil), stream = sp_cdn_stream(20, nil)
                let ok = sp_cdn_slice(servers, buildKey, cdnKey, flavor.clientPath, region, fetch, stream, port.path, nil, &problem)
                done.resume(returning: ok ? nil : (problem as String? ?? "failed"))
            }.start()
        }
        XCTAssertNil(problem)
        print("cdn compare: the launcher's port took \(String(format: "%.1f", Date().timeIntervalSince(portStart))) s")
        XCTAssertTrue(try Data(contentsOf: port) == lipo, "the launcher's arm64 slice differs from lipo -thin arm64 of the installed client")
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var bytes = 0, requests = 0
        func add(_ n: Int) { lock.withLock { bytes += n; requests += 1 } }
    }
}

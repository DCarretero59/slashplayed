import CryptoKit
import XCTest
import zlib

/// The launcher's addon manager (apps/client/spaddons.m) against zips, catalogs, and GitHub releases made
/// here, served from memory. No addon's real files are read.
final class AddonsTests: XCTestCase {
    var root: URL!
    var game: URL { root.appending(path: "Documents/_retail_") }
    var addons: URL { game.appending(path: "Interface/AddOns") }
    var record: URL { root.appending(path: "Library/spaddons-retail.json") }
    var staging: URL { root.appending(path: "Library/spaddons-staging") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "sp-addons-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: addons, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // ---- making zips

    /// A zip of stored entries, each name as given (unsafe ones included), with Unix modes when given.
    static func zip(_ entries: [(String, Data, mode: UInt32?)]) -> Data {
        /// Little-endian fields, each (value, bytes).
        func le(_ fields: [(Int, Int)]) -> Data {
            var d = Data()
            for (v, n) in fields { d += (0..<n).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
            return d
        }
        var out = Data(), central = Data()
        for (name, data, mode) in entries {
            let crc = data.withUnsafeBytes { Int(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) }
            let offset = out.count, n = Data(name.utf8)
            out += le([(0x04034b50, 4), (20, 2), (0, 2), (0, 2), (0, 4), (crc, 4), (data.count, 4), (data.count, 4), (n.count, 2), (0, 2)])
            out += n + data
            let made = mode == nil ? 20 : 0x0314  // version 2.0 made by Unix (3), so the mode counts
            central += le([(0x02014b50, 4), (made, 2), (20, 2), (0, 2), (0, 2), (0, 4), (crc, 4), (data.count, 4), (data.count, 4),
                           (n.count, 2), (0, 2), (0, 2), (0, 2), (0, 2), (Int(mode ?? 0) << 16, 4), (offset, 4)])
            central += n
        }
        let cdOffset = out.count
        out += central
        out += le([(0x06054b50, 4), (0, 2), (0, 2), (entries.count, 2), (entries.count, 2), (central.count, 4), (cdOffset, 4), (0, 2)])
        return out
    }

    static func zip(_ files: [String: String]) -> Data {
        zip(files.sorted { $0.key < $1.key }.map { ($0.key, Data($0.value.utf8), mode: nil) })
    }

    /// A deflated zip, as /usr/bin/zip makes it, of `files` laid out in a scratch folder.
    func deflated(_ files: [String: String]) throws -> Data {
        let dir = root.appending(path: "zip-\(UUID().uuidString)")
        for (name, text) in files {
            let url = dir.appending(path: name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let out = root.appending(path: "\(UUID().uuidString).zip")
        let r = try TestShell.run("/usr/bin/zip", ["-r", "-X", "-9", out.path, "."], in: dir)
        XCTAssertEqual(r.status, 0)
        try FileManager.default.removeItem(at: dir)
        return try Data(contentsOf: out)
    }

    static func toc(_ title: String, version: String, interface: String = "120105", extra: String = "") -> String {
        "## Interface: \(interface)\n## Title: |cff00ff00\(title)|r\n## Version: \(version)\n\(extra)\nmain.lua\n"
    }

    static func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

    // ---- serving them

    /// URLs to bytes, as the launcher's SPFetch: a missing one is a 404.
    final class Server: @unchecked Sendable {
        var files: [String: Data] = [:]
        var fetched: [String] = []
        var fetch: SPFetch {
            { [self] url, _, problem in
                fetched.append(url.absoluteString)
                if let d = files[url.absoluteString] { return d }
                problem.pointee = SPCDNNotFound as NSString
                return nil
            }
        }
    }

    func catalog(_ addons: [[String: Any]]) -> NSDictionary {
        let json = try! JSONSerialization.data(withJSONObject: ["schema": 1, "flavors": ["retail": [120000, 129999], "classic": [50500, 50599]],
                                                                 "addons": addons])
        var problem: NSString?
        return sp_addons_catalog(json, &problem)! as NSDictionary
    }

    func entry(_ id: String, _ version: String, _ zip: Data, folders: [String], requires: [String] = [], url: String? = nil,
               sha: String? = nil, flavors: [String] = ["retail"]) -> [String: Any] {
        ["id": id, "name": id.capitalized, "version": version,
         "recipe": ["type": "github-release", "repo": "example/\(id)"],
         "files": [["name": "\(id)-\(version).zip", "url": url ?? "https://example.com/\(id)-\(version).zip", "size": zip.count,
                    "sha256": sha ?? Self.sha(zip), "flavors": flavors, "interfaces": [120105],
                    "folders": folders.map { ["name": $0, "path": "\($0)/"] }, "requires": requires]]]
    }

    func install(_ e: [AnyHashable: Any], _ catalog: NSDictionary?, _ server: Server) -> (String?, String?) {
        var problem: NSString?
        let line = sp_addons_install(e, "retail", catalog as? [AnyHashable: Any], game.path, record.path, staging.path, server.fetch, &problem)
        return (line, problem as String?)
    }

    func list(_ catalog: NSDictionary?) -> [[String: Any]] {
        sp_addons_list(game.path, record.path, catalog as? [AnyHashable: Any], "retail") as! [[String: Any]]
    }

    func text(_ path: String) -> String? { try? String(contentsOf: addons.appending(path: path), encoding: .utf8) }

    func put(_ path: String, _ text: String) throws {
        let url = addons.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    // ---- the tests

    /// A zip from a third party can't put anything outside the folder it names: every unsafe entry refuses the
    /// whole zip, and nothing is written.
    func testUnsafeZipsAreRefused() throws {
        let good = ("Evil/Evil.toc", Data(Self.toc("Evil", version: "1").utf8), mode: UInt32?.none)
        let cases: [(String, (String, Data, mode: UInt32?))] = [
            ("parent", ("Evil/../../escape.lua", Data("x".utf8), nil)),
            ("absolute", ("/tmp/escape.lua", Data("x".utf8), nil)),
            ("backslash", ("Evil\\..\\escape.lua", Data("x".utf8), nil)),
            ("dot", ("Evil/./x.lua", Data("x".utf8), nil)),
            ("symlink", ("Evil/link", Data("/etc".utf8), 0o120777)),
        ]
        for (label, bad) in cases {
            let z = Self.zip([good, bad])
            var problem: NSString?
            XCTAssertNil(sp_zip_addon_folders(z, nil, nil, &problem), label)
            XCTAssertNotNil(problem, label)
            problem = nil
            let into = root.appending(path: "unpack-\(label)")
            XCTAssertFalse(sp_zip_unpack(z, [["name": "Evil", "path": "Evil/"]], into.path, &problem), label)
            XCTAssertFalse(FileManager.default.fileExists(atPath: into.appending(path: "Evil/link").path), label)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "escape.lua").path))
        // Slashplayed's own folders, and names WoW wouldn't load, can't be installed over even from a good zip.
        for name in ["SPMovie", "spkeyboard", "..", "A/B"] {
            var problem: NSString?
            XCTAssertFalse(sp_zip_unpack(Self.zip(["\(name)/x.lua": "x"]), [["name": name, "path": "\(name)/"]],
                                         root.appending(path: "u").path, &problem), name)
        }
        // A flipped byte fails the entry's CRC.
        var damaged = Self.zip(["Evil/Evil.toc": Self.toc("Evil", version: "1")])
        damaged[50] ^= 0xff  // in the TOC's bytes, past the local header and name
        var problem: NSString?
        XCTAssertFalse(sp_zip_unpack(damaged, [["name": "Evil", "path": "Evil/"]], root.appending(path: "d").path, &problem))
    }

    /// The folders a zip installs are its top-level folders with a TOC named after them; what it requires is the
    /// dependencies it doesn't hold. Deflated entries come out byte for byte.
    func testZipFolders() throws {
        let z = try deflated(["Grid2/Grid2.toc": Self.toc("Grid2", version: "4.1", extra: "## Dependencies: Ace3, Grid2Lib"),
                              "Grid2/Grid2_Mists.toc": Self.toc("Grid2", version: "4.1", interface: "50504"),
                              "Grid2/main.lua": String(repeating: "print('grid')\n", count: 200),
                              "Grid2Lib/Grid2Lib.toc": Self.toc("Lib", version: "1", extra: "## RequiredDeps: LibStub"),
                              "Docs/readme.txt": "not an addon", "README.md": "top-level file"])
        var interfaces: NSArray?, requires: NSArray?, problem: NSString?
        let folders = sp_zip_addon_folders(z, &interfaces, &requires, &problem) as? [[String: String]]
        XCTAssertEqual(folders, [["name": "Grid2", "path": "Grid2/"], ["name": "Grid2Lib", "path": "Grid2Lib/"]], problem as String? ?? "")
        XCTAssertEqual(interfaces as? [Int], [50504, 120105])
        XCTAssertEqual(requires as? [String], ["Ace3", "LibStub"])
        let into = root.appending(path: "unpacked")
        XCTAssertTrue(sp_zip_unpack(z, folders!, into.path, &problem), problem as String? ?? "")
        XCTAssertEqual(try String(contentsOf: into.appending(path: "Grid2/main.lua"), encoding: .utf8),
                       String(repeating: "print('grid')\n", count: 200))
        XCTAssertFalse(FileManager.default.fileExists(atPath: into.appending(path: "Docs").path))
    }

    /// Install, update, and remove a catalog addon: its folders are swapped in, a folder its new version
    /// drops is deleted, and folders no record owns (added by hand, or Slashplayed's own) are never touched.
    func testInstallUpdateRemove() throws {
        try put("SPMovie/SPMovie.lua", "ours")
        try put("MyHack/MyHack.toc", Self.toc("My Hack", version: "0.1"))
        let server = Server()
        let v1 = Self.zip(["Grid2/Grid2.toc": Self.toc("Grid2", version: "1"), "Grid2/old.lua": "v1",
                           "Grid2Options/Grid2Options.toc": Self.toc("Grid2 Options", version: "1")])
        let e1 = entry("grid2", "1.0", v1, folders: ["Grid2", "Grid2Options"])
        server.files["https://example.com/grid2-1.0.zip"] = v1
        var cat = catalog([e1])
        let offered = sp_addons_offered(cat as? [AnyHashable: Any], "retail") as! [[String: Any]]
        XCTAssertEqual(offered.map { $0["id"] as? String }, ["grid2"])
        XCTAssertTrue(sp_addons_offered(cat as? [AnyHashable: Any], "classic_era").isEmpty)

        var (line, problem) = install(offered[0], cat, server)
        XCTAssertEqual(line, "installed grid2 1.0 (Grid2 Grid2Options, \(v1.count) bytes)", problem ?? "")
        XCTAssertEqual(text("Grid2/old.lua"), "v1")
        var rows = list(cat)
        XCTAssertEqual(rows.map { $0["id"] as? String }, ["grid2", "folder:MyHack"])
        XCTAssertEqual(rows[0]["source"] as? String, "catalog")
        XCTAssertNil(rows[0]["update"])
        XCTAssertEqual(rows[1]["name"] as? String, "My Hack")  // its TOC's title, color codes gone

        // A new version that drops Grid2Options and adds Grid2Raid, deflated this time.
        let v2 = try deflated(["Grid2/Grid2.toc": Self.toc("Grid2", version: "2"), "Grid2/new.lua": "v2",
                               "Grid2Raid/Grid2Raid.toc": Self.toc("Grid2 Raid", version: "2")])
        server.files["https://example.com/grid2-2.0.zip"] = v2
        cat = catalog([entry("grid2", "2.0", v2, folders: ["Grid2", "Grid2Raid"])])
        rows = list(cat)
        XCTAssertEqual(rows[0]["update"] as? Bool, true)
        XCTAssertEqual(rows[0]["latest"] as? String, "2.0")
        (line, problem) = install((sp_addons_offered(cat as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat, server)
        XCTAssertEqual(line, "updated grid2 1.0 to 2.0 (Grid2 Grid2Raid, \(v2.count) bytes); deleted Grid2Options", problem ?? "")
        XCTAssertNil(text("Grid2/old.lua"))  // the folder was replaced, not merged
        XCTAssertEqual(text("Grid2/new.lua"), "v2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: addons.appending(path: "Grid2Options").path))
        rows = list(cat)
        XCTAssertNil(rows[0]["update"])
        XCTAssertEqual(rows[0]["previous"] as? String, "1.0")
        XCTAssertNotNil(rows[0]["updated"])

        // A download that isn't the catalog's file changes nothing.
        let v3 = Self.zip(["Grid2/Grid2.toc": Self.toc("Grid2", version: "3")])
        server.files["https://example.com/grid2-3.0.zip"] = v3
        cat = catalog([entry("grid2", "3.0", v3, folders: ["Grid2"], sha: String(repeating: "0", count: 64))])
        (line, problem) = install((sp_addons_offered(cat as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat, server)
        XCTAssertNil(line)
        XCTAssertEqual(problem, "Grid2’s download isn’t the file the catalog lists, so it wasn’t installed.")
        XCTAssertEqual(text("Grid2/new.lua"), "v2")

        var why: NSString?
        XCTAssertEqual(sp_addons_remove("grid2", game.path, record.path, staging.path, &why), "removed grid2 (Grid2 Grid2Raid)")
        XCTAssertNil(sp_addons_remove("folder:MyHack", game.path, record.path, staging.path, &why))
        let left = try FileManager.default.contentsOfDirectory(atPath: addons.path).sorted()
        XCTAssertEqual(left, ["MyHack", "SPMovie"])
        XCTAssertEqual(text("SPMovie/SPMovie.lua"), "ours")
        // Nothing stays behind in staging.
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [], [])
    }

    /// Once a game is picked (sp_addons_hold), an update downloads nothing, one whose download was under way
    /// isn't unpacked, and either way the game's folder and record stay as they were, so it's offered again.
    func testHeldUpdateIsOfferedAgain() throws {
        defer { sp_addons_unhold() }
        let server = Server()
        let v1 = Self.zip(["Grid2/Grid2.toc": Self.toc("Grid2", version: "1")])
        let v2 = Self.zip(["Grid2/Grid2.toc": Self.toc("Grid2", version: "2")])
        server.files["https://example.com/grid2-1.0.zip"] = v1
        server.files["https://example.com/grid2-2.0.zip"] = v2
        let old = catalog([entry("grid2", "1.0", v1, folders: ["Grid2"])]), new = catalog([entry("grid2", "2.0", v2, folders: ["Grid2"])])
        let update = (sp_addons_offered(new as? [AnyHashable: Any], "retail") as! [[String: Any]])[0]
        XCTAssertNotNil(install((sp_addons_offered(old as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], old, server).0)
        let toc = text("Grid2/Grid2.toc"), recorded = try Data(contentsOf: record)
        func unchanged(_ label: String) {
            XCTAssertEqual(text("Grid2/Grid2.toc"), toc, label)
            XCTAssertEqual(try? Data(contentsOf: record), recorded, label)
            XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [], [], label)
            XCTAssertEqual(list(new)[0]["update"] as? Bool, true, label)
        }

        // Picked during the download: what came isn't unpacked.
        var problem: NSString?
        let during: SPFetch = { url, range, why in sp_addons_hold(); return server.fetch(url, range, why) }
        XCTAssertNil(sp_addons_install(update, "retail", new as? [AnyHashable: Any], game.path, record.path, staging.path, during, &problem))
        XCTAssertEqual(problem, "Grid2 wasn’t installed: a game started.")
        unchanged("during")

        // Picked before it: nothing is fetched.
        server.fetched = []
        XCTAssertEqual(install(update, new, server).1, "Grid2 wasn’t installed: a game started.")
        XCTAssertEqual(server.fetched, [])
        unchanged("before")

        sp_addons_unhold()
        XCTAssertNotNil(install(update, new, server).0)
        XCTAssertNil(list(new)[0]["update"])
    }

    /// Each file's bytes are let go once it's written: a big addon's whole unpacked size never sits in memory.
    /// And what's wrong with a damaged file is still there to read once its memory is gone.
    func testUnpackingLetsGoOfEachFile() throws {
        let file = String(repeating: "local x = 1\n", count: 350_000)  // 4 MB
        let z = try deflated(Dictionary(uniqueKeysWithValues: (0..<32).map { ("Big/f\($0).lua", file) }))
        func footprint() -> Int {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let r = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
            }
            XCTAssertEqual(r, KERN_SUCCESS)
            return Int(info.phys_footprint) >> 20
        }
        autoreleasepool {
            var problem: NSString?
            let before = footprint()
            XCTAssertTrue(sp_zip_unpack(z, [["name": "Big", "path": "Big/"]], root.appending(path: "big").path, &problem), "\(problem ?? "")")
            XCTAssertLessThan(footprint() - before, 64, "MB still held after unpacking 128 MB")
        }
        XCTAssertEqual(try String(contentsOf: root.appending(path: "big/Big/f31.lua"), encoding: .utf8), file)

        var damaged = Self.zip([("Big/a.lua", Data("good".utf8), mode: nil), ("Big/b.lua", Data("damaged".utf8), mode: nil)])
        damaged[damaged.range(of: Data("damaged".utf8))!.lowerBound] = 0
        var problem: NSString?
        XCTAssertFalse(sp_zip_unpack(damaged, [["name": "Big", "path": "Big/"]], root.appending(path: "bad").path, &problem))
        XCTAssertEqual(problem, "the zip is damaged at Big/b.lua")
    }

    /// Folders added by hand that a catalog addon installs are listed as it, with an update when their TOC's
    /// version isn't the catalog's; other folders are each their own, with prefixed ones under them.
    func testHandAddedFolders() throws {
        try put("Grid2/Grid2.toc", Self.toc("Grid2", version: "1.0"))
        try put("Details/Details.toc", Self.toc("Details! Damage Meter", version: "@project-version@", extra: "## Dependencies: LibDFramework"))
        try put("Details_Compare/Details_Compare.toc", Self.toc("Details Compare", version: "1"))
        try put("SPHover/SPHover.toc", Self.toc("SPHover", version: "1"))
        let z = Self.zip(["Grid2/Grid2.toc": Self.toc("Grid2", version: "2.0")])
        let cat = catalog([entry("grid2", "2.0", z, folders: ["Grid2", "Grid2Options"])])
        let rows = list(cat)
        XCTAssertEqual(rows.map { $0["id"] as? String }, ["folder:Details", "hand:grid2"])
        XCTAssertEqual(rows[0]["name"] as? String, "Details! Damage Meter")
        XCTAssertEqual(rows[0]["folders"] as? [String], ["Details", "Details_Compare"])
        XCTAssertEqual(rows[0]["version"] as? String, "")
        XCTAssertEqual(rows[0]["needs"] as? [String], ["LibDFramework"])
        XCTAssertEqual(rows[1]["source"] as? String, "hand")
        XCTAssertEqual(rows[1]["catalog"] as? String, "grid2")
        XCTAssertEqual(rows[1]["version"] as? String, "1.0")
        XCTAssertEqual(rows[1]["update"] as? Bool, true)
    }

    /// A GitHub link: the catalog's entry when it has the repo; else the release.json zip for the game; else
    /// the one zip, checked against the release's digest and the game's Interface range.
    func testGitHubLinks() throws {
        let server = Server()
        let cat = catalog([entry("dbm", "1", Self.zip([:]), folders: ["DBM-Core"])])
        var problem: NSString?
        var e = sp_addons_github("https://github.com/Example/DBM", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as? [String: Any]
        XCTAssertEqual(e?["id"] as? String, "dbm")
        XCTAssertEqual(server.fetched, [])
        XCTAssertNil(sp_addons_github("not a link", "retail", nil, server.fetch, &problem))
        // owner/repo and the forms of its link all name the repo.
        for link in ["Example/DBM", "github.com/Example/DBM", "https://www.github.com/Example/DBM.git", " https://github.com/Example/DBM/releases "] {
            XCTAssertEqual((sp_addons_github(link, "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as? [String: Any])?["id"] as? String,
                           "dbm", link)
        }

        // release.json picks the game's zip among several.
        let retail = Self.zip(["Kui/Kui.toc": Self.toc("Kui", version: "v9")])
        let api = "https://api.github.com/repos/kesava/kui/releases/latest"
        func asset(_ name: String, _ d: Data, digest: Bool = true) -> [String: Any] {
            ["name": name, "size": d.count, "browser_download_url": "https://dl.example/\(name)"]
                .merging(digest ? ["digest": "sha256:" + Self.sha(d)] : [:]) { a, _ in a }
        }
        let manifest = try JSONSerialization.data(withJSONObject: ["releases": [
            ["filename": "kui-classic.zip", "nolib": false, "metadata": [["flavor": "classic", "interface": 11509]]],
            ["filename": "kui-nolib.zip", "nolib": true, "metadata": [["flavor": "mainline", "interface": 120105]]],
            ["filename": "kui.zip", "nolib": false, "metadata": [["flavor": "mainline", "interface": 120105]]]]])
        server.files[api] = try JSONSerialization.data(withJSONObject: ["tag_name": "v9", "assets": [
            asset("kui-classic.zip", Data("c".utf8)), asset("kui-nolib.zip", Data("n".utf8)), asset("kui.zip", retail),
            asset("release.json", manifest)]])
        server.files["https://dl.example/release.json"] = manifest
        server.files["https://dl.example/kui.zip"] = retail
        e = sp_addons_github("kesava/kui", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as? [String: Any]
        XCTAssertEqual(e?["id"] as? String, "github:kesava/kui", problem as String? ?? "")
        XCTAssertEqual((e?["file"] as? [String: Any])?["name"] as? String, "kui.zip")
        XCTAssertNil(sp_addons_github("kesava/kui", "anniversary", nil, server.fetch, &problem))
        var (line, why) = install(e!, cat, server)
        XCTAssertEqual(line, "installed github:kesava/kui v9 (Kui, \(retail.count) bytes)", why ?? "")
        XCTAssertEqual(list(cat).first?["source"] as? String, "github")

        // One zip, no digest: its TOCs must be for the game's version (MoP Classic's is no use in Retail).
        let mists = Self.zip(["Old/Old.toc": Self.toc("Old", version: "1", interface: "50504")])
        server.files["https://api.github.com/repos/someone/old/releases/latest"] =
            try JSONSerialization.data(withJSONObject: ["tag_name": "1", "assets": [asset("old.zip", mists, digest: false)]])
        server.files["https://dl.example/old.zip"] = mists
        e = sp_addons_github("someone/old", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as? [String: Any]
        (line, why) = install(e!, cat, server)
        XCTAssertNil(line)
        XCTAssertEqual(why, "old 1 isn’t for this game’s version (its TOCs name 50504).")
        XCTAssertFalse(FileManager.default.fileExists(atPath: addons.appending(path: "Old").path))

        // The latest release, recorded for the list's update.
        server.files[api] = try JSONSerialization.data(withJSONObject: ["tag_name": "v10", "assets": [asset("kui.zip", retail)]])
        XCTAssertEqual(sp_addons_check_github(["retail": record.path], { _, _ in "https://github.com/kesava/kui/releases/tag/v10" },
                                              server.fetch, nil), "retail kesava/kui v10")
        let row = list(cat).first { $0["id"] as? String == "github:kesava/kui" }
        XCTAssertEqual(row?["update"] as? Bool, true)
        XCTAssertEqual(row?["latest"] as? String, "v10")
    }

    /// The latest release's tag from where github.com redirects, for each answer it gives, and nothing learned
    /// from (or asked of) anywhere else.
    func testLatestTagFromRedirect() {
        let start = "https://github.com/a/b/releases/latest"
        func tag(_ answers: [String: String]) -> (String?, String?, [String]) {
            var asked: [String] = [], problem: NSString?
            let t = sp_github_latest_tag("a/b", { url, why in
                asked.append(url.absoluteString)
                if let to = answers[url.absoluteString] { return to }
                why.pointee = "HTTP 429"
                return nil
            }, &problem)
            return (t, problem as String?, asked)
        }
        for (to, want) in [("https://github.com/a/b/releases/tag/v1.2", "v1.2"), ("/a/b/releases/tag/v1.2", "v1.2"),
                           ("https://github.com/a/b/releases/tag/@scope/cli@3.2.0", "@scope/cli@3.2.0"),
                           ("https://github.com/a/b/releases/tag/release%2F1.0%2Bb%20c", "release/1.0+b c")] {
            XCTAssertEqual(tag([start: to]).0, want, to)
        }
        // Renamed: the new name's own redirect, still on github.com; one that never ends is given up on.
        let renamed = tag([start: "https://github.com/c/d/releases/latest", "https://github.com/c/d/releases/latest": "https://github.com/c/d/releases/tag/2"])
        XCTAssertEqual(renamed.0, "2")
        XCTAssertEqual(renamed.2.count, 2)
        XCTAssertNil(tag([start: start]).0)
        // No release, or pre-releases only: the list of releases.
        XCTAssertEqual(tag([start: "https://github.com/a/b/releases"]).1, SPCDNNotFound)
        XCTAssertEqual(tag([:]).1, "HTTP 429")
        for to in ["https://github.com/login?return_to=https%3A%2F%2Fgithub.com%2Fa%2Fb%2Freleases%2Ftag%2Fv1", "https://evil.example/a/b/releases/tag/v1",
                   "http://github.com/a/b/releases/tag/v1", "https://github.com.evil.example/a/b/releases/latest", "https://github.com/a/b/releases/tag/",
                   "https://github.com:444/a/b/releases/tag/v1", "https://x@evil.example/a/b/releases/latest"] {
            let t = tag([start: to])
            XCTAssertNil(t.0, to)
            XCTAssertEqual(t.1, "an unexpected redirect", to)
            XCTAssertEqual(t.2, [start], to)
        }
    }

    /// Checking GitHub links: the API is asked only about a release that isn't the one known, and once for every
    /// game; when the redirect can't tell, the API is asked as before; and a refusal is passed on, asks nothing
    /// more, and leaves what's recorded alone.
    func testCheckGitHubAsksTheAPIOnlyForNews() throws {
        let classic = root.appending(path: "Library/spaddons-classic.json")
        let records = ["retail": record.path, "classic": classic.path]
        func write(_ url: URL, _ links: [(String, String, String?)]) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["addons": links.map { repo, version, latest in
                ["id": "github:\(repo.lowercased())", "repo": repo, "source": "github", "version": version, "folders": ["X"]]
                    .merging(latest.map { ["latest": $0] } ?? [:]) { a, _ in a } as [String: Any]
            }]).write(to: url)
        }
        func latest(_ url: URL) throws -> [String?] {
            let d = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: [[String: Any]]]
            return d["addons"]!.map { $0["latest"] as? String }
        }
        func api(_ repo: String) -> String { "https://api.github.com/repos/\(repo)/releases/latest" }
        let release = try JSONSerialization.data(withJSONObject: ["tag_name": "2", "assets": [["name": "x.zip", "size": 1, "browser_download_url": "https://dl.example/x.zip"]]])
        let none = try JSONSerialization.data(withJSONObject: ["tag_name": "2", "assets": []])
        let server = Server(), lock = NSLock()
        server.files = [api("o/new"): release, api("O/New"): release, api("o/odd"): release, api("o/nofile"): none]
        var answer: String?  // what the API says instead, if anything
        let fetch: SPFetch = { url, range, problem in
            lock.withLock {
                guard let answer else { return server.fetch(url, range, problem) }
                server.fetched.append(url.absoluteString)
                problem.pointee = answer as NSString
                return nil
            }
        }
        let tags = ["same": "1", "known": "2", "new": "2", "nofile": "2"]
        let redirect: SPRedirect = { url, problem in
            if let t = tags[url.pathComponents[2].lowercased()] { return "https://github.com/o/\(url.pathComponents[2])/releases/tag/\(t)" }
            problem.pointee = (url.pathComponents[2] == "offline" ? "NSURLErrorDomain -1009" : "HTTP 429") as NSString
            return nil
        }
        let links: [(String, String, String?)] = [("o/same", "1", nil), ("o/known", "1", "2"), ("o/new", "1", "1"), ("o/odd", "1", nil),
                                                  ("o/nofile", "1", "1"), ("o/offline", "1", "1")]
        try write(record, links)
        try write(classic, [("O/New", "1", nil)])
        var refused: NSString?
        let remembered = sp_github_remember(fetch)
        let line = sp_addons_check_github(records, redirect, remembered, &refused)
        XCTAssertEqual(refused as String?, "Couldn’t check GitHub for updates to o/offline.")
        XCTAssertEqual(server.fetched.sorted().map { $0.lowercased() }, [api("o/new"), api("o/nofile"), api("o/odd")], line)
        XCTAssertEqual(try latest(record), ["1", "2", "2", "2", "1", "1"])
        XCTAssertEqual(try latest(classic), ["2"])
        // The update after it, from the same answers.
        var problem: NSString?
        XCTAssertEqual(sp_addons_github("o/odd", "retail", nil, remembered, &problem)?["version"] as? String, "2")
        XCTAssertEqual(server.fetched.count, 3)

        // Refused: told to the person, the API left alone after (but for those already asked), the record unchanged.
        let headers = ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "\(Int(Date.now.timeIntervalSince1970) + 1200)"]
        func response(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: api("o/r"))!, statusCode: status, httpVersion: nil, headerFields: headers)!
        }
        let said = try XCTUnwrap(sp_github_refusal(response(403, headers)))
        XCTAssertTrue(sp_github_refused(said))
        XCTAssertTrue(said.contains("Try again after "), said)
        for r in [response(429, [:]), response(403, ["Retry-After": "60"]), response(403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1"])] {
            XCTAssertTrue(sp_github_refused(sp_github_refusal(r)))
        }
        XCTAssertNil(sp_github_refusal(response(403, ["X-RateLimit-Remaining": "12"])))  // one repository's
        XCTAssertNil(sp_github_refusal(response(500, [:])))
        try write(record, (0..<40).map { ("o/r\($0)", "1", "1") })
        let before = try Data(contentsOf: record)
        answer = said
        server.fetched = []
        _ = sp_addons_check_github(["retail": record.path], redirect, sp_github_remember(fetch), &refused)
        XCTAssertEqual(refused as String?, said)
        XCTAssertLessThanOrEqual(server.fetched.count, 6)
        XCTAssertEqual(try Data(contentsOf: record), before)
    }

    /// Every file under the game's folder (addons, and the addons' saved settings), and the record, by path.
    func everything(_ root: URL) throws -> [String: Data] {
        var out: [String: Data] = [:]
        for top in ["Documents", "Library/spaddons-retail.json"] {
            let url = root.appending(path: top)
            if let d = try? Data(contentsOf: url) { out[top] = d }
            for path in (try? FileManager.default.subpathsOfDirectory(atPath: url.path)) ?? [] {
                out["\(top)/\(path)"] = (try? Data(contentsOf: url.appending(path: path))) ?? Data("folder".utf8)
            }
        }
        return out
    }

    /// Grid2 1.0 installed next to an addon added by hand and saved settings, and the update to 2.0, which changes
    /// one folder, drops one, and adds one.
    func gridUpdate(_ server: Server) throws -> (NSDictionary, [String: Any]) {
        try put("MyHack/MyHack.toc", Self.toc("My Hack", version: "0.1"))
        let saved = game.appending(path: "WTF/Account/1/SavedVariables")
        try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: true)
        try Data("Grid2DB = {}".utf8).write(to: saved.appending(path: "Grid2.lua"))
        let v1 = Self.zip(["Grid2/Grid2.toc": Self.toc("Grid2", version: "1"), "Grid2/old.lua": "v1",
                           "Grid2Options/Grid2Options.toc": Self.toc("Options", version: "1")])
        let v2 = Self.zip(["Grid2/Grid2.toc": Self.toc("Grid2", version: "2"), "Grid2/new.lua": "v2",
                           "Grid2Raid/Grid2Raid.toc": Self.toc("Raid", version: "2")])
        server.files["https://example.com/grid2-1.0.zip"] = v1
        server.files["https://example.com/grid2-2.0.zip"] = v2
        let old = catalog([entry("grid2", "1.0", v1, folders: ["Grid2", "Grid2Options"])])
        let new = catalog([entry("grid2", "2.0", v2, folders: ["Grid2", "Grid2Raid"])])
        XCTAssertNotNil(install((sp_addons_offered(old as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], old, server).0)
        return (new, (sp_addons_offered(new as? [AnyHashable: Any], "retail") as! [[String: Any]])[0])
    }

    /// The app killed after any step of an update, and again after any step of undoing it: the next start has the
    /// old addon and its record whole, or the new ones, never a mix, and never touches anything else. Each kill
    /// is a copy of the disk as it was then, in another place, as the app's container is after an app update.
    func testKilledAtEveryStep() throws {
        let server = Server()
        let (new, update) = try gridUpdate(server)
        let old = try everything(root)
        let disks = FileManager.default.temporaryDirectory.appending(path: "sp-disks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: disks, withIntermediateDirectories: true)
        defer { sp_addons_step = nil; try? FileManager.default.removeItem(at: disks) }
        var kills: [URL] = []
        func snap(_ from: URL) {
            kills.append(disks.appending(path: "\(kills.count)"))
            XCTAssertNoThrow(try FileManager.default.copyItem(at: from, to: kills.last!))
        }
        sp_addons_step = { snap(self.root) }
        let (line, problem) = install(update, new, server)
        XCTAssertNotNil(line, problem ?? "")
        let updated = try everything(root)
        XCTAssertNotEqual(updated, old)
        XCTAssertEqual(kills.count, 6)  // noted, two folders in, one dropped, recorded, done

        func recover(_ disk: URL) -> Bool {
            var clean = ObjCBool(false)
            sp_addons_recover(disk.appending(path: "Library/spaddons-staging").path, &clean)
            return clean.boolValue
        }
        let first = kills.count
        for n in 0..<first {
            sp_addons_step = { snap(kills[n]) }
            XCTAssertTrue(recover(kills[n]))
            XCTAssertEqual(try everything(kills[n]), n == first - 1 ? updated : old, "killed after step \(n)")
        }
        sp_addons_step = nil
        XCTAssertGreaterThan(kills.count, first + 10)
        for n in first..<kills.count {
            XCTAssertTrue(recover(kills[n]))
            XCTAssertEqual(try everything(kills[n]), old, "killed while undoing, \(n)")
        }

        // A note that makes no sense is let go: it's read at every start, which it must never stop.
        for note in ["", "[]", "{}", #"{"dir": 1, "record": "x", "folders": [], "dropped": []}"#,
                     #"{"dir": "Documents", "record": "Library/x", "folders": ["../.."], "dropped": null}"#] {
            let op = staging.appending(path: "bad")
            try FileManager.default.createDirectory(at: op, withIntermediateDirectories: true)
            try Data(note.utf8).write(to: op.appending(path: ".swap.json"))
            XCTAssertTrue(recover(root), note)
            XCTAssertFalse(FileManager.default.fileExists(atPath: op.path), note)
            XCTAssertEqual(try everything(root), updated, note)
        }
    }

    /// A step that fails (a folder that won't move, a record that can't be written, no room for the note) undoes
    /// the ones before it, and the update is offered again and then works.
    func testFailedStepIsUndone() throws {
        let server = Server()
        let (new, update) = try gridUpdate(server)
        let old = try everything(root), library = root.appending(path: "Library").path
        defer { sp_addons_step = nil; chmod(library, 0o755) }
        let options = addons.appending(path: "Grid2Options").path
        func fails(_ label: String) throws {
            let (line, problem) = install(update, new, server)
            XCTAssertNil(line, label)
            XCTAssertTrue(problem?.contains("couldn’t be moved into place") == true, problem ?? label)
            chmod(library, 0o755)
            chflags(options, 0)
            XCTAssertEqual(try everything(root), old, label)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [], label)
            XCTAssertEqual(list(new).first { $0["id"] as? String == "grid2" }?["update"] as? Bool, true, label)
        }
        chflags(options, UInt32(UF_IMMUTABLE))  // the folder 2.0 drops, once its new ones are in
        try fails("folder")
        sp_addons_step = { chmod(library, 0o555) }  // staging, inside it, still takes files
        try fails("record")
        sp_addons_step = nil
        XCTAssertNotNil(install(update, new, server).0)
        XCTAssertEqual(text("Grid2/new.lua"), "v2")
    }

    /// Zips that lie, or are cut short, or name things twice.
    func testDamagedZipsAreRefused() throws {
        func unpack(_ z: Data, _ folders: [String] = ["A"]) -> String? {
            var problem: NSString?
            let into = root.appending(path: "unpack-\(UUID().uuidString)").path
            return sp_zip_unpack(z, folders.map { ["name": $0, "path": "\($0)/"] }, into, &problem) ? nil : problem as String?
        }
        func patched(_ z: Data, _ edit: (inout Data, Int) -> Void) -> Data {
            var d = z
            edit(&d, d.range(of: Data([0x50, 0x4b, 1, 2]))!.lowerBound)  // the first central entry
            return d
        }
        func put32(_ d: inout Data, _ at: Int, _ v: UInt32) { for i in 0..<4 { d[at + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(i))) } }
        let stored = Self.zip(["A/a.lua": "hello"]), packed = try deflated(["A/a.lua": String(repeating: "hello ", count: 50_000)])
        XCTAssertNil(unpack(stored))
        XCTAssertNil(unpack(packed.count > 0 ? packed : stored))
        let entry = packed.range(of: Data("A/a.lua".utf8), options: .backwards)!.lowerBound - 46  // its central entry
        for (label, z) in [("stored crc", patched(stored) { put32(&$0, $1 + 16, 1) }), ("stored size", patched(stored) { put32(&$0, $1 + 24, 6) }),
                           ("past the end", patched(stored) { put32(&$0, $1 + 20, 1 << 20); put32(&$0, $1 + 24, 1 << 20) }),
                           ("local header", patched(stored) { put32(&$0, $1 + 42, 7) })] {
            XCTAssertNotNil(unpack(z), label)
        }
        for (label, at, value) in [("crc", 16, UInt32(1)), ("cut short", 20, 40), ("smaller than it is", 24, 100), ("bigger than it is", 24, 1 << 29),
                                   ("over 1 GB", 24, (1 << 30) + 1), ("zip64", 24, UInt32.max)] {
            var z = packed
            put32(&z, entry + at, value)
            XCTAssertNotNil(unpack(z), label)
        }
        XCTAssertNotNil(unpack(packed.prefix(packed.count / 2)), "half a file")
        XCTAssertNotNil(unpack(Data("<html>sign in</html>".utf8)), "a page")
        // One folder named twice, or twice but for case, which would swap the old one back in.
        XCTAssertEqual(unpack(stored, ["A", "A"]), "it names A twice")
        XCTAssertEqual(unpack(Self.zip(["A/a.lua": "1", "a/a.lua": "2"]), ["A", "a"]), "it names a twice")
        // A file where another's folder should be.
        XCTAssertNotNil(unpack(Self.zip([("A/x", Data("1".utf8), nil), ("A/x/y.lua", Data("2".utf8), nil)])))
    }

    /// An update whose folder's name changes only in case: the disk may call them the same folder, which must not
    /// then go as one the new version dropped.
    func testFolderRenamedInCase() throws {
        let server = Server()
        for (version, folder) in [("1", "grid2"), ("2", "Grid2")] {
            let z = Self.zip(["\(folder)/\(folder).toc": Self.toc("Grid2", version: version)])
            server.files["https://example.com/grid2-\(version).zip"] = z
            let cat = catalog([entry("grid2", version, z, folders: [folder])])
            let (line, problem) = install((sp_addons_offered(cat as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat, server)
            XCTAssertNotNil(line, problem ?? "")
            XCTAssertTrue(text("\(folder)/\(folder).toc")?.contains("## Version: \(version)") == true)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: addons.path).count, 1)
    }

    /// What GitHub's answers can turn into (a page answering 200, another shape, a repository gone, pre-releases
    /// only): the addon is named as unchecked, its record stays, and no zip is guessed at.
    func testUnsureGitHubAnswers() throws {
        let server = Server()
        let api = "https://api.github.com/repos/o/x/releases/latest"
        let addon: [String: Any] = ["id": "github:o/x", "name": "Xmog", "repo": "o/x", "source": "github", "version": "1", "folders": ["X"]]
        func json(_ v: Any) -> Data { try! JSONSerialization.data(withJSONObject: v) }
        func write() throws -> Data {
            try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
            try json(["addons": [addon]]).write(to: record)
            return try Data(contentsOf: record)
        }
        let page = Data("<html>Sign in to the Wi-Fi</html>".utf8)
        let asset: [String: Any] = ["name": "x-classic.zip", "size": 1, "browser_download_url": "https://dl.example/x.zip"]
        let manifest: [String: Any] = ["name": "release.json", "browser_download_url": "https://dl.example/release.json"]
        let zipAndManifest = json(["tag_name": "2", "assets": [asset, manifest]])
        let answers: [(String, Data?, Data?)] = [
            ("page", page, nil), ("gone or private", nil, nil), ("another shape", json(["latest": "2"]), nil), ("a list", json([1]), nil),
            ("no tag", json(["tag_name": NSNull(), "assets": [asset]]), nil), ("no assets", json(["tag_name": "2", "assets": NSNull()]), nil),
            ("release.json lost", zipAndManifest, nil), ("release.json a page", zipAndManifest, page),
            ("release.json of another shape", zipAndManifest, json(["releases": "x"])),
            ("release.json nowhere", json(["tag_name": "2", "assets": [asset, ["name": "release.json", "browser_download_url": NSNull()]]]), nil),
        ]
        // The web's answer: refused, a page (200), a sign-in, another repository's release of the same tag, pre-releases only.
        let webs: [String?] = [nil, "https://github.com/login", "https://wifi.example/login", "https://github.com/other/y/releases/tag/1", "https://github.com/o/x/releases"]
        for (label, release, files) in answers {
            for web in webs {
                let before = try write()
                server.files = [:]
                server.files[api] = release
                server.files["https://dl.example/release.json"] = files
                var unsure: NSString?
                _ = sp_addons_check_github(["retail": record.path], { _, why in
                    if web == nil { why.pointee = "HTTP 200" }
                    return web
                }, sp_github_remember(server.fetch), &unsure)
                XCTAssertEqual(unsure as String?, "Couldn’t check GitHub for updates to Xmog.", "\(label), \(web ?? "none")")
                XCTAssertTrue(server.fetched.contains(api), label)
                XCTAssertEqual(try Data(contentsOf: record), before, label)
                var problem: NSString?
                XCTAssertNil(sp_addons_github("o/x", "retail", nil, server.fetch, &problem), label)
                server.fetched = []
            }
        }
        // Sure answers: a tag that's no version, new; and a release with nothing for the game, which is no update.
        for (release, want) in [(json(["tag_name": "nightly/latest build", "assets": [asset]]), "nightly/latest build"),
                                (json(["tag_name": "2", "assets": [Any]()]), nil as String?)] {
            _ = try write()
            server.files[api] = release
            var unsure: NSString?
            _ = sp_addons_check_github(["retail": record.path], { _, _ in "https://github.com/o/x/releases/tag/nightly%2Flatest%20build" },
                                       sp_github_remember(server.fetch), &unsure)
            XCTAssertNil(unsure)
            let kept = try JSONSerialization.jsonObject(with: Data(contentsOf: record)) as! [String: [[String: Any]]]
            XCTAssertEqual(kept["addons"]![0]["latest"] as? String, want)
        }
    }

    /// The catalog's schema: a newer one says so rather than being misread.
    func testCatalogSchema() {
        var problem: NSString?
        XCTAssertNil(sp_addons_catalog(Data(#"{"schema": 2, "addons": []}"#.utf8), &problem))
        XCTAssertEqual(problem, "The addon catalog needs a newer Slashplayed.")
        XCTAssertNil(sp_addons_catalog(Data("<html>".utf8), &problem))
    }
}

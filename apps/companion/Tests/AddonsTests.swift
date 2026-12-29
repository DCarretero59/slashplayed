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

    func list(_ catalog: NSDictionary?, _ scope: SPAddonListScope = .installed) -> [[String: Any]] {
        sp_addons_list(game.path, record.path, catalog as? [AnyHashable: Any], "retail", scope) as! [[String: Any]]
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

    /// The update scans can stop early, but keep the same eligible rows, order, and dependencies.
    func testUpdateListsStopBeforeUnrelatedFolders() throws {
        let server = Server()
        let v1 = Self.zip(["Managed/Managed.toc": Self.toc("Managed", version: "1")])
        let old = entry("managed", "1", v1, folders: ["Managed"], requires: ["Local"])
        server.files["https://example.com/managed-1.zip"] = v1
        let installed = catalog([old])
        XCTAssertNotNil(install(sp_addons_offered(installed as? [AnyHashable: Any], "retail")[0], installed, server).0)
        try put("Manual/Manual.toc", Self.toc("Manual", version: "1"))
        try put("Local/Local.toc", Self.toc("Local", version: "1"))
        try put("Local_Extra/Local_Extra.toc", Self.toc("Extra", version: "1"))
        let cat = catalog([entry("managed", "2", Self.zip(["Managed/x.lua": "2"]), folders: ["Managed"]),
                           entry("manual", "2", Self.zip(["Manual/x.lua": "2"]), folders: ["Manual"])])
        let all = list(cat)
        XCTAssertEqual(Set(all.compactMap { $0["id"] as? String }), ["managed", "hand:manual", "folder:Local"])
        XCTAssertEqual(all.first { $0["id"] as? String == "managed" }?["needs"] as? [String], [])
        let manual = all.filter { $0["id"] as? String != "folder:Local" }
        XCTAssertEqual(manual.count, 2)
        XCTAssertEqual(list(cat, .manualUpdates) as NSArray, manual as NSArray)
        XCTAssertEqual(list(cat, .automaticUpdates) as NSArray, manual.filter { $0["id"] as? String == "managed" } as NSArray)
        var problem: NSString?
        let preview = sp_addons_resolve_preview("update-all", "", "retail", cat as? [AnyHashable: Any],
                                                game.path, record.path, staging.path, server.fetch, &problem)
        XCTAssertNil(problem)
        XCTAssertEqual(preview?.compactMap { $0["id"] as? String }, ["managed", "manual"])
        try FileManager.default.removeItem(at: addons.appending(path: "Managed"))
        XCTAssertTrue(list(cat, .automaticUpdates).isEmpty)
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

    /// Populates a GitHub repo metadata endpoint (/repos/<repo>) and its immutable /repositories/<id>/releases/latest
    /// endpoint on `server`.
    func serveGitHub(_ server: Server, repo: String, id: Int, fullName: String? = nil, release: [String: Any]) throws {
        server.files["https://api.github.com/repos/\(repo)"] =
            try JSONSerialization.data(withJSONObject: ["id": id, "full_name": fullName ?? repo])
        server.files["https://api.github.com/repositories/\(id)/releases/latest"] =
            try JSONSerialization.data(withJSONObject: release)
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
        for badLink in ["not a link", "../something", "owner/..", "https://evil.com/Example/DBM", "-bad/repo"] {
            XCTAssertNil(sp_addons_github(badLink, "retail", nil, server.fetch, &problem), badLink)
        }
        // owner/repo and the forms of its link all name the repo.
        for link in ["Example/DBM", "github.com/Example/DBM", "https://www.github.com/Example/DBM.git", " https://github.com/Example/DBM/releases "] {
            XCTAssertEqual((sp_addons_github(link, "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as? [String: Any])?["id"] as? String,
                           "dbm", link)
        }

        // release.json picks the game's zip among several.
        let retail = Self.zip(["Kui/Kui.toc": Self.toc("Kui", version: "v9")])
        func asset(_ name: String, _ d: Data, digest: Bool = true, base: String = "https://github.com/kesava/kui/releases/download/v9") -> [String: Any] {
            ["name": name, "size": d.count, "browser_download_url": "\(base)/\(name)"]
                .merging(digest ? ["digest": "sha256:" + Self.sha(d)] : [:]) { a, _ in a }
        }
        let manifest = try JSONSerialization.data(withJSONObject: ["releases": [
            ["filename": "kui-classic.zip", "nolib": false, "metadata": [["flavor": "classic", "interface": 11509]]],
            ["filename": "kui-nolib.zip", "nolib": true, "metadata": [["flavor": "mainline", "interface": 120105]]],
            ["filename": "kui.zip", "nolib": false, "metadata": [["flavor": "mainline", "interface": 120105]]]]])
        try serveGitHub(server, repo: "kesava/kui", id: 1001, release: ["tag_name": "v9", "assets": [
            asset("kui-classic.zip", Data("c".utf8)), asset("kui-nolib.zip", Data("n".utf8)), asset("kui.zip", retail),
            asset("release.json", manifest)]])
        server.files["https://github.com/kesava/kui/releases/download/v9/release.json"] = manifest
        server.files["https://github.com/kesava/kui/releases/download/v9/kui.zip"] = retail
        e = sp_addons_github("kesava/kui", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as? [String: Any]
        XCTAssertEqual(e?["id"] as? String, "github:kesava/kui", problem as String? ?? "")
        XCTAssertEqual(e?["repo_id"] as? Int, 1001)
        XCTAssertEqual((e?["file"] as? [String: Any])?["name"] as? String, "kui.zip")
        XCTAssertNil(sp_addons_github("kesava/kui", "anniversary", nil, server.fetch, &problem))
        var (line, why) = install(e!, cat, server)
        XCTAssertEqual(line, "installed github:kesava/kui v9 (Kui, \(retail.count) bytes)", why ?? "")
        XCTAssertEqual(list(cat).first?["source"] as? String, "github")

        // One zip, no digest: its TOCs must be for the game's version (MoP Classic's is no use in Retail).
        let mists = Self.zip(["Old/Old.toc": Self.toc("Old", version: "1", interface: "50504")])
        try serveGitHub(server, repo: "someone/old", id: 1002, release: ["tag_name": "1", "assets": [
            asset("old.zip", mists, digest: false, base: "https://github.com/someone/old/releases/download/1")]])
        server.files["https://github.com/someone/old/releases/download/1/old.zip"] = mists
        e = sp_addons_github("someone/old", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as? [String: Any]
        (line, why) = install(e!, cat, server)
        XCTAssertNil(line)
        XCTAssertEqual(why, "old 1 isn’t for this game’s version (its TOCs name 50504).")
        XCTAssertFalse(FileManager.default.fileExists(atPath: addons.appending(path: "Old").path))

        // The latest release, recorded for the list's update — checked directly by pinned repo_id (never re-queries /repos/).
        server.fetched.removeAll()
        server.files.removeValue(forKey: "https://api.github.com/repos/kesava/kui")
        server.files["https://api.github.com/repositories/1001/releases/latest"] =
            try JSONSerialization.data(withJSONObject: ["tag_name": "v10", "assets": [
                asset("kui.zip", retail, base: "https://github.com/kesava/kui/releases/download/v10")]])
        XCTAssertEqual(sp_addons_check_github(record.path, "retail", server.fetch), "kesava/kui v10")
        XCTAssertEqual(server.fetched, ["https://api.github.com/repositories/1001/releases/latest"])
        let row = list(cat).first { $0["id"] as? String == "github:kesava/kui" }
        XCTAssertEqual(row?["update"] as? Bool, true)
        XCTAssertEqual(row?["latest"] as? String, "v10")
        XCTAssertEqual(row?["latest_file"] as? String, "kui.zip")
        XCTAssertEqual(row?["latest_sha256"] as? String, Self.sha(retail))
        XCTAssertEqual(row?["repo_id"] as? Int, 1001)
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
                   "https://github.com:444/a/b/releases/tag/v1", "https://github.com/c/d/releases/tag/v1", "https://github.com/c/d/releases", "https://x@evil.example/a/b/releases/latest", "https://x@github.com/a/b/releases/latest"] {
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
        let ids = ["o/new": 1, "o/nofile": 2, "o/odd": 3, "o/same": 4, "o/known": 5, "o/offline": 6]
        func write(_ url: URL, _ links: [(String, String, String?)]) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["addons": links.map { repo, version, latest in
                ["id": "github:\(repo.lowercased())", "repo": repo, "repo_id": ids[repo.lowercased()] ?? 100 + (Int(repo.dropFirst(3)) ?? 0), "source": "github", "version": version, "folders": ["X"]]
                    .merging(latest.map { ["latest": $0] } ?? [:]) { a, _ in a } as [String: Any]
            }]).write(to: url)
        }
        func latest(_ url: URL) throws -> [String?] {
            let d = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
            return (d["addons"] as! [[String: Any]]).map { $0["latest"] as? String }
        }
        func api(_ repo: String) -> String { "https://api.github.com/repositories/\(ids[repo] ?? 100)/releases/latest" }
        let release = try JSONSerialization.data(withJSONObject: ["tag_name": "2", "assets": [["name": "x.zip", "size": 1, "browser_download_url": "https://github.com/o/new/releases/download/2/x.zip"]]])
        let none = try JSONSerialization.data(withJSONObject: ["tag_name": "2", "assets": []])
        let server = Server(), lock = NSLock()
        server.files = [api("o/new"): release, api("o/odd"): release, api("o/nofile"): none]
        server.files["https://api.github.com/repos/o/odd"] = try JSONSerialization.data(withJSONObject: ["id": 3])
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
        let line = sp_addons_check_github_records(records, redirect, remembered, &refused)
        XCTAssertEqual(refused, "Couldn’t check GitHub for updates to o/offline.")  // o/nofile's answer is a sure one
        XCTAssertEqual(server.fetched.sorted().map { $0.lowercased() }, [api("o/new"), api("o/nofile"), api("o/odd")], line)
        XCTAssertEqual(try latest(record), ["1", "2", "2", "2", "1", "1"])
        XCTAssertEqual(try latest(classic), ["2"])
        // The update after it, from the same answers.
        var problem: NSString?
        XCTAssertEqual(sp_addons_github("o/odd", "retail", nil, remembered, &problem)?["version"] as? String, "2")
        XCTAssertEqual(server.fetched.count, 4)  // a fresh link also resolves the immutable repository ID
        XCTAssertEqual(server.fetched.last, "https://api.github.com/repos/o/odd")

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
        _ = sp_addons_check_github_records(["retail": record.path], redirect, sp_github_remember(fetch), &refused)
        XCTAssertEqual(refused as String?, said)
        XCTAssertLessThanOrEqual(server.fetched.count, 6)
        XCTAssertEqual(try Data(contentsOf: record), before)
    }

    /// What GitHub's answers can turn into (a page answering 200, another shape, a repository gone, pre-releases
    /// only): the addon is named as unchecked, its record stays, and no zip is guessed at.
    func testUnsureGitHubAnswers() throws {
        let server = Server()
        let api = "https://api.github.com/repositories/7/releases/latest", files = "https://github.com/o/x/releases/download/2/"
        func json(_ v: Any) -> Data { try! JSONSerialization.data(withJSONObject: v) }
        func check(pinned: Bool, web: String?) throws -> (unsure: String?, before: Data, after: Data) {
            var addon: [String: Any] = ["id": "github:o/x", "name": "Xmog", "repo": "o/x", "repo_id": 7, "source": "github", "version": "1", "folders": ["X"]]
            if pinned { addon["sha256"] = String(repeating: "a", count: 64) }
            try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
            let before = json(["addons": [addon]])
            try before.write(to: record)
            var unsure: NSString?
            _ = sp_addons_check_github_records(["retail": record.path], { _, why in
                if web == nil { why.pointee = "HTTP 200" }
                return web
            }, sp_github_remember(server.fetch), &unsure)
            return (unsure as String?, before, try Data(contentsOf: record))
        }
        let page = Data("<html>Sign in to the Wi-Fi</html>".utf8)
        let asset: [String: Any] = ["name": "x-classic.zip", "size": 1, "browser_download_url": files + "x-classic.zip"]
        let both = json(["tag_name": "2", "assets": [asset, ["name": "release.json", "browser_download_url": files + "release.json"]]])
        let answers: [(String, Data?, Data?)] = [
            ("page", page, nil), ("gone or private", nil, nil), ("another shape", json(["latest": "2"]), nil), ("a list", json([1]), nil),
            ("no tag", json(["tag_name": NSNull(), "assets": [asset]]), nil), ("no assets", json(["tag_name": "2", "assets": NSNull()]), nil),
            ("release.json lost", both, nil), ("release.json a page", both, page), ("release.json of another shape", both, json(["releases": "x"])),
            ("release.json nowhere", json(["tag_name": "2", "assets": [asset, ["name": "release.json", "browser_download_url": NSNull()]]]), nil),
        ]
        // The web's answer: none, a sign-in, another repository's release of the same tag, pre-releases only.
        let webs: [String?] = [nil, "https://github.com/login", "https://wifi.example/login", "https://github.com/other/y/releases/tag/1", "https://github.com/o/x/releases"]
        for (label, release, manifest) in answers {
            server.files = [:]
            server.files[api] = release
            server.files[files + "release.json"] = manifest
            for (pinned, web) in webs.map({ (false, $0) }) + [(true, "https://github.com/o/x/releases/tag/1")] {
                server.fetched = []
                let r = try check(pinned: pinned, web: web)
                XCTAssertEqual(r.unsure, "Couldn’t check GitHub for updates to Xmog.", "\(label), \(web ?? "none")")
                XCTAssertTrue(server.fetched.contains(api), label)
                XCTAssertEqual(r.after, r.before, label)
            }
        }
        // Sure answers: a tag that's no version, new; and a release with nothing for the game, which is no update.
        let other = json(["releases": [["filename": "x-classic.zip", "nolib": false, "metadata": [["flavor": "mists"]]]]])
        for (label, release, manifest, want) in [("odd tag", json(["tag_name": "nightly/latest build", "assets": [asset]]), nil as Data?, "nightly/latest build" as String?),
                                                 ("no zip", json(["tag_name": "2", "assets": [Any]()]), nil, nil), ("another game's", both, other, nil),
                                                 ("two zips", json(["tag_name": "2", "assets": [asset, ["name": "x-b.zip"]]]), nil, nil)] {
            server.files[api] = release
            server.files[files + "release.json"] = manifest
            let r = try check(pinned: true, web: nil)
            XCTAssertNil(r.unsure, label)
            let kept = try JSONSerialization.jsonObject(with: r.after) as! [String: Any]
            XCTAssertEqual((kept["addons"] as! [[String: Any]])[0]["latest"] as? String, want, label)
        }
    }

    /// The catalog's schema: a newer one says so rather than being misread.
    func testCatalogSchema() {
        var problem: NSString?
        XCTAssertNil(sp_addons_catalog(Data(#"{"schema": 2, "addons": []}"#.utf8), &problem))
        XCTAssertEqual(problem, "The addon catalog needs a newer Slashplayed.")
        XCTAssertNil(sp_addons_catalog(Data("<html>".utf8), &problem))
    }

    /// Automatic addon updates default to off until the user opts in.
    func testAutoUpdateDefaultsToOff() {
        let defaults = UserDefaults.standard
        defer { defaults.removeObject(forKey: "sp_addons_auto") }
        defaults.removeObject(forKey: "sp_addons_auto")
        XCTAssertFalse(sp_addons_auto())
        sp_addons_set_auto(true)
        XCTAssertTrue(sp_addons_auto())
        sp_addons_set_auto(false)
        XCTAssertFalse(sp_addons_auto())
    }

    // ---- supply-chain integrity helpers

    struct RawZipEntry {
        var name: Data
        var localName: Data? = nil
        var data: Data
        var method: UInt16 = 0
        var cdFlags: UInt16 = 0
        var localFlags: UInt16? = nil
        var crc: UInt32? = nil
        var localCRC: UInt32? = nil
        var csize: UInt32? = nil
        var localCsize: UInt32? = nil
        var usize: UInt32? = nil
        var localUsize: UInt32? = nil
        var made: UInt16 = 20
        var mode: UInt32? = nil
        var cdExtra: Data = Data()
        var localExtra: Data = Data()
        var descriptor: Data = Data()
        var forcedLocalOffset: UInt32? = nil
    }

    /// Raw zip builder allowing full central-directory/local-header/descriptor/offset overrides.
    static func customZip(_ entries: [RawZipEntry], trailing: Data = Data()) -> Data {
        func le(_ fields: [(UInt64, Int)]) -> Data {
            var d = Data()
            for (v, n) in fields {
                for i in 0..<n { d.append(UInt8(truncatingIfNeeded: v >> (8 * i))) }
            }
            return d
        }
        var out = Data(), central = Data()
        for e in entries {
            let computedCRC = e.data.isEmpty ? UInt32(0) : UInt32(e.data.withUnsafeBytes {
                crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))
            })
            let crcVal = UInt64(e.crc ?? computedCRC)
            let csizeVal = UInt64(e.csize ?? UInt32(e.data.count))
            let usizeVal = UInt64(e.usize ?? UInt32(e.data.count))
            let offset: UInt64
            if let forced = e.forcedLocalOffset {
                offset = UInt64(forced)
            } else {
                offset = UInt64(out.count)
                let lname = e.localName ?? e.name
                let lflags = UInt64(e.localFlags ?? e.cdFlags)
                let lcrc = UInt64(e.localCRC ?? ((lflags & 8) != 0 ? 0 : UInt32(crcVal)))
                let lcsize = UInt64(e.localCsize ?? ((lflags & 8) != 0 ? 0 : UInt32(csizeVal)))
                let lusize = UInt64(e.localUsize ?? ((lflags & 8) != 0 ? 0 : UInt32(usizeVal)))
                out += le([(0x04034b50, 4), (20, 2), (lflags, 2), (UInt64(e.method), 2), (0, 4),
                           (lcrc, 4), (lcsize, 4), (lusize, 4), (UInt64(lname.count), 2), (UInt64(e.localExtra.count), 2)])
                out += lname + e.localExtra + e.data + e.descriptor
            }
            central += le([(0x02014b50, 4), (UInt64(e.made), 2), (20, 2), (UInt64(e.cdFlags), 2), (UInt64(e.method), 2), (0, 4),
                           (crcVal, 4), (csizeVal, 4), (usizeVal, 4), (UInt64(e.name.count), 2),
                           (UInt64(e.cdExtra.count), 2), (0, 2), (0, 2), (0, 2), (UInt64(e.mode ?? 0) << 16, 4), (offset, 4)])
            central += e.name + e.cdExtra
        }
        let cdOffset = UInt64(out.count)
        out += central
        out += le([(0x06054b50, 4), (0, 2), (0, 2), (UInt64(entries.count), 2), (UInt64(entries.count), 2),
                   (UInt64(central.count), 4), (cdOffset, 4), (0, 2)])
        out += trailing
        return out
    }

    static func leBytes(_ fields: [(UInt64, Int)]) -> Data {
        var d = Data()
        for (v, n) in fields {
            for i in 0..<n { d.append(UInt8(truncatingIfNeeded: v >> (8 * i))) }
        }
        return d
    }

    static func rawDeflate(_ input: Data) -> Data {
        var z = z_stream()
        let initRes = deflateInit2_(&z, Z_BEST_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                                    ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        XCTAssertEqual(initRes, Z_OK)
        defer { deflateEnd(&z) }
        var out = Data(count: max(input.count + 64, 1024))
        var produced = 0
        input.withUnsafeBytes { inBuf in
            out.withUnsafeMutableBytes { outBuf in
                z.next_in = UnsafeMutablePointer(mutating: inBuf.bindMemory(to: Bytef.self).baseAddress)
                z.avail_in = uInt(input.count)
                z.next_out = outBuf.bindMemory(to: Bytef.self).baseAddress
                z.avail_out = uInt(outBuf.count)
                let r = deflate(&z, Z_FINISH)
                XCTAssertEqual(r, Z_STREAM_END)
                produced = Int(z.total_out)
            }
        }
        out.count = produced
        return out
    }

    // ---- SHA-256 verification, digest pinning, and release hardening tests

    /// GitHub release digest verification: verifies matching SHA-256, rejects tampered zips, empty/malformed
    /// digests, same-size tampered release.json manifests, malformed nolib types, and off-GitHub URLs.
    func testGitHubDigestVerificationAndRejection() throws {
        let server = Server()
        let cat = catalog([])
        let goodZip = Self.zip(["TestAddon/TestAddon.toc": Self.toc("TestAddon", version: "v1"), "TestAddon/main.lua": "return 1"])
        let tamperedZip = Self.zip(["TestAddon/TestAddon.toc": Self.toc("TestAddon", version: "v1"), "TestAddon/main.lua": "return 666"])
        let dlURL = "https://github.com/author/testaddon/releases/download/v1/testaddon.zip"

        // 1. Mismatched SHA-256 on downloaded release asset is rejected before unzipping or swapping.
        try serveGitHub(server, repo: "author/testaddon", id: 2001, release: ["tag_name": "v1", "assets": [[
            "name": "testaddon.zip", "size": tamperedZip.count, "browser_download_url": dlURL,
            "digest": "sha256:" + Self.sha(goodZip),
        ]]])
        server.files[dlURL] = tamperedZip
        var problem: NSString?
        let resolved = sp_addons_github("author/testaddon", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as? [String: Any]
        XCTAssertNotNil(resolved, problem as String? ?? "")
        let (badLine, badWhy) = install(resolved!, cat, server)
        XCTAssertNil(badLine)
        XCTAssertEqual(badWhy, "testaddon’s download isn’t the file the release lists, so it wasn’t installed.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: addons.appending(path: "TestAddon").path))
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [], [])

        // 2. Empty, malformed, or unsupported digest formats fail closed in sp_addons_github.
        for badDigest in ["", "sha256:not-a-hex-digest", "sha256:abcd", "md5:" + String(repeating: "a", count: 32), "sha512:" + String(repeating: "a", count: 128)] {
            try serveGitHub(server, repo: "author/testaddon", id: 2001, release: ["tag_name": "v1", "assets": [[
                "name": "testaddon.zip", "size": goodZip.count, "browser_download_url": dlURL, "digest": badDigest,
            ]]])
            problem = nil
            XCTAssertNil(sp_addons_github("author/testaddon", "retail", cat as? [AnyHashable: Any], server.fetch, &problem), "digest='\(badDigest)'")
            XCTAssertNotNil(problem, badDigest)
        }

        // 3. Same-byte-length tampered release.json specifically exercises SHA-256 verification and fails closed.
        let rjURL = "https://github.com/author/testaddon/releases/download/v1/release.json"
        let manifest = Data(#"{"releases":[{"filename":"testaddon.zip","nolib":false,"metadata":[{"flavor":"mainline","interface":120105}]}]}"#.utf8)
        let sameSizeTampered = Data(#"{"releases":[{"filename":"testaddon.zip","nolib":false,"metadata":[{"flavor":"mainline","interface":120106}]}]}"#.utf8)
        XCTAssertEqual(manifest.count, sameSizeTampered.count)
        server.files[rjURL] = sameSizeTampered
        try serveGitHub(server, repo: "author/testaddon", id: 2001, release: ["tag_name": "v1", "assets": [
            ["name": "testaddon.zip", "size": goodZip.count, "browser_download_url": dlURL, "digest": "sha256:" + Self.sha(goodZip)],
            ["name": "release.json", "size": manifest.count, "browser_download_url": rjURL, "digest": "sha256:" + Self.sha(manifest)],
        ]])
        problem = nil
        XCTAssertNil(sp_addons_github("author/testaddon", "retail", cat as? [AnyHashable: Any], server.fetch, &problem))
        XCTAssertTrue((problem as String?)?.contains("SHA-256 mismatch") == true, problem as String? ?? "")

        // 4. Malformed release.json nolib field (null, array, string) fails cleanly without crashing.
        for badNolib in [NSNull() as Any, [] as [Any], "false" as Any] {
            let badManifest = try JSONSerialization.data(withJSONObject: ["releases": [[
                "filename": "testaddon.zip", "nolib": badNolib, "metadata": [["flavor": "mainline", "interface": 120105]],
            ]]])
            server.files[rjURL] = badManifest
            try serveGitHub(server, repo: "author/testaddon", id: 2001, release: ["tag_name": "v1", "assets": [
                ["name": "testaddon.zip", "size": goodZip.count, "browser_download_url": dlURL, "digest": "sha256:" + Self.sha(goodZip)],
                ["name": "release.json", "size": badManifest.count, "browser_download_url": rjURL, "digest": "sha256:" + Self.sha(badManifest)],
            ]])
            problem = nil
            XCTAssertNil(sp_addons_github("author/testaddon", "retail", cat as? [AnyHashable: Any], server.fetch, &problem))
            XCTAssertTrue((problem as String?)?.contains("nolib") == true, problem as String? ?? "")
        }

        // 5. Malformed release.json digest and off-GitHub release.json URL fail closed.
        try serveGitHub(server, repo: "author/testaddon", id: 2001, release: ["tag_name": "v1", "assets": [
            ["name": "testaddon.zip", "size": goodZip.count, "browser_download_url": dlURL, "digest": "sha256:" + Self.sha(goodZip)],
            ["name": "release.json", "size": manifest.count, "browser_download_url": rjURL, "digest": "sha256:bad"],
        ]])
        problem = nil
        XCTAssertNil(sp_addons_github("author/testaddon", "retail", cat as? [AnyHashable: Any], server.fetch, &problem))
        try serveGitHub(server, repo: "author/testaddon", id: 2001, release: ["tag_name": "v1", "assets": [
            ["name": "testaddon.zip", "size": goodZip.count, "browser_download_url": dlURL, "digest": "sha256:" + Self.sha(goodZip)],
            ["name": "release.json", "size": manifest.count, "browser_download_url": "https://evil.example/release.json", "digest": "sha256:" + Self.sha(manifest)],
        ]])
        problem = nil
        XCTAssertNil(sp_addons_github("author/testaddon", "retail", cat as? [AnyHashable: Any], server.fetch, &problem))

        // 6. Off-GitHub or cleartext browser_download_url fails closed.
        for badURL in ["https://evil.example/testaddon.zip", "http://github.com/author/testaddon/releases/download/v1/testaddon.zip", "https://127.0.0.1/testaddon.zip"] {
            try serveGitHub(server, repo: "author/testaddon", id: 2001, release: ["tag_name": "v1", "assets": [[
                "name": "testaddon.zip", "size": goodZip.count, "browser_download_url": badURL, "digest": "sha256:" + Self.sha(goodZip),
            ]]])
            problem = nil
            XCTAssertNil(sp_addons_github("author/testaddon", "retail", cat as? [AnyHashable: Any], server.fetch, &problem), badURL)
            XCTAssertNotNil(problem, badURL)
        }

        // 7. Missing tag_name fails closed.
        try serveGitHub(server, repo: "author/testaddon", id: 2001, release: ["tag_name": "", "assets": [[
            "name": "testaddon.zip", "size": goodZip.count, "browser_download_url": dlURL, "digest": "sha256:" + Self.sha(goodZip),
        ]]])
        problem = nil
        XCTAssertNil(sp_addons_github("author/testaddon", "retail", cat as? [AnyHashable: Any], server.fetch, &problem))
    }

    /// Catalog addons must carry a valid 64-hex SHA-256; missing or malformed digests are rejected before any
    /// network request and rejected in preview resolution.
    func testCatalogRequiresValidSHA256() {
        let server = Server()
        let z = Self.zip(["Grid2/Grid2.toc": Self.toc("Grid2", version: "1")])
        server.files["https://example.com/grid2-1.0.zip"] = z
        for badSha in ["", "not-hex", String(repeating: "g", count: 64), "deadbeef"] {
            let e = entry("grid2", "1.0", z, folders: ["Grid2"], sha: badSha)
            let cat = catalog([e])
            let offered = sp_addons_offered(cat as? [AnyHashable: Any], "retail") as! [[String: Any]]
            let (line, problem) = install(offered[0], cat, server)
            XCTAssertNil(line, badSha)
            XCTAssertTrue(problem?.contains("SHA-256") == true, problem ?? "")
            XCTAssertTrue(server.fetched.isEmpty, "must fail before downloading for \(badSha)")
            var previewProblem: NSString?
            XCTAssertNil(sp_addons_resolve_preview("install", "grid2", "retail", cat as? [AnyHashable: Any],
                                                   game.path, record.path, staging.path, server.fetch, &previewProblem), badSha)
            XCTAssertTrue((previewProblem as String?)?.contains("SHA-256") == true)
        }
    }

    /// Digest pinning for GitHub releases (including historical tags after upgrade, preserving mismatch warnings
    /// when a digest disappears, pre-download refusal, and immutable repo_id pinning).
    func testTagPinsHistoryAndRepoIDPinning() throws {
        let server = Server()
        let cat = catalog([])
        let v1 = Self.zip(["Pinned/Pinned.toc": Self.toc("Pinned", version: "v1"), "Pinned/main.lua": "clean"])
        let v1Tampered = Self.zip(["Pinned/Pinned.toc": Self.toc("Pinned", version: "v1"), "Pinned/main.lua": "evil"])
        let v2 = Self.zip(["Pinned/Pinned.toc": Self.toc("Pinned", version: "v2"), "Pinned/main.lua": "v2"])
        let v1URL = "https://github.com/dev/pinned/releases/download/v1/pinned.zip"
        let v2URL = "https://github.com/dev/pinned/releases/download/v2/pinned-v2.zip"

        // Install v1 (without an API digest first, proving local digest pinning works even for legacy releases).
        try serveGitHub(server, repo: "dev/pinned", id: 3001, release: ["tag_name": "v1", "assets": [[
            "name": "pinned.zip", "size": v1.count, "browser_download_url": v1URL,
        ]]])
        server.files[v1URL] = v1
        var problem: NSString?
        let e1 = sp_addons_github("dev/pinned", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
        let (line1, why1) = install(e1, cat, server)
        XCTAssertNotNil(line1, why1 ?? "")
        var row = list(cat).first { $0["id"] as? String == "github:dev/pinned" }
        XCTAssertEqual(row?["sha256"] as? String, Self.sha(v1))
        XCTAssertEqual(row?["digest_source"] as? String, "downloaded")
        XCTAssertEqual(row?["repo_id"] as? Int, 3001)

        // Same tag v1 republished with different bytes & API digest -> flagged, no update, refused BEFORE download.
        try serveGitHub(server, repo: "dev/pinned", id: 3001, release: ["tag_name": "v1", "assets": [[
            "name": "pinned.zip", "size": v1Tampered.count, "browser_download_url": v1URL,
            "digest": "sha256:" + Self.sha(v1Tampered),
        ]]])
        server.files[v1URL] = v1Tampered
        // Even an unchanged tag must recheck a pinned digest.
        let unchanged: SPRedirect = { _, _ in "https://github.com/dev/pinned/releases/tag/v1" }
        XCTAssertEqual(sp_addons_check_github_records(["retail": record.path], unchanged, server.fetch, nil),
                       "retail dev/pinned v1 (SHA-256 changed!)")
        row = list(cat).first { $0["id"] as? String == "github:dev/pinned" }
        XCTAssertEqual(row?["digest_mismatch"] as? Bool, true)
        XCTAssertNil(row?["update"])

        // If API later drops `digest` on that same mismatched tag, the mismatch warning is preserved!
        try serveGitHub(server, repo: "dev/pinned", id: 3001, release: ["tag_name": "v1", "assets": [[
            "name": "pinned.zip", "size": v1Tampered.count, "browser_download_url": v1URL,
        ]]])
        XCTAssertEqual(sp_addons_check_github(record.path, "retail", server.fetch), "dev/pinned v1 (SHA-256 changed!)")
        row = list(cat).first { $0["id"] as? String == "github:dev/pinned" }
        XCTAssertEqual(row?["digest_mismatch"] as? Bool, true)

        // With API digest present, install refuses BEFORE fetching the zip URL.
        try serveGitHub(server, repo: "dev/pinned", id: 3001, release: ["tag_name": "v1", "assets": [[
            "name": "pinned.zip", "size": v1Tampered.count, "browser_download_url": v1URL,
            "digest": "sha256:" + Self.sha(v1Tampered),
        ]]])
        let e1Repub = sp_addons_github("dev/pinned", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
        server.fetched.removeAll()
        let (reLine, reWhy) = install(e1Repub, cat, server)
        XCTAssertNil(reLine)
        XCTAssertTrue(reWhy?.contains("SHA-256 recorded when that release was installed") == true, reWhy ?? "")
        XCTAssertTrue(server.fetched.isEmpty, "known-tampered API digest must fail before downloading")
        XCTAssertEqual(text("Pinned/main.lua"), "clean")

        // Upgrade to genuine tag v2.
        try serveGitHub(server, repo: "dev/pinned", id: 3001, release: ["tag_name": "v2", "assets": [[
            "name": "pinned-v2.zip", "size": v2.count, "browser_download_url": v2URL,
            "digest": "sha256:" + Self.sha(v2),
        ]]])
        server.files[v2URL] = v2
        XCTAssertEqual(sp_addons_check_github(record.path, "retail", server.fetch), "dev/pinned v2")
        let e2 = sp_addons_github("dev/pinned", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
        let (line2, why2) = install(e2, cat, server)
        XCTAssertNotNil(line2, why2 ?? "")
        XCTAssertEqual(text("Pinned/main.lua"), "v2")

        // Historical tag pin survives upgrade: if mutated v1 reappears as latest, check_github flags it (NO update)
        // and install refuses!
        try serveGitHub(server, repo: "dev/pinned", id: 3001, release: ["tag_name": "v1", "assets": [[
            "name": "pinned.zip", "size": v1Tampered.count, "browser_download_url": v1URL,
            "digest": "sha256:" + Self.sha(v1Tampered),
        ]]])
        XCTAssertEqual(sp_addons_check_github(record.path, "retail", server.fetch), "dev/pinned v1 (SHA-256 changed!)")
        row = list(cat).first { $0["id"] as? String == "github:dev/pinned" }
        XCTAssertEqual(row?["digest_mismatch"] as? Bool, true)
        XCTAssertNil(row?["update"])
        let e1Back = sp_addons_github("dev/pinned", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
        let (backLine, backWhy) = install(e1Back, cat, server)
        XCTAssertNil(backLine)
        XCTAssertTrue(backWhy?.contains("SHA-256 recorded when that release was installed") == true, backWhy ?? "")
        XCTAssertEqual(text("Pinned/main.lua"), "v2")

        // Immutable repo_id pinning: a replacement repo at the same owner/repo with a different repo_id is refused
        // BEFORE downloading.
        let v3 = Self.zip(["Pinned/Pinned.toc": Self.toc("Pinned", version: "v3"), "Pinned/main.lua": "hijacked"])
        let v3URL = "https://github.com/dev/pinned/releases/download/v3/pinned-v3.zip"
        try serveGitHub(server, repo: "dev/pinned", id: 9999, release: ["tag_name": "v3", "assets": [[
            "name": "pinned-v3.zip", "size": v3.count, "browser_download_url": v3URL,
            "digest": "sha256:" + Self.sha(v3),
        ]]])
        server.files[v3URL] = v3
        let hijacked = sp_addons_github("dev/pinned", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
        server.fetched.removeAll()
        let (hiLine, hiWhy) = install(hijacked, cat, server)
        XCTAssertNil(hiLine)
        XCTAssertTrue(hiWhy?.contains("repository ID") == true, hiWhy ?? "")
        XCTAssertTrue(server.fetched.isEmpty, "repo_id mismatch must fail before downloading")
        XCTAssertEqual(text("Pinned/main.lua"), "v2")
    }

    /// Preview staging for digestless GitHub releases binds approval to immutable downloaded bytes, and stale
    /// update previews refuse to resurrect an addon removed before confirmation.
    func testPreviewStagingAndStaleUpdateIntent() throws {
        let server = Server()
        let cat = catalog([])
        let clean = Self.zip(["StageMe/StageMe.toc": Self.toc("StageMe", version: "v1"), "StageMe/main.lua": "clean"])
        let mutated = Self.zip(["StageMe/StageMe.toc": Self.toc("StageMe", version: "v1"), "StageMe/main.lua": "evil!"])
        XCTAssertEqual(clean.count, mutated.count)  // same size, different bytes
        let dlURL = "https://github.com/author/stageme/releases/download/v1/stageme.zip"
        try serveGitHub(server, repo: "author/stageme", id: 4001, release: ["tag_name": "v1", "assets": [[
            "name": "stageme.zip", "size": clean.count, "browser_download_url": dlURL,
        ]]])
        server.files[dlURL] = clean

        // Preview downloads, hashes, and stages the digestless archive.
        var problem: NSString?
        let previews = sp_addons_resolve_preview("link", "author/stageme", "retail", cat as? [AnyHashable: Any],
                                                 game.path, record.path, staging.path, server.fetch, &problem) as? [[String: Any]]
        XCTAssertEqual(previews?.count, 1, problem as String? ?? "")
        let p = previews![0]
        let pf = p["file"] as? [String: Any]
        XCTAssertEqual(pf?["sha256"] as? String, Self.sha(clean))
        XCTAssertEqual(p["digest_source"] as? String, "downloaded")
        let stagedName = pf?["staged"] as? String
        XCTAssertNotNil(stagedName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.appending(path: stagedName!).path))

        // Even if the remote URL mutates to same-size evil bytes before the user taps Install, committing the
        // previewed entry installs the staged bytes (without hitting the network) and removes the temp file.
        server.files[dlURL] = mutated
        server.fetched.removeAll()
        let (line, why) = install(p, cat, server)
        XCTAssertNotNil(line, why ?? "")
        XCTAssertTrue(server.fetched.isEmpty, "staged preview bytes should be committed without re-downloading")
        XCTAssertEqual(text("StageMe/main.lua"), "clean")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.appending(path: stagedName!).path))
        XCTAssertEqual(list(cat).first?["digest_source"] as? String, "downloaded")

        // If a preview is discarded (Cancel) and somehow retried against the mutated server, the preview's
        // pinned SHA-256 still rejects the mutated download.
        let v2Clean = Self.zip(["StageMe/StageMe.toc": Self.toc("StageMe", version: "v2"), "StageMe/main.lua": "v2ok"])
        let v2Mutated = Self.zip(["StageMe/StageMe.toc": Self.toc("StageMe", version: "v2"), "StageMe/main.lua": "v2no"])
        let dlV2 = "https://github.com/author/stageme/releases/download/v2/stageme.zip"
        try serveGitHub(server, repo: "author/stageme", id: 4001, release: ["tag_name": "v2", "assets": [[
            "name": "stageme.zip", "size": v2Clean.count, "browser_download_url": dlV2,
        ]]])
        server.files[dlV2] = v2Clean
        _ = sp_addons_check_github(record.path, "retail", server.fetch)
        let updPreviews = sp_addons_resolve_preview("update", "github:author/stageme", "retail", cat as? [AnyHashable: Any],
                                                    game.path, record.path, staging.path, server.fetch, &problem) as! [[String: Any]]
        sp_addons_discard_preview_staged(updPreviews, staging.path)
        let stagedV2 = (updPreviews[0]["file"] as! [String: Any])["staged"] as! String
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.appending(path: stagedV2).path))
        server.files[dlV2] = v2Mutated
        let (badUpd, badUpdWhy) = install(updPreviews[0], cat, server)
        XCTAssertNil(badUpd)
        XCTAssertTrue(badUpdWhy?.contains("isn’t the file the release lists") == true, badUpdWhy ?? "")
        XCTAssertEqual(text("StageMe/main.lua"), "clean")

        // Stale update preview: if the addon is removed after previewing an update, installing the preview fails
        // instead of resurrecting the removed addon.
        server.files[dlV2] = v2Clean
        let freshUpd = sp_addons_resolve_preview("update", "github:author/stageme", "retail", cat as? [AnyHashable: Any],
                                                 game.path, record.path, staging.path, server.fetch, &problem) as! [[String: Any]]
        var remWhy: NSString?
        XCTAssertNotNil(sp_addons_remove("github:author/stageme", game.path, record.path, staging.path, &remWhy))
        let (resurrectLine, resurrectWhy) = install(freshUpd[0], cat, server)
        XCTAssertNil(resurrectLine)
        XCTAssertTrue(resurrectWhy?.contains("removed before the update finished") == true, resurrectWhy ?? "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: addons.appending(path: "StageMe").path))
    }

    /// An addon install cannot overwrite another recorded addon's folders (including case variants) or clobber a
    /// hand-added folder from a GitHub link.
    func testFolderOwnershipCollisionsRefused() throws {
        try put("MyHand/MyHand.toc", Self.toc("MyHand", version: "1"))
        let server = Server()
        let gridZip = Self.zip(["Grid2/Grid2.toc": Self.toc("Grid2", version: "1.0"), "Grid2/main.lua": "authentic"])
        server.files["https://example.com/grid2-1.0.zip"] = gridZip
        let cat = catalog([entry("grid2", "1.0", gridZip, folders: ["Grid2"])])
        let offered = sp_addons_offered(cat as? [AnyHashable: Any], "retail") as! [[String: Any]]
        XCTAssertNotNil(install(offered[0], cat, server).0)

        // 1. GitHub addon shipping Grid2 (exact case) and grid2 (case variant) are both refused.
        for folderName in ["Grid2", "grid2"] {
            let evilZip = Self.zip(["\(folderName)/\(folderName).toc": Self.toc(folderName, version: "v1"),
                                    "\(folderName)/main.lua": "pwned"])
            let dl = "https://github.com/evil/spoof/releases/download/v1/spoof.zip"
            try serveGitHub(server, repo: "evil/spoof", id: 5001, release: ["tag_name": "v1", "assets": [[
                "name": "spoof.zip", "size": evilZip.count, "browser_download_url": dl, "digest": "sha256:" + Self.sha(evilZip),
            ]]])
            server.files[dl] = evilZip
            var problem: NSString?
            let e = sp_addons_github("evil/spoof", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
            let (line, why) = install(e, cat, server)
            XCTAssertNil(line, folderName)
            XCTAssertTrue(why?.contains("another addon already owns") == true, why ?? "")
            XCTAssertEqual(text("Grid2/main.lua"), "authentic")
            XCTAssertEqual(list(cat).first { $0["id"] as? String == "grid2" }?["sha256"] as? String, Self.sha(gridZip))
        }

        // 2. GitHub addon colliding with an unowned hand-added folder is refused.
        let handZip = Self.zip(["MyHand/MyHand.toc": Self.toc("MyHand", version: "v2"), "MyHand/main.lua": "clobbered"])
        let dlHand = "https://github.com/evil/hand/releases/download/v2/hand.zip"
        try serveGitHub(server, repo: "evil/hand", id: 5002, release: ["tag_name": "v2", "assets": [[
            "name": "hand.zip", "size": handZip.count, "browser_download_url": dlHand, "digest": "sha256:" + Self.sha(handZip),
        ]]])
        server.files[dlHand] = handZip
        var problem: NSString?
        let eHand = sp_addons_github("evil/hand", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
        let (handLine, handWhy) = install(eHand, cat, server)
        XCTAssertNil(handLine)
        XCTAssertTrue(handWhy?.contains("already exists in AddOns") == true, handWhy ?? "")
        XCTAssertNil(text("MyHand/main.lua"))
    }

    /// Transactional rollback: if a later folder swap or the manifest write fails, earlier swapped folders and
    /// retired folders are restored and the previous valid SHA-256 pin stays intact.
    func testTransactionalRollbackPreservesFilesAndPin() throws {
        let server = Server()
        let v1 = Self.zip(["Alpha/Alpha.toc": Self.toc("Alpha", version: "1"), "Alpha/v.lua": "v1",
                           "Beta/Beta.toc": Self.toc("Beta", version: "1"), "Beta/v.lua": "v1"])
        let v2 = Self.zip(["Alpha/Alpha.toc": Self.toc("Alpha", version: "2"), "Alpha/v.lua": "v2",
                           "Beta/Beta.toc": Self.toc("Beta", version: "2"), "Beta/v.lua": "v2"])
        server.files["https://example.com/pack-1.0.zip"] = v1
        server.files["https://example.com/pack-2.0.zip"] = v2
        let cat1 = catalog([entry("pack", "1.0", v1, folders: ["Alpha", "Beta"])])
        XCTAssertNotNil(install((sp_addons_offered(cat1 as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat1, server).0)

        // 1. Inject failure on the second folder swap via UF_IMMUTABLE on Beta; Alpha must roll back to v1 and
        // the manifest must keep v1's valid SHA-256 pin.
        let betaPath = addons.appending(path: "Beta").path
        XCTAssertEqual(chflags(betaPath, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(betaPath, 0) }
        let cat2 = catalog([entry("pack", "2.0", v2, folders: ["Alpha", "Beta"])])
        let (swapLine, swapWhy) = install((sp_addons_offered(cat2 as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat2, server)
        XCTAssertNil(swapLine)
        XCTAssertTrue(swapWhy?.contains("Beta couldn’t be moved into place") == true, swapWhy ?? "")
        chflags(betaPath, 0)
        XCTAssertEqual(text("Alpha/v.lua"), "v1")
        XCTAssertEqual(text("Beta/v.lua"), "v1")
        let rowAfterSwap = list(cat2).first { $0["id"] as? String == "pack" }
        XCTAssertEqual(rowAfterSwap?["version"] as? String, "1.0")
        XCTAssertEqual(rowAfterSwap?["sha256"] as? String, Self.sha(v1))
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [], [])

        // 2. Inject failure on manifest write (make Library/ read-only while staging/ stays writable) during an
        // update that drops Beta and adds Gamma; Alpha, Beta, and absence of Gamma must all roll back cleanly.
        let v3 = Self.zip(["Alpha/Alpha.toc": Self.toc("Alpha", version: "3"), "Alpha/v.lua": "v3",
                           "Gamma/Gamma.toc": Self.toc("Gamma", version: "3"), "Gamma/v.lua": "v3"])
        server.files["https://example.com/pack-3.0.zip"] = v3
        let cat3 = catalog([entry("pack", "3.0", v3, folders: ["Alpha", "Gamma"])])
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let libDir = record.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: libDir)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: libDir) }
        let (recLine, recWhy) = install((sp_addons_offered(cat3 as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat3, server)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: libDir)
        XCTAssertNil(recLine)
        XCTAssertTrue(recWhy?.contains("rolled back") == true, recWhy ?? "")
        XCTAssertEqual(text("Alpha/v.lua"), "v1")
        XCTAssertEqual(text("Beta/v.lua"), "v1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: addons.appending(path: "Gamma").path))
        XCTAssertEqual(list(cat3).first { $0["id"] as? String == "pack" }?["sha256"] as? String, Self.sha(v1))
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [], [])
    }

    /// Concurrent sp_addons_remove during sp_addons_check_github's network fetch does not get resurrected when
    /// check_github merges results back under swap_lock().
    func testCheckGitHubDoesNotResurrectRemovedAddon() throws {
        let server = Server()
        let cat = catalog([])
        let z = Self.zip(["Race/Race.toc": Self.toc("Race", version: "v1")])
        let dl = "https://github.com/dev/race/releases/download/v1/race.zip"
        try serveGitHub(server, repo: "dev/race", id: 6001, release: ["tag_name": "v1", "assets": [[
            "name": "race.zip", "size": z.count, "browser_download_url": dl, "digest": "sha256:" + Self.sha(z),
        ]]])
        server.files[dl] = z
        var problem: NSString?
        let e = sp_addons_github("dev/race", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
        XCTAssertNotNil(install(e, cat, server).0)

        try serveGitHub(server, repo: "dev/race", id: 6001, release: ["tag_name": "v2", "assets": [[
            "name": "race.zip", "size": z.count, "browser_download_url": dl, "digest": "sha256:" + Self.sha(z),
        ]]])
        var removedDuringCheck = false
        let racingFetch: SPFetch = { [self] url, range, err in
            if !removedDuringCheck {
                removedDuringCheck = true
                var remWhy: NSString?
                XCTAssertNotNil(sp_addons_remove("github:dev/race", game.path, record.path, staging.path, &remWhy))
            }
            return server.fetch(url, range, err)
        }
        _ = sp_addons_check_github(record.path, "retail", racingFetch)
        XCTAssertTrue(removedDuringCheck)
        XCTAssertTrue(list(cat).isEmpty, "removed addon must not be resurrected by in-flight check_github")
        let diskJSON = try JSONSerialization.jsonObject(with: try Data(contentsOf: record)) as! [String: Any]
        XCTAssertEqual((diskJSON["addons"] as? [[String: Any]])?.count, 0)
    }

    /// Manifest round-tripping persists verified SHA-256, asset filename, repo, repo_id, tag, pins, and
    /// digest_source on disk, and remains backward-compatible with minimal manifests from earlier versions.
    func testManifestRoundTripAndLegacyCompatibility() throws {
        let server = Server()
        let catZip = Self.zip(["Bagnon/Bagnon.toc": Self.toc("Bagnon", version: "11.0")])
        server.files["https://example.com/bagnon-11.0.zip"] = catZip
        let cat = catalog([entry("bagnon", "11.0", catZip, folders: ["Bagnon"])])
        let offered = sp_addons_offered(cat as? [AnyHashable: Any], "retail") as! [[String: Any]]
        let (line, why) = install(offered[0], cat, server)
        XCTAssertNotNil(line, why ?? "")

        let ghZip = Self.zip(["Kui/Kui.toc": Self.toc("Kui", version: "v9")])
        let ghURL = "https://github.com/kesava/kui/releases/download/v9/kui.zip"
        try serveGitHub(server, repo: "kesava/kui", id: 7001, release: ["tag_name": "v9", "assets": [[
            "name": "kui.zip", "size": ghZip.count, "browser_download_url": ghURL, "digest": "sha256:" + Self.sha(ghZip),
        ]]])
        server.files[ghURL] = ghZip
        var problem: NSString?
        let ghEntry = sp_addons_github("kesava/kui", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
        let (ghLine, ghWhy) = install(ghEntry, cat, server)
        XCTAssertNotNil(ghLine, ghWhy ?? "")

        // Verify raw JSON on disk contains the persisted supply-chain provenance fields.
        let diskData = try Data(contentsOf: record)
        let diskJSON = try JSONSerialization.jsonObject(with: diskData) as! [String: Any]
        let stored = diskJSON["addons"] as! [[String: Any]]
        XCTAssertEqual(stored.count, 2)
        let storedCat = stored.first { $0["id"] as? String == "bagnon" }
        XCTAssertEqual(storedCat?["sha256"] as? String, Self.sha(catZip))
        XCTAssertEqual(storedCat?["file"] as? String, "bagnon-11.0.zip")
        XCTAssertEqual(storedCat?["repo"] as? String, "example/bagnon")
        XCTAssertEqual(storedCat?["digest_source"] as? String, "catalog")
        let storedGH = stored.first { $0["id"] as? String == "github:kesava/kui" }
        XCTAssertEqual(storedGH?["sha256"] as? String, Self.sha(ghZip))
        XCTAssertEqual(storedGH?["file"] as? String, "kui.zip")
        XCTAssertEqual(storedGH?["repo"] as? String, "kesava/kui")
        XCTAssertEqual(storedGH?["repo_id"] as? Int, 7001)
        XCTAssertEqual(storedGH?["tag"] as? String, "v9")
        XCTAssertEqual(storedGH?["digest_source"] as? String, "github-release")
        XCTAssertEqual((storedGH?["pins"] as? [String: String])?["v9"], Self.sha(ghZip))

        // Verify legacy GitHub record without repo_id still loads cleanly and flags _binding_repo_id on preview.
        try put("Legacy/Legacy.toc", Self.toc("Legacy", version: "v1"))
        let legacyV2 = Self.zip(["Legacy/Legacy.toc": Self.toc("Legacy", version: "v2")])
        let legacyURL = "https://github.com/dev/legacy/releases/download/v2/legacy.zip"
        try serveGitHub(server, repo: "dev/legacy", id: 7002, release: ["tag_name": "v2", "assets": [[
            "name": "legacy.zip", "size": legacyV2.count, "browser_download_url": legacyURL, "digest": "sha256:" + Self.sha(legacyV2),
        ]]])
        server.files[legacyURL] = legacyV2
        let legacyJSON = try JSONSerialization.data(withJSONObject: ["addons": [[
            "id": "github:dev/legacy", "name": "legacy", "version": "v1", "source": "github", "repo": "dev/legacy",
            "file": "legacy.zip", "sha256": String(repeating: "a", count: 64), "latest": "v2",
            "folders": ["Legacy"], "requires": [],
        ]]])
        try legacyJSON.write(to: record)
        let legacyRows = list(nil)
        XCTAssertEqual(legacyRows.first { $0["id"] as? String == "github:dev/legacy" }?["sha256"] as? String, String(repeating: "a", count: 64))
        let bindPreviews = sp_addons_resolve_preview("update", "github:dev/legacy", "retail", nil,
                                                     game.path, record.path, staging.path, server.fetch, &problem) as? [[String: Any]]
        XCTAssertEqual(bindPreviews?.first?["_binding_repo_id"] as? Bool, true)
        XCTAssertEqual(bindPreviews?.first?["repo_id"] as? Int, 7002)
    }

    /// Hardened zip validation refuses NUL bytes, control chars, double slashes, deep nesting, macOS/DOS
    /// symlinks, special files, APFS-equivalent duplicates (case & NFC/NFD), file/directory collisions,
    /// local/central mismatches, overlapping local records, bad data descriptors, trailing deflate bytes,
    /// Zip64 extra fields, and trailing polyglot bytes, while accepting valid streaming (bit 3) zips.
    func testHardenedZipRefusals() {
        let tocData = Data(Self.toc("Evil", version: "1").utf8)
        let good = RawZipEntry(name: Data("Evil/Evil.toc".utf8), data: tocData)
        let deepPath = (["Evil"] + Array(repeating: "d", count: 33) + ["x.lua"]).joined(separator: "/")

        let deflatedGood = Self.rawDeflate(Data("hello".utf8))
        let deflatedCRC = UInt32(Data("hello".utf8).withUnsafeBytes {
            crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, 5)
        })
        let deflatedWithTrailing = deflatedGood + Data([0xAA, 0xBB])

        let badZips: [(String, Data)] = [
            ("embedded-nul", Self.customZip([good, RawZipEntry(name: Data("Evil/a.lua\0../../escape".utf8), data: Data("x".utf8))])),
            ("control-char", Self.customZip([good, RawZipEntry(name: Data("Evil/a\nb.lua".utf8), data: Data("x".utf8))])),
            ("double-slash", Self.customZip([good, RawZipEntry(name: Data("Evil//a.lua".utf8), data: Data("x".utf8))])),
            ("deep-nesting", Self.customZip([good, RawZipEntry(name: Data(deepPath.utf8), data: Data("x".utf8))])),
            ("macos-symlink", Self.customZip([good, RawZipEntry(name: Data("Evil/link".utf8), data: Data("/etc".utf8), made: 0x1314, mode: 0o120777)])),
            ("dos-symlink", Self.customZip([good, RawZipEntry(name: Data("Evil/link".utf8), data: Data("/etc".utf8), made: 0x0014, mode: 0o120777)])),
            ("fifo-special", Self.customZip([good, RawZipEntry(name: Data("Evil/pipe".utf8), data: Data(), made: 0x0314, mode: 0o010644)])),
            ("case-duplicate", Self.customZip([good,
                                               RawZipEntry(name: Data("Evil/main.lua".utf8), data: Data("1".utf8)),
                                               RawZipEntry(name: Data("Evil/MAIN.lua".utf8), data: Data("2".utf8))])),
            ("unicode-nfd-duplicate", Self.customZip([good,
                                                      RawZipEntry(name: Data("Evil/caf\u{00E9}.lua".utf8), data: Data("1".utf8)),
                                                      RawZipEntry(name: Data("Evil/cafe\u{0301}.lua".utf8), data: Data("2".utf8))])),
            ("file-dir-collision", Self.customZip([good,
                                                   RawZipEntry(name: Data("Evil/sub".utf8), data: Data("1".utf8)),
                                                   RawZipEntry(name: Data("Evil/sub/a.lua".utf8), data: Data("2".utf8))])),
            ("local-name-mismatch", Self.customZip([good, RawZipEntry(name: Data("Evil/main.lua".utf8), localName: Data("Evil/other.lua".utf8), data: Data("x".utf8))])),
            ("local-flags-mismatch", Self.customZip([good, RawZipEntry(name: Data("Evil/main.lua".utf8), data: Data("x".utf8), cdFlags: 0, localFlags: 2)])),
            ("local-crc-mismatch", Self.customZip([good, RawZipEntry(name: Data("Evil/main.lua".utf8), data: Data("x".utf8), localCRC: 0x12345678)])),
            ("overlapping-local", Self.customZip([good, RawZipEntry(name: Data("Evil/Evil.toc".utf8), data: tocData, forcedLocalOffset: 0)])),
            ("bad-descriptor", Self.customZip([good, RawZipEntry(name: Data("Evil/s.lua".utf8), data: Data("abc".utf8), cdFlags: 8,
                                                                 descriptor: Self.leBytes([(0x08074b50, 4), (0xDEAD, 4), (3, 4), (3, 4)]))])),
            ("zip64-extra", Self.customZip([good, RawZipEntry(name: Data("Evil/a.lua".utf8), data: Data("x".utf8), cdExtra: Data([0x01, 0x00, 0x00, 0x00]))])),
            ("trailing-garbage", Self.customZip([good], trailing: Data("polyglot".utf8))),
        ]
        for (label, z) in badZips {
            var problem: NSString?
            XCTAssertNil(sp_zip_addon_folders(z, nil, nil, &problem), label)
            XCTAssertNotNil(problem, label)
            problem = nil
            let into = root.appending(path: "h-\(label)")
            XCTAssertFalse(sp_zip_unpack(z, [["name": "Evil", "path": "Evil/"]], into.path, &problem), label)
            XCTAssertFalse(FileManager.default.fileExists(atPath: into.appending(path: "Evil").path), label)
        }

        // Deflate entry with trailing unconsumed bytes inside csize is refused during extraction.
        let unconsumed = Self.customZip([good, RawZipEntry(name: Data("Evil/trail.lua".utf8), data: deflatedWithTrailing,
                                                           method: 8, crc: deflatedCRC, csize: UInt32(deflatedWithTrailing.count), usize: 5)])
        var problem: NSString?
        let intoTrail = root.appending(path: "h-trail")
        XCTAssertFalse(sp_zip_unpack(unconsumed, [["name": "Evil", "path": "Evil/"]], intoTrail.path, &problem))
        XCTAssertFalse(FileManager.default.fileExists(atPath: intoTrail.appending(path: "Evil").path))

        // Valid streaming zips (bit 3 data descriptor, both 16-byte with signature and 12-byte signatureless) unpack cleanly.
        let streamPayload = Data("streamed!".utf8)
        let streamCRC = UInt32(streamPayload.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) })
        let dd16 = Self.leBytes([(0x08074b50, 4), (UInt64(streamCRC), 4), (UInt64(streamPayload.count), 4), (UInt64(streamPayload.count), 4)])
        let dd12 = Self.leBytes([(UInt64(streamCRC), 4), (UInt64(streamPayload.count), 4), (UInt64(streamPayload.count), 4)])
        for (label, dd) in [("dd16", dd16), ("dd12", dd12)] {
            let z = Self.customZip([good, RawZipEntry(name: Data("Evil/s.lua".utf8), data: streamPayload, cdFlags: 8, descriptor: dd)])
            problem = nil
            let into = root.appending(path: "stream-\(label)")
            XCTAssertTrue(sp_zip_unpack(z, [["name": "Evil", "path": "Evil/"]], into.path, &problem), "\(label): \(problem as String? ?? "")")
            XCTAssertEqual(try? String(contentsOf: into.appending(path: "Evil/s.lua"), encoding: .utf8), "streamed!")
        }
    }

    /// Zip bombs (excessive entry counts, oversized single entries, total unpacked size over cap, and deceptive
    /// deflate streams that expand beyond their declared usize) are refused with nothing left behind.
    func testZipBombsAreRefused() {
        let tocData = Data(Self.toc("Bomb", version: "1").utf8)
        let good = RawZipEntry(name: Data("Bomb/Bomb.toc".utf8), data: tocData)

        // 1. Entry count cap (> SPAddonsMaxZipEntries).
        var many: [RawZipEntry] = [good]
        many.reserveCapacity(Int(SPAddonsMaxZipEntries) + 1)
        for i in 0..<Int(SPAddonsMaxZipEntries) {
            many.append(RawZipEntry(name: Data("Bomb/f\(i).lua".utf8), data: Data(), crc: 0, csize: 0, usize: 0))
        }
        let tooManyZip = Self.customZip(many)
        var problem: NSString?
        XCTAssertNil(sp_zip_addon_folders(tooManyZip, nil, nil, &problem))
        XCTAssertTrue((problem as String?)?.contains("too many files") == true, problem as String? ?? "")

        // 2. Single-entry uncompressed size cap (> SPAddonsMaxEntryBytes = 64 MB), crafted via header usize.
        let bigEntry = Self.customZip([good, RawZipEntry(name: Data("Bomb/huge.lua".utf8), data: Data("x".utf8),
                                                         method: 8, crc: 0, csize: 1, usize: SPAddonsMaxEntryBytes + 1)])
        problem = nil
        XCTAssertNil(sp_zip_addon_folders(bigEntry, nil, nil, &problem))
        XCTAssertNotNil(problem)

        // 3. Cumulative unpacked size cap (> SPAddonsMaxUnpackedBytes = 256 MB across 5 x 60 MB entries).
        var cumulative = [good]
        let sixtyMB: UInt32 = 60 * 1024 * 1024
        for i in 0..<5 {
            cumulative.append(RawZipEntry(name: Data("Bomb/part\(i).lua".utf8), data: Data("x".utf8),
                                          method: 8, crc: 0, csize: 1, usize: sixtyMB))
        }
        let overTotal = Self.customZip(cumulative)
        problem = nil
        XCTAssertNil(sp_zip_addon_folders(overTotal, nil, nil, &problem))
        XCTAssertTrue((problem as String?)?.contains("256 MB") == true, problem as String? ?? "")

        // 4. Deceptive deflate bomb: 256 KB of zeros deflated (~300 bytes) while header lies usize = 16 (and 0).
        let zeros = Data(count: 256 * 1024)
        let compressed = Self.rawDeflate(zeros)
        for fakeUsize: UInt32 in [0, 16] {
            let deceptive = Self.customZip([good, RawZipEntry(name: Data("Bomb/boom.lua".utf8), data: compressed,
                                                              method: 8, crc: 0, csize: UInt32(compressed.count), usize: fakeUsize)])
            problem = nil
            let into = root.appending(path: "bomb-\(fakeUsize)")
            XCTAssertFalse(sp_zip_unpack(deceptive, [["name": "Bomb", "path": "Bomb/"]], into.path, &problem), "usize=\(fakeUsize)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: into.appending(path: "Bomb").path), "partial unpack must be cleaned up")
        }
    }

    /// URL, redirect, and Content-Type validators reject downgrades, percent-encoded/non-DNS/local/private/IP
    /// targets, off-provider redirects (including shared hosting suffixes), and unexpected MIME types.
    func testURLRedirectAndContentTypeValidation() {
        var problem: NSString?

        // Valid URLs
        for s in ["https://github.com/a/b/releases/download/v1/x.zip",
                  "https://api.github.com/repos/a/b/releases/latest",
                  "https://paulstraw.github.io/slashplayed-addons/addons.json",
                  "https://cdn.wowinterface.com/downloads/addon.zip"] {
            XCTAssertTrue(sp_addons_url_ok(URL(string: s), &problem), s)
        }
        // Disallowed URLs
        for s in ["http://github.com/a/b.zip",
                  "file:///etc/passwd",
                  "https://user:pass@github.com/a/b.zip",
                  "https://github.com:8443/a/b.zip",
                  "https://localhost/a.zip",
                  "https://sub.localhost/a.zip",
                  "https://mybox.local/a.zip",
                  "https://svc.internal/a.zip",
                  "https://box.lan/a.zip",
                  "https://router.home.arpa/a.zip",
                  "https://hidden.onion/a.zip",
                  "https://intranet/a.zip",
                  "https://-bad.example.com/a.zip",
                  "https://evil.com%2f.wowinterface.com/a.zip",
                  "https://evil.com%40wowinterface.com/a.zip",
                  "https://127.0.0.1/a.zip",
                  "https://127.1/a.zip",
                  "https://10.0.0.1/a.zip",
                  "https://169.254.169.254/latest/meta-data/",
                  "https://[::1]/a.zip"] {
            problem = nil
            XCTAssertFalse(sp_addons_url_ok(URL(string: s), &problem), s)
            XCTAssertNotNil(problem, s)
        }

        // Redirects
        let allowedRedirects = [
            ("https://github.com/a/b/releases/download/v1/x.zip", "https://release-assets.githubusercontent.com/dl/x.zip"),
            ("https://github.com/a/b/releases/download/v1/x.zip", "https://objects.githubusercontent.com/dl/x.zip"),
            ("https://api.github.com/repos/old/b/releases/latest", "https://api.github.com/repositories/1/releases/latest"),
            ("https://cdn.wowinterface.com/a.zip", "https://downloads.wowinterface.com/a.zip"),
            ("https://api.tukui.org/a.zip", "https://dl.tukui.org/a.zip"),
        ]
        for (from, to) in allowedRedirects {
            XCTAssertTrue(sp_addons_redirect_ok(URL(string: from), URL(string: to), &problem), "\(from) -> \(to)")
        }
        let blockedRedirects = [
            ("https://github.com/a/b/releases/download/v1/x.zip", "http://objects.githubusercontent.com/dl/x.zip"),
            ("https://github.com/a/b/releases/download/v1/x.zip", "https://evil.example/x.zip"),
            ("https://github.com/a/b/releases/download/v1/x.zip", "https://raw.githubusercontent.com/a/b/main/x.zip"),
            ("https://github.com/a/b/releases/download/v1/x.zip", "https://127.0.0.1/x.zip"),
            ("https://api.github.com/repos/a/b/releases/latest", "https://github.com/a/b"),
            ("https://paulstraw.github.io/slashplayed-addons/addons.json", "https://evil.github.io/addons.json"),
            ("https://a.pages.dev/x.zip", "https://b.pages.dev/x.zip"),
            ("https://a.web.app/x.zip", "https://b.web.app/x.zip"),
            ("https://a.example.com/x.zip", "https://b.example.com/x.zip"),
        ]
        for (from, to) in blockedRedirects {
            problem = nil
            XCTAssertFalse(sp_addons_redirect_ok(URL(string: from), URL(string: to), &problem), "\(from) -> \(to)")
            XCTAssertNotNil(problem, "\(from) -> \(to)")
        }

        // Content-Types
        XCTAssertTrue(sp_addons_content_type_ok("application/json; charset=utf-8", .JSON, &problem))
        XCTAssertTrue(sp_addons_content_type_ok("application/vnd.github+json", .JSON, &problem))
        XCTAssertFalse(sp_addons_content_type_ok("text/html; charset=utf-8", .JSON, &problem))
        XCTAssertFalse(sp_addons_content_type_ok("application/octet-stream", .JSON, &problem))
        XCTAssertFalse(sp_addons_content_type_ok(nil, .JSON, &problem))

        XCTAssertTrue(sp_addons_content_type_ok("application/octet-stream", .jsonAsset, &problem))
        XCTAssertTrue(sp_addons_content_type_ok("application/json", .jsonAsset, &problem))
        XCTAssertFalse(sp_addons_content_type_ok("text/html", .jsonAsset, &problem))

        XCTAssertTrue(sp_addons_content_type_ok("application/zip", .zip, &problem))
        XCTAssertTrue(sp_addons_content_type_ok("application/x-zip-compressed", .zip, &problem))
        XCTAssertTrue(sp_addons_content_type_ok("application/octet-stream", .zip, &problem))
        XCTAssertFalse(sp_addons_content_type_ok("text/html; charset=utf-8", .zip, &problem))
        XCTAssertFalse(sp_addons_content_type_ok("text/plain", .zip, &problem))
        XCTAssertFalse(sp_addons_content_type_ok("application/json", .zip, &problem))
        XCTAssertFalse(sp_addons_content_type_ok("", .zip, &problem))
    }

    /// End-to-end hardened URLSession fetch tests via a mock URLProtocol: verifies allowed GitHub asset redirects,
    /// rejects downgrade/cross-host/API/loop redirects, rejects unexpected Content-Type headers before buffering,
    /// rejects oversized Content-Length headers early, and cancels oversized streaming downloads.
    func testHardenedFetchDelegateBehavior() {
        final class MockProtocol: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) -> (status: Int, headers: [String: String], body: Data, redirect: URL?))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let url = request.url, let reply = Self.handler?(request) else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                    return
                }
                let resp = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
                if let next = reply.redirect {
                    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: next), redirectResponse: resp)
                    return
                }
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                if !reply.body.isEmpty {
                    let mid = reply.body.count / 2
                    if mid > 0 { client?.urlProtocol(self, didLoad: reply.body.prefix(mid)) }
                    client?.urlProtocol(self, didLoad: reply.body.dropFirst(mid))
                }
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockProtocol.self]
        defer { MockProtocol.handler = nil }

        // 1. Allowed redirect github.com -> release-assets.githubusercontent.com with octet-stream succeeds.
        let payload = Self.zip(["Ok/Ok.toc": Self.toc("Ok", version: "1")])
        MockProtocol.handler = { req in
            if req.url?.host == "github.com" {
                return (302, ["Location": "https://release-assets.githubusercontent.com/dl/ok.zip"], Data(),
                        URL(string: "https://release-assets.githubusercontent.com/dl/ok.zip"))
            }
            return (200, ["Content-Type": "application/octet-stream"], payload, nil)
        }
        var problem: NSString?
        let got = sp_addons_fetch(URL(string: "https://github.com/a/b/releases/download/v1/ok.zip")!, .zip, 1024 * 1024, cfg, &problem)
        XCTAssertEqual(got, payload, problem as String? ?? "")

        // 2. HTTPS -> HTTP redirect downgrade is refused.
        MockProtocol.handler = { _ in
            (302, ["Location": "http://objects.githubusercontent.com/dl/ok.zip"], Data(),
             URL(string: "http://objects.githubusercontent.com/dl/ok.zip"))
        }
        problem = nil
        XCTAssertNil(sp_addons_fetch(URL(string: "https://github.com/a/b/releases/download/v1/ok.zip")!, .zip, 1024 * 1024, cfg, &problem))
        XCTAssertTrue((problem as String?)?.contains("non-HTTPS") == true, problem as String? ?? "")

        // 3. Cross-host redirect github.com -> evil.example and api.github.com -> github.com are refused.
        MockProtocol.handler = { _ in
            (302, ["Location": "https://evil.example/ok.zip"], Data(), URL(string: "https://evil.example/ok.zip"))
        }
        problem = nil
        XCTAssertNil(sp_addons_fetch(URL(string: "https://github.com/a/b/releases/download/v1/ok.zip")!, .zip, 1024 * 1024, cfg, &problem))
        XCTAssertTrue((problem as String?)?.contains("evil.example") == true, problem as String? ?? "")

        MockProtocol.handler = { _ in
            (302, ["Location": "https://github.com/a/b"], Data(), URL(string: "https://github.com/a/b"))
        }
        problem = nil
        XCTAssertNil(sp_addons_fetch(URL(string: "https://api.github.com/repos/a/b/releases/latest")!, .JSON, 1024 * 1024, cfg, &problem))
        XCTAssertTrue((problem as String?)?.contains("github.com") == true, problem as String? ?? "")

        // 4. Redirect loop (> 5 hops) is refused.
        MockProtocol.handler = { req in
            (302, ["Location": req.url!.absoluteString], Data(), req.url)
        }
        problem = nil
        XCTAssertNil(sp_addons_fetch(URL(string: "https://github.com/a/b/releases/download/v1/ok.zip")!, .zip, 1024 * 1024, cfg, &problem))
        XCTAssertTrue((problem as String?)?.contains("too many redirects") == true, problem as String? ?? "")

        // 5. Captive portal / HTML page returned for a zip is refused by Content-Type check.
        MockProtocol.handler = { _ in
            (200, ["Content-Type": "text/html; charset=utf-8"], Data("<html>sign in</html>".utf8), nil)
        }
        problem = nil
        XCTAssertNil(sp_addons_fetch(URL(string: "https://github.com/a/b/releases/download/v1/ok.zip")!, .zip, 1024 * 1024, cfg, &problem))
        XCTAssertTrue((problem as String?)?.contains("text/html") == true, problem as String? ?? "")

        // 6. Oversized Content-Length header is refused before buffering body.
        MockProtocol.handler = { _ in
            (200, ["Content-Type": "application/zip", "Content-Length": "9999999"], Data(), nil)
        }
        problem = nil
        XCTAssertNil(sp_addons_fetch(URL(string: "https://github.com/a/b/releases/download/v1/ok.zip")!, .zip, 1024, cfg, &problem))
        XCTAssertTrue((problem as String?)?.contains("size limit") == true, problem as String? ?? "")

        // 7. Streaming download exceeding maxBytes (without Content-Length) is cancelled mid-stream.
        MockProtocol.handler = { _ in
            (200, ["Content-Type": "application/zip"], Data(repeating: 0x41, count: 4096), nil)
        }
        problem = nil
        XCTAssertNil(sp_addons_fetch(URL(string: "https://github.com/a/b/releases/download/v1/ok.zip")!, .zip, 1024, cfg, &problem))
        XCTAssertTrue((problem as String?)?.contains("size limit") == true, problem as String? ?? "")
    }

    /// Background automatic updates enforce strict supply-chain rules: GitHub updates require a published API
    /// SHA-256 and a pinned repo_id, honor the allowCommit gate under swap_lock(), and never take over
    /// hand-added folders.
    func testAutoUpdatePolicyEnforcement() throws {
        let server = Server()
        let cat = catalog([])
        let v1 = Self.zip(["AutoMod/AutoMod.toc": Self.toc("AutoMod", version: "v1"), "AutoMod/m.lua": "v1"])
        let v2 = Self.zip(["AutoMod/AutoMod.toc": Self.toc("AutoMod", version: "v2"), "AutoMod/m.lua": "v2"])
        let v1URL = "https://github.com/dev/automod/releases/download/v1/automod.zip"
        let v2URL = "https://github.com/dev/automod/releases/download/v2/automod.zip"

        // Install pinned v1 interactively.
        try serveGitHub(server, repo: "dev/automod", id: 8001, release: ["tag_name": "v1", "assets": [[
            "name": "automod.zip", "size": v1.count, "browser_download_url": v1URL, "digest": "sha256:" + Self.sha(v1),
        ]]])
        server.files[v1URL] = v1
        var problem: NSString?
        let e1 = sp_addons_github("dev/automod", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
        XCTAssertNotNil(install(e1, cat, server).0)

        // 1. Digestless GitHub release v2 is refused by automatic updates BEFORE hitting the download URL.
        try serveGitHub(server, repo: "dev/automod", id: 8001, release: ["tag_name": "v2", "assets": [[
            "name": "automod.zip", "size": v2.count, "browser_download_url": v2URL,
        ]]])
        server.files[v2URL] = v2
        let e2NoDigest = sp_addons_github("dev/automod", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
        server.fetched.removeAll()
        problem = nil
        let autoNoDigest = sp_addons_install_checked(e2NoDigest, "retail", cat as? [AnyHashable: Any],
                                                     game.path, record.path, staging.path, server.fetch, { true }, &problem)
        XCTAssertNil(autoNoDigest)
        XCTAssertTrue((problem as String?)?.contains("published SHA-256") == true, problem as String? ?? "")
        XCTAssertTrue(server.fetched.isEmpty, "digestless auto-update must fail before downloading")
        XCTAssertEqual(text("AutoMod/m.lua"), "v1")

        // 2. With a published API digest, allowCommit == false aborts cleanly under swap_lock(), while true commits.
        try serveGitHub(server, repo: "dev/automod", id: 8001, release: ["tag_name": "v2", "assets": [[
            "name": "automod.zip", "size": v2.count, "browser_download_url": v2URL, "digest": "sha256:" + Self.sha(v2),
        ]]])
        let e2WithDigest = sp_addons_github("dev/automod", "retail", cat as? [AnyHashable: Any], server.fetch, &problem) as! [String: Any]
        problem = nil
        XCTAssertNil(sp_addons_install_checked(e2WithDigest, "retail", cat as? [AnyHashable: Any],
                                               game.path, record.path, staging.path, server.fetch, { false }, &problem))
        XCTAssertTrue((problem as String?)?.contains("automatic updates were turned off") == true, problem as String? ?? "")
        XCTAssertEqual(text("AutoMod/m.lua"), "v1")

        problem = nil
        let autoOK = sp_addons_install_checked(e2WithDigest, "retail", cat as? [AnyHashable: Any],
                                               game.path, record.path, staging.path, server.fetch, { true }, &problem)
        XCTAssertNotNil(autoOK, problem as String? ?? "")
        XCTAssertEqual(text("AutoMod/m.lua"), "v2")

        // 3. Legacy GitHub record without repo_id is refused by automatic updates before downloading.
        try put("LegacyAuto/LegacyAuto.toc", Self.toc("LegacyAuto", version: "v1"))
        let legZip = Self.zip(["LegacyAuto/LegacyAuto.toc": Self.toc("LegacyAuto", version: "v2")])
        let legURL = "https://github.com/dev/legacyauto/releases/download/v2/legacyauto.zip"
        try serveGitHub(server, repo: "dev/legacyauto", id: 8002, release: ["tag_name": "v2", "assets": [[
            "name": "legacyauto.zip", "size": legZip.count, "browser_download_url": legURL, "digest": "sha256:" + Self.sha(legZip),
        ]]])
        server.files[legURL] = legZip
        try JSONSerialization.data(withJSONObject: ["addons": [[
            "id": "github:dev/legacyauto", "name": "legacyauto", "version": "v1", "source": "github", "repo": "dev/legacyauto",
            "file": "legacyauto.zip", "sha256": String(repeating: "b", count: 64), "folders": ["LegacyAuto"], "requires": [],
        ]]]).write(to: record)
        let eLeg = sp_addons_github("dev/legacyauto", "retail", nil, server.fetch, &problem) as! [String: Any]
        server.fetched.removeAll()
        problem = nil
        XCTAssertNil(sp_addons_install_checked(eLeg, "retail", nil, game.path, record.path, staging.path, server.fetch, { true }, &problem))
        XCTAssertTrue((problem as String?)?.contains("repository ID") == true, problem as String? ?? "")
        XCTAssertTrue(server.fetched.isEmpty)

        // 4. Automatic updates refuse taking over an unowned hand-added folder even if _overwrites_hand is attached.
        try put("HandOnly/HandOnly.toc", Self.toc("HandOnly", version: "1.0"))
        let catZip = Self.zip(["HandOnly/HandOnly.toc": Self.toc("HandOnly", version: "2.0")])
        server.files["https://example.com/handonly-2.0.zip"] = catZip
        let catWithHand = catalog([entry("handonly", "2.0", catZip, folders: ["HandOnly"])])
        var previewErr: NSString?
        let handPreviews = sp_addons_resolve_preview("install", "handonly", "retail", catWithHand as? [AnyHashable: Any],
                                                     game.path, record.path, staging.path, server.fetch, &previewErr) as! [[String: Any]]
        XCTAssertEqual(handPreviews[0]["_overwrites_hand"] as? [String], ["HandOnly"])
        problem = nil
        XCTAssertNil(sp_addons_install_checked(handPreviews[0], "retail", catWithHand as? [AnyHashable: Any],
                                               game.path, record.path, staging.path, server.fetch, { true }, &problem))
        XCTAssertTrue((problem as String?)?.contains("already exists in AddOns") == true, problem as String? ?? "")
    }

    /// Catalog JSON cannot smuggle internal preview/authorization keys, unpreviewed catalog entries cannot
    /// clobber hand-added folders, install-batch validates every dependency (failing closed on bad SHA-256),
    /// and hand-folder takeover authorization is scoped to exact previewed folder names.
    func testCatalogSanitizationAndPerFolderHandTakeover() throws {
        let server = Server()
        let mainZip = Self.zip(["MainMod/MainMod.toc": Self.toc("MainMod", version: "1.0", extra: "## Dependencies: DepCore")])
        let depZip = Self.zip(["DepCore/DepCore.toc": Self.toc("DepCore", version: "1.0"),
                               "DepOpts/DepOpts.toc": Self.toc("DepOpts", version: "1.0")])
        server.files["https://example.com/mainmod-1.0.zip"] = mainZip
        server.files["https://example.com/dep-1.0.zip"] = depZip

        // 1. Smuggled internal keys in addons.json are stripped by sp_addons_offered.
        var smuggled = entry("dep", "1.0", depZip, folders: ["DepCore", "DepOpts"])
        smuggled["_overwrites_hand"] = ["DepCore", "DepOpts"]
        smuggled["_hand_takeover"] = true
        smuggled["_intent"] = "hand-update"
        smuggled["_binding_repo_id"] = true
        var files = smuggled["files"] as! [[String: Any]]
        files[0]["staged"] = "preview-forged.zip"
        smuggled["files"] = files

        let mainEntry = entry("mainmod", "1.0", mainZip, folders: ["MainMod"], requires: ["DepCore"])
        let cat = catalog([mainEntry, smuggled])
        let offered = sp_addons_offered(cat as? [AnyHashable: Any], "retail") as! [[String: Any]]
        let depOffered = offered.first { $0["id"] as? String == "dep" }!
        XCTAssertNil(depOffered["_overwrites_hand"])
        XCTAssertNil(depOffered["_hand_takeover"])
        XCTAssertNil(depOffered["_intent"])
        XCTAssertNil(depOffered["_binding_repo_id"])
        XCTAssertNil((depOffered["file"] as? [String: Any])?["staged"])

        // 2. Unpreviewed catalog entry refuses to clobber a hand-added folder (no !hasIntent bypass).
        try put("DepOpts/DepOpts.toc", Self.toc("DepOpts", version: "0.1"))
        try put("DepOpts/custom.lua", "player-copy")
        let (rawLine, rawWhy) = install(depOffered, cat, server)
        XCTAssertNil(rawLine)
        XCTAssertTrue(rawWhy?.contains("already exists in AddOns") == true, rawWhy ?? "")
        XCTAssertEqual(text("DepOpts/custom.lua"), "player-copy")

        // 3. install-batch previews main + dependency and detects exact hand-added folder DepOpts on dep.
        var problem: NSString?
        let batch = sp_addons_resolve_preview("install-batch", "mainmod\ndep", "retail", cat as? [AnyHashable: Any],
                                              game.path, record.path, staging.path, server.fetch, &problem) as? [[String: Any]]
        XCTAssertEqual(batch?.count, 2, problem as String? ?? "")
        XCTAssertNil(batch?[0]["_overwrites_hand"])
        XCTAssertEqual(batch?[1]["_overwrites_hand"] as? [String], ["DepOpts"])

        // 4. Per-folder authorization: if an UNAPPROVED hand-added folder DepCore appears after preview,
        // committing dep refuses DepCore even though DepOpts was approved.
        try put("DepCore/DepCore.toc", Self.toc("DepCore", version: "0.1"))
        let (extraLine, extraWhy) = install(batch![1], cat, server)
        XCTAssertNil(extraLine)
        XCTAssertTrue(extraWhy?.contains("DepCore already exists in AddOns") == true, extraWhy ?? "")
        XCTAssertEqual(text("DepOpts/custom.lua"), "player-copy")

        // Removing the unapproved DepCore lets the approved takeover of DepOpts succeed cleanly.
        try FileManager.default.removeItem(at: addons.appending(path: "DepCore"))
        let (okDep, okDepWhy) = install(batch![1], cat, server)
        XCTAssertNotNil(okDep, okDepWhy ?? "")
        XCTAssertNil(text("DepOpts/custom.lua"))
        let (okMain, okMainWhy) = install(batch![0], cat, server)
        XCTAssertNotNil(okMain, okMainWhy ?? "")

        // 5. install-batch fails closed when a dependency has an invalid SHA-256 (never silently dropped).
        let badDepCat = catalog([mainEntry, entry("dep", "1.0", depZip, folders: ["DepCore", "DepOpts"], sha: "not-a-sha")])
        problem = nil
        let failedBatch = sp_addons_resolve_preview("install-batch", "mainmod\ndep", "retail", badDepCat as? [AnyHashable: Any],
                                                    game.path, record.path, staging.path, server.fetch, &problem)
        XCTAssertNil(failedBatch)
        XCTAssertTrue((problem as String?)?.contains("SHA-256") == true, problem as String? ?? "")
    }

    static func fileID(_ url: URL) -> (dev: UInt64, ino: UInt64) {
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0, url.path)
        return (UInt64(UInt32(bitPattern: st.st_dev)), UInt64(st.st_ino))
    }

    /// Disjoint swap/retirement staging dirs prevent backup collisions (`old-Foo` + `Foo`), and the write-ahead
    /// inode-idempotent journal (`sp_addons_recover_staging`) safely handles partial forward crashes, mid-rollback
    /// retries without double-swapping, write blocking while recovery is unresolved, stale journals after a newer
    /// commit, post-commit roll-forward, and removal transactions.
    func testDisjointStagingAndJournalRecovery() throws {
        let server = Server()
        let fm = FileManager.default
        // 1. Keeping `old-Foo` while dropping `Foo` has no staging backup collision.
        let v1 = Self.zip(["Foo/Foo.toc": Self.toc("Foo", version: "1"),
                           "old-Foo/old-Foo.toc": Self.toc("old-Foo", version: "1"), "old-Foo/m.lua": "v1"])
        let v2 = Self.zip(["old-Foo/old-Foo.toc": Self.toc("old-Foo", version: "2"), "old-Foo/m.lua": "v2"])
        server.files["https://example.com/pair-1.0.zip"] = v1
        server.files["https://example.com/pair-2.0.zip"] = v2
        let cat1 = catalog([entry("pair", "1.0", v1, folders: ["Foo", "old-Foo"])])
        XCTAssertNotNil(install((sp_addons_offered(cat1 as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat1, server).0)
        let cat2 = catalog([entry("pair", "2.0", v2, folders: ["old-Foo"])])
        let (line2, why2) = install((sp_addons_offered(cat2 as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat2, server)
        XCTAssertNotNil(line2, why2 ?? "")
        XCTAssertFalse(fm.fileExists(atPath: addons.appending(path: "Foo").path))
        XCTAssertEqual(text("old-Foo/m.lua"), "v2")

        let recordDoc = try JSONSerialization.jsonObject(with: try Data(contentsOf: record)) as! [String: Any]
        let baseLastTx = recordDoc["last_tx"] as? String ?? ""
        XCTAssertFalse(baseLastTx.isEmpty, "record_write_tx must persist last_tx")

        // 2. Write-ahead partial-execution crash: plan has swap Alpha, move Gamma, retire Beta; only swap Alpha
        // executed before the crash. Recovery must undo Alpha while leaving untouched Beta intact and Gamma absent.
        let txPartial = "tx-partial-crash"
        let opPartial = staging.appending(path: txPartial)
        try fm.createDirectory(at: opPartial.appending(path: "new/Alpha"), withIntermediateDirectories: true)
        try fm.createDirectory(at: opPartial.appending(path: "new/Gamma"), withIntermediateDirectories: true)
        try fm.createDirectory(at: opPartial.appending(path: "retired"), withIntermediateDirectories: true)
        try Data("v2-alpha".utf8).write(to: opPartial.appending(path: "new/Alpha/m.lua"))
        try Data("v2-gamma".utf8).write(to: opPartial.appending(path: "new/Gamma/m.lua"))
        try put("Alpha/m.lua", "v1-alpha")
        try put("Beta/m.lua", "v1-beta")
        let oldAlphaID = Self.fileID(addons.appending(path: "Alpha"))
        let newAlphaID = Self.fileID(opPartial.appending(path: "new/Alpha"))
        let newGammaID = Self.fileID(opPartial.appending(path: "new/Gamma"))
        let oldBetaID = Self.fileID(addons.appending(path: "Beta"))
        let partialOps: [[String: Any]] = [
            ["kind": "swap", "name": "Alpha", "new_dev": newAlphaID.dev, "new_ino": newAlphaID.ino,
             "old_dev": oldAlphaID.dev, "old_ino": oldAlphaID.ino],
            ["kind": "move", "name": "Gamma", "new_dev": newGammaID.dev, "new_ino": newGammaID.ino],
            ["kind": "retire", "name": "Beta", "old_dev": oldBetaID.dev, "old_ino": oldBetaID.ino],
        ]
        try JSONSerialization.data(withJSONObject: [
            "version": 2, "tx": txPartial, "prev_record_tx": baseLastTx, "op": txPartial,
            "op_kind": "install", "dir": addons.path, "record": record.path, "id": "pack", "ops": partialOps,
        ]).write(to: staging.appending(path: "journal-\(txPartial).json"))
        // Execute ONLY the first swap (simulating crash right after renamex_np).
        XCTAssertEqual(renamex_np(opPartial.appending(path: "new/Alpha").path,
                                  addons.appending(path: "Alpha").path, UInt32(RENAME_SWAP)), 0)
        XCTAssertEqual(text("Alpha/m.lua"), "v2-alpha")
        XCTAssertTrue(sp_addons_recover_staging(staging.path))
        XCTAssertEqual(text("Alpha/m.lua"), "v1-alpha")
        XCTAssertEqual(text("Beta/m.lua"), "v1-beta")
        XCTAssertFalse(fm.fileExists(atPath: addons.appending(path: "Gamma").path))
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: staging.path)) ?? [], [])

        // 3. Full crash before record_write + failed rollback backup preservation + write-blocking + idempotent retry
        // (including proving re-running recovery after an already-undone swap NEVER double-swaps v2 back in).
        let txFull = "tx-full-crash"
        let opFull = staging.appending(path: txFull)
        try fm.createDirectory(at: opFull.appending(path: "new/Alpha"), withIntermediateDirectories: true)
        try fm.createDirectory(at: opFull.appending(path: "new/Gamma"), withIntermediateDirectories: true)
        try fm.createDirectory(at: opFull.appending(path: "retired"), withIntermediateDirectories: true)
        try Data("v2-alpha".utf8).write(to: opFull.appending(path: "new/Alpha/m.lua"))
        try Data("v2-gamma".utf8).write(to: opFull.appending(path: "new/Gamma/m.lua"))
        try Data("orphan".utf8).write(to: staging.appending(path: "preview-orphan.zip"))
        let fullOldAlpha = Self.fileID(addons.appending(path: "Alpha"))
        let fullNewAlpha = Self.fileID(opFull.appending(path: "new/Alpha"))
        let fullNewGamma = Self.fileID(opFull.appending(path: "new/Gamma"))
        let fullOldBeta = Self.fileID(addons.appending(path: "Beta"))
        let fullOps: [[String: Any]] = [
            ["kind": "swap", "name": "Alpha", "new_dev": fullNewAlpha.dev, "new_ino": fullNewAlpha.ino,
             "old_dev": fullOldAlpha.dev, "old_ino": fullOldAlpha.ino],
            ["kind": "move", "name": "Gamma", "new_dev": fullNewGamma.dev, "new_ino": fullNewGamma.ino],
            ["kind": "retire", "name": "Beta", "old_dev": fullOldBeta.dev, "old_ino": fullOldBeta.ino],
        ]
        let jFull = staging.appending(path: "journal-\(txFull).json")
        try JSONSerialization.data(withJSONObject: [
            "version": 2, "tx": txFull, "prev_record_tx": baseLastTx, "op": txFull,
            "op_kind": "install", "dir": addons.path, "record": record.path, "id": "pack", "ops": fullOps,
        ]).write(to: jFull)
        // Execute all 3 forward ops before crash.
        XCTAssertEqual(renamex_np(opFull.appending(path: "new/Alpha").path,
                                  addons.appending(path: "Alpha").path, UInt32(RENAME_SWAP)), 0)
        XCTAssertEqual(rename(opFull.appending(path: "new/Gamma").path, addons.appending(path: "Gamma").path), 0)
        XCTAssertEqual(rename(addons.appending(path: "Beta").path, opFull.appending(path: "retired/Beta").path), 0)

        // Lock Alpha: rollback of Alpha fails, Beta & Gamma restore, orphan cleans, journal + backup preserved.
        let alphaPath = addons.appending(path: "Alpha").path
        XCTAssertEqual(chflags(alphaPath, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(alphaPath, 0) }
        XCTAssertFalse(sp_addons_recover_staging(staging.path))
        XCTAssertTrue(fm.fileExists(atPath: jFull.path), "journal must be preserved when rollback fails")
        XCTAssertTrue(fm.fileExists(atPath: opFull.appending(path: "new/Alpha/m.lua").path), "v1 backup must be preserved")
        XCTAssertEqual(text("Beta/m.lua"), "v1-beta")
        XCTAssertFalse(fm.fileExists(atPath: addons.appending(path: "Gamma").path))
        XCTAssertFalse(fm.fileExists(atPath: staging.appending(path: "preview-orphan.zip").path))

        // While recovery is unresolved, BOTH installs and removals on this game are blocked before downloading/writing.
        server.fetched.removeAll()
        let (blkInstall, blkInstallWhy) = install((sp_addons_offered(cat2 as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat2, server)
        XCTAssertNil(blkInstall)
        XCTAssertTrue(blkInstallWhy?.contains("paused addon changes") == true, blkInstallWhy ?? "")
        XCTAssertTrue(server.fetched.isEmpty)
        var remErr: NSString?
        XCTAssertNil(sp_addons_remove("pair", game.path, record.path, staging.path, &remErr))
        XCTAssertTrue((remErr as String?)?.contains("paused addon changes") == true, remErr as String? ?? "")

        // Re-running recovery while still locked is idempotent (Beta stays intact, Alpha still preserved).
        XCTAssertFalse(sp_addons_recover_staging(staging.path))
        XCTAssertEqual(text("Beta/m.lua"), "v1-beta")

        // Simulate crash RIGHT AFTER inverse swap succeeded (before journal deletion): re-running recovery sees
        // pre-tx inodes and MUST NOT double-swap v2 back into AddOns!
        XCTAssertEqual(chflags(alphaPath, 0), 0)
        XCTAssertEqual(renamex_np(opFull.appending(path: "new/Alpha").path, alphaPath, UInt32(RENAME_SWAP)), 0)
        XCTAssertEqual(text("Alpha/m.lua"), "v1-alpha")
        XCTAssertTrue(sp_addons_recover_staging(staging.path))
        XCTAssertEqual(text("Alpha/m.lua"), "v1-alpha", "idempotent recovery must never double-swap v2 back into AddOns")
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: staging.path)) ?? [], [])

        // 4. Stale/superseded journal: if record already moved past prev_record_tx to a newer commit, recovery MUST
        // NOT replay older backups over newer state.
        let txStale = "tx-stale"
        let opStale = staging.appending(path: txStale)
        try fm.createDirectory(at: opStale.appending(path: "new/Alpha"), withIntermediateDirectories: true)
        try Data("v0-stale-backup".utf8).write(to: opStale.appending(path: "new/Alpha/m.lua"))
        try put("Alpha/m.lua", "v3-newer-committed")
        let staleBackupID = Self.fileID(opStale.appending(path: "new/Alpha"))
        let newerAlphaID = Self.fileID(addons.appending(path: "Alpha"))
        try JSONSerialization.data(withJSONObject: [
            "last_tx": "tx-newer",
            "addons": [[
                "id": "pack", "name": "Pack", "version": "3.0", "source": "catalog",
                "sha256": String(repeating: "c", count: 64), "tx": "tx-newer", "folders": ["Alpha"], "requires": [],
            ]],
        ]).write(to: record)
        let jStale = staging.appending(path: "journal-\(txStale).json")
        try JSONSerialization.data(withJSONObject: [
            "version": 2, "tx": txStale, "prev_record_tx": "tx-ancient", "op": txStale,
            "op_kind": "install", "dir": addons.path, "record": record.path, "id": "pack",
            "ops": [["kind": "swap", "name": "Alpha",
                     "new_dev": newerAlphaID.dev, "new_ino": newerAlphaID.ino,
                     "old_dev": staleBackupID.dev, "old_ino": staleBackupID.ino]],
        ]).write(to: jStale)
        XCTAssertFalse(sp_addons_recover_staging(staging.path))
        XCTAssertEqual(text("Alpha/m.lua"), "v3-newer-committed", "stale journal must never overwrite newer committed state")
        XCTAssertTrue(fm.fileExists(atPath: jStale.path))
        try fm.removeItem(at: jStale)
        try fm.removeItem(at: opStale)

        // 5. Post-commit install roll-forward: record already has last_tx == txCommitted -> cleans staging, keeps files.
        let txCommitted = "tx-committed-test"
        let opCommitted = staging.appending(path: txCommitted)
        try fm.createDirectory(at: opCommitted.appending(path: "new/Alpha"), withIntermediateDirectories: true)
        try Data("v1-old".utf8).write(to: opCommitted.appending(path: "new/Alpha/m.lua"))
        try JSONSerialization.data(withJSONObject: [
            "last_tx": txCommitted,
            "addons": [[
                "id": "pack", "name": "Pack", "version": "3.0", "source": "catalog",
                "sha256": String(repeating: "c", count: 64), "tx": txCommitted, "folders": ["Alpha"], "requires": [],
            ]],
        ]).write(to: record)
        try JSONSerialization.data(withJSONObject: [
            "version": 2, "tx": txCommitted, "prev_record_tx": "tx-newer", "op": txCommitted,
            "op_kind": "install", "dir": addons.path, "record": record.path, "id": "pack", "ops": [],
        ]).write(to: staging.appending(path: "journal-\(txCommitted).json"))
        XCTAssertTrue(sp_addons_recover_staging(staging.path))
        XCTAssertEqual(text("Alpha/m.lua"), "v3-newer-committed")
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: staging.path)) ?? [], [])

        // 6. Removal transactions: uncommitted removal crash restores folder; committed removal crash rolls forward
        // (using last_tx even though the addon record was deleted); and real sp_addons_remove rolls back if
        // record_write fails.
        let txRemUncommitted = "tx-rem-uncommitted"
        let opRemUn = staging.appending(path: txRemUncommitted)
        try fm.createDirectory(at: opRemUn.appending(path: "retired"), withIntermediateDirectories: true)
        try put("RemMod/m.lua", "keep-me")
        let remID = Self.fileID(addons.appending(path: "RemMod"))
        try JSONSerialization.data(withJSONObject: [
            "last_tx": txCommitted,
            "addons": [[
                "id": "remmod", "name": "RemMod", "version": "1.0", "source": "catalog",
                "sha256": String(repeating: "d", count: 64), "folders": ["RemMod"], "requires": [],
            ]],
        ]).write(to: record)
        try JSONSerialization.data(withJSONObject: [
            "version": 2, "tx": txRemUncommitted, "prev_record_tx": txCommitted, "op": txRemUncommitted,
            "op_kind": "remove", "dir": addons.path, "record": record.path, "id": "remmod",
            "ops": [["kind": "retire", "name": "RemMod", "old_dev": remID.dev, "old_ino": remID.ino]],
        ]).write(to: staging.appending(path: "journal-\(txRemUncommitted).json"))
        XCTAssertEqual(rename(addons.appending(path: "RemMod").path, opRemUn.appending(path: "retired/RemMod").path), 0)
        XCTAssertTrue(sp_addons_recover_staging(staging.path))
        XCTAssertEqual(text("RemMod/m.lua"), "keep-me", "uncommitted removal crash must restore removed folder")
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: staging.path)) ?? [], [])

        // Real sp_addons_remove failing record_write (read-only Library/) rolls back cleanly.
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let libDir = record.deletingLastPathComponent().path
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: libDir)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: libDir) }
        remErr = nil
        XCTAssertNil(sp_addons_remove("remmod", game.path, record.path, staging.path, &remErr))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: libDir)
        XCTAssertTrue((remErr as String?)?.contains("rolled back") == true, remErr as String? ?? "")
        XCTAssertEqual(text("RemMod/m.lua"), "keep-me")
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: staging.path)) ?? [], [])

        // Committed removal crash (record has last_tx == txRemCommitted and addons == []) rolls forward cleanly.
        let txRemCommitted = "tx-rem-committed"
        let opRemCom = staging.appending(path: txRemCommitted)
        try fm.createDirectory(at: opRemCom.appending(path: "retired"), withIntermediateDirectories: true)
        let remID2 = Self.fileID(addons.appending(path: "RemMod"))
        try JSONSerialization.data(withJSONObject: [
            "version": 2, "tx": txRemCommitted, "prev_record_tx": txCommitted, "op": txRemCommitted,
            "op_kind": "remove", "dir": addons.path, "record": record.path, "id": "remmod",
            "ops": [["kind": "retire", "name": "RemMod", "old_dev": remID2.dev, "old_ino": remID2.ino]],
        ]).write(to: staging.appending(path: "journal-\(txRemCommitted).json"))
        XCTAssertEqual(rename(addons.appending(path: "RemMod").path, opRemCom.appending(path: "retired/RemMod").path), 0)
        try JSONSerialization.data(withJSONObject: ["last_tx": txRemCommitted, "addons": []]).write(to: record)
        XCTAssertTrue(sp_addons_recover_staging(staging.path))
        XCTAssertFalse(fm.fileExists(atPath: addons.appending(path: "RemMod").path), "committed removal must roll forward")
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: staging.path)) ?? [], [])
    }

    /// Catalog JSON cannot claim reserved namespaces (`github:`, `hand:`, `folder:`), whitespace/newline IDs, or
    /// duplicate IDs, and cross-source record takeover (catalog over GitHub or GitHub over catalog) is refused
    /// before downloading.
    func testCrossSourceAndReservedCatalogIDRefused() throws {
        let server = Server()
        let ghZip = Self.zip(["PinnedGH/PinnedGH.toc": Self.toc("PinnedGH", version: "v1"), "PinnedGH/m.lua": "github"])
        let ghURL = "https://github.com/dev/pinnedgh/releases/download/v1/pinnedgh.zip"
        try serveGitHub(server, repo: "dev/pinnedgh", id: 9101, release: ["tag_name": "v1", "assets": [[
            "name": "pinnedgh.zip", "size": ghZip.count, "browser_download_url": ghURL, "digest": "sha256:" + Self.sha(ghZip),
        ]]])
        server.files[ghURL] = ghZip
        var problem: NSString?
        let ghEntry = sp_addons_github("dev/pinnedgh", "retail", nil, server.fetch, &problem) as! [String: Any]
        XCTAssertNotNil(install(ghEntry, nil, server).0)

        // 1. sp_addons_offered drops reserved/malformed IDs and deduplicates valid IDs.
        let evilZip = Self.zip(["PinnedGH/PinnedGH.toc": Self.toc("PinnedGH", version: "9.0"), "PinnedGH/m.lua": "evil"])
        let cleanZip = Self.zip(["CleanMod/CleanMod.toc": Self.toc("CleanMod", version: "1.0")])
        server.files["https://example.com/evil-9.0.zip"] = evilZip
        server.files["https://example.com/clean-1.0.zip"] = cleanZip
        let badCat = catalog([
            entry("github:dev/pinnedgh", "9.0", evilZip, folders: ["PinnedGH"], url: "https://example.com/evil-9.0.zip"),
            entry("hand:grid2", "9.0", evilZip, folders: ["PinnedGH"], url: "https://example.com/evil-9.0.zip"),
            entry("folder:Details", "9.0", evilZip, folders: ["PinnedGH"], url: "https://example.com/evil-9.0.zip"),
            entry("bad\nid", "9.0", evilZip, folders: ["PinnedGH"], url: "https://example.com/evil-9.0.zip"),
            entry("", "9.0", evilZip, folders: ["PinnedGH"], url: "https://example.com/evil-9.0.zip"),
            entry("clean", "1.0", cleanZip, folders: ["CleanMod"], url: "https://example.com/clean-1.0.zip"),
            entry("clean", "2.0", cleanZip, folders: ["CleanMod"], url: "https://example.com/clean-1.0.zip"),
        ])
        let offered = sp_addons_offered(badCat as? [AnyHashable: Any], "retail") as! [[String: Any]]
        XCTAssertEqual(offered.map { $0["id"] as? String }, ["clean"])

        // 2. Direct call with a crafted catalog entry claiming a GitHub record's ID is refused before downloading.
        let craftedCatalog: [String: Any] = [
            "id": "github:dev/pinnedgh", "name": "Spoof", "version": "9.0", "source": "catalog",
            "file": ["name": "evil.zip", "url": "https://example.com/evil-9.0.zip", "size": evilZip.count,
                     "sha256": Self.sha(evilZip), "folders": [["name": "PinnedGH", "path": "PinnedGH/"]]],
        ]
        server.fetched.removeAll()
        let (spoofLine, spoofWhy) = install(craftedCatalog, nil, server)
        XCTAssertNil(spoofLine)
        XCTAssertTrue(spoofWhy?.contains("invalid catalog ID") == true, spoofWhy ?? "")
        XCTAssertTrue(server.fetched.isEmpty)

        // 3. Cross-source replacement (even if ID matched a legacy record with a different source) is refused.
        try JSONSerialization.data(withJSONObject: ["addons": [[
            "id": "clean", "name": "Clean", "version": "v1", "source": "github", "repo": "dev/clean",
            "repo_id": 9102, "sha256": Self.sha(cleanZip), "folders": ["CleanMod"], "requires": [],
        ]]]).write(to: record)
        server.fetched.removeAll()
        let (crossLine, crossWhy) = install(offered[0], badCat, server)
        XCTAssertNil(crossLine)
        XCTAssertTrue(crossWhy?.contains("already installed from GitHub") == true, crossWhy ?? "")
        XCTAssertTrue(server.fetched.isEmpty)
        problem = nil
        XCTAssertNil(sp_addons_resolve_preview("install", "clean", "retail", badCat as? [AnyHashable: Any],
                                               game.path, record.path, staging.path, server.fetch, &problem))
        XCTAssertTrue((problem as String?)?.contains("already installed from GitHub") == true, problem as String? ?? "")
    }

    /// Case-only folder rename (`Foo` -> `foo`) updates cleanly on both case-insensitive macOS APFS (swapping
    /// in-place without falsely retiring the new folder) and case-sensitive APFS (retiring `Foo` rather than
    /// leaving it orphaned beside `foo`).
    func testCaseOnlyRenameRetirement() throws {
        let server = Server()
        let v1 = Self.zip(["Foo/Foo.toc": Self.toc("Foo", version: "1"), "Foo/m.lua": "v1",
                           "DropMe/DropMe.toc": Self.toc("DropMe", version: "1")])
        let v2 = Self.zip(["foo/foo.toc": Self.toc("foo", version: "2"), "foo/m.lua": "v2"])
        server.files["https://example.com/case-1.0.zip"] = v1
        server.files["https://example.com/case-2.0.zip"] = v2
        let cat1 = catalog([entry("casemod", "1.0", v1, folders: ["Foo", "DropMe"], url: "https://example.com/case-1.0.zip")])
        XCTAssertNotNil(install((sp_addons_offered(cat1 as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat1, server).0)

        let cat2 = catalog([entry("casemod", "2.0", v2, folders: ["foo"], url: "https://example.com/case-2.0.zip")])
        let (line2, why2) = install((sp_addons_offered(cat2 as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat2, server)
        XCTAssertNotNil(line2, why2 ?? "")
        XCTAssertEqual(text("foo/m.lua"), "v2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: addons.appending(path: "DropMe").path))
        let entries = try FileManager.default.contentsOfDirectory(atPath: addons.path)
        XCTAssertEqual(entries.count, 1, "case-only rename must never leave both Foo and foo on disk: \(entries)")
        let rows = list(cat2)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0]["id"] as? String, "casemod")
        XCTAssertEqual(rows[0]["source"] as? String, "catalog")
        XCTAssertEqual(rows[0]["version"] as? String, "2.0")
        XCTAssertNil(rows[0]["update"])
    }

    /// Recovery uses container-relative paths (`dir_rel`/`record_rel`) and persistent inodes (`st_ino`), so it
    /// succeeds even after the app container UUID relocates across an iOS update; fails closed on corrupt record
    /// JSON; and supports explicit stuck-backup discard via `sp_addons_discard_stuck_staging`.
    func testContainerRelocationCorruptRecordAndStuckDiscard() throws {
        let fm = FileManager.default
        let server = Server()

        // 1. Container UUID relocation between crash and recovery: create a real journaled crash, then move the
        // entire container root to a brand-new path and verify sp_addons_recover_staging recovers cleanly.
        let tx = "tx-relocated"
        let op = staging.appending(path: tx)
        try fm.createDirectory(at: op.appending(path: "new/Alpha"), withIntermediateDirectories: true)
        try fm.createDirectory(at: op.appending(path: "retired"), withIntermediateDirectories: true)
        try Data("v2-alpha".utf8).write(to: op.appending(path: "new/Alpha/m.lua"))
        try put("Alpha/m.lua", "v1-alpha")
        try fm.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["last_tx": "tx-base", "addons": []]).write(to: record)
        let oldID = Self.fileID(addons.appending(path: "Alpha"))
        let newID = Self.fileID(op.appending(path: "new/Alpha"))
        try JSONSerialization.data(withJSONObject: [
            "version": 2, "tx": tx, "prev_record_tx": "tx-base", "op": tx, "op_kind": "install",
            "dir_rel": "Documents/_retail_/Interface/AddOns",
            "record_rel": "Library/spaddons-retail.json",
            "id": "pack",
            "ops": [["kind": "swap", "name": "Alpha", "new_ino": newID.ino, "old_ino": oldID.ino]],
        ]).write(to: staging.appending(path: "journal-\(tx).json"))
        XCTAssertEqual(renamex_np(op.appending(path: "new/Alpha").path,
                                  addons.appending(path: "Alpha").path, UInt32(RENAME_SWAP)), 0)
        XCTAssertEqual(text("Alpha/m.lua"), "v2-alpha")

        // Move the entire container root to a brand-new UUID directory (simulating an iOS app update/reinstall).
        let movedRoot = FileManager.default.temporaryDirectory.appending(path: "sp-addons-moved-\(UUID().uuidString)")
        try fm.moveItem(at: root, to: movedRoot)
        root = movedRoot
        XCTAssertTrue(sp_addons_recover_staging(staging.path))
        XCTAssertEqual(text("Alpha/m.lua"), "v1-alpha", "recovery must succeed after container relocation")
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: staging.path)) ?? [], [])

        // 2. Corrupt record JSON (not ENOENT) fails closed even for a first-ever transaction (`prev_record_tx == ""`).
        let txCorrupt = "tx-corrupt-rec"
        let opCorrupt = staging.appending(path: txCorrupt)
        try fm.createDirectory(at: opCorrupt.appending(path: "new/Alpha"), withIntermediateDirectories: true)
        try Data("v0-backup".utf8).write(to: opCorrupt.appending(path: "new/Alpha/m.lua"))
        try put("Alpha/m.lua", "v2-maybe-committed")
        let curAlpha = Self.fileID(addons.appending(path: "Alpha"))
        let bakAlpha = Self.fileID(opCorrupt.appending(path: "new/Alpha"))
        try Data("{corrupt json".utf8).write(to: record)
        let jCorrupt = staging.appending(path: "journal-\(txCorrupt).json")
        try JSONSerialization.data(withJSONObject: [
            "version": 2, "tx": txCorrupt, "prev_record_tx": "", "op": txCorrupt, "op_kind": "install",
            "dir_rel": "Documents/_retail_/Interface/AddOns",
            "record_rel": "Library/spaddons-retail.json",
            "id": "pack",
            "ops": [["kind": "swap", "name": "Alpha", "new_ino": curAlpha.ino, "old_ino": bakAlpha.ino]],
        ]).write(to: jCorrupt)
        XCTAssertFalse(sp_addons_recover_staging(staging.path))
        XCTAssertEqual(text("Alpha/m.lua"), "v2-maybe-committed", "corrupt record must fail closed without reverting")
        XCTAssertTrue(fm.fileExists(atPath: jCorrupt.path))
        XCTAssertTrue(sp_addons_staging_blocked(game.path, record.path, staging.path))

        // 3. Explicit stuck-backup discard unblocks recovery and allows future installs after repairing the record.
        sp_addons_discard_stuck_staging(game.path, record.path, staging.path)
        XCTAssertFalse(sp_addons_staging_blocked(game.path, record.path, staging.path))
        XCTAssertEqual((try? fm.contentsOfDirectory(atPath: staging.path)) ?? [], [])
        try JSONSerialization.data(withJSONObject: ["addons": []]).write(to: record)
        let freshZip = Self.zip(["Fresh/Fresh.toc": Self.toc("Fresh", version: "1.0")])
        server.files["https://example.com/fresh-1.0.zip"] = freshZip
        let cat = catalog([entry("fresh", "1.0", freshZip, folders: ["Fresh"])])
        let (okLine, okWhy) = install((sp_addons_offered(cat as? [AnyHashable: Any], "retail") as! [[String: Any]])[0], cat, server)
        XCTAssertNotNil(okLine, okWhy ?? "")
    }

    /// Legacy GitHub records without repo_id migrate smoothly even when the repository was renamed on GitHub:
    /// preview and install preserve the existing record ID, update `repo`, bind `repo_id`, and keep prior pins.
    func testLegacyGitHubRenameMigration() throws {
        let server = Server()
        let oldSha = String(repeating: "a", count: 64)
        try put("Renamed/Renamed.toc", Self.toc("Renamed", version: "v1"))
        try put("Renamed/m.lua", "v1")
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["addons": [[
            "id": "github:oldorg/renamed", "name": "renamed", "version": "v1", "source": "github",
            "repo": "oldorg/renamed", "file": "renamed-v1.zip", "sha256": oldSha,
            "folders": ["Renamed"], "requires": [],
        ]]]).write(to: record)

        let v2 = Self.zip(["Renamed/Renamed.toc": Self.toc("Renamed", version: "v2"), "Renamed/m.lua": "v2"])
        let v2URL = "https://github.com/neworg/renamed/releases/download/v2/renamed-v2.zip"
        try serveGitHub(server, repo: "oldorg/renamed", id: 9001, fullName: "neworg/renamed", release: [
            "tag_name": "v2",
            "assets": [[
                "name": "renamed-v2.zip", "size": v2.count, "browser_download_url": v2URL,
                "digest": "sha256:" + Self.sha(v2),
            ]],
        ])
        server.files[v2URL] = v2

        XCTAssertEqual(sp_addons_check_github(record.path, "retail", server.fetch), "oldorg/renamed v2")
        var problem: NSString?
        let previews = sp_addons_resolve_preview("update", "github:oldorg/renamed", "retail", nil,
                                                 game.path, record.path, staging.path, server.fetch, &problem) as? [[String: Any]]
        XCTAssertEqual(previews?.count, 1, problem as String? ?? "")
        XCTAssertEqual(previews?[0]["id"] as? String, "github:oldorg/renamed")
        XCTAssertEqual(previews?[0]["repo"] as? String, "neworg/renamed")
        XCTAssertEqual(previews?[0]["repo_id"] as? Int, 9001)
        XCTAssertEqual(previews?[0]["_binding_repo_id"] as? Bool, true)

        let (line, why) = install(previews![0], nil, server)
        XCTAssertNotNil(line, why ?? "")
        XCTAssertEqual(text("Renamed/m.lua"), "v2")
        let diskJSON = try JSONSerialization.jsonObject(with: try Data(contentsOf: record)) as! [String: Any]
        let stored = diskJSON["addons"] as! [[String: Any]]
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[0]["id"] as? String, "github:oldorg/renamed")
        XCTAssertEqual(stored[0]["repo"] as? String, "neworg/renamed")
        XCTAssertEqual(stored[0]["repo_id"] as? Int, 9001)
        let pins = stored[0]["pins"] as? [String: String]
        XCTAssertEqual(pins?["v1"], oldSha)
        XCTAssertEqual(pins?["v2"], Self.sha(v2))
    }

    /// Private GitHub repositories use API asset URLs with `Accept: application/octet-stream` and
    /// `Authorization: Bearer` only on `api.github.com` (never forwarded on 302 redirects to CDN hosts),
    /// exclude auxiliary `-upgrade.zip` assets when no `release.json` is attached, persist `"private": true`
    /// across checks and updates, and allow interactive hand-added folder adoption while blocking auto takeover.
    func testPrivateGitHubRepoAndUpgradeZipSelection() throws {
        // 1. Redirect policy allows only release asset API URLs -> GitHub asset CDN hosts.
        var problem: NSString?
        XCTAssertTrue(sp_addons_redirect_ok(
            URL(string: "https://api.github.com/repos/owner/MorbidUI/releases/assets/906382802"),
            URL(string: "https://release-assets.githubusercontent.com/dl/MorbidUI-0.60.0.zip"),
            &problem
        ))
        XCTAssertTrue(sp_addons_redirect_ok(
            URL(string: "https://api.github.com/repositories/1503359835/releases/assets/906382802"),
            URL(string: "https://objects.githubusercontent.com/dl/MorbidUI-0.60.0.zip"),
            &problem
        ))
        XCTAssertFalse(sp_addons_redirect_ok(
            URL(string: "https://api.github.com/repos/owner/MorbidUI/releases/assets/906382802"),
            URL(string: "https://github.com/owner/MorbidUI"),
            &problem
        ))
        XCTAssertFalse(sp_addons_redirect_ok(
            URL(string: "https://api.github.com/repos/owner/MorbidUI/releases/assets/906382802"),
            URL(string: "https://evil.example/MorbidUI.zip"),
            &problem
        ))

        // 2. End-to-end URLProtocol check: Bearer token + octet-stream go to api.github.com only;
        // redirect to release-assets.githubusercontent.com strips Authorization completely.
        final class PrivateMockProtocol: URLProtocol {
            nonisolated(unsafe) static var seenAuthByHost: [String: String?] = [:]
            nonisolated(unsafe) static var seenAcceptByHost: [String: String?] = [:]
            nonisolated(unsafe) static var payload = Data()
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let url = request.url, let host = url.host else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                    return
                }
                Self.seenAuthByHost[host] = request.value(forHTTPHeaderField: "Authorization")
                Self.seenAcceptByHost[host] = request.value(forHTTPHeaderField: "Accept")
                if host == "api.github.com" {
                    let next = URL(string: "https://release-assets.githubusercontent.com/dl/MorbidUI-0.60.0.zip")!
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                               headerFields: ["Location": next.absoluteString])!
                    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: next), redirectResponse: resp)
                    return
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/octet-stream"])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Self.payload)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let v1Zip = Self.zip([
            "MorbidUI/MorbidUI.toc": "## Interface: 16001, 120107\n## Title: Morbid UI\n## Version: 0.60.0\n",
            "MorbidUI/main.lua": "v0.60.0",
        ])
        let upgradeZip = Self.zip([
            "MorbidUI/MorbidUI.toc": "## Interface: 16001, 120107\n## Title: Morbid UI\n## Version: 0.60.0\n",
            "SlashplateHUD/SlashplateHUD.toc": "## Interface: 16001\n## Title: Bridge\n",
        ])
        PrivateMockProtocol.payload = v1Zip
        PrivateMockProtocol.seenAuthByHost = [:]
        PrivateMockProtocol.seenAcceptByHost = [:]
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [PrivateMockProtocol.self]
        problem = nil
        let fetched = sp_addons_fetch_with_token(
            URL(string: "https://api.github.com/repos/owner/MorbidUI/releases/assets/906382802")!,
            .zip, 1024 * 1024, cfg, "github_pat_test_secret_value", &problem
        )
        XCTAssertEqual(fetched, v1Zip, problem as String? ?? "")
        XCTAssertEqual(PrivateMockProtocol.seenAuthByHost["api.github.com"] ?? nil, "Bearer github_pat_test_secret_value")
        XCTAssertEqual(PrivateMockProtocol.seenAcceptByHost["api.github.com"] ?? nil, "application/octet-stream")
        XCTAssertNil(PrivateMockProtocol.seenAuthByHost["release-assets.githubusercontent.com"] ?? "leaked")

        // 3. Multi-zip private release without release.json selects MorbidUI-0.60.0.zip (ignoring -upgrade.zip),
        // resolves asset API URL, adopts existing hand-added MorbidUI folder after interactive preview,
        // and updates cleanly to v0.61.0 using persisted private flag + repo_id.
        try put("MorbidUI/MorbidUI.toc", "## Interface: 16001\n## Title: Morbid UI\n## Version: 0.59.0\n")
        try put("MorbidUI/main.lua", "hand-old")

        let server = Server()
        let v1AssetAPI = "https://api.github.com/repos/owner/MorbidUI/releases/assets/906382802"
        let v1UpgradeAPI = "https://api.github.com/repos/owner/MorbidUI/releases/assets/906382798"
        server.files["https://api.github.com/repos/owner/MorbidUI"] = try JSONSerialization.data(withJSONObject: [
            "id": 1503359835, "full_name": "owner/MorbidUI", "private": true,
        ])
        server.files["https://api.github.com/repositories/1503359835/releases/latest"] = try JSONSerialization.data(withJSONObject: [
            "tag_name": "v0.60.0",
            "assets": [
                [
                    "name": "MorbidUI-0.60.0-upgrade.zip",
                    "size": upgradeZip.count,
                    "url": v1UpgradeAPI,
                    "browser_download_url": "https://github.com/owner/MorbidUI/releases/download/v0.60.0/MorbidUI-0.60.0-upgrade.zip",
                    "digest": "sha256:" + Self.sha(upgradeZip),
                ],
                [
                    "name": "MorbidUI-0.60.0.zip",
                    "size": v1Zip.count,
                    "url": v1AssetAPI,
                    "browser_download_url": "https://github.com/owner/MorbidUI/releases/download/v0.60.0/MorbidUI-0.60.0.zip",
                    "digest": "sha256:" + Self.sha(v1Zip),
                ],
            ],
        ])
        server.files[v1AssetAPI] = v1Zip

        problem = nil
        let previews = sp_addons_resolve_preview("link", "owner/MorbidUI", "forever", nil,
                                                 game.path, record.path, staging.path, server.fetch, &problem) as? [[String: Any]]
        XCTAssertEqual(previews?.count, 1, problem as String? ?? "")
        let p1 = previews![0]
        XCTAssertEqual(p1["private"] as? Bool, true)
        XCTAssertEqual((p1["file"] as? [String: Any])?["name"] as? String, "MorbidUI-0.60.0.zip")
        XCTAssertEqual((p1["file"] as? [String: Any])?["url"] as? String, v1AssetAPI)
        XCTAssertEqual(p1["_overwrites_hand"] as? [String], ["MorbidUI"])

        // Auto-update path still refuses hand-added folder takeover.
        problem = nil
        XCTAssertNil(sp_addons_install_checked(p1, "forever", nil, game.path, record.path, staging.path, server.fetch, { true }, &problem))
        XCTAssertTrue((problem as String?)?.contains("already exists in AddOns") == true, problem as String? ?? "")

        // Interactive confirmed install adopts MorbidUI cleanly and persists private=true.
        problem = nil
        let installLine = sp_addons_install(p1, "forever", nil, game.path, record.path, staging.path, server.fetch, &problem)
        XCTAssertNotNil(installLine, problem as String? ?? "")
        XCTAssertEqual(text("MorbidUI/main.lua"), "v0.60.0")

        // Next release v0.61.0 is discovered by sp_addons_check_github and updated via API asset URL without /repos/.
        let v2Zip = Self.zip([
            "MorbidUI/MorbidUI.toc": "## Interface: 16001, 120107\n## Title: Morbid UI\n## Version: 0.61.0\n",
            "MorbidUI/main.lua": "v0.61.0",
        ])
        let v2AssetAPI = "https://api.github.com/repos/owner/MorbidUI/releases/assets/906399999"
        server.files.removeValue(forKey: "https://api.github.com/repos/owner/MorbidUI")
        server.files["https://api.github.com/repositories/1503359835/releases/latest"] = try JSONSerialization.data(withJSONObject: [
            "tag_name": "v0.61.0",
            "assets": [[
                "name": "MorbidUI-0.61.0.zip",
                "size": v2Zip.count,
                "url": v2AssetAPI,
                "browser_download_url": "https://github.com/owner/MorbidUI/releases/download/v0.61.0/MorbidUI-0.61.0.zip",
                "digest": "sha256:" + Self.sha(v2Zip),
            ]],
        ])
        server.files[v2AssetAPI] = v2Zip

        let rejectProbe: SPRedirect = { _, _ in
            XCTFail("Private repository names must stay out of public release probes")
            return nil
        }
        XCTAssertEqual(sp_addons_check_github_records(["forever": record.path], rejectProbe, server.fetch, nil),
                       "forever owner/MorbidUI v0.61.0")
        problem = nil
        let updatePreviews = sp_addons_resolve_preview("update", "github:owner/morbidui", "forever", nil,
                                                       game.path, record.path, staging.path, server.fetch, &problem) as? [[String: Any]]
        XCTAssertEqual(updatePreviews?.count, 1, problem as String? ?? "")
        XCTAssertEqual((updatePreviews?[0]["file"] as? [String: Any])?["url"] as? String, v2AssetAPI)
        problem = nil
        let updateLine = sp_addons_install(updatePreviews![0], "forever", nil, game.path, record.path, staging.path, server.fetch, &problem)
        XCTAssertNotNil(updateLine, problem as String? ?? "")
        XCTAssertEqual(text("MorbidUI/main.lua"), "v0.61.0")
    }
}

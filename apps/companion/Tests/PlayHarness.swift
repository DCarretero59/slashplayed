import XCTest

/// Play as the app runs it (Pipeline), against devices, a Mac install, Xcode's accounts, and Blizzard's
/// services that are all made up here: folders behind fake-devicectl.c, and BlizzardCDNTests' CDN. Nothing
/// of this Mac's (its Library, its accounts, a paired device) is read or written, and no Blizzard file.
@MainActor
class PlayHarness: XCTestCase {
    /// This process's own: the companion's temporary files are named by them.
    nonisolated static let phone = "FAKE-PHONE-\(owner)", tablet = "FAKE-TABLET-\(owner)"
    /// Set in a second process that is the companion of a test in another one (playUntilKilled): its folder and pid.
    nonisolated static let joined = ProcessInfo.processInfo.environment["SP_PLAY_ROOT"]
    private nonisolated static let owner = ProcessInfo.processInfo.environment["SP_PLAY_PID"] ?? "\(getpid())"
    private(set) var root: URL!
    private(set) var pipeline: Pipeline!
    private let cdn = BlizzardCDNTests.FakeCDN()
    private var restore: [() -> Void] = []
    /// What retryingDrops reported (the wireless drop hints go by it).
    let drops = Locked<[Device.DropEvent.Phase]>([])
    nonisolated(unsafe) private static var defaults: Defaults?
    /// The Plays of this test: each one's calls, and the log it left (the next one empties it).
    private var history: [String] = []
    private var reports = 0

    /// The app's settings, which can go on giving back what they had, whatever is written, as the real ones can for a
    /// moment (GameFiles.CopyJournal.Store).
    final class Defaults: TestDefaults, @unchecked Sendable {
        private let old = Locked<[String: Any]?>(nil)
        func readOld(_ on: Bool) { old.value = on ? dictionaryRepresentation() : nil }
        override func data(forKey key: String) -> Data? { if let old = old.value { old[key] as? Data } else { super.data(forKey: key) } }
    }
    /// From now on the copy journal's settings read as they are now, or as they were last written again.
    func readOldJournal(_ on: Bool) { Self.defaults?.readOld(on) }
    /// A client that binds (one import), compiled once.
    private static let clients = Result<[Data], Error> {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sp-play-clients-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        return try (1...2).map { n in
            let source = dir.appending(path: "client\(n).c"), out = dir.appending(path: "client\(n)")
            try "int puts(const char *);\nint main(void) { return puts(\"client \(n)\"); }\n".write(to: source, atomically: true, encoding: .utf8)
            try TestShell.check(ClientAssembly.xcrun, ["clang", "-arch", "arm64", source.path, "-o", out.path], mergingStderr: true)
            return try Data(contentsOf: out)
        }
    }

    /// fake-devicectl.c, compiled once. Each test has a link to it in its devices' folder, which is how it finds them.
    private static let devicectl = Result<URL, Error> {
        let tool = TestIsolation.root.appending(path: "fake-devicectl")
        try TestShell.check(ClientAssembly.xcrun, ["clang", "-arch", "arm64", "-O1", "-Wall", "-Werror", "-framework", "CoreFoundation",
                                                   ClientAssemblyTests.repo.appending(path: "apps/companion/Tests/fake-devicectl.c").path,
                                                   "-o", tool.path], mergingStderr: true)
        return tool
    }

    var home: URL { root.appending(path: "devices") }
    var mac: URL { root.appending(path: "mac") }
    func device(_ path: String, on udid: String = phone) -> URL { home.appending(path: "\(udid)/data/\(path)") }

    override func setUp() async throws {
        // By its real path (/private/var), as listing a folder gives it.
        let temporary = try XCTUnwrap(realpath(NSTemporaryDirectory(), nil))
        defer { free(temporary) }
        root = Self.joined.map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: String(cString: temporary)).appending(path: "sp-play-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        // The app's settings, in a file of this test's, not the run's (TestIsolation): each begins with none.
        Self.defaults = try XCTUnwrap(Defaults(suiteName: root.appending(path: "defaults").path))
        let standard = try XCTUnwrap(class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults")))
        let shared = method_setImplementation(standard, imp_implementationWithBlock({ _ in Self.defaults } as @convention(block) (AnyObject) -> UserDefaults?))
        restore.append { method_setImplementation(standard, shared) }
        let defaults = UserDefaults.standard
        XCTAssertIdentical(defaults, Self.defaults)

        let fake = home.appending(path: "devicectl")
        if Self.joined == nil { try FileManager.default.createSymbolicLink(at: fake, withDestinationURL: Self.devicectl.get()) }
        let (xcrun, retryWait, dropWait, stopWait, log) = (Device.xcrun, Device.retryWait, Device.dropWait, Device.stopWait, Device.log)
        restore.append { (Device.xcrun, Device.retryWait, Device.dropWait, Device.stopWait, Device.log) = (xcrun, retryWait, dropWait, stopWait, log) }
        Device.xcrun = fake.path
        (Device.retryWait, Device.dropWait, Device.stopWait) = (.milliseconds(1), .milliseconds(1), .milliseconds(1))
        let (quietPeriod, quietPoll) = (GameFiles.quietPeriod, GameFiles.quietPoll)
        restore.append { (GameFiles.quietPeriod, GameFiles.quietPoll) = (quietPeriod, quietPoll) }
        // However little this Mac has free.
        let wholeFree = GameStoreCompactor.minWholeFreeBytes
        restore.append { GameStoreCompactor.minWholeFreeBytes = wholeFree }
        GameStoreCompactor.minWholeFreeBytes = 0
        restore.append { Pairing.space = { 900_000_000_000 } }
        let (resources, library) = (Paths.resources, Paths.userLibrary)
        restore.append { (Paths.resources, Paths.userLibrary) = (resources, library) }
        Paths.resources = root.appending(path: "resources")
        Paths.userLibrary = root.appending(path: "Library")
        let (images, fetch, assembler, preferences) = (DeveloperDiskImage.images, ClientBuild.fetch, ClientBuild.assembler, Signing.readPreferences)
        restore.append {
            (DeveloperDiskImage.images, ClientBuild.fetch, ClientBuild.assembler, Signing.readPreferences) = (images, fetch, assembler, preferences)
        }
        let stagingFolder = GameFiles.stagingFolder
        restore.append { GameFiles.stagingFolder = stagingFolder }
        GameFiles.stagingFolder = root.appending(path: "staging")
        let xcodeXcrun = Signing.xcrun
        restore.append { Signing.xcrun = xcodeXcrun }
        Signing.xcrun = "/usr/bin/true"
        DeveloperDiskImage.images = root.appending(path: "images")
        ClientBuild.fetch = cdn.fetch
        ClientBuild.assembler = { device, beforeSigning, _ in
            try await beforeSigning()
            try Self.writeBuild(device)
        }
        Signing.readPreferences = { $0 == "com.apple.dt.Xcode" ? [
            "DVTDeveloperAccountManagerAppleIDLists": ["IDE.Identifiers.Prod": [["identifier": "made-up"]]],
            "IDEProvisioningTeamByIdentifier": ["made-up": [["teamID": "ABCDE12345", "teamName": "Made Up", "isFreeProvisioningTeam": false]]],
        ] : [:] }

        if Self.joined != nil {
            try publish(build: 1)
            return try await openCompanion()
        }
        defaults.set("ABCDE12345", forKey: Signing.teamKey)
        defaults.set(mac.path, forKey: Flavor.installRootKey)
        defaults.set(true, forKey: Device.copyGameFilesSettledKey)

        try write("resources/ios/exports.json", #"{"platform":"ios","libraries":{"/usr/lib/libSystem.B.dylib":{"symbols":["_puts","dyld_stub_binder"]}}}"#)
        let entries = ["Cryptex1,GenericDmg", "Cryptex1,GenericTrustCache", "Cryptex1,CryptexInfoPlist", "Cryptex1,GenericVolume"]
        let ddi = root.appending(path: "images/iOS_DDI")
        for (i, _) in entries.enumerated() { try write("images/iOS_DDI/Restore/file\(i)", "image \(i)") }
        let manifest: [String: Any] = ["BuildIdentities": [["Info": ["Variant": "Developer Disk Image Cryptex"], "Manifest":
            Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($1, ["Info": ["Path": "file\($0)"]]) })]]]
        try (manifest as NSDictionary).write(to: ddi.appending(path: "Restore/BuildManifest.plist"))
        try (["ProductBuildVersion": "27A1", "BuildVersion": "27A1"] as NSDictionary).write(to: ddi.appending(path: "version.plist"))
        try write("devices/bundle-id", Signing.bundleID)

        try publish(build: 1)
        try addDevice(Self.phone, type: "iPhone", model: "iPhone18,1")
        games([.classicEra])
        try installOnMac([.classicEra], build: 1)
        try Self.writeBuild(Device(name: "", udid: "", kind: .iPhone))
        try await openCompanion()
    }

    /// A failure in a test that has played comes with what happened (report): which one it was may never be seen again.
    nonisolated override func record(_ issue: XCTIssue) {
        var issue = issue
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard root != nil, !history.isEmpty, reports < 3 else { return }
                reports += 1
                let attachment = XCTAttachment(string: report())
                attachment.name = "What happened"
                attachment.lifetime = .keepAlways
                issue.add(attachment)
            }
        }
        super.record(issue)
    }

    /// Every Play's calls and log, what this Mac has in the copy journal, in this process and in its settings, and each
    /// file's size and date on the phone and on the Mac. All of it is made up.
    func report() -> String {
        func files(_ folder: URL) -> String {
            let fm = FileManager.default
            return (fm.enumerator(atPath: folder.path)?.compactMap { $0 as? String } ?? []).sorted().compactMap { path in
                guard let a = try? fm.attributesOfItem(atPath: folder.appending(path: path).path), a[.type] as? FileAttributeType == .typeRegular else { return nil }
                return "\(path) \(a[.size] ?? "?") \((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
            }.joined(separator: "\n")
        }
        func journal(_ j: GameFiles.CopyJournal) -> String {
            (["again \(j.again?.timeIntervalSince1970.description ?? "no"), dirty \(j.dirty.sorted())"]
             + [("sent", j.copiedStamps), ("left over", j.leftovers)].flatMap { what, stamps in
                stamps.sorted { $0.key < $1.key }.map { "\(what) \($0.key) \($0.value.size) \($0.value.date.timeIntervalSince1970)" }
             }).joined(separator: "\n")
        }
        let settings = Self.defaults.map { journal(GameFiles.CopyJournal.load(for: Self.phone, defaults: $0)) } ?? ""
        return (history + ["== now \(Date().timeIntervalSince1970)", "== steps\n\(pipeline?.steps.map { "\($0.state) \($0.title): \($0.detail ?? "")" }.joined(separator: "\n") ?? "")",
                           "== log now\n\(pipeline?.log.joined(separator: "\n") ?? "")",
                           "== journal\n\(journal(GameFiles.CopyJournal.Store(udid: Self.phone).load()))", "== journal in the settings\n\(settings)",
                           "== on the phone\n\(files(home.appending(path: "\(Self.phone)/data")))", "== on the Mac\n\(files(mac))"]).joined(separator: "\n\n")
    }

    override func tearDown() async throws {
        pipeline = nil
        restore.reversed().forEach { $0() }
        restore = []
        if Self.joined == nil { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: The Mac

    /// The companion opened, and the device found by its 15 s check.
    func openCompanion() async throws {
        _ = try await GameInstall.read()
        GameFiles.CopyJournal.Store.forget()
        pipeline = Pipeline(watching: false)
        Device.log = { [weak pipeline] line in Task { @MainActor in pipeline?.appendLog(line) } }
        // Not to Pipeline.shared, which the first drop would make: it watches for devices, so it'd ask these too.
        Device.setDropObserver { [drops] event in drops.withLock { $0.append(event.phase) } }
        await pipeline.refreshDevices()
    }

    func write(_ path: String, _ text: String, age: TimeInterval = 86_400) throws {
        try write(root.appending(path: path), data: Data(text.utf8), age: age)
    }

    func write(_ url: URL, data: Data, age: TimeInterval = 86_400) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        let date = age == 0 ? Date() : Self.began.addingTimeInterval(-age)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded())],
                                              ofItemAtPath: url.path)
    }

    /// A finished device build, with a year's profile, or one that runs out in `expires`.
    nonisolated static func writeBuild(_ device: Device, expires: TimeInterval = 365 * 86_400) throws {
        let profile = try PropertyListSerialization.data(fromPropertyList: ["UUID": UUID().uuidString, "ExpirationDate": Date(timeIntervalSinceNow: expires)],
                                                         format: .xml, options: 0)
        try FileManager.default.createDirectory(at: Paths.clientApp(device), withIntermediateDirectories: true)
        try profile.write(to: Paths.clientApp(device).appending(path: "embedded.mobileprovision"))
        try "\(Signing.bundleID) \(ClientBuild.resourcesMark(device))".write(to: ClientBuild.buildComplete(device), atomically: true, encoding: .utf8)
        try UUID().uuidString.write(to: ClientBuild.buildIDFile(device), atomically: true, encoding: .utf8)
    }

    private var published: [Int: BlizzardCDNTests.Build] = [:]
    private static let products = Flavor.allCases.filter { $0.clientPath == BlizzardCDNTests.exePath }.map(\.product)

    /// Makes build `n` (1 or 2) Blizzard's current one of the Classic games, in every region.
    func publish(build n: Int, of products: [String] = products) throws {
        let build = try published[n] ?? BlizzardCDNTests().addBuild(cdn, seed: UInt32(n), client: try Self.clients.get()[(n - 1) % 2])
        published[n] = build
        for region in ["us", "eu"] {
            for product in products {
                let service = "\(region).version.battle.net/v2/products/\(product)/"
                cdn[service + "versions"] = Data(("Region!STRING:0|BuildConfig!HEX:16|CDNConfig!HEX:16|KeyRing!HEX:16|BuildId!DEC:4|VersionsName!String:0|ProductConfig!HEX:16\n"
                    + "\(region)|\(build.buildConfig)|\(build.cdnConfig)||\(n)|1.15.\(n).100|\n").utf8)
                cdn[service + "cdns"] = Data(("Name!STRING:0|Path!STRING:0|Hosts!STRING:0|Servers!STRING:0|ConfigPath!STRING:0\n"
                    + "\(region)|tpr/wow|cdn.test|https://cdn.test/|x\n").utf8)
            }
        }
    }

    /// The Mac's install: `games` at build `n` in `region`, with a store of a few files a day old.
    func installOnMac(_ games: [Flavor], build n: Int, region: String = "us") throws {
        let build = try XCTUnwrap(published[n])
        let version = BlizzardCDN.Version(region: region, buildConfig: build.buildConfig, cdnConfig: build.cdnConfig, keyRing: "",
                                          buildID: "\(n)", versionsName: "1.15.\(n).100", productConfig: "")
        let rows = games.map { BlizzardCDN.buildInfoLine(product: $0.product, version: version, cdns: .init(path: "p", hosts: "h", servers: "s"),
                                                         tags: "OSX \(region) enUS text?") }
        try write("mac/.build.info", GameStore.buildInfoText(rows))
        for game in games {
            try write(game.clientExecutable(in: mac), data: Data("client".utf8))
            try write(mac.appending(path: "\(game.folder)/Logs/a.log"), data: Data("log".utf8), age: 3600)
        }
        let config = try XCTUnwrap(cdn["cdn.test/tpr/wow/" + BlizzardCDN.path("config", build.buildConfig)])
        try write(mac.appending(path: "Data/" + GameFiles.configPath(build.buildConfig)), data: config, age: 90_000)
        try write("mac/Data/indices/\(String(repeating: "a", count: 32)).index", "cdn index")
        for name in ["data/data.000", "data/data.001", "data/0000000005.idx", "ecache/0000000005.idx"] {
            try write("mac/Data/" + name, "build \(n) \(name)", age: n == 1 ? 90_000 : 86_400)
        }
    }

    /// `made` as the Mac's install, each of `games` one of its games at a build of its own, Blizzard's current one.
    func useStore(_ made: SyntheticGameStore, _ games: [(flavor: Flavor, product: String, build: Int)]) async throws {
        var rows: [String] = []
        for game in games {
            try publish(build: game.build, of: [game.flavor.product])
            let build = try XCTUnwrap(published[game.build])
            let version = BlizzardCDN.Version(region: "us", buildConfig: build.buildConfig, cdnConfig: build.cdnConfig, keyRing: "",
                                              buildID: "\(game.build)", versionsName: "1.15.\(game.build).100", productConfig: "")
            rows.append(BlizzardCDN.buildInfoLine(product: game.flavor.product, version: version, cdns: .init(path: "p", hosts: "h", servers: "s"), tags: "OSX us enUS text?"))
            try write(game.flavor.clientExecutable(in: mac), data: Data("client".utf8))
            try write(mac.appending(path: "\(game.flavor.folder)/Logs/a.log"), data: Data("log".utf8), age: 3600)
            let config = made.root.appending(path: "Data/" + GameFiles.configPath(try XCTUnwrap(made.buildKeys[game.product])))
            try write(mac.appending(path: "Data/" + GameFiles.configPath(build.buildConfig)), data: Data(contentsOf: config), age: 90_000)
        }
        let info = mac.appending(path: ".build.info"), data = mac.appending(path: "Data/data")
        try write(info, data: Data(GameStore.buildInfoText(rows).utf8))
        try FileManager.default.setAttributes([.modificationDate: made.clock], ofItemAtPath: info.path)
        try? FileManager.default.removeItem(at: data)
        try FileManager.default.copyItem(at: made.data, to: data)
        // Twice: a read that was running already, as from openCompanion, may have looked before the games were here.
        _ = try await GameInstall.read()
        let found = try await GameInstall.read().flavors
        XCTAssertTrue(games.allSatisfy { found.contains($0.flavor) }, "\(found)")
    }

    /// `made` as the Mac's store, last written `age` ago, its first archive big enough (and empty) for compacting to pay.
    func useStore(_ made: SyntheticGameStore, age: TimeInterval = 86_400) throws {
        let data = mac.appending(path: "Data/data")
        try FileManager.default.removeItem(at: data)
        try FileManager.default.copyItem(at: made.data, to: data)
        let big = try FileHandle(forWritingTo: data.appending(path: "data.000"))
        try big.truncate(atOffset: 6_000_000_000)
        try big.close()
        let key = try XCTUnwrap(GameStore.installTable(mac).byProduct[Flavor.classicEra.product]?["Build Key"])
        let config = made.root.appending(path: "Data/" + GameFiles.configPath(try XCTUnwrap(made.buildKeys[SyntheticGameStore.forever])))
        try write(mac.appending(path: "Data/" + GameFiles.configPath(key)), data: Data(contentsOf: config), age: 90_000)
        for name in try FileManager.default.contentsOfDirectory(atPath: data.path) {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)],
                                                  ofItemAtPath: data.appending(path: name).path)
        }
    }

    func games(_ flavors: [Flavor], on udid: String = phone) {
        Device(name: "", udid: udid, kind: .iPhone).setFlavors(flavors)
    }

    func copying(_ on: Bool) {
        Device(name: "", udid: Self.phone, kind: .iPhone).setCopiesGameFiles(on)
    }

    // MARK: The devices

    /// A paired, connected device with the identity file and pairing record, and nothing else.
    func addDevice(_ udid: String, type: String, model: String, platform: String = "iOS") throws {
        let entry: [String: Any] = [
            "hardwareProperties": ["platform": platform, "deviceType": type, "udid": udid, "productType": model],
            "connectionProperties": ["pairingState": "paired", "transportType": "wired"], "deviceProperties": ["name": udid, "developerModeStatus": "enabled"]]
        try write(home.appending(path: "\(udid)/device.json"), data: JSONSerialization.data(withJSONObject: entry))
        for name in ["spidentity", "sppairing.plist"] { try write(device("Library/" + name, on: udid), data: Data("made up".utf8)) }
    }

    /// Unplugs a device, or plugs it back in.
    func setConnected(_ on: Bool, _ udid: String) throws {
        let (here, away) = (home.appending(path: "\(udid)/device.json"), home.appending(path: "\(udid)/away"))
        try FileManager.default.moveItem(at: on ? away : here, to: on ? here : away)
    }

    /// Keeps the phone as it is now, and puts it back.
    func keepPhone() throws { try FileManager.default.copyItem(at: home.appending(path: Self.phone), to: root.appending(path: "kept")) }
    func putPhoneBack() throws {
        try FileManager.default.removeItem(at: home.appending(path: Self.phone))
        try FileManager.default.copyItem(at: root.appending(path: "kept"), to: home.appending(path: Self.phone))
    }

    func runClient() throws { try write(home.appending(path: "\(Self.phone)/pid"), data: Data("4321".utf8)) }
    var clientRuns: Bool { FileManager.default.fileExists(atPath: home.appending(path: "\(Self.phone)/pid").path) }

    /// Runs `script` (in the devices' folder) just before the next Play's `n`th call.
    func before(call n: Int, _ script: String) throws { try script.write(to: home.appending(path: "hook-\(n)"), atomically: true, encoding: .utf8) }

    /// Leaves files out of the next Play's listings among its calls `first` to `last`, with no error: "none" (no list
    /// at all), "empty", or those whose paths begin with `what`.
    func short(_ calls: ClosedRange<Int>, _ what: String) throws {
        try "\(calls.lowerBound) \(calls.upperBound) \(what)".write(to: home.appending(path: "short"), atomically: true, encoding: .utf8)
    }

    /// Fails the next Play's calls `first` to `last`.
    func fail(_ calls: ClosedRange<Int>, _ text: String) throws {
        try "\(calls.lowerBound) \(calls.upperBound) \(text)".write(to: home.appending(path: "fault"), atomically: true, encoding: .utf8)
    }

    /// What goes wrong with the folders the next Play copies to a device (fake-devicectl.c's `folder`).
    func folders(_ what: String) throws { try what.write(to: home.appending(path: "folder"), atomically: true, encoding: .utf8) }

    /// How many bytes of game files the phone has room for (nil: any), until it's changed.
    func room(_ bytes: Int?) throws {
        let file = home.appending(path: "room")
        if let bytes { try "\(bytes)".write(to: file, atomically: true, encoding: .utf8) } else { try FileManager.default.removeItem(at: file) }
    }

    /// Plays in a process of its own, `test` (which only plays) of this class, on this test's devices, Mac, and
    /// settings, and kills it (SIGKILL) at the `n`th `call`: "before" the device does anything, "during", or "after"
    /// its answer (fake-devicectl.c's `kill`). This process then plays as the companion opened again.
    func playUntilKilled(_ when: String, _ n: Int, _ call: String, test: String) async throws {
        try? FileManager.default.removeItem(at: home.appending(path: "calls.log"))
        try "\(when) \(n) \(call)".write(to: home.appending(path: "kill"), atomically: true, encoding: .utf8)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0])
        child.arguments = ["-XCTest", "SPCompanionTests.\(type(of: self))/\(test)", Bundle(for: PlayHarness.self).bundlePath]
        // Not Xcode's own, which would have it report to the run this test is in.
        child.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("XCTest") && !$0.key.hasPrefix("XCODE") && $0.key != "DYLD_INSERT_LIBRARIES" }
            .merging(["SP_PLAY_ROOT": root.path, "SP_PLAY_PID": Self.owner]) { $1 }
        let log = root.appending(path: "child.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        child.standardOutput = try FileHandle(forWritingTo: log)
        child.standardError = child.standardOutput
        try child.run()
        for _ in 0..<6000 where child.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        let hung = child.isRunning
        if hung { child.terminate() }
        child.waitUntilExit()
        let said = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").suffix(1500)
        guard !hung, child.terminationReason == .uncaughtSignal, child.terminationStatus == SIGKILL else {
            throw Failure("the companion wasn't killed \(when) \(call): \(child.terminationReason.rawValue) \(child.terminationStatus) \(said)")
        }
        Self.defaults?.readFile()
        try await openCompanion()
    }

    /// Every file on a device as "path: size date text", less what the launcher writes.
    func files(on udid: String = phone, dates: Bool = false) throws -> [String: String] {
        let data = home.appending(path: "\(udid)/data").path
        var out: [String: String] = [:]
        for path in FileManager.default.enumerator(atPath: data)?.compactMap({ $0 as? String }) ?? [] {
            let url = URL(fileURLWithPath: data + "/" + path)
            let v = try url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard v.isRegularFile == true, path != "Library/spfree.txt" else { continue }
            out[path] = try Data(contentsOf: url).base64EncodedString() + (dates ? " \(Int(v.contentModificationDate!.timeIntervalSince1970))" : "")
        }
        return out
    }

    func text(_ path: String, on udid: String = phone) -> String? { try? String(contentsOf: device(path, on: udid), encoding: .utf8) }

    // MARK: Playing

    struct Played {
        /// The devicectl calls before the launch, or all of them when it didn't launch.
        var calls: [String]
        var launched: Bool
        var failure: String?
        var seconds: TimeInterval
        func count(_ call: String) -> Int { calls.filter { $0 == call }.count }
    }

    /// What the client's console says before it quits by itself, with exit code 255; nil: it quits as told to.
    func says(_ line: String?) throws {
        let file = home.appending(path: "says")
        if let line { try line.write(to: file, atomically: true, encoding: .utf8) } else { try? FileManager.default.removeItem(at: file) }
    }
    static let damaged = #"  3.10 [sp:AppKit] stub hit: NSAlert: "World of Warcraft" / "Your World of Warcraft installation is damaged." buttons (OK) -> first"#

    /// Slashplayed opened on the phone itself, from the home screen: what the launcher does with the companion's files.
    func openOnPhone() throws {
        _ = try TestShell.check(Device.xcrun, ["devicectl", "device", "process", "launch", "--device", Self.phone], mergingStderr: true)
    }

    /// Runs an action (Play) to its end: the client starts, and quits at once.
    @discardableResult
    func play(_ action: ((Pipeline) -> Void)? = nil, during: (() async throws -> Void)? = nil) async throws -> Played {
        let log = home.appending(path: "calls.log"), ended = home.appending(path: "ended.log")
        for url in [log, ended] { try? FileManager.default.removeItem(at: url) }
        func lines(_ url: URL) -> [String] { ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init) }
        let start = Date()
        (action ?? { $0.play() })(pipeline)
        try await during?()
        while pipeline.isBusy {
            guard Date().timeIntervalSince(start) < 180 else { throw Failure("Play is still running: \(pipeline.steps)") }
            try await Task.sleep(for: .milliseconds(5))
        }
        // The free space is read once the client starts, beside the steps: let it finish.
        let launch = lines(log).firstIndex(of: "process launch")
        for _ in 0..<400 where lines(ended).count < lines(log).count || launch.map({ !lines(log)[$0...].contains("copy from Library/spfree.txt") }) ?? false {
            if pipeline.steps.contains(where: { $0.state == .failed }), lines(ended).count == lines(log).count { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let calls = lines(log)
        for name in try FileManager.default.contentsOfDirectory(atPath: home.path) where name.hasPrefix("hook-") || ["fault", "short", "folder", "kill"].contains(name) {
            try FileManager.default.removeItem(at: home.appending(path: name))
        }
        let failed = pipeline.steps.first { $0.state == .failed }
        history.append("== Play \(history.count + 1), \(start.timeIntervalSince1970) to \(Date().timeIntervalSince1970): \(failed?.title ?? "no failure")\n\(calls.enumerated().map { "\($0 + 1) \($1)" }.joined(separator: "\n"))\n-- log\n\(pipeline.log.joined(separator: "\n"))")
        return Played(calls: launch.map { Array(calls[..<$0]) } ?? calls, launched: launch != nil,
                      failure: failed.map { "\($0.title): \($0.detail ?? "")" }, seconds: Date().timeIntervalSince(start))
    }

    /// A device with nothing left to do: after a first Play. That one is played once for each way the tests set
    /// up the games and copying, and kept (the phone, this Mac's builds, and its record of the install); the next
    /// test with the same begins from it, as a companion opened again.
    func settle() async throws {
        let fm = FileManager.default, defaults = UserDefaults.standard
        let phone = Device(name: "", udid: Self.phone, kind: .iPhone), record = ClientBuild.installedKey(phone)
        let setup = "\(phone.flavors.map(\.rawValue)) \(phone.copiesGameFiles) \(fm.fileExists(atPath: device("Library/spidentity").path))"
        let folders = [home.appending(path: Self.phone), Paths.userLibrary]
        if let (kept, installed) = Self.settled[setup] {
            for folder in folders {
                try? fm.removeItem(at: folder)
                try fm.copyItem(at: kept.appending(path: folder.lastPathComponent), to: folder)
            }
            defaults.set(installed, forKey: record)
            try await openCompanion()
            return
        }
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
        let kept = root.deletingLastPathComponent().appending(path: "sp-play-settled-\(UUID().uuidString)")
        try fm.createDirectory(at: kept, withIntermediateDirectories: true)
        for folder in folders { try fm.copyItem(at: folder, to: kept.appending(path: folder.lastPathComponent)) }
        Self.settled[setup] = (kept, try XCTUnwrap(defaults.object(forKey: record)))
    }

    private static var settled: [String: (URL, Any)] = [:]
    /// What files' ages are counted from, so a kept phone's files have the dates of the next test's Mac.
    private static let began = Date()

    override class func tearDown() {
        for (kept, _) in settled.values { try? FileManager.default.removeItem(at: kept) }
        settled = [:]
    }

    static let sendsList = "copy to Library/spdelete.txt"

    /// What a Play wrote to the device, but for the delete list, which every one sends: once empty, and again when
    /// it names anything (GameFiles.sendDeletions).
    func sent(_ played: Played, deleting: Bool = false) throws -> [String] {
        XCTAssertNil(played.failure)
        let lists = played.count(Self.sendsList)
        // And an empty one before the first file, when an earlier one that named something may still be there.
        XCTAssertTrue(deleting ? 2...3 ~= lists : lists == 1, "\(lists) lists")
        return played.calls.filter { $0.hasPrefix("copy to ") && $0 != Self.sendsList }.map { String($0.dropFirst("copy to ".count)) }
    }
}

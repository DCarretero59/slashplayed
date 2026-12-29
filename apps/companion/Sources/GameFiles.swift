import CryptoKit
import Foundation

/// Brings the game files in the device app's Documents/ up to date with the Mac install, laid out as
/// apps/client/seed.sh lays them out: Documents/.build.info and Data/ (the Mac's World of Warcraft/,
/// shared by every flavor), and each flavor's own folder (.flavor.info; its Config.wtf is the device's
/// own, and the addons come with the device app, whose launcher places them). A file is copied when the
/// device's copy is missing or differs in size or mtime: devicectl keeps the Mac's mtime, so after a patch only the files Battle.net touched are
/// copied. devicectl can't delete files, so the index files a patch replaced are listed for the device's
/// launcher to delete when the app is next opened (Library/spdelete.txt, apps/client/launcher.m).
/// A device that holds only some of the installed flavors gets only the data.NNN archives their builds
/// use (GameStore, as seed.sh's SP_DATA_PRODUCTS), worked out again at each sync since a patch
/// can put blocks in new archives; every other file in Data/ is copied as usual. Archives on the device
/// that none of them use (a flavor was unticked) are listed for deletion the same way.
/// Copying is a per-device choice (Device.copiesGameFiles). Without it the device's client streams its
/// game data from Blizzard itself, into the same Documents/Data/, and the companion sends only what it
/// needs to start (plan), from Blizzard's CDN: no game install on the Mac is needed. Since both write the
/// store, a copy never mixes them: the store goes whole or not at all. A copy of the store cut short is
/// finished at the next sync whether or not the device copies (copyMarker).
enum GameFiles {
    struct Copy: Sendable {
        var source: URL
        var destination: String
        var size: Int64
        /// The size of the device's copy it replaces (0 if none), for the space check.
        var replacing: Int64
        /// Why it's copied, for the log (Reason.summary).
        var reason: Reason = .missing
        /// Modification date of `source` when planned, so Transfer can detect same-path replacements mid-copy.
        var sourceDate: Date? = nil
        /// A store file the device has an old copy of that `devicectl` may take for this one (the same size and second,
        /// or not in its listing): it would skip this copy, so an empty file goes first (send).
        var looksSent = false
        /// Set for a file named by its content when everything is copied again, to when that was asked for: it's sent,
        /// by itself or in a folder, with the time it's sent (no earlier than this) as its date, so it's never skipped,
        /// and never left empty by a stop. On the device only its size is compared, so its date can say when it was
        /// sent (notReplaced).
        var redated: Date?

        /// The date to send it with instead of its own (`redated`), in whole seconds, as devicectl compares them: now,
        /// or later than what the device was seen to have, which a stop may have left there a moment ago.
        var newDate: Date? {
            guard let asked = redated else { return nil }
            var date = max(Date(), asked)
            if case .date(let there) = reason { date = max(date, there.addingTimeInterval(1)) }
            return Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        }
    }

    /// Thrown when the device still has what an empty file was to replace (`shown`, its size there).
    struct NotEmptied: LocalizedError, NonRetryableError {
        var destination: String
        var shown: Int64
        var errorDescription: String? { "\((destination as NSString).lastPathComponent) on the device couldn't be replaced" }
    }

    /// Sends a planned file. An empty one is another size than any, so the file after it isn't skipped. A stop
    /// between the two leaves what any stop in a copy does: the copy marker says `copying`, so the launcher won't
    /// load a game over it, and the next Play sends the file, its size being wrong. `sizeThere`, when everything is
    /// copied again, looks whether the empty one is there: the size and date of the file after it can't tell. When
    /// it is, `onEmptied` is called: a file that's its whole size after that was replaced, whatever its date. A device
    /// that lists the file no more was sent the empty one too, and may never list those: stopping there would
    /// stop every Play at the same file. One the plan's listing lacked already says nothing by that, so its date counts.
    static func send(_ file: Copy, sizeThere: (() async throws -> Int64?)? = nil, onEmptied: () -> Void = {},
                     _ copy: (URL) async throws -> Void) async throws {
        if file.looksSent {
            let empty = try staging("empty")
            try Data().write(to: empty)
            try await copy(empty)
            // A listing can leave a file out: asked twice before it counts.
            if let sizeThere {
                var size = try await sizeThere()
                if size == nil { size = try await sizeThere() }
                if let size, size != 0 { throw NotEmptied(destination: file.destination, shown: size) }
                if size == 0 || file.reason != .missing { onEmptied() }
            }
        }
        if let date = file.newDate {
            let dated = try staging("dated")
            try? FileManager.default.removeItem(at: dated)
            defer { try? FileManager.default.removeItem(at: dated) }
            // A clone where the disk can.
            try FileManager.default.copyItem(at: file.source, to: dated)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: dated.path)
            return try await copy(dated)
        }
        try await copy(file.source)
    }

    // MARK: CDN indexes, sent together

    /// The CDN indexes' folder on the device.
    static let indexFolder = "Documents/Data/indices"
    /// A game store has about 1,500 CDN indexes, most under 0.2 MB, so a call for each cost far more than their
    /// bytes: they go a folder at a time (Transfer.run). At most this many files and bytes a call: a dozen calls for a
    /// first copy, each a second or so of data, which is what a drop loses and how often the progress moves. Fewer
    /// than `indexBatchLeast` go one by one: a folder is two calls, itself and the listing that checks it. A copy's
    /// first folder is that few, so a devicectl that does something else with a folder shows it on little. (Vars for
    /// the tests; `indexBatchFiles` 0 sends every file by itself.)
    static var indexBatchFiles = 128, indexBatchBytes: Int64 = 32_000_000, indexBatchLeast = 8

    /// A CDN index (indices/<key>.index), the only files sent together: named by its content, so one with the right
    /// name and size is the right file, and outside what the copy marker covers.
    static func isCDNIndex(_ c: Copy) -> Bool {
        c.destination.hasPrefix(indexFolder + "/") && !c.destination.dropFirst(indexFolder.count + 1).contains("/")
    }

    /// How Transfer.run sends CDN indexes together.
    struct IndexFolder {
        /// The Mac's indexes the plan found on the device and leaves alone: a folder sent there must leave them.
        var present: [Copy] = []
        /// Sends these in one call (sendIndexes), each with the date given for it, if any, instead of its own.
        var send: (_ files: [(copy: Copy, date: Date?)], _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void,
                   _ onCommandStart: @escaping @Sendable () -> Void) async throws -> Void
        /// What the device's folder has, by name.
        var list: (_ onDrop: @escaping @Sendable (Device.DropEvent) -> Void) async throws -> Device.Files
    }

    static func indexFolder(_ present: [Copy], on device: Device) -> IndexFolder {
        IndexFolder(present: present, send: { try await sendIndexes($0, to: device, onDrop: $1, onCommandStart: $2) },
                    list: { onDrop in
            try await device.files(in: indexFolder, recursive: false, onDrop: { Device.notifyDrop($0); onDrop($0) })
        })
    }

    /// Sends CDN indexes in one call, as a folder of clones of them (copies, on a volume without clones). A folder's
    /// files land in the folder named as the destination, beside what it has, and one there with the same size and
    /// date is skipped (`devicectl device copy to --help`; seed.sh copies Data/ this way); Transfer.run checks all of
    /// that. The device's folder has to be there already: a listing of one that isn't fails just as a dropped
    /// connection does. One gone from the Mac is left out, so it isn't found on the device either. (One replaced there
    /// as everything is copied again is found, but not with its new date.)
    private static func sendIndexes(_ files: [(copy: Copy, date: Date?)], to device: Device, onDrop: @escaping @Sendable (Device.DropEvent) -> Void,
                                    onCommandStart: @escaping @Sendable () -> Void) async throws {
        let fm = FileManager.default
        let parent = try staging("indexes-\(getpid())-\(UUID().uuidString)"), folder = parent.appending(path: "indices")
        defer { try? fm.removeItem(at: parent) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for (file, date) in files {
            let source = file.source.resolvingSymlinksInPath(), clone = folder.appending(path: (file.destination as NSString).lastPathComponent)
            do {
                try fm.copyItem(at: source, to: clone)
            } catch where !fm.fileExists(atPath: source.path) { continue }
            if let date { try fm.setAttributes([.modificationDate: date], ofItemAtPath: clone.path) }
        }
        try await device.copy(folder, to: indexFolder, onDrop: onDrop, onCommandStart: onCommandStart)
    }

    /// Deletes the folders of clones (sendIndexes) a companion that was killed left behind: only those, by the whole
    /// form of their names, and only once the process that made one is gone.
    static func removeLeftoverIndexFolders() {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: stagingFolder.path)) ?? [] {
            guard let made = name.wholeMatch(of: /indexes-([0-9]+)-[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}/),
                  let pid = pid_t(made.1), pid > 0, kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? fm.removeItem(at: stagingFolder.appending(path: name))
        }
    }

    /// Which of `files`, those of Data/ that went since everything was asked to be copied again (`journal`), the device doesn't show
    /// as they were sent: of the size sent, and the store's with their date, the others with one from since then. One
    /// that was seen empty just before it went needs no date: nothing else could have given it its size.
    static func notReplaced(_ files: Set<String>, _ journal: CopyJournal, onDevice: Device.Files) -> [String] {
        guard let again = journal.again else { return [] }
        let prefix = "Documents/Data/"
        return journal.copiedStamps.filter { path, sent in
            guard path.hasPrefix(prefix), files.contains(path) else { return false }
            guard let have = onDevice[path], have.size == sent.size else { return true }
            if journal.emptied.contains(path) { return false }
            return namedByContent(String(path.dropFirst(prefix.count))) ? have.date < again.addingTimeInterval(-1)
                : abs(have.date.timeIntervalSince(sent.date)) >= 1
        }.keys.sorted()
    }

    /// Why a file is copied: the device has none, its copy is another size, or (a file not named by its
    /// content) the same size with another date. Sizes and dates only, so the log says what a copy was
    /// for without reading a file: the acceptance run's 24 GB copy of a streamed store read, from the
    /// log alone, like a full store re-sent.
    enum Reason: Equatable, Sendable {
        case missing
        case size(device: Int64)
        case date(device: Date)
    }

    /// The device file (Library/spcopying.txt) that says whether a copy of the store finished. The
    /// device's client and a copy both write the store, and their archives and indexes don't mix: the
    /// client reads the newest index of each bucket, so a store the client streamed whose archives a copy
    /// then replaced, stopped before the Mac's indexes went, has every game quit as "damaged" (the
    /// iPhone, 2026-10-29). No order of copies avoids that window and devicectl can't rename, so the copy
    /// says it's under way (`copying`) before the store's first file and that it finished (`done`) after
    /// its last; one cut short at any point leaves `copying`. Then the next sync finishes it, even for a
    /// device that doesn't copy, and the launcher won't load a game over it (apps/client/launcher.m,
    /// copy_unfinished). Told apart by size, from the device's file list, without a fetch.
    static let copyMarker = "Library/spcopying.txt"
    static let copyMarkerCopying = "copying\n", copyMarkerDone = "done\n"

    /// Whether the device's copy marker (its size; nil if it has none) says a copy of the store stopped.
    static func copyUnfinished(markerSize: Int64?) -> Bool {
        markerSize == Int64(copyMarkerCopying.utf8.count)
    }

    /// Whether a sync copies the Mac's game files: when the device copies them (`asked`), or to finish a
    /// copy of the store cut short (`unfinished`), whatever the device's setting, if there's a game
    /// install on the Mac to finish it from.
    static func copies(asked: Bool, unfinished: Bool, macInstall: Bool) -> Bool {
        asked || unfinished && macInstall
    }

    /// Whether `copies` needs to know if there's a Mac install, which means reading it: only to finish a
    /// copy that stopped on a device that doesn't copy (one that copies has had its install read already).
    static func readsInstall(asked: Bool, unfinished: Bool) -> Bool {
        !asked && unfinished
    }

    /// The copies in the order they go: the configs, the CDN indexes, the archives, and the rest, then the
    /// store's indexes, then .build.info (the old indexes stay readable for as long as they can), and, when
    /// any of the store goes, or a good file named by its content is replaced (`redated`: one cut short would be damage
    /// that wasn't there), and `includeMarker` is true (false when resuming a copy whose marker already
    /// says `copying`), `marker` just before its first file: a copy stopped before that left the store as
    /// it was, and finishing it would copy a whole store to a device that doesn't copy. The `done` marker
    /// isn't among them: the sync sends it once every copy succeeded (Plan.markDone).
    static func ordered(_ copies: [Copy], includeMarker: Bool = true, marker: () throws -> Copy) rethrows -> [Copy] {
        func rank(_ c: Copy) -> Int {
            c.destination.hasSuffix("/.build.info") ? 2 : c.destination.hasSuffix(".idx") ? 1 : 0
        }
        var sorted = copies.enumerated().sorted { (rank($0.1), $0.0) < (rank($1.1), $1.0) }.map(\.1)
        if includeMarker, let first = sorted.firstIndex(where: { isStore($0) || $0.redated != nil }) { sorted.insert(try marker(), at: first) }
        return sorted
    }

    /// A copy into the store: Data/'s archives and indexes, not its configs and CDN indexes.
    static func isStore(_ c: Copy) -> Bool { isStore(c.destination) }

    static func isStore(_ destination: String) -> Bool {
        let prefix = "Documents/Data/"
        return destination.hasPrefix(prefix) && !namedByContent(String(destination.dropFirst(prefix.count)))
    }

    /// How long the install must go untouched before anything of its Data/ is synced (Plan.usesMacData), so a
    /// running Battle.net update finishes first. (A var for the tests, as is how often a waiting sync looks again.)
    static var quietPeriod: TimeInterval = 120
    static var quietPoll: Duration = .seconds(5)

    /// The most recently changed file in Data/ and .build.info, and when, if it changed within the quiet period.
    static func recentWrite() -> (path: String, date: Date)? {
        var newest: (String, Date)?
        for (url, info) in macFiles(Flavor.installRoot.appending(path: "Data")).map({ ($0.url, Optional($0.info)) })
            + [(buildInfo, attributes(buildInfo))] {
            // Battle.net rewrites each CASC folder's shmem whenever it starts or checks versions.
            guard url.lastPathComponent != "shmem", let date = info?.date else { continue }
            if newest == nil || date > newest!.1 { newest = (url.lastPathComponent, date) }
        }
        guard let newest, Date().timeIntervalSince(newest.1) < quietPeriod else { return nil }
        return newest
    }

    struct Plan {
        var copies: [Copy]
        /// Device paths to delete: index files the Mac no longer has.
        var staleIndexes: [String]
        var staleIndexBytes: Int64
        /// Device archives (Documents/Data/data/data.NNN) none of the device's flavors use.
        var unusedArchives: [String]
        var unusedArchiveBytes: Int64
        /// Those of `unusedArchives` that can go though nothing of this plan is copied, as when it doesn't fit: the
        /// store on the device stays the one the ticked games read. Empty unless that's sure (freeable).
        var freeable: [String] = []
        var freeableBytes: Int64 = 0
        /// The device may have a delete list from an earlier sync that Slashplayed hasn't opened to act on. It would
        /// even while this plan is copied, so it goes first, and the device is looked at again (Pipeline.syncGameFiles).
        var listWaits = false
        /// Unused archives weren't looked for, since a chosen flavor isn't installed on the Mac.
        var keptArchives: Bool
        /// Why the device's game store (the archives and their indexes) wasn't copied, when copying
        /// was asked for; nil if it was (or copying wasn't asked for).
        var storeKept: StoreKept?
        /// The device's games Battle.net updated on this Mac that haven't run here since (with the dates,
        /// for the log); when there are any, storeKept is macUnplayed or a reason ahead of it.
        var unplayed: [Unplayed] = []
        /// The device's last copy of the store stopped before it finished (copyMarker) and this one finishes
        /// it, though the device doesn't copy game files (`copy` was false).
        var finishing = false
        /// The device's last copy of the store stopped before it finished and this sync can't finish it
        /// (storeKept says why; nil: there's no game install on the Mac). The game can't start until it is.
        var unfinished = false
        /// Sent after every copy succeeded (the sync's last, before the deletions): the copy marker saying
        /// the store's copy finished. Nil when the store isn't copied, or nothing of it goes and no copy
        /// of it was left unfinished.
        var markDone: Copy?
        /// Snapshot of the Mac install's `.build.info` and non-volatile store files at plan time,
        /// re-validated (including newly added store files) before each `markDone` attempt so a Battle.net
        /// update mid-copy triggers a replan instead of marking a mixed store done.
        var storeSnapshot: Transfer.StoreSnapshot = Transfer.StoreSnapshot()
        /// The Mac's CDN indexes the device has already, so they aren't among `copies` (IndexFolder.present). When
        /// everything goes again, only those that went since: one that turns out to be gone goes as they did.
        var presentIndexes: [Copy] = []
        /// Everything goes again (CopyJournal.again). The deletions are then sent before `markDone`: among them are
        /// indexes the game would read instead of the ones just sent.
        var again = false
        /// Every file the device should have from the Mac, whether it's in `copies` or there already.
        var wanted: Set<String> = []
        /// What an earlier such copy replaced and the launcher hasn't deleted yet, but for what goes again in this one:
        /// no store on the device needs those, so every list names them, one sent before or without the copies too.
        var replaced: [String] = []
        /// What `deletions` has, when `again`, as listed: for CopyJournal.leftovers.
        var leftovers: [String: Transfer.Stamp] = [:]

        var deletions: [String] { staleIndexes + unusedArchives }

        /// Whether the sync goes by what's in the Mac's Data/: it copies a file from there, or the row
        /// that names its build, or deletes or calls finished what it does because of what's there. Only then does Battle.net have to be done with it
        /// (quietPeriod); the rest of a plan is Blizzard's or generated.
        var usesMacData = false

        /// The space the copies take beyond the files they replace.
        var copyGrowth: Int64 { copies.reduce(0) { $0 + max($1.size - $1.replacing, 0) } }
    }

    enum StoreKept: Equatable {
        /// The device has a newer build of these products (.build.info's Product) than its clients.
        case newerOnDevice([String])
        /// The Mac's install of these products is another build than the device's clients (Battle.net
        /// hasn't updated it to Blizzard's current one yet), so its data isn't the clients' build.
        case macDiffers([String])
        /// Battle.net updated these products on this Mac to the clients' build, but they haven't run here
        /// since, so their data in the shared store may not be finished (Unplayed).
        case macUnplayed([String])
        /// The device's client wrote this many index files that outrank the Mac's (GameStore.outranking).
        case deviceWrote(Int)
    }

    /// A game's build as the companion writes it to a device: the build of its client, as its
    /// .build.info line (BlizzardCDN.buildInfoLine) and the configs that line names (build, CDN, and
    /// Retail's KeyRing; key -> bytes, from Blizzard's CDN).
    struct Build {
        var product: String
        var buildKey: String
        var line: String
        var configs: [String: Data]
    }

    /// The flavor's `version` (its client's build) from Blizzard: the cdns row for its line, and the configs.
    static func build(_ flavor: Flavor, version: BlizzardCDN.Version) async throws -> Build {
        let cdn = try await ClientBuild.cdn.connected(product: flavor.product, region: flavor.region)
        guard let cdns = cdn.cdns else { throw Failure("Blizzard's patch service lists no CDN for \(flavor.name).") }
        var configs: [String: Data] = [:]
        for key in [version.buildConfig, version.cdnConfig, version.keyRing] where !key.isEmpty {
            configs[key] = try await cdn.configData(key)
        }
        return Build(product: flavor.product, buildKey: version.buildConfig,
                     line: BlizzardCDN.buildInfoLine(product: flavor.product, version: version, cdns: cdns, tags: flavor.tags),
                     configs: configs)
    }

    /// The plan and the check after Copy Everything Again need only the store (including the files
    /// to delete), the build table, and each game's marker. Addons alone can be tens of thousands of files.
    static func gameDocuments(on device: Device) async throws -> Device.Files {
        try await device.files(in: "Documents", recursive: true, including: {
            $0 == ".build.info" || $0.hasPrefix("Data/") || $0.hasSuffix("/.flavor.info")
        })
    }

    /// What brings the device up to date for `flavors`, and the old index files to delete. `builds` are the
    /// builds of the device's clients (Build): their .build.info rows and configs are sent whether or
    /// not the store is copied, so the device's game data always names the build of its clients; an empty
    /// list leaves .build.info as it is. With `copy`, the Mac's game files too: its configs and CDN indexes,
    /// and the store (the archives and their indexes) as one, all or nothing, archives first and .build.info
    /// last. The store goes only when every chosen game the Mac has is the build of its client
    /// (`clients`: product -> Build Key) and has run on the Mac since Battle.net put that build there
    /// (Unplayed); otherwise the device's client fetches what its build needs itself.
    /// Without `copy`, only what the client needs to start and stream the rest: .build.info, the configs,
    /// and each flavor's folder. Either way the device's .build.info is read first, and a product whose
    /// build on the device is newer than its client's keeps its row (GameStore.deviceBuildInfo), as does one
    /// in `ahead`, whose client on the device is a later build than Blizzard's current one (ClientBuild.clientCopy's
    /// newerOnDevice; the caller leaves its build out of `builds`): nothing of an older build goes to either. A copy of the
    /// store the device's copy marker says stopped is finished as if `copy` were true (Plan.finishing),
    /// when there's a game install on the Mac and nothing keeps the store (Plan.unfinished otherwise).
    /// `macInstall` says whether there's one (Pipeline: a time-limited read, GameInstall), asked only then
    /// (readsInstall): without `copy` and an unfinished copy, nothing here touches the Mac's install.
    /// `listLibrary` lists the device's Library now (Device.library).
    static func plan(_ flavors: [Flavor], on device: Device, listLibrary: (() async throws -> Device.Files)? = nil, copy asked: Bool, builds: [Build],
                     clients: [String: String], ahead: [String] = [],
                     forceCopy: Set<String> = [],
                     compactedDataDir: URL? = nil,
                     journal: CopyJournal.Store? = nil,
                     installRoot: URL = Flavor.installRoot,
                     installedFlavors: [Flavor]? = nil,
                     holdsDataSubset: Bool? = nil,
                     macRegionSnapshot: () -> (rows: [String: [String: String]], date: Date?)? = { GameInstall.known.map { ($0.rows, $0.buildInfoDate) } },
                     macInstall: () async throws -> Bool,
                     listFiles: ((_ subdirectory: String?, _ recursive: Bool) async throws -> [String: (size: Int64, date: Date)])? = nil,
                     fetchBuildInfo: ((_ destination: URL) async throws -> Void)? = nil) async throws -> Plan {
        let list: (_ subdirectory: String?, _ recursive: Bool) async throws -> [String: (size: Int64, date: Date)] = listFiles ?? { sub, rec in
            if sub == "Documents" { return try await gameDocuments(on: device) }
            return try await device.files(in: sub, recursive: rec)
        }
        removeLeftoverIndexFolders()
        let listed = try await list("Documents", true)
            .reduce(into: Device.Files()) { $0["Documents/" + $1.key] = $1.value }
        let savedJournal = (journal ?? CopyJournal.Store(udid: device.udid)).load()
        // Files the launcher is still to delete from a store that was replaced are as good as gone.
        let leftovers = savedJournal.leftovers.filter { path, was in
            listed[path].map { Transfer.Stamp(size: $0.size, date: $0.date) == was } ?? false
        }
        let onDevice = listed.filter { leftovers[$0.key] == nil }
        let library = if let listLibrary { try await listLibrary() } else { try await list("Library", false) }
        let unfinished = copyUnfinished(markerSize: library[(copyMarker as NSString).lastPathComponent]?.size)
        let copy = copies(asked: asked, unfinished: unfinished,
                          macInstall: readsInstall(asked: asked, unfinished: unfinished) ? try await macInstall() : false)
        let finishing = copy && !asked
        let rootBuildInfo = installRoot.appending(path: ".build.info")
        var mac: (size: Int64, date: Date, table: GameStore.BuildInfo)?
        if copy {
            guard let info = attributes(rootBuildInfo), let table = try? GameStore.installTable(installRoot) else {
                throw Failure("There's no game install on this Mac to copy game files from (no \(rootBuildInfo.path)).")
            }
            mac = (info.size, info.date, table)
        }
        let deviceDate = onDevice["Documents/.build.info"]?.date
        var deviceText: String?
        if deviceDate != nil {
            let url = try staging("device-build-\(device.udid).info")
            try? FileManager.default.removeItem(at: url)
            if let fetchBuildInfo {
                try await fetchBuildInfo(url)
            } else {
                try await Device.retrying { try await device.fetch("Documents/.build.info", to: url) }
            }
            deviceText = try String(contentsOf: url, encoding: .utf8)
        }
        let merged = builds.isEmpty ? nil
            : GameStore.deviceBuildInfo(mac: GameStore.buildInfoText(builds.map(\.line)), device: deviceText)
        let newer = Set((merged?.newer ?? []) + ahead).sorted()
        let data = installRoot.appending(path: "Data")
        let macData = mac == nil ? [] : macFiles(data)
            .sorted {
                let a = namedByContent($0.relative), b = namedByContent($1.relative)
                return a != b ? a : $0.relative < $1.relative
            }

        // Indexes the device's client wrote since the last copy (newer than its .build.info, which
        // devicectl gave the Mac's date): never deleted, and if they'd outrank the Mac's, the store stays.
        let prefix = "Documents/Data/"
        var written: [String] = []
        if let since = deviceDate {
            for (path, info) in onDevice where path.hasPrefix(prefix) && path.hasSuffix(".idx") && info.date > since {
                written.append(String(path.dropFirst(prefix.count)))
            }
        }
        // Not after a copy cut short: the client's indexes then point into archives the copy replaced.
        // Nor when everything goes again: they're deleted.
        let outranking = unfinished || savedJournal.again != nil ? []
            : GameStore.outranking(device: written, mac: macData.map(\.relative).filter { $0.hasSuffix(".idx") })
        let macRows = mac?.table.byProduct ?? [:]
        let chosenInstalled = installedFlavors ?? device.installedFlavors
        let differs = chosenInstalled.map(\.product).filter { p in macRows[p]?["Build Key"] != clients[p] }
        let unplayed = !copy ? [] : unplayedSincePatch(root: installRoot, rows: macRows, games:
            chosenInstalled.filter { !differs.contains($0.product) }.map { ($0.product, $0.folder) })
        let storeKept = storeKept(copy: copy, newer: newer, differs: differs, unplayed: unplayed.map(\.product),
                                  outranking: outranking.count)
        let copyStore = copy && storeKept == nil
        let again = copyStore && savedJournal.again != nil

        var copies: [Copy] = [], considered: Set<String> = []
        var watchedSources: [Transfer.WatchedSource] = []
        if copyStore, let mac {
            watchedSources.append(Transfer.WatchedSource(
                source: rootBuildInfo, destination: "Documents/.build.info",
                stamp: Transfer.Stamp(size: mac.size, date: mac.date)))
        }
        /// Copied when the device's copy is missing or differs in size or, unless `sizeOnly`, date
        /// (`sizeOnly`: a file named by its content, or one the companion generates that only changes with
        /// its size), when `forceCopy` or an interrupted-copy journal marks a destination dirty, or when
        /// the Mac file's full-precision stamp differs from what the unfinished journal recorded as sent.
        /// The first source for a destination wins (a config from Blizzard over the Mac's).
        func consider(_ source: URL, _ destination: String, sizeOnly: Bool = false) {
            let have = destination.hasPrefix("Library/")
                ? library[String(destination.dropFirst("Library/".count))]
                : onDevice[destination]
            guard considered.insert(destination).inserted, let info = attributes(source) else { return }
            // What this Mac knows of the device's copy, whatever the listing says: it can leave a file out.
            var old: Date?
            // Whatever its size and date say, once: it may be damaged there.
            let replaced = again && destination.hasPrefix(prefix) && savedJournal.copiedStamps[destination] == nil
            if replaced || forceCopy.contains(destination) || savedJournal.dirty.contains(destination) {
                old = have?.date ?? info.date
            } else if !sizeOnly, !isVolatileSource(destination),
                      let sent = savedJournal.copiedStamps[destination],
                      (info.size != sent.size || info.date != sent.date) {
                old = sent.date
            }
            // One that was seen empty before it went is there once it has its size, as notReplaced says.
            let why = whyCopy(have: have, source: info, sizeOnly: sizeOnly || again && savedJournal.emptied.contains(destination))
            guard let reason = why ?? old.map({ .date(device: $0) }) else { return }
            var copy = Copy(source: source, destination: destination, size: info.size,
                            replacing: have?.size ?? 0, reason: reason, sourceDate: info.date)
            // Only the store's: the copy marker covers those, and nothing else would be left empty by a stop.
            // One listed with another size or second is copied without that.
            copy.looksSent = old != nil && (why == nil || why == .missing) && isStore(copy)
                || again && savedJournal.notShown.contains(destination)
            // One that went since and isn't there any more, too.
            copy.redated = again && destination.hasPrefix(prefix) && !isStore(copy) ? savedJournal.again : nil
            copies.append(copy)
        }
        let current = flavors.filter { !newer.contains($0.product) }
        // The configs the builds' rows name, from Blizzard: named by their content, so one the device
        // has (the same name and size) is the same file.
        for build in builds where !newer.contains(build.product) {
            for (key, bytes) in build.configs.sorted(by: { $0.key < $1.key }) {
                // Two games can share a config. Rewriting it after the first copy was planned
                // changes its timestamp and makes the transfer mistake our own write for a patch.
                let destination = prefix + configPath(key)
                guard !considered.contains(destination) else { continue }
                let url = try staging("config-\(key)")
                try bytes.write(to: url)
                consider(url, destination, sizeOnly: true)
            }
        }
        let subset = holdsDataSubset ?? device.holdsDataSubset
        let activeCompactedDir = copyStore ? compactedDataDir : nil
        let compactedFiles = activeCompactedDir.map { dir in
            macFiles(dir).sorted { $0.relative < $1.relative }
        } ?? []
        let compactedArchives: Set<Int>? = activeCompactedDir == nil ? nil : Set(compactedFiles.compactMap { item in
            item.relative.firstMatch(of: /^data\.([0-9]{3})$/).flatMap { Int($0.1) }
        })
        let chosenProducts = Set(chosenInstalled.map(\.product))
        let archives: Set<Int>? = if let compactedArchives {
            compactedArchives
        } else if copyStore && subset {
            try await archives(chosenInstalled)
        } else {
            nil
        }
        for (url, relative, info) in macData {
            // Configs and CDN indexes are named by their content, so a copy only ever adds, and one the
            // device has is the same file whatever its date; the rest of Data/ is the store.
            let byContent = namedByContent(relative)
            if !byContent {
                guard copyStore else { continue }
                if activeCompactedDir != nil {
                    if relative.hasPrefix("data/") {
                        // Watch the Mac's real .idx files so a Battle.net update mid-copy triggers a replan,
                        // while the compacted directory supplies data.NNN and compacted .idx files below.
                        if relative.hasSuffix(".idx") {
                            watchedSources.append(Transfer.WatchedSource(
                                source: url, destination: prefix + relative,
                                stamp: Transfer.Stamp(size: info.size, date: info.date)))
                        }
                        continue
                    }
                    // Skip per-product folders belonging to unchosen flavors (e.g., Data/wow/ when only Forever is chosen).
                    if subset, let slash = relative.firstIndex(of: "/") {
                        let top = String(relative[..<slash])
                        if top != "ecache" && !chosenProducts.contains(top) { continue }
                    }
                } else if let archives, let n = relative.firstMatch(of: /^data\/data\.([0-9]{3})$/), !archives.contains(Int(n.1)!) {
                    continue
                }
                if !isVolatileSource(relative) {
                    watchedSources.append(Transfer.WatchedSource(
                        source: url, destination: prefix + relative,
                        stamp: Transfer.Stamp(size: info.size, date: info.date)))
                }
            }
            consider(url, prefix + relative, sizeOnly: byContent)
        }
        if activeCompactedDir != nil {
            for (url, relative, info) in compactedFiles {
                let dest = prefix + "data/" + relative
                watchedSources.append(Transfer.WatchedSource(
                    source: url, destination: dest,
                    stamp: Transfer.Stamp(size: info.size, date: info.date)))
                consider(url, dest, sizeOnly: false)
            }
        }
        if let merged, merged.text != deviceText {
            // Dated one to two seconds after the device's (or after the Mac's, when the store is copied), so it never
            // has the device's file's size and date: devicectl skips a copy whose source matches the
            // destination in both (a same-size version swap was left unsent). And no later than that, so
            // the indexes the device's client writes stay newer than it (written, above).
            let url = try staging("build-\(device.udid).info")
            try merged.text.write(to: url, atomically: true, encoding: .utf8)
            let base = deviceDate.map { max($0, copyStore ? mac!.date : $0) } ?? (copyStore ? mac!.date : Date())
            // Whole seconds: a second after a date with a fraction could read back as 0.9999999 s after it, which
            // whyCopy takes as the same date, and the device kept its old row.
            let date = Date(timeIntervalSince1970: base.timeIntervalSince1970.rounded(.up) + 1)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            consider(url, "Documents/.build.info")
        }
        for flavor in current {
            try planFlavor(flavor, consider: { consider($0, $1, sizeOnly: $2) })
        }
        // The Mac's region for each game (macRegion), when the device's isn't it: the launcher follows it unless a
        // region was picked on the device. "us" and "eu" files are the same size, so the date says which one the
        // device has (contentDate). Only from a read of the install (GameInstall's snapshot): without one, what the
        // device has stays.
        if let region = macRegionSnapshot() {
            for flavor in flavors {
                let url = try staging("spmacregion-\(flavor.rawValue)")
                let text = macRegion(flavor.product, row: region.rows[flavor.product])
                try text.write(to: url, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.modificationDate: contentDate(text)], ofItemAtPath: url.path)
                consider(url, "Library/" + macRegionFile(flavor))
            }
        }
        func marker(_ text: String) throws -> Copy {
            let url = try staging("spcopying-\(device.udid)-\(text.dropLast()).txt")
            try text.write(to: url, atomically: true, encoding: .utf8)
            return Copy(source: url, destination: copyMarker, size: Int64(text.utf8.count),
                        replacing: library[(copyMarker as NSString).lastPathComponent]?.size ?? 0,
                        sourceDate: attributes(url)?.date)
        }
        let sorted = try ordered(copies, includeMarker: !unfinished, marker: { try marker(copyMarkerCopying) })
        var stale = copyStore ? staleIndexes(onDevice: onDevice, data: data, compactedDataDir: activeCompactedDir,
                                             before: min(mac!.date, deviceDate ?? .distantPast)) : []
        let missingChosen = flavors.filter { !chosenInstalled.contains($0) }
        let keptArchives = archives != nil && !missingChosen.isEmpty
        // All of the Mac's own are used: only the ones the companion added to a set of them go.
        let own = archives == nil && copyStore ? Set(macData.compactMap {
            $0.relative.wholeMatch(of: /data\/data\.([0-9]{3})/).flatMap { Int($0.1) }
        }) : nil
        var unused = keptArchives ? [] : (archives ?? own).map { unusedArchives(onDevice: onDevice, using: $0, data: data) } ?? []
        // With everything sent again, the store on the device is what was sent and nothing else, as on a new
        // device: not the archives and indexes its client made, whose blocks went with the store they were in.
        let left = again ? listed.keys.filter { $0.hasPrefix(prefix) && !namedByContent(String($0.dropFirst(prefix.count))) }
            : Array(leftovers.keys)
        for path in left.sorted() where !considered.contains(path) {
            if path.contains(/^Documents\/Data\/data\/data\.[0-9]{3}$/) {
                if !unused.contains(path) { unused.append(path) }
            } else if !stale.contains(path) { stale.append(path) }
        }
        let bytes = { (paths: [String]) in paths.reduce(Int64(0)) { $0 + (listed[$1]?.size ?? 0) } }
        let snapshot = if !copyStore {
            Transfer.StoreSnapshot()
        } else if activeCompactedDir != nil {
            Transfer.StoreSnapshot(installRoot: nil, watched: watchedSources, selectedArchives: archives,
                                   compactedIndexRoot: data.appending(path: "data"))
        } else {
            Transfer.StoreSnapshot(installRoot: installRoot, watched: watchedSources, selectedArchives: archives)
        }
        var plan = Plan(copies: sorted, staleIndexes: stale, staleIndexBytes: bytes(stale),
                    unusedArchives: unused, unusedArchiveBytes: bytes(unused), keptArchives: keptArchives,
                    storeKept: storeKept, unplayed: unplayed, finishing: finishing && copyStore, unfinished: unfinished && !copyStore,
                    // Also when nothing of the store is left to copy: a copy stopped after its last file. And always after
                    // `copying`, which a config or index that's replaced has too, the store sent before or not.
                    markDone: copyStore && (unfinished || sorted.contains { isStore($0) || $0.destination == copyMarker }) ? try marker(copyMarkerDone) : nil,
                    storeSnapshot: snapshot, again: again)
        let deviceRows = deviceText.flatMap(GameStore.BuildInfo.init)?.byProduct ?? [:]
        if copyStore, !unfinished, !again, activeCompactedDir == nil {
            plan.freeable = freeable(unused, onDevice: onDevice, mac: macData.map(\.relative), copies: sorted,
                                     sameBuilds: chosenInstalled.allSatisfy { game in
                                         deviceRows[game.product].map { $0["Build Key"] == macRows[game.product]?["Build Key"] } ?? true
                                     })
            plan.freeableBytes = bytes(plan.freeable)
        }
        // Only when some of the store goes: with nothing to copy, this sync's own list replaces it all the same. This Mac's
        // word for it counts too, though a list it sent has mostly been acted on by the next Play.
        plan.wanted = considered
        plan.replaced = leftovers.keys.filter { !considered.contains($0) }.sorted()
        plan.listWaits = plan.markDone != nil && ((library[(deleteList as NSString).lastPathComponent]?.size ?? 0) > 0
            || UserDefaults.standard.bool(forKey: deleteListKey(device.udid)))
        let planned = Set(sorted.map(\.destination))
        plan.presentIndexes = macData.compactMap { url, relative, info in
            let copy = Copy(source: url, destination: prefix + relative, size: info.size, replacing: 0, sourceDate: info.date,
                            redated: again ? savedJournal.again : nil)
            return isCDNIndex(copy) && !planned.contains(copy.destination) ? copy : nil
        }
        if again {
            for path in plan.deletions { plan.leftovers[path] = listed[path].map { .init(size: $0.size, date: $0.date) } }
        }
        plan.usesMacData = !plan.deletions.isEmpty || plan.markDone != nil
            || sorted.contains { $0.source.path.hasPrefix(data.path + "/") || copyStore && $0.destination == "Documents/.build.info" }
        return plan
    }

    /// Whether the device's copy of a file (`have`, nil when it has none) is replaced by `source`: when it's
    /// missing or another size, or, unless `sizeOnly`, dated a second or more apart. A device's dates are
    /// devicectl's copy of the Mac's, so a date only says something about a file whose name doesn't.
    static func needsCopy(have: (size: Int64, date: Date)?, source: (size: Int64, date: Date), sizeOnly: Bool) -> Bool {
        whyCopy(have: have, source: source, sizeOnly: sizeOnly) != nil
    }

    /// needsCopy's answer with its reason: nil when the device's copy stays.
    static func whyCopy(have: (size: Int64, date: Date)?, source: (size: Int64, date: Date), sizeOnly: Bool) -> Reason? {
        guard let have else { return .missing }
        guard have.size == source.size else { return .size(device: have.size) }
        return !sizeOnly && abs(have.date.timeIntervalSince(source.date)) >= 1 ? .date(device: have.date) : nil
    }

    /// The log's account of a plan's copies of the store (the archives and their indexes, data/ and the
    /// per-product folders, not the configs, CDN indexes, or generated files): how many for each reason,
    /// and the first `limit` of each with the device's size or date against the Mac's. Empty when the
    /// store isn't copied.
    static func storeSummary(_ copies: [Copy], limit: Int = 5) -> [String] {
        let prefix = "Documents/Data/"
        let store = copies.filter(isStore)
        guard !store.isEmpty else { return [] }
        let missing = store.filter { $0.reason == .missing }
        let sized = store.filter { if case .size = $0.reason { true } else { false } }
        let dated = store.filter { if case .date = $0.reason { true } else { false } }
        let bytes = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        let day = ISO8601DateFormatter()
        func name(_ c: Copy) -> String { String(c.destination.dropFirst(prefix.count)) }
        var lines = ["store: \(SetupStatus.count(store.count, "file")), \(bytes(store.reduce(0) { $0 + $1.size })): \(missing.count) not on the device, \(sized.count) another size, \(dated.count) the same size with another date"]
        for c in sized.prefix(limit) {
            if case .size(let device) = c.reason { lines.append("store: \(name(c)): device \(bytes(device)), Mac \(bytes(c.size))") }
        }
        for c in dated.prefix(limit) {
            if case .date(let device) = c.reason {
                let mac = (try? c.source.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                lines.append("store: \(name(c)): device \(day.string(from: device)), Mac \(mac.map(day.string) ?? "?")")
            }
        }
        if !missing.isEmpty {
            lines.append("store: not on the device: \(missing.prefix(limit).map(name).joined(separator: " "))\(missing.count > limit ? " …" : "")")
        }
        return lines
    }

    /// A file in Data/ (`relative` to it) named by its content: the configs (config/ab/cd/<key>) and the
    /// CDN indexes (indices/<key>.index). Everything else there (the archives, their .idx files, and the
    /// per-product .idx folders) keeps its name as its content changes.
    static func namedByContent(_ relative: String) -> Bool {
        relative.hasPrefix("config/") || relative.hasPrefix("indices/")
    }

    /// Why a copy leaves the device's store as it is (nil: it's copied, or copying wasn't asked for), in this
    /// order: a product is newer on the device (its .build.info row, or an update it made), the Mac's install
    /// isn't the clients' build, it is but hasn't run on the Mac since Battle.net put it there (`unplayed`),
    /// or the device's client wrote `outranking` indexes of its own.
    static func storeKept(copy: Bool, newer: [String], differs: [String], unplayed: [String] = [],
                          outranking: Int) -> StoreKept? {
        !copy ? nil : !newer.isEmpty ? .newerOnDevice(newer)
            : !differs.isEmpty ? .macDiffers(differs) : !unplayed.isEmpty ? .macUnplayed(unplayed)
            : outranking > 0 ? .deviceWrote(outranking) : nil
    }

    /// A game Battle.net updated on this Mac that hasn't run here since. Battle.net's update doesn't leave
    /// a game's part of the shared store finished: it finishes it after the game's next session on the Mac
    /// (its Agent logs an update of the game as each session closes). Copied before that, the store can
    /// hold the game's build in .build.info, with the same Build Key as the device's client, and still not
    /// be readable by it: TBC Anniversary 2.5.6.70577, patched on 2026-10-26 and then not run on the Mac
    /// while Retail's patch rewrote the shared archives, quit on the iPhone after a full copy with "Invalid
    /// schema … for Table StartupFiles". Its first session on the Mac, through Battle.net, was followed by
    /// an update rewriting two archives, ten shared indexes, and the game's own; a copy of those 1.64 GB
    /// and it played. Battle.net's own state (download and patch complete, playable) said nothing.
    /// `patched` is when its build arrived (Data/config/<Build Key>, written as the update starts);
    /// `lastRun` when the game last ran here (the newest file in its folder's Logs/, which the client
    /// writes each session), nil if it never has.
    struct Unplayed: Equatable {
        var product: String
        var patched: Date
        var lastRun: Date?
    }

    /// The files step's line for StoreKept.macUnplayed: the games by name, on the device (its noun).
    static func unplayedLine(_ games: [String], device: String) -> String {
        let one = games.count == 1
        return "This Mac's \(SetupStatus.list(games)) \(one ? "hasn't" : "haven't") run since Battle.net updated \(one ? "it" : "them"), so \(one ? "its" : "their") game data may be unfinished and the \(device)'s was left as it is; the game fetches what it needs itself. Play \(one ? "it" : "each") once on this Mac through Battle.net, and the next Play copies \(one ? "it" : "them")."
    }

    /// Whether a game whose build arrived at `patched` (nil: unknown, so nothing says it's unfinished) and
    /// that last ran at `lastRun` (nil: never) hasn't run since.
    static func unplayed(patched: Date?, lastRun: Date?) -> Bool {
        guard let patched else { return false }
        return lastRun.map { $0 < patched } ?? true
    }

    /// The `games` (product, folder) whose builds in `rows` (the install's .build.info by product) are
    /// unplayed on the install at `root`. Dates only: nothing in the store is read.
    static func unplayedSincePatch(root: URL, rows: [String: [String: String]],
                                   games: [(product: String, folder: String)]) -> [Unplayed] {
        games.compactMap { game in
            guard let key = rows[game.product]?["Build Key"], key.count > 4,
                  let patched = attributes(root.appending(path: "Data/" + configPath(key)))?.date else { return nil }
            let logs = root.appending(path: "\(game.folder)/Logs")
            let names = (try? FileManager.default.contentsOfDirectory(atPath: logs.path)) ?? []
            let lastRun = names.compactMap { attributes(logs.appending(path: $0))?.date }.max()
            return unplayed(patched: patched, lastRun: lastRun)
                ? Unplayed(product: game.product, patched: patched, lastRun: lastRun) : nil
        }
    }

    /// config/ab/cd/abcd…, where a config is in Data/.
    static func configPath(_ key: String) -> String { "config/\(key.prefix(2))/\(key.dropFirst(2).prefix(2))/\(key)" }

    /// The archives on the device not in `used` (a successful GameStore run for the device's flavors,
    /// never empty). Only data.NNN files, and only ones the Mac has too or that are dated as only the companion
    /// dates files (GameStoreCompactor.contentDates), so nothing the device's client made itself is deleted.
    private static func unusedArchives(onDevice: [String: (size: Int64, date: Date)], using used: Set<Int>,
                                       data: URL) -> [String] {
        guard !used.isEmpty else { return [] }
        return onDevice.keys.sorted().filter { path in
            guard let n = path.firstMatch(of: /^Documents\/Data\/data\/data\.([0-9]{3})$/) else { return false }
            return !used.contains(Int(n.1)!) && (GameStoreCompactor.contentDates.contains(onDevice[path]!.date)
                || FileManager.default.fileExists(atPath: data.appending(path: "data/data.\(n.1)").path))
        }
    }

    /// Which of the `unused` archives can go with nothing copied. They're unused by the Mac's indexes and its builds of
    /// the ticked games, which says nothing about a store that has others: after a patch, or with the Mac's archives
    /// where compacted ones are to go, the device's own indexes may still need them. So all of them or none: only
    /// when the device's indexes are the Mac's, every one and no other, and its rows for the games are the same builds.
    private static func freeable(_ unused: [String], onDevice: Device.Files, mac: [String], copies: [Copy], sameBuilds: Bool) -> [String] {
        let isIndex = { (path: String) in path.hasPrefix("Documents/Data/data/") && path.hasSuffix(".idx") }
        let device = Set(onDevice.keys.filter(isIndex)), wanted = Set(mac.map { "Documents/Data/" + $0 }.filter(isIndex))
        return sameBuilds && !device.isEmpty && device == wanted && !copies.contains { isIndex($0.destination) } ? unused : []
    }

    /// About how many devicectl calls copying all of the install's Data/ again takes: the CDN's indexes in folders, two
    /// calls each (Transfer.run), a config's one, and a file of the store's three (send). A compacted store has fewer.
    static func callsToCopyAgain() -> Int { callsToCopyAgain(macFiles(Flavor.installRoot.appending(path: "Data")).map { ($0.relative, $0.info.size) }) }

    static func callsToCopyAgain(_ files: [(relative: String, size: Int64)]) -> Int {
        let indexes = files.filter { $0.relative.hasPrefix("indices/") }, store = files.filter { !namedByContent($0.relative) }.count
        let full = max((indexes.count + indexBatchFiles - 1) / max(indexBatchFiles, 1),
                       Int((indexes.reduce(0) { $0 + $1.size } + indexBatchBytes - 1) / indexBatchBytes))
        // The first by itself and the first folder a small one.
        return min(indexes.count, 1 + 2 * (full + 1)) + files.count - indexes.count - store + 3 * store
    }

    /// What the flavors need on a device, from the Mac's install: when copying a compacted subset
    /// saves at least 4 GB, returns the compacted footprint (~51 GB for Forever instead of ~147 GB
    /// shared with Retail); otherwise sums the archives they use, the rest of Data/, and .build.info.
    /// Slow (reads every index; a few seconds), so the caller caches it.
    static func size(of flavors: [Flavor], compact: Bool = true) async throws -> Int64 {
        let installed = flavors.filter(Flavor.installed.contains)
        let subset = !Flavor.installed.allSatisfy(flavors.contains)
        if subset && compact && !installed.isEmpty {
            let analysis = try await Task.detached {
                try GameStoreCompactor.analyze(root: Flavor.installRoot, products: installed.map(\.product))
            }.value
            if analysis.savingsBytes >= GameStoreCompactor.defaultMinSavingsBytes {
                let chosenProducts = Set(installed.map(\.product))
                return try await Task.detached {
                    let data = Flavor.installRoot.appending(path: "Data")
                    var total = (attributes(buildInfo)?.size ?? 0) + analysis.compactedBytes
                    for (_, relative, info) in macFiles(data) {
                        if relative.hasPrefix("data/") { continue }
                        if !namedByContent(relative), let slash = relative.firstIndex(of: "/") {
                            let top = String(relative[..<slash])
                            if top != "ecache" && !chosenProducts.contains(top) { continue }
                        }
                        total += info.size
                    }
                    try Task.checkCancellation()
                    return total
                }.value
            }
        }
        let used = subset ? try await archives(installed) : nil
        return try await Task.detached {
            let data = Flavor.installRoot.appending(path: "Data")
            var total = attributes(buildInfo)?.size ?? 0
            for (_, relative, info) in macFiles(data) {
                if let used, let n = relative.firstMatch(of: /^data\/data\.([0-9]{3})$/), !used.contains(Int(n.1)!) {
                    continue
                }
                total += info.size
            }
            try Task.checkCancellation()
            return total
        }.value
    }

    /// When the install last changed (its .build.info), to know when a cached size is out of date.
    static var installDate: Date? { GameInstall.known?.buildInfoDate }

    /// The index files in the device's Documents/Data/ that a patch replaced on the Mac (Retail 12.1.0 ->
    /// 12.1.5 left 0.33 GB): local CASC indexes (.idx) and CDN archive indexes (indices/*.index) the Mac
    /// doesn't have. Only files older than `before` (the older of the Mac's .build.info and the device's,
    /// which has the Mac's date from the last copy), so nothing the device's client wrote since then; and
    /// an .idx only when the Mac has another index for its bucket (the first two hex digits of the name,
    /// e.g. 0a00000012.idx), which the sync copies, so a bucket never loses its last index, even if the
    /// Mac's Data/ is half gone.
    private static func staleIndexes(onDevice: [String: (size: Int64, date: Date)], data: URL,
                                     compactedDataDir: URL? = nil, before patched: Date) -> [String] {
        let prefix = "Documents/Data/"
        var macBuckets: [String: Set<String>] = [:]  // directory -> buckets
        var compactedMaxVersion: [String: Int] = [:] // bucket hex -> version in compactedDataDir
        if let compactedDataDir {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: compactedDataDir.path)) ?? []
            for name in names where name.hasSuffix(".idx") && name.count == 14 {
                if let ver = Int(name.dropFirst(2).prefix(8), radix: 16) {
                    let b = String(name.prefix(2))
                    compactedMaxVersion[b] = max(compactedMaxVersion[b] ?? -1, ver)
                }
            }
        }
        var deletions: [String] = []
        for (path, info) in onDevice.sorted(by: { $0.key < $1.key }) where path.hasPrefix(prefix) {
            let relative = String(path.dropFirst(prefix.count))
            let dir = (relative as NSString).deletingLastPathComponent
            let name = (relative as NSString).lastPathComponent
            // When replacing with a compacted store, any device data/*.idx strictly below the
            // compacted bucket's version is superseded regardless of its mtime.
            let supersededByCompacted: Bool = if dir == "data", compactedDataDir != nil,
                                                 name.hasSuffix(".idx"), name.count == 14,
                                                 let ver = Int(name.dropFirst(2).prefix(8), radix: 16),
                                                 let maxVer = compactedMaxVersion[String(name.prefix(2))] {
                ver < maxVer
            } else {
                false
            }
            guard info.date < patched || supersededByCompacted else { continue }
            let sourceDir = (dir == "data" && compactedDataDir != nil) ? compactedDataDir! : data.appending(path: dir)
            guard name.hasSuffix(".idx") || (dir == "indices" && name.hasSuffix(".index")),
                  !FileManager.default.fileExists(atPath: sourceDir.appending(path: name).path) else { continue }
            if name.hasSuffix(".index") {
                deletions.append(path)
                continue
            }
            if macBuckets[dir] == nil {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: sourceDir.path)) ?? []
                macBuckets[dir] = Set(names.filter { $0.hasSuffix(".idx") && $0.count == 14 }.map { String($0.prefix(2)) })
            }
            if name.count == 14, macBuckets[dir]!.contains(String(name.prefix(2))) { deletions.append(path) }
        }
        return deletions
    }

    /// The paths the launcher deletes, and then the list itself, as soon as Slashplayed is opened on the device: before
    /// it reads the copy marker, and whether or not a game is started. So a list is only ever there when the store that's
    /// there can do without what it names, whatever happens next: it goes after the last file and before `done`.
    static let deleteList = "Library/spdelete.txt"

    /// Set while the last list this Mac sent the device named anything: a listing can leave the list out.
    static func deleteListKey(_ udid: String) -> String { "deleteListSent.\(udid)" }

    /// Writes the delete list for the launcher, replacing any older one, which may name a file the Mac has again.
    /// Sent with nothing to delete too: whether an older one is there can't be asked. devicectl leaves files out of
    /// a listing without an error, a fetch fails the same way for a file that isn't there as for others, and the list
    /// may be another Mac's.
    /// A list that names anything goes after an empty one. devicectl skips a copy whose size and date (in whole
    /// seconds) match the file there, and reports success: an older list as long as this one, with its date, stayed,
    /// and the launcher deleted what that one named. An empty list is never as long as one that isn't, so neither
    /// copy is skipped over a list that names other files. The first is done, its retries too, before the second
    /// starts, and a stop in between leaves a list that deletes nothing.
    ///
    /// Among them may be what a store that was replaced left behind (CopyJournal.leftovers): indexes the game would read
    /// instead of the ones sent. So a list that names any has to be seen there, whole, or, if Slashplayed was opened
    /// meanwhile and took it, those files gone; else it goes once more, and then this fails, before `done`.
    static func sendDeletions(_ paths: [String], to device: Device) async throws {
        try await writeDeletions(paths, to: device)
        let old = CopyJournal.Store(udid: device.udid).load().leftovers.filter { paths.contains($0.key) }
        guard !old.isEmpty else { return }
        let size = Int64(paths.reduce(0) { $0 + $1.utf8.count + 1 })
        func arrived() async throws -> Bool {
            if let there = try await device.files(in: "Library", recursive: false)[(deleteList as NSString).lastPathComponent] { return there.size == size }
            let files = try await device.files(in: "Documents", recursive: true)
            return !files.isEmpty && !files.contains { path, file in old["Documents/" + path] == Transfer.Stamp(size: file.size, date: file.date) }
        }
        if try await arrived() { return }
        try await writeDeletions(paths, to: device)
        guard try await arrived() else { throw Failure("The list didn't arrive on the \(device.noun). Press Play again to finish.") }
    }

    private static func writeDeletions(_ paths: [String], to device: Device) async throws {
        let list = try staging("spdelete.txt"), empty = try staging("spdelete-empty.txt")
        try paths.map { $0 + "\n" }.joined().write(to: list, atomically: true, encoding: .utf8)
        try Data().write(to: empty, options: .atomic)
        try await device.copy(empty, to: deleteList)
        UserDefaults.standard.set(paths.isEmpty ? nil : true, forKey: deleteListKey(device.udid))
        if !paths.isEmpty { try await device.copy(list, to: deleteList) }
    }

    /// The data.NNN archives the flavors' current builds use (GameStore; reads every index, a few seconds).
    private static func archives(_ flavors: [Flavor]) async throws -> Set<Int> {
        let usage = try await Task.detached {
            try GameStore.archives(root: Flavor.installRoot, products: flavors.map(\.product))
        }.value
        guard !usage.archives.isEmpty else {
            throw Failure("Found no game store archives for \(flavors.map(\.name).joined(separator: ", ")).")
        }
        return usage.archives
    }

    /// Makes sure the device has Library/spidentity, the small identity file login needs from the Mac
    /// (MacIdentity); without it login sits at "Connecting". A new device needs it once. True if it was sent.
    /// `library` is the device's Library, as plan's.
    static func sendIdentityIfMissing(to device: Device, library: Device.Files) async throws -> Bool {
        if library["spidentity"] != nil { return false }
        let out = try staging("spidentity")
        try MacIdentity.contents().write(to: out)
        try await device.copy(out, to: "Library/spidentity")
        return true
    }

    /// The game's .flavor.info, as Battle.net writes it in the game's folder: its product, as a one-column
    /// table.
    static func flavorInfo(_ flavor: Flavor) -> String { "Product Flavor!STRING:0\n\(flavor.product)\n" }

    private static func planFlavor(_ flavor: Flavor, consider: (URL, String, Bool) -> Void) throws {
        let folder = "Documents/\(flavor.folder)"
        let info = try staging(".flavor-\(flavor.rawValue).info")
        try flavorInfo(flavor).write(to: info, atomically: true, encoding: .utf8)
        consider(info, "\(folder)/.flavor.info", true)

        // Never its Config.wtf, the player's settings: a listing that leaves the file out looks like a device
        // without one, and a file sent on that word replaces theirs. The launcher makes a missing one itself before
        // every start, from the same row (spmacregion-<flavor>; launcher.m's game_region), and it can see the disk.
        // Not the addons: the device app carries them (ClientAssembly.addonFiles), and its launcher puts them
        // in the game's folder before each start (apps/client/spcdn.m's sp_addons_place), so a game the
        // device installed itself has them too.
    }

    /// Library/spmacregion-<flavor>: the Mac install's region for the game, which the launcher follows when no
    /// region was picked on the device (spcdn.h's sp_game_region). Its own file, since the device rewrites its
    /// .build.info row (an Update, a pick), so that row can't say the Mac's any more (issue #132).
    static func macRegionFile(_ flavor: Flavor) -> String { "spmacregion-\(flavor.rawValue)" }

    /// That file: the install's row's Branch and Tags for `product`, as a one-row table, or the header alone when
    /// the Mac has no region for it (no row, or one with no Branch), so an earlier one stops counting.
    static func macRegion(_ product: String, row: [String: String]?) -> String {
        var text = "Product!STRING:0|Branch!STRING:0|Tags!STRING:0\n"
        if let branch = row?["Branch"]?.lowercased(), !branch.isEmpty { text += "\(product)|\(branch)|\(row?["Tags"] ?? "")\n" }
        return text
    }

    /// A date made from a file's text, for a generated file whose size doesn't change with it: devicectl gives the
    /// device's copy the Mac's date, so the same date there is the same text. One of 2^28 dates, 2 s apart (whyCopy
    /// takes dates under a second apart as one), from 2001 to 2018, so never the date of a file an earlier companion
    /// sent as it wrote it.
    static func contentDate(_ text: String) -> Date {
        let n = SHA256.hash(data: Data(text.utf8)).prefix(4).reduce(0) { $0 << 8 | Int($1) }
        return Date(timeIntervalSince1970: TimeInterval(1_000_000_000 + n % (1 << 28) * 2))
    }

    // MARK: Files

    private static var buildInfo: URL { Flavor.installRoot.appending(path: ".build.info") }

    /// Files rewritten harmlessly by Battle.net (`shmem`) or Finder (`.DS_Store`) that shouldn't
    /// trigger mid-copy replans (matching `recentWrite`'s `shmem` skip).
    static func isVolatileSource(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name == "shmem" || name == ".DS_Store"
    }

    private static func attributes(_ url: URL) -> (size: Int64, date: Date)? {
        var attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        if attrs?[.type] as? FileAttributeType == .typeSymbolicLink {
            attrs = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        }
        guard let attrs,
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let date = attrs[.modificationDate] as? Date else { return nil }
        return (size, date)
    }

    /// A file's live size and modification date on disk (uncached: URL.resourceValues caches across
    /// calls on the same URL, which would miss mid-copy deletes or Battle.net updates), or nil if it
    /// isn't a regular file.
    static func fileStamp(_ url: URL) -> Transfer.Stamp? {
        attributes(url).map { Transfer.Stamp(size: $0.size, date: $0.date) }
    }

    /// Persists full-precision Mac source stamps and known-dirty destinations per device across
    /// interrupted, cancelled, or force-quit transfers (cleared only once the store copy finishes
    /// cleanly). Lets the next fresh Play catch sub-second same-size rewrites that `whyCopy`'s 1 s
    /// Mac-vs-device timestamp tolerance would otherwise skip.
    struct CopyJournal: Equatable, Sendable {
        /// Sendable handle for loading, saving, and clearing one device's `CopyJournal` in UserDefaults
        /// (pass an isolated `suiteName` in tests). What this process saved is kept here too, and read from here:
        /// UserDefaults can give back what it had before. macOS drops every process's cached preferences whenever it
        /// puts managed ones together again, and a read then can overtake a write still on its way to cfprefsd (22 ms
        /// in a trial). A copy of everything again once began from the journal of the one just finished that way, and
        /// took its files for sent. What's written does arrive, so the next launch reads it from there.
        struct Store: Equatable, Sendable {
            let udid: String
            let suiteName: String?

            init(udid: String, suiteName: String? = nil) {
                self.udid = udid
                self.suiteName = suiteName
            }

            private func defaults() -> UserDefaults {
                suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
            }

            private static let saved = Locked<[String: CopyJournal]>([:])
            private var key: String { "\(suiteName ?? "") \(udid)" }

            func load() -> CopyJournal {
                Self.saved.withLock { $0[key] ?? CopyJournal.load(for: udid, defaults: defaults()) }
            }

            func save(_ journal: CopyJournal) {
                // In the lock, so the last one saved is the last one written.
                Self.saved.withLock {
                    $0[key] = journal
                    journal.save(for: udid, defaults: defaults())
                }
            }

            /// A copy finished: all but the leftovers goes.
            func clear() { save(CopyJournal(leftovers: load().leftovers)) }

            /// As after a launch: only what's in UserDefaults is known (for the tests).
            static func forget() { saved.value = [:] }
        }

        /// Exact Mac `(size, date)` copied to the device during an unfinished sync.
        var copiedStamps: [String: Transfer.Stamp] = [:]
        /// Destinations known to have changed on the Mac before an interrupted sync finished.
        var dirty: Set<String> = []
        /// When the person asked for everything to be copied again (Pipeline.copyEverythingAgain), until a copy
        /// has done it: every file of Data/ that isn't in `copiedStamps` goes, whatever the device's looks like, from
        /// a store packed since then.
        var again: Date?
        /// The files of the store that copy replaced that the launcher was told to delete (as they were listed). It
        /// does when the app is next opened, and until then every sync's delete list, which replaces the last one, names
        /// them. Kept once the copy is done: a file there with another size or date is a new one.
        var leftovers: [String: Transfer.Stamp] = [:]
        /// While everything goes again (`again`): the files seen empty on the device just before they went, or listed no
        /// more once an empty one was sent (GameFiles.send), whose size alone then says they were replaced (notReplaced).
        var emptied: Set<String> = []
        /// Those the device didn't show as they were sent, once all had gone. Each goes after an empty one the next
        /// time, so its size settles it: a devicectl that lists other dates than it was given can't keep the copy
        /// from finishing, and every game from starting.
        var notShown: Set<String> = []
        /// The device's store was whole until this copy wrote `copying`, and no file of the store has been replaced
        /// since: the copy can still be called off (Pipeline.syncGameFiles). Nil until the request's first copy, and
        /// false for good from the first file on: what else is known of that one can be forgotten (`invalidate`).
        var untouched: Bool?

        private struct Stored: Codable {
            struct Entry: Codable {
                var size: Int64
                var referenceTime: Double
            }
            var copied: [String: Entry]
            var dirty: [String]
            var again: Double?
            var leftovers: [String: Entry]?
            var emptied: [String]?
            var notShown: [String]?
            var untouched: Bool?
        }

        private static func key(for udid: String) -> String { "copyJournal.\(udid)" }

        static func load(for udid: String, defaults: UserDefaults = .standard) -> CopyJournal {
            guard let data = defaults.data(forKey: key(for: udid)),
                  let decoded = try? JSONDecoder().decode(Stored.self, from: data) else { return CopyJournal() }
            let stamps = decoded.copied.mapValues {
                Transfer.Stamp(size: $0.size, date: Date(timeIntervalSinceReferenceDate: $0.referenceTime))
            }
            return CopyJournal(copiedStamps: stamps, dirty: Set(decoded.dirty),
                               again: decoded.again.map(Date.init(timeIntervalSinceReferenceDate:)),
                               leftovers: (decoded.leftovers ?? [:]).mapValues {
                                   Transfer.Stamp(size: $0.size, date: Date(timeIntervalSinceReferenceDate: $0.referenceTime))
                               },
                               emptied: Set(decoded.emptied ?? []), notShown: Set(decoded.notShown ?? []),
                               untouched: decoded.untouched)
        }

        func save(for udid: String, defaults: UserDefaults = .standard) {
            if self == CopyJournal() {
                defaults.removeObject(forKey: Self.key(for: udid))
                return
            }
            let stored = Stored(
                copied: copiedStamps.mapValues { .init(size: $0.size, referenceTime: $0.date.timeIntervalSinceReferenceDate) },
                dirty: dirty.sorted(), again: again?.timeIntervalSinceReferenceDate,
                leftovers: leftovers.isEmpty ? nil : leftovers.mapValues { .init(size: $0.size, referenceTime: $0.date.timeIntervalSinceReferenceDate) },
                emptied: emptied.isEmpty ? nil : emptied.sorted(), notShown: notShown.isEmpty ? nil : notShown.sorted(),
                untouched: untouched)
            if let data = try? JSONEncoder().encode(stored) {
                defaults.set(data, forKey: Self.key(for: udid))
            }
        }

        /// Whether Copy Everything Again can be called off at `error`, the device having kept the file an empty one was
        /// to replace: it was the store's first, so the store is as it was.
        func canCallOff(_ error: Error) -> Bool {
            guard again != nil, untouched == true, let kept = error as? NotEmptied else { return false }
            return !copiedStamps.keys.contains { GameFiles.isStore($0) } && !dirty.contains { GameFiles.isStore($0) && $0 != kept.destination }
        }

        /// Everything is to go again. One asked for before and not done is carried on with, not begun again.
        mutating func askAgain(at date: Date = Date()) {
            if again == nil { self = CopyJournal(again: date, leftovers: leftovers) }
        }

        /// These were replaced on the device, or may have been.
        mutating func touched(_ destinations: some Sequence<String>) {
            if untouched == true, destinations.contains(where: GameFiles.isStore) { untouched = false }
        }

        mutating func recordCopied(_ stamps: [String: Transfer.Stamp]) {
            touched(stamps.keys)
            for (dest, stamp) in stamps where dest != GameFiles.copyMarker && !GameFiles.isVolatileSource(dest) {
                copiedStamps[dest] = stamp
                dirty.remove(dest)
            }
        }

        mutating func markDirty(_ destinations: [String]) {
            for dest in destinations where dest != GameFiles.copyMarker && !GameFiles.isVolatileSource(dest) {
                copiedStamps.removeValue(forKey: dest)
                dirty.insert(dest)
            }
        }

        mutating func invalidate(_ destinations: [String]) {
            touched(destinations)
            for dest in destinations {
                copiedStamps.removeValue(forKey: dest)
            }
        }
    }

    /// Executes a planned batch of game-file copies with drop-retry-aware progress and throughput
    /// measurement (freezing in-flight estimates while waiting on a drop, measuring only the winning
    /// command over a monotonic clock, resetting rate across USB link changes), full-precision source
    /// and store-path validation across the whole transfer and before each `markDone` attempt so
    /// Battle.net updates trigger a replan before marking `done`, and clean partial/finalization failure
    /// reporting across replan passes. Across Play presses, `GameFiles.plan` avoids re-copying finished
    /// files by comparing against the device's file listing and `CopyJournal`.
    enum Transfer {
        /// A Mac source file's live size and modification date on disk.
        struct Stamp: Equatable, Sendable {
            var size: Int64
            var date: Date
        }

        /// A Mac source file whose full-precision identity must remain unchanged until the transfer pass
        /// finishes, preventing `markDone` from running over a store modified mid-copy.
        struct WatchedSource: Equatable, Sendable {
            var source: URL
            var destination: String
            var stamp: Stamp
        }

        /// Plan-time snapshot of the Mac store (both file stamps and live path set), used to detect
        /// modified, deleted, or newly added store files before finalizing `done`.
        struct StoreSnapshot: Equatable, Sendable {
            /// Mac install root (`Data/` lives underneath), nil when no store copy is active or when
            /// copying from a compacted store (which uses `compactedIndexRoot` instead).
            var installRoot: URL?
            /// Plan-time full-precision stamps for `.build.info` and all relevant non-volatile store files.
            var watched: [WatchedSource] = []
            /// Selected archive numbers (`data.NNN`) for subset devices, or nil for all archives.
            var selectedArchives: Set<Int>?
            /// Mac `Data/data/` directory watched for newly added `.idx` files when copying a compacted store.
            var compactedIndexRoot: URL? = nil
        }

        /// Differences detected between a snapshotted store and live Mac disk state.
        struct SnapshotDiff: Equatable, Sendable {
            var gone: [String] = []
            var changed: [String] = []
            var added: [String] = []
            var all: [String] { gone + changed + added }
            var isEmpty: Bool { gone.isEmpty && changed.isEmpty && added.isEmpty }
        }

        /// Thrown before a `markDone` attempt (including retries after drop backoff) when the Mac store
        /// changed, aborting retries immediately so the caller replans instead of writing `done`.
        struct StaleSnapshot: Error, NonRetryableError {
            var diff: SnapshotDiff
        }

        /// Confirmed user-facing files carried across replan passes, keyed by destination so a file
        /// re-copied on a later pass is counted once at its latest size.
        struct ConfirmedLedger: Equatable, Sendable {
            private(set) var files: [String: Int64] = [:]
            var count: Int { files.count }
            var bytes: Int64 { files.values.reduce(0, +) }
            var isEmpty: Bool { files.isEmpty }

            mutating func record(_ destination: String, bytes: Int64) {
                guard destination != GameFiles.copyMarker else { return }
                files[destination] = bytes
            }

            mutating func invalidate(_ destinations: [String]) {
                for dest in destinations { files.removeValue(forKey: dest) }
            }

            mutating func merge(_ other: ConfirmedLedger) {
                for (dest, size) in other.files { files[dest] = size }
            }
        }

        struct ActiveFile: Equatable, Sendable {
            var index: Int
            var destination: String
        }

        /// Live snapshot of a running or finished transfer, for the window's progress bar and detail.
        /// Excludes the internal `Library/spcopying.txt` marker from user-facing file and byte counts.
        struct Progress: Equatable, Sendable {
            /// Monotonic snapshot sequence number so main-actor UI updates ignore out-of-order deliveries.
            var sequence: Int
            /// Link revision when this snapshot's `measuredRate` was computed.
            var rateEpoch: Int
            var completedFiles: Int
            var goneFiles: Int
            var totalFiles: Int
            var completedBytes: Int64
            var inFlightBytes: Int64
            var totalBytes: Int64
            var currentFile: ActiveFile?
            var retrying: Device.DropEvent?
            /// Throughput (bytes/s) across files transferred on the current link, nil until enough bytes have gone.
            var measuredRate: Double?

            var fractionCompleted: Double {
                guard totalBytes > 0 else {
                    return totalFiles > 0 ? min(1, max(0, Double(completedFiles) / Double(totalFiles))) : 1
                }
                return min(1, max(0, Double(completedBytes + inFlightBytes) / Double(totalBytes)))
            }

            var confirmedFraction: Double {
                guard totalBytes > 0 else {
                    return totalFiles > 0 ? min(1, max(0, Double(completedFiles) / Double(totalFiles))) : 1
                }
                return min(1, max(0, Double(completedBytes) / Double(totalBytes)))
            }
        }

        struct Result: Equatable, Sendable {
            /// User-facing files copied cleanly in this pass (excluding the internal copy marker, gone, and changed files).
            var copiedFiles: Int
            /// User-facing bytes copied cleanly in this pass.
            var copiedBytes: Int64
            /// Per-destination confirmed sizes from this pass (excluding invalidated files).
            var confirmed: ConfirmedLedger = ConfirmedLedger()
            /// Exact full-precision Mac source stamps for files copied cleanly in this pass.
            var copiedStamps: [String: Stamp] = [:]
            /// Non-volatile files copied in this pass, for revalidation before each `markDone` attempt.
            var copiedWatched: [WatchedSource] = []
            /// Destinations whose Mac source disappeared before, during, or after their copy in this pass.
            var gone: [String]
            /// Destinations whose Mac source was modified in place before, during, or after their copy in this pass.
            var changed: [String]
            /// New store destinations that appeared on the Mac during this pass.
            var added: [String] = []
            /// Wall time (monotonic) spent in winning copy commands across cleanly copied files.
            var copyDuration: TimeInterval

            /// Destinations that require a replan pass before the store can be marked done.
            var needsReplan: [String] { gone + changed + added }
        }

        /// Thrown when a copy fails partway (never wraps CancellationError). Carries exact confirmed
        /// user-file progress (excluding the internal copy marker and any file that already changed on
        /// the Mac before the failure) for failure UI, diagnostics, and interrupted-copy journaling.
        struct PartialFailure: Error {
            var destination: String
            var underlying: Error
            var completedFiles: Int
            var totalFiles: Int
            var completedBytes: Int64
            var totalBytes: Int64
            var confirmed: ConfirmedLedger = ConfirmedLedger()
            var copiedStamps: [String: Stamp] = [:]
            var gone: [String]
            var changed: [String]
            var added: [String] = []

            /// True once at least one user-facing (non-marker) file completed before the failure.
            var hasRealProgress: Bool { completedFiles > 0 }

            /// Confirmed fraction completed (0...1) for the failed step's progress bar, or nil if no
            /// user-facing file finished yet.
            var confirmedFraction: Double? {
                guard hasRealProgress else { return nil }
                guard totalBytes > 0 else {
                    return totalFiles > 0 ? min(1, max(0, Double(completedFiles) / Double(totalFiles))) : nil
                }
                return min(1, max(0, Double(completedBytes) / Double(totalBytes)))
            }
        }

        private struct AttemptState: Sendable {
            var started: TimeInterval
            var waitingToRetry = false
            var retrying: Device.DropEvent?
        }

        /// Re-checks `snapshot.watched` (first) plus `extraCopied` at full local precision, and when
        /// `snapshot.installRoot` is present also enumerates live store files under `Data/` to detect
        /// newly added store archives or indexes (always skipping volatile `shmem`).
        static func validateSnapshot(
            _ snapshot: StoreSnapshot,
            extraCopied: [WatchedSource] = [],
            sourceStamp: @Sendable (URL) -> Stamp? = { GameFiles.fileStamp($0) }
        ) -> SnapshotDiff {
            var gone: [String] = [], changed: [String] = [], added: [String] = []
            var seenGone: Set<String> = [], seenChanged: Set<String> = []
            var checkedKeys: Set<String> = []
            for item in snapshot.watched + extraCopied where !GameFiles.isVolatileSource(item.destination) {
                let key = "\(item.source.path)\0\(item.destination)"
                guard checkedKeys.insert(key).inserted else { continue }
                guard let live = sourceStamp(item.source) else {
                    if seenGone.insert(item.destination).inserted {
                        gone.append(item.destination)
                        if seenChanged.remove(item.destination) != nil {
                            changed.removeAll { $0 == item.destination }
                        }
                    }
                    continue
                }
                if live != item.stamp, !seenGone.contains(item.destination),
                   seenChanged.insert(item.destination).inserted {
                    changed.append(item.destination)
                }
            }
            if let root = snapshot.installRoot {
                let known = Set(snapshot.watched.map(\.destination))
                let prefix = "Documents/Data/"
                let data = root.appending(path: "Data")
                var seenAdded: Set<String> = []
                for (_, relative, _) in GameFiles.macFiles(data) {
                    guard !GameFiles.namedByContent(relative), !GameFiles.isVolatileSource(relative) else { continue }
                    if let archives = snapshot.selectedArchives,
                       let n = relative.firstMatch(of: /^data\/data\.([0-9]{3})$/),
                       !archives.contains(Int(n.1)!) {
                        continue
                    }
                    let dest = prefix + relative
                    if !known.contains(dest), seenAdded.insert(dest).inserted {
                        added.append(dest)
                    }
                }
                added.sort()
            } else if let idxRoot = snapshot.compactedIndexRoot {
                let known = Set(snapshot.watched.map(\.destination))
                let names = (try? FileManager.default.contentsOfDirectory(atPath: idxRoot.path)) ?? []
                var seenAdded: Set<String> = []
                for name in names where name.hasSuffix(".idx") {
                    let dest = "Documents/Data/data/" + name
                    if !known.contains(dest), seenAdded.insert(dest).inserted {
                        added.append(dest)
                    }
                }
                added.sort()
            }
            return SnapshotDiff(gone: gone, changed: changed, added: added)
        }

        /// Writes the `done` copy marker through `copyFile`, revalidating `snapshot` + `extraCopied`
        /// off the main actor before EVERY attempt (including retries after drop backoff). Persists any
        /// detected dirty/gone changes into `journal` and throws `StaleSnapshot` if the store changed
        /// before an attempt so callers replan instead of marking a stale store done; clears `journal`
        /// once `done` succeeds.
        static func writeDoneMarker(
            _ marker: Copy,
            snapshot: StoreSnapshot,
            extraCopied: [WatchedSource] = [],
            journal: CopyJournal.Store? = nil,
            sourceStamp: @escaping @Sendable (URL) -> Stamp? = { GameFiles.fileStamp($0) },
            copyFile: (_ marker: Copy, _ beforeAttempt: @escaping @Sendable () async throws -> Void) async throws -> Void
        ) async throws {
            try await copyFile(marker) {
                let diff = await Task.detached {
                    validateSnapshot(snapshot, extraCopied: extraCopied, sourceStamp: sourceStamp)
                }.value
                try Task.checkCancellation()
                if !diff.isEmpty {
                    if let journal {
                        var current = journal.load()
                        current.markDirty(diff.changed)
                        current.invalidate(diff.gone)
                        journal.save(current)
                    }
                    throw StaleSnapshot(diff: diff)
                }
            }
            journal?.clear()
        }

        /// Merges confirmed files from earlier replan passes into a current-pass `PartialFailure`,
        /// removing any destination superseded by `planned` (or invalidated by `gone`/`changed`) before
        /// merging the current pass's completed files so a failed replacement never stays confirmed.
        static func combine(_ failure: PartialFailure, prior: ConfirmedLedger, planned: [Copy]) -> PartialFailure {
            guard !prior.isEmpty else { return failure }
            var completed = prior
            let plannedDestinations = planned.compactMap { $0.destination == GameFiles.copyMarker ? nil : $0.destination }
            completed.invalidate(plannedDestinations)
            completed.invalidate(failure.gone + failure.changed)
            completed.merge(failure.confirmed)
            var plannedAll = completed.files
            let skipped = Set(failure.gone + failure.changed)
            for copy in planned where copy.destination != GameFiles.copyMarker && !skipped.contains(copy.destination) {
                plannedAll[copy.destination] = copy.size
            }
            let totalFiles = max(completed.count, plannedAll.count)
            let totalBytes = max(completed.bytes, plannedAll.values.reduce(0, +))
            return PartialFailure(
                destination: failure.destination, underlying: failure.underlying,
                completedFiles: completed.count, totalFiles: totalFiles,
                completedBytes: completed.bytes, totalBytes: totalBytes,
                confirmed: completed, copiedStamps: failure.copiedStamps,
                gone: failure.gone, changed: failure.changed, added: failure.added)
        }

        /// Copies `copies` in order through `copyFile`. `now` is a monotonic clock in seconds (defaulting
        /// to `ProcessInfo.processInfo.systemUptime`), `rateEpoch` increments whenever the transport link
        /// changes so throughput resets cleanly, `storeSnapshot` is re-validated along with every copied
        /// file immediately before returning (and before throwing `PartialFailure` or `CancellationError`),
        /// `journal` persists copied stamps and dirty destinations continuously as each file finishes or
        /// changes (surviving failures, cancellations, `markDone` drops, and unexpected exits), and
        /// `CancellationError` is always rethrown unwrapped. `indexes` (nil: every file
        /// goes by itself) sends CDN indexes together and says what the device then has.
        static func run(
            _ copies: [Copy],
            storeSnapshot: StoreSnapshot = StoreSnapshot(),
            journal: CopyJournal.Store? = nil,
            initialRate: Double = 34e6,
            tickInterval: Duration = .milliseconds(500),
            now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
            rateEpoch: @escaping @Sendable () -> Int = { 0 },
            sourceStamp: @escaping @Sendable (URL) -> Stamp? = { GameFiles.fileStamp($0) },
            onProgress: (@Sendable (Progress) -> Void)? = nil,
            indexes: IndexFolder? = nil,
            copyFile: (_ copy: Copy,
                       _ onDrop: @escaping @Sendable (Device.DropEvent) -> Void,
                       _ onCommandStart: @escaping @Sendable () -> Void) async throws -> Void
        ) async throws -> Result {
            func isMarker(_ c: Copy) -> Bool { c.destination == GameFiles.copyMarker }
            var totalFiles = copies.filter { !isMarker($0) }.count
            var totalBytes = copies.filter { !isMarker($0) }.reduce(Int64(0)) { $0 + $1.size }
            var confirmed = ConfirmedLedger()
            var copiedStamps: [String: Stamp] = [:]
            var activeJournal = journal?.load() ?? CopyJournal()
            var copyDuration: TimeInterval = 0
            var currentRateEpoch = rateEpoch()
            var rateBytes: Int64 = 0
            var rateDuration: TimeInterval = 0
            var gone: [String] = []
            var changed: [String] = []
            var copiedWatched: [WatchedSource] = []
            let seq = Locked(0)
            let nextSeq: @Sendable () -> Int = { seq.withLock { $0 += 1; return $0 } }

            func persistJournal() {
                journal?.save(activeJournal)
            }

            func mergeSnapshotDiff(_ diff: SnapshotDiff) -> [String] {
                var seenGone = Set(gone), seenChanged = Set(changed)
                for dest in diff.gone where seenGone.insert(dest).inserted {
                    gone.append(dest)
                    if seenChanged.remove(dest) != nil { changed.removeAll { $0 == dest } }
                }
                for dest in diff.changed where !seenGone.contains(dest) && seenChanged.insert(dest).inserted {
                    changed.append(dest)
                }
                let invalidated = diff.gone + diff.changed
                confirmed.invalidate(invalidated)
                for dest in invalidated {
                    copiedStamps.removeValue(forKey: dest)
                }
                activeJournal.markDirty(diff.changed)
                activeJournal.invalidate(diff.gone)
                return diff.added
            }

            /// The CDN indexes that arrived in a batch, those that were in one (never put in another), and whether
            /// batches still go: not before one index went by itself, which makes sure of the device's folder.
            var arrived: Set<String> = [], batched: Set<String> = [], batching = false
            /// The Mac's CDN indexes known to be on the device: the plan's, and those this run confirmed.
            var present = Dictionary((indexes?.present ?? []).map { ($0.destination, $0) }) { $1 }
            /// A stop already cut indexes short once. A folder that can't get through mustn't stop every Play.
            let stoppedBefore = activeJournal.dirty.contains { $0.hasPrefix(GameFiles.indexFolder + "/") }
            /// What's left to send, `next` being the first: `copies`, and any index a folder turned out to delete.
            var queue = copies, next = 0

            /// Sends the CDN indexes from `next` on together, as many as go in a batch, and counts as copied only
            /// those the device then lists as they should be. Any other is left for the loop below, which sends it by
            /// itself or finds what changed on the Mac. They're all dirty in the journal until they're seen there: a
            /// stop in between, even a kill, leaves none taken for sent. One sent whatever the device has (Copy.redated)
            /// has to be listed with the very date it went with: its size was right before it went. The indexes that were there before must be
            /// there still, or they're put in the queue, ahead of everything else, and no more folders go.
            func sendBatch(_ folder: IndexFolder) async throws {
                var batch: [(copy: Copy, stamp: Stamp, date: Date?)] = [], bytes: Int64 = 0
                let limit = min(GameFiles.indexBatchFiles, batched.isEmpty ? GameFiles.indexBatchLeast : .max)
                for c in queue[next...] {
                    guard batch.count < limit, GameFiles.isCDNIndex(c) else { break }
                    guard !batched.contains(c.destination), !c.looksSent, bytes + c.size <= GameFiles.indexBatchBytes,
                          let stamp = sourceStamp(c.source), stamp.size == c.size,
                          c.sourceDate.map({ $0 == stamp.date }) ?? true else { continue }
                    batch.append((c, stamp, c.newDate))
                    bytes += c.size
                }
                guard batch.count >= GameFiles.indexBatchLeast else { return }
                let names = batch.map(\.copy.destination)
                // Ones a stop left unsure: the size alone says nothing of those, so their date has to be right too.
                let unsure = activeJournal.dirty.intersection(names)
                batched.formUnion(names)
                activeJournal.markDirty(names)
                persistJournal()

                let epoch = rateEpoch(), started = Locked(now())
                let (doneFiles, doneBytes, doneGone) = (confirmed.count, confirmed.bytes, gone.count)
                let (allFiles, allBytes) = (totalFiles, totalBytes)
                let report: @Sendable (Device.DropEvent?) -> Void = { event in
                    onProgress?(Progress(
                        sequence: nextSeq(), rateEpoch: epoch, completedFiles: doneFiles, goneFiles: doneGone,
                        totalFiles: allFiles, completedBytes: doneBytes, inFlightBytes: 0, totalBytes: allBytes,
                        currentFile: ActiveFile(index: doneFiles + 1, destination: names[0]),
                        retrying: event?.retryDetail == nil ? nil : event, measuredRate: nil))
                }
                report(nil)

                func have(_ c: Copy, in files: Device.Files) -> (size: Int64, date: Date)? {
                    files[String(c.destination.dropFirst(GameFiles.indexFolder.count + 1))]
                }
                /// A listing can leave files out without an error, so it's asked once more when it does: a call
                /// instead of one for each of them.
                func look() async throws -> Device.Files {
                    var files = try await folder.list { report($0) }
                    if !(batch.map(\.copy) + present.values).allSatisfy({ have($0, in: files)?.size == $0.size }) {
                        files.merge(try await folder.list { report($0) }) { $1 }
                    }
                    return files
                }
                var listed: Device.Files?, sent = false
                do {
                    try await folder.send(batch.map { ($0.copy, $0.date) }, { report($0) }, { started.value = now() })
                    sent = true
                    listed = try await look()
                    try Task.checkCancellation()
                } catch {
                    let cancelled = error is CancellationError || Task.isCancelled
                    // A drop stops the copy, as at any file; the next Play's plan lists what's there.
                    let dropped = (error as? Signing.Problem)?.isConnectionDrop == true
                    if cancelled || dropped && !stoppedBefore {
                        let added = mergeSnapshotDiff(validateSnapshot(storeSnapshot, extraCopied: copiedWatched, sourceStamp: sourceStamp))
                        persistJournal()
                        if cancelled { throw CancellationError() }
                        throw PartialFailure(
                            destination: names[0], underlying: error,
                            completedFiles: confirmed.count, totalFiles: totalFiles,
                            completedBytes: confirmed.bytes, totalBytes: totalBytes,
                            confirmed: confirmed, copiedStamps: copiedStamps, gone: gone, changed: changed, added: added)
                    }
                    // Whatever else is wrong, the next file sent by itself meets it too, or it was the folder.
                    batching = false
                    Device.log("[companion] couldn't send \(names.count) CDN indexes together (\(error.localizedDescription)); sending them one by one")
                    // It may have deleted what was there all the same. Without an answer, all of that goes again.
                    if !sent { listed = try? await look() }
                    try Task.checkCancellation()
                    sent = false
                }
                let elapsed = max(0, now() - started.value)

                let lost = present.values.filter { GameFiles.whyCopy(have: have($0, in: listed ?? [:]), source: ($0.size, .distantPast), sizeOnly: true) != nil }
                    .sorted { $0.destination < $1.destination }
                if !lost.isEmpty {
                    batching = false
                    let again = lost.map(\.destination)
                    Device.log("[companion] \(lost.count) CDN indexes that were on the device aren't listed after a folder of them was sent; sending them again, one by one")
                    let ahead = Set(queue[next...].map(\.destination)), planned = Set(queue.map(\.destination))
                    for c in lost where !planned.contains(c.destination) {
                        totalFiles += 1
                        totalBytes += c.size
                    }
                    queue.insert(contentsOf: lost.filter { !ahead.contains($0.destination) }, at: next)
                    batched.formUnion(again)
                    arrived.subtract(again)
                    confirmed.invalidate(again)
                    for destination in again { copiedStamps[destination] = nil }
                    activeJournal.markDirty(again)
                    persistJournal()
                }
                guard sent, let listed else { return }

                var came: [String: Stamp] = [:], cameBytes: Int64 = 0
                for (c, stamp, date) in batch {
                    guard GameFiles.whyCopy(have: have(c, in: listed), source: (stamp.size, date ?? stamp.date),
                                            sizeOnly: date == nil && !unsure.contains(c.destination)) == nil,
                          sourceStamp(c.source) == stamp else { continue }
                    came[c.destination] = stamp
                    cameBytes += c.size
                    confirmed.record(c.destination, bytes: c.size)
                    copiedWatched.append(WatchedSource(source: c.source, destination: c.destination, stamp: stamp))
                    present[c.destination] = c
                }
                arrived.formUnion(came.keys)
                copiedStamps.merge(came) { $1 }
                activeJournal.recordCopied(came)
                persistJournal()
                if came.count < batch.count {
                    if came.isEmpty { batching = false }
                    Device.log("[companion] \(batch.count - came.count) of \(batch.count) CDN indexes sent together didn't show up as they should; sending \(batching ? "those" : "them all") one by one")
                }
                copyDuration += elapsed
                if rateEpoch() == epoch, epoch == currentRateEpoch {
                    rateBytes += cameBytes
                    rateDuration += elapsed
                }
            }

            while next < queue.count {
                try Task.checkCancellation()
                if batching, let indexes, GameFiles.isCDNIndex(queue[next]), !batched.contains(queue[next].destination) {
                    try await sendBatch(indexes)
                    try Task.checkCancellation()
                }
                let copy = queue[next]
                next += 1
                if arrived.contains(copy.destination) { continue }
                let marker = isMarker(copy)
                let volatile = GameFiles.isVolatileSource(copy.destination)

                let beforeStamp: Stamp?
                if marker {
                    beforeStamp = sourceStamp(copy.source)
                } else {
                    guard let stamp = sourceStamp(copy.source) else {
                        gone.append(copy.destination)
                        totalFiles = max(0, totalFiles - 1)
                        totalBytes = max(0, totalBytes - copy.size)
                        activeJournal.invalidate([copy.destination])
                        persistJournal()
                        continue
                    }
                    if !volatile {
                        let dateChanged = copy.sourceDate.map { stamp.date != $0 } ?? false
                        if stamp.size != copy.size || dateChanged {
                            changed.append(copy.destination)
                            totalFiles = max(0, totalFiles - 1)
                            totalBytes = max(0, totalBytes - copy.size)
                            activeJournal.markDirty([copy.destination])
                            persistJournal()
                            continue
                        }
                    }
                    beforeStamp = stamp
                }

                let epochNow = rateEpoch()
                if epochNow != currentRateEpoch {
                    currentRateEpoch = epochNow
                    rateBytes = 0
                    rateDuration = 0
                }
                let rawMeasured = rateBytes > 100_000_000 && rateDuration > 0 ? Double(rateBytes) / rateDuration : nil
                let measured = rawMeasured.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
                let rate = measured ?? initialRate
                let doneFiles = confirmed.count, doneGone = gone.count
                let active = marker ? nil : ActiveFile(index: doneFiles + 1, destination: copy.destination)
                let effTotalFiles = totalFiles, doneBytes = confirmed.bytes, effTotalBytes = totalBytes
                let fileSize = marker ? Int64(0) : copy.size
                let fileEpoch = currentRateEpoch
                let attemptState = Locked(AttemptState(started: now()))

                let buildProgress: @Sendable (AttemptState, Int) -> Progress = { st, sequence in
                    let raw = max(0, (now() - st.started) * rate)
                    let inFlight: Int64 = (marker || st.waitingToRetry || !raw.isFinite) ? 0
                        : Int64(min(Double(fileSize), raw))
                    return Progress(
                        sequence: sequence, rateEpoch: fileEpoch,
                        completedFiles: doneFiles, goneFiles: doneGone,
                        totalFiles: effTotalFiles, completedBytes: doneBytes, inFlightBytes: inFlight,
                        totalBytes: effTotalBytes, currentFile: active, retrying: st.retrying,
                        measuredRate: measured)
                }

                // Always read attempt state and allocate sequence in one lock order (attemptState -> seq)
                // so a ticker read can never overtake a drop or recovery transition with a higher sequence.
                let makeProgress: @Sendable () -> Progress = {
                    let (st, sequence) = attemptState.withLock { ($0, nextSeq()) }
                    return buildProgress(st, sequence)
                }

                onProgress?(makeProgress())
                var ticker: Task<Void, Never>?
                if let onProgress, tickInterval > .zero {
                    ticker = Task {
                        while !Task.isCancelled {
                            try? await Task.sleep(for: tickInterval)
                            guard !Task.isCancelled else { break }
                            onProgress(makeProgress())
                        }
                    }
                }

                // On this Mac before it goes, so a kill can't leave a store with a file replaced that counts as the old
                // one: its own bytes go at once, or only an empty one, which the device may still keep.
                if activeJournal.untouched == true, GameFiles.isStore(copy) {
                    if copy.looksSent { activeJournal.markDirty([copy.destination]) } else { activeJournal.touched([copy.destination]) }
                    persistJournal()
                }
                do {
                    try await copyFile(copy, { event in
                        let (st, sequence) = attemptState.withLock { st -> (AttemptState, Int) in
                            switch event.phase {
                            case .retrying:
                                st.waitingToRetry = true
                                st.retrying = event
                            case .recovered, .exhausted, .aborted:
                                st.waitingToRetry = false
                                st.retrying = nil
                            }
                            return (st, nextSeq())
                        }
                        onProgress?(buildProgress(st, sequence))
                    }, {
                        let update = attemptState.withLock { st -> (AttemptState, Int)? in
                            st.started = now()
                            let wasWaiting = st.waitingToRetry
                            st.waitingToRetry = false
                            return wasWaiting ? (st, nextSeq()) : nil
                        }
                        if let (st, sequence) = update {
                            onProgress?(buildProgress(st, sequence))
                        }
                    })
                } catch let e as CancellationError {
                    ticker?.cancel()
                    await ticker?.value
                    activeJournal.touched([copy.destination])
                    // Persist any dirty/changed files seen so far plus the interrupted in-flight file
                    // (and revalidate watched sources) before propagating CancellationError.
                    let cancelDiff = validateSnapshot(storeSnapshot, extraCopied: copiedWatched, sourceStamp: sourceStamp)
                    _ = mergeSnapshotDiff(cancelDiff)
                    if !marker {
                        if sourceStamp(copy.source) == nil {
                            activeJournal.invalidate([copy.destination])
                        } else {
                            activeJournal.markDirty([copy.destination])
                        }
                    }
                    persistJournal()
                    throw e
                } catch {
                    ticker?.cancel()
                    await ticker?.value
                    // A call that failed may have done its work all the same.
                    if !(error is NotEmptied) { activeJournal.touched([copy.destination]) }
                    // Preserve typed and fatal device failures even if the Mac source disappeared at the same time.
                    if !marker, !(error is Device.AppMissing), !(error is Signing.Problem),
                       !Device.isFatalDevicectlError(error), sourceStamp(copy.source) == nil {
                        gone.append(copy.destination)
                        totalFiles = max(0, totalFiles - 1)
                        totalBytes = max(0, totalBytes - copy.size)
                        activeJournal.invalidate([copy.destination])
                        persistJournal()
                        continue
                    }
                    // Re-validate already-copied and watched files before reporting PartialFailure so any
                    // file Battle.net modified before the drop is neither counted as confirmed nor missed
                    // on the next fresh Play, and mark the failed destination dirty so a journal-scheduled
                    // rewrite isn't dropped on Play 3.
                    let failDiff = validateSnapshot(storeSnapshot, extraCopied: copiedWatched, sourceStamp: sourceStamp)
                    let addedOnFail = mergeSnapshotDiff(failDiff)
                    if !marker && !gone.contains(copy.destination) {
                        activeJournal.markDirty([copy.destination])
                    }
                    persistJournal()
                    throw PartialFailure(
                        destination: copy.destination, underlying: error,
                        completedFiles: confirmed.count, totalFiles: totalFiles,
                        completedBytes: confirmed.bytes, totalBytes: totalBytes,
                        confirmed: confirmed, copiedStamps: copiedStamps,
                        gone: gone, changed: changed, added: addedOnFail)
                }

                ticker?.cancel()
                await ticker?.value
                // Whatever became of the Mac's file meanwhile.
                activeJournal.touched([copy.destination])

                if marker {
                    try Task.checkCancellation()
                    continue
                }

                // Re-validate source identity BEFORE checking cancellation so a file rewritten during its
                // copy is marked dirty in the persisted journal even if cancellation arrives concurrently.
                guard let afterStamp = sourceStamp(copy.source) else {
                    gone.append(copy.destination)
                    totalFiles = max(0, totalFiles - 1)
                    totalBytes = max(0, totalBytes - copy.size)
                    activeJournal.invalidate([copy.destination])
                    persistJournal()
                    try Task.checkCancellation()
                    continue
                }
                if !volatile, let beforeStamp, afterStamp != beforeStamp {
                    changed.append(copy.destination)
                    totalFiles = max(0, totalFiles - 1)
                    totalBytes = max(0, totalBytes - copy.size)
                    activeJournal.markDirty([copy.destination])
                    persistJournal()
                    try Task.checkCancellation()
                    continue
                }

                let elapsed = max(0, now() - attemptState.value.started)
                confirmed.record(copy.destination, bytes: copy.size)
                activeJournal.leftovers[copy.destination] = nil
                if !volatile {
                    copiedStamps[copy.destination] = afterStamp
                    copiedWatched.append(WatchedSource(source: copy.source, destination: copy.destination, stamp: afterStamp))
                    activeJournal.recordCopied([copy.destination: afterStamp])
                }
                if GameFiles.isCDNIndex(copy) {
                    present[copy.destination] = copy
                    if batched.isEmpty { batching = true }
                }
                persistJournal()
                try Task.checkCancellation()
                copyDuration += elapsed
                let epochAfter = rateEpoch()
                if epochAfter == currentRateEpoch {
                    rateBytes += copy.size
                    rateDuration += elapsed
                } else {
                    currentRateEpoch = epochAfter
                    rateBytes = 0
                    rateDuration = 0
                }
            }

            try Task.checkCancellation()

            // Final pass-wide check over plan-watched store files (first), every copied file, and live
            // store paths so a Battle.net modification or newly added store file triggers a replan before
            // `markDone`. Always persist the final journal state before returning so a drop or cancel
            // during `markDone` never loses this pass's copied stamps.
            let finalDiff = validateSnapshot(storeSnapshot, extraCopied: copiedWatched, sourceStamp: sourceStamp)
            let added = mergeSnapshotDiff(finalDiff)
            persistJournal()

            let finalRaw = rateBytes > 100_000_000 && rateDuration > 0 ? Double(rateBytes) / rateDuration : nil
            let finalMeasured = finalRaw.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            onProgress?(Progress(
                sequence: nextSeq(), rateEpoch: currentRateEpoch,
                completedFiles: confirmed.count, goneFiles: gone.count,
                totalFiles: totalFiles, completedBytes: confirmed.bytes, inFlightBytes: 0,
                totalBytes: totalBytes, currentFile: nil, retrying: nil, measuredRate: finalMeasured))

            return Result(
                copiedFiles: confirmed.count, copiedBytes: confirmed.bytes,
                confirmed: confirmed, copiedStamps: copiedStamps, copiedWatched: copiedWatched,
                gone: gone, changed: changed, added: added, copyDuration: copyDuration)
        }

        /// Formats the files step's detail line for a live transfer snapshot.
        static func progressDetail(_ progress: Progress, rate: Double, slowCableLine: String? = nil) -> String {
            let done = min(progress.totalBytes, progress.completedBytes + progress.inFlightBytes)
            let remaining = max(0, Double(progress.totalBytes - done))
            let eta = rate > 0 ? duration(remaining / rate) : nil
            var lines = ["\(formatBytes(done)) of \(formatBytes(progress.totalBytes))" + (eta.map { " · about \($0) left" } ?? "")]
            if let current = progress.currentFile {
                let short = current.destination.split(separator: "/").suffix(2).joined(separator: "/")
                lines.append("file \(current.index) of \(progress.totalFiles): \(short)")
            }
            if let retry = progress.retrying?.retryDetail {
                lines.append(retry)
            }
            if let slowCableLine {
                lines.append(slowCableLine)
            }
            return lines.joined(separator: "\n")
        }

        /// Heading for a partial transfer failure: preserves connection-drop and missing-app titles.
        static func failureTitle(_ failure: PartialFailure) -> String? {
            if let problem = failure.underlying as? Signing.Problem { return problem.title }
            if let missing = failure.underlying as? Device.AppMissing { return "Slashplayed isn't installed on the \(missing.noun)" }
            return nil
        }

        /// Detail message for a partial transfer failure, including exact confirmed progress when at least
        /// one user-facing file finished so the user knows completed files won't be copied again.
        static func failureMessage(_ failure: PartialFailure) -> String {
            if let missing = failure.underlying as? Device.AppMissing { return missing.localizedDescription }
            let isDrop = (failure.underlying as? Signing.Problem)?.isConnectionDrop == true
            let progressNote: String? = if failure.hasRealProgress {
                confirmedProgressNote(completedFiles: failure.completedFiles, totalFiles: failure.totalFiles,
                                      completedBytes: failure.completedBytes, totalBytes: failure.totalBytes,
                                      isDrop: isDrop)
            } else {
                nil
            }
            if let problem = failure.underlying as? Signing.Problem {
                return progressNote.map { "\(problem.message) \($0)" } ?? problem.message
            }
            let base = "Copying \(failure.destination) failed: \(failure.underlying.localizedDescription)"
            return progressNote.map { "\(base) \($0)" } ?? base
        }

        /// Detail message when finalization (`markDone` or `sendDeletions`) fails after game files finished,
        /// preserving the confirmed progress so users know those files won't be copied again.
        static func finalizationFailureMessage(underlying: Error, prefix: String,
                                               completedFiles: Int, completedBytes: Int64) -> String {
            if let missing = underlying as? Device.AppMissing { return missing.localizedDescription }
            let isDrop = (underlying as? Signing.Problem)?.isConnectionDrop == true
            let note = completedFiles > 0
                ? "\(completedFiles == 1 ? "1 file" : "All \(completedFiles) files") (\(formatBytes(completedBytes))) copied before the \(isDrop ? "drop" : "failure") and won't be copied again."
                : nil
            if let problem = underlying as? Signing.Problem {
                return note.map { "\(problem.message) \($0)" } ?? problem.message
            }
            let base = "\(prefix): \(underlying.localizedDescription)"
            return note.map { "\(base) \($0)" } ?? base
        }

        /// Short confirmed-progress sentence appended to non-transfer errors (e.g. Battle.net changing
        /// files across 3 passes) when earlier files already completed cleanly.
        static func completedSummaryNote(completedFiles: Int, completedBytes: Int64) -> String? {
            guard completedFiles > 0 else { return nil }
            return "\(SetupStatus.count(completedFiles, "file")) (\(formatBytes(completedBytes))) already copied and won't be copied again."
        }

        private static func confirmedProgressNote(completedFiles: Int, totalFiles: Int,
                                                  completedBytes: Int64, totalBytes: Int64, isDrop: Bool) -> String {
            "\(completedFiles) of \(SetupStatus.count(totalFiles, "file")) (\(formatBytes(completedBytes)) of \(formatBytes(totalBytes))) copied before the \(isDrop ? "drop" : "failure") and won't be copied again."
        }

        private static func formatBytes(_ n: Int64) -> String {
            ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
        }

        private static func duration(_ seconds: TimeInterval) -> String {
            seconds < 90 ? "\(max(Int(seconds), 1)) s" : "\(Int((seconds / 60).rounded())) min"
        }
    }

    /// Every regular file under `dir`, with its path relative to `dir`.
    private static func macFiles(_ dir: URL) -> [(url: URL, relative: String, info: (size: Int64, date: Date))] {
        let base = dir.resolvingSymlinksInPath()
        guard let e = FileManager.default.enumerator(atPath: base.path) else { return [] }
        var files: [(url: URL, relative: String, info: (size: Int64, date: Date))] = []
        for case let relative as String in e {
            let url = base.appending(path: relative)
            if let info = attributes(url) { files.append((url, relative, info)) }
        }
        return files
    }

    /// Where files made for a copy wait for it (a var for the tests: two processes' would be the same files).
    static var stagingFolder = FileManager.default.temporaryDirectory.appending(path: "spstaging")

    /// A scratch file for generated content (.flavor.info, the addon TOC, spidentity).
    private static func staging(_ name: String) throws -> URL {
        try FileManager.default.createDirectory(at: stagingFolder, withIntermediateDirectories: true)
        return stagingFolder.appending(path: name)
    }
}

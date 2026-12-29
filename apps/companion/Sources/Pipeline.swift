import Foundation
import Observation

/// The steps behind the Play button. Each one shows as a line in the window; the current one is the
/// headline. The flavor is the one the menu by Play picks, or with Play with My Mac's Battle.net, whichever
/// game Battle.net launches. The device is the one the Device menu picks, or (Automatic) whichever paired
/// device is reachable, the last one used if several are.
@MainActor @Observable
final class Pipeline {
    static let shared = Pipeline()

    enum StepID: CaseIterable {
        case battleNet, token, build, device, install, files, sendLogin, start, prepare, running

        /// Play with My Mac's Battle.net's alone: the window doesn't list them otherwise (freshSteps).
        static let battleNetOnly: Set<StepID> = [.battleNet, .token]
    }

    enum StepState {
        case pending, active, waitingOnUser, done, failed
    }

    struct Step: Identifiable {
        let id: StepID
        var title: String
        var state: StepState = .pending
        var detail: String?
        /// 0...1, for a step that copies.
        var progress: Double?
        /// True when a failed step came from a connection-drop problem (which carries its own USB guidance).
        var isConnectionDrop = false
    }

    /// UserDefaults keys: the Device menu's choice (a UDID, or "" for Automatic), and the device last used.
    static let devicePinKey = "device"
    static let lastDeviceKey = "lastDevice"

    private(set) var device: Device
    /// The paired devices (Device.paired), for the Device menu; refreshed with the device.
    private(set) var devices = Device.cached
    private(set) var steps: [Step]
    private(set) var flavor: Flavor?
    private(set) var deviceAvailable: Bool?
    /// The Device menu's choice: a UDID, or "" for Automatic. Takes effect at the next action.
    var devicePin: String = UserDefaults.standard.string(forKey: Pipeline.devicePinKey) ?? "" {
        didSet {
            UserDefaults.standard.set(devicePin, forKey: Self.devicePinKey)
            if !isBusy { Task { await chooseDevice() } }
        }
    }
    /// The teams signed in to Xcode (Signing.teams), for Settings' team; read again with the device, and
    /// asked of Apple by refreshTeams.
    private(set) var teams = Signing.teams()
    /// Whether refreshTeams is asking Xcode for the teams.
    private(set) var fetchingTeams = false
    /// Settings' (or onboarding's) team (Signing.teamKey): what the device app is signed with, and its bundle ID's
    /// prefix unless one is set. "" until the first action picks one (Signing.resolveTeam).
    var teamID: String = UserDefaults.standard.string(forKey: Signing.teamKey) ?? "" {
        didSet { UserDefaults.standard.set(teamID, forKey: Signing.teamKey) }
    }
    private(set) var log: [String] = []
    /// The device's games (Settings > Games). Change them with setGame.
    private(set) var games: [Flavor]
    /// The game Play starts on the device (Device.playGame; the menu by Play). Change it with setPlayGame.
    private(set) var playGame: Flavor?
    /// Whether Play copies game files to the device (Device.copiesGameFiles). Change it with setCopiesGameFiles.
    private(set) var copiesGameFiles: Bool
    /// Whether subset copies compact the shared Mac store first (Device.compactsGameFiles).
    private(set) var compactsGameFiles: Bool
    /// The device's games whose client it got itself is newer than Blizzard's build as the last action
    /// asked (ClientBuild.clientCopy's newerOnDevice), by version: the main window says so.
    private(set) var updatedOnDevice: [Flavor: String]
    /// Moves on whenever any device's games change: views that list every device's games (onboarding,
    /// Settings) read it, since Device.flavors is in UserDefaults, which SwiftUI doesn't watch.
    private(set) var gamesRevision = 0
    /// What the games need on the device (GameFiles.size); nil while it's worked out, or if that failed.
    private(set) var gamesSize: Int64?
    /// The device's free space, as its Settings app counts it (Device.freeSpaceNow: now for an iPad or
    /// iPhone the Mac can reach, else when the client last started).
    var freeSpace: FreeSpace? { freeSpaces[device.udid] }
    /// Every device's, by UDID, as last read: Settings' Games warns about Retail by them.
    private(set) var freeSpaces: [String: FreeSpace] = [:]
    /// The devices Slashplayed was last found missing on (deleted there, or never installed), by UDID: the
    /// free-space read of its data container (Device.AppMissing) or the install check says so, and an
    /// install clears it. The idle heading then says to press Play, not to open Slashplayed on the device.
    private var appMissing: Set<String> = []
    var deviceAppMissing: Bool { appMissing.contains(device.udid) }
    /// Each iPad's and iPhone's USB link, by UDID, as last read (refreshUSBLink); none while it isn't on USB.
    private var usbLinks: [String: USBLink] = [:]
    /// Each device's copy speed (bytes/s), as measured by the running or last copy over its current link
    /// (syncGameFiles; dropped when the link changes): a copy faster than USB 2 can go hides the cable line.
    private var copyRates: [String: Double] = [:]
    /// Each paired device's model (productType), by UDID, from the last device listing (Device.paired).
    private var models: [String: String] = [:]
    /// Why `device` can't run the client (Device.unsupportedReason), by its model as last listed: the
    /// device menus list it disabled, and an action on it stops at once (start). Nil when it can, or before
    /// its model is known.
    func unsupportedReason(_ device: Device) -> String? { device.unsupportedReason(model: models[device.udid]) }
    /// The games `device` can't run (Device.blockedFlavors), by its model as last listed: Settings > Games
    /// disables them, and an action on the device drops them from its games (start).
    func blockedFlavors(on device: Device) -> [Flavor] { device.blockedFlavors(model: models[device.udid]) }
    /// Why (Device.blockedReason): Settings > Games shows it under the games.
    func blockedReason(on device: Device) -> String? { device.blockedReason(model: models[device.udid]) }
    /// The device copies game files from this Mac over a USB 2 link it could beat with a USB 3 cable
    /// (USBLink.slowCable): the main window says so by the device's status, whether or not a copy is running.
    var slowCable: Bool {
        USBLink.slowCable(usbLinks[device.udid], kind: device.kind, model: models[device.udid],
                          copying: copiesGameFiles && !Flavor.installed.isEmpty, copyRate: copyRates[device.udid])
    }
    /// Tracks devicectl drops per device so repeated Wi-Fi drops on an iPad or iPhone surface a USB cable
    /// hint until USB connects or a fresh action runs.
    private var dropTracker = WirelessDropTracker()
    /// The device currently surfacing a wireless drop USB cable hint (the active device, or the source
    /// device of a cross-device mirror when the source hit repeated Wi-Fi drops).
    var wirelessDropHintDevice: Device {
        if dropTracker.shouldSuggestUSB(for: device, usbLink: usbLinks[device.udid]) {
            return device
        }
        if let src = syncSourceDevice, dropTracker.shouldSuggestUSB(for: src, usbLink: usbLinks[src.udid]) {
            return src
        }
        return device
    }
    /// Whether to show the non-intrusive USB cable hint after repeated wireless drops on an active device.
    /// Suppressed when the active failed step already came from a connection-drop problem (which carries
    /// its own USB cable guidance).
    var wirelessDropHint: Bool {
        let candidate = wirelessDropHintDevice
        guard dropTracker.shouldSuggestUSB(for: candidate, usbLink: usbLinks[candidate.udid]) else { return false }
        if current?.state == .failed && current?.isConnectionDrop == true { return false }
        return true
    }
    /// How many wireless drops the hinted device hit in the current or last action.
    var wirelessDropCount: Int {
        dropTracker.state(for: wirelessDropHintDevice.udid).wirelessDrops
    }
    /// Tooltip for the wireless drop USB cable hint in ContentView and OnboardingView.
    var wirelessDropHelp: String {
        let candidate = wirelessDropHintDevice
        let count = dropTracker.state(for: candidate.udid).wirelessDrops
        let times = count > 0 ? " and dropped \(SetupStatus.count(count, "time"))" : ""
        let usb3 = USBLink.supportsUSB3(kind: candidate.kind, model: models[candidate.udid])
            ? " A USB 3 cable is fastest for large game copies." : ""
        return "The \(candidate.noun) is connected over Wi-Fi\(times). Connecting it with a USB cable gives a faster, uninterrupted connection.\(usb3)"
    }
    /// Space the last sync listed for deletion (unticked games' archives, old indexes), freed when
    /// Slashplayed is next opened there.
    private(set) var pendingFree: Int64 = 0
    /// An action (Play through the game session, a sync, a build, an export) is running. Sparkle holds a
    /// scheduled update prompt until it's false again (Updater).
    private(set) var isBusy = false {
        didSet { if isBusy != oldValue { Updater.shared.busyChanged(isBusy) } }
    }
    /// The client is running on the device.
    private(set) var isRunning = false
    /// A launch failed after the token was sent; it can be retried without a new one.
    private(set) var canRetryLaunch = false
    /// When the device build's profile runs out (ClientBuild.profile), for the main window's warning
    /// within Signing.renewWithin of it. A free team's lasts 7 days; the next Play or Update Client renews it.
    private(set) var profileExpires: Date?
    /// The last build stopped on a game version this companion doesn't support yet (BindCheck): the
    /// pre-filled "New game patch broke it" issue to offer.
    private(set) var unsupportedIssue: URL?
    /// The folder the last Pull Device Logs saved to (DeviceLogs), to show in Finder.
    private(set) var pulledLogs: URL?
    /// The folder the last SavedVariables snapshot saved to (AddonSync), to show in Finder.
    private(set) var savedVariablesBackup: URL?
    /// Extra device UDIDs participating in a multi-device action (cross-device SavedVariables mirror),
    /// so `handleDrop` surfaces retries and clears active retry state across both devices.
    private var activeSyncDeviceUDIDs: Set<String> = []
    /// Source device of the current or most recent cross-device mirror so repeated Wi-Fi drops on a source
    /// iPad or iPhone surface the persistent USB cable hint too.
    private var syncSourceDevice: Device?
    /// True only while `launchSteps` actively owns `ClientLauncher`, so cancelling non-Play actions (such as
    /// addon sync or log pull) never calls `launcher.stop()`.
    private var activeLaunch = false
    /// Export Diagnostics is running (isBusy too), and the zip it last wrote, to show in Finder.
    private(set) var isExporting = false
    /// What the export is doing, for the window while it runs: pulling the device's logs can take minutes.
    private(set) var exportStatus: String?
    private(set) var diagnosticsZip: URL?
    /// Why the last Export Diagnostics failed, or what it left out (the device's logs).
    private(set) var diagnosticsNote: String?

    private var task: Task<Void, Never>?
    /// The device an action was started for (start(on:)), ahead of the Device menu's choice, until the
    /// action has picked it.
    private var target: String?
    private let launcher = ClientLauncher()
    private var launch: TokenRelay.Launch?
    /// The user pressed Stop Client.
    private var stopping = false
    private var sizeTask: Task<Void, Never>?
    /// Each game's current build on Blizzard's patch service, from the build step's check
    /// (ClientBuild.check), for the files step's .build.info rows.
    private var latest: [Flavor: BlizzardCDN.Version] = [:]
    /// The products whose client on the device is newer than Blizzard's current build (checkDeviceUpdates),
    /// for the files step: their .build.info rows and configs stay the device's.
    private var aheadProducts: [String] = []
    /// The build of each game's client on the device (Library/spgames), as checkDeviceUpdates read it and
    /// copyGameClients left it: the files step sends the rows and configs of these builds alone.
    private var onDevice: [Flavor: ClientAssembly.Stamp] = [:]
    /// This action found the device reachable as it began (start). The wait for the device doesn't ask again
    /// (findDevice): the next question tells whether it's still there (installBuild).
    private var foundAtStart = false
    /// Files the device's Library has for sure: the disk image's version once setUpHelper is done with it, then the
    /// companion's own at the top of the last whole listing. Only ever a reason to doubt a later listing that lacks
    /// one (Device.library), never an answer.
    private var libraryNames: Set<String> = []
    /// The device's Library as the step before listed it, for the next step alone, which takes it (takeLibrary):
    /// setUpHelper's for the games' clients, and the files step's for the login files. Dropped by whatever
    /// the files step sends but the delete list, so it's only gone by when nothing else was sent since.
    private var listed: Device.Files?
    /// Blocks the plan's compacted store, or the kept whole one, no longer uses, kept so the archives they're in aren't sent again
    /// (planGameFiles).
    private var unusedStoreBytes: Int64 = 0
    /// That store was built on the last one (BuiltOnStore).
    private var storeIsBuiltOn = false
    /// Why the last plan left the device's store as it is; nil if it didn't.
    private var storeKeptBecause: String?

    /// The step before's listing of Library, gone by once, or else Library listed now.
    private func takeLibrary() async throws -> Device.Files {
        defer { listed = nil }
        return if let listed { listed } else { try await listLibrary(recursive: true) }
    }

    /// The device's Library, listed now (Device.library).
    private func listLibrary(recursive: Bool) async throws -> Device.Files {
        let answer = try await device.library(recursive: recursive, having: libraryNames)
        libraryNames = !answer.whole ? [] : Set(answer.files.keys.filter { $0.hasPrefix("sp") && !$0.contains("/") })
        return answer.files
    }

    /// The log, and each step's outcome, for this run of the app.
    private let logFile = LogFile(Paths.logs.appending(path: "companion.txt"), t0: Date())
    /// GameFiles.size by games and install date.
    private var sizeCache: [String: Int64] = [:]
    /// True while GameFiles.Transfer owns the `.files` step detail, so handleDrop doesn't overwrite it.
    private var isCopyingFiles = false
    /// Incremented whenever the active device's USB link changes, so Transfer resets throughput measurement
    /// and queued progress snapshots never reinstate an old link's measured rate.
    private let usbLinkEpoch = Locked(0)
    /// Guards main-actor progress callbacks against stale or out-of-order deliveries across passes.
    private var transferGeneration = 0
    private var lastProgressSequence = 0
    /// When refreshUSBLink last polled IOKit during a running multi-file copy.
    private var lastCopyUSBRefresh = Date.distantPast
    /// Temporarily replaces an active step's detail while devicectl retries a drop, restoring it once the
    /// last overlapping retry clears.
    private var retryOverlay = StepRetryOverlay<StepID>()

    /// `watching` false (the tests): nothing asks for the devices between actions (watchDevice).
    init(watching: Bool = true) {
        // A devicectl call that's tried again after a dropped connection says so here, wherever it ran.
        Device.log = { line in Task { @MainActor in Pipeline.shared.appendLog(line) } }
        let (dropStream, dropContinuation) = AsyncStream<Device.DropEvent>.makeStream()
        Device.setDropObserver { event in dropContinuation.yield(event) }
        Task { @MainActor in
            for await event in dropStream {
                Pipeline.shared.handleDrop(event)
            }
        }
        let last = UserDefaults.standard.string(forKey: Self.lastDeviceKey)
        let devices = Device.cached
        // Before anything lists devices again, so only ones known before this version keep copying.
        Device.keepCopyingOnKnownDevices(devices)
        let device = devices.first { $0.udid == last } ?? devices.first ?? .none
        self.device = device
        games = device.flavors
        playGame = device.playGame
        copiesGameFiles = device.copiesGameFiles
        compactsGameFiles = device.compactsGameFiles
        updatedOnDevice = ClientBuild.aheadOnDevice(device)
        steps = Self.freshSteps(device)
        launcher.onLog = { [weak self] in self?.appendLog($0) }
        // A launch made again after a drop waits for the unlock as the first one did: the headset may have
        // been taken off since (rc16's run).
        launcher.beforeRelaunch = { [weak self] in _ = try await self?.waitForUnlock(.start, to: "start the client") }
        launcher.onPhase = { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .starting(let attempt):
                if attempt > 1 { self.set(.prepare, .pending, title: "Prepare code pages") }
                self.set(.start, .active, title: "Starting client on \(self.device.noun)…",
                         detail: attempt > 1 ? "devicectl didn't attach to its console; attempt \(attempt) of \(ClientLauncher.attempts)." : nil)
            case .pairing:
                self.set(.start, .active, title: "Pair on the \(self.device.noun)",
                         detail: "Slashplayed pairs with the headset once. On the headset, open Settings > General > "
                             + "Remote Devices and type the code it shows into Slashplayed.")
            case .waitingForVPN:
                // A paid team's app turns on its own VPN, and shows its screen only when the device asks to allow it.
                let own = Signing.hasTunnel(dropped: Signing.droppedEntitlements)
                self.set(.start, .active, title: own ? "Allow Slashplayed's VPN on the \(self.device.noun)"
                             : "Turn on the loopback VPN on the \(self.device.noun)",
                         detail: own ? "Slashplayed reaches the \(self.device.noun)'s developer services through a VPN of its own. "
                             + "If the \(self.device.noun) asks to add its VPN configuration, tap Allow. The game starts once it's on."
                             : "It's off, and Slashplayed reaches the \(self.device.noun)'s developer services through it. "
                             + "Slashplayed opens LocalDevVPN to turn it on; turn on any other VPN in its app. The game starts once it's on.")
            case .newerBuild(let flavor):
                self.set(.start, .waitingOnUser, title: "A newer \(flavor.name) is out",
                         detail: "Blizzard put out a newer build than the \(self.device.noun)'s. Press Update on the \(self.device.noun) "
                             + "to fetch it there, or Play Anyway; or stop the client and press Play again to copy it from this Mac.")
            case .preparing:
                // The launcher deleted the listed files and wrote the free space.
                self.pendingFree = 0
                Task { await self.refreshFreeSpace() }
                self.set(.start, .done, title: "Client started")
                self.set(.prepare, .active, title: "Preparing code pages…",
                         detail: "The helper on the \(self.device.noun) is attached; this takes a few seconds.")
            }
        }
        // The first line of companion.txt, at launch: which companion and Mac, before anything else runs.
        let info = Bundle.main.infoDictionary ?? [:]
        appendLog("[companion] Slashplayed Companion \(info["CFBundleShortVersionString"] as? String ?? "?") "
                  + "(\(info["CFBundleVersion"] as? String ?? "?")) on macOS \(ProcessInfo.processInfo.operatingSystemVersionString); "
                  + (Onboarding.isDone ? "device: \(device == .none ? "none yet" : device.name)" : "setup isn't finished, so Setup Assistant opens"))
        // Update Games on This Device's settings and the Slashplayed certificate's keychain, from an older
        // companion: nothing uses them now.
        let forgotten = ClientBuild.forgetDeviceUpdates() + ClientBuild.forgetCertificate()
        if !forgotten.isEmpty {
            appendLog("[companion] deleted what Update Games on This Device left on this Mac: \(forgotten.joined(separator: ", "))")
        }
        // The install's snapshot (GameInstall) is last run's until this read comes back.
        GameInstall.shared.onChange = { [weak self] in self?.installChanged() }
        GameInstall.refresh()
        refreshGamesSize()
        if watching { Task { await watchDevice() } }
    }

    // MARK: Games

    /// Ticks or unticks a game for any paired device (onboarding and Settings list them all). The last one
    /// can't be unticked.
    func setGame(_ flavor: Flavor, on: Bool, for device: Device) {
        let current = device.flavors
        let new = on ? current + [flavor] : current.filter { $0 != flavor }
        guard !isBusy, !new.isEmpty, !(on && blockedFlavors(on: device).contains(flavor)) else { return }
        device.setFlavors(new)
        gamesRevision += 1
        if device == self.device {
            games = device.flavors
            playGame = device.playGame
            refreshGamesSize()
        }
    }

    /// Picks the game Play starts on the device; also while the client runs, for the Play that stops it.
    func setPlayGame(_ flavor: Flavor) {
        guard !isBusy || isRunning else { return }
        device.setPlayGame(flavor)
        playGame = device.playGame
    }

    /// Turns Copy Game Files from This Mac on or off for a device (Settings > Games).
    func setCopiesGameFiles(_ on: Bool, for device: Device) {
        guard !isBusy else { return }
        device.setCopiesGameFiles(on)
        gamesRevision += 1
        if device == self.device {
            copiesGameFiles = on
            steps = Self.freshSteps(device)
            refreshGamesSize()
        }
    }

    /// Turns compacted single-flavor game-file copying on or off for a device (Settings > Games).
    func setCompactsGameFiles(_ on: Bool, for device: Device) {
        guard !isBusy else { return }
        device.setCompactsGameFiles(on)
        gamesRevision += 1
        if device == self.device {
            compactsGameFiles = on
            refreshGamesSize()
        }
    }

    /// The game install changed (Settings, onboarding, or a read found it changed: GameInstall.onChange):
    /// what the games need is worked out again.
    func installChanged() {
        refreshGamesSize()
        // The files step's title says whether Play copies, which needs a game here.
        if !isBusy { steps = Self.freshSteps(device) }
    }

    /// Asks Xcode for every signed-in account's teams (Signing.fetchTeams, ~2 s), for Settings' menu: an
    /// account added in Xcode since, a Personal Team included, shows without a relaunch. Also when the
    /// preferences list no account: the fetch brings them up to date with Xcode's accounts.
    func refreshTeams() async {
        guard !fetchingTeams else {
            teams = Signing.teams()
            return
        }
        fetchingTeams = true
        defer { fetchingTeams = false }
        await Signing.fetchTeams(stub: Paths.resource("signing"),
                                 work: FileManager.default.temporaryDirectory.appending(path: "Slashplayed-team-list")) {
            self.appendLog("[companion] \($0)")
        }
        teams = Signing.teams()
    }

    /// Checks a typed Team ID with a real stub build (Signing.verifyTeam, ~10-30 s) and keeps it as the
    /// entered team, listed with Xcode's (Signing.merged). Choosing it is the caller's: Settings asks first.
    func verifyTeamID(_ id: String) async throws -> Signing.Team {
        let work = FileManager.default.temporaryDirectory.appending(path: "Slashplayed-team-check")
        defer { try? FileManager.default.removeItem(at: work) }
        // Its xcodebuild lines go to ~/Library/Logs/Slashplayed/team-check.txt (in Export Diagnostics).
        let logFile = LogFile(Paths.logs.appending(path: "team-check.txt"), t0: Date())
        let team = try await Signing.verifyTeam(id, stub: Paths.resource("signing"), work: work) { logFile.write($0) }
        Signing.enteredTeam = team
        teams = Signing.teams()
        appendLog("[companion] team: \(team.id) checked with Xcode\(team.isFree ? " (a free Personal Team)" : "")")
        return team
    }

    /// Lists the paired devices and Xcode's teams again now, rather than at the next 15 s check.
    func refreshDevices() async {
        if !isBusy { await chooseDevice() }
    }

    /// Works out what the games need, off the main thread (a few seconds), unless it's cached. Only for a
    /// device that copies them (the main window shows the size only then): it reads all of the install's
    /// Data/, which a stalled drive would hold.
    private func refreshGamesSize() {
        sizeTask?.cancel()
        let games = copiesGameFiles ? games.filter(Flavor.installed.contains) : []
        let compact = compactsGameFiles
        let key = Self.sizeKey(games, compact: compact)
        if let cached = sizeCache[key] {
            gamesSize = cached
            return
        }
        gamesSize = nil
        guard !games.isEmpty else { return }
        sizeTask = Task {
            guard let size = try? await GameFiles.size(of: games, compact: compact), !Task.isCancelled else { return }
            sizeCache[key] = size
            gamesSize = size
        }
    }

    private static func sizeKey(_ games: [Flavor], compact: Bool) -> String {
        games.map(\.rawValue).joined(separator: "+") + "@\(compact ? "c" : "r")@\(Flavor.installRoot.path)@\(GameFiles.installDate?.timeIntervalSince1970 ?? 0)"
    }

    private func refreshFreeSpace() async {
        let device = device
        let (free, missing) = await device.freeSpaceAndApp()
        freeSpaces[device.udid] = free
        setAppMissing(missing, on: device)
    }

    private func setAppMissing(_ missing: Bool, on device: Device) {
        guard missing != appMissing.contains(device.udid) else { return }
        if missing {
            appMissing.insert(device.udid)
            appendLog("[companion] Slashplayed isn't on the \(device.noun) (deleted there, or not installed yet); Play installs it")
        } else {
            appMissing.remove(device.udid)
        }
    }

    /// Every reachable device's free space, for Settings' Games (a device that's away keeps its last).
    func refreshAllFreeSpace() async {
        let reachable = await Device.paired()?.reachable ?? []
        for device in devices where reachable.contains(device.udid) {
            if let free = await device.freeSpaceNow() { freeSpaces[device.udid] = free }
        }
    }

    /// The step the headline shows: the failed one, else the one in progress, else the last finished.
    var current: Step? {
        steps.first { $0.state == .failed } ??
            steps.first { $0.state == .active || $0.state == .waitingOnUser } ??
            steps.last { $0.state == .done }
    }

    // MARK: Actions

    /// Play: the game the menu by Play picks, signed in on the device (its saved Battle.net sign-in, or its
    /// sign-in screen the first time), with no Battle.net on the Mac.
    func play() {
        if isRunning { return afterStopping(play) }
        start(StepID.allCases.filter { !StepID.battleNetOnly.contains($0) }) { try await self.playSteps(viaBattleNet: false) }
    }

    /// Play with My Mac's Battle.net: the game Battle.net launches, with the launch credentials it makes,
    /// relayed to the device. The way in if the device's own sign-in stops working.
    func playWithBattleNet() {
        if isRunning { return afterStopping(playWithBattleNet) }
        start(StepID.allCases) { try await self.playSteps(viaBattleNet: true) }
    }

    /// Play (either kind) while the client runs: the window offers it, so another game starts without
    /// Stop Client first (the rc6 run). Stops the client the way Stop Client does, waits for that run to
    /// end, then starts `next`.
    private func afterStopping(_ next: @escaping () -> Void) {
        let running = task
        appendLog("[companion] Play while the client runs: stopping it first")
        cancel()
        Task {
            await running?.value
            next()
        }
    }

    /// Copies the Mac's game files to the device for its games, without playing, whether or not Play
    /// copies them (Device.copiesGameFiles). The files go into the app's data container, so the app is
    /// built and installed first if it isn't yet.
    func copyGameFiles() {
        start([.build, .device, .install, .files]) {
            try await self.updateBuild()
            try await self.findDevice()
            try await self.installBuild()
            try await self.copyGameClients(for: nil)
            try await self.syncGameFiles(self.device.flavors, copy: true)
        }
    }

    /// Whether everything was asked to be copied to `device` again and that isn't done (copyEverythingAgain).
    func copyingAgain(_ device: Device) -> Bool { GameFiles.CopyJournal.Store(udid: device.udid).load().again != nil }

    /// Settings > Games' Copy Everything Again: packs the store again from nothing, and replaces every file of the
    /// device's, whatever it looks like (GameFiles.CopyJournal.again). For a device whose game can't read its data.
    /// The request is kept first: stopped anywhere, by a cancel or a quit too, the next Play that copies finishes it.
    func copyEverythingAgain(on chosen: Device) {
        start([.build, .device, .install, .files], on: chosen) {
            guard self.device == chosen else { throw StepFailure(.device, "\(chosen.name) isn't paired with this Mac any more.") }
            let journal = GameFiles.CopyJournal.Store(udid: chosen.udid)
            var asked = journal.load()
            asked.askAgain()
            journal.save(asked)
            self.appendLog("[companion] everything is copied to the \(chosen.noun) again")
            try await self.updateBuild()
            try await self.findDevice()
            try await self.installBuild()
            try await self.copyGameClients(for: nil)
            try await self.syncGameFiles(self.device.flavors, copy: true)
            if self.copyingAgain(chosen) {
                throw StepFailure(.files, "\(self.storeKeptBecause ?? "")\nThe first Play that can copies everything.", title: "Couldn't copy everything again")
            }
        }
    }

    /// What copying everything again to `device` takes, for the question before it. Slow the first time (GameFiles.size).
    func copyAgainQuestion(for device: Device) async -> String {
        let games = device.installedFlavors, compact = device.compactsGameFiles
        let key = Self.sizeKey(games, compact: compact)
        // Read with a time limit first: a drive that doesn't answer would hold the size, and the question.
        if sizeCache[key] == nil, (try? await GameInstall.read()) != nil {
            sizeCache[key] = try? await GameFiles.size(of: games, compact: compact)
        }
        let rate = copyRates[device.udid] ?? (device.kind == .headset || usbLinks[device.udid] == nil ? 27e6 : 34e6)
        let calls = sizeCache[key] == nil ? 0 : await Task.detached { GameFiles.callsToCopyAgain() }.value
        return Self.copyAgainQuestion(noun: device.noun, size: sizeCache[key], calls: calls, rate: rate, started: copyingAgain(device))
    }

    static func copyAgainQuestion(noun: String, size: Int64?, calls: Int, rate: Double, started: Bool) -> String {
        let cost = size.map { size in
            // A devicectl call takes 0.2 to 2 s on top of its bytes. Only an estimate, so to 5 minutes.
            let exact = (Double(size) / rate + Double(calls) * 0.6) / 60
            let minutes = exact > 10 ? Int((exact / 5).rounded()) * 5 : max(Int(exact.rounded(.up)), 1)
            let time = minutes < 90 ? "\(minutes) minute\(minutes == 1 ? "" : "s")" : "\((Double(minutes) / 60).formatted(.number.precision(.fractionLength(0...1)))) hours"
            return "about \(bytes(size)), and an estimated \(time), after a few minutes of getting them ready"
        } ?? "as much as the first copy, and as long"
        return (started ? "This was started before and isn't finished: it goes on where it stopped. In all, it's \(cost).\n\n"
                : "This sends all of this Mac's files for its games to the \(noun) again: \(cost).\n\n")
            + "It replaces all the game data there, including what a game downloaded itself, which it downloads again if it needs it. Your settings, addons, and sign-in stay.\n\n"
            + "No game can start on the \(noun) while the files are being replaced. If the copy stops or you cancel it, the next Play finishes it."
    }

    /// Copies the device's games' clients where Blizzard has a newer build (copyGameClients), with the app
    /// built and installed first if it needs it, without playing.
    func updateClient() {
        start([.build, .device, .install]) {
            try await self.updateBuild()
            try await self.findDevice()
            try await self.installBuild()
            try await self.setUpHelper()
            try await self.copyGameClients(for: nil)
        }
    }

    /// Setup Assistant's install step: what Play does before it starts the client, for every game ticked
    /// for `device`, so Slashplayed opens on the device alone afterwards. The build, the install, the
    /// helper's disk image and (iPad, iPhone) USB pairing, each game's client and build files, and the
    /// login identity file (the addons come with the app). Never a copy of the Mac's game files, which
    /// can take an hour: the device streams, and Play copies when copying is on.
    func installForSetup(on device: Device) {
        start([.build, .device, .install, .files, .sendLogin], on: device) {
            try await self.updateBuild()
            try await self.findDevice()
            try await self.installBuild()
            try await self.setUpHelper()
            try await self.copyGameClients(for: nil)
            try await self.syncGameFiles(self.device.flavors, copy: false)
            try await self.sendLoginFiles(nil)
        }
    }

    /// Pair Again (and -pair): a new RemotePairing record for the app. An iPad or iPhone gets one made
    /// over USB (Pairing). The headset makes its own, so its record is cleared instead (an empty file:
    /// devicectl can't delete), and its next launch shows the pairing screen (apps/client/sppair.m).
    func pairDevice() {
        start([.device]) {
            try await self.waitForDevice()
            if self.device.kind == .headset {
                self.set(.device, .active, title: "Clearing \(self.device.name)'s pairing…")
                do {
                    try await Pairing.clear(on: self.device)
                } catch let e as CancellationError {
                    throw e
                } catch is Device.AppMissing {
                    // Nothing to clear: a fresh install pairs at its first launch.
                    self.setAppMissing(true, on: self.device)
                    throw StepFailure(.device, "Press Play: it installs Slashplayed on the headset, which pairs when it first opens.",
                                      title: "Slashplayed isn't on the headset")
                } catch {
                    throw self.fail(.device, error)
                }
                self.set(.device, .done, title: "Cleared \(self.device.name)'s pairing",
                         detail: "The next time Slashplayed opens on the headset, it asks to pair: open Settings > General > Remote Devices and type the code it shows. The old Slashplayed entry there can be removed; leave this Mac's.")
                return
            }
            self.set(.device, .active, title: "Pairing with \(self.device.name) over USB…")
            do {
                let size = try await Pairing.send(to: self.device)
                self.appendLog("[companion] sent \(Pairing.devicePath) (\(size) bytes)")
            } catch let e as CancellationError {
                throw e
            } catch is Device.AppMissing {
                // The record goes in the app's data container; Play installs the app and pairs as it does.
                self.setAppMissing(true, on: self.device)
                throw StepFailure(.device, "Press Play: it installs Slashplayed on the \(self.device.noun) and pairs it over USB.",
                                  title: "Slashplayed isn't on the \(self.device.noun)")
            } catch {
                // Not "<device> not found": waitForDevice found it, and over Wi-Fi the record just can't be made.
                throw self.fail(.device, error, title: "Couldn't pair with the \(self.device.noun)")
            }
            self.set(.device, .done, title: "Paired with \(self.device.name)")
        }
    }

    /// Fetches the device's console logs, the client's logs and error reports and the system's crash
    /// reports about the app into ~/Library/Logs/Slashplayed/triage/, and puts the summary in the log.
    func pullDeviceLogs() {
        start([.device], anyModel: true) {
            try await self.waitForDevice()
            self.set(.device, .active, title: "Pulling logs from \(self.device.name)…", detail: "Listing the logs on the \(self.device.noun)…")
            let pulled = try await DeviceLogs.pull(from: self.device, flavors: self.device.flavors) { done, total in
                self.set(.device, .active, title: "Pulling logs from \(self.device.name)…",
                         detail: "\(done) of \(SetupStatus.count(total, "file"))", progress: total > 0 ? Double(done) / Double(total) : nil)
            }
            pulled.summary.split(separator: "\n", omittingEmptySubsequences: false).forEach { self.appendLog(String($0)) }
            self.pulledLogs = pulled.dir
            self.set(.device, .done, title: "Pulled \(SetupStatus.count(pulled.fetched.count, "log")) from \(self.device.name)",
                     detail: pulled.failed.isEmpty ? nil : "\(pulled.failed.count) couldn't be copied; see the log.")
        }
    }

    /// Syncs AddOns and/or SavedVariables from this Mac to a device, pulls a SavedVariables snapshot from
    /// a device to a local backup folder, or mirrors SavedVariables between two paired devices (`AddonSync`).
    func syncAddonsAndProfiles(_ request: AddonSync.Request) {
        start([.device, .files], on: request.primaryDevice, anyModel: request.allowsAnyPrimaryModel) {
            guard self.device.udid == request.primaryDevice.udid else {
                throw StepFailure(.device, "\(request.primaryDevice.name) is no longer paired with this Mac.",
                                  title: "\(request.primaryDevice.name) not found")
            }
            // Leave `self.flavor` nil (like Copy Game Files and Pull Device Logs) so the window header
            // never falsely claims "Playing <Flavor>" while syncing addons or pulling a backup.
            if let source = request.sourceDevice {
                guard self.devices.contains(where: { $0.udid == source.udid }) else {
                    throw StepFailure(.device, "\(source.name) is no longer paired with this Mac.",
                                      title: "\(source.name) not found")
                }
                self.activeSyncDeviceUDIDs = [self.device.udid, source.udid]
                self.syncSourceDevice = source
                self.dropTracker.reset(for: source.udid)
            }
            switch request.mode {
            case .macToDevice:
                self.set(.files, .pending, title: "Sync addons and profiles to the \(self.device.noun)")
                try await self.runMacToDeviceAddonSync(request)
            case .deviceToMac:
                self.set(.files, .pending, title: "Pull SavedVariables from the \(self.device.noun)")
                try await self.runDeviceToMacSnapshot(request)
            case .deviceToDevice:
                guard let source = request.sourceDevice else {
                    throw StepFailure(.device, AddonSync.SyncError.sameSourceAndDestination.localizedDescription,
                                      title: "Couldn't mirror SavedVariables")
                }
                guard source.udid != self.device.udid else {
                    throw StepFailure(.device, AddonSync.SyncError.sameSourceAndDestination.localizedDescription,
                                      title: "Couldn't mirror SavedVariables")
                }
                self.set(.files, .pending, title: "Mirror SavedVariables from \(source.name) to \(self.device.name)")
                try await self.runCrossDeviceMirror(request, source: source)
            }
        }
    }

    /// Updates the UI while waiting for Slashplayed to close on `targetDevice`, guarding against late
    /// callbacks after cancellation or completion.
    private func noteWaitingForClientToClose(pid: Int, on targetDevice: Device, actionVerb: String) {
        guard !Task.isCancelled, isBusy else { return }
        appendLog("[companion] waiting for Slashplayed on the \(targetDevice.noun) (pid \(pid)) to close before \(actionVerb)")
        let resumeVerb = actionVerb.hasPrefix("mirroring") ? "Mirroring" : "Syncing"
        set(.files, .waitingOnUser,
            title: "Close Slashplayed on the \(targetDevice.noun)",
            detail: "Exit World of Warcraft first so unsaved settings are saved, then close the Slashplayed app (swipe it away from the app switcher) on \(targetDevice.name). \(resumeVerb) continues automatically once Slashplayed is closed.")
    }

    /// Runs a blocking local filesystem scan off the main actor while forwarding structured task cancellation.
    private static func runCancellableDetached<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let worker = Task.detached(priority: .userInitiated) { try work() }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func runMacToDeviceAddonSync(_ request: AddonSync.Request) async throws {
        let targetDevice = device
        let retryAction = "try syncing again"
        try await waitForDevice(targetDevice)
        refreshUSBLink()

        let sourceFolder = request.localFolder ?? Flavor.installRoot.appending(path: request.flavor.folder, directoryHint: .isDirectory)
        var redactedAccounts: [String] = []
        let outcome: AddonSync.PushWorkflowOutcome
        do {
            let slowLine = { () -> String? in
                guard !self.slowCable else { return nil }
                let slow = USBLink.slowCable(self.usbLinks[targetDevice.udid], kind: targetDevice.kind,
                                             model: self.models[targetDevice.udid], copying: true,
                                             copyRate: self.copyRates[targetDevice.udid])
                return slow ? USBLink.slowCableLine : nil
            }
            transferGeneration += 1
            let gen = transferGeneration
            lastProgressSequence = 0
            defer {
                isCopyingFiles = false
                transferGeneration += 1
            }

            let addonJournal = AddonSync.AddonJournal.Store(udid: targetDevice.udid)
            outcome = try await AddonSync.runPushWorkflow(
                targetDeviceName: targetDevice.name,
                journalStore: addonJournal,
                listTargetFiles: {
                    self.set(.files, .active, title: "Checking addons and profiles…",
                             detail: "Comparing this Mac's \(request.flavor.name) files with the \(targetDevice.noun)'s.")
                    do {
                        return try await targetDevice.files(in: "Documents", recursive: true, retryAction: retryAction)
                    } catch let e as CancellationError {
                        throw e
                    } catch {
                        throw self.fail(.files, error, title: "Couldn't sync addons and profiles",
                                        detail: AddonSync.sanitizeDeviceError(error, redacting: redactedAccounts, redactCommandStderr: true))
                    }
                },
                makePlan: { deviceFiles in
                    let dirty = addonJournal.load().dirty
                    return try await Self.runCancellableDetached {
                        try AddonSync.planMacToDevice(
                            flavor: request.flavor,
                            sourceRoot: sourceFolder,
                            includeAddons: request.includeAddons,
                            includeSavedVariables: request.includeSavedVariables,
                            keepDestinationUIScale: request.keepDestinationUIScale,
                            deviceFiles: deviceFiles,
                            dirtyDestinations: dirty)
                    }
                },
                onPlanned: { plan, replanned in
                    redactedAccounts = Array(Set(redactedAccounts + plan.redactedAccounts))
                    self.appendLog("[companion] addon sync plan\(replanned ? " (refreshed after Slashplayed closed)" : "") — \(plan.summaryLogLine)")
                },
                checkFreeSpace: { plan in
                    guard plan.copyGrowth > 0 else { return }
                    self.set(.files, .active, title: "Checking space on the \(targetDevice.noun)…")
                    if let free = await targetDevice.freeSpaceNow() {
                        self.freeSpaces[targetDevice.udid] = free
                        let margin: Int64 = 500_000_000
                        if plan.copyGrowth > free.bytes - margin {
                            throw StepFailure(.files,
                                              "Syncing \(request.flavor.name) needs \(Self.bytes(plan.copyGrowth)) more on \(targetDevice.name), but it has \(free.text). Free space on the \(targetDevice.noun) and try again.",
                                              title: "Not enough free space on the \(targetDevice.noun)")
                        }
                    }
                },
                clientPID: { try await targetDevice.clientPID() },
                onWaitingForClient: { [weak self] pid in
                    await self?.noteWaitingForClientToClose(pid: pid, on: targetDevice, actionVerb: "writing addons and profiles")
                },
                onTransferStart: {
                    self.isCopyingFiles = true
                    self.lastProgressSequence = 0
                    self.lastCopyUSBRefresh = Date()
                },
                onProgress: { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.isCopyingFiles, gen == self.transferGeneration,
                              progress.sequence > self.lastProgressSequence else { return }
                        self.lastProgressSequence = progress.sequence
                        if Date().timeIntervalSince(self.lastCopyUSBRefresh) >= 5 {
                            self.lastCopyUSBRefresh = Date()
                            self.refreshUSBLink()
                        }
                        self.set(.files, .active,
                                 title: "Syncing addons and profiles to the \(targetDevice.noun)…",
                                 detail: progress.detailLine(slowCableLine: slowLine()),
                                 progress: progress.fractionCompleted)
                    }
                },
                copyFolder: { localDirectory, deviceDest, onDrop in
                    try await targetDevice.copy(localDirectory, to: deviceDest, onDrop: onDrop, retryAction: retryAction)
                },
                listFolder: { deviceSubdir, onDrop in
                    try await targetDevice.files(in: deviceSubdir, recursive: true, onDrop: { event in
                        Device.notifyDrop(event)
                        onDrop(event)
                    }, retryAction: retryAction)
                },
                copyToTemporary: { localDirectory, dest, domainID, onDrop in
                    try await targetDevice.copy(localDirectory, to: dest, domain: .temporary(domainID), onDrop: onDrop, retryAction: retryAction)
                },
                listTemporary: { subdir, domainID, onDrop in
                    try await targetDevice.files(in: subdir, recursive: true, domain: .temporary(domainID), onDrop: { event in
                        Device.notifyDrop(event)
                        onDrop(event)
                    }, retryAction: retryAction)
                },
                fetchFile: { devicePath, localDest, onDrop in
                    try await Device.retrying {
                        try await targetDevice.fetch(devicePath, to: localDest, onDrop: { event in
                            Device.notifyDrop(event)
                            onDrop(event)
                        }, retryAction: retryAction)
                    }
                },
                copyFile: { localSource, deviceDest, onDrop in
                    try await targetDevice.copy(localSource, to: deviceDest, onDrop: onDrop, retryAction: retryAction)
                })
        } catch let e as CancellationError {
            throw e
        } catch let stepFailure as StepFailure {
            throw stepFailure
        } catch let failure as AddonSync.PartialFailure {
            if failure.underlying is Device.AppMissing { setAppMissing(true, on: targetDevice) }
            if failure.hasRealProgress {
                let clampedBytes = min(failure.completedBytes, failure.totalBytes)
                appendLog("[companion] addon sync stopped on \(AddonSync.sanitizePathForLog(failure.failedLabel, redacting: redactedAccounts)) after \(failure.completedFiles) of \(SetupStatus.count(failure.totalFiles, "file")) (\(Self.bytes(clampedBytes)) of \(Self.bytes(failure.totalBytes))): \(AddonSync.sanitizePathForLog(failure.failureMessage, redacting: redactedAccounts))")
            }
            throw StepFailure(.files, failure.failureMessage,
                              title: failure.failureTitle ?? "Couldn't sync addons and profiles",
                              progress: failure.confirmedFraction,
                              isConnectionDrop: (failure.underlying as? Signing.Problem)?.isConnectionDrop == true)
        } catch {
            throw fail(.files, error, title: "Couldn't sync addons and profiles",
                       detail: AddonSync.sanitizeDeviceError(error, redacting: redactedAccounts))
        }

        switch outcome {
        case .upToDate(let plan):
            var notes: [String] = []
            let skipped = plan.skippedUnchangedAddons + plan.skippedUnchangedSavedVariables
            if skipped > 0 {
                notes.append("\(SetupStatus.count(skipped, "file")) already matched on the \(targetDevice.noun).")
            }
            if !plan.skippedProtectedAddons.isEmpty {
                notes.append("Preserved built-in \(plan.skippedProtectedAddons.joined(separator: ", ")).")
            }
            set(.files, .done, title: "Addons and profiles are up to date",
                detail: notes.isEmpty ? "Nothing needed to be copied for \(request.flavor.name)." : notes.joined(separator: " "))
        case .synced(_, let result):
            var detailParts: [String] = []
            if result.copiedFiles > 0 {
                detailParts.append("\(SetupStatus.count(result.copiedFiles, "file")) (\(Self.bytes(result.copiedBytes))) in \(Self.duration(result.duration))")
            }
            let unchanged = result.skippedUnchangedAddons + result.skippedUnchangedSavedVariables + (result.skippedMatchingEllesmereUI ? 1 : 0)
            if unchanged > 0 {
                detailParts.append("\(unchanged) unchanged skipped")
            }
            if !result.preservedEllesmereScaleKeys.isEmpty {
                detailParts.append("kept destination UI scale (\(result.preservedEllesmereScaleKeys.joined(separator: ", ")))")
            }
            if !result.skippedProtectedAddons.isEmpty {
                detailParts.append("preserved \(result.skippedProtectedAddons.joined(separator: ", "))")
            }
            let summaryDetail = detailParts.joined(separator: " · ")
            appendLog("[companion] addon sync finished for \(request.flavor.name): \(summaryDetail)")
            set(.files, .done,
                title: result.copiedFiles > 0
                    ? "Synced \(SetupStatus.count(result.copiedFiles, "file")) to \(targetDevice.name)"
                    : "Addons and profiles are up to date",
                detail: summaryDetail.isEmpty ? nil : summaryDetail)
            if result.copiedFiles > 0 { await refreshFreeSpace() }
        }
    }

    private func runDeviceToMacSnapshot(_ request: AddonSync.Request) async throws {
        let sourceDevice = device
        let retryAction = "try pulling the snapshot again"
        try await waitForDevice(sourceDevice)
        refreshUSBLink()

        set(.files, .active, title: "Listing SavedVariables on \(sourceDevice.name)…",
            detail: "Checking \(request.flavor.name) SavedVariables on the \(sourceDevice.noun).")
        let deviceFiles: [String: (size: Int64, date: Date)]
        do {
            deviceFiles = try await sourceDevice.files(in: "Documents", recursive: true, retryAction: retryAction)
        } catch let e as CancellationError {
            throw e
        } catch {
            throw fail(.files, error, title: "Couldn't pull SavedVariables snapshot",
                       detail: AddonSync.sanitizeDeviceError(error, redactCommandStderr: true))
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Documents", directoryHint: .isDirectory)
        let backupParent = request.localFolder ?? docs.appending(path: "Slashplayed Backups", directoryHint: .isDirectory)

        let result: AddonSync.SnapshotResult
        do {
            isCopyingFiles = true
            transferGeneration += 1
            lastProgressSequence = 0
            let gen = transferGeneration
            lastCopyUSBRefresh = Date()
            defer { isCopyingFiles = false }
            result = try await AddonSync.executePullSnapshot(
                flavor: request.flavor,
                sourceDeviceName: sourceDevice.name,
                backupParent: backupParent,
                deviceFiles: deviceFiles,
                onProgress: { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.isCopyingFiles, gen == self.transferGeneration,
                              progress.sequence > self.lastProgressSequence else { return }
                        self.lastProgressSequence = progress.sequence
                        if Date().timeIntervalSince(self.lastCopyUSBRefresh) >= 5 {
                            self.lastCopyUSBRefresh = Date()
                            self.refreshUSBLink()
                        }
                        self.set(.files, .active,
                                 title: "Pulling SavedVariables from \(sourceDevice.name)…",
                                 detail: progress.detailLine(),
                                 progress: progress.fractionCompleted)
                    }
                },
                fetchFile: { devicePath, localDest, onDrop in
                    try await Device.retrying {
                        try await sourceDevice.fetch(devicePath, to: localDest, onDrop: { event in
                            Device.notifyDrop(event)
                            onDrop(event)
                        }, retryAction: retryAction)
                    }
                })
        } catch let e as CancellationError {
            throw e
        } catch let failure as AddonSync.PartialFailure {
            if failure.underlying is Device.AppMissing { setAppMissing(true, on: sourceDevice) }
            throw StepFailure(.files, failure.failureMessage,
                              title: failure.failureTitle ?? "Couldn't pull SavedVariables snapshot",
                              progress: failure.confirmedFraction,
                              isConnectionDrop: (failure.underlying as? Signing.Problem)?.isConnectionDrop == true)
        } catch {
            throw fail(.files, error, title: "Couldn't pull SavedVariables snapshot",
                       detail: AddonSync.sanitizeDeviceError(error))
        }

        savedVariablesBackup = result.snapshotDirectory
        let detail = "\(SetupStatus.count(result.pulledFiles, "file")) (\(Self.bytes(result.pulledBytes))) saved in \(Self.duration(result.duration)) to \(result.snapshotDirectory.lastPathComponent)."
        appendLog("[companion] pulled \(request.flavor.name) SavedVariables snapshot: \(SetupStatus.count(result.pulledFiles, "file")), \(Self.bytes(result.pulledBytes))")
        set(.files, .done, title: "Pulled \(SetupStatus.count(result.pulledFiles, "profile file")) from \(sourceDevice.name)", detail: detail)
    }

    private func runCrossDeviceMirror(_ request: AddonSync.Request, source: Device) async throws {
        let targetDevice = device
        let retryAction = "try mirroring again"
        try await waitForDevice(source, setDone: false, useDeviceName: true)
        try await waitForDevice(targetDevice, setDone: false, useDeviceName: true)
        set(.device, .done, title: "\(source.name) and \(targetDevice.name) connected")
        refreshUSBLink()
        if source.kind != .headset {
            let srcLink = USBLink.now(udid: source.udid)
            usbLinks[source.udid] = srcLink
            dropTracker.usbLinkChanged(srcLink, for: source.udid)
        }

        var redactedAccounts: [String] = []
        let outcome: AddonSync.MirrorWorkflowOutcome
        do {
            let slowLine = { () -> String? in
                guard !self.slowCable else { return nil }
                let slow = USBLink.slowCable(self.usbLinks[targetDevice.udid], kind: targetDevice.kind,
                                             model: self.models[targetDevice.udid], copying: true,
                                             copyRate: self.copyRates[targetDevice.udid])
                return slow ? USBLink.slowCableLine : nil
            }
            transferGeneration += 1
            let gen = transferGeneration
            lastProgressSequence = 0
            defer {
                isCopyingFiles = false
                transferGeneration += 1
            }

            outcome = try await AddonSync.runMirrorWorkflow(
                flavor: request.flavor,
                sourceDeviceName: source.name,
                targetDeviceName: targetDevice.name,
                keepDestinationUIScale: request.keepDestinationUIScale,
                listSourceFiles: {
                    self.set(.files, .active, title: "Comparing SavedVariables…",
                             detail: "Listing \(request.flavor.name) SavedVariables on \(source.name) and \(targetDevice.name).")
                    do {
                        return try await source.files(in: "Documents", recursive: true, retryAction: retryAction)
                    } catch let e as CancellationError {
                        throw e
                    } catch let m as Device.AppMissing {
                        self.setAppMissing(true, on: source)
                        throw StepFailure(.files, m.localizedDescription, title: "Slashplayed isn't installed on the \(m.noun)")
                    } catch {
                        throw self.fail(.files, error, title: "Couldn't mirror SavedVariables",
                                        detail: AddonSync.sanitizeDeviceError(error, redacting: redactedAccounts, redactCommandStderr: true))
                    }
                },
                listTargetFiles: {
                    self.set(.files, .active, title: "Comparing SavedVariables…",
                             detail: "Listing \(request.flavor.name) SavedVariables on \(targetDevice.name).")
                    do {
                        return try await targetDevice.files(in: "Documents", recursive: true, retryAction: retryAction)
                    } catch let e as CancellationError {
                        throw e
                    } catch {
                        throw self.fail(.files, error, title: "Couldn't mirror SavedVariables",
                                        detail: AddonSync.sanitizeDeviceError(error, redacting: redactedAccounts, redactCommandStderr: true))
                    }
                },
                onPlanned: { plan, replanned in
                    redactedAccounts = Array(Set(redactedAccounts + plan.redactedAccounts))
                    self.appendLog("[companion] SavedVariables mirror plan\(replanned ? " (refreshed after Slashplayed closed)" : "") — \(plan.summaryLogLine)")
                },
                checkFreeSpace: { plan in
                    guard plan.copyGrowth > 0 else { return }
                    self.set(.files, .active, title: "Checking space on the \(targetDevice.noun)…")
                    if let free = await targetDevice.freeSpaceNow() {
                        self.freeSpaces[targetDevice.udid] = free
                        let margin: Int64 = 500_000_000
                        if plan.copyGrowth > free.bytes - margin {
                            throw StepFailure(.files,
                                              "Mirroring \(request.flavor.name) SavedVariables needs \(Self.bytes(plan.copyGrowth)) more on \(targetDevice.name), but it has \(free.text). Free space on the \(targetDevice.noun) and try again.",
                                              title: "Not enough free space on the \(targetDevice.noun)")
                        }
                    }
                },
                clientPID: { try await targetDevice.clientPID() },
                onWaitingForClient: { [weak self] pid in
                    await self?.noteWaitingForClientToClose(pid: pid, on: targetDevice, actionVerb: "mirroring SavedVariables")
                },
                onTransferStart: {
                    self.isCopyingFiles = true
                    self.lastProgressSequence = 0
                    self.lastCopyUSBRefresh = Date()
                },
                onProgress: { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.isCopyingFiles, gen == self.transferGeneration,
                              progress.sequence > self.lastProgressSequence else { return }
                        self.lastProgressSequence = progress.sequence
                        if Date().timeIntervalSince(self.lastCopyUSBRefresh) >= 5 {
                            self.lastCopyUSBRefresh = Date()
                            self.refreshUSBLink()
                        }
                        self.set(.files, .active,
                                 title: "Mirroring SavedVariables to \(targetDevice.name)…",
                                 detail: progress.detailLine(slowCableLine: slowLine()),
                                 progress: progress.fractionCompleted)
                    }
                },
                fetchFromSource: { devicePath, localDest, onDrop in
                    try await Device.retrying {
                        try await source.fetch(devicePath, to: localDest, onDrop: { event in
                            Device.notifyDrop(event)
                            onDrop(event)
                        }, retryAction: retryAction)
                    }
                },
                fetchFromTarget: { devicePath, localDest, onDrop in
                    try await Device.retrying {
                        try await targetDevice.fetch(devicePath, to: localDest, onDrop: { event in
                            Device.notifyDrop(event)
                            onDrop(event)
                        }, retryAction: retryAction)
                    }
                },
                copyToTarget: { localSource, deviceDest, onDrop in
                    try await targetDevice.copy(localSource, to: deviceDest, onDrop: onDrop, retryAction: retryAction)
                })
        } catch let e as CancellationError {
            throw e
        } catch let stepFailure as StepFailure {
            throw stepFailure
        } catch let failure as AddonSync.PartialFailure {
            if failure.underlying is Device.AppMissing {
                let missingDevice = failure.failedSide == .source ? source : targetDevice
                setAppMissing(true, on: missingDevice)
            }
            throw StepFailure(.files, failure.failureMessage,
                              title: failure.failureTitle ?? "Couldn't mirror SavedVariables",
                              progress: failure.confirmedFraction,
                              isConnectionDrop: (failure.underlying as? Signing.Problem)?.isConnectionDrop == true)
        } catch {
            throw fail(.files, error, title: "Couldn't mirror SavedVariables",
                       detail: AddonSync.sanitizeDeviceError(error, redacting: redactedAccounts))
        }

        switch outcome {
        case .upToDate(let plan):
            let detail = "\(SetupStatus.count(plan.skippedUnchangedFiles, "file")) already matched on \(targetDevice.name)."
            appendLog("[companion] mirrored \(request.flavor.name) SavedVariables from \(source.name) to \(targetDevice.name): \(detail)")
            set(.files, .done, title: "SavedVariables are already up to date on \(targetDevice.name)", detail: detail)
        case .mirrored(_, let result):
            var parts: [String] = []
            if result.copiedFiles > 0 {
                parts.append("\(SetupStatus.count(result.copiedFiles, "file")) (\(Self.bytes(result.copiedBytes))) in \(Self.duration(result.duration))")
            }
            let unchanged = result.skippedUnchangedFiles + (result.skippedMatchingEllesmereUI ? 1 : 0)
            if unchanged > 0 {
                parts.append("\(unchanged) unchanged skipped")
            }
            if !result.preservedEllesmereScaleKeys.isEmpty {
                parts.append("kept \(targetDevice.name)'s UI scale (\(result.preservedEllesmereScaleKeys.joined(separator: ", ")))")
            }
            if result.replacedNewerFiles > 0 {
                parts.append("replaced \(SetupStatus.count(result.replacedNewerFiles, "newer file"))")
            }
            let detail = parts.joined(separator: " · ")
            appendLog("[companion] mirrored \(request.flavor.name) SavedVariables from \(source.name) to \(targetDevice.name): \(detail)")
            set(.files, .done,
                title: result.copiedFiles > 0
                    ? "Mirrored \(SetupStatus.count(result.copiedFiles, "profile file")) to \(targetDevice.name)"
                    : "SavedVariables are already up to date on \(targetDevice.name)",
                detail: detail.isEmpty ? nil : detail)
            if result.copiedFiles > 0 { await refreshFreeSpace() }
        }
    }

    /// Zips the companion's logs, the device's (when it's reachable), the versions of everything and the
    /// window's steps, with Battle.net's values blanked out (Diagnostics), into
    /// ~/Library/Logs/Slashplayed/diagnostics/. Leaves the steps as they are, so a failure stays on screen,
    /// and needs neither Xcode's account nor the device: it's for when something's wrong.
    func exportDiagnostics() {
        guard !isBusy else { return }
        let window = steps.filter { $0.state != .pending }.map { step in
            "  \(step.state): \(step.title)" + (step.detail.map { " — " + $0.replacingOccurrences(of: "\n", with: " / ") } ?? "")
        }
        isBusy = true
        isExporting = true
        diagnosticsZip = nil
        diagnosticsNote = nil
        task = Task {
            defer {
                isBusy = false
                isExporting = false
                exportStatus = nil
                task = nil
            }
            let device = device
            var summary = ["Steps in the window:"] + (window.isEmpty ? ["  (none run yet)"] : window)
            do {
                var deviceLogs: URL?
                if device != .none, await device.isAvailable() {
                    appendLog("[companion] pulling logs from \(device.name) for the diagnostics")
                    exportStatus = "Pulling the \(device.noun)'s logs first. This can take a few minutes…"
                    do {
                        deviceLogs = try await DeviceLogs.pull(from: device, flavors: device.flavors) { done, total in
                            self.exportStatus = "Pulling the \(device.noun)'s logs first: \(done) of \(SetupStatus.count(total, "file"))…"
                        }.dir
                    } catch let e as CancellationError {
                        throw e
                    } catch {
                        diagnosticsNote = "The \(device.noun)'s logs couldn't be pulled: \(error.localizedDescription)"
                    }
                } else {
                    diagnosticsNote = device == .none ? nil
                        : "The \(device.noun) wasn't reachable, so its logs aren't included. Wake or connect it and export again for those."
                }
                if let note = diagnosticsNote { summary += ["", note] }
                exportStatus = "Zipping the logs…"
                let list = (try? await Device.json(["list", "devices"]))?["devices"] as? [[String: Any]] ?? []
                let entry = list.first { ($0["hardwareProperties"] as? [String: Any])?["udid"] as? String == device.udid }
                // Every device's identifiers and names, not only this one's: the logs name the others too.
                // Every team Xcode lists, signed in or not, and the chosen one: older logs name them.
                let accounts = Signing.xcodeAccounts()
                let stored = UserDefaults.standard.string(forKey: Signing.teamKey)
                let teams = accounts.known + (stored.map { [Signing.Team(id: $0, name: $0, isFree: false)] } ?? [])
                let appleIDs = Signing.accounts(appleIDLists: Signing.preferences("com.apple.dt.Xcode")["DVTDeveloperAccountManagerAppleIDLists"]).usernames
                let input = Diagnostics.Input(
                    logs: Paths.logs, deviceLogs: deviceLogs,
                    versions: Diagnostics.versions(device: device, deviceInfo: entry, xcode: await Diagnostics.xcodeVersion()),
                    summary: summary.joined(separator: "\n"), secrets: Diagnostics.netBattleSecrets(),
                    deviceIDs: Diagnostics.deviceIdentifiers(in: list, devices: Device.cached + devices + [device]),
                    personal: Diagnostics.personalDetails(fullName: NSFullUserName(), teams: teams, appleIDs: Array(appleIDs),
                                                          in: list, devices: Device.cached + devices + [device],
                                                          hosts: Diagnostics.macNames()),
                    excluded: [TokenRelay.exportDirectory], output: Diagnostics.outputURL())
                try Task.checkCancellation()
                let exported = try await Task.detached { try Diagnostics.export(input) }.value
                diagnosticsZip = exported.zip
                appendLog("[companion] diagnostics saved to \(exported.zip.path). \(Diagnostics.redactedLine(exported))")
            } catch is CancellationError {
                diagnosticsNote = "Export Diagnostics was cancelled."
            } catch {
                diagnosticsNote = "Export Diagnostics failed: \(error.localizedDescription)"
                appendLog("[companion] \(diagnosticsNote!)")
            }
        }
    }

    /// Starts an action: picks the device (`chosen` if given, else as chooseDevice does), then shows the
    /// steps `ids` (nil: Play's, freshSteps) and runs `body`. A device whose model can't run the client
    /// stops it before anything is built or installed, unless `anyModel` (pulling its logs, which say why):
    /// otherwise a pinned or last-used A12X iPad Pro built, installed, and launched, and the client died at
    /// its first instruction the chip lacks.
    private func start(_ ids: [StepID]?, on chosen: Device? = nil, anyModel: Bool = false,
                       _ body: @escaping () async throws -> Void) {
        guard !isBusy else { return }
        target = chosen?.udid
        flavor = nil
        launch = nil
        latest = [:]
        aheadProducts = []
        onDevice = [:]
        foundAtStart = false
        libraryNames = []
        listed = nil
        canRetryLaunch = false
        unsupportedIssue = nil
        pulledLogs = nil
        savedVariablesBackup = nil
        activeSyncDeviceUDIDs = []
        syncSourceDevice = nil
        diagnosticsZip = nil
        diagnosticsNote = nil
        log.removeAll()
        steps = Self.freshSteps(device, ids)
        run {
            await self.chooseDevice()
            self.foundAtStart = self.deviceAvailable == true
            self.target = nil
            self.dropTracker.reset(for: self.device.udid)
            self.retryOverlay.clear()
            self.steps = Self.freshSteps(self.device, ids)
            if !anyModel, let reason = self.unsupportedReason(self.device) {
                self.appendLog("[companion] \(self.device.name) (\(self.models[self.device.udid] ?? "?")): \(reason)")
                throw StepFailure(.device, reason + " Pick another device in the device menu.",
                                  title: "\(self.device.name) can't run Slashplayed")
            }
            // A game the model can't run (Retail and Forever on a 6 GB one) is dropped from its games, chosen
            // before this rule or before its model was known, so it's neither built nor copied.
            let blocked = self.blockedFlavors(on: self.device)
            if !blocked.isEmpty, !Set(self.device.flavors).isDisjoint(with: blocked) {
                let kept = self.device.flavors.filter { !blocked.contains($0) }
                self.device.setFlavors(kept.isEmpty ? [.classicEra] : kept)
                self.games = self.device.flavors
                self.playGame = self.device.playGame
                self.gamesRevision += 1
                self.appendLog("[companion] \(self.device.name): \(self.blockedReason(on: self.device) ?? "") Dropped from its games.")
            }
            // A 6 GB model is only partly tested: its log says so, so a report from one does.
            if let note = self.device.untestedNote(model: self.models[self.device.udid]) {
                self.appendLog("[companion] \(self.device.name) (\(self.models[self.device.udid] ?? "?")): \(note)")
            }
            // Before the device: its app's data container is named by the bundle ID, from the team.
            do {
                try await Signing.checkXcode()
                self.teamID = try await Signing.resolveTeam(fetchingWith: Paths.resource("signing")) { self.appendLog("[companion] \($0)") }.id
            } catch let p as Signing.Problem {
                throw self.fail(.device, p)
            }
            guard self.device != .none else {
                throw StepFailure(.device, "No device is paired with this Mac. Pair your iPad, iPhone, or Vision Pro in Xcode " +
                                  "(Xcode > Open Developer Tool > Device Hub) with Developer Mode on.")
            }
            try await body()
        }
    }

    func retryLaunch() {
        guard !isBusy, let launch else { return }
        canRetryLaunch = false
        refreshUSBLink()
        dropTracker.reset(for: device.udid)
        retryOverlay.clear()
        for id in [StepID.start, .prepare, .running] { reset(id) }
        run { try await self.launchSteps(launch) }
    }

    func cancel() {
        if isRunning { stopping = true }
        task?.cancel()
        if AddonSync.shouldStopLauncherOnCancel(isRunning: isRunning, activeLaunch: activeLaunch) {
            Task { await launcher.stop() }
        }
    }

    // MARK: Steps

    private func playSteps(viaBattleNet: Bool) async throws {
        let launch: TokenRelay.Launch
        var pendingTokenFile: URL?
        if viaBattleNet {
            // Battle.net launches the client from the install, so a drive that doesn't answer is said first.
            _ = try await readInstall(for: .battleNet,
                fix: "Play with My Mac's Battle.net starts the game from it. Try again once the drive answers, or press Play to sign in on the \(device.noun) instead.")
            (launch, pendingTokenFile) = try await battleNetSteps()
            device.setPlayGame(launch.flavor)
            playGame = device.playGame
        } else {
            // Chosen after the device (start), whose games the menu lists.
            guard let game = playGame else {
                throw StepFailure(.build, "Tick a game for the \(device.noun) in Settings > Games.")
            }
            launch = TokenRelay.Launch(flavor: game, arguments: game.launcherArguments)
            pendingTokenFile = nil
        }
        defer { if let pendingTokenFile { TokenRelay.scrub(pendingTokenFile) } }
        flavor = launch.flavor

        // The Mac-side work first, so the device only has to be awake for the copying.
        try await updateBuild()
        try await findDevice()
        try await installBuild()
        try await setUpHelper()
        try await copyGameClients(for: launch.flavor)
        // Copying needs a game install here; without one, the device's client fetches its data itself. With
        // copying off the install isn't read at all (GameInstall.reads), so a stalled drive can't hold Play.
        var copies = false
        if device.copiesGameFiles { copies = try await !readInstall(for: .files, fix: copyFix).flavors.isEmpty }
        try await syncGameFiles([launch.flavor], copy: copies)

        try await sendLoginFiles(pendingTokenFile)
        // Scrub the Mac staging file immediately once copied to the device rather than waiting for gameplay to end.
        if let tokenFile = pendingTokenFile {
            if TokenRelay.scrub(tokenFile) {
                pendingTokenFile = nil
            } else {
                appendLog("[companion] couldn't finish scrubbing the staged token file; will retry on exit")
            }
        }
        self.launch = launch

        try await launchSteps(launch)
    }

    /// The small identity file login needs from the Mac, if the device hasn't got it, and with Play with
    /// My Mac's Battle.net, its launch credentials (`tokenFile`).
    private func sendLoginFiles(_ tokenFile: URL?) async throws {
        set(.sendLogin, .active, title: tokenFile == nil ? "Checking the login files on \(device.noun)…" : "Sending login token to \(device.noun)…")
        do {
            if try await GameFiles.sendIdentityIfMissing(to: device, library: takeLibrary()) {
                appendLog("[companion] sent Library/spidentity (the small identity file login needs from the Mac)")
            }
            if let tokenFile { try await device.copy(tokenFile, to: "Library/spnetbattle.plist") }
        } catch let e as CancellationError {
            throw e
        } catch {
            throw fail(.sendLogin, error)
        }
        set(.sendLogin, .done, title: tokenFile == nil ? "Login files in place" : "Login token sent")
    }

    /// Battle.net's part of Play with My Mac's Battle.net: the launch it makes (killed at once), and its
    /// launch credentials exported to a file only this user can read, which the caller deletes.
    private func battleNetSteps() async throws -> (TokenRelay.Launch, URL) {
        if let (_, flavor) = TokenRelay.runningClient() {
            throw StepFailure(.battleNet, "\(flavor.name) is already running on this Mac. Quit it, then try again.")
        }
        let oldTimestamp = await TokenRelay.tokenTimestamp()
        set(.battleNet, .waitingOnUser, title: "Waiting for “Play” click in Battle.net…",
            detail: "Pick the game in Battle.net and click Play. The Mac client is closed as soon as it starts.")
        let launch = try await TokenRelay.catchClientLaunch()
        // Battle.net's arguments can carry credential values, so only the option names (the "-x" or
        // "--x" part, before any "=") and a count go in the log.
        let names = launch.arguments.filter { $0.hasPrefix("-") }.map { String($0.prefix { $0 != "=" }) }
        appendLog("[companion] caught the \(launch.flavor.name) client, \(SetupStatus.count(launch.arguments.count, "argument")), options: \(names.joined(separator: " "))")
        guard device.flavors.contains(launch.flavor) else {
            let others = device.flavors.map(\.name).joined(separator: " or ")
            throw StepFailure(.battleNet, "\(launch.flavor.name) isn't on the \(device.name). Tick it in Settings > Games, or pick \(others) in Battle.net.")
        }
        guard launch.hasToken else {
            throw StepFailure(.battleNet, "Battle.net launched \(launch.flavor.name) without -launcherlogin, so it made no new token. Restart Battle.net and try again.")
        }
        set(.battleNet, .done, title: "Battle.net launched \(launch.flavor.name)")

        set(.token, .active, title: "Waiting for Battle.net to write the login token…")
        guard try await TokenRelay.waitForNewToken(after: oldTimestamp) else {
            throw StepFailure(.token, "Battle.net didn't write a new token within 15 s. Restart Battle.net and try again.")
        }
        let tokenFile = try await TokenRelay.export()
        set(.token, .done, title: "Got a new login token")
        return (launch, tokenFile)
    }

    /// Holds `step` while the device is locked (Device.lock; one that can't be asked isn't held), as
    /// "Put on the headset to <purpose>" or "Unlock the iPad to <purpose>". The client starts only on an
    /// unlocked device, and Xcode's provisioning for it waits a minute for a locked one and then fails
    /// (rc8's run: Play rebuilding with the headset on the desk). A lockState call that met a Wi-Fi drop is
    /// asked again, keeping whatever the step shows, up to maxDrops in a row (the Mac made a new tunnel
    /// within 22 s in rc15's run; each call takes about 5 s); then the device counts as one that can't be
    /// asked. Returns whether it waited.
    @discardableResult
    private func waitForUnlock(_ step: StepID, to purpose: String) async throws -> Bool {
        var waited = false, drops = 0
        wait: while true {
            switch await device.lock() {
            case .unlocked, .unknown:
                break wait
            case .dropped:
                drops += 1
                appendLog("[companion] the connection to the \(device.noun) dropped while asking whether it's locked; asking again")
                if drops >= Self.maxLockDrops {
                    appendLog("[companion] the \(device.noun)'s lock state couldn't be read \(drops) times; going on")
                    break wait
                }
            case .locked:
                drops = 0
                if !waited { appendLog("[companion] the \(device.noun) is locked; waiting for it to \(purpose)") }
                waited = true
                switch device.kind {
                case .headset:
                    set(step, .waitingOnUser, title: "Put on the headset to \(purpose)",
                        detail: "This can only happen while you wear the headset (it's locked now).")
                case .iPad, .iPhone:
                    set(step, .waitingOnUser, title: "Unlock the \(device.noun) to \(purpose)",
                        detail: "This can only happen while the \(device.noun) is unlocked. Setting Auto-Lock to Never (Settings > Display & Brightness) keeps it from locking during a long copy.")
                }
            }
            try await Task.sleep(for: .seconds(2))
        }
        if waited { appendLog("[companion] the \(device.noun) is unlocked") }
        return waited
    }

    /// How many lockState drops in a row waitForUnlock sits through: about 2 minutes at ~7 s a call.
    static let maxLockDrops = 16

    private func launchSteps(_ launch: TokenRelay.Launch) async throws {
        try await waitForUnlock(.start, to: "start the client")
        activeLaunch = true
        defer { activeLaunch = false }
        do {
            try await launcher.launch(launch.flavor, on: device, arguments: launch.arguments)
        } catch let e as CancellationError {
            throw e
        } catch let p as Signing.Problem {
            canRetryLaunch = true
            throw StepFailure(steps.first { $0.state == .active }?.id ?? .start, p.message, title: p.title,
                              isConnectionDrop: p.isConnectionDrop)
        } catch {
            canRetryLaunch = true
            // A free team's app opens only once its developer is trusted on the device, a step Xcode can't do.
            let free = Signing.teams().first { $0.id == teamID }?.isFree == true
            let trust = free ? " If the \(device.noun) says “Untrusted Developer”: on it, open Settings > General > VPN & Device Management, tap your Apple ID under Developer App, tap Trust, then press Retry Launch." : ""
            throw StepFailure(steps.first { $0.state == .active }?.id ?? .start, error.localizedDescription + trust)
        }
        set(.prepare, .done, title: "Code pages prepared")
        set(.running, .active, title: "Running on \(device.noun)", detail: "Playing \(launch.flavor.name). Logs are in ~/Library/Logs/Slashplayed/.")
        isRunning = true
        stopping = false
        let status = await launcher.waitForExit()
        isRunning = false
        if stopping {
            set(.running, .done, title: "Client stopped")
        } else if let code = launcher.exitCode, code != 0 {
            // With copying off and no copied store known there, the data is the game's own: its words are quoted.
            let store = BuiltOnStore(udid: device.udid)
            if launcher.saidDamaged, device.copiesGameFiles || store.isThere {
                let next = store.gameSaysDamaged()
                appendLog("[companion] the game can't read its data on the \(device.noun): \(next == .sendsWhole ? "its store was built on the last one, so it's sent one packed whole from now on" : "its store wasn't built on another")")
                throw StepFailure(.running, ClientStop.damagedMessage(next, noun: device.noun))
            }
            throw StepFailure(.running, ClientStop.message(code: code, alert: launcher.lastAlert))
        } else {
            set(.running, .done, title: "Client exited", detail: status == 0 ? nil : "devicectl exited with status \(status).")
        }
    }

    /// Asks Blizzard for each of the device's games' current build (ClientBuild.check: what copyGameClients
    /// and the files step send), and rebuilds the device app (Mac only) when its last build didn't finish or
    /// is out of date (ClientBuild.isComplete: this companion's resources, the bundle ID, the entitlements, the
    /// profile). A game patch never rebuilds it: the app holds no game, and the new client is copied to the
    /// device by itself. When the patch service can't be reached, a game's client isn't copied, and the
    /// device plays the one it has.
    private func updateBuild() async throws {
        set(.build, .active, title: "Checking the app build…", detail: "Asking Blizzard for each game's current build.")
        let check = try await ClientBuild.check(device)
        latest = check.latest
        for (f, why) in check.unchecked.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            appendLog("[companion] couldn't ask Blizzard for \(f.name)'s current build: \(why)")
        }
        guard !ClientBuild.isComplete(device) else {
            let unchecked = check.unchecked.isEmpty ? nil
                : "Blizzard couldn't be reached to check for a newer build of \(check.unchecked.keys.map(\.name).sorted().joined(separator: ", ")), so the \(device.noun) plays the one it has."
            set(.build, .done, title: "The app build is up to date", detail: unchecked)
            return
        }
        set(.build, .active, title: "Building the app…",
            detail: "Under a minute, on this Mac. The \(device.noun) is needed only at the end, to sign the app.")
        let start = Date()
        do {
            try await ClientBuild.build(device, beforeSigning: {
                // Xcode registers the device and makes its profile now, which needs it unlocked.
                if try await self.waitForUnlock(.build, to: "sign the app") {
                    self.set(.build, .active, title: "Building the app…", detail: "Signing the app for the \(self.device.noun).")
                }
            }) { [weak self] in self?.appendLog($0) }
        } catch let e as CancellationError {
            throw e
        } catch {
            throw fail(.build, error)
        }
        profileExpires = ClientBuild.profile(device)?.expires
        set(.build, .done, title: "Built the app", detail: "In \(Self.duration(Date().timeIntervalSince(start))).")
    }

    /// The copy step's failure for a client this version can't run (a game patch, or the patch drill), with
    /// Report It…'s pre-filled issue (unsupportedIssue), whose URL is logged too.
    private func unsupported(_ e: BindCheck.Unsupported, latest: [Flavor: BlizzardCDN.Version]) -> StepFailure {
        let f = Flavor(rawValue: e.flavor)
        let name = f?.name ?? e.flavor, build = f.flatMap { latest[$0]?.versionsName } ?? "(unknown build)"
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let issue = BindCheck.issueURL(flavorName: name, build: build, companionVersion: version, unsupported: e)
        unsupportedIssue = issue
        appendLog("[companion] Report It… opens \(issue.absoluteString)")
        return StepFailure(.install, BindCheck.message(flavorName: name, build: build, unsupported: e),
                           title: "\(name) \(build) isn't supported yet")
    }

    /// Installs the build unless the device holds the one this Mac last installed there (ClientBuild.installNeed):
    /// a record on this Mac alone isn't enough, as the app may have been deleted on the device or installed
    /// again from another Mac, and the iPad and the iPhone share the build. Before every copy into the app's
    /// data container (setUpHelper and after), which needs the app there.
    private func installBuild() async throws {
        let device = device
        set(.install, .active, title: "Checking the app on the \(device.noun)…")
        var app = await device.app(Signing.bundleID)
        // No answer: the device may have gone since the action found it (findDevice), so it's waited for now.
        if app == .unknown, foundAtStart {
            try await waitForDevice()
            set(.install, .active, title: "Checking the app on the \(device.noun)…")
            app = await device.app(Signing.bundleID)
        }
        let need = ClientBuild.installNeed(device, app: app)
        let why: String
        switch need {
        case .upToDate:
            set(.install, .done, title: "The \(device.noun) has the latest app")
            return
        case .notOnDevice:
            setAppMissing(true, on: device)
            why = "Slashplayed isn't on the \(device.noun) (not installed yet, or deleted there)"
        case .notFromThisMac: why = "this Mac hasn't installed Slashplayed on the \(device.noun) before (it may have another Mac's)"
        case .olderBuild: why = "the \(device.noun) has an earlier build than this one"
        case .replaced: why = "Slashplayed was installed on the \(device.noun) again since this Mac installed it (from another Mac or Xcode)"
        }
        appendLog("[companion] installing the app: \(why)")
        set(.install, .active, title: "Installing the app on the \(device.noun)…")
        do {
            try await ClientBuild.install(device) { [weak self] in self?.appendLog($0) }
        } catch let e as CancellationError {
            throw e
        } catch {
            throw fail(.install, error)
        }
        setAppMissing(false, on: device)
        set(.install, .done, title: "Installed the app")
    }

    /// The device's game clients (Library/spgames, ClientBuild.deviceClients), once the companion's app is
    /// installed: Play, Update Client, and Copy Game Files. Each is compared with Blizzard's current build
    /// (`latest`, the build step's, ClientBuild.clientCopy): one the device got itself that's newer (an Update
    /// or an install there, ahead of the patch service the Mac asked) keeps its game data's row and configs
    /// (aheadProducts, for the files step) and is named in the main window; an older or missing one is
    /// replaced by copyGameClients. Nothing here stops the action: a device that can't be read is logged, and
    /// .build.info's own check (GameStore.deviceBuildInfo) still keeps a newer row. Returns what
    /// Library/spgames holds, for copyGameClients, which runs this first; nil when the device couldn't be read.
    private func checkDeviceUpdates() async throws -> [Flavor: ClientBuild.DeviceClient]? {
        let device = device
        do {
            let clients = try await ClientBuild.deviceClients(device, library: takeLibrary())
            onDevice = clients.mapValues(\.stamp)
            var ahead: [Flavor: String] = [:]
            for (flavor, client) in clients.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                let have = "\(flavor.name) \(client.stamp.version)'s client (spsource \(client.source ?? "none"))"
                guard let version = latest[flavor] else {
                    appendLog("[companion] the \(device.noun) has \(have); Blizzard's current build wasn't asked, so it's left as it is")
                    continue
                }
                switch ClientBuild.clientCopy(device: client.stamp, mac: .from(product: flavor.product, version: version)) {
                case .upToDate:
                    appendLog("[companion] the \(device.noun) has \(have), Blizzard's current build")
                case .copy:
                    appendLog("[companion] the \(device.noun) has \(have), older than Blizzard's \(version.versionsName)")
                case .newerOnDevice:
                    ahead[flavor] = client.stamp.version
                    appendLog("[companion] the \(device.noun) has \(have), newer than Blizzard's \(version.versionsName) as this Mac asked: it plays that, and its game data's build stays \(client.stamp.version)")
                }
            }
            aheadProducts = ahead.keys.map(\.product).sorted()
            UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: ahead.map { ($0.key.rawValue, $0.value) }),
                                      forKey: ClientBuild.aheadKey(device))
            if device == self.device { updatedOnDevice = ahead }
            return clients
        } catch let e as CancellationError {
            throw e
        } catch {
            appendLog("[companion] couldn't read the game clients on the \(device.noun) (Library/spgames): \(error.localizedDescription)")
            return nil
        }
    }

    /// Each game's client into the device's Library/spgames (ClientBuild.copyClient), the one step Play,
    /// Update Client, Setup, and Copy Game Files each run once the app is installed: the unchanged arm64 slice
    /// of Blizzard's current build, which the launcher loads with spguest (apps/client/spguestlaunch.m), when
    /// the device's (read first, checkDeviceUpdates: a device that can't be read gets nothing, as it may hold
    /// a newer build) is missing or older (ClientBuild.clientCopy). The files step after it compares with
    /// the builds this leaves on the device (onDevice), so it must run first. This is what a game patch comes
    /// to: a ~50 MB copy, not a new app. Each slice is checked against the bundled shims first (BindCheck), so a patch this
    /// version doesn't know never reaches the device: for `flavor` (Play's game; nil, every ticked game) it
    /// stops the action with Report It…'s issue once the other games are copied, and another game's is
    /// logged and left as it is. The patch drill (BindCheck.drillImport) withholds its symbol from that
    /// check and checks `flavor`'s games even when they're up to date, so it fires without a patch. A client
    /// running on the device maps the file it loaded, so it's stopped just before the first write to the
    /// device, once a slice is downloaded and binds: a download that fails, or a patch this version can't
    /// run, leaves a game being played alone; so does a process listing that fails, which fails that copy.
    /// Borrows the install step's row as setUpHelper does. A copy that fails otherwise is logged, and the next
    /// action copies it again.
    private func copyGameClients(for flavor: Flavor?) async throws {
        guard let clients = try await checkDeviceUpdates() else { return }
        let device = device, installed = steps.first { $0.id == .install }
        defer { if let installed, let i = steps.firstIndex(where: { $0.id == .install }) { steps[i] = installed } }
        let exports: BindCheck.Manifest
        do {
            exports = try BindCheck.Manifest(Paths.platformResources(device).appending(path: "exports.json"))
        } catch {
            throw StepFailure(.install, error.localizedDescription)
        }
        let drill = BindCheck.drillImport
        if let drill {
            exports.withheld = [drill]
            appendLog("[companion] patch drill: withholding \(drill) from the bundled shims")
        }
        var stopped = false, unsupported: BindCheck.Unsupported?
        for game in device.flavors {
            guard let version = latest[game] else { continue }
            let mac = ClientAssembly.Stamp.from(product: game.product, version: version), have = clients[game]?.stamp
            var decision = ClientBuild.clientCopy(device: have, mac: mac)
            // A client of this build with no spsource is an older Slashplayed's own image (an MH_BUNDLE it made
            // and signed there, which never wrote one): the launcher retires it and would fetch the slice over
            // the network, so the Mac copies it now. A newer one stays: its game data is that build, which the
            // launcher fetches.
            if decision == .upToDate, clients[game]?.source == nil { decision = .copy }
            if decision == .upToDate, drill != nil, flavor.map({ $0 == game }) ?? true { decision = .copy }
            switch decision {
            case .upToDate: continue
            case .newerOnDevice:
                appendLog("[companion] the \(device.noun) has \(game.name) \(have?.version ?? "")'s client, newer than \(version.versionsName): it's kept")
                continue
            case .copy: break
            }
            set(.install, .active, title: "Copying \(game.name) to the \(device.noun)…")
            let start = Date()
            do {
                let size = try await ClientBuild.copyClient(game, version: version, to: device, against: exports, log: { [weak self] in
                    self?.appendLog("[companion] \($0)")
                }, beforeWrite: {
                    guard !stopped else { return }
                    // A listing that failed can't say no client is running, so this game's copy waits for the
                    // next action rather than write over a file a running client maps; the next game asks again.
                    let pid: Int?
                    do {
                        pid = try await device.clientPID()
                    } catch let e as CancellationError {
                        throw e
                    } catch {
                        throw Failure("the \(device.noun)'s running processes couldn't be listed to stop a client that may be running (\(error.localizedDescription))")
                    }
                    stopped = true
                    guard let pid else { return }
                    self.set(.install, .active, title: "Stopping the client running on the \(device.noun)…")
                    self.appendLog("[companion] stopping the client running on the \(device.noun) (pid \(pid)) before copying over its file")
                    await device.kill(pid: pid)
                    try await Task.sleep(for: Device.stopWait)
                    self.set(.install, .active, title: "Copying \(game.name) to the \(device.noun)…")
                })
                onDevice[game] = mac
                appendLog("[companion] copied \(game.name) \(version.versionsName)'s client to the \(device.noun)'s Library/spgames (\(Self.bytes(size)), \(String(format: "%.1f", Date().timeIntervalSince(start))) s)\(have.map { ", replacing \($0.version)" } ?? "")")
            } catch let e as CancellationError {
                throw e
            } catch let e as BindCheck.Unsupported {
                if flavor.map({ $0 == game }) ?? true {
                    unsupported = unsupported ?? e
                } else {
                    appendLog("[companion] \(game.name) \(version.versionsName) isn't supported by this version of Slashplayed yet, so its client isn't copied; the \(device.noun) keeps \(have.map { "its \($0.version)" } ?? "none")")
                }
            } catch {
                appendLog("[companion] couldn't copy \(game.name)'s client to the \(device.noun): \(error.localizedDescription); it's copied at the next action")
            }
        }
        if let unsupported { throw self.unsupported(unsupported, latest: latest) }
    }

    /// What the client's JIT helper needs on the device (apps/client/spjit.m), in the app's data
    /// container: the developer disk image, for when the device has none mounted (DeveloperDiskImage), and
    /// on an iPad or iPhone the RemotePairing record (Pairing; the headset pairs itself). Each is copied
    /// only when it's missing or, for the image, Xcode has a newer one.
    /// It borrows the install step's row for its progress and puts the row back as it was afterwards,
    /// without set(): installBuild already logged the step as done, and a second "[step] done:" line
    /// read as a second install.
    private func setUpHelper() async throws {
        let installed = steps.first { $0.id == .install }
        set(.install, .active, title: "Checking the \(device.noun)'s developer disk image…")
        // Each failure is headed for what failed: the install itself went fine by now, and "Couldn't install
        // the client" over a pairing record that needs USB sent people looking at the wrong thing.
        do {
            if let version = try await DeveloperDiskImage.sendIfNeeded(to: device, onLine: { [weak self] in self?.appendLog("[companion] \($0)") }) {
                appendLog("[companion] copied the developer disk image (\(version)) to \(DeveloperDiskImage.deviceDir)")
            }
            libraryNames = [DeveloperDiskImage.versionFile]
        } catch let e as CancellationError {
            throw e
        } catch {
            throw fail(.install, error, title: "Couldn't copy the developer disk image to the \(device.noun)")
        }
        do {
            // Missing, or emptied (a headset's Pair Again, or an iPad or iPhone whose launcher found it rejected).
            if device.kind != .headset { listed = try await listLibrary(recursive: true) }
            if let library = listed, (library[(Pairing.devicePath as NSString).lastPathComponent]?.size ?? 0) == 0 {
                listed = nil
                set(.install, .active, title: "Pairing with the \(device.noun) over USB…")
                let size = try await Pairing.send(to: device)
                appendLog("[companion] sent \(Pairing.devicePath) (\(size) bytes)")
            }
        } catch let e as CancellationError {
            throw e
        } catch {
            throw fail(.install, error, title: "Couldn't pair with the \(device.noun)")
        }
        if let installed, let i = steps.firstIndex(where: { $0.id == .install }) { steps[i] = installed }
    }

    /// Copies the game files the device is missing or has old copies of (GameFiles), or without `copy` just
    /// what the client needs to start and stream the rest. A copy can take hours,
    /// and Battle.net, still running, can replace files meanwhile: an index file the plan named was deleted
    /// an hour into a 112 GB copy, after a newer one replaced it. So a file gone from the Mac is skipped,
    /// and the files are compared again after the pass and the new differences copied (`pass`, up to 3),
    /// so the device ends with what the Mac has now, and that pass's plan sends the deletions.
    private func syncGameFiles(_ flavors: [Flavor], copy asked: Bool, pass: Int = 1,
                               confirmed: GameFiles.Transfer.ConfirmedLedger = .init(),
                               priorDuration: TimeInterval = 0,
                               forceCopy: Set<String> = [],
                               packAll: Bool = false) async throws {
        set(.files, .active, title: "Checking game files…")
        // A copy reads the install throughout; a drive that doesn't answer now is said now, not left to hang.
        if asked && pass == 1 { _ = try await readInstall(for: .files, fix: copyFix) }
        // The copy's progress says when the cable holds it back (showCopy): read the link as it starts.
        refreshUSBLink()
        if pass == 1 { try await stopClient() }
        // Planned before any wait for Battle.net, which most Plays don't need: only a plan that goes by the
        // Mac's Data/ has to have it untouched for quietPeriod, one that finishes a stopped copy though copying is off
        // too. So does one that failed, maybe on a half-written install, but only with copying on: with it off a Play
        // has nothing to do with the install unless there's a copy to finish, and says what failed.
        // Asked after the plan, so a write while it was made counts too. What the wait lets finish changes the
        // plan, so it's made again, and looked at the same way.
        func makePlan() async throws -> Result<GameFiles.Plan, Error> {
            let planned = try await planGameFiles(flavors, copy: asked, forceCopy: forceCopy, packAll: packAll)
            guard (try? planned.get())?.listWaits == true else { return planned }
            // Slashplayed, opened on the device now or once some files are there, would delete what an earlier sync
            // listed, though this one may need it or have just sent it. Then again, for what it did delete.
            do {
                try await GameFiles.sendDeletions((try? planned.get())?.replaced ?? [], to: device)
            } catch let e as CancellationError {
                throw e
            } catch {
                throw fail(.files, error)
            }
            pendingFree = 0
            listed = nil
            return try await planGameFiles(flavors, copy: asked, forceCopy: forceCopy, packAll: packAll)
        }
        var planned = try await makePlan()
        // One that found the store changing is always made again, even if it's just gone quiet.
        while planned.isStillChanging || ((try? planned.get())?.usesMacData ?? asked) && GameFiles.recentWrite() != nil {
            while let write = GameFiles.recentWrite() {
                set(.files, .active, title: "Waiting for Battle.net to finish updating…",
                    detail: "\(write.path) changed \(Int(-write.date.timeIntervalSinceNow)) s ago. Game files are copied once the install has been untouched for \(Int(GameFiles.quietPeriod / 60)) minutes.")
                try await Task.sleep(for: GameFiles.quietPoll)
            }
            // Minutes on, a client may run again.
            listed = nil
            try await stopClient()
            planned = try await makePlan()
        }
        let plan: GameFiles.Plan
        do {
            plan = try planned.get()
        } catch {
            throw fail(.files, error)
        }
        let copies = plan.copies
        // A copy finishing the one before it copies, whatever the device's setting (GameFiles.copyMarker).
        let copy = asked || plan.finishing
        // Confirmed user-facing files carried across replan passes and through finalization so a drop
        // during markDone or sendDeletions never loses earlier passes' progress.
        var finalized = confirmed
        // After the copies, so the indexes that replace the deleted ones are on the device, and before `done`: a stop
        // in between can't leave a store that's said to be done with an older list. `notCopied`: nothing goes, so
        // only what the store that's there can do without (Plan.freeable).
        func sendDeletions(notCopied: Bool = false) async throws {
            let (indexes, indexBytes) = notCopied ? ([], 0) : (plan.staleIndexes, plan.staleIndexBytes)
            let (archives, archiveBytes) = notCopied ? (plan.freeable, plan.freeableBytes) : (plan.unusedArchives, plan.unusedArchiveBytes)
            do {
                // Always (GameFiles.sendDeletions). The plan's listing is still good for the login files after it.
                let named = indexes + archives
                try await GameFiles.sendDeletions(named + (notCopied ? plan.replaced.filter { !named.contains($0) } : []), to: device)
            } catch let e as CancellationError {
                throw e
            } catch {
                let message = GameFiles.Transfer.finalizationFailureMessage(
                    underlying: error, prefix: "Sending the list of old files to delete failed",
                    completedFiles: finalized.count, completedBytes: finalized.bytes)
                throw fail(.files, error, detail: message, progress: finalized.isEmpty ? nil : 1.0)
            }
            if !indexes.isEmpty {
                appendLog("[companion] \(SetupStatus.count(indexes.count, "old index file")) (\(Self.bytes(indexBytes))) \(indexes.count == 1 ? "is" : "are") deleted when Slashplayed next opens there")
            }
            if !archives.isEmpty {
                appendLog("[companion] \(SetupStatus.count(archives.count, "archive")) no ticked game uses (\(Self.bytes(archiveBytes))) \(archives.count == 1 ? "is" : "are") deleted when Slashplayed next opens there: \(archives.map { $0.split(separator: "/").last! }.joined(separator: " "))")
            }
            pendingFree = indexBytes + archiveBytes
        }
        if plan.keptArchives {
            appendLog("[companion] \(device.missingFlavors.map(\.name).joined(separator: ", ")) isn't installed on this Mac, so no unused archives are deleted")
        }
        let deleting = [
            plan.staleIndexes.isEmpty ? nil
                : "\(SetupStatus.count(plan.staleIndexes.count, "old index file")) (\(Self.bytes(plan.staleIndexBytes))) \(plan.staleIndexes.count == 1 ? "is" : "are") removed when Slashplayed next opens there.",
            plan.unusedArchives.isEmpty ? nil
                : "\(Self.bytes(plan.unusedArchiveBytes)) of game data no ticked game uses (\(SetupStatus.count(plan.unusedArchives.count, "archive"))) is freed when Slashplayed next opens there.",
        ].compactMap { $0 }.joined(separator: "\n")
        // Why a copy left the store as it was: the device's client keeps it up to date itself.
        let names = { (products: [String]) in
            products.map { p in Flavor.allCases.first { $0.product == p }?.name ?? p }.joined(separator: " and ")
        }
        let kept: String? = switch plan.storeKept {
        case .newerOnDevice(let products)?:
            "The \(device.noun) has a newer build of \(names(products)) than Slashplayed built, so its game data was left as it is; the game updates it itself."
        case .macDiffers(let products)?:
            "This Mac's \(names(products)) isn't the build Blizzard has out now (let Battle.net update it to copy its files), so the \(device.noun)'s game data was left as it is; the game fetches what it needs itself."
        case .macUnplayed(let products)?:
            GameFiles.unplayedLine(products.map { p in Flavor.allCases.first { $0.product == p }?.name ?? p }, device: device.noun)
        case .deviceWrote(let n)?:
            "The game on the \(device.noun) has added data of its own since the last copy (\(SetupStatus.count(n, "index file")) newer than this Mac's), so its game data was left as it is rather than mixed with this Mac's."
        case nil: nil
        }
        storeKeptBecause = kept
        if let kept { appendLog("[companion] \(kept)") }
        let day = ISO8601DateFormatter()
        for u in plan.unplayed {
            let game = Flavor.allCases.first { $0.product == u.product }?.name ?? u.product
            appendLog("[companion] \(game) on this Mac: its build arrived \(day.string(from: u.patched)); last run \(u.lastRun.map(day.string) ?? "never")")
        }
        let stopped = "The last copy of game files to the \(device.noun) stopped before it finished"
        if plan.unfinished {
            let why = kept ?? "There's no game install on this Mac to finish it from: choose it in Settings > Game Install, then press Play again."
            appendLog("[companion] \(stopped), and it can't be finished now: \(why)")
            throw StepFailure(.files, "\(stopped), so its game data is incomplete and no game can start. \(why)")
        }
        let finishing = plan.finishing
            ? "\(stopped), so it's finished now (for the games ticked for it), though copying is off for the \(device.noun)." : nil
        if let finishing { appendLog("[companion] \(finishing)") }
        let streaming = copy ? nil : "The game fetches the rest of its data from Blizzard on the \(device.noun) as it needs it."
        let notes = [finishing, kept ?? streaming, deleting.isEmpty ? nil : deleting].compactMap { $0 }.joined(separator: "\n")
        let deletingDetail = notes.isEmpty ? nil : notes
        if !packAll, unusedStoreBytes > 0, plan.storeKept == nil, try await !hasSpace(for: plan) {
            // They take room this device doesn't have: the same games with everything packed again, as every
            // rebuild was before any archives were kept, and the space checked for that.
            appendLog("[companion] the \(device.noun) has no room for the \(Self.bytes(unusedStoreBytes)) of unused blocks in the \(device.getsWholeStore ? "kept game files, so they're this Mac's as they are" : "compacted store, so it's packed again")")
            return try await syncGameFiles(flavors, copy: asked, pass: pass, confirmed: confirmed,
                                           priorDuration: priorDuration, forceCopy: forceCopy, packAll: true)
        }
        try await checkSpace(plan) { try await sendDeletions(notCopied: true) }
        let journalStore = GameFiles.CopyJournal.Store(udid: device.udid)
        func replanForBattleNet(_ diff: GameFiles.Transfer.SnapshotDiff, duration: TimeInterval) async throws {
            let stale = diff.all
            appendLog("[companion] \(SetupStatus.count(stale.count, "file")) changed, added, or went from the Mac during the copy (Battle.net updated them): \(stale.map { $0.split(separator: "/").last! }.joined(separator: " "))")
            finalized.invalidate(diff.gone + diff.changed)
            guard pass < 3 else {
                let base = Self.stillChanging
                let note = GameFiles.Transfer.completedSummaryNote(completedFiles: finalized.count, completedBytes: finalized.bytes)
                throw StepFailure(.files, note.map { "\(base) \($0)" } ?? base)
            }
            // The next pass's plan has the replacements, and the deletions for what this one copied.
            try await syncGameFiles(flavors, copy: asked, pass: pass + 1,
                                    confirmed: finalized, priorDuration: duration,
                                    forceCopy: Set(diff.changed))
        }
        // Once every copy succeeded: a copy cut short before this is finished at the next sync.
        // Everything went again because the device's files can't be trusted to be what they look like, so `done` waits
        // for the device to show each as it was sent. One that isn't goes again at the next Play.
        func checkReplaced() async throws {
            var journal = journalStore.load(), wrong: [String] = []
            // A listing can leave files out: asked twice before one counts as missing.
            for _ in 0..<2 {
                let there = try await GameFiles.gameDocuments(on: device)
                wrong = GameFiles.notReplaced(plan.wanted, journal, onDevice: there.reduce(into: Device.Files()) { $0["Documents/" + $1.key] = $1.value })
                if wrong.isEmpty { return }
            }
            let before = !journal.notShown.isDisjoint(with: wrong)
            journal.invalidate(wrong)
            // Each goes after an empty one next time, so that its size alone settles it.
            journal.emptied.subtract(wrong)
            journal.notShown.formUnion(wrong)
            journalStore.save(journal)
            appendLog("[companion] not on the \(device.noun) as sent: \(wrong.prefix(5).joined(separator: " "))\(wrong.count > 5 ? ", and \(wrong.count - 5) more" : "")")
            throw StepFailure(.files, "\(SetupStatus.count(wrong.count, "file")) didn't arrive on the \(device.noun) as \(wrong.count == 1 ? "it was" : "they were") sent. Press Play: it copies \(wrong.count == 1 ? "it" : "them") again and finishes.\(before ? " " + Self.startFromNothing(device.noun) : "")", title: "Couldn't copy everything again")
        }
        // Revalidates the store snapshot off the main actor before EVERY attempt (including retries
        // after drop backoff) so a Battle.net change during backoff replans instead of writing `done`.
        func markDone(extraCopied: [GameFiles.Transfer.WatchedSource]) async throws -> GameFiles.Transfer.SnapshotDiff? {
            if plan.again {
                try await checkReplaced()
                // On this Mac before the list goes, so whatever happens next, no later sync takes the old indexes for
                // the game's new ones.
                var journal = journalStore.load()
                journal.leftovers = plan.leftovers
                journalStore.save(journal)
            }
            // Always, whatever is copied: it replaces the last one.
            try await sendDeletions()
            guard let done = plan.markDone else { return nil }
            let markDevice = device
            listed = nil
            do {
                try await GameFiles.Transfer.writeDoneMarker(done, snapshot: plan.storeSnapshot,
                                                             extraCopied: extraCopied,
                                                             journal: journalStore) { marker, beforeAttempt in
                    try await markDevice.copy(marker.source, to: marker.destination, beforeAttempt: beforeAttempt)
                }
                return nil
            } catch let stale as GameFiles.Transfer.StaleSnapshot {
                return stale.diff
            } catch let e as CancellationError {
                throw e
            } catch {
                let message = GameFiles.Transfer.finalizationFailureMessage(
                    underlying: error, prefix: "Marking the copy of game files finished failed",
                    completedFiles: finalized.count, completedBytes: finalized.bytes)
                throw fail(.files, error, detail: message, progress: finalized.isEmpty ? nil : 1.0)
            }
        }
        /// The device has all of the store now, copied or there already: what its game says about it is about this one.
        func noteStore() {
            guard copy || plan.finishing, !plan.unfinished, plan.storeKept == nil else { return }
            BuiltOnStore(udid: device.udid).sent(builtOn: storeIsBuiltOn)
        }
        guard !copies.isEmpty else {
            if let stale = try await markDone(extraCopied: []) {
                return try await replanForBattleNet(stale, duration: priorDuration)
            }
            // Clear any leftover journal only when a store sync is confirmed up to date (never when
            // copying was skipped or the store was kept while an earlier copy may still be unfinished).
            if copy && !plan.unfinished && plan.storeKept == nil {
                journalStore.clear()
            }
            noteStore()
            if !finalized.isEmpty {
                let rate = priorDuration > 0 ? Double(finalized.bytes) / priorDuration : 0
                set(.files, .done, title: copy ? "Copied \(Self.bytes(finalized.bytes)) of game files" : "Sent the game's build files (\(Self.bytes(finalized.bytes)))",
                    detail: "\(SetupStatus.count(finalized.count, "file")) in \(Self.duration(priorDuration)) (\(Self.bytes(Int64(rate)))/s)" +
                        (deletingDetail.map { "\n" + $0 } ?? ""))
                await refreshFreeSpace()
            } else {
                set(.files, .done, title: copy ? "Game files are up to date" : "The game's build files are up to date", detail: deletingDetail)
            }
            return
        }
        listed = nil
        let userCopies = copies.filter { $0.destination != GameFiles.copyMarker }
        // Any destination scheduled in this pass supersedes earlier-pass confirmation until this copy succeeds.
        finalized.invalidate(userCopies.map(\.destination))
        let total = userCopies.reduce(Int64(0)) { $0 + $1.size }
        appendLog("[companion] copying \(SetupStatus.count(userCopies.count, "file")), \(Self.bytes(total))")
        // Why the store's files go (sizes and dates only), so a large copy can be told apart from a re-send.
        for line in GameFiles.storeSummary(copies) { appendLog("[companion] \(line)") }
        let copying = copy
        let transferDevice = device
        let destinations = Set(copies.map(\.destination)), emptied = Locked<Set<String>>([])
        if plan.again {
            var journal = journalStore.load()
            // With the marker among the copies, the device's said nothing was under way. Only asked at the request's first.
            if journal.untouched == nil { journal.untouched = destinations.contains(GameFiles.copyMarker) }
            journal.emptied.subtract(destinations)
            journalStore.save(journal)
        }
        // Progress within a file is estimated at the rate so far (until there's enough to go on, 27 MB/s
        // over Wi-Fi, 34 MB/s over USB).
        let initialRate: Double = (transferDevice.kind == .headset || usbLinks[transferDevice.udid] == nil) ? 27e6 : 34e6
        let result: GameFiles.Transfer.Result
        do {
            isCopyingFiles = true
            transferGeneration += 1
            lastProgressSequence = 0
            let gen = transferGeneration
            lastCopyUSBRefresh = Date()
            defer {
                isCopyingFiles = false
                // Once `run` is done with the journal, however it ended.
                if !emptied.value.isEmpty {
                    var journal = journalStore.load()
                    journal.emptied.formUnion(emptied.value)
                    journalStore.save(journal)
                }
            }
            let epoch = usbLinkEpoch
            result = try await GameFiles.Transfer.run(
                copies,
                storeSnapshot: plan.storeSnapshot,
                journal: journalStore,
                initialRate: initialRate,
                rateEpoch: { epoch.value },
                onProgress: { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.isCopyingFiles, gen == self.transferGeneration,
                              progress.sequence > self.lastProgressSequence else { return }
                        self.lastProgressSequence = progress.sequence
                        // The cable line follows the link during a copy too (plugged in, another cable): every 5 s.
                        if Date().timeIntervalSince(self.lastCopyUSBRefresh) >= 5 {
                            self.lastCopyUSBRefresh = Date()
                            self.refreshUSBLink()
                        }
                        let linkRate: Double = (transferDevice.kind == .headset || self.usbLinks[transferDevice.udid] == nil) ? 27e6 : 34e6
                        let currentEpoch = self.usbLinkEpoch.value
                        if let measured = progress.measuredRate, progress.rateEpoch == currentEpoch {
                            self.copyRates[transferDevice.udid] = measured
                            self.showCopy(copying: copying, progress: progress, rate: measured)
                        } else {
                            self.showCopy(copying: copying, progress: progress, rate: linkRate)
                        }
                    }
                },
                indexes: GameFiles.indexFolder(plan.presentIndexes, on: transferDevice),
                copyFile: { file, onDrop, onCommandStart in
                    try await GameFiles.send(file, sizeThere: !plan.again ? nil : {
                        let folder = (file.destination as NSString).deletingLastPathComponent
                        if let there = try await transferDevice.files(in: folder, recursive: false)[(file.destination as NSString).lastPathComponent] {
                            return there.size
                        }
                        // As the plan was listed, which is known to show the store's files.
                        return try await GameFiles.gameDocuments(on: transferDevice)[String(file.destination.dropFirst("Documents/".count))]?.size
                    }, onEmptied: { emptied.withLock { _ = $0.insert(file.destination) } }) {
                        try await transferDevice.copy($0, to: file.destination, onDrop: onDrop, onCommandStart: onCommandStart)
                    }
                })
        } catch let e as CancellationError {
            throw e
        } catch let failure as GameFiles.Transfer.PartialFailure {
            let combined = GameFiles.Transfer.combine(failure, prior: confirmed, planned: copies)
            if combined.underlying is Device.AppMissing { setAppMissing(true, on: transferDevice) }
            if combined.hasRealProgress {
                appendLog("[companion] copy stopped on \(combined.destination) after \(combined.completedFiles) of \(SetupStatus.count(combined.totalFiles, "file")) (\(Self.bytes(combined.completedBytes)) of \(Self.bytes(combined.totalBytes))): \(combined.underlying.localizedDescription)")
            }
            if combined.underlying is GameFiles.NotEmptied, plan.again {
                var why = GameFiles.Transfer.failureMessage(combined)
                if let done = plan.markDone, journalStore.load().canCallOff(combined.underlying) {
                    // The store there is still the old one, whole: its games start again, and no later Play stops here.
                    do {
                        try await transferDevice.copy(done.source, to: done.destination)
                    } catch let e as CancellationError {
                        throw e
                    } catch {
                        throw fail(.files, error)
                    }
                    journalStore.save(GameFiles.CopyJournal(leftovers: journalStore.load().leftovers))
                    appendLog("[companion] called off: the \(device.noun) keeps files that are replaced, and its game data is as it was")
                    why = "The \(device.noun) kept a file that was to be replaced, so its game data was left as it was, and its games start as before."
                }
                throw StepFailure(.files, why + " " + Self.startFromNothing(device.noun), title: "Couldn't copy everything again")
            }
            throw StepFailure(.files, GameFiles.Transfer.failureMessage(combined),
                              title: GameFiles.Transfer.failureTitle(combined), progress: combined.confirmedFraction,
                              isConnectionDrop: (combined.underlying as? Signing.Problem)?.isConnectionDrop == true)
        }
        finalized.merge(result.confirmed)
        let totalDuration = priorDuration + result.copyDuration
        if !result.needsReplan.isEmpty {
            let diff = GameFiles.Transfer.SnapshotDiff(gone: result.gone, changed: result.changed, added: result.added)
            return try await replanForBattleNet(diff, duration: totalDuration)
        }
        if let stale = try await markDone(extraCopied: result.copiedWatched) {
            return try await replanForBattleNet(stale, duration: totalDuration)
        }
        if copy && !plan.unfinished && plan.storeKept == nil {
            journalStore.clear()
        }
        noteStore()
        let rate = totalDuration > 0 ? Double(finalized.bytes) / totalDuration : 0
        set(.files, .done, title: copy ? "Copied \(Self.bytes(finalized.bytes)) of game files" : "Sent the game's build files (\(Self.bytes(finalized.bytes)))",
            detail: "\(SetupStatus.count(finalized.count, "file")) in \(Self.duration(totalDuration)) (\(Self.bytes(Int64(rate)))/s)" +
                (deletingDetail.map { "\n" + $0 } ?? ""))
        await refreshFreeSpace()
    }

    /// The way out when a device won't have its files replaced: an app with nothing in it, which the next Play fills.
    private static func startFromNothing(_ noun: String) -> String {
        "If the copy can't finish, or a game there still can't read its data, delete Slashplayed from the \(noun), then press Play with Copy Game Files on: everything is copied to a new, empty app. That deletes its game settings, addons, and sign-ins there too."
    }

    private static let stillChanging = "Battle.net kept changing the game files during the copy. Wait for it to finish updating, then press Play again."

    /// Left free on a device whatever is copied, for what changed since its free space was read.
    private static let deviceFreeMargin: Int64 = 2_000_000_000

    /// Whether the plan's copies fit on the device, as checkSpace counts it (yes when its free space isn't known).
    private func hasSpace(for plan: GameFiles.Plan) async throws -> Bool {
        guard plan.copyGrowth > 0, let free = await device.freeSpaceNow() else { return true }
        try Task.checkCancellation()
        return plan.copyGrowth <= free.bytes - Self.deviceFreeMargin
    }

    /// Stops a client running on the device, before the files step writes what it reads.
    private func stopClient() async throws {
        guard let pid = try? await device.clientPID() else { return }
        set(.files, .active, title: "Stopping the client running on the \(device.noun)…")
        await device.kill(pid: pid)
        try await Task.sleep(for: Device.stopWait)
    }

    /// The files step's plan (GameFiles.plan), or why it couldn't be made. Throws only what ends the step
    /// whatever Battle.net is doing: a cancel, or an install that doesn't answer.
    private func planGameFiles(_ flavors: [Flavor], copy asked: Bool, forceCopy: Set<String>,
                               packAll: Bool) async throws -> Result<GameFiles.Plan, Error> {
        set(.files, .active, title: "Checking game files…",
            detail: asked ? "Comparing the \(device.noun)'s files with the Mac's." : "Getting the game's build files from Blizzard.")
        do {
            // The rows and configs of the builds the device's clients are (onDevice), for the games whose
            // client is Blizzard's current build (the check's, the one copyGameClients copies); any other
            // game's row on the device is left as it is, so its client and its game data's build agree.
            var builds: [GameFiles.Build] = [], clients: [String: String] = [:]
            // A game whose client on the device is newer keeps its own (aheadProducts).
            for f in device.flavors {
                guard let client = onDevice[f] else { continue }
                clients[f.product] = client.buildKey
                if let version = latest[f], client.isBuild(version), !aheadProducts.contains(f.product) {
                    builds.append(try await GameFiles.build(f, version: version))
                }
            }
            // Prepare a compacted single-flavor CASC store when copying a subset of the Mac's shared
            // install saves at least 4 GB (for example Forever ~51 GB instead of ~147 GB shared with Retail).
            // Skip compaction if the Mac's build doesn't match or hasn't run since its last patch (plan will keep the store).
            var compactedDataDir: URL?
            var compactionNoSpace: (error: GameStoreCompactor.NoMacSpace, compactedBytes: Int64, gameNames: String)?
            unusedStoreBytes = 0
            storeIsBuiltOn = false
            // Everything goes again: from a store packed since that was asked for, one a stopped copy is finished from too.
            // The same for a device whose game couldn't read one built on another.
            let packedSince = [GameFiles.CopyJournal.Store(udid: device.udid).load().again, BuiltOnStore(udid: device.udid).wholeSince].compactMap { $0 }.max()
            var copies = asked
            if !asked, packedSince != nil {
                let marker = try await listLibrary(recursive: false)[(GameFiles.copyMarker as NSString).lastPathComponent]
                copies = GameFiles.copyUnfinished(markerSize: marker?.size)
            }
            let chosenInstalled = device.installedFlavors
            let products = chosenInstalled.map(\.product)
            let root = Flavor.installRoot
            /// Whether the plan will send the Mac's store.
            func storeGoes() -> Bool {
                let macRows = (try? GameStore.installTable(root).byProduct) ?? [:]
                let differs = products.filter { p in macRows[p]?["Build Key"] != clients[p] }
                let unplayed = GameFiles.unplayedSincePatch(root: root, rows: macRows,
                                                            games: chosenInstalled.map { ($0.product, $0.folder) })
                return differs.isEmpty && unplayed.isEmpty && aheadProducts.isEmpty
            }
            if copies && device.getsWholeStore {
                if storeGoes() {
                    switch try await wholeStore(root: root, startOver: packAll, packedSince: packedSince) {
                    case .success(let dir): compactedDataDir = dir
                    case .failure(let e): return .failure(e)
                    }
                }
            } else if device.compactsGameFiles && device.holdsDataSubset && !chosenInstalled.isEmpty {
                if copies {
                    if storeGoes() {
                        let analysis = try await Task.detached {
                            try GameStoreCompactor.analyze(root: root, products: products)
                        }.value
                        if analysis.savingsBytes >= GameStoreCompactor.defaultMinSavingsBytes {
                            let gameNames = chosenInstalled.map(\.name).joined(separator: " + ")
                            let noun = device.noun
                            // Building one reads the store for minutes, all for nothing while Battle.net still writes
                            // to it: the caller waits for that first. One that's built already is used at once.
                            if GameFiles.recentWrite() != nil,
                               await Task.detached(operation: { GameStoreCompactor.cached(root: root, products: products, packedSince: packedSince) }).value == nil {
                                return .failure(GameStoreCompactor.StillChanging())
                            }
                            do {
                                let compacted = try await Task.detached {
                                    try GameStoreCompactor.prepare(root: root, products: products, packAll: packAll, packedSince: packedSince) { progress in
                                        Task { @MainActor in
                                            let detail = "\(Self.bytes(progress.bytesWritten)) of \(Self.bytes(progress.totalBytes)) — repacking only \(gameNames) so nothing has to stream on the \(noun)"
                                            self.set(.files, .active, title: "Compacting \(gameNames) game files…",
                                                     detail: detail, progress: progress.fractionCompleted)
                                        }
                                    }
                                }.value
                                compactedDataDir = compacted.dataDir
                                unusedStoreBytes = compacted.unusedBytes
                                storeIsBuiltOn = compacted.builtOn
                                appendLog("[companion] \(compacted.fromCache ? "reused cached" : "built") compacted store for \(gameNames): \(SetupStatus.count(compacted.archiveCount, "archive"))\(compacted.keptArchives > 0 ? " (\(compacted.keptArchives) kept from the last one)" : ""), \(Self.bytes(compacted.totalBytes)) (saved \(Self.bytes(analysis.savingsBytes)))")
                                if compacted.damagedBlocks > 0 {
                                    appendLog("[companion] \(SetupStatus.count(compacted.damagedBlocks, "block")) of it didn't match \(compacted.damagedBlocks == 1 ? "its" : "their") checksum on this Mac, and went as \(compacted.damagedBlocks == 1 ? "it is" : "they are"): Battle.net's Scan and Repair fixes that")
                                }
                            } catch let e as CancellationError {
                                throw e
                            } catch let e as GameStoreCompactor.StillChanging {
                                // The Mac's own archives, still being written, would fare no better.
                                return .failure(e)
                            } catch let e as GameStoreCompactor.NoMacSpace {
                                // Decide after planning what the uncompacted archives would actually copy.
                                compactionNoSpace = (e, analysis.compactedBytes, gameNames)
                            } catch {
                                appendLog("[companion] compaction skipped (\(error.localizedDescription)); falling back to uncompacted Mac archives")
                            }
                        }
                    }
                } else if let cached = await Task.detached(operation: { GameStoreCompactor.cached(root: root, products: products) }).value {
                    // Resuming an unfinished copy on a device whose toggle was turned off: reuse the existing compacted cache.
                    compactedDataDir = cached.dataDir
                    storeIsBuiltOn = cached.builtOn
                }
            }
            set(.files, .active, title: "Checking game files…",
                detail: asked ? "Comparing the \(device.noun)'s files with the Mac's." : "Getting the game's build files from Blizzard.")
            // Asked only when the device's last copy stopped and copying is off: finishing it needs the install.
            let finishFix = "The last copy of game files to the \(device.noun) stopped before it finished, and finishing it reads the install. Press Play again once the drive answers."
            // Listed by the plan itself, whatever an earlier step saw: what's sent goes by this alone.
            let plan = try await GameFiles.plan(flavors, on: device, listLibrary: {
                let library = try await self.listLibrary(recursive: false)
                self.listed = library
                return library
            }, copy: asked, builds: builds,
                                                clients: clients, ahead: aheadProducts, forceCopy: forceCopy,
                                                compactedDataDir: compactedDataDir,
                                                macInstall: { try await self.readInstall(for: .files, fix: finishFix).hasBuildInfo })
            if let noSpace = compactionNoSpace {
                let rawStoreBytes = plan.copies.reduce(Int64(0)) { $0 + (GameFiles.isStore($1) ? $1.size : 0) }
                if rawStoreBytes > noSpace.compactedBytes + GameStoreCompactor.defaultMinSavingsBytes {
                    let resuming = plan.markDone != nil && !plan.copies.contains { $0.destination == GameFiles.copyMarker }
                    appendLog("[companion] stopped before copying: \(noSpace.error.localizedDescription); uncompacted store would copy \(Self.bytes(rawStoreBytes)) instead of \(Self.bytes(noSpace.compactedBytes))")
                    throw StepFailure(.files, Self.noMacSpace(noSpace.error, games: noSpace.gameNames, rawBytes: rawStoreBytes,
                                                              packedBytes: noSpace.compactedBytes, device: device.noun, resuming: resuming),
                                      title: "Not enough free space on this Mac")
                }
                appendLog("[companion] compaction skipped (\(noSpace.error.localizedDescription)); falling back to uncompacted Mac archives (\(Self.bytes(rawStoreBytes)) to copy)")
            }
            return .success(plan)
        } catch let e as CancellationError {
            throw e
        } catch let e as StepFailure {
            throw e
        } catch {
            return .failure(error)
        }
    }

    /// The Mac's whole store as it's sent to a device with all of its games (GameStoreCompactor.prepareWhole): its folder,
    /// or nil when the Mac's own files are to go. Fails only when Battle.net is still writing the store.
    private func wholeStore(root: URL, startOver: Bool, packedSince: Date?) async throws -> Result<URL?, Error> {
        if GameFiles.recentWrite() != nil, !GameStoreCompactor.hasWhole(root: root, packedSince: packedSince) {
            // Nothing is built from a store still being written: the caller waits, then asks again. Without a set
            // yet, the Mac's own files say whether there's anything to wait for.
            return GameStoreCompactor.hasAnyWhole ? .failure(GameStoreCompactor.StillChanging()) : .success(nil)
        }
        let work = Task.detached {
            try GameStoreCompactor.prepareWhole(root: root, startOver: startOver, packedSince: packedSince) { progress in
                guard progress.totalBytes > 0 else { return }
                Task { @MainActor in
                    self.set(.files, .active, title: "Preparing game files…",
                             detail: "\(Self.bytes(progress.bytesWritten)) of the \(Self.bytes(progress.totalBytes)) that changed since the last copy",
                             progress: progress.fractionCompleted)
                }
            }
        }
        do {
            let set = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            unusedStoreBytes = set.unusedBytes
            storeIsBuiltOn = set.builtOn
            if !set.fromCache {
                appendLog("[companion] kept this Mac's game files as they're sent: \(SetupStatus.count(set.archiveCount, "archive")), \(set.addedArchives) with what changed since they first were, \(Self.bytes(set.unusedBytes)) more than this Mac's")
            }
            return .success(set.dataDir)
        } catch let e as CancellationError {
            throw e
        } catch let e as GameStoreCompactor.StillChanging {
            return .failure(e)
        } catch {
            appendLog("[companion] sending this Mac's game files as they are: \(error.localizedDescription)")
            return .success(nil)
        }
    }

    /// Deletes the kept whole store once no device is sent it (a game unticked, copying off, the game or the last
    /// device gone), or when this Mac is short of space, which Battle.net may need before the next Play.
    func dropWholeStore() {
        guard !isBusy, GameStoreCompactor.hasAnyWhole, GameInstall.known != nil else { return }
        // While Battle.net updates a game, it may look as if it isn't installed.
        let isUsed = devices.contains(where: \.getsWholeStore) || GameFiles.recentWrite() != nil
        if let why = GameStoreCompactor.dropWhole(isUsed: isUsed) {
            appendLog("[companion] deleted the kept game files: \(why)")
        }
    }

    /// Stops a sync whose copies need more than the device has free (Device.freeSpaceNow; for the headset,
    /// when the client last started; less a margin, for what's changed since), rather than fill the device partway through.
    /// Of the deletions only what the store that's there can do without is sent (Plan.freeable), mostly nothing: the
    /// launcher acts on the list though nothing was copied. They all used to be, so a patch that didn't fit had the
    /// device's only indexes deleted.
    private func checkSpace(_ plan: GameFiles.Plan, send sendDeletions: () async throws -> Void) async throws {
        let growth = plan.copyGrowth
        guard growth > 0 else { return }
        set(.files, .active, title: "Checking space on the \(device.noun)…")
        guard let free = await device.freeSpaceNow() else {
            appendLog("[companion] the \(device.noun)'s free space isn't known yet (the client writes it when it starts); copying \(Self.bytes(growth)) unchecked")
            return
        }
        freeSpaces[device.udid] = free
        guard growth > free.bytes - Self.deviceFreeMargin else { return }
        try await sendDeletions()
        throw StepFailure(.files, Self.noRoom(plan, for: device, growth: growth, free: free.text))
    }

    /// What to do about a copy that doesn't fit, only what frees the room: a game's files go once a Play without it
    /// went through, or at once when that's safe (Plan.freeable), and in both cases when Slashplayed is next opened.
    static func noRoom(_ plan: GameFiles.Plan, for device: Device, growth: Int64, free: String) -> String {
        let noun = device.noun, games = device.flavors
        // With every game ticked, what's unused there is what the kept whole store added (GameStoreCompactor.prepareWhole).
        let unticked = device.holdsDataSubset
        let needs = "\(games.map(\.name).joined(separator: " + ")) needs \(bytes(growth)) more on the \(device.name), but it has \(free). "
        if !plan.freeable.isEmpty {
            return needs + "The \(bytes(plan.freeableBytes)) of \(unticked ? "games you unticked" : "old game data there") is freed when Slashplayed next opens there: open it on the \(noun), then press Play here again. If it still doesn't fit, free space on the \(noun)."
        }
        let kept = plan.unusedArchives.isEmpty ? ""
            : !unticked ? " The \(bytes(plan.unusedArchiveBytes)) of old game data there is freed only after this copy."
            // Which game is new can't be told: a game that was copied and never played looks the same.
            : games.count > 1 ? " To use the \(bytes(plan.unusedArchiveBytes)) of games you unticked: untick the game you just added too and press Play, which frees that as Slashplayed opens on the \(noun), then tick the game again."
            : " What games you unticked still take there is freed only after this copy."
        return needs + "Free space on the \(noun)" + (games.count > 1 ? ", or untick a game in Settings > Games." : ".") + kept
    }

    /// Packing a subset of the Mac's games couldn't fit on this Mac, and sending the Mac's uncompacted archives
    /// would copy clearly more than the packed store would have.
    static func noMacSpace(_ error: GameStoreCompactor.NoMacSpace, games: String, rawBytes: Int64, packedBytes: Int64,
                           device noun: String, resuming: Bool) -> String {
        let sizes = "Packing \(games) needs \(bytes(error.need)) free on this Mac, but it has \(bytes(error.have))."
        if resuming {
            return "The last copy of game files to the \(noun) stopped before it finished. \(sizes) "
                + "Without packing, finishing it would copy \(bytes(rawBytes)) instead of \(bytes(packedBytes)). "
                + "Free space on this Mac and press Play again, or turn off Compact Shared Game Files in Settings > Games to copy it all anyway."
        }
        return "\(sizes) Without packing, copying the full game files would send \(bytes(rawBytes)) instead of \(bytes(packedBytes)). "
            + "Free space on this Mac and press Play again, turn off Copy Game Files from This Mac in Settings > Games so the game downloads its own data, or turn off Compact Shared Game Files to copy it all anyway."
    }

    /// With copying off, the files are each game's build files, not game data: the title says
    /// so, as the step's done title does ("Copying game files" read as copying on, the rc6 run).
    /// A copy of game files held back by a USB 2 cable says so under its progress (USBLink.slowCable),
    /// unless the main window already says so by the device's status (slowCable: copying is on), so the
    /// line shows once (the rc10 run). That leaves File > Copy Game Files with copying off.
    private func showCopy(copying: Bool, progress: GameFiles.Transfer.Progress, rate: Double) {
        let slow = !slowCable && USBLink.slowCable(usbLinks[device.udid], kind: device.kind, model: models[device.udid],
                                                   copying: copying, copyRate: copyRates[device.udid])
        let detail = GameFiles.Transfer.progressDetail(progress, rate: rate, slowCableLine: slow ? USBLink.slowCableLine : nil)
        set(.files, .active, title: copying ? "Copying game files to the \(device.noun)…" : "Sending the game's build files to the \(device.noun)…",
            detail: detail, progress: progress.fractionCompleted)
    }

    private static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        seconds < 90 ? "\(max(Int(seconds), 1)) s" : "\(Int((seconds / 60).rounded())) min"
    }

    /// waitForDevice, unless start found the device. Only before installBuild, whose first question tells whether
    /// it's still there, however long a build took since.
    private func findDevice() async throws {
        guard foundAtStart else { return try await waitForDevice() }
        UserDefaults.standard.set(device.udid, forKey: Self.lastDeviceKey)
        set(.device, .done, title: "\(device.name) connected")
    }

    private func waitForDevice() async throws {
        foundAtStart = false
        try await waitForDevice(device, setDone: true, useDeviceName: false)
    }

    private func waitForDevice(_ targetDevice: Device, setDone: Bool = true, useDeviceName: Bool = false) async throws {
        let label = useDeviceName ? targetDevice.name : "the \(targetDevice.noun)"
        set(.device, .active, title: "Looking for \(label)…")
        while !(await targetDevice.isAvailable()) {
            if targetDevice.udid == device.udid { deviceAvailable = false }
            switch targetDevice.kind {
            case .headset:
                set(.device, .waitingOnUser, title: useDeviceName ? "Waiting for \(targetDevice.name)…" : "Waiting for headset…",
                    detail: "Wake the headset (put it on) and make sure it's on the same network as this Mac.")
            case .iPad, .iPhone:
                set(.device, .waitingOnUser, title: "Waiting for \(label)…",
                    detail: "Connect \(label) to this Mac with its USB cable.")
            }
            try await Task.sleep(for: .seconds(3))
        }
        if targetDevice.udid == device.udid {
            deviceAvailable = true
            UserDefaults.standard.set(targetDevice.udid, forKey: Self.lastDeviceKey)
        }
        if setDone {
            set(.device, .done, title: "\(targetDevice.name) connected")
        }
    }

    /// Picks the device for the next action (Device.choose): the one it was started for (start(on:)), else
    /// the Device menu's, else a reachable paired device that can run the client, the last one used if
    /// several are (else the last one used, or the first paired, to wait for).
    private func chooseDevice() async {
        let paired = await Device.paired()
        let teams = Signing.teams()
        if teams != self.teams { self.teams = teams }
        if let paired, paired.devices != devices {
            devices = paired.devices
            Device.cached = paired.devices
        }
        let available = paired?.reachable ?? []
        // Before choosing: Automatic passes over a model known not to run the client.
        if let paired { models.merge(paired.models) { $1 } }
        let chosen = Device.choose(from: devices, target: target, pin: devicePin,
                                   last: UserDefaults.standard.string(forKey: Self.lastDeviceKey),
                                   reachable: available, models: models)
        let wasAvailable = deviceAvailable, changed = chosen != device
        if changed || profileExpires == nil {
            profileExpires = ClientBuild.profile(chosen)?.expires
        }
        if changed {
            device = chosen
            canRetryLaunch = false
            games = device.flavors
            playGame = device.playGame
            copiesGameFiles = device.copiesGameFiles
        compactsGameFiles = device.compactsGameFiles
            updatedOnDevice = ClientBuild.aheadOnDevice(device)
            pendingFree = 0
            refreshGamesSize()
            if !isBusy { steps = Self.freshSteps(device) }
        }
        deviceAvailable = available.contains(device.udid)
        if deviceAvailable == true, changed || wasAvailable != true { await refreshFreeSpace() }
        refreshUSBLink()
    }

    /// Reads the device's USB link again (USBLink.now: an IOKit read, no devicectl), logging it when it
    /// changes: plugged in, unplugged, or another cable. Also refreshes a cross-device mirror's source
    /// device so plugging it into USB clears any persistent wireless drop hint immediately.
    private func refreshUSBLink() {
        if device.kind != .headset {
            let link = USBLink.now(udid: device.udid)
            if link != usbLinks[device.udid] {
                usbLinks[device.udid] = link
                copyRates[device.udid] = nil  // measured over the old link
                usbLinkEpoch.withLock { $0 += 1 }
                dropTracker.usbLinkChanged(link, for: device.udid)
                let usb3 = USBLink.supportsUSB3(kind: device.kind, model: models[device.udid])
                appendLog("[companion] the \(device.noun)'s USB link: " + (link.map { $0.text + (usb3 ? " (the \(device.noun) can do USB 3)" : "") } ?? "none"))
            }
        }
        if let src = syncSourceDevice, src.udid != device.udid, src.kind != .headset {
            let srcLink = USBLink.now(udid: src.udid)
            if srcLink != usbLinks[src.udid] {
                usbLinks[src.udid] = srcLink
                dropTracker.usbLinkChanged(srcLink, for: src.udid)
            }
        }
    }

    /// Tracks devicectl drops per device and updates the active step's detail while retrying a dropped
    /// file listing, app install, launch, or small copy (multi-file copies render retry status via showCopy).
    private func handleDrop(_ event: Device.DropEvent) {
        if event.udid == device.udid || event.udid == syncSourceDevice?.udid {
            refreshUSBLink()
        }
        let link: USBLink?
        if event.kind == .headset {
            link = nil
        } else if event.udid == device.udid || event.udid == syncSourceDevice?.udid {
            link = usbLinks[event.udid]
        } else {
            link = USBLink.now(udid: event.udid)
        }
        let previousHint = wirelessDropHint
        let state = dropTracker.record(event, usbLink: link)
        if !previousHint && wirelessDropHint {
            let hintDevice = wirelessDropHintDevice
            appendLog("[companion] repeated Wi-Fi drops on the \(hintDevice.noun) (\(dropTracker.state(for: hintDevice.udid).wirelessDrops)); suggesting a USB cable")
        }
        guard isBusy, event.udid == device.udid || activeSyncDeviceUDIDs.contains(event.udid) else { return }
        guard let i = steps.firstIndex(where: { $0.state == .active }) else {
            retryOverlay.clear()
            return
        }
        if steps[i].id == .files && isCopyingFiles { return }
        if case .set(let updated) = retryOverlay.sync(activeStep: steps[i].id, currentDetail: steps[i].detail,
                                                      activeRetryDetail: state.activeRetry?.retryDetail) {
            steps[i].detail = updated
        }
    }

    // MARK: Plumbing

    /// Reads the Mac's game install now (GameInstall.read, within its limit) for `step`, which needs it.
    /// One that doesn't answer fails the step saying so, with `fix`, and is logged: the read itself may
    /// stay stuck in the kernel, but Play doesn't wait on it.
    private func readInstall(for step: StepID, fix: String) async throws -> GameInstall.Snapshot {
        do {
            return try await GameInstall.read()
        } catch let e as GameInstall.NotResponding {
            appendLog("[companion] \(e.logLine)")
            throw StepFailure(step, "\(e.localizedDescription) \(fix)", title: "The game install isn't responding")
        }
    }

    /// What to do when copying can't read the install.
    private var copyFix: String {
        "Copying game files reads it. Press Play again once the drive answers, or turn off Copy Game Files from This Mac for the \(device.noun) (Settings > Games) to stream instead."
    }

    private struct StepFailure: Error {
        var step: StepID
        var message: String
        /// Instead of the step's failedTitle.
        var title: String?
        /// Confirmed progress (0...1) to keep visible on a partial transfer failure.
        var progress: Double?
        /// True when this failure already came from a connection-drop problem (which carries USB guidance).
        var isConnectionDrop: Bool
        init(_ step: StepID, _ message: String, title: String? = nil, progress: Double? = nil,
             isConnectionDrop: Bool = false) {
            self.step = step
            self.message = message
            self.title = title
            self.progress = progress
            self.isConnectionDrop = isConnectionDrop
        }
    }

    /// Maps a step's error to a StepFailure while preserving `Signing.Problem` titles and `Device.AppMissing` state.
    private func fail(_ step: StepID, _ error: Error, title: String? = nil, detail: String? = nil,
                      progress: Double? = nil) -> StepFailure {
        if let p = error as? Signing.Problem {
            return StepFailure(step, detail ?? p.message, title: p.title, progress: progress,
                               isConnectionDrop: p.isConnectionDrop)
        }
        if let m = error as? Device.AppMissing {
            setAppMissing(true, on: device)
            return StepFailure(step, m.localizedDescription, title: "Slashplayed isn't installed on the \(m.noun)")
        }
        return StepFailure(step, detail ?? error.localizedDescription, title: title, progress: progress)
    }

    private func run(_ body: @escaping () async throws -> Void) {
        isBusy = true
        task = Task {
            do {
                try await body()
            } catch is CancellationError {
                retryOverlay.clear()
                dropTracker.clearActiveRetries(for: device.udid)
                if let step = steps.first(where: { $0.state == .active || $0.state == .waitingOnUser }) {
                    set(step.id, .failed, title: "Cancelled", detail: nil)
                }
            } catch let f as StepFailure {
                retryOverlay.clear()
                dropTracker.clearActiveRetries(for: device.udid)
                set(f.step, .failed, title: f.title ?? failedTitle(f.step), detail: f.message, progress: f.progress,
                    isConnectionDrop: f.isConnectionDrop)
            } catch {
                retryOverlay.clear()
                dropTracker.clearActiveRetries(for: device.udid)
                let id = steps.first { $0.state == .active || $0.state == .waitingOnUser }?.id ?? steps.first?.id ?? .build
                let mapped = fail(id, error)
                set(mapped.step, .failed, title: mapped.title ?? failedTitle(id), detail: mapped.message, progress: mapped.progress,
                    isConnectionDrop: mapped.isConnectionDrop)
            }
            retryOverlay.clear()
            dropTracker.clearActiveRetries(for: device.udid)
            for udid in activeSyncDeviceUDIDs { dropTracker.clearActiveRetries(for: udid) }
            activeSyncDeviceUDIDs = []
            activeLaunch = false
            isBusy = false
            isRunning = false
            task = nil
        }
    }

    private func failedTitle(_ id: StepID) -> String {
        switch id {
        case .battleNet: "Battle.net didn't start the game"
        case .token: "No new login token"
        case .device: "\(device.name) not found"
        case .build: "Couldn't build the app"
        case .install: "Couldn't install the app"
        case .files: "Couldn't update the game files"
        case .sendLogin: "Couldn't send the login files"
        case .start: "The client didn't start"
        case .prepare: "Preparing code pages failed"
        case .running: "The client stopped"
        }
    }

    private func set(_ id: StepID, _ state: StepState, title: String, detail: String? = nil, progress: Double? = nil,
                     isConnectionDrop: Bool = false) {
        guard let i = steps.firstIndex(where: { $0.id == id }) else { return }
        retryOverlay.stepUpdated(id)
        steps[i].state = state
        steps[i].title = title
        steps[i].detail = detail
        steps[i].progress = progress
        steps[i].isConnectionDrop = state == .failed && isConnectionDrop
        if state == .done || state == .failed {
            logFile.write("[step] \(state == .done ? "done" : "FAILED"): \(title)" + (detail.map { " — " + $0.replacingOccurrences(of: "\n", with: " / ") } ?? ""))
        }
    }

    private func reset(_ id: StepID) {
        guard let i = steps.firstIndex(where: { $0.id == id }),
              let fresh = Self.freshSteps(device, StepID.allCases).first(where: { $0.id == id }) else { return }
        steps[i] = fresh
    }

    /// A line for the Log pane and companion.txt. Onboarding's checks use it too (Onboarding.logLine), so a
    /// user who never gets as far as Play still leaves a trace in Export Diagnostics.
    func appendLog(_ line: String) {
        log.append(line)
        logFile.write(line)
        if log.count > 2000 { log.removeFirst(log.count - 2000) }
    }

    /// While nothing runs, checks every 15 s which device is reachable, for the badge (and Automatic).
    /// While something does, only the USB link is read again (an IOKit read, no devicectl), so the cable
    /// line doesn't keep what it read before a long Play (a USB 2 line stayed up through a USB 3 copy).
    private func watchDevice() async {
        while true {
            if !isBusy {
                await chooseDevice()
                // In the background: a game Battle.net installed or removed shows; a stalled drive holds nothing.
                GameInstall.refresh()
                dropWholeStore()
            } else {
                refreshUSBLink()
            }
            try? await Task.sleep(for: .seconds(15))
        }
    }

    /// The steps `ids` lists, in order; nil: Play's, which the idle window shows. The Battle.net steps are
    /// Play with My Mac's Battle.net's alone, so they're listed only for it: on the default path (a Mac with
    /// no Battle.net, the sign-in on the device) they read as steps to do (the rc6 run).
    static func freshSteps(_ device: Device, _ ids: [StepID]? = nil) -> [Step] {
        let ids = ids ?? StepID.allCases.filter { !StepID.battleNetOnly.contains($0) }
        return allSteps(device).filter { ids.contains($0.id) }
    }

    private static func allSteps(_ device: Device) -> [Step] {
        let the = "the \(device.noun)"
        return [Step(id: .battleNet, title: "Click Play in Battle.net"),
                Step(id: .token, title: "Get a new login token"),
                Step(id: .build, title: "Check the app build"),
                Step(id: .device, title: "Find \(the)"),
                Step(id: .install, title: "Install the app on \(the)"),
                // Copying needs a game here (playSteps), whatever the device's setting.
                Step(id: .files, title: device.copiesGameFiles && !Flavor.installed.isEmpty ? "Copy game files to \(the)" : "Send the game's build files to \(the)"),
                Step(id: .sendLogin, title: "Send the login files to \(the)"),
                Step(id: .start, title: "Start the client on \(the)"),
                Step(id: .prepare, title: "Prepare code pages"),
                Step(id: .running, title: "Play on \(the)")]
    }
}

private extension Result<GameFiles.Plan, Error> {
    /// The Mac's store changed while the plan's compacted one was, or would have been, built from it.
    var isStillChanging: Bool {
        if case .failure(let e) = self { e is GameStoreCompactor.StillChanging } else { false }
    }
}

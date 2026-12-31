import XCTest

/// The launcher's whole wait for the loopback VPN (apps/client/spvpn.m's sp_vpn_wait), against a made-up device
/// (apps/client/vpntest/wait.m). Each state is run twice: with Slashplayed's own VPN used last, when it may be
/// started before the first connect has failed, and without, when everything waits for that. Whatever goes wrong,
/// the first must come out as the second: the same end and screens, no other VPN turned off that wasn't, no more
/// starts, and no later.
final class VPNWaitTests: XCTestCase {
    /// The states, and whether the start or choice screen is tried early in each.
    static let states: [(name: String, keys: String, early: Bool, ask: Bool)] = [
        ("off", "own=off", true, false),
        ("off, slow to connect", "own=off start=2", true, false),
        ("off, the first start never connects", "own=off failing=1", true, false),
        ("off, no start connects", "own=off failing=9", true, false),
        ("off, on but answers nothing", "own=off stays_dead=1 max=12", true, false),
        ("off, on but refused (cellular data)", "own=off refuse=1 max=12", true, false),
        ("off, and leaving the app while it starts", "own=off start=1 suspend=0.6 suspended=5", true, false),
        ("off, and leaving the app before it's looked at", "own=off load=0.5 suspend=0.4 suspended=4", false, false),
        ("off, another turned on after leaving the app", "own=off load=0.5 suspend=0.4 suspended=4 other=vpn other_at=3 max=16", false, false),
        ("off, a slow phone", "own=off load=1 start=1.5 uikit=0.3", true, false),
        ("off, a very slow phone", "own=off load=4", false, false),
        ("off, UIKit slow to come up", "own=off uikit=1", true, false),
        ("off, another comes up while UIKit does", "own=off uikit=1 other=vpn other_at=0.6 max=16", false, true),
        ("off, disabled while UIKit comes up", "own=off uikit=1 disabled_at=0.6 other=vpn other_at=2 max=16", false, false),
        ("off, disabled just before the start", "own=off refused_until=2", true, false),
        ("off, disabled before the start for one still connecting", "own=off refused=1 other=vpn other_at=1.5 max=16", true, false),
        ("off, disabled while it's looked at", "own=off load=0.3 disabled_at=0.1 other=vpn other_at=1 max=16", false, false),
        ("off, no network", "own=off unreachable=1", false, false),
        ("set up, not enabled", "own=off enabled=0", false, false),
        ("not enabled, another on", "own=off enabled=0 other=vpn max=16", false, true),
        ("not enabled, more than one other VPN on", "own=off enabled=0 other=vpn others=2 max=16", false, true),
        ("not enabled, another connecting by itself", "own=off enabled=0 other=vpn other_at=1 max=16", false, false),
        ("not enabled, another that shows nowhere", "own=off enabled=0 other=vpn hidden=1", false, false),
        ("not enabled, another loopback on", "own=off enabled=0 other=loop", false, false),
        ("not enabled, another loopback comes up", "own=off enabled=0 other=loop other_at=1", false, false),
        ("enabled, another on", "own=off other=vpn max=16", false, true),
        ("enabled, another loopback that shows nowhere", "own=off other=loop hidden=1", false, false),
        ("the person chose their own", "own=off sp_vpn_mine=1 max=8", false, false),
        ("the person chose their own, another loopback comes up", "own=off sp_vpn_mine=1 enabled=0 other=loop other_at=5", false, false),
        ("the person didn't allow it", "own=off sp_vpn_declined=1 max=8", false, false),
        ("deleted in Settings", "own=none", false, false),
        ("deleted in Settings, not allowed again", "own=none dont_allow=1 max=8", false, false),
        ("on", "own=on", false, false),
        ("on, refused", "own=on refuse=1 max=8", false, false),
        ("on, but answers nothing", "own=dead", false, false),
        ("connecting by itself", "own=connecting", false, false),
        ("disconnecting", "own=disconnecting", false, false),
        ("a free team's app", "free=1 max=8", false, false),
        ("a free team's app with LocalDevVPN", "free=1 localdevvpn=1 other=loop other_at=5", false, false),
    ]

    struct Run {
        let log: String
        let end: String, seconds: Double, starts: Int, turnedOff: Int, used: Bool, always: Bool
        /// The screen, in order, with no times.
        let shown: [String]
        /// Whether a presented screen was dismissed before the wait returned.
        let dismissed: Bool
        /// When the screen went up.
        let screen: Double?
        /// How long until the person sees something: the game going on, or the screen.
        var wait: Double { screen ?? seconds }
        /// `shown` without a trailing status clear (`SHOW `) that races with dismissing the screen when
        /// the tunnel connects and the loopback answers in the same moment; kept whenever the screen stayed up.
        var shownForComparison: [String] {
            dismissed && shown.last == "SHOW " ? Array(shown.dropLast()) : shown
        }

        init(_ log: String) throws {
            self.log = log
            let lines = log.split(separator: "\n").map(String.init)
            let last = try XCTUnwrap(lines.last?.split(separator: " ").map(String.init), "no output")
            guard last.count == 7, last[0] == "END" else { throw Failure("the wait didn't end: \(log)") }
            (end, seconds, starts, turnedOff, used, always) = (last[1], Double(last[2])!, Int(last[3])!, Int(last[4])!, last[5] == "1", last[6] == "1")
            let after = lines.map { $0.split(separator: " ", maxSplits: 1).last.map(String.init) ?? "" }
            shown = after.filter { $0.hasPrefix("SHOW") || $0.hasPrefix("SCREEN") || $0.hasPrefix("OPEN") }
            dismissed = after.contains("DISMISS")
            screen = lines.first { $0.hasSuffix(" SCREEN") }.flatMap { Double($0.split(separator: " ")[0]) }
        }
    }

    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-vpnwait-\(getpid())")
    private static let tool = Result {
        // In an app, for its bundle ID and the tunnel's extension.
        let contents = scratch.appending(path: "wait.app/Contents"), tool = contents.appending(path: "MacOS/wait")
        for dir in ["MacOS", "PlugIns/SPTunnel.appex"] {
            try FileManager.default.createDirectory(at: contents.appending(path: dir), withIntermediateDirectories: true)
        }
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.vpnwait", "CFBundleExecutable": "wait"],
                                           format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        let sdk = try TestShell.check(ClientAssembly.xcrun, ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-target", "arm64-apple-ios26.0-macabi", "-isysroot", sdk,
                             "-iframework", sdk + "/System/iOSSupport/System/Library/Frameworks", "-fobjc-arc", "-O1",
                             "-framework", "UIKit", "-framework", "Foundation", "-framework", "CFNetwork",
                             "-framework", "NetworkExtension",
                             ClientAssemblyTests.repo.appending(path: "apps/client/vpntest/wait.m").path, "-o", tool.path],
                            mergingStderr: true)
        return tool
    }

    override class func tearDown() {
        runs.finish()
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    /// Every test's runs, all at once: they do nothing but sleep.
    private static let runs = SideBySide(pairs + [
        "own=off enabled=0 other=vpn tap=own tap_at=0.5 max=16",
        "own=off enabled=0 other=vpn tap=own tap_at=0.5 max=16 sp_vpn_used_own=1",
        "own=off enabled=0 other=vpn wakes=1.5 max=16 sp_vpn_used_own=1",
        "own=off enabled=0 other=vpn wakes=0.15 max=16 sp_vpn_used_own=1",
        "own=off enabled=0 other=vpn tap=mine tap_at=0.4 max=4 sp_vpn_used_own=1",
        "own=off enabled=0 other=vpn suspend=0.6 suspended=2 wakes=3.2 max=10 sp_vpn_used_own=1",
        "own=off enabled=0 other=vpn other_off_at=0.8 max=4 sp_vpn_used_own=1",
        "own=off enabled=0 other=vpn wakes=0.7 tap=own tap_at=0.4 max=8 sp_vpn_used_own=1",
        "own=off enabled=0 other=vpn uikit=0.8 max=8 sp_vpn_used_own=1",
        "own=off start=6 wakes=0.6 sp_vpn_used_own=1",
        "own=on",
        "own=off enabled=0 other=loop sp_vpn_used_own=1",
        "own=off sp_vpn_mine=1 sp_vpn_used_own=1 max=5",
        "free=1 other=loop",
        "own=off enabled=0 other=vpn max=4 sp_vpn_used_own=1",
        "own=off enabled=0 other=vpn tap=own tap_always=1 tap_at=0.5 max=16 sp_vpn_used_own=1",
        "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 max=16",
        "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 failing=9 max=16",
        "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 save_fail=1 max=16",
        "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 refused=9 max=16",
        "own=off sp_vpn_always=1 sp_vpn_used_own=1",
        "own=off enabled=0 sp_vpn_always=1 sp_vpn_used_own=1",
        "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 save_fail=1 tap=mine tap_at=0.4 max=16",
        "own=none other=vpn sp_vpn_always=1 tap=mine tap_at=0.4 max=16",
        "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 clear_always=1 max=4",
        "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 load=0.5 suspend=0.4 suspended=4 max=16",
        "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 start=1 suspend=0.6 suspended=5 max=16",
    ], atOnce: .max) { try Run(TestShell.check(tool.get().path, $0.split(separator: " ").map(String.init))) }
    /// Each state without Slashplayed's own VPN used last, and with.
    private static let pairs = states.flatMap { [$0.keys, $0.keys + " sp_vpn_used_own=1"] }

    private static func run(_ all: [String]) throws -> [Run] { try all.map(runs.result) }

    func testAnEarlyStartNeverComesOutWorse() throws {
        let runs = try Self.run(Self.pairs)
        for (i, state) in Self.states.enumerated() {
            let waited = runs[2 * i], r = runs[2 * i + 1], logs = "\(state.name)\n\(waited.log)\n\(r.log)"
            XCTAssertEqual(r.end, waited.end, logs)
            XCTAssertEqual(r.dismissed, waited.dismissed, logs)
            if r.screen != nil && r.end != "waiting" { XCTAssertTrue(r.dismissed, logs) }
            if waited.screen != nil && waited.end != "waiting" { XCTAssertTrue(waited.dismissed, logs) }
            XCTAssertEqual(r.shownForComparison, waited.shownForComparison, logs)
            XCTAssertLessThanOrEqual(r.turnedOff, waited.turnedOff, logs)
            // A start refused on the spot isn't one that could get in the way of the next.
            XCTAssertLessThanOrEqual(r.starts, waited.starts + (state.keys.contains("refused") ? 1 : 0), logs)
            XCTAssertLessThan(r.wait, waited.wait + 1.5, logs)
            XCTAssertFalse(waited.log.contains("starting it now"), logs)
            XCTAssertEqual(r.log.contains("starting it now"), state.early, logs)
            XCTAssertFalse(waited.log.contains("asking now"), logs)
            XCTAssertEqual(r.log.contains("asking now"), state.ask, logs)
            if state.ask {
                XCTAssertLessThan(r.wait, 2.5, logs)
                XCTAssertGreaterThan(waited.wait, 10.5, logs)
            }
        }
        // And it's the point: sooner when it's Slashplayed's own that's off.
        XCTAssertLessThan(runs[1].wait, 2, runs[1].log)
        XCTAssertGreaterThan(runs[0].wait, 2.9, runs[0].log)
    }

    /// Another VPN is on while Slashplayed's own was used last: asks right away (~0.3 s instead of ~11 s),
    /// turns nothing off before the tap, and connects through Slashplayed's own once the person taps.
    func testEarlyAskAsksRightAwayAndConnectsOnTap() throws {
        let r = try Self.run([
            "own=off enabled=0 other=vpn tap=own tap_at=0.5 max=16",
            "own=off enabled=0 other=vpn tap=own tap_at=0.5 max=16 sp_vpn_used_own=1",
        ])
        let waited = r[0], early = r[1]
        XCTAssertEqual(waited.end, "own", waited.log)
        XCTAssertEqual(early.end, "own", early.log)
        XCTAssertEqual(early.turnedOff, 1, early.log)
        XCTAssertEqual(early.starts, 1, early.log)
        XCTAssertTrue(early.used, early.log)
        XCTAssertGreaterThan(try XCTUnwrap(waited.screen), 10.5, waited.log)
        XCTAssertLessThan(try XCTUnwrap(early.screen), 1.0, early.log)
        XCTAssertLessThan(early.seconds, 2.0, early.log)
    }

    /// The other VPN IS a loopback (still starting at 0.25 s) although Slashplayed's own was used last:
    /// connect retries keep going behind the choice screen, the connect wins, the screen goes away by itself,
    /// nothing is turned off, and `sp_vpn_used_own` is cleared for the next launch.
    func testEarlyAskOtherLoopbackStillWins() throws {
        let r = try Self.run([
            "own=off enabled=0 other=vpn wakes=1.5 max=16 sp_vpn_used_own=1",
            "own=off enabled=0 other=vpn wakes=0.15 max=16 sp_vpn_used_own=1",
        ])
        let slow = r[0], fast = r[1]
        XCTAssertEqual(slow.end, "other", slow.log)
        XCTAssertEqual(slow.starts, 0, slow.log)
        XCTAssertEqual(slow.turnedOff, 0, slow.log)
        XCTAssertFalse(slow.used, slow.log)
        XCTAssertLessThan(try XCTUnwrap(slow.screen), 1.0, slow.log)
        XCTAssertLessThan(slow.seconds, 2.5, slow.log)
        XCTAssertEqual(fast.end, "other", fast.log)
        XCTAssertNil(fast.screen, fast.log)
        XCTAssertFalse(fast.used, fast.log)
    }

    /// Bad cases while asked early: Keep Mine, leaving the app and coming back, other VPN going off while asked,
    /// tapping Use Slashplayed's VPN right as another loopback answers, and slow headset UIKit.
    func testEarlyAskBadCases() throws {
        let r = try Self.run([
            "own=off enabled=0 other=vpn tap=mine tap_at=0.4 max=4 sp_vpn_used_own=1",
            "own=off enabled=0 other=vpn suspend=0.6 suspended=2 wakes=3.2 max=10 sp_vpn_used_own=1",
            "own=off enabled=0 other=vpn other_off_at=0.8 max=4 sp_vpn_used_own=1",
            "own=off enabled=0 other=vpn wakes=0.7 tap=own tap_at=0.4 max=8 sp_vpn_used_own=1",
            "own=off enabled=0 other=vpn uikit=0.8 max=8 sp_vpn_used_own=1",
        ])
        let keepMine = r[0], leftApp = r[1], otherOff = r[2], raceTap = r[3], headset = r[4]
        XCTAssertEqual(keepMine.end, "waiting", keepMine.log)
        XCTAssertEqual(keepMine.starts, 0, keepMine.log)
        XCTAssertEqual(keepMine.turnedOff, 0, keepMine.log)
        XCTAssertTrue(keepMine.shown.contains("SHOW mode 0"), keepMine.log)

        XCTAssertEqual(leftApp.end, "other", leftApp.log)
        XCTAssertEqual(leftApp.starts, 0, leftApp.log)
        XCTAssertEqual(leftApp.turnedOff, 0, leftApp.log)
        XCTAssertFalse(leftApp.used, leftApp.log)

        XCTAssertEqual(otherOff.end, "waiting", otherOff.log)
        XCTAssertEqual(otherOff.starts, 0, otherOff.log)
        XCTAssertEqual(otherOff.turnedOff, 0, otherOff.log)

        XCTAssertTrue(raceTap.end == "other" || raceTap.end == "own", raceTap.log)
        if raceTap.end == "other" { XCTAssertFalse(raceTap.used, raceTap.log) }

        XCTAssertEqual(headset.end, "waiting", headset.log)
        XCTAssertEqual(headset.starts, 0, headset.log)
        XCTAssertEqual(headset.turnedOff, 0, headset.log)
        XCTAssertLessThan(try XCTUnwrap(headset.screen), 2.0, headset.log)
    }

    /// Another loopback answers the pending connect while Slashplayed's is starting: that one is kept.
    func testAnotherThatAnswersIsKept() throws {
        let r = try Self.run(["own=off start=6 wakes=0.6 sp_vpn_used_own=1"])[0]
        XCTAssertEqual(r.end, "other", r.log)
        XCTAssertTrue(r.log.contains("stopping Slashplayed's"), r.log)
        XCTAssertFalse(r.used, r.log)
    }

    /// Whose VPN the last connect went through is learned from Slashplayed's address being up, both ways.
    func testWhoseWasUsedIsRemembered() throws {
        let r = try Self.run(["own=on", "own=off enabled=0 other=loop sp_vpn_used_own=1", "own=off sp_vpn_mine=1 sp_vpn_used_own=1 max=5",
                              "free=1 other=loop"])
        XCTAssertEqual(r.map(\.used), [true, false, true, false])
    }

    // ---- "Don't ask again" (sp_vpn_always)

    /// Unticked (the default): choosing Slashplayed's VPN does not set sp_vpn_always, and the next start still asks.
    func testAlwaysUntickedStaysAsToday() throws {
        let first = try Self.run(["own=off enabled=0 other=vpn tap=own tap_at=0.5 max=16 sp_vpn_used_own=1"])[0]
        XCTAssertEqual(first.end, "own", first.log)
        XCTAssertFalse(first.always, first.log)
        XCTAssertNotNil(first.screen, first.log)
        XCTAssertTrue(first.used, first.log)

        let next = try Self.run(["own=off enabled=0 other=vpn max=4 sp_vpn_used_own=1"])[0]
        XCTAssertEqual(next.end, "waiting", next.log)
        XCTAssertNotNil(next.screen, next.log)
        XCTAssertTrue(next.shown.contains("SHOW mode 2"), next.log)
        XCTAssertEqual(next.starts, 0, next.log)
        XCTAssertEqual(next.turnedOff, 0, next.log)
    }

    /// Ticked: sets sp_vpn_always, and the next start with another VPN on asks nothing, logs why, and connects at once.
    func testAlwaysTickedSkipsQuestionAndConnects() throws {
        let first = try Self.run(["own=off enabled=0 other=vpn tap=own tap_always=1 tap_at=0.5 max=16 sp_vpn_used_own=1"])[0]
        XCTAssertEqual(first.end, "own", first.log)
        XCTAssertTrue(first.always, first.log)
        XCTAssertTrue(first.used, first.log)
        XCTAssertNotNil(first.screen, first.log)

        let next = try Self.run(["own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 max=16"])[0]
        XCTAssertEqual(next.end, "own", next.log)
        XCTAssertNil(next.screen, next.log)
        XCTAssertEqual(next.starts, 1, next.log)
        XCTAssertEqual(next.turnedOff, 1, next.log)
        XCTAssertTrue(next.always, next.log)
        XCTAssertTrue(next.used, next.log)
        XCTAssertLessThan(next.seconds, 1.5, next.log)
        XCTAssertTrue(next.log.contains("the person chose to always use Slashplayed's VPN"), next.log)
    }

    /// Ticked, but ours fails to connect in time or iOS refuses: the question and today's wait come back.
    func testAlwaysFailsToStartBringsBackQuestion() throws {
        let r = try Self.run([
            "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 failing=9 max=16",
            "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 save_fail=1 max=16",
            "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 refused=9 max=16",
        ])
        let timedOut = r[0], saveFailed = r[1], startRefused = r[2]

        XCTAssertEqual(timedOut.end, "waiting", timedOut.log)
        XCTAssertNotNil(timedOut.screen, timedOut.log)
        XCTAssertTrue(timedOut.shown.contains("SHOW mode 2"), timedOut.log)
        XCTAssertEqual(timedOut.starts, 1, timedOut.log)
        XCTAssertTrue(timedOut.log.contains("the person chose to always use Slashplayed's VPN"), timedOut.log)

        XCTAssertEqual(saveFailed.end, "waiting", saveFailed.log)
        XCTAssertGreaterThan(try XCTUnwrap(saveFailed.screen), 10.5, saveFailed.log)
        XCTAssertTrue(saveFailed.shown.contains("SHOW mode 2"), saveFailed.log)
        XCTAssertEqual(saveFailed.turnedOff, 0, saveFailed.log)

        XCTAssertEqual(startRefused.end, "waiting", startRefused.log)
        XCTAssertGreaterThan(try XCTUnwrap(startRefused.screen), 2.5, startRefused.log)
        XCTAssertTrue(startRefused.shown.contains("SHOW mode 2"), startRefused.log)
    }

    /// Ticked and no other VPN on: starts Slashplayed's normally with no screen and turns nothing else off.
    func testAlwaysWithNoOtherVPN() throws {
        let r = try Self.run([
            "own=off sp_vpn_always=1 sp_vpn_used_own=1",
            "own=off enabled=0 sp_vpn_always=1 sp_vpn_used_own=1",
        ])
        for run in r {
            XCTAssertEqual(run.end, "own", run.log)
            XCTAssertNil(run.screen, run.log)
            XCTAssertEqual(run.starts, 1, run.log)
            XCTAssertEqual(run.turnedOff, 0, run.log)
            XCTAssertTrue(run.always, run.log)
            XCTAssertFalse(run.log.contains("the person chose to always use Slashplayed's VPN"), run.log)
        }
        XCTAssertLessThan(r[0].seconds, 1.5, r[0].log)
    }

    /// Choosing Keep Mine clears sp_vpn_always.
    func testKeepMineClearsAlways() throws {
        let r = try Self.run([
            "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 save_fail=1 tap=mine tap_at=0.4 max=16",
            "own=none other=vpn sp_vpn_always=1 tap=mine tap_at=0.4 max=16",
        ])
        for run in r {
            XCTAssertFalse(run.always, run.log)
            XCTAssertTrue(run.shown.contains("SHOW mode 0"), run.log)
        }
    }

    /// The Settings row (sp_vpn_clear_always) clears sp_vpn_always, so the next start asks again.
    func testSettingsRowClearsAlways() throws {
        let r = try Self.run(["own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 clear_always=1 max=4"])[0]
        XCTAssertEqual(r.end, "waiting", r.log)
        XCTAssertFalse(r.always, r.log)
        XCTAssertNotNil(r.screen, r.log)
        XCTAssertTrue(r.shown.contains("SHOW mode 2"), r.log)
        XCTAssertEqual(r.starts, 0, r.log)
        XCTAssertEqual(r.turnedOff, 0, r.log)
        XCTAssertTrue(r.log.contains("cleared always use Slashplayed's VPN"), r.log)
    }

    /// A wait resumed after the app was suspended in the background still connects with no screen.
    func testAlwaysResumedAfterBackground() throws {
        let r = try Self.run([
            "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 load=0.5 suspend=0.4 suspended=4 max=16",
            "own=off enabled=0 other=vpn sp_vpn_always=1 sp_vpn_used_own=1 start=1 suspend=0.6 suspended=5 max=16",
        ])
        for run in r {
            XCTAssertEqual(run.end, "own", run.log)
            XCTAssertNil(run.screen, run.log)
            XCTAssertEqual(run.starts, 1, run.log)
            XCTAssertEqual(run.turnedOff, 1, run.log)
            XCTAssertTrue(run.always, run.log)
            XCTAssertTrue(run.log.contains("the person chose to always use Slashplayed's VPN"), run.log)
        }
    }
}

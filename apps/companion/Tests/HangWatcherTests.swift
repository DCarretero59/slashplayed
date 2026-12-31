import XCTest

/// Pausing the game's hang watcher in the background (shims/appkit/sphang.m, sphang.h, SP_HANG_PAUSE)
/// on a toy client of our own, through the shims' own stats path (shims/appkit/test/hang.m).
final class HangWatcherTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-hang-\(getpid())")
    private static let tool = Result {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tool = scratch.appending(path: "hang")
        let sdk = try TestShell.check(ClientAssembly.xcrun, ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-target", "arm64-apple-ios26.0-macabi", "-isysroot", sdk,
                             "-iframework", sdk + "/System/iOSSupport/System/Library/Frameworks",
                             "-fobjc-arc", "-O1", "-framework", "UIKit", "-framework", "Foundation", "-framework", "Metal",
                             ClientAssemblyTests.repo.appending(path: "shims/appkit/test/hang.m").path, "-o", tool.path],
                            mergingStderr: true)
        return tool
    }

    private static func exec(_ mode: String, pauseEnv: String? = nil) throws {
        var args: [String] = []
        if let pauseEnv {
            args.append("SP_HANG_PAUSE=\(pauseEnv)")
        } else {
            args.append(contentsOf: ["-u", "SP_HANG_PAUSE"])
        }
        args.append(contentsOf: [try tool.get().path, mode])
        _ = try TestShell.check("/usr/bin/env", args, mergingStderr: true)
    }

    private static let cases = SideBySide([
        "timeout", "spin_on", "spin_off", "ticks", "two_trips", "sigstop",
        "busy", "refuse_mutex", "refuse_unfair", "refuse_pipe", "allow_calls",
    ]) { name in
        switch name {
        case "spin_on": try exec("spin", pauseEnv: "1")
        case "spin_off": try exec("spin", pauseEnv: "0")
        default: try exec(name)
        }
    }

    override class func tearDown() {
        cases.finish()
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    func testStateMachineRules() throws { try Self.exec("rules") }
    func testHeartbeatWatcherDoesNotSpinWithPause() throws { try Self.cases.result("spin_on") }
    func testHeartbeatWatcherSpinsWithoutPause() throws { try Self.cases.result("spin_off") }
    func testTickCounterFreezesWhilePausedAndResumes() throws { try Self.cases.result("ticks") }
    func testBusyThreadIsLeftAloneAfterRetries() throws { try Self.cases.result("busy") }
    func testMallocAndLockLoopNeverDeadlocks() throws { try Self.exec("malloc") }
    func testQuitDuringBackgroundTripResumes() throws { try Self.exec("quit_during") }
    func testQuitRightAfterReturnResumes() throws { try Self.exec("quit_after") }
    func testTwoQuickTripsNeverDoubleSuspend() throws { try Self.cases.result("two_trips") }
    func testThreadEndingDuringTripIsNotAnError() throws { try Self.exec("dead") }
    func testProcessSigstopAndSigcontStillResumes() throws { try Self.cases.result("sigstop") }
    func testTenSecondLimitResumesWithNoFrames() throws { try Self.cases.result("timeout") }
    func testRealForegroundHangIsStillDetected() throws { try Self.exec("real_hang") }
    func testLogModeTouchesNothingAndReports() throws { try Self.exec("log_mode", pauseEnv: "log") }
    func testMissingThreadIsLoggedOnce() throws { try Self.exec("missing") }
    func testOffModeTouchesAndLogsNothing() throws { try Self.exec("off", pauseEnv: "0") }
    func testContendedPthreadMutexIsNeverSuspended() throws { try Self.cases.result("refuse_mutex") }
    func testContendedUnfairLockIsNeverSuspended() throws { try Self.cases.result("refuse_unfair") }
    func testBlockingPipeReadIsNeverSuspended() throws { try Self.cases.result("refuse_pipe") }
    func testAcceptedSleepCallsAreSuspended() throws { try Self.cases.result("allow_calls") }
    func testCustomMallocZoneWithContendedLockNeverFreezesMain() throws { try Self.exec("malloc_zone") }
}

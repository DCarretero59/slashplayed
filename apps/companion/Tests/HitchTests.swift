import XCTest

/// The hitch watcher (shims/appkit/sphitch.m, SP_HITCH_STACKS) on a toy client of our own, through the shims' own
/// present path and start (shims/appkit/test/hitch.m, which says what each case makes): what a long frame's
/// record names, what's no hitch, the caps, and that it never waits for a lock the stopped main thread holds.
final class HitchTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-hitch-\(getpid())")
    private static let tool = Result {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tool = scratch.appending(path: "hitch")
        let sdk = try TestShell.check(ClientAssembly.xcrun, ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-target", "arm64-apple-ios26.0-macabi", "-isysroot", sdk,
                             "-iframework", sdk + "/System/iOSSupport/System/Library/Frameworks",
                             "-fobjc-arc", "-O1", "-framework", "UIKit", "-framework", "Foundation", "-framework", "Metal",
                             ClientAssemblyTests.repo.appending(path: "shims/appkit/test/hitch.m").path, "-o", tool.path],
                            mergingStderr: true)
        return tool
    }

    /// The three that wait longest. The others time the main thread's frames, so each of them runs alone.
    private static let cases = SideBySide(["windows", "tags", "memory"]) {
        _ = try TestShell.check(tool.get().path, [$0])
    }

    override class func tearDown() {
        cases.finish()
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    private func check(_ mode: String) throws {
        try Self.cases.result(mode)
    }

    func testAComputingMainThreadIsNamed() throws { try check("burn") }
    func testAWaitIsToldApart() throws { try check("wait") }
    func testAHitchHoldingMallocsLocksDoesNotDeadlock() throws { try check("malloc") }
    func testNormalFramesSayNothing() throws { try check("normal") }
    func testTheBackgroundAndTheWayBackAreNoHitch() throws { try check("away") }
    func testTheCapsHoldAndAreSaid() throws { try check("caps") }
    func testARecordIsBounded() throws { try check("samples") }
    func testTheStallReportStillNamesTheMainThread() throws { try check("stall") }
    func testOffThereIsNoWatcher() throws { try check("off") }
    func testWhatTheFootprintIsMadeOfIsSaidOffTheMainThread() throws { try check("memory") }
    func testAnInterruptionHasItsOwnStatsWindow() throws { try check("windows") }
    func testTheMemoryLookWaitsForPlay() throws { try check("tags") }
    func testTheThreshold() throws { try check("parse") }
}

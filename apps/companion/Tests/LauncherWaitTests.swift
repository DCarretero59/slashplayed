import XCTest

/// The launcher's wait (shims/appkit/spuikit.m's sp_uikit_wait) with the event loop coroutine under it, built
/// for Mac Catalyst with a UIKit main loop of our own (shims/appkit/test/wait.m): it sleeps while nothing
/// happens, serves every display link and timer, and always ends.
final class LauncherWaitTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-launcherwait-\(getpid())")
    private static let tool = Result {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tool = scratch.appending(path: "wait")
        let sdk = try TestShell.check(ClientAssembly.xcrun, ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-target", "arm64-apple-ios26.0-macabi", "-isysroot", sdk,
                             "-iframework", sdk + "/System/iOSSupport/System/Library/Frameworks",
                             "-fobjc-arc", "-O1", "-framework", "UIKit", "-framework", "Foundation",
                             ClientAssemblyTests.repo.appending(path: "shims/appkit/test/wait.m").path, "-o", tool.path],
                            mergingStderr: true)
        return tool
    }

    override class func tearDown() {
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    private func check(_ mode: String) throws {
        try TestShell.check(Self.tool.get().path, [mode])
    }

    func testAnIdleWaitSleeps() throws { try check("idle") }
    func testEveryPortIsServed() throws { try check("ports") }
    func testAWaitInsideUIKitSleepsAndDoesNotSpin() throws { try check("inside") }
    func testAWaitOnABusyMainThreadEnds() throws { try check("busy") }
    func testAFlagSetOnAnotherThreadEndsTheWait() throws { try check("flag") }
    func testAFlagSetOnTheMainQueueEndsTheWait() throws { try check("queue") }
    func testTheClientIsHeldWhileTheGPUGateIsClosed() throws { try check("held") }
}

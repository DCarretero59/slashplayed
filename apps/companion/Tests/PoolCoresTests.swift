import XCTest

/// The client's worker pool on the slow cores under a frame rate cap (shims/appkit/sppool.m, SP_POOL_CORES) on a toy
/// client of our own, through the shims' own stats path (shims/appkit/test/pool.m): low only while frames come in time,
/// its own priority back for everything else, read from the kernel, and nothing at all when off.
final class PoolCoresTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-pool-\(getpid())")
    private static let tool = Result {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tool = scratch.appending(path: "pool")
        let sdk = try TestShell.check(ClientAssembly.xcrun, ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-target", "arm64-apple-ios26.0-macabi", "-isysroot", sdk,
                             "-iframework", sdk + "/System/iOSSupport/System/Library/Frameworks",
                             "-fobjc-arc", "-O1", "-framework", "UIKit", "-framework", "Foundation", "-framework", "Metal",
                             ClientAssemblyTests.repo.appending(path: "shims/appkit/test/pool.m").path, "-o", tool.path],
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

    func testTheRules() throws { try check("rules") }
    func testOffNothingIsCountedOrChanged() throws { try check("off") }
    func testLowWhileFramesComeInTime() throws { try check("holds") }
    func testLateFramesEndIt() throws { try check("late") }
    func testNoFrameEndsIt() throws { try check("stall") }
    func testTheBackgroundEndsIt() throws { try check("background") }
    func testNoCapEndsIt() throws { try check("nocap") }
    func testLowPowerModeEndsIt() throws { try check("lowpower") }
    func testAPriorityTheClientSetMeanwhileStays() throws { try check("client") }
    func testAPoolThreadThatEnds() throws { try check("gone") }
    func testPoolThreadsWithAClassAreLeftAlone() throws { try check("classes") }
    func testAPoolThatIsMadeLaterIsLoweredThen() throws { try check("nopool") }
    func testAPriorityThatIsNotTakenIsTriedAgain() throws { try check("nottaken") }
    func testAThreadLeftBehindGetsItsOwnPriorityEvenWhenOff() throws { try check("stays") }
}

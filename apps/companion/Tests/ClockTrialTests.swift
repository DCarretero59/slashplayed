import XCTest

/// The trial of the client's threads on the slow cores (shims/appkit/spclock.m and spmainlow.m, SP_CLOCK_TRIAL) on a toy
/// client of our own, through the shims' own stats path (shims/appkit/test/clock.m): the order of its windows, every class
/// and priority back as it was after each policy, a main thread that's raised in time and never left low, a policy left
/// for late frames and not used a third time, and nothing at all when off.
final class ClockTrialTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-clock-\(getpid())")
    private static let tool = Result {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tool = scratch.appending(path: "clock")
        let sdk = try TestShell.check(ClientAssembly.xcrun, ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-target", "arm64-apple-ios26.0-macabi", "-isysroot", sdk,
                             "-iframework", sdk + "/System/iOSSupport/System/Library/Frameworks",
                             "-fobjc-arc", "-O1", "-framework", "UIKit", "-framework", "Foundation", "-framework", "Metal",
                             ClientAssemblyTests.repo.appending(path: "shims/appkit/test/clock.m").path, "-o", tool.path],
                            mergingStderr: true)
        return tool
    }

    /// A trial is mostly waiting for its made-up windows to pass, and nothing in it is a matter of how soon.
    private static let cases = SideBySide([
        "schedule", "off", "round", "late", "client", "lent", "slipped", "gone", "classes", "noclass", "background",
        "stuck", "unlimited", "raise", "adapt", "feature", "nopool", "nometal", "lowpower", "latebase", "capchange",
        "ab"
    ]) {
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

    func testTheSchedule() throws { try check("schedule") }
    func testOffNothingIsLookedAtOrChanged() throws { try check("off") }
    func testEveryPolicyIsAppliedAndUndone() throws { try check("round") }
    func testLateFramesLeaveAPolicyAtOnceAndForGood() throws { try check("late") }
    func testAPriorityTheClientSetMeanwhileStays() throws { try check("client") }
    func testAPriorityLentByAWaitingThreadIsReadAgain() throws { try check("lent") }
    func testAMainClassThatDoesntHoldIsReported() throws { try check("slipped") }
    func testAPoolThreadThatEnds() throws { try check("gone") }
    func testPoolThreadsWithAClassAreLeftAlone() throws { try check("classes") }
    func testAMainThreadWithNoClassIsLeftAlone() throws { try check("noclass") }
    func testTheBackgroundUndoesAPolicy() throws { try check("background") }
    func testAnUndoThatNeverComesStopsTheTrial() throws { try check("stuck") }
    func testWithoutACapFramesAreCountedAt60() throws { try check("unlimited") }
    func testALateFrameRaisesTheMainThread() throws { try check("raise") }
    func testWhenItsRaisedFollowsTheFrames() throws { try check("adapt") }
    func testThePoolFeatureStandsAside() throws { try check("feature") }
    func testAPoolThatIsMadeLaterIsUsedThen() throws { try check("nopool") }
    func testWithoutMetalsQueueTheThirdIsLeftOut() throws { try check("nometal") }
    func testNoPolicyInLowPowerMode() throws { try check("lowpower") }
    func testNoPolicyWhenTheBaselineIsLate() throws { try check("latebase") }
    func testACapChangeEndsAPolicy() throws { try check("capchange") }
    func testNotBesideTheQueueExperiment() throws { try check("ab") }
}

import XCTest

/// The periodic thread reporter (shims/appkit/spthreads.m, SP_THREAD_REPORT) on a toy client of our own,
/// through the shims' own stats path (shims/appkit/test/threads.m): zero work when off, per-thread CPU and
/// fast-core share, non-main stack sampling without holding allocator locks, threads ending mid-read,
/// the queues of the unnamed threads,
/// 100+ threads, and aborting cleanly when going to the background mid-report.
final class ThreadReportTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-threads-\(getpid())")
    private static let tool = Result {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tool = scratch.appending(path: "threads")
        let sdk = try TestShell.check(ClientAssembly.xcrun, ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-target", "arm64-apple-ios26.0-macabi", "-isysroot", sdk,
                             "-iframework", sdk + "/System/iOSSupport/System/Library/Frameworks",
                             "-fobjc-arc", "-O1", "-framework", "UIKit", "-framework", "Foundation", "-framework", "Metal",
                             ClientAssemblyTests.repo.appending(path: "shims/appkit/test/threads.m").path, "-o", tool.path],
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

    func testTheInterval() throws { try check("parse") }
    func testOffThereIsNoReporter() throws { try check("off") }
    func testReportListsThreadsAndSamplesBusiestNonMain() throws { try check("report") }
    func testSamplingMallocHeavyWorkerDoesNotDeadlock() throws { try check("malloc") }
    func testThreadsEndingWhileReadDoNotCrash() throws { try check("churn") }
    func testOverHundredThreadsStayFastAndBounded() throws { try check("many") }
    func testBackgroundMidReportAbortsAndResumesCleanly() throws { try check("background") }
    func testQueueLabelsAreReadSafely() throws { try check("labels") }
    func testUnnamedThreadsQueuesAreNamed() throws { try check("queues") }
    func testQueuesFreedWhileReadDoNotCrash() throws { try check("queues-gone") }
    func testMainSamplesIgnoredWithoutThreadReport() throws { try check("main-no-report") }
    func testMainSamplesReportsClockImagesAndLeaves() throws { try check("main-report") }
    func testMainSamplesClassifiesClientByImageAndOffset() throws { try check("main-client-shim") }
    func testMainSamplesAttributesFirstShimAboveNonClientLeaf() throws { try check("main-shim-above") }
    func testMainSamplesMallocHeavyMainDoesNotDeadlock() throws { try check("main-malloc") }
    func testMainSamplesSkipsWhileHitchWatcherActive() throws { try check("main-hitch") }
    func testMainSamplesRespectsStoppedTimeCap() throws { try check("main-caps") }
    func testMainSamplesBackgroundMidIntervalAbortsAndResumes() throws { try check("main-background") }
}

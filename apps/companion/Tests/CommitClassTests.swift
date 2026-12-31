import XCTest

/// The class of Metal's commit work for SP_CLOCK_TRIAL (shims/metal/spcommit.m) on the Mac's own Metal, with the
/// toy's own command queues (shims/metal/test/commit.m): raised as Metal has it and low when it's asked for, every
/// command buffer in order across the changes, nothing hooked when off, and Metal's own way when it takes no queue.
final class CommitClassTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-commit-\(getpid())")
    private static let tool = Result {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tool = scratch.appending(path: "commit")
        try TestShell.check(ClientAssembly.xcrun,
                            ["--sdk", "macosx", "clang", "-fobjc-arc", "-O1", "-framework", "Foundation", "-framework", "Metal",
                             ClientAssemblyTests.repo.appending(path: "shims/metal/test/commit.m").path, "-o", tool.path],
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

    func testOffNothingIsHooked() throws { try check("off") }
    func testEveryWayToMakeAQueue() throws { try check("made") }
    func testRaisedAsMetalHasItAndLowWhenAsked() throws { try check("classes") }
    func testCommandBuffersStayInOrderAcrossChanges() throws { try check("switch") }
    func testAQueueThatGoesTakesOursWithIt() throws { try check("gone") }
    func testWithoutTheSetterMetalsQueuesStay() throws { try check("missing") }
}

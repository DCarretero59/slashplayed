import XCTest

/// The audio shim's render-callback watcher (shims/audio/spaudiotoolbox.m), built for the Mac with callbacks of
/// our own (shims/audio/test/watcher.m): it hardly wakes while the output is healthy, and still logs the
/// audio thread's stack when callbacks overrun or one never returns.
final class AudioWatcherTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-audiowatcher-\(getpid())")
    private static let tool = Result {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tool = scratch.appending(path: "watcher")
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-fobjc-arc", "-O1", "-Wno-objc-root-class", "-framework", "Foundation",
                             ClientAssemblyTests.repo.appending(path: "shims/audio/test/watcher.m").path, "-o", tool.path],
                            mergingStderr: true)
        return tool
    }

    /// Each is mostly the time its callbacks are apart.
    private static let cases = SideBySide(["quiet", "burst", "hang", "cap"]) {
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

    func testHealthyOutputHardlyWakesTheWatcher() throws { try check("quiet") }
    func testOverrunsAfterAQuietSpellAreLogged() throws { try check("burst") }
    func testACallbackThatNeverReturnsIsLoggedOnce() throws { try check("hang") }
    func testTheWatcherStopsAfterSixStacks() throws { try check("cap") }
}

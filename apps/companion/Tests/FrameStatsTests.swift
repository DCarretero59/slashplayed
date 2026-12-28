import XCTest

/// What the "stats:", "frames:", and "gap:" lines say about a frame (shims/appkit/spframe.h and spframe.m), on
/// made-up GPU times and frames, and the kernel's figures on this Mac: shims/appkit/test/frame.m.
final class FrameStatsTests: XCTestCase {
    func testFrameStats() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-frame-\(getpid())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let tool = scratch.appending(path: "frame").path
        try TestShell.check(ClientAssembly.xcrun,
                            ["--sdk", "macosx", "clang", "-fobjc-arc", "-O1", "-framework", "Foundation", "-framework", "Metal",
                             ClientAssemblyTests.repo.appending(path: "shims/appkit/test/frame.m").path, "-o", tool],
                            mergingStderr: true)
        try TestShell.check(tool, [])
    }
}

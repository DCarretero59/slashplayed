import XCTest

/// The on-screen keyboard's hidden text input (shims/appkit/spkeyboard.m), built for Mac Catalyst and brought up
/// as the login screen's Keyboard button does and as a focused box in the game does
/// (shims/appkit/test/keyboard.m): it asks for no automatic capitals and leaves autocorrect alone, and typed
/// capitals, corrections, and Deletes reach the game's box.
final class KeyboardTraitsTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-keyboardtraits-\(getpid())")
    private static let tool = Result {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tool = scratch.appending(path: "keyboard")
        let sdk = try TestShell.check(ClientAssembly.xcrun, ["--sdk", "macosx", "--show-sdk-path"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-target", "arm64-apple-ios26.0-macabi", "-isysroot", sdk,
                             "-iframework", sdk + "/System/iOSSupport/System/Library/Frameworks",
                             "-fobjc-arc", "-O1", "-framework", "UIKit", "-framework", "Foundation",
                             "-framework", "CoreGraphics", "-framework", "GameController",
                             ClientAssemblyTests.repo.appending(path: "shims/appkit/test/keyboard.m").path, "-o", tool.path],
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

    func testTheLoginScreensKeyboardHasNoAutomaticCapitals() throws { try check("login") }
    func testChatsKeyboardHasNoAutomaticCapitals() throws { try check("chat") }
    func testKeyboardWarmRunsOnceLeavesStateCleanAndFirstOpenWorks() throws { try check("warm-once") }
    func testKeyboardWarmSkippedWhenDisabledByEnv() throws { try check("warm-off") }
    func testKeyboardWarmSkippedWithHardwareKeyboard() throws { try check("warm-hwkb") }
    func testKeyboardWarmSkippedUnderMemoryPressure() throws { try check("warm-mem") }
    func testKeyboardWarmSkippedWhenAppInactive() throws { try check("warm-inactive") }
}

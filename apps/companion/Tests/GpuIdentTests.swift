import XCTest

/// SP_GPU_IDENT, an experiment: the made-up accelerator (shims/ident/spgpuident.h) against this Mac's real one
/// (shims/ident/test/gpu.m), which starts use it and what a bad one leads to (apps/client/spgpuident.m), and the one
/// alert answered otherwise in such a start (shims/appkit/spgpualert.h). A start here is a `begin`; the next `begin`
/// is all that a crash leaves, since a crash runs nothing.
final class GpuIdentTests: XCTestCase {
    private var home: URL!
    private var log: [String] = []
    private let fm = FileManager.default

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.appending(path: "sp-gpu-ident-\(UUID().uuidString)")
        try fm.createDirectory(at: home.appending(path: "Library"), withIntermediateDirectories: true)
        try write("SET graphicsQuality \"7\"\nSET accountName \"someone\"\nSET RenderScale \"0.9\"\nSET hwDetect \"0\"\n")
        log = []
    }

    override func tearDownWithError() throws {
        // The code under test keeps this start's state until the next `begin`: one that's off lets it go.
        unsetenv("SP_HOVER_OFF")
        try? fm.removeItem(at: home)
    }

    private func config(_ folder: String = "_retail_") -> URL { home.appending(path: "Documents/\(folder)/WTF/Config.wtf") }
    private func write(_ text: String, _ folder: String = "_retail_") throws {
        try fm.createDirectory(at: config(folder).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: config(folder))
    }
    private func read() throws -> String { try String(contentsOf: config(), encoding: .utf8) }
    private func state(_ flavor: String = "retail") -> URL { home.appending(path: "Library/spgpuident-\(flavor).plist") }

    /// One start; its log lines are in `log`, and nothing from an earlier one.
    @discardableResult
    private func start(_ mode: String?, flavor: String = "retail", build: String = "1 a") -> Bool {
        log = []
        return sp_gpu_ident_begin(home.path, flavor, mode, build) { self.log.append($0) }
    }
    /// Two minutes in front with frames, as the launcher's timer counts them.
    private func play() {
        for i in 1...24 { _ = sp_gpu_ident_watch(UInt64(i) * 300, 5) }
    }
    private func playAndQuit() { play(); sp_gpu_ident_ended(true) }
    private func logged(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(log.contains { $0.contains(text) }, "no \"\(text)\" in \(log)", file: file, line: line)
    }

    // MARK: Off

    func testUnsetTouchesNothing() throws {
        let before = try read()
        for mode in [nil, "", "0"] {
            XCTAssertFalse(start(mode))
            playAndQuit()
            XCTAssertEqual(log, [])
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.appending(path: "Library").path), [])
        XCTAssertEqual(try read(), before)
    }

    func testAnUnknownValueIsOffAndSaysSo() {
        XCTAssertFalse(start("yes"))
        logged("SP_GPU_IDENT is apple, ab, or restore")
        XCTAssertFalse(fm.fileExists(atPath: state().path))
    }

    // MARK: Which starts

    func testAppleIsEveryStart() {
        for _ in 0..<3 {
            XCTAssertTrue(start("apple"))
            logged("this start: APPLE")
            playAndQuit()
        }
    }

    func testABIsEveryOtherStartOfEachGame() throws {
        try write("SET graphicsQuality \"3\"\n", "_classic_era_")
        for i in 0..<6 {
            XCTAssertEqual(start("ab"), i % 2 == 0, "start \(i)")
            logged(i % 2 == 0 ? "this start: APPLE (ab)" : "this start: OFF (ab: every other start)")
            playAndQuit()
        }
        // Another game counts its own.
        XCTAssertTrue(start("ab", flavor: "classic_era"))
        playAndQuit()
        XCTAssertTrue(start("ab"))
    }

    // MARK: After a start that went wrong

    func testAStartThatNeverReachedPlayTurnsTheNextOff() {
        XCTAssertTrue(start("apple"))
        XCTAssertFalse(start("apple"))
        logged("the last start used it: it didn't reach normal play")
        logged("this start: OFF (the last start that used it failed)")
        playAndQuit()
        XCTAssertTrue(start("apple"), "one failure costs one start")
    }

    func testNormalPlayNeedsBothTimeInFrontAndFrames() {
        XCTAssertTrue(start("apple"))
        for _ in 0..<100 { XCTAssertFalse(sp_gpu_ident_watch(0, 5)) }  // loading, however long, isn't play
        for _ in 0..<100 { XCTAssertFalse(sp_gpu_ident_watch(1799, 5)) }
        XCTAssertTrue(sp_gpu_ident_watch(1800, 5))
        sp_gpu_ident_ended(true)

        XCTAssertTrue(start("apple"))
        sp_gpu_ident_front(false)
        for _ in 0..<100 { XCTAssertFalse(sp_gpu_ident_watch(9000, 5)) }  // behind another app isn't either
        sp_gpu_ident_front(true)
        for _ in 0..<23 { XCTAssertFalse(sp_gpu_ident_watch(9000, 5)) }
        XCTAssertTrue(sp_gpu_ident_watch(9000, 5))
    }

    func testDyingInFrontAfterPlayIsAFailure() {
        XCTAssertTrue(start("ab"))
        play()
        XCTAssertFalse(start("ab"))
        logged("ended in front without the game quitting")
        logged("the last start that used it failed")
    }

    func testAnErrorExitIsAFailure() {
        XCTAssertTrue(start("apple"))
        play()
        sp_gpu_ident_ended(false)
        XCTAssertFalse(start("apple"))
        logged("the game ended with an error")
    }

    func testBeingEndedAwayFromTheFrontIsNot() {
        XCTAssertTrue(start("apple"))
        play()
        sp_gpu_ident_front(false)  // the app switcher, or iOS ending a suspended app
        XCTAssertTrue(start("apple"))
        logged("it was played normally")
    }

    func testTwoFailuresKeepItOffUntilTheBuildChanges() {
        XCTAssertTrue(start("apple"))
        XCTAssertFalse(start("apple"))
        XCTAssertTrue(start("apple"))
        for _ in 0..<4 {
            XCTAssertFalse(start("apple"))
            logged("2 starts that used it failed on this build")
            playAndQuit()
        }
        XCTAssertFalse(start("ab"))
        // The last failure on the old build still costs the next start, but isn't the new build's.
        XCTAssertTrue(start("apple", build: "1 b"))
        XCTAssertFalse(start("apple", build: "1 c"))
        logged("the last start that used it failed")
        XCTAssertTrue(start("apple", build: "1 c"))
        XCTAssertFalse(start("apple", build: "1 c"))
        logged("the last start that used it failed")
        XCTAssertTrue(start("apple", build: "1 c"))
    }

    func testAStartNobodyCouldJudgeIsNotMade() throws {
        setenv("SP_HOVER_OFF", "1", 1)
        XCTAssertFalse(start("apple"))
        logged("SP_HOVER_OFF")
        unsetenv("SP_HOVER_OFF")
        try fm.removeItem(at: home.appending(path: "Library"))
        XCTAssertFalse(start("apple"))
        logged("its state can't be written")
    }

    // MARK: The person's settings

    func testAChangedSettingIsToldAndCanBePutBack() throws {
        let before = try read()
        XCTAssertTrue(start("ab"))
        try write(before.replacingOccurrences(of: "\"7\"", with: "\"3\"").replacingOccurrences(of: "SET RenderScale \"0.9\"\n", with: "")
            .replacingOccurrences(of: "someone", with: "another"))
        playAndQuit()
        XCTAssertFalse(start("ab"))
        logged("which used it: CHANGED")
        logged("graphicsQuality 7 -> 3")
        logged("RenderScale 0.9 -> default")
        playAndQuit()
        XCTAssertTrue(start("ab"))
        logged("which didn't use it: unchanged")
        playAndQuit()

        XCTAssertFalse(start("restore"))
        logged("as before the first start that used it")
        let after = try read()
        XCTAssertTrue(after.contains("SET graphicsQuality \"7\""))
        XCTAssertTrue(after.contains("SET RenderScale \"0.9\""))
        XCTAssertTrue(after.contains("SET accountName \"another\""), "only graphics lines are put back")
        XCTAssertFalse(fm.fileExists(atPath: state().path))
        XCTAssertFalse(start("restore"))
        logged("no graphics settings are kept")
    }

    func testNoOtherLineIsKeptOrLogged() throws {
        XCTAssertTrue(start("ab"))
        try write("SET accountName \"another\"\nSET hwDetect \"1\"\n")
        playAndQuit()
        var said = log
        start("ab")
        said += log
        let kept = String(describing: try XCTUnwrap(NSDictionary(contentsOf: state())))
        for private_ in ["accountName", "someone", "another", "hwDetect"] {
            XCTAssertFalse(kept.contains(private_), "\(private_) is kept")
            XCTAssertFalse(said.contains { $0.contains(private_) }, "\(private_) is logged")
        }
    }

    func testTheHardwareQuestionKeepsTheSettingsOnlyInSuchAStart() {
        let ask = "This is other hardware than before. Use the default settings?"
        unsetenv("SP_GPU_IDENT_START")
        XCTAssertEqual(sp_alert_button(ask, nil, 2), 0)
        setenv("SP_GPU_IDENT_START", "apple", 1)
        defer { unsetenv("SP_GPU_IDENT_START") }
        XCTAssertEqual(sp_alert_button(ask, nil, 2), 1)
        XCTAssertEqual(sp_alert_button(nil, "하드웨어", 2), 1)
        XCTAssertEqual(sp_alert_button(ask, nil, 1), 0, "a question with one answer gets it")
        XCTAssertEqual(sp_alert_button("The game is already running.", "Quit?", 2), 0)
    }

    // MARK: The made-up accelerator

    func testTheAcceleratorAnswersAsTheRealOneDoes() throws {
        let tool = home.appending(path: "gpu")
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-O1", "-Wall", "-Werror", "-Wno-unused-function", "-fobjc-arc",
                             ClientAssemblyTests.repo.appending(path: "shims/ident/test/gpu.m").path,
                             "-framework", "Foundation", "-framework", "Metal", "-o", tool.path], mergingStderr: true)
        try TestShell.check("/usr/bin/env", ["SP_GPU_IDENT_START=apple", tool.path, "on"])
        for off in [["-u", "SP_GPU_IDENT_START"], ["SP_GPU_IDENT_START=0"]] {
            try TestShell.check("/usr/bin/env", off + [tool.path, "off"])
        }
    }
}

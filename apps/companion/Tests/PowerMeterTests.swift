import XCTest

/// The phone's power in the log (SP_POWER_METER): the launcher's side (apps/client/sppower.m) and the helper's loop
/// (apps/client/helper/Power.swift) as they ship, over their loopback connection, against a made-up diagnostics
/// relay (apps/client/powertest/main.swift, which has each situation). No device, no idevice, and no pairing record.
final class PowerMeterTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-power-\(getpid())")
    private static let tool = Result {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let client = ClientAssemblyTests.repo.appending(path: "apps/client")
        let object = scratch.appending(path: "sppower.o").path, tool = scratch.appending(path: "power")
        let target = ["-target", "arm64-apple-macos15.0"]
        try TestShell.check(ClientAssembly.xcrun, ["--sdk", "macosx", "clang"] + target + ["-fobjc-arc", "-O1", "-Wall", "-Werror", "-c",
                                                   client.appending(path: "sppower.m").path, "-o", object], mergingStderr: true)
        try TestShell.check(ClientAssembly.xcrun, ["--sdk", "macosx", "swiftc"] + target + ["-O", "-import-objc-header",
                                                   client.appending(path: "powertest/power.h").path,
                                                   client.appending(path: "powertest/main.swift").path,
                                                   client.appending(path: "helper/Power.swift").path, object, "-o", tool.path],
                            mergingStderr: true)
        return tool
    }

    /// Each has a connection and a relay of its own, and mostly waits for readings.
    private static let cases = SideBySide(["off", "play", "charging", "plugged", "no-telemetry", "pack",
                                            "reconnect", "gone", "back", "rejected", "no-record", "silent", "stop", "stop-stuck"]) {
        _ = try TestShell.check(tool.get().path, [$0], mergingStderr: true)
    }

    override class func tearDown() {
        cases.finish()
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    private func check(_ mode: String) throws {
        try Self.cases.result(mode)
    }

    func testOffItDoesNothing() throws { try check("off") }
    func testAWindowsAverage() throws { try check("play") }
    func testCharging() throws { try check("charging") }
    func testPluggedIn() throws { try check("plugged") }
    func testAPhoneWithoutTheSystemsLoad() throws { try check("no-telemetry") }
    func testTheTemperatureInThePack() throws { try check("pack") }
    func testTheRelayEndsAConnection() throws { try check("reconnect") }
    func testTheRelayIsGone() throws { try check("gone") }
    func testTheRelayComesBack() throws { try check("back") }
    func testARefusedPairingRecordIsAskedOnce() throws { try check("rejected") }
    func testNoPairingRecord() throws { try check("no-record") }
    func testReadingsStopComing() throws { try check("silent") }
    func testTheGameQuits() throws { try check("stop") }
    func testTheGameQuitsWhileTheRelayHangs() throws { try check("stop-stuck") }
}

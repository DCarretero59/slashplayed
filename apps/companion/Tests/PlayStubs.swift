import Foundation

// What Pipeline.swift needs of the app that the tests, which have no host app, leave out: Sparkle's
// updater, Setup Assistant, and usbmuxd (idevice), so no test reaches a real device.

@MainActor
final class Updater {
    static let shared = Updater()
    func busyChanged(_ busy: Bool) {}
}

enum Onboarding {
    static let isDone = true
}

enum Pairing {
    static let devicePath = "Library/sppairing.plist"

    /// Lockdown's figure for every device.
    nonisolated(unsafe) static var space: @Sendable () -> Int64? = { 900_000_000_000 }
    static func freeSpace(udid: String) -> Int64? { space() }

    /// A made-up record, copied as the real one is.
    static func send(to device: Device) async throws -> Int {
        let file = FileManager.default.temporaryDirectory.appending(path: "sp-play-pairing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("made up".utf8).write(to: file)
        try await device.copy(file, to: devicePath)
        return 7
    }

    static func clear(on device: Device) async throws {}
}

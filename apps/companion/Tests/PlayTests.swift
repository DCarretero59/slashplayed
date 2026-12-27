import XCTest

/// What Play asks a device and leaves on it (PlayHarness: the app's own Pipeline against a made-up device).
@MainActor
final class PlayTests: PlayHarness {
    /// A Play where nothing changed.
    func testAPlayWithNothingToDo() async throws {
        let first = try await play()
        XCTAssertNil(first.failure)
        let before = try files()
        let second = try await play()
        XCTAssertNil(second.failure)
        XCTAssertTrue(second.launched)
        XCTAssertEqual(second.calls.count, 21, second.calls.joined(separator: "\n"))
        XCTAssertEqual(try files(), before)
    }
}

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

    /// Two builds' .build.info can be the same size, so its date has to differ enough whatever fraction of a
    /// second the device's has: some rounded to just under the second it takes, and the old row stayed.
    func testBuildInfoIsReplacedWhateverItsDate() async throws {
        try await settle()
        let file = device("Documents/.build.info"), right = try Data(contentsOf: file)
        let old = Data(String(decoding: right, as: UTF8.self).replacingOccurrences(of: "1.15.1.100", with: "1.15.0.100").utf8)
        for ms in [2, 5, 9, 500] {
            try old.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_798_000_000 + Double(ms) / 1000)],
                                                  ofItemAtPath: file.path)
            let played = try await play()
            XCTAssertNil(played.failure)
            XCTAssertEqual(try Data(contentsOf: file), right, "\(ms) ms")
        }
    }

    /// A first Play: a device with nothing left to do.
    private func settle() async throws {
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
    }
}

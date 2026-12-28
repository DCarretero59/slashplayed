import XCTest

/// When Play waits for Battle.net to be done with the Mac's install (GameFiles.quietPeriod), and what it
/// sends after (PlayHarness).
@MainActor
final class QuietWaitTests: PlayHarness {
    private let archive = "Documents/Data/data/data.001"
    /// The quiet period here: a file is written now or this long ago, so nothing depends on how fast the test runs.
    private let hour: TimeInterval = 3600
    private var quiet: TimeInterval { hour + 60 }

    override func setUp() async throws {
        try await super.setUp()
        copying(true)
        try await settle()
        (GameFiles.quietPeriod, GameFiles.quietPoll) = (hour, .milliseconds(20))
    }

    private var waiting: Bool { pipeline.steps.contains { $0.state == .active && $0.title.hasPrefix("Waiting for Battle.net") } }

    /// Plays, running `meanwhile` once it waits; whether it waited.
    private func playWaiting(_ meanwhile: @escaping () throws -> Void = {}) async throws -> (played: Played, waited: Bool) {
        var waited = false
        let played = try await play(during: {
            while self.pipeline.isBusy, !waited {
                if self.waiting {
                    waited = true
                    try meanwhile()
                }
                try await Task.sleep(for: .milliseconds(2))
            }
        })
        return (played, waited)
    }

    /// Battle.net saving a .build.info that says what it did holds nothing.
    func testAPlayWithNothingToDoDoesntWait() async throws {
        let info = mac.appending(path: ".build.info")
        try write(info, data: Data(contentsOf: info), age: 0)
        let (played, waited) = try await playWaiting()
        XCTAssertFalse(waited)
        XCTAssertTrue(played.launched)
        XCTAssertEqual(try sent(played), [])
    }

    /// Nor does Battle.net writing a store that stays as it is on the device (the Mac's build isn't Blizzard's
    /// current one).
    func testAPlayThatCopiesNothingOfTheStoreDoesntWait() async throws {
        try publish(build: 2)
        try write("mac/Data/data/data.001", "half an update", age: 0)
        let (played, waited) = try await playWaiting()
        XCTAssertNil(played.failure)
        XCTAssertFalse(waited)
        XCTAssertTrue(played.launched)
        XCTAssertEqual(text(archive), "build 1 data/data.001")
        XCTAssertEqual(text("Library/spgames/spbuild-classic_era")?.contains("1.15.2.100"), true)
    }

    /// A changed store file waits, and what goes is what the Mac has once it's quiet, planned again.
    func testAStoreBeingWrittenIsWaitedForAndPlannedAgain() async throws {
        try write("mac/Data/data/data.001", "half", age: 0)
        let (played, waited) = try await playWaiting {
            // The one that ends the wait last.
            try self.write("mac/Data/data/data.002", "a new archive", age: self.quiet)
            try self.write("mac/Data/data/data.001", "the whole update", age: self.quiet)
        }
        XCTAssertNil(played.failure)
        XCTAssertTrue(waited)
        XCTAssertEqual(text(archive), "the whole update")
        XCTAssertEqual(text("Documents/Data/data/data.002"), "a new archive")
        XCTAssertEqual(played.count("copy to " + archive), 1)
        let firstPlay = try await play()
        XCTAssertEqual(try sent(firstPlay), [])
    }

    /// The install was quiet when Play began; Battle.net starts on it while the plan is made.
    func testAStoreThatStartsChangingDuringThePlanIsWaitedFor() async throws {
        try write("mac/Data/data/data.001", "an earlier update", age: quiet)
        let n = try XCTUnwrap(PlayTests.nothingToDo.firstIndex(of: "info files Documents -r")) + 1
        try before(call: n, "printf half > '\(mac.path)/Data/data/data.000'")
        let (played, waited) = try await playWaiting {
            XCTAssertNil(try? String(contentsOf: self.home.appending(path: "calls.log"), encoding: .utf8).range(of: "copy to"))
            try self.write("mac/Data/data/data.000", "all of it", age: self.quiet)
        }
        XCTAssertNil(played.failure)
        XCTAssertTrue(waited)
        XCTAssertEqual(text("Documents/Data/data/data.000"), "all of it")
        XCTAssertEqual(text(archive), "an earlier update")
    }

    /// An install that can't be planned from while Battle.net writes it (its .build.info gone for a moment).
    func testAPlanThatFailsOverAnUpdateIsMadeAgain() async throws {
        let info = mac.appending(path: ".build.info"), whole = try Data(contentsOf: info)
        try Data().write(to: info)
        let (played, waited) = try await playWaiting { try self.write(info, data: whole, age: self.quiet) }
        XCTAssertNil(played.failure)
        XCTAssertTrue(waited)
    }

    func testAClientStartedDuringTheWaitIsStoppedBeforeAnyWrite() async throws {
        try write("mac/Data/data/data.001", "an update", age: 0)
        let (played, waited) = try await playWaiting {
            try self.runClient()
            try self.write("mac/Data/data/data.001", "an update", age: self.quiet)
        }
        XCTAssertNil(played.failure)
        XCTAssertTrue(waited)
        let stopped = try XCTUnwrap(played.calls.firstIndex(of: "process signal"))
        XCTAssertFalse(played.calls[..<stopped].contains { $0.hasPrefix("copy to") })
        XCTAssertEqual(text(archive), "an update")
    }

    func testCancelDuringTheWaitSendsNothing() async throws {
        let before = try files(dates: true)
        try write("mac/Data/data/data.001", "an update", age: 0)
        let (played, waited) = try await playWaiting { self.pipeline.cancel() }
        XCTAssertTrue(waited)
        XCTAssertFalse(played.launched)
        XCTAssertEqual(played.failure?.hasPrefix("Cancelled"), true)
        XCTAssertEqual(try files(dates: true), before)
    }
}

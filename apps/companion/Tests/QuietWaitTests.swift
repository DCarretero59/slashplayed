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
        // An earlier delete list, left out of every listing: it's replaced without a wait too.
        try write(device("Library/spdelete.txt"), data: Data((archive + "\n").utf8))
        try short(1...100, "spdelete")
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

    /// Battle.net writing a store that's compacted for the device: the wait comes before the build, which
    /// reads all of it, and what's built and sent is the store as the wait left it.
    func testACompactedStoreIsBuiltAfterTheWait() async throws {
        try installOnMac([.classicEra, .anniversary], build: 1)
        let made = try SyntheticGameStore(root: root.appending(path: "made"), foreverBytes: 200_000, archiveCap: 100_000)
        /// The made-up store as the Mac's, its first archive big enough (and empty) for compacting to pay.
        func putOnMac(age: TimeInterval) throws {
            let data = mac.appending(path: "Data/data")
            try FileManager.default.removeItem(at: data)
            try FileManager.default.copyItem(at: made.data, to: data)
            let big = try FileHandle(forWritingTo: data.appending(path: "data.000"))
            try big.truncate(atOffset: 6_000_000_000)
            try big.close()
            let key = try XCTUnwrap(GameStore.installTable(mac).byProduct[Flavor.classicEra.product]?["Build Key"])
            let config = made.root.appending(path: "Data/" + GameFiles.configPath(try XCTUnwrap(made.buildKeys[SyntheticGameStore.forever])))
            try write(mac.appending(path: "Data/" + GameFiles.configPath(key)), data: Data(contentsOf: config), age: 90_000)
            for name in try FileManager.default.contentsOfDirectory(atPath: data.path) {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)],
                                                      ofItemAtPath: data.appending(path: name).path)
            }
        }
        try putOnMac(age: 0)
        try await openCompanion()
        var builtEarly = false
        let (played, waited) = try await playWaiting {
            builtEarly = try !FileManager.default.contentsOfDirectory(atPath: Paths.compactedStore.path).isEmpty
            try made.patch(bytes: 20_000)
            try putOnMac(age: self.quiet)
        }
        XCTAssertNil(played.failure)
        XCTAssertTrue(waited)
        XCTAssertFalse(builtEarly)
        XCTAssertTrue(played.launched)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: Paths.compactedStore.path).count, 1)
        XCTAssertEqual(try FakeDevice.unreadable(in: device("Documents/Data/data"), made, SyntheticGameStore.forever), 0)
        let again = try await play()
        XCTAssertEqual(try sent(again), [])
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

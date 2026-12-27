import XCTest

/// What Play asks a device and leaves on it (PlayHarness: the app's own Pipeline against a made-up device).
@MainActor
final class PlayTests: PlayHarness {
    /// A Play with nothing to do asks the device each question once and sends nothing. A call more here is
    /// 0.2 s more on every Play.
    func testAPlayWithNothingToDoAsksEachQuestionOnce() async throws {
        try await settle()
        let before = try files(dates: true)
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
        XCTAssertEqual(played.calls, Self.nothingToDo)
        XCTAssertEqual(try files(dates: true), before)
    }

    static let nothingToDo = [
        "list devices", "info apps", "copy from Library/spddi/version.txt", "info files Library -r",
        "copy from Library/spgames/spbuild-classic_era", "copy from Library/spgames/spsource-classic_era",
        "info processes", "info files Documents -r", "copy from Documents/.build.info", "info lockState",
    ]

    /// Each game more is its client's stamp and source, and nothing else.
    func testTwoGames() async throws {
        games([.classicEra, .anniversary])
        try installOnMac([.classicEra, .anniversary], build: 1)
        try await openCompanion()
        try await settle()
        let played = try await play()
        XCTAssertEqual(played.calls.count, Self.nothingToDo.count + 2, "\(played.calls)")
        XCTAssertEqual(try sent(played), [])
        XCTAssertEqual(try Data(contentsOf: device("Library/spgames/wow-anniversary")),
                       try Data(contentsOf: device("Library/spgames/wow-classic_era")))
    }

    /// "us" and "eu" make region files of one size, so only the date tells them apart.
    func testTheMacsRegionReachesTheDeviceOnce() async throws {
        try await settle()
        XCTAssertEqual(text("Library/spmacregion-classic_era")?.contains("|us|"), true)
        let size = text("Library/spmacregion-classic_era")?.count
        for region in ["eu", "us", "eu"] {
            try installOnMac([.classicEra], build: 1, region: region)
            _ = try await GameInstall.read()
            let firstPlay = try await play()
            XCTAssertNil(firstPlay.failure)
            XCTAssertEqual(text("Library/spmacregion-classic_era")?.contains("|\(region)|"), true, region)
            XCTAssertEqual(text("Library/spmacregion-classic_era")?.count, size)
            XCTAssertEqual(text("Documents/.build.info")?.contains("\(region)|1|"), true, region)
        }
        let secondPlay = try await play()
        XCTAssertEqual(try sent(secondPlay), [])
    }

    /// The file an earlier companion sent has the date it was sent, whatever it says: it's sent once more.
    func testAnEarlierCompanionsRegionFileIsReplaced() async throws {
        try await settle()
        let file = device("Library/spmacregion-classic_era"), right = try Data(contentsOf: file)
        try write(file, data: Data(String(decoding: right, as: UTF8.self).replacingOccurrences(of: "|us|", with: "|eu|").utf8), age: 60)
        let firstPlay = try await play()
        XCTAssertEqual(try sent(firstPlay), ["Library/spmacregion-classic_era"])
        XCTAssertEqual(try Data(contentsOf: file), right)
        let secondPlay = try await play()
        XCTAssertEqual(try sent(secondPlay), [])
    }

    func testAGamePatch() async throws {
        try await settle()
        let old = try Data(contentsOf: device("Library/spgames/wow-classic_era"))
        try publish(build: 2)
        let firstPlay = try await play()
        XCTAssertNil(firstPlay.failure)
        XCTAssertNotEqual(try Data(contentsOf: device("Library/spgames/wow-classic_era")), old)
        XCTAssertEqual(text("Library/spgames/spbuild-classic_era")?.contains("1.15.2.100"), true)
        XCTAssertEqual(text("Documents/.build.info")?.contains("1.15.2.100"), true)
        let secondPlay = try await play()
        XCTAssertEqual(try sent(secondPlay), [])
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

    /// Slashplayed deleted on the device, and its data with it.
    func testTheAppGoneFromTheDevice() async throws {
        try await settle()
        let before = try files()
        try FileManager.default.removeItem(at: device(""))
        try FileManager.default.removeItem(at: home.appending(path: "\(Self.phone)/app"))
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(played.count("install app"), 1)
        XCTAssertEqual(try Set(files().keys), Set(before.keys))
        let firstPlay = try await play()
        XCTAssertEqual(firstPlay.calls, Self.nothingToDo)
    }

    func testAnotherMacsInstallIsReplaced() async throws {
        try await settle()
        try "7".write(to: home.appending(path: "\(Self.phone)/app"), atomically: true, encoding: .utf8)
        let firstPlay = try await play()
        XCTAssertEqual(firstPlay.count("install app"), 1)
        let secondPlay = try await play()
        XCTAssertEqual(secondPlay.calls, Self.nothingToDo)
    }

    func testAProfileAboutToRunOut() async throws {
        try await settle()
        try Self.writeBuild(Device(name: "", udid: "", kind: .iPhone), expires: 3600)
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(played.count("install app"), 1)
        let firstPlay = try await play()
        XCTAssertEqual(firstPlay.calls, Self.nothingToDo)
    }

    /// The device was listed before the build, which can take minutes: it's looked for again after.
    func testADeviceUnpluggedDuringTheBuildIsWaitedFor() async throws {
        try await settle()
        try Self.writeBuild(Device(name: "", udid: "", kind: .iPhone), expires: 3600)
        let build = ClientBuild.assembler
        ClientBuild.assembler = {
            try await build($0, $1, $2)
            try await MainActor.run { try self.setConnected(false, Self.phone) }
        }
        let played = try await play(during: {
            for _ in 0..<2000 where !self.pipeline.steps.contains(where: { $0.id == .device && $0.state == .waitingOnUser }) {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(self.pipeline.steps.first { $0.id == .device }?.state, .waitingOnUser)
            try self.setConnected(true, Self.phone)
        })
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
    }

    // MARK: Copying

    func testCopyingOn() async throws {
        copying(true)
        try await settle()
        XCTAssertEqual(text("Documents/Data/data/data.001"), "build 1 data/data.001", pipeline.log.joined(separator: "\n"))
        let firstPlay = try await play()
        XCTAssertEqual(firstPlay.calls, Self.nothingToDo)

        // A patch, played on the Mac since: its files go, and the index it replaced is deleted.
        try publish(build: 2)
        try installOnMac([.classicEra], build: 2)
        try FileManager.default.removeItem(at: mac.appending(path: "Data/data/0000000005.idx"))
        try write("mac/Data/data/0000000006.idx", "newer index")
        let secondPlay = try await play()
        XCTAssertNil(secondPlay.failure)
        XCTAssertEqual(text("Documents/Data/data/data.001"), "build 2 data/data.001")
        XCTAssertEqual(text("Documents/Data/data/0000000006.idx"), "newer index")
        XCTAssertNil(text("Documents/Data/data/0000000005.idx"))
        XCTAssertNil(text("Library/spdelete.txt"))
        let thirdPlay = try await play()
        XCTAssertEqual(thirdPlay.calls, Self.nothingToDo)
    }

    /// A list an earlier Play sent, not yet acted on, names a file the Mac has again: it mustn't be deleted.
    func testAnOldDeleteListIsReplaced() async throws {
        copying(true)
        try await settle()
        try write(device("Library/spdelete.txt"), data: Data("Documents/Data/data/data.000\n".utf8))
        let firstPlay = try await play()
        XCTAssertEqual(try sent(firstPlay), ["Library/spdelete.txt"])
        XCTAssertEqual(text("Documents/Data/data/data.000"), "build 1 data/data.000")
        // An empty one says as little as none.
        try write(device("Library/spdelete.txt"), data: Data())
        let secondPlay = try await play()
        XCTAssertEqual(secondPlay.calls, Self.nothingToDo)
    }

    // MARK: What a stale answer would miss

    /// A client running at Play is stopped before anything is written, a patch's client included.
    func testARunningClientIsStoppedBeforeAnyWrite() async throws {
        try await settle()
        for patched in [false, true] {
            if patched { try publish(build: 2) }
            try runClient()
            let played = try await play()
            XCTAssertNil(played.failure)
            XCTAssertFalse(clientRuns)
            let stopped = try XCTUnwrap(played.calls.firstIndex(of: "process signal"))
            XCTAssertFalse(played.calls[..<stopped].contains { $0.hasPrefix("copy to") }, "\(played.calls)")
        }
    }

    /// A client that starts after Library was listed changes what's in it: once it's stopped, the listing is
    /// made again. Here the identity file goes meanwhile, which a stale one would say is there.
    func testLibraryIsListedAgainOnceAClientIsStopped() async throws {
        try await settle()
        let n = try XCTUnwrap(Self.nothingToDo.firstIndex(of: "info processes")) + 1
        try before(call: n, "echo 4321 > \(Self.phone)/pid; rm \(Self.phone)/data/Library/spidentity")
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(played.count("process signal"), 1)
        XCTAssertEqual(played.count("info files Library -r"), 2)
        XCTAssertNotNil(text("Library/spidentity"))
    }

    /// Past answerAge every question is asked again.
    func testAnswersRunOut() async throws {
        try await settle()
        Pipeline.answerAge = 0
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(played.count("list devices"), 2)
        XCTAssertEqual(played.count("info files Library -r"), 4)
        XCTAssertEqual(try sent(played), [])
    }

    /// Nothing one device answered is used for another.
    func testAnotherDeviceAtTheNextPlay() async throws {
        try await settle()
        let phone = try files(dates: true)
        try setConnected(false, Self.phone)
        try addDevice(Self.tablet, type: "iPad", model: "iPad16,3")
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(played.count("install app"), 1)
        XCTAssertEqual(try Set(files(on: Self.tablet).keys), Set(phone.keys.map { $0.replacingOccurrences(of: Self.phone, with: Self.tablet) }))
        XCTAssertEqual(try files(dates: true), phone)
        try setConnected(false, Self.tablet)
        try setConnected(true, Self.phone)
        let firstPlay = try await play()
        XCTAssertEqual(firstPlay.calls.filter { !$0.contains("spfree") && $0 != "info files Library" }, Self.nothingToDo)
    }

    // MARK: Failures

    /// A Play cut short at any device call, by a failure or a lost connection, leaves a device the next Play
    /// brings to the same place as one that wasn't. Every fifth call, or with TEST_RUNNER_SP_PLAY_EVERY_CALL=1
    /// each of them, both ways (a few minutes).
    func testAPlayCutShortAnywhereIsMadeGoodByTheNext() async throws {
        copying(true)
        try await settle()
        try publish(build: 2)
        try installOnMac([.classicEra], build: 2, region: "eu")
        try FileManager.default.removeItem(at: mac.appending(path: "Data/data/0000000005.idx"))
        try write("mac/Data/data/0000000006.idx", "newer index")
        _ = try await GameInstall.read()
        let phone = home.appending(path: Self.phone), kept = root.appending(path: "kept"), fm = FileManager.default
        try fm.copyItem(at: phone, to: kept)
        let whole = try await play()
        XCTAssertNil(whole.failure)
        let right = try files()
        let every = ProcessInfo.processInfo.environment["SP_PLAY_EVERY_CALL"] == "1"
        let texts = ["Connection interrupted", "Something else went wrong"]
        for (n, text) in (1...whole.calls.count).flatMap({ n in texts.map { (n, $0) } })
        where every || n % 5 == 0 && text == texts[n / 5 % 2] {
            try fm.removeItem(at: phone)
            try fm.copyItem(at: kept, to: phone)
            try fail(n...(n + 500), text)
            // Without the device from its first call, Play waits for it.
            if n == 1 { try fail(1...1, text) }
            _ = try await play()
            let next = try await play()
            XCTAssertNil(next.failure, "\(text) at \(whole.calls[n - 1])")
            XCTAssertTrue(next.launched)
            XCTAssertEqual(try files(), right, "\(text) at \(whole.calls[n - 1])")
        }
    }

    // MARK: Helpers

    /// A first Play: a device with nothing left to do.
    private func settle() async throws {
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
    }

    /// What a Play wrote to the device.
    private func sent(_ played: Played) throws -> [String] {
        XCTAssertNil(played.failure)
        return played.calls.filter { $0.hasPrefix("copy to ") }.map { String($0.dropFirst("copy to ".count)) }
    }
}

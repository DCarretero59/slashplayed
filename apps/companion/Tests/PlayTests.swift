import XCTest

/// What Play asks a device and leaves on it (PlayHarness: the app's own Pipeline against a made-up device).
@MainActor
final class PlayTests: PlayHarness {
    func testPlayReadsOnlyTheGameFilesFromDocuments() async throws {
        try await settle()
        let phone = Device(name: "", udid: Self.phone, kind: .iPhone)
        let store = ["Data/data/data.004", "Data/wow/0000000001.idx", "Data/indices/a.index", "Data/config/aa/bb/aabb"]
        let other = ["_classic_era_/Interface/AddOns/A/Part.lua", "_classic_era_/Logs/one.txt", "DataOld/a"]
        for path in store + other + ["_forever_/.flavor.info"] {
            try write(device("Documents/\(path)"), data: Data("made up".utf8))
        }
        let all = try await phone.files(in: "Documents", recursive: true)
        let game = try await GameFiles.gameDocuments(on: phone)
        for path in other {
            XCTAssertNotNil(all[path], path)
            XCTAssertNil(game[path], path)
        }
        for path in store + [".build.info", "_classic_era_/.flavor.info", "_forever_/.flavor.info"] {
            XCTAssertNotNil(all[path], path)
            XCTAssertEqual(game[path]?.size, all[path]?.size, path)
            XCTAssertEqual(game[path]?.date, all[path]?.date, path)
        }
    }

    /// A Play with nothing to do asks the device each question once and sends an empty delete list. A call more here is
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
        "info processes", "info files Documents -r", "info files Library", "copy from Documents/.build.info",
        sendsList, "info lockState",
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
        XCTAssertEqual(firstPlay.calls, Self.nothingToDo)
        XCTAssertEqual(text("Documents/Data/data/data.000"), "build 1 data/data.000")
    }

    /// Battle.net saving an archive while devicectl reads it, the last time in the same second: the device has the
    /// file half written, with the size and second of the whole one, which devicectl then skips. An empty file sent
    /// first has it copied, in the same Play, or in the next whichever of the two stops. The other archive, changed
    /// too, goes once.
    func testAnArchiveSavedTwiceInASecondIsSentAgain() async throws {
        copying(true)
        try await settle()
        for name in ["data.000", "data.001"] { try write("mac/Data/data/" + name, "an update", age: 86_000) }
        try keepPhone()
        let archive = "copy to Documents/Data/data/data.000", other = "copy to Documents/Data/data/data.001"
        let source = mac.appending(path: "Data/data/data.000"), kept = root.appending(path: "archive")
        try FileManager.default.copyItem(at: source, to: kept)
        let saved = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date)
        let plain = try await play()
        XCTAssertEqual(plain.calls.filter { $0 == archive }.count, 1)
        let n = try XCTUnwrap(plain.calls.firstIndex(of: archive)) + 1
        func save(_ text: String, call: Int, at seconds: Double) throws {
            let ns = (Int(saved.timeIntervalSince1970) + 6000) * 1_000_000_000 + Int(seconds * 1e9)
            try before(call: call, "/usr/bin/python3 -c \"import os;p='\(source.path)';open(p,'w').write('\(text)');os.utime(p,ns=(\(ns),\(ns)))\"")
        }
        func start(failing: ClosedRange<Int>? = nil) async throws -> Played {
            try putPhoneBack()
            try FileManager.default.removeItem(at: source)
            try FileManager.default.copyItem(at: kept, to: source)
            try save("half", call: n, at: 0.1)
            try save("full", call: n + 1, at: 0.6)
            if let failing { try fail(failing, "Something else went wrong") }
            return try await play()
        }
        let played = try await start()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
        XCTAssertEqual(played.calls.filter { $0.hasPrefix("copy to") },
                       ["copy to Library/spcopying.txt", archive, other, archive, archive, Self.sendsList, "copy to Library/spcopying.txt"])
        XCTAssertEqual(text("Documents/Data/data/data.000"), "full")
        let right = try files()
        let nothing = try await play()
        XCTAssertEqual(try sent(nothing), [])

        let last = try XCTUnwrap(played.calls.lastIndex(of: archive)) + 1
        // From each call on; and only the empty file's three tries.
        for failing in [n + 1, last - 1, last, last + 1].map({ $0...($0 + 500) }) + [(last - 1)...(last + 1)] {
            let cut = try await start(failing: failing)
            XCTAssertNotNil(cut.failure, "\(failing)")
            XCTAssertFalse(cut.launched)
            XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying, "\(failing)")
            if failing.lowerBound == last { XCTAssertEqual(text("Documents/Data/data/data.000"), "") }
            let next = try await play()
            XCTAssertNil(next.failure, "\(failing)")
            XCTAssertTrue(next.launched)
            XCTAssertEqual(try files(), right, "\(failing)")
        }
    }

    /// The same between two Plays: the first copied the archive and stopped, and what it noted of the file sent
    /// (its date in full) tells the next that this isn't it.
    func testAnArchiveSavedAgainAfterACopyStoppedIsSentAgain() async throws {
        copying(true)
        try await settle()
        for name in ["data.000", "data.001"] { try write("mac/Data/data/" + name, "an update", age: 86_000) }
        try keepPhone()
        let archive = "copy to Documents/Data/data/data.000"
        let plain = try await play()
        let n = try XCTUnwrap(plain.calls.firstIndex(of: archive)) + 1
        try putPhoneBack()
        try fail((n + 1)...(n + 500), "Something else went wrong")
        let cut = try await play()
        XCTAssertNotNil(cut.failure)
        let source = mac.appending(path: "Data/data/data.000")
        let date = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date)
        try Data("AN UPDATE".utf8).write(to: source)
        try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(0.5)], ofItemAtPath: source.path)
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertEqual(next.calls.filter { $0 == archive }.count, 2)
        XCTAssertEqual(text("Documents/Data/data/data.000"), "AN UPDATE")
    }

    /// The same again, with a listing that leaves the archive out: its silence doesn't undo what the first Play noted.
    func testArchiveSameSecondAfterIncompleteListing() async throws {
        copying(true)
        try await settle()
        for name in ["data.000", "data.001"] { try write("mac/Data/data/" + name, "an update", age: 86_000) }
        let source = mac.appending(path: "Data/data/data.000")
        let date = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 - 86_000) + 0.1)
        func save(_ text: String, _ seconds: TimeInterval) throws {
            try Data(text.utf8).write(to: source)
            try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(seconds)], ofItemAtPath: source.path)
        }
        try save("an update", 0)
        let file = "Documents/Data/data/data.000", other = "copy to Documents/Data/data/data.001"
        let call = "copy to " + file
        try keepPhone()
        let plain = try await play()
        let n = try XCTUnwrap(plain.calls.firstIndex(of: call)) + 1

        /// The first Play, stopped once it has sent the archive, and what Battle.net and the listing then do.
        func stop(then text: String, _ seconds: TimeInterval) async throws {
            try putPhoneBack()
            try save("an update", 0)
            try fail((n + 1)...(n + 500), "Something else went wrong")
            let cut = try await play()
            XCTAssertNotNil(cut.failure)
            XCTAssertEqual(self.text(file), "an update")
            XCTAssertEqual(self.text(GameFiles.copyMarker), GameFiles.copyMarkerCopying)
            try save(text, seconds)
        }
        try await stop(then: "AN UPDATE", 0.5)
        try short(1...500, "Data/data/data.000")
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertTrue(next.launched)
        XCTAssertEqual(text(file), "AN UPDATE", "After resume: \(next.calls)")
        // The other, which that Play stopped on and the device lists as it was, goes once.
        XCTAssertEqual(next.calls.filter { $0 == call || $0 == other }, [call, call, other])
        let right = try files(), again = try await play()
        XCTAssertEqual(again.calls, Self.nothingToDo)
        XCTAssertEqual(text(file), "AN UPDATE", "After a complete listing: \(again.calls)")

        // Stopped at each of its calls, with the listing whole or short in the Play that finishes it.
        let first = try XCTUnwrap(next.calls.firstIndex(of: call)) + 1
        for failing in [first...(first + 500), (first + 1)...(first + 501), (first + 2)...(first + 502), first...(first + 2)] {
            for hidden in [false, true] {
                try await stop(then: "AN UPDATE", 0.5)
                try short(1...500, "Data/data/data.000")
                try fail(failing, "Something else went wrong")
                let cut = try await play(), what = "\(failing), hidden \(hidden)"
                XCTAssertNotNil(cut.failure, what)
                XCTAssertFalse(cut.launched, what)
                XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying, what)
                if hidden { try short(1...500, "Data/data/data.000") }
                let healed = try await play()
                XCTAssertNil(healed.failure, what)
                XCTAssertTrue(healed.launched, what)
                XCTAssertEqual(try files(), right, what)
            }
        }

        // Left out though it's the one sent: sent again, for nothing (devicectl skips it), with no empty file.
        try await stop(then: "an update", 0)
        try short(1...500, "Data/data/data.000")
        let same = try await play()
        XCTAssertNil(same.failure)
        XCTAssertEqual(same.count(call), 1)
        XCTAssertEqual(text(file), "an update")

        // Listed with another size, or changed by more than the second: devicectl sends it without help.
        for (text, seconds) in [("a longer update", 0.5), ("AN UPDATE", 100)] {
            try await stop(then: text, seconds)
            let plainly = try await play()
            XCTAssertNil(plainly.failure)
            XCTAssertEqual(plainly.count(call), 1, text)
            XCTAssertEqual(self.text(file), text)
        }
    }

    /// The first copy of a store, which the device's listing has nothing of, sends each file once.
    func testAFirstCopySendsEachFileOnce() async throws {
        copying(true)
        let played = try await play()
        XCTAssertNil(played.failure)
        let store = played.calls.filter { $0.hasPrefix("copy to Documents/Data/data/") }
        XCTAssertEqual(store.sorted(), ["0000000005.idx", "data.000", "data.001"].map { "copy to Documents/Data/data/" + $0 })
    }

    // MARK: A delete list no listing mentions

    private var archive: String { "Documents/Data/data/data.000" }

    /// A list from before, naming an archive the Mac has too, that the next Play's listings all leave out.
    private func hidePendingList() throws {
        try write(device("Library/spdelete.txt"), data: Data((archive + "\n").utf8))
        try short(1...100, "spdelete")
    }

    func testBothLibraryListsOmitTheSamePendingDelete() async throws {
        copying(true)
        try await settle()
        let archive = "Documents/Data/data/data.000"
        XCTAssertEqual(text(archive), "build 1 data/data.000")
        try write(device("Library/spdelete.txt"), data: Data((archive + "\n").utf8))
        try short(1...100, "spdelete")
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
        XCTAssertEqual(text(archive), "build 1 data/data.000")
    }

    /// Play after Play, with copying on and off, and at no more calls than any other.
    func testAHiddenListIsReplacedAtEveryPlay() async throws {
        for on in [true, false] {
            copying(on)
            try await settle()
            // With copying off, what an earlier copy left.
            try write(device(archive), data: Data("build 1 data/data.000".utf8), age: 90_000)
            for _ in 0..<3 {
                try hidePendingList()
                let played = try await play()
                XCTAssertEqual(played.calls, Self.nothingToDo)
                XCTAssertTrue(played.launched)
                XCTAssertEqual(text(archive), "build 1 data/data.000")
            }
        }
    }

    /// What the plan does want deleted goes, and what only the hidden list names stays.
    func testAHiddenListGivesWayToThePlans() async throws {
        copying(true)
        try await settle()
        try publish(build: 2)
        try installOnMac([.classicEra], build: 2)
        try FileManager.default.removeItem(at: mac.appending(path: "Data/data/0000000005.idx"))
        try write("mac/Data/data/0000000006.idx", "newer index")
        try hidePendingList()
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
        XCTAssertNil(text("Documents/Data/data/0000000005.idx"))
        XCTAssertEqual(text(archive), "build 2 data/data.000")
    }

    private let good = "Documents/Data/data/0000000005.idx", stale = "Documents/Data/data/0000000004.idx"

    /// The next Play has an old index to delete, and the device a list from before, as long as its own, that names
    /// the current index instead (and no listing shows).
    private func hideListOfTheSameSize() throws {
        try write(device(stale), data: Data("old index".utf8), age: 180_000)
        try write(device("Library/spdelete.txt"), data: Data((good + "\n").utf8), age: 90_000)
        try short(1...100, "spdelete")
    }

    /// devicectl skips a copy of the same size and date as the file there. So what's there is given the date of what's
    /// sent just before each copy of the list in turn, and of both: only their sizes can tell them apart.
    func testDeleteListWithSameSizeAndTime() async throws {
        copying(true)
        try await settle()
        let list = GameFiles.stagingFolder.appending(path: "spdelete.txt"), empty = GameFiles.stagingFolder.appending(path: "spdelete-empty.txt")
        let there = device("Library/spdelete.txt"), beforeText = try XCTUnwrap(text(good))
        try keepPhone()
        try hideListOfTheSameSize()
        let plain = try await play()
        XCTAssertEqual(plain.calls.count, Self.nothingToDo.count + 1, "\(plain.calls)")
        let first = try XCTUnwrap(plain.calls.firstIndex(of: Self.sendsList)) + 1
        for sends in [first...first, first + 1...first + 1, first...first + 1] {
            try putPhoneBack()
            try hideListOfTheSameSize()
            for n in sends {
                let source = n == first ? empty : list
                // The sizes of what's there and what's sent, once their dates are the same.
                try before(call: n, "/usr/bin/touch -r '\(source.path)' '\(there.path)'; /usr/bin/stat -f '%m %z' '\(there.path)' '\(source.path)' > met-\(n)")
            }
            let result = try await play()
            XCTAssertNil(result.failure)
            XCTAssertTrue(result.launched)
            XCTAssertEqual(result.calls, plain.calls)
            for n in sends {
                let met = try String(contentsOf: home.appending(path: "met-\(n)"), encoding: .utf8).split(separator: "\n").map { $0.split(separator: " ") }
                XCTAssertEqual(met.count, 2)
                XCTAssertEqual(met.first?.first, met.last?.first, "the dates at call \(n)")
                XCTAssertNotEqual(met.first?.last, met.last?.last, "the sizes at call \(n)")
            }
            XCTAssertEqual(try String(contentsOf: list, encoding: .utf8), stale + "\n")
            XCTAssertEqual(text(good), beforeText, "\(sends)")
            XCTAssertNil(text(stale), "\(sends)")
        }
        // Whatever number of copies there are, the list that's there has the new one's date at each.
        for n in first...first + 1 {
            try putPhoneBack()
            try hideListOfTheSameSize()
            try before(call: n, "/usr/bin/touch -r '\(list.path)' '\(there.path)'")
            try await play()
            XCTAssertEqual(text(good), beforeText, "call \(n)")
            XCTAssertNil(text(stale), "call \(n)")
        }
    }

    /// Stopped at either copy of the list or between them, Play doesn't launch, and the next one puts it right. What
    /// Slashplayed opened on the device itself does meanwhile: only when the first copy failed is the old list still
    /// there to act on.
    func testAListCutShortAtEitherCopy() async throws {
        copying(true)
        try await settle()
        let beforeText = try XCTUnwrap(text(good)), fm = FileManager.default
        let first = try XCTUnwrap(Self.nothingToDo.firstIndex(of: Self.sendsList)) + 1
        let phone = home.appending(path: Self.phone), stopped = root.appending(path: "stopped")
        try keepPhone()
        // Three tries is all a call gets (Device.retrying), so the third case has only the first copy fail.
        for (what, faults) in [("first", first...500), ("second", first + 1...500), ("first alone", first...first + 2), ("between", nil)] as [(String, ClosedRange<Int>?)] {
            for text in ["Something else went wrong", "Connection interrupted"] where text.hasPrefix("S") || faults?.upperBound == 500 {
                try putPhoneBack()
                try hideListOfTheSameSize()
                let played: Played
                if let faults {
                    try fail(faults, text)
                    played = try await play()
                    XCTAssertNotNil(played.failure, what)
                } else {
                    // Stopped once the first copy is done, before the second does anything.
                    try before(call: first + 1, "touch reached; sleep 1")
                    played = try await play(during: {
                        for _ in 0..<2000 where !fm.fileExists(atPath: self.home.appending(path: "reached").path) {
                            try await Task.sleep(for: .milliseconds(2))
                        }
                        self.pipeline.cancel()
                    })
                }
                XCTAssertFalse(played.launched, what)
                let left = what.hasPrefix("first")
                XCTAssertEqual(self.text("Library/spdelete.txt"), left ? good + "\n" : "", what)
                try? fm.removeItem(at: stopped)
                try fm.copyItem(at: phone, to: stopped)
                for opened in [false, true] {
                    try fm.removeItem(at: phone)
                    try fm.copyItem(at: stopped, to: phone)
                    if opened {
                        try openOnPhone()
                        XCTAssertEqual(self.text(good), left ? nil : beforeText, what)
                        XCTAssertNotNil(self.text(stale), what)
                    }
                    try short(1...100, "spdelete")
                    let next = try await play()
                    XCTAssertNil(next.failure, what)
                    XCTAssertTrue(next.launched, what)
                    XCTAssertEqual(self.text(good), beforeText, what)
                    XCTAssertNil(self.text(stale), what)
                }
            }
        }
    }

    /// A copy of the list that's tried again is done before the next one starts.
    func testAListTriedAgainKeepsItsOrder() async throws {
        copying(true)
        try await settle()
        let beforeText = try XCTUnwrap(text(good))
        let first = try XCTUnwrap(Self.nothingToDo.firstIndex(of: Self.sendsList)) + 1
        try keepPhone()
        for n in first...first + 1 {
            for text in ["Something else went wrong", "Connection interrupted"] {
                try putPhoneBack()
                try hideListOfTheSameSize()
                try fail(n...n, text)
                let played = try await play()
                XCTAssertNil(played.failure)
                XCTAssertTrue(played.launched)
                XCTAssertEqual(played.count(Self.sendsList), 3)
                XCTAssertEqual(self.text(good), beforeText)
                XCTAssertNil(self.text(stale))
            }
        }
    }

    /// The device refuses the list, or goes while it's sent: nothing starts, and there's nothing to retry but Play.
    func testAListThatCantBeSentStopsPlay() async throws {
        copying(true)
        try await settle()
        let n = try XCTUnwrap(Self.nothingToDo.firstIndex(of: Self.sendsList)) + 1
        for text in ["Something else went wrong", "Connection interrupted"] {
            try hidePendingList()
            try fail(n...n + 500, text)
            let played = try await play()
            XCTAssertNotNil(played.failure, text)
            XCTAssertFalse(played.launched, text)
            XCTAssertFalse(pipeline.canRetryLaunch, text)
            pipeline.retryLaunch()
            XCTAssertFalse(pipeline.isBusy, text)
            XCTAssertEqual(self.text("Library/spdelete.txt"), archive + "\n", text)
            try short(1...100, "spdelete")
            let next = try await play()
            XCTAssertNil(next.failure, text)
            XCTAssertTrue(next.launched, text)
            XCTAssertEqual(self.text(archive), "build 1 data/data.000", text)
        }
    }

    /// A Play that stops at any call, and the one after it, with the list hidden from both.
    func testAHiddenListAndAPlayCutShortAnywhere() async throws {
        copying(true)
        try await settle()
        try keepPhone()
        for n in 1...Self.nothingToDo.count {
            try putPhoneBack()
            try hidePendingList()
            // Without the device from its first question, or the one that proves it's still there, Play waits for it.
            try fail(n...(n <= 2 ? n : n + 500), "Something else went wrong")
            try await play()
            XCTAssertEqual(text(archive), "build 1 data/data.000", Self.nothingToDo[n - 1])
            try short(1...100, "spdelete")
            let next = try await play()
            XCTAssertNil(next.failure, Self.nothingToDo[n - 1])
            XCTAssertTrue(next.launched, Self.nothingToDo[n - 1])
            XCTAssertEqual(text(archive), "build 1 data/data.000", Self.nothingToDo[n - 1])
        }
    }

    /// The actions that copy without playing leave an empty list for the next start on the device itself, and
    /// Retry Launch starts after a Play that sent its own.
    func testAHiddenListIsReplacedWithoutPlayToo() async throws {
        copying(true)
        try await settle()
        let phone = try XCTUnwrap(pipeline.devices.first { $0.udid == Self.phone })
        for action: (Pipeline) -> Void in [{ $0.copyGameFiles() }, { $0.installForSetup(on: phone) }] {
            try hidePendingList()
            let played = try await play(action)
            XCTAssertNil(played.failure)
            XCTAssertFalse(played.launched)
            XCTAssertEqual(text("Library/spdelete.txt"), "")
        }
        try hidePendingList()
        try fail(Self.nothingToDo.count + 1...500, "Something else went wrong")  // the launch
        let failed = try await play()
        XCTAssertNotNil(failed.failure)
        XCTAssertTrue(pipeline.canRetryLaunch)
        XCTAssertEqual(text("Library/spdelete.txt"), "")
        let retried = try await play { $0.retryLaunch() }
        XCTAssertNil(retried.failure)
        XCTAssertTrue(retried.launched)
        XCTAssertEqual(text(archive), "build 1 data/data.000")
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

    /// What else changes the device while Play asks about it (another Mac's companion, the game, a person):
    /// what's changed before Play's last question about it is made good by that Play, and what's changed after,
    /// by the next one.
    func testWhateverElseChangesTheDeviceIsMadeGood() async throws {
        copying(true)
        try FileManager.default.removeItem(at: device("Library/spidentity"))  // this Mac's own, not the made-up one
        try await settle()
        let right = try files()
        try keepPhone()
        let library = "\(Self.phone)/data/Library", documents = "\(Self.phone)/data/Documents"
        let edit = { (file: String, from: String, to: String) in "sed -i '' 's/\(from)/\(to)/' \(file)" }
        let changes = [
            ("the identity file gone", "info files Library", "rm \(library)/spidentity"),
            ("another region", "info files Library", edit(library + "/spmacregion-classic_era", "|us|", "|eu|")),
            ("a delete list", "info files Library", "echo Documents/Data/data/data.000 > \(library)/spdelete.txt"),
            ("a copy begun", "info files Library", "echo copying > \(library)/spcopying.txt"),
            ("an older row", "info files Documents -r", edit(documents + "/.build.info", "1.15.1.100", "1.15.0.100")),
            ("a store file changed", "info files Documents -r", "echo other > \(documents)/Data/data/data.001"),
            ("a client half copied", "info files Library -r", ": > \(library)/spgames/spbuild-classic_era"),
            ("the clients gone", "info files Library -r", "rm -r \(library)/spgames"),
        ]
        for (what, question, script) in changes {
            try putPhoneBack()
            try before(call: XCTUnwrap(Self.nothingToDo.firstIndex(of: question)) + 1, script)
            let played = try await play()
            XCTAssertNil(played.failure, what)
            XCTAssertTrue(played.launched, what)
            XCTAssertEqual(played.count("install app"), 0, what)
            XCTAssertEqual(try files(), right, "\(what): \(played.calls)")
        }
        // All of them, once Play has asked its last question.
        try putPhoneBack()
        try before(call: Self.nothingToDo.count, changes.map(\.2).joined(separator: "\n"))
        try await play()
        XCTAssertNotEqual(try files(), right)
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertTrue(next.launched)
        XCTAssertEqual(try files(), right)
    }

    /// Once anything is sent, the login files go by a listing made after it.
    func testTheIdentityFileGoneDuringACopyIsSentAgain() async throws {
        try await settle()
        try installOnMac([.classicEra], build: 1, region: "eu")
        _ = try await GameInstall.read()
        try before(call: Self.nothingToDo.count, "rm \(Self.phone)/data/Library/spidentity")  // the copy, before the lock
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(try sent(played).last, "Library/spidentity")
        XCTAssertNotNil(text("Library/spidentity"))
    }

    /// devicectl can leave files out of a listing without an error. Play asks once more, so a client or a pairing
    /// record isn't sent again over the one that's there.
    func testAListingCutShortIsAskedForAgain() async throws {
        try await settle()
        for listing in ["info files Library -r", "info files Library"] {
            let i = try XCTUnwrap(Self.nothingToDo.firstIndex(of: listing))
            for what in ["none", "empty", "sp"] {
                try short(i + 1...i + 1, what)
                let played = try await play()
                var calls = Self.nothingToDo
                calls.insert(listing, at: i)
                XCTAssertEqual(played.calls, calls, what)
                XCTAssertTrue(played.launched)
            }
        }
    }

    /// Still cut short, Play goes on with what it has, and an earlier delete list is replaced as ever: a file the
    /// Mac has again is never deleted.
    func testAListingThatStaysCutShortSkipsNothing() async throws {
        copying(true)
        try await settle()
        try keepPhone()
        let i = try XCTUnwrap(Self.nothingToDo.firstIndex(of: "info files Library")) + 1
        for what in ["none", "empty", "spdelete"] {
            try putPhoneBack()
            try write(device("Library/spdelete.txt"), data: Data("Documents/Data/data/data.000\n".utf8))
            try short(i...i + 1, what)
            let played = try await play()
            XCTAssertNil(played.failure)
            XCTAssertEqual(Array(played.calls.prefix(i + 1)), Self.nothingToDo.prefix(i) + ["info files Library"], what)
            XCTAssertEqual(played.count(Self.sendsList), 1, what)
            XCTAssertEqual(text("Documents/Data/data/data.000"), "build 1 data/data.000", what)
        }
    }

    /// Unplugged since Play found it, before the question that goes by that: it's waited for, as ever.
    func testADeviceUnpluggedSincePlayFoundItIsWaitedFor() async throws {
        try await settle()
        try before(call: 2, "mv \(Self.phone)/device.json \(Self.phone)/away")
        let played = try await play(during: {
            for _ in 0..<2000 where !self.pipeline.steps.contains(where: { $0.id == .device && $0.state == .waitingOnUser }) {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(self.pipeline.steps.first { $0.id == .device }?.state, .waitingOnUser)
            try self.setConnected(true, Self.phone)
        })
        XCTAssertNil(played.failure)
        XCTAssertTrue(played.launched)
        XCTAssertEqual(try sent(played), [])
    }

    /// Play pressed twice is one Play, and two companions playing at once leave a device the next Play brings
    /// to the right place.
    func testTwoPlaysAtOnce() async throws {
        copying(true)
        try await settle()
        try keepPhone()
        let once = try await play { $0.play(); $0.play() }
        XCTAssertEqual(once.calls, Self.nothingToDo)
        try publish(build: 2)
        try installOnMac([.classicEra], build: 2, region: "eu")
        _ = try await GameInstall.read()
        try await play()
        let right = try files()
        try putPhoneBack()
        let other = Pipeline(watching: false)
        await other.refreshDevices()
        try await play { $0.play(); other.play() }
        while other.isBusy { try await Task.sleep(for: .milliseconds(5)) }
        let played = try await play()
        XCTAssertNil(played.failure)
        XCTAssertEqual(try files(), right)
    }

    /// Every region and language gives its region file its own date, which is what tells them apart.
    func testRegionFilesNeverShareADate() {
        let texts = ["us", "eu", "kr", "tw", "cn", "xx"].flatMap { region in
            ["enUS", "enGB", "deDE", "esES", "esMX", "frFR", "itIT", "koKR", "ptBR", "ruRU", "zhCN", "zhTW"].flatMap { language in
                Flavor.allCases.map { GameFiles.macRegion($0.product, row: ["Branch": region, "Tags": "OSX \(region) \(language) text?"]) }
            }
        }
        XCTAssertEqual(Set(texts.map(GameFiles.contentDate)).count, Set(texts).count)
        XCTAssertEqual(Set(texts).count, 6 * 12 * Flavor.allCases.count)
    }

    /// The headset pairs itself, so its Library is listed for the clients alone: no fewer files, no more questions.
    func testTheHeadsetAsksTheSame() async throws {
        try setConnected(false, Self.phone)
        let headset = "FAKE-HEADSET-\(getpid())"
        try addDevice(headset, type: "realityDevice", model: "RealityDevice17,1", platform: "visionOS")
        games([.classicEra], on: headset)
        try FileManager.default.copyItem(at: root.appending(path: "resources/ios"), to: root.appending(path: "resources/xros"))
        try FileManager.default.copyItem(at: root.appending(path: "images/iOS_DDI"), to: root.appending(path: "images/xrOS_DDI"))
        try Self.writeBuild(Device(name: "", udid: headset, kind: .headset))
        try await openCompanion()
        let first = try await play()
        XCTAssertNil(first.failure)
        let i = try XCTUnwrap(Self.nothingToDo.firstIndex(of: "info files Library -r"))
        for what in [nil, "none", "sp"] {
            if let what { try short(i + 1...i + 1, what) }
            let played = try await play()
            var calls = Self.nothingToDo
            if what != nil { calls.insert("info files Library -r", at: i) }
            XCTAssertEqual(played.calls, calls)
            XCTAssertTrue(played.launched)
        }
        // A delete list its listings leave out is replaced there too.
        try write(device(archive, on: headset), data: Data("archive".utf8))
        try write(device("Library/spdelete.txt", on: headset), data: Data((archive + "\n").utf8))
        try short(1...100, "spdelete")
        let played = try await play()
        XCTAssertEqual(played.calls, Self.nothingToDo)
        XCTAssertTrue(played.launched)
        XCTAssertEqual(text(archive, on: headset), "archive")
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
        // The free space is read for the window when the device changes: a listing and its file.
        XCTAssertEqual(firstPlay.calls.filter { !$0.contains("spfree") && $0 != "info files Library" }, Self.nothingToDo.filter { $0 != "info files Library" })
        XCTAssertEqual(try sent(firstPlay), [])
    }

    // MARK: The player's settings

    /// A listing that leaves out a game's Config.wtf, once or every time, never has it replaced: with copying on and
    /// off, a patch half written on the Mac, and by the actions that send every game's files.
    func testAConfigNoListingMentionsIsKept() async throws {
        let both: [Flavor] = [.classicEra, .anniversary]
        games(both)
        try installOnMac(both, build: 1)
        let mine = "SET portal \"us\"\nSET textLocale \"enUS\"\nSET audioLocale \"enUS\"\nSET graphicsQuality \"7\"\n"
        for patching in [false, true] {
            if patching {
                try publish(build: 2)
                try write("mac/Data/data/data.001", "half an update", age: 0)
            }
            for on in [true, false] {
                copying(on)
                try await openCompanion()
                try await settle()
                let phone = try XCTUnwrap(pipeline.devices.first { $0.udid == Self.phone })
                let first = try XCTUnwrap(Self.nothingToDo.firstIndex(of: "info files Documents -r")) + 1
                let actions: [(String, (Pipeline) -> Void)] = [("Play", { $0.play() }), ("Copy Game Files", { $0.copyGameFiles() }), ("setup", { $0.installForSetup(on: phone) })]
                for (action, run) in actions where action != "Copy Game Files" || on {
                    // Its call of a Play with nothing to do is within these whatever the action asks first.
                    for calls in [first...first + 6, 1...500] {
                        for game in both { try write(device("Documents/\(game.folder)/WTF/Config.wtf"), data: Data(mine.utf8), age: 60) }
                        try short(calls, "_")
                        let played = try await play(run)
                        let what = "\(action), copying \(on), patching \(patching), calls \(calls)"
                        XCTAssertNil(played.failure, what)
                        XCTAssertEqual(played.launched, action == "Play", what)
                        XCTAssertFalse(played.calls.contains { $0.contains("Config.wtf") }, what)
                        for game in both { XCTAssertEqual(text("Documents/\(game.folder)/WTF/Config.wtf"), mine, "\(game) \(what)") }
                    }
                }
            }
        }
    }

    /// A game new to the device still gets its first Config.wtf in the Mac's region and languages, from the launcher:
    /// Play sends none, and what it does send makes the launcher write the file the companion used to.
    func testANewGameGetsItsFirstConfigFromWhatPlaySends() async throws {
        try keepPhone()
        for (region, tags, config) in [
            ("us", "OSX x86_64 US? enUS speech?:OSX x86_64 US? enUS text?", ["us", "enUS", "enUS"]),
            ("eu", "OSX x86_64 EU? acct-FRA? geoip-FR? frFR speech?:OSX x86_64 EU? acct-FRA? geoip-FR? frFR text?", ["eu", "frFR", "frFR"]),
            ("eu", "OSX x86_64 EU? deDE speech?:OSX x86_64 EU? enGB text?", ["eu", "enUS", "deDE"]),
            ("kr", "OSX x86_64 KR?", ["kr", "koKR", "koKR"]),
            ("tw", "OSX x86_64 TW?", ["tw", "zhTW", "zhTW"]),
        ] {
            try installOnMac([.classicEra], build: 1, region: region)
            let table = try String(contentsOf: mac.appending(path: ".build.info"), encoding: .utf8)
            try write("mac/.build.info", table.replacingOccurrences(of: "OSX \(region) enUS text?", with: tags))
            for on in [true, false] {
                try putPhoneBack()
                copying(on)
                try await openCompanion()
                let played = try await play()
                let what = "\(tags), copying \(on)"
                XCTAssertNil(played.failure, what)
                XCTAssertTrue(played.launched, what)
                let file = "Documents/\(Flavor.classicEra.folder)/WTF/Config.wtf"
                XCTAssertNil(text(file), what)
                // launcher.m's sp_game_region_now and game_region, for a device in another region than the Mac's.
                let choice = sp_game_region(Flavor.classicEra.product, nil, text("Library/spmacregion-classic_era"), nil, "BR", ["pt-BR"])
                var problem: NSString?
                XCTAssertTrue(sp_config_transform_in_root(device("Documents").path, "classic_era", { text, existed, writeOut in
                    XCTAssertFalse(existed, what)
                    var set: NSArray?
                    let next = sp_config_with_region(existed ? text : nil, choice, &set)
                    writeOut.pointee = ObjCBool((set?.count ?? 0) > 0)
                    return next
                }, &problem), "\(what) \(problem ?? "")")
                XCTAssertEqual(text(file), "SET portal \"\(config[0])\"\nSET textLocale \"\(config[1])\"\nSET audioLocale \"\(config[2])\"\n", what)
            }
        }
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
        try keepPhone()
        let whole = try await play()
        XCTAssertNil(whole.failure)
        let right = try files()
        let every = ProcessInfo.processInfo.environment["SP_PLAY_EVERY_CALL"] == "1"
        let texts = ["Connection interrupted", "Something else went wrong"]
        for (n, text) in (1...whole.calls.count).flatMap({ n in texts.map { (n, $0) } })
        where every || n % 5 == 0 && text == texts[n / 5 % 2] {
            try putPhoneBack()
            try fail(n...(n + 500), text)
            // Without the device from its first question, or the one that proves it's still there, Play waits for it.
            if n <= 2 { try fail(n...n, text) }
            _ = try await play()
            let next = try await play()
            XCTAssertNil(next.failure, "\(text) at \(whole.calls[n - 1])")
            XCTAssertTrue(next.launched)
            XCTAssertEqual(try files(), right, "\(text) at \(whole.calls[n - 1])")
        }
    }
}

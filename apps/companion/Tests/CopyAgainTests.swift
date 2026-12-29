import SwiftUI
import XCTest

/// Settings > Games' Copy Everything Again (Pipeline.copyEverythingAgain): the device's store replaced by one packed
/// from nothing, whatever the files there look like, and finished by the next Play from wherever it stopped.
@MainActor
final class CopyAgainTests: PlayHarness {
    private let archive = "Documents/Data/data/data.001", settings = "Documents/_classic_era_/WTF/Config.wtf"
    /// What the game wrote into the store since the copy: an index newer than the Mac's, and an archive for it.
    private let written = ["Documents/Data/data/0000000009.idx", "Documents/Data/data/data.007", "Documents/Data/data/shmem"]
    private var phone: Device { Device(name: Self.phone, udid: Self.phone, kind: .iPhone) }
    private var journal: GameFiles.CopyJournal { GameFiles.CopyJournal.Store(udid: Self.phone).load() }
    /// The store and the CDN's files on the phone after a first copy.
    private var good: [String: String] = [:]

    override func setUp() async throws {
        try await super.setUp()
        let limits = (GameFiles.indexBatchFiles, GameFiles.indexBatchBytes, GameFiles.indexBatchLeast)
        addTeardownBlock { @MainActor in
            (GameFiles.indexBatchFiles, GameFiles.indexBatchBytes, GameFiles.indexBatchLeast) = limits
        }
        (GameFiles.indexBatchFiles, GameFiles.indexBatchLeast) = (10, 4)
        if Self.joined != nil { return }
        copying(true)
        try await settle()
        good = try data()
        XCTAssertGreaterThan(good.count, 5)
    }

    private func data() throws -> [String: String] { try files().filter { $0.key.hasPrefix("Documents/Data/") } }

    private func again() async throws -> Played {
        let phone = try XCTUnwrap(pipeline.devices.first { $0.udid == Self.phone })
        return try await play { $0.copyEverythingAgain(on: phone) }
    }

    /// Other bytes in each file of Data/, of the same size and date, which a listing can't tell from a good one.
    private func damageAll() throws {
        for path in good.keys {
            let url = device(path), date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate])
            try Data(Data(contentsOf: url).map { ~$0 }).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
    }

    private func gameWrites() throws {
        for path in written { try write(device(path), data: Data("the game's".utf8), age: 0) }
        try write(device(settings), data: Data("SET a".utf8), age: 0)
    }

    func testDamagedFilesThatLookRightAreReplaced() async throws {
        try damageAll()
        try gameWrites()
        let before = try data()
        // What there was: a copy leaves such a store as it is.
        let copied = try await play { $0.copyGameFiles() }
        XCTAssertNil(copied.failure)
        XCTAssertEqual(try data(), before)

        let played = try await again()
        XCTAssertNil(played.failure)
        XCTAssertFalse(played.launched)
        XCTAssertNil(journal.again)
        let to = played.calls.filter { $0.hasPrefix("copy to ") }
        let marker = "copy to " + GameFiles.copyMarker
        XCTAssertEqual(to.first { $0 == marker || $0.hasPrefix("copy to Documents/Data/") }, marker)
        XCTAssertEqual(to.last, marker)
        XCTAssertEqual(try XCTUnwrap(to.lastIndex(of: Self.sendsList)), to.count - 2)

        // The next sync's delete list replaces the last one before the launcher saw it.
        let next = try await play { $0.copyGameFiles() }
        XCTAssertNil(next.failure)
        XCTAssertFalse(next.calls.contains { $0.hasPrefix("copy to Documents/") }, "\(next.calls)")
        let launched = try await play()
        XCTAssertTrue(launched.launched)
        XCTAssertEqual(try data(), good)
        XCTAssertEqual(text(settings), "SET a")

        // What the game writes from now on is its own, by the same names too.
        try gameWrites()
        let after = try data(), last = try await play()
        XCTAssertTrue(last.launched)
        XCTAssertEqual(try sent(last), [])
        XCTAssertEqual(try data(), after)
        XCTAssertEqual(after.count, good.count + written.count)
    }

    /// Stopped before every call it makes: the phone starts a game only with the store it had or the whole new one,
    /// and a Play finishes the copy.
    func testStoppedAnywhereItIsFinishedByTheNextPlay() async throws {
        try damageAll()
        try gameWrites()
        let old = try data()
        try keepPhone()
        let calls = try await again().calls
        var stopped = 0
        // Every other one of its copies (testKilledAnywhereTheMarkerSaysSo has the rest), the last, and a question before them.
        let copies = calls.indices.filter { calls[$0].hasPrefix("copy to ") }
        for n in [5, copies.last! + 1] + stride(from: 0, to: copies.count - 1, by: 2).map({ copies[$0] + 1 }) {
            try putPhoneBack()
            GameFiles.CopyJournal.Store(udid: Self.phone).save(.init())
            try fail(n...(n + 500), "Something else went wrong")
            let played = try await again()
            XCTAssertNotNil(played.failure, "\(n)")
            stopped += 1
            XCTAssertNotNil(journal.again, "\(n)")
            let unfinished = text(GameFiles.copyMarker) == GameFiles.copyMarkerCopying
            if !unfinished { XCTAssertEqual(try data(), old, "\(n)") }
            // With copying turned off since, once the store has been touched.
            copying(!(unfinished && n % 2 == 0))
            let next = try await play()
            XCTAssertNil(next.failure, "\(n)")
            XCTAssertTrue(next.launched, "\(n)")
            XCTAssertEqual(try data(), good, "\(n)")
            XCTAssertNil(journal.again, "\(n)")
            copying(true)
        }
        XCTAssertGreaterThan(stopped, 6)
    }

    /// The companion killed, the phone opened, or both, just before each file: nothing says it's done before it is.
    func testKilledAnywhereTheMarkerSaysSo() async throws {
        try damageAll()
        try gameWrites()
        let old = try data()
        try keepPhone()
        let calls = try await again().calls
        let copies = calls.indices.filter { calls[$0].hasPrefix("copy to ") }
        for n in stride(from: 1, to: copies.count, by: 2).map({ copies[$0] }) + [copies.last!] {
            try putPhoneBack()
            GameFiles.CopyJournal.Store(udid: Self.phone).save(.init())
            try before(call: n + 1, "cp -Rp '\(Self.phone)' '\(root.path)/killed'")
            _ = try await again()
            // The phone as it was then, and what this Mac knew: no more than that it was asked.
            try FileManager.default.removeItem(at: home.appending(path: Self.phone))
            try FileManager.default.moveItem(at: root.appending(path: "killed"), to: home.appending(path: Self.phone))
            let unfinished = text(GameFiles.copyMarker) == GameFiles.copyMarkerCopying
            if !unfinished { XCTAssertEqual(try data(), old, calls[n]) }
            GameFiles.CopyJournal.Store(udid: Self.phone).save(.init(again: Date()))
            try? openOnPhone()
            let next = try await play()
            XCTAssertNil(next.failure, calls[n])
            XCTAssertEqual(try data(), good, calls[n])
        }
    }

    func testCancelledItIsFinishedByTheNextPlay() async throws {
        try damageAll()
        let played = try await play({ [phone] p in p.copyEverythingAgain(on: p.devices.first { $0.udid == phone.udid }!) }, during: {
            while self.pipeline.isBusy, self.text(GameFiles.copyMarker) != GameFiles.copyMarkerCopying { try await Task.sleep(for: .milliseconds(1)) }
            self.pipeline.cancel()
        })
        XCTAssertEqual(played.failure?.hasPrefix("Cancelled"), true)
        XCTAssertTrue(pipeline.copyingAgain(phone))
        try await openCompanion()
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertEqual(try data(), good)
        XCTAssertFalse(pipeline.copyingAgain(phone))
    }

    /// Asked for again after a stop, it goes on; what went already isn't sent twice.
    func testAskingAgainGoesOn() async throws {
        try damageAll()
        try keepPhone()
        let whole = try await again(), first = try XCTUnwrap(whole.calls.lastIndex { $0.hasPrefix("copy to Documents/Data/") }) + 1
        try putPhoneBack()
        try fail(first...(first + 500), "Something else went wrong")
        let stopped = try await again()
        XCTAssertNotNil(stopped.failure)
        let rest = try await again()
        XCTAssertNil(rest.failure)
        XCTAssertEqual(Set(rest.calls.filter { $0.hasPrefix("copy to Documents/Data/") }).count, 1, "\(rest.calls)")
        XCTAssertEqual(try data(), good)
    }

    /// A file still on the delete list, which the Mac's store has again as it was: it's sent, once, and stays.
    func testAFileThatWasToBeDeletedAndIsNeededAgain() async throws {
        let info = try XCTUnwrap(GameFiles.fileStamp(device(archive)))
        try write(device("Library/spdelete.txt"), data: Data((archive + "\n").utf8))
        GameFiles.CopyJournal.Store(udid: Self.phone).save(.init(leftovers: [archive: info]))
        let first = try await play()
        // The list there goes first, then this sync's.
        XCTAssertEqual(first.count(Self.sendsList), 2)
        XCTAssertEqual(Set(first.calls.filter { $0.hasPrefix("copy to ") && $0 != Self.sendsList }),
                       ["copy to " + archive, "copy to " + GameFiles.copyMarker])
        XCTAssertEqual(try data(), good)
        let second = try await play()
        XCTAssertEqual(try sent(second), [])
        XCTAssertEqual(try data(), good)
    }

    private func strange(_ what: String?) throws {
        let file = home.appending(path: "strange")
        if let what { try Data(what.utf8).write(to: file) } else { try FileManager.default.removeItem(at: file) }
    }

    /// devicectl cutting every file short, and saying it worked: it isn't done, and no game starts. It says so, the
    /// second time with a way out, and a Play finishes it once that's over.
    func testWhatDevicectlOnlySaysItDidIsntDone() async throws {
        try damageAll()
        try strange("stops halfway")
        for (n, played) in [try await again(), try await play()].enumerated() {
            XCTAssertFalse(played.launched)
            XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying)
            XCTAssertNotNil(journal.again)
            XCTAssertEqual(played.failure?.contains("Press Play: it copies"), true, played.failure ?? "it worked")
            XCTAssertEqual(played.failure?.contains("delete Slashplayed from the iPhone"), n == 1, played.failure ?? "")
        }
        try strange(nil)
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertTrue(next.launched)
        XCTAssertEqual(try data(), good)
        XCTAssertEqual(journal, .init(leftovers: journal.leftovers))
    }

    /// A devicectl that goes by the size alone, or lists dates it wasn't given, for good: one more Play at most, and
    /// every file is replaced. Without the empty files it would never be done, and no game would start again.
    func testADevicectlWithOtherDatesStillFinishes() async throws {
        try await damagedIndexes()
        for (what, plays) in [("gives its own date", 1), ("skips the same size", 2), ("gives an old date", 2)] {
            try damagedAgain()
            try strange(what)
            let first = try await again()
            XCTAssertEqual(first.failure == nil, plays == 1, "\(what): \(first.failure ?? "it worked")")
            if plays == 2 {
                XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying, what)
                // Only what's looked at by its date goes again: the store's files were seen empty before they went.
                XCTAssertFalse(journal.notShown.isEmpty, what)
                XCTAssertFalse(journal.notShown.contains { GameFiles.isStore($0) }, "\(what): \(journal.notShown)")
                // It's in the settings too: the companion may be opened again before that Play.
                try await openCompanion()
                let second = try await play()
                XCTAssertNil(second.failure, what)
                XCTAssertTrue(second.launched, what)
                XCTAssertEqual(second.calls.filter { $0.hasPrefix("copy to Documents/Data/data/data.") }, [], what)
            }
            try assertGood(what)
            try strange(nil)
        }
    }

    /// The store's files listed with other dates though they weren't emptied (theirs differed): the same.
    func testStoreFilesOfAnotherDateStillFinish() async throws {
        for path in good.keys where GameFiles.isStore(path) {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_100_000_000)], ofItemAtPath: device(path).path)
        }
        try strange("gives an old date")
        let first = try await again()
        XCTAssertNotNil(first.failure)
        XCTAssertTrue(journal.notShown.contains(archive))
        let second = try await play()
        XCTAssertNil(second.failure)
        XCTAssertTrue(second.launched)
        try assertGood("second")
    }

    /// A devicectl that leaves a file alone when an empty one is sent to it: found out at the store's first file, before
    /// any was replaced, so it's called off, and the games start with the store they had.
    func testADevicectlThatKeepsFilesIsCalledOff() async throws {
        try damageAll()
        try gameWrites()
        let old = try data()
        try keepPhone()
        try strange("keeps a file an empty one is sent to")
        // And with the word that it's called off not arriving at first: the next Play calls it off.
        let calls = try await again().calls
        for lost in [false, true] {
            try putPhoneBack()
            GameFiles.CopyJournal.Store(udid: Self.phone).save(.init())
            if lost { try fail(calls.count...(calls.count + 500), "Something else went wrong") }
            var played = try await again()
            if lost {
                XCTAssertNotNil(journal.again)
                XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying)
                try await openCompanion()
                played = try await play()
            }
            XCTAssertEqual(played.failure?.contains("its games start as before"), true, played.failure ?? "it worked")
            XCTAssertEqual(played.failure?.contains("delete Slashplayed from the iPhone"), true)
            XCTAssertNil(journal.again)
            XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerDone)
            let store = { (files: [String: String]) in files.filter { GameFiles.isStore($0.key) } }
            XCTAssertEqual(store(try data()), store(old))
            let next = try await play()
            XCTAssertNil(next.failure)
            XCTAssertTrue(next.launched)
            XCTAssertEqual(store(try data()), store(old), "what the game wrote stays")
        }
    }

    /// Called off only while the store is what it was.
    func testWhenItCanBeCalledOff() {
        let sent = GameFiles.Transfer.Stamp(size: 5, date: Date()), other = "Documents/Data/data/data.000", index = "Documents/Data/indices/ab.index"
        func can(_ journal: GameFiles.CopyJournal, _ error: Error) -> Bool { journal.canCallOff(error) }
        let kept = GameFiles.NotEmptied(destination: archive, shown: 5)
        XCTAssertTrue(can(.init(copiedStamps: [index: sent], dirty: [archive, index], again: Date(), untouched: true), kept))
        XCTAssertFalse(can(.init(copiedStamps: [other: sent], again: Date(), untouched: true), kept))
        XCTAssertFalse(can(.init(dirty: [other], again: Date(), untouched: true), kept))
        XCTAssertFalse(can(.init(again: Date(), untouched: false), kept), "a store another copy left unfinished")
        XCTAssertFalse(can(.init(again: Date()), kept))
        XCTAssertFalse(can(.init(untouched: true), kept))
        XCTAssertFalse(can(.init(again: Date(), untouched: true), Failure("Something else")))
        /// After `path` went, and what's known of it was forgotten.
        func after(_ path: String, _ forget: (inout GameFiles.CopyJournal) -> Void) -> Bool {
            var journal = GameFiles.CopyJournal(again: Date(), untouched: true)
            journal.recordCopied([path: sent])
            forget(&journal)
            return can(journal, kept)
        }
        XCTAssertFalse(after(other) { $0.invalidate([other]) }, "it wasn't on the device as it was sent")
        XCTAssertFalse(after(archive) { $0.markDirty([archive]) }, "Battle.net changed the only one that went")
        XCTAssertTrue(after(index) { $0.invalidate([index]) }, "not the store's")
        var gone = GameFiles.CopyJournal(again: Date(), untouched: true)
        gone.invalidate([other])
        XCTAssertFalse(can(gone, kept))
    }

    /// Once a file of the store was replaced, it's never called off, though each turned out wrong and is forgotten: the
    /// store there isn't the old one. Not when the device's marker is gone since, either.
    func testNotCalledOffOnceAFileWasReplaced() async throws {
        try damageAll()
        try keepPhone()
        for markerGone in [false, true] {
            try damagedAgain()
            try strange("stops halfway")
            let first = try await again()
            XCTAssertNotNil(first.failure)
            XCTAssertFalse(journal.copiedStamps.keys.contains { GameFiles.isStore($0) })
            XCTAssertEqual(journal.untouched, false)
            if markerGone { try FileManager.default.removeItem(at: device(GameFiles.copyMarker)) }
            try strange("keeps a file an empty one is sent to")
            try await openCompanion()
            let second = try await play()
            XCTAssertFalse(second.launched)
            XCTAssertEqual(second.failure?.contains("couldn't be replaced"), true, second.failure ?? "it worked")
            XCTAssertEqual(second.failure?.contains("delete Slashplayed from the iPhone"), true)
            XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying)
            XCTAssertNotNil(journal.again)
            try strange(nil)
            let next = try await play()
            XCTAssertNil(next.failure)
            XCTAssertTrue(next.launched)
            try assertGood("\(markerGone)")
        }
    }

    /// A devicectl that never lists an empty file, for good: each goes whole all the same, in one Play, those the plan's
    /// listing had left out too. With other dates as well, one more at most.
    func testADevicectlThatDoesntListEmptyFiles() async throws {
        try await damagedIndexes()
        let calls = try await again().calls
        let planned = try XCTUnwrap(calls.firstIndex(of: "copy to " + GameFiles.copyMarker))
        for (what, plays) in [("doesn't list empty files", 1), ("doesn't list empty files, gives an old date", 2)] {
            for listed in [true, false] {
                let message = "\(what), \(listed)"
                try damagedAgain()
                try strange(what)
                if !listed { try short(1...planned, "Data/data/data.0") }
                let first = try await again()
                XCTAssertEqual(pipeline.log.contains { $0.contains("store: not on the device: data/data.0") }, !listed, message)
                XCTAssertEqual(first.failure == nil, plays == 1, "\(message): \(first.failure ?? "it worked")")
                XCTAssertFalse(try data().contains { GameFiles.isStore($0.key) && $0.value == "" }, message)
                if plays == 2 {
                    // Only a file the plan's listing lacked needs its date.
                    XCTAssertEqual(journal.notShown.contains(archive), !listed, message)
                    try await openCompanion()
                    let second = try await play()
                    XCTAssertNil(second.failure, message)
                    XCTAssertTrue(second.launched, message)
                }
                try assertGood(message)
                try strange(nil)
            }
        }
    }

    /// The store's folder listed without its archives: they're looked for as the plan found them. When that lacks them too,
    /// the copy goes on: the plan had them, so the empty ones went.
    func testAnEmptyFileThatIsntListed() async throws {
        try damageAll()
        try keepPhone()
        let calls = try await again().calls, folder = "info files Documents/Data/data"
        let first = try XCTUnwrap(calls.firstIndex(of: folder)) + 1
        try damagedAgain()
        try short(1...9999, "data.0")
        let played = try await again()
        XCTAssertNil(played.failure)
        try assertGood("the folder's list")
        XCTAssertEqual(played.count("info files Documents -r"), calls.filter { $0 == "info files Documents -r" }.count + 2)

        try damagedAgain()
        try before(call: first, "mv '\(device("Documents/Data/data").path)' away; mkdir '\(device("Documents/Data/data").path)'")
        try before(call: first + 4, "rmdir '\(device("Documents/Data/data").path)'; mv away '\(device("Documents/Data/data").path)'")
        let gone = try await again()
        XCTAssertNil(gone.failure)
        try assertGood("not listed at all")
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertTrue(next.launched)

        // A listing that fails still stops it, and the next Play goes on.
        try damagedAgain()
        try fail(first...(first + 500), "Something else went wrong")
        let stopped = try await again()
        XCTAssertNotNil(stopped.failure)
        XCTAssertNotNil(journal.again)
        let last = try await play()
        XCTAssertNil(last.failure)
        try assertGood("a listing that failed")
    }

    // MARK: The CDN indexes, in folders

    private static let folder = "copy to " + GameFiles.indexFolder, listing = "info files " + GameFiles.indexFolder
    private static func index(_ n: Int) -> String { "\(GameFiles.indexFolder)/\(String(format: "%02x", n))\(String(repeating: "b", count: 30)).index" }
    private func alone(_ played: Played) -> Int { played.calls.filter { $0.hasPrefix(Self.folder + "/") }.count }

    /// 24 more CDN indexes, on the phone too, and everything there damaged since: 25 go as one, 4, 10, and 10.
    private func damagedIndexes() async throws {
        for n in 0..<24 { try write("mac/Data/indices/" + (Self.index(n) as NSString).lastPathComponent, "index \(n) " + String(repeating: "x", count: n)) }
        let copied = try await play()
        XCTAssertNil(copied.failure)
        good = try data()
        XCTAssertGreaterThan(good.count, 29)
        try damageAll()
        try keepPhone()
    }

    private func damagedAgain() throws {
        try putPhoneBack()
        GameFiles.CopyJournal.Store(udid: Self.phone).save(.init())
        UserDefaults.standard.removeObject(forKey: GameFiles.deleteListKey(Self.phone))
    }

    private func assertGood(_ message: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let there = try data()
        for (path, text) in good { XCTAssertEqual(there[path], text, "\(message): \(path)", file: file, line: line) }
        XCTAssertNil(journal.again, message, file: file, line: line)
    }

    /// Damaged ones of the right size and date are replaced, in folders, after the marker, and this Mac knows of them
    /// what it does of files sent by themselves.
    func testIndexesGoInFolders() async throws {
        try await damagedIndexes()
        let calls = try await again().calls
        let last = try XCTUnwrap(calls.lastIndex { $0.hasPrefix("copy to Documents/Data/") }) + 1
        var known: [[String: GameFiles.Transfer.Stamp]] = []
        for batch in [0, 10] {
            GameFiles.indexBatchFiles = batch
            try damagedAgain()
            let played = try await again()
            XCTAssertNil(played.failure)
            try assertGood("\(batch)")
            XCTAssertEqual(alone(played), batch == 0 ? 25 : 1)
            XCTAssertEqual(played.count(Self.folder), batch == 0 ? 0 : 3)
            let marker = "copy to " + GameFiles.copyMarker
            XCTAssertEqual(played.calls.first { $0 == marker || $0.hasPrefix("copy to Documents/Data/") }, marker)
            // Stopped at the last file, for what the journal has then.
            try damagedAgain()
            try fail((batch == 0 ? played.calls.lastIndex { $0.hasPrefix("copy to Documents/Data/") }! + 1 : last)...9999, "Something else went wrong")
            _ = try await again()
            known.append(journal.copiedStamps.filter { !$0.key.hasPrefix("Documents/Data/config/") })  // those from Blizzard are dated as they're fetched
        }
        XCTAssertEqual(known[0], known[1])
        XCTAssertGreaterThan(known[0].count, 25)
        // Those are there: the next Play sends none of them.
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertEqual(next.calls.filter { $0.hasPrefix(Self.folder) }, [])
        try assertGood("next")
        let nothing = try await play()
        XCTAssertEqual(try sent(nothing), [])
    }

    /// Whatever a folder does instead, one Play is enough: none is taken for sent because of what was there before.
    func testAFolderThatDoesSomethingElse() async throws {
        try await damagedIndexes()
        for (what, alone, folders) in [("lose 05", 2, 3), ("cut 05", 2, 3), ("lose ", 25, 1), ("cut ", 25, 1), ("nested", 25, 1),
                                       ("clear", 22, 1), ("clear Something else went wrong", 26, 3)] {
            try damagedAgain()
            try self.folders(what)
            let played = try await again()
            XCTAssertNil(played.failure, what)
            XCTAssertEqual(self.alone(played), alone, what)
            XCTAssertEqual(played.count(Self.folder), folders, what)
            try assertGood(what)
        }
    }

    /// The connection gone partway through a folder, and then what went before it gone too: before the next Play, or
    /// by its first folder.
    func testADropAndThenAFolderThatClears() async throws {
        try await damagedIndexes()
        let calls = try await again().calls
        let second = calls.indices.filter { calls[$0] == Self.folder }[1] + 1
        for what in [nil, "clear", "lose 0", "gone"] {
            try damagedAgain()
            try before(call: second, "echo 'stop 4 Connection interrupted' | tr -d '\\n' > folder")
            try fail(second + 1...second + 500, "Connection interrupted")
            let stopped = try await again()
            XCTAssertTrue(stopped.failure?.contains("Lost the connection") == true, stopped.failure ?? "")
            XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying)
            XCTAssertEqual(journal.copiedStamps.keys.filter { $0.hasPrefix(GameFiles.indexFolder) }.count, 5)
            try? FileManager.default.removeItem(at: home.appending(path: "folder"))
            if what == "gone" {
                XCTAssertNotNil(journal.copiedStamps[Self.index(0)])
                try FileManager.default.removeItem(at: device(Self.index(0)))
            } else if let what { try folders(what) }
            let next = try await play()
            XCTAssertNil(next.failure, what ?? "")
            try assertGood(what ?? "")
            if what == nil { XCTAssertEqual(alone(next) + next.count(Self.folder), 4) }  // of 20, one, 4, 10, and 5 more
        }
    }

    /// Killed around the second folder's calls, for real, and opened again at once.
    func testKilledAroundAFolder() async throws {
        try await damagedIndexes()
        for (when, call) in [("before", Self.folder), ("during", Self.folder), ("after", Self.folder), ("before", Self.listing), ("after", Self.listing)] {
            let what = "\(when) \(call)"
            try damagedAgain()
            try await playUntilKilled(when, 2, call, test: "testAgainInAnotherProcess")
            XCTAssertNotNil(journal.again, what)
            XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying, what)
            XCTAssertEqual(journal.copiedStamps.keys.filter { $0.hasPrefix(GameFiles.indexFolder) }.count, 5, what)
            XCTAssertEqual(journal.dirty.count, 10, what)
            let next = try await play()
            XCTAssertNil(next.failure, what)
            XCTAssertTrue(next.launched, what)
            try assertGood(what)
        }
    }

    /// The copy testKilledAroundAFolder kills.
    func testAgainInAnotherProcess() async throws {
        try XCTSkipIf(Self.joined == nil, "only for testKilledAroundAFolder")
        _ = try await again()
    }

    /// One a stop left there a moment ago, its size right and its bytes not, never gets the same date again.
    func testANewDateIsNeverTheOneThere() throws {
        let asked = Date().addingTimeInterval(-60), url = root.appending(path: "a")
        func date(_ reason: GameFiles.Reason, _ asked: Date?) -> Date? {
            GameFiles.Copy(source: url, destination: Self.index(1), size: 1, replacing: 1, reason: reason, redated: asked).newDate
        }
        XCTAssertNil(date(.missing, nil))
        for there in [Date(), Date().addingTimeInterval(0.9), Date().addingTimeInterval(90_000)] {
            let new = try XCTUnwrap(date(.date(device: there), asked))
            XCTAssertGreaterThan(new.timeIntervalSince1970, there.timeIntervalSince1970.rounded(.down))
            XCTAssertEqual(new.timeIntervalSince1970, new.timeIntervalSince1970.rounded(.down))
        }
        let old = try XCTUnwrap(date(.date(device: asked), asked)), ahead = Date().addingTimeInterval(500)
        XCTAssertLessThan(abs(old.timeIntervalSinceNow), 2)
        XCTAssertGreaterThan(try XCTUnwrap(date(.missing, ahead)), ahead.addingTimeInterval(-1))
    }

    /// The marker goes ahead of indexes that replace good ones, and not of new ones.
    func testTheMarkerGoesBeforeAFolderThatReplaces() {
        func copy(_ path: String, _ asked: Date? = nil) -> GameFiles.Copy { .init(source: root, destination: path, size: 1, replacing: 0, redated: asked) }
        for (asked, at) in [(Date(), 0), (nil, 24)] as [(Date?, Int)] {
            let order = GameFiles.ordered((0..<24).map { copy(Self.index($0), asked) } + [copy(archive)]) { copy(GameFiles.copyMarker) }
            XCTAssertEqual(order.firstIndex { $0.destination == GameFiles.copyMarker }, at)
        }
    }

    // MARK: The list of what the old store leaves behind

    /// The list doesn't arrive though devicectl says so: not done, so no game reads the old indexes. Once is made good.
    func testAListThatDoesntArrive() async throws {
        try gameWrites()
        try keepPhone()
        let strange = home.appending(path: "strange"), calls = try await again().calls
        let list = try XCTUnwrap(calls.lastIndex(of: Self.sendsList)) + 1
        for what in ["loses the delete list", "loses the delete list's lines"] {
            try damagedAgain()
            try Data(what.utf8).write(to: strange)
            for played in [try await again(), try await play()] {
                XCTAssertEqual(played.failure?.contains("didn't arrive"), true, played.failure ?? "it worked")
                XCTAssertFalse(played.launched, what)
                XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying, what)
                XCTAssertNotNil(journal.again, what)
            }
            try FileManager.default.removeItem(at: strange)
            let next = try await play()
            XCTAssertNil(next.failure, what)
            XCTAssertTrue(next.launched, what)
            try assertGood(what)
            XCTAssertEqual(try data(), good, what)
        }

        try damagedAgain()
        try Data("loses the delete list".utf8).write(to: strange)
        try before(call: list + 2, "rm strange")  // the look at Library after both, and then the second try
        let once = try await again()
        XCTAssertNil(once.failure)
        XCTAssertEqual(once.count(Self.sendsList), calls.filter { $0 == Self.sendsList }.count + 2)
        try openOnPhone()
        XCTAssertEqual(try data(), good)
    }

    /// Slashplayed opened just as the list came: it's gone from the listing, and so are the files.
    func testAListTheLauncherTookAtOnce() async throws {
        try gameWrites()
        try keepPhone()
        let calls = try await again().calls
        try damagedAgain()
        let gone = (written + ["Library/spdelete.txt"]).map { "'\(device($0).path)'" }.joined(separator: " ")
        try before(call: try XCTUnwrap(calls.lastIndex(of: Self.sendsList)) + 2, "rm \(gone)")
        let played = try await again()
        XCTAssertNil(played.failure)
        XCTAssertEqual(played.count(Self.sendsList), calls.filter { $0 == Self.sendsList }.count)
        XCTAssertEqual(try data(), good)
    }

    /// The settings give back the journal of the last copy, all of it sent, though it's done and cleared: a new one still
    /// sends everything, and it's in the settings for the next launch.
    func testSettingsThatReadOld() async throws {
        try gameWrites()
        try damageAll()
        try keepPhone()
        let calls = try await again().calls, list = try XCTUnwrap(calls.lastIndex(of: Self.sendsList))
        try damagedAgain()
        try fail(list...9999, "Something else went wrong")
        let stopped = try await again()
        XCTAssertNotNil(stopped.failure)
        XCTAssertGreaterThan(journal.copiedStamps.count, 6)
        readOldJournal(true)
        try damagedAgain()
        let played = try await again()
        XCTAssertNil(played.failure)
        XCTAssertNil(journal.again)
        try openOnPhone()
        XCTAssertEqual(try data(), good)

        try damagedAgain()
        try fail(XCTUnwrap(calls.lastIndex { $0.hasPrefix("copy to Documents/Data/") })...9999, "Something else went wrong")
        let half = try await again()
        XCTAssertNotNil(half.failure)
        let known = journal
        readOldJournal(false)
        try await openCompanion()
        XCTAssertEqual(journal, known)
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertTrue(next.launched)
        XCTAssertEqual(try data(), good)
    }

    /// Only an index left to replace, and a listing without the marker: `copying` goes again, and so does `done`.
    func testDoneFollowsCopyingWithoutTheStore() async throws {
        let calls = try await again().calls
        try fail(XCTUnwrap(calls.lastIndex(of: Self.sendsList))...9999, "Something else went wrong")
        let stopped = try await again()
        XCTAssertNotNil(stopped.failure)
        XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying)
        var left = journal
        left.markDirty([GameFiles.indexFolder + "/" + String(repeating: "a", count: 32) + ".index"])
        GameFiles.CopyJournal.Store(udid: Self.phone).save(left)
        try short(1...9999, "spcopying")
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertTrue(next.launched)
        XCTAssertEqual(next.count("copy to " + GameFiles.copyMarker), 2)
        XCTAssertEqual(next.calls.filter { $0.hasPrefix("copy to Documents/Data/data/") }, [])
        XCTAssertNil(journal.again)
        XCTAssertEqual(try data(), good)
    }

    /// What a failure comes with says what was asked of the phone, what the companion logged, and what each knows.
    func testAFailuresReport() async throws {
        try damageAll()
        try fail(20...9999, "Something else went wrong")
        let stopped = try await again()
        XCTAssertNotNil(stopped.failure)
        let text = report()
        for part in ["== Play 1, ", "20 " + stopped.calls[19], "everything is copied to the iPhone again", "Something else went wrong", "again 1", "sent Documents/Data/",
                     "== on the phone", "\(archive) ", "Data/data/data.001 "] {
            XCTAssertTrue(text.contains(part), "\(part): \(text)")
        }
    }

    func testWhatCountsAsReplaced() {
        let asked = Date(timeIntervalSince1970: 1_800_000_000), old = asked.addingTimeInterval(-90_000), index = "Documents/Data/indices/ab.index"
        let sent = GameFiles.Transfer.Stamp(size: 5, date: old)
        let journal = GameFiles.CopyJournal(copiedStamps: [archive: sent, index: sent, "Documents/.build.info": sent], again: asked)
        func missing(_ there: Device.Files, _ files: Set<String>) -> [String] { GameFiles.notReplaced(files, journal, onDevice: there) }
        XCTAssertEqual(missing([archive: (5, old), index: (5, asked)], [archive, index]), [])
        XCTAssertEqual(missing([archive: (4, old), index: (4, asked)], [archive, index]), [archive, index])
        XCTAssertEqual(missing([archive: (5, asked), index: (5, old)], [archive, index]), [archive, index])
        XCTAssertEqual(missing([:], [archive, index]), [archive, index])
        var emptied = journal
        emptied.emptied = [archive]
        XCTAssertEqual(GameFiles.notReplaced([archive, index], emptied, onDevice: [archive: (5, asked), index: (5, asked)]), [])
        XCTAssertEqual(GameFiles.notReplaced([archive, index], emptied, onDevice: [archive: (4, old), index: (5, old)]), [archive, index])
        // Sent, and dropped by a patch on the Mac since: the launcher may have deleted it.
        XCTAssertEqual(missing([index: (5, asked)], [index]), [])
    }

    /// A listing that leaves files out, once and then for good, before it's said to be done.
    func testAListingCutShortBeforeItIsDone() async throws {
        try damageAll()
        try keepPhone()
        let calls = try await again().calls
        let check = try XCTUnwrap(calls.lastIndex(of: "info files Documents -r")) + 1
        XCTAssertGreaterThan(check, try XCTUnwrap(calls.lastIndex { $0.hasPrefix("copy to Documents/Data/") }))
        for last in [check, check + 500] {
            try putPhoneBack()
            GameFiles.CopyJournal.Store(udid: Self.phone).save(.init())
            try short(check...last, "Data/data/data.0")
            let played = try await again()
            XCTAssertEqual(played.failure == nil, last == check, played.failure ?? "")
            XCTAssertEqual(journal.again == nil, last == check)
            let next = try await play()
            XCTAssertNil(next.failure)
            XCTAssertEqual(try data(), good)
        }
    }

    /// A file compared by its size goes in one call, under another date, and is never left empty; a store's in three.
    func testWhatEachFileCosts() async throws {
        try damageAll()
        let calls = try await again().calls
        let index = "Documents/Data/indices/\(String(repeating: "a", count: 32)).index"
        XCTAssertEqual(calls.filter { $0 == "copy to " + index }.count, 1)
        XCTAssertEqual(calls.filter { $0 == "copy to " + archive }.count, 2)
        XCTAssertEqual(calls.filter { $0 == "info files Documents/Data/data" }.count, calls.filter { $0.hasPrefix("copy to Documents/Data/data/") }.count / 2)
    }

    /// No room: the store stays, all of it, and what's in it isn't put on a delete list.
    func testWithoutRoomTheOldStoreStays() async throws {
        try gameWrites()
        try write(device(archive), data: Data("short".utf8))
        try write(device("Library/spfree.txt"), data: Data("1000000000\n1000000000\n".utf8))
        Pairing.space = { 1_000_000_000 }
        defer { Pairing.space = { 900_000_000_000 } }
        let before = try data(), played = try await again()
        XCTAssertEqual(played.failure?.contains("more on the"), true, played.failure ?? "")
        XCTAssertEqual(played.calls.filter { $0.hasPrefix("copy to Documents/Data") }, [])
        XCTAssertEqual(text("Library/spdelete.txt"), "")
        try openOnPhone()
        XCTAssertEqual(try data(), before)
    }

    /// Done, and Slashplayed not opened since: the game's old indexes, newer than the new store's, are still there. A
    /// patch then doesn't fit, or stops before its first file, and they go all the same when it's opened.
    func testTheOldFilesGoThoughTheNextCopyDoesnt() async throws {
        try gameWrites()
        let done = try await again()
        XCTAssertNil(done.failure)
        XCTAssertNotEqual(try data(), good)
        try publish(build: 2)
        try installOnMac([.classicEra], build: 2)
        _ = try await GameInstall.read()
        try keepPhone()
        let journal = self.journal

        try write(device("Library/spfree.txt"), data: Data("1000000000\n1000000000\n".utf8))
        Pairing.space = { 1_000_000_000 }
        defer { Pairing.space = { 900_000_000_000 } }
        let full = try await play()
        XCTAssertEqual(full.failure?.contains("more on the"), true, full.failure ?? "it fit")
        try openOnPhone()
        XCTAssertEqual(try data(), good)

        Pairing.space = { 900_000_000_000 }
        let list = try XCTUnwrap(full.calls.firstIndex(of: Self.sendsList)) + 1
        for n in [list + 2, list + 4] {
            try putPhoneBack()
            GameFiles.CopyJournal.Store(udid: Self.phone).save(journal)
            try fail(n...(n + 500), "Something else went wrong")
            let stopped = try await play()
            XCTAssertNotNil(stopped.failure, "\(n)")
            XCTAssertNil(text(GameFiles.copyMarker).flatMap { $0 == GameFiles.copyMarkerCopying ? $0 : nil }, "\(n)")
            try openOnPhone()
            XCTAssertEqual(try data(), good, "\(n)")
        }
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertEqual(text(archive), "build 2 data/data.001")
    }

    /// A store that can't be copied now: it says so, Play still plays, and it's done once it can be.
    func testAStoreThatCantBeCopiedNow() async throws {
        try damageAll()
        let damaged = try data()
        try publish(build: 2)
        let played = try await again()
        XCTAssertEqual(played.failure?.hasPrefix("Couldn't copy everything again: This Mac's"), true, played.failure ?? "")
        XCTAssertTrue(pipeline.copyingAgain(phone))
        let next = try await play()
        XCTAssertTrue(next.launched)
        XCTAssertEqual(try data()[archive], damaged[archive])
        try installOnMac([.classicEra], build: 2)
        _ = try await GameInstall.read()
        let updated = try await play()
        XCTAssertNil(updated.failure)
        XCTAssertFalse(pipeline.copyingAgain(phone))
        XCTAssertEqual(text(archive), "build 2 data/data.001")
        XCTAssertEqual(text("Documents/Data/indices/\(String(repeating: "a", count: 32)).index"), "cdn index")
    }

    /// Asked for and not begun, then copying turned off: Play leaves the store alone.
    func testCopyingTurnedOffBeforeItBegan() async throws {
        GameFiles.CopyJournal.Store(udid: Self.phone).save(.init(again: Date()))
        copying(false)
        let before = try data(), played = try await play()
        XCTAssertTrue(played.launched)
        XCTAssertFalse(played.calls.contains { $0.hasPrefix("copy to Documents/Data") })
        XCTAssertEqual(try data(), before)
    }

    /// A compacted store: packed from nothing though there's one to build on or reuse, once, and all of it sent.
    func testACompactedStoreIsPackedFromNothing() async throws {
        try installOnMac([.classicEra, .anniversary], build: 1)
        let made = try SyntheticGameStore(root: root.appending(path: "made"), foreverBytes: 200_000, archiveCap: 100_000)
        try useStore(made)
        try await openCompanion()
        let first = try await play()
        XCTAssertNil(first.failure)
        func build() throws -> URL {
            let names = try FileManager.default.contentsOfDirectory(atPath: Paths.compactedStore.path)
            XCTAssertEqual(names.count, 1)
            return Paths.compactedStore.appending(path: try XCTUnwrap(names.first))
        }
        /// As a build made on the last one says it was.
        func notWhole() throws {
            let ready = try build().appending(path: "ready.json")
            var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: ready)) as? [String: Any])
            XCTAssertNotNil(manifest.removeValue(forKey: "packed"))
            try JSONSerialization.data(withJSONObject: manifest).write(to: ready)
        }
        func inode() throws -> Int { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: build().path)[.systemFileNumber] as? Int) }
        good = try data().filter { $0.key.hasPrefix("Documents/Data/data/") }
        try damageAll()
        try notWhole()
        let old = try inode()
        try fail(30...530, "Something else went wrong")
        let stopped = try await again()
        XCTAssertNotNil(stopped.failure)
        XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying)
        let packed = try inode()
        XCTAssertNotEqual(packed, old)
        let next = try await play()
        XCTAssertNil(next.failure)
        XCTAssertEqual(try inode(), packed, "packed twice")
        XCTAssertEqual(try data().filter { $0.key.hasPrefix("Documents/Data/data/") }, good)
        XCTAssertEqual(try FakeDevice.unreadable(in: device("Documents/Data/data"), made), 0)
        let nothing = try await play()
        XCTAssertEqual(try sent(nothing), [])

        // Finished with copying off, and another device's build in the way: packed from nothing again.
        try damageAll()
        try fail(30...530, "Something else went wrong")
        _ = try await again()
        XCTAssertEqual(text(GameFiles.copyMarker), GameFiles.copyMarkerCopying)
        try notWhole()
        let kept = try inode()
        copying(false)
        let finished = try await play()
        XCTAssertNil(finished.failure)
        XCTAssertNotEqual(try inode(), kept)
        XCTAssertEqual(try data().filter { $0.key.hasPrefix("Documents/Data/data/") }, good)
    }

    /// A game that can't read a compacted store built on the last one: the next Play sends one packed whole, and so
    /// does each after a patch, once.
    func testAGameThatCantReadAKeptArchive() async throws {
        // Small archives, so the build has full ones, which the next one keeps.
        let cap = GameStoreCompactor.defaultMaxArchiveBytes
        GameStoreCompactor.defaultMaxArchiveBytes = 100_000
        addTeardownBlock { GameStoreCompactor.defaultMaxArchiveBytes = cap }
        try installOnMac([.classicEra, .anniversary], build: 1)
        let made = try SyntheticGameStore(root: root.appending(path: "made"), foreverBytes: 300_000, archiveCap: 100_000)
        try useStore(made)
        try await openCompanion()
        let first = try await play(), store = BuiltOnStore(udid: Self.phone)
        XCTAssertNil(first.failure)
        XCTAssertFalse(store.isThere)
        func patch() throws {
            try made.patch(bytes: 5_000)
            try useStore(made)
        }
        try patch()
        try says(Self.damaged)
        let failed = try await play()
        XCTAssertTrue(pipeline.log.contains { $0.contains("kept from the last one") }, "\(pipeline.log.suffix(30))")
        XCTAssertTrue(store.isThere)
        XCTAssertEqual(failed.failure?.contains("Press Play with Copy Game Files on"), true, failed.failure ?? "it worked")
        try says(nil)
        for n in 0..<2 {
            if n > 0 { try patch() }
            let played = try await play()
            XCTAssertNil(played.failure)
            XCTAssertTrue(played.launched)
            XCTAssertFalse(store.isThere)
            XCTAssertFalse(pipeline.log.contains { $0.contains("kept from the last one") }, "\(n)")
            XCTAssertEqual(try FakeDevice.unreadable(in: device("Documents/Data/data"), made), 0)
            let nothing = try await play()
            XCTAssertEqual(try sent(nothing), [])
        }
    }

    /// A build made on another is never taken for one packed since, nor one from before.
    func testOnlyAWholePackSinceThenIsReused() throws {
        let dir = try scratchFolder("again"), mac = try SyntheticGameStore(root: dir.appending(path: "mac"), foreverBytes: 300_000, archiveCap: 100_000)
        func prepare(_ since: Date?) throws -> GameStoreCompactor.Result {
            try GameStoreCompactor.prepare(root: mac.root, products: [SyntheticGameStore.forever], cacheBase: dir.appending(path: "cache"),
                                           maxArchiveBytes: 100_000, minFreeMarginBytes: -1, packedSince: since)
        }
        _ = try prepare(nil)
        try mac.patch(bytes: 5_000)
        let began = Date.distantPast
        XCTAssertGreaterThan(try prepare(nil).keptArchives, 0)
        XCTAssertTrue(try prepare(nil).fromCache)
        let whole = try prepare(began.addingTimeInterval(1))
        XCTAssertFalse(whole.fromCache)
        XCTAssertEqual([Int64(whole.keptArchives), whole.unusedBytes], [0, 0])
        XCTAssertTrue(try prepare(began.addingTimeInterval(1)).fromCache)
        let later = Date()
        XCTAssertFalse(try prepare(later).fromCache)
        XCTAssertTrue(try prepare(later).fromCache)
        XCTAssertEqual(try FakeDevice.unreadable(in: whole.dataDir, mac), 0)
    }

    func testTheQuestionSaysWhatItCosts() {
        let q = Pipeline.copyAgainQuestion(noun: "iPad", size: 51_000_000_000, calls: 0, rate: 34e6, started: false)
        XCTAssertTrue(q.contains("51 GB") && q.contains("an estimated 25 minutes"), q)
        // As this Mac's install, 2026-12-27: 1,510 CDN indexes of 322 MB, in 12 folders, four configs, and 160 files.
        (GameFiles.indexBatchFiles, GameFiles.indexBatchLeast) = (128, 8)
        let files = (0..<1510).map { ("indices/\($0).index", Int64(213_245)) } + (0..<4).map { ("config/ab/cd/\($0)", 100) } + (0..<160).map { ("data/data.\($0)", 1_000_000_000) }
        XCTAssertEqual(GameFiles.callsToCopyAgain(files), 1 + 2 * 13 + 4 + 3 * 160)
        XCTAssertEqual(GameFiles.callsToCopyAgain([]), 0)
        let calls = Pipeline.copyAgainQuestion(noun: "iPad", size: 51_000_000_000, calls: 511, rate: 34e6, started: false)
        XCTAssertTrue(calls.contains("an estimated 30 minutes"), calls)
        XCTAssertTrue(Pipeline.copyAgainQuestion(noun: "iPad", size: 300_000_000, calls: 30, rate: 27e6, started: false).contains("1 minute,"))
        XCTAssertTrue(Pipeline.copyAgainQuestion(noun: "iPad", size: 147_000_000_000, calls: 511, rate: 27e6, started: false).contains("hours"))
        XCTAssertTrue(Pipeline.copyAgainQuestion(noun: "iPad", size: nil, calls: 0, rate: 27e6, started: true).contains("goes on where it stopped"))
    }

    /// Settings' section in its states, drawn to $SP_SHOTS to look at, when that's set. Made-up devices.
    func testTheSettingsSectionDraws() throws {
        let long = "The Living Room iPad Pro 13-inch with the Very Long Name (M4)"
        let states: [(String, [CopyAgainSection.Row])] = [
            ("idle", [.init(id: "1", name: "Test iPad")]),
            ("working", [.init(id: "1", name: "Test iPad", working: true, disabled: true)]),
            ("unfinished", [.init(id: "1", name: "Test iPad", unfinished: true)]),
            ("long", [.init(id: "1", name: long, working: true, unfinished: true, disabled: true)]),
            ("two", [.init(id: "1", name: "Test iPad"), .init(id: "2", name: "Test iPhone", unfinished: true)]),
        ]
        for (name, rows) in states {
            let view = NSHostingView(rootView: Form { CopyAgainSection(rows: rows) { _ in } }.formStyle(.grouped).frame(width: 520))
            view.frame = CGRect(origin: .zero, size: CGSize(width: 520, height: max(view.fittingSize.height, 200)))
            let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            let shot = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: shot)
            let png = try XCTUnwrap(shot.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 2_000, name)
            if let folder = ProcessInfo.processInfo.environment["SP_SHOTS"] {
                try png.write(to: URL(fileURLWithPath: folder).appending(path: "copy-again-\(name).png"))
            }
        }
    }
}

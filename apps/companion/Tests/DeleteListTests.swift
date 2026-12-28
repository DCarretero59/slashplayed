import XCTest

/// The game files the launcher deletes because the companion listed them (apps/client/spcdn.m, sp_delete_listed).
final class DeleteListTests: XCTestCase {
    private var home: URL!
    private let archives = ["Documents/Data/data/data.000", "Documents/Data/data/data.001"]
    private let kept = "Documents/.build.info"

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appending(path: "sp-delete-list-\(UUID().uuidString)")
        for path in archives + [kept] { try write(path, "whole") }
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: home) }

    private func write(_ path: String, _ text: String) throws {
        let url = home.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func isThere(_ path: String) -> Bool { FileManager.default.fileExists(atPath: home.appending(path: path).path) }

    /// Runs the launcher's step on `list`, which must be gone after it.
    private func delete(_ list: String) throws -> String? {
        try write("Library/spdelete.txt", list)
        defer { XCTAssertFalse(isThere("Library/spdelete.txt")) }
        return sp_delete_listed(home.path)
    }

    func testDeletesWhatsListed() throws {
        XCTAssertEqual(try delete("\(archives[0])\nDocuments/Data/data/gone.idx\n"), "deleted 1 listed files (0.0 MB), skipped 0")
        XCTAssertFalse(isThere(archives[0]))
        XCTAssertTrue(isThere(archives[1]))
    }

    func testNoListAndAnEmptyOneDeleteNothing() throws {
        XCTAssertNil(sp_delete_listed(home.path))
        XCTAssertEqual(try delete(""), "deleted 0 listed files (0.0 MB), skipped 0")
        XCTAssertTrue((archives + [kept]).allSatisfy(isThere))
    }

    /// Cut off at every byte: the whole lines go, and the store, its folders, and the rest stay.
    func testAListCutShortDeletesOnlyItsWholeLines() throws {
        let list = Array("\(archives[0])\nDocuments/Data/data/data.0010\n".utf8), first = archives[0].utf8.count + 1
        for n in 0...list.count {
            try write(archives[0], "whole")
            _ = try delete(String(decoding: list[..<n], as: UTF8.self))
            XCTAssertEqual(isThere(archives[0]), n < first, "cut at \(n)")
            XCTAssertTrue(isThere(archives[1]) && isThere(kept), "cut at \(n)")
        }
    }

    func testAFolderOrALinkNeverGoes() throws {
        try FileManager.default.createSymbolicLink(at: home.appending(path: "Documents/Data/link"), withDestinationURL: home.appending(path: "Documents"))
        XCTAssertEqual(try delete("Documents/Data/\nDocuments/Data/data\nDocuments/Data/data/\nDocuments/Data/link\n"),
                       "deleted 0 listed files (0.0 MB), skipped 4")
        XCTAssertTrue((archives + [kept, "Documents/Data/link"]).allSatisfy(isThere))
    }

    /// One that can't be deleted stays on the list for the next start, and no game starts while it's one it would read.
    func testAnIndexThatCantBeDeleted() throws {
        let old = "Documents/Data/data/0a0000001f.idx", new = "Documents/Data/data/0a00000009.idx", other = "Documents/Data/data/0b000000ff.idx"
        for path in [old, new, other] { try write(path, "index") }
        func lock(_ path: String, _ on: Bool) throws { try FileManager.default.setAttributes([.immutable: on], ofItemAtPath: home.appending(path: path).path) }
        defer { for path in [old, new, archives[0]] where isThere(path) { try? lock(path, false) } }
        XCTAssertNil(sp_listed_index_left(home.path))
        try lock(old, true)
        try write("Library/spdelete.txt", "\(old)\n\(archives[1])\n")
        for deleted in [1, 0] {
            XCTAssertEqual(sp_delete_listed(home.path), "deleted \(deleted) listed files (0.0 MB), skipped 0, couldn't delete:\n\(old)\n")
            XCTAssertEqual(sp_listed_index_left(home.path), old)
        }
        try lock(old, false)
        XCTAssertEqual(sp_delete_listed(home.path), "deleted 1 listed files (0.0 MB), skipped 0")
        XCTAssertNil(sp_listed_index_left(home.path))
        XCTAssertFalse(isThere("Library/spdelete.txt"))

        // One with a newer one beside it isn't read, nor does an archive stop a game.
        try write(old, "index")
        try lock(new, true)
        try lock(archives[0], true)
        try write("Library/spdelete.txt", "\(new)\n\(archives[0])\n")
        XCTAssertEqual(sp_delete_listed(home.path)?.contains("couldn't delete"), true)
        XCTAssertTrue(isThere("Library/spdelete.txt"))
        XCTAssertNil(sp_listed_index_left(home.path))
    }

    func testOnlyGameDataGoes() throws {
        XCTAssertEqual(try delete("\(kept)\nDocuments/Data/../.build.info\n/etc/hosts\n"), "deleted 0 listed files (0.0 MB), skipped 3")
        XCTAssertTrue(isThere(kept))
    }
}

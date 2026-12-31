import XCTest

/// The "memory parts" lines (shims/system/spmemory.h): the line's text, and those libspSystem writes at a game's start, with
/// the real library and a client of our own (shims/system/test/memory.c). And what the last of those is about: the alias
/// of the client's code let go once it's rewritten (shims/system/spalias.h, test/alias.c).
final class MemoryPartsTests: XCTestCase {
    /// Each builds what it needs and runs it; the first two take six seconds, most of it waiting.
    private static let cases = SideBySide(["tags", "alias", "lines", "setjmp", "crash"]) {
        switch $0 {
        case "tags": try tags()
        case "alias": try alias()
        case "lines": try lines()
        case "crash": try withTheLibrary("crash")
        default: try withTheLibrary("setjmp")
        }
    }

    override class func tearDown() {
        cases.finish()
        super.tearDown()
    }

    /// SP_MEMORY_TAGS (shims/system/spmemtags.h): known memory under known tags, once, and only when asked.
    func testTheTags() throws { try Self.cases.result("tags") }
    private static func tags() throws {
        let tool = FileManager.default.temporaryDirectory.appending(path: "sp-memtags-\(getpid())").path
        defer { try? FileManager.default.removeItem(atPath: tool) }
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-O1", ClientAssemblyTests.repo.appending(path: "shims/system/test/memtags.c").path,
                             "-o", tool], mergingStderr: true)
        try TestShell.check(tool, [])
    }

    /// Writes racing with the release, and a kernel that refuses any step of it.
    func testTheAliasStaysUsable() throws { try Self.cases.result("alias") }
    private static func alias() throws {
        let tool = FileManager.default.temporaryDirectory.appending(path: "sp-alias-\(getpid())").path
        defer { try? FileManager.default.removeItem(atPath: tool) }
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-O1", ClientAssemblyTests.repo.appending(path: "shims/system/test/alias.c").path,
                             "-o", tool], mergingStderr: true)
        try TestShell.check(tool, [])
    }

    func testTheStartsLines() throws { try Self.cases.result("lines") }
    private static func lines() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-memory-\(getpid())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let system = ClientAssemblyTests.repo.appending(path: "shims/system")
        try TestShell.check("/bin/sh", [system.appending(path: "build.sh").path, "macos", scratch.path, "@executable_path/"],
                            mergingStderr: true)
        let tool = scratch.appending(path: "memory").path
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-mmacosx-version-min=11.0", "-O1", system.appending(path: "test/memory.c").path,
                             scratch.appending(path: "libspSystem.dylib").path, scratch.appending(path: "libspdl.dylib").path, "-o", tool],
                            mergingStderr: true)
        try TestShell.check(tool, [])
    }

    /// Fast setjmp/longjmp in libspSystem: skips signal syscalls on the normal path, preserves registers,
    /// and restores the pre-signal mask and SS_ONSTACK when longjmp exits a signal handler.
    func testFastSetjmp() throws { try Self.cases.result("setjmp") }

    /// The threads libspSystem lists when the client has crashed: the one that did is first, since the log may end early.
    func testTheCrashedThreadIsFirst() throws { try Self.cases.result("crash") }

    private static func withTheLibrary(_ test: String) throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-\(test)-\(getpid())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let system = ClientAssemblyTests.repo.appending(path: "shims/system")
        try TestShell.check("/bin/sh", [system.appending(path: "build.sh").path, "macos", scratch.path, "@executable_path/"],
                            mergingStderr: true)
        let tool = scratch.appending(path: test).path
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-mmacosx-version-min=11.0", "-O1", system.appending(path: "test/\(test).c").path,
                             scratch.appending(path: "libspSystem.dylib").path, scratch.appending(path: "libspdl.dylib").path, "-o", tool],
                            mergingStderr: true)
        try TestShell.check(tool, [])
    }
}

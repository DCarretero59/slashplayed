import XCTest

/// The "memory parts" lines (shims/system/spmemory.h): the line's text, and the two libspSystem writes at a game's
/// start, with the real library and a client of our own (shims/system/test/memory.c).
final class MemoryPartsTests: XCTestCase {
    func testTheStartsLines() throws {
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
}

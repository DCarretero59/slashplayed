import XCTest

/// The "memory parts" lines (shims/system/spmemory.h): the line's text, and those libspSystem writes at a game's start, with
/// the real library and a client of our own (shims/system/test/memory.c). And what the last of those is about: the alias
/// of the client's code let go once it's rewritten (shims/system/spalias.h, test/alias.c).
final class MemoryPartsTests: XCTestCase {
    /// SP_MEMORY_TAGS (shims/system/spmemtags.h): known memory under known tags, once, and only when asked.
    func testTheTags() throws {
        let tool = FileManager.default.temporaryDirectory.appending(path: "sp-memtags-\(getpid())").path
        defer { try? FileManager.default.removeItem(atPath: tool) }
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-O1", ClientAssemblyTests.repo.appending(path: "shims/system/test/memtags.c").path,
                             "-o", tool], mergingStderr: true)
        try TestShell.check(tool, [])
    }

    /// Writes racing with the release, and a kernel that refuses any step of it.
    func testTheAliasStaysUsable() throws {
        let tool = FileManager.default.temporaryDirectory.appending(path: "sp-alias-\(getpid())").path
        defer { try? FileManager.default.removeItem(atPath: tool) }
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-O1", ClientAssemblyTests.repo.appending(path: "shims/system/test/alias.c").path,
                             "-o", tool], mergingStderr: true)
        try TestShell.check(tool, [])
    }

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

    /// libspSystem's path redirection and login.txt fast path (shims/system/spsystem.c, test/stat.c).
    func testStatRedirectAndLoginFastPath() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-stat-\(getpid())")
        let appBin = scratch.appending(path: "app/bin")
        let root = scratch.appending(path: "root")
        let priv = scratch.appending(path: "priv")
        try FileManager.default.createDirectory(at: appBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "Interface"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: priv, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let loginPriv = priv.appending(path: "login.txt").path
        FileManager.default.createFile(atPath: loginPriv, contents: Data())
        let system = ClientAssemblyTests.repo.appending(path: "shims/system")
        try TestShell.check("/bin/sh", [system.appending(path: "build.sh").path, "macos", appBin.path, "@executable_path/"],
                            mergingStderr: true)
        let tool = appBin.appending(path: "stat").path
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-mmacosx-version-min=11.0", "-O1", system.appending(path: "test/stat.c").path,
                             appBin.appending(path: "libspSystem.dylib").path, appBin.appending(path: "libspdl.dylib").path, "-o", tool],
                            mergingStderr: true)
        try TestShell.check("/usr/bin/env",
                            ["SP_SYSTEM_ROOT=\(root.path)", "SP_LOGIN_FILE=\(loginPriv)", tool, root.path, loginPriv],
                            mergingStderr: true)
    }
}

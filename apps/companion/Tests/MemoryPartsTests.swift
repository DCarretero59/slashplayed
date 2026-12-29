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

    /// Fast setjmp/longjmp in libspSystem: skips signal syscalls on the normal path, preserves registers,
    /// and restores the pre-signal mask and SS_ONSTACK when longjmp exits a signal handler.
    func testFastSetjmp() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-setjmp-\(getpid())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let system = ClientAssemblyTests.repo.appending(path: "shims/system")
        try TestShell.check("/bin/sh", [system.appending(path: "build.sh").path, "macos", scratch.path, "@executable_path/"],
                            mergingStderr: true)
        let tool = scratch.appending(path: "setjmp").path
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-mmacosx-version-min=11.0", "-O1", system.appending(path: "test/setjmp.c").path,
                             scratch.appending(path: "libspSystem.dylib").path, scratch.appending(path: "libspdl.dylib").path, "-o", tool],
                            mergingStderr: true)
        try TestShell.check(tool, [])
    }

    /// SP_CPU_COUNT in libspSystem: sysctlbyname, numeric/dynamic MIB sysctl, and sysconf with
    /// and without the switch, edge cases, non-client callers, bad values, and once-per-name logs.
    func testCpuCountSystem() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-cpucount-\(getpid())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let system = ClientAssemblyTests.repo.appending(path: "shims/system")
        try TestShell.check("/bin/sh", [system.appending(path: "build.sh").path, "macos", scratch.path, "@executable_path/"],
                            mergingStderr: true)
        let ext = scratch.appending(path: "libcpucount_ext.dylib").path
        let tool = scratch.appending(path: "cpucount").path
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-mmacosx-version-min=11.0", "-O1", "-dynamiclib",
                             "-DSP_CPU_EXT_HELPER", system.appending(path: "test/cpucount.c").path,
                             scratch.appending(path: "libspSystem.dylib").path, scratch.appending(path: "libspdl.dylib").path,
                             "-o", ext, "-install_name", "@executable_path/libcpucount_ext.dylib"],
                            mergingStderr: true)
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-mmacosx-version-min=11.0", "-O1",
                             system.appending(path: "test/cpucount.c").path,
                             scratch.appending(path: "libspSystem.dylib").path, scratch.appending(path: "libspdl.dylib").path,
                             ext, "-o", tool],
                            mergingStderr: true)
        try TestShell.check(tool, [])
    }

    /// SP_CPU_COUNT in libspFoundation: NSProcessInfo processorCount and activeProcessorCount
    /// consistent with libspSystem for client callers only.
    func testCpuCountFoundation() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-cpucount-ident-\(getpid())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let system = ClientAssemblyTests.repo.appending(path: "shims/system")
        let ident = ClientAssemblyTests.repo.appending(path: "shims/ident")
        try TestShell.check("/bin/sh", [system.appending(path: "build.sh").path, "macos", scratch.path, "@executable_path/"],
                            mergingStderr: true)
        try TestShell.check("/bin/sh", [ident.appending(path: "build-mac.sh").path, scratch.path],
                            mergingStderr: true)
        let ext = scratch.appending(path: "libident_ext.dylib").path
        let tool = scratch.appending(path: "cpucount_ident").path
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-mmacosx-version-min=11.0", "-O1", "-fobjc-arc", "-dynamiclib",
                             "-DSP_IDENT_EXT_HELPER", ident.appending(path: "test/cpucount.m").path,
                             "-framework", "Foundation",
                             "-o", ext, "-install_name", "@executable_path/libident_ext.dylib"],
                            mergingStderr: true)
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-mmacosx-version-min=11.0", "-O1", "-fobjc-arc",
                             ident.appending(path: "test/cpucount.m").path,
                             scratch.appending(path: "libspSystem.dylib").path, scratch.appending(path: "libspdl.dylib").path,
                             scratch.appending(path: "libspFoundation.dylib").path, ext,
                             "-framework", "Foundation", "-o", tool],
                            mergingStderr: true)
        try TestShell.check(tool, [])
    }
}

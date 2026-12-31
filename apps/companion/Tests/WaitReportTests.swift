import XCTest

/// SP_WAIT_REPORT (shims/system/spwait.h): the client's sleeps and wakes counted, on threads of our own
/// (shims/system/test/wait.c). Every answer is the kernel's, no wake is lost, and the line has the counts.
final class WaitReportTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-waits-\(getpid())")

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: Self.scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: Self.scratch) }

    func testCountsWithoutChangingAnAnswer() throws {
        let tool = Self.scratch.appending(path: "wait").path
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-arch", "arm64", "-O1", ClientAssemblyTests.repo.appending(path: "shims/system/test/wait.c").path,
                             "-o", tool], mergingStderr: true)
        try TestShell.check(tool, [])
    }

    /// The library the app ships: the names the launcher and the stats ask for are in it, and the kernel's two calls
    /// still resolve through it to the system's, which is what the client binds to with the switch off.
    func testOffTheImportsAreTheSystems() throws {
        try TestShell.check("/bin/sh", [ClientAssemblyTests.repo.appending(path: "shims/system/build.sh").path, "macos",
                                        Self.scratch.path, "@loader_path/"], mergingStderr: true)
        let library = try XCTUnwrap(dlopen(Self.scratch.appending(path: "libspSystem.dylib").path, RTLD_NOW | RTLD_LOCAL),
                                    String(cString: dlerror()))
        XCTAssertNotNil(dlsym(library, "sp_wait_symbol"))
        XCTAssertNotNil(dlsym(library, "sp_wait_report"))
        let kernel = dlopen("/usr/lib/system/libsystem_kernel.dylib", RTLD_NOLOAD | RTLD_LAZY)
        for name in ["__ulock_wait", "__ulock_wake"] {
            XCTAssertNotNil(dlsym(library, name))
            XCTAssertEqual(dlsym(library, name), dlsym(kernel, name), name)
        }
    }
}

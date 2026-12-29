import XCTest

/// SP_MAIN_QOS (apps/client/spmainqos.h), built for the Mac with a main thread of our own
/// (apps/client/qostest/main.c): on, the main thread keeps its class and the client reads back what it asked for;
/// off, nothing of the client's is taken over. Other threads' calls are applied in both.
final class MainQoSTests: XCTestCase {
    private static let scratch = FileManager.default.temporaryDirectory.appending(path: "sp-mainqos-\(getpid())")
    private static let tool = Result {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tool = scratch.appending(path: "mainqos")
        try TestShell.check(ClientAssembly.xcrun,
                            ["clang", "-O1", "-Wall", "-Werror",
                             ClientAssemblyTests.repo.appending(path: "apps/client/qostest/main.c").path, "-o", tool.path],
                            mergingStderr: true)
        return tool
    }

    override class func tearDown() {
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    func testOnTheMainThreadKeepsItsClass() throws {
        try TestShell.check("/usr/bin/env", ["SP_MAIN_QOS=1", Self.tool.get().path, "on"])
    }

    func testOffTheClientsCallIsItsOwn() throws {
        try TestShell.check("/usr/bin/env", ["-u", "SP_MAIN_QOS", Self.tool.get().path, "off"])
        try TestShell.check("/usr/bin/env", ["SP_MAIN_QOS=0", Self.tool.get().path, "off"])
    }
}

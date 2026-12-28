import XCTest

/// Keeps every test off the person's own preferences and files. The bundle has no host app, so the standard defaults
/// would be the test tool's in ~/Library/Preferences, and a named suite's file stays there, emptied, even once its
/// domain is removed. This is the bundle's principal class (project.yml), made before any test runs: nothing is saved
/// and put back, so a run killed partway leaves only its folder in the temporary directory.
@objc(SPTestIsolation)
final class TestIsolation: NSObject, XCTestObservation {
    static let root = FileManager.default.temporaryDirectory.appending(path: "sp-tests-\(UUID().uuidString)")
    /// The run's standard defaults, in a file of its own (PlayHarness has one for each of its tests).
    static let defaults = UserDefaults(suiteName: root.appending(path: "standard").path)!

    override init() {
        super.init()
        do {
            try FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        } catch {
            fatalError("no folder for the tests' preferences: \(error)")
        }
        guard let standard = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults")) else {
            fatalError("no standardUserDefaults to replace, so the tests would write the real preferences")
        }
        method_setImplementation(standard, imp_implementationWithBlock({ _ in Self.defaults } as @convention(block) (AnyObject) -> UserDefaults))
        // ~/Library/Logs and Application Support, which asking for (Paths.logs, Paths.support) makes.
        Paths.userLibrary = Self.root.appending(path: "Library")
        // Another app's preferences (Xcode's accounts) aren't read but by the opt-in tests that say so; a file's are.
        let environment = ProcessInfo.processInfo.environment, read = Signing.readPreferences
        if environment["SP_FETCH_TEAMS_STUB"] == nil, environment["SP_VERIFY_TEAM"] == nil {
            Signing.readPreferences = { $0.hasPrefix("/") ? read($0) : [:] }
        }
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func testBundleDidFinish(_ testBundle: Bundle) { try? FileManager.default.removeItem(at: Self.root) }

    /// A new suite's name: a path, which UserDefaults takes for the file, so it isn't in ~/Library/Preferences.
    static func suite() -> String { root.appending(path: "suite-\(UUID().uuidString)").path }
}

extension XCTestCase {
    /// Empty defaults of the test's own.
    func scratchDefaults() throws -> UserDefaults { try XCTUnwrap(UserDefaults(suiteName: TestIsolation.suite())) }
}

final class TestIsolationTests: XCTestCase {
    /// Swift's and the launcher's Objective-C both get the run's defaults, and what's set goes to its file.
    func testTheStandardDefaultsAreTheRuns() throws {
        guard UserDefaults.standard === TestIsolation.defaults else {
            return XCTFail("the tests have the real preferences: is SPTestIsolation still the bundle's principal class?")
        }
        sp_addons_set_auto(true)
        defer { UserDefaults.standard.removeObject(forKey: "sp_addons_auto") }
        XCTAssertEqual(TestIsolation.defaults.persistentDomain(forName: TestIsolation.root.appending(path: "standard").path)?["sp_addons_auto"] as? Bool, true)
        let home = FileManager.default.homeDirectoryForCurrentUser.path + "/"
        for path in [TestIsolation.suite(), Paths.userLibrary.path, Paths.logs.path, Paths.support.path] {
            XCTAssertFalse(path.hasPrefix(home), path)
        }
        XCTAssertTrue(Signing.preferences("com.apple.dt.Xcode").isEmpty)
    }

    /// A suite made by name would leave its file in ~/Library/Preferences again.
    func testNoTestNamesASuite() throws {
        let tests = ClientAssemblyTests.repo.appending(path: "apps/companion/Tests")
        let word = "suite" + "Name: "
        for file in try FileManager.default.contentsOfDirectory(at: tests, includingPropertiesForKeys: nil) where file.pathExtension == "swift" {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") where line.contains(word + "\"") || line.contains("removePersistent" + "Domain") {
                XCTFail("\(file.lastPathComponent): use TestIsolation.suite() in \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
    }
}

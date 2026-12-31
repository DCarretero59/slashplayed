import XCTest

/// Keeps every test off the person's own preferences and files. The bundle has no host app, so the standard defaults
/// would be the test tool's in ~/Library/Preferences, and a named suite's file stays there, emptied, even once its
/// domain is removed. This is the bundle's principal class (project.yml), made before any test runs: nothing is saved
/// and put back, so a run killed partway leaves only its folder in the temporary directory.
@objc(SPTestIsolation)
final class TestIsolation: NSObject, XCTestObservation {
    static let root = FileManager.default.temporaryDirectory.appending(path: "sp-tests-\(UUID().uuidString)")
    /// The run's standard defaults, in a file of its own (PlayHarness has one for each of its tests).
    static let defaults = TestDefaults(suiteName: root.appending(path: "standard").path)!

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

/// Defaults in a file of the tests' own, which read as last written. Whenever the Mac's network changes (a device that
/// connects is enough), macOS puts managed preferences together again and drops every process's cached ones. Defaults named
/// by a path, as all of the tests' are, then go on reading as they were before, whatever is written: in a trial, still after
/// half a second, where the app's own were right within 8 ms. So a test failed whenever that happened during it. What's
/// written is kept here too, and read from here; the file has it as well, for another process.
class TestDefaults: UserDefaults, @unchecked Sendable {
    private let written = Locked<[String: Any?]>([:])

    // UserDefaults' other setters and getters, and removeObject, go through these two.
    override func set(_ value: Any?, forKey key: String) {
        written.withLock { $0.updateValue(value, forKey: key) }
        super.set(value, forKey: key)
    }
    override func object(forKey key: String) -> Any? {
        if let value = written.withLock({ $0[key] }) { value } else { super.object(forKey: key) }
    }
    override func dictionaryRepresentation() -> [String: Any] {
        var all = super.dictionaryRepresentation()
        for (key, value) in written.value { all[key] = value }
        return all
    }

    /// From now on what the file has: another process has written to it since.
    func readFile() { written.value = [:] }
}

extension XCTestCase {
    /// Empty defaults of the test's own.
    func scratchDefaults() throws -> UserDefaults { try XCTUnwrap(TestDefaults(suiteName: TestIsolation.suite())) }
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

    /// They read as last written while the file, as macOS gives it back, has something else.
    func testDefaultsReadAsLastWritten() throws {
        let suite = TestIsolation.suite(), file = try XCTUnwrap(UserDefaults(suiteName: suite))
        let defaults = try XCTUnwrap(TestDefaults(suiteName: suite))
        file.set("old", forKey: "unwritten")
        for (value, old) in [(true, false), (false, true)] {
            defaults.set(value, forKey: "bool")
            file.set(old, forKey: "bool")
            XCTAssertEqual(defaults.bool(forKey: "bool"), value)
        }
        defaults.set(["new"], forKey: "array")
        defaults.set(Data([1]), forKey: "data")
        for key in ["array", "data", "removed"] { file.set("old", forKey: key) }
        defaults.removeObject(forKey: "removed")
        file.set("old", forKey: "removed")
        XCTAssertEqual(defaults.stringArray(forKey: "array"), ["new"])
        XCTAssertEqual(defaults.data(forKey: "data"), Data([1]))
        XCTAssertNil(defaults.string(forKey: "removed"))
        XCTAssertEqual(defaults.string(forKey: "unwritten"), "old")
        let all = defaults.dictionaryRepresentation()
        XCTAssertEqual(all["array"] as? [String], ["new"])
        XCTAssertNil(all["removed"])
        defaults.readFile()
        XCTAssertEqual(defaults.string(forKey: "removed"), "old")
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

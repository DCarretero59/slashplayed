import Foundation

/// The tests' commands (openssl, security, clang, lipo, codesign, ditto, ...), run to completion
/// synchronously, as class setUps and sync helpers need: Shell.run's way of waiting without its async.
///
/// Never Process.waitUntilExit: it polls the run loop and on this macOS adds ~65 ms to every command
/// (/usr/bin/true: 0.067 s against 0.002 s with a terminationHandler), and the tests run well over a
/// hundred of them, ~10 s in all.
enum TestShell {
    /// Runs `exe args` in `directory` (the test process's own when nil). stdout is returned; stderr with it
    /// when `mergingStderr`, otherwise it goes to the test log. No input, so nothing can wait on a prompt.
    static func run(_ exe: String, _ args: [String], in directory: URL? = nil,
                    mergingStderr: Bool = false) throws -> CommandResult {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let directory { p.currentDirectoryURL = directory }
        p.standardOutput = out
        if mergingStderr { p.standardError = out }
        p.standardInput = FileHandle.nullDevice
        // Set before run(), so a command that exits at once can't signal before anyone is listening.
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        try p.run()
        // The output to its end first: a command that fills the pipe would never exit otherwise.
        let data = out.fileHandleForReading.readDataToEndOfFile()
        exited.wait()
        return CommandResult(status: p.terminationStatus, stdout: data, stderr: "")
    }

    /// `run`, failing on a nonzero status with the command's output (both streams, when merged) in the
    /// error. Returns the output's text.
    @discardableResult
    static func check(_ exe: String, _ args: [String], in directory: URL? = nil,
                      mergingStderr: Bool = false) throws -> String {
        let result = try run(exe, args, in: directory, mergingStderr: mergingStderr)
        guard result.status == 0 else {
            let name = ([(exe as NSString).lastPathComponent] + args.prefix(2)).joined(separator: " ")
            throw Failure("\(name) failed with status \(result.status): \(result.text)")
        }
        return result.text
    }
}

/// A class's runs of its harness, started together the first time one is asked for, and each test given its own: they
/// spend their time asleep, so one after another they'd only add their waits up. A run that measures the time something
/// takes, or keeps a core busy, isn't for here: `alone` waits until these are over.
final class SideBySide<Value>: @unchecked Sendable {
    private let names: [String], atOnce: Int, run: (String) throws -> Value
    private let changed = NSCondition()
    private var next = 0, started = false, results: [String: Result<Value, Error>] = [:]

    /// `atOnce`: no more than there are cores, unless they do nothing but sleep.
    init(_ names: [String], atOnce: Int = ProcessInfo.processInfo.activeProcessorCount, _ run: @escaping (String) throws -> Value) {
        var seen = Set<String>()
        self.names = names.filter { seen.insert($0).inserted }
        (self.atOnce, self.run) = (atOnce, run)
    }

    /// What the run `name` came to, once it's over. One that isn't among the names is run now, alone.
    func result(_ name: String) throws -> Value {
        guard names.contains(name) else { return try alone { try run(name) } }
        changed.lock()
        if !started {
            started = true
            for _ in 0..<min(atOnce, names.count) { Thread.detachNewThread { self.work() } }
        }
        while results[name] == nil { changed.wait() }
        let result = results[name]!
        changed.unlock()
        return try result.get()
    }

    /// Does something with none of the runs under way.
    func alone<T>(_ body: () throws -> T) rethrows -> T {
        finish()
        return try body()
    }

    /// Waits for every run that was started, as a class's tearDown must before it takes the harness away.
    func finish() {
        changed.withLock { while started, results.count < names.count { changed.wait() } }
    }

    private func work() {
        while true {
            let name: String? = changed.withLock {
                guard next < names.count else { return nil }
                next += 1
                return names[next - 1]
            }
            guard let name else { return }
            let result = Result { try run(name) }
            changed.withLock {
                results[name] = result
                changed.broadcast()
            }
        }
    }
}

/// The cases of one test at once, each on a thread of its own, for those that mostly wait. Every one runs to its end,
/// and the first error is thrown then.
func sideBySide<Case>(_ cases: [Case], _ body: @escaping (Case) throws -> Void) throws {
    let lock = NSLock(), over = DispatchGroup()
    var first: Error?
    for c in cases {
        over.enter()
        Thread.detachNewThread {
            defer { over.leave() }
            do { try body(c) } catch { lock.withLock { first = first ?? error } }
        }
    }
    over.wait()
    if let first { throw first }
}

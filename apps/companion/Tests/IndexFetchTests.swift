import CryptoKit
import Network
import XCTest

/// The launcher's fetch of the CDN indexes before the client starts (apps/client/spindexes.m), against a made-up
/// CDN: indexes made here in the CDN's format from our own bytes. Whatever goes wrong, the store has only whole
/// indexes under their own names, and what was there before is as it was.
final class IndexFetchTests: XCTestCase {
    private static let servers = [URL(string: "https://a.test/tpr/wow")!, URL(string: "https://b.test/tpr/wow")!]

    /// The CDN's files by path (data/ab/cd/<key>.index), what was asked for, and what goes wrong.
    private final class CDN: @unchecked Sendable {
        private let lock = NSLock()
        private var files: [String: Data] = [:], asked: [URL] = []
        /// Called first, outside the lock: an answer of its own, or nil for the file.
        var fault: ((URL, Int) -> (Data?, String?)?)?

        subscript(path: String) -> Data? {
            get { lock.withLock { files[path] } }
            set { lock.withLock { files[path] = newValue } }
        }
        var requests: [URL] { lock.withLock { asked } }
        func forget() { lock.withLock { asked = [] } }

        var fetch: SPFetch {
            { [self] url, _, problem in
                let n = lock.withLock { asked.append(url); return asked.count - 1 }
                let answer = fault?(url, n) ?? (self[url.pathComponents.dropFirst(3).joined(separator: "/")], nil)
                if answer.0 == nil { problem.pointee = (answer.1 ?? SPCDNNotFound) as NSString }
                return answer.0
            }
        }
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        func add(_ s: String) { lock.withLock { all.append(s) } }
        var text: String { lock.withLock { all.joined(separator: "\n") } }
    }

    private static func md5(_ d: Data) -> Data { Data(Insecure.MD5.hash(data: d)) }

    /// An index in the CDN's format (blocks of 4 KB, a table of contents, a footer) and its name.
    private static func index(_ seed: Int, blocks: Int = 2) -> (key: String, data: Data) {
        var body = Data(), last = Data(), hashes = Data()
        for b in 0..<blocks {
            var block = Data()
            for e in 0..<170 { block += md5(Data("\(seed).\(b).\(e)".utf8)) + Data([0, 0, 1, 0, 0, UInt8(e), 0, 0]) }
            block += Data(count: 4096 - block.count)
            body += block
            last += block[block.startIndex..<block.startIndex + 16]
            hashes += md5(block).prefix(8)
        }
        let toc = last + hashes, fields = Data([1, 0, 0, 4, 4, 4, 16, 8, UInt8(170 * blocks & 255), UInt8(170 * blocks >> 8), 0, 0])
        let footer = md5(toc).prefix(8) + fields + md5(fields + Data(count: 8)).prefix(8)
        return (md5(footer).hex, body + toc + footer)
    }

    private struct Store {
        var root: URL, cdn = CDN(), config = "", keys: [String] = []
        var data: URL { root.appending(path: "Documents/Data") }
        var scratch: URL { root.appending(path: "Library/spindexes") }
        func file(_ key: String) -> URL { data.appending(path: "indices/\(key).index") }
        var names: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: data.appending(path: "indices").path)) ?? []).sorted()
        }
        var wanted: [String] { keys.map { $0 + ".index" }.sorted() }
    }

    /// An empty store, and a CDN with a config naming `archives` indexes, `patches` patch ones, and one of each kind
    /// of loose files. The groups' it names too aren't there, as on Blizzard's.
    private func store(archives: Int = 40, patches: Int = 5) throws -> Store {
        var s = Store(root: FileManager.default.temporaryDirectory.appending(path: "sp-indexes-\(UUID().uuidString)"))
        try FileManager.default.createDirectory(at: s.data, withIntermediateDirectories: true)
        let root = s.root
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appending(path: "Documents/Data/indices").path)
            try? FileManager.default.removeItem(at: root)
        }
        func add(_ seeds: Range<Int>, _ kind: String) -> String {
            seeds.map { n in
                let i = Self.index(n, blocks: 1 + n % 3)
                s.cdn[sp_cdn_path(kind, i.key) + ".index"] = i.data
                s.keys.append(i.key)
                return i.key
            }.joined(separator: " ")
        }
        let group = Self.md5(Data("group".utf8)).hex
        let text = """
            # CDN Configuration

            archives = \(add(0..<archives, "data"))
            archives-index-size = 1 2 3
            archive-group = \(group)
            patch-archives = \(add(1000..<1000 + patches, "patch")) ../../../../etc/passwd
            patch-archive-group = \(group)
            file-index = \(add(2000..<2001, "data"))
            patch-file-index = \(add(3000..<3001, "patch"))

            """
        s.config = Self.md5(Data(text.utf8)).hex
        s.cdn[sp_cdn_path("config", s.config)] = Data(text.utf8)
        return s
    }

    private func fetcher(_ s: Store, _ log: Log = Log(), servers: [URL] = servers, fetch: SPFetch? = nil,
                         cancel: (@convention(block) () -> Void)? = nil) -> SPIndexFetch {
        let f = SPIndexFetch(data: s.data.path, scratch: s.scratch.path, servers: servers, cdnConfig: s.config,
                             fetch: fetch ?? s.cdn.fetch, cancel: cancel, log: log.add)
        f.reserve = 0
        f.retryAfter = 0.01
        return f
    }

    @discardableResult
    private func run(_ f: SPIndexFetch, limit: Double = 20, stall: Double = 20) -> Double {
        let t = Date()
        f.start()
        f.finish(within: limit, stall: stall) { usleep(UInt32($0 * 1e6)) }
        return Date().timeIntervalSince(t)
    }

    /// Each index there is the CDN's, whole, and the fetch left nothing of its own but its lock.
    private func assertSound(_ s: Store, _ message: String = "", except: Set<String> = [], file: StaticString = #filePath, line: UInt = #line) {
        for name in s.names where !except.contains(name) {
            let key = String(name.dropLast(6))
            let right = s.cdn[sp_cdn_path("data", key) + ".index"] ?? s.cdn[sp_cdn_path("patch", key) + ".index"]
            XCTAssertNotNil(right, "\(message): \(name)", file: file, line: line)
            XCTAssertEqual(try? Data(contentsOf: s.file(key)), right, "\(message): \(name)", file: file, line: line)
        }
        let left = (try? FileManager.default.contentsOfDirectory(atPath: s.scratch.path)) ?? []
        XCTAssertEqual(left.filter { $0 != "lock" }, [], message, file: file, line: line)
    }

    // MARK: Whether an index is whole

    func testAnIndexIsCheckedWhole() {
        let (key, data) = Self.index(7, blocks: 3), other = Self.index(8).key
        XCTAssertTrue(sp_index_whole(data, key))
        XCTAssertFalse(sp_index_whole(data, other))
        XCTAssertFalse(sp_index_whole(data, "../" + key.dropFirst(3)))
        // One byte wrong, wherever it is: the entries, their padding, the table of contents, the footer.
        for at in Array(stride(from: 0, to: data.count, by: 97)) + Array(data.count - 110..<data.count) {
            var d = data
            d[at] ^= 1
            XCTAssertFalse(sp_index_whole(d, key), "byte \(at)")
        }
        for n in [0, 1, 27, 28, 29, 4096, data.count / 2, data.count - 1] {
            XCTAssertFalse(sp_index_whole(data.prefix(n), key), "\(n) bytes")
            XCTAssertFalse(sp_index_whole(data.suffix(n), key), "the last \(n) bytes")  // the right footer, and too little before it
        }
        XCTAssertFalse(sp_index_whole(data + Data([0]), key))
        XCTAssertFalse(sp_index_whole(Data([0]) + data, key))
        // Footers that are their own name's, with sizes that make no sense.
        for (offset, value) in [(11, 0), (11, 255), (14, 0), (14, 255), (15, 0), (15, 255)] {
            var d = data
            d[d.count - 28 + offset] = UInt8(value)
            XCTAssertFalse(sp_index_whole(d, Self.md5(d.suffix(28)).hex), "byte \(offset) = \(value)")
        }
    }

    // MARK: A fetch

    func testAnEmptyStoreGetsEveryIndexOnce() throws {
        let s = try store(), log = Log(), f = fetcher(s, log)
        run(f)
        XCTAssertTrue(f.finished)
        XCTAssertEqual(s.names, s.wanted)
        assertSound(s)
        XCTAssertEqual(f.placed, 47)
        // Each asked for once, with the config, all from the first server; nothing for the groups or the bad name.
        XCTAssertEqual(s.cdn.requests.count, 48)
        XCTAssertTrue(s.cdn.requests.allSatisfy { $0.host() == "a.test" })
        // The config stays out of the game data.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: s.data.path), ["indices"])
        XCTAssertTrue(log.text.contains("47 of 47 missing put in place"), log.text)
        let mode = try FileManager.default.attributesOfItem(atPath: s.file(s.keys[0]).path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o644)

        // The next start, with the config in the game data as an Update leaves it: no request, and no word of it.
        let path = s.data.appending(path: sp_cdn_path("config", s.config))
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try XCTUnwrap(s.cdn[sp_cdn_path("config", s.config)]).write(to: path)
        s.cdn.forget()
        let quiet = Log(), again = fetcher(s, quiet)
        again.start()
        while !again.finished { usleep(1000) }
        again.finish(within: 10, stall: 3) { _ in XCTFail("waited") }
        XCTAssertEqual(s.cdn.requests, [])
        XCTAssertEqual(quiet.text, "")
    }

    /// A patch: only what's new is fetched, and a file that's there stays, even one with the wrong bytes.
    func testOnlyMissingOnesAreFetched() throws {
        let s = try store()
        try FileManager.default.createDirectory(at: s.data.appending(path: "indices"), withIntermediateDirectories: true)
        for key in s.keys.prefix(30) { try XCTUnwrap(s.cdn[sp_cdn_path("data", key) + ".index"]).write(to: s.file(key)) }
        let odd = s.file(s.keys[0])
        try Data("the client's own".utf8).write(to: odd)
        let before = try FileManager.default.attributesOfItem(atPath: odd.path)
        let f = fetcher(s)
        run(f)
        XCTAssertEqual(f.missing, 17)
        XCTAssertEqual(f.placed, 17)
        XCTAssertEqual(s.cdn.requests.count, 18)
        XCTAssertEqual(s.names, s.wanted)
        let after = try FileManager.default.attributesOfItem(atPath: odd.path)
        XCTAssertEqual(try Data(contentsOf: odd), Data("the client's own".utf8))
        XCTAssertEqual(after[.systemFileNumber] as? Int, before[.systemFileNumber] as? Int)
        XCTAssertEqual(after[.modificationDate] as? Date, before[.modificationDate] as? Date)
        assertSound(s, except: [odd.lastPathComponent])
    }

    /// Wrong, cut short, or grown answers: never put in place, and the other server's is.
    func testBadAnswersNeverReachTheStore() throws {
        let faults: [(String, (Data) -> Data)] = [
            ("a byte wrong", { var d = $0; d[100] ^= 1; return d }), ("half", { $0.prefix($0.count / 2) }), ("empty", { _ in Data() }),
            ("grown", { $0 + Data([0]) }), ("a page", { _ in Data("<html>sign in to this Wi-Fi</html>".utf8) }),
            ("another index", { _ in Self.index(99_999).data }),
        ]
        for (name, fault) in faults {
            let s = try store()
            s.cdn.fault = { [cdn = s.cdn] url, _ in
                guard url.host() == "a.test", url.path().hasSuffix(".index") else { return nil }
                return (fault(cdn[url.pathComponents.dropFirst(3).joined(separator: "/")]!), nil)
            }
            let f = fetcher(s)
            run(f)
            XCTAssertEqual(s.names, s.wanted, name)
            assertSound(s, name)

            // From both: none, after about a round of tries.
            let bad = try store(), log = Log()
            bad.cdn.fault = { [cdn = bad.cdn] url, _ in
                guard url.path().hasSuffix(".index") else { return nil }
                return (fault(cdn[url.pathComponents.dropFirst(3).joined(separator: "/")]!), nil)
            }
            run(fetcher(bad, log))
            XCTAssertEqual(bad.names, [], name)
            XCTAssertLessThan(bad.cdn.requests.count, 140, name)
            XCTAssertTrue(log.text.contains("the game fetches the rest: an index doesn't match its name"), log.text)
            assertSound(bad, name)
        }
    }

    func testOfflineEndsAtOnce() throws {
        for config in [false, true] {  // offline from the config on, or after it
            let s = try store(archives: 1500), log = Log()
            s.cdn.fault = { url, _ in config && url.path().contains("/config/") ? nil : (nil, "NSURLErrorDomain -1009") }
            let f = fetcher(s, log)
            XCTAssertLessThan(run(f), 5)
            XCTAssertTrue(f.finished)
            XCTAssertEqual(s.names, [])
            XCTAssertLessThan(s.cdn.requests.count, 140)
            XCTAssertTrue(log.text.contains("NSURLErrorDomain -1009"), log.text)
            assertSound(s)
        }
    }

    /// Requests that all die once (iOS suspended the app): asked for again, and every index comes.
    func testADropIsTriedAgain() throws {
        let s = try store()
        s.cdn.fault = { _, n in (5..<37).contains(n) ? (nil, "NSURLErrorDomain -1005") : nil }
        run(fetcher(s))
        XCTAssertEqual(s.names, s.wanted)
        assertSound(s)
    }

    /// Ones the CDN doesn't have don't keep the others out.
    func testMissingOnTheCDN() throws {
        let s = try store(), log = Log()
        let gone = s.keys.prefix(3).map { key -> String in
            s.cdn[sp_cdn_path("data", key) + ".index"] = nil
            return key + ".index"
        }
        let f = fetcher(s, log)
        run(f)
        XCTAssertEqual(s.names, s.wanted.filter { !gone.contains($0) })
        XCTAssertEqual(f.placed, 44)
        XCTAssertTrue(log.text.contains("44 of 47") && log.text.contains("not all: HTTP 404"), log.text)
        assertSound(s)
    }

    func testABadConfigOrRowFetchesNothing() throws {
        var s = try store()
        s.cdn[sp_cdn_path("config", s.config)] = Data("archives = \(s.keys[0])\n".utf8)  // not what its name says
        run(fetcher(s))
        XCTAssertEqual(s.names, [])
        for config in ["", "../../x", String(repeating: "Z", count: 32)] {
            s.config = config
            s.cdn.forget()
            let f = fetcher(s)
            run(f)
            XCTAssertTrue(f.finished)
            XCTAssertEqual(s.cdn.requests, [], config)
        }
        let none = try store(), f = fetcher(none, servers: [])
        run(f)
        XCTAssertTrue(f.finished)
        XCTAssertEqual(none.names, [])
    }

    // MARK: Stopping

    /// The start's wait ends at its limit, or once nothing new comes, and from then on the store doesn't change, even
    /// when answers still arrive. The next start fetches only the rest.
    func testTheWaitIsShortAndNothingLandsAfterIt() throws {
        for (limit, stall, reason) in [(0.4, 9.0, "stopped after a"), (9.0, 0.4, "stopped with nothing new")] {
            let s = try store(archives: 200), log = Log(), gate = DispatchSemaphore(value: 0)
            s.cdn.fault = { _, n in
                if n > 60 { gate.wait(); gate.signal() }
                return nil
            }
            let f = fetcher(s, log)
            XCTAssertLessThan(run(f, limit: limit, stall: stall), 3)  // the wait, and a second for the threads
            let then = s.names
            XCTAssertGreaterThan(then.count, 30)
            XCTAssertLessThan(then.count, 70)
            XCTAssertFalse(f.finished)
            gate.signal()  // every held answer comes now, whole
            for _ in 0..<500 where !f.finished { usleep(10_000) }
            XCTAssertTrue(f.finished)
            XCTAssertEqual(s.names, then, "put in place after the stop")
            XCTAssertTrue(log.text.contains(reason), log.text)
            assertSound(s)

            s.cdn.fault = nil
            s.cdn.forget()
            run(fetcher(s))
            XCTAssertEqual(s.names, s.wanted)
            XCTAssertEqual(s.cdn.requests.count, s.wanted.count - then.count + 1)
            assertSound(s)
        }
    }

    /// A launch killed halfway: what it left of its own goes, what it had put in place stays, and the rest is fetched.
    func testGoesOnAfterAKill() throws {
        let s = try store()
        try FileManager.default.createDirectory(at: s.scratch, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: s.data.appending(path: "indices"), withIntermediateDirectories: true)
        try Data().write(to: s.scratch.appending(path: "lock"))
        for key in s.keys.prefix(8) { try Data("cut sh".utf8).write(to: s.scratch.appending(path: "\(key).index.aaaaaa.part")) }
        for key in s.keys.prefix(5) { try XCTUnwrap(s.cdn[sp_cdn_path("data", key) + ".index"]).write(to: s.file(key)) }
        run(fetcher(s))
        XCTAssertEqual(s.names, s.wanted)
        XCTAssertEqual(s.cdn.requests.count, 43)
        assertSound(s)
    }

    func testTwoLaunchesAtOnce() throws {
        let s = try store(), gate = DispatchSemaphore(value: 0), log = Log()
        s.cdn.fault = { _, n in
            if n > 10 { gate.wait(); gate.signal() }
            return nil
        }
        let first = fetcher(s), second = fetcher(s, log)
        first.start()
        for _ in 0..<500 where s.cdn.requests.count < 12 { usleep(10_000) }
        let asked = s.cdn.requests.count
        XCTAssertLessThan(run(second), 2)
        XCTAssertTrue(second.finished)
        XCTAssertTrue(log.text.contains("another fetch is running"), log.text)
        XCTAssertLessThan(s.cdn.requests.count, asked + 17)  // the second asked for none (the first may have)
        XCTAssertEqual(second.placed, 0)
        gate.signal()
        first.finish(within: 20, stall: 20) { usleep(UInt32($0 * 1e6)) }
        XCTAssertEqual(s.names, s.wanted)
        assertSound(s)
    }

    /// A file that turned up since the store was listed (the companion's copy, say) stays.
    func testAFileThatTurnsUpMeanwhileStays() throws {
        let s = try store(), theirs = s.file(s.keys[20])
        s.cdn.fault = { url, _ in
            if url.lastPathComponent == theirs.lastPathComponent { try? Data("theirs".utf8).write(to: theirs) }
            return nil
        }
        let f = fetcher(s)
        run(f)
        XCTAssertEqual(try Data(contentsOf: theirs), Data("theirs".utf8))
        XCTAssertEqual(f.placed, 46)
        assertSound(s, except: [theirs.lastPathComponent])
    }

    // MARK: The disk

    func testRoomIsLeftOnTheDisk() throws {
        let s = try store(), log = Log(), f = fetcher(s, log)
        f.reserve = 2_000_000_000
        f.freeBytes = { 2_000_000_100 }
        run(f)
        XCTAssertEqual(s.names, [])
        XCTAssertTrue(log.text.contains("the disk is nearly full"), log.text)
        assertSound(s)

        // Room for some of them: it stops there.
        let some = try store(archives: 200), g = fetcher(some)
        g.reserve = 2_000_000_000
        g.freeBytes = { 2_000_000_000 + UInt64(max(0, 20 - some.names.count)) * 100_000 }
        run(g)
        XCTAssertGreaterThan(some.names.count, 0)
        XCTAssertLessThan(some.names.count, 40)
        assertSound(some)
        XCTAssertEqual(SPIndexFetch(data: "/", scratch: "/", servers: [], cdnConfig: "", fetch: s.cdn.fetch, cancel: nil, log: nil).reserve,
                       2_000_000_000)
    }

    func testAStoreThatCantBeWritten() throws {
        let s = try store(), log = Log(), indices = s.data.appending(path: "indices")
        try FileManager.default.createDirectory(at: indices, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: indices.path)
        let f = fetcher(s, log)
        run(f)
        XCTAssertTrue(f.finished)
        XCTAssertEqual(s.names, [])
        XCTAssertTrue(log.text.contains("couldn't write (errno 13)"), log.text)
        assertSound(s)
    }

    // MARK: The device's requests

    func testItNeverUsesCellularOrLowDataMode() {
        let c = sp_index_session_config()
        XCTAssertFalse(c.allowsExpensiveNetworkAccess)
        XCTAssertFalse(c.allowsConstrainedNetworkAccess)
        XCTAssertFalse(c.waitsForConnectivity)
    }

    /// Over real connections, and a server that stops answering: the wait ends, and so do the threads.
    func testOverRealRequests() throws {
        let s = try store(), hold = Log()
        let listener = try NWListener(using: .tcp, on: .any), ready = DispatchSemaphore(value: 0), queue = DispatchQueue(label: "sp-index-server")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [cdn = s.cdn] c in
            c.start(queue: queue)
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { request, _, _, _ in
                let path = String(decoding: request ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let body = cdn[path.split(separator: "/").dropFirst(2).joined(separator: "/")]
                if !hold.text.isEmpty, path.hasSuffix(".index") { return }  // the connection stays open, silent
                let head = "HTTP/1.1 \(body == nil ? 404 : 200) X\r\nContent-Length: \(body?.count ?? 0)\r\nConnection: close\r\n\r\n"
                c.send(content: Data(head.utf8) + (body ?? Data()), isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            }
        }
        listener.start(queue: queue)
        addTeardownBlock { listener.cancel() }
        XCTAssertEqual(ready.wait(timeout: .now() + 10), .success)
        let base = URL(string: "http://127.0.0.1:\(try XCTUnwrap(listener.port).rawValue)/tpr/wow")!
        func live(_ log: Log) -> SPIndexFetch {
            var cancel: (@convention(block) () -> Void)?
            let fetch = sp_index_session(&cancel)
            return fetcher(s, log, servers: [base], fetch: fetch, cancel: cancel)
        }
        hold.add("hold")
        let log = Log(), held = live(log)
        XCTAssertLessThan(run(held, limit: 9, stall: 0.5), 2)
        XCTAssertTrue(held.finished, "the stop didn't end its requests")
        XCTAssertEqual(s.names, [])
        XCTAssertTrue(log.text.contains("stopped with nothing new"), log.text)

        let go = try store()  // the same indexes, served again
        XCTAssertEqual(go.keys, s.keys)
        listener.newConnectionHandler = { [cdn = s.cdn] c in
            c.start(queue: queue)
            c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { request, _, _, _ in
                let path = String(decoding: request ?? Data(), as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let body = cdn[path.split(separator: "/").dropFirst(2).joined(separator: "/")] ?? Data()
                let head = "HTTP/1.1 200 X\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                c.send(content: Data(head.utf8) + body, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
            }
        }
        run(live(Log()))
        XCTAssertEqual(s.names, s.wanted)
        assertSound(s)
    }
}

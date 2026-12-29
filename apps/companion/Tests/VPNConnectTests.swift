import XCTest

/// The launcher's connects while it waits for the loopback VPN (apps/client/spconnect.m), against ports on
/// 127.0.0.1 standing in for 10.7.0.1: the VPN on, off (nothing answers), refused, and coming on late.
final class VPNConnectTests: XCTestCase {
    /// A port of our own.
    final class Port {
        enum Kind { case answers, refuses, silent }
        let fd: Int32
        private(set) var address = sockaddr_in()
        private var fill: [Int32] = []
        private var peers: [Int32] = []
        private var woken = false
        private var usesSocketpair = false

        private static let tableLock = NSLock()
        private static var silentPorts: [in_port_t: Port] = [:]
        private static var trackedFds: Set<Int32> = []

        /// Whether `listen(fd, 1)` with a full queue actually drops SYNs on this Mac's loopback.
        /// Some virtualized macOS kernels reset or accept instead of dropping; in that case `.silent`
        /// falls back to a full-send-buffer `socketpair` that blocks `poll(POLLOUT)` until timeout or `wake()`.
        static let loopbackDropsFullQueue: Bool = {
            if ProcessInfo.processInfo.environment["SP_TEST_FORCE_SOCKETPAIR_SILENT"] == "1" { return false }
            let srv = socket(AF_INET, SOCK_STREAM, 0)
            guard srv >= 0 else { return false }
            defer { close(srv) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(srv, $0, size) == 0 && getsockname(srv, $0, &size) == 0 && listen(srv, 1) == 0
                }
            }
            guard bound else { return false }
            var fillers: [Int32] = []
            defer { fillers.forEach { close($0) } }
            for _ in 0..<8 {
                let c = socket(AF_INET, SOCK_STREAM, 0)
                if c < 0 { break }
                _ = fcntl(c, F_SETFL, O_NONBLOCK)
                _ = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c, $0, size) }
                }
                fillers.append(c)
            }
            usleep(20000)
            let probe = socket(AF_INET, SOCK_STREAM, 0)
            guard probe >= 0 else { return false }
            defer { close(probe) }
            _ = fcntl(probe, F_SETFL, O_NONBLOCK)
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, size) }
            }
            guard rc < 0 && errno == EINPROGRESS else { return false }
            var pfd = pollfd(fd: probe, events: Int16(POLLOUT), revents: 0)
            return poll(&pfd, 1, 60) == 0
        }()

        private static let beginOverride: @convention(c) (UnsafePointer<sockaddr>, socklen_t, UnsafeMutablePointer<Int32>) -> Int32 = { a, size, err in
            if a.pointee.sa_family == sa_family_t(AF_INET) {
                let sinPort = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_port }
                let silent: Port? = tableLock.withLock { silentPorts[sinPort] }
                if let silent {
                    return silent.openSilentFd(err: err)
                }
            }
            let fd = socket(Int32(a.pointee.sa_family), SOCK_STREAM, 0)
            if fd < 0 {
                err.pointee = errno
                return -1
            }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            err.pointee = connect(fd, a, size) == 0 ? 0 : errno
            if err.pointee == EINPROGRESS { return fd }
            close(fd)
            return -1
        }

        private func openSilentFd(err: UnsafeMutablePointer<Int32>) -> Int32 {
            return Self.tableLock.withLock {
                if woken {
                    err.pointee = 0
                    return -1
                }
                var sv: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else {
                    err.pointee = errno
                    return -1
                }
                _ = fcntl(sv[0], F_SETFL, O_NONBLOCK)
                _ = fcntl(sv[1], F_SETFL, O_NONBLOCK)
                var buf = [UInt8](repeating: 0, count: 4096)
                while write(sv[0], &buf, buf.count) > 0 {}
                peers.append(sv[1])
                Self.trackedFds.insert(sv[0])
                err.pointee = EINPROGRESS
                return sv[0]
            }
        }

        static func openTrackedCount() -> Int {
            tableLock.withLock {
                trackedFds = trackedFds.filter { fcntl($0, F_GETFD) != -1 }
                return trackedFds.count
            }
        }

        init(_ kind: Kind) {
            fd = socket(AF_INET, SOCK_STREAM, 0)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    precondition(Darwin.bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0)
                }
            }
            // Port 1, which nothing listens on, refuses. (One bound but not listening doesn't on a Mac whose
            // firewall is in stealth mode.) Listening with its queue full, a port drops each SYN, as the network
            // does with 10.7.0.1's while the VPN is off.
            if kind == .refuses {
                address.sin_port = in_port_t(1).bigEndian
            } else if kind == .silent && !Self.loopbackDropsFullQueue {
                usesSocketpair = true
                Self.tableLock.withLock {
                    Self.silentPorts[address.sin_port] = self
                    sp_connect_begin_override = Self.beginOverride
                }
            } else {
                listen(fd, kind == .silent ? 1 : 64)
                if kind == .silent {
                    for _ in 0..<8 {
                        let c = socket(AF_INET, SOCK_STREAM, 0)
                        _ = fcntl(c, F_SETFL, O_NONBLOCK)
                        _ = withUnsafePointer(to: &address) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c, $0, size) }
                        }
                        fill.append(c)
                    }
                    usleep(20000)
                }
            }
        }

        /// A silent port starts answering, the SYNs sent again to it included.
        func wake() {
            if usesSocketpair {
                let toDrain: [Int32] = Self.tableLock.withLock {
                    woken = true
                    return peers
                }
                var buf = [UInt8](repeating: 0, count: 65536)
                for p in toDrain {
                    while read(p, &buf, buf.count) > 0 {}
                }
                return
            }
            fill.forEach { close($0) }
            fill = []
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            for _ in 0..<200 {
                while case let c = accept(fd, nil, nil), c >= 0 { close(c) }
                usleep(10000)
            }
        }

        deinit {
            if usesSocketpair {
                Self.tableLock.withLock {
                    Self.silentPorts.removeValue(forKey: address.sin_port)
                    if Self.silentPorts.isEmpty { sp_connect_begin_override = nil }
                    peers.forEach { close($0) }
                    peers = []
                }
            }
            fill.forEach { close($0) }
            close(fd)
        }
    }

    static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }

    static func once(_ port: Port) -> Int32 {
        var a = port.address
        return withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp_connect($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    /// This process's TCP sockets: what a wait left open shows here.
    static func sockets() -> Int {
        let inet = (0..<getdtablesize()).filter {
            var type: Int32 = 0, size = socklen_t(4), name = sockaddr_storage(), length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            guard getsockopt($0, SOL_SOCKET, SO_TYPE, &type, &size) == 0, type == SOCK_STREAM else { return false }
            let fd = $0
            return withUnsafeMutablePointer(to: &name) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            } == 0 && name.ss_family == sa_family_t(AF_INET)
        }.count
        return inet + Port.openTrackedCount()
    }

    func testOneConnect() {
        XCTAssertEqual(Self.once(Port(.answers)), 0)
        XCTAssertEqual(Self.once(Port(.refuses)), ECONNREFUSED)
        let t = Self.now()
        XCTAssertEqual(Self.once(Port(.silent)), ETIMEDOUT)
        XCTAssertEqual(Self.now() - t, SPConnectSeconds, accuracy: 0.5)
    }

    func testOnFromTheStart() {
        let up = Port(.answers), t = Self.now()
        XCTAssertEqual(sp_connect_tries(5, { up.address }, { _ in .stop }), 0)
        XCTAssertLessThan(Self.now() - t, 0.5)
    }

    /// The VPN comes on at some moment of the wait, and only a connect begun after that goes through: each is
    /// noticed well within a second (a try at a time, 3 s each and 1 s between, took up to 4).
    func testNoticedSoonWheneverItComesOn() {
        let off = Port(.silent), up = Port(.answers)
        let at = [0.6, 1.3, 2.1, 2.9, 3.2, 3.7, 4.4, 5.0], lock = NSLock()
        var late: [Double] = []
        DispatchQueue.concurrentPerform(iterations: at.count) { i in
            let on = Self.now() + at[i]
            let err = sp_connect_tries(15, { Self.now() < on ? off.address : up.address }, { _ in .goOn })
            lock.withLock { late.append(err == 0 ? Self.now() - on : .infinity) }
        }
        XCTAssertLessThan(late.max()!, 1, "\(late)")
    }

    /// A connect already under way when the VPN comes on ends the wait too, when its packets get through.
    func testAnEarlierConnectCounts() {
        let port = Port(.silent)
        var tries = 0
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { port.wake() }
        let off = Port(.silent)
        XCTAssertEqual(sp_connect_tries(8, { tries += 1; return tries == 1 ? port.address : off.address }, { _ in .stop }), 0)
    }

    /// Never on: it ends when it should, with the timeout heard, a bounded number of sockets, and none left.
    func testNeverOn() {
        let off = Port(.silent), before = Self.sockets(), t = Self.now()
        var tries = 0, open = 0, heard: [Int32] = []
        let err = sp_connect_tries(4.5, { tries += 1; open = max(open, Self.sockets() - before); return off.address },
                                   { heard.append($0); return .goOn })
        XCTAssertEqual(err, ETIMEDOUT)
        XCTAssertEqual(Self.now() - t, 4.5, accuracy: 0.4)
        XCTAssertEqual(Set(heard), [ETIMEDOUT])
        XCTAssertLessThanOrEqual(tries, 20)
        XCTAssertLessThanOrEqual(open, 13)
        XCTAssertEqual(Self.sockets(), before)
    }

    // ---- the first connect, and Slashplayed's own VPN started beside it

    /// Of every state the VPNs can be in, one lets Slashplayed's start before the connect has failed: set up, off,
    /// the one chosen in Settings and used last, no other on, and nothing the person said against it.
    func testOnlyOneStateStartsIt() {
        for bits in 0..<64 {
            let b = (0..<6).map { ObjCBool(bits >> $0 & 1 == 1) }
            let v = SPVPNs(off: b[0], chosen: b[1], used: b[2], others: b[3], mine: b[4], declined: b[5])
            XCTAssertEqual(sp_vpn_may_start(v), bits == 0b000111, "\(v)")
        }
    }

    /// Of every state the VPNs can be in, only two ask early: Slashplayed's own set up and off, used last, another
    /// VPN on, and nothing the person said against it (whether Slashplayed's is enabled or not). Never overlaps
    /// with starting early.
    func testOnlyTwoStatesAskEarly() {
        for bits in 0..<64 {
            let b = (0..<6).map { ObjCBool(bits >> $0 & 1 == 1) }
            let v = SPVPNs(off: b[0], chosen: b[1], used: b[2], others: b[3], mine: b[4], declined: b[5])
            let ask = sp_vpn_may_ask(v)
            XCTAssertEqual(ask, bits == 0b001101 || bits == 0b001111, "\(v)")
            XCTAssertFalse(ask && sp_vpn_may_start(v), "\(v)")
        }
    }

    static func meanwhile(_ port: Port, _ each: @escaping (Double) -> SPMeanwhile) -> (err: Int32, seconds: Double, calls: Int) {
        let t = now()
        var calls = 0
        let err = sp_connect_meanwhile(port.address, 0.25, { usleep(useconds_t($0 * 1e6)) }, { calls += 1; return now() - t > 10 ? .done : each(now() - t) })
        return (err, now() - t, calls)
    }

    /// With an answer, a refusal included, nothing else is even looked at.
    func testAnAnswerComesFirst() {
        for (port, err) in [(Port(.answers), 0), (Port(.refuses), ECONNREFUSED)] {
            let r = Self.meanwhile(port) { _ in .started }
            XCTAssertEqual(r.err, err)
            XCTAssertEqual(r.calls, 0)
            XCTAssertLessThan(r.seconds, 0.25)
        }
    }

    func testNothingStartedHasTheWholeConnect() {
        let r = Self.meanwhile(Port(.silent)) { _ in .nothing }
        XCTAssertEqual(r.err, ETIMEDOUT)
        XCTAssertEqual(r.seconds, SPConnectSeconds, accuracy: 0.5)
    }

    /// Something started that fails leaves the connect its time, and its own answer, not a timeout sooner.
    func testAFailedStartLeavesTheConnectItsTime() {
        let r = Self.meanwhile(Port(.silent)) { $0 < 0.6 ? .started : .nothing }
        XCTAssertEqual(r.err, ETIMEDOUT)
        XCTAssertEqual(r.seconds, SPConnectSeconds, accuracy: 0.5)
    }

    /// Nothing is started once the connect's time is up, however long the thread was held up before.
    func testNothingStartsPastTheConnectsTime() {
        var late = false
        let port = Port(.silent), t = Self.now()
        _ = sp_connect_meanwhile(port.address, 0.25, { _ in sleep(4) }, { late = late || Self.now() - t > SPConnectSeconds; return .nothing })
        XCTAssertFalse(late)
    }

    /// Something started that takes longer than a connect is given, and then is done.
    func testStartedIsWaitedFor() {
        let before = Self.sockets(), port = Port(.silent), held = Self.sockets()
        let r = Self.meanwhile(port) { $0 < 3.5 ? .started : .done }
        XCTAssertEqual(r.err, ETIMEDOUT)
        XCTAssertEqual(r.seconds, 3.5, accuracy: 0.4)
        XCTAssertEqual(Self.sockets(), held)
        XCTAssertGreaterThan(held, before)
    }

    /// The connect goes through while something is starting: that ends it, whatever became of the start.
    func testAConnectThatGoesThroughWins() {
        let port = Port(.silent)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { port.wake() }
        let r = Self.meanwhile(port) { _ in .started }
        XCTAssertEqual(r.err, 0)
        XCTAssertLessThan(r.seconds, 5)
    }

    func testItSlowsDown() {
        XCTAssertEqual(sp_connect_step(0), 0.25)
        XCTAssertEqual(sp_connect_step(29), 0.25)
        XCTAssertEqual(sp_connect_step(31), 1)
        XCTAssertEqual(sp_connect_step(121), .infinity)
    }

    /// Refused: heard at once, tried again at the step (no busy loop), and stopping closes the others.
    func testRefused() {
        let port = Port(.refuses), before = Self.sockets()
        var heard = 0
        XCTAssertEqual(sp_connect_tries(2, { port.address }, { XCTAssertEqual($0, ECONNREFUSED); heard += 1; return .goOn }), ECONNREFUSED)
        XCTAssertTrue((4...10).contains(heard), "\(heard)")
        let off = Port(.silent), t = Self.now()
        let held = Self.sockets()
        var tries = 0
        XCTAssertEqual(sp_connect_tries(8, { tries += 1; return tries < 4 ? off.address : port.address }, { _ in .stop }), ECONNREFUSED)
        XCTAssertLessThan(Self.now() - t, 2)
        XCTAssertEqual(Self.sockets(), held)
        XCTAssertLessThanOrEqual(before, held)
    }

    /// Once a connect is refused (the VPN on, its services not answering), those begun before it, whose
    /// timeouts are still to come, aren't heard: they'd say the VPN is off.
    func testAnOlderTryIsNotHeardAfterANewerOne() {
        let off = Port(.silent), refuses = Port(.refuses)
        var tries = 0, heard: [Int32] = []
        _ = sp_connect_tries(5, { tries += 1; return tries < 6 ? off.address : refuses.address }, { heard.append($0); return .goOn })
        XCTAssertEqual(Set(heard), [ECONNREFUSED])
    }

    /// A search found another port: the next try goes there at once, and nothing of the old port is heard.
    func testStartOver() {
        let refuses = Port(.refuses), up = Port(.answers)
        var found = false, heard = 0
        let t = Self.now()
        XCTAssertEqual(sp_connect_tries(8, { found ? up.address : refuses.address }, { _ in heard += 1; found = true; return .startOver }), 0)
        XCTAssertEqual(heard, 1)
        XCTAssertLessThan(Self.now() - t, 0.5)
    }

    /// On for a moment, off, then on again: a moment longer than a step is enough.
    func testFlapping() {
        let off = Port(.silent), up = Port(.answers), t = Self.now()
        XCTAssertEqual(sp_connect_tries(8, { (1.1..<1.7).contains(Self.now() - t) ? up.address : off.address }, { _ in .goOn }), 0)
        XCTAssertLessThan(Self.now() - t, 2.5)
    }

    /// Suspended in the middle (the person in the VPN's app) and back with the VPN on: noticed at once, with
    /// nothing heard from the tries that ran out meanwhile.
    func testSuspended() {
        let off = Port(.silent), up = Port(.answers), before = Self.sockets()
        var on = false, heard: [Int32] = [], err: Int32 = -1, ended = 0.0, port = mach_port_t(MACH_PORT_NULL)
        let started = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            port = pthread_mach_thread_np(pthread_self())
            started.signal()
            err = sp_connect_tries(20, { on ? up.address : off.address }, { heard.append($0); return .goOn })
            ended = Self.now()
            done.signal()
        }
        started.wait()
        usleep(1_100_000)
        XCTAssertEqual(thread_suspend(port), KERN_SUCCESS)
        usleep(4_500_000)
        on = true
        let back = Self.now()
        XCTAssertEqual(thread_resume(port), KERN_SUCCESS)
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(err, 0)
        XCTAssertLessThan(ended - back, 1)
        XCTAssertEqual(heard, [])
        XCTAssertEqual(Self.sockets(), before)
    }
}

import XCTest

/// SP_STAY_CONNECTED's decisions (shims/appkit/spstay.h), on a made-up clock: how long the game is kept running
/// while the player is away, everything that ends it sooner, memory warnings and growth, system pressure, heat,
/// the way back, and what the log says of it.
final class StayConnectedTests: XCTestCase {
    private static let mb: UInt64 = 1 << 20

    /// A trip to the background, ticked once a second as spstay.m does.
    private struct Trip {
        var state = spstay()
        var facts = spstay_facts(now: 1000, cpu: 50, links: 2, room: .max, warnings: 0,
                                 pressure: SPSTAY_PRESSURE_NORMAL, interrupted: false, other_audio: false,
                                 serious: false, critical: false, low_power: false)

        mutating func leave() -> spstay_why { spstay_leave(&state, &facts) }

        /// The first reason to stop, and the seconds into the trip it came at.
        mutating func run(_ seconds: Int, cpuPerSecond: Double = 0.02,
                          _ change: (Int, inout spstay_facts) -> Void = { _, _ in }) -> (why: spstay_why, at: Double)? {
            for second in 1...seconds {
                facts.now += 1
                facts.cpu += cpuPerSecond
                change(second, &facts)
                let why = spstay_tick(&state, &facts)
                if why != SPSTAY_GO { return (why, facts.now - state.left) }
            }
            return nil
        }

        mutating func back() -> (awake: Double, text: String) {
            let awake = spstay_back(&state, facts.now)
            var text = [CChar](repeating: 0, count: 256)
            spstay_back_text(&state, facts.now, awake, &text, text.count)
            return (awake, String(cString: text))
        }
    }

    func testTwoMinutesAwayIsKeptRunningThroughout() {
        var trip = Trip()
        XCTAssertEqual(trip.leave(), SPSTAY_GO)
        XCTAssertNil(trip.run(126))
        let back = trip.back()
        XCTAssertEqual(back.awake, 126)
        XCTAssertEqual(back.text, "back after 126 s, kept running for 126 s")
    }

    func testItEndsAtFiveMinutesAndOnlyOnce() {
        var trip = Trip()
        _ = trip.leave()
        let stop = trip.run(1000)
        XCTAssertEqual(stop?.why, SPSTAY_TIME)
        XCTAssertEqual(stop?.at, 300)
        XCTAssertFalse(trip.state.awake)
        XCTAssertNil(trip.run(20))
        // Suspended from then on, as without this: no tick, then the way back.
        trip.facts.now += 600
        let back = trip.back()
        XCTAssertEqual(back.awake, 300)
        XCTAssertEqual(back.text, "back after 920 s, kept running for 300 s until the 5 minutes are up; suspended 320 s after leaving, for 600 s")
    }

    /// The way back comes in the same second as the limit, before the tick or after it.
    func testComingBackAsTheLimitEnds() {
        var before = Trip()
        _ = before.leave()
        XCTAssertNil(before.run(299))
        before.facts.now += 1
        XCTAssertEqual(before.back().awake, 300)
        XCTAssertEqual(spstay_tick(&before.state, &before.facts), SPSTAY_GO, "a tick after the way back does nothing")

        var after = Trip()
        _ = after.leave()
        XCTAssertEqual(after.run(300)?.why, SPSTAY_TIME)
        XCTAssertEqual(after.back().awake, 300)
        XCTAssertEqual(after.leave(), SPSTAY_GO, "the next trip starts over")
        XCTAssertEqual(after.run(400)?.at, 300)
    }

    func testEverythingThatEndsItSooner() {
        let cases: [(spstay_why, (inout spstay_facts) -> Void)] = [
            (SPSTAY_NO_LINK, { $0.links = 0 }),
            (SPSTAY_INTERRUPTED, { $0.interrupted = true }),
            (SPSTAY_OTHER_AUDIO, { $0.other_audio = true }),
            (SPSTAY_HEAT, { $0.critical = true }),
            (SPSTAY_LOW_POWER, { $0.low_power = true }),
            (SPSTAY_WARNING, { $0.warnings += 1 }),  // room is unknown (.max): must stop at once
            (SPSTAY_PRESSURE, { $0.pressure = SPSTAY_PRESSURE_CRITICAL }),
            (SPSTAY_MEMORY, { $0.room = 200 * Self.mb }),
        ]
        for (why, change) in cases {
            var trip = Trip()
            _ = trip.leave()
            let stop = trip.run(300) { second, facts in if second == 40 { change(&facts) } }
            XCTAssertEqual(stop?.why, why)
            XCTAssertEqual(stop?.at, 40, "\(why)")
            XCTAssertTrue(trip.back().text.contains("kept running for 40 s until " + String(cString: spstay_why_text(why))))
        }
    }

    /// What's already so on leaving: it isn't kept running at all, except beside music that was playing before.
    func testWhatIsAlreadySoOnLeaving() {
        let cases: [(spstay_why, (inout spstay_facts) -> Void)] = [
            (SPSTAY_NO_LINK, { $0.links = 0 }),
            (SPSTAY_NO_LINK, { $0.links = -1 }),
            (SPSTAY_INTERRUPTED, { $0.interrupted = true }),
            (SPSTAY_HEAT, { $0.critical = true }),
            (SPSTAY_LOW_POWER, { $0.low_power = true }),
            (SPSTAY_PRESSURE, { $0.pressure = SPSTAY_PRESSURE_CRITICAL }),
            (SPSTAY_GO, { $0.other_audio = true }),
            (SPSTAY_GO, { $0.serious = true }),
        ]
        for (why, change) in cases {
            var trip = Trip()
            change(&trip.facts)
            XCTAssertEqual(trip.leave(), why)
            XCTAssertNil(trip.run(60))
            XCTAssertEqual(trip.back().awake, why == SPSTAY_GO ? 60 : 0)
        }
        var none = Trip()
        none.facts.links = 0
        _ = none.leave()
        XCTAssertNil(none.run(10))
        XCTAssertEqual(none.back().text, "back after 10 s, not kept running (no server connection)")
    }

    /// Music paused and started again while away is another app taking the audio.
    func testMusicThatStartsAgainEndsIt() {
        var trip = Trip()
        trip.facts.other_audio = true
        _ = trip.leave()
        let stop = trip.run(300) { second, facts in facts.other_audio = second < 20 || second >= 50 }
        XCTAssertEqual(stop?.why, SPSTAY_OTHER_AUDIO)
        XCTAssertEqual(stop?.at, 50)
    }

    /// The footprint falls only after a second or more, so a full one right after leaving says nothing yet.
    func testMemoryCountsOnlyOnceItHasSettled() {
        var trip = Trip()
        trip.facts.room = 0
        _ = trip.leave()
        XCTAssertNil(trip.run(4))
        trip.facts.room = 2 << 30
        XCTAssertNil(trip.run(100))
        trip.facts.room = 255 * Self.mb
        XCTAssertEqual(trip.run(1)?.why, SPSTAY_MEMORY)
    }

    // MARK: - Memory warnings, margins, growth, pressure, and serious heat

    /// Duo session B: warning at 1 s (542 MB left), Metal unwires to 700 MB, 2nd warning at 6 s (719 MB left),
    /// then steady at 775 MB — stays connected for the full 300 s and switches to 4 Hz polling after warning #1.
    func testWarningWithClearMarginContinuesAndPollsFaster() {
        var trip = Trip()
        trip.facts.room = 540 * Self.mb
        XCTAssertEqual(trip.leave(), SPSTAY_GO)
        XCTAssertEqual(spstay_poll_interval(&trip.state), SPSTAY_POLL_NORMAL)

        let stop = trip.run(300) { second, facts in
            switch second {
            case 1:
                facts.room = 542 * Self.mb
                facts.warnings = 1
            case 2:
                facts.room = 699 * Self.mb
            case 6:
                facts.room = 719 * Self.mb
                facts.warnings = 2
            case 32:
                facts.room = 775 * Self.mb
            default:
                break
            }
        }
        XCTAssertEqual(stop?.why, SPSTAY_TIME)
        XCTAssertEqual(stop?.at, 300)
        XCTAssertEqual(trip.state.warnings, 2)
        XCTAssertEqual(trip.state.room_min, 540 * Self.mb)
    }

    /// Duo session A with sp_aside: 47 MB left at 1 s while Metal unwires, settles to 669 MB by 3 s -> continues.
    /// If it fails to settle above 384 MB by 5 s, it stops right at 5 s.
    func testWarningDuringSettleWindow() {
        var settled = Trip()
        settled.facts.room = 47 * Self.mb
        XCTAssertEqual(settled.leave(), SPSTAY_GO)
        let ok = settled.run(300) { second, facts in
            if second == 1 { facts.warnings = 1 }
            if second == 3 { facts.room = 669 * Self.mb }
        }
        XCTAssertEqual(ok?.why, SPSTAY_TIME)
        XCTAssertEqual(spstay_poll_interval(&settled.state), SPSTAY_POLL_NORMAL, "back to normal once stopped")

        var tight = Trip()
        tight.facts.room = 47 * Self.mb
        XCTAssertEqual(tight.leave(), SPSTAY_GO)
        let stop = tight.run(20) { second, facts in
            if second == 1 { facts.warnings = 1 }
            if second == 3 { facts.room = 340 * Self.mb }  // below 384 MB post-warning floor
        }
        XCTAssertEqual(stop?.why, SPSTAY_MEMORY)
        XCTAssertEqual(stop?.at, 5)
    }

    /// Warnings within 2 s coalesce into one burst; a 2nd warning needs >= 512 MB and no shrink; a 3rd always stops.
    func testSecondAndThirdWarnings() {
        // Burst of 3 notifications in the same second counts as 1 warning event.
        var burst = Trip()
        burst.facts.room = 450 * Self.mb
        XCTAssertEqual(burst.leave(), SPSTAY_GO)
        XCTAssertNil(burst.run(10) { second, facts in
            if second == 6 { facts.warnings = 3 }
        })
        XCTAssertEqual(burst.state.warnings, 1)
        XCTAssertEqual(spstay_poll_interval(&burst.state), SPSTAY_POLL_WARNED)

        // 2nd distinct warning below 512 MB stops at once.
        var lowSecond = Trip()
        lowSecond.facts.room = 450 * Self.mb
        _ = lowSecond.leave()
        let stopLow = lowSecond.run(30) { second, facts in
            if second == 6 { facts.warnings = 1 }
            if second == 10 { facts.warnings = 2 }
        }
        XCTAssertEqual(stopLow?.why, SPSTAY_WARNING)
        XCTAssertEqual(stopLow?.at, 10)

        // 2nd distinct warning with shrinking room (>= 32 MB drop since 1st warning) stops even above 512 MB.
        var shrinking = Trip()
        shrinking.facts.room = 700 * Self.mb
        _ = shrinking.leave()
        let stopShrink = shrinking.run(30) { second, facts in
            if second == 6 { facts.warnings = 1 }
            if second == 15 {
                facts.room = 660 * Self.mb  // -40 MB since warning #1
                facts.warnings = 2
            }
        }
        XCTAssertEqual(stopShrink?.why, SPSTAY_WARNING)
        XCTAssertEqual(stopShrink?.at, 15)

        // 3rd distinct warning stops unconditionally even with 1 GB left.
        var third = Trip()
        third.facts.room = 1024 * Self.mb
        _ = third.leave()
        let stopThird = third.run(60) { second, facts in
            if second == 6 { facts.warnings = 1 }
            if second == 15 { facts.warnings = 2 }
            if second == 25 { facts.warnings = 3 }
        }
        XCTAssertEqual(stopThird?.why, SPSTAY_WARNING)
        XCTAssertEqual(stopThird?.at, 25)
    }

    /// Rapid memory growth (single jump, 10 s window, or cumulative post-warning drift) stops well above the limit.
    func testRapidAndCumulativeMemoryGrowth() {
        // Fast 4 Hz sub-tick catches a sudden 64 MB drop immediately.
        var fast = Trip()
        fast.facts.room = 800 * Self.mb
        _ = fast.leave()
        XCTAssertNil(fast.run(6) { second, facts in if second == 1 { facts.warnings = 1 } })
        XCTAssertEqual(spstay_poll_interval(&fast.state), SPSTAY_POLL_WARNED)
        XCTAssertEqual(spstay_check_memory(&fast.state, fast.facts.now + 0.25, 736 * Self.mb, 1, SPSTAY_PRESSURE_NORMAL),
                       SPSTAY_MEMORY_GROWTH)
        XCTAssertFalse(fast.state.awake)

        // 10 MB/s growth hits the 64 MB / 10 s guard in 7 s with > 700 MB still left.
        var steady = Trip()
        steady.facts.room = 800 * Self.mb
        _ = steady.leave()
        let stopSteady = steady.run(40) { second, facts in
            if second >= 10 { facts.room -= 10 * Self.mb }
        }
        XCTAssertEqual(stopSteady?.why, SPSTAY_MEMORY_GROWTH)
        XCTAssertEqual(stopSteady?.at, 17)

        // Slow 4 MB/s leak after a warning stays under 64 MB / 10 s, caught by the 128 MB cumulative guard.
        var slow = Trip()
        slow.facts.room = 800 * Self.mb
        _ = slow.leave()
        let stopSlow = slow.run(100) { second, facts in
            if second == 1 { facts.warnings = 1 }
            if second >= 10 { facts.room -= 4 * Self.mb }
        }
        XCTAssertEqual(stopSlow?.why, SPSTAY_MEMORY_GROWTH)
        XCTAssertEqual(stopSlow?.at, 41)

        // Small 10 MB fluctuations do not false-trigger.
        var jitter = Trip()
        jitter.facts.room = 700 * Self.mb
        _ = jitter.leave()
        XCTAssertNil(jitter.run(120) { second, facts in
            if second == 1 { facts.warnings = 1 }
            facts.room = (second % 2 == 0 ? 700 : 690) * Self.mb
        })
    }

    /// Critical system-wide memory pressure stops at once, even during settle and with plenty of per-process room.
    func testCriticalSystemPressureStopsImmediately() {
        var trip = Trip()
        trip.facts.room = 2048 * Self.mb
        _ = trip.leave()
        let stop = trip.run(10) { second, facts in
            if second == 2 { facts.pressure = SPSTAY_PRESSURE_CRITICAL }
        }
        XCTAssertEqual(stop?.why, SPSTAY_PRESSURE)
        XCTAssertEqual(stop?.at, 2)
    }

    /// The game's own 80% warning isn't the system's critical pressure: iOS sends it as that to a source that didn't ask
    /// for the process's own limit, and a trip that left with 5.7 GB of the background's 6 ended within a second.
    func testOwnLimitIsNotSystemPressure() {
        let normal = UInt(1), warn = UInt(2), critical = UInt(4)  // DISPATCH_MEMORYPRESSURE_*
        for was in [SPSTAY_PRESSURE_NORMAL, SPSTAY_PRESSURE_WARN, SPSTAY_PRESSURE_CRITICAL] {
            XCTAssertEqual(spstay_pressure_from(UInt(SPSTAY_OWN_WARN), was), was)
            XCTAssertEqual(spstay_pressure_from(UInt(SPSTAY_OWN_FULL), was), was)
            XCTAssertEqual(spstay_pressure_from(normal, was), SPSTAY_PRESSURE_NORMAL)
            XCTAssertEqual(spstay_pressure_from(warn, was), SPSTAY_PRESSURE_WARN)
            XCTAssertEqual(spstay_pressure_from(critical, was), SPSTAY_PRESSURE_CRITICAL)
            XCTAssertEqual(spstay_pressure_from(critical | UInt(SPSTAY_OWN_WARN), was), SPSTAY_PRESSURE_CRITICAL)
        }
        // libdispatch takes the two private bits: with them asked for, iOS sends them and not "critical".
        XCTAssertEqual(UInt(SPSTAY_PRESSURE_MASK), normal | warn | critical | 0x10 | 0x20)
        let source = spstay_pressure_source(.main)
        XCTAssertNotNil(source)
        XCTAssertEqual(source?.mask, UInt(SPSTAY_PRESSURE_MASK))
        source?.activate()
        source?.cancel()
    }

    /// Serious heat allows idle backgrounding (the GPU is off and the phone cools), with a tighter 5 s / 60 s CPU cap.
    func testSeriousHeatTightensCPUBudgetWithoutStoppingIdleGame() {
        var idle = Trip()
        idle.facts.serious = true
        XCTAssertEqual(idle.leave(), SPSTAY_GO)
        XCTAssertNil(idle.run(120, cpuPerSecond: 0.02))

        var busy = Trip()
        busy.facts.serious = true
        XCTAssertEqual(busy.leave(), SPSTAY_GO)
        let stop = busy.run(60, cpuPerSecond: 0.25)
        XCTAssertEqual(stop?.why, SPSTAY_CPU)
        XCTAssertEqual(stop?.at, 20)  // 20 s * 0.25 = 5.0 s CPU
    }

    /// Well under the 48 s in any 60 that iOS ends an app for, however the work falls.
    func testCPUTimeStaysUnderWhatIOSAllows() {
        for busy in [0.4, 1.0, 5.0] {
            for start in 1...70 {
                var trip = Trip(), used: [Double] = [trip.facts.cpu]
                _ = trip.leave()
                let stop = trip.run(300, cpuPerSecond: 0) { second, facts in
                    if second >= start { facts.cpu += busy }
                    used.append(facts.cpu)
                }
                XCTAssertEqual(stop?.why, SPSTAY_CPU, "\(busy) from \(start) s")
                let worst = used.indices.map { used[min($0 + 60, used.count - 1)] - used[$0] }.max()!
                XCTAssertLessThan(worst, 48)
            }
        }
        var light = Trip()
        _ = light.leave()
        XCTAssertNil(light.run(299, cpuPerSecond: 0.3))
    }

    /// iOS suspended the game although it was playing: that has to show, and doesn't count as kept running.
    func testASuspensionDespiteTheSilenceShows() {
        var trip = Trip()
        _ = trip.leave()
        XCTAssertNil(trip.run(28))
        trip.facts.now += 98
        let back = trip.back()
        XCTAssertEqual(back.awake, 28)
        XCTAssertEqual(back.text, "back after 126 s, kept running for 28 s; suspended 28 s after leaving DESPITE THE SILENCE, for 98 s")
    }

    /// And one that should have come and didn't: the app's background mode alone must not keep it running.
    func testNoSuspensionAfterTheEndShows() {
        var none = Trip()
        none.facts.links = 0
        _ = none.leave()
        XCTAssertNil(none.run(120))
        XCTAssertEqual(none.back().text, "back after 120 s, not kept running (no server connection); NOT SUSPENDED in the 120 s since")
        var limit = Trip()
        _ = limit.leave()
        XCTAssertNotNil(limit.run(300))
        XCTAssertNil(limit.run(40))
        XCTAssertEqual(limit.back().text, "back after 340 s, kept running for 300 s until the 5 minutes are up", "too soon to say")
        XCTAssertEqual(limit.leave(), SPSTAY_GO)
        XCTAssertNotNil(limit.run(300))
        XCTAssertNil(limit.run(90))
        XCTAssertTrue(limit.back().text.hasSuffix("; NOT SUSPENDED in the 90 s since"))
    }

    func testQuickRepeatedSwitches() {
        var trip = Trip()
        for _ in 0..<50 {
            XCTAssertEqual(trip.leave(), SPSTAY_GO)
            XCTAssertNil(trip.run(2))
            XCTAssertEqual(trip.back().text, "back after 2 s, kept running for 2 s")
            XCTAssertNil(trip.run(3))
        }
    }

    func testMemoryLogTextFormatting() {
        var out = [CChar](repeating: 0, count: 128)
        spstay_memory_text(542 * Self.mb, 1, SPSTAY_PRESSURE_NORMAL, &out, out.count)
        XCTAssertEqual(String(cString: out), "542 MB left, 1 warning, pressure normal")
        spstay_memory_text(.max, 0, SPSTAY_PRESSURE_WARN, &out, out.count)
        XCTAssertEqual(String(cString: out), "? MB left, 0 warnings, pressure warn")
        spstay_memory_text(300 * Self.mb, 2, SPSTAY_PRESSURE_CRITICAL, &out, out.count)
        XCTAssertEqual(String(cString: out), "300 MB left, 2 warnings, pressure critical")
    }

    // MARK: - Connections

    private func link(_ id: UInt32, _ bytes: (UInt64, UInt64), open: Bool = true, web: Bool = false, byGame: Bool = false, unread: UInt32 = 0) -> sp_net_link {
        sp_net_link(id: id, open: open, web: web, by_game: byGame, in: bytes.0, out: bytes.1, unread: unread)
    }

    private func text(_ links: spstay_links) -> String {
        var links = links, out = [CChar](repeating: 0, count: 512)
        spstay_links_text(&links, &out, out.count)
        return String(cString: out)
    }

    func testConnectionsAreNumberedByTrafficAndDownloadsLeftOut() {
        var links = spstay_links()
        spstay_links_begin(&links, [link(1, (500, 100)), link(2, (9_000_000, 10), web: true), link(3, (70_000, 9000)), link(4, (1, 1), open: false)], 4)
        XCTAssertEqual(links.n, 2)
        XCTAssertEqual(spstay_links_open(&links), 2)
        XCTAssertEqual(spstay_links_update(&links, [link(1, (500, 100)), link(3, (90_480, 9310), unread: 12)], 2, 30), 0)
        XCTAssertEqual(text(links), "#1 open, 20 KB in, 310 B out, 12 B unread; #2 open, 0 B in, 0 B out")
    }

    func testAConnectionThatClosesIsReportedOnceAndByWhom() {
        var links = spstay_links()
        spstay_links_begin(&links, [link(7, (900, 100)), link(8, (90, 10))], 2)
        XCTAssertEqual(spstay_links_update(&links, [link(7, (950, 100), open: false), link(8, (90, 10))], 2, 62), 1)
        XCTAssertEqual(spstay_links_open(&links), 1)
        XCTAssertEqual(spstay_links_update(&links, [link(7, (0, 0), open: false), link(8, (90, 30), open: false, byGame: true)], 2, 70), 2)
        XCTAssertEqual(spstay_links_update(&links, [], 0, 71), 0)
        XCTAssertEqual(spstay_links_open(&links), 0)
        XCTAssertEqual(text(links), "#1 closed after 62 s by the server or the network, 50 B in, 0 B out; #2 closed after 70 s by the game, 0 B in, 20 B out")
        // One the game opened by itself meanwhile, on a descriptor that may be the old one's.
        XCTAssertEqual(spstay_links_update(&links, [link(9, (5, 5))], 1, 72), 0)
        XCTAssertEqual(spstay_links_open(&links), 1)
        XCTAssertTrue(text(links).hasSuffix("; 1 new"))
    }

    /// The game closes its socket within milliseconds of the server hanging up, so the state it was in then counts.
    func testWhoEndedAConnection() {
        let byGame = (0...10).filter { sp_net_ended_by_game(Int32($0), false) }
        XCTAssertEqual(byGame, [4, 6, 7, 9, 10], "established, or finished on this side first")
        XCTAssertFalse((0...10).contains { sp_net_ended_by_game(Int32($0), true) }, "shut down by the shim: its network was gone")
    }

    func testMoreConnectionsThanFit() {
        var links = spstay_links()
        let many = (1...20).map { link(UInt32($0), (UInt64($0) * 100, 0)) }
        spstay_links_begin(&links, many, 20)
        XCTAssertEqual(links.n, SPSTAY_LINKS)
        XCTAssertEqual(links.at.0.id, 20)
        XCTAssertEqual(links.at.7.id, 13)
        var small = [CChar](repeating: 1, count: 40)
        spstay_links_text(&links, &small, small.count)
        XCTAssertTrue(small.contains(0), "cut short, and still ended")
        XCTAssertEqual(text(spstay_links()), "none")
    }

    /// The "away:" lines mustn't change what the log summary counts as statistics or events (DeviceLogs).
    func testTheLogSummaryReadsTheSameWithTheLines() {
        let stats = "14:00:30 [sp:AppKit] stats: 59.8 fps, worst 18 ms, 0 over 50 ms | gpu 90% | cpu 60% (50 threads) | footprint 4000 MB (peak 4100), 3000 MB left | thermal fair"
        var trip = Trip()
        _ = trip.leave()
        _ = trip.run(28)
        trip.facts.now += 98
        let whys = (0...SPSTAY_NO_AUDIO.rawValue).map {
            "14:01:00 [sp:AppKit] away: no longer kept running after 40 s: " + String(cString: spstay_why_text(spstay_why($0))) + " (340 MB left, 1 warning, pressure warn)"
        }
        let lines = whys + [
            "14:02:00 [sp:AppKit] away: 30 s, still running | CPU time 0.3 s | 719 MB left, 2 warnings, pressure normal | server connections: #1 open, 2 KB in, 310 B out",
            "14:03:00 [sp:AppKit] away: \(trip.back().text) | battery 80% -> 79% | footprint 9000 -> 4100 MB (min 542 MB left, 2 warnings, pressure normal)",
        ]
        let last = (1...5).map { "14:04:0\($0) end" }
        XCTAssertEqual(DeviceLogs.summarize(([stats] + lines + last).joined(separator: "\n"), name: "x"),
                       DeviceLogs.summarize(([stats] + last).joined(separator: "\n"), name: "x"))
    }
}

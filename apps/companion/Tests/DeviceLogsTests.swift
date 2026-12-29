import XCTest

/// DeviceLogs.summarize on a made-up console log in the shims' format (spstats.m's stats lines).
final class DeviceLogsTests: XCTestCase {
    func testSummarizesStatsAndEvents() {
        let log = """
            22:12:26 [sp:system] lifecycle: launched
            22:12:56 [sp:AppKit] stats: 56.8 fps, worst 76 ms, 2 over 50 ms | gpu 49% (8.6 ms/frame, 5127 buffers) | cpu 25% (57 threads: ? 14%) | footprint 873 MB (peak 899), 7318 MB left | thermal fair
            22:13:26 [sp:AppKit] stub hit: stats: 81.4 fps, worst 252 ms, 18 over 50 ms | gpu 88% (10.8 ms/frame, 36779 buffers) | cpu 65% (57 threads: ? 26%) | footprint 1563 MB (peak 1577), 6628 MB left | thermal serious
            22:13:40 [sp:system] MEMORY warning
            22:13:41 [sp:AppKit] quit

            """
        let summary = DeviceLogs.summarize(log, name: "spconsole.log")
        // Lines are cut at 160 characters, as pull-logs.sh's cut -c1-160.
        let stats = log.split(separator: "\n").filter { $0.contains("stats: ") }.map { $0.prefix(160) }
        XCTAssertEqual(summary, """
            == spconsole.log: 22:12:26 to 22:13:41
              2 stats lines: 69.1 fps average, 56.8 lowest 30 s, worst frame 252 ms, 20 frames over 50 ms
              footprint peak 1577 MB, least left 6628 MB, thermal fair/serious
              events:
                22:12:26 [sp:system] lifecycle: launched
                22:13:40 [sp:system] MEMORY warning
              last lines:
                22:12:26 [sp:system] lifecycle: launched
                \(stats[0])
                \(stats[1])
                22:13:40 [sp:system] MEMORY warning
                22:13:41 [sp:AppKit] quit
            """)
    }

    /// The figures the summary reads, from lines as spstats.m writes them, with their "frames:" and "gap:" lines
    /// (FrameStatsTests has the writer's side).
    func testReadsTheFrameLinesToo() {
        let log = """
            22:12:50 [sp:AppKit] gap: 618 ms, main busy | gpu 12, main cpu 590, presenter cpu 0, nextDrawable 1 ms | read 3.1 MB, footprint +18 MB | 2.1 s ago
            22:12:56 [sp:AppKit] stats: 36.1 fps, worst 618 ms, 24 over 50 ms | gpu busy 71% (19.1 ms/frame, 22792 buffers) | cpu 221% (56 threads: main 95%, ThreadPool High 0 18%) | footprint 6116 MB (peak 7305), 2075 MB left | thermal nominal
            22:12:56 [sp:AppKit] frames: <=17 ms 120, <=25 340, <=34 340, <=50 259, over 24 | gpu span 41.0 ms, overlap 4.6x (6 looks) | nextDrawable 1.2 ms/frame (main 1.2), longest 48 | cpu energy 1850 mW (51.2 mJ/frame), fast 1120 mW (31.0 mJ/frame) | gaps: gpu busy 2, main busy 22
            """
        let summary = DeviceLogs.summarize(log, name: "spconsole.log")
        XCTAssertTrue(summary.contains("1 stats lines: 36.1 fps average, 36.1 lowest 30 s, worst frame 618 ms, 24 frames over 50 ms"), summary)
        XCTAssertTrue(summary.contains("footprint peak 7305 MB, least left 2075 MB, thermal nominal"), summary)
    }

    /// The "memory parts" lines (shims/system/spmemory.h) change nothing in the summary but the last lines.
    func testTheMemoryLinesLeaveTheFiguresAlone() {
        let stats = "22:12:56 [sp:AppKit] stats: 36.1 fps, worst 618 ms, 24 over 50 ms | gpu busy 71% (19.1 ms/frame, 22792 buffers) | cpu 221% (56 threads: main 95%) | footprint 6116 MB (peak 7305), 2075 MB left | thermal nominal\n"
        let start = """
            22:12:20 [sp:System] memory parts, client loaded (52 MB of code): footprint 9999 MB | graphics 0 (compressed 0), internal 53, compressed 0, purgeable in use 0 | not in it: external 0, reusable 0
            22:12:21 [sp:System] memory parts, client's code rewritten: footprint 9999 MB | graphics 0 (compressed 0), internal 105, compressed 0, purgeable in use 0 | not in it: external 0, reusable 0

            """
        let every = "22:12:56 [sp:AppKit] memory parts: footprint 9999 MB | graphics 1785 (compressed 5), internal 2400, compressed 100, purgeable in use 0 | not in it: external 300, reusable 7\n"
        let figures = { (log: String) in
            DeviceLogs.summarize("22:12:20 started\n" + log + "22:12:59 end\n", name: "spconsole.log").components(separatedBy: "  last lines:")[0]
        }
        XCTAssertEqual(figures(start + stats + every), figures(stats))
        XCTAssertTrue(figures(stats).contains("footprint peak 7305 MB, least left 2075 MB"), figures(stats))
    }

    /// An interruption's windows, and slivers of play around it, aren't the game's lowest 30 s; their memory and gaps count.
    func testInterruptionsAreNotTheLowestFrameRate() {
        let line = { (fps: String, worst: Int, window: String) in
            "22:12:56 [sp:AppKit] stats: \(fps) fps, worst \(worst) ms, 1 over 50 ms | gpu busy 71% (19.1 ms/frame, 22792 buffers) | cpu 221% (56 threads: main 95%) | footprint 6116 MB (peak 7305), 2075 MB left | thermal nominal | capture off, window 951x669, drawable 1902x1338 | \(window), 12 pages decompressed, battery 81% unplugged, brightness 59%\n"
        }
        let odd = line("20.0", 90, "8.1 s inactive") + line("0.0", 0, "40.0 s background") + line("30.0", 50, "4.0 s active (ended 0.6 s late)")
            + line("25.0", 400, "31.0 s mixed")
        let short = "22:12:57 [sp:AppKit] short window: 0.20 s inactive, 3 frames, worst 999 ms, 1 over 50 ms\n"
        let summary = DeviceLogs.summarize(line("50.0", 60, "30.1 s active") + odd + short + line("40.0", 70, "30.1 s active"), name: "a.log")
        XCTAssertTrue(summary.contains("6 stats lines: 45.0 fps average, 40.0 lowest 30 s, worst frame 400 ms, 6 frames over 50 ms"), summary)
        // Nothing but those: they're all there is to say.
        XCTAssertTrue(DeviceLogs.summarize(odd, name: "a.log").contains("4 stats lines: 18.8 fps average, 0.0 lowest 30 s"))
    }

    func testNoStatsLines() {
        let summary = DeviceLogs.summarize("10:00:00 started\n", name: "spconsole.1.log")
        XCTAssertTrue(summary.hasPrefix("== spconsole.1.log: 10:00:00 to 10:00:00\n  no stats lines\n"), summary)
    }
}

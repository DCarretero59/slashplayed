import XCTest

/// Start-of-frame cap pacer (shims/appkit/spthermal_policy.c, shims/appkit/spthermal.m) and
/// input-sample-to-shown latency telemetry. Exercises both pure-C policy edge cases and the
/// production Objective-C runtime against a made-up CAMetalLayer drawable pool, separate presenter
/// thread delay, multi-event pump drains, no-draw frames, and sleep overshoot.
final class CapLatencyTests: XCTestCase {
    private struct SimResult {
        let medianMs: Double
        let p95Ms: Double
        let fps: Double
        let gapsOver34: Int
        let avgNextDrawableMs: Double
        let sleepCount: Int
        let latencyLine: String?
    }

    private func nextVsync(_ t: Double, period: Double) -> Double {
        let k = max(1.0, ceil((t - 1e-6) / period))
        return k * period
    }

    /// Runs a made-up 3-drawable CAMetalLayer + display clock through production `spthermal.m`
    /// (`SPThermalRuntimeHarness`) with optional separate presenter-thread delay, 3..10 event-pump
    /// calls per frame, optional no-draw frames, and sleep wake overshoot.
    private func simulate(
        hz: Int,
        cap: Int,
        cpuMs: Double,
        gpuMs: Double,
        mode: sp_thermal_cap_queue_mode,
        jitterFrac: Double = 0.0,
        presenterDelayMs: Double = 0.0,
        overshootMs: Double = 0.0,
        nodrawEvery: Int = 0,
        spikeAt: Int = -1,
        spikeCpuMs: Double = 0.0,
        spikeGpuMs: Double = 0.0,
        postNdFrac: Double = 0.15,
        frames: Int = 180,
        warmup: Int = 24
    ) -> SimResult {
        let layer = NSObject()
        SPThermalRuntimeHarness.reset(withDisplayHz: hz)
        SPThermalRuntimeHarness.setVirtualClockEnabled(true)
        SPThermalRuntimeHarness.setVirtualTimeSeconds(10.0)
        SPThermalRuntimeHarness.setSleepOvershootSeconds(overshootMs / 1000.0)
        SPThermalRuntimeHarness.attachLayer(layer)
        SPThermalRuntimeHarness.applyUserFpsCap(Int32(cap))
        SPThermalRuntimeHarness.setCapQueue(mode)
        SPThermalRuntimeHarness.flushPresentQueue()

        let vsync = 1.0 / Double(hz)
        let poolSize = 3
        let total = warmup + frames
        let minDurForCap = cap > 0 ? sp_thermal_present_duration(Int32(cap), Int32(hz)) : 0.0

        struct PendingPresent {
            let drawable: SPTestThermalDrawable
            let cb: SPTestThermalCommandBuffer
            let presentAt: Double
            let gpuTime: Double
            let index: Int
        }
        struct DisplayFrame {
            let drawable: SPTestThermalDrawable
            let cb: SPTestThermalCommandBuffer
            let gpuEndTime: Double
            let minDuration: Double
            let index: Int
        }

        final class ClockState {
            var presenterQ: [PendingPresent] = []
            var displayQ: [DisplayFrame] = []
            var onScreen = false
            var freeCount = 3
            var lastShown = 0.0
            var gpuFree = 10.0
            var shownByIndex: [Double]
            init(total: Int, poolSize: Int) {
                freeCount = poolSize
                shownByIndex = [Double](repeating: 0.0, count: total)
            }
        }

        let st = ClockState(total: total, poolSize: poolSize)
        var inputByIndex = [Double](repeating: 0.0, count: total)
        var ndWaitsMs: [Double] = []

        func advanceAsync(until untilT: Double) {
            var progressed = true
            while progressed {
                progressed = false
                while !st.presenterQ.isEmpty {
                    let p = st.presenterQ[0]
                    if p.presentAt > untilT + 1e-9 { break }
                    st.presenterQ.removeFirst()

                    let savedT = SPThermalRuntimeHarness.nowSeconds()
                    SPThermalRuntimeHarness.setVirtualTimeSeconds(p.presentAt)
                    var appliedMinDur = 0.0
                    p.drawable.onPresent = { _, selector, _ in
                        if selector == "presentAfterMinimumDuration:" { appliedMinDur = minDurForCap }
                    }
                    let intercepted = SPThermalRuntimeHarness.interceptPresent(
                        p.cb, drawable: p.drawable, mode: SP_THERMAL_PRESENT_RELATIVE,
                        explicitDuration: false, value: 0.0
                    )
                    if intercepted {
                        p.cb.fireScheduled()
                        SPThermalRuntimeHarness.flushPresentQueue()
                    }
                    SPThermalRuntimeHarness.setVirtualTimeSeconds(savedT)

                    let gpuStart = max(p.presentAt, st.gpuFree)
                    let gpuEnd = gpuStart + p.gpuTime
                    st.gpuFree = gpuEnd
                    st.displayQ.append(DisplayFrame(
                        drawable: p.drawable, cb: p.cb, gpuEndTime: gpuEnd,
                        minDuration: appliedMinDur, index: p.index
                    ))
                    progressed = true
                }
                while !st.displayQ.isEmpty {
                    let item = st.displayQ[0]
                    let minTarget = st.lastShown > 0.0 ? (st.lastShown + item.minDuration) : 0.0
                    let eligible = max(item.gpuEndTime, minTarget)
                    var shown = nextVsync(eligible, period: vsync)
                    if st.lastShown > 0.0 && shown <= st.lastShown + 1e-6 {
                        shown = nextVsync(st.lastShown + vsync, period: vsync)
                    }
                    if shown > untilT + 1e-9 { break }
                    st.displayQ.removeFirst()
                    st.lastShown = shown
                    if st.onScreen { st.freeCount += 1 }
                    st.onScreen = true
                    item.cb.status = MTLCommandBufferStatus.completed.rawValue
                    item.cb.gpuEndTime = item.gpuEndTime
                    item.drawable.completePresented(atTime: shown)
                    SPThermalRuntimeHarness.flushPresentQueue()
                    st.shownByIndex[item.index] = shown
                    progressed = true
                }
            }
        }

        var rng: UInt32 = 0x12345678
        var drawn = 0
        var iter = 0

        while drawn < total {
            iter += 1
            rng = rng &* 1664525 &+ 1013904223
            let u1 = (Double(rng >> 8) / Double(1 << 24)) * 2.0 - 1.0
            rng = rng &* 1664525 &+ 1013904223
            let u2 = (Double(rng >> 8) / Double(1 << 24)) * 2.0 - 1.0
            rng = rng &* 1664525 &+ 1013904223
            let u3 = Double(rng >> 8) / Double(1 << 24)

            var frameCpu = (cpuMs * (1.0 + u1 * jitterFrac)) / 1000.0
            var frameGpu = (gpuMs * (1.0 + u2 * jitterFrac)) / 1000.0
            if spikeAt >= 0 && drawn == warmup + spikeAt {
                frameCpu += spikeCpuMs / 1000.0
                frameGpu += spikeGpuMs / 1000.0
            }

            if drawn == warmup {
                SPThermalRuntimeHarness.resetSleepStats()
                _ = SPThermalRuntimeHarness.takeLatencyLine()
            }

            // 1. Main drains 3..10 nextEventMatchingMask: calls per frame
            let nEvents = 3 + Int(u3 * 8.0)
            advanceAsync(until: SPThermalRuntimeHarness.nowSeconds())
            SPThermalRuntimeHarness.paceFrameStart()
            advanceAsync(until: SPThermalRuntimeHarness.nowSeconds())
            let inputT = SPThermalRuntimeHarness.nowSeconds()
            for _ in 1..<nEvents {
                SPThermalRuntimeHarness.advanceVirtualTimeSeconds(0.00005)
                SPThermalRuntimeHarness.paceFrameStart()
            }

            if nodrawEvery > 0 && (iter % nodrawEvery == 0) {
                SPThermalRuntimeHarness.advanceVirtualTimeSeconds(0.001)
                advanceAsync(until: SPThermalRuntimeHarness.nowSeconds())
                continue
            }

            inputByIndex[drawn] = inputT

            // 2. Main CPU pre-nextDrawable
            SPThermalRuntimeHarness.advanceVirtualTimeSeconds(frameCpu * (1.0 - postNdFrac))
            advanceAsync(until: SPThermalRuntimeHarness.nowSeconds())

            // 3. Main nextDrawable
            let ndStart = SPThermalRuntimeHarness.nowSeconds()
            while st.freeCount <= 0 {
                var nextT = 1e9
                if let p = st.presenterQ.first, p.presentAt < nextT { nextT = p.presentAt }
                if let head = st.displayQ.first {
                    let minTarget = st.lastShown > 0.0 ? (st.lastShown + head.minDuration) : 0.0
                    let eligible = max(head.gpuEndTime, minTarget)
                    var shown = nextVsync(eligible, period: vsync)
                    if st.lastShown > 0.0 && shown <= st.lastShown + 1e-6 {
                        shown = nextVsync(st.lastShown + vsync, period: vsync)
                    }
                    if shown < nextT { nextT = shown }
                }
                if nextT > SPThermalRuntimeHarness.nowSeconds() {
                    SPThermalRuntimeHarness.setVirtualTimeSeconds(nextT)
                }
                advanceAsync(until: SPThermalRuntimeHarness.nowSeconds())
            }
            let ndBlocked = SPThermalRuntimeHarness.nowSeconds() - ndStart
            st.freeCount -= 1

            let drawable = SPTestThermalDrawable(label: "f\(drawn)", layer: layer)
            SPThermalRuntimeHarness.onNextDrawable(drawable, layer: layer, waitSeconds: ndBlocked)

            // 4. Main CPU post-nextDrawable
            SPThermalRuntimeHarness.advanceVirtualTimeSeconds(frameCpu * postNdFrac)
            advanceAsync(until: SPThermalRuntimeHarness.nowSeconds())

            // 5. Presenter thread submits after presenterDelayMs (with +-50% jitter)
            var pDelay = 0.0
            if presenterDelayMs > 0.0 {
                rng = rng &* 1664525 &+ 1013904223
                let up = Double(rng >> 8) / Double(1 << 24) - 0.5
                pDelay = max(0.0002, (presenterDelayMs * (1.0 + up)) / 1000.0)
            }
            let handoffT = SPThermalRuntimeHarness.nowSeconds()
            st.presenterQ.append(PendingPresent(
                drawable: drawable, cb: SPTestThermalCommandBuffer(),
                presentAt: handoffT + pDelay, gpuTime: frameGpu, index: drawn
            ))
            if pDelay == 0.0 {
                advanceAsync(until: handoffT)
            }

            if drawn >= warmup {
                ndWaitsMs.append(ndBlocked * 1000.0)
            }
            drawn += 1
        }

        let sleeps = SPThermalRuntimeHarness.sleepCount()
        advanceAsync(until: 1e9)
        let latLine = SPThermalRuntimeHarness.takeLatencyLine()

        var shownTimes: [Double] = []
        var latenciesMs: [Double] = []
        var gapsOver34 = 0
        for i in warmup..<total {
            shownTimes.append(st.shownByIndex[i])
            latenciesMs.append((st.shownByIndex[i] - inputByIndex[i]) * 1000.0)
            if i > warmup && (st.shownByIndex[i] - st.shownByIndex[i - 1]) * 1000.0 > 34.0 {
                gapsOver34 += 1
            }
        }
        latenciesMs.sort()
        let med = latenciesMs[latenciesMs.count / 2]
        let p95 = latenciesMs[Int(Double(latenciesMs.count - 1) * 0.95)]
        let fps = Double(frames - 1) / (shownTimes.last! - shownTimes.first!)
        let avgNd = ndWaitsMs.reduce(0.0, +) / Double(ndWaitsMs.count)

        return SimResult(
            medianMs: med, p95Ms: p95, fps: fps, gapsOver34: gapsOver34,
            avgNextDrawableMs: avgNd, sleepCount: Int(sleeps), latencyLine: latLine
        )
    }

    // MARK: - 1. Uncapped default (no sleeps, no lock) & SP_CAP_QUEUE mode parsing (off by default)

    func testUncappedDefaultIsExactNoOp() {
        let r = simulate(hz: 60, cap: 0, cpuMs: 7, gpuMs: 15, mode: SP_CAP_QUEUE_ON, frames: 60, warmup: 10)
        XCTAssertEqual(SPThermalRuntimeHarness.capPacingActiveFlag(), 0)
        XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 0)
        XCTAssertEqual(SPThermalRuntimeHarness.inflightDrawables(), 0)
        XCTAssertEqual(r.sleepCount, 0, "uncapped path must never hold or sleep")
        XCTAssertNil(r.latencyLine, "uncapped path must not emit cap latency line")
        XCTAssertEqual(r.fps, 60.0, accuracy: 0.2)
    }

    func testParseCapQueueModeDefaultsOffAndSupportsAb() {
        XCTAssertEqual(sp_thermal_parse_cap_queue_mode(nil), SP_CAP_QUEUE_OFF)
        XCTAssertEqual(sp_thermal_parse_cap_queue_mode(""), SP_CAP_QUEUE_OFF)
        XCTAssertEqual(sp_thermal_parse_cap_queue_mode("0"), SP_CAP_QUEUE_OFF)
        XCTAssertEqual(sp_thermal_parse_cap_queue_mode("false"), SP_CAP_QUEUE_OFF)
        XCTAssertEqual(sp_thermal_parse_cap_queue_mode("off"), SP_CAP_QUEUE_OFF)
        XCTAssertEqual(sp_thermal_parse_cap_queue_mode("bogus"), SP_CAP_QUEUE_OFF)
        for on in ["1", "true", "ON", "yes"] {
            XCTAssertEqual(sp_thermal_parse_cap_queue_mode(on), SP_CAP_QUEUE_ON, "expected ON for \(on)")
        }
        for ab in ["ab", "AB", "Ab"] {
            XCTAssertEqual(sp_thermal_parse_cap_queue_mode(ab), SP_CAP_QUEUE_AB, "expected AB for \(ab)")
        }
    }

    func testOffByDefaultAndAbAlternatesAtWindowBoundary() throws {
        // Default OFF while capped: 0 sleeps, baseline latency, logs "cap latency: not held, ... hold 0.0 ms".
        let off = simulate(hz: 60, cap: 30, cpuMs: 7, gpuMs: 17, mode: SP_CAP_QUEUE_OFF, presenterDelayMs: 2.0)
        XCTAssertEqual(off.sleepCount, 0)
        XCTAssertEqual(off.fps, 30.0, accuracy: 0.1)
        XCTAssertGreaterThan(off.medianMs, 90.0)
        let offLine = try XCTUnwrap(off.latencyLine)
        XCTAssertTrue(offLine.hasPrefix("cap latency: not held, median "), "got: \(offLine)")
        XCTAssertTrue(offLine.contains(", hold 0.0 ms"), "got: \(offLine)")

        // AB mode flips cleanly at each stats window boundary (not held -> held -> not held).
        let layer = NSObject()
        SPThermalRuntimeHarness.reset(withDisplayHz: 60)
        SPThermalRuntimeHarness.setVirtualClockEnabled(true)
        SPThermalRuntimeHarness.setVirtualTimeSeconds(1.0)
        SPThermalRuntimeHarness.attachLayer(layer)
        SPThermalRuntimeHarness.applyUserFpsCap(30)
        SPThermalRuntimeHarness.setCapQueue(SP_CAP_QUEUE_AB)
        SPThermalRuntimeHarness.flushPresentQueue()

        let step = sp_thermal_cadence_step(30, 60)
        func runMiniWindow(startT: Double) -> String? {
            for i in 0..<5 {
                let t0 = startT + Double(i) * step
                SPThermalRuntimeHarness.setVirtualTimeSeconds(t0)
                SPThermalRuntimeHarness.paceFrameStart()
                let d = SPTestThermalDrawable(label: "ab\(i)", layer: layer)
                SPThermalRuntimeHarness.onNextDrawable(d, layer: layer, waitSeconds: 0.0)
                let cb = SPTestThermalCommandBuffer()
                XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(
                    cb, drawable: d, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0
                ))
                cb.fireScheduled()
                SPThermalRuntimeHarness.flushPresentQueue()
                cb.status = MTLCommandBufferStatus.completed.rawValue
                cb.gpuEndTime = t0 + 0.015
                d.completePresented(atTime: t0 + step)
                SPThermalRuntimeHarness.flushPresentQueue()
            }
            return SPThermalRuntimeHarness.takeLatencyLine()
        }

        XCTAssertEqual(SPThermalRuntimeHarness.capQueueHoldingFlag(), 0, "AB starts not held")
        let w1 = try XCTUnwrap(runMiniWindow(startT: 1.0))
        XCTAssertTrue(w1.hasPrefix("cap latency: not held, "), "window 1: \(w1)")
        XCTAssertEqual(SPThermalRuntimeHarness.capQueueHoldingFlag(), 1, "AB flips to held after window 1")
        let w2 = try XCTUnwrap(runMiniWindow(startT: 2.0))
        XCTAssertTrue(w2.hasPrefix("cap latency: held, "), "window 2: \(w2)")
        XCTAssertEqual(SPThermalRuntimeHarness.capQueueHoldingFlag(), 0, "AB flips back to not held after window 2")
    }

    // MARK: - 2. Multi-thread presenter order, multi-event pump, no-draw frames, zero inflight leaks

    func testMultiThreadPresenterDelaysNoDrawFramesAndSingleThreadOrder() throws {
        // Single-thread presenter=main control
        let st1 = simulate(hz: 60, cap: 30, cpuMs: 7, gpuMs: 17, mode: SP_CAP_QUEUE_ON, presenterDelayMs: 0.0)
        XCTAssertEqual(st1.fps, 30.0, accuracy: 0.1)
        XCTAssertEqual(st1.gapsOver34, 0)
        XCTAssertLessThan(st1.medianMs, 32.0)

        // Separate presenter thread at 0.5, 2, 5, and 8 ms delay with jitter + 3 ms sleep overshoot
        for delay in [0.5, 2.0, 5.0, 8.0] {
            let mt = simulate(hz: 60, cap: 30, cpuMs: 7, gpuMs: 17, mode: SP_CAP_QUEUE_ON,
                              jitterFrac: 0.15, presenterDelayMs: delay, overshootMs: 2.5)
            XCTAssertEqual(mt.fps, 30.0, accuracy: 0.1, "delay \(delay) ms lost fps")
            XCTAssertEqual(mt.gapsOver34, 0, "delay \(delay) ms had >34 ms gaps")
            XCTAssertLessThan(mt.medianMs, 46.0, "delay \(delay) ms latency too high")
            let line = try XCTUnwrap(mt.latencyLine)
            XCTAssertTrue(line.hasPrefix("cap latency: held, median "), "got: \(line)")
        }

        // Frames with no nextDrawable (1 in 5) + heavy jitter + early nextDrawable + overloaded GPU
        let nodraw = simulate(hz: 60, cap: 30, cpuMs: 7, gpuMs: 17, mode: SP_CAP_QUEUE_ON,
                              jitterFrac: 0.15, presenterDelayMs: 2.0, overshootMs: 2.0, nodrawEvery: 5)
        XCTAssertEqual(nodraw.fps, 30.0, accuracy: 0.1)
        XCTAssertEqual(nodraw.gapsOver34, 0)
        XCTAssertLessThan(nodraw.medianMs, 40.0)

        let heavyJit = simulate(hz: 60, cap: 30, cpuMs: 10, gpuMs: 25, mode: SP_CAP_QUEUE_ON,
                                jitterFrac: 0.25, presenterDelayMs: 2.0, overshootMs: 2.0)
        XCTAssertEqual(heavyJit.fps, 30.0, accuracy: 0.1)
        XCTAssertEqual(heavyJit.gapsOver34, 0)

        let baseOver = simulate(hz: 60, cap: 30, cpuMs: 12, gpuMs: 35, mode: SP_CAP_QUEUE_OFF, presenterDelayMs: 2.0)
        let optOver = simulate(hz: 60, cap: 30, cpuMs: 12, gpuMs: 35, mode: SP_CAP_QUEUE_ON, presenterDelayMs: 2.0)
        XCTAssertEqual(optOver.fps, baseOver.fps, accuracy: 0.15)

        // Cap 40 @ 120 Hz with presenter thread + overshoot
        let cap40 = simulate(hz: 120, cap: 40, cpuMs: 7, gpuMs: 17, mode: SP_CAP_QUEUE_ON,
                             jitterFrac: 0.15, presenterDelayMs: 2.0, overshootMs: 2.0)
        XCTAssertEqual(cap40.fps, 40.0, accuracy: 0.1)
        XCTAssertEqual(cap40.gapsOver34, 0)
        XCTAssertLessThan(cap40.medianMs, 40.0)

        // Cap 48 @ 120 Hz on a native 48 Hz ProMotion grid (20.833 ms) with presenter thread + overshoot
        let cap48 = simulate(hz: 48, cap: 48, cpuMs: 5, gpuMs: 11, mode: SP_CAP_QUEUE_ON,
                             jitterFrac: 0.10, presenterDelayMs: 1.5, overshootMs: 1.5)
        XCTAssertEqual(cap48.fps, 48.0, accuracy: 0.2)
        XCTAssertEqual(cap48.gapsOver34, 0)
        XCTAssertLessThan(cap48.medianMs, 35.0)
    }

    func testCapShownLineAndRuntimeCadenceFallback() throws {
        let layer = NSObject()
        SPThermalRuntimeHarness.reset(withDisplayHz: 120, isPhone: true, phoneHighRefresh: false)
        SPThermalRuntimeHarness.setVirtualClockEnabled(true)
        SPThermalRuntimeHarness.setVirtualTimeSeconds(1.0)
        SPThermalRuntimeHarness.attachLayer(layer)
        // Uncapped emits no `cap shown:` line.
        XCTAssertNil(SPThermalRuntimeHarness.takeShownLine())

        // At 40 fps on a display quantized to 60 Hz (alternating 16.7 / 33.3 ms), runtime falls back to 30 fps
        // and emits `cap shown:` with early and 1-late gap counts.
        SPThermalRuntimeHarness.applyUserFpsCap(40)
        SPThermalRuntimeHarness.flushPresentQueue()
        var t = 1.0
        for i in 0..<130 {
            let gap = (i % 2 == 0) ? (1.0 / 60.0) : (2.0 / 60.0)
            let d = SPTestThermalDrawable(label: "fb\(i)", layer: layer)
            let cb = SPTestThermalCommandBuffer()
            XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(
                cb, drawable: d, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0
            ))
            cb.fireScheduled()
            SPThermalRuntimeHarness.flushPresentQueue()
            t += gap
            cb.status = MTLCommandBufferStatus.completed.rawValue
            cb.gpuEndTime = t - 0.012
            d.completePresented(atTime: t)
            SPThermalRuntimeHarness.flushPresentQueue()
        }
        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 30, "uneven 40 fps must fall back to 30 fps")
        let shownLine = try XCTUnwrap(SPThermalRuntimeHarness.takeShownLine())
        XCTAssertTrue(shownLine.hasPrefix("cap shown: "), "got: \(shownLine)")
        XCTAssertTrue(shownLine.contains("on time "), "got: \(shownLine)")
        XCTAssertTrue(shownLine.contains("early "), "got: \(shownLine)")
        XCTAssertTrue(shownLine.contains("1 late "), "got: \(shownLine)")
        XCTAssertTrue(shownLine.contains("later "), "got: \(shownLine)")
        XCTAssertNil(SPThermalRuntimeHarness.takeShownLine(), "second take in same empty window must be nil")
    }

    func testDrawableBoundTimestampsAndNoInflightCountLeak() {
        let layer = NSObject()
        SPThermalRuntimeHarness.reset(withDisplayHz: 60)
        SPThermalRuntimeHarness.setVirtualClockEnabled(true)
        SPThermalRuntimeHarness.setVirtualTimeSeconds(1.0)
        SPThermalRuntimeHarness.attachLayer(layer)
        SPThermalRuntimeHarness.applyUserFpsCap(30)
        SPThermalRuntimeHarness.setCapQueue(SP_CAP_QUEUE_OFF)
        SPThermalRuntimeHarness.flushPresentQueue()

        // Main acquires drawable A at t=1.000, then loops and starts frame B at t=1.030 BEFORE
        // presenter thread presents drawable A at t=1.035! Drawable A must still measure from 1.000.
        SPThermalRuntimeHarness.paceFrameStart()  // input A = 1.000
        let dA = SPTestThermalDrawable(label: "A", layer: layer)
        SPThermalRuntimeHarness.onNextDrawable(dA, layer: layer, waitSeconds: 0.0)
        XCTAssertEqual(SPThermalRuntimeHarness.inflightDrawables(), 1)

        SPThermalRuntimeHarness.setVirtualTimeSeconds(1.030)
        SPThermalRuntimeHarness.paceFrameStart()  // input B = 1.030 (before A is presented!)

        // Presenter thread presents A at t=1.035, shown at t=1.050 -> latency for A must be 50 ms (not 20 ms!)
        SPThermalRuntimeHarness.setVirtualTimeSeconds(1.035)
        let cbA = SPTestThermalCommandBuffer()
        XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(
            cbA, drawable: dA, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0
        ))
        cbA.fireScheduled()
        SPThermalRuntimeHarness.flushPresentQueue()
        cbA.status = MTLCommandBufferStatus.completed.rawValue
        cbA.gpuEndTime = 1.045
        dA.completePresented(atTime: 1.050)
        SPThermalRuntimeHarness.flushPresentQueue()
        XCTAssertEqual(SPThermalRuntimeHarness.inflightDrawables(), 0)
        let line = SPThermalRuntimeHarness.takeLatencyLine() ?? ""
        XCTAssertTrue(line.contains("median 50.0 ms"), "expected drawable A's 50.0 ms, got: \(line)")

        // Dropped drawable (never passed to presentDrawable:) must retire on dealloc without leaking count.
        autoreleasepool {
            let dropped = SPTestThermalDrawable(label: "dropped", layer: layer)
            SPThermalRuntimeHarness.onNextDrawable(dropped, layer: layer, waitSeconds: 0.0)
            XCTAssertEqual(SPThermalRuntimeHarness.inflightDrawables(), 1)
        }
        XCTAssertEqual(SPThermalRuntimeHarness.inflightDrawables(), 0)

        // Background flush and layer detach clear inflight count cleanly even if drawables are still alive.
        let held1 = SPTestThermalDrawable(label: "bg", layer: layer)
        SPThermalRuntimeHarness.onNextDrawable(held1, layer: layer, waitSeconds: 0.0)
        XCTAssertEqual(SPThermalRuntimeHarness.inflightDrawables(), 1)
        SPThermalRuntimeHarness.flushForBackground()
        XCTAssertEqual(SPThermalRuntimeHarness.inflightDrawables(), 0)
    }

    // MARK: - 3. Sleep overshoot compensation

    func testSleepOvershootReducesNextHold() {
        var p = sp_thermal_pacer_state()
        sp_thermal_pacer_reset(&p, 0)
        let step = sp_thermal_cadence_step(30, 60)
        for i in 1...3 {
            let shown = Double(i) * step
            sp_thermal_pacer_on_presented(&p, shown, shown - 0.010, shown - 0.025, 0.0, step, 60)
        }
        let baseHold = sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.001, 3.0 * step, 0, 3, step)
        XCTAssertGreaterThan(baseHold, 0.008)

        // Record a 3 ms wake overshoot -> next hold must shrink by ~3 ms.
        sp_thermal_pacer_on_hold(&p, 0.003)
        let compensatedHold = sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.001, 3.0 * step, 0, 3, step)
        XCTAssertEqual(baseHold - compensatedHold, 0.003, accuracy: 0.0001)
    }

    // MARK: - 4. Guardrails, fallbacks, and detached stats summarization

    func testGuardsLoadingBackgroundNonMainThreadAndOncePerFrame() {
        let layer = NSObject()
        SPThermalRuntimeHarness.reset(withDisplayHz: 60)
        SPThermalRuntimeHarness.setVirtualClockEnabled(true)
        SPThermalRuntimeHarness.setVirtualTimeSeconds(1.0)
        SPThermalRuntimeHarness.attachLayer(layer)
        SPThermalRuntimeHarness.applyUserFpsCap(30)
        SPThermalRuntimeHarness.setCapQueue(SP_CAP_QUEUE_ON)
        SPThermalRuntimeHarness.flushPresentQueue()

        let step = sp_thermal_cadence_step(30, 60)
        for i in 0..<4 {
            let t0 = 1.0 + Double(i) * step
            SPThermalRuntimeHarness.setVirtualTimeSeconds(t0)
            SPThermalRuntimeHarness.paceFrameStart()
            SPThermalRuntimeHarness.setVirtualTimeSeconds(t0 + 0.005)
            let d = SPTestThermalDrawable(label: "w\(i)", layer: layer)
            SPThermalRuntimeHarness.onNextDrawable(d, layer: layer, waitSeconds: 0.0)
            let cb = SPTestThermalCommandBuffer()
            XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(
                cb, drawable: d, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0
            ))
            cb.fireScheduled()
            SPThermalRuntimeHarness.flushPresentQueue()
            cb.status = MTLCommandBufferStatus.completed.rawValue
            cb.gpuEndTime = t0 + 0.015
            d.completePresented(atTime: t0 + step)
            SPThermalRuntimeHarness.flushPresentQueue()
        }

        SPThermalRuntimeHarness.resetSleepStats()
        SPThermalRuntimeHarness.setVirtualTimeSeconds(1.0 + 4.0 * step + 0.001)

        SPThermalRuntimeHarness.setLoadingPresented(false)
        SPThermalRuntimeHarness.paceFrameStart()
        XCTAssertEqual(SPThermalRuntimeHarness.sleepCount(), 0)
        SPThermalRuntimeHarness.setLoadingPresented(true)

        SPThermalRuntimeHarness.setGpuPaused(true)
        SPThermalRuntimeHarness.paceFrameStart()
        XCTAssertEqual(SPThermalRuntimeHarness.sleepCount(), 0)
        SPThermalRuntimeHarness.setGpuPaused(false)

        let bgDone = expectation(description: "bg thread")
        DispatchQueue.global().async {
            SPThermalRuntimeHarness.paceFrameStart()
            bgDone.fulfill()
        }
        wait(for: [bgDone], timeout: 2.0)
        XCTAssertEqual(SPThermalRuntimeHarness.sleepCount(), 0)

        for _ in 0..<5 {
            SPThermalRuntimeHarness.paceFrameStart()
        }
        XCTAssertEqual(SPThermalRuntimeHarness.sleepCount(), 1)
        XCTAssertLessThanOrEqual(SPThermalRuntimeHarness.lastSleepSeconds(), step + 1e-6)
    }

    func testFallbackOnLateFrameMissingCallbacksAndStarvation() {
        var p = sp_thermal_pacer_state()
        sp_thermal_pacer_reset(&p, 0)
        let step = sp_thermal_cadence_step(30, 60)

        for i in 1...3 {
            let shown = Double(i) * step
            sp_thermal_pacer_on_presented(&p, shown, shown - 0.010, shown - 0.025, 0.0, step, 60)
        }
        let normalHold = sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.001, 3.0 * step, 0, 3, step)
        XCTAssertGreaterThan(normalHold, 0.005)
        XCTAssertLessThanOrEqual(normalHold, step)

        // Late frame triggers immediate backoff (0 hold).
        sp_thermal_pacer_on_presented(&p, 3.0 * step + 0.050, 3.0 * step + 0.045, 3.0 * step + 0.010, 0.0, step, 60)
        XCTAssertEqual(sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.051, 3.0 * step + 0.050, 0, 3, step), 0.0)

        // Missing presented callbacks -> 0 hold.
        sp_thermal_pacer_reset(&p, 0)
        for i in 1...3 {
            let shown = Double(i) * step
            sp_thermal_pacer_on_presented(&p, shown, shown - 0.010, shown - 0.025, 0.0, step, 60)
        }
        for _ in 0..<7 {
            _ = sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.001, 3.0 * step, 0, 3, step)
        }
        XCTAssertEqual(sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.001, 3.0 * step, 0, 3, step), 0.0)

        // Repeated drawable starvation latches disabled across resets with keep_disabled=1.
        sp_thermal_pacer_reset(&p, 0)
        for _ in 0..<SP_THERMAL_PACER_STARVATION_LIMIT {
            sp_thermal_pacer_on_starvation(&p)
        }
        XCTAssertEqual(p.disabled, 1)
        sp_thermal_pacer_reset(&p, 1)
        XCTAssertEqual(p.disabled, 1)
        for i in 1...4 {
            let shown = Double(i) * step
            sp_thermal_pacer_on_presented(&p, shown, shown - 0.010, shown - 0.025, 0.0, step, 60)
        }
        XCTAssertEqual(sp_thermal_pacer_hold_duration(&p, 4.0 * step + 0.001, 4.0 * step, 0, 3, step), 0.0)
    }

    func testLatencyDetachAndSummarizeOutsideLock() {
        var src = sp_thermal_latency_stats()
        var snap = sp_thermal_latency_stats()
        src.was_held = 1
        sp_thermal_latency_record(&src, -5.0)
        sp_thermal_latency_record(&src, 0.0)
        sp_thermal_latency_record(&src, 5000.0)
        sp_thermal_latency_record(&src, .nan)
        for v in 1...100 {
            sp_thermal_latency_record(&src, Double(v))
            sp_thermal_latency_record_hold(&src, Double(v) * 0.25)
        }
        sp_thermal_latency_detach(&src, &snap, 0)
        XCTAssertEqual(src.count, 0)
        XCTAssertEqual(src.hold_count, 0)
        XCTAssertEqual(src.was_held, 0)
        XCTAssertEqual(snap.was_held, 1)

        var med = 0.0, p95 = 0.0, medHold = 0.0
        XCTAssertEqual(sp_thermal_latency_summarize(&snap, &med, &p95, &medHold), 100)
        XCTAssertEqual(med, 50.5, accuracy: 0.05)
        XCTAssertEqual(p95, 95.05, accuracy: 0.1)
        XCTAssertEqual(medHold, 12.625, accuracy: 0.05)
    }
}

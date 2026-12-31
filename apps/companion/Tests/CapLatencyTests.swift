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
            cb.gpuEndTime = (t - gap) + 0.010  // finished well before target refresh
            d.completePresented(atTime: t)
            SPThermalRuntimeHarness.flushPresentQueue()
        }
        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 30, "uneven 40 fps must fall back to 30 fps")
        XCTAssertEqual(SPThermalRuntimeHarness.screenRateWanted(), 0, "a rate given up isn't asked for any more")
        let shownLine = try XCTUnwrap(SPThermalRuntimeHarness.takeShownLine())
        XCTAssertTrue(shownLine.hasPrefix("cap shown: "), "got: \(shownLine)")
        XCTAssertTrue(shownLine.contains("on time "), "got: \(shownLine)")
        XCTAssertTrue(shownLine.contains("early "), "got: \(shownLine)")
        XCTAssertTrue(shownLine.contains("1 late "), "got: \(shownLine)")
        XCTAssertTrue(shownLine.contains("later "), "got: \(shownLine)")
        // The pool's rules hear of the same frames, half of them late.
        let counts = shownLine.matches(of: #/(\d+)/#).compactMap { Int($0.output.1) }
        let heard = SPThermalRuntimeHarness.poolFrames().matches(of: #/(\d+)/#).compactMap { Int($0.output.1) }
        XCTAssertEqual(heard.first, counts.last, "pool: \(heard), log: \(shownLine)")
        XCTAssertGreaterThan(heard[1], 50)
        XCTAssertLessThan(heard[1], heard[0])
        XCTAssertNil(SPThermalRuntimeHarness.takeShownLine(), "second take in same empty window must be nil")

        // 5 s of even 30 fps later the screen is asked for 40 again, and with 25 ms steps it stays.
        func show(_ i: Int, gap: Double) {
            let d = SPTestThermalDrawable(label: "back\(i)", layer: layer)
            let cb = SPTestThermalCommandBuffer()
            XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(
                cb, drawable: d, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0
            ))
            cb.fireScheduled()
            SPThermalRuntimeHarness.flushPresentQueue()
            cb.status = MTLCommandBufferStatus.completed.rawValue
            cb.gpuEndTime = t + 0.010
            t += gap
            d.completePresented(atTime: t)
            SPThermalRuntimeHarness.flushPresentQueue()
        }
        for i in 0..<120 { show(i, gap: 1.0 / 30.0) }
        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 30, "tried again too early")
        for i in 120..<155 { show(i, gap: 1.0 / 30.0) }
        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 40, "40 fps wasn't tried again")
        XCTAssertEqual(SPThermalRuntimeHarness.screenRateWanted(), 40)
        for i in 155..<500 { show(i, gap: 0.025) }
        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 40)
    }

    /// A 40 fps cap on a ProMotion iPhone asks the screen for 40 Hz, and nothing else does.
    func testScreenIsAskedForTheCapsRateOnlyForIPhones40() {
        func wanted(hz: Int, isPhone: Bool, key: Bool, cap: Int32) -> Int32 {
            SPThermalRuntimeHarness.reset(withDisplayHz: hz, isPhone: isPhone, phoneHighRefresh: key)
            SPThermalRuntimeHarness.applyUserFpsCap(cap)
            XCTAssertEqual(SPThermalRuntimeHarness.screenRateWanted(), 0, "asked before the game has a layer")
            SPThermalRuntimeHarness.attachLayer(NSObject())
            return SPThermalRuntimeHarness.screenRateWanted()
        }
        for key in [false, true] {
            XCTAssertEqual(wanted(hz: 120, isPhone: true, key: key, cap: 40), 40)
            for cap: Int32 in [0, 30, 60] { XCTAssertEqual(wanted(hz: 120, isPhone: true, key: key, cap: cap), 0) }
        }
        for cap: Int32 in [0, 30, 40, 60] {
            XCTAssertEqual(wanted(hz: 60, isPhone: true, key: false, cap: cap), 0)
            XCTAssertEqual(wanted(hz: 120, isPhone: false, key: false, cap: cap), 0)
        }

        // A change in the game follows at once, and lifting the cap ends the wish.
        XCTAssertEqual(wanted(hz: 120, isPhone: true, key: false, cap: 40), 40)
        for (cap, rate): (Int32, Int32) in [(30, 0), (40, 40), (0, 0)] {
            SPThermalRuntimeHarness.applyUserFpsCap(cap)
            XCTAssertEqual(SPThermalRuntimeHarness.screenRateWanted(), rate, "cap \(cap)")
        }
    }

    /// Low Power Mode steps 40 -> 30 on a ProMotion iPhone without marking 40 failed; turning it off
    /// restores 40 and ignores the first 5 s of 60 Hz transition frames.
    func testLowPowerModePauses40AndGraceWindowPreventsFalseFallback() {
        let layer = NSObject()
        SPThermalRuntimeHarness.reset(withDisplayHz: 120, isPhone: true, phoneHighRefresh: false)
        SPThermalRuntimeHarness.setVirtualClockEnabled(true)
        SPThermalRuntimeHarness.setVirtualTimeSeconds(10.0)
        SPThermalRuntimeHarness.attachLayer(layer)
        SPThermalRuntimeHarness.applyUserFpsCap(40)
        SPThermalRuntimeHarness.flushPresentQueue()

        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 40)
        XCTAssertEqual(SPThermalRuntimeHarness.screenRateWanted(), 40)
        XCTAssertEqual(SPThermalRuntimeHarness.lowPowerCapped(), 0)

        // Turn Low Power Mode ON: runs at 30, stops asking for 40 Hz.
        SPThermalRuntimeHarness.setLowPowerMode(true)
        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 30)
        XCTAssertEqual(SPThermalRuntimeHarness.screenRateWanted(), 0)
        XCTAssertEqual(SPThermalRuntimeHarness.lowPowerCapped(), 1)

        // Turn Low Power Mode OFF at t = 20.0: back to 40, asks for 40 Hz again, 5 s grace window.
        SPThermalRuntimeHarness.setVirtualTimeSeconds(20.0)
        SPThermalRuntimeHarness.setLowPowerMode(false)
        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 40)
        XCTAssertEqual(SPThermalRuntimeHarness.screenRateWanted(), 40)
        XCTAssertEqual(SPThermalRuntimeHarness.lowPowerCapped(), 0)

        // Feed 3.5 s of 60 Hz steps (33.3 ms) right after Low Power Mode turns off: must NOT fall back.
        var t = 20.0
        for i in 0..<105 {
            let d = SPTestThermalDrawable(label: "lp\(i)", layer: layer)
            let cb = SPTestThermalCommandBuffer()
            XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(
                cb, drawable: d, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0
            ))
            cb.fireScheduled()
            SPThermalRuntimeHarness.flushPresentQueue()
            let prev = t
            t += 1.0 / 30.0
            cb.status = MTLCommandBufferStatus.completed.rawValue
            cb.gpuEndTime = prev + 0.010
            d.completePresented(atTime: t)
            SPThermalRuntimeHarness.flushPresentQueue()
        }
        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 40, "3.5 s of 60 Hz transition after Low Power Mode must not fail 40")
        XCTAssertEqual(SPThermalRuntimeHarness.screenRateWanted(), 40)
    }

    // Control Center over the game: the scene is inactive, the game draws on, and on an iPhone with an A20 Pro most of
    // its frames were shown late. That took 40 fps away until the next trip to another app.
    func testControlCenterDoesntCostThe40FpsCap() {
        let layer = NSObject()
        SPThermalRuntimeHarness.reset(withDisplayHz: 120, isPhone: true, phoneHighRefresh: false)
        SPThermalRuntimeHarness.setVirtualClockEnabled(true)
        defer { SPThermalRuntimeHarness.setVirtualClockEnabled(false) }
        var t = 10.0
        SPThermalRuntimeHarness.setVirtualTimeSeconds(t)
        SPThermalRuntimeHarness.attachLayer(layer)
        SPThermalRuntimeHarness.applyUserFpsCap(40)
        SPThermalRuntimeHarness.flushPresentQueue()
        func show(_ frames: Int) {
            for i in 0..<frames where SPThermalRuntimeHarness.effectiveFps() == 40 {
                let d = SPTestThermalDrawable(label: "cc\(i)", layer: layer)
                let cb = SPTestThermalCommandBuffer()
                XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(
                    cb, drawable: d, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0
                ))
                cb.fireScheduled()
                SPThermalRuntimeHarness.flushPresentQueue()
                cb.status = MTLCommandBufferStatus.completed.rawValue
                cb.gpuEndTime = t + 0.010
                t += 1.0 / 30.0
                SPThermalRuntimeHarness.setVirtualTimeSeconds(t)
                d.completePresented(atTime: t)
                SPThermalRuntimeHarness.flushPresentQueue()
            }
        }
        let scene = { (name: String) in NotificationCenter.default.post(name: Notification.Name(name), object: nil) }
        scene("UISceneWillDeactivateNotification")
        show(300)
        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 40, "10 s under Control Center")
        scene("UISceneDidActivateNotification")
        show(120)
        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 40, "4 s after it")
        show(300)
        XCTAssertEqual(SPThermalRuntimeHarness.effectiveFps(), 30, "a screen that stays on 60 Hz steps with nothing over it")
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
            sp_thermal_pacer_on_presented(&p, shown, shown - 0.010, shown - 0.025, 0.0, step, 60, 0)
        }
        let baseHold = sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.001, 3.0 * step, 0, 3, step)
        XCTAssertGreaterThan(baseHold, 0.008)

        // Record a 3 ms wake overshoot -> next hold must shrink by ~3 ms.
        sp_thermal_pacer_on_hold(&p, 0.003)
        let compensatedHold = sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.001, 3.0 * step, 0, 3, step)
        XCTAssertEqual(baseHold - compensatedHold, 0.003, accuracy: 0.0001)
    }

    // MARK: - 4. Session-disable safeguards (sustained lateness, bursts, leaked token, AB honesty)

    private struct GuardSimResult {
        let fps: Double
        let postDisableFps: Double
        let postDisableMedianMs: Double
        let postDisableSleeps: Int
        let disabled: Bool
        let reason: sp_thermal_pacer_disable_reason
        let disabledAtFrame: Int
    }

    /// Separate-presenter-thread simulation supporting hidden post-GPUEndTime delay (harmful pacer),
    /// a leaked unpresented drawable token, or a temporary slow burst.
    private func simulateGuard(
        mode: sp_thermal_cap_queue_mode,
        hiddenGpuMs: Double = 0.0,
        leakAt: Int = -1,
        burstStart: Int = -1,
        burstLen: Int = 0,
        burstCpuMs: Double = 15.0,
        burstGpuMs: Double = 30.0,
        shownCallbackMs: Double = 0.0,
        jitterFrac: Double = 0.0,
        frames: Int = 360,
        warmup: Int = 20
    ) -> GuardSimResult {
        let layer = NSObject()
        SPThermalRuntimeHarness.reset(withDisplayHz: 60)
        SPThermalRuntimeHarness.setVirtualClockEnabled(true)
        SPThermalRuntimeHarness.setVirtualTimeSeconds(10.0)
        SPThermalRuntimeHarness.setSleepOvershootSeconds(0.0015)
        SPThermalRuntimeHarness.attachLayer(layer)
        SPThermalRuntimeHarness.applyUserFpsCap(30)
        SPThermalRuntimeHarness.setCapQueue(mode)
        SPThermalRuntimeHarness.flushPresentQueue()

        let vsync = 1.0 / 60.0
        let total = warmup + frames
        let minDur = sp_thermal_present_duration(30, 60)

        struct PendingP {
            let d: SPTestThermalDrawable
            let cb: SPTestThermalCommandBuffer
            let presentAt: Double
            let gpuTime: Double
            let idx: Int
        }
        struct DispF {
            let d: SPTestThermalDrawable
            let cb: SPTestThermalCommandBuffer
            let gpuEnd: Double
            let minDur: Double
            let idx: Int
        }

        final class St {
            var pq: [PendingP] = []
            var dq: [DispF] = []
            var toldQ: [(at: Double, item: DispF, shown: Double)] = []  // shown, the app not told yet
            var onScreen = false
            var freeCount = 3
            var lastShown = 0.0
            var gpuFree = 10.0
            var shown: [Double]
            init(_ n: Int) { shown = [Double](repeating: 0.0, count: n) }
        }
        let st = St(total)
        var inputs = [Double](repeating: 0.0, count: total)
        var leakedKeepAlive: [SPTestThermalDrawable] = []

        func adv(until t: Double) {
            var prog = true
            while prog {
                prog = false
                while let p = st.pq.first, p.presentAt <= t + 1e-9 {
                    st.pq.removeFirst()
                    let saved = SPThermalRuntimeHarness.nowSeconds()
                    SPThermalRuntimeHarness.setVirtualTimeSeconds(p.presentAt)
                    var applied = 0.0
                    p.d.onPresent = { _, sel, _ in if sel == "presentAfterMinimumDuration:" { applied = minDur } }
                    if SPThermalRuntimeHarness.interceptPresent(p.cb, drawable: p.d, mode: SP_THERMAL_PRESENT_RELATIVE,
                                                                explicitDuration: false, value: 0.0) {
                        p.cb.fireScheduled()
                        SPThermalRuntimeHarness.flushPresentQueue()
                    }
                    SPThermalRuntimeHarness.setVirtualTimeSeconds(saved)
                    let gs = max(p.presentAt, st.gpuFree)
                    let ge = gs + p.gpuTime
                    st.gpuFree = ge
                    st.dq.append(DispF(d: p.d, cb: p.cb, gpuEnd: ge, minDur: applied, idx: p.idx))
                    prog = true
                }
                while let item = st.dq.first {
                    let elig = max(item.gpuEnd + hiddenGpuMs / 1000.0, st.lastShown > 0.0 ? st.lastShown + item.minDur : 0.0)
                    var sh = nextVsync(elig, period: vsync)
                    if st.lastShown > 0.0 && sh <= st.lastShown + 1e-6 { sh = nextVsync(st.lastShown + vsync, period: vsync) }
                    if sh > t + 1e-9 { break }
                    st.dq.removeFirst()
                    st.lastShown = sh
                    if st.onScreen { st.freeCount += 1 }
                    st.onScreen = true
                    item.cb.status = MTLCommandBufferStatus.completed.rawValue
                    item.cb.gpuEndTime = item.gpuEnd
                    st.toldQ.append((at: sh + shownCallbackMs / 1000.0, item: item, shown: sh))
                    st.shown[item.idx] = sh
                    prog = true
                }
                while let told = st.toldQ.first, told.at <= t + 1e-9 {
                    st.toldQ.removeFirst()
                    told.item.d.completePresented(atTime: told.shown)
                    SPThermalRuntimeHarness.flushPresentQueue()
                    prog = true
                }
            }
        }

        var rng: UInt32 = 0x12345678
        var disabledAt = -1
        var sleepsAtDisable = 0

        for i in 0..<total {
            rng = rng &* 1664525 &+ 1013904223
            let u1 = (Double(rng >> 8) / Double(1 << 24)) * 2.0 - 1.0
            rng = rng &* 1664525 &+ 1013904223
            let u2 = (Double(rng >> 8) / Double(1 << 24)) * 2.0 - 1.0

            if leakAt >= 0 && i == warmup + leakAt {
                let leaked = SPTestThermalDrawable(label: "leaked", layer: layer)
                SPThermalRuntimeHarness.onNextDrawable(leaked, layer: layer, waitSeconds: 0.0)
                leakedKeepAlive.append(leaked)
            }

            adv(until: SPThermalRuntimeHarness.nowSeconds())
            SPThermalRuntimeHarness.paceFrameStart()
            if disabledAt < 0 && SPThermalRuntimeHarness.pacerDisabledFlag() != 0 {
                disabledAt = i - warmup
                sleepsAtDisable = Int(SPThermalRuntimeHarness.sleepCount())
            }
            adv(until: SPThermalRuntimeHarness.nowSeconds())
            inputs[i] = SPThermalRuntimeHarness.nowSeconds()

            let inBurst = burstStart >= 0 && i >= warmup + burstStart && i < warmup + burstStart + burstLen
            let fCpu = (inBurst ? (burstCpuMs / 1000.0) : 0.007) * (1.0 + u1 * jitterFrac)
            let fGpu = (inBurst ? (burstGpuMs / 1000.0) : 0.017) * (1.0 + u2 * jitterFrac)

            SPThermalRuntimeHarness.advanceVirtualTimeSeconds(fCpu * 0.85)
            adv(until: SPThermalRuntimeHarness.nowSeconds())

            let nd0 = SPThermalRuntimeHarness.nowSeconds()
            while st.freeCount <= 0 {
                var nt = 1e9
                if let p = st.pq.first, p.presentAt < nt { nt = p.presentAt }
                if let h = st.dq.first {
                    let elig = max(h.gpuEnd + hiddenGpuMs / 1000.0, st.lastShown > 0.0 ? st.lastShown + h.minDur : 0.0)
                    var sh = nextVsync(elig, period: vsync)
                    if st.lastShown > 0.0 && sh <= st.lastShown + 1e-6 { sh = nextVsync(st.lastShown + vsync, period: vsync) }
                    if sh < nt { nt = sh }
                }
                if nt > SPThermalRuntimeHarness.nowSeconds() { SPThermalRuntimeHarness.setVirtualTimeSeconds(nt) }
                adv(until: SPThermalRuntimeHarness.nowSeconds())
            }
            let ndb = SPThermalRuntimeHarness.nowSeconds() - nd0
            st.freeCount -= 1
            let d = SPTestThermalDrawable(label: "g\(i)", layer: layer)
            SPThermalRuntimeHarness.onNextDrawable(d, layer: layer, waitSeconds: ndb)
            SPThermalRuntimeHarness.advanceVirtualTimeSeconds(fCpu * 0.15)
            let handoff = SPThermalRuntimeHarness.nowSeconds()
            st.pq.append(PendingP(d: d, cb: SPTestThermalCommandBuffer(), presentAt: handoff + 0.002, gpuTime: fGpu, idx: i))
        }

        let totalSleeps = Int(SPThermalRuntimeHarness.sleepCount())
        adv(until: 1e9)
        _ = leakedKeepAlive.count

        let fps = Double(frames - 1) / (st.shown[total - 1] - st.shown[warmup])
        let tailStart = max(warmup + 1, total - 80)
        let postFps = Double(total - 1 - tailStart) / (st.shown[total - 1] - st.shown[tailStart])
        var tailLat = (tailStart..<total).map { (st.shown[$0] - inputs[$0]) * 1000.0 }
        tailLat.sort()
        let postMed = tailLat[tailLat.count / 2]

        return GuardSimResult(
            fps: fps,
            postDisableFps: postFps,
            postDisableMedianMs: postMed,
            postDisableSleeps: disabledAt >= 0 ? (totalSleeps - sleepsAtDisable) : 0,
            disabled: SPThermalRuntimeHarness.pacerDisabledFlag() != 0,
            reason: SPThermalRuntimeHarness.pacerDisableReason(),
            disabledAtFrame: disabledAt
        )
    }

    func testSustainedLatenessWhileHeldDisablesForSessionAndMatchesUnset() {
        for hidden in [10.0, 15.0] {
            let unset = simulateGuard(mode: SP_CAP_QUEUE_OFF, hiddenGpuMs: hidden)
            let guarded = simulateGuard(mode: SP_CAP_QUEUE_ON, hiddenGpuMs: hidden)
            XCTAssertTrue(guarded.disabled, "hidden +\(hidden) ms must disable pacer for session")
            XCTAssertEqual(guarded.reason, SP_PACER_DISABLE_SUSTAINED_LATE)
            XCTAssertEqual(SPThermalRuntimeHarness.capQueueHoldingFlag(), 0)
            XCTAssertEqual(guarded.postDisableSleeps, 0, "must perform zero sleeps after session disable")
            XCTAssertEqual(guarded.postDisableFps, unset.postDisableFps, accuracy: 0.1)
            XCTAssertEqual(guarded.postDisableMedianMs, unset.postDisableMedianMs, accuracy: 1.0)
        }
    }

    func testBurstSweep108CasesNeverFalselyDisablesPacer() {
        // 3 CPUs x 4 GPUs x 3 durations x 3 jitters = 108 cases (including 10 ms CPU, 34 ms GPU, 300 frames).
        let cpus = [10.0, 30.0, 100.0]
        let gpus = [20.0, 34.0, 45.0, 60.0]
        let lens = [12, 60, 300]
        let jitters = [0.0, 0.15, 0.30]
        var count = 0
        for cpu in cpus {
            for gpu in gpus {
                for len in lens {
                    for jit in jitters {
                        count += 1
                        let r = simulateGuard(
                            mode: SP_CAP_QUEUE_ON,
                            burstStart: 30,
                            burstLen: len,
                            burstCpuMs: cpu,
                            burstGpuMs: gpu,
                            jitterFrac: jit,
                            frames: len + 60,
                            warmup: 20
                        )
                        XCTAssertFalse(
                            r.disabled,
                            "false shut-off on burst cpu=\(cpu) gpu=\(gpu) len=\(len) jit=\(jit) reason=\(r.reason.rawValue)"
                        )
                    }
                }
            }
        }
        XCTAssertEqual(count, 108)
    }

    func testCapShownLineCountsLateShownFramesIdenticallyAcrossModes() throws {
        // Pure-C unit check: 30 fps on 60 Hz (step 33.33 ms, vsync 16.67 ms, tol 2.5 ms):
        // 33.3 ms on time, 50 ms = 1 late, 66.7 ms and 100 ms = later.
        let step = sp_thermal_cadence_step(30, 60)
        XCTAssertEqual(sp_thermal_classify_shown_gap(1.0 / 30.0, step, 60), SP_THERMAL_GAP_ON_TIME)
        XCTAssertEqual(sp_thermal_classify_shown_gap(3.0 / 60.0, step, 60), SP_THERMAL_GAP_ONE_LATE)
        XCTAssertEqual(sp_thermal_classify_shown_gap(4.0 / 60.0, step, 60), SP_THERMAL_GAP_LATER)
        XCTAssertEqual(sp_thermal_classify_shown_gap(6.0 / 60.0, step, 60), SP_THERMAL_GAP_LATER)

        // End-to-end check in SP_CAP_QUEUE_OFF (unset), SP_CAP_QUEUE_ON (held), and SP_CAP_QUEUE_AB (not held):
        for mode in [SP_CAP_QUEUE_OFF, SP_CAP_QUEUE_ON, SP_CAP_QUEUE_AB] {
            let layer = NSObject()
            SPThermalRuntimeHarness.reset(withDisplayHz: 60)
            SPThermalRuntimeHarness.setVirtualClockEnabled(true)
            SPThermalRuntimeHarness.setVirtualTimeSeconds(10.0)
            SPThermalRuntimeHarness.attachLayer(layer)
            SPThermalRuntimeHarness.applyUserFpsCap(30)
            SPThermalRuntimeHarness.setCapQueue(mode)
            SPThermalRuntimeHarness.flushPresentQueue()

            let shownTimes = [10.03333, 10.06667, 10.11667, 10.18333]  // gaps: 33.3 (on time), 50.0 (1 late), 66.7 (later)
            for (i, shown) in shownTimes.enumerated() {
                SPThermalRuntimeHarness.setVirtualTimeSeconds(shown - 0.025)
                SPThermalRuntimeHarness.paceFrameStart()
                let d = SPTestThermalDrawable(label: "l\(i)", layer: layer)
                SPThermalRuntimeHarness.onNextDrawable(d, layer: layer, waitSeconds: 0.0)
                let cb = SPTestThermalCommandBuffer()
                XCTAssertTrue(SPThermalRuntimeHarness.interceptPresent(
                    cb, drawable: d, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0
                ))
                cb.fireScheduled()
                SPThermalRuntimeHarness.flushPresentQueue()
                cb.status = MTLCommandBufferStatus.completed.rawValue
                cb.gpuEndTime = shown - 0.005
                d.completePresented(atTime: shown)
                SPThermalRuntimeHarness.flushPresentQueue()
            }
            let latLine = try XCTUnwrap(SPThermalRuntimeHarness.takeLatencyLine())
            let expectedPrefix = mode == SP_CAP_QUEUE_ON ? "cap latency: held, median " : "cap latency: not held, median "
            XCTAssertTrue(latLine.hasPrefix(expectedPrefix), "got: \(latLine)")
            XCTAssertFalse(latLine.contains("late 1r"), "duplicate late counts must be removed from cap latency: \(latLine)")
            let shownLine = try XCTUnwrap(SPThermalRuntimeHarness.takeShownLine())
            XCTAssertEqual(shownLine, "cap shown: 30 fps, on time 1, early 0, 1 late 1, later 1 (3 gaps)")
        }
    }

    // MARK: - 3-drawable cadence fallback sweep & iPhone Unlimited-with-key parity

    private func simulateCadenceQueue(
        reportedHz: Int,
        panelPeriodS: Double,
        isPhone: Bool,
        phoneHighRefresh: Bool,
        cap: Int,
        cpuMs: Double,
        gpuMs: Double,
        jitterFrac: Double,
        burstStart: Int = -1,
        burstLen: Int = 0,
        burstCpuMs: Double = 0.0,
        burstGpuMs: Double = 0.0,
        frames: Int = 260
    ) -> (finalFps: Int32, fallbackAtSeconds: Double?, avgFps: Double, medianLatMs: Double, p95LatMs: Double, gapsOver17: Int) {
        UserDefaults.standard.removeObject(forKey: SP_FPS_CAP_KEY)
        UserDefaults.standard.removeObject(forKey: SP_THERMAL_SAVER_KEY)
        defer {
            UserDefaults.standard.removeObject(forKey: SP_FPS_CAP_KEY)
            UserDefaults.standard.removeObject(forKey: SP_THERMAL_SAVER_KEY)
        }
        let layer = NSObject()
        SPThermalRuntimeHarness.reset(withDisplayHz: reportedHz, isPhone: isPhone, phoneHighRefresh: phoneHighRefresh)
        SPThermalRuntimeHarness.setVirtualClockEnabled(true)
        SPThermalRuntimeHarness.setVirtualTimeSeconds(10.0)
        SPThermalRuntimeHarness.attachLayer(layer)
        if cap > 0 { SPThermalRuntimeHarness.applyUserFpsCap(Int32(cap)) }
        SPThermalRuntimeHarness.setCapQueue(SP_CAP_QUEUE_OFF)
        SPThermalRuntimeHarness.flushPresentQueue()

        let startFps = SPThermalRuntimeHarness.effectiveFps()
        var fallbackAt: Double? = nil

        struct DisplayItem {
            let drawable: SPTestThermalDrawable
            let cb: SPTestThermalCommandBuffer
            let gpuEndTime: Double
            let minDuration: Double
            let index: Int
        }

        final class QState {
            var displayQ: [DisplayItem] = []
            var onScreen = false
            var freeCount = 3
            var lastShown = 0.0
            var gpuFree = 10.0
            var shownByIndex: [Double]
            init(total: Int) { shownByIndex = [Double](repeating: 0.0, count: total) }
        }

        let st = QState(total: frames)
        var inputByIndex = [Double](repeating: 0.0, count: frames)

        func advanceDisplay(until untilT: Double) {
            while !st.displayQ.isEmpty {
                let item = st.displayQ[0]
                let minTarget = st.lastShown > 0.0 ? (st.lastShown + item.minDuration) : 0.0
                let eligible = max(item.gpuEndTime, minTarget)
                var shown = nextVsync(eligible, period: panelPeriodS)
                if st.lastShown > 0.0 && shown <= st.lastShown + 1e-6 {
                    shown = nextVsync(st.lastShown + panelPeriodS, period: panelPeriodS)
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
                if fallbackAt == nil && SPThermalRuntimeHarness.effectiveFps() != startFps {
                    fallbackAt = shown - 10.0
                }
            }
        }

        var rng: UInt32 = 0x51a7f00d
        for i in 0..<frames {
            rng = rng &* 1664525 &+ 1013904223
            let u1 = (Double(rng >> 8) / Double(1 << 24)) * 2.0 - 1.0
            rng = rng &* 1664525 &+ 1013904223
            let u2 = (Double(rng >> 8) / Double(1 << 24)) * 2.0 - 1.0

            let inBurst = burstStart >= 0 && i >= burstStart && i < burstStart + burstLen
            let frameCpu = max(1.0, (inBurst ? burstCpuMs : cpuMs) * (1.0 + u1 * jitterFrac)) / 1000.0
            let frameGpu = max(1.0, (inBurst ? burstGpuMs : gpuMs) * (1.0 + u2 * jitterFrac)) / 1000.0

            advanceDisplay(until: SPThermalRuntimeHarness.nowSeconds())
            SPThermalRuntimeHarness.paceFrameStart()
            inputByIndex[i] = SPThermalRuntimeHarness.nowSeconds()

            SPThermalRuntimeHarness.advanceVirtualTimeSeconds(frameCpu * 0.85)
            advanceDisplay(until: SPThermalRuntimeHarness.nowSeconds())

            let ndStart = SPThermalRuntimeHarness.nowSeconds()
            while st.freeCount <= 0 {
                guard let head = st.displayQ.first else { break }
                let minTarget = st.lastShown > 0.0 ? (st.lastShown + head.minDuration) : 0.0
                let eligible = max(head.gpuEndTime, minTarget)
                var shown = nextVsync(eligible, period: panelPeriodS)
                if st.lastShown > 0.0 && shown <= st.lastShown + 1e-6 {
                    shown = nextVsync(st.lastShown + panelPeriodS, period: panelPeriodS)
                }
                if shown > SPThermalRuntimeHarness.nowSeconds() {
                    SPThermalRuntimeHarness.setVirtualTimeSeconds(shown)
                }
                advanceDisplay(until: SPThermalRuntimeHarness.nowSeconds())
            }
            let ndBlocked = SPThermalRuntimeHarness.nowSeconds() - ndStart
            st.freeCount -= 1

            let d = SPTestThermalDrawable(label: "q\(i)", layer: layer)
            SPThermalRuntimeHarness.onNextDrawable(d, layer: layer, waitSeconds: ndBlocked)
            SPThermalRuntimeHarness.advanceVirtualTimeSeconds(frameCpu * 0.15)
            advanceDisplay(until: SPThermalRuntimeHarness.nowSeconds())

            let submitT = SPThermalRuntimeHarness.nowSeconds()
            let cb = SPTestThermalCommandBuffer()
            var appliedMinDur = 0.0
            let curEff = SPThermalRuntimeHarness.effectiveFps()
            let expectedMinDur = curEff > 0 ? sp_thermal_present_duration(curEff, Int32(reportedHz)) : 0.0
            d.onPresent = { _, selector, _ in
                if selector == "presentAfterMinimumDuration:" { appliedMinDur = expectedMinDur }
            }
            let intercepted = SPThermalRuntimeHarness.interceptPresent(
                cb, drawable: d, mode: SP_THERMAL_PRESENT_RELATIVE, explicitDuration: false, value: 0.0
            )
            if intercepted {
                cb.fireScheduled()
                SPThermalRuntimeHarness.flushPresentQueue()
            }
            let gpuStart = max(submitT, st.gpuFree)
            let gpuEnd = gpuStart + frameGpu
            st.gpuFree = gpuEnd
            st.displayQ.append(DisplayItem(drawable: d, cb: cb, gpuEndTime: gpuEnd, minDuration: appliedMinDur, index: i))
        }
        advanceDisplay(until: 1e9)

        let warmup = min(24, frames / 4)
        var lats: [Double] = []
        var gapsOver17 = 0
        for i in warmup..<frames {
            lats.append((st.shownByIndex[i] - inputByIndex[i]) * 1000.0)
            if i > warmup && (st.shownByIndex[i] - st.shownByIndex[i - 1]) * 1000.0 > 17.5 {
                gapsOver17 += 1
            }
        }
        lats.sort()
        let avgFps = Double(frames - 1 - warmup) / (st.shownByIndex[frames - 1] - st.shownByIndex[warmup])
        return (
            SPThermalRuntimeHarness.effectiveFps(),
            fallbackAt,
            avgFps,
            lats[lats.count / 2],
            lats[Int(Double(lats.count - 1) * 0.95)],
            gapsOver17
        )
    }

    func testCadenceFallbackSweepOn3DrawableQueue() {
        // A. 120 Hz screen that DOES follow 40 fps: zero false fallbacks across loads, jitter,
        // long GPU-/CPU-bound stretches (~33 fps under 40), and 30..300-frame bursts.
        var goodCases = 0
        for cpu in [5.0, 12.0, 20.0, 24.0] {
            for gpu in [10.0, 17.0, 22.0, 24.0] {
                for jit in [0.15, 0.25] {
                    let r = simulateCadenceQueue(
                        reportedHz: 120, panelPeriodS: 1.0 / 120.0, isPhone: true, phoneHighRefresh: false,
                        cap: 40, cpuMs: cpu, gpuMs: gpu, jitterFrac: jit, frames: 240
                    )
                    goodCases += 1
                    XCTAssertEqual(r.finalFps, 40,
                                   "false fallback on following screen: cap=40 cpu=\(cpu) gpu=\(gpu) jit=\(jit)")
                }
            }
        }
        // Long overloaded stretches: ~33 fps under 40 cap (both GPU- and CPU-bound).
        for (cpu, gpu) in [(8.0, 30.0), (30.0, 12.0)] {
            let r = simulateCadenceQueue(
                reportedHz: 120, panelPeriodS: 1.0 / 120.0, isPhone: true, phoneHighRefresh: false,
                cap: 40, cpuMs: cpu, gpuMs: gpu, jitterFrac: 0.15, frames: 300
            )
            goodCases += 1
            XCTAssertEqual(r.finalFps, 40, "false fallback on overloaded stretch cap=40 cpu=\(cpu) gpu=\(gpu)")
        }
        // Heavy bursts of 30, 60, 120, 300 frames under 40 cap.
        for burstLen in [30, 60, 120, 300] {
            let r = simulateCadenceQueue(
                reportedHz: 120, panelPeriodS: 1.0 / 120.0, isPhone: true, phoneHighRefresh: false,
                cap: 40, cpuMs: 7.0, gpuMs: 14.0, jitterFrac: 0.20,
                burstStart: 40, burstLen: burstLen, burstCpuMs: 26.0, burstGpuMs: 28.0,
                frames: burstLen + 120
            )
            goodCases += 1
            XCTAssertEqual(r.finalFps, 40, "false fallback on burst cap=40 len=\(burstLen)")
        }
        XCTAssertEqual(goodCases, 38)

        // B. Screen quantized to 60 Hz multiples: when the game keeps up, always falls back within ~6 s.
        var badCases = 0
        for cpu in [5.0, 9.0, 12.0] {
            for gpu in [10.0, 14.0, 17.0] {
                let r = simulateCadenceQueue(
                    reportedHz: 120, panelPeriodS: 1.0 / 60.0, isPhone: true, phoneHighRefresh: false,
                    cap: 40, cpuMs: cpu, gpuMs: gpu, jitterFrac: 0.15, frames: 260
                )
                badCases += 1
                XCTAssertEqual(r.finalFps, 30, "expected 60 Hz-quantized fallback to 30 for cap=40 cpu=\(cpu) gpu=\(gpu)")
                let fbS = r.fallbackAtSeconds ?? 999.0
                XCTAssertLessThanOrEqual(fbS, 6.0, "fallback took too long (\(fbS) s) for cap=40 cpu=\(cpu) gpu=\(gpu)")
            }
        }
        XCTAssertEqual(badCases, 9)
    }

    func testIPhoneUnlimitedWithHighRefreshKeyIsPlainEven60WithNoAddedLatency() {
        // Baseline: 60 Hz iPhone without key, Unlimited (native 60 Hz, effective_fps == 0).
        let baseline = simulateCadenceQueue(
            reportedHz: 60, panelPeriodS: 1.0 / 60.0, isPhone: true, phoneHighRefresh: false,
            cap: 0, cpuMs: 7.0, gpuMs: 15.0, jitterFrac: 0.05, frames: 200
        )
        // With CADisableMinimumFrameDurationOnPhone=YES on 120 Hz iPhone, Unlimited must be a plain,
        // even 60 fps with no added delay from queued frames beyond baseline.
        let withKey = simulateCadenceQueue(
            reportedHz: 120, panelPeriodS: 1.0 / 120.0, isPhone: true, phoneHighRefresh: true,
            cap: 0, cpuMs: 7.0, gpuMs: 15.0, jitterFrac: 0.05, frames: 200
        )
        XCTAssertEqual(withKey.finalFps, 60)
        XCTAssertEqual(withKey.avgFps, 60.0, accuracy: 0.1)
        XCTAssertEqual(withKey.gapsOver17, 0, "Unlimited with key must be an even 60 fps")
        XCTAssertLessThanOrEqual(withKey.medianLatMs, baseline.medianLatMs + 0.5,
                                 "Unlimited with key added latency: \(withKey.medianLatMs) vs \(baseline.medianLatMs)")
        XCTAssertLessThanOrEqual(withKey.p95LatMs, baseline.p95LatMs + 0.5,
                                 "Unlimited with key added p95 latency: \(withKey.p95LatMs) vs \(baseline.p95LatMs)")
    }

    func testShortSlowBurstAndTransitionsDoNotDisablePacer() {
        let burst = simulateGuard(mode: SP_CAP_QUEUE_ON, burstStart: 80, burstLen: 45, jitterFrac: 0.15)
        XCTAssertFalse(burst.disabled, "a 1.5 s slow burst must not disable the pacer for good")
        XCTAssertEqual(burst.reason, SP_PACER_DISABLE_NONE)
        XCTAssertEqual(SPThermalRuntimeHarness.capQueueHoldingFlag(), 1)
        XCTAssertEqual(burst.fps, 30.0, accuracy: 0.1)

        // Background flush and cap changes reset evaluation windows without disabling.
        SPThermalRuntimeHarness.flushForBackground()
        SPThermalRuntimeHarness.applyUserFpsCap(40)
        SPThermalRuntimeHarness.applyUserFpsCap(30)
        XCTAssertEqual(SPThermalRuntimeHarness.pacerDisabledFlag(), 0)
        XCTAssertEqual(SPThermalRuntimeHarness.capQueueHoldingFlag(), 1)
    }

    func testFullQueueAfterLoadingFramesDoesNotDisablePacer() {
        // As a world loads: a few slow frames, then ordinary ones. The slow ones stay in the 16-frame peak, so nothing is
        // held for a while and the queue is full, as it always is without holds. The app is told that a frame was shown a
        // little after its drawable came free, so all 3 count as in flight, with none leaked.
        let unheld = simulateGuard(mode: SP_CAP_QUEUE_OFF, frames: 240)
        for cpu in [100.0, 140.0, 200.0] {
            for told in [0.0, 1.5, 3.0, 6.0] {
                for len in [3, 6, 24] {
                    let r = simulateGuard(mode: SP_CAP_QUEUE_ON, burstStart: 30, burstLen: len, burstCpuMs: cpu,
                                          burstGpuMs: 2.0, shownCallbackMs: told, frames: 240)
                    XCTAssertFalse(r.disabled, "\(len) frames of \(cpu) ms, told \(told) ms late: reason \(r.reason.rawValue) at \(r.disabledAtFrame)")
                    XCTAssertEqual(r.postDisableFps, 30.0, accuracy: 0.1)
                    XCTAssertLessThan(r.postDisableMedianMs, unheld.postDisableMedianMs - 10.0, "holding goes on afterwards")
                }
            }
        }
    }

    func testLeakedTokenAndStuckInflightCountDisableForSession() {
        let leaked = simulateGuard(mode: SP_CAP_QUEUE_ON, leakAt: 20, frames: 200)
        XCTAssertTrue(leaked.disabled, "leaked unpresented drawable token must disable pacer for session")
        XCTAssertEqual(leaked.reason, SP_PACER_DISABLE_INFLIGHT_STUCK)
        XCTAssertEqual(SPThermalRuntimeHarness.capQueueHoldingFlag(), 0)
        XCTAssertEqual(leaked.postDisableSleeps, 0)
        XCTAssertEqual(leaked.postDisableFps, 30.0, accuracy: 0.1)

        // A full queue counts only after a held frame, SP_THERMAL_PACER_STUCK_INFLIGHT_LIMIT times in a row.
        var p = sp_thermal_pacer_state()
        sp_thermal_pacer_reset(&p, 0)
        let step = sp_thermal_cadence_step(30, 60)
        for i in 1...(4 * SP_THERMAL_PACER_STUCK_INFLIGHT_LIMIT) {
            XCTAssertEqual(sp_thermal_pacer_check_inflight(&p, 3, 3, 0.01, 5.0 + Double(i) * step, 5.0 + Double(i) * step - 0.01, step), 0)
        }
        XCTAssertEqual(p.stuck_inflight_frames, 0)
        for i in 1..<SP_THERMAL_PACER_STUCK_INFLIGHT_LIMIT {
            sp_thermal_pacer_on_hold(&p, 0.0)
            XCTAssertEqual(sp_thermal_pacer_check_inflight(&p, 3, 3, 0.01, 10.0 + Double(i) * step, 10.0 + Double(i) * step - 0.01, step), 0)
        }
        XCTAssertEqual(sp_thermal_pacer_check_inflight(&p, 3, 3, 0.01, 10.4, 10.39, step), 0, "not held: the count stays")
        sp_thermal_pacer_on_hold(&p, 0.0)
        XCTAssertEqual(sp_thermal_pacer_check_inflight(&p, 3, 3, 0.01, 10.5, 10.49, step), 1)
        XCTAssertEqual(p.disabled, 1)
        XCTAssertEqual(p.disable_reason, SP_PACER_DISABLE_INFLIGHT_STUCK)
    }

    func testAbModeLogsNotHeldAfterSessionDisable() throws {
        let layer = NSObject()
        SPThermalRuntimeHarness.reset(withDisplayHz: 60)
        SPThermalRuntimeHarness.setVirtualClockEnabled(true)
        SPThermalRuntimeHarness.setVirtualTimeSeconds(10.0)
        SPThermalRuntimeHarness.attachLayer(layer)
        SPThermalRuntimeHarness.applyUserFpsCap(30)
        SPThermalRuntimeHarness.setCapQueue(SP_CAP_QUEUE_AB)
        SPThermalRuntimeHarness.flushPresentQueue()

        let step = sp_thermal_cadence_step(30, 60)
        func runFrames(count: Int, startT: Double) -> String? {
            for i in 0..<count {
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

        // Window 1: not held -> flips AB to held.
        let w1 = try XCTUnwrap(runFrames(count: 5, startT: 10.0))
        XCTAssertTrue(w1.hasPrefix("cap latency: not held, "), "w1: \(w1)")
        XCTAssertEqual(SPThermalRuntimeHarness.capQueueHoldingFlag(), 1)

        // Leak a drawable during Window 2 (held) so the guard disables the pacer for the session.
        let leaked = SPTestThermalDrawable(label: "ab-leak", layer: layer)
        SPThermalRuntimeHarness.onNextDrawable(leaked, layer: layer, waitSeconds: 0.0)
        _ = try XCTUnwrap(runFrames(count: 45, startT: 11.0))
        XCTAssertEqual(SPThermalRuntimeHarness.pacerDisabledFlag(), 1)
        XCTAssertEqual(SPThermalRuntimeHarness.capQueueHoldingFlag(), 0)

        // Subsequent AB windows MUST stay not held (never flip back to held) with 0 sleeps.
        SPThermalRuntimeHarness.resetSleepStats()
        let w3 = try XCTUnwrap(runFrames(count: 5, startT: 14.0))
        XCTAssertTrue(w3.hasPrefix("cap latency: not held, "), "w3: \(w3)")
        XCTAssertTrue(w3.contains(", hold 0.0 ms"), "w3: \(w3)")
        XCTAssertEqual(SPThermalRuntimeHarness.capQueueHoldingFlag(), 0)
        let w4 = try XCTUnwrap(runFrames(count: 5, startT: 15.0))
        XCTAssertTrue(w4.hasPrefix("cap latency: not held, "), "w4: \(w4)")
        XCTAssertEqual(SPThermalRuntimeHarness.sleepCount(), 0)
        _ = leaked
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
            sp_thermal_pacer_on_presented(&p, shown, shown - 0.010, shown - 0.025, 0.0, step, 60, 0)
        }
        let normalHold = sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.001, 3.0 * step, 0, 3, step)
        XCTAssertGreaterThan(normalHold, 0.005)
        XCTAssertLessThanOrEqual(normalHold, step)

        // Late frame triggers immediate backoff (0 hold).
        sp_thermal_pacer_on_presented(&p, 3.0 * step + 0.050, 3.0 * step + 0.045, 3.0 * step + 0.010, 0.0, step, 60, 1)
        XCTAssertEqual(sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.051, 3.0 * step + 0.050, 0, 3, step), 0.0)

        // Missing presented callbacks -> 0 hold.
        sp_thermal_pacer_reset(&p, 0)
        for i in 1...3 {
            let shown = Double(i) * step
            sp_thermal_pacer_on_presented(&p, shown, shown - 0.010, shown - 0.025, 0.0, step, 60, 0)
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
            sp_thermal_pacer_on_presented(&p, shown, shown - 0.010, shown - 0.025, 0.0, step, 60, 0)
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

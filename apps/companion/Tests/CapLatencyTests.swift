import XCTest

/// Start-of-frame cap pacer (shims/appkit/spthermal_policy.c, shims/appkit/spthermal.m) and
/// input-sample-to-shown latency telemetry. Exercises both pure-C policy edge cases and the
/// production Objective-C runtime against a made-up CAMetalLayer drawable pool and display clock.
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
    /// (`SPThermalRuntimeHarness`) using the client's real call order: event pump -> CPU pre ->
    /// nextDrawable -> CPU post -> presentDrawable: + commit -> GPU -> vsync presentation.
    private func simulate(
        hz: Int,
        cap: Int,
        cpuMs: Double,
        gpuMs: Double,
        capQueueEnabled: Bool,
        jitterFrac: Double = 0.0,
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
        SPThermalRuntimeHarness.attachLayer(layer)
        SPThermalRuntimeHarness.applyUserFpsCap(Int32(cap))
        SPThermalRuntimeHarness.setCapQueueEnabled(capQueueEnabled)
        SPThermalRuntimeHarness.flushPresentQueue()

        let vsync = 1.0 / Double(hz)
        let poolSize = 3
        let total = warmup + frames

        struct QueuedFrame {
            let drawable: SPTestThermalDrawable
            let cb: SPTestThermalCommandBuffer
            let inputTime: Double
            let gpuEndTime: Double
            let minDuration: Double
        }

        var queued: [QueuedFrame] = []
        var onScreen = false
        var freeCount = poolSize
        var lastShown = 0.0
        var gpuFree = 10.0
        var shownTimes: [Double] = []
        var latenciesMs: [Double] = []
        var ndWaitsMs: [Double] = []
        var frameIndices: [ObjectIdentifier: Int] = [:]
        var shownByIndex = [Double](repeating: 0.0, count: total)
        var inputByIndex = [Double](repeating: 0.0, count: total)

        func advanceDisplay(until untilT: Double) {
            while !queued.isEmpty {
                let item = queued[0]
                let minTarget = lastShown > 0.0 ? (lastShown + item.minDuration) : 0.0
                let eligible = max(item.gpuEndTime, minTarget)
                var shown = nextVsync(eligible, period: vsync)
                if lastShown > 0.0 && shown <= lastShown + 1e-6 {
                    shown = nextVsync(lastShown + vsync, period: vsync)
                }
                if shown > untilT + 1e-9 { break }
                queued.removeFirst()
                lastShown = shown
                if onScreen { freeCount += 1 }
                onScreen = true
                item.cb.status = MTLCommandBufferStatus.completed.rawValue
                item.cb.gpuEndTime = item.gpuEndTime
                item.drawable.completePresented(atTime: shown)
                SPThermalRuntimeHarness.flushPresentQueue()
                if let idx = frameIndices[ObjectIdentifier(item.drawable)] {
                    shownByIndex[idx] = shown
                }
            }
        }

        var rng: UInt32 = 0x12345678
        let minDurForCap = cap > 0 ? sp_thermal_present_duration(Int32(cap), Int32(hz)) : 0.0

        for i in 0..<total {
            rng = rng &* 1664525 &+ 1013904223
            let u1 = (Double(rng >> 8) / Double(1 << 24)) * 2.0 - 1.0
            rng = rng &* 1664525 &+ 1013904223
            let u2 = (Double(rng >> 8) / Double(1 << 24)) * 2.0 - 1.0

            var frameCpu = (cpuMs * (1.0 + u1 * jitterFrac)) / 1000.0
            var frameGpu = (gpuMs * (1.0 + u2 * jitterFrac)) / 1000.0
            if spikeAt >= 0 && i == warmup + spikeAt {
                frameCpu += spikeCpuMs / 1000.0
                frameGpu += spikeGpuMs / 1000.0
            }

            if i == warmup {
                SPThermalRuntimeHarness.resetSleepStats()
                _ = SPThermalRuntimeHarness.takeLatencyLine()
            }

            // 1. Start-of-frame event pump (may hold before sampling input)
            advanceDisplay(until: SPThermalRuntimeHarness.nowSeconds())
            SPThermalRuntimeHarness.paceFrameStart()
            advanceDisplay(until: SPThermalRuntimeHarness.nowSeconds())
            let inputT = SPThermalRuntimeHarness.nowSeconds()
            inputByIndex[i] = inputT

            // 2. CPU pre-nextDrawable work
            SPThermalRuntimeHarness.advanceVirtualTimeSeconds(frameCpu * (1.0 - postNdFrac))
            advanceDisplay(until: SPThermalRuntimeHarness.nowSeconds())

            // 3. nextDrawable (blocks if all N drawables are busy)
            let ndStart = SPThermalRuntimeHarness.nowSeconds()
            while freeCount <= 0 && !queued.isEmpty {
                let head = queued[0]
                let minTarget = lastShown > 0.0 ? (lastShown + head.minDuration) : 0.0
                let eligible = max(head.gpuEndTime, minTarget)
                var shown = nextVsync(eligible, period: vsync)
                if lastShown > 0.0 && shown <= lastShown + 1e-6 {
                    shown = nextVsync(lastShown + vsync, period: vsync)
                }
                if shown > SPThermalRuntimeHarness.nowSeconds() {
                    SPThermalRuntimeHarness.setVirtualTimeSeconds(shown)
                }
                advanceDisplay(until: SPThermalRuntimeHarness.nowSeconds())
            }
            let ndBlocked = SPThermalRuntimeHarness.nowSeconds() - ndStart
            if ndBlocked > 0.0 {
                SPThermalRuntimeHarness.addDrawableWaitSeconds(ndBlocked)
            }
            freeCount -= 1

            // 4. CPU post-nextDrawable work
            SPThermalRuntimeHarness.advanceVirtualTimeSeconds(frameCpu * postNdFrac)
            advanceDisplay(until: SPThermalRuntimeHarness.nowSeconds())

            // 5. presentDrawable: + commit through real spthermal.m
            let drawable = SPTestThermalDrawable(label: "f\(i)", layer: layer)
            var appliedMinDur = 0.0
            drawable.onPresent = { _, selector, _ in
                if selector == "presentAfterMinimumDuration:" {
                    appliedMinDur = minDurForCap
                }
            }
            let cb = SPTestThermalCommandBuffer()
            let intercepted = SPThermalRuntimeHarness.interceptPresent(
                cb, drawable: drawable, mode: SP_THERMAL_PRESENT_RELATIVE,
                explicitDuration: false, value: 0.0
            )
            if intercepted {
                cb.fireScheduled()
                SPThermalRuntimeHarness.flushPresentQueue()
            } else {
                appliedMinDur = 0.0
            }

            let commitT = SPThermalRuntimeHarness.nowSeconds()
            let gpuStart = max(commitT, gpuFree)
            let gpuEnd = gpuStart + frameGpu
            gpuFree = gpuEnd
            frameIndices[ObjectIdentifier(drawable)] = i
            queued.append(QueuedFrame(
                drawable: drawable, cb: cb, inputTime: inputT,
                gpuEndTime: gpuEnd, minDuration: appliedMinDur
            ))

            if i >= warmup {
                ndWaitsMs.append(ndBlocked * 1000.0)
            }
        }

        let sleeps = SPThermalRuntimeHarness.sleepCount()
        advanceDisplay(until: 1e9)
        let latLine = SPThermalRuntimeHarness.takeLatencyLine()

        var gapsOver34 = 0
        for i in warmup..<total {
            shownTimes.append(shownByIndex[i])
            latenciesMs.append((shownByIndex[i] - inputByIndex[i]) * 1000.0)
            if i > warmup && (shownByIndex[i] - shownByIndex[i - 1]) * 1000.0 > 34.0 {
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

    // MARK: - Uncapped fast path & SP_CAP_QUEUE=0 off switch

    func testUncappedDefaultIsExactNoOp() {
        let r = simulate(hz: 60, cap: 0, cpuMs: 7, gpuMs: 15, capQueueEnabled: true, frames: 60, warmup: 10)
        XCTAssertEqual(SPThermalRuntimeHarness.capPacingActiveFlag(), 0)
        XCTAssertEqual(SPThermalRuntimeHarness.interceptActiveFlag(), 0)
        XCTAssertEqual(r.sleepCount, 0, "uncapped path must never hold or sleep")
        XCTAssertNil(r.latencyLine, "uncapped path must not emit cap latency line")
        XCTAssertEqual(r.fps, 60.0, accuracy: 0.2)
    }

    func testEnvOffSwitchDisablesHoldsWhileKeepingTelemetry() {
        let off = simulate(hz: 60, cap: 30, cpuMs: 7, gpuMs: 17, capQueueEnabled: false)
        XCTAssertEqual(off.sleepCount, 0, "SP_CAP_QUEUE=0 must never hold")
        XCTAssertEqual(off.fps, 30.0, accuracy: 0.1)
        XCTAssertGreaterThan(off.medianMs, 90.0, "baseline 3-drawable cap30 queues ~3 capped frames")
        let line = try? XCTUnwrap(off.latencyLine)
        XCTAssertTrue(line?.hasPrefix("cap latency: median ") == true, "got: \(line ?? "nil")")
    }

    func testParseCapQueueEnv() {
        XCTAssertEqual(sp_thermal_parse_cap_queue_env(nil), 1)
        XCTAssertEqual(sp_thermal_parse_cap_queue_env(""), 1)
        XCTAssertEqual(sp_thermal_parse_cap_queue_env("1"), 1)
        XCTAssertEqual(sp_thermal_parse_cap_queue_env("true"), 1)
        XCTAssertEqual(sp_thermal_parse_cap_queue_env("bogus"), 1)
        for off in ["0", "false", "FALSE", "off", "no"] {
            XCTAssertEqual(sp_thermal_parse_cap_queue_env(off), 0, "expected 0 for \(off)")
        }
    }

    // MARK: - End-to-end latency win without losing frames

    func testCap30SteadyAndJitterCutLatencyWithoutLosingFrames() {
        // Duo typical (7 ms CPU, 17 ms GPU): ~99 ms -> ~28.5 ms at 30.0 fps
        let baseDuo = simulate(hz: 60, cap: 30, cpuMs: 7, gpuMs: 17, capQueueEnabled: false)
        let optDuo = simulate(hz: 60, cap: 30, cpuMs: 7, gpuMs: 17, capQueueEnabled: true)
        XCTAssertEqual(optDuo.fps, 30.0, accuracy: 0.1)
        XCTAssertEqual(optDuo.gapsOver34, 0)
        XCTAssertLessThan(optDuo.medianMs, baseDuo.medianMs - 55.0)
        XCTAssertLessThan(optDuo.p95Ms, 35.0)
        XCTAssertLessThan(optDuo.avgNextDrawableMs, 1.0)
        XCTAssertNotNil(optDuo.latencyLine)

        // Heavy steady (12 ms CPU, 28 ms GPU) + early nextDrawable: holds 30.0 fps with 0 gaps
        let earlyHeavy = simulate(hz: 60, cap: 30, cpuMs: 12, gpuMs: 28, capQueueEnabled: true, postNdFrac: 1.0)
        XCTAssertEqual(earlyHeavy.fps, 30.0, accuracy: 0.1)
        XCTAssertEqual(earlyHeavy.gapsOver34, 0)
        XCTAssertLessThan(earlyHeavy.medianMs, 50.0)

        // Heavy jitter (10 ms CPU, 25 ms GPU, +/-25%): holds 30.0 fps with 0 gaps
        let heavyJit = simulate(hz: 60, cap: 30, cpuMs: 10, gpuMs: 25, capQueueEnabled: true, jitterFrac: 0.25)
        XCTAssertEqual(heavyJit.fps, 30.0, accuracy: 0.1)
        XCTAssertEqual(heavyJit.gapsOver34, 0)
        XCTAssertLessThan(heavyJit.medianMs, 52.0)

        // Overloaded GPU (12 ms CPU, 35 ms GPU): never drops FPS below baseline
        let baseOver = simulate(hz: 60, cap: 30, cpuMs: 12, gpuMs: 35, capQueueEnabled: false)
        let optOver = simulate(hz: 60, cap: 30, cpuMs: 12, gpuMs: 35, capQueueEnabled: true)
        XCTAssertEqual(optOver.fps, baseOver.fps, accuracy: 0.15)
    }

    func testCap40On120HzCutsLatencyAtFull40Fps() {
        let base = simulate(hz: 120, cap: 40, cpuMs: 7, gpuMs: 17, capQueueEnabled: false)
        let opt = simulate(hz: 120, cap: 40, cpuMs: 7, gpuMs: 17, capQueueEnabled: true)
        XCTAssertEqual(opt.fps, 40.0, accuracy: 0.1)
        XCTAssertEqual(opt.gapsOver34, 0)
        XCTAssertLessThan(opt.medianMs, base.medianMs - 35.0)
        XCTAssertLessThan(opt.p95Ms, 35.0)
    }

    func testSingle80msSpikeRecoversCleanly() {
        let opt = simulate(hz: 60, cap: 30, cpuMs: 7, gpuMs: 17, capQueueEnabled: true,
                           jitterFrac: 0.10, spikeAt: 90, spikeCpuMs: 80.0)
        XCTAssertEqual(opt.gapsOver34, 1, "only the 80 ms spike itself should exceed 34 ms")
        XCTAssertLessThan(opt.medianMs, 35.0)
    }

    // MARK: - Guardrails: loading, background, thread, once-per-frame, late backoff, fallbacks

    func testGuardsLoadingBackgroundNonMainThreadAndOncePerFrame() {
        let layer = NSObject()
        SPThermalRuntimeHarness.reset(withDisplayHz: 60)
        SPThermalRuntimeHarness.setVirtualClockEnabled(true)
        SPThermalRuntimeHarness.setVirtualTimeSeconds(1.0)
        SPThermalRuntimeHarness.attachLayer(layer)
        SPThermalRuntimeHarness.applyUserFpsCap(30)
        SPThermalRuntimeHarness.flushPresentQueue()

        // Warm up 4 valid presented frames so the pacer has a non-zero hold ready.
        let step = sp_thermal_cadence_step(30, 60)
        for i in 0..<4 {
            let t0 = 1.0 + Double(i) * step
            SPThermalRuntimeHarness.setVirtualTimeSeconds(t0)
            SPThermalRuntimeHarness.paceFrameStart()
            SPThermalRuntimeHarness.setVirtualTimeSeconds(t0 + 0.005)
            let d = SPTestThermalDrawable(label: "w\(i)", layer: layer)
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

        // Now right after the 4th present, a new frame would normally hold.
        SPThermalRuntimeHarness.resetSleepStats()
        let nextBase = 1.0 + 4.0 * step + 0.001
        SPThermalRuntimeHarness.setVirtualTimeSeconds(nextBase)

        // 1. Loading screen up -> must not hold.
        SPThermalRuntimeHarness.setLoadingPresented(false)
        SPThermalRuntimeHarness.paceFrameStart()
        XCTAssertEqual(SPThermalRuntimeHarness.sleepCount(), 0)
        SPThermalRuntimeHarness.setLoadingPresented(true)

        // 2. Background / GPU paused -> must not hold.
        SPThermalRuntimeHarness.setGpuPaused(true)
        SPThermalRuntimeHarness.paceFrameStart()
        XCTAssertEqual(SPThermalRuntimeHarness.sleepCount(), 0)
        SPThermalRuntimeHarness.setGpuPaused(false)

        // 3. Non-main thread -> must not hold.
        let bgDone = expectation(description: "bg thread")
        DispatchQueue.global().async {
            SPThermalRuntimeHarness.paceFrameStart()
            bgDone.fulfill()
        }
        wait(for: [bgDone], timeout: 2.0)
        XCTAssertEqual(SPThermalRuntimeHarness.sleepCount(), 0)

        // 4. Main thread, foreground, loaded -> holds ONCE even if nextEventMatchingMask: is called 5 times.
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

        // Warm up 3 clean frames (15 ms work each -> 19.5 ms need -> ~13.8 ms hold).
        for i in 1...3 {
            let shown = Double(i) * step
            sp_thermal_pacer_on_presented(&p, shown, shown - 0.010, shown - 0.025, 0.0, step, 60)
        }
        let normalHold = sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.001, 3.0 * step, 0, step)
        XCTAssertGreaterThan(normalHold, 0.005)
        XCTAssertLessThanOrEqual(normalHold, step)

        // Late frame (gap 50 ms > 33.3 + 8.3 ms) triggers immediate backoff (0 hold).
        sp_thermal_pacer_on_presented(&p, 3.0 * step + 0.050, 3.0 * step + 0.045, 3.0 * step + 0.010, 0.0, step, 60)
        XCTAssertEqual(sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.051, 3.0 * step + 0.050, 0, step), 0.0)

        // Missing presented callbacks (> 6 frames without on_presented) -> falls back to 0 hold.
        sp_thermal_pacer_reset(&p, 0)
        for i in 1...3 {
            let shown = Double(i) * step
            sp_thermal_pacer_on_presented(&p, shown, shown - 0.010, shown - 0.025, 0.0, step, 60)
        }
        for _ in 0..<7 {
            _ = sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.001, 3.0 * step, 0, step)
        }
        XCTAssertEqual(sp_thermal_pacer_hold_duration(&p, 3.0 * step + 0.001, 3.0 * step, 0, step), 0.0)

        // Repeated drawable starvation latches disabled even across resets with keep_disabled=1.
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
        XCTAssertEqual(sp_thermal_pacer_hold_duration(&p, 4.0 * step + 0.001, 4.0 * step, 0, step), 0.0)
    }

    func testLatencyStatsMedianP95AndFiltering() {
        var s = sp_thermal_latency_stats()
        // Invalid values ignored.
        sp_thermal_latency_record(&s, -5.0)
        sp_thermal_latency_record(&s, 0.0)
        sp_thermal_latency_record(&s, 5000.0)
        sp_thermal_latency_record(&s, .nan)
        var med = -1.0, p95 = -1.0
        XCTAssertEqual(sp_thermal_latency_take(&s, &med, &p95), 0)

        // 1..100 ms -> median 50.5, p95 95.05.
        for v in 1...100 {
            sp_thermal_latency_record(&s, Double(v))
        }
        XCTAssertEqual(sp_thermal_latency_take(&s, &med, &p95), 100)
        XCTAssertEqual(med, 50.5, accuracy: 0.05)
        XCTAssertEqual(p95, 95.05, accuracy: 0.1)
        // Take resets the window.
        XCTAssertEqual(sp_thermal_latency_take(&s, &med, &p95), 0)
    }
}

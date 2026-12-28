import XCTest

/// Deterministic runtime tests for production `shims/appkit/spgpu.m` (background Metal GPU gate,
/// in-flight command-buffer drainer, already-enqueued drain safety, main-thread non-blocking
/// guarantee, multi-threaded worker parking/resume, and the GPU stats' looks at whole frames).
final class GpuBackgroundTests: XCTestCase {
    override func setUp() {
        super.setUp()
        SPGpuBackgroundHarness.installHooks()
        SPGpuBackgroundHarness.reset(withDrainEnqueueMs:50, drainCommitMs: 200, waitCompletedMs: 500)
    }

    override func tearDown() {
        SPGpuBackgroundHarness.enterForeground()
        SPGpuBackgroundHarness.reset(withDrainEnqueueMs:50, drainCommitMs: 200, waitCompletedMs: 500)
        super.tearDown()
    }

    /// Already-committed command buffers must finish via `waitUntilCompleted` BEFORE
    /// `enterBackground` returns, while already-completed buffers are skipped cleanly.
    func testEnterBackgroundDrainsInFlightBuffersBeforeReturning() {
        let doneCB = SPTestGpuCommandBuffer(label: "already-done")
        doneCB.commit()
        doneCB.finishGpuExecution()

        let inFlight = SPTestGpuCommandBuffer(label: "in-flight")
        inFlight.blockWaitUntilCompleted = true
        inFlight.commit()
        XCTAssertEqual(inFlight.origCommitCalls, 1)

        let bgDone = expectation(description: "enterBackground finishes once GPU completes")
        DispatchQueue.global(qos: .userInitiated).async {
            SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(true)
            SPGpuBackgroundHarness.enterBackground()
            bgDone.fulfill()
        }

        // Wait briefly to confirm enterBackground is waiting on inFlight rather than returning early.
        Thread.sleep(forTimeInterval: 0.04)
        XCTAssertTrue(SPGpuBackgroundHarness.isPaused())
        XCTAssertEqual(doneCB.waitCalls, 0)
        XCTAssertEqual(inFlight.waitCalls, 1)

        inFlight.finishGpuExecution()
        wait(for: [bgDone], timeout: 2.0)
        XCTAssertTrue(SPGpuBackgroundHarness.isPaused())
    }

    /// Worker-thread `commit`, `enqueue`, and `nextDrawable` must park cleanly while backgrounded
    /// (zero submissions to the underlying Metal driver) and resume seamlessly on `enterForeground`.
    func testWorkerGpuCallsParkWhileBackgroundedAndResumeInForeground() {
        SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(true)
        SPGpuBackgroundHarness.enterBackground()
        XCTAssertTrue(SPGpuBackgroundHarness.isPaused())

        let cbCommit = SPTestGpuCommandBuffer(label: "worker-commit")
        let cbEnqueue = SPTestGpuCommandBuffer(label: "worker-enqueue")
        let layer = SPTestGpuLayer()

        let commitResumed = expectation(description: "worker commit resumed")
        let enqueueResumed = expectation(description: "worker enqueue resumed")
        let drawableResumed = expectation(description: "worker nextDrawable resumed")

        DispatchQueue.global().async {
            SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(false)
            cbCommit.commit()
            commitResumed.fulfill()
        }
        DispatchQueue.global().async {
            SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(false)
            cbEnqueue.enqueue()
            enqueueResumed.fulfill()
        }
        DispatchQueue.global().async {
            SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(false)
            let drawable = layer.nextDrawable()
            XCTAssertNotNil(drawable)
            drawableResumed.fulfill()
        }

        Thread.sleep(forTimeInterval: 0.05)
        // Zero underlying GPU calls while backgrounded!
        XCTAssertEqual(cbCommit.origCommitCalls, 0)
        XCTAssertEqual(cbEnqueue.origEnqueueCalls, 0)
        XCTAssertEqual(layer.origNextDrawableCalls, 0)
        XCTAssertEqual(SPGpuBackgroundHarness.parkedWorkerCount(), 3)

        SPGpuBackgroundHarness.enterForeground()
        XCTAssertFalse(SPGpuBackgroundHarness.isPaused())

        wait(for: [commitResumed, enqueueResumed, drawableResumed], timeout: 2.0)
        XCTAssertEqual(cbCommit.origCommitCalls, 1)
        XCTAssertEqual(cbEnqueue.origEnqueueCalls, 1)
        XCTAssertEqual(layer.origNextDrawableCalls, 1)
    }

    /// A command buffer that was explicitly `enqueue`d before `enterBackground` is allowed to
    /// `commit` during DRAINING so serial queues never stall behind an uncommitted enqueued CB.
    func testAlreadyEnqueuedBufferCommitsDuringDraining() {
        SPGpuBackgroundHarness.reset(withDrainEnqueueMs:250, drainCommitMs: 200, waitCompletedMs: 500)

        let cb1 = SPTestGpuCommandBuffer(label: "pre-enqueued")
        cb1.enqueue()
        XCTAssertEqual(cb1.status, .enqueued)

        let bgDone = expectation(description: "background completes after enqueued buffer commits")
        DispatchQueue.global(qos: .userInitiated).async {
            SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(true)
            SPGpuBackgroundHarness.enterBackground()
            bgDone.fulfill()
        }

        // Wait a beat so enterBackground enters DRAINING waiting on sp_gpu_enqueued_open > 0.
        Thread.sleep(forTimeInterval: 0.03)
        XCTAssertTrue(SPGpuBackgroundHarness.isPaused())

        // Worker commits cb1 while DRAINING: must succeed immediately and be drained!
        let committed = expectation(description: "pre-enqueued buffer committed during DRAINING")
        DispatchQueue.global().async {
            SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(false)
            cb1.commit()
            committed.fulfill()
        }

        wait(for: [committed, bgDone], timeout: 2.0)
        XCTAssertEqual(cb1.origCommitCalls, 1)
        XCTAssertEqual(cb1.waitCalls, 1)
    }

    /// Main-thread GPU calls while paused must never block UIKit's thread (and must never reach
    /// IOGPU in the background).
    func testMainThreadCallsWhilePausedNeverBlockOrSubmit() {
        SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(true)
        SPGpuBackgroundHarness.enterBackground()

        let cb = SPTestGpuCommandBuffer(label: "main-thread")
        let layer = SPTestGpuLayer()
        cb.enqueue()
        cb.commit()
        let d = layer.nextDrawable()

        XCTAssertNil(d)
        XCTAssertEqual(cb.origEnqueueCalls, 0)
        XCTAssertEqual(cb.origCommitCalls, 0)
        XCTAssertEqual(layer.origNextDrawableCalls, 0)
        XCTAssertEqual(SPGpuBackgroundHarness.droppedMainCount(), 3)
    }

    /// A wedged GPU buffer cannot hang `sceneDidEnterBackground:` past the bounded wait deadline.
    func testWedgedInFlightBufferRespectsDrainTimeout() {
        SPGpuBackgroundHarness.reset(withDrainEnqueueMs:20, drainCommitMs: 50, waitCompletedMs: 80)

        let stuck = SPTestGpuCommandBuffer(label: "stuck")
        stuck.blockWaitUntilCompleted = true
        stuck.commit()

        let start = CFAbsoluteTimeGetCurrent()
        SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(true)
        SPGpuBackgroundHarness.enterBackground()
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertGreaterThanOrEqual(elapsed, 0.06)
        XCTAssertLessThan(elapsed, 1.0)
        XCTAssertTrue(SPGpuBackgroundHarness.isPaused())

        // Release the background drain thread so teardown stays clean.
        stuck.finishGpuExecution()
    }

    /// Repeated background/foreground transitions under 8 concurrent worker threads never submit
    /// a command buffer while paused and cleanly resume every worker.
    func testConcurrentWorkersAcrossRepeatedBackgroundCycles() {
        SPGpuBackgroundHarness.reset(withDrainEnqueueMs:30, drainCommitMs: 100, waitCompletedMs: 250)

        let running = Locked(true)
        let violations = Locked(0)
        let pausedWindow = Locked(false)
        let group = DispatchGroup()

        for worker in 0..<8 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(false)
                var i = 0
                while running.value {
                    let cb = SPTestGpuCommandBuffer(label: "w\(worker)-\(i)")
                    cb.onOrigCommit = { _ in
                        if pausedWindow.value {
                            violations.withLock { $0 += 1 }
                        }
                    }
                    cb.commit()
                    i += 1
                    if i % 10 == 0 { Thread.sleep(forTimeInterval: 0.001) }
                }
            }
        }

        SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(true)
        for _ in 0..<6 {
            Thread.sleep(forTimeInterval: 0.015)
            SPGpuBackgroundHarness.enterBackground()
            pausedWindow.withLock { $0 = true }
            Thread.sleep(forTimeInterval: 0.02)
            pausedWindow.withLock { $0 = false }
            SPGpuBackgroundHarness.enterForeground()
        }

        running.withLock { $0 = false }
        XCTAssertEqual(group.wait(timeout: .now() + 5.0), .success)
        XCTAssertEqual(violations.value, 0, "Zero command buffers may reach Metal while paused")
        XCTAssertGreaterThan(SPGpuBackgroundHarness.recordedCommitCount(), 0)
    }

    /// The commit hook counts every commit, times whole frames in a look, and adds no completion handler, so a
    /// frame costs no callback.
    func testStatsTimeWholeFramesWithoutHandlers() {
        SPGpuBackgroundHarness.startLook()
        for frame in 0..<12 {
            // 5 ms and 5 ms side by side, of a 10 ms frame.
            for present in [false, true] {
                let cb = SPTestGpuCommandBuffer(label: "look-\(frame)")
                cb.gpuStart = 1 + Double(frame) * 0.010
                cb.gpuDuration = 0.005
                if present { SPGpuBackgroundHarness.present(with: cb) }
                cb.commit()
                XCTAssertEqual(cb.completedHandlerCount, 0)
                cb.finishGpuExecution()
            }
        }
        XCTAssertEqual(SPGpuBackgroundHarness.recordedCommitCount(), 24)
        XCTAssertEqual(SPGpuBackgroundHarness.gpuBusyShareOfLook(), 0.5, accuracy: 1e-6)
        XCTAssertEqual(SPGpuBackgroundHarness.gpuBusyShareOfLook(), -1, "a look is taken once")
    }

    /// Ring wrap while a command buffer is inside orig(commit) must never lose track of a still-live
    /// buffer during subsequent background drain.
    func testPreCommitRingWrapNeverDropsLiveBuffer() {
        SPGpuBackgroundHarness.reset(withDrainEnqueueMs: 20, drainCommitMs: 100, waitCompletedMs: 500)

        let slowEntered = DispatchSemaphore(value: 0)
        let allowSlowFinish = DispatchSemaphore(value: 0)
        let slowDone = DispatchSemaphore(value: 0)
        let slow = SPTestGpuCommandBuffer(label: "slow-live")
        slow.blockWaitUntilCompleted = true
        slow.onOrigCommit = { _ in
            slowEntered.signal()
            allowSlowFinish.wait()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(false)
            slow.commit()
            slowDone.signal()
        }

        XCTAssertEqual(slowEntered.wait(timeout: .now() + 2.0), .success)
        // Wrap the entire 64-slot ring twice while `slow` is still inside orig(commit).
        SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(false)
        for i in 0..<140 {
            let filler = SPTestGpuCommandBuffer(label: "fill-\(i)")
            filler.commit()
            filler.finishGpuExecution()
        }
        allowSlowFinish.signal()
        XCTAssertEqual(slowDone.wait(timeout: .now() + 2.0), .success)

        // Background drain must still find and wait on `slow`.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.03) {
            slow.finishGpuExecution()
        }
        SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(true)
        SPGpuBackgroundHarness.enterBackground()
        XCTAssertEqual(slow.waitCalls, 1, "Live buffer must still be drained after concurrent ring wraps")
        SPGpuBackgroundHarness.enterForeground()
    }

    /// releaseCompleted drops completed command buffers (for early resign-active / memory-warning relief)
    /// while preserving in-flight buffers for background drain.
    func testReleaseCompletedFreesFinishedBuffersWhileKeepingInFlight() {
        SPGpuBackgroundHarness.reset(withDrainEnqueueMs: 20, drainCommitMs: 50, waitCompletedMs: 500)

        weak var weakDone: SPTestGpuCommandBuffer?
        let live = SPTestGpuCommandBuffer(label: "still-live")
        live.blockWaitUntilCompleted = true

        autoreleasepool {
            let done = SPTestGpuCommandBuffer(label: "finished")
            weakDone = done
            done.commit()
            done.finishGpuExecution()
            live.commit()
        }

        let freed = SPGpuBackgroundHarness.releaseCompleted()
        XCTAssertEqual(freed, 1)
        XCTAssertNil(weakDone, "Completed command buffer should be deallocated after releaseCompleted")

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) {
            live.finishGpuExecution()
        }
        SPGpuBackgroundHarness.setSimulateMainThreadForCurrentThread(true)
        SPGpuBackgroundHarness.enterBackground()
        XCTAssertEqual(live.waitCalls, 1, "In-flight buffer must remain tracked after releaseCompleted")
        SPGpuBackgroundHarness.enterForeground()
    }
}

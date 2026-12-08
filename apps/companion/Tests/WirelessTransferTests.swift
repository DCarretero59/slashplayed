import XCTest

/// Wireless transfer resilience: structured drop events across file listings, installs, and copies
/// (Device.retryingDrops and nested Device.retrying), end-to-end production replan/resume without
/// re-copying finished files (GameFiles.plan + GameFiles.Transfer), same-path source replacement
/// detection, accurate progress/rate/finalization reporting, and cancellation boundary handling.
final class WirelessTransferTests: XCTestCase {
    private let ipad = Device(name: "iPad", udid: "ipad-test", kind: .iPad)

    private let listingDrop = CommandFailed(
        command: "xcrun devicectl device info files",
        result: CommandResult(status: 1, stdout: Data(), stderr: """
            ERROR: The operation couldn’t be completed. (CoreDevice.ActionError error 3.)
                   NSDebugDescription = This operation could not be performed due to an error in StreamingAction: The system failed to get a list of files on the remote device.
            """))

    private let copyDrop = CommandFailed(
        command: "xcrun devicectl device copy",
        result: CommandResult(status: 1, stdout: Data(), stderr: """
            ERROR: An unknown error occurred. (com.apple.dt.CoreDeviceError error -1 (0xFFFFFFFF))
            ----------------------------------------
            The connection to the remote device was interrupted. (com.apple.dt.remoteservices.error error -1 (0xFFFFFFFF))
            """))

    // MARK: - Device.retryingDrops event lifecycle, nested retrying, & cancellation

    /// A transient drop reports .retrying then .recovered with one shared operationID, invokes onAttempt
    /// in order, logs once per retry, and formats concise retryDetail text.
    func testRetryingDropsEmitsRetryingAndRecoveredEvents() async throws {
        let events = Locked<[Device.DropEvent]>([])
        let attempts = Locked<[Int]>([])
        var logs: [String] = []
        var calls = 0

        let value = try await ipad.retryingDrops(
            during: "a file listing",
            wait: .zero,
            log: { logs.append($0) },
            onDrop: { event in events.withLock { $0.append(event) } },
            onAttempt: { n in attempts.withLock { $0.append(n) } }
        ) {
            calls += 1
            if calls == 1 { throw listingDrop }
            return "listed"
        }

        XCTAssertEqual(value, "listed")
        XCTAssertEqual(attempts.value, [1, 2])
        XCTAssertEqual(logs.count, 1)
        XCTAssertTrue(logs[0].contains("the connection to the iPad dropped during a file listing; trying again (2 of 4)"), logs[0])
        XCTAssertEqual(events.value.count, 2)
        XCTAssertEqual(events.value[0].operationID, events.value[1].operationID)
        XCTAssertEqual(events.value[0].phase, .retrying(nextAttempt: 2))
        XCTAssertEqual(events.value[1].phase, .recovered(attempt: 2))
        XCTAssertEqual(events.value[0].retryDetail,
                       "The connection to the iPad dropped during a file listing; trying again (2 of 4).")
        XCTAssertNil(events.value[1].retryDetail)

        // Redundant "to the <noun>" and "from the <noun>" in copy operations are condensed for on-screen step detail.
        let copyEvent = Device.DropEvent(udid: ipad.udid, noun: "iPad", kind: .iPad, operation: "a copy to the iPad",
                                         attempt: 1, maxAttempts: 4, phase: .retrying(nextAttempt: 2))
        XCTAssertEqual(copyEvent.retryDetail, "The connection to the iPad dropped during a copy; trying again (2 of 4).")
        let fetchEvent = Device.DropEvent(udid: ipad.udid, noun: "iPad", kind: .iPad, operation: "a copy from the iPad",
                                          attempt: 1, maxAttempts: 4, phase: .retrying(nextAttempt: 2))
        XCTAssertEqual(fetchEvent.retryDetail, "The connection to the iPad dropped during a copy; trying again (2 of 4).")
    }

    /// Exhausting every attempt emits .retrying then .exhausted with one operationID, and tailors the
    /// Signing.Problem wording for wireless ("connect it with a USB cable") vs wired ("check the USB cable").
    func testRetryingDropsEmitsExhaustedAndTailorsUSBWording() async {
        let events = Locked<[Device.DropEvent]>([])
        var logs: [String] = []

        do {
            _ = try await ipad.retryingDrops(
                during: "the install",
                attempts: 3,
                wait: .zero,
                log: { logs.append($0) },
                onDrop: { event in events.withLock { $0.append(event) } },
                isOnUSB: { false }
            ) {
                throw copyDrop
            }
            XCTFail("expected Signing.Problem")
        } catch let p as Signing.Problem {
            XCTAssertEqual(p.title, "Lost the connection to the iPad")
            XCTAssertTrue(p.message.contains("during the install"), p.message)
            XCTAssertTrue(p.message.contains("or connect it with a USB cable"), p.message)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(logs.count, 2)
        XCTAssertEqual(Set(events.value.map(\.operationID)).count, 1)
        XCTAssertEqual(events.value.map(\.phase), [.retrying(nextAttempt: 2), .retrying(nextAttempt: 3), .exhausted])
        XCTAssertTrue(events.value.last?.isExhausted == true)

        // Already on USB: tell the user to check the cable, not to connect one.
        do {
            _ = try await ipad.retryingDrops(during: "a copy", attempts: 2, wait: .zero,
                                             log: { _ in }, onDrop: { _ in }, isOnUSB: { true }) {
                throw copyDrop
            }
            XCTFail("expected Signing.Problem")
        } catch let p as Signing.Problem {
            XCTAssertTrue(p.message.contains("check the USB cable"), p.message)
            XCTAssertFalse(p.message.contains("or connect it with a USB cable"), p.message)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    /// A transient drop on attempt 1 followed by a fatal non-drop error on attempt 2 emits .retrying then
    /// .aborted (clearing the active retry) and rethrows the fatal error immediately.
    func testDropFollowedByFatalErrorEmitsAbortedAndRethrowsFatal() async {
        let events = Locked<[Device.DropEvent]>([])
        var tries = 0
        do {
            _ = try await ipad.retryingDrops(
                during: "a file listing",
                attempts: 4,
                wait: .zero,
                log: { _ in },
                onDrop: { e in events.withLock { $0.append(e) } }
            ) {
                tries += 1
                if tries == 1 { throw listingDrop }
                throw Device.AppMissing(noun: "iPad")
            }
            XCTFail("expected AppMissing")
        } catch is Device.AppMissing {
            // Expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertEqual(tries, 2)
        XCTAssertEqual(events.value.map(\.phase), [.retrying(nextAttempt: 2), .aborted])
        XCTAssertEqual(events.value[0].operationID, events.value[1].operationID)
    }

    /// Fatal errors and CancellationError are never retried in either Device.retryingDrops or the nested
    /// Device.retrying path used by Device.copy and Device.files (even when stderr also contains drop
    /// text), never emit drop events, and never get replaced with connectionDroppedProblem. Meanwhile,
    /// generic CoreDeviceError 7000 copy errors (without ContainerLookupErrorDomain) still retry.
    func testNestedRetryingAndRetryingDropsDoNotRetryFatalErrorsOrCancellation() async {
        let fatalErrors: [Error] = [
            Device.AppMissing(noun: "iPad"),
            Signing.Problem(title: "Developer Mode is off", message: "Turn it on."),
            CommandFailed(command: "xcrun devicectl", result: CommandResult(
                status: 1, stdout: Data(),
                stderr: "ERROR: The operation failed because the device was still locked. (com.apple.dt.CoreDeviceError error 10003)")),
            CommandFailed(command: "xcrun devicectl", result: CommandResult(
                status: 1, stdout: Data(),
                stderr: "ERROR: Not able to fulfill the requested usage assertion requirements. (com.apple.dt.CoreDeviceError error 4016)")),
            // Mixed stderr: fatal locked/unreachable takes precedence over drop text in both layers.
            CommandFailed(command: "xcrun devicectl", result: CommandResult(
                status: 1, stdout: Data(),
                stderr: "ERROR: The operation failed because the device was still locked. (com.apple.dt.CoreDeviceError error 10003)\nConnection interrupted")),
            CommandFailed(command: "xcrun devicectl", result: CommandResult(
                status: 1, stdout: Data(),
                stderr: "ERROR: Not able to fulfill the requested usage assertion requirements. (com.apple.dt.CoreDeviceError error 4016)\nThe connection to the remote device was interrupted.")),
            CancellationError(),
        ]

        for fatal in fatalErrors {
            let events = Locked<[Device.DropEvent]>([])
            var tries = 0
            do {
                _ = try await ipad.retryingDrops(
                    during: "a copy to the iPad",
                    wait: .zero,
                    log: { _ in },
                    onDrop: { e in events.withLock { $0.append(e) } }
                ) {
                    try await Device.retrying(wait: .zero) {
                        tries += 1
                        throw fatal
                    }
                }
                XCTFail("expected error")
            } catch is CancellationError {
                XCTAssertTrue(fatal is CancellationError)
            } catch let p as Signing.Problem {
                XCTAssertFalse(p.isConnectionDrop, "fatal error must not be wrapped as connectionDroppedProblem")
            } catch {
                XCTAssertFalse(fatal is CancellationError)
            }
            XCTAssertEqual(tries, 1, "\(fatal)")
            XCTAssertTrue(events.value.isEmpty, "\(fatal)")
        }

        // Generic CoreDeviceError 7000 (not ContainerLookupErrorDomain) is NOT fatal: Device.retrying retries it.
        var generic7000Tries = 0
        let generic7000 = CommandFailed(command: "xcrun devicectl", result: CommandResult(
            status: 1, stdout: Data(),
            stderr: "ERROR: The specified file could not be transferred. (com.apple.dt.CoreDeviceError error 7000 (0x1B58))"))
        let recovered7000 = try? await Device.retrying(wait: .zero) {
            generic7000Tries += 1
            if generic7000Tries == 1 { throw generic7000 }
            return "copied"
        }
        XCTAssertEqual(recovered7000, "copied")
        XCTAssertEqual(generic7000Tries, 2)

        // Transient drop passes straight out of inner Device.retrying into outer retryingDrops (no 3x multiplication).
        var dropTries = 0
        let events = Locked<[Device.DropEvent]>([])
        let ok = try? await ipad.retryingDrops(
            during: "a file listing",
            attempts: 3,
            wait: .zero,
            log: { _ in },
            onDrop: { e in events.withLock { $0.append(e) } }
        ) {
            try await Device.retrying(wait: .zero) {
                dropTries += 1
                if dropTries == 1 { throw listingDrop }
                return "ok"
            }
        }
        XCTAssertEqual(ok, "ok")
        XCTAssertEqual(dropTries, 2)
        XCTAssertEqual(events.value.map(\.phase), [.retrying(nextAttempt: 2), .recovered(attempt: 2)])
    }

    /// Cancelling while retryingDrops is sleeping between attempts throws CancellationError promptly,
    /// emits .aborted to clear active retry state, and does not run the next attempt.
    func testCancellingDuringRetryWaitStopsImmediately() async {
        let attempts = Locked(0)
        let events = Locked<[Device.DropEvent]>([])
        let firstDropped = expectation(description: "first attempt dropped")
        let task = Task {
            try await ipad.retryingDrops(
                during: "a file listing",
                attempts: 4,
                wait: .seconds(30),
                log: { _ in },
                onDrop: { event in
                    events.withLock { $0.append(event) }
                    if case .retrying = event.phase { firstDropped.fulfill() }
                }
            ) {
                attempts.withLock { $0 += 1 }
                throw listingDrop
            }
        }

        await fulfillment(of: [firstDropped], timeout: 5)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertEqual(attempts.value, 1)
        XCTAssertEqual(events.value.map(\.phase), [.retrying(nextAttempt: 2), .aborted])
    }

    /// A task already cancelled BEFORE entering retryingDrops (verified via a non-throwing gate so the
    /// wrapper itself performs the cancellation check) throws CancellationError without running body.
    func testPreCancelledTaskEntersRetryingDropsWithoutStartingBody() async {
        let ran = Locked(false)
        let reachedWrapper = Locked(false)
        let ready = expectation(description: "child suspended on non-throwing gate")
        let gate = Locked<CheckedContinuation<Void, Never>?>(nil)

        let task = Task {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                gate.value = c
                ready.fulfill()
            }
            XCTAssertTrue(Task.isCancelled)
            reachedWrapper.value = true
            return try await ipad.retryingDrops(during: "a copy to the iPad", wait: .zero, log: { _ in }, onDrop: { _ in }) {
                ran.value = true
                return 1
            }
        }

        await fulfillment(of: [ready], timeout: 5)
        task.cancel()
        gate.withLock { c in c?.resume(); c = nil }

        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertTrue(reachedWrapper.value, "must actually enter retryingDrops while already cancelled")
        XCTAssertFalse(ran.value)
    }

    /// Cancellation arriving during inContainer's missing-app probe throws CancellationError instead of
    /// returning AppMissing or rethrowing the listing error.
    func testCancellationDuringInContainerMissingAppProbe() async {
        let probeStarted = expectation(description: "missing-app probe started")
        let gate = Locked<CheckedContinuation<Device.AppState, Never>?>(nil)

        let task = Task {
            try await Device.inContainer(.app, noun: "iPad", app: {
                await withCheckedContinuation { (c: CheckedContinuation<Device.AppState, Never>) in
                    gate.value = c
                    probeStarted.fulfill()
                }
            }) {
                throw listingDrop
            }
        }

        await fulfillment(of: [probeStarted], timeout: 5)
        task.cancel()
        gate.withLock { c in c?.resume(returning: .missing); c = nil }

        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }

    // MARK: - Production replan & resume (GameFiles.plan + GameFiles.Transfer)

    /// When resuming an unfinished store copy (`includeMarker: false`), ordered skips re-inserting
    /// Library/spcopying.txt while preserving archive -> .idx -> .build.info ordering.
    func testOrderedOmitsCopyMarkerWhenResuming() throws {
        let blank = URL(fileURLWithPath: "/nonexistent")
        func copy(_ dest: String) -> GameFiles.Copy {
            GameFiles.Copy(source: blank, destination: dest, size: 100, replacing: 0)
        }
        let planned = [
            copy("Documents/Data/data/0000000001.idx"),
            copy("Documents/.build.info"),
            copy("Documents/Data/data/data.005"),
        ]
        var markerCreated = false
        let resumed = GameFiles.ordered(planned, includeMarker: false) {
            markerCreated = true
            return copy(GameFiles.copyMarker)
        }
        XCTAssertFalse(markerCreated)
        XCTAssertEqual(resumed.map(\.destination), [
            "Documents/Data/data/data.005",
            "Documents/Data/data/0000000001.idx",
            "Documents/.build.info",
        ])
    }

    /// End-to-end production resume test: GameFiles.plan + GameFiles.Transfer against a simulated device.
    /// After a mid-transfer drop leaves a truncated archive on the device, the next GameFiles.plan skips
    /// all already-transferred files (including configs, finished archives, and unchanged spmacregion-*),
    /// omits the redundant copying marker, re-copies only the truncated file and remaining files, and
    /// leaves a third plan completely empty once markDone runs.
    func testProductionPlanAndTransferResumeAfterMidTransferDrop() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "sp-prod-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let buildKey = "0123456789abcdef"
        func writeMac(_ relative: String, bytes: Data, at date: Date = base) throws {
            let url = root.appending(path: relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }

        let buildInfoText = "Branch!STRING:0|Active!DEC:1|Build Key!HEX:16|Version!STRING:0|Product!STRING:0|Tags!STRING:0\n"
            + "us|1|\(buildKey)|1.15.9.70003|wow_classic_era|OSX arm64 enUS text?\n"
        try writeMac(".build.info", bytes: Data(buildInfoText.utf8), at: base)
        try writeMac("Data/" + GameFiles.configPath(buildKey), bytes: Data("cfg".utf8), at: base)
        try writeMac("Data/indices/0123456789abcdef.index", bytes: Data(repeating: 0x11, count: 64), at: base)
        try writeMac("Data/data/data.000", bytes: Data(repeating: 0x22, count: 1_000), at: base)
        try writeMac("Data/data/data.001", bytes: Data(repeating: 0x33, count: 2_000), at: base)
        try writeMac("Data/data/data.002", bytes: Data(repeating: 0x44, count: 1_500), at: base)
        try writeMac("Data/data/0000000001.idx", bytes: Data(repeating: 0x55, count: 256), at: base)
        // Played on Mac after patch so storeKept == nil.
        try writeMac("_classic_era_/Logs/Client.log", bytes: Data("ok".utf8), at: base.addingTimeInterval(60))

        // Simulated device filesystem (path -> bytes & preserved mtime).
        let deviceFiles = Locked<[String: (data: Data, date: Date)]>([:])
        func listSimulated(_ sub: String?, _ rec: Bool) -> [String: (size: Int64, date: Date)] {
            let prefix = sub.map { $0 + "/" } ?? ""
            var out: [String: (size: Int64, date: Date)] = [:]
            for (path, entry) in deviceFiles.value where path.hasPrefix(prefix) {
                let rel = String(path.dropFirst(prefix.count))
                if !rec && rel.contains("/") { continue }
                out[rel] = (Int64(entry.data.count), entry.date)
            }
            return out
        }
        func fetchSimulatedBuildInfo(to url: URL) throws {
            guard let entry = deviceFiles.value["Documents/.build.info"] else { throw Failure("missing") }
            try entry.data.write(to: url)
        }

        let regionRows = GameStore.BuildInfo(buildInfoText)?.byProduct ?? [:]
        let build = GameFiles.Build(
            product: "wow_classic_era", buildKey: buildKey,
            line: "us|1|\(buildKey)|1.15.9.70003|wow_classic_era|OSX arm64 enUS text?",
            configs: [:])

        let suiteName = "sp-prod-resume-\(UUID().uuidString)"
        let journalStore = GameFiles.CopyJournal.Store(udid: ipad.udid, suiteName: suiteName)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        func makePlan() async throws -> GameFiles.Plan {
            try await GameFiles.plan(
                [.classicEra], on: ipad, copy: true, builds: [build],
                clients: ["wow_classic_era": buildKey],
                journal: journalStore,
                installRoot: root, installedFlavors: [.classicEra], holdsDataSubset: false,
                macRegionSnapshot: { (rows: regionRows, date: base) },
                macInstall: { true },
                listFiles: { sub, rec in listSimulated(sub, rec) },
                fetchBuildInfo: { url in try fetchSimulatedBuildInfo(to: url) })
        }

        // Pass 1: fresh device. Plan includes spcopying.txt right before the first store file.
        let plan1 = try await makePlan()
        XCTAssertTrue(plan1.copies.contains { $0.destination == GameFiles.copyMarker })
        XCTAssertTrue(plan1.copies.contains { $0.destination == "Library/" + GameFiles.macRegionFile(.classicEra) })
        XCTAssertNotNil(plan1.markDone)

        // Simulate transfer dropping permanently on data.001, leaving a truncated 400-byte partial file.
        var pass1Attempted: [String] = []
        let failure: GameFiles.Transfer.PartialFailure
        do {
            _ = try await GameFiles.Transfer.run(plan1.copies, tickInterval: .zero) { copy, onDrop, _ in
                try await ipad.retryingDrops(during: "a copy to the iPad", attempts: 2, wait: .zero,
                                             log: { _ in }, onDrop: onDrop, isOnUSB: { false }) {
                    pass1Attempted.append(copy.destination)
                    if copy.destination == "Documents/Data/data/data.001" {
                        deviceFiles.withLock { $0[copy.destination] = (Data(repeating: 0x33, count: 400), base) }
                        throw copyDrop
                    }
                    let data = try Data(contentsOf: copy.source)
                    let mtime = GameFiles.fileStamp(copy.source)?.date ?? base
                    deviceFiles.withLock { $0[copy.destination] = (data, mtime) }
                }
            }
            XCTFail("expected PartialFailure")
            return
        } catch let pf as GameFiles.Transfer.PartialFailure {
            failure = pf
        }

        // data.001 attempted twice, data.002 never started, marker excluded from user counts.
        XCTAssertEqual(pass1Attempted.filter { $0 == "Documents/Data/data/data.001" }.count, 2)
        XCTAssertFalse(pass1Attempted.contains("Documents/Data/data/data.002"))
        XCTAssertTrue(failure.hasRealProgress)
        XCTAssertEqual(failure.totalFiles, plan1.copies.filter { $0.destination != GameFiles.copyMarker }.count)
        XCTAssertEqual(GameFiles.Transfer.failureTitle(failure), "Lost the connection to the iPad")
        let msg = GameFiles.Transfer.failureMessage(failure)
        XCTAssertTrue(msg.contains("won't be copied again"), msg)
        XCTAssertEqual(deviceFiles.value[GameFiles.copyMarker]?.data, Data(GameFiles.copyMarkerCopying.utf8))

        // Pass 2 (resume): GameFiles.plan sees unfinished marker and skips all finished files + marker.
        let plan2 = try await makePlan()
        let dests2 = plan2.copies.map(\.destination)
        XCTAssertFalse(dests2.contains(GameFiles.copyMarker), "unfinished resume must not re-send copying marker")
        XCTAssertFalse(dests2.contains("Documents/Data/data/data.000"), "finished archive must not be re-copied")
        XCTAssertFalse(dests2.contains("Documents/Data/indices/0123456789abcdef.index"), "finished index must not be re-copied")
        XCTAssertFalse(dests2.contains("Documents/Data/" + GameFiles.configPath(buildKey)), "finished config must not be re-copied")
        XCTAssertTrue(dests2.contains("Documents/Data/data/data.001"), "truncated archive must be re-copied")
        XCTAssertTrue(dests2.contains("Documents/Data/data/data.002"))
        XCTAssertTrue(dests2.contains("Documents/Data/data/0000000001.idx"))
        XCTAssertTrue(dests2.contains("Documents/.build.info"))
        XCTAssertEqual(plan2.copies.first { $0.destination == "Documents/Data/data/data.001" }?.reason, .size(device: 400))
        XCTAssertNotNil(plan2.markDone)

        // Complete Pass 2 + markDone.
        let res2 = try await GameFiles.Transfer.run(plan2.copies, tickInterval: .zero) { copy, _, _ in
            let data = try Data(contentsOf: copy.source)
            let mtime = GameFiles.fileStamp(copy.source)?.date ?? base
            deviceFiles.withLock { $0[copy.destination] = (data, mtime) }
        }
        XCTAssertEqual(res2.copiedFiles, plan2.copies.count)
        let doneCopy = try XCTUnwrap(plan2.markDone)
        deviceFiles.withLock { $0[doneCopy.destination] = (try! Data(contentsOf: doneCopy.source), base) }

        // Pass 3: device is completely up to date (including Library/spmacregion-classic_era!).
        let plan3 = try await makePlan()
        XCTAssertTrue(plan3.copies.isEmpty, "expected empty plan, got \(plan3.copies.map(\.destination))")
        XCTAssertNil(plan3.markDone)
    }

    // MARK: - GameFiles.Transfer resilience, timing, source replacement, and cancellation

    private func makeFixtures(_ specs: [(name: String, dest: String, size: Int)]) throws -> (dir: URL, copies: [GameFiles.Copy]) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "sp-transfer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        var copies: [GameFiles.Copy] = []
        for spec in specs {
            let url = dir.appending(path: spec.name)
            try Data(repeating: 0x41, count: spec.size).write(to: url)
            let stamp = GameFiles.fileStamp(url)
            copies.append(GameFiles.Copy(source: url, destination: spec.dest, size: Int64(spec.size),
                                         replacing: 0, sourceDate: stamp?.date))
        }
        return (dir, copies)
    }

    /// A mid-transfer drop that recovers retries only the affected file, freezes in-flight bytes during
    /// the retry wait, and measures copyDuration only over each winning command (excluding both drop waits
    /// and inner Device.retrying waits).
    func testMidTransferDropRecoveryDoesNotRecopyAndMeasuresOnlyWinningCommand() async throws {
        let (_, copies) = try makeFixtures([
            ("a.bin", "Documents/Data/data/data.000", 1_000),
            ("b.bin", "Documents/Data/data/data.001", 2_000),
            ("c.bin", "Documents/Data/data/data.002", 1_000),
        ])

        let clock = Locked<TimeInterval>(1_000)
        let snapshots = Locked<[GameFiles.Transfer.Progress]>([])
        let copiedOrder = Locked<[String]>([])
        let bDroppedOnce = Locked(false)
        let cTransientOnce = Locked(false)

        let result = try await GameFiles.Transfer.run(
            copies,
            initialRate: 100,
            tickInterval: .zero,
            now: { clock.value },
            onProgress: { p in snapshots.withLock { $0.append(p) } },
            copyFile: { copy, onDrop, onCommandStart in
                try await ipad.retryingDrops(during: "a copy to the iPad", wait: .zero, log: { _ in }, onDrop: onDrop) {
                    try await Device.retrying(wait: .zero) {
                        onCommandStart()
                        copiedOrder.withLock { $0.append(copy.destination) }
                        if copy.destination.hasSuffix("data.001") && !bDroppedOnce.value {
                            bDroppedOnce.value = true
                            clock.withLock { $0 += 25 } // wasted before drop + wait
                            throw copyDrop
                        }
                        if copy.destination.hasSuffix("data.002") && !cTransientOnce.value {
                            cTransientOnce.value = true
                            clock.withLock { $0 += 3 } // inner Device.retrying transient wait
                            throw Failure("transient")
                        }
                        clock.withLock { $0 += 2 } // winning copy takes 2 s
                    }
                }
            })

        XCTAssertEqual(copiedOrder.value, [
            "Documents/Data/data/data.000",
            "Documents/Data/data/data.001",
            "Documents/Data/data/data.001",
            "Documents/Data/data/data.002",
            "Documents/Data/data/data.002",
        ])
        XCTAssertEqual(result.copiedFiles, 3)
        XCTAssertEqual(result.copiedBytes, 4_000)
        // 3 winning commands * 2 s = 6 s (the 25 s drop wait and 3 s inner retry wait are excluded!).
        XCTAssertEqual(result.copyDuration, 6.0, accuracy: 0.001)

        let retrySnapshots = snapshots.value.filter { $0.retrying != nil }
        XCTAssertFalse(retrySnapshots.isEmpty)
        XCTAssertEqual(retrySnapshots.first?.completedBytes, 1_000)
        XCTAssertEqual(retrySnapshots.first?.inFlightBytes, 0)
        XCTAssertEqual(retrySnapshots.first?.currentFile?.destination, "Documents/Data/data/data.001")
        XCTAssertEqual(snapshots.value.last?.completedFiles, 3)
        XCTAssertEqual(snapshots.value.last?.fractionCompleted, 1.0)
        XCTAssertNil(snapshots.value.last?.retrying)
        // Progress sequences are strictly increasing.
        let seqs = snapshots.value.map(\.sequence)
        XCTAssertEqual(seqs, seqs.sorted())
        XCTAssertEqual(Set(seqs).count, seqs.count)
    }

    /// If Battle.net replaces a file in place (same path, new size or mtime) before copying or during a
    /// drop retry wait, Transfer records it in `result.changed` (`needsReplan`) instead of letting the
    /// caller write `done` over a mixed store.
    func testSamePathSourceReplacementDuringRetryTriggersReplan() async throws {
        let (_, copies) = try makeFixtures([
            ("a.bin", "Documents/Data/data/data.000", 1_000),
            ("b.bin", "Documents/Data/data/data.001", 2_000),
            ("c.bin", "Documents/Data/data/data.002", 1_000),
        ])

        // Replace data.000 in place BEFORE Transfer starts (new mtime).
        let later = Date().addingTimeInterval(30)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: copies[0].source.path)

        let bDroppedOnce = Locked(false)
        let copied = Locked<[String]>([])
        let result = try await GameFiles.Transfer.run(copies, tickInterval: .zero) { copy, onDrop, onCommandStart in
            try await ipad.retryingDrops(during: "a copy to the iPad", wait: .zero, log: { _ in }, onDrop: onDrop) {
                onCommandStart()
                copied.withLock { $0.append(copy.destination) }
                if copy.destination.hasSuffix("data.001") && !bDroppedOnce.value {
                    bDroppedOnce.value = true
                    // Battle.net overwrites data.001 in place during the retry wait!
                    try Data(repeating: 0x42, count: 2_500).write(to: copy.source)
                    throw copyDrop
                }
            }
        }

        // data.000 was skipped pre-copy as changed; data.001 was caught post-retry as changed; data.002 succeeded cleanly.
        XCTAssertFalse(copied.value.contains("Documents/Data/data/data.000"))
        XCTAssertEqual(result.changed, ["Documents/Data/data/data.000", "Documents/Data/data/data.001"])
        XCTAssertEqual(result.needsReplan, ["Documents/Data/data/data.000", "Documents/Data/data/data.001"])
        XCTAssertEqual(result.copiedFiles, 1)
        XCTAssertEqual(result.copiedBytes, 1_000)
    }

    /// The internal copy marker is copied in order without inflating user-facing file or byte counts,
    /// and finalization failures (markDone / sendDeletions) preserve confirmed progress.
    func testMarkerExcludedFromUserProgressAndFinalizationFailurePreservesProgress() async throws {
        let (_, copies) = try makeFixtures([
            ("marker.txt", GameFiles.copyMarker, GameFiles.copyMarkerCopying.utf8.count),
            ("a.bin", "Documents/Data/data/data.000", 1_000),
            ("b.bin", "Documents/Data/data/data.001", 2_000),
        ])

        // Failing on the very first real file after marker succeeded reports 0 real files (no misleading 8 bytes).
        do {
            _ = try await GameFiles.Transfer.run(copies, tickInterval: .zero) { copy, _, _ in
                if copy.destination == "Documents/Data/data/data.000" {
                    throw ipad.connectionDroppedProblem(during: "a copy to the iPad")
                }
            }
            XCTFail("expected PartialFailure")
        } catch let failure as GameFiles.Transfer.PartialFailure {
            XCTAssertEqual(failure.completedFiles, 0)
            XCTAssertEqual(failure.totalFiles, 2)
            XCTAssertEqual(failure.completedBytes, 0)
            XCTAssertEqual(failure.totalBytes, 3_000)
            XCTAssertFalse(failure.hasRealProgress)
            XCTAssertNil(failure.confirmedFraction)
            XCTAssertFalse(GameFiles.Transfer.failureMessage(failure).contains("copied before"))
        }

        // Succeeding on data.000 and failing on data.001 reports 1 of 2 files (1,000 of 3,000), excluding marker.
        do {
            _ = try await GameFiles.Transfer.run(copies, tickInterval: .zero) { copy, _, _ in
                if copy.destination == "Documents/Data/data/data.001" {
                    throw ipad.connectionDroppedProblem(during: "a copy to the iPad")
                }
            }
            XCTFail("expected PartialFailure")
        } catch let failure as GameFiles.Transfer.PartialFailure {
            XCTAssertEqual(failure.completedFiles, 1)
            XCTAssertEqual(failure.totalFiles, 2)
            XCTAssertEqual(failure.completedBytes, 1_000)
            XCTAssertEqual(failure.totalBytes, 3_000)
            XCTAssertEqual(failure.confirmedFraction ?? -1, 1.0 / 3.0, accuracy: 0.0001)
            let msg = GameFiles.Transfer.failureMessage(failure)
            XCTAssertTrue(msg.contains("1 of 2 files"), msg)
        }

        // Finalization failure (e.g. drop during markDone) preserves confirmed progress and AppMissing,
        // and distinguishes connection drops from other Signing.Problems.
        let dropProblem = ipad.connectionDroppedProblem(during: "a copy to the iPad")
        XCTAssertTrue(dropProblem.isConnectionDrop)
        let dropFinal = GameFiles.Transfer.finalizationFailureMessage(
            underlying: dropProblem, prefix: "Marking the copy of game files finished failed",
            completedFiles: 2, completedBytes: 3_000)
        XCTAssertTrue(dropFinal.contains("All 2 files"), dropFinal)
        XCTAssertTrue(dropFinal.contains("before the drop"), dropFinal)
        XCTAssertTrue(dropFinal.contains("won't be copied again"), dropFinal)

        // Singular file count reads "1 file", not "All 1 file".
        let oneFileFinal = GameFiles.Transfer.finalizationFailureMessage(
            underlying: dropProblem, prefix: "Marking the copy of game files finished failed",
            completedFiles: 1, completedBytes: 1_000)
        XCTAssertTrue(oneFileFinal.contains("1 file ("), oneFileFinal)
        XCTAssertFalse(oneFileFinal.contains("All 1 file"), oneFileFinal)

        let signingProblem = Signing.Problem(title: "Signing expired", message: "Renew signing.")
        XCTAssertFalse(signingProblem.isConnectionDrop)
        let signingFinal = GameFiles.Transfer.finalizationFailureMessage(
            underlying: signingProblem, prefix: "Marking the copy of game files finished failed",
            completedFiles: 2, completedBytes: 3_000)
        XCTAssertTrue(signingFinal.contains("before the failure"), signingFinal)
        XCTAssertFalse(signingFinal.contains("before the drop"), signingFinal)

        let missingFinal = GameFiles.Transfer.finalizationFailureMessage(
            underlying: Device.AppMissing(noun: "iPad"), prefix: "Sending the list of old files to delete failed",
            completedFiles: 2, completedBytes: 3_000)
        XCTAssertTrue(missingFinal.hasPrefix("Slashplayed isn't installed on the iPad."))
        XCTAssertFalse(missingFinal.contains("won't be copied again"))
    }

    /// Typed device failures (AppMissing, Signing.Problem) are preserved in PartialFailure even if the Mac
    /// source file disappeared simultaneously; generic failures still report accurate progress.
    func testFatalErrorsMidTransferAreNotMaskedEvenIfSourceDisappears() async throws {
        let (_, copies) = try makeFixtures([
            ("a.bin", "Documents/Data/data/data.000", 1_000),
            ("b.bin", "Documents/Data/data/data.001", 1_000),
        ])

        // AppMissing with simultaneous source removal must NOT be swallowed as `gone`.
        do {
            _ = try await GameFiles.Transfer.run(copies, tickInterval: .zero) { copy, _, _ in
                if copy.destination.hasSuffix("data.001") {
                    try FileManager.default.removeItem(at: copy.source)
                    throw Device.AppMissing(noun: "iPad")
                }
            }
            XCTFail("expected PartialFailure")
        } catch let failure as GameFiles.Transfer.PartialFailure {
            XCTAssertTrue(failure.underlying is Device.AppMissing)
            XCTAssertEqual(GameFiles.Transfer.failureTitle(failure), "Slashplayed isn't installed on the iPad")
            XCTAssertFalse(GameFiles.Transfer.failureMessage(failure).contains("won't be copied again"))
        }

        // Signing.Problem with simultaneous source removal must NOT be swallowed as `gone`.
        try Data(repeating: 0x41, count: 1_000).write(to: copies[1].source)
        let refreshedStamp = GameFiles.fileStamp(copies[1].source)
        var copies2 = copies
        copies2[1].sourceDate = refreshedStamp?.date
        do {
            _ = try await GameFiles.Transfer.run(copies2, tickInterval: .zero) { copy, _, _ in
                if copy.destination.hasSuffix("data.001") {
                    try FileManager.default.removeItem(at: copy.source)
                    throw ipad.connectionDroppedProblem(during: "a copy to the iPad")
                }
            }
            XCTFail("expected PartialFailure")
        } catch let failure as GameFiles.Transfer.PartialFailure {
            XCTAssertTrue(failure.underlying is Signing.Problem)
            XCTAssertEqual(GameFiles.Transfer.failureTitle(failure), "Lost the connection to the iPad")
        }

        // Raw fatal devicectl error (locked/unreachable) with simultaneous source removal must NOT be swallowed as `gone`.
        try Data(repeating: 0x41, count: 1_000).write(to: copies[1].source)
        var copies3 = copies
        copies3[1].sourceDate = GameFiles.fileStamp(copies[1].source)?.date
        let lockedError = CommandFailed(command: "xcrun devicectl", result: CommandResult(
            status: 1, stdout: Data(),
            stderr: "ERROR: The operation failed because the device was still locked. (com.apple.dt.CoreDeviceError error 10003)"))
        do {
            _ = try await GameFiles.Transfer.run(copies3, tickInterval: .zero) { copy, _, _ in
                if copy.destination.hasSuffix("data.001") {
                    try FileManager.default.removeItem(at: copy.source)
                    throw lockedError
                }
            }
            XCTFail("expected PartialFailure")
        } catch let failure as GameFiles.Transfer.PartialFailure {
            XCTAssertTrue(Device.isFatalDevicectlError(failure.underlying))
            XCTAssertTrue(failure.gone.isEmpty)
        }
    }

    /// Files removed from the Mac before or during a non-device-typed error are recorded in `gone` and
    /// excluded from totals so remaining progress reaches 100%.
    func testGoneFilesAdjustTotalsCleanly() async throws {
        let (_, copies) = try makeFixtures([
            ("a.bin", "Documents/Data/data/data.000", 1_000),
            ("b.bin", "Documents/Data/data/data.001", 2_000),
            ("c.bin", "Documents/Data/data/data.002", 1_000),
        ])
        try FileManager.default.removeItem(at: copies[0].source)

        let snapshots = Locked<[GameFiles.Transfer.Progress]>([])
        let result = try await GameFiles.Transfer.run(
            copies,
            tickInterval: .zero,
            onProgress: { p in snapshots.withLock { $0.append(p) } },
            copyFile: { copy, _, _ in
                if copy.destination.hasSuffix("data.001") {
                    try FileManager.default.removeItem(at: copy.source)
                    throw Failure("file not found")
                }
            })

        XCTAssertEqual(result.gone, ["Documents/Data/data/data.000", "Documents/Data/data/data.001"])
        XCTAssertEqual(result.copiedFiles, 1)
        XCTAssertEqual(result.copiedBytes, 1_000)
        XCTAssertEqual(snapshots.value.last?.totalFiles, 1)
        XCTAssertEqual(snapshots.value.last?.totalBytes, 1_000)
        XCTAssertEqual(snapshots.value.last?.fractionCompleted, 1.0)
    }

    /// Incrementing rateEpoch mid-transfer (e.g., switching from USB 3 to USB 2) resets measuredRate so
    /// the old fast link never suppresses the slow-cable hint or skews ETA for the new link.
    func testRateEpochResetOnLinkChangeMidTransfer() async throws {
        let (_, rawCopies) = try makeFixtures([
            ("a.bin", "Documents/Data/data/data.000", 10),
            ("b.bin", "Documents/Data/data/data.001", 10),
            ("c.bin", "Documents/Data/data/data.002", 10),
        ])
        // Use synthetic 150 MB sizes with injected sourceStamp so we cross the 100 MB measurement threshold cleanly.
        let fixedDate = Date(timeIntervalSince1970: 1_800_000_000)
        let bigCopies = rawCopies.map {
            GameFiles.Copy(source: $0.source, destination: $0.destination, size: 150_000_000, replacing: 0, sourceDate: fixedDate)
        }
        let clock = Locked<TimeInterval>(0)
        let epoch = Locked(0)
        let snapshots = Locked<[GameFiles.Transfer.Progress]>([])

        _ = try await GameFiles.Transfer.run(
            bigCopies,
            initialRate: 34e6,
            tickInterval: .zero,
            now: { clock.value },
            rateEpoch: { epoch.value },
            sourceStamp: { _ in GameFiles.Transfer.Stamp(size: 150_000_000, date: fixedDate) },
            onProgress: { p in snapshots.withLock { $0.append(p) } },
            copyFile: { copy, _, onCommandStart in
                onCommandStart()
                if copy.destination.hasSuffix("data.000") {
                    clock.withLock { $0 += 0.5 } // 300 MB/s on USB 3
                } else if copy.destination.hasSuffix("data.001") {
                    // Link switches to USB 2 before data.001 finishes.
                    epoch.value = 1
                    clock.withLock { $0 += 5.0 }
                } else {
                    clock.withLock { $0 += 5.0 } // 30 MB/s on USB 2
                }
            })

        // Before data.001 starts, measuredRate reflects epoch 0 (300 MB/s).
        let atFile2 = snapshots.value.first { $0.currentFile?.destination == "Documents/Data/data/data.001" }
        XCTAssertEqual(atFile2?.rateEpoch, 0)
        XCTAssertEqual(atFile2?.measuredRate ?? 0, 300_000_000, accuracy: 1)

        // After link changed during data.001, data.002 starts with epoch 1 and reset (nil) measuredRate,
        // and final snapshot reports epoch 1's 30 MB/s (not 300 MB/s!).
        let atFile3 = snapshots.value.first { $0.currentFile?.destination == "Documents/Data/data/data.002" }
        XCTAssertEqual(atFile3?.rateEpoch, 1)
        XCTAssertNil(atFile3?.measuredRate)
        XCTAssertEqual(snapshots.value.last?.rateEpoch, 1)
        XCTAssertEqual(snapshots.value.last?.measuredRate ?? 0, 30_000_000, accuracy: 1)
    }

    /// Cancellation mid-transfer AND right as the final file's copy returns propagates CancellationError
    /// directly (never wrapped in PartialFailure) and stops copying remaining files.
    func testCancellationMidTransferAndAfterFinalCopyPropagatesCleanly() async throws {
        let (_, copies) = try makeFixtures([
            ("a.bin", "Documents/Data/data/data.000", 1_000),
            ("b.bin", "Documents/Data/data/data.001", 1_000),
            ("c.bin", "Documents/Data/data/data.002", 1_000),
        ])
        let copied = Locked<[String]>([])
        let startedSecond = expectation(description: "started second file")

        let task = Task {
            try await GameFiles.Transfer.run(copies, tickInterval: .zero) { copy, _, _ in
                if copy.destination.hasSuffix("data.001") {
                    startedSecond.fulfill()
                    try await Task.sleep(for: .seconds(30))
                }
                copied.withLock { $0.append(copy.destination) }
            }
        }

        await fulfillment(of: [startedSecond], timeout: 5)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected: never wrapped in PartialFailure
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertEqual(copied.value, ["Documents/Data/data/data.000"])

        // Cancellation arriving while the final copy finishes (non-throwing return) is caught at completion boundary.
        let (_, single) = try makeFixtures([("only.bin", "Documents/Data/data/data.000", 500)])
        let finalStarted = expectation(description: "final copy running")
        let gate = Locked<CheckedContinuation<Void, Never>?>(nil)
        let finalTask = Task {
            try await GameFiles.Transfer.run(single, tickInterval: .zero) { _, _, _ in
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    gate.value = c
                    finalStarted.fulfill()
                }
            }
        }
        await fulfillment(of: [finalStarted], timeout: 5)
        finalTask.cancel()
        gate.withLock { c in c?.resume(); c = nil }
        do {
            _ = try await finalTask.value
            XCTFail("expected CancellationError after final copy returned")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
    }

    /// progressDetail formats live bytes, file index, retry status, and slow-cable hint; zero-byte and
    /// extreme-rate snapshots never produce NaN or trap on Int64 conversion.
    func testProgressDetailFormattingAndZeroByteAndOverflowSafety() async throws {
        let drop = Device.DropEvent(udid: ipad.udid, noun: "iPad", kind: .iPad, operation: "a copy to the iPad",
                                    attempt: 1, maxAttempts: 4, phase: .retrying(nextAttempt: 2))
        let p = GameFiles.Transfer.Progress(
            sequence: 1, rateEpoch: 0,
            completedFiles: 4, goneFiles: 0, totalFiles: 10,
            completedBytes: 4_000_000, inFlightBytes: 0, totalBytes: 10_000_000,
            currentFile: .init(index: 5, destination: "Documents/Data/data/data.004"),
            retrying: drop, measuredRate: nil)

        let detail = GameFiles.Transfer.progressDetail(p, rate: 1_000_000, slowCableLine: USBLink.slowCableLine)
        XCTAssertTrue(detail.contains("file 5 of 10: data/data.004"), detail)
        XCTAssertTrue(detail.contains("dropped during a copy; trying again (2 of 4)."), detail)
        XCTAssertTrue(detail.contains(USBLink.slowCableLine), detail)

        let empty = GameFiles.Transfer.Progress(
            sequence: 2, rateEpoch: 0,
            completedFiles: 0, goneFiles: 0, totalFiles: 2,
            completedBytes: 0, inFlightBytes: 0, totalBytes: 0,
            currentFile: .init(index: 1, destination: "Documents/empty.txt"),
            retrying: nil, measuredRate: nil)
        XCTAssertFalse(empty.fractionCompleted.isNaN)
        XCTAssertEqual(empty.fractionCompleted, 0)

        // Huge rate * elapsed clamps cleanly to fileSize without overflowing Int64.
        let (_, copies) = try makeFixtures([("a.bin", "Documents/Data/data/data.000", 1_000)])
        let clock = Locked<TimeInterval>(0)
        let snaps = Locked<[GameFiles.Transfer.Progress]>([])
        _ = try await GameFiles.Transfer.run(
            copies,
            initialRate: Double.greatestFiniteMagnitude,
            tickInterval: .zero,
            now: { clock.value },
            onProgress: { s in snaps.withLock { $0.append(s) } },
            copyFile: { _, onDrop, _ in
                clock.value = 100
                onDrop(Device.DropEvent(udid: ipad.udid, noun: "iPad", kind: .iPad, operation: "a copy to the iPad",
                                        attempt: 1, maxAttempts: 4, phase: .recovered(attempt: 1)))
            })
        XCTAssertTrue(snaps.value.allSatisfy { $0.inFlightBytes >= 0 && $0.inFlightBytes <= 1_000 })
    }

    /// Modifying an already-copied archive (even with a same-size rewrite less than 1 s later) while a
    /// later archive is retrying triggers a replan before markDone, forces that destination back into the
    /// next plan via `forceCopy`, and ignores volatile `shmem` rewrites. Also validates `.build.info`
    /// changes through `watchedSources` before markDone even on an empty-copy pass.
    func testEarlierCopiedArchiveModifiedDuringLaterRetryAndSubSecondSameSizeRewriteTriggersReplan() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "sp-mixed-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let buildKey = "0123456789abcdef"
        func writeMac(_ relative: String, bytes: Data, at date: Date = base) throws {
            let url = root.appending(path: relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        let buildInfoText = "Branch!STRING:0|Active!DEC:1|Build Key!HEX:16|Version!STRING:0|Product!STRING:0|Tags!STRING:0\n"
            + "us|1|\(buildKey)|1.15.9.70003|wow_classic_era|OSX arm64 enUS text?\n"
        try writeMac(".build.info", bytes: Data(buildInfoText.utf8), at: base)
        try writeMac("Data/" + GameFiles.configPath(buildKey), bytes: Data("cfg".utf8), at: base)
        try writeMac("Data/data/data.000", bytes: Data(repeating: 0x10, count: 1_000), at: base)
        try writeMac("Data/data/data.001", bytes: Data(repeating: 0x20, count: 2_000), at: base)
        try writeMac("Data/data/shmem", bytes: Data(repeating: 0x01, count: 32), at: base)
        try writeMac("_classic_era_/Logs/Client.log", bytes: Data("ok".utf8), at: base.addingTimeInterval(60))

        let deviceFiles = Locked<[String: (data: Data, date: Date)]>([:])
        func listSimulated(_ sub: String?, _ rec: Bool) -> [String: (size: Int64, date: Date)] {
            let prefix = sub.map { $0 + "/" } ?? ""
            var out: [String: (size: Int64, date: Date)] = [:]
            for (path, entry) in deviceFiles.value where path.hasPrefix(prefix) {
                let rel = String(path.dropFirst(prefix.count))
                if !rec && rel.contains("/") { continue }
                out[rel] = (Int64(entry.data.count), entry.date)
            }
            return out
        }
        let build = GameFiles.Build(
            product: "wow_classic_era", buildKey: buildKey,
            line: "us|1|\(buildKey)|1.15.9.70003|wow_classic_era|OSX arm64 enUS text?",
            configs: [:])
        let suiteName = "sp-mixed-store-\(UUID().uuidString)"
        let journalStore = GameFiles.CopyJournal.Store(udid: ipad.udid, suiteName: suiteName)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        func makePlan(forceCopy: Set<String> = []) async throws -> GameFiles.Plan {
            try await GameFiles.plan(
                [.classicEra], on: ipad, copy: true, builds: [build],
                clients: ["wow_classic_era": buildKey],
                forceCopy: forceCopy,
                journal: journalStore,
                installRoot: root, installedFlavors: [.classicEra], holdsDataSubset: false,
                macRegionSnapshot: { nil },
                macInstall: { true },
                listFiles: { sub, rec in listSimulated(sub, rec) },
                fetchBuildInfo: { url in
                    guard let entry = deviceFiles.value["Documents/.build.info"] else { throw Failure("missing") }
                    try entry.data.write(to: url)
                })
        }

        let plan1 = try await makePlan()
        XCTAssertTrue(plan1.storeSnapshot.watched.contains { $0.destination == "Documents/.build.info" })
        XCTAssertTrue(plan1.storeSnapshot.watched.contains { $0.destination == "Documents/Data/data/data.000" })
        XCTAssertFalse(plan1.storeSnapshot.watched.contains { $0.destination.hasSuffix("/shmem") })

        // Copy Pass 1: data.000 finishes cleanly; while data.001 drops & retries, Battle.net rewrites
        // BOTH data.000 (same 1,000-byte size, only 0.05 s newer!) and volatile shmem.
        let bDropped = Locked(false)
        let res1 = try await GameFiles.Transfer.run(
            plan1.copies, storeSnapshot: plan1.storeSnapshot, tickInterval: .zero
        ) { copy, onDrop, _ in
            try await ipad.retryingDrops(during: "a copy to the iPad", wait: .zero, log: { _ in }, onDrop: onDrop) {
                if copy.destination == "Documents/Data/data/data.001" && !bDropped.value {
                    bDropped.value = true
                    // Same-size sub-second rewrite of ALREADY-COPIED archive data.000!
                    try writeMac("Data/data/data.000", bytes: Data(repeating: 0x99, count: 1_000),
                                 at: base.addingTimeInterval(0.05))
                    // Volatile shmem rewrite must NOT trigger a replan.
                    try writeMac("Data/data/shmem", bytes: Data(repeating: 0x02, count: 32),
                                 at: base.addingTimeInterval(10))
                    throw copyDrop
                }
                let data = try Data(contentsOf: copy.source)
                let mtime = GameFiles.fileStamp(copy.source)?.date ?? base
                deviceFiles.withLock { $0[copy.destination] = (data, mtime) }
            }
        }

        // data.000 MUST be flagged in changed and removed from confirmed; shmem MUST NOT be flagged.
        XCTAssertEqual(res1.changed, ["Documents/Data/data/data.000"])
        XCTAssertTrue(res1.gone.isEmpty)
        XCTAssertTrue(res1.added.isEmpty)
        XCTAssertNil(res1.confirmed.files["Documents/Data/data/data.000"])
        XCTAssertNotNil(res1.confirmed.files["Documents/Data/data/data.001"])

        // Without forceCopy, whyCopy's 1 s Mac-vs-device tolerance would miss the 0.05 s same-size rewrite.
        let planWithoutForce = try await makePlan()
        XCTAssertFalse(planWithoutForce.copies.contains { $0.destination == "Documents/Data/data/data.000" })
        // With forceCopy (as Pipeline passes on replan), data.000 IS scheduled so updated bytes go before markDone.
        let planWithForce = try await makePlan(forceCopy: Set(res1.changed))
        XCTAssertTrue(planWithForce.copies.contains { $0.destination == "Documents/Data/data/data.000" })

        // Modifying Mac's .build.info before markDone is caught by validateSnapshot even on an empty-copy pass.
        try writeMac(".build.info", bytes: Data(buildInfoText.utf8), at: base.addingTimeInterval(0.25))
        let recheck = GameFiles.Transfer.validateSnapshot(planWithForce.storeSnapshot)
        XCTAssertTrue(recheck.changed.contains("Documents/.build.info"), "\(recheck)")
    }

    /// StreamingCommand.wait() drains buffered stderr lines delivered after process exit, ensuring
    /// ClientLauncher sees drop signatures before classifying an exit.
    func testStreamingCommandDrainsFinalDropLinesAfterProcessExits() async throws {
        let lines = Locked<[String]>([])
        let cmd = StreamingCommand("/bin/sh", ["-c", """
            printf 'ERROR: An unknown error occurred. (com.apple.dt.CoreDeviceError error -1)\\n' >&2
            printf 'The connection to the remote device was interrupted.\\n' >&2
            exit 1
            """]) { line in
            lines.withLock { $0.append(line) }
        }
        try cmd.start()
        let status = await cmd.wait()
        XCTAssertEqual(status, 1)
        let combined = lines.value.joined(separator: "\n")
        XCTAssertTrue(Device.connectionDropped(text: combined), combined)
    }

    /// With the live progress ticker enabled, attempt-state mutations and sequence numbers are captured
    /// atomically so a ticker snapshot can never overtake a drop or recovery transition with a higher sequence.
    func testLiveTickerAndDropTransitionKeepMonotonicOrderedSequences() async throws {
        let (_, copies) = try makeFixtures([("a.bin", "Documents/Data/data/data.000", 10_000)])
        let snapshots = Locked<[GameFiles.Transfer.Progress]>([])
        let dropEvent = Device.DropEvent(udid: ipad.udid, noun: "iPad", kind: .iPad,
                                         operation: "a copy to the iPad", attempt: 1, maxAttempts: 4,
                                         phase: .retrying(nextAttempt: 2))
        let recoveredEvent = Device.DropEvent(operationID: dropEvent.operationID, udid: ipad.udid, noun: "iPad",
                                              kind: .iPad, operation: "a copy to the iPad", attempt: 2,
                                              maxAttempts: 4, phase: .recovered(attempt: 2))

        _ = try await GameFiles.Transfer.run(
            copies,
            initialRate: 1_000,
            tickInterval: .milliseconds(5),
            onProgress: { p in snapshots.withLock { $0.append(p) } },
            copyFile: { _, onDrop, onCommandStart in
                try await Task.sleep(for: .milliseconds(20))
                onDrop(dropEvent)
                try await Task.sleep(for: .milliseconds(25))
                onCommandStart()
                try await Task.sleep(for: .milliseconds(15))
                onDrop(recoveredEvent)
            })

        let ordered = snapshots.value.sorted { $0.sequence < $1.sequence }
        // Sequence numbers must be strictly unique and monotonic.
        XCTAssertEqual(Set(ordered.map(\.sequence)).count, ordered.count)
        let firstRetryIdx = try XCTUnwrap(ordered.firstIndex { $0.retrying != nil })
        let firstPostRetryClearIdx = try XCTUnwrap(ordered[firstRetryIdx...].firstIndex { $0.retrying == nil })
        // Every snapshot between .retrying and .recovered must carry retrying != nil (never reverted by a stale tick).
        for snap in ordered[firstRetryIdx..<firstPostRetryClearIdx] {
            XCTAssertEqual(snap.retrying, dropEvent)
        }
        // No snapshot after .recovered may resurrect retrying != nil.
        for snap in ordered[firstPostRetryClearIdx...] {
            XCTAssertNil(snap.retrying)
        }
    }

    /// Resuming an unfinished copy with `copy: false` evaluates `macRegionSnapshot` lazily AFTER
    /// `macInstall()` has refreshed the install snapshot, so the newly read region file is planned.
    func testResumeWithCopyingDisabledEvaluatesRegionSnapshotAfterMacInstall() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "sp-lazy-region-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let buildKey = "0123456789abcdef"
        func writeMac(_ relative: String, bytes: Data, at date: Date = base) throws {
            let url = root.appending(path: relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        let buildInfoText = "Branch!STRING:0|Active!DEC:1|Build Key!HEX:16|Version!STRING:0|Product!STRING:0|Tags!STRING:0\n"
            + "eu|1|\(buildKey)|1.15.9.70003|wow_classic_era|OSX arm64 enUS text?\n"
        try writeMac(".build.info", bytes: Data(buildInfoText.utf8), at: base)
        try writeMac("Data/" + GameFiles.configPath(buildKey), bytes: Data("cfg".utf8), at: base)
        try writeMac("Data/data/data.000", bytes: Data(repeating: 0x33, count: 512), at: base)
        try writeMac("_classic_era_/Logs/Client.log", bytes: Data("ok".utf8), at: base.addingTimeInterval(60))

        // Device has copying turned OFF, but holds an unfinished copying marker from an earlier interrupted run.
        let deviceLibrary: [String: (size: Int64, date: Date)] = [
            "spcopying.txt": (Int64(GameFiles.copyMarkerCopying.utf8.count), base),
        ]
        let build = GameFiles.Build(
            product: "wow_classic_era", buildKey: buildKey,
            line: "eu|1|\(buildKey)|1.15.9.70003|wow_classic_era|OSX arm64 enUS text?",
            configs: [:])

        let suiteName = "sp-lazy-region-\(UUID().uuidString)"
        let journalStore = GameFiles.CopyJournal.Store(udid: ipad.udid, suiteName: suiteName)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        // Snapshot starts nil and is ONLY populated inside `macInstall()` (mirroring GameInstall.known).
        var discoveredSnapshot: (rows: [String: [String: String]], date: Date?)? = nil
        let plan = try await GameFiles.plan(
            [.classicEra], on: ipad, copy: false, builds: [build],
            clients: ["wow_classic_era": buildKey],
            journal: journalStore,
            installRoot: root, installedFlavors: [.classicEra], holdsDataSubset: false,
            macRegionSnapshot: { discoveredSnapshot },
            macInstall: {
                let rows = GameStore.BuildInfo(buildInfoText)?.byProduct ?? [:]
                discoveredSnapshot = (rows: rows, date: base)
                return true
            },
            listFiles: { sub, _ in sub == "Library" ? deviceLibrary : [:] },
            fetchBuildInfo: { _ in throw Failure("unexpected") })

        XCTAssertTrue(plan.finishing)
        let regionCopy = try XCTUnwrap(plan.copies.first { $0.destination == "Library/" + GameFiles.macRegionFile(.classicEra) })
        let regionText = try String(contentsOf: regionCopy.source, encoding: .utf8)
        XCTAssertTrue(regionText.contains("wow_classic_era|eu|"), regionText)
    }

    /// Confirmed files carry across replan passes by destination so replacements count once, an
    /// empty-copy follow-up pass preserves earlier-pass progress on markDone drops, and a mid-pass
    /// failure in pass 2 combines earlier-pass and pass-2 confirmed counts cleanly.
    func testMultiPassConfirmedLedgerPreservesEarlierPassProgressAcrossReplanAndFinalization() async throws {
        let (_, pass1Copies) = try makeFixtures([
            ("a.bin", "Documents/Data/data/data.000", 1_000),
            ("b.bin", "Documents/Data/data/data.001", 2_000),
            ("c.bin", "Documents/Data/data/data.002", 500),
        ])
        // Pass 1: data.000 and data.001 finish, data.002 disappears -> replan needed.
        try FileManager.default.removeItem(at: pass1Copies[2].source)
        let res1 = try await GameFiles.Transfer.run(pass1Copies, tickInterval: .zero) { _, _, _ in }
        XCTAssertEqual(res1.gone, ["Documents/Data/data/data.002"])
        XCTAssertEqual(res1.confirmed.count, 2)
        XCTAssertEqual(res1.confirmed.bytes, 3_000)

        var ledger = GameFiles.Transfer.ConfirmedLedger()
        ledger.merge(res1.confirmed)
        ledger.invalidate(res1.needsReplan)

        // Scenario A: Pass 2 has no copies left, and markDone drops -> reports all 2 files (3 KB) from Pass 1.
        let dropProblem = ipad.connectionDroppedProblem(during: "a copy to the iPad")
        let emptyPassMarkDoneMsg = GameFiles.Transfer.finalizationFailureMessage(
            underlying: dropProblem, prefix: "Marking the copy of game files finished failed",
            completedFiles: ledger.count, completedBytes: ledger.bytes)
        XCTAssertTrue(emptyPassMarkDoneMsg.contains("All 2 files"), emptyPassMarkDoneMsg)
        XCTAssertTrue(emptyPassMarkDoneMsg.contains("before the drop"), emptyPassMarkDoneMsg)

        // Scenario B: Pass 2 replaces data.000 (new size 1,500 B) and adds data.003 (500 B), then drops on data.003.
        // Deduplicating by destination yields 2 of 3 files (3,500 of 4,000 B), NOT 3 files!
        let (_, pass2Copies) = try makeFixtures([
            ("a2.bin", "Documents/Data/data/data.000", 1_500),
            ("d.bin", "Documents/Data/data/data.003", 500),
        ])
        do {
            _ = try await GameFiles.Transfer.run(pass2Copies, tickInterval: .zero) { copy, _, _ in
                if copy.destination.hasSuffix("data.003") { throw dropProblem }
            }
            XCTFail("expected PartialFailure")
        } catch let pf as GameFiles.Transfer.PartialFailure {
            let combined = GameFiles.Transfer.combine(pf, prior: ledger, planned: pass2Copies)
            XCTAssertEqual(combined.completedFiles, 2)
            XCTAssertEqual(combined.totalFiles, 3)
            XCTAssertEqual(combined.completedBytes, 3_500)
            XCTAssertEqual(combined.totalBytes, 4_000)
            XCTAssertEqual(combined.confirmedFraction ?? -1, 3_500.0 / 4_000.0, accuracy: 0.0001)
            let msg = GameFiles.Transfer.failureMessage(combined)
            XCTAssertTrue(msg.contains("2 of 3 files"), msg)
        }

        // Scenario C: Pass 2 fails ON the replacement of data.000 itself -> Pass 1's superseded entry
        // for data.000 MUST NOT remain confirmed (only data.001 is still confirmed: 1 of 3 files, 2 KB of 4 KB).
        do {
            _ = try await GameFiles.Transfer.run(pass2Copies, tickInterval: .zero) { copy, _, _ in
                if copy.destination.hasSuffix("data.000") { throw dropProblem }
            }
            XCTFail("expected PartialFailure")
        } catch let pf as GameFiles.Transfer.PartialFailure {
            let combined = GameFiles.Transfer.combine(pf, prior: ledger, planned: pass2Copies)
            XCTAssertEqual(combined.completedFiles, 1)
            XCTAssertEqual(combined.totalFiles, 3)
            XCTAssertEqual(combined.completedBytes, 2_000)
            XCTAssertEqual(combined.totalBytes, 4_000)
            XCTAssertNil(combined.confirmed.files["Documents/Data/data/data.000"])
            XCTAssertEqual(combined.confirmed.files["Documents/Data/data/data.001"], 2_000)
        }
    }

    /// Exercises the real production CopyJournal persistence inside `Transfer.run` and `writeDoneMarker`
    /// across interrupted Plays:
    /// 1. Sub-second same-size rewrite of A before B fails -> PartialFailure stops counting A and journal marks A dirty.
    /// 2. Sub-second same-size rewrite of B after Play 1 fails -> Play 2 catches B via persisted `copiedStamps`.
    /// 3. Play 2 fails ON journal-scheduled B itself -> journal keeps B dirty so Play 3 STILL schedules B.
    /// 4. Play 3 finishes Transfer.run cleanly, then markDone drops -> Play 3's copied stamps are already
    ///    persisted so a sub-second rewrite after markDone fails is caught on Play 4 before `done` clears journal.
    func testInterruptedTransferJournalCatchesSubSecondRewriteOnFreshPlay() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "sp-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let suiteName = "sp-journal-defaults-\(UUID().uuidString)"
        let journalStore = GameFiles.CopyJournal.Store(udid: ipad.udid, suiteName: suiteName)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let buildKey = "0123456789abcdef"
        func writeMac(_ relative: String, bytes: Data, at date: Date = base) throws {
            let url = root.appending(path: relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        let buildInfoText = "Branch!STRING:0|Active!DEC:1|Build Key!HEX:16|Version!STRING:0|Product!STRING:0|Tags!STRING:0\n"
            + "us|1|\(buildKey)|1.15.9.70003|wow_classic_era|OSX arm64 enUS text?\n"
        try writeMac(".build.info", bytes: Data(buildInfoText.utf8), at: base)
        try writeMac("Data/" + GameFiles.configPath(buildKey), bytes: Data("cfg".utf8), at: base)
        try writeMac("Data/data/data.000", bytes: Data(repeating: 0x10, count: 1_000), at: base)
        try writeMac("Data/data/data.001", bytes: Data(repeating: 0x20, count: 2_000), at: base)
        try writeMac("Data/data/data.002", bytes: Data(repeating: 0x30, count: 1_500), at: base)
        try writeMac("_classic_era_/Logs/Client.log", bytes: Data("ok".utf8), at: base.addingTimeInterval(60))

        let deviceFiles = Locked<[String: (data: Data, date: Date)]>([:])
        func listSimulated(_ sub: String?, _ rec: Bool) -> [String: (size: Int64, date: Date)] {
            let prefix = sub.map { $0 + "/" } ?? ""
            var out: [String: (size: Int64, date: Date)] = [:]
            for (path, entry) in deviceFiles.value where path.hasPrefix(prefix) {
                let rel = String(path.dropFirst(prefix.count))
                if !rec && rel.contains("/") { continue }
                out[rel] = (Int64(entry.data.count), entry.date)
            }
            return out
        }
        let build = GameFiles.Build(
            product: "wow_classic_era", buildKey: buildKey,
            line: "us|1|\(buildKey)|1.15.9.70003|wow_classic_era|OSX arm64 enUS text?",
            configs: [:])
        func freshPlan() async throws -> GameFiles.Plan {
            try await GameFiles.plan(
                [.classicEra], on: ipad, copy: true, builds: [build],
                clients: ["wow_classic_era": buildKey],
                forceCopy: [],
                journal: journalStore,
                installRoot: root, installedFlavors: [.classicEra], holdsDataSubset: false,
                macRegionSnapshot: { nil },
                macInstall: { true },
                listFiles: { sub, rec in listSimulated(sub, rec) },
                fetchBuildInfo: { url in
                    guard let entry = deviceFiles.value["Documents/.build.info"] else { throw Failure("missing") }
                    try entry.data.write(to: url)
                })
        }

        // Play 1: data.000 and data.001 copy cleanly; while data.002 exhausts retries, Battle.net rewrites
        // data.000 at the SAME 1,000-byte size 0.05 s later. Transfer.run persists the journal itself!
        let plan1 = try await freshPlan()
        let rewritten = Locked(false)
        let failure1: GameFiles.Transfer.PartialFailure
        do {
            _ = try await GameFiles.Transfer.run(
                plan1.copies, storeSnapshot: plan1.storeSnapshot, journal: journalStore, tickInterval: .zero
            ) { copy, onDrop, _ in
                try await ipad.retryingDrops(during: "a copy to the iPad", attempts: 2, wait: .zero, log: { _ in }, onDrop: onDrop) {
                    if copy.destination == "Documents/Data/data/data.002" {
                        if !rewritten.value {
                            rewritten.value = true
                            try writeMac("Data/data/data.000", bytes: Data(repeating: 0xAA, count: 1_000),
                                         at: base.addingTimeInterval(0.05))
                        }
                        throw copyDrop
                    }
                    let data = try Data(contentsOf: copy.source)
                    let mtime = GameFiles.fileStamp(copy.source)?.date ?? base
                    deviceFiles.withLock { $0[copy.destination] = (data, mtime) }
                }
            }
            XCTFail("expected PartialFailure")
            return
        } catch let pf as GameFiles.Transfer.PartialFailure {
            failure1 = pf
        }

        XCTAssertNil(failure1.confirmed.files["Documents/Data/data/data.000"])
        XCTAssertNotNil(failure1.confirmed.files["Documents/Data/data/data.001"])
        XCTAssertEqual(failure1.changed, ["Documents/Data/data/data.000"])

        // ALSO rewrite data.001 at the SAME 2,000-byte size 0.05 s later AFTER Play 1 failed!
        try writeMac("Data/data/data.001", bytes: Data(repeating: 0xBB, count: 2_000),
                     at: base.addingTimeInterval(0.05))

        // Fresh Play 2 (empty forceCopy): journal catches BOTH data.000 (dirty) AND data.001 (copiedStamps mismatch)!
        // Now Play 2 copies data.000 cleanly, then fails ON journal-scheduled data.001 itself before modifying device!
        let plan2 = try await freshPlan()
        XCTAssertTrue(plan2.copies.contains { $0.destination == "Documents/Data/data/data.000" })
        XCTAssertTrue(plan2.copies.contains { $0.destination == "Documents/Data/data/data.001" })
        do {
            _ = try await GameFiles.Transfer.run(
                plan2.copies, storeSnapshot: plan2.storeSnapshot, journal: journalStore, tickInterval: .zero
            ) { copy, onDrop, _ in
                try await ipad.retryingDrops(during: "a copy to the iPad", attempts: 2, wait: .zero, log: { _ in }, onDrop: onDrop) {
                    if copy.destination == "Documents/Data/data/data.001" { throw copyDrop }
                    let data = try Data(contentsOf: copy.source)
                    let mtime = GameFiles.fileStamp(copy.source)?.date ?? base
                    deviceFiles.withLock { $0[copy.destination] = (data, mtime) }
                }
            }
            XCTFail("expected PartialFailure on data.001")
            return
        } catch is GameFiles.Transfer.PartialFailure {
            // Expected
        }

        // Fresh Play 3: because Transfer.run marked failed destination data.001 dirty, Play 3 STILL schedules data.001
        // (and skips data.000 which already finished in Play 2!).
        let plan3 = try await freshPlan()
        let dests3 = plan3.copies.map(\.destination)
        XCTAssertFalse(dests3.contains("Documents/Data/data/data.000"))
        XCTAssertTrue(dests3.contains("Documents/Data/data/data.001"), "failed journal-scheduled file must stay dirty for Play 3")
        XCTAssertTrue(dests3.contains("Documents/Data/data/data.002"))

        // Play 3 finishes Transfer.run cleanly, then markDone drops (simulating Wi-Fi drop during finalization)!
        let res3 = try await GameFiles.Transfer.run(
            plan3.copies, storeSnapshot: plan3.storeSnapshot, journal: journalStore, tickInterval: .zero
        ) { copy, _, _ in
            let data = try Data(contentsOf: copy.source)
            let mtime = GameFiles.fileStamp(copy.source)?.date ?? base
            deviceFiles.withLock { $0[copy.destination] = (data, mtime) }
        }
        let done3 = try XCTUnwrap(plan3.markDone)
        do {
            try await GameFiles.Transfer.writeDoneMarker(
                done3, snapshot: plan3.storeSnapshot, extraCopied: res3.copiedWatched, journal: journalStore
            ) { _, beforeAttempt in
                try await beforeAttempt()
                throw ipad.connectionDroppedProblem(during: "a copy to the iPad")
            }
            XCTFail("expected drop during markDone")
        } catch is Signing.Problem {
            // Expected: journal was ALREADY saved by Transfer.run before markDone!
        }

        // Now Battle.net rewrites data.002 at the SAME 1,500-byte size 0.05 s later AFTER markDone dropped!
        try writeMac("Data/data/data.002", bytes: Data(repeating: 0xCC, count: 1_500),
                     at: base.addingTimeInterval(0.05))

        // Fresh Play 4: persisted journal from Play 3 catches data.002's post-markDone sub-second rewrite!
        let plan4 = try await freshPlan()
        XCTAssertTrue(plan4.copies.contains { $0.destination == "Documents/Data/data/data.002" },
                      "Play 3's persisted stamps must catch a sub-second rewrite after markDone failed")
        let res4 = try await GameFiles.Transfer.run(
            plan4.copies, storeSnapshot: plan4.storeSnapshot, journal: journalStore, tickInterval: .zero
        ) { copy, _, _ in
            let data = try Data(contentsOf: copy.source)
            let mtime = GameFiles.fileStamp(copy.source)?.date ?? base
            deviceFiles.withLock { $0[copy.destination] = (data, mtime) }
        }
        let done4 = try XCTUnwrap(plan4.markDone)
        try await GameFiles.Transfer.writeDoneMarker(
            done4, snapshot: plan4.storeSnapshot, extraCopied: res4.copiedWatched, journal: journalStore
        ) { marker, beforeAttempt in
            try await beforeAttempt()
            let data = try Data(contentsOf: marker.source)
            deviceFiles.withLock { $0[marker.destination] = (data, base) }
        }
        XCTAssertEqual(journalStore.load(), GameFiles.CopyJournal(), "writeDoneMarker must clear journal on success")
        XCTAssertEqual(deviceFiles.value["Documents/Data/data/data.000"]?.data, Data(repeating: 0xAA, count: 1_000))
        XCTAssertEqual(deviceFiles.value["Documents/Data/data/data.001"]?.data, Data(repeating: 0xBB, count: 2_000))
        XCTAssertEqual(deviceFiles.value["Documents/Data/data/data.002"]?.data, Data(repeating: 0xCC, count: 1_500))
        XCTAssertEqual(deviceFiles.value[GameFiles.copyMarker]?.data, Data(GameFiles.copyMarkerDone.utf8))
    }

    /// Cancelling after a file was rewritten during its copy (either concurrently as that file finishes
    /// or while a later file is in flight) persists the changed file as dirty in CopyJournal so the next
    /// fresh Play re-copies it instead of skipping a possibly torn file.
    func testCancellationAfterPostCopyRewritePersistsDirtyInJournal() async throws {
        let suiteName = "sp-cancel-journal-\(UUID().uuidString)"
        let journalStore = GameFiles.CopyJournal.Store(udid: ipad.udid, suiteName: suiteName)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        // Case 1: file A is rewritten during its copy AND cancellation arrives right as A returns.
        let (_, copies1) = try makeFixtures([
            ("a.bin", "Documents/Data/data/data.000", 1_000),
            ("b.bin", "Documents/Data/data/data.001", 1_000),
        ])
        let aStarted = expectation(description: "copy A started")
        let gate1 = Locked<CheckedContinuation<Void, Never>?>(nil)
        let task1 = Task {
            try await GameFiles.Transfer.run(copies1, journal: journalStore, tickInterval: .zero) { copy, _, _ in
                if copy.destination.hasSuffix("data.000") {
                    // Battle.net rewrites A in place (same size, +0.05 s) during A's copy!
                    let origDate = GameFiles.fileStamp(copy.source)?.date ?? Date()
                    try Data(repeating: 0x99, count: 1_000).write(to: copy.source)
                    try FileManager.default.setAttributes([.modificationDate: origDate.addingTimeInterval(0.05)],
                                                          ofItemAtPath: copy.source.path)
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        gate1.value = c
                        aStarted.fulfill()
                    }
                }
            }
        }
        await fulfillment(of: [aStarted], timeout: 5)
        task1.cancel()
        gate1.withLock { c in c?.resume(); c = nil }
        do {
            _ = try await task1.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        XCTAssertTrue(journalStore.load().dirty.contains("Documents/Data/data/data.000"),
                      "post-copy rewrite must be persisted as dirty even when cancelled right as the copy returns")

        // Case 2: file A is rewritten during A's copy, then cancellation hits while file B is in flight.
        journalStore.clear()
        let (_, copies2) = try makeFixtures([
            ("a.bin", "Documents/Data/data/data.000", 1_000),
            ("b.bin", "Documents/Data/data/data.001", 1_000),
        ])
        let bStarted = expectation(description: "copy B started")
        let task2 = Task {
            try await GameFiles.Transfer.run(copies2, journal: journalStore, tickInterval: .zero) { copy, _, _ in
                if copy.destination.hasSuffix("data.000") {
                    let origDate = GameFiles.fileStamp(copy.source)?.date ?? Date()
                    try Data(repeating: 0x88, count: 1_000).write(to: copy.source)
                    try FileManager.default.setAttributes([.modificationDate: origDate.addingTimeInterval(0.05)],
                                                          ofItemAtPath: copy.source.path)
                } else {
                    bStarted.fulfill()
                    try await Task.sleep(for: .seconds(30))
                }
            }
        }
        await fulfillment(of: [bStarted], timeout: 5)
        task2.cancel()
        do {
            _ = try await task2.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        let saved2 = journalStore.load()
        XCTAssertTrue(saved2.dirty.contains("Documents/Data/data/data.000"))
        XCTAssertTrue(saved2.dirty.contains("Documents/Data/data/data.001"))
    }

    /// `writeDoneMarker` revalidates the store snapshot before EVERY attempt (including after a drop
    /// retry wait), aborting retries cleanly with StaleSnapshot instead of writing `done` over a store
    /// modified during backoff—covering both normal copies and empty-copy resumes.
    func testDoneMarkerRevalidatesBeforeEveryRetryAttemptIncludingEmptyCopyResume() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "sp-done-reval-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let archiveURL = root.appending(path: "Data/data/data.000")
        try FileManager.default.createDirectory(at: archiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x11, count: 500).write(to: archiveURL)
        try FileManager.default.setAttributes([.modificationDate: base], ofItemAtPath: archiveURL.path)

        let doneURL = root.appending(path: "done.txt")
        try Data(GameFiles.copyMarkerDone.utf8).write(to: doneURL)
        let marker = GameFiles.Copy(source: doneURL, destination: GameFiles.copyMarker, size: 5, replacing: 8)
        let snapshot = GameFiles.Transfer.StoreSnapshot(
            installRoot: root,
            watched: [GameFiles.Transfer.WatchedSource(
                source: archiveURL, destination: "Documents/Data/data/data.000",
                stamp: GameFiles.Transfer.Stamp(size: 500, date: base))])

        // Simulate empty-copy resume (`extraCopied: []`): attempt 1 of markDone drops; during retry wait,
        // Battle.net modifies data.000; attempt 2's beforeAttempt aborts with StaleSnapshot (no 2nd write!).
        let events = Locked<[Device.DropEvent]>([])
        let markerWrites = Locked(0)
        do {
            try await GameFiles.Transfer.writeDoneMarker(marker, snapshot: snapshot, extraCopied: []) { _, beforeAttempt in
                try await ipad.retryingDrops(during: "a copy to the iPad", attempts: 4, wait: .zero,
                                             log: { _ in }, onDrop: { e in events.withLock { $0.append(e) } }) {
                    try await Device.retrying(wait: .zero) {
                        try await beforeAttempt()
                        markerWrites.withLock { $0 += 1 }
                        if markerWrites.value == 1 {
                            // Mutate archive during the retry backoff after attempt 1 drops!
                            try Data(repeating: 0x22, count: 500).write(to: archiveURL)
                            try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(0.05)],
                                                                  ofItemAtPath: archiveURL.path)
                            throw copyDrop
                        }
                    }
                }
            }
            XCTFail("expected StaleSnapshot")
        } catch let stale as GameFiles.Transfer.StaleSnapshot {
            XCTAssertEqual(stale.diff.changed, ["Documents/Data/data/data.000"])
        }
        // Only attempt 1 ran the write; attempt 2 aborted in beforeAttempt before touching the device,
        // and retryingDrops emitted .aborted so the retry UI clears cleanly.
        XCTAssertEqual(markerWrites.value, 1)
        XCTAssertEqual(events.value.map(\.phase), [.retrying(nextAttempt: 2), .aborted])
    }

    /// Store snapshot validation detects a newly added store index (without modifying any existing file
    /// or `.build.info`) while ignoring volatile `shmem` files.
    func testStoreSnapshotDetectsNewlyAddedIndexWithoutModifyingExistingFiles() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "sp-added-idx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let buildKey = "0123456789abcdef"
        func writeMac(_ relative: String, bytes: Data, at date: Date = base) throws {
            let url = root.appending(path: relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        let buildInfoText = "Branch!STRING:0|Active!DEC:1|Build Key!HEX:16|Version!STRING:0|Product!STRING:0|Tags!STRING:0\n"
            + "us|1|\(buildKey)|1.15.9.70003|wow_classic_era|OSX arm64 enUS text?\n"
        try writeMac(".build.info", bytes: Data(buildInfoText.utf8), at: base)
        try writeMac("Data/" + GameFiles.configPath(buildKey), bytes: Data("cfg".utf8), at: base)
        try writeMac("Data/data/data.000", bytes: Data(repeating: 0x10, count: 1_000), at: base)
        try writeMac("Data/data/0000000001.idx", bytes: Data(repeating: 0x20, count: 128), at: base)
        try writeMac("_classic_era_/Logs/Client.log", bytes: Data("ok".utf8), at: base.addingTimeInterval(60))

        let suiteName = "sp-added-idx-\(UUID().uuidString)"
        let journalStore = GameFiles.CopyJournal.Store(udid: ipad.udid, suiteName: suiteName)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let build = GameFiles.Build(
            product: "wow_classic_era", buildKey: buildKey,
            line: "us|1|\(buildKey)|1.15.9.70003|wow_classic_era|OSX arm64 enUS text?",
            configs: [:])
        let plan = try await GameFiles.plan(
            [.classicEra], on: ipad, copy: true, builds: [build],
            clients: ["wow_classic_era": buildKey],
            journal: journalStore,
            installRoot: root, installedFlavors: [.classicEra], holdsDataSubset: false,
            macRegionSnapshot: { nil },
            macInstall: { true },
            listFiles: { _, _ in [:] },
            fetchBuildInfo: { _ in throw Failure("unexpected") })

        let addedNewFiles = Locked(false)
        let res = try await GameFiles.Transfer.run(plan.copies, storeSnapshot: plan.storeSnapshot, tickInterval: .zero) { copy, _, _ in
            if copy.destination == "Documents/Data/data/data.000" && !addedNewFiles.value {
                addedNewFiles.value = true
                // Add a brand-new .idx, volatile shmem, and Finder .DS_Store WITHOUT modifying any existing file.
                try writeMac("Data/data/0100000002.idx", bytes: Data(repeating: 0x77, count: 128), at: base)
                try writeMac("Data/data/shmem", bytes: Data(repeating: 0x01, count: 32), at: base)
                try writeMac("Data/.DS_Store", bytes: Data(repeating: 0x02, count: 16), at: base)
            }
        }
        XCTAssertTrue(res.gone.isEmpty)
        XCTAssertTrue(res.changed.isEmpty)
        XCTAssertEqual(res.added, ["Documents/Data/data/0100000002.idx"])
        XCTAssertEqual(res.needsReplan, ["Documents/Data/data/0100000002.idx"])
    }

    /// If a retried attempt returns normally after task cancellation arrived, retryingDrops throws
    /// CancellationError and emits .aborted (never .recovered).
    func testCancelledRetryReturningNormallyEmitsAbortedNotRecovered() async {
        let events = Locked<[Device.DropEvent]>([])
        let secondStarted = expectation(description: "attempt 2 running")
        let gate = Locked<CheckedContinuation<Void, Never>?>(nil)
        let attempts = Locked(0)

        let task = Task {
            try await ipad.retryingDrops(
                during: "a file listing",
                attempts: 3,
                wait: .zero,
                log: { _ in },
                onDrop: { e in events.withLock { $0.append(e) } }
            ) {
                let n = attempts.withLock { $0 += 1; return $0 }
                if n == 1 { throw listingDrop }
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    gate.value = c
                    secondStarted.fulfill()
                }
                return "ok"
            }
        }

        await fulfillment(of: [secondStarted], timeout: 5)
        task.cancel()
        gate.withLock { c in c?.resume(); c = nil }

        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertEqual(events.value.map(\.phase), [.retrying(nextAttempt: 2), .aborted])
    }
}

import XCTest

/// The cable line (USBLink): which USB device is the iPad or iPhone, and when a USB 2 link is worth a word.
/// Made-up serials and UDIDs.
final class USBLinkTests: XCTestCase {
    private let devices: [(serial: String, speed: Int)] = [
        ("S0MEDISK0001", 4),                    // an SSD at 10 Gbit/s
        ("00008140000A1B2C3D4E5F60", 2),        // an iPhone at USB 2
        ("0123456789abcdef0123456789abcdef01234567", 3),  // an older 40-digit UDID, lower case
    ]

    /// An iPad's or iPhone's USB serial is its UDID without the dash; a 40-digit UDID has none. Case
    /// doesn't matter (the 40-digit one is tried in mixed case: all upper reads as a signing hash to
    /// check-tree.sh).
    func testFindsTheDeviceBySerial() {
        // Split, so check-tree.sh doesn't read the made-up UDIDs as real ones.
        let udid = "00008140-" + "000A1B2C3D4E5F60", other = "00008140-" + "000A1B2C3D4E5F61"
        XCTAssertEqual(USBLink.link(udid: udid, in: devices), USBLink(speed: 2))
        XCTAssertEqual(USBLink.link(udid: "00008140-000a1b2c3d4e5f60", in: devices), USBLink(speed: 2))
        XCTAssertEqual(USBLink.link(udid: "0123456789ABCDEF0123456789abcdef01234567", in: devices), USBLink(speed: 3))
        // Not on USB (Wi-Fi, or unplugged), or no UDID.
        XCTAssertNil(USBLink.link(udid: other, in: devices))
        XCTAssertNil(USBLink.link(udid: "", in: devices))
        XCTAssertNil(USBLink.link(udid: udid, in: []))
    }

    func testSpeeds() {
        XCTAssertTrue(USBLink(speed: 1).isUSB2)
        XCTAssertTrue(USBLink(speed: 2).isUSB2)
        XCTAssertFalse(USBLink(speed: 3).isUSB2)
        XCTAssertFalse(USBLink(speed: 4).isUSB2)
        XCTAssertEqual(USBLink(speed: 2).text, "USB 2 (480 Mbit/s)")
    }

    /// Pro iPhones from the 15 Pro on and every M-chip iPad can do USB 3; the other supported iPhones and
    /// the headset can't; an unknown model gets no line.
    func testWhichDevicesCanDoUSB3() {
        for model in ["iPhone16,1", "iPhone16,2", "iPhone17,1", "iPhone17,2", "iPhone18,1", "iPhone18,2"] {
            XCTAssertTrue(USBLink.supportsUSB3(kind: .iPhone, model: model), model)
        }
        for model in ["iPhone17,3", "iPhone17,4", "iPhone17,5", "iPhone18,3", "iPhone18,4", "iPhone15,2", "iPhone15,4", "iPhone"] {
            XCTAssertFalse(USBLink.supportsUSB3(kind: .iPhone, model: model), model)
        }
        XCTAssertFalse(USBLink.supportsUSB3(kind: .iPhone, model: nil))
        for model in ["iPad14,5", "iPad14,8", "iPad15,3", "iPad16,5", "iPad17,2", "iPad16,1"] {
            XCTAssertTrue(USBLink.supportsUSB3(kind: .iPad, model: model), model)
        }
        // The iPad (A16), which the client runs on over USB 2 only; A-chip iPads it doesn't run on; the old iPad8,1.
        for model in ["iPad15,7", "iPad15,8", "iPad14,1", "iPad8,1"] {
            XCTAssertFalse(USBLink.supportsUSB3(kind: .iPad, model: model), model)
        }
        XCTAssertFalse(USBLink.supportsUSB3(kind: .iPad, model: nil))
        XCTAssertFalse(USBLink.supportsUSB3(kind: .headset, model: "RealityDevice14,1"))
    }

    /// The line shows only for a device that copies, on a USB 2 link, that could do USB 3: the rc9 run's
    /// iPhone 16 Pro (iPhone17,1) at Device Speed 2.
    func testWhenToSayTheCableIsSlow() {
        let usb2 = USBLink(speed: 2), usb3 = USBLink(speed: 4)
        XCTAssertTrue(USBLink.slowCable(usb2, kind: .iPhone, model: "iPhone17,1", copying: true))
        XCTAssertTrue(USBLink.slowCable(usb2, kind: .iPad, model: "iPad14,5", copying: true))
        // Copying off: the game streams, and the cable doesn't matter.
        XCTAssertFalse(USBLink.slowCable(usb2, kind: .iPhone, model: "iPhone17,1", copying: false))
        // A USB 3 cable, or not on USB.
        XCTAssertFalse(USBLink.slowCable(usb3, kind: .iPhone, model: "iPhone17,1", copying: true))
        XCTAssertFalse(USBLink.slowCable(nil, kind: .iPhone, model: "iPhone17,1", copying: true))
        // A device that can't do better, or one whose model isn't known yet.
        XCTAssertFalse(USBLink.slowCable(usb2, kind: .iPhone, model: "iPhone17,3", copying: true))
        XCTAssertFalse(USBLink.slowCable(usb2, kind: .iPhone, model: nil, copying: true))
    }

    /// A copy measured faster than USB 2 can go hides the line whatever the link read says: the dev build's
    /// 277.4 MB/s copy to the iPhone on 2026-10-28 under a USB 2 line. A USB 2-speed copy keeps it.
    func testAFastCopyHidesTheLine() {
        let usb2 = USBLink(speed: 2)
        XCTAssertFalse(USBLink.slowCable(usb2, kind: .iPhone, model: "iPhone17,1", copying: true, copyRate: 277.4e6))
        XCTAssertFalse(USBLink.slowCable(usb2, kind: .iPhone, model: "iPhone17,1", copying: true, copyRate: 41e6))
        XCTAssertTrue(USBLink.slowCable(usb2, kind: .iPhone, model: "iPhone17,1", copying: true, copyRate: 35e6))
        XCTAssertTrue(USBLink.slowCable(usb2, kind: .iPhone, model: "iPhone17,1", copying: true, copyRate: nil))
        // Nor does a slow copy make a line on a USB 3 link (a busy device, small files).
        XCTAssertFalse(USBLink.slowCable(USBLink(speed: 4), kind: .iPhone, model: "iPhone17,1", copying: true, copyRate: 5e6))
    }

    /// Repeated Wi-Fi drops on an iPad or iPhone suggest a USB cable; a single recovered blip stays quiet,
    /// a device already on USB never sees it, and Vision Pro (no USB data cable) never sees it.
    func testWhenToSuggestUSBForWirelessDrops() {
        let usb2 = USBLink(speed: 2), usb3 = USBLink(speed: 4)
        for kind in [Device.Kind.iPad, .iPhone] {
            XCTAssertFalse(USBLink.shouldSuggestUSB(nil, kind: kind, wirelessDrops: 0))
            XCTAssertFalse(USBLink.shouldSuggestUSB(nil, kind: kind, wirelessDrops: 1))
            XCTAssertTrue(USBLink.shouldSuggestUSB(nil, kind: kind, wirelessDrops: USBLink.wirelessDropHintThreshold))
            XCTAssertTrue(USBLink.shouldSuggestUSB(nil, kind: kind, wirelessDrops: 5))
            // An exhausted wireless call suggests USB even if attempts was 1.
            XCTAssertTrue(USBLink.shouldSuggestUSB(nil, kind: kind, wirelessDrops: 1, exhausted: true))
            // Already plugged in over USB: never suggest plugging in USB.
            XCTAssertFalse(USBLink.shouldSuggestUSB(usb2, kind: kind, wirelessDrops: 5, exhausted: true))
            XCTAssertFalse(USBLink.shouldSuggestUSB(usb3, kind: kind, wirelessDrops: 5, exhausted: true))
        }
        // Vision Pro has no USB cable for transfers.
        XCTAssertFalse(USBLink.shouldSuggestUSB(nil, kind: .headset, wirelessDrops: 5, exhausted: true))

        XCTAssertTrue(USBLink.wirelessDropHintLine(noun: "iPad").contains("iPad"))
        XCTAssertTrue(USBLink.wirelessDropHintLine(noun: "iPad").contains("USB cable"))
        XCTAssertTrue(USBLink.wirelessDropHintLine(noun: "iPhone").contains("iPhone"))
    }

    /// WirelessDropTracker tracks drops independently per device across operations, clears wireless counts
    /// once USB connects, and stays quiet for wired devices and Vision Pro.
    func testWirelessDropTrackerAcrossDevicesAndTransports() {
        let ipad = Device(name: "iPad", udid: "ipad-1", kind: .iPad)
        let iphone = Device(name: "iPhone", udid: "iphone-1", kind: .iPhone)
        let headset = Device(name: "Vision Pro", udid: "headset-1", kind: .headset)
        var tracker = WirelessDropTracker()

        func drop(_ d: Device, opID: UUID = UUID(), op: String, attempt: Int, phase: Device.DropEvent.Phase) -> Device.DropEvent {
            Device.DropEvent(operationID: opID, udid: d.udid, noun: d.noun, kind: d.kind, operation: op,
                             attempt: attempt, maxAttempts: 4, phase: phase)
        }

        // First wireless drop on iPad during a file listing: activeRetry set, below USB-hint threshold.
        let op1 = UUID()
        let e1 = drop(ipad, opID: op1, op: "a file listing", attempt: 1, phase: .retrying(nextAttempt: 2))
        let s1 = tracker.record(e1, usbLink: nil)
        XCTAssertEqual(s1.wirelessDrops, 1)
        XCTAssertEqual(s1.activeRetry, e1)
        XCTAssertFalse(tracker.shouldSuggestUSB(for: ipad, usbLink: nil))

        // Recovery clears activeRetry without incrementing or losing the action's drop count.
        let s2 = tracker.record(drop(ipad, opID: op1, op: "a file listing", attempt: 2, phase: .recovered(attempt: 2)), usbLink: nil)
        XCTAssertEqual(s2.wirelessDrops, 1)
        XCTAssertNil(s2.activeRetry)
        XCTAssertFalse(tracker.shouldSuggestUSB(for: ipad, usbLink: nil))

        // Second wireless drop later during app install: crosses threshold, USB hint turns on for iPad only.
        let op2 = UUID()
        let e2 = drop(ipad, opID: op2, op: "the install", attempt: 1, phase: .retrying(nextAttempt: 2))
        tracker.record(e2, usbLink: nil)
        XCTAssertEqual(tracker.state(for: ipad.udid).wirelessDrops, 2)
        XCTAssertTrue(tracker.shouldSuggestUSB(for: ipad, usbLink: nil))
        XCTAssertFalse(tracker.shouldSuggestUSB(for: iphone, usbLink: nil))

        // clearActiveRetries clears retry status while keeping wireless drop counts and hint state.
        tracker.clearActiveRetries(for: ipad.udid)
        XCTAssertNil(tracker.state(for: ipad.udid).activeRetry)
        XCTAssertEqual(tracker.state(for: ipad.udid).wirelessDrops, 2)
        XCTAssertTrue(tracker.shouldSuggestUSB(for: ipad, usbLink: nil))

        // Drops on an iPhone already plugged in via USB do not count as wireless drops or suggest USB.
        let op3 = UUID()
        tracker.record(drop(iphone, opID: op3, op: "a copy to the iPhone", attempt: 1, phase: .retrying(nextAttempt: 2)), usbLink: USBLink(speed: 3))
        tracker.record(drop(iphone, opID: op3, op: "a copy to the iPhone", attempt: 2, phase: .exhausted), usbLink: USBLink(speed: 3))
        XCTAssertEqual(tracker.state(for: iphone.udid).wirelessDrops, 0)
        XCTAssertNil(tracker.state(for: iphone.udid).activeRetry)
        XCTAssertFalse(tracker.shouldSuggestUSB(for: iphone, usbLink: USBLink(speed: 3)))
        XCTAssertFalse(tracker.shouldSuggestUSB(for: iphone, usbLink: nil))

        // Headset drops track activeRetry, never wireless USB hints.
        let opH = UUID()
        let h1 = drop(headset, opID: opH, op: "a file listing", attempt: 1, phase: .retrying(nextAttempt: 2))
        tracker.record(h1, usbLink: nil)
        XCTAssertEqual(tracker.state(for: headset.udid).activeRetry, h1)
        tracker.record(drop(headset, opID: opH, op: "a file listing", attempt: 4, phase: .exhausted), usbLink: nil)
        XCTAssertEqual(tracker.state(for: headset.udid).wirelessDrops, 0)
        XCTAssertNil(tracker.state(for: headset.udid).activeRetry)
        XCTAssertFalse(tracker.shouldSuggestUSB(for: headset, usbLink: nil))

        // Detecting USB on the iPad clears its wireless hint state and stays cleared if later unplugged.
        tracker.usbLinkChanged(USBLink(speed: 4), for: ipad.udid)
        XCTAssertFalse(tracker.shouldSuggestUSB(for: ipad, usbLink: USBLink(speed: 4)))
        XCTAssertEqual(tracker.state(for: ipad.udid).wirelessDrops, 0)
        XCTAssertFalse(tracker.shouldSuggestUSB(for: ipad, usbLink: nil))

        // Exhausted wireless drop on iPhone surfaces hint, then reset clears only iPhone.
        tracker.record(drop(iphone, op: "a copy to the iPhone", attempt: 1, phase: .exhausted), usbLink: nil)
        XCTAssertTrue(tracker.shouldSuggestUSB(for: iphone, usbLink: nil))
        tracker.reset(for: iphone.udid)
        XCTAssertFalse(tracker.shouldSuggestUSB(for: iphone, usbLink: nil))
    }

    /// Parallel devicectl operations (such as DeviceLogs.pull) keep independent retry entries by
    /// operationID, and StepRetryOverlay restores the step's original detail only after the last active
    /// retry clears without clobbering any newer pipeline detail.
    func testOverlappingRetriesAndStepRetryOverlay() {
        let ipad = Device(name: "iPad", udid: "ipad-par", kind: .iPad)
        var tracker = WirelessDropTracker()
        var overlay = StepRetryOverlay<String>()
        let opA = UUID(), opB = UUID()

        let retryA = Device.DropEvent(operationID: opA, udid: ipad.udid, noun: "iPad", kind: .iPad,
                                      operation: "a copy from the iPad", attempt: 1, maxAttempts: 4, phase: .retrying(nextAttempt: 2))
        let retryB = Device.DropEvent(operationID: opB, udid: ipad.udid, noun: "iPad", kind: .iPad,
                                      operation: "a copy from the iPad", attempt: 2, maxAttempts: 4, phase: .retrying(nextAttempt: 3))

        var detail: String? = "2 of 10 files"
        let s1 = tracker.record(retryA, usbLink: nil)
        if case .set(let updated) = overlay.sync(activeStep: "device", currentDetail: detail, activeRetryDetail: s1.activeRetry?.retryDetail) {
            detail = updated
        }
        XCTAssertEqual(detail, retryA.retryDetail)

        // Second overlapping fetch drops: saved original detail stays "2 of 10 files".
        let s2 = tracker.record(retryB, usbLink: nil)
        if case .set(let updated) = overlay.sync(activeStep: "device", currentDetail: detail, activeRetryDetail: s2.activeRetry?.retryDetail) {
            detail = updated
        }
        XCTAssertEqual(detail, retryB.retryDetail)

        // opA recovers while opB is still retrying: opB's retry text stays shown!
        let s3 = tracker.record(Device.DropEvent(operationID: opA, udid: ipad.udid, noun: "iPad", kind: .iPad,
                                                 operation: "a copy from the iPad", attempt: 2, maxAttempts: 4, phase: .recovered(attempt: 2)),
                                usbLink: nil)
        XCTAssertEqual(s3.activeRetries, [retryB])
        if case .set(let updated) = overlay.sync(activeStep: "device", currentDetail: detail, activeRetryDetail: s3.activeRetry?.retryDetail) {
            detail = updated
        }
        XCTAssertEqual(detail, retryB.retryDetail)

        // opB aborts (fatal error or cancel): activeRetries becomes empty and original detail restores.
        let s4 = tracker.record(Device.DropEvent(operationID: opB, udid: ipad.udid, noun: "iPad", kind: .iPad,
                                                 operation: "a copy from the iPad", attempt: 3, maxAttempts: 4, phase: .aborted),
                                usbLink: nil)
        XCTAssertTrue(s4.activeRetries.isEmpty)
        if case .set(let updated) = overlay.sync(activeStep: "device", currentDetail: detail, activeRetryDetail: s4.activeRetry?.retryDetail) {
            detail = updated
        }
        XCTAssertEqual(detail, "2 of 10 files")

        // If the pipeline updates the step detail while retrying, recovery must not clobber the newer detail.
        let opC = UUID()
        let retryC = Device.DropEvent(operationID: opC, udid: ipad.udid, noun: "iPad", kind: .iPad,
                                      operation: "a file listing", attempt: 1, maxAttempts: 4, phase: .retrying(nextAttempt: 2))
        let s5 = tracker.record(retryC, usbLink: nil)
        if case .set(let updated) = overlay.sync(activeStep: "files", currentDetail: "Comparing files.", activeRetryDetail: s5.activeRetry?.retryDetail) {
            detail = updated
        }
        XCTAssertEqual(detail, retryC.retryDetail)
        // Pipeline explicitly moves step to a newer message.
        detail = "Copying files…"
        overlay.stepUpdated("files")
        let s6 = tracker.record(Device.DropEvent(operationID: opC, udid: ipad.udid, noun: "iPad", kind: .iPad,
                                                 operation: "a file listing", attempt: 2, maxAttempts: 4, phase: .recovered(attempt: 2)),
                                usbLink: nil)
        XCTAssertNil(overlay.sync(activeStep: "files", currentDetail: detail, activeRetryDetail: s6.activeRetry?.retryDetail))
        XCTAssertEqual(detail, "Copying files…")

        // Out-of-order terminal delivery: a late .retrying arriving after .recovered or .exhausted
        // for the same operationID must never resurrect the finished operation or double-count drops.
        let opD = UUID()
        let beforeDrops = tracker.state(for: ipad.udid).wirelessDrops
        tracker.record(Device.DropEvent(operationID: opD, udid: ipad.udid, noun: "iPad", kind: .iPad,
                                        operation: "a file listing", attempt: 2, maxAttempts: 4, phase: .recovered(attempt: 2)),
                       usbLink: nil)
        let afterLate = tracker.record(Device.DropEvent(operationID: opD, udid: ipad.udid, noun: "iPad", kind: .iPad,
                                                        operation: "a file listing", attempt: 1, maxAttempts: 4, phase: .retrying(nextAttempt: 2)),
                                       usbLink: nil)
        XCTAssertTrue(afterLate.activeRetries.isEmpty)
        XCTAssertEqual(afterLate.wirelessDrops, beforeDrops)

        // Race between clearActiveRetries (when action catches an error on @MainActor) and a queued
        // .exhausted event on the FIFO stream: .exhausted must STILL be counted and set wirelessExhausted,
        // while a late .retrying for that cleared operation stays blocked.
        var raceTracker = WirelessDropTracker()
        let opE = UUID()
        raceTracker.record(Device.DropEvent(operationID: opE, udid: ipad.udid, noun: "iPad", kind: .iPad,
                                            operation: "the install", attempt: 1, maxAttempts: 2, phase: .retrying(nextAttempt: 2)),
                           usbLink: nil)
        raceTracker.clearActiveRetries(for: ipad.udid)
        XCTAssertFalse(raceTracker.shouldSuggestUSB(for: ipad, usbLink: nil))
        let afterExhausted = raceTracker.record(Device.DropEvent(operationID: opE, udid: ipad.udid, noun: "iPad", kind: .iPad,
                                                                 operation: "the install", attempt: 2, maxAttempts: 2, phase: .exhausted),
                                                usbLink: nil)
        XCTAssertTrue(afterExhausted.wirelessExhausted)
        XCTAssertEqual(afterExhausted.wirelessDrops, 2)
        XCTAssertTrue(raceTracker.shouldSuggestUSB(for: ipad, usbLink: nil))
        let afterLateRetry = raceTracker.record(Device.DropEvent(operationID: opE, udid: ipad.udid, noun: "iPad", kind: .iPad,
                                                                 operation: "the install", attempt: 1, maxAttempts: 2, phase: .retrying(nextAttempt: 2)),
                                                usbLink: nil)
        XCTAssertTrue(afterLateRetry.activeRetries.isEmpty)
        XCTAssertEqual(afterLateRetry.wirelessDrops, 2)
    }
}

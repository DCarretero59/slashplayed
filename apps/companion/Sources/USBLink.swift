import Foundation
import IOKit

/// The USB link an iPad or iPhone has to this Mac, from IOKit, for the main window's cable line. A copy of
/// game files runs at the link's speed: the rc9 run copied Classic Era (33.26 GB) to the iPhone 16 Pro in
/// 17 minutes, ~32 MB/s, over the USB 2 cable that comes in the box (IOKit's Device Speed 2), though the
/// iPhone does 10 Gbit/s with a USB 3 cable. Nothing here is logged but the speed.
struct USBLink: Equatable, Sendable {
    /// IOUSBHostDevice's "Device Speed": 0 low, 1 full, 2 high (USB 2, 480 Mbit/s), 3 SuperSpeed (USB 3,
    /// 5 Gbit/s), 4 and up SuperSpeed+ (10 Gbit/s and more; a T7 SSD on the main Mac reads 4).
    let speed: Int

    /// USB 2 or slower: what a USB 3 cable would beat several times over.
    var isUSB2: Bool { speed <= 2 }

    /// For the log: "USB 2 (480 Mbit/s)".
    var text: String {
        switch speed {
        case ...0: "USB 1 (1.5 Mbit/s)"
        case 1: "USB 1 (12 Mbit/s)"
        case 2: "USB 2 (480 Mbit/s)"
        case 3: "USB 3 (5 Gbit/s)"
        default: "USB 3 (10 Gbit/s or more)"
        }
    }

    /// The device's link now, nil when it isn't on USB (the headset, or an iPad or iPhone over Wi-Fi).
    /// A plain IOKit registry read, a millisecond or so, so the 15 s device check can afford it, and a
    /// running copy every few seconds.
    static func now(udid: String) -> USBLink? {
        link(udid: udid, in: usbDevices())
    }

    /// The link of the device whose USB serial number is `udid`: an iPad's or iPhone's is its UDID without
    /// the dash (checked on the iPhone 16 Pro; a 40-digit UDID has none to drop).
    static func link(udid: String, in devices: [(serial: String, speed: Int)]) -> USBLink? {
        let serial = udid.replacingOccurrences(of: "-", with: "").uppercased()
        guard !serial.isEmpty, let d = devices.first(where: { $0.serial.uppercased() == serial }) else { return nil }
        return USBLink(speed: d.speed)
    }

    /// Whether the device can do USB 3 with a USB 3 cable, by model (productType), so the line isn't shown
    /// to a device that can't do better. Every iPad the client supports but the iPad (A16) can (USB 3 up to
    /// 10 Gbit/s on the Airs and the A17 Pro mini, Thunderbolt on the Pros), and so can the Pro iPhones from the 15 Pro on, numbered N,1 and N,2
    /// (iPhone16,1 and 16,2, 17,1 and 17,2, 18,1 and 18,2). The iPad (A16) and the other iPhones the client
    /// supports (the 14 Pro, 14 Pro Max, 15, 15 Plus, 16, 16 Plus, 16e, 17, and Air) are USB 2 only. The headset has no USB to copy over. False for an
    /// unknown model: better no line than a wrong one.
    static func supportsUSB3(kind: Device.Kind, model: String?) -> Bool {
        guard let model else { return false }
        switch kind {
        case .headset:
            return false
        case .iPad:
            return model.hasPrefix("iPad") && Device.isSupportedIPad(model: model) && !["iPad15,7", "iPad15,8"].contains(model)
        case .iPhone:
            guard let m = model.firstMatch(of: /^iPhone(\d+),(\d+)$/), let major = Int(m.1), let minor = Int(m.2) else { return false }
            return major >= 16 && minor <= 2
        }
    }

    /// Whether to say "This cable is USB 2": the device copies game files from this Mac (`copying`), is on
    /// USB at USB 2 speed or less, and could do USB 3. A copy measured (`copyRate`, bytes/s) faster than
    /// USB 2 can carry has the last word over a link reading: the line must never sit over a 277 MB/s
    /// copy, as it did in a dev build on 2026-10-28.
    static func slowCable(_ link: USBLink?, kind: Device.Kind, model: String?, copying: Bool, copyRate: Double? = nil) -> Bool {
        guard copying, let link else { return false }
        if let copyRate, copyRate > usb2Rate { return false }
        return link.isUSB2 && supportsUSB3(kind: kind, model: model)
    }

    /// About the most a copy gets through USB 2 (480 Mbit/s on the wire, ~35 MB/s measured in the rc9 run).
    static let usb2Rate = 40e6

    /// What the main window and a copy's progress say about it.
    static let slowCableLine = "This cable is USB 2; a USB 3 cable copies game files several times faster."

    /// How many wireless drops on an iPad or iPhone before the companion suggests plugging in a USB cable:
    /// one transient drop that recovers on its own stays quiet; repeated drops (or an exhausted call) show
    /// the hint.
    static let wirelessDropHintThreshold = 2

    /// Whether to suggest connecting a USB cable after wireless drops: only an iPad or iPhone (the headset
    /// has no USB data link), not currently on USB (`link == nil`), once drops have repeated or exhausted a
    /// call. Plugging in a USB cable hides the hint once the companion detects the USB link.
    static func shouldSuggestUSB(_ link: USBLink?, kind: Device.Kind, wirelessDrops: Int, exhausted: Bool = false) -> Bool {
        guard kind != .headset, link == nil else { return false }
        return exhausted || wirelessDrops >= wirelessDropHintThreshold
    }

    /// Non-intrusive main-window and setup hint when an iPad or iPhone drops repeatedly over Wi-Fi.
    static func wirelessDropHintLine(noun: String) -> String {
        "The \(noun)'s Wi-Fi connection keeps dropping; connect it with a USB cable for faster, uninterrupted transfers."
    }

    /// Every USB device's serial number and speed, from IOKit's IOUSBHostDevice entries.
    private static func usbDevices() -> [(serial: String, speed: Int)] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var devices: [(serial: String, speed: Int)] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            guard let serial = property("USB Serial Number") as? String,
                  let speed = (property("Device Speed") as? NSNumber)?.intValue else { continue }
            devices.append((serial, speed))
        }
        return devices
    }
}

/// Tracks transient devicectl drops per device across file listings, app installs, launches, and copies
/// so repeated Wi-Fi drops on an iPad or iPhone surface a USB cable hint without bleeding state across
/// devices, and tracks overlapping retry operations by `operationID` so parallel calls don't clobber each
/// other's retry status.
struct WirelessDropTracker: Equatable, Sendable {
    struct State: Equatable, Sendable {
        /// Drops observed on a wireless iPad or iPhone during the current or last action.
        var wirelessDrops = 0
        /// Whether any wireless call exhausted all retries during the current or last action.
        var wirelessExhausted = false
        /// Operations currently waiting to retry, ordered by most recent update.
        var activeRetries: [Device.DropEvent] = []
        /// Operations that have reached a terminal phase or were cleared when an action ended, preventing
        /// any late out-of-order `.retrying` event from resurrecting them into `activeRetries`.
        var blockedRetryOperations: Set<UUID> = []
        /// Operations whose `.exhausted` event has already been counted, kept separate from
        /// `blockedRetryOperations` so `clearActiveRetries` at action end never drops a queued `.exhausted`.
        var countedExhaustedOperations: Set<UUID> = []
        /// The most recently updated active retry for this device, if any.
        var activeRetry: Device.DropEvent? { activeRetries.last }
    }

    private(set) var states: [String: State] = [:]

    /// Records a drop lifecycle event for `event.udid`. `usbLink` is the live USB link for that device at
    /// the time of the event (nil means wireless). Recovery and post-drop aborts remove only the matching
    /// `operationID` without counting as another drop. A late `.retrying` for an already-finished or
    /// cleared `operationID` is ignored so terminal operations cannot be resurrected out of order.
    @discardableResult
    mutating func record(_ event: Device.DropEvent, usbLink: USBLink?) -> State {
        var state = states[event.udid] ?? State()
        switch event.phase {
        case .retrying:
            guard !state.blockedRetryOperations.contains(event.operationID) else {
                states[event.udid] = state
                return state
            }
            if event.kind != .headset && usbLink == nil {
                state.wirelessDrops += 1
            }
            state.activeRetries.removeAll { $0.operationID == event.operationID }
            state.activeRetries.append(event)
        case .recovered, .aborted:
            state.blockedRetryOperations.insert(event.operationID)
            state.activeRetries.removeAll { $0.operationID == event.operationID }
        case .exhausted:
            state.blockedRetryOperations.insert(event.operationID)
            if state.countedExhaustedOperations.insert(event.operationID).inserted,
               event.kind != .headset && usbLink == nil {
                state.wirelessDrops += 1
                state.wirelessExhausted = true
            }
            state.activeRetries.removeAll { $0.operationID == event.operationID }
        }
        states[event.udid] = state
        return state
    }

    /// Clears all active retry entries (e.g., when an action ends or is cancelled) while keeping the
    /// action's wireless drop count so the USB hint remains visible until USB connects or a new action starts.
    mutating func clearActiveRetries(for udid: String) {
        guard var state = states[udid] else { return }
        for entry in state.activeRetries { state.blockedRetryOperations.insert(entry.operationID) }
        state.activeRetries.removeAll()
        states[udid] = state
    }

    /// Called when a device's USB link changes: detecting a USB cable clears prior wireless drop counts
    /// so the USB hint disappears and starts fresh if the cable is later unplugged.
    mutating func usbLinkChanged(_ link: USBLink?, for udid: String) {
        guard link != nil else { return }
        states[udid]?.wirelessDrops = 0
        states[udid]?.wirelessExhausted = false
    }

    /// Resets tracking for `udid` at the start of a new action or launch retry.
    mutating func reset(for udid: String) {
        states[udid] = nil
    }

    func state(for udid: String) -> State {
        states[udid] ?? State()
    }

    /// Whether the companion should show the USB cable hint for `device` given its current `usbLink`.
    func shouldSuggestUSB(for device: Device, usbLink: USBLink?) -> Bool {
        let s = state(for: device.udid)
        return USBLink.shouldSuggestUSB(usbLink, kind: device.kind,
                                        wirelessDrops: s.wirelessDrops, exhausted: s.wirelessExhausted)
    }
}

/// Temporarily overlays an active step's detail with retry status while one or more devicectl calls are
/// retrying drops, restoring the step's original detail once the last active retry clears without
/// clobbering any newer detail written by the pipeline.
struct StepRetryOverlay<StepID: Equatable>: Equatable {
    enum Update: Equatable {
        case set(String?)
    }

    private(set) var step: StepID?
    private(set) var savedDetail: String?
    private(set) var shownDetail: String?

    /// Reconciles `activeStep` with the device's current `activeRetryDetail`. Returns `.set(newDetail)`
    /// when the caller should update the step's detail, or `nil` when no change should be made.
    mutating func sync(activeStep: StepID, currentDetail: String?, activeRetryDetail: String?) -> Update? {
        if let retryText = activeRetryDetail {
            if step != activeStep {
                step = activeStep
                savedDetail = currentDetail
            }
            shownDetail = retryText
            return .set(retryText)
        }
        guard step == activeStep else {
            clear()
            return nil
        }
        let shouldRestore = currentDetail == shownDetail
        let restore = savedDetail
        clear()
        return shouldRestore ? .set(restore) : nil
    }

    /// Drops saved state when the pipeline explicitly updates `id`'s state or detail.
    mutating func stepUpdated(_ id: StepID) {
        if step == id { clear() }
    }

    mutating func clear() {
        step = nil
        savedDetail = nil
        shownDetail = nil
    }
}

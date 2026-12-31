// The app's Settings: a sheet with Done over the start screen (spstart.m opens it from its gear), stock dark
// inset-grouped, in SwiftUI. The launcher has no SwiftUI App: UIKit runs as a coroutine the launcher pumps
// by hand (spuikit.m), so the sheet is a UIHostingController the start screen presents, behind a C entry
// point (sp_settings_sheet, spswift.h). Its logic stays in Objective-C, called through spswift.h: the
// sign-in's keychain (splogin.m), and each game's build and reset (launcher.m). The sheet reads them again after every change (`Settings.reload`): no state of its own but
// whether the email shows and where it's navigated to.
//
// Battle.net: whether a sign-in is saved, Show Email, Forget My Sign-In, or Sign In…. Signing: until when the
// app opens (sp_profile_expiry_details), Forget Apple Token whenever a token is saved, and Sign In to Apple…,
// the launcher's own sign-in for one (spapple.m), when there is no usable token (missing, refused by Apple,
// expired, or expiring before the next renewal window), with footer guidance shared with the start screen's
// signing badge (spstartstatus.swift). The email is the one
// value shown, only on a tap (no Face ID, Optic ID, or passcode: it's the person's own device), and only
// until the app goes to the background, the sheet closes, or a game starts (sp_settings_hide_email). The
// forget acts at the tap, after an alert whose default is Cancel. Display: the backing scale (sp_scale),
// and on iPad and iPhone the frame-rate cap (sp_fps_cap), opt-in Thermal Saver (sp_thermal_saver), and
// opt-in Performance Overlay (sp_perf_hud). Then a section per game (the start screen's, in its order):
// the build it starts with and where its client came
// from (spsource-<flavor>: from the Mac, or updated or installed on this device), its region (a picker for every game, sp_game_set_region: Follow Mac
// or Automatic, its region without a pick, first, then the regions), its WoW Account (splogin.m's, for a Battle.net
// login with several), Gamepad Mode and Graphics Preset (spconfig.m's WTF/Config.wtf controls, for an
// installed game), Addons (spaddonsscreen.swift's pages, for an installed game), Open in Files,
// and Reset Game Settings (after its alert). About: the app's version and
// Acknowledgements, the licenses of what the app ships.
import SwiftUI
import UIKit

private func say(_ s: String) { sp_launch_say("start: " + s) }

// Display > Scale's key, read by the AppKit shim (spwindow.m's sp_scale_now, which has the same literal).
private let scaleKey = "sp_scale"

// 0 (Automatic: removes the key), 1, or 2. It applies from the next game started, from here or the home
// screen: the shim reads it after $SP_SCALE (run.sh's dev override), and through it the launcher's 50%
// render-scale seed on an iPhone.
private func setScale(_ scale: Int) {
    if scale == 1 || scale == 2 { UserDefaults.standard.set(scale, forKey: scaleKey) }
    else { UserDefaults.standard.removeObject(forKey: scaleKey) }
    say("display scale: " + (scale == 1 || scale == 2 ? "\(scale)x" : "Automatic"))
}

#if !os(visionOS)
// Display > Frame Rate, Thermal Saver, and Performance Overlay keys, read by the AppKit shim
// (shims/appkit/spthermal.m and shims/appkit/sphud.m).
private let fpsCapKey = SP_FPS_CAP_KEY
private let thermalSaverKey = SP_THERMAL_SAVER_KEY
private let perfHudKey = SP_PERF_HUD_KEY

// 0 (Unlimited: removes the key), SP_FPS_CAP_AUTO (Automatic on 120 Hz iPhone), 60, 40, or 30 fps.
// Applies from the next game started.
private func setFrameRateCap(_ fps: Int) {
    let cap = Int(sp_thermal_normalize_fps_cap(Int64(fps)))
    if cap != 0 { UserDefaults.standard.set(cap, forKey: fpsCapKey) }
    else { UserDefaults.standard.removeObject(forKey: fpsCapKey) }
    let label = cap == Int(SP_FPS_CAP_AUTO) ? "Automatic" : (cap > 0 ? "\(cap) fps" : "Unlimited")
    say("display frame rate: " + label)
}

// Effective Core Animation cadence ceiling in Hz, matching spthermal.m. Prefers the hosting window's
// scene, then the foreground-active key-window scene, so an iPad driving an external monitor picks the
// screen actually showing Settings.
private func effectiveDisplayHz(for host: UIViewController?) -> Int {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = host?.viewIfLoaded?.window?.windowScene
        ?? scenes.first { $0.activationState == .foregroundActive && $0.windows.contains(where: \.isKeyWindow) }
        ?? scenes.first { $0.activationState == .foregroundActive }
        ?? scenes.first
    let rawHz = scene?.screen.maximumFramesPerSecond ?? 60
    let isPhone: Int32 = UIDevice.current.userInterfaceIdiom == .phone ? 1 : 0
    let highRefresh: Int32 = (Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool == true) ? 1 : 0
    return Int(sp_thermal_effective_display_hz(Int32(clamping: rawHz), isPhone, highRefresh))
}

// Opt-in Thermal Saver: steps presentation cadence down when the thermal state reaches serious or critical.
private func setThermalSaver(_ on: Bool) {
    if on { UserDefaults.standard.set(true, forKey: thermalSaverKey) }
    else { UserDefaults.standard.removeObject(forKey: thermalSaverKey) }
    say("display thermal saver: " + (on ? "on" : "off"))
}

// Opt-in Performance Overlay: compact pill at the top of the screen showing live FPS, active cap, memory, and thermal state.
private func setPerfHud(_ on: Bool) {
    if on { UserDefaults.standard.set(true, forKey: perfHudKey) }
    else { UserDefaults.standard.removeObject(forKey: perfHudKey) }
    say("display performance overlay: " + (on ? "on" : "off"))
}

// Refresh-rate-filtered Frame Rate presets shared with the in-game quick controls (spthermal.h).
private func frameRateCapOptions(displayMaxHz: Int, currentCap: Int) -> [Int] {
    let isPhone: Int32 = UIDevice.current.userInterfaceIdiom == .phone ? 1 : 0
    var raw = [Int32](repeating: 0, count: Int(SP_THERMAL_MAX_CAP_OPTIONS))
    let count = Int(sp_thermal_cap_options(Int32(clamping: displayMaxHz), isPhone, Int64(currentCap), &raw, Int32(raw.count)))
    return raw.prefix(count).map(Int.init)
}
#endif

// Touch > Click With's key, read by the AppKit shim (spevent.m's sp_chord_resolve, which has the same
// literal): whether a two- or three-finger press clicks where the rightmost finger is, not the leftmost.
private let chordRightFingerKey = "sp_chord_right_finger"
// Touch > Touch Response's key, read by spevent.m's sp_chord_window: "standard" (50 ms), "responsive"
// (25 ms + early drag resolution), or "instant" (0 ms synchronous resolution).
private let touchResponseKey = "sp_touch_response"

private func setChordRightFinger(_ right: Bool) {
    if right { UserDefaults.standard.set(true, forKey: chordRightFingerKey) }
    else { UserDefaults.standard.removeObject(forKey: chordRightFingerKey) }
    say("touch: click with " + (right ? "right" : "left") + " finger")
}

private func setTouchResponse(_ mode: String) {
    if mode == "responsive" || mode == "instant" { UserDefaults.standard.set(mode, forKey: touchResponseKey) }
    else { UserDefaults.standard.removeObject(forKey: touchResponseKey) }
    say("touch: response " + mode)
}

// The license files in the app's licenses/ (apps/client/build.sh, the companion's ClientAssembly), by name,
// in this order; one this doesn't know comes last, under its file name.
struct License: Hashable {
    let path: String, name: String
    static func all() -> [License] {
        let dir = (Bundle.main.bundlePath as NSString).appendingPathComponent("licenses")
        let known = [("idevice.txt", "idevice"), ("rust-std.html", "Rust Standard Library"),
                     ("spapple.txt", "isideload"), ("goodmountain.txt", "Goodmountain")]
        var files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted()
        var list: [License] = []
        for (file, name) in known where files.contains(file) {
            list.append(License(path: (dir as NSString).appendingPathComponent(file), name: name))
            files.removeAll { $0 == file }
        }
        list += files.map { License(path: (dir as NSString).appendingPathComponent($0), name: ($0 as NSString).deletingPathExtension) }
        return list
    }
}

// What the sheet's pages are: the list of licenses, or one license's text.
// A game's Addons page and its catalog (spaddonsscreen.swift) are pages too, by flavor.
enum Page: Hashable { case acknowledgements, license(License), addons(String), browse(String) }

// The confirmations, each with Cancel as its default.
enum Confirmation: Identifiable {
    case forgetSignIn, forgetAppleToken, reset(String)
    var id: String {
        switch self {
        case .forgetSignIn: "forget-signin"
        case .forgetAppleToken: "forget-apple-token"
        case .reset(let flavor): "reset-" + flavor
        }
    }
}

// What's true now, read once per reload (the build reads files, and SwiftUI may ask for the body often).
struct Snapshot {
    // `installed`: the device has it (sp_game_has_image: its client, or game data whose client its next start
    // gets, `version` nil); `source`: where its client came from (sp_game_build).
    // `region`: its code and where it came from (sp_game_region_now's Source: picked, mac, or device);
    // `fallback`: its region without a pick, and `mac` whether that's the Mac's.
    struct Game {
        let flavor: String, name: String, version: String?, source: String?, installed: Bool
        let region: String, regionSource: String, fallback: String, mac: Bool
        let account: String?  // its WoW account (sp_game_account), nil for none: the game asks
        let gamepadMode: Bool  // WTF/Config.wtf GamePadEnable (spconfig.m), read without writing
        let graphicsPreset: SPGraphicsPreset  // WTF/Config.wtf graphics preset match (spconfig.m)
        let upscalingStatus: SPUpscalingStatus  // WTF/Config.wtf RenderScale/FSR status (spconfig.m)
        let upscalingScale: Double  // Effective RenderScale (1.0 when omitted, -1 if malformed)
        let fastLoadingMode: String  // "auto" (cellular), "on", or "off" (sp_game_fast_loading_mode)
        let preferIPv6: Bool   // WTF/Config.wtf useIPv6 == "1" (spconfig.m)
        let configReadProblem: String?  // non-nil if WTF/Config.wtf couldn't be read (e.g. symlink)
        var picked: Bool { regionSource == "picked" }
        var upscalingToggleable: Bool { upscalingStatus != .lowerPreset && upscalingStatus != .lowerInGame }
        var upscalingNote: String? { sp_config_upscaling_note(upscalingStatus, graphicsPreset, upscalingScale) }
    }
    var saved = false
    var signedUntil: Date?  // when the app stops opening, unless it's renewed (sp_profile_expiry_details)
    // Signing guidance and token actions, sharing SPStartScreenStatus's renewal outcome with the start screen.
    var signing = SPStartScreenStatus.formatSigningSettings(
        signingExpiry: nil,
        appleTokenExpiry: nil,
        needsAppleSignIn: false,
        lastRenewalFailed: false,
        certificateLimitsExpiry: false
    )
    var certificateGone = false
    var vpnAlways = false
    var scale = 0
    #if !os(visionOS)
    var fpsCap = 0
    var thermalSaver = false
    var perfHud = false
    var displayMaxHz = 60
    #endif
    var chordRightFinger = false
    var touchResponse = "standard"
    var games: [Game] = []
    var version = "Unknown"
}

final class Settings: ObservableObject {
    let flavors: [String]
    @Published var now = Snapshot()
    @Published var email: String?  // while shown; nil hides it
    @Published var path: [Page] = []
    @Published var confirmation: Confirmation?
    @Published var configErrorByFlavor: [String: String] = [:]
    weak var host: UIViewController?
    var scrollTo: ((String) -> Void)?  // set by the list once it's up
    var drill: String?
    // Each game's Addons pages' state, made when one first opens and kept while the sheet's up.
    private var addonsByFlavor: [String: Addons] = [:]
    private var lastActiveReloadUptime: TimeInterval = 0
    private var cachedSigning: (expiry: Date?, tokenExpiry: Date?, needsSignIn: Bool,
                                renewFailed: Bool, certLimits: Bool)?
    private var signingTimer: Timer?
    private var isForegroundActive = true
    private var isVisible = false

    // The sheet that's up, for sp_settings_hide_email.
    static weak var shown: Settings?

    init(flavors: [String], drill: String?) {
        self.flavors = flavors
        self.drill = drill
        self.isForegroundActive = UIApplication.shared.applicationState == .active
        reload()
        // The email hides when the app leaves the foreground (the app switcher's snapshot included), and
        // any foreground signing-expiry timer pauses on deactivation or backgrounding.
        for name in [UIApplication.didEnterBackgroundNotification, UIScene.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(handleDidEnterBackground), name: name, object: nil)
        }
        for name in [UIApplication.willResignActiveNotification, UIScene.willDeactivateNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(handleWillResignActive), name: name, object: nil)
        }
        // Re-check signing and token validity when returning to the foreground while the sheet stays open.
        for name in [UIApplication.didBecomeActiveNotification, UIScene.didActivateNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(handleDidBecomeActive), name: name, object: nil)
        }
        // Reload when returning from another app (such as Open in Files) so edits or fixes to WTF/Config.wtf
        // show up immediately and stale write errors clear.
        for name in [UIApplication.willEnterForegroundNotification, UIScene.willEnterForegroundNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(refreshOnForeground), name: name, object: nil)
        }
    }

    deinit {
        signingTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    func reload() {
        var s = Snapshot()
        s.saved = sp_login_saved()
        if !s.saved { email = nil }
        var certLimits = ObjCBool(false)
        let signedUntil = sp_profile_expiry_details(nil, &certLimits)
        let tokenExpiry = sp_apple_token_expiry()
        let needsSignIn = sp_profiles_need_signin()
        let renewFailed = sp_profiles_renew_failed()
        s.certificateGone = sp_profiles_certificate_gone()
        s.vpnAlways = sp_vpn_always()
        let nowDate = Date()
        cachedSigning = (expiry: signedUntil, tokenExpiry: tokenExpiry, needsSignIn: needsSignIn,
                         renewFailed: renewFailed, certLimits: certLimits.boolValue || s.certificateGone)
        s.signedUntil = signedUntil
        s.signing = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: signedUntil,
            now: nowDate,
            appleTokenExpiry: tokenExpiry,
            needsAppleSignIn: needsSignIn,
            lastRenewalFailed: renewFailed,
            certificateLimitsExpiry: certLimits.boolValue || s.certificateGone
        )
        let scale = UserDefaults.standard.integer(forKey: scaleKey)
        s.scale = scale == 1 || scale == 2 ? scale : 0
        #if !os(visionOS)
        s.displayMaxHz = effectiveDisplayHz(for: host)
        let rawCap = Int(sp_thermal_normalize_fps_cap(Int64(UserDefaults.standard.integer(forKey: fpsCapKey))))
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        // Automatic is only offered on 120 Hz ProMotion iPhones; a saved Automatic elsewhere acts as Unlimited.
        s.fpsCap = (rawCap == Int(SP_FPS_CAP_AUTO) && !(isPhone && s.displayMaxHz >= 120)) ? 0 : rawCap
        s.thermalSaver = UserDefaults.standard.bool(forKey: thermalSaverKey)
        s.perfHud = UserDefaults.standard.bool(forKey: perfHudKey)
        #endif
        s.chordRightFinger = UserDefaults.standard.bool(forKey: chordRightFingerKey)
        let resp = UserDefaults.standard.string(forKey: touchResponseKey) ?? "standard"
        s.touchResponse = (resp == "responsive" || resp == "instant") ? resp : "standard"
        s.games = flavors.map { flavor in
            var source: NSString?
            let version = sp_game_build(flavor, &source)?["Version"]
            let region = sp_game_region_now(flavor)
            let installed = sp_game_has_image(flavor)
            var gamepad: ObjCBool = false
            var preset: SPGraphicsPreset = .custom
            var upscalingStatus: SPUpscalingStatus = .off
            var upscalingScale: Double = 1.0
            var fastLoading: ObjCBool = false
            var ipv6: ObjCBool = false
            var configProblem = installed ? sp_game_config_read(flavor, &gamepad, &preset) : nil
            if installed && configProblem == nil {
                configProblem = sp_game_upscaling_read(flavor, &upscalingStatus, &upscalingScale)
            }
            if installed && configProblem == nil {
                configProblem = sp_game_network_read(flavor, &fastLoading, &ipv6)
            }
            return .init(flavor: flavor, name: sp_flavor_name(flavor), version: version, source: source as String?,
                         installed: installed, region: region["Region"] ?? "us",
                         regionSource: region["Source"] ?? "device", fallback: region["Default"] ?? "us", mac: region["Mac"] != nil,
                         account: sp_game_account(flavor), gamepadMode: gamepad.boolValue,
                         graphicsPreset: preset, upscalingStatus: upscalingStatus, upscalingScale: upscalingScale,
                         fastLoadingMode: sp_game_fast_loading_mode(flavor, fastLoading.boolValue),
                         preferIPv6: ipv6.boolValue, configReadProblem: configProblem)
        }
        s.version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
        now = s
        scheduleSigningRefresh(now: nowDate)
    }

    func setVisible(_ visible: Bool) {
        isVisible = visible
        if visible {
            isForegroundActive = UIApplication.shared.applicationState == .active
            if isForegroundActive {
                refreshCachedSigning()
            }
        } else {
            signingTimer?.invalidate()
            signingTimer = nil
        }
    }

    private func refreshCachedSigning() {
        signingTimer?.invalidate()
        signingTimer = nil
        guard let cached = cachedSigning else { return }
        let nowDate = Date()
        let nextSigning = SPStartScreenStatus.formatSigningSettings(
            signingExpiry: cached.expiry,
            now: nowDate,
            appleTokenExpiry: cached.tokenExpiry,
            needsAppleSignIn: cached.needsSignIn,
            lastRenewalFailed: cached.renewFailed,
            certificateLimitsExpiry: cached.certLimits
        )
        if now.signing != nextSigning {
            var updated = now
            updated.signing = nextSigning
            now = updated
        }
        scheduleSigningRefresh(now: nowDate)
    }

    private func scheduleSigningRefresh(now nowDate: Date) {
        signingTimer?.invalidate()
        signingTimer = nil
        guard isVisible, isForegroundActive, let cached = cachedSigning,
              let delay = SPStartScreenStatus.nextSigningSettingsRefreshDelay(
                  signingExpiry: cached.expiry,
                  now: nowDate,
                  appleTokenExpiry: cached.tokenExpiry
              ) else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.isVisible, self.isForegroundActive else { return }
            self.refreshCachedSigning()
        }
        timer.tolerance = min(1.0, delay * 0.1)
        signingTimer = timer
    }

    // ---- the actions

    // `region` "" deletes the pick: the game follows the Mac, or the device's region, again.
    func setRegion(_ flavor: String, _ region: String) {
        say(sp_game_set_region(flavor, region))
        reload()
    }

    // `name` "" removes the choice. What's wrong with it, for the field, or nil once it's saved.
    func setAccount(_ flavor: String, _ name: String) -> String? {
        let problem = sp_game_account_set(flavor, name)
        reload()
        return problem
    }

    // Per-game WTF/Config.wtf Gamepad Mode toggle (SET GamePadEnable "1" / "0").
    func setGamepadMode(_ flavor: String, _ enabled: Bool) {
        configErrorByFlavor[flavor] = sp_game_set_gamepad(flavor, enabled)
        reload()
    }

    // Per-game WTF/Config.wtf Graphics Preset picker; .custom leaves Config.wtf untouched.
    func setGraphicsPreset(_ flavor: String, _ preset: SPGraphicsPreset) {
        guard preset != .custom else { return }
        configErrorByFlavor[flavor] = sp_game_set_graphics_preset(flavor, preset)
        reload()
    }

    // Per-game WTF/Config.wtf optional FSR 1.0 Upscaling toggle (85% render scale, off by default).
    func setUpscaling(_ flavor: String, _ enabled: Bool) {
        configErrorByFlavor[flavor] = sp_game_set_upscaling(flavor, enabled)
        reload()
    }

    // Per-game Fast Loading mode ("auto" on cellular/hotspot, "on", or "off").
    func setFastLoadingMode(_ flavor: String, _ mode: String) {
        configErrorByFlavor[flavor] = sp_game_set_fast_loading_mode(flavor, mode)
        reload()
    }

    // Per-game WTF/Config.wtf Prefer IPv6 toggle (SET useIPv6 "1" / "0").
    func setPreferIPv6(_ flavor: String, _ enabled: Bool) {
        configErrorByFlavor[flavor] = sp_game_set_ipv6(flavor, enabled)
        reload()
    }

    // Read here, at the tap, and kept only while it shows. Never logged.
    func showEmail() { email = sp_login_email() }

    @objc func hideEmail() { if email != nil { email = nil } }

    @objc func refreshOnForeground() {
        configErrorByFlavor.removeAll()
        reload()
    }

    @objc private func handleWillResignActive() {
        isForegroundActive = false
        lastActiveReloadUptime = 0
        signingTimer?.invalidate()
        signingTimer = nil
    }

    @objc private func handleDidEnterBackground() {
        handleWillResignActive()
        hideEmail()
    }

    @objc private func handleDidBecomeActive() {
        isForegroundActive = true
        guard isVisible, host?.viewIfLoaded?.window != nil else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        if uptime - lastActiveReloadUptime < 0.25 { return }
        lastActiveReloadUptime = uptime
        reload()
    }

    func close() { host?.presentingViewController?.dismiss(animated: true) }

    func addons(_ flavor: String) -> Addons {
        if let a = addonsByFlavor[flavor] { return a }
        let a = Addons(flavor: flavor)
        addonsByFlavor[flavor] = a
        return a
    }

    func signIn() {
        host?.present(sp_login_screen { [weak self] _ in self?.reload() }, animated: true)
    }

    // Sign In to Apple…: spapple.m's sign-in, full screen over the sheet.
    func appleSignIn() {
        host?.present(sp_apple_signin { [weak self] _ in self?.reload() }, animated: true)
    }

    func clearVPNAlways() {
        sp_vpn_clear_always()
        reload()
    }

    func confirm(_ c: Confirmation) {
        switch c {
        case .forgetSignIn:
            _ = sp_login_forget()
            email = nil
        case .forgetAppleToken:
            say(sp_apple_token_forget())
        case .reset(let flavor):
            configErrorByFlavor[flavor] = nil
            say(sp_game_reset(flavor))
        }
        reload()
    }

    // The game's folder, Documents/_<flavor>_/, in the Files app (Info.plist's LSSupportsOpeningDocumentsInPlace
    // shows Documents/ there): its shareddocuments:// URL is the folder's path. Before the game's first start
    // there's no folder yet, so Files opens at the app's Documents/.
    func openInFiles(_ flavor: String) {
        let documents = (NSHomeDirectory() as NSString).appendingPathComponent("Documents")
        var folder = (documents as NSString).appendingPathComponent("_\(flavor)_")
        var directory: ObjCBool = false
        if !FileManager.default.fileExists(atPath: folder, isDirectory: &directory) || !directory.boolValue { folder = documents }
        var url = URLComponents()
        url.scheme = "shareddocuments"
        url.path = folder
        guard let target = url.url else { return }
        UIApplication.shared.open(target) { opened in
            say("open in files \(flavor): \((folder as NSString).lastPathComponent) \(opened ? "opened" : "refused")")
        }
    }

    // Pages the drill opens open without animating.
    private func push(_ pages: [Page]) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { path = pages }
    }

    // The drill's states: `settings` (the sheet as it opens), `signing`, `display`, `games`, and `about`
    // (scrolled to that section, or the first game's), `sign-in` (Sign In…'s screen), `sign-in-launch`
    // (the sign-in screen as a launch with no saved sign-in shows it, full screen; it saves nothing),
    // `vpn`, `vpn-other`, `vpn-refused`, `vpn-wireguard`, `vpn-wireguard-refused`, `vpn-own`, `vpn-own-refused`, `vpn-choice`, `pair`,
    // and `pair-code` (the VPN wait's, with LocalDevVPN installed, as without it, and on cellular data, then as a
    // device with its WireGuard tunnel has them, then a paid team's app with its own VPN, off, refused, and asking with another VPN on, and the pairing screen's, the last asking for the code; they do nothing but the share), `acknowledgements` (its
    // page), `license-<file>` (one license's text, e.g. license-rust-std), and `alert-forget-signin`,
    // `apple-sign-in` (Sign In to Apple…'s screen: a real sign-in, as a tap's is), `apple-sign-in-code`,
    // `apple-sign-in-texts`, `apple-sign-in-busy`, `apple-sign-in-refused`, and `apple-sign-in-done` (its 2FA step,
    // by device and by text with made-up numbers, its wait for a busy Apple, its next try after Apple refused the
    // device identity, and its end; they sign nothing in), `alert-forget-apple-token`, and `alert-reset` (the
    // confirmations, the last for the first game, shown
    // whatever's saved, so they can be screenshotted without a credential; Cancel is what a drill expects to
    // be tapped, if anything). `reset-<flavor>` is Reset's Reset tapped: it resets that game's settings with
    // no alert, so a test can check what it deletes and the next start's seeding. `scale-<0|1|2>` picks that
    // Display > Scale (0 is Automatic), `fps-<0|auto|60|40|30>` picks Frame Rate (iOS/iPadOS),
    // `thermal-saver-<0|1>` toggles Thermal Saver (iOS/iPadOS), and `perf-hud-<0|1>` toggles Performance
    // Overlay (iOS/iPadOS), so tests can set them without taps; each is saved, as a tap's is.
    // `files-<flavor>` is that game's Open in Files tapped. `region-<flavor>-<us|eu|kr|tw|follow>` picks that game's
    // Region, saved as a pick is (follow: Follow Mac, or Automatic, which deletes the pick). `gamepad-<flavor>-<0|1>`
    // toggles that game's Gamepad Mode, `graphics-<flavor>-<battery|endurance|balanced|high>` applies that Graphics
    // Preset, and `upscaling-<flavor>-<0|1>` toggles that game's Upscaling option.
    // `addons-<flavor>` is that game's Addons
    // page, `addons-browse-<flavor>` its catalog, and `addons-link-<flavor>` Add from GitHub's field;
    // `addon-install-<flavor>-<catalog id>`, `addon-update-` and `addon-remove-<flavor>-<id>`, and `addon-link-<flavor>-<owner/repo>`
    // are those taps: install, update, and link stop at their release preview (or dependency) confirmation alert,
    // and removal acts with no confirmation. `relaunch` is a game's Exit Game:
    // the app opens again on the start screen (sp_relaunch), else it exits. Once, when the sheet has appeared.
    private func presentDrill(_ screen: UIViewController) {
        screen.modalPresentationStyle = .fullScreen
        host?.present(screen, animated: false)
    }

    // The VPN wait without LocalDevVPN, whatever this device has: before WireGuard's tunnel was handed over or
    // after, and refused, through WireGuard or another VPN. Its share button is a real share, as a tap's is.
    private func ownDrill(_ mode: Int, refused: Bool) {
        let screen = vpnScreen(sp_device_noun() as NSString, false, true, {}, { _ in }, {})
        vpnMode(screen, mode)
        vpnRefused(screen, refused)
        presentDrill(screen)
    }

    private func vpnDrill(setUp: Bool, on: Bool, refused: Bool) {
        let screen = vpnScreen(sp_device_noun() as NSString, false, false, {}, { _ in }, {})
        (screen as? LauncherHost)?.vpn?.wireguardSetUp = setUp
        vpnWireGuard(screen, on)
        vpnRefused(screen, refused)
        presentDrill(screen)
    }

    // The Apple sign-in's screen in one of its steps, with blocks that do nothing.
    private func appleDrill(_ step: [String: Any]) {
        let screen = appleScreen(sp_device_noun() as NSString, "https://mac-ani.jkcoxson.com", { _, _, _ in "A drill: nothing was sent." },
                                 { _, _, _ in }, {}, {})
        appleScreenShow(screen, step as NSDictionary)
        presentDrill(screen)
    }

    func runDrill() {
        guard let state = drill else { return }
        drill = nil
        let states: [String: () -> Void] = [
            "settings": {},
            "signing": { self.scrollTo?("signing") },
            "display": { self.scrollTo?("display") },
            "games": { if let f = self.flavors.first { self.scrollTo?("game-" + f) } },
            "about": { self.scrollTo?("about") },
            "sign-in": { self.signIn() },
            "sign-in-launch": { self.presentDrill(signInScreen(sp_device_noun() as NSString, { _, _ in "A drill: nothing was saved." }, nil)) },
            "vpn": { self.presentDrill(vpnScreen(sp_device_noun() as NSString, true, false, {}, { _ in }, {})) },
            // Slashplayed's own VPN (a paid team's app): off, refused, and the choice with another VPN on, whose
            // drill also logs the VPNs it sees on now (sp_vpn_others), to try that check. Buttons do nothing here.
            "vpn-own": { self.ownDrill(1, refused: false) },
            "vpn-own-refused": { self.ownDrill(1, refused: true) },
            "vpn-choice": {
                say("vpn drill: other VPNs on: " + (sp_vpn_others().isEmpty ? "none" : sp_vpn_others().joined(separator: ", ")))
                self.ownDrill(2, refused: false)
            },
            "vpn-other": { self.vpnDrill(setUp: false, on: false, refused: false) },
            "vpn-refused": { self.vpnDrill(setUp: false, on: false, refused: true) },
            "vpn-wireguard": { self.vpnDrill(setUp: true, on: false, refused: false) },
            "vpn-wireguard-refused": { self.vpnDrill(setUp: true, on: true, refused: true) },
            "pair": { self.presentDrill(pairScreen({ _ in "A drill: nothing was sent." }, {})) },
            "pair-code": {
                let screen = pairScreen({ _ in "A drill: nothing was sent." }, {})
                screenStatus(screen, "Type the code Remote Devices shows.")
                pairAsk(screen, true)
                self.presentDrill(screen)
            },
            "apple-sign-in": { self.appleSignIn() },
            "apple-sign-in-code": { self.appleDrill(["step": "code", "numbers": [["id": 1, "number": "(•••) •••-••12"]]]) },
            "apple-sign-in-texts": {
                self.appleDrill(["step": "code", "sms": true, "selected": 1, "retry": true,
                                 "numbers": [["id": 1, "number": "(•••) •••-••12"], ["id": 2, "number": "+44 ••••• ••••34"]]])
            },
            "apple-sign-in-busy": { self.appleDrill(["step": "busy"]) },
            "apple-sign-in-refused": { self.appleDrill(["step": "busy", "try": 7]) },
            "apple-sign-in-done": { self.appleDrill(["step": "done"]) },
            "acknowledgements": { self.push([.acknowledgements]) },
            "alert-forget-signin": { self.confirmation = .forgetSignIn },
            "alert-forget-apple-token": { self.confirmation = .forgetAppleToken },
            "alert-reset": { if let f = self.flavors.first { self.confirmation = .reset(f) } },
            "relaunch": { sp_relaunch(); exit(0) },
        ]
        var open = states[state]
        let suffix = { (prefix: String) -> String? in state.hasPrefix(prefix) ? String(state.dropFirst(prefix.count)) : nil }
        if open == nil, let f = suffix("reset-"), flavors.contains(f) {
            open = { self.configErrorByFlavor[f] = nil; say(sp_game_reset(f)); self.reload(); self.scrollTo?("game-" + f) }
        }
        if open == nil, let f = suffix("files-"), flavors.contains(f) { open = { self.openInFiles(f) } }
        if open == nil, let f = suffix("addons-"), flavors.contains(f) { open = { self.push([.addons(f)]) } }
        if open == nil, let f = suffix("addons-browse-"), flavors.contains(f) { open = { self.push([.addons(f), .browse(f)]) } }
        if open == nil, let f = suffix("addons-link-"), flavors.contains(f) {
            open = { self.push([.addons(f)]); self.addons(f).linkShown = true }
        }
        // addon-<install|update|remove|link>-<flavor>-<id or link>: that tap, on the game's Addons page.
        for action in ["install", "update", "remove", "link"] where open == nil {
            guard let rest = suffix("addon-\(action)-"), let f = flavors.first(where: { rest.hasPrefix($0 + "-") }) else { continue }
            let id = String(rest.dropFirst(f.count + 1))
            open = { self.push([.addons(f)]); self.addons(f).drill(action, id) }
        }
        if open == nil, let rest = suffix("region-"), let dash = rest.lastIndex(of: "-"), flavors.contains(String(rest[..<dash])) {
            let f = String(rest[..<dash]), r = String(rest[rest.index(after: dash)...])
            open = { self.setRegion(f, r == "follow" ? "" : r); self.scrollTo?("game-" + f) }
        }
        if open == nil, let rest = suffix("gamepad-"), let dash = rest.lastIndex(of: "-"), flavors.contains(String(rest[..<dash])) {
            let f = String(rest[..<dash]), arg = String(rest[rest.index(after: dash)...])
            if let on = ["0": false, "1": true][arg] {
                open = { self.setGamepadMode(f, on); self.scrollTo?("game-" + f) }
            }
        }
        if open == nil, let rest = suffix("graphics-"), let dash = rest.lastIndex(of: "-"), flavors.contains(String(rest[..<dash])) {
            let f = String(rest[..<dash]), slug = String(rest[rest.index(after: dash)...])
            let preset = sp_graphics_preset_from_slug(slug)
            if preset != .custom {
                open = { self.setGraphicsPreset(f, preset); self.scrollTo?("game-" + f) }
            }
        }
        if open == nil, let rest = suffix("upscaling-"), let dash = rest.lastIndex(of: "-"), flavors.contains(String(rest[..<dash])) {
            let f = String(rest[..<dash]), arg = String(rest[rest.index(after: dash)...])
            if let on = ["0": false, "1": true][arg] {
                open = { self.setUpscaling(f, on); self.scrollTo?("game-" + f) }
            }
        }
        if open == nil, let i = ["scale-0", "scale-1", "scale-2"].firstIndex(of: state) {
            open = { setScale(i); self.reload(); self.scrollTo?("display") }
        }
        #if !os(visionOS)
        if open == nil, let fps = ["fps-0": 0, "fps-auto": Int(SP_FPS_CAP_AUTO), "fps-60": 60, "fps-40": 40, "fps-30": 30][state] {
            open = { setFrameRateCap(fps); self.reload(); self.scrollTo?("display") }
        }
        if open == nil, let on = ["thermal-saver-0": false, "thermal-saver-1": true][state] {
            open = { setThermalSaver(on); self.reload(); self.scrollTo?("display") }
        }
        if open == nil, let on = ["perf-hud-0": false, "perf-hud-1": true][state] {
            open = { setPerfHud(on); self.reload(); self.scrollTo?("display") }
        }
        #endif
        if open == nil, let name = suffix("license-") {
            open = {
                if let l = License.all().first(where: { (($0.path as NSString).lastPathComponent as NSString).deletingPathExtension == name }) {
                    self.push([.acknowledgements, .license(l)])
                } else {
                    say("drill: no license " + state)
                    self.push([.acknowledgements])
                }
            }
        }
        if let open { open() }
        else { say("drill: no state \(state) (\(states.keys.sorted())); the sheet as it opens") }
    }
}

// ---- the views

struct DoneButton: ToolbarContent {
    let settings: Settings
    var body: some ToolbarContent {
        // .confirm: the system's Done, a checkmark, as UIKit's UIBarButtonSystemItemDone draws it.
        ToolbarItem(placement: .confirmationAction) { Button(role: .confirm) { settings.close() } }
    }
}

struct SettingsView: View {
    @ObservedObject var settings: Settings

    var body: some View {
        NavigationStack(path: $settings.path) {
            ScrollViewReader { proxy in
                List {
                    battleNet
                    signing
                    vpn
                    display
                    #if !os(visionOS)
                    touch
                    #endif
                    ForEach(settings.now.games, id: \.flavor) { game($0) }
                    about
                }
                .listStyle(.insetGrouped)
                .onAppear { settings.scrollTo = { id in proxy.scrollTo(id, anchor: .top) } }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { DoneButton(settings: settings) }
            .navigationDestination(for: Page.self) { page in
                switch page {
                case .acknowledgements: AcknowledgementsView(settings: settings)
                case .license(let l): LicenseView(license: l).navigationTitle(l.name).toolbar { DoneButton(settings: settings) }
                case .addons(let f): AddonsView(addons: settings.addons(f), settings: settings)
                case .browse(let f): AddonBrowseView(addons: settings.addons(f), settings: settings)
                }
            }
        }
        .alert(title, isPresented: Binding(get: { settings.confirmation != nil }, set: { if !$0 { settings.confirmation = nil } }),
               presenting: settings.confirmation) { c in
            // The default (Return, and drawn as the preferred action), as UIKit's preferredAction made it.
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button(button(c), role: .destructive) { settings.confirm(c) }
        } message: { c in
            Text(message(c))
        }
    }

    private var title: String {
        switch settings.confirmation {
        case .forgetSignIn: "Forget Your Battle.net Sign-In?"
        case .forgetAppleToken: "Forget the Apple Token?"
        case .reset(let flavor): "Reset \(sp_flavor_name(flavor)) Settings?"
        case nil: ""
        }
    }

    private func button(_ c: Confirmation) -> String {
        if case .reset = c { return "Reset" }
        return "Forget"
    }

    private func message(_ c: Confirmation) -> String {
        switch c {
        case .forgetSignIn: "You’re asked to sign in the next time a game starts."
        case .forgetAppleToken: "Slashplayed stops renewing its own signing. To renew it again, sign in to Apple here, or run Slashplayed Companion on a computer."
        case .reset: "Graphics, sound, and other game settings go back to their defaults. Keybindings, macros, and addon settings are kept."
        }
    }

    @ViewBuilder private var battleNet: some View {
        if !settings.now.saved {
            Section("Battle.net") {
                Text("Not saved: you’re asked when a game starts.")
                Button("Sign In…") { settings.signIn() }
            }
        } else {
            Section {
                Text("A Battle.net sign-in is saved.")
                if let email = settings.email {
                    LabeledContent("Email", value: email)
                    Button("Hide Email") { settings.hideEmail() }
                } else {
                    Button("Show Email") { settings.showEmail() }
                }
                Button("Forget My Sign-In", role: .destructive) { settings.confirmation = .forgetSignIn }
            } header: {
                Text("Battle.net")
            } footer: {
                Text("To switch accounts, forget the saved sign-in, then sign in again.")
            }
        }
    }

    // Signing: until when the app opens, and the Apple token it renews that with (spapple.m), which
    // slashplayed-companion pushes or the launcher's own sign-in makes: Sign In to Apple… whenever there's no
    // usable token (missing, refused by Apple, expired, or expiring before the next renewal window), opt-in,
    // its screen saying what it is. Forget Apple Token stays available whenever a token is saved and acts at
    // the tap, after an alert whose default is Cancel. Footer guidance shares the start screen's outcome.
    private var signing: some View {
        Section {
            if let until = settings.now.signedUntil {
                LabeledContent("Signed Until", value: until.formatted(date: .abbreviated, time: .omitted))
                    .id("signing")
            }
            if settings.now.signing.showsSignInButton {
                Button("Sign In to Apple…") { settings.appleSignIn() }
            }
            if settings.now.signing.showsForgetTokenButton {
                Button("Forget Apple Token", role: .destructive) { settings.confirmation = .forgetAppleToken }
            }
        } header: {
            // Both $SP_START_DRILL=signing and the start screen's Signing badge scroll to "signing"; keep
            // the anchor on the header when there's no Signed Until row.
            if settings.now.signedUntil == nil {
                Text("Signing").id("signing")
            } else {
                Text("Signing")
            }
        } footer: {
            Text(settings.now.certificateGone
                 ? "Slashplayed’s signing certificate is no longer on your Apple team (another computer or sideloading tool may have replaced it), so renewing can’t keep it opening. Run Slashplayed Companion again to sign it again."
                 : settings.now.signing.footerText)
        }
    }

    @ViewBuilder private var vpn: some View {
        if settings.now.vpnAlways {
            Section {
                Button("Ask Before Switching VPN") { settings.clearVPNAlways() }
                    .id("vpn")
            } header: {
                Text("VPN")
            } footer: {
                Text("Slashplayed turns off your other VPN at every game start to use its own, and leaves it off afterwards. Tap above to be asked again.")
            }
        }
    }

    private var displayFooter: String {
        let base = "This device only. Automatic is 1x on Vision Pro and iPad, and 2x on iPhone. On an iPhone at 1x, set the game’s render scale to 100% in its graphics settings."
        #if os(visionOS)
        return base
        #else
        let noun = sp_device_noun()
        let overlay = " Performance Overlay shows live frame rate, memory use, and thermal state in a small pill at the top of the screen while playing."
        if settings.now.displayMaxHz >= 120 {
            let isPhone = UIDevice.current.userInterfaceIdiom == .phone
            let rateDesc = isPhone
                ? "Unlimited runs at up to 60 fps on iPhone; Automatic runs at 60 fps where frames are light and drops to 40 fps in heavier scenes; 40 and 30 fps divide a 120 Hz screen evenly."
                : "60, 40, and 30 fps divide a 120 Hz screen evenly."
            return base + " Frame Rate caps presentation speed to trade smoothness for lower heat and battery use; \(rateDesc) Thermal Saver steps down to 30 fps when this \(noun) gets hot (20 fps if critical), steps up to 40 fps while warm, and restores your setting once cool." + overlay + " Changes apply the next time a game starts; Frame Rate and Thermal Saver can also be adjusted live in game from the two-finger touch menu."
        }
        return base + " Frame Rate caps presentation speed to cut heat and GPU load (this \(noun) runs at up to 60 fps). Thermal Saver steps down to 30 fps when this \(noun) gets hot (20 fps if critical), and restores your setting once it cools." + overlay + " Changes apply the next time a game starts; Frame Rate and Thermal Saver can also be adjusted live in game from the two-finger touch menu."
        #endif
    }

    private var display: some View {
        Section {
            LabeledContent("Scale") {
                Picker("Scale", selection: Binding(get: { settings.now.scale }, set: { setScale($0); settings.reload() })) {
                    Text("Automatic").tag(0)
                    Text("1x").tag(1)
                    Text("2x").tag(2)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            .id("display")
            #if !os(visionOS)
            LabeledContent("Frame Rate") {
                Picker("Frame Rate", selection: Binding(get: { settings.now.fpsCap }, set: { setFrameRateCap($0); settings.reload() })) {
                    ForEach(frameRateCapOptions(displayMaxHz: settings.now.displayMaxHz, currentCap: settings.now.fpsCap), id: \.self) { cap in
                        Text(cap == Int(SP_FPS_CAP_AUTO) ? "Automatic" : (cap > 0 ? "\(cap) fps" : "Unlimited")).tag(cap)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }
            Toggle("Thermal Saver", isOn: Binding(get: { settings.now.thermalSaver }, set: { setThermalSaver($0); settings.reload() }))
            Toggle("Performance Overlay", isOn: Binding(get: { settings.now.perfHud }, set: { setPerfHud($0); settings.reload() }))
            #endif
        } header: {
            Text("Display")
        } footer: {
            Text(displayFooter)
        }
    }

    #if !os(visionOS)
    // Finger chords (spevent.m): two fingers right-click, three middle-click, at one finger's spot; two held
    // still open the edit menu (Copy, Paste, Keyboard, Center Cursor, and Display) as they lift.
    private var touch: some View {
        Section {
            LabeledContent("Click With") {
                Picker("Click With", selection: Binding(get: { settings.now.chordRightFinger },
                                                        set: { setChordRightFinger($0); settings.reload() })) {
                    Text("Left Finger").tag(false)
                    Text("Right Finger").tag(true)
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            .id("touch")
            LabeledContent("Touch Response") {
                Picker("Touch Response", selection: Binding(get: { settings.now.touchResponse },
                                                            set: { setTouchResponse($0); settings.reload() })) {
                    Text("Standard").tag("standard")
                    Text("Responsive").tag("responsive")
                    Text("Instant").tag("instant")
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
        } header: {
            Text("Touch")
        } footer: {
            Text("Press with two fingers together to right-click, or three to middle-click. Touch Response sets the chord hold window: Standard (50 ms) gives the widest two- and three-finger window, Responsive (25 ms) cuts drag delay with early movement detection, and Instant (0 ms) triggers single-finger presses immediately. Hold two fingers still for a moment, then lift them, for Copy, Paste, Keyboard, Center Cursor, and live Display controls. With Accessibility Zoom on, three-finger presses lag.")
        }
    }
    #endif

    private func game(_ g: Snapshot.Game) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 2) {
                if g.installed, let version = g.version {
                    Text("Build " + version)
                    Text(sourceText(g)).font(.subheadline).foregroundStyle(.secondary)
                } else if g.installed {
                    Text("Not Ready")
                    Text("Its next start gets it ready.").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Text("Not Installed")
                    Text("Install \(g.name) on the start screen to play it.").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .id("game-" + g.flavor)
            // "" is no pick: the Mac's region (Follow Mac) or the device's (Automatic), named.
            LabeledContent("Region") {
                Picker("Region", selection: Binding(get: { g.picked ? g.region : "" }, set: { settings.setRegion(g.flavor, $0) })) {
                    Text("\(g.mac ? "Follow Mac" : "Automatic") (\(sp_region_name(g.fallback)))").tag("")
                    ForEach(sp_regions(), id: \.self) { Text(sp_region_name($0)).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()  // LabeledContent's is the label
            }
            GameAccountField(settings: settings, flavor: g.flavor, saved: g.account ?? "")
            if g.installed {
                let configUnavailable = g.configReadProblem != nil
                Toggle("Gamepad Mode", isOn: Binding(get: { g.gamepadMode }, set: { settings.setGamepadMode(g.flavor, $0) }))
                    .disabled(configUnavailable)
                LabeledContent("Graphics Preset") {
                    Picker("Graphics Preset", selection: Binding(get: { g.graphicsPreset }, set: { settings.setGraphicsPreset(g.flavor, $0) })) {
                        if configUnavailable {
                            Text("Unavailable").tag(SPGraphicsPreset.custom)
                        } else if g.graphicsPreset == .custom {
                            Text(sp_graphics_preset_name(.custom)).tag(SPGraphicsPreset.custom)
                        }
                        Text(sp_graphics_preset_name(.battery)).tag(SPGraphicsPreset.battery)
                        Text(sp_graphics_preset_name(.endurance)).tag(SPGraphicsPreset.endurance)
                        Text(sp_graphics_preset_name(.balanced)).tag(SPGraphicsPreset.balanced)
                        Text(sp_graphics_preset_name(.high)).tag(SPGraphicsPreset.high)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()  // LabeledContent's is the label
                    .disabled(configUnavailable)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Upscaling", isOn: Binding(get: { g.upscalingStatus == .on },
                                                      set: { settings.setUpscaling(g.flavor, $0) }))
                        .disabled(configUnavailable || !g.upscalingToggleable)
                    if !configUnavailable, let note = g.upscalingNote {
                        Text(note).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("Fast Loading") {
                    Picker("Fast Loading", selection: Binding(get: { g.fastLoadingMode }, set: { settings.setFastLoadingMode(g.flavor, $0) })) {
                        Text("Always On").tag("on")
                        Text("Auto (Cellular)").tag("auto")
                        Text("Off").tag("off")
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .disabled(configUnavailable)
                }
                Toggle("Prefer IPv6", isOn: Binding(get: { g.preferIPv6 }, set: { settings.setPreferIPv6(g.flavor, $0) }))
                    .disabled(configUnavailable)
                if let problem = settings.configErrorByFlavor[g.flavor] ?? g.configReadProblem {
                    Text(problem).font(.subheadline).foregroundStyle(.red)
                }
                NavigationLink("Addons", value: Page.addons(g.flavor))
            }
            Button("Open in Files") { settings.openInFiles(g.flavor) }
            Button("Reset Game Settings", role: .destructive) { settings.confirmation = .reset(g.flavor) }
        } header: {
            Text(g.name)
        } footer: {
            Text(gameFooter(g))
        }
    }

    private func gameFooter(_ g: Snapshot.Game) -> String {
        var text = "Region is where your realms are: \(sp_region_name(g.region)), \(regionSourceText(g)). "
            + (g.region == g.fallback && g.mac ? "The game’s language follows your Mac’s." : "The game’s language follows this \(sp_device_noun())’s.")
            + " A change applies the next time the game starts."
            + " WoW Account is the one this game signs in to when your Battle.net account has several, by the name the game’s account list shows, such as WoW1. Leave it empty to choose in the game."
        if g.installed {
            text += " Gamepad Mode turns the game’s built-in controller support on or off in WTF/Config.wtf. Graphics Preset updates graphics quality, render scale, FSR upscaling and sharpening, 8x anisotropic filtering, Secondary Lighting, GI, shadows, SSAO, compute/depth effects, triple buffering, and CMAA2 anti-aliasing in WTF/Config.wtf while leaving your other settings untouched (Cool 60 is tuned for sharp, sustained 60 fps with low heat; Balanced uses 100% native render scale with trimmed heavy effects). Upscaling saves graphics work by drawing the 3D world with fewer pixels (85% render scale with FSR 1.0); the picture is slightly softer, while text, menus, and buttons stay sharp (presets or in-game scales already below 85% aren’t raised). Fast Loading defers non-critical asset preloading on loading screens (worldPreloadNonCritical 0) — Always On (recommended) speeds up zoning and trims ~1.5 GB of peak RAM so switching apps stays under iOS’s background memory limit; Auto (Cellular) turns it on only on cellular or Personal Hotspot. Prefer IPv6 lets the client use native IPv6 on cellular carriers (useIPv6 1); changes apply the next time the game starts and can still be adjusted in the game (separate Raid and Battleground graphics settings still apply in instances if turned on in the game)."
        }
        return text
    }

    // Where the region came from, after its name in the footer.
    private func regionSourceText(_ g: Snapshot.Game) -> String {
        switch g.regionSource {
        case "picked": "picked on this \(sp_device_noun())"
        case "mac": "from Battle.net on your Mac"
        default: "from this \(sp_device_noun())’s region"
        }
    }

    // Where the game's client came from. One with no word (none of today's writers leaves it out) reads as
    // the device's own: installed for a game the Mac has no region for, else updated.
    private func sourceText(_ g: Snapshot.Game) -> String {
        switch g.source {
        case "mac": "From your Mac"
        case "updated": "Updated on this device"
        case "installed": "Installed on this device"
        default: g.mac ? "Updated on this device" : "Installed on this device"
        }
    }

    private var about: some View {
        Section("About") {
            LabeledContent("Version", value: settings.now.version).id("about")
            NavigationLink("Acknowledgements", value: Page.acknowledgements)
        }
    }
}

// A game's WoW Account (splogin.m's sp_game_account): saved on Return or when the field loses focus, "" for
// none. The name shows only here, the person's own typing; nothing logs it.
struct GameAccountField: View {
    @ObservedObject var settings: Settings
    let flavor: String
    let saved: String
    @State private var text = ""
    @State private var problem: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent("WoW Account") {
                TextField("Ask in the Game", text: $text)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($focused)
                    .onSubmit(save)
            }
            if let problem { Text(problem).font(.subheadline).foregroundStyle(.red) }
        }
        .onChange(of: saved, initial: true) { _, now in text = now }
        .onChange(of: focused) { _, now in if !now { save() } }
    }

    private func save() {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines) != saved else { problem = nil; return }
        problem = settings.setAccount(flavor, text)
    }
}

// The licenses of what the app ships, each opening its text.
struct AcknowledgementsView: View {
    let settings: Settings
    private let licenses = License.all()

    var body: some View {
        List {
            Section {
                ForEach(licenses, id: \.self) { NavigationLink($0.name, value: Page.license($0)) }
            } footer: {
                Text("Slashplayed includes these open-source components and the Goodmountain typeface.")
            }
            // A credit, not a license: the tunnel (apps/client/tunnel) is written for Slashplayed on LocalDevVPN's
            // technique, and none of its code is in the app. LocalDevVPN's license (the StosVPN License, the
            // SideStore Team's) asks for its name and its holder's, so both are given.
            Section {
                Link("LocalDevVPN", destination: URL(string: "https://github.com/jkcoxson/LocalDevVPN")!)
            } footer: {
                Text("Slashplayed’s own VPN works the way LocalDevVPN, by the SideStore Team, does: it sends each packet "
                     + "back to this device with its addresses swapped. Thanks to the SideStore Team for the technique. "
                     + "LocalDevVPN is under the StosVPN License; none of its code is in Slashplayed, whose VPN is its own.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Acknowledgements")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { DoneButton(settings: settings) }
    }
}

// One license's text, scrolling. A UITextView, not a Text: the Rust standard library's notices are 1.5 MB,
// more than SwiftUI's Text lays out quickly, and the text view finds the links in them.
struct LicenseView: UIViewRepresentable {
    let license: License

    func makeUIView(context: Context) -> UITextView {
        let text = UITextView()
        text.isEditable = false
        text.backgroundColor = .clear
        text.textColor = .label
        text.font = .preferredFont(forTextStyle: .body)
        text.adjustsFontForContentSizeCategory = true
        text.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 24, right: 16)
        text.dataDetectorTypes = .link
        let raw = try? String(contentsOfFile: license.path, encoding: .utf8)
        text.text = raw.map { (license.path as NSString).pathExtension == "html" ? sp_html_text($0) : $0 } ?? "This license can’t be read."
        return text
    }

    func updateUIView(_ view: UITextView, context: Context) {}
}

// The sheet's controller: it runs the drill once it's up, and hides the email when the sheet closes (Done,
// a swipe) or the start screen goes (a game starts).
final class SettingsHost: UIHostingController<SettingsView> {
    let settings: Settings
    var closed: (() -> Void)?

    init(settings: Settings) {
        self.settings = settings
        super.init(rootView: SettingsView(settings: settings))
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError("not from a storyboard") }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        settings.setVisible(true)
        #if !os(visionOS)
        if settings.now.displayMaxHz != effectiveDisplayHz(for: self) { settings.reload() }
        #endif
        // After this pass, so the list has rows to scroll to.
        DispatchQueue.main.async { [settings] in settings.runDrill() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        settings.setVisible(false)
        if isBeingDismissed || presentingViewController?.isBeingDismissed == true || presentingViewController == nil {
            settings.hideEmail()
            closed?()
        }
    }
}

@_cdecl("sp_settings_sheet")
public func settingsSheet(_ flavors: NSArray, _ drill: NSString?, _ closed: @escaping @convention(block) () -> Void) -> UIViewController {
    let settings = Settings(flavors: flavors.compactMap { $0 as? String }, drill: drill as String?)
    let host = SettingsHost(settings: settings)
    host.closed = closed
    settings.host = host
    Settings.shown = settings
    // Pinned Dark, as every launcher screen, so its stock controls suit the start screen.
    host.overrideUserInterfaceStyle = .dark
    return host
}

@_cdecl("sp_settings_hide_email")
public func settingsHideEmail() { Settings.shown?.hideEmail() }

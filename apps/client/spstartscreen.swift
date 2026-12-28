// The start screen, in SwiftUI (spstart.m keeps the wait for a tap, the logged lines, the drill, and the
// text-size override; it presents this through sp_start_screen). Its look is its own, not stock: the app
// icon's dark green-black and gold, its medallion with two faint rings around it, and framed game buttons
// (spstyle.swift's GameButtonStyle, the one game button every screen shares), all drawn in code: no bitmaps,
// the logo's paths are the icon's own vectors (splogo.h). One layout for every screen: a column on a phone
// in portrait, and the logo beside the games when the screen is wide (an iPhone in landscape, an iPad, the
// headset's window). Only the games scroll, when there are more than fit (or Dynamic Type makes them taller
// than the screen): the logo stays put. No title: the games say what it's for. Nothing destructive here:
// the forgets and resets live in Settings, behind the gear.
import GameController
import SwiftUI
import UIKit

// Harmonized status accents over `well` (#172420) and `ground` (#101916), each maintaining >= 4.5:1 text
// contrast against `well` while staying understated beside `gold` (#AC9D79).
private let statusPositive = Color(red: 0x7E / 255.0, green: 0xC4 / 255.0, blue: 0x96 / 255.0)
private let statusWarning = Color(red: 0xE0 / 255.0, green: 0xA6 / 255.0, blue: 0x5B / 255.0)
private let statusUrgent = Color(red: 0xE5 / 255.0, green: 0x7A / 255.0, blue: 0x6A / 255.0)

private func toneAccent(_ tone: SPStatusTone) -> Color {
    switch tone {
    case .neutral: return gold
    case .positive: return statusPositive
    case .warning: return statusWarning
    case .urgent: return statusUrgent
    }
}

private func toneBorder(_ tone: SPStatusTone) -> Color {
    switch tone {
    case .neutral: return gold.opacity(0.32)
    case .positive: return statusPositive.opacity(0.38)
    case .warning: return statusWarning.opacity(0.45)
    case .urgent: return statusUrgent.opacity(0.52)
    }
}

// The design's numbers for a window, its safe area, the text size, and what the last layout measured (the
// logo's size with its line, and the games' height at the column's width): where the logo, the games' slot,
// the games' scroll view, and the gear go, in the window's points. Wide (more than 1.15 times as wide as
// tall) puts the logo beside the games, and short (under 500 points) tightens it. At the accessibility text
// sizes the games take all the width they can (without their ornaments), and scroll.
//
// The slot is where the games rest; the scroll view reaches past it to the window's bottom (and its top
// too, beside the logo), and its content margins rest the games in the slot, so a drag or a bounce moves
// them past it to the window's edges rather than cutting them off at the slot's. These are the UIKit
// version's constraints, solved by hand: the logo and the slot are centered, as a group, where the margins
// allow (the slot gives way first: it's shorter rather than off center), and the column's width gives way
// only to the room beside the logo.
private struct StartLayout: Equatable {
    var header = CGRect.zero, slot = CGRect.zero, scroll = CGRect.zero, gear = CGPoint.zero

    // Minimum games-column width before side-by-side layout falls back to stacked so game buttons never
    // get squeezed below their ornaments and label (e.g. a narrow 600 × 500 Stage Manager window).
    private static let minWideColumnWidth: CGFloat = 220

    static func short(_ window: CGSize) -> Bool { window.height < 500 }

    static func wide(_ window: CGSize, safe: UIEdgeInsets, big: Bool, hasExtraContent: Bool) -> Bool {
        guard window.width > window.height * 1.15 else { return false }
        let short = Self.short(window)
        let side = max(20, safe.left, safe.right)
        let spacing: CGFloat = short ? 48 : 104
        // Estimate the wide header footprint directly from window geometry so layout never oscillates.
        let wideEmblem = short ? min(window.height * 0.30, 124).rounded() : min(window.height * 0.36, 220).rounded()
        let titleWidth: CGFloat = big ? 280 : 160
        let headerWidth = hasExtraContent
            ? max((wideEmblem * 1.7).rounded(), 240, titleWidth)
            : max(wideEmblem, titleWidth)
        let room = window.width - 2 * side - 56 - spacing - headerWidth
        return room >= minWideColumnWidth
    }

    static func emblem(_ window: CGSize, wide: Bool, hasStatus: Bool, hasNote: Bool) -> CGFloat {
        guard wide else { return 128 }
        if short(window) {
            if hasStatus && hasNote { return min(window.height * 0.24, 100).rounded() }
            if hasStatus || hasNote { return min(window.height * 0.30, 124).rounded() }
        }
        return min(window.height * 0.36, 220).rounded()
    }

    // Maximum vertical room the header can occupy inside the safe area before scrolling so its status pills,
    // renewal note, and Sign In button never clip off-screen in short landscape windows or large Dynamic Type.
    static func maxHeaderHeight(window: CGSize, safe: UIEdgeInsets, wide: Bool) -> CGFloat {
        guard window.height > 0 else { return 0 }
        let gearTop = max(safe.top, 8) + 8
        let top = wide ? max(safe.top, 8) : gearTop + 44 + 12
        let bottom = max(safe.bottom, 8)
        let available = window.height - top - bottom
        return wide ? max(140, available) : max(140, available - 140)
    }

    init() {}

    init(window: CGSize, safe: UIEdgeInsets, big: Bool, wide: Bool, header logo: CGSize, games: CGFloat) {
        let w = window.width, h = window.height, short = h < 500
        let side = max(20, safe.left, safe.right)  // the design's side margin, or the safe area's
        let spacing: CGFloat = wide ? (short ? 48 : 104) : 40
        // The gear: 8 points below the safe area's top (or the screen's), at the side margin. The games keep
        // clear of it: below it in a column, beside its column (56 points) in a row.
        let gearTop = max(safe.top, 8) + 8
        gear = CGPoint(x: w - side - 44, y: gearTop)
        let top = wide ? max(safe.top, 8) : gearTop + 44 + 12, bottom = max(safe.bottom, 8)
        let leading = side, trailing = wide ? side + 56 : side
        var column: CGFloat
        if wide {
            let room = w - 2 * side - 56 - spacing - logo.width  // the games' room beside the logo
            column = big ? room : max(260, min(400, ((w - 2 * side) / 2).rounded(), room))
            column = min(column, room)
        } else {
            column = big ? w - 2 * side : min(380, w - 2 * side)
        }
        column = max(column, 0)
        // Centered vertically, so the room is what the larger of the two margins leaves on both sides.
        let room = h - 2 * max(top, bottom)
        let slotHeight: CGFloat, size: CGSize
        if wide {
            slotHeight = max(0, min(games, room))
            size = CGSize(width: logo.width + spacing + column, height: max(logo.height, slotHeight))
        } else {
            slotHeight = max(0, min(games, room - logo.height - spacing))
            size = CGSize(width: max(logo.width, column), height: logo.height + spacing + slotHeight)
        }
        let x = max(leading, min((w - size.width) / 2, w - trailing - size.width))
        let y = max(top, min((h - size.height) / 2, h - bottom - size.height))
        if wide {
            header = CGRect(x: x, y: y + (size.height - logo.height) / 2, width: logo.width, height: logo.height)
            slot = CGRect(x: x + logo.width + spacing, y: y + (size.height - slotHeight) / 2, width: column, height: slotHeight)
        } else {
            header = CGRect(x: x + (size.width - logo.width) / 2, y: y, width: logo.width, height: logo.height)
            slot = CGRect(x: x + (size.width - column) / 2, y: y + logo.height + spacing, width: column, height: slotHeight)
        }
        // Beside the logo the games reach the window's top; in a column, only the slot's (the logo is above).
        let scrollTop = wide ? 0 : slot.minY
        scroll = CGRect(x: slot.minX, y: scrollTop, width: column, height: h - scrollTop)
    }

    // The content margins that rest the games in the slot.
    var rest: (top: CGFloat, bottom: CGFloat) { (slot.minY - scroll.minY, scroll.maxY - slot.maxY) }
}

// An SVG color ("#ac9d79", splogo.h's).
private func svgColor(_ hex: String) -> Color {
    let v = UInt32(hex.dropFirst(), radix: 16) ?? 0
    return Color(red: Double(v >> 16 & 0xff) / 255, green: Double(v >> 8 & 0xff) / 255, blue: Double(v & 0xff) / 255)
}

// The logo: the icon's medallion and S (splogo.h; the S parsed by spstart.m's sp_logo_s), filling its square.
// The design frames the icon's 1024-unit art at 112…912, so the medallion's ring nearly touches the edges.
private struct Emblem: View {
    var body: some View {
        Canvas { ctx, size in
            let scale = size.width / 800
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -112, y: -112)
            let logoGold = svgColor(SP_LOGO_GOLD)
            ctx.fill(Path(CGRect(x: SP_LOGO_SQUARE_ORIGIN, y: SP_LOGO_SQUARE_ORIGIN,
                                 width: SP_LOGO_SQUARE_SIDE, height: SP_LOGO_SQUARE_SIDE)), with: .color(logoGold))
            let r = SP_LOGO_DISC_RADIUS
            let disc = Path(ellipseIn: CGRect(x: SP_LOGO_DISC_CENTER - r, y: SP_LOGO_DISC_CENTER - r, width: 2 * r, height: 2 * r))
            ctx.fill(disc, with: .color(svgColor(SP_LOGO_DISC_FILL)))
            ctx.stroke(disc, with: .color(logoGold), lineWidth: SP_LOGO_RING_WIDTH)  // centered on the radius, as SVG's
            ctx.fill(Path(sp_logo_s().cgPath), with: .color(logoGold))
        }
        .accessibilityHidden(true)
    }
}

// Readiness pills shown beneath the SLASHPLAYED mark: connected gamepad and battery, LocalDevVPN readiness
// (with a quick open shortcut on iPhone and iPad when off), and signing-profile expiry countdown (tappable
// to jump straight to Settings > Signing).
private struct StatusPills: View {
    let controller: SPControllerStatusDisplay?
    let vpn: SPVPNStatusDisplay?
    let signing: SPSigningStatusDisplay?
    let suppressSigningDetail: Bool
    let maxWidth: CGFloat
    let compact: Bool
    let onOpenVPN: (() -> Void)?
    let onOpenSigning: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    // Apple HIG minimum tap/gaze target height: 44 pt on iOS/iPadOS, 60 pt on visionOS.
    private var hitTargetHeight: CGFloat {
        #if os(visionOS)
        return 60
        #else
        return 44
        #endif
    }

    var body: some View {
        VStack(spacing: compact ? 6 : 8) {
            if let controller {
                controllerPill(controller)
            }
            if let vpn {
                vpnPill(vpn)
            }
            if let signing, signing.showsBadge {
                signingPill(signing)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .frame(maxWidth: maxWidth)
    }

    @ViewBuilder
    private func controllerPill(_ c: SPControllerStatusDisplay) -> some View {
        let batteryView: some View = Group {
            if let batteryText = c.batteryText {
                HStack(spacing: 3) {
                    if let symbol = c.batterySymbol {
                        Image(systemName: symbol)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(toneAccent(c.tone))
                    }
                    Text(batteryText)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(c.isLowBattery ? statusUrgent : gold.opacity(0.9))
                }
                .fixedSize()
                .layoutPriority(1)
            }
        }
        let bodyContent: some View = Group {
            if typeSize.isAccessibilitySize && c.batteryText != nil {
                VStack(spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "gamecontroller.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(gold)
                        Text(c.displayName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(gold.opacity(0.92))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    batteryView
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "gamecontroller.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(gold)
                    Text(c.displayName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(gold.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if c.batteryText != nil {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(gold.opacity(0.5))
                        batteryView
                    }
                }
            }
        }
        bodyContent
            .padding(.horizontal, 10)
            .padding(.vertical, compact ? 5 : 6)
            .frame(maxWidth: maxWidth)
            .background(RoundedRectangle(cornerRadius: 8).fill(well.opacity(0.92)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(toneBorder(c.tone), lineWidth: 1))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(c.accessibilityLabel)
    }

    @ViewBuilder
    private func vpnPill(_ v: SPVPNStatusDisplay) -> some View {
        if let actionTitle = v.actionTitle, let onOpenVPN {
            // Stack the status line and action chip inside one full-pill button so narrow 240 pt columns
            // never truncate either label, hit targets meet 44 pt HIG minimums, and VoiceOver reads one
            // clear button label.
            Button(action: onOpenVPN) {
                VStack(spacing: compact ? 4 : 5) {
                    HStack(spacing: 6) {
                        Image(systemName: v.symbolName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(toneAccent(v.tone))
                        Text(v.title)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(gold)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let detail = v.detail {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(gold.opacity(0.82))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(actionTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ground)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(gold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, compact ? 6 : 8)
                .frame(maxWidth: maxWidth, minHeight: hitTargetHeight)
                .background(RoundedRectangle(cornerRadius: 8).fill(well.opacity(0.92)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(toneBorder(v.tone), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8))
            .hoverEffect()
            .accessibilityLabel(v.accessibilityLabel)
            .accessibilityHint(v.accessibilityHint ?? "")
        } else {
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: v.symbolName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(toneAccent(v.tone))
                    Text(v.title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(v.tone == .positive ? gold.opacity(0.88) : gold)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let detail = v.detail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(gold.opacity(0.82))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, compact ? 5 : 6)
            .frame(maxWidth: maxWidth)
            .background(RoundedRectangle(cornerRadius: 8).fill(well.opacity(0.92)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(toneBorder(v.tone), lineWidth: 1))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(v.accessibilityLabel)
        }
    }

    private func signingPill(_ s: SPSigningStatusDisplay) -> some View {
        Button(action: onOpenSigning) {
            VStack(spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: s.symbolName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(toneAccent(s.tone))
                    Text(s.badgeText)
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(s.tone == .urgent ? statusUrgent : gold)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(gold.opacity(0.65))
                }
                if !suppressSigningDetail, let detail = s.detailText {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(gold.opacity(0.82))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, compact ? 6 : 8)
            .frame(maxWidth: maxWidth, minHeight: hitTargetHeight)
            .background(RoundedRectangle(cornerRadius: 8).fill(well.opacity(0.92)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(toneBorder(s.tone), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 8))
        .hoverEffect()
        .accessibilityLabel(s.accessibilityLabel)
        .accessibilityHint(s.accessibilityHint)
    }
}

// The logo with the two faint rings around it (1.7 and 2.6 times its size, the outer at 60%) and the
// SLASHPLAYED line. The rings pass behind the line and past the window's edges, as in the design, and take
// no room in the layout (drawn outside any overflow ScrollView so scrolling never crops them flat). Under
// the line sit the compact readiness pills (controller, LocalDevVPN, and signing expiry) and the profile
// renewal's note when there is one (StartModel.note), capped at the inner ring's width (240 points at
// least): with the logo they stay in view, where under the games they would scroll out of it. When short
// landscape heights or large Dynamic Type push the stack past `maxHeight`, the header scrolls vertically
// so lower controls never clip off-screen.
private struct Header: View {
    let emblem: CGFloat
    let compact: Bool
    let maxHeight: CGFloat
    let controller: SPControllerStatusDisplay?
    let vpn: SPVPNStatusDisplay?
    let signing: SPSigningStatusDisplay?
    let note: String?
    let onOpenVPN: (() -> Void)?
    let onOpenSigning: () -> Void
    let signIn: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var naturalHeight: CGFloat = 0

    private var hasStatus: Bool {
        controller != nil || vpn != nil || (signing?.showsBadge == true)
    }

    private var hasExtraContent: Bool {
        hasStatus || note != nil
    }

    var body: some View {
        let small = spFace(14, .footnote, 24, typeSize)
        let contentWidth = max((emblem * 1.7).rounded(), 240)
        let needsScroll = maxHeight > 0 && naturalHeight > maxHeight + 0.5
        let baseStack = VStack(spacing: !hasExtraContent ? 20 : (compact ? 10 : 18)) {
            Emblem()
                .frame(width: emblem, height: emblem)
            Text("SLASHPLAYED")
                .font(Font(small as CTFont))
                .kerning(3.5 * small.pointSize / 14)
                .foregroundStyle(gold)
                .fixedSize()
                // The screen's heading, spelled out (as written, it'd be read letter by letter).
                .accessibilityLabel("Slashplayed")
                .accessibilityAddTraits(.isHeader)
            if hasStatus {
                StatusPills(controller: controller, vpn: vpn, signing: signing,
                            suppressSigningDetail: note != nil, maxWidth: contentWidth, compact: compact,
                            onOpenVPN: onOpenVPN, onOpenSigning: onOpenSigning)
            }
            if let note {
                Text(note)
                    .font(Font(small as CTFont))
                    .foregroundStyle(gold)
                    .multilineTextAlignment(.center)
                    .frame(width: contentWidth)
                    .fixedSize(horizontal: false, vertical: true)
                if let signIn {
                    Button("Sign In to Apple…", action: signIn)
                        .font(Font(small as CTFont))
                        .foregroundStyle(gold)
                        .underline()
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .buttonStyle(.plain)
                        .hoverEffect()
                }
            }
        }
        .fixedSize(horizontal: !hasExtraContent, vertical: true)
        .frame(maxWidth: hasExtraContent ? contentWidth : nil)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if abs(naturalHeight - height) > 0.5 { naturalHeight = height }
        }

        Group {
            if needsScroll {
                ScrollView(.vertical) {
                    baseStack
                        .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(width: contentWidth, height: maxHeight)
            } else {
                baseStack
            }
        }
        .background(alignment: .top) {
            // CSS's 1 px border on a box of 1.7 (2.6) times the logo, centered on the emblem at the top of
            // the header and drawn outside the ScrollView so scrolling never clips the rings flat.
            ZStack {
                Circle().strokeBorder(gold.opacity(0.22), lineWidth: 1)
                    .frame(width: (emblem * 2.6).rounded(), height: (emblem * 2.6).rounded())
                    .opacity(0.6)
                Circle().strokeBorder(gold.opacity(0.22), lineWidth: 1)
                    .frame(width: (emblem * 1.7).rounded(), height: (emblem * 1.7).rounded())
            }
            .frame(width: emblem, height: emblem)
            .allowsHitTesting(false)
        }
    }
}

// The window's safe area (UIKit's: the host lays SwiftUI out over the whole window, StartHost), the games,
// live readiness status observed only while the start screen is visible, and what a tap or the gear does.
private final class StartModel: ObservableObject {
    @Published var safe = UIEdgeInsets.zero
    let flavors: [String]
    let installable: Set<String>  // no image on the device yet: the launcher installs the one tapped
    private let pick: (String) -> Void
    // The profile renewal's word, when the app may stop opening (spapple.m's sp_profiles_note), under the logo,
    // and whether it offers the Apple sign-in; read again when a sign-in or Settings closes.
    @Published var note: String?
    @Published var offersSignIn = false
    @Published var controllerStatus: SPControllerStatusDisplay?
    @Published var vpnStatus: SPVPNStatusDisplay?
    @Published var signingStatus: SPSigningStatusDisplay?
    weak var host: UIViewController?

    private var observers: [NSObjectProtocol] = []
    private var batteryObservations: [NSKeyValueObservation] = []
    private weak var observedBattery: GCDeviceBattery?
    private var batteryTimer: Timer?
    private var signingTimer: Timer?
    private var cachedSigning: (expiry: Date, ttlDays: Int, certLimits: Bool, tokenExpiry: Date?,
                                needsSignIn: Bool, renewFailed: Bool, legacyNote: String?)?
    private var observing = false
    private var isForegroundActive = true
    private var picked = false
    private var lastActiveRefreshUptime: TimeInterval = 0
    #if !os(visionOS)
    private var vpnReadiness: SPVPNReadiness = .unknown
    private var vpnOpenState: SPVPNOpenState = .idle
    private var vpnOpenAttempt = 0
    #endif

    init(flavors: [String], installable: Set<String>, pick: @escaping (String) -> Void) {
        self.flavors = flavors
        self.installable = installable
        self.pick = pick
    }

    deinit {
        stopObserving()
    }

    var hasStatus: Bool {
        controllerStatus != nil || vpnStatus != nil || (signingStatus?.showsBadge == true)
    }

    // The game's button: its name, or "Install <name>" for one the device installs first.
    func title(_ flavor: String) -> String {
        installable.contains(flavor) ? "Install " + sp_flavor_name(flavor) : sp_flavor_name(flavor)
    }

    // Stops all observation, timers, and any in-flight VPN probe before handing control to the game launch.
    func selectFlavor(_ flavor: String) {
        guard !picked else { return }
        picked = true
        stopObserving()
        pick(flavor)
    }

    func startObserving() {
        guard !picked, !observing else { return }
        observing = true
        isForegroundActive = UIApplication.shared.applicationState == .active
        let nc = NotificationCenter.default
        for name in [NSNotification.Name.GCControllerDidConnect,
                     NSNotification.Name.GCControllerDidDisconnect,
                     NSNotification.Name.GCControllerDidBecomeCurrent] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.observing, self.isForegroundActive, !self.picked else { return }
                self.refreshController()
            })
        }
        for name in [UIApplication.didBecomeActiveNotification, UIScene.didActivateNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.handleDidBecomeActive()
            })
        }
        for name in [UIApplication.willResignActiveNotification, UIScene.willDeactivateNotification,
                     UIApplication.didEnterBackgroundNotification, UIScene.didEnterBackgroundNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.pauseForegroundActivity()
            })
        }
        lastActiveRefreshUptime = isForegroundActive ? ProcessInfo.processInfo.systemUptime : 0
        refreshController()
        reloadSigning()
        #if !os(visionOS)
        // Clear any transient "Opening…" display left behind before a modal cover or disappear.
        vpnOpenState = .idle
        updateVPNDisplay()
        if isForegroundActive { refreshVPN() }
        #endif
    }

    func stopObserving() {
        observing = false
        isForegroundActive = false
        let nc = NotificationCenter.default
        for token in observers {
            nc.removeObserver(token)
        }
        observers.removeAll()
        stopBatteryTracking()
        signingTimer?.invalidate()
        signingTimer = nil
        #if !os(visionOS)
        vpnOpenAttempt += 1
        // Reset stored transient state without publishing (safe in deinit too).
        vpnOpenState = .idle
        #endif
        sp_vpn_probe_cancel()
    }

    // Suspends all timers, KVO refreshes, and VPN probes whenever the app or scene loses focus or enters
    // the background; didBecomeActive / didActivate resumes them when focus returns.
    private func pauseForegroundActivity() {
        guard observing, !picked else { return }
        isForegroundActive = false
        lastActiveRefreshUptime = 0
        batteryTimer?.invalidate()
        batteryTimer = nil
        signingTimer?.invalidate()
        signingTimer = nil
        #if !os(visionOS)
        vpnOpenAttempt += 1
        #endif
        sp_vpn_probe_cancel()
    }

    private func handleDidBecomeActive() {
        guard observing, !picked else { return }
        isForegroundActive = true
        // Coalesce didBecomeActiveNotification and UIScene.didActivateNotification fired in the same transition.
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastActiveRefreshUptime >= 0.25 else { return }
        lastActiveRefreshUptime = now
        refreshController()
        reloadSigning()
        #if !os(visionOS)
        if vpnOpenState != .idle {
            vpnOpenState = .idle
            updateVPNDisplay()
        }
        refreshVPN()
        #endif
    }

    func refreshController() {
        guard let (primary, snapshot) = Self.readControllerSnapshot() else {
            stopBatteryTracking()
            if controllerStatus != nil { controllerStatus = nil }
            return
        }
        let next = SPStartScreenStatus.formatController(snapshot)
        if controllerStatus != next { controllerStatus = next }
        if observing && !picked {
            updateBatteryTracking(for: primary.battery)
        }
    }

    // Tracks live battery level and charging state while a controller is connected on the visible start
    // screen: KVO for immediate updates when a driver posts them, plus a local-only 5 s in-memory refresh
    // for HID drivers that don't emit KVO on cable plug/unplug. Fully torn down on disconnect or dismiss.
    private func updateBatteryTracking(for battery: GCDeviceBattery?) {
        if observedBattery !== battery {
            batteryObservations.forEach { $0.invalidate() }
            batteryObservations.removeAll()
            observedBattery = battery
            if let battery {
                batteryObservations = [
                    battery.observe(\.batteryLevel, options: []) { [weak self] _, _ in
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.observing, self.isForegroundActive, !self.picked else { return }
                            self.refreshController()
                        }
                    },
                    battery.observe(\.batteryState, options: []) { [weak self] _, _ in
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.observing, self.isForegroundActive, !self.picked else { return }
                            self.refreshController()
                        }
                    },
                ]
            }
        }
        if battery != nil && isForegroundActive {
            if batteryTimer == nil {
                let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                    guard let self, self.observing, self.isForegroundActive, !self.picked,
                          UIApplication.shared.applicationState == .active else { return }
                    self.refreshController()
                }
                timer.tolerance = 1.0
                batteryTimer = timer
            }
        } else {
            batteryTimer?.invalidate()
            batteryTimer = nil
        }
    }

    private func stopBatteryTracking() {
        batteryObservations.forEach { $0.invalidate() }
        batteryObservations.removeAll()
        observedBattery = nil
        batteryTimer?.invalidate()
        batteryTimer = nil
    }

    // Reads GCController state only (no element handlers, no wireless discovery), so nothing interferes
    // with the game client's own GameController setup once a game starts.
    private static func readControllerSnapshot() -> (GCController, SPControllerSnapshot)? {
        let all = GCController.controllers()
        guard !all.isEmpty else { return nil }
        let extended = all.filter { $0.extendedGamepad != nil }
        let pool = extended.isEmpty ? all : extended
        let primary: GCController
        if let current = GCController.current, pool.contains(where: { $0 === current }) {
            primary = current
        } else {
            primary = pool[0]
        }
        let batteryState: SPBatteryState
        let batteryLevel: Float?
        if let battery = primary.battery {
            switch battery.batteryState {
            case .discharging: batteryState = .discharging
            case .charging: batteryState = .charging
            case .full: batteryState = .full
            case .unknown: batteryState = .unknown
            @unknown default: batteryState = .unknown
            }
            batteryLevel = battery.batteryLevel
        } else {
            batteryState = .unknown
            batteryLevel = nil
        }
        let snapshot = SPControllerSnapshot(
            vendorName: primary.vendorName,
            productCategory: primary.productCategory,
            batteryState: batteryState,
            batteryLevel: batteryLevel,
            extraControllerCount: max(0, pool.count - 1)
        )
        return (primary, snapshot)
    }

    #if !os(visionOS)
    private func refreshVPN() {
        guard observing, isForegroundActive, !picked else { return }
        sp_vpn_probe_start { [weak self] err in
            guard let self, self.observing, self.isForegroundActive, !self.picked else { return }
            let next = SPStartScreenStatus.vpnReadiness(fromErrno: err)
            self.vpnReadiness = next
            if next == .ready || next == .serviceRefused {
                self.vpnOpenState = .idle
            }
            self.updateVPNDisplay()
        }
    }

    private func updateVPNDisplay() {
        let next = SPStartScreenStatus.formatVPN(readiness: vpnReadiness, openState: vpnOpenState, allowShortcut: true)
        if vpnStatus != next { vpnStatus = next }
    }

    func openLocalDevVPN() {
        guard observing, isForegroundActive, !picked else { return }
        vpnOpenAttempt += 1
        let attempt = vpnOpenAttempt
        vpnOpenState = .opening
        updateVPNDisplay()
        sp_vpn_open_app { [weak self] opened in
            guard let self, self.observing, self.isForegroundActive, !self.picked,
                  self.vpnOpenAttempt == attempt else { return }
            if !opened {
                self.vpnOpenState = .unavailable
                self.updateVPNDisplay()
                return
            }
            // One-shot safety net (e.g. iPad Split View / Stage Manager where Slashplayed stays active while
            // LocalDevVPN opens beside it): never leave the pill stuck on "Opening LocalDevVPN…".
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, self.observing, self.isForegroundActive, !self.picked,
                      UIApplication.shared.applicationState == .active,
                      self.vpnOpenAttempt == attempt, self.vpnOpenState == .opening else { return }
                self.vpnOpenState = .idle
                self.updateVPNDisplay()
                self.refreshVPN()
            }
        }
    }
    #endif

    func reloadSigning() {
        let legacyNote = sp_profiles_note() as String?
        let nextSignIn = sp_profiles_need_signin()
        let nextRenewFailed = sp_profiles_renew_failed()
        var ttlDays = 0
        var certLimits = ObjCBool(false)
        if let expiry = sp_profile_expiry_details(&ttlDays, &certLimits) {
            cachedSigning = (expiry: expiry, ttlDays: ttlDays, certLimits: certLimits.boolValue || sp_profiles_certificate_gone(),
                             tokenExpiry: sp_apple_token_expiry(), needsSignIn: nextSignIn,
                             renewFailed: nextRenewFailed, legacyNote: legacyNote)
            refreshCachedSigning()
        } else {
            cachedSigning = nil
            signingTimer?.invalidate()
            signingTimer = nil
            if signingStatus != nil { signingStatus = nil }
            if note != legacyNote { note = legacyNote }
            if offersSignIn != nextSignIn { offersSignIn = nextSignIn }
        }
    }

    // Re-formats the cached signing expiry without disk or keychain I/O, and schedules one boundary tick
    // so an idle start screen transitions smoothly across hour, day, token-expiry, and expiry thresholds.
    private func refreshCachedSigning() {
        signingTimer?.invalidate()
        signingTimer = nil
        guard let cached = cachedSigning else { return }
        let now = Date()
        let nextStatus = SPStartScreenStatus.formatSigning(
            expiry: cached.expiry,
            now: now,
            profileTTLDays: cached.ttlDays,
            appleTokenExpiry: cached.tokenExpiry,
            needsAppleSignIn: cached.needsSignIn,
            lastRenewalFailed: cached.renewFailed,
            certificateLimitsExpiry: cached.certLimits
        )
        let resolvedNote = SPStartScreenStatus.resolveStartScreenNote(
            legacyNote: cached.legacyNote,
            legacyOffersSignIn: cached.needsSignIn,
            lastRenewalFailed: cached.renewFailed,
            signing: nextStatus
        )
        if signingStatus != nextStatus { signingStatus = nextStatus }
        if note != resolvedNote.text { note = resolvedNote.text }
        if offersSignIn != resolvedNote.offersSignIn { offersSignIn = resolvedNote.offersSignIn }
        if observing, isForegroundActive, !picked,
           let delay = SPStartScreenStatus.nextSigningRefreshDelay(expiry: cached.expiry, now: now,
                                                                   appleTokenExpiry: cached.tokenExpiry) {
            let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                guard let self, self.observing, self.isForegroundActive, !self.picked else { return }
                self.refreshCachedSigning()
            }
            timer.tolerance = min(1.0, delay * 0.1)
            signingTimer = timer
        }
    }

    func reloadStatus() {
        reloadSigning()
        refreshController()
    }

    // The Settings sheet (spsettings.swift), opening in `drill`'s state when one is given ($SP_START_DRILL).
    func openSettings(_ drill: String?, animated: Bool? = nil) {
        guard let host, host.presentedViewController == nil else { return }
        host.present(sp_settings_sheet(flavors, drill, { [weak self] in self?.reloadStatus() }),
                     animated: animated ?? (drill == nil))
    }

    // Quick access from the Signing expiry badge straight to Settings > Signing.
    func openSigningSettings() {
        openSettings("signing", animated: true)
    }

    // The note's Sign In to Apple… (spapple.m's sign-in, its screen spapplescreen.swift).
    func appleSignIn() {
        guard let host, host.presentedViewController == nil else { return }
        host.present(sp_apple_signin { [weak self] _ in self?.reloadStatus() }, animated: true)
    }
}

private struct StartView: View {
    @ObservedObject var model: StartModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var logo = CGSize.zero  // the header's size, as last laid out
    @State private var games: CGFloat = 0  // the games' height at the column's width, as last laid out
    @State private var position = ScrollPosition(edge: .top)
    @State private var dragging = false
    @State private var flash = 0  // the games' scroll indicators, once
    @State private var flashed = false

    var body: some View {
        GeometryReader { geo in
            let window = geo.size
            let hasExtra = model.hasStatus || model.note != nil
            let wide = StartLayout.wide(window, safe: model.safe, big: typeSize.isAccessibilitySize,
                                        hasExtraContent: hasExtra)
            let maxHeaderHeight = StartLayout.maxHeaderHeight(window: window, safe: model.safe, wide: wide)
            let clampedLogo = maxHeaderHeight > 0
                ? CGSize(width: logo.width, height: min(logo.height, maxHeaderHeight))
                : logo
            let layout = StartLayout(window: window, safe: model.safe, big: typeSize.isAccessibilitySize,
                                     wide: wide, header: clampedLogo, games: games)
            let compact = StartLayout.short(window)
            let emblem = StartLayout.emblem(window, wide: wide, hasStatus: model.hasStatus, hasNote: model.note != nil)
            #if os(visionOS)
            let openVPN: (() -> Void)? = nil
            #else
            let openVPN: (() -> Void)? = { model.openLocalDevVPN() }
            #endif
            ZStack(alignment: .topLeading) {
                Header(emblem: emblem, compact: compact, maxHeight: maxHeaderHeight,
                       controller: model.controllerStatus, vpn: model.vpnStatus,
                       signing: model.signingStatus, note: model.note,
                       onOpenVPN: openVPN, onOpenSigning: { model.openSigningSettings() },
                       signIn: model.offersSignIn ? { model.appleSignIn() } : nil)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { logo = $0 }
                    .offset(x: layout.header.minX, y: layout.header.minY)
                gameList(layout)
                gear.offset(x: layout.gear.x, y: layout.gear.y)
            }
            .frame(width: window.width, height: window.height, alignment: .topLeading)
            // The rest, from what's measured after the layout (the header's and the games' sizes), not
            // before: kept, with the scroll position, while a drag is under way; else the games go back to
            // resting at the top of their slot, as they would at the first layout.
            .onChange(of: layout) { _, _ in
                if !dragging { position.scrollTo(edge: .top) }
                // Show that the games scroll, once they've been laid out shorter than they are.
                if !flashed, layout.slot.height > 0, games > layout.slot.height + 1 {
                    flashed = true
                    flash += 1
                }
            }
        }
        .background(ground)
    }

    private func gameList(_ layout: StartLayout) -> some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(model.flavors, id: \.self) { flavor in
                    Button(model.title(flavor)) { model.selectFlavor(flavor) }
                        .buttonStyle(GameButtonStyle(height: 66))
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { games = $0 }
        }
        .scrollPosition($position)
        .scrollBounceBehavior(.always)  // it gives under a drag even when every game fits, as lists do
        .contentMargins(.top, layout.rest.top, for: .scrollContent)
        .contentMargins(.bottom, layout.rest.bottom, for: .scrollContent)
        .contentMargins(.top, layout.rest.top, for: .scrollIndicators)
        .contentMargins(.bottom, layout.rest.bottom, for: .scrollIndicators)
        .scrollIndicatorsFlash(trigger: flash)
        .onScrollPhaseChange { _, phase in dragging = phase == .interacting }
        .frame(width: layout.scroll.width, height: layout.scroll.height)
        .offset(x: layout.scroll.minX, y: layout.scroll.minY)
    }

    // The gear: a gold-framed square, a fixed 44 points, so the symbol doesn't grow with the text size; a
    // long press shows it large instead (the Large Content Viewer).
    private var gear: some View {
        Button { model.openSettings(nil) } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 20, weight: .regular))
                .imageScale(.large)  // UIButtonConfiguration's, which the gear was drawn with
                .foregroundStyle(gold)
                .frame(width: 44, height: 44)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(gold, lineWidth: 1.5))
                .contentShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 4))
        .hoverEffect()
        .accessibilityLabel("Settings")
        .accessibilityShowsLargeContentViewer { Label("Settings", systemImage: "gearshape") }
    }
}

// Its controller: full screen, pinned Dark (as every launcher screen, so the sheet's stock controls and the
// status bar suit the dark ground; a full-screen screen takes its traits from the window, not from the root,
// so each pins itself), and laid out over the whole window: StartLayout keeps the safe area's margins itself,
// from UIKit's insets, as the design's numbers say.
private final class StartHost: UIHostingController<StartView> {
    let model: StartModel

    init(model: StartModel) {
        self.model = model
        _ = sp_face(1, .body, 1, UITraitCollection.current)  // registers Goodmountain for this process
        super.init(rootView: StartView(model: model))
        safeAreaRegions = []
        overrideUserInterfaceStyle = .dark
        modalPresentationStyle = .fullScreen
        model.host = self
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError("not from a storyboard") }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model.startObserving()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        model.stopObserving()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        if model.safe != view.safeAreaInsets { model.safe = view.safeAreaInsets }
    }
}

// spstart.m's: the screen for `flavors` (flavors.plist's order), the `installable` ones reading "Install
// <game>"; `pick` gets the one tapped (each tap: it keeps the first).
@_cdecl("sp_start_screen")
public func startScreen(_ flavors: NSArray, _ installable: NSArray,
                        _ pick: @escaping @convention(block) (NSString) -> Void) -> UIViewController {
    StartHost(model: StartModel(flavors: flavors.compactMap { $0 as? String },
                                installable: Set(installable.compactMap { $0 as? String }), pick: { pick($0 as NSString) }))
}

// spstart.m's, for $SP_START_DRILL: the Settings sheet over the screen, in `drill`'s state.
@_cdecl("sp_start_settings")
public func startSettings(_ screen: UIViewController, _ drill: NSString) {
    (screen as? StartHost)?.model.openSettings(drill as String)
}

// The loopback VPN wait's screen, in SwiftUI (spvpn.m keeps the wait, the connects, the openURL, and which mode
// shows). Its modes (`model.mode`, spvpn.m's sp_vpn_mode):
// - any (0): any app that sends 10.7.0.1 back to this device, as a free team's app always has it: LocalDevVPN,
//   which Slashplayed can turn on by URL; WireGuard with Slashplayed's tunnel (spwireguard.swift), which it can't,
//   since WireGuard has no URL scheme; or another the person set up. The screen speaks to whichever this device
//   has: LocalDevVPN when it's installed and this device has no WireGuard tunnel (`localDevVPN`, spvpn.m's
//   canOpenURL), else WireGuard once its tunnel was handed over (`model.wireguardSetUp`), else the way to set
//   WireGuard up. In a paid team's app (`hasTunnel`), also a way back to Slashplayed's own.
// - own (1): Slashplayed's own (PlugIns/SPTunnel.appex, a paid team's app), which spvpn.m turns on by itself when
//   no other VPN is on, so this shows only when the person has to allow it, didn't, or it didn't come up. With a
//   way to use another VPN instead.
// - choice (2): another VPN is on (Mullvad, Tailscale, WireGuard, ...), so Slashplayed asks before its own takes
//   over, since iOS runs one VPN at a time: Use Slashplayed's VPN, or Keep Mine, which is mode any from then on.
// Each then switches to the refused one as spvpn.m's connects fail (sp_vpn_refused): the VPN on and the device's
// developer services refusing through it, which is what cellular data does (they answer through a loopback VPN
// only on Wi-Fi), with how to get past that and no button: turning the VPN on again doesn't help. spvpn.m sets
// the status line. And the wait for the internet that comes after the helper's attach (NetView), which spvpn.m
// also keeps.
import SwiftUI
import UIKit

final class VPNModel: ObservableObject {
    @Published var refused = false
    @Published var mode = 0  // any, own, or choice (above)
    @Published var wireguardOn = false  // WireGuard answered this launch (sp_vpn_wireguard): the refused state's words
    @Published var wireguardSetUp = false  // this device's WireGuard tunnel was made, so handed over (wgConfigured)
    weak var host: UIViewController?  // the share sheet's presenter
}

private struct VPNView: View {
    @ObservedObject var screen: ScreenModel
    @ObservedObject var model: VPNModel
    let noun: String
    let localDevVPN: Bool
    let hasTunnel: Bool
    let turnOn: () -> Void  // mode any: LocalDevVPN's; mode own: Slashplayed's (Allow again after Don't Allow)
    let useOwn: (Bool) -> Void
    let keepMine: () -> Void
    @State private var dontAskAgain = false

    // What Slashplayed's VPN carries: only 10.7.0.1, which it sends back to this device, so any of the device's own
    // listeners is reachable there, as through LocalDevVPN; nothing else is routed into it.
    private var ownWords: String {
        "Slashplayed prepares the game through a VPN of its own. Only connections to 10.7.0.1, an address that "
            + "leads back to this \(noun), go through it; the rest of your traffic doesn't."
    }

    var body: some View {
        if model.refused {
            LauncherScreen(model: screen, title: "Connect to Wi-Fi", message: refusedMessage) { EmptyView() }
        } else if model.mode == 2 {
            LauncherScreen(model: screen, title: "Use Slashplayed's VPN?",
                           message: "Another VPN is on, and Slashplayed can't reach this \(noun)'s developer services "
                               + "through it. " + ownWords + "\n\nThis \(noun) runs one VPN at a time, so Slashplayed's "
                               + "turns yours off until you turn it on again. Or keep yours, if it's a loopback VPN, and "
                               + "Slashplayed waits for it.") {
                VStack(spacing: 20) {
                    Button("Use Slashplayed's VPN") { useOwn(dontAskAgain) }
                        .buttonStyle(GameButtonStyle(height: 56))
                        .frame(maxWidth: 380)
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Don't ask again", isOn: $dontAskAgain)
                            .foregroundStyle(gold)
                            .tint(gold)
                        Text("Turns off your other VPN at every game start, and it stays off afterwards.")
                            .font(.footnote)
                            .foregroundStyle(gold.opacity(0.75))
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: 380)
                    .background(Octagon(cut: 6).fill(well))
                    .overlay(Octagon(cut: 6).strokeBorder(gold.opacity(0.4), lineWidth: 1))
                    Button("Keep Mine", action: keepMine).foregroundStyle(gold)
                }
            }
        } else if model.mode == 1 {
            // The button tries again: after Don't Allow, or a start that didn't come up.
            LauncherScreen(model: screen, title: "Turn on Slashplayed's VPN",
                           message: ownWords + "\n\nThe first time, your \(noun) asks to add Slashplayed's VPN "
                               + "configuration: tap Allow, and enter your passcode if it asks. Once it's on, the game "
                               + "starts by itself.") {
                VStack(spacing: 20) {
                    Button("Turn On Slashplayed's VPN", action: turnOn)
                        .buttonStyle(GameButtonStyle(height: 56))
                        .frame(maxWidth: 380)
                    Button("Use Another VPN", action: keepMine).foregroundStyle(gold)
                }
            }
        } else if localDevVPN {
            LauncherScreen(model: screen, title: "Turn on LocalDevVPN",
                           message: "Slashplayed prepares the game through LocalDevVPN, and it's off. It doesn't turn itself back on when this \(noun) restarts.\n\nOnce it's on, the game starts by itself.") {
                VStack(spacing: 20) {
                    Button("Turn On LocalDevVPN", action: turnOn)
                        .buttonStyle(GameButtonStyle(height: 56))
                        .frame(maxWidth: 380)
                    backToOwn
                }
            }
        } else if model.wireguardSetUp {
            // No button that turns it on: WireGuard takes no URL. The share again is for a tunnel deleted in WireGuard,
            // the screen's one button, so styled as one (on the iPhone, plain gold text didn't read as a button).
            LauncherScreen(model: screen, title: "Turn on WireGuard", message: wireguardMessage) {
                VStack(spacing: 20) {
                    Button("Add to WireGuard Again", action: share)
                        .buttonStyle(GameButtonStyle(height: 56))
                        .frame(maxWidth: 380)
                    backToOwn
                }
            }
        } else {
            LauncherScreen(model: screen, title: "Turn on your loopback VPN",
                           message: "Slashplayed prepares the game through a loopback VPN, and none is on.\n\nGet WireGuard, "
                               + "free on the App Store, add Slashplayed to it, and turn it on. Or turn on your own loopback "
                               + "VPN. The game then starts by itself.") {
                VStack(spacing: 20) {
                    Button("Add Slashplayed to WireGuard", action: share)
                        .buttonStyle(GameButtonStyle(height: 56))
                        .frame(maxWidth: 380)
                    backToOwn
                }
            }
        }
    }

    // In a paid team's app whose person chose another VPN: the way back.
    @ViewBuilder private var backToOwn: some View {
        if hasTunnel { Button("Use Slashplayed's VPN Instead") { useOwn(false) }.foregroundStyle(gold) }
    }

    private func share() {
        guard let host = model.host else { return }
        wgShare(from: host)
        model.wireguardSetUp = wgConfigured()
    }

    // Where WireGuard is turned on. The headset's Control Center and Settings aren't the iPhone's, so its words name
    // only WireGuard's own switch.
    private var wireguardMessage: String {
        #if os(visionOS)
        "WireGuard's Slashplayed tunnel is off, and Slashplayed can't turn it on. Turn it on in WireGuard, then come "
            + "back: the game starts by itself."
        #else
        "WireGuard's Slashplayed tunnel is off, and Slashplayed can't turn it on. Turn it on in WireGuard, Settings > "
            + "VPN, Control Center, or a Shortcuts Set VPN action, then come back: the game starts by itself.\n\nFor it "
            + "to come on by itself, turn on On-Demand Activation for Wi-Fi in WireGuard."
        #endif
    }

    // Airplane Mode takes cellular data away for the second or two the helper needs: the iPhone, 2026-11-14, with
    // the wait's next connect going through within a second, and the game signing in once it was off again. The
    // headset has no cellular data, so it only needs a Wi-Fi network joined.
    // WireGuard pauses itself with no network (wireguard-apple's "Connectivity offline, pausing backend"), so
    // Airplane Mode with Wi-Fi off takes the loopback away too, and only a Wi-Fi network will do.
    private var refusedMessage: String {
        if model.wireguardOn {
            return "This \(noun)'s developer services answer through WireGuard only on Wi-Fi, and WireGuard pauses with "
                + "no network, so Airplane Mode won't help.\n\nJoin a Wi-Fi network, and the game starts by itself."
        }
        let vpn = model.mode == 1 ? "Slashplayed's VPN" : localDevVPN ? "LocalDevVPN" : "Your VPN"
        #if os(visionOS)
        return "\(vpn) is on, but this \(noun)'s developer services don't answer through it. They answer through a "
            + "loopback VPN only on a Wi-Fi network.\n\nJoin one, and the game starts by itself."
        #else
        return "\(vpn) is on, but this \(noun)'s developer services don't answer through it. They answer through a "
            + "loopback VPN only on Wi-Fi, not over cellular data.\n\nJoin a Wi-Fi network, or turn on Airplane Mode "
            + "for now: Slashplayed says when to turn it off again. The game starts by itself."
        #endif
    }
}

@_cdecl("sp_vpn_screen")
public func vpnScreen(_ noun: NSString, _ localDevVPN: Bool, _ hasTunnel: Bool,
                      _ turnOn: @escaping @convention(block) () -> Void, _ useOwn: @escaping @convention(block) (Bool) -> Void,
                      _ keepMine: @escaping @convention(block) () -> Void) -> UIViewController {
    let screen = ScreenModel(), model = VPNModel()
    let host = LauncherHost(model: screen, view: VPNView(screen: screen, model: model, noun: noun as String,
                                                        localDevVPN: localDevVPN, hasTunnel: hasTunnel, turnOn: turnOn,
                                                        useOwn: useOwn, keepMine: keepMine))
    host.vpn = model
    model.host = host
    model.wireguardSetUp = wgConfigured()
    return host
}

// Which mode shows (above): spvpn.m changes it as the person chooses. A change clears the status line.
@_cdecl("sp_vpn_mode")
public func vpnMode(_ host: UIViewController, _ mode: Int) {
    guard let host = host as? LauncherHost, let model = host.vpn, model.mode != mode else { return }
    model.mode = mode
    host.model.status = ""
}

// Whether WireGuard is the loopback (spvpn.m, from spwireguard.swift's sp_wg_seen): the refused state's words.
@_cdecl("sp_vpn_wireguard")
public func vpnWireGuard(_ host: UIViewController, _ on: Bool) {
    guard let model = (host as? LauncherHost)?.vpn, model.wireguardOn != on else { return }
    model.wireguardOn = on
}

// The wait for the internet once the helper has attached (spvpn.m's sp_net_wait): what to turn back on, a
// spinner, and Start Anyway, quieter, as the newer-build screen's second button is, since waiting is the way on.
private struct NetView: View {
    @ObservedObject var screen: ScreenModel
    let noun: String
    let startAnyway: () -> Void

    var body: some View {
        LauncherScreen(model: screen, title: "Waiting for the Internet", message: message) {
            VStack(spacing: 20) {
                ProgressView().controlSize(.large).tint(gold)
                Button("Start Anyway", action: startAnyway).foregroundStyle(gold)
            }
        }
    }

    private var message: String {
        #if os(visionOS)
        "The game signs in to Battle.net as it starts, and this \(noun) isn't online.\n\nJoin a Wi-Fi network, "
            + "and the game starts by itself."
        #else
        "The game signs in to Battle.net as it starts, and this \(noun) isn't online.\n\nIf you turned on Airplane "
            + "Mode for the VPN, turn it off now (or cellular data back on). The game starts by itself once the "
            + "\(noun) is online."
        #endif
    }
}

@_cdecl("sp_net_screen")
public func netScreen(_ noun: NSString, _ startAnyway: @escaping @convention(block) () -> Void) -> UIViewController {
    let screen = ScreenModel()
    return LauncherHost(model: screen, view: NetView(screen: screen, noun: noun as String, startAnyway: startAnyway))
}

// Which state it shows. A change clears the status line, which spoke to the other one.
@_cdecl("sp_vpn_refused")
public func vpnRefused(_ host: UIViewController, _ refused: Bool) {
    guard let host = host as? LauncherHost, let model = host.vpn, model.refused != refused else { return }
    model.refused = refused
    host.model.status = ""
}

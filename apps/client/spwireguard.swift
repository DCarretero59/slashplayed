// The WireGuard loopback, on the launcher's side (spwg.swift is the reflector itself, the helper's too): this
// device's tunnel config, made here, handed to the WireGuard app with the share sheet, and the launcher's
// reflector, run while no helper request is out.
//
// The config is made on the device, the first time the person asks for it on the VPN screen
// (spvpnscreen.swift), and kept in Library/spwireguard.plist (0600): two X25519 private keys, the reflector's
// and the tunnel's. Not on a computer: the keys never leave the device but into WireGuard, a headset (which
// can't scan a QR code) takes it the same way as an iPad, either companion's setup gets it, and a reinstall
// keeps the container and so the tunnel already in WireGuard. They're credentials of a kind, so never logged
// (only "made"/"shared"), though what they guard is small: the tunnel carries only this device's own traffic
// to 10.7.0.1, to the RemotePairing service, whose own pair-verify and encryption hold either way.
//
// The tunnel: the device is 10.7.0.10, only 10.7.0.1/32 is routed into it (nothing else on the device goes
// through WireGuard, and it has no DNS), its peer is the reflector at 127.0.0.1:51830, and it listens on 51831,
// where each reflector run starts its handshake (spwg.swift). Ports of our own, not SideStore's 51820, so a
// SideStore running its em_proxy doesn't hold ours. No PersistentKeepalive: the reflector starts the
// handshakes, and an idle tunnel (on demand, say) then sends nothing.
import CryptoKit
import Foundation
import UIKit

private let reflectorPort = 51830, tunnelPort = 51831

private func wgSay(_ s: String) { sp_launch_say(s) }

private var keysPath: String { NSHomeDirectory() + "/Library/spwireguard.plist" }

// The two private keys, nil before the person asked for the config.
private func readKeys() -> (reflector: Curve25519.KeyAgreement.PrivateKey, tunnel: Curve25519.KeyAgreement.PrivateKey)? {
    guard let d = FileManager.default.contents(atPath: keysPath),
          let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Data],
          let r = p["reflector"].flatMap({ try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) }),
          let t = p["tunnel"].flatMap({ try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) }) else { return nil }
    return (r, t)
}

// Whether this device has its WireGuard tunnel (made when the person first shared it): the VPN screen then
// speaks to WireGuard, not LocalDevVPN (spvpn.m) or another loopback VPN (spvpnscreen.swift).
func wgConfigured() -> Bool { FileManager.default.fileExists(atPath: keysPath) }

@_cdecl("sp_wg_configured")
public func wgConfiguredC() -> Bool { wgConfigured() }

// The reflector's side, for spwg.swift: this one's and the helper's, in its requests (sp_wg_request).
private func reflectorConfig() -> [String: Any]? {
    guard let k = readKeys() else { return nil }
    return ["key": k.reflector.rawRepresentation, "peer": k.tunnel.publicKey.rawRepresentation,
            "port": reflectorPort, "peerPort": tunnelPort]
}

// The tunnel as WireGuard imports it (wg-quick's format, the one its "Create from file" and share sheet take).
// Named by its file: "Slashplayed".
func wgConfigText(tunnel: Curve25519.KeyAgreement.PrivateKey, reflector: Curve25519.KeyAgreement.PublicKey) -> String {
    """
    [Interface]
    PrivateKey = \(tunnel.rawRepresentation.base64EncodedString())
    Address = 10.7.0.10/32
    ListenPort = \(tunnelPort)

    [Peer]
    PublicKey = \(reflector.rawRepresentation.base64EncodedString())
    AllowedIPs = 10.7.0.1/32
    Endpoint = 127.0.0.1:\(reflectorPort)

    """
}

// ---- the launcher's reflector

private let queue = DispatchQueue(label: "spwireguard")
private var reflector: SPWGReflector?
private var paused = 0
private var failedAt = -Double.infinity
private var seen = false  // a handshake went through this launch: WireGuard is the loopback
// All four only on `queue`.

private func startLocked() {
    guard paused == 0, reflector == nil, CFAbsoluteTimeGetCurrent() - failedAt > 5, let config = reflectorConfig() else { return }
    let r = SPWGReflector(config, say: wgSay)
    // The helper's reflector closes its port before its reply, so this binds at once unless one is still going.
    if r?.start(bindWait: 1) == true { reflector = r } else { failedAt = CFAbsoluteTimeGetCurrent() }
}

private func noteSeen() {
    if !seen, reflector?.connected == true { seen = true }
}

// spvpn.m, before its connects: the launcher's reflector, when there's a config and no request is out.
// Asynchronous: the connect that follows waits long enough for the handshake (a SYN is sent again after 1 s).
@_cdecl("sp_wg_ensure")
public func wgEnsure() { queue.async { noteSeen(); startLocked() } }

// spjit.m, around each helper request: the helper runs its own reflector for the request's tunnel, on the same
// port, so this one stops first (and has stopped when this returns) and starts again after the reply.
@_cdecl("sp_wg_pause")
public func wgPause() {
    queue.sync {
        noteSeen()
        paused += 1
        reflector?.stop()
        reflector = nil
    }
}

@_cdecl("sp_wg_resume")
public func wgResume() { queue.async { paused -= 1; startLocked() } }

// What the helper needs for its reflector: nil until WireGuard has answered this launch, so a person on
// another loopback VPN who once set up WireGuard doesn't have each request wait for a tunnel that's off.
@_cdecl("sp_wg_request")
public func wgRequest() -> NSDictionary? {
    queue.sync { noteSeen(); return seen ? reflectorConfig() as NSDictionary? : nil }
}

// Whether WireGuard is the loopback this launch (spvpn.m's screens say what fits it).
@_cdecl("sp_wg_seen")
public func wgSeen() -> Bool { queue.sync { noteSeen(); return seen } }

// ---- the hand-over: the share sheet, with the config as Slashplayed.conf (WireGuard opens .conf files, and
// "Save to Files" keeps it for WireGuard's "Create from file or archive"). The file is in tmp/ only while the
// sheet is up.

func wgShare(from host: UIViewController) {
    var keys = readKeys()
    if keys == nil {
        let made = (reflector: Curve25519.KeyAgreement.PrivateKey(), tunnel: Curve25519.KeyAgreement.PrivateKey())
        let plist: [String: Data] = ["reflector": made.reflector.rawRepresentation, "tunnel": made.tunnel.rawRepresentation]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0),
              FileManager.default.createFile(atPath: keysPath, contents: data, attributes: [.posixPermissions: 0o600]) else {
            wgSay("wireguard: couldn't write Library/spwireguard.plist")
            return
        }
        keys = made
        wgSay("wireguard: made this device's tunnel config")
        wgEnsure()
    }
    guard let keys else { return }
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("spwireguard", isDirectory: true)
    let file = dir.appendingPathComponent("Slashplayed.conf")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard FileManager.default.createFile(atPath: file.path, contents: Data(wgConfigText(tunnel: keys.tunnel,
              reflector: keys.reflector.publicKey).utf8), attributes: [.posixPermissions: 0o600]) else {
        wgSay("wireguard: couldn't write the config to share")
        return
    }
    let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
    sheet.completionWithItemsHandler = { activity, completed, _, _ in
        try? FileManager.default.removeItem(at: dir)
        wgSay("wireguard: share sheet \(completed ? "sent the config to \(activity?.rawValue ?? "something")" : "closed")")
    }
    // An iPad shows it as a popover, which needs an anchor.
    sheet.popoverPresentationController?.sourceView = host.view
    sheet.popoverPresentationController?.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.maxY - 80, width: 1, height: 1)
    host.present(sheet, animated: true)
}

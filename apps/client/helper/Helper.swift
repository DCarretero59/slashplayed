// SPJitHelper.appex: the on-device JIT helper the device app bundles, a classic app extension (PlugIns/,
// NSExtensionPointIdentifier com.apple.ar.viewer), which the app's launcher starts by bundle ID with
// NSExtension's private request calls (apps/client/spjit.m; research/jittest/helper_host.swift in the
// experiments, which build this same source). A process can't service its own debugger stops, so this is
// the second process: attached to the app, it services the app's brk #0xf00d requests.
//
// Classic, not ExtensionKit: visionOS's installd refuses an extension on an extension point the app
// defines ("does not specify an Apple extension point"), so the helper claims Apple's AR viewer point, as
// LiveContainer's LiveProcess does. Nothing else ever starts it: its activation rule is FALSEPREDICATE.
//
// One request, one reply, both as the item's userInfo; each request is a new helper process. "op" picks
// the work:
//   "ping"   (h1) the helper's pid, and its TCP connects to the loopback VPN's RemotePairing endpoint and
//            to Apple's signing server.
//   "status" (h2) the tunnel (from "pairing" and "endpoints"): which endpoint worked, TXM, and the
//            mounted developer disk image, if any ("mounted").
//   "mount"  personalize and mount the disk image from "ddi" (paths relative to its Restore directory →
//            contents).
//   "attach" (h3, h4) attach to "pid" and service its requests; the reply comes once it has detached.
//   "profiles" installs each profile in "install" (if any) through misagent over RSD, then lists every
//            profile on the device as "profiles": dictionaries of "uuid", "appid" (the profile's
//            application-identifier, team prefix included), and "expires". How the app renews its own
//            signing with no host (spjit.m's sp_jit_profiles): iOS opens an app on any valid installed
//            profile for its App ID, not only the one it embeds (research/isideload, step 4; jittest h5).
//   "relaunch" launches the app "bundle" with no arguments through CoreDevice's app service once the
//            app's process "pid" has exited on its own (Device.swift's relaunch says why not the service's
//            terminate-existing): how a game's Exit Game gets back to the start screen (spjit.m's
//            sp_relaunch). The app doesn't wait for the reply; the helper outlives it.
//   "power"  reads the battery's gauge through the diagnostics relay every "meterEvery" seconds and sends the
//            numbers to the app over loopback ("meterPort", "meterToken"), until the app closes that connection
//            (Power.swift). Only with SP_POWER_METER set.
//   "pair"   the headset only: pair-setup with visionOS's manual pairing service at "endpoints", the code
//            from the app over loopback ("pinPort", "pinToken"); the new record is the reply's "pairing",
//            proved with a tunnel through "tunnelEndpoints" (Pair.swift).
// Any op may carry "wireguard", the WireGuard loopback's reflector config (spwg.swift): the helper then runs
// the reflector for the request.
// The reply has "ok" and "summary", and the helper's log lines in "log", since there's no channel to
// stream them; "rejected" when the device didn't accept the pairing record. The pairing record is parsed
// in memory and never logged or written to disk.
import Foundation
#if SP_IDEVICE
import idevice  // the profiles op's misagent calls (below)
#endif

@objc(SPHelper)
final class SPHelper: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let request = (context.inputItems.first as? NSExtensionItem)?.userInfo ?? [:]
        // The relaunch's work comes after its host has exited (Device.swift's relaunch). PlugInKit ends an
        // extension whose host connection goes with SIGTERM, and RunningBoard suspends one nothing holds up:
        // an expiring activity, the call made for an extension's work that outlives its host, holds it.
        if request["op"] as? String == "relaunch" {
            signal(SIGTERM, SIG_IGN)
            ProcessInfo.processInfo.performExpiringActivity(withReason: "relaunch") { expired in
                if !expired { SPHelper.respond(request, context) }
            }
            return
        }
        DispatchQueue.global().async { SPHelper.respond(request, context) }
    }

    private static func respond(_ request: [AnyHashable: Any], _ context: NSExtensionContext) {
        var lines: [String] = []
        var reply: [String: Any] = ["pid": Int(getpid())]
        // With WireGuard ("wireguard": spwg.swift's config, from the launcher's spwireguard.swift), this
        // process's own reflector carries the request's tunnel: the launcher's stopped for the request, and
        // during the attach the launcher is stopped itself. Up before the tunnel, so its first connect doesn't
        // wait out a SYN's resend, and closed before the reply, so the launcher's can bind its port again.
        let wireguard = (request["wireguard"] as? [String: Any]).flatMap { SPWGReflector($0) }
        if let wireguard, wireguard.start(bindWait: 3), !wireguard.waitReady(1) {
            lines.append("wireguard: no handshake within 1 s (is the WireGuard tunnel off?)")
        }
        do {
            reply["summary"] = try SPHelper.handle(request, &reply, log: { lines.append($0) })
            reply["ok"] = true
        } catch {
            reply["ok"] = false
            reply["summary"] = "\(error)"
            if (error as? HelperError)?.rejected == true { reply["rejected"] = true }
        }
        lines += wireguard?.stop() ?? []
        reply["log"] = lines
        let item = NSExtensionItem()
        item.userInfo = reply
        context.completeRequest(returningItems: [item], completionHandler: nil)
    }

    private static func handle(_ request: [AnyHashable: Any], _ reply: inout [String: Any],
                               log: (String) -> Void) throws -> String {
        let op = request["op"] as? String ?? "ping"
        if op == "ping" {
            reply["home"] = NSHomeDirectory()
            reply["gs"] = tcpProbe(host: "gs.apple.com", port: 80, timeoutMs: 5000)
            return tcpProbe(host: "10.7.0.1", port: 49152, timeoutMs: 3000)
        }
#if SP_IDEVICE
        if op == "pair" {
            // The code's listener keeps `log` only for the pairing's length.
            let data = try withoutActuallyEscaping(log) { log in
                try pair(endpoints: request["endpoints"] as? [String] ?? [],
                         tunnelEndpoints: request["tunnelEndpoints"] as? [String] ?? ["10.7.0.1:49152"],
                         pinPort: UInt16(truncatingIfNeeded: request["pinPort"] as? Int ?? 0),
                         pinToken: request["pinToken"] as? String ?? "", log: log)
            }
            reply["pairing"] = data
            return "paired: a \(data.count)-byte record"
        }
        let tunnel = try Tunnel.open(pairing: request["pairing"] as? Data ?? Data(),
            endpoints: request["endpoints"] as? [String] ?? [], log: log)
        reply["endpoint"] = tunnel.endpoint
        switch op {
        case "status":
            let txm = txmPresent().map { $0 ? "TXM" : "no TXM" } ?? "TXM unknown (registry unreadable)"
            let ddi = try mountedDDI(tunnel)
            reply["mounted"] = ddi != nil
            return "\(tunnel.endpoint), \(txm), developer disk image: \(ddi ?? "none mounted")"
        case "mount":
            return try mountDeveloperDiskImage(tunnel, files: request["ddi"] as? [String: Data] ?? [:], log: log)
        case "attach":
            return try serve(pid: Int32(request["pid"] as? Int ?? 0), tunnel: tunnel, log: log)
        case "profiles":
            let (summary, list) = try profiles(tunnel, install: request["install"] as? [Data] ?? [], log: log)
            reply["profiles"] = list
            return summary
        case "relaunch":
            return try relaunch(tunnel, bundle: request["bundle"] as? String ?? "",
                                pid: Int32(request["pid"] as? Int ?? 0), log: log)
        case "power":
            // Nothing waits for a reading, so none needs a fast core.
            pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0)
            return try powerMeter(port: UInt16(truncatingIfNeeded: request["meterPort"] as? Int ?? 0),
                                  token: request["meterToken"] as? String ?? "",
                                  every: request["meterEvery"] as? Double ?? 10, log: log,
                                  relay: { try DiagnosticsRelay(tunnel).ask })
        default:
            throw HelperError("unknown op \(op)")
        }
#else
        throw HelperError("this helper was built without idevice: run scripts/build-idevice.sh, then build.sh")
#endif
    }
}

#if !SP_IDEVICE
struct HelperError: Error, CustomStringConvertible {
    let description: String
    let rejected = false
    init(_ description: String) { self.description = description }
}
#endif

// Connect only, no data: "connected", or the errno, with the time it took (a name is resolved first, IPv4).
// Non-blocking with a poll so an unrouted address can't hang the reply.
func tcpProbe(host: String, port: UInt16, timeoutMs: Int32) -> String {
    let t = DispatchTime.now().uptimeNanoseconds
    func took() -> String { String(format: "%.0f ms", Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6) }
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    var info: UnsafeMutablePointer<addrinfo>?
    let gai = getaddrinfo(host, String(port), &hints, &info)
    guard gai == 0, let info else { return "resolve: \(String(cString: gai_strerror(gai))) after \(took())" }
    defer { freeaddrinfo(info) }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    if fd < 0 { return "socket: errno \(errno) (\(String(cString: strerror(errno))))" }
    defer { close(fd) }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    let r = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
    var err = r == 0 ? 0 : errno
    if err == EINPROGRESS {
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let n = poll(&p, 1, timeoutMs)
        if n == 0 { return "timed out after \(took())" }
        if n < 0 { return "poll: errno \(errno) (\(String(cString: strerror(errno))))" }
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
    }
    if err == 0 { return "connected in \(took())" }
    return "errno \(err) (\(String(cString: strerror(err)))) after \(took())"
}

#if SP_IDEVICE
// misagent through the tunnel's RSD (com.apple.misagent.shim.remote): the installs, then the list. Profiles
// hold no secret (their certificates and UDIDs are known to the team), but the log gives counts and UUIDs only.
// A profile misagent refuses stops the op: the app's own renewal hands over only its own, so a refusal is news.
func profiles(_ tunnel: Tunnel, install: [Data], log: (String) -> Void) throws -> (String, [[String: Any]]) {
    var client: OpaquePointer?
    try check("misagent", misagent_connect_rsd(tunnel.adapter, tunnel.handshake, &client))
    defer { misagent_client_free(client) }
    let t = now()
    for profile in install {
        try profile.withUnsafeBytes { raw in
            try check("misagent install", misagent_install(client, raw.bindMemory(to: UInt8.self).baseAddress, profile.count))
        }
    }
    if !install.isEmpty {
        log(String(format: "misagent: installed %d profiles (%d bytes) in %.2f s", install.count,
                   install.reduce(0) { $0 + $1.count }, now() - t))
    }
    var raw: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
    var lens: UnsafeMutablePointer<Int>?
    var count = 0
    try check("misagent copy", misagent_copy_all(client, &raw, &lens, &count))
    defer { misagent_free_profiles(raw, lens, count) }
    let list: [[String: Any]] = (0..<count).compactMap { i in
        guard let p = raw?[i], let n = lens?[i] else { return nil }
        return profileInfo(Data(bytes: p, count: n))
    }
    log("misagent: \(count) profiles on the device")
    return ("misagent: \(install.count) installed, \(count) on the device", list)
}

// A profile's UUID, App ID, and expiry, from the plist inside its CMS envelope (unverified: misagent and
// iOS verify it; this only reads which app it's for). Nil for one that doesn't parse.
func profileInfo(_ d: Data) -> [String: Any]? {
    guard let a = d.range(of: Data("<?xml".utf8)), let b = d.range(of: Data("</plist>".utf8)), a.lowerBound < b.lowerBound,
          let plist = try? PropertyListSerialization.propertyList(from: d[a.lowerBound..<b.upperBound], format: nil)
            as? [String: Any],
          let uuid = plist["UUID"] as? String, let expires = plist["ExpirationDate"] as? Date,
          let appid = (plist["Entitlements"] as? [String: Any])?["application-identifier"] as? String else { return nil }
    return ["uuid": uuid, "appid": appid, "expires": expires]
}
#endif

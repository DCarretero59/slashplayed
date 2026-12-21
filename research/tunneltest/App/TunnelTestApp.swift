// SPTunnelTest: turns on the bundled loopback tunnel (Tunnel/SPTunnelProvider.swift) from the app itself, with
// NETunnelProviderManager, and checks the device's RemotePairing service answers through it at 10.7.0.1, as
// the launcher's wait does (apps/client/spvpn.m). Each step logs to the screen and Documents/sptunnel.log.
//
// The first run adds the VPN configuration, which iOS asks the person to allow (and may ask for the
// passcode); later runs find it and only start it. Arguments: "stop" stops the tunnel and exits.
import NetworkExtension
import SwiftUI

let peerHost = "10.7.0.1", rpPort: UInt16 = 49152

@main
struct TunnelTestApp: App {
    @StateObject var run = Run()
    var body: some Scene {
        WindowGroup {
            ScrollView {
                Text(run.text).font(.system(.footnote, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            .task { await run.go() }
        }
    }
}

@MainActor
final class Run: ObservableObject {
    @Published var text = ""
    let start = Date()
    let logURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appending(path: "sptunnel.log")

    func say(_ s: String) {
        let line = String(format: "%6.2f ", Date().timeIntervalSince(start)) + s
        text += line + "\n"
        NSLog("sptunnel: %@", s)
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(Data((line + "\n").utf8)); try? h.close()
        } else {
            try? Data((line + "\n").utf8).write(to: logURL)
        }
    }

    var tunnelID: String { Bundle.main.bundleIdentifier! + ".tunnel" }

    func go() async {
        say("--- \(Date()) \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)")
        say("before: \(peerHost):\(rpPort) \(probe())")
        do {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            say("configurations: \(all.count)")
            var m = all.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == tunnelID }
            if CommandLine.arguments.contains("stop") {
                m?.connection.stopVPNTunnel()
                say("stopped")
                return
            }
            if m == nil || m?.isEnabled == false {
                let mm = m ?? NETunnelProviderManager()
                let proto = NETunnelProviderProtocol()
                proto.providerBundleIdentifier = tunnelID
                proto.serverAddress = peerHost  // shown in Settings > VPN; the provider doesn't use it
                mm.protocolConfiguration = proto
                mm.localizedDescription = "SPTunnelTest"
                mm.isEnabled = true
                say(m == nil ? "saving a new configuration (iOS asks to allow it)" : "enabling the configuration")
                let t = Date()
                try await mm.saveToPreferences()
                say(String(format: "saved after %.1f s", Date().timeIntervalSince(t)))
                // A saved manager has to be loaded again before it starts (NEVPNErrorConfigurationInvalid otherwise).
                try await mm.loadFromPreferences()
                m = mm
            }
            guard let m else { return }
            say("status: \(name(m.connection.status))")
            if m.connection.status != .connected {
                let t = Date()
                try m.connection.startVPNTunnel()
                while m.connection.status != .connected && Date().timeIntervalSince(t) < 15 {
                    try await Task.sleep(for: .milliseconds(50))
                }
                say(String(format: "status: %@ after %.2f s", name(m.connection.status), Date().timeIntervalSince(t)))
            }
            for _ in 0..<3 {
                say("through the tunnel: \(peerHost):\(rpPort) \(probe())")
                try await Task.sleep(for: .milliseconds(300))
            }
        } catch {
            say("error: \(error as NSError)")
        }
    }

    func name(_ s: NEVPNStatus) -> String {
        switch s {
        case .invalid: "invalid"; case .disconnected: "disconnected"; case .connecting: "connecting"
        case .connected: "connected"; case .reasserting: "reasserting"; case .disconnecting: "disconnecting"
        @unknown default: "\(s.rawValue)"
        }
    }

    // A TCP connect within 3 s, as spvpn.m's connect_errno: "connects" or the errno.
    func probe() -> String {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET); a.sin_port = rpPort.bigEndian
        inet_pton(AF_INET, peerHost, &a.sin_addr)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let t = Date()
        var err: Int32 = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        } == 0 ? 0 : errno
        if err == EINPROGRESS {
            var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            var len = socklen_t(MemoryLayout<Int32>.size)
            err = poll(&p, 1, 3000) == 1 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 ? err : ETIMEDOUT
        }
        let ms = Int(Date().timeIntervalSince(t) * 1000)
        return err == 0 ? "connects (\(ms) ms)" : "errno \(err) (\(String(cString: strerror(err)))) after \(ms) ms"
    }
}

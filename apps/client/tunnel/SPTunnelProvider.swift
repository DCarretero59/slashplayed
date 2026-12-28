// SPTunnel.appex: Slashplayed's own loopback VPN, a packet-tunnel extension the device app bundles on a paid
// team (a free Personal Team's profiles can't have Network Extensions, so its app has no tunnel and uses
// WireGuard or another loopback VPN: spvpn.m). The launcher turns it on with NETunnelProviderManager when the
// JIT helper can't reach 10.7.0.1 (spvpn.m's tunnel_on), so the person never leaves the app; iOS asks once to
// allow the configuration. research/tunneltest is the experiment behind it.
//
// Written for Slashplayed, not copied: the technique is LocalDevVPN's (github.com/jkcoxson/LocalDevVPN, its
// packet tunnel, by the SideStore Team), credited in the app's Acknowledgements; its code isn't used, since
// its license, the SideStore Team's StosVPN License, adds attribution and no-rebranding terms to MIT.
//
// The device gets an address on the tunnel (local) and one route into it, peer/32. A connect to peer leaves
// through the tunnel, and this provider writes every IPv4 packet straight back with its source and
// destination swapped. So the SYN from local:x to peer:49152 comes back in as a SYN from peer:x to
// local:49152, which the device's own RemotePairing listener accepts as a peer on a network interface; its
// reply goes out to peer:x and comes back as from peer:49152 to local:x, the connecting socket's own. Ports
// stay put, and both checksums hold: the IPv4 header's and TCP's pseudo-header's are sums, the same in either
// order. Nothing else is routed here, so the internet goes the way it would without the tunnel.
import NetworkExtension

private let local = "10.7.1.1", peer = "10.7.0.1"

// The Info.plist's NSExtensionPrincipalClass names it without a module (build-tunnel.sh compiles one file).
@objc(SPTunnelProvider)
final class SPTunnelProvider: NEPacketTunnelProvider {
    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: peer)
        let v4 = NEIPv4Settings(addresses: [local], subnetMasks: ["255.255.255.255"])
        v4.includedRoutes = [NEIPv4Route(destinationAddress: peer, subnetMask: "255.255.255.255")]
        settings.ipv4Settings = v4
        setTunnelNetworkSettings(settings) { error in
            completionHandler(error)
            if error == nil { self.turnAround() }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    // Reads a batch, reflects only valid IPv4 packets between local (10.7.1.1) and peer (10.7.0.1)
    // with source and destination swapped, and drops unexpected stray packets.
    private func turnAround() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            var back: [Data] = []
            var backProtos: [NSNumber] = []
            back.reserveCapacity(packets.count)
            backProtos.reserveCapacity(packets.count)
            for (packet, proto) in zip(packets, protocols) {
                guard packet.count >= 20, packet[packet.startIndex] >> 4 == 4 else { continue }
                let s = packet.startIndex
                guard packet[s + 12] == 10, packet[s + 13] == 7, packet[s + 14] == 1, packet[s + 15] == 1,
                      packet[s + 16] == 10, packet[s + 17] == 7, packet[s + 18] == 0, packet[s + 19] == 1 else {
                    continue
                }
                var p = packet
                p.withUnsafeMutableBytes { b in
                    for i in 12..<16 { b.swapAt(i, i + 4) }
                }
                back.append(p)
                backProtos.append(proto)
            }
            if !back.isEmpty {
                self.packetFlow.writePackets(back, withProtocols: backProtos)
            }
            self.turnAround()
        }
    }
}

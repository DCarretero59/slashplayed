// The loopback tunnel: Slashplayed's own replacement for LocalDevVPN's (README.md). Written for Slashplayed,
// not copied: the technique is LocalDevVPN's (github.com/jkcoxson/LocalDevVPN, TunnelProv), credited there.
//
// The device gets an address on the tunnel (LOCAL) and one route into it, PEER/32. A connect to PEER leaves
// through the tunnel; this provider writes every IPv4 packet straight back with its source and destination
// swapped. So the SYN from LOCAL:x to PEER:49152 comes back in as a SYN from PEER:x to LOCAL:49152, which the
// device's own RemotePairing listener accepts as a peer on a network interface; its reply goes out to PEER:x and
// comes back as from PEER:49152 to LOCAL:x, the connecting socket's own. Ports stay put, and both checksums
// hold: the IPv4 header's and TCP's pseudo-header are sums, the same in either order.
import NetworkExtension

let local = "10.7.1.1", peer = "10.7.0.1"

final class SPTunnelProvider: NEPacketTunnelProvider {
    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: peer)
        let v4 = NEIPv4Settings(addresses: [local], subnetMasks: ["255.255.255.255"])
        // Only PEER: everything else, the internet included, goes the way it would without the tunnel.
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

    // Reads a batch, writes it back turned around, and reads again. readPackets calls back once per batch.
    private func turnAround() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            let back = packets.map { packet -> Data in
                // IPv4 only (the route is IPv4), with a whole header: source at 12, destination at 16.
                guard packet.count >= 20, packet[packet.startIndex] >> 4 == 4 else { return packet }
                var p = packet
                p.withUnsafeMutableBytes { b in
                    for i in 12..<16 { b.swapAt(i, i + 4) }
                }
                return p
            }
            self.packetFlow.writePackets(back, withProtocols: protocols)
            self.turnAround()
        }
    }
}

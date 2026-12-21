# tunneltest: a loopback VPN of our own

Can Slashplayed carry its own packet-tunnel extension, so the JIT helper reaches the device's developer
services at 10.7.0.1 (apps/client/spvpn.m) without LocalDevVPN, which Apple pulled from the App Store
(issue #171)? SPTunnelTest is an app and its extension, `SPTunnel.appex`, built from our own code.

- `Tunnel/SPTunnelProvider.swift`: the provider. It routes 10.7.0.1/32 into the tunnel, with 10.7.1.1 as the
  device's tunnel address, and writes each IPv4 packet back with its source and destination swapped, so a
  connect to 10.7.0.1 reaches the device's own listeners. The technique is LocalDevVPN's
  ([TunnelProv](https://github.com/jkcoxson/LocalDevVPN)); the code is written here, since LocalDevVPN's
  current license adds attribution and no-rebranding terms to MIT.
- `App/TunnelTestApp.swift`: the app. It adds the VPN configuration with `NETunnelProviderManager`, starts it
  (no app switch), and connects to 10.7.0.1:49152 as the launcher's wait does. Its log is the screen and
  `Documents/sptunnel.log`. The argument `stop` stops the tunnel.
- `project.yml`, `build.sh`: built with Xcode's automatic signing, as the companion's stub is, so the
  build also shows what the team's profiles can carry.

## Running it

```sh
SP_PLATFORM=ios SP_DEVICE=<udid> research/tunneltest/build.sh      # paid team: builds, provisions, installs
xcrun devicectl device process launch --device <udid> --terminate-existing com.strawdynamics.sptunneltest
xcrun devicectl device copy from --device <udid> --domain-type appDataContainer \
  --domain-identifier com.strawdynamics.sptunneltest --source Documents/sptunnel.log --destination /tmp/sptunnel.log
SP_PLATFORM=ios SP_TEAM=<personal team> SP_ID_PREFIX=<prefix> SP_NO_INSTALL=1 research/tunneltest/build.sh   # a free team
```

The first launch asks the person to allow the VPN configuration (and may ask for the passcode); the
app waits on that answer. Later launches only start it.

## Results (2026-12-13, Xcode 27.2)

- **Paid team**: Xcode enabled Network Extensions on both App IDs and made both profiles
  with `packet-tunnel-provider`; the signed app and extension claim it. iOS and visionOS both build and
  provision.
- **The tunnel works on the iPhone 13 Pro** (iOS 27.2.1). After the person allowed "Add VPN Configurations"
  and entered the passcode, `startVPNTunnel()` reached connected in 0.48 s, and three TCP connects to
  10.7.0.1:49152 went through it in 2 ms each. Starting it took over from the other loopback VPN that
  was on (iOS runs one at a time), so those connects went through ours.
- **Free Personal Team**: refused before any profile: "Personal development teams, including "…", do not
  support the Network Extensions capability."
- **The JIT helper attaches through it** (iPhone 13 Pro, 2026-12-13): with only this tunnel on, a Classic
  launch's helper brought its RemotePairing tunnel up through 10.7.0.1:49152 in 0.25 s, attached in 1.1 s,
  and prepared 2832 pages with none failed, as through LocalDevVPN.
- **A tunnel left on for hours can go stale**: hours after the first run it still said connected, but
  connects through it timed out (errno 60). Stopping and starting it fixed that at once (connected in
  0.11 s, connects in 0 to 2 ms), so the device app restarts a tunnel that says it's on when nothing
  answers through it (apps/client/spvpn.m).
- Not yet run: cellular data, and visionOS on the headset.
- The device app carries this tunnel now, on a paid team (apps/client/tunnel).

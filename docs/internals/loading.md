# Running the client

How the device runs the game's unchanged, unsigned Mac client: executable memory under TXM, the
on-device debugger that makes it possible, and spguest, the loader.

## Executable memory under TXM

The client rewrites its own code at startup: it makes regions of its own `__TEXT` writable, writes
new code there, and makes them executable again. On macOS that's ordinary. On M2-era devices running
visionOS 26+/iPadOS 26+, the Trusted Execution Monitor (TXM) decides what may execute, and no
certificate a third party can get grants `MAP_JIT` there. The M1 iPads predate TXM (the Page
Protection Layer, PPL, enforces code signing there instead), and the path below runs on them too, as
players have found.

What does work, on visionOS 27 and iPadOS 26 alike (measured in `research/jittest`):

- A page that a **debugger** has written to stays `r-x` with maximum protection `rwx`. Code written to
  it afterwards **through a separate read-write alias** (`vm_remap`) executes, at any address,
  including the app's own signed `__TEXT` at its real load address, and keeps working after the
  debugger detaches.
- A page made writable **in place** (`mprotect` RW, or even `vm_protect` with `VM_PROT_COPY`) can
  never be executable again.

So the client's rewrite is serviced through an alias mapping, by the launcher's loader and the libSystem
shim (`shims/system/spsystem.c`):

- The loader reserves the client's span before its code is in it, and asks the debugger, with one
  `brk #0xf00d` (the StikDebug-compatible protocol), to prepare all of `__TEXT` (`prepare_text` in
  `apps/client/spguestlaunch.m`). The debugger writes over every page (`research/jittest/jit.py`, mode
  `bulkx`: raw binary `X` packets, the fewest round trips), then detaches. The loader maps a read-write
  alias of `__TEXT`, copies the client's code in through it, and tells the shim where both are
  (`sp_set_client`).
- The client looks up its memory functions with `dlsym`. The shim's `dlsym` hides
  `pthread_jit_write_protect_np` (no `MAP_JIT` here), so the client takes its plain
  `mprotect`/`memcpy` path, and hands out the shim's own `mprotect` and `memcpy`.
- `mprotect` inside `__TEXT` returns 0 without doing anything, and the shim's `memcpy` writes into
  `__TEXT` through the alias. `__TEXT` itself is never writable.
- Once the rewrite is done, the shim drops the alias's page table entries, so the code doesn't count twice in the app's
  memory limit ([What the footprint is made of](shims.md#what-the-footprint-is-made-of)). The alias stays writable.

A `brk` with no debugger kills the process, so the launcher waits for the helper's attach and checks
`P_TRACED` before the stop. The debugger is needed at every launch (the prepare can't happen after
detach).

## The on-device JIT helper

A process can't service its own debugger stops, so the debugger is a second process: an app extension
bundled in the app (`apps/client/helper`, `PlugIns/SPJitHelper.appex`). It's a classic extension that
claims Apple's AR viewer extension point (`com.apple.ar.viewer`), with an activation rule nothing
matches, because visionOS installs an extension only on one of Apple's points. The launcher starts it
by bundle ID with `NSExtension`'s private request calls, the ones LiveContainer uses; each request is a
new helper process. On a free Personal Team the helper takes one more of the team's weekly App IDs, but
not one of the three app slots a device has for free teams.

The helper reaches the device's own developer services the way a Mac does over the network: it opens
a RemotePairing tunnel through a loopback VPN (any VPN that sends `10.7.0.1` back to the device, such as
LocalDevVPN, at `10.7.0.1:49152`, or the port the device
advertises as `_remotepairing._tcp` when that's refused) with
[idevice](https://github.com/jkcoxson/idevice), linked statically (`scripts/build-idevice.sh`). Through
the tunnel it starts debugserver and speaks the GDB remote protocol to it. The launcher (`spjit.m`)
runs, before the client is loaded:

1. **status**: the tunnel, and whether the developer disk image is mounted.
2. **mount**, only when it isn't: debugserver is in the image. The helper personalizes the image's
   cryptex with Apple's signing server and installs it. On iOS 27 it stays mounted across a reboot.
3. **attach**: the helper attaches, and once the launcher sees `P_TRACED` it starts loading the client.
   The helper services the loader's prepare stop (one byte written to every 16 KB page of `__TEXT`,
   2,800 to 3,300 pages in about 0.1 s) and detaches (`guest: detached`, the line the companion's launch
   follows).

**relaunch** is the way back to the start screen when a game quits: the game can't be unloaded from the
app's process, so the helper asks CoreDevice's app service (`com.apple.coredevice.appservice`, idevice's
`core_device` feature) to launch the app again with no game named, once the app's process has exited on
its own. Not with the service's terminate-existing (`devicectl device process launch
--terminate-existing`): that kills the app and its extensions, then asks SpringBoard to open the app at
once, and SpringBoard can take the request before it has seen the old process die. It answers with the
dying process, CoreDevice reports error 10004 to a helper that's already gone, and the person is left on
the Home Screen. A game's 1 to 2.5 GB process lost that race every time (iPhone, iOS 27.2.1, 2026-11-15).
So the app hands the request to the helper and exits; the helper waits for the app's pid to go
(`kill(pid, 0)` answering `ESRCH`), gives SpringBoard 0.3 s, and launches, trying again when no new
process comes back. An extension doesn't normally outlive its host: PlugInKit ends it with SIGTERM when
the host's connection goes, and RunningBoard suspends it once the host's assertion does. For the
relaunch the helper ignores SIGTERM and does the work in `ProcessInfo`'s expiring activity, which holds
it up; both are needed (each left out, on the iPhone, no relaunch). The new instance is up about a
second after the old one's exit. The client's Exit
Game and Quit end with its `main` returning 0 (it answers `terminate:` with Cancel and shuts down on its
own: `SP_QUIT_DRILL`'s `terminate:`, on the iPhone), and the launcher's exit handler, registered before
the client loads and so run after the client's own, asks for it (`spjit.m`'s `sp_relaunch`); a client
`exit(1)` or a crash just ends the app. Without a
pairing record or with the VPN off the request fails, and the app ends as before. `SP_QUIT_DRILL`
(`run.sh`) has the client quit on its own, and the Settings drill `relaunch` asks from the start screen.

One more request, **profiles**, installs provisioning profiles through misagent over the same tunnel
(`com.apple.misagent.shim.remote`) and lists the device's: iOS opens an app on any valid installed profile
for its App ID, not only the one it embeds, so a renewed profile keeps the app opening with no re-sign
and no reinstall. The launcher's `sp_jit_profiles` hands over only the app's own profiles: the app's, its
helper's, and its tunnel's when it has one.

**power**, only with [`SP_POWER_METER`](shims.md#the-whole-devices-power-sp_power_meter) set, reads the battery's gauge while
the game runs, through the diagnostics relay (`com.apple.mobile.diagnostics_relay.shim.remote`, idevice's
`diagnostics_relay` feature; `helper/Power.swift`). It's the one request that lasts as long as the game: `sppower.m`
starts it at the first stats window. A request has a single reply, so the readings go to the app over a loopback connection
that starts with a token, as the headset's pairing code comes. The relay answers with the whole registry entry; only the
electrical numbers the source names are taken from it. The app closing the connection ends the helper, within 2 s
even when a question to the relay is hanging. A quitting game does that before it asks for the relaunch, whose
helper needs the WireGuard reflector's port.

A launch with the image mounted takes about 1.5 s from start to attached. On iOS the launcher shows the
scene first (see [iPad](shims.md#ipad)), and if the helper can't do its part, the launcher puts the
reason on the scene and doesn't load the client: no pairing record, no image to mount. The VPN off
isn't one of those: before pairing and each status request, the launcher tries a TCP connect to
`10.7.0.1:49152`, and when that fails it turns on its own VPN when the app has one (a paid team's:
[below](#slashplayeds-own-loopback-vpn)), and otherwise shows a screen and waits (`spvpn.m`). The connect, tried again
and again off the main thread, is what ends the wait, whichever app's VPN made it go through. While the VPN is
off, a connect gets no answer, and one begun then may get none once it's on, so the tries overlap
(`spconnect.m`): a new one every 0.25 s for the first 30 s, one a second up to 2 minutes, then one at a time (3 s
each, 1 s between), so a screen left open costs no more than that. Back from the background, where iOS suspended
the app, the wait starts over at the quick rate. On the Mac, against a port that starts answering at a random
moment, a connect goes through a median 0.12 s after that (0.24 at most), where one at a time from the start
took 2.47 s (3.96 at most). Slashplayed doesn't require LocalDevVPN (issue #171: Apple took it off the App Store in December 2026). When
LocalDevVPN is installed (`canOpenURL`, with `localdevvpn` in the app's `LSApplicationQueriesSchemes`),
the screen opens `localdevvpn://enable?scheme=slashplayed`, once by itself and again from its button:
LocalDevVPN turns its VPN on and opens `slashplayed://` (the app's one URL type), back to the app.
Otherwise the screen offers WireGuard, which Slashplayed sets up itself ([below](#the-wireguard-loopback)),
and says to turn on any other loopback VPN in its own app and come back (`run.sh`'s
`SP_VPN_NO_LOCALDEVVPN=1`, and the Settings drills `vpn-other`, `vpn-refused`, `vpn-wireguard`, and
`vpn-wireguard-refused`, show those screens on a device that has LocalDevVPN). A refused connect
(`ECONNREFUSED`, where the VPN off times out) means the VPN is on and the device's services refuse
through it, which is cellular data: the tunnel works only on a joined Wi-Fi network (LocalDevVPN's issue
31), or RemotePairing listening on another port. So a refused connect first browses Bonjour for
`_remotepairing._tcp` and tries each advertised port at `10.7.0.1` (an iPhone on iOS 27.3 beta advertised
50022 and refused 49152). Every port that connects is one of the helper's endpoints from then on, tried in
turn: the device's own service first (the one that resolves to one of its own addresses), then other
devices' (their port reaches whatever listens there on this one, usually nothing), then 49152. Once a
tunnel comes up, its endpoint goes first. The port isn't fixed, so 49152 can also connect to something
that isn't RemotePairing: a status request whose tunnel fails though the connect goes through searches
once more before it gives up. The browse needs local network access (the app's `NSBonjourServices` lists
the type); without it, only 49152 is tried. When no port answers, the screen says to join Wi-Fi or turn on
Airplane Mode for now, and doesn't open LocalDevVPN; the same connects end the wait. Once the helper has
prepared the client's code and detached, the last step that needs the VPN without cellular data, and
before any of the client's code runs, the launcher tries a TCP connect to the game's region's patch service
(`<region>.version.battle.net:443`; `sp_net_wait`, which `sp_guest_main` calls): the game signs in to
Battle.net seconds later, and a cellular connection turned back on after Airplane Mode wasn't always back
by then (BLZ51901016, issue #129). Online, that's one connect and no screen. Otherwise a screen over the
loading screen says to turn Airplane Mode off and waits until a connect goes through, or until **Start
Anyway**. `login.txt` is written only after that wait, so a person who closes the app on it leaves
no sign-in behind.

### Slashplayed's own loopback VPN

A paid team's app carries the loopback itself: `PlugIns/SPTunnel.appex`, a packet-tunnel extension
(`tunnel/SPTunnelProvider.swift`, bundle ID `<app>.tunnel`, built by `build-tunnel.sh`). The device gets
`10.7.1.1` on the tunnel and one route into it, `10.7.0.1/32`, and the provider writes every IPv4 packet
straight back with its source and destination swapped, so a connect to `10.7.0.1:49152` reaches the
device's own RemotePairing listener as a peer on a network interface. Ports stay put and both checksums
hold. Nothing else is routed into it, so the internet goes the way it would without it. The technique is
LocalDevVPN's, by the SideStore Team (credited in the app's Acknowledgements); the code is written for
Slashplayed, since LocalDevVPN's license, the SideStore Team's StosVPN License, adds attribution and
no-rebranding terms to MIT. `research/tunneltest` is the
experiment.

It needs the Network Extensions capability (`packet-tunnel-provider`) on both the app's App ID and the
tunnel's: the app's launcher manages the tunnel with `NETunnelProviderManager`, which manages only a
provider the app is entitled to. Xcode's automatic signing grants it to a paid team with no request to
Apple; a free Personal Team is refused it ("Personal development teams … do not support the Network
Extensions capability"), so a free team's app has neither the extension nor the entitlement
([The Mac companion](companion.md#entitlements-and-free-teams)) and waits for another loopback VPN as above.

When the VPN is off, the first connect gets no answer, which takes its 3 s to say. So once it has gone 0.25 s
without one (through a VPN that's on it takes milliseconds), the launcher looks at the VPNs and may start its own
beside the pending connect (`first_connect`). All of these have to hold (`sp_vpn_may_start`):

- Its configuration is there, disconnected, and the enabled one. Enabling an app's VPN configuration disables the
  other apps' (`NEVPNManager.h`), so another app's that's still connecting, which shows on no interface yet, means
  Slashplayed's isn't enabled.
- The last connect that went through, went through Slashplayed's own VPN (`sp_vpn_used_own` in the app's defaults,
  set as each wait ends, by the tunnel's address being up). Whoever plays through another VPN never has it started
  early, whatever iOS says about the configurations.
- No other VPN is on, and the person has neither chosen their own nor declined.

This start never enables or adds the configuration, so it can't turn another off that way or bring up iOS's prompt.
A connect that goes through meanwhile wins, and stops Slashplayed's when it wasn't through it. When another VPN is
on instead and the person previously ticked **Don't ask again** on the choice screen (`sp_vpn_always` in the app's
defaults, off by default), `sp_vpn_may_replace` lets the launcher enable and start Slashplayed's own right away
(`starting it now (the person chose to always use Slashplayed's VPN)`) with no screen and no connect time-out first.
If ours fails to connect in time or iOS refuses, the choice screen and today's wait come back. When `sp_vpn_always`
is off and another VPN is on while Slashplayed's own is set up and disconnected, was used last, and the person
hasn't chosen their own or declined (`sp_vpn_may_ask`), the other VPN is unlikely to be a loopback still starting,
so the launcher skips the rest of the first connect and the 8 s wait below and shows the choice screen right away
(`asking now`) while the connect tries keep going behind it. If a connect goes through meanwhile, it wins and
dismisses the screen by itself.
In any other state, or when an early start fails, the connect still has its 3 s and the rest goes as below, on what's
on by then. The log
has one line of what was found, `no answer after 0.29 s; Slashplayed's VPN is disconnected, enabled, used last; other
VPNs on: none: starting it now`, and `Slashplayed's VPN is on, after 0.56 s` once it's through (the times are the
Mac's, with a made-up tunnel that connects in 0.2 s). `VPNWaitTests` runs the whole wait against a made-up device
(`apps/client/vpntest/wait.m`) in every state it can find the VPNs in, with the early start, early replace, and
early ask and without: both have to come out the same.

It never replaces another VPN by itself. When the connect fails, `spvpn.m` first reads its own
configuration's status and which VPNs are connected (`sp_vpn_others`, since an app can't list another app's VPN
configurations: each `utun`, `ipsec`, `ppp`, `tap`, or `tun` interface that's up with an IPv4 address, its
tunnel address, and the system proxy settings' per-interface `__SCOPED__` entries, which alone missed
WireGuard's connected tunnel on the headset; Slashplayed's own shows too while it's up, so they're read only
when it isn't). IPv6 addresses don't count: the Mac's developer connection (CoreDevice over the network) is a
utun with a ULA that changes each session, so it would look like a VPN on every launch. A VPN neither list
shows would still be replaced (the person's way back is **Use Another VPN**, which is remembered). Another VPN on may be the
loopback, still starting: on the headset the first connect timed out while WireGuard's tunnel was handshaking
with the reflector, and the game loaded through it 2 s later. So the wait tries the connect for up to 8 s
more before it asks anything. Which way the wait goes:

- **Slashplayed's own on, or no other VPN on**: the launcher turns its own on (below), with no screen unless it
  has to ask or the start fails.
- **Another VPN on**: a screen says so and offers **Use Slashplayed's VPN** (iOS runs one VPN at a time, so it
  turns that one off), an unticked **Don't ask again** toggle explaining that it turns off the other VPN at every
  game start and leaves it off afterwards (`sp_vpn_always`, cleared by **Settings > VPN > Ask Before Switching VPN**
  or by choosing **Keep Mine**), or **Keep Mine**.
- **Keep Mine** (or **Use Another VPN** on the own VPN's screen) is remembered (`sp_vpn_mine` in the app's
  defaults): from then on the wait is the any-loopback one above, LocalDevVPN's auto-open, WireGuard, and their
  screens, with **Use Slashplayed's VPN Instead** to go back, which clears it.
- **Don't Allow** on iOS's prompt is remembered too (`sp_vpn_declined`): later launches show the screen, which
  says it wasn't allowed and offers **Turn On** and **Use Another VPN**, rather than ask again by themselves. A
  saved configuration clears it.

Turning it on (`tunnel_on`) loads the app's VPN configuration, adds it the first time (iOS asks the person to
**Allow** "Add VPN Configurations", and for the passcode, over the app's screen), enables it again when another
VPN was chosen in Settings since, and starts it, with no app switch. The wait's screen shows behind the prompt,
saying to allow it. A tunnel that says it's connected when the wait gets here is stopped and started again: on
the iPhone, one left on for hours still said connected but turned nothing around, and a restart fixed it. A
start that doesn't connect within 10 s is stopped, waited on until it's disconnected (up to 5 s), its
configuration loaded again, and started once more by itself before the screen shows: on the iPhone 16 Pro the
first start after a reinstall that changed the signing certificate stayed disconnected, and the next connected
in 0.17 s (cause unconfirmed). Once it's on, a refused connect is handled as through any VPN: the Bonjour port
search, then "Connect to Wi-Fi" with no button, since only Wi-Fi helps. The screen's text says only
connections to `10.7.0.1` go through it. The Settings drills `vpn-own`, `vpn-own-refused`, and `vpn-choice`
show these screens (`vpn-choice` also logs what `sp_vpn_others` finds), and `run.sh`'s `SP_VPN_NO_TUNNEL=1`
has the launcher act as a free team's app. The tunnel stays on after the game starts, as LocalDevVPN's did.

On the iPhone 13 Pro (iOS 27.2.1), the configuration added and allowed, the tunnel connected in 0.1 to 0.5
s, and the helper's RemotePairing tunnel came up through it in 0.25 s and attached and prepared the client
as through LocalDevVPN. On the Vision Pro (visionOS 27.2), `sp_vpn_others` found
WireGuard (`utun5`, IPv4) and Tailscale (a utun with IPv4, and in `__SCOPED__`, once it had finished
connecting), and nothing with no VPN on. The choice screen, Keep Mine, and Don't Allow were remembered as
above, the tunnel connected in 0.27 s the first time and 0.15 s with no screen later, and the headset's
pairing went through it (`pair-setup through 10.7.0.1`). Cellular data and the retry are untested.

### The WireGuard loopback

The official WireGuard app (issue #171) can carry the loopback too, with a reflector of Slashplayed's own as
the tunnel's peer. A WireGuard tunnel never loops back by itself: it sends what's routed into it, encrypted,
to its peer. So the device app is the peer: `spwg.swift`, a WireGuard endpoint on `127.0.0.1:51830` written
for Slashplayed with CryptoKit (X25519, ChaCha20-Poly1305) and its own BLAKE2s, decrypts each packet, swaps
its IPv4 source and destination, and sends it back. The device's RemotePairing service then sees a
connection from `10.7.0.1` and answers it, as through LocalDevVPN, whose own packet tunnel does the same
swap. No checksum changes: IPv4's and TCP's sums add the two addresses in either order. This is SideStore's
em_proxy idea, which SideStore still exports a config for (`SideStore.conf`: the device at `10.7.0.10`,
`AllowedIPs = 10.7.0.1/32`, peer `127.0.0.1:51820`); em_proxy itself is AGPL, so none of its code is used.
The protocol is the WireGuard paper's handshake, transport data, and keepalives, both as initiator and as
responder, without the cookie reply or a replay window (the only traffic is the device's own, to itself).

The tunnel is made on the device: the VPN screen's **Add Slashplayed to WireGuard** makes two X25519 keys,
keeps them in `Library/spwireguard.plist` (0600; never logged), and hands WireGuard `Slashplayed.conf`
through the share sheet:

```ini
[Interface]
PrivateKey = <the tunnel's key>
Address = 10.7.0.10/32
ListenPort = 51831

[Peer]
PublicKey = <the reflector's public key>
AllowedIPs = 10.7.0.1/32
Endpoint = 127.0.0.1:51830
```

Only `10.7.0.1` is routed into it, with no DNS, so nothing else on the device goes through WireGuard.
WireGuard's own parser (wireguard-apple's `TunnelConfiguration(fromWgQuickConfig:)` and
`PacketTunnelSettingsGenerator`) reads it as one IPv4 address, routes to `10.7.0.10/32` and `10.7.0.1/32`,
no DNS settings, and `listen_port=51831`. The ports are Slashplayed's own, not SideStore's 51820, so a
SideStore running em_proxy doesn't hold them. The fixed `ListenPort` is where each reflector run sends its
first handshake, so a tunnel that was up before the run carries traffic within milliseconds instead of
waiting the 15 s WireGuard takes to notice its old session is gone. No `PersistentKeepalive`, so an idle
tunnel sends nothing.

The reflector has to run whenever something goes through the tunnel, and the launcher can't be the one
throughout: during the attach it's stopped at the prepare `brk`, threads and all, while the debugger's
writes go through the tunnel. So each helper request carries the reflector's config (`"wireguard"`), the
helper runs its own reflector for the request and closes it before its reply, and the launcher runs one only
while no request is out (`spwireguard.swift`'s `sp_wg_pause`/`sp_wg_resume` around `spjit.m`'s `begin`),
for its own connects in the wait. The two never hold the port at once. A request carries the config only
once a handshake went through in this launch, so a device that set up WireGuard once but now uses another
loopback VPN doesn't have each request wait a second for a tunnel that's off. On a device with the tunnel,
the screen speaks to WireGuard, not LocalDevVPN, and doesn't open LocalDevVPN.

What it can't do: WireGuard has no URL scheme, so Slashplayed can't turn it on, or even open it. The person
turns it on in WireGuard, in Settings > VPN, from Control Center, or with a Shortcuts "Set VPN" action, or
has WireGuard's On-Demand Activation bring it up on Wi-Fi. WireGuard pauses its tunnel with no network at
all (wireguard-apple's `WireGuardAdapter`: "Connectivity offline, pausing backend"), so the Airplane Mode way
past cellular data doesn't work through it, and the refused screen says to join Wi-Fi instead. Paused, the
tunnel still shows Connected in Settings, but a connect through it times out as if it were off, so on a
device with the WireGuard tunnel a timeout while it has no address but link-local on Wi-Fi or cellular (`spvpn.m`'s
`offline`) shows the Wi-Fi state too, not "Turn on WireGuard". iOS runs one
VPN at a time, so the tunnel can't be on alongside another VPN. On an iPhone 16 Pro (iOS 27, 2026-12-21)
with the WireGuard app: the share, the wait ending by itself once the tunnel was on (status, prepare of 2,832
pages, attach), Exit Game's relaunch, "Turn on WireGuard" with the tunnel off, "Connect to Wi-Fi" on cellular
and the game starting once Wi-Fi was back, and On-Demand Activation. On the Mac, wireguard-go (the engine the
WireGuard app runs) in userspace against the reflector carried TCP to `10.7.0.1` both ways, across reflector
restarts and past a 120 s rekey.

An app that a debugger already holds (StikDebug launched it) skips the helper. When the device no longer
accepts the record (the status reply says `rejected`: the tunnel's pair-verify failed and idevice asked
for a pair-setup code), the launcher deletes it, so it's made again.

What the helper needs is in the app's data container. The companion puts it there when it installs,
except the headset's record:

- **The RemotePairing record** (`Library/sppairing.plist`), on an iPad or iPhone. iOS won't make one on
  the device (its network RemotePairing service resets a host it doesn't trust before pair-setup), so
  the companion makes one over USB, through lockdown's `remotepairingdeviced` service, with no prompt
  (`Pairing.swift`). It's a credential: never read or logged, 0600 on the Mac and deleted after the
  copy. The launcher hands it to the helper in memory.
- **The headset's RemotePairing record**, made on the headset, by Slashplayed, on its first launch. With
  Settings > General > Remote Devices open, visionOS advertises `_remotepairing-manual-pairing._tcp`
  and does pair-setup with a six-digit code it shows, the way Xcode pairs a Vision Pro over Wi-Fi. The
  launcher shows a pairing screen (`sppair.m`; UIKit starts before the client for it, as on iOS, since
  the launch watchdog kills an app that waits on a person without a scene), finds the service over
  Bonjour (so the local network prompt is the app's), and sends the helper a **pair** request. The
  helper runs pair-setup with idevice (`helper/Pair.swift`), so idevice stays out of the launcher. The
  code is needed while that request is running, and a request has no way in, so the helper connects
  back to a listener the launcher opens on 127.0.0.1 (its port and a random token are in the request;
  the code goes only to a connection that sends the token). The helper proves the new record with a
  tunnel and returns it in its reply, and the launcher writes it to `Library/sppairing.plist` (0600)
  and goes on with the launch. iOS refuses pair-setup with itself, hence the companion's USB pairing
  there.
- **The developer disk image** (`Library/spddi/`), copied from the Mac's Xcode
  (`DeveloperDiskImage.swift`): the cryptex only, ~17 MB for iOS and ~13 MB for visionOS. It's copied
  again when Xcode has a newer one.

## Loading the client: spguest

visionOS won't `exec` or `posix_spawn` another executable from an app bundle, dyld won't `dlopen` an
`MH_EXECUTE`, and the system runs no code that isn't signed. So the launcher loads the game's client
itself, with spguest (`apps/client/spguest.c`, `spguest.h`, and `spguest_tlv.S`; its load step is
`spguestlaunch.m`), a loader of our own modelled on Tolkara's (MIT, github.com/tolkara/tolkara,
`runtime/`). The client is `Library/spgames/wow-<flavor>`, the arm64 slice of Blizzard's Mac file as it
is: no load-command rewrite, no retype, no signature. dyld never sees it. spguest:

- **maps** its segments into one reserved span. On the device `__TEXT` is prepared by the helper first and
  written only through a read-write alias ([above](#executable-memory-under-txm));
- **binds** it, applying the rebase, bind, lazy, and weak opcode streams (the clients' dyld-info fixups;
  lazy pointers are bound at load). Each library the client names is opened through the app's
  `rewrite-map.txt`, so the shims in `Frameworks/` take the macOS frameworks and the device's own
  libraries the rest, as the bind check assumed. An import nothing provides fails the load with its name;
- **registers** it with the Objective-C runtime (`_objc_map_images`, `_objc_load_image`) and the unwinder
  (`__unw_add_find_dynamic_unwind_sections`), so its classes, categories, `+load`, C++ exceptions, and
  NSExceptions work as from a dyld-loaded image, and serves its thread-locals through its own
  `__tlv_bootstrap`;
- runs its initializers and calls `main`.

**Thread-locals.** Each access to one of the client's thread-locals calls its descriptor's accessor, which is
spguest's (`spguest_tlv.S`). It's dyld's own fast path: the thread's array of pthread values is at `TPIDRRO_EL0`
less its low three bits, and the entry at the loader's key is the thread's storage. dyld's published source has
one version of it for macOS, iOS, and visionOS, and libdyld and `pthread_getspecific` in iOS 27.0 and 27.3.1
read the same register; no visionOS libdyld has been looked at. That layout isn't API, so before the client is
bound, the load tries it with a key of its own, on its thread and on a new one: it stores a value with
`pthread_setspecific` and reads the entry back through the kernel (a wrong address is an error there, not a
crash). If any read disagrees, every access goes the slow way, through `pthread_getspecific`, as they all did
before the fast path. The launch's log says which: `thread-locals: read directly`, or `through
pthread_getspecific`. A thread's first access always goes the slow way, and allocates its storage; only that
path calls C, and it saves every register around it. How often the client reads thread-locals during play hasn't
been measured, so what the fast path is worth in a frame isn't known.

A thread-local of the launcher's own, holding the storage's address and read through dyld's accessor, would need
no layout and was nearly as fast (1.8 ns against 1.3, and 8.7 for the slow way, on an M4 Mac). It isn't used
because dyld allocates it inside a thread's first access and saves only `q0`-`q7` around the allocator. With
ASan's allocator that changed the caller's `q8`-`q15` in one program and not in another, so a check at load
couldn't rule it out.

The three Objective-C and unwinder hooks are private. The launcher checks for them before the start screen
(`sp_guest_hooks_problem`), so a new OS that took one away says so before anything is downloaded. Before
the sign-in it checks the client's file with spguest's own parse of its header and load commands
(`spguest_check_file`, through `sp_guest_preflight`), so a file the device can't load (one with chained
fixups, say, which spguest doesn't apply) says why before anyone types a password, not after the helper's
attach. The start's retire and Update's check of a new slice use the same parse, so none of them passes a
file the load refuses.

**The client's questions about itself.** dyld never lists the client, so spguest answers for it: `dladdr`
and the `_dyld_*` image calls give it as image 0, named by its own file. Its `dlsym` and
`_NSGetExecutablePath` are the libSystem shim's, as for a dyld-loaded client; the executable path is the
launcher's, which the [install-root redirect](shims.md#sandbox-redirects) expects. The loader tells the
shim where the client and its `__TEXT` alias are (`sp_set_client`), so the shims' caller offsets and the
`__TEXT` services find it, and `sp_dladdr` names the client's frames (`wow-<flavor>+offset`) in the
shims' stall, render-callback, crash, and exception stacks, where dyld's `dladdr` has nothing.

**The self-`dlopen`.** Once, early in `main`, the client `dlopen`s the path `dladdr` gives for its own
code. Under dyld that returned the loaded image. For the client's own file, an unchanged `MH_EXECUTE`,
dyld refuses ("cannot dlopen a main executable") and the client goes on with NULL. spguest's `dlopen`
hook answers that path with NULL without asking dyld, in case a later dyld would load it. Every game has
played into the world that way; what the client keeps the handle for isn't known.

A load that fails after the attach ends the launch with spguest's reason (an unresolved import, an opcode
it doesn't know, a refused hook). A file in `Library/spgames` that isn't a client spguest can load (not an
arm64 `MH_EXECUTE`, or cut short) is retired at the start
with its stamp, row, and `spsource` (`sp_slice_retire`), so the next Play or Update replaces it. Loading
through spguest costs nothing measurable against dyld, at startup or in play
(`research/guestloadtest/README.md`, "The dyld baseline"). Its test is the guest toy in
`apps/client/guesttest/`, a program of our own built like the client: CI runs its checks on the macOS
runner (`SP_GUEST_REFS=none apps/client/guesttest/build.sh mac`), which also shows the private hooks still
work there, and tests the thread-local accessor by itself (`tlv.c`); the device runs are manual. The
system's crash reports don't symbolicate the client, since dyld doesn't list it; the shims' own crash and
stall stacks name it.

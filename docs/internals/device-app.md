# The device app

`Slashplayed.app` on the iPad, iPhone, or Vision Pro: the launcher, its start screen and Settings,
how it keeps itself signed, and how it updates and installs games itself.

## One app, every game

`Slashplayed.app` holds no game. Each game's client sits in the app's data container ([Running the
client](loading.md#loading-the-client-spguest)), and the app's main executable is a small launcher
(`apps/client/launcher.m`) that:

1. tidies up: deletes the game files the companion listed in `Library/spdelete.txt` (devicectl can't
   delete files; only regular files go, never a folder or a last line cut short, `sp_delete_listed`), writes the device's free space to `Library/spfree.txt` (with and without the space iOS
   can clear; lockdown, all the Mac can read, gives only the second, so the companion adds the difference
   to lockdown's figure, `FreeSpace.now`), and retires a `Library/spgames` file spguest can't load
   ([spguest](loading.md#loading-the-client-spguest));
2. on iPadOS, brings up UIKit and waits for an active scene first (see [iPad](shims.md#ipad));
3. picks the game: the one the companion's Play or `run.sh` names (`SP_LAUNCH_FLAVOR`), else the one
   tapped on the start screen ([below](#the-start-screen-and-settings)). The names, their order, and
   Battle.net's arguments for each come from `apps/client/flavors.plist`, which `scripts/flavor.sh` and
   the companion read too. A game with no client is installed first, and one with game data but no client
   gets its data's own build ([Installing a game on the device](#installing-a-game-on-the-device));
4. seeds the game's `Config.wtf` (below);
5. logs the client's build against the game data's and runs the patch check ([Updating on the
   device](#updating-on-the-device)); then, before the sign-in, checks that the client can be loaded (the
   preflight, [spguest](loading.md#loading-the-client-spguest)) and refuses to load the game over a copy
   of game files that stopped partway (`Library/spcopying.txt`, see [Game data on the
   device](companion.md#game-data-on-the-device)), or over an old index that was to be deleted and couldn't be
   ([What the delete list may name](companion.md#what-the-delete-list-may-name));
6. puts up the loading screen (below), tells the libSystem shim which game folder is the install root,
   and loads the client with spguest, which calls its `main`. Meanwhile, since step 5, it fetches the CDN indexes
   the game data lacks ([below](#the-cdn-indexes-before-the-client-starts)).

**`Config.wtf`.** The launcher writes only settings that are missing or that it owns, so none of this
holds up the launch:

- **Region and languages** (`portal`, `textLocale`, `audioLocale`), from the game's region ([A game's
  region](#a-games-region)). Started by Battle.net, the client takes them from Battle.net's launch
  options, which nothing writes on the device; with neither it opens a region picker the device can't
  show, exits, and saves the three empty, so every later launch would exit too. The launcher adds missing
  ones, replaces empty ones, and replaces all three when the portal isn't the game's region (Settings or
  Battle.net on the Mac moved it, or an older companion wrote `us` whatever the Mac's region, issue #94).
- **The intro movie**, marked as played on a game's first launch on the device: a first session on an
  empty store sets up its data first, and the intro it starts then never asks the CDN for the movie's
  data, so it would wait on its download bar forever.
- **Retail's Screen Narrator question**, answered only for a run nobody watches (`SP_SKIP_INTRO=1`, the
  companion's `-skip-intro`).
- **Gamepad Mode and Graphics Preset**, changed on demand from Settings ([below](#the-start-screen-and-settings);
  `apps/client/spconfig.m`). All launcher-owned `Config.wtf` updates (`game_region`, `skip_intro`,
  `default_render_scale`) and `Reset Game Settings` share `spconfig.m`'s rooted `O_NOFOLLOW` atomic file
  I/O, preserving UTF-8 BOMs and non-UTF-8 bytes and refusing symlinks or unreadable files rather than
  overwriting them as empty.

Each client carries its build in a file beside it, `spbuild-<flavor>` next to `wow-<flavor>`: the build
columns of the game's `.build.info` row (`Product`, `Branch`, `Build Key`, `Version`), as a one-row table
of the same `|`-separated shape, so one parser reads both. The companion (`ClientAssembly.Stamp`) writes
it from the patch service's version row (`Region`, `BuildConfig`, `VersionsName`), `seed-client.sh` from
the install's `.build.info`, and the device from the row it fetched; for the same build they write the
same bytes. Beside them are the client's `.build.info` row (`spbuildinfo-<flavor>`), which the launcher
writes into `Documents/.build.info` before the client loads when the row there isn't the client's build
(`sp_build_info_for_image`), and `spsource-<flavor>`, one word for where the client came from (`mac`,
`updated`, or `installed`), which Settings shows and which says who decides the game's region
([below](#a-games-region)). Every writer puts the stamp last, so a stamp is only ever beside a whole
client of its build. At each Play the companion asks the patch service for each of the device's games'
current build (about 80 ms each) and copies a client whose stamp is missing or older; if the service
can't be reached, the device's clients are played as they are. The launcher reads the stamp of the client
it's about to load and logs it against `Documents/.build.info`'s row for the product: the client and the
data are copied separately, so after a patch one can reach the device without the other.

The loading screen (`shims/appkit/sploading.m`, in the AppKit shim; the launcher calls `sp_uikit_loading`
with the game's name) covers the time from the load to the client's first frame, which was black: a few
seconds on a full store, and from an empty one the client's data setup (about 10 s on an iPhone; see [the
data setup dialog](shims.md#the-data-setup-dialog)) and then up to a minute and a half with its window up
and no frames while it streams its startup data. It shows the game's name and a spinner, or during the
setup a progress bar (the percentage from `spnotice.m`, which posts it as an `SPDataSetupProgress`
notification). It sits on the root view above the client's Metal layer, and the first `presentDrawable`
(hooked in `sphover.m`) takes it down. In both spans the client holds the main thread without pumping
events, so UIKit's run loop doesn't turn: each change is committed with an explicit `CATransaction`
flush, and the spinner is a Core Animation animation, which the render server runs on its own. On iOS
UIKit is up already and the screen goes up at once; on visionOS it goes up when the scene connects, once
the client has started UIKit. With `SP_HOVER_OFF=1` the presents aren't hooked, so there's no loading
screen.

### The start screen and Settings

Every launch that doesn't name a game (a launch from the home screen) opens on the start screen
(`spstart.m`, its screen in SwiftUI, `spstartscreen.swift`, with pure Foundation status formatting in
`spstartstatus.swift`): the app icon's medallion and a framed
button per game in `flavors.plist`'s order, all drawn in code (**Install <game>** for one the device
has nothing of yet, [below](#installing-a-game-on-the-device)). Below the `SLASHPLAYED` mark, status pills
show:

- **Connected controller and battery:** `StartModel` observes `GCControllerDidConnectNotification`,
  `GCControllerDidDisconnectNotification`, and `GCControllerDidBecomeCurrentNotification`, plus live
  `GCDeviceBattery` updates via KVO and a local-only 5 s in-memory refresh while a controller is
  connected. Observation runs only while the start screen is visible and the app is active: timers and
  probes pause on deactivation or backgrounding, and all observers and timers tear down on game pick,
  disappear, and deinit. Input element handlers and wireless discovery are never touched, so nothing leaks
  into the game session.
- **LocalDevVPN readiness (iPhone and iPad):** `spvpn.m`'s `sp_vpn_probe_start` runs a single bounded
  one-shot TCP connect to the current loopback endpoint (`10.7.0.1:<port>`) off the main thread when the
  start screen appears and when the app becomes active. It never polls in the background, never browses
  Bonjour, and skips probing when `sp_traced()` is set; `sp_vpn_probe_cancel` aborts any in-flight probe on
  deactivation, backgrounding, or dismiss. A refused connect shows that LocalDevVPN is on without assuming
  cellular data, leaving alternate-port lookup to `sp_vpn_wait` at game launch. When off, **Open
  LocalDevVPN** opens `localdevvpn://enable?scheme=slashplayed` via `sp_vpn_open_app` and notes how to open
  or install LocalDevVPN if `openURL` returns `NO`.
- **Signing-profile expiry countdown:** reads the effective expiry, limiting profile TTL, and whether the
  signing certificate itself caps expiry from `spapple.m`'s `sp_profile_expiry_details`, along with
  `sp_apple_token_expiry` and `sp_profiles_renew_failed` (never exposing team IDs, certificate hashes, or
  account identifiers). Both the start screen and **Settings > Signing** share
  `SPStartScreenStatus`'s renewal outcome so neither screen promises auto-renewal when signing has expired,
  the certificate caps expiry, the last renewal failed, or the Apple token is refused, expired, or expires
  before the next 5-day window; **Settings > Signing** keeps **Sign In to Apple…** and **Forget Apple
  Token** tied to token presence and validity and refreshes on foreground activation. The start-screen
  badge appears at `<= 7` days for free teams or `<= 30` days for paid teams, opens Settings scrolled
  directly to Signing, and ticks across hour, day, token-expiry, and expiry boundaries while visible.

The start screen's face is Goodmountain, which the app
ships unmodified with its license (`scripts/fetch-font.sh`; it's never committed). The gear opens
Settings, a stock dark inset-grouped sheet in SwiftUI (`spsettings.swift`), one for iOS and visionOS.
[The guide](../guide.md#settings) lists what's in it. What's behind it:

- **Show Email** is the one place the saved Battle.net email is shown: it's read from the keychain inside
  `splogin.m` at the tap and hidden again when the app goes to the background, the sheet closes, or a game
  starts.
- **WoW Account**, per game, is the WoW account a Battle.net login with several signs in to, or none (the
  game asks); [the shims page](shims.md#sandbox-redirects) says how it reaches the client. Forget My Sign-In
  forgets every game's.
- **VPN** (shown only when **Don't ask again** was turned on from the VPN choice screen) offers **Ask Before
  Switching VPN**, which clears `sp_vpn_always` so Slashplayed asks again when another VPN is on
  ([Slashplayed's own loopback VPN](loading.md#slashplayeds-own-loopback-vpn)).
- **Scale** is the backing scale for every launch on this device ([Render
  scale](shims.md#window-screen-and-scene-tracking)). On iPhone and iPad, Display also offers **Frame
  Rate** (`sp_fps_cap`: Unlimited or 30 fps on 60 Hz displays and iPhone; Unlimited, 60, 40, or 30 fps
  on 120 Hz ProMotion iPads), **Thermal Saver** (`sp_thermal_saver`, off by default), and **Performance
  Overlay** (`sp_perf_hud`, off by default): Frame Rate and Thermal Saver pace Metal presentation without
  changing backing scale or input geometry, and Performance Overlay shows live FPS, active cap, memory
  use, and thermal state in a non-interactive top pill ([Heat](shims.md#heat)).
- **Each game's section** names where its client came from, from `spsource-<flavor>` (a client with no
  word reads as the device's own), and its **Region** ([A game's region](#a-games-region)). For each
  installed game it also offers **Gamepad Mode** (`GamePadEnable`), **Graphics Preset** (**Battery /
  Handheld**, **Cool 60 (Endurance)**, **Balanced**, **High**, or **Custom** when current CVars do not
  match a preset), and an optional **Upscaling** toggle (off by default), backed by
  `apps/client/spconfig.h`/`.m` (Foundation only, tested in `ConfigPresetsTests`). Upscaling layers
  `RenderScale 0.85`, `ResampleQuality 3` (FSR 1.0), and tuned RCAS sharpening (`ResampleSharpness 0.5`)
  on top of presets whose scale is above 85% (**Balanced** and **High**, which keep detecting as those
  presets rather than **Custom**) or Custom configs without ever raising presets (**Cool 60** at 80%,
  **Battery / Handheld** at 65%) or in-game scales already below 85%. Turning it on snapshots the prior
  `RenderScale`, `ResampleQuality`, and `ResampleSharpness` in `sp_upscaling_backup_<flavor>` (cleared on
  **Reset Game Settings**) so turning it off restores the previous state (removing CVars that were
  previously absent so the iPhone's first-run 50% seed stays undisturbed), while any scale changed later
  in the game wins and is shown honestly in Settings. Only the explicit
  allowlist (`GamePadEnable`, the 28 graphics CVars including `RenderScale`, `ResampleQuality`, and
  `ResampleSharpness`, plus the 2 cellular/network CVars) is inspected or updated; comments, unrelated
  CVars, UTF-8 BOMs, line endings, and ordering stay intact, reads never create or modify `Config.wtf`,
  writes refuse symlinks (`O_NOFOLLOW`), enforce the 1 MiB file-size cap on both reads and writes, and
  replace `Config.wtf` atomically via a sibling temp file, `fsync`, and atomic
  `renameatx_np(RENAME_EXCL)` on creation or best-effort pre-rename snapshot verification with retry
  before `renameat` on updates.
  Flavor-aware detection accounts for each engine's compiled-in CVar defaults (including Forever's
  `GamePadEnable` default of `1` and graphics defaults, and Classic's omission of `graphicsViewDistance`).
  Logs record only the flavor, the preset or toggle state, and a generic failure category on error.
- **Reset Game Settings** deletes the game's `WTF/Config.wtf` and `Library/sprenderscale-<flavor>`, so the
  next start seeds them as on a first launch (the region and languages too); `WTF/Account/` (keybindings,
  macros, addons' saved settings) is kept.
- **Acknowledgements** shows the files in the app's `licenses/`.

`Info.plist` has `UIFileSharingEnabled` (Finder on a Mac browses `Documents/`) and
`LSSupportsOpeningDocumentsInPlace`, so all of `Documents/` shows in the Files app too. Open in Files
opens the game's folder, `Documents/_<flavor>_/`, with its `shareddocuments://` URL (the folder's path),
or `Documents/` before the game's first start makes the folder. That exposes `Data/` (a deleted archive
or index leaves the store unreadable: "installation is damaged"), which was weighed and accepted since the
files are the person's own, on their own device; `login.txt` is kept outside `Documents/` in a private,
backup-excluded folder under `Library/splogin/` and redirected for the client by `libspSystem`.

The forget and the reset act at the tap, after a confirmation whose default is Cancel.

The dev-only drill that opens each of these screens in a given state is in
[maintaining.md](../maintaining.md#test-hooks-on-the-device).

## Keeping the app signed

**Renewing the app's profiles** (`spapple.m`'s `sp_profiles_renew`) uses the JIT helper's [profiles
request](loading.md#the-on-device-jit-helper) at every launch of a game, after the sign-in and before the
attach. When the app's, its helper's, or its tunnel's profiles have less than 5 days left (the earliest:
a paid team's app has the tunnel, [its own loopback VPN](loading.md#slashplayeds-own-loopback-vpn); the
embedded ones and the copies of earlier renewals in `Library/spprofiles/`), the launcher asks Apple for
new ones with the Apple token the device keeps ([the host tool](host-tool.md) pushes it, or the
launcher's own sign-in makes it, below), through `spapple`, a Rust static library on the vendored
isideload (`scripts/build-spapple.sh`). A free team's App IDs lapse 7 days after they're made, so one
that's gone is made again first, under the same identifier, with increased-memory-limit for the app's;
the profiles already on the device stay valid until their own day either way (the tunnel's App ID, a paid
team's, doesn't lapse). The helper installs the new ones and the launcher keeps copies. Nothing stops the launch: on a failure the profiles still have days
left. The app's signing ends at the earlier of those profiles and the certificate it's signed with,
and only profiles that list that certificate count: at every start the launcher finds which of the
embedded profile's certificates is inside its own code signature (the executable's `LC_CODE_SIGNATURE`
blob carries the leaf in its CMS signature) and writes it to `Library/spsigner.json` (its SHA-256, its
notAfter, and the app's bundle path) for [the host tool](host-tool.md)'s Pair Only, which can't read the
bundle. A person's certificates often share one name, so the name can't say which. No renewal outlasts the
certificate, so when it's what ends the signing within the 5 days, the launcher asks Apple for nothing and
writes `resign`. A team profile lists the team's certificates as they are now, so when a new one doesn't
list the certificate the app is signed with, that certificate is no longer on the team (revoked, say by
another computer's companion at the team's limit, or another tool on the same Apple ID): the launcher
installs nothing and writes `revoked`, since no renewal keeps the app opening then. A renewal counts only
when the app's date moved: one whose new profiles end no later than the old ones writes `unchanged`, and
the next launch tries again; it's never taken for a revoked certificate. Apple doesn't cap a profile
fetched early at the old one's day (2026-12-22: two free profiles fetched through Xcode minutes apart each ran
7 days from their own fetch), so a date that stays put after a renewal is the certificate's end, written as
`resign` (a paid team's year-long profiles outlast its certificate), or something wrong. The outcome goes to `Library/sprenew.txt`
(`ok`, `failed`, `signin`, `signedin`, `resign`, `revoked`, or `unchanged`, with the time the app stops
opening), which the start screen and Settings read to say when the app stops opening, to offer Sign In to
Apple… when the token is missing or refused, and to say to run the companion again when the certificate
is gone. A launch with nothing due writes `ok` only over a word that says nothing's wrong: `signin`,
`failed`, `revoked`, and `unchanged` stay (the history notes the launch) until something answers them. A
renewal that works writes `ok`; a sign-in here, or a token the host tool pushes, turns `signin` into
`signedin`; and a new signing (the companion again) makes the word stale, since the profiles then last past
its date. The window is 5 days: free-team profiles fetched minutes after the App ID was made and about 2.4
hours before it lapsed each got 7 days from the fetch (2026-12-22), so renewing sooner loses nothing and
gives a player three or four launches to renew in, where 3 days often gave one; mid-week fetches aren't
measured. Each outcome, including the launches that had nothing to renew, is also a line of
`Documents/sprenew.log` (the last 200: the time, the word, the date after and before, and the reason's
kind, with Apple's error number and HTTP status but never the problem's text, which names team and bundle
IDs). It's in `Documents/` so a person whose app won't open can share it from Files, and the console
logs' rotation never touches it; Pull Device Logs and Export Diagnostics fetch both files.

When a launch's renewal finds Apple refusing the token (`signin` from a refusal, not a missing token), a
dialog says so before the game starts (`sp_profiles_warn`, between the renewal and the attach): the day the
app stops opening, **Sign In to Apple…** (the launcher's sign-in, below; a token it keeps is renewed with
at once), and **Play Anyway**. The start screen's note says the same, but only once it's opened again,
which a player may not do before the signing runs out (issue #188). It shows on the first launch that finds
the refusal, then on each one in the last 2 days, never for a renewal that failed on a slow or offline
network or Apple's side (`failed`), which the next launch retries. It's presented on the scene as the
Battle.net sign-in's screen is (`splogin.m`), so a launch that named a game starts UIKit for it early on
visionOS. Without a token and with no sign-in on the
device (a Mac companion's install), nothing is renewed and the companion re-signs as before.

**The launcher's Apple sign-in** is the token's other source, opt-in: the Mac companion signs through
Xcode, whose Apple session is in Xcode's own keychain group and bound to the Mac's anisette identity, so
it has no token to give a device (every Vision Pro is set up that way), and a pushed token Apple stops
taking would otherwise need a computer again. It's `slashplayed-companion`'s sign-in, run on the device:
`spapple`'s `login` op (isideload's GSA sign-in over SRP, its 2FA, and anisette from a remote-v3 server,
by default the same `mac-ani.jkcoxson.com`, claiming the server's own Mac as it does, which every later
request then claims too). The token records that identity (`client_identity`) and renewals claim it. A token
from 1.6.1 or earlier has none and keeps claiming the identity it was made with, iloader 2.4.1's
`<Mac15,7> <macOS;…>`: developer services still take that, but since about 2026-11-20 GrandSlam's login
answers 503 to a `<macOS;…>` identity. One from 1.7 to 1.14 may name iloader 2.4.2's `<MacBookPro13,3> <Mac OS X;…>`,
and keeps claiming that. The login runs as a task in `spapple`; its 2FA callback parks until the next call
(`login_answer`) brings the code, a text to one of Apple's trusted numbers, or the Apple devices, so the
screen (`spapplescreen.swift`) can ask between calls. While isideload waits out a busy GrandSlam (its
502/503/504 retries, [the host tool](host-tool.md)'s), or makes a new device identity after Apple refused
one (-29004, also the host tool's: rare with the serial number they're made with, 60 or 3 minutes at most), a call's reply is
the `busy` step: the screen says "Apple's server isn't taking the sign-in yet, retrying…", or, with the new
identity's number (`try`), that Apple turned the last one away and which try this is, and `spapple.m` waits again with `login_wait`, whose two
minutes start over with each; a sign-in that still fails says it was Apple's side, not the password. At the end `spapple` mints the `xcode.auth` token,
checks with `listTeams` that the Apple ID is on the team that signed the app (a token for another team
renews nothing), and hands the token to `spapple.m`, which keeps it as a pushed one. The password is
typed on the device and used once: it's held in `spapple` only for the sign-in (isideload signs in again
with it after the 2FA code) and zeroed when that ends, and never kept or logged (CLAUDE.md, "The Apple ID
is a credential"). The screen says plainly that this is a second sign-in through a third-party anisette
server, which sees the device's anisette identity but never the Apple ID, the password, or the token; the
server can be changed there, and the last one used is offered next time (`sp_anisette_url` in the app's
defaults).

## Updating on the device

When Blizzard puts out a build newer than the device's client of a game, the device can take it itself,
with no Mac and nothing to sign, since spguest loads the new slice as it loads any. That works on every
team, free ones included. The chain, all in the launcher, runs between the build log and the load:

1. **Find it.** The patch check (`apps/client/sppatch.m`) runs before the sign-in and the helper. The
   launcher fetches `https://<region>.version.battle.net/v2/products/<product>/versions` (the same
   `|`-separated table shape, one row per region; the region is the game's, [below](#a-games-region): the
   stamp's `Branch` for a game the Mac copied) and compares that region's `BuildConfig` with the stamp's
   `Build Key`. When they differ, it fetches the new build's arm64 slice from Blizzard's CDN the way the
   companion does (`apps/client/spcdn.m`, the port of `BlizzardCDN.swift`: build config, install manifest,
   one encoding page, then one ranged request for the chunks covering the slice, everything checked
   against the key that names it; about 45 MB, 3 s on an iPhone on Wi-Fi), the sibling `/cdns` table
   giving the servers. On cellular, a hotspot, or Low Data Mode it asks first. The slice's chunks go to
   disk as they arrive: each is held until it's whole, checked against its MD5, inflated, and written to
   `<flavor>.arm64.<random>.part`, which is flushed and renamed to `<flavor>.arm64` only once every chunk is in. A
   request that drops, brings wrong bytes, or gets less than it asked for is followed by one from the first
   chunk not written yet, on the next server in turn; three tries in a row (or one per server) with no new
   chunk end the download, as does a full disk at once. A request ends after 20 s without data or 10 minutes
   without a finished chunk, and the download after 30 minutes (time suspended aside), which takes about
   0.2 Mbit/s: the screen has no button meanwhile, and Play Anyway comes after it.
   It runs off the main thread, which keeps the screen going. Going on is only within one launch: a
   `.part` is always started new, under a name of its own, and deleted on a failure. The next start deletes
   one a closed launch left, with any slice whose stamp is gone (`sp_slice_parts_clear`). The slice stays in
   `Library/spslice/<flavor>.arm64` with its own stamp, written once the slice is whole, so a later launch
   for the same build doesn't fetch it again. The game then runs in this same process, called from a
   `main()` whose autorelease pool never drains, so what the fetch leaves is in the game's footprint:
   hence the streaming, and a pool of its own (on a Mac, about 20 MB left, against 240 to 270 MB when the slice
   was put together in memory with neither). A check that can't be made (offline, a timeout, no row) goes
   on without a word: the service fetch has a 3 s budget, and a refused connection fails at once.
2. **Check it.** The device has no `dyld_info`, so `apps/client/spbind.m` reads the slice's imports from
   the Mach-O itself, from either kind of fixup info (bind opcodes, which the clients have, or chained
   fixups), leaving weak imports out as `BindCheck` does, and looks them up in the `exports.json` the app
   carries. The companion's tests hold it to `BindCheck`'s answer on fixtures of both kinds and, opt-in,
   on every build the untethered research kept.
3. **Offer it.** A screen says a newer build is out. When it binds, it offers **Update**; otherwise it
   says why not (the patch needs a Slashplayed update, or it couldn't be checked). Each has **Play
   Anyway**, which goes on with the client the device has. The companion's Play follows the screen as a
   wait on the person.
4. **Take it.** Update fetches the build's configs (build, CDN, and Retail's KeyRing: the bytes
   `BlizzardCDN.configData` gives, checked against their keys) into `Documents/Data/config/` unless
   they're there. Then, in `Library/spgames/`, it renames the kept slice to `wow-<flavor>` (one volume,
   so nothing is copied), writes the build's `.build.info` row (`spbuildinfo-<flavor>`) and
   `spsource-<flavor>` (`updated`), and the stamp last. Nothing is assembled or signed. The configs go
   first: they're named by their content, so they're harmless to the old build, and a failure leaves the
   old client. So does a rename that fails: the old client's stamp goes back. A write that fails after
   the rename leaves the new client with no stamp, which nothing loads; the old one is gone then, so
   there's no Play Anyway, and the next start gets the game ready.
5. **Load it.** Just before the client loads, the launcher writes the kept row into
   `Documents/.build.info` (`sp_build_info_for_image`, through `sp_build_info_with`: the line
   `BlizzardCDN.buildInfoLine` writes, the Tags the game's region's, [below](#a-games-region); the other products' rows kept). It does
   so at every start whose row isn't the client's build, not only the one that updated, so a start that
   ended before the client loaded (at the sign-in, say), or game data emptied under the client, doesn't
   leave the client streaming with no row for its build (#134, "Invalid schema … for Table StartupFiles",
   issue #36). The client then streams the build's new content itself, as it does into an empty store.

Play Anyway leaves the client in `Library/spgames` untouched and the slice kept for a later Update. Once
the client has caught up with a kept slice (`sp_update_caught_up` in `spcdn.m`: the same Build Key or
Version, or a later Version), as after the companion copied that build or a later one, the launcher
deletes the slice, stamp first, at its next start (`retire_caught_up`). The companion's tests hold the
config store, `sp_build_info_with`, and the version comparison (`sp_version_newer`) to the companion's
own code.

The Mac and the device write the same files, so either can be ahead, and the device is the record. At
Play, Update Client (and so a free team's weekly re-sign), and Copy Game Files, once its app is
installed, the companion reads the device's stamps and `spsource` words (`ClientBuild.deviceClients`:
`Library` is listed whole, since `devicectl` fails on a folder that isn't there, and each stamp beside
its client is pulled) and compares each with Blizzard's current build (`ClientBuild.clientCopy`, by the
same rule as `sp_update_caught_up`; the tests hold them to each other). Missing or older: it copies the
slice, stopping a client running on the device just before the first write, since that maps its file
(once the slice is downloaded and binds, so a download or a patch that fails leaves a game being played
alone). Newer (the device updated or installed it ahead of the patch service the Mac asked): it's kept,
and so are its game data's `.build.info` row and configs. Its build is left out of what the files step
writes, and a copy leaves the store whole (`StoreKept.newerOnDevice`), as for a newer `.build.info` row
(`GameStore.deviceBuildInfo`), so nothing of an older build goes to it. The main window lists those games
("Classic Era 1.15.9.70003, updated on the iPhone"), from `updatedOnDevice.<UDID>`, as the last action
found them.

What the device holds for it, all in the app's container:

| What | Where | Written by | Gone when |
|---|---|---|---|
| A game's client | `Library/spgames/wow-<flavor>`, its stamp `spbuild-<flavor>`, its `.build.info` row `spbuildinfo-<flavor>`, and `spsource-<flavor>` | the companion's copy (`mac`), Update (`updated`), or an install (`installed`) | a newer build's replaces it, or it isn't a client spguest can load |
| A newer build's slice | `Library/spslice/<flavor>.arm64`, `spbuild-<flavor>` (`<flavor>.arm64.<random>.part` during the download) | the patch check | Update takes it, or the client catches up with it |
| A region picked on the device | `Library/sppickedregion-<flavor>` | Settings' Region only | Settings' Follow Mac or Automatic (it outlives the client, so an install again keeps it) |
| The Mac's region for a game | `Library/spmacregion-<flavor>` | the companion, at a Play that finds the device's is another | the next such Play's replaces it |
| The locales a build ships | `Library/spgames/spshipped-<flavor>` | an install or Update | the next install or Update's replaces it |
| The build's row and configs | `Documents/.build.info`, `Documents/Data/config/` | Update's configs, and the launcher's row before a load whose row isn't the client's build | a later build's are written |

### The CDN indexes, before the client starts

From an empty store the client fetches every index the build's CDN config names (about 1,500, 158 MB) before
any content, and after a patch the new ones. The launcher fetches the missing ones first
(`apps/client/spindexes.m`), sixteen at a time, over one HTTP/2 connection ([how much that
saves](../research.md#fetching-the-cdn-indexes-2026-12-29)).

- **When.** It starts once the build is settled and the game data is known to be whole, and runs while the person
  signs in and the helper attaches. Once the helper has detached, and before any of the client's code runs, the
  launcher waits for the rest: 10 s at most, or until 3 s pass with nothing new. Then it stops for good. Nothing
  is put in the store after that, so it never touches a file the client may have open.
- **What.** The indexes of the config's `archives`, `file-index`, `patch-archives`, and `patch-file-index` that
  `Documents/Data/indices/` has no file for. The two group indexes aren't on the CDN: the client makes them. The
  config is the game data's own, or one fetched for this and dropped. With nothing missing it asks for nothing.
- **Checked.** An index's name is the MD5 of its footer, which has the hash of its table of contents, which has
  each block's (`sp_index_whole`). Each is checked in memory, written to `Library/spindexes/`, flushed, and renamed
  into place, never over a file that's there. A killed start leaves whole indexes, which the next one doesn't
  fetch again, and `.part` files, which it deletes.
- **When it gives up**, the client fetches what's missing, as it does without this: on cellular, a hotspot, or in
  Low Data Mode (the requests refuse them), with less than 2 GB free outright, when the disk refuses a write, when
  another copy of the app is at it (a lock on `Library/spindexes/lock`), or after sixteen indexes failed twice.

The log's `indexes:` lines say how many were missing, how many came and how fast, how long the start waited, and
why it gave up. `SP_FETCH_INDEXES=0` leaves them all to the client. The companion's `IndexFetchTests` cover each
of these against a made-up CDN.

### Installing a game on the device

The same chain installs a game the device has no client of, so a host that installs only the app (the
[host tool](host-tool.md)) needs nothing else, and no game install on the Mac.

- **The games.** The start screen offers every game in `flavors.plist`. One the device has nothing of
  reads **Install <game>** (`sp_games`, in `spcdn.m`), and Settings says "Not Installed".
- **The install.** Tapping one runs `sp_patch_install` (`sppatch.m`) before anything else for that game,
  on the patch screen: the patch service's current build, the slice and its bind check (asking first on
  cellular), and the update's configs, row, client, `spsource` (`installed`), and stamp into
  `Library/spgames/`. Nothing is signed, so it works on a free team. It installs in the game's region
  ([below](#a-games-region)), which the screen names ("Installing Classic Era for Europe…"). Any failure
  shows why with **Back**, which returns to the start screen; a launch that named the game
  (`SP_LAUNCH_FLAVOR`) stops on the reason instead.
- **Getting a game ready.** A game with game data but no client (its client was retired, or never copied)
  runs the same chain for the data's own build, not the current one ("Getting Classic Era ready…", 50 to
  58 MB), and keeps the data's region. If that build can't be downloaded (the CDN no longer serves it,
  say), it gets the current one instead, which streams its content over the data's as after Update. The
  patch check after it offers any newer build as usual. A Mac's next Play copies the same client, if it
  gets there first.
- **After it.** The launcher loads the new client, writing `.build.info` from its kept row first, as after
  Update; the client then sets up its empty store and streams.

The small identity file login needs from the Mac isn't part of the install. The companion still sends it,
for the Battle.net launch credentials it moves from the Mac. A device that signs in itself doesn't need
it: the host tool's install reaches character select without one. The addons are the app's own (below),
so an installed game has them too.

### A game's region

Each game has its own region and languages, as Battle.net does it (`sp_game_region` in `spcdn.m`, read at
each start by `sp_game_region_now` in `launcher.m`). Every game's can be picked on the device, in
Settings' **Region**, whoever installed it. In order:

- **A pick** (`Library/sppickedregion-<flavor>`, one word): always wins. Only Settings writes it, and
  nothing deletes it but Settings' first choice, so a Mac's Play, an Update on either side, and an install
  again leave it. It's the only region the device saves.
- **The Mac's** (`Library/spmacregion-<flavor>`: the Mac install's row's Branch and Tags, which the
  companion sends, from its snapshot of the install, at a Play that finds the device's isn't it). Its own file, since the device rewrites
  the game data's row; before an older companion sent it, the game data's `.build.info` row stands in for
  a client the Mac copied. Settings' first choice reads **Follow Mac (Europe)**.
- **The device's region**, worked out at every start and never saved (`sp_region_for_country`: the
  Americas and Oceania `us`; Europe, Russia, the Middle East, and Africa `eu`; Korea `kr`; Taiwan, Hong
  Kong, and Macao `tw`; anything else `us`, never `cn`, `sg`, or `xx`). Settings' first choice reads
  **Automatic (Americas)**. Saving this guess was issue #132: a game installed on an iPad set to the
  United States, then played from a Mac in Europe, went back to `us` after its next Update on the iPad.
  So Slashplayed 1.4 to 1.7's `Library/spregion-<flavor>`, as often a guess as a pick, is deleted at the
  start and decides nothing.

A region is more than the portal. In the Mac's region the languages and Tags are the Mac row's (Battle.net's,
`acct-` and `geoip-` included). In any other, the device's first preferred language that region has a
locale for (`sp_region_locale`: us enUS esMX ptBR; eu enUS deDE esES frFR itIT ruRU; kr koKR; tw zhTW),
and that the build ships (`spshipped-<flavor>`, which an install or Update reads from the build's install
manifest; Classic's have no itIT), else the region's default. Speech follows text. Europe's English is
`enUS`, as Blizzard ships it: the clients have no `enGB`, and one set to it opens the region picker the
device can't show, and exits (issue #88), so an `enGB` an older version wrote reads as `enUS`. A region can
also be on another build (on 2026-11-25 Forever's `kr` and `tw` were a build behind its `us` and `eu`): the
patch check asks the region's patch service, so it offers that build as an Update. The game data is one
store for every region, which the client streams into by its row's Tags, so nothing else is fetched again.

Everything else follows the result at each start, so a change isn't put back by a copy written before it:
the patch check's region, an Update's kept row (its Branch and Tags, `sp_region_tags`) and stamp, the
start-time `.build.info` rewrite (which also writes the row again when it's in another region,
`sp_build_info_for_image`), and `Config.wtf` (`sp_config_with_region`). Before the client is chosen the
launcher moves the kept row and stamp into the region (`region_sync`, `region:` lines). The stamp's Branch
decides nothing. Outside the Mac's region, Tags are Battle.net's layout without its `acct-` and `geoip-`
tags, which no install manifest lists. The log says each installed game's region and where it came from
at every start, the start screen's included (`region: forever plays in eu (Europe, picked on device), …`),
so a diagnostics export always has it.

### The addons

The device app carries the addons, `addons/SPMovie/`, `addons/SPHover/`, and `addons/SPKeyboard/` (their
`.toc` and `.lua` as `addon/` has them; `apps/client/build.sh` and the companion's `ClientAssembly` both
bundle them, on both platforms). Before each start, once the game is picked, the launcher puts them in
the game's `Interface/AddOns/` (`sp_addons_place` in `spcdn.m`): SPMovie on every device, SPHover on the
headset only (the iPad and iPhone have a real pointer), SPKeyboard on the iPad and iPhone only (the
on-screen keyboard), each file written when the game's copy is missing or its bytes differ. Each TOC
lists every flavor's Interface number, so one copy suits each game. A changed addon reaches a device with
the rebuild the companion's resources digest asks for (`ClientBuild`).

**Addons people install** (`spaddons.m`, Foundation only and tested in the companion's `AddonsTests`; its
Settings pages are `spaddonsscreen.swift`). There's no key and no partner: the catalog,
[paulstraw/slashplayed-addons](https://github.com/paulstraw/slashplayed-addons), is a JSON index rebuilt
hourly on Pages that names each addon's file where its author publishes it (a GitHub release, Tukui, or
WoWInterface), its size, SHA-256, games, folders (zip path prefixes to `AddOns/<name>`), and requirements.
Every addon fetch uses an ephemeral `URLSession` delegate (`sp_addons_fetch`) that requires syntactically valid
non-local ASCII DNS HTTPS URLs on port 443 with no credentials, percent-encoded hosts, local/internal suffixes,
or literal IPs, bounds redirects to at most 5 hops within explicit allowed hosts (exact host for
`api.github.com`, `paulstraw.github.io`, and general hosts; trusted GitHub release asset hosts for GitHub
downloads; and explicit `*.wowinterface.com` / `*.tukui.org` provider subdomains), checks `Content-Type` headers
before buffering, and enforces streaming byte limits. Catalog entries are allowlisted to catalog schema fields (stripping internal keys, deduplicating IDs, and
rejecting IDs with whitespace, control characters, or `:` so the `github:`, `hand:`, and `folder:` namespaces
cannot be claimed) and require a valid 64-hex SHA-256, and the device checks each download against its
expected size and SHA-256 before unpacking anything. Cross-source replacement (a catalog entry overwriting a
GitHub-pinned record or vice versa) is refused. A GitHub link not in the catalog resolves the repository's
immutable numeric ID via `/repos/<owner>/<repo>` and fetches `/repositories/<id>/releases/latest`: `release.json`
(the BigWigs packager's, strictly type-checked and verified against its GitHub release digest and size when
present, failing closed on errors), else its one zip, checked against its GitHub download host, API `digest`
(`sha256:...`, failing closed on empty or malformed digests), and the catalog's Interface range for the game.
Installs, dependency batches (`install-batch`), and updates preview the resolved repository, release tag, asset
name, and full SHA-256 (`sp_addons_preview`, staging and hashing digestless GitHub releases in
`Library/spaddons-staging/` before confirmation so approval always binds to immutable bytes), then install the
exact pinned entry dictionaries (`sp_addons_install_entries`) without re-querying `/releases/latest`, verifying
update intent against concurrent removals or changes. Once a GitHub addon is installed, its immutable `repo_id`
and per-tag SHA-256 `pins` are stored in `Library/spaddons-<flavor>.json`; subsequent checks query
`/repositories/<repo_id>/releases/latest` directly, `sp_addons_check_github` flags mutated current or historical
tag digests (`digest_mismatch`, preserved even if the API later omits `digest`) without offering an update,
automatic background updates skip legacy records without a pinned `repo_id` and GitHub releases without a
published API SHA-256 until confirmed in Settings, legacy GitHub records preserve their record ID across repo
renames when binding `repo_id`, and `sp_addons_install` refuses mismatched `repo_id` or pinned tag digests
before downloading or unpacking. The zip reader is our own over zlib: it refuses packed archives over 100 MB,
archives with more than 16,384 entries, entries over 64 MB, unpacked totals over 256 MB, trailing data after EOCD,
absolute paths, `..`, backslashes, control characters, and NUL bytes, paths nested past 32 levels,
APFS-equivalent duplicate or conflicting paths (case-folded and canonically decomposed), overlapping or
out-of-bounds local records, local/central header or flag mismatches, invalid data descriptors, symlinks (Unix,
macOS, or DOS-tagged) and special files, zip64 (including extra-field ID `0x0001`), encryption, and other
compression methods; it streams deflate in 16 KB chunks against the declared and remaining unpacked budget,
requires complete consumption of the compressed span (`avail_in == 0`), checks each entry's CRC, and writes files
with `O_NOFOLLOW | O_EXCL`. Under `swap_lock()`, installs refuse APFS-equivalent collisions with folders owned by other recorded addons
(and unowned hand-added folders unless each exact folder was approved during an interactive catalog preview),
unpack into `staging/<tx>/new/` and retire dropped folders (including case-only renames on case-sensitive
APFS, without touching unapproved hand-added case variants) into `staging/<tx>/retired/`, and persist a
write-ahead plan journal (`staging/journal-<tx>.json`) with container-relative paths and each folder's
persistent APFS inode (`st_ino`, verified on the same mounted volume) before performing any
`renamex_np(RENAME_SWAP)` or `rename`. Removals (`sp_addons_remove`) use the same write-ahead journal, and
`Library/spaddons-<flavor>.json` records each transaction's `last_tx` commit marker atomically. Any swap,
retirement, manifest-write failure, or interrupted launch (`sp_addons_recover_staging`, also called
synchronously by `sp_addons_hold` before a game reads `AddOns/`) rebuilds paths relative to the current
container (surviving iOS app-update container moves) and idempotently rolls back uncommitted plans by inode
identity (or rolls forward already-committed transactions); if rollback cannot finish, the record JSON is
corrupt, or a journal's base `last_tx` was superseded, recovery leaves `AddOns/` untouched, preserves the
backups and journal, and blocks further addon writes to that game until resolved (with a confirmed **Discard
Stuck Backups…** option in Settings > Addons if recovery stays stuck).
`Library/spaddons-<flavor>.json` records what Slashplayed installed (`id`, `version`, `tag`, `source`,
`repo`, `repo_id`, `file`, `sha256`, `digest_source`, `pins`, `tx`, `folders`, `requires`, and latest release
metadata) alongside `last_tx`; only those folders are ever updated or removed, never SPMovie, SPHover, or
SPKeyboard, and a folder added by hand only when the person approves replacing it on a catalog install or
update. The addons queue serializes installs and removals. Update Automatically is off by default; when it's on and at
least one game has addons Slashplayed installed, the start screen runs a check in the background (at most every
3 hours: the catalog, GitHub links' latest releases, and the updates). Once a game is picked, `sp_addons_hold`
reconciles any pending staging journals and stops any further swap under `swap_lock()`, since the game reads
`AddOns/` from then on.

Every check lists the folders in `AddOns/` to find recorded addons still on disk and their dependencies.
Automatic updates stop at the recorded rows. Manual updates also read the TOCs of hand-added folders
matched to the catalog. Only the Installed list groups the remaining folders and reads their TOCs.

The check runs up to six repository queries in parallel. It reuses release metadata across games and
checks pinned digests even on unchanged tags. For older public links without digest pins it can confirm
an unchanged tag with a HEAD request to github.com, whose redirect counts only when it's to that repository's
own release. Private links always use the API. When GitHub refuses more requests, Settings shows the limit and
when to retry; when it gives no answer to trust about an addon (a sign-in page, a repository gone, a
`release.json` that can't be read), Settings names the addon rather than showing no update. Each of GitHub's
answers gets at most 30 seconds. Starting a game cancels background requests and leaves an interrupted check
eligible for the next launch. The 3 hours start before the updates, so one that takes the app down with it isn't
tried again at every start. The downloader maps the packed
zip from a temporary file. Extraction releases each file after writing it, and batch updates release
each addon's data before processing the next.

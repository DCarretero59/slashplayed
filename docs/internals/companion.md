# The Mac companion

The Mac companion (`apps/companion`) builds and signs the device app, puts each game's client and
the start of its game data in the app's container, and launches it. This page is its pipeline and the
game data it copies.

## The pipeline

The Mac companion app (`apps/companion`) does all of this on the user's Mac, for whichever games
they've chosen for the device, whether or not the game is installed on the Mac:

1. **Build the app.** The launcher, the on-device JIT helper (`PlugIns/SPJitHelper.appex`), on a paid team
   Slashplayed's own loopback VPN (`PlugIns/SPTunnel.appex`), the shims,
   the shims' `exports.json` and `rewrite-map.txt`, the system root certificates (`sproots.plist`), the
   addons, the third-party licenses (`licenses/`), and the filled-in Info.plist and entitlements go into
   `Slashplayed.app` (`ClientAssembly.assemble`). The app holds no game. The companion makes or refreshes
   explicit-App-ID development profiles with the user's own team, one for the app, one for the helper, and
   one for the tunnel (by building a tiny stub project with `xcodebuild -allowProvisioningUpdates`), signs
   everything, the extensions before the app, and installs it with `devicectl`, unless the device still holds the install
   this Mac made of this build (`ClientBuild.installNeed`). There's one build per platform (`client-ios`,
   shared by the iPad and the iPhone, and `client-xros`), the same whatever games a device has: it's
   rebuilt only when the companion's resources, the bundle ID, or the entitlements change, or its profile
   is about to run out (`ClientBuild.isComplete`). A device's app may have been deleted there or
   installed from another Mac, so the companion keeps a record per device of the build it installed, and
   checks it against the app `devicectl` lists there: every install puts the app in a new folder, so one
   made since is told apart. Then it makes sure the app has what the helper needs (see [The on-device JIT
   helper](loading.md#the-on-device-jit-helper)), in its data container, which the install comes before.
2. **Fetch the client.** The companion asks Blizzard's patch service for each game's current build and
   downloads just the arm64 slice of that build's Mac client from Blizzard's CDN (`BlizzardCDN.swift`:
   one ranged request for the chunks that cover it, about 50 MB, each checked against its key, and
   cached in `~/Library/Application Support/Slashplayed/cdn/`). The dev script
   `apps/client/seed-client.sh` takes the same slice from the Mac's install instead, with `lipo -thin
   arm64`: for the same build it's the same bytes.
3. **Check binds.** Every import of the slice is looked up in the bundled `exports.json` (what each shim
   and system library exports, under the names the client gives its libraries). An import nothing
   provides means a game patch added something Slashplayed doesn't cover yet; the companion stops with a
   clear message instead of copying a client that would fail to load (`BindCheck.swift`).
4. **Copy the client.** The companion reads each game's stamp back from the device
   (`Library/spgames/spbuild-<flavor>`) and, when it's missing or older than the CDN's build, copies the
   slice, unchanged and unsigned, as `Library/spgames/wow-<flavor>`, then its `.build.info` row,
   `spsource-<flavor>` (`mac`), and the stamp last (`ClientBuild.copyClient`). A game patch comes to
   that: a ~50 MB copy, not a new app. A newer client the device fetched itself stays (see [Updating on
   the device](device-app.md#updating-on-the-device)).
5. **Game data.** The client streams its own game data from Blizzard's CDN, so by default the companion
   sends only `.build.info` and the configs its row names. **Copy Game Files from This Mac**, a per-device
   choice, copies the Mac's store instead, only the archives the device's games use. See [Game data on the
   device](#game-data-on-the-device).
6. **Launch and load.** At every launch the helper, on the device, attaches to the app and services one
   stop, the JIT prepare ([Running the client](loading.md)), then detaches, and the launcher loads the
   client with spguest ([Loading the client](loading.md#loading-the-client-spguest)). The Mac isn't
   needed: a launch from the home screen works the same as one from the companion.

### What Play asks the device

Every question to the device is a `devicectl` run of its own, about 0.2 s each, one after another. With
nothing to do and one game Play asks eleven: the paired devices, the app, the disk image's version, all of
`Library/`, the client's stamp and source, the running processes, all of `Documents/`, `.build.info`,
`Library/` again, and the lock (each game more is two more). `PlayTests` pins the list, running `Pipeline`
itself against a made-up device (`PlayHarness`, `fake-devicectl.py`).

An answer is never kept for later. Two are used twice, by the step that asked and the one right after it,
with nothing asked of the device in between but what the second needs: the pairing check's listing of
`Library/` also finds the clients (`setUpHelper`), and the files step's, its last question, also says
whether the identity file is there (`syncGameFiles`). Either step having sent anything has it listed again.
The files step always lists for itself, so what changed since the clients were looked at (another Mac's
companion, the game, a person) is seen.

What an answer can't be trusted for costs another question:

- **The device was there when Play began**, so the wait for it isn't a question of its own: the app's
  listing, the next one, tells. If that gets no answer, Play waits for the device and asks again
  (`installBuild`). A build in between has the device looked for first.
- **A listing of `Library/` cut short.** `devicectl` can leave files out without an error. One that's empty,
  or lacks a file known to be there (the disk image's version, just read or written; then the companion's
  files the listing before had), is asked for again (`Device.library`). `Library/spdelete.txt` is sent only
  when it names something or the device still holds an earlier list, but when the listing still isn't sure to
  be whole, it's sent anyway.

Whether the client is running is asked before a client's copy and before the files step. Which team's
Slashplayed it is (the app listing) is asked only when one runs. `Library/spmacregion-<flavor>` is dated by its
content (`GameFiles.contentDate`), since a `us` file and an `eu` one are the same size; a device that gave
another date back would only get it at every Play, as before.

## Entitlements and free teams

The entitlements are `get-task-allow` (a debugger may attach; development signing gives it),
`com.apple.developer.kernel.increased-memory-limit` and `extended-virtual-addressing` (Retail needs
more than the default ~5 GB limit; with them it's ~8 GB), and `com.apple.developer.networking.networkextension`
(`packet-tunnel-provider`), so the launcher can turn on the app's own loopback VPN, which claims it too
([Slashplayed's own loopback VPN](loading.md#slashplayeds-own-loopback-vpn)). Xcode grants a paid team
Network Extensions with no request to Apple. A free Personal Team can't have `extended-virtual-addressing`
(Apple refuses the profile) or Network Extensions ("Personal development teams … do not support the Network
Extensions capability"), so the companion leaves both out for one (`Signing.freeTeamDropped`) and builds
its app without the tunnel, which then waits for another loopback VPN;
`increased-memory-limit` alone runs every flavor, Retail included. A paid team whose profile request with
Network Extensions fails anyway, for the app or the tunnel's App ID, in the way that only says it couldn't
make a profile (`Signing.mayGoWithoutTunnel`), gets its app built again without the tunnel, as a free team's;
the team is remembered (`teamsWithoutTunnel`), so the build's record of what it left out matches, and the next
new build asks again. Onboarding's team checks do the same. The stub's profile request names all
three, and each extension's leaves out what it doesn't use (`helperDropped`, `tunnelDropped`). A free team's profile lasts 7 days,
and the companion re-signs within two days of that. A device set up by `slashplayed-companion`, or one
signed in to Apple in the launcher, renews its own profiles instead ([Renewing the app's
profiles](loading.md#the-on-device-jit-helper)), so it doesn't need the computer again for them.

## Third-party licenses

Every third-party component that ships carries its license text, generated at build time from the
pinned sources. The device app's `licenses/` has idevice's with every Rust crate the JIT helper links,
spapple's with isideload and every Rust crate the launcher links, the Rust standard library's notices, and
Goodmountain's license (`goodmountain.txt`, from `scripts/fetch-font.sh`). `scripts/build-idevice.sh` and
`scripts/build-spapple.sh` each run `scripts/crate-notices.py` over `cargo tree` for the same features and
targets as their build, and fail on a crate whose source has no license text (spapple's also on a
GPL-family one); crates that declare MIT but ship no file get the text from
`scripts/crate-licenses/`. The companion's `Contents/Resources/Acknowledgements/`, linked from its About
panel and Help menu, has Sparkle's (a build phase copies it from the SPM checkout), idevice's as the
companion links it, and the device app's: idevice's and spapple's for each device platform, and
Goodmountain's. `AcknowledgementsTests` checks idevice's and spapple's notices against the crates the
archives' own symbols name.

## Without a game install on the Mac

A game install on the Mac is optional, and so is Battle.net. The companion's pipeline doesn't read the
install; it's the source of two choices only: **Copy Game Files from This Mac** (step 5) and **Play with
My Mac's Battle.net** (see [Sandbox redirects](shims.md#sandbox-redirects)), which the menu by Play
offers only when one of the device's games is installed. The small identity file login needs from the Mac
needs no install. Onboarding (`Onboarding.swift`) requires Xcode, the team, the device, and a game per
device. Its VPN step only reports which devices have LocalDevVPN and always passes, since any loopback VPN
works and nothing on the Mac can tell one apart; its last step lists what the Mac has installed and always passes.

## Game data on the device

All games share one app container, so the shared `Data/` store is copied once.

`Documents/` is laid out like the Mac's install: `.build.info`, the shared `Data/` (`config/` and
`indices/`, named by their content; the store: `data/` with its `data.NNN` archives and `.idx`
indexes, `ecache/`, and a folder of indexes per product), and each game's folder. Two writers can fill
the store: the companion's copy (`GameFiles.swift`) and the device's own client, which fetches whatever
its build needs and isn't there (an empty store, a patch's new content). Each keeps its archives and
indexes consistent with each other, but not with the other's: the client reads the newest `.idx` of
each bucket, so an index one wrote points into archives only it wrote. So the companion never mixes
them:

- **Without copying** (the default for a new device, and the only way without a game install on the Mac)
  it sends `.build.info` and the configs, plus each game's folder (`.flavor.info` and a first
  `Config.wtf`; the app places the addons, [The addons](device-app.md#the-addons)), and nothing of the
  store. The first launch from nothing sets itself up and reaches character select in about 2.5 minutes
  on the iPhone; after that the client fetches what each zone needs as it goes (`docs/research.md`).
- **With copying**, the store goes whole: every archive and index that differs, archives first and
  `.build.info` last, or none of it. It stays as it is, and the log and the files step say why, when
  the device's `.build.info` has a newer build of any product than its clients (an on-device update
  put it there), when the Mac's install of a chosen game isn't the build of its client (Battle.net
  hasn't updated it to Blizzard's current one yet; the device's client fetches the difference
  itself), when it is but hasn't run on the Mac since Battle.net put that build there (its build
  config in `Data/config/` is newer than every file in the game's `Logs/`; `GameFiles.Unplayed`:
  Battle.net finishes a patched game's part of the shared store only after its next session on the
  Mac, and a copy before that quit TBC Anniversary on the iPhone with "Invalid schema … for Table
  StartupFiles"), or when the device's client has written an index since the last copy whose version
  outranks every one the Mac has for its bucket (`GameStore.outranking`). The Mac's configs and CDN
  indexes, named by their content, are copied either way. A store the device's client streamed is a
  few archives of its own, so the first copy after it sends the Mac's whole store again (24 GB for
  Classic Era); a store a copy made isn't re-sent, as the client doesn't touch the archives up to
  character select. The log says why each store file goes (`GameFiles.storeSummary`: how many are
  missing, another size, or the same size with another date, and the first of each with the device's
  size or date against the Mac's).

The Mac's build of a game is its row in the install's `.build.info`, or, for an installed game the file
doesn't list, the build config in `Data/config/` whose `build-uid` is the game's product and whose
`build-name` names the build of the client in its folder (`GameStore.installTable`). Battle.net can
leave installed games out: after its agent's record of the installs is reset, the next install writes a
`.build.info` with its own row alone. Nothing else in
the install says such a game's region or language, so it gets `Flavor`'s defaults (`us`, US English).

Battle.net writes the store as it updates, so a sync that goes by it waits until the install's `Data/`
and `.build.info` have been untouched for 2 minutes (`GameFiles.quietPeriod`). It plans first and looks
after: a plan that copies a file from the Mac's `Data/` or its `.build.info` row, deletes one for what's
there, or calls an unfinished copy done (`Plan.usesMacData`), or that couldn't be made, waits if
anything changed in that time, while it was being made included, then stops a client started meanwhile
and plans again. Any other Play goes on at once, such as one whose store is left as it is.

No order of the store's files leaves it readable if a copy stops partway: over a store the device's
client streamed, the copy replaces the client's archives before it sends the indexes that point into
them, and in between the client's own indexes, still the newest, point into the Mac's bytes. Every game
then quits about 3 s in with "Your World of Warcraft installation is damaged". devicectl can't rename or
delete, so the copy is made to finish instead: just before the store's first file it writes
`Library/spcopying.txt` saying `copying`, and once every copy has succeeded, `done`
(`GameFiles.copyMarker`). The next Play that finds `copying` finishes the copy whether or not the device
copies game files (only the ticked games' archives, as any copy), ignoring the client's indexes (they
can't be trusted over a half-copied store), or, with no game install on the Mac or a store it can't copy
(above), says why at the files step. The launcher won't load a game over `copying`: it says the copy
stopped and that a Play finishes it, before the sign-in, and it deletes a `done` marker.

Either way the `.build.info` rows and configs come from Blizzard, not the Mac: for each game whose image
is Blizzard's current build, the row (`BlizzardCDN.buildInfoLine`: the version row's keys and version,
the cdns row's CDN columns, and the Tags of a US English install, or the Mac install's) and the build,
CDN, and KeyRing configs it names, so the device's data always names the build of its image. The
companion first reads the device's `.build.info`; a game whose image is older keeps the device's row, as
does a product whose build on the device is newer (by `Version`), which gets none of the Mac's files
(`GameStore.deviceBuildInfo`). `.flavor.info` is written by the companion too, for the ticked games, and
by the launcher at every start when it isn't the game's (`flavor_info` in `launcher.m`): Classic Era, TBC
Anniversary, and MoP Classic are one client, which reads it to know which game it is, and TBC Anniversary
without one, its image from a dev build, read MoP Classic's static data and stopped with #134 ("Invalid
schema … for Table StartupFiles", the iPhone). Old indexes are listed in `Library/spdelete.txt` only when
the store was copied, and only ones older than the device's `.build.info` (which carries a date no later
than the last copy): an index the device's client wrote is never deleted. `devicectl device copy` skips a
file whose size and modification time both match the destination's, so a `.build.info` the companion
writes is dated one to two seconds after the device's (or the Mac's, when the store goes), on a whole second:
a second after a date with a fraction can read back as just under one, which counts as the same date.

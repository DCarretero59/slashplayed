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
nothing to do and one game Play makes twelve: the paired devices, the app, the disk image's version, all of
`Library/`, the client's stamp and source, the running processes, all of `Documents/`,
`Library/` again, `.build.info`, the delete list (sent, empty), and the lock (each game more is two more). `PlayTests`
pins the list, running `Pipeline` itself against a made-up device (`PlayHarness`, `fake-devicectl.py`).

An answer is never kept for later. Two are used twice, by the step that asked and, once, by the one right
after it (`Pipeline.takeLibrary`): the pairing check's listing of `Library/` also finds the clients
(`setUpHelper`), and the files step's, after which it only reads `.build.info` and sends the delete list, also
says whether the identity file is there (`syncGameFiles`). Either step having sent anything else has it
listed again.
The files step always lists for itself, so what changed since the clients were looked at (another Mac's
companion, the game, a person) is seen.

When planning a copy or checking **Copy Everything Again**, the companion reads sizes and dates from
that listing only for `Data/`, `.build.info`, and the games' `.flavor.info` files (`GameFiles.gameDocuments`).
Parsing the dates of 28,000 addon files it wouldn't use took another 1.3 s on an M4. The device still
sends the same listing, and addon sync and the delete list's arrival check still read all of it.

What an answer can't be trusted for costs another question:

- **The device was there when Play began**, so the wait for it isn't a question of its own: the app's
  listing, the next one, tells. If that gets no answer, Play waits for the device and asks again
  (`installBuild`).
- **A listing of `Library/` cut short.** `devicectl` can leave files out without an error. One that's empty,
  or lacks a file known to be there (the disk image's version, just read or written; then the companion's
  files the listing before had), is asked for again (`Device.library`).
- **Whether a delete list is waiting.** The launcher takes `Library/spdelete.txt` when the app is next opened, whoever sent
  it and whenever, and a list from before may name an archive the Mac has again. Two listings can both leave
  it out, fetching it fails the same way when it isn't there as for other reasons, and a note on this Mac wouldn't
  know of another Mac's. So the files step doesn't ask: it always sends its own list, empty when there's nothing
  to delete (`GameFiles.sendDeletions`). If that fails, Play stops before the launch. A list that names anything
  goes after an empty one, a call more: `devicectl` skips a copy of the same size and date as the file there, and
  an older list can match a new one in both, but never an empty one in size.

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
  it sends `.build.info` and the configs, plus each game's `.flavor.info`, and nothing of the store. The
  app places the addons ([The addons](device-app.md#the-addons)) and makes a missing `Config.wtf` ([One
  app, every game](device-app.md#one-app-every-game)). The companion never sends that file, with copying
  or without: a device listing that leaves it out looks like a device without one, and what's sent would
  replace the player's settings. The first launch from nothing sets itself up and reaches character select
  in about 2.5 minutes on the iPhone; after that the client fetches what each zone needs as it goes
  (`docs/research.md`).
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

When a device holds only some of the Mac's games and that saves 4 GB or more, the archives and indexes
come from a store of just those games' blocks (`GameStoreCompactor.swift`, in `Paths.compactedStore`)
instead of the Mac's own. Its files are the only ones in the store the companion makes itself, so it also
picks their dates, and a sync skips a file whose name, size, and date the device already has. A changed
file often keeps its size (an index is padded to 64 KiB), so its date comes from its bytes alone
(`GameStoreCompactor.contentDate`: a second in 2001-2010, one of 2^28, from the file's SHA-256). They
used to get `.build.info`'s date, and when Battle.net moved blocks without touching that file, some indexes
or archives were skipped: the copy was marked done over a store with blocks that couldn't be read. The
dates mean nothing as times; the log shows them as they are. They're all before any `.build.info`, so the
rule below about indexes the device's client wrote never takes one for its own, and nothing has to be
remembered: a deleted cache, another device, or a Mac clock that went back gives the same bytes the same
date. A build from before this (`cacheFormatVersion` 1) is never reused, so the first copy after it sends
the whole compacted store once, which repairs a device that was left with such a store.

A rebuild (any change to the Mac's indexes calls for one) starts from the last build of the same games: its
archives are cloned as they are (`clonefile`, so no space and the same dates), the blocks they don't have go
into new archives, and the indexes are written again. So a sync after a patch sends the new archives and
indexes instead of the whole store. A block can stay when it has the same key and size: a key is the MD5 of
its block's BLTE header, which holds the MD5 of each chunk. Blocks are checked against that as they're
written (`isWhole`, on every core, while the same bytes are written and hashed); one that fails is copied as
the Mac has it, listed in `ready.json`, and read again by the next build. The rules that keep such a store
like one packed whole, and like the Mac's own:

- **Its shape.** Only the last archive may be smaller than 0.6 of the largest size (`minKeptShare`), and the
  next build with new blocks writes it again, filled up. The Mac's own archives are that uneven too.
- **Unused blocks** in kept archives stay in the indexes, so an archive is indexed to its very end, as the
  Mac's own are (none of 141 on one install has unused bytes after its last block), and to the game they're
  blocks of a game it isn't, as when the whole store is copied for one. They stay under 10%
  (`maxUnusedShare`), or everything is packed again and sent again. A device without room for them gets the
  store packed whole (`Pipeline.syncGameFiles`, `packAll`).
- **Never more archives than the Mac's store has**, whose own archive headers they start with.
- **Anything else packs everything**: a file of the last build that was changed, cut short, or lost (every
  file's size and date are in `ready.json`, and the indexes are hashed again), other games, an older
  format, a volume without clones, or any error on the way.

Before such a build is published it's read back from its files (`readBack`), as the game would find it: every
index's checksums and order, every block the games use found once, no two sharing a byte or passing their
archive's end, and each with the header of its key, size, and place. Kept blocks' other bytes aren't hashed
again. Reading a million headers took 11 s, once per patch. If anything is wrong, everything is packed.

The archives are written in chunks of 16 MB (`Disk.chunkBytes`): one is written and hashed while the next is
read, given its new headers, and checked over every core, with blocks that are next to each other in the Mac's
store read in one go. So a build holds two chunks in memory (more only for a block larger than one, 152 MB at
most on one install), whatever the store's size, and packing takes about as long as copying the same bytes.
Each chunk has its own autorelease pool: without one, what `FileHandle` read stayed in memory until the build
was done, about a gigabyte for each one packed.

The new build is written beside the last one and renamed into place, with its bytes on the disk first, and the
last one is deleted after that. Only when there's no room for both is it deleted before (which leaves as much
room as a rebuild always had), and not at all when that wouldn't be enough either. If the Mac's indexes
changed while it was written, it starts again, three times at most; then Play says to wait for Battle.net. One
build is kept, so two devices with different games replace each other's, and a cache that was replaced or
deleted is packed whole again, which a device that has kept archives then gets in full.

When packing fails because this Mac is short of space (`GameStoreCompactor.NoMacSpace`, either before writing
or when a write runs out of space midway), `Pipeline.planGameFiles` still builds the uncompacted plan to see
how many store bytes it would actually copy. If that exceeds the packed store's size by more than
`defaultMinSavingsBytes` (4 GB), Play stops before copying anything (`Pipeline.noMacSpace`, leaving the device's
files and copy marker untouched) rather than silently sending the Mac's full uncompacted archives. When the
device already holds the uncompacted archives—so only a patch's changes or the tail of an interrupted copy
would go—it falls back to the uncompacted plan as before, as it does on other compaction errors.

A device with every game of the Mac's (`Device.getsWholeStore`) has nothing to be left out, and used to be sent
each archive a patch wrote in, about 1 GB each: 130 GB for one month's patches on one install, most of the
store. It's now sent the store as it was sent last, with what changed added (`GameStoreCompactor.prepareWhole`,
in `Paths.wholeStore`). The rebuild, the reading back, and the publishing are the ones above. What differs:

- **The first set is the Mac's store as it is**: clones of its archives and indexes, with their dates, so a
  device that has them is sent nothing. After a patch the same clones stay, the new blocks go in archives
  numbered after them, and all 16 indexes are new (44 MB on one install).
- **Every block the indexes name is in it**, of an installed build or not, as in a copy of the Mac's own files.
- **The clones aren't checked** when they're made, and a block that Scan and Repair put right has the key and size
  of the damaged one. So a block stays in a clone only if it's in the same place on the disk as the Mac's own
  is now (`rewritten`, from `F_LOG2PHYS_EXT`), or if all of it matches its key. The set's key has every archive's size and
  date in it, as a repair can change no index.
- **More archives than the Mac has** (999 at most). Their headers follow the rule the game's own do
  (`makeArchiveSentinels`): made that way, 140 of one install's 141 come out byte for byte (the other one is
  what the rule starts from). If the Mac's own files are sent again later, the added archives are deleted from the
  device, known by their dates.

A clone takes no space until Battle.net overwrites what it shares, and the added archives take theirs, so the
set is limited: when a rebuild would hold more than 12 GB on the Mac (`maxWholeHeldBytes`), it's cleared to half
of that. The archives that give back the most go first: a clone is replaced by the Mac's archive of that number as it is
now, an added archive by what's still used of it, and each is sent again. A device's copy is larger than the
Mac's store by about half of what the set holds. The limit was picked from a simulation of two years of one
month's patches (32 GB of new blocks): 335 GB sent with 4 GB held, 174 with 8, 114 with 12, 94 with 16, and
72 with 24. On a made-up store at 1:150 with 14 such patches, 12 GB sent a seventh of what the Mac's own archives
took, and a quarter if the new blocks fall evenly over all archives. A very large patch (more than about 10 GB
of new blocks) still sends most of the store.

Overwriting a cloned block takes new space, so with a set, Battle.net's update needs room for what it overwrites
too. The set is therefore only kept while 30 GB is free (`minWholeFreeBytes`; that month's patches wrote 25 GB
at most, all together), by what's really free and not what macOS could clear. So **a large Battle.net update can need more
free space while a set is held than it did before there was one**: up to as much again as it overwrites in the
Mac's archives, on top of what it adds. That's looked at by every Play and
every 15 s while the companion is idle (`Pipeline.dropWholeStore`); below it the set is deleted and the Mac's own
archives are sent, as they were before. An update that writes more than what was free when the companion was last
open can still run out of room sooner than it would have. The same look deletes the set when no device is sent it: a
game unticked or new on the Mac, copying off, or the last such device or the game gone. It's kept out of
Time Machine, which would back up all of it.

Anything else that goes wrong starts the set over from the Mac's store as it is, which takes no space, or
leaves the Mac's own files to be sent: another volume than the companion's or one that isn't APFS (looked at before
any index is read), a full disk, or a set that was changed. A device without room for the added
archives gets the set started over too (`startOver`). If that doesn't fit either, nothing the device has is listed for
deletion (`Plan.freeable`): its indexes need the added archives until others have replaced them. A Play with nothing new only compares names, sizes, and dates
(`hasWhole`), and asks the device nothing more. Some games ticked with compacting off, or where it saves under
4 GB, still get the archives those games use, whole.
The Mac reads every built store back, but whether the game on a device reads one with kept or added archives
only the game can say, and no phone has shown it yet. If it can't, it quits with "installation is damaged", and
every patch would do that again. So the companion looks for that dialog in the console
(`ClientStop.saysDamaged`; the text is only known in English) and remembers what each device was last sent
(`BuiltOnStore`). When the store was built on another, the device gets only stores packed whole from the next Play on, or the
Mac's own files if it has every game: the older way, one full copy, and more to send at each patch. If it says so
of a store packed whole too, building on another wasn't why: that's taken back, and the message points to Copy
Everything Again. None of this asks the device anything more.

**Copy Everything Again** (Settings > Games, `Pipeline.copyEverythingAgain`) is the way back when a game
can't read a store that was copied. A sync can't see a damaged file whose size and date are right, and
`devicectl` skips copying over one while reporting success. The same bytes always get the same date, so
packing again changes nothing about that by itself. The request is therefore kept on the Mac first
(`CopyJournal.again`), and until a copy has written `done`, every sync that copies the store works by it:

- The compacted store must have been packed whole since the request (`ready.json`'s `packed`, `packedSince`):
  one with kept archives, or from before, is packed again. A copy that stopped goes on with the same one.
  The whole store's set must have been started from the Mac's store as it is since then: nothing of an older one is kept, not its
  clones either, as the damage may be in them, or the Mac's own archives put right since.
- Every file of the device's `Data/`, its configs and CDN indexes too, goes once, unless `copiedStamps` says it
  went since the request. A file of the store that looks the same gets an empty one first (`Copy.looksSent`), and
  the device is asked whether that's there. The configs and CDN indexes, most of the files (1,500) and few of
  the bytes, are compared by size alone, so they go without that, from a clone dated as it's sent
  (`Copy.redated`, `newDate`): never skipped, and never left empty by a stop. The indexes still go in folders, about
  27 calls instead of 1,500. One listed after its folder counts only with the very date it went with, since the
  one it replaces mostly has the right size, and one a folder turned out to delete goes again dated the same way.
  Any could still be cut short, so `copying` is written before all of them.
- Before `done` the device's files are listed: each must have the size it was sent with, and the store's
  their date, the others one from since the request (`GameFiles.notReplaced`). So whatever `devicectl` skipped or
  cut short while saying it worked, the copy counts as not finished, no game starts, and the next Play sends those
  files again. A listing that leaves files out is asked for twice.
- That rests on three things no phone has shown yet: that `devicectl` replaces a file with an empty one, that it
  lists empty files, and that it lists the dates it was given. None may leave a device where no copy finishes and no game starts:
  - A file seen empty just before it went (`CopyJournal.emptied`) needs only its size before `done`. One
    not shown as it was sent goes after an empty one at the next Play, configs and CDN indexes too
    (`CopyJournal.notShown`). So with other dates it's done after one more Play at most.
  - A device that keeps the file is found out at the store's first one. If the store was whole and nothing of it has
    been replaced (`CopyJournal.canCallOff`), the copy is called off: `done` is written, the request is dropped, and
    the games start as before. The first file of the store that goes, or may have, ends that for the request
    (`CopyJournal.untouched`), whatever is found out about that file later. Otherwise the message gives the last way out, deleting Slashplayed from the device
    and pressing Play, as it does when files are wrong a second time.
  - An empty file the folder's listing lacks is looked for in the listing the plan used, and both once more. If none
    shows it, the copy goes on with the whole file. When the plan's listing had it, that it's gone right after an
    empty one was sent says it was replaced, so it counts as seen empty. When that lacked it too, its size and date
    decide before `done`, as for a file that went without an empty one.
- What else is in the device's store is deleted: the game's own indexes and archives, which would outrank or
  outlive the new ones. That's also why an index the game wrote doesn't stop this copy. The delete list goes
  after the last file and before `done`, and only for these files is it looked for: it has to be in `Library/`
  with its full size, or, when Slashplayed was opened and took it, those files gone (`GameFiles.sendDeletions`).
  Otherwise it goes once more, and then the copy stops, unfinished.
- The launcher deletes when the app is next opened, and another sync may come before that and replace its list. So the Mac
  keeps what was listed, with sizes and dates (`CopyJournal.leftovers`): such a file counts as gone, and goes on
  every list until it is, the one sent before a copy or when one doesn't fit too (`Plan.replaced`). One the game writes later under the same name has another date, and stays.

The old store is replaced file by file, never deleted first, so the device is without a game for as long as a
first copy takes. Until `copying` is written nothing there has changed, and if there's no room, nothing does.
The other reasons to leave a store alone (above) still hold: the request then waits for a Play that can.

The Mac's build of a game is its row in the install's `.build.info`, or, for an installed game the file
doesn't list, the build config in `Data/config/` whose `build-uid` is the game's product and whose
`build-name` names the build of the client in its folder (`GameStore.installTable`). Battle.net can
leave installed games out: after its agent's record of the installs is reset, the next install writes a
`.build.info` with its own row alone. Nothing else in
the install says such a game's region or language, so it gets `Flavor`'s defaults (`us`, US English).

Battle.net writes the store as it updates, so a sync that goes by it waits until the install's `Data/`
and `.build.info` have been untouched for 2 minutes (`GameFiles.quietPeriod`). It plans first and looks
after: a plan that copies a file from the Mac's `Data/` or its `.build.info` row, deletes one for what's
there, or calls an unfinished copy done (`Plan.usesMacData`) waits if anything changed in that time, while
it was being made included, then stops a client started meanwhile and plans again. That includes finishing a
stopped copy with copying off. A plan that couldn't be made waits too, but only with copying on. Any other Play goes on at once, such as one whose store is left as it is.

No order of the store's files leaves it readable if a copy stops partway: over a store the device's
client streamed, the copy replaces the client's archives before it sends the indexes that point into
them, and in between the client's own indexes, still the newest, point into the Mac's bytes. Every game
then quits about 3 s in with "Your World of Warcraft installation is damaged". devicectl can't rename or
delete, so the copy is made to finish instead: just before the store's first file it writes
`Library/spcopying.txt` saying `copying`, and once every copy has succeeded, `done`
(`GameFiles.copyMarker`). The next Play that finds `copying` finishes the copy whether or not the device
copies game files (only the ticked games' archives, as any copy), ignoring the client's indexes (they
can't be trusted over a half-copied store), or, with no game install on the Mac or a store it can't copy
(above), says why at the files step. When resuming an unfinished copy, `GameFiles.plan` omits the
redundant `copying` marker write and skips files already matching on the device (including unchanged
`Library/spmacregion-*` files dated to the install's `.build.info`). The launcher won't load a game over
`copying`: it says the copy stopped and that a Play finishes it, before the sign-in, and it deletes a
`done` marker.

The CDN indexes go many to a call. A first copy has about 1,500, most under 0.2 MB, and a `devicectl` call
takes 0.2 s to 2 s whatever it carries. So the first goes by itself, which makes sure of the device's folder (a
listing of one that isn't there fails as a dropped connection does), and the rest go in folders of clones, at
most 128 files and 32 MB each (`GameFiles.sendIndexes`, `indexBatchFiles`): about a second of data, which is
what a drop can lose. A copy's first folder is only 8, and fewer than that go one by one. What `devicectl` does
with a folder is only known from its help, so each is checked: the device's folder is listed after it (once more
if anything is missing from the answer), and

- only a file listed with its name and size counts as sent; any other goes by itself, as every file used to;
- the indexes that were there before it (the plan's `presentIndexes`, and those this run sent) must be there
  still. Any that aren't go again in the same run, ahead of the copy marker, and no more folders do. One only the
  device's client had isn't on the Mac to send, and the client fetches it again;
- if nothing of it shows up, or it fails other than by a drop (a full disk on either side too), the rest of that
  copy goes one by one, and the log says so.

A drop stops the copy as at any file. The next Play may try folders again, but if one drops then too its files go
one by one, so a folder that can't get through never stops every Play. A folder's files are dirty in the
`CopyJournal` from before it goes until they're seen on the device, so a killed companion leaves none taken for
sent, and one that was dirty already must have the right date there too. The clones a killed companion leaves
(`indexes-<pid>-<uuid>` in the staging folder) are deleted by the next plan. Only these files go together: they're
named by their content, and they're outside what the copy marker covers. The archives, their indexes,
`.build.info`, the marker, and the delete list go one by one, in the order above.

Transient Wi-Fi `devicectl` tunnel drops during file listings, app installs, and copies are retried by
`Device.retryingDrops`, and drops during launches by `ClientLauncher`; both emit operation-scoped
`Device.DropEvent` notifications (`.retrying`, `.recovered`, `.exhausted`, and `.aborted`) without
retrying fatal errors or masking user cancellation. `Pipeline` consumes those events in FIFO order via
an `AsyncStream` into `WirelessDropTracker` and `StepRetryOverlay` alongside polled IOKit USB status
(`USBLink.now`, checked every 15 s in `watchDevice`, every 5 s during a copy, on each drop event, and at
action start or launch retry), updating the active step's retry detail and surfacing a non-intrusive USB
cable hint once an iPad or iPhone drops repeatedly over Wi-Fi (`USBLink.shouldSuggestUSB`; never shown
for Vision Pro or a device already on USB, and cleared once USB is detected or a new action starts).
Multi-file game copies run through `GameFiles.Transfer`, which excludes the internal `copying` marker
from user-facing counts, freezes in-flight byte estimates during retry waits, and measures throughput
only over winning commands on a monotonic clock (resetting on USB link changes). Before every `done`
marker attempt—including retries after drop backoff—it re-validates full-precision local source stamps
and live store paths across copied files, the store, and `.build.info` (ignoring volatile `shmem` and
`.DS_Store`), triggering a replan instead of marking a mixed store done. `GameFiles.Transfer` also
persists copied stamps and dirty destinations continuously to a per-device `GameFiles.CopyJournal`
(cleared once `done` succeeds) so interrupted, cancelled, or resumed Plays catch sub-second same-size
rewrites, and carries confirmed progress by destination across replan passes and finalization failures.
The journal is in the app's settings, but the companion goes by its own copy of whatever it saved since it was
opened (`CopyJournal.Store`): `UserDefaults` can give back a value older than the last one set. macOS drops every
process's cached preferences when it puts managed ones together again (`MCXCompositor`, a few times a night on one
Mac), and a read just then can overtake a write on its way to `cfprefsd`. `PlayHarness.readOldJournal` does that in tests.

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
An archive or index Battle.net saves while it's being copied, the last time in the second `devicectl` opened
it, would be skipped too, and the device's half-written one would stay through every later Play. The copy
notices the save (dates in full, `Transfer.run`) and plans the file again, so it knows: where the device's
copy then looks the same, or its listing leaves the file out, it sends an empty file first
(`Copy.looksSent`). It's one call more, for such a file alone, or for the one a copy stopped on when the
device has it or doesn't list it. What it knows is in this Mac's `CopyJournal`, so a companion without it
(another Mac's, or this one's settings gone) finishing the copy can't tell.

### What the delete list may name

The launcher acts on `Library/spdelete.txt` as soon as the app is opened: before it looks at the copy
marker, and whether or not a game is started. It does so again just before it loads a game, for a list that came
while the start screen was up. A file it can't delete stays on the list for the next start, and if that's an
index the game would read (listed, still there, and the newest of its bucket in its folder,
`sp_listed_index_left`), no game is loaded: the store it belonged to is gone. An index with a newer one beside
it does no harm, and neither it nor an archive stops a game. So the marker protects nothing from the list, and
a list is only ever there when the store beside it can do without everything it names:

- **It goes after the last file and before `done`** (`markDone` in `Pipeline.syncGameFiles`). A copy that
  stops leaves `copying` and no list of its own.
- **A list from an earlier sync is emptied before the first file.** It may name an archive this copy
  sends, and Slashplayed, opened during the copy or after it stopped, would delete it. The device is then
  listed and planned for again, for what the launcher had deleted by then. This happens only when store
  files are to go, and the listing shows a list with something in it or the last list this Mac sent named
  anything (`deleteListSent.<udid>` in the settings: a listing can leave the list out). A Play with
  nothing to copy makes no extra call, nor does a copy after an empty list. Not covered: another Mac's
  list that the listing leaves out.
- **When the copy doesn't fit, nothing of it was copied**, so the store there stays the one the games
  read. An old index's newer version never went, an archive the Mac's indexes don't use may be used by
  the device's, and a whole store has archives past a compacted one's last. The list is then empty, in
  place of any earlier one, but for one case (`Plan.freeable`): the unticked games' archives go, all of
  them, when the device's indexes are exactly the Mac's, its rows of the ticked games are the same
  builds, no copy was left unfinished, and the store isn't a compacted one. An index never goes.

The message then says only what does free room (`Pipeline.noRoom`): open Slashplayed and press Play again
in that one case; or untick the game just added, press Play, and tick it again, since a Play that copies all it
needs sends the full list. That second one is only said when there are archives to free that way: a compacted
store is replaced archive by archive, so what an unticked game took there is counted already. `NoRoomTests` runs each against a store whose blocks are looked up through
the device's own indexes.

## Addons and profiles sync

**Device > Sync Addons & Profiles…** (`AddonSync.swift`, `AddonSyncView.swift`, and
`Pipeline.syncAddonsAndProfiles`) provides three workflows over the same safe `Device.files`,
`Device.copy`, and `Device.fetch` helpers (reusing `Device.retryingDrops`, `WirelessDropTracker`, and
USB cable hints, and never passing `--remove-existing-content` to `devicectl`, which would wipe the
app's data container):

- **Mac to Device delta sync:** compares local files under `Interface/AddOns/` and
  `WTF/Account/<acct>/SavedVariables/*.lua` against the device's `Documents/` listing by relative path,
  size, and modification time (within 1 s, via `GameFiles.whyCopy`) so unchanged packs aren't re-copied,
  while rejecting source folders whose path explicitly belongs to another flavor. Slashplayed's built-in
  `SPKeyboard`, `SPMovie`, and `SPHover` folders are skipped case-insensitively, hidden entries and Finder
  metadata (`.DS_Store`, `._*`, and `__MACOSX`) and `.bak` files are excluded, and `Config.wtf` and
  credentials are never touched. Before writing any files (and only when planning finds work to write),
  `AddonSync.waitUntilClientStopped` verifies `clientPID()` succeeds (failing loudly if `runningProcesses`
  is missing) and waits for the player to exit WoW and close the Slashplayed app cleanly rather than sending
  `SIGKILL` (since Exit Game relaunches Slashplayed to its start screen). If Slashplayed was running and
  just closed, `AddonSync.runPushWorkflow` and `AddonSync.runMirrorWorkflow` refresh the destination listing
  and replan against whatever SavedVariables or account folders WoW wrote on exit. Cancelling a sync only
  cancels the sync task and never stops `ClientLauncher`.
- **Account-folder resolution:** discovers WoW account folders under `Documents/<flavor>/WTF/Account/`
  on the target device (preferring an exact or case-insensitive match to the source account, else the
  most recently updated account with SavedVariables, and falling back to the source account folder name
  when the device has none yet).
- **Atomic snapshots and cross-device mirror:** Device → Mac snapshots fetch into a `0700` payload directory
  inside a companion-owned `0700` staging container in the verified backup parent, publish atomically via
  `renameatx_np(containerFd, "payload", parentFd, candidate, RENAME_EXCL)` with `(st_dev, st_ino)` identity
  verification under a unique timestamped folder name (no account ID in the path) only after every file
  succeeds, and clean up via open descriptors on failure or cancellation. Cross-device mirrors plan first,
  check target free space, wait for a running client to close, replan if needed, and transfer through a
  `0700` staging directory with exact source/target device error attribution and wireless drop hints for
  both devices.
- **EllesmereUI scale preservation:** when **Keep destination UI scale** is on and `EllesmereUI.lua`
  already exists on the target device, `EllesmereUI.lua` is always verified even on same-length/same-second
  metadata matches, and is fetched and merged **before** uploading any file so a merge failure never leaves
  AddOns or SavedVariables half-synced. A byte-oriented Lua 5.1 lexer and strict SavedVariables table parser
  (`AddonSync.preserveEllesmereUIScale`) carries the destination's top-level scalar `EllesmereUIDB.ppUIScale`
  and `ppUIScaleAuto` entries into the incoming file without altering comments, strings, or nested tables,
  treats an explicit `EllesmereUIDB = nil` or empty reset file as having no destination scale, refuses to
  silently overwrite `EllesmereUI.lua` if either file is non-UTF-8, malformed, uses computed keys or missing
  field separators, skips uploading if the merged bytes already match the destination, and stamps the staged
  file at least 1 s newer than the destination's modification time (failing loudly if timestamping fails) so
  `devicectl` always writes same-length edits.
- **Folder-batched addon uploads:** because a real addon set can hold tens of thousands of small files
  and each `devicectl` call carries ~0.2–2 s of fixed overhead, `AddonSync.executePush` sends
  `Interface/AddOns/` files in bounded folder batches (modeled on `GameFiles.sendIndexes`), while
  `SavedVariables/*.lua` and the `EllesmereUI.lua` merge still go one by one in today's order. One addon
  file goes singly first to guarantee `Documents/<flavor>/Interface/AddOns` exists on the device. Once
  per sync, right before the first folder batch (and never when fewer files than a batch are sent), a
  throwaway trial in `Device.Domain.temporary` (`--domain-type temporary --domain-identifier <unique>`,
  completely separate from the app's container and not yet verified on a real phone) copies two tiny
  nested trees to the same destination and lists them back; folder batching proceeds only if all four
  probe files appear at their exact expected paths and sizes, otherwise every file goes one by one
  without failing the sync. Batches start with an 8-file probe and then go up to 1,024 files and 32 MB
  (`addonBatchFiles`, `addonBatchBytes`, `addonBatchLeast`), keeping each addon together where possible,
  avoiding case-only collisions within a batch, sending oversized files singly, and bounding temporary
  disk use on the Mac to one batch (`0700` staging trees of `0600` descriptor-copied files deleted
  immediately after each batch; dead-PID leftovers are cleaned up on the next push). Each batch targets
  `Interface/AddOns/<Addon>` when all its files belong to one addon already on the device and
  `Interface/AddOns` otherwise, never passing `--remove-existing-content`. After every batch, the
  touched device folder is listed recursively (once more if anything is missing from the answer): only
  files listed with their expected size (and date when replacing a same-size file or re-checking an
  interrupted batch) count as sent, while any others fall back to single-file copies; if nothing arrives
  or a non-drop error occurs (including Mac staging `ENOSPC`), the rest of the run goes one by one; and
  if any file that was already on the device before the batch still isn't listed after a second listing,
  a 2 s wait, and a third listing, folder batching stops immediately, logs without account names, and
  fails cleanly stating that those files aren't listed. An `AddonJournal` tracks in-flight dirty
  destinations and repeat batch drops per device so a batch that keeps dropping falls back to single
  files, clears the repeat-drop flag after any batch that arrives whole, prunes stale dirty entries for
  that flavor when a sync finishes, and ensures a next sync after any interruption never takes a
  half-sent file for sent even if its size and date match (sending an empty file first to defeat
  `devicectl`'s same-size-and-date skip).
- **Safety and privacy:** local directory walks, upload staging, and backup writes traverse from verified
  directory descriptors via `openat(..., O_NOFOLLOW)`, refusing symbolic links (including in ancestors)
  and special files; each uploaded file is streamed from its verified descriptor into a private `0600`
  staging file inside a `0700` directory before `devicectl` runs so retries never reopen mutable source
  paths; device paths and account names are validated against traversal segments; and
  `AddonSync.sanitizeFilesystemPath`, `AddonSync.sanitizePathForLog`, plus status-only `CommandFailed`
  summaries on listings and SavedVariables transfers keep WoW account folder names and SavedVariables
  contents out of the UI sheet, `companion.txt`, step details, and exported diagnostics.

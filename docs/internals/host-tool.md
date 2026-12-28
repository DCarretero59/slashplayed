# The host tool (no Mac)

The Slashplayed Companion for Windows and Linux (`apps/companion-rs`, Rust: the window,
`slashplayed-companion`, and the command line, `slashplayed-cli`, on one library) sets up an iPad or
iPhone from Windows, Linux, or a Mac without Xcode. It does what the companion does with Xcode and
devicectl, and nothing the device does for itself: the device installs and updates games, picks their
region, and writes `.build.info`, `Config.wtf`, and the addons. **Vision Pro stays Mac-only:** there's no
public visionOS developer disk image besides Xcode's, and pairing a headset without a Mac is unproven.
The tool refuses a headset.

One run, of the window or of `slashplayed-cli [install]`, which also signs the app again whenever the
device can't renew its own profiles:

1. **The device kit** (`src/kit.rs`): the device app, unsigned and, like every build of it, with no game
   in it, for iPad and iPhone only, which `scripts/release/device-kit.sh` assembles at release from what
   `bundle-resources.sh` stages, as `ClientAssembly.assemble` does. Only the bundle ID is left to fill in
   (`@BUNDLE_ID@` in the two Info.plists), plus the entitlements templates. A release build has the kit's
   SHA-256 compiled in (`build.rs`, `SP_KIT_SHA256`) and downloads it from its own GitHub Release;
   `--kit` names a local one. The kit comes first, so a bad download doesn't cost a sign-in. How it and the
   disk image are downloaded: **Downloads**, below.
2. **The device** (`src/device.rs`), over USB through usbmuxd: Apple's driver on Windows (Apple Devices or
   iTunes), the `usbmuxd` service on Linux, macOS's own on a Mac. If this computer isn't trusted, the tool
   pairs (lockdown `Pair`; the person taps Trust) and saves the record with usbmuxd, as Finder or iTunes
   would. If Developer Mode is off, the tool asks amfi to reveal it in Settings, on a connection of its
   own (amfid closes one after a request, so a reveal sent after the status query never arrived: issue
   #140), and says how that went. It doesn't stop there: installing doesn't need Developer Mode, and an
   installed development app the person tries to open, then a restart, shows the switch when the reveal
   doesn't. So steps 3 to 6 run, and a last step (`Step::DeveloperMode`) gives the person
   `flow::DEVELOPER_MODE_STEPS`; the window waits through the restarts and Turn On, while
   `slashplayed-cli` ends with them in its closing lines.
3. **The Apple ID** (`src/account.rs`), through the vendored isideload: GSA over SRP, 2FA, anisette from
   `mac-ani.jkcoxson.com` by default (`--anisette`, or the window's **Anisette server**, for another),
   claiming the Mac that server says it is, with two changes (`claim_server_model`) unless
   `--server-client-info`: the OS name is `Mac OS X`, since GrandSlam's login has answered 503 to a
   `<macOS;…>` one since about 2026-11-20, and the User-Agent is macOS 27.2's `akd`, since the one most
   servers name got a 503 on every request tried (44 of 44, against 0 of 74 with four others, 2026-12-24).
   Since 2026-12-25 it also answers an SRP init that doesn't name the app it comes from with -20970 ("Your
   account information was entered incorrectly"), whatever the Apple ID (issue #200), so init and "complete"
   name Slashplayed, in `X-Apple-Client-App-Name` and `X-Apple-I-Client-Bundle-Id` (either is enough, and so is
   `capp` in the request's `cpd`). An Apple ID with a typo gets -20970 too, so a sign-in that ends with it says to
   check for one, and not to change the password. The token request and renewals name no app: a token saved on
   2026-12-23 still got its profiles on the 26th from an app that named none anywhere.
   Since about 2026-12-21 GrandSlam also refuses new device identities at SRP init with -29004
   ("possible environment mismatch"), seemingly at random, and a refused one stays refused: 21 of 55 made
   on the 24th, and 158 of 177 on the 26th, on every server tried and whatever Mac they then claimed. What
   decides it is the serial number (`X-Apple-I-SRL-NO`) in the two provisioning requests, which the tool didn't
   send: on the 27th GrandSlam took 38 of 38 identities provisioned with one and 5 of 38 without, alternating on
   three servers, while sending it at sign-in changed nothing. The tool sends `C02000000000`, a placeholder
   other tools (isideload 1.0.1, Sidelight 1.4.3) send too, so most logins get by on their first identity. Apple
   could block a number everyone shares, so after two refusals in a login the next identities are made without
   it, and so is one whose provisioning GrandSlam answers with an error number. On the
   24th, a model that isn't the server's was refused more often (11 of 18 new
   identities, against 4 of 18). A login whose identity is refused makes a new one and tries again, 60
   in all and none started after 3 minutes, without asking for the password again: nothing made from it has been sent by then. It doesn't
   once Apple has accepted the password, since a new identity would need another 2FA code. Without the
   serial number that's about a dozen tries: some 15 s on `mac-ani.jkcoxson.com`, at about a second each, but
   `new.ani.sidestore.io` took 13 s for each on the 26th and failed at 5 of 30, so three failures in a row end the sign-in, not one. The run
   counts the tries (in the window as they come; `slashplayed-cli` prints the first and every tenth). An anisette
   server that takes more than 30 s over a request, or goes quiet that long while an identity is made, ends
   the sign-in. GrandSlam
   also answers 502, 503, or 504 now and then (issue #188), so the vendored isideload resends what's safe
   to (SRP init, apptokens, startMachineProvisioning), starts the rest over (a busy SRP "complete" from
   init, at most 2 runs before a 2FA code, since a wrong password's could count toward a lock, and 3 after
   it; a busy provisioning from its start, at most 3), never replays the 2FA or developer-services
   requests, and waits 0.4 s doubling to 4 s with jitter (or Retry-After; 2 to 4 s before each login
   restart, for a short burst of 503s to pass), at most 60 s in all; the run
   says "Apple's server isn't taking the sign-in yet, retrying…" once while it waits,
   and a sign-in that still fails says it was Apple's side, not the password (VENDORED.md). The password
   is typed, used for the one login, and zeroed. The whole login lives in memory and ends with the
   process, so each run asks again. No tracing subscriber is installed, and `DEBUG_SENSITIVE` is cleared
   at start.
4. **Provisioning** (`src/provision.rs`), isideload's low-level developer-services API, not its
   `Sideloader`:
   - The device is registered.
   - The App IDs `<bundle id>` and `<bundle id>.helper` are found, or made only when missing and the
     team has room.
   - Capabilities are set in one v1 PATCH: increased-memory-limit, plus extended-virtual-addressing,
     which Apple refuses a free team: a free team gets 403, a paid one a 2xx. Any other status stops the
     run, rather than signing a paid team's app as a free one's.
   - On a paid team, whose kit has Slashplayed's own loopback VPN (`PlugIns/SPTunnel.appex`), the App ID
     `<bundle id>.tunnel` is found or made, and Network Extensions (`NETWORK_EXTENSIONS`) is turned on for
     it and for the app, in a PATCH each (the app's sends its memory capabilities with it). Apple refusing
     the App ID or the capability (403) isn't the run's end: the app is then signed without the tunnel and
     doesn't claim it, as a free team's is, and needs another loopback VPN. Any other answer to the PATCH
     (a 5xx, 401, 429) stops the run, as the memory capabilities' does, rather than ship the app without its
     VPN. Untested against Apple so far; Xcode does the same on the Mac.
   - The certificate is one whose public key is this computer's.
   - The profiles (the app's, the helper's, and with the tunnel the tunnel's) are downloaded and checked:
     application-identifier, the device, our certificate, and the entitlements.
   - Free or paid is the profile's call (`IsFreeProvisioningProfile`, or a 7-day life): listTeams has no
     flag for it. The team picker's "free" or "paid" is a hint from the team's type and its membership's
     name (`DeveloperTeam::is_free`), left out when they don't say, and nothing else depends on it.
5. **Signing** (`src/sign.rs`, `zsign/`): zsign, compiled in by the spzsign crate (`zsign/build.rs`) from
   the source `scripts/build-zsign.sh source` patches, with OpenSSL 3.5 from openssl-src. It's a crate of
   its own, at a fixed version, so a release's version bump doesn't rebuild OpenSSL.
   - Each bundle is signed with its own profile and the entitlements the Mac signs it with: the kit's
     templates, less `Signing.freeTeamDropped` on a free team. A profile's own entitlements carry more
     (keychain-access-groups). Without the tunnel's profile, the tunnel comes out of the app before
     signing (`kit::remove_tunnel`): zsign would sign it with the app's profile, and the device refuse it.
   - The key, certificate, and profiles go to zsign in memory (`zsign.patch`'s `InitData`).
6. **Install** over USB: an IPA built from the signed folder, with the Unix modes set by the tool so a
   Windows build is the same, through installation_proxy. That updates in place and keeps the container.
7. **Into the container** (house_arrest, AFC):
   - The RemotePairing record (`Library/sppairing.plist`, as `Pairing.send`), when the app has none.
   - The Apple token as `Library/spappletoken.json`, every run: the `xcode.auth` app token from this
     sign-in, its adsid, and the anisette server, machine identity, and client identity it was made on
     (`account::device_token`). The launcher imports it into its keychain (`spapple.m`) and gets the app's
     renewed profiles from Apple with it. Not with `--server-client-info`, whose client identity the
     device doesn't claim. It goes before the image, whose download can fail: the token ends with the run, so
     an image that failed first cost the sign-in's token too, and the app couldn't renew its profiles. Now
     pairing only (below) brings a missing image, with no new sign-in.
   - The developer disk image (below), last.

   Nothing else: the device installs and updates games with no credential on it. The token is only for
   the app's own profiles.

**The window's frames** (`src/gui`). egui draws only when asked: by input, by the run (`front.rs`'s
`Gui::with` asks at once for every report and question), or by an animation. The spinner is ours
(`gui/mod.rs`'s `spinner`), because egui's asks for the next frame at once, for as long as a wait lasts. On an
M4 Mac that took about 5% of a core, and half a core or more with the display off, when nothing holds the rate
back (thousands of frames a second). Ours asks for ten a second, about 1% either way, and never delays the
others.

**Pairing only** (`flow::pair`: `slashplayed-cli --pair-again`, and the window's **Pair Only**, offered at
the sign-in when the app is installed) is step 2, then step 7's record and image for the installed app,
which installation_proxy finds as the user app whose executable is `slashplayed` (or `--bundle-id`'s). No
sign-in, so it works when Apple refuses one (issue #122). `--pair-again` skips the kit too and refuses the
install's flags it would ignore (`--apple-id`, `--team`, `--kit`, `--anisette`, `--server-client-info`,
`--revoke-oldest`); the window reaches Pair Only through `flow::install`, so it still downloads the kit
first. With Slashplayed installed more than once, the window doesn't offer Pair Only and says to use
`--pair-again --bundle-id`. The record is replaced even when there's one, and the app's signing isn't
touched: before pairing, `profile::signing_expiry` says when it stops opening, and a lapsed one is said in
the closing lines (it pairs anyway). iOS opens the app on any installed profile for its App ID, so
misagent's whole list counts, not only the embedded profile, which the host can't read. But only a profile
for its exact application-identifier (installation_proxy's) that lists the device and a certificate named
as its signer (installation_proxy's SignerIdentity), and only until that certificate's notAfter, then the
earlier of the app's and the helper's, as the launcher's `sp_profile_expiry` does. Profiles for the App ID
on the device with none for the signer count as lapsed, not as none: the profile the app was installed
with lists its certificate, so that one is gone. The device test that
found this (iPhone, 2026-11-28) had twelve profiles for the app and its helper, all Xcode's and all listing
the signing certificate. The latest ran to 2027-11-12 while the certificate ran out 2027-06-14. The
name can't pick the certificate out: six of the eight on those profiles had the signer's exact name, so the
check said 2027-10-28, the latest of them. Taking the earliest instead would say 2026-12-24, another of
them, which the app isn't signed with, so the date errs late, never early. So the launcher says which
one it is: at every start it finds the embedded profile's certificate inside its own code signature and
writes `Library/spsigner.json` (the certificate's SHA-256, its notAfter, and the app's bundle path;
[device-app.md](device-app.md#keeping-the-app-signed)). When that file's bundle path is
installation_proxy's `Path` for the app (iOS makes it new whenever an install changes the bundle, so a
re-sign since the app last opened doesn't count), a profile counts only if it lists that exact certificate (`profile::Signer::Exact`), and
the iPhone's check says 2027-06-14. Without it (an older launcher, or an install not opened since), it's
the name, as above.

**The signing key** stays between runs in the OS credential store, never a file: the macOS Keychain,
Windows Credential Manager, or the Secret Service on Linux (`src/keystore.rs`). There's one item per
Apple ID, and it's stored before Apple sees a request for it. With no store (a Linux box with no Secret
Service), each run makes a new key and certificate. At the team's certificate limit, the tool revokes the
oldest certificate a Slashplayed tool made (machine name "Slashplayed companion", the earlier
"Slashplayed setup", or the spike's "Slashplayed spike"), and never anyone else's. Xcode's Manage
Certificates lists only Apple Development certificates, not the "iOS Development" kind these are, so this
is the only way such a slot comes back without a paid team's developer site.
- With no store, the tool can't find its certificate again next run, so it would reach the limit every
  run and keep revoking, possibly another computer's certificate (that computer's device then won't open
  Slashplayed until it runs again). So without a store it asks first: the window shows the certificates
  with Revoke and Cancel, and `slashplayed-cli` stops at the limit and revokes only with
  `--revoke-oldest`. With a store it revokes without asking, at most once per computer.

**Downloads** (`src/download.rs`: the kit's and the disk image's, one helper).
- **What's tried again:** a connection that failed, dropped, or went 60 s without a byte, and HTTP 5xx, 408,
  and 429. The mirror answered 503 (`Backend.max_conn reached`) on 4 of 4 cold runs on 2026-12-27 (one
  network), and the next tries got through. Any other answer ends the download.
- **From where it stopped:** only when the server gave a strong ETag, with `Range` and `If-Range`, and only
  onto a 206 with that same ETag. A 200 replaces what was there. A 416, a `Content-Range` that isn't the byte
  asked for, or another ETag (or none) or length starts the file over, without ranges from then on, so two files
  never mix. With a weak ETag, or none, a dropped file starts over each time. GitHub's releases and the mirror's
  host both give strong ones.
- **When it stops:** after 10 tries in a row that each brought under 64 KB, 40 in all, or 90 s since the last
  that brought more; and no try starts 15 minutes after the first, however far they got. The waits are 0.5 s
  doubling to 4 s, half of each random, or Retry-After up to 30 s; a longer Retry-After ends it at once. So a
  server that only says 503 takes about 20 s to fail, and a dead link about two minutes. A slow download that
  keeps moving is never stopped.
- **What it doesn't decide:** whether the file is the right one. The kit's and the image's SHA-256 pins are
  checked over the whole file afterwards, and a mismatch ends the run: the file isn't downloaded again.

**The developer disk image** (`src/ddi.rs`). With no Xcode on the host, the
iOS cryptex comes from the `doronz88/DeveloperDiskImage` mirror at run time, from a pinned commit, each
file checked against a pinned SHA-256. Slashplayed never hosts it. The files go to `Library/spddi/` as
`DeveloperDiskImage.swift` puts Xcode's, with `version.txt` last. All of it is downloaded and checked first,
and then an older copy's `version.txt` and `files.txt` go before its files do, so a copy cut short (unplugged,
no room) is never named as a whole one: the next run, or the next Play from the Mac, copies it again. If one of
the two is there and can't be removed, the run stops before the image's files, and the old image stays whole.
`src/live/tests.rs` stops the token's copy and the image's at every request to a made-up device.
- The pin is the mirror's image as published: Xcode 27 beta's build 27A5228h.
- On a device the Mac companion set up, `version.txt` names Xcode's image, so the tool replaces that copy
  with the mirror's, which may be older (27A5228h in place of a local Xcode's 27B52). That's fine: the
  helper mounts only when no image is installed, and the mirror's mounts on every iOS version that Xcode
  27 supports. The next Play from the Mac copies Xcode's back.
- The device still trusts only Apple's signature. The helper has the image personalized by Apple's TSS
  for the device before mounting it.
- On iOS 27 the image is a cryptex that stays installed across restarts: a device needs one once, not
  after every reboot. Testing this on a Mac needs care, because CoreDevice installs Xcode's own image
  whenever devicectl starts a developer service (`apps/client/run.sh` does). Remove the installed one
  with idevice's `cryptexd uninstall com.apple.MobileAsset.DDI`, then launch from the device, unplugged.

**Credentials** follow the companion's rules:
- The pairing record goes from idevice's memory straight to the device over AFC, so it never touches the
  host's disk.
- Logs give sizes only. The scratch folder (private, deleted at exit) holds only the kit, the app, and
  the IPA.

**isideload is vendored** (`apps/companion-rs/vendor/isideload`, `VENDORED.md`, `isideload.patch`).
- Upstream links its LGPL-2.1 signer, apple-codesign-quick, unconditionally. A static binary would then
  carry the LGPL's relinking terms, so the vendored copy puts the signer behind an off-by-default feature.
- `scripts/check-tree.sh` checks that the signer stays optional and that the idevice pin and version
  agree with the rest of the repo.
- `scripts/crate-notices.py --deny-copyleft` fails a release build that links any GPL-family crate.

**Releases.**
- **Every `v*` release, labeled experimental**: `release.yml` attaches the kit to the release, then
  builds the tool against it for Linux x86_64 and aarch64 and Windows x86_64 (`companion-rs-build.yml`).
  The Windows `.exe` is unsigned, so each archive gets SHA256SUMS lines and a build-provenance
  attestation.
- `apps/companion-rs/package.sh` packs each archive with its notices: the crates, the Rust standard
  library, zsign, OpenSSL, and zlib/minizip.
- CI's `companion-rs` job tests and builds it on Linux and Windows.

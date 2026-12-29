# Slashplayed guide

Everything past the [README](../README.md)'s getting started. When something goes wrong,
[troubleshooting](troubleshooting.md) has the fix for each message.

## Setup

Slashplayed comes in two parts: **Slashplayed Companion** on the Mac, which builds, signs, and
installs the app, and **Slashplayed** on the device, which runs the game.

The companion's setup assistant goes one step at a time and offers a fix for each problem it finds:
Xcode, your Apple ID and team, your devices, the loopback VPN, and which games go on each device. An
optional step shows which games are installed on the Mac, if any. Then it installs Slashplayed on
each device you pick. **Help > Setup Assistant…** runs the checks again later.

- **Xcode** needs an administrator's password once, the first time it's set up. After that, a
  standard macOS account works ([details](troubleshooting.md#xcode)).
- **An iPad or iPhone** pairs over USB: click Allow when macOS asks to let the accessory connect,
  then tap Trust on the device.
- **Vision Pro** pairs in Xcode > Open Developer Tool > Device Hub, with Settings > General > Remote
  Devices open on the headset.

## Playing

Open Slashplayed on the device and tap a game. The Mac can be asleep or away.

Before you tap a game, the start screen shows launch readiness below the logo:

- **Controller:** when a gamepad is connected, its name, battery percentage, and charging state appear
  automatically (when the controller reports battery).
- **LocalDevVPN (iPhone and iPad):** shows whether LocalDevVPN is ready, on with developer services not
  answering on the default port yet, or off, with an **Open LocalDevVPN** button when it's off so you can
  turn it on and return before starting a game.
- **Signing countdown:** shows the days remaining on a 7-day free Apple ID, or within 30 days of expiry on
  a paid team, and notes whether an on-device Apple renewal token is active; tap it to open **Settings >
  Signing**.

Or press **Play** in the companion, with the game picked in the menu next to it. Battle.net doesn't
need to be running. After a game patch, Play copies just the new game program to the device (about
50 MB). It rebuilds the app itself only after a companion update, when you switch Apple ID or team,
and when the app's provisioning profile is two days from running out (every 5 days or so on a free
Apple ID, about once a year on a paid one). It installs the app again when the device's copy is
missing or came from another Mac.
Keep the device awake while it works: unlock the iPad or iPhone and connect its cable, or wear the
headset.

The first start of each game takes a few minutes while it fetches its data from Blizzard (about 2.5
minutes to character select for Classic Era on an iPhone over Wi-Fi). After that, it fetches what
each zone needs while the game is on screen.

## Using WireGuard

With a free Apple Account and without LocalDevVPN, the free [WireGuard](https://apps.apple.com/app/wireguard/id1441195209) app from the
App Store can be the loopback VPN. Slashplayed makes the tunnel on the device and runs its other end
itself, so there's no server and nothing to type:

1. Install WireGuard on the iPad, iPhone, or Vision Pro.
2. Start a game in Slashplayed. On **Turn on your loopback VPN**, tap **Add Slashplayed to WireGuard**,
   and choose WireGuard in the share sheet (or **Save to Files**, then in WireGuard tap **+** > **Create
   from file or archive**).
3. Allow the VPN configuration when the device asks.
4. Turn on the **Slashplayed** tunnel in WireGuard and come back to Slashplayed: the game starts by itself.

From then on the screen says **Turn on WireGuard** when it's off. What to know:

- **Slashplayed can't turn WireGuard on.** WireGuard has no link another app can open, so you turn the
  tunnel on yourself: in WireGuard, in **Settings > VPN**, or, on an iPad or iPhone, from **Control
  Center** (add the VPN control) or with a Shortcuts **Set VPN** action. Or edit the tunnel in WireGuard
  and turn on **On-Demand Activation** for Wi-Fi, so it comes on by itself.
- **It carries only Slashplayed's own traffic.** The tunnel routes nothing but 10.7.0.1, the device
  itself, so leaving it on changes nothing else. The device runs one VPN at a time, though: with it on,
  another VPN is off.
- **Wi-Fi only, and no Airplane Mode way around it.** As with any loopback VPN, the device's developer
  services answer only on Wi-Fi. WireGuard also turns itself off with no network at all, so on cellular
  data, join a Wi-Fi network: Airplane Mode won't do, and in Airplane Mode the screen says **Connect to
  Wi-Fi** though Settings shows WireGuard as Connected.
- **Deleted the tunnel in WireGuard?** Tap **Add to WireGuard Again** on the **Turn on WireGuard** screen.

On an iPad or iPhone, hold two fingers still on the game for a moment and lift them to open the
in-game quick menu: **Copy**, **Paste** (pastes straight into a focused text box without asking and
keeps that copy ready for the on-screen keyboard bar's **Paste** button without a second prompt),
**Keyboard**, **Center Cursor** (recenters the virtual cursor inside the game view, useful when
switching between touch and gamepad or resetting a drifted cursor until a mouse pointer next moves),
and **Display** (live **Frame Rate** cap and **Thermal Saver** controls that apply immediately
without quitting and save to Settings).

## Signing in

The first time, Slashplayed asks for your **Battle.net email and password**. It keeps them in the
device's keychain (that device only, never synced) and signs the game in with them at every start, so
you never have to type your password into the game's login screen (typing email and password directly
into the game's own login screen fails). To save, view, or change it ahead of time, open **Settings >
Battle.net** on Slashplayed's start screen (the gear) and use **Sign In…**, **Show Email**, or
**Forget My Sign-In**.

If your account has an authenticator, enter its code on a hardware keyboard, or on an iPad or iPhone,
use the on-screen keyboard: tap the code's box, tap the keyboard button in the top right corner, and
type the code or tap **Paste** beside **Done** above the keyboard to paste a copied code.

If your Battle.net account has more than one WoW account (WoW1, WoW2, and so on), type the one to play in
the game's **WoW Account** in Settings, as the game's account list names it. Left empty, the game asks.
The device's choice holds for every start, Plays from the Mac included.

If the device's sign-in stops working, or you'd rather not save your password on the device and the
game is installed on the Mac, **Play with My Mac's Battle.net** in the menu next to Play signs in
through the Mac's Battle.net for that one launch. Click the game's Play button in Battle.net when the
companion asks. The companion catches the launch, moves your Battle.net launch credentials to the
device (it never reads their values), and closes the Mac's copy of the game. Your saved sign-in stays
for the next Play.

## Game patches on the device

A device updates a game itself when Blizzard patches it, with no Mac and nothing to set up, on a free
Apple ID too. When you open a game and Blizzard has a newer build, Slashplayed says so before the game
starts, downloads the new build's game program (about 50 MB; on cellular data or in Low Data Mode it
asks first), and checks that this version of Slashplayed can run it. Tap **Update**, and a few seconds
later the new version starts and fetches the patch's data as you play. **Play Anyway** plays the
version you have.

The companion's next Play copies the new build too, if the device hasn't taken it yet. Whichever gets
there first, the other leaves it alone, and a newer version the device took itself is never replaced by
an older one.

A game you haven't installed on the device reads **Install <game>** on Slashplayed's start screen: tap
it to download the game program, with no Mac. The game then fetches its data as you play.

## Game files on the device

Each game's folder is in the Files app, under On My iPad, On My iPhone, or On My Apple Vision Pro >
Slashplayed. A game's **Open in Files** in Slashplayed's Settings opens it.

- **Settings:** edit `WTF/Config.wtf`, or use each installed game's **Gamepad Mode** toggle,
  **Graphics Preset** picker (**Battery / Handheld**, **Cool 60 (Endurance)**, **Balanced**, and
  **High**), and optional **Upscaling** toggle in Slashplayed's Settings on the device to update them
  safely without touching your other `Config.wtf` settings.
- **Addons:** put an addon's folder in `Interface/AddOns/`, making the folders if they aren't there. Or let
  Slashplayed install and update them (below).
- **Leave `Data/` and `.build.info` alone.** Deleting files there makes the game quit with
  ["installation is damaged"](troubleshooting.md#your-world-of-warcraft-installation-is-damaged).

## Addons

Each game's **Addons** in Slashplayed's Settings (the gear on the start screen) lists the addons in its
`Interface/AddOns/` folder:

- **Browse the Catalog** installs addons from [Slashplayed's catalog](https://github.com/paulstraw/slashplayed-addons),
  filtered to the game. Each one downloads from where its author publishes it (GitHub, WoWInterface, or
  Tukui), previews its release, asset, and SHA-256 fingerprint before installing, and is checked against
  the catalog's fingerprint before anything is unpacked. When an addon needs another one the catalog has,
  Slashplayed offers to install both.
- **Add from GitHub** previews the latest release of a repository that isn't in the catalog, entered as
  `owner/repo` (`Stanzilla/AdvancedInterfaceOptions`) or its link, showing its release tag, asset name, and
  SHA-256 fingerprint before installing (skipping auxiliary `-upgrade.zip` archives when a release has no
  `release.json` and one primary zip, and adopting an existing hand-added folder of the same name after
  confirmation). For a private repository, save a fine-grained read-only personal access token (`Contents:
  Read`) under **GitHub Access Token…** (kept only in this device's keychain and sent only to
  `api.github.com`). Slashplayed pins that repository and each installed release's
  fingerprint on the device, warns if a release's file later changes, and refuses to overwrite folders
  owned by another addon.
- **Update**, **Update All**, and **Remove** work on what Slashplayed installed; each installed addon shows
  its repository, asset name, and truncated SHA-256 fingerprint, and updates preview the incoming release
  before installing. **Update Automatically** is off by default; when turned on, Slashplayed updates those
  addons itself when it opens, at most every few hours (GitHub releases without a published SHA-256
  fingerprint still wait for confirmation in Settings).
- Addons you added in Files are listed as updated by hand. One the catalog has (matched by its folder
  names) can be updated from it: its Update replaces your copy with the catalog's.
- **Open AddOns Folder** opens the folder in Files.

Changes apply the next time the game starts. Addons only on CurseForge or Wago aren't in the catalog; add
those in Files, or sync them from your Mac with the companion (below). When you quit a game (Exit Game or
Quit), Slashplayed opens again on its start screen, so you can change addons and play again without closing
the app. That needs the loopback VPN on, as playing does.

### Syncing addons and profiles from the Mac

In Slashplayed Companion on the Mac, **Device > Sync Addons & Profiles…** (⌘⇧A) moves addons and addon
settings without dragging folders through the Files app:

- **Mac to Device:** choose a game and source folder (defaulting to your Mac's install for that game, or
  any WoW, `AddOns`, or backup folder) and toggle **AddOns** and **SavedVariables / Profiles**. AddOns
  delta-copy only new or changed files (so large unchanged packs such as voiceover audio aren't re-copied),
  and Slashplayed's built-in `SPKeyboard`, `SPMovie`, and `SPHover` folders are always left untouched.
  SavedVariables copy account-wide `WTF/Account/…/SavedVariables/*.lua` files into the device's active WoW
  account folder (falling back to the source account folder name if the device hasn't created one yet),
  skip `.bak` backups, and never touch `Config.wtf` or sign-in credentials. Per-character `SavedVariables`
  folders aren't synced.
- **Device to Mac:** pull account-wide `SavedVariables/*.lua` from a paired iPad, iPhone, or Vision Pro
  into a timestamped snapshot folder on your Mac (using the most recently updated account when a device has
  more than one WoW account). You can restore a snapshot to any device later with **Mac to Device**.
- **Device to Device:** mirror new or changed account-wide `SavedVariables/*.lua` between two paired
  devices (for example, from an iPhone to an iPad).
- **Keep destination UI scale:** optional toggle when pushing SavedVariables to a device; if
  `EllesmereUI.lua` already exists on the target device, its `EllesmereUIDB.ppUIScale` and
  `ppUIScaleAuto` settings are preserved while the rest of your profile updates.

Syncing overwrites matching `SavedVariables/*.lua` files on the target device (even if the device's copy is
newer), so pull a snapshot first if you want a backup. If World of Warcraft is open on the source device
during a snapshot pull or cross-device mirror, log out or `/reload` first so its latest settings are saved
to disk. If Slashplayed is open on the target device, exit World of Warcraft first so unsaved settings are
saved, then close the Slashplayed app (since Exit Game returns Slashplayed to its start screen); the
companion waits until Slashplayed is closed, refreshes the device's latest files, and continues
automatically. On a device with multiple WoW accounts, the companion targets the matching or most recently
updated account. If you overwrite an addon that Slashplayed installed from its on-device catalog, updating
or removing that addon in Slashplayed's Settings later will still act on those folders.

## Copying game files from the Mac

If the game is installed on the Mac through Battle.net, turn on **Copy Game Files from This Mac** for
a device, and the companion copies the game's data before Play, instead of the device fetching it.
That helps on a slow connection. The first copy takes a while: Classic Era is ~25 GB, at ~33 MB/s over
the USB 2 cable an iPad or iPhone comes with (a USB 3 cable is several times faster). Later copies
send only what a patch changed. If an iPad or iPhone drops repeatedly over Wi-Fi during a file listing,
app install, launch, or copy, the companion suggests connecting a USB cable; if a copy stops partway,
pressing Play resumes without re-copying finished files.

The games share one store of data on the Mac, and Mists of Pandaria Classic's files are spread across
all of it, so copying it takes the whole store (~150 GB), though only about 23 GB is its own. Fetched
on the device, a game takes only what you've played: Classic Era is about 5 GB after 15 minutes
across three zones.

## Free Apple IDs and paid teams

A free Apple ID (a Personal Team) plays every game, with limits:

- The app's signature lasts **7 days**. The companion warns two days ahead and signs it again at the
  next Play. Or, optionally, sign in to Apple on the device (Slashplayed's **Settings > Signing > Sign In
  to Apple…**), and Slashplayed renews its own signing when a game starts in the last 5 days. That's a
  second sign-in to your Apple ID, through a third-party server, as sideloading tools do, so use a
  secondary Apple ID on the team if you can. Your password isn't kept.
- The first launch asks you to trust your Apple ID on the device.
- A free team can have only a few apps on a device.

A paid **Apple Developer Program** membership signs for a year, with none of those limits.
[Details](troubleshooting.md#free-apple-ids-personal-teams).

## Settings

- **The companion** (⌘,): team, bundle ID prefix, devices and their games, copying game files,
  the game install, and update checks. Changing the team or bundle ID
  prefix makes a new app on each device, with no game files: they're fetched or copied again.
- **The device** (the gear on Slashplayed's start screen): the saved sign-in, each game's build and
  where it came from, its region, its WoW account, its Gamepad Mode, Graphics Preset (**Battery /
  Handheld**, **Cool 60 (Endurance)**, **Balanced**, **High**, or **Custom** when customized), and
  optional **Upscaling** toggle (off by default; draws the 3D world at 85% scale with FSR 1.0 to save
  graphics work while keeping text, menus, and buttons sharp; changes apply the next time the game
  starts and can still be adjusted in the game), its addons, Open in Files, Reset Game Settings, and
  Display (backing scale, plus Frame Rate, Thermal Saver, and Performance Overlay on iPhone and iPad).

## Updates

The companion checks for its own updates (turn that off in Settings), or use **Slashplayed
Companion > Check for Updates…**. A game patch can need a new companion version: the companion then
says the game version isn't supported yet, and the device says "This patch needs a Slashplayed
update". If no update is out, the companion's **Report It…** opens a pre-filled issue.

## Known issues

- **Leaving the game for more than about 30 seconds can disconnect it**: closing its window, taking
  off the headset, or another app in front. The system suspends Slashplayed, and changes from that
  session can be lost. Use the game menu's **Exit** or **Log Out** first.
  [Details](troubleshooting.md#closing-the-window).
- **A loopback VPN has to be on at every start.** Slashplayed's helper attaches to the game for a
  second or two to prepare its code, and reaches the device's developer services through a VPN on the
  device that sends 10.7.0.1 back to it (see the [README's requirements](../README.md#requirements)).
  The Mac or PC needs no VPN. With a paid team, Slashplayed turns on its own VPN by itself (the first
  time, tap **Allow** when the device asks to add its VPN configuration). When another VPN is already on, it
  asks first: **Use Slashplayed's VPN** turns yours off, and **Keep Mine** keeps using it. You can tick **Don't
  ask again** next to **Use Slashplayed's VPN** to switch automatically at every game start (turning your other
  VPN off and leaving it off afterwards), and turn that back off in **Settings > VPN > Ask Before Switching
  VPN** or by choosing **Keep Mine**. With a free one, if it's off,
  Slashplayed waits and starts the game once it's on: it opens
  LocalDevVPN for you when that's installed, and otherwise asks you to turn on your VPN in its own app.
  Apple took LocalDevVPN off the App Store in December 2026; if you had it, redownload it from your App
  Store purchases. Without it, use WireGuard ([Using WireGuard](#using-wireguard)). The VPN works only
  on Wi-Fi: on cellular data, start the game online, and turn on Airplane Mode only when Slashplayed's
  VPN screen asks for it. Before that screen, Slashplayed may renew its signing over the internet, and in
  Airplane Mode that renewal fails. Turn Airplane Mode off again when Slashplayed says "Waiting for the
  Internet" (not with WireGuard, which turns itself off in Airplane Mode).
- **The game's on-screen keyboard is on an iPad or iPhone only.** On a Vision Pro, chat and
  authenticator codes need a hardware keyboard.
  [Details](troubleshooting.md#the-on-screen-keyboard).
- **A mouse on an iPhone needs AssistiveTouch** for its cursor, with Perform Touch Gestures off.
  [Details](troubleshooting.md#no-cursor-with-a-mouse-on-an-iphone).
- **No intro movie on a game's first launch.** On an empty device the intro never plays, so
  Slashplayed marks it seen; watch it from the game's Cinematics menu.
  [Details](troubleshooting.md#no-intro-movie).
- **A cinematic can stay black** in the game. Tap the screen, then **Yes**, to skip it.
  [Details](troubleshooting.md#a-cinematic-stays-black).
- **The window can vanish** after the headset has been off for a few minutes. Press Play again: it
  stops the running client first. [Details](troubleshooting.md#the-window-vanished).
- **Heat.** On iPhone and iPad, **Settings > Display** (and the in-game two-finger touch menu's
  **Display** submenu, live without restarting) offers a **Frame Rate** cap (Unlimited or 30 fps on
  60 Hz iPhones and iPads; Unlimited, Automatic, 40, or 30 fps on 120 Hz ProMotion iPhones, where
  Unlimited stays at up to 60 fps and Automatic runs at 60 fps in light scenes and drops to 40 fps
  in heavier ones; Unlimited, 60, 40, or 30 fps on 120 Hz ProMotion iPads), an opt-in
  **Thermal Saver** toggle, and an
  opt-in **Performance Overlay** pill showing live frame rate, memory use, and thermal state; while
  Low Power Mode is on, iOS pins ProMotion screens to 60 Hz, so a 40 fps cap (or Automatic at
  40 fps) on an iPhone runs at
  30 fps until Low Power Mode is turned off. Picking a
  lower **Graphics Preset** (such as **Battery / Handheld** or **Balanced**) per game in Settings (note
  that separate in-game Raid and Battleground graphics settings still apply in instances if enabled) or
  capping the frame rate in game also helps. [Details](troubleshooting.md#heat).
- **No voice chat yet.** The game shows "Can't connect to a voice chat server right now", and
  Slashplayed doesn't ask for the microphone. [Details](troubleshooting.md#no-voice-chat).
- **A game patch can break it** until Slashplayed catches up. See [Updates](#updates).

To report something else, attach the zip from **Help > Export Diagnostics…**. It leaves out your
launch credentials and blanks your devices' identifiers and personal details.

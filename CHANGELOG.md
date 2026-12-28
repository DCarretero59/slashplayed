# Changelog

All notable changes to Slashplayed are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and Slashplayed uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- **Play** in the Mac companion gets to the game sooner when your device is already up to date: it asks the
  device about half as many questions first.
- With **Copy Game Files from This Mac** on, **Play** no longer waits up to 2 minutes for Battle.net to finish
  updating when there's nothing of its game data to copy to your device.
- When a game waits for you to turn on your loopback VPN, it now goes on as soon as the VPN is on, instead of up
  to 4 seconds later.
- When Slashplayed's own VPN is off, as it is after a restart, and your last game went through it, a game now
  turns it on about 3 seconds sooner.
- On an iPhone or iPad with an A15 or A16 chip, the processor spends less time preparing
  each texture the game loads.
- Setup with the Windows and Linux companion starts sooner: the app it downloads first is about half the
  size, now that it leaves out the Vision Pro version, which that companion can't install.
- Scrolling and animations in the start screen and its Settings are smoother: Slashplayed's own screens were
  skipping frames. Nothing changes in the game itself.

### Fixed

- After a game patch, **Play** in the Mac companion sometimes left the game's old version details
  (`.build.info`) on the device, though it had sent the new game. It now always replaces them.
- On an iPhone or iPad with an A15 or A16 chip, textures the game is done with can no longer be left in
  memory. Slashplayed could keep one for good, depending on how the game had made it.
- When you play right after Slashplayed installs a game or checks a new patch on your device, the game now
  starts with more memory free. The download used to keep up to about 200 MB of it until you closed the game.
- When the network drops while your device downloads a game's new version, the download goes on from where it
  stopped instead of starting over, and it no longer gives up after three drops.
- On a slow connection (below about 0.6 Mbit/s), your device can now finish downloading a game's new version.
  It used to stop after 10 minutes and start over.
- Updating many addons at once, or a very big one, no longer takes hundreds of MB of memory on your device.
- Starting a game while its addons are updating now stops the downloads, instead of letting them run on into
  the game. The updates left are picked up the next time you open Slashplayed, where before they could wait up
  to 3 hours.
- Checking addons you added from GitHub is faster when you have several, and no longer runs into GitHub's hourly
  limit just by looking for updates. If GitHub does refuse, Settings now says so and when to try again, instead
  of leaving updates out without a word.
- On Vision Pro, the highlights on what you look at no longer stop following a very busy screen, one with
  hundreds of buttons that keep moving or changing.
- The Windows and Linux companion no longer gives up when a download drops or a server is busy for a moment.
  It goes on where the download stopped, and tries again for a while before it shows an error.
- If the Windows and Linux companion can't download the developer disk image, your device still gets what it
  needs to renew Slashplayed's signing. **Pair Only** then finishes the setup, without another sign-in.
- The Windows and Linux companion's window uses less of the processor while it installs or waits for your
  device, which can take minutes.
- Closing Slashplayed while it updates an addon can no longer leave part of the new version mixed with the old
  one: the next time you open it, the old version is whole again, and the update is offered again. The same goes
  for an update that fails partway, as when your device is full.
- When GitHub gives no clear answer about an addon you added from it, Settings now names the addon it couldn't
  check, and Slashplayed no longer guesses which of a release's files is for your game.

## [1.15.1] - 2026-12-26

### Fixed

- Signing in to Apple works again, in the Windows and Linux companion and with **Sign In to Apple…** on your
  device. Since December 25, Apple refused every sign-in from 1.15.0 and earlier with error -20970, "Your
  account information was entered incorrectly", even when your Apple ID and password were right. You don't
  need to change your password. If you see that error now, check your Apple ID for a typo.
  ([#200](https://github.com/paulstraw/slashplayed/issues/200))
- Signing in to Apple should now rarely be turned away with error -29004, which Apple had started giving most
  sign-ins from Slashplayed. If it still happens, Slashplayed keeps trying for up to 3 minutes instead of giving
  up after six tries, and shows which try it's on.
  ([#200](https://github.com/paulstraw/slashplayed/issues/200))

## [1.15.0] - 2026-12-24

### Added

- When your Apple ID has more than one team, the Windows and Linux companion now shows which ones are free
  and which are paid. It also has **Copy Details** after a setup that worked, so you can show which team
  signed the app in a bug report. What it copies no longer includes your team's or your device's name, which
  can be your own. ([#188](https://github.com/paulstraw/slashplayed/issues/188))

### Fixed

- Signing in to Apple, in the Windows and Linux companion or with **Sign In to Apple…** on your device, no
  longer fails when Apple turns it away with error -29004. Apple does this to some sign-ins, seemingly at
  random, before it even checks your password. Slashplayed now tries again by itself, up to six times,
  without asking for your password again. If every try is turned away, it tells you so in plain words.
  ([#188](https://github.com/paulstraw/slashplayed/issues/188))
- Signing in to Apple no longer waits forever when the third-party server Slashplayed uses for the sign-in
  doesn't answer. It stops with an error after 30 seconds.
- Signing in to Apple no longer sends some version details that Apple's sign-in server was answering with an
  error (503). ([#188](https://github.com/paulstraw/slashplayed/issues/188))
- With a paid Apple Developer Program team and Slashplayed's own VPN, your device can now renew Slashplayed's
  signing by itself when only the signing profiles are about to run out. Before, that renewal always failed.
  When the signing certificate runs out first, which is more common, you still need to run the companion.

## [1.14.0] - 2026-12-23

**If you use a free Apple ID, sign in to Apple again on your device after updating**, so Slashplayed can
keep renewing its signing. Apple has stopped accepting some of the Apple sign-ins Slashplayed saved, and
when that happens the app stops opening once its signing runs out. Tap the gear on the start screen, then
**Sign In to Apple…** under Signing. If that button isn't there, tap **Forget Apple Token** first, or run
Slashplayed Companion again instead.

### Added

- Slashplayed keeps a record of each signing renewal in its folder in the Files app (`sprenew.log`), so you
  can attach it to a bug report even when the app won't open.

### Changed

- Slashplayed now renews its own signing when a game starts in the last 5 days before it runs out, not the
  last 3, so a free Apple ID gets more chances to renew before the app stops opening.
  ([#188](https://github.com/paulstraw/slashplayed/issues/188))

### Fixed

- When Apple no longer accepts the Apple sign-in Slashplayed saved on your device, Slashplayed now says so
  before the game starts, with the day it stops opening, **Sign In to Apple…**, and **Play Anyway**. Before,
  the game started and the warning only showed on the start screen afterwards, so the app could stop opening
  without you seeing it. ([#188](https://github.com/paulstraw/slashplayed/issues/188))
- **Sign In to Apple…** on the device no longer stays on "Apple's server is busy, retrying…" forever when
  Apple's sign-in server is busy more than once, or asks for a code after being busy. It goes on to the code
  or the result. ([#188](https://github.com/paulstraw/slashplayed/issues/188))
- The start screen's signing warning (such as **Sign In to Apple…** after Apple stopped taking the device's
  token) no longer disappears on the next game start while the problem is still there. It goes once a
  renewal works, you sign in to Apple, or you run the companion again.
- When Apple renews Slashplayed's signing but the app's signing certificate is no longer on your Apple team
  (another computer or sideloading tool replaced it), the start screen and Settings now say so and tell you
  to run Slashplayed Companion again. Before, Slashplayed reported the renewal as fine and then stopped
  opening with "no longer available". A renewal that doesn't push the date back is no longer reported as
  fine either. ([#188](https://github.com/paulstraw/slashplayed/issues/188))
- Pull Device Logs and Export Diagnostics now include the last signing renewal's result.

## [1.13.1] - 2026-12-21

### Fixed

- Signing in to Apple, in the Windows and Linux companion or with **Sign In to Apple…** on the device, no
  longer fails the first time Apple's sign-in server says it's unavailable (a 502, 503, or 504), which it
  has done often since mid-December. Slashplayed tries again by itself a few times and says "Apple's
  server is busy, retrying…" while it waits. That takes a minute at most, and it can give up after a few
  seconds, since sending your password again and again could lock your Apple ID. If it still can't get
  through, it says the problem is Apple's server, not your password, so wait a few minutes and try again.
  ([#188](https://github.com/paulstraw/slashplayed/issues/188))

## [1.13.0] - 2026-12-20

### Added

- With a paid Apple Developer Program team, Slashplayed has a VPN of its own and turns it on itself when a
  game starts, so you no longer need LocalDevVPN, WireGuard, or any other VPN app. The first time, the
  device asks to add Slashplayed's VPN configuration: tap **Allow**, and enter your passcode if it asks.
  It only carries connections to the device's own developer services; the rest of your traffic doesn't
  go through it. It never turns off a VPN you already have on by itself: Slashplayed asks first, and
  **Keep Mine** keeps using yours from then on. Free Apple Accounts
  can't have it (Apple doesn't allow it for Personal Teams), so they keep using WireGuard or another
  loopback VPN. ([#171](https://github.com/paulstraw/slashplayed/issues/171))
- WireGuard, free on the App Store, works as the loopback VPN. On the device's **Turn on your loopback
  VPN** screen, **Add Slashplayed to WireGuard** hands WireGuard a tunnel Slashplayed made for that
  device, and Slashplayed runs its other end itself: no server, nothing to type. Slashplayed can't turn
  WireGuard on, so turn the tunnel on in WireGuard, Settings, Control Center, or a Shortcuts **Set VPN**
  action (or use WireGuard's On-Demand Activation). It works only on Wi-Fi, and Airplane Mode doesn't get
  around cellular data with it. ([#171](https://github.com/paulstraw/slashplayed/issues/171))

### Changed

- Slashplayed no longer requires LocalDevVPN, which Apple took off the App Store. Any loopback VPN on
  the iPad, iPhone, or Vision Pro that sends 10.7.0.1 back to the device works: setup no longer stops
  without LocalDevVPN, and when it isn't installed the device asks you to turn on your VPN in its own
  app, then starts the game once it's on. If you had LocalDevVPN, redownload it from your App Store
  purchases; Slashplayed still turns it on for you. The Mac or PC needs no VPN.
  ([#171](https://github.com/paulstraw/slashplayed/issues/171))

## [1.12.3] - 2026-12-06

### Fixed

- On an iPhone, the cursor no longer jumps when you move the mouse after turning the camera: it moves on
  from where it was, as on a Mac. Turn off AssistiveTouch's Perform Touch Gestures so its circle doesn't
  show over the game; with it on, the circle is left apart from the cursor after a turn.
  ([#161](https://github.com/paulstraw/slashplayed/issues/161))

## [1.12.2] - 2026-12-06

### Fixed

- On an iPad or iPhone, the login and character screens show a keyboard button in the top right
  corner, so an authenticator code or a character's name can be typed without finding the two-finger
  menu. Tap the box, then the button. ([#158](https://github.com/paulstraw/slashplayed/issues/158))

## [1.12.1] - 2026-11-30

### Fixed

- On an iPhone whose mouse clicks don't come as touches, such as an iPhone Duo with AssistiveTouch's
  Perform Touch Gestures off, left clicks reach the game again.
  ([#121](https://github.com/paulstraw/slashplayed/issues/121))

## [1.12.0] - 2026-11-29

### Added

- The iPhone 13 Pro and 13 Pro Max and the iPhone 14 and 14 Plus can run Slashplayed's Classic games.
  Classic Era plays at 60 fps on an iPhone 13 Pro. ([#152](https://github.com/paulstraw/slashplayed/issues/152))

### Changed

- Retail and Forever are no longer offered on 6 GB devices (the iPhone 13 Pro through 15 Plus and the iPad
  (A16)): they need more memory than these give one app and close as you enter the world, at any
  setting. The Classic games run there.

### Fixed

- A right click from a mouse or trackpad reaches the game again on iPad and iPhone, so holding it to look
  around works, instead of opening Copy and Paste. The two-finger hold still opens that menu.
  ([#120](https://github.com/paulstraw/slashplayed/issues/120),
  [#121](https://github.com/paulstraw/slashplayed/issues/121))
- On the iPhone 14 Pro, 14 Pro Max, 15, and 15 Plus and the iPad (A16), the game closed as soon as it
  started: their graphics chip can't read the compressed textures the game uses. Slashplayed now unpacks
  those textures as they load. ([#152](https://github.com/paulstraw/slashplayed/issues/152))
- On Windows and Linux, the companion no longer sets Slashplayed up on an iPhone or iPad that can't run it:
  it stops at the device step and says why, as the Mac companion does, for Pair Only and
  `slashplayed-cli --pair-again` too. ([#152](https://github.com/paulstraw/slashplayed/issues/152))
- When Apple has a new Program License Agreement waiting for your developer account, the Mac companion's
  setup now says so and sends you to developer.apple.com to accept it, instead of saying Xcode's license
  isn't accepted. ([#119](https://github.com/paulstraw/slashplayed/issues/119))

## [1.11.0] - 2026-11-29

### Changed

- On Windows and Linux, the companion no longer stops when Developer Mode is off: it signs in and installs
  Slashplayed anyway, then shows one more step to turn Developer Mode on (open Slashplayed once, restart,
  and turn it on in Settings). The window finishes by itself once it's on; `slashplayed-cli` ends with the
  steps, with nothing to run again.
  ([#140](https://github.com/paulstraw/slashplayed/issues/140))
- When the team's development certificates are all taken by another app on the same Apple ID, such as
  AltStore, the companion now says so plainly, and what you can do: revoke it with the app or tool that
  made it, or use another Apple ID. It still never revokes a certificate it didn't make.

### Fixed

- From Windows and Linux, the companion's request to show the Developer Mode switch in Settings never
  reached the device, so on a device never paired with Xcode the switch could stay hidden. It now reaches
  it, and the companion says whether it worked. If the switch still doesn't show, opening Slashplayed once
  and restarting brings it up.
  ([#140](https://github.com/paulstraw/slashplayed/issues/140))
- **Pair Only**, `slashplayed-cli --pair-again`, and Slashplayed's Settings now know when Slashplayed's signing
  certificate runs out, not only its provisioning profiles, so they no longer give a date months too late.
  When it's the certificate that ends the signing, the start screen says to run the companion again
  rather than offering an Apple sign-in, which can't renew it.

## [1.10.0] - 2026-11-28

### Added

- On Windows and Linux, when Slashplayed is already on the device, **Pair Only** on the companion's
  sign-in screen gives it a new pairing record with no Apple ID, so games can start again even when
  Apple's sign-in won't take. The window also gets an **Anisette server** field, under the password, for
  trying another server when the sign-in fails there.
  ([#122](https://github.com/paulstraw/slashplayed/issues/122))

### Changed

- `slashplayed-cli --pair-again` now only makes a new pairing record for the app on the device: it no
  longer signs in to the Apple ID or re-signs the app, so it works when the sign-in doesn't. It refuses
  the sign-in's options (such as `--apple-id` or `--kit`) instead of quietly ignoring them, and both it and
  **Pair Only** say when the app's signing has run out, since pairing doesn't renew it.
  ([#122](https://github.com/paulstraw/slashplayed/issues/122))

## [1.9.0] - 2026-11-28

### Added

- The iPad (A16), the iPhone 14 Pro and 14 Pro Max, and the iPhone 15 and 15 Plus can now run
  Slashplayed. These have 6 GB of memory, so the companion warns that Retail may close in busy areas on
  them; the other games use about half of what Retail does. No 6 GB device has been played on yet, so
  the companion marks them untested: if you try one, please report how it goes, working or not, on
  GitHub with the zip from Help > Export Diagnostics….

## [1.8.0] - 2026-11-28

### Added

- A Battle.net account with more than one WoW account (WoW1, WoW2, and so on) can choose the one each game
  plays in: its **WoW Account** in the start screen's Settings (#135). It holds for every start, Plays from
  your Mac included. Left empty, the game asks, and a WoW account your Mac's Battle.net once chose no longer
  sticks to the device. This field is new and hasn't been tried yet with a Battle.net account that has several
  WoW accounts: if yours does (WoW1, WoW2, and so on), please tell us on #135 whether the game signed in to the
  one you named.

### Changed

- Every game's Region can be changed in the start screen's Settings, including games copied from your Mac.
  Its first choice, **Follow Mac** (or **Automatic** for a game your Mac doesn't have), plays in your Mac's
  region, or your device's. A region you pick stays picked through Plays from your Mac, updates, and
  installing the game again. Settings says where the region came from.

### Fixed

- A game copied from a Mac in Europe no longer goes back to the Americas after it's updated on the iPad,
  iPhone, or Vision Pro, when it was once installed there (#132). The region a device guessed from its own
  is no longer saved, so a region you picked in an earlier version follows your Mac or your device again
  until you pick it again.

### Known issues

- Signing in on the device can still fail with "You have been disconnected. (BLZ51914400)", sometimes
  after a captcha or an authenticator code, when Battle.net turns the sign-in down after accepting the
  email and password. Why it does isn't known yet
  ([#96](https://github.com/paulstraw/slashplayed/issues/96),
  [#133](https://github.com/paulstraw/slashplayed/issues/133)). Check your email for an "account
  locked" or suspicious-login message from Blizzard, and don't try again many times in a row. On a
  device set up from a Mac, Play with My Mac's Battle.net signs in; from Windows or Linux there's no
  workaround yet.
- On iOS 27, setting up from Windows or Linux can stop at "Developer Mode is off" with no Developer
  Mode switch ever appearing in Settings > Privacy & Security on the device
  ([#140](https://github.com/paulstraw/slashplayed/issues/140)). That issue has a workaround to try.
  Fixed in 1.11.0.

## [1.7.0] - 2026-11-24

### Added

- After LocalDevVPN has done its part, an iPhone or iPad that isn't online yet, such as one still in
  Airplane Mode from the "Connect to Wi-Fi" step, waits on a "Waiting for the Internet" screen and
  starts the game once it's back online, so the game no longer reaches its sign-in before cellular data
  does (BLZ51901016). **Start Anyway** skips the wait.
  ([#129](https://github.com/paulstraw/slashplayed/issues/129))

### Fixed

- Signing in to Apple works again on Windows and Linux, and on an iPhone, iPad, or Vision Pro with
  **Sign In to Apple…**. Since November 20, 2026, Apple's sign-in server has refused it with "503
  Service Temporarily Unavailable", which looked like a blocked anisette server.
  ([#122](https://github.com/paulstraw/slashplayed/issues/122),
  [#123](https://github.com/paulstraw/slashplayed/issues/123))
- On Wi-Fi, an iPhone or iPad whose developer services moved off their usual port no longer sits on
  "Connect to Wi-Fi": Slashplayed finds the port the device advertises and starts the game. The first
  time, it asks for local network access to do that.

## [1.6.1] - 2026-11-14

### Fixed

- Exit Game and Quit in a game bring back Slashplayed's start screen again, instead of leaving you on
  the Home Screen.
- On cellular data, an iPhone or iPad no longer sits on "Turn on LocalDevVPN" while LocalDevVPN is
  already on. LocalDevVPN works only on Wi-Fi, so Slashplayed now says so: join a Wi-Fi network, or
  turn on Airplane Mode until the game starts loading, then turn it off again. The game starts by
  itself either way, with no restart needed.
  ([#72](https://github.com/paulstraw/slashplayed/issues/72))

## [1.6.0] - 2026-11-14

### Added

- Copy and paste in the game's chat and other text boxes: Cmd+V on a keyboard pastes your iPad's,
  iPhone's, or Vision Pro's clipboard, and what you copy in the game lands on it. Pasting from another
  app asks first, unless Paste from Other Apps is set to Allow in Settings > Slashplayed.
- Copy and paste by touch on an iPad or iPhone: hold two fingers still on the game's text box for a
  moment and lift them, and a menu offers Copy and Paste. Pasting from another app this way doesn't ask
  first.
- An on-screen keyboard in the game on an iPad or iPhone. It comes up when a text box in the game takes
  focus, such as chat after you choose Say, and goes away when you send the line. On an iPhone the game
  zooms onto the box so you can see what you type. The same two-finger menu's Keyboard opens chat, or
  brings up the keyboard on the login and character screens. Its microphone key dictates.
- Addons for each game in Slashplayed's Settings: browse Slashplayed's addon catalog and install from
  it, add an addon from a GitHub link, and update or remove what Slashplayed installed. Addons it
  installed update themselves when Slashplayed opens, unless you turn Update Automatically off. Addons
  you added in Files are listed too, and the ones the catalog has can be updated from it.
- Quitting a game (Exit Game or Quit) brings back Slashplayed's start screen, so you can switch games or
  change addons without closing the app from the app switcher.
- Swiping on a DualSense or DualShock 4 touchpad presses F16 (up), F17 (down), F18 (left), or F19
  (right), so you can bind them in addons that take key bindings.

### Changed

- M1 iPads and the A17 Pro iPad mini are no longer marked untested: players have played on both. The
  Mac companion no longer shows its "Untested" note for them.

### Fixed

- A game copied from a Mac that plays outside the Americas now signs in to its own region on the iPad,
  iPhone, or Vision Pro. Before, the device's first copy of the game's settings always named the Americas,
  so an account that plays in Europe, Korea, or Taiwan could be told it has no active account. A game
  already copied that way moves to the Mac's region and languages the next time it starts, with nothing to
  copy again.
- What you type on a hardware keyboard, such as a password or authenticator code in the game's own
  login screen, no longer goes into the device log that Pull Device Logs fetches. The log still notes
  keys that don't type text, such as Shift, Return, and the arrows, and clicks. The first start after
  this update deletes the device logs kept from before it, which could hold what was typed then.

### Known issues

- Signing in on the device can fail with "You have been disconnected. (BLZ51914400)", sometimes after
  a captcha, when Battle.net turns the sign-in down after accepting the email and password. Why it does
  isn't known yet ([#76](https://github.com/paulstraw/slashplayed/issues/76)). Check your email for an
  "account locked" or suspicious-login message from Blizzard, and don't try again many times in a row.
  On a device set up from a Mac, Play with My Mac's Battle.net signs in; from Windows or Linux there's
  no workaround yet.

## [1.5.1] - 2026-11-12

### Fixed

- A game installed on an iPad or iPhone for Europe in English, or in a language the game doesn't have,
  no longer closes a moment after it starts. A game already installed that way plays after this
  update, without installing it again.

## [1.5.0] - 2026-11-12

### Added

- The Slashplayed Companion for Windows and Linux, experimental for now: set up Slashplayed on an iPad or
  iPhone from a Windows or Linux computer, in a window that walks you through it, from plugging in the
  device and signing in with your Apple ID and its code to the app on your device. Download it from the
  release next to the Mac companion. slashplayed-cli, in the same download, does the same from a terminal.
- An iPad or iPhone set up from Windows or Linux keeps itself signed. On a free Apple ID, Slashplayed
  renews its own signing over the internet when a game starts in the last 3 days before it runs out, so
  you don't run the tool again every week. If a game starts then and it can't, the start screen says so
  and on which day the app stops opening.
- Settings on the device shows until when Slashplayed is signed and, on a device set up from Windows or
  Linux, has Forget Apple Token, which stops it renewing its own signing.
- Sign In to Apple on the iPad, iPhone, or Vision Pro, so Slashplayed renews its own signing without a
  computer, including when it was set up with the Mac companion. It's optional, in Settings > Signing and
  under the start screen's note when renewing needs it. It's a second sign-in to your Apple ID, with its
  two-factor code, through a third-party anisette server, as sideloading tools do, so a secondary Apple ID
  on the team is safest. Your password is used once and isn't kept: only an Apple token is, in the
  device's keychain.
- On an iPad or iPhone, the game runs in Game Mode, with less background activity and lower latency
  for a Bluetooth controller and AirPods, and Settings can remap a game controller's buttons for
  Slashplayed.

### Changed

- A game patch no longer rebuilds and reinstalls Slashplayed. Play copies just the new game client to
  your iPad, iPhone, or Vision Pro, in a few seconds, and ticking or unticking a game no longer rebuilds
  it either.
- Updating and installing games on the iPad, iPhone, or Vision Pro works on every team, free Apple IDs
  included, with nothing to turn on: when a new build is out, the device offers Update and sets it up in
  seconds.
- Settings on the device says where each game came from: From your Mac, Updated on this device, or
  Installed on this device.
- The first time each game starts after this update, the device downloads that game's client once (50 to
  58 MB) as "Getting <game> ready…", since Slashplayed no longer carries the games inside the app. It
  needs the network that one time. Pressing Play in the companion first copies it from your Mac instead.
- Setup Assistant's Apple Account step says what the account is for: Slashplayed signs the app with its
  team, so your devices will run it.

### Removed

- Update Games on This Device, the signing key it sent to your device, and the Slashplayed certificate:
  they're no longer needed. The companion's Updates on Devices settings and Setup Assistant's updates
  step are gone, the key is deleted from your device the first time Slashplayed starts there, and the
  certificate's key from your Mac the first time the companion starts. On a paid team, you can revoke the
  "Slashplayed" certificate on Apple's developer site (Certificates, IDs & Profiles > Certificates).
- The Slashplayed Companion for Windows and Linux no longer sends a signing key to your iPad or iPhone:
  the device installs and updates games without one.

### Fixed

- On the Vision Pro, a game controller now plays the game: its sticks, triggers, and buttons reach the
  game, and its buttons no longer click wherever you're looking. The look highlights are off while a
  controller is connected.
- The Slashplayed Companion for Windows and Linux no longer stops with "…helper's profile grants … which
  it shouldn't" on a paid team whose Slashplayed helper has the memory capabilities turned on, as Xcode's
  setup can leave it.
- The iPad mini (A17 Pro) was refused as an iPad that can't run the game, though it has the iPhone
  15 Pro's chip and 8 GB of memory. It can now be picked and played on. It hasn't been played on yet,
  so the companion marks it untested, as it does M1 iPads: if you try one, please report how it goes,
  working or not, on GitHub with the zip from Help > Export Diagnostics….
- Copy Game Files from This Mac copies every game installed on your Mac, even one that Battle.net's record
  of the install has lost track of. That can happen when Battle.net is reset or reinstalled and then
  installs another game into the same folder. Before, the companion said those games weren't the build
  Blizzard has out now and left the device's game data as it was, and it couldn't show how much space
  they'd take.
- Setup Assistant's Install Slashplayed step no longer says a device is up to date when the next Play
  would build and install the app again, as it does after a companion update. It offers Update instead.

## [1.4.0] - 2026-11-06

### Added

- Forever (World of Warcraft: Forever) is a game you can install and play, beside the others.
- Games can be installed on the iPad or iPhone itself, with no game files from a Mac: tap
  Install on the start screen, and the device downloads the game from Blizzard and sets it up.
- Each game installed on the device has a Region in Settings (Americas, Europe, Korea, or Taiwan),
  next to its build. A game installed from your Mac shows the region it plays in there; change that one
  in Battle.net on your Mac.

### Fixed

- A game installed on the device now plays in your region, taken from the device's region in
  Settings, with the game's text and speech in your device's language when the game has it. Before, it
  always played in the Americas in US English, so players elsewhere couldn't reach their realms. The
  install screen says which region it's installing for.

- With a free Apple ID (a Personal Team), a game installed or updated on the device itself (including
  with Update Games on This Device turned on in the companion) now starts. Before, the device refused the
  game it had just signed, so it couldn't install or update games on its own.
- A game installed or updated on the device itself no longer stops with error #134 ("Invalid schema …
  for Table StartupFiles") a few minutes after it starts. This happened when the start that installed or
  updated it ended before the game opened (at the sign-in, say), or when the game's data was removed
  afterwards. The device now records which version of the game it has every time it starts one.

## [1.3.0] - 2026-11-01

### Added

- M1 iPads (the 2021 iPad Pros and the 5th-generation iPad Air) can now try Slashplayed. It hasn't
  been played on one yet, so the companion marks them untested: if you try one, please report how it
  goes, working or not, on GitHub with the zip from Help > Export Diagnostics….

## [1.2.0] - 2026-11-01

### Added

- Tap a cinematic in the game to skip it: the tap brings up the game's "skip this cinematic?"
  question, as Escape does on a keyboard. A cinematic that stays black (entering a new zone, say)
  no longer leaves an iPhone or iPad without a keyboard stuck.

### Known issues

- A cinematic in the game can stay black with no sound on a device. Tap it, then Yes, to skip it.

## [1.1.0] - 2026-11-01

### Added

- Right- and middle-click by touch on an iPhone or iPad: press with two fingers together to
  right-click, or three to middle-click, and hold them down to drag, so a two-finger drag is
  mouselook. The click is where the leftmost finger is, or the rightmost with Settings > Touch >
  Click With. A one-finger click now waits a moment (50 ms) to tell it from a chord. With
  Accessibility Zoom on, three-finger presses lag about half a second.

### Fixed

- A device that can't run the game (an iPad older than M2, an iPhone older than the 15 Pro) could
  still be picked in the device menus after setup, and Play then installed the game there and it
  crashed at once. The menus now list such a device as not supported and don't let you pick it,
  Automatic passes over it, and Play, Update Client, and Copy Game Files stop on it with the reason.
- The crash report in the device's log named the game's own frames as frames of another library, far
  past its end. Each frame is now named by the library that holds it, the game's as the client's,
  and an address in none of them is shown as it is.

## [1.0.1] - 2026-11-01

The first public release. Early and experimental: expect rough edges, and expect a game patch to
break it now and then until Slashplayed catches up. Slashplayed is unofficial and not affiliated with
Blizzard Entertainment, and it includes no Blizzard files; use it at your own risk.

### Added

- Play the Mac World of Warcraft clients (Classic Era, TBC Anniversary, MoP Classic, and
  Retail) on Apple Vision Pro, M2-or-later iPads, and iPhone 15 Pro or later. Classic Era's Hardcore
  and Season of Discovery are played by switching game mode in game. MoP Classic has
  been played on the Vision Pro and an iPhone 16 Pro, and is untested on the iPad. Retail has been
  played on an M2 iPad, where it runs hot and gets a memory warning, and on an iPhone 16 Pro. Of the
  iPhones, only the 16 Pro has been tested. On an iPhone, the game keeps clear of the Dynamic Island,
  with a black strip on that side, in either landscape orientation.
- Slashplayed Companion, a Mac app that builds the Slashplayed app, signs it with your own Apple ID,
  and installs it on your device. It needs Xcode and an Apple ID, nothing else: no game install or
  Battle.net on the Mac.
- No game install on the Mac needed. The companion downloads the game client from Blizzard's servers,
  and the game on the device fetches its data from Blizzard as you play, only what's on screen. The
  first start of a game takes a few minutes.
- Copy Game Files from This Mac, an option per device when the game is also installed on the Mac:
  the companion copies the game data over first, and later copies send only what a patch changed.
- Sign in on the device. The first time, Slashplayed asks for your Battle.net email and password and
  keeps them in the device's keychain (that device only, never synced), so the game signs in at every
  start with no Mac. Forget My Sign-In in the app's Settings signs out at once, after a confirmation.
- Play from the device alone: once installed, open Slashplayed on the device, with the Mac asleep or
  away, and pick a game on its start screen. Every launch from the home screen opens on it, even with
  one game.
- Settings on the device, from the start screen's gear: show the saved Battle.net email, sign in
  ahead of time or forget the sign-in, see and forget the signing identity, see the build each game
  runs, reset a game's settings (keybindings, macros, and addon settings are kept), set the display
  scale (Automatic, 1x, or 2x), and read the acknowledgements.
- The games' folders show in the Files app, and each game's Open in Files in the app's Settings opens
  its folder there, to edit its settings or add addons.
- An on-device helper prepares the game's code at each start, through
  [LocalDevVPN](https://apps.apple.com/app/id6755608044) (free, from the App Store). The headset
  pairs with itself on its first launch; the companion pairs an iPad or iPhone over USB.
- Update Games on This Device, off until you turn it on for a device. When Blizzard patches a game,
  the device checks that this Slashplayed can run the new build, then makes and signs the new game
  program itself with a signing key of your team, no Mac needed. A free team sends a copy of its Apple
  Development key; a paid team can use a Slashplayed certificate of its own, made in the companion's
  Settings. Forget Signing Identity in the app's Settings deletes the key from the device at once,
  after a confirmation. With the setting off, the device says to update on your Mac.
- Free Apple IDs (Personal Teams) work, every game included. Their signature lasts 7 days: the
  companion warns two days ahead and signs the app again when you rebuild or play. A paid team signs
  for a year.
- A setup assistant that checks Xcode, your Apple account and team, the device, LocalDevVPN, and the
  games for each device one step at a time, with a fix for each problem it finds.
- Play with My Mac's Battle.net, a fallback sign-in for a game installed on the Mac: the companion
  moves your Battle.net launch credentials to the device (it never reads their values) and closes the
  Mac copy of the game.
- A clear "this game version isn't supported yet" message after a game patch the release doesn't
  cover, on the Mac with a link that opens a pre-filled issue, and on the device as "This patch needs
  a Slashplayed update."
- Help > Export Diagnostics…, a zip of logs and versions to attach to bug reports, with your
  credentials left out.
- Automatic updates. The companion checks for new versions itself; turn that off in Settings, or use
  "Check for Updates…" any time.

### Known issues

- The device gets hot: the headset within minutes, the iPad and iPhone over long sessions. The game runs
  uncapped by default; capping it with its Max Foreground FPS setting helps.
- Leaving the game for more than about 30 seconds (closing its window, taking off the headset, or
  another app in front) can disconnect it and lose that session's settings and keybind changes. Exit
  or log out from the game menu first.
- The game window has once vanished after the headset was off for a few minutes. Stop the client and
  play again.
- LocalDevVPN has to be on every time the game starts. If it's off, Slashplayed opens it.
- On an iPhone, a mouse needs AssistiveTouch on to show a cursor.
- Voice chat doesn't work yet: the game says "VoiceError: 14" in chat when you enter the world
  ([#12](https://github.com/paulstraw/slashplayed/issues/12)). Slashplayed doesn't ask for the
  microphone.
- The game shows no on-screen keyboard: typing in chat, or an authenticator's code at sign-in, needs
  a hardware keyboard.
- A game patch can need a Slashplayed update before that game plays again.
- A game's intro movie doesn't play on its first launch on a device (the game's first session there
  would wait on it forever). It's in the game's Cinematics menu.

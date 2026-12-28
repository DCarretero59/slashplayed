// One install, as both programs run it: the order of the six steps (main.rs's list), and a seventh, Developer
// Mode, when it was off; pairing only (pair(),
// with no kit or Apple ID, for the app already on the device), and every question
// that's the person's to answer, asked through a Frontend (the command line's prompts, or the window's
// screens). What talks to the device and to Apple is a Backend: live.rs's, or a test's fake. So the order,
// the waits, and the questions are the same code for both programs, and testable without a device or an
// Apple ID.
//
// The password and the 2FA code go from the Frontend straight into the sign-in (account.rs) and are never
// kept here, logged, or put in an Event; an Event never carries a credential (CLAUDE.md).

use std::{
    future::Future,
    path::Path,
    pin::Pin,
    time::{Duration, SystemTime},
};

use isideload::{
    auth::apple_account::{TwoFactorCallbackParams, TwoFactorCallbackResponse},
    dev::teams::DeveloperTeam,
};
use rootcause::prelude::*;
use zeroize::Zeroizing;

use crate::profile::Signing;

/// A Frontend's answer, to come: boxed, so the trait stays usable as `&dyn Frontend`, and Send, because the
/// sign-in's 2FA callback must be.
pub type Ask<'a, T> = Pin<Box<dyn Future<Output = Result<T, Report>> + Send + 'a>>;

/// An iPhone, iPad, or anything else usbmuxd lists on USB, as lockdown names it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DeviceInfo {
    pub udid: String,
    pub name: String,
    /// lockdown's DeviceClass: iPhone, iPad, RealityDevice, …
    pub class: String,
    pub os: String,
    /// lockdown's ProductType (iPhone14,2, iPad15,7), empty when it didn't answer.
    pub model: String,
}

/// apps/client/devices.plist, compiled in: which iPhones and iPads run Slashplayed, the list the Mac
/// companion's Device.swift reads too.
#[derive(serde::Deserialize)]
struct Rules {
    #[serde(rename = "iPhone")]
    iphone: KindRules,
    #[serde(rename = "iPad")]
    ipad: KindRules,
    #[serde(rename = "sixGB")]
    six_gb: Vec<String>,
}

#[derive(serde::Deserialize)]
struct KindRules {
    from: u32,
    except: Vec<String>,
    also: Vec<String>,
}

fn rules() -> &'static Rules {
    static RULES: std::sync::OnceLock<Rules> = std::sync::OnceLock::new();
    RULES.get_or_init(|| plist::from_bytes(include_bytes!("../../client/devices.plist")).expect("devices.plist"))
}

/// Whether `model` runs Slashplayed by `kind`'s rules: its major number at least `from` and not in `except`,
/// or in `also`. True for an unknown model, or one that doesn't parse as <prefix><major>,<minor>.
fn supports(kind: &KindRules, prefix: &str, model: &str) -> bool {
    let Some(major) = model.strip_prefix(prefix).and_then(|r| r.split_once(',')).and_then(|(m, _)| m.parse::<u32>().ok())
    else {
        return true;
    };
    (major >= kind.from && !kind.except.iter().any(|m| m == model)) || kind.also.iter().any(|m| m == model)
}

/// Why `d` can't run Slashplayed, in the Mac companion's words (Device.unsupportedReason); None when it can
/// or its model isn't known.
pub fn unsupported_reason(d: &DeviceInfo) -> Option<&'static str> {
    let r = rules();
    match d.class.as_str() {
        "iPhone" if !supports(&r.iphone, "iPhone", &d.model) => {
            Some("Not supported: Slashplayed needs an iPhone 13 Pro, an iPhone 14, or later.")
        }
        "iPad" if !supports(&r.ipad, "iPad", &d.model) => Some(
            "Not supported: Slashplayed needs an iPad with an M1 chip or later, the iPad (A16), or the A17 Pro iPad mini.",
        ),
        _ => None,
    }
}

/// What a 6 GB model can't play, in the Mac companion's words (Device.blockedReason): Retail and Forever
/// (flavors.plist's memory 8), which the device's launcher doesn't offer there. None for any other model.
pub fn blocked_reason(d: &DeviceInfo) -> Option<String> {
    let noun = if d.class == "iPad" { "iPad" } else { "iPhone" };
    rules().six_gb.iter().any(|m| m == &d.model).then(|| {
        format!("Retail and Forever don't run on 6 GB devices like this {noun}: they need more memory than it gives one game.")
    })
}

/// The six steps, in order, and Developer Mode after them when it's off.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Step {
    /// The device kit, downloaded and checked.
    Kit,
    /// The device: picked, trusting this computer, and whether Developer Mode is on.
    Device,
    /// The Apple ID sign-in and the team.
    SignIn,
    /// The device, App IDs, capabilities, certificate, and profiles on the team.
    Provision,
    /// The app signed and installed.
    Install,
    /// The pairing record, the Apple token, and the developer disk image, into the app's container.
    Container,
    /// Only when Developer Mode was off: the person turns it on, with Slashplayed installed (issue #140).
    DeveloperMode,
}

/// Why the device asks for the person.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Wait {
    /// Locked, with a pairing it accepts: setup goes on once it's unlocked.
    UnlockTrusted { device: String },
    /// Locked, and not paired yet: it asks whether to trust this computer once it's unlocked.
    UnlockToTrust { device: String },
    /// Locked, at its first service: setup goes on once it's unlocked.
    Unlock { device: String },
    /// Asking whether to trust this computer.
    Trust { device: String },
    /// Developer Mode is off, with Slashplayed installed: its steps on the device (DEVELOPER_MODE_STEPS).
    DeveloperMode { device: String },
    /// The sign-in trying again: Apple's server is busy (account.rs; issue #188).
    AppleBusy,
    /// The sign-in trying again with its `n`th device identity: Apple refused the last one (account.rs).
    AppleRefusing { n: u32 },
}

impl Wait {
    /// The sentence for the person, as the command line has always said it.
    pub fn text(&self) -> String {
        match self {
            Wait::UnlockTrusted { device } => {
                format!("Unlock {device}: it trusts this computer, and setup goes on once it's unlocked.")
            }
            Wait::UnlockToTrust { device } => {
                format!("Unlock {device}: it asks whether to trust this computer once it's unlocked.")
            }
            Wait::Unlock { device } => format!("Unlock {device}: setup goes on once it's unlocked."),
            Wait::Trust { device } => format!("On {device}, tap Trust, then enter its passcode."),
            Wait::DeveloperMode { device } => {
                format!("Developer Mode is off on {device}. On it: {}", DEVELOPER_MODE_STEPS.join(" "))
            }
            Wait::AppleBusy => crate::account::BUSY.to_string(),
            Wait::AppleRefusing { n } => crate::account::refusing(*n),
        }
    }
}

/// What turns Developer Mode on, with Slashplayed installed. iOS shows the switch in Settings once a
/// developer tool asks (device::developer_mode), but that didn't work on an iPhone on iOS 27.2.1 (issue
/// #140, where the request never reached the device: device.rs); trying to open a development-signed app,
/// then restarting, does: it's how Apple documents the switch appearing, and how the reporter got it. Both
/// programs show them numbered: the window while it waits, the command line in its closing lines.
pub const DEVELOPER_MODE_STEPS: [&str; 3] = [
    "Open Slashplayed once (on a free Apple ID, trust it first in Settings > General > VPN & Device Management): iOS won't let it open yet, and says Developer Mode is required. Then restart the device.",
    "Open Settings > Privacy & Security > Developer Mode, turn it on, and restart when it asks.",
    "After that restart, unlock it, tap Turn On, and enter the passcode.",
];

/// How the run ended, for the closing words.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Done {
    pub device: String,
    /// Signed with a free Apple ID's team.
    pub free: bool,
    /// The device got the Apple token, so the app renews its own profiles.
    pub renews: bool,
    /// Only paired again (pair()): no sign-in, so nothing was signed and no token was sent.
    pub pair_only: bool,
    /// Pairing only found the app's signing lapsed: how, as the closing line says it ("its signing ended on
    /// YYYY-MM-DD", or that no profile lists its certificate).
    pub expired: Option<String>,
    /// Developer Mode is still off (the command line doesn't wait for it): the app can't open until it's on.
    pub developer_mode_off: bool,
}

impl Done {
    /// The closing lines, as the command line has always printed them.
    pub fn lines(&self) -> Vec<String> {
        let mut out = self.lines_once_on();
        if self.developer_mode_off {
            let last = out.pop();
            out.push(format!("Developer Mode is off on {}, so Slashplayed can't open there yet. To turn it on:", self.device));
            out.extend(DEVELOPER_MODE_STEPS.iter().enumerate().map(|(i, s)| format!("  {}. {s}", i + 1)));
            out.extend(last.map(|l| format!("Then {}{}", l[..1].to_lowercase(), &l[1..])));
        }
        out
    }

    /// The lines for an app that opens: the last one says to open it.
    fn lines_once_on(&self) -> Vec<String> {
        if self.pair_only {
            let mut out = vec![format!("Slashplayed on {} has a new pairing record.", self.device)];
            // Not a promise that it renews: it can't with no Apple token (an install with --server-client-info),
            // one Apple refuses, or profiles that lapsed before it could.
            out.push(match &self.expired {
                Some(day) => format!(
                    "Its signing wasn't touched, and {day}: it may not open until you set it up again with your Apple ID."
                ),
                None => "Its signing wasn't touched. It renews itself when a game starts only if it has an Apple token Apple still accepts; if it won't open, or its start screen says it can't renew, set it up again with your Apple ID.".into(),
            });
            out.push("Open Slashplayed and tap a game.".into());
            return out;
        }
        let mut out = vec![format!("Slashplayed is on {}.", self.device)];
        if self.free {
            out.push(
                "It's signed with a free Apple ID: the first time, trust it in Settings > General > VPN & Device Management."
                    .into(),
            );
            out.push(if self.renews {
                "Its signing lasts 7 days. It renews itself when a game starts in the last 5; if it can't, its start screen says so, and running this again fixes it.".into()
            } else {
                "Run this again within 7 days, or the app stops opening.".into()
            });
        }
        out.push("Open Slashplayed and tap a game to install it on the device.".into());
        out
    }
}

/// Something for the person to see. Never a credential.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    /// A step began.
    Step(Step),
    /// One line of what happened (the command line's "- " lines).
    Say(String),
    /// A name the lines and the error may hold that can be the person's own (the device's, the team's, another
    /// computer's), before the first of them does, and what Copy Details says in its place.
    Name { name: String, instead: String },
    /// The device waits for the person.
    Wait(Wait),
    /// The app's install on the device, in percent.
    Progress(u64),
    /// Finished.
    Done(Done),
}

/// The Apple ID to sign in with, and the anisette server, when the person named one (else Options').
pub struct SignIn {
    pub apple_id: String,
    pub anisette: Option<String>,
}

/// Whether the sign-in offers pairing only.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PairOnly {
    /// Slashplayed isn't on the device: nothing to pair.
    NotInstalled,
    Offered,
    /// It can't be offered, and why (Slashplayed is on the device more than once, or its apps couldn't be
    /// listed), for the person to read where it would be.
    Unavailable(String),
}

/// The person's answer at the sign-in.
pub enum Choice {
    SignIn(SignIn),
    /// Only a new pairing record and the developer disk image for the installed app: no Apple ID. Offered
    /// only when the app is on the device.
    PairOnly,
}

/// The team's certificate limit, reached with no credential store to keep this computer's key in (so it
/// can't reuse a certificate): whether to revoke the oldest one a Slashplayed tool made.
pub struct CertLimit {
    /// The team's certificates by name and end date (provision::describe).
    pub certificates: String,
    /// The one that would be revoked, by name and end date. Only asked when there is one.
    pub oldest: String,
}

/// The person's side of a run.
pub trait Frontend: Sync {
    fn report(&self, event: Event);

    fn say(&self, line: &str) {
        self.report(Event::Say(line.to_string()));
    }

    /// The device to set up, from those on USB now; None to look again in a moment (devices come and go).
    fn choose_device<'a>(&'a self, devices: &'a [DeviceInfo]) -> Ask<'a, Option<usize>>;

    /// Whether to wait for Developer Mode to be turned on, rather than stop (the person runs it again then).
    fn waits_for_developer_mode(&self) -> bool;

    /// The Apple ID, or pairing only when it's offered.
    fn sign_in(&self, pair_only: PairOnly) -> Ask<'_, Choice>;

    /// The Apple ID's password, for the sign-in only: used once and zeroed (account.rs).
    fn password<'a>(&'a self, apple_id: &'a str) -> Ask<'a, Zeroizing<String>>;

    /// What to do about Apple's two-factor step: a code, or another way to get one.
    fn two_factor(&self, params: TwoFactorCallbackParams) -> Ask<'_, TwoFactorCallbackResponse>;

    /// Which of the Apple ID's teams signs Slashplayed, when it has several and none was named.
    fn choose_team<'a>(&'a self, teams: &'a [DeveloperTeam]) -> Ask<'a, usize>;

    /// Ok to revoke, an error (saying what to do instead) not to.
    fn confirm_revoke<'a>(&'a self, limit: &'a CertLimit) -> Ask<'a, ()>;
}

/// What the person can't choose, set on the command line only.
pub struct Options<'a> {
    /// A kit to use instead of this release's (--kit).
    pub kit: Option<&'a Path>,
    /// The team (--team), when the Apple ID has several.
    pub team: Option<&'a str>,
    /// The app's bundle ID (--bundle-id); default <team>.slashplayed.
    pub bundle_id: Option<&'a str>,
    pub anisette: &'a str,
    pub server_client_info: bool,
}

/// The device and Apple, for the flow. live.rs's talks to them; tests fake them.
#[allow(async_fn_in_trait)]
pub trait Backend {
    /// 1. The device kit, downloaded (or read from `path`), checked, and unpacked: its version and where it
    /// came from.
    async fn kit(&mut self, path: Option<&Path>) -> Result<(String, String), Report>;
    /// 2. What's on USB now.
    async fn devices(&mut self) -> Result<Vec<DeviceInfo>, Report>;
    /// The device trusts this computer (waiting for its unlock and Trust).
    async fn trust(&mut self, d: &DeviceInfo, ui: &dyn Frontend) -> Result<(), Report>;
    /// Whether Developer Mode is on (waiting for its unlock); when it's off and `reveal`, asks the device to
    /// show its setting in Settings, and says how that went.
    async fn developer_mode(&mut self, d: &DeviceInfo, reveal: bool, ui: &dyn Frontend) -> Result<bool, Report>;
    /// 3. Signs in (the Frontend gives the password and the 2FA answers) and keeps the session.
    async fn sign_in(&mut self, apple_id: &str, anisette: &str, server_client_info: bool, ui: &dyn Frontend)
    -> Result<(), Report>;
    async fn teams(&mut self) -> Result<Vec<DeveloperTeam>, Report>;
    /// 4. Everything on the team; whether the team is free.
    async fn provision(
        &mut self,
        team: &DeveloperTeam,
        d: &DeviceInfo,
        bundle_id: &str,
        apple_id: &str,
        ui: &dyn Frontend,
    ) -> Result<bool, Report>;
    /// 5. The kit's app, signed for the team and installed.
    async fn sign_and_install(&mut self, d: &DeviceInfo, team: &DeveloperTeam, bundle_id: &str, free: bool, ui: &dyn Frontend)
    -> Result<(), Report>;
    /// The bundle IDs of the Slashplayed apps on the device (user apps whose executable is the launcher's).
    async fn installed(&mut self, d: &DeviceInfo) -> Result<Vec<String>, Report>;
    /// When the app's signing on the device runs out (profile::signing_expiry).
    async fn profile_expiry(&mut self, d: &DeviceInfo, bundle_id: &str) -> Result<crate::profile::Signing, Report>;
    /// 6. Opens the app's container: whether it has a pairing record.
    async fn has_pairing(&mut self, d: &DeviceInfo, bundle_id: &str) -> Result<bool, Report>;
    /// A new RemotePairing record into the container: its size.
    async fn send_pairing(&mut self, d: &DeviceInfo) -> Result<usize, Report>;
    /// The developer disk image into the container, unless it's there: whether it was copied.
    async fn send_ddi(&mut self, ui: &dyn Frontend) -> Result<bool, Report>;
    /// The Apple token into the container: false when the sign-in made none (--server-client-info).
    async fn send_token(&mut self) -> Result<bool, Report>;
}

/// A team as the person picks it and as the run says it: its name, ID, and whether it's free or paid, when
/// Apple's list says.
pub fn team_label(t: &DeveloperTeam) -> String {
    let kind = match t.is_free() {
        Some(true) => ", free",
        Some(false) => ", paid",
        None => "",
    };
    format!("{} ({}){kind}", t.name.as_deref().unwrap_or("?"), t.team_id)
}

/// Exactly one team is the one: none is an error, several are the person's to choose.
pub fn only_team(teams: &[DeveloperTeam]) -> Result<Option<usize>, Report> {
    match teams.len() {
        0 => bail!(
            "this Apple ID has no developer team. Sign in once at developer.apple.com to make its free Personal Team, then try again"
        ),
        1 => Ok(Some(0)),
        _ => Ok(None),
    }
}

/// How often a wait looks at the device again.
pub const POLL: Duration = Duration::from_secs(2);
/// How long the Developer Mode wait goes without a word from the device before it stops: its restart takes
/// a minute or two, and an error that lasts longer (usbmuxd gone, a pairing it now refuses) won't pass.
pub const DEVICE_SILENCE: Duration = Duration::from_secs(300);

/// Only the image failed: what's left to do, before why. Without it the person signs in to Apple again for nothing.
const IMAGE_MISSING: &str = "Slashplayed is installed, but the developer disk image it needs isn't on the device yet. Try again with Pair Only (slashplayed-cli --pair-again), which sends it without your Apple ID";

/// One install, start to finish. To stop it early (the window closing), drop the future: every wait in it
/// is an await.
pub async fn install(b: &mut impl Backend, ui: &dyn Frontend, opts: &Options<'_>) -> Result<Done, Report> {
    // 1. The kit, first: a bad download shouldn't cost a sign-in.
    ui.report(Event::Step(Step::Kit));
    let (version, from) = b.kit(opts.kit).await?;
    ui.say(&format!("device kit {version} from {from}"));

    // 2. The device. Developer Mode being off doesn't stop it: installing Slashplayed with it off is what
    // makes iOS show its switch (issue #140), so it's turned on at the end, with the app there.
    let (d, developer_mode) = device(b, ui).await?;

    // 3. The Apple ID and team, or pairing only: offered when the app is already there, so a sign-in Apple
    // refuses doesn't keep a device that only needs a new record from its games (issue #122). When it can't be
    // offered though the app is there (twice, or its apps can't be listed), the person is told why.
    let (pairable, offer) = match b.installed(&d).await {
        Ok(apps) if apps.is_empty() => (None, PairOnly::NotInstalled),
        Ok(apps) => match pick_app(&apps, opts.bundle_id, &d.name) {
            Ok(id) => (Some(id), PairOnly::Offered),
            Err(e) => (None, PairOnly::Unavailable(crate::secret::safe_error(&e))),
        },
        Err(e) => (None, PairOnly::Unavailable(crate::secret::safe_error(&e))),
    };
    ui.report(Event::Step(Step::SignIn));
    let SignIn { apple_id, anisette } = match ui.sign_in(offer).await? {
        Choice::SignIn(s) => s,
        Choice::PairOnly => {
            let bundle_id = pairable.ok_or_else(|| report!("Slashplayed isn't installed on {}", d.name))?;
            return pair_container(b, ui, d, developer_mode, &bundle_id).await;
        }
    };
    if apple_id.is_empty() {
        bail!("no Apple ID given");
    }
    let anisette = anisette_url(anisette.as_deref().unwrap_or(opts.anisette))?;
    ui.say(&format!("signing in, with anisette from {anisette}"));
    b.sign_in(&apple_id, &anisette, opts.server_client_info, ui).await?;
    let mut teams = b.teams().await?;
    let i = match opts.team {
        Some(id) => teams.iter().position(|t| t.team_id == id).ok_or_else(|| report!("this Apple ID has no team {id}"))?,
        None => match only_team(&teams)? {
            Some(i) => i,
            None => ui.choose_team(&teams).await?,
        },
    };
    if i >= teams.len() {
        bail!("not a number from the list");
    }
    let team = teams.remove(i);
    if let Some(name) = &team.name {
        ui.report(Event::Name { name: name.clone(), instead: "(name left out)".into() });
    }
    ui.say(&format!("team {}", team_label(&team)));
    let bundle_id = opts.bundle_id.map(str::to_string).unwrap_or_else(|| format!("{}.slashplayed", team.team_id));
    if !crate::kit::valid_bundle_id(&bundle_id) {
        bail!("{bundle_id} isn't a valid bundle ID (letters, digits, and hyphens, separated by dots)");
    }

    // 4. Provisioning.
    ui.report(Event::Step(Step::Provision));
    let free = b.provision(&team, &d, &bundle_id, &apple_id, ui).await?;

    // 5. Sign and install.
    ui.report(Event::Step(Step::Install));
    b.sign_and_install(&d, &team, &bundle_id, free, ui).await?;

    // 6. Into the container: the pairing record, the Apple token (with it the app gets its own renewed profiles
    // from Apple: apps/client/spapple.m), and the developer disk image.
    ui.report(Event::Step(Step::Container));
    if b.has_pairing(&d, &bundle_id).await? {
        ui.say("the app already has a pairing record");
    } else {
        let size = b.send_pairing(&d).await?;
        ui.say(&format!("sent {} ({size} bytes)", crate::device::PAIRING_PATH));
    }
    // Before the image, which is downloaded, from a mirror that can be down: the token is this sign-in's, and
    // ends with the run, while an image that fails now can be sent by pairing only (pair()), with no sign-in.
    let renews = b.send_token().await?;
    ui.say(if renews {
        "sent the Apple token, for the app to renew its own profiles"
    } else if opts.server_client_info {
        "no Apple token sent (--server-client-info): the app can't renew its own profiles"
    } else if !crate::account::is_device_reachable_anisette(&anisette) {
        "no Apple token sent (a local or non-HTTPS anisette server isn't reachable from the device): the app can't renew its own profiles"
    } else {
        "no Apple token sent: the app can't renew its own profiles"
    });
    let copied = b.send_ddi(ui).await.map_err(|e| e.context(IMAGE_MISSING).into_dynamic())?;
    if !copied {
        ui.say("the app already has this developer disk image");
    }

    let (device, developer_mode_off) = turn_on_developer_mode(b, ui, d, developer_mode).await?;
    let done = Done { device, free, renews, pair_only: false, expired: None, developer_mode_off };
    ui.report(Event::Done(done.clone()));
    Ok(done)
}

/// Pairing only, for the app already on the device (slashplayed-cli --pair-again): the device, then a new
/// RemotePairing record and the developer disk image into the app's container. No kit and no Apple ID:
/// neither needs the account, so a sign-in Apple refuses doesn't stop it. Its signing is left as it is.
pub async fn pair(b: &mut impl Backend, ui: &dyn Frontend, opts: &Options<'_>) -> Result<Done, Report> {
    let (d, developer_mode) = device(b, ui).await?;
    let apps = b.installed(&d).await?;
    let bundle_id = pick_app(&apps, opts.bundle_id, &d.name)?;
    pair_container(b, ui, d, developer_mode, &bundle_id).await
}

async fn pair_container(b: &mut impl Backend, ui: &dyn Frontend, d: DeviceInfo, developer_mode: bool, bundle_id: &str) -> Result<Done, Report> {
    let d = &d;
    ui.report(Event::Step(Step::Container));
    ui.say(&format!("pairing {bundle_id} again, with no sign-in"));
    // Pairing doesn't renew the signing, so a lapsed profile is said rather than left for the app to show. It
    // pairs anyway: whether the device still opens the container then is its to say.
    let expired = match b.profile_expiry(d, bundle_id).await {
        Ok(Signing::Until(t)) => {
            let day = plist::Date::from(t).to_xml_format()[..10].to_string();
            ui.say(&format!("its signing lasts until {day}"));
            (t < SystemTime::now()).then(|| format!("its signing ended on {day}"))
        }
        Ok(Signing::NoneForSigner) => {
            let why = "none of its provisioning profiles on the device lists the certificate it's signed with";
            ui.say(why);
            Some(why.to_string())
        }
        Ok(Signing::NoProfile) => {
            ui.say("found no provisioning profile for it on the device");
            None
        }
        Err(e) => {
            ui.say(&format!("couldn't check its signing: {}", crate::secret::safe_error(&e)));
            None
        }
    };
    // Opens the container; a record that's there is replaced, which is the point.
    b.has_pairing(d, bundle_id).await?;
    let size = b.send_pairing(d).await?;
    ui.say(&format!("sent {} ({size} bytes)", crate::device::PAIRING_PATH));
    if !b.send_ddi(ui).await? {
        ui.say("the app already has this developer disk image");
    }
    let (device, developer_mode_off) = turn_on_developer_mode(b, ui, d.clone(), developer_mode).await?;
    let done = Done { device, free: false, renews: false, pair_only: true, expired, developer_mode_off };
    ui.report(Event::Done(done.clone()));
    Ok(done)
}

/// Slashplayed's bundle ID among `apps`, those on `device`: --bundle-id's when that one's installed, else
/// the only one there.
fn pick_app(apps: &[String], bundle_id: Option<&str>, device: &str) -> Result<String, Report> {
    match bundle_id {
        Some(id) if apps.iter().any(|a| a == id) => Ok(id.to_string()),
        Some(id) => bail!("{id} isn't installed on {device}"),
        None => match apps {
            [one] => Ok(one.clone()),
            [] => bail!("Slashplayed isn't installed on {device}: set it up with your Apple ID first"),
            several => bail!(
                "{device} has Slashplayed installed more than once ({}), so it can't tell which to pair: pair one with slashplayed-cli --pair-again --bundle-id <one of them>",
                several.join(", ")
            ),
        },
    }
}

/// The anisette server's URL, as isideload appends its paths to it: https (http only to this computer, for a
/// server run here), a host, maybe a path, no query, fragment, or login, and no trailing slash.
fn anisette_url(text: &str) -> Result<String, Report> {
    let text = text.trim();
    let not = || report!("the anisette server {text:?} isn't a web address (https://…)");
    // Url lowercases the scheme and host, so HTTPS:// passes as https://.
    let url = reqwest::Url::parse(text).map_err(|_| not())?;
    let host = url.host_str().unwrap_or_default();
    let local = host == "localhost" || host.trim_matches(['[', ']']).parse::<std::net::IpAddr>().is_ok_and(|ip| ip.is_loopback());
    match url.scheme() {
        "https" => {}
        "http" if local => {}
        "http" => bail!("the anisette server {text:?} must use https://: over http://, what it sends could be read or changed on the way"),
        _ => return Err(not()),
    }
    if host.is_empty() || url.cannot_be_a_base() {
        return Err(not());
    }
    if url.query().is_some() || url.fragment().is_some() || !url.username().is_empty() || url.password().is_some() {
        bail!("the anisette server {text:?} should be only its address, with no ?, #, or login in it");
    }
    Ok(url.as_str().trim_end_matches('/').to_string())
}

fn device_name(d: &DeviceInfo) -> Event {
    Event::Name { name: d.name.clone(), instead: format!("the {}", d.class) }
}

/// 2. The device: picked and trusting this computer; and whether Developer Mode is on (if it's off, the device
///    is asked to show its switch, and turn_on_developer_mode waits for it at the end).
async fn device(b: &mut impl Backend, ui: &dyn Frontend) -> Result<(DeviceInfo, bool), Report> {
    ui.report(Event::Step(Step::Device));
    let d = loop {
        let devices = b.devices().await?;
        if let Some(i) = ui.choose_device(&devices).await? {
            break devices.into_iter().nth(i).ok_or_else(|| report!("no such device"))?;
        }
        tokio::time::sleep(Duration::from_secs(1)).await;
    };
    ui.report(device_name(&d));
    match d.class.as_str() {
        "iPhone" | "iPad" => {}
        "RealityDevice" | "AppleVision" => bail!(
            "{} is a Vision Pro. Setting up Slashplayed on Vision Pro still needs a Mac with the Slashplayed Companion",
            d.name
        ),
        other => bail!("{} is a {other}: Slashplayed runs on iPhone, iPad, and Vision Pro", d.name),
    }
    if let Some(reason) = unsupported_reason(&d) {
        bail!("{} ({}) can't run Slashplayed. {reason}", d.name, d.model);
    }
    if let Some(reason) = blocked_reason(&d) {
        ui.say(&format!("{} ({}): {reason} The Classic games do.", d.name, d.model));
    }
    ui.say(&format!("{} ({}, iOS {})", d.name, d.class, d.os));
    b.trust(&d, ui).await?;
    let on = b.developer_mode(&d, true, ui).await?;
    ui.say(&if on {
        format!("Developer Mode is on on {}", d.name)
    } else {
        format!("Developer Mode is off on {}: Slashplayed goes on anyway, and it's turned on at the end", d.name)
    });
    Ok((d, on))
}

/// The last step when Developer Mode was off, with everything else done: the person opens Slashplayed once,
/// restarts, and turns Developer Mode on (DEVELOPER_MODE_STEPS). The window waits through it; the command
/// line ends there, its closing lines saying what to do. The device's name (it can come back from its restarts
/// with a new one), and whether Developer Mode is still off.
async fn turn_on_developer_mode(b: &mut impl Backend, ui: &dyn Frontend, mut d: DeviceInfo, on: bool) -> Result<(String, bool), Report> {
    if on {
        return Ok((d.name, false));
    }
    ui.report(Event::Step(Step::DeveloperMode));
    if !ui.waits_for_developer_mode() {
        return Ok((d.name, true));
    }
    // Two restarts (the person's, then Developer Mode's own): the device leaves USB, comes back locked, and
    // asks to Turn On after its unlock. Errors on the way are the restarts', so the wait looks again; one
    // that outlasts any restart (DEVICE_SILENCE) stops it, with what went wrong.
    let wait = Wait::DeveloperMode { device: d.name.clone() };
    let mut heard = tokio::time::Instant::now();
    let mut last: Option<String> = None;
    loop {
        ui.report(Event::Wait(wait.clone()));
        tokio::time::sleep(POLL).await;
        let answer = match b.devices().await {
            Ok(devices) => match devices.into_iter().find(|x| x.udid == d.udid) {
                Some(back) => {
                    d = back;
                    ui.report(device_name(&d));
                    b.developer_mode(&d, false, ui).await.map(Some)
                }
                None => Ok(None),
            },
            Err(e) => Err(e),
        };
        match answer {
            Ok(Some(true)) => break,
            Ok(Some(false)) => heard = tokio::time::Instant::now(),
            Ok(None) => {}
            Err(e) => last = Some(crate::secret::safe_error(&e)),
        }
        if heard.elapsed() > DEVICE_SILENCE {
            match last {
                Some(e) => bail!("lost {} while waiting for Developer Mode: {e}", d.name),
                None => bail!(
                    "{} hasn't come back on USB since its restart: plug it in, unlock it, and turn on Developer Mode; Slashplayed is installed, so it opens once that's on",
                    d.name
                ),
            }
        }
    }
    ui.say(&format!("Developer Mode is on on {}", d.name));
    Ok((d.name, false))
}

#[cfg(test)]
pub(crate) mod fake {
    //! A device and an Apple ID made up here, for flow.rs's tests and the window's (src/gui/tests.rs).
    use std::sync::{Arc, Mutex};

    use isideload::auth::apple_account::TrustedNumber;

    use super::*;

    /// The made-up Apple ID's password. Built, not written out: a password in the source, even a fake one,
    /// is what code scanning looks for.
    pub fn password() -> String {
        ('a'..='h').collect()
    }

    pub fn team(id: &str) -> DeveloperTeam {
        DeveloperTeam { name: Some(format!("Team {id}")), team_id: id.into(), r#type: None, status: None, memberships: None }
    }

    pub fn phone(udid: &str, class: &str) -> DeviceInfo {
        DeviceInfo { udid: udid.into(), name: format!("{class} {udid}"), class: class.into(), os: "27.1".into(), model: String::new() }
    }

    /// A device and an Apple ID made up here. `lists` is what each devices() call answers, the last one
    /// repeated; `dev_mode` what each developer_mode() call answers, likewise.
    pub struct Fake {
        pub lists: Vec<Vec<DeviceInfo>>,
        pub dev_mode: Vec<Result<bool, &'static str>>,
        /// The last devices() answer: developer_mode() fails for a device not in it, as the real one does.
        pub seen: Vec<DeviceInfo>,
        pub teams: Vec<DeveloperTeam>,
        pub free: bool,
        pub has_pairing: bool,
        /// The Slashplayed apps on the device, by bundle ID.
        pub installed: Vec<String>,
        /// What the device's profiles say about its signing.
        pub expiry: crate::profile::Signing,
        pub token: bool,
        /// The disk image can't be downloaded.
        pub ddi_fails: bool,
        /// The person must answer Apple's two-factor step (a text, then the code).
        pub two_factor: bool,
        /// The team's certificate limit is hit, with no store for the key: the revoke is asked.
        pub cert_limit: bool,
        /// The team's certificates are all another tool's, this one: the run ends there.
        pub foreign_cert: Option<&'static str>,
        /// The first code is wrong: Apple asks again, with its error.
        pub wrong_code: bool,
        /// What the backend was asked, in order.
        pub calls: Arc<Mutex<Vec<String>>>,
    }

    impl Default for Fake {
        fn default() -> Self {
            Self {
                lists: vec![vec![phone("A", "iPhone")]],
                dev_mode: vec![Ok(true)],
                seen: Vec::new(),
                teams: vec![team("T1")],
                free: true,
                has_pairing: false,
                installed: Vec::new(),
                expiry: Default::default(),
                token: true,
                ddi_fails: false,
                two_factor: true,
                cert_limit: false,
                foreign_cert: None,
                wrong_code: false,
                calls: Arc::default(),
            }
        }
    }

    /// A Frontend nobody answers, for a Backend's own tests: what it was told.
    #[derive(Default)]
    pub struct Told(pub Mutex<Vec<Event>>);

    impl Frontend for Told {
        fn report(&self, event: Event) {
            self.0.lock().unwrap().push(event);
        }
        fn choose_device<'a>(&'a self, _: &'a [DeviceInfo]) -> Ask<'a, Option<usize>> {
            unimplemented!()
        }
        fn waits_for_developer_mode(&self) -> bool {
            false
        }
        fn sign_in(&self, _: PairOnly) -> Ask<'_, Choice> {
            unimplemented!()
        }
        fn password<'a>(&'a self, _: &'a str) -> Ask<'a, Zeroizing<String>> {
            unimplemented!()
        }
        fn two_factor(&self, _: TwoFactorCallbackParams) -> Ask<'_, TwoFactorCallbackResponse> {
            unimplemented!()
        }
        fn choose_team<'a>(&'a self, _: &'a [DeveloperTeam]) -> Ask<'a, usize> {
            unimplemented!()
        }
        fn confirm_revoke<'a>(&'a self, _: &'a CertLimit) -> Ask<'a, ()> {
            unimplemented!()
        }
    }

    fn next<T: Clone>(v: &mut Vec<T>) -> T {
        if v.len() > 1 { v.remove(0) } else { v[0].clone() }
    }

    impl Fake {
        fn log(&self, s: String) {
            self.calls.lock().unwrap().push(s);
        }
        pub fn calls(&self) -> Vec<String> {
            self.calls.lock().unwrap().clone()
        }
    }

    impl Backend for Fake {
        async fn kit(&mut self, _: Option<&Path>) -> Result<(String, String), Report> {
            self.log("kit".into());
            Ok(("9.9.9".into(), "a test".into()))
        }
        async fn devices(&mut self) -> Result<Vec<DeviceInfo>, Report> {
            self.seen = next(&mut self.lists);
            Ok(self.seen.clone())
        }
        async fn trust(&mut self, d: &DeviceInfo, _: &dyn Frontend) -> Result<(), Report> {
            self.log(format!("trust {}", d.udid));
            Ok(())
        }
        async fn developer_mode(&mut self, d: &DeviceInfo, reveal: bool, _: &dyn Frontend) -> Result<bool, Report> {
            self.log(format!("devmode {}{}", d.udid, if reveal { "" } else { " again" }));
            if !self.seen.iter().any(|x| x.udid == d.udid) {
                bail!("no device {} on USB", d.udid);
            }
            next(&mut self.dev_mode).map_err(|e| report!("{e}"))
        }
        /// As account::sign_in asks: the password once, then the 2FA step until it's answered with a code.
        async fn sign_in(&mut self, apple_id: &str, anisette: &str, _: bool, ui: &dyn Frontend) -> Result<(), Report> {
            self.log(format!("anisette {anisette}"));
            let password = ui.password(apple_id).await?;
            // Compared without printing it, as a real password must never be.
            if *password != fake::password() {
                bail!("Apple didn't accept the sign-in");
            }
            if !self.two_factor {
                return Ok(());
            }
            let numbers = vec![TrustedNumber {
                number_with_dial_code: "+1 (•••) •••-••12".into(),
                last_two_digits: "12".into(),
                push_mode: "sms".into(),
                id: 3,
            }];
            let (mut sms, mut last_error, mut wrong) = (false, None, self.wrong_code);
            loop {
                let params = TwoFactorCallbackParams { last_error: last_error.take(), unknown: false, sms, numbers: numbers.clone(), selected_number_id: None };
                match ui.two_factor(params).await? {
                    TwoFactorCallbackResponse::SubmitCode(c) => {
                        self.log(format!("code {c} sms={sms}"));
                        if std::mem::take(&mut wrong) {
                            last_error = Some("-21669 - Incorrect verification code".to_string());
                            continue;
                        }
                        return Ok(());
                    }
                    TwoFactorCallbackResponse::SendSms(n) => {
                        self.log(format!("sms {n}"));
                        sms = true;
                    }
                    TwoFactorCallbackResponse::Abort => bail!("aborted"),
                    _ => {}
                }
            }
        }
        async fn teams(&mut self) -> Result<Vec<DeveloperTeam>, Report> {
            Ok(self.teams.clone())
        }
        async fn provision(&mut self, t: &DeveloperTeam, _: &DeviceInfo, bundle_id: &str, _: &str, ui: &dyn Frontend) -> Result<bool, Report> {
            self.log(format!("provision {} {bundle_id}", t.team_id));
            if let Some(name) = self.foreign_cert {
                ui.report(Event::Name { name: name.into(), instead: "another tool's".into() });
                bail!("the team has all the development certificates Apple allows (\"{name}\")");
            }
            if self.cert_limit {
                let oldest = "\"Slashplayed companion\", until 2026-12-01".to_string();
                ui.confirm_revoke(&CertLimit { certificates: oldest.clone(), oldest }).await?;
                self.log("revoked".into());
            }
            Ok(self.free)
        }
        async fn sign_and_install(&mut self, _: &DeviceInfo, _: &DeveloperTeam, _: &str, free: bool, ui: &dyn Frontend) -> Result<(), Report> {
            self.log(format!("install free={free}"));
            ui.report(Event::Progress(50));
            Ok(())
        }
        async fn installed(&mut self, _: &DeviceInfo) -> Result<Vec<String>, Report> {
            Ok(self.installed.clone())
        }
        async fn profile_expiry(&mut self, _: &DeviceInfo, _: &str) -> Result<crate::profile::Signing, Report> {
            Ok(self.expiry)
        }
        async fn has_pairing(&mut self, _: &DeviceInfo, bundle_id: &str) -> Result<bool, Report> {
            self.log(format!("has pairing? {bundle_id}"));
            Ok(self.has_pairing)
        }
        async fn send_pairing(&mut self, _: &DeviceInfo) -> Result<usize, Report> {
            self.log("pairing".into());
            Ok(1234)
        }
        async fn send_ddi(&mut self, _: &dyn Frontend) -> Result<bool, Report> {
            self.log("ddi".into());
            if self.ddi_fails {
                bail!("couldn't download the developer disk image");
            }
            Ok(true)
        }
        async fn send_token(&mut self) -> Result<bool, Report> {
            self.log("token".into());
            Ok(self.token)
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::{fake::*, *};

    /// The person, scripted: picks the first device once there is one, signs in, asks for a text first.
    #[derive(Default)]
    struct Person {
        waits: bool,
        /// Answers the sign-in with pairing only, when it's offered.
        pair_only: bool,
        /// The anisette server typed at the sign-in.
        anisette: Option<&'static str>,
        /// What the sign-in said of pairing only.
        offered: Mutex<Option<PairOnly>>,
        team: usize,
        revoke: bool,
        events: Mutex<Vec<Event>>,
        asked: Mutex<Vec<String>>,
    }

    impl Person {
        fn asked(&self, s: &str) {
            self.asked.lock().unwrap().push(s.into());
        }
        fn events(&self) -> Vec<Event> {
            self.events.lock().unwrap().clone()
        }
    }

    impl Frontend for Person {
        fn report(&self, event: Event) {
            self.events.lock().unwrap().push(event);
        }
        fn choose_device<'a>(&'a self, devices: &'a [DeviceInfo]) -> Ask<'a, Option<usize>> {
            Box::pin(async move { Ok((!devices.is_empty()).then_some(0)) })
        }
        fn waits_for_developer_mode(&self) -> bool {
            self.waits
        }
        fn sign_in(&self, pair_only: PairOnly) -> Ask<'_, Choice> {
            let offered = pair_only == PairOnly::Offered;
            *self.offered.lock().unwrap() = Some(pair_only);
            Box::pin(async move {
                Ok(if self.pair_only && offered {
                    Choice::PairOnly
                } else {
                    Choice::SignIn(SignIn { apple_id: "x@example.com".into(), anisette: self.anisette.map(str::to_string) })
                })
            })
        }
        fn password<'a>(&'a self, _: &'a str) -> Ask<'a, Zeroizing<String>> {
            self.asked("password");
            Box::pin(async move { Ok(Zeroizing::new(password())) })
        }
        fn two_factor(&self, p: TwoFactorCallbackParams) -> Ask<'_, TwoFactorCallbackResponse> {
            self.asked("code");
            Box::pin(async move {
                Ok(if p.sms { TwoFactorCallbackResponse::SubmitCode("123456".into()) } else { TwoFactorCallbackResponse::SendSms(p.numbers[0].id) })
            })
        }
        fn choose_team<'a>(&'a self, _: &'a [DeveloperTeam]) -> Ask<'a, usize> {
            self.asked("team");
            Box::pin(async move { Ok(self.team) })
        }
        fn confirm_revoke<'a>(&'a self, _: &'a CertLimit) -> Ask<'a, ()> {
            self.asked("revoke");
            Box::pin(async move { if self.revoke { Ok(()) } else { bail!("not revoked") } })
        }
    }

    fn opts() -> Options<'static> {
        Options { kit: None, team: None, bundle_id: None, anisette: "https://anisette.example", server_client_info: false }
    }

    /// Free or paid in the team list, by Apple's answer to listTeams; nothing when it doesn't say.
    #[test]
    fn team_label_says_free_or_paid() {
        let program = |name: &str| {
            let membership = plist::Dictionary::from_iter([("name".to_string(), plist::Value::from(name))]);
            Some(plist::Value::Array(vec![membership.into()]))
        };
        for (kind, memberships, label) in [
            ("Individual", program("Xcode Free Provisioning Program"), "Team T1 (T1), free"),
            ("Individual", program("Apple Developer Program"), "Team T1 (T1), paid"),
            ("Company/Organization", None, "Team T1 (T1), paid"),
            ("Individual", None, "Team T1 (T1)"),
            ("Individual", Some("odd".into()), "Team T1 (T1)"),
        ] {
            assert_eq!(team_label(&DeveloperTeam { r#type: Some(kind.into()), memberships, ..team("T1") }), label);
        }
    }

    #[tokio::test(start_paused = true)]
    async fn one_run_in_order() {
        let mut b = Fake::default();
        let ui = Person::default();
        let done = install(&mut b, &ui, &opts()).await.unwrap();
        assert_eq!(done, Done { device: "iPhone A".into(), free: true, renews: true, pair_only: false, expired: None, developer_mode_off: false });
        assert_eq!(
            b.calls(),
            [
                "kit", "trust A", "devmode A", "anisette https://anisette.example", "sms 3", "code 123456 sms=true",
                "provision T1 T1.slashplayed", "install free=true", "has pairing? T1.slashplayed", "pairing", "token", "ddi",
            ]
        );
        // One team: never asked. The password once, the code twice (the text, then the code).
        assert_eq!(*ui.asked.lock().unwrap(), ["password", "code", "code"]);
        let steps: Vec<Step> = ui.events().into_iter().filter_map(|e| if let Event::Step(s) = e { Some(s) } else { None }).collect();
        assert_eq!(steps, [Step::Kit, Step::Device, Step::SignIn, Step::Provision, Step::Install, Step::Container]);
        assert!(ui.events().contains(&Event::Progress(50)));
        assert_eq!(ui.events().last(), Some(&Event::Done(done)));
    }

    #[tokio::test(start_paused = true)]
    async fn several_teams_are_the_persons_to_choose() {
        let mut b = Fake { teams: vec![team("T1"), team("T2")], ..Default::default() };
        let ui = Person { team: 1, ..Default::default() };
        install(&mut b, &ui, &opts()).await.unwrap();
        assert!(ui.asked.lock().unwrap().contains(&"team".to_string()));
        assert!(b.calls().contains(&"provision T2 T2.slashplayed".to_string()), "{:?}", b.calls());

        // Named on the command line: not asked, and a team it doesn't have is an error.
        let mut b = Fake { teams: vec![team("T1"), team("T2")], ..Default::default() };
        let ui = Person::default();
        install(&mut b, &ui, &Options { team: Some("T2"), ..opts() }).await.unwrap();
        assert!(!ui.asked.lock().unwrap().contains(&"team".to_string()));
        let mut b = Fake { teams: vec![team("T1")], ..Default::default() };
        assert!(install(&mut b, &Person::default(), &Options { team: Some("T9"), ..opts() }).await.is_err());

        let mut b = Fake { teams: vec![], ..Default::default() };
        let e = install(&mut b, &Person::default(), &opts()).await.unwrap_err();
        assert!(e.to_string().contains("no developer team"), "{e}");
    }

    #[tokio::test(start_paused = true)]
    async fn the_device_list_is_looked_at_until_one_is_there() {
        let mut b = Fake { lists: vec![vec![], vec![], vec![phone("B", "iPad")]], ..Default::default() };
        let ui = Person::default();
        assert_eq!(install(&mut b, &ui, &opts()).await.unwrap().device, "iPad B");
    }

    #[tokio::test(start_paused = true)]
    async fn vision_pro_stays_mac_only() {
        let mut b = Fake { lists: vec![vec![phone("V", "RealityDevice")]], ..Default::default() };
        let e = install(&mut b, &Person::default(), &opts()).await.unwrap_err();
        assert!(e.to_string().contains("still needs a Mac"), "{e}");
        assert_eq!(b.calls(), ["kit"], "nothing is asked of a Vision Pro");
    }

    /// A model that can't run Slashplayed (a 4 GB iPhone 13, an A12X iPad Pro) is refused before anything is
    /// asked of it, by both the install and --pair-again; a 6 GB one goes on (the Classic games run there),
    /// and an unknown or unparsed model is allowed.
    #[tokio::test(start_paused = true)]
    async fn unsupported_models_are_refused() {
        let on = |udid: &str, class: &str, model: &str| DeviceInfo { model: model.into(), ..phone(udid, class) };
        for d in [on("A", "iPhone", "iPhone14,5"), on("A", "iPad", "iPad8,1"), on("A", "iPad", "iPad14,1")] {
            let mut b = Fake { lists: vec![vec![d.clone()]], ..Default::default() };
            let e = install(&mut b, &Person::default(), &opts()).await.unwrap_err().to_string();
            assert!(e.contains("Not supported: Slashplayed needs an"), "{e}");
            assert_eq!(b.calls(), ["kit"], "{}: nothing is asked of it", d.model);
            let mut b = Fake { lists: vec![vec![d.clone()]], installed: vec!["T1.slashplayed".into()], ..Default::default() };
            assert!(pair(&mut b, &Person::default(), &opts()).await.is_err(), "{}: paired anyway", d.model);
            assert!(b.calls().is_empty(), "{:?}", b.calls());
        }
        for d in [on("A", "iPhone", "iPhone14,2"), on("A", "iPhone", "iPhone15,2"), on("A", "iPad", "iPad13,4"), on("A", "iPhone", ""),
                  on("A", "iPhone", "iPhone99,1")] {
            assert_eq!(unsupported_reason(&d), None, "{}", d.model);
        }
        assert!(blocked_reason(&on("A", "iPhone", "iPhone14,2")).unwrap().starts_with("Retail and Forever don't run on 6 GB devices like this iPhone"));
        assert!(blocked_reason(&on("A", "iPad", "iPad15,7")).unwrap().contains("this iPad"));
        assert_eq!(blocked_reason(&on("A", "iPhone", "iPhone16,1")), None);
    }

    /// Developer Mode off doesn't stop the install: everything is done first, since an installed development
    /// app is what makes iOS show the switch (issue #140), and only then is it waited for (the window) or
    /// left to the person with the steps (the command line).
    #[tokio::test(start_paused = true)]
    async fn developer_mode_is_turned_on_after_the_install() {
        // Off; then the device is gone (restarting), back but not answering yet, back with it still off
        // (before Turn On), then on. It comes back with a new name, which the end must use.
        let renamed = DeviceInfo { name: "Alex's iPhone".into(), ..phone("A", "iPhone") };
        let mut b = Fake {
            lists: vec![vec![phone("A", "iPhone")], vec![], vec![renamed.clone()]],
            dev_mode: vec![Ok(false), Err("locked"), Ok(false), Ok(true)],
            ..Default::default()
        };
        let ui = Person { waits: true, ..Default::default() };
        let done = install(&mut b, &ui, &opts()).await.unwrap();
        assert_eq!(done.device, "Alex's iPhone");
        assert!(!done.developer_mode_off);
        // Asked once with the reveal, then (never while it was off USB) three times without.
        assert_eq!(
            b.calls(),
            [
                "kit", "trust A", "devmode A", "anisette https://anisette.example", "sms 3", "code 123456 sms=true",
                "provision T1 T1.slashplayed", "install free=true", "has pairing? T1.slashplayed", "pairing", "token", "ddi",
                "devmode A again", "devmode A again", "devmode A again",
            ]
        );
        let events = ui.events();
        let waits = events.iter().filter(|e| matches!(e, Event::Wait(Wait::DeveloperMode { .. }))).count();
        assert_eq!(waits, 4, "{events:?}");
        let steps: Vec<Step> = events.iter().filter_map(|e| if let Event::Step(s) = e { Some(*s) } else { None }).collect();
        assert_eq!(steps.last(), Some(&Step::DeveloperMode));

        // The command line doesn't wait: the app is installed and its container filled all the same, and the
        // closing lines say what to do on the device, with nothing left to run.
        let mut b = Fake { dev_mode: vec![Ok(false)], ..Default::default() };
        let done = install(&mut b, &Person::default(), &opts()).await.unwrap();
        assert!(done.developer_mode_off);
        assert_eq!(b.calls().last().map(String::as_str), Some("ddi"), "{:?}", b.calls());
        assert_eq!(b.calls().iter().filter(|c| c.starts_with("devmode")).count(), 1, "{:?}", b.calls());
        let lines = done.lines().join("\n");
        assert!(lines.contains("Developer Mode is off on iPhone A") && lines.contains("Open Slashplayed once"), "{lines}");
        assert!(lines.ends_with("Then open Slashplayed and tap a game to install it on the device."), "{lines}");

        // Developer Mode on: no seventh step, and nothing said of it at the end.
        let ui = Person::default();
        let done = install(&mut Fake::default(), &ui, &opts()).await.unwrap();
        assert!(!ui.events().contains(&Event::Step(Step::DeveloperMode)));
        assert!(!done.lines().join(" ").contains("Developer Mode"));
    }

    #[tokio::test(start_paused = true)]
    async fn an_error_that_outlasts_the_restart_stops_the_wait() {
        let mut b = Fake { dev_mode: vec![Ok(false), Err("the device refused the pairing")], ..Default::default() };
        let start = tokio::time::Instant::now();
        // Bounded, so a wait that never stops fails the test rather than hang it.
        let (ui, o) = (Person { waits: true, ..Default::default() }, opts());
        let run = install(&mut b, &ui, &o);
        let e = tokio::time::timeout(DEVICE_SILENCE * 2, run).await.expect("the wait never stopped").unwrap_err();
        assert!(e.to_string().contains("the device refused the pairing"), "{e}");
        assert!(start.elapsed() >= DEVICE_SILENCE, "it gave up before a restart could have finished");

        // Gone from USB and never back: stops too, saying so.
        let mut b = Fake { lists: vec![vec![phone("A", "iPhone")], vec![]], dev_mode: vec![Ok(false)], ..Default::default() };
        let e = install(&mut b, &Person { waits: true, ..Default::default() }, &opts()).await.unwrap_err();
        assert!(e.to_string().contains("hasn't come back on USB"), "{e}");
    }

    #[tokio::test(start_paused = true)]
    async fn an_install_keeps_the_pairing_record() {
        let mut b = Fake { has_pairing: true, ..Default::default() };
        install(&mut b, &Person::default(), &opts()).await.unwrap();
        assert!(!b.calls().contains(&"pairing".to_string()), "{:?}", b.calls());
    }

    /// A disk image that can't be downloaded doesn't cost the sign-in's token: it's on the device by then, and
    /// pairing only brings the image, with no Apple ID.
    #[tokio::test(start_paused = true)]
    async fn a_failed_image_keeps_the_token() {
        let mut b = Fake { ddi_fails: true, ..Default::default() };
        let e = crate::secret::safe_error(&install(&mut b, &Person::default(), &opts()).await.unwrap_err());
        assert_eq!(e, format!("{IMAGE_MISSING}: couldn't download the developer disk image"));
        assert!(b.calls().ends_with(&["token".to_string(), "ddi".to_string()]), "{:?}", b.calls());
    }

    /// slashplayed-cli --pair-again: the device, then a new record (even over one that's there) and the image
    /// for the installed app. No kit, and nothing of the Apple ID: not asked for, not signed in, no token.
    #[tokio::test(start_paused = true)]
    async fn pairing_needs_no_apple_id() {
        let mut b = Fake { installed: vec!["T1.slashplayed".into()], has_pairing: true, ..Default::default() };
        let ui = Person::default();
        let done = pair(&mut b, &ui, &opts()).await.unwrap();
        assert_eq!(b.calls(), ["trust A", "devmode A", "has pairing? T1.slashplayed", "pairing", "ddi"]);
        assert!(ui.asked.lock().unwrap().is_empty(), "{:?}", ui.asked.lock().unwrap());
        assert_eq!(*ui.offered.lock().unwrap(), None, "no sign-in question");
        assert_eq!(done, Done { device: "iPhone A".into(), free: false, renews: false, pair_only: true, expired: None, developer_mode_off: false });
        assert!(done.lines()[0].contains("new pairing record"));
    }

    /// Which app it pairs: --bundle-id's when that one's there, else the only one; never a guess.
    #[tokio::test(start_paused = true)]
    async fn pairing_finds_the_installed_app() {
        let err = async |installed: &[&str], bundle_id: Option<&'static str>| {
            let mut b = Fake { installed: installed.iter().map(|s| s.to_string()).collect(), ..Default::default() };
            let e = pair(&mut b, &Person::default(), &Options { bundle_id, ..opts() }).await.unwrap_err().to_string();
            assert!(!b.calls().contains(&"pairing".to_string()), "{e}: paired anyway");
            e
        };
        assert!(err(&[], None).await.contains("isn't installed"));
        assert!(err(&["T1.slashplayed", "T2.slashplayed"], None).await.contains("--bundle-id"));
        assert!(err(&["T1.slashplayed"], Some("T2.slashplayed")).await.contains("T2.slashplayed isn't installed"));

        let mut b = Fake { installed: vec!["T1.slashplayed".into(), "T2.slashplayed".into()], ..Default::default() };
        pair(&mut b, &Person::default(), &Options { bundle_id: Some("T2.slashplayed"), ..opts() }).await.unwrap();
        assert!(b.calls().contains(&"has pairing? T2.slashplayed".to_string()), "{:?}", b.calls());
    }

    /// The window's Pair Only: offered at the sign-in only when the app is there, and then nothing of the
    /// Apple ID is asked or done.
    #[tokio::test(start_paused = true)]
    async fn pair_only_is_offered_when_the_app_is_there() {
        let ui = Person { pair_only: true, ..Default::default() };
        install(&mut Fake::default(), &ui, &opts()).await.unwrap();
        assert_eq!(*ui.offered.lock().unwrap(), Some(PairOnly::NotInstalled));

        // There twice: not offered, and the person is told why and what to run instead.
        let mut b = Fake { installed: vec!["T1.slashplayed".into(), "T2.slashplayed".into()], ..Default::default() };
        let ui = Person { pair_only: true, ..Default::default() };
        install(&mut b, &ui, &opts()).await.unwrap();
        let Some(PairOnly::Unavailable(why)) = ui.offered.lock().unwrap().clone() else { panic!("offered") };
        assert!(why.contains("more than once") && why.contains("--pair-again --bundle-id"), "{why}");

        let mut b = Fake { installed: vec!["T1.slashplayed".into()], ..Default::default() };
        let ui = Person { pair_only: true, ..Default::default() };
        let done = install(&mut b, &ui, &opts()).await.unwrap();
        assert_eq!(*ui.offered.lock().unwrap(), Some(PairOnly::Offered));
        assert!(done.pair_only);
        assert_eq!(b.calls(), ["kit", "trust A", "devmode A", "has pairing? T1.slashplayed", "pairing", "ddi"]);
        assert!(ui.asked.lock().unwrap().is_empty());
    }

    /// The anisette server typed at the sign-in wins over the default, tidied as isideload needs it; one that
    /// isn't a web address stops before the sign-in.
    #[tokio::test(start_paused = true)]
    async fn the_anisette_server_can_be_named() {
        let mut b = Fake::default();
        install(&mut b, &Person { anisette: Some(" https://ani.example.org/ "), ..Default::default() }, &opts()).await.unwrap();
        assert!(b.calls().contains(&"anisette https://ani.example.org".to_string()), "{:?}", b.calls());
        for bad in ["ani.example.org", "https://", "ftp://ani.example.org", "", "https://ani example.org", "mailto:a@example.org"] {
            let mut b = Fake::default();
            let ui = Person { anisette: Some(bad), ..Default::default() };
            let e = install(&mut b, &ui, &opts()).await.unwrap_err();
            assert!(e.to_string().contains("isn't a web address"), "{bad:?}: {e}");
            assert!(ui.asked.lock().unwrap().is_empty(), "{bad:?}: the password was asked for");
        }
    }

    /// What reaches isideload: https in any case, a path kept, http only to this computer; a query, a fragment,
    /// or a login refused, since isideload appends its own paths to it.
    #[test]
    fn anisette_urls() {
        for (typed, used) in [
            ("HTTPS://Ani.Example.org/", "https://ani.example.org"),
            ("https://ani.example.org/v3//", "https://ani.example.org/v3"),
            ("https://ani.example.org:8443", "https://ani.example.org:8443"),
            ("http://localhost:6969/", "http://localhost:6969"),
            ("http://127.0.0.1:6969", "http://127.0.0.1:6969"),
            ("http://[::1]:6969", "http://[::1]:6969"),
        ] {
            assert_eq!(anisette_url(typed).unwrap(), used, "{typed}");
        }
        for (typed, says) in [
            ("http://ani.example.org", "must use https://"),
            ("http://localhost.example.org", "must use https://"),
            ("https://ani.example.org/?v=3", "no ?, #, or login"),
            ("https://ani.example.org/#x", "no ?, #, or login"),
            ("https://me:pw@ani.example.org", "no ?, #, or login"),
            ("https://ani..example..org:99999", "isn't a web address"),
        ] {
            let e = anisette_url(typed).unwrap_err().to_string();
            assert!(e.contains(says), "{typed}: {e}");
        }
    }

    /// Pairing doesn't promise the app renews itself, and says when its profile has lapsed (pairing anyway).
    #[tokio::test(start_paused = true)]
    async fn pairing_says_a_lapsed_profile() {
        let day = Duration::from_secs(86_400);
        let mut b = Fake { installed: vec!["T1.slashplayed".into()], expiry: Signing::Until(SystemTime::now() + 30 * day), ..Default::default() };
        let done = pair(&mut b, &Person::default(), &opts()).await.unwrap();
        assert_eq!(done.expired, None);
        assert!(done.lines()[1].contains("only if"), "{:?}", done.lines());

        let mut b = Fake {
            installed: vec!["T1.slashplayed".into()],
            expiry: Signing::Until(SystemTime::UNIX_EPOCH + Duration::from_secs(1_700_000_000)),
            ..Default::default()
        };
        let done = pair(&mut b, &Person::default(), &opts()).await.unwrap();
        assert!(b.calls().contains(&"pairing".to_string()), "{:?}", b.calls());
        assert!(done.lines()[1].contains("its signing ended on 2023-11-14"), "{:?}", done.lines());

        // Profiles for the app, but none for the certificate it's signed with: lapsed too, with no day to give.
        let mut b = Fake { installed: vec!["T1.slashplayed".into()], expiry: Signing::NoneForSigner, ..Default::default() };
        let done = pair(&mut b, &Person::default(), &opts()).await.unwrap();
        assert!(b.calls().contains(&"pairing".to_string()), "{:?}", b.calls());
        assert!(done.lines()[1].contains("lists the certificate it's signed with"), "{:?}", done.lines());
    }

    #[test]
    fn closing_words() {
        let paid = Done { device: "iPad".into(), free: false, renews: true, pair_only: false, expired: None, developer_mode_off: false }.lines();
        assert_eq!(paid, ["Slashplayed is on iPad.", "Open Slashplayed and tap a game to install it on the device."]);
        let free = Done { device: "iPad".into(), free: true, renews: false, pair_only: false, expired: None, developer_mode_off: false }.lines();
        assert!(free[1].contains("VPN & Device Management"));
        assert!(free[2].contains("within 7 days"));
    }

    #[tokio::test(start_paused = true)]
    async fn loopback_anisette_skips_device_token_with_clear_message() {
        let mut b = Fake { token: false, ..Default::default() };
        let ui = Person { anisette: Some("http://127.0.0.1:6969"), ..Default::default() };
        let done = install(&mut b, &ui, &opts()).await.unwrap();
        assert!(!done.renews);
        let said: Vec<String> = ui
            .events()
            .into_iter()
            .filter_map(|e| if let Event::Say(s) = e { Some(s) } else { None })
            .collect();
        assert!(
            said.iter().any(|s| s.contains("local or non-HTTPS anisette server")),
            "expected loopback explanation in {said:?}"
        );
    }
}

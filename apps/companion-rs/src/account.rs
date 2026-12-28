// The Apple ID sign-in (GSA over SRP, 2FA, anisette from a remote-v3 server) and the developer session it
// gives, through isideload. Owner decisions (2026-11-01): the password is typed by the person, used once for
// the login, and held only in memory; nothing about it is logged, not even its length; the whole login lives
// in this process and is gone when it exits. So a run asks for the password (and usually a 2FA code) every
// time: the session it mints is used within minutes, well inside the hour a fresh login's token can mint for
// (research/isideload/README.md, "Token lifetime").
//
// No tracing subscriber is installed anywhere in this tool, so nothing isideload logs reaches any output; and
// DEBUG_SENSITIVE, which makes it put whole plists and the full email into errors, is cleared before the
// runtime starts (lib.rs, init).

use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};

use isideload::{
    anisette::{
        AnisetteClientInfo, AnisetteProvider,
        remote_v3::{ANISETTE_STATE_KEY, RemoteV3AnisetteProvider},
    },
    auth::{
        apple_account::{AppToken, AppleAccount},
        grandslam::{Busy, ENVIRONMENT_MISMATCH, UNKNOWN_ACCOUNT, grandslam_code, unavailable_status},
    },
    dev::developer_session::DeveloperSession,
    util::storage::SideloadingStorage,
};
use rootcause::prelude::*;
use tokio::sync::mpsc;
use zeroize::Zeroizing;

use crate::flow::{Event, Frontend, Wait};

/// iloader 2.4.1's default: a server backed by Apple's Mac ADI. The Android-ADI servers (ani.sidestore.io,
/// ani.stikstore.app, ani.jkcoxson.com) have been refused with GSA -80045 since about 2026-10-12
/// (research/isideload/README.md, "Anisette"). --anisette names another, such as one you run yourself.
pub const DEFAULT_ANISETTE: &str = "https://mac-ani.jkcoxson.com";

/// Shown (Wait::AppleBusy) from the first time in a sign-in that isideload waits out a busy GrandSlam (issue
/// #188: it answers 502/503/504 now and then; isideload resends what's safe to and starts the rest over, for up
/// to a minute), until the run's next line, as nothing else is said while the sign-in runs.
pub const BUSY: &str = "Apple's server isn't taking the sign-in yet, retrying…";

/// Shown (Wait::AppleRefusing) each time isideload makes a new device identity, its `n`th, because Apple refused
/// the last one (REFUSED). Rare while Apple takes the serial number they're provisioned with, and about a dozen
/// over seconds or minutes once it doesn't, so it counts them.
pub fn refusing(n: u32) -> String {
    format!(
        "Try {n}: Apple turned the sign-in away before it checked the password. Trying again, which can take a few minutes…"
    )
}

/// What a sign-in says first when Apple refused every anisette identity it tried (-29004; isideload's
/// LOGIN_IDENTITIES), with no final period, as `unavailable`'s.
pub const REFUSED: &str = "Apple refused this sign-in every time (error -29004). It does this to some sign-ins from tools like this one, before it checks the password: it isn't your password or your account. Try again. If it keeps happening, look for a newer version of Slashplayed Companion";

/// What a sign-in says first on Apple's -20970, whose own words blame the "account information": it comes before
/// Apple looks at the password (issue #200).
pub const UNKNOWN: &str = "Apple didn't recognize this Apple ID (error -20970). Check it for a typo. If it's right, your password isn't the problem, so don't change it: look for a newer version of Slashplayed Companion";

/// Runs one step of the sign-in, showing each new try, and BUSY when it first waits for GrandSlam, if it hasn't
/// been shown yet.
async fn saying_busy<T>(
    ui: &dyn Frontend,
    busy: &mut mpsc::UnboundedReceiver<Busy>,
    said: &mut bool,
    step: impl Future<Output = T>,
) -> T {
    tokio::pin!(step);
    loop {
        tokio::select! {
            out = &mut step => return out,
            Some(why) = busy.recv() => match why {
                Busy::NewIdentity(n) => ui.report(Event::Wait(Wait::AppleRefusing { n })),
                Busy::Unavailable if !std::mem::replace(said, true) => ui.report(Event::Wait(Wait::AppleBusy)),
                Busy::Unavailable => {}
            },
        }
    }
}

/// What a sign-in that ran out of retries on GrandSlam's 502/503/504 says first, with no final period, since
/// the failure's causes follow it after a colon. Not "busy" for certain: the November identity block came as
/// a 503 too. But never a refused password, which GrandSlam sends as a 200.
pub fn unavailable(status: u16) -> String {
    format!(
        "Apple's sign-in server answered {status} (unavailable). This is usually on Apple's side; try again in a few minutes. Your password wasn't refused"
    )
}

/// isideload's storage, in memory only: the anisette provisioning state lives as long as the run.
#[derive(Clone, Default)]
struct MemoryStorage(Arc<Mutex<HashMap<String, String>>>);

impl SideloadingStorage for MemoryStorage {
    fn store(&self, key: &str, value: &str) -> Result<(), Report> {
        self.0.lock().unwrap_or_else(|p| p.into_inner()).insert(key.into(), value.into());
        Ok(())
    }
    fn retrieve(&self, key: &str) -> Result<Option<String>, Report> {
        Ok(self.0.lock().unwrap_or_else(|p| p.into_inner()).get(key).cloned())
    }
    fn delete(&self, key: &str) -> Result<(), Report> {
        self.0.lock().unwrap_or_else(|p| p.into_inner()).remove(key);
        Ok(())
    }
}

/// What the device keeps of this sign-in, as the launcher's spapple.m stores it and spapple's Token reads it
/// (apps/client/spapple/src/lib.rs): the xcode.auth app token, the adsid it goes with, and the anisette
/// server, machine identity, and client identity it was made on. Pushed as Library/spappletoken.json, so the device can get its
/// own renewed profiles from Apple with no computer. A credential: never logged, not even its size.
pub fn device_token(
    token: &AppToken,
    adsid: &str,
    anisette_url: &str,
    anisette_state: &str,
    identity: &AnisetteClientInfo,
) -> Result<Zeroizing<Vec<u8>>, Report> {
    Ok(Zeroizing::new(serde_json::to_vec(&serde_json::json!({
        "token": token.token, "expiry": token.expiry, "duration": token.duration, "adsid": adsid,
        "anisette_url": anisette_url, "anisette_state": anisette_state,
        "client_identity": { "client_info": identity.client_info, "user_agent": identity.user_agent },
    }))?))
}

/// Validates and canonicalizes `anisette_url` for on-device profile renewals using `reqwest::Url::parse`:
/// `https://` only, no userinfo, query, fragment, or IPv6 zone ID, and never localhost, loopback, or
/// `0.0.0.0/8` / `::`. Returns the normalized lowercase URL (without trailing slash) for storage.
pub fn canonical_device_anisette_url(anisette_url: &str) -> Option<String> {
    let url = reqwest::Url::parse(anisette_url.trim()).ok()?;
    if url.scheme() != "https"
        || url.cannot_be_a_base()
        || url.query().is_some()
        || url.fragment().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    let raw_host = url.host_str()?;
    let host_lower = raw_host.to_ascii_lowercase();
    let host = host_lower.trim_end_matches('.');
    if host.is_empty() || host.contains('%') || host == "localhost" || host.ends_with(".localhost") {
        return None;
    }
    if let Ok(ip) = host.trim_matches(['[', ']']).parse::<std::net::IpAddr>() {
        let canonical = ip.to_canonical();
        let is_zero_net = matches!(canonical, std::net::IpAddr::V4(v4) if v4.octets()[0] == 0);
        if canonical.is_loopback() || canonical.is_unspecified() || is_zero_net {
            return None;
        }
    }
    Some(url.as_str().trim_end_matches('/').to_string())
}

/// Whether `anisette_url` can be pushed to the device for on-device profile renewals.
pub fn is_device_reachable_anisette(anisette_url: &str) -> bool {
    canonical_device_anisette_url(anisette_url).is_some()
}

/// A failed login, saying first whose doing it was.
fn sign_in_error(e: Report) -> Report {
    let why = match unavailable_status(&e) {
        Some(status) => unavailable(status),
        None => match grandslam_code(&e) {
            Some(ENVIRONMENT_MISMATCH) => REFUSED.to_string(),
            Some(UNKNOWN_ACCOUNT) => UNKNOWN.to_string(),
            _ => "Apple didn't accept the sign-in".to_string(),
        },
    };
    e.context(why).into_dynamic()
}

/// Signs in and returns a developer session, and the device's token (device_token). The password comes from
/// the Frontend here, once the anisette server has provisioned, and is dropped (zeroed) as soon as the login
/// call returns; the Frontend answers the 2FA step. It claims the anisette server's own Mac, as GrandSlam takes
/// it (claim_server_model), or exactly what the server says (--server-client-info), which gives no device token.
/// Only a validated HTTPS server reachable from the device can be used for on-device renewal.
pub async fn sign_in(
    apple_id: &str,
    anisette_url: &str,
    server_client_info: bool,
    ui: &dyn Frontend,
) -> Result<(DeveloperSession, Option<Zeroizing<Vec<u8>>>), Report> {
    let storage = MemoryStorage::default();
    let mut provider = RemoteV3AnisetteProvider::new(anisette_url, Box::new(storage.clone()), "0".into())?;
    if !server_client_info {
        provider = provider.claim_server_model().await?;
    }
    let identity = provider.get_client_info().await?;
    let mut account = AppleAccount::builder(apple_id).anisette_provider(provider).build().await?;
    let (busy_tx, mut busy) = mpsc::unbounded_channel();
    account.grandslam_client.set_on_busy(Some(Arc::new(move |why| {
        let _ = busy_tx.send(why);
    })));
    let mut said = false;
    let password = ui.password(apple_id).await?;
    if password.is_empty() {
        bail!("no password typed");
    }
    let result = saying_busy(ui, &mut busy, &mut said, account.login(&password, |params| ui.two_factor(params))).await;
    drop(password);
    result.map_err(sign_in_error)?;
    let token = saying_busy(ui, &mut busy, &mut said, account.get_app_token("xcode.auth"))
        .await
        .map_err(|e| match unavailable_status(&e) {
            Some(status) => e.context(unavailable(status)).into_dynamic(),
            None => e,
        })?;
    let adsid = account
        .spd
        .as_ref()
        .and_then(|s| s.get("adsid"))
        .and_then(|v| v.as_string())
        .ok_or_else(|| report!("signed in, but Apple sent no session data"))?
        .to_string();
    let device = if server_client_info {
        None
    } else if let Some(canonical_url) = canonical_device_anisette_url(anisette_url) {
        let state = Zeroizing::new(storage.retrieve(ANISETTE_STATE_KEY)?.unwrap_or_default());
        Some(device_token(&token, &adsid, &canonical_url, &state, &identity)?)
    } else {
        None
    };
    Ok((DeveloperSession::new(token, adsid, account.grandslam_client.clone(), account.anisette_generator.clone()), device))
}

#[cfg(test)]
mod sign_in_tests;

#[cfg(test)]
mod tests {
    use super::*;

    /// The pushed file has exactly the fields spapple's Token reads (apps/client/spapple/src/lib.rs), with
    /// Apple's numbers as numbers: the launcher (spapple.m) refuses one that doesn't.
    #[test]
    fn device_token_is_spapples_token() {
        let t = AppToken { token: "t".into(), duration: 31_536_000, expiry: 1_825_113_229_999 };
        let identity = AnisetteClientInfo { client_info: "<Mac1,1> <Mac OS X;1.0;1A1>".into(), user_agent: "akd/1.0".into() };
        let v: serde_json::Value =
            serde_json::from_slice(&device_token(&t, "a", "https://anisette.example", "s", &identity).unwrap()).unwrap();
        let mut keys: Vec<_> = v.as_object().unwrap().keys().cloned().collect();
        keys.sort();
        assert_eq!(keys, ["adsid", "anisette_state", "anisette_url", "client_identity", "duration", "expiry", "token"]);
        // The identity the sign-in claimed, which the device's renewals must claim too.
        assert_eq!(v["client_identity"]["client_info"], identity.client_info);
        assert_eq!(v["client_identity"]["user_agent"], identity.user_agent);
        assert!(v["expiry"].is_u64() && v["duration"].is_u64());
    }

    #[test]
    fn device_reachable_anisette_rejects_loopback_and_http() {
        assert_eq!(
            canonical_device_anisette_url("https://mac-ani.jkcoxson.com/").as_deref(),
            Some("https://mac-ani.jkcoxson.com")
        );
        assert_eq!(
            canonical_device_anisette_url("HTTPS://Ani.Example.org:8443/v3/").as_deref(),
            Some("https://ani.example.org:8443/v3")
        );
        for bad in [
            "http://127.0.0.1:6969",
            "https://127.0.0.1:6969",
            "https://127.0.1.1:6969",
            "https://127.1:6969",
            "https://2130706433:6969",
            "https://0x7f000001:6969",
            "https://0177.0.0.1:6969",
            "https://0.1.2.3:6969",
            "http://localhost:6969",
            "https://localhost:6969",
            "https://localhost.:6969",
            "https://foo.localhost",
            "https://foo.localhost.:6969",
            "https://[::1]:6969",
            "https://[::ffff:127.0.0.1]:6969",
            "https://[::ffff:0.1.2.3]:6969",
            "https://0.0.0.0:6969",
            "https://[::]:6969",
            "http://mac-ani.jkcoxson.com",
            "https://user:pass@mac-ani.jkcoxson.com",
            "https://mac-ani.jkcoxson.com/?q=1",
        ] {
            assert!(!is_device_reachable_anisette(bad), "{bad} must not be pushed to device");
        }
    }
}

use super::middleware::WasmProxyMiddleware;
use std::{
    sync::{Arc, Mutex},
    time::Duration,
};

use plist::Dictionary;
use plist_macro::plist_to_xml_string;
use plist_macro::pretty_print_dictionary;
#[cfg(not(feature = "wasm"))]
use reqwest::Certificate;
use reqwest::{
    ClientBuilder,
    header::{HeaderMap, HeaderValue},
};
use reqwest_middleware::ClientBuilder as MwClientBuilder;
use rootcause::prelude::*;
use tracing::debug;
use tracing::warn;

#[cfg(not(feature = "wasm"))]
use crate::certs::APPLE_ROOT;
use crate::{SideloadError, anisette::AnisetteClientInfo, util::plist::PlistDataExtract};

const URL_BAG: &str = "https://gsa.apple.com/grandslam/GsService2/lookup";

// Slashplayed: GrandSlam answers 502/503/504 now and then (Slashplayed issue #188: about half of a burst of
// requests, in December 2026), and a sign-in used to fail on the first. Requests that are safe to send again
// (SRP init, apptokens, startMachineProvisioning) are resent here, up to BUSY_RESENDS times; the rest (SRP
// complete, finishMachineProvisioning) are never resent, and their callers start their exchange over. The
// resends live here, not in reqwest middleware, so the 2FA requests and developer services never replay.
// Every wait (these, 429's, and the callers' restarts) comes out of one budget per GrandSlam client, which is
// one sign-in, so a real outage fails in about a minute instead of hanging.
const BUSY_RESENDS: u32 = 5;
const BUSY_BUDGET: Duration = Duration::from_secs(60);
const BACKOFF_FIRST: Duration = Duration::from_millis(400);
const BACKOFF_CAP: Duration = Duration::from_secs(4);

/// Why a sign-in is still trying.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Busy {
    /// GrandSlam is busy (or answered 429), and is about to be waited for.
    Unavailable,
    /// GrandSlam refused the last anisette identity, and this login is about to make its nth, the first counted.
    NewIdentity(u32),
}

/// Hears of each wait and each new identity (Busy) as it starts, so a UI can say it's still trying.
pub type BusyCallback = Arc<dyn Fn(Busy) + Send + Sync>;

/// The status of a 502, 503, or 504 from an apple.com host in an error, if it holds one: GrandSlam (or
/// another Apple server) unavailable, as opposed to a refusal, which GrandSlam sends as a 200 with an error code.
pub fn unavailable_status(e: &Report) -> Option<u16> {
    e.iter_reports().find_map(|n| {
        let r = n.downcast_current_context::<reqwest::Error>()?;
        let host = r.url()?.host_str()?;
        if host != "apple.com" && !host.ends_with(".apple.com") {
            return None;
        }
        r.status().map(|s| s.as_u16()).filter(|s| is_unavailable(*s))
    })
}

/// GrandSlam's "possible environment mismatch": it doesn't take the anisette identity a request came with.
pub const ENVIRONMENT_MISMATCH: i64 = -29004;

/// GrandSlam's "Your account information was entered incorrectly", at SRP init, before the password: no such
/// Apple ID, or (since 2026-12-25) a request that doesn't name its app (AppleAccount's app_headers).
pub const UNKNOWN_ACCOUNT: i64 = -20970;

/// GrandSlam's error number in an error, if it holds one.
pub fn grandslam_code(e: &Report) -> Option<i64> {
    e.iter_reports().find_map(|n| match n.downcast_current_context::<SideloadError>() {
        Some(SideloadError::AuthWithMessage(code, _)) => Some(*code),
        _ => None,
    })
}

/// Whether an error is GrandSlam refusing the anisette identity (ENVIRONMENT_MISMATCH).
pub fn identity_refused(e: &Report) -> bool {
    grandslam_code(e) == Some(ENVIRONMENT_MISMATCH)
}

fn is_unavailable(status: u16) -> bool {
    matches!(status, 502..=504)
}

/// A response's Retry-After, in its seconds form (Apple hasn't been seen sending the date form).
fn retry_after(response: &reqwest::Response) -> Option<Duration> {
    let value = response.headers().get(reqwest::header::RETRY_AFTER)?.to_str().ok()?;
    value.trim().parse().ok().map(Duration::from_secs)
}

pub struct GrandSlam {
    pub client: reqwest_middleware::ClientWithMiddleware,
    pub client_info: AnisetteClientInfo,
    url_bag: Dictionary,
    // Slashplayed: the sign-in's waits so far (BUSY_BUDGET), and who hears of each.
    waited: Mutex<Duration>,
    on_busy: Mutex<Option<BusyCallback>>,
}

impl GrandSlam {
    /// Create a new GrandSlam instance
    ///
    /// # Arguments
    /// - `client`: The reqwest client to use for requests
    pub async fn new(
        client_info: AnisetteClientInfo,
        debug: bool,
        proxy_url: Option<String>,
    ) -> Result<Self, Report> {
        let client =
            Self::build_reqwest_client(debug, proxy_url).context("Failed to build HTTP client")?;
        let base_headers = Self::base_headers(&client_info, false)?;
        let url_bag = Self::fetch_url_bag(&client, base_headers).await?;
        Ok(Self {
            client,
            client_info,
            url_bag,
            waited: Mutex::new(Duration::ZERO),
            on_busy: Mutex::new(None),
        })
    }

    /// Slashplayed: who hears of each wait for a busy GrandSlam (BusyCallback).
    pub fn set_on_busy(&self, callback: Option<BusyCallback>) {
        *self.on_busy.lock().unwrap_or_else(|p| p.into_inner()) = callback;
    }

    /// Slashplayed: waits before the `attempt`th resend (from 1) of a request GrandSlam was too busy for:
    /// 0.4 s doubling to 4 s, half of it random so clients don't resend in step, or Retry-After when that's
    /// longer. False, without waiting, once the wait would take the sign-in's waits past BUSY_BUDGET (or where
    /// there's no timer to wait with): the caller gives up then.
    pub async fn wait_busy(&self, attempt: u32, retry_after: Option<Duration>) -> bool {
        if cfg!(not(feature = "tokio-mt")) {
            return false;
        }
        let base = BACKOFF_FIRST
            .saturating_mul(1 << attempt.saturating_sub(1).min(16))
            .min(BACKOFF_CAP);
        let half = base.as_millis() as u64 / 2;
        let jittered = Duration::from_millis(half + rand::random::<u64>() % (half + 1));
        let wait = jittered.max(retry_after.unwrap_or_default());
        {
            let mut waited = self.waited.lock().unwrap_or_else(|p| p.into_inner());
            if *waited + wait > BUSY_BUDGET {
                return false;
            }
            *waited += wait;
        }
        self.say_busy(Busy::Unavailable);
        #[cfg(feature = "tokio-mt")]
        tokio::time::sleep(wait).await;
        true
    }

    /// Slashplayed: tells the BusyCallback, if there's one.
    pub(crate) fn say_busy(&self, why: Busy) {
        let callback = self.on_busy.lock().unwrap_or_else(|p| p.into_inner()).clone();
        if let Some(callback) = callback {
            callback(why);
        }
    }

    /// Fetch the URL bag from GrandSlam and cache it
    pub async fn fetch_url_bag(
        client: &reqwest_middleware::ClientWithMiddleware,
        base_headers: HeaderMap,
    ) -> Result<Dictionary, Report> {
        debug!("Fetching URL bag from GrandSlam");
        let resp = client
            .get(URL_BAG)
            .headers(base_headers)
            .send()
            .await
            .context("Failed to fetch URL Bag")?
            .text()
            .await
            .context("Failed to read URL Bag response text")?;

        let dict: Dictionary =
            plist::from_bytes(resp.as_bytes()).context("Failed to parse URL Bag plist")?;
        let urls = dict
            .get("urls")
            .and_then(|v| v.as_dictionary())
            .cloned()
            .ok_or_else(|| report!("URL Bag plist missing 'urls' dictionary"))?;

        Ok(urls)
    }

    pub fn get_url(&self, key: &str) -> Result<String, Report> {
        let url = self
            .url_bag
            .get_string(key)
            .context("Unable to find key in URL bag")?;
        Ok(url)
    }

    pub fn get(&self, url: &str) -> Result<reqwest_middleware::RequestBuilder, Report> {
        let builder = self
            .client
            .get(url)
            .headers(Self::base_headers(&self.client_info, false)?);

        Ok(builder)
    }

    pub fn get_sms(&self, url: &str) -> Result<reqwest_middleware::RequestBuilder, Report> {
        let builder = self
            .client
            .get(url)
            .headers(Self::base_headers(&self.client_info, true)?);

        Ok(builder)
    }

    pub fn put_sms(&self, url: &str) -> Result<reqwest_middleware::RequestBuilder, Report> {
        let builder = self
            .client
            .put(url)
            .headers(Self::base_headers(&self.client_info, true)?);

        Ok(builder)
    }

    pub fn post(&self, url: &str) -> Result<reqwest_middleware::RequestBuilder, Report> {
        let builder = self
            .client
            .post(url)
            .headers(Self::base_headers(&self.client_info, false)?);

        Ok(builder)
    }

    pub fn post_sms(&self, url: &str) -> Result<reqwest_middleware::RequestBuilder, Report> {
        let builder = self
            .client
            .post(url)
            .headers(Self::base_headers(&self.client_info, true)?);

        Ok(builder)
    }

    pub fn patch(&self, url: &str) -> Result<reqwest_middleware::RequestBuilder, Report> {
        let builder = self
            .client
            .patch(url)
            .headers(Self::base_headers(&self.client_info, false)?);

        Ok(builder)
    }

    pub async fn plist_request(
        &self,
        url: &str,
        body: &Dictionary,
        additional_headers: Option<HeaderMap>,
        retry_limit: Option<u32>,
        // Slashplayed: whether a 502/503/504 may be answered by sending the same request again. Only for a
        // request Apple can take twice: one it acted on before answering would otherwise be spent.
        resend_unavailable: bool,
    ) -> Result<Dictionary, Report> {
        let (mut resends_429, mut resends_busy) = (0, 0);
        let result = loop {
            let result = self
                .post(url)?
                .headers(
                    additional_headers
                        .clone()
                        .unwrap_or_else(reqwest::header::HeaderMap::new),
                )
                .body(plist_to_xml_string(body))
                .send()
                .await
                .context("Failed to send grandslam request")?;

            let status = result.status();
            let resend = if status == reqwest::StatusCode::TOO_MANY_REQUESTS
                && let Some(retries) = retry_limit
            {
                if resends_429 >= retries {
                    bail!("Received 429 Too Many Requests, no retries left");
                }
                resends_429 += 1;
                warn!("Received 429 Too Many Requests, retrying request ({} retries left)", retries - resends_429);
                true
            } else if resend_unavailable && is_unavailable(status.as_u16()) && resends_busy < BUSY_RESENDS {
                resends_busy += 1;
                warn!("Received {} from grandslam, retrying request", status);
                true
            } else {
                false
            };
            // Out of budget, the response goes on to be the error.
            if !(resend && self.wait_busy(resends_429 + resends_busy, retry_after(&result)).await) {
                break result;
            }
        };

        let resp = result
            .error_for_status()
            .context("Received error response from grandslam")?
            .text()
            .await
            .context("Failed to read grandslam response as text")?;

        let dict: Dictionary = plist::from_bytes(resp.as_bytes())
            .context("Failed to parse grandslam response plist")
            .attach_with(|| resp.clone())?;

        let response_plist = dict
            .get("Response")
            .and_then(|v| v.as_dictionary())
            .cloned()
            .ok_or_else(|| {
                report!("grandslam response missing 'Response'")
                    .attach(pretty_print_dictionary(&dict))
            })?;

        Ok(response_plist)
    }

    fn base_headers(
        client_info: &AnisetteClientInfo,
        sms: bool,
    ) -> Result<reqwest::header::HeaderMap, Report> {
        let mut headers = reqwest::header::HeaderMap::new();
        if !sms {
            headers.insert("Content-Type", HeaderValue::from_static("text/x-xml-plist"));
            headers.insert("Accept", HeaderValue::from_static("text/x-xml-plist"));
        } else {
            headers.insert("Content-Type", HeaderValue::from_static("application/json"));
            headers.insert("Accept", HeaderValue::from_static("application/json"));
        }
        headers.insert(
            "X-Mme-Client-Info",
            HeaderValue::from_str(&client_info.client_info)?,
        );
        headers.insert(
            "User-Agent",
            HeaderValue::from_str(&client_info.user_agent)?,
        );
        headers.insert(
            "X-Xcode-Version",
            HeaderValue::from_static("27.0 (27A5218g)"),
        );
        headers.insert(
            "X-Apple-App-Info",
            HeaderValue::from_static("com.apple.gs.xcode.auth"),
        );
        headers.insert(
            reqwest::header::CONNECTION,
            HeaderValue::from_static("close"),
        );

        Ok(headers)
    }

    /// Build a reqwest client with the Apple root certificate
    ///
    /// # Arguments
    /// - `debug`: DANGER, If true, accept invalid certificates and enable verbose connection logging
    /// # Errors
    /// Returns an error if the reqwest client cannot be built
    pub fn build_reqwest_client(
        #[cfg(not(feature = "wasm"))] debug: bool,
        #[cfg(feature = "wasm")] _debug: bool,
        proxy_url: Option<String>,
    ) -> Result<reqwest_middleware::ClientWithMiddleware, Report> {
        #[cfg(not(feature = "wasm"))]
        let cert = Certificate::from_der(APPLE_ROOT)?;
        #[cfg(not(feature = "wasm"))]
        let client = ClientBuilder::new()
            .connect_timeout(std::time::Duration::from_secs(15))
            .timeout(std::time::Duration::from_secs(60))
            .add_root_certificate(cert)
            .http1_title_case_headers()
            .danger_accept_invalid_certs(debug)
            .connection_verbose(debug)
            // .pool_max_idle_per_host(0)
            .build()?;
        #[cfg(feature = "wasm")]
        let client = ClientBuilder::new().build()?;

        let builder = MwClientBuilder::new(client);
        let builder = if let Some(proxy_url) = proxy_url {
            builder.with(WasmProxyMiddleware::new(proxy_url))
        } else {
            builder
        };
        Ok(builder.build())
    }
}

pub trait GrandSlamErrorChecker {
    fn check_grandslam_error(self) -> Result<Dictionary, Report<SideloadError>>;
}

impl GrandSlamErrorChecker for Dictionary {
    fn check_grandslam_error(self) -> Result<Self, Report<SideloadError>> {
        let result = match self.get("Status") {
            Some(plist::Value::Dictionary(d)) => d,
            _ => &self,
        };

        if result.get_signed_integer("ec").unwrap_or(0) != 0 {
            bail!(SideloadError::AuthWithMessage(
                result.get_signed_integer("ec").unwrap_or(-1),
                result.get_str("em").unwrap_or("Unknown error").to_string(),
            ))
        }

        Ok(self)
    }
}

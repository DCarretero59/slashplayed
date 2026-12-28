mod state;
mod websocket;

use std::sync::Arc;
use web_time::SystemTime;

use base64::prelude::*;
use plist_macro::plist;
use reqwest::{
    ClientBuilder,
    header::{CONTENT_TYPE, HeaderMap, HeaderValue},
};
use reqwest_middleware::ClientBuilder as MwClientBuilder;
use rootcause::option_ext::OptionExt;
use rootcause::prelude::*;
use serde::Deserialize;
use tracing::{debug, info, warn};

use crate::anisette::remote_v3::websocket::AppWebSocket;
use crate::anisette::{AnisetteClientInfo, AnisetteData, AnisetteProvider};
use crate::anisette::{
    AnisetteDataResponse,
    remote_v3::{state::AnisetteState, websocket::WsMessage},
};
use crate::auth::grandslam::{GrandSlam, GrandSlamErrorChecker, grandslam_code, unavailable_status};
use crate::util::plist::PlistDataExtract;
use crate::util::storage::{SideloadingStorage, new_storage};

pub const DEFAULT_ANISETTE_V3_URL: &str = "https://ani.iloader.app";
pub const ANISETTE_STATE_KEY: &str = "anisette_state";
// Slashplayed: provisioning runs one get_state may start when GrandSlam is unavailable (get_state).
const PROVISION_RUNS: u32 = 3;
// Slashplayed: what claim_server_model sends as the User-Agent, macOS 27.2's akd. Never the server's own:
// most servers name "akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0", which GrandSlam answers with a 503 (44 of 44
// requests on 2026-12-24, against 0 of 74 with four others, alternating; issue #188).
const CURRENT_USER_AGENT: &str = "akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0";
// Slashplayed: how long the anisette server may take over one HTTP request, or provisioning's next word.
#[cfg(any(feature = "tokio-mt", not(feature = "wasm")))]
const SERVER_SILENCE: std::time::Duration = std::time::Duration::from_secs(30);
// Slashplayed: the serial number a new identity is provisioned with (issue #200). With it GrandSlam took 38 of 38
// at sign-in, and without it 5 of 38, alternating on three servers (2026-12-27); sent only at sign-in, it changes
// nothing. A placeholder, the one isideload 1.0.1 and Sidelight 1.4.3 send too, so Apple could stop taking it:
// see set_serial and get_state for when it's left out.
const PROVISIONING_SERIAL: &str = "C02000000000";

const MAX_PROVISIONING_STEPS: usize = 16;
#[cfg(not(feature = "wasm"))]
const PROVISIONING_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(90);
#[cfg(not(feature = "wasm"))]
const PROVISIONING_CLOSE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);

pub struct RemoteV3AnisetteProvider {
    pub state: Option<AnisetteState>,
    url: String,
    storage: Box<dyn SideloadingStorage>,
    serial_number: String,
    client: reqwest_middleware::ClientWithMiddleware,
    websocket_proxy: Option<String>,
    client_info_override: Option<AnisetteClientInfo>,
    // Slashplayed: whether new identities are provisioned with PROVISIONING_SERIAL.
    serial: bool,
}

impl RemoteV3AnisetteProvider {
    /// Create a new RemoteV3AnisetteProvider with the given URL and config path
    ///
    /// # Arguments
    /// - `url`: The URL of the remote anisette service
    /// - `storage`: The storage backend for anisette data
    /// - `serial_number`: The serial number of the device
    pub fn new(
        url: &str,
        storage: Box<dyn SideloadingStorage>,
        serial_number: String,
    ) -> Result<Self, Report> {
        Ok(Self {
            state: None,
            url: url.to_string(),
            storage,
            serial_number,
            client: Self::build_reqwest_client(None)?,
            websocket_proxy: None,
            client_info_override: None,
            serial: true,
        })
    }

    pub fn set_websocket_proxy(mut self, websocket_proxy: Option<String>) -> Result<Self, Report> {
        self.websocket_proxy = websocket_proxy;
        self.client = Self::build_reqwest_client(self.websocket_proxy.clone())?;
        Ok(self)
    }

    /// Checks syntactically whether `url`'s host literal names a local, loopback, unspecified,
    /// link-local, or private destination (without performing DNS resolution).
    #[cfg(not(feature = "wasm"))]
    fn is_local_or_private_host(url: &reqwest::Url) -> bool {
        let Some(raw) = url.host_str() else {
            return true;
        };
        let lower = raw.to_ascii_lowercase();
        let host = lower.trim_end_matches('.');
        if host.is_empty()
            || host.contains('%')
            || host == "localhost"
            || host.ends_with(".localhost")
        {
            return true;
        }
        if let Ok(ip) = host.trim_matches(['[', ']']).parse::<std::net::IpAddr>() {
            let canonical = ip.to_canonical();
            if canonical.is_loopback() || canonical.is_unspecified() {
                return true;
            }
            match canonical {
                std::net::IpAddr::V4(v4) => {
                    if v4.octets()[0] == 0 || v4.is_private() || v4.is_link_local() {
                        return true;
                    }
                }
                std::net::IpAddr::V6(v6) => {
                    let seg0 = v6.segments()[0];
                    // Unique-local (fc00::/7) and link-local unicast (fe80::/10).
                    if (seg0 & 0xfe00) == 0xfc00 || (seg0 & 0xffc0) == 0xfe80 {
                        return true;
                    }
                }
            }
        }
        false
    }

    #[cfg(not(feature = "wasm"))]
    fn is_disallowed_redirect(
        next: &reqwest::Url,
        previous: &[reqwest::Url],
    ) -> Option<&'static str> {
        if !matches!(next.scheme(), "http" | "https") {
            return Some("refusing redirect to unsupported scheme for anisette server");
        }
        let was_https = previous.iter().any(|u| u.scheme() == "https");
        if was_https && next.scheme() != "https" {
            return Some("refusing HTTPS-to-HTTP redirect for anisette server");
        }
        if previous.iter().any(|u| !Self::is_local_or_private_host(u))
            && Self::is_local_or_private_host(next)
        {
            return Some("refusing redirect to a local or private anisette server");
        }
        None
    }

    fn build_reqwest_client(
        websocket_proxy: Option<String>,
    ) -> Result<reqwest_middleware::ClientWithMiddleware, Report> {
        #[cfg(not(feature = "wasm"))]
        let builder = ClientBuilder::new()
            .connect_timeout(std::time::Duration::from_secs(15))
            .timeout(SERVER_SILENCE)
            .redirect(reqwest::redirect::Policy::custom(|attempt| {
                if let Some(reason) =
                    Self::is_disallowed_redirect(attempt.url(), attempt.previous())
                {
                    attempt.error(std::io::Error::new(
                        std::io::ErrorKind::PermissionDenied,
                        reason,
                    ))
                } else if attempt.previous().len() > 5 {
                    attempt.error(std::io::Error::other(
                        "too many redirects for anisette server",
                    ))
                } else {
                    attempt.follow()
                }
            }));
        #[cfg(feature = "wasm")]
        let builder = ClientBuilder::new();

        if let Some(websocket_proxy) = websocket_proxy {
            use crate::auth::middleware::WasmProxyMiddleware;

            let client = builder.build()?;

            Ok(MwClientBuilder::new(client)
                .with(WasmProxyMiddleware::new(websocket_proxy))
                .build())
        } else {

            Ok(MwClientBuilder::new(builder.build()?).build())
        }
    }

    pub fn default() -> Result<Self, Report> {
        Self::new(
            DEFAULT_ANISETTE_V3_URL,
            Box::new(new_storage()),
            "0".to_string(),
        )
    }

    pub fn set_url(mut self, url: &str) -> RemoteV3AnisetteProvider {
        self.url = url.to_string();
        self
    }

    pub fn set_storage(mut self, storage: Box<dyn SideloadingStorage>) -> RemoteV3AnisetteProvider {
        self.storage = storage;
        self
    }

    pub fn set_serial_number(mut self, serial_number: String) -> RemoteV3AnisetteProvider {
        self.serial_number = serial_number;
        self
    }

    pub fn set_client_info_override(
        mut self,
        client_info_override: Option<AnisetteClientInfo>,
    ) -> RemoteV3AnisetteProvider {
        self.client_info_override = client_info_override;
        self
    }

    /// Slashplayed: claims the Mac the anisette server says it is, as every request from then on (and a token's
    /// later ones: get_client_info gives what to keep) has to: a model that isn't the server's is refused with
    /// -29004 more often (11 of 18 new identities, against 4 of 18; issue #188). Two things aren't the server's:
    /// the OS name, since GrandSlam answers 503 to a `<macOS;…>` one, and the User-Agent (CURRENT_USER_AGENT).
    pub async fn claim_server_model(mut self) -> Result<Self, Report> {
        let info = self.get_client_info().await?;
        self.client_info_override = Some(AnisetteClientInfo {
            client_info: info.client_info.replacen("<macOS;", "<Mac OS X;", 1),
            user_agent: CURRENT_USER_AGENT.into(),
        });
        Ok(self)
    }
}

#[cfg_attr(feature = "wasm", async_trait::async_trait(?Send))]
#[cfg_attr(not(feature = "wasm"), async_trait::async_trait)]
impl AnisetteProvider for RemoteV3AnisetteProvider {
    async fn get_anisette_data(&self) -> Result<AnisetteDataResponse, Report> {
        self.fetch_headers(None).await
    }

    async fn resync(&self, sim: &str) -> Result<AnisetteDataResponse, Report> {
        self.fetch_headers(Some(sim)).await
    }

    async fn get_client_info(&self) -> Result<AnisetteClientInfo, Report> {
        if let Some(client_info_override) = self.client_info_override.as_ref() {
            return Ok(client_info_override.clone());
        }
        let info = self
            .client
            .get(format!("{}/v3/client_info", self.url.trim_end_matches('/')))
            .send()
            .await
            .context("Failed to request /v3/client_info from anisette server")?
            .error_for_status()
            .context("anisette server returned an error for /v3/client_info")?
            .json::<AnisetteClientInfo>()
            .await
            .context("Failed to parse /v3/client_info response")?;
        Ok(info)
    }

    async fn provision(&mut self, gs: &Arc<GrandSlam>, force_reset: bool) -> Result<(), Report> {
        self.get_client_info().await?;
        self.get_state(gs, force_reset).await?;
        Ok(())
    }

    fn set_serial(&mut self, serial: bool) {
        self.serial = serial;
    }
}

impl RemoteV3AnisetteProvider {
    async fn fetch_headers(&self, sim: Option<&str>) -> Result<AnisetteDataResponse, Report> {
        let Some(state) = self.state.as_ref() else {
            return Ok(AnisetteDataResponse::NeedsProvisioning);
        };

        let Some(adi_pb) = state.adi_pb.as_ref() else {
            return Ok(AnisetteDataResponse::NeedsProvisioning);
        };

        let client_info = self.get_client_info().await?;

        let mut body = serde_json::json!({
            "identifier": BASE64_STANDARD.encode(state.keychain_identifier),
            "adi_pb": BASE64_STANDARD.encode(adi_pb),
        });
        if let Some(sim) = sim {
            body["sim"] = serde_json::Value::String(sim.to_string());
            body["device_id"] = serde_json::Value::String(state.get_device_id());
            body["md_lu"] = serde_json::Value::String(hex::encode(state.get_md_lu()));
        }

        let headers = self
            .client
            .post(format!("{}/v3/get_headers", self.url.trim_end_matches('/')))
            .header(CONTENT_TYPE, "application/json")
            .body(body.to_string())
            .send()
            .await
            .context("Failed to request /v3/get_headers from anisette server")?
            .error_for_status()?
            .json::<AnisetteHeaders>()
            .await?;

        match headers {
            AnisetteHeaders::Headers {
                machine_id,
                one_time_password,
                routing_info,
            } => Ok(AnisetteDataResponse::Data(AnisetteData {
                machine_id,
                one_time_password,
                routing_info,
                _device_description: client_info.client_info.clone(),
                device_unique_identifier: state.get_device_id(),
                _local_user_id: hex::encode(state.get_md_lu()),
                generated_at: SystemTime::now(),
            })),
            AnisetteHeaders::GetHeadersError { message } => {
                if message.contains("-45061") {
                    warn!("Server says anisette not provisioned");
                    return Ok(AnisetteDataResponse::IncorrectlyProvisioned);
                }
                Err(report!("Failed to get anisette headers").attach(message))
            }
        }
    }

    async fn get_state(
        &mut self,
        gs: &Arc<GrandSlam>,
        force_reset: bool,
    ) -> Result<&mut AnisetteState, Report> {
        if force_reset {
            warn!("Resetting anisette state");
            self.state = Some(AnisetteState::new());
        } else if self.state.is_none() {
            if let Ok(Some(state)) = &self.storage.retrieve_data(ANISETTE_STATE_KEY) {
                if let Ok(state) = plist::from_bytes(state) {
                    info!("Loaded existing anisette state");
                    self.state = Some(state);
                } else {
                    warn!("Failed to parse existing anisette state, starting fresh");
                    self.state = Some(AnisetteState::new());
                }
            } else {
                info!("No existing anisette state found");
                self.state = Some(AnisetteState::new());
            }
        }

        let state = self.state.as_mut().ok_or_report()?;
        if !state.is_provisioned() {
            info!("Provisioning required...");
            // Slashplayed: GrandSlam unavailable for a step starts the whole provisioning over (a new socket
            // and a new start), as finishMachineProvisioning is never resent. At most PROVISION_RUNS, since each
            // finished run registers a machine with Apple, and each wait comes out of the sign-in's budget.
            let mut runs = 0;
            let mut serial = self.serial;
            loop {
                runs += 1;
                match Self::provision(state, gs, &self.url, self.websocket_proxy.as_deref(), serial).await {
                    Ok(()) => break,
                    // An error number may be Apple no longer taking the serial.
                    Err(e) if serial && grandslam_code(&e).is_some() => {
                        warn!("GrandSlam refused the provisioning, starting it over without a serial number");
                        serial = false;
                    }
                    Err(e)
                        if runs < PROVISION_RUNS
                            && unavailable_status(&e).is_some()
                            && gs.wait_busy(runs, None).await =>
                    {
                        warn!("GrandSlam was unavailable during provisioning, starting it over");
                    }
                    Err(e) => return Err(e.context("Failed to provision").into_dynamic()),
                }
            }
        }
        let buf = Vec::new();
        let mut writer = std::io::BufWriter::new(buf);
        plist::to_writer_xml(&mut writer, &state)?;
        self.storage
            .store_data(ANISETTE_STATE_KEY, &writer.into_inner()?)?;

        Ok(state)
    }

    async fn provisioning_headers(state: &AnisetteState, serial: bool) -> Result<HeaderMap, Report> {
        let mut headers = HeaderMap::new();
        headers.insert(
            "X-Apple-I-MD-LU",
            HeaderValue::from_str(&hex::encode(state.get_md_lu()))?,
        );
        // headers.insert(
        //     "X-Apple-I-Client-Time",
        //     HeaderValue::from_str(
        //         &Utc::now()
        //             .round_subsecs(0)
        //             .format("%+")
        //             .to_string()
        //             .replace("+00:00", "Z"),
        //     )?,
        // );
        // headers.insert("X-Apple-I-TimeZone", HeaderValue::from_static("UTC"));
        // headers.insert("X-Apple-Locale", HeaderValue::from_static("en_US"));
        headers.insert(
            "X-Mme-Device-Id",
            HeaderValue::from_str(&state.get_device_id())?,
        );
        if serial {
            headers.insert("X-Apple-I-SRL-NO", HeaderValue::from_static(PROVISIONING_SERIAL));
        }

        Ok(headers)
    }
    fn provisioning_websocket_url(url: &str) -> String {
        let base = url.trim_end_matches('/');
        format!(
            "{}/v3/provisioning_session",
            websocket::to_websocket_scheme(base)
        )
    }

    async fn run_provisioning_loop<FStart, FutStart, FEnd, FutEnd>(
        state: &AnisetteState,
        ws: &mut AppWebSocket,
        mut fetch_start: FStart,
        mut fetch_end: FEnd,
    ) -> Result<Vec<u8>, Report>
    where
        FStart: FnMut() -> FutStart,
        FutStart: std::future::Future<Output = Result<plist::Dictionary, Report>>,
        FEnd: FnMut(String) -> FutEnd,
        FutEnd: std::future::Future<Output = Result<plist::Dictionary, Report>>,
    {
        let mut steps = 0usize;
        loop {
            steps += 1;
            if steps > MAX_PROVISIONING_STEPS {
                bail!("Anisette provisioning exceeded step limit");
            }
            // Slashplayed: a server that hangs up or goes quiet fails here. Upstream asked an ended socket again
            // forever, without ever yielding, so not even a timeout or an abort could stop it.
            #[cfg(feature = "tokio-mt")]
            let next = tokio::time::timeout(SERVER_SILENCE, ws.next())
                .await
                .context("The anisette server stopped answering during provisioning")?;
            #[cfg(not(feature = "tokio-mt"))]
            let next = ws.next().await;
            let msg = next.ok_or_else(|| report!("Provisioning socket closed unexpectedly"))??;

            let text = match msg {
                #[cfg(not(feature = "wasm"))]
                WsMessage::Close => bail!("Provisioning socket closed unexpectedly"),
                WsMessage::Text(t) => t,
            };

            let provision_msg: ProvisioningMessage = serde_json::from_str(&text)
                .map_err(|_| report!("Invalid provisioning message from anisette server"))?;
            // Log only the message kind so reusable provisioning payloads (`adi_pb`, `cpim`)
            // never reach tracing output.
            debug!("Received provisioning message: {}", provision_msg.kind());

            match provision_msg {
                ProvisioningMessage::GiveIdentifier => {
                    ws.send_text(
                        serde_json::json!({
                            "identifier": BASE64_STANDARD.encode(state.keychain_identifier),
                        })
                        .to_string(),
                    )
                    .await
                    .context("Failed to send identifier")?;
                }
                ProvisioningMessage::GiveStartProvisioningData => {
                    let response = fetch_start().await?;
                    let spim = response
                        .get_str("spim")
                        .context("Start provisioning response missing spim")?;

                    ws.send_text(
                        serde_json::json!({
                            "spim": spim,
                        })
                        .to_string(),
                    )
                    .await
                    .context("Failed to send start provisioning data")?;
                }
                ProvisioningMessage::GiveEndProvisioningData { cpim } => {
                    let response = fetch_end(cpim).await?;

                    ws.send_text(
                        serde_json::json!({
                            "ptm": response
                                .get_str("ptm")
                                .context("End provisioning response missing ptm")?,
                            "tk": response
                                .get_str("tk")
                                .context("End provisioning response missing tk")?,
                        })
                        .to_string(),
                    )
                    .await
                    .context("Failed to send end provisioning data")?;
                }
                ProvisioningMessage::ProvisioningSuccess { adi_pb } => {
                    return Ok(BASE64_STANDARD.decode(adi_pb)?);
                }
                ProvisioningMessage::Timeout => bail!("Anisette provisioning timed out"),
                ProvisioningMessage::InvalidIdentifier => {
                    bail!("Anisette provisioning failed: invalid identifier")
                }
                ProvisioningMessage::StartProvisioningError => {
                    bail!("Anisette provisioning failed: start provisioning error")
                }
                ProvisioningMessage::EndProvisioningError => {
                    bail!("Anisette provisioning failed: end provisioning error")
                }
            }
        }
    }

    #[cfg(not(feature = "wasm"))]
    async fn commit_and_close<F>(
        state: &mut AnisetteState,
        decoded: Vec<u8>,
        close_timeout: std::time::Duration,
        close_fut: F,
    ) where
        F: std::future::Future<Output = Result<(), Report>>,
    {
        // Commit the provisioned ADI blob before attempting best-effort teardown so a slow or
        // broken close handshake never discards a completed provisioning session.
        state.adi_pb = Some(decoded);
        let _ = tokio::time::timeout(close_timeout, close_fut).await;
    }

    async fn provision_with_handlers<FStart, FutStart, FEnd, FutEnd>(
        state: &mut AnisetteState,
        websocket_url: &str,
        proxy_url: Option<&str>,
        #[cfg(not(feature = "wasm"))] overall_timeout: std::time::Duration,
        #[cfg(not(feature = "wasm"))] close_timeout: std::time::Duration,
        fetch_start: FStart,
        fetch_end: FEnd,
    ) -> Result<(), Report>
    where
        FStart: FnMut() -> FutStart,
        FutStart: std::future::Future<Output = Result<plist::Dictionary, Report>>,
        FEnd: FnMut(String) -> FutEnd,
        FutEnd: std::future::Future<Output = Result<plist::Dictionary, Report>>,
    {
        let exchange = async {
            let mut ws = AppWebSocket::connect(websocket_url, proxy_url)
                .await
                .context("Failed to connect to provisioning socket")?;

            debug!("Connected to provisioning socket");

            let decoded =
                Self::run_provisioning_loop(state, &mut ws, fetch_start, fetch_end).await?;
            Ok::<(Vec<u8>, AppWebSocket), Report>((decoded, ws))
        };

        #[cfg(not(feature = "wasm"))]
        {
            let (decoded, mut ws) = tokio::time::timeout(overall_timeout, exchange)
                .await
                .map_err(|_| {
                    report!("Anisette provisioning timed out. Try a different anisette server.")
                })??;
            Self::commit_and_close(state, decoded, close_timeout, ws.close()).await;
        }
        #[cfg(feature = "wasm")]
        {
            let (decoded, ws) = exchange.await?;
            // Commit the provisioned ADI blob and rely on WsStream's non-blocking Drop close
            // rather than awaiting a close handshake before persisting state.
            state.adi_pb = Some(decoded);
            drop(ws);
        }
        info!("Provisioning successful");

        Ok(())
    }

    async fn provision(
        state: &mut AnisetteState,
        gs: &Arc<GrandSlam>,
        url: &str,
        proxy_url: Option<&str>,
        serial: bool,
    ) -> Result<(), Report> {
        let start_provisioning = gs.get_url("midStartProvisioning")?;
        let end_provisioning = gs.get_url("midFinishProvisioning")?;
        let headers = Self::provisioning_headers(state, serial).await?;
        let websocket_url = Self::provisioning_websocket_url(url);

        debug!("Starting provisioning at {}", websocket_url);

        Self::provision_with_handlers(
            state,
            &websocket_url,
            proxy_url,
            #[cfg(not(feature = "wasm"))]
            PROVISIONING_TIMEOUT,
            #[cfg(not(feature = "wasm"))]
            PROVISIONING_CLOSE_TIMEOUT,
            || {
                let gs = Arc::clone(gs);
                let start_provisioning = start_provisioning.clone();
                let headers = headers.clone();
                async move {
                    let body = plist!(dict {
                        "Header": {},
                        "Request": {}
                    });
                    Ok(gs
                        .plist_request(&start_provisioning, &body, Some(headers), None, true)
                        .await
                        .context("Failed to send start provisioning request")?
                        .check_grandslam_error()
                        .context("GrandSlam error during start provisioning")?)
                }
            },
            |cpim| {
                let gs = Arc::clone(gs);
                let end_provisioning = end_provisioning.clone();
                let headers = headers.clone();
                async move {
                    let body = plist!(dict {
                        "Header": {},
                        "Request": {
                            "cpim": cpim,
                        }
                    });
                    Ok(gs
                        .plist_request(&end_provisioning, &body, Some(headers), None, false)
                        .await
                        .context("Failed to send end provisioning request")?
                        .check_grandslam_error()
                        .context("GrandSlam error during end provisioning")?)
                }
            },
        )
        .await
    }
}

#[derive(Deserialize)]
#[serde(tag = "result")]
enum ProvisioningMessage {
    GiveIdentifier,
    GiveStartProvisioningData,
    GiveEndProvisioningData { cpim: String },
    ProvisioningSuccess { adi_pb: String },
    Timeout,
    InvalidIdentifier,
    StartProvisioningError,
    EndProvisioningError,
}

impl ProvisioningMessage {
    fn kind(&self) -> &'static str {
        match self {
            Self::GiveIdentifier => "GiveIdentifier",
            Self::GiveStartProvisioningData => "GiveStartProvisioningData",
            Self::GiveEndProvisioningData { .. } => "GiveEndProvisioningData",
            Self::ProvisioningSuccess { .. } => "ProvisioningSuccess",
            Self::Timeout => "Timeout",
            Self::InvalidIdentifier => "InvalidIdentifier",
            Self::StartProvisioningError => "StartProvisioningError",
            Self::EndProvisioningError => "EndProvisioningError",
        }
    }
}

#[derive(Deserialize)]
#[serde(tag = "result")]
enum AnisetteHeaders {
    GetHeadersError {
        message: String,
    },
    Headers {
        #[serde(rename = "X-Apple-I-MD-M")]
        machine_id: String,
        #[serde(rename = "X-Apple-I-MD")]
        one_time_password: String,
        #[serde(rename = "X-Apple-I-MD-RINFO")]
        routing_info: String,
    },
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn provisioning_websocket_url_rewrites_scheme_case_insensitively() {
        assert_eq!(
            RemoteV3AnisetteProvider::provisioning_websocket_url("https://ani.example.com"),
            "wss://ani.example.com/v3/provisioning_session"
        );
        assert_eq!(
            RemoteV3AnisetteProvider::provisioning_websocket_url("HTTPS://ani.example.com///"),
            "wss://ani.example.com/v3/provisioning_session"
        );
        assert_eq!(
            RemoteV3AnisetteProvider::provisioning_websocket_url("HtTpS://ani.example.com/base/"),
            "wss://ani.example.com/base/v3/provisioning_session"
        );
        assert_eq!(
            RemoteV3AnisetteProvider::provisioning_websocket_url("HTTP://127.0.0.1:6969/"),
            "ws://127.0.0.1:6969/v3/provisioning_session"
        );
        assert_eq!(
            RemoteV3AnisetteProvider::provisioning_websocket_url("http://127.0.0.1:6969"),
            "ws://127.0.0.1:6969/v3/provisioning_session"
        );
        assert_eq!(
            RemoteV3AnisetteProvider::provisioning_websocket_url("wss://ani.example.com/"),
            "wss://ani.example.com/v3/provisioning_session"
        );
        // Scheme-like text in the path must not be rewritten.
        assert_eq!(
            RemoteV3AnisetteProvider::provisioning_websocket_url(
                "https://ani.example.com/http://x"
            ),
            "wss://ani.example.com/http://x/v3/provisioning_session"
        );
    }

    #[cfg(not(feature = "wasm"))]
    mod native {
        use super::*;
        use futures::{SinkExt, StreamExt};
        use std::time::Duration;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;
        use tokio_tungstenite::tungstenite::Message;

        fn block_on<F: std::future::Future>(f: F) -> F::Output {
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap()
                .block_on(f)
        }

        #[test]
        fn redirect_policy_blocks_downgrade_unsupported_schemes_and_remote_to_local_or_private() {
            let https_remote =
                reqwest::Url::parse("https://ani.example.com/v3/get_headers").unwrap();
            let https_other =
                reqwest::Url::parse("https://ani2.example.org/v3/get_headers").unwrap();
            let http_remote = reqwest::Url::parse("http://ani.example.com/v3/get_headers").unwrap();
            let http_local = reqwest::Url::parse("http://127.0.0.1:6969/v3/get_headers").unwrap();
            let https_local = reqwest::Url::parse("https://localhost:6969/v3/get_headers").unwrap();
            let http_lan = reqwest::Url::parse("http://192.168.1.50:6969/v3/get_headers").unwrap();

            // HTTPS -> HTTP downgrade (direct and multi-hop) rejected.
            assert!(
                RemoteV3AnisetteProvider::is_disallowed_redirect(
                    &http_remote,
                    std::slice::from_ref(&https_remote),
                )
                .is_some()
            );
            assert!(
                RemoteV3AnisetteProvider::is_disallowed_redirect(
                    &http_remote,
                    &[http_remote.clone(), https_other.clone()],
                )
                .is_some()
            );

            // Unsupported schemes rejected.
            for bad_scheme in ["ftp://ani.example.com/v3", "file:///etc/passwd"] {
                let url = reqwest::Url::parse(bad_scheme).unwrap();
                assert!(
                    RemoteV3AnisetteProvider::is_disallowed_redirect(
                        &url,
                        std::slice::from_ref(&https_remote),
                    )
                    .is_some(),
                    "{bad_scheme} should be rejected"
                );
            }

            // Remote -> local/loopback/unspecified/link-local/private rejected for HTTPS & HTTP.
            for local in [
                "https://127.0.0.1:6969/v3",
                "https://127.0.1.1:6969/v3",
                "https://127.1:6969/v3",
                "https://2130706433:6969/v3",
                "https://0x7f000001:6969/v3",
                "https://0177.0.0.1:6969/v3",
                "https://0.0.0.0:6969/v3",
                "https://0.1.2.3:6969/v3",
                "https://10.0.0.1:6969/v3",
                "https://172.16.0.1:6969/v3",
                "https://192.168.1.1:6969/v3",
                "https://169.254.169.254/latest/meta-data/",
                "https://localhost:6969/v3",
                "https://localhost.:6969/v3",
                "https://sub.localhost.:6969/v3",
                "https://[::1]:6969/v3",
                "https://[::]:6969/v3",
                "https://[fc00::1]:6969/v3",
                "https://[fd12::1]:6969/v3",
                "https://[fe80::1]:6969/v3",
                "https://[::ffff:127.0.0.1]:6969/v3",
                "https://[::ffff:0.1.2.3]:6969/v3",
                "https://[::ffff:169.254.169.254]/v3",
                "https://[::ffff:192.168.1.1]:6969/v3",
            ] {
                let target = reqwest::Url::parse(local).unwrap();
                assert!(
                    RemoteV3AnisetteProvider::is_disallowed_redirect(
                        &target,
                        std::slice::from_ref(&https_remote),
                    )
                    .is_some(),
                    "HTTPS remote -> {local} should be rejected"
                );
            }
            for target in [&http_local, &http_lan] {
                assert!(
                    RemoteV3AnisetteProvider::is_disallowed_redirect(
                        target,
                        std::slice::from_ref(&http_remote),
                    )
                    .is_some(),
                    "HTTP remote -> {target} should be rejected"
                );
            }

            // Allowed cases: HTTPS -> HTTPS remote, HTTP -> HTTPS upgrade, local/LAN -> local/LAN.
            assert!(
                RemoteV3AnisetteProvider::is_disallowed_redirect(
                    &https_other,
                    std::slice::from_ref(&https_remote),
                )
                .is_none()
            );
            assert!(
                RemoteV3AnisetteProvider::is_disallowed_redirect(
                    &https_remote,
                    std::slice::from_ref(&http_remote),
                )
                .is_none()
            );
            assert!(
                RemoteV3AnisetteProvider::is_disallowed_redirect(
                    &http_local,
                    std::slice::from_ref(&http_local),
                )
                .is_none()
            );
            assert!(
                RemoteV3AnisetteProvider::is_disallowed_redirect(
                    &https_local,
                    std::slice::from_ref(&https_local),
                )
                .is_none()
            );
            assert!(
                RemoteV3AnisetteProvider::is_disallowed_redirect(
                    &http_lan,
                    std::slice::from_ref(&http_lan),
                )
                .is_none()
            );
        }

        #[test]
        fn http_client_allows_five_redirects_and_errors_on_sixth() {
            let _ = rustls::crypto::ring::default_provider().install_default();
            block_on(async {
                async fn run_redirect_chain(redirect_count: usize) -> (Result<u16, String>, usize) {
                    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                    let addr = listener.local_addr().unwrap();
                    let hits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
                    let hits_server = Arc::clone(&hits);

                    let server = tokio::spawn(async move {
                        loop {
                            let Ok((mut stream, _)) = listener.accept().await else {
                                break;
                            };
                            let hop = hits_server.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                            let mut buf = [0u8; 1024];
                            let _ = stream.read(&mut buf).await;
                            let resp = if hop < redirect_count {
                                format!(
                                    "HTTP/1.1 302 Found\r\nLocation: http://{addr}/hop/{}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                                    hop + 1
                                )
                            } else {
                                "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                                    .to_string()
                            };
                            let _ = stream.write_all(resp.as_bytes()).await;
                            let _ = stream.shutdown().await;
                        }
                    });

                    let client = RemoteV3AnisetteProvider::build_reqwest_client(None).unwrap();
                    let result = client
                        .get(format!("http://{addr}/hop/0"))
                        .send()
                        .await
                        .map(|r| r.status().as_u16())
                        .map_err(|e| format!("{e:?}"));
                    server.abort();
                    (result, hits.load(std::sync::atomic::Ordering::SeqCst))
                }

                // 5 redirects (6 total HTTP requests, ending in 200 OK) must succeed.
                let (ok_res, ok_hits) = run_redirect_chain(5).await;
                assert_eq!(ok_res.unwrap(), 200);
                assert_eq!(ok_hits, 6);

                // A 6th redirect must fail with an explicit redirect-limit error.
                let (err_res, err_hits) = run_redirect_chain(6).await;
                let err = err_res.unwrap_err();
                assert_eq!(err_hits, 6);
                assert!(
                    err.contains("too many redirects"),
                    "expected redirect limit error, got: {err}"
                );
            });
        }

        #[test]
        fn commit_and_close_commits_state_even_when_close_stalls_or_errors() {
            block_on(async {
                use std::future::Future;

                // Prove commit-before-close ordering at the poll level: poll once until close_fut
                // is pending, drop the future before the timeout can finish, and confirm adi_pb is
                // already stored. Moving the assignment after close_fut would fail this assertion.
                let mut ordering_state = AnisetteState::new();
                {
                    let mut fut = std::pin::pin!(RemoteV3AnisetteProvider::commit_and_close(
                        &mut ordering_state,
                        vec![9, 10, 11, 12],
                        Duration::from_secs(60),
                        std::future::pending::<Result<(), Report>>(),
                    ));
                    let mut cx = std::task::Context::from_waker(std::task::Waker::noop());
                    assert!(matches!(
                        fut.as_mut().poll(&mut cx),
                        std::task::Poll::Pending
                    ));
                }
                assert_eq!(
                    ordering_state.adi_pb.as_deref(),
                    Some(&[9u8, 10, 11, 12][..])
                );

                let mut stalled_state = AnisetteState::new();
                let start = tokio::time::Instant::now();
                RemoteV3AnisetteProvider::commit_and_close(
                    &mut stalled_state,
                    vec![1, 2, 3, 4],
                    Duration::from_millis(50),
                    std::future::pending::<Result<(), Report>>(),
                )
                .await;
                assert!(
                    start.elapsed() >= Duration::from_millis(40),
                    "pending close future should hit the close timeout"
                );
                assert_eq!(stalled_state.adi_pb.as_deref(), Some(&[1u8, 2, 3, 4][..]));

                let mut errored_state = AnisetteState::new();
                RemoteV3AnisetteProvider::commit_and_close(
                    &mut errored_state,
                    vec![5, 6, 7, 8],
                    Duration::from_secs(1),
                    async { Err(report!("close failed")) },
                )
                .await;
                assert_eq!(errored_state.adi_pb.as_deref(), Some(&[5u8, 6, 7, 8][..]));
            });
        }

        #[test]
        fn provisioning_completes_full_exchange_with_interleaved_ping_and_commits_state() {
            block_on(async {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let addr = listener.local_addr().unwrap();

                let mut state = AnisetteState {
                    keychain_identifier: [0x42; 16],
                    adi_pb: None,
                };
                let expected_identifier = BASE64_STANDARD.encode(state.keychain_identifier);

                let server = tokio::spawn(async move {
                    let (tcp, _) = listener.accept().await.unwrap();
                    let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();

                    // Interleave a Ping and verify the client responds with a matching Pong.
                    ws.send(Message::Ping(b"ping-1".as_slice().into()))
                        .await
                        .unwrap();
                    ws.send(Message::Text(
                        serde_json::json!({ "result": "GiveIdentifier" })
                            .to_string()
                            .into(),
                    ))
                    .await
                    .unwrap();

                    let mut saw_pong = false;
                    let id_msg = loop {
                        match ws.next().await.unwrap().unwrap() {
                            Message::Pong(p) => {
                                assert_eq!(p.as_ref(), b"ping-1");
                                saw_pong = true;
                            }
                            Message::Text(t) => break t,
                            other => panic!("unexpected client frame: {other:?}"),
                        }
                    };
                    assert!(saw_pong, "client should flush Pong before continuing");
                    let id_json: serde_json::Value = serde_json::from_str(&id_msg).unwrap();
                    assert_eq!(id_json["identifier"], expected_identifier);

                    ws.send(Message::Text(
                        serde_json::json!({ "result": "GiveStartProvisioningData" })
                            .to_string()
                            .into(),
                    ))
                    .await
                    .unwrap();
                    let start_msg = ws.next().await.unwrap().unwrap().into_text().unwrap();
                    let start_json: serde_json::Value = serde_json::from_str(&start_msg).unwrap();
                    assert_eq!(start_json["spim"], "spim-token");

                    ws.send(Message::Text(
                        serde_json::json!({
                            "result": "GiveEndProvisioningData",
                            "cpim": "cpim-token",
                        })
                        .to_string()
                        .into(),
                    ))
                    .await
                    .unwrap();
                    let end_msg = ws.next().await.unwrap().unwrap().into_text().unwrap();
                    let end_json: serde_json::Value = serde_json::from_str(&end_msg).unwrap();
                    assert_eq!(end_json["ptm"], "ptm-token");
                    assert_eq!(end_json["tk"], "tk-token");

                    ws.send(Message::Text(
                        serde_json::json!({
                            "result": "ProvisioningSuccess",
                            "adi_pb": BASE64_STANDARD.encode([1u8, 2, 3, 4]),
                        })
                        .to_string()
                        .into(),
                    ))
                    .await
                    .unwrap();

                    while ws.next().await.is_some() {}
                });

                RemoteV3AnisetteProvider::provision_with_handlers(
                    &mut state,
                    &format!("ws://{addr}/v3/provisioning_session"),
                    None,
                    Duration::from_secs(5),
                    Duration::from_millis(50),
                    || async {
                        Ok(plist!(dict {
                            "spim": "spim-token",
                        }))
                    },
                    |cpim| async move {
                        assert_eq!(cpim, "cpim-token");
                        Ok(plist!(dict {
                            "ptm": "ptm-token",
                            "tk": "tk-token",
                        }))
                    },
                )
                .await
                .unwrap();

                assert_eq!(state.adi_pb.as_deref(), Some(&[1u8, 2, 3, 4][..]));
                server.await.unwrap();
            });
        }

        #[test]
        fn provisioning_terminates_on_eof_and_close_without_committing_state() {
            block_on(async {
                for send_close_frame in [false, true] {
                    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                    let addr = listener.local_addr().unwrap();

                    let server = tokio::spawn(async move {
                        let (tcp, _) = listener.accept().await.unwrap();
                        let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
                        if send_close_frame {
                            ws.send(Message::Close(None)).await.unwrap();
                            while ws.next().await.is_some() {}
                        }
                        // Drop socket abruptly when `send_close_frame` is false.
                    });

                    let mut state = AnisetteState::new();
                    let err = RemoteV3AnisetteProvider::provision_with_handlers(
                        &mut state,
                        &format!("ws://{addr}/v3/provisioning_session"),
                        None,
                        Duration::from_secs(5),
                        Duration::from_millis(50),
                        || async { unreachable!("start handler should not run") },
                        |_| async { unreachable!("end handler should not run") },
                    )
                    .await
                    .unwrap_err();

                    assert!(state.adi_pb.is_none());
                    if send_close_frame {
                        assert!(err.to_string().contains("closed unexpectedly"), "{err}");
                    }
                    server.await.unwrap();
                }
            });
        }

        #[test]
        fn provisioning_enforces_step_cap() {
            block_on(async {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let addr = listener.local_addr().unwrap();

                let server = tokio::spawn(async move {
                    let (tcp, _) = listener.accept().await.unwrap();
                    let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
                    for _ in 0..=MAX_PROVISIONING_STEPS {
                        if ws
                            .send(Message::Text(
                                serde_json::json!({ "result": "GiveIdentifier" })
                                    .to_string()
                                    .into(),
                            ))
                            .await
                            .is_err()
                        {
                            break;
                        }
                        if ws.next().await.is_none() {
                            break;
                        }
                    }
                });

                let mut state = AnisetteState::new();
                let err = RemoteV3AnisetteProvider::provision_with_handlers(
                    &mut state,
                    &format!("ws://{addr}/v3/provisioning_session"),
                    None,
                    Duration::from_secs(5),
                    Duration::from_millis(50),
                    || async { unreachable!("start handler should not run") },
                    |_| async { unreachable!("end handler should not run") },
                )
                .await
                .unwrap_err();

                assert!(err.to_string().contains("exceeded step limit"), "{err}");
                assert!(state.adi_pb.is_none());
                server.await.unwrap();
            });
        }

        #[test]
        fn provisioning_enforces_overall_deadline() {
            block_on(async {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let addr = listener.local_addr().unwrap();
                let (release_tx, mut release_rx) = tokio::sync::oneshot::channel::<()>();

                let server = tokio::spawn(async move {
                    let tcp = match futures::future::select(
                        std::pin::pin!(listener.accept()),
                        &mut release_rx,
                    )
                    .await
                    {
                        futures::future::Either::Left((Ok((tcp, _)), _)) => tcp,
                        _ => return,
                    };
                    let Ok(_ws) = tokio_tungstenite::accept_async(tcp).await else {
                        return;
                    };
                    let _ = release_rx.await;
                });

                let mut state = AnisetteState::new();
                let err = RemoteV3AnisetteProvider::provision_with_handlers(
                    &mut state,
                    &format!("ws://{addr}/v3/provisioning_session"),
                    None,
                    Duration::from_millis(150),
                    Duration::from_millis(50),
                    || async { unreachable!("start handler should not run") },
                    |_| async { unreachable!("end handler should not run") },
                )
                .await
                .unwrap_err();

                assert!(
                    err.to_string().contains("Anisette provisioning timed out"),
                    "{err}"
                );
                assert!(state.adi_pb.is_none());
                let _ = release_tx.send(());
                server.await.unwrap();
            });
        }

        #[test]
        fn provisioning_rejects_invalid_payloads_and_scrubs_server_error_text() {
            block_on(async {
                for (text, expected, forbidden) in [
                    (
                        serde_json::json!({
                            "result": "ProvisioningSuccess",
                            "adi_pb": "!!!not-base64!!!",
                        })
                        .to_string(),
                        "Invalid symbol",
                        None,
                    ),
                    (
                        serde_json::json!({ "result": "Timeout" }).to_string(),
                        "Anisette provisioning timed out",
                        None,
                    ),
                    (
                        serde_json::json!({ "result": "InvalidIdentifier" }).to_string(),
                        "invalid identifier",
                        None,
                    ),
                    (
                        serde_json::json!({
                            "result": "StartProvisioningError",
                            "message": "server-injected-start-detail",
                        })
                        .to_string(),
                        "start provisioning error",
                        Some("server-injected-start-detail"),
                    ),
                    (
                        serde_json::json!({
                            "result": "EndProvisioningError",
                            "message": "server-injected-end-detail",
                        })
                        .to_string(),
                        "end provisioning error",
                        Some("server-injected-end-detail"),
                    ),
                    (
                        "{malformed-secret-json".to_string(),
                        "Invalid provisioning message from anisette server",
                        Some("malformed-secret-json"),
                    ),
                ] {
                    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                    let addr = listener.local_addr().unwrap();
                    let server_text = text.clone();

                    let server = tokio::spawn(async move {
                        let (tcp, _) = listener.accept().await.unwrap();
                        let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
                        ws.send(Message::Text(server_text.into())).await.unwrap();
                        let _ = ws.close(None).await;
                        while ws.next().await.is_some() {}
                    });

                    let mut state = AnisetteState::new();
                    let err = RemoteV3AnisetteProvider::provision_with_handlers(
                        &mut state,
                        &format!("ws://{addr}/v3/provisioning_session"),
                        None,
                        Duration::from_secs(5),
                        Duration::from_millis(50),
                        || async { unreachable!("start handler should not run") },
                        |_| async { unreachable!("end handler should not run") },
                    )
                    .await
                    .unwrap_err();

                    let display = err.to_string();
                    assert!(
                        display.contains(expected),
                        "expected {expected:?} in error: {display}"
                    );
                    if let Some(secret) = forbidden {
                        let rendered = format!("{err:?}");
                        assert!(
                            !rendered.contains(secret),
                            "error should not echo server detail {secret:?}: {rendered}"
                        );
                    }
                    assert!(state.adi_pb.is_none());
                    server.await.unwrap();
                }
            });
        }
    }
}

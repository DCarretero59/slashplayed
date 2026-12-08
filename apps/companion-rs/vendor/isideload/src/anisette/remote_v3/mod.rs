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
use crate::auth::grandslam::{GrandSlam, unavailable_status};
use crate::util::plist::PlistDataExtract;
use crate::util::storage::{SideloadingStorage, new_storage};

pub const DEFAULT_ANISETTE_V3_URL: &str = "https://ani.iloader.app";
pub const ANISETTE_STATE_KEY: &str = "anisette_state";
// Slashplayed: provisioning runs one get_state may start when GrandSlam is unavailable (get_state).
const PROVISION_RUNS: u32 = 3;

pub struct RemoteV3AnisetteProvider {
    pub state: Option<AnisetteState>,
    url: String,
    storage: Box<dyn SideloadingStorage>,
    serial_number: String,
    client: reqwest_middleware::ClientWithMiddleware,
    websocket_proxy: Option<String>,
    client_info_override: Option<AnisetteClientInfo>,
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
        })
    }

    pub fn set_websocket_proxy(mut self, websocket_proxy: Option<String>) -> Result<Self, Report> {
        self.websocket_proxy = websocket_proxy;
        self.client = Self::build_reqwest_client(self.websocket_proxy.clone())?;
        Ok(self)
    }

    #[cfg(not(feature = "wasm"))]
    fn is_local_or_unspecified_host(url: &reqwest::Url) -> bool {
        let Some(raw) = url.host_str() else {
            return true;
        };
        let lower = raw.to_ascii_lowercase();
        let host = lower.trim_end_matches('.');
        if host.is_empty() || host.contains('%') || host == "localhost" || host.ends_with(".localhost") {
            return true;
        }
        if let Ok(ip) = host.trim_matches(['[', ']']).parse::<std::net::IpAddr>() {
            let canonical = ip.to_canonical();
            let is_zero_net = matches!(canonical, std::net::IpAddr::V4(v4) if v4.octets()[0] == 0);
            if canonical.is_loopback() || canonical.is_unspecified() || is_zero_net {
                return true;
            }
        }
        false
    }

    #[cfg(not(feature = "wasm"))]
    fn is_disallowed_redirect(next: &reqwest::Url, previous: &[reqwest::Url]) -> Option<&'static str> {
        let was_https = previous.iter().any(|u| u.scheme() == "https");
        if was_https && next.scheme() != "https" {
            return Some("refusing HTTPS-to-HTTP redirect for anisette server");
        }
        if was_https
            && previous.iter().any(|u| !Self::is_local_or_unspecified_host(u))
            && Self::is_local_or_unspecified_host(next)
        {
            return Some("refusing redirect to a local or loopback anisette server");
        }
        None
    }

    fn build_reqwest_client(
        websocket_proxy: Option<String>,
    ) -> Result<reqwest_middleware::ClientWithMiddleware, Report> {
        #[cfg(not(feature = "wasm"))]
        let builder = ClientBuilder::new()
            .connect_timeout(std::time::Duration::from_secs(15))
            .timeout(std::time::Duration::from_secs(30))
            .redirect(reqwest::redirect::Policy::custom(|attempt| {
                if let Some(reason) = Self::is_disallowed_redirect(attempt.url(), attempt.previous()) {
                    attempt.error(std::io::Error::new(std::io::ErrorKind::PermissionDenied, reason))
                } else if attempt.previous().len() >= 5 {
                    attempt.stop()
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
            let client = builder.build()?;

            Ok(MwClientBuilder::new(client).build())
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
            .get(format!("{}/v3/client_info", self.url))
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
            .post(format!("{}/v3/get_headers", self.url))
            .header(CONTENT_TYPE, "application/json")
            .body(body.to_string())
            .send()
            .await?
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
            loop {
                runs += 1;
                match Self::provision(state, gs, &self.url, self.websocket_proxy.as_deref()).await {
                    Ok(()) => break,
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

    async fn provisioning_headers(state: &AnisetteState) -> Result<HeaderMap, Report> {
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

        Ok(headers)
    }
    async fn provision(
        state: &mut AnisetteState,
        gs: &Arc<GrandSlam>,
        url: &str,
        proxy_url: Option<&str>,
    ) -> Result<(), Report> {
        let start_provisioning = gs.get_url("midStartProvisioning")?;
        let end_provisioning = gs.get_url("midFinishProvisioning")?;

        let base = url.trim_end_matches('/');
        let websocket_url = if base.len() >= 8 && base[..8].eq_ignore_ascii_case("https://") {
            format!("wss://{}/v3/provisioning_session", &base[8..])
        } else if base.len() >= 7 && base[..7].eq_ignore_ascii_case("http://") {
            format!("ws://{}/v3/provisioning_session", &base[7..])
        } else {
            format!("{}/v3/provisioning_session", base)
        };

        debug!("Starting provisioning at {}", websocket_url);
        // let (mut ws_stream, _) = timeout(
        //     Duration::from_secs(30),
        //     tokio_tungstenite::connect_async(&websocket_url),
        // )
        // .await
        // .map_err(|_| {
        //     report!("Timed out connecting to provisioning socket. Try a different anisette server.")
        // })
        // .context("Failed to connect to provisioning socket")?
        // .context("Failed to connect to provisioning socket")?;

        let exchange = async {
            let mut ws = AppWebSocket::connect(&websocket_url, proxy_url.as_deref())
                .await
                .context("Failed to connect to provisioning socket")?;

            debug!("Connected to provisioning socket");

            const MAX_PROVISIONING_STEPS: usize = 16;
            let mut steps = 0usize;
            loop {
                steps += 1;
                if steps > MAX_PROVISIONING_STEPS {
                    bail!("Anisette provisioning exceeded step limit");
                }
                let Some(msg) = ws.next().await else {
                    bail!("Provisioning socket closed unexpectedly");
                };
                let msg = msg?;

                let text = match msg {
                    WsMessage::Close => bail!("Provisioning socket closed unexpectedly"),
                    WsMessage::Text(t) => t,
                };

                debug!("Received provisioning message: {}", text);
                let provision_msg: ProvisioningMessage = serde_json::from_str(&text)?;

                match provision_msg {
                    ProvisioningMessage::GiveIdentifier => {
                        ws.send_text(
                            serde_json::json!({
                                "identifier": BASE64_STANDARD.encode(state.keychain_identifier),
                            })
                            .to_string()
                            .into(),
                        )
                        .await
                        .context("Failed to send identifier")?;
                    }
                    ProvisioningMessage::GiveStartProvisioningData => {
                        let body = plist!(dict {
                            "Header": {},
                            "Request": {}
                        });

                        let response = gs
                            .plist_request(
                                &start_provisioning,
                                &body,
                                Some(Self::provisioning_headers(state).await?),
                                None,
                                true,
                            )
                            .await
                            .context("Failed to send start provisioning request")?;

                        let spim = response
                            .get_str("spim")
                            .context("Start provisioning response missing spim")?;

                        ws.send_text(
                            serde_json::json!({
                                "spim": spim,
                            })
                            .to_string()
                            .into(),
                        )
                        .await
                        .context("Failed to send start provisioning data")?;
                    }
                    ProvisioningMessage::GiveEndProvisioningData { cpim } => {
                        let body = plist!(dict {
                            "Header": {},
                            "Request": {
                                "cpim": cpim,
                            }
                        });

                        let response = gs
                            .plist_request(
                                &end_provisioning,
                                &body,
                                Some(Self::provisioning_headers(state).await?),
                                None,
                                false,
                            )
                            .await
                            .context("Failed to send end provisioning request")?;

                        ws.send_text(
                            serde_json::json!({
                                "ptm": response
                                    .get_str("ptm")
                                    .context("End provisioning response missing ptm")?,
                                "tk": response
                                    .get_str("tk")
                                    .context("End provisioning response missing tk")?,
                            })
                            .to_string()
                            .into(),
                        )
                        .await
                        .context("Failed to send start provisioning data")?;
                    }
                    ProvisioningMessage::ProvisioningSuccess { adi_pb } => {
                        let decoded = BASE64_STANDARD.decode(adi_pb)?;
                        break Ok::<(Vec<u8>, AppWebSocket), Report>((decoded, ws));
                    }
                    ProvisioningMessage::Timeout => bail!("Anisette provisioning timed out"),
                    ProvisioningMessage::InvalidIdentifier => {
                        bail!("Anisette provisioning failed: invalid identifier")
                    }
                    ProvisioningMessage::StartProvisioningError { message } => {
                        return Err(
                            report!("Anisette provisioning failed: start provisioning error")
                                .attach(message),
                        );
                    }
                    ProvisioningMessage::EndProvisioningError { message } => {
                        return Err(
                            report!("Anisette provisioning failed: end provisioning error")
                                .attach(message),
                        );
                    }
                }
            }
        };

        #[cfg(not(feature = "wasm"))]
        let (decoded, mut ws) =
            tokio::time::timeout(std::time::Duration::from_secs(90), exchange)
                .await
                .map_err(|_| {
                    report!("Anisette provisioning timed out. Try a different anisette server.")
                })??;
        #[cfg(feature = "wasm")]
        let (decoded, mut ws) = exchange.await?;

        state.adi_pb = Some(decoded);
        #[cfg(not(feature = "wasm"))]
        {
            let _ = tokio::time::timeout(std::time::Duration::from_secs(2), ws.close()).await;
        }
        #[cfg(feature = "wasm")]
        {
            let _ = ws.close().await;
        }
        info!("Provisioning successful");

        Ok(())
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
    StartProvisioningError { message: String },
    EndProvisioningError { message: String },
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

#[cfg(all(test, not(feature = "wasm")))]
mod tests {
    use super::*;

    #[test]
    fn redirect_policy_blocks_https_downgrade_and_remote_to_loopback() {
        let https_remote = reqwest::Url::parse("https://mac-ani.jkcoxson.com/v3/get_headers").unwrap();
        let https_other = reqwest::Url::parse("https://ani2.example.org/v3/get_headers").unwrap();
        let http_remote = reqwest::Url::parse("http://mac-ani.jkcoxson.com/v3/get_headers").unwrap();
        let https_loopback = reqwest::Url::parse("https://127.0.0.1:6969/v3/get_headers").unwrap();
        let http_local = reqwest::Url::parse("http://127.0.0.1:6969/v3/get_headers").unwrap();

        assert!(RemoteV3AnisetteProvider::is_disallowed_redirect(&http_remote, &[https_remote.clone()]).is_some());
        assert!(RemoteV3AnisetteProvider::is_disallowed_redirect(&https_loopback, &[https_remote.clone()]).is_some());
        assert!(RemoteV3AnisetteProvider::is_disallowed_redirect(&https_other, &[https_remote]).is_none());
        assert!(RemoteV3AnisetteProvider::is_disallowed_redirect(&http_local, &[http_local.clone()]).is_none());
    }
}

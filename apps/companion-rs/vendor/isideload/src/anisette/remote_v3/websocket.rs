use futures::{SinkExt, StreamExt};
use rootcause::prelude::*;

#[cfg(not(feature = "wasm"))]
const WS_OP_TIMEOUT: tokio::time::Duration = tokio::time::Duration::from_secs(30);
// Defense-in-depth alongside the shared per-read deadline so a flood of Ping/Pong control frames
// within the timeout window cannot spin the loop.
#[cfg(not(feature = "wasm"))]
const MAX_CONSECUTIVE_CONTROL_FRAMES: usize = 16;

#[derive(Debug, PartialEq, Eq)]
pub enum WsMessage {
    Text(String),
    #[cfg(not(feature = "wasm"))]
    Close,
}

/// Rewrites a leading `https://` or `http://` scheme to `wss://` or `ws://` case-insensitively,
/// leaving any other scheme or later path/query substrings untouched.
pub(super) fn to_websocket_scheme(url: &str) -> String {
    if let Some(prefix) = url.get(..8)
        && prefix.eq_ignore_ascii_case("https://")
    {
        format!("wss://{}", &url[8..])
    } else if let Some(prefix) = url.get(..7)
        && prefix.eq_ignore_ascii_case("http://")
    {
        format!("ws://{}", &url[7..])
    } else {
        url.to_string()
    }
}

fn resolve_target_url(url: &str, proxy_url: Option<&str>) -> String {
    match proxy_url {
        Some(proxy_url) => {
            let proxied = format!("{}{}", proxy_url, urlencoding::encode(url));
            to_websocket_scheme(&proxied)
        }
        None => url.to_string(),
    }
}

pub struct AppWebSocket {
    #[cfg(not(feature = "wasm"))]
    inner: tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >,
    // Dropping WsStream initiates a non-blocking browser WebSocket close.
    #[cfg(feature = "wasm")]
    inner: ws_stream_wasm::WsStream,
}

impl AppWebSocket {
    pub async fn connect(url: &str, proxy_url: Option<&str>) -> Result<Self, Report> {
        let target_url = resolve_target_url(url, proxy_url);

        #[cfg(not(feature = "wasm"))]
        {
            use tokio::time::timeout;

            let (stream, _) = timeout(
                WS_OP_TIMEOUT,
                tokio_tungstenite::connect_async(&target_url),
            )
            .await
            .map_err(|_| {
                report!(
                    "Timed out connecting to provisioning socket. Try a different anisette server."
                )
            })??;
            Ok(Self { inner: stream })
        }
        #[cfg(feature = "wasm")]
        {
            let (_meta, stream) = ws_stream_wasm::WsMeta::connect(&target_url, None)
                .await
                .map_err(|e| report!("WS connect failed: {e:?}"))?;
            Ok(Self { inner: stream })
        }
    }

    pub async fn send_text(&mut self, text: String) -> Result<(), Report> {
        #[cfg(not(feature = "wasm"))]
        {
            use tokio::time::timeout;

            timeout(
                WS_OP_TIMEOUT,
                self.inner
                    .send(tokio_tungstenite::tungstenite::Message::Text(text.into())),
            )
            .await
            .map_err(|_| {
                report!(
                    "Timed out sending provisioning socket message. Try a different anisette server."
                )
            })??;
        }
        #[cfg(feature = "wasm")]
        self.inner
            .send(ws_stream_wasm::WsMessage::Text(text))
            .await
            .map_err(|e| report!("WS send failed: {e:?}"))?;
        Ok(())
    }

    #[cfg(not(feature = "wasm"))]
    async fn next_with_timeout(
        &mut self,
        op_timeout: tokio::time::Duration,
    ) -> Option<Result<WsMessage, Report>> {
        use tokio::time::{Instant, timeout_at};
        use tokio_tungstenite::tungstenite::Message;

        // Share one deadline across any interleaved Ping/Pong control frames so a peer
        // trickling keepalives cannot bypass the per-read timeout.
        let deadline = Instant::now() + op_timeout;
        let mut control_frames = 0usize;

        loop {
            let msg = match timeout_at(deadline, self.inner.next()).await {
                Ok(Some(Ok(msg))) => msg,
                Ok(Some(Err(err))) => return Some(Err(err.into())),
                Ok(None) => return None,
                Err(_) => {
                    return Some(Err(report!(
                        "Timed out waiting for provisioning socket message. Try a different anisette server."
                    )));
                }
            };

            match msg {
                Message::Text(t) => return Some(Ok(WsMessage::Text(t.to_string()))),
                Message::Close(_) => return Some(Ok(WsMessage::Close)),
                Message::Ping(_) | Message::Pong(_) => {
                    control_frames += 1;
                    if control_frames > MAX_CONSECUTIVE_CONTROL_FRAMES {
                        return Some(Err(report!(
                            "Provisioning socket sent too many consecutive control frames"
                        )));
                    }
                    if matches!(msg, Message::Ping(_)) {
                        // tungstenite queues the Pong reply on read; flush it promptly so
                        // servers waiting for a keepalive response do not stall.
                        match timeout_at(deadline, self.inner.flush()).await {
                            Ok(Ok(())) => {}
                            Ok(Err(err)) => return Some(Err(err.into())),
                            Err(_) => {
                                return Some(Err(report!(
                                    "Timed out responding to provisioning socket ping. Try a different anisette server."
                                )));
                            }
                        }
                    }
                }
                Message::Binary(_) | Message::Frame(_) => {
                    return Some(Err(report!(
                        "Unexpected non-text message on provisioning socket"
                    )));
                }
            }
        }
    }

    pub async fn next(&mut self) -> Option<Result<WsMessage, Report>> {
        #[cfg(not(feature = "wasm"))]
        {
            self.next_with_timeout(WS_OP_TIMEOUT).await
        }
        #[cfg(feature = "wasm")]
        {
            let msg = self.inner.next().await?;
            Some(match msg {
                ws_stream_wasm::WsMessage::Text(t) => Ok(WsMessage::Text(t)),
                ws_stream_wasm::WsMessage::Binary(_) => Err(report!(
                    "Unexpected non-text message on provisioning socket"
                )),
            })
        }
    }

    #[cfg(not(feature = "wasm"))]
    pub async fn close(&mut self) -> Result<(), Report> {
        use tokio::time::timeout;

        timeout(WS_OP_TIMEOUT, self.inner.close(None))
            .await
            .map_err(|_| {
                report!("Timed out closing provisioning socket. Try a different anisette server.")
            })??;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn to_websocket_scheme_rewrites_prefix_case_insensitively() {
        assert_eq!(
            to_websocket_scheme("https://ani.example.com"),
            "wss://ani.example.com"
        );
        assert_eq!(
            to_websocket_scheme("HTTPS://ani.example.com:8443/path"),
            "wss://ani.example.com:8443/path"
        );
        assert_eq!(
            to_websocket_scheme("HtTpS://ani.example.com/http://inner"),
            "wss://ani.example.com/http://inner"
        );
        assert_eq!(
            to_websocket_scheme("http://127.0.0.1:6969"),
            "ws://127.0.0.1:6969"
        );
        assert_eq!(
            to_websocket_scheme("HTTP://127.0.0.1:6969/https://inner"),
            "ws://127.0.0.1:6969/https://inner"
        );
        assert_eq!(
            to_websocket_scheme("wss://ani.example.com"),
            "wss://ani.example.com"
        );
        assert_eq!(
            to_websocket_scheme("ws://127.0.0.1:6969"),
            "ws://127.0.0.1:6969"
        );
        // Multibyte UTF-8 straddling byte indices 7 and 8 must never panic.
        assert_eq!(to_websocket_scheme("https:/é"), "https:/é");
        assert_eq!(to_websocket_scheme("http:/é"), "http:/é");
        assert_eq!(to_websocket_scheme("ééééé"), "ééééé");
    }

    #[test]
    fn resolve_target_url_rewrites_proxy_scheme_case_insensitively() {
        assert_eq!(
            resolve_target_url("wss://ani.example.com/v3/provisioning_session", None),
            "wss://ani.example.com/v3/provisioning_session"
        );
        assert_eq!(
            resolve_target_url(
                "wss://ani.example.com/v3/provisioning_session",
                Some("HTTPS://proxy.example.com/?url="),
            ),
            "wss://proxy.example.com/?url=wss%3A%2F%2Fani.example.com%2Fv3%2Fprovisioning_session"
        );
        assert_eq!(
            resolve_target_url(
                "wss://ani.example.com/v3/provisioning_session",
                Some("HTTP://127.0.0.1:8080/?url="),
            ),
            "ws://127.0.0.1:8080/?url=wss%3A%2F%2Fani.example.com%2Fv3%2Fprovisioning_session"
        );
    }

    #[cfg(not(feature = "wasm"))]
    mod native {
        use super::*;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;
        use tokio::time::Duration;
        use tokio_tungstenite::tungstenite::Message;

        fn block_on<F: std::future::Future>(f: F) -> F::Output {
            tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap()
                .block_on(f)
        }

        #[test]
        fn connect_non_timeout_error_is_not_labeled_as_timeout() {
            block_on(async {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let addr = listener.local_addr().unwrap();

                let server = tokio::spawn(async move {
                    let (mut tcp, _) = listener.accept().await.unwrap();
                    let mut buf = [0u8; 1024];
                    let _ = tcp.read(&mut buf).await;
                    let _ = tcp
                        .write_all(
                            b"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                        )
                        .await;
                    let _ = tcp.shutdown().await;
                });

                let err = match AppWebSocket::connect(&format!("ws://{addr}/ws"), None).await {
                    Ok(_) => panic!("expected handshake rejection"),
                    Err(err) => err.to_string(),
                };
                assert!(
                    !err.contains("Timed out"),
                    "unexpected timeout label: {err}"
                );
                server.await.unwrap();
            });
        }

        #[test]
        fn next_handles_ping_and_pong_before_text() {
            block_on(async {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let addr = listener.local_addr().unwrap();

                let server = tokio::spawn(async move {
                    let (tcp, _) = listener.accept().await.unwrap();
                    let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();

                    // Send a Ping and wait for the matching Pong before sending Text,
                    // verifying that AppWebSocket::next flushes tungstenite's Pong reply.
                    ws.send(Message::Ping(b"keepalive".as_slice().into()))
                        .await
                        .unwrap();
                    let reply = ws.next().await.unwrap().unwrap();
                    assert_eq!(reply, Message::Pong(b"keepalive".as_slice().into()));

                    // Unsolicited Pong should also be ignored cleanly.
                    ws.send(Message::Pong(b"heartbeat".as_slice().into()))
                        .await
                        .unwrap();
                    ws.send(Message::Text("{\"result\":\"GiveIdentifier\"}".into()))
                        .await
                        .unwrap();
                    let _ = ws.close(None).await;
                    while ws.next().await.is_some() {}
                });

                let mut client = AppWebSocket::connect(&format!("ws://{addr}/ws"), None)
                    .await
                    .unwrap();
                let msg = client.next().await.unwrap().unwrap();
                assert_eq!(
                    msg,
                    WsMessage::Text("{\"result\":\"GiveIdentifier\"}".to_string())
                );
                let _ = client.close().await;
                server.await.unwrap();
            });
        }

        #[test]
        fn next_shared_deadline_is_not_extended_by_trickled_pongs() {
            block_on(async {
                use std::sync::{
                    Arc,
                    atomic::{AtomicUsize, Ordering},
                };

                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let addr = listener.local_addr().unwrap();
                let (stop_tx, mut stop_rx) = tokio::sync::oneshot::channel::<()>();
                let pongs_sent = Arc::new(AtomicUsize::new(0));
                let pongs_sent_server = Arc::clone(&pongs_sent);

                // Send 5 Pongs spaced 40 ms apart followed by a Text frame at ~240 ms.
                // A resettable 150 ms per-frame timeout would receive the Text frame and return Ok;
                // a shared 150 ms deadline must time out after receiving at least 2 Pongs.
                let server = tokio::spawn(async move {
                    let tcp = match futures::future::select(
                        std::pin::pin!(listener.accept()),
                        &mut stop_rx,
                    )
                    .await
                    {
                        futures::future::Either::Left((Ok((tcp, _)), _)) => tcp,
                        _ => return,
                    };
                    let Ok(mut ws) = tokio_tungstenite::accept_async(tcp).await else {
                        return;
                    };
                    for _ in 0..5 {
                        match futures::future::select(
                            std::pin::pin!(tokio::time::sleep(Duration::from_millis(40))),
                            &mut stop_rx,
                        )
                        .await
                        {
                            futures::future::Either::Left(_) => {
                                if ws.send(Message::Pong(Vec::new().into())).await.is_err() {
                                    return;
                                }
                                pongs_sent_server.fetch_add(1, Ordering::SeqCst);
                            }
                            futures::future::Either::Right(_) => return,
                        }
                    }
                    if matches!(
                        futures::future::select(
                            std::pin::pin!(tokio::time::sleep(Duration::from_millis(40))),
                            &mut stop_rx,
                        )
                        .await,
                        futures::future::Either::Left(_)
                    ) {
                        let _ = ws.send(Message::Text("should-not-arrive".into())).await;
                    }
                });

                let mut client = AppWebSocket::connect(&format!("ws://{addr}/ws"), None)
                    .await
                    .unwrap();
                let err = client
                    .next_with_timeout(Duration::from_millis(150))
                    .await
                    .unwrap()
                    .unwrap_err()
                    .to_string();
                let _ = stop_tx.send(());
                drop(client);
                server.await.unwrap();

                assert!(
                    err.contains("Timed out waiting for provisioning socket message"),
                    "{err}"
                );
                assert!(
                    pongs_sent.load(Ordering::SeqCst) >= 2,
                    "expected multiple Pongs before shared deadline expired, saw {}",
                    pongs_sent.load(Ordering::SeqCst)
                );
            });
        }

        #[test]
        fn next_rejects_excessive_consecutive_control_frames() {
            block_on(async {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let addr = listener.local_addr().unwrap();

                let server = tokio::spawn(async move {
                    let (tcp, _) = listener.accept().await.unwrap();
                    let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
                    for _ in 0..=MAX_CONSECUTIVE_CONTROL_FRAMES {
                        if ws.send(Message::Pong(Vec::new().into())).await.is_err() {
                            break;
                        }
                    }
                    // Keep the socket open until the client disconnects.
                    while ws.next().await.is_some() {}
                });

                let mut client = AppWebSocket::connect(&format!("ws://{addr}/ws"), None)
                    .await
                    .unwrap();
                let err = client.next().await.unwrap().unwrap_err().to_string();
                assert!(err.contains("too many consecutive control frames"), "{err}");
                drop(client);
                server.await.unwrap();
            });
        }

        #[test]
        fn next_rejects_binary_frames_as_error() {
            block_on(async {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let addr = listener.local_addr().unwrap();

                let server = tokio::spawn(async move {
                    let (tcp, _) = listener.accept().await.unwrap();
                    let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
                    ws.send(Message::Binary(vec![0xde, 0xad].into()))
                        .await
                        .unwrap();
                    let _ = ws.close(None).await;
                    while ws.next().await.is_some() {}
                });

                let mut client = AppWebSocket::connect(&format!("ws://{addr}/ws"), None)
                    .await
                    .unwrap();
                let err = client.next().await.unwrap().unwrap_err().to_string();
                assert!(err.contains("Unexpected non-text message"), "{err}");
                drop(client);
                server.await.unwrap();
            });
        }

        #[test]
        fn next_returns_close_and_terminates_on_eof() {
            block_on(async {
                let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
                let addr = listener.local_addr().unwrap();

                let server = tokio::spawn(async move {
                    let (tcp, _) = listener.accept().await.unwrap();
                    let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
                    ws.send(Message::Close(None)).await.unwrap();
                    // Wait for the client's Close reply so dropping the socket does not send RST.
                    while ws.next().await.is_some() {}
                });

                let mut client = AppWebSocket::connect(&format!("ws://{addr}/ws"), None)
                    .await
                    .unwrap();
                assert_eq!(client.next().await.unwrap().unwrap(), WsMessage::Close);
                assert!(client.next().await.is_none());
                server.await.unwrap();
            });
        }
    }
}

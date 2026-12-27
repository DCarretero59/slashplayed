// The sign-in against a made-up Apple and anisette server on 127.0.0.1 (Fake): the vendored isideload's real
// requests, with GrandSlam's sent there through its proxy setting. What matters is which device identities
// Apple sees, whether the app is named, and how often it's sent anything made from the password (issues #188
// and #200).

use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
    time::Duration,
};

use futures_util::{SinkExt, StreamExt};
use isideload::auth::{apple_account::TwoFactorCallbackParams, grandslam::identity_refused};
use plist::Dictionary;
use tokio::{io::{AsyncReadExt, AsyncWriteExt}, net::{TcpListener, TcpStream}};
use tokio_tungstenite::tungstenite::Message;

use super::*;

/// What the fake GrandSlam says to an SRP init: a challenge, or an error number.
#[derive(Clone, Copy)]
enum Init {
    Challenge,
    Error(i64),
    /// The identity refused, and the anisette server failing at the next `n` it's asked to make.
    RefusedThenFailures(usize),
}

#[derive(Default)]
struct Seen {
    /// The device identity (X-Mme-Device-Id) each SRP init came with.
    inits: Vec<String>,
    /// How many SRP "complete"s came: the request that holds the password's proof.
    completes: usize,
    /// The X-Mme-Client-Info and User-Agent of every request to Apple.
    claims: HashSet<(String, String)>,
    /// How many of the next identities the anisette server fails to make (RefusedThenFailures).
    failures: usize,
    /// The serial number (X-Apple-I-SRL-NO) of each provisioning request, two for each identity made.
    serials: Vec<String>,
    /// Whether Apple refuses to provision with a serial number.
    refuses_serial: bool,
}

/// Apple and the anisette server on one port. The inits get `script`'s answers in order, the last one repeated;
/// every "complete" is told the password is wrong. The anisette server never answers a request for `silent`, if
/// that's a path.
struct Fake {
    url: String,
    seen: Arc<Mutex<Seen>>,
}

impl Fake {
    async fn start(script: &'static [Init], silent: &'static str) -> Self {
        let _ = rustls::crypto::ring::default_provider().install_default();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let seen = Arc::new(Mutex::new(Seen::default()));
        let log = seen.clone();
        tokio::spawn(async move {
            loop {
                let (socket, _) = listener.accept().await.unwrap();
                tokio::spawn(answer(socket, script, silent, log.clone()));
            }
        });
        Self { url, seen }
    }

    /// An account that signs in here as sign_in's does, and where its anisette state is kept.
    async fn account(&self) -> Result<(AppleAccount, MemoryStorage), Report> {
        let storage = MemoryStorage::default();
        let provider = RemoteV3AnisetteProvider::new(&self.url, Box::new(storage.clone()), "0".into()).unwrap();
        let account = AppleAccount::builder("x@example.invalid")
            .anisette_provider(provider.claim_server_model().await?)
            .proxy_url(Some(format!("{}/?apple=", self.url)))
            .build()
            .await?;
        Ok((account, storage))
    }
}

async fn log_in(account: &mut AppleAccount) -> Report {
    let code = |_: TwoFactorCallbackParams| async { panic!("asked for a code") };
    account.login(&crate::flow::fake::password(), code).await.expect_err("the fake never lets anyone in")
}

async fn answer(mut socket: TcpStream, script: &[Init], silent: &str, seen: Arc<Mutex<Seen>>) {
    // Peeked, since a WebSocket's handshake is tungstenite's to read. Its request comes in one piece.
    let mut start = [0; 64];
    let n = socket.peek(&mut start).await.unwrap();
    if String::from_utf8_lossy(&start[..n]).starts_with("GET /v3/provisioning_session") {
        let fails = {
            let mut seen = seen.lock().unwrap();
            let fails = seen.failures > 0;
            seen.failures -= fails as usize;
            fails
        };
        // Hung up on, as a server that's down.
        if !fails {
            provision(socket, silent == "/v3/provisioning_session").await;
        }
        return;
    }
    let mut request = Vec::new();
    let (head, body) = loop {
        if socket.read_buf(&mut request).await.unwrap() == 0 {
            return;
        }
        let Some(end) = request.windows(4).position(|w| w == b"\r\n\r\n") else { continue };
        let head = String::from_utf8_lossy(&request[..end]).to_string();
        let length = header(&head, "content-length").parse().unwrap_or(0);
        if request.len() >= end + 4 + length {
            break (head, request[end + 4..].to_vec());
        }
    };
    let path = head.lines().next().unwrap().to_string();
    if !silent.is_empty() && path.contains(silent) {
        return say_nothing().await;
    }
    let reply = if path.contains("/v3/client_info") {
        // As mac-ani.jkcoxson.com answered on 2026-12-24.
        r#"{"client_info":"<Mac15,7> <macOS;27.0;26A5378j> <com.apple.AuthKit/1 (com.apple.akd/1.0)>","user_agent":"akd/1.0 CFNetwork/811.5.4"}"#.into()
    } else if path.contains("/v3/get_headers") {
        r#"{"result":"Headers","X-Apple-I-MD-M":"m","X-Apple-I-MD":"o","X-Apple-I-MD-RINFO":"1"}"#.into()
    } else {
        seen.lock().unwrap().claims.insert((header(&head, "x-mme-client-info"), header(&head, "user-agent")));
        let named = header(&head, "x-apple-client-app-name") == "Slashplayed"
            && header(&head, "x-apple-i-client-bundle-id") == "com.strawdynamics.slashplayed";
        apple(&path, &body, named, &header(&head, "x-apple-i-srl-no"), script, &seen)
    };
    let reply = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{reply}", reply.len());
    socket.write_all(reply.as_bytes()).await.unwrap();
}

fn header(head: &str, name: &str) -> String {
    let mut lines = head.lines().filter_map(|l| l.split_once(": "));
    lines.find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| v.to_string()).unwrap_or_default()
}

fn apple(path: &str, body: &[u8], named: bool, serial: &str, script: &[Init], seen: &Mutex<Seen>) -> String {
    let dict = |pairs: Vec<(&str, plist::Value)>| pairs.into_iter().map(|(k, v)| (k.to_string(), v)).collect::<Dictionary>();
    let error = |code: i64| dict(vec![("Status", dict(vec![("ec", code.into()), ("em", "No.".into())]).into())]);
    let reply = if path.contains("lookup") {
        let urls = ["gsService", "midStartProvisioning", "midFinishProvisioning"];
        let urls = urls.map(|u| (u, format!("https://gsa.apple.com/{u}").into()));
        dict(vec![("urls", dict(urls.to_vec()).into())])
    } else {
        let provisioning = path.contains("Provisioning");
        let refused = {
            let mut seen = seen.lock().unwrap();
            if provisioning {
                seen.serials.push(serial.into());
            }
            provisioning && seen.refuses_serial && !serial.is_empty()
        };
        let response = if refused {
            error(-1)
        } else if path.contains("midStartProvisioning") {
            dict(vec![("spim", "spim".into())])
        } else if path.contains("midFinishProvisioning") {
            dict(vec![("ptm", "ptm".into()), ("tk", "tk".into())])
        } else {
            let request: Dictionary = plist::from_bytes(body).unwrap();
            let request = request["Request"].as_dictionary().unwrap();
            let mut seen = seen.lock().unwrap();
            // As Apple has answered an SRP exchange that names no app since 2026-12-25, whatever the account.
            if !named {
                error(-20970)
            } else if request["o"].as_string() == Some("init") {
                let device = request["cpd"].as_dictionary().unwrap()["X-Mme-Device-Id"].as_string().unwrap();
                seen.inits.push(device.to_string());
                match script[(seen.inits.len() - 1).min(script.len() - 1)] {
                    Init::Error(code) => error(code),
                    Init::RefusedThenFailures(n) => {
                        seen.failures = n;
                        error(-29004)
                    }
                    // Any B will do, as no "complete" is ever accepted.
                    Init::Challenge => dict(vec![
                        ("s", plist::Value::Data(vec![1; 16])),
                        ("B", plist::Value::Data(vec![2; 256])),
                        ("i", 10.into()),
                        ("c", "c".into()),
                        ("sp", "s2k".into()),
                    ]),
                }
            } else {
                seen.completes += 1;
                error(-22406)
            }
        };
        dict(vec![("Response", response.into())])
    };
    let mut out = Vec::new();
    plist::to_writer_xml(&mut out, &reply).unwrap();
    String::from_utf8(out).unwrap()
}

/// Holds a connection open. From here nothing is left to happen but the client's own timer, which paused time
/// runs at once.
async fn say_nothing() {
    // Time for the client to read a WebSocket's handshake: paused before that, the timer run is its connect's.
    tokio::time::sleep(Duration::from_millis(100)).await;
    tokio::time::pause();
    std::future::pending().await
}

/// The anisette server's side of making an identity.
async fn provision(socket: TcpStream, silent: bool) {
    let mut ws = tokio_tungstenite::accept_async(socket).await.unwrap();
    if silent {
        return say_nothing().await;
    }
    for ask in [
        r#"{"result":"GiveIdentifier"}"#,
        r#"{"result":"GiveStartProvisioningData"}"#,
        r#"{"result":"GiveEndProvisioningData","cpim":"cpim"}"#,
    ] {
        ws.send(Message::text(ask)).await.unwrap();
        ws.next().await.unwrap().unwrap();
    }
    ws.send(Message::text(r#"{"result":"ProvisioningSuccess","adi_pb":"AAAA"}"#)).await.unwrap();
    let _ = ws.next().await;
}

/// An identity Apple refuses is replaced, saying so each time, and the one it takes is the one that's kept (the
/// device's renewals need it). The wrong password that follows is sent once.
#[tokio::test]
async fn a_refused_identity_is_replaced() {
    let fake = Fake::start(&[Init::Error(-29004), Init::Error(-29004), Init::Challenge], "").await;
    let (mut account, storage) = fake.account().await.unwrap();
    let said = Arc::new(Mutex::new(Vec::new()));
    let log = said.clone();
    account.grandslam_client.set_on_busy(Some(Arc::new(move |why| log.lock().unwrap().push(why))));
    let e = log_in(&mut account).await;
    assert!(!identity_refused(&e), "{e}");
    assert!(sign_in_error(e).to_string().contains("Apple didn't accept the sign-in"));

    let seen = fake.seen.lock().unwrap();
    assert_eq!(seen.inits.iter().collect::<HashSet<_>>().len(), 3, "{:?}", seen.inits);
    assert_eq!((seen.inits.len(), seen.completes), (3, 1));
    assert_eq!(*said.lock().unwrap(), [Busy::NewIdentity(2), Busy::NewIdentity(3)]);
    let state: Dictionary = plist::from_bytes(&storage.retrieve_data(ANISETTE_STATE_KEY).unwrap().unwrap()).unwrap();
    assert_eq!(hex::encode(state["keychain_identifier"].as_data().unwrap()), seen.inits[2].replace('-', ""));
    // Every request claimed the server's own Mac, as GrandSlam takes it.
    let claim = ("<Mac15,7> <Mac OS X;27.0;26A5378j> <com.apple.AuthKit/1 (com.apple.akd/1.0)>", "akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0");
    assert_eq!(seen.claims, HashSet::from([(claim.0.to_string(), claim.1.to_string())]));
}

/// It gives up after sixty identities, never having sent anything made from the password, and says what happened.
/// The third on are made without a serial number, in case that's what Apple refuses.
#[tokio::test]
async fn sixty_refused_identities_end_the_sign_in() {
    let fake = Fake::start(&[Init::Error(-29004)], "").await;
    let e = log_in(&mut fake.account().await.unwrap().0).await;
    let said = sign_in_error(e).to_string();
    assert!(said.contains(REFUSED), "{said}");
    let seen = fake.seen.lock().unwrap();
    assert_eq!(seen.inits.iter().collect::<HashSet<_>>().len(), 60);
    assert_eq!((seen.inits.len(), seen.completes), (60, 0));
    let serials: Vec<_> = seen.serials.chunks(2).collect();
    assert_eq!(serials.len(), 60);
    assert!(serials[..2].iter().all(|s| *s == ["C02000000000"; 2]), "{serials:?}");
    assert!(serials[2..].iter().all(|s| *s == [""; 2]), "{serials:?}");
}

/// When Apple refuses to provision with the serial number, the identity is made without it, in the same try.
#[tokio::test]
async fn a_refused_serial_number_is_left_out() {
    let fake = Fake::start(&[Init::Challenge], "").await;
    fake.seen.lock().unwrap().refuses_serial = true;
    log_in(&mut fake.account().await.unwrap().0).await;
    let seen = fake.seen.lock().unwrap();
    assert_eq!(seen.serials, ["C02000000000", "", ""]);
    assert_eq!((seen.inits.len(), seen.completes), (1, 1));
}

/// An anisette server that fails to make an identity is asked again, but not a third time in a row.
#[tokio::test]
async fn a_failing_anisette_server_is_asked_again() {
    let fake = Fake::start(&[Init::RefusedThenFailures(2), Init::RefusedThenFailures(2), Init::Challenge], "").await;
    log_in(&mut fake.account().await.unwrap().0).await;
    let seen = |fake: &Fake| { let s = fake.seen.lock().unwrap(); (s.inits.len(), s.completes) };
    assert_eq!(seen(&fake), (3, 1));

    let fake = Fake::start(&[Init::RefusedThenFailures(3), Init::Challenge], "").await;
    let e = log_in(&mut fake.account().await.unwrap().0).await;
    assert!(!identity_refused(&e), "{e}");
    assert_eq!(seen(&fake), (1, 0));
}

/// Apple's -20970 comes before the password: it's final, and the person isn't told their password is wrong.
#[tokio::test]
async fn an_unknown_account_does_not_blame_the_password() {
    let fake = Fake::start(&[Init::Error(-20970)], "").await;
    let said = sign_in_error(log_in(&mut fake.account().await.unwrap().0).await).to_string();
    assert!(said.contains(UNKNOWN), "{said}");
    assert_eq!(fake.seen.lock().unwrap().inits.len(), 1);
}

/// Any other refusal is final, and so is this one once Apple has accepted the password: the 2FA code was typed
/// for that identity.
#[tokio::test]
async fn only_a_refused_identity_before_the_password_is_replaced() {
    let fake = Fake::start(&[Init::Error(-20101)], "").await;
    log_in(&mut fake.account().await.unwrap().0).await;
    assert_eq!(fake.seen.lock().unwrap().inits.len(), 1);

    let fake = Fake::start(&[Init::Error(-29004)], "").await;
    let (mut account, _) = fake.account().await.unwrap();
    account.spd = Some(Dictionary::new());
    assert!(identity_refused(&log_in(&mut account).await));
    assert_eq!(fake.seen.lock().unwrap().inits.len(), 1);
}

/// An anisette server that takes a request and then says nothing ends the sign-in, whichever request it is.
#[tokio::test]
async fn a_silent_anisette_server_ends_the_sign_in() {
    for silent in ["/v3/client_info", "/v3/provisioning_session", "/v3/get_headers"] {
        let fake = Fake::start(&[Init::Challenge], silent).await;
        let sign_in = async {
            match fake.account().await {
                Ok((mut account, _)) => log_in(&mut account).await,
                Err(e) => e,
            }
        };
        let e = tokio::time::timeout(Duration::from_secs(600), sign_in).await.unwrap_or_else(|_| panic!("it hung at {silent}"));
        assert!(e.to_string().contains("anisette server"), "{silent}: {e}");
        assert_eq!(fake.seen.lock().unwrap().inits.len(), 0);
        tokio::time::resume();
    }
}

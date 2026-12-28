// Downloads against a made-up server on 127.0.0.1 that drops, stalls, turns away, and lies as it's told; never
// the real ones.

use std::sync::{Arc, Mutex};

use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};

use super::*;

/// What the server does with one request.
#[derive(Clone)]
pub enum Reply {
    File(File),
    /// A status line's end ("503 Service Unavailable") and more headers, each with its CRLF.
    Status(&'static str, String),
    /// Nothing, and the connection stays open.
    Silence,
}

#[derive(Clone)]
pub struct File {
    data: Vec<u8>,
    etag: Option<&'static str>,
    /// Bytes of body before it hangs up, if that's short of the whole.
    cut: usize,
    /// At the cut it says nothing more, rather than hang up.
    stalls: bool,
    /// Whether it heeds Range, and If-Range.
    ranges: bool,
    if_range: bool,
    /// Whether it says how long the body is.
    length: bool,
    /// How far from the byte asked for a range starts, and says it does.
    skew: usize,
}

impl Reply {
    pub fn file(data: &[u8]) -> File {
        File { data: data.to_vec(), etag: Some("\"a\""), cut: usize::MAX, stalls: false, ranges: true, if_range: true, length: true, skew: 0 }
    }
    pub fn status(line: &'static str, headers: &str) -> Reply {
        Reply::Status(line, headers.into())
    }
}

impl From<File> for Reply {
    fn from(f: File) -> Reply {
        Reply::File(f)
    }
}

impl File {
    pub fn cut_at(self, cut: usize) -> Self {
        Self { cut, ..self }
    }
    /// From a server that knows nothing of ranges.
    pub fn whole_only(self) -> Self {
        Self { ranges: false, etag: None, ..self }
    }
}

/// What a request asked for: its Range and If-Range.
type Asked = (Option<String>, Option<String>);

pub struct Server {
    pub url: String,
    seen: Arc<Mutex<Vec<Asked>>>,
}

impl Server {
    /// Answers with `script` in order, the last one repeated.
    pub async fn start(script: Vec<impl Into<Reply>>) -> Self {
        let script: Vec<Reply> = script.into_iter().map(Into::into).collect();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/file", listener.local_addr().unwrap());
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        tokio::spawn(async move {
            while let Ok((s, _)) = listener.accept().await {
                tokio::spawn(answer(s, script.clone(), log.clone()));
            }
        });
        Self { url, seen }
    }

    pub fn requests(&self) -> Vec<Asked> {
        self.seen.lock().unwrap().clone()
    }
}

/// One request a connection: every answer closes it.
async fn answer(mut s: TcpStream, script: Vec<Reply>, log: Arc<Mutex<Vec<Asked>>>) {
    let (mut request, mut b) = (Vec::new(), [0u8; 2048]);
    while !request.windows(4).any(|w| w == b"\r\n\r\n") {
        match s.read(&mut b).await {
            Ok(n) if n > 0 => request.extend_from_slice(&b[..n]),
            _ => return,
        }
    }
    let request = String::from_utf8_lossy(&request).to_string();
    let header = |name: &str| request.lines().find_map(|l| l.split_once(": ").filter(|(n, _)| n.eq_ignore_ascii_case(name)).map(|(_, v)| v.to_string()));
    let (range, if_range) = (header("range"), header("if-range"));
    let reply = {
        let mut log = log.lock().unwrap();
        log.push((range.clone(), if_range.clone()));
        script[(log.len() - 1).min(script.len() - 1)].clone()
    };
    let f = match reply {
        Reply::Silence => return std::future::pending().await,
        Reply::Status(line, headers) => {
            let _ = s.write_all(format!("HTTP/1.1 {line}\r\ncontent-length: 0\r\nconnection: close\r\n{headers}\r\n").as_bytes()).await;
            return;
        }
        Reply::File(f) => f,
    };
    let changed = f.if_range && if_range.is_some_and(|v| Some(v.as_str()) != f.etag);
    let from = range.filter(|_| f.ranges && !changed).map(|r| r["bytes=".len()..].trim_end_matches('-').parse::<usize>().unwrap() + f.skew);
    let body = &f.data[from.unwrap_or(0)..];
    let mut head = match from {
        Some(n) => format!("HTTP/1.1 206 Partial Content\r\ncontent-range: bytes {n}-{}/{}\r\n", f.data.len() - 1, f.data.len()),
        None => "HTTP/1.1 200 OK\r\n".into(),
    };
    if let Some(etag) = f.etag {
        head += &format!("etag: {etag}\r\n");
    }
    if f.length {
        head += &format!("content-length: {}\r\n", body.len());
    }
    let _ = s.write_all(format!("{head}connection: close\r\n\r\n").as_bytes()).await;
    let _ = s.write_all(&body[..f.cut.min(body.len())]).await;
    let _ = s.flush().await;
    if f.stalls {
        std::future::pending::<()>().await;
    }
}

/// Downloads for a test's server: POLICY's counts, with waits a hundredth as long, and timeouts a slow CI machine
/// doesn't reach by itself.
pub fn quick() -> Downloads {
    let _ = rustls::crypto::ring::default_provider().install_default();
    Downloads::with(Policy {
        connect: Duration::from_secs(5),
        stall: Duration::from_secs(5),
        first_wait: Duration::from_millis(5),
        longest_wait: Duration::from_millis(40),
        retry_after: Duration::from_secs(2),
        ..POLICY
    })
}

/// quick, for a server that goes silent: its timeouts are the test.
fn hasty() -> Downloads {
    let mut d = quick();
    (d.policy.connect, d.policy.stall, d.policy.patience) = (Duration::from_millis(400), Duration::from_millis(400), Duration::from_secs(1));
    d
}

/// Bytes with no short period, so a piece in the wrong place shows.
fn bytes(n: usize, seed: u32) -> Vec<u8> {
    let mut x = seed;
    (0..n)
        .map(|_| {
            x = x.wrapping_mul(1_103_515_245).wrapping_add(12345);
            (x >> 16) as u8
        })
        .collect()
}

const MB: usize = 1 << 20;
const LIMIT: Size = Size::AtMost(4 * MB);

async fn failure(server: &Server, size: Size) -> String {
    quick().get(&server.url, size).await.unwrap_err()
}

/// A link that drops every 300 KB: each try goes on from where the last stopped, and only if it's the same file.
#[tokio::test]
async fn a_dropped_download_goes_on() {
    let data = bytes(MB, 1);
    let server = Server::start(vec![Reply::file(&data).cut_at(300_000)]).await;
    assert!(quick().get(&server.url, LIMIT).await.unwrap() == data);
    let requests = server.requests();
    assert_eq!(requests.len(), 4);
    assert_eq!(requests[0], (None, None));
    for (i, (range, if_range)) in requests.iter().enumerate().skip(1) {
        assert_eq!(range.as_deref(), Some(format!("bytes={}-", i * 300_000).as_str()));
        assert_eq!(if_range.as_deref(), Some("\"a\""));
    }
}

/// A drop that got further goes on at once, and as many of them as the file takes: idle_tries counts only those
/// that brought nothing.
#[tokio::test]
async fn progress_starts_the_count_again() {
    let data = bytes(MB, 2);
    let server = Server::start(vec![Reply::file(&data).cut_at(70_000)]).await;
    assert!(quick().get(&server.url, LIMIT).await.unwrap() == data);
    assert!(server.requests().len() as u32 > POLICY.idle_tries, "{}", server.requests().len());
}

#[tokio::test]
async fn a_stalled_download_goes_on() {
    let data = bytes(MB, 3);
    let stalls = File { stalls: true, ..Reply::file(&data).cut_at(500_000) };
    let server = Server::start(vec![stalls, Reply::file(&data)]).await;
    assert!(hasty().get(&server.url, LIMIT).await.unwrap() == data);
    assert_eq!(server.requests().len(), 2);
}

/// A server that doesn't do ranges sends the whole file: it replaces what was here. When it also drops every
/// time, nothing gets further, and the download ends.
#[tokio::test]
async fn a_server_without_ranges_starts_over() {
    let data = bytes(MB, 4);
    let plain = File { ranges: false, ..Reply::file(&data) };
    let server = Server::start(vec![plain.clone().cut_at(300_000), plain.clone()]).await;
    assert!(quick().get(&server.url, LIMIT).await.unwrap() == data);

    let server = Server::start(vec![plain.cut_at(300_000)]).await;
    let e = failure(&server, LIMIT).await;
    assert!(e.contains("gave up after 11 tries") && e.contains("of 1048576 bytes here"), "{e}");
}

/// A file that changed between tries is taken whole, never as the start of one and the end of the other: with
/// If-Range the server sends it whole, and one that ignores If-Range shows its new ETag, or none.
#[tokio::test]
async fn a_changed_file_is_never_mixed() {
    let (old, new) = (bytes(MB, 5), bytes(MB, 6));
    for (etag, if_range) in [(Some("\"b\""), true), (Some("\"b\""), false), (None, false)] {
        let changed = File { etag, if_range, ..Reply::file(&new) };
        let server = Server::start(vec![Reply::file(&old).cut_at(300_000), changed]).await;
        assert!(quick().get(&server.url, LIMIT).await.unwrap() == new, "{etag:?}, if_range={if_range}");
        assert_eq!(server.requests().len(), if if_range { 2 } else { 3 });
    }
    // With a weak ETag, or none, nobody can say it's the same file (here it isn't, though its length is and the
    // weak ETag didn't change): no range is asked for, and it starts over.
    for etag in [Some("W/\"a\""), None] {
        let file = |data: &[u8]| File { etag, ..Reply::file(data) };
        let server = Server::start(vec![file(&old).cut_at(300_000), file(&new)]).await;
        assert!(quick().get(&server.url, LIMIT).await.unwrap() == new, "{etag:?}");
        assert_eq!(server.requests(), [(None, None), (None, None)]);
    }
}

/// A range the server refuses (416), or answers from the wrong byte, isn't asked for again.
#[tokio::test]
async fn a_wrong_range_starts_over() {
    let data = bytes(MB, 7);
    let cut = || Reply::from(Reply::file(&data).cut_at(300_000));
    for wrong in [
        Reply::status("416 Range Not Satisfiable", "content-range: bytes */1048576\r\n"),
        File { skew: 10, ..Reply::file(&data) }.into(),
        Reply::status("206 Partial Content", ""),
        Reply::status("206 Partial Content", "content-range: bytes 0-1/999\r\n"),
    ] {
        let server = Server::start(vec![cut(), wrong, cut(), Reply::file(&data).into()]).await;
        assert!(quick().get(&server.url, LIMIT).await.unwrap() == data);
        let asked: Vec<bool> = server.requests().iter().map(|(range, _)| range.is_some()).collect();
        assert_eq!(asked, [false, true, false, false]);
    }
}

/// A body cut off with no length given ends as a whole one does. Against a pinned size it goes on; without one
/// it's what came, for the caller's hash to refuse.
#[tokio::test]
async fn a_body_cut_off_without_an_error() {
    let data = bytes(MB, 8);
    let short = File { length: false, ..Reply::file(&data).cut_at(300_000) };
    let server = Server::start(vec![short.clone(), Reply::file(&data)]).await;
    assert!(quick().get(&server.url, Size::Exactly(MB)).await.unwrap() == data);
    assert_eq!(server.requests().len(), 2);
    let server = Server::start(vec![short, Reply::file(&data)]).await;
    assert!(quick().get(&server.url, LIMIT).await.unwrap() == data[..300_000]);
}

/// A server that's busy is asked again, a few times; an answer that won't change isn't.
#[tokio::test]
async fn which_statuses_are_asked_again() {
    for busy in ["500 Oops", "502 Bad Gateway", "503 Service Unavailable", "504 Gateway Timeout", "429 Too Many Requests", "408 Request Timeout"] {
        let server = Server::start(vec![Reply::status(busy, ""), Reply::status(busy, ""), Reply::file(b"abc").into()]).await;
        assert_eq!(quick().get(&server.url, LIMIT).await.unwrap(), b"abc", "{busy}");
    }
    let server = Server::start(vec![Reply::status("503 Service Unavailable", "")]).await;
    let e = failure(&server, LIMIT).await;
    assert!(e.contains("HTTP 503") && e.contains("gave up after 10 tries"), "{e}");
    assert_eq!(server.requests().len(), 10);
    for lasting in ["400 Bad Request", "401 Unauthorized", "403 Forbidden", "404 Not Found", "410 Gone", "204 No Content"] {
        let server = Server::start(vec![Reply::status(lasting, ""), Reply::file(b"abc").into()]).await;
        let e = failure(&server, LIMIT).await;
        assert!(e.contains(&lasting[..3]), "{lasting}: {e}");
        assert_eq!(server.requests().len(), 1, "{lasting}");
    }
}

#[tokio::test]
async fn retry_after_is_heeded_up_to_a_point() {
    let busy = |after: &str| Reply::status("503 Service Unavailable", &format!("retry-after: {after}\r\n"));
    let server = Server::start(vec![busy("1"), Reply::file(b"abc").into()]).await;
    let start = Instant::now();
    assert_eq!(quick().get(&server.url, LIMIT).await.unwrap(), b"abc");
    assert!(start.elapsed() >= Duration::from_secs(1), "{:?}", start.elapsed());

    let server = Server::start(vec![busy("3600")]).await;
    let e = failure(&server, LIMIT).await;
    assert!(e.contains("HTTP 503") && e.contains("asked for 3600 s"), "{e}");
    assert_eq!(server.requests().len(), 1);

    // Its date form, or nonsense: the backoff's own wait.
    let server = Server::start(vec![busy("Fri, 31 Dec 1999 23:59:59 GMT"), busy("-1"), Reply::file(b"abc").into()]).await;
    assert_eq!(quick().get(&server.url, LIMIT).await.unwrap(), b"abc");
}

/// A server that takes the connection and never answers, and one that isn't there: both end, in bounded time,
/// and say which it was.
#[tokio::test]
async fn a_dead_server_ends_the_download() {
    let server = Server::start(vec![Reply::Silence]).await;
    let start = Instant::now();
    let e = hasty().get(&server.url, LIMIT).await.unwrap_err();
    assert!(e.contains("timed out"), "{e}");
    // Its patience (1 s), and one more stall, with room for a slow machine.
    assert!(start.elapsed() < Duration::from_secs(5), "{:?}", start.elapsed());

    let gone = TcpListener::bind("127.0.0.1:0").await.unwrap().local_addr().unwrap();
    let e = quick().get(&format!("http://{gone}/file"), LIMIT).await.unwrap_err();
    assert!(e.contains("couldn't connect: ") && e.contains("gave up after"), "{e}");
}

/// Getting further each time doesn't keep it going for good.
#[tokio::test]
async fn a_link_that_keeps_dropping_ends_in_time() {
    let server = Server::start(vec![Reply::file(&bytes(MB, 11)).cut_at(70_000)]).await;
    let mut downloads = quick();
    downloads.policy.longest = Duration::ZERO;
    let e = downloads.get(&server.url, LIMIT).await.unwrap_err();
    assert!(e.contains("gave up after 1 try, with 70000 of 1048576 bytes here"), "{e}");
}

/// A redirect that goes round in circles is an answer that won't change.
#[tokio::test]
async fn a_redirect_loop_ends_at_once() {
    let server = Server::start(vec![Reply::status("302 Found", "location: /file\r\n")]).await;
    let e = failure(&server, LIMIT).await;
    assert!(!e.contains("gave up"), "{e}");
    assert_eq!(server.requests().len(), 11, "reqwest's ten redirects, once");
}

/// Stopping the run (its future dropped) stops the tries too.
#[tokio::test]
async fn a_cancelled_download_asks_no_more() {
    let server = Server::start(vec![Reply::status("503 Service Unavailable", "retry-after: 2\r\n")]).await;
    let run = async { quick().get(&server.url, LIMIT).await };
    assert!(tokio::time::timeout(Duration::from_secs(1), run).await.is_err());
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(server.requests().len(), 1);
}

/// What's held in memory never passes the size the caller gives, whether the server says it's more or just sends it.
#[tokio::test]
async fn a_file_thats_too_big_is_refused() {
    let data = bytes(MB, 9);
    for length in [true, false] {
        let server = Server::start(vec![File { length, ..Reply::file(&data) }]).await;
        let e = failure(&server, Size::AtMost(1000)).await;
        assert!(e.contains("more than the"), "{e}");
        assert_eq!(server.requests().len(), 1);
    }
}

/// GitHub's release assets are a redirect to a signed address: each try asks the first one again, and the range
/// goes along.
#[tokio::test]
async fn a_range_follows_a_redirect() {
    let data = bytes(MB, 10);
    let files = Server::start(vec![Reply::file(&data).cut_at(600_000)]).await;
    let first = Server::start(vec![Reply::status("302 Found", &format!("location: {}?sig=secret\r\n", files.url))]).await;
    assert!(quick().get(&first.url, LIMIT).await.unwrap() == data);
    assert_eq!(first.requests().len(), 2);
    assert!(files.requests()[1].0.is_some(), "{:?}", files.requests());

    // And its address, signature and all, stays out of the error, which people paste into issues.
    let away = Server::start(vec![Reply::Silence]).await;
    let first = Server::start(vec![Reply::status("302 Found", &format!("location: {}?sig=secret\r\n", away.url))]).await;
    let e = hasty().get(&first.url, LIMIT).await.unwrap_err();
    assert!(e.contains("timed out") && !e.contains("secret"), "{e}");
}

#[test]
fn content_ranges() {
    assert_eq!(content_range("bytes 100-199/1000"), Some((100, Some(1000))));
    assert_eq!(content_range("bytes 0-9/*"), Some((0, None)));
    for bad in ["", "bytes */1000", "bytes 1/1000", "items 0-9/10", "bytes x-9/10", "bytes 0-9/x"] {
        assert_eq!(content_range(bad), None, "{bad:?}");
    }
}

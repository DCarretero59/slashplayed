// The one download both of the tool's own fetches use: the device kit from its GitHub Release (kit.rs) and the
// developer disk image from its mirror (ddi.rs). A dropped connection goes on where it stopped (Range), and a
// server that's busy for a moment is asked again: the mirror answered 503 at least once on every cold run tried
// on 2026-12-27, and a link that drops never finished the kit.
//
// It returns bytes, not trust: resuming can only be as right as the server's word about ranges, so the callers
// check the whole file against its pinned SHA-256, and a mismatch is final. Nothing here downloads a file again
// because it was the wrong one.

use std::{error::Error, time::Duration};

use reqwest::{Client, Response, StatusCode, header};
use tokio::time::Instant;

/// When to try again, and when to stop.
struct Policy {
    /// How long a connection may take to open, and how long a download may go without a byte before it's a
    /// failed try (the read timeout resets on every read, so a slow but moving download never trips it, where
    /// a total timeout would on a slow link).
    connect: Duration,
    stall: Duration,
    /// Tries in a row that bring nothing new (PROGRESS), and tries in all.
    idle_tries: u32,
    tries: u32,
    /// The wait after the first try that brings nothing, doubling to `longest_wait`; half of it random.
    first_wait: Duration,
    longest_wait: Duration,
    /// The longest Retry-After that's waited for. A longer one ends the download: the person can try later.
    retry_after: Duration,
    /// No try starts this long after the last one that got further. A try already going has its own timeouts.
    patience: Duration,
    /// Nor this long after the first, however far they got: a link this bad ends the download at its next drop.
    longest: Duration,
}

/// A dead link costs three connects or two stalls, two and a half minutes at the very worst; a server saying
/// 503 each time, about 20 s.
const POLICY: Policy = Policy {
    connect: Duration::from_secs(30),
    stall: Duration::from_secs(60),
    idle_tries: 10,
    tries: 40,
    first_wait: Duration::from_millis(500),
    longest_wait: Duration::from_secs(4),
    retry_after: Duration::from_secs(30),
    patience: Duration::from_secs(90),
    longest: Duration::from_secs(15 * 60),
};

/// What a try has to add to the file to count as getting further: a server that hands out a few bytes a try
/// mustn't keep it going.
const PROGRESS: usize = 64 * 1024;

/// How big the file may be: it's held in memory, whatever the server sends.
#[derive(Clone, Copy)]
pub enum Size {
    /// Pinned: a body that ends short of it, with no length given, was cut off.
    Exactly(usize),
    AtMost(usize),
}

impl Size {
    fn most(self) -> usize {
        match self {
            Size::Exactly(n) | Size::AtMost(n) => n,
        }
    }
}

/// Why a try failed.
enum Fault {
    /// Worth another try, after the server's Retry-After if it gave one.
    Passing(String, Option<Duration>),
    /// Another try would end the same way.
    Lasting(String),
}

fn passing(why: impl Into<String>) -> Fault {
    Fault::Passing(why.into(), None)
}

/// Downloads that share a connection.
pub struct Downloads {
    policy: Policy,
    /// None before the first try, and after a connection failed: HTTP/2 would send the next request down the
    /// same connection, dead or not.
    client: Option<Client>,
}

/// One file as far as it's here.
#[derive(Default)]
struct Partial {
    got: Vec<u8>,
    /// The whole file's length, as the server gave it with its first byte.
    total: Option<usize>,
    /// Its ETag, when it's a strong one: the same one later is the server's word that it's the same bytes.
    /// Without it nothing is joined, and a dropped file starts over.
    etag: Option<header::HeaderValue>,
    /// The server answered a range wrongly: only whole files are asked of it from then on.
    whole_only: bool,
}

impl Downloads {
    /// TLS is rustls with the ring provider lib.rs's init installs as the process default (reqwest is built
    /// with rustls-no-provider), so a download only works after that.
    pub fn new() -> Self {
        Self::with(POLICY)
    }

    fn with(policy: Policy) -> Self {
        Self { policy, client: None }
    }

    /// The file at `url`, whole as far as the server says. To stop it early, drop the future: every wait in it
    /// is an await. The error is plain words, for a sentence that names the file.
    pub async fn get(&mut self, url: &str, size: Size) -> Result<Vec<u8>, String> {
        let mut file = Partial::default();
        let (mut furthest, mut idle, mut tries) = (0, 0, 0);
        let started = Instant::now();
        let mut moved = started;
        loop {
            tries += 1;
            let (why, retry_after) = match self.attempt(url, size, &mut file).await {
                Ok(()) => return Ok(file.got),
                Err(Fault::Lasting(why)) => return Err(why),
                Err(Fault::Passing(why, after)) => (why, after),
            };
            let mut wait = retry_after.unwrap_or_default();
            if file.got.len() >= furthest + PROGRESS {
                // It got further, so it goes on at once.
                (furthest, idle, moved) = (file.got.len(), 0, Instant::now());
            } else {
                idle += 1;
                wait = wait.max(self.policy.backoff(idle));
            }
            if wait > self.policy.retry_after {
                return Err(format!("{why}, and it asked for {} s before another try: try again later", wait.as_secs()));
            }
            if idle >= self.policy.idle_tries
                || tries >= self.policy.tries
                || moved.elapsed() + wait > self.policy.patience
                || started.elapsed() + wait > self.policy.longest
            {
                let here = match (file.got.len(), file.total) {
                    (0, _) => String::new(),
                    (n, Some(total)) => format!(", with {n} of {total} bytes here"),
                    (n, None) => format!(", with {n} bytes here"),
                };
                return Err(format!("{why} (gave up after {tries} {}{here})", if tries == 1 { "try" } else { "tries" }));
            }
            tokio::time::sleep(wait).await;
        }
    }

    async fn attempt(&mut self, url: &str, size: Size, file: &mut Partial) -> Result<(), Fault> {
        let client = match &self.client {
            Some(c) => c.clone(),
            None => {
                let c = self.policy.client().map_err(|e| Fault::Lasting(format!("couldn't set up HTTPS: {e}")))?;
                self.client.insert(c).clone()
            }
        };
        let mut request = client.get(url);
        let from = file.got.len();
        let etag = file.etag.as_ref().filter(|_| from > 0 && !file.whole_only);
        let resuming = etag.is_some();
        if let Some(etag) = etag {
            // A file that changed since then comes whole (200) instead.
            request = request.header(header::RANGE, format!("bytes={from}-")).header(header::IF_RANGE, etag);
        }
        let mut response = match request.send().await {
            Ok(r) => r,
            Err(e) => return Err(self.broke(e)),
        };
        match response.status() {
            // The whole file, asked for or not.
            StatusCode::OK => {
                let total = response.content_length().map(|n| usize::try_from(n).unwrap_or(usize::MAX));
                let etag = response.headers().get(header::ETAG).filter(|e| !e.as_bytes().starts_with(b"W/")).cloned();
                *file = Partial { total, etag, whole_only: file.whole_only, got: Vec::new() };
            }
            StatusCode::PARTIAL_CONTENT if resuming && file.goes_on(&response) => {}
            StatusCode::PARTIAL_CONTENT | StatusCode::RANGE_NOT_SATISFIABLE => {
                *file = Partial { whole_only: true, ..Default::default() };
                return Err(passing(format!("the server couldn't go on from byte {from} (HTTP {})", response.status())));
            }
            s if s.is_server_error() || matches!(s, StatusCode::TOO_MANY_REQUESTS | StatusCode::REQUEST_TIMEOUT) => {
                return Err(Fault::Passing(format!("the server answered HTTP {s}"), retry_after(&response)));
            }
            s => return Err(Fault::Lasting(format!("the server answered HTTP {s}"))),
        }
        let most = size.most();
        if let Some(total) = file.total {
            if total > most {
                return Err(Fault::Lasting(format!("the server's file is {total} bytes, more than the {most} it can be")));
            }
            file.got.reserve_exact(total.saturating_sub(file.got.len()));
        }
        let end = file.total.unwrap_or(most);
        loop {
            match response.chunk().await {
                Ok(Some(data)) if data.len() > end - file.got.len() => {
                    return Err(Fault::Lasting(format!("the server sent more than the file's {end} bytes")));
                }
                Ok(Some(data)) => file.got.extend_from_slice(&data),
                Ok(None) => break,
                Err(e) => return Err(self.broke(e)),
            }
        }
        let whole = match (file.total, size) {
            (Some(n), _) | (None, Size::Exactly(n)) => n,
            // Nobody says how long it is: the caller's hash does.
            (None, Size::AtMost(_)) => file.got.len(),
        };
        if file.got.len() < whole {
            return Err(passing("the connection ended early"));
        }
        Ok(())
    }

    /// A failed connection, in words, and the next try on a new one.
    fn broke(&mut self, e: reqwest::Error) -> Fault {
        self.client = None;
        let why = self.policy.words(&e);
        if e.is_builder() || e.is_redirect() { Fault::Lasting(why) } else { passing(why) }
    }
}

impl Partial {
    /// Whether a 206 is the rest of this very file (it has to say so, with the same ETag: a server can ignore
    /// If-Range), from the byte asked for.
    fn goes_on(&mut self, response: &Response) -> bool {
        let headers = response.headers();
        let same = self.etag.is_some() && headers.get(header::ETAG) == self.etag.as_ref();
        let range = headers.get(header::CONTENT_RANGE).and_then(|v| content_range(v.to_str().ok()?));
        let Some((start, total)) = range.filter(|_| same) else { return false };
        let total = total.or(self.total);
        if start != self.got.len() || total.is_some_and(|t| t <= start) || (self.total.is_some() && total != self.total) {
            return false;
        }
        self.total = total;
        true
    }
}

/// The first byte and the whole length ("*" is None) of a Content-Range: `bytes 100-199/1000`.
fn content_range(value: &str) -> Option<(usize, Option<usize>)> {
    let (range, total) = value.trim().strip_prefix("bytes ")?.split_once('/')?;
    let (start, _) = range.split_once('-')?;
    let total = if total == "*" { None } else { Some(total.parse().ok()?) };
    Some((start.trim().parse().ok()?, total))
}

/// Retry-After in its seconds form. Its date form is left to the backoff.
fn retry_after(response: &Response) -> Option<Duration> {
    let value = response.headers().get(header::RETRY_AFTER)?.to_str().ok()?;
    value.trim().parse().ok().map(Duration::from_secs)
}

impl Policy {
    fn client(&self) -> reqwest::Result<Client> {
        Client::builder().connect_timeout(self.connect).read_timeout(self.stall).build()
    }

    /// The wait after `idle` tries in a row that brought nothing: half of it random, so clients turned away
    /// together don't come back together.
    fn backoff(&self, idle: u32) -> Duration {
        let wait = self.first_wait.saturating_mul(1 << (idle - 1).min(16)).min(self.longest_wait);
        wait.mul_f64(0.5 + rand::random::<f64>() / 2.0)
    }

    /// A download error in words, saying plainly when it was a timeout: reqwest's own Display doesn't, nor
    /// what was under it (connection refused, a certificate). Its URL is left out: the caller names the one it
    /// asked for, and a redirect's can carry a signature.
    fn words(&self, e: &reqwest::Error) -> String {
        if e.is_timeout() {
            return format!(
                "it timed out (no connection in {} s, or no data for {} s)",
                self.connect.as_secs(),
                self.stall.as_secs()
            );
        }
        let mut under: Option<&dyn Error> = e.source();
        while let Some(next) = under.and_then(|u| u.source()) {
            under = Some(next);
        }
        let what = if e.is_connect() { "couldn't connect" } else { "the connection broke off" };
        match under {
            Some(u) => format!("{what}: {u}"),
            None => what.to_string(),
        }
    }
}

#[cfg(test)]
pub(crate) mod tests;

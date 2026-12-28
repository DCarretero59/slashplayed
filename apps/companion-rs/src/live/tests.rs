// The end of an install, stopped at every request to the device: what the device is left with, on a made-up
// AFC service (Container) and a made-up mirror. The token is made up too.

use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
};

use idevice::{Idevice, IdeviceService};
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};

use super::*;
use crate::{
    ddi::{DEVICE_DIR, File},
    download::tests::{Reply, Server, quick},
    flow::fake::Told,
};

/// The app's container, by path.
type Container = Arc<Mutex<BTreeMap<String, Vec<u8>>>>;

/// When the device stops doing as it's asked.
#[derive(Clone, Copy, Debug)]
enum Stop {
    /// Unplugged at this request (from 0), with half of what it was writing written.
    Unplugged(usize),
    /// No room for this request, if it's a write. Only this one, so an error passed over shows.
    Full(usize),
    /// This one of the image's files isn't removed, for this AFC error; with `full`, there's then no room for
    /// Restore/b either. The connection stays open throughout.
    Kept { name: &'static str, code: u64, full: bool },
    /// Removing what isn't there gives this AFC error, not "object not found".
    Absent(u64),
    Never,
}

/// AFC as device.rs uses it, one open file at a time. Says at the end how many requests came.
async fn serve(mut s: DuplexStream, files: Container, stop: Stop) -> usize {
    let mut open = String::new();
    for n in 0.. {
        let mut head = [0u8; 40];
        if s.read_exact(&mut head).await.is_err() {
            return n;
        }
        let word = |i: usize| u64::from_le_bytes(head[i * 8..i * 8 + 8].try_into().unwrap());
        let (whole, header, packet, op) = (word(1) as usize, word(2) as usize - 40, word(3), word(4));
        let mut body = vec![0u8; whole - 40];
        s.read_exact(&mut body).await.unwrap();
        let (args, data) = body.split_at(header);
        let unplugged = matches!(stop, Stop::Unplugged(at) if n >= at);
        let full = match stop {
            Stop::Full(refused) => n == refused,
            Stop::Kept { full, .. } => full && open == at("Restore/b"),
            _ => false,
        };
        let path = |b: &[u8]| String::from_utf8(b.to_vec()).unwrap();
        let kept = match stop {
            Stop::Kept { name, code, .. } if op == 0x08 && path(args) == at(name) => Some(code),
            _ => None,
        };
        let mut reply = (0x01, 0u64.to_le_bytes().to_vec(), Vec::new());
        let error = |code: u64| (0x01, code.to_le_bytes().to_vec(), Vec::new());
        {
            let mut files = files.lock().unwrap();
            match op {
                0x10 if full => reply = error(18),
                0x10 => files.get_mut(&open).unwrap().extend(&data[..if unplugged { data.len() / 2 } else { data.len() }]),
                _ if unplugged => {}
                0x08 if kept.is_some() => reply = error(kept.unwrap()),
                0x08 if files.remove(&path(args)).is_none() => reply = error(if let Stop::Absent(code) = stop { code } else { 8 }),
                0x08 | 0x09 | 0x14 => {}
                0x0d => {
                    open = path(&args[8..]);
                    let reading = args[0] == 1;
                    if reading && !files.contains_key(&open) {
                        reply = error(8);
                    } else {
                        if !reading {
                            files.insert(open.clone(), Vec::new());
                        }
                        reply = (0x0e, 1u64.to_le_bytes().to_vec(), Vec::new());
                    }
                }
                0x0a if !files.contains_key(&path(args)) => reply = error(8),
                0x0a => {
                    let size = files.get(&path(args)).map_or(0, Vec::len);
                    reply = (0x02, Vec::new(), format!("st_size\0{size}\0st_blocks\x001\0st_nlink\x001\0st_ifmt\0S_IFREG\0st_mtime\x001\0st_birthtime\x001\0").into_bytes());
                }
                0x0f => reply = (0x02, Vec::new(), files[&open].clone()),
                0x11 => {}
                // Files are only ever read from the start, in one go.
                0x12 => reply = (0x13, 0u64.to_le_bytes().to_vec(), Vec::new()),
                other => panic!("AFC operation {other:#x} isn't one device.rs uses"),
            }
        }
        if unplugged {
            return n;
        }
        let (op, args, data) = reply;
        let mut out = Vec::new();
        for w in [u64::from_le_bytes(*b"CFA6LPAA"), (40 + args.len() + data.len()) as u64, (40 + args.len()) as u64, packet, op] {
            out.extend(w.to_le_bytes());
        }
        out.extend(args);
        out.extend(data);
        if s.write_all(&out).await.is_err() {
            return n;
        }
    }
    unreachable!()
}

const TOKEN: &[u8] = br#"{"token":"made-up-secret","adsid":"made-up-adsid"}"#;
const TOKEN_PATH: &str = "Library/spappletoken.json";

/// abc and abd, pinned.
const IMAGE: &[File] = &[
    File { path: "a", size: 3, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" },
    File { path: "b", size: 3, sha256: "a52d159f262b2c6ddb724a61840befc36eb30c88877a4030b65cbe86298449c9" },
];

fn at(name: &str) -> String {
    format!("{DEVICE_DIR}/{name}")
}

/// A container a Mac's companion filled: another version's image, whole.
fn old() -> BTreeMap<String, Vec<u8>> {
    [("Restore/a", "old a"), ("Restore/b", "old b"), ("files.txt", "a\nb\n"), ("version.txt", "Xcode 1")]
        .map(|(n, d)| (at(n), d.as_bytes().to_vec()))
        .into()
}

/// One end of an install, up to `stop`: the token, then the image from `mirror`, onto a container that holds
/// `before`. Checks what holds wherever it stops, and returns whether it finished or what it said, what's on the
/// device, and how many requests the device got.
async fn finish(before: BTreeMap<String, Vec<u8>>, stop: Stop, mirror: Vec<Reply>) -> (Result<(), String>, BTreeMap<String, Vec<u8>>, usize) {
    let files: Container = Arc::new(Mutex::new(before));
    let (ours, theirs) = tokio::io::duplex(1 << 16);
    let device = tokio::spawn(serve(theirs, files.clone(), stop));
    let server = Server::start(mirror).await;
    let ui = Told::default();
    let mut live = Live::new().unwrap();
    live.afc = Some(AfcClient::from_stream(Idevice::new(Box::new(ours), "test")).await.unwrap());
    live.device_token = Some(Zeroizing::new(TOKEN.to_vec()));

    // As flow::install: no image without the token.
    let mut run = live.send_token().await.map(|sent| assert!(sent));
    // Gone from here, sent or not (Zeroizing zeroes it as it's dropped).
    assert!(live.device_token.is_none(), "{stop:?}: the token is kept after it's sent");
    if run.is_ok() {
        run = ddi::send(live.afc.as_mut().unwrap(), &ui, &mut quick(), IMAGE, |_| server.url.clone()).await.map(|_| ());
    }
    // Nothing of it said, in the error's whole tree or a line, or on this computer.
    let said = format!("{:?} {:?} {}", ui.0.lock().unwrap(), run, run.as_ref().err().map(secret::safe_error).unwrap_or_default());
    assert!(!said.contains("made-up"), "{stop:?}: the token is in what's said");
    assert_eq!(std::fs::read_dir(live.scratch.path()).unwrap().count(), 0, "{stop:?}: something is left in the scratch folder");
    drop(live);
    let requests = device.await.unwrap();
    let files = files.lock().unwrap().clone();

    // The token is whole, or cut short, which the launcher deletes as no token (spapple.m).
    if let Some(t) = files.get(TOKEN_PATH) {
        assert!(TOKEN.starts_with(t), "{stop:?}: the token file is something else");
    }
    // A named version is that version, whole.
    let has = |n: &str, d: &[u8]| files.get(&at(n)).is_some_and(|f| f == d);
    if let Some(v) = files.get(&at("version.txt")) {
        if v == b"Xcode 1" {
            assert!(has("Restore/a", b"old a") && has("Restore/b", b"old b") && has("files.txt", b"a\nb\n"), "{stop:?}: a mix is named Xcode 1");
        } else if String::from_utf8_lossy(v).trim() == ddi::version() {
            assert!(has("Restore/a", b"abc") && has("Restore/b", b"abd") && has("files.txt", b"a\nb\n"), "{stop:?}: half an image is named");
        }
    }
    (run.map_err(|e| secret::safe_error(&e)), files, requests)
}

fn mirror() -> Vec<Reply> {
    vec![Reply::file(b"abc").into(), Reply::file(b"abd").into()]
}

/// Unplugged, or full, at every request the device gets.
#[tokio::test]
async fn stopped_anywhere_leaves_no_half_of_anything_named() {
    let (done, files, requests) = finish(old(), Stop::Never, mirror()).await;
    assert_eq!(done, Ok(()));
    assert_eq!(files[TOKEN_PATH], TOKEN);
    assert_eq!(String::from_utf8_lossy(&files[&at("version.txt")]).trim(), ddi::version());
    assert!(requests > 20, "{requests}");
    for n in 0..requests {
        let (done, ..) = finish(old(), Stop::Unplugged(n), mirror()).await;
        // Only the last one, closing version.txt, comes after everything is there; it still counts as failed.
        assert!(done.is_err(), "unplugged at {n}, and it said it was done");
        finish(old(), Stop::Full(n), mirror()).await;
    }
}

/// The mirror down, or with the wrong file: the token is there, whole, and the old image isn't touched.
#[tokio::test]
async fn a_failed_image_touches_nothing_on_the_device() {
    for mirror in [
        vec![Reply::status("503 Service Unavailable", "")],
        vec![Reply::file(b"abc").into(), Reply::status("404 Not Found", "")],
        vec![Reply::file(b"abc").into(), Reply::file(b"bad").into()],
    ] {
        let (done, files, _) = finish(old(), Stop::Never, mirror).await;
        assert!(done.is_err());
        let mut want = old();
        want.insert(TOKEN_PATH.into(), TOKEN.to_vec());
        assert_eq!(files, want);
    }
}

/// What names the old image can't be removed, though the device still answers: the old image stays as it was, whole,
/// whether or not there'd have been room for the new one. (Going on would have left a mix named as whole.)
#[tokio::test]
async fn a_marker_that_stays_stops_the_copy() {
    // Permission denied, object busy, I/O error.
    for code in [10, 17, 20] {
        for full in [true, false] {
            for name in ["version.txt", "files.txt"] {
                let (done, files, _) = finish(old(), Stop::Kept { name, code, full }, mirror()).await;
                let e = done.expect_err("it went on");
                assert!(e.contains(&format!("couldn't remove the old developer disk image's {name}")), "{e}");
                let mut want = old();
                want.insert(TOKEN_PATH.into(), TOKEN.to_vec());
                // version.txt goes first: without it alone the old image still works, and the next run copies it
                // again. Without files.txt alone it wouldn't work, and the Mac companion would leave it so.
                if name == "files.txt" {
                    want.remove(&at("version.txt"));
                }
                assert_eq!(files, want, "{name}, error {code}, full: {full}");
            }
        }
    }
}

/// Nothing to remove, as in every first setup, is no failure, whatever the device calls it.
#[tokio::test]
async fn an_absent_marker_is_no_failure() {
    let mut without_version = old();
    without_version.remove(&at("version.txt"));
    for before in [BTreeMap::new(), without_version] {
        // Object not found, unknown error, invalid argument, I/O error.
        for code in [8, 1, 7, 20] {
            let (done, files, _) = finish(before.clone(), Stop::Absent(code), mirror()).await;
            assert_eq!(done, Ok(()), "error {code}");
            assert_eq!(String::from_utf8_lossy(&files[&at("version.txt")]).trim(), ddi::version());
        }
    }
}

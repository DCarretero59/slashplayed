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
        let full = matches!(stop, Stop::Full(at) if n == at);
        let path = |b: &[u8]| String::from_utf8(b.to_vec()).unwrap();
        let mut reply = (0x01, 0u64.to_le_bytes().to_vec(), Vec::new());
        let error = |code: u64| (0x01, code.to_le_bytes().to_vec(), Vec::new());
        {
            let mut files = files.lock().unwrap();
            match op {
                0x10 if full => reply = error(18),
                0x10 => files.get_mut(&open).unwrap().extend(&data[..if unplugged { data.len() / 2 } else { data.len() }]),
                _ if unplugged => {}
                0x08 if files.remove(&path(args)).is_none() => reply = error(8),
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

/// One end of an install, up to `stop`: the token, then the image from `mirror`. Checks what holds wherever it
/// stops, and returns whether it finished, what's on the device, and how many requests the device got.
async fn finish(stop: Stop, mirror: Vec<Reply>) -> (bool, BTreeMap<String, Vec<u8>>, usize) {
    let files: Container = Arc::new(Mutex::new(old()));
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
    (run.is_ok(), files, requests)
}

fn mirror() -> Vec<Reply> {
    vec![Reply::file(b"abc").into(), Reply::file(b"abd").into()]
}

/// Unplugged, or full, at every request the device gets.
#[tokio::test]
async fn stopped_anywhere_leaves_no_half_of_anything_named() {
    let (done, files, requests) = finish(Stop::Never, mirror()).await;
    assert!(done);
    assert_eq!(files[TOKEN_PATH], TOKEN);
    assert_eq!(String::from_utf8_lossy(&files[&at("version.txt")]).trim(), ddi::version());
    assert!(requests > 20, "{requests}");
    for n in 0..requests {
        let (done, ..) = finish(Stop::Unplugged(n), mirror()).await;
        // Only the last one, closing version.txt, comes after everything is there; it still counts as failed.
        assert!(!done, "unplugged at {n}, and it said it was done");
        finish(Stop::Full(n), mirror()).await;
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
        let (done, files, _) = finish(Stop::Never, mirror).await;
        assert!(!done);
        let mut want = old();
        want.insert(TOKEN_PATH.into(), TOKEN.to_vec());
        assert_eq!(files, want);
    }
}

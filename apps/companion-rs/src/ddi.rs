// The developer disk image the JIT helper mounts when the device has none mounted (debugserver is in it;
// apps/client/spjit.m), into Library/spddi/ as the Mac's DeveloperDiskImage.swift puts Xcode's. Owner
// decision (2026-11-01): with no Xcode on the host, the iOS cryptex comes from the doronz88/DeveloperDiskImage
// mirror at run time, from a pinned commit, each file checked against a SHA-256 pinned here; Slashplayed never
// hosts it. The mount itself is still personalized for the device by Apple's TSS server (the helper's
// helper/Device.swift), so Apple's signature, not this pin, is what the device trusts; the pin keeps the
// download what was reviewed.
//
// The image is chip-independent and its version is Xcode's, not the device's: one image mounts on every OS
// version that Xcode supports. Library/spddi/version.txt names the copy and goes last, so an interrupted copy
// or a new pin is copied again.

use idevice::{IdeviceError, afc::errors::AfcError};
use rootcause::prelude::*;
use sha2::{Digest, Sha256};

use crate::{
    device,
    download::{Downloads, Size},
    flow::Frontend,
};

pub const DEVICE_DIR: &str = "Library/spddi";

/// The mirror's commit. Raw URLs at a commit don't change.
pub const MIRROR_COMMIT: &str = "e2aaeac89ca8fa56c2fa1f144d182994e07a525b";
const MIRROR_DIR: &str = "PersonalizedImages/Xcode_iOS_DDI_Cryptex";
/// Xcode's build of the image (the manifest's ProductBuildVersion), for version.txt and the log.
pub const IMAGE_BUILD: &str = "27A5228h";

pub struct File {
    /// Relative to Restore/, as the image's BuildManifest.plist names it (DeveloperDiskImage.cryptexFiles).
    pub path: &'static str,
    pub size: usize,
    pub sha256: &'static str,
}

/// BuildManifest.plist and the four Cryptex1 payloads its "Developer Disk Image Cryptex" identity names.
pub const FILES: &[File] = &[
    File { path: "BuildManifest.plist", size: 804946, sha256: "27385d7582b03b36bb3104e22b520aee0c47d72fecb4e8ecfe12ef5d966c7012" },
    File { path: "Image.dmg", size: 15895040, sha256: "873097f695a8b9734e2abc54f795a8874d40ff6fd11208ecb01ef29534c7c176" },
    File { path: "Image.dmg.trustcache", size: 1895, sha256: "f7f21986074eee03a215aca16ecfc78d6bf183600d8a0d2fb691f9896782e6f0" },
    File { path: "Image.dmg.cryptex_info", size: 430, sha256: "edf49aef55aacc063d4d7be05b713bb545ce2993b3f62bcc15eccd75e610ee6c" },
    File { path: "Image.dmg.root_hash", size: 229, sha256: "3543fad2805b88119695c417e12679380b3b5a2742994bbcc839c8e2de5d7302" },
];

pub fn version() -> String {
    format!("doronz88/DeveloperDiskImage {}, image {IMAGE_BUILD}", &MIRROR_COMMIT[..12])
}

fn url(f: &File) -> String {
    format!("https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/{MIRROR_COMMIT}/{MIRROR_DIR}/{}", f.path)
}

/// Checks a downloaded file against its pin.
pub fn verify(f: &File, data: &[u8]) -> Result<(), Report> {
    let got = hex::encode(Sha256::digest(data));
    if data.len() != f.size || got != f.sha256 {
        bail!(
            "the developer disk image's {} from the mirror isn't the pinned one ({} bytes, SHA-256 {got}): nothing was copied",
            f.path,
            data.len()
        );
    }
    Ok(())
}

/// One file of the image from `url`, checked: a wrong one is an error, never another try.
async fn download(downloads: &mut Downloads, f: &File, url: &str) -> Result<Vec<u8>, Report> {
    let data = downloads
        .get(url, Size::Exactly(f.size))
        .await
        .map_err(|e| report!("couldn't download the developer disk image's {} from {url}: {e}", f.path))?;
    verify(f, &data)?;
    Ok(data)
}

/// Copies the image into the container unless it holds this version already. Returns whether it copied.
pub async fn send_if_needed(afc: &mut idevice::afc::AfcClient, ui: &dyn Frontend) -> Result<bool, Report> {
    send(afc, ui, &mut Downloads::new(), FILES, url).await
}

fn absent(e: &IdeviceError) -> bool {
    matches!(e, IdeviceError::Afc(AfcError::ObjectNotFound))
}

pub(crate) async fn send(
    afc: &mut idevice::afc::AfcClient,
    ui: &dyn Frontend,
    downloads: &mut Downloads,
    pinned: &[File],
    url: impl Fn(&File) -> String,
) -> Result<bool, Report> {
    let want = version();
    if let Some(have) = device::get(afc, &format!("{DEVICE_DIR}/version.txt")).await
        && String::from_utf8_lossy(&have).trim() == want
    {
        return Ok(false);
    }
    // All of it downloaded and checked before anything goes to the device.
    let mut files = Vec::new();
    for f in pinned {
        files.push((f, download(downloads, f, &url(f)).await?));
    }
    // What names the old copy goes before its files do: left there, a copy that stops halfway would keep the old
    // version's name on a mix of the two, and the Mac companion, whose Xcode has that version, wouldn't mend it.
    // So one that won't go stops the copy here, with the old image still whole. version.txt is the one that says
    // so, and goes first: files.txt gone alone would leave an image the launcher can't load under its name.
    for name in ["version.txt", "files.txt"] {
        let path = format!("{DEVICE_DIR}/{name}");
        if let Err(e) = afc.remove(path.clone()).await
            && !absent(&e)
            // Whatever the device calls removing what isn't there, a first setup goes on.
            && !matches!(afc.get_file_info(path).await, Err(e) if absent(&e))
        {
            bail!("couldn't remove the old developer disk image's {name} from the device ({e}), so the new one wasn't copied");
        }
    }
    for (f, data) in &files {
        ui.say(&format!("copying the developer disk image's {} ({} bytes)", f.path, data.len()));
        device::put(afc, &format!("{DEVICE_DIR}/Restore/{}", f.path), data).await?;
    }
    let list: String = pinned.iter().map(|f| format!("{}\n", f.path)).collect();
    device::put(afc, &format!("{DEVICE_DIR}/files.txt"), list.as_bytes()).await?;
    device::put(afc, &format!("{DEVICE_DIR}/version.txt"), format!("{want}\n").as_bytes()).await?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pins_are_well_formed() {
        assert_eq!(MIRROR_COMMIT.len(), 40);
        assert_eq!(FILES[0].path, "BuildManifest.plist");
        for f in FILES {
            assert_eq!(f.sha256.len(), 64);
            assert!(!f.path.starts_with('/') && !f.path.contains(".."));
        }
    }

    #[test]
    fn verify_checks_size_and_hash() {
        let f = File { path: "x", size: 3, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" };
        verify(&f, b"abc").unwrap();
        assert!(verify(&f, b"abd").is_err());
        assert!(verify(&f, b"abcd").is_err());
    }

    /// A mirror that's busy for a moment is asked again; one with another file is refused at once.
    #[tokio::test]
    async fn a_busy_mirror_is_asked_again_and_a_wrong_file_isnt() {
        use crate::download::tests::{Reply, Server, quick};
        let f = File { path: "x", size: 3, sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" };
        let busy = || Reply::status("503 Backend.max_conn reached", "");
        let server = Server::start(vec![busy(), busy(), busy(), busy(), Reply::file(b"abc").into()]).await;
        assert_eq!(download(&mut quick(), &f, &server.url).await.unwrap(), b"abc");
        assert_eq!(server.requests().len(), 5);

        for wrong in [&b"abd"[..], b"ab", b"abcd"] {
            let server = Server::start(vec![Reply::file(wrong), Reply::file(b"abc")]).await;
            assert!(download(&mut quick(), &f, &server.url).await.is_err(), "{wrong:?} was taken");
            assert_eq!(server.requests().len(), 1, "it asked for another after the wrong one");
        }
    }
}

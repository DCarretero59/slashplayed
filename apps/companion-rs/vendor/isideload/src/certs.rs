//! Bundled Apple root and WWDR G3 CA certificates.
//!
//! Kept outside `sideload::cert_identity` (which re-exports them) so the GrandSlam client can add
//! `APPLE_ROOT` to its trust store when built without the `sideload` feature.

pub const APPLE_ROOT: &[u8] = include_bytes!("assets/apple_root.cer");
pub const APPLE_WWDR_G3_CERTIFICATE_DER: &[u8] = include_bytes!("assets/AppleWWDRCAG3.cer");

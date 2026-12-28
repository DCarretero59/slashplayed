# isideload, vendored

[isideload](https://github.com/nab138/isideload) (MIT, by nab138), the `isideload/` crate of its repository at
commit `326e56229d0727cb6e7b34c8cf03e37e2cd3e17d` (version 0.5.2): the commit `research/isideload` pinned
and tested on a free and a paid team. Its `LICENSE` is the repository's. The crate's README isn't copied.

## Why it's vendored

isideload depends on [apple-codesign-quick](https://crates.io/crates/apple-codesign-quick), its own code
signer, unconditionally, and that crate is LGPL-2.1-or-later. `slashplayed-companion` is one statically linked
binary, so linking the crate would bind the whole binary to the LGPL's relinking terms, even though the tool
never calls the signer: it signs with zsign (`apps/companion-rs/zsign/`). The owner chose (2026-11-01) to patch
the dependency out, here in the repository, so the change is reviewed with the rest.

## What changed

`../isideload.patch` is the whole diff from the upstream commit (`patch -p1` in a copy of the upstream
repository, the folder that holds `isideload/`, applies it cleanly and reproduces every tracked file here
except `LICENSE`, `VENDORED.md`, and the omitted `README.md`):

- **Cargo.toml:** `apple-codesign-quick` is optional, behind a new `sideload` feature, which stays on by
  default. `slashplayed-companion` and `spapple` turn default features off (`install` and `tokio-mt` only).
  `tokio-mt` enables `tokio/time` for the WebSocket timeouts. The `readme` key is removed because `README.md`
  isn't copied into this repository.
- **src/lib.rs, src/certs.rs, and src/sideload/cert_identity.rs:** the `sideload` module (the high-level
  `Sideloader`, its signer, and its install path) builds only with the `sideload` feature. A new `certs`
  module holds Apple's root and WWDR G3 certificates so the GrandSlam client (`auth/grandslam.rs`) can still
  add `APPLE_ROOT` to its trust store without `sideload`; `sideload::cert_identity` re-exports both constants.
- **src/util/callbacks.rs:** the `ExtensionsBehaviorCallback*` traits and type aliases build only with the
  `sideload` feature.
- **src/anisette/remote_v3/{mod.rs,websocket.rs}:**
  - Exits cleanly with an error when the provisioning WebSocket reaches EOF instead of spinning.
  - Handles interleaved `Ping` (flushing tungstenite's auto-queued `Pong` reply) and `Pong` control frames
    within a shared 30 s per-read deadline and a 16-frame consecutive control-frame cap, and returns an error
    on unexpected non-text frames.
  - Fixes `AppWebSocket::connect` timeout error mapping so non-timeout connect errors aren't misreported as
    timeouts.
  - Rewrites leading `http://` and `https://` schemes to `ws://` and `wss://` case-insensitively (prefix-only
    and UTF-8 boundary safe) for both provisioning URLs and proxy URLs, and trims trailing slashes on base URLs.
  - Adds an HTTP redirect policy on non-wasm targets refusing non-HTTP(S) schemes, HTTPS-to-HTTP downgrades,
    redirects exceeding 5 hops (failing with an error instead of returning a 3xx response), and redirects from
    public hosts to local or private URL host literals (`localhost`, `*.localhost`, loopback, unspecified /
    `0.0.0.0/8`, link-local, RFC 1918 private, IPv6 unique-local, IPv4-mapped equivalents, and IPv6 zone IDs).
    This check inspects URL host literals syntactically without DNS resolution, so hostnames that resolve to
    local addresses are outside URL-level redirect filtering.
  - Bounds provisioning to 16 steps and a 90 s overall deadline, adds connect, request, read, send, and close
    timeouts on non-wasm targets, logs only parsed provisioning message kinds from isideload itself (never raw
    payloads such as `adi_pb` or `cpim`, though downstream consumers that enable `tungstenite`'s own `TRACE`
    logs can still see raw frames), replaces server-supplied provisioning error text with fixed diagnostics,
    commits `adi_pb` before a 2 s best-effort close on native targets (or non-blocking `WsStream` drop on
    WASM), and fixes the `GiveEndProvisioningData` send error context.
  - Adds unit tests for scheme rewriting, redirect policy, redirect-limit boundaries, WebSocket connect/frame/
    deadline handling, poll-level commit-before-close ordering under stalled or failing closes, step limits,
    overall deadlines, and scrubbed server errors.
- **src/auth/grandslam.rs:** imports `crate::certs::APPLE_ROOT`, adds 15 s connect and 60 s request timeouts
  on non-wasm targets, and removes an unused `mut` on `fetch_url_bag`'s `base_headers` parameter.
- **src/auth/apple_account.rs:** stops embedding raw HTTP response bodies, Apple SMS `title`/`message`
  strings, malformed `trustedPhoneNumbers` field values, or arbitrary service-code strings (restricting
  sanitized codes to short negative ASCII integers `-[0-9]{1,6}` and mapping known codes `-28248`, `-22979`,
  `-22981`, and `-21669` to fixed user-facing prompts) in SMS 2FA and trusted-number errors, omits Apple's
  `title`/`message` from `SMSTwoFactorError`, removes masked phone numbers from SMS `debug!` logs, and adds
  unit tests for service-code sanitization, trusted-number parsing, and response classification. (Trusted-device
  2FA error handling in `verify_trusted_device_2fa`, which echoes Apple's GrandSlam `em` message on `-21669`,
  is left unchanged as a follow-up outside this SMS-focused patch.)

- **src/auth/grandslam.rs, src/auth/apple_account.rs, src/anisette/remote_v3/mod.rs, Cargo.toml:** GrandSlam's
  502/503/504 (Slashplayed issue #188) are retried. `plist_request` resends a request on one only when its
  caller says it's safe to (SRP init, apptokens, startMachineProvisioning); a busy SRP "complete" makes
  `login_inner` start the exchange over from init with fresh SRP values (at most 2 exchanges for the first
  login, whose password may be wrong and could count toward a lock, and 3 for the one after a 2FA code), and
  a busy provisioning starts `provision()` over (at most 3 runs). The 429
  resends wait too. Every wait is 0.4 s doubling to 4 s, half of it random, or Retry-After when longer
  (a login's restart starts at the 4 s, so it waits 2 to 4 s, for a short burst of 503s to pass), out
  of a budget of 60 s per GrandSlam client (`wait_busy`), and a `BusyCallback` (`set_on_busy`) hears of
  each; `unavailable_status` finds the status in an error. The 2FA and developer-services requests are
  never resent. `tokio-mt` turns on `tokio/time` for timeouts and waits.

- **src/auth/apple_account.rs, src/auth/grandslam.rs, src/anisette/mod.rs, src/anisette/remote_v3/mod.rs:**
  GrandSlam's -29004 (issues #188 and #200), its refusal of a new anisette identity. `login_inner` makes a new
  one (`new_identity`) when SRP init is refused with it, 60 in all and none started after 3 minutes, only until
  Apple has accepted the password, telling the `BusyCallback` each one's number; making one may fail, but not
  three times in a row. `identity_refused` finds the refusal in an error, and `grandslam_code` any error number. Identities are provisioned with a
  placeholder serial number (`PROVISIONING_SERIAL`), without which GrandSlam refuses most, and without it from a
  login's second refusal on (`set_serial`), or at once when GrandSlam answers the provisioning itself with an
  error number, which is now checked for (`get_state`). `claim_server_model` claims
  the anisette server's own Mac as GrandSlam takes it. Provisioning fails when the anisette server hangs up
  or says nothing for 30 s, and so does an HTTP request to it that takes longer; upstream waited forever.
- **src/auth/apple_account.rs:** SRP init and "complete" name the app they come from (`app_headers`), as
  GrandSlam has answered -20970 to an init that doesn't since 2026-12-25 (issue #200).
- **src/dev/teams.rs:** a team's `memberships`, and `is_free` from them.

`scripts/check-tree.sh` fails if `Cargo.toml` stops making the signer optional, and `scripts/crate-notices.py --deny-copyleft` (run by
`apps/companion-rs/package.sh` and `scripts/build-spapple.sh`) fails if any GPL-family crate is linked.

## Upstream PR readiness

The cleaner long-term fix is upstreaming this patchset to `nab138/isideload` so Slashplayed can return to a
pinned git dependency. Every hunk in `../isideload.patch` except removing `readme = "../README.md"` in
`Cargo.toml` (vendoring-only, because `README.md` isn't copied here) is upstream-ready and splits cleanly into
three independent PRs:

1. **Optional `sideload` feature:** `Cargo.toml` (`sideload` feature and optional `apple-codesign-quick`),
   `src/certs.rs`, `src/lib.rs`, `src/sideload/cert_identity.rs`, `src/auth/grandslam.rs` (`crate::certs::APPLE_ROOT`),
   and `src/util/callbacks.rs`. Preserves default features and re-exports for backward compatibility.
2. **Networking, timeout, and WebSocket provisioning hardening:** `Cargo.toml` (`tokio/time` under `tokio-mt`),
   `src/auth/grandslam.rs` (timeouts and `unused_mut` cleanup), and `src/anisette/remote_v3/{mod.rs,websocket.rs}`
   (EOF fix, `Ping`/`Pong` handling, connect timeout error mapping, scheme rewriting, redirect policy,
   provisioning bounds, payload-free provisioning logs/errors, and unit tests). Note that native tests use
   `tokio`'s `net`, `io-util`, and `sync` features currently pulled in transitively; upstream PR 2 may declare
   them explicitly under `[dev-dependencies]`.
3. **SMS 2FA error and log scrubbing:** `src/auth/apple_account.rs` (short negative numeric service-code
   sanitization, empty `title`/`message` in `SMSTwoFactorError`, status-only fallback and parse errors,
   phone-free debug logs, and unit tests).

Before opening upstream PRs, verify:
- `cargo test --locked -p isideload --no-default-features --features "install,tokio-mt"`
- `cargo test --locked -p isideload` (default features, including `sideload` and `keyring-storage`)
- `cargo check --locked -p isideload --no-default-features --features "install,tokio-mt,fs-storage"`
- Zero compiler warnings under `-D warnings` for both default and non-`sideload` native feature sets
- `cargo check --target wasm32-unknown-unknown --no-default-features --features "install,wasm"` (reviewed
  statically here; not locally compile-checked because `wasm` feature dependencies are absent from the
  workspace lockfiles).

## Updating

1. Copy the new commit's `isideload/` here (without `README.md`, keeping `LICENSE` and `VENDORED.md`).
2. Apply `../isideload.patch`, and fix whatever no longer applies.
3. Regenerate `../isideload.patch` against the new upstream commit and verify a clean round-trip diff.
4. Update the commit hash above, rebuild `spapple`, and run `isideload`, `spapple`, `companion-rs`, and
   `scripts/check-tree.sh` checks along with a device run.

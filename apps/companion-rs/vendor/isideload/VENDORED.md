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
repository, the folder that holds `isideload/`, applies it and gives this copy):

- **Cargo.toml:** `apple-codesign-quick` is optional, behind a new `sideload` feature, which is on by
  default as before. `slashplayed-companion` turns default features off. `tokio-mt` enables `tokio/time`
  for the WebSocket timeouts. The `readme` key is gone, since the README isn't copied.
- **src/lib.rs:** the `sideload` module (the high-level `Sideloader`, its signer, and its install path)
  builds only with that feature. A new `certs` module holds Apple's root and WWDR G3 certificates, which
  were `sideload::cert_identity`'s, because the GrandSlam client pins the root (`auth/grandslam.rs`).
  `cert_identity` re-exports them.
- **src/util/callbacks.rs:** the callback types that name `sideload`'s types build only with the feature.
- **src/anisette/remote_v3/{mod.rs,websocket.rs}:** breaks out with an error when the provisioning WebSocket
  reaches EOF instead of spinning, rewrites `http://`/`https://` schemes case-insensitively, refuses
  HTTPS-to-HTTP and remote-to-loopback redirects, bounds the provisioning loop to 16 steps and a 90 s
  overall deadline, and adds connect, request, read, send, and close timeouts on non-wasm targets.
- **src/auth/grandslam.rs:** adds connect and request timeouts on non-wasm targets.
- **src/auth/apple_account.rs:** stops embedding raw HTTP response bodies, Apple SMS `title`/`message`
  strings, or non-numeric service codes in SMS 2FA and trusted-number error messages so masked phone numbers
  or account data cannot reach `Copy Details` or `spapple` logs.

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

`scripts/check-tree.sh` fails if `Cargo.toml` stops making the signer optional, and `scripts/crate-notices.py --deny-copyleft` (run by
`apps/companion-rs/package.sh` for every release build) fails if any GPL-family crate is linked.

## Updating

1. Copy the new commit's `isideload/` here.
2. Apply `../isideload.patch`, and fix whatever no longer applies.
3. Regenerate the patch against the new commit.
4. Update the commit above, and run `apps/companion-rs`'s tests and a device run.

The cleaner fix is upstream: a PR to isideload that makes the signer optional would let this go back to a
pinned git dependency.

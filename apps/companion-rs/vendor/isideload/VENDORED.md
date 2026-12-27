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
  default as before. `slashplayed-companion` turns default features off. The `readme` key is gone, since the
  README isn't copied.
- **src/lib.rs:** the `sideload` module (the high-level `Sideloader`, its signer, and its install path)
  builds only with that feature. A new `certs` module holds Apple's root and WWDR G3 certificates, which
  were `sideload::cert_identity`'s, because the GrandSlam client pins the root (`auth/grandslam.rs`).
  `cert_identity` re-exports them.
- **src/util/callbacks.rs:** the callback types that name `sideload`'s types build only with the feature.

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
  never resent. `tokio-mt` turns on `tokio/time` for the waits.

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

Nothing else in the sign-in, anisette, or developer-services code changed. `scripts/check-tree.sh` fails if
`Cargo.toml` stops making the signer optional, and `scripts/crate-notices.py --deny-copyleft` (run by
`apps/companion-rs/package.sh` for every release build) fails if any GPL-family crate is linked.

## Updating

1. Copy the new commit's `isideload/` here.
2. Apply `../isideload.patch`, and fix whatever no longer applies.
3. Regenerate the patch against the new commit.
4. Update the commit above, and run `apps/companion-rs`'s tests and a device run.

The cleaner fix is upstream: a PR to isideload that makes the signer optional would let this go back to a
pinned git dependency.

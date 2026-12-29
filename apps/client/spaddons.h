// Addons on the device (spaddons.m): installing, updating, and removing the addons in each game's
// Interface/AddOns, from Slashplayed's catalog (https://github.com/paulstraw/slashplayed-addons, published
// as addons.json) or a GitHub link, with no key and no companion. Foundation only, so the companion's tests
// build it for the Mac too and run it against zips and catalogs they make themselves.
#import <Foundation/Foundation.h>
#import "spcdn.h"  // SPFetch

NS_ASSUME_NONNULL_BEGIN

// ---- zips

// Safety caps enforced when reading and unpacking third-party addon zips.
extern const NSUInteger SPAddonsMaxZipBytes;
extern const uint64_t SPAddonsMaxUnpackedBytes;
extern const uint32_t SPAddonsMaxEntryBytes;
extern const NSUInteger SPAddonsMaxZipEntries;

// The addon folders a zip holds, as the catalog's build finds them: each top-level folder with a TOC named
// after it ({"name", "path": its prefix in the zip}), with every TOC's Interface numbers (*interfaces) and the
// dependencies the zip doesn't hold (*requires). nil and *problem when the zip is damaged, exceeds safety caps
// (packed size, unpacked total, per-entry size, or entry count), or is unsafe (an absolute path, a "..", a
// backslash, a control character, a duplicate/conflicting path, a symlink or special file, a zip64 or
// encrypted entry) or holds no addon folder.
NSArray<NSDictionary *> *_Nullable sp_zip_addon_folders(NSData *zip, NSArray<NSNumber *> *_Nullable *_Nullable interfaces,
                                                        NSArray<NSString *> *_Nullable *_Nullable requires,
                                                        NSString *_Nullable *_Nonnull problem);

// Unpacks the entries under each of `folders`' prefixes ({"name", "path"}) into <into>/<name>/, refusing the
// whole zip as sp_zip_addon_folders does, and a folder name that isn't one WoW loads or is Slashplayed's own
// (SPMovie, SPHover, SPKeyboard). Entries outside the prefixes are skipped. Each entry's local header, actual
// inflated byte count, and CRC are checked, and files are written with O_NOFOLLOW | O_EXCL.
BOOL sp_zip_unpack(NSData *zip, NSArray<NSDictionary *> *folders, NSString *into, NSString *_Nullable *_Nonnull problem);

// ---- transport validation

typedef NS_ENUM(NSInteger, SPAddonsExpectedKind) {
    SPAddonsExpectedKindJSON = 0,       // catalog JSON or GitHub Releases API JSON
    SPAddonsExpectedKindJSONAsset = 1,  // GitHub release.json asset (may be served as octet-stream)
    SPAddonsExpectedKindZip = 2,        // addon zip archive
};

// Whether `url` is a syntactically valid non-local ASCII DNS HTTPS URL (port 443, no credentials, no
// percent-encoded host, no local/internal suffix, and no literal IP).
BOOL sp_addons_url_ok(NSURL *_Nullable url, NSString *_Nullable *_Nonnull problem);

// Whether an HTTP redirect from `from` to `to` stays on HTTPS within allowed host boundaries (same host,
// trusted GitHub release asset hosts, or explicit addon-provider subdomains for WoWInterface and Tukui).
BOOL sp_addons_redirect_ok(NSURL *_Nullable from, NSURL *_Nullable to, NSString *_Nullable *_Nonnull problem);

// Whether an HTTP response's Content-Type header matches `kind` (rejecting HTML/text/unexpected types).
BOOL sp_addons_content_type_ok(NSString *_Nullable contentType, SPAddonsExpectedKind kind,
                               NSString *_Nullable *_Nonnull problem);

// Fetches `url` using a hardened ephemeral URLSession (enforcing sp_addons_url_ok, sp_addons_redirect_ok up to
// 5 hops, sp_addons_content_type_ok, and a streaming `maxBytes` cap before returning). `config` may be nil for
// the default ephemeral configuration or supplied by tests (e.g., with a custom URLProtocol). On iOS/visionOS,
// attaches any saved GitHub access token only to requests targeting `api.github.com`.
NSData *_Nullable sp_addons_fetch(NSURL *url, SPAddonsExpectedKind kind, NSUInteger maxBytes,
                                  NSURLSessionConfiguration *_Nullable config, NSString *_Nullable *_Nonnull problem);

// Same as sp_addons_fetch, with an explicit optional `githubToken` attached only to `api.github.com` requests
// (never forwarded across redirects to CDN or asset hosts). Used by sp_addons_fetch and unit tests.
NSData *_Nullable sp_addons_fetch_with_token(NSURL *url, SPAddonsExpectedKind kind, NSUInteger maxBytes,
                                             NSURLSessionConfiguration *_Nullable config,
                                             NSString *_Nullable githubToken,
                                             NSString *_Nullable *_Nonnull problem);

// Optional GitHub personal access token for private addon repositories, kept in this device's Keychain
// (WhenUnlockedThisDeviceOnly, never synced, never logged). On macOS test builds, has returns NO.
BOOL sp_addons_has_github_token(void);
NSString *_Nullable sp_addons_set_github_token(NSString *token);
BOOL sp_addons_clear_github_token(void);

// ---- the catalog

// addons.json, checked: nil and *problem when it isn't schema 1.
NSDictionary *_Nullable sp_addons_catalog(NSData *_Nullable json, NSString *_Nullable *_Nonnull problem);

// The catalog's addons offered for `flavor`, by name: each its catalog entry with "file", its one file for
// that game (the catalog puts each game in at most one).
NSArray<NSDictionary *> *sp_addons_offered(NSDictionary *_Nullable catalog, NSString *flavor);

// ---- one game's addons
//
// `game` is the game's folder (Documents/_<flavor>_), `record` its record of what Slashplayed installed
// (Library/spaddons-<flavor>.json: each addon's id, name, version, source, file and SHA-256, folders, and
// requirements), `staging` a folder in Library/ for downloads and the swaps (the same volume as Documents/,
// so each folder moves in one rename). SPMovie, SPHover, and SPKeyboard, Slashplayed’s own, are never listed or touched,
// and neither is a folder no record owns, unless the person installs a catalog addon of that folder's name.

// The installed list needs every folder. Updates can stop once the last eligible row is known.
typedef NS_ENUM(NSInteger, SPAddonListScope) {
    SPAddonListScopeInstalled,
    SPAddonListScopeManualUpdates,     // includes hand-added folders matched to the catalog
    SPAddonListScopeAutomaticUpdates,  // only what Slashplayed installed
};

// What's in the game's Interface/AddOns, for Settings' Installed list: one row per recorded addon, then per
// catalog addon whose folders were added by hand, then per other folder (with folders named after another's
// prefix, Details_Compare under Details). Each row: "id", "name", "version" (maybe empty), "source"
// ("catalog", "github", or "hand"), "folders", and when known "latest" and "update" (@YES: a newer file),
// "catalog" (the catalog id a hand-added folder matches), "repo", "file" (installed asset name), "sha256"
// (verified SHA-256 hex digest), "tag" (installed release tag), "digest_source" ("catalog", "github-release",
// or "downloaded"), "latest_file", "latest_sha256", "digest_mismatch" (@YES when a GitHub tag's remote digest
// changed after install), "updated" (when an update last changed it), "previous" (the version before), and
// "needs" (required folders that aren't there).
NSArray<NSDictionary *> *sp_addons_list(NSString *game, NSString *record, NSDictionary *_Nullable catalog, NSString *flavor,
                                      SPAddonListScope scope);

// A GitHub repository link ("https://github.com/owner/repo", "owner/repo") resolved to something to install
// for `flavor`: the catalog's entry when the catalog has the repo, else its latest release's file, chosen by
// the BigWigs packager's release.json (verified against its release digest when present), else its one zip,
// else a zip named for the game, else its one non-upgrade zip. Private repositories use GitHub's release asset
// API URL with the Keychain token. nil and *problem when there's none or release metadata fails validation.
NSDictionary *_Nullable sp_addons_github(NSString *link, NSString *flavor, NSDictionary *_Nullable catalog, SPFetch fetch,
                                         NSString *_Nullable *_Nonnull problem);

// GitHub's answers: `fetch`'s, each kept, so an operation asks for each once however many games and steps want it.
// Once the API refuses one (sp_github_refused), it isn't asked anything more. Safe to call on several threads if
// `fetch` is.
SPFetch sp_github_remember(SPFetch fetch);

// What to tell the person when `response` is the API refusing more requests for now (60 an hour from one
// address), with when to try again if it says; nil when it isn't. And whether a problem is that.
NSString *_Nullable sp_github_refusal(NSHTTPURLResponse *response);
BOOL sp_github_refused(NSString *_Nullable problem);

// Where a request is redirected (its Location), without following it; nil and *problem when it isn't.
typedef NSString *_Nullable (^SPRedirect)(NSURL *url, NSString *_Nullable *_Nonnull problem);

// The tag of `repo`'s latest release, from where github.com/<repo>/releases/latest redirects, which isn't one of
// the API's 60 requests. nil and *problem when it can't tell: SPCDNNotFound for a repository with no latest
// release (pre-releases only, say), else anything that isn't that repository's release page on github.com (or, once
// renamed, its new name's).
NSString *_Nullable sp_github_latest_tag(NSString *repo, SPRedirect redirect, NSString *_Nullable *_Nonnull problem);

// Installs or updates `entry` (an sp_addons_offered or sp_addons_github one): downloads its file, checks its
// size and SHA-256 (required for catalog entries, verified against the GitHub Release API digest when present,
// and pinned against a previously installed same-tag GitHub release; a GitHub file without an API digest is
// checked against the game's Interface range and pinned locally), unpacks it into `staging`, swaps each folder
// into place, deletes the folders its last version had and this one doesn't (unless another addon has them),
// and records its verified SHA-256 and release metadata. A line for the log, or nil and *problem.
NSString *_Nullable sp_addons_install(NSDictionary *entry, NSString *flavor, NSDictionary *_Nullable catalog, NSString *game,
                                      NSString *record, NSString *staging, SPFetch fetch, NSString *_Nullable *_Nonnull problem);

// Same as sp_addons_install, with an optional `allowCommit` predicate evaluated under swap_lock() (used by
// background automatic updates to enforce auto-update policies: published/pinned digests, pinned repo_id, no
// hand-folder takeover, and aborting if automatic updates were turned off mid-flight).
NSString *_Nullable sp_addons_install_checked(NSDictionary *entry, NSString *flavor, NSDictionary *_Nullable catalog,
                                              NSString *game, NSString *record, NSString *staging, SPFetch fetch,
                                              BOOL (^_Nullable allowCommit)(void), NSString *_Nullable *_Nonnull problem);

// Reconciles any interrupted write-ahead swap/removal journals in `staging` under swap_lock(), idempotently
// rolling back uncommitted swaps, moves, or retirements (or rolling forward already-committed transactions)
// before cleaning unprotected staging leftovers. Preserves backups and blocks writes to the affected game if
// any rollback step fails. Returns YES when all pending journals (if any) were cleanly reconciled.
BOOL sp_addons_recover_staging(NSString *staging);

// Whether `staging` currently holds an unresolved or unreadable journal blocking writes for `game`/`record`.
BOOL sp_addons_staging_blocked(NSString *game, NSString *record, NSString *staging);

// Explicitly discards stuck journals and backups affecting `game`/`record` in `staging` under swap_lock()
// (after user confirmation in Settings) so addon changes can resume.
void sp_addons_discard_stuck_staging(NSString *game, NSString *record, NSString *staging);

// Deletes the recorded addon `ident`'s folders (but those another recorded addon has) and its record. A line
// for the log, or nil and *problem.
NSString *_Nullable sp_addons_remove(NSString *ident, NSString *game, NSString *record, NSString *staging,
                                     NSString *_Nullable *_Nonnull problem);

// Stores the latest release (tag, asset name, and digest) of each GitHub-linked addon in `record`, flagging
// any same-tag digest change, for sp_addons_list's update and provenance display. A line for the log.
NSString *sp_addons_check_github(NSString *record, NSString *flavor, SPFetch fetch);

// Stores the latest release of each GitHub-linked addon in `records` (each flavor's record) as its "latest", for
// sp_addons_list's update. Several repositories at once, each once for every game; the API (through `fetch`, an
// sp_github_remember one) for new tags and for private or digest-pinned addons. A line for the log, and *unsure, for
// the person, when GitHub refused, or gave no answer to trust about some addon: never taken as no update.
NSString *sp_addons_check_github_records(NSDictionary<NSString *, NSString *> *records, SPRedirect redirect, SPFetch fetch,
                                 NSString *_Nullable *_Nullable unsure);

// Resolves an action ("install", "install-batch", "update", "link", or "update-all") into pinned entry
// dictionaries without touching AddOns/ or the record (Foundation-only, testable against an injected fetch).
// For a GitHub release whose API omitted `digest`, downloads and verifies the archive into `staging` so
// confirmation displays and binds to its exact SHA-256.
NSArray<NSDictionary *> *_Nullable sp_addons_resolve_preview(NSString *action, NSString *argument, NSString *flavor,
                                                             NSDictionary *_Nullable catalog, NSString *game,
                                                             NSString *record, NSString *staging, SPFetch fetch,
                                                             NSString *_Nullable *_Nonnull problem);

// Deletes any temporary staged archives attached to previewed entries (e.g., when a confirmation is cancelled).
void sp_addons_discard_preview_staged(NSArray<NSDictionary *> *entries, NSString *staging);

// ---- the device's: each game's paths in the app's container, the catalog kept in Library/, and one serial
// queue for everything below (a download and its swap never interleave with another's), each `done` on the
// main queue with nil or what went wrong, for the person.

// The catalog as last downloaded (Library/spaddons-catalog.json), nil before the first.
NSDictionary *_Nullable sp_addons_cached_catalog(void);
// sp_addons_list and sp_addons_offered for the game, with that catalog; and the game's Interface/AddOns.
NSArray<NSDictionary *> *sp_addons_rows(NSString *flavor);
NSArray<NSDictionary *> *sp_addons_browse(NSString *flavor);
NSString *sp_addons_folder(NSString *flavor);
// Downloads the catalog and checks the game's GitHub links (sp_addons_check_github_records, and what it was unsure of).
void sp_addons_refresh(NSString *flavor, void (^done)(NSString *_Nullable problem, NSString *_Nullable unsure));
// Resolves an action ("install", "install-batch", "update", "link", or "update-all") into pinned entry
// dictionaries to preview (tag, repo, repo_id, asset name, URL, size, and SHA-256) without modifying AddOns/
// or the record.
void sp_addons_preview(NSString *flavor, NSString *action, NSString *argument,
                       void (^done)(NSArray<NSDictionary *> *_Nullable entries, NSString *_Nullable problem));
// Installs previously previewed entries in order on the addons queue, verifying against their pinned metadata.
void sp_addons_install_entries(NSString *flavor, NSArray<NSDictionary *> *entries,
                               void (^done)(NSString *_Nullable problem));
// Discards any staged preview downloads when the person cancels a confirmation alert.
void sp_addons_discard_preview(NSArray<NSDictionary *> *entries);
// `action` on `argument`: "install" a catalog id, "update" a row's id, "remove" a recorded id, "link" a GitHub
// link, or "update-all".
void sp_addons_run(NSString *flavor, NSString *action, NSString *argument, void (^done)(NSString *_Nullable problem));
// Whether a previous interrupted addon change for `flavor` left stuck staging backups blocking writes, and
// discarding them after explicit user confirmation in Settings.
BOOL sp_addons_has_stuck_recovery(NSString *flavor);
void sp_addons_clear_stuck_recovery(NSString *flavor, void (^done)(void));
// "Update addons automatically", for every game.
BOOL sp_addons_auto(void);
void sp_addons_set_auto(BOOL on);
// The start screen's check (launcher.m, before the start screen): when sp_addons_auto is on and at least
// one game has addons Slashplayed installed, checks at most every 3 hours (the catalog, each game's GitHub
// links, and updates of what Slashplayed installed). In the background, logged, never on the screen.
void sp_addons_background(NSArray<NSString *> *flavors);

// Reconciles pending staging journals before blocking swaps.
// After this, nothing is swapped into any game's AddOns, and nothing more is downloaded or unpacked for one (an
// install fails, leaving the game and its record as they were; a download under way is canceled): the launcher
// calls it once a game is picked, since the game reads its AddOns from then on, in this process. Waits for a
// swap already under way.
void sp_addons_hold(void);
// Undoes it, for the companion's tests: the launcher never does.
void sp_addons_unhold(void);

NS_ASSUME_NONNULL_END

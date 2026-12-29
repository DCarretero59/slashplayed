// Per-game WTF/Config.wtf CVar manager (spconfig.m): safe parser, allowlisted Gamepad Mode and
// graphics preset reader/writer, and symlink-refusing atomic file writer. Foundation only, so the
// companion's unit tests (ConfigPresetsTests) compile and test it directly on macOS.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Maximum Config.wtf size accepted when reading or writing on disk (1 MiB).
extern const NSUInteger SPConfigMaxFileBytes;

// Built-in mobile graphics presets written to WTF/Config.wtf.
typedef NS_ENUM(NSInteger, SPGraphicsPreset) {
    SPGraphicsPresetCustom = 0,     // Current CVars do not match a built-in preset (or no Config.wtf yet)
    SPGraphicsPresetBattery = 1,    // Battery / Handheld: low detail, 65% scale + FSR, no in-engine FPS cap
    SPGraphicsPresetBalanced = 2,   // Balanced: medium-high detail, 100% scale + FSR, no MSAA, no in-engine FPS cap
    SPGraphicsPresetHigh = 3,       // High: high detail, 100% scale + FSR, 2x MSAA, no in-engine FPS cap
    SPGraphicsPresetEndurance = 4,  // Cool 60 (Endurance): medium detail, 80% scale + FSR, tuned for low heat
};

// Optional per-game FSR 1.0 upscaling overlay layered on top of presets or Custom Config.wtf files.
// 85% render scale (0.85) with FSR 1.0 (ResampleQuality 3) and tuned RCAS sharpening
// (ResampleSharpness 0.5; in FSR 1.0 / WoW, 0.0 is sharpest and 2.0 is softest).
extern NSString *const SPConfigUpscalingRenderScale;
extern NSString *const SPConfigUpscalingResampleQuality;
extern NSString *const SPConfigUpscalingResampleSharpness;
extern const double SPConfigUpscalingScaleValue;

// Honest read-only view of a game's current render-scale / Upscaling state from Config.wtf.
typedef NS_ENUM(NSInteger, SPUpscalingStatus) {
    SPUpscalingStatusOff = 0,           // Native (1.0 / omitted) or unparseable scale; Upscaling off
    SPUpscalingStatusOn = 1,            // RenderScale ~0.85 with FSR 1.0 (ResampleQuality 3 / omitted)
    SPUpscalingStatusLowerPreset = 2,   // Active preset already renders below 0.85 (Cool 60: 80%, Battery: 65%)
    SPUpscalingStatusLowerInGame = 3,   // Custom/in-game RenderScale is already below 0.85 (never raised)
    SPUpscalingStatusCustomInGame = 4,  // Custom/in-game RenderScale (> 0.85 and != 1.0, or ~0.85 non-FSR)
};

// Display name for Settings UI ("Custom", "Battery / Handheld", "Cool 60 (Endurance)", "Balanced", "High").
NSString *sp_graphics_preset_name(SPGraphicsPreset preset);

// Stable slug for logs and Settings drills ("custom", "battery", "endurance", "balanced", "high").
NSString *sp_graphics_preset_slug(SPGraphicsPreset preset);

// Parses a slug ("battery", "endurance", "balanced", "high"); returns SPGraphicsPresetCustom otherwise.
SPGraphicsPreset sp_graphics_preset_from_slug(NSString *_Nullable slug);

// Explicit allowlist of Config.wtf CVar names that spconfig may inspect or modify, in canonical casing.
// Never includes account or realm identifiers (accountName, accountList, realmName, etc.).
NSArray<NSString *> *sp_config_allowlisted_cvars(void);

// Ordered list of graphics CVar names managed by graphics presets (canonical casing).
NSArray<NSString *> *sp_config_graphics_cvars(void);

// Ordered list of per-game cellular/network CVar names managed orthogonally from graphics presets.
NSArray<NSString *> *sp_config_network_cvars(void);

// Canonical CVar values for `preset` (empty dictionary for SPGraphicsPresetCustom).
NSDictionary<NSString *, NSString *> *sp_config_preset_cvars(SPGraphicsPreset preset);

// Parses ONLY allowlisted CVars from `text` (case-insensitive key match, last SET line wins;
// comments and unrelated CVars are ignored and never returned). Keys in the returned dictionary
// use canonical casing from sp_config_allowlisted_cvars().
NSDictionary<NSString *, NSString *> *sp_config_parse_managed(NSString *_Nullable text);

// Reads GamePadEnable from `text`: YES iff the effective allowlisted GamePadEnable value is "1",
// or (in the flavor-aware variant) when GamePadEnable is absent on Forever, whose compiled-in
// default is 1 (Retail and Classic flavors default to 0).
BOOL sp_config_gamepad_enabled_in_text(NSString *_Nullable text);
BOOL sp_config_gamepad_enabled_in_text_for_flavor(NSString *_Nullable text, NSString *_Nullable flavor);

// Reads per-game cellular/network CVars from `text`:
// - Fast Loading (Cellular): YES iff worldPreloadNonCritical == "0" (defers non-critical streaming assets).
// - Prefer IPv6: YES iff useIPv6 == "1" (allows native IPv6 on IPv6-only/5G cellular carriers).
BOOL sp_config_fast_loading_in_text(NSString *_Nullable text);
BOOL sp_config_ipv6_enabled_in_text(NSString *_Nullable text);

// Detects whether `text`'s allowlisted graphics CVars match a built-in preset, or returns
// SPGraphicsPresetCustom when missing or customized. Compares numeric graphics CVars with strict
// C-locale decimal parsing (matching e.g. "1.000000" to "1" and MSAAQuality "<n>,0"), tolerates
// WoW omitting CVars that equal the flavor's compiled-in defaults when all non-default preset CVars
// match, and preserves Balanced/High detection when the optional Upscaling overlay (RenderScale 0.85
// + FSR 1.0) is active on top. The flavor-aware variant uses Forever's own compiled-in defaults and
// tolerates absent graphicsViewDistance on Classic-engine flavors (classic_era, anniversary, classic).
SPGraphicsPreset sp_config_detect_preset_in_text(NSString *_Nullable text);
SPGraphicsPreset sp_config_detect_preset_in_text_for_flavor(NSString *_Nullable text, NSString *_Nullable flavor);

// Inspects `text` for the current Upscaling status and effective RenderScale (1.0 when omitted;
// -1.0 when present but malformed/unparseable). Never writes or mutates anything.
SPUpscalingStatus sp_config_detect_upscaling_in_text_for_flavor(NSString *_Nullable text,
                                                                NSString *_Nullable flavor,
                                                                double *_Nullable effectiveScaleOut);

// Human-readable Settings subtitle for the current Upscaling status (nil when Off at native 100%).
NSString *_Nullable sp_config_upscaling_note(SPUpscalingStatus status,
                                             SPGraphicsPreset preset,
                                             double effectiveScale);

// Pure text transform: updates or appends `updates` and removes any allowlisted CVars in `removals`
// (every key must be in sp_config_allowlisted_cvars(), every value must be safe single-line ASCII
// without quotes or control characters) in `text`, preserving all comments, unknown/unrelated lines,
// ordering, UTF-8 BOM, and line endings untouched. When updating an existing CVar that appears on
// multiple lines, updates the first occurrence in place and removes later duplicates of that CVar.
// Appended CVars follow `order` (if provided) then sorted remaining keys.
// Returns nil and sets *problem if any key or value is rejected.
NSString *_Nullable sp_config_apply_updates(NSString *_Nullable text,
                                            NSDictionary<NSString *, NSString *> *updates,
                                            NSArray<NSString *> *_Nullable order,
                                            NSString *_Nullable *_Nullable problem);
NSString *_Nullable sp_config_apply_updates_and_removals(NSString *_Nullable text,
                                                         NSDictionary<NSString *, NSString *> *_Nullable updates,
                                                         NSArray<NSString *> *_Nullable removals,
                                                         NSArray<NSString *> *_Nullable order,
                                                         NSString *_Nullable *_Nullable problem);

// Path-based file helpers (used by standalone tests; production launcher calls use the root-anchored
// `*_in_root` APIs below). Refuses `.` / `..` path components, symlinks on the immediate parent
// directory and target file (`O_NOFOLLOW`), non-regular files, NUL bytes, and files exceeding
// SPConfigMaxFileBytes (both on read and write). Missing file or missing parent folder (ENOENT)
// succeeds on read without creating anything.
NSDictionary<NSString *, NSString *> *_Nullable sp_config_read_managed_file(NSString *path,
                                                                            NSString *_Nullable *_Nullable problem);
BOOL sp_config_read_gamepad_file(NSString *path, NSString *_Nullable *_Nullable problem);
SPGraphicsPreset sp_config_read_preset_file(NSString *path, NSString *_Nullable *_Nullable problem);

// Atomic file update at `path`: creates missing trailing directories without following symlinks,
// preserves raw UTF-8 BOM(s) and non-UTF-8 bytes, uses atomic RENAME_EXCL when creating a missing
// file and best-effort pre-rename snapshot verification with retry when updating an existing file,
// and refuses output larger than SPConfigMaxFileBytes.
BOOL sp_config_update_file(NSString *path,
                           NSDictionary<NSString *, NSString *> *updates,
                           NSArray<NSString *> *_Nullable order,
                           NSString *_Nullable *_Nullable problem);
BOOL sp_config_set_gamepad_file(NSString *path, BOOL enabled, NSString *_Nullable *_Nullable problem);
BOOL sp_config_apply_preset_file(NSString *path, SPGraphicsPreset preset, NSString *_Nullable *_Nullable problem);

// Root-anchored flavor helpers for the launcher: anchor at `documentsDir` (refusing `.` / `..`
// components and trailing-slash symlink bypasses) and traverse _<flavor>_ -> WTF -> Config.wtf
// step-by-step using openat(..., O_NOFOLLOW) so symlinks on Documents, _<flavor>_, WTF, or
// Config.wtf are all refused. Validates `flavor` as [a-z0-9_]+.
NSDictionary<NSString *, NSString *> *_Nullable sp_config_read_managed_in_root(NSString *documentsDir,
                                                                               NSString *flavor,
                                                                               NSString *_Nullable *_Nullable problem);
BOOL sp_config_read_state_in_root(NSString *documentsDir,
                                  NSString *flavor,
                                  BOOL *gamepadOut,
                                  SPGraphicsPreset *presetOut,
                                  NSString *_Nullable *_Nullable problem);
BOOL sp_config_read_upscaling_in_root(NSString *documentsDir,
                                      NSString *flavor,
                                      SPUpscalingStatus *statusOut,
                                      double *_Nullable effectiveScaleOut,
                                      NSString *_Nullable *_Nullable problem);
BOOL sp_config_set_gamepad_in_root(NSString *documentsDir,
                                   NSString *flavor,
                                   BOOL enabled,
                                   NSString *_Nullable *_Nullable problem);
BOOL sp_config_apply_preset_in_root(NSString *documentsDir,
                                    NSString *flavor,
                                    SPGraphicsPreset preset,
                                    NSString *_Nullable *_Nullable problem);
// Applies `preset` while honoring an already-active Upscaling overlay on presets whose native scale
// exceeds 0.85 (Balanced, High). Presets already below 0.85 (Cool 60, Battery) always keep their own
// lower scale and never raise RenderScale to 0.85. When `backupOut` is non-NULL, sets it to the new
// preset's canonical restore dictionary if Upscaling remains active, or nil otherwise (only on success).
BOOL sp_config_apply_preset_preserving_upscaling_in_root(NSString *documentsDir,
                                                         NSString *flavor,
                                                         SPGraphicsPreset preset,
                                                         NSDictionary<NSString *, NSString *> *_Nullable *_Nullable backupOut,
                                                         NSString *_Nullable *_Nullable problem);
// Turns the optional 85% FSR 1.0 Upscaling overlay on or off atomically in Config.wtf.
// - Turning ON: if the current effective RenderScale is already strictly below 0.85 (Cool 60, Battery,
//   or an in-game scale such as 0.50/0.70), leaves Config.wtf untouched without raising the scale
//   (*backupOut = nil, returns YES). Otherwise snapshots the prior RenderScale, ResampleQuality, and
//   ResampleSharpness into *backupOut (empty string marks an absent CVar) and writes 0.85 / 3 / 0.8.
// - Turning OFF: if Config.wtf is currently at Upscaling On, restores `priorBackup` (removing CVars
//   that were previously absent, or restoring the active preset's / WoW's defaults when `priorBackup`
//   is nil). If the user already changed RenderScale in the game away from 0.85, leaves Config.wtf
//   untouched so the user's in-game choice wins. On write failure, returns NO without changing Config.wtf.
BOOL sp_config_set_upscaling_in_root(NSString *documentsDir,
                                     NSString *flavor,
                                     BOOL enabled,
                                     NSDictionary<NSString *, NSString *> *_Nullable priorBackup,
                                     NSDictionary<NSString *, NSString *> *_Nullable *_Nullable backupOut,
                                     NSString *_Nullable *_Nullable problem);
BOOL sp_config_read_network_state_in_root(NSString *documentsDir,
                                          NSString *flavor,
                                          BOOL *fastLoadingOut,
                                          BOOL *ipv6Out,
                                          NSString *_Nullable *_Nullable problem);
BOOL sp_config_set_fast_loading_in_root(NSString *documentsDir,
                                        NSString *flavor,
                                        BOOL enabled,
                                        NSString *_Nullable *_Nullable problem);
BOOL sp_config_set_ipv6_in_root(NSString *documentsDir,
                                NSString *flavor,
                                BOOL enabled,
                                NSString *_Nullable *_Nullable problem);

// Root-anchored atomic read-modify-write for launcher-owned Config.wtf updates (region, intro seed,
// first-run renderScale). Distinguishes missing (ENOENT) from unreadable/symlink/non-regular files
// (never overwriting an unreadable file as empty), preserves raw UTF-8 BOM(s) and non-UTF-8
// encoding, enforces SPConfigMaxFileBytes, and commits atomically via RENAME_EXCL on creation or
// best-effort pre-rename snapshot verification with retry on update. `transform` receives the
// current text ("" if !existed) and sets *writeOut = YES when the returned text should be written;
// returning nil aborts without writing. Callers must never inspect or log account-identifying CVars.
BOOL sp_config_transform_in_root(NSString *documentsDir,
                                 NSString *flavor,
                                 NSString *_Nullable (^transform)(NSString *text, BOOL existed, BOOL *writeOut),
                                 NSString *_Nullable *_Nullable problem);

// Root-anchored safe removal of <documentsDir>/_<flavor>_/WTF/Config.wtf for Reset Game Settings.
// Refuses symlinks on Documents, _<flavor>_, or WTF, and removes Config.wtf via unlinkat without
// following a symlink at Config.wtf itself. Sets *removedOut to YES if an entry existed and was
// removed, NO if already absent.
BOOL sp_config_remove_in_root(NSString *documentsDir,
                              NSString *flavor,
                              BOOL *_Nullable removedOut,
                              NSString *_Nullable *_Nullable problem);

// First-run iPhone render-scale seed (launcher.m's default_render_scale): appends
// `SET RenderScale "0.5"` if and only if Config.wtf does not already specify RenderScale AND does
// not already match a built-in graphics preset (such as High with default RenderScale omitted).
// Sets *seededOut to YES when "0.5" was written; returns NO and sets *problem on read/write error
// (never overwriting an unreadable or symlinked Config.wtf).
BOOL sp_config_seed_default_renderscale_in_root(NSString *documentsDir,
                                                NSString *flavor,
                                                BOOL *_Nullable seededOut,
                                                NSString *_Nullable *_Nullable problem);

NS_ASSUME_NONNULL_END

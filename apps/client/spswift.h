// The launcher's Objective-C and Swift, each to the other. build-launcher.sh gives it to swiftc as the
// bridging header (-import-objc-header), so the Swift screens (spstartscreen.swift, spsettings.swift, spsignin.swift, ...) call the launcher's
// logic through these C functions; the Objective-C imports it for the Swift side's own C entry points
// (@_cdecl). The logic stays in Objective-C: the companion's tests compile some of it for the Mac
// (spcdn.m), and the credential rules (CLAUDE.md) are kept where they're already kept (splogin.m).
// Swift only shows what these return.
#import <UIKit/UIKit.h>
#import "spconfig.h"  // Per-game Gamepad Mode and Graphics Preset (spsettings.swift)
#import "splogo.h"  // the start screen's logo (spstartscreen.swift)
#import "../../shims/appkit/spthermal.h"  // Display > Frame Rate and Thermal Saver keys and normalization
#import "../../shims/appkit/sphud.h"      // Display > Performance Overlay key

NS_ASSUME_NONNULL_BEGIN

// launcher.m
void sp_launch_say(NSString *s);
NSString *sp_flavor_name(NSString *flavor);
// The build a game starts with (Version, Build Key, ...): its client's stamp, and where the client came from
// (*source: "mac", "updated", "installed", or nil). nil without a client.
NSDictionary<NSString *, NSString *> *_Nullable sp_game_build(NSString *flavor, NSString *_Nullable *_Nonnull source);
// Whether the device has the game: its client, or game data whose client the next start gets. NO for a game
// the start screen offers to install.
BOOL sp_game_has_image(NSString *flavor);
NSString *sp_game_reset(NSString *flavor);
// Per-game WTF/Config.wtf Gamepad Mode and Graphics Preset (spconfig.m). Reads never create or modify
// Config.wtf; setters write atomically, refuse symlinks, log only the flavor, preset/toggle name, and
// a generic failure category on error (never account or unrelated Config.wtf values), and return nil
// on success or a user-facing error.
NSString *_Nullable sp_game_config_read(NSString *flavor, BOOL *gamepad, SPGraphicsPreset *preset);
NSString *_Nullable sp_game_upscaling_read(NSString *flavor, SPUpscalingStatus *status, double *effectiveScale);
NSString *_Nullable sp_game_set_gamepad(NSString *flavor, BOOL enabled);
NSString *_Nullable sp_game_set_graphics_preset(NSString *flavor, SPGraphicsPreset preset);
NSString *_Nullable sp_game_set_upscaling(NSString *flavor, BOOL enabled);
NSString *_Nullable sp_game_network_read(NSString *flavor, BOOL *fastLoading, BOOL *ipv6);
NSString *sp_game_fast_loading_mode(NSString *flavor, BOOL configFastLoading);
NSString *_Nullable sp_game_set_fast_loading_mode(NSString *flavor, NSString *mode);
NSString *_Nullable sp_game_set_ipv6(NSString *flavor, BOOL enabled);
// The game's region and languages (spcdn.h's sp_game_region: Region, Text, Speech, Source, Default, Mac).
NSDictionary<NSString *, NSString *> *sp_game_region_now(NSString *flavor);
// Settings' Region: `region` saved as the pick, or "" to delete it (Follow Mac, or Automatic), applied from the
// game's next start. A line for the log.
NSString *sp_game_set_region(NSString *flavor, NSString *region);
// spcdn.m: the regions offered (us, eu, kr, tw) and what a person reads for one (Americas, Europe, ...).
NSArray<NSString *> *sp_regions(void);
NSString *sp_region_name(NSString *region);

// spapple.m. The renewal's word for the start screen (sp_profiles_note: nil when there's nothing to say), when
// the app stops opening (sp_profile_expiry_details, nil when it can't tell, plus limiting profile TTL and
// whether the signing certificate caps expiry), and the saved Apple token's stated expiry and forget action
// (a line for the log). Never the token, team ID, certificate hash, or anything personal.
NSString *_Nullable sp_profiles_note(void);
NSDate *_Nullable sp_profile_expiry_details(NSInteger *_Nullable ttlDaysOut, BOOL *_Nullable certLimitsOut);
NSDate *_Nullable sp_apple_token_expiry(void);
NSString *sp_apple_token_forget(void);
// spapple.m. Whether the start screen's note offers the Apple sign-in (the last renewal had no token it could
// use), whether the last renewal failed (so the signing badge doesn't promise auto-renewal), whether the certificate is gone,
// and the sign-in's
// screen, to present full screen: `done` gets whether a token was kept, once it's gone.
BOOL sp_profiles_need_signin(void);
BOOL sp_profiles_renew_failed(void);
BOOL sp_profiles_certificate_gone(void);
UIViewController *sp_apple_signin(void (^done)(BOOL signedIn));

// spaddons.m (spaddons.h says more): Settings' Addons pages. Each game's rows and the catalog's addons for it
// (dictionaries: sp_addons_list's and sp_addons_offered's), its AddOns folder, the catalog's refresh, preview
// and pinned install of resolved entries, an action ("install", "install-batch", "update", "remove", "link",
// "update-all") on the addons' queue, and the "Update Automatically" switch. `done` comes on the main queue,
// with what went wrong, if anything.
NSArray<NSDictionary *> *sp_addons_rows(NSString *flavor);
NSArray<NSDictionary *> *sp_addons_browse(NSString *flavor);
NSString *sp_addons_folder(NSString *flavor);
void sp_addons_refresh(NSString *flavor, void (^done)(NSString *_Nullable problem, NSString *_Nullable unsure));
void sp_addons_preview(NSString *flavor, NSString *action, NSString *argument,
                       void (^done)(NSArray<NSDictionary *> *_Nullable entries, NSString *_Nullable problem));
void sp_addons_install_entries(NSString *flavor, NSArray<NSDictionary *> *entries,
                               void (^done)(NSString *_Nullable problem));
void sp_addons_discard_preview(NSArray<NSDictionary *> *entries);
void sp_addons_run(NSString *flavor, NSString *action, NSString *argument, void (^done)(NSString *_Nullable problem));
BOOL sp_addons_has_stuck_recovery(NSString *flavor);
void sp_addons_clear_stuck_recovery(NSString *flavor, void (^done)(void));
BOOL sp_addons_auto(void);
void sp_addons_set_auto(BOOL on);
BOOL sp_addons_has_github_token(void);
NSString *_Nullable sp_addons_set_github_token(NSString *token);
BOOL sp_addons_clear_github_token(void);

// spvpn.m: the tunnel interfaces of the VPNs connected now (the Settings drill `vpn-choice` logs them), and
// whether the person chose to always switch to Slashplayed's VPN over another VPN (Settings clears it).
NSArray<NSString *> *sp_vpn_others(void);
BOOL sp_vpn_always(void);
void sp_vpn_clear_always(void);

// spjit.m: "iPad", "iPhone", or "Vision Pro"; and the relaunch to the start screen (Settings' `relaunch` drill
// runs it as a game's Exit Game does), which hands it to the JIT helper and returns: the caller then exits.
NSString *sp_device_noun(void);
void sp_relaunch(void);

// spvpn.m: one-shot LocalDevVPN readiness probe (no polling, no Bonjour), cancellation when the start screen
// dismisses, and opening LocalDevVPN via its verified enable URL (completion says whether it opened).
void sp_vpn_probe_start(void (^done)(int err));
void sp_vpn_probe_cancel(void);
void sp_vpn_open_app(void (^done)(BOOL opened));

// splogin.m. The email is the one sign-in value that leaves it, for Show Email: never logged.
BOOL sp_login_saved(void);
NSString *_Nullable sp_login_email(void);
BOOL sp_login_forget(void);
UIViewController *sp_login_screen(void (^done)(BOOL saved));
// splogin.m: each game's WoW account, for a Battle.net login with several: Settings' field, nil for none (the game
// asks), and saving it ("" for none), which returns what's wrong with it, or nil. Shown only in that field, never logged.
NSString *_Nullable sp_game_account(NSString *flavor);
NSString *_Nullable sp_game_account_set(NSString *flavor, NSString *name);

// spstart.m: Goodmountain at `size` points for the default text size, scaled like `style` up to `maximum`
// (the system font when it's missing).
UIFont *sp_face(CGFloat size, UIFontTextStyle style, CGFloat maximum, UITraitCollection *traits);
// spstart.m: the logo's S (splogo.h's path), in the icon's 1024-unit space.
UIBezierPath *sp_logo_s(void);
// spstart.m: an HTML license's text (the Rust standard library's notices), for the license page.
NSString *sp_html_text(NSString *html);

// spsettings.swift. The Settings sheet over the start screen, opening in `drill`'s state ($SP_START_DRILL)
// when one is given, calling `closed` once it's gone; and hiding the email it shows, when a game starts.
// spsignin.swift. The sign-in screen; splogin.m's `entered` checks and keeps what's typed (nil when it took
// them, else what to say), and `cancel` gives it Cancel (Settings' Sign In…).
UIViewController *sp_signin_screen(NSString *noun, NSString *_Nullable (^entered)(NSString *email, NSString *password),
                                   void (^_Nullable cancel)(void));
// spapplescreen.swift. The Apple sign-in's screen; spapple.m's blocks run it: `begin` with what's typed (nil
// when it took them, else what to say), `answer` with a 2FA answer ("code", "sms" with a number's id,
// "devices", "resend"), `cancel` and `finish` to close it. sp_apple_screen_show gives it the next step.
UIViewController *sp_apple_screen(NSString *noun, NSString *server,
                                  NSString *_Nullable (^begin)(NSString *email, NSString *password, NSString *server),
                                  void (^answer)(NSString *kind, NSInteger number, NSString *code), void (^cancel)(void),
                                  void (^finish)(void));
void sp_apple_screen_show(UIViewController *screen, NSDictionary *step);
// sppairscreen.swift, spvpnscreen.swift, spstyle.swift: the waiting screens (sppair.m's, spvpn.m's) and
// their status line.
UIViewController *sp_pair_screen(NSString *_Nullable (^send)(NSString *code), void (^renew)(void));
void sp_pair_ask(UIViewController *screen, BOOL ask);
UIViewController *sp_vpn_screen(NSString *noun, BOOL localDevVPN, BOOL hasTunnel, void (^turnOn)(void),
                                void (^useOwn)(BOOL always), void (^keepMine)(void));
void sp_vpn_refused(UIViewController *screen, BOOL refused);
void sp_screen_status(UIViewController *screen, NSString *text);
// sppatchscreen.swift: the newer-build screen (sppatch.m's). `choose` gets the index of the button tapped;
// sp_patch_show sets what it says (no buttons: a spinner) and clears the status line.
UIViewController *sp_patch_screen(void (^choose)(NSInteger index));
void sp_patch_show(UIViewController *screen, NSString *heading, NSString *message, NSString *_Nullable note,
                   NSArray<NSString *> *buttons);

// spstartscreen.swift. The start screen for `flavors` (flavors.plist's order), the `installable` ones
// reading "Install <game>", calling `pick` with the one tapped; and the Settings sheet over it in `drill`'s
// state ($SP_START_DRILL).
UIViewController *sp_start_screen(NSArray<NSString *> *flavors, NSArray<NSString *> *installable, void (^pick)(NSString *flavor));
void sp_start_settings(UIViewController *screen, NSString *drill);

UIViewController *sp_settings_sheet(NSArray<NSString *> *flavors, NSString *_Nullable drill, void (^closed)(void));
void sp_settings_hide_email(void);

NS_ASSUME_NONNULL_END

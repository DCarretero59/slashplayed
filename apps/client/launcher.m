// The device app's main executable. Each game's client is its unchanged arm64 slice in the app's data
// container, Library/spgames/wow-<flavor> (an MH_EXECUTE, unsigned: the Mac companion copies it there, with
// its build's stamp spbuild-<flavor>, its .build.info row spbuildinfo-<flavor>, and spsource-<flavor>, the
// one word for where it came from; or the device fetches it, sppatch.m). The launcher picks a game, tells the
// libSystem shim which Documents/ folder is its install root ($SP_SYSTEM_FLAVOR), gets the on-device JIT
// helper attached (spjit.m; on failure the scene says why and the client isn't loaded), and loads the client
// with spguest, its own loader (spguestlaunch.m, spguest.c): visionOS won't exec or spawn another
// executable, and dyld won't dlopen an MH_EXECUTE. Nothing signs the client, so updating or installing a game
// on the device needs no signing identity, and a game patch never means a new app.
// The flavor is $SP_LAUNCH_FLAVOR (the companion's Play and run.sh pass it), else the one picked on the start
// screen (spstart.m, every other launch, even with one game; its gear opens the app's Settings, which show
// each game's build and where it came from, sp_game_build, and reset its settings, sp_game_reset), else the
// last one run, else the first. flavors.plist, in the app, has their names and order: the start screen offers
// every game it lists, the ones the device has nothing of as "Install <game>" (sp_games).
// First it deletes the game files the Mac companion listed in Library/spdelete.txt (devicectl can't
// delete): CASC index files a patch replaced, before the client opens the indexes, and archives no
// ticked game uses. Then it writes the space left on the device to Library/spfree.txt, for the companion's
// free space and its check that a copy fits (write_free_space). It retires a Library/spgames file that isn't
// a client spguest can load (an image an older Slashplayed assembled and signed there, an MH_BUNDLE, or a cut
// short copy: sp_slice_retire, which also deletes what an older one's signing left beside it), and deletes the
// signing identity an older one kept (forget_identity). Before the
// start screen, a leftover login.txt in any game's folder is deleted (splogin.m). Once the flavor is picked: a
// game with game data but no client (an upgrade, whose images were retired) gets its data's own build of the
// client from Blizzard's CDN ("Getting <game> ready", sppatch.m), and one with neither is installed. On an
// iPhone the game's render scale gets its first-run default (default_render_scale), a launch with no
// arguments gets the last ones saved for the flavor, else Battle.net's (launch_arguments), the client's
// build stamp is logged against the game data's (image_build), and the patch service is asked whether a
// newer build is out (sppatch.m: a screen says so, and whether this Slashplayed can run it, from the new
// client's imports; then Play Anyway, or Update, which puts the new build's slice in place). A kept newer
// build's slice that the client has since caught up with is deleted (retire_caught_up). The private hooks
// spguest needs are checked before the start screen (sp_guest_hooks_problem), so nothing is downloaded for a
// load that can't work, and the file before the sign-in (sp_guest_preflight), so a launch that can't load
// says why first. Before the helper attaches, splogin.m decides how the game signs in (the saved
// Battle.net sign-in, asked for once, or a token the companion relayed), and writes login.txt just before the
// client loads. From then until the client's first frame, the scene shows a loading screen (the AppKit
// shim's sp_uikit_loading).
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#import <Security/Security.h>
#import "spaddons.h"  // sp_addons_background, sp_addons_hold
#import "spcdn.h"  // sp_table_row, sp_build_info_for_image, sp_flavor_info, sp_slice_retire, sp_delete_listed
#import "spindexes.h"  // the CDN indexes the client would fetch first
#import "spconfig.h"  // per-game Gamepad Mode and Graphics Preset (Settings)
#import "spgpuident.h"  // SP_GPU_IDENT, an experiment

static void say(NSString *s) {
    fprintf(stderr, "[sp:launch] %s\n", s.UTF8String);
}

void sp_launch_say(NSString *s) { say(s); }  // spjit.m, sppair.m, and spvpn.m log through it
NSString *sp_jit_attach(void (^pump)(double));  // spjit.m
void sp_net_wait(void (^pump)(double), NSString *region);  // spvpn.m
void sp_net_monitor_start(void);  // spvpn.m
BOOL sp_net_is_cellular_now(void);  // spvpn.m
NSArray<NSDictionary *> *sp_jit_profiles(NSArray<NSData *> *install, void (^pump)(double), NSString **problem);  // spjit.m
NSString *sp_apple_token_import(void);  // spapple.m
NSString *sp_apple_token_describe(void);  // spapple.m
NSString *sp_signer_record(void);  // spapple.m

void sp_profiles_renew(void (^pump)(double));  // spapple.m
void sp_profiles_warn(void (^*pump)(double));  // spapple.m

// The profiles drill ($SP_PROFILES_DRILL, run.sh): before the helper attaches, installs every
// Documents/spprofiles/*.mobileprovision through the helper's misagent (sp_jit_profiles), or with none there
// only lists this app's profiles. (Renewing from Apple is sp_profiles_renew, every launch: SP_RENEW=now.)
static NSString *profiles_drill(void (^pump)(double)) {
    NSMutableArray<NSData *> *install = [NSMutableArray array];
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/spprofiles"];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        if (![name.pathExtension isEqual:@"mobileprovision"]) continue;
        NSData *d = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:name]];
        if (d) [install addObject:d];
    }
    say([NSString stringWithFormat:@"profiles drill: %lu to install", (unsigned long)install.count]);
    NSString *problem = nil;
    NSArray *mine = sp_jit_profiles(install, pump, &problem);
    if (mine) say([NSString stringWithFormat:@"profiles drill: %lu of this app's on the device", (unsigned long)mine.count]);
    return problem;
}
NSString *sp_device_noun(void);  // spjit.m
NSString *sp_guest_hooks_problem(void);  // spguestlaunch.m
NSString *sp_guest_preflight(NSString *path);  // spguestlaunch.m
int sp_guest_main(NSString *path, int argc, char **argv, void (^detached)(void), NSString **problem);
void sp_login_clear(NSArray<NSString *> *flavors);  // splogin.m
NSMutableData *sp_login_prepare(BOOL token, void (^*pump)(double), NSString **problem);
BOOL sp_login_write(NSString *flavor, NSMutableData *bytes);
void sp_login_game_account(NSString *flavor, BOOL relayed);
UIFont *sp_face(CGFloat size, UIFontTextStyle style, CGFloat maximum, UITraitCollection *traits);  // spstart.m
NSString *sp_pick_flavor(NSArray<NSString *> *flavors, NSSet<NSString *> *installable, void (^*pump)(double));  // spstart.m
NSDictionary<NSString *, NSString *> *sp_patch_check(NSString *flavor, NSString *image, NSDictionary<NSString *, NSString *> *stamp,
                                                    NSDictionary<NSString *, NSString *> *choice, void (^*pump)(double));  // sppatch.m
NSString *sp_patch_install(NSString *flavor, NSDictionary<NSString *, NSString *> *choice,
                           NSDictionary<NSString *, NSString *> *_Nullable data, BOOL back, void (^*pump)(double), NSString **problem);

// The app's flavors.plist (apps/client/flavors.plist: also scripts/flavor.sh's and the companion's), in
// its order: each flavor's id, name, and Battle.net's arguments. Empty (logged) if it can't be read.
static NSArray<NSDictionary *> *flavor_entries(void) {
    static NSArray<NSDictionary *> *entries;
    if (entries) return entries;
    entries = [NSArray arrayWithContentsOfFile:
               [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"flavors.plist"]];
    if (!entries) {
        say(@"no flavors.plist in the app");
        entries = @[];
    }
    return entries;
}

static NSDictionary *flavor_entry(NSString *flavor) {
    for (NSDictionary *e in flavor_entries())
        if ([e[@"id"] isEqual:flavor]) return e;
    return nil;
}

NSDictionary *sp_flavor_entry(NSString *flavor) { return flavor_entry(flavor); }  // sppatch.m (the client's path)

NSString *sp_flavor_name(NSString *flavor) { return flavor_entry(flavor)[@"name"] ?: flavor; }  // spstart.m

// UIKit before the client is loaded (spuikit.m's sp_uikit_early: the scene, until it's active), and the
// pump that keeps it running while the launcher waits. On iOS always, for the launch watchdog; on visionOS
// only when the launcher needs a screen to wait on a person (sppair.m, spvpn.m). Once: later calls return the same
// pump. nil (logged) when the AppKit shim can't start it.
void (^sp_launch_uikit(void))(double) {
    static void (^pump)(double);
    if (pump) return pump;
    NSString *appkit = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/libspAppKit.dylib"];
    void *ak = dlopen(appkit.fileSystemRepresentation, RTLD_NOW);
    void (*early)(double) = ak ? (void (*)(double))dlsym(ak, "sp_uikit_early") : NULL;
    void (*uikit_wait)(double) = ak ? (void (*)(double))dlsym(ak, "sp_uikit_wait") : NULL;
    if (!early || !uikit_wait) {
        say([NSString stringWithFormat:@"no early UIKit: %s", dlerror()]);
        return nil;
    }
    early(10);
    pump = ^(double seconds) { uikit_wait(seconds); };
    return pump;
}

// Why the game can't load when the companion's last copy of game files stopped before it finished: its
// Library/spcopying.txt (GameFiles.copyMarker) still says "copying". A copy replaces the archives the
// device's client streamed before it sends the indexes that point into them, so a store cut short in
// between has every game quit about 3 s in as "damaged" (the iPhone, 2026-10-29); the next Play finishes
// it. A marker saying the copy finished is deleted. nil: the game data is whole.
// Finished, the copy may have come while the start screen was up, with a list of what the store it replaced left
// behind: that goes now, or the game would read those indexes instead of the new ones.
static NSString *copy_unfinished(void) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/spcopying.txt"];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (![text isEqual:@"copying\n"]) {
        NSString *deleted = sp_delete_listed(NSHomeDirectory()), *index = sp_listed_index_left(NSHomeDirectory());
        if (deleted) say(deleted);
        if (index) {
            say([NSString stringWithFormat:@"%@ is from game data that was replaced, and can't be deleted", index]);
            return [NSString stringWithFormat:@"Old game data on this %@ couldn't be deleted, and the game would read it instead "
                                              @"of the new.\n\nRestart this %@, then open Slashplayed again.", sp_device_noun(), sp_device_noun()];
        }
        if (text) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
        return nil;
    }
    say(@"the last copy of game files stopped before it finished");
    return [NSString stringWithFormat:@"The last copy of game files from your Mac to this %@ stopped before it finished, "
                                      @"so the game data here is incomplete.\n\nOn your Mac, press Play in Slashplayed "
                                      @"Companion with this %@ connected: it finishes the copy.", sp_device_noun(), sp_device_noun()];
}

// The bytes free for the app (what the Settings app shows, which counts space iOS can clear), then the
// bytes free outright (the measure lockdown gives the Mac, without that space), in decimal, as of this
// start, a line each. The companion adds their difference to lockdown's figure to show Settings' figure now
// (Device.freeSpaceNow): lockdown alone read 610 GB on an iPhone whose Settings said 805 GB (rc9 run).
static void write_free_space(void) {
    NSURL *home = [NSURL fileURLWithPath:NSHomeDirectory()];
    NSDictionary *values = [home resourceValuesForKeys:@[NSURLVolumeAvailableCapacityForImportantUsageKey,
                                                         NSURLVolumeAvailableCapacityKey] error:nil];
    NSNumber *free = values[NSURLVolumeAvailableCapacityForImportantUsageKey];
    NSNumber *outright = values[NSURLVolumeAvailableCapacityKey];
    if (!free) return;
    NSString *text = outright ? [NSString stringWithFormat:@"%@\n%@\n", free, outright] : free.stringValue;
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/spfree.txt"];
    [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    say([NSString stringWithFormat:@"%.1f GB free (%.1f GB without what iOS can clear)", free.doubleValue / 1e9,
                                   outright.doubleValue / 1e9]);
}

// Settings in the game's Config.wtf (`SET name "value"` lines): each of `cvars` ({name, value}) the file
// doesn't have is added. A value the game or a person set stays. Makes the file (and WTF/) if there's none.
// Uses spconfig's rooted O_NOFOLLOW atomic transaction so symlinks, non-UTF-8 bytes, and BOMs are handled
// safely and an unreadable Config.wtf is never overwritten as empty. The names it set, empty for none; nil
// if it couldn't read or write the file. (The region's three are sp_config_with_region's: game_region.)
static NSArray<NSString *> *config_seed(NSString *flavor, NSArray<NSArray<NSString *> *> *cvars) {
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    __block NSArray<NSString *> *added = @[];
    NSString *problem = nil;
    BOOL ok = sp_config_transform_in_root(docs, flavor, ^NSString *(NSString *text, BOOL existed, BOOL *writeOut) {
        (void)existed;
        NSMutableArray<NSString *> *nowAdded = [NSMutableArray array];
        NSString *out = text ?: @"";
        for (NSArray<NSString *> *cvar in cvars) {
            NSString *line = [NSString stringWithFormat:@"SET %@ \"%@\"", cvar[0], cvar[1]];
            if ([out rangeOfString:[NSString stringWithFormat:@"SET %@ ", cvar[0]] options:NSCaseInsensitiveSearch].location != NSNotFound) continue;
            if (out.length && ![out hasSuffix:@"\n"]) out = [out stringByAppendingString:@"\n"];
            out = [out stringByAppendingFormat:@"%@\n", line];
            [nowAdded addObject:cvar[0]];
        }
        added = [nowAdded copy];
        *writeOut = (nowAdded.count > 0);
        return out;
    }, &problem);
    if (!ok && problem) say([NSString stringWithFormat:@"config seed %@: %@", flavor, problem]);
    return ok ? added : nil;
}

// An iPhone renders at 2x by default (spwindow.m), for a readable UI; the game's own render scale at 50%
// keeps the 3D world near 1x's GPU cost. Set once per flavor, only if Config.wtf doesn't have RenderScale
// and doesn't already match a graphics preset (such as High with default RenderScale omitted), so a change
// in Settings or the game sticks (the game drops the line again when it's set back to 100%, which is why
// it's once: Library/sprenderscale-<flavor> records it). Not when the backing scale is below 2 (Settings >
// Display, or SP_SCALE): the AppKit shim's sp_backing_scale says which, so the precedence is in one place.
// On iOS that library is already loaded (sp_launch_uikit).
static void default_render_scale(NSString *flavor) {
    if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPhone) return;
    NSString *appkit = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/libspAppKit.dylib"];
    void *ak = dlopen(appkit.fileSystemRepresentation, RTLD_NOW);
    double (*backing)(void) = ak ? (double (*)(void))dlsym(ak, "sp_backing_scale") : NULL;
    if (!backing) {
        say([NSString stringWithFormat:@"no backing scale to seed the render scale by: %s", dlerror()]);
        return;
    }
    if (backing() < 2) return;  // the shim logs which (its first read)
    NSString *home = NSHomeDirectory();
    NSString *mark = [home stringByAppendingPathComponent:[@"Library/sprenderscale-" stringByAppendingString:flavor]];
    if ([NSFileManager.defaultManager fileExistsAtPath:mark]) return;
    NSString *docs = [home stringByAppendingPathComponent:@"Documents"];
    BOOL seeded = NO;
    NSString *problem = nil;
    if (!sp_config_seed_default_renderscale_in_root(docs, flavor, &seeded, &problem)) {
        say([NSString stringWithFormat:@"couldn't set the game's render scale to 50%% (%@)", problem ?: @"unknown"]);
        return;
    }
    if (seeded) say(@"set the game's render scale to 50% (first run on this iPhone)");
    [@"" writeToFile:mark atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

// The intro movie is marked as seen on a game's first launch on the device (no playIntroMovie in its
// Config.wtf yet), always. A game's first session on an empty store does the client's own setup of its
// data first, and the intro it starts then never plays: the client never asks the CDN for the movie's
// data (every other request goes out and succeeds), so it waits on a black screen with its download bar
// for as long as it's left (15 and 53 minutes on the iPhone, Retail). The next session, with the same
// store, plays it at once. So no first launch plays the intro; it's still in the game's Cinematics menu.
// playIntroMovie is the last expansion whose intro played (99 is past every one, and the game keeps it).
// SP_SKIP_INTRO=1 (agent and dev runs: run.sh, the companion's -skip-intro) also answers Retail's Screen
// Narrator question, which waits for Enable or Disable: the narrator settings are what Disable writes.
// Never without the switch: people answer the narrator question themselves. Only lines the file doesn't
// have, so a value the game or a person set stays. The photosensitivity warning is left alone: it
// dismisses itself.
static void skip_intro(NSString *flavor) {
    BOOL agent = [NSProcessInfo.processInfo.environment[@"SP_SKIP_INTRO"] isEqual:@"1"];
    NSMutableArray<NSArray<NSString *> *> *cvars = [NSMutableArray arrayWithObject:@[@"playIntroMovie", @"99"]];
    if (agent) [cvars addObjectsFromArray:@[@[@"showScreenNarrationDialog", @"0"], @[@"accessibilityScreenNarrationEnabled", @"0"]]];
    NSArray<NSString *> *added = config_seed(flavor, cvars);
    if (!added) say(@"skip intro: couldn't write Config.wtf");
    else if (added.count)
        say([NSString stringWithFormat:@"skip intro: set %@ in Config.wtf%@", [added componentsJoinedByString:@", "],
                                       agent ? @"" : @" (the game's first launch here)"]);
    else if (agent) say(@"skip intro: Config.wtf already has the intro and narrator settings");
}

// The game folder's .flavor.info, which names its product (sp_flavor_info), as Battle.net and the companion
// write it, every start before the client loads. Classic Era, TBC Anniversary, and MoP Classic are one client
// (as are Retail and Forever), and it reads the file to know which game it is: without it, it read another
// game's static data, and TBC Anniversary stopped on the loading screen with #134, "Invalid schema
// WOWSTATIC_5_5_4_… for Table StartupFiles" (MoP Classic's; the iPhone, 2026-10-31 and 11-07). The companion
// sends it only for the games ticked for the device, so a game whose image came another way (a dev build has
// them all) had none, and nothing put it back. Written only when it isn't already this.
static void flavor_info(NSString *flavor) {
    NSString *product = flavor_entry(flavor)[@"product"], *text = sp_flavor_info(product);
    NSString *folder = [NSHomeDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"Documents/_%@_", flavor]];
    NSString *info = [folder stringByAppendingPathComponent:@".flavor.info"];
    if ([[NSString stringWithContentsOfFile:info encoding:NSUTF8StringEncoding error:nil] isEqual:text]) return;
    BOOL had = [NSFileManager.defaultManager fileExistsAtPath:info];
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    say([text writeToFile:info atomically:YES encoding:NSUTF8StringEncoding error:nil]
            ? [NSString stringWithFormat:@"flavor: wrote _%@_/.flavor.info (%@), which %@", flavor, product,
                                         had ? @"named another product" : @"was missing"]
            : [NSString stringWithFormat:@"flavor: couldn't write _%@_/.flavor.info: the game may not start", flavor]);
}

// .build.info's (or a stamp's) row for a product. nil if there's no file or row.
static NSDictionary<NSString *, NSString *> *build_info_row(NSString *path, NSString *product) {
    return sp_table_row([NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil], @"Product", product);
}

// ---- the region a game plays in (issues #34 and #132; spcdn.h says how it's decided)

static NSString *home_path(NSString *relative) { return [NSHomeDirectory() stringByAppendingPathComponent:relative]; }

static NSString *read_text(NSString *path) {
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
}

// The region a person picked in Settings (one word; only sp_game_set_region writes it), and the Mac install's row
// for the game (Product, Branch, Tags: the companion sends it at every Play, GameFiles.macRegion).
static NSString *picked_path(NSString *flavor) { return home_path([@"Library/sppickedregion-" stringByAppendingString:flavor]); }
static NSString *mac_region_path(NSString *flavor) { return home_path([@"Library/spmacregion-" stringByAppendingString:flavor]); }

static NSString *games_path(NSString *name, NSString *flavor) {
    return home_path([NSString stringWithFormat:@"Library/spgames/%@%@", name, flavor]);
}

// The locales the client's build ships (spgames/spshipped-<flavor>, space-separated), as the last install or
// Update on the device read them from its install manifest; nil when not known (the Mac copied the client).
static NSString *shipped_path(NSString *flavor) { return games_path(@"spshipped-", flavor); }

// Where the game's client came from (Library/spgames/spsource-<flavor>, one word): "mac" (the companion
// copied it), "updated" or "installed" (the device fetched it: sppatch.m), or nil without one.
static NSString *client_source(NSString *flavor) {
    NSString *word = [read_text(games_path(@"spsource-", flavor)) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return word.length ? word : nil;
}

static NSDictionary<NSString *, NSString *> *data_build(NSString *flavor);

// The game's region and languages now (sp_game_region): the pick, else the Mac's, else the device's region,
// worked out here and never saved. A Mac game from before the companion sent spmacregion-<flavor> (an older
// companion's Play) has the Mac's row in the game data's .build.info, when the Mac copied the client. Reads
// those files and the device's region and languages; logs nothing. $SP_REGION_COUNTRY (an ISO country code) and
// $SP_REGION_LANGUAGES (BCP 47, comma-separated) stand in for the device's, for tests (run.sh passes them): a
// test device's own region is the owner's.
NSArray<NSString *> *sp_device_languages(void) {  // sppatch.m too
    NSString *test = NSProcessInfo.processInfo.environment[@"SP_REGION_LANGUAGES"];
    return test.length ? [test componentsSeparatedByString:@","] : NSLocale.preferredLanguages;
}

NSDictionary<NSString *, NSString *> *sp_game_region_now(NSString *flavor) {
    NSString *test = NSProcessInfo.processInfo.environment[@"SP_REGION_COUNTRY"];
    NSString *country = test.length ? test : [NSLocale.currentLocale objectForKey:NSLocaleCountryCode];
    NSString *mac = read_text(mac_region_path(flavor));
    if (!mac && [client_source(flavor) isEqual:@"mac"]) mac = read_text(home_path(@"Documents/.build.info"));
    NSString *shipped = [read_text(shipped_path(flavor)) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return sp_game_region(flavor_entry(flavor)[@"product"] ?: @"", read_text(picked_path(flavor)), mac,
                          shipped.length ? [shipped componentsSeparatedByString:@" "] : nil, country, sp_device_languages());
}

// spgames/spshipped-<flavor> from the tag names of the build's install manifest (sppatch.m's install and Update),
// its locales only, so a region picked later gets a language the build has (Classic's have no itIT).
void sp_game_shipped_write(NSString *flavor, NSArray<NSString *> *tags) {
    NSMutableArray<NSString *> *locales = [NSMutableArray array];
    for (NSString *t in tags)
        if ([t rangeOfString:@"^[a-z]{2}[A-Z]{2}$" options:NSRegularExpressionSearch].location != NSNotFound) [locales addObject:t];
    [NSFileManager.defaultManager createDirectoryAtPath:home_path(@"Library/spgames") withIntermediateDirectories:YES attributes:nil error:nil];
    if (![[[locales componentsJoinedByString:@" "] stringByAppendingString:@"\n"] writeToFile:shipped_path(flavor) atomically:YES
                                                                                   encoding:NSUTF8StringEncoding error:nil])
        say([NSString stringWithFormat:@"region: couldn't write Library/spgames/spshipped-%@", flavor]);
}

// The region line diagnostics carry: "region: forever plays in eu (Europe, picked on device), text deDE, speech deDE".
static NSString *region_line(NSString *flavor, NSDictionary<NSString *, NSString *> *choice) {
    return [NSString stringWithFormat:@"region: %@ plays in %@ (%@, %@), text %@, speech %@%@", flavor, choice[@"Region"],
                                      sp_region_name(choice[@"Region"]), sp_region_source_name(choice[@"Source"]), choice[@"Text"],
                                      choice[@"Speech"], choice[@"Mac"] && ![choice[@"Mac"] isEqual:choice[@"Region"]]
                                          ? [NSString stringWithFormat:@"; the Mac's is %@", choice[@"Mac"]] : @""];
}

// Settings' Region: `region` saved as the pick (Library/sppickedregion-<flavor>), or with "" the pick deleted, so
// the game follows the Mac (or the device's region) again. The next start does the rest (region_sync,
// game_region, build_info_for_image), and so does every start after. A line for the log.
NSString *sp_game_set_region(NSString *flavor, NSString *region) {
    NSDictionary<NSString *, NSString *> *was = sp_game_region_now(flavor);
    NSError *e = nil;
    if (!region.length) {
        [NSFileManager.defaultManager removeItemAtPath:picked_path(flavor) error:nil];
    } else if (![sp_regions() containsObject:region]) {
        return [NSString stringWithFormat:@"region %@: %@ isn't a region", flavor, region];
    } else if (![[region stringByAppendingString:@"\n"] writeToFile:picked_path(flavor) atomically:YES encoding:NSUTF8StringEncoding error:&e]) {
        return [NSString stringWithFormat:@"region %@: couldn't write Library/sppickedregion-%@ (%@ %ld)", flavor, flavor, e.domain, (long)e.code];
    }
    NSDictionary<NSString *, NSString *> *now = sp_game_region_now(flavor);
    return [NSString stringWithFormat:@"region %@ (Settings): %@ (%@, %@), text %@; was %@ (%@)", flavor, now[@"Region"],
                                      sp_region_name(now[@"Region"]), sp_region_source_name(now[@"Source"]), now[@"Text"],
                                      was[@"Region"], sp_region_source_name(was[@"Source"])];
}

// The row kept beside the game's Library/spgames image (its Branch and Tags) and the image's stamp (its Branch)
// in the game's region, if a pick, a Mac's Play, or an Update since the last start left them in another. Nothing
// decides the region from them, but they say it, and the companion pulls the stamps. Before the image is chosen, so the patch check, the load, and the start-time
// .build.info rewrite (build_info_for_image) all see one region. region: lines.
static void region_sync(NSString *flavor, NSDictionary<NSString *, NSString *> *choice) {
    NSString *product = flavor_entry(flavor)[@"product"], *spgames = home_path(@"Library/spgames");
    NSString *tags = choice[@"Tags"];
    for (NSArray *file in @[@[@"spbuildinfo-", @{@"Branch": choice[@"Region"], @"Tags": tags}],
                            @[@"spbuild-", @{@"Branch": choice[@"Region"]}]]) {
        NSString *path = [spgames stringByAppendingPathComponent:[file[0] stringByAppendingString:flavor]];
        NSString *text = sp_table_with(read_text(path), product, file[1]);
        if (!text) continue;
        say([text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]
                ? [NSString stringWithFormat:@"region: Library/spgames/%@%@ is in %@ now", file[0], flavor, choice[@"Region"]]
                : [NSString stringWithFormat:@"region: couldn't write Library/spgames/%@%@", file[0], flavor]);
    }
}

// The region and languages the game plays in, in its Config.wtf, before every launch (sp_config_with_region).
// Started by Battle.net, the client takes them from Battle.net's launch options in its prefs (net.battle),
// which nothing writes on the device; without those it falls back on Config.wtf's portal, textLocale, and
// audioLocale. With neither it opens its region picker, a Mac nib the device doesn't have, so the client exits
// by itself (code 255), and saves all three as "" on its way out, so every later launch of that game exits the
// same way. A Config.wtf without them is easy to come by: a game's first launch has none (the companion
// sends none, so that it can't replace a player's), Reset Game Settings deletes it, and those blanks. So every
// launch adds any that are missing and replaces any that are "", from the game's region (`choice`). A value
// already set stays (a person's own choice in the game, or the game's), except that a portal that isn't the
// game's region gets all three replaced: a game whose region the device decides and that Settings moved, or a
// Mac game whose row says another region than Config.wtf. That one is the Mac's Battle.net moving it, or an
// older companion's first Config.wtf, which said "us" whatever the Mac's region, so a game copied from a Mac in
// Europe signed in to the Americas, where the account may have no game (likely issue #94's "no active
// account"). Not a Mac game whose row and stamp say no region ("default"): nothing says the portal is wrong.
static void game_region(NSString *flavor, NSDictionary<NSString *, NSString *> *choice) {
    __block NSArray<NSString *> *set = @[];
    NSString *problem = nil;
    BOOL ok = sp_config_transform_in_root(home_path(@"Documents"), flavor, ^NSString *(NSString *text, BOOL existed, BOOL *writeOut) {
        NSArray<NSString *> *changed = nil;
        NSString *next = sp_config_with_region(existed ? text : nil, choice, &changed);
        set = changed ?: @[];
        *writeOut = (set.count > 0);
        return next;
    }, &problem);
    if (!ok) {
        say([NSString stringWithFormat:@"region: couldn't update Config.wtf (%@); the game may ask for a region it can't show, and exit",
                                       problem ?: @"unknown"]);
    } else if (set.count) {
        say([NSString stringWithFormat:@"region: set %@ in Config.wtf (%@, text %@, speech %@, from %@)",
                                       [set componentsJoinedByString:@", "], choice[@"Region"], choice[@"Text"], choice[@"Speech"],
                                       choice[@"Source"]]);
    }
}

// The stamp beside a client image (spbuild-<flavor>), its product's row; nil without one or without its Build Key.
static NSDictionary<NSString *, NSString *> *stamp_beside(NSString *image, NSString *flavor) {
    NSDictionary<NSString *, NSString *> *stamp = build_info_row(
        [image.stringByDeletingLastPathComponent stringByAppendingPathComponent:[@"spbuild-" stringByAppendingString:flavor]],
        flavor_entry(flavor)[@"product"]);
    return stamp[@"Build Key"].length ? stamp : nil;
}

// The game's client: its unchanged slice, which spguest loads (spguestlaunch.m).
static NSString *library_image(NSString *flavor) { return games_path(@"wow-", flavor); }

// The client and its stamp, when both are there: the stamp is written last (the companion's copy and
// sppatch.m's update), so a client with one is whole. nil otherwise.
static NSDictionary<NSString *, NSString *> *client_build(NSString *flavor) {
    NSString *image = library_image(flavor);
    return [NSFileManager.defaultManager fileExistsAtPath:image] ? stamp_beside(image, flavor) : nil;
}

// The game data's .build.info row for the game (the Mac's copy of it, or an earlier install's), when it names
// a build: what a game with data and no client gets its client for (sppatch.m's sp_patch_install).
static NSDictionary<NSString *, NSString *> *data_build(NSString *flavor) {
    NSDictionary<NSString *, NSString *> *row = build_info_row(home_path(@"Documents/.build.info"), flavor_entry(flavor)[@"product"]);
    return row[@"Build Key"].length && row[@"CDN Key"].length ? row : nil;
}

// The build the client is: its stamp, spbuild-<flavor> beside wow-<flavor> (the companion's
// ClientAssembly.Stamp, seed-client.sh, and sppatch.m write it: a one-row table shaped like .build.info). Logged against the game data's
// (Documents/.build.info), since the two can disagree today: a new image with the old data, or the
// reverse, after a patch reached one but not the other. Versions only. nil without a stamp.
static NSDictionary<NSString *, NSString *> *image_build(NSString *image, NSString *flavor) {
    NSString *product = flavor_entry(flavor)[@"product"];
    NSDictionary<NSString *, NSString *> *stamp = stamp_beside(image, flavor);
    if (!stamp) {
        say([NSString stringWithFormat:@"build: no stamp for %@ beside its image (built before stamps?)", product ?: flavor]);
        return nil;
    }
    NSDictionary<NSString *, NSString *> *data = build_info_row(
        [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/.build.info"], product);
    if (!data)
        say([NSString stringWithFormat:@"build: image %@ %@; the game data's .build.info has no %@ row",
                                       product, stamp[@"Version"], product]);
    else if ([data[@"Build Key"] isEqual:stamp[@"Build Key"]])
        say([NSString stringWithFormat:@"build: image and game data are both %@ %@", product, stamp[@"Version"]]);
    else
        say([NSString stringWithFormat:@"build: MISMATCH: image %@ %@, game data %@%@", product, stamp[@"Version"], data[@"Version"],
                                       [data[@"Version"] isEqual:stamp[@"Version"]] ? @" (same version, another build)" : @""]);
    return stamp;
}

// The game data's .build.info row for the client (Library/spgames/wow-<flavor>), just before spguest loads it:
// the row kept beside it (spgames/spbuildinfo-<flavor>: sppatch.m's, or the companion's copy's) when
// Documents/.build.info's isn't that build's. On every launch: one that put the client there may have stopped
// before the client loaded, and the game data may have been emptied under it. Without the row, an install in
// an empty container streams with nothing naming its build, and the client stops with #134, "Invalid schema …
// for Table StartupFiles" (issue #36). For a game whose region the device decides (`choice` from its region
// file), the row is in that region too, and is written again when a Settings change left it in another, so
// the old row's region doesn't come back. Versions only.
static void build_info_for_image(NSString *flavor, NSString *image, NSDictionary<NSString *, NSString *> *stamp,
                                 NSDictionary<NSString *, NSString *> *choice) {
    NSString *product = flavor_entry(flavor)[@"product"], *dir = image.stringByDeletingLastPathComponent;
    NSString *info = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/.build.info"], *why = nil;
    NSDictionary<NSString *, NSString *> *region = @{@"Branch": choice[@"Region"], @"Tags": choice[@"Tags"]};
    NSString *text = sp_build_info_for_image(
        [NSString stringWithContentsOfFile:info encoding:NSUTF8StringEncoding error:nil], product,
        [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:[@"spbuildinfo-" stringByAppendingString:flavor]]
                                  encoding:NSUTF8StringEncoding error:nil],
        [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:[@"spbuild-" stringByAppendingString:flavor]]
                                  encoding:NSUTF8StringEncoding error:nil], region, &why);
    if (why) say([NSString stringWithFormat:@"update: .build.info's %@ row isn't the image's %@, and %@: the game may not start",
                                            product, stamp[@"Version"], why]);
    if (!text) return;
    say([text writeToFile:info atomically:YES encoding:NSUTF8StringEncoding error:nil]
            ? [NSString stringWithFormat:@"update: .build.info's %@ row is %@ now%@", product, stamp[@"Version"],
                                         region ? [@" in " stringByAppendingString:region[@"Branch"]] : @""]
            : @"update: couldn't write .build.info");
}

// Starts fetching the CDN indexes the client's build names and the game data lacks (spindexes.m), from the row the
// client will read: the one kept beside it, else the game data's own when it's that build's. nil, and the client
// fetches them all itself, with $SP_FETCH_INDEXES=0 (run.sh, to time a start without it) or no row for the build.
static SPIndexFetch *fetch_indexes(NSString *flavor, NSDictionary<NSString *, NSString *> *stamp) {
    if ([NSProcessInfo.processInfo.environment[@"SP_FETCH_INDEXES"] isEqual:@"0"]) {
        say(@"indexes: left to the game (SP_FETCH_INDEXES=0)");
        return nil;
    }
    NSDictionary<NSString *, NSString *> *row = build_info_row(games_path(@"spbuildinfo-", flavor), flavor_entry(flavor)[@"product"]);
    if (![row[@"Build Key"] isEqual:stamp[@"Build Key"]]) row = data_build(flavor);
    if (!stamp || ![row[@"Build Key"] isEqual:stamp[@"Build Key"]] || !row[@"CDN Key"].length) {
        say(@"indexes: left to the game (no .build.info row for its build)");
        return nil;
    }
    NSArray<NSURL *> *servers = sp_cdn_servers(@{@"Path": row[@"CDN Path"] ?: @"", @"Hosts": row[@"CDN Hosts"] ?: @"",
                                                 @"Servers": row[@"CDN Servers"] ?: @""});
    void (^cancel)(void) = nil;
    SPFetch fetch = sp_index_session(&cancel);
    SPIndexFetch *f = [[SPIndexFetch alloc] initWithData:home_path(@"Documents/Data") scratch:home_path(@"Library/spindexes")
                                                 servers:servers cdnConfig:row[@"CDN Key"] fetch:fetch cancel:cancel
                                                     log:^(NSString *line) { say(line); }];
    [f start];
    return f;
}

// A newer build's slice the patch check kept (Library/spslice/, sppatch.m) once the client has caught up
// with it (sp_update_caught_up: the same Build Key or version, or a later one), as after the companion
// copied that build's client or a later one: it would only be fetched for nothing. The stamp first, so a
// slice left behind is never taken for its build. The patch drill ($SP_PATCH_DRILL, sppatch.m) keeps it:
// its "newer" build is the client's own, so it always counts as caught up, and every drill launch fetched
// the same 45 MB again (the rc9 run). The next start without the drill retires it.
static void retire_caught_up(NSString *flavor, NSDictionary<NSString *, NSString *> *stamp) {
    if (NSProcessInfo.processInfo.environment[@"SP_PATCH_DRILL"].length) return;
    NSString *product = flavor_entry(flavor)[@"product"], *home = home_path(@"Library/spslice");
    NSString *keptStamp = [home stringByAppendingPathComponent:[@"spbuild-" stringByAppendingString:flavor]];
    NSDictionary<NSString *, NSString *> *kept = build_info_row(keptStamp, product);
    if (!sp_update_caught_up(stamp, kept)) return;
    NSString *file = [home stringByAppendingPathComponent:[flavor stringByAppendingString:@".arm64"]];
    unsigned long long size = [NSFileManager.defaultManager attributesOfItemAtPath:file error:nil].fileSize;
    [NSFileManager.defaultManager removeItemAtPath:keptStamp error:nil];
    [NSFileManager.defaultManager removeItemAtPath:file error:nil];
    say([NSString stringWithFormat:@"update: retired Library/spslice %@ %@ (%.1f MB): the client is %@", product, kept[@"Version"],
                                   size / 1e6, stamp[@"Version"]]);
}

// The signing identity Slashplayed 1.4 and earlier kept for Update Games on This Device (its keychain items,
// under their own service, and what the companion pushed or the launcher wrote beside them), deleted at
// every start where there is any: updates and installs on the device sign nothing now. Not Library/spidentity,
// the small identity file login needs from the Mac. Names only in the log, never what they held. Kept for two
// releases after 1.5, then removed with the files' names.
// Reads a regular file via O_NOFOLLOW | O_NONBLOCK without TOCTOU; sets *errOut on failure (0 on success).
NSMutableData *sp_read_regular_file(NSString *path, size_t maxBytes, int *errOut) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) { if (errOut) *errOut = errno; return nil; }
    struct stat st;
    if (fstat(fd, &st) != 0) {
        int e = errno;
        close(fd);
        if (errOut) *errOut = e;
        return nil;
    }
    if (!S_ISREG(st.st_mode) || st.st_size < 0 || (uint64_t)st.st_size > maxBytes) {
        close(fd);
        if (errOut) *errOut = EFTYPE;
        return nil;
    }
    NSMutableData *out = [NSMutableData dataWithCapacity:(NSUInteger)st.st_size];
    uint8_t buf[4096];
    for (;;) {
        ssize_t n = read(fd, buf, sizeof buf);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) {
            int e = errno;
            close(fd);
            memset_s(buf, sizeof buf, 0, sizeof buf);
            if (out.length) memset_s(out.mutableBytes, out.length, 0, out.length);
            if (errOut) *errOut = e;
            return nil;
        }
        if (n == 0) break;
        if (out.length + (NSUInteger)n > maxBytes) {
            close(fd);
            memset_s(buf, sizeof buf, 0, sizeof buf);
            if (out.length) memset_s(out.mutableBytes, out.length, 0, out.length);
            if (errOut) *errOut = EFBIG;
            return nil;
        }
        [out appendBytes:buf length:(NSUInteger)n];
    }
    memset_s(buf, sizeof buf, 0, sizeof buf);
    close(fd);
    if (errOut) *errOut = 0;
    return out;
}

// A credential's file overwritten with zeros, then deleted (CLAUDE.md: "zeroed and deleted"), refusing to
// follow symlinks (symlinks are still unlinked without touching their target). Returns YES if an entry
// existed at `path`; if `wipedOut` is non-NULL, sets it to YES only if overwrite, fsync, and unlink all
// completed cleanly.
BOOL sp_wipe_file(NSString *path, BOOL *wipedOut) {
    const char *p = path.fileSystemRepresentation;
    struct stat lst;
    if (lstat(p, &lst) != 0) {
        if (wipedOut) *wipedOut = (errno == ENOENT);
        return NO;
    }
    BOOL ok = YES;
    int fail_err = 0;
    if (S_ISREG(lst.st_mode)) {
        int fd = open(p, O_WRONLY | O_NOFOLLOW | O_NONBLOCK);
        if (fd >= 0) {
            struct stat st;
            if (fstat(fd, &st) != 0) {
                ok = NO; fail_err = errno;
            } else if (S_ISREG(st.st_mode)) {
                if (st.st_size < 0 || st.st_size > (1 << 20)) {
                    ok = NO; fail_err = EFBIG;
                } else if (st.st_size > 0) {
                    static const char zero[4096];
                    for (off_t o = 0; o < st.st_size;) {
                        size_t chunk = (size_t)MIN((off_t)sizeof zero, st.st_size - o);
                        ssize_t w = pwrite(fd, zero, chunk, o);
                        if (w < 0 && errno == EINTR) continue;
                        if (w <= 0) { ok = NO; fail_err = (w < 0 && errno) ? errno : EIO; break; }
                        o += w;
                    }
                    if (fsync(fd) != 0) { ok = NO; if (!fail_err) fail_err = errno; }
                }
            }
            close(fd);
        } else if (errno != ENOENT && errno != ELOOP) {
            ok = NO; fail_err = errno;
        }
    }
    if (unlink(p) != 0 && errno != ENOENT) { ok = NO; if (!fail_err) fail_err = errno; }
    if (!ok) errno = fail_err ?: EIO;
    if (wipedOut) *wipedOut = ok;
    return YES;
}

// Hardens a credential file on device through an O_NOFOLLOW descriptor (no path TOCTOU): 0600 permissions,
// optional Data Protection class (1 = Class A Complete, 3 = Class C CompleteUntilFirstUserAuthentication,
// 0 = leave unchanged), and best-effort backup exclusion (cfprefsd may rewrite prefs files atomically).
void sp_protect_credential_file(NSString *path, int protectionClass) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return;
    struct stat st;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
        fchmod(fd, 0600);
#if !TARGET_OS_OSX
        if (protectionClass > 0 && fcntl(fd, F_SETPROTECTIONCLASS, protectionClass) < 0) {
            say([NSString stringWithFormat:@"protect: couldn't set class %d on %@ (errno %d)",
                                           protectionClass, path.lastPathComponent, errno]);
        }
#endif
        [[NSURL fileURLWithPath:path] setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    }
    close(fd);
}

static void forget_identity(void) {
    NSMutableArray<NSString *> *gone = [NSMutableArray array];
    OSStatus st = SecItemDelete((__bridge CFDictionaryRef) @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                                                             (__bridge id)kSecAttrService: @"Slashplayed signing identity"});
    if (st == errSecSuccess) [gone addObject:@"its keychain items"];
    else if (st != errSecItemNotFound) say([NSString stringWithFormat:@"identity: the old signing identity's keychain items weren't deleted (OSStatus %d)", (int)st]);
    // The .p12 and its password are zeroed first; the rest (the identity's description, the forget request, its
    // profile) are no secret.
    for (NSString *name in @[@"spidentity.p12", @"spidentity.pass"])
        if (sp_wipe_file(home_path([@"Library" stringByAppendingPathComponent:name]), NULL))
            [gone addObject:[@"Library/" stringByAppendingString:name]];
    for (NSString *name in @[@"spidentity.txt", @"spidentity.forget", @"spprofile.mobileprovision"])
        if ([NSFileManager.defaultManager removeItemAtPath:home_path([@"Library" stringByAppendingPathComponent:name]) error:nil])
            [gone addObject:[@"Library/" stringByAppendingString:name]];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"sp_identity_forgotten"];
    if (gone.count)
        say([NSString stringWithFormat:@"identity: deleted the signing identity an older Slashplayed kept for game updates (%@)",
                                       [gone componentsJoinedByString:@", "]]);
}

// The build a game starts with, for the Settings sheet's Games section (spsettings.swift): its client's stamp,
// and *source where the client came from (client_source: "mac", "updated", "installed", or nil); nil
// without a client. Only reads: the start does the retiring and fetching.
NSDictionary<NSString *, NSString *> *sp_game_build(NSString *flavor, NSString **source) {
    *source = client_source(flavor);
    return client_build(flavor);
}

// For the start screen and the Settings sheet too: whether the device has the game, so it plays without an
// install: its client, or game data whose client the next start gets for it (sp_patch_install).
BOOL sp_game_has_image(NSString *flavor) { return client_build(flavor) || data_build(flavor); }

// The Settings sheet's Reset Game Settings (spstart.m): deletes the game's WTF/Config.wtf (its graphics, sound,
// and other settings) and its render scale's first-run marker, so the next start seeds both as on a first
// launch (default_render_scale, skip_intro). WTF/Account/ (keybindings, macros, addons' SavedVariables) is
// kept. A line for the log.
NSString *sp_game_reset(NSString *flavor) {
    if (!flavor_entry(flavor)) return [NSString stringWithFormat:@"reset %@: unknown game", flavor];
    NSMutableArray<NSString *> *deleted = [NSMutableArray array], *failed = [NSMutableArray array];
    BOOL removedConfig = NO;
    NSString *problem = nil;
    if (sp_config_remove_in_root(home_path(@"Documents"), flavor, &removedConfig, &problem)) {
        if (removedConfig) [deleted addObject:@"Config.wtf"];
    } else {
        [failed addObject:[NSString stringWithFormat:@"Config.wtf (%@)", problem ?: @"unknown"]];
    }
    NSString *mark = home_path([@"Library/sprenderscale-" stringByAppendingString:flavor]);
    if ([NSFileManager.defaultManager fileExistsAtPath:mark]) {
        NSError *error = nil;
        if ([NSFileManager.defaultManager removeItemAtPath:mark error:&error]) [deleted addObject:mark.lastPathComponent];
        else [failed addObject:[NSString stringWithFormat:@"%@ (%@)", mark.lastPathComponent, error.localizedDescription]];
    }
    [NSUserDefaults.standardUserDefaults removeObjectForKey:[@"sp_fast_loading_mode_" stringByAppendingString:flavor]];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:[@"sp_upscaling_backup_" stringByAppendingString:flavor]];
    if (failed.count) return [NSString stringWithFormat:@"reset %@: couldn't delete %@", flavor, [failed componentsJoinedByString:@", "]];
    return [NSString stringWithFormat:@"reset %@ (Settings): deleted %@; WTF/Account kept", flavor,
                                      deleted.count ? [deleted componentsJoinedByString:@" and "] : @"nothing (already the defaults)"];
}

// Per-game WTF/Config.wtf Gamepad Mode and Graphics Preset (spsettings.swift -> spconfig.m).
// Privacy (CLAUDE.md): logs only the flavor, action, and generic error category — never any
// Config.wtf content or non-allowlisted CVar values.
static NSString *config_user_error(NSString *problem, BOOL writing) {
    if ([problem rangeOfString:@"symbolic link"].location != NSNotFound) {
        return writing ? @"Couldn’t update Config.wtf because the file or folder is a link."
                       : @"Couldn’t read Config.wtf because the file or folder is a link.";
    }
    return writing ? @"Couldn’t update Config.wtf. Check the game’s WTF folder in Files."
                   : @"Couldn’t read Config.wtf. Check the game’s WTF folder in Files.";
}

static NSString *upscaling_backup_key(NSString *flavor) {
    return [@"sp_upscaling_backup_" stringByAppendingString:flavor];
}

NSString *sp_game_config_read(NSString *flavor, BOOL *gamepad, SPGraphicsPreset *preset) {
    *gamepad = NO;
    *preset = SPGraphicsPresetCustom;
    if (!flavor_entry(flavor)) return @"Unknown game.";
    NSString *problem = nil;
    if (!sp_config_read_state_in_root(home_path(@"Documents"), flavor, gamepad, preset, &problem)) {
        return config_user_error(problem ?: @"", NO);
    }
    return nil;
}

NSString *sp_game_upscaling_read(NSString *flavor, SPUpscalingStatus *status, double *effectiveScale) {
    *status = SPUpscalingStatusOff;
    *effectiveScale = 1.0;
    if (!flavor_entry(flavor)) return @"Unknown game.";
    NSString *problem = nil;
    if (!sp_config_read_upscaling_in_root(home_path(@"Documents"), flavor, status, effectiveScale, &problem)) {
        return config_user_error(problem ?: @"", NO);
    }
    return nil;
}

NSString *sp_game_set_gamepad(NSString *flavor, BOOL enabled) {
    if (!flavor_entry(flavor)) return @"Unknown game.";
    NSString *problem = nil;
    if (sp_config_set_gamepad_in_root(home_path(@"Documents"), flavor, enabled, &problem)) {
        say([NSString stringWithFormat:@"gamepad %@ (Settings): %@", flavor, enabled ? @"on" : @"off"]);
        return nil;
    }
    say([NSString stringWithFormat:@"gamepad %@ (Settings): failed (%@)", flavor, problem ?: @"unknown"]);
    return config_user_error(problem ?: @"", YES);
}

NSString *sp_game_set_graphics_preset(NSString *flavor, SPGraphicsPreset preset) {
    if (!flavor_entry(flavor)) return @"Unknown game.";
    if (preset == SPGraphicsPresetCustom) return nil;
    NSString *problem = nil;
    NSDictionary<NSString *, NSString *> *nextBackup = nil;
    if (sp_config_apply_preset_preserving_upscaling_in_root(home_path(@"Documents"), flavor, preset, &nextBackup, &problem)) {
        if (nextBackup) {
            [NSUserDefaults.standardUserDefaults setObject:nextBackup forKey:upscaling_backup_key(flavor)];
        } else {
            [NSUserDefaults.standardUserDefaults removeObjectForKey:upscaling_backup_key(flavor)];
        }
        // Record the render-scale marker so first-run iPhone seeding never overrides a chosen preset
        // (even after WoW omits a default 1.0 RenderScale on exit). Reset Game Settings clears it.
        if (![@"" writeToFile:home_path([@"Library/sprenderscale-" stringByAppendingString:flavor])
                   atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            say([NSString stringWithFormat:@"graphics %@ (Settings): couldn't write Library/sprenderscale-%@", flavor, flavor]);
        }
        say([NSString stringWithFormat:@"graphics %@ (Settings): %@%@",
                                       flavor, sp_graphics_preset_slug(preset),
                                       nextBackup ? @" (upscaling on)" : @""]);
        return nil;
    }
    say([NSString stringWithFormat:@"graphics %@ (Settings): failed (%@)", flavor, problem ?: @"unknown"]);
    return config_user_error(problem ?: @"", YES);
}

NSString *sp_game_set_upscaling(NSString *flavor, BOOL enabled) {
    if (!flavor_entry(flavor)) return @"Unknown game.";
    NSDictionary *raw = [NSUserDefaults.standardUserDefaults dictionaryForKey:upscaling_backup_key(flavor)];
    NSDictionary<NSString *, NSString *> *priorBackup = [raw isKindOfClass:NSDictionary.class] ? raw : nil;
    NSDictionary<NSString *, NSString *> *nextBackup = nil;
    NSString *problem = nil;
    if (sp_config_set_upscaling_in_root(home_path(@"Documents"), flavor, enabled, priorBackup, &nextBackup, &problem)) {
        if (nextBackup) {
            [NSUserDefaults.standardUserDefaults setObject:nextBackup forKey:upscaling_backup_key(flavor)];
        } else {
            [NSUserDefaults.standardUserDefaults removeObjectForKey:upscaling_backup_key(flavor)];
        }
        say([NSString stringWithFormat:@"upscaling %@ (Settings): %@", flavor, enabled ? @"on" : @"off"]);
        return nil;
    }
    say([NSString stringWithFormat:@"upscaling %@ (Settings): failed (%@)", flavor, problem ?: @"unknown"]);
    return config_user_error(problem ?: @"", YES);
}

NSString *sp_game_network_read(NSString *flavor, BOOL *fastLoading, BOOL *ipv6) {
    *fastLoading = NO;
    *ipv6 = NO;
    if (!flavor_entry(flavor)) return @"Unknown game.";
    NSString *problem = nil;
    if (!sp_config_read_network_state_in_root(home_path(@"Documents"), flavor, fastLoading, ipv6, &problem)) {
        return config_user_error(problem ?: @"", NO);
    }
    return nil;
}

static NSString *fast_loading_mode_key(NSString *flavor) {
    return [@"sp_fast_loading_mode_" stringByAppendingString:flavor];
}

// Per-game Fast Loading mode: "on" (default: defers non-critical preloading on both Wi-Fi and
// cellular to cut ~1.5 GB of peak zoning RAM and stay well under iOS's background Jetsam ceiling),
// "auto" (enabled on cellular/hotspot, restored on Wi-Fi), or "off" (always off).
NSString *sp_game_fast_loading_mode(NSString *flavor, BOOL configFastLoading) {
    (void)configFastLoading;
    if (!flavor_entry(flavor)) return @"on";
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:fast_loading_mode_key(flavor)];
    if ([saved isEqualToString:@"on"] || [saved isEqualToString:@"auto"] || [saved isEqualToString:@"off"])
        return saved;
    return @"on";
}

NSString *sp_game_set_fast_loading_mode(NSString *flavor, NSString *mode) {
    if (!flavor_entry(flavor)) return @"Unknown game.";
    NSString *norm = ([mode isEqualToString:@"auto"] || [mode isEqualToString:@"off"]) ? mode : @"on";
    BOOL enabled = [norm isEqualToString:@"on"] ? YES
                 : [norm isEqualToString:@"off"] ? NO
                 : sp_net_is_cellular_now();
    NSString *problem = nil;
    if (sp_config_set_fast_loading_in_root(home_path(@"Documents"), flavor, enabled, &problem)) {
        [NSUserDefaults.standardUserDefaults setObject:norm forKey:fast_loading_mode_key(flavor)];
        say([NSString stringWithFormat:@"fast loading %@ (Settings): %@ (config %@)",
                                       flavor, norm, enabled ? @"on" : @"off"]);
        return nil;
    }
    say([NSString stringWithFormat:@"fast loading %@ (Settings): failed (%@)", flavor, problem ?: @"unknown"]);
    return config_user_error(problem ?: @"", YES);
}

// Reconciles worldPreloadNonCritical right before WoW starts (after sp_net_wait finishes and any
// Airplane Mode / VPN toggle settles) for all modes ("on", "auto", "off"), writing Config.wtf only
// when the on-disk state differs.
static void apply_fast_loading_mode(NSString *flavor) {
    BOOL curFast = NO, curIPv6 = NO;
    NSString *problem = nil;
    if (!sp_config_read_network_state_in_root(home_path(@"Documents"), flavor, &curFast, &curIPv6, &problem)) return;
    NSString *mode = sp_game_fast_loading_mode(flavor, curFast);
    BOOL want = [mode isEqualToString:@"on"] ? YES
              : [mode isEqualToString:@"off"] ? NO
              : sp_net_is_cellular_now();
    if (curFast == want) return;
    if (sp_config_set_fast_loading_in_root(home_path(@"Documents"), flavor, want, &problem)) {
        say([NSString stringWithFormat:@"fast loading %@ (%@): %@ (%@)",
                                       flavor, mode, want ? @"on" : @"off",
                                       [mode isEqualToString:@"auto"] ? (want ? @"cellular" : @"wifi") : @"policy"]);
    } else {
        say([NSString stringWithFormat:@"fast loading %@ (%@): failed (%@)", flavor, mode, problem ?: @"unknown"]);
    }
}

NSString *sp_game_set_ipv6(NSString *flavor, BOOL enabled) {
    if (!flavor_entry(flavor)) return @"Unknown game.";
    NSString *problem = nil;
    if (sp_config_set_ipv6_in_root(home_path(@"Documents"), flavor, enabled, &problem)) {
        say([NSString stringWithFormat:@"ipv6 %@ (Settings): %@", flavor, enabled ? @"on" : @"off"]);
        return nil;
    }
    say([NSString stringWithFormat:@"ipv6 %@ (Settings): failed (%@)", flavor, problem ?: @"unknown"]);
    return config_user_error(problem ?: @"", YES);
}

// As Battle.net launches each flavor, less the launch credentials it adds (flavors.plist).
static NSArray<NSString *> *battle_net_arguments(NSString *flavor) {
    return flavor_entry(flavor)[@"arguments"] ?: @[@"-launcherlogin"];
}

// A launch from the home screen (or an on-device debugger) has no arguments, but the client needs the ones
// Battle.net gives the Mac client (-launcherlogin, -uid, game mode), which the companion passes on. So a
// launch with arguments saves them per flavor (Library/splaunch-args-<flavor>, one per line), and a launch
// with none replays the last saved, else Battle.net's. Only their count is logged. -launcherlogin is the
// one that matters: without it the client reads login.txt but doesn't sign in from it, and stops at its
// login screen (docs/research.md). A relayed token isn't among them (it's Library/spnetbattle.plist), so
// a replay carries no stale credential.
static void launch_arguments(NSString *flavor, int *argc, char ***argv) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
                      [@"Library/splaunch-args-" stringByAppendingString:flavor]];
    if (*argc > 1) {
        NSMutableArray<NSString *> *args = [NSMutableArray array];
        for (int i = 1; i < *argc; i++) [args addObject:@((*argv)[i])];
        [[args componentsJoinedByString:@"\n"] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    NSString *saved = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    NSArray<NSString *> *args = saved.length ? [saved componentsSeparatedByString:@"\n"] : battle_net_arguments(flavor);
    char **v = calloc(args.count + 2, sizeof *v);  // the client keeps argv for the process's life
    v[0] = (*argv)[0];
    for (NSUInteger i = 0; i < args.count; i++) v[i + 1] = strdup(args[i].UTF8String);
    *argc = (int)args.count + 1;
    *argv = v;
    say([NSString stringWithFormat:saved.length ? @"no arguments: replaying the %lu saved for this flavor"
                                                : @"no arguments, and none saved: using Battle.net's %lu for this flavor",
                                   (unsigned long)args.count]);
}

// Back to the start screen when the game quits: its Exit Game and Quit end with its main returning 0 (a
// terminate: request it answers Cancel to, then its own shutdown: the iPhone, 2026-11-14), and a terminate: the
// AppKit shim finishes itself calls exit(0) (spuikit.m's sp_terminate_now). Either marks the quit as wanted; a
// failure (the client's own exit(1), a crash) doesn't, and just ends the app. The relaunch itself (spjit.m's
// sp_relaunch: the helper launches the app again once this process has exited) waits for the exit handlers:
// this one, registered before the client loads, runs after every one the client registered (atexit runs them
// last in, first out), so its shutdown is done, and the libSystem shim's login.txt delete has run.
void sp_relaunch(void);  // spjit.m
static BOOL relaunch_wanted;
void sp_relaunch_wanted(void) { relaunch_wanted = YES; }  // also spuikit.m's
static void relaunch_at_exit(void) {
    if (relaunch_wanted) sp_relaunch();
}

// SP_GPU_IDENT, an experiment, off by default (spgpuident.m): whether this start tells the client its GPU is Apple's. Just
// before the client's own code runs, so only starts that get that far count. The IOKit shim reads the answer.
static void gpu_ident_at_exit(void) { sp_gpu_ident_ended(relaunch_wanted); }
static void gpu_ident(NSString *flavor, NSString *clientBuild) {
    unsetenv("SP_GPU_IDENT_START");
    NSString *build = [NSString stringWithFormat:@"%@ %@", [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"], clientBuild];
    if (!sp_gpu_ident_begin(NSHomeDirectory(), flavor, getenv("SP_GPU_IDENT"), build, ^(NSString *line) { say(line); })) return;
    setenv("SP_GPU_IDENT_START", "apple", 1);
    atexit(gpu_ident_at_exit);  // before sp_relaunch's, which was registered first
    // Leaving the front comes before anything that ends the app from outside (the app switcher, iOS in the background).
    for (NSNotificationName n in @[UIApplicationWillResignActiveNotification, UIApplicationDidBecomeActiveNotification])
        [NSNotificationCenter.defaultCenter addObserverForName:n object:nil queue:nil usingBlock:^(NSNotification *note) {
            sp_gpu_ident_front([note.name isEqual:UIApplicationDidBecomeActiveNotification]);
        }];
    static dispatch_source_t timer;
    uint64_t (*frames)(void) = (uint64_t (*)(void))dlsym(RTLD_DEFAULT, "sp_frames_presented");  // the AppKit shim, loaded by now
    if (!frames) return say(@"gpu ident: the AppKit shim doesn't count frames, so this start will read as failed");
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{ if (sp_gpu_ident_watch(frames(), 5)) dispatch_source_cancel(timer); });
    dispatch_resume(timer);
}

// Why the client can't be loaded, on the scene (the AppKit shim's sp_uikit_fail, which starts UIKit for it
// on visionOS and doesn't return), and the launch ends there.
__attribute__((noreturn)) static void fail_launch(NSString *problem) {
    // One line: the companion reads it off the console (ClientLauncher.Marker.problem).
    say([@"can't prepare the client: " stringByAppendingString:[problem stringByReplacingOccurrencesOfString:@"\n\n" withString:@" "]]);
    NSString *appkit = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/libspAppKit.dylib"];
    void *h = dlopen(appkit.fileSystemRepresentation, RTLD_NOW);
    void (*fail)(const char *) = h ? (void (*)(const char *))dlsym(h, "sp_uikit_fail") : NULL;
    if (fail) fail(problem.UTF8String);
    say([NSString stringWithFormat:@"no UIKit to show it: %s", dlerror()]);
    exit(1);
}

int main(int argc, char **argv) {
    // The libSystem shim first: its initializer starts the Documents/spconsole.log tee of stderr, which
    // otherwise starts only when the client loads (no other shim links it). A launch from the home
    // screen has no devicectl console, so without this everything before the client (the helper's
    // status, a disk image mount, the headset's pairing screen, a "can't prepare" problem) was lost.
    // Safe this early: its path redirect is set up on first use, by the client, after SP_SYSTEM_FLAVOR,
    // and only the client is bound to it.
    NSString *sys = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/libspSystem.dylib"];
    if (!dlopen(sys.fileSystemRepresentation, RTLD_NOW)) say([NSString stringWithFormat:@"no console log: %s", dlerror()]);
    sp_net_monitor_start();
    NSString *deleted = sp_delete_listed(NSHomeDirectory());
    if (deleted) say(deleted);
    write_free_space();
    forget_identity();
    NSString *appleToken = sp_apple_token_import();
    if (appleToken) say(appleToken);
    say(sp_apple_token_describe());
    // Files pushed over AFC/devicectl arrive without backup exclusion or Data Protection class attributes;
    // harden them as soon as the app starts (before the start screen sits idle), and wipe any abandoned
    // spnetbattle.importing.* file from an interrupted crash. Pairing and relayed token files use Class C
    // (3 = CompleteUntilFirstUserAuthentication) so locked-device Mac launches and sp_relaunch keep working
    // after first unlock; login.txt uses Class A (1 = Complete) in splogin.m.
    NSString *libDir = home_path(@"Library");
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:libDir error:nil]) {
        if ([name hasPrefix:@"spnetbattle.importing."]) {
            sp_wipe_file([libDir stringByAppendingPathComponent:name], NULL);
        }
    }
    sp_protect_credential_file(home_path(@"Library/sppairing.plist"), 3);
    sp_protect_credential_file(home_path(@"Library/spnetbattle.plist"), 3);
    sp_protect_credential_file(home_path(@"Library/Preferences/net.battle.plist"), 0);
    say(sp_signer_record());
    NSString *dir = NSBundle.mainBundle.bundlePath;
    // The games: every one flavors.plist lists, in its order (the start screen's, and its first is the
    // default); the ones the device has nothing of read as installable (sp_games). A client in Library/spgames
    // that spguest can't load (an image an older Slashplayed made there, or a copy cut short) is retired first,
    // so the game reads as one to get ready, or to install.
    NSMutableArray<NSString *> *madeGames = [NSMutableArray array], *order = [NSMutableArray array];
    // Less the ones that need more memory than the device has (flavors.plist's memory: Retail and Forever need
    // 8 GB, and run out on a 6 GB device). The OS reports somewhat less than the device's size (about 5.5 GB
    // on a 6 GB iPhone, 7.5 on an 8 GB one), so a game is hidden below a GB under its figure.
    double gb = NSProcessInfo.processInfo.physicalMemory / 1073741824.0;
    for (NSDictionary *e in flavor_entries()) {
        if (![e[@"id"] isKindOfClass:NSString.class]) continue;
        if ([e[@"memory"] isKindOfClass:NSNumber.class] && gb < [e[@"memory"] doubleValue] - 1) {
            say([NSString stringWithFormat:@"games: %@ needs %@ GB of memory and this device has %.1f, so it isn't offered",
                                           e[@"id"], e[@"memory"], gb]);
            continue;
        }
        [order addObject:e[@"id"]];
    }
    NSString *parts = sp_slice_parts_clear(home_path(@"Library/spslice"));
    if (parts) say([@"update: " stringByAppendingString:parts]);
    for (NSString *f in order) {
        NSString *retired = sp_slice_retire(home_path(@"Library/spgames"), f, flavor_entry(f)[@"product"] ?: f);
        if (retired) say([@"update: " stringByAppendingString:retired]);
        if (sp_game_has_image(f)) [madeGames addObject:f];
    }
    NSSet<NSString *> *installable = nil;
    NSArray<NSString *> *flavors = sp_games(order, madeGames, &installable);
    if (!flavors.count) { say(@"no games: none in flavors.plist"); return 1; }
    say([NSString stringWithFormat:@"games: %lu on this device, %lu to install here", (unsigned long)madeGames.count,
                                   (unsigned long)installable.count]);
    // Each game's region and where it came from, so a diagnostics export from the start screen alone says it
    // (issue #132's had none). An older Slashplayed's saved region (Library/spregion-<flavor>, the device's guess
    // as often as a pick) no longer decides anything: deleted.
    for (NSString *f in order) {
        if ([NSFileManager.defaultManager removeItemAtPath:home_path([@"Library/spregion-" stringByAppendingString:f]) error:nil])
            say([NSString stringWithFormat:@"region: deleted an older Slashplayed's Library/spregion-%@", f]);
        if ([madeGames containsObject:f]) say(region_line(f, sp_game_region_now(f)));
    }
    // Before the start screen, which can wait a long time: a sign-in left in any game's folder shouldn't.
    sp_login_clear(flavors);
    void (^pump)(double) = ^(double seconds) { CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, true); };
#if !TARGET_OS_VISION
    // iOS's 20 s launch watchdog counts the wait on the start screen, the helper's work (a disk image mount
    // takes seconds) and the prepare stop: show the scene first (spuikit.m), and keep it running while
    // waiting. Safe before SP_SYSTEM_FLAVOR: only the client's own calls read it.
    void (^ui)(double) = sp_launch_uikit();
    if (ui) pump = ui;
#endif
    // The private hooks spguest needs (sp_guest_hooks_problem) before anything below can download a game for a
    // load that would fail anyway: a new OS that took one away says so now.
    NSString *hooks = sp_guest_hooks_problem();
    if (hooks) fail_launch(hooks);
    // The addons' check (spaddons.m), in the background while the start screen waits: a launch that names a
    // game has no start screen to wait on, so it doesn't run then.
    if (!NSProcessInfo.processInfo.environment[@"SP_LAUNCH_FLAVOR"].length) sp_addons_background(flavors);
    NSString *saved = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/splaunch-flavor"];
    NSString *flavor, *library;
    NSDictionary<NSString *, NSString *> *stamp;
    BOOL installed = NO;
    // Until a game with a client to load is picked: a pick of one with no client gets it first (its data's own
    // build when it has game data, else the current build), and one that can't go back to the start screen
    // (after its screen says why), or, when the start screen didn't pick it, stops the launch with why.
    for (;;) {
        flavor = NSProcessInfo.processInfo.environment[@"SP_LAUNCH_FLAVOR"];
        BOOL picked = NO;
        if (!flavor.length) picked = (flavor = sp_pick_flavor(flavors, installable, &pump)).length > 0;
        if (!flavor.length) flavor = [NSString stringWithContentsOfFile:saved encoding:NSUTF8StringEncoding error:nil];
        flavor = [flavor stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (![flavors containsObject:flavor]) flavor = flavors[0];
        say([NSString stringWithFormat:@"flavors %@, running %@", [flavors componentsJoinedByString:@" "], flavor]);
        library = library_image(flavor);
        stamp = client_build(flavor) ? image_build(library, flavor) : nil;
        if (stamp) break;
        // No client: the device gets it itself, from Blizzard's CDN. With game data (the Mac copied it, or an
        // upgrade retired the image an older Slashplayed made), the data's own build; with none, the current build.
        // Either in the game's region (the pick, else the Mac's, else the device's region: sp_game_region).
        NSString *problem = nil;
        NSDictionary<NSString *, NSString *> *data = data_build(flavor);
        NSString *path = sp_patch_install(flavor, sp_game_region_now(flavor), data, picked, &pump, &problem);
        if (path) {
            stamp = image_build(path, flavor);
            installed = !data;  // the data's build may be an older one: the patch check still looks
            break;
        }
        if (!picked) fail_launch(problem);
        say(@"install: back to the start screen");
    }
    // The game reads its AddOns from here on: an addon install or update still under way (Settings', or the
    // check's) puts nothing more there.
    sp_addons_hold();
    [flavor writeToFile:saved atomically:YES encoding:NSUTF8StringEncoding error:nil];
    retire_caught_up(flavor, stamp);
    // The game's region, once, for the rest of the start (an install just now read what its build ships).
    NSDictionary<NSString *, NSString *> *choice = sp_game_region_now(flavor);
    say(region_line(flavor, choice));
    region_sync(flavor, choice);
    game_region(flavor, choice);
    default_render_scale(flavor);
    skip_intro(flavor);
    flavor_info(flavor);
    // The addons the app carries, into the game's folder before the client loads (sp_addons_place): SPMovie
    // everywhere, SPHover on the headset, SPKeyboard on the iPad and iPhone. The device's own copy, so a game it installed has them too.
    NSString *addons = nil;
    sp_addons_place([dir stringByAppendingPathComponent:@"addons"],
                    [NSHomeDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"Documents/_%@_", flavor]],
                    TARGET_OS_VISION, &addons);
    say(addons);
    launch_arguments(flavor, &argc, &argv);
    // Whether a newer build is out than the client's (sppatch.m), and Update if the person wants it, which puts
    // the new build's slice in place. Before the sign-in, so nobody signs in to then be told, and before the
    // helper attaches. It never stops the launch. Not after an install just now: that's the build it wanted.
    if (!installed) {
        NSDictionary<NSString *, NSString *> *now = sp_patch_check(flavor, library, stamp, choice, &pump);
        if (now != stamp && !now)
            fail_launch([NSString stringWithFormat:@"%@ couldn't be updated on this %@, and the version it had went with it.\n\n"
                                                   @"Open Slashplayed again to get it again.", sp_flavor_name(flavor), sp_device_noun()]);
        if (now != stamp) stamp = image_build(library, flavor);
    }
    // A Battle.net launcher token the companion relayed (Play with My Mac's Battle.net) and the client
    // hasn't imported yet: check file type, size, and plist header bytes only (without deserializing or
    // reading any credential values, per CLAUDE.md) so a corrupt/symlink file is wiped and never suppresses
    // standalone sign-in, while EPERM/EACCES prompts to unlock and transient read errors leave the file intact.
    // Just before the client loads, the AppKit shim claims, imports, and wipes the file after sync.
    NSString *tokenPath = home_path(@"Library/spnetbattle.plist");
    BOOL token = NO;
    int tfd = open(tokenPath.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (tfd >= 0) {
        struct stat tst;
        uint8_t hdr[64] = {0};
        ssize_t n = 0;
        BOOL badFile = NO;
        if (fstat(tfd, &tst) != 0) {
            say([NSString stringWithFormat:@"login: couldn't stat Library/spnetbattle.plist (errno %d)", errno]);
        } else if (!S_ISREG(tst.st_mode) || tst.st_size <= 0 || tst.st_size > (1 << 20)) {
            badFile = YES;
        } else {
            do { n = read(tfd, hdr, sizeof hdr); } while (n < 0 && errno == EINTR);
            if (n > 0) {
                // Skip leading ASCII whitespace/UTF-8 BOM when checking XML plist header.
                size_t i = (n >= 3 && hdr[0] == 0xEF && hdr[1] == 0xBB && hdr[2] == 0xBF) ? 3 : 0;
                while (i < (size_t)n && (hdr[i] == ' ' || hdr[i] == '\t' || hdr[i] == '\r' || hdr[i] == '\n')) i++;
                BOOL isBinaryPlist = (n >= 6 && memcmp(hdr, "bplist", 6) == 0);
                BOOL isXmlPlist = (i + 5 <= (size_t)n && memcmp(hdr + i, "<?xml", 5) == 0) ||
                                  (i + 6 <= (size_t)n && memcmp(hdr + i, "<plist", 6) == 0);
                if (isBinaryPlist || isXmlPlist) token = YES;
                else badFile = YES;
            } else if (n == 0) {
                badFile = YES;
            } else {
                say([NSString stringWithFormat:@"login: transient read error on Library/spnetbattle.plist (errno %d)", errno]);
            }
        }
        memset_s(hdr, sizeof hdr, 0, sizeof hdr);
        close(tfd);
        if (badFile) {
            BOOL wiped = NO;
            sp_wipe_file(tokenPath, &wiped);
            say([NSString stringWithFormat:@"login: Library/spnetbattle.plist wasn't a valid plist file; %s",
                                           wiped ? "wiped" : "wipe incomplete"]);
        }
    } else if (errno == EPERM || errno == EACCES) {
        fail_launch([NSString stringWithFormat:@"Unlock this %@, then open Slashplayed again.", sp_device_noun()]);
    } else if (errno == ELOOP || errno == EFTYPE || errno == EFBIG) {
        int err = errno;
        BOOL wiped = NO;
        sp_wipe_file(tokenPath, &wiped);
        say([NSString stringWithFormat:@"login: Library/spnetbattle.plist wasn't usable (errno %d); %s",
                                       err, wiped ? "wiped" : "wipe incomplete"]);
    } else if (errno != ENOENT) {
        say([NSString stringWithFormat:@"login: couldn't open Library/spnetbattle.plist (errno %d); left in place", errno]);
    }

    setenv("SP_SYSTEM_FLAVOR", [NSString stringWithFormat:@"_%@_", flavor].UTF8String, 1);
    NSString *appkit = [dir stringByAppendingPathComponent:@"Frameworks/libspAppKit.dylib"];
    // What spguest needs of the file (sp_guest_preflight; the hooks were checked at the start) first: a client
    // the device can't load says so here, before anyone signs in, rather than after the helper's attach. Then game data a copy left incomplete, for the same reason. Then the
    // sign-in, so the person isn't asked while the helper holds the debugger. Then the on-device JIT helper
    // attaches before the client loads (spjit.m). If any can't, the scene says why (starting UIKit for it on
    // visionOS) and the client isn't loaded: its prepare would fail.
    NSString *problem = sp_guest_preflight(library);
    if (!problem) problem = copy_unfinished();
    // The indexes the client would fetch first, meanwhile: a sign-in and the helper's attach take longer than they do.
    // Only over game data that's whole, and stopped before any of the client's code runs (sp_guest_main's block).
    SPIndexFetch *indexes = problem ? nil : fetch_indexes(flavor, stamp);
    NSMutableData *login = problem ? nil : sp_login_prepare(token, &pump, &problem);
    if (!problem && NSProcessInfo.processInfo.environment[@"SP_PROFILES_DRILL"].length) problem = profiles_drill(pump);
    // The app's own profiles, renewed from Apple when they're near their end (spapple.m): after the sign-in and
    // before the attach, since the helper installs them through the same tunnel. It never stops the launch.
    if (!problem) sp_profiles_renew(pump);
    // A token Apple just refused: said before the game starts, with Sign In to Apple… and Play Anyway.
    if (!problem) sp_profiles_warn(&pump);
    if (!problem) problem = sp_jit_attach(pump);
    if (problem) fail_launch(problem);
    // The loading screen (the AppKit shim's sploading.m), from here until the client's first frame, instead
    // of black: the game's name, then the data setup's progress or "Loading…". On visionOS it goes up when
    // the client brings UIKit up.
    // Its title is in Goodmountain, which the shim finds by name: registered here, for the process, as the
    // start screen does (spstart.m), since a launch that names a game never shows the start screen.
    sp_face(1, UIFontTextStyleBody, 1, UITraitCollection.currentTraitCollection);
    void *ak = dlopen(appkit.fileSystemRepresentation, RTLD_NOW);
    void (*loading)(const char *) = ak ? (void (*)(const char *))dlsym(ak, "sp_uikit_loading") : NULL;
    if (loading) loading(sp_flavor_name(flavor).UTF8String);
    else say([NSString stringWithFormat:@"no loading screen: %s", dlerror()]);
    if (token) {
        BOOL (*import)(void) = ak ? (BOOL (*)(void))dlsym(ak, "sp_net_battle_import") : NULL;
        if (!import) {
            say([NSString stringWithFormat:@"login: can't import the relayed token: %s", dlerror()]);
            fail_launch(@"Slashplayed couldn't import Battle.net's sign-in token. Try Play with My Mac's Battle.net again.");
        } else if (!import()) {
            fail_launch(@"Slashplayed couldn't finish importing Battle.net's sign-in token. Try Play with My Mac's Battle.net again.");
        }
    }
    // The WoW account to sign in to: Settings' choice for this game, over the Mac's that a relayed token just
    // brought; with none, the Mac's, else none, so the game asks (splogin.m).
    sp_login_game_account(flavor, token);
    // The game data's row for the build about to load, before the client reads it. An Update just now may
    // have read what its build ships (spshipped-<flavor>), which can change the languages: read again.
    build_info_for_image(flavor, library, stamp, sp_game_region_now(flavor));
    // Returns only if the client couldn't be loaded (or once its main returns): the reason is spguest's (an
    // unresolved import, a bad opcode, a refused hook), and a file that turned out bad is deleted with its
    // stamp, so the next Play or start gets it again.
    atexit(relaunch_at_exit);
    // Once the helper has prepared the client's code and detached, the last step that needs LocalDevVPN without
    // cellular data, and before the client's own code runs: the game signs in to Battle.net seconds after, so
    // it waits for the network a person may have turned off for LocalDevVPN (spvpn.m's sp_net_wait). login.txt only
    // after that wait, which can be hours: a person who gives up on it and closes the app leaves the file behind
    // (the libSystem shim's delete is set up by the client's first call). On failure sp_login_write says so; the
    // token or the game's login screen is left.
    NSString *region = choice[@"Region"];
    __block BOOL wroteLogin = NO;
    int status = sp_guest_main(library, argc, argv, ^{
        sp_net_wait(pump, region);
        // The client would fetch the rest itself before anything else, so a wait that still brings some isn't lost,
        // and one that brings none ends in 3 s. Before login.txt, so a start given up on here leaves none.
        [indexes finishWithin:10 stall:3 pump:pump];
        apply_fast_loading_mode(flavor);
        gpu_ident(flavor, stamp[@"Version"]);
        if (login) wroteLogin = sp_login_write(flavor, login);
    }, &problem);
    // A load that failed before the wait never wrote the sign-in: its bytes are zeroed here instead. If
    // login.txt was written and guest linking or execution returned early, scrub any leftover now.
    if (login && login.length) memset_s(login.mutableBytes, login.length, 0, login.length);
    if (wroteLogin) sp_login_clear(@[flavor]);
    if (problem)
        fail_launch([NSString stringWithFormat:@"%@ %@ couldn't be loaded on this %@: %@.", sp_flavor_name(flavor), stamp[@"Version"],
                                               sp_device_noun(), problem]);
    if (status == 0) sp_relaunch_wanted();
    return status;
}

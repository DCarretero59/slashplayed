// SP_GPU_IDENT, an experiment, off by default: the IOKit shim gives the client a made-up accelerator that says the
// GPU is Apple's (shims/ident/spgpuident.h). This is the launcher's half: which starts use it, what to do after
// one that went wrong, and the person's graphics settings, which the client may reset when it meets a new GPU.
//
// A session can't switch, as the client asks once, at its start. So `ab` compares starts, and what's kept is a
// file for each game, Library/spgpuident-<flavor>.plist. It's written as things happen, since a crash runs
// nothing: a start is "in front" and "not played" until it's said otherwise.
//
// Of Config.wtf only the graphics lines that spconfig.m manages are read, compared, kept, or logged.
#import "spgpuident.h"
#import "spconfig.h"

static const double play_seconds = 120;     // in front that long...
static const uint64_t play_frames = 1800;  // ...with this many presented is normal play
static const int most_failures = 2;

// This start, when it uses it. Its lock: UIKit's notifications, the launcher's timer, and exit come on their own threads.
static NSString *state_path;
static NSMutableDictionary *state;
static BOOL in_front;
static double in_front_seconds;
static NSObject *guard(void) {
    static NSObject *g;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g = [NSObject new]; });
    return g;
}

static NSDictionary<NSString *, NSString *> *graphics_now(NSString *home, NSString *flavor, NSString **problem) {
    NSDictionary *all = sp_config_read_managed_in_root([home stringByAppendingPathComponent:@"Documents"], flavor, problem);
    if (!all) return nil;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *k in sp_config_graphics_cvars()) d[k] = all[k];
    return d;
}

// "name old -> new" for each line that differs. The game leaves a line out when it's at its default.
static NSString *differences(NSDictionary<NSString *, NSString *> *was, NSDictionary<NSString *, NSString *> *is) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *k in sp_config_graphics_cvars())
        if (was[k] != is[k] && ![was[k] isEqual:is[k]])
            [out addObject:[NSString stringWithFormat:@"%@ %@ -> %@", k, was[k] ?: @"default", is[k] ?: @"default"]];
    return out.count ? [out componentsJoinedByString:@", "] : nil;
}

static BOOL restore(NSString *home, NSString *flavor, NSDictionary<NSString *, NSString *> *to, NSString **problem) {
    NSMutableArray *gone = [NSMutableArray array];
    for (NSString *k in sp_config_graphics_cvars()) if (!to[k]) [gone addObject:k];
    __block NSString *refused = nil;
    BOOL ok = sp_config_transform_in_root([home stringByAppendingPathComponent:@"Documents"], flavor,
                                          ^NSString *(NSString *text, BOOL existed, BOOL *write) {
        (void)existed;
        NSString *why = nil, *out = sp_config_apply_updates_and_removals(text, to, gone, sp_config_graphics_cvars(), &why);
        refused = why;
        *write = out && ![out isEqual:text];
        return out;
    }, problem);
    if (!ok && problem && !*problem) *problem = refused;
    return ok;
}

static BOOL save(void) { return [state writeToFile:state_path atomically:YES]; }

BOOL sp_gpu_ident_begin(NSString *home, NSString *flavor, const char *mode, NSString *build, void (^log)(NSString *)) {
    if (!mode || !mode[0] || !strcmp(mode, "0")) return NO;
    @synchronized (guard()) {
        NSString *path = [home stringByAppendingPathComponent:[NSString stringWithFormat:@"Library/spgpuident-%@.plist", flavor]];
        NSDictionary *had = [NSDictionary dictionaryWithContentsOfFile:path];
        BOOL ab = !strcmp(mode, "ab");
        if (!strcmp(mode, "restore")) {
            NSDictionary *first = had[@"first"];
            NSString *problem = nil;
            if (![first isKindOfClass:NSDictionary.class]) log(@"gpu ident: off; no graphics settings are kept to put back");
            else if (!restore(home, flavor, first, &problem))
                log([NSString stringWithFormat:@"gpu ident: off; couldn't put the graphics settings back (%@)", problem ?: @"unknown"]);
            else {
                log(@"gpu ident: off; the graphics settings are as before the first start that used it");
                [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            }
            return NO;
        }
        if (!ab && strcmp(mode, "apple")) {
            log(@"gpu ident: off; SP_GPU_IDENT is apple, ab, or restore");
            return NO;
        }
        NSMutableDictionary *s = [NSMutableDictionary dictionaryWithDictionary:had ?: @{}];
        // The last start, if it used it: how it went, and what the game did to the settings meanwhile.
        BOOL used = [s[@"used"] boolValue], failed = NO;
        if (used) {
            NSString *why = ![s[@"played"] boolValue] ? @"it didn't reach normal play"
                            : [s[@"ended"] isEqual:@"failed"] ? @"the game ended with an error"
                            : ![s[@"ended"] isEqual:@"quit"] && [s[@"front"] boolValue] ? @"it ended in front without the game quitting, as a crash does" : nil;
            failed = why != nil;
            if (failed) s[@"failures"] = @([s[@"failures"] intValue] + 1);
            log([NSString stringWithFormat:@"gpu ident: the last start used it: %@", why ?: @"it was played normally"]);
        }
        if (![s[@"build"] isEqual:build]) {  // another build may have fixed it: only its own failures count
            s[@"build"] = build;
            [s removeObjectForKey:@"failures"];
        }
        NSString *problem = nil;
        NSDictionary *now = graphics_now(home, flavor, &problem);
        if (!now) log([NSString stringWithFormat:@"gpu ident: the graphics settings can't be read (%@)", problem ?: @"unknown"]);
        if (now && [s[@"settings"] isKindOfClass:NSDictionary.class]) {
            // In a start without it too: a person changes settings, and only the pattern tells the two apart.
            NSString *changed = differences(s[@"settings"], now);
            log([NSString stringWithFormat:@"gpu ident: graphics settings since the last start, which %@: %@%@", used ? @"used it" : @"didn't use it",
                                           changed ? [@"CHANGED, by the game or by hand: " stringByAppendingString:changed] : @"unchanged",
                                           changed && used ? @" (SP_GPU_IDENT=restore puts the first ones back)" : @""]);
        }
        int failures = [s[@"failures"] intValue];
        NSString *off = getenv("SP_HOVER_OFF") ? @"SP_HOVER_OFF leaves no frames to tell normal play by"
                        : !now ? @"there would be no copy of the graphics settings"
                        : failures >= most_failures ? [NSString stringWithFormat:@"%d starts that used it failed on this build", failures]
                        : failed ? @"the last start that used it failed"
                        : ab && used ? @"ab: every other start" : nil;
        if (now) s[@"settings"] = now;
        if (!off && !s[@"first"]) s[@"first"] = now;  // kept until they're put back
        s[@"used"] = @(!off);
        s[@"played"] = @NO;
        s[@"front"] = @YES;
        [s removeObjectForKey:@"ended"];
        state = s, state_path = path;
        // A start nobody could tell the outcome of afterwards isn't made.
        if (!save() && !off) off = @"its state can't be written";
        log(off ? [NSString stringWithFormat:@"gpu ident: this start: OFF (%@)", off]
                : [NSString stringWithFormat:@"gpu ident: this start: APPLE (%s); if the game asks to reload default settings, answer No", mode]);
        in_front = YES, in_front_seconds = 0;
        if (off) state = nil;
        return !off;
    }
}

void sp_gpu_ident_front(BOOL front) {
    @synchronized (guard()) {
        if (!state || in_front == front) return;
        in_front = front;
        state[@"front"] = @(front);
        save();
    }
}

BOOL sp_gpu_ident_watch(uint64_t frames, double seconds) {
    @synchronized (guard()) {
        if (!state || [state[@"played"] boolValue]) return YES;
        if (in_front && frames) in_front_seconds += seconds;  // from the first frame: loading isn't play
        if (in_front_seconds < play_seconds || frames < play_frames) return NO;
        state[@"played"] = @YES;
        save();
        return YES;
    }
}

void sp_gpu_ident_ended(BOOL wanted) {
    @synchronized (guard()) {
        if (!state) return;
        state[@"ended"] = wanted ? @"quit" : @"failed";
        save();
    }
}

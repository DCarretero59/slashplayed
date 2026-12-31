// UIKit under the AppKit shim. #included at the end of the generated libspAppKit.m (gen_stubs.py
// EXTRA_INCLUDES), after the stub NSApplication class and sp_NSApp.
//
// The client runs its own main loop on the main thread, and UIKit needs the main thread too: visionOS
// SIGKILLs an app that hasn't brought up a scene about 20 s after launch. So the two share it as
// coroutines. +[NSApplication sharedApplication] starts UIApplicationMain on a stack of its own. A
// run loop observer switches back to the client each time the main run loop is about to wait, and
// the client's event pumping (nextEventMatchingMask:... in spevent.m, run) switches to UIKit for one
// run loop iteration. Each side keeps its own autorelease pool stack (objc's per-thread TSD slot is swapped).
#import <UIKit/UIKit.h>
#include <crt_externs.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <objc/message.h>
#include <pthread.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include "spstack.h"
#include "spstay.h"

// libspSystem's dladdr, which also names the frames of a client dyld didn't load (sp_set_client); the
// plain one without it.
static int sp_frame_dladdr(const void *pc, Dl_info *info) {
    static int (*f)(const void *, Dl_info *);
    if (!f) f = (int (*)(const void *, Dl_info *))dlsym(RTLD_DEFAULT, "sp_dladdr") ?: dladdr;
    return f(pc, info);
}

// A stack frame as a log line has it: image+offset and the symbol, or the bare address.
static void sp_frame_name(uintptr_t pc, char *out, size_t size) {
    Dl_info info;
    if (!sp_frame_dladdr((void *)pc, &info) || !info.dli_fname) {
        snprintf(out, size, "0x%lx", pc);
        return;
    }
    const char *slash = strrchr(info.dli_fname, '/');
    snprintf(out, size, "%s+0x%lx (%s)", slash ? slash + 1 : info.dli_fname, pc - (uintptr_t)info.dli_fbase, info.dli_sname ?: "?");
}

// ---- coroutines: callee-saved registers, sp, and the autorelease pool TSD slot

typedef struct {
    uint64_t x19_x28[10], fp, lr, sp, d8_d15[8];
    void *pool;  // objc's AUTORELEASE_POOL_KEY slot (__PTK_FRAMEWORK_OBJC_KEY3)
} sp_ctx;

// void sp_ctx_switch(sp_ctx *save, const sp_ctx *load)
__asm__(".text\n.p2align 2\n"
        "_sp_ctx_switch:\n"
        "stp x19, x20, [x0, #0]\n stp x21, x22, [x0, #16]\n stp x23, x24, [x0, #32]\n"
        "stp x25, x26, [x0, #48]\n stp x27, x28, [x0, #64]\n stp x29, x30, [x0, #80]\n"
        "mov x9, sp\n str x9, [x0, #96]\n"
        "stp d8, d9, [x0, #104]\n stp d10, d11, [x0, #120]\n stp d12, d13, [x0, #136]\n"
        "stp d14, d15, [x0, #152]\n"
        "ldp x19, x20, [x1, #0]\n ldp x21, x22, [x1, #16]\n ldp x23, x24, [x1, #32]\n"
        "ldp x25, x26, [x1, #48]\n ldp x27, x28, [x1, #64]\n ldp x29, x30, [x1, #80]\n"
        "ldr x9, [x1, #96]\n mov sp, x9\n"
        "ldp d8, d9, [x1, #104]\n ldp d10, d11, [x1, #120]\n ldp d12, d13, [x1, #136]\n"
        "ldp d14, d15, [x1, #152]\n"
        "ret\n");
void sp_ctx_switch(sp_ctx *save, const sp_ctx *load) __asm__("_sp_ctx_switch");

#define SP_POOL_TSD_SLOT 43

static void **sp_tsd(void) {
    uintptr_t p;
    __asm__ volatile("mrs %0, tpidrro_el0" : "=r"(p));
    return (void **)(p & ~(uintptr_t)7);
}

static sp_ctx sp_client_ctx, sp_uikit_ctx;
static BOOL sp_in_uikit;

static void sp_switch_to(BOOL uikit) {
    sp_ctx *from = uikit ? &sp_client_ctx : &sp_uikit_ctx, *to = uikit ? &sp_uikit_ctx : &sp_client_ctx;
    void **tsd = sp_tsd();
    from->pool = tsd[SP_POOL_TSD_SLOT];
    tsd[SP_POOL_TSD_SLOT] = to->pool;
    sp_in_uikit = uikit;
    sp_ctx_switch(from, to);
}

// ---- UIKit side

static UIWindow *sp_window;
static BOOL sp_scene_active;  // the scene has been active at least once (sp_uikit_early waits for it)
static UIViewController *sp_make_root_view_controller(void);  // spevent.m: its view collects input
static void sp_loading_attach(void);  // sploading.m
static void sp_window_scene_connected(void);  // spwindow.m
static void sp_scene_connect_late(void);
static void sp_gpu_enter_background(void);  // spgpu.m
static void sp_gpu_enter_foreground(void);  // spgpu.m
static BOOL sp_gpu_is_paused(void);  // spgpu.m
static NSUInteger sp_gpu_release_completed(void);  // spgpu.m
static void sp_aside_leave_margin(uint64_t margin);  // spaside.m
static void sp_aside_leave_early(uint64_t margin);  // spaside.m
static void sp_aside_forget(void);  // spaside.m
static void sp_stay_scene(spstay_event event);  // spstay.m
static uint64_t sp_stay_aside_margin(void);  // spstay.m
static void sp_hang_will_terminate(void);  // sphang.m

// Lightweight memory pressure relief safe to call on sceneWillResignActive: and memory warnings
// without pausing GPU submissions or blocking the main run loop: releases completed command buffers
// and asks libmalloc to return empty magazines before iOS enforces the tighter background ceiling.
static void sp_memory_pressure_relief(const char *why) {
    NSUInteger freed = sp_gpu_release_completed();
    size_t relieved = malloc_zone_pressure_relief(NULL, 0);
    if (freed || relieved >= (1024u * 1024u)) {
        sp_stub_log([NSString stringWithFormat:@"memory: relief (%s): released %lu completed CBs, %zu KB malloc",
                     why, (unsigned long)freed, relieved >> 10].UTF8String);
    }
}

@interface SPSceneDelegate : UIResponder <UIWindowSceneDelegate>
@end
@implementation SPSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    UISceneSizeRestrictions *r = ((UIWindowScene *)scene).sizeRestrictions;
    sp_stub_log([NSString stringWithFormat:@"scene connected, size limits %@ to %@",
                 NSStringFromCGSize(r.minimumSize), NSStringFromCGSize(r.maximumSize)].UTF8String);
    sp_scene_connect_late();
    sp_window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    UIViewController *vc = sp_make_root_view_controller();
    vc.view.backgroundColor = UIColor.blackColor;
    sp_window.rootViewController = vc;
    [sp_window makeKeyAndVisible];
    sp_window_scene_connected();  // the client's layer, if it set one first (visionOS)
    sp_loading_attach();  // if the launcher already asked for the loading screen (visionOS)
}
// A closed window suspends the app, and the server connection often drops while suspended. The client
// then reconnects without uploading its changed settings, and the re-login downloads the server's
// older copy over them. A background task keeps the client running (and answering the server) for
// the time the system grants (~26 s), so a short close doesn't drop the connection.
static UIBackgroundTaskIdentifier sp_bg_task;
static BOOL sp_bg_task_running;
static void sp_bg_task_end(UIApplication *app, const char *why) {
    if (!sp_bg_task_running) return;
    sp_stub_log([NSString stringWithFormat:@"background task ended (%s)", why].UTF8String);
    [app endBackgroundTask:sp_bg_task];
    sp_bg_task_running = NO;
}
// Reclaim completed GPU command buffers and empty malloc magazines right as the scene resigns
// active — before iOS drops the process from the foreground to the tighter background Jetsam limit —
// while keeping the full Metal pause/drain in sceneDidEnterBackground: so temporary interruptions
// (Control Center, paste prompts) don't stall the main loop. The exception is a game about to be over the
// background's limit, which can apply before that method is called (spaside.m).
- (void)sceneWillResignActive:(UIScene *)scene {
    (void)scene;
    sp_memory_pressure_relief("scene will resign active");
    sp_aside_leave_early(sp_stay_aside_margin());
    sp_stay_scene(SPSTAY_LEAVING);
}
// The scene delegate gets these: a scene-based app's delegate isn't sent applicationDidEnterBackground:.
- (void)sceneDidEnterBackground:(UIScene *)scene {
    // Pause Metal submissions and drain in-flight GPU work before returning so the ~26 s
    // background task can hold the network connection without triggering iOS background GPU
    // rejection (kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted) and DeviceLost.
    sp_gpu_enter_background();
    // Then get under the background's lower memory limit, if the game is over it (with a wider margin
    // when SP_STAY_CONNECTED=awake is on so the game has room to stay awake for up to 5 minutes).
    sp_aside_leave_margin(sp_stay_aside_margin());
    sp_stay_scene(SPSTAY_LEFT);
    UIApplication *app = UIApplication.sharedApplication;
    if (sp_bg_task_running) return;
    sp_bg_task = [app beginBackgroundTaskWithName:@"sp keep connection" expirationHandler:^{
        sp_bg_task_end(app, "time's up");
    }];
    sp_bg_task_running = sp_bg_task != UIBackgroundTaskInvalid;
    // The time left isn't set yet here (DBL_MAX); the expiry is logged when it comes (~26 s seen).
    sp_stub_log(sp_bg_task_running ? "background task started" : "background task refused");
}
- (void)sceneDidBecomeActive:(UIScene *)scene {
    sp_scene_active = YES;
    sp_gpu_enter_foreground();
    sp_stay_scene(SPSTAY_BACK);
}
- (void)sceneWillEnterForeground:(UIScene *)scene {
    sp_gpu_enter_foreground();
    sp_bg_task_end(UIApplication.sharedApplication, "back in the foreground");
    sp_stay_scene(SPSTAY_COMING);
}
@end

@interface SPAppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation SPAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    sp_stub_log("UIKit launched");
    return YES;
}
- (UISceneConfiguration *)application:(UIApplication *)app
    configurationForConnectingSceneSession:(UISceneSession *)session
                                   options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *config = [[UISceneConfiguration alloc] initWithName:nil sessionRole:session.role];
    config.delegateClass = SPSceneDelegate.class;
    return config;
}
@end

// Back to the client whenever the main run loop is about to sleep: it has handled what was pending.
// While the GPU is paused for backgrounding, keep the main thread in UIKit's run loop so the
// client cannot deadlock waiting on a parked render worker and sceneWillEnterForeground: arrives
// immediately on resume.
static void sp_before_waiting(CFRunLoopObserverRef obs, CFRunLoopActivity activity, void *info) {
    if (sp_in_uikit && !sp_gpu_is_paused()) sp_switch_to(NO);
}

// The Battle.net launcher's account timestamp in net.battle (a timestamp, never a credential), or "(none)".
static void sp_log_account_ts(void) {
    CFPropertyListRef ts = CFPreferencesCopyAppValue(CFSTR("Launch Options/WoW/ACCOUNT_TS"), CFSTR("net.battle"));
    char buf[32] = "(none)";
    if (ts && CFGetTypeID(ts) == CFStringGetTypeID()) CFStringGetCString(ts, buf, sizeof buf, kCFStringEncodingUTF8);
    fprintf(stderr, "[sp:AppKit] net.battle ACCOUNT_TS = %s\n", buf);
    if (ts) CFRelease(ts);
}

// Zeroes an already-open regular credential descriptor in place (best effort). Returns YES only if
// overwrite and fsync succeeded (or the file was empty).
static BOOL sp_zero_fd(int fd, const struct stat *st) {
    if (!S_ISREG(st->st_mode)) return YES;
    if (st->st_size < 0 || st->st_size > (1 << 20)) return NO;
    if (st->st_size == 0) return YES;
    static const char zeros[4096];
    for (off_t off = 0; off < st->st_size;) {
        size_t chunk = (size_t)MIN((off_t)sizeof zeros, st->st_size - off);
        ssize_t w = pwrite(fd, zeros, chunk, off);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) return NO;
        off += w;
    }
    return fsync(fd) == 0;
}

// Zeroes a regular credential file in place (best effort) before unlinking it, refusing symlinks.
// Returns YES only if overwrite (when regular), fsync, and unlink all succeeded (or the file was absent).
static BOOL sp_wipe_file(const char *path) {
    BOOL wiped = YES;
    int fd = open(path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) != 0) wiped = NO;
        else if (!sp_zero_fd(fd, &st)) wiped = NO;
        close(fd);
    } else if (errno != ENOENT && errno != ELOOP) {
        wiped = NO;
    }
    if (unlink(path) != 0 && errno != ENOENT) wiped = NO;
    return wiped;
}

// Reads a regular file from an already-open verified descriptor; zeroes stack buffer on every path.
static NSMutableData *sp_read_fd(int fd, const struct stat *st, size_t maxBytes, int *errOut) {
    if (!S_ISREG(st->st_mode) || st->st_size < 0 || (uint64_t)st->st_size > maxBytes) {
        if (errOut) *errOut = EFTYPE;
        return nil;
    }
    NSMutableData *out = [NSMutableData dataWithCapacity:(NSUInteger)st->st_size];
    uint8_t buf[4096];
    for (;;) {
        ssize_t n = read(fd, buf, sizeof buf);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) {
            int e = errno;
            memset_s(buf, sizeof buf, 0, sizeof buf);
            if (out.length) memset_s(out.mutableBytes, out.length, 0, out.length);
            if (errOut) *errOut = e;
            return nil;
        }
        if (n == 0) break;
        if (out.length + (NSUInteger)n > maxBytes) {
            memset_s(buf, sizeof buf, 0, sizeof buf);
            if (out.length) memset_s(out.mutableBytes, out.length, 0, out.length);
            if (errOut) *errOut = EFBIG;
            return nil;
        }
        [out appendBytes:buf length:(NSUInteger)n];
    }
    memset_s(buf, sizeof buf, 0, sizeof buf);
    if (errOut) *errOut = 0;
    return out;
}

// The companion moves the Battle.net launch credentials to the device as
// <container>/Library/spnetbattle.plist (the Mac's net.battle prefs; values are never read). Copying
// it over Library/Preferences/net.battle.plist isn't reliable: cfprefsd may keep serving the domain it
// cached, i.e. stale ones. So this atomically claims the staged file under a private per-process name
// (preventing any race with a newly pushed replacement), imports its keys through CFPreferences, hardens
// net.battle.plist (0600 + best-effort backup exclusion), and only after sync succeeds zeroes and unlinks
// the claimed file. If sync fails, restores the claimed file (unless a newer upload already arrived).
// Returns YES only if a valid plist was imported and CFPreferencesAppSynchronize succeeded.
__attribute__((visibility("default"))) BOOL sp_net_battle_import(void) {
    const char *home = getenv("HOME");
    if (!home) return NO;
    NSString *src = [NSString stringWithFormat:@"%s/Library/spnetbattle.plist", home];
    NSString *claimed = [NSString stringWithFormat:@"%s/Library/spnetbattle.importing.%d", home, (int)getpid()];
    const char *sp = src.fileSystemRepresentation;
    const char *cp = claimed.fileSystemRepresentation;
    // Refuse to claim a symlink: check lstat first, then atomically rename into private claimed path.
    struct stat lst;
    if (lstat(sp, &lst) != 0) {
        if (errno == ENOENT) fprintf(stderr, "[sp:AppKit] no Library/spnetbattle.plist to import\n");
        else fprintf(stderr, "[sp:AppKit] Library/spnetbattle.plist couldn't be accessed (errno %d)\n", errno);
        return NO;
    }
    if (!S_ISREG(lst.st_mode)) {
        BOOL wiped = sp_wipe_file(sp);
        fprintf(stderr, "[sp:AppKit] Library/spnetbattle.plist wasn't a regular file; %s\n",
                wiped ? "wiped" : "wipe incomplete");
        return NO;
    }
    sp_wipe_file(cp);
    if (rename(sp, cp) != 0) {
        fprintf(stderr, "[sp:AppKit] couldn't claim Library/spnetbattle.plist (errno %d)\n", errno);
        return NO;
    }
    BOOL writable = YES;
    int fd = open(cp, O_RDWR | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0 && (errno == EACCES || errno == EROFS)) {
        writable = NO;
        fd = open(cp, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    }
    if (fd < 0) {
        int err = errno;
        if (err == EPERM || err == EACCES) {
            if (renamex_np(cp, sp, RENAME_EXCL) != 0) sp_wipe_file(cp);
            fprintf(stderr, "[sp:AppKit] Library/spnetbattle.plist couldn't be read (errno %d); left in place\n", err);
            return NO;
        }
        BOOL wiped = sp_wipe_file(cp);
        fprintf(stderr, "[sp:AppKit] Library/spnetbattle.plist was unreadable (errno %d); %s\n",
                err, wiped ? "wiped" : "wipe incomplete");
        return NO;
    }
    struct stat st;
    if (fstat(fd, &st) != 0) {
        int err = errno;
        close(fd);
        if (renamex_np(cp, sp, RENAME_EXCL) != 0) sp_wipe_file(cp);
        fprintf(stderr, "[sp:AppKit] Library/spnetbattle.plist fstat failed (errno %d)\n", err);
        return NO;
    }
    int err = 0;
    NSMutableData *raw = sp_read_fd(fd, &st, 1 << 20, &err);
    if (!raw) {
        if (err != EFTYPE && err != EFBIG && err != ELOOP) {
            close(fd);
            if (renamex_np(cp, sp, RENAME_EXCL) != 0) sp_wipe_file(cp);
            fprintf(stderr, "[sp:AppKit] Library/spnetbattle.plist read error (errno %d); left in place\n", err);
            return NO;
        }
        BOOL wiped = writable ? sp_zero_fd(fd, &st) : NO;
        close(fd);
        if (unlink(cp) != 0 && errno != ENOENT) wiped = NO;
        fprintf(stderr, "[sp:AppKit] Library/spnetbattle.plist was unreadable (errno %d); %s\n",
                err, wiped ? "wiped" : "wipe incomplete");
        return NO;
    }
    id parsed = [NSPropertyListSerialization propertyListWithData:raw options:NSPropertyListImmutable format:NULL error:nil];
    if (raw.length) memset_s(raw.mutableBytes, raw.length, 0, raw.length);
    NSDictionary *d = [parsed isKindOfClass:NSDictionary.class] ? (NSDictionary *)parsed : nil;
    if (!d.count) {
        BOOL wiped = writable ? sp_zero_fd(fd, &st) : NO;
        close(fd);
        if (unlink(cp) != 0 && errno != ENOENT) wiped = NO;
        fprintf(stderr, "[sp:AppKit] Library/spnetbattle.plist was invalid; %s\n",
                wiped ? "wiped" : "wipe incomplete");
        return NO;
    }
    for (NSString *key in d)
        CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)d[key], CFSTR("net.battle"));
    Boolean ok = CFPreferencesAppSynchronize(CFSTR("net.battle"));
    if (ok) {
        NSString *prefs = [NSString stringWithFormat:@"%s/Library/Preferences/net.battle.plist", home];
        int pfd = open(prefs.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
        if (pfd >= 0) {
            struct stat pst;
            if (fstat(pfd, &pst) == 0 && S_ISREG(pst.st_mode)) {
                fchmod(pfd, 0600);
                [[NSURL fileURLWithPath:prefs] setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
            }
            close(pfd);
        }
        BOOL wiped = writable ? sp_zero_fd(fd, &st) : NO;
        close(fd);
        if (unlink(cp) != 0 && errno != ENOENT) wiped = NO;
        fprintf(stderr, "[sp:AppKit] imported %lu keys from Library/spnetbattle.plist into net.battle (sync 1, %s)\n",
                (unsigned long)d.count, wiped ? "wiped" : "wipe incomplete");
        sp_log_account_ts();
        return YES;
    }
    close(fd);
    // Sync failed: restore for Retry Launch unless a newer upload has already arrived at Library/spnetbattle.plist.
    if (renamex_np(cp, sp, RENAME_EXCL) != 0) sp_wipe_file(cp);
    fprintf(stderr, "[sp:AppKit] failed to sync %lu keys from Library/spnetbattle.plist into net.battle; left in place\n",
            (unsigned long)d.count);
    sp_log_account_ts();
    return NO;
}

// The command line's option names, and whether the Battle.net launcher's prefs domain (net.battle in the
// app container's Library/Preferences) is visible. Battle.net's arguments can carry credential values, so
// only the "-x"/"--x" part of each option (before any "=") and the count are logged, and a timestamp:
// never a credential.
static void sp_log_launch(void) {
    char **argv = *_NSGetArgv();
    fprintf(stderr, "[sp:AppKit] %d arguments\n", *_NSGetArgc());
    for (int i = 1; i < *_NSGetArgc(); i++)
        if (argv[i][0] == '-') fprintf(stderr, "[sp:AppKit] option %.*s\n", (int)strcspn(argv[i], "="), argv[i]);
    sp_log_account_ts();
}

static void sp_uikit_main(void) {
    sp_log_launch();
    CFRunLoopObserverRef obs = CFRunLoopObserverCreate(NULL, kCFRunLoopBeforeWaiting, true, 0,
                                                       sp_before_waiting, NULL);
    CFRunLoopAddObserver(CFRunLoopGetMain(), obs, kCFRunLoopCommonModes);
    UIApplicationMain(*_NSGetArgc(), *_NSGetArgv(), nil, NSStringFromClass(SPAppDelegate.class));
    abort();  // doesn't return
}

// ---- stall reports: if the client hasn't pumped for 3 s, log the main thread's stack (frame
// pointer walk, image + offset per frame), every 3 s until it does. No debugger involved.

static _Atomic uint64_t sp_pumps;

static void *sp_stall_watch(void *arg) {
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    thread_act_t main_thread = (thread_act_t)(uintptr_t)arg;
    uint64_t last = 0;
    for (;;) {
        sleep(3);
        // Before the client has an NSApp (UIKit started early, sp_uikit_early) it isn't pumping yet,
        // and may be stopped in the debugger's prepare: leave it alone. Likewise while the GPU is
        // intentionally paused in the background.
        if (!sp_NSApp || sp_gpu_is_paused()) {
            last = atomic_load_explicit(&sp_pumps, memory_order_relaxed);
            continue;
        }
        uint64_t now = atomic_load_explicit(&sp_pumps, memory_order_relaxed);
        if (now != last) {
            last = now;
            continue;
        }
        static uint8_t page[SP_STACK_PAGE] __attribute__((aligned(16)));
        memset(page, 1, sizeof page);  // touched before the main thread is stopped (spstack.h)
        uintptr_t pcs[SP_STACK_FRAMES];
        uint64_t held;
        int n = sp_stack_sample(main_thread, pcs, page, &held);
        if (!n) continue;
        @autoreleasepool {
            NSMutableString *msg = [NSMutableString stringWithFormat:@"main thread hasn't pumped events for 3 s:"];
            char name[256];
            for (int i = 0; i < n; i++) {
                sp_frame_name(pcs[i], name, sizeof name);
                [msg appendFormat:@"\n    %2d %s", i, name];
            }
            sp_stub_log(msg.UTF8String);
        }
    }
    return NULL;
}

// ---- client side

static void sp_stats_start(void);  // spstats.m

// How often the main thread, coming from the client's work, was on each core: whether that work ran on a fast
// one, which no public call says for one thread (spframe.m). It's the only writer; reading the number is two
// instructions, no system call.
static uint32_t sp_frame_main_core[16];
static void sp_frame_on_core(void) {
    size_t core;
    if (pthread_cpu_number_np(&core) || core >= 16) return;
    __atomic_store_n(&sp_frame_main_core[core], sp_frame_main_core[core] + 1, __ATOMIC_RELAXED);
}

static void sp_uikit_start(void) {
    static BOOL started;
    if (started) return;
    started = YES;
    size_t size = 8 << 20, guard = 16 << 10;
    char *stack = mmap(NULL, size + guard, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    mprotect(stack, guard, PROT_NONE);
    sp_uikit_ctx.sp = (uint64_t)(stack + size + guard);
    sp_uikit_ctx.lr = (uint64_t)sp_uikit_main;
    sp_uikit_ctx.fp = 0;  // end of the frame chain, for unwinders
    pthread_t watcher;
    if (pthread_create(&watcher, NULL, sp_stall_watch, (void *)(uintptr_t)mach_thread_self()) == 0)
        pthread_detach(watcher);
    sp_stats_start();
    sp_switch_to(YES);
}

// One run loop iteration, until the loop would sleep. With wait, it may sleep first until something
// arrives; without, it's woken so it doesn't.
static void sp_uikit_pump(BOOL wait) {
    if (sp_in_uikit) return;
    atomic_fetch_add_explicit(&sp_pumps, 1, memory_order_relaxed);
    sp_frame_on_core();
    if (!wait) CFRunLoopWakeUp(CFRunLoopGetMain());
    sp_switch_to(YES);
}

// iOS SIGKILLs an app that hasn't shown a scene 20 s after launch (0x8badf00d, "process-launch
// watchdog"), counting the time stopped in the debugger, and the client only reaches
// +sharedApplication ~20 s in (the prepare stop alone is ~12 s). So on iOS the launcher
// (apps/client/launcher.m) calls this before it loads the client: UIKit starts and runs until
// the scene is active (or timeout seconds pass), and the client takes the main thread over later as usual.
__attribute__((visibility("default"))) void sp_uikit_early(double timeout) {
    sp_uikit_start();
    CFAbsoluteTime end = CFAbsoluteTimeGetCurrent() + timeout;
    while (!sp_scene_active && CFAbsoluteTimeGetCurrent() < end) {
        sp_uikit_pump(NO);
        usleep(5000);
    }
    sp_stub_log(sp_scene_active ? "early UIKit: scene active" : "early UIKit: no active scene yet");
}

static void sp_wait_over(CFRunLoopTimerRef timer, void *info) {}  // waking the run loop is all it's for

// The launcher's waits before the client is loaded (its screens, the JIT helper, downloads), once
// sp_uikit_early has run: UIKit keeps running meanwhile, so the scene stays responsive. Always lasts
// `seconds`: the launcher checks what it waits for between calls, so its step is the longest a flag set on
// another thread goes unseen.
// The thread sleeps inside UIKit's run loop until something arrives, never outside it: a run loop turn
// serves one mach port (a display link, a timer, its own wake-up), so turning it once and sleeping 5 ms outside
// it left the others waiting, and woke about 170 times a second with nothing to do. The timer ends the last
// sleep. The clock is the one timers run on, not the time of day, which can be set back mid-wait.
__attribute__((visibility("default"))) void sp_uikit_wait(double seconds) {
    uint64_t end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + (uint64_t)(MAX(seconds, 0) * 1e9);
    if (sp_in_uikit) {
        // Called from UIKit's side (a callback), where the pump returns at once: without a sleep of its own
        // this would spin.
        for (uint64_t t; (t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) < end;)
            usleep((useconds_t)MIN((end - t) / 1000 + 1, 100000));
        return;
    }
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + MAX(seconds, 0), 0, 0, 0,
                                                   sp_wait_over, NULL);
    CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
    // Fired, the timer is invalid. The clock too, in case other sources keep the loop from getting to the timer.
    do sp_uikit_pump(YES);
    while (CFRunLoopTimerIsValid(timer) && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < end);
    CFRunLoopTimerInvalidate(timer);
    CFRelease(timer);
}

// The launcher's error screen, when the JIT helper can't prepare the client (apps/client/launcher.m): the
// message, centered on the scene, until the person leaves the app. UIKit starts here if it isn't up yet
// (on visionOS the launcher doesn't start it early). Never returns: the client isn't loaded.
__attribute__((visibility("default"), noreturn)) void sp_uikit_fail(const char *message) {
    sp_uikit_early(10);
    UIView *view = sp_window.rootViewController.view;
    if (view) {
        UILabel *label = [[UILabel alloc] init];
        label.text = @(message);
        label.numberOfLines = 0;
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [view addSubview:label];
        UILayoutGuide *guide = view.readableContentGuide;
        [NSLayoutConstraint activateConstraints:@[
            [label.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
            [label.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor],
            [label.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor],
        ]];
    } else {
        sp_stub_log("no scene to show the launcher's error on");
    }
    // With wait, each pump sleeps in UIKit until something arrives.
    for (;;) sp_uikit_pump(YES);
}

@implementation NSApplication (SPUIKit)
+ (instancetype)sharedApplication {
    if (!sp_NSApp) {
        sp_NSApp = [[self alloc] init];
        sp_stub_log([NSString stringWithFormat:@"+[%s sharedApplication]: starting UIKit (unless early)",
                     class_getName(self)].UTF8String);
        sp_uikit_start();
    }
    return sp_NSApp;
}
// As AppKit: ask the delegate (applicationShouldTerminate:: NSTerminateCancel 0, Now 1, Later 2,
// then pump until replyToApplicationShouldTerminate:), then post NSApplicationWillTerminateNotification,
// which AppKit delivers to the delegate as applicationWillTerminate:, then exit(0). The client
// implements both; its shutdown work happens there, before exit runs static destructors.
// Before the exit, the launcher's sp_relaunch_wanted marks this as a quit to go back to the start screen from
// (launcher.m: its exit handler opens the app again there, since the game can't be unloaded from this process).
// Looked up in the main executable, which a dev harness without it doesn't have.
static int sp_terminate_reply = -1;  // -1 while no Later reply is pending
static void sp_terminate_now(NSApplication *app, id delegate) {
    sp_hang_will_terminate();
    sp_aside_forget();
    sp_gpu_enter_foreground();
    NSNotification *n = [NSNotification notificationWithName:@"NSApplicationWillTerminateNotification" object:app];
    SEL will = sel_registerName("applicationWillTerminate:");
    if ([delegate respondsToSelector:will]) {
        sp_stub_log("-[NSApplication terminate:]: applicationWillTerminate:");
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, will, n);
    }
    [NSNotificationCenter.defaultCenter postNotification:n];
    void (*relaunch)(void) = (void (*)(void))dlsym(RTLD_DEFAULT, "sp_relaunch_wanted");
    if (relaunch) relaunch();
    sp_stub_log("-[NSApplication terminate:] -> exit(0)");
    exit(0);
}
- (void)terminate:(id)sender {
    sp_hang_will_terminate();
    id d = ((id (*)(id, SEL))objc_msgSend)(self, @selector(delegate));  // spevent.m
    SEL should = sel_registerName("applicationShouldTerminate:");
    if ([d respondsToSelector:should]) {
        NSUInteger reply = ((NSUInteger (*)(id, SEL, id))objc_msgSend)(d, should, self);
        sp_stub_log([NSString stringWithFormat:@"-[NSApplication terminate:]: applicationShouldTerminate: = %lu",
                     (unsigned long)reply].UTF8String);
        if (reply == 2) {
            for (sp_terminate_reply = -1; sp_terminate_reply < 0;) @autoreleasepool { sp_uikit_pump(YES); }
            reply = sp_terminate_reply;
        }
        if (!reply) return;
    }
    sp_terminate_now(self, d);
}
- (void)replyToApplicationShouldTerminate:(BOOL)terminate {
    sp_stub_log(terminate ? "-[NSApplication replyToApplicationShouldTerminate:YES]"
                          : "-[NSApplication replyToApplicationShouldTerminate:NO]");
    if (sp_terminate_reply < 0 && terminate) {
        // Not inside a Later wait (the client cancels, shuts down on its own, then replies): finish here.
        sp_terminate_now(self, ((id (*)(id, SEL))objc_msgSend)(self, @selector(delegate)));
    }
    sp_terminate_reply = terminate ? 1 : 0;
}
- (void)run {
    sp_stub_log("-[NSApplication run] (pumps UIKit forever)");
    for (;;) {
        @autoreleasepool {
            sp_uikit_pump(YES);
        }
    }
}
@end

// ---- NSAlert: no UI yet. runModal logs the alert and answers with the first button.

static char sp_alert_message_key, sp_alert_info_key, sp_alert_buttons_key;

@implementation NSAlert (SPUIKit)
- (void)setMessageText:(NSString *)text {
    objc_setAssociatedObject(self, &sp_alert_message_key, text, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
- (void)setInformativeText:(NSString *)text {
    objc_setAssociatedObject(self, &sp_alert_info_key, text, OBJC_ASSOCIATION_COPY_NONATOMIC);
}
- (id)addButtonWithTitle:(NSString *)title {
    NSMutableArray *buttons = objc_getAssociatedObject(self, &sp_alert_buttons_key);
    if (!buttons) {
        buttons = [NSMutableArray array];
        objc_setAssociatedObject(self, &sp_alert_buttons_key, buttons, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [buttons addObject:title ?: @""];
    return nil;
}
- (NSInteger)runModal {
    sp_stub_log([NSString stringWithFormat:@"NSAlert: \"%@\" / \"%@\" buttons %@ -> first",
                 objc_getAssociatedObject(self, &sp_alert_message_key),
                 objc_getAssociatedObject(self, &sp_alert_info_key),
                 objc_getAssociatedObject(self, &sp_alert_buttons_key)].UTF8String);
    return 1000;  // NSAlertFirstButtonReturn
}
@end

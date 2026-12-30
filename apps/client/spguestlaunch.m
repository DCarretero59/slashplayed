// The load step (launcher.m's last): the game's client, Library/spgames/wow-<flavor>, unchanged and unsigned
// (the arm64 slice of Blizzard's file: no load-command rewrite, retype, or signature), loaded with the
// launcher's own loader (spguest.c), since dyld won't dlopen an MH_EXECUTE and the system wouldn't run an
// unsigned image. Everything before it is the launcher's (the flavor, the region, the game data's checks,
// the sign-in, the helper's attach, the loading screen):
// - sp_guest_hooks_problem, before the start screen and anything it downloads: the private hooks spguest
//   registers the client with, so a new OS that took one away says so before a game is fetched or anyone
//   types a password; then sp_guest_preflight, before the sign-in: the file itself (spguest's own parse,
//   sp_slice_problem), so a client the device can't load says why then, not after the attach;
// - the helper prepares the region spguest reserved for the client's __TEXT in one brk #0xf00d stop and
//   detaches ("guest: detached", the line the companion's ClientLauncher and run.sh follow), and the file's
//   __TEXT is copied in through a read-write alias (the toy's pattern, guesttest/device.c); then the
//   launcher's `detached` (the wait for the internet, spvpn.m), before any of the client's code runs;
// - the client's libraries are opened through the app's rewrite-map.txt, so the shims take them;
// - libspSystem is told where the client is (sp_set_client), since dyld never lists it, so its stubs'
//   caller offsets, the __TEXT services (the client's dlsym'd mprotect and memcpy), and crash reports name it;
// - the client is known by its file's path (dladdr, image 0's name): once, early in main, the client dlopens
//   (RTLD_NOW) the path dladdr gives for its own code, and spguest answers that with NULL, as dyld does for an
//   MH_EXECUTE ("cannot dlopen a main executable"); every game plays into the world with it.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>
#import <UIKit/UIKit.h>
#import "spcdn.h"  // sp_slice_problem, sp_slice_retire
#include "spguest.h"
#include "spmainqos.h"

void sp_launch_say(NSString *s);  // launcher.m
NSString *sp_flavor_name(NSString *flavor);  // launcher.m
NSDictionary *sp_flavor_entry(NSString *flavor);  // launcher.m
NSString *sp_device_noun(void);  // spjit.m
int sp_traced(void);  // spjit.m

#define PAGE 0x4000

extern char **environ;
static double t_prepare, t_detach;

static void say(NSString *s) { sp_launch_say([@"guest: " stringByAppendingString:s]); }
static void say_line(const char *line) { say(@(line)); }

static double now(void) { return CFAbsoluteTimeGetCurrent(); }

__attribute__((noinline)) static uintptr_t jit_cmd(uintptr_t cmd, uintptr_t a, uintptr_t b, uintptr_t c) {
    register uintptr_t x0 __asm__("x0") = a;
    register uintptr_t x1 __asm__("x1") = b;
    register uintptr_t x2 __asm__("x2") = c;
    register uintptr_t x16 __asm__("x16") = cmd;
    __asm__ volatile("brk #0xf00d" : "+r"(x0) : "r"(x1), "r"(x2), "r"(x16) : "memory");
    return x0;
}

// spguest's prepare_text: `text` is a fresh anonymous r-x mapping, so every page's first byte is 0, which
// is what the helper writes back (x2). One stop for all of __TEXT, the detach, then the alias it's copied
// in through. A brk without a debugger kills the process: the helper's attach was waited for, but checked.
static void *prepare_text(void *text, size_t size, void *context) {
    if (!sp_traced()) {
        say(@"no debugger attached to prepare the client's code");
        return NULL;
    }
    unsigned char *firsts = calloc(size / PAGE, 1);
    double t = now();
    uintptr_t r = jit_cmd(1, (uintptr_t)text, size, (uintptr_t)firsts);
    t_prepare = now() - t;
    free(firsts);
    say([NSString stringWithFormat:@"prepared %p+0x%zx (%zu pages) in %.3f s%@", text, size, size / PAGE, t_prepare,
                                   r == (uintptr_t)text ? @"" : @" (the helper returned another address)"]);
    t = now();
    jit_cmd(0, 0, 0, 0);
    for (int ms = 0; sp_traced() && ms < 5000; ms += 10) usleep(10000);
    t_detach = now() - t;
    // The companion (ClientLauncher.Marker.detached) and run.sh follow the launch to this line.
    say([NSString stringWithFormat:@"detached (traced=%d) in %.3f s", sp_traced(), t_detach]);
    // The bundled helper answers with the address it was given. Another answer is a debugger that prepared
    // something else, or nothing, so __TEXT may not run: the load is refused (once the debugger is gone, so a
    // failed launch isn't left stopped), as libspSystem's prepare refused it with EACCES.
    if (r != (uintptr_t)text) {
        say([NSString stringWithFormat:@"FAIL prepare: the debugger answered %#lx, not %p", r, text]);
        return NULL;
    }
    vm_address_t w = 0;
    vm_prot_t cur, max;
    kern_return_t kr = vm_remap(mach_task_self(), &w, size, 0, VM_FLAGS_ANYWHERE, mach_task_self(), (vm_address_t)text,
                                FALSE, &cur, &max, VM_INHERIT_NONE);
    if (!kr) kr = vm_protect(mach_task_self(), w, size, FALSE, VM_PROT_READ | VM_PROT_WRITE);
    if (kr) say([NSString stringWithFormat:@"alias failed: kr=%d (%s)", kr, mach_error_string(kr)]);
    return kr ? NULL : (void *)w;
}

// The app's rewrite-map.txt: each library the client names, to the shim that stands in for it.
static NSDictionary<NSString *, NSString *> *map;

static const char *rewrite(const char *install, void *context) {
    (void)context;
    NSString *to = map[@(install)];
    return to ? to.fileSystemRepresentation : install;
}

// Opt-in Apple Silicon E-core thread QoS shaping (SP_QOS_SHAPE=1) and role observation
// (SP_QOS_OBSERVE=1). Confined to guest imports via SPGuestOptions.symbol so libspSystem stays
// untouched and the launcher calls Darwin's real pthread_setname_np directly without recursion.
// Only demotes clearly non-frame-critical background I/O/downloader/telemetry worker threads to
// QOS_CLASS_UTILITY, preserving main, render, audio, high-priority pools, and already-lower QoS.
static BOOL sp_qos_shape_on;
static BOOL sp_qos_observe_on;
static _Atomic uint32_t sp_qos_demoted_count;
static _Atomic uint32_t sp_qos_seen_count;

static BOOL sp_qos_is_background_worker_name(const char *name) {
    if (!name || !name[0]) return NO;
    return strcasestr(name, "download") != NULL ||
           strcasestr(name, "curl") != NULL ||
           strcasestr(name, "telemetry") != NULL ||
           strcasestr(name, "analytics") != NULL ||
           strcasestr(name, "ingest") != NULL;
}

static int sp_guest_pthread_setname_np(const char *name) {
    int r = pthread_setname_np(name);
    int saved_errno = errno;
    if (r == 0 && !pthread_main_np() && name && name[0]) {
        BOOL demote = sp_qos_is_background_worker_name(name);
        if (sp_qos_observe_on) {
            uint32_t seen = atomic_fetch_add_explicit(&sp_qos_seen_count, 1, memory_order_relaxed);
            if (seen < 64 && demote) {
                qos_class_t cur = QOS_CLASS_UNSPECIFIED;
                int rel = 0;
                pthread_get_qos_class_np(pthread_self(), &cur, &rel);
                say([NSString stringWithFormat:@"qos: matched background worker (current qos=0x%x, shape=%d)",
                     (unsigned)cur, (int)sp_qos_shape_on]);
            }
        }
        if (sp_qos_shape_on && demote) {
            qos_class_t cur = QOS_CLASS_UNSPECIFIED;
            int rel = 0;
            if (pthread_get_qos_class_np(pthread_self(), &cur, &rel) == 0 &&
                cur != QOS_CLASS_BACKGROUND && cur != QOS_CLASS_UTILITY) {
                if (pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0) == 0) {
                    uint32_t n = atomic_fetch_add_explicit(&sp_qos_demoted_count, 1, memory_order_relaxed) + 1;
                    if (n <= 16)
                        say([NSString stringWithFormat:@"qos: demoted background worker #%u to Utility (from 0x%x)",
                             n, (unsigned)cur]);
                }
            }
        }
    }
    errno = saved_errno;
    return r;
}

// SP_WAIT_REPORT=1: libspSystem's counting __ulock_wait and __ulock_wake (shims/system/spwait.h), for the client's
// imports alone. NULL, the default: they bind to the system's.
static void *(*sp_wait_symbol)(const char *name);

static void *sp_guest_symbol_hook(const char *name, void *context) {
    (void)context;
    void *counted = name && sp_wait_symbol ? sp_wait_symbol(name) : NULL;
    if (counted) return counted;
    if ((sp_qos_shape_on || sp_qos_observe_on) && name && strcmp(name, "_pthread_setname_np") == 0)
        return (void *)sp_guest_pthread_setname_np;
    return name ? sp_main_qos_symbol(name) : NULL;
}

NSString *sp_guest_hooks_problem(void) {
    char err[256];
    if (spguest_check_hooks(err, sizeof err)) return nil;
    say([NSString stringWithFormat:@"FAIL preflight: %s", err]);
    return [NSString stringWithFormat:@"This version of %@ doesn't have what Slashplayed needs to load the game (%s). Check for "
                                      @"a Slashplayed update.", UIDevice.currentDevice.systemName, err];
}

NSString *sp_guest_preflight(NSString *path) {
    NSString *problem = sp_slice_problem(path);
    if (!problem) return nil;
    NSString *flavor = [path.lastPathComponent substringFromIndex:4];
    say([NSString stringWithFormat:@"FAIL preflight: Library/spgames/%@: %@", path.lastPathComponent, problem]);
    NSString *retired = sp_slice_retire(path.stringByDeletingLastPathComponent, flavor, sp_flavor_entry(flavor)[@"product"] ?: flavor);
    if (retired) sp_launch_say([@"update: " stringByAppendingString:retired]);
    return [NSString stringWithFormat:@"%@'s client on this %@ can't be loaded: %@. It's deleted, so the next start gets it again.",
                                      sp_flavor_name(flavor), sp_device_noun(), problem];
}

int sp_guest_main(NSString *path, int argc, char **argv, void (^detached)(void), NSString **problem) {
    *problem = nil;
    NSString *text = [NSString stringWithContentsOfFile:[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"rewrite-map.txt"]
                                               encoding:NSUTF8StringEncoding error:nil];
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSRange arrow = [line rangeOfString:@" -> "];
        if (arrow.location != NSNotFound) m[[line substringToIndex:arrow.location]] = [line substringFromIndex:NSMaxRange(arrow)];
    }
    map = m;
    if (!map.count) {
        *problem = @"the app has no rewrite-map.txt";
        return 1;
    }
    say([NSString stringWithFormat:@"loading Library/spgames/%@ (%.1f MB), %lu libraries in the rewrite map", path.lastPathComponent,
                                   [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil].fileSize / 1e6,
                                   (unsigned long)map.count]);
    const char *qos_shape = getenv("SP_QOS_SHAPE");
    const char *qos_obs = getenv("SP_QOS_OBSERVE");
    sp_qos_shape_on = qos_shape && qos_shape[0] && strcmp(qos_shape, "0") != 0;
    sp_qos_observe_on = qos_obs && qos_obs[0] && strcmp(qos_obs, "0") != 0;
    if (sp_qos_shape_on || sp_qos_observe_on)
        say([NSString stringWithFormat:@"qos: thread shaping %s, observation %s",
             sp_qos_shape_on ? "on" : "off", sp_qos_observe_on ? "on" : "off"]);
    sp_main_qos_start(say_line);
    const char *waits = getenv("SP_WAIT_REPORT");
    if (waits && !strcmp(waits, "1")) {
        sp_wait_symbol = (void *(*)(const char *))dlsym(RTLD_DEFAULT, "sp_wait_symbol");
        say(sp_wait_symbol ? @"waits: counted" : @"waits: not counted, libspSystem has no sp_wait_symbol");
    }

    double t0 = now();
    char err[512];
    SPGuestOptions o = {
        .prepare_text = prepare_text,
        .rewrite = rewrite,
        .symbol = (sp_qos_shape_on || sp_qos_observe_on || sp_main_qos.main || sp_wait_symbol) ? sp_guest_symbol_hook : NULL,
        .log = say_line,
    };
    SPGuest *g = spguest_load(path.fileSystemRepresentation, &o, err, sizeof err);
    if (!g) {
        say([NSString stringWithFormat:@"FAIL load: %s", err]);
        // The file itself (it changed since the preflight): deleted, so the next Play or start replaces it.
        NSString *flavor = [path.lastPathComponent substringFromIndex:4];
        NSString *retired = sp_slice_retire(path.stringByDeletingLastPathComponent, flavor, sp_flavor_entry(flavor)[@"product"] ?: flavor);
        if (retired) sp_launch_say([@"update: " stringByAppendingString:retired]);
        *problem = retired ? [NSString stringWithFormat:@"%s; it's deleted, so the next start gets it again", err] : @(err);
        return 1;
    }
    // The helper has prepared __TEXT and detached (prepare_text), and none of the client's code has run yet.
    // Timed apart: the wait can be minutes offline, which isn't the load's.
    double t_net = now();
    detached();
    t_net = now() - t_net;
    // libspSystem is loaded (launcher.m's first line), so it knows before the client's first call into a shim.
    void (*set_client)(const struct mach_header *, intptr_t, const char *, uintptr_t) = dlsym(RTLD_DEFAULT, "sp_set_client");
    if (!set_client) {
        say(@"FAIL: libspSystem has no sp_set_client");
        *problem = @"the app's libspSystem has no sp_set_client";
        return 1;
    }
    set_client(spguest_header(g), spguest_slide(g), path.fileSystemRepresentation, (uintptr_t)spguest_text_alias(g, NULL, NULL));
    if (!spguest_link(g, err, sizeof err)) {
        say([NSString stringWithFormat:@"FAIL link: %s", err]);
        *problem = @(err);
        return 1;
    }
    map = nil;  // rewrite dictionary is no longer needed after binding finishes
    // Every image the client links is initialized now. No microphone: the app has no
    // NSMicrophoneUsageDescription (voice chat can't work on the device), so a capture permission request
    // would get the process killed; the AudioToolbox shim makes AVCaptureDevice answer "denied"
    // (spaudiotoolbox.m says why).
    void (*no_mic)(void) = dlsym(RTLD_DEFAULT, "sp_audio_no_microphone");
    if (no_mic) no_mic();
    else say(@"audio: can't refuse the microphone: voice chat settings may stop the app");
    double load, link, init;
    spguest_times(g, &load, &link, &init);
    say([NSString stringWithFormat:@"loaded and linked in %.3f s (prepare %.3f s, detach %.3f s, load %.3f s with both, link %.3f s), "
                                   @"plus %.3f s for the internet; initializers, then main",
                                   now() - t0 - t_net, t_prepare, t_detach, load, link, t_net]);
    const char *apple[] = {path.fileSystemRepresentation, NULL};
    return spguest_run(g, argc, (const char **)argv, (const char **)environ, apple);
}

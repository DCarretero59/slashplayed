// The loopback VPN, on the launcher's side. The JIT helper reaches the device's own developer services
// (RemotePairing at 10.7.0.1, port 49152 by default) through a loopback VPN, one that sends 10.7.0.1 back to this
// device, and it has to be on at every start: LocalDevVPN doesn't turn itself back on after a restart. When
// it's off, the launch waits for it here rather than failing with "turn it on, then open Slashplayed again":
// opening an app that's still running only brings it back to the front, so that took a force quit.
//
// Any such VPN works: a connect through it, tried again and again off the main thread (spconnect.m says how
// often), is what ends the wait, whichever app made it (issue #171: Apple took LocalDevVPN off the App Store in
// December 2026, so new devices can't get it). Only LocalDevVPN can be turned on from here: when it's installed (canOpenURL, with
// localdevvpn in Info.plist's LSApplicationQueriesSchemes), the screen opens
// localdevvpn://enable?scheme=slashplayed, once by itself and again from its button. LocalDevVPN
// (com.jkcoxson.LocalDevVPN, its LocalDevVPNApp.swift) turns its VPN on and, a second later, opens
// slashplayed:// (Info.plist's CFBundleURLTypes), which brings Slashplayed back. The URL itself needs no
// handling here. Without LocalDevVPN the screen says to turn on the VPN in its own app and come back. On iOS
// the app is suspended while it's in the background, and the tries pick up again when it's back.
//
// A paid team's app carries a loopback VPN of its own (tunnel/, PlugIns/SPTunnel.appex; a free team's profiles
// can't have Network Extensions, so its app has none). iOS runs one VPN at a time, so starting it turns off
// whatever VPN the person had on (Mullvad, Tailscale, WireGuard, LocalDevVPN), and it stays off after the game.
// So the wait turns Slashplayed's on by itself (NETunnelProviderManager, tunnel_on below, with no screen when it
// comes up) only when no other VPN is connected (sp_vpn_others), and without waiting for the first connect to
// time out when its configuration is the one enabled, too (first_connect). With another on, its screen asks
// first: Use Slashplayed's VPN (with an unticked "Don't ask again" choice), or Keep Mine. Choosing "Don't ask
// again" (always_key) lets later launches enable and start Slashplayed's at once over another VPN with no screen,
// falling back to the question and today's wait if ours fails to start or iOS refuses; Settings and Keep Mine
// both clear it. Keep Mine, and Use Another VPN after the person didn't allow it,
// are remembered (mine_key), and from then on the wait is the any-loopback one below, LocalDevVPN's open
// included, with a way back. Don't Allow on iOS's prompt is remembered too (declined_key): later launches show
// the screen rather than ask again by themselves. The first time, iOS asks the person to allow the
// configuration (and for the passcode), over this app's screen.
//
// A refused connect means something else: the VPN is on, and the device's own services refuse through it.
// That's cellular data: they answer through a loopback VPN only on Wi-Fi (LocalDevVPN's issue 31,
// "Apple-enforced"; on the iPhone with Wi-Fi off, errno 61, where LocalDevVPN off times out, errno 60). Turning
// the VPN on again doesn't help there, so the screen says to join Wi-Fi or turn on Airplane Mode for now (sp_net_wait, below, says when to turn it off), and the same connects
// end the wait (the iPhone, 2026-11-14: Airplane Mode on from this screen, through within a second).
//
// A refused connect on Wi-Fi can also be the port: RemotePairing's network listener isn't always on 49152. An
// iPhone 16 on iOS 27.3 beta (24C5037i), on Wi-Fi, advertised _remotepairing._tcp at port 50022 and refused
// 49152, from the Mac too (2026-11-22). So before saying "Connect to Wi-Fi", a refused connect browses Bonjour
// for _remotepairing._tcp and tries each advertised port at 10.7.0.1 (sp_bonjour_loopbacks, sppair.m), this
// device's own service first. The ports that connect are the helper's endpoints (sp_vpn_endpoints), and a
// tunnel that fails where a connect goes through searches again once (spjit.m's session), since 49152 itself
// may be some other listener now.
#import <CFNetwork/CFNetwork.h>
#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <NetworkExtension/NetworkExtension.h>
#import <UIKit/UIKit.h>
#import "spconnect.h"
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <limits.h>
#include <net/if.h>
#include <netdb.h>
#include <netinet/in.h>
#include <os/lock.h>
#include <poll.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

void sp_launch_say(NSString *s);  // launcher.m
void (^sp_launch_uikit(void))(double);  // launcher.m
int sp_traced(void);  // spjit.m

static NSString *const localdevvpn_enable_url = @"localdevvpn://enable?scheme=slashplayed";

static void say(NSString *s) { sp_launch_say([@"vpn: " stringByAppendingString:s]); }

static double now(void) { return CFAbsoluteTimeGetCurrent(); }

NSArray<NSString *> *sp_bonjour_loopbacks(const char *type, double seconds, void (^pump)(double));  // sppair.m

#define RP_DEFAULT @"10.7.0.1:49152"

// Where the helper reaches the device's RemotePairing service through the VPN, in the order it tries
// them (helper/Device.swift's Tunnel.open): 10.7.0.1:49152 alone until a Bonjour search found more (search),
// and the one a tunnel last came up through first (sp_vpn_worked). Set from the main thread and the wait's
// background loop.
static NSArray<NSString *> *rp_endpoints;
static os_unfair_lock rp_lock = OS_UNFAIR_LOCK_INIT;

NSArray<NSString *> *sp_vpn_endpoints(void) {
    os_unfair_lock_lock(&rp_lock);
    NSArray<NSString *> *list = rp_endpoints ?: @[RP_DEFAULT];
    os_unfair_lock_unlock(&rp_lock);
    return list;
}

static void set_endpoints(NSArray<NSString *> *list) {
    os_unfair_lock_lock(&rp_lock);
    rp_endpoints = [list copy];
    os_unfair_lock_unlock(&rp_lock);
}

static int port_of(NSString *endpoint) { return [endpoint substringFromIndex:@"10.7.0.1:".length].intValue; }

// 0 when a TCP connect to `a` goes through within `timeout_ms`, else the errno (ECANCELED if `cancel_gen`
// changes from `expected_gen` while waiting).
static int connect_addr_timeout(const struct sockaddr *a, socklen_t size, int timeout_ms,
                                atomic_uint *cancel_gen, unsigned int expected_gen) {
    int fd = socket(a->sa_family, SOCK_STREAM, 0);
    if (fd < 0) return errno;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        int err = errno;
        close(fd);
        return err;
    }
    int r = connect(fd, a, size);
    int err = r == 0 ? 0 : errno;
    if (err == EINPROGRESS) {
        if (timeout_ms < 0) timeout_ms = 0;
        uint64_t deadline_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + (uint64_t)timeout_ms * 1000000ULL;
        for (;;) {
            if (cancel_gen && atomic_load(cancel_gen) != expected_gen) {
                err = ECANCELED;
                break;
            }
            uint64_t t = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            if (t >= deadline_ns) {
                err = ETIMEDOUT;
                break;
            }
            int rem_ms = (int)MIN((deadline_ns - t + 999999ULL) / 1000000ULL, (uint64_t)INT_MAX);
            int slice = (cancel_gen && rem_ms > 100) ? 100 : rem_ms;
            struct pollfd p = {.fd = fd, .events = POLLOUT};
            int pr = poll(&p, 1, slice);
            if (pr == 1) {
                socklen_t len = sizeof err;
                err = getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 ? err : errno;
                break;
            }
            if (pr < 0) {
                if (errno == EINTR) continue;
                err = errno;
                break;
            }
        }
    }
    close(fd);
    return err;
}

static int connect_errno_timeout(int port, int timeout_ms, atomic_uint *cancel_gen, unsigned int expected_gen) {
    struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    inet_pton(AF_INET, "10.7.0.1", &a.sin_addr);
    return connect_addr_timeout((struct sockaddr *)&a, sizeof a, timeout_ms, cancel_gen, expected_gen);
}

static struct sockaddr_in loopback(int port) {
    struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET, .sin_port = htons(port)};
    inet_pton(AF_INET, "10.7.0.1", &a.sin_addr);
    return a;
}

static int connect_errno(int port) {
    struct sockaddr_in a = loopback(port);
    return sp_connect((struct sockaddr *)&a, sizeof a);
}

void sp_wg_ensure(void);  // spwireguard.swift
BOOL sp_wg_seen(void);  // spwireguard.swift
BOOL sp_wg_configured(void);  // spwireguard.swift
void sp_vpn_wireguard(UIViewController *screen, BOOL on);  // spvpnscreen.swift

// The device's likeliest RemotePairing endpoint, to connect to through the VPN. With WireGuard, the connect
// goes through only while a reflector runs (spwg.swift), so this one's started first when the device has a
// WireGuard config.
static struct sockaddr_in likeliest(void) {
    sp_wg_ensure();
    return loopback(port_of(sp_vpn_endpoints().firstObject));
}

// 0 when a TCP connect to it goes through, else the errno.
int sp_vpn_errno(void) {
    struct sockaddr_in a = likeliest();
    return sp_connect((struct sockaddr *)&a, sizeof a);
}

static atomic_uint start_probe_gen;

static BOOL has_tunnel(void);
static BOOL pref(NSString *key);
static NSString *const mine_key = @"sp_vpn_mine", *const declined_key = @"sp_vpn_declined",
                       *const always_key = @"sp_vpn_always";

// One-shot, non-blocking loopback VPN readiness check for the start screen (no background polling loop and no
// Bonjour browse): tries one bounded connect to the current loopback endpoint on a serial queue and calls
// `done` on the main queue with 0 (ready), ECONNREFUSED (VPN on; cellular data or RemotePairing on another
// port, diagnosed at game launch), ECANCELED (debugger already attached or Slashplayed's own built-in VPN
// will start automatically at game launch, so no pre-launch warning is needed), or another errno (VPN off).
// Superseded or cancelled probes (sp_vpn_probe_cancel) drop silently.
void sp_vpn_probe_start(void (^done)(int err)) {
    unsigned int gen = atomic_fetch_add(&start_probe_gen, 1) + 1;
    if (sp_traced() || (has_tunnel() && !pref(mine_key) && !pref(declined_key))) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (atomic_load(&start_probe_gen) == gen) done(ECANCELED);
        });
        return;
    }
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("slashplayed.start-vpn-probe", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(queue, ^{
        if (atomic_load(&start_probe_gen) != gen) return;
        sp_wg_ensure();
        int port = port_of(sp_vpn_endpoints().firstObject);
        if (port <= 0 || port > 65535) port = 49152;
        int err = connect_errno_timeout(port, 1000, &start_probe_gen, gen);
        if (err == ECANCELED || atomic_load(&start_probe_gen) != gen) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (atomic_load(&start_probe_gen) == gen) done(err);
        });
    });
}

void sp_vpn_probe_cancel(void) {
    atomic_fetch_add(&start_probe_gen, 1);
}

// Opens LocalDevVPN via its verified enable URL (returning to slashplayed:// once on), for the start screen's
// shortcut. Calls `done` on the main queue with whether an app took the URL (NO when LocalDevVPN isn't installed).
void sp_vpn_open_app(void (^done)(BOOL opened)) {
    NSURL *url = [NSURL URLWithString:localdevvpn_enable_url];
    if (!url) {
        dispatch_async(dispatch_get_main_queue(), ^{ done(NO); });
        return;
    }
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL ok) {
        say(ok ? @"start screen: opened LocalDevVPN to turn it on" : @"start screen: couldn't open LocalDevVPN");
        dispatch_async(dispatch_get_main_queue(), ^{ done(ok); });
    }];
}

// The endpoints from a Bonjour search for _remotepairing._tcp: each advertised port that connects through
// the VPN, this device's own service first (sp_bonjour_loopbacks), then 49152. A connect alone doesn't
// prove a port is RemotePairing: the browse also finds other devices' services, and their port can be some
// other listener on this one, so those come after this device's own and the helper tries them in turn. YES
// when that changed the endpoints. `wait` waits on the browse.
static BOOL search(void (^wait)(double)) {
    NSArray<NSString *> *found = sp_bonjour_loopbacks("_remotepairing._tcp", 2, wait);
    if (!found) {
        say(@"_remotepairing._tcp: local network access refused, so only the default port is tried");
        return NO;
    }
    NSMutableArray<NSString *> *list = [NSMutableArray array];
    for (NSString *e in found) {
        int port = port_of(e);
        if (port <= 0 || port > 65535) continue;
        int err = connect_errno(port);
        if (err) say([NSString stringWithFormat:@"%@ (Bonjour): errno %d (%s)", e, err, strerror(err)]);
        else [list addObject:e];
    }
    if (![list containsObject:RP_DEFAULT]) [list addObject:RP_DEFAULT];
    if ([list isEqual:sp_vpn_endpoints()]) {
        say([NSString stringWithFormat:@"_remotepairing._tcp: %lu advertised, no other endpoint answers through the VPN",
             (unsigned long)found.count]);
        return NO;
    }
    say([NSString stringWithFormat:@"RemotePairing endpoints (Bonjour): %@", [list componentsJoinedByString:@", "]]);
    set_endpoints(list);
    return YES;
}

// A search again when a tunnel failed though a connect goes through: the port may be some other listener,
// not RemotePairing, since its port isn't fixed (spjit.m's session). YES when the endpoints changed.
BOOL sp_vpn_search(void (^pump)(double)) { return search(pump); }

// The endpoint a tunnel came up through (the status reply's "endpoint") goes first, so the next requests
// don't try the others before it.
void sp_vpn_worked(NSString *endpoint) {
    NSMutableArray<NSString *> *list = [sp_vpn_endpoints() mutableCopy];
    if (!endpoint || ![list containsObject:endpoint] || [list.firstObject isEqual:endpoint]) return;
    [list removeObject:endpoint];
    [list insertObject:endpoint atIndex:0];
    set_endpoints(list);
}

// The scene's root view controller, which the launcher's screens (this one, sppair.m's, splogin.m's) are
// presented over.
UIViewController *sp_scene_root(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        UIWindow *w = ws.keyWindow ?: ws.windows.firstObject;
        if (w.rootViewController) return w.rootViewController;
    }
    return nil;
}

// ---- the screen (spvpnscreen.swift: only the screen; its button comes back here)

UIViewController *sp_vpn_screen(NSString *noun, BOOL localDevVPN, BOOL hasTunnel, void (^turnOn)(void), void (^useOwn)(BOOL always),
                                void (^keepMine)(void));  // spvpnscreen.swift
void sp_vpn_mode(UIViewController *screen, NSInteger mode);  // spvpnscreen.swift
void sp_vpn_refused(UIViewController *screen, BOOL refused);  // spvpnscreen.swift
void sp_screen_status(UIViewController *screen, NSString *text);  // spstyle.swift

static NSURL *enable_url(void) { return [NSURL URLWithString:@"localdevvpn://enable?scheme=slashplayed"]; }

// Whether LocalDevVPN is installed, so the screen offers to turn it on. $SP_VPN_NO_LOCALDEVVPN=1 (run.sh passes
// it) answers no on a device that has it, to try the screen and wait as a device without it has them. And no
// once this device has its WireGuard tunnel (spwireguard.swift): the person chose WireGuard, so the screen
// speaks to it, and LocalDevVPN isn't opened over it.
static BOOL has_localdevvpn(void) {
    if ([NSProcessInfo.processInfo.environment[@"SP_VPN_NO_LOCALDEVVPN"] isEqual:@"1"] || sp_wg_configured()) return NO;
    return [UIApplication.sharedApplication canOpenURL:enable_url()];
}

// Opens LocalDevVPN to turn it on.
static void turn_on(UIViewController *screen) {
    sp_screen_status(screen, @"Opening LocalDevVPN…");
    [UIApplication.sharedApplication openURL:enable_url() options:@{} completionHandler:^(BOOL ok) {
        say(ok ? @"opened LocalDevVPN to turn it on" : @"couldn't open LocalDevVPN");
        sp_screen_status(screen, ok ? @"Waiting for LocalDevVPN…" : @"Couldn't open LocalDevVPN. Open it and turn it on.");
    }];
}

// Whether this device has no network: no address but link-local on Wi-Fi (en*) or cellular (pdp_ip*; IPv6 too,
// for an IPv6-only carrier),
// as in Airplane Mode. WireGuard pauses its tunnel then (wireguard-apple's "Connectivity offline, pausing
// backend") while Settings still shows it Connected, and a connect through it times out as if it were off. So
// on a device with its WireGuard tunnel, a timeout while offline is the Wi-Fi state, not "Turn on WireGuard"
// (the iPhone 16 Pro, 2026-12-21: Airplane Mode turned the screen to "Turn on WireGuard").
static BOOL offline(void) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return NO;
    BOOL online = NO;
    for (struct ifaddrs *i = list; i && !online; i = i->ifa_next) {
        if (!i->ifa_addr || !(i->ifa_flags & IFF_UP)) continue;
        if (strncmp(i->ifa_name, "en", 2) && strncmp(i->ifa_name, "pdp_ip", 6)) continue;
        if (i->ifa_addr->sa_family == AF_INET) {
            uint32_t a = ntohl(((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr);
            online = (a >> 16) != 0xA9FE;  // 169.254/16: link-local, no network
        } else if (i->ifa_addr->sa_family == AF_INET6) {
            online = !IN6_IS_ADDR_LINKLOCAL(&((struct sockaddr_in6 *)i->ifa_addr)->sin6_addr);
        }
    }
    freeifaddrs(list);
    return !online;
}

// Whether a failed connect is the "Connect to Wi-Fi" state: refused (the VPN on, its services answering only on
// Wi-Fi), or WireGuard's tunnel with no network at all (offline, above). `*wireguard`: the WireGuard wording.
// `own`: Slashplayed's own tunnel is the VPN in use, so a WireGuard tunnel set up on the device says nothing
// about this one (Airplane Mode does help it: the iPhone 16 Pro's prepare finished in Airplane Mode).
static BOOL wifi_state(int e, BOOL own, BOOL *wireguard) {
    if (own) {
        *wireguard = NO;
        return e == ECONNREFUSED;
    }
    BOOL paused = e == ETIMEDOUT && sp_wg_configured() && offline();
    *wireguard = paused || (e == ECONNREFUSED && sp_wg_seen());
    return e == ECONNREFUSED || paused;
}

// ---- Slashplayed's own loopback VPN (tunnel/SPTunnelProvider.swift)
//
// On the main thread throughout: NetworkExtension calls back on the main queue, which the wait's pump serves.

static NSString *tunnel_id(void) { return [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".tunnel"]; }

// The screen's modes (spvpnscreen.swift): any loopback VPN, Slashplayed's own, or the choice with another VPN on.
enum { MODE_ANY = 0, MODE_OWN = 1, MODE_CHOICE = 2 };

// The person chose their own VPN (Keep Mine, Use Another VPN), and Don't Allow on iOS's prompt. Each cleared by
// choosing Slashplayed's again (Use Slashplayed's VPN, Turn On).
static BOOL pref(NSString *key) { return [NSUserDefaults.standardUserDefaults boolForKey:key]; }
static void set_pref(NSString *key, BOOL on) {
    if (on) [NSUserDefaults.standardUserDefaults setBool:YES forKey:key];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
}

BOOL sp_vpn_always(void) { return pref(always_key); }

void sp_vpn_clear_always(void) {
    if (!pref(always_key)) return;
    set_pref(always_key, NO);
    say(@"cleared always use Slashplayed's VPN");
}

// The interfaces of the VPNs connected now. An app can't list another app's VPN configurations, so this looks at
// the device's interfaces: a connected VPN's tunnel interface (utun, ipsec, ppp, tap, tun) up with an IPv4
// address, its tunnel address. IPv6 doesn't count: the utuns iOS keeps up for itself carry fe80 ones, and the
// Mac's developer connection (CoreDevice over the network) is a utun with a ULA that changes each session, so
// any device a Mac's devicectl or Xcode talked to would see a VPN on every launch (headset, visionOS 27.2,
// 2026-12-21). The system proxy settings' per-interface (__SCOPED__) entries are added too. On the headset,
// WireGuard's tunnel showed as a utun with IPv4, and Tailscale's as one with IPv4 and in __SCOPED__ (only once
// it had finished connecting). A VPN this misses would be turned off when Slashplayed's own starts, which the
// person can undo with Use Another VPN.
// Slashplayed's own shows here too while it's up: callers ask only when it isn't. Each name says what made it
// count ("utun5 ipv4", "utun3 proxy"), for the drill's log.
NSArray<NSString *> *sp_vpn_others(void) {
    NSArray *prefixes = @[@"utun", @"ipsec", @"ppp", @"tap", @"tun"];
    BOOL (^tunnel)(NSString *) = ^BOOL(NSString *name) {
        for (NSString *prefix in prefixes) if ([name hasPrefix:prefix]) return YES;
        return NO;
    };
    NSMutableSet *found = [NSMutableSet set];
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) == 0) {
        for (struct ifaddrs *i = list; i; i = i->ifa_next) {
            if (!i->ifa_addr || !(i->ifa_flags & IFF_UP) || !tunnel(@(i->ifa_name))) continue;
            NSString *family = i->ifa_addr->sa_family == AF_INET ? @"ipv4" : nil;
            if (family) [found addObject:[NSString stringWithFormat:@"%s %@", i->ifa_name, family]];
        }
        freeifaddrs(list);
    }
    NSDictionary *settings = CFBridgingRelease(CFNetworkCopySystemProxySettings());
    NSDictionary *scoped = settings[@"__SCOPED__"];
    if ([scoped isKindOfClass:NSDictionary.class])
        for (NSString *name in scoped) if (tunnel(name)) [found addObject:[name stringByAppendingString:@" proxy"]];
    return [found.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

// Whether this app has its own tunnel. $SP_VPN_NO_TUNNEL=1 (run.sh passes it) answers no in an app that has it,
// to try the wait as a free team's app has it.
static BOOL has_tunnel(void) {
    if ([NSProcessInfo.processInfo.environment[@"SP_VPN_NO_TUNNEL"] isEqual:@"1"]) return NO;
    NSURL *appex = [NSBundle.mainBundle.builtInPlugInsURL URLByAppendingPathComponent:@"SPTunnel.appex"];
    return [NSFileManager.defaultManager fileExistsAtPath:appex.path];
}

static NSString *status_name(NEVPNStatus s) {
    switch (s) {
        case NEVPNStatusInvalid: return @"invalid";
        case NEVPNStatusDisconnected: return @"disconnected";
        case NEVPNStatusConnecting: return @"connecting";
        case NEVPNStatusConnected: return @"connected";
        case NEVPNStatusReasserting: return @"reasserting";
        case NEVPNStatusDisconnecting: return @"disconnecting";
    }
    return [NSString stringWithFormat:@"%ld", (long)s];
}

static NSString *error_text(NSError *e) { return [NSString stringWithFormat:@"%@ %ld (%@)", e.domain, (long)e.code, e.localizedDescription]; }

// Calls `then` once `m`'s status is one `ok` takes (YES), or at `until` (NO), checking every 50 ms.
static void when_status(NETunnelProviderManager *m, BOOL (^ok)(NEVPNStatus), double until, void (^then)(BOOL)) {
    if (ok(m.connection.status)) return then(YES);
    if (now() > until) return then(NO);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        when_status(m, ok, until, then);
    });
}

static BOOL own_up(void);

// `again`: once more by itself when it doesn't connect. On the iPhone 16 Pro, the first start after a reinstall
// that changed the signing certificate (the Mac's Xcode identity to slashplayed-companion's) stayed disconnected
// for the whole 10 s, and the next start, from the screen's button, connected in 0.17 s (2026-12-21; the cause
// is unconfirmed, since the device's system log wasn't readable). So the retry loads the configuration again
// first, as that tap did, before the person sees a screen.
static void tunnel_start(NETunnelProviderManager *m, BOOL again, BOOL (^cancelled)(void), void (^done)(NSString *problem)) {
    if (cancelled && cancelled()) return done(nil);
    NSError *e = nil;
    double t = now();
    if (![m.connection startVPNTunnelAndReturnError:&e]) {
        say([@"couldn't start Slashplayed's VPN: " stringByAppendingString:error_text(e)]);
        return done(e.localizedDescription);
    }
    // 0.1 to 0.5 s on the iPhone 13 Pro (research/tunneltest).
    when_status(m, ^BOOL(NEVPNStatus s) { return s == NEVPNStatusConnected || (cancelled && cancelled()); }, t + 10, ^(BOOL up) {
        if (cancelled && cancelled()) {
            if (!own_up() && m.connection.status != NEVPNStatusDisconnected && m.connection.status != NEVPNStatusInvalid)
                [m.connection stopVPNTunnel];
            return done(nil);
        }
        if (!up && again) {
            say([NSString stringWithFormat:@"Slashplayed's VPN didn't connect within 10 s (%@): starting it once more",
                 status_name(m.connection.status)]);
            // Started again only once it's stopped: a start against a session still disconnecting can fail.
            [m.connection stopVPNTunnel];
            when_status(m, ^BOOL(NEVPNStatus s) {
                return s == NEVPNStatusDisconnected || s == NEVPNStatusInvalid || (cancelled && cancelled());
            }, now() + 5, ^(BOOL stopped) {
                if (cancelled && cancelled()) return done(nil);
                if (!stopped) say([NSString stringWithFormat:@"Slashplayed's VPN is still %@ after 5 s: starting it anyway",
                                   status_name(m.connection.status)]);
                [m loadFromPreferencesWithCompletionHandler:^(NSError *e) {
                    if (cancelled && cancelled()) return done(nil);
                    if (e) say([@"couldn't load the VPN configuration again: " stringByAppendingString:error_text(e)]);
                    tunnel_start(m, NO, cancelled, done);
                }];
            });
            return;
        }
        say(up ? [NSString stringWithFormat:@"Slashplayed's VPN connected after %.2f s", now() - t]
               : [NSString stringWithFormat:@"Slashplayed's VPN didn't connect within 10 s (%@)", status_name(m.connection.status)]);
        done(up ? nil : @"Slashplayed's VPN didn't connect.");
    });
}

// Whether iOS is asking the person to allow the configuration now: the wait shows its screen behind the prompt.
static BOOL tunnel_asking;

// Turns the tunnel on: its configuration loaded (added the first time, which iOS asks the person to allow, and
// enabled again when another VPN was chosen in Settings since), then started. Started again when it says it's
// on, since the wait only gets here when nothing answers through it: on the iPhone a tunnel left on for hours
// still said connected but turned nothing around, and a stop and start fixed it (2026-12-13). `done` gets nil
// once it's connected, else what went wrong, for the screen's status line. `again` as tunnel_start's.
static void tunnel_on(BOOL again, BOOL (^cancelled)(void), void (^done)(NSString *problem)) {
    [NETunnelProviderManager loadAllFromPreferencesWithCompletionHandler:^(NSArray<NETunnelProviderManager *> *all, NSError *e) {
        if (cancelled && cancelled()) return done(nil);
        if (e) {
            say([@"couldn't read the VPN configurations: " stringByAppendingString:error_text(e)]);
            return done(e.localizedDescription);
        }
        NETunnelProviderManager *found = nil;
        for (NETunnelProviderManager *m in all)
            if ([((NETunnelProviderProtocol *)m.protocolConfiguration).providerBundleIdentifier isEqual:tunnel_id()]) found = m;
        void (^start)(NETunnelProviderManager *) = ^(NETunnelProviderManager *m) {
            if (cancelled && cancelled()) return done(nil);
            NEVPNStatus s = m.connection.status;
            if (s == NEVPNStatusDisconnected || s == NEVPNStatusInvalid) return tunnel_start(m, again, cancelled, done);
            say([NSString stringWithFormat:@"Slashplayed's VPN is %@, but nothing answers through it: starting it again", status_name(s)]);
            [m.connection stopVPNTunnel];
            when_status(m, ^BOOL(NEVPNStatus s) {
                return s == NEVPNStatusDisconnected || s == NEVPNStatusInvalid || (cancelled && cancelled());
            }, now() + 5, ^(BOOL stopped) { tunnel_start(m, again, cancelled, done); });
        };
        if (found.enabled) return start(found);
        NETunnelProviderManager *m = found ?: [NETunnelProviderManager new];
        NETunnelProviderProtocol *proto = [NETunnelProviderProtocol new];
        proto.providerBundleIdentifier = tunnel_id();
        proto.serverAddress = @"10.7.0.1";  // what Settings > VPN shows; the provider doesn't read it
        m.protocolConfiguration = proto;
        m.localizedDescription = @"Slashplayed";
        m.enabled = YES;
        say(found ? @"enabling Slashplayed's VPN configuration" : @"adding Slashplayed's VPN configuration (iOS asks the person to allow it)");
        tunnel_asking = !found;
        BOOL asked = !found;
        [m saveToPreferencesWithCompletionHandler:^(NSError *e) {
            tunnel_asking = NO;
            if (cancelled && cancelled()) return done(nil);
            if (e) {
                // Don't Allow is one of these (NEVPNErrorDomain 5 on the iPhone 16 Pro): remembered, so later
                // launches show the screen rather than ask again by themselves.
                say([@"the VPN configuration wasn't saved: " stringByAppendingString:error_text(e)]);
                if (asked) set_pref(declined_key, YES);
                return done(asked ? @"Slashplayed's VPN wasn't added. Tap Turn On, then Allow, or use another VPN."
                                  : e.localizedDescription);
            }
            set_pref(declined_key, NO);
            // A saved configuration has to be loaded again before it starts (NEVPNErrorConfigurationInvalid otherwise).
            [m loadFromPreferencesWithCompletionHandler:^(NSError *e) {
                if (cancelled && cancelled()) return done(nil);
                if (e) {
                    say([@"couldn't load the saved VPN configuration: " stringByAppendingString:error_text(e)]);
                    return done(e.localizedDescription);
                }
                start(m);
            }];
        }];
    }];
}

// Slashplayed's own configuration, nil without one (well under a second: it's read from the device's preferences).
static void own_manager(void (^then)(NETunnelProviderManager *m)) {
    [NETunnelProviderManager loadAllFromPreferencesWithCompletionHandler:^(NSArray<NETunnelProviderManager *> *all, NSError *e) {
        NETunnelProviderManager *found = nil;
        for (NETunnelProviderManager *m in all)
            if ([((NETunnelProviderProtocol *)m.protocolConfiguration).providerBundleIdentifier isEqual:tunnel_id()]) found = m;
        then(found);
    }];
}

// Its status, NEVPNStatusInvalid without one, waited for with `pump`.
static NEVPNStatus own_status(void (^pump)(double)) {
    __block NEVPNStatus st = NEVPNStatusInvalid;
    __block BOOL done = NO;
    own_manager(^(NETunnelProviderManager *m) {
        if (m) st = m.connection.status;
        done = YES;
    });
    for (double end = now() + 5; !done && now() < end;) pump(0.02);
    return st;
}

// ---- the wait

// Whether Slashplayed's own VPN is up, by its address (tunnel/SPTunnelProvider.swift), for a normal launch to look
// at too: this takes microseconds, and asking NetworkExtension is a trip to another process.
static BOOL own_up(void) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) return NO;
    BOOL up = NO;
    for (struct ifaddrs *i = list; i && !up; i = i->ifa_next)
        up = i->ifa_addr && i->ifa_addr->sa_family == AF_INET && (i->ifa_flags & IFF_UP)
            && ((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr == inet_addr("10.7.1.1");
    freeifaddrs(list);
    return up;
}

// The last connect that went through, went through Slashplayed's own VPN (sp_vpn_wait).
static NSString *const used_key = @"sp_vpn_used_own";

// How a look before the first connect failed went. NONE too when a start failed at once: that one doesn't count.
typedef NS_ENUM(NSInteger, SPEarly) { EARLY_NONE, EARLY_FAILED, EARLY_UP, EARLY_ASK, EARLY_REPLACE_FAILED };

// The first connect in an app with its own tunnel: its errno, 0 when it goes through. With the VPN off nothing
// answers, and that takes 3 s to say; Slashplayed's own is usually what's off (after a restart, say), and
// connects in well under one. So once the connect has gone 0.25 s without an answer (through a VPN that's on it
// takes milliseconds), this looks at the VPNs, and starts Slashplayed's when nothing speaks against it
// (sp_vpn_may_start), enables and starts it over another VPN when the person chose to always switch
// (sp_vpn_may_replace), or returns EARLY_ASK to show the choice screen right away when another VPN is on and
// Slashplayed's own was used last (sp_vpn_may_ask), while the wait's connect tries keep going behind it.
// Otherwise, or when a start fails, the connect has its 3 s all the same, and the wait goes on as it does after
// any failed one: sooner, it could miss another VPN that's still connecting. Without `always`, this only starts
// the configuration as it is: it never enables it, which would turn another's off, and a start of one that's no
// longer enabled fails. One line in the log says what was found, and what came of it.
static int first_connect(void (^*pump)(double), SPEarly *early, NSString **earlyProblem) {
    __block BOOL asked = NO, loaded = NO, no = NO, starting = NO, cancel = NO;
    __block void (^ui)(double) = nil;
    __block NETunnelProviderManager *own = nil;
    __block SPEarly how = EARLY_NONE;
    __block NSString *prob = nil;
    double t = now();
    int err = sp_connect_meanwhile(likeliest(), 0.25, ^(double s) { (*pump)(s); }, ^{
        if (starting) return SPMeanwhileStarted;
        if (how == EARLY_UP) return SPMeanwhileDone;
        if (no) return SPMeanwhileNothing;
        if (!asked) {
            asked = YES;
            own_manager(^(NETunnelProviderManager *m) {
                own = m;
                loaded = YES;
            });
        }
        if (!loaded) return SPMeanwhileNothing;
        NEVPNStatus st = own ? own.connection.status : NEVPNStatusInvalid;
        NSArray<NSString *> *others = sp_vpn_others();
        SPVPNs v = {.off = st == NEVPNStatusDisconnected, .chosen = own.enabled, .used = pref(used_key),
                    .others = others.count > 0, .mine = pref(mine_key), .declined = pref(declined_key),
                    .always = pref(always_key)};
        BOOL may = sp_vpn_may_start(v);
        BOOL replace = !may && sp_vpn_may_replace(v);
        BOOL ask = !may && !replace && sp_vpn_may_ask(v);
        // As the wait below: UIKit up for the launch watchdog, since a start can take its 10 s, or the choice
        // screen is about to show. On the headset that takes a while itself, so the connect and the VPNs are
        // looked at once more after it.
        if ((may || replace || ask) && !ui) {
            double before = now();
            ui = sp_launch_uikit();
            if (ui && sp_scene_root()) {
                *pump = ui;
                if (now() - before > 0.1) asked = loaded = NO;
                return SPMeanwhileNothing;
            }
            may = replace = ask = NO;
        }
        say([NSString stringWithFormat:@"no answer after %.2f s; Slashplayed's VPN is %@, %@, %@; other VPNs on: %@%@: %@",
             now() - t, status_name(st), v.chosen ? @"enabled" : @"not enabled", v.used ? @"used last" : @"not used last",
             others.count ? [others componentsJoinedByString:@", "] : @"none", v.mine || v.declined ? @"; the person said no" : @"",
             may ? @"starting it now"
                 : replace ? @"starting it now (the person chose to always use Slashplayed's VPN)"
                 : ask ? @"asking now"
                 : @"waiting for the connect to fail"]);
        if (ask) {
            how = EARLY_ASK;
            return SPMeanwhileDone;
        }
        if (!may && !replace) {
            no = YES;
            return SPMeanwhileNothing;
        }
        starting = YES;
        double began = now();
        if (replace) {
            // Enable and start Slashplayed's VPN over the other VPN. If it fails or iOS says no, fall back to
            // the choice screen and today's wait.
            tunnel_on(NO, ^BOOL { return cancel; }, ^(NSString *problem) {
                starting = NO;
                no = problem != nil;
                prob = problem;
                how = !problem ? EARLY_UP : EARLY_REPLACE_FAILED;
            });
        } else {
            // Once: the wait below starts it the second time, after looking at the VPNs again.
            tunnel_start(own, NO, nil, ^(NSString *problem) {
                starting = NO;
                no = problem != nil;
                how = !problem ? EARLY_UP : now() - began > 5 ? EARLY_FAILED : EARLY_NONE;
            });
        }
        return starting ? SPMeanwhileStarted : SPMeanwhileNothing;
    });
    // Gone through while Slashplayed's was still starting: through its own already, or through another VPN after
    // all, and then that one stays.
    if (!err && starting) {
        cancel = YES;
        BOOL mine = own_up();
        say(mine ? @"a connect went through Slashplayed's VPN" : @"another VPN answered: stopping Slashplayed's");
        if (!mine) [own.connection stopVPNTunnel];
    }
    *early = how;
    if (earlyProblem) *earlyProblem = prob;
    return err;
}

static NSString *vpn_wait(void (^*pump)(double), NSString *noun);

// The wait (vpn_wait), and whose VPN it ended through, for the next one (sp_vpn_may_start).
NSString *sp_vpn_wait(void (^*pump)(double), NSString *noun) {
    NSString *problem = vpn_wait(pump, noun);
    if (!problem && has_tunnel() && own_up() != pref(used_key)) set_pref(used_key, own_up());
    return problem;
}

// Returns nil once a connect through the VPN works, right away when it's on. Else it shows the screen
// and waits, as long as it takes (the person can always leave the app), with *pump then UIKit's. A
// problem, for the person, only when there's no screen to wait on.
static NSString *vpn_wait(void (^*pump)(double), NSString *noun) {
    double began = now();
    BOOL hasOwn = has_tunnel();
    SPEarly early = EARLY_NONE;
    NSString *earlyProblem = nil;
    int err = hasOwn ? first_connect(pump, &early, &earlyProblem) : sp_vpn_errno();
    if (!err) return nil;
    if (early != EARLY_UP && early != EARLY_ASK) say([NSString stringWithFormat:@"%@: errno %d (%s)", sp_vpn_endpoints().firstObject, err, strerror(err)]);
    // On, but refused: maybe RemotePairing listens on another port.
    if (err == ECONNREFUSED && search(*pump) && !sp_vpn_errno()) return nil;
    // It waits on the person: UIKit has to be up for the launch watchdog (on iOS it already is).
    void (^ui)(double) = sp_launch_uikit();
    UIViewController *root = ui ? sp_scene_root() : nil;
    if (!root) {
        return [NSString stringWithFormat:@"Slashplayed couldn't reach this %@'s developer services.\n\nTurn on your "
                @"loopback VPN (LocalDevVPN, if you have it), then close Slashplayed and open it again.", noun];
    }
    *pump = ui;
    // Slashplayed's own tunnel, in a paid team's app: which way the wait goes (the header). By itself only when no
    // other VPN is on and the person hasn't said no; not when refused, since a VPN is on then and only Wi-Fi helps.
    __block NSInteger mode = MODE_ANY;
    __block BOOL busy = NO, done = NO;
    __block NSString *problem = early == EARLY_REPLACE_FAILED ? earlyProblem : nil;
    __block BOOL again = early != EARLY_FAILED;  // the start that failed already was the first of the two
    __block __weak UIViewController *weakScreen = nil;
    void (^own_on)(void) = ^{
        if (busy || done) return;
        busy = YES;
        problem = nil;
        if (weakScreen) sp_screen_status(weakScreen, @"Turning on Slashplayed's VPN…");
        tunnel_on(again, ^BOOL { return done; }, ^(NSString *p) {
            busy = NO;
            problem = p;
            if (weakScreen) sp_screen_status(weakScreen, p ?: @"");
        });
        again = YES;
    };
    if (hasOwn) {
        NEVPNStatus st = own_status(*pump);
        BOOL ownUp = early == EARLY_UP || st == NEVPNStatusConnected || st == NEVPNStatusConnecting || st == NEVPNStatusReasserting;
        // Slashplayed's own shows among them while it's up, so they're only looked at when it isn't.
        NSArray<NSString *> *others = ownUp ? @[] : sp_vpn_others();
        say([NSString stringWithFormat:@"Slashplayed's VPN is %@; other VPNs on: %@%@%@", status_name(st),
             others.count ? [others componentsJoinedByString:@", "] : @"none", pref(mine_key) ? @"; the person chose their own" : @"",
             pref(declined_key) ? @"; they didn't allow Slashplayed's" : @""]);
        // If the person chose to always use Slashplayed's VPN and first_connect didn't get to try (e.g. the app
        // was suspended while it loaded), start it here with no screen, falling back to the choice screen on error.
        BOOL autoReplace = early != EARLY_REPLACE_FAILED && pref(always_key) && !pref(mine_key) && !pref(declined_key)
            && !ownUp && st == NEVPNStatusDisconnected && others.count > 0;
        if (autoReplace) say(@"starting Slashplayed's VPN (the person chose to always use Slashplayed's VPN)");
        mode = ownUp ? MODE_OWN
             : pref(mine_key) ? MODE_ANY
             : early == EARLY_REPLACE_FAILED ? MODE_CHOICE
             : autoReplace ? MODE_OWN
             : others.count ? MODE_CHOICE
             : MODE_OWN;
        // Another VPN on may be the loopback, only not answering yet: on the headset WireGuard's tunnel was
        // still handshaking with the reflector (spwg.swift) when the first connect timed out, and the game
        // loaded through it 2 s later. So it gets a few more seconds before the person is asked anything.
        if (early != EARLY_ASK && others.count && mode != MODE_OWN && err != ECONNREFUSED) {
            static atomic_int late;
            static atomic_bool over;
            atomic_store(&late, err);
            atomic_store(&over, NO);
            double t = now();
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                int e = sp_connect_tries(8, ^{ return likeliest(); }, ^(int e) {
                    return e == ECONNREFUSED ? SPHeardStop : SPHeardGoOn;
                });
                if (!e || e == ECONNREFUSED) atomic_store(&late, e);
                atomic_store(&over, YES);
            });
            while (!atomic_load(&over)) (*pump)(0.05);
            int e = atomic_load(&late);
            if (!e) {
                say([NSString stringWithFormat:@"the loopback VPN answered after %.1f s more", now() - t]);
                return nil;
            }
            if (e == ECONNREFUSED && search(*pump) && !sp_vpn_errno()) return nil;
            err = e;
        }
        if (mode == MODE_OWN && err != ECONNREFUSED && (ownUp || !pref(declined_key))) {
            double t = early == EARLY_UP ? began : now();
            if (autoReplace) again = NO;
            if (early != EARLY_UP) own_on();
            // Up to two starts of 10 s each (tunnel_start's retry), plus the stop between them.
            while (busy && !tunnel_asking && now() - t < 30) (*pump)(0.05);
            if (!busy && !problem && !(err = sp_vpn_errno())) {
                // Not "the loopback VPN is on": the companion counts that line against the screen's (Marker.vpnOn).
                say([NSString stringWithFormat:@"Slashplayed's VPN is on, after %.2f s with no screen%@", now() - t,
                     early == EARLY_UP ? @" (since the launch asked: not waiting out the first connect)" : @""]);
                return nil;
            }
            if (!busy && !problem) {
                say([NSString stringWithFormat:@"%@ through Slashplayed's VPN: errno %d (%s)", sp_vpn_endpoints().firstObject, err, strerror(err)]);
                // Refused: RemotePairing on another port (search), or cellular data, whose screen has no button.
                if (err == ECONNREFUSED && search(*pump) && !(err = sp_vpn_errno())) {
                    say([NSString stringWithFormat:@"Slashplayed's VPN is on, after %.2f s with no screen", now() - t]);
                    return nil;
                }
                if (err != ECONNREFUSED) problem = @"Slashplayed's VPN is on, but nothing answers through it yet. Tap Turn On to start it again.";
            }
            if (autoReplace && (busy || problem)) mode = MODE_CHOICE;
        } else if (mode == MODE_OWN && err != ECONNREFUSED && !ownUp) {
            problem = @"You didn't allow Slashplayed's VPN. Tap Turn On, then Allow, or use another VPN.";
        }
    }
    // The latest connect's errno, 0 once one went through. Set before the screen is created so a tap
    // racing with a connect that already succeeded does nothing.
    static atomic_int last;
    atomic_store(&last, err);
    BOOL localDevVPN = has_localdevvpn();
    UIViewController *screen = sp_vpn_screen(noun, localDevVPN, hasOwn, ^{
        if (!atomic_load(&last)) return;
        if (mode == MODE_OWN) own_on();
        else turn_on(weakScreen);
    }, ^(BOOL always) {
        if (!atomic_load(&last)) return;
        say(always ? @"the person chose Slashplayed's VPN (always)" : @"the person chose Slashplayed's VPN");
        set_pref(mine_key, NO);
        if (always) set_pref(always_key, YES);
        mode = MODE_OWN;
        if (weakScreen) sp_vpn_mode(weakScreen, mode);
        own_on();
    }, ^{
        if (!atomic_load(&last)) return;
        say(@"the person chose their own VPN");
        set_pref(mine_key, YES);
        set_pref(always_key, NO);
        mode = MODE_ANY;
        if (weakScreen) sp_vpn_mode(weakScreen, mode);
    });
    weakScreen = screen;
    sp_vpn_mode(screen, mode);
    BOOL wg = NO, refused = wifi_state(err, mode == MODE_OWN, &wg);
    sp_vpn_wireguard(screen, wg);
    sp_vpn_refused(screen, refused);
    if (!refused && busy)
        sp_screen_status(screen, tunnel_asking ? @"Allow Slashplayed's VPN when iOS asks." : @"Still turning on Slashplayed's VPN…");
    else if (!refused && problem) sp_screen_status(screen, problem);
    [root presentViewController:screen animated:NO completion:nil];
    // One line: the companion follows it (ClientLauncher.Marker.vpnOff).
    say([NSString stringWithFormat:@"waiting for the loopback VPN (%@)", mode == MODE_OWN ? @"Slashplayed's own"
         : mode == MODE_CHOICE ? @"asking: another VPN is on" : localDevVPN ? @"LocalDevVPN installed"
         : sp_wg_configured() ? @"WireGuard's tunnel set up" : @"LocalDevVPN not installed"]);
    if (refused) say(err == ECONNREFUSED ? @"refused: the VPN is on, and this needs Wi-Fi (cellular data?)"
                                         : @"offline: WireGuard pauses with no network, and this needs Wi-Fi");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // Refused again: the port is looked for again every 10 s (local network access granted since, Wi-Fi
        // joined, the service moved).
        // At once when a refusal comes only now (Slashplayed's VPN turned on from the screen): the wait looked
        // already when it began refused.
        __block double looked = err == ECONNREFUSED ? now() : 0;
        sp_connect_tries(INFINITY, ^{ return likeliest(); }, ^(int e) {
            if (e == ECONNREFUSED && now() - looked > 10) {
                looked = now();
                search(^(double s) { usleep((useconds_t)(s * 1e6)); });
                return SPHeardStartOver;  // the next connect goes to what it found
            }
            atomic_store(&last, e);
            return SPHeardGoOn;
        });
        atomic_store(&last, 0);
        dispatch_async(dispatch_get_main_queue(), ^{});
    });
    double t = now(), checked = t;
    int was = err;
    BOOL opened = NO;
    for (int e; (e = atomic_load(&last));) {
        // The screen follows the connects: the VPN turned off or on while it waits.
        // Offline is looked at again only when the connect's errno changed, or every 2 s while it times out.
        if (e != was || (e == ETIMEDOUT && now() - checked > 2)) {
            was = e;
            checked = now();
            BOOL now_wifi = wifi_state(e, mode == MODE_OWN, &wg);
            if (now_wifi != refused) {
                refused = now_wifi;
                say([NSString stringWithFormat:@"%@: errno %d (%s)%@", sp_vpn_endpoints().firstObject, e, strerror(e),
                     !refused ? @"" : e == ECONNREFUSED ? @": the VPN is on, and this needs Wi-Fi (cellular data?)"
                                                        : @": offline, so WireGuard is paused: this needs Wi-Fi"]);
                if (refused) sp_vpn_wireguard(screen, wg);
                sp_vpn_refused(screen, refused);
            }
        }
        // Once, by itself, and only when it's off: an openURL from an app that isn't active yet goes nowhere.
        if (localDevVPN && mode == MODE_ANY && !opened && !refused && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
            opened = YES;
            turn_on(screen);
        }
        (*pump)(0.25);
    }
    done = YES;
    say([NSString stringWithFormat:@"the loopback VPN is on, after %.1f s", now() - t]);
    // Until it's gone, even unanimated: the root refuses a new presentation while this one is still on it,
    // and the headset's pairing screen comes right after (on the headset that left a black scene with the
    // pairing waiting behind it, 2026-10-22).
    __block BOOL gone = NO;
    [screen dismissViewControllerAnimated:NO completion:^{ gone = YES; }];
    for (double end = now() + 5; !gone && now() < end;) (*pump)(0.05);
    if (!gone) say(@"the VPN screen didn't go away");
    // The input view (spevent.m) takes the keys back.
    [root.view becomeFirstResponder];
    return nil;
}

// ---- the internet, once the helper has detached (issue #129)
//
// On cellular data, getting past "Connect to Wi-Fi" takes Airplane Mode (or cellular data off) until the
// helper has prepared the client's code, and the game signs in to Battle.net seconds after: turned back on
// once the game was loading, the cellular connection wasn't always back in time, and the sign-in failed
// (BLZ51901016). So once the helper has detached (spguestlaunch.m calls this then, before any of the client's
// code runs), a TCP connect to the game's region's Battle.net host (the patch service sppatch.m asks) has to go
// through. Not at the attach: the helper still needs its tunnel then, and nothing says a tunnel survives
// Airplane Mode going off under it. Online, that's one connect and no screen. Otherwise a screen (over the
// loading screen) says to turn the network back on and waits, as long as it takes; its Start Anyway is for a
// network that reaches the game but not that host.

UIViewController *sp_net_screen(NSString *noun, void (^startAnyway)(void));  // spvpnscreen.swift
NSString *sp_device_noun(void);  // spjit.m

static void net_say(NSString *s) { sp_launch_say([@"net: " stringByAppendingString:s]); }

// nil when a TCP connect to host:443 goes through using Apple's Happy Eyeballs (RFC 8305) and
// DNS64/NAT64 stack, else why not. Cancels promptly when `isCancelled()` flips true (Start Anyway)
// or the 3.5 s per-attempt budget expires so a broken IPv6/IPv4 candidate never blocks for 12+ s.
static NSString *internet_problem(NSString *host, BOOL (^isCancelled)(void)) {
    nw_endpoint_t endpoint = nw_endpoint_create_host(host.UTF8String, "443");
    nw_parameters_t params = nw_parameters_create_secure_tcp(NW_PARAMETERS_DISABLE_PROTOCOL,
                                                             NW_PARAMETERS_DEFAULT_CONFIGURATION);
    nw_connection_t conn = nw_connection_create(endpoint, params);
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSObject *stateLock = [NSObject new];
    __block BOOL finished = NO;
    __block NSString *result = nil;
    __block NSString *waitingNote = nil;

    nw_connection_set_queue(conn, q);
    nw_connection_set_state_changed_handler(conn, ^(nw_connection_state_t state, nw_error_t error) {
        if (state == nw_connection_state_ready) {
            @synchronized (stateLock) {
                if (!finished) {
                    finished = YES;
                    result = nil;
                    dispatch_semaphore_signal(sem);
                }
            }
            nw_connection_cancel(conn);
        } else if (state == nw_connection_state_failed) {
            NSString *msg = @"connection failed";
            if (error) {
                int code = nw_error_get_error_code(error);
                nw_error_domain_t dom = nw_error_get_error_domain(error);
                if (dom == nw_error_domain_posix)
                    msg = [NSString stringWithFormat:@"errno %d (%s)", code, strerror(code)];
                else if (dom == nw_error_domain_dns)
                    msg = [NSString stringWithFormat:@"resolve error %d", code];
                else
                    msg = [NSString stringWithFormat:@"network error %d/%d", (int)dom, code];
            }
            @synchronized (stateLock) {
                if (!finished) {
                    finished = YES;
                    result = msg;
                    dispatch_semaphore_signal(sem);
                }
            }
            nw_connection_cancel(conn);
        } else if (state == nw_connection_state_waiting) {
            NSString *note = @"waiting for network";
            if (error) {
                int code = nw_error_get_error_code(error);
                nw_error_domain_t dom = nw_error_get_error_domain(error);
                if (dom == nw_error_domain_posix)
                    note = [NSString stringWithFormat:@"waiting (errno %d: %s)", code, strerror(code)];
                else if (dom == nw_error_domain_dns)
                    note = [NSString stringWithFormat:@"waiting (resolve %d)", code];
                else
                    note = [NSString stringWithFormat:@"waiting (error %d/%d)", (int)dom, code];
            }
            @synchronized (stateLock) {
                waitingNote = note;
            }
        }
    });
    nw_connection_start(conn);

    double deadline = now() + 3.5;
    for (;;) {
        if (isCancelled && isCancelled()) {
            nw_connection_cancel(conn);
            return @"cancelled";
        }
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) == 0) {
            @synchronized (stateLock) { return result; }
        }
        if (now() >= deadline) {
            nw_connection_cancel(conn);
            @synchronized (stateLock) {
                return waitingNote ?: @"timed out";
            }
        }
    }
}

void sp_net_wait(void (^pump)(double), NSString *region) {
    NSString *host = [NSString stringWithFormat:@"%@.version.battle.net", region];
    double t = now();
    // The latest try's problem: @"" until the first ends, nil once one went through. The tries stop then, or
    // once the wait is over (Start Anyway, or no screen to wait on).
    NSObject *lock = [NSObject new];
    __block NSString *problem = @"";
    __block BOOL over = NO;
    BOOL (^isOver)(void) = ^BOOL {
        @synchronized (lock) { return over; }
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (;;) {
            if (isOver()) return;
            NSString *p = internet_problem(host, isOver);
            @synchronized (lock) {
                if (over) return;
                problem = p;
                if (!p) return;
            }
            for (int i = 0; i < 10 && !isOver(); i++) usleep(100000);
        }
    });
    NSString *(^latest)(void) = ^NSString * {
        @synchronized (lock) {
            return problem;
        }
    };
    void (^end)(void) = ^{
        @synchronized (lock) {
            over = YES;
        }
    };
    // The first try, without a screen: online, it's well under a second.
    // Each read of the latest is one read: the tries change it meanwhile.
    NSString *p;
    for (double until = now() + 4; (p = latest()) && !p.length && now() < until;) pump(0.05);
    if (!p) {
        net_say([NSString stringWithFormat:@"%@ answers, after %.2f s", host, now() - t]);
        return;
    }
    net_say([NSString stringWithFormat:@"%@: %@", host, p.length ? p : @"no answer within 4 s"]);
    void (^ui)(double) = sp_launch_uikit();
    UIViewController *root = ui ? sp_scene_root() : nil;
    if (!root) {
        end();
        net_say(@"offline, and no screen to wait on: the game starts anyway");
        return;
    }
    pump = ui;
    __block BOOL anyway = NO;
    UIViewController *screen = sp_net_screen(sp_device_noun(), ^{ anyway = YES; });
    [root presentViewController:screen animated:NO completion:nil];
    net_say(@"waiting for the internet");
    NSString *logged = p;
    while ((p = latest()) && !anyway) {
        // A new reason only, not every second's.
        if (p.length && ![p isEqual:logged]) net_say([NSString stringWithFormat:@"%@: %@", host, logged = p]);
        pump(0.25);
    }
    end();
    net_say(anyway ? [NSString stringWithFormat:@"Start Anyway, after %.1f s offline", now() - t]
                   : [NSString stringWithFormat:@"online again, after %.1f s", now() - t]);
    // As the VPN screen's: gone before the next screen (the loading screen) goes up.
    __block BOOL gone = NO;
    [screen dismissViewControllerAnimated:NO completion:^{ gone = YES; }];
    for (double until = now() + 5; !gone && now() < until;) pump(0.05);
    if (!gone) net_say(@"the internet screen didn't go away");
    [root.view becomeFirstResponder];
}

// Continuous process-wide network path monitor: tracks whether the active route uses cellular or a
// metered hotspot (nw_interface_type_cellular or non-wired nw_path_is_expensive) vs regular Wi-Fi/wired,
// and pushes every transition live into libspSystem's sp_net_set_path_state() so bulk download rLEDBAT
// switches on/off mid-session and steady Wi-Fi uses zero polling wakeups.
static _Atomic int sp_path_cellular = -1;  // -1 unknown, 0 Wi-Fi/wired, 1 cellular/hotspot
static _Atomic uint32_t sp_path_gen;
static dispatch_semaphore_t sp_path_ready_sem;
static nw_path_monitor_t sp_path_monitor;

void sp_net_monitor_start(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sp_path_ready_sem = dispatch_semaphore_create(0);
        void (*push_state)(int, uint32_t) = (void (*)(int, uint32_t))dlsym(RTLD_DEFAULT, "sp_net_set_path_state");
        dispatch_queue_t q = dispatch_queue_create("sp.net.path",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        sp_path_monitor = nw_path_monitor_create();
        nw_path_monitor_set_queue(sp_path_monitor, q);
        __block BOOL signalled = NO;
        __block int lastLogged = -2;
        nw_path_monitor_set_update_handler(sp_path_monitor, ^(nw_path_t path) {
            nw_path_status_t st = nw_path_get_status(path);
            int prev = atomic_load_explicit(&sp_path_cellular, memory_order_acquire);
            int next = prev;
            if (st == nw_path_status_satisfied) {
                bool wired = nw_path_uses_interface_type(path, nw_interface_type_wired);
                bool cell = nw_path_uses_interface_type(path, nw_interface_type_cellular) ||
                            (nw_path_is_expensive(path) && !wired);
                next = cell ? 1 : 0;
            }
            // Keep previous cellular classification during brief unsatisfied fades so a 1-bar dip
            // never un-throttles bulk traffic, while still incrementing path_gen to wake handoff checks.
            atomic_store_explicit(&sp_path_cellular, next, memory_order_release);
            uint32_t gen = atomic_fetch_add_explicit(&sp_path_gen, 1, memory_order_acq_rel) + 1;
            if (push_state) push_state(next, gen);
            int logState = (st == nw_path_status_satisfied) ? next : -1;
            if (logState != lastLogged) {
                lastLogged = logState;
                net_say(logState == 1 ? @"path: cellular/metered (auto bulk QoS on)"
                      : logState == 0 ? @"path: wifi/wired (auto bulk QoS off)"
                                      : @"path: unsatisfied");
            }
            if (!signalled) {
                signalled = YES;
                dispatch_semaphore_signal(sp_path_ready_sem);
            }
        });
        nw_path_monitor_start(sp_path_monitor);
    });
}

BOOL sp_net_is_cellular_now(void) {
    sp_net_monitor_start();
    if (atomic_load_explicit(&sp_path_cellular, memory_order_acquire) < 0 && sp_path_ready_sem) {
        // Initial nw_path_monitor snapshot arrives in <2 ms; bound wait so UI never stalls.
        dispatch_semaphore_wait(sp_path_ready_sem, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC));
        dispatch_semaphore_signal(sp_path_ready_sem);
    }
    return atomic_load_explicit(&sp_path_cellular, memory_order_acquire) == 1;
}

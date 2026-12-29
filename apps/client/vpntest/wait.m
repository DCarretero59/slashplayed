// The launcher's whole wait for the loopback VPN (sp_vpn_wait: spvpn.m and spconnect.m themselves) on the Mac,
// against a made-up device: its network, VPNs, interfaces, defaults, and UIKit are this file's, so nothing here
// reads or changes the Mac's. 10.7.0.1 is ports of our own on 127.0.0.1. Built for Mac Catalyst, for UIKit's headers:
//   clang -target arm64-apple-ios26.0-macabi -isysroot "$SDK" -iframework "$SDK/System/iOSSupport/System/Library/Frameworks"
//     -fobjc-arc -O1 -framework UIKit -framework Foundation -framework CFNetwork -framework NetworkExtension
//     apps/client/vpntest/wait.m -o wait   (SDK: the macOS one)
//   ./wait <key=value>...     # logs the wait, then "END <how> <seconds> <starts> <others turned off> <used>"
// The keys are in `num` and `word`'s calls below; VPNWaitTests.swift has the states it's run in.
#import <CFNetwork/CFNetwork.h>
#import <NetworkExtension/NetworkExtension.h>
#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <sys/socket.h>

static NSMutableDictionary<NSString *, NSString *> *keys;
static double num(NSString *k, double otherwise) { return keys[k] ? keys[k].doubleValue : otherwise; }
static NSString *word(NSString *k, NSString *otherwise) { return keys[k] ?: otherwise; }
static double began;
static double at(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9 - began; }
static void in(double seconds, void (^f)(void)) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, seconds * NSEC_PER_SEC), dispatch_get_main_queue(), f); }

// ---- the device's VPNs

// Slashplayed's own: set up or not, the enabled one or not, its status, and whether it answers once it's connected.
static BOOL ownSet, ownEnabled, ownDead;
static NEVPNStatus own;
static int starts, turnedOff;
// Another VPN: "vpn", or "loop", one that answers for 10.7.0.1 too. Connecting from 2 s before it's up (other_at).
static BOOL otherGone;
static BOOL other(double ahead) {
    return !otherGone && ![word(@"other", @"none") isEqual:@"none"] && at() + ahead >= num(@"other_at", 0);
}
static void turn_other_off(void) {
    if (other(2)) turnedOff++, otherGone = YES;
}

static struct sockaddr_in answers, silent;
static BOOL use_socketpair_silent, silent_woken;
static int silent_peers[128], n_silent_peers;
static pthread_mutex_t silent_lock = PTHREAD_MUTEX_INITIALIZER;

static int fake_connect(int fd, const struct sockaddr *a, socklen_t size) {
    BOOL loop = (own == NEVPNStatusConnected && !ownDead) || (other(0) && [word(@"other", @"") isEqual:@"loop"]);
    if (!loop && num(@"unreachable", 0)) {
        errno = ENETUNREACH;
        return -1;
    }
    struct sockaddr_in to = loop ? answers : silent;
    if (loop && num(@"refuse", 0)) to.sin_port = htons(1);  // which nothing listens on
    return connect(fd, (struct sockaddr *)&to, sizeof to);
}

static int wait_begin_override(const struct sockaddr *a, socklen_t size, int *err) {
    BOOL loop = (own == NEVPNStatusConnected && !ownDead) || (other(0) && [word(@"other", @"") isEqual:@"loop"]);
    if (loop || num(@"unreachable", 0)) {
        int fd = socket(a->sa_family, SOCK_STREAM, 0);
        if (fd < 0) { *err = errno; return -1; }
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
        *err = fake_connect(fd, a, size) == 0 ? 0 : errno;
        if (*err == EINPROGRESS) return fd;
        close(fd);
        return -1;
    }
    pthread_mutex_lock(&silent_lock);
    if (silent_woken) {
        pthread_mutex_unlock(&silent_lock);
        *err = 0;
        return -1;
    }
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        int e = errno;
        pthread_mutex_unlock(&silent_lock);
        *err = e;
        return -1;
    }
    fcntl(sv[0], F_SETFL, O_NONBLOCK);
    fcntl(sv[1], F_SETFL, O_NONBLOCK);
    char buf[4096] = {0};
    while (write(sv[0], buf, sizeof buf) > 0) {}
    if (n_silent_peers < (int)(sizeof silent_peers / sizeof *silent_peers)) silent_peers[n_silent_peers++] = sv[1];
    pthread_mutex_unlock(&silent_lock);
    *err = EINPROGRESS;
    return sv[0];
}

static int fake_getifaddrs(struct ifaddrs **list) {
    static struct ifaddrs i[4];
    static struct sockaddr_in a[4];
    const char *names[] = {"en0", "utun4", "utun5", "utun6"}, *ips[] = {"192.0.2.1", "10.7.1.1", "192.0.2.9", "192.0.2.10"};
    BOOL otherUp = other(0) && !num(@"hidden", 0);
    BOOL up[] = {YES, own == NEVPNStatusConnected, otherUp, otherUp && num(@"others", 1) >= 2};
    *list = NULL;
    for (int n = 0; n < 4; n++) {
        if (!up[n]) continue;
        a[n] = (struct sockaddr_in){.sin_len = sizeof a[n], .sin_family = AF_INET, .sin_addr.s_addr = inet_addr(ips[n])};
        i[n] = (struct ifaddrs){.ifa_next = *list, .ifa_name = (char *)names[n], .ifa_flags = IFF_UP, .ifa_addr = (struct sockaddr *)&a[n]};
        *list = &i[n];
    }
    return 0;
}
static void fake_freeifaddrs(struct ifaddrs *list) {}
static CFDictionaryRef fake_proxies(void) { return CFBridgingRetain(@{}); }

@interface FakeConnection : NSObject
@property (readonly) NEVPNStatus status;
@end
@implementation FakeConnection
- (NEVPNStatus)status { return ownSet ? own : NEVPNStatusInvalid; }
- (BOOL)startVPNTunnelAndReturnError:(NSError **)e {
    int me = ++starts;
    if (!ownEnabled || at() < num(@"refused_until", 0) || me <= num(@"refused", 0)) {
        *e = [NSError errorWithDomain:NEVPNErrorDomain code:NEVPNErrorConfigurationDisabled userInfo:nil];
        return NO;
    }
    turn_other_off();
    own = NEVPNStatusConnecting;
    ownDead = num(@"stays_dead", 0);
    if (me <= num(@"failing", 0)) {
        in(0.3, ^{ if (me == starts) own = NEVPNStatusDisconnected; });
        return YES;
    }
    in(num(@"start", 0.2), ^{ if (me == starts && own == NEVPNStatusConnecting) own = NEVPNStatusConnected; });
    return YES;
}
- (void)stopVPNTunnel {
    own = NEVPNStatusDisconnecting;
    in(0.1, ^{ if (own == NEVPNStatusDisconnecting) own = NEVPNStatusDisconnected; });
}
@end

@interface FakeManager : NSObject
@property NETunnelProviderProtocol *protocolConfiguration;
@property NSString *localizedDescription;
@property (getter=isEnabled) BOOL enabled;
@property (readonly) FakeConnection *connection;
@end
@implementation FakeManager
- (instancetype)init {
    if ((self = [super init])) _connection = [FakeConnection new];
    return self;
}
+ (void)loadAllFromPreferencesWithCompletionHandler:(void (^)(NSArray<FakeManager *> *, NSError *))then {
    in(num(@"load", 0.03), ^{
        FakeManager *m = [FakeManager new];
        m.enabled = ownEnabled;
        m.protocolConfiguration = [NETunnelProviderProtocol new];
        m.protocolConfiguration.providerBundleIdentifier = [NSBundle.mainBundle.bundleIdentifier stringByAppendingString:@".tunnel"];
        then(ownSet ? @[m] : @[], nil);
    });
}
- (void)saveToPreferencesWithCompletionHandler:(void (^)(NSError *))then {
    in(ownSet ? 0.03 : 0.5, ^{  // iOS asks the person the first time
        if (!ownSet && num(@"dont_allow", 0)) return then([NSError errorWithDomain:NEVPNErrorDomain code:NEVPNErrorConfigurationReadWriteFailed userInfo:nil]);
        if (!ownSet) own = NEVPNStatusDisconnected;
        if (!ownEnabled) turn_other_off();
        ownSet = ownEnabled = YES;
        then(nil);
    });
}
- (void)loadFromPreferencesWithCompletionHandler:(void (^)(NSError *))then { in(0.01, ^{ then(nil); }); }
@end

// ---- the app

static void line(NSString *s) { printf("%.2f %s\n", at(), s.UTF8String); }

@interface FakeDefaults : NSObject
@property (class, readonly) FakeDefaults *standardUserDefaults;
@end
@implementation FakeDefaults
+ (FakeDefaults *)standardUserDefaults { return [self new]; }
- (BOOL)boolForKey:(NSString *)k { return num(k, 0) != 0; }
- (void)setBool:(BOOL)on forKey:(NSString *)k { keys[k] = on ? @"1" : @"0"; }
- (void)removeObjectForKey:(NSString *)k { [keys removeObjectForKey:k]; }
@end

static void (^screenUseOwn)(void), (^screenKeepMine)(void);

@interface FakeController : NSObject
@property UIView *view;
@end
@implementation FakeController
- (void)presentViewController:(FakeController *)v animated:(BOOL)animated completion:(void (^)(void))then {
    line(@"SCREEN");
    NSString *tap = word(@"tap", @"");
    if (tap.length) {
        in(num(@"tap_at", 0.5), ^{
            if ([tap isEqual:@"own"] && screenUseOwn) screenUseOwn();
            else if ([tap isEqual:@"mine"] && screenKeepMine) screenKeepMine();
        });
    }
}
- (void)dismissViewControllerAnimated:(BOOL)animated completion:(void (^)(void))then { then(); }
@end
@interface FakeWindow : NSObject
@property FakeController *rootViewController;
@end
@implementation FakeWindow
@end
@interface FakeScene : NSObject
@property FakeWindow *keyWindow;
@property NSArray<FakeWindow *> *windows;
@end
@implementation FakeScene
@end
@interface FakeApplication : NSObject
@property (class, readonly) FakeApplication *sharedApplication;
@property (readonly) NSSet *connectedScenes;
@property (readonly) UIApplicationState applicationState;
@end
@implementation FakeApplication
+ (FakeApplication *)sharedApplication { return [self new]; }
- (UIApplicationState)applicationState { return UIApplicationStateActive; }
- (NSSet *)connectedScenes {
    static FakeScene *scene;
    if (!scene) {
        scene = [FakeScene new];
        scene.keyWindow = [FakeWindow new];
        scene.keyWindow.rootViewController = [FakeController new];
    }
    return [NSSet setWithObject:scene];
}
- (BOOL)canOpenURL:(NSURL *)url { return num(@"localdevvpn", 0) != 0; }
- (void)openURL:(NSURL *)url options:(NSDictionary *)options completionHandler:(void (^)(BOOL))then {
    line(@"OPEN LocalDevVPN");
    then(YES);
}
@end

#define connect fake_connect
#define getifaddrs fake_getifaddrs
#define freeifaddrs fake_freeifaddrs
#define CFNetworkCopySystemProxySettings fake_proxies
#define NETunnelProviderManager FakeManager
#define NSUserDefaults FakeDefaults
#define UIViewController FakeController
#define UIWindow FakeWindow
#define UIScene FakeScene
#define UIWindowScene FakeScene
#define UIApplication FakeApplication
#define now sp_connect_now
#include "../spconnect.m"
#undef now
#include "../spvpn.m"
#undef connect

int sp_traced(void) { return 0; }  // Test the normal launch path without a debugger.
void sp_launch_say(NSString *s) { line(s); }
static void pump_loop(double seconds) { CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, true); }
void (^sp_launch_uikit(void))(double) {
    static BOOL up;
    if (!up) usleep(num(@"uikit", 0) * 1e6);
    up = YES;
    return ^(double seconds) { pump_loop(seconds); };
}
NSArray<NSString *> *sp_bonjour_loopbacks(const char *type, double seconds, void (^pump)(double)) { return @[]; }
void sp_wg_ensure(void) {}
BOOL sp_wg_seen(void) { return NO; }
BOOL sp_wg_configured(void) { return NO; }
void sp_vpn_wireguard(UIViewController *screen, BOOL on) {}
UIViewController *sp_vpn_screen(NSString *noun, BOOL localDevVPN, BOOL hasTunnel, void (^turnOn)(void), void (^useOwn)(void),
                                void (^keepMine)(void)) {
    screenUseOwn = useOwn;
    screenKeepMine = keepMine;
    return [UIViewController new];
}
void sp_vpn_mode(UIViewController *screen, NSInteger mode) { line([NSString stringWithFormat:@"SHOW mode %ld", (long)mode]); }
void sp_vpn_refused(UIViewController *screen, BOOL refused) { line([NSString stringWithFormat:@"SHOW refused %d", refused]); }
void sp_screen_status(UIViewController *screen, NSString *text) { line([@"SHOW " stringByAppendingString:text]); }
UIViewController *sp_net_screen(NSString *noun, void (^startAnyway)(void)) { return nil; }
NSString *sp_device_noun(void) { return @"iPhone"; }

static int listener(struct sockaddr_in *a, int queue) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    socklen_t size = sizeof *a;
    *a = (struct sockaddr_in){.sin_len = size, .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (bind(fd, (struct sockaddr *)a, size) || listen(fd, queue) || getsockname(fd, (struct sockaddr *)a, &size)) abort();
    return fd;
}

static void end(NSString *how) {
    printf("END %s %.2f %d %d %d\n", how.UTF8String, at(), starts, turnedOff, num(used_key, 0) != 0);
    fflush(stdout);
    _exit(0);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        keys = [NSMutableDictionary dictionary];
        for (int i = 1; i < argc; i++) {
            NSArray<NSString *> *kv = [@(argv[i]) componentsSeparatedByString:@"="];
            keys[kv[0]] = kv[1];
        }
        // The app suspended, as when the person leaves it: `suspend` seconds in, for `suspended`. A second process does
        // it, made before there's any thread here.
        if (num(@"suspend", 0) && !fork()) {
            usleep(num(@"suspend", 0) * 1e6);
            kill(getppid(), SIGSTOP);
            usleep(num(@"suspended", 4) * 1e6);
            kill(getppid(), SIGCONT);
            _exit(0);
        }
        // Listening with its queue full, a port drops every SYN, as the network does while the VPN is off.
        // Probe whether loopback actually drops SYNs on this Mac; if not (some virtualized kernels), fall
        // back to a full-send-buffer socketpair that blocks poll(POLLOUT) until timeout or `wakes`.
        listener(&answers, 64);
        int off = listener(&silent, 1);
        for (int i = 0; i < 8; i++) {
            int c = socket(AF_INET, SOCK_STREAM, 0);
            fcntl(c, F_SETFL, O_NONBLOCK);
            connect(c, (struct sockaddr *)&silent, sizeof silent);
        }
        usleep(20000);
        const char *force_sp = getenv("SP_TEST_FORCE_SOCKETPAIR_SILENT");
        if (force_sp && !strcmp(force_sp, "1")) {
            use_socketpair_silent = YES;
        } else {
            int probe = socket(AF_INET, SOCK_STREAM, 0);
            fcntl(probe, F_SETFL, O_NONBLOCK);
            int rc = connect(probe, (struct sockaddr *)&silent, sizeof silent);
            struct pollfd pfd = {.fd = probe, .events = POLLOUT};
            if (!(rc < 0 && errno == EINPROGRESS && poll(&pfd, 1, 60) == 0)) use_socketpair_silent = YES;
            close(probe);
        }
        if (use_socketpair_silent) sp_connect_begin_override = wait_begin_override;
        // The first connect answered late (its SYN is sent again every second), through the other VPN.
        if (num(@"wakes", 0))
            dispatch_async(dispatch_get_global_queue(0, 0), ^{
                usleep(num(@"wakes", 0) * 1e6);
                if (use_socketpair_silent) {
                    pthread_mutex_lock(&silent_lock);
                    silent_woken = YES;
                    char buf[65536];
                    for (int i = 0; i < n_silent_peers; i++) while (read(silent_peers[i], buf, sizeof buf) > 0) {}
                    pthread_mutex_unlock(&silent_lock);
                    return;
                }
                for (;;) close(accept(off, NULL, NULL));
            });
        NSDictionary *states = @{@"off": @(NEVPNStatusDisconnected), @"on": @(NEVPNStatusConnected), @"dead": @(NEVPNStatusConnected),
                                 @"connecting": @(NEVPNStatusConnecting), @"disconnecting": @(NEVPNStatusDisconnecting)};
        NSString *state = word(@"own", @"off");
        ownSet = ![state isEqual:@"none"];
        ownEnabled = ownSet && num(@"enabled", 1);
        ownDead = [state isEqual:@"dead"];
        own = [states[state] integerValue];
        // has_tunnel looks for the extension in the app; this tool has none.
        NSString *appex = [NSBundle.mainBundle.builtInPlugInsURL.path stringByAppendingPathComponent:@"SPTunnel.appex"];
        if (![NSFileManager.defaultManager fileExistsAtPath:appex]) abort();
        if (num(@"free", 0)) setenv("SP_VPN_NO_TUNNEL", "1", 1);
        began = clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9;
        if (own == NEVPNStatusConnecting) in(0.8, ^{ if (!starts) own = NEVPNStatusConnected; });
        // Turned off in Settings, or another VPN's configuration enabled over it.
        if (num(@"disabled_at", 0)) in(num(@"disabled_at", 0), ^{ ownEnabled = NO; });
        if (num(@"other_off_at", 0)) in(num(@"other_off_at", 0), ^{ otherGone = YES; });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, num(@"max", 28) * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{ end(@"waiting"); });
        void (^pump)(double) = ^(double seconds) { pump_loop(seconds); };
        NSString *problem = sp_vpn_wait(&pump, @"iPhone");
        end(problem ? @"problem" : own == NEVPNStatusConnected ? @"own" : @"other");
    }
}

// TCP connects to one address, for the launcher's waits on the loopback VPN and the internet (spvpn.m).
// Foundation only, so the companion's tests build it for the Mac and run it against ports of their own that
// answer, refuse, drop everything, or start answering late (apps/companion/Tests/VPNConnectTests.swift).
#import <Foundation/Foundation.h>
#include <netinet/in.h>

NS_ASSUME_NONNULL_BEGIN

// How long one connect is given.
extern const double SPConnectSeconds;

// 0 when a TCP connect to `a` goes through within SPConnectSeconds, else the errno (ETIMEDOUT past that).
int sp_connect(const struct sockaddr *a, socklen_t size);

typedef NS_ENUM(NSInteger, SPMeanwhile) {
    SPMeanwhileNothing,  // nothing under way (any more): the connect has its SPConnectSeconds
    SPMeanwhileStarted,  // something under way that may make a connect go through: no limit until it's done
    SPMeanwhileDone,     // it's done: a new connect says more than this one
};

// One connect as sp_connect's, on this thread, with `meanwhile` called every 20 ms, `pump` waiting between, once
// it's gone `alone` seconds with no answer, and never past SPConnectSeconds unless something's under way. 0
// whenever it goes through, whatever's under way. Its errno when it fails, once nothing's under way. ETIMEDOUT at
// SPMeanwhileDone.
int sp_connect_meanwhile(struct sockaddr_in a, double alone, void (^pump)(double), SPMeanwhile (^meanwhile)(void));

// What's known of the device's VPNs, for sp_vpn_may_start, sp_vpn_may_replace, and sp_vpn_may_ask.
typedef struct {
    BOOL off;       // Slashplayed's own is set up, and disconnected
    BOOL chosen;    // it's the one chosen in Settings > VPN (its configuration is enabled)
    BOOL used;      // the last connect that went through, went through it
    BOOL others;    // another VPN is on
    BOOL mine;      // the person chose their own (Keep Mine, Use Another VPN)
    BOOL declined;  // they didn't allow Slashplayed's
    BOOL always;    // the person chose to always switch to Slashplayed's over another VPN
} SPVPNs;

// Whether Slashplayed's own VPN may be started before the first connect has failed.
BOOL sp_vpn_may_start(SPVPNs v);

// Whether Slashplayed's own VPN may replace another VPN before the first connect has failed: another VPN is on,
// Slashplayed's own is set up and disconnected, and the person chose to always switch to it (and hasn't said no).
BOOL sp_vpn_may_replace(SPVPNs v);

// Whether to ask the person to switch to Slashplayed's own VPN before the first connect has failed: another VPN
// is on, Slashplayed's own is set up and disconnected, it was used last, and the person hasn't said no (or
// chosen to always switch).
BOOL sp_vpn_may_ask(SPVPNs v);

typedef NS_ENUM(NSInteger, SPHeard) {
    SPHeardGoOn,       // keep trying
    SPHeardStartOver,  // the address changed: drop the tries under way and start with a new one now
    SPHeardStop,       // done waiting
};

// Connects to `target` (asked before each try) again and again, off the main thread, until one goes through
// (0), or `heard` stops it or `seconds` pass (the errno heard last, ETIMEDOUT if none was). `heard` gets the
// errno of each try that failed. Every socket is closed when it returns.
int sp_connect_tries(double seconds, struct sockaddr_in (^target)(void), SPHeard (^heard)(int err));

// Its rate: the seconds from one try's start to the next, `age` seconds in. INFINITY: one try at a time, a
// second after the last one ended.
double sp_connect_step(double age);

NS_ASSUME_NONNULL_END

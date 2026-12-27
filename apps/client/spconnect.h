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

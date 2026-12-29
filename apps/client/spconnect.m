// The waits' TCP connects (spconnect.h).
//
// With the loopback VPN off, a connect to 10.7.0.1 gets no answer at all, and one begun then may never get one
// even once the VPN is on, so what notices the VPN is the next connect after it. One at a time, each given 3 s
// with 1 s between, noticed it up to 4 s late. So the tries overlap: a new one every 0.25 s, each still given
// its 3 s, and whichever goes through first ends the wait.
//
// The wait can last as long as a screen is left open, and each try costs a wakeup and a few packets. So that
// rate is for its first 30 s, then one a second, and from 2 minutes on it's one at a time again, a second after
// the last one ended. On iOS the person usually leaves for the VPN's app, which suspends this one: back from
// that, the wait starts over at the quick rate.
#import "spconnect.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

const double SPConnectSeconds = 3;

// The rates above. The steps divide SPConnectSeconds, so a try runs out just as a new one starts: one wakeup.
double sp_connect_step(double age) { return age < 30 ? 0.25 : age < 120 ? 1 : INFINITY; }

enum { MAX_TRIES = 13 };  // SPConnectSeconds at the quickest step, and one to spare

// Not CFAbsoluteTimeGetCurrent, which the clock being set moves; and it runs on while the app is suspended.
static double now(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9; }

// Starts a connect: its socket and EINPROGRESS, or no socket (-1) and 0 (it went through) or the errno.
static int begin(const struct sockaddr *a, socklen_t size, int *err) {
    int fd = socket(a->sa_family, SOCK_STREAM, 0);
    if (fd < 0) {
        *err = errno;
        return -1;
    }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    *err = connect(fd, a, size) == 0 ? 0 : errno;
    if (*err == EINPROGRESS) return fd;
    close(fd);
    return -1;
}

// What became of a connect poll says is over. SO_ERROR alone can be 0 for a socket that isn't connected (iOS
// may take a suspended app's sockets away), so it counts only with a peer.
static int outcome(int fd) {
    int err = 0;
    socklen_t len = sizeof err;
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) != 0) return errno;
    struct sockaddr_storage peer;
    len = sizeof peer;
    return err ? err : getpeername(fd, (struct sockaddr *)&peer, &len) == 0 ? 0 : errno;
}

int sp_connect(const struct sockaddr *a, socklen_t size) {
    int err, fd = begin(a, size, &err);
    if (fd < 0) return err;
    struct pollfd p = {.fd = fd, .events = POLLOUT};
    err = poll(&p, 1, (int)(SPConnectSeconds * 1000)) == 1 ? outcome(fd) : ETIMEDOUT;
    close(fd);
    return err;
}

int sp_connect_meanwhile(struct sockaddr_in a, double alone, void (^pump)(double), SPMeanwhile (^meanwhile)(void)) {
    const double end = now() + SPConnectSeconds;
    int err, fd = begin((struct sockaddr *)&a, sizeof a, &err);
    if (fd < 0) return err;
    struct pollfd p = {.fd = fd, .events = POLLOUT};
    SPMeanwhile m = SPMeanwhileNothing;
    err = ETIMEDOUT;
    for (int ms = (int)(alone * 1000);; ms = 0) {
        // Looked at right before each `meanwhile`, so nothing's started once the connect has an answer, or once its
        // time is up (the app suspended meanwhile, say).
        if (p.fd >= 0 && poll(&p, 1, ms) == 1) {
            err = outcome(fd);
            p.fd = -1;
        }
        if (!err || (m == SPMeanwhileNothing && (p.fd < 0 || now() >= end))) break;
        m = meanwhile();
        if (m == SPMeanwhileDone) {
            err = ETIMEDOUT;
            break;
        }
        pump(0.02);
    }
    close(fd);
    return err;
}

// Never over someone else's VPN: iOS runs one at a time. Another that's on shows as an interface (`others`), but
// one still connecting (by itself, On Demand) doesn't yet, and some kind may never. Two things cover those.
// `chosen`: enabling an app's VPN configuration disables the other apps' (NEVPNManager.h), so with another's in use
// Slashplayed's isn't. And `used`, which takes nobody's word: whoever plays through another VPN has the last
// connect go through that one. Not set up yet isn't `off` either: iOS asks the person then, which waits until the
// connect has failed.
BOOL sp_vpn_may_start(SPVPNs v) { return v.off && v.chosen && v.used && !v.others && !v.mine && !v.declined; }

// Another VPN is on, and the person explicitly chose to always switch to Slashplayed's VPN at every start:
// enable and start Slashplayed's right away without waiting out the first connect or showing the choice screen.
BOOL sp_vpn_may_replace(SPVPNs v) { return v.off && v.others && v.always && !v.mine && !v.declined; }

// Another VPN is on while Slashplayed's own was used last: unlikely to be a loopback still starting, so the wait
// can ask right away instead of spending 3 + 8 s before showing the choice screen. Connect tries keep going
// behind the screen, so another loopback that answers meanwhile still wins and dismisses it.
BOOL sp_vpn_may_ask(SPVPNs v) { return v.off && v.used && v.others && !v.mine && !v.declined && !v.always; }

int sp_connect_tries(double seconds, struct sockaddr_in (^target)(void), SPHeard (^heard)(int err)) {
    // The tries under way, oldest first, and when each began.
    struct pollfd tries[MAX_TRIES];
    double began[MAX_TRIES];
    __block int n = 0;
    struct pollfd *t = tries;
    double *b = began;
    void (^drop)(int) = ^(int count) {  // the `count` oldest
        for (int i = 0; i < count; i++) close(t[i].fd);
        n -= count;
        memmove(t, t + count, n * sizeof *t);
        memmove(b, b + count, n * sizeof *b);
    };
    const double end = now() + seconds;
    double quick = now(), next = quick;  // when the quick rate began, and when the next try does
    int last = ETIMEDOUT;
    while (now() < end) {
        int err = 0;  // the newest failure this time around
        if (now() >= next && n < MAX_TRIES) {
            struct sockaddr_in a = target();
            int fd = begin((struct sockaddr *)&a, sizeof a, &err);
            if (fd < 0 && !err) {
                drop(n);
                return 0;
            }
            if (fd >= 0) {
                err = 0;
                t[n] = (struct pollfd){.fd = fd, .events = POLLOUT};
                b[n++] = next;
            } else {
                drop(n);  // older than an answer, as below
            }
            next = MAX(next + sp_connect_step(now() - quick), now());
        }
        if (!err) {
            // One at a time: the next begins a second after the last ended.
            if (!n && next == INFINITY) next = now() + 1;
            double due = MIN(next, end);
            if (n) due = MIN(due, b[0] + SPConnectSeconds);
            int r = poll(t, n, (int)ceil(MAX(due - now(), 0) * 1000));
            if (r < 0 && errno != EINTR) usleep(250000);  // never a busy loop
            int over = 0;  // the tries up to the newest that failed
            for (int i = 0; r > 0 && i < n; i++) {
                if (!t[i].revents) continue;
                int e = outcome(t[i].fd);
                if (!e) {
                    drop(n);
                    return 0;
                }
                err = e;
                over = i + 1;
            }
            // Long past when it was due: the app was suspended, and what its tries came to says nothing about now.
            if (now() > due + 1) {
                drop(n);
                quick = next = now();
                continue;
            }
            // Those older than one that got an answer go with it: theirs would say how things were before it.
            if (over) drop(over);
            // 5 ms: the poll can end a hair before the try that's due.
            else while (n && now() > b[0] + SPConnectSeconds - 0.005) {
                drop(1);
                err = ETIMEDOUT;
            }
        }
        if (!err) continue;
        last = err;
        SPHeard what = heard(err);
        if (what == SPHeardStop) break;
        if (what == SPHeardStartOver) {
            drop(n);
            next = now();
        }
    }
    drop(n);
    return last;
}

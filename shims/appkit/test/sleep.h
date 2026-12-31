// A usleep that ends when it was asked to, for the test programs that time frames and samples: hitch.m, threads.m, and
// apps/client/vpntest/wait.m. macOS lets a process's sleeps run over, to wake the machine less often. In one that's held
// at the utility class, as GitHub's hosted Mac holds all its runner starts (held.h), 10 ms took 79 in the median and 15
// took 121, so a toy's quiet frames were hitches and a watcher that samples every 10 ms had 2 samples of a long one. A
// critical timer isn't put off: 10.03 and 15.03 ms in the same process. `taskpolicy -c utility ./hitch burn` shows it here.
//
// #included before the shims, whose own sleeps are then exact too: what they do between them is what's tested.
#pragma once
#include <stdint.h>
#include <sys/event.h>
#include <unistd.h>

static int exact_usleep(useconds_t us) {
    int q = kqueue();
    if (q < 0) return usleep(us);
    struct kevent64_s timer, fired;
    EV_SET64(&timer, 1, EVFILT_TIMER, EV_ADD | EV_ONESHOT, NOTE_NSECONDS | NOTE_CRITICAL, us * 1000ll, 0, 0, 0);
    int r = kevent64(q, &timer, 1, &fired, 1, 0, NULL);
    close(q);
    return r == 1 && !(fired.flags & EV_ERROR) ? 0 : usleep(us);
}
#define usleep exact_usleep

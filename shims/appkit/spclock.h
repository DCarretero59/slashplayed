// The schedule of SP_CLOCK_TRIAL (spclock.m): which policy each stats window has, and when one is left. No calls into
// the system, so the tests run it as it is (shims/appkit/test/clock.m).
//
// Every other window is a baseline (A B A C A D ...), so a policy always has one just before it and one just after to be
// compared with: the phone gets warmer over a session, and iOS holds its clocks down as it does.
#pragma once
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

typedef struct {
    const char *name;
    int pool;       // the priority of the client's five "ThreadPool High" threads, 0: theirs
    bool main_low;  // the main thread on the slow cores until a frame runs late (spmainlow.m)
    bool rest_low;  // and Metal's commit queue (spcommit.m) and the client's other two pools
} spck_policy;

// Few enough that each comes round three times in ten minutes. docs/internals/shims.md says why these, and what the others
// that were tried did. 20 is the kernel's priority for the utility class.
static const spck_policy spck_policies[] = {
    {"baseline", 0, false, false},
    {"pool utility", 20, false, false},
    {"main low, pool utility", 20, true, false},
    {"all but audio low", 20, true, true},
};
enum { SPCK_COUNT = sizeof spck_policies / sizeof *spck_policies - 1, SPCK_FRAMES_S = 30, SPCK_FULL_S = 25 };

typedef struct {
    int now;                       // this window's policy, 0 for the baseline
    int turn;                      // the policy whose turn it is next
    int late[SPCK_COUNT + 1];      // how often it was left for late frames
    bool dropped[SPCK_COUNT + 1];  // left twice, or can't be applied here: not again in this run
} spck_plan;

// 0 for off. 1: on. 2 and up: on, and that policy first, for a session that starts cool to begin with another one.
static int spck_parse(const char *v) {
    char *end = NULL;
    long n = v && *v ? strtol(v, &end, 10) : 0;
    return n < 1 || n > SPCK_COUNT || *end ? 0 : (int)n;
}

// More than 5% of the frames.
static bool spck_too_late(double late, double frames) { return late > 0 && late * 20 > frames; }

// While a policy is on: late frames enough that the whole window would fail, however good the rest of it were.
static bool spck_leave(int late, int fps) { return spck_too_late(late, fps * (double)SPCK_FRAMES_S); }

typedef struct {
    double secs;
    int fps;          // the frame rate cap, or 60 without one, the same all through; 0 for a change of it
    int late, shown;  // the frames shown, and how many of them a refresh or more late
    bool left;        // its policy was left at once, for late frames
    bool slipped;     // or because the main thread's class changed under it
    bool play;        // active from start to end, and not in Low Power Mode, which sets the clocks itself
} spck_window;

// Why a policy can't be compared with this baseline, or NULL when one can follow it.
static const char *spck_unfit(const spck_window *w) {
    if (!w->play) return "not play all through, or Low Power Mode";
    if (!w->fps) return "the frame rate cap changed";
    if (w->secs < SPCK_FULL_S || w->shown < w->fps * SPCK_FULL_S / 2) return "too short, or too few frames shown";
    if (spck_too_late(w->late, w->shown)) return "late frames without a policy";
    return NULL;
}

// Without a cap: whether a frame shown gap seconds after the one before missed a refresh at 60 Hz, where an iPhone's screen
// runs then. A gap of half a second or more is no frame's, as in sp_thermal_classify_shown_gap.
enum { SPCK_NO_FRAME, SPCK_IN_TIME, SPCK_LATE };
static int spck_gap_at_60(double gap) { return gap <= 0 || gap > 0.5 ? SPCK_NO_FRAME : gap > 1.5 / 60 ? SPCK_LATE : SPCK_IN_TIME; }

static void spck_drop(spck_plan *p, int policy) {
    if (policy > 0 && policy <= SPCK_COUNT) p->dropped[policy] = true;
}

// A window has ended. Drops its policy if it had late frames a second time, and returns the next window's. Once can be
// iOS: it takes a 40 fps cap's screen rate away for a few seconds now and then, whatever the policy (spscreenrate.m).
static int spck_next(spck_plan *p, const spck_window *w) {
    if (p->now) {
        if (w->slipped || ((w->left || spck_too_late(w->late, w->shown)) && ++p->late[p->now] > 1)) spck_drop(p, p->now);
        return p->now = 0;
    }
    if (spck_unfit(w)) return 0;  // the turn is kept for a baseline that will do
    if (p->turn < 1 || p->turn > SPCK_COUNT) p->turn = 1;
    for (int i = 0; i < SPCK_COUNT; i++) {
        int t = p->turn;
        p->turn = t % SPCK_COUNT + 1;
        if (!p->dropped[t]) return p->now = t;
    }
    return 0;
}

// The schedule of SP_CLOCK_TRIAL (spclock.m): which policy each stats window has, and when one is left. No calls into
// the system, so the tests run it as it is (shims/appkit/test/clock.m).
//
// Every other window is a baseline (A B A C A D ...), so a policy always has one just before it and one just after to be
// compared with: the phone gets warmer over a session, and iOS holds its clocks down as it does.
#pragma once
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>

enum { SPCK_MAIN_KEEP, SPCK_MAIN_DEFAULT };

typedef struct {
    const char *name;
    int main;  // the main thread's class
    int pool;  // the priority of the client's five "ThreadPool High" threads, 0: theirs
    int tier;  // the app's throughput tier, 0: none
} spck_policy;

// In the order they're tried: the likeliest to lower the clock without a late frame first. docs/internals/shims.md says
// why each is here, and why others aren't. The priorities are the kernel's own for a class: 31 default, 20 utility,
// 4 background.
static const spck_policy spck_policies[] = {
    {"baseline", SPCK_MAIN_KEEP, 0, 0},
    {"main default, pool utility", SPCK_MAIN_DEFAULT, 20, 0},
    {"pool utility", SPCK_MAIN_KEEP, 20, 0},
    {"main default, pool default", SPCK_MAIN_DEFAULT, 31, 0},
    {"main default", SPCK_MAIN_DEFAULT, 0, 0},
    {"pool background", SPCK_MAIN_KEEP, 4, 0},
    {"throughput tier 5", SPCK_MAIN_KEEP, 0, 5},
};
enum { SPCK_COUNT = sizeof spck_policies / sizeof *spck_policies - 1, SPCK_FRAMES_S = 30, SPCK_FULL_S = 25 };

typedef struct {
    int now;                       // this window's policy, 0 for the baseline
    int turn;                      // the policy whose turn it is next
    bool dropped[SPCK_COUNT + 1];  // left once, or can't be applied here: not again in this run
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
    int fps;          // the frame rate cap, the same all through; 0 for none or a change of it
    int late, shown;  // frames shown under it, and how many of them a refresh or more late
    bool left;        // its policy was left at once, for late frames or because it didn't hold
    bool play;        // active from start to end, and not in Low Power Mode, which sets the clocks itself
} spck_window;

// Why a policy can't be compared with this baseline, or NULL when one can follow it.
static const char *spck_unfit(const spck_window *w) {
    if (!w->play) return "not play all through, or Low Power Mode";
    if (!w->fps) return "no frame rate cap, or it changed";
    if (w->secs < SPCK_FULL_S || w->shown < w->fps * SPCK_FULL_S / 2) return "too short, or too few frames shown";
    if (spck_too_late(w->late, w->shown)) return "late frames without a policy";
    return NULL;
}

static void spck_drop(spck_plan *p, int policy) {
    if (policy > 0 && policy <= SPCK_COUNT) p->dropped[policy] = true;
}

// A window has ended. Drops its policy if it made frames late, and returns the next window's.
static int spck_next(spck_plan *p, const spck_window *w) {
    if (p->now) {
        if (w->left || spck_too_late(w->late, w->shown)) spck_drop(p, p->now);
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

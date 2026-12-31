// When the client's worker pool may run on the slow cores (sppool.m, SP_POOL_CORES). No calls into the system, so the
// tests run it as it is (shims/appkit/test/pool.m).
//
// Low only while a frame rate cap holds: two seconds of frames in a row on time, and back at the first sign of trouble.
#pragma once
#include <stdbool.h>
#include <stdint.h>

enum {
    SPPL_GOOD_S = 2,      // this long without a late frame first
    SPPL_LATE_MOST = 3,   // so many late frames ...
    SPPL_LATE_AMONG = 40,  // ... among this many end it
    SPPL_STALL_MS = 250,  // or no frame for this long: a loading screen, a hitch
    SPPL_WAIT_S = 10,     // after late frames, or when it couldn't be lowered, twice as long each time
    SPPL_WAIT_MOST_S = 300,
    SPPL_FORGET_S = 60,   // low this long without trouble: the next wait is a short one again
};

typedef enum { SPPL_KEEP, SPPL_LOWER, SPPL_RAISE } sppl_step;

typedef struct {
    bool low;
    int fps;            // the cap the frames below were counted under
    int good;           // frames on time in a row
    uint64_t recent;    // the last SPPL_LATE_AMONG frames, a bit for each late one
    double last, since;  // the last frame; when it was lowered
    double not_before;  // after either of those
    int wait;
} sppl_state;

static void sppl_start_over(sppl_state *s) { s->good = 0, s->recent = 0; }

static void sppl_back_off(sppl_state *s, double now) {
    s->wait = s->wait ? s->wait * 2 : SPPL_WAIT_S;
    if (s->wait > SPPL_WAIT_MOST_S) s->wait = SPPL_WAIT_MOST_S;
    s->not_before = now + s->wait;
    s->low = false;
    sppl_start_over(s);
}

// It was to be lowered at `now` and couldn't be. Nothing to do if it's been raised again since.
static void sppl_refused(sppl_state *s, double now) { if (s->low) sppl_back_off(s, now); }

// A frame was shown at `now` (seconds) under a cap of fps.
static sppl_step sppl_frame(sppl_state *s, double now, int fps, bool late) {
    if (fps != s->fps) {
        s->fps = fps;
        sppl_start_over(s);
    }
    s->last = now;
    s->good = late ? 0 : s->good + 1;
    s->recent = (s->recent << 1 | late) & ((1ull << SPPL_LATE_AMONG) - 1);
    if (s->low) {
        if (now - s->since >= SPPL_FORGET_S) s->wait = 0;
        if (__builtin_popcountll(s->recent) < SPPL_LATE_MOST) return SPPL_KEEP;
        sppl_back_off(s, now);
        return SPPL_RAISE;
    }
    if (fps <= 0 || s->good < fps * SPPL_GOOD_S || now < s->not_before) return SPPL_KEEP;
    s->low = true, s->since = now, s->recent = 0;
    return SPPL_LOWER;
}

// Now and then while it's low. allowed: there's a cap, the app is in front, and it isn't in Low Power Mode.
static sppl_step sppl_look(sppl_state *s, double now, bool allowed) {
    if (!s->low || (allowed && now - s->last < SPPL_STALL_MS / 1000.)) return SPPL_KEEP;
    s->low = false;
    sppl_start_over(s);
    return SPPL_RAISE;
}

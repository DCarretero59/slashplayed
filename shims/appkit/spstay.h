// The decisions of spstay.m (SP_STAY_CONNECTED), in plain C with the clock handed in, so the companion's tests
// can run a trip to the background in no time (StayConnectedTests).
#ifndef SP_STAY_H
#define SP_STAY_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "../system/spnet_links.h"

#define SPSTAY_LIMIT 300.0        // seconds: the longest the app is kept running while the player is away
#define SPSTAY_GAP 5.0            // this long without a tick, which comes every second: the app wasn't running
#define SPSTAY_SETTLE 5.0         // Metal's memory leaves the footprint only a second or more after the GPU stops
#define SPSTAY_ROOM (128ULL << 20)  // memory left before the background's limit
// iOS ends an app that uses 48 s of CPU in 60 s in the background. A budget for each minute of a trip, small
// enough that two halves of neighbouring minutes stay under that too.
#define SPSTAY_CPU_BUDGET 20.0
#define SPSTAY_CPU_WINDOW 60.0
#define SPSTAY_LINKS 8

// The scene's events, as spuikit.m passes them on.
typedef enum { SPSTAY_LEAVING, SPSTAY_LEFT, SPSTAY_COMING, SPSTAY_BACK } spstay_event;

// Why the app isn't kept running (any more).
typedef enum {
    SPSTAY_GO,  // nothing against it
    SPSTAY_NO_LINK,
    SPSTAY_TIME,
    SPSTAY_INTERRUPTED,
    SPSTAY_OTHER_AUDIO,
    SPSTAY_HEAT,
    SPSTAY_LOW_POWER,
    SPSTAY_WARNING,
    SPSTAY_MEMORY,
    SPSTAY_CPU,
    SPSTAY_NO_AUDIO,
} spstay_why;

static inline const char *spstay_why_text(spstay_why why) {
    switch (why) {
    case SPSTAY_GO: return "nothing";
    case SPSTAY_NO_LINK: return "no server connection";
    case SPSTAY_TIME: return "the 5 minutes are up";
    case SPSTAY_INTERRUPTED: return "a call or another app took the audio";
    case SPSTAY_OTHER_AUDIO: return "another app started playing";
    case SPSTAY_HEAT: return "critical heat";
    case SPSTAY_LOW_POWER: return "Low Power Mode";
    case SPSTAY_WARNING: return "a memory warning";
    case SPSTAY_MEMORY: return "too close to the background's memory limit";
    case SPSTAY_CPU: return "too much CPU time";
    case SPSTAY_NO_AUDIO: return "the silence couldn't be played";
    }
    return "?";
}

typedef struct {
    double now;     // seconds, on a clock that runs on while the app or the device sleeps
    double cpu;     // seconds of CPU time the process has used
    int links;      // the game's connections that are open; under 0: not known
    uint64_t room;  // memory left before the background's limit; UINT64_MAX: not known
    bool interrupted, other_audio, critical, low_power, warned;
} spstay_facts;

// One trip to the background.
typedef struct {
    bool away, awake;      // awake: kept running, until something is against it
    double left, last;     // when it began, and the last tick
    double stopped;        // when keeping it running ended, 0 while it hasn't
    double cpu_from, cpu_mark;  // the CPU budget's window
    double gap, gap_at;    // time the app wasn't running, and how far into the trip that first happened
    double awake_gap;      // the part of it while it should have been
    bool other_audio;      // another app was playing at the last tick
    spstay_why why;
} spstay;

static inline spstay_why spstay_against(const spstay_facts *f) {
    if (f->links <= 0) return SPSTAY_NO_LINK;
    if (f->interrupted) return SPSTAY_INTERRUPTED;
    if (f->critical) return SPSTAY_HEAT;
    if (f->low_power) return SPSTAY_LOW_POWER;
    if (f->warned) return SPSTAY_WARNING;
    return SPSTAY_GO;
}

static inline void spstay_stop(spstay *s, spstay_why why, double now) {
    s->awake = false;
    s->why = why;
    s->stopped = now;
}

// The player left. SPSTAY_GO: keep the app running. Music another app was playing already is no reason not to:
// the silence mixes with it.
static inline spstay_why spstay_leave(spstay *s, const spstay_facts *f) {
    memset(s, 0, sizeof *s);
    s->away = s->awake = true;
    s->left = s->last = s->cpu_from = f->now;
    s->cpu_mark = f->cpu;
    s->other_audio = f->other_audio;
    spstay_why why = spstay_against(f);
    if (why != SPSTAY_GO) spstay_stop(s, why, f->now);
    return why;
}

static inline void spstay_note_gap(spstay *s, double now) {
    double gap = now - s->last;
    if (gap > SPSTAY_GAP) {
        if (s->gap == 0) s->gap_at = s->last - s->left;
        s->gap += gap;
        if (s->awake) s->awake_gap += gap;
    }
    s->last = now;
}

// Every second while away. Other than SPSTAY_GO, once: stop keeping it running, for this reason.
static inline spstay_why spstay_tick(spstay *s, const spstay_facts *f) {
    if (!s->away) return SPSTAY_GO;
    spstay_note_gap(s, f->now);
    bool started = f->other_audio && !s->other_audio;
    s->other_audio = f->other_audio;
    if (!s->awake) return SPSTAY_GO;
    double away = f->now - s->left;
    spstay_why why = spstay_against(f);
    if (why == SPSTAY_GO) {
        if (away >= SPSTAY_LIMIT) why = SPSTAY_TIME;
        else if (started) why = SPSTAY_OTHER_AUDIO;
        else if (away >= SPSTAY_SETTLE && f->room < SPSTAY_ROOM) why = SPSTAY_MEMORY;
        else if (f->cpu - s->cpu_mark >= SPSTAY_CPU_BUDGET) why = SPSTAY_CPU;
    }
    if (f->now - s->cpu_from >= SPSTAY_CPU_WINDOW) {
        s->cpu_from = f->now;
        s->cpu_mark = f->cpu;
    }
    if (why != SPSTAY_GO) spstay_stop(s, why, f->now);
    return why;
}

// The player is back. How long the app was kept running, in seconds.
static inline double spstay_back(spstay *s, double now) {
    if (s->away) spstay_note_gap(s, now);
    double end = s->awake ? now : s->stopped;
    s->away = s->awake = false;
    return end - s->left - s->awake_gap;
}

// ---- the game's connections over a trip, as numbers: the busiest one so far is #1

typedef struct {
    uint32_t id;
    uint64_t in0, out0, in, out;  // bytes: when the trip began, and last seen
    uint32_t unread;              // bytes received that nothing has read
    bool closed, by_game;
    double closed_at;
} spstay_link;

typedef struct {
    int n, fresh;  // fresh: open now, and not there when the trip began
    spstay_link at[SPSTAY_LINKS];
} spstay_links;

static inline void spstay_links_begin(spstay_links *l, const sp_net_link *now, int n) {
    memset(l, 0, sizeof *l);
    for (int i = 0; i < n; i++) {
        if (!now[i].open || now[i].web) continue;
        uint64_t total = now[i].in + now[i].out;
        int at = 0;
        while (at < l->n && l->at[at].in + l->at[at].out >= total) at++;
        if (at >= SPSTAY_LINKS) continue;
        if (l->n < SPSTAY_LINKS) l->n++;
        memmove(&l->at[at + 1], &l->at[at], (size_t)(l->n - 1 - at) * sizeof l->at[0]);
        l->at[at] = (spstay_link){.id = now[i].id, .in0 = now[i].in, .out0 = now[i].out, .in = now[i].in, .out = now[i].out,
                                  .unread = now[i].unread};
    }
}

// The trip's connections as they are now. Returns those that closed since the last call, a bit for each.
static inline unsigned spstay_links_update(spstay_links *l, const sp_net_link *now, int n, double at) {
    unsigned closed = 0;
    l->fresh = 0;
    for (int i = 0; i < n; i++) {
        bool known = false;
        for (int k = 0; k < l->n; k++) known |= l->at[k].id == now[i].id;
        if (now[i].open && !now[i].web && !known) l->fresh++;
    }
    for (int k = 0; k < l->n; k++) {
        spstay_link *link = &l->at[k];
        const sp_net_link *seen = NULL;
        for (int i = 0; i < n; i++)
            if (now[i].id == link->id) seen = &now[i];
        if (link->closed) continue;
        if (seen && seen->in + seen->out) {  // a reset one no longer tells
            link->in = seen->in;
            link->out = seen->out;
        }
        if (seen && seen->open) {
            link->unread = seen->unread;
            continue;
        }
        link->closed = true;
        link->by_game = seen && seen->by_game;
        link->closed_at = at;
        closed |= 1u << k;
    }
    return closed;
}

static inline int spstay_links_open(const spstay_links *l) {
    int open = l->fresh;
    for (int k = 0; k < l->n; k++) open += !l->at[k].closed;
    return open;
}

typedef struct { char s[24]; } spstay_size;
static inline spstay_size spstay_bytes(uint64_t n) {
    spstay_size t;
    if (n < 10000) snprintf(t.s, sizeof t.s, "%llu B", (unsigned long long)n);
    else snprintf(t.s, sizeof t.s, "%llu KB", (unsigned long long)(n >> 10));
    return t;
}

// "#1 open, 2 KB in, 310 B out; #2 closed after 62 s by the server or the network". Counts are the trip's own.
static inline void spstay_links_text(const spstay_links *l, char *out, size_t size) {
    size_t used = 0;
    if (size) *out = 0;
    for (int k = 0; k < l->n && used < size; k++) {
        const spstay_link *a = &l->at[k];
        char how[72] = "open";
        if (a->closed)
            snprintf(how, sizeof how, "closed after %.0f s by %s", a->closed_at, a->by_game ? "the game" : "the server or the network");
        used += (size_t)snprintf(out + used, size - used, "%s#%d %s, %s in, %s out", k ? "; " : "", k + 1, how,
                                 spstay_bytes(a->in - a->in0).s, spstay_bytes(a->out - a->out0).s);
        if (a->unread && !a->closed && used < size)
            used += (size_t)snprintf(out + used, size - used, ", %s unread", spstay_bytes(a->unread).s);
    }
    if (l->fresh && used < size) snprintf(out + used, size - used, "%s%d new", l->n ? "; " : "", l->fresh);
    else if (!l->n && size) snprintf(out, size, "none");
}

// "back after 126 s, kept running for 126 s" and what ended that, or why it never began. And what iOS made of it:
// it should suspend the app after the end, about 30 s after leaving at the earliest, and not before.
static inline void spstay_back_text(const spstay *s, double now, double awake, char *out, size_t size) {
    double away = now - s->left;
    int n;
    if (s->why == SPSTAY_GO) n = snprintf(out, size, "back after %.0f s, kept running for %.0f s", away, awake);
    else if (s->stopped == s->left) n = snprintf(out, size, "back after %.0f s, not kept running (%s)", away, spstay_why_text(s->why));
    else n = snprintf(out, size, "back after %.0f s, kept running for %.0f s until %s", away, awake, spstay_why_text(s->why));
    if (n < 0 || (size_t)n >= size) return;
    if (s->gap > 0)
        snprintf(out + n, size - (size_t)n, "; suspended %.0f s after leaving%s, for %.0f s", s->gap_at,
                 s->awake_gap > 0 ? " DESPITE THE SILENCE" : "", s->gap);
    else if (s->why != SPSTAY_GO && now - s->stopped > 60)
        snprintf(out + n, size - (size_t)n, "; NOT SUSPENDED in the %.0f s since", now - s->stopped);
}

#endif

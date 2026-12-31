// Decisions and log formatting for pausing the game's hang watcher while the game is paused in the
// background (shims/appkit/sphang.m, SP_HANG_PAUSE). Pure C with the clock handed in, so tests can
// exercise every transition without sleeping.
#ifndef SP_HANG_H
#define SP_HANG_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define SPHANG_THREAD_NAME "WatchdogThread"
#define SPHANG_RESUME_FRAMES 30
#define SPHANG_RESUME_MIN_S 1.0
#define SPHANG_RESUME_MAX_S 10.0
#define SPHANG_RETRY_MAX 20
#define SPHANG_RETRY_STEP_S 0.05
#define SPHANG_REPORT_AFTER_S 60.0
#define SPHANG_WHERE_MAX 64

typedef enum {
    SPHANG_MODE_OFF = 0,    // SP_HANG_PAUSE=0: disabled, touches and logs nothing
    SPHANG_MODE_PAUSE = 1,  // default (unset or 1): pause in background, resume after return
    SPHANG_MODE_LOG = 2,    // SP_HANG_PAUSE=log: never suspend/resume, only report
} sphang_mode;

typedef enum {
    SPHANG_IDLE = 0,       // in foreground, not suspended
    SPHANG_PENDING = 1,    // in background, retrying until the thread is in an allowed wait call
    SPHANG_PAUSED = 2,     // in background, thread is suspended (exactly one suspend held)
    SPHANG_SKIPPED = 3,    // in background, left running (log mode, missing, busy, or ended)
    SPHANG_RETURNING = 4,  // back in foreground, still suspended until frames & time (or 10 s cap)
} sphang_phase;

typedef enum {
    SPHANG_WHY_NONE = 0,
    SPHANG_WHY_LOG_MODE,
    SPHANG_WHY_NOT_FOUND,
    SPHANG_WHY_BUSY,
    SPHANG_WHY_GONE,
    SPHANG_WHY_FRAMES,
    SPHANG_WHY_TIMEOUT,
    SPHANG_WHY_TERMINATE,
} sphang_why;

typedef enum {
    SPHANG_ACT_NONE = 0,
    SPHANG_ACT_TRY_SUSPEND,
    SPHANG_ACT_RESUME,
    SPHANG_ACT_LOG_TRIP,
} sphang_action;

typedef enum {
    SPHANG_TRY_PAUSED = 0,
    SPHANG_TRY_NOT_FOUND,
    SPHANG_TRY_BUSY,
    SPHANG_TRY_DEAD,
} sphang_try_result;

typedef struct {
    uint64_t resume_frames;
    double resume_min_s;
    double resume_max_s;
    int retry_max;
    double retry_step_s;
    double report_after_s;
} sphang_cfg;

static inline sphang_cfg sphang_default_cfg(void) {
    return (sphang_cfg){
        .resume_frames = SPHANG_RESUME_FRAMES,
        .resume_min_s = SPHANG_RESUME_MIN_S,
        .resume_max_s = SPHANG_RESUME_MAX_S,
        .retry_max = SPHANG_RETRY_MAX,
        .retry_step_s = SPHANG_RETRY_STEP_S,
        .report_after_s = SPHANG_REPORT_AFTER_S,
    };
}

typedef struct {
    sphang_mode mode;
    sphang_cfg cfg;
    sphang_phase phase;
    sphang_why why;

    bool suspended;          // invariant: true iff exactly one thread_suspend is outstanding
    bool reported_missing;   // "no WatchdogThread" is logged at most once
    bool has_returned;       // true once enter_foreground ran for the current trip

    int tries;
    double left_at;
    double paused_at;
    double returned_at;
    double resumed_at;

    uint64_t frames_at_return;
    uint64_t frames_at_resume;

    // System function name where the thread was paused (e.g. "__semwait_signal") or last seen
    // when refused (e.g. "__psynch_mutexwait" or "the game's code").
    char where[SPHANG_WHERE_MAX];

    // 60 s post-return CPU report for the watcher thread
    bool cpu_watch_active;
    double cpu_watch_since;
    uint64_t cpu_ns_at_return;
} sphang;

static inline sphang_mode sphang_parse_mode(const char *env) {
    if (!env || !*env || !strcmp(env, "1")) return SPHANG_MODE_PAUSE;
    if (!strcmp(env, "0")) return SPHANG_MODE_OFF;
    if (!strcmp(env, "log")) return SPHANG_MODE_LOG;
    return SPHANG_MODE_PAUSE;
}

static inline void sphang_set_where(sphang *h, const char *name) {
    if (!name || !*name) {
        h->where[0] = '\0';
        return;
    }
    snprintf(h->where, sizeof h->where, "%s", name);
}

static inline void sphang_init(sphang *h, sphang_mode mode) {
    memset(h, 0, sizeof *h);
    h->mode = mode;
    h->cfg = sphang_default_cfg();
}

// Called when the GPU gate has closed for the background.
static inline sphang_action sphang_enter_background(sphang *h, double now) {
    if (h->mode == SPHANG_MODE_OFF) return SPHANG_ACT_NONE;
    // A second trip starting before the previous suspend was given back must keep the single
    // outstanding suspend and never call thread_suspend a second time.
    if (h->phase == SPHANG_RETURNING) {
        h->phase = SPHANG_PAUSED;
        h->has_returned = false;
        h->cpu_watch_active = false;
        return SPHANG_ACT_NONE;
    }
    if (h->phase != SPHANG_IDLE) return SPHANG_ACT_NONE;

    h->left_at = now;
    h->paused_at = 0;
    h->returned_at = 0;
    h->resumed_at = 0;
    h->frames_at_return = 0;
    h->frames_at_resume = 0;
    h->has_returned = false;
    h->tries = 0;
    h->why = SPHANG_WHY_NONE;
    h->where[0] = '\0';
    h->cpu_watch_active = false;

    if (h->mode == SPHANG_MODE_LOG) {
        h->phase = SPHANG_SKIPPED;
        h->why = SPHANG_WHY_LOG_MODE;
        return SPHANG_ACT_NONE;
    }
    h->phase = SPHANG_PENDING;
    return SPHANG_ACT_TRY_SUSPEND;
}

// Records the outcome of one suspend attempt while SPHANG_PENDING.
// Returns true if the caller should schedule another attempt after cfg.retry_step_s.
static inline bool sphang_suspend_result(sphang *h, double now, sphang_try_result res) {
    if (h->phase != SPHANG_PENDING) return false;
    h->tries++;
    switch (res) {
    case SPHANG_TRY_PAUSED:
        h->suspended = true;
        h->paused_at = now;
        h->phase = SPHANG_PAUSED;
        return false;
    case SPHANG_TRY_NOT_FOUND:
        h->phase = SPHANG_SKIPPED;
        h->why = SPHANG_WHY_NOT_FOUND;
        return false;
    case SPHANG_TRY_DEAD:
        h->phase = SPHANG_SKIPPED;
        h->why = SPHANG_WHY_GONE;
        return false;
    case SPHANG_TRY_BUSY:
        if (h->tries >= h->cfg.retry_max) {
            h->phase = SPHANG_SKIPPED;
            h->why = SPHANG_WHY_BUSY;
            return false;
        }
        return true;
    }
    return false;
}

// Called when the GPU gate reopens for the foreground.
static inline sphang_action sphang_enter_foreground(sphang *h, double now, uint64_t total_frames,
                                                    bool has_cpu, uint64_t cpu_ns) {
    if (h->mode == SPHANG_MODE_OFF) return SPHANG_ACT_NONE;
    if (h->phase == SPHANG_IDLE || h->phase == SPHANG_RETURNING) return SPHANG_ACT_NONE;

    h->returned_at = now;
    h->frames_at_return = total_frames;
    h->has_returned = true;
    h->cpu_watch_active = has_cpu;
    h->cpu_watch_since = now;
    h->cpu_ns_at_return = cpu_ns;

    if (h->phase == SPHANG_PAUSED) {
        h->phase = SPHANG_RETURNING;
        return SPHANG_ACT_NONE;
    }
    if (h->phase == SPHANG_PENDING) {
        h->phase = SPHANG_IDLE;
        h->why = SPHANG_WHY_BUSY;
        h->resumed_at = now;
        return SPHANG_ACT_LOG_TRIP;
    }
    // SPHANG_SKIPPED
    h->phase = SPHANG_IDLE;
    h->resumed_at = now;
    if (h->why == SPHANG_WHY_LOG_MODE && !has_cpu) {
        if (h->reported_missing) return SPHANG_ACT_NONE;
        h->reported_missing = true;
        h->why = SPHANG_WHY_NOT_FOUND;
        return SPHANG_ACT_LOG_TRIP;
    }
    if (h->why == SPHANG_WHY_NOT_FOUND) return SPHANG_ACT_NONE;
    return SPHANG_ACT_LOG_TRIP;
}

// Checked on presented frames and on a periodic timer while SPHANG_RETURNING.
static inline sphang_action sphang_check_resume(sphang *h, double now, uint64_t total_frames) {
    if (h->phase != SPHANG_RETURNING) return SPHANG_ACT_NONE;
    uint64_t frames = total_frames >= h->frames_at_return ? total_frames - h->frames_at_return : 0;
    double since = now - h->returned_at;
    if (frames >= h->cfg.resume_frames && since >= h->cfg.resume_min_s) {
        h->why = SPHANG_WHY_FRAMES;
        h->frames_at_resume = frames;
        h->resumed_at = now;
        h->phase = SPHANG_IDLE;
        return SPHANG_ACT_RESUME;
    }
    if (since >= h->cfg.resume_max_s) {
        h->why = SPHANG_WHY_TIMEOUT;
        h->frames_at_resume = frames;
        h->resumed_at = now;
        h->phase = SPHANG_IDLE;
        return SPHANG_ACT_RESUME;
    }
    return SPHANG_ACT_NONE;
}

// Called before the client is told to terminate or the app quits.
static inline sphang_action sphang_terminate(sphang *h, double now, uint64_t total_frames) {
    h->cpu_watch_active = false;
    if (!h->suspended) {
        h->phase = SPHANG_IDLE;
        return SPHANG_ACT_NONE;
    }
    h->why = SPHANG_WHY_TERMINATE;
    h->frames_at_resume = (h->has_returned && total_frames >= h->frames_at_return)
                              ? (total_frames - h->frames_at_return) : 0;
    h->resumed_at = now;
    h->phase = SPHANG_IDLE;
    return SPHANG_ACT_RESUME;
}

static inline void sphang_did_resume(sphang *h, bool dead) {
    h->suspended = false;
    if (dead) h->why = SPHANG_WHY_GONE;
}

// True once cfg.report_after_s (60 s) has elapsed since the return while in foreground.
static inline bool sphang_check_cpu_report(sphang *h, double now) {
    if (!h->cpu_watch_active || h->phase != SPHANG_IDLE) return false;
    if (now - h->cpu_watch_since < h->cfg.report_after_s) return false;
    h->cpu_watch_active = false;
    return true;
}

// Formats the single per-trip summary line (with prefix "hang watcher:").
static inline void sphang_trip_text(const sphang *h, char *out, size_t size) {
    if (!size) return;
    double paused = (h->paused_at > 0 && h->resumed_at >= h->paused_at) ? (h->resumed_at - h->paused_at) : 0.0;
    double away = (h->resumed_at >= h->left_at) ? (h->resumed_at - h->left_at) : 0.0;
    char in_buf[SPHANG_WHERE_MAX + 8] = {0};
    if (h->where[0]) snprintf(in_buf, sizeof in_buf, " (in %s)", h->where);
    switch (h->why) {
    case SPHANG_WHY_FRAMES: {
        double wait = (h->has_returned && h->resumed_at >= h->returned_at) ? (h->resumed_at - h->returned_at) : 0.0;
        snprintf(out, size, "hang watcher: paused %.1f s%s, resumed %.1f s after return (%llu frames)",
                 paused, in_buf, wait, (unsigned long long)h->frames_at_resume);
        return;
    }
    case SPHANG_WHY_TIMEOUT:
        snprintf(out, size, "hang watcher: paused %.1f s%s, resumed after %.1f s limit (%llu frames)",
                 paused, in_buf, h->cfg.resume_max_s, (unsigned long long)h->frames_at_resume);
        return;
    case SPHANG_WHY_TERMINATE:
        snprintf(out, size, "hang watcher: paused %.1f s%s, resumed on quit (%llu frames)",
                 paused, in_buf, (unsigned long long)h->frames_at_resume);
        return;
    case SPHANG_WHY_GONE:
        if (h->paused_at > 0)
            snprintf(out, size, "hang watcher: paused %.1f s%s, thread ended before resume", paused, in_buf);
        else
            snprintf(out, size, "hang watcher: left running for %.1f s (thread ended)", away);
        return;
    case SPHANG_WHY_LOG_MODE:
        snprintf(out, size, "hang watcher: left running for %.1f s (SP_HANG_PAUSE=log)", away);
        return;
    case SPHANG_WHY_BUSY:
        if (h->where[0])
            snprintf(out, size, "hang watcher: left running for %.1f s (last seen in %s after %d %s)",
                     away, h->where, h->tries, h->tries == 1 ? "try" : "tries");
        else
            snprintf(out, size, "hang watcher: left running for %.1f s (not waiting after %d %s)",
                     away, h->tries, h->tries == 1 ? "try" : "tries");
        return;
    case SPHANG_WHY_NOT_FOUND:
        snprintf(out, size, "hang watcher: no %s found, leaving alone", SPHANG_THREAD_NAME);
        return;
    case SPHANG_WHY_NONE:
        snprintf(out, size, "hang watcher: left running for %.1f s", away);
        return;
    }
}

// Formats the 60 s post-return CPU report line (with prefix "hang watcher:").
static inline void sphang_cpu_text(double window_s, bool alive, uint64_t cpu_delta_ns, char *out, size_t size) {
    if (!size) return;
    if (!alive)
        snprintf(out, size, "hang watcher: %.0f s after return, thread ended", window_s);
    else
        snprintf(out, size, "hang watcher: %.0f s after return, CPU time %.2f s",
                 window_s, (double)cpu_delta_ns / 1e9);
}

#endif

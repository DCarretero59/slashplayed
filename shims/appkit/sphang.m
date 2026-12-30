// Pauses the game's own hang-watcher thread ("WatchdogThread") while the game is paused in the
// background, and resumes it once the client's main loop is really running again (>= 30 presented
// frames and >= 1 s, capped at 10 s, and always before terminate/quit). #included by spstats.m.
//
// While backgrounded, our layer parks the client's main thread in UIKit and its render threads at
// the GPU gate (spgpu.m) while the process can stay running (up to 300 s with SP_STAY_CONNECTED=awake,
// ~26 s otherwise). Leaving the hang watcher running during that pause makes it mistake our pause
// for a hang and burn a core for minutes after the player returns. Pausing the watcher while the
// gate is closed is the same thing iOS does to every thread when it suspends an app; outside a trip
// the thread is never touched so real hangs in the foreground are still caught unchanged.
//
// On by default; SP_HANG_PAUSE=0 turns it off, SP_HANG_PAUSE=log changes nothing and only reports.
#include <mach/mach.h>
#include <os/lock.h>
#include <stdlib.h>
#include <time.h>

#include "sphang.h"

static os_unfair_lock sp_hang_lock = OS_UNFAIR_LOCK_INIT;
static sphang sp_hang_state;
static BOOL sp_hang_inited;
static thread_act_t sp_hang_port = MACH_PORT_NULL;  // owned send right while suspended
static uint64_t sp_hang_tid;                        // thread_id of the matched watcher thread
static dispatch_queue_t sp_hang_queue;
static dispatch_source_t sp_hang_timer;             // retry / return-cap / 60 s CPU report timer
static _Atomic BOOL sp_hang_want_frames = NO;       // fast-path guard for sp_stats_frame

static double sp_hang_now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e9;
}

static uint64_t sp_hang_total_frames(void) {
    return atomic_load_explicit(&sp_stats_frames, memory_order_relaxed);
}

static void sp_hang_will_terminate(void);

static void sp_hang_atexit(void) {
    sp_hang_will_terminate();
}

// Finds the thread with exact name SPHANG_THREAD_NAME (or matching want_tid if non-zero).
// If out_port is non-NULL and found, transfers +1 Mach send right to *out_port.
static BOOL sp_hang_find_thread(uint64_t want_tid, thread_act_t *out_port, uint64_t *out_tid, uint64_t *out_cpu_ns) {
    thread_act_array_t list = NULL;
    mach_msg_type_number_t n = 0;
    if (task_threads(mach_task_self(), &list, &n) != KERN_SUCCESS) return NO;
    BOOL found = NO;
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        thread_act_t p = list[i];
        BOOL keep = NO;
        if (!found) {
            thread_extended_info_data_t x;
            mach_msg_type_number_t cx = THREAD_EXTENDED_INFO_COUNT;
            if (thread_info(p, THREAD_EXTENDED_INFO, (thread_info_t)&x, &cx) == KERN_SUCCESS) {
                thread_identifier_info_data_t id = {0};
                mach_msg_type_number_t ci = THREAD_IDENTIFIER_INFO_COUNT;
                uint64_t tid = thread_info(p, THREAD_IDENTIFIER_INFO, (thread_info_t)&id, &ci) == KERN_SUCCESS
                                   ? id.thread_id : 0;
                BOOL match = want_tid ? (tid == want_tid) : (strcmp(x.pth_name, SPHANG_THREAD_NAME) == 0);
                if (match) {
                    found = YES;
                    if (out_tid) *out_tid = tid;
                    if (out_cpu_ns) *out_cpu_ns = x.pth_user_time + x.pth_system_time;
                    if (out_port) {
                        *out_port = p;
                        keep = YES;
                    }
                }
            }
        }
        if (!keep) mach_port_deallocate(mach_task_self(), p);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)list, n * sizeof *list);
    return found;
}

static BOOL sp_hang_read_port_cpu(thread_act_t port, uint64_t *out_cpu_ns) {
    thread_extended_info_data_t x;
    mach_msg_type_number_t cx = THREAD_EXTENDED_INFO_COUNT;
    if (thread_info(port, THREAD_EXTENDED_INFO, (thread_info_t)&x, &cx) != KERN_SUCCESS) return NO;
    if (out_cpu_ns) *out_cpu_ns = x.pth_user_time + x.pth_system_time;
    return YES;
}

// Suspends port ONLY if it is WAITING in the kernel before and still at the exact same wait point
// with zero CPU advance after stopping. Between thread_suspend and the check/resume: pure kernel
// calls on stack locals only — never allocate, lock, log, or look up a symbol (as spstack.h explains).
static sphang_try_result sp_hang_try_suspend_port(thread_act_t port) {
    thread_extended_info_data_t x0, x1;
    arm_thread_state64_t s0, s1;
    mach_msg_type_number_t nx = THREAD_EXTENDED_INFO_COUNT, ns = ARM_THREAD_STATE64_COUNT;
    if (thread_info(port, THREAD_EXTENDED_INFO, (thread_info_t)&x0, &nx) != KERN_SUCCESS)
        return SPHANG_TRY_DEAD;
    if (x0.pth_run_state != TH_STATE_WAITING) return SPHANG_TRY_BUSY;
    if (thread_get_state(port, ARM_THREAD_STATE64, (thread_state_t)&s0, &ns) != KERN_SUCCESS)
        return SPHANG_TRY_DEAD;
    uintptr_t pc0 = (uintptr_t)arm_thread_state64_get_pc(s0);
    uintptr_t sp0 = (uintptr_t)arm_thread_state64_get_sp(s0);

    if (thread_suspend(port) != KERN_SUCCESS) return SPHANG_TRY_DEAD;

    nx = THREAD_EXTENDED_INFO_COUNT;
    ns = ARM_THREAD_STATE64_COUNT;
    if (thread_info(port, THREAD_EXTENDED_INFO, (thread_info_t)&x1, &nx) == KERN_SUCCESS &&
        x1.pth_run_state == TH_STATE_WAITING &&
        x1.pth_user_time == x0.pth_user_time &&
        x1.pth_system_time == x0.pth_system_time &&
        thread_get_state(port, ARM_THREAD_STATE64, (thread_state_t)&s1, &ns) == KERN_SUCCESS &&
        (uintptr_t)arm_thread_state64_get_pc(s1) == pc0 &&
        (uintptr_t)arm_thread_state64_get_sp(s1) == sp0) {
        return SPHANG_TRY_PAUSED;
    }
    (void)thread_resume(port);
    return SPHANG_TRY_BUSY;
}

static void sp_hang_timer_tick(void);

// Always runs on sp_hang_queue so timer arming/disarming can never race across threads.
static void sp_hang_sync_timer_on_queue(void) {
    if (!sp_hang_timer) return;
    double delay_s = -1.0, interval_s = 0.0;

    os_unfair_lock_lock(&sp_hang_lock);
    double now = sp_hang_now();
    if (sp_hang_state.phase == SPHANG_PENDING) {
        delay_s = sp_hang_state.cfg.retry_step_s;
    } else if (sp_hang_state.phase == SPHANG_RETURNING) {
        delay_s = 0.1;
        interval_s = 0.1;
    } else if (sp_hang_state.phase == SPHANG_IDLE && sp_hang_state.cpu_watch_active) {
        double rem = sp_hang_state.cfg.report_after_s - (now - sp_hang_state.cpu_watch_since);
        delay_s = rem > 0.01 ? rem : 0.01;
    }
    os_unfair_lock_unlock(&sp_hang_lock);

    if (delay_s < 0) {
        dispatch_source_set_timer(sp_hang_timer, DISPATCH_TIME_FOREVER, 0, 0);
        return;
    }
    uint64_t start_ns = (uint64_t)(delay_s * 1e9);
    uint64_t step_ns = interval_s > 0 ? (uint64_t)(interval_s * 1e9) : DISPATCH_TIME_FOREVER;
    uint64_t leeway = step_ns == DISPATCH_TIME_FOREVER ? (NSEC_PER_SEC / 20) : (step_ns / 5);
    dispatch_source_set_timer(sp_hang_timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)start_ns), step_ns, leeway);
}

static void sp_hang_sync_timer(void) {
    if (sp_hang_queue) dispatch_async(sp_hang_queue, ^{ sp_hang_sync_timer_on_queue(); });
}

static BOOL sp_hang_ensure_init(void) {
    os_unfair_lock_lock(&sp_hang_lock);
    if (!sp_hang_inited) {
        sp_hang_inited = YES;
        sphang_init(&sp_hang_state, sphang_parse_mode(getenv("SP_HANG_PAUSE")));
    }
    sphang_mode mode = sp_hang_state.mode;
    os_unfair_lock_unlock(&sp_hang_lock);
    if (mode == SPHANG_MODE_OFF) return NO;

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        sp_hang_queue = dispatch_queue_create("com.strawdynamics.slashplayed.hang", attr);
        sp_hang_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sp_hang_queue);
        dispatch_source_set_event_handler(sp_hang_timer, ^{ sp_hang_timer_tick(); });
        dispatch_source_set_timer(sp_hang_timer, DISPATCH_TIME_FOREVER, 0, 0);
        dispatch_resume(sp_hang_timer);
        atexit(sp_hang_atexit);
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillTerminateNotification
                                                        object:nil queue:nil
                                                    usingBlock:^(NSNotification *note) {
            (void)note;
            sp_hang_will_terminate();
        }];
    });
    return YES;
}

// Performs one suspend attempt; called on enter_background and on retry ticks.
static void sp_hang_attempt_suspend(void) {
    thread_act_t port = MACH_PORT_NULL;
    uint64_t tid = 0;
    BOOL found = sp_hang_find_thread(0, &port, &tid, NULL);

    char log_buf[192] = {0};

    os_unfair_lock_lock(&sp_hang_lock);
    if (sp_hang_state.phase == SPHANG_PENDING) {
        sphang_try_result res;
        if (!found) {
            // If we already saw the thread on an earlier try, it ended meanwhile rather than never existing.
            res = sp_hang_state.tries > 0 ? SPHANG_TRY_DEAD : SPHANG_TRY_NOT_FOUND;
        } else {
            res = sp_hang_try_suspend_port(port);
        }
        double now = sp_hang_now();
        (void)sphang_suspend_result(&sp_hang_state, now, res);
        if (res == SPHANG_TRY_PAUSED) {
            sp_hang_port = port;
            sp_hang_tid = tid;
            port = MACH_PORT_NULL;  // ownership transferred
        } else if (res == SPHANG_TRY_NOT_FOUND && !sp_hang_state.reported_missing) {
            sp_hang_state.reported_missing = true;
            sphang_trip_text(&sp_hang_state, log_buf, sizeof log_buf);
        }
    }
    os_unfair_lock_unlock(&sp_hang_lock);

    if (port != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), port);
    if (log_buf[0]) sp_stats_say(log_buf);
    sp_hang_sync_timer();
}

// Completes a resume under sp_hang_lock; caller already transitioned state to SPHANG_IDLE.
static void sp_hang_finish_resume_locked(char *log_buf, size_t log_size) {
    thread_act_t port = sp_hang_port;
    sp_hang_port = MACH_PORT_NULL;
    atomic_store_explicit(&sp_hang_want_frames, NO, memory_order_relaxed);
    BOOL dead = YES;
    if (port != MACH_PORT_NULL) {
        kern_return_t kr = thread_resume(port);
        dead = (kr != KERN_SUCCESS);
        mach_port_deallocate(mach_task_self(), port);
    }
    sphang_did_resume(&sp_hang_state, dead);
    sphang_trip_text(&sp_hang_state, log_buf, log_size);
}

static void sp_hang_timer_tick(void) {
    BOOL do_retry = NO;
    BOOL do_cpu_report = NO;
    char log_buf[192] = {0};
    uint64_t tid = 0, base_cpu_ns = 0;
    double report_window = 0;

    os_unfair_lock_lock(&sp_hang_lock);
    double now = sp_hang_now();
    if (sp_hang_state.phase == SPHANG_PENDING) {
        do_retry = YES;
    } else if (sp_hang_state.phase == SPHANG_RETURNING) {
        if (sphang_check_resume(&sp_hang_state, now, sp_hang_total_frames()) == SPHANG_ACT_RESUME) {
            sp_hang_finish_resume_locked(log_buf, sizeof log_buf);
        }
    } else if (sphang_check_cpu_report(&sp_hang_state, now)) {
        do_cpu_report = YES;
        tid = sp_hang_tid;
        base_cpu_ns = sp_hang_state.cpu_ns_at_return;
        report_window = sp_hang_state.cfg.report_after_s;
    }
    os_unfair_lock_unlock(&sp_hang_lock);

    if (do_retry) {
        sp_hang_attempt_suspend();
        return;
    }
    if (log_buf[0]) {
        sp_stats_say(log_buf);
        sp_hang_sync_timer_on_queue();
        return;
    }
    if (do_cpu_report) {
        sp_hang_sync_timer_on_queue();
        uint64_t now_cpu_ns = 0;
        BOOL alive = sp_hang_find_thread(tid, NULL, NULL, &now_cpu_ns);
        uint64_t delta_ns = (alive && now_cpu_ns >= base_cpu_ns) ? (now_cpu_ns - base_cpu_ns) : 0;
        char cpu_buf[128];
        sphang_cpu_text(report_window, alive, delta_ns, cpu_buf, sizeof cpu_buf);
        sp_stats_say(cpu_buf);
    }
}

// Called from spgpu.m right after the GPU gate closes for the background.
static void sp_hang_enter_background(void) {
    if (!sp_hang_ensure_init()) return;
    atomic_store_explicit(&sp_hang_want_frames, NO, memory_order_relaxed);
    os_unfair_lock_lock(&sp_hang_lock);
    sphang_action act = sphang_enter_background(&sp_hang_state, sp_hang_now());
    os_unfair_lock_unlock(&sp_hang_lock);
    sp_hang_sync_timer();
    if (act == SPHANG_ACT_TRY_SUSPEND) sp_hang_attempt_suspend();
}

// Called from spgpu.m right after the GPU gate reopens for the foreground.
static void sp_hang_enter_foreground(void) {
    if (!sp_hang_ensure_init()) return;

    // Sample the watcher's baseline CPU time at return (for the 60 s post-return report).
    uint64_t found_tid = 0, found_cpu_ns = 0;
    BOOL has_cpu = NO;
    os_unfair_lock_lock(&sp_hang_lock);
    thread_act_t held = sp_hang_port;
    BOOL already_held = (held != MACH_PORT_NULL);
    if (already_held) has_cpu = sp_hang_read_port_cpu(held, &found_cpu_ns);
    os_unfair_lock_unlock(&sp_hang_lock);

    if (!already_held) {
        has_cpu = sp_hang_find_thread(0, NULL, &found_tid, &found_cpu_ns);
    }

    char log_buf[192] = {0};
    BOOL watch_returning = NO;

    os_unfair_lock_lock(&sp_hang_lock);
    if (!already_held && has_cpu) sp_hang_tid = found_tid;
    sphang_action act = sphang_enter_foreground(&sp_hang_state, sp_hang_now(), sp_hang_total_frames(),
                                                has_cpu, found_cpu_ns);
    if (act == SPHANG_ACT_LOG_TRIP) {
        sphang_trip_text(&sp_hang_state, log_buf, sizeof log_buf);
    }
    watch_returning = (sp_hang_state.phase == SPHANG_RETURNING);
    os_unfair_lock_unlock(&sp_hang_lock);

    if (log_buf[0]) sp_stats_say(log_buf);
    if (watch_returning) {
        atomic_store_explicit(&sp_hang_want_frames, YES, memory_order_release);
    }
    sp_hang_sync_timer();
}

// Called from sp_stats_frame on every presented client frame. Single predicted-not-taken atomic load
// outside a return window.
static void sp_hang_frame(void) {
    if (!atomic_load_explicit(&sp_hang_want_frames, memory_order_relaxed)) return;

    char log_buf[192] = {0};

    os_unfair_lock_lock(&sp_hang_lock);
    if (sphang_check_resume(&sp_hang_state, sp_hang_now(), sp_hang_total_frames()) == SPHANG_ACT_RESUME) {
        sp_hang_finish_resume_locked(log_buf, sizeof log_buf);
    }
    os_unfair_lock_unlock(&sp_hang_lock);

    if (log_buf[0]) {
        sp_stats_say(log_buf);
        sp_hang_sync_timer();
    }
}

// Called before applicationShouldTerminate:, applicationWillTerminate:, UIApplicationWillTerminateNotification,
// and in atexit so the client can safely join WatchdogThread on quit.
static void sp_hang_will_terminate(void) {
    char log_buf[192] = {0};
    os_unfair_lock_lock(&sp_hang_lock);
    if (sp_hang_inited && sp_hang_state.mode != SPHANG_MODE_OFF) {
        if (sphang_terminate(&sp_hang_state, sp_hang_now(), sp_hang_total_frames()) == SPHANG_ACT_RESUME) {
            sp_hang_finish_resume_locked(log_buf, sizeof log_buf);
        }
    }
    os_unfair_lock_unlock(&sp_hang_lock);
    sp_hang_sync_timer();
    if (log_buf[0]) sp_stats_say(log_buf);
}

static void sp_hang_start(void) {
    (void)sp_hang_ensure_init();
}

// SP_MAIN_QOS=1, an experiment, off by default: the main thread keeps the user-interactive class iOS gave it.
//
// The client sets its main thread's priority with pthread_setschedparam, and the kernel takes a thread that does
// that out of the QoS system for good: pthread_set_qos_class_self_np answers EPERM from then on, and an override
// has nothing to raise. So the class can only be kept by not making the call. This answers the client's call for
// its main thread as libpthread would, remembers what was asked for pthread_getschedparam, and applies nothing.
// Every other thread's calls are made as asked.
//
// Whether iOS then runs the thread on the fast cores more is what the experiment is for: docs/internals/shims.md.
// #included by spguestlaunch.m, and by qostest/main.c on the Mac.
#pragma once
#include <errno.h>
#include <os/lock.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <sched.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static struct {
    pthread_t main;  // NULL: off
    void (*log)(const char *line);
    os_unfair_lock lock;
    bool asked;  // the client has, and policy and param are what for
    int policy;
    struct sched_param param;
    unsigned logged;
} sp_main_qos = {.lock = OS_UNFAIR_LOCK_INIT};

static qos_class_t sp_main_qos_class(void) {
    qos_class_t qos = QOS_CLASS_UNSPECIFIED;
    pthread_get_qos_class_np(sp_main_qos.main, &qos, NULL);
    return qos;
}

static int sp_main_qos_setschedparam(pthread_t t, int policy, const struct sched_param *param) {
    if (!sp_main_qos.main || !pthread_equal(t, sp_main_qos.main)) return pthread_setschedparam(t, policy, param);
    if (sp_main_qos_class() == QOS_CLASS_UNSPECIFIED) {  // it has left the QoS system already: nothing to keep
        os_unfair_lock_lock(&sp_main_qos.lock);
        sp_main_qos.asked = false;  // libpthread has the answers again
        os_unfair_lock_unlock(&sp_main_qos.lock);
        return pthread_setschedparam(t, policy, param);
    }
    if (policy != SCHED_OTHER && policy != SCHED_FIFO && policy != SCHED_RR) return EINVAL;  // as libpthread does
    os_unfair_lock_lock(&sp_main_qos.lock);
    bool changed = !sp_main_qos.asked || sp_main_qos.policy != policy || sp_main_qos.param.sched_priority != param->sched_priority;
    sp_main_qos.asked = true, sp_main_qos.policy = policy, sp_main_qos.param = *param;
    bool log = changed && sp_main_qos.logged < 4;  // a client that keeps changing it doesn't fill the log
    if (log) sp_main_qos.logged++;
    os_unfair_lock_unlock(&sp_main_qos.lock);
    if (log) {
        char line[160];
        snprintf(line, sizeof line, "qos: main thread's %s priority %d not applied, class still 0x%x",
                 policy == SCHED_OTHER ? "timeshare" : "fixed", param->sched_priority, (unsigned)sp_main_qos_class());
        sp_main_qos.log(line);
    }
    return 0;
}

static int sp_main_qos_getschedparam(pthread_t t, int *policy, struct sched_param *param) {
    if (sp_main_qos.main && pthread_equal(t, sp_main_qos.main)) {
        os_unfair_lock_lock(&sp_main_qos.lock);
        bool asked = sp_main_qos.asked;
        if (asked) {
            if (policy) *policy = sp_main_qos.policy;
            if (param) *param = sp_main_qos.param;
        }
        os_unfair_lock_unlock(&sp_main_qos.lock);
        if (asked) return 0;
    }
    return pthread_getschedparam(t, policy, param);
}

// On the main thread, before the client is linked. One line in the log either way, so sessions can be told apart.
static void sp_main_qos_start(void (*log)(const char *line)) {
    const char *v = getenv("SP_MAIN_QOS");
    bool on = v && v[0] && strcmp(v, "0") && pthread_main_np();
    sp_main_qos.log = log;
    sp_main_qos.main = on ? pthread_self() : NULL;
    log(on ? "qos: main thread keeps its class (SP_MAIN_QOS)" : "qos: main thread's class is the client's to change");
}

// What the client's import of `name` (leading underscore included) gets, or NULL for the library's own.
static void *sp_main_qos_symbol(const char *name) {
    if (!sp_main_qos.main) return NULL;
    if (!strcmp(name, "_pthread_setschedparam")) return (void *)sp_main_qos_setschedparam;
    if (!strcmp(name, "_pthread_getschedparam")) return (void *)sp_main_qos_getschedparam;
    return NULL;
}

// A process that's held at a low class, for pool.m and clock.m. GitHub's hosted Mac holds all its runner starts at the
// utility class (as `taskpolicy -c utility` does here), and that can't be left from inside: every thread is at 20 there,
// whatever it asked for, so nothing a shim does to a priority can be seen. A niced process is off by a few. Only in such a
// process, a thread's priority is what it asked for, by libpthread, and the test says so. The rest is checked as anywhere.
//
// #included before the shims, which then read priorities through it too.
#pragma once
#include <mach/mach.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdbool.h>
#include <stdio.h>

static bool held;
static bool held_up(pthread_t t);  // the test's: whether an override has the thread at the user-interactive class

static int held_priority(pthread_t t) {
    qos_class_t q = QOS_CLASS_UNSPECIFIED;
    struct sched_param p;
    int policy;
    if (held_up(t)) return 47;
    pthread_get_qos_class_np(t, &q, NULL);
    switch (q) {
    case QOS_CLASS_USER_INTERACTIVE: return 47;
    case QOS_CLASS_USER_INITIATED: return 37;
    case QOS_CLASS_DEFAULT: return 31;
    case QOS_CLASS_UTILITY: return 20;
    case QOS_CLASS_BACKGROUND: return 4;
    default: return pthread_getschedparam(t, &policy, &p) ? -1 : p.sched_priority;
    }
}

static kern_return_t held_thread_info(thread_act_t port, thread_flavor_t flavor, thread_info_t info, mach_msg_type_number_t *n) {
    kern_return_t r = thread_info(port, flavor, info, n);
    pthread_t t = held && r == KERN_SUCCESS && flavor == THREAD_EXTENDED_INFO ? pthread_from_mach_thread_np(port) : NULL;
    if (t) ((thread_extended_info_data_t *)info)->pth_priority = held_priority(t);
    return r;
}

static void *held_ask(void *got) {
    struct sched_param p;
    int policy;
    pthread_getschedparam(pthread_self(), &policy, &p);
    p.sched_priority = 46;
    pthread_setschedparam(pthread_self(), policy, &p);
    thread_extended_info_data_t x;
    mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    if (!thread_info(pthread_mach_thread_np(pthread_self()), THREAD_EXTENDED_INFO, (thread_info_t)&x, &n)) *(int *)got = x.pth_priority;
    return NULL;
}
// On the main thread, first of all: whether a thread that asks for 46 has it.
static void held_look(FILE *out) {
    int got = 0;
    pthread_t t;
    if (pthread_create(&t, NULL, held_ask, &got) || pthread_join(t, NULL) || got == 46) return;
    held = true;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    fprintf(out, "this process is held, 46 is %d here: priorities are the ones asked for, not the kernel's\n", got);
}
#define thread_info held_thread_info

// spmainqos.h on the Mac, as the client meets it: `main on` with SP_MAIN_QOS=1, `main off` without. The companion's
// MainQoSTests runs both. The priorities are made up.
#include <mach/mach.h>
#include "../spmainqos.h"

#define CHECK(ok, ...) do { if (!(ok)) { printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); puts(""); exit(1); } } while (0)

static char logged[8][200];
static int lines;
static void take(const char *line) { if (lines < 8) snprintf(logged[lines], sizeof logged[0], "%s", line); lines++; }

typedef int (*set_fn)(pthread_t, int, const struct sched_param *);
typedef int (*get_fn)(pthread_t, int *, struct sched_param *);
static set_fn set_param = pthread_setschedparam;
static get_fn get_param = pthread_getschedparam;

static int ask(int policy, int priority) {
    struct sched_param p = {.sched_priority = priority};
    return set_param(pthread_self(), policy, &p);
}
static void answers(int policy, int priority) {
    int got = -1;
    struct sched_param p = {0};
    CHECK(!get_param(pthread_self(), &got, &p), "getschedparam");
    CHECK(got == policy && p.sched_priority == priority, "answers policy %d priority %d, not %d %d", got, p.sched_priority, policy, priority);
}
static int kernel_policy(void) {  // what the kernel has, whatever libpthread or the shim answers
    thread_basic_info_data_t b;
    mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
    CHECK(!thread_info(pthread_mach_thread_np(pthread_self()), THREAD_BASIC_INFO, (thread_info_t)&b, &n), "thread_info");
    return b.policy;
}

static void *worker(void *arg) {
    (void)arg;
    CHECK(qos_class_self() != QOS_CLASS_UNSPECIFIED, "a new thread has a class");
    CHECK(!ask(SCHED_RR, 40), "a worker's call");
    CHECK(qos_class_self() == QOS_CLASS_UNSPECIFIED && kernel_policy() == POLICY_RR, "a worker's call is applied");
    answers(SCHED_RR, 40);
    return NULL;
}

int main(int argc, char **argv) {
    bool on = argc > 1 && !strcmp(argv[1], "on");
    CHECK(!pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0), "the class iOS starts an app's main thread with");
    sp_main_qos_start(take);
    CHECK(lines == 1 && !strstr(logged[0], "SP_MAIN_QOS") == !on, "one line says which: %s", logged[0]);
    void *s = sp_main_qos_symbol("_pthread_setschedparam"), *g = sp_main_qos_symbol("_pthread_getschedparam");
    CHECK(!s == !on && !g == !on, "the client's imports are the library's own unless it's on");
    CHECK(!sp_main_qos_symbol("_pthread_create") && !sp_main_qos_symbol("_pthread_attr_setschedparam"), "nothing else is taken");
    if (s) set_param = (set_fn)s, get_param = (get_fn)g;

    int policy;
    struct sched_param before;
    CHECK(!pthread_getschedparam(pthread_self(), &policy, &before), "before");
    answers(policy, before.sched_priority);  // until the client asks, what libpthread says
    CHECK(ask(99, 40) == EINVAL, "a policy there isn't");
    answers(policy, before.sched_priority);
    CHECK(qos_class_self() == QOS_CLASS_USER_INTERACTIVE, "a refused call changes nothing");

    CHECK(!ask(SCHED_RR, 45), "the client's call");
    answers(SCHED_RR, 45);
    if (on) {
        CHECK(qos_class_self() == QOS_CLASS_USER_INTERACTIVE && kernel_policy() == POLICY_TIMESHARE, "the class is kept");
        CHECK(lines == 2 && strstr(logged[1], "fixed priority 45 not applied, class still 0x21"), "logged: %s", logged[1]);
        CHECK(!ask(SCHED_RR, 45) && lines == 2, "the same again isn't logged");
        for (int i = 0; i < 20; i++) CHECK(!ask(SCHED_OTHER, 20 + i), "again");
        answers(SCHED_OTHER, 39);
        CHECK(lines == 5, "%d lines: a client that keeps changing it doesn't fill the log", lines);
    } else {
        // Why the call has to be kept from the kernel: there's no way back.
        CHECK(qos_class_self() == QOS_CLASS_UNSPECIFIED && kernel_policy() == POLICY_RR, "the class is gone");
        CHECK(pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == EPERM, "and can't be had again");
    }
    pthread_t t;
    CHECK(!pthread_create(&t, NULL, worker, NULL) && !pthread_join(t, NULL), "worker");
    if (on) {  // something else took the class: the client's call is applied again
        struct sched_param p = {.sched_priority = 31};
        CHECK(!pthread_setschedparam(pthread_self(), SCHED_OTHER, &p) && qos_class_self() == QOS_CLASS_UNSPECIFIED, "class taken");
        CHECK(!ask(SCHED_RR, 44) && kernel_policy() == POLICY_RR, "nothing left to keep, so it's applied");
        answers(SCHED_RR, 44);
    }
    puts("ok");
    return 0;
}

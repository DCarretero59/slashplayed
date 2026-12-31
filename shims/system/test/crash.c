// What libspSystem writes when the client's own exception handler looks at the threads after a crash (../spsystem.c,
// sp_task_threads), on the Mac, with this program as the client. Built against shims/system/build.sh macos's output:
//   shims/system/build.sh macos <dir> @executable_path/
//   clang -arch arm64 -O1 shims/system/test/crash.c <dir>/libspSystem.dylib <dir>/libspdl.dylib -o <dir>/crash
//   <dir>/crash    # exits 1 with a line on stdout on a failure
#include <mach-o/ldsyms.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static FILE *out;
#define CHECK(ok, ...) do { int good = !!(ok); fprintf(out, __VA_ARGS__); fputs(good ? "\n" : ": FAIL\n", out); fflush(out); if (!good) _exit(1); } while (0)

void sp_set_client(const struct mach_header *h, intptr_t slide, const char *name, uintptr_t alias);

static mach_port_t port;
static thread_t crashed;
static void *idle(void *name) {
    pthread_setname_np(name);
    for (;;) pause();
}
static void *crash(void *unused) {
    pthread_setname_np("toy crash");
    crashed = pthread_mach_thread_np(pthread_self());
    (*(volatile int *)0x20)++;
    return unused;
}

int main(void) {
    alarm(20);
    out = fdopen(dup(1), "w");
    char path[1024];
    snprintf(path, sizeof path, "%s/spcrash.XXXXXX", getenv("TMPDIR") ?: "/tmp");
    int fd = mkstemp(path);
    CHECK(fd >= 0 && dup2(fd, 2) == 2, "a log");
    unlink(path);
    sp_set_client((const void *)&_mh_execute_header, _dyld_get_image_vmaddr_slide(0), "toy", 0);

    mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
    mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
    task_set_exception_ports(mach_task_self(), EXC_MASK_BAD_ACCESS, port, EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES, ARM_THREAD_STATE64);
    pthread_t t;
    for (int i = 0; i < 40; i++) pthread_create(&t, NULL, idle, "toy idle");
    usleep(100000);
    pthread_create(&t, NULL, crash, NULL);
    struct { mach_msg_header_t h; char rest[1024]; } m;
    CHECK(!mach_msg(&m.h, MACH_RCV_MSG, 0, sizeof m, port, 5000, MACH_PORT_NULL), "a crash on another thread");

    thread_act_array_t list;
    mach_msg_type_number_t count;
    CHECK(!task_threads(mach_task_self(), &list, &count) && count > 41, "the handler asks for the threads: %u", count);
    static char log[1 << 18];
    ssize_t n = pread(fd, log, sizeof log - 1, 0);
    log[n > 0 ? n : 0] = 0;
    char *first = strstr(log, "\n  thread "), want[64];
    snprintf(want, sizeof want, ", id %u 'toy crash':\n    FAULT: far 0x20 ", crashed);
    char *it = strstr(log, want);
    CHECK(first && it && it > first && it - first < 20, "the one that crashed is first, by its number and name");
    CHECK(strstr(it, "client+0x"), "with where it was");
    int threads = 0, idles = 0, faults = 0;
    for (char *l = log; (l = strstr(l, "\n  thread ")); l++) threads++;
    for (char *l = log; (l = strstr(l, " 'toy idle':\n")); l++) idles++;
    for (char *l = log; (l = strstr(l, "FAULT:")); l++) faults++;
    CHECK(threads == (int)count - 1 && idles == 40 && faults == 1, "every other thread once: %d of %u, %d idle, %d fault", threads, count - 1, idles, faults);
    _exit(0);
}

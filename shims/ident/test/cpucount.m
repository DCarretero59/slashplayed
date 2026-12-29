// Tests SP_CPU_COUNT for NSProcessInfo (processorCount and activeProcessorCount) through
// libspFoundation + libspSystem on the Mac: unset, valid override, bad value, pre-sp_set_client,
// non-client dylib caller, and once-per-selector logging.
#import <Foundation/Foundation.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

#ifdef SP_IDENT_EXT_HELPER
NSUInteger ext_processor_count(void) {
    volatile NSUInteger r = NSProcessInfo.processInfo.processorCount;  // prevent tail-call
    return r;
}
NSUInteger ext_active_processor_count(void) {
    volatile NSUInteger r = NSProcessInfo.processInfo.activeProcessorCount;
    return r;
}
#else

extern NSUInteger ext_processor_count(void);
extern NSUInteger ext_active_processor_count(void);
extern char **environ;

void sp_set_client(const struct mach_header *h, intptr_t slide, const char *name, uintptr_t alias);

#define CHECK(ok, ...) do { bool good = (ok); printf(__VA_ARGS__); puts(good ? "" : ": FAIL"); if (!good) exit(1); } while (0)

// Counts lines starting with `prefix` (ignores os_log's timestamped stderr mirror under Xcode).
static int count_line_prefix(const char *hay, const char *prefix) {
    int n = 0;
    size_t len = strlen(prefix);
    const char *p = hay;
    while (p && *p) {
        if (strncmp(p, prefix, len) == 0) n++;
        const char *nl = strchr(p, '\n');
        p = nl ? nl + 1 : NULL;
    }
    return n;
}

static int run_child_mode(const char *mode, NSUInteger expected_client) {
    int real_ncpu = 0;
    size_t sz = sizeof real_ncpu;
    CHECK(sysctlbyname("hw.ncpu", &real_ncpu, &sz, NULL, 0) == 0 && real_ncpu >= 2, "%s: real hw.ncpu", mode);
    NSUInteger real_u = (NSUInteger)real_ncpu;

    // Before sp_set_client: must always return real count (launcher / frameworks).
    CHECK(NSProcessInfo.processInfo.processorCount == real_u, "%s: pre-client processorCount == real", mode);
    CHECK(NSProcessInfo.processInfo.activeProcessorCount == real_u, "%s: pre-client activeProcessorCount == real", mode);

    sp_set_client(_dyld_get_image_header(0), _dyld_get_image_vmaddr_slide(0), "cpucount-ident-test", 0);

    NSUInteger exp = expected_client ? expected_client : real_u;
    // Call each twice to verify once-per-selector logging.
    CHECK(NSProcessInfo.processInfo.processorCount == exp, "%s: client processorCount == %lu", mode, (unsigned long)exp);
    CHECK(NSProcessInfo.processInfo.processorCount == exp, "%s: client processorCount (2nd) == %lu", mode, (unsigned long)exp);
    CHECK(NSProcessInfo.processInfo.activeProcessorCount == exp, "%s: client activeProcessorCount == %lu", mode, (unsigned long)exp);
    CHECK(NSProcessInfo.processInfo.activeProcessorCount == exp, "%s: client activeProcessorCount (2nd) == %lu", mode, (unsigned long)exp);

    // Consistency with libspSystem's sysctlbyname and sysconf.
    int sbn_ncpu = -1;
    sz = sizeof sbn_ncpu;
    CHECK(sysctlbyname("hw.ncpu", &sbn_ncpu, &sz, NULL, 0) == 0 && (NSUInteger)sbn_ncpu == exp,
          "%s: consistent with sysctlbyname(hw.ncpu)", mode);
    CHECK((NSUInteger)sysconf(_SC_NPROCESSORS_ONLN) == exp, "%s: consistent with sysconf", mode);

    // Non-client caller (external dylib) MUST always see real counts.
    CHECK(ext_processor_count() == real_u, "%s: external processorCount == real", mode);
    CHECK(ext_active_processor_count() == real_u, "%s: external activeProcessorCount == real", mode);
    return 0;
}

static void spawn_mode(const char *self, const char *mode, const char *env_val, unsigned long expected_client) {
    char logpath[512];
    snprintf(logpath, sizeof logpath, "%s/sp-ident-cpu.XXXXXX", getenv("TMPDIR") ?: "/tmp");
    int fd = mkstemp(logpath);
    CHECK(fd >= 0, "temp log for %s", mode);
    unlink(logpath);

    if (env_val) setenv("SP_CPU_COUNT", env_val, 1);
    else unsetenv("SP_CPU_COUNT");

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, fd, 2);

    char exp_str[32];
    snprintf(exp_str, sizeof exp_str, "%lu", expected_client);
    char *argv[] = {(char *)self, "--child", (char *)mode, exp_str, NULL};
    pid_t pid = 0;
    int sr = posix_spawn(&pid, self, &fa, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    CHECK(sr == 0, "spawn %s", mode);

    int status = 0;
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "child %s exited 0", mode);

    char logbuf[65536];
    ssize_t n = pread(fd, logbuf, sizeof logbuf - 1, 0);
    logbuf[n > 0 ? n : 0] = '\0';
    close(fd);

    if (expected_client == 0 && !env_val) {
        CHECK(count_line_prefix(logbuf, "[sp:ident] cpu count:") == 0, "%s: silent when unset", mode);
    } else if (expected_client > 0) {
        char expect_pc[128], expect_apc[128];
        snprintf(expect_pc, sizeof expect_pc, "[sp:ident] cpu count: -[NSProcessInfo processorCount] -> %lu", expected_client);
        snprintf(expect_apc, sizeof expect_apc, "[sp:ident] cpu count: -[NSProcessInfo activeProcessorCount] -> %lu", expected_client);
        CHECK(count_line_prefix(logbuf, expect_pc) == 1, "%s: processorCount logged once", mode);
        CHECK(count_line_prefix(logbuf, expect_apc) == 1, "%s: activeProcessorCount logged once", mode);
    }
}

int main(int argc, char **argv) {
    if (argc == 4 && strcmp(argv[1], "--child") == 0)
        return run_child_mode(argv[2], (NSUInteger)strtoul(argv[3], NULL, 10));

    spawn_mode(argv[0], "unset", NULL, 0);
    spawn_mode(argv[0], "override-2", "2", 2);
    spawn_mode(argv[0], "bad-1", "1", 0);
    puts("cpucount_ident: all passed");
    return 0;
}
#endif

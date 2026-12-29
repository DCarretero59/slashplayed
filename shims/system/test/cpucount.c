// Tests SP_CPU_COUNT in libspSystem on the Mac: pure-C policy (spcpucount.h), sysctlbyname,
// numeric-MIB sysctl, dynamic-MIB sysctl, and sysconf with and without the switch, before and
// after sp_set_client, from inside and outside the client's __TEXT, size queries, short buffers,
// 4- and 8-byte reads, refused writes, unknown/unrelated names, bad switch values, and
// once-per-name logging.
// Built against shims/system/build.sh macos's output:
//   shims/system/build.sh macos <dir> @executable_path/
//   clang -arch arm64 -mmacosx-version-min=11.0 -O1 -dynamiclib -DSP_CPU_EXT_HELPER \
//     shims/system/test/cpucount.c <dir>/libspSystem.dylib <dir>/libspdl.dylib \
//     -o <dir>/libcpucount_ext.dylib -install_name @executable_path/libcpucount_ext.dylib
//   clang -arch arm64 -mmacosx-version-min=11.0 -O1 shims/system/test/cpucount.c \
//     <dir>/libspSystem.dylib <dir>/libspdl.dylib <dir>/libcpucount_ext.dylib -o <dir>/cpucount
//   <dir>/cpucount    # exits 1 with a line on stdout on a failure
#include <errno.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>
#include "../spcpucount.h"

#ifdef SP_CPU_EXT_HELPER
// Compiled into a separate dylib outside the client's __TEXT to verify non-client callers stay untouched.
int ext_sysctlbyname_int(const char *name, int *out) {
    size_t sz = sizeof(*out);
    return sysctlbyname(name, out, &sz, NULL, 0);
}
int ext_sysctl_ncpu(int *out) {
    int mib[2] = {CTL_HW, HW_NCPU};
    size_t sz = sizeof(*out);
    return sysctl(mib, 2, out, &sz, NULL, 0);
}
long ext_sysconf(int name) {
    volatile long r = sysconf(name);  // prevent tail-call so lr is in this dylib, not the caller
    return r;
}
#else

extern int ext_sysctlbyname_int(const char *name, int *out);
extern int ext_sysctl_ncpu(int *out);
extern long ext_sysconf(int name);
extern char **environ;

void sp_set_client(const struct mach_header *h, intptr_t slide, const char *name, uintptr_t alias);

#define CHECK(ok, ...) do { bool good = (ok); printf(__VA_ARGS__); puts(good ? "" : ": FAIL"); if (!good) exit(1); } while (0)

static int read_int_sbn(const char *name) {
    int v = -1;
    size_t sz = sizeof v;
    if (sysctlbyname(name, &v, &sz, NULL, 0) != 0) return -1;
    return v;
}

static int read_int_mib(int a, int b) {
    int mib[2] = {a, b}, v = -1;
    size_t sz = sizeof v;
    if (sysctl(mib, 2, &v, &sz, NULL, 0) != 0) return -1;
    return v;
}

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

static void check_policy(void) {
    sp_cpu_config cfg;
    // Unset
    CHECK(sp_cpu_parse(NULL, 6, 2, 2, 4, &cfg) == 0 && cfg.override == 0, "policy: unset");
    // Bad values
    const char *bad[] = {"", "0", "1", "-2", " 3", "3 ", "3x", "abc", "7", "99999999999999999999", NULL};
    for (int i = 0; bad[i]; i++)
        CHECK(sp_cpu_parse(bad[i], 6, 2, 2, 4, &cfg) == -1 && cfg.override == 0, "policy: reject \"%s\"", bad[i]);
    // A20 Pro (2P + 4E = 6)
    CHECK(sp_cpu_parse("2", 6, 2, 2, 4, &cfg) == 1 && cfg.override == 2 && cfg.p0 == 2 && cfg.p1 == 0 && cfg.nperflevels == 1,
          "policy: 2+4 -> 2");
    CHECK(sp_cpu_parse("3", 6, 2, 2, 4, &cfg) == 1 && cfg.override == 3 && cfg.p0 == 2 && cfg.p1 == 1 && cfg.nperflevels == 2,
          "policy: 2+4 -> 3");
    CHECK(sp_cpu_parse("4", 6, 2, 2, 4, &cfg) == 1 && cfg.override == 4 && cfg.p0 == 2 && cfg.p1 == 2 && cfg.nperflevels == 2,
          "policy: 2+4 -> 4");
    CHECK(sp_cpu_parse("6", 6, 2, 2, 4, &cfg) == 1 && cfg.override == 6 && cfg.p0 == 2 && cfg.p1 == 4 && cfg.nperflevels == 2,
          "policy: 2+4 -> 6");
    // M4 (4P + 6E = 10)
    CHECK(sp_cpu_parse("3", 10, 2, 4, 6, &cfg) == 1 && cfg.override == 3 && cfg.p0 == 3 && cfg.p1 == 0 && cfg.nperflevels == 1,
          "policy: 4+6 -> 3");
    CHECK(sp_cpu_parse("6", 10, 2, 4, 6, &cfg) == 1 && cfg.override == 6 && cfg.p0 == 4 && cfg.p1 == 2 && cfg.nperflevels == 2,
          "policy: 4+6 -> 6");
    // Single perflevel host
    CHECK(sp_cpu_parse("4", 8, 1, 8, 0, &cfg) == 1 && cfg.override == 4 && cfg.p0 == 4 && cfg.p1 == 0 && cfg.nperflevels == 1,
          "policy: 1-level -> 4");
    // Lookup ignores unknown names and non-existent perflevel1 on 1-level host
    int val = 0, slot = 0;
    CHECK(!sp_cpu_lookup_sysctl(&cfg, "hw.perflevel1.logicalcpu", &val, &slot), "policy: no perflevel1 on 1-level host");
    CHECK(!sp_cpu_lookup_sysctl(&cfg, "hw.pagesize", &val, &slot), "policy: unknown name ignored");
}

static void check_sysctl_edge_cases(const char *name, int expected) {
    // Size query (old == NULL)
    size_t sz = 0;
    CHECK(sysctlbyname(name, NULL, &sz, NULL, 0) == 0 && sz == 4, "%s: size query -> 4", name);

    // Short buffer (2 bytes): must fail with ENOMEM, leave buffer untouched, set len = 0 (Darwin behavior)
    uint8_t shortbuf[2] = {0x5a, 0xa5};
    size_t shortlen = sizeof shortbuf;
    errno = 0;
    int rshort = sysctlbyname(name, shortbuf, &shortlen, NULL, 0);
    CHECK(rshort == -1 && errno == ENOMEM && shortlen == 0 && shortbuf[0] == 0x5a && shortbuf[1] == 0xa5,
          "%s: short buffer -> ENOMEM", name);

    // 4-byte read
    int32_t v4 = -1;
    size_t len4 = sizeof v4;
    CHECK(sysctlbyname(name, &v4, &len4, NULL, 0) == 0 && len4 == 4 && v4 == expected,
          "%s: 4-byte read == %d (got %d)", name, expected, v4);

    // 8-byte read: Darwin writes 4 bytes, leaves upper 4 bytes untouched, sets *oldlen = 4
    uint8_t buf8[8];
    memset(buf8, 0xaa, sizeof buf8);
    size_t len8 = sizeof buf8;
    CHECK(sysctlbyname(name, buf8, &len8, NULL, 0) == 0 && len8 == 4, "%s: 8-byte read len == 4", name);
    int32_t lo = 0;
    memcpy(&lo, buf8, 4);
    CHECK(lo == expected && buf8[4] == 0xaa && buf8[5] == 0xaa && buf8[6] == 0xaa && buf8[7] == 0xaa,
          "%s: 8-byte read val == %d, hi untouched", name, expected);

    // Write refused as before
    int32_t wr = 2;
    errno = 0;
    int rwr = sysctlbyname(name, NULL, NULL, &wr, sizeof wr);
    CHECK(rwr == -1 && errno == EPERM, "%s: write refused (EPERM)", name);
}

static void check_mib_edge_cases(int a, int b, int expected, const char *label) {
    int mib[2] = {a, b};
    size_t sz = 0;
    CHECK(sysctl(mib, 2, NULL, &sz, NULL, 0) == 0 && sz == 4, "%s: size query", label);

    uint8_t sb[2] = {0x33, 0x44};
    size_t sl = sizeof sb;
    errno = 0;
    CHECK(sysctl(mib, 2, sb, &sl, NULL, 0) == -1 && errno == ENOMEM && sl == 0 && sb[0] == 0x33,
          "%s: short buffer -> ENOMEM", label);

    uint8_t buf8[8];
    memset(buf8, 0xbb, sizeof buf8);
    size_t l8 = sizeof buf8;
    CHECK(sysctl(mib, 2, buf8, &l8, NULL, 0) == 0 && l8 == 4, "%s: 8-byte read len == 4", label);
    int32_t lo = 0;
    memcpy(&lo, buf8, 4);
    CHECK(lo == expected && buf8[4] == 0xbb && buf8[7] == 0xbb, "%s: 8-byte read == %d", label, expected);

    int32_t wr = 2;
    errno = 0;
    CHECK(sysctl(mib, 2, NULL, NULL, &wr, sizeof wr) == -1 && errno == EPERM, "%s: write refused", label);
}

static int run_child_mode(const char *mode) {
    // Capture real values BEFORE sp_set_client (FROM_CLIENT is false, so real values always come back).
    int real_ncpu = read_int_sbn("hw.ncpu");
    int real_npl = read_int_sbn("hw.nperflevels");
    int real_p0 = real_npl >= 1 ? read_int_sbn("hw.perflevel0.logicalcpu") : 0;
    int real_p1 = real_npl >= 2 ? read_int_sbn("hw.perflevel1.logicalcpu") : 0;
    int real_pagesize = read_int_sbn("hw.pagesize");
    long real_sc_pagesize = sysconf(_SC_PAGESIZE);

    // Before sp_set_client, even with SP_CPU_COUNT set, every call must return the real count.
    CHECK(read_int_mib(CTL_HW, HW_NCPU) == real_ncpu, "%s: pre-client MIB HW_NCPU == real (%d)", mode, real_ncpu);
    CHECK(read_int_mib(CTL_HW, HW_AVAILCPU) == real_ncpu, "%s: pre-client MIB HW_AVAILCPU == real", mode);
    CHECK(sysconf(_SC_NPROCESSORS_CONF) == real_ncpu, "%s: pre-client sysconf CONF == real", mode);
    CHECK(sysconf(_SC_NPROCESSORS_ONLN) == real_ncpu, "%s: pre-client sysconf ONLN == real", mode);

    // Register this test executable as the client so FROM_CLIENT is true for calls in main().
    sp_set_client(_dyld_get_image_header(0), _dyld_get_image_vmaddr_slide(0), "cpucount-test", 0);

    sp_cpu_config expect;
    int parsed = sp_cpu_parse(getenv("SP_CPU_COUNT"), real_ncpu, real_npl, real_p0, real_p1, &expect);
    int exp_total = (parsed > 0) ? expect.override : real_ncpu;
    int exp_npl = (parsed > 0 && real_npl > 0) ? expect.nperflevels : real_npl;
    int exp_p0 = (parsed > 0 && real_npl >= 1) ? expect.p0 : real_p0;
    int exp_p1 = (parsed > 0 && real_npl >= 2) ? expect.p1 : real_p1;

    const char *total_names[] = {
        "hw.ncpu", "hw.activecpu",
        "hw.logicalcpu", "hw.logicalcpu_max",
        "hw.physicalcpu", "hw.physicalcpu_max",
        "machdep.cpu.core_count", "machdep.cpu.thread_count", "machdep.cpu.cores_per_package",
        NULL
    };
    for (int i = 0; total_names[i]; i++) check_sysctl_edge_cases(total_names[i], exp_total);

    if (real_npl > 0) check_sysctl_edge_cases("hw.nperflevels", exp_npl);
    if (real_npl >= 1) {
        const char *p0_names[] = {
            "hw.perflevel0.logicalcpu", "hw.perflevel0.logicalcpu_max",
            "hw.perflevel0.physicalcpu", "hw.perflevel0.physicalcpu_max",
            NULL
        };
        for (int i = 0; p0_names[i]; i++) check_sysctl_edge_cases(p0_names[i], exp_p0);
    }
    if (real_npl >= 2) {
        const char *p1_names[] = {
            "hw.perflevel1.logicalcpu", "hw.perflevel1.logicalcpu_max",
            "hw.perflevel1.physicalcpu", "hw.perflevel1.physicalcpu_max",
            NULL
        };
        for (int i = 0; p1_names[i]; i++) check_sysctl_edge_cases(p1_names[i], exp_p1);
    }

    // Numeric MIBs
    check_mib_edge_cases(CTL_HW, HW_NCPU, exp_total, "MIB HW_NCPU");
    check_mib_edge_cases(CTL_HW, HW_AVAILCPU, exp_total, "MIB HW_AVAILCPU");

    // Dynamic MIB via sysctlnametomib
    int dmib[CTL_MAXNAME];
    size_t dmib_len = CTL_MAXNAME;
    if (sysctlnametomib("hw.logicalcpu", dmib, &dmib_len) == 0) {
        int dv = -1;
        size_t dsz = sizeof dv;
        CHECK(sysctl(dmib, (u_int)dmib_len, &dv, &dsz, NULL, 0) == 0 && dsz == 4 && dv == exp_total,
              "%s: dynamic MIB hw.logicalcpu == %d", mode, exp_total);
    }

    // sysconf (call twice to verify once-per-name logging)
    CHECK(sysconf(_SC_NPROCESSORS_CONF) == exp_total, "%s: sysconf CONF == %d", mode, exp_total);
    CHECK(sysconf(_SC_NPROCESSORS_CONF) == exp_total, "%s: sysconf CONF (2nd) == %d", mode, exp_total);
    CHECK(sysconf(_SC_NPROCESSORS_ONLN) == exp_total, "%s: sysconf ONLN == %d", mode, exp_total);
    CHECK(sysconf(_SC_NPROCESSORS_ONLN) == exp_total, "%s: sysconf ONLN (2nd) == %d", mode, exp_total);

    // Unknown and unrelated names untouched
    int dummy = 0;
    size_t dlen = sizeof dummy;
    errno = 0;
    CHECK(sysctlbyname("hw.sp_nonexistent_key", &dummy, &dlen, NULL, 0) == -1 && errno == ENOENT,
          "%s: unknown sysctl -> ENOENT", mode);
    CHECK(read_int_sbn("hw.pagesize") == real_pagesize, "%s: hw.pagesize untouched", mode);
    CHECK(sysconf(_SC_PAGESIZE) == real_sc_pagesize, "%s: sysconf(_SC_PAGESIZE) untouched", mode);
    errno = 0;
    CHECK(sysconf(-1) == -1 && errno == EINVAL, "%s: unknown sysconf(-1) -> EINVAL", mode);

    // Non-client caller (external dylib) MUST always see real counts even after sp_set_client
    int ext_v = -1;
    CHECK(ext_sysctlbyname_int("hw.ncpu", &ext_v) == 0 && ext_v == real_ncpu,
          "%s: external dylib sysctlbyname == real (%d)", mode, real_ncpu);
    ext_v = -1;
    CHECK(ext_sysctl_ncpu(&ext_v) == 0 && ext_v == real_ncpu,
          "%s: external dylib sysctl MIB == real (%d)", mode, real_ncpu);
    CHECK(ext_sysconf(_SC_NPROCESSORS_ONLN) == real_ncpu,
          "%s: external dylib sysconf == real (%d)", mode, real_ncpu);

    return 0;
}

static void spawn_and_verify(const char *self, const char *mode, const char *env_val,
                             const char *must_contain_once, bool forbid_cpu_log) {
    char logpath[512];
    snprintf(logpath, sizeof logpath, "%s/sp-cpucount-log.XXXXXX", getenv("TMPDIR") ?: "/tmp");
    int fd = mkstemp(logpath);
    CHECK(fd >= 0, "temp log for %s", mode);
    unlink(logpath);

    if (env_val) setenv("SP_CPU_COUNT", env_val, 1);
    else unsetenv("SP_CPU_COUNT");

    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, fd, 2);

    char *argv[] = {(char *)self, "--child", (char *)mode, NULL};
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

    if (forbid_cpu_log) {
        CHECK(count_line_prefix(logbuf, "[sp:System] cpu count:") == 0, "%s: no cpu count log when unset", mode);
    }
    if (must_contain_once) {
        int c = count_line_prefix(logbuf, must_contain_once);
        CHECK(c == 1, "%s: log contains \"%s\" once (got %d)", mode, must_contain_once, c);
    }
    if (strcmp(mode, "override-3") == 0) {
        // Verify each name was logged once despite multiple calls (4-byte, 8-byte, etc.)
        const char *once_lines[] = {
            "[sp:System] cpu count: hw.ncpu -> 3",
            "[sp:System] cpu count: hw.activecpu -> 3",
            "[sp:System] cpu count: hw.logicalcpu -> 3",
            "[sp:System] cpu count: hw.physicalcpu -> 3",
            "[sp:System] cpu count: sysctl({CTL_HW, HW_NCPU}) -> 3",
            "[sp:System] cpu count: sysctl({CTL_HW, HW_AVAILCPU}) -> 3",
            "[sp:System] cpu count: sysconf(_SC_NPROCESSORS_CONF) -> 3",
            "[sp:System] cpu count: sysconf(_SC_NPROCESSORS_ONLN) -> 3",
            NULL
        };
        for (int i = 0; once_lines[i]; i++) {
            int c = count_line_prefix(logbuf, once_lines[i]);
            CHECK(c == 1, "%s: \"%s\" logged once (got %d)", mode, once_lines[i], c);
        }
    }
}

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "--child") == 0) return run_child_mode(argv[2]);

    check_policy();

    int real_ncpu = read_int_sbn("hw.ncpu");
    CHECK(real_ncpu >= 2, "host has %d cores", real_ncpu);

    spawn_and_verify(argv[0], "unset", NULL, NULL, true);
    spawn_and_verify(argv[0], "override-2", "2", "[sp:System] cpu count: SP_CPU_COUNT=2", false);
    if (real_ncpu >= 3)
        spawn_and_verify(argv[0], "override-3", "3", "[sp:System] cpu count: SP_CPU_COUNT=3", false);
    if (real_ncpu >= 6)
        spawn_and_verify(argv[0], "override-6", "6", "[sp:System] cpu count: SP_CPU_COUNT=6", false);

    // Bad values: each must be ignored with a log line
    spawn_and_verify(argv[0], "bad-empty", "", "[sp:System] cpu count: ignoring SP_CPU_COUNT=\"\"", false);
    spawn_and_verify(argv[0], "bad-0", "0", "[sp:System] cpu count: ignoring SP_CPU_COUNT=\"0\"", false);
    spawn_and_verify(argv[0], "bad-1", "1", "[sp:System] cpu count: ignoring SP_CPU_COUNT=\"1\"", false);
    spawn_and_verify(argv[0], "bad-neg", "-2", "[sp:System] cpu count: ignoring SP_CPU_COUNT=\"-2\"", false);
    spawn_and_verify(argv[0], "bad-abc", "abc", "[sp:System] cpu count: ignoring SP_CPU_COUNT=\"abc\"", false);
    spawn_and_verify(argv[0], "bad-high", "999", "[sp:System] cpu count: ignoring SP_CPU_COUNT=\"999\"", false);

    puts("cpucount: all passed");
    return 0;
}
#endif

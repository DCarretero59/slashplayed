// Differential tests for libspSystem's path redirection and login.txt fast path (shims/system/spsystem.c).
// Compares return values, errno, and struct stat against the real kernel calls for existing, missing,
// ENOTDIR, ENAMETOOLONG, NULL-path, redirected, bundle, bundle-prefix, and login.txt lookups.
//   shims/system/build.sh macos <dir> @executable_path/
//   clang -arch arm64 -mmacosx-version-min=11.0 -O1 shims/system/test/stat.c \
//     <dir>/libspSystem.dylib <dir>/libspdl.dylib -o <dir>/stat
//   SP_SYSTEM_ROOT=<root> SP_LOGIN_FILE=<priv>/login.txt <dir>/stat <root> <priv>/login.txt
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define CHECK(ok, ...) do { \
    bool good = (ok); \
    if (!good) { printf("FAIL: " __VA_ARGS__); putchar('\n'); exit(1); } \
} while (0)

typedef int (*stat_fn_t)(const char *, struct stat *);
typedef int (*access_fn_t)(const char *, int);
typedef int (*open_fn_t)(const char *, int, ...);
typedef int (*close_fn_t)(int);

static stat_fn_t raw_stat;
static access_fn_t raw_access;
static open_fn_t raw_open;
static close_fn_t raw_close;

static void check_same_stat(const char *label, const char *raw_path, const char *shim_path) {
    struct stat st_raw, st_sp;
    memset(&st_raw, 0xaa, sizeof st_raw);
    memset(&st_sp, 0x55, sizeof st_sp);
    errno = 0;
    int r_raw = raw_stat(raw_path, &st_raw);
    int e_raw = errno;
    errno = 0;
    int r_sp = stat(shim_path, &st_sp);
    int e_sp = errno;
    CHECK(r_raw == r_sp, "%s: rc raw=%d (errno %d) vs sp=%d (errno %d)", label, r_raw, e_raw, r_sp, e_sp);
    if (r_raw != 0) {
        CHECK(e_raw == e_sp, "%s: errno raw=%d (%s) vs sp=%d (%s)",
              label, e_raw, strerror(e_raw), e_sp, strerror(e_sp));
    } else {
        CHECK(st_raw.st_dev == st_sp.st_dev && st_raw.st_ino == st_sp.st_ino &&
              st_raw.st_mode == st_sp.st_mode && st_raw.st_size == st_sp.st_size &&
              st_raw.st_mtimespec.tv_sec == st_sp.st_mtimespec.tv_sec &&
              st_raw.st_mtimespec.tv_nsec == st_sp.st_mtimespec.tv_nsec,
              "%s: stat mismatch (ino %llu vs %llu, size %lld vs %lld)",
              label, (unsigned long long)st_raw.st_ino, (unsigned long long)st_sp.st_ino,
              (long long)st_raw.st_size, (long long)st_sp.st_size);
    }
}

static void check_same_access(const char *label, const char *raw_path, const char *shim_path, int mode) {
    errno = 0;
    int r_raw = raw_access(raw_path, mode);
    int e_raw = errno;
    errno = 0;
    int r_sp = access(shim_path, mode);
    int e_sp = errno;
    CHECK(r_raw == r_sp && (r_raw == 0 || e_raw == e_sp),
          "%s: access raw=%d(%d) vs sp=%d(%d)", label, r_raw, e_raw, r_sp, e_sp);
}

static void mkfile(const char *path, const char *data) {
    int fd = raw_open(path, O_CREAT | O_WRONLY | O_TRUNC, 0644);
    CHECK(fd >= 0, "mkfile %s: %s", path, strerror(errno));
    if (data && data[0]) {
        ssize_t w = write(fd, data, strlen(data));
        CHECK(w == (ssize_t)strlen(data), "write %s", path);
    }
    raw_close(fd);
}

int main(int argc, char **argv) {
    alarm(60);
    CHECK(argc >= 3, "usage: stat <root> <login_real>");
    const char *root = argv[1];
    const char *login_priv = argv[2];

    void *klib = dlopen("/usr/lib/system/libsystem_kernel.dylib", RTLD_NOLOAD | RTLD_LAZY);
    raw_stat = (stat_fn_t)dlsym(klib, "stat");
    raw_access = (access_fn_t)dlsym(klib, "access");
    raw_open = (open_fn_t)dlsym(klib, "open");
    raw_close = (close_fn_t)dlsym(klib, "close");
    CHECK(raw_stat && raw_access && raw_open && raw_close, "raw syscalls");

    char bundle_dir[PATH_MAX], from_dir[PATH_MAX];
    uint32_t elen = sizeof bundle_dir;
    CHECK(_NSGetExecutablePath(bundle_dir, &elen) == 0, "_NSGetExecutablePath");
    char *s = strrchr(bundle_dir, '/'); CHECK(s != NULL, "slash 1"); *s = 0;
    const char *bundle_base = strrchr(bundle_dir, '/');
    CHECK(bundle_base != NULL, "slash 2");
    size_t from_len = (size_t)(bundle_base - bundle_dir);
    memcpy(from_dir, bundle_dir, from_len);
    from_dir[from_len] = 0;
    bundle_base++;  // e.g. "bin"

    // 1. Setup test files in root, bundle, bundle+"x", shorter-than-bundle prefix, and from+"x".
    char p[PATH_MAX], p2[PATH_MAX];
    snprintf(p, sizeof p, "%s/Interface/AddOns", root);
    CHECK(mkdir(p, 0755) == 0 || errno == EEXIST, "mkdir AddOns");
    snprintf(p, sizeof p, "%s/Interface/a.lua", root);
    mkfile(p, "hello");
    snprintf(p, sizeof p, "%s/sub", root);
    CHECK(mkdir(p, 0755) == 0 || errno == EEXIST, "mkdir sub");
    snprintf(p, sizeof p, "%s/sub/login.txt", root);
    mkfile(p, "not-root-login");
    snprintf(p, sizeof p, "%s/not_login.txt", root);
    mkfile(p, "not-login");

    // File inside bundle (must NOT be redirected to root)
    snprintf(p, sizeof p, "%s/in_bundle.txt", bundle_dir);
    mkfile(p, "bundle-bytes");
    // File in <root>/<bundle_base>x/ (path <from>/<bundle_base>x/ MUST be redirected!)
    snprintf(p, sizeof p, "%s/%sx", root, bundle_base);
    CHECK(mkdir(p, 0755) == 0 || errno == EEXIST, "mkdir bundlex");
    snprintf(p, sizeof p, "%s/%sx/hit.txt", root, bundle_base);
    mkfile(p, "redirected-bundlex");
    // Shorter prefix of bundle name (<from>/bi/hit.txt when bundle_base is "bin") MUST be redirected
    if (strlen(bundle_base) > 1) {
        snprintf(p, sizeof p, "%s/%.*s", root, (int)(strlen(bundle_base) - 1), bundle_base);
        CHECK(mkdir(p, 0755) == 0 || errno == EEXIST, "mkdir short-bundle-prefix");
        snprintf(p, sizeof p, "%s/%.*s/hit.txt", root, (int)(strlen(bundle_base) - 1), bundle_base);
        mkfile(p, "redirected-short-prefix");
    }
    // <from>x/hit.txt must NOT be redirected
    snprintf(p, sizeof p, "%sx", from_dir);
    CHECK(mkdir(p, 0755) == 0 || errno == EEXIST, "mkdir fromx");
    snprintf(p, sizeof p, "%sx/hit.txt", from_dir);
    mkfile(p, "unredirected-fromx");

    CHECK(chdir(root) == 0, "chdir root");

    // 2. login.txt in every way it's looked for (before scrub).
    struct stat priv_st, st;
    CHECK(raw_stat(login_priv, &priv_st) == 0, "raw_stat priv login.txt");
    char login_abs[PATH_MAX];
    snprintf(login_abs, sizeof login_abs, "%s/login.txt", from_dir);
    int root_fd = raw_open(root, O_RDONLY | O_DIRECTORY);
    CHECK(root_fd >= 0, "open root_fd");

    check_same_stat("login stat abs", login_priv, login_abs);
    check_same_stat("login stat rel", login_priv, "login.txt");
    CHECK(lstat(login_abs, &st) == 0 && st.st_ino == priv_st.st_ino, "login lstat abs");
    CHECK(lstat("login.txt", &st) == 0 && st.st_ino == priv_st.st_ino, "login lstat rel");
    check_same_access("login access abs", login_priv, login_abs, R_OK);
    check_same_access("login access rel", login_priv, "login.txt", R_OK);
    CHECK(fstatat(AT_FDCWD, login_abs, &st, 0) == 0 && st.st_ino == priv_st.st_ino, "login fstatat abs");
    CHECK(fstatat(root_fd, "login.txt", &st, 0) == 0 && st.st_ino == priv_st.st_ino, "login fstatat dirfd");
    CHECK(faccessat(AT_FDCWD, login_abs, R_OK, 0) == 0, "login faccessat abs");
    CHECK(faccessat(root_fd, "login.txt", R_OK, 0) == 0, "login faccessat dirfd");
    char rp_priv[PATH_MAX], rp_shim[PATH_MAX];
    CHECK(realpath(login_priv, rp_priv) != NULL && realpath(login_abs, rp_shim) != NULL &&
          strcmp(rp_priv, rp_shim) == 0, "login realpath");
    // Subdirectory login.txt and not_login.txt must NOT redirect to $SP_LOGIN_FILE
    snprintf(p, sizeof p, "%s/sub/login.txt", root);
    snprintf(p2, sizeof p2, "%s/sub/login.txt", from_dir);
    check_same_stat("sub/login.txt abs", p, p2);
    check_same_stat("sub/login.txt rel", p, "sub/login.txt");
    snprintf(p, sizeof p, "%s/not_login.txt", root);
    snprintf(p2, sizeof p2, "%s/not_login.txt", from_dir);
    check_same_stat("not_login.txt abs", p, p2);

    // Open + close scrubs and deletes $SP_LOGIN_FILE.
    int lfd = open(login_abs, O_RDONLY);
    CHECK(lfd >= 0, "open login.txt");
    CHECK(close(lfd) == 0, "close login.txt");
    CHECK(raw_stat(login_priv, &st) == -1 && errno == ENOENT, "priv login.txt scrubbed on close");

    // After scrub: every lookup returns ENOENT.
    errno = 0; CHECK(stat(login_abs, &st) == -1 && errno == ENOENT, "post-scrub stat abs");
    errno = 0; CHECK(stat("login.txt", &st) == -1 && errno == ENOENT, "post-scrub stat rel");
    errno = 0; CHECK(lstat(login_abs, &st) == -1 && errno == ENOENT, "post-scrub lstat");
    errno = 0; CHECK(access(login_abs, R_OK) == -1 && errno == ENOENT, "post-scrub access");
    errno = 0; CHECK(fstatat(AT_FDCWD, login_abs, &st, 0) == -1 && errno == ENOENT, "post-scrub fstatat abs");
    errno = 0; CHECK(fstatat(root_fd, "login.txt", &st, 0) == -1 && errno == ENOENT, "post-scrub fstatat dirfd");
    errno = 0; CHECK(faccessat(AT_FDCWD, login_abs, R_OK, 0) == -1 && errno == ENOENT, "post-scrub faccessat");
    errno = 0; CHECK(open(login_abs, O_RDONLY) == -1 && errno == ENOENT, "post-scrub open");
    errno = 0; CHECK(fopen(login_abs, "r") == NULL && errno == ENOENT, "post-scrub fopen");
    raw_close(root_fd);
    printf("login.txt (pre- and post-scrub across all lookup APIs): ok\n");

    // 3. Differential checks: existing, missing, ENOTDIR, ENAMETOOLONG, NULL, empty, bundle, bundle+"x", from+"x".
    snprintf(p, sizeof p, "%s/Interface/a.lua", root);
    snprintf(p2, sizeof p2, "%s/Interface/a.lua", from_dir);
    check_same_stat("existing rel", p, "Interface/a.lua");
    check_same_stat("existing abs", p, p2);
    check_same_access("existing access abs", p, p2, R_OK);

    snprintf(p, sizeof p, "%s/Interface/missing.lua", root);
    snprintf(p2, sizeof p2, "%s/Interface/missing.lua", from_dir);
    check_same_stat("missing rel", p, "Interface/missing.lua");
    check_same_stat("missing abs", p, p2);
    check_same_access("missing access abs", p, p2, F_OK);

    snprintf(p, sizeof p, "%s/NoSuchDir/missing.lua", root);
    snprintf(p2, sizeof p2, "%s/NoSuchDir/missing.lua", from_dir);
    check_same_stat("missing dir rel", p, "NoSuchDir/missing.lua");
    check_same_stat("missing dir abs", p, p2);

    snprintf(p, sizeof p, "%s/Interface/a.lua/child", root);
    snprintf(p2, sizeof p2, "%s/Interface/a.lua/child", from_dir);
    check_same_stat("ENOTDIR rel", p, "Interface/a.lua/child");
    check_same_stat("ENOTDIR abs", p, p2);
    snprintf(p, sizeof p, "%s/Interface/a.lua/", root);
    snprintf(p2, sizeof p2, "%s/Interface/a.lua/", from_dir);
    check_same_stat("ENOTDIR trailing slash", p, p2);

    // ENAMETOOLONG: component > 255 bytes
    char long_rel[400], long_raw[PATH_MAX], long_shim[PATH_MAX];
    snprintf(long_rel, sizeof long_rel, "Interface/");
    memset(long_rel + 10, 'z', 260);
    long_rel[270] = 0;
    snprintf(long_raw, sizeof long_raw, "%s/%s", root, long_rel);
    snprintf(long_shim, sizeof long_shim, "%s/%s", from_dir, long_rel);
    check_same_stat("ENAMETOOLONG comp rel", long_raw, long_rel);
    check_same_stat("ENAMETOOLONG comp abs", long_raw, long_shim);

    // ENAMETOOLONG: total path > PATH_MAX
    char huge[PATH_MAX + 64];
    size_t fl = strlen(from_dir);
    memcpy(huge, from_dir, fl);
    memset(huge + fl, '/', 1);
    memset(huge + fl + 1, 'a', sizeof huge - fl - 2);
    huge[sizeof huge - 1] = 0;
    errno = 0;
    int r_huge = stat(huge, &st);
    CHECK(r_huge == -1 && (errno == ENAMETOOLONG || errno == ENOENT), "huge path rc=%d errno=%d", r_huge, errno);

    // NULL and empty path
    check_same_stat("NULL path stat", NULL, NULL);
    check_same_access("NULL path access", NULL, NULL, F_OK);
    errno = 0;
    int r_null_raw = raw_open(NULL, O_RDONLY), e_null_raw = errno;
    errno = 0;
    int r_null_sp = open(NULL, O_RDONLY), e_null_sp = errno;
    CHECK(r_null_raw == r_null_sp && e_null_raw == e_null_sp, "NULL path open");
    check_same_stat("empty path", "", "");

    // Bundle paths (must NOT redirect)
    check_same_stat("bundle dir", bundle_dir, bundle_dir);
    snprintf(p, sizeof p, "%s/in_bundle.txt", bundle_dir);
    check_same_stat("bundle file", p, p);

    // Bundle prefix paths (bundle + "x" and shorter prefix MUST redirect)
    snprintf(p, sizeof p, "%s/%sx/hit.txt", root, bundle_base);
    snprintf(p2, sizeof p2, "%s/%sx/hit.txt", from_dir, bundle_base);
    check_same_stat("bundle+x file", p, p2);
    snprintf(p, sizeof p, "%s/%sx", root, bundle_base);
    snprintf(p2, sizeof p2, "%s/%sx", from_dir, bundle_base);
    check_same_stat("bundle+x dir", p, p2);
    if (strlen(bundle_base) > 1) {
        snprintf(p, sizeof p, "%s/%.*s/hit.txt", root, (int)(strlen(bundle_base) - 1), bundle_base);
        snprintf(p2, sizeof p2, "%s/%.*s/hit.txt", from_dir, (int)(strlen(bundle_base) - 1), bundle_base);
        check_same_stat("short bundle prefix", p, p2);
    }

    // from + "x" (must NOT redirect)
    snprintf(p, sizeof p, "%sx/hit.txt", from_dir);
    check_same_stat("from+x file", p, p);

    // Clean up <from>x outside root
    snprintf(p, sizeof p, "%sx/hit.txt", from_dir); unlink(p);
    snprintf(p, sizeof p, "%sx", from_dir); rmdir(p);
    printf("differential edge cases (existing, missing, ENOTDIR, ENAMETOOLONG, NULL, bundle, bundle+x, from+x): ok\n");
    return 0;
}

// Differential and concurrency tests for libspSystem's stat() fast path and Interface/ negative
// directory cache (shims/system/spstatcache.h, spsystem.c). Built against shims/system/build.sh macos:
//   shims/system/build.sh macos <dir> @executable_path/
//   clang -arch arm64 -O1 shims/system/test/stat.c <dir>/libspSystem.dylib <dir>/libspdl.dylib -o <dir>/stat
//   SP_SYSTEM_ROOT=<root> SP_LOGIN_FILE=<priv>/login.txt <dir>/stat <root>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <stdatomic.h>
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
typedef int (*open_fn_t)(const char *, int, ...);
typedef int (*unlink_fn_t)(const char *);
typedef int (*close_fn_t)(int);

static stat_fn_t raw_stat;
static open_fn_t raw_open;
static unlink_fn_t raw_unlink;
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
    CHECK(r_raw == r_sp, "%s: rc raw=%d (errno %d) vs sp=%d (errno %d) for %s",
          label, r_raw, e_raw, r_sp, e_sp, shim_path);
    if (r_raw != 0) {
        CHECK(e_raw == e_sp, "%s: errno raw=%d (%s) vs sp=%d (%s) for %s",
              label, e_raw, strerror(e_raw), e_sp, strerror(e_sp), shim_path);
    } else {
        CHECK(st_raw.st_dev == st_sp.st_dev && st_raw.st_ino == st_sp.st_ino &&
              st_raw.st_mode == st_sp.st_mode && st_raw.st_size == st_sp.st_size &&
              st_raw.st_mtimespec.tv_sec == st_sp.st_mtimespec.tv_sec &&
              st_raw.st_mtimespec.tv_nsec == st_sp.st_mtimespec.tv_nsec,
              "%s: stat mismatch for %s (size %lld vs %lld)",
              label, shim_path, (long long)st_raw.st_size, (long long)st_sp.st_size);
    }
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

static int count_open_fds(void) {
    int n = 0;
    for (int fd = 0; fd < 512; fd++) {
        if (fcntl(fd, F_GETFD) != -1) n++;
    }
    return n;
}

typedef struct {
    const char *root;
    const char *from_dir;
    _Atomic int stop;
    _Atomic int errors;
} stress_ctx;

static void *stress_reader(void *arg) {
    stress_ctx *ctx = arg;
    struct stat st;
    char p[PATH_MAX];
    for (int iter = 0; !atomic_load(&ctx->stop); iter++) {
        // Invariant existing file must always exist
        if (stat("Interface/AddOns/Addon_00/file_00.lua", &st) != 0) atomic_fetch_add(&ctx->errors, 1);
        // Invariant missing file must always be ENOENT
        errno = 0;
        if (stat("Interface/Icons/NeverExists.blp", &st) != -1 || errno != ENOENT) atomic_fetch_add(&ctx->errors, 1);
        // Mutating directory: must never crash
        snprintf(p, sizeof p, "%s/Interface/AddOns/Addon_01/churn_%d.lua", ctx->from_dir, iter & 7);
        stat(p, &st);
        snprintf(p, sizeof p, "Interface/AddOns/Addon_01/churn_%d.lua", iter & 7);
        stat(p, &st);
    }
    return NULL;
}

int main(int argc, char **argv) {
    alarm(60);
    CHECK(argc >= 2, "usage: stat <root>");
    const char *root = argv[1];

    void *klib = dlopen("/usr/lib/system/libsystem_kernel.dylib", RTLD_NOLOAD | RTLD_LAZY);
    raw_stat = (stat_fn_t)dlsym(klib, "stat");
    raw_open = (open_fn_t)dlsym(klib, "open");
    raw_unlink = (unlink_fn_t)dlsym(klib, "unlink");
    raw_close = (close_fn_t)dlsym(klib, "close");
    CHECK(raw_stat && raw_open && raw_unlink && raw_close, "raw syscalls");

    char exe[PATH_MAX];
    uint32_t elen = sizeof exe;
    CHECK(_NSGetExecutablePath(exe, &elen) == 0, "_NSGetExecutablePath");
    char *s = strrchr(exe, '/'); CHECK(s != NULL, "slash 1"); *s = 0;
    s = strrchr(exe, '/'); CHECK(s != NULL, "slash 2"); *s = 0;
    const char *from_dir = exe;

    // 1. Verify login.txt redirect, open/close scrub, and post-delete ENOENT.
    char login_shim[PATH_MAX];
    snprintf(login_shim, sizeof login_shim, "%s/login.txt", from_dir);
    struct stat lst;
    CHECK(stat(login_shim, &lst) == 0, "login.txt exists via stat before open");
    int lfd = open(login_shim, O_RDONLY);
    CHECK(lfd >= 0, "login.txt open");
    CHECK(close(lfd) == 0, "login.txt close");
    errno = 0;
    CHECK(stat(login_shim, &lst) == -1 && errno == ENOENT, "login.txt gone after close");

    // 2. Build a large addon tree (70 addon dirs x 30 files = 2,100 files; exceeds 64-dir cap to test LRU).
    char dirp[PATH_MAX], fp[PATH_MAX];
    snprintf(dirp, sizeof dirp, "%s/Interface/AddOns", root);
    CHECK(mkdir(dirp, 0755) == 0 || errno == EEXIST, "mkdir AddOns");
    snprintf(fp, sizeof fp, "%s/Interface/a.lua", root);
    mkfile(fp, "hello");
    snprintf(dirp, sizeof dirp, "%s/Interface/Utf8Dir", root);
    CHECK(mkdir(dirp, 0755) == 0, "mkdir Utf8Dir");
    snprintf(fp, sizeof fp, "%s/Interface/Utf8Dir/caf\xc3\xa9.lua", root);
    mkfile(fp, "utf8");

    for (int d = 0; d < 70; d++) {
        snprintf(dirp, sizeof dirp, "%s/Interface/AddOns/Addon_%02d", root, d);
        CHECK(mkdir(dirp, 0755) == 0, "mkdir Addon_%02d", d);
        for (int f = 0; f < 30; f++) {
            snprintf(fp, sizeof fp, "%s/file_%02d.lua", dirp, f);
            mkfile(fp, "x");
        }
    }

    // Symlinks: to file, to dir, dangling, and loop.
    char target[PATH_MAX], linkp[PATH_MAX];
    snprintf(target, sizeof target, "%s/Interface/a.lua", root);
    snprintf(linkp, sizeof linkp, "%s/Interface/link_file.lua", root);
    CHECK(symlink(target, linkp) == 0, "symlink file");
    snprintf(target, sizeof target, "%s/Interface/AddOns/Addon_00", root);
    snprintf(linkp, sizeof linkp, "%s/Interface/LinkDir", root);
    CHECK(symlink(target, linkp) == 0, "symlink dir");
    snprintf(linkp, sizeof linkp, "%s/Interface/dangling.lua", root);
    CHECK(symlink("/nonexistent_sp_target_xyz", linkp) == 0, "symlink dangling");
    snprintf(linkp, sizeof linkp, "%s/Interface/loop_a", root);
    char linkb[PATH_MAX];
    snprintf(linkb, sizeof linkb, "%s/Interface/loop_b", root);
    CHECK(symlink(linkb, linkp) == 0 && symlink(linkp, linkb) == 0, "symlink loop");

    // Chdir to root via shim so relative Interface/ paths are eligible.
    CHECK(chdir(root) == 0, "chdir root");
    int fds_before = count_open_fds();

    // 3. Differential check over all 2,100 existing + 2,100 missing + 500 missing Icons/* (both rel and abs).
    for (int pass = 0; pass < 2; pass++) {
        for (int d = 0; d < 70; d++) {
            for (int f = 0; f < 30; f++) {
                char rel[256], rp[PATH_MAX], sp[PATH_MAX];
                snprintf(rel, sizeof rel, "Interface/AddOns/Addon_%02d/file_%02d.lua", d, f);
                snprintf(rp, sizeof rp, "%s/%s", root, rel);
                snprintf(sp, sizeof sp, "%s/%s", from_dir, rel);
                check_same_stat("tree-ex-rel", rp, rel);
                check_same_stat("tree-ex-abs", rp, sp);

                snprintf(rel, sizeof rel, "Interface/AddOns/Addon_%02d/nope_%02d.lua", d, f);
                snprintf(rp, sizeof rp, "%s/%s", root, rel);
                snprintf(sp, sizeof sp, "%s/%s", from_dir, rel);
                check_same_stat("tree-ms-rel", rp, rel);
                check_same_stat("tree-ms-abs", rp, sp);
            }
        }
        for (int i = 0; i < 500; i++) {
            char rel[256], rp[PATH_MAX], sp[PATH_MAX];
            snprintf(rel, sizeof rel, "Interface/Icons/Icon_%04d.blp", i);
            snprintf(rp, sizeof rp, "%s/%s", root, rel);
            snprintf(sp, sizeof sp, "%s/%s", from_dir, rel);
            check_same_stat("icons-rel", rp, rel);
            check_same_stat("icons-abs", rp, sp);
        }
    }
    int fds_after = count_open_fds();
    int fd_delta = fds_after - fds_before;
    CHECK(fd_delta >= 10 && fd_delta <= 66, "fd cap respected and cache active: delta=%d", fd_delta);
    printf("differential 18,800 calls (2 passes, 70 dirs, +%d fds): ok\n", fd_delta);

    // 4. Edge cases: case-insensitivity, symlinks, ENOTDIR, '.', '..', '//', non-ASCII, ENAMETOOLONG, empty.
    const char *edge_rels[] = {
        "Interface/a.lua",
        "INTERFACE/A.LUA",
        "interface/addons/addon_00/file_00.lua",
        "interface/addons/addon_00/NOPE.lua",
        "./Interface/a.lua",
        "./Interface/missing.lua",
        "Interface/a.lua/child",
        "Interface/a.lua/",
        "Interface/AddOns/../a.lua",
        "Interface/NoSuch/../a.lua",
        "Interface//a.lua",
        "Interface/AddOns//nope.lua",
        "Interface/link_file.lua",
        "Interface/LinkDir/file_00.lua",
        "Interface/LinkDir/missing.lua",
        "Interface/dangling.lua",
        "Interface/loop_a",
        "Interface/loop_a/child",
        "Interface/Utf8Dir/caf\xc3\xa9.lua",
        "Interface/Utf8Dir/CAF\xc3\x89.lua",
        "Interface/Utf8Dir/missing_caf\xc3\xa9.lua",
        "Interface/Utf8Dir/missing_ascii.lua",
        "",
    };
    for (size_t i = 0; i < sizeof edge_rels / sizeof edge_rels[0]; i++) {
        char rp[PATH_MAX], sp[PATH_MAX];
        if (edge_rels[i][0]) {
            snprintf(rp, sizeof rp, "%s/%s", root, edge_rels[i]);
            snprintf(sp, sizeof sp, "%s/%s", from_dir, edge_rels[i]);
            check_same_stat("edge-rel", rp, edge_rels[i]);
            check_same_stat("edge-abs", rp, sp);
        } else {
            check_same_stat("edge-empty", "", "");
        }
    }
    // >255-byte component
    char longname[400], longraw[PATH_MAX];
    snprintf(longname, sizeof longname, "Interface/AddOns/Addon_00/");
    size_t ln = strlen(longname);
    memset(longname + ln, 'z', 260);
    longname[ln + 260] = 0;
    snprintf(longraw, sizeof longraw, "%s/%s", root, longname);
    check_same_stat("edge-nametoolong", longraw, longname);
    printf("edge cases (case, symlinks, ENOTDIR, .., UTF-8, ENAMETOOLONG): ok\n");

    // 5. Synchronous in-process mutations through libspSystem (must be seen IMMEDIATELY, 0 sleep).
    const char *mrel = "Interface/AddOns/Addon_00/dynamic.lua";
    char mraw[PATH_MAX], mshim[PATH_MAX];
    snprintf(mraw, sizeof mraw, "%s/%s", root, mrel);
    snprintf(mshim, sizeof mshim, "%s/%s", from_dir, mrel);
    check_same_stat("mut-before-create", mraw, mrel);  // populates cache with ENOENT

    int fd = open(mrel, O_CREAT | O_WRONLY | O_TRUNC, 0644);
    CHECK(fd >= 0 && write(fd, "1234", 4) == 4 && close(fd) == 0, "sp_open create");
    check_same_stat("mut-after-open", mraw, mrel);
    check_same_stat("mut-after-open-abs", mraw, mshim);

    // Modify existing file size (directory mtime unchanged!): must see new size immediately!
    fd = open(mrel, O_WRONLY | O_APPEND);
    CHECK(fd >= 0 && write(fd, "567890", 6) == 6 && close(fd) == 0, "append");
    struct stat st_mod;
    CHECK(stat(mrel, &st_mod) == 0 && st_mod.st_size == 10, "modified size %lld != 10", (long long)st_mod.st_size);

    // Rename
    const char *mrel2 = "Interface/AddOns/Addon_00/dynamic2.lua";
    char mraw2[PATH_MAX];
    snprintf(mraw2, sizeof mraw2, "%s/%s", root, mrel2);
    CHECK(rename(mrel, mrel2) == 0, "sp_rename");
    check_same_stat("mut-after-rename-old", mraw, mrel);
    check_same_stat("mut-after-rename-new", mraw2, mrel2);

    // Unlink
    CHECK(unlink(mrel2) == 0, "sp_unlink");
    check_same_stat("mut-after-unlink", mraw2, mrel2);

    // fopen("w")
    FILE *f = fopen(mrel, "w");
    CHECK(f != NULL && fputs("abc", f) >= 0 && fclose(f) == 0, "sp_fopen");
    check_same_stat("mut-after-fopen", mraw, mrel);
    CHECK(unlink(mrel) == 0, "sp_unlink 2");

    // mkdir / rmdir
    const char *drel = "Interface/Icons";
    char draw[PATH_MAX];
    snprintf(draw, sizeof draw, "%s/%s", root, drel);
    CHECK(mkdir(drel, 0755) == 0, "sp_mkdir Icons");
    check_same_stat("mut-after-mkdir", draw, drel);
    CHECK(rmdir(drel) == 0, "sp_rmdir Icons");
    check_same_stat("mut-after-rmdir", draw, drel);
    printf("synchronous in-process mutations: ok\n");

    // 6. External mutations (raw_open/raw_unlink/chmod bypassing libspSystem, caught by EVFILT_VNODE).
    const char *erel = "Interface/AddOns/Addon_00/external.lua";
    char eraw[PATH_MAX];
    snprintf(eraw, sizeof eraw, "%s/%s", root, erel);
    check_same_stat("ext-before", eraw, erel);
    mkfile(eraw, "from-files-app");
    bool seen = false;
    for (int i = 0; i < 100; i++) {
        struct stat st;
        if (stat(erel, &st) == 0 && st.st_size == 14) { seen = true; break; }
        usleep(1000);
    }
    CHECK(seen, "external create seen via EVFILT_VNODE");
    CHECK(raw_unlink(eraw) == 0, "raw_unlink");
    seen = false;
    for (int i = 0; i < 100; i++) {
        struct stat st;
        errno = 0;
        if (stat(erel, &st) == -1 && errno == ENOENT) { seen = true; break; }
        usleep(1000);
    }
    CHECK(seen, "external unlink seen via EVFILT_VNODE");

    // chmod stripping +x must cause EACCES (not stale ENOENT)
    char noxdir[PATH_MAX];
    snprintf(noxdir, sizeof noxdir, "%s/Interface/AddOns/Addon_02", root);
    check_same_stat("chmod-prime", eraw, "Interface/AddOns/Addon_02/nope.lua");
    CHECK(chmod(noxdir, 0600) == 0, "chmod 0600");
    seen = false;
    for (int i = 0; i < 100; i++) {
        struct stat st;
        errno = 0;
        if (stat("Interface/AddOns/Addon_02/nope.lua", &st) == -1 && errno == EACCES) { seen = true; break; }
        usleep(1000);
    }
    CHECK(chmod(noxdir, 0755) == 0, "chmod 0755 restore");
    CHECK(seen, "chmod -x -> EACCES seen via EVFILT_VNODE");
    printf("external mutations & chmod via EVFILT_VNODE: ok\n");

    // 7. chdir away from root must NOT serve root's relative cache.
    CHECK(chdir("/tmp") == 0, "chdir /tmp");
    check_same_stat("chdir-away-rel", "/tmp/Interface/AddOns/Addon_00/file_00.lua", "Interface/AddOns/Addon_00/file_00.lua");
    check_same_stat("chdir-away-abs", mraw, mshim);  // abs still works
    CHECK(chdir(root) == 0, "chdir root back");
    check_same_stat("chdir-back-rel", mraw, mrel);
    printf("chdir isolation: ok\n");

    // 8. Multi-threaded stress test.
    stress_ctx ctx = {.root = root, .from_dir = from_dir, .stop = 0, .errors = 0};
    pthread_t th[4];
    for (int i = 0; i < 4; i++) pthread_create(&th[i], NULL, stress_reader, &ctx);
    for (int i = 0; i < 200; i++) {
        char p[PATH_MAX];
        snprintf(p, sizeof p, "Interface/AddOns/Addon_01/churn_%d.lua", i & 7);
        int cfd = open(p, O_CREAT | O_WRONLY | O_TRUNC, 0644);
        if (cfd >= 0) close(cfd);
        unlink(p);
    }
    atomic_store(&ctx.stop, 1);
    for (int i = 0; i < 4; i++) pthread_join(th[i], NULL);
    CHECK(atomic_load(&ctx.errors) == 0, "stress errors=%d", atomic_load(&ctx.errors));
    printf("multi-threaded stress: ok\n");

    return 0;
}

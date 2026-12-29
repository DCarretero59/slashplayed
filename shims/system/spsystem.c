// libspSystem: the client's libSystem on visionOS and iOS. Re-exports the real libSystem and adds what the
// client needs to rewrite its own code at startup under TXM: the shim services that through an alias
// mapping (research/jittest).
//
// The client looks up its memory functions for that rewrite with dlsym(RTLD_DEFAULT, ...). This dlsym:
// - returns NULL for pthread_jit_write_protect_np (no MAP_JIT here), so the client falls back to
//   mprotect and memcpy. The symbol is still exported, because the client also binds it directly.
// - hands out sp_mprotect and sp_memcpy, which turn that into the pattern proven on device: a debugger
//   prepares the client's __TEXT once (pages stay r-x, max rwx), the debugger detaches, and every write
//   goes through an RW alias made with vm_remap. __TEXT is never writable in place, which would kill
//   execute for good.
//
// The launcher's loader (apps/client/spguest.c, spguestlaunch.m) does the prepare, in one stop of the
// on-device JIT helper's before it copies __TEXT in, and names the client and its alias here
// (sp_set_client), so mprotects inside __TEXT just return 0 and memcpys into it go through the alias.
#include <dirent.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <execinfo.h>
#include <limits.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <os/log.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/ucontext.h>
#include <sys/mman.h>
#include <netdb.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/sysctl.h>
#include <sys/mount.h>
#include <sys/utsname.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <TargetConditionals.h>
#include <time.h>
#include <unistd.h>
#include "spnet_links.h"
#include "spnet_tune.h"
#include "spmemory.h"
#include "spalias.h"
#include "spcpucount.h"

#define PAGE 0x4000

extern void *sp_real_dlsym(void *handle, const char *sym);  // libspdl.dylib

static void vlog(const char *fmt, ...) {
    char line[12 + 512];
    memcpy(line, "[sp:System] ", 12);
    char *buf = line + 12;
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, 512, fmt, ap);
    va_end(ap);
    if (n < 0) n = 0;
    else if (n > 511) n = 511;
    os_log(OS_LOG_DEFAULT, "[sp:System] %{public}s", buf);
    write(2, line, 12 + (size_t)n);
}

// The client's __TEXT, and the RW alias it was copied in through. The client is the game's unchanged
// executable, which the launcher's loader maps itself (apps/client/spguest.c): dyld never lists it, so the
// loader says where it is (sp_set_client), with __TEXT already prepared by the on-device JIT helper.
// Its __TEXT, the alias, and writing through it: spalias.h.
static int tracing;  // SP_SYSTEM_TRACE=1

static void find_text(const struct mach_header *h, intptr_t slide) {
    const struct mach_header_64 *mh = (const void *)h;
    const struct load_command *lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        const struct segment_command_64 *seg = (const void *)lc;
        if (lc->cmd == LC_SEGMENT_64 && !strcmp(seg->segname, "__TEXT")) {
            text = seg->vmaddr + slide;
            text_len = seg->vmsize;
        }
    }
}

// For the other shims' caller offsets and client-caller checks.
__attribute__((visibility("default"))) uintptr_t sp_client_text(void) { return text; }
__attribute__((visibility("default"))) int sp_in_client(uintptr_t addr) { return in_text(addr, 1); }

static void ensure_redirect(void);

// Once the client has rewritten its code, its pages stop counting twice in the footprint (spa_release). "memory
// parts" lines say what that came to: once the client is loaded, after the rewrite, and right after the release.
// The client's thread only posts a semaphore; the rest is on a thread of its own, which then ends.
static dispatch_semaphore_t memory_marks;
static _Atomic bool rewrite_open;  // the client has a range of its __TEXT open for writing

static void memory_mark_log(const task_vm_info_data_t *vm, const char *when) {
    char line[448];
    spm_text(vm, when, line, sizeof line);
    vlog("%s\n", line);
}

static void *memory_marks_run(void *unused) {
    (void)unused;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);  // soon enough to be the start's figures
    task_vm_info_data_t vm;
    char when[64];
    if (spm_read(&vm)) {
        snprintf(when, sizeof when, "client loaded (%zu MB of code)", (size_t)text_len >> 20);
        memory_mark_log(&vm, when);
    }
    // The client rewrites a range at a time, one right after the other: the figures read at the last one's end
    // count, and it was the last when none follows for half a second. A client that rewrites nothing in a
    // minute gets no second line and keeps its alias as it is.
    bool have = false;
    for (;;) {
        if (!dispatch_semaphore_wait(memory_marks, dispatch_time(DISPATCH_TIME_NOW, have ? NSEC_PER_SEC / 2 : 60 * NSEC_PER_SEC)))
            have |= spm_read(&vm);
        else if (!atomic_load(&rewrite_open)) break;
    }
    if (!have) return NULL;
    memory_mark_log(&vm, "client's code rewritten");
    // By now the client has allocated more, so the release is told by the figures just before and after it.
    if (!spm_read(&vm)) return NULL;
    uint64_t footprint = vm.phys_footprint, internal = vm.internal, t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    bool released = spa_release();
    t = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t;
    if (!spm_read(&vm)) return NULL;
    char what[160];
    snprintf(what, sizeof what, "code's alias %s in %.1f ms (just before: footprint %llu, internal %llu)",
             released ? "released" : "NOT released", t / 1e6, spm_mb((int64_t)footprint), spm_mb((int64_t)internal));
    memory_mark_log(&vm, what);
    return NULL;
}

static void memory_marks_start(void) {
    if (memory_marks || !(memory_marks = dispatch_semaphore_create(0))) return;
    pthread_t t;
    if (!pthread_create(&t, NULL, memory_marks_run, NULL)) pthread_detach(t);
}

// The client, from the loader that maps it (apps/client/spguest.c), before its first call into a shim. Its
// __TEXT was prepared before the loader copied it in, and `alias` is the RW alias it copied through, so
// sp_mprotect has nothing to prepare and sp_memcpy writes there. Also initializes path/login redirection
// now (after the launcher has set $SP_SYSTEM_FLAVOR and $SP_LOGIN_FILE and before guest linking runs), so
// even a first lookup through openat/lstat/fstatat/faccessat or an early link failure sees the login state.
static const char *client_name;  // for crash reports, which list only dyld's images otherwise
__attribute__((visibility("default"))) void sp_set_client(const struct mach_header *h, intptr_t slide, const char *name,
                                                          uintptr_t alias) {
    find_text(h, slide);
    text_w = alias;
    client_name = name;
    vlog("client image %p (not dyld's), __TEXT %p+0x%lx, alias %p\n", (void *)h, (void *)text, text_len, (void *)alias);
    memory_marks_start();
    ensure_redirect();
}

// dladdr that also knows that client: dyld's dladdr has no image for its frames, so stall stacks, crash
// lines, and exception backtraces showed them as bare addresses. Named by its file, offset from its header
// (__TEXT's start), as dyld names a dlopened client (wow-<flavor>+0x...). The other shims link the real
// libSystem, so they look this up with dlsym and fall back to dladdr.
__attribute__((visibility("default"))) int sp_dladdr(const void *addr, Dl_info *info) {
    if (client_name && (uintptr_t)addr - text < text_len) {
        *info = (Dl_info){.dli_fname = client_name, .dli_fbase = (void *)text};
        return 1;
    }
    return dladdr(addr, info);
}

static int traced(void) {
    struct kinfo_proc kp;
    size_t len = sizeof kp;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    return sysctl(mib, 4, &kp, &len, NULL, 0) == 0 && (kp.kp_proc.p_flag & P_TRACED);
}

static unsigned long long fnv(const void *p, size_t len) {
    uint64_t h = 0xcbf29ce484222325;
    for (const uint64_t *q = p, *e = (const void *)((const char *)p + (len & ~7ul)); q < e; q++)
        h = (h ^ *q) * 0x100000001b3;
    return h;
}

// Handed out by dlsym as "mprotect".
static int sp_mprotect(void *addr, size_t len, int prot) {
    if (!in_text((uintptr_t)addr, len)) return mprotect(addr, len, prot);
    // No alias: the loader didn't name the client (sp_set_client), so there's nothing to write through.
    if (prot & PROT_WRITE && !text_w) {
        vlog("mprotect(%p, 0x%zx) for writing in __TEXT, but no alias: refused\n", addr, len);
        errno = EACCES;
        return -1;
    }
    // __TEXT stays r-x; writes go through the alias (sp_memcpy).
    vlog("mprotect(%p, 0x%zx, %c%c%c) in __TEXT: no-op\n", addr, len, prot & PROT_READ ? 'r' : '-',
         prot & PROT_WRITE ? 'w' : '-', prot & PROT_EXEC ? 'x' : '-');
    // SP_SYSTEM_CHECKSUM=1: FNV-1a of each range as it's finished, to compare runs.
    if (!(prot & PROT_WRITE) && len > PAGE && getenv("SP_SYSTEM_CHECKSUM")) {
        vlog("checksum %p+0x%zx = %016llx (first page %016llx, rest %016llx)\n", addr, len, fnv(addr, len),
             fnv(addr, PAGE), fnv((char *)addr + PAGE, len - PAGE));
    }
    bool open = prot & PROT_WRITE;
    if (atomic_exchange(&rewrite_open, open) && !open && memory_marks) dispatch_semaphore_signal(memory_marks);
    return 0;
}

// Handed out by dlsym as "memcpy". Writes into __TEXT go to the same offset in the alias.
static void *sp_memcpy(void *dst, const void *src, size_t n) {
    return spa_write(dst, src, n) ? dst : memcpy(dst, src, n);
}

// The client binds this directly; dlsym hides it. There's no MAP_JIT memory to toggle on visionOS.
void pthread_jit_write_protect_np(int enabled) {
    static int logged;
    if (!logged++) vlog("pthread_jit_write_protect_np(%d) called directly: ignored\n", enabled);
}

// Caveat: the real dlsym sees libspdl as its caller, so RTLD_SELF and RTLD_NEXT would resolve
// relative to libspdl. The client only uses RTLD_DEFAULT and real handles.
void *dlsym(void *handle, const char *sym) {
    if (tracing && sym)
        vlog("+0x%lx dlsym(%s, \"%s\")\n", (uintptr_t)__builtin_return_address(0) - text,
             handle == RTLD_DEFAULT ? "RTLD_DEFAULT" : "handle", sym);
    if (handle == RTLD_DEFAULT) {
        if (!strcmp(sym, "pthread_jit_write_protect_np")) return NULL;
        if (!strcmp(sym, "mprotect")) return (void *)sp_mprotect;
        if (!strcmp(sym, "memcpy")) return (void *)sp_memcpy;
    }
    void *r = sp_real_dlsym(handle, sym);
    if (tracing && sym && !r) vlog("+0x%lx dlsym(\"%s\") -> NULL\n", (uintptr_t)__builtin_return_address(0) - text, sym);
    return r;
}

// ---- Path redirection, and SP_SYSTEM_TRACE=1: log the client's path and file calls and how it exits,
// with the caller's offset in the main executable. The wrappers forward to the real functions,
// looked up by handle: a call to open() from in here would bind to the wrapper itself.

static void *real(const char *name) {
    static const char *paths[] = {"/usr/lib/system/libsystem_kernel.dylib", "/usr/lib/system/libsystem_c.dylib",
                                  "/usr/lib/system/libdyld.dylib", "/usr/lib/system/libsystem_info.dylib",
                                  "/usr/lib/system/libsystem_platform.dylib"};
    static void *libs[5];
    for (int i = 0; i < 5; i++) {
        if (!libs[i]) libs[i] = dlopen(paths[i], RTLD_NOLOAD | RTLD_LAZY);
        void *p = libs[i] ? sp_real_dlsym(libs[i], name) : NULL;
        if (p) return p;
    }
    __builtin_trap();
}

#define REAL(type, name) \
    static __typeof__(type) fn; \
    if (!fn) fn = (type)real(name)
#define CALLER ((uintptr_t)__builtin_return_address(0) - text)
// Logs one call; keeps errno intact for the caller.
#define TRACE(fmt, ...) \
    do { \
        if (tracing) { \
            int e_ = errno; \
            vlog("+0x%lx " fmt "\n", CALLER, __VA_ARGS__); \
            errno = e_; \
        } \
    } while (0)
#define ERR(failed) ((failed) ? strerror(errno) : "ok")

// The client's install root (Logs/, WTF/, .flavor.info ...) is the parent of its executable's
// directory, and the game data is beside it, in ../.build.info and ../Data. On visionOS the root is
// the read-only bundle container, so paths under it, except inside the bundle itself, are rewritten
// to $SP_SYSTEM_ROOT, by default the app's Documents/<flavor folder> (visible in Files through
// UIFileSharingEnabled), which puts the data in Documents/. The folder (_classic_era_, _anniversary_)
// is $SP_SYSTEM_FLAVOR, set by the flavor launcher (apps/client/launcher.m) before it loads the
// client. That includes chdir, so relative paths follow. The Mac redirects only if SP_SYSTEM_ROOT is
// set. Only the client's own libSystem calls are redirected, not Foundation's.
static char from[PATH_MAX], bundle[PATH_MAX], to[PATH_MAX];
static size_t from_len, bundle_len;

static void login_setup(void);
static const char *login_target(void);
static void atexit_register_login(void);

static void init_redirect(void) {
    const char *env = getenv("SP_SYSTEM_ROOT");
#if TARGET_OS_OSX
    if (!env) return;
#endif
    uint32_t len = sizeof bundle;
    if (((int (*)(char *, uint32_t *))real("_NSGetExecutablePath"))(bundle, &len)) return;
    char *slash = strrchr(bundle, '/');
    if (!slash) return;
    *slash = 0;
    bundle_len = strlen(bundle);
    if (env) strlcpy(to, env, sizeof to);
    else {
        const char *flavor = getenv("SP_SYSTEM_FLAVOR");
        snprintf(to, sizeof to, "%s/Documents/%s", getenv("HOME"), flavor ? flavor : "_classic_era_");
    }
    ((int (*)(const char *, mode_t))real("mkdir"))(to, 0777);
    strlcpy(from, bundle, sizeof from);
    if (!(slash = strrchr(from, '/'))) return;
    *slash = 0;
    from_len = strlen(from);
    vlog("redirecting %s/* (except %s) to %s\n", from, bundle, to);
    login_setup();
}

static _Atomic int redirect_ready = 0;

static void ensure_redirect(void) {
    if (__builtin_expect(atomic_load_explicit(&redirect_ready, memory_order_acquire) != 0, 1)) return;
    static dispatch_once_t once;
    dispatch_once_f(&once, NULL, (void (*)(void *))init_redirect);
    atomic_store_explicit(&redirect_ready, 1, memory_order_release);
}

// Registers the process-exit scrub once: when launched via spguest, armed explicitly by sp_login_arm_exit()
// strictly after every guest C++ static initializer finishes (before main) so LIFO atexit runs before
// guest static-initializer destructors (and exit/_exit hooks also scrub before any atexit handler runs);
// when used standalone without sp_set_client, armed on first redirected call.
static void ensure_login_atexit(void) {
    if (!login_target()[0]) return;
    static dispatch_once_t once;
    dispatch_once_f(&once, NULL, (void (*)(void *))atexit_register_login);
}

// Called by spguest_run right after the guest's C++ static initializers complete and before main(), so
// login_at_exit is guaranteed to register strictly after any destructor registered during initialization.
__attribute__((visibility("default"))) void sp_login_arm_exit(void) {
    ensure_redirect();
    ensure_login_atexit();
}

static const char *redirect(const char *p, char *buf) {
    ensure_redirect();
    if (!client_name) ensure_login_atexit();
    if (!from_len || !p || strncmp(p, from, from_len) || (p[from_len] && p[from_len] != '/')) return p;
    if (!strncmp(p, bundle, bundle_len) && (!p[bundle_len] || p[bundle_len] == '/')) return p;
    snprintf(buf, PATH_MAX, "%s%s", to, p + from_len);
    return buf;
}

#if !TARGET_OS_OSX
// A stand-in for the Blizzard Agent. With -launcherlogin the client reads the Agent's port from
// /Users/Shared/Battle.net/Agent/Agent.dat (on visionOS the prefix comes out empty) and polls
// GET /agent on 127.0.0.1 about once a second. The real Agent answers every poll from the client
// with 401 and an empty body, and the client logs in anyway; with no Agent
// it never tries. So the first open of Agent.dat starts a loopback listener that gives the same
// answer, and the open gets a file in the container holding its port.
#define AGENT_DAT "/Battle.net/Agent/Agent.dat"
static char agent_dat[PATH_MAX];

static void *agent_serve(void *arg) {
    pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);
    int ls = (int)(intptr_t)arg;
    ssize_t (*rd)(int, void *, size_t) = real("read");
    ssize_t (*wr)(int, const void *, size_t) = real("write");
    int (*cl)(int) = real("close");
    int (*sso)(int, int, int, const void *, socklen_t) = real("setsockopt");
    for (unsigned n = 0;; n++) {
        int c = accept(ls, NULL, NULL);
        if (c < 0) {
            if (errno != EINTR) usleep(10000);
            continue;
        }
#ifdef SO_NOSIGPIPE
        int nosig = 1;
        if (sso) sso(c, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof nosig);
#endif
        char req[2048];
        ssize_t len = rd(c, req, sizeof req - 1);
        if (len > 0 && n < 3) {  // the request line, for the first few
            req[len] = 0;
            req[strcspn(req, "\r\n")] = 0;
            vlog("agent: %s -> 401\n", req);
        }
        // Byte for byte what the Mac's Agent sends (104 B): 401 with a Date header.
        char reply[160], date[64];
        time_t now = time(NULL);
        struct tm tm;
        strftime(date, sizeof date, "%a, %d %b %Y %H:%M:%S GMT", gmtime_r(&now, &tm));
        int rl = snprintf(reply, sizeof reply,
                          "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nDate: %s\r\nConnection: close\r\n\r\n", date);
        wr(c, reply, rl);
        cl(c);
    }
    return NULL;
}

static void agent_start(void *unused) {
    int ls = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in sa = {.sin_len = sizeof sa, .sin_family = AF_INET,
                             .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t sl = sizeof sa;
    if (ls < 0 || bind(ls, (struct sockaddr *)&sa, sizeof sa) || listen(ls, 8) ||
        getsockname(ls, (struct sockaddr *)&sa, &sl)) {
        vlog("agent: listen failed: %s\n", strerror(errno));
        return;
    }
    snprintf(agent_dat, sizeof agent_dat, "%s/tmp/Agent.dat", getenv("HOME"));
    FILE *(*fo)(const char *, const char *) = real("fopen");
    FILE *f = fo(agent_dat, "w");
    if (!f) {
        vlog("agent: can't write %s: %s\n", agent_dat, strerror(errno));
        agent_dat[0] = 0;
        return;
    }
    fprintf(f, "%u", ntohs(sa.sin_port));
    fclose(f);
    pthread_t t;
    pthread_create(&t, NULL, agent_serve, (void *)(intptr_t)ls);
    pthread_detach(t);
    vlog("agent: stand-in on 127.0.0.1:%u\n", ntohs(sa.sin_port));
}

static const char *agent_redirect(const char *p) {
    if (strcmp(p, AGENT_DAT)) return p;
    static dispatch_once_t once;
    dispatch_once_f(&once, NULL, agent_start);
    return agent_dat[0] ? agent_dat : p;
}
#endif

// login.txt (apps/client/splogin.m): the launcher writes it just before the client loads, with the
// Battle.net email and password, and the client never deletes it. On device, splogin.m writes it outside
// file-shared Documents/ (in Library/splogin/<flavor>/login.txt, protected and backup-excluded) and passes
// its path in $SP_LOGIN_FILE; the shim redirects the client's read-only lookups of <install root>/login.txt
// there and zeroes/unlinks it at whichever comes first: the client's close of it (the same second it read
// it), or the process's exit. The exit matters because a client that quits before it reads the file (a
// damaged install's dialog, exit 255 a few seconds in) never opens it, and each such launch used to leave
// one behind. Only the install root's login.txt, found by the open file's path, so a relative open after
// chdir counts too. Its contents are never read here, and nothing about them (not even the size) is logged.
// A signal or SIGKILL ends the process with no exit to hook: the launcher deletes any leftover, every
// game's, at its next start (sp_login_clear).
//
// Once deleted, each time the client looks for it again is logged too (opens, failed ones included, and
// stat, lstat, access, fstatat, and faccessat whatever they answer): the client was seen to open it once
// per launch, but only on logins without a captcha, and a captcha that fails even when answered right
// (BLZ51914400) is what an emptied file gave (docs/research.md). Only the call, how long after the delete,
// and its result.
static char login_txt[PATH_MAX];   // the real path of <install root>/login.txt, once redirecting
static char login_real[PATH_MAX];  // private backing path ($SP_LOGIN_FILE), when kept outside Documents/
static _Atomic int login_fd = -1;
static FILE *_Atomic login_file;
static _Atomic uint64_t login_deleted_at;  // CLOCK_UPTIME_RAW ns of the shim's delete; 0 before it
// 0 = idle/retryable, 1 = scrub in progress, 2 = scrubbed (or ENOENT). Normal callers wait while 1 so an
// exit()/_exit() on another thread can't terminate the process before zeroing and unlinking finish.
static _Atomic int login_state = 0;
// The real calls the delete makes, looked up while the shim learns the install root, not at the delete:
// the crash path (crash_end) runs it with every other thread suspended, maybe one inside dyld holding its
// lock, which a lookup (dlopen, dlsym) would wait on forever. fstat and fsync aren't wrapped here, so they
// bind straight to libSystem.
static int (*login_open)(const char *, int, ...);
static ssize_t (*login_write)(int, const void *, size_t);
static int (*login_close)(int);
static int (*login_unlink)(const char *);
static char *(*login_realpath)(const char *, char *);

static void login_at_exit(void);
static void atexit_register_login(void) { atexit(login_at_exit); }

static const char *login_target(void) { return login_real[0] ? login_real : login_txt; }

// From init_redirect, once (called by sp_set_client right after the launcher wrote login.txt and set
// $SP_SYSTEM_FLAVOR / $SP_LOGIN_FILE, before guest linking). The exit hook itself is registered separately
// once guest static initializers finish (sp_login_arm_exit from spguest_run, or on first redirected call if
// called standalone) so LIFO atexit runs before client C++ destructors; post-write link failures before
// main are scrubbed directly by the launcher (launcher.m).
static void login_setup(void) {
    char root[PATH_MAX];
    login_realpath = real("realpath$DARWIN_EXTSN");
    if (!login_realpath(to, root)) return;
    login_open = real("open");
    login_write = real("write");
    login_close = real("close");
    login_unlink = real("unlink");
    snprintf(login_txt, sizeof login_txt, "%s/login.txt", root);
    const char *priv = getenv("SP_LOGIN_FILE");
    if (priv && priv[0]) {
        // Resolve the parent directory so /var -> /private/var matches F_GETPATH, while preserving the final
        // component unchanged so O_NOFOLLOW still refuses a final-component symlink.
        const char *slash = strrchr(priv, '/');
        if (slash && slash > priv && (size_t)(slash - priv) < PATH_MAX) {
            char dir[PATH_MAX], real_dir[PATH_MAX];
            size_t dlen = (size_t)(slash - priv);
            memcpy(dir, priv, dlen);
            dir[dlen] = 0;
            if (login_realpath(dir, real_dir))
                snprintf(login_real, sizeof login_real, "%s/%s", real_dir, slash + 1);
            else
                strlcpy(login_real, priv, sizeof login_real);
        } else {
            strlcpy(login_real, priv, sizeof login_real);
        }
    }
}

// Async-signal-safe zero + fsync + unlink of `target`. Sets *unlinked = 1 when the entry was removed (or
// already absent). Returns 0 only when overwrite (if regular), fsync, and unlink all succeeded; otherwise
// returns an errno (ENOENT if absent, or the overwrite/fsync/unlink failure errno).
static int login_scrub_do(const char *target, int *unlinked) {
    int wipe_err = 0;
    int fd = login_open(target, O_WRONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) != 0) {
            wipe_err = errno ? errno : EIO;
        } else if (S_ISREG(st.st_mode)) {
            if (st.st_size < 0 || st.st_size > (1 << 16)) {
                wipe_err = EFBIG;
            } else if (st.st_size > 0) {
                char zeros[1024] = {0};
                for (off_t left = st.st_size; left > 0;) {
                    size_t chunk = left < (off_t)sizeof zeros ? (size_t)left : sizeof zeros;
                    ssize_t w = login_write(fd, zeros, chunk);
                    if (w < 0 && errno == EINTR) continue;
                    if (w <= 0) { wipe_err = (w < 0 && errno) ? errno : EIO; break; }
                    left -= w;
                }
                if (fsync(fd) != 0 && !wipe_err) wipe_err = errno ? errno : EIO;
            }
        }
        login_close(fd);
    } else if (errno != ENOENT && errno != ELOOP) {
        wipe_err = errno;
    }
    if (login_unlink(target) == 0) {
        login_deleted_at = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);  // a commpage read: fine in crash_end
        if (unlinked) *unlinked = 1;
        return wipe_err;
    }
    int uerr = errno;
    if (uerr == ENOENT && unlinked) *unlinked = 1;
    return uerr;
}

// Zeroes and deletes login.txt. 0 when this call cleanly zeroed and deleted it; an errno when overwrite,
// fsync, or unlink failed (ENOENT: there was none: a launch with a relayed token writes none); -1 when
// there's nothing to do (not redirecting, or already deleted). When `crashing` is non-zero (crash_end,
// where other threads may be suspended mid-scrub), never waits on another thread and runs the
// async-signal-safe scrub directly.
static int login_scrub(int crashing) {
    const char *target = login_target();
    if (!target[0]) return -1;
    if (crashing) {
        if (atomic_load(&login_state) == 2) return -1;
        int unlinked = 0;
        int e = login_scrub_do(target, &unlinked);
        if (unlinked) atomic_store(&login_state, 2);
        return e;
    }
    for (int waits = 0; waits < 2000; waits++) {
        int expected = 0;
        if (atomic_compare_exchange_strong(&login_state, &expected, 1)) {
            int unlinked = 0;
            int e = login_scrub_do(target, &unlinked);
            atomic_store(&login_state, unlinked ? 2 : 0);
            return e;
        }
        if (expected == 2) return -1;
        // Another thread is scrubbing now; wait for it to finish before returning (e.g. to _exit()).
        struct timespec ts = {.tv_sec = 0, .tv_nsec = 1000000};
        nanosleep(&ts, NULL);
    }
    // Bounded wait expired (another thread stalled mid-scrub); scrub directly so exit never leaves the file.
    int unlinked = 0;
    int e = login_scrub_do(target, &unlinked);
    if (unlinked) atomic_store(&login_state, 2);
    return e;
}

static int is_login(const char *path, int fd) {
    const char *target = login_target();
    if (fd < 0 || !path || !target[0]) return 0;  // login_txt/login_real: set by redirect(), which the caller ran
    const char *base = strrchr(path, '/');
    if (strcmp(base ? base + 1 : path, "login.txt")) return 0;
    char p[PATH_MAX];
    return ((int (*)(int, int, ...))real("fcntl"))(fd, F_GETPATH, p) == 0 && !strcmp(p, target);
}

static double login_since_delete(void) {
    return (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - login_deleted_at) / 1e9;
}

static void login_opened(const char *how) {
    if (login_deleted_at) vlog("login.txt: the client opened it again (%s), %.1f s after the delete\n", how, login_since_delete());
    else vlog("login.txt: the client opened it (%s)\n", how);
}

// Whether `path`, relative to `dirfd` as the *at calls take it, names the install root's login.txt. The
// file may be gone or redirected to Library/, so its folder is resolved instead, which a relative path
// after chdir needs too.
static int login_names(int dirfd, const char *path) {
    if (!login_txt[0] || !path) return 0;
    const char *base = strrchr(path, '/');
    if (strcmp(base ? base + 1 : path, "login.txt")) return 0;
    char dir[PATH_MAX], real_dir[PATH_MAX], p[PATH_MAX];
    size_t len = 0, n = base ? (size_t)(base - path) : 0;
    if (path[0] != '/' && dirfd != AT_FDCWD) {
        if (((int (*)(int, int, ...))real("fcntl"))(dirfd, F_GETPATH, dir)) return 0;
        len = strlen(dir);
        dir[len++] = '/';
    }
    if (len + n + 2 > sizeof dir) return 0;
    memcpy(dir + len, path, n);
    len += n;
    if (!n) dir[len++] = base ? '/' : '.';  // "/login.txt" or "login.txt"
    dir[len] = 0;
    return login_realpath(dir, real_dir) && snprintf(p, sizeof p, "%s/login.txt", real_dir) > 0 && !strcmp(p, login_txt);
}

// After the delete, each time the client looks for the file again: a failed open or fopen (a successful
// one is login_opened's), and stat, lstat, access, fstatat, and faccessat whatever they answer, so a repro
// with none of these lines shows the client never looked. `found`: the call succeeded; `e`: its errno, which
// the caller has again afterwards. The first 20 only, should the client poll for it.
static void login_again(int dirfd, const char *path, const char *how, int found, int e) {
    if (login_deleted_at && path && login_names(dirfd, path)) {
        static _Atomic int logged;
        int k = logged++;
        if (k < 20 && found)
            vlog("login.txt: the client looked for it again (%s), %.1f s after the delete: there\n", how,
                 login_since_delete());
        else if (k < 20)
            vlog("login.txt: the client looked for it again (%s), %.1f s after the delete: %s (errno %d)\n", how,
                 login_since_delete(), strerror(e), e);
        else if (k == 20)
            vlog("login.txt: the client keeps looking for it; no more of those logged\n");
    }
    errno = e;
}

static void login_closed(void) {
    int e = login_scrub(0);
    if (e == 0) vlog("login.txt: the client closed it; deleted\n");
    else if (e > 0 && e != ENOENT) vlog("login.txt: the client closed it; couldn't delete it: %s\n", strerror(e));
}

// At the client's exit, _exit, or _Exit (EXIT_CALL), and at any exit of the process (atexit). Silent when
// there was nothing to delete, the usual case: the close got there first.
static void login_exiting(const char *how) {
    int e = login_scrub(0);
    if (e == 0) vlog("login.txt: still there at %s; deleted\n", how);
    else if (e > 0 && e != ENOENT) vlog("login.txt: still there at %s; couldn't delete it: %s\n", how, strerror(e));
}

static void login_at_exit(void) { login_exiting("the process's exit"); }

int sp_open(const char *path, int flags, ...) __asm__("_open");
int sp_open(const char *path, int flags, ...) {
    REAL(int (*)(const char *, int, ...), "open");
    int mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = va_arg(ap, int);
        va_end(ap);
    }
    char b[PATH_MAX];
    path = redirect(path, b);
#if !TARGET_OS_OSX
    if (path) path = agent_redirect(path);
#endif
    const char *actual = path;
    int readonly = (flags & O_ACCMODE) == O_RDONLY && !(flags & (O_CREAT | O_TRUNC));
    if (readonly && login_real[0] && login_names(AT_FDCWD, path)) actual = login_real;
    int r = fn(actual, flags, mode);
    TRACE("open(\"%s\", 0x%x) = %d %s", path, flags, r, ERR(r < 0));
    if (is_login(actual, r)) {
        login_fd = r;
        login_opened("open");
    } else if (r < 0) {
        login_again(AT_FDCWD, path, "open", 0, errno);
    }
    return r;
}

int sp_openat(int dirfd, const char *path, int flags, ...) __asm__("_openat");
int sp_openat(int dirfd, const char *path, int flags, ...) {
    REAL(int (*)(int, const char *, int, ...), "openat");
    int mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = va_arg(ap, int);
        va_end(ap);
    }
    int use_dirfd = dirfd;
    const char *actual = path;
    char b[PATH_MAX];
    int ready = atomic_load_explicit(&redirect_ready, memory_order_acquire);
    if (!ready && (getenv("SP_SYSTEM_FLAVOR") || getenv("SP_SYSTEM_ROOT"))) {
        ensure_redirect();
        ready = 1;
    }
    if (ready && !client_name) ensure_login_atexit();
    const char *rp = (ready && login_txt[0] && path) ? redirect(path, b) : path;
    int readonly = (flags & O_ACCMODE) == O_RDONLY && !(flags & (O_CREAT | O_TRUNC));
    if (ready && readonly && login_real[0] && login_names(dirfd, rp)) {
        use_dirfd = AT_FDCWD;
        actual = login_real;
    }
    int r = fn(use_dirfd, actual, flags, mode);
    if (is_login(actual, r)) {
        login_fd = r;
        login_opened("openat");
    } else if (r < 0 && login_deleted_at && path) {
        int e = errno;
        login_again(dirfd, redirect(path, b), "openat", 0, e);
    }
    return r;
}

#define FOPEN(cname, sym) \
    FILE *cname(const char *path, const char *mode) __asm__("_" sym); \
    FILE *cname(const char *path, const char *mode) { \
        REAL(FILE * (*)(const char *, const char *), sym); \
        char b[PATH_MAX]; \
        path = redirect(path, b); \
        const char *actual = path; \
        if (login_real[0] && mode && mode[0] == 'r' && !strchr(mode, '+') && login_names(AT_FDCWD, path)) \
            actual = login_real; \
        FILE *r = fn(actual, mode); \
        TRACE("fopen(\"%s\", \"%s\") = %p %s", path, mode, r, ERR(!r)); \
        if (r && is_login(actual, fileno(r))) { \
            login_file = r; \
            login_opened("fopen"); \
        } else if (!r) { \
            login_again(AT_FDCWD, path, "fopen", 0, errno); \
        } \
        return r; \
    }
FOPEN(sp_fopen, "fopen")
FOPEN(sp_fopen_ext, "fopen$DARWIN_EXTSN")

int sp_fclose(FILE *f) __asm__("_fclose");
int sp_fclose(FILE *f) {
    REAL(int (*)(FILE *), "fclose");
    FILE *login = f;
    int was = f && atomic_compare_exchange_strong(&login_file, &login, NULL);
    int r = fn(f);
    if (was) login_closed();
    return r;
}

// Calls taking one path and returning int. LOOKS: 1 for a read-only call that looks for a file (redirects
// login.txt to $SP_LOGIN_FILE and logs login_again); ARGS: the parameters after the path; CALL: those names.
#define PATH_CALL(name, LOOKS, ARGS, CALL, fmt, ...) \
    int sp_##name(const char *p ARGS) __asm__("_" #name); \
    int sp_##name(const char *p ARGS) { \
        REAL(int (*)(const char *p ARGS), #name); \
        char b[PATH_MAX]; \
        p = redirect(p, b); \
        const char *actual = (LOOKS && login_real[0] && login_names(AT_FDCWD, p)) ? login_real : p; \
        int r = fn(actual CALL); \
        TRACE(#name "(\"%s\"" fmt ") = %d %s", p, ##__VA_ARGS__, r, ERR(r < 0)); \
        if (LOOKS) login_again(AT_FDCWD, p, #name, r == 0, errno); \
        return r; \
    }
#define COMMA ,
PATH_CALL(mkdir, 0, COMMA mode_t m, COMMA m, ", 0%o", m)
PATH_CALL(stat, 1, COMMA struct stat *st, COMMA st, "")
PATH_CALL(access, 1, COMMA int m, COMMA m, ", %d", m)
PATH_CALL(chdir, 0, , , "")
PATH_CALL(unlink, 0, , , "")
PATH_CALL(rmdir, 0, , , "")

// lstat passes through unredirected for non-login paths (preserving original behavior), redirecting only
// login.txt when $SP_LOGIN_FILE is active and logging login_again after deletion.
int sp_lstat(const char *p, struct stat *st) __asm__("_lstat");
int sp_lstat(const char *p, struct stat *st) {
    REAL(int (*)(const char *, struct stat *), "lstat");
    const char *actual = p;
    char b[PATH_MAX];
    int ready = atomic_load_explicit(&redirect_ready, memory_order_acquire);
    if (!ready && (getenv("SP_SYSTEM_FLAVOR") || getenv("SP_SYSTEM_ROOT"))) {
        ensure_redirect();
        ready = 1;
    }
    if (ready && !client_name) ensure_login_atexit();
    if (ready && login_real[0] && p && login_names(AT_FDCWD, redirect(p, b))) actual = login_real;
    int r = fn(actual, st);
    if (login_deleted_at && p) {
        int e = errno;
        login_again(AT_FDCWD, redirect(p, b), "lstat", r == 0, e);
    }
    return r;
}

// fstatat and faccessat pass through unredirected except for login.txt (when $SP_LOGIN_FILE is active) and
// login_again after the delete: initializes redirection only once the launcher has set the flavor/root.
#define AT_CALL(name, ARGS, CALL) \
    int sp_##name(int fd, const char *p ARGS, int flag) __asm__("_" #name); \
    int sp_##name(int fd, const char *p ARGS, int flag) { \
        REAL(int (*)(int, const char *p ARGS, int), #name); \
        int use_fd = fd; \
        const char *actual = p; \
        char b[PATH_MAX]; \
        int ready = atomic_load_explicit(&redirect_ready, memory_order_acquire); \
        if (!ready && (getenv("SP_SYSTEM_FLAVOR") || getenv("SP_SYSTEM_ROOT"))) { \
            ensure_redirect(); \
            ready = 1; \
        } \
        if (ready && !client_name) ensure_login_atexit(); \
        if (ready && login_real[0] && p && login_names(fd, redirect(p, b))) { \
            use_fd = AT_FDCWD; \
            actual = login_real; \
        } \
        int r = fn(use_fd, actual CALL, flag); \
        if (login_deleted_at && p) { \
            int e = errno; \
            login_again(fd, redirect(p, b), #name, r == 0, e); \
        } \
        return r; \
    }
AT_CALL(fstatat, COMMA struct stat *st, COMMA st)
AT_CALL(faccessat, COMMA int m, COMMA m)

int sp_rename(const char *a, const char *b) __asm__("_rename");
int sp_rename(const char *a, const char *b) {
    REAL(int (*)(const char *, const char *), "rename");
    char ba[PATH_MAX], bb[PATH_MAX];
    a = redirect(a, ba);
    b = redirect(b, bb);
    int r = fn(a, b);
    TRACE("rename(\"%s\", \"%s\") = %d %s", a, b, r, ERR(r < 0));
    return r;
}

DIR *sp_opendir(const char *path) __asm__("_opendir");
DIR *sp_opendir(const char *path) {
    REAL(DIR * (*)(const char *), "opendir");
    char b[PATH_MAX];
    path = redirect(path, b);
    DIR *r = fn(path);
    TRACE("opendir(\"%s\") = %p %s", path, r, ERR(!r));
    return r;
}

char *sp_getcwd(char *buf, size_t len) __asm__("_getcwd");
char *sp_getcwd(char *buf, size_t len) {
    REAL(char *(*)(char *, size_t), "getcwd");
    char *r = fn(buf, len);
    TRACE("getcwd() = \"%s\"", r ? r : "(null)");
    return r;
}

char *sp_realpath(const char *path, char *out) __asm__("_realpath$DARWIN_EXTSN");
char *sp_realpath(const char *path, char *out) {
    REAL(char *(*)(const char *, char *), "realpath$DARWIN_EXTSN");
    char b[PATH_MAX];
    path = redirect(path, b);
    const char *actual = (login_real[0] && login_names(AT_FDCWD, path)) ? login_real : path;
    char *r = fn(actual, out);
    TRACE("realpath(\"%s\") = \"%s\" %s", path, r ? r : "(null)", ERR(!r));
    return r;
}

int sp_NSGetExecutablePath(char *buf, uint32_t *len) __asm__("__NSGetExecutablePath");
int sp_NSGetExecutablePath(char *buf, uint32_t *len) {
    REAL(int (*)(char *, uint32_t *), "_NSGetExecutablePath");
    int r = fn(buf, len);
    TRACE("_NSGetExecutablePath() = %d \"%s\"", r, r ? "" : buf);
    return r;
}

// POSIX shared memory: the visionOS sandbox refuses shm_open (EPERM). The client only shares these
// regions with itself (ftruncate + mmap MAP_SHARED), which a regular file supports just as well, so
// on EPERM the name becomes a file in $TMPDIR/spshm/ (the app's tmp/ on visionOS).
static const char *shm_path(const char *name, char *buf) {
    snprintf(buf, PATH_MAX, "%s/spshm", getenv("TMPDIR") ?: "/tmp");
    REAL(int (*)(const char *, mode_t), "mkdir");
    fn(buf, 0700);
    size_t n = strlen(buf);
    snprintf(buf + n, PATH_MAX - n, "/%s", name + (*name == '/'));
    for (char *c = buf + n + 1; *c; c++)
        if (*c == '/') *c = '_';
    return buf;
}

int sp_shm_open(const char *name, int flags, ...) __asm__("_shm_open");
int sp_shm_open(const char *name, int flags, ...) {
    REAL(int (*)(const char *, int, ...), "shm_open");
    int mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = va_arg(ap, int);
        va_end(ap);
    }
    int r = fn(name, flags, mode);
    if (r < 0 && errno == EPERM) {
        int (*open_fn)(const char *, int, ...) = real("open");
        char path[PATH_MAX];
        r = open_fn(shm_path(name, path), flags | O_CLOEXEC, mode);
        TRACE("shm_open(\"%s\", 0x%x, 0%o) = %d %s (EPERM; file %s)", name, flags, mode, r, ERR(r < 0), path);
        return r;
    }
    TRACE("shm_open(\"%s\", 0x%x, 0%o) = %d %s", name, flags, mode, r, ERR(r < 0));
    return r;
}

int sp_shm_unlink(const char *name) __asm__("_shm_unlink");
int sp_shm_unlink(const char *name) {
    REAL(int (*)(const char *), "shm_unlink");
    int r = fn(name);
    if (r < 0) {  // EPERM, or ENOENT because shm_open made a file instead
        int (*unlink_fn)(const char *) = real("unlink");
        char path[PATH_MAX];
        int e = errno;
        if (!unlink_fn(shm_path(name, path))) r = 0;
        else errno = e;
    }
    TRACE("shm_unlink(\"%s\") = %d %s", name, r, ERR(r < 0));
    return r;
}

int sp_ftruncate(int fd, off_t len) __asm__("_ftruncate");
int sp_ftruncate(int fd, off_t len) {
    REAL(int (*)(int, off_t), "ftruncate");
    int r = fn(fd, len);
    TRACE("ftruncate(%d, %lld) = %d %s", fd, (long long)len, r, ERR(r < 0));
    return r;
}

int sp_flock(int fd, int op) __asm__("_flock");
int sp_flock(int fd, int op) {
    REAL(int (*)(int, int), "flock");
    int r = fn(fd, op);
    TRACE("flock(%d, 0x%x) = %d %s", fd, op, r, ERR(r < 0));
    return r;
}

// The client's own mmap calls (its startup code rewrite gets the real one from dlsym). Only file-backed and
// shared mappings are logged.
void *sp_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) __asm__("_mmap");
void *sp_mmap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    REAL(void *(*)(void *, size_t, int, int, int, off_t), "mmap");
    void *r = fn(addr, len, prot, flags, fd, off);
    if (fd >= 0 || flags & MAP_SHARED)
        TRACE("mmap(%p, 0x%zx, %d, 0x%x, %d, 0x%llx) = %p %s", addr, len, prot, flags, fd, (long long)off, r,
              ERR(r == MAP_FAILED));
    return r;
}

// msync: the client syncs its game data index (the key mapping of Data/data) in 4 KB ranges, and a range
// that doesn't start on a 16 KB page is refused (EINVAL) on every Apple silicon system, the Mac included.
// The Mac's complete store rarely needs it (Tact.log's "Failed to synchronize KMT data" a few dozen times a
// session); a device streaming into an empty store syncs constantly, every sync failed, and Retail on an
// iPhone never got past its download bar (53 minutes, 15 GB). Start the range at its page: syncing
// the rest of that page is harmless.
int sp_msync(void *addr, size_t len, int flags) __asm__("_msync");
int sp_msync(void *addr, size_t len, int flags) {
    REAL(int (*)(void *, size_t, int), "msync");
    uintptr_t off = (uintptr_t)addr & vm_page_mask;
    int r = fn((char *)addr - off, len + off, flags);
    if (r < 0 || off) TRACE("msync(%p, 0x%zx, 0x%x) = %d %s (rounded by 0x%lx)", addr, len, flags, r, ERR(r < 0), (unsigned long)off);
    return r;
}

// Client signal handlers are wrapped in sp_signal_trampoline so:
// 1. sp_longjmp knows which handlers a jump leaves and can restore the pre-signal mask and SS_ONSTACK
//    state (which our fast _setjmp-backed setjmp skips on the hot path).
// 2. While tracing (SP_SYSTEM_TRACE=1), delivered signals are logged with fault address, pc/lr
//    offsets, and a frame-pointer walk before the client's handler runs. dladdr isn't
//    async-signal-safe; tracing is diagnostics on the way to a crash.
static struct sigaction client_act[NSIG];
static pthread_key_t sp_sig_key;
static _Atomic int sp_sig_key_ready;
static void (*real_longjmp_fn)(jmp_buf, int);   // C longjmp: restores the mask and SS_ONSTACK
static void (*real__longjmp_fn)(jmp_buf, int);  // C _longjmp: registers only
static void (*real_siglongjmp_fn)(sigjmp_buf, int);

_Static_assert(sizeof(sigset_t) == 4, "Darwin sigset_t must be 32 bits");
_Static_assert(sizeof(jmp_buf) == 48 * sizeof(int), "Darwin arm64 jmp_buf must be 48 ints");

static void log_frame(int i, uintptr_t pc) {
    Dl_info info;
    if (sp_dladdr((void *)pc, &info) && info.dli_fname)
        vlog("    %2d %s+0x%lx (%s)\n", i, strrchr(info.dli_fname, '/') + 1, pc - (uintptr_t)info.dli_fbase,
             info.dli_sname ? info.dli_sname : "?");
    else
        vlog("    %2d 0x%lx\n", i, pc);
}

static void trace_signal_log(int sig, siginfo_t *si, void *ctx) {
    _STRUCT_MCONTEXT64 *mc = ((ucontext_t *)ctx)->uc_mcontext;
    vlog("signal %d (code %d) addr %p at pc +0x%lx lr +0x%lx\n", sig, si->si_code, si->si_addr,
         (unsigned long)(__darwin_arm_thread_state64_get_pc(mc->__ss) - text),
         (unsigned long)(__darwin_arm_thread_state64_get_lr(mc->__ss) - text));
    log_frame(0, __darwin_arm_thread_state64_get_pc(mc->__ss));
    log_frame(1, __darwin_arm_thread_state64_get_lr(mc->__ss) & 0x0000000fffffffffUL);
    uintptr_t *fp = (uintptr_t *)__darwin_arm_thread_state64_get_fp(mc->__ss);
    for (int i = 2; fp && !((uintptr_t)fp & 7) && i < 40; i++) {
        uintptr_t frame[2];
        vm_size_t got;
        if (vm_read_overwrite(mach_task_self(), (vm_address_t)fp, sizeof frame, (vm_address_t)frame, &got) ||
            !frame[1])
            break;
        log_frame(i, frame[1] & 0x0000000fffffffffUL);  // strip the PAC signature
        if (frame[0] <= (uintptr_t)fp) break;
        fp = (uintptr_t *)frame[0];
    }
}

// One running client handler, on the trampoline's own stack and linked through sp_sig_key (no heap
// allocation, async-signal-safe on Darwin's libsystem_pthread). It holds the state its signal
// interrupted, so a jump knows which handlers it leaves and what to put back.
typedef struct sp_sig_frame {
    struct sp_sig_frame *prev;  // the handler this signal interrupted, if any
    uintptr_t sp;               // the interrupted code's stack pointer
    sigset_t mask;
    int onstack;
} sp_sig_frame;

static void sp_signal_trampoline(int sig, siginfo_t *si, void *ctx) {
    int ready = atomic_load_explicit(&sp_sig_key_ready, memory_order_acquire);
    sp_sig_frame frame = {0};
    if (ready) {
        ucontext_t *uc = ctx;
        frame.prev = pthread_getspecific(sp_sig_key);
        // A handler left some other way than the longjmps below (an exception) leaves its dead frame
        // in the slot, and this one can land on the same address: never link a frame to itself.
        if (frame.prev == &frame) frame.prev = NULL;
        frame.sp = __darwin_arm_thread_state64_get_sp(uc->uc_mcontext->__ss);
        frame.mask = uc->uc_sigmask;
        frame.onstack = uc->uc_onstack;
        pthread_setspecific(sp_sig_key, &frame);
    }
    if (__builtin_expect(tracing, 0)) trace_signal_log(sig, si, ctx);
    struct sigaction a = (sig > 0 && sig < NSIG) ? client_act[sig] : (struct sigaction){0};
    if (a.sa_flags & SA_SIGINFO) a.sa_sigaction(sig, si, ctx);
    else if (a.sa_handler != SIG_DFL && a.sa_handler != SIG_IGN) a.sa_handler(sig);
    if (ready) pthread_setspecific(sp_sig_key, frame.prev);
}

int sp_sigaction(int sig, const struct sigaction *act, struct sigaction *old) __asm__("_sigaction");
int sp_sigaction(int sig, const struct sigaction *act, struct sigaction *old) {
    REAL(int (*)(int, const struct sigaction *, struct sigaction *), "sigaction");
    struct sigaction prev = sig > 0 && sig < NSIG ? client_act[sig] : (struct sigaction){0};
    struct sigaction wrapped;
    int wrap = act && sig > 0 && sig < NSIG && act->sa_handler != SIG_DFL && act->sa_handler != SIG_IGN;
    if (wrap) {
        wrapped = *act;
        wrapped.sa_sigaction = sp_signal_trampoline;
        wrapped.sa_flags |= SA_SIGINFO;
        // Publish before installing when moving from SIG_DFL/SIG_IGN so an immediate signal sees it.
        if (prev.sa_handler == SIG_DFL || prev.sa_handler == SIG_IGN) client_act[sig] = *act;
    }
    int r = fn(sig, wrap ? &wrapped : act, old);
    if (!r && act && sig > 0 && sig < NSIG) client_act[sig] = *act;
    else if (r && wrap && (prev.sa_handler == SIG_DFL || prev.sa_handler == SIG_IGN)) client_act[sig] = prev;
    if (!r && old && old->sa_sigaction == sp_signal_trampoline) *old = prev;
    if (act) TRACE("sigaction(%d, handler %p, flags 0x%x) = %d", sig, (void *)act->sa_handler, act->sa_flags, r);
    return r;
}

void (*sp_signal(int sig, void (*func)(int)))(int) __asm__("_signal");
void (*sp_signal(int sig, void (*func)(int)))(int) {
    struct sigaction act = {.sa_handler = func, .sa_flags = SA_RESTART}, old;
    sigemptyset(&act.sa_mask);
    return sp_sigaction(sig, &act, &old) < 0 ? SIG_ERR : old.sa_handler;
}

// Fast setjmp/longjmp for the client: Darwin's setjmp makes two syscalls every time (sigprocmask +
// sigaltstack) to save the signal mask and alternate-stack state, while _setjmp saves only registers.
// In crowded scenes on iPhone this accounted for ~20% of main-thread samples in long frames.
//
// setjmp returns twice, so it must not allocate a stack frame: a bare assembly tail branch to __setjmp
// (C _setjmp) keeps the caller's sp/fp/lr intact with zero overhead.
//
// longjmp is the rare half: outside a signal handler it checks one thread-specific slot and goes to
// _longjmp with no kernel call. A jump that leaves a handler (sp_signal_trampoline keeps the running ones)
// goes through Darwin's real longjmp on a copy holding the mask and SS_ONSTACK state that handler's signal
// interrupted, so neither stays stuck; one within a handler leaves both alone. _longjmp and siglongjmp do what
// the system's do, but first take the handlers they leave out of the slot: a dead one left there would hand its
// old mask to the next longjmp. _setjmp and sigsetjmp are re-exported straight from libSystem.B.
#if defined(__aarch64__)
__asm__(
    ".text\n"
    ".globl _setjmp\n"
    ".p2align 2\n"
    "_setjmp:\n"
    "    b __setjmp\n"
);

// Takes the handlers a jump to env leaves out of the slot, and returns the outermost of them (NULL: it
// leaves none). A handler's own stack runs from where the next signal interrupted it (or from here, for the
// innermost) up to its frame, so a buffer in there is its own and the jump stays inside it. That goes by the
// buffer's address, since Darwin mangles the stack pointer saved in it: a static or heap buffer set inside a
// handler counts as outside.
static __attribute__((noinline)) sp_sig_frame *sp_leave_handlers(const void *env, sp_sig_frame *f) {
    uintptr_t at = (uintptr_t)env, low = (uintptr_t)__builtin_frame_address(0);
    sp_sig_frame *left = NULL;
    for (; f && !(low <= at && at < (uintptr_t)f); f = f->prev) {
        left = f;
        low = f->sp;
    }
    pthread_setspecific(sp_sig_key, f);
    return left;
}

static inline sp_sig_frame *sp_running_handler(void) {
    return atomic_load_explicit(&sp_sig_key_ready, memory_order_acquire) ? pthread_getspecific(sp_sig_key) : NULL;
}

__attribute__((noreturn)) void sp_longjmp(jmp_buf env, int val) __asm__("_longjmp");
void sp_longjmp(jmp_buf env, int val) {
    sp_sig_frame *top = sp_running_handler();
    if (__builtin_expect(top != NULL, 0)) {
        sp_sig_frame *left = sp_leave_handlers(env, top);
        if (left) {
            jmp_buf copy;
            memcpy(copy, env, sizeof copy);
            // Darwin arm64 jmp_buf (libplatform setjmp.s): int[44] is sigset_t mask, int[47] is ss_flags.
            copy[44] = (int)left->mask;
            copy[47] = left->onstack ? SS_ONSTACK : 0;
            real_longjmp_fn(copy, val);
        }
    }
    real__longjmp_fn(env, val);
    __builtin_unreachable();
}

__attribute__((noreturn)) void sp__longjmp(jmp_buf env, int val) __asm__("__longjmp");
void sp__longjmp(jmp_buf env, int val) {
    sp_sig_frame *top = sp_running_handler();
    if (__builtin_expect(top != NULL, 0)) sp_leave_handlers(env, top);
    real__longjmp_fn(env, val);
    __builtin_unreachable();
}

__attribute__((noreturn)) void sp_siglongjmp(sigjmp_buf env, int val) __asm__("_siglongjmp");
void sp_siglongjmp(sigjmp_buf env, int val) {
    sp_sig_frame *top = sp_running_handler();
    if (__builtin_expect(top != NULL, 0)) sp_leave_handlers(env, top);
    real_siglongjmp_fn(env, val);
    __builtin_unreachable();
}
#else
#error "setjmp/longjmp tail-branch shim requires arm64"
#endif

int sp_proc_pidpath(int pid, void *buf, uint32_t len) __asm__("_proc_pidpath");
int sp_proc_pidpath(int pid, void *buf, uint32_t len) {
    REAL(int (*)(int, void *, uint32_t), "proc_pidpath");
    int r = fn(pid, buf, len);
    TRACE("proc_pidpath(%d) = %d \"%s\"", pid, r, r > 0 ? (char *)buf : "");
    return r;
}

// Network: name lookups and connects, to see how far the Battle.net login gets.
static const char *sa_str(const struct sockaddr *sa, char *buf, size_t len) {
    char host[INET6_ADDRSTRLEN] = "?";
    int port = 0;
    if (sa && sa->sa_family == AF_INET) {
        const struct sockaddr_in *in = (const void *)sa;
        inet_ntop(AF_INET, &in->sin_addr, host, sizeof host);
        port = ntohs(in->sin_port);
    } else if (sa && sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *in = (const void *)sa;
        inet_ntop(AF_INET6, &in->sin6_addr, host, sizeof host);
        port = ntohs(in->sin6_port);
    } else {
        snprintf(buf, len, "(family %d)", sa ? sa->sa_family : -1);
        return buf;
    }
    snprintf(buf, len, "%s port %d", host, port);
    return buf;
}

// ---- Cellular TCP QoS, receive-side LEDBAT bulk throttling, and Wi-Fi/cellular handoff recovery.
// Disabled via SP_NET_TUNE=0 for clean A/B benchmarking. Never alters wire formats or client-visible
// errno, and never logs hostnames or IP addresses (scrub line).
#if !TARGET_OS_OSX
static pthread_mutex_t sp_net_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t sp_net_cond = PTHREAD_COND_INITIALIZER;
static sp_net_addr_tag sp_net_hosts[SP_NET_HOST_CACHE];
static uint32_t sp_net_host_cursor;
static sp_net_sock_entry sp_net_socks[SP_NET_MAX_SOCKETS];
static int sp_net_sock_count;
static _Atomic uint8_t sp_net_tracked_fd[1024];  // fast lock-free filter for sp_close()
static _Atomic int sp_net_watch_started;
// Live network path state pushed from the launcher's nw_path_monitor (spvpn.m):
// -1 = unknown/standalone, 0 = Wi-Fi/wired, 1 = cellular/hotspot.
static _Atomic int sp_net_path_cellular = -1;
static _Atomic uint32_t sp_net_path_gen;

static bool sp_net_tuning_enabled(void) {
    static _Atomic int cached = -1;
    int v = atomic_load_explicit(&cached, memory_order_relaxed);
    if (v >= 0) return v != 0;
    const char *env = getenv("SP_NET_TUNE");
    v = (env && strcmp(env, "0") == 0) ? 0 : 1;
    atomic_store_explicit(&cached, v, memory_order_relaxed);
    return v != 0;
}

// Default: auto-switch bulk rLEDBAT on cellular/hotspot only and leave Wi-Fi bulk at full speed.
// Set SP_NET_CELLULAR_ONLY=0 to force rLEDBAT bulk throttling on Wi-Fi too (e.g. for lab A/B tests).
static bool sp_net_force_always_bulk(void) {
    static _Atomic int cached = -1;
    int v = atomic_load_explicit(&cached, memory_order_relaxed);
    if (v >= 0) return v != 0;
    const char *env = getenv("SP_NET_CELLULAR_ONLY");
    v = (env && strcmp(env, "0") == 0) ? 1 : 0;
    atomic_store_explicit(&cached, v, memory_order_relaxed);
    return v != 0;
}

// Exported to the launcher's continuous nw_path_monitor (spvpn.m): pushes live cellular/Wi-Fi state
// and wakes sp_net_watch immediately so bulk sockets promote/demote live and handoff checks start at once.
__attribute__((visibility("default")))
void sp_net_set_path_state(int on_cellular, uint32_t path_gen) {
    int norm = on_cellular < 0 ? -1 : (on_cellular ? 1 : 0);
    atomic_store_explicit(&sp_net_path_cellular, norm, memory_order_release);
    atomic_store_explicit(&sp_net_path_gen, path_gen, memory_order_release);
    if (atomic_load_explicit(&sp_net_watch_started, memory_order_acquire)) {
        pthread_mutex_lock(&sp_net_lock);
        pthread_cond_signal(&sp_net_cond);
        pthread_mutex_unlock(&sp_net_lock);
    }
}

static const char *sp_net_bulk_hosts_env(void) {
    static const char *val;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ val = getenv("SP_NET_BULK_HOSTS"); });
    return val;
}

static uint64_t sp_net_now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void sp_net_record_gai(const char *host, const struct addrinfo *res) {
    if (!sp_net_tuning_enabled() || !host || !res) return;
    const char *bulk_csv = sp_net_bulk_hosts_env();
    if (!bulk_csv || !bulk_csv[0]) return;
    bool is_bulk = sp_net_host_matches_list(host, bulk_csv);
    pthread_mutex_lock(&sp_net_lock);
    for (const struct addrinfo *a = res; a; a = a->ai_next) {
        uint8_t fam = 0, bytes[16];
        if (sp_net_sockaddr_bytes(a->ai_addr, &fam, bytes, NULL) &&
            !sp_net_addr_is_local_special(fam, bytes)) {
            sp_net_tag_record(sp_net_hosts, &sp_net_host_cursor, fam, bytes, is_bulk);
        }
    }
    pthread_mutex_unlock(&sp_net_lock);
}

static bool sp_net_addr_in_ifaddrs(uint8_t family, const uint8_t addr[16], const struct ifaddrs *ifa) {
    for (const struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_addr || !(p->ifa_flags & IFF_UP) || (p->ifa_flags & IFF_LOOPBACK)) continue;
        uint8_t fam = 0, cur[16];
        if (sp_net_sockaddr_bytes(p->ifa_addr, &fam, cur, NULL) &&
            sp_net_addr_equal(family, addr, fam, cur)) {
            return true;
        }
    }
    return false;
}

// Fallback cellular detection when running standalone without the launcher's nw_path_monitor:
// true when a non-loopback cellular baseband interface (pdp_ip*) is up and no en* Wi-Fi/wired IP is up.
static bool sp_net_ifaddrs_is_cellular_only(const struct ifaddrs *ifa) {
    bool has_cell = false, has_en = false;
    for (const struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_addr || !p->ifa_name || !(p->ifa_flags & IFF_UP) || (p->ifa_flags & IFF_LOOPBACK))
            continue;
        if (p->ifa_addr->sa_family != AF_INET && p->ifa_addr->sa_family != AF_INET6) continue;
        if (sp_net_iface_is_cellular(p->ifa_name)) has_cell = true;
        else if (strncmp(p->ifa_name, "en", 2) == 0) has_en = true;
    }
    return has_cell && !has_en;
}

static bool sp_net_socks_init;

static void sp_net_init_table_locked(void) {
    if (sp_net_socks_init) return;
    for (int i = 0; i < SP_NET_MAX_SOCKETS; i++) sp_net_socks[i].fd = -1;
    sp_net_socks_init = true;
}

static void sp_net_wait_cond_locked(int wait_ms) {
    if (wait_ms == 0) return;
    if (wait_ms < 0) {
        pthread_cond_wait(&sp_net_cond, &sp_net_lock);
        return;
    }
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += wait_ms / 1000;
    ts.tv_nsec += (long)(wait_ms % 1000) * 1000000L;
    if (ts.tv_nsec >= 1000000000L) {
        ts.tv_sec++;
        ts.tv_nsec -= 1000000000L;
    }
    pthread_cond_timedwait(&sp_net_cond, &sp_net_lock, &ts);
}

static void *sp_net_watch(void *unused) {
    (void)unused;
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    int (*real_sso)(int, int, int, const void *, socklen_t) = real("setsockopt");
    int (*real_gso)(int, int, int, void *, socklen_t *) = real("getsockopt");
    int (*real_gsn)(int, struct sockaddr *, socklen_t *) = real("getsockname");
    int (*real_sh)(int, int) = real("shutdown");

    uint32_t seen_gen = atomic_load_explicit(&sp_net_path_gen, memory_order_acquire);
    uint64_t handoff_until_ns = 0;
    bool force_always = sp_net_force_always_bulk();

    for (;;) {
        uint64_t pre_ns = sp_net_now_ns();
        int cur_cell = atomic_load_explicit(&sp_net_path_cellular, memory_order_acquire);
        uint32_t cur_gen = atomic_load_explicit(&sp_net_path_gen, memory_order_acquire);
        bool path_dirty = (cur_gen != seen_gen);

        pthread_mutex_lock(&sp_net_lock);
        sp_net_init_table_locked();
        bool need_local = false, any_missing = false, any_has_local = false;
        for (int i = 0; i < SP_NET_MAX_SOCKETS; i++) {
            const sp_net_sock_entry *e = &sp_net_socks[i];
            if (e->fd < 0) continue;
            if (!e->is_bulk && !e->has_local) need_local = true;
            if (!e->is_bulk && e->has_local && !e->shutdown_sent) any_has_local = true;
            if (e->missing_since_ns != 0 && !e->shutdown_sent) any_missing = true;
        }
        bool in_handoff = (handoff_until_ns > pre_ns);
        int wait_ms = sp_net_watch_next_wait_ms(sp_net_sock_count, cur_cell, force_always,
                                                need_local, any_missing, in_handoff, path_dirty);
        if (wait_ms != 0) sp_net_wait_cond_locked(wait_ms);
        int active_after = sp_net_sock_count;
        pthread_mutex_unlock(&sp_net_lock);

        uint64_t now_ns = sp_net_now_ns();
        cur_cell = atomic_load_explicit(&sp_net_path_cellular, memory_order_acquire);
        cur_gen = atomic_load_explicit(&sp_net_path_gen, memory_order_acquire);
        if (cur_gen != seen_gen) {
            seen_gen = cur_gen;
            handoff_until_ns = now_ns + SP_NET_HANDOFF_WINDOW_NS;
            in_handoff = true;
        } else {
            in_handoff = (handoff_until_ns > now_ns);
        }
        if (active_after == 0) continue;

        bool need_ifa = (cur_cell < 0) || (any_has_local && (in_handoff || any_missing || cur_cell != 0));
        struct ifaddrs *ifa = NULL;
        bool have_ifa = need_ifa && (getifaddrs(&ifa) == 0);
        bool iface_cell = (cur_cell < 0 && have_ifa) ? sp_net_ifaddrs_is_cellular_only(ifa) : false;
        bool throttle_bulk = sp_net_should_throttle_bulk(cur_cell, force_always, iface_cell);

        pthread_mutex_lock(&sp_net_lock);
        sp_net_init_table_locked();
        for (int i = 0; i < SP_NET_MAX_SOCKETS; i++) {
            sp_net_sock_entry *e = &sp_net_socks[i];
            if (e->fd < 0) continue;

            // Lazily capture bound local IP once the non-blocking connect has chosen an interface.
            if (!e->has_local && real_gsn) {
                struct sockaddr_storage ss;
                socklen_t sl = sizeof ss;
                uint8_t lfam = 0, lbytes[16];
                if (real_gsn(e->fd, (struct sockaddr *)&ss, &sl) == 0 &&
                    sp_net_sockaddr_bytes((const struct sockaddr *)&ss, &lfam, lbytes, NULL) &&
                    !sp_net_addr_is_unspecified(lfam, lbytes) &&
                    !sp_net_addr_is_local_special(lfam, lbytes)) {
                    e->family = lfam;
                    memcpy(e->local_addr, lbytes, 16);
                    e->has_local = 1;
                }
            }

            // Live cellular <-> Wi-Fi bulk download QoS switching:
            // - On cellular (or SP_NET_CELLULAR_ONLY=0): classify port 80/443 streams >= 1 MiB as bulk
            //   and apply NET_SERVICE_TYPE_BK so XNU's receive-side LEDBAT caps queueing to <= 40 ms
            //   whenever interactive game traffic is active.
            // - On Wi-Fi: promote any previously demoted bulk socket back to NET_SERVICE_TYPE_BE live.
#if defined(TCP_CONNECTION_INFO) && defined(SO_NET_SERVICE_TYPE) && defined(NET_SERVICE_TYPE_BK)
            if (throttle_bulk) {
                if (!e->is_bulk && (e->remote_port == 80 || e->remote_port == 443) && real_gso) {
                    struct tcp_connection_info info;
                    socklen_t ilen = sizeof info;
                    if (real_gso(e->fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &ilen) == 0 &&
                        info.tcpi_rxbytes >= SP_NET_BULK_RX_THRESHOLD) {
                        e->is_bulk = 1;
                    }
                }
                if (e->is_bulk && !e->bulk_applied && real_sso) {
                    int bk = NET_SERVICE_TYPE_BK;
                    if (real_sso(e->fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &bk, sizeof bk) == 0) {
                        e->bulk_applied = 1;
                        vlog("net: demoted bulk stream (port %u) to background QoS (%s)\n",
                             (unsigned)e->remote_port, force_always ? "forced" : "cellular");
                    }
                }
            } else if (e->is_bulk && e->bulk_applied && real_sso) {
#ifdef NET_SERVICE_TYPE_BE
                int be = NET_SERVICE_TYPE_BE;
#else
                int be = 0;
#endif
                if (real_sso(e->fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &be, sizeof be) == 0) {
                    e->bulk_applied = 0;
                    vlog("net: restored bulk stream (port %u) to normal QoS (wifi)\n",
                         (unsigned)e->remote_port);
                }
            }
#endif

            // Wi-Fi <-> cellular handoff zombie recovery: when an interactive socket's bound source
            // IP vanishes from active interfaces for >= 8 s, shut it down so the client reconnects
            // promptly on the new interface instead of waiting minutes for the dead IP to return.
            if (have_ifa && !e->is_bulk && e->has_local && !e->shutdown_sent && real_sh) {
                bool present = sp_net_addr_in_ifaddrs(e->family, e->local_addr, ifa);
                if (sp_net_check_addr_loss(e, present, now_ns, SP_NET_HANDOFF_GRACE_NS)) {
                    real_sh(e->fd, SHUT_RDWR);
                    vlog("net: source interface address lost >8s, closed orphaned socket (port %u)\n",
                         (unsigned)e->remote_port);
                }
            }
        }
        pthread_mutex_unlock(&sp_net_lock);
        if (have_ifa) freeifaddrs(ifa);
    }
    return NULL;
}

static void sp_net_ensure_watch(void) {
    if (atomic_load_explicit(&sp_net_watch_started, memory_order_acquire)) return;
    if (atomic_exchange_explicit(&sp_net_watch_started, 1, memory_order_acq_rel) != 0) return;
    pthread_mutex_lock(&sp_net_lock);
    sp_net_init_table_locked();
    pthread_mutex_unlock(&sp_net_lock);
    pthread_t t;
    if (pthread_create(&t, NULL, sp_net_watch, NULL) == 0) pthread_detach(t);
}

static void sp_net_tune_and_track(int fd, const struct sockaddr *sa) {
    if (!sp_net_tuning_enabled() || fd < 0 || !sa) return;
    int saved_errno = errno;
    uint8_t fam = 0, bytes[16];
    uint16_t port = 0;
    if (!sp_net_sockaddr_bytes(sa, &fam, bytes, &port) || sp_net_addr_is_local_special(fam, bytes)) {
        errno = saved_errno;
        return;
    }
    int (*real_gso)(int, int, int, void *, socklen_t *) = real("getsockopt");
    int (*real_sso)(int, int, int, const void *, socklen_t) = real("setsockopt");
    if (!real_gso || !real_sso) { errno = saved_errno; return; }
    int stype = 0;
    socklen_t slen = sizeof stype;
    if (real_gso(fd, SOL_SOCKET, SO_TYPE, &stype, &slen) != 0 || stype != SOCK_STREAM) {
        errno = saved_errno;
        return;
    }

    sp_net_ensure_watch();
    int cur_cell = atomic_load_explicit(&sp_net_path_cellular, memory_order_acquire);
    bool throttle_now = sp_net_should_throttle_bulk(cur_cell, sp_net_force_always_bulk(), false);

    pthread_mutex_lock(&sp_net_lock);
    sp_net_init_table_locked();
    // Avoid re-tuning if the client polls connect() repeatedly on a non-blocking socket.
    int slot = -1, free_slot = -1;
    for (int i = 0; i < SP_NET_MAX_SOCKETS; i++) {
        if (sp_net_socks[i].fd == fd) { slot = i; break; }
        if (free_slot < 0 && sp_net_socks[i].fd < 0) free_slot = i;
    }
    if (slot >= 0) {
        pthread_mutex_unlock(&sp_net_lock);
        errno = saved_errno;
        return;
    }
    bool is_bulk = sp_net_tag_is_bulk(sp_net_hosts, fam, bytes);
    bool apply_bk = is_bulk && throttle_now;
    if (free_slot >= 0) {
        sp_net_sock_entry *e = &sp_net_socks[free_slot];
        memset(e, 0, sizeof *e);
        static uint32_t connections;
        e->id = ++connections;
        e->fd = fd;
        e->remote_port = port;
        e->family = fam;
        e->is_bulk = is_bulk ? 1 : 0;
        e->bulk_applied = apply_bk ? 1 : 0;
        sp_net_sock_count++;
        if (fd < 1024) atomic_store_explicit(&sp_net_tracked_fd[fd], 1, memory_order_release);
        pthread_cond_signal(&sp_net_cond);
    }
    pthread_mutex_unlock(&sp_net_lock);

    if (is_bulk) {
        if (apply_bk) {
#if defined(SO_NET_SERVICE_TYPE) && defined(NET_SERVICE_TYPE_BK)
            int bk = NET_SERVICE_TYPE_BK;
            real_sso(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &bk, sizeof bk);
#endif
        }
    } else {
        int on = 1;
        real_sso(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
        if (port != 80 && port != 443) {
#if defined(SO_NET_SERVICE_TYPE) && defined(NET_SERVICE_TYPE_RD)
            int rd = NET_SERVICE_TYPE_RD;
            real_sso(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &rd, sizeof rd);
#endif
            real_sso(fd, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof on);
#ifdef TCP_KEEPALIVE
            int idle = SP_NET_KEEPIDLE_SEC;
            real_sso(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, sizeof idle);
#endif
#ifdef TCP_KEEPINTVL
            int intvl = SP_NET_KEEPINTVL_SEC;
            real_sso(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof intvl);
#endif
#ifdef TCP_KEEPCNT
            int cnt = SP_NET_KEEPCNT;
            real_sso(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof cnt);
#endif
        }
    }
    errno = saved_errno;
}

static bool sp_net_links_asked;  // sp_net_links was: only then is anything below kept
static sp_net_link sp_net_ended[16];  // the last connections the client closed: how each ended is known only then
static uint32_t sp_net_ended_count;

static sp_net_link sp_net_link_now(const sp_net_sock_entry *e) {
    int (*real_gso)(int, int, int, void *, socklen_t *) = real("getsockopt");
    struct tcp_connection_info info = {0};
    socklen_t len = sizeof info;
    int unread = 0;
    socklen_t ulen = sizeof unread;
    if (!real_gso || real_gso(e->fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &len)) info.tcpi_state = 0;
    if (real_gso) real_gso(e->fd, SOL_SOCKET, SO_NREAD, &unread, &ulen);
    return (sp_net_link){.id = e->id,
                         .open = info.tcpi_state == SP_NET_ESTABLISHED && !e->shutdown_sent,
                         .by_game = sp_net_ended_by_game(info.tcpi_state, e->shutdown_sent),
                         .web = e->is_bulk || e->remote_port == 80 || e->remote_port == 443,
                         .in = info.tcpi_rxbytes, .out = info.tcpi_txbytes, .unread = (uint32_t)MAX(unread, 0)};
}

// Closes a tracked socket while holding sp_net_lock so the OS cannot reuse the fd while
// sp_net_watch holds sp_net_lock for getsockname/setsockopt/shutdown.
static int sp_net_close_if_tracked(int fd, int (*real_close)(int)) {
    if (fd < 0) return real_close(fd);
    bool maybe = (fd >= 1024)
                 ? (atomic_load_explicit(&sp_net_watch_started, memory_order_acquire) != 0)
                 : (atomic_load_explicit(&sp_net_tracked_fd[fd], memory_order_acquire) != 0);
    if (!maybe) return real_close(fd);
    pthread_mutex_lock(&sp_net_lock);
    sp_net_init_table_locked();
    for (int i = 0; i < SP_NET_MAX_SOCKETS; i++) {
        if (sp_net_socks[i].fd == fd) {
            if (sp_net_links_asked) {
                sp_net_link *ended = &sp_net_ended[sp_net_ended_count++ % 16];
                *ended = sp_net_link_now(&sp_net_socks[i]);
                ended->open = false;
            }
            sp_net_socks[i].fd = -1;
            if (sp_net_sock_count > 0) sp_net_sock_count--;
            break;
        }
    }
    if (fd < 1024) atomic_store_explicit(&sp_net_tracked_fd[fd], 0, memory_order_release);
    int r = real_close(fd);
    pthread_mutex_unlock(&sp_net_lock);
    return r;
}

// The client's connections now and the last it closed, for the AppKit shim's spstay.m: up to max, and how many
// there were, or -1 when they aren't tracked (SP_NET_TUNE=0).
__attribute__((visibility("default"))) int sp_net_links(sp_net_link *out, int max) {
    if (!sp_net_tuning_enabled()) return -1;
    int n = 0;
    pthread_mutex_lock(&sp_net_lock);
    sp_net_links_asked = true;
    sp_net_init_table_locked();
    for (int i = 0; i < SP_NET_MAX_SOCKETS && n < max; i++)
        if (sp_net_socks[i].fd >= 0) out[n++] = sp_net_link_now(&sp_net_socks[i]);
    for (uint32_t i = 0; i < MIN(sp_net_ended_count, 16u) && n < max; i++) out[n++] = sp_net_ended[i];
    pthread_mutex_unlock(&sp_net_lock);
    return n;
}
#endif

int sp_getaddrinfo(const char *host, const char *serv, const struct addrinfo *hints, struct addrinfo **res)
    __asm__("_getaddrinfo");
int sp_getaddrinfo(const char *host, const char *serv, const struct addrinfo *hints, struct addrinfo **res) {
    REAL(int (*)(const char *, const char *, const struct addrinfo *, struct addrinfo **), "getaddrinfo");
    int r = fn(host, serv, hints, res);
#if !TARGET_OS_OSX
    if (r == 0 && res && *res) sp_net_record_gai(host, *res);
#endif
    if (__builtin_expect(tracing, 0)) {
        char a[80] = "";
        if (!r && res && *res) sa_str((*res)->ai_addr, a, sizeof a);
        TRACE("getaddrinfo(\"%s\", \"%s\") = %d %s %s", host ?: "", serv ?: "", r, r ? gai_strerror(r) : "ok", a);
    }
    return r;
}

// Sockets the client connected: their next calls are logged too, up to a limit per connection.
static _Atomic unsigned char watched[1024];  // calls left to log, per fd
#define WATCH_CALLS 40

static int watching(int fd) {
    if (!tracing || fd < 0 || fd >= 1024 || !watched[fd]) return 0;
    watched[fd]--;
    return 1;
}

int sp_connect(int fd, const struct sockaddr *sa, socklen_t len) __asm__("_connect");
int sp_connect(int fd, const struct sockaddr *sa, socklen_t len) {
    REAL(int (*)(int, const struct sockaddr *, socklen_t), "connect");
#if !TARGET_OS_OSX
    sp_net_tune_and_track(fd, sa);
#endif
    int r = fn(fd, sa, len);
    if (__builtin_expect(tracing, 0)) {
        char a[80];
        TRACE("connect(%d, %s) = %d %s", fd, sa_str(sa, a, sizeof a), r, ERR(r < 0));
        if (fd >= 0 && fd < 1024) watched[fd] = WATCH_CALLS;
    }
    return r;
}

// Options are set before connect, so these are all logged (up to a limit).
int sp_setsockopt(int fd, int level, int name, const void *val, socklen_t len) __asm__("_setsockopt");
int sp_setsockopt(int fd, int level, int name, const void *val, socklen_t len) {
    REAL(int (*)(int, int, int, const void *, socklen_t), "setsockopt");
    int r = fn(fd, level, name, val, len);
    if (__builtin_expect(tracing, 0)) {
        static _Atomic int n;
        if (atomic_load_explicit(&n, memory_order_relaxed) < 100 &&
            atomic_fetch_add_explicit(&n, 1, memory_order_relaxed) < 100)
            TRACE("setsockopt(%d, 0x%x, 0x%x, %d bytes: %d) = %d %s", fd, level, name, len,
                  val && len >= 4 ? *(const int *)val : -1, r, ERR(r < 0));
    }
    return r;
}

int sp_getsockopt(int fd, int level, int name, void *val, socklen_t *len) __asm__("_getsockopt");
int sp_getsockopt(int fd, int level, int name, void *val, socklen_t *len) {
    REAL(int (*)(int, int, int, void *, socklen_t *), "getsockopt");
    int r = fn(fd, level, name, val, len);
    if (watching(fd))
        TRACE("getsockopt(%d, 0x%x, 0x%x) = %d %s, value %d", fd, level, name, r, ERR(r < 0),
              !r && val && len && *len >= 4 ? *(int *)val : -1);
    return r;
}

#define IO_CALL(name, ...) \
    ssize_t sp_##name(int fd, __VA_ARGS__) __asm__("_" #name); \
    ssize_t sp_##name(int fd, __VA_ARGS__)
IO_CALL(send, const void *buf, size_t len, int flags) {
    REAL(ssize_t (*)(int, const void *, size_t, int), "send");
    ssize_t r = fn(fd, buf, len, flags);
    if (watching(fd)) TRACE("send(%d, %zu, 0x%x) = %zd %s", fd, len, flags, r, ERR(r < 0));
    return r;
}
IO_CALL(recv, void *buf, size_t len, int flags) {
    REAL(ssize_t (*)(int, void *, size_t, int), "recv");
    ssize_t r = fn(fd, buf, len, flags);
    if (watching(fd)) TRACE("recv(%d, %zu, 0x%x) = %zd %s", fd, len, flags, r, ERR(r < 0));
    return r;
}
IO_CALL(sendto, const void *buf, size_t len, int flags, const struct sockaddr *sa, socklen_t salen) {
    REAL(ssize_t (*)(int, const void *, size_t, int, const struct sockaddr *, socklen_t), "sendto");
    ssize_t r = fn(fd, buf, len, flags, sa, salen);
    if (watching(fd)) TRACE("sendto(%d, %zu, 0x%x) = %zd %s", fd, len, flags, r, ERR(r < 0));
    return r;
}
IO_CALL(recvfrom, void *buf, size_t len, int flags, struct sockaddr *sa, socklen_t *salen) {
    REAL(ssize_t (*)(int, void *, size_t, int, struct sockaddr *, socklen_t *), "recvfrom");
    ssize_t r = fn(fd, buf, len, flags, sa, salen);
    if (watching(fd)) TRACE("recvfrom(%d, %zu, 0x%x) = %zd %s", fd, len, flags, r, ERR(r < 0));
    return r;
}

IO_CALL(read, void *buf, size_t len) {
    REAL(ssize_t (*)(int, void *, size_t), "read");
    ssize_t r = fn(fd, buf, len);
    if (watching(fd)) TRACE("read(%d, %zu) = %zd %s", fd, len, r, ERR(r < 0));
    return r;
}
IO_CALL(write, const void *buf, size_t len) {
    REAL(ssize_t (*)(int, const void *, size_t), "write");
    ssize_t r = fn(fd, buf, len);
    if (watching(fd)) TRACE("write(%d, %zu) = %zd %s", fd, len, r, ERR(r < 0));
    return r;
}

IO_CALL(writev, const struct iovec *iov, int n) {
    REAL(ssize_t (*)(int, const struct iovec *, int), "writev");
    ssize_t r = fn(fd, iov, n);
    if (watching(fd)) TRACE("writev(%d, %d iovecs) = %zd %s", fd, n, r, ERR(r < 0));
    return r;
}
IO_CALL(sendmsg, const struct msghdr *msg, int flags) {
    REAL(ssize_t (*)(int, const struct msghdr *, int), "sendmsg");
    ssize_t r = fn(fd, msg, flags);
    if (watching(fd)) TRACE("sendmsg(%d, 0x%x) = %zd %s", fd, flags, r, ERR(r < 0));
    return r;
}
IO_CALL(recvmsg, struct msghdr *msg, int flags) {
    REAL(ssize_t (*)(int, struct msghdr *, int), "recvmsg");
    ssize_t r = fn(fd, msg, flags);
    if (watching(fd)) TRACE("recvmsg(%d, 0x%x) = %zd %s", fd, flags, r, ERR(r < 0));
    return r;
}

int sp_shutdown(int fd, int how) __asm__("_shutdown");
int sp_shutdown(int fd, int how) {
    REAL(int (*)(int, int), "shutdown");
    int r = fn(fd, how);
    if (watching(fd)) TRACE("shutdown(%d, %d) = %d %s", fd, how, r, ERR(r < 0));
    return r;
}

int sp_close(int fd) __asm__("_close");
int sp_close(int fd) {
    REAL(int (*)(int), "close");
    int w = watching(fd);
    int login = fd;
    int was = fd >= 0 && atomic_compare_exchange_strong(&login_fd, &login, -1);
#if !TARGET_OS_OSX
    int r = sp_net_close_if_tracked(fd, fn);
#else
    int r = fn(fd);
#endif
    if (was) login_closed();
    if (w) {
        TRACE("close(%d) = %d %s", fd, r, ERR(r < 0));
        watched[fd] = 0;
    }
    return r;
}

// Machine identity calls, logged while tracing to compare what the client reads on the Mac and on
// the headset. Observation only: values pass through unchanged.
// Logged as size + hash; plain only for numbers and a few model/OS strings. Calls from the client
// only (traced() uses sysctl too).
#define FROM_CLIENT in_text((uintptr_t)__builtin_return_address(0), 1)

static unsigned ihash(const void *p, size_t len) {
    unsigned h = 2166136261u;
    for (size_t i = 0; i < len; i++) h = (h ^ ((const unsigned char *)p)[i]) * 16777619u;
    return h;
}

static const char *plain_sysctls[] = {"hw.model", "hw.machine", "hw.product", "hw.target", "kern.ostype",
                                      "kern.osrelease", "kern.osversion", "kern.osproductversion",
                                      "kern.version", "machdep.cpu.brand_string", NULL};

static void sysctl_value(char *out, size_t outlen, const char *name, const void *val, size_t len) {
    if (!val) {
        snprintf(out, outlen, "size %zu", len);
        return;
    }
    for (const char **n = plain_sysctls; *n; n++)
        if (!strcmp(name, *n)) {
            snprintf(out, outlen, "\"%.*s\"", (int)strnlen(val, len), (const char *)val);
            return;
        }
    int str = len > 1 && ((const char *)val)[len - 1] == 0 && strlen(val) == len - 1;
    if (!str && len == 4) snprintf(out, outlen, "%d", *(const int *)val);
    else if (!str && len == 8 && strcmp(name, "kern.uuid")) snprintf(out, outlen, "%lld", *(const long long *)val);
    else snprintf(out, outlen, "%s %zu B #%08x", str ? "string" : "data", len, ihash(val, len));
}

// "a.b.c" for a MIB, through the kernel's undocumented {0, 1} name lookup; numbers if that fails.
static void mib_name(const int *mib, u_int n, char *out, size_t outlen) {
    REAL(int (*)(int *, u_int, void *, size_t *, void *, size_t), "sysctl");
    int q[CTL_MAXNAME + 2] = {0, 1};
    size_t len = outlen;
    if (n <= CTL_MAXNAME) {
        memcpy(q + 2, mib, n * sizeof *mib);
        if (fn(q, n + 2, out, &len, NULL, 0) == 0) return;
    }
    size_t o = 0;
    for (u_int i = 0; i < n && o < outlen; i++) o += snprintf(out + o, outlen - o, "%s%d", i ? "." : "", mib[i]);
}

// Opt-in core-count override (SP_CPU_COUNT=N, off by default; spcpucount.h). Applies only to the
// client's own calls (FROM_CLIENT), never to Apple frameworks or our own code. When unset, the
// hot paths check one static int and change nothing.
static sp_cpu_config sp_cpu_cfg;
static _Atomic uint32_t sp_cpu_logged_mask;

static void sp_cpu_init_once(void *unused) {
    (void)unused;
    const char *env = getenv("SP_CPU_COUNT");
    if (!env) return;
    int (*real_sbn)(const char *, void *, size_t *, void *, size_t) = real("sysctlbyname");
    int real_total = 0, real_npl = 0, real_p0 = 0, real_p1 = 0;
    size_t sz = sizeof(int);
    if (real_sbn("hw.ncpu", &real_total, &sz, NULL, 0) != 0) real_total = 0;
    sz = sizeof(int);
    if (real_sbn("hw.nperflevels", &real_npl, &sz, NULL, 0) != 0) real_npl = 0;
    if (real_npl >= 1) {
        sz = sizeof(int);
        if (real_sbn("hw.perflevel0.logicalcpu", &real_p0, &sz, NULL, 0) != 0) real_p0 = 0;
    }
    if (real_npl >= 2) {
        sz = sizeof(int);
        if (real_sbn("hw.perflevel1.logicalcpu", &real_p1, &sz, NULL, 0) != 0) real_p1 = 0;
    }
    int st = sp_cpu_parse(env, real_total, real_npl, real_p0, real_p1, &sp_cpu_cfg);
    if (st < 0) {
        vlog("cpu count: ignoring SP_CPU_COUNT=\"%s\" (expected 2..%d)\n", env, real_total);
    } else if (st > 0) {
        if (sp_cpu_cfg.real_nperflevels >= 2) {
            vlog("cpu count: SP_CPU_COUNT=%d (real %d; perflevel0=%d, perflevel1=%d, nperflevels=%d)\n",
                 sp_cpu_cfg.override, sp_cpu_cfg.real_total, sp_cpu_cfg.p0, sp_cpu_cfg.p1, sp_cpu_cfg.nperflevels);
        } else {
            vlog("cpu count: SP_CPU_COUNT=%d (real %d)\n", sp_cpu_cfg.override, sp_cpu_cfg.real_total);
        }
    }
}

static void sp_cpu_init(void) {
    static dispatch_once_t once;
    dispatch_once_f(&once, NULL, sp_cpu_init_once);
}

__attribute__((visibility("default"))) int sp_cpu_count_override(void) {
    sp_cpu_init();
    return sp_cpu_cfg.override;
}

static void sp_cpu_log_once(int slot, const char *asked, long long real_val, int answered) {
    uint32_t bit = 1u << (unsigned)slot;
    if (!(atomic_load_explicit(&sp_cpu_logged_mask, memory_order_relaxed) & bit) &&
        !(atomic_fetch_or_explicit(&sp_cpu_logged_mask, bit, memory_order_relaxed) & bit)) {
        int e = errno;
        vlog("cpu count: %s -> %d (real %lld)\n", asked, answered, real_val);
        errno = e;
    }
}

// Patches an integer sysctl output buffer in place after the real kernel call succeeded, preserving
// the kernel's exact length, error, and partial-buffer behaviour.
static void sp_cpu_patch_buf(void *old, const size_t *oldlen, int val, int slot, const char *asked) {
    if (*oldlen == 4) {
        int32_t real_v;
        memcpy(&real_v, old, sizeof real_v);
        int32_t ov = (int32_t)val;
        memcpy(old, &ov, sizeof ov);
        sp_cpu_log_once(slot, asked, (long long)real_v, val);
    } else if (*oldlen == 8) {
        int64_t real_v;
        memcpy(&real_v, old, sizeof real_v);
        int64_t ov = (int64_t)val;
        memcpy(old, &ov, sizeof ov);
        sp_cpu_log_once(slot, asked, (long long)real_v, val);
    }
}

int sp_sysctl(int *mib, u_int n, void *old, size_t *oldlen, void *new, size_t newlen) __asm__("_sysctl");
int sp_sysctl(int *mib, u_int n, void *old, size_t *oldlen, void *new, size_t newlen) {
    REAL(int (*)(int *, u_int, void *, size_t *, void *, size_t), "sysctl");
    int r = fn(mib, n, old, oldlen, new, newlen);
    if (__builtin_expect(sp_cpu_cfg.override > 0, 0) && !r && !new && !newlen && old && oldlen &&
        (*oldlen == 4 || *oldlen == 8) && mib && FROM_CLIENT) {
        if (n == 2 && mib[0] == CTL_HW && mib[1] == HW_NCPU) {
            sp_cpu_patch_buf(old, oldlen, sp_cpu_cfg.override, SP_CPU_SLOT_MIB_NCPU, "sysctl({CTL_HW, HW_NCPU})");
        } else if (n == 2 && mib[0] == CTL_HW && mib[1] == HW_AVAILCPU) {
            sp_cpu_patch_buf(old, oldlen, sp_cpu_cfg.override, SP_CPU_SLOT_MIB_AVAILCPU, "sysctl({CTL_HW, HW_AVAILCPU})");
        } else {
            int e = errno;
            char name[128];
            mib_name(mib, n, name, sizeof name);
            errno = e;
            int val = 0, slot = 0;
            if (sp_cpu_lookup_sysctl(&sp_cpu_cfg, name, &val, &slot)) {
                char asked[160];
                snprintf(asked, sizeof asked, "sysctl(%s)", name);
                sp_cpu_patch_buf(old, oldlen, val, slot, asked);
            }
        }
    }
    if (tracing && FROM_CLIENT) {
        int e = errno;
        char name[128], v[160] = "";
        mib_name(mib, n, name, sizeof name);
        if (!r && oldlen) sysctl_value(v, sizeof v, name, old, *oldlen);
        TRACE("ident: sysctl(%s) = %d %s %s", name, r, ERR(r < 0), v);
        errno = e;
    }
    return r;
}

int sp_sysctlbyname(const char *name, void *old, size_t *oldlen, void *new, size_t newlen) __asm__("_sysctlbyname");
int sp_sysctlbyname(const char *name, void *old, size_t *oldlen, void *new, size_t newlen) {
    REAL(int (*)(const char *, void *, size_t *, void *, size_t), "sysctlbyname");
    int r = fn(name, old, oldlen, new, newlen);
    if (__builtin_expect(sp_cpu_cfg.override > 0, 0) && !r && !new && !newlen && old && oldlen &&
        (*oldlen == 4 || *oldlen == 8) && name && FROM_CLIENT) {
        int val = 0, slot = 0;
        if (sp_cpu_lookup_sysctl(&sp_cpu_cfg, name, &val, &slot)) {
            sp_cpu_patch_buf(old, oldlen, val, slot, name);
        }
    }
    if (tracing && FROM_CLIENT) {
        int e = errno;
        char v[160] = "";
        if (!r && oldlen) sysctl_value(v, sizeof v, name, old, *oldlen);
        TRACE("ident: sysctlbyname(\"%s\") = %d %s %s", name, r, ERR(r < 0), v);
        errno = e;
    }
    return r;
}

long sp_sysconf(int name) __asm__("_sysconf");
long sp_sysconf(int name) {
    REAL(long (*)(int), "sysconf");
    long r = fn(name);
    if (__builtin_expect(sp_cpu_cfg.override > 0, 0) && r > 0 &&
        (name == _SC_NPROCESSORS_CONF || name == _SC_NPROCESSORS_ONLN) && FROM_CLIENT) {
        int slot = (name == _SC_NPROCESSORS_CONF) ? SP_CPU_SLOT_SC_CONF : SP_CPU_SLOT_SC_ONLN;
        const char *asked = (name == _SC_NPROCESSORS_CONF) ? "sysconf(_SC_NPROCESSORS_CONF)"
                                                           : "sysconf(_SC_NPROCESSORS_ONLN)";
        sp_cpu_log_once(slot, asked, (long long)r, sp_cpu_cfg.override);
        return sp_cpu_cfg.override;
    }
    return r;
}

// Interface names and address families; addresses (incl. link-layer/MAC) as hashes.
int sp_getifaddrs(struct ifaddrs **out) __asm__("_getifaddrs");
int sp_getifaddrs(struct ifaddrs **out) {
    REAL(int (*)(struct ifaddrs **), "getifaddrs");
    int r = fn(out);
    if (tracing && FROM_CLIENT) {
        int e = errno, count = 0;
        for (struct ifaddrs *i = r ? NULL : *out; i; i = i->ifa_next) count++;
        TRACE("ident: getifaddrs() = %d %s, %d entries", r, ERR(r < 0), count);
        for (struct ifaddrs *i = r ? NULL : *out; i; i = i->ifa_next) {
            const struct sockaddr *a = i->ifa_addr;
            const void *bytes = NULL;
            size_t len = 0;
            if (a && a->sa_family == AF_INET) bytes = &((const struct sockaddr_in *)(const void *)a)->sin_addr, len = 4;
            else if (a && a->sa_family == AF_INET6) bytes = &((const struct sockaddr_in6 *)(const void *)a)->sin6_addr, len = 16;
            else if (a && a->sa_family == AF_LINK) {
                const struct sockaddr_dl *d = (const void *)a;
                bytes = LLADDR(d), len = d->sdl_alen;
            }
            vlog("  ident: if %s flags 0x%x family %d addr %zu B #%08x\n", i->ifa_name, i->ifa_flags,
                 a ? a->sa_family : -1, len, len ? ihash(bytes, len) : 0);
        }
        errno = e;
    }
    return r;
}

int sp_gethostname(char *name, size_t len) __asm__("_gethostname");
int sp_gethostname(char *name, size_t len) {
    REAL(int (*)(char *, size_t), "gethostname");
    int r = fn(name, len);
    if (FROM_CLIENT)
        TRACE("ident: gethostname() = %d %s, %zu chars #%08x", r, ERR(r < 0), r ? 0 : strnlen(name, len),
              r ? 0 : ihash(name, strnlen(name, len)));
    return r;
}

int sp_uname(struct utsname *u) __asm__("_uname");
int sp_uname(struct utsname *u) {
    REAL(int (*)(struct utsname *), "uname");
    int r = fn(u);
    if (!r && FROM_CLIENT)
        TRACE("ident: uname() = %s %s %s, nodename %zu chars #%08x", u->sysname, u->release, u->machine,
              strlen(u->nodename), ihash(u->nodename, strlen(u->nodename)));
    return r;
}

int sp_statfs(const char *path, struct statfs *b) __asm__("_statfs");
int sp_statfs(const char *path, struct statfs *b) {
    REAL(int (*)(const char *, struct statfs *), "statfs");
    int r = fn(path, b);
    if (FROM_CLIENT)
        TRACE("ident: statfs(\"%s\") = %d %s, %s on %s, fsid #%08x", path, r, ERR(r < 0), r ? "" : b->f_fstypename,
              r ? "" : b->f_mntonname, r ? 0 : ihash(&b->f_fsid, sizeof b->f_fsid));
    return r;
}

int sp_ioctl(int fd, unsigned long req, ...) __asm__("_ioctl");
int sp_ioctl(int fd, unsigned long req, ...) {
    REAL(int (*)(int, unsigned long, ...), "ioctl");
    va_list ap;
    va_start(ap, req);
    void *arg = va_arg(ap, void *);
    va_end(ap);
    int r = fn(fd, req, arg);
    if (FROM_CLIENT) TRACE("ident: ioctl(%d, 0x%lx) = %d %s", fd, req, r, ERR(r < 0));
    return r;
}

unsigned sp_if_nametoindex(const char *name) __asm__("_if_nametoindex");
unsigned sp_if_nametoindex(const char *name) {
    REAL(unsigned (*)(const char *), "if_nametoindex");
    unsigned r = fn(name);
    if (FROM_CLIENT) TRACE("ident: if_nametoindex(\"%s\") = %u", name, r);
    return r;
}

// The client's exits. Each deletes a login.txt still there first: _exit and _Exit skip atexit handlers,
// and exit (the client's own fatal-error path, its "damaged installation" dialog's) gets it gone before
// the client's destructors, any of which could crash or hang, run.
#define EXIT_CALL(name, sym) \
    __attribute__((noreturn)) void sp_##name(int status) __asm__(sym); \
    void sp_##name(int status) { \
        REAL(void (*)(int), #name); \
        TRACE(#name "(%d)", status); \
        login_exiting("the client's " #name "()"); \
        fn(status); \
        __builtin_unreachable(); \
    }
EXIT_CALL(exit, "_exit")
EXIT_CALL(_exit, "__exit")
EXIT_CALL(_Exit, "__Exit")

// Crash reports. The client's own Mach exception handler catches a crash, suspends every thread and
// then never finishes on visionOS: the app freezes (and its audio with it) with nothing logged, since
// a suspended thread may hold stdio's or dyld's lock. The handler's first step is task_threads, so
// that call, if another thread is stopped on a fault, logs every thread straight to fd 2 (registers,
// fault address, stack as image + offset from an image list snapshot), then ends the process 10 s later.
// Each image is listed by its __TEXT's range, and a frame is named by the image whose __TEXT holds it, or
// as a bare address. Taking the nearest image start below a frame instead named the client's frames
// libspAppKit+<hundreds of MB> (an iPad's report): the client wasn't in the snapshot. Dlopened after
// every system library, it's last in dyld's list, which the old 1024 entries may not have reached, so
// it's named from `text` (found when it loaded) before the list is looked at, and the list is longer.
#define CRASH_IMAGES 4096
static struct { uintptr_t start, len; const char *name; } crash_images[CRASH_IMAGES];
static uint32_t crash_nimages;

// An image's __TEXT, as its address and size. The header is __TEXT's first bytes (file offset 0), so the
// slide is the header's address less the segment's vmaddr, for a shared-cache library too. Reads only
// the load commands: async-signal-safe.
static int image_text(const struct mach_header *h, uintptr_t *start, uintptr_t *len) {
    const struct mach_header_64 *mh = (const void *)h;
    if (!mh || mh->magic != MH_MAGIC_64) return 0;
    const struct load_command *lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        const struct segment_command_64 *seg = (const void *)lc;
        if (lc->cmd == LC_SEGMENT_64 && !strcmp(seg->segname, "__TEXT")) {
            *start = (uintptr_t)h;
            *len = seg->vmsize;
            return 1;
        }
    }
    return 0;
}

static void crash_say(const char *fmt, ...) {
    char buf[256];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    write(2, buf, n < (int)sizeof buf ? n : (int)sizeof buf - 1);
}

// A frame as client+offset (into its __TEXT, as the handler's own line and the other shims' caller
// offsets are), image+offset (into the image's __TEXT, its header), or a bare address when no image
// holds it (generated code, a stale frame pointer).
static void crash_frame(int i, uintptr_t pc) {
    if (text_len && pc - text < text_len) {
        crash_say("    %2d client+0x%lx\n", i, pc - text);
        return;
    }
    for (uint32_t k = 0; k < crash_nimages; k++)
        if (pc - crash_images[k].start < crash_images[k].len) {
            const char *slash = strrchr(crash_images[k].name, '/');
            crash_say("    %2d %s+0x%lx\n", i, slash ? slash + 1 : crash_images[k].name, pc - crash_images[k].start);
            return;
        }
    crash_say("    %2d 0x%lx\n", i, pc);
}

// ESR of a thread stopped on a fault (exception class other than a syscall), else 0.
static uint32_t crash_fault(thread_act_t t, uint64_t *far) {
    arm_exception_state64_t ex;
    mach_msg_type_number_t count = ARM_EXCEPTION_STATE64_COUNT;
    if (thread_get_state(t, ARM_EXCEPTION_STATE64, (thread_state_t)&ex, &count) || !ex.__esr) return 0;
    if (ex.__esr >> 26 == 0x15) return 0;  // SVC: a thread waiting in the kernel
    *far = ex.__far;
    return ex.__esr;
}

static void crash_stack(thread_act_t t) {
    arm_thread_state64_t st;
    mach_msg_type_number_t count = ARM_THREAD_STATE64_COUNT;
    if (thread_suspend(t) != KERN_SUCCESS) return;
    if (thread_get_state(t, ARM_THREAD_STATE64, (thread_state_t)&st, &count) == KERN_SUCCESS) {
        uint64_t far;
        uint32_t esr = crash_fault(t, &far);
        if (esr) crash_say("    FAULT: far 0x%llx esr 0x%x\n", far, esr);
        // x1 as a string too: in objc_msgSend it's the selector.
        char sel[64];
        vm_size_t got;
        if (vm_read_overwrite(mach_task_self(), (vm_address_t)st.__x[1], sizeof sel - 1, (vm_address_t)sel, &got)) sel[0] = 0;
        sel[sizeof sel - 1] = 0;
        for (int i = 0; sel[i]; i++)
            if (sel[i] < 0x20 || sel[i] > 0x7e) { sel[0] = 0; break; }
        crash_say("    x0 0x%llx x1 0x%llx '%s' x2 0x%llx\n", st.__x[0], st.__x[1], sel, st.__x[2]);
        int n = 0;
        crash_frame(n++, (uintptr_t)arm_thread_state64_get_pc(st));
        crash_frame(n++, (uintptr_t)arm_thread_state64_get_lr(st));
        uintptr_t *fp = (uintptr_t *)arm_thread_state64_get_fp(st);
        for (; fp && n < 40 && !((uintptr_t)fp & 7); fp = (uintptr_t *)fp[0]) {
            uintptr_t frame[2];
            if (vm_read_overwrite(mach_task_self(), (vm_address_t)fp, sizeof frame, (vm_address_t)frame, &got)) break;
            if (!frame[1]) break;
            crash_frame(n++, frame[1]);
            if (frame[0] <= (uintptr_t)fp) break;
        }
    }
    thread_resume(t);
}

static void *crash_end(void *arg) {
    // Scrub login.txt immediately rather than waiting for the crash reporting delay: a crash before the
    // client read login.txt has no atexit. Errno as a number, since strerror isn't safe here.
    int e = login_scrub(1);
    if (e == 0) crash_say("[sp:System] crash: login.txt was still there; deleted\n");
    else if (e > 0 && e != ENOENT) crash_say("[sp:System] crash: login.txt was still there; couldn't delete it: errno %d\n", e);
    sleep(10);
    crash_say("[sp:System] crash: ending the process\n");
    REAL(void (*)(int), "_exit");
    fn(1);
    return NULL;
}

kern_return_t sp_task_threads(task_t task, thread_act_array_t *list, mach_msg_type_number_t *count)
    __asm__("_task_threads");
kern_return_t sp_task_threads(task_t task, thread_act_array_t *list, mach_msg_type_number_t *count) {
    REAL(kern_return_t (*)(task_t, thread_act_array_t *, mach_msg_type_number_t *), "task_threads");
    kern_return_t r = fn(task, list, count);
    static atomic_flag once = ATOMIC_FLAG_INIT;
    if (r || !FROM_CLIENT || task != mach_task_self()) return r;
    thread_act_t self = mach_thread_self();
    int crashed = 0;
    uint64_t far;
    for (mach_msg_type_number_t i = 0; i < *count && !crashed; i++)
        crashed = (*list)[i] != self && crash_fault((*list)[i], &far);
    if (crashed && !atomic_flag_test_and_set(&once)) {
        uint32_t n = _dyld_image_count();
        crash_nimages = 0;
        for (uint32_t k = 0; k < n && crash_nimages < CRASH_IMAGES; k++) {
            const char *name = _dyld_get_image_name(k);
            if (name && image_text(_dyld_get_image_header(k), &crash_images[crash_nimages].start, &crash_images[crash_nimages].len))
                crash_images[crash_nimages++].name = name;
        }
        if (client_name && crash_nimages < CRASH_IMAGES) {
            crash_images[crash_nimages].start = text;
            crash_images[crash_nimages].len = text_len;
            crash_images[crash_nimages++].name = client_name;
        }
        crash_say("[sp:System] crash: the client's exception handler (+0x%lx) is running; %u threads:\n", CALLER, *count);
        if (n > CRASH_IMAGES) crash_say("[sp:System] crash: only the first %u of %u images are listed\n", CRASH_IMAGES, n);
        for (mach_msg_type_number_t i = 0; i < *count; i++) {
            if ((*list)[i] == self) continue;
            crash_say("  thread %u:\n", i);
            crash_stack((*list)[i]);
        }
        pthread_t t;
        pthread_create(&t, NULL, crash_end, NULL);
    }
    mach_port_deallocate(mach_task_self(), self);
    return r;
}

__attribute__((noreturn)) void sp_abort(void) __asm__("_abort");
void sp_abort(void) {
    REAL(void (*)(void), "abort");
    TRACE("abort()%s", "");
    fn();
    __builtin_unreachable();
}

// While tracing, every Objective-C exception is logged as it's thrown (libobjc's preprocessor hook,
// looked up at run time so libspSystem doesn't link libobjc).
typedef void *(*objc_preprocessor)(void *exc);
static objc_preprocessor next_preprocessor;

static void *log_exception(void *exc) {
    static void *(*msg)(void *, void *);
    static void *(*sel)(const char *);
    if (!msg) {
        void *objc = dlopen("/usr/lib/libobjc.A.dylib", RTLD_NOLOAD | RTLD_LAZY);
        msg = sp_real_dlsym(objc, "objc_msgSend");
        sel = sp_real_dlsym(objc, "sel_registerName");
    }
    void *desc = msg(exc, sel("description"));
    const char *s = desc ? ((const char *(*)(void *, void *))msg)(desc, sel("UTF8String")) : NULL;
    vlog("objc exception thrown: %s\n", s ? s : "(no description)");
    // Where from: image + offset per frame (the client's frames show as wow-<flavor>+0x...).
    void *pcs[16];
    int n = backtrace(pcs, 16);
    for (int i = 1; i < n; i++) {
        Dl_info info;
        if (sp_dladdr(pcs[i], &info) && info.dli_fname)
            vlog("    %2d %s+0x%lx %s\n", i, strrchr(info.dli_fname, '/') + 1,
                 (unsigned long)((char *)pcs[i] - (char *)info.dli_fbase), info.dli_sname ? info.dli_sname : "");
        else
            vlog("    %2d %p\n", i, pcs[i]);
    }
    return next_preprocessor ? next_preprocessor(exc) : exc;
}

#if !TARGET_OS_OSX
// stderr also goes to Documents/spconsole.log, so a run's log can be fetched from the device even when
// devicectl's --console capture misses it. Each line in the file starts with the local time. The last
// 5 launches are kept (spconsole.1.log is the one before). A thread copies a pipe that replaces fd 2
// to both the original stderr and the file. A crash can lose what's still in the pipe.
static int console_out = -1, console_file = -1;

static void *console_tee(void *pipe_fd) {
    char buf[4096], stamp[16];
    int line_start = 1;
    for (;;) {
        ssize_t n = read((int)(intptr_t)pipe_fd, buf, sizeof buf);
        if (n <= 0) return NULL;
        write(console_out, buf, n);
        for (ssize_t i = 0; i < n;) {
            if (line_start) {
                time_t now = time(NULL);
                struct tm tm;
                write(console_file, stamp, strftime(stamp, sizeof stamp, "%H:%M:%S ", localtime_r(&now, &tm)));
            }
            char *nl = memchr(buf + i, '\n', n - i);
            ssize_t end = nl ? nl - buf + 1 : n;
            write(console_file, buf + i, end - i);
            line_start = nl != NULL;
            i = end;
        }
    }
}

// Builds before this one had the AppKit shim log every key with what it typed (spevent.m's sp_post), so
// their logs can hold a password typed into the game's login form. The first start of a build that
// leaves typed text out deletes every one of them, once, before the rotation, so this launch's own log is
// the only one left. Library/spconsole-cleared marks it done, created exclusively before anything is
// deleted: a later start finds it and deletes nothing, and a start that can't create it deletes nothing
// either, so this build's own logs are never deleted. The number deleted, or -1 when nothing was tried.
static int console_clear_old(void) {
    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/Library/spconsole-cleared", getenv("HOME"));
    int mark = ((int (*)(const char *, int, ...))real("open"))(path, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (mark < 0) return -1;
    close(mark);
    int (*unlink_fn)(const char *) = real("unlink");
    int n = 0;
    for (int i = 0; i <= 5; i++) {
        snprintf(path, sizeof path, i ? "%s/Documents/spconsole.%d.log" : "%s/Documents/spconsole.log", getenv("HOME"), i);
        if (unlink_fn(path) == 0) n++;
    }
    return n;
}

static void console_tee_start(void) {
    char path[PATH_MAX];
    char from[PATH_MAX];
    int cleared = console_clear_old();
    for (int i = 4; i >= 0; i--) {
        snprintf(from, sizeof from, i ? "%s/Documents/spconsole.%d.log" : "%s/Documents/spconsole.log", getenv("HOME"), i);
        snprintf(path, sizeof path, "%s/Documents/spconsole.%d.log", getenv("HOME"), i + 1);
        ((int (*)(const char *, const char *))real("rename"))(from, path);
    }
    snprintf(path, sizeof path, "%s/Documents/spconsole.log", getenv("HOME"));
    console_file = ((int (*)(const char *, int, ...))real("open"))(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    int fds[2];
    if (console_file < 0 || pipe(fds)) return;
    console_out = dup(2);
    dup2(fds[1], 2);
    close(fds[1]);
    pthread_t t;
    pthread_create(&t, NULL, console_tee, (void *)(intptr_t)fds[0]);
    pthread_detach(t);
    if (cleared >= 0) vlog("console: deleted %d log(s) from before typed keys were left out\n", cleared);
}

// Logs the app's memory footprint (what jetsam counts) and what's left before its limit, every
// second while it moves by 128 MB or more: visionOS SIGKILLs an app over its limit without a report.
extern size_t os_proc_available_memory(void);

static void *memory_watch(void *unused) {
    (void)unused;
    pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);
    uint64_t last = 0;
    int stable_ticks = 0;
    for (;;) {
        task_vm_info_data_t vm;
        mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) == KERN_SUCCESS &&
            (vm.phys_footprint > last + (128 << 20) || vm.phys_footprint + (128 << 20) < last)) {
            last = vm.phys_footprint;
            stable_ticks = 0;
            vlog("memory: footprint %llu MB, %zu MB available\n", vm.phys_footprint >> 20,
                 os_proc_available_memory() >> 20);
        } else if (stable_ticks < 10) {
            stable_ticks++;
        }
        // Poll every 1 s during loading / active footprint swings, relaxing to 5 s once steady.
        sleep(stable_ticks >= 10 ? 5 : 1);
    }
}

static void memory_watch_start(void) {
    pthread_t t;
    pthread_create(&t, NULL, memory_watch, NULL);
    pthread_detach(t);
}
#endif

// A copy of libdispatch's dispatch_queue_offsets, for lldb. On every module it adds, lldb asks the
// stub (debugserver) which symbols it wants; debugserver asks for this one, and lldb can't find it in
// libdispatch (read from device memory without symbols), so it repeats the exchange for all ~940
// modules after the prepare attach, ~32 s over Wi-Fi. Once lldb answers one lookup it stops asking,
// and it finds this one in its local copy of this library. The client never imports it.
__attribute__((visibility("default"))) unsigned char dispatch_queue_offsets[64];

__attribute__((constructor)) static void sp_init(void) {
    if (pthread_key_create(&sp_sig_key, NULL) == 0)
        atomic_store_explicit(&sp_sig_key_ready, 1, memory_order_release);
    real_longjmp_fn = real("longjmp");
    real__longjmp_fn = real("_longjmp");
    real_siglongjmp_fn = real("siglongjmp");
#if !TARGET_OS_OSX
    console_tee_start();
    memory_watch_start();
    // visionOS tears down a backgrounded app's sockets. A few seconds after the window closed, the
    // client closed its TLS connections, the write raised SIGPIPE, and its default action killed the
    // process. Ignored, as iOS apps do, so the write fails with EPIPE instead. A handler the client
    // installs itself still takes over.
    struct sigaction ignore = {.sa_handler = SIG_IGN};
    ((int (*)(int, const struct sigaction *, struct sigaction *))real("sigaction"))(SIGPIPE, &ignore, NULL);
#endif
    void *dispatch = dlopen("/usr/lib/system/libdispatch.dylib", RTLD_NOLOAD | RTLD_LAZY);
    const void *offsets = dispatch ? sp_real_dlsym(dispatch, "dispatch_queue_offsets") : NULL;
    if (offsets) memcpy(dispatch_queue_offsets, offsets, sizeof dispatch_queue_offsets);
    tracing = getenv("SP_SYSTEM_TRACE") != NULL;
    sp_cpu_init();
    vlog("loaded, traced=%d\n", traced());
    if (tracing) {
        void *objc = dlopen("/usr/lib/libobjc.A.dylib", RTLD_NOLOAD | RTLD_LAZY);
        objc_preprocessor (*set)(objc_preprocessor) = objc ? sp_real_dlsym(objc, "objc_setExceptionPreprocessor") : NULL;
        if (set) next_preprocessor = set(log_exception);
        else vlog("objc_setExceptionPreprocessor not found\n");
    }
}

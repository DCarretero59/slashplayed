// Negative directory-listing cache for <install root>/Interface/ (included by spsystem.c, and tested
// standalone on the Mac). Answers ENOENT for missing files and missing subdirectories under Interface/
// without a kernel stat() syscall, while NEVER caching existing files' struct stat (size, mtime, mode)
// and NEVER answering for symlinks, non-directory intermediates, '.', '..', '//', or non-ASCII names on
// case-insensitive volumes.
//
// Freshness:
// - In-process mutations through libspSystem (open/openat with O_CREAT, fopen write modes, mkdir, rename,
//   unlink, rmdir) invalidate synchronously before returning.
// - External mutations (Files app, Finder, companion sync, NSFileManager) are caught by EVFILT_VNODE
//   (NOTE_WRITE | NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE | NOTE_ATTRIB | NOTE_LINK) on an O_EVTONLY fd
//   registered BEFORE readdir() starts, so no mutation during or after population can be missed.
//
// Set SP_STAT_CACHE=0 to disable (for A/B benchmarking or diagnostics).
#ifndef SP_STATCACHE_H
#define SP_STATCACHE_H

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>

#define SPSC_MAX_DIRS 64
#define SPSC_MAX_BYTES (512u * 1024u)
#define SPSC_MAX_DIR_ENTRIES 8192u
#define SPSC_MAX_DIR_ARENA (128u * 1024u)
#define SPSC_MAX_DEPTH 32

typedef struct {
    uint32_t name_off;
    uint16_t name_len;
    uint8_t d_type;
    uint8_t used;
} spsc_entry;

typedef struct {
    char *rel_path;       // relative to <to>/Interface ("" for Interface itself); lowercased if !case_sensitive
    size_t rel_len;
    uint64_t rel_hash;
    int evfd;             // O_EVTONLY fd registered on kq, or -1
    bool valid;
    bool populating;
    uint32_t dirty_gen;
    uint64_t last_used;
    char *arena;          // packed names (lowercased if !case_sensitive)
    spsc_entry *table;    // open-addressed hash table, size table_cap (power of 2, or 0 if empty)
    uint32_t table_cap;
    size_t mem_bytes;
} spsc_dir;

typedef struct {
    os_unfair_lock lock;
    _Atomic int ready;        // 0 = uninit, 1 = configured (kq lazy), 2 = running, -1 = disabled
    _Atomic int cwd_is_root;  // 1 when sp_chdir moved CWD to <to>
    int kq;
    bool case_sensitive;
    char root[PATH_MAX];
    size_t root_len;
    char iface[PATH_MAX];
    size_t iface_len;
    int max_dirs;
    size_t total_bytes;
    uint64_t lru_clock;
    int (*real_open)(const char *, int, ...);
    int (*real_close)(int);
    uint64_t dir_hashes[SPSC_MAX_DIRS];  // compact L1-hot hash table (0 = empty, valid hashes have bit 0 set)
    spsc_dir dirs[SPSC_MAX_DIRS];
} spsc_state;

static spsc_state spsc = {.lock = OS_UNFAIR_LOCK_INIT, .kq = -1};

static inline unsigned char spsc_lower(unsigned char c) {
    return (c >= 'A' && c <= 'Z') ? (unsigned char)(c + ('a' - 'A')) : c;
}

static inline uint64_t spsc_hash(const char *s, size_t n, bool cs) {
    uint64_t h = 0xcbf29ce484222325ULL;
    if (cs) {
        for (size_t i = 0; i < n; i++) h = (h ^ (unsigned char)s[i]) * 0x100000001b3ULL;
    } else {
        for (size_t i = 0; i < n; i++) h = (h ^ spsc_lower((unsigned char)s[i])) * 0x100000001b3ULL;
    }
    return h;
}

static inline bool spsc_eq_stored(const char *stored, size_t slen, const char *q, size_t qlen, bool cs) {
    if (slen != qlen) return false;
    if (cs) return memcmp(stored, q, slen) == 0;
    for (size_t i = 0; i < slen; i++) {
        if ((unsigned char)stored[i] != spsc_lower((unsigned char)q[i])) return false;
    }
    return true;
}

static inline bool spsc_match_iface_prefix(const char *s, bool cs) {
    if (cs) return memcmp(s, "Interface", 9) == 0;
    static const char lower_iface[9] = "interface";
    for (int i = 0; i < 9; i++) {
        if (spsc_lower((unsigned char)s[i]) != (unsigned char)lower_iface[i]) return false;
    }
    return true;
}

// Clears a slot's contents and closes its O_EVTONLY fd (which automatically removes its EVFILT_VNODE).
// Caller holds spsc.lock. Does NOT touch dirty_gen or populating.
static void spsc_dir_clear_locked(spsc_dir *d) {
    int idx = (int)(d - spsc.dirs);
    spsc.dir_hashes[idx] = 0;
    if (d->evfd >= 0) {
        spsc.real_close(d->evfd);
        d->evfd = -1;
    }
    free(d->rel_path);
    free(d->arena);
    free(d->table);
    d->rel_path = NULL;
    d->arena = NULL;
    d->table = NULL;
    d->rel_len = 0;
    d->rel_hash = 0;
    d->table_cap = 0;
    d->valid = false;
    if (spsc.total_bytes >= d->mem_bytes) spsc.total_bytes -= d->mem_bytes;
    else spsc.total_bytes = 0;
    d->mem_bytes = 0;
}

// Whether `child` is equal to `ancestor` or a descendant of `ancestor` (relative paths under Interface/).
static bool spsc_is_same_or_descendant(const char *child, size_t clen, const char *anc, size_t alen) {
    if (alen == 0) return true;  // "" is Interface itself: ancestor of everything
    if (clen < alen) return false;
    if (memcmp(child, anc, alen) != 0) return false;
    return clen == alen || child[alen] == '/';
}

static void spsc_invalidate_subtree_locked(const char *rel, size_t rel_len) {
    for (int i = 0; i < spsc.max_dirs; i++) {
        spsc_dir *d = &spsc.dirs[i];
        if (!d->rel_path && !d->valid && !d->populating && d->evfd < 0) continue;
        if (d->rel_path && spsc_is_same_or_descendant(d->rel_path, d->rel_len, rel, rel_len)) {
            d->dirty_gen++;
            if (!d->populating) spsc_dir_clear_locked(d);
            else d->valid = false;
        }
    }
}

static void spsc_invalidate_all_locked(void) {
    for (int i = 0; i < spsc.max_dirs; i++) {
        spsc_dir *d = &spsc.dirs[i];
        d->dirty_gen++;
        if (!d->populating) spsc_dir_clear_locked(d);
        else d->valid = false;
    }
}

static void *spsc_watch_run(void *unused) {
    (void)unused;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    struct kevent evs[16];
    for (;;) {
        int n = kevent(spsc.kq, NULL, 0, evs, 16, NULL);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (n == 0) continue;
        os_unfair_lock_lock(&spsc.lock);
        for (int i = 0; i < n; i++) {
            int idx = (int)(intptr_t)evs[i].udata;
            if (idx < 0 || idx >= spsc.max_dirs) continue;
            spsc_dir *d = &spsc.dirs[idx];
            if (d->evfd < 0 || (uintptr_t)d->evfd != evs[i].ident) continue;
            if (evs[i].fflags & (NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE | NOTE_ATTRIB)) {
                if (d->rel_path) {
                    char copy[PATH_MAX];
                    size_t clen = d->rel_len < sizeof copy - 1 ? d->rel_len : sizeof copy - 1;
                    memcpy(copy, d->rel_path, clen);
                    copy[clen] = 0;
                    spsc_invalidate_subtree_locked(copy, clen);
                } else {
                    spsc_invalidate_all_locked();
                }
            } else {
                // NOTE_WRITE or NOTE_LINK: entries inside this directory changed.
                d->dirty_gen++;
                if (!d->populating) spsc_dir_clear_locked(d);
                else d->valid = false;
            }
        }
        os_unfair_lock_unlock(&spsc.lock);
    }
    return NULL;
}

static void spsc_init(const char *to_dir, size_t to_dir_len,
                      int (*open_fn)(const char *, int, ...), int (*close_fn)(int)) {
    const char *env = getenv("SP_STAT_CACHE");
    if ((env && strcmp(env, "0") == 0) || !to_dir || !to_dir_len || !open_fn || !close_fn) {
        atomic_store_explicit(&spsc.ready, -1, memory_order_release);
        return;
    }
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) != 0 || rl.rlim_cur < 32) {
        atomic_store_explicit(&spsc.ready, -1, memory_order_release);
        return;
    }
    int cap = SPSC_MAX_DIRS;
    if (rl.rlim_cur != RLIM_INFINITY && rl.rlim_cur / 8 < (rlim_t)cap) {
        cap = (int)(rl.rlim_cur / 8);
    }
    if (cap < 4) {
        atomic_store_explicit(&spsc.ready, -1, memory_order_release);
        return;
    }
    while (to_dir_len > 1 && to_dir[to_dir_len - 1] == '/') to_dir_len--;
    if (to_dir_len + 10 >= PATH_MAX) {
        atomic_store_explicit(&spsc.ready, -1, memory_order_release);
        return;
    }
    os_unfair_lock_lock(&spsc.lock);
    memcpy(spsc.root, to_dir, to_dir_len);
    spsc.root[to_dir_len] = 0;
    spsc.root_len = to_dir_len;
    memcpy(spsc.iface, to_dir, to_dir_len);
    memcpy(spsc.iface + to_dir_len, "/Interface", 11);
    spsc.iface_len = to_dir_len + 10;
    spsc.max_dirs = cap;
    spsc.real_open = open_fn;
    spsc.real_close = close_fn;
    for (int i = 0; i < SPSC_MAX_DIRS; i++) spsc.dirs[i].evfd = -1;
    os_unfair_lock_unlock(&spsc.lock);
    atomic_store_explicit(&spsc.ready, 1, memory_order_release);
}

static bool spsc_ensure_running(void) {
    int st = atomic_load_explicit(&spsc.ready, memory_order_acquire);
    if (__builtin_expect(st == 2, 1)) return true;
    if (st <= 0) return false;
    os_unfair_lock_lock(&spsc.lock);
    st = atomic_load_explicit(&spsc.ready, memory_order_relaxed);
    if (st == 2) {
        os_unfair_lock_unlock(&spsc.lock);
        return true;
    }
    if (st != 1) {
        os_unfair_lock_unlock(&spsc.lock);
        return false;
    }
    long cs = pathconf(spsc.iface, _PC_CASE_SENSITIVE);
    if (cs < 0) {
        // Interface/ may not exist yet; do not permanently disable so a later mkdir("Interface") works.
        os_unfair_lock_unlock(&spsc.lock);
        return false;
    }
    int kq = kqueue();
    if (kq < 0) {
        atomic_store_explicit(&spsc.ready, -1, memory_order_release);
        os_unfair_lock_unlock(&spsc.lock);
        return false;
    }
    fcntl(kq, F_SETFD, FD_CLOEXEC);
    spsc.kq = kq;
    spsc.case_sensitive = (cs != 0);
    pthread_t t;
    if (pthread_create(&t, NULL, spsc_watch_run, NULL) != 0) {
        spsc.real_close(kq);
        spsc.kq = -1;
        atomic_store_explicit(&spsc.ready, -1, memory_order_release);
        os_unfair_lock_unlock(&spsc.lock);
        return false;
    }
    pthread_detach(t);
    atomic_store_explicit(&spsc.ready, 2, memory_order_release);
    os_unfair_lock_unlock(&spsc.lock);
    return true;
}

static void spsc_set_cwd_is_root(int is_root) {
    atomic_store_explicit(&spsc.cwd_is_root, is_root ? 1 : 0, memory_order_release);
}

static void spsc_invalidate_all(void) {
    if (atomic_load_explicit(&spsc.ready, memory_order_acquire) != 2) return;
    os_unfair_lock_lock(&spsc.lock);
    spsc_invalidate_all_locked();
    os_unfair_lock_unlock(&spsc.lock);
}

// Extracts the subpath inside <to>/Interface/ if `p` is eligible for caching, and validates every
// component (no '.', '..', '//', trailing '/', >NAME_MAX, or non-ASCII on case-insensitive volumes).
static bool spsc_extract_subpath(const char *p, size_t plen, bool cs, const char **sub_out, size_t *sub_len_out) {
    if (!p || plen == 0 || plen >= PATH_MAX) return false;
    const char *sub = NULL;
    size_t slen = 0;
    if (p[0] == '/') {
        if (plen <= spsc.iface_len + 1) return false;
        if (memcmp(p, spsc.root, spsc.root_len) != 0 || p[spsc.root_len] != '/') return false;
        if (!spsc_match_iface_prefix(p + spsc.root_len + 1, cs) || p[spsc.iface_len] != '/') return false;
        sub = p + spsc.iface_len + 1;
        slen = plen - (spsc.iface_len + 1);
    } else {
        if (!atomic_load_explicit(&spsc.cwd_is_root, memory_order_acquire)) return false;
        const char *q = p;
        size_t qlen = plen;
        if (qlen >= 2 && q[0] == '.' && q[1] == '/') {
            q += 2;
            qlen -= 2;
        }
        if (qlen <= 10 || !spsc_match_iface_prefix(q, cs) || q[9] != '/') return false;
        sub = q + 10;
        slen = qlen - 10;
    }
    if (slen == 0 || sub[slen - 1] == '/') return false;

    // Validate components in one linear pass.
    int depth = 0;
    size_t i = 0;
    while (i < slen) {
        size_t start = i;
        while (i < slen && sub[i] != '/') {
            if (!cs && (unsigned char)sub[i] >= 0x80) return false;
            i++;
        }
        size_t clen = i - start;
        if (clen == 0 || clen > NAME_MAX) return false;
        if (sub[start] == '.' && (clen == 1 || (clen == 2 && sub[start + 1] == '.'))) return false;
        if (++depth > SPSC_MAX_DEPTH) return false;
        if (i < slen) i++;  // skip '/'
    }
    *sub_out = sub;
    *sub_len_out = slen;
    return true;
}

// Synchronous invalidation after a mutating shim call. Fast O(1) bailout for non-Interface paths.
static void spsc_invalidate_path(const char *p) {
    if (atomic_load_explicit(&spsc.ready, memory_order_acquire) != 2 || !p || !p[0]) return;
    bool cs = spsc.case_sensitive;
    const char *sub = NULL;
    bool match = false;
    if (p[0] == '/') {
        size_t plen = strlen(p);
        if (plen >= spsc.root_len && memcmp(p, spsc.root, spsc.root_len) == 0) {
            if (plen == spsc.root_len || (p[spsc.root_len] == '/' &&
                (strstr(p + spsc.root_len, "..") != NULL ||
                 (plen >= spsc.iface_len && spsc_match_iface_prefix(p + spsc.root_len + 1, cs) &&
                  (plen == spsc.iface_len || p[spsc.iface_len] == '/'))))) {
                match = true;
                if (plen > spsc.iface_len + 1 && p[spsc.iface_len] == '/') sub = p + spsc.iface_len + 1;
            }
        } else if (strstr(p, "..") != NULL) {
            match = true;
        }
    } else {
        const char *q = p;
        if (q[0] == '.' && q[1] == '/') q += 2;
        if (strstr(q, "..") != NULL) {
            match = true;
        } else if (spsc_match_iface_prefix(q, cs) && (q[9] == 0 || q[9] == '/')) {
            match = true;
            if (q[9] == '/' && q[10]) sub = q + 10;
        }
    }
    if (!match) return;

    os_unfair_lock_lock(&spsc.lock);
    if (!sub || strstr(sub, "..") != NULL) {
        spsc_invalidate_all_locked();
    } else {
        // Normalize subpath (lowercase on CI volumes) and invalidate parent dir + any subtree at sub.
        char norm[PATH_MAX];
        size_t slen = strlen(sub);
        while (slen > 0 && sub[slen - 1] == '/') slen--;
        if (slen >= sizeof norm) {
            spsc_invalidate_all_locked();
        } else {
            for (size_t i = 0; i < slen; i++) norm[i] = cs ? sub[i] : (char)spsc_lower((unsigned char)sub[i]);
            norm[slen] = 0;
            // Invalidate the target itself (in case it is a directory being rmdir'd/renamed) and descendants.
            spsc_invalidate_subtree_locked(norm, slen);
            // Invalidate the immediate parent directory (whose entry list changed).
            char *last_slash = strrchr(norm, '/');
            size_t plen = last_slash ? (size_t)(last_slash - norm) : 0;
            uint64_t phash = spsc_hash(norm, plen, true) | 1ULL;
            for (int i = 0; i < spsc.max_dirs; i++) {
                if (spsc.dir_hashes[i] != phash) continue;
                spsc_dir *d = &spsc.dirs[i];
                if (d->rel_path && d->rel_len == plen &&
                    (plen == 0 || memcmp(d->rel_path, norm, plen) == 0)) {
                    d->dirty_gen++;
                    if (!d->populating) spsc_dir_clear_locked(d);
                    else d->valid = false;
                    break;
                }
            }
        }
    }
    os_unfair_lock_unlock(&spsc.lock);
}

// Caller holds spsc.lock. `norm_rel` is already lowercased when !case_sensitive; `rel_hash` has bit 0 set.
static int spsc_find_dir_locked(const char *norm_rel, size_t rel_len, uint64_t rel_hash) {
    for (int i = 0; i < spsc.max_dirs; i++) {
        if (spsc.dir_hashes[i] != rel_hash) continue;
        spsc_dir *d = &spsc.dirs[i];
        if (d->rel_path && d->rel_len == rel_len &&
            (rel_len == 0 || memcmp(d->rel_path, norm_rel, rel_len) == 0)) {
            return i;
        }
    }
    return -1;
}

// Lookup `name` (len `nlen`) in a valid directory's hash table. Returns 1 if found (with *out_type), 0 if absent.
static int spsc_dir_contains(const spsc_dir *d, const char *name, size_t nlen, bool cs, uint8_t *out_type) {
    if (d->table_cap == 0) return 0;
    uint32_t mask = d->table_cap - 1;
    uint32_t idx = (uint32_t)spsc_hash(name, nlen, cs) & mask;
    for (;;) {
        const spsc_entry *e = &d->table[idx];
        if (!e->used) return 0;
        if (spsc_eq_stored(d->arena + e->name_off, e->name_len, name, nlen, cs)) {
            if (out_type) *out_type = e->d_type;
            return 1;
        }
        idx = (idx + 1) & mask;
    }
}

// Populates a directory into the cache. `orig_rel` has the caller's original case (for open on CS volumes);
// `norm_rel` is normalized (lowercased on CI volumes). Returns slot index on success (with spsc.lock NOT held),
// or -1 on any failure (caller falls through to kernel stat).
static int spsc_populate(const char *orig_rel, const char *norm_rel, size_t rel_len, uint64_t rel_hash) {
    char full[PATH_MAX];
    if (rel_len == 0) {
        memcpy(full, spsc.iface, spsc.iface_len + 1);
    } else {
        if (spsc.iface_len + 1 + rel_len >= sizeof full) return -1;
        memcpy(full, spsc.iface, spsc.iface_len);
        full[spsc.iface_len] = '/';
        memcpy(full + spsc.iface_len + 1, orig_rel, rel_len);
        full[spsc.iface_len + 1 + rel_len] = 0;
    }

    int evfd = spsc.real_open(full, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (evfd < 0) return -1;
    struct stat evst;
    if (fstat(evfd, &evst) != 0 || !S_ISDIR(evst.st_mode) || !(evst.st_mode & S_IXUSR)) {
        spsc.real_close(evfd);
        return -1;
    }

    // Reserve a slot and register EVFILT_VNODE BEFORE reading directory entries.
    os_unfair_lock_lock(&spsc.lock);
    int slot = spsc_find_dir_locked(norm_rel, rel_len, rel_hash);
    if (slot >= 0) {
        if (spsc.dirs[slot].valid) {
            spsc.dirs[slot].last_used = ++spsc.lru_clock;
            os_unfair_lock_unlock(&spsc.lock);
            spsc.real_close(evfd);
            return slot;
        }
        if (spsc.dirs[slot].populating) {
            os_unfair_lock_unlock(&spsc.lock);
            spsc.real_close(evfd);
            return -1;
        }
        spsc_dir_clear_locked(&spsc.dirs[slot]);
    } else {
        // Find an empty slot or evict the least-recently-used non-populating slot.
        uint64_t oldest = UINT64_MAX;
        for (int i = 0; i < spsc.max_dirs; i++) {
            spsc_dir *d = &spsc.dirs[i];
            if (d->populating) continue;
            if (!d->valid && d->evfd < 0) {
                slot = i;
                break;
            }
            if (d->last_used < oldest) {
                oldest = d->last_used;
                slot = i;
            }
        }
        if (slot < 0) {
            os_unfair_lock_unlock(&spsc.lock);
            spsc.real_close(evfd);
            return -1;
        }
        spsc_dir_clear_locked(&spsc.dirs[slot]);
    }

    char *rel_copy = malloc(rel_len + 1);
    if (!rel_copy) {
        os_unfair_lock_unlock(&spsc.lock);
        spsc.real_close(evfd);
        return -1;
    }
    memcpy(rel_copy, norm_rel, rel_len);
    rel_copy[rel_len] = 0;

    struct kevent kev;
    EV_SET(&kev, evfd, EVFILT_VNODE, EV_ADD | EV_ENABLE | EV_CLEAR,
           NOTE_WRITE | NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE | NOTE_ATTRIB | NOTE_LINK,
           0, (void *)(intptr_t)slot);
    if (kevent(spsc.kq, &kev, 1, NULL, 0, NULL) != 0) {
        os_unfair_lock_unlock(&spsc.lock);
        free(rel_copy);
        spsc.real_close(evfd);
        return -1;
    }

    spsc_dir *d = &spsc.dirs[slot];
    d->rel_path = rel_copy;
    d->rel_len = rel_len;
    d->rel_hash = rel_hash;
    spsc.dir_hashes[slot] = rel_hash;
    d->evfd = evfd;
    d->valid = false;
    d->populating = true;
    d->mem_bytes = rel_len + 1;
    spsc.total_bytes += d->mem_bytes;
    uint32_t gen = ++d->dirty_gen;
    os_unfair_lock_unlock(&spsc.lock);

    // Read directory entries outside the lock.
    bool ok = false;
    bool cs = spsc.case_sensitive;
    char *arena = NULL;
    size_t arena_used = 0, arena_cap = 0;
    typedef struct { uint32_t off; uint16_t len; uint8_t type; } tmp_ent;
    tmp_ent *ents = NULL;
    uint32_t ent_count = 0, ent_cap = 0;

    int rdfd = spsc.real_open(full, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (rdfd >= 0) {
        struct stat rdst;
        if (fstat(rdfd, &rdst) == 0 && rdst.st_dev == evst.st_dev && rdst.st_ino == evst.st_ino) {
            DIR *dp = fdopendir(rdfd);
            if (dp) {
                rdfd = -1;  // owned by dp now
                ok = true;
                struct dirent *de;
                while ((de = readdir(dp)) != NULL) {
                    const char *nm = de->d_name;
                    size_t nlen = de->d_namlen;
                    if (nm[0] == '.' && (nlen == 1 || (nlen == 2 && nm[1] == '.'))) continue;
                    if (de->d_type == DT_UNKNOWN || nlen == 0 || nlen > NAME_MAX) {
                        ok = false;
                        break;
                    }
                    if (ent_count >= SPSC_MAX_DIR_ENTRIES || arena_used + nlen + 1 > SPSC_MAX_DIR_ARENA) {
                        ok = false;
                        break;
                    }
                    if (!cs) {
                        for (size_t k = 0; k < nlen; k++) {
                            if ((unsigned char)nm[k] >= 0x80) { ok = false; break; }
                        }
                        if (!ok) break;
                    }
                    if (arena_used + nlen + 1 > arena_cap) {
                        size_t ncap = arena_cap ? arena_cap * 2 : 1024;
                        while (ncap < arena_used + nlen + 1) ncap *= 2;
                        char *na = realloc(arena, ncap);
                        if (!na) { ok = false; break; }
                        arena = na;
                        arena_cap = ncap;
                    }
                    if (ent_count == ent_cap) {
                        uint32_t ncap = ent_cap ? ent_cap * 2 : 32;
                        tmp_ent *ne = realloc(ents, ncap * sizeof *ents);
                        if (!ne) { ok = false; break; }
                        ents = ne;
                        ent_cap = ncap;
                    }
                    uint32_t off = (uint32_t)arena_used;
                    if (cs) {
                        memcpy(arena + off, nm, nlen);
                    } else {
                        for (size_t k = 0; k < nlen; k++)
                            arena[off + k] = (char)spsc_lower((unsigned char)nm[k]);
                    }
                    arena[off + nlen] = 0;
                    arena_used += nlen + 1;
                    ents[ent_count++] = (tmp_ent){.off = off, .len = (uint16_t)nlen, .type = de->d_type};
                }
                closedir(dp);
            }
        }
        if (rdfd >= 0) spsc.real_close(rdfd);
    }

    spsc_entry *table = NULL;
    uint32_t table_cap = 0;
    if (ok && ent_count > 0) {
        table_cap = 8;
        while (table_cap < ent_count * 2) table_cap *= 2;
        table = calloc(table_cap, sizeof *table);
        if (!table) {
            ok = false;
        } else {
            uint32_t mask = table_cap - 1;
            for (uint32_t i = 0; i < ent_count; i++) {
                uint32_t idx = (uint32_t)spsc_hash(arena + ents[i].off, ents[i].len, true) & mask;
                while (table[idx].used) idx = (idx + 1) & mask;
                table[idx] = (spsc_entry){
                    .name_off = ents[i].off,
                    .name_len = ents[i].len,
                    .d_type = ents[i].type,
                    .used = 1,
                };
            }
        }
    }
    free(ents);

    size_t extra_bytes = (ok ? arena_cap : 0) + (size_t)table_cap * sizeof *table;
    os_unfair_lock_lock(&spsc.lock);
    d->populating = false;
    if (!ok || d->dirty_gen != gen || spsc.total_bytes + extra_bytes > SPSC_MAX_BYTES) {
        spsc_dir_clear_locked(d);
        os_unfair_lock_unlock(&spsc.lock);
        free(arena);
        free(table);
        return -1;
    }
    d->arena = arena;
    d->table = table;
    d->table_cap = table_cap;
    d->mem_bytes += extra_bytes;
    spsc.total_bytes += extra_bytes;
    d->valid = true;
    d->last_used = ++spsc.lru_clock;
    os_unfair_lock_unlock(&spsc.lock);
    return slot;
}

// Returns true ONLY when `p` is proven not to exist under <to>/Interface/ (errno = ENOENT).
// Returns false for existing files, symlinks, non-dir intermediates, invalid/unusual paths, or cache misses.
static bool spsc_is_missing(const char *p, size_t plen) {
    if (!spsc_ensure_running()) return false;
    bool cs = spsc.case_sensitive;
    const char *sub = NULL;
    size_t slen = 0;
    if (!spsc_extract_subpath(p, plen, cs, &sub, &slen)) return false;

    // Walk components from Interface/ down.
    char orig_rel[PATH_MAX], norm_rel[PATH_MAX];
    size_t rel_len = 0;
    size_t pos = 0;
    os_unfair_lock_lock(&spsc.lock);
    while (pos < slen) {
        size_t start = pos;
        while (pos < slen && sub[pos] != '/') pos++;
        size_t clen = pos - start;
        bool is_last = (pos == slen);
        if (pos < slen) pos++;  // skip '/'

        uint64_t rhash = spsc_hash(norm_rel, rel_len, true) | 1ULL;
        int slot = spsc_find_dir_locked(norm_rel, rel_len, rhash);
        if (slot < 0 || !spsc.dirs[slot].valid) {
            os_unfair_lock_unlock(&spsc.lock);
            int pop = spsc_populate(orig_rel, norm_rel, rel_len, rhash);
            if (pop < 0) return false;
            os_unfair_lock_lock(&spsc.lock);
            slot = spsc_find_dir_locked(norm_rel, rel_len, rhash);
            if (slot < 0 || !spsc.dirs[slot].valid) {
                os_unfair_lock_unlock(&spsc.lock);
                return false;
            }
        }
        spsc_dir *d = &spsc.dirs[slot];
        d->last_used = ++spsc.lru_clock;

        uint8_t dtype = 0;
        if (!spsc_dir_contains(d, sub + start, clen, cs, &dtype)) {
            os_unfair_lock_unlock(&spsc.lock);
            return true;  // Proven ENOENT!
        }
        // Component exists!
        if (is_last || dtype != DT_DIR) {
            os_unfair_lock_unlock(&spsc.lock);
            return false;  // Existing file/dir, symlink, or non-dir intermediate: ask kernel.
        }
        // Descend into subdirectory.
        if (rel_len > 0) {
            orig_rel[rel_len] = '/';
            norm_rel[rel_len] = '/';
            rel_len++;
        }
        memcpy(orig_rel + rel_len, sub + start, clen);
        if (cs) {
            memcpy(norm_rel + rel_len, sub + start, clen);
        } else {
            for (size_t k = 0; k < clen; k++)
                norm_rel[rel_len + k] = (char)spsc_lower((unsigned char)sub[start + k]);
        }
        rel_len += clen;
        orig_rel[rel_len] = 0;
        norm_rel[rel_len] = 0;
    }
    os_unfair_lock_unlock(&spsc.lock);
    return false;
}

#endif

// Pure-C portable policy & state tables for cellular TCP tuning, bulk download classification,
// and Wi-Fi/cellular interface-loss handoff detection in shims/system/spsystem.c.
// Kept free of Apple/Darwin-only headers so it can be unit- and sanitizer-tested on Linux.
#ifndef SP_NET_TUNE_H
#define SP_NET_TUNE_H

#include <arpa/inet.h>
#include <ctype.h>
#include <netinet/in.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#define SP_NET_MAX_SOCKETS       128
#define SP_NET_HOST_CACHE        64
#define SP_NET_BULK_RX_THRESHOLD (1024ULL * 1024ULL)  // 1 MiB received on port 80/443 -> bulk/rLEDBAT
#define SP_NET_HANDOFF_GRACE_NS  (8ULL * 1000000000ULL)   // 8 s grace so brief Wi-Fi flaps survive
#define SP_NET_HANDOFF_WINDOW_NS (12ULL * 1000000000ULL)  // 12 s watch window after a path transition

// Cellular-safe TCP keepalive parameters: 60 s idle probes keep carrier CGNAT/NAT64 mappings
// alive while tolerating up to 180 s (60 + 15 * 8) of 1-bar cellular blackout without dropping.
#define SP_NET_KEEPIDLE_SEC      60
#define SP_NET_KEEPINTVL_SEC     15
#define SP_NET_KEEPCNT           8

typedef struct {
    uint8_t family;      // AF_INET or AF_INET6
    uint8_t bytes[16];   // 4 bytes for AF_INET, 16 bytes for AF_INET6
    uint8_t flags;       // bit 0 = seen as bulk host, bit 1 = seen as non-bulk host
} sp_net_addr_tag;

typedef struct {
    int fd;              // -1 when slot is unused
    uint16_t remote_port;
    uint8_t family;      // AF_INET or AF_INET6
    uint8_t is_bulk;     // 0 = interactive/unknown, 1 = classified bulk download
    uint8_t bulk_applied;// 1 when NET_SERVICE_TYPE_BK is currently active on this socket
    uint8_t has_local;   // 1 once non-wildcard local source address was captured
    uint8_t shutdown_sent;
    uint8_t local_addr[16];
    uint64_t missing_since_ns;
    uint32_t id;         // sp_net_links': a number no other connection of the run gets
} sp_net_sock_entry;

static inline bool sp_net_sockaddr_bytes(const struct sockaddr *sa,
                                         uint8_t *family_out,
                                         uint8_t bytes_out[16],
                                         uint16_t *port_out) {
    if (!sa) return false;
    memset(bytes_out, 0, 16);
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *in = (const struct sockaddr_in *)sa;
        *family_out = AF_INET;
        memcpy(bytes_out, &in->sin_addr, 4);
        if (port_out) *port_out = ntohs(in->sin_port);
        return true;
    }
    if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)sa;
        *family_out = AF_INET6;
        memcpy(bytes_out, &in6->sin6_addr, 16);
        if (port_out) *port_out = ntohs(in6->sin6_port);
        return true;
    }
    return false;
}

static inline bool sp_net_addr_equal(uint8_t fa, const uint8_t a[16], uint8_t fb, const uint8_t b[16]) {
    if (fa != fb) return false;
    return memcmp(a, b, fa == AF_INET ? 4 : 16) == 0;
}

static inline bool sp_net_addr_is_unspecified(uint8_t family, const uint8_t bytes[16]) {
    size_t n = family == AF_INET ? 4 : 16;
    for (size_t i = 0; i < n; i++)
        if (bytes[i] != 0) return false;
    return true;
}

// Skip loopback (127.0.0.0/8, ::1) and Slashplayed's loopback VPN addresses (10.7.0.1, 10.7.1.1).
static inline bool sp_net_addr_is_local_special(uint8_t family, const uint8_t bytes[16]) {
    if (family == AF_INET) {
        if (bytes[0] == 127) return true;
        if (bytes[0] == 10 && bytes[1] == 7 && (bytes[2] == 0 || bytes[2] == 1) && bytes[3] == 1)
            return true;
        return false;
    }
    if (family == AF_INET6) {
        // ::1
        for (int i = 0; i < 15; i++)
            if (bytes[i] != 0) return false;
        return bytes[15] == 1;
    }
    return true;
}

// Case-insensitive host suffix match against a comma-separated list (e.g. from $SP_NET_BULK_HOSTS).
static inline bool sp_net_host_matches_list(const char *host, const char *csv) {
    if (!host || !host[0] || !csv || !csv[0]) return false;
    size_t hlen = strlen(host);
    const char *p = csv;
    while (*p) {
        while (*p == ',' || *p == ' ' || *p == '\t') p++;
        const char *start = p;
        while (*p && *p != ',') p++;
        const char *end = p;
        while (end > start && (end[-1] == ' ' || end[-1] == '\t')) end--;
        size_t plen = (size_t)(end - start);
        if (plen > 0 && hlen >= plen) {
            const char *tail = host + (hlen - plen);
            bool eq = true;
            for (size_t i = 0; i < plen; i++) {
                if (tolower((unsigned char)tail[i]) != tolower((unsigned char)start[i])) {
                    eq = false;
                    break;
                }
            }
            // Match exact hostname or subdomain boundary (".suffix").
            if (eq && (hlen == plen || host[hlen - plen - 1] == '.' || start[0] == '.'))
                return true;
        }
    }
    return false;
}

// Records a resolved IP in the ring cache. If the same IP is ever observed under both bulk and
// non-bulk hostnames (shared CDN/auth edge), both bits are set so sp_net_tag_is_bulk returns false.
static inline void sp_net_tag_record(sp_net_addr_tag cache[SP_NET_HOST_CACHE],
                                     uint32_t *cursor,
                                     uint8_t family,
                                     const uint8_t bytes[16],
                                     bool bulk) {
    uint8_t bit = bulk ? 1u : 2u;
    for (int i = 0; i < SP_NET_HOST_CACHE; i++) {
        if (cache[i].family && sp_net_addr_equal(cache[i].family, cache[i].bytes, family, bytes)) {
            cache[i].flags |= bit;
            return;
        }
    }
    uint32_t idx = (*cursor)++ % SP_NET_HOST_CACHE;
    cache[idx].family = family;
    memcpy(cache[idx].bytes, bytes, 16);
    cache[idx].flags = bit;
}

// Returns true iff `bytes` was positively identified as bulk and never seen under a non-bulk host.
static inline bool sp_net_tag_is_bulk(const sp_net_addr_tag cache[SP_NET_HOST_CACHE],
                                      uint8_t family,
                                      const uint8_t bytes[16]) {
    for (int i = 0; i < SP_NET_HOST_CACHE; i++) {
        if (cache[i].family && sp_net_addr_equal(cache[i].family, cache[i].bytes, family, bytes))
            return cache[i].flags == 1u;
    }
    return false;
}

// Evaluates handoff grace timer for one tracked interactive socket. Returns true exactly once when
// the socket's bound local source address has been absent from active interfaces for >= grace_ns.
static inline bool sp_net_check_addr_loss(sp_net_sock_entry *e,
                                          bool addr_still_present,
                                          uint64_t now_ns,
                                          uint64_t grace_ns) {
    if (!e || e->fd < 0 || e->is_bulk || !e->has_local || e->shutdown_sent) return false;
    if (addr_still_present) {
        e->missing_since_ns = 0;
        return false;
    }
    if (e->missing_since_ns == 0) {
        e->missing_since_ns = now_ns ? now_ns : 1ULL;
        return false;
    }
    if (now_ns >= e->missing_since_ns && (now_ns - e->missing_since_ns) >= grace_ns) {
        e->shutdown_sent = 1;
        return true;
    }
    return false;
}

// Darwin cellular baseband interfaces are named pdp_ip0, pdp_ip1, etc.
static inline bool sp_net_iface_is_cellular(const char *ifname) {
    return ifname && strncmp(ifname, "pdp_ip", 6) == 0;
}

// Decides whether bulk downloads should run under NET_SERVICE_TYPE_BK (rLEDBAT).
// - force_always (SP_NET_CELLULAR_ONLY=0): throttle on both Wi-Fi and cellular.
// - path_cellular >= 0 (live nw_path_monitor): throttle on cellular/hotspot (1), full speed on Wi-Fi (0).
// - path_cellular < 0 (standalone CLI run without monitor): fall back to active pdp_ip* interface check.
static inline bool sp_net_should_throttle_bulk(int path_cellular, bool force_always, bool iface_cellular) {
    if (force_always) return true;
    if (path_cellular >= 0) return path_cellular != 0;
    return iface_cellular;
}

// Computes the next condvar wait duration for sp_net_watch (-1 = sleep indefinitely until signaled,
// 0 = scan immediately, >0 = timed wait in ms). Steady Wi-Fi with local addresses captured returns -1
// so background polling uses zero wakeups and zero getifaddrs() syscalls.
static inline int sp_net_watch_next_wait_ms(int sock_count,
                                            int path_cellular,
                                            bool force_always,
                                            bool need_local,
                                            bool any_missing,
                                            bool in_handoff_window,
                                            bool path_dirty) {
    if (path_dirty) return 0;
    if (sock_count <= 0) return -1;
    if (need_local || any_missing || in_handoff_window) return 2000;
    if (path_cellular == 0 && !force_always) return -1;
    return 2000;
}

#endif

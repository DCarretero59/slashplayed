// The client's TCP connections as another shim may see them (sp_net_links in spsystem.c, for spstay.m in the AppKit
// shim): a number for each and its counts, never an address, a host, or a port.
#ifndef SP_NET_LINKS_H
#define SP_NET_LINKS_H

#include <stdbool.h>
#include <stdint.h>

typedef struct {
    uint32_t id;       // never used twice in a run, as a file descriptor is
    bool open, web;    // web: a download or other web traffic, not the game's own connection
    bool by_game;      // not open: the client ended it, not the server or the network
    uint64_t in, out;  // bytes since it connected
    uint32_t unread;   // bytes received that the client hasn't read yet
} sp_net_link;

// Who ended a connection, from its TCP state (netinet/tcp_fsm.h, which iOS lacks) before the client closes its
// socket: established, or finished on this side first (FIN_WAIT_1, CLOSING, FIN_WAIT_2, TIME_WAIT), it's the
// client. Otherwise the other end finished first or the connection was reset, and the client only cleans up. One
// that spsystem.c's watch shut down (cut) had lost its network.
#define SP_NET_ESTABLISHED 4
static inline bool sp_net_ended_by_game(int state, bool cut) {
    return !cut && (state == SP_NET_ESTABLISHED || state == 6 || state == 7 || state == 9 || state == 10);
}

#endif

// SP_POWER_METER=<seconds> (1: 10, 5 to 60; off by default): the whole phone's power, once a stats window.
//
// The app can't read the battery's current itself: its sandbox gives out only whether there's a battery and
// whether it's plugged in, and UIDevice's level moves in steps. The on-device helper can, through the
// diagnostics relay (helper/Power.swift). This is the app's side: it starts the helper for the game's length,
// takes its readings over a loopback connection, and turns them into the "power:" line. The AppKit shim's stats
// thread calls sp_power_window as each window ends (spstats.m), so nothing here runs on the main thread, and
// the readings' own thread sleeps in read() between them.
//
// Two figures for the watts. "system" is the phone's own running total of its load, so it covers all of the
// time between two readings. "battery" is the current times the voltage at each reading, averaged. Unplugged they
// should agree; plugged in, the battery's isn't what the phone uses, and the line says so.
//
// A helper that ends by itself (the VPN off, the relay gone) is started again a window later, then after 2, 4, and
// so on; after SPW_TRIES in a row with no reading, no more. How to read the line: docs/internals/shims.md.
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <math.h>
#include <netinet/in.h>
#include <os/lock.h>
#include <poll.h>
#include <pthread.h>
#include <stddef.h>
#include <sys/socket.h>
#include <unistd.h>

BOOL sp_jit_power(NSDictionary *meter, void (^done)(NSDictionary *reply));  // spjit.m

enum { SPW_TRIES = 5, SPW_SILENT = 2 };  // failed starts in a row; windows without a reading before a restart

// One reading, as the helper sends it. What it didn't have is NAN.
typedef struct {
    double mA, mV, celsius, mAh, fullmAh, plugged, charging, updated;  // updated: the gauge's own clock, Unix seconds
    double load, loads;           // the running total of the system's load (mW), and how many went into it
    double cpu, kb, leftkb;       // the helper's own cost: CPU time (us), footprint, and what's left of its limit
} spw_reading;

// A window's worth.
typedef struct {
    spw_reading first, last;  // first: the window before's last one, or in the very first window its own first
    int readings, updates;    // how many came, and how many had a new gauge time
    double mA, mW;            // sums over the readings
    double age;               // the gauge's age when the window ended, seconds
} spw_window;

static os_unfair_lock spw_lock = OS_UNFAIR_LOCK_INIT;
static spw_window spw_now;
static int spw_fd = -1;                    // the helper's connection
static BOOL spw_running, spw_stopped;      // a request is out; the game is quitting
static NSString *spw_why;                  // why the last helper ended
static int spw_failed, spw_wait, spw_quiet;  // failed starts in a row, windows until the next, windows without a reading

// The switch's seconds, 0 for off.
static double spw_every(const char *s) {
    double v = s ? strtod(s, NULL) : 0;
    return !(v > 0) ? 0 : v == 1 ? 10 : v < 5 ? 5 : v > 60 ? 60 : v;
}

static spw_reading spw_parse(const char *line) {
    spw_reading r;
    static const struct { const char *name; size_t at; } fields[] = {
        {"InstantAmperage", offsetof(spw_reading, mA)}, {"Voltage", offsetof(spw_reading, mV)},
        {"Temperature", offsetof(spw_reading, celsius)}, {"AppleRawCurrentCapacity", offsetof(spw_reading, mAh)},
        {"AppleRawMaxCapacity", offsetof(spw_reading, fullmAh)}, {"ExternalConnected", offsetof(spw_reading, plugged)},
        {"IsCharging", offsetof(spw_reading, charging)}, {"UpdateTime", offsetof(spw_reading, updated)},
        {"AccumulatedSystemLoad", offsetof(spw_reading, load)}, {"SystemLoadAccumulatorCount", offsetof(spw_reading, loads)},
        {"meterCPU", offsetof(spw_reading, cpu)}, {"meterKB", offsetof(spw_reading, kb)}, {"meterLeftKB", offsetof(spw_reading, leftkb)},
    };
    for (size_t i = 0; i < sizeof r / sizeof(double); i++) ((double *)&r)[i] = NAN;
    for (const char *p = line; *p;) {
        size_t name = strcspn(p, "= \n"), all = strcspn(p, " \n");
        if (p[name] == '=')
            for (size_t i = 0; i < sizeof fields / sizeof *fields; i++)
                if (strlen(fields[i].name) == name && !strncmp(p, fields[i].name, name))
                    *(double *)((char *)&r + fields[i].at) = strtod(p + name + 1, NULL);
        p += all;
        p += strspn(p, " \n");
    }
    r.celsius /= 100;
    return r;
}

static void spw_add(spw_window *w, spw_reading r) {
    if (isnan(r.mV)) return;
    BOOL known = !isnan(w->last.mV);
    if (known && isnan(w->first.mV)) w->first = w->last;
    if (!known || r.updated != w->last.updated) w->updates++;
    w->readings++;
    w->mA += r.mA;
    w->mW += r.mA * r.mV / 1000;
    w->last = r;
}

// The next window begins where this one's last reading left off.
static spw_window spw_next(const spw_window *w) {
    spw_window n = {.first = w->last, .last = w->last};
    return n;
}

static spw_window spw_none(void) {
    spw_window n = {0};
    n.first = n.last = spw_parse("");
    return n;
}

// "power: 4.62 W (system, 31 s) | battery -1103 mA at 4.210 V, 4.64 W, 2913 of 4870 mAh, 33.1 C | unplugged | …"
static NSString *spw_text(const spw_window *w, double secs) {
    const spw_reading *a = &w->first, *b = &w->last;
    double loads = b->loads - a->loads, load = (b->load - a->load) / loads / 1000;
    BOOL system = loads > 0 && load >= 0;  // false for NAN, and for a gauge that started over
    double battery = -w->mW / w->readings / 1000;
    BOOL plugged = b->plugged > 0 || b->charging > 0 || a->plugged > 0;
    NSMutableString *s = [NSMutableString stringWithString:@"power: "];
    if (system) [s appendFormat:@"%.2f W (system, %.0f samples)", load, loads];
    else if (!plugged && !isnan(battery)) [s appendFormat:@"%.2f W (battery)", battery];
    else [s appendString:@"unknown"];
    [s appendString:@" | battery"];
    if (!isnan(w->mA)) [s appendFormat:@" %.0f mA at %.3f V, %.2f W", w->mA / w->readings, b->mV / 1000, battery];
    else [s appendFormat:@" %.3f V", b->mV / 1000];
    if (!isnan(b->mAh)) [s appendFormat:@", %.0f of %.0f mAh", b->mAh, b->fullmAh];
    if (!isnan(b->celsius)) [s appendFormat:@", %.1f C", b->celsius];
    [s appendString:b->charging > 0 ? @" | CHARGING, the battery's watts aren't the phone's use"
                    : plugged       ? @" | PLUGGED IN, the battery's watts aren't the phone's use"
                    : isnan(b->plugged) ? @" | charger unknown" : @" | unplugged"];
    [s appendFormat:@" | %d readings in %.0f s, %d new", w->readings, secs, w->updates];
    if (!isnan(b->updated)) [s appendFormat:@", the last %.0f s old", w->age];
    if (b->cpu >= a->cpu) [s appendFormat:@" | helper %.0f ms cpu, %.0f MB, %.0f left", (b->cpu - a->cpu) / 1000, b->kb / 1024, b->leftkb / 1024];
    return s;
}

// ---- the helper's connection

// Takes the helper's connection and its readings, until either end closes. `listener` is this thread's to close.
static void spw_serve(int listener, NSString *token) {
    struct pollfd p = {.fd = listener, .events = POLLIN};
    int c = poll(&p, 1, 30000) > 0 ? accept(listener, NULL, NULL) : -1;
    close(listener);
    FILE *in = c >= 0 ? fdopen(c, "r") : NULL;
    if (!in) {
        if (c >= 0) close(c);
        return;
    }
    // The helper sends the token first; anything else on this port gets nothing.
    char line[1024];
    struct timeval tv = {.tv_sec = 5}, forever = {0};
    setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    BOOL ours = fgets(line, sizeof line, in) && [@(line) isEqual:[token stringByAppendingString:@"\n"]];
    setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &forever, sizeof forever);
    os_unfair_lock_lock(&spw_lock);
    if (spw_stopped) ours = NO;
    if (ours) spw_fd = c;
    os_unfair_lock_unlock(&spw_lock);
    while (ours && fgets(line, sizeof line, in)) {
        spw_reading r = spw_parse(line);
        os_unfair_lock_lock(&spw_lock);
        spw_add(&spw_now, r);
        spw_failed = 0;
        os_unfair_lock_unlock(&spw_lock);
    }
    os_unfair_lock_lock(&spw_lock);
    if (spw_fd == c) spw_fd = -1;
    os_unfair_lock_unlock(&spw_lock);
    fclose(in);
}

static void spw_ended(NSDictionary *reply) {
    os_unfair_lock_lock(&spw_lock);
    spw_running = NO;
    spw_why = reply ? reply[@"summary"] ?: @"the helper said nothing" : @"the helper didn't answer";
    spw_wait = 1 << MIN(spw_failed, 6);
    spw_failed = [reply[@"rejected"] boolValue] ? SPW_TRIES : spw_failed + 1;  // a refused record won't be taken later
    os_unfair_lock_unlock(&spw_lock);
}

static void spw_start(double every) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t len = sizeof a;
    if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 1) || getsockname(fd, (struct sockaddr *)&a, &len)) {
        NSString *why = [NSString stringWithFormat:@"no loopback listener: errno %d", errno];
        if (fd >= 0) close(fd);
        spw_ended(@{@"summary": why});
        return;
    }
    NSString *token = NSUUID.UUID.UUIDString;
    [NSThread detachNewThreadWithBlock:^{
        pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
        spw_serve(fd, token);
    }];
    NSDictionary *meter = @{@"meterPort": @(ntohs(a.sin_port)), @"meterToken": token, @"meterEvery": @(every)};
    if (!sp_jit_power(meter, ^(NSDictionary *reply) { spw_ended(reply); }))
        spw_ended(@{@"summary": @"no pairing record", @"rejected": @YES});
}

// A stats window ended: its line, and the helper started when it isn't running. The shim's stats thread only.
// `used`: nothing in the launcher calls it, and -dead_strip would drop it (the shim finds it with dlsym).
__attribute__((used, visibility("default"))) void sp_power_window(double secs, void (*say)(const char *)) {
    static double every = -1;
    if (every < 0) {
        every = spw_every(getenv("SP_POWER_METER"));
        if (every) say([NSString stringWithFormat:@"power: reading the battery's gauge every %g s through the helper", every].UTF8String);
    }
    if (!every) return;
    os_unfair_lock_lock(&spw_lock);
    if (spw_stopped) {
        os_unfair_lock_unlock(&spw_lock);
        return;
    }
    static BOOL begun;
    if (!begun) begun = YES, spw_now = spw_none();
    spw_window w = spw_now;
    spw_now = spw_next(&w);
    BOOL start = !spw_running && spw_failed < SPW_TRIES && --spw_wait <= 0;
    NSString *why = spw_why;
    BOOL running = spw_running, over = !running && !start && spw_failed >= SPW_TRIES;
    spw_quiet = running && !w.readings ? spw_quiet + 1 : 0;
    if (spw_quiet >= SPW_SILENT && spw_fd >= 0) shutdown(spw_fd, SHUT_RDWR);  // the helper ends, and is started again
    if (start) spw_running = YES;
    os_unfair_lock_unlock(&spw_lock);
    if (w.readings) {
        w.age = NSDate.date.timeIntervalSince1970 - w.last.updated;
        say(spw_text(&w, secs).UTF8String);
    } else if (running || why) {
        static BOOL said;
        if (!over || !said) say([NSString stringWithFormat:@"power: no reading (%@)%s", running ? @"the helper hasn't sent one" : why,
                                                           over ? "; not trying again" : ""].UTF8String);
        said = over;
    }
    if (start) spw_start(every);
}

// The game is quitting: the helper goes now, since with WireGuard its reflector has the port the relaunch's needs.
void sp_power_stop(void) {
    os_unfair_lock_lock(&spw_lock);
    spw_stopped = YES;
    if (spw_fd >= 0) shutdown(spw_fd, SHUT_RDWR);
    os_unfair_lock_unlock(&spw_lock);
}

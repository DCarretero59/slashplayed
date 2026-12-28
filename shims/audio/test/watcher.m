// The render-callback watcher of spaudiotoolbox.m, on the Mac, driven by callbacks of our own on a thread that
// plays the audio thread (no AudioUnit, no sound). One case per process, since the watcher starts once:
//   clang -fobjc-arc -O1 -Wno-objc-root-class -framework Foundation shims/audio/test/watcher.m -o watcher
//   ./watcher <quiet|burst|hang|cap>       # exits 1 with a line on stdout when the case fails
// The companion's AudioWatcherTests builds and runs it. Add -fsanitize=thread to look for races
// (with TSAN_OPTIONS=report_thread_leaks=0: nothing joins the watcher).
#include <unistd.h>
#include <stdatomic.h>

// Counts the watcher's polls by length: its wakeups, without depending on how busy the Mac is.
static atomic_int polls_close, polls_idle;
static int counted_usleep(useconds_t us) {
    atomic_fetch_add(us <= 2000 ? &polls_close : &polls_idle, 1);
    return usleep(us);
}
#define usleep counted_usleep
#include "../../generated/libspAudioToolbox.m"
#undef usleep

static atomic_int callback_ms;  // how long the next callback runs; -1 never returns
static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static SPStatus render(void *ref, uint32_t *flags, const void *ts, uint32_t bus, uint32_t frames, void *list) {
    int ms = callback_ms;
    if (ms < 0) for (;;) pause();
    for (uint64_t end = now_ns() + ms * 1000000ull; now_ns() < end;) {}
    return 0;
}

static void play(int callbacks) {
    float data[1024] = {0};
    struct { uint32_t n, pad, channels, bytes; float *data; } list = {1, 0, 2, sizeof data, data};
    uint32_t flags = 0;
    sp_callbacks[0] = (SPRenderCallback){render, NULL};
    for (int i = 0; i < callbacks; i++) {
        sp_watched_render(&sp_callbacks[0], &flags, NULL, 0, 512, &list);
        usleep(10000);
    }
}

// As if the last long callback were longer ago than the watcher keeps looking closely.
static void go_quiet(void) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    sp_callback_slow = mach_absolute_time() - (SP_WATCH_CLOSELY_S + 1) * 1000000000ull * tb.denom / tb.numer;
    usleep(150000);  // the poll in progress ends
}

static void *hang(void *arg) {
    callback_ms = -1;
    play(1);
    return NULL;
}

static FILE *captured;  // stderr, where sp_stub_log writes
static int stacks(void) {
    // From the line's start: under Xcode's test host os_log prints to stderr too, the same text after a prefix.
    static const char line_start[] = "[sp:AudioToolbox] stub hit: render callback running";
    fflush(stderr);
    rewind(captured);
    int n = 0;
    for (char line[4096]; fgets(line, sizeof line, captured);) n += !strncmp(line, line_start, strlen(line_start));
    fseek(captured, 0, SEEK_END);
    return n;
}

#define CHECK(ok, ...) do { if (!(ok)) { printf("FAILED: " __VA_ARGS__); puts(""); return 1; } } while (0)

int main(int argc, char **argv) {
    const char *mode = argc > 1 ? argv[1] : "";
    captured = tmpfile();
    dup2(fileno(captured), STDERR_FILENO);
    sp_audio_start_diag_watcher();
    play(20);
    CHECK(polls_close > 0 && polls_idle == 0, "the first seconds aren't watched closely");
    go_quiet();
    polls_close = polls_idle = 0;
    int before = stacks();  // a busy Mac can stretch a healthy callback past the limit
    if (!strcmp(mode, "quiet")) {
        uint64_t t0 = now_ns();
        play(150);
        int most = (now_ns() - t0) / 1000000 / (SP_WATCH_IDLE_US / 1000) + 2;
        CHECK(stacks() > before || (polls_close == 0 && polls_idle > 0 && polls_idle <= most),
              "healthy output: %d close and %d idle polls (at most %d)", polls_close, polls_idle, most);
    } else if (!strcmp(mode, "burst")) {
        // Every callback overruns, as when the client mixed at rate 0: the stacks come, though it was quiet.
        callback_ms = 40;
        play(50);
        CHECK(stacks() > before, "no stack in 50 callbacks of 40 ms");
        CHECK(polls_close > 0, "an overrun didn't make the watcher look closely");
    } else if (!strcmp(mode, "hang")) {
        pthread_t t;
        pthread_create(&t, NULL, hang, NULL);
        for (int i = 0; i < 50 && stacks() == before; i++) usleep(100000);
        CHECK(stacks() == before + 1, "a callback that never returns: %d stacks", stacks() - before);
        usleep(500000);
        CHECK(stacks() == before + 1, "the same callback was logged again: %d stacks", stacks() - before);
    } else if (!strcmp(mode, "cap")) {
        callback_ms = 40;
        play(150);
        CHECK(stacks() == 6, "%d stacks, not 6", stacks());
        int polls = polls_close + polls_idle;
        play(10);
        CHECK(polls_close + polls_idle == polls, "the watcher still runs after 6 stacks");
    } else {
        printf("usage: %s <quiet|burst|hang|cap>\n", argv[0]);
        return 2;
    }
    puts("ok");
    return 0;
}

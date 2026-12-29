// What the "stats:", "frames:", and "gap:" lines are made of, spframe.h and spframe.m themselves, on the Mac:
//   clang -fobjc-arc -O1 -framework Foundation -framework Metal shims/appkit/test/frame.m -o frame && ./frame
// It has thread sanitizer runs too (-fsanitize=thread). Exits 1 with a line on stdout per failed check. The GPU times and frames are made up.
#import <Foundation/Foundation.h>
#include "../spframe.m"
#include <math.h>

static int failed;
#define CHECK(cond, ...) do { if (!(cond)) { failed++; printf("line %d: %s: ", __LINE__, #cond); printf(__VA_ARGS__); puts(""); } } while (0)
#define NEAR(a, b) CHECK(fabs((double)(a) - (double)(b)) < 1e-6, "%g, not %g", (double)(a), (double)(b))
#define HAS(text, part) CHECK(strstr(text, part), "%s", text)

@interface Buffer : NSObject
@property MTLCommandBufferStatus status;
@property CFTimeInterval GPUStartTime, GPUEndTime;
@end
static _Atomic int alive;
@implementation Buffer
- (instancetype)init { alive++; return [super init]; }
- (void)dealloc { alive--; }
@end
static Buffer *buffer(double start, double end) {
    Buffer *b = [Buffer new];
    b.status = MTLCommandBufferStatusCompleted, b.GPUStartTime = start, b.GPUEndTime = end;
    return b;
}
static void commit(Buffer *b) { sp_stats_record_commit((id)b); }

// Six frames 20 ms apart. Each has two buffers side by side, 0 to 10 ms and 5 to 15 (presents): 15 ms busy, 20 summed.
static int frames_of(spf_interval *v, int frames, double busy_to) {
    int n = 0;
    for (int f = 0; f < frames; f++) {
        double t = 100 + f * 0.020;
        v[n++] = (spf_interval){t + 0.005, t + busy_to, f, true};
        v[n++] = (spf_interval){t, t + 0.010, f, false};
    }
    return n;
}

static void test_union(void) {
    spf_interval v[64];
    spf_gpu g = {0};
    CHECK(spf_add_look(v, frames_of(v, 6, 0.015), &g), "six frames are enough");
    CHECK(g.frames == 3, "%u", g.frames);  // of 0-5: the first only starts the clock, the last two are the tail
    NEAR(g.window, 0.060);
    NEAR(g.busy, 0.045);
    NEAR(g.sum, 0.060);
    NEAR(g.span, 0.045);
    CHECK(spf_add_look(v, frames_of(v, 6, 0.015), &g) && g.frames == 6, "looks add up");
    NEAR(g.busy, 0.090);

    // Each frame's work runs into the next one's: always busy, and never more than always.
    g = (spf_gpu){0};
    CHECK(spf_add_look(v, frames_of(v, 6, 0.045), &g), "");
    NEAR(g.busy, g.window);
    CHECK(g.sum > g.busy * 1.5, "sum %g", g.sum);

    // One long buffer over many short ones: the short ones add nothing, and don't pull the end back.
    g = (spf_gpu){0};
    int n = frames_of(v, 6, 0.015);
    v[n++] = (spf_interval){100, 100.2, 0, false};
    CHECK(spf_add_look(v, n, &g), "");
    NEAR(g.busy, g.window);

    // The tail's frames count for what they ran beside the measured ones.
    g = (spf_gpu){0};
    n = frames_of(v, 6, 0.015);
    v[n++] = (spf_interval){100.055, 100.060, 5, false};  // a hole after frame 2, filled by frame 5
    CHECK(spf_add_look(v, n, &g), "");
    NEAR(g.busy, 0.050);

    g = (spf_gpu){0};
    CHECK(!spf_add_look(v, frames_of(v, 3, 0.015), &g) && !g.window, "three frames are too few");
    CHECK(!spf_add_look(v, 0, &g), "none");
}

static void test_buckets(void) {
    uint64_t ms[] = {17, 25, 34, 50};
    for (int i = 0; i < 4; i++) {
        CHECK(spf_bucket(ms[i] * 1000000) == i, "%llu ms", ms[i]);
        CHECK(spf_bucket(ms[i] * 1000000 + 1) == i + 1, "over %llu ms", ms[i]);
    }
}

static void test_causes(void) {
    struct { spf_gap g; spf_cause why; } t[] = {
        {{.gap = 100, .gpu = 95, .main_cpu = 20, .drawable = 90}, SPF_GPU},      // the drawable wait is the GPU's doing
        {{.gap = 100, .gpu = 60, .main_cpu = 96}, SPF_MAIN},                     // both busy: the longer
        {{.gap = 100, .gpu = 96, .main_cpu = 60}, SPF_GPU},
        {{.gap = 100, .gpu = 40, .main_cpu = 30, .presenter_cpu = 80}, SPF_PRESENTER},
        {{.gap = 100, .gpu = 10, .main_cpu = 5, .drawable = 80}, SPF_DRAWABLE},
        {{.gap = 100, .main_cpu = 10, .read_mb = 8}, SPF_FILES},
        {{.gap = 100, .main_cpu = 10, .grown_mb = 200}, SPF_MEMORY},
        {{.gap = 100, .main_cpu = 10}, SPF_WAITING},
        {{.gap = 100, .main_cpu = 10, .presenter_cpu = 40}, SPF_MIXED},
        {{.gap = 100, .main_cpu = 99, .warned = true}, SPF_MEMORY},
        {{.gap = 9000, .main_cpu = 8999, .away = true, .warned = true}, SPF_AWAY},
    };
    for (size_t i = 0; i < sizeof t / sizeof *t; i++)
        CHECK(spf_why(&t[i].g) == t[i].why, "%zu: %s, not %s", i, spf_cause_names[spf_why(&t[i].g)], spf_cause_names[t[i].why]);
}

static void test_energy(void) {
    // Normal window: 30 s, 1800 frames, 60 J total (2000 mW, 33.33 mJ/frame), 45 J fast (1500 mW, 25.0 mJ/frame).
    spf_energy e = spf_compute_energy(true, 10000000000ull, 70000000000ull,
                                      5000000000ull, 50000000000ull, 30.0, 1800);
    CHECK(e.valid && e.fast_valid, "both valid");
    NEAR(e.mw, 2000.0);
    NEAR(e.mj_frame, 60000.0 / 1800.0);
    NEAR(e.fast_mw, 1500.0);
    NEAR(e.fast_mj_frame, 25.0);

    // Counter goes backwards: must not underflow, reported as invalid.
    e = spf_compute_energy(true, 70000000000ull, 10000000000ull, 50000000000ull, 5000000000ull, 30.0, 1800);
    CHECK(!e.valid && !e.fast_valid && e.mw == 0 && e.mj_frame == 0 && e.fast_mw == 0 && e.fast_mj_frame == 0,
          "backwards counters stay 0");

    // Only fast counter goes backwards while total advances.
    e = spf_compute_energy(true, 10000000000ull, 40000000000ull, 50000000000ull, 5000000000ull, 30.0, 1000);
    CHECK(e.valid && !e.fast_valid, "total valid, fast backwards");
    NEAR(e.mw, 1000.0);
    NEAR(e.mj_frame, 30.0);

    // Zero-length or negative window: invalid, no division by zero.
    e = spf_compute_energy(true, 0, 60000000000ull, 0, 45000000000ull, 0.0, 1800);
    CHECK(!e.valid && !e.fast_valid && e.mw == 0 && e.fast_mw == 0, "zero-length window");
    e = spf_compute_energy(true, 0, 60000000000ull, 0, 45000000000ull, -1.0, 1800);
    CHECK(!e.valid && !e.fast_valid, "negative window");

    // Failed proc_pid_rusage call: invalid.
    e = spf_compute_energy(false, 0, 60000000000ull, 0, 45000000000ull, 30.0, 1800);
    CHECK(!e.valid && !e.fast_valid, "failed call");

    // Unchanged counters (zero delta): omitted.
    e = spf_compute_energy(true, 5000000000ull, 5000000000ull, 2000000000ull, 2000000000ull, 30.0, 1800);
    CHECK(!e.valid && !e.fast_valid, "zero delta");

    // Zero frames: mW is valid, mJ/frame stays 0 without NaN/inf.
    e = spf_compute_energy(true, 0, 30000000000ull, 0, 15000000000ull, 30.0, 0);
    CHECK(e.valid && e.fast_valid, "zero frames still has mW");
    NEAR(e.mw, 1000.0);
    NEAR(e.mj_frame, 0.0);
    NEAR(e.fast_mw, 500.0);
    NEAR(e.fast_mj_frame, 0.0);
}

static void test_text(void) {
    char s[1024];
    spf_window w = {.secs = 30, .frames = 1000, .bucket = {1, 2, 3, 4, 5}, .looks = 6, .drawable_ms = 1500, .drawable_main_ms = 500,
                    .drawable_worst_ms = 48, .cpu_known = true, .cpu_ms = 60000, .fast_ms = 45000, .runnable_ms = 63000, .main_ms = 26000,
                    .presenter_ms = 9000, .instructions = 180e9, .cycles = 162e9, .fast_instructions = 162e9, .fast_cycles = 135e9,
                    .energy = spf_compute_energy(true, 0, 60000000000ull, 0, 45000000000ull, 30.0, 1000),
                    .main_priority = 47, .main_qos = 0x21, .main_core = {25, [5] = 75}};
    w.gpu = (spf_gpu){.window = 2, .busy = 1.5, .sum = 6, .span = 3, .frames = 100};
    w.causes[SPF_MAIN] = 4, w.causes[SPF_GPU] = 1;
    spf_gpu_text(&w, 21000, s, sizeof s);
    CHECK(!strcmp(s, "gpu busy 75% (15.0 ms/frame, 21000 buffers)"), "%s", s);
    spf_frames_text(&w, s, sizeof s);
    HAS(s, "frames: <=17 ms 1, <=25 2, <=34 3, <=50 4, over 5 | gpu span 30.0 ms, overlap 4.0x (6 looks) | ");
    HAS(s, "| nextDrawable 1.5 ms/frame (main 0.5), longest 48 | cpu ms/frame: main 26.0, presenter 9.0, all 60.0, waiting for a core 3.0 | ");
    HAS(s, "| 180.0 M instructions/frame, 75% of cpu time on fast cores (3.00 GHz, 1.2 per cycle), slow 1.80 GHz, 0.7 | ");
    HAS(s, "| main priority 47, qos 0x21, on cores 0:25% 5:75% | cpu energy 2000 mW (60.0 mJ/frame), fast 1500 mW (45.0 mJ/frame) | gaps: gpu busy 1, main busy 4");
    // Only total energy nonzero: fast omitted.
    spf_window total_only = w;
    total_only.energy = spf_compute_energy(true, 0, 60000000000ull, 0, 0, 30.0, 1000);
    spf_frames_text(&total_only, s, sizeof s);
    HAS(s, "| cpu energy 2000 mW (60.0 mJ/frame) | gaps:");
    CHECK(!strstr(s, ", fast "), "%s", s);
    // What a device doesn't give is "?", not 0; and no division by it.
    spf_window none = {.secs = 30};
    spf_gpu_text(&none, 0, s, sizeof s);
    CHECK(!strcmp(s, "gpu busy ?% (? ms/frame, 0 buffers)"), "%s", s);
    spf_frames_text(&none, s, sizeof s);
    HAS(s, "main ?, presenter ?, all ?, waiting for a core ? | ? M instructions/frame, ?% of cpu time on fast cores (? GHz, ? per cycle), slow ? GHz, ?");
    HAS(s, "on cores ?");
    CHECK(!strstr(s, "nan") && !strstr(s, "inf") && !strstr(s, "gaps") && !strstr(s, "cpu energy"), "%s", s);
    // Zero frames with nonzero energy: mW shown, mJ/frame is "?".
    spf_window no_frames = {.secs = 30, .energy = spf_compute_energy(true, 0, 30000000000ull, 0, 0, 30.0, 0)};
    spf_frames_text(&no_frames, s, sizeof s);
    HAS(s, "| cpu energy 1000 mW (? mJ/frame)");
    CHECK(!strstr(s, "nan") && !strstr(s, "inf"), "%s", s);
    // The widest figures still fit the buffer spstats.m gives them.
    w.presenter_is_main = true;
    for (int i = 0; i < SPF_CAUSES; i++) w.causes[i] = 100000;
    for (int i = 0; i < 16; i++) w.main_core[i] = 1000;
    spf_frames_text(&w, s, sizeof s);
    HAS(s, "presenter = main");
    HAS(s, "mixed 100000");
    char tiny[20] = "";
    spf_frames_text(&w, tiny, sizeof tiny);
    CHECK(strlen(tiny) == 19, "%s", tiny);
}

// Frames through the commit and present hooks, as the client's: 3 buffers, the last presents.
static void frame(int f, Buffer *bad) {
    double t = 100 + f * 0.020;
    commit(buffer(t, t + 0.010));
    commit(bad ?: buffer(t + 0.002, t + 0.012));
    Buffer *p = buffer(t + 0.005, t + 0.015);
    uint64_t now = (uint64_t)(t * 1e9);
    sp_frame_present((id)p, now, now - 20000000);
    commit(p);
}

static void test_look(void) {
    spf_gpu g = {0};
    @autoreleasepool {
        for (int f = 0; f < 3; f++) frame(f, nil);
        CHECK(!sp_look_used, "nothing's kept without a look");
        sp_look_arm();
        for (int f = 3; f < 30; f++) frame(f, nil);
        CHECK(sp_look_used == 3 * SPF_LOOK_FRAMES, "%u buffers", sp_look_used);
        CHECK(sp_look == SP_LOOK_OFF, "it ends by itself");
        CHECK(sp_look_take(&g), "");
    }
    CHECK(g.frames == SPF_LOOK_FRAMES - 1 - SPF_TAIL, "%u", g.frames);
    NEAR(g.busy / g.frames, 0.015);
    NEAR(g.window / g.frames, 0.020);
    CHECK(alive == 1, "%d buffers left: only the last presented one is kept", alive);

    // A buffer still running, or failed: no figure rather than a wrong one. Nothing's kept either way.
    for (MTLCommandBufferStatus st = MTLCommandBufferStatusCommitted; st <= MTLCommandBufferStatusError; st++) {
        if (st == MTLCommandBufferStatusCompleted) continue;
        spf_gpu none = {0};
        @autoreleasepool {
            sp_look_arm();
            Buffer *bad = buffer(0, 0);
            bad.status = st;
            for (int f = 0; f < 20; f++) frame(f, f == 5 ? bad : nil);
            CHECK(!sp_look_take(&none) && !none.frames, "status %lu", (unsigned long)st);
        }
        CHECK(alive == 1, "%d", alive);
    }

    // Too many buffers for the slots: the whole frames that fit still count, and the rest aren't kept.
    @autoreleasepool {
        spf_gpu many = {0};
        sp_look_arm();
        for (int f = 0; f < 12; f++) {
            for (int i = 0; i < 80; i++) commit(buffer(100 + f * 0.020, 100.010 + f * 0.020));
            frame(f, nil);
        }
        CHECK(sp_look_take(&many) && many.frames == 3, "%u", many.frames);  // 83 a frame: 6 whole ones in 512
    }
    CHECK(alive == 1, "%d", alive);

    // No frames while a look waits (the app away): closed, nothing kept.
    sp_look_arm();
    @autoreleasepool { commit(buffer(1, 2)); CHECK(!sp_look_take(&g), ""); }
    CHECK(sp_look == SP_LOOK_OFF && alive == 1, "%d", alive);
}

static void test_look_races(void) {
    // A buffer a stopped thread left behind in a slot is let go of when the slot is used again.
    @autoreleasepool {
        sp_look_slot[0].cb = (void *)CFBridgingRetain(buffer(1, 2));
        sp_look_arm();
        for (int f = 0; f < 20; f++) frame(f, nil);
        spf_gpu g = {0};
        CHECK(sp_look_take(&g) && g.frames == SPF_LOOK_FRAMES - 1 - SPF_TAIL, "");
    }
    CHECK(alive == 1, "%d", alive);
    // A new buffer at the address of the one that presented doesn't end a frame.
    @autoreleasepool {
        sp_look_arm();
        Buffer *p = buffer(1, 2);
        sp_frame_present((id)p, 2, 1);
        commit(p);
        commit(p);
        CHECK(sp_look == SP_LOOK_ON, "%u", sp_look);
        spf_gpu g = {0};
        CHECK(!sp_look_take(&g), "");
        frame(0, nil);
    }
    CHECK(alive == 1, "%d", alive);
}

// Looks opened and closed under eight committing threads: every buffer let go of, none twice.
static void test_threads(void) {
    static _Atomic int running = 8;
    for (int t = 0; t < 8; t++) [NSThread detachNewThreadWithBlock:^{
        for (int f = 0; f < 4000; f++) @autoreleasepool { frame(f, nil); }
        running--;
    }];
    spf_gpu g = {0};
    while (running) @autoreleasepool { sp_look_arm(); usleep(200); sp_look_take(&g); }
    @autoreleasepool { sp_look_take(&g); }
    CHECK(alive == 1, "%d left", alive);
    CHECK(g.busy <= g.window * 1.000001, "busy %g of %g", g.busy, g.window);
}

static void test_gaps(void) {
    spf_gap g;
    uint64_t at, s = 200 * 1000000000ull, ms = 1000000;
    for (int i = 0; i < SPF_CAUSES; i++) sp_frame_causes[i] = 0;
    for (int i = 0; i < SPF_BUCKETS; i++) sp_frame_bucket[i] = 0;
    // The frame before kept the GPU busy for 170 of the 200 ms.
    @autoreleasepool {
        sp_frame_present((id)buffer(200, 200.170), s, s - 16 * ms);
        sp_frame_present((id)buffer(200.2, 200.21), s + 200 * ms, s);
    }
    CHECK(sp_frame_causes[SPF_GPU] == 1 && sp_frame_bucket[4] == 1 && sp_frame_bucket[0] == 1, "");
    CHECK(sp_frame_next_gap(&g, &at) && at == s + 200 * ms, "a gap over 150 ms gets a line");
    NEAR(g.gap, 200);
    CHECK(fabs(g.gpu - 170) < 0.01, "%g", g.gpu);
    CHECK(!sp_frame_next_gap(&g, &at), "once");
    char line[256];
    spf_gap t = {.gap = 200, .gpu = 170, .main_cpu = 12, .drawable = 150, .read_mb = 1.25, .grown_mb = -3};
    spf_gap_text(&t, 2.04, line, sizeof line);
    CHECK(!strcmp(line, "gap: 200 ms, gpu busy | gpu 170, main cpu 12, presenter cpu 0, nextDrawable 150 ms | read 1.2 MB, footprint -3 MB | 2.0 s ago"),
          "%s", line);
    Buffer *late = buffer(200, 200.9);
    CHECK(sp_frame_gpu_until((id)late, s, s + 200 * ms) == 200, "never more than the gap");
    CHECK(sp_frame_gpu_until((id)buffer(199, 199.9), s, s + 200 * ms) == 0, "nor less than none");
    late.status = MTLCommandBufferStatusCommitted;
    CHECK(sp_frame_gpu_until((id)late, s, s + 200 * ms) == 200, "still running: all of it");
    // 60 ms is counted, with no line. Its wait for a drawable is only this gap's.
    sp_stats_drawable(45 * ms);
    sp_frame_present((id)buffer(0, 0), s + 260 * ms, s + 200 * ms);
    CHECK(sp_frame_causes[SPF_DRAWABLE] == 1 && !sp_frame_next_gap(&g, &at), "");
    sp_frame_present((id)buffer(0, 0), s + 320 * ms, s + 260 * ms);
    CHECK(sp_frame_causes[SPF_DRAWABLE] == 1, "last gap's wait isn't this one's");
    // The app went away in between.
    sp_frame_away_ns = s + 330 * ms;
    sp_frame_present((id)buffer(0, 0), s + 900 * ms, s + 320 * ms);
    CHECK(sp_frame_causes[SPF_AWAY] == 1 && sp_frame_next_gap(&g, &at) && g.away, "");
    // A flood keeps eight and counts the rest.
    for (int i = 5; i < 25; i++) sp_frame_present((id)buffer(0, 0), s + i * 200 * ms, s + (i - 1) * 200 * ms);
    int n = 0;
    while (sp_frame_next_gap(&g, &at)) n++;
    CHECK(n == SP_GAPS && sp_gap_missed == 20 - SP_GAPS, "%d kept, %u more", n, sp_gap_missed);
}

// The kernel's figures, on this Mac: a main thread that works, then one that sleeps.
static void test_window(void) {
    sp_frame_top top[3] = {{0}};
    spf_window w = {0};
    sp_frame_window(0, &w, top);
    uint64_t t = sp_frame_now(), c = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    while (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - c < 300000000) {}
    double secs = (sp_frame_now() - t) / 1e9;
    memset(top, 0, sizeof top), w = (spf_window){.frames = 18};
    CHECK(sp_frame_window(secs, &w, top) >= 1, "");
    CHECK(w.main_ms > 290 && w.main_ms < 330, "main %g ms", w.main_ms);
    CHECK(w.cpu_ms >= w.main_ms * 0.95 && w.cpu_ms < 400, "all %g ms", w.cpu_ms);
    CHECK(w.fast_ms <= w.cpu_ms * 1.001 && w.runnable_ms >= w.cpu_ms * 0.9, "fast %g, runnable %g", w.fast_ms, w.runnable_ms);
    CHECK(!strcmp(top[0].name, "main") && top[0].share > 5, "%s %g", top[0].name, top[0].share);
    CHECK(!w.instructions || w.instructions / w.cycles < 12, "%g", w.instructions / w.cycles);
    // A virtual Mac (GitHub's) has no energy counters, as it has no instruction counters: then the line leaves energy out.
    struct rusage_info_v6 now = {0};
    CHECK(proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&now) == 0, "");
    CHECK(w.energy.valid == (now.ri_energy_nj > 0), "energy valid %d, %llu nJ so far", w.energy.valid, now.ri_energy_nj);
    CHECK(!w.energy.valid || (w.energy.mw > 0 && w.energy.mj_frame > 0), "energy %g mW, %g mJ/frame", w.energy.mw, w.energy.mj_frame);
    CHECK(!w.energy.fast_valid || w.energy.fast_mw <= w.energy.mw * 1.05, "fast %g mW vs total %g mW", w.energy.fast_mw, w.energy.mw);
    usleep(200000);
    w = (spf_window){0};
    sp_frame_window(0.2, &w, top);
    CHECK(w.main_ms < 50, "idle: %g ms", w.main_ms);
}

int main(void) {
    sp_frame_main = pthread_self();
    @autoreleasepool {
        test_union(); test_buckets(); test_causes(); test_energy(); test_text(); test_look(); test_look_races(); test_gaps(); test_window(); test_threads();
    }
    if (!failed) puts("ok");
    return failed != 0;
}

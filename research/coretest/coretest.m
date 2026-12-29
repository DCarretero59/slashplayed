// What decides how fast a phone runs a CPU-bound game's main thread? A made-up frame with the shape of the game's in a
// crowd (README.md), run with one thing changed at a time. Everything here is our own: no client code, no game data.
//
// The game's main thread is a thread of its own here, made anew for each case, because a thread that leaves the QoS
// system can't come back to it. UIKit's main thread only shows the progress. The kernel treats both alike: what sets
// UIKit's apart is its class, which the user-interactive case has too.
#import "coretest.h"
#import <AudioToolbox/AudioToolbox.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <TargetConditionals.h>
#if TARGET_OS_OSX
#import <AppKit/AppKit.h>
#endif
#include <mach/thread_policy.h>
#include <os/lock.h>
#include <os/workgroup.h>
#include <sys/sysctl.h>
// The game's own figures: cores' time, clocks, and instructions, as its `frames:` line has them.
#include "../../shims/appkit/spframe.m"

@implementation CTOptions
@end

// ---- the cases

enum { M_FIXED, M_SHARE, M_UI, M_REALTIME };
enum { W_31, W_47, W_INITIATED, W_UTILITY };
enum { H_NONE, H_TIERS, H_GROUP, H_ACTIVITY, H_LINK, H_METAL_LINK };
enum { L_FULL, L_ALONE, L_TWO, L_LIGHT };
typedef struct { const char *name; int main, workers, gpu, hint, load; } ct_case;
static const ct_case ct_cases[] = {
    {"baseline", M_FIXED, W_31, 60, H_NONE, L_FULL},  // first: every other case changes one thing of it
    {"main timeshare 50", M_SHARE, W_31, 60, H_NONE, L_FULL},
    {"main interactive", M_UI, W_31, 60, H_NONE, L_FULL},
    {"workers fixed 47", M_FIXED, W_47, 60, H_NONE, L_FULL},
    {"workers initiated", M_FIXED, W_INITIATED, 60, H_NONE, L_FULL},
    {"workers utility", M_FIXED, W_UTILITY, 60, H_NONE, L_FULL},
    {"gpu off", M_FIXED, W_31, 0, H_NONE, L_FULL},
    {"gpu 95%", M_FIXED, W_31, 95, H_NONE, L_FULL},
    {"no workers", M_FIXED, W_31, 60, H_NONE, L_ALONE},
    {"two workers", M_FIXED, W_31, 60, H_NONE, L_TWO},
    {"light frame", M_FIXED, W_31, 60, H_NONE, L_LIGHT},
    {"latency tiers", M_FIXED, W_31, 60, H_TIERS, L_FULL},
    {"workgroup", M_FIXED, W_31, 60, H_GROUP, L_FULL},
    {"realtime", M_REALTIME, W_31, 60, H_NONE, L_FULL},
    {"realtime+workgroup", M_REALTIME, W_31, 60, H_GROUP, L_FULL},
    {"activity", M_FIXED, W_31, 60, H_ACTIVITY, L_FULL},
    {"display link", M_FIXED, W_31, 60, H_LINK, L_FULL},
    {"metal link", M_FIXED, W_31, 60, H_METAL_LINK, L_FULL},
};
#define CASES ((int)(sizeof ct_cases / sizeof *ct_cases))

// Instructions, millions. The game's crowded frames: 129-160 in all, of which about 60 the main thread's.
#define MAIN_M 60.0
#define PRESENTER_M 5.0
#define JOB_M 0.6
#define JOBS 140
#define BATCHES 4   // the main thread hands its jobs over in this many goes
#define PIECES 32   // and looks this often which core it's on
#define WORKERS 8
#define PERIOD 0.0166667
#define SETTLE 0.5  // seconds at the start of a case that don't count

static _Atomic bool ct_stopped;
void ct_stop(void) { atomic_store(&ct_stopped, true); }
static double ct_now(void) { return sp_frame_now() / 1e9; }
static double ct_cpu(void) { return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) / 1e9; }
static void ct_until(double t) { double d = t - ct_now(); if (d > 0) usleep((useconds_t)(d * 1e6)); }

// ---- the work: hashing, floating point, and branches over 48 KB of its own, and now and then a load from 4 MB shared
// by all, so it misses the first caches as a game does. The same instructions each time.

#define OWN (48 << 10)
#define SHARED (4 << 20)
static uint32_t *ct_shared;
static _Atomic uint64_t ct_sink;  // so the compiler can't leave the work out
static double ct_unit_m;          // instructions in one unit, millions, measured
static __attribute__((noinline)) void ct_work(uint32_t *own, long units) {
    uint64_t h = 1469598103934665603ull;
    float a = 1.0f, b = 0.5f;
    for (long u = 0; u < units; u++) {
        for (int i = 0; i < 256; i++) {
            uint32_t k = (uint32_t)(h >> 23) % (OWN / 4);
            h = (h ^ own[k]) * 1099511628211ull;
            a = a * 0.999f + (float)own[(k + 7) % (OWN / 4)] * 1e-9f;
            b = b * 0.998f + a * 0.001f;
            if (h & 0x10000) own[k] = (uint32_t)h; else h += (uint64_t)i;
            if (!(i & 15)) h += ct_shared[(h >> 17) % (SHARED / 4)];
        }
    }
    atomic_fetch_add_explicit(&ct_sink, h + (uint64_t)(a + b), memory_order_relaxed);
}
static long ct_units(double millions) { long n = lround(millions / ct_unit_m); return n < 1 ? 1 : n; }

static void ct_calibrate_cpu(void) {
    if (!ct_shared) ct_shared = malloc(SHARED);
    arc4random_buf(ct_shared, SHARED);
    uint32_t *own = calloc(1, OWN);
    struct rusage_info_v6 a, b;
    memset(&a, 0, sizeof a), memset(&b, 0, sizeof b);
    ct_work(own, 2000);
    proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&a);
    ct_work(own, 20000);
    proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&b);
    double n = (double)(b.ri_instructions - a.ri_instructions);
    ct_unit_m = n > 0 ? n / 1e6 / 20000 : 0.0045;  // a system that doesn't count them (some Simulators): about right
    free(own);
}

// ---- the GPU: a fixed amount of work each 60th of a second, whatever the CPU manages, so a faster main thread
// doesn't bring more GPU work with it. The amounts are found once, at the start, and kept: the GPU's own clock may
// move, as under the game, and `gpu` in the report says how busy it really was.

static struct {
    id<MTLDevice> device;
    id<MTLCommandQueue> queue, presents;
    id<MTLComputePipelineState> pipeline;
    id<MTLBuffer> data;
    double full;            // iterations that take the GPU 95% of a period
    _Atomic int percent;    // what's asked for now
    _Atomic uint32_t ticks, missed;
    bool untimed;           // its timestamps are no use, as in the Simulator: the load is about right, how busy it was unknown
    os_unfair_lock lock;
    spf_interval ran[4096];
    int nran;
} ct_gpu = {.lock = OS_UNFAIR_LOCK_INIT};

static void ct_gpu_ran(id<MTLCommandBuffer> cb) {
    os_unfair_lock_lock(&ct_gpu.lock);
    ct_gpu.ran[ct_gpu.nran++ % 4096] = (spf_interval){cb.GPUStartTime, cb.GPUEndTime, 0, false};
    os_unfair_lock_unlock(&ct_gpu.lock);
}
static id<MTLCommandBuffer> ct_gpu_commit(double iterations) {
    id<MTLCommandBuffer> cb = [ct_gpu.queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    uint32_t n = (uint32_t)(iterations < 1 ? 1 : iterations);
    [e setComputePipelineState:ct_gpu.pipeline];
    [e setBuffer:ct_gpu.data offset:0 atIndex:0];
    [e setBytes:&n length:sizeof n atIndex:1];
    [e dispatchThreads:MTLSizeMake(256, 256, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [e endEncoding];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { ct_gpu_ran(done); }];
    [cb commit];
    return cb;
}
static NSString *ct_gpu_start(id<MTLDevice> device) {
    static NSString *const source =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
         "kernel void load(device float4 *d [[buffer(0)]], constant uint &n [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {\n"
         "  uint i = p.y * 256 + p.x; float4 v = d[i];\n"
         "  for (uint k = 0; k < n; k++) { v = fma(v, float4(0.999f), float4(0.01f)); v += sin(v.yzwx) * 0.1f;\n"
         "    if ((k & 15) == 0) v += d[(i * 31 + k * 4099) & 0xfffff] * 0.01f; }\n"
         "  d[i] = v; }\n";
    NSError *err;
    ct_gpu.device = device;
    id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&err];
    if (lib) ct_gpu.pipeline = [device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"load"] error:&err];
    if (!ct_gpu.pipeline) return [NSString stringWithFormat:@"no GPU load: %@", err];
    ct_gpu.queue = [device newCommandQueue], ct_gpu.presents = [device newCommandQueue];
    ct_gpu.data = [device newBufferWithLength:16 << 20 options:MTLResourceStorageModePrivate];
    // Back to back for 3 s, so the GPU's clock has come up before the last answer counts.
    double n = 64;
    for (double end = ct_now() + 3; ct_now() < end && !atomic_load(&ct_stopped);) @autoreleasepool {
        double sent = ct_now();
        id<MTLCommandBuffer> cb = ct_gpu_commit(n);
        [cb waitUntilCompleted];
        double took = cb.GPUEndTime - cb.GPUStartTime, wall = ct_now() - sent;
        ct_gpu.untimed = wall > 0.004 && took < wall / 4;
        if (ct_gpu.untimed) took = wall;
        if (cb.status == MTLCommandBufferStatusError) return [NSString stringWithFormat:@"the GPU load failed: %@", cb.error];
        if (took > 0) n *= fmin(4, fmax(0.25, PERIOD * 0.95 / took));
    }
    ct_gpu.full = n;
    return nil;
}
static void *ct_gpu_pace(void *arg) {
    (void)arg;
    pthread_setname_np("coretest gpu");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    id<MTLCommandBuffer> before[2];
    double next = ct_now();
    while (!atomic_load(&ct_stopped)) @autoreleasepool {
        int percent = atomic_load(&ct_gpu.percent);
        if (percent) {
            atomic_fetch_add(&ct_gpu.ticks, 1);
            // Two behind: it can't keep up, so this period's work is left out, and counted.
            if (before[0] && before[0].status < MTLCommandBufferStatusCompleted) atomic_fetch_add(&ct_gpu.missed, 1);
            else before[0] = before[1], before[1] = ct_gpu_commit(ct_gpu.full * percent / 95);
        }
        next = fmax(next + PERIOD, ct_now() - PERIOD);
        ct_until(next);
    }
    return NULL;
}
static double ct_gpu_busy(double from, double to) {  // share of it with any of our buffers on the GPU
    static spf_interval v[4096];
    os_unfair_lock_lock(&ct_gpu.lock);
    int n = MIN(ct_gpu.nran, 4096);
    memcpy(v, ct_gpu.ran, sizeof *v * (size_t)n);
    os_unfair_lock_unlock(&ct_gpu.lock);
    qsort(v, (size_t)n, sizeof *v, spf_by_start);
    double busy = 0, reached = from;
    for (int i = 0; i < n; i++) {
        double a = fmax(v[i].start, reached), b = fmin(v[i].end, to);
        if (b > a) busy += b - a, reached = b;
    }
    return busy / (to - from);
}

// ---- one case

#define FRAMES 4096
typedef struct { double at, took, cpu, blocked; } ct_frame;
typedef struct {
    ct_case c;
    CAMetalLayer *layer;
    double end;
    _Atomic bool over;
    dispatch_semaphore_t jobs, done, present;
    _Atomic int left;
    _Atomic bool presenting;
    id<CAMetalDrawable> drawable;  // the Metal link's
    os_workgroup_interval_t group;
    os_unfair_lock lock;           // what follows
    ct_frame frames[FRAMES];
    int nframes, presented;
    double fast_s, slow_s, fast_m, slow_m;  // the main thread's time on each kind of core once settled, and millions done there
    double counts_from;
    int priority, priority_after, qos, join, interval, policy;  // what it got: errors are the calls' own
    bool counted_jobs;
} ct_slot;

static int ct_slow_cores(void) {  // they have the low numbers
    static int n;
    size_t size = sizeof n;
    if (!n && (sysctlbyname("hw.perflevel1.logicalcpu", &n, &size, NULL, 0) || !n)) n = (int)NSProcessInfo.processInfo.processorCount - 2;
    return n;
}

static void ct_frame_run(ct_slot *s, uint32_t *own) {
    static __thread double last;
    double began = ct_now(), cpu0 = ct_cpu();
    BOOL light = s->c.load == L_LIGHT;
    int jobs = s->c.load == L_ALONE ? 0 : light ? JOBS * 35 / 85 : JOBS;
    long piece = ct_units((light ? 25 : MAIN_M) / PIECES);
    if (s->group) {
        uint64_t t = mach_absolute_time();
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        int bad = os_workgroup_interval_start(s->group, t, t + (uint64_t)(PERIOD * 1e9 * tb.denom / tb.numer), NULL);
        if (bad) s->interval = bad;
    }
    // The frame before's jobs must be done: the only thing that can hold this thread up.
    double w = ct_now();
    if (s->counted_jobs) dispatch_semaphore_wait(s->done, DISPATCH_TIME_FOREVER);
    double blocked = ct_now() - w;
    s->counted_jobs = jobs > 0;
    atomic_store(&s->left, jobs);
    double fast = 0, slow = 0, fast_m = 0, slow_m = 0, t0 = ct_cpu();
    for (int p = 0; p < PIECES; p++) {
        if (p % (PIECES / BATCHES) == 0)
            for (int j = 0; j < jobs / BATCHES; j++) dispatch_semaphore_signal(s->jobs);
        ct_work(own, piece);
        size_t core;
        double t1 = ct_cpu();
        if (!pthread_cpu_number_np(&core)) {
            if ((int)core >= ct_slow_cores()) fast += t1 - t0, fast_m += piece * ct_unit_m;
            else slow += t1 - t0, slow_m += piece * ct_unit_m;
        }
        t0 = t1;
    }
    for (int j = 0; j < jobs % BATCHES; j++) dispatch_semaphore_signal(s->jobs);
    if (!atomic_exchange(&s->presenting, true)) dispatch_semaphore_signal(s->present);
    int bad = s->group ? os_workgroup_interval_finish(s->group, NULL) : 0;
    if (bad) s->interval = bad;
    double now = ct_now();
    if (light) ct_until(began + 0.02);
    os_unfair_lock_lock(&s->lock);
    int i = s->nframes;
    if (i < FRAMES) s->frames[i] = (ct_frame){now, i ? now - last : now - began, ct_cpu() - cpu0, blocked}, s->nframes = i + 1;
    if (began >= s->counts_from) s->fast_s += fast, s->slow_s += slow, s->fast_m += fast_m, s->slow_m += slow_m;
    os_unfair_lock_unlock(&s->lock);
    last = now;
}

@interface CTLink : NSObject <CAMetalDisplayLinkDelegate> {
    @public ct_slot *slot;
    uint32_t *own;
}
@end
@implementation CTLink
- (void)tick:(CADisplayLink *)link { (void)link; ct_frame_run(slot, own); }
- (void)metalDisplayLink:(CAMetalDisplayLink *)link needsUpdate:(CAMetalDisplayLinkUpdate *)update {
    (void)link;
    if (!atomic_load(&slot->presenting)) slot->drawable = update.drawable;
    ct_frame_run(slot, own);
}
@end

static void ct_priority(int policy, int priority) {
    struct sched_param p = {.sched_priority = priority};
    pthread_setschedparam(pthread_self(), policy, &p);
}

static int ct_base_priority(void) {
    thread_extended_info_data_t x;
    mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    return thread_info(pthread_mach_thread_np(pthread_self()), THREAD_EXTENDED_INFO, (thread_info_t)&x, &n) ? -1 : x.pth_priority;
}
static void *ct_main(void *arg) {
    ct_slot *s = arg;
    pthread_setname_np("coretest main");
    // As the game does it: iOS gives the thread its class, and the client's own call takes it away.
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    if (s->c.main == M_FIXED) ct_priority(SCHED_RR, 50);
    if (s->c.main == M_SHARE) ct_priority(SCHED_OTHER, 50);
    thread_act_t self = pthread_mach_thread_np(pthread_self());
    if (s->c.main == M_REALTIME) {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        double ms = 1e6 * tb.denom / tb.numer;
        // It asks for more than it will keep to: a crowded frame needs over 20 ms. README.md has what that risks.
        thread_time_constraint_policy_data_t p = {(uint32_t)(16.67 * ms), (uint32_t)(10 * ms), (uint32_t)(16.67 * ms), true};
        s->policy = thread_policy_set(self, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    }
    if (s->c.hint == H_TIERS) {
        // The two things a thread's class tells the performance controller that a priority doesn't.
        thread_latency_qos_policy_data_t l = {LATENCY_QOS_TIER_0};
        thread_throughput_qos_policy_data_t t = {THROUGHPUT_QOS_TIER_0};
        s->policy = thread_policy_set(self, THREAD_LATENCY_QOS_POLICY, (thread_policy_t)&l, THREAD_LATENCY_QOS_POLICY_COUNT);
        if (!s->policy) s->policy = thread_policy_set(self, THREAD_THROUGHPUT_QOS_POLICY, (thread_policy_t)&t, THREAD_THROUGHPUT_QOS_POLICY_COUNT);
    }
    os_workgroup_join_token_s token;
    bool joined = false;
    if (s->c.hint == H_GROUP) {
        os_workgroup_interval_t g = AudioWorkIntervalCreate("coretest frame", OS_CLOCK_MACH_ABSOLUTE_TIME, NULL);
        s->join = g ? os_workgroup_join(g, &token) : ENOTSUP;
        joined = !s->join;
        if (joined) s->group = g;
    }
    id activity = s->c.hint == H_ACTIVITY ? [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical
                                                                                          reason:@"coretest"] : nil;
    s->priority = ct_base_priority();
    s->qos = qos_class_self();
    uint32_t *own = calloc(1, OWN);
    if (s->c.hint == H_LINK || s->c.hint == H_METAL_LINK) {
        CTLink *l = [CTLink new];
        l->slot = s, l->own = own;
        id link;
        if (s->c.hint == H_METAL_LINK) {
            CAMetalDisplayLink *m = [[CAMetalDisplayLink alloc] initWithMetalLayer:s->layer];
            m.delegate = l;
            link = m;
        } else {
#if TARGET_OS_OSX
            link = [NSScreen.mainScreen displayLinkWithTarget:l selector:@selector(tick:)];
#else
            link = [CADisplayLink displayLinkWithTarget:l selector:@selector(tick:)];
#endif
        }
        [link addToRunLoop:NSRunLoop.currentRunLoop forMode:NSDefaultRunLoopMode];
        while (ct_now() < s->end && !atomic_load(&ct_stopped)) @autoreleasepool {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, fmin(0.1, fmax(0.001, s->end - ct_now())), true);
        }
        [link invalidate];
    } else {
        while (ct_now() < s->end && !atomic_load(&ct_stopped)) @autoreleasepool { ct_frame_run(s, own); }
    }
    s->priority_after = ct_base_priority();  // the kernel demotes a realtime thread that never lets go
    if (activity) [NSProcessInfo.processInfo endActivity:activity];
    if (joined) os_workgroup_leave(s->group, &token);
    if (s->counted_jobs) dispatch_semaphore_wait(s->done, DISPATCH_TIME_FOREVER);
    free(own);
    return NULL;
}

static void *ct_worker(void *arg) {
    ct_slot *s = arg;
    pthread_setname_np("coretest worker");
    uint32_t *own = calloc(1, OWN);
    long units = ct_units(JOB_M);
    for (;;) {
        dispatch_semaphore_wait(s->jobs, DISPATCH_TIME_FOREVER);
        if (atomic_load(&s->over)) break;
        ct_work(own, units);
        if (atomic_fetch_sub(&s->left, 1) == 1) dispatch_semaphore_signal(s->done);
    }
    free(own);
    return NULL;
}

static void *ct_presenter(void *arg) {
    ct_slot *s = arg;
    pthread_setname_np("coretest presenter");
    uint32_t *own = calloc(1, OWN);
    for (;;) @autoreleasepool {
        dispatch_semaphore_wait(s->present, DISPATCH_TIME_FOREVER);
        if (atomic_load(&s->over)) break;
        ct_work(own, ct_units(PRESENTER_M));
        id<CAMetalDrawable> d = s->drawable;
        s->drawable = nil;
        if (!d && s->c.hint != H_METAL_LINK) d = [s->layer nextDrawable];
        if (d) {
            MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
            p.colorAttachments[0].texture = d.texture;
            p.colorAttachments[0].loadAction = MTLLoadActionClear;
            p.colorAttachments[0].storeAction = MTLStoreActionStore;
            p.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.2 + 0.2 * (s->presented & 1), 0.3, 1);
            id<MTLCommandBuffer> cb = [ct_gpu.presents commandBuffer];
            [[cb renderCommandEncoderWithDescriptor:p] endEncoding];
            [cb presentDrawable:d];
            [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { ct_gpu_ran(done); }];
            [cb commit];
            s->presented++;
        }
        atomic_store(&s->presenting, false);
    }
    s->drawable = nil;
    free(own);
    return NULL;
}

typedef struct {
    ct_case c;
    int round;
    double at;
    bool whole;  // it ran to its end, with frames in it
    double frame, frame95, cpu, blocked, main_fast, fast_ghz, slow_ghz, fast_ipc, slow_ipc, cores, fast_cores, waiting, gpu, gpu_missed, mj, mj_fast;
    double fast_speed, slow_speed;  // the main thread's, billions of instructions a second on each kind of core
    double millions;                // instructions a frame, everything
    int frames, presented, priority, priority_after, qos, join, interval, policy;
    const char *thermal;
} ct_result;

static const char *ct_thermal(void) {
    static const char *const names[] = {"nominal", "fair", "serious", "critical"};
    return names[MIN((unsigned)NSProcessInfo.processInfo.thermalState, 3u)];
}
static int ct_by_value(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return (x > y) - (x < y); }
static double ct_quantile(double *v, int n, double q) {
    if (!n) return NAN;
    qsort(v, (size_t)n, sizeof *v, ct_by_value);
    return v[(int)(q * (n - 1) + 0.5)];
}

// The process's counters between two moments, by the game's own code.
static spf_window ct_counters(double secs, double *mj, double *mj_fast) {
    static struct rusage_info_v6 before;
    struct rusage_info_v6 r;
    memset(&r, 0, sizeof r);
    proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&r);
    if (mj) *mj = (r.ri_energy_nj - before.ri_energy_nj) / 1e6, *mj_fast = (r.ri_penergy_nj - before.ri_penergy_nj) / 1e6;
    before = r;
    spf_window w = {0};
    sp_frame_top top[3] = {{0}};
    sp_frame_window(secs, &w, top);
    return w;
}

// Runs one case for `secs`. each: called every second with that second's clocks, for the long ones; NULL for a case.
static ct_result ct_slot_run(ct_case c, CAMetalLayer *layer, double secs, void (^each)(double at, spf_window w)) {
    ct_slot *s = calloc(1, sizeof *s);
    double began = ct_now();
    s->c = c, s->end = began + secs, s->counts_from = began + SETTLE, s->lock = OS_UNFAIR_LOCK_INIT;
    s->layer = layer;
    s->jobs = dispatch_semaphore_create(0), s->done = dispatch_semaphore_create(0), s->present = dispatch_semaphore_create(0);
    atomic_store(&ct_gpu.percent, c.gpu);
    pthread_t main, presenter, workers[WORKERS];
    int n = c.load == L_ALONE ? 0 : c.load == L_TWO ? 2 : WORKERS;
    for (int i = 0; i < n; i++) {
        pthread_attr_t a;
        pthread_attr_init(&a);
        if (c.workers == W_INITIATED || c.workers == W_UTILITY) {
            pthread_attr_set_qos_class_np(&a, c.workers == W_UTILITY ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED, 0);
        } else {
            struct sched_param p = {.sched_priority = c.workers == W_47 ? 47 : 31};
            pthread_attr_setschedpolicy(&a, c.workers == W_47 ? SCHED_RR : SCHED_OTHER);
            pthread_attr_setschedparam(&a, &p);
        }
        pthread_create(&workers[i], &a, ct_worker, s);
        pthread_attr_destroy(&a);
    }
    pthread_attr_t a;
    pthread_attr_init(&a);
    pthread_attr_set_qos_class_np(&a, QOS_CLASS_USER_INITIATED, 0);
    pthread_create(&presenter, &a, ct_presenter, s);
    pthread_create(&main, NULL, ct_main, s);
    ct_until(s->counts_from);
    double from = ct_now(), mj = 0, mj_fast = 0;
    uint32_t ticks = atomic_load(&ct_gpu.ticks), missed = atomic_load(&ct_gpu.missed);
    ct_counters(0, NULL, NULL);
    if (each) {
        for (double t = from; t < s->end - 0.5 && !atomic_load(&ct_stopped);) {
            ct_until(t + 1);
            double now = ct_now();
            each(now, ct_counters(now - t, NULL, NULL));
            t = now;
        }
    }
    while (ct_now() < s->end && !atomic_load(&ct_stopped)) ct_until(fmin(s->end, ct_now() + 0.1));
    double to = ct_now();
    spf_window w = ct_counters(to - from, &mj, &mj_fast);
    double gpu = ct_gpu_busy(from, to);
    ticks = atomic_load(&ct_gpu.ticks) - ticks, missed = atomic_load(&ct_gpu.missed) - missed;
    pthread_join(main, NULL);
    atomic_store(&s->over, true);
    for (int i = 0; i < n; i++) dispatch_semaphore_signal(s->jobs);
    dispatch_semaphore_signal(s->present);
    for (int i = 0; i < n; i++) pthread_join(workers[i], NULL);
    pthread_join(presenter, NULL);

    static double v[FRAMES];
    ct_result r = {.c = c, .at = from, .whole = !atomic_load(&ct_stopped), .thermal = ct_thermal(), .gpu = ct_gpu.untimed ? NAN : gpu * 100};
    double cpu = 0, blocked = 0;
    for (int i = 0; i < s->nframes; i++) {
        ct_frame f = s->frames[i];
        if (f.at - f.took < from || f.at > to) continue;
        v[r.frames++] = f.took * 1e3, cpu += f.cpu * 1e3, blocked += f.blocked * 1e3;
    }
    double k = r.frames ? r.frames : NAN, slow_ms = w.cpu_ms - w.fast_ms, all = s->fast_s + s->slow_s;
    r.whole = r.whole && r.frames > 2;
    r.frame = ct_quantile(v, r.frames, 0.5), r.frame95 = ct_quantile(v, r.frames, 0.95);
    r.cpu = cpu / k, r.blocked = blocked / k, r.main_fast = all > 0 ? s->fast_s / all * 100 : NAN;
    r.fast_ghz = w.fast_ms > 0 ? w.fast_cycles / w.fast_ms / 1e6 : NAN;
    r.slow_ghz = slow_ms > 0 ? (w.cycles - w.fast_cycles) / slow_ms / 1e6 : NAN;
    r.fast_ipc = w.fast_cycles > 0 ? w.fast_instructions / w.fast_cycles : NAN;
    r.slow_ipc = w.cycles > w.fast_cycles ? (w.instructions - w.fast_instructions) / (w.cycles - w.fast_cycles) : NAN;
    r.cores = w.cpu_ms / 1e3 / (to - from), r.fast_cores = w.fast_ms / 1e3 / (to - from);
    r.waiting = fmax(0, w.runnable_ms - w.cpu_ms) / 1e3 / (to - from);
    r.gpu_missed = ticks ? 100.0 * missed / ticks : 0;
    r.mj = mj > 0 ? mj / k : NAN, r.mj_fast = mj > 0 ? mj_fast / k : NAN;
    r.fast_speed = s->fast_s > 0 ? s->fast_m / s->fast_s / 1e3 : NAN, r.slow_speed = s->slow_s > 0 ? s->slow_m / s->slow_s / 1e3 : NAN;
    r.millions = w.instructions / 1e6 / k;
    r.presented = s->presented, r.priority = s->priority, r.priority_after = s->priority_after, r.qos = s->qos, r.join = s->join, r.interval = s->interval, r.policy = s->policy;
    s->layer = nil, s->jobs = s->done = s->present = nil, s->group = nil;
    free(s);
    return r;
}

// ---- the report

static NSString *ct_cell(double v, int digits) { return isfinite(v) ? [NSString stringWithFormat:@"%.*f", digits, v] : @"-"; }

// A case's median over the rounds of one figure, and in each round against that round's baselines.
#define FIGURE(r, offset) (*(const double *)((const char *)&(r) + (offset)))
static double ct_median(const ct_result *r, int n, int c, size_t offset) {
    double v[64];
    int k = 0;
    for (int i = 0; i < n; i++)
        if (r[i].whole && !strcmp(r[i].c.name, ct_cases[c].name) && isfinite(FIGURE(r[i], offset)) && k < 64) v[k++] = FIGURE(r[i], offset);
    return ct_quantile(v, k, 0.5);
}
static NSString *ct_against(const ct_result *r, int n, int c, size_t offset) {
    double v[64];
    int k = 0;
    for (int i = 0; i < n; i++) {
        if (!r[i].whole || strcmp(r[i].c.name, ct_cases[c].name) || !isfinite(FIGURE(r[i], offset))) continue;
        double sum = 0;
        int m = 0;
        for (int j = 0; j < n; j++)
            if (r[j].round == r[i].round && r[j].whole && !strcmp(r[j].c.name, "baseline") && isfinite(FIGURE(r[j], offset)))
                sum += FIGURE(r[j], offset), m++;
        if (m && k < 64) v[k++] = (FIGURE(r[i], offset) / (sum / m) - 1) * 100;
    }
    if (!k) return @"-";
    double mid = ct_quantile(v, k, 0.5);
    return [NSString stringWithFormat:@"%+.0f (%+.0f..%+.0f)", mid, v[0], v[k - 1]];
}

static NSString *ct_table(const ct_result *r, int n) {
    NSMutableString *t = [NSMutableString stringWithFormat:@"%-21s%2s %6s %6s %6s %5s %5s %5s %5s %5s %5s %5s %5s %4s %6s  %-17s %-17s %s\n", "case", "n", "frame", "slow5%",
                          "mainms", "fast%", "fGHz", "sGHz", "f/cyc", "s/cyc", "cores", "wait", "block", "gpu%", "cpu mJ", "main ms vs base %", "fast GHz vs base %", "frame vs base %"];
#define MED(f, digits) ct_cell(ct_median(r, n, c, offsetof(ct_result, f)), digits).UTF8String
    for (int c = 0; c < CASES; c++) {
        int k = 0, refused = 0;
        for (int i = 0; i < n; i++)
            if (r[i].whole && !strcmp(r[i].c.name, ct_cases[c].name)) k++, refused += r[i].join || r[i].interval || r[i].policy;
        if (!k) continue;
        char name[32];
        snprintf(name, sizeof name, "%s%s", ct_cases[c].name, refused ? " !" : "");
        [t appendFormat:@"%-21s%2d %6s %6s %6s %5s %5s %5s %5s %5s %5s %5s %5s %4s %6s  %-17s %-17s %s\n", name, k, MED(frame, 1), MED(frame95, 1),
                        MED(cpu, 1), MED(main_fast, 0), MED(fast_ghz, 2), MED(slow_ghz, 2), MED(fast_ipc, 2), MED(slow_ipc, 2), MED(cores, 2), MED(waiting, 2),
                        MED(blocked, 1), MED(gpu, 0), MED(mj, 1), c ? ct_against(r, n, c, offsetof(ct_result, cpu)).UTF8String : "",
                        c ? ct_against(r, n, c, offsetof(ct_result, fast_ghz)).UTF8String : "", c ? ct_against(r, n, c, offsetof(ct_result, frame)).UTF8String : ""];
    }
    return t;
}
static NSString *ct_csv(const ct_result *r, int n, double start) {
    NSMutableString *t = [NSMutableString stringWithString:@"at,round,case,whole,frames,presented,frame,frame95,main_ms,blocked,main_fast,fast_ghz,slow_ghz,fast_ipc,slow_ipc,"
                          "cores,fast_cores,waiting,gpu,gpu_missed,mj,mj_fast,fast_speed,slow_speed,millions,priority,priority_after,qos,join,interval,policy,thermal\n"];
    for (int i = 0; i < n; i++) {
        const ct_result *x = &r[i];
        [t appendFormat:@"%.1f,%d,%s,%d,%d,%d", x->at - start, x->round, x->c.name, x->whole, x->frames, x->presented];
        const double v[] = {x->frame, x->frame95, x->cpu, x->blocked, x->main_fast, x->fast_ghz, x->slow_ghz, x->fast_ipc, x->slow_ipc, x->cores, x->fast_cores, x->waiting,
                            x->gpu, x->gpu_missed, x->mj, x->mj_fast, x->fast_speed, x->slow_speed, x->millions};
        for (size_t k = 0; k < sizeof v / sizeof *v; k++) [t appendFormat:@",%@", ct_cell(v[k], 3)];
        [t appendFormat:@",%d,%d,0x%x,%d,%d,%d,%s\n", x->priority, x->priority_after, (unsigned)x->qos, x->join, x->interval, x->policy, x->thermal];
    }
    return t;
}

NSString *ct_run(CTOptions *o) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    double start = ct_now();
    atomic_store(&ct_stopped, false);
    NSMutableString *report = [NSMutableString stringWithFormat:@"coretest, %@ build\nbefore: %@\n", o.build, o.facts()];
    o.progress(0, @"measuring the work");
    ct_calibrate_cpu();
    NSString *problem = ct_gpu_start(o.layer.device);
    if (problem) return [report stringByAppendingFormat:@"FAIL: %@\n", problem];
    ct_gpu.nran = 0;
    pthread_t pacer;
    pthread_create(&pacer, NULL, ct_gpu_pace, NULL);
    [report appendFormat:@"work: %.4f M instructions a unit; GPU load %.0f iterations at 95%%; %d slow cores\n", ct_unit_m, ct_gpu.full, ct_slow_cores()];

    // The game's clock falls in the first minute of a crowd, not at once: how fast it does here, second by second.
    NSMutableString *(^line)(NSString *) = ^(NSString *title) { return [NSMutableString stringWithFormat:@"%@ (fast GHz/slow GHz/cores busy, a second each):\n ", title]; };
    void (^(^into)(NSMutableString *, double, double))(double, spf_window) = ^(NSMutableString *t, double from, double of) {
        return ^(double at, spf_window w) {
            double slow = w.cpu_ms - w.fast_ms;
            [t appendFormat:@" %@/%@/%.1f", ct_cell(w.fast_ms > 0 ? w.fast_cycles / w.fast_ms / 1e6 : NAN, 2),
                            ct_cell(slow > 0 ? (w.cycles - w.fast_cycles) / slow / 1e6 : NAN, 2), w.secs > 0 ? w.cpu_ms / 1e3 / w.secs : 0];
            o.progress((at - from) / of, @"the baseline, without a break");
        };
    };
    int per_round = 0, order[CASES + 1];
    for (int c = 1; c < CASES; c++) if (!o.only || strstr(ct_cases[c].name, o.only.UTF8String)) order[per_round++] = c;
    double total = ct_now() - start + o.soak + o.tail + o.rounds * (per_round + 2) * (o.slot + 0.02);
    NSMutableString *soak = line(@"baseline from the start");
    if (o.soak > 0) ct_slot_run(ct_cases[0], o.layer, o.soak, into(soak, start, total));

    static ct_result results[256];
    int n = 0;
    uint32_t seed = 20261228;  // the same shuffles each time, so two runs can be laid side by side
    for (int round = 0; round < o.rounds; round++) {
        for (int i = per_round - 1; i > 0; i--) {
            seed = seed * 1664525 + 1013904223;
            int j = (int)((seed >> 8) % (uint32_t)(i + 1)), x = order[i];
            order[i] = order[j], order[j] = x;
        }
        // The baseline opens each round and comes again halfway: what the others are held against.
        for (int i = -1; i <= per_round; i++) {
            int c = i < 0 || i == per_round / 2 ? 0 : order[i > per_round / 2 ? i - 1 : i];
            if (atomic_load(&ct_stopped) || n >= 256 || ct_now() - start + o.slot + o.tail > CT_LONGEST - 1) break;
            o.progress((ct_now() - start) / total, [NSString stringWithFormat:@"round %d of %d: %s", round + 1, o.rounds, ct_cases[c].name]);
            results[n] = ct_slot_run(ct_cases[c], o.layer, o.slot, nil);
            results[n++].round = round;
        }
    }
    NSString *between = o.facts();
    NSMutableString *tail = line(@"then the baseline with the GPU idle");
    ct_case idle = ct_cases[0];
    idle.gpu = 0;
    if (o.tail > 0 && !atomic_load(&ct_stopped)) ct_slot_run(idle, o.layer, o.tail, into(tail, start, total));
    bool stopped = atomic_exchange(&ct_stopped, true);  // the pacer's end too
    pthread_join(pacer, NULL);

    [report appendFormat:@"after the cases: %@\nafter: %@\n%@%@\n%@\n\n%@", between, o.facts(),
                         stopped ? @"STOPPED EARLY: what follows isn't the whole test\n" : @"", soak, tail, ct_table(results, n)];
    [report appendString:@"\nMedians over the rounds. frame, slow5%, main ms (the main thread's CPU time a frame), and block (waiting for the frame before's jobs) in ms;\n"
                          "fast%: the main thread's time on fast cores; f and s: fast and slow cores' clock and instructions a cycle, everything together;\n"
                          "cores: how many were busy; wait: how many threads could run but had no core; vs base: against the same round's baselines (least..most).\n"
                          "!: the system refused what the case is about (join, interval, or policy below isn't 0), so it says nothing.\n"];
    [report appendFormat:@"took %.0f s\n\nEvery case as it ran:\n%@", ct_now() - start, ct_csv(results, n, start)];
    o.progress(1, stopped ? @"stopped early" : @"done");
    return report;
}

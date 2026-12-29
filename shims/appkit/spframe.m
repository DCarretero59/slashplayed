// The facts behind spstats.m's lines, always on, so they have to cost nothing a player could notice.
// #included by spstats.m (and by the companion's tests with spgpu.m).
//
// - GPU time. Six times in 30 s, a look: the commit hook keeps every buffer of SPF_LOOK_FRAMES frames in a
//   row, and the stats thread reads their GPU times a second later. No completion handler, so no block, no
//   callback, and no wakeup in a frame. (Timing 1 buffer in 16 with handlers took about 80 callbacks a
//   second, and could only add buffers up, which overlap: it can't say how busy the GPU was.)
// - Pacing, and a guess at each long gap's cause, in the present hook. A frame costs one retain and one
//   thread_info; disk reads and footprint are read ten times a second.
// - CPU, cores, and clock from the kernel's own totals, twice per window.
// Nothing here locks, allocates, or writes a line on a client thread.
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>
#include "spframe.h"

extern int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);  // libproc.h, which only macOS's SDK has

static uint64_t sp_frame_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static pthread_t sp_frame_main;  // set by sp_stats_start
static uint32_t sp_frame_main_core[16];  // spuikit.m

// ---- looks

#define SP_LOOK_SLOTS 512
enum { SP_LOOK_OFF, SP_LOOK_ARMED, SP_LOOK_ON };  // SP_LOOK_ON + the frame being committed
static _Atomic uint32_t sp_look, sp_look_used;
static _Atomic(void *) sp_look_presenting;  // the buffer that will end the frame, once committed
static struct { _Atomic(void *) cb; _Atomic uint32_t tag; } sp_look_slot[SP_LOOK_SLOTS];  // tag: frame * 2 + presents
static _Atomic uint64_t sp_stats_cbs;

// From spgpu.m's commit hook, before the commit.
static void sp_stats_record_commit(id<MTLCommandBuffer> cb) {
    atomic_fetch_add_explicit(&sp_stats_cbs, 1, memory_order_relaxed);
    uint32_t look = atomic_load_explicit(&sp_look, memory_order_relaxed);
    if (__builtin_expect(look == SP_LOOK_OFF, 1)) return;
    void *p = (__bridge void *)cb;
    BOOL presents = atomic_load_explicit(&sp_look_presenting, memory_order_relaxed) == p;
    if (presents) atomic_store_explicit(&sp_look_presenting, NULL, memory_order_relaxed);
    if (look >= SP_LOOK_ON) {
        uint32_t frame = look - SP_LOOK_ON, i = atomic_fetch_add_explicit(&sp_look_used, 1, memory_order_relaxed);
        if (i >= SP_LOOK_SLOTS) {  // full: what's there is still whole frames
            atomic_store_explicit(&sp_look, SP_LOOK_OFF, memory_order_relaxed);
            return;
        }
        atomic_store_explicit(&sp_look_slot[i].tag, frame * 2 + presents, memory_order_relaxed);
        // A thread stopped here since the look before could find its slot taken: whichever leaves is released.
        void *old = atomic_exchange_explicit(&sp_look_slot[i].cb, (void *)CFRetain(p), memory_order_acq_rel);
        if (old) CFRelease(old);
    }
    // Only from the state seen: the stats thread may have closed the look meanwhile.
    if (presents)
        atomic_compare_exchange_strong_explicit(&sp_look, &look, look + 1 == SP_LOOK_ON + SPF_LOOK_FRAMES ? SP_LOOK_OFF : look + 1,
                                                memory_order_relaxed, memory_order_relaxed);
}

static void sp_look_arm(void) {
    atomic_store_explicit(&sp_look_used, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_look_presenting, NULL, memory_order_relaxed);
    atomic_store_explicit(&sp_look, SP_LOOK_ARMED, memory_order_release);
}

// Closes the look, lets go of its buffers, and adds it to *out. A look with a buffer that isn't done, or failed,
// says nothing: a time is missing from it.
static BOOL sp_look_take(spf_gpu *out) {
    static spf_interval v[SP_LOOK_SLOTS];  // the stats thread's
    atomic_store_explicit(&sp_look, SP_LOOK_OFF, memory_order_relaxed);
    int n = 0;
    BOOL whole = YES;
    for (int i = 0; i < SP_LOOK_SLOTS; i++) {
        id<MTLCommandBuffer> cb = CFBridgingRelease(atomic_exchange_explicit(&sp_look_slot[i].cb, NULL, memory_order_acq_rel));
        if (!cb) continue;
        uint32_t tag = atomic_load_explicit(&sp_look_slot[i].tag, memory_order_relaxed);
        if (cb.status != MTLCommandBufferStatusCompleted) whole = NO;
        else v[n++] = (spf_interval){cb.GPUStartTime, cb.GPUEndTime, tag / 2, tag & 1};
    }
    return whole && spf_add_look(v, n, out);
}

// ---- frames

static _Atomic uint64_t sp_frame_bucket[SPF_BUCKETS], sp_frame_causes[SPF_CAUSES];
static _Atomic uint64_t sp_frame_drawable_ns, sp_frame_drawable_main_ns, sp_frame_drawable_worst_ns;  // running totals; worst per window
static _Atomic uint64_t sp_frame_away_ns, sp_frame_warned_ns;  // when the last of each happened
static _Atomic(void *) sp_frame_presenter;                     // pthread_t of the last present

// The last long gaps, for the stats thread to write: one present at a time adds, one thread takes.
#define SP_GAPS 8
static struct { spf_gap gap; uint64_t at; } sp_gap_ring[SP_GAPS];
static _Atomic uint32_t sp_gap_added, sp_gap_taken, sp_gap_missed;

// The gap the hitch watcher (sphitch.m) is looking at, by the present it began with, 0 for none; and that gap's
// figures once it's over. from is set last, and only for the one wanted, so the watcher reads a finished one.
static _Atomic uint64_t sp_hitch_want;
static struct { spf_gap gap; _Atomic uint64_t from; } sp_hitch_facts;

// From spgpu.m's nextDrawable hook.
static void sp_stats_drawable(uint64_t ns) {
    atomic_fetch_add_explicit(&sp_frame_drawable_ns, ns, memory_order_relaxed);
    if (pthread_main_np()) atomic_fetch_add_explicit(&sp_frame_drawable_main_ns, ns, memory_order_relaxed);
    uint64_t worst = atomic_load_explicit(&sp_frame_drawable_worst_ns, memory_order_relaxed);
    while (ns > worst && !atomic_compare_exchange_weak(&sp_frame_drawable_worst_ns, &worst, ns)) {}
}

static uint64_t sp_frame_main_cpu(void) {
    thread_basic_info_data_t b;
    mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
    if (!sp_frame_main || thread_info(pthread_mach_thread_np(sp_frame_main), THREAD_BASIC_INFO, (thread_info_t)&b, &n)) return 0;
    return (b.user_time.seconds + b.system_time.seconds) * 1000000000ull + (b.user_time.microseconds + b.system_time.microseconds) * 1000ull;
}

// How far into [from, to] the frame before kept the GPU busy, ms. The times are the uptime clock's.
static double sp_frame_gpu_until(id<MTLCommandBuffer> cb, uint64_t from, uint64_t to) {
    if (!cb) return 0;
    MTLCommandBufferStatus st = cb.status;
    if (st == MTLCommandBufferStatusError) return 0;
    double gap = (to - from) / 1e6, until = st == MTLCommandBufferStatusCompleted ? (cb.GPUEndTime - from / 1e9) * 1e3 : gap;
    return until < 0 ? 0 : until > gap ? gap : until;
}

// From the present hooks, for the client's layer, with the buffer that presents. gap: since the present
// before, at `last`; 0 for the first.
static void sp_frame_present(id<MTLCommandBuffer> cb, uint64_t now, uint64_t last) {
    if (atomic_load_explicit(&sp_look, memory_order_relaxed) != SP_LOOK_OFF)
        atomic_store_explicit(&sp_look_presenting, (__bridge void *)cb, memory_order_relaxed);
    // Two threads presenting at once: the second is only counted.
    static atomic_flag busy = ATOMIC_FLAG_INIT;
    if (atomic_flag_test_and_set_explicit(&busy, memory_order_acquire)) return;
    static id<MTLCommandBuffer> before;
    static pthread_t presenter;
    static uint64_t main_cpu, own_cpu, drawable, disk_at, disk;
    static int64_t footprint;
    pthread_t self = pthread_self();
    BOOL on_main = pthread_equal(self, sp_frame_main), same = pthread_equal(self, presenter), slow = last && now - last > SPF_SLOW_NS;
    uint64_t m = sp_frame_main_cpu(), own = on_main ? m : clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    uint64_t d = atomic_load_explicit(&sp_frame_drawable_ns, memory_order_relaxed);
    if (last) atomic_fetch_add_explicit(&sp_frame_bucket[spf_bucket(now - last)], 1, memory_order_relaxed);
    if (slow || now - disk_at > 100000000) {
        struct rusage_info_v2 r;
        memset(&r, 0, sizeof r);
        proc_pid_rusage(getpid(), RUSAGE_INFO_V2, (rusage_info_t *)&r);
        if (slow) {
            spf_gap g = {
                .gap = (now - last) / 1e6, .gpu = sp_frame_gpu_until(before, last, now), .main_cpu = (m - main_cpu) / 1e6,
                .presenter_cpu = same && !on_main ? (own - own_cpu) / 1e6 : 0, .drawable = (d - drawable) / 1e6,
                .read_mb = disk_at ? (r.ri_diskio_bytesread - disk) / 1048576. : 0,
                .grown_mb = disk_at ? ((int64_t)r.ri_phys_footprint - footprint) / 1048576. : 0,
                .away = atomic_load_explicit(&sp_frame_away_ns, memory_order_relaxed) >= last,
                .warned = atomic_load_explicit(&sp_frame_warned_ns, memory_order_relaxed) >= last,
            };
            atomic_fetch_add_explicit(&sp_frame_causes[spf_why(&g)], 1, memory_order_relaxed);
            if (atomic_load_explicit(&sp_hitch_want, memory_order_relaxed) == last) {
                sp_hitch_facts.gap = g;
                atomic_store_explicit(&sp_hitch_facts.from, last, memory_order_release);
            }
            if (now - last > SPF_LONG_NS) {
                uint32_t n = atomic_load_explicit(&sp_gap_added, memory_order_relaxed);
                if (n - atomic_load_explicit(&sp_gap_taken, memory_order_acquire) < SP_GAPS) {
                    sp_gap_ring[n % SP_GAPS].gap = g, sp_gap_ring[n % SP_GAPS].at = now;
                    atomic_store_explicit(&sp_gap_added, n + 1, memory_order_release);
                } else atomic_fetch_add_explicit(&sp_gap_missed, 1, memory_order_relaxed);
            }
        }
        disk = r.ri_diskio_bytesread, footprint = (int64_t)r.ri_phys_footprint, disk_at = now;
    }
    before = cb, presenter = self, main_cpu = m, own_cpu = own, drawable = d;
    atomic_store_explicit(&sp_frame_presenter, (void *)self, memory_order_relaxed);
    atomic_flag_clear_explicit(&busy, memory_order_release);
}

// The next long gap to write, or NO.
static BOOL sp_frame_next_gap(spf_gap *g, uint64_t *at) {
    uint32_t n = atomic_load_explicit(&sp_gap_taken, memory_order_relaxed);
    if (n == atomic_load_explicit(&sp_gap_added, memory_order_acquire)) return NO;
    *g = sp_gap_ring[n % SP_GAPS].gap, *at = sp_gap_ring[n % SP_GAPS].at;
    atomic_store_explicit(&sp_gap_taken, n + 1, memory_order_release);
    return YES;
}

// ---- the window (the stats thread's)

typedef struct { double share; char name[64]; } sp_frame_top;

// What the threads did since the last call: the busiest three by CPU time, and the main and presenting ones'.
// Returns how many there are.
static unsigned sp_frame_threads(double secs, spf_window *w, sp_frame_top top[3]) {
    enum { MAX = 256 };
    typedef struct { uint64_t id, ns; } sp_thread_time;
    static sp_thread_time was[MAX], now[MAX];
    static int nwas;
    thread_act_array_t threads;
    mach_msg_type_number_t n;
    if (task_threads(mach_task_self(), &threads, &n) != KERN_SUCCESS) return 0;
    // By id, not pthread_t: the last presenting thread may be gone.
    static uint64_t main_id;
    if (!main_id && sp_frame_main) pthread_threadid_np(sp_frame_main, &main_id);
    void *presenter = atomic_load_explicit(&sp_frame_presenter, memory_order_relaxed);
    w->presenter_is_main = presenter == (void *)sp_frame_main;
    int kept = 0;
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        thread_identifier_info_data_t ident;
        thread_extended_info_data_t x;
        mach_msg_type_number_t ci = THREAD_IDENTIFIER_INFO_COUNT, cx = THREAD_EXTENDED_INFO_COUNT;
        if (kept < MAX && thread_info(threads[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&ident, &ci) == KERN_SUCCESS &&
            thread_info(threads[i], THREAD_EXTENDED_INFO, (thread_info_t)&x, &cx) == KERN_SUCCESS) {
            uint64_t ns = x.pth_user_time + x.pth_system_time, before = 0;
            for (int k = 0; k < nwas; k++) if (was[k].id == ident.thread_id) { before = was[k].ns; break; }
            now[kept++] = (sp_thread_time){ident.thread_id, ns};
            double ms = (ns - before) / 1e6, share = secs > 0 ? ms / (secs * 10) : 0;
            BOOL is_main = ident.thread_id == main_id, presents = pthread_from_mach_thread_np(threads[i]) == (pthread_t)presenter;
            if (is_main) w->main_ms = ms, w->main_priority = x.pth_curpri;
            if (presents) w->presenter_ms = ms;
            for (int k = 0; k < 3; k++) {
                if (share <= top[k].share) continue;
                memmove(&top[k + 1], &top[k], sizeof top[0] * (2 - k));
                top[k].share = share;
                snprintf(top[k].name, sizeof top[k].name, "%s", is_main ? "main" : x.pth_name[0] ? x.pth_name : presents ? "presenter" : "?");
                break;
            }
        }
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, n * sizeof *threads);
    memcpy(was, now, sizeof was);
    nwas = kept;
    return n;
}

// Everything since the last call but the GPU's part, which sp_look_take adds. Returns the thread count.
static unsigned sp_frame_window(double secs, spf_window *w, sp_frame_top top[3]) {
    static struct rusage_info_v6 r0;
    static uint64_t drawable, drawable_main;
    static uint32_t cores[16];
    struct rusage_info_v6 r;
    memset(&r, 0, sizeof r);
    w->secs = secs;
    w->cpu_known = proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&r) == 0;
    // CPU energy rides on the same RUSAGE_INFO_V6 call (no extra syscall, timer, or wakeup).
    // TASK_POWER_INFO_V2's gpu_energy fields stay 0 under Metal load on Apple Silicon, and its
    // task_energy duplicates ri_energy_nj, so we don't query it.
    w->energy = spf_compute_energy(w->cpu_known, r0.ri_energy_nj, r.ri_energy_nj,
                                   r0.ri_penergy_nj, r.ri_penergy_nj, secs, w->frames);
    if (w->cpu_known) {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        double ms = (double)tb.numer / tb.denom / 1e6;
        w->cpu_ms = (r.ri_user_time - r0.ri_user_time + r.ri_system_time - r0.ri_system_time) * ms;
        w->fast_ms = (r.ri_user_ptime - r0.ri_user_ptime + r.ri_system_ptime - r0.ri_system_ptime) * ms;
        w->runnable_ms = (r.ri_runnable_time - r0.ri_runnable_time) * ms;
        w->instructions = r.ri_instructions - r0.ri_instructions;
        w->cycles = r.ri_cycles - r0.ri_cycles;
        w->fast_instructions = r.ri_pinstructions - r0.ri_pinstructions;
        w->fast_cycles = r.ri_pcycles - r0.ri_pcycles;
        r0 = r;
    }
    for (int i = 0; i < SPF_BUCKETS; i++) w->bucket[i] = atomic_exchange(&sp_frame_bucket[i], 0);
    for (int i = 0; i < SPF_CAUSES; i++) w->causes[i] = atomic_exchange(&sp_frame_causes[i], 0);
    uint64_t d = atomic_load(&sp_frame_drawable_ns), dm = atomic_load(&sp_frame_drawable_main_ns);
    w->drawable_ms = (d - drawable) / 1e6, w->drawable_main_ms = (dm - drawable_main) / 1e6;
    drawable = d, drawable_main = dm;
    w->drawable_worst_ms = atomic_exchange(&sp_frame_drawable_worst_ns, 0) / 1e6;
    for (int i = 0; i < 16; i++) {
        uint32_t c = __atomic_load_n(&sp_frame_main_core[i], __ATOMIC_RELAXED);
        w->main_core[i] = c - cores[i], cores[i] = c;
    }
    qos_class_t qos = QOS_CLASS_UNSPECIFIED;
    if (sp_frame_main) pthread_get_qos_class_np(sp_frame_main, &qos, NULL);
    w->main_qos = qos;
    return sp_frame_threads(secs, w, top);
}

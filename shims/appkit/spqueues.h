// Which dispatch queues the unnamed threads work for, for SP_THREAD_REPORT (#included by spthreads.m).
//
// A workqueue thread has no name of its own: it runs whatever queue needs it next. Its thread info does say
// where its current queue is kept (dispatch_qaddr), and libdispatch exports where a queue keeps its label
// (dispatch_queue_offsets, there for debuggers), so nothing here is a guess about libdispatch's layout: the
// table is tried on the main queue first, and without a right answer no labels are read at all.
//
// A single look mostly finds these threads parked, so each report takes a burst of them, long enough for
// several whole frames, and counts the queue of every unnamed thread that's running (or ready to). With looks
// spread evenly over time, a queue's share of the counts is its share of the time.
//
// Nothing is suspended, so a thread can finish its job, and its queue go away, between any two reads. Every
// read is therefore the kernel's copy (a bad address is an error, not a crash), and a label only counts when
// the thread is still on the same queue afterwards: until then the queue was alive, and the label its own.
#include <dlfcn.h>
#include <mach/mach.h>
#include <pthread.h>
#include <time.h>
#include <unistd.h>

enum { SPQU_LABEL = 64, SPQU_ROWS = 24, SPQU_THREADS = 64, SPQU_LOOKS = 400 };
#define SPQU_BURST_NS 200000000ull  // 8 frames at 40 fps

typedef struct {
    char label[SPQU_LABEL];
    int seen;
    int lo, hi;  // the lowest and highest priority it was seen at
} spqu_row;

typedef struct {
    int looks, seen, nrows;
    uint64_t took_ns, cpu_ns;
    spqu_row rows[SPQU_ROWS];
} spqu_survey;

static BOOL spqu_copy(uint64_t from, void *to, size_t size) {
    vm_size_t got = 0;
    return from && vm_read_overwrite(mach_task_self(), (vm_address_t)from, size, (vm_address_t)to, &got) == KERN_SUCCESS &&
           got == size;
}

// The label at `from`, a piece at a time so the end of a page doesn't lose it. Anything but plain text is
// refused: it isn't a label, and it mustn't get into a log.
static BOOL spqu_text(uint64_t from, char out[SPQU_LABEL]) {
    memset(out, 0, SPQU_LABEL);
    for (size_t at = 0; at < SPQU_LABEL - 1;) {
        size_t size = MIN(8 - (size_t)((from + at) & 7), SPQU_LABEL - 1 - at);  // aligned pieces never cross a page
        if (!spqu_copy(from + at, out + at, size)) return NO;
        for (size_t end = at + size; at < end; at++) {
            if (!out[at]) { memset(out + at, 0, SPQU_LABEL - at); return at > 0; }
            if (out[at] < 0x20 || out[at] > 0x7e) return NO;
        }
    }
    return YES;  // longer than we keep: cut
}

static uint16_t spqu_label_at;  // a label pointer's place in a queue; 0: unknown

static BOOL spqu_label(uint64_t queue, char out[SPQU_LABEL]) {
    uint64_t text = 0;
    return spqu_label_at && spqu_copy(queue + spqu_label_at, &text, sizeof text) && spqu_text(text, out);
}

// Call once. NO when this system's libdispatch doesn't say where labels are, or says it wrongly.
static BOOL spqu_ready(void) {
    const uint16_t *offsets = dlsym(RTLD_DEFAULT, "dispatch_queue_offsets");  // version, label, label's size, ...
    if (!offsets || offsets[2] != sizeof(char *) || !offsets[1]) return NO;
    spqu_label_at = offsets[1];
    char main[SPQU_LABEL];
    dispatch_queue_t q = dispatch_get_main_queue();
    if (spqu_label((uint64_t)(uintptr_t)(__bridge void *)q, main) && !strcmp(main, dispatch_queue_get_label(q))) return YES;
    spqu_label_at = 0;
    return NO;
}

// The label of the queue whose pointer the thread keeps at `slot`.
static void spqu_name(uint64_t slot, char out[SPQU_LABEL]) {
    uint64_t queue = 0, after = 0;
    if (!spqu_copy(slot, &queue, sizeof queue) || !queue) {
        strlcpy(out, "(between jobs)", SPQU_LABEL);
        return;
    }
    BOOL ok = spqu_label(queue, out);
    if (!spqu_copy(slot, &after, sizeof after) || after != queue) strlcpy(out, "(just finished)", SPQU_LABEL);
    else if (!ok) strlcpy(out, "(no label)", SPQU_LABEL);
}

static void spqu_count(spqu_survey *s, const char *label, int priority) {
    int k = 0;
    while (k < s->nrows && strcmp(s->rows[k].label, label)) k++;
    if (k == s->nrows) {
        if (k == SPQU_ROWS) k--, label = "(others)";
        else s->nrows++, s->rows[k].seen = 0, s->rows[k].lo = s->rows[k].hi = priority;
        strlcpy(s->rows[k].label, label, SPQU_LABEL);
    }
    spqu_row *r = &s->rows[k];
    r->seen++, s->seen++;
    r->lo = MIN(r->lo, priority), r->hi = MAX(r->hi, priority);
}

// One burst. `stop` ends it early. The rows come back with the most seen first.
static void spqu_look(spqu_survey *s, uint64_t main_tid, BOOL (^stop)(void)) {
    memset(s, 0, sizeof *s);
    if (!spqu_label_at) return;
    uint64_t start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t n = 0;
    if (task_threads(mach_task_self(), &threads, &n) != KERN_SUCCESS) return;
    thread_act_t ports[SPQU_THREADS];
    uint64_t slots[SPQU_THREADS];
    int count = 0;
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        thread_identifier_info_data_t ident;
        thread_extended_info_data_t x;
        mach_msg_type_number_t ci = THREAD_IDENTIFIER_INFO_COUNT, cx = THREAD_EXTENDED_INFO_COUNT;
        if (count < SPQU_THREADS &&
            thread_info(threads[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&ident, &ci) == KERN_SUCCESS &&
            thread_info(threads[i], THREAD_EXTENDED_INFO, (thread_info_t)&x, &cx) == KERN_SUCCESS &&
            ident.thread_id != main_tid && !x.pth_name[0] && ident.dispatch_qaddr) {
            ports[count] = threads[i], slots[count++] = ident.dispatch_qaddr;
        } else {
            mach_port_deallocate(mach_task_self(), threads[i]);
        }
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads, n * sizeof *threads);

    uint32_t dice = (uint32_t)start | 1;
    while (count && s->looks < SPQU_LOOKS && !stop()) {
        for (int i = 0; i < count; i++) {
            thread_extended_info_data_t x;
            mach_msg_type_number_t cx = THREAD_EXTENDED_INFO_COUNT;
            // A thread that has ended says so here, and its slot isn't read.
            if (thread_info(ports[i], THREAD_EXTENDED_INFO, (thread_info_t)&x, &cx) != KERN_SUCCESS) continue;
            if (x.pth_run_state != TH_STATE_RUNNING || x.pth_name[0]) continue;
            char label[SPQU_LABEL];
            spqu_name(slots[i], label);
            spqu_count(s, label, x.pth_curpri);
        }
        s->looks++;
        if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start >= SPQU_BURST_NS) break;
        dice ^= dice << 13, dice ^= dice >> 17, dice ^= dice << 5;
        usleep(300 + dice % 500);  // uneven, so it can't keep step with the frame's own jobs
    }
    for (int i = 0; i < count; i++) mach_port_deallocate(mach_task_self(), ports[i]);
    for (int i = 1; i < s->nrows; i++) {
        spqu_row key = s->rows[i];
        int j = i - 1;
        for (; j >= 0 && s->rows[j].seen < key.seen; j--) s->rows[j + 1] = s->rows[j];
        s->rows[j + 1] = key;
    }
    s->took_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
    s->cpu_ns = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu;
}

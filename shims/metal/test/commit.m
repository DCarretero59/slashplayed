// The class of Metal's commit work (spcommit.m, for SP_CLOCK_TRIAL) on the Mac's own Metal, with the toy's own command
// queues. What the threads are on comes from the kernel, through SP_THREAD_REPORT's own look at them (spqueues.h).
//   clang -fobjc-arc -framework Metal -framework Foundation commit.m -o commit; one case per process:
//   ./commit <off|made|classes|switch|gone|missing>
#import <Foundation/Foundation.h>
#include <stdio.h>

static _Atomic int said;
static void sp_stub_log(const char *what) { said++, fprintf(stderr, "%s\n", what); }
#define SP_LOG_ONCE(what) do { static _Atomic int once; if (!once++) sp_stub_log(what); } while (0)
#include "../spcommit.m"
#include "../../appkit/spqueues.h"

#define CHECK(is, ...) do { \
    BOOL ok = !!(is); \
    printf(__VA_ARGS__), printf("%s\n", ok ? "" : ": FAIL"); \
    if (!ok) exit(1); \
} while (0)

static id<MTLDevice> dev;
static NSString *commit_label(id queue) {
    dispatch_queue_t q = ((id (*)(id, SEL))objc_msgSend)(queue, sel_registerName("commitQueue"));
    return q ? @(dispatch_queue_get_label(q)) : nil;
}

// 16 small command buffers a frame, as the client has; returns how many ended well, in the order they were committed.
static _Atomic BOOL stop;
static int frames(id<MTLCommandQueue> queue, int count, BOOL (^low)(int frame)) {
    id<MTLBuffer> b = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    __block int next = 0, good = 0;
    dispatch_group_t all = dispatch_group_create();
    for (int f = 0; f < count && !stop; f++) @autoreleasepool {
        if (low) sp_metal_commits_low(low(f));
        for (int i = 0; i < 16; i++) {
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
            [e fillBuffer:b range:NSMakeRange(0, 4096) value:(uint8_t)i];
            [e endEncoding];
            int n = f * 16 + i;
            dispatch_group_enter(all);
            [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
                good += done.status == MTLCommandBufferStatusCompleted && n == next, next = n + 1;
                dispatch_group_leave(all);
            }];
            [cb commit];
        }
        usleep(4000);
    }
    dispatch_group_wait(all, DISPATCH_TIME_FOREVER);
    return good;
}

static int priority_here(void) {
    thread_extended_info_data_t x;
    mach_msg_type_number_t n = THREAD_EXTENDED_INFO_COUNT;
    return thread_info(pthread_mach_thread_np(pthread_self()), THREAD_EXTENDED_INFO, (thread_info_t)&x, &n) ? -1 : x.pth_curpri;
}

// How many of the looks at the commit queue's thread had it above the utility class, from 100 on; -1: it was never seen.
static double raised(id<MTLCommandQueue> queue, BOOL low) {
    stop = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [NSThread detachNewThreadWithBlock:^{
        frames(queue, INT_MAX, ^BOOL(int f) { (void)f; return low; });
        dispatch_semaphore_signal(done);
    }];
    int seen = 0, high = 0;
    for (uint64_t end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 20000000000ull; seen < 100 && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < end; usleep(200)) {
        thread_act_array_t threads;
        mach_msg_type_number_t n = 0;
        if (task_threads(mach_task_self(), &threads, &n)) continue;
        for (mach_msg_type_number_t i = 0; i < n; i++) {
            thread_identifier_info_data_t ident;
            thread_extended_info_data_t x;
            mach_msg_type_number_t ci = THREAD_IDENTIFIER_INFO_COUNT, cx = THREAD_EXTENDED_INFO_COUNT;
            char label[SPQU_LABEL] = "";
            if (!thread_info(threads[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&ident, &ci) &&
                !thread_info(threads[i], THREAD_EXTENDED_INFO, (thread_info_t)&x, &cx) && x.pth_run_state == TH_STATE_RUNNING)
                spqu_name(ident.dispatch_qaddr, label);
            if (!strcmp(label, "sp commit")) seen++, high += x.pth_curpri > 20;
            mach_port_deallocate(mach_task_self(), threads[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)threads, n * sizeof *threads);
    }
    stop = YES;
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    stop = NO;
    return seen ? (double)high / seen : -1;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *mode = argc > 1 ? argv[1] : "";
        setvbuf(stdout, NULL, _IONBF, 0);
        dev = MTLCreateSystemDefaultDevice();
        if (!dev) return printf("no GPU here, so nothing to test\n"), 0;
        IMP was = [(id)dev methodForSelector:@selector(newCommandQueue)];
        BOOL off = !strcmp(mode, "off"), missing = !strcmp(mode, "missing");
        if (off) unsetenv("SP_CLOCK_TRIAL");
        else setenv("SP_CLOCK_TRIAL", "1", 1);
        if (missing) spcq_setter = "setNoSuchQueue:";
        spcq_install(dev);
        CHECK(!sp_metal_commits_low(YES) && !spcq_low, "nothing to change before there's a queue");

        if (off || missing) {
            CHECK((was == [(id)dev methodForSelector:@selector(newCommandQueue)]) == off, off ? "nothing is hooked" : "hooked");
            id<MTLCommandQueue> a = [dev newCommandQueue], b = [dev newCommandQueueWithMaxCommandBufferCount:8];
            CHECK(a && b && !commit_label(a) && !commit_label(b), "the queues are as Metal makes them");
            CHECK(!sp_metal_commits_low(YES) && !spcq_low, "and can't be low");
            CHECK(said == missing, "%d lines", said);
            CHECK(frames(a, 20, nil) == 320, "320 command buffers, in order");
        } else if (!strcmp(mode, "made")) {
            MTLCommandQueueDescriptor *d = [MTLCommandQueueDescriptor new];
            d.maxCommandBufferCount = 8;
            id<MTLCommandQueue> all[] = {[dev newCommandQueue], [dev newCommandQueueWithMaxCommandBufferCount:8], [dev newCommandQueueWithDescriptor:d]};
            for (int i = 0; i < 3; i++) {
                CHECK([commit_label(all[i]) isEqual:@"sp commit"], "queue %d commits on ours", i);
                CHECK(frames(all[i], 20, nil) == 320, "320 command buffers, in order");
            }
            CHECK(spcq_made == 3 && said == 1, "three, one line");
            CHECK(!commit_label(d) && d.maxCommandBufferCount == 8, "the caller's descriptor is as it was");
            dispatch_queue_t own = dispatch_queue_create("toy", NULL);
            ((void (*)(id, SEL, id))objc_msgSend)(d, sel_registerName("setCommitQueue:"), own);
            CHECK([commit_label([dev newCommandQueueWithDescriptor:d]) isEqual:@"toy"] && spcq_made == 3, "one that brings its own keeps it");
        } else if (!strcmp(mode, "classes")) {
            // A command line tool's threads stay at the default class's priority without an app's role.
            task_category_policy_data_t role = {TASK_FOREGROUND_APPLICATION};
            task_policy_set(mach_task_self(), TASK_CATEGORY_POLICY, (task_policy_t)&role, TASK_CATEGORY_POLICY_COUNT);
            pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
            CHECK(spqu_ready(), "queues have labels");
            id<MTLCommandQueue> q = [dev newCommandQueue];
            if (priority_here() < 40) return printf("this process is held at %d, so classes can't be told apart\n", priority_here()), 0;
            double up = raised(q, NO), down = raised(q, YES), again = raised(q, NO);
            CHECK(up > 0.8, "as Metal has it: %.0f%% raised", 100 * up);
            CHECK(down >= 0 && down < 0.2, "low: %.0f%% raised", 100 * down);
            CHECK(again > 0.8, "and back: %.0f%% raised", 100 * again);
        } else if (!strcmp(mode, "switch")) {
            id<MTLCommandQueue> q = [dev newCommandQueue];
            CHECK(sp_metal_commits_low(NO), "there's a queue to change");
            CHECK(frames(q, 300, ^BOOL(int f) { return f / 3 % 2; }) == 4800, "4800 command buffers across 100 changes, in order");
        } else if (!strcmp(mode, "gone")) {
            __weak dispatch_queue_t last;
            @autoreleasepool {
                for (int i = 0; i < 100; i++) @autoreleasepool {
                    id<MTLCommandQueue> q = [dev newCommandQueue];
                    CHECK(frames(q, 1, ^BOOL(int f) { (void)f; return i % 2; }) == 16, "queue %d", i);
                    last = objc_getAssociatedObject(q, &spcq_key);
                }
            }
            for (int i = 0; i < 2000 && last; i++) usleep(1000);
            CHECK(!last, "a queue that's gone takes ours with it");
        } else {
            return printf("no case %s\n", mode), 2;
        }
    }
    return 0;
}

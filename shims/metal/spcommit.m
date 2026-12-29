// SP_CLOCK_TRIAL's part in Metal: the thread that hands the client's command buffers to the GPU can go to the slow cores.
// #included by libspMetal.m (scripts/recon/gen_stubs.py). Off with the trial, and then nothing here is hooked.
//
// Each command queue has a dispatch queue that does this, once for every command buffer, nearly all of it in the kernel's
// submit call. Metal runs it in the user-interactive class whatever class commits, so it can keep the fast cores awake
// when everything else has left them. The thread belongs to the system, and a priority set on it would follow it to
// other queues. But a command queue takes a dispatch queue of ours for this work, in its descriptor.
//
// That choice is for good: libdispatch calls changing the target of a queue that something targets undefined. So ours is
// in the utility class from the start, and usually raised: a queue runs at the class of the highest thing that waits in
// it, so an empty block of Metal's own class ahead of each commit has it as Metal would. A policy that wants it low only
// leaves those blocks out, which can't fail, and neither can the way back.
//
// setCommitQueue: isn't in Metal's headers. Without it, queues are made as they always were.
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <stdatomic.h>

static const char *spcq_setter = "setCommitQueue:", *spcq_getter = "commitQueue";  // the tests name one that isn't there
static _Atomic BOOL spcq_low;      // commits go without the block that raises them
static _Atomic unsigned spcq_made;  // command queues with a commit queue of ours
static const char spcq_key;        // a command queue's commit queue
static dispatch_block_t spcq_raise;

static id (*spcq_make_orig)(id, SEL, MTLCommandQueueDescriptor *) NS_RETURNS_RETAINED;
NS_RETURNS_RETAINED static id spcq_make(id self, SEL _cmd, MTLCommandQueueDescriptor *asked) {
    MTLCommandQueueDescriptor *d = [asked copy];  // the caller's stays as it is
    SEL set = sel_registerName(spcq_setter), get = sel_registerName(spcq_getter);
    if (![d respondsToSelector:set] || ![d respondsToSelector:get]) {
        SP_LOG_ONCE("commits: Metal takes no commit queue here, so its own is left as it is");
        return spcq_make_orig(self, _cmd, asked);
    }
    if (((id (*)(id, SEL))objc_msgSend)(d, get)) return spcq_make_orig(self, _cmd, asked);  // it brings its own
    // Not a global queue as its target: those wait for a thread when others are busy, and Metal's own doesn't.
    dispatch_queue_t q = dispatch_queue_create("sp commit", dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL_WITH_AUTORELEASE_POOL, QOS_CLASS_UTILITY, 0));
    ((void (*)(id, SEL, id))objc_msgSend)(d, set, q);
    id queue = spcq_make_orig(self, _cmd, d);
    if (!queue) return spcq_make_orig(self, _cmd, asked);
    objc_setAssociatedObject(queue, &spcq_key, q, OBJC_ASSOCIATION_RETAIN);
    atomic_fetch_add_explicit(&spcq_made, 1, memory_order_release);
    SP_LOG_ONCE("commits: on a queue of ours, for SP_CLOCK_TRIAL");
    return queue;
}

// The two without a descriptor, in terms of the one with. 64 is what Metal's headers say a queue has without a number.
NS_RETURNS_RETAINED static id spcq_make_count(id self, SEL _cmd, NSUInteger count) {
    (void)_cmd;
    MTLCommandQueueDescriptor *d = [MTLCommandQueueDescriptor new];
    d.maxCommandBufferCount = count;
    return spcq_make(self, @selector(newCommandQueueWithDescriptor:), d);
}
NS_RETURNS_RETAINED static id spcq_make_plain(id self, SEL _cmd) { return spcq_make_count(self, _cmd, 64); }

static void (*spcq_commit_orig)(id, SEL);
static void spcq_commit(id<MTLCommandBuffer> self, SEL _cmd) {
    if (!atomic_load_explicit(&spcq_low, memory_order_relaxed)) {
        dispatch_queue_t q = objc_getAssociatedObject(self.commandQueue, &spcq_key);
        if (q) dispatch_async(q, spcq_raise);  // before the commit, or its work could begin low
    }
    spcq_commit_orig(self, _cmd);
}

// For spclock.m. NO: there's no queue it could change anything for.
__attribute__((visibility("default"))) BOOL sp_metal_commits_low(BOOL low) {
    BOOL any = atomic_load_explicit(&spcq_made, memory_order_acquire) > 0;
    atomic_store_explicit(&spcq_low, low && any, memory_order_relaxed);
    return any;
}

// Before the client has the device, and so before it makes a queue.
static void spcq_install(id<MTLDevice> dev) {
    if (atoi(getenv("SP_CLOCK_TRIAL") ?: "0") < 1) return;
    Class c = object_getClass(dev), cb = object_getClass([[dev newCommandQueue] commandBuffer]);
    Method with = class_getInstanceMethod(c, @selector(newCommandQueueWithDescriptor:));
    Method count = class_getInstanceMethod(c, @selector(newCommandQueueWithMaxCommandBufferCount:));
    Method plain = class_getInstanceMethod(c, @selector(newCommandQueue));
    Method commit = cb ? class_getInstanceMethod(cb, @selector(commit)) : NULL;
    if (!with || !count || !plain || !commit) {
        sp_stub_log("commits: Metal's queues aren't made as expected here, so they're left as they are");
        return;
    }
    spcq_raise = dispatch_block_create_with_qos_class(DISPATCH_BLOCK_ENFORCE_QOS_CLASS, QOS_CLASS_USER_INTERACTIVE, 0, ^{});
    spcq_commit_orig = (void *)method_setImplementation(commit, (IMP)spcq_commit);
    spcq_make_orig = (void *)method_setImplementation(with, (IMP)spcq_make);
    method_setImplementation(count, (IMP)spcq_make_count);
    method_setImplementation(plain, (IMP)spcq_make_plain);
}

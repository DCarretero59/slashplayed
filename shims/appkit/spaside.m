// Memory set aside while the app is in the background. #included in the generated libspAppKit.m (gen_stubs.py
// EXTRA_INCLUDES) after spgpu.m, whose gate it works under, and before spstats.m.
//
// iOS holds an app in the background to a lower memory limit than in the foreground (on an iPhone with an A20
// Pro 6,143 MB against 8,191). It fell there within about a second of leaving, as sustained execution ended, and
// in 5 of 11 trips before the scene was told it was in the background. Forever plays at up to 6,500 MB there,
// and an app over its limit is killed: the player comes back to a whole launch. Nothing the shims hold is
// worth giving back, and the client has no way to be asked, but about 2.4 GB of it is Metal's, and memory
// marked volatile (MTLPurgeableStateVolatile) leaves the footprint while its contents stay, unless the
// system runs short and takes them. So on leaving, and only when the footprint is over the lower limit less a
// margin:
// - With the GPU paused and drained (spgpu.m), just enough of the client's GPU-private memory is copied to a
//   file, then marked volatile. Only the GPU can write private memory, so nothing changes it until the gate
//   opens again, and the copy stays right.
// - On return, before the gate opens, it's marked nonvolatile again. Metal says which of it was taken
//   meanwhile, and that is refilled from the file. Either way the client finds the memory as it left it.
// A step that fails (no disk space, a GPU error, too slow) leaves that memory alone, as if this weren't here.
//
// Very near the lower limit or over it, that's done as the scene stops being active: the background is too late.
//
// What the lower limit is: no call says. A launching app starts out under it, so the footprint and what
// os_proc_available_memory() says is left add up to it at the scene's first events; in the foreground they add
// up to the higher one. A game started again from its own start screen has the higher one from the first event,
// so the lowest one seen is kept for later launches on the same iOS. Where the two are the same (an M1 iPad),
// nothing here is even hooked.
#import <Metal/Metal.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <sys/mount.h>
#include <unistd.h>

#include "spaside_policy.h"

#define SP_ASIDE_STAGING (32u << 20)          // the buffer copies go through, a chunk at a time
#define SP_ASIDE_SMALLEST SP_ASIDE_MB         // a resource outside a heap below this isn't worth listing
#define SP_ASIDE_DISK_LEFT (1024 * SP_ASIDE_MB)
// iOS gives a scene a few seconds to go to the background. No copy is begun that looks like ending past the first,
// and past the second one that's under way is given up: a single heap can be all that's wanted, or the storage slow.
static uint64_t sp_aside_save_ms = 1500, sp_aside_give_up_ms = 3000;
static uint64_t sp_aside_room_wait_ms = 5000;  // for the foreground's limit to come back

static void sp_aside_say(NSString *s) {
    os_log(OS_LOG_DEFAULT, "[sp:AppKit] memory: %{public}s", s.UTF8String);
    fprintf(stderr, "[sp:AppKit] memory: %s\n", s.UTF8String);
}

// The footprint, and in *graphics (may be NULL) Metal's part of it.
static uint64_t sp_aside_task_footprint(uint64_t *graphics) {
    task_vm_info_data_t vm;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    memset(&vm, 0, sizeof vm);
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) != KERN_SUCCESS) return 0;
    if (graphics) *graphics = (uint64_t)MAX(vm.ledger_tag_graphics_footprint, 0);
    return vm.phys_footprint;
}
#ifndef SP_ASIDE_TEST_HARNESS  // a harness on the Mac, which has no such limit, brings its own
extern size_t os_proc_available_memory(void);
static uint64_t sp_aside_available(void) { return os_proc_available_memory(); }  // 0: no limit at all, or none left
static uint64_t sp_aside_footprint(void) { return sp_aside_task_footprint(NULL); }

// The lowest limit any launch on this iOS has seen, 0 for none yet: another iOS may have other limits.
#define SP_ASIDE_SAVED @"spMemoryLimit"
static uint64_t sp_aside_saved(void) {
    NSDictionary *d = [NSUserDefaults.standardUserDefaults dictionaryForKey:SP_ASIDE_SAVED];
    NSNumber *limit = d[@"limit"];
    if (![d[@"system"] isEqual:NSProcessInfo.processInfo.operatingSystemVersionString]) return 0;
    return [limit isKindOfClass:NSNumber.class] ? limit.unsignedLongLongValue : 0;
}
static void sp_aside_save(uint64_t limit) {
    [NSUserDefaults.standardUserDefaults setObject:@{@"system": NSProcessInfo.processInfo.operatingSystemVersionString,
                                                     @"limit": @(limit)} forKey:SP_ASIDE_SAVED];
}
#endif

// ---- the limits

static _Atomic uint64_t sp_aside_lowest;   // the lowest limit seen, in this launch or an earlier one
static _Atomic uint64_t sp_aside_highest;  // the highest one seen in this launch

// The limit now, or 0 when it can't be told (there is none, or the footprint kept moving while it was read).
static uint64_t sp_aside_limit(void) {
    for (int i = 0; i < 5; i++) {
        uint64_t before = sp_aside_available(), footprint = sp_aside_footprint(), after = sp_aside_available();
        uint64_t moved = before > after ? before - after : after - before;
        if (before && after && footprint && moved <= 16 * SP_ASIDE_MB) return footprint + after;
    }
    return 0;
}

// Called at the app's and scene's events (spstats.m), the first of them at launch.
static void sp_aside_note_limit(void) {
    uint64_t limit = sp_aside_limit();
    if (!limit) return;
    if (limit > sp_aside_highest) sp_aside_highest = limit;
    uint64_t saved = sp_aside_lowest ? 0 : sp_aside_saved();  // read once: from here on lowest is set
    if (saved && saved < limit) sp_aside_lowest = saved;
    if (sp_aside_lowest && limit >= sp_aside_lowest) return;
    // Two readings of one limit are a little apart: only a really lower one is worth writing down.
    if (!saved || limit + 16 * SP_ASIDE_MB < saved) sp_aside_save(limit);
    sp_aside_lowest = limit;
}

// ---- the client's private Metal memory, listed without keeping it alive

static os_unfair_lock sp_aside_lock = OS_UNFAIR_LOCK_INIT;
static __weak id *sp_aside_list;
static size_t sp_aside_count, sp_aside_room;
// Something may live in a heap without being listed: no heap goes aside then, for the rest of the run.
static _Atomic BOOL sp_aside_unlisted;

static void sp_aside_register(id resource) {
    if (!resource) return;
    os_unfair_lock_lock(&sp_aside_lock);
    if (sp_aside_count == sp_aside_room) {
        // Full: drop the ones that are gone, and double it when that frees less than half.
        size_t live = 0;
        for (size_t i = 0; i < sp_aside_count; i++) {
            id r = sp_aside_list[i];
            if (!r) continue;
            if (live != i) {
                sp_aside_list[live] = r;
                sp_aside_list[i] = nil;
            }
            live++;
        }
        sp_aside_count = live;
        if (live * 2 >= sp_aside_room) {
            size_t room = sp_aside_room ? sp_aside_room * 2 : 4096;
            __weak id *bigger = (__weak id *)calloc(room, sizeof(id));
            if (!bigger) {
                sp_aside_unlisted = YES;
                os_unfair_lock_unlock(&sp_aside_lock);
                return;
            }
            for (size_t i = 0; i < live; i++) {
                bigger[i] = sp_aside_list[i];
                sp_aside_list[i] = nil;
            }
            free((void *)sp_aside_list);
            sp_aside_list = bigger;
            sp_aside_room = room;
        }
    }
    sp_aside_list[sp_aside_count++] = resource;
    os_unfair_lock_unlock(&sp_aside_lock);
}

static NSArray *sp_aside_live(void) {
    NSMutableArray *live = [NSMutableArray new];
    os_unfair_lock_lock(&sp_aside_lock);
    for (size_t i = 0; i < sp_aside_count; i++) {
        id r = sp_aside_list[i];
        if (r) [live addObject:r];
    }
    os_unfair_lock_unlock(&sp_aside_lock);
    return live;
}

static Class sp_aside_heap_class;

// Each returns what its caller owns, so NS_RETURNS_RETAINED, as in spbc.m.
#define SP_ASIDE_ORIG(name, ...) static id (*name##_orig)(id, SEL, ##__VA_ARGS__) NS_RETURNS_RETAINED
SP_ASIDE_ORIG(sp_aside_dev_texture, MTLTextureDescriptor *);
NS_RETURNS_RETAINED static id sp_aside_dev_texture(id self, SEL _cmd, MTLTextureDescriptor *d) {
    id<MTLTexture> t = sp_aside_dev_texture_orig(self, _cmd, d);
    if (t.storageMode == MTLStorageModePrivate && t.allocatedSize >= SP_ASIDE_SMALLEST) sp_aside_register(t);
    return t;
}
SP_ASIDE_ORIG(sp_aside_dev_buffer, NSUInteger, MTLResourceOptions);
NS_RETURNS_RETAINED static id sp_aside_dev_buffer(id self, SEL _cmd, NSUInteger length, MTLResourceOptions options) {
    id<MTLBuffer> b = sp_aside_dev_buffer_orig(self, _cmd, length, options);
    if (length >= SP_ASIDE_SMALLEST && b.storageMode == MTLStorageModePrivate) sp_aside_register(b);
    return b;
}
SP_ASIDE_ORIG(sp_aside_dev_heap, MTLHeapDescriptor *);
NS_RETURNS_RETAINED static id sp_aside_dev_heap(id self, SEL _cmd, MTLHeapDescriptor *d) {
    id<MTLHeap> h = sp_aside_dev_heap_orig(self, _cmd, d);
    // Memory of a heap for sparse resources is handed to textures and buffers made outside it.
    if (h.type != MTLHeapTypeAutomatic && h.type != MTLHeapTypePlacement) return h;
    if (@available(iOS 26, macOS 26, visionOS 26, *))
        if (d.maxCompatiblePlacementSparsePageSize) return h;
    if (h.storageMode == MTLStorageModePrivate && object_getClass(h) == sp_aside_heap_class) sp_aside_register(h);
    return h;
}
// Everything made in a heap is listed, however small: a heap goes aside whole, so all of it must be known.
SP_ASIDE_ORIG(sp_aside_heap_texture, MTLTextureDescriptor *);
NS_RETURNS_RETAINED static id sp_aside_heap_texture(id self, SEL _cmd, MTLTextureDescriptor *d) {
    id t = sp_aside_heap_texture_orig(self, _cmd, d);
    sp_aside_register(t);
    return t;
}
SP_ASIDE_ORIG(sp_aside_heap_texture_at, MTLTextureDescriptor *, NSUInteger);
NS_RETURNS_RETAINED static id sp_aside_heap_texture_at(id self, SEL _cmd, MTLTextureDescriptor *d, NSUInteger offset) {
    id t = sp_aside_heap_texture_at_orig(self, _cmd, d, offset);
    sp_aside_register(t);
    return t;
}
SP_ASIDE_ORIG(sp_aside_heap_buffer, NSUInteger, MTLResourceOptions);
NS_RETURNS_RETAINED static id sp_aside_heap_buffer(id self, SEL _cmd, NSUInteger length, MTLResourceOptions options) {
    id b = sp_aside_heap_buffer_orig(self, _cmd, length, options);
    sp_aside_register(b);
    return b;
}
SP_ASIDE_ORIG(sp_aside_heap_buffer_at, NSUInteger, MTLResourceOptions, NSUInteger);
NS_RETURNS_RETAINED static id sp_aside_heap_buffer_at(id self, SEL _cmd, NSUInteger length, MTLResourceOptions options,
                                                      NSUInteger offset) {
    id b = sp_aside_heap_buffer_at_orig(self, _cmd, length, options, offset);
    sp_aside_register(b);
    return b;
}
// These can't be copied, so a heap with one in it stays.
SP_ASIDE_ORIG(sp_aside_heap_accel, NSUInteger);
NS_RETURNS_RETAINED static id sp_aside_heap_accel(id self, SEL _cmd, NSUInteger size) {
    id a = sp_aside_heap_accel_orig(self, _cmd, size);
    sp_aside_register(a);
    return a;
}
SP_ASIDE_ORIG(sp_aside_heap_accel_at, NSUInteger, NSUInteger);
NS_RETURNS_RETAINED static id sp_aside_heap_accel_at(id self, SEL _cmd, NSUInteger size, NSUInteger offset) {
    id a = sp_aside_heap_accel_at_orig(self, _cmd, size, offset);
    sp_aside_register(a);
    return a;
}
SP_ASIDE_ORIG(sp_aside_heap_accel_desc, id);
NS_RETURNS_RETAINED static id sp_aside_heap_accel_desc(id self, SEL _cmd, id d) {
    id a = sp_aside_heap_accel_desc_orig(self, _cmd, d);
    sp_aside_register(a);
    return a;
}
SP_ASIDE_ORIG(sp_aside_heap_accel_desc_at, id, NSUInteger);
NS_RETURNS_RETAINED static id sp_aside_heap_accel_desc_at(id self, SEL _cmd, id d, NSUInteger offset) {
    id a = sp_aside_heap_accel_desc_at_orig(self, _cmd, d, offset);
    sp_aside_register(a);
    return a;
}

// Whether sels (n of them) are all the ways this OS's Metal has to make something in a heap: its own protocol
// says, so a maker a later one adds is noticed.
static BOOL sp_aside_all_makers(Protocol *heap, const char *const *sels, size_t n) {
    if (!heap) return NO;
    BOOL all = YES;
    for (int required = 0; required < 2; required++) {
        unsigned count = 0;
        struct objc_method_description *m = protocol_copyMethodDescriptionList(heap, required, YES, &count);
        for (unsigned i = 0; i < count; i++) {
            const char *name = sel_getName(m[i].name);
            BOOL known = strncmp(name, "new", 3) != 0;
            for (size_t k = 0; k < n && !known; k++) known = strcmp(name, sels[k]) == 0;
            if (known) continue;
            all = NO;
            sp_aside_say([NSString stringWithFormat:@"heaps stay in the background: -[MTLHeap %s] isn't known", name]);
        }
        free(m);
    }
    return all;
}

static id<MTLDevice> sp_aside_device;  // nil unless the hooks are in
static BOOL sp_aside_tried;

// Called once, with the client's first Metal layer (spgpu.m), so from the foreground. What the client made
// before isn't listed, and stays as it is.
static void sp_aside_attach(id<MTLDevice> dev) {
    if (sp_aside_tried || !dev) return;
    sp_aside_tried = YES;
    uint64_t now = sp_aside_limit();
    if (now > sp_aside_highest) sp_aside_highest = now;
    if (!sp_aside_limit_drops(sp_aside_lowest, sp_aside_highest)) {
        sp_aside_say([NSString stringWithFormat:@"no lower limit seen for the background (%llu MB at launch, %llu MB now)",
                      (unsigned long long)sp_aside_lowest >> 20, now >> 20]);
        return;
    }
    // Without BC textures spbc.m stands in for them, and refuses to read them back: they couldn't be copied.
    if (!dev.supportsBCTextureCompression) {
        sp_aside_say(@"nothing is set aside in the background on a GPU without BC textures");
        return;
    }
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.size = 1 << 16;
    hd.storageMode = MTLStorageModePrivate;
    sp_aside_heap_class = object_getClass([dev newHeapWithDescriptor:hd]);
    struct { Class cls; const char *sel; IMP fn; IMP *orig; } hooks[] = {
#define SP_ASIDE_HOOK(c, s, f) {c, s, (IMP)f, (IMP *)&f##_orig}
        // The heap's first: every heap that gets listed has had all of its resources listed.
        SP_ASIDE_HOOK(sp_aside_heap_class, "newTextureWithDescriptor:", sp_aside_heap_texture),
        SP_ASIDE_HOOK(sp_aside_heap_class, "newTextureWithDescriptor:offset:", sp_aside_heap_texture_at),
        SP_ASIDE_HOOK(sp_aside_heap_class, "newBufferWithLength:options:", sp_aside_heap_buffer),
        SP_ASIDE_HOOK(sp_aside_heap_class, "newBufferWithLength:options:offset:", sp_aside_heap_buffer_at),
        SP_ASIDE_HOOK(sp_aside_heap_class, "newAccelerationStructureWithSize:", sp_aside_heap_accel),
        SP_ASIDE_HOOK(sp_aside_heap_class, "newAccelerationStructureWithSize:offset:", sp_aside_heap_accel_at),
        SP_ASIDE_HOOK(sp_aside_heap_class, "newAccelerationStructureWithDescriptor:", sp_aside_heap_accel_desc),
        SP_ASIDE_HOOK(sp_aside_heap_class, "newAccelerationStructureWithDescriptor:offset:", sp_aside_heap_accel_desc_at),
        SP_ASIDE_HOOK(object_getClass(dev), "newHeapWithDescriptor:", sp_aside_dev_heap),
        SP_ASIDE_HOOK(object_getClass(dev), "newTextureWithDescriptor:", sp_aside_dev_texture),
        SP_ASIDE_HOOK(object_getClass(dev), "newBufferWithLength:options:", sp_aside_dev_buffer),
#undef SP_ASIDE_HOOK
    };
    const size_t n = sizeof hooks / sizeof *hooks;
    for (size_t i = 0; i < n; i++)
        if (!class_getInstanceMethod(hooks[i].cls, sel_registerName(hooks[i].sel))) {
            sp_aside_say([NSString stringWithFormat:@"nothing is set aside in the background: no %s", hooks[i].sel]);
            return;
        }
    const char *makers[sizeof hooks / sizeof *hooks];
    size_t known = 0;
    for (size_t i = 0; i < n; i++)
        if (hooks[i].cls == sp_aside_heap_class) makers[known++] = hooks[i].sel;
    if (!sp_aside_all_makers(objc_getProtocol("MTLHeap"), makers, known)) sp_aside_unlisted = YES;
    for (size_t i = 0; i < n; i++) {
        Method m = class_getInstanceMethod(hooks[i].cls, sel_registerName(hooks[i].sel));
        *hooks[i].orig = method_getImplementation(m);
        atomic_thread_fence(memory_order_seq_cst);  // the original before the hook that calls it
        method_setImplementation(m, hooks[i].fn);
    }
    sp_aside_device = dev;
    sp_aside_say([NSString stringWithFormat:@"the limit is %llu MB here and %llu MB in the background",
                  now >> 20, (unsigned long long)sp_aside_lowest >> 20]);
}

// ---- what goes aside

// One allocation: a heap with all that lives in it, or a texture or buffer of its own.
@interface SPAside : NSObject {
@public
    id<MTLResource> owner;  // what's marked volatile: an MTLHeap (its setPurgeableState: is the same) or the resource
    NSArray<id<MTLResource>> *parts;
    uint64_t bytes, start;  // its size in memory, and where its copy starts in the file
    BOOL refill, taken;     // it was taken, and its contents aren't back yet; it was taken
}
@end
@implementation SPAside
@end

static NSMutableArray<SPAside *> *sp_aside_items;  // nil when nothing is aside; main thread only, as all below
static int sp_aside_file = -1;
static uint64_t sp_aside_generation;  // each leave and return: a timer from an earlier one does nothing
static uint64_t sp_aside_wait_start;
static BOOL sp_aside_complained;  // this leave or return has logged a failure: its retries' aren't
static BOOL sp_aside_useless;  // marking memory volatile didn't lower the footprint here

static void sp_aside_complain(NSString *s) {
    if (!sp_aside_complained) sp_aside_say(s);
    sp_aside_complained = YES;
}

static BOOL sp_aside_can_copy(id<MTLResource> r) {
    if ([r conformsToProtocol:@protocol(MTLBuffer)]) return ((id<MTLBuffer>)r).length % 4 == 0;
    if (![r conformsToProtocol:@protocol(MTLTexture)]) return NO;
    id<MTLTexture> t = (id<MTLTexture>)r;
    uint32_t side, bytes;
    switch (t.textureType) {
    case MTLTextureType2D: case MTLTextureType2DArray: case MTLTextureTypeCube: case MTLTextureTypeCubeArray:
    case MTLTextureType3D: break;
    default: return NO;  // multisampled, or one the client doesn't make
    }
    if (t.isSparse) return NO;  // its memory is a heap's
    if (@available(iOS 26, macOS 26, visionOS 26, *))
        if (t.sparseTextureTier != MTLTextureSparseTierNone) return NO;
    if (t.compressionType != MTLTextureCompressionTypeLossless) return NO;  // lossy ones change when copied back
    if (!sp_aside_block(t.pixelFormat, &side, &bytes)) return NO;
    // A depth texture is copied in one piece, a colour one by rows.
    return t.pixelFormat < MTLPixelFormatDepth16Unorm || (uint64_t)t.width * t.height * bytes <= SP_ASIDE_STAGING;
}

// Whether parts are all that lives in the heap. Taken with something unknown in it, the heap would come back
// without that, and nothing would say so. An automatic heap's usedSize is exactly the sum of what lives in it:
// more is something unknown, or something dropped that isn't gone yet, and less something made aliasable, whose
// memory may be another's by now. In a placement heap usedSize is always 0, so there only the listing says:
// every maker is hooked (sp_aside_all_makers), and one resource not listed keeps every heap here.
static BOOL sp_aside_heap_known(id<MTLHeap> heap, NSArray<id<MTLResource>> *parts) {
    if (sp_aside_unlisted) return NO;
    BOOL placement = heap.type == MTLHeapTypePlacement;
    uint64_t sum = 0, used = heap.usedSize;
    for (id<MTLResource> r in parts) {
        if (!placement && r.isAliasable) return NO;  // in a placement heap every one says so
        sum += r.allocatedSize;
    }
    return used == sum || (placement && !used);
}

// All of a heap's live resources, if they can be put back: each copyable, and none sharing memory with another,
// as then only one of them holds contents and nothing says which. (In an automatic heap Metal gives every offset
// as 0, so one with more than one resource stays.)
static BOOL sp_aside_heap_ready(NSArray<id<MTLResource>> *parts) {
    NSArray<id<MTLResource>> *sorted = [parts sortedArrayUsingComparator:^NSComparisonResult(id<MTLResource> a, id<MTLResource> b) {
        return a.heapOffset < b.heapOffset ? NSOrderedAscending : a.heapOffset > b.heapOffset ? NSOrderedDescending : NSOrderedSame;
    }];
    uint64_t end = 0;
    for (id<MTLResource> r in sorted) {
        if (!sp_aside_can_copy(r) || r.heapOffset < end) return NO;
        end = r.heapOffset + r.allocatedSize;
    }
    return YES;
}

// Everything that could go aside, largest first, and in *unknown the heaps that hold more than is known.
static NSArray<SPAside *> *sp_aside_candidates(NSUInteger *unknown) {
    NSMutableArray<SPAside *> *all = [NSMutableArray new];
    NSMapTable<id, NSMutableArray *> *heaps = [NSMapTable mapTableWithKeyOptions:NSMapTableObjectPointerPersonality
                                                                   valueOptions:NSMapTableStrongMemory];
    NSArray *live = sp_aside_live();
    for (id r in live)
        if ([r conformsToProtocol:@protocol(MTLHeap)]) [heaps setObject:[NSMutableArray new] forKey:r];
    for (id<MTLResource> r in live) {
        if ([r conformsToProtocol:@protocol(MTLHeap)]) continue;
        id<MTLHeap> heap = r.heap;
        if (heap) {
            [[heaps objectForKey:heap] addObject:r];
        } else if (sp_aside_can_copy(r)) {
            SPAside *a = [SPAside new];
            a->owner = r;
            a->parts = @[ r ];
            a->bytes = r.allocatedSize;
            [all addObject:a];
        }
    }
    for (id<MTLHeap> heap in heaps) {
        NSArray *parts = [heaps objectForKey:heap];
        if (!sp_aside_heap_known(heap, parts)) {
            ++*unknown;
            continue;
        }
        if (!parts.count || !sp_aside_heap_ready(parts)) continue;
        SPAside *a = [SPAside new];
        a->owner = (id<MTLResource>)heap;
        a->parts = parts;
        a->bytes = heap.currentAllocatedSize;
        [all addObject:a];
    }
    [all sortUsingComparator:^NSComparisonResult(SPAside *a, SPAside *b) {
        return a->bytes > b->bytes ? NSOrderedAscending : a->bytes < b->bytes ? NSOrderedDescending : NSOrderedSame;
    }];
    return all;
}

// ---- copying, to the file and back, through one staging buffer

@interface SPAsideCopy : NSObject {
@public
    BOOL saving, stuck;  // stuck: the GPU may still be reading the staging buffer
    BOOL late;           // given up for the time it took, with all before it in the file
    uint64_t began;
    id<MTLCommandQueue> queue;
    id<MTLBuffer> staging;
    id<MTLCommandBuffer> cb;
    id<MTLBlitCommandEncoder> blit;
    uint64_t at, used;  // the file offset the staging buffer starts at, and its bytes in use
}
@end
@implementation SPAsideCopy
- (void)dealloc {
    [blit endEncoding];  // given up halfway: Metal aborts on an encoder that goes while it's open
}
@end

static SPAsideCopy *sp_aside_copy(BOOL saving, uint64_t at) {
    SPAsideCopy *c = [SPAsideCopy new];
    c->saving = saving;
    c->at = at;
    c->began = sp_gpu_now_ns();
    c->queue = [sp_aside_device newCommandQueue];
    c->staging = [sp_aside_device newBufferWithLength:SP_ASIDE_STAGING options:MTLResourceStorageModeShared];
    return c->queue && c->staging ? c : nil;
}

static BOOL sp_aside_io(BOOL writing, uint8_t *p, uint64_t n, uint64_t at) {
    while (n) {
        ssize_t did = writing ? pwrite(sp_aside_file, p, n, (off_t)at) : pread(sp_aside_file, p, n, (off_t)at);
        if (did < 0 && errno == EINTR) continue;
        if (did <= 0) return NO;
        p += did;
        n -= (uint64_t)did;
        at += (uint64_t)did;
    }
    return YES;
}

// Runs the copies encoded so far and, when saving, writes them out.
static BOOL sp_aside_flush(SPAsideCopy *c) {
    if (!c->cb) return YES;
    [c->blit endEncoding];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [c->cb addCompletedHandler:^(id<MTLCommandBuffer> cb) { dispatch_semaphore_signal(done); }];
    // Past the gate, which is closed: the original commit.
    ((sp_gpu_void_fn)atomic_load_explicit(&sp_gpu_commit_orig_imp, memory_order_acquire))(c->cb, @selector(commit));
    c->stuck = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * (int64_t)NSEC_PER_SEC)) != 0;
    BOOL ok = !c->stuck && c->cb.status == MTLCommandBufferStatusCompleted;
    if (!ok) sp_aside_complain([NSString stringWithFormat:@"a copy failed: %@", c->cb.error ?: @"the GPU took too long"]);
    if (ok && c->saving) {
        ok = sp_aside_io(YES, c->staging.contents, c->used, c->at);
        if (!ok) sp_aside_complain([NSString stringWithFormat:@"a copy couldn't be written (errno %d)", errno]);
    }
    c->at += c->used;
    c->used = 0;
    c->cb = nil;
    c->blit = nil;
    return ok;
}

// Space for n bytes in the staging buffer (when bringing back, already read from the file), or NO.
static BOOL sp_aside_piece(SPAsideCopy *c, uint64_t n, uint64_t *offset) {
    uint64_t padded = (n + 15) & ~15ULL;  // the largest block is 16 bytes, and offsets are multiples of it
    if (c->used + padded > SP_ASIDE_STAGING) {
        if (!sp_aside_flush(c)) return NO;
        c->late = c->saving && sp_gpu_now_ns() - c->began > sp_aside_give_up_ms * 1000000ULL;
        if (c->late) {
            sp_aside_complain(@"a copy took too long");
            return NO;
        }
    }
    if (!c->saving && !sp_aside_io(NO, (uint8_t *)c->staging.contents + c->used, n, c->at + c->used)) {
        sp_aside_complain([NSString stringWithFormat:@"a copy couldn't be read back (errno %d)", errno]);
        return NO;
    }
    if (!c->cb) {
        c->cb = [c->queue commandBuffer];
        c->blit = [c->cb blitCommandEncoder];
        if (!c->blit) return NO;
    }
    *offset = c->used;
    c->used += padded;
    return YES;
}

static BOOL sp_aside_copy_buffer(SPAsideCopy *c, id<MTLBuffer> b) {
    for (uint64_t at = 0, n; at < b.length; at += n) {
        uint64_t offset;
        n = MIN(b.length - at, (uint64_t)SP_ASIDE_STAGING);
        if (!sp_aside_piece(c, n, &offset)) return NO;
        if (c->saving) [c->blit copyFromBuffer:b sourceOffset:at toBuffer:c->staging destinationOffset:offset size:n];
        else [c->blit copyFromBuffer:c->staging sourceOffset:offset toBuffer:b destinationOffset:at size:n];
    }
    return YES;
}

static BOOL sp_aside_copy_texture(SPAsideCopy *c, id<MTLTexture> t) {
    uint32_t side = 1, bytes = 0;
    if (!sp_aside_block(t.pixelFormat, &side, &bytes)) return NO;
    MTLTextureType type = t.textureType;
    NSUInteger slices = t.arrayLength * (type == MTLTextureTypeCube || type == MTLTextureTypeCubeArray ? 6 : 1);
    for (NSUInteger slice = 0; slice < slices; slice++)
        for (NSUInteger level = 0; level < t.mipmapLevelCount; level++) {
            NSUInteger w = MAX(t.width >> level, 1u), h = MAX(t.height >> level, 1u), d = MAX(t.depth >> level, 1u);
            NSUInteger row = (w + side - 1) / side * bytes, rows = (h + side - 1) / side;
            NSUInteger most = MAX(SP_ASIDE_STAGING / row, 1u);
            for (NSUInteger z = 0; z < d; z++)
                for (NSUInteger y = 0, n; y < rows; y += n) {
                    uint64_t offset;
                    n = MIN(rows - y, most);
                    if (!sp_aside_piece(c, n * row, &offset)) return NO;
                    MTLOrigin origin = MTLOriginMake(0, y * side, z);
                    MTLSize size = MTLSizeMake(w, MIN(h - y * side, n * side), 1);
                    if (c->saving)
                        [c->blit copyFromTexture:t sourceSlice:slice sourceLevel:level sourceOrigin:origin sourceSize:size
                                        toBuffer:c->staging destinationOffset:offset destinationBytesPerRow:row
                          destinationBytesPerImage:row * n];
                    else
                        [c->blit copyFromBuffer:c->staging sourceOffset:offset sourceBytesPerRow:row
                            sourceBytesPerImage:row * n sourceSize:size toTexture:t destinationSlice:slice
                               destinationLevel:level destinationOrigin:origin];
                }
        }
    return YES;
}

static BOOL sp_aside_copy_item(SPAsideCopy *c, SPAside *a) {
    for (id<MTLResource> r in a->parts) {
        BOOL ok = [r conformsToProtocol:@protocol(MTLBuffer)] ? sp_aside_copy_buffer(c, (id<MTLBuffer>)r)
                                                             : sp_aside_copy_texture(c, (id<MTLTexture>)r);
        if (!ok) return NO;
    }
    return YES;
}

// A file nothing else can open, gone with the process: its name is removed at once.
static BOOL sp_aside_open_file(uint64_t need) {
    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/spaside.XXXXXX", NSTemporaryDirectory().fileSystemRepresentation);
    sp_aside_file = mkstemp(path);
    if (sp_aside_file < 0) return NO;
    unlink(path);
    struct statfs fs;
    if (fstatfs(sp_aside_file, &fs) == 0 && (uint64_t)fs.f_bavail * fs.f_bsize >= need + SP_ASIDE_DISK_LEFT) return YES;
    close(sp_aside_file);
    sp_aside_file = -1;
    return NO;
}

static SPAsideCopy *sp_aside_refiller;  // kept from one try to the next: its staging buffer is 32 MB
static unsigned sp_aside_tries;

static void sp_aside_drop(void) {
    sp_aside_refiller = nil;
    sp_aside_tries = 0;
    sp_aside_items = nil;
    if (sp_aside_file >= 0) close(sp_aside_file);
    sp_aside_file = -1;
}

// ---- leaving and coming back

// Metal keeps memory the GPU used in its last second wired, so the footprint falls only after that.
static void sp_aside_check_later(uint64_t graphics_before, uint64_t marked) {
    uint64_t generation = sp_aside_generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (generation != sp_aside_generation || !sp_aside_items) return;
        uint64_t graphics = 0, now = sp_aside_task_footprint(&graphics);
        // No use copying again if it did nothing. A small amount says little: the client frees and makes some too.
        sp_aside_useless = marked >= 128 * SP_ASIDE_MB && graphics + marked / 2 > graphics_before;
        sp_aside_say([NSString stringWithFormat:@"footprint %llu MB with %llu MB set aside%s", now >> 20, marked >> 20,
                      sp_aside_useless ? ": it didn't fall, so nothing is set aside again" : ""]);
    });
}

// After sp_gpu_enter_background, in sceneDidEnterBackground:, while the GPU may still be used.
static void sp_aside_leave_margin(uint64_t margin) {
    sp_aside_generation++;
    sp_aside_wait_start = 0;
    sp_aside_complained = NO;
    if (sp_aside_items) {  // left again before all of it was back, the gate still closed: the copies are still right
        for (SPAside *a in sp_aside_items) [a->owner setPurgeableState:MTLPurgeableStateVolatile];
        return;
    }
    if (!sp_aside_device || sp_aside_useless) return;
    // Against the highest limit seen: the one now may have fallen already, and says nothing then.
    uint64_t footprint = sp_aside_footprint(), need = sp_aside_need_margin(footprint, sp_aside_lowest, sp_aside_highest, margin);
    if (!need) return;
    if (!sp_gpu_is_paused() || !sp_gpu_drained) return sp_aside_say(@"nothing set aside: the GPU is still busy");
    if (sp_aside_available() < 2 * SP_ASIDE_STAGING) return sp_aside_say(@"nothing set aside: no memory left to copy with");
    uint64_t t0 = sp_gpu_now_ns(), graphics = 0;
    sp_aside_task_footprint(&graphics);
    @autoreleasepool {
        NSUInteger unknown = 0;
        NSArray<SPAside *> *all = sp_aside_candidates(&unknown);
        NSString *stay = unknown ? [NSString stringWithFormat:@"; %lu heap%s left alone, holding more than is known",
                                    (unsigned long)unknown, unknown == 1 ? "" : "s"] : @"";
        size_t n = all.count;
        uint64_t *sizes = calloc(n + 1, sizeof *sizes);
        if (!sizes) return;
        for (size_t i = 0; i < n; i++) sizes[i] = all[i]->bytes;
        SPAsideCopy *copy = sp_aside_open_file(need) ? sp_aside_copy(YES, 0) : nil;
        NSMutableArray<SPAside *> *items = [NSMutableArray new];
        uint64_t marked = 0;
        for (size_t i = 0; copy && i < n && marked < need; i++) {
            i = sp_aside_pick(sizes, n, i, need - marked);
            // Enough time for this one too, at the speed so far?
            if (marked && (double)(sp_gpu_now_ns() - t0) * (marked + sizes[i]) / marked > sp_aside_save_ms * 1e6) break;
            all[i]->start = copy->at + copy->used;
            if (!sp_aside_copy_item(copy, all[i])) {
                if (!copy->late) copy = nil;
                break;
            }
            [items addObject:all[i]];
            marked += sizes[i];
        }
        free(sizes);
        if (copy && !sp_aside_flush(copy)) copy = nil;
        if (!copy || !items.count) {
            sp_aside_drop();
            return sp_aside_say([NSString stringWithFormat:@"nothing set aside of %llu MB wanted (%zu candidates)%@", need >> 20, n, stay]);
        }
        for (SPAside *a in items) [a->owner setPurgeableState:MTLPurgeableStateVolatile];
        sp_aside_items = items;
        sp_aside_say([NSString stringWithFormat:@"set aside %llu MB of %llu MB wanted (%lu of %zu candidates) in %.0f ms; "
                      "footprint %llu MB, the background's limit %llu MB%@", marked >> 20, need >> 20,
                      (unsigned long)items.count, n, (sp_gpu_now_ns() - t0) / 1e6, footprint >> 20, (unsigned long long)sp_aside_lowest >> 20, stay]);
        sp_aside_check_later(graphics, marked);
    }
}

__attribute__((unused)) static void sp_aside_leave(void) { sp_aside_leave_margin(SP_ASIDE_MARGIN); }

// In sceneWillResignActive:. The lower limit can apply before the scene is in the background, and an app over it is
// killed at that moment, so a game that near to it is paused and gets under it here. For all others leaving stays
// as it was, since a scene also stops being active for Control Center or a notification, with the game in view
// and running on. sceneDidBecomeActive: brings everything back, whether the player left or not.
static void sp_aside_leave_early(uint64_t margin) {
    if (!sp_aside_device || sp_aside_useless || sp_aside_items) return;
    if (!sp_aside_too_close(sp_aside_footprint(), sp_aside_lowest, sp_aside_highest)) return;
    sp_gpu_enter_background();
    sp_aside_leave_margin(margin);
}

// Refills what was taken, as far as it gets: the next try goes on from there. A try can fail only because the
// scene isn't in front yet, as iOS refuses GPU work until it is.
static BOOL sp_aside_refill(void) {
    for (SPAside *a in sp_aside_items) {
        if (!a->refill) continue;
        SPAsideCopy *c = sp_aside_refiller ?: (sp_aside_refiller = sp_aside_copy(NO, 0));
        if (!c) {
            sp_aside_complain(@"no buffer to refill with");
            return NO;
        }
        c->at = a->start;
        if (sp_aside_copy_item(c, a) && sp_aside_flush(c)) {
            a->refill = NO;
            continue;
        }
        [c->blit endEncoding];
        c->blit = nil;
        c->cb = nil;
        c->used = 0;
        // Metal may ignore a queue whose work failed, so the next try gets a new one.
        c->queue = [sp_aside_device newCommandQueue];
        if (c->stuck || !c->queue) sp_aside_refiller = nil;
        return NO;
    }
    return YES;
}

// First thing in sp_gpu_enter_foreground. YES when all is back as the client left it and the gate may open; NO
// while there's no room for it yet, and then it calls sp_gpu_enter_foreground again itself. The limit is still
// the background's as the scene comes back (seen for up to 2 s), so memory returns only as it fits: going
// over would get the app killed right there.
static BOOL sp_aside_bring_back(void) {
    sp_aside_generation++;
    if (!sp_aside_items) return YES;
    uint64_t now = sp_gpu_now_ns();
    if (!sp_aside_wait_start) {
        sp_aside_wait_start = now;
        sp_aside_complained = NO;
    }
    BOOL late = now - sp_aside_wait_start > sp_aside_room_wait_ms * 1000000ULL, all_back = YES;
    uint64_t bytes = 0, first = sp_aside_available(), given = 0;
    NSUInteger taken = 0, lost = 0;
    for (SPAside *a in sp_aside_items) {
        bytes += a->bytes;
        if ([a->owner setPurgeableState:MTLPurgeableStateKeepCurrent] == MTLPurgeableStateNonVolatile) continue;
        // By what's left now and by our own sum, should what's left lag behind.
        uint64_t left = MIN(sp_aside_available(), first - MIN(first, given));
        // And the buffer it's refilled through, if it was taken.
        if (!late && left < a->bytes + SP_ASIDE_STAGING + SP_ASIDE_ROOM) {
            all_back = NO;
            continue;
        }
        given += a->bytes;
        if ([a->owner setPurgeableState:MTLPurgeableStateNonVolatile] == MTLPurgeableStateEmpty) a->refill = a->taken = YES;
    }
    for (SPAside *a in sp_aside_items) taken += a->taken;
    BOOL room = all_back;
    if (room && taken) {
        sp_aside_tries++;
        all_back = sp_aside_refill();
    }
    if (!all_back && !late) {
        uint64_t generation = sp_aside_generation;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (room ? 100 : 20) * (int64_t)NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (generation == sp_aside_generation) sp_gpu_enter_foreground();
        });
        return NO;
    }
    for (SPAside *a in sp_aside_items) lost += a->refill;
    NSString *end = lost ? [NSString stringWithFormat:@", and %lu COULDN'T BE REFILLED in %u tries", (unsigned long)lost, sp_aside_tries]
        : sp_aside_tries > 1 ? [NSString stringWithFormat:@", refilled at try %u", sp_aside_tries]
        : sp_aside_tries ? @", refilled" : @"";
    sp_aside_say([NSString stringWithFormat:@"%llu MB back after %.0f ms: %lu of %lu had been taken%@", bytes >> 20,
                  (sp_gpu_now_ns() - sp_aside_wait_start) / 1e6, (unsigned long)taken, (unsigned long)sp_aside_items.count, end]);
    sp_aside_wait_start = 0;
    sp_aside_drop();
    return YES;
}

// The app is about to exit: open the gate without waiting for anything.
static void sp_aside_forget(void) {
    sp_aside_generation++;
    for (SPAside *a in sp_aside_items) [a->owner setPurgeableState:MTLPurgeableStateNonVolatile];
    sp_aside_wait_start = 0;
    sp_aside_drop();
}

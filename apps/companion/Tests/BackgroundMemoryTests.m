// The memory set aside in the background: shims/appkit/spaside.m itself, with the real gate (spgpu.m) and this
// Mac's Metal. Only the footprint and the limits are made up, as a Mac app has none. A purge is made with
// MTLPurgeableStateEmpty, which Metal answers the same way as memory the system took.
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <XCTest/XCTest.h>
#import <os/log.h>
#include <os/lock.h>

static void sp_thermal_flush_for_background(void) {}
static void sp_stats_record_commit(id<MTLCommandBuffer> cb) { (void)cb; }
static void sp_stats_drawable(uint64_t ns) { (void)ns; }

// A disk that fills up after so many bytes.
static uint64_t test_disk = UINT64_MAX;
static ssize_t test_pwrite(int fd, const void *p, size_t n, off_t at) {
    if (test_disk < n) { errno = ENOSPC; return -1; }
    test_disk -= n;
    return pwrite(fd, p, n, at);
}

static BOOL test_unreadable;
static int test_reads = INT_MAX;  // how many succeed before they fail
static ssize_t test_pread(int fd, void *p, size_t n, off_t at) {
    if (test_unreadable || test_reads-- <= 0) { errno = EIO; return -1; }
    return pread(fd, p, n, at);
}

static uint64_t test_available, test_footprint;
static uint64_t sp_aside_available(void) { return test_available; }
static uint64_t sp_aside_footprint(void) { return test_footprint; }
#define SP_ASIDE_TEST_HARNESS 1
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#include "../../../shims/appkit/spgpu.m"
#define pwrite test_pwrite
#define pread test_pread
#include "../../../shims/appkit/spaside.m"
#undef pwrite
#undef pread
#pragma clang diagnostic pop

#define MB SP_ASIDE_MB
#define LOWER (6143 * MB)
#define HIGHER (8191 * MB)

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static BOOL inert_without_a_lower_limit;

@interface BackgroundMemoryTests : XCTestCase
@end

@implementation BackgroundMemoryTests

static void limits(uint64_t footprint, uint64_t limit) {
    test_footprint = footprint;
    test_available = limit - footprint;
}

+ (void)setUp {
    dev = MTLCreateSystemDefaultDevice();
    if (!dev.supportsBCTextureCompression) dev = nil;  // no GPU, as on some CI machines
    id<MTLBuffer> b = [dev newBufferWithLength:1 << 20 options:MTLResourceStorageModePrivate];
    [b setPurgeableState:MTLPurgeableStateEmpty];
    if ([b setPurgeableState:MTLPurgeableStateNonVolatile] != MTLPurgeableStateEmpty) dev = nil;
    if (!dev) return;
    queue = [dev newCommandQueue];

    // The same limit at launch as now: nothing may be hooked.
    Method m = class_getInstanceMethod(object_getClass(dev), @selector(newTextureWithDescriptor:));
    IMP before = method_getImplementation(m);
    limits(7 * MB, HIGHER);
    sp_aside_note_limit();
    sp_aside_attach(dev);
    inert_without_a_lower_limit = !sp_aside_device && method_getImplementation(m) == before;

    limits(7 * MB, LOWER);
    sp_aside_note_limit();
    limits(900 * MB, HIGHER);
    sp_aside_note_limit();
    sp_aside_tried = NO;
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = dev;
    sp_gpu_hook_layer(layer);
}

- (void)setUp {
    if (!dev) XCTSkip(@"no GPU with BC textures and purgeable memory");
    self.continueAfterFailure = NO;
    XCTAssertNotNil(sp_aside_device);
    test_disk = UINT64_MAX;
    test_unreadable = NO;
    test_reads = INT_MAX;
    sp_aside_useless = NO;
    sp_aside_room_wait_ms = 5000;
    sp_aside_save_ms = 60000;  // however busy this Mac is
    limits(6191 * MB, HIGHER);
}

- (void)tearDown {
    if (!dev) return;
    limits(1000 * MB, HIGHER);
    [self comeBack];
}

// ---- what the tests put in the GPU's memory, and read back

static NSData *noise(NSUInteger n) {
    static uint32_t seed = 1;
    NSMutableData *d = [NSMutableData dataWithLength:(n + 3) & ~3u];
    uint32_t *p = d.mutableBytes;
    for (NSUInteger i = 0; i < d.length / 4; i++) p[i] = seed = seed * 1664525 + 1013904223;
    return d;
}

// Copies all of r to or from bytes, by blits of the test's own, a mip at a time.
static void transfer(id<MTLResource> r, NSMutableData *bytes, BOOL fill, BOOL past_gate) {
    @autoreleasepool {
        __block NSUInteger at = 0;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
        NSMutableArray *reads = [NSMutableArray new];
        id<MTLBuffer> (^staging)(NSUInteger) = ^(NSUInteger n) {
            id<MTLBuffer> s = [dev newBufferWithLength:n options:MTLResourceStorageModeShared];
            if (fill) {
                NSData *d = noise(n);
                memcpy(s.contents, d.bytes, n);
                [bytes appendBytes:d.bytes length:n];
            } else {
                [reads addObject:s];
            }
            at += n;
            return s;
        };
        if ([r conformsToProtocol:@protocol(MTLBuffer)]) {
            id<MTLBuffer> b = (id<MTLBuffer>)r, s = staging(b.length);
            if (fill) [e copyFromBuffer:s sourceOffset:0 toBuffer:b destinationOffset:0 size:b.length];
            else [e copyFromBuffer:b sourceOffset:0 toBuffer:s destinationOffset:0 size:b.length];
        } else {
            id<MTLTexture> t = (id<MTLTexture>)r;
            uint32_t side, block;
            sp_aside_block(t.pixelFormat, &side, &block);
            BOOL cube = t.textureType == MTLTextureTypeCube || t.textureType == MTLTextureTypeCubeArray;
            for (NSUInteger slice = 0; slice < t.arrayLength * (cube ? 6 : 1); slice++)
                for (NSUInteger l = 0; l < t.mipmapLevelCount; l++) {
                    MTLSize size = MTLSizeMake(MAX(t.width >> l, 1u), MAX(t.height >> l, 1u), MAX(t.depth >> l, 1u));
                    NSUInteger row = (size.width + side - 1) / side * block, image = row * ((size.height + side - 1) / side);
                    id<MTLBuffer> s = staging(image * size.depth);
                    if (fill) [e copyFromBuffer:s sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:image sourceSize:size
                                      toTexture:t destinationSlice:slice destinationLevel:l destinationOrigin:MTLOriginMake(0, 0, 0)];
                    else [e copyFromTexture:t sourceSlice:slice sourceLevel:l sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:size
                                   toBuffer:s destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:image];
                }
        }
        [e endEncoding];
        if (past_gate) ((sp_gpu_void_fn)sp_gpu_commit_orig_imp)(cb, @selector(commit));
        else [cb commit];
        [cb waitUntilCompleted];
        if (cb.error) NSLog(@"%@", cb.error);
        for (id<MTLBuffer> s in reads) [bytes appendBytes:s.contents length:s.length];
    }
}
static NSData *fill(id<MTLResource> r) { NSMutableData *d = [NSMutableData new]; transfer(r, d, YES, NO); return d; }
static NSData *contents(id<MTLResource> r) { NSMutableData *d = [NSMutableData new]; transfer(r, d, NO, NO); return d; }

static MTLTextureDescriptor *descriptor(MTLPixelFormat format, NSUInteger w, NSUInteger h, BOOL mips) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:mips];
    d.storageMode = MTLStorageModePrivate;
    d.usage = MTLTextureUsageShaderRead;
    return d;
}

static id<MTLHeap> heap(NSUInteger size) {
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypePlacement;
    hd.storageMode = MTLStorageModePrivate;
    hd.size = size;
    return [dev newHeapWithDescriptor:hd];
}

// A bit of everything the client may keep in private memory: every kind of texture, buffers, and a full heap.
static NSArray<id<MTLResource>> *everything(void) {
    NSMutableArray *all = [NSMutableArray new];
    MTLPixelFormat formats[] = {MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm_sRGB, MTLPixelFormatR8Unorm, MTLPixelFormatRG16Float,
        MTLPixelFormatRGBA16Float, MTLPixelFormatRGB10A2Unorm, MTLPixelFormatRG11B10Float, MTLPixelFormatB5G6R5Unorm,
        MTLPixelFormatBC1_RGBA, MTLPixelFormatBC2_RGBA, MTLPixelFormatBC3_RGBA_sRGB, MTLPixelFormatBC4_RUnorm, MTLPixelFormatBC5_RGUnorm,
        MTLPixelFormatBC7_RGBAUnorm, MTLPixelFormatR32Uint, MTLPixelFormatRGBA32Uint};
    for (size_t i = 0; i < sizeof formats / sizeof *formats; i++)
        [all addObject:[dev newTextureWithDescriptor:descriptor(formats[i], 2048, 1364, YES)]];
    MTLTextureDescriptor *d = descriptor(MTLPixelFormatRGBA8Unorm, 1902, 1338, NO);  // the Duo's drawable size, compressed by Metal
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    [all addObject:[dev newTextureWithDescriptor:d]];
    d.pixelFormat = MTLPixelFormatDepth32Float;
    [all addObject:[dev newTextureWithDescriptor:d]];
    [all addObject:[dev newTextureWithDescriptor:descriptor(MTLPixelFormatRGBA16Float, 4096, 2048, NO)]];  // more than one staging buffer
    [all addObject:[dev newTextureWithDescriptor:descriptor(MTLPixelFormatBC3_RGBA, 8192, 8192, NO)]];  // and in blocks
    d = descriptor(MTLPixelFormatBC3_RGBA, 512, 512, YES);
    d.textureType = MTLTextureTypeCube;
    [all addObject:[dev newTextureWithDescriptor:d]];
    d.textureType = MTLTextureType2DArray;
    d.arrayLength = 5;
    [all addObject:[dev newTextureWithDescriptor:d]];
    d = descriptor(MTLPixelFormatRGBA8Unorm, 128, 100, YES);
    d.textureType = MTLTextureType3D;
    d.depth = 33;
    [all addObject:[dev newTextureWithDescriptor:d]];
    [all addObject:[dev newBufferWithLength:70 << 20 options:MTLResourceStorageModePrivate]];
    [all addObject:[dev newBufferWithLength:(3 << 20) + 4 options:MTLResourceStorageModePrivate]];

    id<MTLHeap> h = heap(24 << 20);
    NSUInteger at = 0;
    for (int i = 0; i < 6; i++) {
        MTLTextureDescriptor *hd = descriptor(i % 2 ? MTLPixelFormatBC1_RGBA : MTLPixelFormatBC3_RGBA, 1024 >> (i / 2), 1024, YES);
        MTLSizeAndAlign sa = [dev heapTextureSizeAndAlignWithDescriptor:hd];
        at = (at + sa.align - 1) / sa.align * sa.align;
        [all addObject:[h newTextureWithDescriptor:hd offset:at]];
        at += sa.size;
    }
    MTLSizeAndAlign sa = [dev heapBufferSizeAndAlignWithLength:100000 options:MTLResourceStorageModePrivate];
    at = (at + sa.align - 1) / sa.align * sa.align;
    [all addObject:[h newBufferWithLength:100000 options:MTLResourceStorageModePrivate offset:at]];
    for (id r in all) XCTAssertNotNil(r);
    return all;
}

- (NSArray<NSData *> *)filled:(NSArray<id<MTLResource>> *)all {
    NSMutableArray *d = [NSMutableArray new];
    for (id<MTLResource> r in all) {
        NSData *put = fill(r), *got = contents(r);
        // A blit rewrites the noise's NaNs in this format, so what counts is what was there before leaving.
        BOOL packed = [r conformsToProtocol:@protocol(MTLTexture)] && ((id<MTLTexture>)r).pixelFormat == MTLPixelFormatRG11B10Float;
        if (!packed) XCTAssertTrue([put isEqual:got], @"%@", r);
        [d addObject:got];
    }
    return d;
}

- (void)check:(NSArray<id<MTLResource>> *)all are:(NSArray<NSData *> *)expected {
    for (NSUInteger i = 0; i < all.count; i++)
        XCTAssertTrue([contents(all[i]) isEqual:expected[i]], @"%lu changed: %@", (unsigned long)i, all[i]);
}

// ---- the scene's events, as spuikit.m calls them

- (void)leave {
    sp_gpu_enter_background();
    sp_aside_leave();
}
- (void)comeBack {
    sp_gpu_enter_foreground();
    [self pump:^{ return (BOOL)!sp_gpu_is_paused(); }];
    XCTAssertNil(sp_aside_items);
    XCTAssertEqual(sp_aside_file, -1);
}
- (void)pump:(BOOL (^)(void))done {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:8];
    while (!done() && end.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
    XCTAssertTrue(done());
}
// The system takes everything that's volatile, or every nth. Memory the GPU used just now isn't lost by
// MTLPurgeableStateEmpty alone (Metal holds on to it for about a second), so other contents go in first.
static NSUInteger purge(int every) {
    NSUInteger n = 0;
    int i = 0;
    for (SPAside *a in sp_aside_items) {
        if (i++ % every || [a->owner setPurgeableState:MTLPurgeableStateKeepCurrent] == MTLPurgeableStateNonVolatile) continue;
        [a->owner setPurgeableState:MTLPurgeableStateNonVolatile];
        for (id<MTLResource> r in a->parts) transfer(r, [NSMutableData new], YES, YES);
        [a->owner setPurgeableState:MTLPurgeableStateEmpty];
        n++;
    }
    return n;
}

// ---- tests

- (void)testDecisions {
    XCTAssertTrue(inert_without_a_lower_limit);
    XCTAssertEqual(sp_aside_lowest, LOWER);
    // The Duo's own numbers: 6,191 MB as it left, 6,143 allowed from the end of the background task on.
    XCTAssertEqual(sp_aside_need(6191 * MB, LOWER, HIGHER), 304 * MB);
    XCTAssertEqual(sp_aside_need(5887 * MB, LOWER, HIGHER), 0u);
    XCTAssertEqual(sp_aside_need(5888 * MB, LOWER, HIGHER), 1 * MB);
    XCTAssertEqual(sp_aside_need(8100 * MB, LOWER, HIGHER), SP_ASIDE_MOST);
    XCTAssertEqual(sp_aside_need(8100 * MB, HIGHER, HIGHER), 0u);  // an M1 iPad: one limit
    XCTAssertEqual(sp_aside_need(8100 * MB, 0, HIGHER), 0u);
    XCTAssertEqual(sp_aside_need(8100 * MB, LOWER, 0), 0u);
    uint64_t sizes[] = {90, 50, 40, 10};
    XCTAssertEqual(sp_aside_pick(sizes, 4, 0, 200), 0u);
    XCTAssertEqual(sp_aside_pick(sizes, 4, 0, 45), 1u);
    XCTAssertEqual(sp_aside_pick(sizes, 4, 0, 5), 3u);
    // No limit, or one that's used up, isn't read as a limit.
    uint64_t was = test_available;
    test_available = 0;
    sp_aside_note_limit();
    test_available = was;
    XCTAssertEqual(sp_aside_lowest, LOWER);
}

- (void)testWithRoomNothingIsTouched {
    id<MTLBuffer> b = [dev newBufferWithLength:64 << 20 options:MTLResourceStorageModePrivate];
    limits(5800 * MB, HIGHER);
    [self leave];
    XCTAssertTrue(sp_gpu_is_paused());
    XCTAssertNil(sp_aside_items);
    XCTAssertEqual(sp_aside_file, -1);
    XCTAssertEqual([b setPurgeableState:MTLPurgeableStateKeepCurrent], MTLPurgeableStateNonVolatile);
    [self comeBack];
}

- (void)testAllComesBackAsItWasAfterAPurge {
    NSArray *all = everything();
    NSArray *before = [self filled:all];
    limits(7000 * MB, HIGHER);  // more than there is: all of it goes
    [self leave];
    XCTAssertEqual(sp_aside_items.count, all.count - 6);  // the heap's 7 are one
    XCTAssertEqual(purge(1), all.count - 6);  // all are volatile, or on a busy Mac taken for real
    [self comeBack];
    [self check:all are:before];
}

- (void)testAllComesBackAsItWasWithoutAPurge {
    NSArray *all = everything();
    NSArray *before = [self filled:all];
    limits(7000 * MB, HIGHER);
    [self leave];
    XCTAssertGreaterThan(sp_aside_items.count, 0u);
    [self comeBack];
    [self check:all are:before];
}

- (void)testOnlyAsMuchAsNeeded {
    NSMutableArray *all = [NSMutableArray new];
    for (int i = 0; i < 24; i++) [all addObject:[dev newBufferWithLength:32 << 20 options:MTLResourceStorageModePrivate]];
    for (int i = 0; i < 4; i++) [all addObject:[dev newBufferWithLength:2 << 20 options:MTLResourceStorageModePrivate]];
    [self leave];  // 304 MB wanted
    uint64_t marked = 0;
    for (SPAside *a in sp_aside_items) marked += a->bytes;
    XCTAssertGreaterThanOrEqual(marked, 304 * MB);
    XCTAssertLessThan(marked, 336 * MB);
    XCTAssertEqual(sp_aside_items.count, 10u);
}

- (void)testStopsWhenTimeIsUp {
    NSMutableArray *all = [NSMutableArray new];
    for (int i = 0; i < 6; i++) [all addObject:[dev newBufferWithLength:32 << 20 options:MTLResourceStorageModePrivate]];
    NSArray *before = [self filled:all];
    sp_aside_save_ms = 0;
    [self leave];
    XCTAssertEqual(sp_aside_items.count, 1u);  // what was copied by then still helps
    XCTAssertEqual(purge(1), 1u);
    [self comeBack];
    [self check:all are:before];
}

- (void)testWhatCantBeCopiedStays {
    id<MTLHeap> shared = heap(8 << 20), ms = heap(32 << 20);
    MTLTextureDescriptor *d = descriptor(MTLPixelFormatRGBA8Unorm, 1024, 1024, NO);
    NSMutableArray *keep = [NSMutableArray new];
    [keep addObject:[shared newTextureWithDescriptor:d offset:0]];
    [keep addObject:[shared newTextureWithDescriptor:d offset:0]];  // two in the same memory
    d.textureType = MTLTextureType2DMultisample;
    d.sampleCount = 4;
    d.usage = MTLTextureUsageRenderTarget;
    [keep addObject:[ms newTextureWithDescriptor:d offset:0]];
    [keep addObject:[dev newTextureWithDescriptor:d]];
    id<MTLBuffer> cpu = [dev newBufferWithLength:8 << 20 options:MTLResourceStorageModeShared];
    limits(7000 * MB, HIGHER);
    [self leave];
    for (SPAside *a in sp_aside_items) {
        XCTAssertNotEqual((id)a->owner, (id)shared);
        XCTAssertNotEqual((id)a->owner, (id)ms);
        XCTAssertNotEqual((id)a->owner, (id)keep[3]);
        XCTAssertNotEqual((id)a->owner, (id)cpu);
    }
    XCTAssertEqual([shared setPurgeableState:MTLPurgeableStateKeepCurrent], MTLPurgeableStateNonVolatile);
}

- (void)testABusyGPUOrAFullDiskChangesNothing {
    NSArray *all = @[ [dev newBufferWithLength:400 << 20 options:MTLResourceStorageModePrivate] ];
    NSArray *before = [self filled:all];
    sp_gpu_enter_background();
    sp_gpu_drained = NO;
    sp_aside_leave();
    XCTAssertNil(sp_aside_items);
    [self comeBack];
    test_disk = 100 << 20;
    [self leave];
    XCTAssertNil(sp_aside_items);
    XCTAssertEqual(sp_aside_file, -1);
    XCTAssertEqual([all[0] setPurgeableState:MTLPurgeableStateKeepCurrent], MTLPurgeableStateNonVolatile);
    [self comeBack];
    [self check:all are:before];
}

// The scene is back but the limit is still the background's: nothing may go over it, the gate stays closed, and
// leaving again meanwhile loses nothing, not even what was taken before that second leave.
- (void)testWaitsForRoomAndSurvivesASecondLeave {
    NSMutableArray *all = [NSMutableArray new];
    for (int i = 0; i < 12; i++) [all addObject:[dev newBufferWithLength:32 << 20 options:MTLResourceStorageModePrivate]];
    NSArray *before = [self filled:all];
    [self leave];
    NSUInteger n = sp_aside_items.count;
    XCTAssertGreaterThan(n, 3u);
    XCTAssertEqual(purge(1), n);
    test_footprint = 6143 * MB - 97 * MB;
    test_available = 97 * MB;  // room for one, and the 64 MB kept free
    sp_gpu_enter_foreground();
    XCTAssertTrue(sp_gpu_is_paused());
    NSUInteger back = 0;
    for (SPAside *a in sp_aside_items) back += [a->owner setPurgeableState:MTLPurgeableStateKeepCurrent] == MTLPurgeableStateNonVolatile;
    XCTAssertEqual(back, 1u);
    [self leave];  // some were taken, and are back without their contents
    for (SPAside *a in sp_aside_items)  // volatile, or still empty
        XCTAssertNotEqual([a->owner setPurgeableState:MTLPurgeableStateKeepCurrent], MTLPurgeableStateNonVolatile);
    test_available = 80 * MB;
    sp_gpu_enter_foreground();
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
    XCTAssertTrue(sp_gpu_is_paused());
    for (SPAside *a in sp_aside_items)
        XCTAssertNotEqual([a->owner setPurgeableState:MTLPurgeableStateKeepCurrent], MTLPurgeableStateNonVolatile);
    test_available = 2000 * MB;
    [self pump:^{ return (BOOL)!sp_gpu_is_paused(); }];  // by itself, without another event
    XCTAssertNil(sp_aside_items);
    [self check:all are:before];
}

- (void)testOpensInTheEndEvenWithoutRoom {
    NSArray *all = @[ [dev newBufferWithLength:320 << 20 options:MTLResourceStorageModePrivate] ];
    NSArray *before = [self filled:all];
    [self leave];
    XCTAssertEqual(purge(1), 1u);
    test_available = 10 * MB;
    sp_aside_room_wait_ms = 300;
    NSDate *start = [NSDate date];
    [self comeBack];
    XCTAssertGreaterThan(-start.timeIntervalSinceNow, 0.28);
    [self check:all are:before];
}

// A copy that can't be read is tried again for a while, and never leaves the game stuck behind the gate.
- (void)testAFailedRefillIsTriedAgainAndThenGivenUp {
    NSArray *all = @[ [dev newBufferWithLength:320 << 20 options:MTLResourceStorageModePrivate] ];
    NSArray *before = [self filled:all];
    [self leave];
    XCTAssertEqual(purge(1), 1u);
    test_unreadable = YES;
    sp_gpu_enter_foreground();
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    XCTAssertTrue(sp_gpu_is_paused());
    test_unreadable = NO;
    [self comeBack];
    [self check:all are:before];

    // Halfway through a chunk, with copies already encoded.
    NSArray *mips = @[ [dev newTextureWithDescriptor:descriptor(MTLPixelFormatRGBA8Unorm, 2048, 2048, YES)] ];
    NSArray *mipsBefore = [self filled:mips];
    limits(7000 * MB, HIGHER);
    [self leave];
    purge(1);
    test_reads = 14;
    sp_gpu_enter_foreground();
    XCTAssertTrue(sp_gpu_is_paused());
    test_reads = INT_MAX;
    [self comeBack];
    [self check:mips are:mipsBefore];
    [self check:all are:before];

    // The scene is back with nothing at all left.
    limits(6191 * MB, HIGHER);
    [self leave];
    XCTAssertEqual(purge(1), 1u);
    test_available = 0;
    sp_gpu_enter_foreground();
    XCTAssertTrue(sp_gpu_is_paused());
    test_available = 2000 * MB;
    [self comeBack];
    [self check:all are:before];

    [self leave];
    XCTAssertEqual(purge(1), 1u);
    test_unreadable = YES;
    sp_aside_room_wait_ms = 300;
    [self comeBack];
}

// Another thread waits at the gate with work that uses the memory: it runs only once the contents are back.
- (void)testWorkWaitingAtTheGateSeesTheContents {
    id<MTLBuffer> b = [dev newBufferWithLength:320 << 20 options:MTLResourceStorageModePrivate];
    NSData *before = fill(b);
    [self leave];
    XCTAssertEqual(purge(1), 1u);
    XCTestExpectation *ran = [self expectationWithDescription:@"the client's copy ran"];
    __block NSData *seen;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        seen = contents(b);
        [ran fulfill];
    });
    [NSThread sleepForTimeInterval:0.1];
    XCTAssertNil(seen);
    [self comeBack];
    [self waitForExpectations:@[ ran ] timeout:10];
    XCTAssertTrue([seen isEqual:before]);
}

- (void)testAHundredTimesWhileAThreadMakesAndDropsTextures {
    NSMutableArray *all = [NSMutableArray new];
    for (int i = 0; i < 20; i++) [all addObject:[dev newTextureWithDescriptor:descriptor(MTLPixelFormatBC3_RGBA, 1024, 1024, YES)]];
    id<MTLHeap> h = heap(8 << 20);
    [all addObject:[h newTextureWithDescriptor:descriptor(MTLPixelFormatBC3_RGBA, 1024, 1024, YES) offset:0]];
    NSArray *before = [self filled:all];
    __block atomic_int stop = 0;
    dispatch_group_t g = dispatch_group_create();
    for (int t = 0; t < 3; t++)
        dispatch_group_async(g, dispatch_get_global_queue(0, 0), ^{
            while (!stop) @autoreleasepool {
                (void)[dev newTextureWithDescriptor:descriptor(MTLPixelFormatBC1_RGBA, 2048, 1024, NO)];
                (void)[h newBufferWithLength:4096 options:MTLResourceStorageModePrivate offset:4 << 20];
                usleep(300);
            }
        });
    for (int i = 0; i < 100; i++) @autoreleasepool {
        limits((5890 + arc4random_uniform(60)) * MB, HIGHER);
        [self leave];
        if (i % 3) purge(i % 3);
        if (i % 5 == 0) {  // split second: back and gone again
            sp_gpu_enter_foreground();
            [self leave];
        }
        [self comeBack];
    }
    stop = 1;
    dispatch_group_wait(g, DISPATCH_TIME_FOREVER);
    [self check:all are:before];
}

- (void)testListedMemoryIsntKeptAlive {
    __weak id gone;
    @autoreleasepool {
        id<MTLTexture> t = [dev newTextureWithDescriptor:descriptor(MTLPixelFormatRGBA8Unorm, 1024, 1024, NO)];
        gone = t;
        XCTAssertTrue([sp_aside_live() containsObject:t]);
    }
    XCTAssertNil(gone);
    // More than the list has room for, most of them gone: it makes room instead of growing.
    id<MTLHeap> h = heap(1 << 20);
    NSMutableArray *kept = [NSMutableArray new];
    for (int i = 0; i < 20000; i++) @autoreleasepool {
        id b = [h newBufferWithLength:256 options:MTLResourceStorageModePrivate offset:0];
        if (i % 100 == 0) [kept addObject:b];
    }
    NSArray *live = sp_aside_live();
    for (id b in kept) XCTAssertTrue([live indexOfObjectIdenticalTo:b] != NSNotFound);
    XCTAssertLessThanOrEqual(sp_aside_room, 8192u);
}
@end

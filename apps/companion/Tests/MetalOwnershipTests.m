// Who owns what the Metal shim's hooks return (shims/generated/libspMetal.m, which includes shims/metal/spbc.m).
// They're C functions in place of Metal's new... methods, whose caller owns the result; ARC autoreleases what a C
// function returns unless it's told otherwise, and that extra reference lasts until a pool drains, which on a
// thread without one is never. So each object must be gone the moment its caller lets go of it, and not sooner.
// Stand-ins for Metal's objects, and the shim's own install, so it needs no GPU, with BC or without.
#import <Metal/Metal.h>
#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#include <pthread.h>
// spbc.m's classes, renamed: another test may include it too, and a bundle has one class of a name.
#define SPBCTexture SPOwnershipBCTexture
#define SPBCPending SPOwnershipBCPending
#define SPBCCopies SPOwnershipBCCopies
// And spgpudump.m's, for GpuDumpTests.
#define SPDTex SPOwnershipDTex
#define SPDLife SPOwnershipDLife
#define SPDEnc SPOwnershipDEnc
#define SPDBuf SPOwnershipDBuf
#define SPDChain SPOwnershipDChain
#define SPDBound SPOwnershipDBound
#define SPDPso SPOwnershipDPso
#define SPDStep SPOwnershipDStep
#define SPDSplit SPOwnershipDSplit
#define SPIPso SPOwnershipIPso
#define SPIRead SPOwnershipIRead
#define SPIDraw SPOwnershipIDraw
#define SPIPass SPOwnershipIPass
// And the depth draw's and the color draw's, which DepthDrawTests and ColorDrawTests compile.
#define SPDDHeld SPOwnershipDDHeld
#define SPCDHeld SPOwnershipCDHeld
#define SPCDPass SPOwnershipCDPass
#define SPCDCopy SPOwnershipCDCopy
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcomma"            // a, b, c on one line, as spbc.m writes them
#pragma clang diagnostic ignored "-Wunused-function"  // what only the client's calls use
#include "../../../shims/generated/libspMetal.m"
#pragma clang diagnostic pop

static _Atomic int freed;  // stand-ins deallocated

@interface SPOwnedFake : NSObject
@property MTLPixelFormat pixelFormat;
@property id parentTexture;
@property (readonly) NSUInteger allocatedSize;
@end
@implementation SPOwnedFake
- (void)dealloc { freed++; }
- (NSUInteger)allocatedSize { return 4096; }
@end

static id fake(MTLPixelFormat f, id parent) {
    SPOwnedFake *t = [SPOwnedFake new];
    t.pixelFormat = f;
    t.parentTexture = parent;
    return t;
}

@interface SPFakeTexture : SPOwnedFake
@end
@implementation SPFakeTexture
- (id)newTextureViewWithPixelFormat:(MTLPixelFormat)f { return fake(f, self); }
- (id)newTextureViewWithPixelFormat:(MTLPixelFormat)f textureType:(MTLTextureType)t levels:(NSRange)l slices:(NSRange)s {
    return fake(f, self);
}
- (id)newTextureViewWithPixelFormat:(MTLPixelFormat)f textureType:(MTLTextureType)t levels:(NSRange)l slices:(NSRange)s
                            swizzle:(MTLTextureSwizzleChannels)w {
    return fake(f, self);
}
@end

static BOOL refuse;  // Metal out of memory, or a library it won't load

NS_RETURNS_RETAINED static id fakeTexture(MTLTextureDescriptor *d) {
    if (refuse) return nil;
    SPFakeTexture *t = [SPFakeTexture new];
    t.pixelFormat = d.pixelFormat;
    return t;
}

@interface SPFakeHeap : NSObject
@end
@implementation SPFakeHeap
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)d { return fakeTexture(d); }
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)d offset:(NSUInteger)offset { return fakeTexture(d); }
@end

@interface SPFakeDevice : NSObject
@property (readonly) NSString *name;
@property (readonly) BOOL supportsBCTextureCompression;
@end
@implementation SPFakeDevice
- (NSString *)name { return @"a stand-in"; }
- (BOOL)supportsBCTextureCompression { return NO; }
- (BOOL)supportsFamily:(MTLGPUFamily)f { return YES; }  // so what needs a command buffer goes on to ask for one
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)d { return fakeTexture(d); }
- (id)newHeapWithDescriptor:(MTLHeapDescriptor *)d { return [SPFakeHeap new]; }
- (id)newCommandQueue { return nil; }  // no blits here: the shim logs that it found nothing to hook
- (id)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error {
    if (!refuse) return [SPOwnedFake new];
    if (error) *error = [NSError errorWithDomain:MTLLibraryErrorDomain code:1 userInfo:nil];
    return nil;
}
@end

// ---- one call of each hook, on a thread of its own: `result` is what its caller sees

enum { DEVICE, HEAP, HEAP_AT, VIEW, VIEW_RANGE, VIEW_SWIZZLE, LIBRARY, CALLS };
static const char *const names[CALLS] = {"device", "heap", "heap at an offset", "view", "view of levels", "swizzled view", "library"};

typedef struct {
    int call;
    BOOL pool;
    MTLPixelFormat format;
    __unsafe_unretained id device;
    BOOL made, tagged, gotError;
    int heldFreed, goneFreed;  // freed while the caller held it (after the pool drained, with one), and once it let go
} Trial;

NS_RETURNS_RETAINED static id make(Trial *t, id base, NSError **error) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor new];
    d.pixelFormat = t->format;
    id<MTLDevice> dev = t->device;
    NSRange one = NSMakeRange(0, 1);
    uint8_t header[16] = {'M', 'T', 'L', 'B', 1, 0x80, 2, 0, 2};  // a macOS v2.2 container, which the shim retags
    switch (t->call) {
    case DEVICE: return [dev newTextureWithDescriptor:d];
    case HEAP: return [[dev newHeapWithDescriptor:[MTLHeapDescriptor new]] newTextureWithDescriptor:d];
    case HEAP_AT: return [[dev newHeapWithDescriptor:[MTLHeapDescriptor new]] newTextureWithDescriptor:d offset:0];
    case VIEW: return [base newTextureViewWithPixelFormat:t->format];
    case VIEW_RANGE: return [base newTextureViewWithPixelFormat:t->format textureType:MTLTextureType2D levels:one slices:one];
    case VIEW_SWIZZLE: return [base newTextureViewWithPixelFormat:t->format textureType:MTLTextureType2D levels:one slices:one
                                                          swizzle:MTLTextureSwizzleChannelsDefault];
    default: return [dev newLibraryWithData:dispatch_data_create(header, sizeof header, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT)
                                      error:error];
    }
}

static void *trial(void *arg) {
    Trial *t = arg;
    // The views' texture, made outside the count. A plain +new: it's the hooks that are on trial.
    __attribute__((objc_precise_lifetime)) SPFakeTexture *base = [SPFakeTexture new];
    base.pixelFormat = MTLPixelFormatRGBA8Unorm;
    int before = freed;
    __strong id result = nil;
    NSError *error = nil;
    if (t->pool) @autoreleasepool { result = make(t, base, &error); }
    else result = make(t, base, &error);
    t->made = result != nil;
    t->tagged = sp_bc_of(result) != MTLPixelFormatInvalid;
    t->gotError = error != nil;
    t->heldFreed = freed - before;
    result = nil;
    t->goneFreed = freed - before;
    return NULL;
}

@interface MetalOwnershipTests : XCTestCase
@end

@implementation MetalOwnershipTests

static id device;

+ (void)setUp {
    device = [SPFakeDevice new];
    sp_add_device_props(device);  // the shim's own install, as when the client asks for its devices
}

- (Trial)run:(int)call pool:(BOOL)pool format:(MTLPixelFormat)format {
    Trial t = {.call = call, .pool = pool, .format = format, .device = device};
    pthread_t thread;
    XCTAssertEqual(pthread_create(&thread, NULL, trial, &t), 0);
    pthread_join(thread, NULL);
    return t;
}

/// Textures, views, and libraries go with their caller's last reference, BC or not, pool or no pool; and
/// while the caller holds one, draining the pool it was made in doesn't take it.
- (void)testTheCallerOwnsWhatItMade {
    refuse = NO;
    const MTLPixelFormat formats[] = {MTLPixelFormatBC1_RGBA, MTLPixelFormatBC3_RGBA_sRGB, MTLPixelFormatRGBA8Unorm};
    int64_t live = sp_bc_live;
    for (int call = 0; call < CALLS; call++)
        for (int f = 0; f < 3; f++)
            for (int pool = 0; pool < 2; pool++) {
                Trial t = [self run:call pool:pool format:formats[f]];
                NSString *what = [NSString stringWithFormat:@"%s, format %lu, %s pool", names[call],
                                  (unsigned long)formats[f], pool ? "with a" : "no"];
                XCTAssertTrue(t.made, @"%@", what);
                XCTAssertEqual(t.tagged, call != LIBRARY && sp_bc_is_bc(formats[f]), @"%@", what);
                XCTAssertEqual(t.heldFreed, 0, @"%@: freed while held", what);
                XCTAssertEqual(t.goneFreed, 1, @"%@: not freed with its last reference", what);
            }
    XCTAssertEqual(sp_bc_live, live, @"the log's count of live BC textures");
}

/// A texture or library Metal won't make is nil, and the library's error reaches the caller, alive.
- (void)testNothingMade {
    refuse = YES;
    for (int call = 0; call < CALLS; call++) {
        if (call == VIEW || call == VIEW_RANGE || call == VIEW_SWIZZLE) continue;
        for (int pool = 0; pool < 2; pool++) {
            Trial t = [self run:call pool:pool format:MTLPixelFormatBC1_RGBA];
            XCTAssertFalse(t.made, @"%s", names[call]);
            XCTAssertEqual(t.gotError, call == LIBRARY, @"%s", names[call]);
            XCTAssertEqual(t.goneFreed, 0, @"%s", names[call]);
        }
    }
    refuse = NO;
}

/// Every hook is on the stand-ins, so the tests above went through the shim's functions, not past them.
- (void)testLibrariesAreCountedForTheHitchReport {
    refuse = NO;
    uint64_t took = 0, start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    sp_lib_noted = NO;
    [self run:LIBRARY pool:YES format:MTLPixelFormatRGBA8Unorm];
    XCTAssertEqual(sp_metal_libraries_since(start, &took), 0u, @"off, none are noted");
    sp_lib_noted = YES;
    for (int i = 0; i < 3; i++) [self run:LIBRARY pool:YES format:MTLPixelFormatRGBA8Unorm];
    XCTAssertEqual(sp_metal_libraries_since(start, &took), 3u);
    XCTAssertGreaterThan(took, 0u);
    XCTAssertEqual(sp_metal_libraries_since(clock_gettime_nsec_np(CLOCK_UPTIME_RAW), &took), 0u, @"none since");
    for (int i = 0; i < 40; i++) [self run:LIBRARY pool:YES format:MTLPixelFormatRGBA8Unorm];
    XCTAssertEqual(sp_metal_libraries_since(start, &took), 16u, @"the last 16 at most");
    sp_lib_noted = NO;
}

- (void)testTheHooksAreIn {
    const struct { Class cls; const char *sel; IMP fn; } hooks[] = {
        {SPFakeDevice.class, "newTextureWithDescriptor:", (IMP)sp_bc_dev_new},
        {SPFakeDevice.class, "newLibraryWithData:error:", (IMP)sp_newLibraryWithData},
        {SPFakeHeap.class, "newTextureWithDescriptor:", (IMP)sp_bc_heap_new},
        {SPFakeHeap.class, "newTextureWithDescriptor:offset:", (IMP)sp_bc_heap_new_at},
        {SPFakeTexture.class, "newTextureViewWithPixelFormat:", (IMP)sp_bc_view},
        {SPFakeTexture.class, "newTextureViewWithPixelFormat:textureType:levels:slices:", (IMP)sp_bc_view_range},
        {SPFakeTexture.class, "newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:", (IMP)sp_bc_view_swizzle},
    };
    for (size_t i = 0; i < sizeof hooks / sizeof *hooks; i++)
        XCTAssertEqual(class_getMethodImplementation(hooks[i].cls, sel_registerName(hooks[i].sel)), hooks[i].fn, @"%s", hooks[i].sel);
}
@end

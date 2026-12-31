// A pass drawn straight into the copy the next one reads (shims/metal/spcolordraw.m, SP_COLOR_DRAW) on this Mac's GPU:
// the same made-up frames with it on and off must give the same bits, in both textures and all else, whatever the client
// does in between; and each kind of frame has to go the way it should, drawn or as asked for the reason given.
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <XCTest/XCTest.h>
#import <objc/runtime.h>

static NSMutableArray<NSString *> *said_by;
static struct { Method m; IMP *orig; } undo[512];
static int nundo;
static void remember(Method m, IMP *orig) { undo[nundo].m = m, undo[nundo++].orig = orig; }
static void keep(NSString *s) { @synchronized (NSProcessInfo.processInfo) { [said_by addObject:s]; } }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcomma"
#pragma clang diagnostic ignored "-Wunused-function"
// The GPU dump and the depth draw, for all three together. Other tests have these classes too.
#define SPD_TEST
static int spd_heat(void) { return 0; }
static void spd_say(NSString *s) { keep(s); }
#define SPD_HOOKED(method, was) remember(method, (IMP *)(was))
#define SPDChain ColorDrawSPDChain
#define SPDTex ColorDrawSPDTex
#define SPDLife ColorDrawSPDLife
#define SPDBound ColorDrawSPDBound
#define SPDEnc ColorDrawSPDEnc
#define SPDBuf ColorDrawSPDBuf
#define SPDPso ColorDrawSPDPso
#define SPDStep ColorDrawSPDStep
#define SPDSplit ColorDrawSPDSplit
#define SPIPso ColorDrawSPIPso
#define SPIRead ColorDrawSPIRead
#define SPIDraw ColorDrawSPIDraw
#define SPIPass ColorDrawSPIPass
#include "../../../shims/metal/spgpudump.m"
#define SPDD_TEST
static void spdd_say(NSString *s) { keep(s); }
static void spcd_say(NSString *s) { keep(s); }
#define SPDD_HOOKED(method, was) remember(method, was)
#define SPDDHeld ColorDrawSPDDHeld
#include "../../../shims/metal/spdepthdraw.m"
#include "../../../shims/metal/spcolordraw.m"
#pragma clang diagnostic pop

static NSString *const source = @"#include <metal_stdlib>\n using namespace metal;\n"
    "static uint h(uint x) { x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; return x ^ (x >> 16); }\n"
    "static float r(uint x) { return float(h(x) >> 8) / 16777216.0; }\n"
    "struct V { float4 p [[position]]; float4 c [[flat]]; };\n"
    "vertex V full(uint i [[vertex_id]], uint n [[instance_id]]) { V v; v.p = float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, .5, 1); v.c = float4(.2, .4, .6, .5) + n * .1; return v; }\n"
    "vertex V tri(uint i [[vertex_id]], constant uint &seed [[buffer(0)]]) { uint t = i / 3 + seed * 7919; float2 at = float2(r(t * 9), r(t * 9 + 1)) * 2.4 - 1.2;\n"
    "  V v; v.p = float4(at + float2(r(t * 9 + 2 + i % 3), r(t * 9 + 5 + i % 3)) * .9 - .4, r(t * 9 + i % 3 + 3), 1); v.c = float4(r(t), r(t + 1), r(t + 2), .5); return v; }\n"
    // Any bits a half can have: numbers of every size, denormals, infinities, and NaNs.
    "static half4 any(uint2 p, uint seed) { uint a = h(p.x + p.y * 4096 + seed * 65537), b = h(a + 1); return as_type<half4>(ushort4(a, a >> 16, b, b >> 16)); }\n"
    "struct Fill { half4 c [[color(0)]]; float d [[depth(any)]]; uint s [[stencil]]; };\n"
    "fragment half4 noise(V v [[stage_in]], constant uint &seed [[buffer(0)]]) { return any(uint2(v.p.xy), seed); }\n"
    "fragment Fill fill(V v [[stage_in]], constant uint &seed [[buffer(0)]]) { uint2 p = uint2(v.p.xy); uint a = h(p.x / 7 + p.y / 5 * 4096 + seed); Fill f; f.c = any(p, seed); f.d = float(a & 255) / 255; f.s = a >> 8 & 3; return f; }\n"
    // The first pass's: from X, with those bits in every other block.
    "fragment half4 tone(V v [[stage_in]], texture2d<half> x [[texture(0)]], constant uint &seed [[buffer(0)]]) { uint2 p = uint2(v.p.xy); return (p.x / 8 + p.y / 8) & 1 ? any(p, seed + 5) : saturate(x.read(p)) * .5h + half4(v.c); }\n"
    // The next one's: what the copy has here and beside it.
    "static half4 clean(half4 c) { return select(saturate(c), half4(.25h), isnan(c)); }\n"
    "fragment half4 grade(V v [[stage_in]], texture2d<half> d [[texture(0)]], texture2d<half> l [[texture(1)]]) { uint2 p = uint2(v.p.xy); constexpr sampler s; return half4((clean(d.read(p)) + clean(d.read(p ^ 1))).xyz * .4h + clean(l.sample(s, v.p.xy / 300)).xyz * .1h, .5h); }\n"
    "fragment half4 other(V v [[stage_in]], texture2d<half> d [[texture(0)]], texture2d<half> t [[texture(2)]]) { uint2 p = uint2(v.p.xy); return clean(d.read(p)) * .5h + clean(t.read(p ^ 3)) * .25h; }\n"
    "fragment half4 fetch(V v [[stage_in]], half4 c [[color(0)]]) { return clean(c).yzxw * .5h + .1h; }\n"
    "struct Two { half4 a [[color(0)]], b [[color(1)]]; };\n"
    "fragment Two two(V v [[stage_in]]) { Two t; t.a = half4(v.c); t.b = half4(v.c) * 2; return t; }\n"
    "struct Named { texture2d<half> t [[id(0)]]; };\n"
    "fragment half4 named(V v [[stage_in]], constant Named &n [[buffer(0)]]) { return clean(n.t.read(uint2(v.p.xy))); }\n"
    "kernel void sum(texture2d<half> x [[texture(0)]], texture2d<half> y [[texture(1)]], device float4 *o [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { o[p.x] = float4(clean(x.read(p))) + float4(clean(y.read(p))).x; }\n";

typedef NS_ENUM(int, Case) {
    // drawn
    Plain, AllCall, SlicesCall, BlitWithDescriptor, FirstClears, FirstPart, Labels, EveryState, Arrays, Views, NextWithoutDepth, NextDepthOnly, NextFetches, NextBlends, NextPart, Visibility, CopiedElsewhere, TwoDraws,
    // as asked
    FirstLoads, FirstHasDepth, FirstReadsCopy, FirstReadsTarget, FirstFence, FirstIndirect, FirstStatus, FirstAsked, FirstManyCalls,
    ComputeAfterFirst, StatusAfterFirst, HandlerAfterFirst, CommitAfterFirst, PassAfterFirst, DebugAfterFirst,
    PartCopied, SecondCopy, CopiedTwice, CopySwizzled, BufferCopy, EmptyBlit, BlitStatus, CountedBlit, CopyWritable, CopyInHeap, CopyUntracked, CopyTwoMips,
    ComputeAfterBlit, BlitAfterBlit, CommitAfterBlit, StatusAfterBlit, OtherPassNext, NextClears, NextNotStored, NextSmallDepth, NextTwoTargets, NextCounted, NextSmallArea,
    NextReadsTarget, NextReadsView, NextBindsTarget, NextUsesResource, NextFence, NextIndirect, NextStatus, NextStoreAction, NextUnknown,
    Dropped, DroppedAfterBlit, Cases
};
static int expected(Case c) {
    return c <= TwoDraws ? SPCD_DRAWN : c <= FirstHasDepth ? -1 : c == FirstReadsCopy ? SPCD_BLIT : c <= FirstManyCalls ? SPCD_FIRST : c <= DebugAfterFirst ? SPCD_AFTER : c == CountedBlit ? SPCD_AFTER : c <= CopyTwoMips ? SPCD_BLIT :
           c <= NextSmallArea ? SPCD_BETWEEN : c <= NextUnknown ? SPCD_NEXT : -1;
}

enum { Retains, RetainsNot, RetainsNotByDescriptor, Kinds };
static id<MTLCommandBuffer> buffer(id<MTLCommandQueue> q, int kind) {
    if (kind == Retains) return [q commandBuffer];
    if (kind == RetainsNot) return [q commandBufferWithUnretainedReferences];
    MTLCommandBufferDescriptor *d = [MTLCommandBufferDescriptor new];
    d.retainedReferences = NO;
    d.errorOptions = MTLCommandBufferErrorOptionEncoderExecutionStatus;
    return [q commandBufferWithDescriptor:d];
}
#define KEPT __attribute__((objc_precise_lifetime))  // to the end of its scope: the command buffer may not retain it
#define FULL(e) [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]

@interface ColorDrawTests : XCTestCase @end
@implementation ColorDrawTests {
    int kind;
    int W, H;
    id<MTLDevice> dev;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> fill, noise, tone, toneDepth, two, named;
    id<MTLRenderPipelineState> grade[3], other, gradeTri, fetch, blend;  // grade: with depth and stencil, depth only, none
    id<MTLComputePipelineState> sum;
    id<MTLDepthStencilState> set, equal, notEqual, less;
    id<MTLSamplerState> sampler;
    id<MTLCounterSampleBuffer> samples;
}

- (void)setUp {
    W = 200, H = 136;
    dev = MTLCreateSystemDefaultDevice();
    queue = [dev newCommandQueue];
    said_by = [NSMutableArray new];
    __block NSError *e;
    id<MTLLibrary> lib = [dev newLibraryWithSource:source options:nil error:&e];
    XCTAssertNotNil(lib, @"%@", e);
    id<MTLRenderPipelineState> (^make)(NSString *, NSString *, MTLPixelFormat, MTLPixelFormat, int, BOOL) = ^(NSString *v, NSString *f, MTLPixelFormat z, MTLPixelFormat s, int n, BOOL blended) {
        MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
        d.vertexFunction = [lib newFunctionWithName:v];
        d.fragmentFunction = [lib newFunctionWithName:f];
        for (int i = 0; i < n; i++) d.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA16Float;
        d.colorAttachments[0].blendingEnabled = blended;
        d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorBlendColor;
        d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        d.depthAttachmentPixelFormat = z, d.stencilAttachmentPixelFormat = s;
        id<MTLRenderPipelineState> p = [self->dev newRenderPipelineStateWithDescriptor:d error:&e];
        XCTAssertNotNil(p, @"%@: %@", f, e);
        return p;
    };
    MTLPixelFormat zs = MTLPixelFormatDepth32Float_Stencil8, z = MTLPixelFormatDepth32Float;
    fill = make(@"full", @"fill", zs, zs, 1, NO), noise = make(@"full", @"noise", 0, 0, 1, NO), tone = make(@"full", @"tone", 0, 0, 1, NO), toneDepth = make(@"full", @"tone", zs, zs, 1, NO);
    grade[0] = make(@"full", @"grade", zs, zs, 1, NO), grade[1] = make(@"full", @"grade", z, 0, 1, NO), grade[2] = make(@"full", @"grade", 0, 0, 1, NO);
    gradeTri = make(@"tri", @"grade", zs, zs, 1, NO), other = make(@"full", @"other", zs, zs, 1, NO), fetch = make(@"full", @"fetch", zs, zs, 1, NO), blend = make(@"tri", @"grade", zs, zs, 1, YES);
    two = make(@"full", @"two", zs, zs, 2, NO), named = make(@"full", @"named", 0, 0, 1, NO);
    sum = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"sum"] error:&e];
    MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
    d.frontFaceStencil = d.backFaceStencil = [MTLStencilDescriptor new];
    d.frontFaceStencil.stencilCompareFunction = d.backFaceStencil.stencilCompareFunction = MTLCompareFunctionEqual;
    equal = [dev newDepthStencilStateWithDescriptor:d];
    d.frontFaceStencil.stencilCompareFunction = d.backFaceStencil.stencilCompareFunction = MTLCompareFunctionNotEqual;
    d.frontFaceStencil.depthStencilPassOperation = d.backFaceStencil.depthStencilPassOperation = MTLStencilOperationIncrementWrap;
    notEqual = [dev newDepthStencilStateWithDescriptor:d];
    d.frontFaceStencil.stencilCompareFunction = d.backFaceStencil.stencilCompareFunction = MTLCompareFunctionAlways;
    d.frontFaceStencil.depthStencilPassOperation = d.backFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
    d.depthWriteEnabled = YES;
    set = [dev newDepthStencilStateWithDescriptor:d];
    d = [MTLDepthStencilDescriptor new];
    d.depthCompareFunction = MTLCompareFunctionLess, d.depthWriteEnabled = YES;
    less = [dev newDepthStencilStateWithDescriptor:d];
    sampler = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    if ([dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) {
        MTLCounterSampleBufferDescriptor *c = [MTLCounterSampleBufferDescriptor new];
        c.counterSet = dev.counterSets.firstObject;
        for (id<MTLCounterSet> x in dev.counterSets) if ([x.name isEqual:MTLCommonCounterSetTimestamp]) c.counterSet = x;
        c.storageMode = MTLStorageModeShared;
        c.sampleCount = 8;
        samples = [dev newCounterSampleBufferWithDescriptor:c error:&e];
    }
}

- (void)start:(const char *)how {
    XCTSkipUnless([dev supportsFamily:MTLGPUFamilyApple7], @"no Apple GPU here");
    setenv("SP_COLOR_DRAW", how, 1);
    spcd_install(dev);
    for (int i = 0; i < 2000 && !atomic_load(&spcd_ready); i++) usleep(5000);
    XCTAssertEqual(atomic_load(&spcd_ready), 1, @"%@", said_by);
}

- (void)tearDown {
    samples = nil;  // XCTest keeps every test until the end, and the GPU has few of these: GpuDumpTests need some
    unsetenv("SP_COLOR_DRAW"), unsetenv("SP_DEPTH_DRAW"), unsetenv("SP_GPU_DUMP");
    while (nundo) { nundo--; method_setImplementation(undo[nundo].m, *undo[nundo].orig); *undo[nundo].orig = NULL; }
    atomic_store(&spcd_ready, 0), atomic_store(&spcd_on, 0), atomic_store(&spdd_ready, 0), atomic_store(&spdd_on, 0);
    spcd_npipes = spdd_npipes = 0;
    for (int i = 0; i < SPCD_PIPES; i++) spcd_pipes[i].pipe = nil;
    for (int i = 0; i < SPDD_PIPES; i++) spdd_pipes[i].pipe = nil;
    for (int i = 0; i < SPDD_FRAMES; i++) { for (int k = 0; k < spdd_ring[i].n; k++) CFRelease(spdd_ring[i].cb[k]); spdd_ring[i].n = 0; }
    for (int i = 0; i < SPCD_KNOWN; i++) atomic_store(&spcd_known[i].s, NULL);
    for (int i = 0; i < SPCD_WAYS; i++) atomic_store(&spcd_count[i], 0), atomic_store(&spcd_why[i], NULL), spcd_logged[i] = 0;
    spcd_frames = spcd_said = 0, spdd_frames = 0, spdd_said = 0, spdd_ab = NO, spdd_dev = nil, spdd_each_frame = NULL;
    spdd_compared.on = &spdd_on, spdd_compared.counts = spdd_since, spdd_compared.say = spdd_say;
}

- (id<MTLTexture>)texture:(MTLPixelFormat)f usage:(MTLTextureUsage)u from:(id)maker with:(void (^)(MTLTextureDescriptor *))change {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:W height:H mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = u;
    if (change) change(d);
    id<MTLTexture> t = [maker newTextureWithDescriptor:d];
    XCTAssertNotNil(t);
    return t;
}
static MTLRenderPassDescriptor *pass(id<MTLTexture> c, MTLLoadAction l, id<MTLTexture> depth, id<MTLTexture> stencil, MTLLoadAction zl) {
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.colorAttachments[0].texture = c, p.colorAttachments[0].loadAction = l, p.colorAttachments[0].storeAction = MTLStoreActionStore;
    p.colorAttachments[0].clearColor = MTLClearColorMake(.1, .7, .3, .9);
    p.depthAttachment.texture = depth, p.depthAttachment.loadAction = depth ? zl : MTLLoadActionDontCare, p.depthAttachment.storeAction = depth ? MTLStoreActionStore : MTLStoreActionDontCare;
    p.stencilAttachment.texture = stencil, p.stencilAttachment.loadAction = stencil ? zl : MTLLoadActionDontCare, p.stencilAttachment.storeAction = stencil ? MTLStoreActionStore : MTLStoreActionDontCare;
    return p;
}

// One made-up frame, ending in the bits of all it has: the three passes the plain way, which teaches the shim what comes
// (when it's on), and then the case, in the same textures. seed: what's drawn.
- (NSArray<NSData *> *)frame:(Case)c seed:(uint32_t)seed {
    MTLPixelFormat f16 = MTLPixelFormatRGBA16Float, zf = MTLPixelFormatDepth32Float_Stencil8;
    MTLTextureUsage read = MTLTextureUsageShaderRead, target = MTLTextureUsageRenderTarget;
    const int bytes = W * H * 8;
    id maker = dev;
    if (c == CopyInHeap) {
        MTLHeapDescriptor *h = [MTLHeapDescriptor new];
        h.size = 4 << 20, h.storageMode = MTLStorageModePrivate, h.hazardTrackingMode = MTLHazardTrackingModeTracked;
        maker = [dev newHeapWithDescriptor:h];
    }
    KEPT id heap = maker;
    KEPT id<MTLTexture> s = [self texture:f16 usage:7 | (c == Views || c == NextReadsView ? MTLTextureUsagePixelFormatView : 0) from:dev with:nil];
    KEPT id<MTLTexture> d = [self texture:f16 usage:read | target | (c == CopyWritable ? MTLTextureUsageShaderWrite : 0) | (c == Views ? MTLTextureUsagePixelFormatView : 0) from:maker with:^(MTLTextureDescriptor *t) {
        if (c == CopyUntracked) t.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        if (c == CopyTwoMips) t.mipmapLevelCount = 2;
    }];
    KEPT id<MTLTexture> x = [self texture:f16 usage:7 from:dev with:nil], extra = [self texture:f16 usage:5 from:dev with:nil], elsewhere = [self texture:f16 usage:5 from:dev with:nil];
    KEPT id<MTLTexture> z = [self texture:zf usage:0x15 from:dev with:nil], z1 = [self texture:MTLPixelFormatDepth32Float usage:target from:dev with:nil];
    KEPT id<MTLTexture> small = [self texture:zf usage:target from:dev with:^(MTLTextureDescriptor *t) { t.width = 160; }];
    KEPT id<MTLTexture> sv = c == Views || c == NextReadsView ? [s newTextureViewWithPixelFormat:f16] : s, dv = c == Views ? [d newTextureViewWithPixelFormat:f16] : d;
    KEPT id<MTLBuffer> vis = [dev newBufferWithLength:64 options:0], out = [dev newBufferWithLength:bytes * 5 options:0], sums = [dev newBufferWithLength:W * 16 options:0], loose = [dev newBufferWithLength:256 options:0];
    KEPT id<MTLBuffer> index = [dev newBufferWithBytes:(uint16_t[]){0, 1, 2} length:6 options:0], args = [dev newBufferWithBytes:(uint32_t[]){3, 1, 0, 0} length:16 options:0];
    KEPT id<MTLBuffer> seeds = [dev newBufferWithBytes:(uint32_t[]){seed, seed + 1} length:8 options:0];
    KEPT id<MTLFence> fence = [dev newFence];
    KEPT NSMutableArray *views = [NSMutableArray new];
    memset(vis.contents, 0, 64), memset(sums.contents, 0, sums.length), memset(loose.contents, 7, 256);

    @autoreleasepool {
    __block id<MTLCommandBuffer> cb = buffer(queue, kind);
    // Everything starts with bits of its own, so what's stale shows.
    __block uint32_t k = seed * 100;
    for (id<MTLTexture> t in @[ x, extra, s, d ]) {
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, MTLLoadActionClear, z, z, MTLLoadActionClear)];
        k++;
        [e setRenderPipelineState:fill]; [e setDepthStencilState:set]; [e setFragmentBytes:&k length:4 atIndex:0]; FULL(e);
        [e endEncoding];
    }
    [[cb renderCommandEncoderWithDescriptor:pass(elsewhere, MTLLoadActionClear, z1, nil, MTLLoadActionClear)] endEncoding];
    [[cb renderCommandEncoderWithDescriptor:pass(nil, MTLLoadActionClear, small, small, MTLLoadActionClear)] endEncoding];

    void (^next)(void) = ^{ [cb commit]; cb = buffer(self->queue, self->kind); };
    void (^compute)(void) = ^{
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setComputePipelineState:self->sum]; [e setTexture:s atIndex:0]; [e setTexture:d atIndex:1]; [e setBuffer:sums offset:0 atIndex:0];
        [e dispatchThreads:MTLSizeMake(self->W, 1, 1) threadsPerThreadgroup:MTLSizeMake(20, 1, 1)];
        [e endEncoding];
    };
    for (int turn = 0; turn < 2; turn++) {
        const Case w = turn ? c : Plain;

        // The first pass.
        MTLRenderPassDescriptor *p = pass(sv, w == FirstLoads ? MTLLoadActionLoad : w == FirstClears || w == FirstPart ? MTLLoadActionClear : MTLLoadActionDontCare, w == FirstHasDepth ? z : nil, w == FirstHasDepth ? z : nil, MTLLoadActionLoad);
        p.visibilityResultBuffer = vis;
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:p];
        p.colorAttachments[0].texture = nil;  // the client's own again
        k++;
        if (w == Labels) { e.label = @"first"; [e pushDebugGroup:@"a"]; [e insertDebugSignpost:@"b"]; }
        if (w == FirstStatus) XCTAssertEqual(cb.status, MTLCommandBufferStatusNotEnqueued);
        if (w == FirstAsked) XCTAssertTrue([e respondsToSelector:@selector(setTileBytes:length:atIndex:)] && [e conformsToProtocol:@protocol(MTLRenderCommandEncoder)] && e.device == dev);
        [e setRenderPipelineState:w == FirstHasDepth ? toneDepth : tone];
        [e setFragmentTexture:x atIndex:0];
        [e setFragmentBytes:&k length:4 atIndex:0];
        k++;  // the bytes were taken already
        if (w == FirstReadsCopy) [e setFragmentTexture:d atIndex:0];
        if (w == FirstReadsTarget) [e setFragmentTexture:s atIndex:3];
        if (w == FirstFence) [e updateFence:fence afterStages:MTLRenderStageFragment];
        if (w == FirstPart) [e setScissorRect:(MTLScissorRect){16, 8, 90, 64}];
        if (w == FirstManyCalls) for (int i = 0; i < SPCD_STEPS; i++) [e setStencilReferenceValue:i];
        if (w == Visibility) [e setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0];
        if (w == FirstIndirect) [e drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:args indirectBufferOffset:0];
        else FULL(e);
        if (w == TwoDraws) { [e setScissorRect:(MTLScissorRect){30, 30, 60, 50}]; [e setFragmentBytes:&k length:4 atIndex:0]; FULL(e); }
        if (w == Labels) [e popDebugGroup];
        [e endEncoding];

        // Between.
        if (w == ComputeAfterFirst) compute();
        if (w == StatusAfterFirst) XCTAssertNil(cb.error);
        if (w == HandlerAfterFirst) [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {}];
        if (w == CommitAfterFirst) next();
        if (w == PassAfterFirst) [[cb renderCommandEncoderWithDescriptor:pass(elsewhere, MTLLoadActionClear, nil, nil, 0)] endEncoding];
        if (w == DebugAfterFirst) { [cb pushDebugGroup:@"c"]; [cb popDebugGroup]; }
        if (w == Dropped) { cb = buffer(queue, kind); break; }

        // The copy.
        id<MTLBlitCommandEncoder> b;
        if (w == BlitWithDescriptor || w == CountedBlit) {
            MTLBlitPassDescriptor *bd = [MTLBlitPassDescriptor blitPassDescriptor];
            if (w == CountedBlit) bd.sampleBufferAttachments[0].sampleBuffer = samples, bd.sampleBufferAttachments[0].startOfEncoderSampleIndex = 0, bd.sampleBufferAttachments[0].endOfEncoderSampleIndex = 1;
            b = [cb blitCommandEncoderWithDescriptor:bd];
        } else b = [cb blitCommandEncoder];
        if (w == Labels) { b.label = @"copy"; [b pushDebugGroup:@"d"]; }
        if (w == BlitStatus) XCTAssertEqual(cb.status, MTLCommandBufferStatusNotEnqueued);
        id<MTLTexture> to = w == CopiedElsewhere ? elsewhere : dv;
        MTLOrigin o = MTLOriginMake(0, 0, 0);
        id<MTLTexture> from = w == CopySwizzled ? [s newTextureViewWithPixelFormat:f16 textureType:MTLTextureType2D levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)
                                                                          swizzle:MTLTextureSwizzleChannelsMake(MTLTextureSwizzleGreen, MTLTextureSwizzleRed, MTLTextureSwizzleBlue, MTLTextureSwizzleAlpha)] : sv;
        if (from != sv) [views addObject:from];
        if (w == AllCall) [b copyFromTexture:sv toTexture:to];
        else if (w == SlicesCall) [b copyFromTexture:sv sourceSlice:0 sourceLevel:0 toTexture:to destinationSlice:0 destinationLevel:0 sliceCount:1 levelCount:1];
        else if (w != EmptyBlit) [b copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:MTLSizeMake(W - (w == PartCopied), H, 1) toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:o];
        if (w == SecondCopy) [b copyFromTexture:x toTexture:d];
        if (w == CopiedTwice) [b copyFromTexture:s toTexture:elsewhere];
        if (w == BufferCopy) [b copyFromBuffer:loose sourceOffset:0 toBuffer:sums destinationOffset:0 size:256];
        if (w == Labels) [b popDebugGroup];
        [b endEncoding];

        if (w == ComputeAfterBlit) compute();
        if (w == BlitAfterBlit) { b = [cb blitCommandEncoder]; [b copyFromTexture:x toTexture:d]; [b endEncoding]; }
        if (w == CommitAfterBlit) next();
        if (w == StatusAfterBlit) XCTAssertNil(cb.error);
        if (w == DroppedAfterBlit) { cb = buffer(queue, kind); break; }

        // The next pass.
        BOOL plain = w == NextWithoutDepth, one = w == NextDepthOnly;
        p = pass(w == OtherPassNext ? extra : sv, w == NextClears ? MTLLoadActionClear : MTLLoadActionLoad, plain ? nil : one ? z1 : w == NextSmallDepth ? small : z, plain || one ? nil : w == NextSmallDepth ? small : z, MTLLoadActionLoad);
        p.visibilityResultBuffer = vis;
        if (w == NextNotStored) p.colorAttachments[0].storeAction = MTLStoreActionDontCare;
        if (w == NextStoreAction) p.stencilAttachment.storeAction = MTLStoreActionUnknown;
        if (w == NextTwoTargets) p.colorAttachments[1].texture = extra, p.colorAttachments[1].loadAction = MTLLoadActionLoad, p.colorAttachments[1].storeAction = MTLStoreActionStore;
        if (w == NextSmallArea) p.renderTargetWidth = 160, p.renderTargetHeight = 100;
        if (w == NextCounted) p.sampleBufferAttachments[0].sampleBuffer = samples, p.sampleBufferAttachments[0].startOfVertexSampleIndex = 0, p.sampleBufferAttachments[0].endOfVertexSampleIndex = 1,
            p.sampleBufferAttachments[0].startOfFragmentSampleIndex = 2, p.sampleBufferAttachments[0].endOfFragmentSampleIndex = 3;
        e = [cb renderCommandEncoderWithDescriptor:p];
        p.colorAttachments[0].texture = nil;
        if (w == Labels) { e.label = @"next"; [e pushDebugGroup:@"e"]; }
        if (w == NextStatus) XCTAssertEqual(cb.status, MTLCommandBufferStatusNotEnqueued);
        if (w == NextFence) [e waitForFence:fence beforeStages:MTLRenderStageVertex];
        if (w == NextUsesResource) [e useResource:s usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        if (w == NextUnknown) [e setViewports:&(MTLViewport){0, 0, W, H, 0, 1} count:1];
        if (w == NextStoreAction) [e setStencilStoreAction:MTLStoreActionStore];
        [e setRenderPipelineState:w == NextTwoTargets ? two : grade[plain ? 2 : one]];
        if (w == Arrays) {
            [e setFragmentTextures:(id<MTLTexture>[]){d, x} withRange:NSMakeRange(0, 2)];
            [e setFragmentSamplerStates:(id<MTLSamplerState>[]){sampler, sampler} withRange:NSMakeRange(0, 2)];
            [e setVertexTextures:(id<MTLTexture>[]){x, extra} withRange:NSMakeRange(0, 2)];
        } else {
            [e setFragmentTexture:dv atIndex:0];
            [e setFragmentTexture:x atIndex:1];
        }
        if (w == NextBindsTarget) [e setVertexTexture:s atIndex:4];
        if (!plain && !one) [e setDepthStencilState:equal];
        [e setStencilReferenceValue:1];
        if (w == NextReadsTarget || w == NextReadsView) { [e setRenderPipelineState:other]; [e setFragmentTexture:sv atIndex:2]; }
        if (w == NextFetches) { [e setRenderPipelineState:fetch]; [e setStencilReferenceValue:2]; }
        if (w == Visibility) [e setVisibilityResultMode:MTLVisibilityResultModeCounting offset:8];
        if (w == NextPart) [e setScissorRect:(MTLScissorRect){20, 20, 77, 40}];
        if (w == NextIndirect) [e drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:args indirectBufferOffset:0];
        else FULL(e);
        if (w == NextBlends || w == EveryState || w == Arrays) {
            [e setRenderPipelineState:w == NextBlends ? blend : gradeTri];
            [e setDepthStencilState:w == NextBlends ? less : notEqual];
            [e setBlendColorRed:.3 green:.5 blue:.2 alpha:.1];
            if (w == Arrays) { [e setVertexBuffers:(id<MTLBuffer>[]){seeds, nil} offsets:(NSUInteger[]){0, 0} withRange:NSMakeRange(0, 2)]; [e setVertexBufferOffset:4 atIndex:0]; }
            else [e setVertexBuffer:seeds offset:0 atIndex:0];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:60];
        }
        if (w == EveryState) {
            [e setViewport:(MTLViewport){10, 12, 150, 90, .1, .9}]; [e setScissorRect:(MTLScissorRect){5, 5, 130, 80}];
            [e setCullMode:MTLCullModeBack]; [e setFrontFacingWinding:MTLWindingCounterClockwise];
            [e setDepthBias:.01 slopeScale:.5 clamp:.02]; [e setDepthClipMode:MTLDepthClipModeClamp]; [e setTriangleFillMode:MTLTriangleFillModeLines];
            [e setStencilFrontReferenceValue:0 backReferenceValue:2];
            [e setFragmentSamplerState:sampler atIndex:0]; [e setFragmentBuffer:seeds offset:0 atIndex:2]; [e setFragmentBufferOffset:4 atIndex:2];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:3 vertexCount:90 instanceCount:1];
            [e setTriangleFillMode:MTLTriangleFillModeFill]; [e setCullMode:MTLCullModeNone];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:9 vertexCount:30 instanceCount:2 baseInstance:1];
            [e setRenderPipelineState:grade[0]];
            [e setScissorRect:(MTLScissorRect){100, 60, 40, 30}];
            [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16 indexBuffer:index indexBufferOffset:0];
            [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16 indexBuffer:index indexBufferOffset:0 instanceCount:1];
            [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16 indexBuffer:index indexBufferOffset:0 instanceCount:1 baseVertex:0 baseInstance:0];
        }
        if (w == Labels) [e popDebugGroup];
        [e endEncoding];
    }
    compute();
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    NSUInteger at = 0;
    for (id<MTLTexture> t in @[ s, d, extra, elsewhere ]) {
        [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:out destinationOffset:at destinationBytesPerRow:W * 8 destinationBytesPerImage:bytes];
        at += bytes;
    }
    [b copyFromTexture:z sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:out destinationOffset:at destinationBytesPerRow:W * 4 destinationBytesPerImage:bytes / 2 options:MTLBlitOptionDepthFromDepthStencil];
    [b copyFromTexture:z sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:out destinationOffset:at + bytes / 2 destinationBytesPerRow:W destinationBytesPerImage:bytes / 8 options:MTLBlitOptionStencilFromDepthStencil];
    [b endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    XCTAssertEqual(cb.status, MTLCommandBufferStatusCompleted, @"case %d: %@", c, cb.error);
    }
    (void)heap, (void)views;
    NSMutableArray *all = [NSMutableArray array];
    for (int i = 0; i < 5; i++) [all addObject:[NSData dataWithBytes:(char *)out.contents + i * (NSUInteger)bytes length:bytes]];
    [all addObject:[NSData dataWithBytes:sums.contents length:sums.length]];
    [all addObject:[NSData dataWithBytes:vis.contents length:64]];
    return all;
}

// The frame with it on and off: the same bits. Returns the way the second turn's went.
- (int)compare:(Case)c seed:(uint32_t)seed {
    atomic_store(&spcd_on, 0);
    NSArray *off = [self frame:c seed:seed];
    for (int i = 0; i < SPCD_KNOWN; i++) atomic_store(&spcd_known[i].s, NULL);  // so the first turn is only learned from
    uint32_t before[SPCD_WAYS];
    for (int i = 0; i < SPCD_WAYS; i++) before[i] = atomic_load(&spcd_count[i]);
    atomic_store(&spcd_on, 1);
    NSArray *on = [self frame:c seed:seed];
    atomic_store(&spcd_on, 0);
    static const char *const what[] = {"the target", "the copy", "another target", "another copy", "depth or stencil", "what a shader read", "visibility results"};
    for (NSUInteger i = 0; i < off.count; i++) XCTAssertTrue([off[i] isEqualToData:on[i]], @"case %d, seed %u: %s", c, seed, what[i]);
    int way = -1, n = 0;
    for (int i = 0; i < SPCD_WAYS; i++) if (atomic_load(&spcd_count[i]) != before[i]) way = i, n += atomic_load(&spcd_count[i]) - before[i];
    XCTAssertLessThanOrEqual(n, 1, @"case %d", c);
    return way;
}
- (void)warm {  // the pipelines for the passes' formats are made off the thread
    for (Case c = Plain; c <= NextDepthOnly; c += c ? 1 : NextWithoutDepth) for (int i = 0; i < 400 && [self compare:c seed:1] != SPCD_DRAWN; i++) usleep(5000);
}

- (void)testEveryWayGivesTheSameBits {
    [self start:"1"];
    XCTAssertEqual([self compare:Plain seed:9], SPCD_NOT_READY);
    [self warm];
    for (kind = 0; kind < Kinds; kind++) for (int c = 0; c < Cases; c++) for (uint32_t seed = 1; seed < 4; seed++) @autoreleasepool {
        if ((c == CountedBlit || c == NextCounted) && !samples) continue;
        int way = [self compare:c seed:seed];
        // Metal's validation asks a command buffer that retains nothing about each object that goes.
        if (c >= Dropped && way >= 0 && !strcmp(atomic_load(&spcd_why[way]), "testObjectReferenced:wasInternallyRetained:")) continue;
        XCTAssertEqual(way, expected(c), @"kind %d, case %d went \"%s\" (%s)", kind, c, way < 0 ? "nowhere" : spcd_ways[way], way < 0 ? "" : atomic_load(&spcd_why[way]) ?: "");
    }
}

- (void)testRandomFrames {
    [self start:"1"];
    [self warm];
    uint32_t drawn = atomic_load(&spcd_count[SPCD_DRAWN]);
    for (uint32_t i = 0; i < 300; i++) @autoreleasepool {
        Case c = i % 3 ? (i * 7919u >> 3) % (TwoDraws + 1) : (i * 7919u >> 2) % Dropped;
        if ((c == CountedBlit || c == NextCounted) && !samples) c = Plain;
        kind = i / 3 % Kinds;
        [self compare:c seed:100 + i];
    }
    XCTAssertGreaterThan(atomic_load(&spcd_count[SPCD_DRAWN]) - drawn, 200u);
}

// The frames have to be able to show each thing that could go wrong.
- (void)testFramesShowWhatIsWrong {
    [self start:"1"];
    [self warm];
    atomic_store(&spcd_on, 0);
    NSArray *right = [self frame:Plain seed:3], *readsTarget = [self frame:NextReadsTarget seed:3];
    XCTAssertFalse([right[0] isEqualToData:right[1]], @"the next pass draws in all of the target or none: its loaded pixels don't show");
    XCTAssertFalse([right[0] isEqualToData:readsTarget[0]]);
    const uint16_t *v = [right[1] bytes];
    BOOL nan = NO, negative = NO, tiny = NO, infinite = NO;
    for (int i = 0; i < W * H * 4; i++) nan |= (v[i] & 0x7fff) > 0x7c00, negative |= v[i] == 0x8000, tiny |= (v[i] & 0x7fff) && (v[i] & 0x7fff) < 0x400, infinite |= (v[i] & 0x7fff) == 0x7c00;
    XCTAssertTrue(nan && negative && tiny && infinite, @"%d %d %d %d", nan, negative, tiny, infinite);
    // The draw into the target, wrong in the smallest bit of one channel.
    id<MTLRenderPipelineState> real = spcd_pipes[0].pipe;
    id<MTLFunction> f = spcd_fragment;
    spcd_fragment = [[dev newLibraryWithSource:@"#include <metal_stdlib>\n using namespace metal;\n fragment half4 f(float4 p [[position]], texture2d<half, access::read> t [[texture(0)]]) {\n"
        " half4 c = t.read(uint2(p.xy)); c.z = as_type<half>(ushort(as_type<ushort>(c.z) ^ 1)); return c; }" options:nil error:NULL] newFunctionWithName:@"f"];
    XCTAssertFalse(spcd_check());
    spcd_pipes[0].pipe = [dev newRenderPipelineStateWithDescriptor:spcd_pipe_descriptor(MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatDepth32Float_Stencil8) error:NULL];
    atomic_store(&spcd_on, 1);
    NSArray *wrong = [self frame:Plain seed:3];
    XCTAssertFalse([right[0] isEqualToData:wrong[0]]);
    spcd_pipes[0].pipe = real, spcd_fragment = f;
    XCTAssertTrue(spcd_check());
    XCTAssertEqual([self compare:Plain seed:3], SPCD_DRAWN);
}

- (void)testManyThreads {
    [self start:"1"];
    [self warm];
    atomic_store(&spcd_on, 0);
    NSArray *want[4];
    for (int i = 0; i < 4; i++) want[i] = [self frame:Plain seed:50 + i];
    atomic_store(&spcd_on, 1);
    NSArray *__strong *w = want;
    for (kind = 0; kind < Kinds; kind++) dispatch_apply(64, dispatch_get_global_queue(0, 0), ^(size_t i) { @autoreleasepool {
        NSArray *g = [self frame:i % 5 ? Plain : (Case)(ComputeAfterFirst + i / 5 % 6) seed:50 + i % 4];
        if (i % 5) XCTAssertEqualObjects(g, w[i % 4]);
    } });
}

// At the captured frame's size, over and over in the same textures, as the game has them: each but the first is drawn.
- (void)testTheGamesSize {
    [self start:"1"];
    [self warm];
    W = 1902, H = 1338;
    for (kind = 0; kind < Kinds; kind++) XCTAssertEqual([self compare:Plain seed:kind + 1], SPCD_DRAWN);
    XCTAssertEqual([self compare:Visibility seed:5], SPCD_DRAWN);
}

// A texture no copy is made of any more is forgotten, and learned again when one is.
- (void)testForgets {
    [self start:"1"];
    [self warm];
    atomic_store(&spcd_on, 1);
    for (int i = 0; i < SPCD_KNOWN; i++) atomic_store(&spcd_known[i].s, NULL);
    KEPT id<MTLTexture> s = [self texture:MTLPixelFormatRGBA16Float usage:7 from:dev with:nil], d = [self texture:MTLPixelFormatRGBA16Float usage:5 from:dev with:nil];
    void (^frame)(BOOL) = ^(BOOL copied) { @autoreleasepool {
        id<MTLCommandBuffer> cb = [self->queue commandBuffer];
        [[cb renderCommandEncoderWithDescriptor:pass(s, MTLLoadActionClear, nil, nil, 0)] endEncoding];
        if (copied) { id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder]; [b copyFromTexture:s toTexture:d]; [b endEncoding]; }
        [cb commit];
    } };
    frame(YES);
    XCTAssertGreaterThanOrEqual(spcd_knows((__bridge const void *)s), 0);
    for (int i = 0; i < SPCD_MISSES; i++) frame(NO);
    XCTAssertEqual(spcd_knows((__bridge const void *)s), -1);
    uint32_t after = atomic_load(&spcd_count[SPCD_AFTER]);
    frame(NO);
    XCTAssertEqual(atomic_load(&spcd_count[SPCD_AFTER]), after);
    frame(YES);
    XCTAssertGreaterThanOrEqual(spcd_knows((__bridge const void *)s), 0);
}

// Nothing of the client's is kept, drawn, let go, or thrown away with its command buffer, and nothing piles up.
- (void)testNothingIsLeft {
    [self start:"1"];
    [self warm];
    atomic_store(&spcd_on, 1);
    NSUInteger size = 0;
    __weak id gone[3];
    for (int i = 0; i < 600; i++) @autoreleasepool {
        KEPT id<MTLTexture> s = [self texture:MTLPixelFormatRGBA16Float usage:7 from:dev with:nil], d = [self texture:MTLPixelFormatRGBA16Float usage:5 from:dev with:nil];
        spcd_learn((__bridge const void *)s);
        id<MTLCommandBuffer> cb = buffer(queue, i % Kinds);
        gone[0] = s, gone[1] = d;
        if (i % 7 > 4) gone[2] = cb;  // one that's never committed: the background gate (spgpu.m) keeps the last ones that are,
                                      // and BackgroundMemoryTests leaves it hooked
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(s, MTLLoadActionClear, nil, nil, 0)];
        if (i % 7 == 5) { [e setCullMode:MTLCullModeBack]; [e endEncoding]; continue; }
        [e endEncoding];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromTexture:s toTexture:d];
        [b endEncoding];
        if (i % 7 == 6) continue;
        [[cb renderCommandEncoderWithDescriptor:pass(s, MTLLoadActionLoad, nil, nil, 0)] endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        XCTAssertEqual(cb.status, MTLCommandBufferStatusCompleted);
        if (i == 60) size = dev.currentAllocatedSize;
    }
    for (int i = 0; i < 1000 && (gone[0] || gone[1] || gone[2]); i++) usleep(1000);
    XCTAssertTrue(!gone[0] && !gone[1] && !gone[2], @"%d %d %d", !gone[0], !gone[1], !gone[2]);
    XCTAssertLessThan(dev.currentAllocatedSize, size + (16 << 20));
    XCTAssertGreaterThan(atomic_load(&spcd_count[SPCD_DRAWN]), 400u);
}

// With the depth draw and the dump, which hook the same calls. The dump has what's encoded: no copy, and the target not loaded.
- (void)testWithTheOthers {
    setenv("SP_GPU_DUMP", "0.01", 1), setenv("SP_DEPTH_DRAW", "1", 1);
    spd_nasks = 0, spd_unhooked = 0;
    atomic_store(&spd_phase, SPD_IDLE);
    spd_d.number = 0;
    spd_install(dev);
    spdd_install(dev);
    [self start:"1"];
    [self warm];
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = dev;
    layer.drawableSize = CGSizeMake(64, 64);
    for (int i = 0; i < 2 * Cases; i++) @autoreleasepool {
        Case c = i % 2 ? Plain : i / 2;
        if (samples || (c != CountedBlit && c != NextCounted)) [self compare:c seed:40 + i];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<CAMetalDrawable> d = [layer nextDrawable];
        if (d) [cb presentDrawable:d];
        [cb commit];
        [cb waitUntilCompleted];
    }
    XCTAssertEqual([self compare:Plain seed:4], SPCD_DRAWN, @"%@", [said_by filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF BEGINSWITH 'off' OR SELF BEGINSWITH 'NOTHING'"]]);
    atomic_store(&spd_phase, SPD_IDLE);
    for (BOOL busy = YES; busy; usleep(1000)) { os_unfair_lock_lock(&spd_lock); busy = spd_finishing; os_unfair_lock_unlock(&spd_lock); }
    NSString *all;
    @synchronized (NSProcessInfo.processInfo) { all = [said_by componentsJoinedByString:@"\n"]; }
    XCTAssertTrue([all containsString:@"dump 1 begin"], @"%@", all);
    XCTAssertTrue([all rangeOfString:@"render F\\S+ .*c0=T\\d+\\.0\\.0:f115:200x136:dontcare\\S+ d0=T\\d+\\.0\\.0:f260:200x136:load" options:NSRegularExpressionSearch].length > 0, @"the pass as it's drawn isn't in the dump");
}

- (void)testOffHooksNothing {
    setenv("SP_COLOR_DRAW", "0", 1);
    spcd_install(dev);
    XCTAssertEqual(nundo, 0);
    XCTAssertEqual(atomic_load(&spcd_ready), 0);
}

// What a player has: neither switch set, both copies drawn by the same client's frames, and nothing compared.
- (void)testOnByDefault {
    XCTSkipUnless([dev supportsFamily:MTLGPUFamilyApple7], @"no Apple GPU here");
    unsetenv("SP_COLOR_DRAW"), unsetenv("SP_DEPTH_DRAW");
    spdd_install(dev);
    spcd_install(dev);
    XCTAssertGreaterThan(nundo, 0);
    for (int i = 0; i < 2000 && !(atomic_load(&spcd_ready) && atomic_load(&spdd_ready)); i++) usleep(5000);
    XCTAssertEqual(atomic_load(&spcd_ready), 1, @"%@", said_by);
    XCTAssertEqual(atomic_load(&spdd_ready), 1, @"%@", said_by);
    XCTAssertFalse(spdd_ab);
    [self warm];
    XCTAssertEqual([self compare:Plain seed:4], SPCD_DRAWN);
}

// What would let a shader read a target that no call names turns it off for good.
// A made-up error, as a real one could take this Mac's screen with it. Only one where a copy was drawn counts.
static NSInteger error_code;
static NSError *an_error(id self, SEL _cmd) { return [NSError errorWithDomain:MTLCommandBufferErrorDomain code:error_code userInfo:nil]; }
- (void)testStopsAfterAGPUError {
    [self start:"1"];
    [self warm];
    Method m = class_getInstanceMethod(object_getClass([queue commandBuffer]), @selector(error));
    IMP was = method_getImplementation(m);
    int (^failing)(Case, NSInteger) = ^(Case c, NSInteger code) {
        error_code = code;
        method_setImplementation(m, (IMP)an_error);
        int way = [self compare:c seed:2];
        usleep(50000);  // for the handlers
        method_setImplementation(m, was);
        return way;
    };
    XCTAssertEqual(failing(ComputeAfterFirst, MTLCommandBufferErrorPageFault), SPCD_AFTER);
    XCTAssertEqual(failing(Plain, MTLCommandBufferErrorNotPermitted), SPCD_DRAWN);
    XCTAssertEqual([self compare:Plain seed:2], SPCD_DRAWN);
    XCTAssertEqual(failing(Plain, MTLCommandBufferErrorPageFault), SPCD_DRAWN);
    for (int i = 0; i < 1000 && atomic_load(&spcd_ready) != -1; i++) usleep(1000);
    XCTAssertEqual([self compare:Plain seed:2], -1);
    XCTAssertTrue([said_by.lastObject hasPrefix:@"off: "], @"%@", said_by.lastObject);
}

- (void)testGivesUp {
    for (int how = 0; how < 2; how++) {
        [self start:"1"];
        [self warm];
        id<MTLTexture> t = [self texture:MTLPixelFormatRGBA16Float usage:7 from:dev with:nil], plain = [self texture:MTLPixelFormatRGBA8Unorm usage:5 from:dev with:nil];
        MTLArgumentDescriptor *ad = [MTLArgumentDescriptor argumentDescriptor];
        ad.dataType = MTLDataTypeTexture;
        ad.textureType = MTLTextureType2D;
        id<MTLArgumentEncoder> a = [dev newArgumentEncoderWithArguments:@[ ad ]];
        [a setArgumentBuffer:[dev newBufferWithLength:a.encodedLength options:0] offset:0];
        (void)plain.gpuResourceID;
        [a setTexture:plain atIndex:0];
        XCTAssertNotNil([dev newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:NULL]);  // every CAMetalLayer makes one
        XCTAssertEqual([self compare:Plain seed:2], SPCD_DRAWN);
        if (how == 0) (void)t.gpuResourceID;
        if (how == 1) [a setTexture:t atIndex:0];
        XCTAssertEqual([self compare:Plain seed:2], -1);
        XCTAssertTrue([said_by.lastObject hasPrefix:@"off: "], @"%@", said_by.lastObject);
        [self tearDown];
    }
}

- (void)testSaysWhetherAnythingIsDrawn {
    [self start:"1"];
    [said_by removeAllObjects];
    spcd_did(SPCD_BETWEEN, "not loaded");
    for (int i = 0; i < SPDD_LOG; i++) spdd_frame();
    XCTAssertEqualObjects(said_by, (@[ @"NOTHING IS DRAWN, so this session compares nothing, in 1800 frames: a call after the blit 1 (last not loaded)" ]));
}

- (void)testOnAndOffInTurn {
    [self start:"ab"];
    [said_by removeAllObjects];
    for (int i = 0; i < 4 * SPDD_BLOCK + SPDD_LATE; i++) @autoreleasepool {
        XCTAssertEqual(atomic_load(&spcd_on), spdd_arm(i));
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        [[cb renderCommandEncoderWithDescriptor:pass([self texture:MTLPixelFormatRGBA16Float usage:7 from:dev with:nil], MTLLoadActionClear, nil, nil, 0)] endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (i == 5) spcd_did(SPCD_DRAWN, NULL);
        spdd_frame();
    }
    XCTAssertEqual(said_by.count, 2u, @"%@", said_by);
    XCTAssertEqualObjects(said_by.firstObject, @"copies are being drawn");
    XCTAssertTrue([said_by.lastObject hasPrefix:@"ab 0: gpu on "] && [said_by.lastObject hasSuffix:@"copies drawn 1"] && [said_by.lastObject containsString:@"frames 45 45 45 45"], @"%@", said_by.lastObject);
}
// Only one of the two can be compared at a time.
- (void)testOneComparison {
    setenv("SP_DEPTH_DRAW", "ab", 1);
    spdd_install(dev);
    setenv("SP_COLOR_DRAW", "ab", 1);
    spcd_install(dev);
    XCTAssertTrue([said_by.lastObject hasPrefix:@"off: "]);
    XCTAssertEqual(atomic_load(&spcd_on), 0);
    for (int i = 0; i < 2000 && !atomic_load(&spdd_ready); i++) usleep(1000);
}
@end

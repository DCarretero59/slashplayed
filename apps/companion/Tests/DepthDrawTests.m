// The depth copy drawn in the pass that uses it (shims/metal/spdepthdraw.m, SP_DEPTH_DRAW) on this Mac's GPU: the same
// made-up frames with it on and off must give the same bits, in every texture and buffer, whatever comes after the copy;
// and each kind of copy has to go the way it should, drawn or let go for the reason given.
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
// The GPU dump, for the two together. GpuDumpTests has these classes too.
#define SPD_TEST
static int spd_heat(void) { return 0; }
static void spd_say(NSString *s) { keep(s); }
#define SPD_HOOKED(method, was) remember(method, (IMP *)(was))
#define SPDChain DepthDrawSPDChain
#define SPDTex DepthDrawSPDTex
#define SPDLife DepthDrawSPDLife
#define SPDBound DepthDrawSPDBound
#define SPDEnc DepthDrawSPDEnc
#define SPDBuf DepthDrawSPDBuf
#define SPDPso DepthDrawSPDPso
#define SPDStep DepthDrawSPDStep
#define SPDSplit DepthDrawSPDSplit
#define SPIPso DepthDrawSPIPso
#define SPIRead DepthDrawSPIRead
#define SPIDraw DepthDrawSPIDraw
#define SPIPass DepthDrawSPIPass
#include "../../../shims/metal/spgpudump.m"
#define SPDD_TEST
static void spdd_say(NSString *s) { keep(s); }
#define SPDD_HOOKED(method, was) remember(method, was)
#include "../../../shims/metal/spdepthdraw.m"
#pragma clang diagnostic pop

enum { W = 200, H = 136 };
static NSString *const source = @"#include <metal_stdlib>\n using namespace metal;\n"
    "struct V { float4 p [[position]]; float4 c [[flat]]; };\n"
    "static float r(uint x) { x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; return float((x ^ (x >> 16)) >> 8) / 16777216.0; }\n"
    "vertex V tri(uint i [[vertex_id]], constant uint &seed [[buffer(0)]]) { uint t = i / 3 + seed * 7919; float2 at = float2(r(t * 9), r(t * 9 + 1)) * 2.4 - 1.2;\n"
    "  V v; v.p = float4(at + float2(r(t * 9 + 2 + i % 3), r(t * 9 + 5 + i % 3)) * .9 - .4, r(t * 9 + i % 3 + 3), 1); v.c = float4(r(t), r(t + 1), r(t + 2), .5); return v; }\n"
    "vertex V full(uint i [[vertex_id]], constant float &z [[buffer(0)]]) { V v; v.p = float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, z, 1); v.c = float4(.2, .4, .6, .5); return v; }\n"
    "fragment float4 one(V v [[stage_in]]) { return v.c + v.p.z; }\n"
    "struct Two { float4 a [[color(0)]]; float b [[color(1)]]; };\n"
    "fragment Two two(V v [[stage_in]], texture2d<float> x [[texture(0)]], texture2d<float> y [[texture(1)]]) { Two t; t.a = v.c + v.p.z + (is_null_texture(x) ? 0 : 3) + (is_null_texture(y) ? 0 : 5); t.b = v.p.z; return t; }\n"
    "fragment Two bare(V v [[stage_in]]) { Two t; t.a = v.c + v.p.z; t.b = v.p.z; return t; }\n"
    "struct Four { float a [[color(0)]]; float4 b [[color(1)]], c [[color(2)]], d [[color(3)]]; };\n"
    "fragment Four four(V v [[stage_in]]) { Four f; f.a = v.p.z; f.b = v.c; f.c = v.c * 2; f.d = v.c + v.p.z; return f; }\n"
    "kernel void sum(texture2d<float> x [[texture(0)]], texture2d<float> y [[texture(1)]], device float4 *o [[buffer(0)]], uint2 p [[thread_position_in_grid]]) { o[p.x] = x.read(p) + y.read(p).x; }\n"
    "kernel void add(device uint *a [[buffer(0)]], uint i [[thread_position_in_grid]]) { a[i] += i; }\n";

typedef NS_ENUM(int, Case) {
    Plain, Region, Slices, LaterBufferCopy, Labels, ColourAfter, SecondCopy, ReadInBlit, SourceWrittenInBlit, FenceInBlit, SignpostInBlit, ManyArguments,
    ComputeNext, BlitNext, CommitNext, SignalNext, HandlerNext, StatusNext, PresentNext, ParallelNext, OtherPassNext, DepthOnly, ClearedAfter, NotStored, CountedPass, CountedBlit,
    SmallerPass, SmallerColour, LayeredPass, NewPipeline, Unretained, Cropped, TwoMips, TwoLayers, Heap, HeapTo, Untracked, FromView, NoReadUsage, NegativeZero, TooBig, FromBuffer, NeverCleared,
    LoadLost, FromBadCopy, IndirectCommands, IndirectDraw, NextCommandBuffer, ToView, Dropped, Cases
};
static const int expected[Cases] = {
    [LaterBufferCopy] = SPDD_TAKEN, [ColourAfter] = SPDD_BLIT_CALL, [SecondCopy] = SPDD_BLIT_CALL, [ReadInBlit] = SPDD_BLIT_CALL, [SourceWrittenInBlit] = SPDD_BLIT_CALL,
    [FenceInBlit] = SPDD_BLIT_CALL, [SignpostInBlit] = SPDD_BLIT_CALL, [ManyArguments] = SPDD_BLIT_CALL, [ComputeNext] = SPDD_BUFFER_CALL, [BlitNext] = SPDD_BUFFER_CALL,
    [CommitNext] = SPDD_BUFFER_CALL, [SignalNext] = SPDD_BUFFER_CALL, [HandlerNext] = SPDD_BUFFER_CALL, [StatusNext] = SPDD_BUFFER_CALL, [PresentNext] = SPDD_BUFFER_CALL,
    [ParallelNext] = SPDD_BUFFER_CALL, [OtherPassNext] = SPDD_TARGET, [DepthOnly] = SPDD_TARGET, [ClearedAfter] = SPDD_ACTIONS, [NotStored] = SPDD_ACTIONS, [CountedPass] = SPDD_COUNTERS,
    [CountedBlit] = SPDD_COUNTED_BLIT, [SmallerPass] = SPDD_SHAPE, [SmallerColour] = SPDD_SHAPE, [LayeredPass] = SPDD_SHAPE, [NewPipeline] = SPDD_NOT_READY,
    [Cropped] = SPDD_PART, [TwoMips] = SPDD_TEXTURE, [TwoLayers] = SPDD_TEXTURE, [Heap] = SPDD_TEXTURE, [HeapTo] = SPDD_TEXTURE, [Untracked] = SPDD_TEXTURE, [NoReadUsage] = SPDD_TEXTURE,
    [NegativeZero] = SPDD_VALUES, [TooBig] = SPDD_VALUES, [FromBuffer] = SPDD_VALUES, [NeverCleared] = SPDD_VALUES, [LoadLost] = SPDD_VALUES, [FromBadCopy] = SPDD_VALUES,
    [NextCommandBuffer] = SPDD_BUFFER_CALL, [Dropped] = -1,
};

// The ways to ask for a command buffer. The arm64 clients have the calls for the first and the last.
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

@interface SPDDOlderGPUDevice : NSObject
@property (nonatomic, strong) id<MTLDevice> real;
@end
@implementation SPDDOlderGPUDevice
- (BOOL)supportsFamily:(MTLGPUFamily)gpuFamily { (void)gpuFamily; return NO; }
- (id)forwardingTargetForSelector:(SEL)sel { return _real; }
@end

@interface DepthDrawTests : XCTestCase @end
@implementation DepthDrawTests {
    int kind;
    id<MTLDevice> dev;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> into, one, cover, two, twoFull, indirect, four;
    id<MTLComputePipelineState> add, sum;
    id<MTLDepthStencilState> write;
    id<MTLCounterSampleBuffer> samples;
}

- (void)setUp {
    dev = MTLCreateSystemDefaultDevice();
    queue = [dev newCommandQueue];
    said_by = [NSMutableArray new];
    NSError *e;
    id<MTLLibrary> lib = [dev newLibraryWithSource:source options:nil error:&e];
    XCTAssertNotNil(lib, @"%@", e);
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.depthAttachmentPixelFormat = d.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    d.vertexFunction = [lib newFunctionWithName:@"tri"];
    into = [dev newRenderPipelineStateWithDescriptor:d error:&e];
    d.fragmentFunction = [lib newFunctionWithName:@"one"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
    d.colorAttachments[0].blendingEnabled = YES;
    d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    one = [dev newRenderPipelineStateWithDescriptor:d error:&e];
    d.vertexFunction = [lib newFunctionWithName:@"full"];
    cover = [dev newRenderPipelineStateWithDescriptor:d error:&e];
    d.vertexFunction = [lib newFunctionWithName:@"tri"];
    d.fragmentFunction = [lib newFunctionWithName:@"two"];
    d.colorAttachments[1].pixelFormat = MTLPixelFormatR32Float;
    two = [dev newRenderPipelineStateWithDescriptor:d error:&e];
    d.vertexFunction = [lib newFunctionWithName:@"full"];
    twoFull = [dev newRenderPipelineStateWithDescriptor:d error:&e];
    d.vertexFunction = [lib newFunctionWithName:@"tri"];
    d.fragmentFunction = [lib newFunctionWithName:@"bare"];
    d.supportIndirectCommandBuffers = YES;
    indirect = [dev newRenderPipelineStateWithDescriptor:d error:&e];
    d.fragmentFunction = [lib newFunctionWithName:@"four"];
    d.supportIndirectCommandBuffers = NO;
    d.colorAttachments[0].blendingEnabled = NO;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
    for (int i = 1; i < 4; i++) d.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA16Float;
    four = [dev newRenderPipelineStateWithDescriptor:d error:&e];
    add = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"add"] error:&e];
    sum = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"sum"] error:&e];
    XCTAssertTrue(into && one && cover && two && twoFull && indirect && four && add && sum, @"%@", e);
    MTLDepthStencilDescriptor *s = [MTLDepthStencilDescriptor new];
    s.depthCompareFunction = MTLCompareFunctionGreaterEqual;
    s.depthWriteEnabled = YES;
    s.frontFaceStencil = s.backFaceStencil = [MTLStencilDescriptor new];
    s.frontFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
    s.backFaceStencil.depthStencilPassOperation = MTLStencilOperationIncrementWrap;
    write = [dev newDepthStencilStateWithDescriptor:s];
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
    setenv("SP_DEPTH_DRAW", how, 1);
    spdd_install(dev);
    for (int i = 0; i < 2000 && !atomic_load(&spdd_ready); i++) usleep(5000);
    XCTAssertEqual(atomic_load(&spdd_ready), 1, @"%@", said_by);
}

- (void)tearDown {
    samples = nil;  // XCTest keeps every test until the end, and the GPU has few of these
    unsetenv("SP_DEPTH_DRAW");
    unsetenv("SP_GPU_DUMP");
    while (nundo) { nundo--; method_setImplementation(undo[nundo].m, *undo[nundo].orig); *undo[nundo].orig = NULL; }
    spdd_dev = nil;
    atomic_store(&spdd_ready, 0);
    atomic_store(&spdd_on, 0);
    spdd_npipes = 0;
    for (int i = 0; i < SPDD_PIPES; i++) spdd_pipes[i].pipe = nil;
    for (int i = 0; i < SPDD_FRAMES; i++) { for (int k = 0; k < spdd_ring[i].n; k++) CFRelease(spdd_ring[i].cb[k]); spdd_ring[i].n = 0; }
    spdd_frames = 0;
    spdd_said = 0;
    for (int i = 0; i < SPDD_WAYS; i++) atomic_store(&spdd_count[i], 0), atomic_store(&spdd_last[i], NULL), spdd_logged[i] = 0;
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

static MTLRenderPassDescriptor *pass(id<MTLTexture> depth, MTLLoadAction l, NSArray<id<MTLTexture>> *colours) {
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.depthAttachment.texture = p.stencilAttachment.texture = depth;
    p.depthAttachment.loadAction = p.stencilAttachment.loadAction = l;
    p.depthAttachment.storeAction = p.stencilAttachment.storeAction = MTLStoreActionStore;
    p.depthAttachment.clearDepth = .25;
    p.stencilAttachment.clearStencil = 9;
    for (NSUInteger i = 0; i < colours.count; i++) {
        p.colorAttachments[i].texture = colours[i];
        p.colorAttachments[i].loadAction = i ? MTLLoadActionClear : MTLLoadActionLoad;
        p.colorAttachments[i].storeAction = MTLStoreActionStore;
    }
    return p;
}

// One made-up frame, ending in the bits of all it has. seed: what's drawn.
- (NSArray<NSData *> *)frame:(Case)c seed:(uint32_t)seed {
    MTLTextureUsage all = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    MTLPixelFormat zf = MTLPixelFormatDepth32Float_Stencil8;
    id source = dev, target = dev;
    if (c == Heap || c == HeapTo) {
        MTLHeapDescriptor *h = [MTLHeapDescriptor new];
        h.size = 4 << 20, h.storageMode = MTLStorageModePrivate, h.hazardTrackingMode = MTLHazardTrackingModeTracked;
        *(c == Heap ? &source : &target) = [dev newHeapWithDescriptor:h];
    }
    void (^odd)(MTLTextureDescriptor *) = ^(MTLTextureDescriptor *d) {
        if (c == TwoMips) d.mipmapLevelCount = 2;
        if (c == TwoLayers) d.textureType = MTLTextureType2DArray, d.arrayLength = 2;
        if (c == Untracked) d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    };
    KEPT NSMutableArray *keep = [NSMutableArray array];
    KEPT id<MTLTexture> a = [self texture:zf usage:c == NoReadUsage ? MTLTextureUsageRenderTarget : all from:source with:odd], b = [self texture:zf usage:MTLTextureUsageRenderTarget from:target with:odd];
    KEPT id<MTLTexture> c0 = [self texture:MTLPixelFormatRGBA16Float usage:all from:dev with:nil], c1 = [self texture:MTLPixelFormatR32Float usage:all from:dev with:nil];
    KEPT id<MTLTexture> copy0 = [self texture:MTLPixelFormatRGBA16Float usage:all from:dev with:nil], extra = [self texture:zf usage:all from:dev with:nil];
    KEPT id<MTLBuffer> buf = [dev newBufferWithLength:W * H * 8 options:0], vis = [dev newBufferWithLength:64 options:0], out = [dev newBufferWithLength:W * H * 32 options:0];
    for (int i = 0; i < W * H * 2; i++) ((uint32_t *)buf.contents)[i] = (uint32_t)i * 2654435761u >> 3 & 0x3f7fffff;
    id<MTLCommandBuffer> cb = buffer(queue, c == Unretained ? RetainsNot : kind);
    __block id<MTLCommandBuffer> last = cb;

    // What the copy copies: drawn depth and stencil. Everything the frame reads back is cleared first.
    MTLRenderPassDescriptor *p = pass(a, MTLLoadActionClear, @[ c0 ]);
    p.colorAttachments[0].loadAction = MTLLoadActionClear;
    if (c == NegativeZero) p.depthAttachment.clearDepth = -0.0;
    if (c == TooBig) p.depthAttachment.clearDepth = 1.0;
    if (c == NeverCleared) { p.depthAttachment.loadAction = MTLLoadActionDontCare; }
    id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:p];
    if (c == NeverCleared) {  // every pixel's depth is drawn all the same
        MTLDepthStencilDescriptor *s = [MTLDepthStencilDescriptor new];
        s.depthWriteEnabled = YES;
        [r setRenderPipelineState:cover];
        [keep addObject:[dev newDepthStencilStateWithDescriptor:s]];
        [r setDepthStencilState:keep[0]];
        [r setVertexBytes:(float[]){.3} length:4 atIndex:0];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    }
    [r setRenderPipelineState:one];
    [r setDepthStencilState:write];
    for (uint32_t i = 0; i < 6; i++) {
        uint32_t n = seed * 31 + i;
        [r setStencilReferenceValue:n * 37 & 255];
        [r setVertexBytes:&n length:4 atIndex:0];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 * (1 + n % 9)];
    }
    [r endEncoding];
    if (c == TooBig) spdd_set_from(a, SPDD_BAD);  // validation refuses a clear outside 0 to 1: testFollowsValues has it
    r = [cb renderCommandEncoderWithDescriptor:pass(extra, MTLLoadActionClear, @[])];
    [r endEncoding];
    if (c != NoReadUsage && c != TwoMips && c != TwoLayers && c != Untracked) { r = [cb renderCommandEncoderWithDescriptor:pass(b, MTLLoadActionClear, @[])]; [r endEncoding]; }
    if (c == LoadLost) {
        p = pass(a, MTLLoadActionLoad, @[]);
        p.stencilAttachment.storeAction = MTLStoreActionStore;
        p.depthAttachment.storeAction = MTLStoreActionUnknown;
        r = [cb renderCommandEncoderWithDescriptor:p];
        [r setDepthStoreAction:MTLStoreActionStore];
        [r endEncoding];
    }

    MTLSize whole = MTLSizeMake(W, H, 1);
    MTLOrigin o = MTLOriginMake(0, 0, 0);
    MTLBlitPassDescriptor *bp = [MTLBlitPassDescriptor blitPassDescriptor];
    if (c == CountedBlit) { bp.sampleBufferAttachments[0].sampleBuffer = samples; bp.sampleBufferAttachments[0].startOfEncoderSampleIndex = 0; bp.sampleBufferAttachments[0].endOfEncoderSampleIndex = 1; }
    id<MTLBlitCommandEncoder> e = c == CountedBlit || c == Region ? [cb blitCommandEncoderWithDescriptor:bp] : [cb blitCommandEncoder];
    if (c == FromBuffer || c == FromBadCopy) {
        [e copyFromBuffer:buf sourceOffset:0 sourceBytesPerRow:W * 4 sourceBytesPerImage:W * H * 4 sourceSize:whole toTexture:c == FromBuffer ? a : extra destinationSlice:0 destinationLevel:0 destinationOrigin:o
                    options:MTLBlitOptionDepthFromDepthStencil];
        if (c == FromBadCopy) { int on = atomic_exchange(&spdd_on, 0); [e copyFromTexture:extra toTexture:a]; atomic_store(&spdd_on, on); }
    }
    [e copyFromTexture:c0 toTexture:copy0];
    KEPT id<MTLTexture> from = c == FromView ? [a newTextureViewWithPixelFormat:zf] : a;
    if (c == Region || c == Cropped)
        [e copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:c == Cropped ? MTLSizeMake(W, H / 2, 1) : whole toTexture:b destinationSlice:0 destinationLevel:0 destinationOrigin:o];
    else if (c == Slices) [e copyFromTexture:from sourceSlice:0 sourceLevel:0 toTexture:b destinationSlice:0 destinationLevel:0 sliceCount:1 levelCount:1];
    else [e copyFromTexture:from toTexture:b];
    KEPT id<MTLFence> fence = [dev newFence];
    switch (c) {
        case Labels: e.label = @"copies"; [e pushDebugGroup:@"x"]; [e popDebugGroup]; break;
        case ColourAfter: [e copyFromTexture:copy0 toTexture:c0]; break;
        case SecondCopy: [e copyFromTexture:b toTexture:extra]; break;
        case ReadInBlit:
        case ManyArguments:
            [e copyFromTexture:b sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(3, 5, 0) sourceSize:MTLSizeMake(64, 50, 1) toBuffer:out destinationOffset:W * H * 24 + 256
                destinationBytesPerRow:256 destinationBytesPerImage:256 * 50 options:MTLBlitOptionDepthFromDepthStencil];
            break;
        case SourceWrittenInBlit:
            [e copyFromBuffer:buf sourceOffset:0 sourceBytesPerRow:W * 4 sourceBytesPerImage:W * H * 4 sourceSize:whole toTexture:a destinationSlice:0 destinationLevel:0 destinationOrigin:o
                      options:MTLBlitOptionDepthFromDepthStencil];
            break;
        case FenceInBlit: [e updateFence:fence]; break;
        case SignpostInBlit: [e insertDebugSignpost:@"here"]; break;
        case Dropped: [e endEncoding]; cb = buffer(queue, kind); last = cb; e = nil; break;
        default: break;
    }
    if (c == LaterBufferCopy || c == Plain) [e copyFromBuffer:buf sourceOffset:64 toBuffer:vis destinationOffset:32 size:16];
    [e endEncoding];

    KEPT id<MTLSharedEvent> event = [dev newSharedEvent];
    CAMetalLayer *layer;
    __block BOOL handled = NO;
    switch (c) {
        case ComputeNext: {
            id<MTLComputeCommandEncoder> k = [cb computeCommandEncoder];
            [k setComputePipelineState:add]; [k setBuffer:buf offset:0 atIndex:0];
            [k dispatchThreads:MTLSizeMake(500, 1, 1) threadsPerThreadgroup:MTLSizeMake(20, 1, 1)];
            [k endEncoding];
            break;
        }
        case BlitNext: e = [cb blitCommandEncoder]; [e copyFromTexture:b toTexture:extra]; [e endEncoding]; break;
        case CommitNext: [cb commit]; cb = buffer(queue, kind); break;
        case NextCommandBuffer: { id<MTLCommandBuffer> before = cb; cb = buffer(queue, kind); [before enqueue]; [before commit]; break; }
        case SignalNext: [cb encodeSignalEvent:event value:3]; break;
        case HandlerNext: [cb addCompletedHandler:^(id<MTLCommandBuffer> x) { handled = YES; }]; break;
        case StatusNext: XCTAssertEqual(cb.status, MTLCommandBufferStatusNotEnqueued); break;
        case PresentNext: {
            layer = [CAMetalLayer layer];
            layer.device = dev; layer.drawableSize = CGSizeMake(64, 64);
            id<CAMetalDrawable> d = [layer nextDrawable];
            if (d) [cb presentDrawable:d]; else (void)cb.status;
            break;
        }
        case OtherPassNext: r = [cb renderCommandEncoderWithDescriptor:pass(extra, MTLLoadActionLoad, @[])]; [r endEncoding]; break;
        case Labels: cb.label = @"frame"; [cb pushDebugGroup:@"pass"]; [cb popDebugGroup]; break;
        default: break;
    }

    // The pass that loads the copy.
    KEPT id<MTLTexture> small = c == SmallerColour ? [self texture:MTLPixelFormatR32Float usage:all from:dev with:^(MTLTextureDescriptor *d) { d.width = W / 2; }] : c1;
    KEPT id<MTLTexture> third = [self texture:MTLPixelFormatRG16Float usage:all from:dev with:nil], onto = c == ToView ? [b newTextureViewWithPixelFormat:zf] : b;
    p = pass(onto, MTLLoadActionLoad, c == LayeredPass ? @[] : c == NewPipeline ? @[ c0, c1, third ] : @[ c0, small ]);
    p.visibilityResultBuffer = vis;
    if (c == DepthOnly) p.stencilAttachment.texture = extra, p.stencilAttachment.loadAction = MTLLoadActionLoad;
    if (c == DepthOnly) p.depthAttachment.texture = extra;
    if (c == ClearedAfter) p.stencilAttachment.loadAction = MTLLoadActionClear;
    if (c == NotStored) p.stencilAttachment.storeAction = MTLStoreActionStore, p.depthAttachment.storeAction = MTLStoreActionUnknown;
    if (c == SmallerPass) p.renderTargetWidth = W - 40, p.renderTargetHeight = H - 40;
    if (c == LayeredPass) p.renderTargetArrayLength = 1;
    if (c == CountedPass) { p.sampleBufferAttachments[0].sampleBuffer = samples; p.sampleBufferAttachments[0].startOfVertexSampleIndex = 0; p.sampleBufferAttachments[0].endOfVertexSampleIndex = 1;
        p.sampleBufferAttachments[0].startOfFragmentSampleIndex = 2; p.sampleBufferAttachments[0].endOfFragmentSampleIndex = 3; }
    MTLLoadAction asked = p.depthAttachment.loadAction;
    id<MTLParallelRenderCommandEncoder> parallel = c == ParallelNext ? [cb parallelRenderCommandEncoderWithDescriptor:p] : nil;
    r = parallel ? [parallel renderCommandEncoder] : [cb renderCommandEncoderWithDescriptor:p];
    XCTAssertEqual(p.depthAttachment.loadAction, asked);
    if (c == NotStored) [r setDepthStoreAction:MTLStoreActionStore];
    if (c != LayeredPass && c != NewPipeline) {
        // First a draw with nothing set but its pipeline: it shows the state, and the textures, a new encoder has.
        float z = .4;
        [r setRenderPipelineState:twoFull];
        [r setVertexBytes:&z length:4 atIndex:0];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r setRenderPipelineState:two];
        [r setDepthStencilState:write];
        uint32_t n = seed * 13 + 5;
        [r setVertexBytes:&n length:4 atIndex:0];
        [r setVisibilityResultMode:MTLVisibilityResultModeCounting offset:8];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:12];  // the stencil reference as it was
        [r setStencilReferenceValue:n & 255];
        if (c == IndirectDraw) {
            id<MTLBuffer> args = [dev newBufferWithBytes:(uint32_t[]){15, 1, 3, 0} length:16 options:0];
            [keep addObject:args];
            [r drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:args indirectBufferOffset:0];
        } else if (c == IndirectCommands) {
            MTLIndirectCommandBufferDescriptor *d = [MTLIndirectCommandBufferDescriptor new];
            d.commandTypes = MTLIndirectCommandTypeDraw; d.inheritBuffers = YES; d.inheritPipelineState = YES;
            id<MTLIndirectCommandBuffer> icb = [dev newIndirectCommandBufferWithDescriptor:d maxCommandCount:1 options:0];
            [keep addObject:icb];
            [[icb indirectRenderCommandAtIndex:0] drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:15 instanceCount:1 baseInstance:0];
            [r setRenderPipelineState:indirect];
            [r executeCommandsInBuffer:icb withRange:NSMakeRange(0, 1)];
        } else [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:15];
    }
    [r endEncoding];
    [parallel endEncoding];

    // Everything, read back.
    e = [cb blitCommandEncoder];
    NSUInteger at = 0;
    id<MTLTexture> depths[] = {a, b, extra};
    for (int i = 0; i < 3; i++) {
        [e copyFromTexture:depths[i] sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:whole toBuffer:out destinationOffset:at destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4 options:MTLBlitOptionDepthFromDepthStencil];
        at += W * H * 4;
        [e copyFromTexture:depths[i] sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:whole toBuffer:out destinationOffset:at destinationBytesPerRow:W destinationBytesPerImage:W * H options:MTLBlitOptionStencilFromDepthStencil];
        at += W * H;
    }
    at = W * H * 16;
    [e copyFromTexture:c0 sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:whole toBuffer:out destinationOffset:at destinationBytesPerRow:W * 8 destinationBytesPerImage:W * H * 8];
    [e endEncoding];
    KEPT id<MTLBuffer> second = [dev newBufferWithLength:W * H * 4 options:0];
    e = [cb blitCommandEncoder];
    [e copyFromTexture:c1 sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:whole toBuffer:second destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    XCTAssertEqual(cb.status, MTLCommandBufferStatusCompleted, @"case %d: %@", c, cb.error);
    if (c == HandlerNext) XCTAssertTrue(handled);
    if (c == SignalNext) XCTAssertEqual(event.signaledValue, 3u);
    return @[ [NSData dataWithBytes:out.contents length:out.length], [NSData dataWithBytes:vis.contents length:vis.length], [NSData dataWithBytes:buf.contents length:buf.length],
              [NSData dataWithBytes:second.contents length:second.length] ];
}

// The frame with it on and off: the same bits. Returns the way its copy went.
- (int)compare:(Case)c seed:(uint32_t)seed {
    atomic_store(&spdd_on, 0);
    NSArray *off = [self frame:c seed:seed];
    uint32_t before[SPDD_WAYS];
    for (int i = 0; i < SPDD_WAYS; i++) before[i] = atomic_load(&spdd_count[i]);
    atomic_store(&spdd_on, 1);
    NSArray *on = [self frame:c seed:seed];
    atomic_store(&spdd_on, 0);
    static const char *const what[] = {"depth, stencil, or colour", "visibility results", "buffer", "second colour"};
    for (NSUInteger i = 0; i < off.count; i++) XCTAssertEqualObjects(off[i], on[i], @"case %d, seed %u: %s", c, seed, what[i]);
    int way = -1, n = 0;
    for (int i = 0; i < SPDD_WAYS; i++) if (atomic_load(&spdd_count[i]) != before[i]) way = i, n += atomic_load(&spdd_count[i]) - before[i];
    XCTAssertLessThanOrEqual(n, 1 + (c == SecondCopy || c == BlitNext), @"case %d", c);
    return way;
}

- (void)warm {  // the pipeline for the pass's formats is made off the thread
    for (int i = 0; i < 400 && [self compare:Plain seed:1] != SPDD_TAKEN; i++) usleep(5000);
}

- (void)testEveryWayGivesTheSameBits {
    [self start:"1"];
    [self warm];
    for (kind = 0; kind < Kinds; kind++) for (int c = 0; c < Cases; c++) {
        if ((c == CountedPass || c == CountedBlit) && !samples) continue;
        for (uint32_t seed = 1; seed < 4; seed++) {
            if (c == NewPipeline && (kind || seed > 1)) break;
            int way = [self compare:c seed:seed];
            if (c == SecondCopy || c == BlitNext) continue;  // two copies, two ways: the bits say it
            // Metal's validation asks a command buffer that retains nothing about each object that goes.
            if (c == Dropped && kind && way == SPDD_BUFFER_CALL && !strcmp(atomic_load(&spdd_last[way]), "testObjectReferenced:wasInternallyRetained:")) continue;
            XCTAssertEqual(way, expected[c], @"kind %d, case %d went \"%s\" (%s)", kind, c, way < 0 ? "nowhere" : spdd_ways[way], way < 0 ? "" : atomic_load(&spdd_last[way]) ?: "");
        }
    }
}

- (void)testRandomFrames {
    [self start:"1"];
    [self warm];
    uint32_t taken = atomic_load(&spdd_count[SPDD_TAKEN]);
    for (uint32_t i = 0; i < 300; i++) @autoreleasepool {
        Case c = i % 3 ? Plain : (i * 7919u >> 2) % Dropped;
        if (((c == CountedPass || c == CountedBlit) && !samples)) c = Plain;
        kind = i / 3 % Kinds;
        [self compare:c seed:100 + i];
    }
    XCTAssertGreaterThan(atomic_load(&spdd_count[SPDD_TAKEN]) - taken, 200u);
}

// The bits the self-check lets through are the bits there are: it has to be able to fail.
- (void)testCheckSeesWrongBits {
    [self start:"1"];
    XCTAssertTrue(spdd_check());
    id<MTLFunction> right = spdd_fragment;
    NSString *wrong = [spdd_source stringByReplacingOccurrencesOfString:@"o.d = d.read(uint2(p.xy));" withString:@"o.d = d.read(uint2(p.xy)) * 1.0000001;"];
    spdd_fragment = [[dev newLibraryWithSource:wrong options:nil error:NULL] newFunctionWithName:@"f"];
    XCTAssertFalse(spdd_check());
    wrong = [spdd_source stringByReplacingOccurrencesOfString:@"o.s = s.read(uint2(p.xy)).x;" withString:@"o.s = s.read(uint2(p.xy)).x & 127;"];
    spdd_fragment = [[dev newLibraryWithSource:wrong options:nil error:NULL] newFunctionWithName:@"f"];
    XCTAssertFalse(spdd_check());
    spdd_fragment = right;
}

- (void)testFollowsValues {
    XCTAssertTrue(spdd_fine(0) && spdd_fine(1) && spdd_fine(.3));
    XCTAssertFalse(spdd_fine(-0.0) || spdd_fine(NAN) || spdd_fine(1.5) || spdd_fine(-1) || spdd_fine(INFINITY) || spdd_fine(1.0000001));
    id<MTLTexture> t = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:MTLTextureUsageRenderTarget from:dev with:nil];
    MTLRenderPassDescriptor *p = pass(t, MTLLoadActionClear, @[]);
    spdd_note_pass(p);
    XCTAssertEqual(spdd_from(t), SPDD_GOOD);
    p.depthAttachment.loadAction = MTLLoadActionDontCare;
    spdd_note_pass(p);
    XCTAssertEqual(spdd_from(t), SPDD_UNKNOWN);
    p.depthAttachment.loadAction = MTLLoadActionClear;
    spdd_note_pass(p);
    XCTAssertEqual(spdd_from(t), SPDD_GOOD);
    p.depthAttachment.clearDepth = 2;
    spdd_note_pass(p);
    p.depthAttachment.clearDepth = 0;
    spdd_note_pass(p);
    XCTAssertEqual(spdd_from(t), SPDD_BAD, @"for good: the order on the GPU isn't the order here");
}

// What drawing can leave in a depth texture is what the draw gives back: no -0, and nothing outside 0 to 1.
- (void)testDrawnDepthStaysInRange {
    XCTSkipUnless([dev supportsFamily:MTLGPUFamilyApple7], @"no Apple GPU here");
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    id<MTLLibrary> lib = [dev newLibraryWithSource:source options:nil error:NULL];
    d.vertexFunction = [lib newFunctionWithName:@"full"];
    d.depthAttachmentPixelFormat = d.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    id<MTLRenderPipelineState> full = [dev newRenderPipelineStateWithDescriptor:d error:NULL];
    MTLDepthStencilDescriptor *s = [MTLDepthStencilDescriptor new];
    s.depthWriteEnabled = YES;
    id<MTLDepthStencilState> always = [dev newDepthStencilStateWithDescriptor:s];
    id<MTLTexture> t = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:MTLTextureUsageRenderTarget from:dev with:nil];
    id<MTLBuffer> out = [dev newBufferWithLength:W * H * 4 options:0];
    float zs[] = {-0.f, 0, -1, -1e-40f, 1e-40f, .5, 1, 1.5, 1e30f, NAN};
    float bias[] = {0, -1e6f, 1e6f};
    for (int i = 0; i < 10; i++) for (int k = 0; k < 3; k++) for (int back = 0; back < 2; back++) @autoreleasepool {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:pass(t, MTLLoadActionClear, @[])];
        [r setRenderPipelineState:full]; [r setDepthStencilState:always];
        [r setDepthClipMode:MTLDepthClipModeClamp]; [r setDepthBias:bias[k] slopeScale:0 clamp:0];
        [r setViewport:back ? (MTLViewport){0, 0, W, H, 1, 0} : (MTLViewport){0, 0, W, H, 0, 1}];
        [r setVertexBytes:&zs[i] length:4 atIndex:0];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r endEncoding];
        id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
        [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4
                   options:MTLBlitOptionDepthFromDepthStencil];
        [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
        uint32_t *g = out.contents, worst = 0;
        for (int j = 0; j < W * H; j++) worst = MAX(worst, g[j]);
        XCTAssertLessThanOrEqual(worst, 0x3f800000u, @"z %g, bias %g", zs[i], bias[k]);
    }
}

- (void)testManyThreads {
    [self start:"1"];
    [self warm];
    NSData *want[4];
    atomic_store(&spdd_on, 0);
    for (int i = 0; i < 4; i++) want[i] = [self frame:Plain seed:50 + i][0];
    atomic_store(&spdd_on, 1);
    NSData *__strong *w = want;
    for (kind = 0; kind < Kinds; kind++) dispatch_apply(64, dispatch_get_global_queue(0, 0), ^(size_t i) { @autoreleasepool {
        NSArray *g = [self frame:i % 5 ? Plain : (Case)(ColourAfter + i / 5 % 8) seed:50 + i % 4];
        if (i % 5) XCTAssertEqualObjects(g[0], w[i % 4]);
    } });
}

// ---- a frame of the captured game's shape

// What the GPU dump says of the frame with the copy, with our own draws: its size, formats, usage bits, actions, and order,
// in two command buffers, twice over with the same textures. by: the copies' method. All that's left, and how many were drawn.
- (NSData *)gameFrames:(BOOL)on by:(SEL)by drawn:(uint32_t *)drawn {
    enum { GW = 1902, GH = 1338, N = GW * GH };
    void (^big)(MTLTextureDescriptor *) = ^(MTLTextureDescriptor *d) { d.width = GW, d.height = GH; };
    MTLPixelFormat zf = MTLPixelFormatDepth32Float_Stencil8, f16 = MTLPixelFormatRGBA16Float;
    KEPT id<MTLTexture> scene = [self texture:f16 usage:7 from:dev with:big], sceneCopy = [self texture:f16 usage:5 from:dev with:big];
    KEPT id<MTLTexture> z = [self texture:zf usage:0x15 from:dev with:big], zCopy = [self texture:zf usage:4 from:dev with:big];
    KEPT NSMutableArray<id<MTLTexture>> *g = [NSMutableArray array];
    for (int i = 0; i < 4; i++) [g addObject:[self texture:i ? f16 : MTLPixelFormatR32Float usage:5 from:dev with:big]];
    KEPT id<MTLBuffer> constants = [dev newBufferWithLength:4096 options:0], other = [dev newBufferWithLength:4096 options:0], vis = [dev newBufferWithLength:64 options:0];
    KEPT id<MTLBuffer> sums = [dev newBufferWithLength:GW * 16 options:0], out = [dev newBufferWithLength:N * 98 options:0];
    memset(constants.contents, 7, 4096);
    uint32_t before = atomic_load(&spdd_count[SPDD_TAKEN]);
    atomic_store(&spdd_on, on);
    void (^draws)(id<MTLRenderCommandEncoder>, id, uint32_t, int, int) = ^(id<MTLRenderCommandEncoder> r, id pipe, uint32_t seed, int n, int vertices) {
        [r setRenderPipelineState:pipe];
        [r setDepthStencilState:self->write];
        for (int i = 0; i < n; i++) {
            uint32_t k = seed + i;
            [r setStencilReferenceValue:k * 37 & 255];
            [r setVertexBytes:&k length:4 atIndex:0];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:vertices];
        }
        [r endEncoding];
    };
    id<MTLCommandBuffer> cb;
    for (uint32_t frame = 0; frame < 2; frame++) @autoreleasepool {
        cb = buffer(queue, kind);
        MTLRenderPassDescriptor *p = pass(z, MTLLoadActionClear, @[ scene ]);
        p.colorAttachments[0].loadAction = MTLLoadActionClear;
        p.depthAttachment.clearDepth = 0;
        draws([cb renderCommandEncoderWithDescriptor:p], one, frame * 100, 40, 12);
        [cb commit];
        cb = buffer(queue, kind);
        draws([cb renderCommandEncoderWithDescriptor:pass(z, MTLLoadActionLoad, @[ scene ])], one, frame * 100 + 50, 20, 9);
        id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
        for (int i = 0; i < 2; i++) {
            id<MTLTexture> from = i ? z : scene, to = i ? zCopy : sceneCopy;
            if (by == @selector(copyFromTexture:toTexture:)) [e copyFromTexture:from toTexture:to];
            else [e copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(GW, GH, 1) toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        [e copyFromBuffer:constants sourceOffset:256 toBuffer:other destinationOffset:512 size:464];
        [e endEncoding];
        p = pass(zCopy, MTLLoadActionLoad, g);
        p.colorAttachments[0].loadAction = MTLLoadActionClear;
        p.visibilityResultBuffer = vis;
        id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:p];
        [r setVisibilityResultMode:MTLVisibilityResultModeCounting offset:frame * 8];
        draws(r, four, frame * 100 + 80, 8, 6);
        id<MTLComputeCommandEncoder> k = [cb computeCommandEncoder];
        [k setComputePipelineState:sum];
        [k setTexture:sceneCopy atIndex:0]; [k setTexture:g[0] atIndex:1]; [k setBuffer:sums offset:0 atIndex:0];
        [k dispatchThreads:MTLSizeMake(GW, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [k endEncoding];
        draws([cb renderCommandEncoderWithDescriptor:pass(z, MTLLoadActionLoad, @[ scene ])], one, frame * 100 + 90, 2, 6);
        [cb commit];
    }
    atomic_store(&spdd_on, 0);
    cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
    __block NSUInteger at = 0;
    void (^read)(id<MTLTexture>, int, MTLBlitOption) = ^(id<MTLTexture> t, int bytes, MTLBlitOption o) {
        [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(GW, GH, 1) toBuffer:out destinationOffset:at destinationBytesPerRow:GW * bytes
            destinationBytesPerImage:N * bytes options:o];
        at += (N * bytes + 255) & ~255;
    };
    for (id<MTLTexture> t in @[ z, zCopy ]) { read(t, 4, MTLBlitOptionDepthFromDepthStencil); read(t, 1, MTLBlitOptionStencilFromDepthStencil); }
    for (id<MTLTexture> t in [g arrayByAddingObjectsFromArray:@[ scene, sceneCopy ]]) read(t, t.pixelFormat == f16 ? 8 : 4, 0);
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    XCTAssertEqual(cb.status, MTLCommandBufferStatusCompleted, @"%@", cb.error);
    *drawn = atomic_load(&spdd_count[SPDD_TAKEN]) - before;
    NSMutableData *all = [NSMutableData dataWithBytes:out.contents length:at];
    for (id<MTLBuffer> b in @[ other, vis, sums ]) [all appendBytes:b.contents length:b.length];
    return all;
}
- (void)testTheGamesFrame {
    [self start:"1"];
    SEL ways[] = {@selector(copyFromTexture:toTexture:), @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:)};
    uint32_t drawn = 0;
    for (int i = 0; i < 400 && !drawn; i++) @autoreleasepool { [self gameFrames:YES by:ways[0] drawn:&drawn]; }  // its pipeline's made
    for (kind = 0; kind < Kinds; kind++) for (int w = 0; w < 2; w++) @autoreleasepool {
        NSData *off = [self gameFrames:NO by:ways[w] drawn:&drawn];
        XCTAssertEqual(drawn, 0u);
        NSData *on = [self gameFrames:YES by:ways[w] drawn:&drawn];
        XCTAssertEqual(drawn, 2u, @"kind %d, way %d: %@", kind, w, spdd_counts((uint32_t[SPDD_WAYS]){0}));
        XCTAssertTrue([off isEqualToData:on], @"kind %d, way %d", kind, w);
        const uint64_t *seen = (const uint64_t *)((const char *)on.bytes + on.length - 1902 * 16 - 64);
        XCTAssertTrue(seen[0] && seen[1], @"the pass's draws pass the depth test somewhere");
    }
}

// ---- how long what's ours lives

static NSPointerArray *views;  // weakly, every view made
static id (*view_o)(id, SEL, MTLPixelFormat) NS_RETURNS_RETAINED;
NS_RETURNS_RETAINED static id view_made(id self, SEL _cmd, MTLPixelFormat f) {
    id v = view_o(self, _cmd, f);
    @synchronized (NSProcessInfo.processInfo) { [views addPointer:(__bridge void *)v]; }
    return v;
}
static int views_alive(void) {
    @autoreleasepool { @synchronized (NSProcessInfo.processInfo) { return (int)views.allObjects.count; } }
}
- (void)countViews {
    views = [NSPointerArray weakObjectsPointerArray];
    KEPT id<MTLTexture> t = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:0x15 from:dev with:nil];
    Method m = class_getInstanceMethod(object_getClass(t), @selector(newTextureViewWithPixelFormat:));
    view_o = (void *)method_getImplementation(m);
    remember(m, (IMP *)&view_o);
    method_setImplementation(m, (IMP)view_made);
}

// A copy drawn, in a command buffer that waits for the event (if any). What the client has of it goes in mine; out gets the depth.
- (id<MTLCommandBuffer>)drawn:(uint32_t)seed after:(id<MTLSharedEvent>)event mine:(NSMutableArray *)mine out:(id<MTLBuffer>)out {
    id<MTLTexture> a = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:0x15 from:dev with:nil], b = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:4 from:dev with:nil];
    [mine addObjectsFromArray:@[ a, b ]];
    id<MTLCommandBuffer> cb = buffer(queue, kind);
    if (event) [cb encodeWaitForEvent:event value:1];
    id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:pass(a, MTLLoadActionClear, @[])];
    [r setRenderPipelineState:into];
    [r setDepthStencilState:write];
    [r setVertexBytes:&seed length:4 atIndex:0];
    [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:30];
    [r endEncoding];
    id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
    [e copyFromTexture:a toTexture:b];
    [e endEncoding];
    [[cb renderCommandEncoderWithDescriptor:pass(b, MTLLoadActionLoad, @[])] endEncoding];
    e = [cb blitCommandEncoder];
    [e copyFromTexture:b sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4
               options:MTLBlitOptionDepthFromDepthStencil];
    [e endEncoding];
    return cb;
}
- (NSData *)startLifetimes:(id<MTLBuffer>)out {
    [self start:"1"];
    [self countViews];
    atomic_store(&spdd_on, 0);
    NSMutableArray *mine KEPT = [NSMutableArray array];
    id<MTLCommandBuffer> cb = [self drawn:5 after:nil mine:mine out:out];
    [cb commit]; [cb waitUntilCompleted];
    NSData *want = [NSData dataWithBytes:out.contents length:out.length];
    atomic_store(&spdd_on, 1);
    for (int i = 0; i < 400 && !atomic_load(&spdd_count[SPDD_TAKEN]); i++) @autoreleasepool {
        NSMutableArray *m KEPT = [NSMutableArray array];
        cb = [self drawn:5 after:nil mine:m out:out];
        [cb commit]; [cb waitUntilCompleted];
        usleep(5000);
    }
    XCTAssertGreaterThan(atomic_load(&spdd_count[SPDD_TAKEN]), 0u);
    return want;
}
static BOOL soon(BOOL (^so)(void)) {
    for (int i = 0; i < 1000 && !so(); i++) usleep(1000);
    return so();
}

// The view lives while the GPU may read it, and no longer: not even when the client keeps the command buffer. The client lets
// go of its textures as early as it may with a real copy: right after the commit if the command buffer retains them, else
// as it completes, in a handler of its own that's called before ours or after.
- (void)testViewLivesUntilTheGPUIsDone {
    KEPT id<MTLBuffer> out = [dev newBufferWithLength:W * H * 4 options:0];
    NSData *want = [self startLifetimes:out];
    for (kind = 0; kind < Kinds; kind++) for (int first = 0; first < 2; first++) for (int i = 0; i < 5; i++) {
        XCTAssertTrue(soon(^{ return (BOOL)(views_alive() == 0); }), @"kind %d: %d left", kind, views_alive());
        id<MTLSharedEvent> event = [dev newSharedEvent];
        __weak id source;
        id<MTLCommandBuffer> cb;
        NSMutableArray *mine = [NSMutableArray array];
        @autoreleasepool {
            uint32_t before = atomic_load(&spdd_count[SPDD_TAKEN]);
            cb = [self drawn:5 after:event mine:mine out:out];
            XCTAssertEqual(atomic_load(&spdd_count[SPDD_TAKEN]), before + 1);
            source = mine[0];
            if (kind != Retains) [cb addCompletedHandler:^(id<MTLCommandBuffer> x) { [mine removeAllObjects]; }];
            memset(out.contents, 0, out.length);
            [cb commit];
            if (kind == Retains) [mine removeAllObjects];
        }
        usleep(2000);
        XCTAssertEqual(views_alive(), 1, @"kind %d: the view is gone before the GPU has run", kind);
        XCTAssertNotNil(source);
        event.signaledValue = 1;
        [cb waitUntilCompleted];
        XCTAssertEqual(cb.status, MTLCommandBufferStatusCompleted, @"%@", cb.error);
        XCTAssertEqual(memcmp(out.contents, want.bytes, want.length), 0);
        XCTAssertTrue(soon(^{ return (BOOL)(views_alive() == 0); }), @"kind %d: the view outlives the GPU's work, with the command buffer", kind);
        XCTAssertTrue(soon(^{ return (BOOL)(source == nil); }), @"kind %d: and so does the client's texture", kind);
        XCTAssertNotNil(cb);
    }
}

// Thousands of frames, three on the GPU at a time, and command buffers never committed: nothing's left of any.
- (void)testNothingIsLeftOfThousands {
    KEPT id<MTLBuffer> out = [dev newBufferWithLength:W * H * 4 options:0];
    NSData *want = [self startLifetimes:out];
    NSUInteger size = 0;
    for (kind = 0; kind < Kinds; kind++) {
        dispatch_semaphore_t room = dispatch_semaphore_create(3);
        for (int i = 0; i < 1500; i++) @autoreleasepool {
            NSMutableArray *mine = [NSMutableArray array];
            BOOL dropped = i % 10 == 9;
            if (!dropped) dispatch_semaphore_wait(room, DISPATCH_TIME_FOREVER);
            id<MTLCommandBuffer> cb = [self drawn:5 after:nil mine:mine out:out];
            if (dropped) continue;
            [cb addCompletedHandler:^(id<MTLCommandBuffer> x) {
                XCTAssertEqual(x.status, MTLCommandBufferStatusCompleted, @"%@", x.error);
                [mine removeAllObjects];
                dispatch_semaphore_signal(room);
            }];
            [cb commit];
            if (i == 100 && !size) { [cb waitUntilCompleted]; size = dev.currentAllocatedSize; }
        }
        for (int i = 0; i < 3; i++) dispatch_semaphore_wait(room, DISPATCH_TIME_FOREVER);
        for (int i = 0; i < 3; i++) dispatch_semaphore_signal(room);
        XCTAssertTrue(soon(^{ return (BOOL)(views_alive() == 0); }), @"kind %d: %d views left", kind, views_alive());
        XCTAssertEqual(memcmp(out.contents, want.bytes, want.length), 0);
    }
    XCTAssertGreaterThan(atomic_load(&spdd_count[SPDD_TAKEN]), 4400u);
    XCTAssertLessThan(dev.currentAllocatedSize, size + (16 << 20));
}

// Command buffers thrown away with a copy held, and one that fails to be made anything of, leave nothing behind.
- (void)testNothingLeaks {
    [self start:"1"];
    [self warm];
    atomic_store(&spdd_on, 1);
    __weak id<MTLTexture> gone;
    @autoreleasepool {
        id<MTLTexture> a = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:0x15 from:dev with:nil], b = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:4 from:dev with:nil];
        gone = a;
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        [[cb renderCommandEncoderWithDescriptor:pass(a, MTLLoadActionClear, @[])] endEncoding];
        id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
        [e copyFromTexture:a toTexture:b];
        XCTAssertTrue(strstr(object_getClassName(e), "SPDDHeld_") != NULL);
        XCTAssertFalse([e isKindOfClass:NSString.class]);
        [e endEncoding];
        XCTAssertTrue(strstr(object_getClassName(cb), "SPDDHeld_") != NULL);
        XCTAssertFalse(strstr(object_getClassName(e), "SPDDHeld_") != NULL);
    }
    XCTAssertNil(gone);
    [self compare:Plain seed:3];
}

// Memory going, as a warning would have it: resources are made purgeable and taken between frames, and pressure's put on.
- (void)testMemoryPressure {
    [self start:"1"];
    [self warm];
    NSMutableArray *big = [NSMutableArray array];
    for (int i = 0; i < 12; i++) @autoreleasepool {
        id<MTLBuffer> x = [dev newBufferWithLength:64 << 20 options:0];
        memset(x.contents, i, x.length);
        [x setPurgeableState:i % 2 ? MTLPurgeableStateVolatile : MTLPurgeableStateNonVolatile];
        [big addObject:x];
        if (i > 4) { [big[i - 4] setPurgeableState:MTLPurgeableStateEmpty]; }
        XCTAssertEqual([self compare:Plain seed:i], SPDD_TAKEN);
    }
}

// The background gate and the hover strip hook the same class later, and the gate may keep a commit or drop it.
static void (*late_commit_o)(id, SEL);
static BOOL dropping;
static int late;
static void late_commit(id self, SEL _cmd) {
    late++;
    XCTAssertFalse(strstr(object_getClassName(self), "SPDDHeld_") != NULL);
    XCTAssertEqual([(id<MTLCommandBuffer>)self status], MTLCommandBufferStatusNotEnqueued);
    if (!dropping) late_commit_o(self, _cmd);
}
- (void)testBackgroundGate {
    [self start:"1"];
    [self warm];
    Method m = class_getInstanceMethod(object_getClass([queue commandBuffer]), @selector(commit));
    late_commit_o = (void *)method_setImplementation(m, (IMP)late_commit);
    for (uint32_t i = 0; i < 6; i++) [self compare:i % 2 ? CommitNext : Plain seed:i];
    XCTAssertGreaterThan(late, 12);
    // Dropped mid-frame, with the copy held: nothing reaches the GPU, and the next frame is as it was.
    dropping = YES;
    atomic_store(&spdd_on, 1);
    @autoreleasepool {
        id<MTLTexture> a = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:0x15 from:dev with:nil], b = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:4 from:dev with:nil];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        [[cb renderCommandEncoderWithDescriptor:pass(a, MTLLoadActionClear, @[])] endEncoding];
        id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
        [e copyFromTexture:a toTexture:b];
        [e endEncoding];
        [cb commit];
        XCTAssertEqual(cb.status, MTLCommandBufferStatusNotEnqueued);
    }
    dropping = NO;
    XCTAssertEqual([self compare:Plain seed:9], SPDD_TAKEN);
    method_setImplementation(m, (IMP)late_commit_o);
}

// sphover.m hooks the presents after this has hooked its calls, and reads the drawable's last rows in the client's command
// buffer just before one: every 4th frame, or every frame after a touch, with a pass on the drawable or, as here too, a blit.
enum { ROWS = 3, SIDE = 64 };
static void (*strip_o)(id, SEL, id);
static id<MTLBuffer> strip_rows;
static int strip_now, strip_reads;  // strip_now: 0 none, 1 a blit, 2 a pass, then the blit
static void strip_present(id self, SEL _cmd, id<CAMetalDrawable> d) {
    XCTAssertFalse(strstr(object_getClassName(self), "SPDDHeld_") != NULL);
    id<MTLCommandBuffer> cb = self;
    if (strip_now == 2) {
        MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
        p.colorAttachments[0].texture = d.texture;
        p.colorAttachments[0].loadAction = MTLLoadActionLoad;
        p.colorAttachments[0].storeAction = MTLStoreActionStore;
        [[cb renderCommandEncoderWithDescriptor:p] endEncoding];
    }
    if (strip_now) {
        id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
        [e copyFromTexture:d.texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, SIDE - ROWS, 0) sourceSize:MTLSizeMake(SIDE, ROWS, 1) toBuffer:strip_rows destinationOffset:0
            destinationBytesPerRow:SIDE * 4 destinationBytesPerImage:SIDE * 4 * ROWS];
        [e endEncoding];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> x) { strip_reads++; }];
    }
    strip_o(self, _cmd, d);
}
- (void)testNextToTheStripsRead {
    [self start:"1"];
    [self warm];
    Method m = class_getInstanceMethod(object_getClass([queue commandBuffer]), @selector(presentDrawable:));
    strip_o = (void *)method_getImplementation(m);
    remember(m, (IMP *)&strip_o);
    method_setImplementation(m, (IMP)strip_present);
    XCTAssertTrue(soon(^{ return (BOOL)(spdd_pipe((spdd_key){{0}}) != nil); }));  // these passes have no colour
    strip_rows = [dev newBufferWithLength:SIDE * 4 * ROWS options:0];
    strip_reads = 0;
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.device = dev, layer.drawableSize = CGSizeMake(SIDE, SIDE), layer.framebufferOnly = NO;
    KEPT id<MTLBuffer> out = [dev newBufferWithLength:W * H * 4 options:0];
    enum { SameBuffer, BesideBlit, BesideBuffer, Places };
    int reads = 0;
    for (kind = 0; kind < Kinds; kind++) for (int place = 0; place < Places; place++) {
        NSData *want;
        // Off, then on: idle, when the strip is read every 4th frame, then just touched, when it's every one.
        for (int i = 0; i < 17; i++) @autoreleasepool {
            KEPT id<MTLTexture> a = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:0x15 from:dev with:nil], b = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:4 from:dev with:nil];
            KEPT id<CAMetalDrawable> d = [layer nextDrawable];
            XCTAssertNotNil(d);
            strip_now = i <= 8 && i % 4 ? 0 : 1 + i / 4 % 2;
            reads += strip_now != 0;
            atomic_store(&spdd_on, i > 0);
            uint32_t drawn = atomic_load(&spdd_count[SPDD_TAKEN]), let_go = atomic_load(&spdd_count[SPDD_BUFFER_CALL]), seed = 77;
            id<MTLCommandBuffer> cb = buffer(queue, kind), shown = place == SameBuffer ? cb : buffer(queue, kind);
            id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:pass(a, MTLLoadActionClear, @[])];
            [r setRenderPipelineState:into]; [r setDepthStencilState:write];
            [r setVertexBytes:&seed length:4 atIndex:0];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:30];
            [r endEncoding];
            MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
            p.colorAttachments[0].texture = d.texture;
            p.colorAttachments[0].loadAction = MTLLoadActionClear;
            p.colorAttachments[0].storeAction = MTLStoreActionStore;
            p.colorAttachments[0].clearColor = MTLClearColorMake(i / 255., 1, 0, 1);
            [[shown renderCommandEncoderWithDescriptor:p] endEncoding];
            id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
            [e copyFromTexture:a toTexture:b];
            if (place != BesideBlit) [e endEncoding];
            [shown presentDrawable:d];  // with the copy held
            if (place == BesideBlit) [e endEncoding];
            [[cb renderCommandEncoderWithDescriptor:pass(b, MTLLoadActionLoad, @[])] endEncoding];
            e = [cb blitCommandEncoder];
            [e copyFromTexture:b sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:W * 4
                destinationBytesPerImage:W * H * 4 options:MTLBlitOptionDepthFromDepthStencil];
            [e endEncoding];
            if (shown != cb) { [shown commit]; [shown waitUntilCompleted]; XCTAssertEqual(shown.status, MTLCommandBufferStatusCompleted, @"%@", shown.error); }
            [cb commit]; [cb waitUntilCompleted];
            XCTAssertEqual(cb.status, MTLCommandBufferStatusCompleted, @"%@", cb.error);
            if (i) {
                XCTAssertEqual(memcmp(out.contents, want.bytes, want.length), 0, @"kind %d, place %d, frame %d", kind, place, i);
                XCTAssertEqual(atomic_load(&spdd_count[SPDD_TAKEN]) - drawn, place != SameBuffer);
                XCTAssertEqual(atomic_load(&spdd_count[SPDD_BUFFER_CALL]) - let_go, place == SameBuffer);
            } else want = [NSData dataWithBytes:out.contents length:out.length];
            const uint8_t *px = strip_rows.contents;  // BGRA
            if (strip_now) for (int k = 0; k < SIDE * ROWS; k++) if (px[k * 4 + 2] != i || px[k * 4 + 1] != 255) { XCTFail(@"the strip of frame %d has %d", i, px[k * 4 + 2]); break; }
        }
    }
    XCTAssertEqual(strip_reads, reads);
    strip_rows = nil;
}

// The dump writes down frames of these, with their times, while they're drawn both ways.
- (void)testWithTheGPUDump {
    for (int split = 0; split < 2; split++) {
        setenv("SP_GPU_DUMP", split ? "0.01,split" : "0.01", 1);
        spd_nasks = 0;
        spd_unhooked = 0;
        atomic_store(&spd_phase, SPD_IDLE);
        spd_d.number = 0;
        spd_install(dev);
        [self start:"1"];
        [self warm];
        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = dev;
        layer.drawableSize = CGSizeMake(64, 64);
        for (int i = 0; i < 3 * Cases; i++) @autoreleasepool {
            int c = i % Cases;
            if (samples || (c != CountedPass && c != CountedBlit)) [self compare:i % 2 ? Plain : c seed:40 + i];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<CAMetalDrawable> d = [layer nextDrawable];
            if (d) [cb presentDrawable:d];
            [cb commit];
            [cb waitUntilCompleted];
        }
        XCTAssertEqual([self compare:Plain seed:4], SPDD_TAKEN);
        atomic_store(&spd_phase, SPD_IDLE);
        for (BOOL busy = YES; busy; usleep(1000)) { os_unfair_lock_lock(&spd_lock); busy = spd_finishing; os_unfair_lock_unlock(&spd_lock); }
        NSString *all;
        @synchronized (NSProcessInfo.processInfo) { all = [said_by componentsJoinedByString:@"\n"]; }
        XCTAssertTrue([all containsString:@"dump 1 begin"], @"%@", all);
        XCTAssertTrue([all rangeOfString:@"render F\\S+ .*d0=T\\d+\\.0\\.0:f260:200x136:dontcare" options:NSRegularExpressionSearch].length > 0, @"the pass as it's drawn isn't in the dump");
        [self tearDown];
    }
}

- (void)testOffHooksNothing {
    Class cc = object_getClass([queue commandBuffer]);
    IMP was = class_getMethodImplementation(cc, @selector(renderCommandEncoderWithDescriptor:));
    setenv("SP_DEPTH_DRAW", "0", 1);
    spdd_install(dev);
    XCTAssertEqual(nundo, 0);
    XCTAssertTrue(was == class_getMethodImplementation(cc, @selector(renderCommandEncoderWithDescriptor:)));
    XCTAssertEqual(atomic_load(&spdd_ready), 0);
}

// What a player has: no switch set, the copy drawn, and nothing compared.
- (void)testOnByDefault {
    XCTSkipUnless([dev supportsFamily:MTLGPUFamilyApple7], @"no Apple GPU here");
    unsetenv("SP_DEPTH_DRAW");
    spdd_install(dev);
    XCTAssertGreaterThan(nundo, 0);
    XCTAssertTrue(soon(^{ return (BOOL)(atomic_load(&spdd_ready) == 1); }), @"%@", said_by);
    XCTAssertFalse(spdd_ab);
    [self warm];
    XCTAssertEqual([self compare:Plain seed:2], SPDD_TAKEN);
    const char *const asked[] = {NULL, "", "0", "off", "1", "ab"};
    const int means[] = {SPDD_ON, SPDD_OFF, SPDD_OFF, SPDD_OFF, SPDD_ON, SPDD_AB};
    for (int i = 0; i < 6; i++) XCTAssertEqual(spdd_asked(asked[i]), means[i], @"%s", asked[i] ?: "unset");
}

// A GPU without what the draw needs, and queues whose writes aren't seen: real copies only.
- (void)testGivesUp {
    [self start:"1"];
    [self warm];
    id q = [dev newMTL4CommandQueue];
    if (!q) return;
    XCTAssertEqual([self compare:Plain seed:2], SPDD_NOT_READY);
    XCTAssertTrue([[said_by lastObject] hasPrefix:@"off: "]);
}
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
    XCTAssertNotEqual(failing(ReadInBlit, MTLCommandBufferErrorPageFault), SPDD_TAKEN);
    XCTAssertEqual(failing(Plain, MTLCommandBufferErrorNotPermitted), SPDD_TAKEN);
    XCTAssertEqual([self compare:Plain seed:2], SPDD_TAKEN);
    XCTAssertEqual(failing(Plain, MTLCommandBufferErrorPageFault), SPDD_TAKEN);
    XCTAssertTrue(soon(^{ return (BOOL)(atomic_load(&spdd_ready) == -1); }));
    XCTAssertEqual([self compare:Plain seed:2], SPDD_NOT_READY);
    XCTAssertTrue([[said_by lastObject] hasPrefix:@"off: "], @"%@", said_by.lastObject);
}

- (void)testOlderGPU {
    SPDDOlderGPUDevice *older = [SPDDOlderGPUDevice new];
    older.real = dev;
    setenv("SP_DEPTH_DRAW", "1", 1);
    spdd_install((id<MTLDevice>)older);
    XCTAssertEqual(nundo, 0);
    XCTAssertEqual(atomic_load(&spdd_ready), -1);
}

// A session that draws nothing says so, and why, after a few hundred copies; one that draws says that, once.
- (void)testSaysWhetherAnythingIsDrawn {
    [self start:"ab"];
    [said_by removeAllObjects];
    for (int i = 0; i < SPDD_ENOUGH - 1; i++) spdd_did(SPDD_TEXTURE, "heap");
    spdd_tell();
    XCTAssertEqual(said_by.count, 0u);
    spdd_did(SPDD_BUFFER_CALL, "status");
    spdd_tell(); spdd_tell();
    XCTAssertEqualObjects(said_by, (@[ @"NOTHING IS DRAWN, so this session compares nothing: 200 copies, and why: kind of texture 199 (last heap), another call after the blit 1 (last status)" ]));
    spdd_did(SPDD_TAKEN, NULL);
    spdd_tell(); spdd_tell();
    XCTAssertEqual(said_by.count, 2u);
    XCTAssertEqualObjects(said_by.lastObject, @"copies are being drawn");
    [self tearDown];
    [self start:"1"];
    [said_by removeAllObjects];
    for (int i = 0; i <= SPDD_LOG; i++) spdd_frame();
    XCTAssertEqualObjects(said_by, (@[ @"copies in 1800 frames: none", @"NOTHING IS DRAWN yet: no copy of a depth texture in 1800 frames" ]));
}

- (void)testOnAndOffInTurn {
    [self start:"ab"];
    int arms[8];
    for (int i = 0; i < 8; i++) arms[i] = spdd_arm(i * SPDD_BLOCK);
    int want[8] = {1, 0, 0, 1, 1, 0, 0, 1};
    XCTAssertEqual(memcmp(arms, want, sizeof want), 0);
    [said_by removeAllObjects];
    for (int i = 0; i < 4 * SPDD_BLOCK + SPDD_LATE; i++) @autoreleasepool {
        XCTAssertEqual(atomic_load(&spdd_on), spdd_arm(i));
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> k = [cb computeCommandEncoder];
        [k setComputePipelineState:add]; [k setBuffer:[dev newBufferWithLength:4096 options:0] offset:0 atIndex:0];
        [k dispatchThreads:MTLSizeMake(1000, 1, 1) threadsPerThreadgroup:MTLSizeMake(20, 1, 1)];
        [k endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        spdd_frame();
    }
    XCTAssertEqual(said_by.count, 1u);
    XCTAssertTrue([said_by[0] containsString:@"frames 45 45 45 45"], @"%@", said_by[0]);
    XCTAssertFalse([said_by[0] containsString:@"on 0.000"], @"%@", said_by[0]);
}
@end

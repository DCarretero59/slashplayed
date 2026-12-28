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
    "kernel void add(device uint *a [[buffer(0)]], uint i [[thread_position_in_grid]]) { a[i] += i; }\n";

typedef NS_ENUM(int, Case) {
    Plain, Region, Slices, LaterBufferCopy, Labels, ColourAfter, SecondCopy, ReadInBlit, SourceWrittenInBlit, FenceInBlit, SignpostInBlit, ManyArguments,
    ComputeNext, BlitNext, CommitNext, SignalNext, HandlerNext, StatusNext, PresentNext, ParallelNext, OtherPassNext, DepthOnly, ClearedAfter, NotStored, CountedPass, CountedBlit,
    SmallerPass, SmallerColour, LayeredPass, NewPipeline, Unretained, Cropped, TwoMips, TwoLayers, Heap, HeapTo, Untracked, FromView, NoReadUsage, NegativeZero, TooBig, FromBuffer, NeverCleared,
    LoadLost, FromBadCopy, IndirectCommands, IndirectDraw, NextCommandBuffer, Dropped, Cases
};
static const int expected[Cases] = {
    [LaterBufferCopy] = SPDD_TAKEN, [ColourAfter] = SPDD_BLIT_CALL, [SecondCopy] = SPDD_BLIT_CALL, [ReadInBlit] = SPDD_BLIT_CALL, [SourceWrittenInBlit] = SPDD_BLIT_CALL,
    [FenceInBlit] = SPDD_BLIT_CALL, [SignpostInBlit] = SPDD_BLIT_CALL, [ManyArguments] = SPDD_BLIT_CALL, [ComputeNext] = SPDD_BUFFER_CALL, [BlitNext] = SPDD_BUFFER_CALL,
    [CommitNext] = SPDD_BUFFER_CALL, [SignalNext] = SPDD_BUFFER_CALL, [HandlerNext] = SPDD_BUFFER_CALL, [StatusNext] = SPDD_BUFFER_CALL, [PresentNext] = SPDD_BUFFER_CALL,
    [ParallelNext] = SPDD_BUFFER_CALL, [OtherPassNext] = SPDD_TARGET, [DepthOnly] = SPDD_TARGET, [ClearedAfter] = SPDD_ACTIONS, [NotStored] = SPDD_ACTIONS, [CountedPass] = SPDD_COUNTERS,
    [CountedBlit] = SPDD_BUFFER, [SmallerPass] = SPDD_SHAPE, [SmallerColour] = SPDD_SHAPE, [LayeredPass] = SPDD_SHAPE, [NewPipeline] = SPDD_NOT_READY, [Unretained] = SPDD_BUFFER,
    [Cropped] = SPDD_PART, [TwoMips] = SPDD_TEXTURE, [TwoLayers] = SPDD_TEXTURE, [Heap] = SPDD_TEXTURE, [HeapTo] = SPDD_TEXTURE, [Untracked] = SPDD_TEXTURE, [FromView] = SPDD_TEXTURE, [NoReadUsage] = SPDD_TEXTURE,
    [NegativeZero] = SPDD_VALUES, [TooBig] = SPDD_VALUES, [FromBuffer] = SPDD_VALUES, [NeverCleared] = SPDD_VALUES, [LoadLost] = SPDD_VALUES, [FromBadCopy] = SPDD_VALUES,
    [NextCommandBuffer] = SPDD_BUFFER_CALL, [Dropped] = -1,
};

@interface DepthDrawTests : XCTestCase @end
@implementation DepthDrawTests {
    id<MTLDevice> dev;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> into, one, cover, two, twoFull, indirect;
    id<MTLComputePipelineState> add;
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
    add = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"add"] error:&e];
    XCTAssertTrue(into && one && cover && two && twoFull && indirect && add, @"%@", e);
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
    unsetenv("SP_DEPTH_DRAW");
    unsetenv("SP_GPU_DUMP");
    while (nundo) { nundo--; method_setImplementation(undo[nundo].m, *undo[nundo].orig); *undo[nundo].orig = NULL; }
    atomic_store(&spdd_ready, 0);
    atomic_store(&spdd_on, 0);
    spdd_npipes = 0;
    for (int i = 0; i < SPDD_PIPES; i++) spdd_pipes[i].pipe = nil;
    for (int i = 0; i < SPDD_FRAMES; i++) { for (int k = 0; k < spdd_ring[i].n; k++) CFRelease(spdd_ring[i].cb[k]); spdd_ring[i].n = 0; }
    spdd_frames = 0;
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
    id<MTLTexture> a = [self texture:zf usage:c == NoReadUsage ? MTLTextureUsageRenderTarget : all from:source with:odd], b = [self texture:zf usage:MTLTextureUsageRenderTarget from:target with:odd];
    id<MTLTexture> c0 = [self texture:MTLPixelFormatRGBA16Float usage:all from:dev with:nil], c1 = [self texture:MTLPixelFormatR32Float usage:all from:dev with:nil];
    id<MTLTexture> copy0 = [self texture:MTLPixelFormatRGBA16Float usage:all from:dev with:nil], extra = [self texture:zf usage:all from:dev with:nil];
    id<MTLBuffer> buf = [dev newBufferWithLength:W * H * 8 options:0], vis = [dev newBufferWithLength:64 options:0], out = [dev newBufferWithLength:W * H * 32 options:0];
    for (int i = 0; i < W * H * 2; i++) ((uint32_t *)buf.contents)[i] = (uint32_t)i * 2654435761u >> 3 & 0x3f7fffff;
    id<MTLCommandBuffer> cb = c == Unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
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
        [r setDepthStencilState:[dev newDepthStencilStateWithDescriptor:s]];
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
    id<MTLTexture> from = c == FromView ? [a newTextureViewWithPixelFormat:zf] : a;
    if (c == Region || c == Cropped)
        [e copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:c == Cropped ? MTLSizeMake(W, H / 2, 1) : whole toTexture:b destinationSlice:0 destinationLevel:0 destinationOrigin:o];
    else if (c == Slices) [e copyFromTexture:from sourceSlice:0 sourceLevel:0 toTexture:b destinationSlice:0 destinationLevel:0 sliceCount:1 levelCount:1];
    else [e copyFromTexture:from toTexture:b];
    id<MTLFence> fence = [dev newFence];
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
        case Dropped: [e endEncoding]; cb = [queue commandBuffer]; last = cb; e = nil; break;
        default: break;
    }
    if (c == LaterBufferCopy || c == Plain) [e copyFromBuffer:buf sourceOffset:64 toBuffer:vis destinationOffset:32 size:16];
    [e endEncoding];

    id<MTLSharedEvent> event = [dev newSharedEvent];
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
        case CommitNext: [cb commit]; cb = [queue commandBuffer]; break;
        case NextCommandBuffer: { id<MTLCommandBuffer> before = cb; cb = [queue commandBuffer]; [before enqueue]; [before commit]; break; }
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
    id<MTLTexture> small = c == SmallerColour ? [self texture:MTLPixelFormatR32Float usage:all from:dev with:^(MTLTextureDescriptor *d) { d.width = W / 2; }] : c1;
    p = pass(b, MTLLoadActionLoad, c == LayeredPass ? @[] : c == NewPipeline ? @[ c0, c1, [self texture:MTLPixelFormatRG16Float usage:all from:dev with:nil] ] : @[ c0, small ]);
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
            [r drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:args indirectBufferOffset:0];
        } else if (c == IndirectCommands) {
            MTLIndirectCommandBufferDescriptor *d = [MTLIndirectCommandBufferDescriptor new];
            d.commandTypes = MTLIndirectCommandTypeDraw; d.inheritBuffers = YES; d.inheritPipelineState = YES;
            id<MTLIndirectCommandBuffer> icb = [dev newIndirectCommandBufferWithDescriptor:d maxCommandCount:1 options:0];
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
    id<MTLBuffer> second = [dev newBufferWithLength:W * H * 4 options:0];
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
    for (int c = 0; c < Cases; c++) {
        if ((c == CountedPass || c == CountedBlit) && !samples) continue;
        for (uint32_t seed = 1; seed < 4; seed++) {
            if (c == NewPipeline && seed > 1) break;
            int way = [self compare:c seed:seed];
            if (c == SecondCopy || c == BlitNext) continue;  // two copies, two ways: the bits say it
            XCTAssertEqual(way, expected[c], @"case %d went \"%s\"", c, way < 0 ? "nowhere" : spdd_ways[way]);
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
    dispatch_apply(64, dispatch_get_global_queue(0, 0), ^(size_t i) { @autoreleasepool {
        NSArray *g = [self frame:i % 5 ? Plain : (Case)(ColourAfter + i / 5 % 8) seed:50 + i % 4];
        if (i % 5) XCTAssertEqualObjects(g[0], w[i % 4]);
    } });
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
    unsetenv("SP_DEPTH_DRAW");
    spdd_install(dev);
    setenv("SP_DEPTH_DRAW", "0", 1);
    spdd_install(dev);
    XCTAssertEqual(nundo, 0);
    XCTAssertTrue(was == class_getMethodImplementation(cc, @selector(renderCommandEncoderWithDescriptor:)));
    XCTAssertEqual(atomic_load(&spdd_ready), 0);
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
static BOOL no_family(id self, SEL _cmd, NSInteger f) { return NO; }
- (void)testOlderGPU {
    Method m = class_getInstanceMethod(object_getClass(dev), @selector(supportsFamily:));
    IMP was = method_setImplementation(m, (IMP)no_family);
    setenv("SP_DEPTH_DRAW", "1", 1);
    spdd_install(dev);
    method_setImplementation(m, was);
    XCTAssertEqual(nundo, 0);
    XCTAssertEqual(atomic_load(&spdd_ready), -1);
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

// The frame dump (shims/metal/spgpudump.m) on this Mac's GPU: the same made-up frames with and without it must give
// the same pixels, through every kind of pass it has to copy a descriptor for, and what it prints must be what was drawn.
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <XCTest/XCTest.h>
#import <objc/runtime.h>

#define SPD_TEST
static NSMutableArray<NSString *> *lines;
static void spd_say(NSString *s) { @synchronized (NSProcessInfo.processInfo) { [lines addObject:s]; } }
static struct { Method m; IMP *orig; } hooked[256];
static int nhooked;
static int heat;  // ProcessInfo.thermalState, as the dump asks for it
static int spd_heat(void) { return heat; }
#define SPD_HOOKED(method, was) (hooked[nhooked].m = method, hooked[nhooked++].orig = was)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wcomma"
#pragma clang diagnostic ignored "-Wunused-function"
#include "../../../shims/metal/spgpudump.m"
#pragma clang diagnostic pop

static NSString *const source = @"#include <metal_stdlib>\n using namespace metal;\n"
    "struct V { float4 p [[position]]; float2 u; };\n"
    "struct L { float4 p [[position]]; float2 u; uint layer [[render_target_array_index]]; };\n"
    "vertex V vs(uint i [[vertex_id]], uint n [[instance_id]], constant float &t [[buffer(0)]]) { V v; float2 a[3] = {{-1,-1},{3,-1},{-1,3}}; float2 q = a[i] * (n ? .3 : 1) + n * .1 * sin(t);\n"
    "  v.p = float4(q, .5 + .1 * n, 1); v.u = a[i] * .5 + .5; return v; }\n"
    "vertex L vl(uint i [[vertex_id]], uint n [[instance_id]], constant float &t [[buffer(0)]]) { L v; float2 a[3] = {{-1,-1},{3,-1},{-1,3}}; v.p = float4(a[i], .5, 1); v.u = a[i] * .5 + .5; v.layer = n; return v; }\n"
    "fragment float4 fs(V v [[stage_in]], texture2d<float> x [[texture(0)]], constant float &t [[buffer(0)]]) { constexpr sampler s(filter::linear); return fract(x.sample(s, v.u) * .7 + float4(v.u, sin(t) * .5 + .5, .25)); }\n"
    "fragment void fw(V v [[stage_in]], device atomic_uint &n [[buffer(1)]]) { atomic_fetch_add_explicit(&n, 1, memory_order_relaxed); }\n"
    "struct In { float2 p [[attribute(0)]]; };\n"
    "vertex V vm(In i [[stage_in]], constant float &t [[buffer(1)]]) { V v; v.p = float4(i.p * t, .5, 1); v.u = i.p; return v; }\n"
    "kernel void ks(texture2d<float, access::read> a [[texture(0)]], texture2d<float, access::write> b [[texture(1)]], uint2 g [[thread_position_in_grid]]) { b.write(fract(a.read(g) * 1.3 + .1), g); }\n";

enum { W = 192, H = 128 };
// Stands in front of a Metal object that asks the device a question while it answers one, as Metal may.
@interface GpuDumpAsker : NSProxy { @public id real; id<MTLDevice> dev; int asked; BOOL held; }
@end
@implementation GpuDumpAsker
- (void)ask {
    if (os_unfair_lock_trylock(&spd_lock)) os_unfair_lock_unlock(&spd_lock);
    else held = YES;
    [dev supportsFamily:(MTLGPUFamily)(7000 + asked++)];  // a new question each time: an old one is let through early
}
- (NSUInteger)threadExecutionWidth { [self ask]; return [real threadExecutionWidth]; }
- (NSUInteger)currentAllocatedSize { [self ask]; return [(id<MTLDevice>)real currentAllocatedSize]; }
- (void)sampleTimestamps:(MTLTimestamp *)c gpuTimestamp:(MTLTimestamp *)g { [self ask]; [real sampleTimestamps:c gpuTimestamp:g]; }
- (NSMethodSignature *)methodSignatureForSelector:(SEL)s { return [real methodSignatureForSelector:s]; }
- (void)forwardInvocation:(NSInvocation *)i { [i invokeWithTarget:real]; }
@end

// Compute that shows each kind of binding in what it writes. big: a draw long enough to see what waits for it.
static NSString *const computeSource = @"#include <metal_stdlib>\n using namespace metal;\n"
    "struct V { float4 p [[position]]; };\n"
    "vertex V vs(uint i [[vertex_id]]) { float2 a[3] = {{-1,-1},{3,-1},{-1,3}}; V v; v.p = float4(a[i], 0, 1); return v; }\n"
    "fragment float4 big(V v [[stage_in]], constant float &t [[buffer(0)]]) { float x = t; for (int i = 0; i < 900; i++) x = sin(x + v.p.x * .001) + cos(x * v.p.y * .01); return float4(fract(x), fract(x * 3), fract(x * 7), 1); }\n"
    // t0 through s0 (with its LOD clamps), buffers at their offsets, bytes, and threadgroup memory; adds to b3, so a dispatch run twice or out of turn shows
    "kernel void all(texture2d<float> a [[texture(0)]], sampler s [[sampler(0)]], constant float4 &k [[buffer(0)]], device const float *from [[buffer(1)]], constant float &t [[buffer(2)]],\n"
    "  device float *to [[buffer(3)]], threadgroup float *m [[threadgroup(0)]], uint g [[thread_position_in_grid]], uint l [[thread_index_in_threadgroup]], uint n [[threads_per_threadgroup]]) {\n"
    "  m[l] = from[g] * t; threadgroup_barrier(mem_flags::mem_threadgroup); float4 c = a.sample(s, float2(g % 16, g / 16) / 16. + k.xy, level(4 * k.z));\n"
    "  to[g] = to[g] * 1.5 + m[(l + 1) % n] + c.x * 3 + c.y * 5 + k.w; }\n"
    "struct In { float4 v [[attribute(0)]]; };\n"
    "kernel void fed(In in [[stage_in]], device float *to [[buffer(3)]], uint g [[thread_position_in_grid]]) { to[g] = to[g] * 1.25 + in.v.x + in.v.y * 2; }\n"
    "struct I { half4 c; };\n"
    "kernel void tiled(imageblock<I, imageblock_layout_explicit> b, texture2d<float> a [[texture(0)]], device float *to [[buffer(3)]], ushort2 l [[thread_position_in_threadgroup]], uint2 g [[thread_position_in_grid]]) {\n"
    "  threadgroup_imageblock I *i = b.data(l); i->c = half4(a.read(g % 16)); threadgroup_barrier(mem_flags::mem_threadgroup_imageblock);\n"
    "  to[g.y * 16 + g.x] = to[g.y * 16 + g.x] * 1.125 + b.data(ushort2(15 - l.x, l.y))->c.x; }\n"
    "struct Arg { texture2d<float> a; device float *x; };\n"
    "kernel void deep(constant Arg &a [[buffer(0)]], device float *to [[buffer(3)]], uint g [[thread_position_in_grid]]) { to[g] = to[g] * 1.75 + a.a.read(uint2(g % 16, g / 16)).z + a.x[g]; }\n"
    "kernel void first(texture2d<float, access::write> a [[texture(0)]], constant float &t [[buffer(0)]], uint2 g [[thread_position_in_grid]]) { float x = t; for (int i = 0; i < 300; i++) x = sin(x + g.x); a.write(float4(x), g); }\n"
    "kernel void second(texture2d<float> a [[texture(0)]], texture2d<float> d [[texture(1)]], texture2d<float, access::write> o [[texture(2)]], uint2 g [[thread_position_in_grid]]) { o.write(a.read(g) * .5 + d.read(g), g); }\n"
    "kernel void third(texture2d<float> a [[texture(2)]], device float *to [[buffer(3)]], uint g [[thread_position_in_grid]]) { to[g] = a.read(uint2(g * 7 % 512, g)).x; }\n";

// The encoder's methods that leave nothing in a dump, seen in the test.
static NSMutableArray<NSString *> *said;
static void (*test_label_o)(id, SEL, NSString *);
static void test_label(id self, SEL _cmd, NSString *s) { [said addObject:[@"label " stringByAppendingString:s]]; test_label_o(self, _cmd, s); }
static void (*test_push_o)(id, SEL, NSString *);
static void test_push(id self, SEL _cmd, NSString *s) { [said addObject:[@"push " stringByAppendingString:s]]; test_push_o(self, _cmd, s); }
static void (*test_pop_o)(id, SEL);
static void test_pop(id self, SEL _cmd) { [said addObject:@"pop"]; test_pop_o(self, _cmd); }
static void (*test_post_o)(id, SEL, NSString *);
static void test_post(id self, SEL _cmd, NSString *s) { [said addObject:[@"post " stringByAppendingString:s]]; test_post_o(self, _cmd, s); }
static void (*test_use_o)(id, SEL, id, MTLResourceUsage);  // the client's, not what an ordered part adds
static void test_use(id self, SEL _cmd, id r, MTLResourceUsage u) { if (!spd_inside) [said addObject:@"use"]; test_use_o(self, _cmd, r, u); }
static void (*test_end_o)(id, SEL);
static void test_end(id self, SEL _cmd) { [said addObject:@"end"]; test_end_o(self, _cmd); }

@interface GpuDumpTests : XCTestCase
@end
@implementation GpuDumpTests {
    id<MTLDevice> dev;
    id<MTLCommandQueue> queue, other;
    CAMetalLayer *layer;
    id<MTLLibrary> lib;
    id<MTLRenderPipelineState> plain, multi, layered, nothing, eight, drawable;
    id<MTLComputePipelineState> kernel;
    id<MTLDepthStencilState> depth;
    id<MTLTexture> color, work, out, samples, multiDepth, slices, stored, volume, heaped, unused, mipped, asset, set[8];
    id<MTLHeap> heap;
    id<MTLBuffer> bytes, back, counts, groups, visible;
    id<MTLEvent> event;
    uint64_t signalled;
}

- (id<MTLTexture>)texture:(MTLPixelFormat)f usage:(MTLTextureUsage)u storage:(MTLStorageMode)m change:(void (^)(MTLTextureDescriptor *))change {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:W height:H mipmapped:NO];
    d.usage = u;
    d.storageMode = m;
    if (change) change(d);
    return [dev newTextureWithDescriptor:d];
}
- (id<MTLRenderPipelineState>)pipeline:(NSString *)vs :(NSString *)fs change:(void (^)(MTLRenderPipelineDescriptor *))change {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:vs];
    d.fragmentFunction = [lib newFunctionWithName:fs];
    d.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if (change) change(d);
    NSError *e = nil;
    id p = [dev newRenderPipelineStateWithDescriptor:d error:&e];
    XCTAssertNotNil(p, @"%@", e);
    return p;
}

- (void)setUp {
    self.continueAfterFailure = NO;
    dev = MTLCreateSystemDefaultDevice();
    if (![dev supportsFamily:MTLGPUFamilyApple7]) return;
    queue = [dev newCommandQueue];
    other = [dev newCommandQueue];
    NSError *e = nil;
    lib = [dev newLibraryWithSource:source options:nil error:&e];
    XCTAssertNotNil(lib, @"%@", e);
    layer = [CAMetalLayer layer];
    layer.device = dev;
    layer.drawableSize = CGSizeMake(W, H);
    layer.framebufferOnly = NO;
    MTLPixelFormat c = MTLPixelFormatRGBA8Unorm;
    MTLTextureUsage rt = MTLTextureUsageRenderTarget, rd = MTLTextureUsageShaderRead, wr = MTLTextureUsageShaderWrite;
    MTLStorageMode p = MTLStorageModePrivate, none = MTLStorageModeMemoryless;
    color = [self texture:c usage:rt | rd storage:p change:nil];
    work = [self texture:c usage:rt | rd | wr storage:p change:nil];
    out = [self texture:c usage:rt | rd storage:p change:nil];
    unused = [self texture:c usage:rt | rd storage:p change:nil];
    samples = [self texture:c usage:rt storage:none change:^(MTLTextureDescriptor *d) { d.textureType = MTLTextureType2DMultisample; d.sampleCount = 4; }];
    multiDepth = [self texture:MTLPixelFormatDepth32Float_Stencil8 usage:rt storage:none change:^(MTLTextureDescriptor *d) { d.textureType = MTLTextureType2DMultisample; d.sampleCount = 4; }];
    slices = [self texture:c usage:rt | rd storage:p change:^(MTLTextureDescriptor *d) { d.textureType = MTLTextureType2DArray; d.arrayLength = 3; }];
    volume = [self texture:c usage:rt | rd storage:p change:^(MTLTextureDescriptor *d) { d.textureType = MTLTextureType3D; d.depth = 4; }];
    mipped = [self texture:c usage:rt | rd storage:p change:^(MTLTextureDescriptor *d) { d.mipmapLevelCount = 4; }];
    stored = [self texture:MTLPixelFormatDepth32Float usage:rt storage:p change:nil];
    asset = [self texture:c usage:rd storage:p change:nil];
    for (int i = 0; i < 8; i++) set[i] = [self texture:MTLPixelFormatR8Unorm usage:rt storage:p change:nil];
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.size = 4 << 20;
    hd.storageMode = p;
    hd.hazardTrackingMode = MTLHazardTrackingModeTracked;  // or drawing in it and reading it race
    heap = [dev newHeapWithDescriptor:hd];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:c width:W height:H mipmapped:NO];
    td.usage = rt | rd;
    td.storageMode = p;
    heaped = [heap newTextureWithDescriptor:td];
    bytes = [dev newBufferWithLength:W * H * 4 options:0];
    for (int i = 0; i < W * H * 4; i++) ((uint8_t *)bytes.contents)[i] = (uint8_t)(i * 31 + i / 700);
    back = [dev newBufferWithLength:W * H * 4 options:0];
    counts = [dev newBufferWithLength:256 options:0];
    visible = [dev newBufferWithLength:256 options:0];
    groups = [dev newBufferWithLength:12 options:0];
    ((uint32_t *)groups.contents)[0] = ((uint32_t *)groups.contents)[1] = ((uint32_t *)groups.contents)[2] = 1;
    event = [dev newEvent];
    signalled = 0;
    plain = [self pipeline:@"vs" :@"fs" change:nil];
    drawable = [self pipeline:@"vs" :@"fs" change:^(MTLRenderPipelineDescriptor *d) { d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm; }];
    multi = [self pipeline:@"vs" :@"fs" change:^(MTLRenderPipelineDescriptor *d) {
        d.rasterSampleCount = 4;
        d.depthAttachmentPixelFormat = d.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    }];
    layered = [self pipeline:@"vl" :@"fs" change:nil];
    nothing = [self pipeline:@"vs" :@"fw" change:^(MTLRenderPipelineDescriptor *d) { d.colorAttachments[0].pixelFormat = MTLPixelFormatInvalid; }];
    eight = [self pipeline:@"vs" :@"fs" change:^(MTLRenderPipelineDescriptor *d) { for (int i = 0; i < 8; i++) d.colorAttachments[i].pixelFormat = MTLPixelFormatR8Unorm; }];
    kernel = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"ks"] error:&e];
    XCTAssertNotNil(kernel, @"%@", e);
}

// The dump installs once a process; the tests again and again, never while one is still being written.
- (void)settle {
    atomic_store(&spd_phase, SPD_IDLE);
    for (BOOL busy = YES; busy; usleep(1000)) { os_unfair_lock_lock(&spd_lock); busy = spd_finishing; os_unfair_lock_unlock(&spd_lock); }
}
- (void)tearDown {
    [self settle];
    while (nhooked) {
        nhooked--;
        method_setImplementation(hooked[nhooked].m, *hooked[nhooked].orig);
        *hooked[nhooked].orig = NULL;
    }
    unsetenv("SP_GPU_DUMP");
}

static MTLRenderPassDescriptor *pass(id<MTLTexture> t, MTLLoadAction l, MTLStoreAction s) {
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.colorAttachments[0].texture = t;
    p.colorAttachments[0].loadAction = l;
    p.colorAttachments[0].storeAction = s;
    p.colorAttachments[0].clearColor = MTLClearColorMake(.1, .2, .3, 1);
    return p;
}
static void draw(id<MTLRenderCommandEncoder> e, id<MTLRenderPipelineState> p, id<MTLTexture> t, float at, int instances) {
    [e setRenderPipelineState:p];
    [e setVertexBytes:&at length:4 atIndex:0];
    [e setFragmentBytes:&at length:4 atIndex:0];
    [e setFragmentTextures:(id<MTLTexture> const[]){t} withRange:NSMakeRange(0, 1)];
    if (instances == 1) [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    else [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:instances baseInstance:0];
}

// One frame through every kind of pass, on four command buffers and two queues. The picture read back holds them all.
- (void)frame:(int)n into:(NSMutableArray<NSData *> *)pictures {
    float t = n * .37f;
    const MTLLoadAction DC = MTLLoadActionDontCare, LD = MTLLoadActionLoad, CL = MTLLoadActionClear;
    const MTLStoreAction ST = MTLStoreActionStore;
    id<CAMetalDrawable> d = [layer nextDrawable];
    XCTAssertNotNil(d);
    MTLCommandBufferDescriptor *unretained = [MTLCommandBufferDescriptor new];
    unretained.retainedReferences = NO;
    unretained.errorOptions = MTLCommandBufferErrorOptionEncoderExecutionStatus;

    // B0: blits, then compute of three kinds
    id<MTLCommandBuffer> a = [queue commandBufferWithDescriptor:unretained];
    id<MTLBlitCommandEncoder> b = [a blitCommandEncoder];
    [b copyFromBuffer:bytes sourceOffset:0 sourceBytesPerRow:W * 4 sourceBytesPerImage:W * H * 4 sourceSize:MTLSizeMake(W, H, 1) toTexture:color destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [b copyFromBuffer:bytes sourceOffset:0 sourceBytesPerRow:W * 4 sourceBytesPerImage:W * H * 4 sourceSize:MTLSizeMake(W, H, 1) toTexture:asset destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [b fillBuffer:counts range:NSMakeRange(0, 256) value:0];
    [b endEncoding];
    id<MTLComputeCommandEncoder> c = [a computeCommandEncoder];
    [c setComputePipelineState:kernel];
    [c setTexture:color atIndex:0];
    [c setTexture:work atIndex:1];
    [c dispatchThreadgroups:MTLSizeMake(W / 8, H / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [c dispatchThreadgroupsWithIndirectBuffer:groups indirectBufferOffset:0 threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [c endEncoding];
    c = [a computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
    [c setComputePipelineState:kernel];
    [c setTextures:(id<MTLTexture> const[]){asset, work} withRange:NSMakeRange(0, 2)];
    [c dispatchThreads:MTLSizeMake(W / 2, 7, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [c memoryBarrierWithScope:MTLBarrierScopeTextures];
    [c endEncoding];
    [a encodeSignalEvent:event value:++signalled];
    [a commit];
    id<MTLCommandBuffer> empty = [queue commandBuffer];  // B1: nothing in it, and its place taken before it's committed
    [empty enqueue];

    // B2, on another queue: MSAA that lives in tile memory, layers, no attachments, eight of them
    id<MTLCommandBuffer> m = [other commandBuffer];
    [m encodeWaitForEvent:event value:signalled];
    MTLRenderPassDescriptor *p = pass(samples, CL, MTLStoreActionMultisampleResolve);
    p.colorAttachments[0].resolveTexture = color;
    p.depthAttachment.texture = p.stencilAttachment.texture = multiDepth;
    p.visibilityResultBuffer = visible;
    MTLSamplePosition at[4] = {{.2f, .2f}, {.8f, .3f}, {.3f, .8f}, {.7f, .7f}};
    [p setSamplePositions:at count:4];
    id<MTLRenderCommandEncoder> e = [m renderCommandEncoderWithDescriptor:p];
    [e setVisibilityResultMode:MTLVisibilityResultModeCounting offset:0];
    draw(e, multi, work, t, 5);
    [e endEncoding];
    XCTAssertNil(p.sampleBufferAttachments[0].sampleBuffer);  // the client's own descriptor stays as it was
    p = pass(slices, CL, ST);
    p.renderTargetArrayLength = 3;
    e = [m renderCommandEncoderWithDescriptor:p];
    draw(e, layered, color, t, 3);
    [e endEncoding];
    p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.renderTargetWidth = W;
    p.renderTargetHeight = H;
    p.defaultRasterSampleCount = 1;
    e = [m renderCommandEncoderWithDescriptor:p];
    [e setRenderPipelineState:nothing];
    [e setVertexBytes:&t length:4 atIndex:0];
    [e setFragmentBuffer:counts offset:0 atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    p = [MTLRenderPassDescriptor renderPassDescriptor];
    for (int i = 0; i < 8; i++) { p.colorAttachments[i].texture = set[i]; p.colorAttachments[i].loadAction = CL; p.colorAttachments[i].storeAction = i ? MTLStoreActionDontCare : ST; }
    e = [m renderCommandEncoderWithDescriptor:p];
    draw(e, eight, color, t, 1);
    [e endEncoding];
    [m encodeSignalEvent:event value:++signalled];
    [m commit];
    [empty commit];

    // B3: a split pass, a depth nobody reads, a target nobody reads, a parallel pass, a heap, a mip and a slab, the drawable
    id<MTLCommandBuffer> z = [queue commandBuffer];
    [z encodeWaitForEvent:event value:signalled];
    p = pass(out, CL, MTLStoreActionUnknown);
    e = [z renderCommandEncoderWithDescriptor:p];
    draw(e, plain, color, t, 2);
    [e setColorStoreAction:ST atIndex:0];
    [e endEncoding];
    e = [z renderCommandEncoderWithDescriptor:pass(out, LD, ST)];
    [e setScissorRect:(MTLScissorRect){8, 8, 90, 70}];
    [e setViewport:(MTLViewport){0, 0, 100, 80, 0, 1}];
    draw(e, plain, work, t + 1, 4);
    [e endEncoding];
    p = pass(unused, CL, ST);
    p.depthAttachment.texture = stored;
    p.depthAttachment.storeAction = ST;
    e = [z renderCommandEncoderWithDescriptor:p];
    [e endEncoding];
    id<MTLParallelRenderCommandEncoder> pe = [z parallelRenderCommandEncoderWithDescriptor:pass(heaped, CL, ST)];
    id<MTLRenderCommandEncoder> x = [pe renderCommandEncoder], y = [pe renderCommandEncoder];
    draw(x, plain, color, t, 2);
    draw(y, plain, work, t + 2, 3);
    [y endEncoding];
    [x endEncoding];
    [pe endEncoding];
    p = pass(mipped, DC, ST);
    e = [z renderCommandEncoderWithDescriptor:p];
    draw(e, plain, out, t, 1);
    [e endEncoding];
    p = pass(volume, CL, ST);
    p.colorAttachments[0].depthPlane = 2;
    e = [z renderCommandEncoderWithDescriptor:p];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"  // the client's own way of saying it
    [e useHeaps:&heap count:1];
    [e useResource:out usage:MTLResourceUsageRead];
#pragma clang diagnostic pop
    draw(e, plain, heaped, t, 1);
    [e endEncoding];
    MTLBlitPassDescriptor *bp = [MTLBlitPassDescriptor blitPassDescriptor];
    b = [z blitCommandEncoderWithDescriptor:bp];
    XCTAssertNil(bp.sampleBufferAttachments[0].sampleBuffer);
    [b generateMipmapsForTexture:mipped];
    [b copyFromTexture:slices sourceSlice:1 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W / 2, H / 2, 1) toTexture:out destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(W / 2, 0, 0)];
    [b copyFromTexture:volume sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 2) sourceSize:MTLSizeMake(W / 2, H / 2, 1) toTexture:out destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, H / 2, 0)];
    [b copyFromTexture:mipped sourceSlice:0 sourceLevel:1 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W / 2, H / 2, 1) toTexture:out destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(W / 2, H / 2, 0)];
    [b endEncoding];
    e = [z renderCommandEncoderWithDescriptor:pass(d.texture, DC, ST)];
    draw(e, drawable, out, t, 1);
    [e endEncoding];
    b = [z blitCommandEncoder];
    [b copyFromTexture:d.texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:back destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4];
    [b endEncoding];
    [z presentDrawable:d];
    [z commit];
    for (id<MTLCommandBuffer> cb in @[ a, empty, m, z ]) {
        [cb waitUntilCompleted];
        XCTAssertEqual(cb.status, MTLCommandBufferStatusCompleted, @"%@", cb.error);
    }
    NSMutableData *all = [NSMutableData dataWithBytes:back.contents length:W * H * 4];
    [all appendBytes:counts.contents length:256];
    [all appendBytes:visible.contents length:8];
    [pictures addObject:all];
}

- (NSArray<NSData *> *)frames:(int)n {
    NSMutableArray *r = [NSMutableArray array];
    signalled = 0;
    event = [dev newEvent];
    for (int i = 0; i < n; i++) @autoreleasepool { [self frame:i into:r]; }
    return r;
}
- (void)install:(const char *)setting {
    [self settle];
    lines = [NSMutableArray array];
    setenv("SP_GPU_DUMP", setting, 1);
    // As a new process starts: every hook, and the dump's own state.
    spd_nasks = 0;
    spd_unhooked = 0;
    heat = 0;
    atomic_store(&spd_phase, SPD_IDLE);
    spd_d.number = 0;
    spd_install(dev);
}
- (NSString *)text { @synchronized (NSProcessInfo.processInfo) { return [lines componentsJoinedByString:@"\n"]; } }
- (void)want:(NSString *)regex {
    XCTAssertNotEqual([self.text rangeOfString:regex options:NSRegularExpressionSearch].location, NSNotFound, @"no line like %@ in\n%@", regex, self.text);
}
- (void)waitForDump:(int)n {
    NSDate *late = [NSDate dateWithTimeIntervalSinceNow:20];
    NSString *end = [NSString stringWithFormat:@"dump %d end", n];
    while (![self.text containsString:end] && late.timeIntervalSinceNow > 0) usleep(20000);
    [self want:end];
}

// The compute pipeline again, now that the dump sees it made, and every other way to make one: each has its name.
- (void)remake {
    id<MTLFunction> ks = [lib newFunctionWithName:@"ks"];
    NSError *err = nil;
    kernel = [dev newComputePipelineStateWithFunction:ks error:&err];
    NSMutableArray *made = [NSMutableArray arrayWithObject:kernel];
    MTLComputePipelineReflection *told = nil;
    [made addObject:[dev newComputePipelineStateWithFunction:ks options:MTLPipelineOptionBindingInfo reflection:&told error:&err]];
    XCTAssertEqual(told.bindings.count, 2u);
    MTLComputePipelineDescriptor *k = [MTLComputePipelineDescriptor new];
    k.computeFunction = ks;
    k.label = @"a label, two";
    [made addObject:[dev newComputePipelineStateWithDescriptor:k options:MTLPipelineOptionNone reflection:NULL error:&err]];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    void (^add)(id) = ^(id p) { XCTAssertNotNil(p); @synchronized (made) { [made addObject:p]; } dispatch_semaphore_signal(done); };
    [dev newComputePipelineStateWithFunction:ks completionHandler:^(id p, NSError *e) { add(p); }];
    [dev newComputePipelineStateWithFunction:ks options:MTLPipelineOptionNone completionHandler:^(id p, id r, NSError *e) { add(p); }];
    [dev newComputePipelineStateWithDescriptor:k options:MTLPipelineOptionNone completionHandler:^(id p, id r, NSError *e) { add(p); }];
    for (int i = 0; i < 3; i++) dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    for (id p in made) {
        SPDPso *n = objc_getAssociatedObject(p, &spd_pso_key);
        XCTAssertTrue([n->name isEqual:@"-/ks"] || [n->name isEqual:@"a_label__two/ks"], @"%@", n->name);
        XCTAssertTrue(n->known && n->reads[0] == 1 && n->writes[0] == 2);
    }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    made = [NSMutableArray array];
    [made addObject:[dev newRenderPipelineStateWithDescriptor:d error:&err]];
    [made addObject:[dev newRenderPipelineStateWithDescriptor:d options:MTLPipelineOptionNone reflection:NULL error:&err]];
    [dev newRenderPipelineStateWithDescriptor:d completionHandler:^(id p, NSError *e) { add(p); }];
    [dev newRenderPipelineStateWithDescriptor:d options:MTLPipelineOptionNone completionHandler:^(id p, id r, NSError *e) { add(p); }];
    for (int i = 0; i < 2; i++) dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    for (id p in made) XCTAssertEqualObjects(((SPDPso *)objc_getAssociatedObject(p, &spd_pso_key))->name, @"-/vs/fs");
}

- (void)testOffHooksNothing {
    XCTSkipUnless([dev supportsFamily:MTLGPUFamilyApple7], @"no Apple GPU here");
    unsetenv("SP_GPU_DUMP");
    lines = [NSMutableArray array];
    spd_install(dev);
    XCTAssertEqual(nhooked, 0);
    setenv("SP_GPU_DUMP", "0", 1);
    spd_install(dev);
    XCTAssertEqual(nhooked, 0);
    XCTAssertEqual(lines.count, 0u);
}

- (void)testSamePixelsAndTheTruth {
    XCTSkipUnless([dev supportsFamily:MTLGPUFamilyApple7], @"no Apple GPU here");
    const int n = 2 * (SPD_TIMED + SPD_WATCH) + 30;  // two dumps, and frames between them
    NSArray<NSData *> *before = [self frames:n];
    XCTAssertNotEqualObjects(before[0], before[1]);  // the picture moves, so a stale one would show
    XCTAssertTrue([before isEqual:[self frames:n]], @"the frames themselves don't repeat");
    [self install:"0.001"];
    XCTAssertEqual(spd_unhooked, 0u, @"%@", self.text);
    [self remake];
    [dev supportsFamily:MTLGPUFamilyMac2];
    [dev supportsFamily:MTLGPUFamilyMac2];
    NSArray<NSData *> *with = [self frames:n];
    for (int i = 0; i < n; i++) XCTAssertTrue([before[i] isEqual:with[i]], @"frame %d", i);
    [self waitForDump:1];
    NSString *all = self.text;

    // Asked once, answered as Metal does.
    [self want:[NSString stringWithFormat:@"asked supportsFamily:2002=%d by=", [dev supportsFamily:MTLGPUFamilyMac2]]];
    XCTAssertEqual([all componentsSeparatedByString:@"asked supportsFamily:2002"].count, 2u);
    BOOL timed = [dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary];
    [self want:[NSString stringWithFormat:@"dump 1 begin at=\\S+ frames=2 watched=\\d+ buffers=\\d+ encoders=\\d+ timed=%d", timed]];
    if (timed) {
        [self want:@"notseen: .* 0 buffers begun early, 0 encoders untimed, 0 times off, 0 Metal 4 queues, 0 methods not hooked"];
        [self want:@"render F2B2E0 V=[\\d.-]+ F=[\\d.-]+ "];
        [self want:@"compute F2B0E1 C=[\\d.-]+ "];
    }
    // The frame, pass by pass.
    [self want:@"buffer F2B0 queue=\\d+ gpu=\\S+ status=4 encoders=3 waits=0 signals=1\n"];
    [self want:@"blit F2B0E0 .*n=2 ops=copy:U\\d+>T\\d+:192x128x1,fill:U\\d+:256 uploads=1:98304"];
    [self want:@"compute F2B0E1 .*type=serial uses=T(\\d+):ci<F2B0E0,T(\\d+):co>nobody,U\\d+:ci n=2 ops=groups:24x16x1/8x8x1:P(\\d+),indirect:\\?/8x8x1:P\\3\ndispatch F2B0E1D0 groups:\\S+ t0=T\\1:192x128x1:f70:mip0/1 t1=T\\2:192x128x1:f70:mip0/1\ndispatch F2B0E1D1 indirect:\\S+ t0=T\\1:\\S+ t1=T\\2:\\S+\n"];
    [self want:@"compute F2B0E2 .*type=concurrent barriers=1 uses=T\\d+:ci,T\\d+:co>F2B2E0\\+F2B3E1\\S* n=1 ops=threads:96x7x1/8x8x1"];
    [self want:@"buffer F2B1 .*encoders=0"];
    [self want:@"buffer F2B2 .*encoders=4 waits=1 signals=1\n"];
    [self want:@"render F2B2E0 .*draws=1 inst=5 vtx=15 pso=1/1 .*occlusion=2 c0=T\\d+\\.0\\.0:f70:192x128:clear<-:resolve c0r=(T\\d+)\\.0\\.0:f70:192x128:dontcare<-:resolve>read:F2B2E1 d0=T\\d+\\S+:clear<-:dontcare s0="];
    [self want:@"render F2B2E1 .*layers=3 "];
    [self want:@"render F2B2E2 .*draws=1 .*noattachments"];
    [self want:@"render F2B2E3 .*c0=T\\d+\\S+:f10:192x128:clear<-:store>overwritten:F3B2E3 c1=.* c7=T\\d+\\S+:clear<-:dontcare"];
    [self want:@"render F2B3E0 .*c0=(T\\d+)\\.0\\.0:\\S+:clear<-:store>loaded:F2B3E1 [\\s\\S]*render F2B3E1 .*view=100x80 scissored=1 c0=\\1\\.0\\.0:\\S+:load<F2B3E0:store>read:F2B3E4 "];
    [self want:@"render F2B3E2 .*draws=0 .*c0=T\\d+\\S+:store>overwritten:F3B3E2 d0=T\\d+\\S+:store>overwritten:F3B3E2"];
    [self want:@"render F2B3E3 .*draws=2 inst=5 vtx=15 pso=2/1 .*parallel=2 c0=T\\d+\\S+:store>read:F2B3E5"];
    [self want:@"render F2B3E5 .*c0=T\\d+\\.0\\.2:\\S+:store>read:F2B3E6 uses=T\\d+:r<F2B3E1,T\\d+:f<F2B3E3 .*heaps=H\\d+"];
    [self want:@"blit F2B3E6 .*n=4 ops=mips:T\\d+:192x128:f70:n4,copy:T\\d+>T\\d+:96x64x1:of192x128:f70:mip0,"];
    [self want:@"render F2B3E7 .*c0=(T\\d+)\\S+:dontcare<-:store>read:F2B3E8 uses=T\\d+:f<F2B3E6 psos=P\\d+ \\1\\.readby=F2B3E8\n"];
    [self want:@"blit F2B3E8 .*n=1 ops=copy:T\\d+>U\\d+:192x128x1:of192x128:f80:mip0"];
    [self want:@"buffer F2B3 .* present=T\\d+\n"];
    [self want:@"buffer F3B0 "];
    XCTAssertFalse([all containsString:@" F4B"] || [all containsString:@" F1B"], @"only the two whole frames");
    [self want:@"texture T\\d+ 192x128x1 layers=1 mips=1 samples=4 type=4 f70 storage=memoryless usage=0x4 "];
    [self want:@"texture T\\d+ .*storage=private usage=0x5 bytes=[1-9]\\d* .* heap=H\\d+"];
    [self want:[NSString stringWithFormat:@"pipeline P\\d+ width=%lu max=%lu tgmem=0 reads=t1:b0 writes=t2:b0 name=-/ks", (unsigned long)kernel.threadExecutionWidth, (unsigned long)kernel.maxTotalThreadsPerThreadgroup]];
}

// The reader (scripts/gpudump.py) on what this scene printed: it must name what's wasteful in it by design.
- (void)testReader {
    XCTSkipUnless([dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary], @"no GPU times here");
    [self install:"0.001"];
    [self remake];
    [self frames:SPD_TIMED + SPD_WATCH + 10];
    [self waitForDump:1];
    NSURL *root = [NSURL fileURLWithPath:@__FILE__];
    for (int i = 0; i < 4; i++) root = root.URLByDeletingLastPathComponent;
    NSURL *log = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"gpudump-%@.log", NSUUID.UUID.UUIDString]]];
    [[@"[sp:Metal] gpudump: " stringByAppendingString:[self.text stringByReplacingOccurrencesOfString:@"\n" withString:@"\n[sp:Metal] gpudump: "]]
        writeToURL:log atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSTask *run = [NSTask new];
    NSPipe *said = [NSPipe pipe];
    run.executableURL = [NSURL fileURLWithPath:@"/usr/bin/python3"];
    run.arguments = @[ [root URLByAppendingPathComponent:@"scripts/gpudump.py"].path, log.path, @"--pass", @"F2B0E1", @"--pass", @"F2B0E2", @"--pass", @"F2B3E7" ];
    run.standardOutput = run.standardError = said;
    NSError *err = nil;
    XCTAssertTrue([run launchAndReturnError:&err], @"%@", err);
    NSData *all = [said.fileHandleForReading readDataToEndOfFile];
    [run waitUntilExit];
    [NSFileManager.defaultManager removeItemAtURL:log error:NULL];
    XCTAssertEqual(run.terminationStatus, 0);
    [lines setArray:@[ [[NSString alloc] initWithData:all encoding:NSUTF8StringEncoding] ]];
    [self want:@"2 frames: 4\\.0 command buffers \\(1\\.0 of them empty\\)"];
    [self want:@"F2B2E0 F3B2E0 +render +192x128 RGBA8/D32FS8, 1 draws"];
    [self want:@"F2B3E0 and F2B3E1 draw in the same targets one after the other: one pass split in two\n"];
    [self want:@"F2B3E2 stores c0 T\\d+ 192x128 \\w+, then overwritten by F3B3E2"];
    [self want:@"F2B3E2 stores d0 T\\d+ 192x128 \\w+, then overwritten by F3B3E2"];
    [self want:@"F2B0E1: compute, [^~]*read: T\\d+ 192x128 RGBA8 private [^\n]*; made by F2B0E0\n  written: [^\n]*; then read by nobody\n"];
    [self want:@"F2B0E2: compute, [^~]*written: T\\d+ 192x128 RGBA8 private usage=read\\+write\\+target[^\n]*; then read by F2B2E0\\+F2B3E1"];
    [self want:@"F2B3E7: render, [^~]*target c0 dontcare, store: [^\n]*; then read by F2B3E8\n"];
    [self want:@"not seen: draws in 0 indirect"];
}

// Metal is never asked with the dump's lock held: a hooked question inside would take it again, and that aborts.
- (void)testMetalAsksBack {
    XCTSkipUnless([dev supportsFamily:MTLGPUFamilyApple7], @"no Apple GPU here");
    [self install:"0.001"];
    GpuDumpAsker *pipeline = [GpuDumpAsker alloc], *device = [GpuDumpAsker alloc];
    pipeline->real = kernel; device->real = dev;
    pipeline->dev = device->dev = dev;
    device->asked = 1000;
    spd_device = (id)device;
    [self frames:3];  // a dump begins, which reads the device
    XCTAssertGreaterThan(device->asked, 1000);
    XCTAssertEqual(atomic_load(&spd_phase), SPD_TIMING);
    spd_pso([SPDEnc new], pipeline, YES);
    XCTAssertEqual(pipeline->asked, 1);
    XCTAssertFalse(pipeline->held || device->held, @"Metal was called with the lock held");
    [self want:@"asked supportsFamily:7000=0 "];
    [self want:@"asked supportsFamily:8000=0 "];
    [self frames:SPD_TIMED + SPD_WATCH];
    [self waitForDump:1];
    XCTAssertFalse(device->held);
}

- (void)testTimesCanBeLeftOut {
    XCTSkipUnless([dev supportsFamily:MTLGPUFamilyApple7], @"no Apple GPU here");
    NSArray<NSData *> *before = [self frames:SPD_TIMED + SPD_WATCH + 10];
    [self install:"0.001,notimes"];
    XCTAssertTrue([before isEqual:[self frames:SPD_TIMED + SPD_WATCH + 10]]);
    [self waitForDump:1];
    [self want:@"timed=0"];
    XCTAssertFalse([self.text containsString:@" F=0."]);
}

// ---- SP_GPU_DUMP=<seconds>,split

enum { CELLS = 256, SIDE = 512 };
typedef struct {
    __unsafe_unretained id<MTLComputePipelineState> all, fed, tiled, deep, first, second, third, stranger;
    __unsafe_unretained id<MTLTexture> tex, tex2, target, a, b, loose;
    __unsafe_unretained id<MTLBuffer> from, to, k, arg, raw;
    __unsafe_unretained id<MTLSamplerState> s, s2;
    __unsafe_unretained id<MTLHeap> heap;
    __unsafe_unretained id<MTLFence> fence;
} Kit;
typedef id<MTLComputeCommandEncoder> KE;
static const MTLSize cells = {CELLS, 1, 1}, row = {32, 1, 1};

// What every dispatch of `all` needs, by the methods that take one thing. The client's own memory is spoiled after
// each call, as it may be.
static void bindAll(KE e, const Kit *k, float t) {
    float f = t;
    [e setTexture:k->tex atIndex:0];
    [e setSamplerState:k->s atIndex:0];
    [e setBuffer:k->k offset:256 atIndex:0];
    [e setBuffer:k->from offset:64 atIndex:1];
    [e setBytes:&f length:4 atIndex:2];
    f = -9;
    [e setBuffer:k->to offset:0 atIndex:3];
    [e setThreadgroupMemoryLength:128 atIndex:0];
}
// Each case is one encoder: its name, and whether a dump may split it in an ordered and in a free frame.
typedef void (^Case)(id<MTLCommandBuffer>, const Kit *, float);
static NSArray *cases(void) {
    static NSArray *list;
    if (list) return list;
    NSMutableArray *a = [NSMutableArray array];
    void (^add)(NSString *, int, NSString *, NSString *, void (^)(KE, const Kit *, float)) = ^(NSString *name, int n, NSString *o, NSString *f, void (^body)(KE, const Kit *, float)) {
        [a addObject:@[ name, @(n), o, f, ^(id<MTLCommandBuffer> cb, const Kit *k, float t) { KE e = [cb computeCommandEncoder]; e.label = name; body(e, k, t); [e endEncoding]; } ]];
    };
#define GO [e dispatchThreads:cells threadsPerThreadgroup:row]
    // One thing changes between dispatches, the rest must still be there.
    add(@"singles", 7, @"", @"", ^(KE e, const Kit *k, float t) {
        [e setComputePipelineState:k->all];
        bindAll(e, k, t);
        [e dispatchThreadgroups:MTLSizeMake(CELLS / 32, 1, 1) threadsPerThreadgroup:row];
        [e setBufferOffset:512 atIndex:0]; GO;
        [e setTexture:k->tex2 atIndex:0]; GO;
        [e setSamplerState:k->s2 atIndex:0]; GO;
        float f = t * 2; [e setBytes:&f length:4 atIndex:2]; f = 0; GO;
        [e setSamplerState:k->s lodMinClamp:1 lodMaxClamp:2 atIndex:0]; GO;
        [e setBufferOffset:CELLS * 4 atIndex:3]; [e setBuffer:k->from offset:128 atIndex:1]; GO;
    });
    add(@"plurals", 3, @"", @"", ^(KE e, const Kit *k, float t) {
        __unsafe_unretained id b[3] = {k->k, k->from, nil}, x[2] = {k->tex2, k->tex}, s[1] = {k->s2};
        NSUInteger o[3] = {256, 32, 0};
        float lo[1] = {1}, hi[1] = {2}, f = t;
        [e setComputePipelineState:k->all];
        [e setBuffers:b offsets:o withRange:NSMakeRange(0, 3)];
        o[0] = o[1] = 0; b[0] = b[1] = nil;
        [e setBytes:&f length:4 atIndex:2];
        [e setBuffer:k->to offset:0 atIndex:3];
        [e setTextures:x withRange:NSMakeRange(0, 2)];
        [e setSamplerStates:s withRange:NSMakeRange(0, 1)];
        [e setThreadgroupMemoryLength:128 atIndex:0];
        GO;
        [e setSamplerStates:s lodMinClamps:lo lodMaxClamps:hi withRange:NSMakeRange(0, 1)];
        lo[0] = hi[0] = 0;
        x[0] = x[1] = nil; s[0] = nil;
        GO; GO;
    });
    add(@"stage-in", 3, @"", @"free: an argument buffer or an undescribed one x2", ^(KE e, const Kit *k, float t) {
        [e setComputePipelineState:k->fed];
        [e setBuffer:k->to offset:0 atIndex:3];
        [e setBuffer:k->from offset:0 atIndex:4];
        [e setStageInRegion:MTLRegionMake1D(16, 128)];
        [e dispatchThreads:MTLSizeMake(128, 1, 1) threadsPerThreadgroup:row];
        [e dispatchThreads:MTLSizeMake(128, 1, 1) threadsPerThreadgroup:row];
        [e setStageInRegion:MTLRegionMake1D(48, 128)];
        [e dispatchThreads:MTLSizeMake(128, 1, 1) threadsPerThreadgroup:row];
    });
    add(@"imageblock", 2, @"", @"", ^(KE e, const Kit *k, float t) {
        [e setComputePipelineState:k->tiled];
        [e setImageblockWidth:16 height:16];
        [e setTexture:k->tex atIndex:0];
        [e setBuffer:k->to offset:0 atIndex:3];
        for (int i = 0; i < 2; i++) [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    });
    add(@"groups", 3, @"", @"", ^(KE e, const Kit *k, float t) {
        [e setComputePipelineState:k->all];
        bindAll(e, k, t);
        [e pushDebugGroup:@"outer"];
        GO;
        [e pushDebugGroup:@"inner"];
        [e insertDebugSignpost:@"here"];
        [e memoryBarrierWithScope:MTLBarrierScopeBuffers];
        GO;
        [e popDebugGroup];
        __unsafe_unretained id r[1] = {k->to};
        [e memoryBarrierWithResources:r count:1];
        GO;
        [e popDebugGroup];
    });
    add(@"arguments", 3, @"", @"free: an argument buffer or an undescribed one x2", ^(KE e, const Kit *k, float t) {
        __unsafe_unretained id r[1] = {k->from};
        [e setComputePipelineState:k->deep];
        [e setBuffer:k->arg offset:0 atIndex:0];
        [e setBuffer:k->to offset:0 atIndex:3];
        [e useResource:k->tex usage:MTLResourceUsageRead];
        [e useResources:r count:1 usage:MTLResourceUsageRead];
        r[0] = nil;
        GO; GO; GO;
    });
    add(@"heap", 2, @"", @"free: a heap x2", ^(KE e, const Kit *k, float t) { [e setComputePipelineState:k->all]; bindAll(e, k, t); [e useHeap:k->heap]; GO; GO; });
    add(@"heaps", 2, @"", @"free: a heap x2", ^(KE e, const Kit *k, float t) {
        [e setComputePipelineState:k->all];
        bindAll(e, k, t);
        __unsafe_unretained id h[1] = {k->heap};
        [e useHeaps:h count:1];
        GO; GO;
    });
    add(@"stranger", 2, @"", @"free: a pipeline without a reflection x1", ^(KE e, const Kit *k, float t) { [e setComputePipelineState:k->stranger]; bindAll(e, k, t); GO; GO; });
    add(@"untracked", 2, @"", @"free: an untracked resource x1", ^(KE e, const Kit *k, float t) { [e setComputePipelineState:k->all]; bindAll(e, k, t); [e setBuffer:k->raw offset:0 atIndex:1]; GO; GO; });
    // What it can't carry over.
    add(@"fence", 2, @"updateFence: x1", @"updateFence: x1", ^(KE e, const Kit *k, float t) { [e setComputePipelineState:k->all]; bindAll(e, k, t); GO; GO; [e updateFence:k->fence]; });
    add(@"indirect", 3, @"dispatchThreadgroupsWithIndirectBuffer:indirectBufferOffset:threadsPerThreadgroup: x1", @"dispatchThreadgroupsWithIndirectBuffer:indirectBufferOffset:threadsPerThreadgroup: x1", ^(KE e, const Kit *k, float t) {
        [e setComputePipelineState:k->all]; bindAll(e, k, t); GO; [e dispatchThreadgroupsWithIndirectBuffer:k->k indirectBufferOffset:1024 threadsPerThreadgroup:row]; [e setBufferOffset:512 atIndex:0]; GO;
    });
    add(@"nine", 9, @"more than 8 dispatches x1", @"more than 8 dispatches x1", ^(KE e, const Kit *k, float t) { [e setComputePipelineState:k->all]; bindAll(e, k, t); for (int i = 0; i < 9; i++) GO; });
    add(@"one", 1, @"no", @"no", ^(KE e, const Kit *k, float t) { [e setComputePipelineState:k->all]; bindAll(e, k, t); GO; });
    add(@"none", 0, @"no", @"no", ^(KE e, const Kit *k, float t) {});
    [a addObject:@[ @"concurrent", @2, @"a concurrent encoder x1", @"a concurrent encoder x1", ^(id<MTLCommandBuffer> cb, const Kit *k, float t) {
        KE e = [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
        [e setComputePipelineState:k->all]; bindAll(e, k, t); GO; [e memoryBarrierWithScope:MTLBarrierScopeBuffers]; GO; [e endEncoding];
    } ]];
    [a addObject:@[ @"asked", @3, @"", @"", ^(id<MTLCommandBuffer> cb, const Kit *k, float t) {  // with a descriptor, and asking the encoder about itself
        MTLComputePassDescriptor *d = [MTLComputePassDescriptor computePassDescriptor];
        KE e = [cb computeCommandEncoderWithDescriptor:d];
        XCTAssertEqual(e.dispatchType, MTLDispatchTypeSerial);
        XCTAssertTrue([e conformsToProtocol:@protocol(MTLComputeCommandEncoder)] && [e respondsToSelector:@selector(dispatchThreads:threadsPerThreadgroup:)]);
        XCTAssertEqual(e.device, cb.device);
        [e setComputePipelineState:k->all]; bindAll(e, k, t); GO; GO; GO;
        e.label = @"mine";
        XCTAssertEqualObjects(e.label, @"mine");
        [e endEncoding];
    } ]];
    return list = a;
}

- (void)kit:(Kit *)k keep:(NSMutableArray *)keep {
    NSError *err = nil;
    id<MTLLibrary> l = [dev newLibraryWithSource:computeSource options:nil error:&err];
    XCTAssertNotNil(l, @"%@", err);
    id (^kept)(id) = ^(id x) { XCTAssertNotNil(x); [keep addObject:x]; return x; };
    id (^pipe)(NSString *) = ^(NSString *n) { NSError *e = nil; id p = [self->dev newComputePipelineStateWithFunction:[l newFunctionWithName:n] error:&e]; XCTAssertNotNil(p, @"%@: %@", n, e); return kept(p); };
    k->all = pipe(@"all"); k->tiled = pipe(@"tiled"); k->deep = pipe(@"deep"); k->first = pipe(@"first"); k->second = pipe(@"second"); k->third = pipe(@"third"); k->stranger = pipe(@"all");
    objc_setAssociatedObject(k->stranger, &spd_pso_key, [SPDPso new], OBJC_ASSOCIATION_RETAIN);
    MTLComputePipelineDescriptor *d = [MTLComputePipelineDescriptor new];
    d.computeFunction = [l newFunctionWithName:@"fed"];
    d.stageInputDescriptor = [MTLStageInputOutputDescriptor stageInputOutputDescriptor];
    d.stageInputDescriptor.attributes[0].format = MTLAttributeFormatFloat4;
    d.stageInputDescriptor.attributes[0].bufferIndex = 4;
    d.stageInputDescriptor.layouts[4].stride = 16;
    d.stageInputDescriptor.layouts[4].stepFunction = MTLStepFunctionThreadPositionInGridX;
    k->fed = kept([dev newComputePipelineStateWithDescriptor:d options:0 reflection:NULL error:&err]);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:YES];
    td.storageMode = MTLStorageModeShared;
    for (int n = 0; n < 2; n++) {
        id<MTLTexture> x = kept([dev newTextureWithDescriptor:td]);
        for (NSUInteger m = 0; m < x.mipmapLevelCount; m++) {
            uint8_t p[16 * 16 * 4];
            for (int i = 0; i < (int)sizeof p; i++) p[i] = (uint8_t)(i * 37 + n * 91 + m * 53);
            [x replaceRegion:MTLRegionMake2D(0, 0, 16 >> m, 16 >> m) mipmapLevel:m withBytes:p bytesPerRow:(16 >> m) * 4];
        }
        *(n ? &k->tex2 : &k->tex) = x;
    }
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.mipFilter = MTLSamplerMipFilterNearest;
    k->s = kept([dev newSamplerStateWithDescriptor:sd]);
    sd.sAddressMode = MTLSamplerAddressModeRepeat; sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear; sd.lodMaxClamp = 1;
    k->s2 = kept([dev newSamplerStateWithDescriptor:sd]);
    k->from = kept([dev newBufferWithLength:8192 options:0]);
    for (int i = 0; i < 2048; i++) ((float *)k->from.contents)[i] = i % 97 * .25f;
    k->raw = kept([dev newBufferWithBytes:k->from.contents length:8192 options:MTLResourceHazardTrackingModeUntracked]);
    k->k = kept([dev newBufferWithLength:1040 options:0]);
    for (int i = 0; i < 256; i++) ((float *)k->k.contents)[i] = i / 64 * .125f + i % 4 * .25f;
    ((uint32_t *)k->k.contents)[256] = CELLS / 32; ((uint32_t *)k->k.contents)[257] = ((uint32_t *)k->k.contents)[258] = 1;
    k->to = kept([dev newBufferWithLength:CELLS * 8 options:0]);
    k->arg = kept([dev newBufferWithLength:16 options:0]);
    *(MTLResourceID *)k->arg.contents = k->tex.gpuResourceID; ((uint64_t *)k->arg.contents)[1] = k->from.gpuAddress;
    td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:SIDE height:SIDE mipmapped:NO];
    td.storageMode = MTLStorageModePrivate; td.usage = 7;
    k->target = kept([dev newTextureWithDescriptor:td]); k->a = kept([dev newTextureWithDescriptor:td]); k->b = kept([dev newTextureWithDescriptor:td]);
    td.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    k->loose = kept([dev newTextureWithDescriptor:td]);
    k->heap = heap;
    k->fence = kept([dev newFence]);
}
// One frame of each case, each on a command buffer of its own, from the same start: what each left in `to`.
- (NSArray<NSData *> *)compute:(int)frames kit:(const Kit *)k only:(NSString *)only {
    NSMutableArray *r = [NSMutableArray array];
    for (int n = 0; n < frames; n++) @autoreleasepool {
        id<CAMetalDrawable> d = [layer nextDrawable];
        for (NSArray *c in cases()) if (!only || [only isEqual:c[0]]) {
            for (int i = 0; i < CELLS * 2; i++) ((float *)k->to.contents)[i] = i * .01f;
            id<MTLCommandBuffer> cb = [queue commandBufferWithUnretainedReferences];
            ((Case)c[4])(cb, k, 1 + n % 7 * .5f);
            [cb commit];
            [cb waitUntilCompleted];
            XCTAssertEqual(cb.status, MTLCommandBufferStatusCompleted, @"%@: %@", c[0], cb.error);
            [r addObject:[NSData dataWithBytes:k->to.contents length:CELLS * 8]];
        }
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        [cb presentDrawable:d];
        [cb commit];
    }
    return r;
}

// The same bytes with and without it, for every kind of binding, and each encoder split or left whole as it should be.
- (void)testSplitChangesNothing {
    XCTSkipUnless([dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary], @"no GPU times here");
    const int frames = SPD_TIMED_SPLIT + 4;
    Kit k; NSMutableArray *keep = [NSMutableArray array];
    [self kit:&k keep:keep];
    NSArray<NSData *> *before = [self compute:frames kit:&k only:nil];
    XCTAssertEqualObjects(before, [self compute:frames kit:&k only:nil], @"the cases themselves don't repeat");
    NSUInteger n = cases().count;
    for (NSUInteger i = 0; i < n; i++) if ([cases()[i][1] intValue]) XCTAssertFalse([before[i] isEqual:before[i + n]] && ![(@[ @"stage-in", @"imageblock", @"arguments" ]) containsObject:cases()[i][0]], @"%@ shows nothing", cases()[i][0]);
    [self install:"0.001,split"];
    XCTAssertTrue(spd_splits);
    keep = [NSMutableArray array];
    [self kit:&k keep:keep];  // the pipelines again, now that the dump sees them made
    // Dump 1 is a full one and dump 2 a short one, with the kinds in the other order.
    NSArray<NSData *> *with = [self compute:SPD_TIMED_SPLIT + SPD_WATCH + 2 kit:&k only:nil];
    [self waitForDump:1];
    NSArray<NSData *> *short_ = [self compute:frames kit:&k only:nil];
    [self waitForDump:2];
    for (NSUInteger i = 0; i < before.count; i++) {
        XCTAssertEqualObjects(before[i], with[i], @"%@, frame %lu of dump 1", cases()[i % n][0], (unsigned long)(i / n));
        XCTAssertEqualObjects(before[i], short_[i], @"%@, frame %lu of dump 2", cases()[i % n][0], (unsigned long)(i / n));
    }
    [self want:@"frame F2 kind=control\n[\\s\\S]*frame F3 kind=ordered\n[\\s\\S]*frame F4 kind=free\n[\\s\\S]*frame F5 kind=free\n[\\s\\S]*frame F6 kind=ordered\n[\\s\\S]*frame F7 kind=control\n[\\s\\S]*"
                "frame F2 kind=control\n[\\s\\S]*frame F3 kind=free\n[\\s\\S]*frame F4 kind=ordered\n[\\s\\S]*frame F5 kind=ordered\n[\\s\\S]*frame F6 kind=free\n[\\s\\S]*frame F7 kind=control\n"];
    [self want:@"notseen: .* 0 buffers begun early, 0 encoders untimed, 0 times off, "];
    // Each encoder on its own: how many parts, and why not.
    for (NSUInteger i = 0; i < n; i++) {
        NSArray *c = cases()[i];
        for (int f = 2; f < 8; f++) {
            BOOL o = f == 3 || f == 6, free = f == 4 || f == 5;
            int parts = (o && ![c[2] length]) || (free && ![c[3] length]) ? [c[1] intValue] : 0;
            NSString *line = nil;
            for (NSString *l in lines) { if ([l hasPrefix:[NSString stringWithFormat:@"times F%dB%lu ", f, (unsigned long)i]]) { line = l; break; } if ([l hasPrefix:@"dump 1 end"]) break; }
            if (f == 2) { XCTAssertNil(line); continue; }  // printed in full
            if (!parts) { XCTAssertTrue([line containsString:@" E0=c:"] && ![line containsString:@"p1="], @"%@ F%d: %@", c[0], f, line); continue; }
            for (int p = 1; p <= parts + 1; p++) XCTAssertEqual(([line containsString:[NSString stringWithFormat:@" E0p%d=c%c:", p, o ? 'o' : 'f']]), p <= parts, @"%@ F%d part %d: %@", c[0], f, p, line);
        }
    }
    for (NSArray *c in cases()) for (int m = 2; m < 4; m++) if ([c[m] length] > 2) {
        NSString *why = [c[m] substringToIndex:[c[m] length] - 1];
        // Of a split frame's cases, how many (the number in it); the warm frames and the spare ones are control.
        NSUInteger both = ([c[2] isEqual:c[3]] ? 4 : 2) * [[c[m] substringFromIndex:[c[m] length] - 1] integerValue];
        [self want:[NSString stringWithFormat:@"notseen: .*%@%lu[;)]", [NSRegularExpression escapedPatternForString:why], (unsigned long)both]];
    }
}

// A label, groups, and signposts have no pixels: the calls themselves, in a part each.
- (void)testSplitKeepsNamesAndGroups {
    XCTSkipUnless([dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary], @"no GPU times here");
    [self install:"0.001,split"];
    Kit k; NSMutableArray *keep = [NSMutableArray array];
    [self kit:&k keep:keep];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    KE e = [cb computeCommandEncoder];
    Class c = object_getClass(e);
    [e endEncoding];
    SPD_HOOK(c, "setLabel:", test_label); SPD_HOOK(c, "pushDebugGroup:", test_push); SPD_HOOK(c, "popDebugGroup", test_pop);
    SPD_HOOK(c, "insertDebugSignpost:", test_post); SPD_HOOK(c, "endEncoding", test_end);
    said = [NSMutableArray array];
    [self compute:SPD_TIMED_SPLIT + 2 kit:&k only:@"groups"];
    NSString *once = @"label groups,push outer,push inner,post here,pop,pop,end";
    NSString *split = @"label groups,push outer,pop,end,label groups,push outer,push inner,post here,pop,pop,end,label groups,push outer,push inner,pop,pop,end";
    NSArray *got = [[said componentsJoinedByString:@","] componentsSeparatedByString:@"label groups,push outer,push inner,post here,pop,pop,end"];
    XCTAssertGreaterThan(got.count, 5u, @"%@", said);
    NSMutableString *want = [NSMutableString string];
    // The first drawable begins nothing; then two warm frames, and control, ordered, free, free, ordered, control.
    for (int i = 0; i < SPD_TIMED_SPLIT + 2; i++) [want appendFormat:@"%s%@", i ? "," : "", i >= 4 && i <= 7 ? split : once];
    NSString *all = [said componentsJoinedByString:@","];
    if (![all isEqual:want]) {  // the dump may begin a frame later
        want = [NSMutableString string];
        for (int i = 0; i < SPD_TIMED_SPLIT + 2; i++) [want appendFormat:@"%s%@", i ? "," : "", i >= 3 && i <= 6 ? split : once];
    }
    XCTAssertEqualObjects(all, want);
    // A resource said to be used is, in each part. On this GPU leaving it out changes no pixel.
    SPD_HOOK(c, "useResource:usage:", test_use);
    [self compute:SPD_WATCH kit:&k only:@"none"];
    [self waitForDump:1];
    said = [NSMutableArray array];
    [self compute:SPD_TIMED_SPLIT + 2 kit:&k only:@"arguments"];
    int uses = 0, labels = 0;
    for (NSString *x in said) { uses += [x isEqual:@"use"]; labels += [x isEqual:@"label arguments"]; }
    XCTAssertEqual(labels, SPD_TIMED_SPLIT + 2 + 2 * 2, @"two ordered frames of three parts: %@", said);
    XCTAssertEqual(uses, labels, @"%@", said);
}

// Metal can defer finishing a render pass until the client drops an uncommitted buffer.
// A short dump may already be over by then. There is no completion handler for that buffer.
- (void)testUnsubmittedPassOutlivesShortDump {
    XCTSkipUnless([dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary], @"no GPU times here");
    [self install:"60,split"];
    spd_plan.regular = 1;
    spd_plan.due = 0;
    __weak id counter = nil;
    @autoreleasepool {
        __attribute__((objc_precise_lifetime)) id<MTLCommandBuffer> held = nil;
        for (int i = 0; i <= SPD_TIMED_SPLIT; i++) @autoreleasepool {
            id<CAMetalDrawable> d = [layer nextDrawable];
            if (i == SPD_TIMED_SPLIT - 1) {
                XCTAssertFalse(atomic_load(&spd_full));
                counter = spd_d.samples;
                XCTAssertNotNil(counter);
                held = [other commandBufferWithUnretainedReferences];
                id<MTLRenderCommandEncoder> e = [held renderCommandEncoderWithDescriptor:pass(out, MTLLoadActionClear, MTLStoreActionStore)];
                draw(e, plain, color, 1, 1);
                [e endEncoding];
            }
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            [cb presentDrawable:d];
            [cb commit];
            [cb waitUntilCompleted];
        }
        [self waitForDump:1];
        [self settle];
        XCTAssertNil(spd_d.samples);
        XCTAssertNotNil(counter, @"the deferred pass still needs the counter buffer");
    }
    XCTAssertNil(counter, @"the counter buffer should be released with the last command buffer");
}

// The client's proxy goes with its encoder, and a split frame leaves nothing behind.
- (void)testSplitLetsGo {
    XCTSkipUnless([dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary], @"no GPU times here");
    [self install:"0.001,split"];
    Kit k; NSMutableArray *keep = [NSMutableArray array];
    [self kit:&k keep:keep];
    int proxies = 0;
    for (int n = 0; n < SPD_TIMED_SPLIT; n++) {
        __weak id was = nil, buffer = nil;
        @autoreleasepool {
            id<CAMetalDrawable> d = [layer nextDrawable];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            KE e = [cb computeCommandEncoder];
            proxies += object_getClass(e) == SPDSplit.self;
            was = e;
            @autoreleasepool {
                id<MTLBuffer> own = [dev newBufferWithLength:64 options:0];
                buffer = own;
                [e setBuffer:own offset:0 atIndex:9];
            }
            [e setComputePipelineState:k.all]; bindAll(e, &k, 1); GO; GO;
            [e endEncoding];
            [cb presentDrawable:d];
            [cb commit];
            [cb waitUntilCompleted];
        }
        for (int i = 0; i < 100 && (was || buffer); i++) usleep(10000);
        XCTAssertNil(was, @"frame %d", n);
        XCTAssertNil(buffer, @"frame %d", n);
    }
    XCTAssertGreaterThanOrEqual(proxies, 3);
}

// A long draw, then an encoder whose second dispatch alone reads its target: as today none of the three may start before
// the draw ends. By the times themselves.
- (void)waits:(int)frames kit:(const Kit *)k pipeline:(id<MTLRenderPipelineState>)p {
    for (int n = 0; n < frames; n++) @autoreleasepool {
        float t = n * .1f;
        id<CAMetalDrawable> d = [layer nextDrawable];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:pass(k->target, MTLLoadActionDontCare, MTLStoreActionStore)];
        [r setRenderPipelineState:p];
        [r setFragmentBytes:&t length:4 atIndex:0];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r endEncoding];
        KE e = [cb computeCommandEncoder];
        MTLSize all = MTLSizeMake(SIDE / 8, SIDE / 8, 1), small = MTLSizeMake(8, 8, 1);
        [e setComputePipelineState:k->first];
        [e setTexture:k->a atIndex:0];
        [e setBytes:&t length:4 atIndex:0];
        [e dispatchThreadgroups:all threadsPerThreadgroup:small];
        [e setComputePipelineState:k->second];
        [e setTexture:k->target atIndex:1];
        [e setTexture:k->b atIndex:2];
        [e dispatchThreadgroups:all threadsPerThreadgroup:small];
        [e setComputePipelineState:k->third];
        [e setBuffer:k->to offset:0 atIndex:3];
        [e dispatchThreadgroups:MTLSizeMake(CELLS / 8, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
        [e endEncoding];
        e = [cb computeCommandEncoder];  // two with nothing in common, one untracked: only the encoder being serial, or our fence, keeps them in turn
        [e setComputePipelineState:k->first];
        [e setBytes:&t length:4 atIndex:0];
        [e setTexture:k->a atIndex:0];
        [e dispatchThreadgroups:all threadsPerThreadgroup:small];
        [e setTexture:k->loose atIndex:0];
        [e dispatchThreadgroups:all threadsPerThreadgroup:small];
        [e endEncoding];
        [cb presentDrawable:d];
        [cb commit];
        [cb waitUntilCompleted];
    }
}
- (void)testOrderedWaitsAndTheReaderSaysSo {
    XCTSkipUnless([dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary], @"no GPU times here");
    [self install:"0.001,split"];
    Kit k; NSMutableArray *keep = [NSMutableArray array];
    [self kit:&k keep:keep];
    NSError *err = nil;
    lib = [dev newLibraryWithSource:computeSource options:nil error:&err];
    id<MTLRenderPipelineState> p = [self pipeline:@"vs" :@"big" change:^(MTLRenderPipelineDescriptor *d) { d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float; }];
    [self waits:SPD_TIMED_SPLIT + SPD_WATCH + 2 kit:&k pipeline:p];
    [self waitForDump:1];
    heat = 2;
    atomic_store(&spd_asked_heat, 0);
    [self waits:SPD_TIMED_SPLIT + SPD_WATCH + 2 kit:&k pipeline:p];
    [self waitForDump:2];
    [self waits:SPD_TIMED_SPLIT + 2 kit:&k pipeline:p];
    [self waitForDump:3];
    [self want:@"\nthermal 0 to 2 at="];
    [self want:@"dump 1 begin .* thermal=0 why=regular full=1 split=1\n[\\s\\S]*dump 2 begin .* thermal=2 why=thermal full=1 split=1\n"];
    NSRegularExpression *x = [NSRegularExpression regularExpressionWithPattern:@"^times \\S+ gpu=\\S+ E0=r:\\w+(?::V[\\d.-]+)?:F([\\d.]+)-([\\d.]+) E1p1=c(\\w):\\w+:C([\\d.]+)-([\\d.]+) E1p2=c\\w:\\w+:C([\\d.]+)-([\\d.]+) E1p3=c\\w:\\w+:C([\\d.]+)-([\\d.]+) E2(?:=c:\\S+|p1=c\\w:\\w+:C([\\d.]+)-([\\d.]+) E2p2=c\\w:\\w+:C([\\d.]+)-([\\d.]+))$" options:0 error:NULL];
    int ordered = 0, over = 0, frees = 0;
    for (NSString *l in lines) {
        NSTextCheckingResult *m = [x firstMatchInString:l options:0 range:NSMakeRange(0, l.length)];
        if (!m) continue;
        double v[14] = {0};
        for (int i = 1; i < 14; i++) if (i != 3 && [m rangeAtIndex:i].length) v[i] = [l substringWithRange:[m rangeAtIndex:i]].doubleValue;
        XCTAssertGreaterThan(v[2] - v[1], .3, @"the draw is too short to tell: %@", l);
        // Written to the microsecond, so a tie may be one off.
        XCTAssertGreaterThanOrEqual(v[6] + .002, v[5], @"%@", l);
        XCTAssertGreaterThanOrEqual(v[8] + .002, v[7], @"%@", l);
        if ([[l substringWithRange:[m rangeAtIndex:3]] isEqual:@"o"]) { ordered++; XCTAssertGreaterThanOrEqual(v[4] + .002, v[2], @"%@", l); XCTAssertGreaterThan(v[11], 0, @"%@", l); XCTAssertGreaterThanOrEqual(v[12] + .002, v[11], @"%@", l); }
        else { frees++; over += v[4] < v[2]; }
    }
    NSLog(@"ordered %d, free %d of which %d began before the draw ended", ordered, frees, over);
    XCTAssertTrue(ordered >= 6 && frees >= 6, @"%@", self.text);
    NSString *said_ = [self read:@[]];
    [lines setArray:@[ said_ ]];
    [self want:@"3 dumps"];
    [self want:@"each dispatch of the split encoders"];
    [self want:@"serial groups:64x64x1/8x8x1:P\\d+, groups:64x64x1/8x8x1:P\\d+, groups:32x1x1/8x1x1:P\\d+"];
    [self want:@"by thermal state"];
}
// scripts/gpudump.py on the lines so far.
- (NSString *)read:(NSArray<NSString *> *)more {
    NSURL *root = [NSURL fileURLWithPath:@__FILE__];
    for (int i = 0; i < 4; i++) root = root.URLByDeletingLastPathComponent;
    NSURL *log = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"gpudump-%@.log", NSUUID.UUID.UUIDString]]];
    [[@"[sp:Metal] gpudump: " stringByAppendingString:[self.text stringByReplacingOccurrencesOfString:@"\n" withString:@"\n[sp:Metal] gpudump: "]]
        writeToURL:log atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    NSTask *run = [NSTask new];
    NSPipe *out_ = [NSPipe pipe];
    run.executableURL = [NSURL fileURLWithPath:@"/usr/bin/python3"];
    run.arguments = [@[ [root URLByAppendingPathComponent:@"scripts/gpudump.py"].path, log.path ] arrayByAddingObjectsFromArray:more];
    run.standardOutput = run.standardError = out_;
    NSError *err = nil;
    XCTAssertTrue([run launchAndReturnError:&err], @"%@", err);
    NSData *all = [out_.fileHandleForReading readDataToEndOfFile];
    [run waitUntilExit];
    [NSFileManager.defaultManager removeItemAtURL:log error:NULL];
    NSString *text = [[NSString alloc] initWithData:all encoding:NSUTF8StringEncoding];
    XCTAssertEqual(run.terminationStatus, 0, @"%@", text);
    return text;
}

// A vertex stage can round to zero. It mustn't take a share of the next pass or fill the idle gap.
- (void)testRoundedStageTakesNoGPUTime {
    lines = [NSMutableArray arrayWithObjects:
        @"dump 1 begin at=60.0 thermal=0 full=0",
        @"times F2B0 gpu=0.000-4.000 E0=r:aa:V0.000-0.000:F0.000-1.000 E1=c:bb:C2.000-4.000",
        @"dump 1 end", nil];
    NSString *report = [self read:@[]];
    XCTAssertTrue([report containsString:@"3.00  all of the frame"], @"%@", report);
    XCTAssertTrue([report containsString:@"1.00  [1.0] shape aa"], @"%@", report);
    XCTAssertTrue([report containsString:@"2.00  [1.0] shape bb"], @"%@", report);
}

// Frames that ran while another one did are long because of it, not of how they were split: they aren't compared.
- (void)testFramesThatOverlapAreNotCompared {
    NSArray<NSString *> *(^dump)(int, NSArray<NSString *> *) = ^(int n, NSArray<NSString *> *spans) {
        NSMutableArray *out_ = [NSMutableArray arrayWithObject:[NSString stringWithFormat:@"dump %d begin at=60.0 thermal=0 full=0 split=1", n]];
        for (NSUInteger i = 0; i < spans.count; i++) {
            [out_ addObject:[NSString stringWithFormat:@"frame F%lu kind=%@", i + 2, @[ @"control", @"ordered", @"free", @"control" ][i]]];
            [out_ addObject:[NSString stringWithFormat:@"times F%luB0 gpu=0.000-1.000 E0=r:aa:F%@", i + 2, spans[i]]];
        }
        return [out_ arrayByAddingObject:[NSString stringWithFormat:@"dump %d end", n]];
    };
    // The first frame of dump 1 is a catch-up: 24 ms, 8 of them beside the next one.
    NSArray *late = dump(1, @[ @"0.000-24.000", @"16.000-30.000", @"32.000-45.000", @"48.000-62.000" ]);
    NSArray *normal = dump(2, @[ @"0.000-15.000", @"16.000-30.500", @"32.000-46.250", @"48.000-63.000" ]);
    lines = [[late arrayByAddingObjectsFromArray:normal] mutableCopy];
    NSString *report = [self read:@[]];
    [lines setArray:@[ report ]];
    [self want:@"GPU busy in a whole frame:  control 15\\.000 \\(14\\.000 to 15\\.000, the range; 3\\)   ordered 14\\.500 \\(14\\.500 to 14\\.500, the range; 1\\)   free 13\\.625 "];
    [self want:@"ordered less control, by dump: -0\\.500 \\(-0\\.500 to -0\\.500, the range; 1\\)"];
    [self want:@"free less control, by dump: -0\\.875 \\(-1\\.000 to -0\\.750, the range; 2\\)"];
    [self want:@"2 frames ran beside another one \\(F2, F3 of dump 1\\): left out here"];
    // A GPU that never catches up leaves nothing to compare, and the report says that instead.
    lines = [dump(1, @[ @"0.000-20.000", @"16.000-36.000", @"32.000-52.000", @"48.000-68.000" ]) mutableCopy];
    report = [self read:@[]];
    XCTAssertFalse([report containsString:@"GPU busy in a whole frame"], @"%@", report);
    [lines setArray:@[ report ]];
    [self want:@"4 frames ran beside another one \\(F2, F3, F4, F5 of dump 1\\): left out here"];
}

// The same work takes longer at a lower clock. Draws that are the same in every frame, and ran alone, show it.
- (void)testFixedDrawsShowTheClock {
    NSMutableArray *all = [NSMutableArray array];
    // sig cc is a fixed draw, dd one that compute ran beside in one frame, ee one that isn't a single triangle.
    [all addObjectsFromArray:@[ @"dump 1 begin at=60.0 thermal=0 full=0 split=1",
        @"shape cc render F2B0E1 sig=cc draws=1 inst=1 vtx=3 c0=T1.0.0:f80:192x128:clear<-:store", @"shape dd render F2B0E2 sig=dd draws=1 inst=1 vtx=3 c0=T1.0.0:f115:192x128:clear<-:store",
        @"shape ee render F2B0E0 sig=ee draws=7 inst=7 vtx=3 c0=T1.0.0:f115:192x128:clear<-:store",
        @"frame F2 kind=control", @"times F2B0 gpu=0.000-1.000 E0=r:ee:F0.000-8.000 E1=r:cc:F8.000-10.000 E2=r:dd:F10.000-11.000 E3=c:bb:C10.000-12.000",
        @"frame F3 kind=ordered", @"times F3B0 gpu=0.000-1.000 E0=r:ee:F20.000-26.000 E1=r:cc:F26.000-27.000 E2=r:dd:F27.000-28.000 E3=c:bb:C28.000-29.000",
        @"dump 1 end" ]];
    lines = all;
    NSString *report = [self read:@[]];
    [lines setArray:@[ report ]];
    [self want:@"the GPU's clock, by 1 draws "];
    [self want:@"dump 1:  F2 control 12\\.000 / 2\\.000 = 6\\.00   F3 ordered 9\\.000 / 1\\.000 = 9\\.00\n"];
    // Busy it was 3 ms less; at one clock it's 1.5 times the work.
    [self want:@"ordered less control, by dump: -3\\.000 [^\n]*\n +at one clock: 4\\.500 "];
}

// When the dumps come: 45 minutes, closer together as the heat changes, and never without end.
- (void)testPlan {
    for (int s = 0; s < 3; s++) {
        spd_every = (double[]){60, 20, 1000}[s];
        spd_said = 0;
        spd_plan_new();
        NSMutableArray<NSNumber *> *at = [NSMutableArray array], *hot = [NSMutableArray array];
        int full = 0, state = 0;
        double busy = 0;
        for (double t = 0; t < 7200; t += 1 / 60.) {
            state = t < 700 ? 0 : t < 1500 ? 1 : t < 1505 ? 2 : 3;
            spd_plan_heat(t, state);
            if (t < busy) continue;
            char why = spd_plan_over() ? 0 : spd_plan_due(t);
            if (!why) continue;
            full += spd_plan_take(t, why);
            [why == 'h' ? hot : at addObject:@(t)];
            busy = spd_plan.last = t + 2;
        }
        XCTAssertEqual(at.count, s == 2 ? 7u : (NSUInteger)SPD_DUMPS);
        XCTAssertEqualWithAccuracy(at[0].doubleValue, spd_every, .1);
        if (s < 2) XCTAssertGreaterThan(at.lastObject.doubleValue, 30 * 60);
        XCTAssertEqualWithAccuracy(hot[0].doubleValue, 700, 12);
        XCTAssertTrue(hot.count >= 10 && hot.count <= 12, @"%@", hot);
        int near = 0;
        for (NSNumber *n in hot) near += n.doubleValue > 1500 && n.doubleValue < 1700;
        XCTAssertGreaterThanOrEqual(near, 5);
        XCTAssertLessThanOrEqual(full, SPD_DUMPS / SPD_FULL + 4);
    }
    // A state that flaps all day uses up its own dumps, not the regular ones.
    spd_every = 60;
    spd_plan_new();
    int n[2] = {0};
    for (double t = 0; t < 7200; t++) {
        spd_plan_heat(t, (int)(t / 15) & 1);
        char why = spd_plan_over() ? 0 : spd_plan_due(t);
        if (why) { n[why == 'h']++; spd_plan_take(t, why); spd_plan.last = t + 1; }
    }
    XCTAssertEqual(n[0], SPD_DUMPS);
    XCTAssertEqual(n[1], SPD_HEATS);
    // And the log's size.
    spd_plan_new();
    spd_said = SPD_LOG_SHORT;
    XCTAssertFalse(spd_plan_over());
    XCTAssertFalse(spd_plan_take(60, 'r'));
    spd_said = SPD_LOG_STOP;
    XCTAssertTrue(spd_plan_over());
}

// A pass that ran out of room for its geometry starts to draw before its vertices are done. On an M4 that was so for
// every pass Metal itself failed for it (memoryless targets, "Too much geometry").
- (void)testReaderSeesAPassInParts {
    NSArray *(^dump)(NSString *) = ^(NSString *fragment) {
        return @[ @"dump 1 begin at=60.0 thermal=0 full=1", @"buffer F2B0 queue=1 gpu=0.000-9.000 status=4 encoders=1 waits=0 signals=0",
                  [NSString stringWithFormat:@"render F2B0E0 V=0.000-4.000 F=%@ sig=aa draws=9 inst=9 vtx=9000000 pso=1/1 view=8x8 scissored=0 c0=T1.0.0:f80:8x8:clear<-:store>unused", fragment], @"dump 1 end" ];
    };
    lines = [dump(@"2.500-9.000") mutableCopy];
    [lines setArray:@[ [self read:@[]] ]];
    [self want:@"F2B0E0 drew before its 9000000 vertices were done"];
    lines = [dump(@"4.000-9.000") mutableCopy];
    XCTAssertFalse([[self read:@[]] containsString:@"drew before"]);
}

// Passes whose inputs repeat or not, from one ring of shared memory that every frame writes at another place.
enum { RING = 65536, STILL = 0, MOVES, MESH, MESH_MOVES, PRIVATE, MANY, INPUT_PASSES };
- (NSArray<NSData *> *)inputFrames:(int)n {
    id<MTLRenderPipelineState> full = [self pipeline:@"vs" :@"fs" change:nil], meshed = [self pipeline:@"vm" :@"fs" change:^(MTLRenderPipelineDescriptor *d) {
        d.vertexDescriptor.attributes[0].format = MTLVertexFormatFloat2;
        d.vertexDescriptor.layouts[0].stride = 8;
    }];
    id<MTLBuffer> ring = [dev newBufferWithLength:RING * 4 options:0], pictures = [dev newBufferWithLength:W * H * 4 * INPUT_PASSES options:0];
    const float corners[] = {-1, -1, 3, -1, -1, 3};
    id<MTLBuffer> fixed = [dev newBufferWithLength:24 options:MTLResourceStorageModePrivate], from = [dev newBufferWithBytes:corners length:24 options:0];
    const uint16_t order[] = {0, 1, 2};
    NSMutableArray *r = [NSMutableArray array];
    for (int f = 0; f < n; f++) @autoreleasepool {
        id<CAMetalDrawable> d = [layer nextDrawable];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromBuffer:bytes sourceOffset:0 sourceBytesPerRow:W * 4 sourceBytesPerImage:W * H * 4 sourceSize:MTLSizeMake(W, H, 1) toTexture:asset destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b copyFromBuffer:from sourceOffset:0 toBuffer:fixed destinationOffset:0 size:24];
        [b endEncoding];
        NSUInteger base = (f % 4) * RING;
        uint8_t *to = (uint8_t *)ring.contents + base;
        memset(to, f, RING);  // what no draw reads is never the same
        for (int p = 0; p < INPUT_PASSES; p++) {
            const NSUInteger at = base + p * 4096;
            id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(color, MTLLoadActionClear, MTLStoreActionStore)];
            BOOL mesh = p == MESH || p == MESH_MOVES || p == PRIVATE;
            [e setRenderPipelineState:mesh ? meshed : full];
            [e setFragmentTexture:asset atIndex:0];
            [e setFragmentBuffer:ring offset:0 atIndex:0];
            [e setFragmentBufferOffset:at atIndex:0];
            if (mesh) {
                [e setVertexBuffer:p == PRIVATE ? fixed : ring offset:p == PRIVATE ? 0 : at + 1024 atIndex:0];
                [e setVertexBytes:&(float){1} length:4 atIndex:1];
                [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:3 indexType:MTLIndexTypeUInt16 indexBuffer:ring indexBufferOffset:at + 2048];
            } else {
                [e setVertexBuffer:ring offset:at atIndex:0];
                for (int i = 0; i < (p == MANY ? SPI_DRAWS + 1 : 1); i++) [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
            [e endEncoding];
            b = [cb blitCommandEncoder];
            [b copyFromTexture:color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:pictures destinationOffset:W * H * 4 * p destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4];
            [b endEncoding];
        }
        [cb presentDrawable:d];
        for (int p = 0; p < INPUT_PASSES; p++) {  // only now, as a client may: what counts is what's there at the commit
            *(float *)(void *)(to + p * 4096) = p == MOVES ? f * .37f : .5f;
            memcpy(to + p * 4096 + 1024, corners, 24);
            if (p == MESH_MOVES) *(float *)(void *)(to + p * 4096 + 1024) += f % 7 * .1f;
            memcpy(to + p * 4096 + 2048, order, 6);
        }
        [cb commit];
        [cb waitUntilCompleted];
        XCTAssertEqual(cb.status, MTLCommandBufferStatusCompleted, @"%@", cb.error);
        [r addObject:[NSData dataWithBytes:pictures.contents length:pictures.length]];
    }
    return r;
}
- (void)testInputs {
    XCTSkipUnless([dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary], @"no GPU times here");
    const int n = SPD_TIMED + SPD_WATCH + 20;
    NSArray<NSData *> *before = [self inputFrames:n];
    for (const char *const *s = (const char *const[]){"0.001", "0.001,split", NULL}; *s; s++) {
        [self install:*s];
        NSArray<NSData *> *with = [self inputFrames:n];
        for (int i = 0; i < n; i++) XCTAssertTrue([before[i] isEqual:with[i]], @"frame %d", i);
        [self waitForDump:1];
        NSMutableDictionary<NSString *, NSString *> *given = [NSMutableDictionary dictionary];
        for (NSString *l in lines) if ([l hasPrefix:@"inputs "]) given[[l componentsSeparatedByString:@" "][1]] = [l componentsSeparatedByString:@" "][2];
        XCTAssertEqual(given.count, 2u * (INPUT_PASSES - 1), @"%@", given);  // two frames, and not the pass of too many draws
        // A blit after each pass, and one first. The pictures are the witness: a pass is the same where its picture is.
        for (int p = 0; p < MANY; p++) {
            NSString *a = given[[NSString stringWithFormat:@"F2B0E%d", 1 + 2 * p]], *b = given[[NSString stringWithFormat:@"F3B0E%d", 1 + 2 * p]];
            XCTAssertNotNil(a);
            BOOL moves = p == MOVES || p == MESH_MOVES;
            XCTAssertEqual([a isEqual:b], !moves, @"pass %d: %@ and %@", p, a, b);
            XCTAssertFalse([a containsString:@"?"], @"%@", a);
            NSRange part = NSMakeRange(W * H * 4 * p, W * H * 4);
            XCTAssertEqual([[before[2] subdataWithRange:part] isEqual:[before[3] subdataWithRange:part]], !moves);
        }
        [self want:@"inputs F2B0E1 [0-9a-f]{8}:P\\d+,ft0/T\\d+,v0/4/[0-9a-f]{4},f0/4/[0-9a-f]{4}\n"];
        [self want:@"inputs F2B0E5 [0-9a-f]{8}:P\\d+,ft0/T\\d+,i0/6/[0-9a-f]{4},v0/24/[0-9a-f]{4}\\.[0-9a-f]{4},v1/4/[0-9a-f]{4},f0/4/[0-9a-f]{4}\n"];
        [self want:@"inputs F2B0E9 [0-9a-f]{8}:P\\d+,v0/U\\d+\\+0,ft0/"];
        [lines setArray:@[ [self read:@[]] ]];
        [self want:@"given the same as in the frame before, over 1 pairs of frames"];
        [self want:@"same in 1 of 1  render 192x128 RGBA8, 1 draws, 3 vertices[^\n]*\n"];
        [self want:@"same in 0 of 1  render [^\n]*, number 2 of these; differs: v0: 1 of 1 rows of its 4 bytes \\(0\\); f0: 1 of 1 rows of its 4 bytes \\(0\\)\n"];
        [self want:@"same in 0 of 1  render [^\n]*, number 4 of these; differs: v0: 1 of 2 rows of its 24 bytes \\(0\\)\n"];
        [self tearDown];
    }
}

// A pair is compared only if neither frame ran beside another one, and never with a frame of another pair or dump.
- (void)testInputsOfLateFramesAreLeftOut {
    // Each frame: a pass that repeats, a compute encoder (in parts in the second frame), and two passes alike, of which the
    // second one's constants move. The third frame has only times.
    NSArray<NSString *> *(^dump)(int, NSArray<NSNumber *> *, double, NSString *) = ^(int n, NSArray<NSNumber *> *starts, double length, NSString *still) {
        NSMutableArray *o = [NSMutableArray arrayWithObject:[NSString stringWithFormat:@"dump %d begin at=60.0 thermal=0 full=1 split=1", n]];
        for (int i = 0; i < 3; i++) {
            const double t = starts[i].doubleValue, u = t + length;
            if (!i) [o addObjectsFromArray:@[
                [NSString stringWithFormat:@"render F2B0E0 F=%.3f-%.3f sig=aa draws=1 inst=1 vtx=3 pso=1/1 view=8x8 scissored=0 uses=T5:f c0=T1.0.0:f80:8x8:clear<-:store>tex T1.readby=F2B0E2+F3B0E0", t, u],
                [NSString stringWithFormat:@"compute F2B0E1 C=%.3f-%.3f sig=bb type=serial n=2 ops=8x8x1,8x8x1", u, u + 1],
                [NSString stringWithFormat:@"render F2B0E2 F=%.3f-%.3f sig=cc draws=1 inst=1 vtx=674 pso=1/1 view=8x8 scissored=0 uses=T1:f<F2B0E0 c0=T2.0.0:f115:8x8:clear<-:store>unused", u + 1, u + 2],
                [NSString stringWithFormat:@"render F2B0E3 F=%.3f-%.3f sig=cc draws=1 inst=1 vtx=674 pso=1/1 view=8x8 scissored=0 uses=T1:f<F2B0E0 c0=T2.0.1:f115:8x8:clear<-:store>unused", u + 2, u + 3] ]];
            else [o addObject:[NSString stringWithFormat:@"times F%dB0 gpu=%.3f-%.3f E0=r:aa:F%.3f-%.3f E1p1=co:bb:C%.3f-%.3f E1p2=co:bb:C%.3f-%.3f E2=r:cc:F%.3f-%.3f E3=r:cc:F%.3f-%.3f",
                i + 2, t, u + 3, t, u, u, u + .5, u + .5, u + 1, u + 1, u + 2, u + 2, u + 3]];
            if (i < 2) [o addObjectsFromArray:@[
                [NSString stringWithFormat:@"inputs F%dB0E0 %@:P1,ft0/T5,f0/4/ab12", i + 2, i ? still : @"0000000a"],
                [NSString stringWithFormat:@"inputs F%dB0E2 0000000b:P1,ft0/T1,v0/32/ab12.cd34", i + 2],
                [NSString stringWithFormat:@"inputs F%dB0E3 0000000%c:P1,ft0/T1,v0/32/ab12.%@", i + 2, i ? 'd' : 'c', i ? @"0002" : @"0001"] ]];
        }
        return [o arrayByAddingObject:[NSString stringWithFormat:@"dump %d end", n]];
    };
    NSString *(^report)(NSArray *) = ^(NSArray<NSArray *> *dumps) {
        lines = [NSMutableArray array];
        for (NSArray *d in dumps) [lines addObjectsFromArray:d];
        NSString *r = [self read:@[ @"--pass", @"F2B0E0" ]];
        lines = [@[ r ] mutableCopy];
        return r;
    };
    NSArray *normal = dump(1, @[ @0, @16, @32 ], 2, @"0000000a");
    // Late: the first frame runs into the second, and the second into a third that has no inputs. What they were given
    // differs from the normal dump, so counting either would show.
    NSArray *first = dump(2, @[ @0, @10, @40 ], 9, @"0000000e"), *second = dump(3, @[ @0, @16, @26 ], 9, @"0000000e");
    report(@[ normal, first, second ]);
    [self want:@"given the same as in the frame before, over 1 pairs of frames"];
    [self want:@"\n   2\\.000  2\\.000  same in 1 of 1  render 8x8 BGRA8, 1 draws, 3 vertices\n"];
    [self want:@"\n   1\\.000  1\\.000  same in 1 of 1  render 8x8 RGBA16F, 1 draws, 674 vertices; made by the GPU: T1\n"];
    [self want:@"\n   1\\.000  1\\.000  same in 0 of 1  render 8x8 RGBA16F, 1 draws, 674 vertices, number 2 of these; differs: v0: 1 of 2 rows of its 32 bytes \\(1\\)\n"];
    [self want:@"\n  2 pairs left out, as one or both frames ran beside another one \\(F2 and F3 of dump 2; F2 and F3 of dump 3\\)\n"];
    [self want:@"then read by F2B0E2\\+F3B0E0"];  // and the inputs' lines leave a pass's readers alone
    XCTAssertFalse([report(@[ normal ]) containsString:@"pairs left out"]);
    // Nothing but late ones: said, not shown as a normal pair.
    NSString *late = report(@[ first ]);
    XCTAssertFalse([late containsString:@"same in"], @"%@", late);
    [self want:@"over 0 pairs of frames[^\n]*\n  1 pairs left out, [^\n]* \\(F2 and F3 of dump 2\\)\\. None is left to compare\n"];
}
@end

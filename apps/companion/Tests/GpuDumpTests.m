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

- (void)tearDown {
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
    lines = [NSMutableArray array];
    setenv("SP_GPU_DUMP", setting, 1);
    // As a new process starts: every hook, and the dump's own state.
    spd_nasks = 0;
    spd_unhooked = 0;
    spd_due = 0;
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
    run.arguments = @[ [root URLByAppendingPathComponent:@"scripts/gpudump.py"].path, log.path, @"--pass", @"F2B0E1", @"--pass", @"F2B0E2" ];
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
@end

// Times shims/metal/spcolordraw.m on this Mac: made-up passes with our own shaders, and the calls a client makes around
// a colour copy, with the shim's hooks off the classes, on them with nothing held, and drawing. README.md has the numbers.
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <pthread/qos.h>

static struct { Method m; IMP fn, was; } hooks[32];
static int nhooks;
static void spdd_say(NSString *s) { fprintf(stderr, "%s\n", s.UTF8String); }
static void spcd_say(NSString *s) { fprintf(stderr, "%s\n", s.UTF8String); }
#define SPDD_TEST
#define SPDD_HOOKED(method, orig) (hooks[nhooks].m = method, hooks[nhooks].fn = fn, hooks[nhooks++].was = *orig)
#pragma clang diagnostic ignored "-Wcomma"
#include "../../shims/metal/spdepthdraw.m"
#include "../../shims/metal/spcolordraw.m"
#include "../depthdraw/measure.h"

enum { W = 1902, H = 1338, REP = 8 };
static void set_arm(int arm) {
    for (int i = 0; i < nhooks; i++) method_setImplementation(hooks[i].m, arm ? hooks[i].fn : hooks[i].was);
    atomic_store(&spcd_on, arm == 2);
}

static NSString *const source = @"#include <metal_stdlib>\n using namespace metal;\n"
    "static uint hh(uint x) { x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; return x ^ (x >> 16); }\n"
    "static float r(uint x) { return float(hh(x) >> 8) / 16777216.0; }\n"
    "struct V { float4 p [[position]]; };\n"
    "vertex V full(uint i [[vertex_id]]) { V o; o.p = float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, .5, 1); return o; }\n"
    "fragment float4 fill(V v [[stage_in]], constant uint &noise [[buffer(0)]]) { uint2 q = uint2(v.p.xy); uint h = q.x + q.y * 1902; float2 u = v.p.xy / 200;\n"
    "  return float4(sin(u.x), cos(u.y), sin(u.x + u.y), 1) * .5 + .5 + (noise ? 1 : .03) * float4(r(h), r(h + 1), r(h + 2), 0); }\n"
    "fragment half4 tone(V v [[stage_in]], texture2d<half> t [[texture(0)]], texture2d<half> b [[texture(1)]]) { constexpr sampler s(filter::linear); half4 c = t.read(uint2(v.p.xy)) + b.sample(s, v.p.xy / float2(1902, 1338)) * .05h;\n"
    "  c.rgb = c.rgb * (2.5h * c.rgb + .03h) / (c.rgb * (2.4h * c.rgb + .6h) + .14h); return c; }\n"
    "fragment half4 grade(V v [[stage_in]], texture2d<half> t [[texture(0)]]) { half4 c = t.read(uint2(v.p.xy)); half l = dot(c.rgb, half3(.3h, .6h, .1h)); return half4(mix(half3(l), c.rgb, 1.1h), c.a); }\n";

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> lib;
static id<MTLTexture> S, D, X, bloom, Z, small, half_z;
static id<MTLRenderPipelineState> fill, tone, grade, tiny;
static const MTLPixelFormat RGBA = MTLPixelFormatRGBA16Float, ZF = MTLPixelFormatDepth32Float_Stencil8;
static BOOL part;  // the next pass draws over only a third of S, not all of it

static id<MTLTexture> texture(MTLPixelFormat f, int w, int h, MTLTextureUsage u) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = u, d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}
static id<MTLRenderPipelineState> pipeline(NSString *f, BOOL depth) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"full"], d.fragmentFunction = [lib newFunctionWithName:f];
    d.colorAttachments[0].pixelFormat = RGBA;
    if (depth) d.depthAttachmentPixelFormat = d.stencilAttachmentPixelFormat = ZF;
    NSError *e;
    id p = [dev newRenderPipelineStateWithDescriptor:d error:&e];
    if (!p) { NSLog(@"%@", e); exit(1); }
    return p;
}
static MTLRenderPassDescriptor *pass(id<MTLTexture> c, MTLLoadAction cl, id<MTLTexture> z, MTLLoadAction zl) {
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.colorAttachments[0].texture = c, p.colorAttachments[0].loadAction = cl, p.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (!z) return p;
    p.depthAttachment.texture = p.stencilAttachment.texture = z;
    p.depthAttachment.loadAction = p.stencilAttachment.loadAction = zl;
    p.depthAttachment.storeAction = p.stencilAttachment.storeAction = MTLStoreActionStore;
    return p;
}
static void full_screen(id<MTLRenderCommandEncoder> e, id p) { [e setRenderPipelineState:p]; [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; }

// The pass, the copy of it, and the pass that goes on in the first one's target, reading the copy.
static void three(id<MTLCommandBuffer> cb) {
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(S, MTLLoadActionDontCare, nil, 0)];
    [e setFragmentTexture:X atIndex:0];
    [e setFragmentTexture:bloom atIndex:1];
    full_screen(e, tone);
    [e endEncoding];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:S sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toTexture:D destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [b endEncoding];
    e = [cb renderCommandEncoderWithDescriptor:pass(S, MTLLoadActionLoad, Z, MTLLoadActionLoad)];
    [e setFragmentTexture:D atIndex:0];
    if (part) [e setScissorRect:(MTLScissorRect){0, 0, W, H / 3}];
    full_screen(e, grade);
    [e endEncoding];
}
// As the game has the calls to: from a descriptor, retaining nothing. RETAINED=1 for the other kind.
static id<MTLCommandBuffer> buffer(void) {
    static MTLCommandBufferDescriptor *d;
    if (!d) d = [MTLCommandBufferDescriptor new], d.retainedReferences = getenv("RETAINED") != NULL;
    return [queue commandBufferWithDescriptor:d];
}
static id<MTLCommandBuffer> run(int reps) {
    id<MTLCommandBuffer> cb = buffer();
    for (int i = 0; i < reps; i++) three(cb);
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) { NSLog(@"%@", cb.error); exit(1); }
    return cb;
}

// As many encoders as a busy frame of the game has, 16 command buffers with 78 render passes, half with depth, 9 compute
// passes, and 5 of copies; the last has the three passes above. Returns the thread's CPU time, us.
static double frame_cpu(void) {
    uint64_t t = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    id<MTLCommandBuffer> cb = nil;
    for (int i = 0; i < 16; i++) @autoreleasepool {
        cb = buffer();
        for (int k = 0; k < 5 - 2 * (i == 15); k++) {
            id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(small, MTLLoadActionLoad, k & 1 ? half_z : nil, MTLLoadActionLoad)];
            if (!(k & 1)) for (int d = 0; d < 6; d++) full_screen(e, tiny);
            [e endEncoding];
        }
        if (i < 9) [[cb computeCommandEncoder] endEncoding];
        if (i % 4 == 1) {
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b copyFromTexture:X toTexture:D];
            [b endEncoding];
        }
        if (i == 15) three(cb);
        [cb commit];
    }
    double us = (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - t) / 1e3;
    while (cb.status < MTLCommandBufferStatusCompleted) {}
    return us;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        dev = MTLCreateSystemDefaultDevice();
        queue = [dev newCommandQueue];
        setenv("SP_COLOR_DRAW", "1", 1);
        spcd_install(dev);
        while (!atomic_load(&spcd_ready)) usleep(1000);
        if (atomic_load(&spcd_ready) < 0) return 1;
        NSError *err;
        if (!(lib = [dev newLibraryWithSource:source options:nil error:&err])) { NSLog(@"%@", err); return 1; }
        fill = pipeline(@"fill", NO), tone = pipeline(@"tone", NO), grade = pipeline(@"grade", YES), tiny = fill;
        // The game's own usage bits, which decide how Metal may compress each.
        S = texture(RGBA, W, H, 7), D = texture(RGBA, W, H, 5), X = texture(RGBA, W, H, 5), Z = texture(ZF, W, H, 0x15), bloom = texture(MTLPixelFormatRGBA16Float, W / 2, H / 2, 5);
        small = texture(RGBA, 64, 64, 5), half_z = texture(ZF, 64, 64, 0x15);
        const char *what = argc > 1 ? argv[1] : "all";
        BOOL all = !strcmp(what, "all"), gpu = all || !strcmp(what, "gpu"), energy = (all || !strcmp(what, "energy")) && energy_open(), cpu = all || !strcmp(what, "cpu");
        static double v[ARMS][256];
        for (int k = 0; k < 3; k++) {
            uint32_t noise = k == 1;
            part = k == 2;
            printf("%s, %s\n", dev.name.UTF8String, part ? "smooth surfaces, the next pass over a third of the target" : noise ? "noise, which doesn't compress" : "smooth surfaces");
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            for (id<MTLTexture> t in @[X, bloom]) {
                id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(t, MTLLoadActionDontCare, nil, 0)];
                [e setFragmentBytes:&noise length:sizeof noise atIndex:0];
                full_screen(e, fill);
                [e endEncoding];
            }
            [[cb renderCommandEncoderWithDescriptor:pass(nil, 0, Z, MTLLoadActionClear)] endEncoding];
            [cb commit];
            set_arm(2);
            for (int i = 0; i < 6; i++) { run(1); usleep(50000); }
            uint32_t before = atomic_load(&spcd_count[SPCD_DRAWN]);
            run(REP);
            if (atomic_load(&spcd_count[SPCD_DRAWN]) - before != REP) { printf("the copies weren't drawn: %s\n", spcd_counts().UTF8String); return 1; }

            enum { TIMED = 41, PACED = 15 };
            for (int r = -4; gpu && r < TIMED; r++) for (int i = 0; i < ARMS; i++) @autoreleasepool {
                int a = r & 1 ? ARMS - 1 - i : i;
                set_arm(a);
                cb = run(REP);
                if (r >= 0) v[a][r] = (cb.GPUEndTime - cb.GPUStartTime) * 1e3 / REP;
            }
            if (gpu) report("GPU ms, of the two passes and the copy", v, TIMED);
            for (int r = -1; energy && r < PACED; r++) for (int i = 0; i < ARMS; i++) {
                int a = r & 1 ? ARMS - 1 - i : i;
                set_arm(a);
                CFDictionaryRef from = take(subscription, channels, NULL);
                double t = CACurrentMediaTime();
                for (int f = 0; f < 30; f++) @autoreleasepool {
                    run(REP);
                    double due = t + (f + 1) / 30. - CACurrentMediaTime();
                    if (due > 0) usleep(due * 1e6);
                }
                CFDictionaryRef to = take(subscription, channels, NULL);
                if (r >= 0) v[a][r] = joules(from, to) * 1e3 / 30 / REP;
                CFRelease(from), CFRelease(to);
            }
            if (energy) report("GPU mJ, of the same, 30 times 8 a second", v, PACED);
        }
        // On a fast core throughout, and warm: the thread's QoS, and no sleep between frames.
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        enum { FRAMES = 251 };
        for (int r = -100; cpu && r < FRAMES; r++) for (int i = 0; i < ARMS; i++) @autoreleasepool {
            int a = r & 1 ? ARMS - 1 - i : i;
            set_arm(a);
            double us = frame_cpu();
            if (r >= 0) v[a][r] = us;
        }
        if (cpu) report("CPU us, a frame of the game's number of passes", v, FRAMES);
    }
    return 0;
}

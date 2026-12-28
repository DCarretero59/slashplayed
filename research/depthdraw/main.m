// Times shims/metal/spdepthdraw.m on this Mac: made-up passes with our own shaders, and the calls a client makes around
// a depth copy, with the shim's hooks off the classes, on them with nothing taken, and taking. README.md has the numbers.
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <pthread/qos.h>

static struct { Method m; IMP fn, was; } hooks[32];
static int nhooks;
static void spdd_say(NSString *s) { fprintf(stderr, "%s\n", s.UTF8String); }
#define SPDD_TEST
#define SPDD_HOOKED(method, orig) (hooks[nhooks].m = method, hooks[nhooks].fn = fn, hooks[nhooks++].was = *orig)
#pragma clang diagnostic ignored "-Wcomma"
#include "../../shims/metal/spdepthdraw.m"

enum { W = 1902, H = 1338, REP = 8, ARMS = 3 };
static const char *const arm_names[ARMS] = {"no hooks", "hooks, off", "hooks, on"};
static void set_arm(int arm) {
    for (int i = 0; i < nhooks; i++) method_setImplementation(hooks[i].m, arm ? hooks[i].fn : hooks[i].was);
    atomic_store(&spdd_on, arm == 2);
}

static NSString *const source = @"#include <metal_stdlib>\n using namespace metal;\n"
    "static uint hh(uint x) { x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; return x ^ (x >> 16); }\n"
    "static float r(uint x) { return float(hh(x) >> 8) / 16777216.0; }\n"
    "struct P { uint seed; float size, x1, y1; uint noise; };\n"
    "struct V { float4 p [[position]]; float4 c; };\n"
    "vertex V full(uint i [[vertex_id]]) { V o; o.p = float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, .5, 1); o.c = 1; return o; }\n"
    "vertex V tri(uint i [[vertex_id]], constant P &p [[buffer(0)]]) { uint t = i / 3 + p.seed * 104729, k = i % 3; float2 at = float2(p.x1 * r(t * 4), p.y1 * r(t * 4 + 1)) + float2(k == 1 ? p.size : 0, k == 2 ? p.size * 1.4 : 0);\n"
    "  V o; o.p = float4(at * 2 - 1, .1 + .8 * r(t * 4 + 2) + .02 * k, 1); o.c = float4(r(t), r(t + 1), r(t + 2), .5); return o; }\n"
    "fragment float4 lit(V v [[stage_in]], texture2d<float> t [[texture(0)]]) { constexpr sampler s(filter::linear); float4 a = 0; for (int i = 0; i < 4; i++) a += t.sample(s, v.p.xy / float2(1902, 1338) + i * .003); return v.c * .7 + a * .05; }\n"
    "struct G { float a [[color(0)]]; float4 b [[color(1)]], c [[color(2)]], d [[color(3)]]; };\n"
    "fragment G four(V v [[stage_in]]) { G g; g.a = v.p.z; g.b = v.c; g.c = v.c * 2; g.d = v.c * 3; return g; }\n"
    "fragment float4 use(V v [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<float> u [[texture(1)]]) { uint2 p = uint2(v.p.xy); float g = u.read(p).x; if (g == 0 && ((p.x >> 7) & 1)) discard_fragment();\n"
    "  return t.read(min(p + uint2(g * 8), uint2(1901, 1337))) * .99 + g * .001; }\n"
    "struct D { float d [[depth(any)]]; uint s [[stencil]]; };\n"
    "fragment D fill_depth(V v [[stage_in]], constant P &p [[buffer(0)]]) { uint2 q = uint2(v.p.xy); uint h = q.x + q.y * 1902, b = q.x / 24 + q.y / 24 * 97; D o; o.d = p.noise ? r(h) : saturate(r(b) * .8 + .0001 * float(q.x % 24) + .00007 * float(q.y % 24)); o.s = p.noise ? hh(h) & 255 : hh(b) & 3; return o; }\n"
    "fragment float4 fill_colour(V v [[stage_in]], constant P &p [[buffer(0)]]) { uint2 q = uint2(v.p.xy); uint h = q.x + q.y * 1902; float2 u = v.p.xy / 200; return float4(sin(u.x), cos(u.y), sin(u.x + u.y), 1) * .5 + .5 + (p.noise ? 1 : .03) * float4(r(h), r(h + 1), r(h + 2), 0); }\n";
typedef struct { uint32_t seed; float size, x1, y1; uint32_t noise; } P;

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> lib;
static id<MTLTexture> C, C3, G[4], Z, Z2, small, half_z;
static id<MTLRenderPipelineState> lit, four, use, fill_c, fill_d, tiny;
static id<MTLDepthStencilState> less, fill;
static const MTLPixelFormat RGBA = MTLPixelFormatRGBA16Float, ZF = MTLPixelFormatDepth32Float_Stencil8;

static id<MTLTexture> texture(MTLPixelFormat f, int w, int h, MTLTextureUsage u) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = u, d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}
static id<MTLRenderPipelineState> pipeline(NSString *v, NSString *f, int n, const MTLPixelFormat *c, BOOL depth, BOOL blend) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:v], d.fragmentFunction = [lib newFunctionWithName:f];
    for (int i = 0; i < n; i++) d.colorAttachments[i].pixelFormat = c[i], d.colorAttachments[i].blendingEnabled = blend, d.colorAttachments[i].destinationRGBBlendFactor = blend ? MTLBlendFactorOne : MTLBlendFactorZero;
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
static MTLRenderPassDescriptor *water_pass(void) {
    MTLRenderPassDescriptor *p = pass(G[0], MTLLoadActionClear, Z2, MTLLoadActionLoad);
    for (int i = 1; i < 4; i++) p.colorAttachments[i].texture = G[i], p.colorAttachments[i].loadAction = MTLLoadActionClear, p.colorAttachments[i].storeAction = MTLStoreActionStore;
    return p;
}
static void triangles(id<MTLRenderCommandEncoder> e, id p, int draws, int verts, P k) {
    [e setRenderPipelineState:p];
    [e setDepthStencilState:less];
    for (int i = 0; i < draws; i++) {
        k.seed = k.seed * 1000 + i;
        [e setVertexBytes:&k length:sizeof k atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:verts];
    }
}
static void full_screen(id<MTLRenderCommandEncoder> e, id p) { [e setRenderPipelineState:p]; [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; }

// The scene drawn, both copies, the pass that loads the depth copy, and the one that reads the colour copy.
static void copies(id<MTLCommandBuffer> cb, int n) {
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(C, MTLLoadActionLoad, Z, MTLLoadActionLoad)];
    [e setFragmentTexture:C3 atIndex:0];
    triangles(e, lit, 154, 402, (P){n, .012, 1, .5});
    [e endEncoding];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:C toTexture:C3];
    [b copyFromTexture:Z toTexture:Z2];
    [b endEncoding];
    e = [cb renderCommandEncoderWithDescriptor:water_pass()];
    triangles(e, four, 1, 48, (P){n, .25, .6, .4});
    [e endEncoding];
    e = [cb renderCommandEncoderWithDescriptor:pass(C, MTLLoadActionLoad, nil, 0)];
    [e setFragmentTexture:C3 atIndex:0];
    [e setFragmentTexture:G[0] atIndex:1];
    full_screen(e, use);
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
    for (int i = 0; i < reps; i++) copies(cb, i);
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) { NSLog(@"%@", cb.error); exit(1); }
    return cb;
}

// As many encoders as a busy frame of the game has, 16 command buffers with 78 render passes, half with depth, 9 compute
// passes, and 5 of copies; one of those has the depth copy. Returns the thread's CPU time, us.
static double frame_cpu(void) {
    uint64_t t = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    id<MTLCommandBuffer> cb = nil;
    for (int i = 0; i < 16; i++) @autoreleasepool {
        cb = buffer();
        for (int k = 0; k < 5 - (i > 13); k++) {
            id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(small, MTLLoadActionLoad, k & 1 ? half_z : nil, MTLLoadActionLoad)];
            if (!(k & 1)) for (int d = 0; d < 6; d++) full_screen(e, tiny);
            [e endEncoding];
        }
        if (i < 9) [[cb computeCommandEncoder] endEncoding];
        if (i % 4 == 1) {
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b copyFromTexture:C toTexture:C3];
            [b endEncoding];
        }
        if (i == 13) {
            id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
            [b copyFromTexture:C toTexture:C3];
            [b copyFromTexture:Z toTexture:Z2];
            [b endEncoding];
            [[cb renderCommandEncoderWithDescriptor:water_pass()] endEncoding];
        }
        [cb commit];
    }
    double us = (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - t) / 1e3;
    while (cb.status < MTLCommandBufferStatusCompleted) {}
    return us;
}

// The chip's own count of the GPU's energy, J (IOReport: no public API, but it needs no root).
static CFMutableDictionaryRef channels;
static void *subscription;
static CFDictionaryRef (*take)(void *, CFMutableDictionaryRef, CFTypeRef), (*delta)(CFDictionaryRef, CFDictionaryRef, CFTypeRef);
static CFStringRef (*channel_name)(CFDictionaryRef), (*channel_unit)(CFDictionaryRef);
static int64_t (*channel_value)(CFDictionaryRef, int);
static BOOL energy_open(void) {
    void *h = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW);
    if (!h) return NO;
    CFDictionaryRef (*group)(CFStringRef, CFStringRef, uint64_t, uint64_t, uint64_t) = dlsym(h, "IOReportCopyChannelsInGroup");
    void *(*subscribe)(void *, CFMutableDictionaryRef, CFMutableDictionaryRef *, uint64_t, CFTypeRef) = dlsym(h, "IOReportCreateSubscription");
    take = dlsym(h, "IOReportCreateSamples"), delta = dlsym(h, "IOReportCreateSamplesDelta");
    channel_name = dlsym(h, "IOReportChannelGetChannelName"), channel_unit = dlsym(h, "IOReportChannelGetUnitLabel"), channel_value = dlsym(h, "IOReportSimpleGetIntegerValue");
    CFDictionaryRef c = group(CFSTR("Energy Model"), NULL, 0, 0, 0);
    if (!c) return NO;
    channels = CFDictionaryCreateMutableCopy(NULL, 0, c);
    CFMutableDictionaryRef got = NULL;
    subscription = subscribe(NULL, channels, &got, 0, NULL);
    return subscription != NULL;
}
static double joules(CFDictionaryRef a, CFDictionaryRef b) {
    NSDictionary *d = CFBridgingRelease(delta(a, b, NULL));
    double j = 0;
    for (id c in d[@"IOReportChannels"]) {
        if (![(__bridge id)channel_name((__bridge CFDictionaryRef)c) isEqual:@"GPU Energy"]) continue;
        NSString *u = [(__bridge NSString *)channel_unit((__bridge CFDictionaryRef)c) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        j += channel_value((__bridge CFDictionaryRef)c, 0) * ([u isEqual:@"nJ"] ? 1e-9 : [u isEqual:@"uJ"] ? 1e-6 : 1e-3);
    }
    return j;
}

static int by_value(const void *a, const void *b) { double x = *(double *)a, y = *(double *)b; return (x > y) - (x < y); }
static double at(double *v, int n, double p) {
    double s[256];
    memcpy(s, v, n * sizeof *s);
    qsort(s, n, sizeof *s, by_value);
    return s[(int)(p * (n - 1) + .5)];
}
static void report(const char *what, double v[ARMS][256], int n) {
    printf("  %s, median [quartiles], and the pairs' difference from no hooks\n", what);
    for (int a = 0; a < ARMS; a++) {
        double d[256];
        for (int i = 0; i < n; i++) d[i] = v[a][i] - v[0][i];
        printf("    %-11s %9.3f [%.3f %.3f]   %+.3f [%+.3f %+.3f]\n", arm_names[a], at(v[a], n, .5), at(v[a], n, .25), at(v[a], n, .75), at(d, n, .5), at(d, n, .25), at(d, n, .75));
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        dev = MTLCreateSystemDefaultDevice();
        queue = [dev newCommandQueue];
        setenv("SP_DEPTH_DRAW", "1", 1);
        spdd_install(dev);
        while (!atomic_load(&spdd_ready)) usleep(1000);
        if (atomic_load(&spdd_ready) < 0) return 1;
        NSError *err;
        if (!(lib = [dev newLibraryWithSource:source options:nil error:&err])) { NSLog(@"%@", err); return 1; }
        const MTLPixelFormat g[] = {MTLPixelFormatR32Float, RGBA, RGBA, RGBA};
        lit = pipeline(@"tri", @"lit", 1, &RGBA, YES, YES), four = pipeline(@"tri", @"four", 4, g, YES, NO), use = pipeline(@"full", @"use", 1, &RGBA, NO, NO);
        fill_c = pipeline(@"full", @"fill_colour", 1, &RGBA, NO, NO), fill_d = pipeline(@"full", @"fill_depth", 1, &RGBA, YES, NO), tiny = pipeline(@"full", @"fill_colour", 1, &RGBA, NO, NO);
        MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
        d.depthWriteEnabled = YES, d.depthCompareFunction = MTLCompareFunctionLessEqual;
        less = [dev newDepthStencilStateWithDescriptor:d];
        d.depthCompareFunction = MTLCompareFunctionAlways;
        d.frontFaceStencil.depthStencilPassOperation = d.backFaceStencil.depthStencilPassOperation = MTLStencilOperationReplace;
        fill = [dev newDepthStencilStateWithDescriptor:d];
        // The game's own usage bits, which decide how Metal may compress each.
        C = texture(RGBA, W, H, 7), C3 = texture(RGBA, W, H, 5), Z = texture(ZF, W, H, 0x15), Z2 = texture(ZF, W, H, 4);
        for (int i = 0; i < 4; i++) G[i] = texture(g[i], W, H, 5);
        small = texture(RGBA, 64, 64, 5), half_z = texture(ZF, 64, 64, 0x15);
        const char *part = argc > 1 ? argv[1] : "all";
        BOOL all = !strcmp(part, "all"), gpu = all || !strcmp(part, "gpu"), energy = (all || !strcmp(part, "energy")) && energy_open(), cpu = all || !strcmp(part, "cpu");
        static double v[ARMS][256];
        for (int noise = 0; noise < 2; noise++) {
            printf("%s, %s\n", dev.name.UTF8String, noise ? "noise, which doesn't compress" : "smooth surfaces");
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            P k = {.noise = noise};
            for (int i = 0; i < 2; i++) {
                id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass(i ? C : C3, MTLLoadActionClear, Z, MTLLoadActionClear)];
                [e setFragmentBytes:&k length:sizeof k atIndex:0];
                [e setDepthStencilState:fill];
                full_screen(e, fill_d);
                [e endEncoding];
                e = [cb renderCommandEncoderWithDescriptor:pass(i ? C : C3, MTLLoadActionDontCare, nil, 0)];
                [e setFragmentBytes:&k length:sizeof k atIndex:0];
                full_screen(e, fill_c);
                [e endEncoding];
            }
            [cb commit];
            set_arm(2);
            for (int i = 0; i < 6; i++) { run(1); usleep(50000); }
            uint32_t before = atomic_load(&spdd_count[SPDD_TAKEN]);
            run(REP);
            if (atomic_load(&spdd_count[SPDD_TAKEN]) - before != REP) { printf("the copies weren't taken: %s\n", spdd_counts((uint32_t[SPDD_WAYS]){0}).UTF8String); return 1; }

            enum { TIMED = 41, PACED = 15 };
            for (int r = -4; gpu && r < TIMED; r++) for (int i = 0; i < ARMS; i++) @autoreleasepool {
                int a = r & 1 ? ARMS - 1 - i : i;
                set_arm(a);
                cb = run(REP);
                if (r >= 0) v[a][r] = (cb.GPUEndTime - cb.GPUStartTime) * 1e3 / REP;
            }
            if (gpu) report("GPU ms, of the four passes around the copy", v, TIMED);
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

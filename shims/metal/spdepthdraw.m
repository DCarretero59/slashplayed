// SP_DEPTH_DRAW: on by default on iPhone and iPad. The client copies its whole depth and stencil texture, and the next
// thing it does is draw a pass that loads the copy as its depth target. With this on, that pass draws the copy itself
// first, instead of a blit storing it and the pass loading it back (research/depthdraw has the measurements).
// #included by libspMetal.m, and by the companion's DepthDrawTests.
//
//   SP_DEPTH_DRAW=0   off
//   SP_DEPTH_DRAW=1   on, and says how the copies went every 1,800 frames, not every 108,000
//   SP_DEPTH_DRAW=ab  on and off in turn, a second each, with the GPU time of both in the log (scripts/depthdraw.py)
//
// Off, it's one getenv, and nothing is hooked.
//
// How it knows, when the copy is encoded, what comes next: it doesn't. The copy is held, and whatever comes next
// decides. While it's held, the blit encoder, and once that ends the command buffer, has a class made here (a
// subclass of its own one) in which every method Metal's classes have leads to spdd_tramp: it encodes the copy just
// as the client asked for it, gives the object its class back, and goes on into the method, with every register as
// it was. So a method nobody here has heard of lets the copy go too. Only these don't: buffer to buffer copies,
// labels, and debug groups, which can't touch a private texture; the encoder's end; and a render pass, which is
// looked at (spdd_pass).
//
// A drawn depth isn't always the bits it was given: -0 comes out as 0, and what's outside 0 to 1 is clamped. Such
// values can't come from drawing, only from a clear or a copy, so every depth texture's are followed (spdd_note_*):
// only one whose every value came from drawing, a clear in 0 to 1, or another such texture is copied this way.
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <time.h>

#ifndef SPDD_TEST
static void spdd_say(NSString *s) { sp_stub_log([@"depthdraw: " stringByAppendingString:s].UTF8String); }
#define SPDD_HOOKED(method, orig)
#endif

typedef NSUInteger SPDDU;
#define SPDD_FORMAT MTLPixelFormatDepth32Float_Stencil8

// ---- what became of each copy of a depth texture

enum { SPDD_TAKEN, SPDD_NOT_READY, SPDD_PART, SPDD_TEXTURE, SPDD_VALUES, SPDD_COUNTED_BLIT, SPDD_BLIT_CALL, SPDD_BUFFER_CALL, SPDD_TARGET,
       SPDD_ACTIONS, SPDD_SHAPE, SPDD_COUNTERS, SPDD_NO_OBJECT, SPDD_WAYS };
static const char *const spdd_ways[SPDD_WAYS] = {
    "drawn", "not ready", "not a whole texture", "kind of texture", "values not known", "blit with counters", "another call in the blit",
    "another call after the blit", "pass with another depth target", "pass's load or store", "pass's shape", "pass with counters", "no view or encoder"};
static _Atomic uint32_t spdd_count[SPDD_WAYS];
static _Atomic(const char *) spdd_last[SPDD_WAYS];  // what it was about the last copy that went that way: the call, or what didn't fit
static void spdd_did(int way, const char *why) {
    if (why) atomic_store_explicit(&spdd_last[way], why, memory_order_relaxed);
    atomic_fetch_add_explicit(&spdd_count[way], 1, memory_order_relaxed);
}

static _Atomic int spdd_on;     // the arm: whether copies are held now
static _Atomic int spdd_ready;  // 1: the draw gave the right bits on this GPU; -1: never
static BOOL spdd_ab;
static id<MTLDevice> spdd_dev;

// ---- hooks

static void spdd_hook(Class c, const char *sel, IMP fn, IMP *orig) {
    Method m = class_getInstanceMethod(c, sel_registerName(sel));
    if (!m || method_getImplementation(m) == fn || *orig) return;
    *orig = method_getImplementation(m);
    SPDD_HOOKED(m, orig);
    method_setImplementation(m, fn);
}
#define SPDD_HOOK(cls, sel, fn) spdd_hook(cls, sel, (IMP)fn, (IMP *)&fn##_o)

// ---- where a depth texture's values came from

enum { SPDD_UNKNOWN, SPDD_GOOD, SPDD_BAD };  // BAD is for good: another thread's clear may run before it on the GPU
static char spdd_from_key, spdd_cb_key, spdd_held_key, spdd_kept_key;
// Small numbers kept as associations: no object, nothing retained.
static uintptr_t spdd_from(id t) { return (uintptr_t)((void *(*)(void *, const void *))objc_getAssociatedObject)((__bridge void *)t, &spdd_from_key); }
static void spdd_set_from(id t, uintptr_t v) {
    uintptr_t was = spdd_from(t);
    if (was == v || was == SPDD_BAD) return;
    ((void (*)(void *, const void *, void *, uintptr_t))objc_setAssociatedObject)((__bridge void *)t, &spdd_from_key, (void *)v, OBJC_ASSOCIATION_ASSIGN);
}
static BOOL spdd_is_depth(id<MTLTexture> t) { return t && t.pixelFormat == SPDD_FORMAT; }
static id<MTLTexture> spdd_root(id<MTLTexture> t) {
    for (id<MTLTexture> p; (p = t.parentTexture); ) t = p;
    return t;
}
static BOOL spdd_fine(double v) { float f = v; return v <= 1 && f >= 0 && !signbit(f); }

// A pass's depth attachment, before it's encoded.
static void spdd_note_pass(MTLRenderPassDescriptor *d) {
    MTLRenderPassDepthAttachmentDescriptor *a = d.depthAttachment;
    id<MTLTexture> t = a.texture;
    if (!t) return;
    id<MTLTexture> r = a.resolveTexture;
    if (spdd_is_depth(r)) spdd_set_from(spdd_root(r), SPDD_BAD);
    if (!spdd_is_depth(t)) return;
    t = spdd_root(t);
    MTLLoadAction l = a.loadAction;
    if (l == MTLLoadActionClear) spdd_set_from(t, spdd_fine(a.clearDepth) ? SPDD_GOOD : SPDD_BAD);
    else if (l != MTLLoadActionLoad) spdd_set_from(t, SPDD_UNKNOWN);
    MTLStoreAction s = a.storeAction;
    if (s != MTLStoreActionStore && s != MTLStoreActionStoreAndMultisampleResolve) spdd_set_from(t, SPDD_UNKNOWN);
}
static void spdd_note_write(id<MTLTexture> t) { if (spdd_is_depth(t)) spdd_set_from(spdd_root(t), SPDD_BAD); }
// A whole copy has its source's values; one the source isn't known for could have any.
static void spdd_note_copy(id<MTLTexture> from, id<MTLTexture> to, BOOL whole) {
    if (!spdd_is_depth(to)) return;
    spdd_set_from(spdd_root(to), whole && spdd_from(spdd_root(from)) == SPDD_GOOD ? SPDD_GOOD : SPDD_BAD);
}

// ---- the draw

static NSString *const spdd_source = @"#include <metal_stdlib>\n using namespace metal;\n"
    "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.5, 1); }\n"
    "struct D { float d [[depth(any)]]; uint s [[stencil]]; };\n"
    "fragment D f(float4 p [[position]], depth2d<float, access::read> d [[texture(0)]], texture2d<uint, access::read> s [[texture(1)]]) {\n"
    "  D o; o.d = d.read(uint2(p.xy)); o.s = s.read(uint2(p.xy)).x; return o; }\n";
static id<MTLFunction> spdd_vertex, spdd_fragment;
static id<MTLDepthStencilState> spdd_write, spdd_plain;  // plain: what a new encoder has
typedef struct { uint16_t color[8]; } spdd_key;          // a pipeline depends on the pass's formats
enum { SPDD_PIPES = 16 };
static struct { spdd_key key; id<MTLRenderPipelineState> pipe; } spdd_pipes[SPDD_PIPES];
static int spdd_npipes;
static os_unfair_lock spdd_lock = OS_UNFAIR_LOCK_INIT;

static MTLRenderPipelineDescriptor *spdd_pipe_descriptor(spdd_key k) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = spdd_vertex;
    d.fragmentFunction = spdd_fragment;
    for (int i = 0; i < 8; i++) if (k.color[i]) {
        d.colorAttachments[i].pixelFormat = k.color[i];
        d.colorAttachments[i].writeMask = MTLColorWriteMaskNone;
    }
    d.depthAttachmentPixelFormat = d.stencilAttachmentPixelFormat = SPDD_FORMAT;
    return d;
}

// The pipeline for a pass, or nil while it's being made, off the client's thread.
static id<MTLRenderPipelineState> spdd_pipe(spdd_key k) {
    os_unfair_lock_lock(&spdd_lock);
    int i = 0;
    while (i < spdd_npipes && memcmp(&spdd_pipes[i].key, &k, sizeof k)) i++;
    BOOL make = i == spdd_npipes && i < SPDD_PIPES;
    if (make) spdd_pipes[spdd_npipes++].key = k;
    id<MTLRenderPipelineState> p = i < SPDD_PIPES ? spdd_pipes[i].pipe : nil;
    os_unfair_lock_unlock(&spdd_lock);
    if (make) [spdd_dev newRenderPipelineStateWithDescriptor:spdd_pipe_descriptor(k) completionHandler:^(id<MTLRenderPipelineState> made, NSError *e) {
        if (!made) spdd_say([NSString stringWithFormat:@"no pipeline: %@", e.localizedDescription]);
        os_unfair_lock_lock(&spdd_lock);
        spdd_pipes[i].pipe = made;
        os_unfair_lock_unlock(&spdd_lock);
    }];
    return p;
}

// In a new encoder, before the client has it. Everything it sets is what a new encoder has again afterwards, except
// the pipeline, which can't be unset or asked for, and which the client has to set before it can draw.
static void spdd_draw(id<MTLRenderCommandEncoder> e, id<MTLRenderPipelineState> pipe, id<MTLTexture> depth, id<MTLTexture> stencil) {
    [e setRenderPipelineState:pipe];
    [e setDepthStencilState:spdd_write];
    [e setFragmentTexture:depth atIndex:0];
    [e setFragmentTexture:stencil atIndex:1];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e setFragmentTexture:nil atIndex:0];
    [e setFragmentTexture:nil atIndex:1];
    [e setDepthStencilState:spdd_plain];
}

// ---- a held copy

// other: what encodes it when another call comes, if it's not this file's (spcolordraw.m holds a whole pass).
@interface SPDDHeld : NSObject { @public id<MTLTexture> from, to; SEL how; BOOL on_buffer; void (*other)(SPDDHeld *h, SEL cmd); } @end
@implementation SPDDHeld @end

static id (*spdd_blit_o)(id, SEL);
static id (*spdd_blit_d_o)(id, SEL, MTLBlitPassDescriptor *);
static id (*spdd_render_o)(id, SEL, MTLRenderPassDescriptor *);
static id (*spdd_parallel_o)(id, SEL, MTLRenderPassDescriptor *);
static void (*spdd_tt_all_o)(id, SEL, id, id);
static void (*spdd_tt_o)(id, SEL, id, SPDDU, SPDDU, MTLOrigin, MTLSize, id, SPDDU, SPDDU, MTLOrigin);
static void (*spdd_tt_n_o)(id, SEL, id, SPDDU, SPDDU, id, SPDDU, SPDDU, SPDDU, SPDDU);

// Metal makes some of these copies by calling another of them, on the same encoder: that's not the client's call.
static __thread int spdd_inside;
#define SPDD_INSIDE(call) do { spdd_inside++; call; spdd_inside--; } while (0)

// The copy, by the method the client called.
static void spdd_encode(SPDDHeld *h, id e) {
    id<MTLTexture> a = h->from, b = h->to;
    spdd_inside++;
    if (h->how == @selector(copyFromTexture:toTexture:)) spdd_tt_all_o(e, h->how, a, b);
    else if (h->how == @selector(copyFromTexture:sourceSlice:sourceLevel:toTexture:destinationSlice:destinationLevel:sliceCount:levelCount:))
        spdd_tt_n_o(e, h->how, a, 0, 0, b, 0, 0, 1, 1);
    else spdd_tt_o(e, h->how, a, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(a.width, a.height, 1), b, 0, 0, MTLOriginMake(0, 0, 0));
    spdd_inside--;
}

// Gives the object its own class back; what was held for it.
static SPDDHeld *spdd_let_go(id self) {
    SPDDHeld *h = objc_getAssociatedObject(self, &spdd_held_key);
    object_setClass(self, class_getSuperclass(object_getClass(self)));
    objc_setAssociatedObject(self, &spdd_held_key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return h;
}
static void spdd_encode_on_buffer(SPDDHeld *h, id cb) {
    @autoreleasepool {
        id<MTLBlitCommandEncoder> e = spdd_blit_o(cb, @selector(blitCommandEncoder));
        spdd_encode(h, e);
        [e endEncoding];
    }
}

// Any call that isn't one of the few below, from spdd_tramp: the copy first, then the method itself.
__attribute__((used)) static IMP spdd_other(id self, SEL cmd) __asm__("_spdd_other");
static IMP spdd_other(id self, SEL cmd) {
    SPDDHeld *h = spdd_let_go(self);
    if (h->other) h->other(h, cmd);
    else {
        if (h->on_buffer) spdd_encode_on_buffer(h, self);
        else spdd_encode(h, self);
        spdd_did(h->on_buffer ? SPDD_BUFFER_CALL : SPDD_BLIT_CALL, sel_getName(cmd));
    }
    return class_getMethodImplementation(object_getClass(self), cmd);
}
// Every argument register, and x8 for a result in memory, is as the caller left it; so is the stack.
__attribute__((naked)) static void spdd_tramp(void) {
    __asm__("stp x29, x30, [sp, #-16]!\n mov x29, sp\n sub sp, sp, #208\n"
            "stp x0, x1, [sp]\n stp x2, x3, [sp, #16]\n stp x4, x5, [sp, #32]\n stp x6, x7, [sp, #48]\n str x8, [sp, #64]\n"
            "stp q0, q1, [sp, #80]\n stp q2, q3, [sp, #112]\n stp q4, q5, [sp, #144]\n stp q6, q7, [sp, #176]\n"
            "bl _spdd_other\n mov x16, x0\n"
            "ldp x0, x1, [sp]\n ldp x2, x3, [sp, #16]\n ldp x4, x5, [sp, #32]\n ldp x6, x7, [sp, #48]\n ldr x8, [sp, #64]\n"
            "ldp q0, q1, [sp, #80]\n ldp q2, q3, [sp, #112]\n ldp q4, q5, [sp, #144]\n ldp q6, q7, [sp, #176]\n"
            "mov sp, x29\n ldp x29, x30, [sp], #16\n br x16\n");
}

// The calls that leave it held. Metal may call other methods of the object inside one, so it has its own class then.
#define SPDD_THROUGH(call) do { Class held = object_getClass(self); object_setClass(self, class_getSuperclass(held)); call; object_setClass(self, held); } while (0)
static void spdd_h_buffer(id self, SEL _cmd, id a, SPDDU ao, id b, SPDDU bo, SPDDU n) {
    SPDD_THROUGH([(id<MTLBlitCommandEncoder>)self copyFromBuffer:a sourceOffset:ao toBuffer:b destinationOffset:bo size:n]);
}
static void spdd_h_label(id self, SEL _cmd, NSString *s) { SPDD_THROUGH([(id<MTLCommandBuffer>)self setLabel:s]); }
static void spdd_h_push(id self, SEL _cmd, NSString *s) { SPDD_THROUGH([(id<MTLCommandBuffer>)self pushDebugGroup:s]); }
static void spdd_h_pop(id self, SEL _cmd) { SPDD_THROUGH([(id<MTLCommandBuffer>)self popDebugGroup]); }
// Never committed: the copy goes with it. (void *: nothing may retain an object that's going.)
static void spdd_h_dealloc(void *self, SEL _cmd) {
    Class own = class_getSuperclass(((Class (*)(void *))object_getClass)(self));
    ((Class (*)(void *, Class))object_setClass)(self, own);
    ((void (*)(void *, SEL))class_getMethodImplementation(own, _cmd))(self, _cmd);
}

static void spdd_h_end(id self, SEL _cmd);
static id spdd_h_render(id self, SEL _cmd, MTLRenderPassDescriptor *d);

static void spdd_methods(Class held, Class own) {
    class_replaceMethod(held, @selector(setLabel:), (IMP)spdd_h_label, "v@:@");
    class_replaceMethod(held, @selector(pushDebugGroup:), (IMP)spdd_h_push, "v@:@");
    class_replaceMethod(held, @selector(popDebugGroup), (IMP)spdd_h_pop, "v@:");
    if ([own instancesRespondToSelector:@selector(renderCommandEncoderWithDescriptor:)])
        class_replaceMethod(held, @selector(renderCommandEncoderWithDescriptor:), (IMP)spdd_h_render, "@@:@");
    else {
        class_replaceMethod(held, @selector(endEncoding), (IMP)spdd_h_end, "v@:");
        class_replaceMethod(held, @selector(copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:), (IMP)spdd_h_buffer, "v@:@Q@QQ");
    }
}

// The class an object of class own has while something is held for it, with the methods that leave it held; Nil if it
// can't be made.
static Class spdd_held_class(Class own, void (*methods)(Class held, Class own)) {
    static struct { Class own, held; void (*methods)(Class, Class); } made[8];
    static int n;
    os_unfair_lock_lock(&spdd_lock);
    Class held = Nil;
    for (int i = 0; i < n; i++) if (made[i].own == own && made[i].methods == methods) held = made[i].held;
    if (!held && n < 8 && (held = objc_allocateClassPair(own, [NSString stringWithFormat:@"SPDDHeld_%s_%p", class_getName(own), &made[n]].UTF8String, 0))) {
        // What the runtime and ARC call on any object, and what only asks about it.
        static const char *const leave[] = {"retain", "release", "autorelease", "retainCount", "_tryRetain", "_isDeallocating", "allowsWeakReference",
            "retainWeakReference", ".cxx_destruct", ".cxx_construct", "class", "superclass", "self", "hash", "isEqual:", "isKindOfClass:", "isMemberOfClass:",
            "conformsToProtocol:", "respondsToSelector:", "methodSignatureForSelector:", "methodForSelector:", "description", "debugDescription", "_setWeaklyReferenced"};
        for (Class c = own; c && c != NSObject.class; c = class_getSuperclass(c)) {
            unsigned k = 0;
            Method *list = class_copyMethodList(c, &k);
            for (unsigned i = 0; i < k; i++) {
                const char *s = sel_getName(method_getName(list[i]));
                BOOL skip = NO;
                for (size_t j = 0; j < sizeof leave / sizeof *leave && !skip; j++) skip = !strcmp(s, leave[j]);
                if (!skip) class_addMethod(held, method_getName(list[i]), (IMP)spdd_tramp, method_getTypeEncoding(list[i]));
            }
            free(list);
        }
        class_replaceMethod(held, sel_registerName("dealloc"), (IMP)spdd_h_dealloc, "v@:");
        methods(held, own);
        objc_registerClassPair(held);
        made[n].methods = methods;
        made[n].own = own;
        made[n++].held = held;
    }
    os_unfair_lock_unlock(&spdd_lock);
    return held;
}
static BOOL spdd_hold(SPDDHeld *h, id object, BOOL on_buffer, void (*methods)(Class, Class)) {
    Class held = spdd_held_class(object_getClass(object), methods);
    if (!held) return NO;
    h->on_buffer = on_buffer;
    objc_setAssociatedObject(object, &spdd_held_key, h, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    object_setClass(object, held);
    return YES;
}

// ---- deciding

// NULL for a texture of one image, all its own: no heap (which may alias it), nothing of the CPU's or another process's,
// and one Metal orders by itself, since the pass reads it where the blit did. Or a view of all of such a one in its own
// format, which is the same memory by another name. Else what's odd about it.
static const char *spdd_odd(id<MTLTexture> t, MTLTextureUsage needs) {
    if (t.textureType != MTLTextureType2D) return "type";
    if (t.parentTexture) t = spdd_root(t);
    if (t.pixelFormat != SPDD_FORMAT) return "format";
    if (t.textureType != MTLTextureType2D || t.depth != 1) return "type";
    if (t.mipmapLevelCount != 1 || t.arrayLength != 1) return "mips or layers";
    if (t.sampleCount != 1) return "samples";
    if (t.storageMode != MTLStorageModePrivate) return "storage";
    if ((t.usage & needs) != needs) return "usage";
    if (t.heap) return "heap";
    if (t.buffer || t.iosurface || t.isShareable) return "shared memory";
    return t.hazardTrackingMode == MTLHazardTrackingModeTracked ? NULL : "untracked";
}

// A copy between two depth textures. NO: encode it now.
static BOOL spdd_take(id self, SEL how, id<MTLTexture> a, id<MTLTexture> b, BOOL whole) {
    if (!spdd_is_depth(a) || !atomic_load_explicit(&spdd_on, memory_order_relaxed)) return NO;
    int way = 0;
    const char *why = NULL;
    if (atomic_load_explicit(&spdd_ready, memory_order_acquire) != 1) way = SPDD_NOT_READY;
    else if (!whole || a == b || a.width != b.width || a.height != b.height) way = SPDD_PART;
    else if ((why = spdd_odd(a, MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView)) || (why = spdd_odd(b, MTLTextureUsageRenderTarget))) way = SPDD_TEXTURE;
    else if (spdd_from(spdd_root(a)) != SPDD_GOOD) way = SPDD_VALUES, why = spdd_from(spdd_root(a)) == SPDD_BAD ? "cleared or copied to" : "never cleared";
    else if (!objc_getAssociatedObject(self, &spdd_cb_key)) way = SPDD_COUNTED_BLIT;
    if (!way) {
        SPDDHeld *h = [SPDDHeld new];
        h->from = a, h->to = b, h->how = how;
        if (spdd_hold(h, self, NO, spdd_methods)) return YES;
        way = SPDD_NO_OBJECT;
    }
    spdd_did(way, why);
    return NO;
}

static void spdd_tt_all(id self, SEL _cmd, id<MTLTexture> a, id<MTLTexture> b) {
    if (spdd_inside) return spdd_tt_all_o(self, _cmd, a, b);
    BOOL whole = a.width == b.width && a.height == b.height && a.mipmapLevelCount == b.mipmapLevelCount && a.arrayLength == b.arrayLength;
    spdd_note_copy(a, b, whole);
    if (!spdd_take(self, _cmd, a, b, whole)) SPDD_INSIDE(spdd_tt_all_o(self, _cmd, a, b));
}
static void spdd_tt(id self, SEL _cmd, id<MTLTexture> a, SPDDU as, SPDDU al, MTLOrigin ao, MTLSize n, id<MTLTexture> b, SPDDU bs, SPDDU bl, MTLOrigin bo) {
    if (spdd_inside) {}
    else if (spdd_is_depth(a)) {
        BOOL whole = !as && !al && !bs && !bl && !ao.x && !ao.y && !ao.z && !bo.x && !bo.y && !bo.z && n.width == a.width && n.height == a.height && n.depth == 1 &&
                     a.width == b.width && a.height == b.height;
        spdd_note_copy(a, b, whole);
        if (spdd_take(self, _cmd, a, b, whole)) return;
    } else spdd_note_write(b);
    SPDD_INSIDE(spdd_tt_o(self, _cmd, a, as, al, ao, n, b, bs, bl, bo));
}
static void spdd_tt_n(id self, SEL _cmd, id<MTLTexture> a, SPDDU as, SPDDU al, id<MTLTexture> b, SPDDU bs, SPDDU bl, SPDDU slices, SPDDU levels) {
    if (spdd_inside) {}
    else if (spdd_is_depth(a)) {
        BOOL whole = !as && !al && !bs && !bl && slices == 1 && levels == 1 && a.width == b.width && a.height == b.height;
        spdd_note_copy(a, b, whole);
        if (spdd_take(self, _cmd, a, b, whole)) return;
    } else spdd_note_write(b);
    SPDD_INSIDE(spdd_tt_n_o(self, _cmd, a, as, al, b, bs, bl, slices, levels));
}

static void spdd_h_end(id self, SEL _cmd) {
    SPDDHeld *h = spdd_let_go(self);
    id<MTLCommandBuffer> cb = objc_getAssociatedObject(self, &spdd_cb_key);
    Class held = spdd_held_class(object_getClass(cb), spdd_methods);
    if (!held) { spdd_encode(h, self); spdd_did(SPDD_NO_OBJECT, NULL); }
    [(id<MTLBlitCommandEncoder>)self endEncoding];
    if (held) spdd_hold(h, cb, YES, spdd_methods);
}

// Whether the pass is the one: 0, with its pipeline, or why not.
static int spdd_pass(SPDDHeld *h, MTLRenderPassDescriptor *d, id<MTLRenderPipelineState> __strong *pipe, const char **why) {
    MTLRenderPassDepthAttachmentDescriptor *z = d.depthAttachment;
    MTLRenderPassStencilAttachmentDescriptor *s = d.stencilAttachment;
    id<MTLTexture> to = spdd_root(h->to);
#define SPDD_NOT(way, what) return *why = what, way
    if (!z.texture || !s.texture) SPDD_NOT(SPDD_TARGET, z.texture ? "no stencil" : "no depth");
    if (spdd_root(z.texture) != to || spdd_root(s.texture) != to || z.level || z.slice || z.depthPlane || s.level || s.slice || s.depthPlane) SPDD_NOT(SPDD_TARGET, "another texture");
    if (z.texture.pixelFormat != SPDD_FORMAT || s.texture.pixelFormat != SPDD_FORMAT) SPDD_NOT(SPDD_TARGET, "a view");
    if (z.loadAction != MTLLoadActionLoad || s.loadAction != MTLLoadActionLoad) SPDD_NOT(SPDD_ACTIONS, "not loaded");
    if (z.storeAction != MTLStoreActionStore || s.storeAction != MTLStoreActionStore || z.resolveTexture || s.resolveTexture) SPDD_NOT(SPDD_ACTIONS, "not stored");
    SPDDU w = to.width, t = to.height;
    if (d.renderTargetArrayLength) SPDD_NOT(SPDD_SHAPE, "layers");
    if ((d.renderTargetWidth && d.renderTargetWidth != w) || (d.renderTargetHeight && d.renderTargetHeight != t)) SPDD_NOT(SPDD_SHAPE, "size");
    if (d.rasterizationRateMap || d.defaultRasterSampleCount > 1) SPDD_NOT(SPDD_SHAPE, "rate or samples");
    if ([d getSamplePositions:NULL count:0]) SPDD_NOT(SPDD_SHAPE, "sample positions");  // Metal takes none for one sample anyway
    if (d.imageblockSampleLength || d.threadgroupMemoryLength || d.tileWidth || d.tileHeight) SPDD_NOT(SPDD_SHAPE, "tiles");
    spdd_key k = {{0}};
    for (int i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *c = d.colorAttachments[i];
        id<MTLTexture> x = c.texture;
        if (!x) continue;
        if (x.textureType != MTLTextureType2D || x.sampleCount != 1 || c.resolveTexture) SPDD_NOT(SPDD_SHAPE, "a colour target's kind");
        if (MAX(x.width >> c.level, 1u) != w || MAX(x.height >> c.level, 1u) != t) SPDD_NOT(SPDD_SHAPE, "a colour target's size");
        k.color[i] = (uint16_t)x.pixelFormat;
    }
    for (int i = 0; i < 4; i++) if (d.sampleBufferAttachments[i].sampleBuffer) return SPDD_COUNTERS;
    if (!(*pipe = spdd_pipe(k))) SPDD_NOT(SPDD_NOT_READY, "pipeline");
    return 0;
}

// The client's command buffers may not retain what they use. It keeps its own textures until the GPU is done, as it must
// for a real copy too, but it knows nothing of the view, so the command buffer has that: until it completes, or if it's
// never committed until it's gone, which is after Metal is done with its passes (as spgpudump.m's spd_hold). Not the
// texture: a view retains it, so neither would ever go. The pipelines and the depth states are never freed.
static void spdd_keep(id<MTLCommandBuffer> cb, id view) {
    if (cb.retainedReferences) return;
    NSMutableArray *kept = objc_getAssociatedObject(cb, &spdd_kept_key);
    if (!kept) {
        objc_setAssociatedObject(cb, &spdd_kept_key, kept = [NSMutableArray new], OBJC_ASSOCIATION_RETAIN);
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { objc_setAssociatedObject(done, &spdd_kept_key, nil, OBJC_ASSOCIATION_RETAIN); }];
    }
    [kept addObject:view];
}

// A GPU error in a command buffer with a drawn copy may be the draw's, and would come back every frame: real copies from
// then on. Not when iOS refused the work because the game is in the background: that says nothing about the draw.
static void spdd_give_up(NSString *why);
static void spdd_done(id<MTLCommandBuffer> cb) {
    NSError *e = cb.error;
    if (e && e.code != MTLCommandBufferErrorNotPermitted) spdd_give_up([NSString stringWithFormat:@"GPU error %ld where a copy was drawn", (long)e.code]);
}

static id spdd_h_render(id self, SEL _cmd, MTLRenderPassDescriptor *d) {
    SPDDHeld *h = spdd_let_go(self);
    id<MTLRenderPipelineState> pipe;
    const char *why = NULL;
    int way = spdd_pass(h, d, &pipe, &why);
    if (!way) {
        id<MTLTexture> from = spdd_root(h->from), stencil = [from newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
        MTLRenderPassDescriptor *mine = [d copy];  // the client's stays as it is
        mine.depthAttachment.loadAction = mine.stencilAttachment.loadAction = MTLLoadActionDontCare;
        // Not through spdd_render: the pass's depth isn't unknown, it's the source's.
        id<MTLRenderCommandEncoder> e = stencil ? spdd_render_o(self, _cmd, mine) : nil;
        if (e) {
            spdd_keep(self, stencil);
            [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> done) { spdd_done(done); }];
            spdd_draw(e, pipe, from, stencil);
            spdd_did(SPDD_TAKEN, NULL);
            return e;
        }
        way = SPDD_NO_OBJECT;
    }
    spdd_encode_on_buffer(h, self);
    spdd_did(way, why);
    return [(id<MTLCommandBuffer>)self renderCommandEncoderWithDescriptor:d];
}

// ---- the client's other calls, watched for what they write

static id spdd_render(id self, SEL _cmd, MTLRenderPassDescriptor *d) { spdd_note_pass(d); return spdd_render_o(self, _cmd, d); }
static id spdd_parallel(id self, SEL _cmd, MTLRenderPassDescriptor *d) { spdd_note_pass(d); return spdd_parallel_o(self, _cmd, d); }
// An encoder that's open keeps its command buffer, so the pointer is good for as long as it's used.
static id spdd_blit(id self, SEL _cmd) {
    id e = spdd_blit_o(self, _cmd);
    if (e) objc_setAssociatedObject(e, &spdd_cb_key, self, OBJC_ASSOCIATION_ASSIGN);
    return e;
}
static id spdd_blit_d(id self, SEL _cmd, MTLBlitPassDescriptor *d) {
    id e = spdd_blit_d_o(self, _cmd, d);
    for (int i = 0; i < 4; i++) if (d.sampleBufferAttachments[i].sampleBuffer) return e;  // it times its copies: they stay in it
    if (e) objc_setAssociatedObject(e, &spdd_cb_key, self, OBJC_ASSOCIATION_ASSIGN);
    return e;
}
static void (*spdd_bt_o)(id, SEL, id, SPDDU, SPDDU, SPDDU, MTLSize, id, SPDDU, SPDDU, MTLOrigin);
static void spdd_bt(id self, SEL _cmd, id b, SPDDU o, SPDDU r, SPDDU i, MTLSize n, id<MTLTexture> t, SPDDU s, SPDDU l, MTLOrigin at) {
    spdd_note_write(t);
    spdd_bt_o(self, _cmd, b, o, r, i, n, t, s, l, at);
}
static void (*spdd_bt_opt_o)(id, SEL, id, SPDDU, SPDDU, SPDDU, MTLSize, id, SPDDU, SPDDU, MTLOrigin, MTLBlitOption);
static void spdd_bt_opt(id self, SEL _cmd, id b, SPDDU o, SPDDU r, SPDDU i, MTLSize n, id<MTLTexture> t, SPDDU s, SPDDU l, MTLOrigin at, MTLBlitOption p) {
    spdd_note_write(t);
    spdd_bt_opt_o(self, _cmd, b, o, r, i, n, t, s, l, at, p);
}
// Metal 4's queues and the file loading ones write textures by ways not watched here.
static void spdd_give_up(NSString *why) {
    if (atomic_exchange(&spdd_ready, -1) != -1) spdd_say([@"off: " stringByAppendingString:why]);
}
#define SPDD_QUEUE(name, args, call) static id (*name##_o) args NS_RETURNS_RETAINED; \
    NS_RETURNS_RETAINED static id name args { spdd_give_up(NSStringFromSelector(_cmd)); return name##_o call; }
SPDD_QUEUE(spdd_q4, (id self, SEL _cmd), (self, _cmd))
SPDD_QUEUE(spdd_q4_d, (id self, SEL _cmd, id d, NSError **e), (self, _cmd, d, e))
SPDD_QUEUE(spdd_qio, (id self, SEL _cmd, id d, NSError **e), (self, _cmd, d, e))

// ---- on and off in turn

// The GPU time of every frame, as time it had anything to do: each command buffer is kept until its frame is
// SPDD_LATE frames old, and then asked. ABBA, so that what drifts one way (heat, the scene) weighs on both the same.
enum { SPDD_LATE = 12, SPDD_FRAMES = 16, SPDD_CBS = 96, SPDD_BLOCK = 60, SPDD_SKIP = 15 };
static struct { CFTypeRef cb[SPDD_CBS]; int n; BOOL lost; int64_t frame; double ms; } spdd_ring[SPDD_FRAMES];
static int64_t spdd_frames;
static os_unfair_lock spdd_ring_lock = OS_UNFAIR_LOCK_INIT;
static struct { double gpu, wall; int n; } spdd_block[4];
static double spdd_gpu_until, spdd_frame_at;

static int spdd_arm(int64_t frame) { int b = frame / SPDD_BLOCK % 4; return b == 0 || b == 3; }
static void (*spdd_commit_o)(id, SEL);
static void spdd_commit(id self, SEL _cmd) {
    os_unfair_lock_lock(&spdd_ring_lock);
    __typeof__(&spdd_ring[0]) f = &spdd_ring[spdd_frames % SPDD_FRAMES];
    if (f->n < SPDD_CBS) f->cb[f->n++] = CFBridgingRetain(self);
    else f->lost = YES;
    os_unfair_lock_unlock(&spdd_ring_lock);
    spdd_commit_o(self, _cmd);
}

// What a switch asks for. Not on the headset by itself: nobody has played with it there.
enum { SPDD_OFF, SPDD_ON, SPDD_AB };
#if TARGET_OS_VISION
enum { SPDD_UNSET = SPDD_OFF };
#else
enum { SPDD_UNSET = SPDD_ON };
#endif
static int spdd_asked(const char *v) { return !v ? SPDD_UNSET : !strcmp(v, "1") ? SPDD_ON : !strcmp(v, "ab") ? SPDD_AB : SPDD_OFF; }

static NSString *spdd_counts(uint32_t *since) {
    NSMutableString *s = [NSMutableString string];
    for (int i = 0; i < SPDD_WAYS; i++) {
        uint32_t n = atomic_load_explicit(&spdd_count[i], memory_order_relaxed);
        const char *last = atomic_load_explicit(&spdd_last[i], memory_order_relaxed);
        if (n != since[i]) [s appendFormat:@"%s%s %u", s.length ? ", " : "", spdd_ways[i], n - since[i]];
        if (n != since[i] && last) [s appendFormat:@" (last %s)", last];
        since[i] = n;
    }
    return s.length ? s : @"none";
}
static uint32_t spdd_logged[SPDD_WAYS];
static NSString *spdd_since(void) { return spdd_counts(spdd_logged); }
// What's switched on and off in turn, and says so: this file's draw, or spcolordraw.m's, which also has something to do
// each frame.
static struct { _Atomic int *on; NSString *(*counts)(void); void (*say)(NSString *); } spdd_compared = {&spdd_on, spdd_since, spdd_say};
static void (*spdd_each_frame)(void);

// Once each, and early: that a copy is drawn, or that none is, which makes the session worth nothing.
enum { SPDD_ENOUGH = 200, SPDD_LOG = 1800, SPDD_LOG_PLAYER = 60 * SPDD_LOG, SPDD_SAID_DRAWN = 1, SPDD_SAID_NONE = 2, SPDD_SAID_NO_COPY = 4 };
static int spdd_said;
static void spdd_tell(void) {
    if (spdd_said & SPDD_SAID_DRAWN) return;
    uint32_t all = 0, zero[SPDD_WAYS] = {0};
    for (int i = 0; i < SPDD_WAYS; i++) all += atomic_load_explicit(&spdd_count[i], memory_order_relaxed);
    if (atomic_load_explicit(&spdd_count[SPDD_TAKEN], memory_order_relaxed)) {
        spdd_said |= SPDD_SAID_DRAWN;
        spdd_say(@"copies are being drawn");
    } else if (all >= SPDD_ENOUGH && !(spdd_said & SPDD_SAID_NONE)) {
        spdd_said |= SPDD_SAID_NONE;
        spdd_say([NSString stringWithFormat:@"NOTHING IS DRAWN, so this session compares nothing: %u copies, and why: %@", all, spdd_counts(zero)]);
    } else if (!all && spdd_frames >= SPDD_LOG && !(spdd_said & SPDD_SAID_NO_COPY)) {
        spdd_said |= SPDD_SAID_NO_COPY;
        spdd_say([NSString stringWithFormat:@"NOTHING IS DRAWN yet: no copy of a depth texture in %d frames", SPDD_LOG]);
    }
}

// One frame's GPU time, clipped to what no frame before it had. NO: a buffer of it isn't done, or failed.
static BOOL spdd_measure(CFTypeRef *cbs, int n, double *ms) {
    struct { double from, to; } v[SPDD_CBS];
    int k = 0;
    BOOL ok = YES;
    for (int i = 0; i < n; i++) {
        id<MTLCommandBuffer> cb = CFBridgingRelease(cbs[i]);
        if (cb.status != MTLCommandBufferStatusCompleted) { ok = NO; continue; }
        double a = cb.GPUStartTime, b = cb.GPUEndTime;
        int j = k++;
        for (; j > 0 && v[j - 1].from > a; j--) v[j] = v[j - 1];
        v[j].from = a, v[j].to = b;
    }
    *ms = 0;
    for (int i = 0; i < k; i++) {
        double a = MAX(v[i].from, spdd_gpu_until);
        if (v[i].to > a) *ms += (v[i].to - a) * 1e3, spdd_gpu_until = v[i].to;
    }
    return ok;
}

// The client asks for its next drawable: one thread at a time.
static void spdd_frame(void) {
    double now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6, wall = spdd_frame_at ? now - spdd_frame_at : 0;
    spdd_frame_at = now;
    if (spdd_dev) spdd_tell();
    if (spdd_each_frame) spdd_each_frame();
    if (!spdd_ab) {
        static int every;  // a player's log needs a line now and then, not two a minute
        if (!every) every = getenv("SP_DEPTH_DRAW") ? SPDD_LOG : SPDD_LOG_PLAYER;
        if (++spdd_frames % every == 0 && spdd_dev) spdd_say([NSString stringWithFormat:@"copies in %d frames: %@", every, spdd_counts(spdd_logged)]);
        return;
    }
    CFTypeRef cbs[SPDD_CBS];
    os_unfair_lock_lock(&spdd_ring_lock);
    spdd_ring[spdd_frames % SPDD_FRAMES].ms = wall;
    int64_t frame = ++spdd_frames, old = frame - SPDD_LATE;
    __typeof__(&spdd_ring[0]) f = &spdd_ring[MAX(old, 0) % SPDD_FRAMES];
    int n = old < 0 ? 0 : f->n;
    BOOL ok = old >= 0 && !f->lost;
    wall = old < 0 ? 0 : f->ms;
    if (old >= 0) { memcpy(cbs, f->cb, n * sizeof *cbs); f->n = 0; f->lost = NO; }
    os_unfair_lock_unlock(&spdd_ring_lock);
    atomic_store_explicit(spdd_compared.on, spdd_arm(frame), memory_order_relaxed);
    if (old < 0) return;
    double ms;
    if (!spdd_measure(cbs, n, &ms)) ok = NO;
    int block = old / SPDD_BLOCK % 4;
    // Not the first of a block, whose work began under the other arm, nor one the app was away in.
    if (ok && n && old % SPDD_BLOCK >= SPDD_SKIP && wall < 250) spdd_block[block].gpu += ms, spdd_block[block].wall += wall, spdd_block[block].n++;
    if (block != 3 || old % SPDD_BLOCK != SPDD_BLOCK - 1) return;
    __typeof__(&spdd_block[0]) b = spdd_block;
#define SPDD_MEAN(i, what) (b[i].n ? b[i].what / b[i].n : 0)
    spdd_compared.say([NSString stringWithFormat:@"ab %lld: gpu on %.3f %.3f off %.3f %.3f frame on %.2f %.2f off %.2f %.2f ms, frames %d %d %d %d, heat %ld, copies %@", old / (4 * SPDD_BLOCK),
              SPDD_MEAN(0, gpu), SPDD_MEAN(3, gpu), SPDD_MEAN(1, gpu), SPDD_MEAN(2, gpu), SPDD_MEAN(0, wall), SPDD_MEAN(3, wall), SPDD_MEAN(1, wall), SPDD_MEAN(2, wall),
              b[0].n, b[3].n, b[1].n, b[2].n, (long)NSProcessInfo.processInfo.thermalState, spdd_compared.counts()]);
    memset(spdd_block, 0, sizeof spdd_block);
}
static id (*spdd_drawable_o)(id, SEL);
static id spdd_drawable(id self, SEL _cmd) { spdd_frame(); return spdd_drawable_o(self, _cmd); }

// ---- setting up

// Whether this GPU's draw gives the bits a copy would. The source's bits come from a buffer, so they can be anything:
// those in 0 to 1 have to come out as they went in, and what comes out of the rest has to be such a value. (Not NaN: a
// fragment with that depth is dropped, its stencil too. So drawing never leaves one, and a texture with one isn't taken.)
static BOOL spdd_check(void) {
    enum { W = 64, H = 64, N = W * H };
    static const uint32_t odd[] = {0, 0x80000000, 1, 0x007fffff, 0x00800000, 0x3f800000, 0x3f7fffff, 0x3f800001, 0xbf000000, 0x7f800000, 0xff800000, 0x7f7fffff};
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:SPDD_FORMAT width:W height:H mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> t[2] = {[spdd_dev newTextureWithDescriptor:td], [spdd_dev newTextureWithDescriptor:td]};
    id<MTLBuffer> in = [spdd_dev newBufferWithLength:N * 5 options:0], out = [spdd_dev newBufferWithLength:N * 5 options:0];
    id<MTLRenderPipelineState> pipe = [spdd_dev newRenderPipelineStateWithDescriptor:spdd_pipe_descriptor((spdd_key){{0}}) error:NULL];
    if (!t[0] || !t[1] || !in || !out || !pipe) return NO;
    uint32_t *d = in.contents, x = 1;
    for (int i = 0; i < N; i++) {
        x = x * 1664525 + 1013904223;
        d[i] = i % 3 ? x % 0x3f800001 : odd[i / 3 % 12];
        ((uint8_t *)(d + N))[i] = x >> 24;
    }
    id<MTLTexture> view = [t[0] newTextureViewWithPixelFormat:MTLPixelFormatX32_Stencil8];
    id<MTLCommandBuffer> cb = [[spdd_dev newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
    MTLSize n = MTLSizeMake(W, H, 1);
    MTLOrigin o = MTLOriginMake(0, 0, 0);
    [e copyFromBuffer:in sourceOffset:0 sourceBytesPerRow:W * 4 sourceBytesPerImage:N * 4 sourceSize:n toTexture:t[0] destinationSlice:0 destinationLevel:0 destinationOrigin:o options:MTLBlitOptionDepthFromDepthStencil];
    [e copyFromBuffer:in sourceOffset:N * 4 sourceBytesPerRow:W sourceBytesPerImage:N sourceSize:n toTexture:t[0] destinationSlice:0 destinationLevel:0 destinationOrigin:o options:MTLBlitOptionStencilFromDepthStencil];
    [e endEncoding];
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.depthAttachment.texture = p.stencilAttachment.texture = t[1];
    p.depthAttachment.storeAction = p.stencilAttachment.storeAction = MTLStoreActionStore;
    p.depthAttachment.loadAction = p.stencilAttachment.loadAction = MTLLoadActionDontCare;
    id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:p];
    spdd_draw(r, pipe, t[0], view);
    [r endEncoding];
    e = [cb blitCommandEncoder];
    [e copyFromTexture:t[1] sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:n toBuffer:out destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:N * 4 options:MTLBlitOptionDepthFromDepthStencil];
    [e copyFromTexture:t[1] sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:n toBuffer:out destinationOffset:N * 4 destinationBytesPerRow:W destinationBytesPerImage:N options:MTLBlitOptionStencilFromDepthStencil];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) return NO;
    const uint32_t *g = out.contents;
    for (int i = 0; i < N; i++) if (d[i] <= 0x3f800000 ? g[i] != d[i] : g[i] > 0x3f800000) return NO;
    return !memcmp(d + N, g + N, N);
}

static void spdd_install(id<MTLDevice> dev) {
    int asked = spdd_asked(getenv("SP_DEPTH_DRAW"));
    if (asked == SPDD_OFF) return;
    spdd_ab = asked == SPDD_AB;
    spdd_dev = dev;
    @autoreleasepool {
        if (![dev supportsFamily:MTLGPUFamilyApple5]) return spdd_give_up(@"this GPU can't draw stencil values");
        id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        if (!be) return spdd_give_up(@"no command buffer to look at");
        Class cc = object_getClass(cb), bc = object_getClass(be), dc = object_getClass(dev);
        [be endEncoding];
#define SPDD_CB "copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:"
        // A way to write a texture that this OS added since isn't watched: then no texture's values are known.
        static const char *const known[] = {"copyFromTexture:toTexture:", SPDD_CB, SPDD_CB "options:",
            "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:",
            "copyFromTexture:sourceSlice:sourceLevel:toTexture:destinationSlice:destinationLevel:sliceCount:levelCount:"};
        for (int r = 0; r < 2; r++) {
            unsigned n = 0;
            struct objc_method_description *list = protocol_copyMethodDescriptionList(@protocol(MTLBlitCommandEncoder), r, YES, &n);
            NSString *new = nil;
            for (unsigned i = 0; i < n; i++) {
                const char *s = sel_getName(list[i].name);
                BOOL ok = !strstr(s, "toTexture");
                for (int k = 0; k < 5; k++) ok |= !strcmp(s, known[k]);
                if (!ok) new = @(s);
            }
            free(list);
            if (new) return spdd_give_up(new);
        }
        SPDD_HOOK(bc, "copyFromTexture:toTexture:", spdd_tt_all);
        SPDD_HOOK(bc, SPDD_CB, spdd_bt);
        SPDD_HOOK(bc, SPDD_CB "options:", spdd_bt_opt);
        SPDD_HOOK(bc, "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:", spdd_tt);
        SPDD_HOOK(bc, "copyFromTexture:sourceSlice:sourceLevel:toTexture:destinationSlice:destinationLevel:sliceCount:levelCount:", spdd_tt_n);
        SPDD_HOOK(cc, "blitCommandEncoder", spdd_blit);
        SPDD_HOOK(cc, "blitCommandEncoderWithDescriptor:", spdd_blit_d);
        SPDD_HOOK(cc, "renderCommandEncoderWithDescriptor:", spdd_render);
        SPDD_HOOK(cc, "parallelRenderCommandEncoderWithDescriptor:", spdd_parallel);
        SPDD_HOOK(dc, "newMTL4CommandQueue", spdd_q4);
        SPDD_HOOK(dc, "newMTL4CommandQueueWithDescriptor:error:", spdd_q4_d);
        SPDD_HOOK(dc, "newIOCommandQueueWithDescriptor:error:", spdd_qio);
        if (spdd_ab) SPDD_HOOK(cc, "commit", spdd_commit);
        SPDD_HOOK(NSClassFromString(@"CAMetalLayer"), "nextDrawable", spdd_drawable);
        atomic_store(&spdd_on, spdd_ab ? spdd_arm(0) : 1);
    }
    spdd_say(spdd_ab ? @"on and off in turn" : @"on");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ @autoreleasepool {
        id<MTLLibrary> lib = [dev newLibraryWithSource:spdd_source options:nil error:NULL];
        spdd_vertex = [lib newFunctionWithName:@"v"];
        spdd_fragment = [lib newFunctionWithName:@"f"];
        MTLDepthStencilDescriptor *d = [MTLDepthStencilDescriptor new];
        spdd_plain = [dev newDepthStencilStateWithDescriptor:d];
        d.depthWriteEnabled = YES;
        MTLStencilDescriptor *s = [MTLStencilDescriptor new];
        s.depthStencilPassOperation = MTLStencilOperationReplace;
        d.frontFaceStencil = d.backFaceStencil = s;
        spdd_write = [dev newDepthStencilStateWithDescriptor:d];
        if (!spdd_vertex || !spdd_fragment || !spdd_plain || !spdd_write || !spdd_check()) return spdd_give_up(@"the draw doesn't give a copy's bits here");
        int not_yet = 0;
        if (atomic_compare_exchange_strong(&spdd_ready, &not_yet, 1)) spdd_say(@"the draw gives a copy's bits");
    } });
}

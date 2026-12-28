// The frame dump: SP_GPU_DUMP=<seconds between dumps> (1: 60), off by default. #included in the generated
// libspMetal.m after spbc.m. It writes down what two whole frames ask of the GPU, every so often, so that a pass
// that could cost less is known by its shape instead of guessed: scripts/gpudump.py reads the lines. Counts, sizes,
// formats, times, and the names the client gave its pipelines and functions: no shader, no contents.
//
// Off, nothing is hooked: one getenv as the device is made. On, every hook is one load and a branch between dumps.
// A dump is SPD_TIMED frames recorded with GPU times, two of them printed (the first ones began before it), then
// SPD_WATCH frames in which only the uses of render targets are noted, to tell what became of what was stored.
//
// Encoding order isn't GPU order (the client encodes on several threads), so each encoder only notes what it did,
// and the notes are put in order once everything is committed: by commit, or by enqueue where there was one.
//
// GPU times come from a counter sample buffer at stage boundaries, which Apple GPUs have (they can't sample between
// draws), given to Metal in a copy of the pass descriptor; SP_GPU_DUMP=60,notimes leaves descriptors alone.
//
// What it can't see is counted and printed ("notseen"): draws inside indirect command buffers, indirect counts,
// textures reached through a heap or an argument buffer without a useResource, CPU reads, Metal 4 queues.

#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

enum { SPD_WARM = 2, SPD_PRINT = 2, SPD_TIMED = 6, SPD_WATCH = 60, SPD_DUMPS = 20 };
enum { SPD_IDLE, SPD_TIMING, SPD_WATCHING };
enum { SPD_SAMPLES = 4096, SPD_OPS = 48, SPD_PSOS = 16, SPD_ENCS = 16384 };
enum { SPD_V = 1, SPD_F = 2, SPD_TILE = 4, SPD_MESH = 8, SPD_C = 16, SPD_RES_R = 32, SPD_RES_W = 64, SPD_BLIT_R = 128, SPD_BLIT_W = 256,
       SPD_IN = 512, SPD_OUT = 1024 };  // of a compute binding: what the pipeline's reflection says it does with it
enum { SPD_AUX = 96, SPD_SLOTS = 31, SPD_READERS = 4 };

static _Atomic int spd_phase;
static _Atomic uint32_t spd_gen, spd_numbers, spd_heaps, spd_psos, spd_queues;
static _Atomic uint64_t spd_order, spd_frames;
static _Atomic uint32_t spd_mtl4, spd_encs;
static uint32_t spd_unhooked;
static os_unfair_lock spd_lock = OS_UNFAIR_LOCK_INIT;
static double spd_every;
static BOOL spd_times;
static __thread int spd_inside;  // Metal's own call from one of its methods to another isn't the client's
static const char spd_tex_key, spd_enc_key, spd_cb_key, spd_num_key, spd_pso_key;

#ifndef SPD_TEST  // the test keeps the lines, and puts Metal's methods back
static void spd_say(NSString *s) { fprintf(stderr, "[sp:Metal] gpudump: %s\n", s.UTF8String); }
#define SPD_HOOKED(m, orig)
#endif

static inline BOOL spd_on(void) { return atomic_load_explicit(&spd_phase, memory_order_relaxed) != SPD_IDLE; }

// ---- what's known of a texture, a heap, a pipeline

// Who wrote what's in a resource, and who read it before it was written again.
@interface SPDChain : NSObject { @public char by[24]; char readers[SPD_READERS][24]; uint32_t nreaders; }
@end
@implementation SPDChain
@end

// A texture's or a buffer's facts, read once. Notes hold it after the resource is gone.
@interface SPDTex : NSObject {
@public
    uint32_t num, w, h, d, layers, mips, heap, taken;  // taken: its handle went into an argument buffer
    uint16_t fmt, usage;
    uint8_t samples, storage, type, hazard, compression, fbonly, surface, buffer;
    uint64_t bytes;
    _Atomic uint64_t freed;  // spd_order as it was freed
    // The writer's side, only touched by the one thread that puts notes in order.
    struct { uint32_t key; __unsafe_unretained id enc; int att; char by[24]; } open[24];
    int nopen;
    SPDChain *chain;
}
@end
@implementation SPDTex
@end
// The texture's associated object, so that the texture's end is seen while the notes keep the facts.
@interface SPDLife : NSObject { @public SPDTex *t; }
@end
@implementation SPDLife
- (void)dealloc { atomic_store(&t->freed, atomic_load(&spd_order) + 1); }
@end

// A small number for a heap or a pipeline, the same for its whole life.
static uint32_t spd_number(id o, _Atomic uint32_t *next) {
    if (!o) return 0;
    NSNumber *n = objc_getAssociatedObject(o, &spd_num_key);
    if (n) return n.unsignedIntValue;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&lock);
    n = objc_getAssociatedObject(o, &spd_num_key);
    if (!n) objc_setAssociatedObject(o, &spd_num_key, n = @(atomic_fetch_add(next, 1) + 1), OBJC_ASSOCIATION_RETAIN);
    os_unfair_lock_unlock(&lock);
    return n.unsignedIntValue;
}

// A resource's facts. Without `all`, only what a frame makes: render targets, what a shader may write, and buffers
// that a compute or blit pass was seen with; the client's own textures and buffers are thousands.
static SPDTex *spd_res(id<MTLResource> o, BOOL buffer, BOOL all) {
    if (!o) return nil;
    id<MTLTexture> t = buffer ? nil : (id<MTLTexture>)o;
    if (t) {
        for (id<MTLTexture> p; (p = t.parentTexture); ) t = p;
        if (!all && !(t.usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite))) return nil;
        o = t;
    }
    SPDLife *l = objc_getAssociatedObject(o, &spd_tex_key);
    if (l) return l->t;
    if (buffer && !all) return nil;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&lock);
    if (!(l = objc_getAssociatedObject(o, &spd_tex_key))) {
        SPDTex *r = [SPDTex new];
        r->num = atomic_fetch_add(&spd_numbers, 1) + 1;
        r->buffer = buffer;
        r->storage = o.storageMode; r->hazard = o.hazardTrackingMode;
        r->heap = spd_number(o.heap, &spd_heaps);
        if (t) {
            r->w = (uint32_t)t.width; r->h = (uint32_t)t.height; r->d = (uint32_t)t.depth;
            r->layers = (uint32_t)t.arrayLength; r->mips = (uint32_t)t.mipmapLevelCount;
            r->fmt = t.pixelFormat; r->usage = t.usage; r->samples = t.sampleCount;
            r->type = t.textureType; r->compression = t.compressionType;
            r->fbonly = t.framebufferOnly; r->surface = t.iosurface != NULL;
        }
        r->bytes = t ? o.allocatedSize : ((id<MTLBuffer>)o).length;
        l = [SPDLife new];
        l->t = r;
        objc_setAssociatedObject(o, &spd_tex_key, l, OBJC_ASSOCIATION_RETAIN);
    }
    os_unfair_lock_unlock(&lock);
    return l->t;
}
static SPDTex *spd_tex(id<MTLTexture> t) { return spd_res(t, NO, NO); }

// ---- notes: one per encoder, in its command buffer's order

typedef struct { uint8_t what, load, store, resolve; uint16_t fmt; uint32_t level, slice, w, h; char from[24], fate[72]; } SPDAtt;
enum { SPD_DISPATCH, SPD_DISPATCH_THREADS, SPD_DISPATCH_INDIRECT, SPD_COPY_TT, SPD_COPY_TB, SPD_COPY_BT, SPD_COPY_BB, SPD_FILL, SPD_MIPS, SPD_OPTIMIZE };
// offset: a buffer's; num 0 with an offset: setBytes of that length. The rest is a texture's as bound, which may be
// a view of the one the number names: one level of it, or another format.
typedef struct { uint32_t num, offset, w, h, d; uint16_t fmt, level, levels; } SPDSlot;
typedef struct { uint8_t kind; uint32_t src, dst, pso, a[3], b[3], extra, barriers; uint64_t bytes; SPDSlot *binds; } SPDOp;  // src, dst: tracked, else 0

// What a compute encoder has bound now, by slot: textures, then buffers.
@interface SPDBound : NSObject { @public SPDTex *t[2 * SPD_SLOTS]; SPDSlot slot[2 * SPD_SLOTS]; id pso; }
@end
@implementation SPDBound
@end

@interface SPDEnc : NSObject {
@public
    os_unfair_lock lock;  // a parallel encoder's children share one
    uint32_t gen;
    char kind;            // r render, p parallel, c compute, b blit
    char name[24];
    int natt, nops, npso, base;  // base: its first sample, or -1
    uint32_t ops, psoSets, draws, indirect, icb, tileDispatches, instances, other, occlusion, children, concurrent;
    uint32_t layers, tileW, tileH, vw, vh, scissored, barriers, fenceWaits, fenceUpdates;
    uint32_t heaps[8]; int nheaps;
    uint64_t vertices, uploads, uploadBytes;
    NSMutableArray<SPDTex *> *att, *use, *aux;  // aux: the client's own textures and buffers in a render pass, in a printed frame
    NSMutableArray *from, *to;  // of use[i]: the SPDChain it read, and the one it began by writing, or NSNull
    NSMutableArray *attTo;      // of atts[i]
    SPDBound *bound;
    SPDAtt *atts;         // natt of them
    uint16_t *how;        // of use[i]
    uint16_t auxHow[SPD_AUX];
    uint32_t psos[SPD_PSOS];
    SPDOp *op;            // SPD_OPS of them, in a printed frame only: thousands of encoders are watched
}
@end
@implementation SPDEnc
- (instancetype)init { if ((self = [super init])) { lock = OS_UNFAIR_LOCK_INIT; base = -1; } return self; }
- (void)dealloc { for (int i = 0; i < nops; i++) free(op[i].binds); free(atts); free(op); free(how); }
@end

@interface SPDBuf : NSObject {
@public
    NSMutableArray<SPDEnc *> *encs;
    uint32_t gen, queue, waits, signals, present;
    uint64_t order, frame;
    BOOL early, committed, presents;
    double t0, t1;
    int status;
}
@end
@implementation SPDBuf
@end

// Which pipeline this is, noted as the client makes it: the label it gave, its functions' names, and, of a compute
// one, which slots it reads and writes (bits, textures then buffers).
@interface SPDPso : NSObject { @public NSString *name; BOOL known; uint32_t reads[2], writes[2]; }
@end
@implementation SPDPso
@end
// The pipelines printed frames used, by number.
static NSMutableDictionary<NSNumber *, NSString *> *spd_pipelines;

static struct { NSMutableArray<SPDBuf *> *bufs; id<MTLCounterSampleBuffer> samples; dispatch_group_t gpu; uint64_t frame0; double began;
                MTLTimestamp cpu0, gpu0; uint64_t memory; int number; } spd_d;
static _Atomic int spd_next_sample;
static _Atomic uint64_t spd_due;

static SPDEnc *spd_enc(id enc) {
    if (!spd_on() || spd_inside) return nil;
    SPDEnc *e = objc_getAssociatedObject(enc, &spd_enc_key);
    return e && e->gen == atomic_load_explicit(&spd_gen, memory_order_relaxed) ? e : nil;
}

static SPDBuf *spd_buf(id cb, BOOL early) {
    uint32_t gen = atomic_load(&spd_gen);
    SPDBuf *b = objc_getAssociatedObject(cb, &spd_cb_key);
    if (b && b->gen == gen) return b;
    b = [SPDBuf new];
    b->gen = gen;
    b->encs = [NSMutableArray array];
    b->early = early;
    b->queue = spd_number([cb commandQueue], &spd_queues);
    objc_setAssociatedObject(cb, &spd_cb_key, b, OBJC_ASSOCIATION_RETAIN);
    return b;
}

static SPDEnc *spd_begin(id cb, id enc, char kind, int base) {
    if (!enc || atomic_fetch_add(&spd_encs, 1) >= SPD_ENCS) return nil;
    SPDEnc *e = [SPDEnc new];
    e->gen = atomic_load(&spd_gen);
    e->kind = kind;
    e->base = base;
    [spd_buf(cb, YES)->encs addObject:e];
    objc_setAssociatedObject(enc, &spd_enc_key, e, OBJC_ASSOCIATION_RETAIN);
    return e;
}

static void spd_used(SPDEnc *e, SPDTex *r, uint16_t how) {  // under its lock
    if (!e->use) e->use = [NSMutableArray array];
    NSUInteger i = [e->use indexOfObjectIdenticalTo:r];
    if (i == NSNotFound) {
        i = e->use.count;
        uint16_t *more = realloc(e->how, (i + 1) * sizeof *more);
        if (!more) return;
        e->how = more;
        more[i] = 0;
        [e->use addObject:r];
    }
    e->how[i] |= how;
}
static void spd_use_any(SPDEnc *e, id t, BOOL buffer, uint16_t how) {
    if (!e || !t) return;
    BOOL pass = e->kind == 'r' || e->kind == 'p', other = NO;
    SPDTex *r = spd_res(t, buffer, !pass);
    if (!r && (other = YES) && atomic_load_explicit(&spd_phase, memory_order_relaxed) == SPD_TIMING) r = spd_res(t, buffer, YES);
    os_unfair_lock_lock(&e->lock);
    if (!other) spd_used(e, r, how);
    else if (r) {
        if (!e->aux) e->aux = [NSMutableArray array];
        NSUInteger i = [e->aux indexOfObjectIdenticalTo:r];
        if (i == NSNotFound && (i = e->aux.count) < SPD_AUX) { [e->aux addObject:r]; e->auxHow[i] = 0; }
        if (i < SPD_AUX) e->auxHow[i] |= how; else e->other++;
    } else e->other++;
    os_unfair_lock_unlock(&e->lock);
}
static void spd_use(SPDEnc *e, id<MTLTexture> t, uint16_t how) { spd_use_any(e, t, NO, how); }

static SPDOp *spd_op(SPDEnc *e, int kind) {  // the caller fills it; past SPD_OPS only the count grows
    static __thread SPDOp spare;
    if (!e->op && !e->ops && atomic_load(&spd_phase) == SPD_TIMING) e->op = calloc(SPD_OPS, sizeof *e->op);
    SPDOp *o = e->op && e->nops < SPD_OPS ? &e->op[e->nops++] : &spare;
    e->ops++;
    *o = (SPDOp){.kind = kind};
    return o;
}

// ---- encoders

static int spd_sample(int n) {
    if (atomic_load(&spd_phase) != SPD_TIMING || !spd_d.samples) return -1;
    int at = atomic_fetch_add(&spd_next_sample, n);
    return at + n <= SPD_SAMPLES ? at : -1;
}

static void spd_att(SPDEnc *e, id<MTLTexture> t, NSUInteger level, NSUInteger slice, NSUInteger plane, int what, MTLLoadAction load, MTLStoreAction store, BOOL resolve) {
    SPDTex *r = spd_tex(t);
    SPDAtt *grown = r ? realloc(e->atts, (e->natt + 1) * sizeof *grown) : NULL;
    if (!grown) return;
    e->atts = grown;
    if (!e->att) e->att = [NSMutableArray array];
    [e->att addObject:r];
    SPDAtt *a = &e->atts[e->natt++];
    *a = (SPDAtt){.what = what, .load = load, .store = store, .resolve = resolve, .fmt = t.pixelFormat,
                  .w = (uint32_t)MAX(t.width >> level, 1u), .h = (uint32_t)MAX(t.height >> level, 1u),
                  .level = (uint32_t)(level + t.parentRelativeLevel), .slice = (uint32_t)(slice + plane + t.parentRelativeSlice)};
}

static void spd_pass(id cb, id enc, MTLRenderPassDescriptor *d, char kind, int base) {
    SPDEnc *e = spd_begin(cb, enc, kind, base);
    if (!e) return;
    e->layers = (uint32_t)d.renderTargetArrayLength;
    e->tileW = (uint32_t)d.tileWidth; e->tileH = (uint32_t)d.tileHeight;
    if (d.visibilityResultBuffer) e->occlusion = 1;
    for (int i = 0; i < 10; i++) {
        MTLRenderPassAttachmentDescriptor *x = i < 8 ? d.colorAttachments[i] : i == 8 ? d.depthAttachment : d.stencilAttachment;
        if (!x.texture) continue;
        spd_att(e, x.texture, x.level, x.slice, x.depthPlane, i, x.loadAction, x.storeAction, NO);
        if (x.resolveTexture) spd_att(e, x.resolveTexture, x.resolveLevel, x.resolveSlice, x.resolveDepthPlane, i, MTLLoadActionDontCare, x.storeAction, YES);
    }
}

// The client's descriptor with four timestamps added, in a copy: the client may use its own again.
static MTLRenderPassDescriptor *spd_timed(MTLRenderPassDescriptor *d, int *base) {
    int slot = 0;
    while (slot < 4 && d.sampleBufferAttachments[slot].sampleBuffer) slot++;
    if (slot == 4 || (*base = spd_sample(4)) < 0) return nil;
    MTLRenderPassDescriptor *c = [d copy];
    MTLRenderPassSampleBufferAttachmentDescriptor *s = c.sampleBufferAttachments[slot];
    s.sampleBuffer = spd_d.samples;
    s.startOfVertexSampleIndex = *base; s.endOfVertexSampleIndex = *base + 1;
    s.startOfFragmentSampleIndex = *base + 2; s.endOfFragmentSampleIndex = *base + 3;
    return c;
}

#define SPD_RENDER(name, letter) \
    static id (*name##_o)(id, SEL, MTLRenderPassDescriptor *); \
    static id name(id self, SEL _cmd, MTLRenderPassDescriptor *d) { \
        if (!spd_on() || spd_inside || !d) return name##_o(self, _cmd, d); \
        int base = -1; \
        MTLRenderPassDescriptor *c = spd_timed(d, &base); \
        spd_inside++; \
        id e = c ? name##_o(self, _cmd, c) : nil; \
        if (!e) { base = -1; e = name##_o(self, _cmd, d); } \
        spd_inside--; \
        spd_pass(self, e, d, letter, base); \
        return e; \
    }
SPD_RENDER(spd_render, 'r')
SPD_RENDER(spd_parallel, 'p')

static id (*spd_child_o)(id, SEL);
static id spd_child(id self, SEL _cmd) {  // a parallel encoder's child writes in its parent's notes
    SPDEnc *e = spd_enc(self);
    id c = spd_child_o(self, _cmd);
    if (e && c) {
        os_unfair_lock_lock(&e->lock); e->children++; os_unfair_lock_unlock(&e->lock);
        objc_setAssociatedObject(c, &spd_enc_key, e, OBJC_ASSOCIATION_RETAIN);
    }
    return c;
}

static id (*spd_compute_d_o)(id, SEL, MTLComputePassDescriptor *);
static id spd_compute_make(id self, MTLComputePassDescriptor *d, MTLDispatchType type) {
    MTLComputePassDescriptor *c = d ? [d copy] : [MTLComputePassDescriptor computePassDescriptor];
    if (!d) c.dispatchType = type;
    int slot = 0, base = -1;
    while (slot < 4 && c.sampleBufferAttachments[slot].sampleBuffer) slot++;
    if (slot == 4 || !spd_compute_d_o || (base = spd_sample(2)) < 0) return nil;
    c.sampleBufferAttachments[slot].sampleBuffer = spd_d.samples;
    c.sampleBufferAttachments[slot].startOfEncoderSampleIndex = base;
    c.sampleBufferAttachments[slot].endOfEncoderSampleIndex = base + 1;
    id e = spd_compute_d_o(self, @selector(computeCommandEncoderWithDescriptor:), c);
    if (e) { SPDEnc *n = spd_begin(self, e, 'c', base); if (n) n->concurrent = c.dispatchType == MTLDispatchTypeConcurrent; }
    return e;
}
static id spd_compute_plain(id self, id e, BOOL concurrent) {
    SPDEnc *n = spd_begin(self, e, 'c', -1);
    if (n) n->concurrent = concurrent;
    return e;
}
#define SPD_COMPUTE(name, args, call, desc, type) \
    static id (*name##_o) args; \
    static id name args { \
        if (!spd_on() || spd_inside) return name##_o call; \
        spd_inside++; \
        id e = spd_compute_make(self, desc, type); \
        if (!e) e = spd_compute_plain(self, name##_o call, type == MTLDispatchTypeConcurrent); \
        spd_inside--; \
        return e; \
    }
SPD_COMPUTE(spd_compute, (id self, SEL _cmd), (self, _cmd), nil, MTLDispatchTypeSerial)
SPD_COMPUTE(spd_compute_t, (id self, SEL _cmd, MTLDispatchType t), (self, _cmd, t), nil, t)
SPD_COMPUTE(spd_compute_d, (id self, SEL _cmd, MTLComputePassDescriptor *d), (self, _cmd, d), d, d.dispatchType)

static id (*spd_blit_d_o)(id, SEL, MTLBlitPassDescriptor *);
static id spd_blit_make(id self, MTLBlitPassDescriptor *d) {
    MTLBlitPassDescriptor *c = d ? [d copy] : [MTLBlitPassDescriptor blitPassDescriptor];
    int slot = 0, base = -1;
    while (slot < 4 && c.sampleBufferAttachments[slot].sampleBuffer) slot++;
    if (slot == 4 || !spd_blit_d_o || (base = spd_sample(2)) < 0) return nil;
    c.sampleBufferAttachments[slot].sampleBuffer = spd_d.samples;
    c.sampleBufferAttachments[slot].startOfEncoderSampleIndex = base;
    c.sampleBufferAttachments[slot].endOfEncoderSampleIndex = base + 1;
    id e = spd_blit_d_o(self, @selector(blitCommandEncoderWithDescriptor:), c);
    spd_begin(self, e, 'b', base);
    return e;
}
#define SPD_BLITTER(name, args, call, desc) \
    static id (*name##_o) args; \
    static id name args { \
        if (!spd_on() || spd_inside) return name##_o call; \
        spd_inside++; \
        id e = spd_blit_make(self, desc); \
        if (!e) spd_begin(self, e = name##_o call, 'b', -1); \
        spd_inside--; \
        return e; \
    }
SPD_BLITTER(spd_blit, (id self, SEL _cmd), (self, _cmd), nil)
SPD_BLITTER(spd_blit_d, (id self, SEL _cmd, MTLBlitPassDescriptor *d), (self, _cmd, d), d)

// Store actions left Unknown in the descriptor and set on the encoder.
static void spd_store(id enc, int what, MTLStoreAction s) {
    SPDEnc *e = spd_enc(enc);
    if (!e) return;
    os_unfair_lock_lock(&e->lock);
    for (int i = 0; i < e->natt; i++) if (e->atts[i].what == what) e->atts[i].store = s;
    os_unfair_lock_unlock(&e->lock);
}
#define SPD_STORES(p) \
    static void (*p##_c_o)(id, SEL, MTLStoreAction, NSUInteger); static void p##_c(id self, SEL _cmd, MTLStoreAction s, NSUInteger i) { spd_store(self, (int)i, s); p##_c_o(self, _cmd, s, i); } \
    static void (*p##_d_o)(id, SEL, MTLStoreAction); static void p##_d(id self, SEL _cmd, MTLStoreAction s) { spd_store(self, 8, s); p##_d_o(self, _cmd, s); } \
    static void (*p##_s_o)(id, SEL, MTLStoreAction); static void p##_s(id self, SEL _cmd, MTLStoreAction s) { spd_store(self, 9, s); p##_s_o(self, _cmd, s); }
SPD_STORES(spd_rst) SPD_STORES(spd_pst)

// ---- what goes on in one

#define SPD_BIND(name, how) \
    static void (*name##_o)(id, SEL, id, NSUInteger); \
    static void name(id self, SEL _cmd, id t, NSUInteger i) { if (t) spd_use(spd_enc(self), t, how); spd_inside++; name##_o(self, _cmd, t, i); spd_inside--; } \
    static void (*name##_all_o)(id, SEL, const id __unsafe_unretained *, NSRange); \
    static void name##_all(id self, SEL _cmd, const id __unsafe_unretained *t, NSRange r) { \
        SPDEnc *e = spd_enc(self); \
        for (NSUInteger i = 0; e && i < r.length; i++) spd_use(e, t[i], how); \
        spd_inside++; name##_all_o(self, _cmd, t, r); spd_inside--; \
    }
SPD_BIND(spd_vs, SPD_V) SPD_BIND(spd_fs, SPD_F) SPD_BIND(spd_ts, SPD_TILE) SPD_BIND(spd_os, SPD_MESH) SPD_BIND(spd_ms, SPD_MESH) 

// The same of buffers.
#define SPD_BUFFERS(name, how) \
    static void (*name##_o)(id, SEL, id, NSUInteger, NSUInteger); \
    static void name(id self, SEL _cmd, id b, NSUInteger o, NSUInteger i) { if (b) spd_use_any(spd_enc(self), b, YES, how); spd_inside++; name##_o(self, _cmd, b, o, i); spd_inside--; } \
    static void (*name##_all_o)(id, SEL, const id __unsafe_unretained *, const NSUInteger *, NSRange); \
    static void name##_all(id self, SEL _cmd, const id __unsafe_unretained *b, const NSUInteger *o, NSRange r) { \
        SPDEnc *e = spd_enc(self); \
        for (NSUInteger i = 0; e && i < r.length; i++) spd_use_any(e, b[i], YES, how); \
        spd_inside++; name##_all_o(self, _cmd, b, o, r); spd_inside--; \
    }
SPD_BUFFERS(spd_vb, SPD_V) SPD_BUFFERS(spd_fb, SPD_F) SPD_BUFFERS(spd_tib, SPD_TILE)

// A compute encoder's go in its slots: a dispatch uses what its pipeline does, not what's still bound.
static void spd_slot(SPDEnc *e, NSUInteger i, id r, BOOL buffer, NSUInteger offset) {
    if (!e || i >= SPD_SLOTS) return;
    if (!e->bound) e->bound = [SPDBound new];
    if (buffer) i += SPD_SLOTS;
    e->bound->t[i] = spd_res(r, buffer, YES);
    SPDSlot *s = &e->bound->slot[i];
    *s = (SPDSlot){.num = e->bound->t[i] ? e->bound->t[i]->num : 0, .offset = (uint32_t)offset};
    if (!r || buffer) return;
    id<MTLTexture> t = r;
    s->w = (uint32_t)t.width; s->h = (uint32_t)t.height; s->d = (uint32_t)MAX(t.depth, t.arrayLength); s->fmt = t.pixelFormat;
    s->level = t.parentRelativeLevel; s->levels = t.mipmapLevelCount;
}

static void spd_resident(SPDEnc *e, id r, MTLResourceUsage u) {
    if (e) spd_use_any(e, r, ![r conformsToProtocol:@protocol(MTLTexture)], (u & (MTLResourceUsageRead | (1 << 2)) ? SPD_RES_R : 0) | (u & MTLResourceUsageWrite ? SPD_RES_W : 0));  // 1 << 2: Sample
}
static void spd_heap(SPDEnc *e, id h) {
    if (!e || !h) return;
    uint32_t n = spd_number(h, &spd_heaps);
    os_unfair_lock_lock(&e->lock);
    int i = 0;
    while (i < e->nheaps && e->heaps[i] != n) i++;
    if (i == e->nheaps && i < 8) e->heaps[e->nheaps++] = n;
    os_unfair_lock_unlock(&e->lock);
}
#define SPD_VOID(name, args, call, note) static void (*name##_o) args; \
    static void name args { SPDEnc *e = spd_enc(self); if (e) { note; } spd_inside++; name##_o call; spd_inside--; }
typedef const id __unsafe_unretained *SPDIds;
// Twice: a render and a compute encoder have methods of their own, and a hook has one original.
#define SPD_RESIDENT(p) \
    SPD_VOID(p##_r, (id self, SEL _cmd, id r, NSUInteger u), (self, _cmd, r, u), spd_resident(e, r, u)) \
    SPD_VOID(p##_r_s, (id self, SEL _cmd, id r, NSUInteger u, NSUInteger s), (self, _cmd, r, u, s), spd_resident(e, r, u)) \
    SPD_VOID(p##_rs, (id self, SEL _cmd, SPDIds r, NSUInteger n, NSUInteger u), (self, _cmd, r, n, u), for (NSUInteger i = 0; i < n; i++) spd_resident(e, r[i], u)) \
    SPD_VOID(p##_rs_s, (id self, SEL _cmd, SPDIds r, NSUInteger n, NSUInteger u, NSUInteger s), (self, _cmd, r, n, u, s), for (NSUInteger i = 0; i < n; i++) spd_resident(e, r[i], u)) \
    SPD_VOID(p##_h, (id self, SEL _cmd, id h), (self, _cmd, h), spd_heap(e, h)) \
    SPD_VOID(p##_h_s, (id self, SEL _cmd, id h, NSUInteger s), (self, _cmd, h, s), spd_heap(e, h)) \
    SPD_VOID(p##_hs, (id self, SEL _cmd, SPDIds h, NSUInteger n), (self, _cmd, h, n), for (NSUInteger i = 0; i < n; i++) spd_heap(e, h[i])) \
    SPD_VOID(p##_hs_s, (id self, SEL _cmd, SPDIds h, NSUInteger n, NSUInteger s), (self, _cmd, h, n, s), for (NSUInteger i = 0; i < n; i++) spd_heap(e, h[i]))
SPD_RESIDENT(spd_ur) SPD_RESIDENT(spd_uc)

typedef const NSUInteger *SPDOffs;
SPD_VOID(spd_cs, (id self, SEL _cmd, id t, NSUInteger i), (self, _cmd, t, i), spd_slot(e, i, t, NO, 0))
SPD_VOID(spd_cs_all, (id self, SEL _cmd, SPDIds t, NSRange r), (self, _cmd, t, r), for (NSUInteger i = 0; i < r.length; i++) spd_slot(e, r.location + i, t[i], NO, 0))
SPD_VOID(spd_cb1, (id self, SEL _cmd, id b, NSUInteger o, NSUInteger i), (self, _cmd, b, o, i), spd_slot(e, i, b, YES, o))
SPD_VOID(spd_cb_all, (id self, SEL _cmd, SPDIds b, SPDOffs o, NSRange r), (self, _cmd, b, o, r), for (NSUInteger i = 0; i < r.length; i++) spd_slot(e, r.location + i, b[i], YES, o[i]))
SPD_VOID(spd_cb_off, (id self, SEL _cmd, NSUInteger o, NSUInteger i), (self, _cmd, o, i), if (e->bound && i < SPD_SLOTS) e->bound->slot[i + SPD_SLOTS].offset = (uint32_t)o)
SPD_VOID(spd_cbytes, (id self, SEL _cmd, const void *p, NSUInteger n, NSUInteger i), (self, _cmd, p, n, i), spd_slot(e, i, nil, YES, n))

static void spd_name(id p, NSString *label, id<MTLFunction> f, id<MTLFunction> g, MTLComputePipelineReflection *of);
static void spd_pso(SPDEnc *e, id p, BOOL compute) {
    uint32_t n = spd_number(p, &spd_psos);
    os_unfair_lock_lock(&e->lock);
    e->psoSets++;
    int i = 0;
    while (i < e->npso && e->psos[i] != n) i++;
    if (i == e->npso) { if (i < SPD_PSOS) e->psos[e->npso++] = n; }
    os_unfair_lock_unlock(&e->lock);
    SPDPso *known = objc_getAssociatedObject(p, &spd_pso_key);
    if (!known && compute) {  // made by a way that isn't hooked: it may have kept its reflection
        spd_name(p, [p label], nil, nil, [p respondsToSelector:@selector(reflection)] ? [(id<MTLComputePipelineState>)p reflection] : nil);
        known = objc_getAssociatedObject(p, &spd_pso_key);
    }
    if (compute) {
        objc_setAssociatedObject(e, &spd_num_key, @(n), OBJC_ASSOCIATION_RETAIN);  // the one in force, for the dispatch
        if (!e->bound) e->bound = [SPDBound new];
        e->bound->pso = known;
    }
    if (atomic_load_explicit(&spd_phase, memory_order_relaxed) != SPD_TIMING) return;
    os_unfair_lock_lock(&spd_lock);
    BOOL had = spd_pipelines[@(n)] != nil;
    os_unfair_lock_unlock(&spd_lock);
    if (had) return;
    // Metal is asked with no lock held: it may ask the device in turn, and those questions are hooked.
    NSMutableString *line = [NSMutableString stringWithFormat:@"P%u", n];
    if (compute) {
        id<MTLComputePipelineState> c = p;
        [line appendFormat:@" width=%lu max=%lu tgmem=%lu", (unsigned long)c.threadExecutionWidth, (unsigned long)c.maxTotalThreadsPerThreadgroup, (unsigned long)c.staticThreadgroupMemoryLength];
        if (known && known->known) [line appendFormat:@" reads=t%x:b%x writes=t%x:b%x", known->reads[0], known->reads[1], known->writes[0], known->writes[1]];
    }
    [line appendFormat:@" name=%@", known ? known->name : @"?"];
    os_unfair_lock_lock(&spd_lock);
    spd_pipelines[@(n)] = line;
    os_unfair_lock_unlock(&spd_lock);
}
SPD_VOID(spd_rpso, (id self, SEL _cmd, id p), (self, _cmd, p), if (p) spd_pso(e, p, NO))
SPD_VOID(spd_cpso, (id self, SEL _cmd, id p), (self, _cmd, p), if (p) spd_pso(e, p, YES))
SPD_VOID(spd_viewport, (id self, SEL _cmd, MTLViewport v), (self, _cmd, v), e->vw = MAX(e->vw, (uint32_t)MAX(v.originX + v.width, 0)); e->vh = MAX(e->vh, (uint32_t)MAX(v.originY + v.height, 0)))
SPD_VOID(spd_scissor, (id self, SEL _cmd, MTLScissorRect s), (self, _cmd, s), if (e->natt && (s.width < e->atts[0].w || s.height < e->atts[0].h)) e->scissored++)
SPD_VOID(spd_visible, (id self, SEL _cmd, NSUInteger m, NSUInteger o), (self, _cmd, m, o), if (m) e->occlusion++)

static void spd_draw(SPDEnc *e, NSUInteger vertices, NSUInteger instances) {
    os_unfair_lock_lock(&e->lock);
    e->draws++; e->instances += instances; e->vertices += (uint64_t)vertices * instances;
    os_unfair_lock_unlock(&e->lock);
}
#define SPD_COUNT(field) do { os_unfair_lock_lock(&e->lock); e->field++; os_unfair_lock_unlock(&e->lock); } while (0)
typedef NSUInteger U;
SPD_VOID(spd_d1, (id self, SEL _cmd, U p, U s, U n), (self, _cmd, p, s, n), spd_draw(e, n, 1))
SPD_VOID(spd_d2, (id self, SEL _cmd, U p, U s, U n, U i), (self, _cmd, p, s, n, i), spd_draw(e, n, i))
SPD_VOID(spd_d3, (id self, SEL _cmd, U p, U s, U n, U i, U b), (self, _cmd, p, s, n, i, b), spd_draw(e, n, i))
SPD_VOID(spd_d4, (id self, SEL _cmd, U p, U n, U t, id b, U o), (self, _cmd, p, n, t, b, o), spd_draw(e, n, 1))
SPD_VOID(spd_d5, (id self, SEL _cmd, U p, U n, U t, id b, U o, U i), (self, _cmd, p, n, t, b, o, i), spd_draw(e, n, i))
SPD_VOID(spd_d6, (id self, SEL _cmd, U p, U n, U t, id b, U o, U i, NSInteger v, U bi), (self, _cmd, p, n, t, b, o, i, v, bi), spd_draw(e, n, i))
SPD_VOID(spd_d7, (id self, SEL _cmd, U p, id b, U o), (self, _cmd, p, b, o), SPD_COUNT(indirect); spd_use_any(e, b, YES, SPD_V))
SPD_VOID(spd_d8, (id self, SEL _cmd, U p, U t, id x, U xo, id b, U o), (self, _cmd, p, t, x, xo, b, o), SPD_COUNT(indirect); spd_use_any(e, b, YES, SPD_V))
SPD_VOID(spd_icb, (id self, SEL _cmd, id b, NSRange r), (self, _cmd, b, r), SPD_COUNT(icb))
SPD_VOID(spd_icb_i, (id self, SEL _cmd, id b, id r, U o), (self, _cmd, b, r, o), SPD_COUNT(icb))
SPD_VOID(spd_cicb, (id self, SEL _cmd, id b, NSRange r), (self, _cmd, b, r), SPD_COUNT(icb))
SPD_VOID(spd_cicb_i, (id self, SEL _cmd, id b, id r, U o), (self, _cmd, b, r, o), SPD_COUNT(icb))
SPD_VOID(spd_tiles, (id self, SEL _cmd, MTLSize s), (self, _cmd, s), SPD_COUNT(tileDispatches))
SPD_VOID(spd_cfw, (id self, SEL _cmd, id f), (self, _cmd, f), e->fenceWaits++)
SPD_VOID(spd_cfu, (id self, SEL _cmd, id f), (self, _cmd, f), e->fenceUpdates++)
SPD_VOID(spd_bfw, (id self, SEL _cmd, id f), (self, _cmd, f), e->fenceWaits++)
SPD_VOID(spd_bfu, (id self, SEL _cmd, id f), (self, _cmd, f), e->fenceUpdates++)
SPD_VOID(spd_rfw, (id self, SEL _cmd, id f, U s), (self, _cmd, f, s), SPD_COUNT(fenceWaits))
SPD_VOID(spd_rfu, (id self, SEL _cmd, id f, U s), (self, _cmd, f, s), SPD_COUNT(fenceUpdates))
SPD_VOID(spd_barrier, (id self, SEL _cmd, U s), (self, _cmd, s), SPD_COUNT(barriers))
SPD_VOID(spd_barrier_r, (id self, SEL _cmd, SPDIds r, U n), (self, _cmd, r, n), SPD_COUNT(barriers))

static void spd_dispatch(SPDEnc *e, int kind, MTLSize n, MTLSize g) {
    SPDOp *o = spd_op(e, kind);
    o->pso = [objc_getAssociatedObject(e, &spd_num_key) unsignedIntValue];
    o->a[0] = (uint32_t)n.width; o->a[1] = (uint32_t)n.height; o->a[2] = (uint32_t)n.depth;
    o->b[0] = (uint32_t)g.width; o->b[1] = (uint32_t)g.height; o->b[2] = (uint32_t)g.depth;
    o->barriers = e->barriers;
    SPDBound *b = e->bound;
    if (!b) return;
    SPDPso *p = b->pso;
    BOOL keep = e->op && o >= e->op && o < e->op + SPD_OPS;
    if (keep) o->binds = calloc(2 * SPD_SLOTS, sizeof *o->binds);
    os_unfair_lock_lock(&e->lock);
    for (int i = 0; i < 2 * SPD_SLOTS; i++) {
        uint32_t bit = 1u << (i % SPD_SLOTS), in = p ? p->reads[i / SPD_SLOTS] & bit : 0, out = p ? p->writes[i / SPD_SLOTS] & bit : 0;
        if (p && p->known && !in && !out) continue;
        if (o->binds) o->binds[i] = b->slot[i];
        if (b->t[i]) spd_used(e, b->t[i], SPD_C | (in ? SPD_IN : 0) | (out ? SPD_OUT : 0));
    }
    os_unfair_lock_unlock(&e->lock);
}
SPD_VOID(spd_c1, (id self, SEL _cmd, MTLSize n, MTLSize g), (self, _cmd, n, g), spd_dispatch(e, SPD_DISPATCH, n, g))
SPD_VOID(spd_c2, (id self, SEL _cmd, MTLSize n, MTLSize g), (self, _cmd, n, g), spd_dispatch(e, SPD_DISPATCH_THREADS, n, g))
SPD_VOID(spd_c3, (id self, SEL _cmd, id b, U o, MTLSize g), (self, _cmd, b, o, g), e->indirect++; spd_use_any(e, b, YES, SPD_C | SPD_IN); spd_dispatch(e, SPD_DISPATCH_INDIRECT, MTLSizeMake(0, 0, 0), g))

static uint32_t spd_num(id<MTLTexture> t) { SPDTex *r = spd_tex(t); return r ? r->num : 0; }
static void spd_copy(SPDEnc *e, int kind, id s, id d, MTLSize z, uint64_t bytes, NSUInteger extra) {
    BOOL st = kind == SPD_COPY_TT || kind == SPD_COPY_TB || kind == SPD_MIPS || kind == SPD_OPTIMIZE, dt = kind == SPD_COPY_TT || kind == SPD_COPY_BT;
    if (kind == SPD_COPY_BT && !spd_tex(d)) { e->uploads++; e->uploadBytes += bytes; return; }  // the client's own textures: only a sum
    SPDTex *sr = st ? spd_tex(s) : spd_res(s, YES, YES), *dr = dt ? spd_tex(d) : spd_res(d, YES, YES);
    os_unfair_lock_lock(&e->lock);
    if (sr) spd_used(e, sr, SPD_BLIT_R | (kind == SPD_MIPS ? SPD_BLIT_W : 0));
    if (dr) spd_used(e, dr, SPD_BLIT_W);
    os_unfair_lock_unlock(&e->lock);
    SPDOp *o = spd_op(e, kind);
    o->src = sr ? sr->num : 0; o->dst = dr ? dr->num : 0; o->bytes = bytes; o->extra = (uint32_t)extra;
    o->a[0] = (uint32_t)z.width; o->a[1] = (uint32_t)z.height; o->a[2] = (uint32_t)z.depth;
    if (st) { o->b[0] = (uint32_t)[(id<MTLTexture>)s width]; o->b[1] = (uint32_t)[(id<MTLTexture>)s height]; o->b[2] = (uint32_t)[(id<MTLTexture>)s pixelFormat]; }
}
static MTLSize spd_size(id<MTLTexture> t) { return MTLSizeMake(t.width, t.height, t.depth); }
SPD_VOID(spd_tt, (id self, SEL _cmd, id s, U ss, U sl, MTLOrigin so, MTLSize z, id d, U ds, U dl, MTLOrigin dO), (self, _cmd, s, ss, sl, so, z, d, ds, dl, dO), spd_copy(e, SPD_COPY_TT, s, d, z, 0, sl))
SPD_VOID(spd_tt_n, (id self, SEL _cmd, id s, U ss, U sl, id d, U ds, U dl, U ns, U nl), (self, _cmd, s, ss, sl, d, ds, dl, ns, nl), spd_copy(e, SPD_COPY_TT, s, d, spd_size(s), 0, sl))
SPD_VOID(spd_tt_all, (id self, SEL _cmd, id s, id d), (self, _cmd, s, d), spd_copy(e, SPD_COPY_TT, s, d, spd_size(s), 0, 0))
SPD_VOID(spd_tb, (id self, SEL _cmd, id s, U ss, U sl, MTLOrigin so, MTLSize z, id d, U o, U br, U bi), (self, _cmd, s, ss, sl, so, z, d, o, br, bi), spd_copy(e, SPD_COPY_TB, s, d, z, (uint64_t)br * z.height, sl))
SPD_VOID(spd_tb_opt, (id self, SEL _cmd, id s, U ss, U sl, MTLOrigin so, MTLSize z, id d, U o, U br, U bi, U op), (self, _cmd, s, ss, sl, so, z, d, o, br, bi, op), spd_copy(e, SPD_COPY_TB, s, d, z, (uint64_t)br * z.height, sl))
SPD_VOID(spd_bt, (id self, SEL _cmd, id s, U o, U br, U bi, MTLSize z, id d, U ds, U dl, MTLOrigin dO), (self, _cmd, s, o, br, bi, z, d, ds, dl, dO), spd_copy(e, SPD_COPY_BT, s, d, z, bi ? bi : (uint64_t)br * z.height, dl))
SPD_VOID(spd_bt_opt, (id self, SEL _cmd, id s, U o, U br, U bi, MTLSize z, id d, U ds, U dl, MTLOrigin dO, U op), (self, _cmd, s, o, br, bi, z, d, ds, dl, dO, op), spd_copy(e, SPD_COPY_BT, s, d, z, bi ? bi : (uint64_t)br * z.height, dl))
SPD_VOID(spd_bb, (id self, SEL _cmd, id s, U so, id d, U dO, U n), (self, _cmd, s, so, d, dO, n), spd_copy(e, SPD_COPY_BB, s, d, MTLSizeMake(0, 0, 0), n, 0))
SPD_VOID(spd_fill, (id self, SEL _cmd, id b, NSRange r, uint8_t v), (self, _cmd, b, r, v), spd_copy(e, SPD_FILL, nil, b, MTLSizeMake(0, 0, 0), r.length, 0))
SPD_VOID(spd_mips, (id self, SEL _cmd, id t), (self, _cmd, t), spd_copy(e, SPD_MIPS, t, nil, spd_size(t), 0, [t mipmapLevelCount]))
SPD_VOID(spd_opt, (id self, SEL _cmd, id t), (self, _cmd, t), spd_copy(e, SPD_OPTIMIZE, t, nil, spd_size(t), 0, 0))

// A handle that goes into an argument buffer is noted whenever it's taken, in a dump or not. Its later uses show
// only as a useResource or a heap, which Metal asks for.
static void (*spd_arg_o)(id, SEL, id, NSUInteger);
static void spd_arg(id self, SEL _cmd, id t, NSUInteger i) { SPDTex *r = spd_tex(t); if (r) r->taken = 1; spd_arg_o(self, _cmd, t, i); }
static void (*spd_args_o)(id, SEL, SPDIds, NSRange);
static void spd_args(id self, SEL _cmd, SPDIds t, NSRange n) { for (NSUInteger i = 0; i < n.length; i++) { SPDTex *r = spd_tex(t[i]); if (r) r->taken = 1; } spd_args_o(self, _cmd, t, n); }
static MTLResourceID (*spd_handle_o)(id, SEL);
static MTLResourceID spd_handle(id self, SEL _cmd) {
    if (!spd_inside) { SPDTex *r = spd_tex(self); if (r) r->taken = 1; }  // Metal takes one itself for every bind
    return spd_handle_o(self, _cmd);
}

// ---- command buffers

#define SPD_MAKE(name, args, call) static id (*name##_o) args; \
    static id name args { id cb = name##_o call; if (cb && spd_on() && !spd_inside) (void)spd_buf(cb, NO); return cb; }
SPD_MAKE(spd_cb, (id self, SEL _cmd), (self, _cmd))
SPD_MAKE(spd_cb_u, (id self, SEL _cmd), (self, _cmd))
SPD_MAKE(spd_cb_d, (id self, SEL _cmd, id d), (self, _cmd, d))
static id (*spd_mtl4_make_o)(id, SEL) NS_RETURNS_RETAINED;
NS_RETURNS_RETAINED static id spd_mtl4_make(id self, SEL _cmd) { atomic_fetch_add(&spd_mtl4, 1); return spd_mtl4_make_o(self, _cmd); }

static void (*spd_wait_o)(id, SEL, id, uint64_t);
static void spd_wait(id self, SEL _cmd, id ev, uint64_t v) { if (spd_on()) spd_buf(self, YES)->waits++; spd_wait_o(self, _cmd, ev, v); }
static void (*spd_signal_o)(id, SEL, id, uint64_t);
static void spd_signal(id self, SEL _cmd, id ev, uint64_t v) { if (spd_on()) spd_buf(self, YES)->signals++; spd_signal_o(self, _cmd, ev, v); }

static void spd_presenting(id cb, id drawable) {
    if (!spd_on()) return;
    SPDBuf *b = spd_buf(cb, YES);
    b->presents = YES;
    if ([drawable respondsToSelector:@selector(texture)]) b->present = spd_num([drawable texture]);
}
static void (*spd_present_o)(id, SEL, id);
static void spd_present(id self, SEL _cmd, id d) { spd_presenting(self, d); spd_present_o(self, _cmd, d); }
static void (*spd_present_at_o)(id, SEL, id, double);
static void spd_present_at(id self, SEL _cmd, id d, double t) { spd_presenting(self, d); spd_present_at_o(self, _cmd, d, t); }
static void (*spd_present_after_o)(id, SEL, id, double);
static void spd_present_after(id self, SEL _cmd, id d, double t) { spd_presenting(self, d); spd_present_after_o(self, _cmd, d, t); }

static void (*spd_enqueue_o)(id, SEL);
static void spd_enqueue(id self, SEL _cmd) {
    if (spd_on()) { SPDBuf *b = spd_buf(self, YES); if (!b->order) b->order = atomic_fetch_add(&spd_order, 1) + 1; }
    spd_enqueue_o(self, _cmd);
}
static void (*spd_commit_o)(id, SEL);
static void spd_commit(id self, SEL _cmd) {
    int phase = atomic_load_explicit(&spd_phase, memory_order_relaxed);
    if (phase != SPD_IDLE) {
        SPDBuf *b = spd_buf(self, YES);
        dispatch_group_t group = nil;
        os_unfair_lock_lock(&spd_lock);
        if (spd_on() && b->gen == atomic_load(&spd_gen) && !b->committed) {
            if (!b->order) b->order = atomic_fetch_add(&spd_order, 1) + 1;
            b->committed = YES;
            b->frame = atomic_load(&spd_frames);
            [spd_d.bufs addObject:b];
            if (phase == SPD_TIMING) dispatch_group_enter(group = spd_d.gpu);
        }
        os_unfair_lock_unlock(&spd_lock);
        if (group) [self addCompletedHandler:^(id<MTLCommandBuffer> done) {
            b->t0 = done.GPUStartTime; b->t1 = done.GPUEndTime; b->status = (int)done.status;
            dispatch_group_leave(group);
        }];
    }
    spd_commit_o(self, _cmd);
}

// ---- what became of it all, and the lines

static const char *const spd_loads[] = {"dontcare", "load", "clear"};
static const char *const spd_stores[] = {"dontcare", "store", "resolve", "store+resolve", "unknown", "custom"};
static const char *const spd_storages[] = {"shared", "managed", "private", "memoryless"};

static BOOL spd_stored(const SPDAtt *a) {
    return a->resolve ? a->store == MTLStoreActionMultisampleResolve || a->store == MTLStoreActionStoreAndMultisampleResolve
                      : a->store == MTLStoreActionStore || a->store == MTLStoreActionStoreAndMultisampleResolve || a->store == MTLStoreActionCustomSampleDepthStore;
}
static void spd_fate(SPDTex *t, int i, NSString *what) {
    SPDEnc *e = t->open[i].enc;
    if (!e) return;
    snprintf(e->atts[t->open[i].att].fate, sizeof e->atts->fate, "%s", what.UTF8String);
    t->open[i].enc = nil;  // who wrote it (by) stays, for the next load
}
static void spd_read_by(SPDChain *c, const char *name) {
    if (!c || (c->nreaders && c->nreaders <= SPD_READERS && !strcmp(c->readers[c->nreaders - 1], name))) return;
    if (c->nreaders < SPD_READERS) snprintf(c->readers[c->nreaders], sizeof c->readers[0], "%s", name);
    c->nreaders++;
}
static SPDChain *spd_written(SPDTex *t, SPDEnc *e) {
    SPDChain *c = [SPDChain new];
    snprintf(c->by, sizeof c->by, "%s", e->name);
    return t->chain = c;
}
// Whole resources, not levels or slices: who wrote what this encoder reads, and who'll read what it writes.
static void spd_link(SPDEnc *e) {
    static const uint16_t outs = SPD_OUT | SPD_RES_W | SPD_BLIT_W;
    e->from = [NSMutableArray array]; e->to = [NSMutableArray array]; e->attTo = [NSMutableArray array];
    for (int i = 0; i < e->natt; i++) if (e->atts[i].load == MTLLoadActionLoad && !e->atts[i].resolve) spd_read_by(e->att[i]->chain, e->name);
    for (NSUInteger i = 0; i < e->use.count; i++) {
        BOOL reads = e->how[i] & ~outs & ~SPD_C || !(e->how[i] & outs);
        [e->from addObject:reads && e->use[i]->chain ? e->use[i]->chain : NSNull.null];
        if (reads) spd_read_by(e->use[i]->chain, e->name);
    }
    for (NSUInteger i = 0; i < e->use.count; i++) [e->to addObject:e->how[i] & outs ? spd_written(e->use[i], e) : NSNull.null];
    for (int i = 0; i < e->natt; i++) [e->attTo addObject:spd_stored(&e->atts[i]) ? spd_written(e->att[i], e) : NSNull.null];
}
static NSString *spd_readers(id chain) {
    if (chain == NSNull.null) return @"";
    SPDChain *c = chain;
    NSMutableString *s = [NSMutableString stringWithString:@">"];
    for (uint32_t i = 0; i < MIN(c->nreaders, SPD_READERS); i++) [s appendFormat:@"%s%s", i ? "+" : "", c->readers[i]];
    if (c->nreaders > SPD_READERS) [s appendString:@"+more"];
    return c->nreaders ? s : @">nobody";
}
// Every encoder in order: what was stored and what came of it. Touches only the notes, on one thread.
static void spd_follow(NSArray<SPDBuf *> *bufs) {
    NSHashTable<SPDTex *> *all = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    NSMutableDictionary<NSNumber *, NSMutableArray<SPDTex *> *> *heaps = [NSMutableDictionary dictionary];
    for (SPDBuf *b in bufs) for (SPDEnc *e in b->encs) for (NSArray<SPDTex *> *a in @[ e->att ?: @[], e->use ?: @[] ]) for (SPDTex *t in a) {
        t->nopen = 0;
        t->chain = nil;
        if (t->heap && ![all containsObject:t]) {
            if (!heaps[@(t->heap)]) heaps[@(t->heap)] = [NSMutableArray array];
            [heaps[@(t->heap)] addObject:t];
        }
        [all addObject:t];
    }
    uint64_t last = 0;
    for (SPDBuf *b in bufs) {
        last = b->order;
        for (SPDEnc *e in b->encs) {
            spd_link(e);
            for (NSUInteger i = 0; i < e->use.count; i++) {
                SPDTex *t = e->use[i];
                uint16_t how = e->how[i];
                const char *w = how == SPD_BLIT_W ? "blitted-over" : how & (SPD_RES_W | SPD_C) ? "compute" : "read";
                for (int k = 0; k < t->nopen; k++) {
                    spd_fate(t, k, [NSString stringWithFormat:@"%s:%s", w, e->name]);
                    if (how & (SPD_BLIT_W | SPD_RES_W)) snprintf(t->open[k].by, sizeof t->open[k].by, "%s", e->name);
                }
            }
            for (int h = 0; h < e->nheaps; h++) for (SPDTex *t in heaps[@(e->heaps[h])])
                for (int k = 0; k < t->nopen; k++) if (t->open[k].enc) spd_fate(t, k, [NSString stringWithFormat:@"maybe-heap:%s", e->name]);
            for (int i = 0; i < e->natt; i++) {
                SPDAtt *a = &e->atts[i];
                SPDTex *t = e->att[i];
                uint32_t key = a->level << 16 | (a->slice & 0x7fff) << 1 | (a->what == 9);
                int k = 0;
                while (k < t->nopen && t->open[k].key != key) k++;
                if (k == 24) { snprintf(a->fate, sizeof a->fate, "untracked"); continue; }
                if (k == t->nopen) { t->nopen++; memset(&t->open[k], 0, sizeof t->open[k]); t->open[k].key = key; }
                snprintf(a->from, sizeof a->from, "%s", t->open[k].by[0] ? t->open[k].by : "before");
                spd_fate(t, k, [NSString stringWithFormat:@"%s:%s", a->load == MTLLoadActionLoad ? "loaded" : "overwritten", e->name]);
                if (!spd_stored(a)) { snprintf(t->open[k].by, sizeof t->open[k].by, "nothing"); continue; }
                snprintf(t->open[k].by, sizeof t->open[k].by, "%s", e->name);
                t->open[k].enc = e;
                t->open[k].att = i;
            }
        }
    }
    for (SPDTex *t in all) for (int k = 0; k < t->nopen; k++) {
        uint64_t freed = atomic_load(&t->freed);
        // Freed by another thread while the last buffers went in: only a texture gone before the end counts.
        spd_fate(t, k, freed && freed <= last ? @"freed" : t->taken ? @"unused?argbuf" : t->surface ? @"unused?surface" : @"unused");
        t->nopen = 0;
    }
}

static NSString *spd_opline(const SPDOp *o) {
    char s[24] = "tex", d[24] = "tex";
    BOOL tb = o->kind == SPD_COPY_TB, bt = o->kind == SPD_COPY_BT, bb = o->kind == SPD_COPY_BB || o->kind == SPD_FILL;
    if (o->src) snprintf(s, sizeof s, "%c%u", bt || bb ? 'U' : 'T', o->src);
    if (o->dst) snprintf(d, sizeof d, "%c%u", tb || bb ? 'U' : 'T', o->dst);
    switch (o->kind) {
        case SPD_DISPATCH: return [NSString stringWithFormat:@"groups:%ux%ux%u/%ux%ux%u:P%u", o->a[0], o->a[1], o->a[2], o->b[0], o->b[1], o->b[2], o->pso];
        case SPD_DISPATCH_THREADS: return [NSString stringWithFormat:@"threads:%ux%ux%u/%ux%ux%u:P%u", o->a[0], o->a[1], o->a[2], o->b[0], o->b[1], o->b[2], o->pso];
        case SPD_DISPATCH_INDIRECT: return [NSString stringWithFormat:@"indirect:?/%ux%ux%u:P%u", o->b[0], o->b[1], o->b[2], o->pso];
        case SPD_COPY_TT: return [NSString stringWithFormat:@"copy:%s>%s:%ux%ux%u:of%ux%u:f%u:mip%u", s, d, o->a[0], o->a[1], o->a[2], o->b[0], o->b[1], o->b[2], o->extra];
        case SPD_COPY_TB: return [NSString stringWithFormat:@"copy:%s>%s:%ux%ux%u:of%ux%u:f%u:mip%u", s, d, o->a[0], o->a[1], o->a[2], o->b[0], o->b[1], o->b[2], o->extra];
        case SPD_COPY_BT: return [NSString stringWithFormat:@"copy:%s>%s:%ux%ux%u", s, d, o->a[0], o->a[1], o->a[2]];
        case SPD_COPY_BB: return [NSString stringWithFormat:@"copy:%s>%s:%llu", s, d, o->bytes];
        case SPD_FILL: return [NSString stringWithFormat:@"fill:%s:%llu", d, o->bytes];
        case SPD_MIPS: return [NSString stringWithFormat:@"mips:%s:%ux%u:f%u:n%u", s, o->a[0], o->a[1], o->b[2], o->extra];
        default: return [NSString stringWithFormat:@"optimize:%s:%ux%u", s, o->a[0], o->a[1]];
    }
}

static void spd_write(NSArray<SPDBuf *> *bufs, NSArray<NSNumber *> *starts, NSUInteger first, NSUInteger end, int frame0, const MTLCounterResultTimestamp *ts, NSUInteger nts, double (^when)(uint64_t)) {
    NSMutableDictionary<NSNumber *, SPDTex *> *seen = [NSMutableDictionary dictionary];
    NSMutableSet<NSNumber *> *psos = [NSMutableSet set];
    uint32_t icb = 0, indirect = 0, early = 0, heapUses = 0, untimed = 0, skewed = 0;
    double zero = 0;
    for (NSUInteger i = first; i < end; i++) if (bufs[i]->t0 > 0 && (!zero || bufs[i]->t0 < zero)) zero = bufs[i]->t0;
    int f = frame0 - 1;
    for (NSUInteger i = first; i < end; i++) @autoreleasepool {
        if ([starts containsObject:@(i)]) f++;
        SPDBuf *b = bufs[i];
        early += b->early;
        spd_say([NSString stringWithFormat:@"buffer F%dB%lu queue=%u gpu=%.3f-%.3f status=%d encoders=%lu waits=%u signals=%u%@%@", f, (unsigned long)(i - [starts[f] unsignedIntegerValue]),
                 b->queue, (b->t0 - zero) * 1e3, (b->t1 - zero) * 1e3, b->status, (unsigned long)b->encs.count, b->waits, b->signals,
                 b->presents ? [NSString stringWithFormat:@" present=T%u", b->present] : @"", b->early ? @" early" : @""]);
        for (SPDEnc *e in b->encs) {
            NSMutableString *o = [NSMutableString stringWithFormat:@"%s %s", e->kind == 'c' ? "compute" : e->kind == 'b' ? "blit" : "render", e->name];
            icb += e->icb; indirect += e->indirect; heapUses += e->nheaps;
            BOOL render = e->kind == 'r' || e->kind == 'p';
            if (e->base >= 0 && e->base + (render ? 4 : 2) <= (int)nts && ts) {
                for (int s = 0; s < (render ? 2 : 1); s++) {
                    uint64_t x = ts[e->base + s * 2].timestamp, y = ts[e->base + s * 2 + 1].timestamp;
                    if (!x || !y || x == MTLCounterErrorValue || y == MTLCounterErrorValue || y < x) continue;  // a stage that didn't run
                    double a = when(x), z = when(y);
                    if (a < b->t0 - 0.002 || z > b->t1 + 0.002) skewed++;
                    [o appendFormat:@" %s=%.3f-%.3f", !render ? "C" : s ? "F" : "V", (a - zero) * 1e3, (z - zero) * 1e3];
                }
            } else untimed++;
            if (render) {
                [o appendFormat:@" draws=%u inst=%u vtx=%llu pso=%u/%d view=%ux%u scissored=%u", e->draws, e->instances, e->vertices, e->psoSets, e->npso, e->vw, e->vh, e->scissored];
                if (e->indirect) [o appendFormat:@" indirect=%u", e->indirect];
                if (e->icb) [o appendFormat:@" icb=%u", e->icb];
                if (e->tileDispatches || e->tileW) [o appendFormat:@" tile=%ux%u/%u", e->tileW, e->tileH, e->tileDispatches];
                if (e->layers) [o appendFormat:@" layers=%u", e->layers];
                if (e->occlusion) [o appendFormat:@" occlusion=%u", e->occlusion];
                if (e->kind == 'p') [o appendFormat:@" parallel=%u", e->children];
                if (!e->natt) [o appendString:@" noattachments"];
            } else if (e->kind == 'c') [o appendFormat:@" type=%s%@", e->concurrent ? "concurrent" : "serial", e->icb ? [NSString stringWithFormat:@" icb=%u", e->icb] : @""];
            if (e->barriers) [o appendFormat:@" barriers=%u", e->barriers];
            for (int k = 0; k < e->natt; k++) {
                SPDAtt *a = &e->atts[k];
                SPDTex *t = e->att[k];
                seen[@(t->num)] = t;
                [o appendFormat:@" %s%d%s=T%u.%u.%u:f%u:%ux%u:%s<%s:%s", a->what < 8 ? "c" : a->what == 8 ? "d" : "s", a->what < 8 ? a->what : 0, a->resolve ? "r" : "", t->num, a->level, a->slice,
                 a->fmt, a->w, a->h, a->load < 3 ? spd_loads[a->load] : "?", a->load == MTLLoadActionLoad ? a->from : "-", a->store < 6 ? spd_stores[a->store] : "?"];
                if (spd_stored(a)) [o appendFormat:@">%s", a->fate[0] ? a->fate : "?"];
            }
            NSString *(^hows)(uint16_t) = ^(uint16_t h) {
                NSMutableString *w = [NSMutableString string];
                for (int k = 0; k < 11; k++) if (h >> k & 1) [w appendFormat:@"%c", "vftmcrwRWio"[k]];
                return w;
            };
            for (NSUInteger k = 0; k < e->use.count; k++) {
                SPDTex *t = e->use[k];
                seen[@(t->num)] = t;
                SPDChain *from = e->from[k];
                [o appendFormat:@"%s%c%u:%@%@%@", k ? "," : " uses=", t->buffer ? 'U' : 'T', t->num, hows(e->how[k]),
                 (id)from == NSNull.null ? @"" : [NSString stringWithFormat:@"<%s", from->by], spd_readers(e->to[k])];
            }
            for (NSUInteger k = 0; k < e->aux.count; k++) {
                SPDTex *t = e->aux[k];
                seen[@(t->num)] = t;
                [o appendFormat:@"%s%c%u:%@", k ? "," : " also=", t->buffer ? 'U' : 'T', t->num, hows(e->auxHow[k])];
            }
            for (int k = 0; render && k < e->npso; k++) { [o appendFormat:@"%sP%u", k ? "," : " psos=", e->psos[k]]; [psos addObject:@(e->psos[k])]; }
            if (render) for (int k = 0; k < e->natt; k++) if (e->attTo[k] != NSNull.null && ((SPDChain *)e->attTo[k])->nreaders)
                [o appendFormat:@" T%u.readby=%@", e->att[k]->num, [spd_readers(e->attTo[k]) substringFromIndex:1]];
            if (e->fenceWaits || e->fenceUpdates) [o appendFormat:@" fences=%u/%u", e->fenceWaits, e->fenceUpdates];
            if (e->other) [o appendFormat:@" othertex=%u", e->other];
            for (int k = 0; k < e->nheaps; k++) [o appendFormat:@"%sH%u", k ? "," : " heaps=", e->heaps[k]];
            if (e->ops) {
                [o appendFormat:@" n=%u ops=", e->ops];
                for (int k = 0; k < e->nops; k++) {
                    [o appendFormat:@"%s%@", k ? "," : "", spd_opline(&e->op[k])];
                    if (e->op[k].pso) [psos addObject:@(e->op[k].pso)];
                }
            }
            if (e->uploads) [o appendFormat:@" uploads=%llu:%llu", e->uploads, e->uploadBytes];
            spd_say(o);
            uint32_t barriers = 0;
            for (int k = 0; k < e->nops; k++) {  // a dispatch's bindings, a line each
                SPDOp *p = &e->op[k];
                if (!p->binds) continue;
                NSMutableString *l = [NSMutableString stringWithFormat:@"dispatch %sD%d %@%s", e->name, k, spd_opline(p), p->barriers > barriers ? " after-barrier" : ""];
                barriers = p->barriers;
                for (int i = 0; i < 2 * SPD_SLOTS; i++) {
                    SPDSlot x = p->binds[i];
                    if (x.num) [l appendFormat:@" %c%d=%c%u", i < SPD_SLOTS ? 't' : 'b', i % SPD_SLOTS, i < SPD_SLOTS ? 'T' : 'U', x.num];
                    if (x.w) [l appendFormat:@":%ux%ux%u:f%u:mip%u/%u", x.w, x.h, x.d, x.fmt, x.level, x.levels];
                    if (x.num && x.offset) [l appendFormat:@"+%u", x.offset];
                    else if (x.offset) [l appendFormat:@" b%d=bytes:%u", i % SPD_SLOTS, x.offset];
                }
                spd_say(l);
            }
        }
    }
    for (NSNumber *n in [seen.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        SPDTex *t = seen[n];
        if (t->buffer) {
            spd_say([NSString stringWithFormat:@"memory U%u bytes=%llu storage=%s hazard=%u%@", t->num, t->bytes, spd_storages[t->storage & 3], t->hazard,
                     t->heap ? [NSString stringWithFormat:@" heap=H%u", t->heap] : @""]);
            continue;
        }
        spd_say([NSString stringWithFormat:@"texture T%u %ux%ux%u layers=%u mips=%u samples=%u type=%u f%u storage=%s usage=0x%x bytes=%llu compression=%u hazard=%u%@%s%s%s", t->num, t->w, t->h, t->d, t->layers,
                 t->mips, t->samples, t->type, t->fmt, spd_storages[t->storage & 3], t->usage, t->bytes, t->compression, t->hazard, t->heap ? [NSString stringWithFormat:@" heap=H%u", t->heap] : @"",
                 t->surface ? " surface" : "", t->fbonly ? " framebufferonly" : "", t->taken ? " argbuf" : ""]);
    }
    os_unfair_lock_lock(&spd_lock);
    NSDictionary *facts = [spd_pipelines copy];
    os_unfair_lock_unlock(&spd_lock);
    for (NSNumber *n in [psos.allObjects sortedArrayUsingSelector:@selector(compare:)]) if (facts[n]) spd_say([NSString stringWithFormat:@"pipeline %@", facts[n]]);
    spd_say([NSString stringWithFormat:@"notseen: draws in %u indirect command buffers, sizes of %u indirect draws or dispatches, %u heaps used, %u buffers begun early, "
             "%u encoders untimed, %u times off, %u Metal 4 queues, %u methods not hooked", icb, indirect, heapUses, early, untimed, skewed, atomic_load(&spd_mtl4), spd_unhooked]);
}

static id<MTLCounterSampleBuffer> spd_samples(id<MTLDevice> dev) {
    if (!spd_times || ![dev supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) return nil;
    MTLCounterSampleBufferDescriptor *d = [MTLCounterSampleBufferDescriptor new];
    for (id<MTLCounterSet> s in dev.counterSets) if ([s.name isEqual:MTLCommonCounterSetTimestamp]) d.counterSet = s;
    if (!d.counterSet) return nil;
    d.storageMode = MTLStorageModeShared;
    d.sampleCount = SPD_SAMPLES;
    NSError *err = nil;
    id<MTLCounterSampleBuffer> b = [dev newCounterSampleBufferWithDescriptor:d error:&err];
    if (!b) spd_say([NSString stringWithFormat:@"no sample buffer: %@", err.localizedDescription]);
    return b;
}

static id<MTLDevice> spd_device;
static id<MTLCounterSampleBuffer> spd_spare;

static void spd_finish(void) {
    NSMutableArray<SPDBuf *> *bufs = spd_d.bufs;
    long late = dispatch_group_wait(spd_d.gpu, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    MTLTimestamp cpu1 = 0, gpu1 = 0;
    [spd_device sampleTimestamps:&cpu1 gpuTimestamp:&gpu1];
    [bufs sortUsingComparator:^(SPDBuf *a, SPDBuf *b) { return a->order < b->order ? NSOrderedAscending : a->order > b->order ? NSOrderedDescending : NSOrderedSame; }];
    // A frame ends with the buffer that presents. With the frame rate capped, the AppKit shim presents for the
    // client and no buffer says so: then a new drawable starts the next one.
    NSMutableArray<NSNumber *> *starts = [NSMutableArray arrayWithObject:@0];
    BOOL presents = NO;
    for (SPDBuf *b in bufs) presents |= b->presents;
    for (NSUInteger i = 1; i < bufs.count; i++)
        if (presents ? bufs[i - 1]->presents : bufs[i]->frame != bufs[i - 1]->frame) [starts addObject:@(i)];
    for (NSUInteger f = 0, i = 0; i < bufs.count; i++) {
        while (f + 1 < starts.count && starts[f + 1].unsignedIntegerValue <= i) f++;
        for (NSUInteger k = 0; k < bufs[i]->encs.count; k++)
            snprintf(bufs[i]->encs[k]->name, sizeof bufs[i]->encs[k]->name, "F%luB%luE%lu", (unsigned long)f, (unsigned long)(i - starts[f].unsignedIntegerValue), (unsigned long)k);
    }
    spd_follow(bufs);
    NSData *data = spd_d.samples && !late ? [spd_d.samples resolveCounterRange:NSMakeRange(0, MIN(atomic_load(&spd_next_sample), SPD_SAMPLES))] : nil;
    MTLTimestamp cpu0 = spd_d.cpu0, gpu0 = spd_d.gpu0;
    // The two clocks are read together at both ends of the dump; the CPU's is the one GPUStartTime is in.
    double rate = gpu1 > gpu0 ? (double)(cpu1 - cpu0) / (double)(gpu1 - gpu0) : 1;
    NSUInteger last = MIN(starts.count - 1, (NSUInteger)(SPD_WARM + SPD_PRINT));
    spd_say([NSString stringWithFormat:@"dump %d begin at=%.1f frames=%lu watched=%d buffers=%lu encoders=%u timed=%d memory=%llu", spd_d.number, spd_d.began,
             (unsigned long)(last > SPD_WARM ? last - SPD_WARM : 0), (int)starts.count, (unsigned long)bufs.count, atomic_load(&spd_encs), data != nil, spd_d.memory]);
    if (last > SPD_WARM)
        spd_write(bufs, starts, starts[SPD_WARM].unsignedIntegerValue, starts[last].unsignedIntegerValue, SPD_WARM, data.bytes, data.length / sizeof(MTLCounterResultTimestamp),
                  ^double(uint64_t g) { return (cpu0 + ((double)g - (double)gpu0) * rate) / 1e9; });
    spd_say([NSString stringWithFormat:@"dump %d end", spd_d.number]);
    __attribute__((objc_precise_lifetime)) id<MTLCounterSampleBuffer> done = spd_d.samples;  // let go of after the lock
    os_unfair_lock_lock(&spd_lock);
    spd_d.bufs = nil;
    spd_d.samples = nil;
    os_unfair_lock_unlock(&spd_lock);
    spd_spare = spd_d.number < SPD_DUMPS ? spd_samples(spd_device) : nil;
    spd_due = spd_d.number < SPD_DUMPS ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + (uint64_t)(spd_every * 1e9) : UINT64_MAX;
}

// Each new drawable moves the dump on. The client takes them on one thread; the lock is for a client that doesn't.
static id (*spd_drawable_o)(id, SEL);
static id spd_drawable(id self, SEL _cmd) {
    id d = spd_drawable_o(self, _cmd);
    static _Atomic uint64_t start;
    static BOOL finishing;
    uint64_t frame = atomic_fetch_add(&spd_frames, 1) + 1, now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    // Metal's answers for a dump that may start now, read before the lock: Metal may ask the device in turn, and
    // those questions are hooked.
    MTLTimestamp cpu0 = 0, gpu0 = 0;
    uint64_t memory = 0;
    if (atomic_load(&spd_phase) == SPD_IDLE && start && now >= spd_due) {
        memory = spd_device.currentAllocatedSize;
        [spd_device sampleTimestamps:&cpu0 gpuTimestamp:&gpu0];
    }
    os_unfair_lock_lock(&spd_lock);
    int phase = atomic_load(&spd_phase);
    if (!start) { start = now; spd_due = now + (uint64_t)(spd_every * 1e9); }
    if (phase == SPD_IDLE && !finishing && cpu0 && now >= spd_due) {
        spd_d.bufs = [NSMutableArray array];
        spd_d.gpu = dispatch_group_create();
        spd_d.samples = spd_spare;
        spd_d.frame0 = frame;
        spd_d.began = (now - start) / 1e9;
        spd_d.memory = memory;
        spd_d.number++;
        spd_d.cpu0 = cpu0; spd_d.gpu0 = gpu0;
        atomic_store(&spd_next_sample, 0);
        atomic_store(&spd_encs, 0);
        atomic_fetch_add(&spd_gen, 1);
        atomic_store(&spd_phase, SPD_TIMING);
    } else if (phase == SPD_TIMING && frame >= spd_d.frame0 + SPD_TIMED) {
        atomic_store(&spd_phase, SPD_WATCHING);
    } else if (phase == SPD_WATCHING && frame >= spd_d.frame0 + SPD_TIMED + SPD_WATCH) {
        atomic_store(&spd_phase, SPD_IDLE);
        finishing = YES;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool { spd_finish(); }
            os_unfair_lock_lock(&spd_lock);
            finishing = NO;
            os_unfair_lock_unlock(&spd_lock);
        });
    }
    os_unfair_lock_unlock(&spd_lock);
    return d;
}

// ---- what the client asks the device, once a question, with the answer

enum { SPD_ASKS = 64 };
static struct { SEL sel; IMP orig; BOOL told; } spd_asks[SPD_ASKS];
static int spd_nasks;

static int spd_ask(SEL sel) {
    for (int i = 0; i < spd_nasks; i++) if (spd_asks[i].sel == sel) return i;
    abort();  // only a selector in the table has these hooks
}
// Whether this question with this argument is new, with no lock and no string: the driver itself asks some of them
// many times a frame. A full table says new, and spd_told's own set then decides.
static BOOL spd_new(int i, uint64_t n) {
    static _Atomic uint64_t seen[1024];
    uint64_t key = ((uint64_t)(i + 1) << 48) ^ n;
    for (uint64_t k = 0, at = key * 0x9e3779b97f4a7c15 >> 54; k < 16; k++, at = (at + 1) & 1023) {
        uint64_t was = atomic_load_explicit(&seen[at], memory_order_relaxed);
        if (!was && atomic_compare_exchange_strong(&seen[at], &was, key)) return YES;
        if (was == key) return NO;
    }
    return YES;
}
// The client is mapped without dyld, so an address dyld doesn't know is the client's.
static void spd_told(int i, NSString *arg, NSString *answer, void *caller) {
    static NSMutableSet<NSString *> *told;
    NSString *key = [NSString stringWithFormat:@"%s%@", sel_getName(spd_asks[i].sel), arg];
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;  // its own: a question can come from inside anything of ours
    os_unfair_lock_lock(&lock);
    if (!told) told = [NSMutableSet set];
    BOOL again = [told containsObject:key];
    if (!again) [told addObject:key];
    os_unfair_lock_unlock(&lock);
    if (again) return;
    Dl_info in;
    const char *who = dladdr(caller, &in) && in.dli_fname ? strrchr(in.dli_fname, '/') : NULL;
    spd_say([NSString stringWithFormat:@"asked %@=%@ by=%s", key, answer, who ? who + 1 : "client"]);
}
static BOOL spd_ask_b(id self, SEL _cmd) {
    int i = spd_ask(_cmd);
    BOOL r = ((BOOL (*)(id, SEL))spd_asks[i].orig)(self, _cmd);
    if (!spd_asks[i].told) { spd_asks[i].told = YES; spd_told(i, @"", @(r).stringValue, __builtin_return_address(0)); }
    return r;
}
static uint64_t spd_ask_n(id self, SEL _cmd) {
    int i = spd_ask(_cmd);
    uint64_t r = ((uint64_t (*)(id, SEL))spd_asks[i].orig)(self, _cmd);
    if (!spd_asks[i].told) { spd_asks[i].told = YES; spd_told(i, @"", @(r).stringValue, __builtin_return_address(0)); }
    return r;
}
static MTLSize spd_ask_s(id self, SEL _cmd) {
    int i = spd_ask(_cmd);
    MTLSize r = ((MTLSize (*)(id, SEL))spd_asks[i].orig)(self, _cmd);
    if (!spd_asks[i].told) { spd_asks[i].told = YES; spd_told(i, @"", [NSString stringWithFormat:@"%lux%lux%lu", (unsigned long)r.width, (unsigned long)r.height, (unsigned long)r.depth], __builtin_return_address(0)); }
    return r;
}
static BOOL spd_ask_bn(id self, SEL _cmd, NSInteger n) {
    int i = spd_ask(_cmd);
    BOOL r = ((BOOL (*)(id, SEL, NSInteger))spd_asks[i].orig)(self, _cmd, n);
    if (spd_new(i, (uint64_t)n)) spd_told(i, @(n).stringValue, @(r).stringValue, __builtin_return_address(0));
    return r;
}
static NSUInteger spd_ask_nn(id self, SEL _cmd, NSUInteger n) {
    int i = spd_ask(_cmd);
    NSUInteger r = ((NSUInteger (*)(id, SEL, NSUInteger))spd_asks[i].orig)(self, _cmd, n);
    if (spd_new(i, (uint64_t)n)) spd_told(i, @(n).stringValue, @(r).stringValue, __builtin_return_address(0));
    return r;
}

// The answers themselves, asked or not, to set beside a Mac's.
static void spd_answers(id<MTLDevice> dev) {
    NSMutableString *f = [NSMutableString string], *s = [NSMutableString string], *k = [NSMutableString string];
    int families[] = {1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009, 1010, 1011, 1012, 2001, 2002, 3001, 3002, 3003, 4001, 4002, 5001, 5002};
    for (size_t i = 0; i < sizeof families / sizeof *families; i++) [f appendFormat:@" %d=%d", families[i], [dev supportsFamily:(MTLGPUFamily)families[i]]];
    spd_say([NSString stringWithFormat:@"answers %@ supportsFamily:%@", [dev.name stringByReplacingOccurrencesOfString:@" " withString:@"_"], f]);
    BOOL (*sets)(id, SEL, NSUInteger) = (void *)objc_msgSend;
    SEL set = sel_registerName("supportsFeatureSet:");
    if ([dev respondsToSelector:set]) {
        for (int i = 0; i <= 16; i++) [s appendFormat:@" %d=%d", i, sets(dev, set, i)];
        for (int i = 10000; i <= 10005; i++) [s appendFormat:@" %d=%d", i, sets(dev, set, i)];
        spd_say([NSString stringWithFormat:@"answers supportsFeatureSet:%@", s]);
    }
    for (int i = 0; i < 5; i++) [k appendFormat:@" %d=%d", i, [dev supportsCounterSampling:i]];
    spd_say([NSString stringWithFormat:@"answers supportsCounterSampling:%@", k]);
}

static void spd_hook(Class c, const char *sel, IMP fn, IMP *orig) {
    Method m = class_getInstanceMethod(c, sel_registerName(sel));
    if (!m) return;  // not on this OS, or not on this GPU
    IMP cur = method_getImplementation(m);
    if (cur == fn) return;
    // Two classes with implementations of their own can't share an original: the second is left alone and counted.
    if (*orig) { spd_unhooked++; spd_say([NSString stringWithFormat:@"%s has its own %s, not seen", class_getName(c), sel]); return; }
    *orig = cur;
    SPD_HOOKED(m, orig);
    method_setImplementation(m, fn);
}
#define SPD_HOOK(cls, sel, fn) spd_hook(cls, sel, (IMP)fn, (IMP *)&fn##_o)

static void spd_hook_asks(id<MTLDevice> dev) {
    static const struct { const char *sel; char kind; } list[] = {
        {"supportsFamily:", 'B'}, {"supportsFeatureSet:", 'B'}, {"supportsTextureSampleCount:", 'B'}, {"supportsCounterSampling:", 'B'}, {"supportsVertexAmplificationCount:", 'B'},
        {"supportsRasterizationRateMapWithLayerCount:", 'B'}, {"minimumLinearTextureAlignmentForPixelFormat:", 'N'}, {"minimumTextureBufferAlignmentForPixelFormat:", 'N'},
        {"argumentBuffersSupport", 'n'}, {"readWriteTextureSupport", 'n'}, {"maxBufferLength", 'n'}, {"recommendedMaxWorkingSetSize", 'n'}, {"maxThreadgroupMemoryLength", 'n'},
        {"maxArgumentBufferSamplerCount", 'n'}, {"sparseTileSizeInBytes", 'n'}, {"registryID", 'n'}, {"maxThreadsPerThreadgroup", 's'}, {"hasUnifiedMemory", 'b'}, {"supportsRaytracing", 'b'},
        {"supportsRaytracingFromRender", 'b'}, {"supportsDynamicLibraries", 'b'}, {"supportsRenderDynamicLibraries", 'b'}, {"supportsFunctionPointers", 'b'}, {"supportsFunctionPointersFromRender", 'b'},
        {"supports32BitFloatFiltering", 'b'}, {"supports32BitMSAA", 'b'}, {"supportsQueryTextureLOD", 'b'}, {"supportsBCTextureCompression", 'b'}, {"supportsPullModelInterpolation", 'b'},
        {"supportsShaderBarycentricCoordinates", 'b'}, {"supportsPrimitiveMotionBlur", 'b'}, {"supportsNativeHardwareFP16", 'b'}, {"areBarycentricCoordsSupported", 'b'},
        {"areProgrammableSamplePositionsSupported", 'b'}, {"areRasterOrderGroupsSupported", 'b'}, {"isDepth24Stencil8PixelFormatSupported", 'b'}, {"isLowPower", 'b'}, {"isHeadless", 'b'}, {"isRemovable", 'b'},
    };
    for (size_t i = 0; i < sizeof list / sizeof *list && spd_nasks < SPD_ASKS; i++) {
        SEL sel = sel_registerName(list[i].sel);
        Method m = class_getInstanceMethod(object_getClass(dev), sel);
        if (!m) { spd_say([NSString stringWithFormat:@"answers %s: no such method", list[i].sel]); continue; }
        spd_asks[spd_nasks].sel = sel;
        spd_asks[spd_nasks++].orig = method_getImplementation(m);
        IMP fn = list[i].kind == 'B' ? (IMP)spd_ask_bn : list[i].kind == 'N' ? (IMP)spd_ask_nn : list[i].kind == 'n' ? (IMP)spd_ask_n : list[i].kind == 's' ? (IMP)spd_ask_s : (IMP)spd_ask_b;
        SPD_HOOKED(m, &spd_asks[spd_nasks - 1].orig);
        method_setImplementation(m, fn);
    }
}

// ---- the client's pipelines, as it makes them: a pipeline doesn't know its functions' names afterwards

static NSString *spd_clean(NSString *s) {  // one word of a line
    if (!s.length) return @"-";
    NSMutableString *o = [NSMutableString string];
    for (NSUInteger i = 0; i < MIN(s.length, 96u); i++) {
        unichar c = [s characterAtIndex:i];
        [o appendFormat:@"%c", c > ' ' && c < 127 && c != ',' ? (char)c : '_'];
    }
    return o;
}
static void spd_name(id p, NSString *label, id<MTLFunction> f, id<MTLFunction> g, MTLComputePipelineReflection *of) {
    if (!p) return;
    SPDPso *n = [SPDPso new];
    n->name = [NSString stringWithFormat:@"%@/%@%@", spd_clean(label), spd_clean(f.name), g ? [@"/" stringByAppendingString:spd_clean(g.name)] : @""];
    for (id<MTLBinding> b in of.bindings) {
        int k = b.type == MTLBindingTypeTexture ? 0 : b.type == MTLBindingTypeBuffer ? 1 : -1;
        if (k < 0 || !b.used) continue;
        NSUInteger many = k ? 1 : MAX(((id<MTLTextureBinding>)b).arrayLength, 1u);
        for (NSUInteger i = b.index; i < b.index + many && i < SPD_SLOTS; i++) {
            if (b.access != MTLBindingAccessWriteOnly) n->reads[k] |= 1u << i;
            if (b.access != MTLBindingAccessReadOnly) n->writes[k] |= 1u << i;
        }
    }
    n->known = of != nil;
    objc_setAssociatedObject(p, &spd_pso_key, n, OBJC_ASSOCIATION_RETAIN);
}
typedef MTLRenderPipelineDescriptor RD;
typedef MTLComputePipelineDescriptor KD;
typedef void (^SPDDone)(id, NSError *);
typedef void (^SPDDoneR)(id, id, NSError *);
#define SPD_NEW(name, args, body) static id (*name##_o) args NS_RETURNS_RETAINED; NS_RETURNS_RETAINED static id name args body
SPD_NEW(spd_nr, (id self, SEL _cmd, RD *d, NSError **err), { id p = spd_nr_o(self, _cmd, d, err); spd_name(p, d.label, d.vertexFunction, d.fragmentFunction, nil); return p; })
SPD_NEW(spd_nr_r, (id self, SEL _cmd, RD *d, U opt, void *ref, NSError **err), { id p = spd_nr_r_o(self, _cmd, d, opt, ref, err); spd_name(p, d.label, d.vertexFunction, d.fragmentFunction, nil); return p; })
static void (*spd_nr_a_o)(id, SEL, RD *, SPDDone);
static void spd_nr_a(id self, SEL _cmd, RD *d, SPDDone done) {
    NSString *l = d.label; id<MTLFunction> v = d.vertexFunction, f = d.fragmentFunction;  // the descriptor may change before it's done
    spd_nr_a_o(self, _cmd, d, ^(id p, NSError *e) { spd_name(p, l, v, f, nil); done(p, e); });
}
static void (*spd_nr_ra_o)(id, SEL, RD *, U, SPDDoneR);
static void spd_nr_ra(id self, SEL _cmd, RD *d, U opt, SPDDoneR done) {
    NSString *l = d.label; id<MTLFunction> v = d.vertexFunction, f = d.fragmentFunction;
    spd_nr_ra_o(self, _cmd, d, opt, ^(id p, id r, NSError *e) { spd_name(p, l, v, f, nil); done(p, r, e); });
}
// A compute pipeline's reflection is asked for with it, and says what it writes; the pipeline is the same one.
enum { SPD_REFLECT = MTLPipelineOptionBindingInfo };
SPD_NEW(spd_nc_r, (id self, SEL _cmd, id<MTLFunction> f, U opt, MTLComputePipelineReflection *__autoreleasing *ref, NSError **err), {
    MTLComputePipelineReflection *__autoreleasing mine = nil;
    id p = spd_nc_r_o(self, _cmd, f, opt | SPD_REFLECT, &mine, err);
    if (ref) *ref = mine;
    spd_name(p, nil, f, nil, mine);
    return p;
})
SPD_NEW(spd_nc, (id self, SEL _cmd, id<MTLFunction> f, NSError **err), {
    if (!spd_nc_r_o) { id p = spd_nc_o(self, _cmd, f, err); spd_name(p, nil, f, nil, nil); return p; }
    return spd_nc_r(self, @selector(newComputePipelineStateWithFunction:options:reflection:error:), f, 0, NULL, err);
})
SPD_NEW(spd_nc_d, (id self, SEL _cmd, KD *d, U opt, MTLComputePipelineReflection *__autoreleasing *ref, NSError **err), {
    MTLComputePipelineReflection *__autoreleasing mine = nil;
    id p = spd_nc_d_o(self, _cmd, d, opt | SPD_REFLECT, &mine, err);
    if (ref) *ref = mine;
    spd_name(p, d.label, d.computeFunction, nil, mine);
    return p;
})
static void (*spd_nc_ra_o)(id, SEL, id<MTLFunction>, U, SPDDoneR);
static void spd_nc_ra(id self, SEL _cmd, id<MTLFunction> f, U opt, SPDDoneR done) {
    spd_nc_ra_o(self, _cmd, f, opt | SPD_REFLECT, ^(id p, id r, NSError *e) { spd_name(p, nil, f, nil, r); done(p, r, e); });
}
static void (*spd_nc_a_o)(id, SEL, id<MTLFunction>, SPDDone);
static void spd_nc_a(id self, SEL _cmd, id<MTLFunction> f, SPDDone done) {
    if (spd_nc_ra_o) spd_nc_ra_o(self, @selector(newComputePipelineStateWithFunction:options:completionHandler:), f, SPD_REFLECT, ^(id p, id r, NSError *e) { spd_name(p, nil, f, nil, r); done(p, e); });
    else spd_nc_a_o(self, _cmd, f, ^(id p, NSError *e) { spd_name(p, nil, f, nil, nil); done(p, e); });
}
static void (*spd_nc_da_o)(id, SEL, KD *, U, SPDDoneR);
static void spd_nc_da(id self, SEL _cmd, KD *d, U opt, SPDDoneR done) {
    NSString *l = d.label; id<MTLFunction> f = d.computeFunction;
    spd_nc_da_o(self, _cmd, d, opt | SPD_REFLECT, ^(id p, id r, NSError *e) { spd_name(p, l, f, nil, r); done(p, r, e); });
}

// Before the client has the device: its first question is seen too.
static void spd_install(id<MTLDevice> dev) {
    const char *v = getenv("SP_GPU_DUMP");
    if (!v || atof(v) <= 0) return;
    spd_every = atof(v) == 1 ? 60 : atof(v);
    spd_times = strstr(v, "notimes") == NULL;
    spd_device = dev;
    spd_pipelines = [NSMutableDictionary dictionary];
    @autoreleasepool {
        spd_answers(dev);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModePrivate;
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.size = 1 << 20; hd.storageMode = MTLStorageModePrivate;
        id<MTLTexture> plain = [dev newTextureWithDescriptor:td], heaped = [[dev newHeapWithDescriptor:hd] newTextureWithDescriptor:td];
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = plain;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        Class dc = object_getClass(dev), qc = object_getClass(queue), cc = object_getClass(cb), rc[2] = {object_getClass(re)};
        [re endEncoding];
        id<MTLParallelRenderCommandEncoder> pe = [cb parallelRenderCommandEncoderWithDescriptor:rp];
        Class pc = object_getClass(pe);
        re = [pe renderCommandEncoder];
        rc[1] = object_getClass(re);
        [re endEncoding]; [pe endEncoding];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        Class bc = object_getClass(be);
        [be endEncoding];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        Class kc = object_getClass(ce);
        [ce endEncoding];
        MTLArgumentDescriptor *ad = [MTLArgumentDescriptor argumentDescriptor];
        ad.dataType = MTLDataTypeTexture; ad.textureType = MTLTextureType2D;
        Class ac = object_getClass([dev newArgumentEncoderWithArguments:@[ ad ]]);
        [cb commit];

        for (id t in @[ plain, heaped ?: plain ]) SPD_HOOK(object_getClass(t), "gpuResourceID", spd_handle);
        SPD_HOOK(ac, "setTexture:atIndex:", spd_arg);
        SPD_HOOK(ac, "setTextures:withRange:", spd_args);
#define SPD_HOOK_RESIDENT(c, p) do { \
            SPD_HOOK(c, "useResource:usage:", p##_r);           SPD_HOOK(c, "useResource:usage:stages:", p##_r_s); \
            SPD_HOOK(c, "useResources:count:usage:", p##_rs);   SPD_HOOK(c, "useResources:count:usage:stages:", p##_rs_s); \
            SPD_HOOK(c, "useHeap:", p##_h);                     SPD_HOOK(c, "useHeap:stages:", p##_h_s); \
            SPD_HOOK(c, "useHeaps:count:", p##_hs);             SPD_HOOK(c, "useHeaps:count:stages:", p##_hs_s); \
        } while (0)
        SPD_HOOK_RESIDENT(rc[0], spd_ur);
        SPD_HOOK_RESIDENT(rc[1], spd_ur);
        SPD_HOOK_RESIDENT(kc, spd_uc);
        for (int i = 0; i < 2; i++) {
            Class c = rc[i];
            SPD_HOOK(c, "setVertexTexture:atIndex:", spd_vs);     SPD_HOOK(c, "setVertexTextures:withRange:", spd_vs_all);
            SPD_HOOK(c, "setFragmentTexture:atIndex:", spd_fs);   SPD_HOOK(c, "setFragmentTextures:withRange:", spd_fs_all);
            SPD_HOOK(c, "setTileTexture:atIndex:", spd_ts);       SPD_HOOK(c, "setTileTextures:withRange:", spd_ts_all);
            SPD_HOOK(c, "setObjectTexture:atIndex:", spd_os);     SPD_HOOK(c, "setObjectTextures:withRange:", spd_os_all);
            SPD_HOOK(c, "setMeshTexture:atIndex:", spd_ms);       SPD_HOOK(c, "setMeshTextures:withRange:", spd_ms_all);
            SPD_HOOK(c, "setVertexBuffer:offset:atIndex:", spd_vb);     SPD_HOOK(c, "setVertexBuffers:offsets:withRange:", spd_vb_all);
            SPD_HOOK(c, "setFragmentBuffer:offset:atIndex:", spd_fb);   SPD_HOOK(c, "setFragmentBuffers:offsets:withRange:", spd_fb_all);
            SPD_HOOK(c, "setTileBuffer:offset:atIndex:", spd_tib);      SPD_HOOK(c, "setTileBuffers:offsets:withRange:", spd_tib_all);
            SPD_HOOK(c, "waitForFence:beforeStages:", spd_rfw);         SPD_HOOK(c, "updateFence:afterStages:", spd_rfu);
            SPD_HOOK(c, "setColorStoreAction:atIndex:", spd_rst_c);
            SPD_HOOK(c, "setDepthStoreAction:", spd_rst_d);
            SPD_HOOK(c, "setStencilStoreAction:", spd_rst_s);
            SPD_HOOK(c, "setRenderPipelineState:", spd_rpso);
            SPD_HOOK(c, "setViewport:", spd_viewport);
            SPD_HOOK(c, "setScissorRect:", spd_scissor);
            SPD_HOOK(c, "setVisibilityResultMode:offset:", spd_visible);
#define SPD_X "drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferOffset:"
            SPD_HOOK(c, "drawPrimitives:vertexStart:vertexCount:", spd_d1);
            SPD_HOOK(c, "drawPrimitives:vertexStart:vertexCount:instanceCount:", spd_d2);
            SPD_HOOK(c, "drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:", spd_d3);
            SPD_HOOK(c, SPD_X, spd_d4);
            SPD_HOOK(c, SPD_X "instanceCount:", spd_d5);
            SPD_HOOK(c, SPD_X "instanceCount:baseVertex:baseInstance:", spd_d6);
            SPD_HOOK(c, "drawPrimitives:indirectBuffer:indirectBufferOffset:", spd_d7);
            SPD_HOOK(c, "drawIndexedPrimitives:indexType:indexBuffer:indexBufferOffset:indirectBuffer:indirectBufferOffset:", spd_d8);
            SPD_HOOK(c, "executeCommandsInBuffer:withRange:", spd_icb);
            SPD_HOOK(c, "executeCommandsInBuffer:indirectBuffer:indirectBufferOffset:", spd_icb_i);
            SPD_HOOK(c, "dispatchThreadsPerTile:", spd_tiles);
        }
        SPD_HOOK(pc, "setColorStoreAction:atIndex:", spd_pst_c);
        SPD_HOOK(pc, "setDepthStoreAction:", spd_pst_d);
        SPD_HOOK(pc, "setStencilStoreAction:", spd_pst_s);
        SPD_HOOK(pc, "renderCommandEncoder", spd_child);
        SPD_HOOK(kc, "setTexture:atIndex:", spd_cs);
        SPD_HOOK(kc, "setTextures:withRange:", spd_cs_all);
        SPD_HOOK(kc, "setBuffer:offset:atIndex:", spd_cb1);
        SPD_HOOK(kc, "setBuffers:offsets:withRange:", spd_cb_all);
        SPD_HOOK(kc, "setBufferOffset:atIndex:", spd_cb_off);
        SPD_HOOK(kc, "setBytes:length:atIndex:", spd_cbytes);
        SPD_HOOK(kc, "waitForFence:", spd_cfw);
        SPD_HOOK(kc, "updateFence:", spd_cfu);
        SPD_HOOK(bc, "waitForFence:", spd_bfw);
        SPD_HOOK(bc, "updateFence:", spd_bfu);
        SPD_HOOK(kc, "setComputePipelineState:", spd_cpso);
        SPD_HOOK(kc, "dispatchThreadgroups:threadsPerThreadgroup:", spd_c1);
        SPD_HOOK(kc, "dispatchThreads:threadsPerThreadgroup:", spd_c2);
        SPD_HOOK(kc, "dispatchThreadgroupsWithIndirectBuffer:indirectBufferOffset:threadsPerThreadgroup:", spd_c3);
        SPD_HOOK(kc, "executeCommandsInBuffer:withRange:", spd_cicb);
        SPD_HOOK(kc, "executeCommandsInBuffer:indirectBuffer:indirectBufferOffset:", spd_cicb_i);
        SPD_HOOK(kc, "memoryBarrierWithScope:", spd_barrier);
        SPD_HOOK(kc, "memoryBarrierWithResources:count:", spd_barrier_r);
#define SPD_CP "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:"
#define SPD_CB "copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:"
        SPD_HOOK(bc, SPD_CP "toTexture:destinationSlice:destinationLevel:destinationOrigin:", spd_tt);
        SPD_HOOK(bc, "copyFromTexture:sourceSlice:sourceLevel:toTexture:destinationSlice:destinationLevel:sliceCount:levelCount:", spd_tt_n);
        SPD_HOOK(bc, "copyFromTexture:toTexture:", spd_tt_all);
        SPD_HOOK(bc, SPD_CP "toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:", spd_tb);
        SPD_HOOK(bc, SPD_CP "toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:options:", spd_tb_opt);
        SPD_HOOK(bc, SPD_CB, spd_bt);
        SPD_HOOK(bc, SPD_CB "options:", spd_bt_opt);
        SPD_HOOK(bc, "copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:", spd_bb);
        SPD_HOOK(bc, "fillBuffer:range:value:", spd_fill);
        SPD_HOOK(bc, "generateMipmapsForTexture:", spd_mips);
        SPD_HOOK(bc, "optimizeContentsForGPUAccess:", spd_opt);
        SPD_HOOK(cc, "computeCommandEncoderWithDescriptor:", spd_compute_d);
        SPD_HOOK(cc, "blitCommandEncoderWithDescriptor:", spd_blit_d);
        SPD_HOOK(cc, "renderCommandEncoderWithDescriptor:", spd_render);
        SPD_HOOK(cc, "parallelRenderCommandEncoderWithDescriptor:", spd_parallel);
        SPD_HOOK(cc, "computeCommandEncoder", spd_compute);
        SPD_HOOK(cc, "computeCommandEncoderWithDispatchType:", spd_compute_t);
        SPD_HOOK(cc, "blitCommandEncoder", spd_blit);
        SPD_HOOK(cc, "encodeWaitForEvent:value:", spd_wait);
        SPD_HOOK(cc, "encodeSignalEvent:value:", spd_signal);
        SPD_HOOK(cc, "presentDrawable:", spd_present);
        SPD_HOOK(cc, "presentDrawable:atTime:", spd_present_at);
        SPD_HOOK(cc, "presentDrawable:afterMinimumDuration:", spd_present_after);
        SPD_HOOK(cc, "enqueue", spd_enqueue);
        SPD_HOOK(cc, "commit", spd_commit);
        SPD_HOOK(qc, "commandBuffer", spd_cb);
        SPD_HOOK(qc, "commandBufferWithUnretainedReferences", spd_cb_u);
        SPD_HOOK(qc, "commandBufferWithDescriptor:", spd_cb_d);
        SPD_HOOK(dc, "newMTL4CommandQueue", spd_mtl4_make);
        SPD_HOOK(dc, "newRenderPipelineStateWithDescriptor:error:", spd_nr);
        SPD_HOOK(dc, "newRenderPipelineStateWithDescriptor:options:reflection:error:", spd_nr_r);
        SPD_HOOK(dc, "newRenderPipelineStateWithDescriptor:completionHandler:", spd_nr_a);
        SPD_HOOK(dc, "newRenderPipelineStateWithDescriptor:options:completionHandler:", spd_nr_ra);
        SPD_HOOK(dc, "newComputePipelineStateWithFunction:options:reflection:error:", spd_nc_r);
        SPD_HOOK(dc, "newComputePipelineStateWithFunction:error:", spd_nc);
        SPD_HOOK(dc, "newComputePipelineStateWithDescriptor:options:reflection:error:", spd_nc_d);
        SPD_HOOK(dc, "newComputePipelineStateWithFunction:options:completionHandler:", spd_nc_ra);
        SPD_HOOK(dc, "newComputePipelineStateWithFunction:completionHandler:", spd_nc_a);
        SPD_HOOK(dc, "newComputePipelineStateWithDescriptor:options:completionHandler:", spd_nc_da);
        SPD_HOOK(NSClassFromString(@"CAMetalLayer"), "nextDrawable", spd_drawable);
        spd_spare = spd_samples(dev);
        spd_say([NSString stringWithFormat:@"on: every %.0f s, at most %d times, %s", spd_every, SPD_DUMPS, spd_spare ? "with GPU times" : "without GPU times"]);
        spd_hook_asks(dev);
    }
}

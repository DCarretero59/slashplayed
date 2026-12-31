// SP_COLOR_DRAW: on by default on iPhone and iPad. The client draws a pass into a texture S, copies all of S to another, D,
// and then draws on in S, reading D. With this on, the first pass draws straight into D, there's no copy, and the
// second pass starts by drawing D into S, which its tiles hold anyway (research/colordraw has the measurements).
// S and D end up with the same bits either way. #included by libspMetal.m after spdepthdraw.m, whose held objects and
// comparison it uses, and by the companion's ColorDrawTests.
//
//   SP_COLOR_DRAW=0   off
//   SP_COLOR_DRAW=1   on, and says how the copies went every 1,800 frames, not every 108,000
//   SP_COLOR_DRAW=ab  on and off in turn, a second each, with the GPU time of both in the log (scripts/depthdraw.py)
//
// Off, it's one getenv, and nothing is hooked.
//
// Whether the first pass may draw into D is only known once the second one has ended: a copy has to follow, and the
// second pass mustn't read S itself. So all three are written down, not encoded: the client gets stand-ins for the two
// encoders and the blit's (SPCDPass, SPCDCopy), and the command buffer is held as spdepthdraw.m holds one. As the second
// pass ends, they're encoded the cheaper way. Any other call before that, on any of them, known here or not, first has
// everything encoded just as the client asked for it, and then goes to the real object.
//
// Only a pass into a texture that such a copy was made of before is written down (spcd_known), so other passes cost a
// look at their first target.

enum { SPCD_DRAWN, SPCD_FIRST, SPCD_AFTER, SPCD_BLIT, SPCD_BETWEEN, SPCD_NEXT, SPCD_NOT_READY, SPCD_WAYS };
static const char *const spcd_ways[SPCD_WAYS] = {
    "drawn", "a call in the first pass", "a call after the first pass", "a call in the blit", "a call after the blit", "a call in the next pass", "not ready"};
static _Atomic uint32_t spcd_count[SPCD_WAYS];
static _Atomic(const char *) spcd_why[SPCD_WAYS];
static _Atomic int spcd_on, spcd_ready;  // as spdd_on and spdd_ready
static id<MTLDevice> spcd_dev;

#ifndef SPDD_TEST
static void spcd_say(NSString *s) { sp_stub_log([@"colordraw: " stringByAppendingString:s].UTF8String); }
#endif

// ---- the draw

enum { SPCD_FORMAT = MTLPixelFormatRGBA16Float, SPCD_PIPES = 4 };
static id<MTLFunction> spcd_vertex, spcd_fragment;
static struct { uint16_t depth, stencil; id<MTLRenderPipelineState> pipe; } spcd_pipes[SPCD_PIPES];
static int spcd_npipes;
static os_unfair_lock spcd_lock = OS_UNFAIR_LOCK_INIT;

static MTLRenderPipelineDescriptor *spcd_pipe_descriptor(uint16_t depth, uint16_t stencil) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = spcd_vertex;
    d.fragmentFunction = spcd_fragment;
    d.colorAttachments[0].pixelFormat = SPCD_FORMAT;
    d.depthAttachmentPixelFormat = depth;
    d.stencilAttachmentPixelFormat = stencil;
    return d;
}
// The pipeline for a second pass, or nil while it's being made, off the client's thread. Never freed.
static id<MTLRenderPipelineState> spcd_pipe(uint16_t depth, uint16_t stencil) {
    os_unfair_lock_lock(&spcd_lock);
    int i = 0;
    while (i < spcd_npipes && (spcd_pipes[i].depth != depth || spcd_pipes[i].stencil != stencil)) i++;
    BOOL make = i == spcd_npipes && i < SPCD_PIPES;
    if (make) spcd_pipes[i].depth = depth, spcd_pipes[i].stencil = stencil, spcd_npipes++;
    id<MTLRenderPipelineState> p = i < SPCD_PIPES ? spcd_pipes[i].pipe : nil;
    os_unfair_lock_unlock(&spcd_lock);
    if (make) [spcd_dev newRenderPipelineStateWithDescriptor:spcd_pipe_descriptor(depth, stencil) completionHandler:^(id<MTLRenderPipelineState> made, NSError *e) {
        if (!made) spcd_say([NSString stringWithFormat:@"no pipeline: %@", e.localizedDescription]);
        os_unfair_lock_lock(&spcd_lock);
        spcd_pipes[i].pipe = made;
        os_unfair_lock_unlock(&spcd_lock);
    }];
    return p;
}
// In a new encoder: its depth state lets everything through and writes nothing, and it has the whole target as its
// viewport. The client sets a pipeline before it draws; the texture is unset again.
static void spcd_draw(id<MTLRenderCommandEncoder> e, id<MTLRenderPipelineState> pipe, id<MTLTexture> from) {
    [e setRenderPipelineState:pipe];
    [e setFragmentTexture:from atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e setFragmentTexture:nil atIndex:0];
}

// ---- which textures and passes

// NULL for a texture of one image, all its own and Metal's to order; or a view of such a one in its own format, which
// is all of it. Else what's odd about it.
static const char *spcd_odd(id<MTLTexture> t, MTLTextureUsage needs) {
    id<MTLTexture> r = spdd_root(t);
    MTLTextureSwizzleChannels plain = MTLTextureSwizzleChannelsDefault, s = t.swizzle;
    if (t.pixelFormat != SPCD_FORMAT || r.pixelFormat != SPCD_FORMAT) return "format";
    if (t.textureType != MTLTextureType2D || r.textureType != MTLTextureType2D || r.depth != 1) return "type";
    if (r.mipmapLevelCount != 1 || r.arrayLength != 1) return "mips or layers";
    if (r.sampleCount != 1) return "samples";
    if (memcmp(&s, &plain, sizeof s)) return "swizzle";
    if (r.storageMode != MTLStorageModePrivate) return "storage";
    if ((r.usage & needs) != needs) return "usage";
    if (r.heap) return "heap";
    if (r.buffer || r.iosurface || r.isShareable) return "shared memory";
    if (r.compressionType != MTLTextureCompressionTypeLossless) return "lossy";
    return r.hazardTrackingMode == MTLHazardTrackingModeTracked ? NULL : "untracked";
}

// What both passes have in common: S is the one colour target, and it's a plain pass over all of it.
static const char *spcd_pass(MTLRenderPassDescriptor *d) {
    MTLRenderPassColorAttachmentDescriptor *c = d.colorAttachments[0];
    id<MTLTexture> t = c.texture;
    SPDDU w = t.width, h = t.height;
    if (c.storeAction != MTLStoreActionStore || c.resolveTexture) return "not just stored";
    if (c.level || c.slice || c.depthPlane) return "part of a texture";
    for (int i = 1; i < 8; i++) if (d.colorAttachments[i].texture) return "more colour targets";
    if (d.renderTargetArrayLength) return "layers";
    if ((d.renderTargetWidth && d.renderTargetWidth != w) || (d.renderTargetHeight && d.renderTargetHeight != h)) return "size";
    if (d.rasterizationRateMap || d.defaultRasterSampleCount > 1 || [d getSamplePositions:NULL count:0]) return "rate or samples";
    if (d.imageblockSampleLength || d.threadgroupMemoryLength || d.tileWidth || d.tileHeight) return "tiles";
    for (int i = 0; i < 4; i++) if (d.sampleBufferAttachments[i].sampleBuffer) return "counters";
    return NULL;
}
// A pass that could be the first: it needs nothing S had, and has no other target.
static const char *spcd_first(MTLRenderPassDescriptor *d) {
    MTLRenderPassColorAttachmentDescriptor *c = d.colorAttachments[0];
    if (c.loadAction != MTLLoadActionDontCare && c.loadAction != MTLLoadActionClear) return "loaded";
    if (d.depthAttachment.texture || d.stencilAttachment.texture) return "depth";
    const char *why = spcd_pass(d);
    return why ?: spcd_odd(c.texture, MTLTextureUsageRenderTarget);
}
// The second: it loads what the first one left in S. Its depth and stencil stay as they are, but the draw must fit them.
static const char *spcd_second(MTLRenderPassDescriptor *d, id<MTLTexture> s) {
    MTLRenderPassColorAttachmentDescriptor *c = d.colorAttachments[0];
    if (!c.texture || spdd_root(c.texture) != s || c.texture.pixelFormat != SPCD_FORMAT || c.texture.textureType != MTLTextureType2D) return "another target";
    if (c.loadAction != MTLLoadActionLoad) return "not loaded";
    for (int i = 0; i < 2; i++) {
        MTLRenderPassAttachmentDescriptor *z = i ? d.stencilAttachment : d.depthAttachment;
        id<MTLTexture> t = z.texture;
        if (!t) continue;
        if (t.textureType != MTLTextureType2D || t.sampleCount != 1 || z.resolveTexture) return "kind of depth";
        if (MAX(t.width >> z.level, 1u) != s.width || MAX(t.height >> z.level, 1u) != s.height) return "size of depth";
    }
    return spcd_pass(d);
}

// Textures such copies were made of. Only a guess at what comes: a wrong one costs writing the pass down for nothing,
// and after enough of them in a row the texture is forgotten. Never retained or used, only compared.
enum { SPCD_KNOWN = 4, SPCD_MISSES = 20 };
static struct { _Atomic(const void *) s; _Atomic int misses; } spcd_known[SPCD_KNOWN];
static __thread const void *spcd_last;  // S of this thread's last pass, if that could have been a first one
static int spcd_knows(const void *s) {
    for (int i = 0; i < SPCD_KNOWN; i++) if (atomic_load_explicit(&spcd_known[i].s, memory_order_relaxed) == s) return i;
    return -1;
}
static void spcd_learn(const void *s) {
    static _Atomic uint32_t next;
    if (spcd_knows(s) >= 0) return;
    int i = spcd_knows(NULL);
    if (i < 0) i = atomic_fetch_add(&next, 1) % SPCD_KNOWN;
    atomic_store(&spcd_known[i].misses, 0);
    atomic_store(&spcd_known[i].s, s);
}

// ---- what's written down

typedef const id __unsafe_unretained *SPCDIds;
typedef id<MTLRenderCommandEncoder> SPCDR;
typedef id<MTLBlitCommandEncoder> SPCDB;
typedef void (^SPCDPlay)(id e);
enum { SPCD_IN_FIRST, SPCD_FIRST_DONE, SPCD_IN_BLIT, SPCD_BLIT_DONE, SPCD_IN_NEXT };  // in the order of the ways, less one
enum { SPCD_STEPS = 512, SPCD_READS = 32 };

@protocol SPCDOpen - (void)spOpen:(id)real; @end
// from is S, to is D, as the client named them.
@interface SPCDHeld : SPDDHeld {
@public
    __unsafe_unretained id<MTLCommandBuffer> cb;
    __unsafe_unretained id<SPCDOpen> open;
    int stage;
    MTLRenderPassDescriptor *pass[2];
    MTLBlitPassDescriptor *blit;
    NSMutableArray<SPCDPlay> *steps[3];  // the first pass's, the next one's, the blit's
    const void *reads[SPCD_READS];       // the textures the first pass has bound, compared only
    int nreads;
}
@end
@implementation SPCDHeld @end

static id (*spcd_render_o)(id, SEL, MTLRenderPassDescriptor *);
static void spcd_did(int way, const char *why) {
    if (why) atomic_store_explicit(&spcd_why[way], why, memory_order_relaxed);
    atomic_fetch_add_explicit(&spcd_count[way], 1, memory_order_relaxed);
}
static id spcd_play(SPCDHeld *h, int k, MTLRenderPassDescriptor *d, id<MTLRenderPipelineState> draw) {
    id e = spcd_render_o(h->cb, @selector(renderCommandEncoderWithDescriptor:), d);
    if (draw) spcd_draw(e, draw, spdd_root(h->to));
    for (SPCDPlay p in h->steps[k]) p(e);
    return e;
}
// All that's held, as the client asked for it, with the command buffer's own class back already. An encoder it has open
// goes on in a real one.
static void spcd_as_asked(SPCDHeld *h, int way, const char *why) {
    @autoreleasepool {
        id e = spcd_play(h, 0, h->pass[0], nil);
        if (h->stage >= SPCD_FIRST_DONE) [e endEncoding];
        if (h->stage >= SPCD_IN_BLIT) {
            e = h->blit ? [h->cb blitCommandEncoderWithDescriptor:h->blit] : [h->cb blitCommandEncoder];
            for (SPCDPlay p in h->steps[2]) p(e);
        }
        if (h->stage >= SPCD_BLIT_DONE) [e endEncoding];
        if (h->stage == SPCD_IN_NEXT) e = spcd_play(h, 1, h->pass[1], nil);
        [h->open spOpen:e];
    }
    spcd_did(way, why);
    int i = spcd_knows((__bridge const void *)spdd_root(h->from));
    if (i >= 0 && atomic_fetch_add(&spcd_known[i].misses, 1) + 1 >= SPCD_MISSES) atomic_store(&spcd_known[i].s, NULL);
}
static void spcd_other(SPDDHeld *h, SEL cmd) { spcd_as_asked((SPCDHeld *)h, ((SPCDHeld *)h)->stage + 1, sel_getName(cmd)); }

// ---- the stand-ins

// steps[k] is this one's; real is what every call goes to once there is one.
#define SPCD_STAND_IN \
@public SPCDHeld *h; id<MTLCommandBuffer> cb; int k; id real;
#define SPCD_STAND_IN_METHODS \
- (void)spOpen:(id)e { real = e; h = nil; } \
- (void)dealloc { if (h && h->open == self) h->open = nil; } \
- (void)spLeave:(const char *)why { \
    if (real || !h) return;  /* a real one goes on, or this one has ended */ \
    SPCDHeld *was = h; \
    spdd_let_go(cb); \
    spcd_as_asked(was, was->stage + 1, why); \
} \
- (void)spStep:(SPCDPlay)play { \
    if (!real && h->steps[k].count >= SPCD_STEPS) [self spLeave:"too many calls"]; \
    if (real) play(real); else [h->steps[k] addObject:play]; \
} \
- (void)setLabel:(NSString *)s { s = [s copy]; [self spStep:^(SPCDR e) { e.label = s; }]; } \
- (void)insertDebugSignpost:(NSString *)s { s = [s copy]; [self spStep:^(SPCDR e) { [e insertDebugSignpost:s]; }]; } \
- (void)pushDebugGroup:(NSString *)s { s = [s copy]; [self spStep:^(SPCDR e) { [e pushDebugGroup:s]; }]; } \
- (void)popDebugGroup { [self spStep:^(SPCDR e) { [e popDebugGroup]; }]; } \
- (id<MTLDevice>)device { return cb.device; } \
/* A method nobody here knows, or a question about the object: the real one takes it. */ \
- (id)forwardingTargetForSelector:(SEL)s { [self spLeave:sel_getName(s)]; return real; } \
- (BOOL)respondsToSelector:(SEL)s { [self spLeave:sel_getName(_cmd)]; return [real respondsToSelector:s]; } \
- (BOOL)conformsToProtocol:(Protocol *)p { [self spLeave:sel_getName(_cmd)]; return [real conformsToProtocol:p]; } \
- (BOOL)isKindOfClass:(Class)c { [self spLeave:sel_getName(_cmd)]; return [real isKindOfClass:c]; } \
- (Class)class { [self spLeave:sel_getName(_cmd)]; return [real class]; } \
- (NSString *)description { return real ? [real description] : @"a pass or blit held for SP_COLOR_DRAW"; }

// A GPU error in a command buffer with a drawn copy may be the draw's, and would come back every frame: real copies from
// then on. Not when iOS refused the work because the game is in the background: that says nothing about the draw.
static void spcd_give_up(NSString *why);
static void spcd_done(id<MTLCommandBuffer> cb) {
    NSError *e = cb.error;
    if (e && e.code != MTLCommandBufferErrorNotPermitted) spcd_give_up([NSString stringWithFormat:@"GPU error %ld where a copy was drawn", (long)e.code]);
}

@interface SPCDPass : NSProxy <SPCDOpen> { SPCD_STAND_IN } @end
@implementation SPCDPass
SPCD_STAND_IN_METHODS
#define SPCD_DO(call) [self spStep:^(SPCDR e) { call; }]

// A texture this pass may read. The first pass reading D would read what it draws in; S, what it drew in before. The
// next pass reading S got what the first one left there, which won't be in memory.
- (void)spReads:(id<MTLTexture>)t {
    if (!t || real) return;
    t = spdd_root(t);
    if (t == spdd_root(h->from)) { [self spLeave:"reads its target"]; return; }
    if (k) return;
    for (int i = 0; i < h->nreads; i++) if (h->reads[i] == (__bridge const void *)t) return;
    if (h->nreads == SPCD_READS) [self spLeave:"too many textures"];
    else h->reads[h->nreads++] = (__bridge const void *)t;
}
#define SPCD_STAGE(Stage) \
- (void)set##Stage##Bytes:(const void *)p length:(NSUInteger)n atIndex:(NSUInteger)i { \
    if (real) { [real set##Stage##Bytes:p length:n atIndex:i]; return; } \
    NSData *d = [NSData dataWithBytes:p length:n]; \
    SPCD_DO([e set##Stage##Bytes:d.bytes length:n atIndex:i]); \
} \
- (void)set##Stage##Buffer:(id<MTLBuffer>)x offset:(NSUInteger)o atIndex:(NSUInteger)i { SPCD_DO([e set##Stage##Buffer:x offset:o atIndex:i]); } \
- (void)set##Stage##BufferOffset:(NSUInteger)o atIndex:(NSUInteger)i { SPCD_DO([e set##Stage##BufferOffset:o atIndex:i]); } \
- (void)set##Stage##Buffers:(SPCDIds)x offsets:(const NSUInteger *)o withRange:(NSRange)r { \
    for (NSUInteger i = 0; i < r.length; i++) [self set##Stage##Buffer:x[i] offset:o[i] atIndex:r.location + i]; \
} \
- (void)set##Stage##Texture:(id<MTLTexture>)x atIndex:(NSUInteger)i { [self spReads:x]; SPCD_DO([e set##Stage##Texture:x atIndex:i]); } \
- (void)set##Stage##Textures:(SPCDIds)x withRange:(NSRange)r { \
    for (NSUInteger i = 0; i < r.length; i++) [self set##Stage##Texture:x[i] atIndex:r.location + i]; \
} \
- (void)set##Stage##SamplerState:(id<MTLSamplerState>)x atIndex:(NSUInteger)i { SPCD_DO([e set##Stage##SamplerState:x atIndex:i]); } \
- (void)set##Stage##SamplerStates:(SPCDIds)x withRange:(NSRange)r { \
    for (NSUInteger i = 0; i < r.length; i++) [self set##Stage##SamplerState:x[i] atIndex:r.location + i]; \
}
SPCD_STAGE(Vertex)
SPCD_STAGE(Fragment)
- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)p { SPCD_DO([e setRenderPipelineState:p]); }
- (void)setDepthStencilState:(id<MTLDepthStencilState>)s { SPCD_DO([e setDepthStencilState:s]); }
- (void)setStencilReferenceValue:(uint32_t)v { SPCD_DO([e setStencilReferenceValue:v]); }
- (void)setStencilFrontReferenceValue:(uint32_t)f backReferenceValue:(uint32_t)b { SPCD_DO([e setStencilFrontReferenceValue:f backReferenceValue:b]); }
- (void)setViewport:(MTLViewport)v { SPCD_DO([e setViewport:v]); }
- (void)setScissorRect:(MTLScissorRect)r { SPCD_DO([e setScissorRect:r]); }
- (void)setCullMode:(MTLCullMode)m { SPCD_DO([e setCullMode:m]); }
- (void)setFrontFacingWinding:(MTLWinding)w { SPCD_DO([e setFrontFacingWinding:w]); }
- (void)setTriangleFillMode:(MTLTriangleFillMode)m { SPCD_DO([e setTriangleFillMode:m]); }
- (void)setDepthClipMode:(MTLDepthClipMode)m { SPCD_DO([e setDepthClipMode:m]); }
- (void)setDepthBias:(float)b slopeScale:(float)s clamp:(float)c { SPCD_DO([e setDepthBias:b slopeScale:s clamp:c]); }
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a { SPCD_DO([e setBlendColorRed:r green:g blue:b alpha:a]); }
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)m offset:(NSUInteger)o { SPCD_DO([e setVisibilityResultMode:m offset:o]); }
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n { SPCD_DO([e drawPrimitives:t vertexStart:s vertexCount:n]); }
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)c {
    SPCD_DO([e drawPrimitives:t vertexStart:s vertexCount:n instanceCount:c]);
}
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)n instanceCount:(NSUInteger)c baseInstance:(NSUInteger)b {
    SPCD_DO([e drawPrimitives:t vertexStart:s vertexCount:n instanceCount:c baseInstance:b]);
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)y indexBuffer:(id<MTLBuffer>)x indexBufferOffset:(NSUInteger)o {
    SPCD_DO([e drawIndexedPrimitives:t indexCount:n indexType:y indexBuffer:x indexBufferOffset:o]);
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)y indexBuffer:(id<MTLBuffer>)x indexBufferOffset:(NSUInteger)o instanceCount:(NSUInteger)c {
    SPCD_DO([e drawIndexedPrimitives:t indexCount:n indexType:y indexBuffer:x indexBufferOffset:o instanceCount:c]);
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)t indexCount:(NSUInteger)n indexType:(MTLIndexType)y indexBuffer:(id<MTLBuffer>)x indexBufferOffset:(NSUInteger)o instanceCount:(NSUInteger)c baseVertex:(NSInteger)v baseInstance:(NSUInteger)b {
    SPCD_DO([e drawIndexedPrimitives:t indexCount:n indexType:y indexBuffer:x indexBufferOffset:o instanceCount:c baseVertex:v baseInstance:b]);
}
- (void)endEncoding {
    if (real) { [real endEncoding]; return; }
    SPCDHeld *was = h;
    was->open = nil;
    if (!k) { was->stage = SPCD_FIRST_DONE; h = nil; cb = nil; return; }
    MTLRenderPassDescriptor *d = was->pass[1];
    id<MTLRenderPipelineState> pipe = atomic_load(&spcd_ready) == 1 ? spcd_pipe(d.depthAttachment.texture.pixelFormat, d.stencilAttachment.texture.pixelFormat) : nil;
    if (!pipe) {
        was->open = self;
        spdd_let_go(cb);
        spcd_as_asked(was, SPCD_NOT_READY, "pipeline");
        [real endEncoding];
        return;
    }
    spdd_let_go(cb);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { spcd_done(done); }];
    @autoreleasepool {
        was->pass[0].colorAttachments[0].texture = was->to;
        [spcd_play(was, 0, was->pass[0], nil) endEncoding];
        d.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        [spcd_play(was, 1, d, pipe) endEncoding];
    }
    h = nil, cb = nil;
    spcd_did(SPCD_DRAWN, NULL);
    int i = spcd_knows((__bridge const void *)spdd_root(was->from));
    if (i >= 0) atomic_store_explicit(&spcd_known[i].misses, 0, memory_order_relaxed);
}
@end

static BOOL spcd_whole(id<MTLTexture> a, SPDDU as, SPDDU al, MTLOrigin ao, MTLSize n, id<MTLTexture> b, SPDDU bs, SPDDU bl, MTLOrigin bo) {
    return !as && !al && !bs && !bl && !ao.x && !ao.y && !ao.z && !bo.x && !bo.y && !bo.z && n.width == a.width && n.height == a.height && n.depth == 1 &&
           a.width == b.width && a.height == b.height;
}
@interface SPCDCopy : NSProxy <SPCDOpen> { SPCD_STAND_IN } @end
@implementation SPCDCopy
SPCD_STAND_IN_METHODS
// The one copy that's waited for: all of S, to a texture the first pass could have drawn in instead.
- (void)spCopy:(id<MTLTexture>)a to:(id<MTLTexture>)b whole:(BOOL)whole :(SPCDPlay)play {
    if (!real) {
        const char *why = h->to ? "a second copy" : !whole || spdd_root(a) != spdd_root(h->from) || spdd_root(b) == spdd_root(a) ? "another copy" : NULL;
        if (!why && !(why = spcd_odd(a, 0))) why = spcd_odd(b, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        for (int i = 0; i < h->nreads && !why; i++) if (h->reads[i] == (__bridge const void *)spdd_root(b)) why = "the first pass reads the copy";
        // One a shader may write could be written by the next pass: then the draw wouldn't have the copy's bits.
        if (!why && spdd_root(b).usage & MTLTextureUsageShaderWrite) why = "a copy shaders may write";
        if (why) [self spLeave:why];
        else h->to = b;
    }
    [self spStep:play];
}
- (void)copyFromTexture:(id<MTLTexture>)a toTexture:(id<MTLTexture>)b {
    [self spCopy:a to:b whole:a.width == b.width && a.height == b.height && a.mipmapLevelCount == b.mipmapLevelCount && a.arrayLength == b.arrayLength :^(SPCDB e) {
        [e copyFromTexture:a toTexture:b];
    }];
}
- (void)copyFromTexture:(id<MTLTexture>)a sourceSlice:(NSUInteger)as sourceLevel:(NSUInteger)al sourceOrigin:(MTLOrigin)ao sourceSize:(MTLSize)n
              toTexture:(id<MTLTexture>)b destinationSlice:(NSUInteger)bs destinationLevel:(NSUInteger)bl destinationOrigin:(MTLOrigin)bo {
    [self spCopy:a to:b whole:spcd_whole(a, as, al, ao, n, b, bs, bl, bo) :^(SPCDB e) {
        [e copyFromTexture:a sourceSlice:as sourceLevel:al sourceOrigin:ao sourceSize:n toTexture:b destinationSlice:bs destinationLevel:bl destinationOrigin:bo];
    }];
}
- (void)copyFromTexture:(id<MTLTexture>)a sourceSlice:(NSUInteger)as sourceLevel:(NSUInteger)al toTexture:(id<MTLTexture>)b destinationSlice:(NSUInteger)bs
       destinationLevel:(NSUInteger)bl sliceCount:(NSUInteger)sc levelCount:(NSUInteger)lc {
    [self spCopy:a to:b whole:!as && !al && !bs && !bl && sc == 1 && lc == 1 && a.width == b.width && a.height == b.height :^(SPCDB e) {
        [e copyFromTexture:a sourceSlice:as sourceLevel:al toTexture:b destinationSlice:bs destinationLevel:bl sliceCount:sc levelCount:lc];
    }];
}
- (void)endEncoding {
    if (!real && !h->to) [self spLeave:"no copy"];
    if (real) { [real endEncoding]; return; }
    h->open = nil;
    h->stage = SPCD_BLIT_DONE;
    h = nil, cb = nil;
}
@end

// ---- the command buffer's calls

static id spcd_stand_in(Class c, SPCDHeld *h, int k, int stage) {
    SPCDPass *p = [c alloc];  // SPCDCopy has the same instance variables
    p->h = h;
    p->cb = h->cb;
    p->k = k;
    h->steps[k] = [NSMutableArray array];
    h->open = p;
    h->stage = stage;
    return p;
}
static id spcd_h_render(id self, SEL _cmd, MTLRenderPassDescriptor *d) {
    SPCDHeld *h = objc_getAssociatedObject(self, &spdd_held_key);
    const char *why = h->stage != SPCD_BLIT_DONE ? sel_getName(_cmd) : spcd_second(d, spdd_root(h->from));
    if (!why) {
        h->pass[1] = [d copy];  // the client may change its own before the pass ends
        return spcd_stand_in(SPCDPass.class, h, 1, SPCD_IN_NEXT);
    }
    spdd_let_go(self);
    spcd_as_asked(h, h->stage + 1, why);
    return [(id<MTLCommandBuffer>)self renderCommandEncoderWithDescriptor:d];
}
static id spcd_h_blit_d(id self, SEL _cmd, MTLBlitPassDescriptor *d) {
    SPCDHeld *h = objc_getAssociatedObject(self, &spdd_held_key);
    BOOL counted = NO;
    for (int i = 0; i < 4 && d; i++) counted |= d.sampleBufferAttachments[i].sampleBuffer != nil;
    if (h->stage == SPCD_FIRST_DONE && !counted) {
        h->blit = [d copy];
        return spcd_stand_in(SPCDCopy.class, h, 2, SPCD_IN_BLIT);
    }
    spdd_let_go(self);
    spcd_as_asked(h, h->stage + 1, counted ? "counters" : sel_getName(_cmd));
    return d ? [(id<MTLCommandBuffer>)self blitCommandEncoderWithDescriptor:d] : [(id<MTLCommandBuffer>)self blitCommandEncoder];
}
static id spcd_h_blit(id self, SEL _cmd) { return spcd_h_blit_d(self, _cmd, nil); }
static void spcd_methods(Class held, Class own) {
    class_replaceMethod(held, @selector(renderCommandEncoderWithDescriptor:), (IMP)spcd_h_render, "@@:@");
    class_replaceMethod(held, @selector(blitCommandEncoder), (IMP)spcd_h_blit, "@@:");
    class_replaceMethod(held, @selector(blitCommandEncoderWithDescriptor:), (IMP)spcd_h_blit_d, "@@:@");
}

static id spcd_render(id self, SEL _cmd, MTLRenderPassDescriptor *d) {
    spcd_last = NULL;
    id<MTLTexture> t = d.colorAttachments[0].texture;
    if (t.pixelFormat == SPCD_FORMAT && atomic_load_explicit(&spcd_on, memory_order_relaxed) && atomic_load_explicit(&spcd_ready, memory_order_acquire) == 1 && !spcd_first(d)) {
        const void *s = (__bridge const void *)spdd_root(t);
        spcd_last = s;
        if (spcd_knows(s) >= 0) {
            SPCDHeld *h = [SPCDHeld new];
            h->from = t;
            h->cb = self;
            h->other = spcd_other;
            h->pass[0] = [d copy];
            if (spdd_hold(h, self, YES, spcd_methods)) return spcd_stand_in(SPCDPass.class, h, 0, SPCD_IN_FIRST);
        }
    }
    return spcd_render_o(self, _cmd, d);
}

// A real copy: of what this thread's last pass drew, so next time that pass is written down.
static void spcd_note(id<MTLTexture> a, BOOL whole) {
    if (spcd_last && whole && (__bridge const void *)spdd_root(a) == spcd_last) spcd_learn(spcd_last);
}
static void (*spcd_tt_all_o)(id, SEL, id, id);
static void spcd_tt_all(id self, SEL _cmd, id<MTLTexture> a, id<MTLTexture> b) {
    spcd_note(a, a.width == b.width && a.height == b.height);
    spcd_tt_all_o(self, _cmd, a, b);
}
static void (*spcd_tt_o)(id, SEL, id, SPDDU, SPDDU, MTLOrigin, MTLSize, id, SPDDU, SPDDU, MTLOrigin);
static void spcd_tt(id self, SEL _cmd, id<MTLTexture> a, SPDDU as, SPDDU al, MTLOrigin ao, MTLSize n, id<MTLTexture> b, SPDDU bs, SPDDU bl, MTLOrigin bo) {
    spcd_note(a, spcd_whole(a, as, al, ao, n, b, bs, bl, bo));
    spcd_tt_o(self, _cmd, a, as, al, ao, n, b, bs, bl, bo);
}
static void (*spcd_tt_n_o)(id, SEL, id, SPDDU, SPDDU, id, SPDDU, SPDDU, SPDDU, SPDDU);
static void spcd_tt_n(id self, SEL _cmd, id<MTLTexture> a, SPDDU as, SPDDU al, id<MTLTexture> b, SPDDU bs, SPDDU bl, SPDDU slices, SPDDU levels) {
    spcd_note(a, !as && !al && a.width == b.width && a.height == b.height);
    spcd_tt_n_o(self, _cmd, a, as, al, b, bs, bl, slices, levels);
}

static void spcd_give_up(NSString *why) {
    if (atomic_exchange(&spcd_ready, -1) != -1) spcd_say([@"off: " stringByAppendingString:why]);
}
// What lets a shader reach a texture that no call on its pass names: then nobody can tell whether a pass reads S or D.
// Any texture of their kind will do, as which ones they are isn't known yet. (A residency set doesn't: a shader needs one
// of these to reach what's in it, and every CAMetalLayer makes one.)
static void spcd_named(id<MTLTexture> t) {
    if (t && spdd_root(t).pixelFormat == SPCD_FORMAT && spdd_root(t).usage & MTLTextureUsageRenderTarget) spcd_give_up(@"a target in an argument buffer");
}
static MTLResourceID (*spcd_id_o)(id, SEL);
static MTLResourceID spcd_id(id self, SEL _cmd) { spcd_named(self); return spcd_id_o(self, _cmd); }
static void (*spcd_arg_o)(id, SEL, id, SPDDU);
static void spcd_arg(id self, SEL _cmd, id<MTLTexture> t, SPDDU i) { spcd_named(t); spcd_arg_o(self, _cmd, t, i); }
static void (*spcd_args_o)(id, SEL, SPCDIds, NSRange);
static void spcd_args(id self, SEL _cmd, SPCDIds t, NSRange n) {
    for (SPDDU i = 0; i < n.length; i++) spcd_named(t[i]);
    spcd_args_o(self, _cmd, t, n);
}

// ---- the log

static uint32_t spcd_logged[SPCD_WAYS];
static NSString *spcd_counts(void) {
    NSMutableString *s = [NSMutableString string];
    for (int i = 0; i < SPCD_WAYS; i++) {
        uint32_t n = atomic_load_explicit(&spcd_count[i], memory_order_relaxed);
        const char *why = atomic_load_explicit(&spcd_why[i], memory_order_relaxed);
        if (n != spcd_logged[i]) [s appendFormat:@"%s%s %u%@", s.length ? ", " : "", spcd_ways[i], n - spcd_logged[i], why ? [NSString stringWithFormat:@" (last %s)", why] : @""];
        spcd_logged[i] = n;
    }
    return s.length ? s : @"none";
}
static int spcd_frames, spcd_said;  // said: 1 that copies are drawn, 2 that none are
static void spcd_frame(void) {
    spcd_frames++;
    if (spcd_said != 1 && atomic_load_explicit(&spcd_count[SPCD_DRAWN], memory_order_relaxed)) spcd_say(@"copies are being drawn"), spcd_said = 1;
    if (spcd_frames % SPDD_LOG) return;
    static int every;  // as spdd_frame's
    if (!every) every = getenv("SP_COLOR_DRAW") ? SPDD_LOG : SPDD_LOG_PLAYER;
    BOOL none = !spcd_said;
    if (none) spcd_said = 2;
    if (none || (spdd_compared.counts != spcd_counts && spcd_frames % every == 0)) spcd_say([NSString stringWithFormat:@"%@in %d frames: %@", none ? @"NOTHING IS DRAWN, so this session compares nothing, " : @"", none ? SPDD_LOG : every, spcd_counts()]);
}

// ---- setting up

// Whether a draw gives back every value a half can have, bit for bit.
static BOOL spcd_check(void) {
    enum { W = 256, H = 256, BYTES = W * H * 8 };
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:SPCD_FORMAT width:W height:H mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> t[2] = {[spcd_dev newTextureWithDescriptor:td], [spcd_dev newTextureWithDescriptor:td]};
    id<MTLBuffer> in = [spcd_dev newBufferWithLength:BYTES options:0], out = [spcd_dev newBufferWithLength:BYTES options:0];
    id<MTLRenderPipelineState> pipe = [spcd_dev newRenderPipelineStateWithDescriptor:spcd_pipe_descriptor(0, 0) error:NULL];
    if (!t[0] || !t[1] || !in || !out || !pipe) return NO;
    uint16_t *v = in.contents;
    for (uint32_t i = 0; i < W * H; i++) for (uint32_t c = 0; c < 4; c++) v[i * 4 + c] = (uint16_t)(i * (2 * c + 1) + c * 7919);
    id<MTLCommandBuffer> cb = [[spcd_dev newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    MTLSize n = MTLSizeMake(W, H, 1);
    MTLOrigin o = MTLOriginMake(0, 0, 0);
    [b copyFromBuffer:in sourceOffset:0 sourceBytesPerRow:W * 8 sourceBytesPerImage:BYTES sourceSize:n toTexture:t[0] destinationSlice:0 destinationLevel:0 destinationOrigin:o];
    [b endEncoding];
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
    p.colorAttachments[0].texture = t[1];
    p.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    p.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> r = [cb renderCommandEncoderWithDescriptor:p];
    spcd_draw(r, pipe, t[0]);
    [r endEncoding];
    b = [cb blitCommandEncoder];
    [b copyFromTexture:t[1] sourceSlice:0 sourceLevel:0 sourceOrigin:o sourceSize:n toBuffer:out destinationOffset:0 destinationBytesPerRow:W * 8 destinationBytesPerImage:BYTES];
    [b endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    return cb.status == MTLCommandBufferStatusCompleted && !memcmp(in.contents, out.contents, BYTES);
}

static void spcd_install(id<MTLDevice> dev) {
    int asked = spdd_asked(getenv("SP_COLOR_DRAW"));
    if (asked == SPDD_OFF) return;
    BOOL ab = asked == SPDD_AB;
    if (ab && spdd_ab) return spcd_say(@"off: SP_DEPTH_DRAW=ab is being compared, and only one can be");
    spcd_dev = dev;
    @autoreleasepool {
        id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
        id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        if (!be) return spcd_give_up(@"no command buffer to look at");
        Class cc = object_getClass(cb), bc = object_getClass(be);
        [be endEncoding];
        SPDD_HOOK(bc, "copyFromTexture:toTexture:", spcd_tt_all);
        SPDD_HOOK(bc, "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:", spcd_tt);
        SPDD_HOOK(bc, "copyFromTexture:sourceSlice:sourceLevel:toTexture:destinationSlice:destinationLevel:sliceCount:levelCount:", spcd_tt_n);
        SPDD_HOOK(cc, "renderCommandEncoderWithDescriptor:", spcd_render);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:SPCD_FORMAT width:4 height:4 mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        MTLArgumentDescriptor *ad = [MTLArgumentDescriptor argumentDescriptor];
        ad.dataType = MTLDataTypeTexture;
        ad.textureType = MTLTextureType2D;
        id texture = [dev newTextureWithDescriptor:td], arguments = [dev newArgumentEncoderWithArguments:@[ad]];
        if (!texture || !arguments) return spcd_give_up(@"no texture or argument encoder to look at");
        SPDD_HOOK(object_getClass(texture), "gpuResourceID", spcd_id);
        SPDD_HOOK(object_getClass(arguments), "setTexture:atIndex:", spcd_arg);
        SPDD_HOOK(object_getClass(arguments), "setTextures:withRange:", spcd_args);
        spdd_each_frame = spcd_frame;
        if (ab) {
            spdd_ab = YES;
            spdd_compared.on = &spcd_on, spdd_compared.counts = spcd_counts, spdd_compared.say = spcd_say;
            SPDD_HOOK(cc, "commit", spdd_commit);
        }
        SPDD_HOOK(NSClassFromString(@"CAMetalLayer"), "nextDrawable", spdd_drawable);
        atomic_store(&spcd_on, ab ? spdd_arm(0) : 1);
    }
    spcd_say(ab ? @"on and off in turn" : @"on");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ @autoreleasepool {
        id<MTLLibrary> lib = [dev newLibraryWithSource:@"#include <metal_stdlib>\n using namespace metal;\n"
            "vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0.5, 1); }\n"
            "fragment half4 f(float4 p [[position]], texture2d<half, access::read> t [[texture(0)]]) { return t.read(uint2(p.xy)); }\n" options:nil error:NULL];
        spcd_vertex = [lib newFunctionWithName:@"v"];
        spcd_fragment = [lib newFunctionWithName:@"f"];
        if (!spcd_vertex || !spcd_fragment || !spcd_check()) return spcd_give_up(@"the draw doesn't give a copy's bits here");
        int not_yet = 0;
        if (atomic_compare_exchange_strong(&spcd_ready, &not_yet, 1)) spcd_say(@"the draw gives a copy's bits");
    } });
}

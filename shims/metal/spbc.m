// BC textures on GPUs without them. Every Mac GPU samples the BC ("DXT") formats, so the client
// creates BC textures without asking; on iPhone only the A17 Pro and later have them (the A15 and A16,
// Apple8, don't; M-series iPads do). Metal aborts at the first one ("invalid pixelFormat"). There, and
// only there (supportsBCTextureCompression is NO), each BC texture is created in an uncompressed format
// and the client's uploads are decoded on the CPU (spbcdecode.c) on their way in:
//   BC1           -> BGR5A1Unorm (16-bit: BC1's precision and 1-bit alpha), or RGBA8 when it's sRGB or
//                    may be viewed in another format (16-bit formats have no sRGB variant)
//   BC2, BC3      -> RGBA8 (sRGB kept)
//   BC4, BC5      -> R8 or RG8 (signed kept)
// The client still believes it made the BC texture; its uploads arrive with BC sizes. Covered:
// textures from the device and from heaps (and heap sizing), views, replaceRegion:, and blit copies
// from a buffer, which get a buffer of their own, filled when the command buffer is committed (so data
// the client writes after encoding the copy still counts) and kept until the GPU has run it. Reading a BC texture back (getBytes:, blit
// to a buffer) would need a BC encoder: it's logged and left alone. BC6H and BC7, which no flavor
// was seen using, are created uncompressed but not decoded, and logged.
// Memory: an uncompressed texture is 2 to 4 times its BC size (BC1 at 16 bits 4, BC2/3 4, BC4/5 2).
#include "spbcdecode.c"

static const void *sp_bc_key = &sp_bc_key;

// Rides on each fallback texture (an associated object, so it goes with the texture): the BC format the
// client asked for, and the live totals the log reports.
@interface SPBCTexture : NSObject {
@public
    MTLPixelFormat bc;
    uint64_t bytes, bcBytes;
}
@end
static _Atomic int64_t sp_bc_live, sp_bc_live_bytes, sp_bc_live_bc_bytes;
static _Atomic uint64_t sp_bc_made;
@implementation SPBCTexture
- (void)dealloc {
    sp_bc_live--;
    sp_bc_live_bytes -= bytes;
    sp_bc_live_bc_bytes -= bcBytes;
}
@end

static BOOL sp_bc_is_bc(MTLPixelFormat f) { return f >= MTLPixelFormatBC1_RGBA && f <= MTLPixelFormatBC7_RGBAUnorm_sRGB; }

// The uncompressed format a BC format is stored in (see the top). viewable: the texture may be viewed
// in another format, which rules out the 16-bit one.
static MTLPixelFormat sp_bc_stored(MTLPixelFormat f, BOOL viewable) {
    switch (f) {
    case MTLPixelFormatBC1_RGBA: return viewable ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatBGR5A1Unorm;
    case MTLPixelFormatBC2_RGBA: case MTLPixelFormatBC3_RGBA: case MTLPixelFormatBC7_RGBAUnorm:
        return MTLPixelFormatRGBA8Unorm;
    case MTLPixelFormatBC1_RGBA_sRGB: case MTLPixelFormatBC2_RGBA_sRGB: case MTLPixelFormatBC3_RGBA_sRGB:
    case MTLPixelFormatBC7_RGBAUnorm_sRGB:
        return MTLPixelFormatRGBA8Unorm_sRGB;
    case MTLPixelFormatBC4_RUnorm: return MTLPixelFormatR8Unorm;
    case MTLPixelFormatBC4_RSnorm: return MTLPixelFormatR8Snorm;
    case MTLPixelFormatBC5_RGUnorm: return MTLPixelFormatRG8Unorm;
    case MTLPixelFormatBC5_RGSnorm: return MTLPixelFormatRG8Snorm;
    case MTLPixelFormatBC6H_RGBFloat: case MTLPixelFormatBC6H_RGBUfloat: return MTLPixelFormatRGBA16Float;
    default: return f;
    }
}
static size_t sp_bc_stored_size(MTLPixelFormat f) {
    switch (f) {
    case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Snorm: return 1;
    case MTLPixelFormatRG8Unorm: case MTLPixelFormatRG8Snorm: case MTLPixelFormatBGR5A1Unorm: return 2;
    case MTLPixelFormatRGBA16Float: return 8;
    default: return 4;
    }
}
static size_t sp_bc_block_size(MTLPixelFormat f) {
    return f == MTLPixelFormatBC1_RGBA || f == MTLPixelFormatBC1_RGBA_sRGB || f == MTLPixelFormatBC4_RUnorm ||
           f == MTLPixelFormatBC4_RSnorm ? 8 : 16;
}

static void sp_bc_note(MTLPixelFormat bc) {  // each BC format's first texture, once
    static _Atomic uint64_t seen;
    uint64_t bit = 1ull << (bc - MTLPixelFormatBC1_RGBA);
    if (atomic_fetch_or(&seen, bit) & bit) return;
    sp_stub_log([NSString stringWithFormat:@"bc: first BC texture of format %lu, stored as %lu%s", (unsigned long)bc,
                 (unsigned long)sp_bc_stored(bc, NO), sp_bc_texel_size((unsigned)bc) ? "" : " (not decoded: shown blank)"]
                    .UTF8String);
}

// The descriptor to create with: a copy in the stored format, or the client's own when it isn't BC.
static MTLTextureDescriptor *sp_bc_desc(MTLTextureDescriptor *desc) {
    if (!sp_bc_is_bc(desc.pixelFormat)) return desc;
    MTLTextureDescriptor *d = [desc copy];
    d.pixelFormat = sp_bc_stored(desc.pixelFormat, (desc.usage & MTLTextureUsagePixelFormatView) != 0);
    return d;
}

// Returns its +1, as the new... methods it ends must (below).
NS_RETURNS_RETAINED static id sp_bc_tag(id<MTLTexture> tex, MTLPixelFormat bc) {
    if (!tex || !sp_bc_is_bc(bc)) return tex;
    SPBCTexture *info = [SPBCTexture new];
    info->bc = bc;
    if (!tex.parentTexture) {  // views share their parent's memory
        info->bytes = tex.allocatedSize;
        info->bcBytes = info->bytes * sp_bc_block_size(bc) / 16 / sp_bc_stored_size(tex.pixelFormat);
    }
    objc_setAssociatedObject(tex, sp_bc_key, info, OBJC_ASSOCIATION_RETAIN);
    sp_bc_note(bc);
    sp_bc_live++;
    int64_t b = (sp_bc_live_bytes += info->bytes), o = (sp_bc_live_bc_bytes += info->bcBytes);
    uint64_t n = ++sp_bc_made;
    if (n == 1 || n % 1000 == 0)
        sp_stub_log([NSString stringWithFormat:@"bc: %llu BC textures made, %lld live: %lld MB uncompressed (%lld MB as BC)",
                     n, (long long)sp_bc_live, (long long)(b >> 20), (long long)(o >> 20)].UTF8String);
    return tex;
}
static MTLPixelFormat sp_bc_of(id tex) {
    SPBCTexture *info = tex ? objc_getAssociatedObject(tex, sp_bc_key) : nil;
    return info ? info->bc : MTLPixelFormatInvalid;
}

// Decodes a region of BC blocks into texels of `tex`'s stored format, splitting tall regions across
// cores. Returns NO for a format spbcdecode.c doesn't decode (the texture stays as it was).
static BOOL sp_bc_decode(MTLPixelFormat bc, MTLPixelFormat stored, const uint8_t *src, size_t bpr, size_t bpi,
                         uint8_t *dst, size_t dbpr, size_t dbpi, MTLSize size) {
    if (!sp_bc_texel_size((unsigned)bc)) return NO;
    int pack16 = stored == MTLPixelFormatBGR5A1Unorm;
    size_t rows = (size.height + 3) / 4, chunk = 32, chunks = (rows + chunk - 1) / chunk;
    if (size.depth > 1 || chunks < 2) {
        sp_bc_decode_region((unsigned)bc, pack16, src, bpr, bpi, dst, dbpr, dbpi, size.width, size.height, size.depth);
        return YES;
    }
    dispatch_apply(chunks, DISPATCH_APPLY_AUTO, ^(size_t i) {
        size_t y = i * chunk * 4, h = MIN(chunk * 4, size.height - y);
        sp_bc_decode_region((unsigned)bc, pack16, src + i * chunk * bpr, bpr, bpi, dst + y * dbpr, dbpr, dbpi,
                            size.width, h, 1);
    });
    return YES;
}

static void sp_bc_unsupported(const char *what) {
    sp_stub_log([NSString stringWithFormat:@"bc: %s of a BC texture isn't supported, skipped", what].UTF8String);
}

// ---- texture creation (device, heap, views). Metal's new... methods return an object their caller owns, but
// under ARC a C function returns one it autoreleases, whatever it's named, and takes what a function pointer
// returns as autoreleased too. So each hook here, and its original, says NS_RETURNS_RETAINED: without it every
// texture had one more reference, dropped only by an autorelease pool, and on a thread without one never.
static id (*sp_bc_dev_new_orig)(id, SEL, MTLTextureDescriptor *) NS_RETURNS_RETAINED;
NS_RETURNS_RETAINED static id sp_bc_dev_new(id self, SEL _cmd, MTLTextureDescriptor *desc) {
    return sp_bc_tag(sp_bc_dev_new_orig(self, _cmd, sp_bc_desc(desc)), desc.pixelFormat);
}
static MTLSizeAndAlign (*sp_bc_dev_size_orig)(id, SEL, MTLTextureDescriptor *);
static MTLSizeAndAlign sp_bc_dev_size(id self, SEL _cmd, MTLTextureDescriptor *desc) {
    return sp_bc_dev_size_orig(self, _cmd, sp_bc_desc(desc));
}
static id (*sp_bc_heap_new_orig)(id, SEL, MTLTextureDescriptor *) NS_RETURNS_RETAINED;
NS_RETURNS_RETAINED static id sp_bc_heap_new(id self, SEL _cmd, MTLTextureDescriptor *desc) {
    return sp_bc_tag(sp_bc_heap_new_orig(self, _cmd, sp_bc_desc(desc)), desc.pixelFormat);
}
static id (*sp_bc_heap_new_at_orig)(id, SEL, MTLTextureDescriptor *, NSUInteger) NS_RETURNS_RETAINED;
NS_RETURNS_RETAINED static id sp_bc_heap_new_at(id self, SEL _cmd, MTLTextureDescriptor *desc, NSUInteger offset) {
    return sp_bc_tag(sp_bc_heap_new_at_orig(self, _cmd, sp_bc_desc(desc), offset), desc.pixelFormat);
}
// A view in a BC format, of a fallback texture: the stored format that matches its parent's.
static MTLPixelFormat sp_bc_view_format(id<MTLTexture> tex, MTLPixelFormat f) {
    if (!sp_bc_is_bc(f) || !sp_bc_of(tex)) return f;
    return sp_bc_stored(f, tex.pixelFormat != MTLPixelFormatBGR5A1Unorm);
}
static id (*sp_bc_view_orig)(id, SEL, MTLPixelFormat) NS_RETURNS_RETAINED;
NS_RETURNS_RETAINED static id sp_bc_view(id self, SEL _cmd, MTLPixelFormat f) {
    return sp_bc_tag(sp_bc_view_orig(self, _cmd, sp_bc_view_format(self, f)), f);
}
static id (*sp_bc_view_range_orig)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange) NS_RETURNS_RETAINED;
NS_RETURNS_RETAINED static id sp_bc_view_range(id self, SEL _cmd, MTLPixelFormat f, MTLTextureType type, NSRange levels,
                                               NSRange slices) {
    return sp_bc_tag(sp_bc_view_range_orig(self, _cmd, sp_bc_view_format(self, f), type, levels, slices), f);
}
static id (*sp_bc_view_swizzle_orig)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange,
                                     MTLTextureSwizzleChannels) NS_RETURNS_RETAINED;
NS_RETURNS_RETAINED static id sp_bc_view_swizzle(id self, SEL _cmd, MTLPixelFormat f, MTLTextureType type, NSRange levels,
                                                 NSRange slices, MTLTextureSwizzleChannels swizzle) {
    return sp_bc_tag(sp_bc_view_swizzle_orig(self, _cmd, sp_bc_view_format(self, f), type, levels, slices, swizzle), f);
}

static void sp_bc_no_memory(void) { sp_stub_log("bc: no memory for an upload's texels, skipped: its texture stays as it was"); }

// The part of an upload that's inside the texture's mip level. A BC upload may come in whole blocks, 4x4 texels
// into a mip of 2x2 or 1x1, which a BC texture takes (Metal's validation too, in replaceRegion:) and an
// uncompressed one doesn't: it ends up with other texels.
static MTLSize sp_bc_clip(id<MTLTexture> tex, NSUInteger level, MTLOrigin o, MTLSize size) {
    NSUInteger w = MAX(tex.width >> level, 1), h = MAX(tex.height >> level, 1);
    if (o.x < w) size.width = MIN(size.width, w - o.x);
    if (o.y < h) size.height = MIN(size.height, h - o.y);
    return size;
}

// ---- uploads and readback through the texture
static void sp_bc_replace(id<MTLTexture> tex, MTLRegion r, NSUInteger level, const void *bytes, NSUInteger bpr,
                          NSUInteger bpi, void (^orig)(MTLRegion, const void *, NSUInteger, NSUInteger)) {
    MTLPixelFormat bc = sp_bc_of(tex);
    if (!bc) return orig(r, bytes, bpr, bpi);
    r.size = sp_bc_clip(tex, level, r.origin, r.size);
    size_t ts = sp_bc_stored_size(tex.pixelFormat), dbpr = r.size.width * ts, dbpi = dbpr * r.size.height;
    uint8_t *dst = calloc(dbpi, r.size.depth);
    if (!dst) sp_bc_no_memory();
    else if (sp_bc_decode(bc, tex.pixelFormat, bytes, bpr, bpi, dst, dbpr, dbpi, r.size))
        orig(r, dst, dbpr, r.size.depth > 1 ? dbpi : 0);
    free(dst);
}
static void (*sp_bc_replace_slice_orig)(id, SEL, MTLRegion, NSUInteger, NSUInteger, const void *, NSUInteger, NSUInteger);
static void sp_bc_replace_slice(id, SEL, MTLRegion, NSUInteger, NSUInteger, const void *, NSUInteger, NSUInteger);
static void (*sp_bc_replace_region_orig)(id, SEL, MTLRegion, NSUInteger, const void *, NSUInteger);
static void sp_bc_replace_region(id self, SEL _cmd, MTLRegion r, NSUInteger level, const void *bytes, NSUInteger bpr) {
    if (!sp_bc_of(self)) return sp_bc_replace_region_orig(self, _cmd, r, level, bytes, bpr);
    // Metal's own version of this calls the slice one, which is hooked too and would decode the texels
    // again as if they were blocks: so the texels go to that one's original, if it's this texture's.
    SEL slice = @selector(replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:);
    BOOL hooked = class_getMethodImplementation(object_getClass(self), slice) == (IMP)sp_bc_replace_slice;
    sp_bc_replace(self, r, level, bytes, bpr, 0, ^(MTLRegion c, const void *b, NSUInteger p, NSUInteger i) {
        if (hooked) sp_bc_replace_slice_orig(self, slice, c, level, 0, b, p, i);
        else sp_bc_replace_region_orig(self, _cmd, c, level, b, p);
    });
}
static void sp_bc_replace_slice(id self, SEL _cmd, MTLRegion r, NSUInteger level, NSUInteger slice, const void *bytes,
                                NSUInteger bpr, NSUInteger bpi) {
    sp_bc_replace(self, r, level, bytes, bpr, bpi, ^(MTLRegion c, const void *b, NSUInteger p, NSUInteger i) {
        sp_bc_replace_slice_orig(self, _cmd, c, level, slice, b, p, i);
    });
}
static void (*sp_bc_get_orig)(id, SEL, void *, NSUInteger, MTLRegion, NSUInteger);
static void sp_bc_get(id self, SEL _cmd, void *bytes, NSUInteger bpr, MTLRegion r, NSUInteger level) {
    if (sp_bc_of(self)) return sp_bc_unsupported("getBytes");
    sp_bc_get_orig(self, _cmd, bytes, bpr, r, level);
}
static void (*sp_bc_get_slice_orig)(id, SEL, void *, NSUInteger, NSUInteger, MTLRegion, NSUInteger, NSUInteger);
static void sp_bc_get_slice(id self, SEL _cmd, void *bytes, NSUInteger bpr, NSUInteger bpi, MTLRegion r,
                            NSUInteger level, NSUInteger slice) {
    if (sp_bc_of(self)) return sp_bc_unsupported("getBytes");
    sp_bc_get_slice_orig(self, _cmd, bytes, bpr, bpi, r, level, slice);
}

// ---- blit copies. A copy from a buffer into a fallback texture copies from a buffer of decoded
// texels instead, which the command buffer fills at commit, from the client's buffer as it is then.
@interface SPBCPending : NSObject {
@public
    id<MTLBuffer> src, dst;
    NSUInteger offset, bpr, bpi, dstOffset, dbpr, dbpi;
    MTLSize size;
    MTLPixelFormat bc, stored;
}
@end
@implementation SPBCPending
@end

// One command buffer's copies, and the buffer the next one's texels go in, after those of the copies before it:
// a buffer per copy, a mip each, cost more than decoding a small texture. Nothing passes from one command buffer
// to another, so no bytes are used twice, and Metal's buffers go when the GPU is done with this command buffer's
// copies, or with a command buffer that's never committed.
@interface SPBCCopies : NSObject {
@public
    NSMutableArray<SPBCPending *> *pending;
    id<MTLBuffer> chunk;
    NSUInteger used, next;  // of chunk, in bytes, and the next one's length
}
@end
@implementation SPBCCopies
- (instancetype)init {
    if ((self = [super init])) pending = [NSMutableArray new], next = 64 << 10;
    return self;
}
@end
static const void *sp_bc_cb_key = &sp_bc_cb_key, *sp_bc_pending_key = &sp_bc_pending_key;

static void sp_bc_fill(SPBCPending *p) {
    const uint8_t *src = p->src.contents;
    if (!src) return sp_bc_unsupported("a blit copy from a private buffer");
    sp_bc_decode(p->bc, p->stored, src + p->offset, p->bpr, p->bpi, (uint8_t *)p->dst.contents + p->dstOffset, p->dbpr,
                 p->dbpi, p->size);
}

// Room for p's texels among its command buffer's (c is locked): in the current chunk, or in a new one, each twice
// the last up to 4 MB, so what a command buffer leaves unused stays in proportion to what it uses. A copy larger
// than the new chunk would be, or for which there's no memory for one, gets a buffer of its own; dst stays nil
// when there's no memory for that either.
static void sp_bc_place(SPBCCopies *c, SPBCPending *p, id<MTLDevice> dev, NSUInteger length) {
    NSUInteger at = (c->used + 255) & ~255ul;  // more than any texel, and no cache line in two copies
    if (!c->chunk || at + length > c->chunk.length) {
        id<MTLBuffer> b = length > c->next ? nil : [dev newBufferWithLength:c->next options:MTLResourceStorageModeShared];
        if (c->next < 4 << 20) c->next *= 2;
        if (!b) {
            p->dst = [dev newBufferWithLength:length options:MTLResourceStorageModeShared];
            return;
        }
        c->chunk = b, at = 0;
    }
    p->dst = c->chunk, p->dstOffset = at;
    c->used = at + length;
}

// The buffer to copy from instead, and the size, and bytes per row and image, to copy with; nil when the
// destination isn't a fallback texture. Without a dst there was no memory for one, and the copy is skipped: Metal
// crashes on a nil buffer. Its caller's own, so the buffer never waits on an autorelease pool either.
NS_RETURNS_RETAINED static SPBCPending *sp_bc_blit(id encoder, id<MTLBuffer> src, NSUInteger offset, NSUInteger bpr,
                                                   NSUInteger bpi, MTLSize size, id<MTLTexture> tex,
                                                   NSUInteger level, MTLOrigin origin) {
    MTLPixelFormat bc = sp_bc_of(tex);
    if (!bc) return nil;
    SPBCPending *p = [SPBCPending new];
    size = sp_bc_clip(tex, level, origin, size);
    p->src = src, p->offset = offset, p->bpr = bpr, p->bpi = bpi, p->size = size, p->bc = bc;
    p->stored = tex.pixelFormat;
    p->dbpr = size.width * sp_bc_stored_size(p->stored);
    p->dbpi = p->dbpr * size.height;
    NSUInteger length = MAX(p->dbpi * size.depth, 16);
    id cb = objc_getAssociatedObject(encoder, sp_bc_cb_key);
    SPBCCopies *copies = cb ? objc_getAssociatedObject(cb, sp_bc_pending_key) : nil;
    if (!copies) {  // no command buffer known: decode now, and keep the buffer a while for the GPU
        p->dst = [tex.device newBufferWithLength:length options:MTLResourceStorageModeShared];
        if (!p->dst) return sp_bc_no_memory(), p;
        sp_bc_fill(p);
        id<MTLBuffer> keep = p->dst;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{ (void)keep; });
        return p;
    }
    @synchronized (copies) {
        sp_bc_place(copies, p, tex.device, length);
        if (p->dst) [copies->pending addObject:p];
    }
    if (!p->dst) sp_bc_no_memory();
    return p;
}
static void (*sp_bc_copy_orig)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin);
static void sp_bc_copy(id self, SEL _cmd, id src, NSUInteger offset, NSUInteger bpr, NSUInteger bpi, MTLSize size,
                       id tex, NSUInteger slice, NSUInteger level, MTLOrigin origin) {
    SPBCPending *p = sp_bc_blit(self, src, offset, bpr, bpi, size, tex, level, origin);
    if (p && !p->dst) return;
    if (p) sp_bc_copy_orig(self, _cmd, p->dst, p->dstOffset, p->dbpr, size.depth > 1 ? p->dbpi : 0, p->size, tex, slice,
                            level, origin);
    else sp_bc_copy_orig(self, _cmd, src, offset, bpr, bpi, size, tex, slice, level, origin);
}
static void (*sp_bc_copy_opt_orig)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger,
                                   MTLOrigin, MTLBlitOption);
static void sp_bc_copy_opt(id self, SEL _cmd, id src, NSUInteger offset, NSUInteger bpr, NSUInteger bpi, MTLSize size,
                           id tex, NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLBlitOption options) {
    SPBCPending *p = sp_bc_blit(self, src, offset, bpr, bpi, size, tex, level, origin);
    if (p && !p->dst) return;
    if (p) sp_bc_copy_opt_orig(self, _cmd, p->dst, p->dstOffset, p->dbpr, size.depth > 1 ? p->dbpi : 0, p->size, tex, slice,
                               level, origin, options);
    else sp_bc_copy_opt_orig(self, _cmd, src, offset, bpr, bpi, size, tex, slice, level, origin, options);
}
static void (*sp_bc_read_orig)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, NSUInteger);
static void sp_bc_read(id self, SEL _cmd, id tex, NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLSize size,
                       id dst, NSUInteger offset, NSUInteger bpr, NSUInteger bpi) {
    if (sp_bc_of(tex)) return sp_bc_unsupported("a blit copy to a buffer");
    sp_bc_read_orig(self, _cmd, tex, slice, level, origin, size, dst, offset, bpr, bpi);
}
static void (*sp_bc_read_opt_orig)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger,
                                   NSUInteger, MTLBlitOption);
static void sp_bc_read_opt(id self, SEL _cmd, id tex, NSUInteger slice, NSUInteger level, MTLOrigin origin, MTLSize size,
                           id dst, NSUInteger offset, NSUInteger bpr, NSUInteger bpi, MTLBlitOption options) {
    if (sp_bc_of(tex)) return sp_bc_unsupported("a blit copy to a buffer");
    sp_bc_read_opt_orig(self, _cmd, tex, slice, level, origin, size, dst, offset, bpr, bpi, options);
}

// Each blit encoder knows its command buffer, and each command buffer its pending decodes.
static id sp_bc_encoder(id cb, id encoder) {
    if (!encoder) return encoder;
    objc_setAssociatedObject(encoder, sp_bc_cb_key, cb, OBJC_ASSOCIATION_ASSIGN);  // the buffer outlives it
    if (!objc_getAssociatedObject(cb, sp_bc_pending_key))
        objc_setAssociatedObject(cb, sp_bc_pending_key, [SPBCCopies new], OBJC_ASSOCIATION_RETAIN);
    return encoder;
}
static id (*sp_bc_blit_encoder_orig)(id, SEL);
static id sp_bc_blit_encoder(id self, SEL _cmd) { return sp_bc_encoder(self, sp_bc_blit_encoder_orig(self, _cmd)); }
static id (*sp_bc_blit_encoder_desc_orig)(id, SEL, id);
static id sp_bc_blit_encoder_desc(id self, SEL _cmd, id desc) {
    return sp_bc_encoder(self, sp_bc_blit_encoder_desc_orig(self, _cmd, desc));
}
static void (*sp_bc_commit_orig)(id, SEL);
static void sp_bc_commit(id self, SEL _cmd) {
    SPBCCopies *copies = objc_getAssociatedObject(self, sp_bc_pending_key);
    if (copies) {
        NSArray<SPBCPending *> *todo;
        @synchronized (copies) {  // the client may keep the command buffer: its copies' buffers go with todo
            todo = [copies->pending copy];
            [copies->pending removeAllObjects];
            copies->chunk = nil;
        }
        // A large batch side by side, as it's mostly mips too small for sp_bc_decode to split. In a small one
        // waking the other cores costs more than the decoding (they broke even near 128K texels on an M4).
        size_t texels = 0;
        for (SPBCPending *p in todo) texels += p->size.width * p->size.height * p->size.depth;
        if (texels >= 1 << 18) dispatch_apply(todo.count, DISPATCH_APPLY_AUTO, ^(size_t i) { sp_bc_fill(todo[i]); });
        else for (SPBCPending *p in todo) sp_bc_fill(p);
        // The client's command buffers don't retain what they use (commandBufferWithUnretainedReferences),
        // so the decoded buffers live until the GPU is done with them.
        if (todo.count) [self addCompletedHandler:^(id<MTLCommandBuffer> cb) { (void)todo; }];
    }
    sp_bc_commit_orig(self, _cmd);
}

// Replaces cls's method with fn, keeping the original in *orig. A class that shares the implementation
// already hooked (a subclass inheriting it) is skipped; one with an implementation of its own can't be
// hooked too, as there's one *orig, and is logged.
static void sp_bc_hook(Class cls, const char *sel, IMP fn, IMP *orig) {
    Method m = class_getInstanceMethod(cls, sel_registerName(sel));
    if (!m) return sp_stub_log([NSString stringWithFormat:@"bc: %s has no %s", class_getName(cls), sel].UTF8String);
    IMP cur = method_getImplementation(m);
    if (cur == fn) return;
    if (*orig) return sp_stub_log([NSString stringWithFormat:@"bc: %s has its own %s, not hooked", class_getName(cls), sel].UTF8String);
    *orig = cur;
    method_setImplementation(m, fn);
}
#define SP_BC_HOOK(cls, sel, fn) sp_bc_hook(cls, sel, (IMP)fn, (IMP *)&fn##_orig)

// Called once with the device the client gets. Hooks the classes Metal uses on this device, found by
// making one of each: the device's, a texture's (device and heap), a heap's, a command buffer's and
// a blit encoder's.
static void sp_bc_install(id<MTLDevice> dev) {
    if (dev.supportsBCTextureCompression) return;
    Class dc = object_getClass(dev);
    SP_BC_HOOK(dc, "newTextureWithDescriptor:", sp_bc_dev_new);
    SP_BC_HOOK(dc, "heapTextureSizeAndAlignWithDescriptor:", sp_bc_dev_size);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                   width:4 height:4 mipmapped:NO];
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.size = 1 << 16;
    id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
    id<MTLTexture> plain = [dev newTextureWithDescriptor:td];
    td.storageMode = hd.storageMode;  // a heap's textures take its storage mode
    for (id<MTLTexture> t in @[ plain, [heap newTextureWithDescriptor:td] ]) {
        Class tc = object_getClass(t);
        SP_BC_HOOK(tc, "replaceRegion:mipmapLevel:withBytes:bytesPerRow:", sp_bc_replace_region);
        SP_BC_HOOK(tc, "replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:", sp_bc_replace_slice);
        SP_BC_HOOK(tc, "getBytes:bytesPerRow:fromRegion:mipmapLevel:", sp_bc_get);
        SP_BC_HOOK(tc, "getBytes:bytesPerRow:bytesPerImage:fromRegion:mipmapLevel:slice:", sp_bc_get_slice);
        SP_BC_HOOK(tc, "newTextureViewWithPixelFormat:", sp_bc_view);
        SP_BC_HOOK(tc, "newTextureViewWithPixelFormat:textureType:levels:slices:", sp_bc_view_range);
        SP_BC_HOOK(tc, "newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:", sp_bc_view_swizzle);
    }
    SP_BC_HOOK(object_getClass(heap), "newTextureWithDescriptor:", sp_bc_heap_new);
    SP_BC_HOOK(object_getClass(heap), "newTextureWithDescriptor:offset:", sp_bc_heap_new_at);
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    Class cbc = object_getClass(cb);
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    Class bec = object_getClass(be);
    [be endEncoding];
    SP_BC_HOOK(cbc, "blitCommandEncoder", sp_bc_blit_encoder);
    SP_BC_HOOK(cbc, "blitCommandEncoderWithDescriptor:", sp_bc_blit_encoder_desc);
    SP_BC_HOOK(cbc, "commit", sp_bc_commit);
    SP_BC_HOOK(bec, "copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:"
                    "destinationSlice:destinationLevel:destinationOrigin:", sp_bc_copy);
    SP_BC_HOOK(bec, "copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:"
                    "destinationSlice:destinationLevel:destinationOrigin:options:", sp_bc_copy_opt);
    SP_BC_HOOK(bec, "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:"
                    "destinationBytesPerRow:destinationBytesPerImage:", sp_bc_read);
    SP_BC_HOOK(bec, "copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:"
                    "destinationBytesPerRow:destinationBytesPerImage:options:", sp_bc_read_opt);
    [cb commit];
    sp_stub_log([NSString stringWithFormat:@"bc: %@ has no BC textures: they're stored uncompressed and decoded on the CPU",
                 dev.name].UTF8String);
}

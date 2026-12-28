// BC textures on GPUs without them (shims/metal/spbc.m, the Metal shim's), on the Mac and without a GPU. The
// decoder (spbcdecode.c) against a plain one written from the format's definition: every format, any size,
// strides wider than a row, and nothing written outside the region. And the shim's uploads, on stand-ins for
// Metal's objects: decoded once, and all of a commit's before it's committed, into buffers that no other copy's
// texels share and that go when the GPU is done. Made-up blocks, no game's texture.
#import <Metal/Metal.h>
#import <XCTest/XCTest.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <sys/mman.h>
static void sp_stub_log(const char *what) { NSLog(@"%s", what); }  // libspMetal.m's, which includes spbc.m
#pragma clang diagnostic ignored "-Wcomma"  // a, b, c on one line, as spbc.m writes them
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"  // what only the client's hooks use
#include "../../../shims/metal/spbc.m"
#pragma clang diagnostic pop

// ---- the reference: one texel at a time, no tables

static void ref_color(const uint8_t *b, int four, int t, uint8_t out[4]) {
    int c[2] = {b[0] | b[1] << 8, b[2] | b[3] << 8}, e[2][3];
    for (int i = 0; i < 2; i++) {
        int r = c[i] >> 11, g = c[i] >> 5 & 63, bl = c[i] & 31;
        e[i][0] = r << 3 | r >> 2; e[i][1] = g << 2 | g >> 4; e[i][2] = bl << 3 | bl >> 2;
    }
    int idx = b[4 + t / 4] >> (2 * (t % 4)) & 3;
    BOOL thirds = four || c[0] > c[1];
    for (int k = 0; k < 3; k++) {
        int p = e[0][k], q = e[1][k];
        out[k] = (uint8_t)(idx == 0 ? p : idx == 1 ? q : idx == 2 ? (thirds ? (2 * p + q + 1) / 3 : (p + q + 1) / 2)
                                                                  : (thirds ? (p + 2 * q + 1) / 3 : 0));
    }
    out[3] = idx == 3 && !thirds ? 0 : 255;
}

static uint8_t ref_channel(const uint8_t *b, int is_signed, int t) {
    int e0 = is_signed ? MAX((int8_t)b[0], -127) : b[0], e1 = is_signed ? MAX((int8_t)b[1], -127) : b[1];
    int idx = 0, d = e0 > e1 ? 7 : 5;
    for (int bit = 0; bit < 3; bit++) idx |= (b[2 + (3 * t + bit) / 8] >> ((3 * t + bit) % 8) & 1) << bit;
    if (idx == 0) return (uint8_t)e0;
    if (idx == 1) return (uint8_t)e1;
    if (idx > d) return (uint8_t)(idx == 6 ? (is_signed ? -127 : 0) : (is_signed ? 127 : 255));
    int n = (d + 1 - idx) * e0 + (idx - 1) * e1;
    return (uint8_t)(n >= 0 ? (n + d / 2) / d : -((-n + d / 2) / d));
}

static void ref_texel(unsigned bc, int pack16, const uint8_t *b, int t, uint8_t out[4]) {
    if (bc <= 131) {
        ref_color(b, 0, t, out);
        if (!pack16) return;
        int v = (out[2] * 31 + 127) / 255 | (out[1] * 31 + 127) / 255 << 5 | (out[0] * 31 + 127) / 255 << 10 |
                (out[3] >= 128) << 15;
        out[0] = (uint8_t)v; out[1] = (uint8_t)(v >> 8);
    } else if (bc <= 135) {
        ref_color(b + 8, 1, t, out);
        out[3] = bc <= 133 ? (uint8_t)((b[t / 2] >> (4 * (t % 2)) & 15) * 17) : ref_channel(b, 0, t);
    } else {
        out[0] = ref_channel(b, bc & 1, t);
        if (bc >= 142) out[1] = ref_channel(b + 8, bc & 1, t);
    }
}

static const struct { unsigned bc; int pack16; size_t block, texel; } formats[] = {
    {130, 1, 8, 2}, {130, 0, 8, 4}, {131, 0, 8, 4}, {132, 0, 16, 4}, {133, 0, 16, 4}, {134, 0, 16, 4},
    {135, 0, 16, 4}, {140, 0, 8, 1}, {141, 0, 8, 1}, {142, 0, 16, 2}, {143, 0, 16, 2},
};
enum { nformats = sizeof formats / sizeof *formats };

// ---- stand-ins for Metal's objects

@interface BCFakeTexture : NSObject {
@public
    NSMutableArray<NSData *> *uploads;
}
@property MTLPixelFormat pixelFormat;
@property id device;
@property NSUInteger width, height;
@end
@implementation BCFakeTexture
- (instancetype)init {
    if ((self = [super init])) uploads = [NSMutableArray array], _width = _height = 1 << 14;
    return self;
}
// As Metal's does, the region version calls the slice one.
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level withBytes:(const void *)bytes bytesPerRow:(NSUInteger)bpr {
    [(id<MTLTexture>)self replaceRegion:r mipmapLevel:level slice:0 withBytes:bytes bytesPerRow:bpr bytesPerImage:0];
}
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice withBytes:(const void *)bytes
          bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi {
    [uploads addObject:[NSData dataWithBytes:bytes length:bpr * r.size.height]];
}
@end

// A texture whose class has a slice version of its own, which the shim's hook on the other class doesn't reach.
@interface BCOtherTexture : BCFakeTexture
@end
@implementation BCOtherTexture
- (void)replaceRegion:(MTLRegion)r mipmapLevel:(NSUInteger)level slice:(NSUInteger)slice withBytes:(const void *)bytes
          bytesPerRow:(NSUInteger)bpr bytesPerImage:(NSUInteger)bpi {
    [uploads addObject:[NSMutableData dataWithBytes:bytes length:bpr * r.size.height]];
    [uploads addObject:[@"its own" dataUsingEncoding:NSUTF8StringEncoding]];
}
@end

static _Atomic int buffers;  // alive
static _Atomic uint64_t bufferBytes;  // allocated, ever

@interface BCFakeBuffer : NSObject
@property (nonatomic) NSMutableData *data;
@property (readonly) NSUInteger length;
@end
@implementation BCFakeBuffer {
    void *_contents;  // asked for once: -mutableBytes isn't for several threads, and Metal's contents is
}
- (void)setData:(NSMutableData *)data { _data = data, _contents = data.mutableBytes; }
- (instancetype)init { buffers++; return [super init]; }
- (void)dealloc { buffers--; }
- (void *)contents { return _contents; }
- (NSUInteger)length { return self.data.length; }
@end

@interface BCFakeDevice : NSObject
@property NSUInteger limit;  // no memory for a buffer longer than this
@end
@implementation BCFakeDevice
- (instancetype)init { return self = [super init], _limit = NSUIntegerMax, self; }
- (id)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    if (length > self.limit) return nil;
    BCFakeBuffer *b = [BCFakeBuffer new];
    b.data = [NSMutableData dataWithLength:length];
    bufferBytes += length;
    return b;
}
@end

// What the GPU was told to copy. It doesn't retain the buffer, as the client's command buffers don't.
typedef struct { __unsafe_unretained BCFakeBuffer *from; NSUInteger offset, length, copy; } GPUCopy;

@interface BCFakeEncoder : NSObject {
@public
    NSMutableData *copies;
}
@end
@implementation BCFakeEncoder
- (void)copyFromBuffer:(id)b sourceOffset:(NSUInteger)offset sourceBytesPerRow:(NSUInteger)bpr sourceBytesPerImage:(NSUInteger)bpi
            sourceSize:(MTLSize)size toTexture:(id)t destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)level
     destinationOrigin:(MTLOrigin)origin {
    if (!b) [NSException raise:NSInvalidArgumentException format:@"a copy from no buffer"];  // Metal crashes
    GPUCopy c = {b, offset, bpr * size.height, slice};
    @synchronized (copies) { [copies appendBytes:&c length:sizeof c]; }
}
@end

@interface BCFakeCommandBuffer : NSObject {
@public
    NSArray<SPBCPending *> *fills;
    NSMutableArray<NSData *> *atCommit;
    NSMutableArray<MTLCommandBufferHandler> *handlers;
    NSMutableData *copies;
}
@property MTLCommandBufferStatus status;
@end
@implementation BCFakeCommandBuffer
- (instancetype)init {
    if ((self = [super init])) handlers = [NSMutableArray new], copies = [NSMutableData new];
    return self;
}
- (id)blitCommandEncoder {
    BCFakeEncoder *e = [BCFakeEncoder new];
    e->copies = copies;
    return e;
}
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler { [handlers addObject:handler]; }
- (void)commit { for (SPBCPending *p in fills) [atCommit addObject:[((BCFakeBuffer *)p->dst).data copy]]; }
- (void)finish:(MTLCommandBufferStatus)status {  // as Metal does, whether the GPU ran it or refused to
    self.status = status;
    for (MTLCommandBufferHandler h in handlers) h((id<MTLCommandBuffer>)self);
    [handlers removeAllObjects];
}
@end

static void asBC(BCFakeTexture *t, MTLPixelFormat bc, MTLPixelFormat stored) {
    SPBCTexture *info = [SPBCTexture new];
    info->bc = bc;
    t.pixelFormat = stored;
    objc_setAssociatedObject(t, sp_bc_key, info, OBJC_ASSOCIATION_RETAIN);
}

static BCFakeBuffer *source(uint64_t seed) {
    BCFakeBuffer *b = [BCFakeBuffer new];
    b.data = [NSMutableData dataWithLength:32 * 32 * 16 + 4096];
    uint8_t *p = b.data.mutableBytes;
    for (size_t i = 0; i < b.data.length; i++) p[i] = (uint8_t)((seed = seed * 6364136223846793005ull + 1442695040888963407ull) >> 56);
    return b;
}

static size_t pages(size_t n) { return (n + PAGE_SIZE - 1) / PAGE_SIZE * PAGE_SIZE; }
static uint8_t *guarded(size_t n) {
    uint8_t *p = mmap(NULL, pages(n) + PAGE_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (p == MAP_FAILED || mprotect(p + pages(n), PAGE_SIZE, PROT_NONE)) abort();
    return p + pages(n) - n;
}
static void unguard(uint8_t *p, size_t n) { munmap(p + n - pages(n), pages(n) + PAGE_SIZE); }

@interface BCDecodeTests : XCTestCase
@end

@implementation BCDecodeTests {
    uint64_t _seed;
}

- (void)setUp { _seed = 88172645463325252ull; }
- (uint64_t)random {  // the same blocks every run
    _seed ^= _seed << 13; _seed ^= _seed >> 7; _seed ^= _seed << 17;
    return _seed >> 11;
}

// Decodes a random region both ways and compares all of dst, padding included. The buffers end at the
// region's last byte, against a page nothing may touch, so a read or write past it crashes. That leaves them at
// any alignment.
- (BOOL)checkFormat:(int)f width:(size_t)w height:(size_t)h depth:(size_t)d {
    size_t block = formats[f].block, texel = formats[f].texel, brow = (w + 3) / 4 * block, brows = (h + 3) / 4;
    size_t sbpr = brow + (self.random % 2 ? self.random % 40 : 0), sbpi = sbpr * brows + self.random % 30;
    size_t dbpr = w * texel + (self.random % 2 ? self.random % 40 : 0), dbpi = dbpr * h + self.random % 30;
    size_t slen = (d - 1) * sbpi + (brows - 1) * sbpr + brow, dlen = (d - 1) * dbpi + (h - 1) * dbpr + w * texel;
    uint8_t *src = guarded(slen), *got = guarded(dlen), *want = malloc(dlen);
    for (size_t i = 0; i < slen; i++) src[i] = (uint8_t)self.random;
    for (size_t i = 0; i + 3 < slen; i += 8)  // equal endpoints, and -128, which random bytes seldom give
        if (self.random % 8 == 0) src[i + 1] = src[i] = src[i + 2] = src[i + 3] = self.random % 2 ? 0x80 : src[i];
    memset(got, 0xa5, dlen);
    memset(want, 0xa5, dlen);
    for (size_t z = 0; z < d; z++)
        for (size_t y = 0; y < h; y++)
            for (size_t x = 0; x < w; x++) {
                uint8_t t[4];
                ref_texel(formats[f].bc, formats[f].pack16, src + z * sbpi + y / 4 * sbpr + x / 4 * block,
                          (int)(y % 4 * 4 + x % 4), t);
                memcpy(want + z * dbpi + y * dbpr + x * texel, t, texel);
            }
    sp_bc_decode_region(formats[f].bc, formats[f].pack16, src, sbpr, sbpi, got, dbpr, dbpi, w, h, d);
    BOOL same = !memcmp(got, want, dlen);
    unguard(src, slen), unguard(got, dlen), free(want);
    return same;
}

/// Every size from 1x1 to 9x9 (the mip tail, and each way a block is cut), and larger odd ones.
- (void)testRegionsMatchTheReference {
    for (int f = 0; f < nformats; f++) {
        for (size_t w = 1; w <= 9; w++)
            for (size_t h = 1; h <= 9; h++)
                XCTAssertTrue([self checkFormat:f width:w height:h depth:1], @"format %u, %zux%zu", formats[f].bc, w, h);
        for (int i = 0; i < 60; i++) {
            size_t w = 1 + self.random % 70, h = 1 + self.random % 70, d = 1 + self.random % 3;
            XCTAssertTrue([self checkFormat:f width:w height:h depth:d], @"format %u, %zux%zux%zu", formats[f].bc, w, h, d);
        }
    }
}

/// Every pair of 8-bit endpoints with every index, unsigned and signed: the division by 7 and 5 is a
/// multiplication in the decoder, which must round as the division does.
- (void)testEveryChannelPalette {
    uint8_t block[8] = {0, 0, 0x88, 0xc6, 0xfa, 0x88, 0xc6, 0xfa};  // indices 0 to 7, twice
    long wrong = 0;
    for (unsigned bc = 140; bc <= 141; bc++)
        for (int e = 0; e < 65536; e++) {
            block[0] = (uint8_t)e, block[1] = (uint8_t)(e >> 8);
            uint8_t got[16];
            sp_bc_decode_region(bc, 0, block, 8, 0, got, 4, 0, 4, 4, 1);
            for (int t = 0; t < 8; t++) wrong += got[t] != ref_channel(block, bc & 1, t);
        }
    XCTAssertEqual(wrong, 0);
}

/// Every pair of 5-bit and of 6-bit endpoint values in every channel, in both of BC1's modes, as RGBA8
/// and packed to 16 bits. Channels don't mix, so this covers every color palette there is.
- (void)testEveryColorPalette {
    long wrong = 0;
    for (int a = 0; a < 64; a++)
        for (int b = 0; b < 64; b++)
            for (int larger = 0; larger < 2; larger++) {
                // Green takes the pair, blue its low 5 bits, and red (the top bits) puts the endpoints in order.
                int c0 = (larger ? 31 : a & 15) << 11 | a << 5 | (a & 31), c1 = (larger ? b & 15 : 31) << 11 | b << 5 | (b & 31);
                uint8_t block[8] = {(uint8_t)c0, (uint8_t)(c0 >> 8), (uint8_t)c1, (uint8_t)(c1 >> 8), 0xe4, 0xe4, 0xe4, 0xe4};
                for (int pack16 = 0; pack16 < 2; pack16++) {
                    uint8_t got[64], want[4];
                    size_t texel = pack16 ? 2 : 4;
                    sp_bc_decode_region(130, pack16, block, 8, 0, got, 4 * texel, 0, 4, 4, 1);
                    for (int t = 0; t < 4; t++) {
                        ref_texel(130, pack16, block, t, want);
                        wrong += !!memcmp(got + t * texel, want, texel);
                    }
                }
            }
    XCTAssertEqual(wrong, 0);
}

/// One upload is decoded once, whichever of the texture's two methods it comes through, though Metal's
/// region method calls its slice one and both are hooked. A texture that isn't BC goes through untouched.
- (void)testUploadIsDecodedOnce {
    Class c = BCFakeTexture.class;
    SP_BC_HOOK(c, "replaceRegion:mipmapLevel:withBytes:bytesPerRow:", sp_bc_replace_region);
    SP_BC_HOOK(c, "replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:", sp_bc_replace_slice);
    uint8_t blocks[4 * 8], want[8 * 7 * 2];  // 8x7 of BC1
    for (size_t i = 0; i < sizeof blocks; i++) blocks[i] = (uint8_t)self.random;
    sp_bc_decode_region(130, 1, blocks, 16, 0, want, 16, 0, 8, 7, 1);
    MTLRegion r = MTLRegionMake2D(0, 0, 8, 7);
    for (int bc = 0; bc < 2; bc++) {
        BCFakeTexture *fake = [BCFakeTexture new];
        fake.pixelFormat = MTLPixelFormatBGR5A1Unorm;
        if (bc) asBC(fake, MTLPixelFormatBC1_RGBA, MTLPixelFormatBGR5A1Unorm);
        id<MTLTexture> tex = (id<MTLTexture>)fake;
        const void *bytes = bc ? blocks : want;
        NSUInteger bpr = 16;  // a row of 2 blocks, or of 8 texels
        [tex replaceRegion:r mipmapLevel:0 withBytes:bytes bytesPerRow:bpr];
        [tex replaceRegion:r mipmapLevel:0 slice:0 withBytes:bytes bytesPerRow:bpr bytesPerImage:0];
        NSData *texels = [NSData dataWithBytes:want length:sizeof want];
        XCTAssertEqualObjects(fake->uploads, (@[ texels, texels ]), @"BC %d", bc);
    }
    BCOtherTexture *other = [BCOtherTexture new];
    asBC(other, MTLPixelFormatBC1_RGBA, MTLPixelFormatBGR5A1Unorm);
    [(id<MTLTexture>)other replaceRegion:r mipmapLevel:0 withBytes:blocks bytesPerRow:16];
    XCTAssertEqualObjects(other->uploads, (@[ [NSData dataWithBytes:want length:sizeof want],
                                              [@"its own" dataUsingEncoding:NSUTF8StringEncoding] ]));
}

/// A whole block for a mip of 2x2 or 1x1, or past the edge of one that isn't a multiple of 4: only the texels
/// the mip has are uploaded, by each of the ways there are.
- (void)testWholeBlocksAreClippedToTheMip {
    SP_BC_HOOK(BCFakeTexture.class, "replaceRegion:mipmapLevel:withBytes:bytesPerRow:", sp_bc_replace_region);
    SP_BC_HOOK(BCFakeTexture.class, "replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:", sp_bc_replace_slice);
    [self hookBlits];
    const struct { NSUInteger level, x, y, w, h; } c[] = {{0, 16, 4, 2, 4}, {1, 8, 0, 1, 4}, {2, 0, 0, 4, 2}, {3, 0, 0, 2, 1}, {4, 0, 0, 1, 1}};
    BCFakeBuffer *src = source(3);
    for (size_t i = 0; i < sizeof c / sizeof *c; i++) {  // of an 18x10 texture
        BCFakeTexture *t = [BCFakeTexture new];
        asBC(t, MTLPixelFormatBC3_RGBA, MTLPixelFormatRGBA8Unorm);
        t.device = [BCFakeDevice new], t.width = 18, t.height = 10;
        id<MTLTexture> tex = (id<MTLTexture>)t;
        MTLRegion r = MTLRegionMake2D(c[i].x, c[i].y, 4, 4);
        uint8_t want[64];
        sp_bc_decode_region(134, 0, src.contents, 16, 0, want, c[i].w * 4, 0, c[i].w, c[i].h, 1);
        NSData *texels = [NSData dataWithBytes:want length:c[i].w * c[i].h * 4];
        [tex replaceRegion:r mipmapLevel:c[i].level withBytes:src.contents bytesPerRow:16];
        [tex replaceRegion:r mipmapLevel:c[i].level slice:0 withBytes:src.contents bytesPerRow:16 bytesPerImage:0];
        XCTAssertEqualObjects(t->uploads, (@[ texels, texels ]), @"level %lu", (unsigned long)c[i].level);
        BCFakeCommandBuffer *cb = [BCFakeCommandBuffer new];
        [[(id<MTLCommandBuffer>)cb blitCommandEncoder] copyFromBuffer:(id<MTLBuffer>)src sourceOffset:0 sourceBytesPerRow:16
            sourceBytesPerImage:0 sourceSize:r.size toTexture:tex destinationSlice:0 destinationLevel:c[i].level destinationOrigin:r.origin];
        [(id<MTLCommandBuffer>)cb commit];
        const GPUCopy *g = cb->copies.bytes;
        XCTAssertEqual(g->length, texels.length);
        XCTAssertFalse(memcmp((uint8_t *)g->from.contents + g->offset, want, texels.length));
        [cb finish:MTLCommandBufferStatusCompleted];
    }
}

/// Every copy a command buffer holds is decoded before the original commit runs, from the client's buffer
/// as it is by then, and kept until the GPU is done.
- (void)testCommitFillsEveryCopyFirst {
    [self checkCommitOf:40];  // enough texels to be filled side by side
    [self checkCommitOf:8];   // and not
}

- (void)checkCommitOf:(NSUInteger)copies {
    SP_BC_HOOK(BCFakeCommandBuffer.class, "commit", sp_bc_commit);
    BCFakeBuffer *src = [BCFakeBuffer new];
    src.data = [NSMutableData dataWithLength:64 * 64 * 16];
    NSMutableArray<SPBCPending *> *pending = [NSMutableArray array];
    NSMutableArray<NSData *> *want = [NSMutableArray array];
    for (NSUInteger i = 0; i < copies; i++) {  // 1 to 256 texels across: some split into chunks, most not
        NSUInteger w = 1 << i % 9;
        SPBCPending *p = [SPBCPending new];
        BCFakeBuffer *dst = [BCFakeBuffer new];
        dst.data = [NSMutableData dataWithLength:w * w * 4];
        p->src = (id<MTLBuffer>)src, p->dst = (id<MTLBuffer>)dst, p->offset = i * 16;
        p->bpr = (w + 3) / 4 * 16, p->dbpr = w * 4, p->dbpi = w * w * 4, p->size = MTLSizeMake(w, w, 1);
        p->bc = MTLPixelFormatBC3_RGBA, p->stored = MTLPixelFormatRGBA8Unorm;
        [pending addObject:p];
    }
    BCFakeCommandBuffer *cb = [BCFakeCommandBuffer new];
    cb->fills = [pending copy], cb->atCommit = [NSMutableArray array];
    SPBCCopies *held = [SPBCCopies new];
    held->pending = pending;
    objc_setAssociatedObject(cb, sp_bc_pending_key, held, OBJC_ASSOCIATION_RETAIN);
    uint8_t *blocks = src.data.mutableBytes;
    for (size_t i = 0; i < src.data.length; i++) blocks[i] = (uint8_t)self.random;
    for (SPBCPending *p in cb->fills) {
        NSMutableData *d = [NSMutableData dataWithLength:p->dbpi];
        sp_bc_decode_region(134, 0, blocks + p->offset, p->bpr, 0, d.mutableBytes, p->dbpr, 0, p->size.width, p->size.height, 1);
        [want addObject:d];
    }
    [(id<MTLCommandBuffer>)cb commit];
    XCTAssertEqualObjects(cb->atCommit, want);
    XCTAssertEqual(cb->handlers.count, 1u);
    XCTAssertEqual(pending.count, 0u);
}

// ---- where the copies' texels go: the blit hooks from end to end, with BC3 of 1 to 128 texels across

static id<MTLTexture> bc3Texture(void) {
    BCFakeTexture *t = [BCFakeTexture new];
    asBC(t, MTLPixelFormatBC3_RGBA, MTLPixelFormatRGBA8Unorm);
    t.device = [BCFakeDevice new];
    return (id<MTLTexture>)t;
}

static MTLSize sizeOfCopy(NSUInteger i) { return MTLSizeMake(1 << i * 5 % 8, 1 << i * 3 % 8, 1); }

// Copy i, the slice standing for i so the stand-in encoder can record which it was.
static void encode(id<MTLBlitCommandEncoder> e, BCFakeBuffer *src, id<MTLTexture> tex, NSUInteger i) {
    MTLSize size = sizeOfCopy(i);
    [e copyFromBuffer:(id<MTLBuffer>)src sourceOffset:i % 256 * 16 sourceBytesPerRow:(size.width + 3) / 4 * 16
        sourceBytesPerImage:0 sourceSize:size toTexture:tex destinationSlice:i destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
}

// How many of cb's copies the GPU would read the wrong texels for, now.
static NSUInteger wrongCopies(BCFakeCommandBuffer *cb, BCFakeBuffer *src) {
    NSUInteger wrong = 0;
    const GPUCopy *c = cb->copies.bytes;
    for (NSUInteger n = 0; n < cb->copies.length / sizeof *c; n++) {
        MTLSize s = sizeOfCopy(c[n].copy);
        uint8_t want[128 * 128 * 4];
        sp_bc_decode_region(134, 0, (uint8_t *)src.contents + c[n].copy % 256 * 16, (s.width + 3) / 4 * 16, 0, want,
                            s.width * 4, 0, s.width, s.height, 1);
        wrong += c[n].offset + c[n].length > c[n].from.length ||
                 memcmp((uint8_t *)c[n].from.contents + c[n].offset, want, s.width * s.height * 4);
    }
    return wrong;
}

- (void)hookBlits {
    SP_BC_HOOK(BCFakeCommandBuffer.class, "commit", sp_bc_commit);
    SP_BC_HOOK(BCFakeCommandBuffer.class, "blitCommandEncoder", sp_bc_blit_encoder);
    SP_BC_HOOK(BCFakeEncoder.class, "copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:"
                                    "toTexture:destinationSlice:destinationLevel:destinationOrigin:", sp_bc_copy);
}

/// Copies share a command buffer's buffers but none of their bytes, texels land where the GPU was told to read
/// them, and the buffers together are never much larger than the texels.
- (void)testCopiesShareBuffersButNoBytes {
    [self hookBlits];
    int before = buffers;
    for (NSUInteger copies = 1; copies <= 2000; copies = copies * 3 + 1) @autoreleasepool {
        BCFakeBuffer *src = source(copies);
        id<MTLTexture> tex = bc3Texture();
        uint64_t bytes = bufferBytes, used = 0;
        BCFakeCommandBuffer *cb = [BCFakeCommandBuffer new];
        id<MTLBlitCommandEncoder> e = [(id<MTLCommandBuffer>)cb blitCommandEncoder];
        for (NSUInteger i = 0; i < copies; i++) encode(e, src, tex, i);
        memset(src.contents, 0x5a, 1000);  // written after the copy was encoded, as the client may
        [(id<MTLCommandBuffer>)cb commit];
        XCTAssertEqual(cb->copies.length / sizeof(GPUCopy), copies);
        XCTAssertEqual(wrongCopies(cb, src), 0u);
        const GPUCopy *c = cb->copies.bytes;
        NSMutableDictionary<NSNumber *, NSMutableIndexSet *> *taken = [NSMutableDictionary dictionary];
        for (NSUInteger n = 0; n < copies; n++) {
            NSNumber *key = @((uintptr_t)c[n].from);
            NSMutableIndexSet *in = taken[key] ?: (taken[key] = [NSMutableIndexSet indexSet]);
            NSRange r = NSMakeRange(c[n].offset, c[n].length);
            XCTAssertFalse([in intersectsIndexesInRange:r]);
            [in addIndexesInRange:r];
            used += (c[n].length + 255) & ~255ul;
        }
        XCTAssertLessThanOrEqual(bufferBytes - bytes, 3 * used + (64 << 10));
        [cb finish:MTLCommandBufferStatusCompleted];
        XCTAssertEqual(buffers, before + 1, @"%lu copies: only the client's own buffer is left", (unsigned long)copies);
    }
}

/// Each command buffer's buffers live until the GPU is done with it, whatever order they finish in and whether
/// it ran or failed, and no longer, though the client still holds it. One never committed takes its own with it.
- (void)testBuffersLiveAsLongAsTheirCommandBuffer {
    [self hookBlits];
    @autoreleasepool {
        BCFakeBuffer *src = source(7);
        id<MTLTexture> tex = bc3Texture();
        int before = buffers, held[5];
        NSMutableArray<BCFakeCommandBuffer *> *cbs = [NSMutableArray array];
        for (NSUInteger k = 0; k < 5; k++) @autoreleasepool {
            int was = buffers;
            [cbs addObject:[BCFakeCommandBuffer new]];
            id<MTLBlitCommandEncoder> e = [(id<MTLCommandBuffer>)cbs[k] blitCommandEncoder];
            for (NSUInteger i = 0; i < 100; i++) encode(e, src, tex, i);
            held[k] = buffers - was;
            XCTAssertGreaterThan(held[k], 0);
        }
        int left = held[0] + held[1] + held[2] + held[3] + held[4];
        const int commits[] = {3, 0, 4, 1};  // and 2 never is
        for (int i = 0; i < 4; i++) @autoreleasepool { [(id<MTLCommandBuffer>)cbs[commits[i]] commit]; }
        XCTAssertEqual(buffers, before + left, @"committed, but the GPU has yet to read them");
        const int finishes[] = {1, 4, 3, 0};
        for (int i = 0; i < 4; i++) {
            for (int j = i; j < 4; j++) XCTAssertEqual(wrongCopies(cbs[finishes[j]], src), 0u);
            @autoreleasepool { [cbs[finishes[i]] finish:i % 2 ? MTLCommandBufferStatusError : MTLCommandBufferStatusCompleted]; }
            left -= held[finishes[i]];
            XCTAssertEqual(buffers, before + left);
        }
        @autoreleasepool { [cbs removeAllObjects]; }
        XCTAssertEqual(buffers, before, @"the one never committed");
    }
}

/// No memory for a shared buffer: each copy gets one of its own. None for that either: the copy is skipped, the
/// others go on, and nothing is copied from a buffer that isn't there.
- (void)testNoMemoryForBuffers {
    [self hookBlits];
    int before = buffers;
    const NSUInteger limits[] = {200 << 10, 64 << 10, (64 << 10) - 1, 1000, 0};
    for (size_t n = 0; n < sizeof limits / sizeof *limits; n++) @autoreleasepool {
        BCFakeBuffer *src = source(n);
        id<MTLTexture> tex = bc3Texture();
        ((BCFakeDevice *)((BCFakeTexture *)tex).device).limit = limits[n];
        BCFakeCommandBuffer *cb = [BCFakeCommandBuffer new];
        id<MTLBlitCommandEncoder> e = [(id<MTLCommandBuffer>)cb blitCommandEncoder];
        NSUInteger fit = 0;
        for (NSUInteger i = 0; i < 100; i++) {
            MTLSize s = sizeOfCopy(i);
            fit += MAX(s.width * s.height * 4, 16) <= limits[n];
            encode(e, src, tex, i);
        }
        [(id<MTLCommandBuffer>)cb commit];
        XCTAssertEqual(cb->copies.length / sizeof(GPUCopy), fit);
        XCTAssertEqual(wrongCopies(cb, src), 0u);
        [cb finish:MTLCommandBufferStatusCompleted];
        XCTAssertEqual(buffers, before + 1);
    }
}

/// Command buffers encoded, committed, and finished on several threads at once, and one shared by them all.
- (void)testSeveralThreads {
    [self hookBlits];
    BCFakeBuffer *src = source(9);
    id<MTLTexture> tex = bc3Texture();
    int before = buffers;
    _Atomic NSUInteger wrong = 0;
    _Atomic NSUInteger *wrongp = &wrong;
    @autoreleasepool {
        BCFakeCommandBuffer *shared = [BCFakeCommandBuffer new];
        id<MTLBlitCommandEncoder> all = [(id<MTLCommandBuffer>)shared blitCommandEncoder];
        dispatch_apply(8, DISPATCH_APPLY_AUTO, ^(size_t t) {
            for (NSUInteger k = 0; k < 6; k++) @autoreleasepool {
                BCFakeCommandBuffer *cb = [BCFakeCommandBuffer new];
                id<MTLBlitCommandEncoder> e = [(id<MTLCommandBuffer>)cb blitCommandEncoder];
                for (NSUInteger i = 0; i < 60; i++) {
                    encode(e, src, tex, i + k + t);
                    encode(all, src, tex, i * 8 + t);
                }
                [(id<MTLCommandBuffer>)cb commit];
                *wrongp += wrongCopies(cb, src);
                [cb finish:MTLCommandBufferStatusCompleted];
            }
        });
        [(id<MTLCommandBuffer>)shared commit];
        XCTAssertEqual(shared->copies.length / sizeof(GPUCopy), 8u * 6 * 60);
        wrong += wrongCopies(shared, src);
        [shared finish:MTLCommandBufferStatusCompleted];
    }
    XCTAssertEqual(wrong, 0u);
    XCTAssertEqual(buffers, before);
}

/// BC6H and BC7 aren't decoded: the texture stays as it was.
- (void)testUnknownFormatWritesNothing {
    uint8_t src[16] = {1, 2, 3}, dst[64], before[64];
    memset(dst, 0xa5, 64), memset(before, 0xa5, 64);
    sp_bc_decode_region(152, 0, src, 16, 0, dst, 16, 0, 4, 4, 1);
    XCTAssertFalse(memcmp(dst, before, 64));
    XCTAssertEqual(sp_bc_texel_size(152), 0u);
}
@end

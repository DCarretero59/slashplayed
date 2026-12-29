// What the draws of a render pass read, in a full dump of SP_GPU_DUMP: #included in spgpudump.m. A pass that reads the
// same as in the frame before draws the same, so its result could be kept; the dump's own lines can't say so, as the
// client writes each frame's constants to another place in a shared buffer. Here each draw gets a hash of its call, its
// pipeline, which textures and private buffers it uses, and the bytes of the shared ones, read as the client commits
// (it may write them until then). Two frames in a row are printed, and scripts/gpudump.py compares them.
//
// A hash that differs is certain: the draw was given something else. One that's the same is only a lead: how much of
// a buffer a shader reads is what its reflection says, the first element alone of an array behind a pointer, and
// samplers and fixed state (depth, blending, culling) aren't in it. "?" follows a hash with a known gap. What the GPU
// writes is known by its number only; the reader sees which pass wrote it.

enum { SPI_DRAWS = 64, SPI_SHOWN = 2, SPI_ROWS = 32 };  // a pass of more draws is left out; one of few has its constants by row

// What a render pipeline uses, by stage (vertex, fragment) and slot, and how the vertex buffers are stepped through.
@interface SPIPso : NSObject {
@public
    uint32_t textures[2], size[2][SPD_SLOTS], stride[SPD_SLOTS], rate[SPD_SLOTS];
    MTLVertexStepFunction step[SPD_SLOTS];
    BOOL gap;
}
@end
@implementation SPIPso
@end

@interface SPIRead : NSObject {
@public
    id<MTLBuffer> buffer, index;  // index: read for the highest vertex an indexed draw takes
    NSData *bytes;
    NSUInteger offset, length, stride, indexAt, indexCount, indexSize;
    char stage;
    int slot;
}
@end
@implementation SPIRead
@end
@interface SPIDraw : NSObject { @public uint32_t hash; BOOL gap; NSMutableString *text; NSMutableArray<SPIRead *> *reads; }
@end
@implementation SPIDraw
@end

@interface SPIPass : NSObject {
@public
    id<MTLBuffer> buffer[2][SPD_SLOTS];
    NSData *bytes[2][SPD_SLOTS];
    NSUInteger offset[2][SPD_SLOTS];
    uint32_t texture[2][SPD_SLOTS], number[2][SPD_SLOTS], state;
    __unsafe_unretained id pso;  // only a key, and the client has it while it encodes
    SPIPso *known;
    uint32_t psoNumber;
    NSMutableArray<SPIDraw *> *draws;
    BOOL many;
}
@end
@implementation SPIPass
@end

static const char spi_pso_key;
static uint32_t spi_hash(uint32_t h, const void *p, size_t n) {
    for (const uint8_t *b = p, *end = b + n; b < end; b++) h = (h ^ *b) * 16777619u;
    return h;
}
#define SPI_SEED 2166136261u

// ---- pipelines

static SPIPso *spi_layout(MTLVertexDescriptor *v) {  // before the pipeline is made: the client may change its descriptor after
    SPIPso *s = [SPIPso new];
    for (int i = 0; v && i < 31; i++) {
        if (v.attributes[i].format == MTLVertexFormatInvalid) continue;
        NSUInteger b = v.attributes[i].bufferIndex;
        if (b >= SPD_SLOTS) { s->gap = YES; continue; }
        s->stride[b] = (uint32_t)v.layouts[b].stride;
        s->step[b] = v.layouts[b].stepFunction;
        s->rate[b] = (uint32_t)MAX(v.layouts[b].stepRate, 1u);
    }
    return s;
}
static void spi_known(id p, SPIPso *s, MTLRenderPipelineReflection *r) {
    if (!p) return;
    s->gap |= !r;
    for (int stage = 0; stage < 2; stage++) for (id<MTLBinding> b in stage ? r.fragmentBindings : r.vertexBindings) {
        if (!b.used) continue;
        BOOL texture = b.type == MTLBindingTypeTexture;
        if (!texture && b.type != MTLBindingTypeBuffer) { s->gap |= b.type != MTLBindingTypeSampler; continue; }
        NSUInteger many = texture ? MAX(((id<MTLTextureBinding>)b).arrayLength, 1u) : 1;
        if (b.index + many > SPD_SLOTS) { s->gap = YES; continue; }
        for (NSUInteger i = b.index; texture && i < b.index + many; i++) s->textures[stage] |= 1u << i;
        if (texture) continue;
        id<MTLBufferBinding> u = (id<MTLBufferBinding>)b;
        s->size[stage][b.index] = (uint32_t)MAX(u.bufferDataSize, 1u);
        s->gap |= u.bufferDataType == MTLDataTypeStruct && u.bufferStructType && spd_points(u.bufferStructType);
    }
    objc_setAssociatedObject(p, &spi_pso_key, s, OBJC_ASSOCIATION_RETAIN);
}

// ---- what the client sets, then draws with

static SPIPass *spi_pass(SPDEnc *e) {
    if (!e || e->kind != 'r' || atomic_load_explicit(&spd_phase, memory_order_relaxed) != SPD_TIMING || !atomic_load_explicit(&spd_full, memory_order_relaxed)) return nil;
    if (!e->in) e->in = [SPIPass new];
    SPIPass *p = e->in;
    return p->many ? nil : p;
}
static void spi_texture(SPDEnc *e, int stage, NSUInteger i, id<MTLTexture> t) {
    SPIPass *p = i < SPD_SLOTS ? spi_pass(e) : nil;
    if (!p) return;
    uint32_t of[] = {t ? spd_res(t, NO, YES)->num : 0, (uint32_t)t.pixelFormat, (uint32_t)t.parentRelativeLevel, (uint32_t)t.parentRelativeSlice};
    p->number[stage][i] = of[0];
    p->texture[stage][i] = spi_hash(SPI_SEED, of, sizeof of);
}
static void spi_buffer(SPDEnc *e, int stage, NSUInteger i, id<MTLBuffer> b, NSUInteger offset) {
    SPIPass *p = i < SPD_SLOTS ? spi_pass(e) : nil;
    if (!p) return;
    p->buffer[stage][i] = b; p->bytes[stage][i] = nil; p->offset[stage][i] = offset;
}
static void spi_offset(SPDEnc *e, int stage, NSUInteger i, NSUInteger offset) {
    SPIPass *p = i < SPD_SLOTS ? spi_pass(e) : nil;
    if (p) p->offset[stage][i] = offset;
}
static void spi_bytes(SPDEnc *e, int stage, NSUInteger i, const void *of, NSUInteger n) {
    SPIPass *p = i < SPD_SLOTS ? spi_pass(e) : nil;
    if (!p) return;
    p->buffer[stage][i] = nil; p->bytes[stage][i] = [NSData dataWithBytes:of length:n]; p->offset[stage][i] = 0;
}
static void spi_pipeline(SPDEnc *e, id pso) {
    SPIPass *p = spi_pass(e);
    if (p) { p->known = objc_getAssociatedObject(pso, &spi_pso_key); p->psoNumber = spd_number(pso, &spd_psos); }
}
static void spi_state(SPDEnc *e, const void *of, size_t n) { SPIPass *p = spi_pass(e); if (p) p->state = spi_hash(p->state ?: SPI_SEED, of, n); }

typedef struct { NSUInteger primitive, first, count, instances, base; NSInteger vertex; NSUInteger indexType, indexAt; BOOL indirect; } SPICall;
static void spi_draw(SPDEnc *e, SPICall c, id<MTLBuffer> index) {
    SPIPass *p = spi_pass(e);
    if (!p) return;
    if (p->draws.count >= SPI_DRAWS) {  // and let go of what it held
        p->many = YES; p->draws = nil;
        for (int s = 0; s < 2; s++) for (int i = 0; i < SPD_SLOTS; i++) { p->buffer[s][i] = nil; p->bytes[s][i] = nil; }
        return;
    }
    if (!p->draws) p->draws = [NSMutableArray array];
    SPIPso *k = p->known;
    SPIDraw *d = [SPIDraw new];
    d->text = [NSMutableString stringWithFormat:@"P%u", p->psoNumber];
    d->reads = [NSMutableArray array];
    d->gap = !k || k->gap || c.indirect;
    uint64_t call[] = {c.primitive, c.first, c.count, c.instances, c.base, (uint64_t)c.vertex, c.indexType, p->psoNumber, p->state, index != nil};
    __block uint32_t h = spi_hash(SPI_SEED, call, sizeof call);
    // A private buffer is what its number says, a shared one its bytes.
    void (^add)(SPIRead *, char, int) = ^(SPIRead *r, char stage, int slot) {
        r->stage = stage; r->slot = slot;
        if (r->bytes || r->buffer.storageMode != MTLStorageModePrivate) { [d->reads addObject:r]; return; }
        uint64_t of[] = {(uint64_t)stage, (uint64_t)slot, spd_res(r->buffer, YES, YES)->num, r->offset};
        h = spi_hash(h, of, sizeof of);
        [d->text appendFormat:@",%c%d/U%llu+%llu", stage, slot, of[2], of[3]];
    };
    NSUInteger indexSize = c.indexType == MTLIndexTypeUInt32 ? 4 : 2;
    if (index) {
        SPIRead *r = [SPIRead new];
        r->buffer = index; r->offset = c.indexAt; r->length = c.count * indexSize;
        add(r, 'i', 0);
    }
    for (int s = 0; k && s < 2; s++) for (int i = 0; i < SPD_SLOTS; i++) {
        if (k->textures[s] >> i & 1) {
            uint32_t of[] = {(uint32_t)s, (uint32_t)i, p->texture[s][i]};
            h = spi_hash(h, of, sizeof of);
            d->gap |= !p->number[s][i];  // set in a way that isn't hooked, or not at all
            [d->text appendFormat:@",%ct%d/T%u", "vf"[s], i, p->number[s][i]];
        }
        if (!k->size[s][i]) continue;
        if (!p->buffer[s][i] && !p->bytes[s][i]) { d->gap = YES; continue; }
        SPIRead *r = [SPIRead new];
        r->buffer = p->buffer[s][i]; r->bytes = p->bytes[s][i]; r->offset = p->offset[s][i]; r->length = k->size[s][i];
        NSUInteger stride = s ? 0 : k->stride[i];
        if (stride && k->step[i] == MTLVertexStepFunctionPerInstance) {
            r->offset += c.base / k->rate[i] * stride;
            r->length = (c.instances + k->rate[i] - 1) / k->rate[i] * stride;
        } else if (stride && k->step[i] == MTLVertexStepFunctionPerVertex && !index) {
            r->offset += c.first * stride;
            r->length = c.count * stride;
        } else if (stride && k->step[i] == MTLVertexStepFunctionPerVertex && r->buffer.storageMode != MTLStorageModePrivate) {
            if (index.storageMode == MTLStorageModePrivate) { d->gap = YES; continue; }  // nobody can say how far it reads
            r->offset += c.vertex * (NSInteger)stride;
            r->stride = stride; r->index = index; r->indexAt = c.indexAt; r->indexCount = c.count; r->indexSize = indexSize;
        }
        add(r, "vf"[s], i);
    }
    d->hash = h;
    [p->draws addObject:d];
}

// ---- as the client commits, and in the log

static void spi_read(SPDEnc *e) {
    SPIPass *p = e->in;
    if (!p) return;
    for (int s = 0; s < 2; s++) for (int i = 0; i < SPD_SLOTS; i++) { p->buffer[s][i] = nil; p->bytes[s][i] = nil; }
    for (SPIDraw *d in p->draws) {
        for (SPIRead *r in d->reads) {
            const uint8_t *from = r->bytes ? r->bytes.bytes : r->buffer.contents;
            NSUInteger whole = r->bytes ? r->bytes.length : r->buffer.length;
            if (r->index) {
                NSUInteger top = 0, n = r->indexAt < r->index.length ? MIN(r->indexCount, (r->index.length - r->indexAt) / r->indexSize) : 0;
                const uint8_t *x = (const uint8_t *)r->index.contents + r->indexAt;
                for (NSUInteger i = 0; i < n; i++) {
                    NSUInteger v = r->indexSize == 4 ? ((const uint32_t *)(const void *)x)[i] : ((const uint16_t *)(const void *)x)[i];
                    if (v != (r->indexSize == 4 ? UINT32_MAX : UINT16_MAX)) top = MAX(top, v);  // a strip's restart
                }
                r->length = (top + 1) * r->stride;
            }
            if (!from || r->offset >= whole) { d->gap = YES; continue; }
            NSUInteger n = MIN(r->length, whole - r->offset), row = MAX((n + SPI_ROWS - 1) / SPI_ROWS, 1u);
            row = (row + 15) / 16 * 16;
            from += r->offset;
            uint32_t at[] = {(uint32_t)r->stage, (uint32_t)r->slot, (uint32_t)n};
            d->hash = spi_hash(spi_hash(d->hash, at, sizeof at), from, n);
            [d->text appendFormat:@",%c%d/%lu/", r->stage, r->slot, (unsigned long)n];
            for (NSUInteger i = 0; p->draws.count <= SPI_SHOWN && i < n; i += row) {
                uint32_t h = spi_hash(SPI_SEED, from + i, MIN(row, n - i));
                [d->text appendFormat:@"%s%04x", i ? "." : "", (h >> 16) ^ (h & 0xffff)];
            }
        }
        d->reads = nil;
    }
}
static NSString *spi_line(SPDEnc *e) {
    SPIPass *p = e->in;
    if (!p->draws.count) return nil;
    NSMutableString *o = [NSMutableString stringWithFormat:@"inputs %s", e->name];
    for (SPIDraw *d in p->draws)
        [o appendFormat:@" %08x%s%s%@", d->hash, d->gap ? "?" : "", p->draws.count <= SPI_SHOWN ? ":" : "", p->draws.count <= SPI_SHOWN ? d->text : @""];
    return o;
}

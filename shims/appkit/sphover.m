// Look highlights in game: the SPHover addon (addon/SPHover) draws the rects of the clickable
// UI as a pixel strip along the bottom of the screen. Each time the client presents, a tiny
// strip capture copies the bottom rows of the drawable into a shared buffer; the strip is decoded
// (sphoverstrip.h) and the rects go to the hover overlay (sp_hover_set_rects in spevent.m). While
// a strip is showing, a thin opaque black cover view hides the strip along the bottom edge so
// CAMetalLayer.contentsRect stays (0,0,1,1) for pixel-exact 1:1 UI and direct scanout.
// #included after spevent.m.
//
// On an iPhone or iPad the strip is the SPKeyboard addon's instead (addon/SPKeyboard), the same
// format with frames of another kind: the text box with the keyboard's focus, which goes to the
// on-screen keyboard (spkeyboard.m's sp_keyboard_focus).
//
// Strip capture chooses its path per drawable texture (sphover_policy.h):
// - If the client's drawable texture is already readable (framebufferOnly == NO, as WoW Forever
//   sets after setLayer:), use the 3-row blit copy (~23 KB) without opening an extra render pass.
// - If the drawable keeps framebufferOnly == YES (and SP_HOVER_BLIT=1 isn't set), use a 3-row
//   tile-memory Metal framebuffer-fetch pass (`[[color(0)]]`, colorWriteMask = None) to preserve
//   Apple Silicon TBDR lossless framebuffer compression, falling back to blit on any failure.

#import <Metal/Metal.h>
#include <os/lock.h>
#include "sphover_policy.h"
#include "sphoverstrip.h"

__asm__(".linker_option \"-framework\", \"Metal\"");

#define SPH_ROWS 3       // the strip is about this many pixels tall; any row of it will do
#define SPH_BUFFERS 4    // frames in flight (+1 margin against delayed completion handlers)

typedef struct {
    uint8_t b[SPH_ROWS * SPH_BLOCKS];
} sp_hover_rows_t;

typedef struct {
    uint32_t width;
    uint32_t height;
    uint32_t rows;
    uint32_t blocks;
    float thresh;
} sp_hover_strip_params_t;

static CALayer *sp_hover_metal_layer;
static UIView *sp_hover_cover;
static sph_assembler sp_hover_asm, sp_hover_focus_asm;
static int sp_hover_misses = 1000;  // frames since a valid strip
static BOOL sp_hover_cropped, sp_hover_testing;
static _Atomic int sp_hover_force_blit;       // 1 when SP_HOVER_BLIT=1 or tile fetch failed
static _Atomic int sp_hover_tile_building;
static os_unfair_lock sp_hover_tile_lock = OS_UNFAIR_LOCK_INIT;
static id<MTLDevice> sp_hover_tile_device;
static id<MTLLibrary> sp_hover_tile_library;
static NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *sp_hover_tile_psos;

#if !TARGET_OS_VISION
// On iOS/iPadOS, throttle idle strip readbacks (4x in-game when keyboard is closed and no recent
// touch/key activity, 8x on glue/loading screens with no strip), dropping immediately to full
// frame rate on any touch, keyboard open/close, paste/Return, or strip miss.
static _Atomic uint64_t sp_hover_boost_until_ns;
static _Atomic int sp_hover_kb_open;
static _Atomic int sp_hover_strip_steady;
static _Atomic int sp_hover_strip_absent = 1;
static _Atomic uint64_t sp_hover_capture_seq;

static void sp_hover_note_activity(void) {
    uint64_t until = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 2000000000ULL;
    atomic_store_explicit(&sp_hover_boost_until_ns, until, memory_order_release);
}

static void sp_hover_set_keyboard_open(BOOL open) {
    atomic_store_explicit(&sp_hover_kb_open, open ? 1 : 0, memory_order_release);
    sp_hover_note_activity();
}
#endif

static BOOL sp_hover_env_blit(void) {
    const char *v = getenv("SP_HOVER_BLIT");
    return v && v[0] && strcmp(v, "0") != 0;
}

static BOOL sp_hover_is_srgb(MTLPixelFormat format) {
    return format == MTLPixelFormatBGRA8Unorm_sRGB || format == MTLPixelFormatRGBA8Unorm_sRGB;
}

// 0..7 (r << 2 | g << 1 | b) for one pixel, by thresholding each channel at half.
static uint8_t sp_hover_pixel_bits(const uint8_t *p, MTLPixelFormat format) {
    unsigned r, g, b;
    switch (format) {
    case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatBGRA8Unorm_sRGB:
        b = p[0] >= 128, g = p[1] >= 128, r = p[2] >= 128;
        break;
    case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatRGBA8Unorm_sRGB:
        r = p[0] >= 128, g = p[1] >= 128, b = p[2] >= 128;
        break;
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatBGR10A2Unorm: {
        uint32_t v;
        memcpy(&v, p, 4);
        unsigned lo = (v & 0x3ff) >= 512, mid = (v >> 10 & 0x3ff) >= 512, hi = (v >> 20 & 0x3ff) >= 512;
        if (format == MTLPixelFormatRGB10A2Unorm) r = lo, g = mid, b = hi;
        else b = lo, g = mid, r = hi;
        break;
    }
    case MTLPixelFormatRGBA16Float: {
        __fp16 c[3];
        memcpy(c, p, sizeof c);
        r = c[0] >= 0.5f, g = c[1] >= 0.5f, b = c[2] >= 0.5f;
        break;
    }
    default:
        return 0;
    }
    return r << 2 | g << 1 | b;
}

static BOOL sp_hover_format_ok(MTLPixelFormat format) {
    switch (format) {
    case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB: case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatRGBA8Unorm_sRGB: case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatBGR10A2Unorm:
    case MTLPixelFormatRGBA16Float:
        return YES;
    default:
        return NO;
    }
}

static size_t sp_hover_pixel_size(MTLPixelFormat format) {
    return format == MTLPixelFormatRGBA16Float ? 8 : 4;
}

// Keep CAMetalLayer.contentsRect at (0,0,1,1) so WindowServer never stretches 1,334 rows onto
// 1,338 rows across the whole screen; hide the 3-pixel strip with a 2-4 pt opaque black cover view
// along the bottom edge of sp_game_rect instead.
static void sp_hover_layout_cover(CGRect game) {
    if (!sp_hover_cover) return;
    CGFloat scale = sp_scale > 0 ? sp_scale : 1.0;
    CGFloat cover_h = ceil((SPH_ROWS + 1) / scale);
    if (cover_h > game.size.height) cover_h = game.size.height;
    sp_hover_cover.frame = CGRectMake(game.origin.x, CGRectGetMaxY(game) - cover_h, game.size.width, cover_h);
}

static void sp_hover_crop(BOOL crop, CGFloat height) {
    (void)height;
    if (crop == sp_hover_cropped) return;
    sp_hover_cropped = crop;
    if (!sp_window.rootViewController.view) return;
    if (!sp_hover_cover && crop) {
        UIView *v = [[UIView alloc] initWithFrame:CGRectZero];
        v.backgroundColor = UIColor.blackColor;
        v.opaque = YES;
        v.userInteractionEnabled = NO;
        v.layer.zPosition = 50;  // above the client's Metal layer, below HUD/loading/cursor
        [sp_window.rootViewController.view addSubview:v];
        sp_hover_cover = v;
        sp_hover_layout_cover(sp_game_rect());
    }
    if (sp_hover_cover) {
        sp_hover_cover.hidden = !crop;
        if (crop) sp_hover_layout_cover(sp_game_rect());
    }
}

// Main thread: one presented frame's strip rows, SPH_ROWS x SPH_BLOCKS, bottom row first.
static void sp_hover_frame(const uint8_t *rows, CGFloat height) {
    uint8_t frame[SPH_FRAME_BYTES];
    int kind = 0;
    for (int i = 0; i < SPH_ROWS && !kind; i++) kind = sph_frame_from_blocks(rows + i * SPH_BLOCKS, frame);
    if (!kind) {
        // Hidden UI, a loading screen, glue screens (no addons there): no highlights, and no box has focus.
        // Pause in-game paste on the first missing frame so queued paste presses don't keep draining during
        // the 30-frame debounce before the strip is declared gone.
        int misses = ++sp_hover_misses;
#if !TARGET_OS_VISION
        atomic_store_explicit(&sp_hover_strip_steady, 0, memory_order_relaxed);
        if (misses >= 30) atomic_store_explicit(&sp_hover_strip_absent, 1, memory_order_relaxed);
        if (misses == 1) sp_keyboard_strip_frame(NO);
#endif
        if (misses == 30) {
            sph_reset(&sp_hover_asm);
            sph_reset(&sp_hover_focus_asm);
            if (!sp_hover_testing) sp_hover_set_rects(NULL, 0);
#if !TARGET_OS_VISION
            sp_keyboard_focus(NO, CGRectNull, -1);
#endif
            sp_hover_crop(NO, height);
            sp_stub_log("hover: strip gone");
        }
        return;
    }
    if (sp_hover_misses >= 30) sp_stub_log("hover: strip found");
    sp_hover_misses = 0;
#if !TARGET_OS_VISION
    atomic_store_explicit(&sp_hover_strip_absent, 0, memory_order_relaxed);
    atomic_store_explicit(&sp_hover_strip_steady, 1, memory_order_relaxed);
#endif
    sp_hover_crop(YES, height);
    static sph_rect rects[SPH_MAX_RECTS];
    int n;
#if !TARGET_OS_VISION
    if (kind == 'K') {
        if (sph_feed(&sp_hover_focus_asm, frame, rects, &n) == SPH_MESSAGE) {
            int focusCalls = (n == 1 && sp_hover_focus_asm.count * SPH_PAYLOAD_BYTES > 8)
                             ? (int)sp_hover_focus_asm.data[8] : -1;
            sp_keyboard_focus(YES, n ? CGRectMake(rects[0].x, rects[0].y, rects[0].w, rects[0].h) : CGRectNull,
                              focusCalls);
        }
        sp_keyboard_strip_frame(YES);
        return;
    }
#endif
    if (kind != 'W') return;
    if (sph_feed(&sp_hover_asm, frame, rects, &n) != SPH_MESSAGE || sp_hover_testing) return;
    static CGRect fractions[SPH_MAX_RECTS];
    for (int i = 0; i < n; i++) fractions[i] = CGRectMake(rects[i].x, rects[i].y, rects[i].w, rects[i].h);
    sp_hover_set_rects(fractions, n);
    static int logged;
    if (logged++ < 20) sp_stub_log([NSString stringWithFormat:@"hover: %d rects (seq %d, %d chunks)", n,
                                    sp_hover_asm.seq, sp_hover_asm.count].UTF8String);
}

// Tile-memory MSL shader that reads the bottom SPH_ROWS pixels directly from color attachment 0
// (`[[color(0)]]`) without setting framebufferOnly = NO, writing decoded 3-bit block values into
// a 960-byte shared buffer. The vertex quad covers only the bottom SPH_ROWS pixels so Apple
// Silicon TBDR only touches the bottom tile row (~2.4% of the framebuffer).
static NSString *const sp_hover_tile_msl = @
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct SPStripParams { uint width; uint height; uint rows; uint blocks; float thresh; };\n"
    "vertex float4 sp_strip_vs(uint vid [[vertex_id]], constant SPStripParams &p [[buffer(0)]]) {\n"
    "    float y_top = -1.0f + (2.0f * float(p.rows + 1u) / float(p.height));\n"
    "    float2 pos[4] = { float2(-1.0f, -1.0f), float2(1.0f, -1.0f),\n"
    "                      float2(-1.0f, y_top), float2(1.0f, y_top) };\n"
    "    return float4(pos[vid], 0.0f, 1.0f);\n"
    "}\n"
    "fragment void sp_strip_fs(float4 pos [[position]], half4 c [[color(0)]],\n"
    "                          device uchar *out [[buffer(0)]],\n"
    "                          constant SPStripParams &p [[buffer(1)]]) {\n"
    "    uint x = uint(pos.x);\n"
    "    uint y = uint(pos.y);\n"
    "    if (y < p.height - p.rows || y >= p.height || x >= p.width) return;\n"
    "    uint base = (x * p.blocks) / p.width;\n"
    "    uint r = p.height - 1u - y;\n"
    "    half t = half(p.thresh);\n"
    "    uchar bits = (uchar(c.r >= t) << 2) | (uchar(c.g >= t) << 1) | uchar(c.b >= t);\n"
    "    for (uint k = 0; k < 2; k++) {\n"
    "        uint i = base + k;\n"
    "        if (i >= p.blocks) break;\n"
    "        uint cx = uint(((float(i) + 0.5f) * float(p.width)) / float(p.blocks));\n"
    "        if (x == cx) { out[r * p.blocks + i] = bits; break; }\n"
    "    }\n"
    "}\n";

static void sp_hover_fallback_to_blit(const char *reason) {
    if (atomic_exchange_explicit(&sp_hover_force_blit, 1, memory_order_acq_rel) == 0) {
        char buf[192];
        snprintf(buf, sizeof buf, "hover: falling back to blit readback (%s)", reason);
        sp_stub_log(buf);
        CALayer *layer = sp_hover_metal_layer;
        if (layer) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [layer setValue:@NO forKey:@"framebufferOnly"];
            });
        }
    }
}

static id<MTLRenderPipelineState> sp_hover_tile_pso(id<MTLDevice> dev, MTLPixelFormat format) {
    NSNumber *key = @(format);
    id<MTLRenderPipelineState> cached = nil;
    os_unfair_lock_lock(&sp_hover_tile_lock);
    if (sp_hover_tile_device == dev && sp_hover_tile_psos)
        cached = sp_hover_tile_psos[key];
    os_unfair_lock_unlock(&sp_hover_tile_lock);
    if (cached) return cached;

    if (atomic_exchange_explicit(&sp_hover_tile_building, 1, memory_order_acq_rel) != 0)
        return nil;  // compilation in flight; skip capture for these ~1-2 launch frames

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSError *err = nil;
            id<MTLLibrary> lib = nil;
            os_unfair_lock_lock(&sp_hover_tile_lock);
            if (sp_hover_tile_device == dev) lib = sp_hover_tile_library;
            os_unfair_lock_unlock(&sp_hover_tile_lock);

            if (!lib) {
                lib = [dev newLibraryWithSource:sp_hover_tile_msl options:nil error:&err];
                if (!lib) {
                    sp_hover_fallback_to_blit(err.localizedDescription.UTF8String ?: "library compile failed");
                    atomic_store_explicit(&sp_hover_tile_building, 0, memory_order_release);
                    return;
                }
            }
            id<MTLFunction> vs = [lib newFunctionWithName:@"sp_strip_vs"];
            id<MTLFunction> fs = [lib newFunctionWithName:@"sp_strip_fs"];
            MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
            desc.vertexFunction = vs;
            desc.fragmentFunction = fs;
            desc.colorAttachments[0].pixelFormat = format;
            desc.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
            id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:desc error:&err];
            if (!pso) {
                sp_hover_fallback_to_blit(err.localizedDescription.UTF8String ?: "pipeline build failed");
                atomic_store_explicit(&sp_hover_tile_building, 0, memory_order_release);
                return;
            }
            os_unfair_lock_lock(&sp_hover_tile_lock);
            if (sp_hover_tile_device != dev) {
                sp_hover_tile_device = dev;
                sp_hover_tile_psos = [NSMutableDictionary new];
            }
            sp_hover_tile_library = lib;
            sp_hover_tile_psos[key] = pso;
            os_unfair_lock_unlock(&sp_hover_tile_lock);
            sp_stub_log([NSString stringWithFormat:@"hover: tile-memory strip pipeline ready (format %lu, framebufferOnly preserved)",
                         (unsigned long)format].UTF8String);
            atomic_store_explicit(&sp_hover_tile_building, 0, memory_order_release);
        }
    });
    return nil;
}

// In the client's command buffer, before its present: sample the bottom rows of the drawable and
// pass decoded block bits to the main thread.
static void sp_hover_capture(id<MTLCommandBuffer> cb, id drawable, void *client_layer) {
    if (sp_gpu_is_paused() || !client_layer) return;
    static _Atomic int sp_hover_first_logged;
    BOOL first = atomic_load_explicit(&sp_hover_first_logged, memory_order_relaxed) == 0;

#if !TARGET_OS_VISION
    if (!first) {
        BOOL kb_open = atomic_load_explicit(&sp_hover_kb_open, memory_order_acquire) != 0;
        BOOL boosted = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) <
                       atomic_load_explicit(&sp_hover_boost_until_ns, memory_order_acquire);
        BOOL absent = atomic_load_explicit(&sp_hover_strip_absent, memory_order_relaxed) != 0;
        BOOL steady = atomic_load_explicit(&sp_hover_strip_steady, memory_order_relaxed) != 0;
        uint64_t seq = (!sp_hover_testing && !kb_open && !boosted && (absent || steady))
                       ? atomic_fetch_add_explicit(&sp_hover_capture_seq, 1, memory_order_relaxed) : 0;
        if (sp_hover_should_skip_idle(sp_hover_testing, kb_open, boosted, absent, steady, seq))
            return;
    }
#endif

    if (![drawable respondsToSelector:@selector(texture)]) return;
    id<MTLTexture> tex = [drawable texture];
    if (!tex) return;
    MTLPixelFormat format = tex.pixelFormat;
    size_t width = tex.width, height = tex.height;
    BOOL force_blit = atomic_load_explicit(&sp_hover_force_blit, memory_order_acquire) != 0;
    sp_hover_capture_mode mode = sp_hover_choose_capture_mode(tex.framebufferOnly, force_blit);
    if (first && atomic_exchange_explicit(&sp_hover_first_logged, 1, memory_order_acq_rel) == 0) {
        CALayer *layer = (__bridge CALayer *)client_layer;
        NSInteger max_drawables = [layer respondsToSelector:@selector(maximumDrawableCount)]
                                  ? [[layer valueForKey:@"maximumDrawableCount"] integerValue] : -1;
        sp_stub_log([NSString stringWithFormat:@"hover: first present, %zux%zu pixel format %lu, framebufferOnly=%d, usage=0x%lx, maxDrawables=%ld, mode=%s%s",
                     width, height, (unsigned long)format, (int)tex.framebufferOnly, (unsigned long)tex.usage,
                     (long)max_drawables, mode == SP_HOVER_MODE_TILE ? "tile-memory" : "blit",
                     sp_hover_format_ok(format) ? "" : " (not handled)"].UTF8String);
    }
    if (!sp_hover_format_ok(format) || height < SPH_ROWS || width < SPH_BLOCKS) return;

    // Tile-memory path: only used when the drawable keeps framebufferOnly = YES (AFBC intact).
    if (mode == SP_HOVER_MODE_TILE) {
        id<MTLRenderPipelineState> pso = sp_hover_tile_pso(cb.device, format);
        if (!pso) return;  // async build in flight (or just switched to blit fallback)

        static id<MTLBuffer> tile_bufs[SPH_BUFFERS];
        static id<MTLDevice> tile_buf_dev;
        static unsigned tile_next;
        const size_t out_size = SPH_ROWS * SPH_BLOCKS;
        if (tile_buf_dev != cb.device) {
            for (int i = 0; i < SPH_BUFFERS; i++)
                tile_bufs[i] = [cb.device newBufferWithLength:out_size options:MTLResourceStorageModeShared];
            tile_buf_dev = cb.device;
        }
        id<MTLBuffer> buf = tile_bufs[tile_next++ % SPH_BUFFERS];
        if (!buf) return;
        memset(buf.contents, 0, out_size);

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = tex;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        if (!enc) {
            sp_hover_fallback_to_blit("renderCommandEncoderWithDescriptor returned nil");
            return;
        }
        sp_hover_strip_params_t params = {
            .width = (uint32_t)width,
            .height = (uint32_t)height,
            .rows = SPH_ROWS,
            .blocks = SPH_BLOCKS,
            .thresh = sp_hover_is_srgb(format) ? 0.214f : 0.5f,
        };
        [enc setRenderPipelineState:pso];
        [enc setScissorRect:(MTLScissorRect){0, height - SPH_ROWS, width, SPH_ROWS}];
        [enc setVertexBytes:&params length:sizeof params atIndex:0];
        [enc setFragmentBuffer:buf offset:0 atIndex:0];
        [enc setFragmentBytes:&params length:sizeof params atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];

        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
            if (done.status != MTLCommandBufferStatusCompleted) {
                if (done.status == MTLCommandBufferStatusError && !sp_gpu_is_paused())
                    sp_hover_fallback_to_blit(done.error.localizedDescription.UTF8String ?: "tile fetch command buffer error");
                return;
            }
            sp_hover_rows_t rows;
            memcpy(rows.b, buf.contents, sizeof rows.b);
            dispatch_async(dispatch_get_main_queue(), ^{
                sp_hover_frame(rows.b, height);
            });
        }];
        return;
    }

    // Fallback blit path (used when SP_HOVER_BLIT=1, when the client itself cleared framebufferOnly,
    // or if tile-memory fetch ever fails).
    if (tex.framebufferOnly) {
        [sp_hover_metal_layer setValue:@NO forKey:@"framebufferOnly"];
        return;
    }
    size_t bpp = sp_hover_pixel_size(format);
    static id<MTLBuffer> buffers[SPH_BUFFERS];
    static size_t buffer_size;
    static unsigned next;
    size_t row = width * bpp, size = row * SPH_ROWS;
    if (size > buffer_size) {
        for (int i = 0; i < SPH_BUFFERS; i++)
            buffers[i] = [cb.device newBufferWithLength:size options:MTLResourceStorageModeShared];
        buffer_size = size;
    }
    id<MTLBuffer> buf = buffers[next++ % SPH_BUFFERS];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, height - SPH_ROWS, 0)
               sourceSize:MTLSizeMake(width, SPH_ROWS, 1) toBuffer:buf destinationOffset:0
      destinationBytesPerRow:row destinationBytesPerImage:size];
    [blit endEncoding];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        if (done.status != MTLCommandBufferStatusCompleted) return;
        sp_hover_rows_t rows;
        const uint8_t *px = buf.contents;
        for (int r = 0; r < SPH_ROWS; r++)  // the buffer's last row is the drawable's bottom one
            for (int i = 0; i < SPH_BLOCKS; i++)
                rows.b[r * SPH_BLOCKS + i] = sp_hover_pixel_bits(
                    px + (SPH_ROWS - 1 - r) * row + (size_t)((i + 0.5) * width / SPH_BLOCKS) * bpp, format);
        dispatch_async(dispatch_get_main_queue(), ^{
            sp_hover_frame(rows.b, height);
        });
    }];
}

typedef void (*sp_present_fn)(id, SEL, id);
typedef void (*sp_present_time_fn)(id, SEL, id, CFTimeInterval);

// Published with release semantics before method_setImplementation and read with acquire semantics in
// each hook so concurrent presents on another thread observe the original IMPs with defined ordering.
static _Atomic(void *) sp_present_orig_imp;
static _Atomic(void *) sp_present_at_orig_imp;
static _Atomic(void *) sp_present_after_orig_imp;

static void sp_present(id self, SEL _cmd, id drawable) {
    sp_loading_frame();
    void *client_layer = sp_thermal_match_client_layer(drawable);
    if (client_layer) sp_stats_frame(self), spck_present(drawable);
    sp_hover_capture(self, drawable, client_layer);
    if (sp_thermal_intercept_present(self, drawable, client_layer, SP_THERMAL_PRESENT_RELATIVE, NO, 0.0)) return;
    sp_present_fn orig = (sp_present_fn)atomic_load_explicit(&sp_present_orig_imp, memory_order_acquire);
    if (orig) orig(self, _cmd, drawable);
}
static void sp_present_at(id self, SEL _cmd, id drawable, CFTimeInterval t) {
    sp_loading_frame();
    void *client_layer = sp_thermal_match_client_layer(drawable);
    if (client_layer) sp_stats_frame(self), spck_present(drawable);
    sp_hover_capture(self, drawable, client_layer);
    if (sp_thermal_intercept_present(self, drawable, client_layer, SP_THERMAL_PRESENT_AT_TIME, NO, t)) return;
    sp_present_time_fn orig = (sp_present_time_fn)atomic_load_explicit(&sp_present_at_orig_imp, memory_order_acquire);
    if (orig) orig(self, _cmd, drawable, t);
}
static void sp_present_after(id self, SEL _cmd, id drawable, CFTimeInterval t) {
    sp_loading_frame();
    void *client_layer = sp_thermal_match_client_layer(drawable);
    if (client_layer) sp_stats_frame(self), spck_present(drawable);
    sp_hover_capture(self, drawable, client_layer);
    if (sp_thermal_intercept_present(self, drawable, client_layer, SP_THERMAL_PRESENT_RELATIVE, YES, t)) return;
    sp_present_time_fn orig = (sp_present_time_fn)atomic_load_explicit(&sp_present_after_orig_imp, memory_order_acquire);
    if (orig) orig(self, _cmd, drawable, t);
}

// Called with the client's CAMetalLayer when it goes on screen (-[NSView setLayer:]). The client makes
// a new one when it comes back from the background; the presents stay hooked, the strip moves to it.
// SP_HOVER_OFF=1 leaves the client's presents alone (so there's no loading screen, fps count, or
// frame-rate pacing: sploading.m, spstats.m, spthermal.m).
static void sp_hover_attach(CALayer *layer) {
    if (![layer respondsToSelector:@selector(nextDrawable)]) return;
    // Always attach the background Metal GPU gate, even when SP_HOVER_OFF=1 disables present hooks.
    sp_gpu_hook_layer(layer);
    if (getenv("SP_HOVER_OFF")) {
        sp_thermal_note_hover_off();
        sp_hud_attach();
        return;
    }
    sp_thermal_attach_layer(layer);
    sp_hud_attach();

    BOOL client_fbo = [layer respondsToSelector:@selector(framebufferOnly)]
                      ? [[layer valueForKey:@"framebufferOnly"] boolValue] : YES;
    if (sp_hover_env_blit())
        atomic_store_explicit(&sp_hover_force_blit, 1, memory_order_release);
    BOOL force_blit = atomic_load_explicit(&sp_hover_force_blit, memory_order_acquire) != 0;

    if (sp_hover_metal_layer) {
        sp_hover_metal_layer = layer;
        sp_hover_cropped = NO;
        if (sp_hover_cover) sp_hover_cover.hidden = YES;
        sph_reset(&sp_hover_asm);
        sph_reset(&sp_hover_focus_asm);
#if !TARGET_OS_VISION
        sp_hover_note_activity();
#endif
        if (force_blit) [layer setValue:@NO forKey:@"framebufferOnly"];
        sp_stub_log([NSString stringWithFormat:@"hover: reading the strip from the client's new layer (auto, force_blit=%d, attach framebufferOnly=%d)",
                     (int)force_blit, (int)client_fbo].UTF8String);
        return;
    }
    sp_hover_metal_layer = layer;
    sp_hover_testing = getenv("SP_HOVER_TEST") != NULL;
    sph_reset(&sp_hover_asm);
    sph_reset(&sp_hover_focus_asm);
    if (force_blit) [layer setValue:@NO forKey:@"framebufferOnly"];
    // The device's command buffer class: one made here is the same kind as the client's.
    id<MTLDevice> dev = [layer valueForKey:@"device"] ?: MTLCreateSystemDefaultDevice();
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    Class c = object_getClass(cb);
    Method m_after = class_getInstanceMethod(c, @selector(presentDrawable:afterMinimumDuration:));
    Method m_plain = class_getInstanceMethod(c, @selector(presentDrawable:));
    Method m_at = class_getInstanceMethod(c, @selector(presentDrawable:atTime:));
    // Capture and release-publish all original IMPs before installing any replacement so a concurrent
    // present on another thread acquires the original IMP with defined C11 memory ordering.
    if (m_after) atomic_store_explicit(&sp_present_after_orig_imp, (void *)method_getImplementation(m_after), memory_order_release);
    if (m_plain) atomic_store_explicit(&sp_present_orig_imp, (void *)method_getImplementation(m_plain), memory_order_release);
    if (m_at) atomic_store_explicit(&sp_present_at_orig_imp, (void *)method_getImplementation(m_at), memory_order_release);
    if (m_after) method_setImplementation(m_after, (IMP)sp_present_after);
    if (m_plain) method_setImplementation(m_plain, (IMP)sp_present);
    if (m_at) method_setImplementation(m_at, (IMP)sp_present_at);
    sp_stub_log([NSString stringWithFormat:@"hover: reading the strip from presents on %s (auto, force_blit=%d, attach framebufferOnly=%d)",
                 class_getName(c), (int)force_blit, (int)client_fbo].UTF8String);
}

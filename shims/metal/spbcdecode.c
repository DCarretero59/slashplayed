// BC1 to BC5 decoding on the CPU, for GPUs without BC textures (spbc.m). C alone, so a test can check
// it (the companion's BCDecodeTests, against a plain decoder of its own). Texels come out as RGBA8 for
// BC1 to BC3 (or 16 bits for BC1), one byte each for BC4 (an int8 for the signed variant), and two for
// BC5. Rounding follows the D3D spec's reference (what the Mac's GPU returns too).
//
// Written in NEON, which every device has, because the game's loads wait for it: a block's palette is
// computed once, and one table lookup per row (or two) turns its indices into texels. The shims build at
// -O1, where clang inlines only what's marked always_inline and a memcpy of a size it can't see is a
// call, so nothing here does either per texel.
#include <arm_neon.h>
#include <stdint.h>
#include <string.h>

#define SP_BC_INLINE static inline __attribute__((always_inline))

// A 565 color as RGBA8 in a word (red in the lowest byte), alpha 255.
SP_BC_INLINE uint32_t sp_bc_565(uint32_t c) {
    uint32_t r = c >> 11 & 31, g = c >> 5 & 63, b = c & 31;
    return (r << 3 | r >> 2) | (g << 2 | g >> 4) << 8 | (b << 3 | b >> 2) << 16 | 0xff000000u;
}

// The four RGBA8 colors of a BC1 to BC3 color half. `four` forces four-color mode, as BC2 and BC3 always
// use; BC1 picks three colors plus transparent black when its first endpoint isn't the larger.
SP_BC_INLINE uint8x16_t sp_bc_palette(const uint8_t *b, int four) {
    uint32_t c0 = b[0] | b[1] << 8, c1 = b[2] | b[3] << 8;
    uint8x8_t e01 = vcreate_u8(sp_bc_565(c0) | (uint64_t)sp_bc_565(c1) << 32);
    uint8x8_t e10 = vreinterpret_u8_u32(vrev64_u32(vreinterpret_u32_u8(e01))), mid;
    if (four || c0 > c1) {  // (2a + b + 1) / 3 and (a + 2b + 1) / 3; n * 43691 >> 17 is n / 3 for 16 bits
        uint16x8_t n = vaddq_u16(vaddw_u8(vshll_n_u8(e01, 1), e10), vdupq_n_u16(1));
        mid = vshrn_n_u16(vcombine_u16(vshrn_n_u32(vmull_n_u16(vget_low_u16(n), 43691), 16),
                                       vshrn_n_u32(vmull_n_u16(vget_high_u16(n), 43691), 16)), 1);
    } else {  // (a + b + 1) / 2, and 0
        mid = vreinterpret_u8_u32(vset_lane_u32(0, vreinterpret_u32_u8(vrhadd_u8(e01, e10)), 1));
    }
    return vcombine_u8(e01, mid);
}

// The palette packed to 16 bits each, 5 bits each for blue, green, and red from the lowest bit up and 1
// for alpha (MTLPixelFormatBGR5A1Unorm), rounded to nearest: (v * 31 + 127) / 255 per channel.
SP_BC_INLINE uint8x16_t sp_bc_pack16(uint8x16_t pal) {
    uint16x8_t lo = vmlal_u8(vdupq_n_u16(127), vget_low_u8(pal), vdup_n_u8(31));
    uint16x8_t hi = vmlal_u8(vdupq_n_u16(127), vget_high_u8(pal), vdup_n_u8(31));
    lo = vsraq_n_u16(vaddq_u16(lo, vdupq_n_u16(1)), lo, 8);  // (n + 1 + (n >> 8)) >> 8 is n / 255 for 16 bits
    hi = vsraq_n_u16(vaddq_u16(hi, vdupq_n_u16(1)), hi, 8);
    uint32x4_t q = vreinterpretq_u32_u8(vcombine_u8(vshrn_n_u16(lo, 8), vshrn_n_u16(hi, 8)));
    uint32x4_t v = vandq_u32(vshrq_n_u32(q, 16), vdupq_n_u32(31));
    v = vorrq_u32(v, vandq_u32(vshrq_n_u32(q, 3), vdupq_n_u32(31 << 5)));
    v = vorrq_u32(v, vandq_u32(vshlq_n_u32(q, 10), vdupq_n_u32(31 << 10)));
    v = vorrq_u32(v, vandq_u32(vshrq_n_u32(q, 9), vdupq_n_u32(1 << 15)));  // alpha is 0 or 255: 0 or 31 here
    uint16x4_t p = vmovn_u32(v);
    return vreinterpretq_u8_u16(vcombine_u16(p, p));
}

// A row of four RGBA8 texels from its byte of 2-bit indices.
SP_BC_INLINE uint8x16_t sp_bc_row(uint8x16_t pal, uint8_t idx) {
    static const int32_t shift[4] = {0, -2, -4, -6};
    uint32x4_t i = vandq_u32(vshlq_u32(vdupq_n_u32(idx), vld1q_s32(shift)), vdupq_n_u32(3));
    return vqtbl1q_u8(pal, vreinterpretq_u8_u32(vmlaq_n_u32(vdupq_n_u32(0x03020100), i, 0x04040404)));
}

// Two rows of four 16-bit texels from their two bytes of indices.
SP_BC_INLINE uint8x16_t sp_bc_rows16(uint8x16_t pal, const uint8_t *idx) {
    static const int16_t shift[8] = {0, -2, -4, -6, -8, -10, -12, -14};
    uint16x8_t i = vandq_u16(vshlq_u16(vdupq_n_u16((uint16_t)(idx[0] | idx[1] << 8)), vld1q_s16(shift)), vdupq_n_u16(3));
    return vqtbl1q_u8(pal, vreinterpretq_u8_u16(vmlaq_n_u16(vdupq_n_u16(0x0100), i, 0x0202)));
}

// The 16 values of one BC4 channel (also BC3's alpha and each half of BC5): two endpoints and 3-bit
// indices. Signed endpoints are -127..127 (-128 reads as -127), unsigned 0..255.
SP_BC_INLINE uint8x16_t sp_bc_channel(const uint8_t *b, int is_signed) {
    // Endpoint weights, in sevenths when the first endpoint is the larger, else in fifths, with the
    // range's ends as the last two values.
    static const int16_t w0[2][8] = {{5, 0, 4, 3, 2, 1, 0, 0}, {7, 0, 6, 5, 4, 3, 2, 1}};
    static const int16_t w1[2][8] = {{0, 5, 1, 2, 3, 4, 0, 0}, {0, 7, 1, 2, 3, 4, 5, 6}};
    static const int16_t ends[3][8] = {{0, 0, 0, 0, 0, 0, 0, 255}, {0, 0, 0, 0, 0, 0, -127, 127}, {0}};
    static const int32_t shift[8] = {0, -3, -6, -9, -12, -15, -18, -21};
    int e0 = is_signed ? (int8_t)b[0] : b[0], e1 = is_signed ? (int8_t)b[1] : b[1];
    if (is_signed) { if (e0 < -127) e0 = -127; if (e1 < -127) e1 = -127; }
    int seven = e0 > e1;
    int16x8_t n = vmlaq_n_s16(vmulq_n_s16(vld1q_s16(w0[seven]), (int16_t)e0), vld1q_s16(w1[seven]), (int16_t)e1);
    // Rounded to nearest, away from zero for negative values: the size is divided, then the sign put back.
    // vqdmulh by 4682 is / 7 and by 6554 / 5, exact over the 0..1788 there is here.
    int16x8_t q = vqdmulhq_n_s16(vaddq_s16(vabsq_s16(n), vdupq_n_s16(seven ? 3 : 2)), seven ? 4682 : 6554);
    int16x8_t sign = vshrq_n_s16(n, 15);
    q = vaddq_s16(vsubq_s16(veorq_s16(q, sign), sign), vld1q_s16(ends[seven ? 2 : is_signed]));
    uint8x8_t pal = vmovn_u16(vreinterpretq_u16_s16(q));
    uint32x4_t lo = vdupq_n_u32((uint32_t)(b[2] | b[3] << 8 | b[4] << 16));
    uint32x4_t hi = vdupq_n_u32((uint32_t)(b[5] | b[6] << 8 | b[7] << 16));
    int32x4_t s0 = vld1q_s32(shift), s1 = vld1q_s32(shift + 4);
    uint16x8_t i0 = vcombine_u16(vmovn_u32(vshlq_u32(lo, s0)), vmovn_u32(vshlq_u32(lo, s1)));
    uint16x8_t i1 = vcombine_u16(vmovn_u32(vshlq_u32(hi, s0)), vmovn_u32(vshlq_u32(hi, s1)));
    uint8x16_t i = vandq_u8(vcombine_u8(vmovn_u16(i0), vmovn_u16(i1)), vdupq_n_u8(7));
    return vqtbl1q_u8(vcombine_u8(pal, pal), i);
}

// Bytes per decoded texel of `bc`: 4 (RGBA8) for BC1 to BC3, 1 for BC4, 2 for BC5; 0 if unknown.
static unsigned sp_bc_texel_size(unsigned bc) {
    return bc >= 130 && bc <= 135 ? 4 : bc == 140 || bc == 141 ? 1 : bc == 142 || bc == 143 ? 2 : 0;
}

// Decodes one block of `bc` (an MTLPixelFormat's raw value, sRGB or not) into four rows of texels, bpr
// apart. pack16: BC1 as 16-bit texels (sp_bc_pack16). A format this file doesn't decode writes nothing.
SP_BC_INLINE void sp_bc_decode_block(unsigned bc, int pack16, const uint8_t *b, uint8_t *out, size_t bpr) {
    switch (bc) {
    case 130: case 131: {  // BC1
        uint8x16_t pal = sp_bc_palette(b, 0);
        if (pack16) {
            pal = sp_bc_pack16(pal);
            for (int y = 0; y < 4; y += 2) {
                uint8x16_t two = sp_bc_rows16(pal, b + 4 + y);
                vst1_u8(out + y * bpr, vget_low_u8(two));
                vst1_u8(out + (y + 1) * bpr, vget_high_u8(two));
            }
        } else {
            for (int y = 0; y < 4; y++) vst1q_u8(out + y * bpr, sp_bc_row(pal, b[4 + y]));
        }
        return;
    }
    case 132: case 133: case 134: case 135: {  // BC2 (4-bit alpha) and BC3 (a BC4 channel of it)
        uint8x16_t pal = sp_bc_palette(b + 8, 1), alpha;
        if (bc <= 133) {
            uint8x8_t a = vld1_u8(b), l = vand_u8(a, vdup_n_u8(15)), h = vshr_n_u8(a, 4);
            alpha = vmulq_u8(vcombine_u8(vzip1_u8(l, h), vzip2_u8(l, h)), vdupq_n_u8(17));
        } else {
            alpha = sp_bc_channel(b, 0);
        }
        // Each row's alphas into every fourth byte; an index out of range (0xff and up) keeps the color's.
        uint32x4_t at = {0x00ffffff, 0x01ffffff, 0x02ffffff, 0x03ffffff};
        for (int y = 0; y < 4; y++, at = vaddq_u32(at, vdupq_n_u32(4u << 24)))
            vst1q_u8(out + y * bpr, vqtbx1q_u8(sp_bc_row(pal, b[12 + y]), alpha, vreinterpretq_u8_u32(at)));
        return;
    }
    case 140: case 141: {  // BC4
        uint8_t rows[16];
        vst1q_u8(rows, sp_bc_channel(b, bc == 141));
        for (int y = 0; y < 4; y++) memcpy(out + y * bpr, rows + y * 4, 4);
        return;
    }
    case 142: case 143: {  // BC5
        uint8x16_t r = sp_bc_channel(b, bc == 143), g = sp_bc_channel(b + 8, bc == 143);
        uint8x16_t top = vzip1q_u8(r, g), bottom = vzip2q_u8(r, g);
        vst1_u8(out, vget_low_u8(top));
        vst1_u8(out + bpr, vget_high_u8(top));
        vst1_u8(out + 2 * bpr, vget_low_u8(bottom));
        vst1_u8(out + 3 * bpr, vget_high_u8(bottom));
        return;
    }
    }
}

// Decodes a w x h x d region of BC blocks (rows src_bpr apart, slices src_bpi apart) into texels in
// dst (dst_bpr, dst_bpi). pack16 (BC1 only) makes 16-bit BGR5A1 texels, BC1's own precision plus its
// 1-bit alpha. Edge blocks are clipped to the region: nothing outside it is written.
static void sp_bc_decode_region(unsigned bc, int pack16, const uint8_t *src, size_t src_bpr, size_t src_bpi,
                                uint8_t *dst, size_t dst_bpr, size_t dst_bpi, size_t w, size_t h, size_t d) {
    unsigned block = bc == 130 || bc == 131 || bc == 140 || bc == 141 ? 8 : 16;
    size_t os = pack16 ? 2 : sp_bc_texel_size(bc);
    if (!os) return;
    for (size_t z = 0; z < d; z++)
        for (size_t y = 0; y < h; y += 4) {
            const uint8_t *s = src + z * src_bpi + y / 4 * src_bpr;
            uint8_t *o = dst + z * dst_bpi + y * dst_bpr;
            size_t rows = h - y < 4 ? h - y : 4, whole = rows == 4 ? w / 4 : 0;
            for (size_t x = 0; x < whole; x++, s += block, o += 4 * os) sp_bc_decode_block(bc, pack16, s, o, dst_bpr);
            for (size_t x = whole * 4; x < w; x += 4, s += block, o += 4 * os) {
                uint8_t texels[4 * 16];
                sp_bc_decode_block(bc, pack16, s, texels, 16);
                for (size_t r = 0; r < rows; r++) memcpy(o + r * dst_bpr, texels + r * 16, (w - x < 4 ? w - x : 4) * os);
            }
        }
}

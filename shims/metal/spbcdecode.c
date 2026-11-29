// BC1 to BC5 block decoding on the CPU, for GPUs without BC textures (spbc.m). Plain C, so a test
// can compare it against a GPU that decodes BC itself. Each decoder takes one block and writes its
// 4x4 texels row by row: RGBA8 for BC1 to BC3, one byte per texel for BC4 (an int8 for the signed
// variant), two for BC5. Rounding follows the D3D spec's reference (what the Mac's GPU returns too).
#include <stdint.h>
#include <string.h>

static inline uint16_t sp_bc_u16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }

// The color half of BC1 to BC3. `four` forces four-color mode, as BC2 and BC3 always use; BC1 picks
// three colors plus transparent black when its first endpoint isn't the larger.
static void sp_bc_color(const uint8_t *b, uint8_t out[16][4], int four) {
    uint16_t c0 = sp_bc_u16(b), c1 = sp_bc_u16(b + 2);
    uint8_t pal[4][4];
    const uint16_t c[2] = {c0, c1};
    for (int i = 0; i < 2; i++) {
        int r = c[i] >> 11 & 31, g = c[i] >> 5 & 63, bl = c[i] & 31;
        pal[i][0] = (uint8_t)(r << 3 | r >> 2);
        pal[i][1] = (uint8_t)(g << 2 | g >> 4);
        pal[i][2] = (uint8_t)(bl << 3 | bl >> 2);
        pal[i][3] = 255;
    }
    for (int k = 0; k < 3; k++) {
        if (four || c0 > c1) {
            pal[2][k] = (uint8_t)((2 * pal[0][k] + pal[1][k] + 1) / 3);
            pal[3][k] = (uint8_t)((pal[0][k] + 2 * pal[1][k] + 1) / 3);
        } else {
            pal[2][k] = (uint8_t)((pal[0][k] + pal[1][k] + 1) / 2);
            pal[3][k] = 0;
        }
    }
    pal[2][3] = 255;
    pal[3][3] = four || c0 > c1 ? 255 : 0;
    uint32_t idx = (uint32_t)b[4] | (uint32_t)b[5] << 8 | (uint32_t)b[6] << 16 | (uint32_t)b[7] << 24;
    for (int t = 0; t < 16; t++) memcpy(out[t], pal[idx >> (2 * t) & 3], 4);
}

// One BC4 channel (also BC3's alpha and each half of BC5): two endpoints and 3-bit indices. Signed
// endpoints are -127..127 (-128 reads as -127), unsigned 0..255; written to `out` with `stride`.
static void sp_bc_channel(const uint8_t *b, uint8_t *out, int stride, int is_signed) {
    int e0 = is_signed ? (int8_t)b[0] : b[0], e1 = is_signed ? (int8_t)b[1] : b[1];
    if (is_signed) { if (e0 < -127) e0 = -127; if (e1 < -127) e1 = -127; }
    int pal[8] = {e0, e1}, d = e0 > e1 ? 7 : 5;
    for (int n = 1; n < d; n++) {  // rounded to nearest, away from zero for negative (signed) values
        int num = (d - n) * e0 + n * e1;
        pal[n + 1] = num >= 0 ? (num + d / 2) / d : -((-num + d / 2) / d);
    }
    if (d == 5) {
        pal[6] = is_signed ? -127 : 0;
        pal[7] = is_signed ? 127 : 255;
    }
    uint64_t idx = 0;
    for (int i = 0; i < 6; i++) idx |= (uint64_t)b[2 + i] << (8 * i);
    for (int t = 0; t < 16; t++) out[t * stride] = (uint8_t)pal[idx >> (3 * t) & 7];
}

// Decodes one block of `bc` (an MTLPixelFormat's raw value, sRGB or not) into `out`: 16 texels of
// sp_bc_texel_size(bc) bytes. Returns 0 for a format this file doesn't decode.
static int sp_bc_decode_block(unsigned bc, const uint8_t *b, uint8_t *out) {
    uint8_t (*rgba)[4] = (uint8_t (*)[4])out;
    switch (bc) {
    case 130: case 131: sp_bc_color(b, rgba, 0); return 1;                                // BC1
    case 132: case 133:                                                                   // BC2
        sp_bc_color(b + 8, rgba, 1);
        for (int t = 0; t < 16; t++) rgba[t][3] = (uint8_t)((b[t / 2] >> (4 * (t & 1)) & 15) * 17);
        return 1;
    case 134: case 135: sp_bc_color(b + 8, rgba, 1); sp_bc_channel(b, out + 3, 4, 0); return 1;  // BC3
    case 140: sp_bc_channel(b, out, 1, 0); return 1;                                      // BC4 unorm
    case 141: sp_bc_channel(b, out, 1, 1); return 1;                                      // BC4 snorm
    case 142: sp_bc_channel(b, out, 2, 0); sp_bc_channel(b + 8, out + 1, 2, 0); return 1;  // BC5 unorm
    case 143: sp_bc_channel(b, out, 2, 1); sp_bc_channel(b + 8, out + 1, 2, 1); return 1;  // BC5 snorm
    default: return 0;
    }
}

// Bytes per decoded texel of `bc`: 4 (RGBA8) for BC1 to BC3, 1 for BC4, 2 for BC5; 0 if unknown.
static unsigned sp_bc_texel_size(unsigned bc) {
    return bc >= 130 && bc <= 135 ? 4 : bc == 140 || bc == 141 ? 1 : bc == 142 || bc == 143 ? 2 : 0;
}

// Decodes a w x h x d region of BC blocks (rows src_bpr apart, slices src_bpi apart) into texels in
// dst (dst_bpr, dst_bpi). pack16 packs each RGBA8 texel to 16 bits, 5 bits each for blue, green, and
// red from the lowest bit up and 1 for alpha (MTLPixelFormatBGR5A1Unorm), BC1's own precision plus
// its 1-bit alpha. Edge blocks are clipped to the region.
static void sp_bc_decode_region(unsigned bc, int pack16, const uint8_t *src, size_t src_bpr, size_t src_bpi,
                                uint8_t *dst, size_t dst_bpr, size_t dst_bpi, size_t w, size_t h, size_t d) {
    unsigned ts = sp_bc_texel_size(bc), block = bc == 130 || bc == 131 || bc == 140 || bc == 141 ? 8 : 16;
    unsigned os = pack16 ? 2 : ts;
    uint8_t texels[16 * 4];
    for (size_t z = 0; z < d; z++)
        for (size_t by = 0; by < (h + 3) / 4; by++)
            for (size_t bx = 0; bx < (w + 3) / 4; bx++) {
                sp_bc_decode_block(bc, src + z * src_bpi + by * src_bpr + bx * block, texels);
                for (size_t y = 0; y < 4 && by * 4 + y < h; y++)
                    for (size_t x = 0; x < 4 && bx * 4 + x < w; x++) {
                        const uint8_t *t = texels + (y * 4 + x) * ts;
                        uint8_t *o = dst + z * dst_bpi + (by * 4 + y) * dst_bpr + (bx * 4 + x) * os;
                        if (pack16) {
                            uint16_t v = (uint16_t)((t[2] * 31 + 127) / 255 | (t[1] * 31 + 127) / 255 << 5 |
                                                    (t[0] * 31 + 127) / 255 << 10 | (t[3] >= 128) << 15);
                            memcpy(o, &v, 2);
                        } else {
                            memcpy(o, t, ts);
                        }
                    }
            }
}

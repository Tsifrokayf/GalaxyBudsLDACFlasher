/*
 * ldac_dec.c — Compact, zero-BSS, single-precision Cortex-M55 LDAC decoder.
 * Supports 44.1/48/88.2/96 kHz, Mono/Dual-Channel/Stereo, 24-bit & 16-bit PCM output.
 * Derived from MIT-licensed libldacdec (https://github.com/dyaa/libldacdec).
 */
#include "ldac_dec.h"
#include "ldac_tables.h"

#include <stddef.h>

#ifdef LDAC_FW_BUILD
/* Use firmware's memset in freestanding build so clang never emits libc calls */
extern void *fw_memset(void *s, int c, uint32_t n);
#define DEC_MEMSET(p, v, n) fw_memset((p), (v), (uint32_t)(n))
#else
#include <string.h>
#define DEC_MEMSET(p, v, n) memset((p), (v), (size_t)(n))
#endif

#define LDAC_SYNCWORD   0xAAu
#define LDAC_MINIDWL1   1
#define LDAC_MAXIDWL1   15

/* ============================ ROM Tables ============================ */

static const uint8_t sfcwgt_tbl[8][LDAC_MAX_QUS] = {
    { 1,0,0,1,1,1,2,2,2,2,2,2,3,3,3,3,3,3,3,3,3,3,3,4,4,5,5,6,6,7,7,8,8,8 },
    { 0,1,1,2,3,4,4,4,4,5,6,6,6,6,6,7,7,7,7,7,7,7,8,8,8,9,10,10,11,11,12,12,12,12 },
    { 0,1,1,2,3,3,3,3,3,4,4,5,5,5,5,5,5,5,5,5,5,5,6,6,6,7,8,9,9,10,10,11,11,11 },
    { 0,1,3,4,5,5,6,6,6,6,7,7,7,7,7,7,7,7,7,7,7,7,7,8,8,8,8,9,9,9,10,10,10,10 },
    { 0,1,3,4,5,5,6,7,7,8,8,9,9,10,10,10,10,11,11,11,11,11,11,12,12,12,12,12,12,13,13,13,13,13 },
    { 1,0,1,2,2,3,3,4,4,5,6,7,7,8,8,8,9,9,9,9,9,10,10,10,10,10,10,10,11,11,11,11,11,11 },
    { 0,0,1,1,2,2,2,2,2,3,3,3,3,4,4,4,4,4,4,4,4,4,4,5,5,6,7,7,7,8,9,9,9,9 },
    { 0,0,1,2,3,4,4,5,5,6,7,7,8,8,8,8,9,9,9,9,9,10,10,10,10,11,11,11,11,12,12,12,12,12 },
};

static const uint8_t nqus_tbl[17] = {
    0, 4, 8, 10, 12, 14, 16, 18, 20, 22, 24, 25, 26, 28, 30, 32, 34
};

static const uint8_t wl_tbl[16] = {
    0, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16
};

static const uint8_t nsps_tbl[LDAC_MAX_QUS] = {
    2,2,2,2,2,2,2,2,
    4,4,4,4, 4,4,4,4, 4,4,4,4,
    8,8, 8,8,
    16,16, 16,16, 16,16, 16,16, 16,16
};

static const uint16_t isp_tbl[LDAC_MAX_QUS + 1] = {
    0,2,4,6,8,10,12,14,
    16,20,24,28, 32,36,40,44, 48,52,56,60,
    64,72, 80,88,
    96,112, 128,144, 160,176, 192,208, 224,240, 256
};

static const uint8_t dec2d_tbl[8] = { 0, 1, 2, 4, 6, 8, 9, 10 };

static const uint8_t dec4d_tbl[81] = {
     0,  1,  2,  4,  5,  6,  8,  9, 10,
    16, 17, 18, 20, 21, 22, 24, 25, 26,
    32, 33, 34, 36, 37, 38, 40, 41, 42,
    64, 65, 66, 68, 69, 70, 72, 73, 74,
    80, 81, 82, 84, 85, 86, 88, 89, 90,
    96, 97, 98,100,101,102,104,105,106,
   128,129,130,132,133,134,136,137,138,
   144,145,146,148,149,150,152,153,154,
   160,161,162,164,165,166,168,169,170
};

static const float quant_step[16] = {
    2.00000000e+00f, 6.66666687e-01f, 2.85714298e-01f, 1.33333340e-01f,
    6.45161271e-02f, 3.17460336e-02f, 1.57480314e-02f, 7.84313772e-03f,
    3.91389430e-03f, 1.95503421e-03f, 9.77039570e-04f, 4.88400488e-04f,
    2.44170427e-04f, 1.22077763e-04f, 6.10370189e-05f, 3.05180438e-05f
};

static const float quant_fine_step[16] = {
    3.05180438e-05f, 1.01726814e-05f, 4.35972054e-06f, 2.03453625e-06f,
    9.84453026e-07f, 4.84413394e-07f, 2.40299557e-07f, 1.19678603e-07f,
    5.97221992e-08f, 2.98319099e-08f, 1.49086682e-08f, 7.45251375e-09f,
    3.72580195e-09f, 1.86278727e-09f, 9.31365209e-10f, 4.65675498e-10f
};

static const float spectrum_scale[32] = {
    3.0517578125e-5f, 6.1035156250e-5f, 1.2207031250e-4f, 2.4414062500e-4f,
    4.8828125000e-4f, 9.7656250000e-4f, 1.9531250000e-3f, 3.9062500000e-3f,
    7.8125000000e-3f, 1.5625000000e-2f, 3.1250000000e-2f, 6.2500000000e-2f,
    1.2500000000e-1f, 2.5000000000e-1f, 5.0000000000e-1f, 1.0000000000e+0f,
    2.0000000000e+0f, 4.0000000000e+0f, 8.0000000000e+0f, 1.6000000000e+1f,
    3.2000000000e+1f, 6.4000000000e+1f, 1.2800000000e+2f, 2.5600000000e+2f,
    5.1200000000e+2f, 1.0240000000e+3f, 2.0480000000e+3f, 4.0960000000e+3f,
    8.1920000000e+3f, 1.6384000000e+4f, 3.2768000000e+4f, 6.5536000000e+4f
};

/* gradientCurves[50][50] is embedded directly in ldac_tables.h as static const ROM */

typedef struct {
    const uint8_t *bits;
    const uint8_t *lkp;
    uint8_t        val_bits;
    uint8_t        max_bits;
} huff_desc_t;

static const huff_desc_t huff_u[7] = {
    { 0, 0, 0, 0 },
    { 0, 0, 0, 0 },
    { 0, 0, 0, 0 },
    { ldac_huff_a3_bits, ldac_huff_a3_lkp, 3, 6 },
    { ldac_huff_a4_bits, ldac_huff_a4_lkp, 4, 8 },
    { ldac_huff_a5_bits, ldac_huff_a5_lkp, 5, 8 },
    { ldac_huff_a6_bits, ldac_huff_a6_lkp, 6, 8 },
};

static const huff_desc_t huff_s[6] = {
    { 0, 0, 0, 0 },
    { 0, 0, 0, 0 },
    { ldac_huff_b2_bits, ldac_huff_b2_lkp, 2, 2 },
    { ldac_huff_b3_bits, ldac_huff_b3_lkp, 3, 6 },
    { ldac_huff_b4_bits, ldac_huff_b4_lkp, 4, 8 },
    { ldac_huff_b5_bits, ldac_huff_b5_lkp, 5, 8 },
};

/* ============================ Bounds-Checked Bit Reader ============================ */

typedef struct {
    const uint8_t *buf;
    uint32_t       bit_pos;
    uint32_t       bit_end;
    uint8_t        err;
} br_t;

static inline uint8_t br_byte(const br_t *br, uint32_t idx) {
    return (idx < ((br->bit_end + 7u) >> 3)) ? br->buf[idx] : 0u;
}

static inline uint32_t br_peek(const br_t *br, uint32_t n) {
    if (n == 0u) return 0u;
    uint32_t bi = br->bit_pos >> 3;
    uint32_t bt = br->bit_pos & 7u;
    uint32_t w = ((uint32_t)br_byte(br, bi) << 24)
               | ((uint32_t)br_byte(br, bi + 1u) << 16)
               | ((uint32_t)br_byte(br, bi + 2u) << 8)
               | ((uint32_t)br_byte(br, bi + 3u));
    return (w << bt) >> (32u - n);
}

static inline uint32_t br_read(br_t *br, uint32_t n) {
    if (n == 0u) return 0u;
    if (br->bit_pos + n > br->bit_end) {
        br->err = 1;
        return 0u;
    }
    uint32_t v = br_peek(br, n);
    br->bit_pos += n;
    return v;
}

static inline int32_t sign_ext32(uint32_t v, uint32_t bits) {
    uint32_t sh = 32u - bits;
    return ((int32_t)(v << sh)) >> sh;
}

static inline int32_t br_read_s(br_t *br, uint32_t n) {
    if (n == 0u) return 0;
    return sign_ext32(br_read(br, n), n);
}

static inline int32_t br_read_huff(const huff_desc_t *h, br_t *br) {
    uint32_t code = br_peek(br, h->max_bits);
    uint8_t sym = h->lkp[code];
    uint8_t bl = h->bits[sym];
    if (bl == 0u || br->bit_pos + bl > br->bit_end) {
        br->err = 1;
        return 0;
    }
    br->bit_pos += bl;
    return sign_ext32((uint32_t)sym, h->val_bits);
}

static inline void br_align8(br_t *br) {
    br->bit_pos = (br->bit_pos + 7u) & ~7u;
}

/* ============================ IMDCT (Single-Precision FPv5-SP) ============================ */

static void run_imdct(ldac_dec_state_t *st, int ch_idx, const float *input, float *output) {
    const int bits = st->frame_samples_power; /* 7 or 8 */
    const int size = 1 << bits;               /* 128 or 256 */
    const int half = size >> 1;
    const int last = size - 1;

    float *dct_tmp = st->buf0.f;
    float *dct_out = st->buf1.f;
    const float *sin_tbl = &ldac_sin_packed[(1u << bits) - 1u];
    const float *cos_tbl = &ldac_cos_packed[(1u << bits) - 1u];

    for (int i = 0; i < half; i++) {
        int i2 = i << 1;
        float a = input[i2];
        float b = input[last - i2];
        float s = sin_tbl[i];
        float c = cos_tbl[i];
        dct_tmp[i2]     = a * c + b * s;
        dct_tmp[i2 + 1] = a * s - b * c;
    }

    const int stages = bits - 1;
    for (int stage = 0; stage < stages; stage++) {
        int blk_cnt = 1 << stage;
        int blk_bits = stages - stage;
        int blk_half_bits = blk_bits - 1;
        int blk_sz = 1 << blk_bits;
        int blk_half = 1 << blk_half_bits;
        sin_tbl = &ldac_sin_packed[(1u << blk_half_bits) - 1u];
        cos_tbl = &ldac_cos_packed[(1u << blk_half_bits) - 1u];

        for (int blk = 0; blk < blk_cnt; blk++) {
            int base = (blk * blk_sz) << 1;
            for (int i = 0; i < blk_half; i++) {
                int fp = base + (i << 1);
                int bp = fp + blk_sz;
                float f0 = dct_tmp[fp];
                float f1 = dct_tmp[fp + 1];
                float b0 = dct_tmp[bp];
                float b1 = dct_tmp[bp + 1];
                float a = f0 - b0;
                float b = f1 - b1;
                float s = sin_tbl[i];
                float c = cos_tbl[i];
                dct_tmp[fp]     = f0 + b0;
                dct_tmp[fp + 1] = f1 + b1;
                dct_tmp[bp]     = a * c + b * s;
                dct_tmp[bp + 1] = a * s - b * c;
            }
        }
    }

    const uint8_t *shuf = (bits == 8) ? ldac_shuffle_256 : ldac_shuffle_128;
    for (int i = 0; i < size; i++) {
        dct_out[i] = dct_tmp[shuf[i]];
    }

    const float *win = (bits == 8) ? ldac_imdct_win256 : ldac_imdct_win128;
    float *prev = st->overlap[ch_idx];

    for (int i = 0; i < half; i++) {
        float w_lo  = win[i];
        float w_hi  = win[i + half];
        float d_hi  = dct_out[i + half];
        float d_rev = dct_out[last - i];
        output[i]        =  w_lo * d_hi + prev[i];
        output[i + half] = -w_hi * d_rev - prev[i + half];
        prev[i]          = -win[last - i]     * dct_out[half - 1 - i];
        prev[i + half]   =  win[half - 1 - i] * dct_out[i];
    }
}

/* ============================ Per-Block / Per-Channel Decode ============================ */

static int decode_block_header(ldac_dec_state_t *st, br_t *br) {
    uint32_t nb = br_read(br, 4) + 2u;
    if (nb > 16u) return -1;
    (void)br_read(br, 1); /* flag bit */
    st->nbr_bands = (uint8_t)nb;
    uint32_t qus = nqus_tbl[nb];
    st->qu_count = (uint8_t)qus;

    uint32_t gm = br_read(br, 2);
    st->grad_mode = (uint8_t)gm;
    if (gm == 0u) {
        st->grad_start_unit = (uint8_t)br_read(br, 6);
        st->grad_end_unit   = (uint8_t)(br_read(br, 6) + 1u);
        st->grad_start_val  = (uint8_t)br_read(br, 5);
        st->grad_end_val    = (uint8_t)br_read(br, 5);
    } else {
        st->grad_start_unit = (uint8_t)br_read(br, 5);
        st->grad_end_unit   = 26u;
        st->grad_start_val  = (uint8_t)br_read(br, 5);
        st->grad_end_val    = 31u;
    }
    st->grad_boundary = (uint8_t)br_read(br, 5);
    if (br->err) return -1;

    if (st->grad_end_unit > LDAC_MAX_QUS) st->grad_end_unit = LDAC_MAX_QUS;
    if (st->grad_start_unit > st->grad_end_unit) return -1;
    if (st->grad_boundary > qus) st->grad_boundary = (uint8_t)qus;

    DEC_MEMSET(st->gradient, 0, sizeof(st->gradient));
    int end_u = st->grad_end_unit;
    int start_u = st->grad_start_unit;
    int sv = st->grad_start_val;
    int ev = st->grad_end_val;

    for (int i = 0; i < end_u; i++) st->gradient[i] = (int8_t)(-sv);
    for (int i = end_u; i < (int)qus; i++) st->gradient[i] = (int8_t)(-ev);

    int uc = end_u - start_u;
    int vc = ev - sv;
    if (uc > 0 && uc <= 50 && vc != 0) {
        const uint8_t *curve = gradientCurves[uc - 1];
        for (int i = start_u; i < end_u; i++) {
            int delta = ((curve[i - start_u] * (vc - 1)) >> 8) + 1;
            st->gradient[i] = (int8_t)(st->gradient[i] - delta);
        }
    }
    return 0;
}

static int decode_channel(
    ldac_dec_state_t *st,
    br_t             *br,
    int               out_ch_idx,  /* 0 or 1 (which overlap[] history to use) */
    int               is_stereo_r, /* 1 only for second channel inside a STEREO block */
    float            *pcm_out
) {
    const int qus = st->qu_count;
    int8_t *sf = is_stereo_r ? st->sf_cur : st->sf_ch0;

    /* 1. Scale factors */
    uint32_t sf_mode = br_read(br, 1);
    if (sf_mode == 0u) {
        uint32_t bl = br_read(br, 2) + 3u;
        int32_t off = (int32_t)br_read(br, 5);
        uint32_t wt = br_read(br, 3);
        const uint8_t *wtbl = sfcwgt_tbl[wt];
        const huff_desc_t *cb = &huff_u[bl];
        uint32_t mask = (1u << bl) - 1u;
        int32_t cur = (int32_t)br_read(br, bl);
        for (int i = 1; i < qus; i++) {
            int32_t diff = br_read_huff(cb, br);
            sf[i - 1] = (int8_t)(cur + off - (int32_t)wtbl[i - 1]);
            cur = (int32_t)(((uint32_t)(cur + diff)) & mask);
        }
        sf[qus - 1] = (int8_t)(cur + off - (int32_t)wtbl[qus - 1]);
    } else if (!is_stereo_r) {
        uint32_t bl = br_read(br, 2) + 2u;
        if (bl > 4u) {
            for (int i = 0; i < qus; i++) {
                sf[i] = (int8_t)br_read(br, 5);
            }
        } else {
            int32_t off = (int32_t)br_read(br, 5);
            uint32_t wt = br_read(br, 3);
            const uint8_t *wtbl = sfcwgt_tbl[wt];
            for (int i = 0; i < qus; i++) {
                sf[i] = (int8_t)((int32_t)br_read(br, bl) - (int32_t)wtbl[i] + off);
            }
        }
    } else {
        uint32_t bl = br_read(br, 2) + 2u;
        const huff_desc_t *cb = &huff_s[bl];
        for (int i = 0; i < qus; i++) {
            int32_t diff = br_read_huff(cb, br);
            sf[i] = (int8_t)(st->sf_ch0[i] + diff);
        }
    }
    if (br->err) return -1;

    /* 2. Precision mask + bit allocation */
    DEC_MEMSET(st->prec_mask, 0, sizeof(st->prec_mask));
    for (int i = 1; i < qus; i++) {
        int d = (int)sf[i] - (int)sf[i - 1];
        if (d > 1) {
            int add = d - 1;
            if (add > 5) add = 5;
            st->prec_mask[i] = (uint8_t)(st->prec_mask[i] + add);
        } else if (d < -1) {
            int add = -d - 1;
            if (add > 5) add = 5;
            st->prec_mask[i - 1] = (uint8_t)(st->prec_mask[i - 1] + add);
        }
    }

    const uint8_t gm = st->grad_mode;
    for (int i = 0; i < qus; i++) {
        int p = (int)sf[i] + (int)st->gradient[i];
        if (gm != 0u) {
            p += (int)st->prec_mask[i];
            if (p > 0) {
                if (gm == 1u)      p >>= 1;
                else if (gm == 2u) p = (p * 3) >> 3;
                else               p >>= 2;
            }
        }
        if (p < LDAC_MINIDWL1) p = LDAC_MINIDWL1;
        st->prec[i] = (uint8_t)p;
    }
    for (int i = 0; i < (int)st->grad_boundary; i++) {
        st->prec[i]++;
    }
    for (int i = 0; i < qus; i++) {
        if (st->prec[i] > LDAC_MAXIDWL1) {
            uint8_t pf = (uint8_t)(st->prec[i] - LDAC_MAXIDWL1);
            if (pf > 15u) pf = 15u;
            st->prec_fine[i] = pf;
            st->prec[i] = LDAC_MAXIDWL1;
        } else {
            st->prec_fine[i] = 0u;
        }
    }

    /* 3. Coarse spectrum into buf0.q */
    int32_t *qspec = st->buf0.q;
    for (int i = 0; i < qus; i++) {
        int sb0 = isp_tbl[i];
        int sb1 = isp_tbl[i + 1];
        int nsps = nsps_tbl[i];
        uint8_t pr = st->prec[i];
        if (pr == 1u) {
            int idx = sb0;
            if (nsps == 2) {
                uint32_t v = dec2d_tbl[br_read(br, 3)];
                qspec[idx]     = (int32_t)((v >> 2) & 3u) - 1;
                qspec[idx + 1] = (int32_t)(v & 3u) - 1;
            } else {
                for (int j = 0; j < (nsps >> 2); j++, idx += 4) {
                    uint32_t raw = br_read(br, 7);
                    uint32_t v = (raw < 81u) ? dec4d_tbl[raw] : 0u;
                    qspec[idx]     = (int32_t)((v >> 6) & 3u) - 1;
                    qspec[idx + 1] = (int32_t)((v >> 4) & 3u) - 1;
                    qspec[idx + 2] = (int32_t)((v >> 2) & 3u) - 1;
                    qspec[idx + 3] = (int32_t)(v & 3u) - 1;
                }
            }
        } else {
            uint32_t wl = wl_tbl[pr];
            for (int j = sb0; j < sb1; j++) {
                qspec[j] = br_read_s(br, wl);
            }
        }
    }

    /* 4. Fine spectrum into buf1.q */
    int32_t *qfine = st->buf1.q;
    for (int i = 0; i < qus; i++) {
        uint8_t pf = st->prec_fine[i];
        int sb0 = isp_tbl[i];
        int sb1 = isp_tbl[i + 1];
        if (pf > 0u) {
            uint32_t wl = wl_tbl[pf];
            for (int j = sb0; j < sb1; j++) {
                qfine[j] = br_read_s(br, wl);
            }
        } else {
            for (int j = sb0; j < sb1; j++) {
                qfine[j] = 0;
            }
        }
    }
    if (br->err) return -1;

    /* 5. Dequantize + scale into buf2 (spectra[256]) */
    float *spec = st->buf2;
    DEC_MEMSET(spec, 0, sizeof(st->buf2));
    for (int i = 0; i < qus; i++) {
        int sb0 = isp_tbl[i];
        int sb1 = isp_tbl[i + 1];
        uint8_t pr = st->prec[i];
        float s0 = quant_step[pr];
        float s1 = quant_fine_step[pr];
        int sf_val = sf[i];
        float sc = (sf_val > 0) ? spectrum_scale[(sf_val < 31) ? sf_val : 31] : 1.0f;
        for (int j = sb0; j < sb1; j++) {
            float v = (float)qspec[j] * s0 + (float)qfine[j] * s1;
            if (sf_val > 0) v *= sc;
            spec[j] = v;
        }
    }

    /* 6. IMDCT (note: Dct4 consumes spec into buf0.f before writing pcm_out, so pcm_out may alias buf2!) */
    run_imdct(st, out_ch_idx, spec, pcm_out);
    return 0;
}

static inline int32_t round_clamp24(float x) {
    float s = x * 256.0f;
    int32_t v = (int32_t)(s >= 0.0f ? (s + 0.5f) : (s - 0.5f));
    if (v >  8388607) v =  8388607;
    if (v < -8388608) v = -8388608;
    return v;
}

static inline int16_t round_clamp16(float x) {
    int32_t v = (int32_t)(x >= 0.0f ? (x + 0.5f) : (x - 0.5f));
    if (v >  32767) v =  32767;
    if (v < -32768) v = -32768;
    return (int16_t)v;
}

int ldac_dec_decode(
    ldac_dec_state_t *st,
    const uint8_t    *in,
    uint32_t          in_len,
    int32_t          *pcm32,
    int16_t          *pcm16,
    int              *bytes_used
) {
    if (!st || !in || in_len < 4u) return -1;

    br_t br;
    br.buf     = in;
    br.bit_pos = 0;
    br.bit_end = in_len << 3;
    br.err     = 0;

    if (br_read(&br, 8) != LDAC_SYNCWORD) return -1;

    uint32_t sr_id  = br_read(&br, 3);
    uint32_t ch_cfg = br_read(&br, 2);
    uint32_t flen   = br_read(&br, 9) + 1u;
    uint32_t fstat  = br_read(&br, 2);

    if (br.err || sr_id >= 4u || ch_cfg >= 3u) return -1;
    uint32_t total_bytes = flen + 3u;
    if (total_bytes > in_len) return -1;
    /* Restrict bit reader strictly to this frame */
    br.bit_end = total_bytes << 3;

    uint8_t pwr = (sr_id >= 2u) ? 8u : 7u;
    uint16_t nsamp = (uint16_t)(1u << pwr);

    st->sample_rate_id      = (uint8_t)sr_id;
    st->channel_config_id   = (uint8_t)ch_cfg;
    st->channel_count       = (ch_cfg == 0u) ? 1u : 2u;
    st->frame_samples_power = pwr;
    st->frame_samples       = nsamp;
    st->frame_length        = (uint16_t)flen;
    st->frame_status        = (uint8_t)fstat;

    float *pcm_l = st->buf3;
    float *pcm_r = st->buf2; /* aliases spectra AFTER ch1 Dct4 reads it */

    if (ch_cfg == 2u) {
        /* STEREO: 1 block, 2 channels (ch0 -> buf3, ch1 -> buf2) */
        if (decode_block_header(st, &br) != 0) return -1;
        if (decode_channel(st, &br, 0, 0, pcm_l) != 0) return -1;
        if (decode_channel(st, &br, 1, 1, pcm_r) != 0) return -1;
        br_align8(&br);
    } else if (ch_cfg == 1u) {
        /* DUAL_CHANNEL: 2 independent mono blocks (block0 -> ch0, block1 -> ch1) */
        if (decode_block_header(st, &br) != 0) return -1;
        if (decode_channel(st, &br, 0, 0, pcm_l) != 0) return -1;
        br_align8(&br);
        if (decode_block_header(st, &br) != 0) return -1;
        if (decode_channel(st, &br, 1, 0, pcm_r) != 0) return -1;
        br_align8(&br);
    } else {
        /* MONO: 1 block, 1 channel (duplicate L -> R) */
        if (decode_block_header(st, &br) != 0) return -1;
        if (decode_channel(st, &br, 0, 0, pcm_l) != 0) return -1;
        br_align8(&br);
        pcm_r = pcm_l;
    }

    if (pcm32) {
        for (int i = 0; i < (int)nsamp; i++) {
            pcm32[i * 2]     = round_clamp24(pcm_l[i]);
            pcm32[i * 2 + 1] = round_clamp24(pcm_r[i]);
        }
    } else if (pcm16) {
        for (int i = 0; i < (int)nsamp; i++) {
            pcm16[i * 2]     = round_clamp16(pcm_l[i]);
            pcm16[i * 2 + 1] = round_clamp16(pcm_r[i]);
        }
    }

    if (bytes_used) *bytes_used = (int)total_bytes;
    return (int)nsamp;
}

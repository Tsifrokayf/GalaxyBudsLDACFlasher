/*
 * ldac_dec.h — Compact, zero-BSS, single-precision FPv5-SP LDAC decoder for BES Cortex-M55.
 * Derived from MIT-licensed libldacdec (https://github.com/dyaa/libldacdec).
 */
#ifndef LDAC_DEC_H
#define LDAC_DEC_H

#include <stdint.h>

#define LDAC_MAX_QUS           34
#define LDAC_MAX_FRAME_SAMPLES 256

/*
 * State struct (~6.3 KB = 0x18e0 bytes) allocated inside the BES A2DP heap.
 * CRITICAL INVARIANT: `overlap[2][256]` MUST sit at byte offset 0x000 (size 0x800)
 * so packet-loss recovery can clear IMDCT overlap history via memset(st, 0, 0x800).
 */
typedef struct {
    /* +0x000..+0x7ff (2048 B): persistent IMDCT overlap-add history for L/R */
    float overlap[2][LDAC_MAX_FRAME_SAMPLES];

    /* +0x800: per-frame parsed header metadata */
    uint8_t  sample_rate_id;
    uint8_t  channel_config_id;
    uint8_t  channel_count;
    uint8_t  frame_samples_power;
    uint16_t frame_samples;
    uint16_t frame_length;
    uint8_t  frame_status;
    uint8_t  nbr_bands;
    uint8_t  qu_count;
    uint8_t  grad_mode;
    uint8_t  grad_start_unit;
    uint8_t  grad_end_unit;
    uint8_t  grad_start_val;
    uint8_t  grad_end_val;
    uint8_t  grad_boundary;
    uint8_t  _pad[3];

    /* +0x814: per-frame compact integer tables (all fit in 1 byte each!) */
    int8_t   gradient[LDAC_MAX_QUS];        /* 34 B */
    int8_t   sf_ch0[LDAC_MAX_QUS];          /* 34 B (kept across ch0->ch1 for STEREO diff mode!) */
    int8_t   sf_cur[LDAC_MAX_QUS];          /* 34 B */
    uint8_t  prec_mask[LDAC_MAX_QUS];       /* 34 B */
    uint8_t  prec[LDAC_MAX_QUS];            /* 34 B */
    uint8_t  prec_fine[LDAC_MAX_QUS];       /* 34 B */
    uint8_t  _pad2[4];                      /* align to 4 */

    /*
     * +0x8e4: 4 x 1024-byte shared per-frame DSP work buffers (4096 B total):
     *   buf0: quantizedSpectra[256] (int32)  <-> dct_tmp[256] (float)
     *   buf1: quantizedFine[256]    (int32)  <-> dct_out[256] (float)
     *   buf2: spectra[256]          (float)  <-> pcm_ch1[256] (float, written after Dct4 reads spectra!)
     *   buf3: pcm_ch0[256]          (float)
     */
    union {
        int32_t q[LDAC_MAX_FRAME_SAMPLES];
        float   f[LDAC_MAX_FRAME_SAMPLES];
    } buf0;
    union {
        int32_t q[LDAC_MAX_FRAME_SAMPLES];
        float   f[LDAC_MAX_FRAME_SAMPLES];
    } buf1;
    float buf2[LDAC_MAX_FRAME_SAMPLES];
    float buf3[LDAC_MAX_FRAME_SAMPLES];
} ldac_dec_state_t;

/*
 * Decode one LDAC frame from `in[0..in_len-1]`.
 * Exactly one of `pcm32` (interleaved stereo 24-bit signed in int32_t, [-8388608..+8388607])
 * or `pcm16` (interleaved stereo 16-bit signed in int16_t) should be non-NULL.
 * Returns decoded samples per channel (128 or 256) on success, or negative on error.
 */
int ldac_dec_decode(
    ldac_dec_state_t *st,
    const uint8_t    *in,
    uint32_t          in_len,
    int32_t          *pcm32,
    int16_t          *pcm16,
    int              *bytes_used
);

#endif /* LDAC_DEC_H */

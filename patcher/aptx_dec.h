/*
 * aptx_dec.h — Freestanding aptX Classic (16-bit) & aptX HD (24-bit) Decoder
 * for Cortex-M55 BES SoCs. Zero .data, zero .bss, zero heap allocation.
 *
 * Algorithm & tables derived from open-source aptX specification (libopenaptx / FFmpeg).
 */
#ifndef APTX_DEC_H
#define APTX_DEC_H

#include <stdint.h>
#include <stddef.h>

#define APTX_NB_CHANNELS 2
#define APTX_NB_SUBBANDS 4
#define APTX_NB_FILTERS  2
#define APTX_FILTER_TAPS 16

typedef struct {
    int32_t buffer[2 * APTX_FILTER_TAPS];
    uint8_t pos;
    uint8_t _pad[3];
} aptx_filter_signal_t;

typedef struct {
    aptx_filter_signal_t outer_filter_signal[APTX_NB_FILTERS];
    aptx_filter_signal_t inner_filter_signal[APTX_NB_FILTERS][APTX_NB_FILTERS];
} aptx_qmf_t;

typedef struct {
    int32_t quantization_factor;
    int32_t factor_select;
    int32_t reconstructed_difference;
} aptx_inv_quant_t;

typedef struct {
    int32_t prev_sign[2];
    int32_t s_weight[2];
    int32_t d_weight[24];
    int32_t pos;
    int32_t reconstructed_differences[48];
    int32_t previous_reconstructed_sample;
    int32_t predicted_difference;
    int32_t predicted_sample;
} aptx_pred_t;

typedef struct {
    int32_t codeword_history;
    int32_t dither_parity;
    int32_t dither[APTX_NB_SUBBANDS];
    int32_t quantized_sample[APTX_NB_SUBBANDS];
    aptx_qmf_t       qmf;
    aptx_inv_quant_t inv_quant[APTX_NB_SUBBANDS];
    aptx_pred_t      pred[APTX_NB_SUBBANDS];
} aptx_channel_t;

typedef struct {
    aptx_channel_t channels[APTX_NB_CHANNELS];
    uint8_t hd;       /* 0 = aptX Classic (4 B/cw), 1 = aptX HD (6 B/cw) */
    uint8_t sync_idx;
    uint8_t _pad[2];
} aptx_dec_state_t;

/* Reset decoder state (zeroes state and initializes predictor signs). */
void aptx_dec_init(aptx_dec_state_t *st, uint8_t is_hd);

/*
 * Decode `n_cw` codewords (4 B each for aptX Classic, 6 B each for aptX HD),
 * producing `n_cw * 4` stereo samples into EITHER:
 *   - pcm32 (signed 24-bit right-aligned in int32_t, interleaved L,R) if non-NULL
 *   - pcm16 (signed 16-bit, interleaved L,R) if pcm32 == NULL and pcm16 != NULL
 * Returns number of stereo samples produced (`n_cw * 4`).
 */
uint32_t aptx_dec_decode_cws(
    aptx_dec_state_t *st,
    const uint8_t    *in,
    uint32_t          n_cw,
    int32_t          *pcm32,
    int16_t          *pcm16
);

#endif /* APTX_DEC_H */

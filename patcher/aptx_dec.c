/*
 * aptx_dec.c — Freestanding aptX Classic & aptX HD Decoder (decoder-only)
 * for Cortex-M55 BES SoCs. Zero .data, zero .bss, zero stdlib calls.
 *
 * Supports conditional compilation:
 *   -DAPTX_ENABLE_CLASSIC  (default 1)
 *   -DAPTX_ENABLE_HD       (default 1)
 * so unused quantization tables are automatically omitted if only one variant is selected.
 */
#include "aptx_dec.h"

#ifndef APTX_ENABLE_CLASSIC
#define APTX_ENABLE_CLASSIC 1
#endif
#ifndef APTX_ENABLE_HD
#define APTX_ENABLE_HD 1
#endif

#define DIFFSIGN(x, y) (((x) > (y)) - ((x) < (y)))

static inline int32_t clip_intp2(int32_t a, unsigned p) {
    if (((uint32_t)a + ((uint32_t)1 << p)) & ~(((uint32_t)2 << p) - 1))
        return (a >> 31) ^ ((1 << p) - 1);
    return a;
}

static inline int32_t clip_range(int32_t a, int32_t amin, int32_t amax) {
    if (a < amin) return amin;
    if (a > amax) return amax;
    return a;
}

static inline int32_t sign_extend(int32_t val, unsigned bits) {
    const unsigned shift = 32u - bits;
    return (int32_t)((uint32_t)val << shift) >> shift;
}

static inline int32_t rshift32(int32_t value, unsigned shift) {
    const int32_t rounding = (int32_t)1 << (shift - 1u);
    const int32_t mask     = ((int32_t)1 << (shift + 1u)) - 1;
    return ((value + rounding) >> shift) - ((value & mask) == rounding);
}

static inline int64_t rshift64(int64_t value, unsigned shift) {
    const int64_t rounding = (int64_t)1 << (shift - 1u);
    const int64_t mask     = ((int64_t)1 << (shift + 1u)) - 1;
    return ((value + rounding) >> shift) - ((value & mask) == rounding);
}

static inline int32_t rshift64_clip24(int64_t value, unsigned shift) {
    return clip_intp2((int32_t)rshift64(value, shift), 23u);
}

/* ============================ ROM Lookup Tables (.rodata only) ============================ */

#if APTX_ENABLE_CLASSIC
static const int32_t q_intervals_LF[65] = {
      -9948,    9948,   29860,   49808,   69822,   89926,  110144,  130502,
     151026,  171738,  192666,  213832,  235264,  256982,  279014,  301384,
     324118,  347244,  370790,  394782,  419250,  444226,  469742,  495832,
     522536,  549890,  577936,  606720,  636290,  666700,  698006,  730270,
     763562,  797958,  833538,  870398,  908640,  948376,  989740, 1032874,
    1077948, 1125150, 1174700, 1226850, 1281900, 1340196, 1402156, 1468282,
    1539182, 1615610, 1698514, 1789098, 1888944, 2000168, 2125700, 2269750,
    2438670, 2642660, 2899462, 3243240, 3746078, 4535138, 5664098, 7102424,
    8897462,
};
static const int32_t iq_dither_LF[65] = {
       9948,   9948,   9962,   9988,  10026,  10078,  10142,  10218,
      10306,  10408,  10520,  10646,  10784,  10934,  11098,  11274,
      11462,  11664,  11880,  12112,  12358,  12618,  12898,  13194,
      13510,  13844,  14202,  14582,  14988,  15422,  15884,  16380,
      16912,  17484,  18098,  18762,  19480,  20258,  21106,  22030,
      23044,  24158,  25390,  26760,  28290,  30008,  31954,  34172,
      36728,  39700,  43202,  47382,  52462,  58762,  66770,  77280,
      91642, 112348, 144452, 199326, 303512, 485546, 643414, 794914,
    1000124,
};
static const int16_t q_offset_LF[65] = {
      0, -21, -19, -17, -15, -12, -10,  -8,
     -6,  -4,  -1,   1,   3,   6,   8,  10,
     13,  15,  18,  20,  23,  26,  29,  31,
     34,  37,  40,  43,  47,  50,  53,  57,
     60,  64,  68,  72,  76,  80,  85,  89,
     94,  99, 105, 110, 116, 123, 129, 136,
    144, 152, 161, 171, 182, 194, 207, 223,
    241, 263, 291, 328, 382, 467, 522, 522,
    522,
};

static const int32_t q_intervals_MLF[9] = {
    -89806, 89806, 278502, 494338, 759442, 1113112, 1652322, 2720256, 5190186,
};
static const int32_t iq_dither_MLF[9] = {
    89806, 89806, 98890, 116946, 148158, 205512, 333698, 734236, 1735696,
};
static const int16_t q_offset_MLF[9] = {
    0, -14, 6, 29, 58, 96, 154, 270, 521,
};

static const int32_t q_intervals_MHF[3] = {
    -194080, 194080, 890562,
};
static const int32_t iq_dither_MHF[3] = {
    194080, 194080, 502402,
};
static const int16_t q_offset_MHF[3] = {
    0, -33, 136,
};

static const int32_t q_intervals_HF[5] = {
    -163006, 163006, 542708, 1120554, 2669238,
};
static const int32_t iq_dither_HF[5] = {
    163006, 163006, 216698, 361148, 1187538,
};
static const int16_t q_offset_HF[5] = {
    0, -8, 33, 95, 262,
};
#endif /* APTX_ENABLE_CLASSIC */

#if APTX_ENABLE_HD
static const int32_t hd_q_intervals_LF[257] = {
      -2436,    2436,    7308,   12180,   17054,   21930,   26806,   31686,
      36566,   41450,   46338,   51230,   56124,   61024,   65928,   70836,
      75750,   80670,   85598,   90530,   95470,  100418,  105372,  110336,
     115308,  120288,  125278,  130276,  135286,  140304,  145334,  150374,
     155426,  160490,  165566,  170654,  175756,  180870,  185998,  191138,
     196294,  201466,  206650,  211850,  217068,  222300,  227548,  232814,
     238096,  243396,  248714,  254050,  259406,  264778,  270172,  275584,
     281018,  286470,  291944,  297440,  302956,  308496,  314056,  319640,
     325248,  330878,  336532,  342212,  347916,  353644,  359398,  365178,
     370986,  376820,  382680,  388568,  394486,  400430,  406404,  412408,
     418442,  424506,  430600,  436726,  442884,  449074,  455298,  461554,
     467844,  474168,  480528,  486922,  493354,  499820,  506324,  512866,
     519446,  526064,  532722,  539420,  546160,  552940,  559760,  566624,
     573532,  580482,  587478,  594520,  601606,  608740,  615920,  623148,
     630426,  637754,  645132,  652560,  660042,  667576,  675164,  682808,
     690506,  698262,  706074,  713946,  721876,  729868,  737920,  746036,
     754216,  762460,  770770,  779148,  787594,  796108,  804694,  813354,
     822086,  830892,  839774,  848736,  857776,  866896,  876100,  885386,
     894758,  904218,  913766,  923406,  933138,  942964,  952886,  962908,
     973030,  983254,  993582, 1004020, 1014566, 1025224, 1035996, 1046886,
    1057894, 1069026, 1080284, 1091670, 1103186, 1114838, 1126628, 1138558,
    1150634, 1162858, 1175236, 1187768, 1200462, 1213320, 1226346, 1239548,
    1252928, 1266490, 1280242, 1294188, 1308334, 1322688, 1337252, 1352034,
    1367044, 1382284, 1397766, 1413494, 1429478, 1445728, 1462252, 1479058,
    1496158, 1513562, 1531280, 1549326, 1567710, 1586446, 1605550, 1625034,
    1644914, 1665208, 1685932, 1707108, 1728754, 1750890, 1773542, 1796732,
    1820488, 1844840, 1869816, 1895452, 1921780, 1948842, 1976680, 2005338,
    2034868, 2065322, 2096766, 2129260, 2162880, 2197708, 2233832, 2271352,
    2310384, 2351050, 2393498, 2437886, 2484404, 2533262, 2584710, 2639036,
    2696578, 2757738, 2822998, 2892940, 2968278, 3049896, 3138912, 3236760,
    3345312, 3467068, 3605434, 3765154, 3952904, 4177962, 4452178, 4787134,
    5187290, 5647128, 6159120, 6720518, 7332904, 8000032, 8726664, 9518152,
    10380372,
};
static const int32_t hd_iq_dither_LF[257] = {
      2436,   2436,   2436,   2436,   2438,   2438,   2438,   2440,
      2442,   2442,   2444,   2446,   2448,   2450,   2454,   2456,
      2458,   2462,   2464,   2468,   2472,   2476,   2480,   2484,
      2488,   2492,   2498,   2502,   2506,   2512,   2518,   2524,
      2528,   2534,   2540,   2548,   2554,   2560,   2568,   2574,
      2582,   2588,   2596,   2604,   2612,   2620,   2628,   2636,
      2646,   2654,   2664,   2672,   2682,   2692,   2702,   2712,
      2722,   2732,   2742,   2752,   2764,   2774,   2786,   2798,
      2810,   2822,   2834,   2846,   2858,   2870,   2884,   2896,
      2910,   2924,   2938,   2952,   2966,   2980,   2994,   3010,
      3024,   3040,   3056,   3070,   3086,   3104,   3120,   3136,
      3154,   3170,   3188,   3206,   3224,   3242,   3262,   3280,
      3300,   3320,   3338,   3360,   3380,   3400,   3422,   3442,
      3464,   3486,   3508,   3532,   3554,   3578,   3602,   3626,
      3652,   3676,   3702,   3728,   3754,   3780,   3808,   3836,
      3864,   3892,   3920,   3950,   3980,   4010,   4042,   4074,
      4106,   4138,   4172,   4206,   4240,   4276,   4312,   4348,
      4384,   4422,   4460,   4500,   4540,   4580,   4622,   4664,
      4708,   4752,   4796,   4842,   4890,   4938,   4986,   5036,
      5086,   5138,   5192,   5246,   5300,   5358,   5416,   5474,
      5534,   5596,   5660,   5726,   5792,   5860,   5930,   6002,
      6074,   6150,   6226,   6306,   6388,   6470,   6556,   6644,
      6736,   6828,   6924,   7022,   7124,   7228,   7336,   7448,
      7562,   7680,   7802,   7928,   8058,   8192,   8332,   8476,
      8624,   8780,   8940,   9106,   9278,   9458,   9644,   9840,
     10042,  10252,  10472,  10702,  10942,  11194,  11458,  11734,
     12024,  12328,  12648,  12986,  13342,  13720,  14118,  14540,
     14990,  15466,  15976,  16520,  17102,  17726,  18398,  19124,
     19908,  20760,  21688,  22702,  23816,  25044,  26404,  27922,
     29622,  31540,  33720,  36222,  39116,  42502,  46514,  51334,
     57218,  64536,  73830,  85890, 101860, 123198, 151020, 183936,
    216220, 243618, 268374, 293022, 319362, 347768, 378864, 412626, 449596,
};
static const int16_t hd_q_offset_LF[257] = {
      0, -22, -21, -21, -20, -20, -19, -19,
    -18, -18, -17, -17, -16, -16, -15, -14,
    -14, -13, -13, -12, -12, -11, -11, -10,
    -10,  -9,  -9,  -8,  -7,  -7,  -6,  -6,
     -5,  -5,  -4,  -4,  -3,  -3,  -2,  -1,
     -1,   0,   0,   1,   1,   2,   2,   3,
      4,   4,   5,   5,   6,   6,   7,   8,
      8,   9,   9,  10,  11,  11,  12,  12,
     13,  14,  14,  15,  15,  16,  17,  17,
     18,  19,  19,  20,  20,  21,  22,  22,
     23,  24,  24,  25,  26,  26,  27,  28,
     28,  29,  30,  30,  31,  32,  33,  33,
     34,  35,  35,  36,  37,  38,  38,  39,
     40,  41,  41,  42,  43,  44,  44,  45,
     46,  47,  48,  48,  49,  50,  51,  52,
     52,  53,  54,  55,  56,  57,  58,  58,
     59,  60,  61,  62,  63,  64,  65,  66,
     67,  68,  69,  69,  70,  71,  72,  73,
     74,  75,  77,  78,  79,  80,  81,  82,
     83,  84,  85,  86,  87,  89,  90,  91,
     92,  93,  94,  96,  97,  98,  99, 101,
    102, 103, 105, 106, 107, 109, 110, 112,
    113, 115, 116, 118, 119, 121, 122, 124,
    125, 127, 129, 130, 132, 134, 136, 137,
    139, 141, 143, 145, 147, 149, 151, 153,
    155, 158, 160, 162, 164, 167, 169, 172,
    174, 177, 180, 182, 185, 188, 191, 194,
    197, 201, 204, 208, 211, 215, 219, 223,
    227, 232, 236, 241, 246, 251, 257, 263,
    269, 275, 283, 290, 298, 307, 317, 327,
    339, 352, 367, 384, 404, 429, 458, 494,
    522, 522, 522, 522, 522, 522, 522, 522, 522,
};

static const int32_t hd_q_intervals_MLF[33] = {
      -21236,   21236,   63830,  106798,  150386,  194832,  240376,  287258,
      335726,  386034,  438460,  493308,  550924,  611696,  676082,  744626,
      817986,  896968,  982580, 1076118, 1179278, 1294344, 1424504, 1574386,
     1751090, 1966260, 2240868, 2617662, 3196432, 4176450, 5658260, 7671068,
    10380372,
};
static const int32_t hd_iq_dither_MLF[33] = {
    21236,  21236,  21360,  21608,  21978,  22468,  23076,   23806,
    24660,  25648,  26778,  28070,  29544,  31228,  33158,   35386,
    37974,  41008,  44606,  48934,  54226,  60840,  69320,   80564,
    96140, 119032, 155576, 221218, 357552, 622468, 859344, 1153464, 1555840,
};
static const int16_t hd_q_offset_MLF[33] = {
      0, -21, -16, -12,  -7,  -2,   3,   8,
     13,  19,  24,  30,  36,  43,  50,  57,
     65,  74,  83,  93, 104, 117, 131, 147,
    166, 189, 219, 259, 322, 427, 521, 521, 521,
};

static const int32_t hd_q_intervals_MHF[9] = {
    -95044, 95044, 295844, 528780, 821332, 1226438, 1890540, 3344850, 6450664,
};
static const int32_t hd_iq_dither_MHF[9] = {
    95044, 95044, 105754, 127180, 165372, 39736, 424366, 1029946, 2075866,
};
static const int16_t hd_q_offset_MHF[9] = {
    0, -17, 5, 30, 62, 105, 177, 334, 518,
};

static const int32_t hd_q_intervals_HF[17] = {
     -45754,   45754,  138496,  234896,  337336,  448310,  570738,  708380,
     866534, 1053262, 1281958, 1577438, 1993050, 2665984, 3900982, 5902844,
    8897462,
};
static const int32_t hd_iq_dither_HF[17] = {
    45754,  45754,  46988,  49412,  53026,  57950,  64478,   73164,
    84988, 101740, 126958, 168522, 247092, 425842, 809154, 1192708, 1801910,
};
static const int16_t hd_q_offset_HF[17] = {
     0, -18,  -8,   2,  13,  25,  38,  53,
    70,  90, 115, 147, 192, 264, 398, 521, 521,
};
#endif /* APTX_ENABLE_HD */

typedef struct {
    const int32_t *intervals;
    const int32_t *iq_dither;
    const int16_t *offset;
    int32_t factor_max;
    int     pred_order;
} aptx_subband_tbl_t;

#if APTX_ENABLE_CLASSIC
static const aptx_subband_tbl_t classic_tables[APTX_NB_SUBBANDS] = {
    { q_intervals_LF,  iq_dither_LF,  q_offset_LF,  0x11FF, 24 },
    { q_intervals_MLF, iq_dither_MLF, q_offset_MLF, 0x14FF, 12 },
    { q_intervals_MHF, iq_dither_MHF, q_offset_MHF, 0x16FF,  6 },
    { q_intervals_HF,  iq_dither_HF,  q_offset_HF,  0x15FF, 12 },
};
#endif

#if APTX_ENABLE_HD
static const aptx_subband_tbl_t hd_tables[APTX_NB_SUBBANDS] = {
    { hd_q_intervals_LF,  hd_iq_dither_LF,  hd_q_offset_LF,  0x11FF, 24 },
    { hd_q_intervals_MLF, hd_iq_dither_MLF, hd_q_offset_MLF, 0x14FF, 12 },
    { hd_q_intervals_MHF, hd_iq_dither_MHF, hd_q_offset_MHF, 0x16FF,  6 },
    { hd_q_intervals_HF,  hd_iq_dither_HF,  hd_q_offset_HF,  0x15FF, 12 },
};
#endif

static const int16_t q_factors[32] = {
    2048, 2093, 2139, 2186, 2233, 2282, 2332, 2383,
    2435, 2489, 2543, 2599, 2656, 2714, 2774, 2834,
    2896, 2960, 3025, 3091, 3158, 3228, 3298, 3371,
    3444, 3520, 3597, 3676, 3756, 3838, 3922, 4008,
};

static const int32_t qmf_outer_coeffs[APTX_NB_FILTERS][APTX_FILTER_TAPS] = {
    {
        730, -413, -9611, 43626, -121026, 269973, -585547, 2801966,
        697128, -160481, 27611, 8478, -10043, 3511, 688, -897,
    },
    {
        -897, 688, 3511, -10043, 8478, 27611, -160481, 697128,
        2801966, -585547, 269973, -121026, 43626, -9611, -413, 730,
    },
};

static const int32_t qmf_inner_coeffs[APTX_NB_FILTERS][APTX_FILTER_TAPS] = {
    {
       1033, -584, -13592, 61697, -171156, 381799, -828088, 3962579,
       985888, -226954, 39048, 11990, -14203, 4966, 973, -1268,
    },
    {
      -1268, 973, 4966, -14203, 11990, 39048, -226954, 985888,
      3962579, -828088, 381799, -171156, 61697, -13592, -584, 1033,
    },
};

/* ============================ Core Synthesis & ADPCM ============================ */

static void aptx_generate_dither(aptx_channel_t *ch) {
    const int32_t cw = ((ch->quantized_sample[0] & 3) << 0)
                     + ((ch->quantized_sample[1] & 2) << 1)
                     + ((ch->quantized_sample[2] & 1) << 3);
    ch->codeword_history = (cw << 8) + (int32_t)((uint32_t)ch->codeword_history << 4);

    int64_t m = (int64_t)5184443 * (ch->codeword_history >> 7);
    int32_t d = (int32_t)((m * 4) + (m >> 22));
    for (unsigned s = 0; s < APTX_NB_SUBBANDS; s++)
        ch->dither[s] = (int32_t)((uint32_t)d << (23u - 5u * s));
    ch->dither_parity = (d >> 25) & 1;
}

static int32_t aptx_quantized_parity(const aptx_channel_t *ch) {
    int32_t p = ch->dither_parity;
    for (unsigned s = 0; s < APTX_NB_SUBBANDS; s++)
        p ^= ch->quantized_sample[s];
    return p & 1;
}

static inline void qmf_push(aptx_filter_signal_t *sig, int32_t sample) {
    uint8_t p = sig->pos;
    sig->buffer[p]                   = sample;
    sig->buffer[p + APTX_FILTER_TAPS] = sample;
    sig->pos = (uint8_t)((p + 1u) & (APTX_FILTER_TAPS - 1u));
}

static inline int32_t qmf_conv(const aptx_filter_signal_t *sig, const int32_t coeffs[APTX_FILTER_TAPS], unsigned shift) {
    const int32_t *s = &sig->buffer[sig->pos];
    int64_t acc = 0;
    for (unsigned i = 0; i < APTX_FILTER_TAPS; i++)
        acc += (int64_t)s[i] * (int64_t)coeffs[i];
    return rshift64_clip24(acc, shift);
}

static inline void qmf_polyphase_synth(
    aptx_filter_signal_t sig[APTX_NB_FILTERS],
    const int32_t coeffs[APTX_NB_FILTERS][APTX_FILTER_TAPS],
    unsigned shift,
    int32_t lo, int32_t hi,
    int32_t out[2]
) {
    int32_t sb0 = lo + hi;
    int32_t sb1 = lo - hi;
    qmf_push(&sig[0], sb1);
    out[0] = qmf_conv(&sig[0], coeffs[0], shift);
    qmf_push(&sig[1], sb0);
    out[1] = qmf_conv(&sig[1], coeffs[1], shift);
}

static void aptx_qmf_synth(aptx_qmf_t *qmf, const int32_t sb[4], int32_t samples[4]) {
    int32_t mid[4];
    qmf_polyphase_synth(qmf->inner_filter_signal[0], qmf_inner_coeffs, 22u, sb[0], sb[1], &mid[0]);
    qmf_polyphase_synth(qmf->inner_filter_signal[1], qmf_inner_coeffs, 22u, sb[2], sb[3], &mid[2]);
    qmf_polyphase_synth(qmf->outer_filter_signal, qmf_outer_coeffs, 21u, mid[0], mid[2], &samples[0]);
    qmf_polyphase_synth(qmf->outer_filter_signal, qmf_outer_coeffs, 21u, mid[1], mid[3], &samples[2]);
}

static void aptx_process_subband(
    aptx_inv_quant_t *iq,
    aptx_pred_t      *pr,
    int32_t           qsample,
    int32_t           dither,
    const aptx_subband_tbl_t *tbl
) {
    /* 1. Inverse quantization */
    int32_t idx = (qsample ^ -(qsample < 0)) + 1;
    int32_t qr  = tbl->intervals[idx] / 2;
    if (qsample < 0) qr = -qr;

    qr = rshift64_clip24(((int64_t)qr << 32) + (int64_t)dither * (int64_t)tbl->iq_dither[idx], 32u);
    iq->reconstructed_difference = (int32_t)(((int64_t)iq->quantization_factor * (int64_t)qr) >> 19);

    int32_t fs = 32620 * iq->factor_select;
    fs = rshift32(fs + ((int32_t)tbl->offset[idx] << 15), 15u);
    iq->factor_select = clip_range(fs, 0, tbl->factor_max);

    int32_t fidx  = (iq->factor_select & 0xFF) >> 3;
    int32_t shift = (tbl->factor_max - iq->factor_select) >> 8;
    iq->quantization_factor = ((int32_t)q_factors[fidx] << 11) >> shift;

    /* 2. Pole/zero predictor adaptation */
    int32_t sign = DIFFSIGN(iq->reconstructed_difference, -pr->predicted_difference);
    int32_t ss0  = sign * pr->prev_sign[0];
    int32_t ss1  = sign * pr->prev_sign[1];
    pr->prev_sign[0] = pr->prev_sign[1];
    pr->prev_sign[1] = sign | 1;

    int32_t sw1 = rshift32(-ss1 * pr->s_weight[1], 1u);
    sw1 = (clip_range(sw1, -0x100000, 0x100000) & ~0xF) * 16;

    int32_t w0 = 254 * pr->s_weight[0] + 0x800000 * ss0 + sw1;
    pr->s_weight[0] = clip_range(rshift32(w0, 8u), -0x300000, 0x300000);

    int32_t r1 = 0x3C0000 - pr->s_weight[0];
    int32_t w1 = 255 * pr->s_weight[1] + 0xC00000 * ss1;
    pr->s_weight[1] = clip_range(rshift32(w1, 8u), -r1, r1);

    /* 3. Prediction filtering */
    int32_t rdiff = iq->reconstructed_difference;
    int32_t rsamp = clip_intp2(rdiff + pr->predicted_sample, 23u);
    int32_t pval  = clip_intp2((int32_t)(((int64_t)pr->s_weight[0] * (int64_t)pr->previous_reconstructed_sample
                                        + (int64_t)pr->s_weight[1] * (int64_t)rsamp) >> 22), 23u);
    pr->previous_reconstructed_sample = rsamp;

    int order = tbl->pred_order;
    int32_t *rd1 = pr->reconstructed_differences;
    int32_t *rd2 = rd1 + order;
    int p = pr->pos;
    rd1[p] = rd2[p];
    p++;
    if (p >= order) p = 0;
    pr->pos = p;
    rd2[p] = rdiff;
    int32_t *rdp = &rd2[p];

    int32_t srd0 = (int32_t)DIFFSIGN(rdiff, 0) * ((int32_t)1 << 23);
    int64_t pdiff = 0;
    for (int i = 0; i < order; i++) {
        int32_t srd = (rdp[-i - 1] >> 31) | 1;
        pr->d_weight[i] -= rshift32(pr->d_weight[i] - srd * srd0, 8u);
        pdiff += (int64_t)rdp[-i] * (int64_t)pr->d_weight[i];
    }
    pr->predicted_difference = clip_intp2((int32_t)(pdiff >> 22), 23u);
    pr->predicted_sample     = clip_intp2(pval + pr->predicted_difference, 23u);
}

/* ============================ Public API ============================ */

void aptx_dec_init(aptx_dec_state_t *st, uint8_t is_hd) {
    uint8_t *raw = (uint8_t *)st;
    for (uint32_t i = 0; i < sizeof(*st); i++) raw[i] = 0u;
    st->hd = is_hd ? 1u : 0u;
    for (unsigned ch = 0; ch < APTX_NB_CHANNELS; ch++) {
        for (unsigned sb = 0; sb < APTX_NB_SUBBANDS; sb++) {
            st->channels[ch].pred[sb].prev_sign[0] = 1;
            st->channels[ch].pred[sb].prev_sign[1] = 1;
        }
    }
}

uint32_t aptx_dec_decode_cws(
    aptx_dec_state_t *st,
    const uint8_t    *in,
    uint32_t          n_cw,
    int32_t          *pcm32,
    int16_t          *pcm16
) {
    const uint32_t cw_bytes = st->hd ? 6u : 4u;
    const aptx_subband_tbl_t *tbls = NULL;
#if APTX_ENABLE_HD
    if (st->hd) tbls = hd_tables;
#endif
#if APTX_ENABLE_CLASSIC
    if (!st->hd) tbls = classic_tables;
#endif
    if (!tbls) return 0u;

    int32_t samples[APTX_NB_CHANNELS][4];
    uint32_t out_idx = 0u;

    for (uint32_t w = 0u; w < n_cw; w++) {
        const uint8_t *p = in + w * cw_bytes;
        for (unsigned ch = 0; ch < APTX_NB_CHANNELS; ch++) {
            aptx_channel_t *c = &st->channels[ch];
            aptx_generate_dither(c);
            if (st->hd) {
                uint32_t cw = ((uint32_t)p[3u * ch + 0u] << 16)
                            | ((uint32_t)p[3u * ch + 1u] <<  8)
                            | ((uint32_t)p[3u * ch + 2u]);
                c->quantized_sample[0] = sign_extend((int32_t)(cw >>  0), 9u);
                c->quantized_sample[1] = sign_extend((int32_t)(cw >>  9), 6u);
                c->quantized_sample[2] = sign_extend((int32_t)(cw >> 15), 4u);
                c->quantized_sample[3] = sign_extend((int32_t)(cw >> 19), 5u);
            } else {
                uint16_t cw = (uint16_t)(((uint16_t)p[2u * ch + 0u] << 8)
                                       | ((uint16_t)p[2u * ch + 1u]));
                c->quantized_sample[0] = sign_extend((int32_t)(cw >>  0), 7u);
                c->quantized_sample[1] = sign_extend((int32_t)(cw >>  7), 4u);
                c->quantized_sample[2] = sign_extend((int32_t)(cw >> 11), 2u);
                c->quantized_sample[3] = sign_extend((int32_t)(cw >> 13), 3u);
            }
            c->quantized_sample[3] = (c->quantized_sample[3] & ~1) | aptx_quantized_parity(c);

            for (unsigned sb = 0; sb < APTX_NB_SUBBANDS; sb++) {
                aptx_process_subband(&c->inv_quant[sb], &c->pred[sb],
                                     c->quantized_sample[sb], c->dither[sb], &tbls[sb]);
            }
        }

        for (unsigned ch = 0; ch < APTX_NB_CHANNELS; ch++) {
            aptx_channel_t *c = &st->channels[ch];
            int32_t sb_in[4] = {
                c->pred[0].previous_reconstructed_sample,
                c->pred[1].previous_reconstructed_sample,
                c->pred[2].previous_reconstructed_sample,
                c->pred[3].previous_reconstructed_sample,
            };
            aptx_qmf_synth(&c->qmf, sb_in, samples[ch]);
        }

        if (pcm32) {
            for (unsigned i = 0; i < 4u; i++) {
                pcm32[(out_idx + i) * 2u + 0u] = samples[0][i];
                pcm32[(out_idx + i) * 2u + 1u] = samples[1][i];
            }
        } else if (pcm16) {
            for (unsigned i = 0; i < 4u; i++) {
                pcm16[(out_idx + i) * 2u + 0u] = (int16_t)(samples[0][i] >> 8);
                pcm16[(out_idx + i) * 2u + 1u] = (int16_t)(samples[1][i] >> 8);
            }
        }
        out_idx += 4u;
    }
    return out_idx;
}

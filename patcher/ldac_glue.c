/*
 * ldac_glue.c — Universal Parameterized Multi-Codec A2DP Integration Glue
 * (LDAC + aptX HD + aptX Classic) for unsigned BES-based Samsung Galaxy Buds
 * (R510/R420/R530/R540/R630/R640).
 *
 * CRITICAL ARCHITECTURE NOTE:
 * All firmware function calls are declared `extern` and resolved via linker script
 * `link.ld` so clang + ld.lld emit 4-byte PC-relative `bl` / `b.w` instructions.
 * Compiled freestanding for Cortex-M33 (ARMv8-M Mainline + FPv5-SP, compatible
 * with both BTH Cortex-M33 and M55 cores) with ZERO .data and ZERO .bss.
 */
#include <stdint.h>
#include <stddef.h>

#include "fw_syms.h"

#if FW_ENABLE_LDAC
#include "ldac_dec.h"
#endif
#if FW_ENABLE_APTX_HD || FW_ENABLE_APTX_CLASSIC
#include "aptx_dec.h"
#endif

#define LDAC_CTX_MAGIC          0x4C444143u /* "LDAC" (shared custom codec magic) */

#define CODEC_KIND_NONE         0u
#define CODEC_KIND_LDAC         1u
#define CODEC_KIND_APTX_HD      2u
#define CODEC_KIND_APTX_CLASSIC 3u

/* ============================ Linker-Resolved Firmware Functions (PC-relative BL/B.W) ============================ */

extern void     *fw_get_bt_device(uint32_t dev_id);
extern uint32_t  fw_get_curr_a2dp_device_id(void);
extern void      fw_scalable_sep_wrapper(uint32_t dev_id);
extern void      fw_btif_a2dp_register(void *stream, uint32_t role, const void *codec, void *cp, uint32_t prio, const void *cb_ibus);
extern uint16_t  fw_btif_me_get_acl_conn_handle(void *rem_dev);
extern int       fw_bt_drv_send_hci_cmd(uint16_t opcode, const uint8_t *param, uint8_t len);
extern void      fw_a2dp_parse_scalable_config(uint32_t dev_id, const uint8_t *elem);
extern uint32_t  fw_a2dp_sample_rate_to_hz(uint32_t sr_enum);
extern int       fw_a2dp_set_sample_rate_and_bits(uint32_t sr_enum);
extern int       fw_af_stream_get_cfg(uint32_t id, uint32_t stream, uint32_t **cfg, uint32_t alloc);
extern int       fw_af_stream_update_dma_buffer(uint32_t id, uint32_t stream, uint32_t *cfg);
extern void      fw_avdtp_send_delay_report(uint8_t *stream, uint16_t delay_ms);
extern uint32_t  fw_set_tws_pll_window(uint32_t win);
extern void     *fw_a2dp_find_local_codec(void *codec, void *arg1);
extern void      fw_l2cap_add_channel(uint8_t *chnl, void *list);
extern void      fw_a2dp_preparse_drop(uint32_t a, uint32_t b);
extern void      fw_a2dp_trigger_delay_set(uint32_t delay_us);
extern int       fw_a2dp_set_target_jitter_buf(uint32_t ms);
extern int       fw_a2dp_set_target_jitter_buf_inner(uint32_t ms);
extern int       fw_a2dp_audio_cc_init(uint32_t codec_type, void *a1, void *cfg, void *a3);
extern void      fw_a2dp_audio_cc_deinit(void);
extern void      fw_a2dp_audio_cc_sync(void);
extern void      fw_a2dp_audio_cc_reset(uint32_t a0, uint32_t a1, uint32_t a2);
extern int       fw_a2dp_audio_cc_decode_frame(uint32_t a0, uint32_t a1, uint32_t a2, uint8_t *out, uint32_t out_len);
extern void     *fw_a2dp_audio_heap_malloc(uint32_t size);
extern void      fw_a2dp_audio_heap_free(void *ptr);
extern uint32_t  fw_a2dp_audio_list_length(void *list);
extern void     *fw_a2dp_audio_list_begin(void *list);
extern void     *fw_a2dp_audio_list_node(void *node);
extern int       fw_a2dp_audio_list_remove(void *list, void *data);
extern int       fw_a2dp_audio_list_append(void *list, void *data);
extern void      fw_a2dp_audio_list_remove_free(void *pkt);
extern void      fw_lastframe_info_set(void *info);
extern int       fw_app_sysfreq_req(uint32_t user, uint32_t freq);
extern float     fw_a2dp_get_chopping_ratio(void);
extern void     *fw_memcpy(void *dst, const void *src, uint32_t n);
extern void     *fw_memset(void *dst, int val, uint32_t n);
extern void     *fw_cobuf_malloc(uint32_t size, const char *func, uint32_t line);
extern void     *fw_find_local_sep(void *local_seps, uint32_t codec_type, const uint8_t *elements);
extern uint32_t  fw_btif_a2dp_parse_media_header(void *rtp_hdr, const void *parms, uint32_t flag);

#ifdef FW_HAS_TW_PARSE
extern uint32_t  fw_tw_core_parse_sr(const uint8_t *elem);
extern uint32_t  fw_tw_core_parse_bits(uint32_t r0, const uint8_t *elem);
#endif
#ifdef FW_HAS_PRE_FILL
extern void      fw_a2dp_pre_fill(void);
#endif
#ifdef FW_HAS_RX_GAIN_3M
extern void      fw_bt_drv_reg_op_enter(void);
extern void      fw_bt_drv_reg_op_exit(void);
#endif

/* ============================ Static Const Codec Descriptors ============================ */

/* Exact 12-byte packed BES btif_avdtp_codec_t layout verified on all 6 models */
typedef struct __attribute__((packed)) {
    uint8_t        codec_type;    /* +0x00: 0xFF (non-A2DP vendor) */
    uint8_t        elem_len;      /* +0x01: elements byte length */
    const uint8_t *elements;      /* +0x02: D-Bus Flash ptr */
    uint32_t       pstreamflags;  /* +0x06: NULL */
    uint8_t        discoverable;  /* +0x0a: 1 */
    uint8_t        pad;           /* +0x0b: 0 */
} bes_avdtp_codec_t;

#if FW_ENABLE_LDAC
/* LDAC: Sony 0x0000012D, Codec 0x00AA, 44.1/48/88.2/96 kHz, Mono/Dual/Stereo */
const uint8_t ldac_elements[8] __attribute__((aligned(4))) = {
    0x2Du, 0x01u, 0x00u, 0x00u, 0xAAu, 0x00u, 0x3Cu, 0x07u
};
const bes_avdtp_codec_t ldac_codec_const __attribute__((aligned(4))) = {
    0xFFu, 8u, ldac_elements, 0u, 1u, 0u
};
#endif

#if FW_ENABLE_APTX_HD
/* aptX HD: Qualcomm 0x000000D7, Codec 0x0024, 44.1/48 kHz (0x30) | Stereo (0x02), 4 reserved 0 bytes */
const uint8_t aptx_hd_elements[11] __attribute__((aligned(4))) = {
    0xD7u, 0x00u, 0x00u, 0x00u, 0x24u, 0x00u, 0x32u, 0x00u, 0x00u, 0x00u, 0x00u
};
const bes_avdtp_codec_t aptx_hd_codec_const __attribute__((aligned(4))) = {
    0xFFu, 11u, aptx_hd_elements, 0u, 1u, 0u
};
#endif

#if FW_ENABLE_APTX_CLASSIC
/* aptX Classic: CSR/Qualcomm 0x0000004F, Codec 0x0001, 44.1/48 kHz (0x30) | Stereo (0x02) */
const uint8_t aptx_elements[7] __attribute__((aligned(4))) = {
    0x4Fu, 0x00u, 0x00u, 0x00u, 0x01u, 0x00u, 0x32u
};
const bes_avdtp_codec_t aptx_codec_const __attribute__((aligned(4))) = {
    0xFFu, 7u, aptx_elements, 0u, 1u, 0u
};
#endif

/* Defined in ldac_thunks.S (exact 0x70-byte vtable with I-Bus adjusted Thumb function pointers!) */
extern const uint32_t ldac_audio_decoder_vtable[28];

/* ============================ Dynamic Heap Context Struct ============================ */

typedef struct {
    uint32_t         magic;            /* +0x00: LDAC_CTX_MAGIC */
    uint32_t         sample_rate;      /* +0x04: 44100/48000/88200/96000 */
    uint16_t         frame_samples;    /* +0x08: LDAC 128/256; aptX pkt samples */
    uint8_t          bits_depth;       /* +0x0a: 16 or 24 */
    uint8_t          seq_valid;        /* +0x0b */
    uint32_t         total_frames;     /* +0x0c */
    uint16_t         last_seq;         /* +0x10 */
    uint16_t         last_subseq;      /* +0x12 */
    uint16_t         last_total_sub;   /* +0x14 */
    uint8_t          need_xfade;       /* +0x16 */
    uint8_t          codec_kind;       /* +0x17: CODEC_KIND_* */
    int32_t          prev_l;           /* +0x18 */
    int32_t          prev_r;           /* +0x1c */
    uint16_t         frag_len;         /* +0x20: LDAC frag bytes / aptX current pkt byte offset */
    uint8_t          frag_active;      /* +0x22 */
    uint8_t          cw_bytes;         /* +0x23: 6 for aptX HD, 4 for aptX Classic */
    uint16_t         aptx_rx_seq;      /* +0x24: synthetic seq for headerless aptX Classic */
    uint16_t         _pad2;            /* +0x26 */
    uint8_t          frag_buf[0x208];  /* +0x28..+0x22f (LDAC reassembly buffer) */
    union {
#if FW_ENABLE_LDAC
        ldac_dec_state_t ldac;
#endif
#if FW_ENABLE_APTX_HD || FW_ENABLE_APTX_CLASSIC
        aptx_dec_state_t aptx;
#endif
    } dec;
} ldac_ctx_t;

typedef struct {
    uint16_t seq;            /* +0x00 */
    uint16_t pad0;           /* +0x02 */
    uint32_t timestamp;      /* +0x04 */
    uint16_t subseq;         /* +0x08 */
    uint16_t total_sub;      /* +0x0a */
    uint8_t *buffer;         /* +0x0c */
    uint32_t buffer_len;     /* +0x10 */
    uint8_t  valid;          /* +0x14 */
    uint8_t  pad1[3];        /* +0x15..+0x17 */
} bes_pkt_hdr_t;

typedef struct {
    uint32_t reserved;       /* +0x00 */
    uint16_t seq;            /* +0x04 */
    uint16_t pad;            /* +0x06 */
    uint32_t timestamp;      /* +0x08 */
} bes_rtp_hdr_t;

typedef struct {
    uint16_t seq;            /* +0x00 */
    uint16_t pad;            /* +0x02 */
    uint32_t timestamp;      /* +0x04 */
    uint16_t subseq;         /* +0x08 */
    uint16_t total_sub;      /* +0x0a */
} bes_headframe_info_t;

typedef struct {
    uint32_t pad0;           /* +0x00 */
    uint16_t seq;            /* +0x04 */
    uint16_t pad1;           /* +0x06 */
    uint32_t timestamp;      /* +0x08 */
    uint16_t subseq;         /* +0x0c */
    uint16_t total_sub;      /* +0x0e */
    uint32_t frame_samples;  /* +0x10 */
    uint32_t decoded_frames; /* +0x14 */
    uint32_t total_frames;   /* +0x18 */
    uint32_t list_samples;   /* +0x1c */
    uint32_t underrun_cnt;   /* +0x20 */
    uint8_t  stream_cfg[20]; /* +0x24..+0x37 */
    uint8_t  tail[12];       /* +0x38..+0x43 */
} bes_lastframe_info_t;

/* ============================ Core Detection Helpers ============================ */

static inline uint8_t classify_custom_elem(const uint8_t *e) {
    if (!e) return CODEC_KIND_NONE;
#if FW_ENABLE_LDAC
    if (e[0] == 0x2Du && e[1] == 0x01u && e[2] == 0x00u && e[3] == 0x00u
     && e[4] == 0xAAu && e[5] == 0x00u) {
        return CODEC_KIND_LDAC;
    }
#endif
#if FW_ENABLE_APTX_HD
    if (e[0] == 0xD7u && e[1] == 0x00u && e[2] == 0x00u && e[3] == 0x00u
     && e[4] == 0x24u && e[5] == 0x00u) {
        return CODEC_KIND_APTX_HD;
    }
#endif
#if FW_ENABLE_APTX_CLASSIC
    if (e[0] == 0x4Fu && e[1] == 0x00u && e[2] == 0x00u && e[3] == 0x00u
     && e[4] == 0x01u && e[5] == 0x00u) {
        return CODEC_KIND_APTX_CLASSIC;
    }
#endif
    return CODEC_KIND_NONE;
}

static inline ldac_ctx_t *get_ldac_ctx(void) {
    uintptr_t p = *(uintptr_t volatile *)(uintptr_t)FW_RAM_LDAC_CTX_SLOT;
    if ((p >> 28) != 2u || (p & 3u) != 0u) return NULL;
    ldac_ctx_t *c = (ldac_ctx_t *)p;
    return (c->magic == LDAC_CTX_MAGIC) ? c : NULL;
}

static uint8_t active_custom_codec_kind(void) {
    uint32_t id = fw_get_curr_a2dp_device_id();
    if (id > 1u) id = 0u;
    uint8_t *dev = (uint8_t *)fw_get_bt_device(id);
    if (!dev) return CODEC_KIND_NONE;
    uint8_t *strm_wrap = *(uint8_t **)(dev + FW_OFF_DEV_STREAM);
    if (!strm_wrap) return CODEC_KIND_NONE;
    uint8_t *avdtp_strm = *(uint8_t **)(strm_wrap + 4);
    if (!avdtp_strm) return CODEC_KIND_NONE;
    uint8_t *codec = *(uint8_t **)(avdtp_strm + FW_OFF_STREAM_CODEC);
    if (!codec || codec[0] != 0xFFu) return CODEC_KIND_NONE;
    return classify_custom_elem(codec + 2);
}

uint32_t is_ldac_active_sep(void) {
    return (active_custom_codec_kind() != CODEC_KIND_NONE) ? 1u : 0u;
}

/* ============================ SUBSYSTEM A & H: Dynamic SEP Pool & Registration ============================ */

static const char sep_alloc_tag[] = "sep";

static void ensure_free_sep_node(void *stream_wrap) {
    uint8_t *avdtp_strm = *(uint8_t **)((uint8_t *)stream_wrap + 4);
    if (!avdtp_strm) return;
    uint8_t *node = *(uint8_t **)(avdtp_strm + FW_OFF_STREAM_LOCAL_SEPS);
    if (!node) return;
    uint8_t *tail = node;
    while (node) {
        if (node[2] == 0u) return; /* Free slot already exists */
        tail = node;
        node = *(uint8_t **)(node + 0x14);
    }
    /* Append a freshly allocated 24-byte avdtp_sep_t node from cobuf */
    uint8_t *extra = (uint8_t *)fw_cobuf_malloc(0x18u, sep_alloc_tag, 1u);
    if (!extra) return;
    fw_memset(extra, 0, 0x18u);
    *(uint8_t **)(tail + 0x14) = extra;
}

static void register_one_custom_sep(void *stream, const bes_avdtp_codec_t *codec, uint32_t prio) {
    ensure_free_sep_node(stream);
    fw_btif_a2dp_register(
        stream, 1u /* SINK */, codec, NULL, prio,
        (const void *)(uintptr_t)FW_FN_SEP_CALLBACK_IBUS
    );
}

void ldac_register_sep_hook(uint32_t dev_id) {
    fw_scalable_sep_wrapper(dev_id);
    uint8_t *dev = (uint8_t *)fw_get_bt_device(dev_id);
    if (!dev) return;
    void *stream = *(void **)(dev + FW_OFF_DEV_STREAM);
    if (!stream) return;
#if FW_ENABLE_LDAC
    register_one_custom_sep(stream, &ldac_codec_const, 4u);
#endif
#if FW_ENABLE_APTX_HD
    register_one_custom_sep(stream, &aptx_hd_codec_const, 3u);
#endif
#if FW_ENABLE_APTX_CLASSIC
    register_one_custom_sep(stream, &aptx_codec_const, 2u);
#endif
}

/* Match ANY custom 0xFF vendor codec by 6-byte (VendorID, CodecID) in find_local_sep */
void *multi_find_local_sep_hook(void *local_seps, uint32_t codec_type, const uint8_t *elements) {
    if (codec_type == 0xFFu && classify_custom_elem(elements) != CODEC_KIND_NONE) {
        uint8_t *node = (uint8_t *)local_seps;
        while (node) {
            if (node[2] != 0u) {
                const uint8_t *c = *(const uint8_t *const *)(node + 8);
                if (c && c[0] == 0xFFu) {
                    uint32_t el_addr = (uint32_t)c[2] | ((uint32_t)c[3] << 8)
                                     | ((uint32_t)c[4] << 16) | ((uint32_t)c[5] << 24);
                    const uint8_t *el = (const uint8_t *)(uintptr_t)el_addr;
                    if (el
                     && el[0] == elements[0] && el[1] == elements[1]
                     && el[2] == elements[2] && el[3] == elements[3]
                     && el[4] == elements[4] && el[5] == elements[5]) {
                        return node;
                    }
                }
            }
            node = *(uint8_t **)(node + 0x14);
        }
        return NULL;
    }
    return fw_find_local_sep(local_seps, codec_type, elements);
}

/* Headerless L2CAP media packet hook for aptX Classic (standard Android/macOS/Windows has 0-byte RTP hdr) */
uint32_t multi_parse_media_hdr_hook(void *rtp_hdr, const void *parms, uint32_t flag) {
#if FW_ENABLE_APTX_CLASSIC
    if (active_custom_codec_kind() == CODEC_KIND_APTX_CLASSIC) {
        const uint8_t *p = (const uint8_t *)parms;
        uint16_t total_len = *(const uint16_t *)(p + 2);
        const uint8_t *data = *(const uint8_t *const *)(p + 0x0C);
        if (data && total_len >= 4u) {
            /* Detect rare RTP-wrapped aptX Classic vs standard raw headerless aptX Classic */
            int looks_rtp = (total_len >= 16u && data[0] == 0x80u
                          && (data[1] & 0x7Fu) == 0x60u && ((total_len - 12u) & 3u) == 0u);
            if (!looks_rtp) {
                bes_rtp_hdr_t *rh = (bes_rtp_hdr_t *)rtp_hdr;
                fw_memset(rh, 0, 20u);
                /* Compute deterministic 32-bit FNV-1a content hash into timestamp for TWS L+R sync */
                uint32_t h = 2166136261u;
                uint32_t n = (total_len < 24u) ? total_len : 24u;
                for (uint32_t i = 0u; i < n; i++) {
                    h ^= (uint32_t)data[i];
                    h *= 16777619u;
                }
                rh->timestamp = h ^ ((uint32_t)total_len << 20);
                ldac_ctx_t *c = get_ldac_ctx();
                if (c) {
                    rh->seq = ++c->aptx_rx_seq;
                }
                return 0u; /* Strip 0 bytes -> full raw aptX payload enters store_packet */
            }
        }
    }
#endif
    return fw_btif_a2dp_parse_media_header(rtp_hdr, parms, flag);
}

/* ============================ SUBSYSTEM B/C: Codec Config & 88.2 kHz ============================ */

static inline uint8_t ldac_sr_byte_to_enum(uint8_t sr_mask) {
    if (sr_mask & 0x04u) return 0x08u; /* 96.0 kHz */
    if (sr_mask & 0x08u) return 0x04u; /* 88.2 kHz */
    if (sr_mask & 0x20u) return 0x20u; /* 44.1 kHz */
    return 0x10u;                      /* 48.0 kHz */
}

static inline uint8_t aptx_sr_byte_to_enum(uint8_t sr_ch_byte) {
    if (sr_ch_byte & 0x10u) return 0x10u; /* 48.0 kHz */
    if (sr_ch_byte & 0x20u) return 0x20u; /* 44.1 kHz */
    return 0x10u;
}

void ldac_parse_scalable_hook(uint32_t dev_id, const uint8_t *elem) {
    uint8_t kind = classify_custom_elem(elem);
    if (kind == CODEC_KIND_NONE) {
        fw_a2dp_parse_scalable_config(dev_id, elem);
        return;
    }
    uint8_t *dev = (uint8_t *)fw_get_bt_device(dev_id);
    if (dev) {
        dev[0x3F] = (kind == CODEC_KIND_LDAC) ? ldac_sr_byte_to_enum(elem[6]) : aptx_sr_byte_to_enum(elem[6]);
        dev[0x40] = 24u;
        dev[0x42] = 2u;
    }
    /* Enable 3M EDR ACL packet types via BES vendor HCI cmd 0xFCA9 for LDAC & aptX HD */
    if (kind == CODEC_KIND_LDAC || kind == CODEC_KIND_APTX_HD) {
        uint32_t d = (dev_id > 1u) ? 0u : dev_id;
        uint8_t *d2 = (uint8_t *)fw_get_bt_device(d);
        if (d2 && d2[6]) {
            void *rem = *(void **)(d2 + 0x0C);
            if (rem) {
                uint16_t h = fw_btif_me_get_acl_conn_handle(rem);
                if (h >= 0x80u && h <= 0x83u) {
                    uint8_t cmd[3] = { (uint8_t)h, 0x00u, 0x70u };
                    fw_bt_drv_send_hci_cmd(0xFCA9u, cmd, 3u);
                }
            }
        }
    }
}

#ifdef FW_HAS_TW_PARSE
uint32_t ldac_tw_parse_sr_hook(const uint8_t *elem) {
    uint8_t kind = classify_custom_elem(elem);
    if (kind == CODEC_KIND_LDAC) {
        return (uint32_t)ldac_sr_byte_to_enum(elem[6]);
    }
    if (kind != CODEC_KIND_NONE) {
        return (uint32_t)aptx_sr_byte_to_enum(elem[6]);
    }
    return fw_tw_core_parse_sr(elem);
}

uint32_t ldac_tw_parse_bits_hook(uint32_t r0, const uint8_t *elem) {
    if (classify_custom_elem(elem) != CODEC_KIND_NONE) {
        return 24u;
    }
    return fw_tw_core_parse_bits(r0, elem);
}
#endif

uint32_t ldac_sr_to_hz_hook(uint32_t sr_enum) {
    if (sr_enum == 4u) return 88200u;
    return fw_a2dp_sample_rate_to_hz(sr_enum);
}

int ldac_set_sr_hook(uint32_t sr_enum) {
    if (sr_enum != 4u) {
        return fw_a2dp_set_sample_rate_and_bits(sr_enum);
    }
    volatile uint8_t *sr_e = (volatile uint8_t *)(uintptr_t)FW_RAM_BT_AUDIO_SR_ENUM;
    volatile uint32_t *sr_hz = (volatile uint32_t *)(uintptr_t)FW_RAM_BT_AUDIO_SR_HZ;
    if (*sr_e != 4u) {
        *sr_hz = 88200u;
        uint32_t *cfg = NULL;
        if (fw_af_stream_get_cfg(0u, 0u, &cfg, 1u) == 0 && cfg) {
            cfg[1] = 88200u;
            fw_af_stream_update_dma_buffer(0u, 0u, cfg);
        }
        *sr_e = 4u;
    }
    return 0;
}

void *ldac_find_local_codec_hook(void *codec, void *arg1) {
    if ((uintptr_t)codec == (uintptr_t)FW_RAM_SCALABLE_CODEC_STRUCT) {
        const uint8_t *p = (const uint8_t *)(uintptr_t)(FW_RAM_LOCAL_CODEC_ELEM_BASE + 2u);
        uint32_t el_addr = (uint32_t)p[0] | ((uint32_t)p[1] << 8)
                         | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
#if FW_ENABLE_LDAC
        if (el_addr == (uint32_t)(uintptr_t)ldac_elements) {
            codec = (void *)&ldac_codec_const;
        } else
#endif
#if FW_ENABLE_APTX_HD
        if (el_addr == (uint32_t)(uintptr_t)aptx_hd_elements) {
            codec = (void *)&aptx_hd_codec_const;
        } else
#endif
#if FW_ENABLE_APTX_CLASSIC
        if (el_addr == (uint32_t)(uintptr_t)aptx_elements) {
            codec = (void *)&aptx_codec_const;
        } else
#endif
        if (el_addr == 0u) {
            codec = NULL;
        }
    }
    return fw_a2dp_find_local_codec(codec, arg1);
}

/* ============================ SUBSYSTEM G: Delay Report, L2CAP MTU, PLL, RF ============================ */

void ldac_delay_report_hook(uint8_t *stream, uint16_t delay_ms) {
    if (stream) {
        uint8_t *codec = *(uint8_t **)(stream + FW_OFF_STREAM_CODEC);
        if (codec && codec[0] == 0xFFu) {
            uint8_t kind = classify_custom_elem(codec + 2);
            if (kind == CODEC_KIND_LDAC) {
                uint16_t tms = *(volatile uint16_t *)(uintptr_t)FW_RAM_A2DP_TARGET_MS;
                delay_ms = (tms >= 200u && tms <= 280u) ? (uint16_t)(tms + 30u) : 230u;
            } else if (kind == CODEC_KIND_APTX_HD) {
                delay_ms = 175u;
            } else if (kind == CODEC_KIND_APTX_CLASSIC) {
                delay_ms = 155u;
            }
        }
    }
    fw_avdtp_send_delay_report(stream, delay_ms);
}

uint32_t ldac_tws_pll_window_hook(uint32_t win) {
    if (get_ldac_ctx() || is_ldac_active_sep()) {
        uint32_t hz = *(volatile uint32_t *)(uintptr_t)FW_RAM_BT_AUDIO_SR_HZ;
        win = (hz > 48000u) ? 50u : 25u;
    }
    return fw_set_tws_pll_window(win);
}

void ldac_l2cap_mtu_hook(uint8_t *chnl, void *list) {
    if (*(uint16_t *)(chnl + 0x1A) == 0x0019u) {
        *(uint16_t *)(chnl + 0x14) = 0x03F0u;
        *(uint16_t *)(chnl + 0x50) = 0x03F0u;
        chnl[0x2B] = 0xF0u;
        chnl[0x2C] = 0x03u;
    }
    fw_l2cap_add_channel(chnl, list);
}

#ifdef FW_HAS_RX_GAIN_3M
static const uint8_t ldac_rx_gain_3m_tbl[30] = {
    0xAD, 0xAF, 0xB1, 0xB3, 0xB7, 0xB9, 0xBC, 0xBE, 0xC1, 0xC3, 0xC6, 0xC8, 0xD9, 0xDB, 0x7F,
    0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F
};

void ldac_rx_gain_ths_3m_hook(void) {
    volatile uint32_t *ctx = (volatile uint32_t *)(uintptr_t)FW_RAM_BT_DRV_REG_OP_CTX;
    uint32_t reg = (uint32_t)FW_RAM_BT_DRV_RX_GAIN_3M_REG;
    if (ctx[0x98 / 4] != reg + 0x20u) return;
    if (ctx[0] == 0u) {
        fw_bt_drv_reg_op_enter();
    }
    ctx[0] = ctx[0] + 1u;
    fw_memcpy((void *)(uintptr_t)reg, ldac_rx_gain_3m_tbl, 30u);
    ctx[0] = ctx[0] - 1u;
    if (ctx[0] == 0u) {
        fw_bt_drv_reg_op_exit();
    }
}
#endif

/* ============================ SUBSYSTEM F: Jitter Buffer, Trigger & Sync ============================ */

void ldac_preparse_drop_hook(uint32_t a, uint32_t b) {
    if (get_ldac_ctx() || is_ldac_active_sep()) return;
    fw_a2dp_preparse_drop(a, b);
}

#ifdef FW_HAS_PRE_FILL
void ldac_pre_fill_hook(void) {
    if (get_ldac_ctx()) return;
    fw_a2dp_pre_fill();
}
#endif

static uint32_t calc_ldac_trig_delay_us(const ldac_ctx_t *c) {
    uint32_t sr = c->sample_rate;
    uint32_t ns = c->frame_samples;
    if (sr < 44100u || ns == 0u) {
        sr = 48000u;
        ns = 256u;
    }
    uint32_t frames;
    if (c->codec_kind == CODEC_KIND_LDAC) {
        frames = (sr == 44100u || sr == 88200u) ? 69u : 75u;
        uint16_t dmut = *(volatile uint16_t *)(uintptr_t)FW_RAM_A2DP_DEST_PACKET_MUT;
        if (dmut >= 60u && dmut <= 112u) frames = dmut;
    } else {
        uint16_t dmut = *(volatile uint16_t *)(uintptr_t)FW_RAM_A2DP_DEST_PACKET_MUT;
        frames = (dmut >= 6u && dmut <= 48u) ? dmut : 14u;
    }
    uint32_t samples = frames * ns;
    if (samples > 1024u) samples -= 1024u;
    uint32_t sr100 = sr / 100u;
    uint32_t us = (samples * 10000u) / sr100;

    float chop = fw_a2dp_get_chopping_ratio();
    if (chop > 1.01f) {
        if (chop > 1.45f) chop = 1.45f;
        us = (uint32_t)((float)us * chop);
    }
    if (us > 300000u) us = 300000u;
    return us;
}

void ldac_trig_delay_hook(uint32_t delay_us) {
    ldac_ctx_t *c = get_ldac_ctx();
    if (c) {
        delay_us = calc_ldac_trig_delay_us(c);
    }
    fw_a2dp_trigger_delay_set(delay_us);
}

#ifdef FW_HAS_TRIG_DELAY_PLUS400
void ldac_trig_delay_plus400_hook(uint32_t delay_us) {
    ldac_ctx_t *c = get_ldac_ctx();
    if (c) {
        delay_us = calc_ldac_trig_delay_us(c) + 400000u;
    }
    fw_a2dp_trigger_delay_set(delay_us);
}
#endif

static inline void clamp_custom_target_ms(uint32_t *ms) {
    uint8_t kind = active_custom_codec_kind();
    ldac_ctx_t *c = get_ldac_ctx();
    if (c) kind = c->codec_kind;
    uint32_t lo = (kind == CODEC_KIND_LDAC) ? 200u : 120u;
    uint32_t hi = (kind == CODEC_KIND_LDAC) ? 280u : 220u;
    if (*ms < lo) *ms = lo;
    if (*ms > hi) *ms = hi;
}

int ldac_target_ms_hook(uint32_t ms) {
    if (get_ldac_ctx() || is_ldac_active_sep()) {
        clamp_custom_target_ms(&ms);
        if (*(volatile uint16_t *)(uintptr_t)FW_RAM_A2DP_TARGET_MS == (uint16_t)ms) {
            return 0;
        }
    }
    return fw_a2dp_set_target_jitter_buf(ms);
}

int ldac_target_ms_inner_hook(uint32_t ms) {
    if (get_ldac_ctx() || is_ldac_active_sep()) {
        clamp_custom_target_ms(&ms);
        if (*(volatile uint16_t *)(uintptr_t)FW_RAM_A2DP_TARGET_MS == (uint16_t)ms) {
            return 0;
        }
    }
    return fw_a2dp_set_target_jitter_buf_inner(ms);
}

/* ============================ SUBSYSTEM E: Unified Audio Decoder VTable ============================ */

int ldac_vtable_init(const uint8_t *cfg, void *audio_ctx) {
    *(void *volatile *)(uintptr_t)FW_RAM_SCALABLE_CTX_PTR = audio_ctx;
    if (cfg) {
        fw_memcpy((void *)(uintptr_t)FW_RAM_SCALABLE_CONFIG, cfg, 20u);
    }

    ldac_ctx_t *c = get_ldac_ctx();
    uint8_t kind = c ? c->codec_kind : active_custom_codec_kind();
    uint32_t sr = (kind == CODEC_KIND_LDAC) ? 96000u : 48000u;
    uint8_t bits = 24u;
    if (cfg) {
        sr = *(const uint32_t *)cfg;
        bits = cfg[5];
    }

    uint16_t ns;
    uint8_t freq;
    if (kind == CODEC_KIND_LDAC) {
        ns   = (sr > 48000u) ? 256u : 128u;
        freq = (sr > 48000u) ? 0x13u : 0x0Fu;
    } else {
        /* Default aptX pkt sample estimate until first packet arrives (432 for HD, 512 for Classic) */
        ns   = (kind == CODEC_KIND_APTX_HD) ? 432u : 512u;
        freq = 0x0Fu;
    }

    if (c) {
        c->codec_kind     = kind;
        c->sample_rate    = sr;
        c->frame_samples  = ns;
        c->bits_depth     = bits;
        c->seq_valid      = 0u;
        c->total_frames   = 0u;
        c->last_seq       = 0u;
        c->last_subseq    = 0u;
        c->last_total_sub = 0u;
        c->need_xfade     = 0u;
        c->prev_l         = 0;
        c->prev_r         = 0;
        c->frag_len       = 0u;
        c->frag_active    = 0u;
        c->aptx_rx_seq    = 0u;
        c->cw_bytes       = (kind == CODEC_KIND_APTX_HD) ? 6u : 4u;
#if FW_ENABLE_LDAC
        if (kind == CODEC_KIND_LDAC) {
            fw_memset(&c->dec.ldac, 0, sizeof(c->dec.ldac));
        }
#endif
#if FW_ENABLE_APTX_HD || FW_ENABLE_APTX_CLASSIC
        if (kind == CODEC_KIND_APTX_HD || kind == CODEC_KIND_APTX_CLASSIC) {
            aptx_dec_init(&c->dec.aptx, (kind == CODEC_KIND_APTX_HD) ? 1u : 0u);
        }
#endif
        *(volatile uint8_t *)(uintptr_t)FW_RAM_A2DP_SYSFREQ_MIN     = freq;
        *(volatile uint8_t *)(uintptr_t)FW_RAM_A2DP_SYSFREQ_REQ_VAL = freq;
        fw_app_sysfreq_req(FW_SYSFREQ_USER_A2DP, freq);
    }

    uint32_t frames;
    uint32_t tms;
    if (kind == CODEC_KIND_LDAC) {
        int is_44k = (sr == 44100u || sr == 88200u);
        frames = is_44k ? 69u : 75u;
        tms = 200u;
        float chop = fw_a2dp_get_chopping_ratio();
        if (chop > 1.01f) {
            if (chop > 1.40f) chop = 1.40f;
            uint32_t max_f = is_44k ? 97u : 105u;
            uint32_t scaled_f = (uint32_t)((float)frames * chop + 0.5f);
            frames = (scaled_f < max_f) ? scaled_f : max_f;
            uint32_t scaled_ms = (uint32_t)(200.0f * chop + 0.5f);
            tms = (scaled_ms < 280u) ? scaled_ms : 280u;
        }
    } else if (kind == CODEC_KIND_APTX_HD) {
        frames = 16u; /* ~144 ms @ 432 samples/pkt */
        tms    = 144u;
    } else {
        frames = 12u; /* ~128 ms @ 512 samples/pkt */
        tms    = 130u;
    }

    *(volatile uint16_t *)(uintptr_t)FW_RAM_A2DP_DEST_PACKET_MUT = (uint16_t)frames;
    *(volatile uint16_t *)(uintptr_t)FW_RAM_A2DP_AVG_PACKET_MUT  = (uint16_t)frames;
    *(volatile uint16_t *)(uintptr_t)FW_RAM_A2DP_TARGET_MS       = (uint16_t)tms;
    *(volatile uint8_t  *)(uintptr_t)FW_RAM_A2DP_SBM_FLAG        = 0u;

    bes_lastframe_info_t *lfi = (bes_lastframe_info_t *)(uintptr_t)FW_RAM_SCALABLE_LASTFRAME_INFO;
    fw_memset(lfi, 0, sizeof(*lfi));
    if (cfg) {
        fw_memcpy(lfi->stream_cfg, cfg, 20u);
    }
    lfi->frame_samples  = ns;
    lfi->decoded_frames = ns;
    fw_lastframe_info_set(lfi);
    return 0;
}

int ldac_vtable_deinit(void) {
    ldac_ctx_t *volatile *slot = (ldac_ctx_t *volatile *)(uintptr_t)FW_RAM_LDAC_CTX_SLOT;
    ldac_ctx_t *c = *slot;
    if (c && c->magic == LDAC_CTX_MAGIC) {
        c->magic = 0u;
        fw_a2dp_audio_heap_free(c);
    }
    *slot = NULL;
    *(volatile uint16_t *)(uintptr_t)FW_RAM_A2DP_TARGET_MS       = 0xFFFFu;
    *(volatile uint8_t  *)(uintptr_t)FW_RAM_A2DP_SBM_FLAG        = 0u;
    *(volatile uint8_t  *)(uintptr_t)FW_RAM_A2DP_SYSFREQ_MIN     = 7u;
    *(volatile uint8_t  *)(uintptr_t)FW_RAM_A2DP_SYSFREQ_REQ_VAL = 0u;
    fw_app_sysfreq_req(FW_SYSFREQ_USER_A2DP, 0u);
    return 0;
}

int ldac_vtable_preparse_packet(const bes_rtp_hdr_t *hdr) {
    ldac_ctx_t *c = get_ldac_ctx();
    uint32_t ns = (c && c->frame_samples) ? c->frame_samples : 256u;
    bes_lastframe_info_t *lfi = (bes_lastframe_info_t *)(uintptr_t)FW_RAM_SCALABLE_LASTFRAME_INFO;
    lfi->seq            = hdr->seq;
    lfi->timestamp      = hdr->timestamp;
    lfi->subseq         = 0u;
    lfi->total_sub      = 0u;
    lfi->frame_samples  = ns;
    lfi->decoded_frames = ns;
    lfi->total_frames   = 0u;
    lfi->list_samples   = 0u;
    fw_lastframe_info_set(lfi);
    return 0;
}

#if FW_ENABLE_LDAC
static inline uint32_t ldac_frame_total_bytes(const uint8_t *p) {
    uint32_t flen_m1 = (((uint32_t)(p[1] & 0x07u)) << 6) | ((uint32_t)p[2] >> 2);
    return flen_m1 + 4u;
}
#endif

int ldac_vtable_store_packet(const bes_rtp_hdr_t *hdr, const uint8_t *buf, uint32_t len) {
    if (!hdr || !buf || len < 2u) return -1;
    uint8_t *audio_ctx = *(uint8_t *volatile *)(uintptr_t)FW_RAM_SCALABLE_CTX_PTR;
    if (!audio_ctx) return -1;
    void *list = *(void **)(audio_ctx + FW_OFF_CTX_INPUT_LIST);
    if (!list) return -1;

    ldac_ctx_t *c = get_ldac_ctx();
    uint8_t kind = c ? c->codec_kind : active_custom_codec_kind();

#if FW_ENABLE_APTX_HD || FW_ENABLE_APTX_CLASSIC
    if (kind == CODEC_KIND_APTX_HD || kind == CODEC_KIND_APTX_CLASSIC) {
        uint32_t cw_b = (kind == CODEC_KIND_APTX_HD) ? 6u : 4u;
        uint32_t n_cw = len / cw_b;
        if (n_cw == 0u) return -1;
        uint32_t clean_len = n_cw * cw_b;
        if (fw_a2dp_audio_list_length(list) >= 48u) return -4;

        bes_pkt_hdr_t *pkt = (bes_pkt_hdr_t *)fw_a2dp_audio_heap_malloc(clean_len + sizeof(bes_pkt_hdr_t));
        if (!pkt) return -3;
        uint8_t *dst = (uint8_t *)(pkt + 1);
        fw_memcpy(dst, buf, clean_len);
        pkt->seq        = hdr->seq;
        pkt->pad0       = 0u;
        pkt->timestamp  = hdr->timestamp;
        pkt->subseq     = 0u;
        pkt->total_sub  = 1u;
        pkt->buffer     = dst;
        pkt->buffer_len = clean_len;
        pkt->valid      = 1u;
        pkt->pad1[0] = pkt->pad1[1] = pkt->pad1[2] = 0u;
        if (c) {
            c->frame_samples = (uint16_t)(n_cw * 4u);
        }
        fw_a2dp_audio_list_append(list, pkt);
        return 0;
    }
#endif

#if FW_ENABLE_LDAC
    uint16_t seq = hdr->seq;
    uint32_t ts  = hdr->timestamp;
    uint8_t rtp_hdr = buf[0];
    const uint8_t *pay = buf + 1;
    uint32_t pay_len = len - 1u;

    if (rtp_hdr & 0x80u) {
        if (!c) return -1;
        if (rtp_hdr & 0x40u) {
            c->frag_len = 0u;
            c->frag_active = 1u;
        } else if (!c->frag_active) {
            return 0;
        }
        if ((uint32_t)c->frag_len + pay_len > sizeof(c->frag_buf)) {
            c->frag_active = 0u;
            c->frag_len = 0u;
            return -1;
        }
        fw_memcpy(c->frag_buf + c->frag_len, pay, pay_len);
        c->frag_len = (uint16_t)(c->frag_len + pay_len);
        if (!(rtp_hdr & 0x20u)) return 0;

        uint32_t flen = c->frag_len;
        c->frag_active = 0u;
        c->frag_len = 0u;
        if (flen < 4u || c->frag_buf[0] != 0xAAu) return -1;
        uint32_t fbytes = ldac_frame_total_bytes(c->frag_buf);
        if (fbytes > flen) return -1;

        uint32_t q_lim = (fbytes > 250u) ? 0x88u : 0xA0u;
        if (fw_a2dp_audio_list_length(list) + 1u >= q_lim) return -4;

        bes_pkt_hdr_t *pkt = (bes_pkt_hdr_t *)fw_a2dp_audio_heap_malloc(fbytes + sizeof(bes_pkt_hdr_t) + 4u);
        if (!pkt) return -3;
        uint8_t *dst = (uint8_t *)(pkt + 1);
        fw_memcpy(dst, c->frag_buf, fbytes);
        dst[fbytes] = 0; dst[fbytes + 1] = 0; dst[fbytes + 2] = 0; dst[fbytes + 3] = 0;
        pkt->seq        = seq;
        pkt->pad0       = 0u;
        pkt->timestamp  = ts;
        pkt->subseq     = 0u;
        pkt->total_sub  = 1u;
        pkt->buffer     = dst;
        pkt->buffer_len = fbytes;
        pkt->valid      = 1u;
        pkt->pad1[0] = pkt->pad1[1] = pkt->pad1[2] = 0u;
        fw_a2dp_audio_list_append(list, pkt);
        return 0;
    }

    if (c) {
        c->frag_active = 0u;
        c->frag_len = 0u;
    }
    if (pay_len < 4u) return -1;

    uint32_t pos = 0u, count = 0u, max_fb = 0u;
    while (pos + 4u <= pay_len && count < 16u) {
        if (pay[pos] != 0xAAu) break;
        uint32_t fb = ldac_frame_total_bytes(pay + pos);
        if (pos + fb > pay_len) break;
        if (fb > max_fb) max_fb = fb;
        pos += fb;
        count++;
    }
    if (count == 0u) return -1;

    uint32_t q_lim = (max_fb > 250u) ? 0x88u : 0xA0u;
    if (fw_a2dp_audio_list_length(list) + count >= q_lim) return -4;

    pos = 0u;
    for (uint32_t idx = 0u; idx < count; idx++) {
        uint32_t fb = ldac_frame_total_bytes(pay + pos);
        bes_pkt_hdr_t *pkt = (bes_pkt_hdr_t *)fw_a2dp_audio_heap_malloc(fb + sizeof(bes_pkt_hdr_t) + 4u);
        if (!pkt) return -3;
        uint8_t *dst = (uint8_t *)(pkt + 1);
        fw_memcpy(dst, pay + pos, fb);
        dst[fb] = 0; dst[fb + 1] = 0; dst[fb + 2] = 0; dst[fb + 3] = 0;
        pkt->seq        = seq;
        pkt->pad0       = 0u;
        pkt->timestamp  = ts;
        pkt->subseq     = (uint16_t)idx;
        pkt->total_sub  = (uint16_t)count;
        pkt->buffer     = dst;
        pkt->buffer_len = fb;
        pkt->valid      = 1u;
        pkt->pad1[0] = pkt->pad1[1] = pkt->pad1[2] = 0u;
        fw_a2dp_audio_list_append(list, pkt);
        pos += fb;
    }
    return 0;
#else
    (void)kind;
    return -1;
#endif
}

void ldac_vtable_packet_free(void *pkt) {
    if (!pkt) return;
    fw_a2dp_audio_heap_free(pkt);
}

int ldac_vtable_synchronize_packet(const bes_headframe_info_t *target, uint32_t mask) {
    uint8_t *audio_ctx = *(uint8_t *volatile *)(uintptr_t)FW_RAM_SCALABLE_CTX_PTR;
    if (!audio_ctx || !target) return -6;
    void *list = *(void **)(audio_ctx + FW_OFF_CTX_INPUT_LIST);
    if (!list) return -6;

    ldac_ctx_t *c = get_ldac_ctx();
    if (c && c->codec_kind != CODEC_KIND_LDAC) {
        c->frag_len = 0u;
    }

    uint32_t n = fw_a2dp_audio_list_length(list);
    while (n-- > 0u) {
        void *node = fw_a2dp_audio_list_begin(list);
        if (!node) break;
        bes_pkt_hdr_t *pkt = (bes_pkt_hdr_t *)fw_a2dp_audio_list_node(node);
        if (!pkt) break;

        int match = 1;
        if (c && c->codec_kind == CODEC_KIND_APTX_CLASSIC) {
            /* Headerless aptX Classic syncs by deterministic packet content hash stored in timestamp */
            if (target->timestamp != 0u && pkt->timestamp != target->timestamp) match = 0;
        } else {
            if ((mask & 1u) && pkt->seq != target->seq) match = 0;
            if ((mask & 4u) && pkt->subseq != target->subseq) match = 0;
            if ((mask & 8u) && pkt->total_sub != target->total_sub) match = 0;
        }
        if (match) {
            if (c && c->codec_kind == CODEC_KIND_APTX_CLASSIC) {
                pkt->seq = target->seq;
            }
            return 0;
        }

        fw_a2dp_audio_list_remove(list, pkt);
    }
    return -6;
}

int ldac_vtable_convert_list_to_samples(uint32_t *out_samples) {
    uint8_t *audio_ctx = *(uint8_t *volatile *)(uintptr_t)FW_RAM_SCALABLE_CTX_PTR;
    void *list = audio_ctx ? *(void **)(audio_ctx + FW_OFF_CTX_INPUT_LIST) : NULL;
    ldac_ctx_t *c = get_ldac_ctx();
    uint32_t ns = (c && c->frame_samples) ? c->frame_samples : 256u;
    uint32_t cnt = list ? fw_a2dp_audio_list_length(list) : 0u;
    uint32_t total = cnt * ns;
    if (c && c->codec_kind != CODEC_KIND_LDAC && c->cw_bytes > 0u && c->frag_len > 0u) {
        uint32_t consumed = ((uint32_t)c->frag_len / c->cw_bytes) * 4u;
        total = (total > consumed) ? (total - consumed) : 0u;
    }
    if (out_samples) *out_samples = total;
    return 0;
}

int ldac_vtable_discards_samples(uint32_t samples) {
    uint8_t *audio_ctx = *(uint8_t *volatile *)(uintptr_t)FW_RAM_SCALABLE_CTX_PTR;
    void *list = audio_ctx ? *(void **)(audio_ctx + FW_OFF_CTX_INPUT_LIST) : NULL;
    ldac_ctx_t *c = get_ldac_ctx();
    if (!list) return -6;

#if FW_ENABLE_APTX_HD || FW_ENABLE_APTX_CLASSIC
    if (c && c->codec_kind != CODEC_KIND_LDAC && c->cw_bytes > 0u) {
        uint32_t cw_b = c->cw_bytes;
        uint32_t rem = samples;
        while (rem >= 4u) {
            void *node = fw_a2dp_audio_list_begin(list);
            if (!node) return -6;
            bes_pkt_hdr_t *pkt = (bes_pkt_hdr_t *)fw_a2dp_audio_list_node(node);
            if (!pkt) return -6;
            uint32_t avail_s = ((pkt->buffer_len - c->frag_len) / cw_b) * 4u;
            if (rem >= avail_s) {
                rem -= avail_s;
                c->frag_len = 0u;
                fw_a2dp_audio_list_remove(list, pkt);
            } else {
                uint32_t step_cw = rem >> 2;
                c->frag_len = (uint16_t)(c->frag_len + step_cw * cw_b);
                rem = 0u;
            }
        }
        return 0;
    }
#endif

    uint32_t ns = (c && c->frame_samples) ? c->frame_samples : 256u;
    if (ns == 0u) return -6;
    uint32_t frames = samples / ns;
    if (fw_a2dp_audio_list_length(list) < frames) return -6;
    for (uint32_t i = 0u; i < frames; i++) {
        void *node = fw_a2dp_audio_list_begin(list);
        if (!node) continue;
        void *pkt = fw_a2dp_audio_list_node(node);
        if (!pkt) continue;
        fw_a2dp_audio_list_remove(list, pkt);
    }
    return 0;
}

int ldac_vtable_headframe_info_get(bes_headframe_info_t *out) {
    uint8_t *audio_ctx = *(uint8_t *volatile *)(uintptr_t)FW_RAM_SCALABLE_CTX_PTR;
    void *list = audio_ctx ? *(void **)(audio_ctx + FW_OFF_CTX_INPUT_LIST) : NULL;
    if (list && fw_a2dp_audio_list_length(list) > 0u) {
        void *node = fw_a2dp_audio_list_begin(list);
        if (node) {
            bes_pkt_hdr_t *pkt = (bes_pkt_hdr_t *)fw_a2dp_audio_list_node(node);
            if (pkt) {
                out->seq       = pkt->seq;
                out->pad       = 0u;
                out->timestamp = pkt->timestamp;
                out->subseq    = pkt->subseq;
                out->total_sub = pkt->total_sub;
                return 0;
            }
        }
    }
    fw_memset(out, 0, sizeof(*out));
    return 0;
}

/* ============================ SUBSYSTEM E: Cross-Core (cc_*) Hooks & PLC ============================ */

int ldac_cc_init_hook(uint32_t codec_type, void *a1, const uint8_t *cfg, void *a3) {
    ldac_ctx_t *volatile *slot = (ldac_ctx_t *volatile *)(uintptr_t)FW_RAM_LDAC_CTX_SLOT;
    uint8_t kind = active_custom_codec_kind();
    if (codec_type != 8u || kind == CODEC_KIND_NONE) {
        *slot = NULL;
        return fw_a2dp_audio_cc_init(codec_type, a1, (void *)cfg, a3);
    }

    *(volatile uint16_t *)(uintptr_t)FW_RAM_A2DP_SEQ_INIT       = 0xFFFFu;
    *(volatile uint8_t  *)(uintptr_t)FW_RAM_A2DP_CC_INITED_FLAG = 0u;

    ldac_ctx_t *c = (ldac_ctx_t *)fw_a2dp_audio_heap_malloc(sizeof(ldac_ctx_t));
    if (!c) return 0;
    fw_memset(c, 0, sizeof(ldac_ctx_t));
    c->magic      = LDAC_CTX_MAGIC;
    c->codec_kind = kind;

    uint32_t sr   = cfg ? *(const uint32_t *)cfg : ((kind == CODEC_KIND_LDAC) ? 96000u : 48000u);
    uint8_t  bits = cfg ? cfg[5] : 24u;
    uint16_t ns;
    uint8_t  freq;
    if (kind == CODEC_KIND_LDAC) {
        ns   = (sr > 48000u) ? 256u : 128u;
        freq = (sr > 48000u) ? 0x13u : 0x0Fu;
    } else {
        ns   = (kind == CODEC_KIND_APTX_HD) ? 432u : 512u;
        freq = 0x0Fu;
        c->cw_bytes = (kind == CODEC_KIND_APTX_HD) ? 6u : 4u;
#if FW_ENABLE_APTX_HD || FW_ENABLE_APTX_CLASSIC
        aptx_dec_init(&c->dec.aptx, (kind == CODEC_KIND_APTX_HD) ? 1u : 0u);
#endif
    }

    c->sample_rate   = sr;
    c->frame_samples = ns;
    c->bits_depth    = bits;
    *slot = c;

    *(volatile uint8_t *)(uintptr_t)FW_RAM_A2DP_SYSFREQ_MIN     = freq;
    *(volatile uint8_t *)(uintptr_t)FW_RAM_A2DP_SYSFREQ_REQ_VAL = freq;
    fw_app_sysfreq_req(FW_SYSFREQ_USER_A2DP, freq);
    return 0;
}

void *ldac_cc_vtable_memcpy_hook(void *dst, const void *src, uint32_t n) {
    if (get_ldac_ctx()) {
        src = ldac_audio_decoder_vtable;
    }
    return fw_memcpy(dst, src, n);
}

void ldac_cc_deinit_hook(void) {
    if (get_ldac_ctx()) return;
    fw_a2dp_audio_cc_deinit();
}

void ldac_cc_sync_hook(void) {
    if (get_ldac_ctx()) return;
    fw_a2dp_audio_cc_sync();
}

void ldac_cc_reset_hook(uint32_t a0, uint32_t a1, uint32_t a2) {
    if (get_ldac_ctx()) return;
    fw_a2dp_audio_cc_reset(a0, a1, a2);
}

static void ldac_plc_fadeout(uint8_t *out, uint32_t nsamp, uint32_t bits, int32_t *pl, int32_t *pr) {
    int32_t l = *pl;
    int32_t r = *pr;
    uint32_t fade = (nsamp < 64u) ? nsamp : 64u;
    if (bits == 24u) {
        int32_t *p32 = (int32_t *)out;
        for (uint32_t i = 0u; i < fade; i++) {
            l -= (l >> 4);
            r -= (r >> 4);
            if (l > -16 && l < 16) l = 0;
            if (r > -16 && r < 16) r = 0;
            p32[i * 2]     = l;
            p32[i * 2 + 1] = r;
        }
        if (nsamp > fade) {
            fw_memset(p32 + fade * 2u, 0, (nsamp - fade) * 8u);
            l = 0; r = 0;
        }
    } else {
        int16_t *p16 = (int16_t *)out;
        for (uint32_t i = 0u; i < fade; i++) {
            l -= (l >> 4);
            r -= (r >> 4);
            if (l > -16 && l < 16) l = 0;
            if (r > -16 && r < 16) r = 0;
            p16[i * 2]     = (int16_t)l;
            p16[i * 2 + 1] = (int16_t)r;
        }
        if (nsamp > fade) {
            fw_memset(p16 + fade * 2u, 0, (nsamp - fade) * 4u);
            l = 0; r = 0;
        }
    }
    *pl = l;
    *pr = r;
}

static void apply_xfade_and_record(uint8_t *dst, uint32_t ncur, uint32_t bits, ldac_ctx_t *c) {
    if (ncur == 0u) return;
    if (c->need_xfade) {
        uint32_t xf = (ncur < 64u) ? ncur : 64u;
        int32_t pl = c->prev_l, pr = c->prev_r;
        if (bits == 24u) {
            int32_t *p32 = (int32_t *)dst;
            for (uint32_t i = 0u; i < xf; i++) {
                int32_t w = (int32_t)i;
                int32_t iw = 64 - w;
                p32[i * 2]     = (p32[i * 2]     * w + pl * iw) >> 6;
                p32[i * 2 + 1] = (p32[i * 2 + 1] * w + pr * iw) >> 6;
            }
        } else {
            int16_t *p16 = (int16_t *)dst;
            for (uint32_t i = 0u; i < xf; i++) {
                int32_t w = (int32_t)i;
                int32_t iw = 64 - w;
                p16[i * 2]     = (int16_t)((p16[i * 2]     * w + pl * iw) >> 6);
                p16[i * 2 + 1] = (int16_t)((p16[i * 2 + 1] * w + pr * iw) >> 6);
            }
        }
        c->need_xfade = 0u;
    }
    if (bits == 24u) {
        int32_t *p32 = (int32_t *)dst;
        c->prev_l = p32[(ncur - 1u) * 2u];
        c->prev_r = p32[(ncur - 1u) * 2u + 1u];
    } else {
        int16_t *p16 = (int16_t *)dst;
        c->prev_l = p16[(ncur - 1u) * 2u];
        c->prev_r = p16[(ncur - 1u) * 2u + 1u];
    }
}

#if FW_ENABLE_APTX_HD || FW_ENABLE_APTX_CLASSIC
static int decode_aptx_stream(ldac_ctx_t *c, void *list, uint8_t *out, uint32_t out_len, uint32_t bits) {
    uint32_t shift = (bits == 24u) ? 3u : 2u;
    uint32_t need_samples = out_len >> shift;
    uint32_t produced_samples = 0u;
    uint32_t cw_b = c->cw_bytes;
    if (cw_b == 0u || need_samples < 4u) {
        fw_memset(out, 0, out_len);
        return -5;
    }

    bes_lastframe_info_t *lfi = (bes_lastframe_info_t *)(uintptr_t)FW_RAM_SCALABLE_LASTFRAME_INFO;

    while (produced_samples + 4u <= need_samples) {
        void *node = fw_a2dp_audio_list_begin(list);
        if (!node) break;
        bes_pkt_hdr_t *pkt = (bes_pkt_hdr_t *)fw_a2dp_audio_list_node(node);
        if (!pkt) break;

        if (c->frag_len == 0u && c->seq_valid && c->codec_kind == CODEC_KIND_APTX_HD) {
            if (pkt->seq != (uint16_t)(c->last_seq + 1u)) {
                aptx_dec_init(&c->dec.aptx, 1u);
                c->need_xfade = 1u;
            }
        }

        uint32_t rem_bytes = (pkt->buffer_len > c->frag_len) ? (pkt->buffer_len - c->frag_len) : 0u;
        uint32_t avail_cw = rem_bytes / cw_b;
        if (avail_cw == 0u) {
            c->frag_len = 0u;
            fw_a2dp_audio_list_remove_free(pkt);
            continue;
        }
        uint32_t want_cw = (need_samples - produced_samples) >> 2;
        uint32_t take_cw = (avail_cw < want_cw) ? avail_cw : want_cw;

        uint8_t *dst = out + (produced_samples << shift);
        uint32_t got_s = aptx_dec_decode_cws(
            &c->dec.aptx,
            pkt->buffer + c->frag_len,
            take_cw,
            (bits == 24u) ? (int32_t *)dst : NULL,
            (bits == 24u) ? NULL : (int16_t *)dst
        );
        apply_xfade_and_record(dst, got_s, bits, c);

        produced_samples += got_s;
        c->frag_len = (uint16_t)(c->frag_len + take_cw * cw_b);

        if ((uint32_t)c->frag_len + cw_b > pkt->buffer_len) {
            c->last_seq       = pkt->seq;
            c->last_subseq    = 0u;
            c->last_total_sub = 1u;
            c->seq_valid      = 1u;
            c->total_frames++;
            c->frag_len       = 0u;

            uint32_t pkt_s = (pkt->buffer_len / cw_b) * 4u;
            lfi->seq            = pkt->seq;
            lfi->timestamp      = pkt->timestamp;
            lfi->subseq         = 0u;
            lfi->total_sub      = 1u;
            lfi->frame_samples  = pkt_s;
            lfi->decoded_frames = pkt_s;
            lfi->total_frames   = c->total_frames;
            uint32_t rem_pkts   = fw_a2dp_audio_list_length(list);
            lfi->list_samples   = (rem_pkts > 0u) ? (rem_pkts - 1u) : 0u;
            fw_lastframe_info_set(lfi);
            fw_a2dp_audio_list_remove_free(pkt);
        }
    }

    uint32_t produced_bytes = produced_samples << shift;
    if (produced_bytes < out_len) {
        uint32_t rem_samp = (out_len - produced_bytes) >> shift;
        ldac_plc_fadeout(out + produced_bytes, rem_samp, bits, &c->prev_l, &c->prev_r);
        c->need_xfade = 1u;
        if (produced_samples == 0u) {
            aptx_dec_init(&c->dec.aptx, (c->codec_kind == CODEC_KIND_APTX_HD) ? 1u : 0u);
            c->seq_valid = 0u;
        }
    }
    return (produced_samples > 0u) ? 0 : -5;
}
#endif

int ldac_cc_decode_frame_hook(uint32_t a0, uint32_t a1, uint32_t a2, uint8_t *out, uint32_t out_len) {
    ldac_ctx_t *c = get_ldac_ctx();
    if (!c) {
        return fw_a2dp_audio_cc_decode_frame(a0, a1, a2, out, out_len);
    }

    if (c->sample_rate > 48000u) {
        volatile uint8_t *req = (volatile uint8_t *)(uintptr_t)FW_RAM_A2DP_SYSFREQ_REQ_VAL;
        if (*req < 0x13u) {
            *req = 0x13u;
            fw_app_sysfreq_req(FW_SYSFREQ_USER_A2DP, 0x13u);
        }
    }

    if (!out || out_len == 0u) return -5;

    uint8_t *ctx_r4 = (uint8_t *)(uintptr_t)FW_RAM_A2DP_AUDIO_CTX_R4;
    void *list = *(void **)(ctx_r4 + FW_OFF_CTX_INPUT_LIST);
    if (!list) return -5;

    uint32_t bits = *(volatile uint8_t *)(uintptr_t)FW_RAM_A2DP_BITS_DEPTH;

#if FW_ENABLE_APTX_HD || FW_ENABLE_APTX_CLASSIC
    if (c->codec_kind == CODEC_KIND_APTX_HD || c->codec_kind == CODEC_KIND_APTX_CLASSIC) {
        return decode_aptx_stream(c, list, out, out_len, bits);
    }
#endif

#if FW_ENABLE_LDAC
    uint32_t shift = (bits == 24u) ? 3u : 2u;
    uint32_t ns = c->frame_samples;
    if (ns == 0u || (ns << shift) > out_len) {
        fw_memset(out, 0, out_len);
        return -5;
    }

    uint32_t frame_bytes = ns << shift;
    uint32_t max_frames  = out_len / frame_bytes;
    uint32_t decoded     = 0u;

    bes_lastframe_info_t *lfi = (bes_lastframe_info_t *)(uintptr_t)FW_RAM_SCALABLE_LASTFRAME_INFO;

    for (uint32_t f = 0u; f < max_frames; f++) {
        void *node = fw_a2dp_audio_list_begin(list);
        if (!node) break;
        bes_pkt_hdr_t *pkt = (bes_pkt_hdr_t *)fw_a2dp_audio_list_node(node);
        if (!pkt) break;

        if (c->seq_valid) {
            int cont = 0;
            if (pkt->seq == c->last_seq && pkt->subseq == (uint16_t)(c->last_subseq + 1u)) {
                cont = 1;
            } else if (pkt->seq == (uint16_t)(c->last_seq + 1u)
                    && pkt->subseq == 0u
                    && (uint16_t)(c->last_subseq + 1u) == c->last_total_sub) {
                cont = 1;
            }
            if (!cont) {
                fw_memset(&c->dec.ldac, 0, sizeof(c->dec.ldac.overlap));
                c->need_xfade = 1u;
            }
        }

        uint8_t *dst = out + decoded * frame_bytes;
        int ok = 0;
        if (pkt->buffer && pkt->buffer_len >= 4u) {
            int bu = 0;
            int got = ldac_dec_decode(
                &c->dec.ldac, pkt->buffer, pkt->buffer_len,
                (bits == 24u) ? (int32_t *)dst : NULL,
                (bits == 24u) ? NULL : (int16_t *)dst,
                &bu
            );
            if (got == (int)c->frame_samples) {
                ok = 1;
            }
        }

        if (ok) {
            apply_xfade_and_record(dst, c->frame_samples, bits, c);
        } else {
            ldac_plc_fadeout(dst, c->frame_samples, bits, &c->prev_l, &c->prev_r);
            fw_memset(&c->dec.ldac, 0, sizeof(c->dec.ldac.overlap));
            c->need_xfade = 1u;
        }

        c->last_seq       = pkt->seq;
        c->last_subseq    = pkt->subseq;
        c->last_total_sub = pkt->total_sub;
        c->seq_valid      = 1u;
        c->total_frames++;

        lfi->seq            = pkt->seq;
        lfi->timestamp      = pkt->timestamp;
        lfi->subseq         = pkt->subseq;
        lfi->total_sub      = pkt->total_sub;
        lfi->frame_samples  = c->frame_samples;
        lfi->decoded_frames = c->frame_samples;
        lfi->total_frames   = c->total_frames;
        uint32_t rem = fw_a2dp_audio_list_length(list);
        lfi->list_samples   = (rem > 0u) ? (rem - 1u) : 0u;
        fw_lastframe_info_set(lfi);
        fw_a2dp_audio_list_remove_free(pkt);
        decoded++;
    }

    uint32_t produced = decoded * frame_bytes;
    if (produced < out_len) {
        uint32_t rem_samp = (out_len - produced) >> shift;
        ldac_plc_fadeout(out + produced, rem_samp, bits, &c->prev_l, &c->prev_r);
        c->need_xfade = 1u;
        if (decoded == 0u) {
            fw_memset(&c->dec.ldac, 0, sizeof(c->dec.ldac.overlap));
            c->seq_valid = 0u;
        }
    }
    return (decoded > 0u) ? 0 : -5;
#else
    fw_memset(out, 0, out_len);
    return -5;
#endif
}

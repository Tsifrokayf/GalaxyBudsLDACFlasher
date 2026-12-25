/*
 * ldac_thunks.S — Parameterized Thumb-2 mid-function trampolines & I-Bus vtable
 * for unsigned BES-based Samsung Galaxy Buds (R510/R420/R530/R540/R630/R640).
 * Supports selectable custom vendor codecs: LDAC, aptX HD, aptX Classic.
 */
#include "fw_syms.h"

    .syntax unified
    .thumb
    .cpu cortex-m33
    .fpu fpv5-sp-d16

/* Helper macro: load 32-bit constant into register without literal pool */
.macro MOV32 reg, val
    movw \reg, #:lower16:(\val)
    movt \reg, #:upper16:(\val)
.endm

    .section .text.ldac_thunks, "ax", %progbits

/* --------------------------------------------------------------------------
 * #8: cmp75_restore — replaces `ldrb r3, [r7, #0xa]; cmp r3, #0x75`
 * Accepts 0x75 (Scalable) plus enabled custom vendor codec LSBs.
 * -------------------------------------------------------------------------- */
    .global ldac_cmp75_restore_hook
    .thumb_func
    .align 2
ldac_cmp75_restore_hook:
    ldrb    r3, [r7, #0xa]
    cmp     r3, #0x75
#if FW_ENABLE_LDAC
    it      ne
    cmpne   r3, #0x2d
#endif
#if FW_ENABLE_APTX_HD
    it      ne
    cmpne   r3, #0xd7
#endif
#if FW_ENABLE_APTX_CLASSIC
    it      ne
    cmpne   r3, #0x4f
#endif
    bx      lr

/* --------------------------------------------------------------------------
 * #14: cmp75_copy8 — replaces `ldrb r2, [r3]; cmp r2, #0x75`
 * Copies 8 B (LDAC), 11 B (aptX HD), or 7 B (aptX Classic) from [r3] -> [r1]
 * (verified 12-byte buffer gap on all 6 BES models) and jumps to resume.
 * -------------------------------------------------------------------------- */
    .global ldac_cmp75_copy8_hook
    .thumb_func
    .align 2
ldac_cmp75_copy8_hook:
#if FW_ENABLE_LDAC
    ldrb    r2, [r3, #0]
    cmp     r2, #0x2d
    bne     1f
    ldrb    r2, [r3, #1]
    cmp     r2, #0x01
    bne     1f
    ldrb    r2, [r3, #4]
    cmp     r2, #0xaa
    bne     1f
    ldrb    r2, [r3, #5]
    cmp     r2, #0x00
    bne     1f
    /* Copy 8 bytes for LDAC */
    ldrb    r2, [r3, #0]; strb r2, [r1, #0]
    ldrb    r2, [r3, #1]; strb r2, [r1, #1]
    ldrb    r2, [r3, #2]; strb r2, [r1, #2]
    ldrb    r2, [r3, #3]; strb r2, [r1, #3]
    ldrb    r2, [r3, #4]; strb r2, [r1, #4]
    ldrb    r2, [r3, #5]; strb r2, [r1, #5]
    ldrb    r2, [r3, #6]; strb r2, [r1, #6]
    ldrb    r2, [r3, #7]; strb r2, [r1, #7]
    b.w     sym_cmp75_copy8_resume
1:
#endif
#if FW_ENABLE_APTX_HD
    ldrb    r2, [r3, #0]
    cmp     r2, #0xd7
    bne     2f
    ldrb    r2, [r3, #1]
    cmp     r2, #0x00
    bne     2f
    ldrb    r2, [r3, #4]
    cmp     r2, #0x24
    bne     2f
    ldrb    r2, [r3, #5]
    cmp     r2, #0x00
    bne     2f
    /* Copy 11 bytes for aptX HD */
    ldrb    r2, [r3, #0];  strb r2, [r1, #0]
    ldrb    r2, [r3, #1];  strb r2, [r1, #1]
    ldrb    r2, [r3, #2];  strb r2, [r1, #2]
    ldrb    r2, [r3, #3];  strb r2, [r1, #3]
    ldrb    r2, [r3, #4];  strb r2, [r1, #4]
    ldrb    r2, [r3, #5];  strb r2, [r1, #5]
    ldrb    r2, [r3, #6];  strb r2, [r1, #6]
    ldrb    r2, [r3, #7];  strb r2, [r1, #7]
    ldrb    r2, [r3, #8];  strb r2, [r1, #8]
    ldrb    r2, [r3, #9];  strb r2, [r1, #9]
    ldrb    r2, [r3, #10]; strb r2, [r1, #10]
    b.w     sym_cmp75_copy8_resume
2:
#endif
#if FW_ENABLE_APTX_CLASSIC
    ldrb    r2, [r3, #0]
    cmp     r2, #0x4f
    bne     3f
    ldrb    r2, [r3, #1]
    cmp     r2, #0x00
    bne     3f
    ldrb    r2, [r3, #4]
    cmp     r2, #0x01
    bne     3f
    ldrb    r2, [r3, #5]
    cmp     r2, #0x00
    bne     3f
    /* Copy 7 bytes for aptX Classic */
    ldrb    r2, [r3, #0]; strb r2, [r1, #0]
    ldrb    r2, [r3, #1]; strb r2, [r1, #1]
    ldrb    r2, [r3, #2]; strb r2, [r1, #2]
    ldrb    r2, [r3, #3]; strb r2, [r1, #3]
    ldrb    r2, [r3, #4]; strb r2, [r1, #4]
    ldrb    r2, [r3, #5]; strb r2, [r1, #5]
    ldrb    r2, [r3, #6]; strb r2, [r1, #6]
    b.w     sym_cmp75_copy8_resume
3:
#endif
    ldrb    r2, [r3, #0]
    cmp     r2, #0x75
    bx      lr

/* --------------------------------------------------------------------------
 * #16: cmp75_open_1 — replaces `ldrb r1, [r2]; cmp r1, #0x75`
 * Stores matching custom codec elements ptr into [local_codec_elem_base + 2].
 * -------------------------------------------------------------------------- */
    .global ldac_cmp75_open_1_hook
    .thumb_func
    .align 2
ldac_cmp75_open_1_hook:
#if FW_ENABLE_LDAC
    ldrb    r1, [r2, #0]
    cmp     r1, #0x2d
    bne     1f
    ldrb    r1, [r2, #1]
    cmp     r1, #0x01
    bne     1f
    ldrb    r1, [r2, #4]
    cmp     r1, #0xaa
    bne     1f
    ldrb    r1, [r2, #5]
    cmp     r1, #0x00
    bne     1f
    MOV32   r3, FW_RAM_LOCAL_CODEC_ELEM_BASE
    MOV32   r1, ldac_elements
    str.w   r1, [r3, #2]
    b.w     sym_cmp75_open_1_resume
1:
#endif
#if FW_ENABLE_APTX_HD
    ldrb    r1, [r2, #0]
    cmp     r1, #0xd7
    bne     2f
    ldrb    r1, [r2, #1]
    cmp     r1, #0x00
    bne     2f
    ldrb    r1, [r2, #4]
    cmp     r1, #0x24
    bne     2f
    ldrb    r1, [r2, #5]
    cmp     r1, #0x00
    bne     2f
    MOV32   r3, FW_RAM_LOCAL_CODEC_ELEM_BASE
    MOV32   r1, aptx_hd_elements
    str.w   r1, [r3, #2]
    b.w     sym_cmp75_open_1_resume
2:
#endif
#if FW_ENABLE_APTX_CLASSIC
    ldrb    r1, [r2, #0]
    cmp     r1, #0x4f
    bne     3f
    ldrb    r1, [r2, #1]
    cmp     r1, #0x00
    bne     3f
    ldrb    r1, [r2, #4]
    cmp     r1, #0x01
    bne     3f
    ldrb    r1, [r2, #5]
    cmp     r1, #0x00
    bne     3f
    MOV32   r3, FW_RAM_LOCAL_CODEC_ELEM_BASE
    MOV32   r1, aptx_elements
    str.w   r1, [r3, #2]
    b.w     sym_cmp75_open_1_resume
3:
#endif
    ldrb    r1, [r2, #0]
    cmp     r1, #0x75
    bx      lr

/* --------------------------------------------------------------------------
 * #18: cmp75_open_2 — replaces `ldrb r1, [r2]; cmp r1, #0x75`
 * -------------------------------------------------------------------------- */
    .global ldac_cmp75_open_2_hook
    .thumb_func
    .align 2
ldac_cmp75_open_2_hook:
#if FW_ENABLE_LDAC
    ldrb    r1, [r2, #0]
    cmp     r1, #0x2d
    bne     1f
    ldrb    r1, [r2, #1]
    cmp     r1, #0x01
    bne     1f
    ldrb    r1, [r2, #4]
    cmp     r1, #0xaa
    bne     1f
    ldrb    r1, [r2, #5]
    cmp     r1, #0x00
    bne     1f
    MOV32   r3, FW_RAM_LOCAL_CODEC_ELEM_BASE
    MOV32   r1, ldac_elements
    str.w   r1, [r3, #2]
    b.w     sym_cmp75_open_2_resume
1:
#endif
#if FW_ENABLE_APTX_HD
    ldrb    r1, [r2, #0]
    cmp     r1, #0xd7
    bne     2f
    ldrb    r1, [r2, #1]
    cmp     r1, #0x00
    bne     2f
    ldrb    r1, [r2, #4]
    cmp     r1, #0x24
    bne     2f
    ldrb    r1, [r2, #5]
    cmp     r1, #0x00
    bne     2f
    MOV32   r3, FW_RAM_LOCAL_CODEC_ELEM_BASE
    MOV32   r1, aptx_hd_elements
    str.w   r1, [r3, #2]
    b.w     sym_cmp75_open_2_resume
2:
#endif
#if FW_ENABLE_APTX_CLASSIC
    ldrb    r1, [r2, #0]
    cmp     r1, #0x4f
    bne     3f
    ldrb    r1, [r2, #1]
    cmp     r1, #0x00
    bne     3f
    ldrb    r1, [r2, #4]
    cmp     r1, #0x01
    bne     3f
    ldrb    r1, [r2, #5]
    cmp     r1, #0x00
    bne     3f
    MOV32   r3, FW_RAM_LOCAL_CODEC_ELEM_BASE
    MOV32   r1, aptx_elements
    str.w   r1, [r3, #2]
    b.w     sym_cmp75_open_2_resume
3:
#endif
    ldrb    r1, [r2, #0]
    cmp     r1, #0x75
    bx      lr

/* --------------------------------------------------------------------------
 * #10: dma_buf_3600 — replaces `mov.w <DMA_REG>, #0x3600`
 * Sets <DMA_REG> = 0x4000 for any custom codec, else 0x3600.
 * -------------------------------------------------------------------------- */
    .global ldac_dma_buf_3600_hook
    .thumb_func
    .align 2
ldac_dma_buf_3600_hook:
    push    {r0, r2, r3, r4, ip, lr}
    bl      is_ldac_active_sep
    cmp     r0, #0
    ite     ne
    movwne  FW_DMA_BUF_3600_REG, #0x4000
    movweq  FW_DMA_BUF_3600_REG, #0x3600
    pop     {r0, r2, r3, r4, ip, pc}

/* --------------------------------------------------------------------------
 * #30: frame_samples_360 — replaces `mov.w <DST_REG>, #0x360`
 * -------------------------------------------------------------------------- */
    .global ldac_frame_samples_360_hook
    .thumb_func
    .align 2
ldac_frame_samples_360_hook:
    push    {r0, r1, r2, r3, ip, lr}
    bl      is_ldac_active_sep
    cmp     r0, #0
    beq     1f
    movw    r2, #0xbb80           /* 48000 */
    cmp     FW_FRAME_SAMPLES_SR_REG, r2
    ite     hi
    movwhi  FW_FRAME_SAMPLES_360_REG, #0x100
    movls   FW_FRAME_SAMPLES_360_REG, #0x80
    pop     {r0, r1, r2, r3, ip, pc}
1:
    mov.w   FW_FRAME_SAMPLES_360_REG, #0x360
    pop     {r0, r1, r2, r3, ip, pc}

/* --------------------------------------------------------------------------
 * #19,#20,#26-#29,#31,#32: vldr_864f — replaces `vldr s15, [pc, #...]` (864.0f)
 * Sets s15 = (float)ctx->frame_samples when any custom codec is active.
 * -------------------------------------------------------------------------- */
    .global ldac_vldr_864f_hook
    .thumb_func
    .align 2
ldac_vldr_864f_hook:
    push    {r0, r1, r3, lr}
    MOV32   r3, FW_RAM_LDAC_CTX_SLOT
    ldr     r3, [r3]
    lsrs    r0, r3, #28
    cmp     r0, #2
    bne     1f
    tst     r3, #3
    bne     1f
    ldr     r0, [r3]
    MOV32   r1, 0x4C444143
    cmp     r0, r1
    bne     1f
    ldrh    r0, [r3, #8]
    cbnz    r0, 2f
1:
    mov.w   r0, #0x360
2:
    vmov    s15, r0
    vcvt.f32.u32 s15, s15
    pop     {r0, r1, r3, pc}

/* --------------------------------------------------------------------------
 * #40: auto_sync_96k — skips Scalable-only 96k quirk when custom codec active.
 * -------------------------------------------------------------------------- */
    .global ldac_auto_sync_96k_hook
    .thumb_func
    .align 2
ldac_auto_sync_96k_hook:
    push    {r1}
    MOV32   r1, FW_RAM_LDAC_CTX_SLOT
    ldr     r1, [r1]
    lsrs    FW_AUTO_SYNC_96K_REG, r1, #28
    cmp     FW_AUTO_SYNC_96K_REG, #2
    bne     1f
    tst     r1, #3
    bne     1f
    ldr     FW_AUTO_SYNC_96K_REG, [r1]
    MOV32   r1, 0x4C444143
    cmp     FW_AUTO_SYNC_96K_REG, r1
    bne     1f
    movs    FW_AUTO_SYNC_96K_REG, #1
    cmp     FW_AUTO_SYNC_96K_REG, #0     /* Z=0 -> bne taken */
    pop     {r1}
    bx      lr
1:
    MOV32   FW_AUTO_SYNC_96K_REG, 96000
    cmp     r0, FW_AUTO_SYNC_96K_REG
    pop     {r1}
    bx      lr

/* --------------------------------------------------------------------------
 * Unified Multi-Codec Audio Decoder VTable (0x70 bytes = 28 x u32)
 * -------------------------------------------------------------------------- */
    .section .rodata.ldac_vtable, "a", %progbits
    .global ldac_audio_decoder_vtable
    .align 2
ldac_audio_decoder_vtable:
    .word 0x00017700                                     /* +0x00: default sample_rate 96000 */
    .word 0x00001802                                     /* +0x04: 2 ch, 24 bits */
    .word 0x00000000                                     /* +0x08 */
    .word 0x00000000                                     /* +0x0c */
    .word 0x00000000                                     /* +0x10 */
    .word 0x00000001                                     /* +0x14: flag */
    .word 0x00000000                                     /* +0x18 */
    .word 0x00000000                                     /* +0x1c */
    .word 0x00000000                                     /* +0x20 */
    .word 0x00000000                                     /* +0x24 */
    .word ldac_vtable_init + FW_IBUS_DELTA               /* +0x28: init */
    .word ldac_vtable_deinit + FW_IBUS_DELTA             /* +0x2c: deinit */
    .word FW_VTBL_SLOT_30_IBUS                           /* +0x30: decode_frame (stock wrapper) */
    .word ldac_vtable_preparse_packet + FW_IBUS_DELTA    /* +0x34: preparse_packet */
    .word ldac_vtable_store_packet + FW_IBUS_DELTA       /* +0x38: store_packet */
    .word FW_VTBL_SLOT_3C_IBUS                           /* +0x3c: discards_packet (stock) */
    .word ldac_vtable_synchronize_packet + FW_IBUS_DELTA /* +0x40: synchronize_packet */
    .word FW_VTBL_SLOT_44_IBUS                           /* +0x44: synchronize_dest_packet_mut (stock) */
    .word ldac_vtable_convert_list_to_samples + FW_IBUS_DELTA /* +0x48: convert_list_to_samples */
    .word ldac_vtable_discards_samples + FW_IBUS_DELTA   /* +0x4c: discards_samples */
    .word ldac_vtable_headframe_info_get + FW_IBUS_DELTA /* +0x50: headframe_info_get */
    .word FW_VTBL_SLOT_54_IBUS                           /* +0x54: ptr_get (stock) */
    .word ldac_vtable_packet_free + FW_IBUS_DELTA        /* +0x58: packet_free */
    .word 0x00000000                                     /* +0x5c */
    .word 0x00000000                                     /* +0x60 */
    .word 0x00000000                                     /* +0x64 */
    .word 0x00000000                                     /* +0x68 */
    .word 0x00000000                                     /* +0x6c */

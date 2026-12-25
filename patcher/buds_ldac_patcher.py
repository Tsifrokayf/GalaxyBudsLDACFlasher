#!/opt/homebrew/bin/python3
"""
buds_ldac_patcher.py — Universal Multi-Codec (LDAC / aptX HD / aptX Classic) &
Hardware DAC Volume Boost Firmware Patcher for unsigned BES-based Samsung Galaxy Buds
(R510 / R420 / R530 / R540 / R630 / R640).

Commands:
  inspect <fw.bin>                     Analyze firmware, check unsigned status, DAC volume & anchors
  patch   <in.bin> -o <out.bin>        Resolve, compile Thumb-2 multi-codec blob, apply volume boost & verify
  verify  <patched.bin> [--orig <in>]  Verify CRCs, Flash slot, branch targets, DAC volume & strict diffs
"""
from __future__ import annotations

import argparse
import json
import math
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from typing import Dict, List, Optional, Set, Tuple

from capstone import Cs, CS_ARCH_ARM, CS_MODE_THUMB, CS_MODE_MCLASS

import resolver

HERE = os.path.dirname(os.path.abspath(__file__))
MD = Cs(CS_ARCH_ARM, CS_MODE_THUMB | CS_MODE_MCLASS)

VALID_CODECS = ("ldac", "aptx_hd", "aptx")
MAX_SAFE_DAC_DB = 6.0  # Hardware safety ceiling (+6.0 dB max digital DAC gain)


def parse_codecs_arg(codecs_str: str) -> Set[str]:
    s = (codecs_str or "").strip().lower()
    if s in ("", "none", "stock"):
        return set()
    if s == "all":
        return set(VALID_CODECS)
    out = set()
    for part in s.split(","):
        p = part.strip().replace("-", "_")
        if p in ("aptx_classic", "aptxclassic"):
            p = "aptx"
        elif p in ("aptxhd",):
            p = "aptx_hd"
        if p not in VALID_CODECS:
            raise ValueError(f"Unknown codec '{part}'. Allowed: {', '.join(VALID_CODECS)}, all, none")
        out.add(p)
    return out


def find_toolchain() -> Tuple[str, str]:
    cc = shutil.which("clang") or "/usr/bin/clang"
    home = os.path.expanduser("~")
    rust_bin_candidates = [
        os.path.join(home, ".rustup/toolchains/stable-aarch64-apple-darwin/lib/rustlib/aarch64-apple-darwin/bin"),
        os.path.join(home, ".rustup/toolchains/stable-x86_64-apple-darwin/lib/rustlib/x86_64-apple-darwin/bin"),
    ]
    lld = shutil.which("ld.lld")
    for rb in rust_bin_candidates:
        if not lld and os.path.exists(os.path.join(rb, "gcc-ld/ld.lld")):
            lld = os.path.join(rb, "gcc-ld/ld.lld")
    if not (cc and os.path.exists(cc)):
        raise RuntimeError("clang not found")
    if not (lld and os.path.exists(lld)):
        raise RuntimeError("ld.lld not found (install llvm or rustup)")
    return cc, lld


def parse_elf32_symbols(elf_path: str) -> Tuple[Dict[str, int], Dict[str, Tuple[int, int]]]:
    data = open(elf_path, "rb").read()
    assert data[:4] == b"\x7fELF" and data[4] == 1 and data[5] == 1, "Expected 32-bit LE ELF"
    e_shoff, = struct.unpack_from("<I", data, 32)
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 46)

    shdrs = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        shdrs.append(struct.unpack_from("<10I", data, off))

    shstr_off = shdrs[e_shstrndx][4]
    def get_str(tbl_off: int, idx: int) -> str:
        end = data.index(b"\x00", tbl_off + idx)
        return data[tbl_off + idx : end].decode("ascii", "replace")

    sections: Dict[str, Tuple[int, int]] = {}
    symbols: Dict[str, int] = {}
    for sh in shdrs:
        name = get_str(shstr_off, sh[0])
        sh_type, sh_flags, sh_addr, sh_off, sh_size, sh_link = sh[1], sh[2], sh[3], sh[4], sh[5], sh[6]
        sections[name] = (sh_addr, sh_size)
        if sh_type == 2:
            strtab_off = shdrs[sh_link][4]
            for pos in range(sh_off, sh_off + sh_size, 16):
                st_name, st_value, st_size, st_info, st_other, st_shndx = struct.unpack_from("<IIIBBH", data, pos)
                if st_name:
                    sname = get_str(strtab_off, st_name)
                    symbols[sname] = st_value
    return symbols, sections


def extract_elf32_thumb_code_ranges(elf_path: str) -> List[Tuple[int, int, str]]:
    """Return all executable Thumb code ranges (start_vma, end_vma, label) in .text using ELF mapping ($t/$d) & STT_FUNC symbols."""
    data = open(elf_path, "rb").read()
    assert data[:4] == b"\x7fELF" and data[4] == 1 and data[5] == 1
    e_shoff, = struct.unpack_from("<I", data, 32)
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 46)

    shdrs = [struct.unpack_from("<10I", data, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    shstr_off = shdrs[e_shstrndx][4]
    def get_str(tbl_off: int, idx: int) -> str:
        end = data.index(b"\x00", tbl_off + idx)
        return data[tbl_off + idx : end].decode("ascii", "replace")

    text_idx = -1
    text_start = text_end = 0
    for idx, sh in enumerate(shdrs):
        if get_str(shstr_off, sh[0]) == ".text":
            text_idx = idx
            text_start = sh[3]
            text_end = sh[3] + sh[5]
            break
    if text_idx < 0 or text_end <= text_start:
        return []

    markers: List[Tuple[int, str]] = []
    funcs: List[Tuple[int, int, str]] = []
    for sh in shdrs:
        if sh[1] != 2:
            continue
        strtab_off = shdrs[sh[6]][4]
        for pos in range(sh[4], sh[4] + sh[5], 16):
            st_name, st_value, st_size, st_info, _st_other, st_shndx = struct.unpack_from("<IIIBBH", data, pos)
            if st_shndx != text_idx or not st_name:
                continue
            sname = get_str(strtab_off, st_name)
            st_type = st_info & 0x0F
            addr = st_value & ~1
            if sname == "$t" or sname.startswith("$t."):
                markers.append((addr, "t"))
            elif sname == "$d" or sname.startswith("$d."):
                markers.append((addr, "d"))
            elif sname == "$a" or sname.startswith("$a."):
                markers.append((addr, "a"))
            elif st_type == 2 and st_size > 0:
                funcs.append((addr, addr + st_size, sname))

    if markers:
        markers.sort(key=lambda x: x[0])
        ranges: List[Tuple[int, int, str]] = []
        for i, (m_addr, m_kind) in enumerate(markers):
            nxt = markers[i + 1][0] if i + 1 < len(markers) else text_end
            if m_kind == "a" and nxt > m_addr:
                raise RuntimeError(f"SAFETY ABORT: Non-Thumb ARM ($a) code section found at 0x{m_addr:08x}..0x{nxt:08x}")
            if m_kind == "t" and nxt > m_addr:
                ranges.append((m_addr, min(nxt, text_end), f"$t@0x{m_addr:08x}"))
        return ranges

    return funcs if funcs else [(text_start, text_end, ".text")]


FORBIDDEN_M33_MNEMONICS = {
    # Indirect branch (breaks D-Bus/I-Bus split on BES!)
    "blx",
    # Debug / trap / TrustZone / supervisor instructions
    "bkpt", "udf", "svc", "sg", "blxns", "bxns", "tt", "ttt", "tta", "ttat",
    # ARMv8.1-M (Cortex-M55 ONLY — instant UsageFault/HardFault on Cortex-M33 BTH!)
    "le", "letp", "wls", "wlstp", "dls", "dlstp",
    "csel", "csinc", "csinv", "csneg", "cset", "csetm", "cinc", "cinv", "cneg",
    "bf", "bfl", "bfx", "bflx", "bfcsel",
}


def verify_cortex_m33_code_ranges(blob: bytes, base_vma: int, ranges: List[Tuple[int, int, str]]) -> int:
    """Strictly verify EVERY single byte of executable code is legal Cortex-M33 (ARMv8-M Mainline) Thumb-2.
    Rejects ANY undecodable opcode (which catches ALL ARMv8.1-M LE/WLS/DLS/CSEL/MVE opcodes) and forbidden mnemonics."""
    total_insns = 0
    for start_vma, end_vma, label in ranges:
        off = start_vma - base_vma
        end_off = end_vma - base_vma
        if off < 0 or end_off > len(blob):
            raise RuntimeError(f"SAFETY ABORT: Code range {label} (0x{start_vma:08x}..0x{end_vma:08x}) out of blob bounds")
        pos = off
        while pos < end_off:
            cur_vma = base_vma + pos
            # Check raw ARMv8.1-M LE / WLS / DLS / CSEL encodings BEFORE Capstone too (defense in depth!)
            if pos + 4 <= end_off:
                hw1, hw2 = struct.unpack_from("<HH", blob, pos)
                if hw1 in (0xF00F, 0xF02F) and (hw2 & 0xF001) == 0xC001:
                    raise RuntimeError(f"SAFETY ABORT: ARMv8.1-M LE/LETP instruction @ 0x{cur_vma:08x} ({hw1:04x} {hw2:04x}) — fatal on Cortex-M33!")
                if (hw1 & 0xFFE0) == 0xF040 and (hw2 & 0xF001) == 0xE001:
                    raise RuntimeError(f"SAFETY ABORT: ARMv8.1-M WLS/DLS instruction @ 0x{cur_vma:08x} ({hw1:04x} {hw2:04x}) — fatal on Cortex-M33!")
                if (hw1 & 0xFFF0) == 0xEA50 and (hw2 & 0xF030) == 0x8000:
                    raise RuntimeError(f"SAFETY ABORT: ARMv8.1-M CSEL instruction @ 0x{cur_vma:08x} ({hw1:04x} {hw2:04x}) — fatal on Cortex-M33!")

            insns = list(MD.disasm(blob[pos:end_off], cur_vma, count=1))
            if not insns:
                hw = struct.unpack_from("<H", blob, pos)[0]
                hw_next = struct.unpack_from("<H", blob, pos + 2)[0] if pos + 4 <= end_off else 0
                raise RuntimeError(
                    f"SAFETY ABORT: Undecodable / non-Cortex-M33 Thumb opcode @ 0x{cur_vma:08x} in {label}: "
                    f"0x{hw:04x} 0x{hw_next:04x}"
                )
            ins = insns[0]
            mnem = ins.mnemonic.split(".")[0].lower()
            if mnem in FORBIDDEN_M33_MNEMONICS:
                raise RuntimeError(
                    f"SAFETY ABORT: Forbidden instruction @ 0x{ins.address:08x} in {label}: {ins.mnemonic} {ins.op_str}"
                )
            pos += ins.size
            total_insns += 1
    if total_insns == 0:
        raise RuntimeError("SAFETY ABORT: 0 executable instructions verified in ELF .text!")
    return total_insns


def elf32_to_binary(elf_path: str, base_vma: int) -> bytes:
    data = open(elf_path, "rb").read()
    assert data[:4] == b"\x7fELF" and data[4] == 1 and data[5] == 1, "Expected 32-bit LE ELF"
    e_shoff, = struct.unpack_from("<I", data, 32)
    e_shentsize, e_shnum, _ = struct.unpack_from("<HHH", data, 46)

    chunks = []
    max_end = 0
    for i in range(e_shnum):
        _, sh_type, sh_flags, sh_addr, sh_off, sh_size, *_ = struct.unpack_from(
            "<10I", data, e_shoff + i * e_shentsize
        )
        if not (sh_flags & 2) or sh_size == 0:
            continue
        if sh_type == 8:
            raise RuntimeError(f"SAFETY ABORT: Unexpected SHF_ALLOC NOBITS section ({sh_size} B) @ 0x{sh_addr:08x}")
        if sh_type == 1:
            if sh_addr < base_vma:
                raise RuntimeError(f"ELF section at 0x{sh_addr:08x} is below base_vma 0x{base_vma:08x}")
            rel = sh_addr - base_vma
            chunks.append((rel, data[sh_off : sh_off + sh_size]))
            if rel + sh_size > max_end:
                max_end = rel + sh_size

    out = bytearray(max_end)
    for rel, sec_bytes in chunks:
        out[rel : rel + len(sec_bytes)] = sec_bytes
    return bytes(out)


def generate_fw_headers(rf: resolver.ResolvedFirmware, out_dir: str, codecs: Set[str]) -> Tuple[str, str]:
    en_ldac = 1 if "ldac" in codecs else 0
    en_hd   = 1 if "aptx_hd" in codecs else 0
    en_aptx = 1 if "aptx" in codecs else 0

    h_lines = [
        "/* Auto-generated by buds_ldac_patcher.py — target-specific firmware symbols */",
        "#ifndef FW_SYMS_H",
        "#define FW_SYMS_H",
        "",
        f"#define FW_ENABLE_LDAC               {en_ldac}",
        f"#define FW_ENABLE_APTX_HD            {en_hd}",
        f"#define FW_ENABLE_APTX_CLASSIC       {en_aptx}",
        f"#define APTX_ENABLE_CLASSIC          {en_aptx}",
        f"#define APTX_ENABLE_HD               {en_hd}",
        "",
        f"#define FW_DBUS_BASE                 0x{rf.dbus_base:08x}",
        f"#define FW_IBUS_DELTA                ({rf.ibus_delta:#x})",
        f"#define FW_SYSFREQ_USER_A2DP         0x{rf.meta['sysfreq_user_a2dp']:x}",
        "",
        "/* Struct field offsets (verified per image) */",
        f"#define FW_OFF_DEV_STREAM            0x{rf.offs['dev_stream']:x}",
        f"#define FW_OFF_STREAM_CODEC          0x{rf.offs['stream_codec']:x}",
        f"#define FW_OFF_STREAM_LOCAL_SEPS     0x{rf.offs['stream_local_seps']:x}",
        f"#define FW_OFF_CTX_INPUT_LIST        0x{rf.offs['ctx_input_list']:x}",
        "",
        "/* I-Bus pointers (already shifted + Thumb bit set) */",
        f"#define FW_FN_SEP_CALLBACK_IBUS      0x{rf.funcs['sep_callback_ibus']:08x}",
        f"#define FW_VTBL_SLOT_30_IBUS         0x{rf.funcs['vtable_slot_30_ibus']:08x}",
        f"#define FW_VTBL_SLOT_3C_IBUS         0x{rf.funcs['vtable_slot_3c_ibus']:08x}",
        f"#define FW_VTBL_SLOT_44_IBUS         0x{rf.funcs['vtable_slot_44_ibus']:08x}",
        f"#define FW_VTBL_SLOT_54_IBUS         0x{rf.funcs['vtable_slot_54_ibus']:08x}",
        "",
        "/* Resolved RAM globals (independent per image) */",
        f"#define FW_RAM_SCALABLE_CODEC_STRUCT 0x{rf.ram['scalable_codec_struct']:08x}",
        f"#define FW_RAM_LOCAL_CODEC_ELEM_BASE 0x{rf.ram['a2dp_local_codec_elements_base']:08x}",
        f"#define FW_RAM_SCALABLE_CTX_PTR      0x{rf.ram['scalable_ctx_ptr']:08x}",
        f"#define FW_RAM_SCALABLE_CONFIG       0x{rf.ram['scalable_config']:08x}",
        f"#define FW_RAM_SCALABLE_LASTFRAME_INFO 0x{rf.ram['scalable_lastframe_info']:08x}",
        f"#define FW_RAM_LDAC_CTX_SLOT         0x{rf.ram['ldac_ctx_slot']:08x}",
        f"#define FW_RAM_A2DP_AUDIO_CTX_R4     0x{rf.ram['a2dp_audio_ctx_r4']:08x}",
        f"#define FW_RAM_A2DP_TARGET_MS        0x{rf.ram['a2dp_target_ms']:08x}",
        f"#define FW_RAM_A2DP_DEST_PACKET_MUT  0x{rf.ram['a2dp_dest_packet_mut']:08x}",
        f"#define FW_RAM_A2DP_AVG_PACKET_MUT   0x{rf.ram['a2dp_avg_packet_mut']:08x}",
        f"#define FW_RAM_A2DP_SEQ_INIT         0x{rf.ram['a2dp_seq_init']:08x}",
        f"#define FW_RAM_A2DP_BITS_DEPTH       0x{rf.ram['a2dp_bits_depth']:08x}",
        f"#define FW_RAM_A2DP_CC_INITED_FLAG   0x{rf.ram['a2dp_cc_inited_flag']:08x}",
        f"#define FW_RAM_A2DP_SYSFREQ_MIN      0x{rf.ram['a2dp_sysfreq_min']:08x}",
        f"#define FW_RAM_A2DP_SYSFREQ_REQ_VAL  0x{rf.ram['a2dp_sysfreq_req_val']:08x}",
        f"#define FW_RAM_A2DP_SBM_FLAG         0x{rf.ram['a2dp_sbm_flag']:08x}",
        f"#define FW_RAM_BT_AUDIO_SR_ENUM      0x{rf.ram['bt_audio_sr_enum']:08x}",
        f"#define FW_RAM_BT_AUDIO_SR_HZ        0x{rf.ram['bt_audio_sr_hz']:08x}",
        "",
        "/* Auto-detected mid-function register allocations */",
        f"#define FW_DMA_BUF_3600_REG          {rf.meta['dma_buf_3600_reg']}",
        f"#define FW_FRAME_SAMPLES_360_REG     {rf.meta['frame_samples_360_reg']}",
        f"#define FW_FRAME_SAMPLES_SR_REG      {rf.meta['frame_samples_sr_reg']}",
        f"#define FW_AUTO_SYNC_96K_REG         {rf.meta['auto_sync_96k_reg']}",
        "",
    ]

    if "tw_parse_sr_call" in rf.sites:
        h_lines.append("#define FW_HAS_TW_PARSE 1")
    if "pre_fill_call" in rf.sites:
        h_lines.append("#define FW_HAS_PRE_FILL 1")
    if "trigger_delay_call_1" in rf.sites:
        h_lines.append("#define FW_HAS_TRIG_DELAY_PLUS400 1")
    if "rx_gain_ths_3m_call" in rf.sites:
        h_lines.append("#define FW_HAS_RX_GAIN_3M 1")
        h_lines.append(f"#define FW_RAM_BT_DRV_REG_OP_CTX     0x{rf.ram['bt_drv_reg_op_ctx']:08x}")
        h_lines.append(f"#define FW_RAM_BT_DRV_RX_GAIN_3M_REG 0x{rf.ram['bt_drv_rx_gain_3m_reg']:08x}")

    h_lines.append("\n#endif /* FW_SYMS_H */\n")
    h_path = os.path.join(out_dir, "fw_syms.h")
    with open(h_path, "w") as f:
        f.write("\n".join(h_lines))

    fn_map = {
        "fw_get_bt_device": "get_bt_device",
        "fw_get_curr_a2dp_device_id": "get_curr_a2dp_device_id",
        "fw_scalable_sep_wrapper": "scalable_sep_wrapper",
        "fw_btif_a2dp_register": "btif_a2dp_register",
        "fw_btif_me_get_acl_conn_handle": "btif_me_get_acl_conn_handle",
        "fw_bt_drv_send_hci_cmd": "bt_drv_send_hci_cmd",
        "fw_a2dp_parse_scalable_config": "a2dp_parse_scalable_config",
        "fw_a2dp_sample_rate_to_hz": "a2dp_sample_rate_to_hz",
        "fw_a2dp_set_sample_rate_and_bits": "a2dp_set_sample_rate_and_bits",
        "fw_af_stream_get_cfg": "af_stream_get_cfg",
        "fw_af_stream_update_dma_buffer": "af_stream_update_dma_buffer",
        "fw_avdtp_send_delay_report": "avdtp_send_delay_report",
        "fw_set_tws_pll_window": "set_tws_pll_window",
        "fw_a2dp_find_local_codec": "a2dp_find_local_codec",
        "fw_l2cap_add_channel": "l2cap_add_channel",
        "fw_a2dp_preparse_drop": "a2dp_preparse_drop",
        "fw_a2dp_trigger_delay_set": "a2dp_trigger_delay_set",
        "fw_a2dp_set_target_jitter_buf": "a2dp_set_target_jitter_buf",
        "fw_a2dp_set_target_jitter_buf_inner": "a2dp_set_target_jitter_buf_inner",
        "fw_a2dp_audio_cc_init": "a2dp_audio_cc_init",
        "fw_a2dp_audio_cc_deinit": "a2dp_audio_cc_deinit",
        "fw_a2dp_audio_cc_sync": "a2dp_audio_cc_sync",
        "fw_a2dp_audio_cc_reset": "a2dp_audio_cc_reset",
        "fw_a2dp_audio_cc_decode_frame": "a2dp_audio_cc_decode_frame",
        "fw_a2dp_audio_heap_malloc": "a2dp_audio_heap_malloc",
        "fw_a2dp_audio_heap_free": "a2dp_audio_heap_free",
        "fw_a2dp_audio_list_length": "a2dp_audio_list_length",
        "fw_a2dp_audio_list_begin": "a2dp_audio_list_begin",
        "fw_a2dp_audio_list_node": "a2dp_audio_list_node",
        "fw_a2dp_audio_list_remove": "a2dp_audio_list_remove",
        "fw_a2dp_audio_list_append": "a2dp_audio_list_append",
        "fw_a2dp_audio_list_remove_free": "a2dp_audio_list_remove_free",
        "fw_lastframe_info_set": "lastframe_info_set",
        "fw_app_sysfreq_req": "app_sysfreq_req",
        "fw_a2dp_get_chopping_ratio": "a2dp_get_chopping_ratio",
        "fw_memcpy": "memcpy",
        "fw_memset": "memset",
        "fw_cobuf_malloc": "cobuf_malloc",
        "fw_find_local_sep": "find_local_sep",
        "fw_btif_a2dp_parse_media_header": "btif_a2dp_parse_media_header",
    }
    if "tw_parse_sr_call" in rf.sites:
        fn_map["fw_tw_core_parse_sr"] = "tw_core_parse_sr"
        fn_map["fw_tw_core_parse_bits"] = "tw_core_parse_bits"
    if "pre_fill_call" in rf.sites:
        fn_map["fw_a2dp_pre_fill"] = "a2dp_pre_fill"
    if "rx_gain_ths_3m_call" in rf.sites:
        fn_map["fw_bt_drv_reg_op_enter"] = "bt_drv_reg_op_enter"
        fn_map["fw_bt_drv_reg_op_exit"] = "bt_drv_reg_op_exit"

    vma = rf.dbus_base + rf.insert_off
    ld_lines = [
        "/* Auto-generated linker script for Thumb-2 multi-codec payload */",
        "OUTPUT_FORMAT(\"elf32-littlearm\")",
        "OUTPUT_ARCH(arm)",
        "",
    ]
    for sym, key in fn_map.items():
        ld_lines.append(f"PROVIDE({sym} = 0x{(rf.funcs[key] | 1):08x});")
    ld_lines.append(f"PROVIDE(sym_cmp75_copy8_resume  = 0x{(rf.meta['cmp75_copy8_resume'] | 1):08x});")
    ld_lines.append(f"PROVIDE(sym_cmp75_open_1_resume = 0x{(rf.meta['cmp75_open_1_resume'] | 1):08x});")
    ld_lines.append(f"PROVIDE(sym_cmp75_open_2_resume = 0x{(rf.meta['cmp75_open_2_resume'] | 1):08x});")
    ld_lines.append("")
    ld_lines.append("SECTIONS {")
    ld_lines.append(f"  . = 0x{vma:08x};")
    ld_lines.append("  .text : {")
    ld_lines.append("    KEEP(*(.text.ldac_thunks))")
    ld_lines.append("    *(.text .text.*)")
    ld_lines.append("    . = ALIGN(4);")
    ld_lines.append("  }")
    ld_lines.append("  .rodata : {")
    ld_lines.append("    KEEP(*(.rodata.ldac_vtable))")
    ld_lines.append("    *(.rodata .rodata.*)")
    ld_lines.append("    . = ALIGN(4);")
    ld_lines.append("  }")
    ld_lines.append("  .data : { *(.data .data.*) }")
    ld_lines.append("  .bss  : { *(.bss .bss.* COMMON) }")
    ld_lines.append("  /DISCARD/ : { *(.ARM.exidx* .ARM.attributes* .comment* .note*) }")
    ld_lines.append("}")
    ld_path = os.path.join(out_dir, "link.ld")
    with open(ld_path, "w") as f:
        f.write("\n".join(ld_lines))
    return h_path, ld_path


def site_hook_table(rf: resolver.ResolvedFirmware, codecs: Set[str]) -> List[Tuple[str, str, bool]]:
    if not codecs:
        return []
    tbl: List[Tuple[str, str, bool]] = [
        ("sep_register_call",       "ldac_register_sep_hook",      True),
        ("parse_scalable_call_1",   "ldac_parse_scalable_hook",    True),
        ("parse_scalable_call_2",   "ldac_parse_scalable_hook",    True),
        ("cmp75_restore",           "ldac_cmp75_restore_hook",     True),
        ("cmp75_copy8",             "ldac_cmp75_copy8_hook",       True),
        ("cmp75_open_1",            "ldac_cmp75_open_1_hook",      True),
        ("cmp75_open_2",            "ldac_cmp75_open_2_hook",      True),
        ("find_local_codec_call",   "ldac_find_local_codec_hook",  True),
        ("set_sr_call",             "ldac_set_sr_hook",            True),
        ("dma_buf_3600",            "ldac_dma_buf_3600_hook",      True),
        ("frame_samples_360",       "ldac_frame_samples_360_hook", True),
        ("delay_report_call",       "ldac_delay_report_hook",      True),
        ("tws_pll_window_call",     "ldac_tws_pll_window_hook",    True),
        ("l2cap_mtu_bw_call",       "ldac_l2cap_mtu_hook",         False),
        ("preparse_drop_call",      "ldac_preparse_drop_hook",     True),
        ("auto_sync_96k_cmp",       "ldac_auto_sync_96k_hook",     True),
        ("trigger_delay_call_2",    "ldac_trig_delay_hook",        True),
        ("target_ms_inner_bw_call", "ldac_target_ms_inner_hook",   False),
        ("target_ms_bl_call",       "ldac_target_ms_hook",         True),
        ("cc_init_call",            "ldac_cc_init_hook",           True),
        ("a2dp_vtable_memcpy",      "ldac_cc_vtable_memcpy_hook",  True),
        ("cc_deinit_call",          "ldac_cc_deinit_hook",         True),
        ("cc_sync_call_1",          "ldac_cc_sync_hook",           True),
        ("cc_sync_call_2",          "ldac_cc_sync_hook",           True),
        ("cc_sync_call_3",          "ldac_cc_sync_hook",           True),
        ("cc_reset_call",           "ldac_cc_reset_hook",          True),
        ("cc_decode_call_1",        "ldac_cc_decode_frame_hook",   True),
        ("cc_decode_call_2",        "ldac_cc_decode_frame_hook",   True),
    ]
    for i in range(1, 9):
        tbl.append((f"vldr_864f_{i}", "ldac_vldr_864f_hook", True))
    for k in sorted(rf.sites.keys()):
        if k.startswith("sr_to_hz_call_"):
            tbl.append((k, "ldac_sr_to_hz_hook", True))
    # Multi-codec AVDTP hooks
    if "aptx_hd" in codecs or "aptx" in codecs:
        for k in sorted(rf.sites.keys()):
            if k.startswith("find_local_sep_call_"):
                tbl.append((k, "multi_find_local_sep_hook", True))
    if "aptx" in codecs:
        for k in sorted(rf.sites.keys()):
            if k.startswith("parse_media_hdr_call_"):
                tbl.append((k, "multi_parse_media_hdr_hook", True))
    # Optional hooks
    if "tw_parse_sr_call" in rf.sites:
        tbl.append(("tw_parse_sr_call", "ldac_tw_parse_sr_hook", True))
        tbl.append(("tw_parse_bits_call", "ldac_tw_parse_bits_hook", True))
    if "tws_pll_window_call_50" in rf.sites:
        tbl.append(("tws_pll_window_call_50", "ldac_tws_pll_window_hook", True))
    if "pre_fill_call" in rf.sites:
        tbl.append(("pre_fill_call", "ldac_pre_fill_hook", True))
    if "trigger_delay_call_1" in rf.sites:
        tbl.append(("trigger_delay_call_1", "ldac_trig_delay_plus400_hook", True))
    if "target_ms_bw_call" in rf.sites:
        tbl.append(("target_ms_bw_call", "ldac_target_ms_hook", False))
    if "rx_gain_ths_3m_call" in rf.sites:
        tbl.append(("rx_gain_ths_3m_call", "ldac_rx_gain_ths_3m_hook", True))
    return tbl


def compile_and_link_blob(
    rf: resolver.ResolvedFirmware,
    build_dir: str,
    codecs: Set[str],
    opt_level: str = "O2",
) -> Tuple[bytes, Dict[str, int]]:
    cc, lld = find_toolchain()
    if "ldac" in codecs:
        tbl_h = os.path.join(HERE, "ldac_tables.h")
        if not os.path.exists(tbl_h):
            subprocess.check_call([sys.executable, os.path.join(HERE, "gen_ldac_tables.py")])

    _, ld_path = generate_fw_headers(rf, build_dir, codecs)
    # CRITICAL: BES2700/2800 BTH subsystem (CHIP_SUBSYS=bth on R510/R420/R530/R540/R630)
    # is ARM Cortex-M33 (ARMv8-M Mainline + FPv5-SP). Cortex-M55 (ARMv8.1-M) emits LE/WLS/DLS/CSEL
    # which cause an instant UsageFault/HardFault at boot on Cortex-M33! Cortex-M33 code is also
    # 100% natively compatible with Cortex-M55 (R640 best1702).
    common_flags = [
        "-target", "thumbv8m.main-none-eabi",
        "-mcpu=cortex-m33",
        "-mfpu=fpv5-sp-d16",
        "-mfloat-abi=hard",
        "-ffunction-sections", "-fdata-sections",
        "-fno-builtin", "-nostdlib", "-fno-stack-protector",
        "-DLDAC_FW_BUILD",
        f"-I{build_dir}", f"-I{HERE}",
    ]
    c_flags = common_flags + [f"-{opt_level}", "-std=gnu11", "-Wall", "-Wextra", "-Wno-unused-parameter"]

    c_sources = ["ldac_glue.c"]
    if "ldac" in codecs:
        c_sources.append("ldac_dec.c")
    if "aptx_hd" in codecs or "aptx" in codecs:
        c_sources.append("aptx_dec.c")

    objs = []
    for src in c_sources:
        obj = os.path.join(build_dir, src.replace(".c", ".o"))
        subprocess.check_call([cc] + c_flags + ["-c", os.path.join(HERE, src), "-o", obj])
        objs.append(obj)
    thunks_obj = os.path.join(build_dir, "ldac_thunks.o")
    subprocess.check_call([cc] + common_flags + ["-c", os.path.join(HERE, "ldac_thunks.S"), "-o", thunks_obj])
    objs.append(thunks_obj)

    keep_syms = {sym for _, sym, _ in site_hook_table(rf, codecs)} | {"ldac_audio_decoder_vtable"}
    if "ldac" in codecs:
        keep_syms |= {"ldac_elements", "ldac_codec_const"}
    if "aptx_hd" in codecs:
        keep_syms |= {"aptx_hd_elements", "aptx_hd_codec_const"}
    if "aptx" in codecs:
        keep_syms |= {"aptx_elements", "aptx_codec_const"}

    elf_path = os.path.join(build_dir, "codecs_blob.elf")
    ld_cmd = [lld, "--gc-sections", "-e", "ldac_register_sep_hook", "-T", ld_path]
    for sym in sorted(keep_syms):
        ld_cmd.extend(["-u", sym])
    ld_cmd.extend(objs + ["-o", elf_path])
    subprocess.check_call(ld_cmd)

    syms, secs = parse_elf32_symbols(elf_path)
    data_sz = secs.get(".data", (0, 0))[1]
    bss_sz = secs.get(".bss", (0, 0))[1]
    if data_sz != 0 or bss_sz != 0:
        raise RuntimeError(f"SAFETY ABORT: Blob has non-zero .data ({data_sz} B) or .bss ({bss_sz} B)!")

    vma = rf.dbus_base + rf.insert_off
    blob = elf32_to_binary(elf_path, vma)
    if len(blob) % 4 != 0:
        blob += b"\x00" * (4 - (len(blob) % 4))

    # Post-link static safety checks: EVERY instruction in EVERY $t code range MUST be legal Cortex-M33 Thumb-2!
    code_ranges = extract_elf32_thumb_code_ranges(elf_path)
    verify_cortex_m33_code_ranges(blob, vma, code_ranges)

    vt_vma = syms["ldac_audio_decoder_vtable"]
    vt_off = vt_vma - vma
    vt_words = struct.unpack_from("<28I", blob, vt_off)
    expected_vt_syms = {
        10: "ldac_vtable_init",
        11: "ldac_vtable_deinit",
        13: "ldac_vtable_preparse_packet",
        14: "ldac_vtable_store_packet",
        16: "ldac_vtable_synchronize_packet",
        18: "ldac_vtable_convert_list_to_samples",
        19: "ldac_vtable_discards_samples",
        20: "ldac_vtable_headframe_info_get",
        22: "ldac_vtable_packet_free",
    }
    for slot_idx, sname in expected_vt_syms.items():
        got = vt_words[slot_idx]
        want = ((syms[sname] & ~1) + rf.ibus_delta) | 1
        if got != want:
            raise RuntimeError(f"VTable slot +0x{slot_idx*4:02x} ({sname}) mismatch: got 0x{got:08x} != want 0x{want:08x}")

    # Verify packed 12-byte btif_avdtp_codec_t descriptors
    desc_checks = []
    if "ldac" in codecs:
        desc_checks.append(("ldac_codec_const", "ldac_elements", 8))
    if "aptx_hd" in codecs:
        desc_checks.append(("aptx_hd_codec_const", "aptx_hd_elements", 11))
    if "aptx" in codecs:
        desc_checks.append(("aptx_codec_const", "aptx_elements", 7))
    for cname, ename, elen in desc_checks:
        cc_off = syms[cname] - vma
        cc_bytes = blob[cc_off : cc_off + 12]
        want_cc = struct.pack("<BBIIBB", 0xFF, elen, syms[ename], 0, 1, 0)
        if cc_bytes != want_cc:
            raise RuntimeError(f"{cname} mismatch: got {cc_bytes.hex()} != want {want_cc.hex()}")

    return blob, syms


def apply_volume_boost(head: bytearray, rf: resolver.ResolvedFirmware, boost_db: float) -> dict:
    """Apply safe in-place dB boost to 128-step (entries 1..127) & 16-step (0..15) DAC volume tables."""
    if boost_db < 0.0 or boost_db > 9.0:
        raise ValueError(f"volume_boost must be between 0.0 and 9.0 dB (got {boost_db})")

    old_max_128 = rf.meta["vol_table_128_max_db"]
    if boost_db == 0.0:
        return {
            "boost_db": 0.0,
            "stock_max_db": old_max_128,
            "patched_max_db": old_max_128,
            "entries_modified": 0,
        }

    modified = 0
    # 1. 128-step AVRCP Absolute Volume table (preserve entry 0 = mute!)
    off128 = rf.sites["vol_table_128_off"]
    st128  = rf.meta["vol_table_128_stride"]
    vo128  = rf.meta["vol_table_128_val_off"]
    new_max_128 = old_max_128
    for i in range(1, 128):
        pos = off128 + i * st128 + vo128
        old_v, = struct.unpack_from("<f", head, pos)
        new_v = min(MAX_SAFE_DAC_DB, round(old_v + boost_db, 3))
        if abs(new_v - old_v) > 1e-4:
            struct.pack_into("<f", head, pos, float(new_v))
            modified += 1
        if i == 127:
            new_max_128 = round(new_v, 2)

    # 2. 16-step non-absolute fallback table (entries 0..15)
    if "vol_table_16_off" in rf.sites:
        off16 = rf.sites["vol_table_16_off"]
        st16  = rf.meta["vol_table_16_stride"]
        vo16  = rf.meta["vol_table_16_val_off"]
        for i in range(16):
            pos = off16 + i * st16 + vo16
            old_v, = struct.unpack_from("<f", head, pos)
            new_v = min(MAX_SAFE_DAC_DB, round(old_v + boost_db, 3))
            if abs(new_v - old_v) > 1e-4:
                struct.pack_into("<f", head, pos, float(new_v))
                modified += 1

    return {
        "boost_db": round(boost_db, 2),
        "stock_max_db": old_max_128,
        "patched_max_db": new_max_128,
        "ceiling_db": MAX_SAFE_DAC_DB,
        "entries_modified": modified,
    }


def patch_firmware(
    in_path: str,
    out_path: str,
    opt_level: str = "auto",
    codecs: Optional[Set[str]] = None,
    volume_boost_db: float = 0.0,
    keep_build: Optional[str] = None,
) -> dict:
    if codecs is None:
        codecs = set(VALID_CODECS)
    if not codecs and volume_boost_db <= 0.0:
        raise ValueError("Nothing to patch: select at least one codec or volume_boost > 0 dB")

    rf = resolver.resolve_firmware(in_path)
    raw = open(in_path, "rb").read()
    orig_pay, sid, seg_off, _ = resolver.parse_fota_container(raw)

    effective_opt = opt_level
    if opt_level == "auto":
        effective_opt = "Os" if rf.free_tail_bytes < 65536 else "O2"

    td_obj = None
    if keep_build:
        os.makedirs(keep_build, exist_ok=True)
        build_dir = keep_build
    else:
        td_obj = tempfile.TemporaryDirectory(prefix="buds_patch_")
        build_dir = td_obj.name

    try:
        blob = b""
        syms: Dict[str, int] = {}
        total_added = 0
        if codecs:
            blob, syms = compile_and_link_blob(rf, build_dir, codecs=codecs, opt_level=effective_opt)
            total_added = rf.insert_pad + len(blob)
            if total_added + 2048 > rf.free_tail_bytes:
                if effective_opt != "Os":
                    print(f"  [!] -O2 blob ({total_added} B) tight for {rf.free_tail_bytes} B free; retrying with -Os...")
                    effective_opt = "Os"
                    blob, syms = compile_and_link_blob(rf, build_dir, codecs=codecs, opt_level="Os")
                    total_added = rf.insert_pad + len(blob)
                if total_added + 1024 > rf.free_tail_bytes:
                    raise RuntimeError(
                        f"SAFETY ABORT: Injected blob ({total_added} B) exceeds Flash remap slot headroom ({rf.free_tail_bytes} B)!"
                    )

        head = bytearray(orig_pay[: rf.trailer_off])
        tail = bytearray(orig_pay[rf.trailer_off :])

        hook_records = []
        old_lf = new_lf = b""
        if codecs:
            vma_base = rf.dbus_base
            for site_key, sym_name, is_bl in site_hook_table(rf, codecs):
                site_off = rf.sites[site_key]
                sym_vma = syms[sym_name] & ~1
                dst_off = sym_vma - vma_base
                assert rf.insert_off <= dst_off < rf.insert_off + len(blob), f"Target {sym_name} outside blob!"
                enc = resolver.encode_branch32(site_off, dst_off, is_bl=is_bl)
                dec_kind, dec_dst = resolver.decode_branch32(enc, 0)
                assert dec_kind == ("BL" if is_bl else "BW") and (site_off + dec_dst) == dst_off
                head[site_off : site_off + 4] = enc
                hook_records.append({
                    "site": site_key,
                    "offset": f"0x{site_off:06x}",
                    "kind": "BL" if is_bl else "B.W",
                    "target_sym": sym_name,
                    "target_vma": f"0x{sym_vma:08x}",
                })

            # Enable 3M EDR local_feature bits when LDAC or aptX HD is included
            if "ldac" in codecs or "aptx_hd" in codecs:
                lf_off = rf.sites["local_feature_3m_off"]
                old_lf = bytes(head[lf_off : lf_off + 8])
                head[lf_off + 3] |= 0x04
                head[lf_off + 5] |= 0x40
                new_lf = bytes(head[lf_off : lf_off + 8])

        # Apply optional hardware DAC volume boost directly in A2DP volume tables
        vol_info = apply_volume_boost(head, rf, volume_boost_db)

        new_pay = bytearray(head)
        if codecs:
            new_pay.extend(b"\n" * rf.insert_pad)
            new_pay.extend(blob)
        new_pay.extend(tail)

        crc_updates = 0
        for m in re.finditer(rb"CRC32_OF_IMAGE=0x([0-9a-fA-F]{8})", bytes(new_pay)):
            if int(m.group(1), 16) != 0:
                calc = zlib.crc32(new_pay[: m.start() + 17]) & 0xFFFFFFFF
                new_pay[m.start() + 17 : m.start() + 25] = f"{calc:08x}".encode("ascii")
                crc_updates += 1
        assert crc_updates >= 1, "No live CRC32_OF_IMAGE tag updated!"

        new_seg_crc = zlib.crc32(new_pay) & 0xFFFFFFFF
        new_total_sz = seg_off + len(new_pay) + 4
        out_buf = bytearray(raw[:seg_off])
        struct.pack_into("<III", out_buf, 0, 0xCAFECAFE, new_total_sz, 1)
        struct.pack_into("<IIII", out_buf, 12, sid, new_seg_crc, seg_off, len(new_pay))
        out_buf.extend(new_pay)
        out_buf.extend(struct.pack("<I", new_seg_crc))

        os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
        with open(out_path, "wb") as f:
            f.write(out_buf)

        vrep = verify_firmware(out_path, orig_path=in_path, orig_rf=rf)
        if not vrep["ok"]:
            raise RuntimeError(f"POST-BUILD VERIFY FAILED: {vrep}")

        return {
            "fw_version": rf.fw_version,
            "chip": rf.chip,
            "rev_info": rf.rev_info,
            "dbus_base": f"0x{rf.dbus_base:08x}",
            "ibus_delta": f"{rf.ibus_delta:#x}",
            "opt_level": effective_opt,
            "codecs": sorted(codecs, key=lambda c: VALID_CODECS.index(c)),
            "volume_boost": vol_info,
            "insert_off": f"0x{rf.insert_off:x}",
            "insert_pad": rf.insert_pad if codecs else 0,
            "blob_bytes": len(blob),
            "free_before_bytes": rf.free_tail_bytes,
            "free_after_bytes": rf.free_tail_bytes - total_added,
            "hooks_patched": len(hook_records),
            "local_feature": f"{old_lf.hex()} -> {new_lf.hex()}" if old_lf else "unchanged",
            "fota_crc32": f"0x{new_seg_crc:08x}",
            "warnings": rf.warnings,
            "verify": vrep,
        }
    finally:
        if td_obj is not None:
            td_obj.cleanup()


def verify_firmware(
    patched_path: str,
    orig_path: Optional[str] = None,
    orig_rf: Optional[resolver.ResolvedFirmware] = None,
) -> dict:
    errors: List[str] = []
    raw = open(patched_path, "rb").read()
    try:
        p, sid, seg_off, seg_sz = resolver.parse_fota_container(raw)
    except Exception as e:
        return {"ok": False, "errors": [f"Container check failed: {e}"]}

    bm, bflag, bver, bres, binfo = struct.unpack_from("<IHHII", p, 0)
    if bm != 0xFFFFFFFF:
        errors.append(f"Invalid boot_struct magic 0x{bm:08x}")
    if bflag != 0:
        errors.append(f"Non-zero boot_struct.flag 0x{bflag:04x} (signed!)")
    if p[-8:-4] != bytes.fromhex("1d3457be"):
        errors.append(f"Invalid BES tail magic {p[-8:-4].hex()}")
    base, = struct.unpack_from("<I", p, len(p) - 4)

    live_crcs = 0
    for m in re.finditer(rb"CRC32_OF_IMAGE=0x([0-9a-fA-F]{8})", p):
        st = int(m.group(1), 16)
        if st != 0:
            calc = zlib.crc32(p[: m.start() + 17]) & 0xFFFFFFFF
            if st != calc:
                errors.append(f"CRC32_OF_IMAGE mismatch @0x{m.start():x}: stored=0x{st:08x} calc=0x{calc:08x}")
            live_crcs += 1
    if live_crcs == 0:
        errors.append("No live CRC32_OF_IMAGE tag found")

    tr = p.rfind(b"OTA_CODE_OFFSET=")
    tr_txt = p[max(0, binfo - base) : len(p) - 8].decode("ascii", "replace")
    def tag(k, default=""):
        mm = re.search(rf"{k}=([^\r\n\x00]+)", tr_txt)
        return mm.group(1).strip() if mm else default
    co = int(tag("OTA_CODE_OFFSET", "0x20000"), 16)
    ro = int(tag("OTA_REMAP_OFFSET", "0x700000"), 16)
    rsz_s = tag("ACTUAL_FLASH_REMAP_SIZE", "")
    if "-" in rsz_s:
        a, b_s = rsz_s.split("-", 1)
        remap_limit = int(a, 16) - int(b_s, 16)
    elif rsz_s.startswith("0x"):
        remap_limit = int(rsz_s, 16)
    else:
        remap_limit = ro - co
    free_after = remap_limit - len(p)
    if free_after < 0:
        errors.append(f"Payload overflows Flash remap slot by {-free_after} bytes!")

    diff_stats = {}
    if orig_path:
        orig_pay, _, _, _ = resolver.parse_fota_container(open(orig_path, "rb").read())
        orig_tr = orig_pay.rfind(b"OTA_CODE_OFFSET=")
        inserted = len(p) - len(orig_pay)
        if inserted < 0 or tr != orig_tr + inserted:
            errors.append(f"Unexpected trailer shift: orig_tr=0x{orig_tr:x} new_tr=0x{tr:x} delta={inserted}")
        else:
            orig_tail = orig_pay[orig_tr:]
            new_tail = p[tr:]
            tail_diffs = [i for i in range(len(orig_tail)) if orig_tail[i] != new_tail[i]]
            allowed_tail = set()
            for crc_m in re.finditer(rb"CRC32_OF_IMAGE=0x([0-9a-fA-F]{8})", new_tail):
                if int(crc_m.group(1), 16) != 0:
                    allowed_tail.update(range(crc_m.start() + 17, crc_m.start() + 25))
            bad_tail = [i for i in tail_diffs if i not in allowed_tail]
            if bad_tail:
                errors.append(f"Unexpected trailer diffs outside CRC32_OF_IMAGE: {bad_tail[:10]}")

            # Build allowed byte ranges for DAC volume tables (entries 1..127 and 0..15)
            rf_ref = orig_rf or resolver.resolve_firmware(orig_path)
            vol_allowed_floats: Set[int] = set()
            if "vol_table_128_off" in rf_ref.sites:
                o128 = rf_ref.sites["vol_table_128_off"]
                s128 = rf_ref.meta["vol_table_128_stride"]
                v128 = rf_ref.meta["vol_table_128_val_off"]
                # Verify entry 0 (mute) was NOT touched!
                m_old, = struct.unpack_from("<f", orig_pay, o128 + v128)
                m_new, = struct.unpack_from("<f", p, o128 + v128)
                if m_old != m_new:
                    errors.append(f"DAC mute entry[0] modified! {m_old} -> {m_new}")
                for i in range(1, 128):
                    fp = o128 + i * s128 + v128
                    nv, = struct.unpack_from("<f", p, fp)
                    if not (-115.0 <= nv <= MAX_SAFE_DAC_DB + 0.01):
                        errors.append(f"DAC vol128[{i}] out of safe range: {nv}")
                    for b in range(fp, fp + 4):
                        vol_allowed_floats.add(b)
            if "vol_table_16_off" in rf_ref.sites:
                o16 = rf_ref.sites["vol_table_16_off"]
                s16 = rf_ref.meta["vol_table_16_stride"]
                v16 = rf_ref.meta["vol_table_16_val_off"]
                for i in range(16):
                    fp = o16 + i * s16 + v16
                    nv, = struct.unpack_from("<f", p, fp)
                    if not (-115.0 <= nv <= MAX_SAFE_DAC_DB + 0.01):
                        errors.append(f"DAC vol16[{i}] out of safe range: {nv}")
                    for b in range(fp, fp + 4):
                        vol_allowed_floats.add(b)

            # Collect contiguous diff chunks in [0 .. orig_tr)
            chunks = []
            i = 0
            while i < orig_tr:
                if orig_pay[i] != p[i]:
                    j = i
                    while j < orig_tr and (orig_pay[j] != p[j] or (j + 1 < orig_tr and orig_pay[j + 1] != p[j + 1])):
                        j += 1
                    chunks.append((i, j - i))
                    i = j
                else:
                    i += 1

            pad = (4 - (orig_tr % 4)) % 4
            blob_lo = orig_tr + pad
            blob_hi = tr
            branch_ok = 0
            data_ok = 0
            vol_bytes_ok = 0
            for co_i, clen in chunks:
                # Check if all changed bytes in this chunk lie strictly inside verified DAC volume float fields
                changed_positions = [pos for pos in range(co_i, co_i + clen) if orig_pay[pos] != p[pos]]
                if changed_positions and all(pos in vol_allowed_floats for pos in changed_positions):
                    vol_bytes_ok += len(changed_positions)
                    continue

                matched_br = False
                if inserted > 0 and clen <= 4:
                    for cand_a in (co_i & ~1, (co_i & ~1) - 2):
                        if 0 <= cand_a and (cand_a + 4) <= orig_tr:
                            dec = resolver.decode_branch32(p, cand_a)
                            if dec and blob_lo <= dec[1] < blob_hi:
                                if cand_a <= co_i and (co_i + clen) <= cand_a + 4:
                                    branch_ok += 1
                                    matched_br = True
                                    break
                if matched_br:
                    continue
                if clen == 3 and (orig_pay[co_i] | 0x04) == p[co_i] and orig_pay[co_i + 1] == p[co_i + 1] and (orig_pay[co_i + 2] | 0x40) == p[co_i + 2]:
                    data_ok += 1
                    continue
                if clen == 1 and ((orig_pay[co_i] | 0x04) == p[co_i] or (orig_pay[co_i] | 0x40) == p[co_i]):
                    data_ok += 1
                    continue
                errors.append(f"Unexpected diff in stock image @0x{co_i:06x} len={clen}: {orig_pay[co_i:co_i+clen].hex()} -> {p[co_i:co_i+clen].hex()}")

            # Independent boot-hook Cortex-M33 ISA check on final .bin: walk ldac_register_sep_hook from sep_register_call!
            if inserted > 0 and "sep_register_call" in rf_ref.sites:
                sr_off = rf_ref.sites["sep_register_call"]
                dec_sr = resolver.decode_branch32(p, sr_off)
                if not dec_sr or not (blob_lo <= dec_sr[1] < blob_hi):
                    errors.append(f"sep_register_call @ 0x{sr_off:x} does not branch into injected blob")
                else:
                    # Walk boot hook sequentially until pop {..., pc} / bx lr (max 1 KB) and forbid ANY non-M33 opcode!
                    cur = dec_sr[1]
                    limit = min(blob_hi, cur + 1024)
                    hit_ret = False
                    while cur < limit:
                        if cur + 4 <= limit:
                            hw1, hw2 = struct.unpack_from("<HH", p, cur)
                            if hw1 in (0xF00F, 0xF02F) and (hw2 & 0xF001) == 0xC001:
                                errors.append(f"BOOT HOOK ARMv8.1-M LE opcode @ 0x{base+cur:08x} — fatal on Cortex-M33!")
                                break
                            if (hw1 & 0xFFE0) == 0xF040 and (hw2 & 0xF001) == 0xE001:
                                errors.append(f"BOOT HOOK ARMv8.1-M WLS/DLS opcode @ 0x{base+cur:08x} — fatal on Cortex-M33!")
                                break
                        insns = list(MD.disasm(p[cur:limit], base + cur, count=1))
                        if not insns:
                            errors.append(f"BOOT HOOK undecodable opcode @ 0x{base+cur:08x} ({p[cur:cur+4].hex()})")
                            break
                        ins = insns[0]
                        if ins.mnemonic.split(".")[0].lower() in FORBIDDEN_M33_MNEMONICS:
                            errors.append(f"BOOT HOOK forbidden opcode @ 0x{ins.address:08x}: {ins.mnemonic} {ins.op_str}")
                            break
                        cur += ins.size
                        if (ins.mnemonic.startswith("pop") and "pc" in ins.op_str) or (ins.mnemonic == "bx" and ins.op_str == "lr"):
                            hit_ret = True
                            break
                    if not hit_ret:
                        errors.append(f"BOOT HOOK @ 0x{base+dec_sr[1]:08x} did not terminate cleanly within 1024 B")

            diff_stats = {
                "inserted_bytes": inserted,
                "blob_range": f"0x{blob_lo:x}..0x{blob_hi:x}" if inserted > 0 else "none",
                "verified_branch_sites": branch_ok,
                "verified_data_sites": data_ok,
                "verified_vol_bytes": vol_bytes_ok,
            }

    return {
        "ok": len(errors) == 0,
        "payload_bytes": len(p),
        "remap_limit_bytes": remap_limit,
        "free_after_bytes": free_after,
        "live_crc_tags": live_crcs,
        "diff": diff_stats,
        "errors": errors,
    }


def cmd_inspect(args):
    try:
        rf = resolver.resolve_firmware(args.firmware)
    except Exception as e:
        print(f"[REFUSED / UNSUPPORTED] {args.firmware}")
        print(f"  Reason: {e}")
        sys.exit(2)

    print(f"[COMPATIBLE — UNSIGNED BES] {rf.fw_version}")
    print(f"  Chip / Target : {rf.chip} ({rf.rev_info})")
    print(f"  Flash D-Bus   : 0x{rf.dbus_base:08x}  |  I-Bus delta: {rf.ibus_delta:#x}")
    print(f"  Payload size  : {rf.payload_len:,} B  |  Remap limit: {rf.remap_limit:,} B")
    print(f"  Free headroom : {rf.free_tail_bytes:,} B ({rf.free_tail_bytes/1024:.1f} KB)  |  Insert @ 0x{rf.insert_off:x} (pad={rf.insert_pad})")
    print(f"  DAC Volume    : 128-step max={rf.meta['vol_table_128_max_db']:+.2f} dB (min={rf.meta['vol_table_128_min_db']:.1f}, mute={rf.meta['vol_table_128_mute_db']:.1f}) | ceiling={MAX_SAFE_DAC_DB:+.1f} dB")
    print(f"  Resolved      : {len(rf.funcs)} funcs, {len(rf.ram)} RAM globals, {len(rf.sites)} hook sites")
    for w in rf.warnings:
        print(f"  Note          : {w}")


def cmd_patch(args):
    try:
        codecs = parse_codecs_arg(args.codecs)
        rep = patch_firmware(
            args.firmware,
            args.output,
            opt_level=args.opt,
            codecs=codecs,
            volume_boost_db=args.volume_boost,
            keep_build=args.keep_build,
        )
    except Exception as e:
        print(f"[PATCH FAILED] {args.firmware}: {e}", file=sys.stderr)
        sys.exit(1)

    vb = rep["volume_boost"]
    codecs_lbl = "+".join(c.upper() for c in rep["codecs"]) if rep["codecs"] else "STOCK"
    print(f"[PATCHED & VERIFIED] {rep['fw_version']} ({rep['chip']} {rep['rev_info']})")
    print(f"  Output        : {args.output}")
    print(f"  Codecs        : {codecs_lbl}  |  Opt / Blob: -{rep['opt_level']}, {rep['blob_bytes']:,} B ({rep['blob_bytes']/1024:.2f} KB) @ {rep['insert_off']} (pad={rep['insert_pad']})")
    print(f"  DAC Volume    : +{vb['boost_db']:.1f} dB (stock max {vb['stock_max_db']:+.2f} dB -> {vb['patched_max_db']:+.2f} dB, {vb['entries_modified']} entries)")
    print(f"  Flash free    : {rep['free_before_bytes']/1024:.1f} KB -> {rep['free_after_bytes']/1024:.1f} KB")
    print(f"  Hooks / Data  : {rep['hooks_patched']} branches verified, local_feature {rep['local_feature']}")
    print(f"  FOTA CRC32    : {rep['fota_crc32']} (container + CRC32_OF_IMAGE OK)")
    for w in rep["warnings"]:
        print(f"  Note          : {w}")
    if args.report:
        with open(args.report, "w") as f:
            json.dump(rep, f, indent=2)


def cmd_verify(args):
    rep = verify_firmware(args.firmware, orig_path=args.orig)
    if rep["ok"]:
        print(f"[VERIFY OK] {args.firmware}")
        print(f"  Payload={rep['payload_bytes']:,} B  Free={rep['free_after_bytes']/1024:.1f} KB  LiveCRCs={rep['live_crc_tags']}")
        if rep["diff"]:
            print(f"  Diff: +{rep['diff']['inserted_bytes']:,} B ({rep['diff']['blob_range']}), "
                  f"{rep['diff']['verified_branch_sites']} branch sites + {rep['diff']['verified_data_sites']} data sites + "
                  f"{rep['diff']['verified_vol_bytes']} DAC volume bytes verified")
    else:
        print(f"[VERIFY FAILED] {args.firmware}")
        for err in rep["errors"]:
            print(f"  ERROR: {err}")
        sys.exit(1)


def main():
    ap = argparse.ArgumentParser(description="Universal Multi-Codec (LDAC/aptX HD/aptX) & DAC Volume Patcher for unsigned BES Galaxy Buds")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_ins = sub.add_parser("inspect", help="Inspect firmware compatibility, DAC volume table & resolved anchors")
    p_ins.add_argument("firmware")
    p_ins.set_defaults(func=cmd_inspect)

    p_pat = sub.add_parser("patch", help="Patch firmware with custom codecs and/or DAC volume boost & verify output")
    p_pat.add_argument("firmware", help="Input stock FOTA .bin")
    p_pat.add_argument("-o", "--output", required=True, help="Output patched FOTA .bin")
    p_pat.add_argument("--opt", choices=["auto", "O2", "Os"], default="auto", help="Compiler opt level (default: auto)")
    p_pat.add_argument("--codecs", default="ldac,aptx_hd,aptx", help="Comma-separated codecs: ldac,aptx_hd,aptx,all,none (default: ldac,aptx_hd,aptx)")
    p_pat.add_argument("--volume-boost", type=float, default=0.0, help="Hardware DAC volume boost in dB (0.0..9.0, safely capped at +6.0 dB max)")
    p_pat.add_argument("--keep-build", help="Keep intermediate .h/.ld/.o/.elf files in this directory")
    p_pat.add_argument("--report", help="Write JSON build report to path")
    p_pat.set_defaults(func=cmd_patch)

    p_ver = sub.add_parser("verify", help="Independently verify a patched firmware image")
    p_ver.add_argument("firmware", help="Patched FOTA .bin")
    p_ver.add_argument("--orig", help="Optional original stock FOTA .bin for strict diff verification")
    p_ver.set_defaults(func=cmd_verify)

    args = ap.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()

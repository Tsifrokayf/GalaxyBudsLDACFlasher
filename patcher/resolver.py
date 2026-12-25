#!/opt/homebrew/bin/python3
"""
resolver.py — Universal Signature & Call-Graph Resolver for Samsung Galaxy Buds (BES2700/2800 family).

Automatically locates all firmware functions, RAM globals, struct field offsets,
and all 45/46 LDAC hook sites across BES-based Galaxy Buds firmwares:
  - R510 (Buds2 Pro, best1600)
  - R420 (Buds3 FE,  best1603)
  - R530 (Buds3,     best1603)
  - R540 (Buds4,     best1603)
  - R630 (Buds3 Pro, best1700)
  - R640 (Buds4 Pro, best1702)
"""
from __future__ import annotations

import os
import re
import struct
import zlib
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Tuple
from capstone import Cs, CS_ARCH_ARM, CS_MODE_THUMB, CS_MODE_MCLASS

MD = Cs(CS_ARCH_ARM, CS_MODE_THUMB | CS_MODE_MCLASS)


def decode_branch32(p: bytes, i: int) -> Optional[Tuple[str, int]]:
    """Decode Thumb-2 32-bit BL or unconditional B.W at payload offset i."""
    if i < 0 or i + 4 > len(p):
        return None
    hw1, hw2 = struct.unpack_from("<HH", p, i)
    if (hw1 & 0xF800) != 0xF000:
        return None
    if (hw2 & 0xD000) == 0xD000:
        kind = "BL"
    elif (hw2 & 0xD000) == 0x9000:
        kind = "BW"
    else:
        return None
    S = (hw1 >> 10) & 1
    imm10 = hw1 & 0x3FF
    J1 = (hw2 >> 13) & 1
    J2 = (hw2 >> 11) & 1
    imm11 = hw2 & 0x7FF
    I1 = (~(J1 ^ S)) & 1
    I2 = (~(J2 ^ S)) & 1
    off = (S << 24) | (I1 << 23) | (I2 << 22) | (imm10 << 12) | (imm11 << 1)
    if off & 0x1000000:
        off -= 0x2000000
    return kind, i + 4 + off


def encode_branch32(src_off: int, dst_off: int, is_bl: bool = True) -> bytes:
    """Encode Thumb-2 32-bit BL (is_bl=True) or B.W (is_bl=False)."""
    offset = dst_off - (src_off + 4)
    assert offset % 2 == 0, f"unaligned branch {offset}"
    assert -0x1000000 <= offset < 0x1000000, f"branch out of range: {hex(offset)}"
    b = offset & 0x1FFFFFF
    S = (b >> 24) & 1
    I1 = (b >> 23) & 1
    I2 = (b >> 22) & 1
    imm10 = (b >> 12) & 0x3FF
    imm11 = (b >> 1) & 0x7FF
    J1 = (~(I1 ^ S)) & 1
    J2 = (~(I2 ^ S)) & 1
    hw1 = 0xF000 | (S << 10) | imm10
    hw2 = (0xD000 if is_bl else 0x9000) | (J1 << 13) | (J2 << 11) | imm11
    return struct.pack("<HH", hw1, hw2)


def ldr_pc_val(p: bytes, base: int, ins) -> Optional[int]:
    if ins.mnemonic not in ("ldr", "ldr.w") or "[pc" not in ins.op_str:
        return None
    m = re.search(r"\[pc(?:,\s*#(-?0x[0-9a-f]+|-?\d+))?\]", ins.op_str)
    if not m:
        return None
    imm = int(m.group(1), 0) if m.group(1) else 0
    lo = ((ins.address - base + 4) & ~3) + imm
    if 0 <= lo <= len(p) - 4:
        return struct.unpack_from("<I", p, lo)[0]
    return None


def is_ram(addr: int) -> bool:
    return (addr >> 24) in (0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27)


def disasm_range(p: bytes, base: int, start: int, end: int):
    """Resilient Thumb-2 disassembly that skips over inline literal pools / invalid halfwords."""
    start = max(0, start & ~1)
    end = min(len(p), end & ~1)
    out = []
    cur = start
    while cur < end:
        chunk = list(MD.disasm(p[cur:end], base + cur))
        if chunk:
            out.extend(chunk)
            cur = (chunk[-1].address - base) + chunk[-1].size
        else:
            cur += 2
    return out


def find_str_xrefs(p: bytes, base: int, needle: bytes) -> List[int]:
    pos = p.find(needle)
    if pos == -1:
        return []
    return [m.start() for m in re.finditer(re.escape(struct.pack("<I", base + pos)), p)]


def find_u32_xrefs(p: bytes, val: int, limit: int = 0x380000) -> List[int]:
    return [m.start() for m in re.finditer(re.escape(struct.pack("<I", val)), p[:limit])]


def find_callers(p: bytes, target_off: int, start: int = 0, end: int = 0x380000) -> List[Tuple[int, str]]:
    out = []
    end = min(len(p) - 4, end)
    for i in range(start & ~1, end, 2):
        if (p[i + 1] & 0xF8) == 0xF0:
            r = decode_branch32(p, i)
            if r and r[1] == target_off:
                out.append((i, r[0]))
    return out


def find_func_start(p: bytes, base: int, inside_off: int, max_back: int = 0x300, require_caller: bool = False) -> Optional[int]:
    """Scan backwards from inside_off for a genuine Thumb function prologue (push {..., lr})."""
    lo = max(0, (inside_off - max_back) & ~1)
    cands = []
    for o in range(inside_off & ~1, lo - 2, -2):
        hw1 = struct.unpack_from("<H", p, o)[0]
        is_push = False
        if (hw1 & 0xFF00) == 0xB500:
            is_push = True
        elif hw1 == 0xE92D and o + 4 <= len(p):
            hw2 = struct.unpack_from("<H", p, o + 2)[0]
            if (hw2 & 0x4000) and (hw2 & 0xA000) == 0:
                is_push = True
        if is_push:
            # Verify preceding halfword looks like end of previous function/pool (pop, bx lr, b, nop, or aligned 4)
            ins = list(MD.disasm(p[o : o + 12], base + o))
            if len(ins) >= 3 and ins[0].mnemonic in ("push", "push.w"):
                cands.append(o)
    if not cands:
        return None
    if require_caller:
        for o in cands:
            if find_callers(p, o):
                return o
    return cands[0]


@dataclass
class ResolvedFirmware:
    path: str
    chip: str
    rev_info: str
    fw_version: str
    dbus_base: int
    ibus_delta: int
    payload_len: int
    trailer_off: int
    insert_off: int
    insert_pad: int
    remap_limit: int
    free_tail_bytes: int
    funcs: Dict[str, int] = field(default_factory=dict)
    ram: Dict[str, int] = field(default_factory=dict)
    offs: Dict[str, int] = field(default_factory=dict)
    sites: Dict[str, int] = field(default_factory=dict)
    meta: Dict[str, object] = field(default_factory=dict)
    warnings: List[str] = field(default_factory=list)

    def to_ibus(self, dbus_addr: int, thumb: bool = True) -> int:
        return (dbus_addr + self.ibus_delta) | (1 if thumb else 0)

    def from_ibus(self, ibus_addr: int) -> int:
        return (ibus_addr & ~1) - self.ibus_delta


def parse_fota_container(raw: bytes) -> Tuple[bytes, int, int, int]:
    if len(raw) < 32:
        raise ValueError("File too short for FOTA container")
    magic, total_sz, seg_cnt = struct.unpack_from("<III", raw, 0)
    if magic != 0xCAFECAFE:
        raise ValueError(f"Unsupported container magic 0x{magic:08x} (only 0xCAFECAFE BES FOTA supported)")
    if total_sz != len(raw):
        raise ValueError(f"TotalSize mismatch: header={total_sz} actual={len(raw)}")
    if seg_cnt != 1:
        raise ValueError(f"Expected 1 segment (BES), got {seg_cnt} (likely Broadcom/non-BES)")
    sid, seg_crc, seg_off, seg_sz = struct.unpack_from("<IIII", raw, 12)
    pay = raw[seg_off : seg_off + seg_sz]
    tail_crc, = struct.unpack_from("<I", raw, seg_off + seg_sz)
    calc_crc = zlib.crc32(pay) & 0xFFFFFFFF
    if not (calc_crc == seg_crc == tail_crc):
        raise ValueError(f"FOTA CRC32 mismatch: calc=0x{calc_crc:08x} seg=0x{seg_crc:08x} tail=0x{tail_crc:08x}")
    return pay, sid, seg_off, seg_sz


def resolve_firmware(path: str) -> ResolvedFirmware:
    raw = open(path, "rb").read()
    p, sid, seg_off, seg_sz = parse_fota_container(raw)

    # 1. Verify unsigned BES boot_struct & tail magic
    bm, bflag, bver, bres, binfo = struct.unpack_from("<IHHII", p, 0)
    if bm != 0xFFFFFFFF:
        raise ValueError(f"Invalid BES boot_struct magic 0x{bm:08x}")
    if bflag != 0:
        raise ValueError(f"REFUSING TO PATCH: Secure Boot flag=0x{bflag:04x} != 0 (signed firmware!)")
    if p[-8:-4] != bytes.fromhex("1d3457be"):
        raise ValueError(f"Invalid BES tail magic {p[-8:-4].hex()}")
    base, = struct.unpack_from("<I", p, len(p) - 4)

    # Verify CRC32_OF_IMAGE
    crc_tags = list(re.finditer(rb"CRC32_OF_IMAGE=0x([0-9a-fA-F]{8})", p))
    live_tags = [m for m in crc_tags if int(m.group(1), 16) != 0]
    if not live_tags:
        raise ValueError("No live CRC32_OF_IMAGE tag found")
    for m in live_tags:
        st = int(m.group(1), 16)
        calc = zlib.crc32(p[: m.start() + 17]) & 0xFFFFFFFF
        if st != calc:
            raise ValueError(f"CRC32_OF_IMAGE mismatch @0x{m.start():x}: stored=0x{st:08x} calc=0x{calc:08x}")

    # Trailer tags
    tr = p.rfind(b"OTA_CODE_OFFSET=")
    if tr == -1:
        raise ValueError("OTA_CODE_OFFSET= trailer not found")
    tr_txt = p[max(0, binfo - base) : len(p) - 8].decode("ascii", "replace")
    def tag(k, default="?"):
        m = re.search(rf"{k}=([^\r\n\x00]+)", tr_txt)
        return m.group(1).strip() if m else default

    chip = tag("CHIP")
    rev = tag("REV_INFO")
    co = int(tag("OTA_CODE_OFFSET", "0x20000"), 16)
    ro = int(tag("OTA_REMAP_OFFSET", "0x700000"), 16)
    rsz_s = tag("ACTUAL_FLASH_REMAP_SIZE", "")
    if "-" in rsz_s:
        a, b = rsz_s.split("-", 1)
        remap_limit = int(a, 16) - int(b, 16)
    elif rsz_s.startswith("0x"):
        remap_limit = int(rsz_s, 16)
    else:
        remap_limit = ro - co
    free_tail = remap_limit - len(p)

    vm = re.search(rb"R[0-9A-Z]{3,4}XXU[0-9A-Z]{4,6}", p)
    fw_ver = vm.group(0).decode("ascii") if vm else os.path.basename(path)

    pad = (4 - (tr % 4)) % 4
    insert_off = tr + pad

    rf = ResolvedFirmware(
        path=path, chip=chip, rev_info=rev, fw_version=fw_ver,
        dbus_base=base, ibus_delta=0, payload_len=len(p),
        trailer_off=tr, insert_off=insert_off, insert_pad=pad,
        remap_limit=remap_limit, free_tail_bytes=free_tail,
    )

    # =========================================================================
    # SUBSYSTEM A: Scalable SEP wrapper, I-Bus delta, get_bt_device, btif_a2dp_register
    # =========================================================================
    ssc_el = p.find(bytes.fromhex("750000000301"))
    assert ssc_el != -1, "Scalable elements 75 00 00 00 03 01 not found"
    el_xrefs = find_u32_xrefs(p, base + ssc_el)
    wrapper_off = None
    for x in el_xrefs:
        w_start = find_func_start(p, base, x - 0x10, 0x50)
        if w_start is None:
            continue
        w_insns = disasm_range(p, base, w_start, x)
        if not any(i.mnemonic == "movw" and "#0x7ff" in i.op_str for i in w_insns):
            continue
        bls = [i for i in w_insns if i.mnemonic == "bl"]
        if len(bls) != 2:
            continue
        _, get_dev_off = decode_branch32(p, bls[0].address - base)
        _, btif_reg_off = decode_branch32(p, bls[1].address - base)
        lits = [ldr_pc_val(p, base, i) for i in w_insns]
        lits = [v for v in lits if v is not None]
        cb_ptr = next((v for v in lits if (v & 1) == 1 and not is_ram(v)), None)
        st_ptr = next((v for v in lits if is_ram(v)), None)
        if not (cb_ptr and st_ptr):
            continue
        rf.ibus_delta = (cb_ptr & 0xFF000000) - (base & 0xFF000000)
        strm_off = None
        for i in w_insns:
            if i.mnemonic == "ldr" and i.op_str.startswith("r0, [r0, #"):
                strm_off = int(re.search(r"#(0x[0-9a-f]+|\d+)", i.op_str).group(1), 0)
        assert strm_off is not None
        rf.offs["dev_stream"] = strm_off
        rf.funcs["scalable_sep_wrapper"] = base + w_start
        rf.funcs["get_bt_device"] = base + get_dev_off
        rf.funcs["btif_a2dp_register"] = base + btif_reg_off
        rf.funcs["sep_callback_ibus"] = cb_ptr
        rf.ram["scalable_codec_struct"] = st_ptr
        wrapper_off = w_start
        break
    assert wrapper_off is not None, "Scalable SEP wrapper not found"

    w_callers = find_callers(p, wrapper_off)
    assert len(w_callers) == 1 and w_callers[0][1] == "BL", f"Unexpected scalable wrapper callers: {w_callers}"
    rf.sites["sep_register_call"] = w_callers[0][0]
    assert p.find(b"a2dp_select_ldac_capability") != -1, "a2dp_select_ldac_capability missing"

    # =========================================================================
    # SUBSYSTEM E (PART 1): a2dp_audio_init, memcpy, memset, Scalable vtable & RAM globals
    # =========================================================================
    init_xrefs = find_str_xrefs(p, base, b"a2dp_audio_init\x00")
    assert init_xrefs, "a2dp_audio_init xref not found"
    scan_lo = max(0, init_xrefs[0] - 0x300)
    scan_hi = min(len(p), init_xrefs[-1] + 0x200)
    init_insns = disasm_range(p, base, scan_lo, scan_hi)

    memcpy_copies = []
    memset_calls = []
    for idx, i in enumerate(init_insns):
        if i.mnemonic == "movs" and i.op_str == "r2, #0x70":
            for nxt in init_insns[idx + 1 : idx + 8]:
                if nxt.mnemonic == "bl":
                    _, tgt = decode_branch32(p, nxt.address - base)
                    lits = []
                    for near in init_insns[max(0, idx - 6) : min(len(init_insns), idx + 6)]:
                        v = ldr_pc_val(p, base, near)
                        if v is not None:
                            lits.append(v)
                    flash_src = [v for v in lits if base <= v < base + len(p)]
                    ram_dst = [v for v in lits if is_ram(v)]
                    if flash_src:
                        memcpy_copies.append((nxt.address - base, tgt, flash_src[0], ram_dst[0] if ram_dst else None))
                    else:
                        memset_calls.append((nxt.address - base, tgt))
                    break
    assert len(memcpy_copies) >= 3, f"Expected >=3 vtable memcpy copies in a2dp_audio_init, got {len(memcpy_copies)}"
    scalable_copy = None
    any_ram_dst = next((c[3] for c in memcpy_copies if c[3] is not None), None)
    for call_off, tgt, vtbl_addr, ram_dst in memcpy_copies:
        vt = struct.unpack_from("<28I", p, vtbl_addr - base)
        fn_init_off = rf.from_ibus(vt[10]) - base
        if any(i.mnemonic == "mov.w" and "#0x360" in i.op_str for i in disasm_range(p, base, fn_init_off, fn_init_off + 0x80)):
            scalable_copy = (call_off, tgt, vtbl_addr, ram_dst or any_ram_dst, vt)
            break
    assert scalable_copy is not None, "Could not identify Scalable vtable copy in a2dp_audio_init"
    sc_call_off, memcpy_off, sc_vtbl_addr, vtable_ram_dst, sc_vt = scalable_copy
    rf.sites["a2dp_vtable_memcpy"] = sc_call_off
    rf.funcs["memcpy"] = base + memcpy_off
    if memset_calls:
        rf.funcs["memset"] = base + memset_calls[0][1]
    rf.funcs["scalable_vtable_dbus"] = sc_vtbl_addr
    rf.funcs["vtable_slot_30_ibus"] = sc_vt[12]
    rf.funcs["vtable_slot_3c_ibus"] = sc_vt[15]
    rf.funcs["vtable_slot_44_ibus"] = sc_vt[17]
    rf.funcs["vtable_slot_54_ibus"] = sc_vt[21]
    assert vtable_ram_dst is not None, "vtable_ram_dst not found"
    rf.ram["a2dp_vtable_dst"] = vtable_ram_dst

    # Scalable vtable[+0x58] (packet_free) -> a2dp_audio_heap_free (100% uniform across all 6 models!)
    pf_vt_off = rf.from_ibus(sc_vt[22]) - base
    for i in disasm_range(p, base, pf_vt_off, pf_vt_off + 0x18):
        if i.mnemonic in ("bl", "b.w"):
            _, t = decode_branch32(p, i.address - base)
            rf.funcs["a2dp_audio_heap_free"] = base + t
            break
    assert "a2dp_audio_heap_free" in rf.funcs, "a2dp_audio_heap_free not found in scalable packet_free"

    # Scalable vtable[+0x28] (a2dp_audio_scalable_init) — semantic register tracking (handles R510 AND R420..R640!)
    sc_init_off = rf.from_ibus(sc_vt[10]) - base
    sc_init_insns = disasm_range(p, base, sc_init_off, sc_init_off + 0xB0)
    reg_ram: Dict[str, int] = {}
    r1_reg = "r1"
    for idx, i in enumerate(sc_init_insns):
        v = ldr_pc_val(p, base, i)
        if v is not None and is_ram(v):
            reg_ram[i.op_str.split(",")[0].strip()] = v
        if i.mnemonic == "mov" and i.op_str.endswith(", r1") and idx < 8:
            r1_reg = i.op_str.split(",")[0].strip()
        if i.mnemonic == "mov" and i.op_str.startswith("ip, "):
            src_r = i.op_str.split(",")[1].strip()
            if src_r in reg_ram:
                reg_ram["ip"] = reg_ram[src_r]
        # str r1_saved, [rX] -> scalable_ctx_ptr
        if i.mnemonic in ("str", "str.w") and i.op_str.startswith(f"{r1_reg}, ["):
            mm = re.search(r"\[(r\d+|sb|sl|fp|ip)\]", i.op_str)
            if mm and mm.group(1) in reg_ram and "scalable_ctx_ptr" not in rf.ram:
                rf.ram["scalable_ctx_ptr"] = reg_ram[mm.group(1)]
        # stm rX!, {r0, r1, r2, r3} (first one, before memset) -> scalable_config
        if i.mnemonic in ("stm", "stm.w") and "{r0, r1, r2, r3}" in i.op_str and "scalable_config" not in rf.ram:
            dst_r = i.op_str.split("!")[0].strip()
            if dst_r in reg_ram:
                rf.ram["scalable_config"] = reg_ram[dst_r]
        # bl memset (preceded by movs r2, #0x24; mov r0, rX) -> scalable_lastframe_info & memset
        if i.mnemonic == "bl":
            _, t = decode_branch32(p, i.address - base)
            prevs = sc_init_insns[max(0, idx - 6) : idx]
            if any(x.mnemonic == "movs" and x.op_str == "r1, #0" for x in prevs) and any(x.mnemonic == "movs" and x.op_str == "r2, #0x24" for x in prevs):
                rf.funcs["memset"] = base + t
                for x in reversed(prevs):
                    if x.mnemonic == "mov" and x.op_str.startswith("r0, "):
                        src_r = x.op_str.split(",")[1].strip()
                        if src_r in reg_ram:
                            rf.ram["scalable_lastframe_info"] = reg_ram[src_r]
                        break
            elif any(x.mnemonic == "mov.w" and "#0x360" in x.op_str for x in sc_init_insns[max(0, idx - 10) : idx]):
                rf.funcs["lastframe_info_set"] = base + t
                break
    assert all(k in rf.ram for k in ("scalable_ctx_ptr", "scalable_config", "scalable_lastframe_info")), f"scalable_init RAM missing: {rf.ram}"
    assert "memset" in rf.funcs and "lastframe_info_set" in rf.funcs

    # Scalable vtable[+0x2c] (deinit) -> g_ldac_ctx_slot (stop strictly at pop {..., pc}!)
    sc_deinit_off = rf.from_ibus(sc_vt[11]) - base
    sc_deinit_insns = disasm_range(p, base, sc_deinit_off, sc_deinit_off + 0x38)
    for i in sc_deinit_insns:
        v = ldr_pc_val(p, base, i)
        if v is not None and is_ram(v) and "ldac_ctx_slot" not in rf.ram:
            rf.ram["ldac_ctx_slot"] = v
        if i.mnemonic in ("pop", "pop.w") and "pc" in i.op_str:
            break
    if "ldac_ctx_slot" not in rf.ram:
        # R420/R530/R540: scalable_deinit has no unused pointer slot.
        # Use a2dp_vtable_dst + 0x6c (the trailing reserved/unused word of a2dp_audio_decoder_t in RAM):
        # verified 0x0 in SBC/AAC/Scalable vtables (so switching codecs auto-zeroes it!) and 0 xrefs across firmware!
        slot6c = vtable_ram_dst + 0x6C
        assert (slot6c & 3) == 0 and sc_vt[27] == 0, f"vtable+0x6c non-zero in Flash: 0x{sc_vt[27]:x}"
        assert len(find_u32_xrefs(p, slot6c)) == 0, f"Unexpected direct xref to vtable_dst+0x6c (0x{slot6c:08x})"
        rf.ram["ldac_ctx_slot"] = slot6c
    assert "ldac_ctx_slot" in rf.ram, "safe exclusive ldac_ctx_slot not found"

    # a2dp_audio_heap_malloc
    hm_xrefs = find_str_xrefs(p, base, b"a2dp_audio_heap_malloc\x00")
    assert hm_xrefs
    hm_start = find_func_start(p, base, hm_xrefs[0], 0x80, require_caller=True)
    assert hm_start is not None
    rf.funcs["a2dp_audio_heap_malloc"] = base + hm_start

    # List functions via Scalable vtable[+0x50] (headframe_info_get), [+0x40] (sync), [+0x38] (store)
    hf_off = rf.from_ibus(sc_vt[20]) - base
    hf_insns = disasm_range(p, base, hf_off, hf_off + 0x60)
    hf_bls = []
    for i in hf_insns:
        if i.mnemonic == "bl":
            _, t = decode_branch32(p, i.address - base)
            if base + t != rf.funcs["memset"]:
                hf_bls.append(t)
        if i.mnemonic in ("ldr", "ldr.w") and "#0x" in i.op_str and "[pc" not in i.op_str and "[sp" not in i.op_str:
            mm = re.search(r"#(0x[0-9a-f]+)", i.op_str)
            if mm and 0x70 <= int(mm.group(1), 16) <= 0xC0 and "ctx_input_list" not in rf.offs:
                rf.offs["ctx_input_list"] = int(mm.group(1), 16)
    assert len(hf_bls) >= 3, f"headframe_info_get BLs: {[hex(x) for x in hf_bls]}"
    rf.funcs["a2dp_audio_list_length"] = base + hf_bls[0]
    rf.funcs["a2dp_audio_list_begin"] = base + hf_bls[1]
    rf.funcs["a2dp_audio_list_node"] = base + hf_bls[2]

    sync_off = rf.from_ibus(sc_vt[16]) - base
    for i in disasm_range(p, base, sync_off, sync_off + 0xD0):
        if i.mnemonic == "bl":
            _, t = decode_branch32(p, i.address - base)
            if base + t not in (rf.funcs["a2dp_audio_list_length"], rf.funcs["a2dp_audio_list_begin"], rf.funcs["a2dp_audio_list_node"]) and abs(t - hf_bls[0]) < 0x400:
                rf.funcs["a2dp_audio_list_remove"] = base + t
                break
    st_off = rf.from_ibus(sc_vt[14]) - base
    known_list = {rf.funcs["a2dp_audio_list_length"], rf.funcs["a2dp_audio_list_begin"], rf.funcs["a2dp_audio_list_node"], rf.funcs.get("a2dp_audio_list_remove", 0), rf.funcs["a2dp_audio_heap_malloc"], rf.funcs["a2dp_audio_heap_free"]}
    for i in disasm_range(p, base, st_off, st_off + 0x160):
        if i.mnemonic == "bl":
            _, t = decode_branch32(p, i.address - base)
            if (base + t) not in known_list and abs(t - hf_bls[0]) < 0x400:
                rf.funcs["a2dp_audio_list_append"] = base + t
                break

    # =========================================================================
    # SUBSYSTEM E (PART 2): cc_init (#35), cc_deinit (#37), cc_decode (#38/#39), cc_sync (#21/#23/#24), cc_reset (#22)
    # =========================================================================
    cc_init_call = None
    for idx, i in enumerate(init_insns):
        if i.mnemonic == "uxtb" and i.op_str.startswith("r0,"):
            # Look ahead 1..5 insns for `strh.w r3, [r4, #0x134]` and `bl cc_init`!
            win = init_insns[idx : idx + 7]
            strh_hit = next((x for x in win if x.mnemonic == "strh.w" and "#0x13" in x.op_str), None)
            bl_hit = next((x for x in win if x.mnemonic == "bl"), None)
            if strh_hit and bl_hit:
                cc_init_call = bl_hit.address - base
                _, cc_init_tgt = decode_branch32(p, cc_init_call)
                rf.sites["cc_init_call"] = cc_init_call
                rf.funcs["a2dp_audio_cc_init"] = base + cc_init_tgt
                rf.offs["ctx_seq_init_from_r4"] = int(re.search(r"#(0x[0-9a-f]+)", strh_hit.op_str).group(1), 0)
                break
    assert cc_init_call is not None, "cc_init_call (#35) not found"

    cc_init_off = rf.funcs["a2dp_audio_cc_init"] - base
    deinit_scan = disasm_range(p, base, init_xrefs[-1], init_xrefs[-1] + 0x220)
    for i in deinit_scan:
        if i.mnemonic == "bl":
            _, t = decode_branch32(p, i.address - base)
            if 0 < abs(t - cc_init_off) <= 0x100 and t != cc_init_off:
                rf.sites["cc_deinit_call"] = i.address - base
                rf.funcs["a2dp_audio_cc_deinit"] = base + t
                break
    assert "cc_deinit_call" in rf.sites, "cc_deinit_call (#37) not found"

    # Extract g_a2dp_cc_inited_flag from a2dp_audio_cc_deinit (`ldr r4, [pc, ...]; movs r0, #0x91; strb.w r2, [r4, #0x30]`)
    ccd_off = rf.funcs["a2dp_audio_cc_deinit"] - base
    ccd_insns = disasm_range(p, base, ccd_off, ccd_off + 0x40)
    cc_env_ram = None
    for idx, i in enumerate(ccd_insns):
        if i.mnemonic == "strb.w" and "#0x" in i.op_str:
            reg = re.search(r"\[(r\d+), #(0x[0-9a-f]+)\]", i.op_str)
            if reg:
                off_b = int(reg.group(2), 16)
                rname = reg.group(1)
                for b in range(idx - 1, -1, -1):
                    if ccd_insns[b].mnemonic == "ldr" and ccd_insns[b].op_str.startswith(f"{rname}, [pc,"):
                        v = ldr_pc_val(p, base, ccd_insns[b])
                        if v is not None and is_ram(v):
                            cc_env_ram = v
                            rf.ram["a2dp_cc_inited_flag"] = v + off_b
                            break
                if cc_env_ram:
                    break
    assert "a2dp_cc_inited_flag" in rf.ram, "a2dp_cc_inited_flag not found in cc_deinit"

    # cc_decode_frame (#38, #39) via "feed_encoded_pkt, off core not ready" — scan BACKWARD from xref!
    cc_dec_x = find_str_xrefs(p, base, b"feed_encoded_pkt, off core not ready")
    assert cc_dec_x
    cc_dec_fn = None
    for cand_start in range((cc_dec_x[0] + 0x20) & ~1, max(0, (cc_dec_x[0] - 0x220) & ~1), -2):
        hw1 = struct.unpack_from("<H", p, cand_start)[0]
        if (hw1 & 0xFF00) == 0xB500 or hw1 == 0xE92D:
            cs = find_callers(p, cand_start, max(0, init_xrefs[0] - 0x4000), init_xrefs[0] + 0x4000)
            if len(cs) == 2 and 0x200 < abs(cs[1][0] - cs[0][0]) < 0x1200:
                cc_dec_fn = cand_start
                rf.funcs["a2dp_audio_cc_decode_frame"] = base + cc_dec_fn
                rf.sites["cc_decode_call_1"] = cs[0][0]
                rf.sites["cc_decode_call_2"] = cs[1][0]
                break
    assert cc_dec_fn is not None, "a2dp_audio_cc_decode_frame (#38/#39) not found"

    # cc_sync (#21/#23/#24) & cc_reset (#22) & a2dp_audio_list_remove_free (enclosing cc_sync_call_2!)
    sync_reset_x = find_str_xrefs(p, base, b"[AUD][DECODER][SYNC]reset_data")
    assert sync_reset_x
    sr_insns = disasm_range(p, base, sync_reset_x[0] - 0x280, sync_reset_x[0] + 0x240)
    bl_counts: Dict[int, List[int]] = {}
    for i in sr_insns:
        if i.mnemonic == "bl":
            _, t = decode_branch32(p, i.address - base)
            bl_counts.setdefault(t, []).append(i.address - base)
            if abs(t - cc_init_off) <= 0x240 and t not in (cc_init_off, rf.funcs["a2dp_audio_cc_deinit"] - base):
                rf.sites["cc_reset_call"] = i.address - base
                rf.funcs["a2dp_audio_cc_reset"] = base + t
    list_node_off = rf.funcs["a2dp_audio_list_node"] - base
    for t, calls in bl_counts.items():
        if len(calls) == 3 and abs(t - list_node_off) < 0x100:
            rf.funcs["a2dp_audio_cc_sync"] = base + t
            rf.sites["cc_sync_call_1"] = calls[0]
            rf.sites["cc_sync_call_2"] = calls[1]
            rf.sites["cc_sync_call_3"] = calls[2]
            # The function enclosing cc_sync_call_2 is a2dp_audio_list_remove_free!
            rf_start = find_func_start(p, base, calls[1], 0x60, require_caller=True)
            assert rf_start is not None
            rf.funcs["a2dp_audio_list_remove_free"] = base + rf_start
            break
    assert "cc_reset_call" in rf.sites and "cc_sync_call_1" in rf.sites, "cc_reset/sync missing"

    # a2dp_set_target_jitter_buf_inner & a2dp_audio_context offsets
    tms_x = find_str_xrefs(p, base, b"Actual target jitter buffer %d ms")
    assert tms_x
    tms_fn = None
    ctx_r4 = None
    target_ms_off = None
    for tx in tms_x:
        for cand in range(max(0, (tx - 0x2C0) & ~1), min(len(p) - 0x40, (tx + 0x40) & ~1), 2):
            hw1 = struct.unpack_from("<H", p, cand)[0]
            if (hw1 & 0xFF00) == 0xB500 or hw1 == 0xE92D:
                ins = disasm_range(p, base, cand, cand + 0x38)
                if len(ins) >= 6 and ins[0].mnemonic in ("push", "push.w") and any(x.mnemonic == "vpush" for x in ins[:6]):
                    c4 = None
                    toff = None
                    for x in ins[:14]:
                        v = ldr_pc_val(p, base, x)
                        if v is not None and is_ram(v) and c4 is None:
                            c4 = v
                        if x.mnemonic == "strh.w" and "#0x" in x.op_str and toff is None:
                            mm = re.search(r"#(0x[0-9a-f]+)", x.op_str)
                            if mm and 0x70 <= int(mm.group(1), 16) <= 0x100:
                                toff = int(mm.group(1), 16)
                    if c4 is not None and toff is not None:
                        tms_fn = cand
                        ctx_r4 = c4
                        target_ms_off = toff
                        break
        if ctx_r4 is not None:
            break
    assert ctx_r4 is not None and target_ms_off is not None, "a2dp_set_target_jitter_buf_inner ctx_r4 not found"
    rf.funcs["a2dp_set_target_jitter_buf_inner"] = base + tms_fn
    rf.ram["a2dp_audio_ctx_r4"] = ctx_r4
    rf.ram["a2dp_target_ms"] = ctx_r4 + target_ms_off
    rf.ram["a2dp_seq_init"] = ctx_r4 + rf.offs.get("ctx_seq_init_from_r4", 0x134)
    # Extract dest_packet_mut (+0x1a on R510, +0x1c on R420..R640) and avg_packet_mut (+2) directly from tms_fn!
    tms_body = disasm_range(p, base, tms_fn, tms_fn + 0x1E0)
    mut_offs = sorted({
        int(m.group(1), 16)
        for x in tms_body
        if x.mnemonic == "strh" and "[r4, #0x" in x.op_str
        for m in [re.search(r"#(0x[0-9a-f]+)", x.op_str)]
        if m and 0x14 <= int(m.group(1), 16) <= 0x28
    })
    assert len(mut_offs) >= 2 and mut_offs[1] == mut_offs[0] + 2, f"Unexpected dest/avg packet_mut offsets: {[hex(o) for o in mut_offs]}"
    rf.offs["ctx_dest_packet_mut"] = mut_offs[0]
    rf.offs["ctx_avg_packet_mut"] = mut_offs[1]
    rf.ram["a2dp_dest_packet_mut"] = ctx_r4 + mut_offs[0]
    rf.ram["a2dp_avg_packet_mut"] = ctx_r4 + mut_offs[1]
    rf.ram["a2dp_bits_depth"] = vtable_ram_dst + 5

    # a2dp_set_target_jitter_buf (#34, #44) & inner wrapper (#33)
    send_tms_x = find_str_xrefs(p, base, b"%s send targetms %d")
    assert send_tms_x
    send_tms_fn = find_func_start(p, base, send_tms_x[0], 0x120, require_caller=True)
    assert send_tms_fn is not None
    rf.funcs["a2dp_set_target_jitter_buf"] = base + send_tms_fn
    for c_off, c_kind in find_callers(p, send_tms_fn):
        if c_kind == "BL" and abs(c_off - send_tms_fn) < 0x400:
            rf.sites["target_ms_bl_call"] = c_off
        elif c_kind == "BW":
            rf.sites["target_ms_bw_call"] = c_off
    for c_off, c_kind in find_callers(p, tms_fn, tms_fn, tms_fn + 0x380):
        if c_kind == "BW":
            rf.sites["target_ms_inner_bw_call"] = c_off
            break
    assert "target_ms_bl_call" in rf.sites and "target_ms_inner_bw_call" in rf.sites

    # =========================================================================
    # SUBSYSTEM D (part 1): 864.0f VLDR sites (8) — needed before sysfreq scan
    # =========================================================================
    f864_offs = [mm.start() for mm in re.finditer(re.escape(struct.pack("<f", 864.0)), p[:0x380000])]
    vldr_sites = []
    for fp in f864_offs:
        for o in range(max(0, fp - 0x400), fp, 2):
            hw1, hw2 = struct.unpack_from("<HH", p, o)
            if hw1 == 0xEDDF and (hw2 & 0x0F00) == 0x0A00:
                imm = (hw2 & 0xFF) << 2
                if ((o + 4) & ~3) + imm == fp:
                    assert (hw2 >> 12) == 7, f"864.0f loaded into non-s15 at 0x{o:x}"
                    vldr_sites.append(o)
    assert len(vldr_sites) == 8, f"Expected 8 vldr s15 864.0f sites, got {len(vldr_sites)}"
    for idx, vo in enumerate(vldr_sites, 1):
        rf.sites[f"vldr_864f_{idx}"] = vo

    # app_sysfreq_req, APP_SYSFREQ_USER_A2DP (0x0e on R510/R420, 0x21 on R530/R540/R630/R640!),
    # g_a2dp_sysfreq_req_val (.bss), & g_a2dp_sysfreq_min (.data, right before ctx_r4)
    fp0 = f864_offs[0]
    sf_insns = disasm_range(p, base, fp0 - 0x260, fp0 - 0x40)
    for idx, i in enumerate(sf_insns):
        if i.mnemonic == "movne" and i.op_str.endswith(", #0xf"):
            win = sf_insns[idx : idx + 6]
            mov_u = next((x for x in win if x.mnemonic == "movs" and x.op_str.startswith("r0, #")), None)
            str_r = next((x for x in win if x.mnemonic == "strb"), None)
            bl_sf = next((x for x in win if x.mnemonic == "bl"), None)
            if mov_u and str_r and bl_sf:
                _, t = decode_branch32(p, bl_sf.address - base)
                rf.funcs["app_sysfreq_req"] = base + t
                rf.meta["sysfreq_user_a2dp"] = int(re.search(r"#(0x[0-9a-f]+|\d+)", mov_u.op_str).group(1), 0)
                dst_reg = re.search(r"\[(r\d+)\]", str_r.op_str).group(1)
                near_data_rams = []
                for b in range(idx - 1, max(-1, idx - 35), -1):
                    v = ldr_pc_val(p, base, sf_insns[b])
                    if v is not None and is_ram(v):
                        if sf_insns[b].mnemonic == "ldr" and sf_insns[b].op_str.startswith(f"{dst_reg}, [pc,") and "a2dp_sysfreq_req_val" not in rf.ram:
                            rf.ram["a2dp_sysfreq_req_val"] = v
                        if 0 < (ctx_r4 - v) <= 0x20:
                            near_data_rams.append(v)
                # The 3 consecutive bytes in .data are [sysfreq_min, sysfreq_dest, sysfreq_status]
                if near_data_rams:
                    rf.ram["a2dp_sysfreq_min"] = min(near_data_rams)
                break
    assert "app_sysfreq_req" in rf.funcs and "a2dp_sysfreq_req_val" in rf.ram and "a2dp_sysfreq_min" in rf.ram, \
        f"sysfreq globals missing: funcs={'app_sysfreq_req' in rf.funcs} ram={rf.ram}"

    # g_a2dp_sbm_flag (in tms_fn, 1st BSS literal near a2dp_sysfreq_req_val, within +0x08..+0x20!)
    sbm_cands = [
        v for x in tms_body
        for v in [ldr_pc_val(p, base, x)]
        if v is not None and 0x08 <= (v - rf.ram["a2dp_sysfreq_req_val"]) <= 0x24
    ]
    assert sbm_cands, f"a2dp_sbm_flag not found near sysfreq_req_val=0x{rf.ram['a2dp_sysfreq_req_val']:x}"
    rf.ram["a2dp_sbm_flag"] = sbm_cands[0]

    m3600 = [mm.start() for mm in re.finditer(rb"\x4f\xf4\x58[\x50-\x5f]", p[:0x380000])]
    assert len(m3600) == 1, f"Expected 1 mov.w #0x3600, got {[hex(x) for x in m3600]}"
    rf.sites["dma_buf_3600"] = m3600[0]
    rf.meta["dma_buf_3600_reg"] = disasm_range(p, base, m3600[0], m3600[0] + 4)[0].op_str.split(",")[0].strip()

    m360_cands = [mm.start() for mm in re.finditer(rb"\x4f\xf4\x58[\x70-\x7f]", p[vldr_sites[5] : vldr_sites[6]])]
    assert len(m360_cands) == 1, f"Expected 1 mov.w #0x360 between 864f #6 and #7, got {len(m360_cands)}"
    m360_off = vldr_sites[5] + m360_cands[0]
    rf.sites["frame_samples_360"] = m360_off
    rf.meta["frame_samples_360_reg"] = disasm_range(p, base, m360_off, m360_off + 4)[0].op_str.split(",")[0].strip()
    # Also detect which register holds sample_rate right before mov.w #0x360 (`mov r2, r5` on R510/R420/R530/R540, `mov r2, r6` on R630/R640!)
    pre_360 = disasm_range(p, base, m360_off - 0x14, m360_off)
    sr_reg = next((x.op_str.split(",")[1].strip() for x in reversed(pre_360) if x.mnemonic == "mov" and x.op_str.startswith("r2, r")), "r5")
    rf.meta["frame_samples_sr_reg"] = sr_reg

    # =========================================================================
    # SUBSYSTEM B: Vendor codec detection & config parsing (#8, #9, #14..#18)
    # =========================================================================
    ccfg_x = find_str_xrefs(p, base, b"%s:CodeCfg reset bit per sample to 16 when samplerate is 44.1k")
    assert ccfg_x
    parse_sc_fn = find_func_start(p, base, ccfg_x[0], 0x180, require_caller=True)
    assert parse_sc_fn is not None
    rf.funcs["a2dp_parse_scalable_config"] = base + parse_sc_fn
    psc_callers = [c[0] for c in find_callers(p, parse_sc_fn) if c[1] == "BL"]
    assert len(psc_callers) == 2, f"Expected 2 callers of a2dp_parse_scalable_config, got {[hex(x) for x in psc_callers]}"
    rf.sites["parse_scalable_call_1"] = psc_callers[0]
    rf.sites["parse_scalable_call_2"] = psc_callers[1]

    for label, base_c in [("cmp75_open_1", psc_callers[0]), ("cmp75_open_2", psc_callers[1])]:
        seg_ins = disasm_range(p, base, base_c + 4, base_c + 0x48)
        found = False
        for idx, i in enumerate(seg_ins):
            if i.mnemonic == "cmp" and i.op_str.endswith(", #0x75") and idx > 0 and seg_ins[idx - 1].mnemonic == "ldrb":
                rf.sites[label] = seg_ins[idx - 1].address - base
                rf.meta[label + "_insns"] = (f"{seg_ins[idx-1].mnemonic} {seg_ins[idx-1].op_str}", f"{i.mnemonic} {i.op_str}")
                beq_ins = seg_ins[idx + 1]
                beq_tgt = int(beq_ins.op_str.lstrip("#"), 16) - base
                for bi in disasm_range(p, base, beq_tgt, beq_tgt + 0x40):
                    v = ldr_pc_val(p, base, bi)
                    if v is not None and is_ram(v) and v != rf.ram["scalable_codec_struct"]:
                        rf.ram.setdefault("a2dp_local_codec_elements_base", v)
                if label == "cmp75_open_1":
                    for k in range(idx + 2, len(seg_ins)):
                        if seg_ins[k].mnemonic == "movs" and seg_ins[k].op_str.endswith(", #2"):
                            rf.meta[label + "_resume"] = seg_ins[k].address
                            break
                else:
                    for k in range(idx + 2, len(seg_ins)):
                        if seg_ins[k].mnemonic in ("b", "b.w"):
                            rf.meta[label + "_resume"] = int(seg_ins[k].op_str.lstrip("#"), 16)
                            break
                found = True
                break
        assert found, f"{label} not found after 0x{base_c:x}"

    c14_ins = disasm_range(p, base, psc_callers[0] - 0x800, psc_callers[0] - 0x100)
    for idx, i in enumerate(c14_ins):
        if i.mnemonic == "cmp" and i.op_str.endswith(", #0x75") and idx > 0 and c14_ins[idx - 1].mnemonic == "ldrb":
            nxt = c14_ins[idx + 1]
            if nxt.mnemonic in ("bne", "bne.w"):
                rf.sites["cmp75_copy8"] = c14_ins[idx - 1].address - base
                rf.meta["cmp75_copy8_insns"] = (f"{c14_ins[idx-1].mnemonic} {c14_ins[idx-1].op_str}", f"{i.mnemonic} {i.op_str}")
                rf.meta["cmp75_copy8_resume"] = int(nxt.op_str.lstrip("#"), 16)
                break
    assert "cmp75_copy8" in rf.sites, "cmp75_copy8 (#14) not found"

    c8_hits = []
    for m in re.finditer(rb"\x75[\x28-\x2f]", p[:0x300000]):
        o = m.start()
        if o >= 2:
            ins2 = list(MD.disasm(p[o - 2 : o + 2], base + o - 2))
            if len(ins2) == 2 and ins2[0].mnemonic == "ldrb" and "#0xa]" in ins2[0].op_str and ins2[1].mnemonic == "cmp" and "#0x75" in ins2[1].op_str:
                c8_hits.append((o - 2, f"{ins2[0].mnemonic} {ins2[0].op_str}", f"{ins2[1].mnemonic} {ins2[1].op_str}"))
    assert len(c8_hits) == 1, f"Expected 1 ldrb [rX,#0xa]; cmp #0x75 (#8), got {c8_hits}"
    rf.sites["cmp75_restore"] = c8_hits[0][0]
    rf.meta["cmp75_restore_insns"] = (c8_hits[0][1], c8_hits[0][2])

    st_xrefs = find_u32_xrefs(p, rf.ram["scalable_codec_struct"])
    for sx in st_xrefs:
        if abs(sx - wrapper_off) < 0x80:
            continue
        back_ins = disasm_range(p, base, sx - 0x68, sx)
        for idx, i in enumerate(back_ins):
            if i.mnemonic == "bl" and idx > 0 and back_ins[idx - 1].mnemonic == "mov" and back_ins[idx - 1].op_str.startswith("r1,"):
                if any(x.mnemonic == "eors" for x in back_ins[idx + 1 : idx + 8]):
                    _, tgt = decode_branch32(p, i.address - base)
                    rf.sites["find_local_codec_call"] = i.address - base
                    rf.funcs["a2dp_find_local_codec"] = base + tgt
                    break
        if "find_local_codec_call" in rf.sites:
            break
    assert "find_local_codec_call" in rf.sites, "find_local_codec_call (#9) not found"

    # =========================================================================
    # SUBSYSTEM C: [TW_CORE] SR/bits & 88.2 kHz (#2, #3, #4, #5, #12)
    # =========================================================================
    sr_x = find_str_xrefs(p, base, b"%s:Sample rate :%d")
    assert sr_x
    set_sr_fn = None
    for sx in reversed(sr_x):
        for cand in range(sx & ~1, max(0, sx - 0x120), -2):
            hw1 = struct.unpack_from("<H", p, cand)[0]
            if (hw1 & 0xFF00) == 0xB500:
                ss = disasm_range(p, base, cand, cand + 0xA0)
                if any(i.mnemonic == "movw" and "#0xac44" in i.op_str for i in ss):
                    if cand >= 2 and struct.unpack_from("<H", p, cand - 2)[0] == 0x2200:
                        if find_callers(p, cand - 2):
                            cand -= 2
                    if find_callers(p, cand):
                        set_sr_fn = cand
                        break
        if set_sr_fn is not None:
            break
    assert set_sr_fn is not None, "a2dp_set_sample_rate_and_bits not found"
    rf.funcs["a2dp_set_sample_rate_and_bits"] = base + set_sr_fn
    ss_ins = disasm_range(p, base, set_sr_fn, set_sr_fn + 0xA0)
    for idx, i in enumerate(ss_ins):
        v = ldr_pc_val(p, base, i)
        if v is not None and is_ram(v):
            reg = i.op_str.split(",")[0].strip()
            nxt_ops = ss_ins[idx + 1 : idx + 8]
            if any(x.mnemonic == "ldrb" and f"[{reg}]" in x.op_str for x in nxt_ops):
                rf.ram["bt_audio_sr_enum"] = v
            if any(x.mnemonic == "str" and f"[{reg}]" in x.op_str for x in nxt_ops) and "bt_audio_sr_hz" not in rf.ram:
                if not any(x.mnemonic == "ldr" and f"[{reg}]" in x.op_str for x in nxt_ops[:3]):
                    rf.ram["bt_audio_sr_hz"] = v
    for idx, i in enumerate(ss_ins):
        if i.mnemonic == "bl":
            _, t = decode_branch32(p, i.address - base)
            prevs = ss_ins[max(0, idx - 5) : idx]
            if any(x.mnemonic == "movs" and x.op_str == "r3, #1" for x in prevs) and "af_stream_get_cfg" not in rf.funcs:
                rf.funcs["af_stream_get_cfg"] = base + t
            elif any(x.mnemonic == "str" and "#4]" in x.op_str for x in prevs) and "af_stream_update_dma_buffer" not in rf.funcs:
                rf.funcs["af_stream_update_dma_buffer"] = base + t
        # Also follow cbz target explicitly in case literal pool sits before it
        if i.mnemonic == "cbz" and "af_stream_update_dma_buffer" not in rf.funcs:
            mm = re.search(r"#(0x[0-9a-f]+)", i.op_str)
            if mm:
                cbz_off = int(mm.group(1), 16) - base
                for ci in disasm_range(p, base, cbz_off, cbz_off + 0x18):
                    if ci.mnemonic == "bl":
                        _, t = decode_branch32(p, ci.address - base)
                        rf.funcs["af_stream_update_dma_buffer"] = base + t
                        break
    assert "bt_audio_sr_enum" in rf.ram and "bt_audio_sr_hz" in rf.ram
    assert "af_stream_get_cfg" in rf.funcs and "af_stream_update_dma_buffer" in rf.funcs

    set_sr_callers = [c[0] for c in find_callers(p, set_sr_fn) if c[1] == "BL"]
    strm_open_x = find_str_xrefs(p, base, b"[STRM_PLAYER][OPEN] cur:0x%x%s freq:%d")
    assert strm_open_x and set_sr_callers
    rf.sites["set_sr_call"] = min(set_sr_callers, key=lambda c: abs(c - strm_open_x[0]))

    # Find `a2dp_sample_rate_to_hz` directly via sr_x[0]: GCC shrink-wraps `cmp r0, #8; push {r3, lr}` (08 28 08 b5)!
    sr_hz_fn = None
    for sx in sr_x:
        if sx < set_sr_fn:
            hit = p.rfind(bytes.fromhex("082808b5"), max(0, sx - 0x50), sx)
            if hit != -1:
                sr_hz_fn = hit
                break
            cand = find_func_start(p, base, sx, 0x80, require_caller=True)
            if cand is not None and cand < set_sr_fn:
                sr_hz_fn = cand
                break
    assert sr_hz_fn is not None, "a2dp_sample_rate_to_hz not found"
    rf.funcs["a2dp_sample_rate_to_hz"] = base + sr_hz_fn

    # Find #2, #3, #4, #5 via callers of a2dp_sample_rate_to_hz near `notify a2dp callback`!
    # On R510/R420: notify_a2dp re-parses vendor elements via tw_core_parse_sr (#3) & tw_core_parse_bits (#5) around sr_to_hz (#2, #4).
    # On R530/R540/R630/R640: notify_a2dp directly reads dev->sr [r7,#0x3f] and dev->bits [r7,#0x40] (already set by parse_scalable hook!)
    #   and only calls a2dp_sample_rate_to_hz (hook all callers near notify_x for 88.2kHz support!).
    notify_x = find_str_xrefs(p, base, b"d(%d) notify a2dp callback event=%d")
    assert notify_x
    hz_callers = [c[0] for c in find_callers(p, sr_hz_fn) if c[1] == "BL"]
    near_hz = sorted([c for c in hz_callers if abs(c - notify_x[0]) < 0x1200])
    assert len(near_hz) >= 2, f"Expected >=2 callers of sr_to_hz near notify_x (0x{notify_x[0]:x}), got {[hex(x) for x in hz_callers]}"
    found_tw = False
    for c4 in near_hz:
        pre_bls = [i for i in disasm_range(p, base, c4 - 0x14, c4) if i.mnemonic == "bl"]
        post_bls = [i for i in disasm_range(p, base, c4 + 4, c4 + 0x18) if i.mnemonic == "bl"]
        if pre_bls and post_bls:
            _, t_sr = decode_branch32(p, pre_bls[-1].address - base)
            _, t_bits = decode_branch32(p, post_bls[0].address - base)
            if 0 < (parse_sc_fn - t_sr) <= 0x200 and 0 < (parse_sc_fn - t_bits) <= 0x100:
                rf.funcs["tw_core_parse_sr"] = base + t_sr
                rf.funcs["tw_core_parse_bits"] = base + t_bits
                rf.sites["tw_parse_sr_call"] = pre_bls[-1].address - base
                rf.sites["sr_to_hz_call_2"] = c4
                rf.sites["tw_parse_bits_call"] = post_bls[0].address - base
                c2_cands = [x for x in near_hz if x < c4 and (c4 - x) < 0x200]
                assert c2_cands, f"sr_to_hz_call_1 (#2) not found before 0x{c4:x}"
                rf.sites["sr_to_hz_call_1"] = c2_cands[-1]
                found_tw = True
                break
    if not found_tw:
        # Verify modern notify_a2dp reads [r7, #0x3f] right before near_hz[0]
        pre0 = disasm_range(p, base, near_hz[0] - 0x10, near_hz[0])
        assert any(i.mnemonic == "ldrb.w" and "#0x3f]" in i.op_str for i in pre0), f"Unexpected notify_a2dp sr_to_hz pattern at {[hex(x) for x in near_hz]}"
        for idx_h, hc in enumerate(near_hz, 1):
            rf.sites[f"sr_to_hz_call_{idx_h}"] = hc
        rf.meta["tw_core_reads_dev_fields"] = True

    # =========================================================================
    # SUBSYSTEM F: preparse drop (#25), auto_sync (#40), pre_fill (#41), trigger_delay (#42/#43)
    # =========================================================================
    tm_x = find_str_xrefs(p, base, b"too much packet head %d last frame %d")
    assert tm_x
    tm_ins = disasm_range(p, base, tm_x[0] - 0x200, tm_x[0] + 0x100)
    for idx, i in enumerate(tm_ins):
        if i.mnemonic == "and" and "#0x1f" in i.op_str and idx + 1 < len(tm_ins) and tm_ins[idx + 1].mnemonic == "bl":
            _, t = decode_branch32(p, tm_ins[idx + 1].address - base)
            rf.sites["preparse_drop_call"] = tm_ins[idx + 1].address - base
            rf.funcs["a2dp_preparse_drop"] = base + t
            break
    assert "preparse_drop_call" in rf.sites, "preparse_drop_call (#25) not found"

    # a2dp_audio_get_chopping_ratio() — located right after `too much packet head` (`mov.w #0x3f800000` followed by `vldr s0, [rX]`)
    chop_scan = disasm_range(p, base, tm_x[0], tm_x[0] + 0x500)
    for idx, i in enumerate(chop_scan):
        if "#0x3f800000" in i.op_str:
            # Find the next `vldr s0, [rX]` function immediately following reset_chopping_ratio
            for k in range(idx + 1, min(len(chop_scan) - 1, idx + 20)):
                if chop_scan[k].mnemonic == "vldr" and chop_scan[k].op_str.startswith("s0, [r") and "[pc" not in chop_scan[k].op_str:
                    # Walk back to start of getter (`ldr r3, [pc, #4]` on R510 or `push {r3, lr}` on R420..R640)
                    g_off = chop_scan[k - 1].address - base
                    if k >= 3 and chop_scan[k - 3].mnemonic == "push":
                        g_off = chop_scan[k - 3].address - base
                    elif k >= 4 and chop_scan[k - 4].mnemonic == "push":
                        g_off = chop_scan[k - 4].address - base
                    rf.funcs["a2dp_get_chopping_ratio"] = base + g_off
                    break
            if "a2dp_get_chopping_ratio" in rf.funcs:
                break
    assert "a2dp_get_chopping_ratio" in rf.funcs, "a2dp_get_chopping_ratio() not found"

    as_x = find_str_xrefs(p, base, b"[AUTO_SYNC] status:%d")
    assert as_x
    as_found = False
    for ax in as_x:
        as_ins = disasm_range(p, base, ax - 0x380, ax + 0x380)
        for idx, i in enumerate(as_ins):
            v = ldr_pc_val(p, base, i)
            if v == 96000 and idx + 1 < len(as_ins) and as_ins[idx + 1].mnemonic == "cmp" and as_ins[idx + 1].op_str.startswith("r0,"):
                reg = i.op_str.split(",")[0].strip()
                if as_ins[idx + 1].op_str == f"r0, {reg}":
                    rf.sites["auto_sync_96k_cmp"] = i.address - base
                    rf.meta["auto_sync_96k_reg"] = reg
                    as_found = True
                    break
        if as_found:
            break
    assert as_found, "auto_sync_96k_cmp (#40) not found"

    # #41: a2dp_pre_fill (present on R510/R420/R630/R640; compiled out of a2dp_audio on R530/R540)
    pf_x = find_str_xrefs(p, base, b"start of pre fill")
    if pf_x:
        pf_near = min(pf_x, key=lambda x: abs(x - rf.sites["auto_sync_96k_cmp"]))
        if abs(pf_near - rf.sites["auto_sync_96k_cmp"]) < 0x2000:
            pf_fn = find_func_start(p, base, pf_near, 0x180, require_caller=True)
            assert pf_fn is not None
            rf.funcs["a2dp_pre_fill"] = base + pf_fn
            pf_callers = [c[0] for c in find_callers(p, pf_fn, pf_fn, pf_fn + 0x500) if c[1] == "BL"]
            assert len(pf_callers) == 1, f"Expected 1 pre_fill caller, got {[hex(x) for x in pf_callers]}"
            rf.sites["pre_fill_call"] = pf_callers[0]
        else:
            rf.warnings.append("a2dp_pre_fill absent in a2dp_audio (compiled out on this firmware); skipping optional hook")

    # #42/#43: trigger_delay_set — 2 vcvt callers on R510 (+400ms & direct), 1 unified vcvt caller on R420..R640 (direct)
    tr_x = find_str_xrefs(p, base, b"[STRM_TRIG][A2DP][IBRT] TRIGGER_TYPE_INIT_SYNC needskip:%d, isStarted:%d")
    assert tr_x
    tr_ins = disasm_range(p, base, tr_x[0], tr_x[0] + 0x900)
    vcvt_by_tgt: Dict[int, List[int]] = {}
    for idx, i in enumerate(tr_ins):
        if i.mnemonic == "vcvt.u32.f32" and idx + 2 < len(tr_ins):
            if tr_ins[idx + 1].mnemonic == "vmov" and tr_ins[idx + 2].mnemonic == "bl":
                call_off = tr_ins[idx + 2].address - base
                _, tgt = decode_branch32(p, call_off)
                if tr_x[0] <= tgt <= tr_x[0] + 0x180:
                    vcvt_by_tgt.setdefault(tgt, []).append(call_off)
    assert len(vcvt_by_tgt) == 1, f"Expected 1 trigger_delay target with vcvt after 0x{tr_x[0]:x}, got {vcvt_by_tgt}"
    trig_tgt, trig_calls = next(iter(vcvt_by_tgt.items()))
    rf.funcs["a2dp_trigger_delay_set"] = base + trig_tgt
    if len(trig_calls) == 2:
        rf.sites["trigger_delay_call_1"] = trig_calls[0]
        rf.sites["trigger_delay_call_2"] = trig_calls[1]
    elif len(trig_calls) == 1:
        rf.sites["trigger_delay_call_2"] = trig_calls[0]
    else:
        raise AssertionError(f"Unexpected trigger_delay caller count: {[hex(c) for c in trig_calls]}")

    # =========================================================================
    # SUBSYSTEM G: Delay Report (#6), L2CAP MTU (#7), TWS PLL (#11), curr_a2dp_dev, HCI 0xfca9, rx_gain_3m (#1), 3M EDR (#45/#46)
    # =========================================================================
    dr_x = find_str_xrefs(p, base, b"a2dp delay report %dms dren %d state %d")
    assert dr_x
    dr_fn = find_func_start(p, base, dr_x[0], 0x120, require_caller=True)
    assert dr_fn is not None
    rf.funcs["avdtp_send_delay_report"] = base + dr_fn
    dr_callers = [c[0] for c in find_callers(p, dr_fn) if c[1] == "BL"]
    assert len(dr_callers) == 1, f"Expected 1 avdtp_send_delay_report caller, got {[hex(x) for x in dr_callers]}"
    rf.sites["delay_report_call"] = dr_callers[0]
    for i in disasm_range(p, base, dr_fn, dr_fn + 0x40):
        if i.mnemonic == "ldr" and "[r0, #0x" in i.op_str:
            off_v = int(re.search(r"#(0x[0-9a-f]+)", i.op_str).group(1), 0)
            if 0x60 <= off_v <= 0x90:
                rf.offs["stream_codec"] = off_v
                break
    rf.offs.setdefault("stream_codec", 0x74)

    # #7: L2CAP channel init MTU hook — unique `movw rX, #0x2a7` (679) + `strd [rY, #0x9c]` + trailing `b.w colist_addto_head`
    l2cap_found = False
    for m in re.finditer(b"\x40\xf2", p[:0x380000]):
        o = m.start()
        if o % 2 == 0 and (struct.unpack_from("<H", p, o + 2)[0] & 0xF0FF) == 0x20A7:
            ins = disasm_range(p, base, o, o + 0x74)
            if any(x.mnemonic == "strd" and "#0x9c]" in x.op_str for x in ins):
                bw = next((x for x in ins if x.mnemonic == "b.w"), None)
                if bw is not None:
                    bo = bw.address - base
                    _, tgt = decode_branch32(p, bo)
                    rf.funcs["l2cap_add_channel"] = base + tgt
                    rf.sites["l2cap_mtu_bw_call"] = bo
                    l2cap_found = True
                    break
    assert l2cap_found, "l2cap_mtu_bw_call (#7) not found"

    # #11: TWS PLL window — R510 has 1 call (`movs r0, #0x14; bl`), R420..R640 have 2 (`movs r0, #0x50; bl` & `movs r0, #0x14; bl`)
    ap_x = find_str_xrefs(p, base, b"A2DP Playback: sample rate: %d, bits = %d, channel number = %d, data size:%d")
    assert ap_x
    ap_ins = disasm_range(p, base, ap_x[0], ap_x[0] + 0x300)
    pll_calls: Dict[int, List[Tuple[int, str]]] = {}
    for idx, i in enumerate(ap_ins):
        if i.mnemonic == "movs" and i.op_str in ("r0, #0x14", "r0, #0x50") and idx + 1 < len(ap_ins) and ap_ins[idx + 1].mnemonic == "bl":
            co = ap_ins[idx + 1].address - base
            _, t = decode_branch32(p, co)
            pll_calls.setdefault(t, []).append((co, i.op_str))
    # Pick target called with #0x14 (and also #0x50 on R420..R640)
    pll_match = next(((t, cs) for t, cs in pll_calls.items() if any(op == "r0, #0x14" for _, op in cs)), None)
    assert pll_match is not None, f"tws_pll_window_call (#11) not found near 0x{ap_x[0]:x}: {pll_calls}"
    rf.funcs["set_tws_pll_window"] = base + pll_match[0]
    c14 = next(co for co, op in pll_match[1] if op == "r0, #0x14")
    rf.sites["tws_pll_window_call"] = c14
    c50 = next((co for co, op in pll_match[1] if op == "r0, #0x50"), None)
    if c50 is not None:
        rf.sites["tws_pll_window_call_50"] = c50

    # get_curr_a2dp_device_id():
    # On R420/R530/R540/R630/R640, a2dp_get_chopping_ratio() starts with `push {r3, lr}; bl get_curr_a2dp_device_id`.
    # On R510 (scalar chopping ratio), match `push {r3, lr}; bl X; cmp r0, #0xff; itt eq; ldreq; ldrbeq.w; pop`.
    curr_dev_fn = None
    chop_fn_off = rf.funcs["a2dp_get_chopping_ratio"] - base
    chop_head = disasm_range(p, base, chop_fn_off, chop_fn_off + 0x14)
    if len(chop_head) >= 2 and chop_head[0].mnemonic == "push" and chop_head[1].mnemonic == "bl":
        _, curr_dev_fn = decode_branch32(p, chop_head[1].address - base)
    if curr_dev_fn is None:
        for m in re.finditer(rb"\x08\xb5.{4}\xff\x28\x04\xbf", p[:0x300000], re.DOTALL):
            o = m.start()
            ins = disasm_range(p, base, o, o + 0x34)
            if len(ins) >= 6 and ins[5].mnemonic == "ldrbeq.w" and ins[6].mnemonic == "pop":
                mm1 = re.search(r"#(0x[0-9a-f]+)", ins[5].op_str)
                if mm1:
                    off1 = int(mm1.group(1), 16)
                    if any(x.mnemonic == "ldrb.w" and f"#{hex(off1 + 1)}]" in x.op_str for x in ins[7:]):
                        curr_dev_fn = o
                        break
    assert curr_dev_fn is not None, "get_curr_a2dp_device_id() not found"
    rf.funcs["get_curr_a2dp_device_id"] = base + curr_dev_fn

    # bt_drv_send_hci_cmd (btif_me_send_hci_cmd) — unique wrapper right before "bt_if %s":
    # `push {r4, lr}; sub sp, #0x10; strd r1, r0, [sp, #8]; str r2, [sp, #4]`
    btif_x = find_str_xrefs(p, base, b"bt_if %s\x00")
    assert btif_x, '"bt_if %s" xref not found'
    hci_ins = disasm_range(p, base, btif_x[0] - 0x100, btif_x[0])
    for idx, i in enumerate(hci_ins):
        if i.mnemonic == "push" and idx + 3 < len(hci_ins) and hci_ins[idx + 1].mnemonic == "sub" and "sp, #0x10" in hci_ins[idx + 1].op_str and hci_ins[idx + 2].mnemonic == "strd":
            rf.funcs["bt_drv_send_hci_cmd"] = i.address
            break
    assert "bt_drv_send_hci_cmd" in rf.funcs, "bt_drv_send_hci_cmd not found before bt_if %s"

    acl_x = find_str_xrefs(p, base, b"%s:conn %p, state 0x%x%s")
    assert acl_x
    for off in range(max(0, acl_x[0] - 0x200), acl_x[0] + 0x200, 2):
        ins = list(MD.disasm(p[off : off + 0x10], base + off))
        if len(ins) >= 3 and ins[0].mnemonic == "cbz" and ins[0].op_str.startswith("r0,") and ins[1].mnemonic == "ldrh" and ins[1].op_str.startswith("r0, [r0,"):
            rf.funcs["btif_me_get_acl_conn_handle"] = base + off
            break
    assert "btif_me_get_acl_conn_handle" in rf.funcs, "btif_me_get_acl_conn_handle not found"

    # Optional #1: btdrv_regop_rx_gain_ths_3m_init — ONLY hook if stubbed (best1600 R510)!
    # On best1603 (R420/R530/R540), stock already copies its factory 30-byte 3M RX gain table natively.
    rx_x = find_str_xrefs(p, base, b"btdrv_regop_rx_gain_ths_3m_init")
    if rx_x:
        rx_fn = find_func_start(p, base, rx_x[0], 0x100, require_caller=True)
        if rx_fn is not None:
            rx_callers = [c[0] for c in find_callers(p, rx_fn) if c[1] == "BL"]
            rx_ins = disasm_range(p, base, rx_fn, rx_fn + 0x60)
            has_native_copy = any(i.mnemonic == "strh" and "#0x1c]" in i.op_str for i in rx_ins)
            if len(rx_callers) == 1 and not has_native_copy:
                rf.funcs["btdrv_regop_rx_gain_ths_3m_init"] = base + rx_fn
                rf.sites["rx_gain_ths_3m_call"] = rx_callers[0]
                rx_ram = [v for i in rx_ins for v in [ldr_pc_val(p, base, i)] if v is not None and is_ram(v)]
                if rx_ram:
                    rf.ram["bt_drv_reg_op_ctx"] = rx_ram[0]
                # Enter/exit are the two BLs right after cbz r3 (`0x38a48` / `0x38a84` on R510)
                cbz_idx = next((idx for idx, i in enumerate(rx_ins) if i.mnemonic == "cbz"), -1)
                if cbz_idx != -1:
                    ee_bls = [decode_branch32(p, i.address - base)[1] for i in rx_ins[cbz_idx:] if i.mnemonic == "bl"]
                    # First BL after cbz is timer; enter/exit are the last two distinct BLs near each other (<0x100)
                    for a in range(len(ee_bls) - 1):
                        if 0 < abs(ee_bls[a + 1] - ee_bls[a]) < 0x100:
                            rf.funcs["bt_drv_reg_op_enter"] = base + ee_bls[a]
                            rf.funcs["bt_drv_reg_op_exit"] = base + ee_bls[a + 1]
                            break
                # Best1600 EM RX gain 3M table address (guarded at runtime by `*(u32*)(ctx + 0x98) == reg + 0x20`)
                rf.ram["bt_drv_rx_gain_3m_reg"] = 0xC05443A0
            elif has_native_copy:
                rf.warnings.append("rx_gain_ths_3m_init already copies factory 3M RX gain table natively; preserving stock")
    else:
        rf.warnings.append("rx_gain_ths_3m_init absent (expected on best1700/1702); skipping optional RF gain hook")

    # #45/#46: BT local_feature[] 3M=OFF table
    lf_off = None
    for m in re.finditer(rb"[\x00-\xff]{6}\x7b\x87", p):
        b = m.group(0)
        if b[0] in (0xBF, 0xFF) and (b[1] & 0xE0) == 0xE0 and (b[3] & 0x04) == 0 and (b[5] & 0x40) == 0:
            lf_off = m.start()
            break
    assert lf_off is not None, "local_feature[] 3M=OFF table not found"
    rf.sites["local_feature_3m_off"] = lf_off
    rf.meta["local_feature_old"] = p[lf_off : lf_off + 8].hex()

    # =========================================================================
    # SUBSYSTEM H: Multi-Codec AVDTP (cobuf_malloc, find_local_sep, parse_media_hdr, local_seps off)
    # =========================================================================
    # 1. cobuf_malloc — 2nd BL inside AVDTP DISCOVER response right after "%s %d lsep count %d"
    lsep_str_off = p.find(b"%s %d lsep count %d\x00")
    assert lsep_str_off != -1, '"%s %d lsep count %d" not found'
    lsep_x = find_str_xrefs(p, base, b"%s %d lsep count %d\x00")
    assert lsep_x, '"%s %d lsep count %d" xref not found'
    lsep_ins = disasm_range(p, base, max(0, lsep_x[0] - 0x88), lsep_x[0])
    # Locate the LDR loading lsep_str_vma, then take the BLs following it (1st = trace, 2nd = cobuf_malloc)
    lsep_ldr_idx = next(
        (idx for idx, i in enumerate(lsep_ins) if ldr_pc_val(p, base, i) == base + lsep_str_off),
        0,
    )
    tail_ins = lsep_ins[lsep_ldr_idx:]
    lsep_bls = [decode_branch32(p, i.address - base)[1] for i in tail_ins if i.mnemonic == "bl"]
    assert len(lsep_bls) >= 2, f"Expected >=2 BLs after lsep count %d, got {[hex(x) for x in lsep_bls]}"
    rf.funcs["cobuf_malloc"] = base + lsep_bls[1]

    # 2. stream->local_seps offset from avdtp_send_discover_rsp (`ldr r3, [r7, #0x68]`)
    local_seps_off = None
    for i in tail_ins:
        if i.mnemonic in ("ldr", "ldr.w") and "[pc," not in i.op_str:
            mm = re.search(r"#(0x[0-9a-f]+)\]", i.op_str)
            if mm:
                ov = int(mm.group(1), 16)
                if 0x50 <= ov <= 0x90:
                    local_seps_off = ov
                    break
    assert local_seps_off is not None, "avdtp stream local_seps offset not found"
    rf.offs["stream_local_seps"] = local_seps_off

    # 3. find_local_sep — unique `cmp rX, #0x2d; beq; cmp rX, #0x75; beq; cmp rX, #0x8f`
    fls_cmp = None
    for o in range(0x040000, min(len(p) - 12, 0x240000), 2):
        h0, _, h2, _, h4 = struct.unpack_from("<5H", p, o)
        if (h0 & 0xF8FF) == 0x282D and (h2 & 0xF8FF) == 0x2875 and (h4 & 0xF8FF) == 0x288F:
            fls_cmp = o
            break
    assert fls_cmp is not None, "find_local_sep (cmp 0x2d/0x75/0x8f) not found"
    fls_fn = find_func_start(p, base, fls_cmp, 0x90, require_caller=True)
    assert fls_fn is not None, "find_local_sep function start not found"
    rf.funcs["find_local_sep"] = base + fls_fn
    fls_callers = sorted(c[0] for c in find_callers(p, fls_fn) if c[1] == "BL")
    assert len(fls_callers) >= 1, "No callers for find_local_sep"
    for idx, co in enumerate(fls_callers, 1):
        rf.sites[f"find_local_sep_call_{idx}"] = co

    # 4. btif_a2dp_parse_media_header — `rev16 r1, r1` + `rev r1, r1` + `add.w r0, ip, #0xc`
    pmh_fn = None
    for o in range(0x040000, min(len(p) - 0x60, 0x260000), 2):
        if p[o : o + 2] == b"\x49\xba":
            chunk = p[o : o + 0x58]
            if b"\x09\xba" in chunk and b"\x0c\x00" in chunk:
                for e in range(o - 2, max(0, o - 0x44), -2):
                    if p[e : e + 2] == b"\x00\xb5":
                        pmh_fn = e
                        break
                if pmh_fn is not None:
                    break
    assert pmh_fn is not None, "btif_a2dp_parse_media_header not found"
    rf.funcs["btif_a2dp_parse_media_header"] = base + pmh_fn
    pmh_callers = sorted(c[0] for c in find_callers(p, pmh_fn) if c[1] == "BL")
    assert len(pmh_callers) >= 1, "No callers for btif_a2dp_parse_media_header"
    for idx, co in enumerate(pmh_callers, 1):
        rf.sites[f"parse_media_hdr_call_{idx}"] = co

    # =========================================================================
    # SUBSYSTEM I: Hardware DAC A2DP Volume Tables (128-step AVRCP + 16-step fallback)
    # =========================================================================
    vol128_info = None
    vol16_info = None
    for fn_str in (b"hal_codec_set_dac3_volume_table\x00", b"hal_codec_set_dac_volume_table\x00"):
        vx = find_str_xrefs(p, base, fn_str)
        if not vx:
            continue
        set_fns = set()
        for xr in vx:
            fn = find_func_start(p, base, xr, 0x80, require_caller=True)
            if fn is not None:
                set_fns.add(fn)
        for fn in sorted(set_fns):
            for co, kind in find_callers(p, fn):
                if kind != "BL":
                    continue
                r0v = None
                r1v = None
                for ins in disasm_range(p, base, max(0, co - 24), co):
                    if ins.mnemonic in ("ldr", "ldr.w") and ins.op_str.startswith("r0, [pc,"):
                        r0v = ldr_pc_val(p, base, ins)
                    if ins.mnemonic in ("movs", "mov", "mov.w") and ins.op_str.startswith("r1, #"):
                        r1v = int(ins.op_str.split("#")[1], 0)
                if r0v is None or not (base <= r0v < base + len(p) - 64):
                    continue
                toff = r0v - base
                u0, f1, u2, f3 = struct.unpack_from("<IfIf", p, toff)
                f0, f1b = struct.unpack_from("<ff", p, toff)
                # Detect 8-byte {uint32 tx_pa_gain, float db} vs 4-byte {float db} layout
                if u0 <= 0xFFFF and -115.0 <= f1 <= -25.0 and u2 <= 0xFFFF and -80.0 <= f3 <= -20.0:
                    stride = 8
                    val_off = 4
                elif -115.0 <= f0 <= -25.0 and -80.0 <= f1b <= -20.0:
                    stride = 4
                    val_off = 0
                else:
                    continue
                if r1v == 128:
                    dbs = [struct.unpack_from("<f", p, toff + i * stride + val_off)[0] for i in range(128)]
                    # Sanity: entry 0 is mute (<= -85 dB), entries 1..127 non-decreasing, max <= +6 dB
                    if dbs[0] <= -85.0 and dbs[127] <= 6.0 and all(dbs[i] <= dbs[i + 1] + 0.01 for i in range(1, 127)):
                        vol128_info = (toff, stride, val_off, dbs[0], dbs[1], dbs[127])
                elif r1v == 16:
                    dbs = [struct.unpack_from("<f", p, toff + i * stride + val_off)[0] for i in range(16)]
                    if dbs[0] <= -20.0 and dbs[15] <= 6.0 and all(dbs[i] <= dbs[i + 1] + 0.01 for i in range(0, 15)):
                        vol16_info = (toff, stride, val_off, dbs[0], dbs[15])
        if vol128_info is not None:
            break

    assert vol128_info is not None, "128-step A2DP DAC volume table not found"
    rf.sites["vol_table_128_off"] = vol128_info[0]
    rf.meta["vol_table_128_stride"] = vol128_info[1]
    rf.meta["vol_table_128_val_off"] = vol128_info[2]
    rf.meta["vol_table_128_mute_db"] = round(vol128_info[3], 2)
    rf.meta["vol_table_128_min_db"] = round(vol128_info[4], 2)
    rf.meta["vol_table_128_max_db"] = round(vol128_info[5], 2)
    if vol16_info is not None:
        rf.sites["vol_table_16_off"] = vol16_info[0]
        rf.meta["vol_table_16_stride"] = vol16_info[1]
        rf.meta["vol_table_16_val_off"] = vol16_info[2]
        rf.meta["vol_table_16_max_db"] = round(vol16_info[4], 2)

    return rf


if __name__ == "__main__":
    import sys
    DIR = os.environ.get("BUDS_STOCK_DIR", str(Path(__file__).resolve().parent / "stock"))
    models = sys.argv[1:] or ["R510", "R420", "R530", "R540", "R630", "R640"]
    for m in models:
        fs = sorted([f for f in os.listdir(DIR) if f.startswith(f"FOTA_{m}") and f.endswith(".bin")])
        path = os.path.join(DIR, fs[-1])
        try:
            rf = resolve_firmware(path)
            print(f"\n==================== [{m}] {rf.fw_version} ({rf.chip} {rf.rev_info}) ====================")
            print(f"  base=0x{rf.dbus_base:08x} ibus_delta={rf.ibus_delta:#x} insert=0x{rf.insert_off:x} (pad={rf.insert_pad}) free_tail={rf.free_tail_bytes/1024:.1f} KB")
            print(f"  funcs ({len(rf.funcs)}): get_dev=0x{rf.funcs['get_bt_device']:x} curr_dev=0x{rf.funcs['get_curr_a2dp_device_id']:x} hci=0x{rf.funcs['bt_drv_send_hci_cmd']:x} acl=0x{rf.funcs['btif_me_get_acl_conn_handle']:x}")
            print(f"  ram   ({len(rf.ram)}): " + ", ".join(f"{k}=0x{v:x}" for k, v in sorted(rf.ram.items())))
            print(f"  offs  : {rf.offs}")
            print(f"  meta  : { {k: (hex(v) if isinstance(v, int) else v) for k, v in rf.meta.items()} }")
            print(f"  sites ({len(rf.sites)}): ALL RESOLVED OK")
            if rf.warnings:
                print(f"  warnings: {rf.warnings}")
            if m == "R510":
                expected_sites = {
                    "rx_gain_ths_3m_call": 0x044ff4,
                    "sr_to_hz_call_1": 0x04e760,
                    "tw_parse_sr_call": 0x04e80a,
                    "sr_to_hz_call_2": 0x04e810,
                    "tw_parse_bits_call": 0x04e81a,
                    "delay_report_call": 0x0ec350,
                    "l2cap_mtu_bw_call": 0x0f8056,
                    "cmp75_restore": 0x0fe3c6,
                    "find_local_codec_call": 0x11a162,
                    "dma_buf_3600": 0x11d9fa,
                    "tws_pll_window_call": 0x11db50,
                    "set_sr_call": 0x11f54c,
                    "sep_register_call": 0x123064,
                    "cmp75_copy8": 0x1238fe,
                    "parse_scalable_call_1": 0x123e5e,
                    "cmp75_open_1": 0x123e6c,
                    "parse_scalable_call_2": 0x123f0a,
                    "cmp75_open_2": 0x123f18,
                    "vldr_864f_1": 0x1408de,
                    "vldr_864f_2": 0x14091a,
                    "cc_sync_call_1": 0x140b42,
                    "cc_reset_call": 0x140b74,
                    "cc_sync_call_2": 0x140bb8,
                    "cc_sync_call_3": 0x140c54,
                    "preparse_drop_call": 0x141990,
                    "vldr_864f_3": 0x141bcc,
                    "vldr_864f_4": 0x141c56,
                    "vldr_864f_5": 0x141dfa,
                    "vldr_864f_6": 0x141e1e,
                    "frame_samples_360": 0x141ed8,
                    "vldr_864f_7": 0x14206a,
                    "vldr_864f_8": 0x1420b2,
                    "target_ms_inner_bw_call": 0x1420fe,
                    "target_ms_bl_call": 0x142238,
                    "cc_init_call": 0x142518,
                    "a2dp_vtable_memcpy": 0x1427d8,
                    "cc_deinit_call": 0x1428b2,
                    "cc_decode_call_1": 0x1431be,
                    "cc_decode_call_2": 0x1438c0,
                    "auto_sync_96k_cmp": 0x146c38,
                    "pre_fill_call": 0x147062,
                    "trigger_delay_call_1": 0x147d4e,
                    "trigger_delay_call_2": 0x147dba,
                    "target_ms_bw_call": 0x25ad22,
                    "local_feature_3m_off": 0x29af08,
                }
                mismatches = []
                for k, want in expected_sites.items():
                    got = rf.sites.get(k)
                    if got != want:
                        mismatches.append((k, hex(want), hex(got) if got is not None else None))
                print(f"  R510 EXACT SITES vs R510_ldac_dec.bin: {len(expected_sites)-len(mismatches)}/{len(expected_sites)} | mismatches={mismatches}")
                expected_funcs = {
                    "get_bt_device": 0x3413a024,
                    "btif_a2dp_register": 0x3410ca1c,
                    "scalable_sep_wrapper": 0x34146ad4,
                    "sep_callback_ibus": 0x14143525,
                    "get_curr_a2dp_device_id": 0x34148540,
                    "bt_drv_send_hci_cmd": 0x3410bac4,
                    "btif_me_get_acl_conn_handle": 0x3410f448,
                    "a2dp_parse_scalable_config": 0x34143314,
                    "tw_core_parse_sr": 0x341432ac,
                    "tw_core_parse_bits": 0x341432e4,
                    "a2dp_sample_rate_to_hz": 0x3413d058,
                    "a2dp_set_sample_rate_and_bits": 0x3413d08c,
                    "af_stream_get_cfg": 0x3414aa60,
                    "af_stream_update_dma_buffer": 0x3414ac90,
                    "avdtp_send_delay_report": 0x34116c24,
                    "set_tws_pll_window": 0x3407a174,
                    "a2dp_find_local_codec": 0x3414290c,
                    "l2cap_add_channel": 0x3411cf68,
                    "bt_drv_reg_op_enter": 0x34058a48,
                    "bt_drv_reg_op_exit": 0x34058a84,
                    "a2dp_preparse_drop": 0x34070488,
                    "a2dp_pre_fill": 0x34166eb0,
                    "a2dp_trigger_delay_set": 0x341678f0,
                    "a2dp_set_target_jitter_buf": 0x34162104,
                    "a2dp_set_target_jitter_buf_inner": 0x34161efc,
                    "a2dp_audio_cc_init": 0x341661c8,
                    "a2dp_audio_cc_deinit": 0x3416619c,
                    "a2dp_audio_cc_sync": 0x34160a58,
                    "a2dp_audio_cc_reset": 0x3416611c,
                    "a2dp_audio_cc_decode_frame": 0x34165cc8,
                    "a2dp_audio_heap_malloc": 0x34160950,
                    "a2dp_audio_heap_free": 0x34160764,
                    "a2dp_audio_list_length": 0x34160a00,
                    "a2dp_audio_list_begin": 0x341609a8,
                    "a2dp_audio_list_node": 0x34160a2c,
                    "a2dp_audio_list_remove": 0x34160c20,
                    "a2dp_audio_list_append": 0x34160c24,
                    "a2dp_audio_list_remove_free": 0x34160b8c,
                    "lastframe_info_set": 0x341615f4,
                    "app_sysfreq_req": 0x3415cd78,
                    "a2dp_get_chopping_ratio": 0x34161a60,
                    "memcpy": 0x342913c8,
                    "memset": 0x34291478,
                }
                fm = [(k, hex(w), hex(rf.funcs.get(k, 0))) for k, w in expected_funcs.items() if rf.funcs.get(k) != w]
                print(f"  R510 EXACT FUNCS vs R510_ldac_dec.bin: {len(expected_funcs)-len(fm)}/{len(expected_funcs)} | mismatches={fm}")
        except Exception as e:
            import traceback
            print(f"\n==================== [{m}] FAILED ====================")
            traceback.print_exc()

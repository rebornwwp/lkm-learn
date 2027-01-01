#!/usr/bin/env python3
"""Verify the ELF symbol/section/__param/.modinfo facts taught by lkmpg hello-5.

hello-5 is "Passing Command Line Arguments to a Module". Its parameter macros
(module_param / module_param_array / MODULE_PARM_DESC) are C kernel macros that
expand into concrete ELF data structures and strings. This checker reads them
straight out of the built .ko with readelf and raw section bytes:

  1. `module_init(hello_5_init)` makes GLOBAL `init_module` an alias (same
     value and section index) of LOCAL `hello_5_init` in `.init.text`;
     `module_exit(hello_5_exit)` makes GLOBAL `cleanup_module` an alias of
     LOCAL `hello_5_exit` in `.exit.text`.
  2. Zig exports: `hello5_start` is GLOBAL in `.init.text`, `hello5_stop` is
     GLOBAL in resident `.text`.
  3. The six parameter variables are GLOBAL OBJECTs (upstream's `static` was
     removed so Zig's `extern var` in another translation unit can link) and
     live in RESIDENT `.data`/`.bss` -- NEVER in `.init.data`, because `__param`
     descriptors and sysfs files reference them for the module's lifetime:
       myshort     size 2  .data  initial 1
       myint       size 4  .data  initial 420
       mylong      size 8  .data  initial 9999
       myintarray  size 8  .data  initial {420, 420}
       arr_argc    size 4  .bss (or .data) initial 0 (zero-initialized)
       mystring    size 8  .data  pointer relocated (.rela.data) to "blah"
     Also asserts there is no non-empty `.init.data` section at all.
  4. `__param` section exists with size == 5 * 40 == 200 bytes (five resident
     `struct kernel_param`, each 40 bytes on x86-64). For each `__param_<name>`:
       - LOCAL OBJECT size 40 inside section `__param`;
       - `.perm` (u16 at +24) == upstream permissions (0o660, 0o644, 0o400, 0, 0);
       - `.level` (s8 at +26) == -1 and `.flags` (u8 at +27) == 0;
       - `.ops` relocation (+16) targets param_ops_{short,int,long,charp} or
         param_array_ops;
       - `.arg` relocation (+32) resolves to the backing variable's storage
         (or to `__param_arr_myintarray` for the array parameter);
       - `.name` relocation (+0) resolves to the NUL-terminated parameter name.
  5. `__param_arr_myintarray` is a 32-byte `struct kparam_array` with
       `.max` (u32 @0) == 2 (= ARRAY_SIZE(myintarray)),
       `.elemsize` (u32 @4) == 4 (sizeof(int)),
       `.num` reloc (@+8) -> arr_argc, `.ops` reloc (@+16) -> param_ops_int,
       `.elem` reloc (@+24) -> myintarray.
     Note: relocations in .ko may name either the variable symbol or its
     SECTION symbol + byte addend; both are resolved to (section_ndx, offset).

  6. `.modinfo` contains `license=GPL` exactly once, exactly the five expected
     `parm=<name>:<desc>` strings, exactly the five expected `parmtype=...`
     strings (note array parmtype is `myintarray:array of int`, NOT `int[]`),
     and no `author=`/`description=` (upstream hello-5.c has neither).

Usage:
  check_entry.py --self-test
  check_entry.py MODULE.ko [REPORT_FILE]
"""

from __future__ import annotations

import re
import struct
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

KP_SIZE = 40          # sizeof(struct kernel_param) on x86-64 Linux 5.15
KPA_SIZE = 32         # sizeof(struct kparam_array) on x86-64 Linux 5.15
KP_PERM_OFF = 24      # offsetof(struct kernel_param, perm)
KP_LEVEL_OFF = 26     # offsetof(struct kernel_param, level)
KP_FLAGS_OFF = 27     # offsetof(struct kernel_param, flags)

# (name, size, struct_fmt, init_value, perm, ops_sym, desc, parmtype)
# fmt=None marks mystring (char* pointer verified via relocation to "blah");
# fmt for arr_argc is verified against .bss/.data zero.
PARAM_SPECS = [
    ("myshort", 2, "<h", 1, 0o660, "param_ops_short", "A short integer", "myshort:short"),
    ("myint", 4, "<i", 420, 0o644, "param_ops_int", "An integer", "myint:int"),
    ("mylong", 8, "<q", 9999, 0o400, "param_ops_long", "A long integer", "mylong:long"),
    ("mystring", 8, None, None, 0, "param_ops_charp", "A character string", "mystring:charp"),
    ("myintarray", 8, "<ii", (420, 420), 0, "param_array_ops", "An array of integers", "myintarray:array of int"),
]

EXPECTED_PARM = sorted(f"parm={s[0]}:{s[6]}" for s in PARAM_SPECS)
EXPECTED_PARM_TYPE = sorted(f"parmtype={s[7]}" for s in PARAM_SPECS)


@dataclass
class Sym:
    name: str
    value: int
    size: int
    stype: str
    bind: str
    ndx: str


@dataclass
class Sec:
    ndx: int
    name: str
    stype: str
    off: int
    size: int


@dataclass
class Reloc:
    off: int
    rtype: str
    sym_name: str
    addend: int


def parse_symbols(readelf_s: str) -> dict[str, Sym]:
    syms: dict[str, Sym] = {}
    pat = re.compile(
        r"^\s*\d+:\s+([0-9a-fA-F]+)\s+(\d+)\s+(\S+)\s+(\S+)\s+\S+\s+(\S+)\s+(\S+)"
    )
    for line in readelf_s.splitlines():
        m = pat.match(line)
        if not m:
            continue
        value_hex, size_s, stype, bind, ndx, name = m.groups()
        syms[name] = Sym(name, int(value_hex, 16), int(size_s), stype, bind, ndx)
    return syms


def parse_sections(readelf_S: str) -> dict[str, Sec]:
    sections: dict[str, Sec] = {}
    pat = re.compile(
        r"^\s*\[\s*(\d+)\]\s+(\S+)\s+(\S+)\s+([0-9a-fA-F]+)\s+([0-9a-fA-F]+)\s+([0-9a-fA-F]+)\s+"
    )
    for line in readelf_S.splitlines():
        m = pat.match(line)
        if not m:
            continue
        num_s, name, stype, _addr, off_s, size_s = m.groups()
        if stype == "NULL" or name.startswith(".rela"):
            continue
        sections[name] = Sec(int(num_s), name, stype, int(off_s, 16), int(size_s, 16))
    return sections


def parse_relocs(readelf_r: str) -> dict[str, dict[int, Reloc]]:
    # Keyed by TARGET section name (e.g. "__param", ".data", ".rodata").
    relocs: dict[str, dict[int, Reloc]] = {}
    hdr_pat = re.compile(r"^Relocation section '([^']+)'")
    # Example:
    # 0000000000000010  0000004600000001 R_X86_64_64 0000000000000000 param_ops_long + 0
    # 0000000000000048  0000000e00000001 R_X86_64_64 0000000000000000 .data + 8
    row_pat = re.compile(
        r"^\s*([0-9a-fA-F]+)\s+([0-9a-fA-F]+)\s+(R_\S+)\s+([0-9a-fA-F]+)\s+(\S+)"
        r"(?:\s+([+-])\s*([0-9a-fA-F]+))?\s*$"
    )
    cur: dict[int, Reloc] | None = None
    for line in readelf_r.splitlines():
        hm = hdr_pat.match(line.strip())
        if hm:
            sec_name = hm.group(1)
            target = sec_name[5:] if sec_name.startswith(".rela") else sec_name
            cur = relocs.setdefault(target, {})
            continue
        if cur is None:
            continue
        rm = row_pat.match(line)
        if not rm:
            continue
        off_s, _info, rtype, _val, sym_name, sign, add_s = rm.groups()
        addend = int(add_s, 16) if add_s else 0
        if sign == "-":
            addend = -addend
        cur[int(off_s, 16)] = Reloc(int(off_s, 16), rtype, sym_name, addend)
    return relocs


def modinfo_entries(blob: bytes) -> list[str]:
    return [p.decode("utf-8", "replace") for p in blob.split(b"\0") if p]


def sec_by_ndx(sections: dict[str, Sec], ndx: str) -> Sec | None:
    for s in sections.values():
        if str(s.ndx) == ndx:
            return s
    return None


def slice_sym_bytes(sym: Sym, sections: dict[str, Sec], raw: bytes, nbytes: int) -> bytes | None:
    sec = sec_by_ndx(sections, sym.ndx)
    if sec is None or sec.stype != "PROGBITS":
        return None
    lo = sec.off + sym.value
    hi = lo + nbytes
    if sym.value < 0 or lo < sec.off or hi > sec.off + sec.size or hi > len(raw):
        return None
    return raw[lo:hi]


def resolve_reloc(reloc: Reloc | None, syms: dict[str, Sym]) -> tuple[str, int] | None:
    """Resolve a relocation's target to (section_ndx, byte_offset_in_section).

    Works for both `sym_name + addend` where sym_name is a section symbol
    (`.data + 1c`) and where sym_name is a named symbol (`myint + 0`).
    Returns None for undefined external symbols (caller checks sym_name).
    """
    if reloc is None:
        return None
    sym = syms.get(reloc.sym_name)
    if sym is None or sym.ndx == "UND":
        return None
    return sym.ndx, sym.value + reloc.addend


def read_cstr_at_target(target: tuple[str, int] | None, sections: dict[str, Sec], raw: bytes) -> bytes | None:
    if target is None:
        return None
    ndx, offset = target
    sec = sec_by_ndx(sections, ndx)
    if sec is None or sec.stype != "PROGBITS" or offset < 0 or offset >= sec.size:
        return None
    lo = sec.off + offset
    hi = sec.off + sec.size
    end = raw.find(b"\0", lo, min(hi, len(raw)))
    if end < 0:
        return None
    return raw[lo:end]


def verify(
    syms: dict[str, Sym],
    sections: dict[str, Sec],
    raw: bytes,
    relocs: dict[str, dict[int, Reloc]],
    modinfo_blob: bytes,
) -> list[str]:
    errors: list[str] = []

    def need(name: str) -> Sym | None:
        if name not in syms:
            errors.append(f"missing symbol {name!r} in symbol table")
            return None
        return syms[name]

    for sec_name in (".init.text", ".exit.text", ".text", ".modinfo", "__param", ".data"):
        if sec_name not in sections:
            errors.append(f"missing ELF section {sec_name}")
        elif sections[sec_name].size == 0:
            errors.append(f"ELF section {sec_name} is empty (size 0)")

    # 1 & 2: module_init / module_exit aliases and Zig export placement
    im = need("init_module")
    hi = need("hello_5_init")
    cm = need("cleanup_module")
    he = need("hello_5_exit")
    zs = need("hello5_start")
    ze = need("hello5_stop")

    if im and hi:
        if im.bind != "GLOBAL" or im.ndx == "UND":
            errors.append(f"init_module must be GLOBAL and defined, got bind={im.bind} ndx={im.ndx}")
        if hi.bind != "LOCAL":
            errors.append(f"hello_5_init is declared static, expected bind=LOCAL, got {hi.bind}")
        if (im.value, im.ndx) != (hi.value, hi.ndx):
            errors.append(f"init_module ({im.value:#x}, ndx {im.ndx}) is not an alias of hello_5_init ({hi.value:#x}, ndx {hi.ndx})")
        if ".init.text" in sections and im.ndx != str(sections[".init.text"].ndx):
            errors.append(f"__init expected init_module in .init.text, got ndx {im.ndx}")

    if cm and he:
        if cm.bind != "GLOBAL" or cm.ndx == "UND":
            errors.append(f"cleanup_module must be GLOBAL and defined, got bind={cm.bind} ndx={cm.ndx}")
        if he.bind != "LOCAL":
            errors.append(f"hello_5_exit is declared static, expected bind=LOCAL, got {he.bind}")
        if (cm.value, cm.ndx) != (he.value, he.ndx):
            errors.append(f"cleanup_module ({cm.value:#x}, ndx {cm.ndx}) is not an alias of hello_5_exit ({he.value:#x}, ndx {he.ndx})")
        if ".exit.text" in sections and cm.ndx != str(sections[".exit.text"].ndx):
            errors.append(f"__exit expected cleanup_module in .exit.text, got ndx {cm.ndx}")

    if zs:
        if zs.bind != "GLOBAL" or zs.ndx == "UND":
            errors.append(f"Zig export hello5_start must be GLOBAL defined, got bind={zs.bind} ndx={zs.ndx}")
        if ".init.text" in sections and zs.ndx != str(sections[".init.text"].ndx):
            errors.append(f"hello5_start is init-only code and must be in .init.text (ndx {sections['.init.text'].ndx}), got ndx {zs.ndx}")
    if ze:
        if ze.bind != "GLOBAL" or ze.ndx == "UND":
            errors.append(f"Zig export hello5_stop must be GLOBAL defined, got bind={ze.bind} ndx={ze.ndx}")
        if ".text" in sections and ze.ndx != str(sections[".text"].ndx):
            errors.append(f"hello5_stop expected in resident .text (ndx {sections['.text'].ndx}), got ndx {ze.ndx}")

    # No __initdata in hello-5: parameter backing storage must outlive init.
    if ".init.data" in sections and sections[".init.data"].size > 0:
        errors.append(
            f"unexpected non-empty .init.data section ({sections['.init.data'].size} bytes): "
            "module parameters are referenced by __param/sysfs for the module's lifetime"
        )

    # 3: parameter backing variables covered by PARAM_SPECS (myshort, myint,
    # mylong, mystring, myintarray); arr_argc is checked separately below.
    for name, size, fmt, init_val, _perm, _ops, _desc, _pt in PARAM_SPECS:
        vs = need(name)
        if vs is None:
            continue
        if vs.stype != "OBJECT":
            errors.append(f"{name} must be OBJECT, got {vs.stype}")
        if vs.bind != "GLOBAL":
            errors.append(
                f"{name} must have external linkage for Zig's `extern var` (no `static` in c/main.c), "
                f"expected bind=GLOBAL, got {vs.bind}"
            )
        if vs.size != size:
            errors.append(f"{name} expected size {size}, got {vs.size}")
        vsec = sec_by_ndx(sections, vs.ndx)
        sec_label = vsec.name if vsec else f"ndx {vs.ndx}"
        if sec_label == ".init.data":
            errors.append(f"{name} must NOT be __initdata: __param/sysfs reference it after init frees .init.data")
        if name == "mystring":
            if vsec is None or vsec.name != ".data":
                errors.append(f"mystring (char*) expected in .data, got {sec_label}")
            else:
                r = relocs.get(".data", {}).get(vs.value)
                if r is None:
                    errors.append(f"mystring slot at .data+{vs.value:#x} has no pointer relocation in .rela.data")
                else:
                    sval = read_cstr_at_target(resolve_reloc(r, syms), sections, raw)
                    if sval != b"blah":
                        errors.append(f"mystring default pointer target is {sval!r}, expected b'blah'")
            continue
        if vsec is None or vsec.name != ".data":
            errors.append(f"{name} expected in resident .data, got {sec_label}")
            continue
        blob = slice_sym_bytes(vs, sections, raw, size)
        if blob is None or len(blob) != size or fmt is None:
            errors.append(f"{name} initial bytes could not be read from .data")
            continue
        got = struct.unpack(fmt, blob)
        if len(got) == 1:
            got = got[0]
        if got != init_val:
            errors.append(f"{name} initial value in .data is {got}, expected {init_val}")

    # arr_argc: zero-initialized int, normally in .bss (NOBITS) or .data with 0.
    ac = need("arr_argc")
    if ac:
        if ac.stype != "OBJECT" or ac.size != 4:
            errors.append(f"arr_argc must be OBJECT of size 4, got stype={ac.stype} size={ac.size}")
        if ac.bind != "GLOBAL":
            errors.append(f"arr_argc must be GLOBAL (no `static`), got {ac.bind}")
        acsec = sec_by_ndx(sections, ac.ndx)
        ac_label = acsec.name if acsec else f"ndx {ac.ndx}"
        if ac_label == ".bss":
            pass  # NOBITS: loader zero-fills it; occupies no file bytes.
        elif ac_label == ".data":
            blob = slice_sym_bytes(ac, sections, raw, 4)
            if blob is None or struct.unpack("<i", blob)[0] != 0:
                errors.append("arr_argc in .data does not contain initial value 0")
        else:
            errors.append(f"arr_argc expected in resident .bss or .data, got {ac_label}")

    # 4: __param section: 5 resident struct kernel_param of 40 bytes each
    if "__param" in sections and sections["__param"].size != 5 * KP_SIZE:
        errors.append(
            f"__param section size is {sections['__param'].size} bytes, expected {5 * KP_SIZE} "
            f"(5 x sizeof(struct kernel_param)={KP_SIZE}); are all 5 module_param/array macros present?"
        )
    param_relocs = relocs.get("__param", {})
    for name, _size, _fmt, _init, perm, ops_sym, _desc, _pt in PARAM_SPECS:
        ps = need(f"__param_{name}")
        if ps is None:
            continue
        if ps.bind != "LOCAL" or ps.stype != "OBJECT":
            errors.append(f"__param_{name} must be LOCAL OBJECT (macro uses `static`), got {ps.bind} {ps.stype}")
        if ps.size != KP_SIZE:
            errors.append(f"__param_{name} size is {ps.size}, expected sizeof(struct kernel_param)={KP_SIZE}")
        if "__param" in sections and ps.ndx != str(sections["__param"].ndx):
            errors.append(f"__param_{name} is in section ndx {ps.ndx}, expected __param (ndx {sections['__param'].ndx})")

        # Read raw header bytes of this descriptor via its section offset + value.
        psec = sec_by_ndx(sections, ps.ndx)
        if psec and psec.stype == "PROGBITS":
            lo = psec.off + ps.value
            hdr = raw[lo : lo + KP_SIZE]
            if len(hdr) == KP_SIZE:
                got_perm = struct.unpack("<H", hdr[KP_PERM_OFF : KP_PERM_OFF + 2])[0]
                got_level = struct.unpack("<b", hdr[KP_LEVEL_OFF : KP_LEVEL_OFF + 1])[0]
                got_flags = hdr[KP_FLAGS_OFF]
                if got_perm != perm:
                    errors.append(f"{name}: descriptor .perm is {got_perm:#o}, expected {perm:#o} (octal)")
                if got_level != -1 or got_flags != 0:
                    errors.append(f"{name}: descriptor level/flags are {got_level}/{got_flags}, expected -1/0")

        # .ops at +16 (external symbol -> named relocation)
        rops = param_relocs.get(ps.value + 16)
        if rops is None or rops.sym_name != ops_sym:
            errors.append(
                f"{name}: .ops relocation at __param_{name}+16 is "
                f"{rops.sym_name if rops else None}, expected {ops_sym}"
            )

        # .arg (or .arr) at +32 -> backing variable (or kparam_array for array)
        arg_target_sym_name = "__param_arr_myintarray" if name == "myintarray" else name
        target_sym = syms.get(arg_target_sym_name)
        rarg = param_relocs.get(ps.value + 32)
        if rarg is None:
            errors.append(f"{name}: missing .arg relocation at __param_{name}+32")
        elif target_sym is not None:
            got_target = resolve_reloc(rarg, syms)
            if got_target != (target_sym.ndx, target_sym.value):
                errors.append(
                    f"{name}: .arg relocation resolves to {got_target}, expected {arg_target_sym_name} "
                    f"at ({target_sym.ndx}, {target_sym.value:#x})"
                )

        # .name at +0 -> NUL-terminated parameter name string
        rname = param_relocs.get(ps.value + 0)
        if rname is None:
            errors.append(f"{name}: missing .name relocation at __param_{name}+0")
        else:
            got_name = read_cstr_at_target(resolve_reloc(rname, syms), sections, raw)
            if got_name != name.encode():
                errors.append(f"{name}: descriptor .name string is {got_name!r}, expected {name.encode()!r}")

    # 5: struct kparam_array for myintarray (32 bytes: max, elemsize, num, ops, elem)
    ka = need("__param_arr_myintarray")
    if ka:
        if ka.size != KPA_SIZE or ka.stype != "OBJECT":
            errors.append(f"__param_arr_myintarray must be OBJECT of size {KPA_SIZE}, got {ka.stype} size={ka.size}")
        kab = slice_sym_bytes(ka, sections, raw, KPA_SIZE)
        if kab is None or len(kab) != KPA_SIZE:
            errors.append("__param_arr_myintarray bytes could not be read from its PROGBITS section")
        else:
            max_v, elemsize_v = struct.unpack("<II", kab[0:8])
            if max_v != 2:
                errors.append(f"__param_arr_myintarray .max is {max_v}, expected 2 (ARRAY_SIZE(myintarray))")
            if elemsize_v != 4:
                errors.append(f"__param_arr_myintarray .elemsize is {elemsize_v}, expected 4 (sizeof(int))")

            ksec = sec_by_ndx(sections, ka.ndx)
            krel = relocs.get(ksec.name, {}) if ksec else {}
            r_num = krel.get(ka.value + 8)
            ac_sym = syms.get("arr_argc")
            if r_num is None or ac_sym is None or resolve_reloc(r_num, syms) != (ac_sym.ndx, ac_sym.value):
                errors.append("__param_arr_myintarray .num (+8) relocation does not point to arr_argc")
            r_ops = krel.get(ka.value + 16)
            if r_ops is None or r_ops.sym_name != "param_ops_int":
                errors.append("__param_arr_myintarray .ops (+16) relocation does not target param_ops_int")
            r_elem = krel.get(ka.value + 24)
            arr_sym = syms.get("myintarray")
            if r_elem is None or arr_sym is None or resolve_reloc(r_elem, syms) != (arr_sym.ndx, arr_sym.value):
                errors.append("__param_arr_myintarray .elem (+24) relocation does not point to myintarray")

    # 6: .modinfo strings (parm= from MODULE_PARM_DESC, parmtype= from module_param)
    entries = modinfo_entries(modinfo_blob)
    licenses = [e for e in entries if e.startswith("license=")]
    if licenses != ["license=GPL"]:
        errors.append(f".modinfo license entries must be exactly ['license=GPL'], got {licenses}")
    for tag in ("author=", "description="):
        found = [e for e in entries if e.startswith(tag)]
        if found:
            errors.append(f"unexpected {tag} entry in .modinfo (upstream hello-5.c has no MODULE_{tag[:-1].upper()}): {found}")

    got_parms = sorted(e for e in entries if e.startswith("parm="))
    if got_parms != EXPECTED_PARM:
        errors.append(f".modinfo parm= entries mismatch:\n      got:      {got_parms}\n      expected: {EXPECTED_PARM}")
    got_ptypes = sorted(e for e in entries if e.startswith("parmtype="))
    if got_ptypes != EXPECTED_PARM_TYPE:
        errors.append(f".modinfo parmtype= entries mismatch:\n      got:      {got_ptypes}\n      expected: {EXPECTED_PARM_TYPE}")

    return errors


def build_fixture():
    """Construct a synthetic .ko in memory mirroring the real baseline layout."""
    raw = bytearray(0x2000)
    sec_text = """\
  [Nr] Name              Type            Address          Off    Size   ES Flg Lk Inf Al
  [ 3] .text             PROGBITS        0000000000000000 000100 000100 00  AX  0   0 16
  [ 5] .init.text        PROGBITS        0000000000000000 000200 000100 00  AX  0   0 16
  [ 6] .rela.init.text   RELA            0000000000000000 019e18 0001b0 18   I 45   5  8
  [ 7] .exit.text        PROGBITS        0000000000000000 000300 000040 00  AX  0   0  1
  [10] .rodata           PROGBITS        0000000000000000 000400 000100 00   A  0   0  8
  [11] .rodata.str1.1    PROGBITS        0000000000000000 000500 000100 01 AMS  0   0  1
  [12] .modinfo          PROGBITS        0000000000000000 000a00 000200 00   A  0   0  1
  [13] __param           PROGBITS        0000000000000000 000700 0000c8 00   A  0   0  8
  [20] .data             PROGBITS        0000000000000000 000900 000020 00  WA  0   0  8
  [24] .bss              NOBITS          0000000000000000 000920 000004 00  WA  0   0  4
"""
    # Write .data values (mirrors real baseline offsets: myintarray@0, mystring@8, mylong@0x10, myint@0x18, myshort@0x1c)
    d_off = 0x900
    raw[d_off + 0 : d_off + 8] = struct.pack("<ii", 420, 420)
    raw[d_off + 0x10 : d_off + 0x18] = struct.pack("<q", 9999)
    raw[d_off + 0x18 : d_off + 0x1C] = struct.pack("<i", 420)
    raw[d_off + 0x1C : d_off + 0x1E] = struct.pack("<h", 1)
    # "blah" inside .rodata.str1.1 at offset 0x62
    raw[0x500 + 0x62 : 0x500 + 0x62 + 5] = b"blah\0"

    # __param descriptors at the same offsets as baseline:
    # myintarray@0x00, mystring@0x28, mylong@0x50, myint@0x78, myshort@0xa0
    param_offsets = {
        "myintarray": 0x00,
        "mystring": 0x28,
        "mylong": 0x50,
        "myint": 0x78,
        "myshort": 0xA0,
    }
    perm_by_name = {s[0]: s[4] for s in PARAM_SPECS}
    for name, off in param_offsets.items():
        base = 0x700 + off
        raw[base + KP_PERM_OFF : base + KP_PERM_OFF + 2] = struct.pack("<H", perm_by_name[name])
        raw[base + KP_LEVEL_OFF] = 0xFF  # (s8)-1
        raw[base + KP_FLAGS_OFF] = 0
        # .name string in .rodata at offset 0x40 + off
        str_off = 0x40 + off
        raw[0x400 + str_off : 0x400 + str_off + len(name) + 1] = name.encode() + b"\0"

    # __param_arr_myintarray at .rodata+0x20: max=2, elemsize=4, pointers zero (in relocs)
    raw[0x400 + 0x20 : 0x400 + 0x24] = struct.pack("<I", 2)
    raw[0x400 + 0x24 : 0x400 + 0x28] = struct.pack("<I", 4)

    s_text = """\
   Num:    Value          Size Type    Bind   Vis      Ndx Name
    48: 0000000000000000    15 FUNC    GLOBAL DEFAULT    7 cleanup_module
    49: 0000000000000000    15 FUNC    LOCAL  DEFAULT    7 hello_5_exit
    50: 0000000000000000    20 FUNC    GLOBAL DEFAULT    5 init_module
    51: 0000000000000000    20 FUNC    LOCAL  DEFAULT    5 hello_5_init
    52: 0000000000000020    64 FUNC    GLOBAL DEFAULT    5 hello5_start
    53: 0000000000000000    25 FUNC    GLOBAL DEFAULT    3 hello5_stop
    54: 000000000000001c     2 OBJECT  GLOBAL DEFAULT   20 myshort
    55: 0000000000000018     4 OBJECT  GLOBAL DEFAULT   20 myint
    56: 0000000000000010     8 OBJECT  GLOBAL DEFAULT   20 mylong
    57: 0000000000000008     8 OBJECT  GLOBAL DEFAULT   20 mystring
    58: 0000000000000000     8 OBJECT  GLOBAL DEFAULT   20 myintarray
    59: 0000000000000000     4 OBJECT  GLOBAL DEFAULT   24 arr_argc
    60: 0000000000000000    40 OBJECT  LOCAL  DEFAULT   13 __param_myintarray
    61: 0000000000000028    40 OBJECT  LOCAL  DEFAULT   13 __param_mystring
    62: 0000000000000050    40 OBJECT  LOCAL  DEFAULT   13 __param_mylong
    63: 0000000000000078    40 OBJECT  LOCAL  DEFAULT   13 __param_myint
    64: 00000000000000a0    40 OBJECT  LOCAL  DEFAULT   13 __param_myshort
    65: 0000000000000020    32 OBJECT  LOCAL  DEFAULT   10 __param_arr_myintarray
    70: 0000000000000000     0 NOTYPE  GLOBAL DEFAULT  UND param_ops_long
    71: 0000000000000000     0 NOTYPE  GLOBAL DEFAULT  UND param_array_ops
    75: 0000000000000000     0 NOTYPE  GLOBAL DEFAULT  UND param_ops_short
    76: 0000000000000000     0 NOTYPE  GLOBAL DEFAULT  UND param_ops_charp
    78: 0000000000000000     0 NOTYPE  GLOBAL DEFAULT  UND param_ops_int
   100: 0000000000000000     0 SECTION LOCAL  DEFAULT   10 .rodata
   101: 0000000000000000     0 SECTION LOCAL  DEFAULT   11 .rodata.str1.1
   110: 0000000000000000     0 SECTION LOCAL  DEFAULT   20 .data
   124: 0000000000000000     0 SECTION LOCAL  DEFAULT   24 .bss
"""

    # Build raw relocation table in readelf -rW format
    rel_rows: dict[str, list[str]] = {"__param": [], ".data": [], ".rodata": []}

    def add_reloc(target_sec: str, off: int, sym: str, addend: int, info_idx: int) -> None:
        rel_rows[target_sec].append(
            f"{off:016x}  {info_idx:016x} R_X86_64_64           0000000000000000 {sym} + {addend:x}"
        )

    var_offsets = {"myintarray": 0x0, "mystring": 0x8, "mylong": 0x10, "myint": 0x18, "myshort": 0x1C}
    idx = 1
    for s in PARAM_SPECS:
        name = s[0]
        off = param_offsets[name]
        add_reloc("__param", off + 0, ".rodata", 0x40 + off, idx)
        idx += 1
        add_reloc("__param", off + 16, s[5], 0, idx)
        idx += 1
        if name == "myintarray":
            add_reloc("__param", off + 32, ".rodata", 0x20, idx)  # section symbol + offset
        elif name == "myint":
            add_reloc("__param", off + 32, "myint", 0, idx)       # named symbol + 0
        else:
            add_reloc("__param", off + 32, ".data", var_offsets[name], idx)
        idx += 1

    add_reloc(".data", 0x8, ".rodata.str1.1", 0x62, idx)
    add_reloc(".rodata", 0x28, ".bss", 0, idx + 1)
    add_reloc(".rodata", 0x30, "param_ops_int", 0, idx + 2)
    add_reloc(".rodata", 0x38, ".data", 0, idx + 3)

    r_parts = []
    for target_sec, rows in rel_rows.items():
        rela_name = ".rela" + target_sec
        r_parts.append(f"Relocation section '{rela_name}' at offset 0x18000 contains {len(rows)} entries:")
        r_parts.append("    Offset             Info             Type               Symbol's Value  Symbol's Name + Addend")
        r_parts.extend(rows)
        r_parts.append("")
    r_text = "\n".join(r_parts)

    good_blob = b"\0".join(
        [
            b"license=GPL",
            *[e.encode() for e in EXPECTED_PARM],
            *[e.encode() for e in EXPECTED_PARM_TYPE],
            b"vermagic=5.15.0-217-generic SMP mod_unload modversions",
            b"name=hello_5",
        ]
    ) + b"\0"
    # Store .modinfo bytes in raw at non-overlapping 0xA00 (len < 0x200).
    raw[0xA00 : 0xA00 + len(good_blob)] = good_blob

    syms = parse_symbols(s_text)
    secs = parse_sections(sec_text)
    rels = parse_relocs(r_text)
    return syms, secs, bytes(raw), rels, good_blob


def self_test() -> None:
    syms, secs, raw, rels, good_blob = build_fixture()
    errs = verify(syms, secs, raw, rels, good_blob)
    assert errs == [], f"good fixture failed: {errs}"

    # Case 1: upstream `static` left on a parameter variable -> bind LOCAL
    bad = dict(syms)
    bad["myshort"] = Sym("myshort", 0x1C, 2, "OBJECT", "LOCAL", "20")
    e = verify(bad, secs, raw, rels, good_blob)
    assert any("myshort must have external linkage" in x for x in e), e

    # Case 2: a parameter mistakenly declared __initdata -> in .init.data
    bad_secs = dict(secs)
    bad_secs[".init.data"] = Sec(25, ".init.data", "PROGBITS", 0x950, 4)
    bad_syms = dict(syms)
    bad_syms["myint"] = Sym("myint", 0, 4, "OBJECT", "GLOBAL", "25")
    e = verify(bad_syms, bad_secs, raw, rels, good_blob)
    assert any("must NOT be __initdata" in x for x in e) or any("expected in resident .data" in x for x in e), e
    e2 = verify(syms, bad_secs, raw, rels, good_blob)
    assert any("unexpected non-empty .init.data" in x for x in e2), e2

    # Case 3: wrong initial value in .data (myint = 421 instead of 420)
    raw_bad = bytearray(raw)
    raw_bad[0x900 + 0x18 : 0x900 + 0x1C] = struct.pack("<i", 421)
    e = verify(syms, secs, bytes(raw_bad), rels, good_blob)
    assert any("myint initial value" in x for x in e), e

    # Case 4: mystring default pointer points to a different string
    raw_bad = bytearray(raw)
    raw_bad[0x500 + 0x62 : 0x500 + 0x62 + 5] = b"blax\0"
    e = verify(syms, secs, bytes(raw_bad), rels, good_blob)
    assert any("mystring default pointer" in x for x in e), e

    # Case 5: wrong permission bits in descriptor (myint perm 0666 instead of 0644)
    raw_bad = bytearray(raw)
    raw_bad[0x700 + 0x78 + KP_PERM_OFF : 0x700 + 0x78 + KP_PERM_OFF + 2] = struct.pack("<H", 0o666)
    e = verify(syms, secs, bytes(raw_bad), rels, good_blob)
    assert any(".perm is 0o666, expected 0o644" in x for x in e), e

    # Case 6: wrong .ops target for mystring (param_ops_int instead of param_ops_charp)
    import copy
    rel_bad = copy.deepcopy(rels)
    rel_bad["__param"][0x28 + 16] = Reloc(0x28 + 16, "R_X86_64_64", "param_ops_int", 0)
    e = verify(syms, secs, raw, rel_bad, good_blob)
    assert any("expected param_ops_charp" in x for x in e), e

    # Case 7: .arg of myint points to wrong offset in .data (myshort instead of myint)
    rel_bad = copy.deepcopy(rels)
    rel_bad["__param"][0x78 + 32] = Reloc(0x78 + 32, "R_X86_64_64", ".data", 0x1C, )
    e = verify(syms, secs, raw, rel_bad, good_blob)
    assert any(".arg relocation resolves to" in x for x in e), e

    # Case 8: kparam_array .max is 4 instead of ARRAY_SIZE 2
    raw_bad = bytearray(raw)
    raw_bad[0x400 + 0x20 : 0x400 + 0x24] = struct.pack("<I", 4)
    e = verify(syms, secs, bytes(raw_bad), rels, good_blob)
    assert any(".max is 4, expected 2" in x for x in e), e

    # Case 9: __param section has wrong size (e.g. only 4 descriptors = 160 bytes)
    bad_secs = dict(secs)
    bad_secs["__param"] = Sec(13, "__param", "PROGBITS", 0x700, 160)
    e = verify(syms, bad_secs, raw, rels, good_blob)
    assert any("__param section size is 160" in x for x in e), e

    # Case 10: missing MODULE_PARM_DESC(myintarray, ...) -> 4 parm= strings
    miss_desc = good_blob.replace(b"parm=myintarray:An array of integers\0", b"")
    e = verify(syms, secs, raw, rels, miss_desc)
    assert any("parm= entries mismatch" in x for x in e), e

    # Case 11: wrong array parmtype (`myintarray:int` instead of `myintarray:array of int`)
    bad_pt = good_blob.replace(b"parmtype=myintarray:array of int", b"parmtype=myintarray:int")
    e = verify(syms, secs, raw, rels, bad_pt)
    assert any("parmtype= entries mismatch" in x for x in e), e

    # Case 12: hello5_start put in resident .text instead of .init.text
    bad_syms = dict(syms)
    bad_syms["hello5_start"] = Sym("hello5_start", 0x20, 64, "FUNC", "GLOBAL", "3")
    e = verify(bad_syms, secs, raw, rels, good_blob)
    assert any("hello5_start is init-only code" in x for x in e), e

    # Case 13: arr_argc accidentally placed in .rodata (not writable)
    bad_syms = dict(syms)
    bad_syms["arr_argc"] = Sym("arr_argc", 0x80, 4, "OBJECT", "GLOBAL", "10")
    e = verify(bad_syms, secs, raw, rels, good_blob)
    assert any("arr_argc expected in resident .bss or .data" in x for x in e), e

    # Case 14: extra MODULE_AUTHOR added when upstream hello-5 has none
    extra_author = good_blob + b"author=x\0"
    e = verify(syms, secs, raw, rels, extra_author)
    assert any("unexpected author= entry" in x for x in e), e

    print("check_entry.py self-test: PASS (14 negative cases)")


def main() -> int:
    args = sys.argv[1:]
    if args and args[0] == "--self-test":
        self_test()
        return 0
    if len(args) < 1 or len(args) > 2:
        print(f"usage: {sys.argv[0]} [--self-test] | MODULE_KO [REPORT_FILE]", file=sys.stderr)
        return 2

    ko = args[0]
    s_out = subprocess.check_output(["readelf", "-sW", ko], text=True)
    S_out = subprocess.check_output(["readelf", "-SW", ko], text=True)
    r_out = subprocess.check_output(["readelf", "-rW", ko], text=True)
    syms = parse_symbols(s_out)
    secs = parse_sections(S_out)
    rels = parse_relocs(r_out)
    raw = Path(ko).read_bytes()
    modinfo_blob = b""
    if ".modinfo" in secs:
        sec = secs[".modinfo"]
        modinfo_blob = raw[sec.off : sec.off + sec.size]

    errs = verify(syms, secs, raw, rels, modinfo_blob)
    if errs:
        print(f"{ko}: entry/parameter/section/modinfo check FAILED:", file=sys.stderr)
        for e in errs:
            print(f"  - {e}", file=sys.stderr)
        return 1

    im, hi = syms["init_module"], syms["hello_5_init"]
    cm, he = syms["cleanup_module"], syms["hello_5_exit"]
    zs, ze = syms["hello5_start"], syms["hello5_stop"]
    var_desc = []
    for name, *_ in PARAM_SPECS:
        v = syms[name]
        vsec = sec_by_ndx(secs, v.ndx)
        sname = vsec.name if vsec else v.ndx
        var_desc.append(f"{name}@{sname}+0x{v.value:x}({v.size}B)")
    ac = syms["arr_argc"]
    acsec = sec_by_ndx(secs, ac.ndx)
    var_desc.append(f"arr_argc@{acsec.name if acsec else ac.ndx}+0x{ac.value:x}(4B)")
    ka = syms["__param_arr_myintarray"]
    entries = modinfo_entries(modinfo_blob)
    lines = [
        f"init_module == hello_5_init at value 0x{im.value:x} in .init.text (ndx {im.ndx}), hello_5_init bind={hi.bind}",
        f"cleanup_module == hello_5_exit at value 0x{cm.value:x} in .exit.text (ndx {cm.ndx}), hello_5_exit bind={he.bind}",
        f"hello5_start in .init.text (ndx {zs.ndx}), hello5_stop in .text (ndx {ze.ndx})",
        "6 extern parameter variables (GLOBAL OBJECT, resident): " + ", ".join(var_desc),
        f"__param: {secs['__param'].size} bytes (5 x {KP_SIZE}), perms "
        + ", ".join(f"{n}={perm:#o}" for n, _sz, _f, _iv, perm, _o, _d, _p in PARAM_SPECS),
        f"__param_arr_myintarray: size={ka.size} max=2 elemsize=4 (.num->arr_argc, .elem->myintarray)",
        f".modinfo ({len(modinfo_blob)} bytes, {len(entries)} entries): {len(EXPECTED_PARM)} parm= + {len(EXPECTED_PARM_TYPE)} parmtype= verified; license=GPL",
        "entry/parameter/section/modinfo check: PASS",
    ]
    text = "\n".join(lines) + "\n"
    if len(args) == 2:
        with open(args[1], "w", encoding="utf-8") as f:
            f.write(text)
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())

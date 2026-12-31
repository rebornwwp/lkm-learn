#!/usr/bin/env python3
"""Verify the ELF symbol/section facts taught by lkmpg hello-3 in a built .ko.

Checks (via `readelf -sW`, `readelf -SW` and the raw bytes of `.init.data`):
  1. `module_init(hello_3_init)` makes global `init_module` an alias of
     `hello_3_init`: same Value and same section index, both in `.init.text`;
     `static` gives `hello_3_init` LOCAL binding.
  2. `module_exit(hello_3_exit)` makes global `cleanup_module` an alias of
     `hello_3_exit`: same Value and same section index, both in `.exit.text`;
     `hello_3_exit` is LOCAL.
  3. C's `int hello3_data __initdata = 3;` in c/main.c (no `static`, so Zig's
     `extern var hello3_data` in another translation unit can link to it)
     produces an exact-name GLOBAL OBJECT symbol `hello3_data` of size 4 in
     `.init.data`, and the 4 bytes stored at that symbol's offset in the .ko
     file are little-endian integer 3 (GLOBAL proves external linkage;
     `.init.data` proves `__initdata` was kept).
  4. Zig's `hello3_start` (which reads hello3_data via `extern var`) is GLOBAL
     and placed in `.init.text` -- NOT `.text` -- so MODPOST sees no illegal
     `.text` -> `.init.data` reference and both code and data are reclaimed.
  5. Zig's `hello3_stop` is GLOBAL and placed in ordinary resident `.text`.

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
    off: int
    size: int


def parse_symbols(readelf_s: str) -> dict[str, Sym]:
    syms: dict[str, Sym] = {}
    # Example: " 50: 0000000000000000    20 FUNC    GLOBAL DEFAULT    5 init_module"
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
    # Example: "  [ 5] .init.text PROGBITS 0000000000000000 0000dd 000014 00 AX 0 0 1"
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
        sections[name] = Sec(int(num_s), name, int(off_s, 16), int(size_s, 16))
    return sections


def find_data_symbol(syms: dict[str, Sym]) -> Sym | None:
    # Defined in C (c/main.c) as `int hello3_data __initdata = 3;`, so its ELF
    # symbol name is exactly `hello3_data` with GLOBAL binding (not Zig's __<id>).
    return syms.get("hello3_data")


def verify(syms: dict[str, Sym], sections: dict[str, Sec], init_data_blob: bytes) -> list[str]:
    errors: list[str] = []

    def need(name: str) -> Sym | None:
        if name not in syms:
            errors.append(f"missing symbol {name!r} in symbol table")
            return None
        return syms[name]

    for sec in (".init.text", ".init.data", ".exit.text", ".text"):
        if sec not in sections:
            errors.append(f"missing ELF section {sec}")
        elif sec != ".text" and sections[sec].size == 0:
            errors.append(f"ELF section {sec} is empty (size 0)")

    # 1 & 2: module_init / module_exit alias + static binding + section placement
    im = need("init_module")
    hi = need("hello_3_init")
    cm = need("cleanup_module")
    he = need("hello_3_exit")
    zs = need("hello3_start")
    ze = need("hello3_stop")

    if im and hi:
        if im.bind != "GLOBAL" or im.ndx == "UND":
            errors.append(f"init_module must be GLOBAL and defined, got bind={im.bind} ndx={im.ndx}")
        if hi.bind != "LOCAL":
            errors.append(f"hello_3_init is declared static, expected bind=LOCAL, got {hi.bind}")
        if (im.value, im.ndx) != (hi.value, hi.ndx):
            errors.append(
                f"init_module ({im.value:#x}, ndx {im.ndx}) is not an alias of hello_3_init ({hi.value:#x}, ndx {hi.ndx})"
            )
        if ".init.text" in sections:
            want = str(sections[".init.text"].ndx)
            if im.ndx != want or hi.ndx != want:
                errors.append(f"__init expected both in .init.text (ndx {want}), got {im.ndx} and {hi.ndx}")

    if cm and he:
        if cm.bind != "GLOBAL" or cm.ndx == "UND":
            errors.append(f"cleanup_module must be GLOBAL and defined, got bind={cm.bind} ndx={cm.ndx}")
        if he.bind != "LOCAL":
            errors.append(f"hello_3_exit is declared static, expected bind=LOCAL, got {he.bind}")
        if (cm.value, cm.ndx) != (he.value, he.ndx):
            errors.append(
                f"cleanup_module ({cm.value:#x}, ndx {cm.ndx}) is not an alias of hello_3_exit ({he.value:#x}, ndx {he.ndx})"
            )
        if ".exit.text" in sections:
            want = str(sections[".exit.text"].ndx)
            if cm.ndx != want or he.ndx != want:
                errors.append(f"__exit expected both in .exit.text (ndx {want}), got {cm.ndx} and {he.ndx}")

    # 3: hello3_data in .init.data as GLOBAL 4-byte OBJECT with initial value 3
    dsym = find_data_symbol(syms)
    if dsym is None:
        errors.append(
            "missing symbol 'hello3_data' in symbol table "
            "(expected C `int hello3_data __initdata = 3;` in c/main.c)"
        )
    else:
        if dsym.stype != "OBJECT":
            errors.append(f"{dsym.name} must be OBJECT, got {dsym.stype}")
        if dsym.bind != "GLOBAL":
            errors.append(
                f"{dsym.name} must have external linkage for Zig's `extern var` (no `static` in C), "
                f"expected bind=GLOBAL, got {dsym.bind}"
            )
        if dsym.size != 4:
            errors.append(f"{dsym.name} is c_int (4 bytes), expected size 4, got {dsym.size}")
        if ".init.data" not in sections:
            errors.append(
                f"{dsym.name} is at ndx {dsym.ndx}, but ELF section .init.data does not exist "
                "(is `__initdata` missing on C's hello3_data?)"
            )
        else:
            want = str(sections[".init.data"].ndx)
            if dsym.ndx != want:
                errors.append(f"{dsym.name} expected in .init.data (ndx {want}), got ndx {dsym.ndx}")
            if dsym.ndx == want:
                if dsym.size == 4 and 0 <= dsym.value and dsym.value + 4 <= len(init_data_blob):
                    val = struct.unpack("<i", init_data_blob[dsym.value : dsym.value + 4])[0]
                    if val != 3:
                        errors.append(f"{dsym.name} initial value in .init.data is {val}, expected 3")
                else:
                    errors.append(f"{dsym.name} offset {dsym.value} out of range of .init.data blob ({len(init_data_blob)} bytes)")

    # 4: hello3_start must live in .init.text (reads .init.data, reclaimed with it)
    if zs:
        if zs.bind != "GLOBAL" or zs.ndx == "UND":
            errors.append(f"Zig export hello3_start must be GLOBAL defined, got bind={zs.bind} ndx={zs.ndx}")
        if ".init.text" in sections and zs.ndx != str(sections[".init.text"].ndx):
            errors.append(
                f"hello3_start reads __initdata hello3_data so it must be in .init.text (ndx {sections['.init.text'].ndx}), got ndx {zs.ndx}"
            )

    # 5: hello3_stop stays in resident .text (runs on rmmod, after init is gone)
    if ze:
        if ze.bind != "GLOBAL" or ze.ndx == "UND":
            errors.append(f"Zig export hello3_stop must be GLOBAL defined, got bind={ze.bind} ndx={ze.ndx}")
        if ".text" in sections and ze.ndx != str(sections[".text"].ndx):
            errors.append(f"hello3_stop expected in resident .text (ndx {sections['.text'].ndx}), got ndx {ze.ndx}")

    return errors


def self_test() -> None:
    s_text = """\
   Num:    Value          Size Type    Bind   Vis      Ndx Name
    48: 0000000000000000    15 FUNC    GLOBAL DEFAULT    7 cleanup_module
    49: 0000000000000000    15 FUNC    LOCAL  DEFAULT    7 hello_3_exit
    50: 0000000000000000    20 FUNC    GLOBAL DEFAULT    5 init_module
    51: 0000000000000000    20 FUNC    LOCAL  DEFAULT    5 hello_3_init
    52: 0000000000000020   564 FUNC    GLOBAL DEFAULT    5 hello3_start
    53: 0000000000000040    25 FUNC    GLOBAL DEFAULT    3 hello3_stop
    54: 0000000000000000     4 OBJECT  GLOBAL DEFAULT   24 hello3_data
"""
    sec_text = """\
  [Nr] Name              Type            Address          Off    Size   ES Flg Lk Inf Al
  [ 3] .text             PROGBITS        0000000000000000 0000a0 00037b 00  AX  0   0 16
  [ 5] .init.text        PROGBITS        0000000000000000 000420 000254 00  AX  0   0 16
  [ 6] .rela.init.text   RELA            0000000000000000 019e18 0001b0 18   I 45   5  8
  [ 7] .exit.text        PROGBITS        0000000000000000 000674 00000f 00  AX  0   0  1
  [24] .init.data        PROGBITS        0000000000000000 000aec 000004 00  WA  0   0  4
"""
    syms = parse_symbols(s_text)
    secs = parse_sections(sec_text)
    blob3 = struct.pack("<i", 3)
    assert verify(syms, secs, blob3) == []

    # Case 1: C hello3_data left in ordinary .data (missing `__initdata`)
    bad = dict(syms)
    bad["hello3_data"] = Sym("hello3_data", 0, 4, "OBJECT", "GLOBAL", "3")
    errs = verify(bad, secs, blob3)
    assert any("expected in .init.data" in e for e in errs), errs

    # Case 2: C hello3_data declared `static` (LOCAL instead of GLOBAL; Zig extern cannot link)
    bad2 = dict(syms)
    bad2["hello3_data"] = Sym("hello3_data", 0, 4, "OBJECT", "LOCAL", "24")
    errs2 = verify(bad2, secs, blob3)
    assert any("expected bind=GLOBAL" in e for e in errs2), errs2

    # Case 3: wrong initial value stored in .init.data
    errs3 = verify(syms, secs, struct.pack("<i", 4))
    assert any("initial value" in e and "expected 3" in e for e in errs3), errs3

    # Case 4: hello3_start lost linksection(".init.text") while reading .init.data
    # (the classic MODPOST section-mismatch case: .text -> .init.data)
    bad4 = dict(syms)
    bad4["hello3_start"] = Sym("hello3_start", 0x20, 564, "FUNC", "GLOBAL", "3")
    errs4 = verify(bad4, secs, blob3)
    assert any("must be in .init.text" in e for e in errs4), errs4

    # Case 5: hello3_stop put in .exit.text instead of resident .text -> must fail .text check
    bad5 = dict(syms)
    bad5["hello3_stop"] = Sym("hello3_stop", 0, 25, "FUNC", "GLOBAL", "7")
    errs5 = verify(bad5, secs, blob3)
    assert any("hello3_stop expected in resident .text" in e for e in errs5), errs5

    print("check_entry.py self-test: PASS")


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
    syms = parse_symbols(s_out)
    secs = parse_sections(S_out)
    init_blob = b""
    if ".init.data" in secs:
        sec = secs[".init.data"]
        init_blob = Path(ko).read_bytes()[sec.off : sec.off + sec.size]

    errs = verify(syms, secs, init_blob)
    if errs:
        print(f"{ko}: entry/section check FAILED:", file=sys.stderr)
        for e in errs:
            print(f"  - {e}", file=sys.stderr)
        return 1

    im, hi = syms["init_module"], syms["hello_3_init"]
    cm, he = syms["cleanup_module"], syms["hello_3_exit"]
    dsym = find_data_symbol(syms)
    assert dsym is not None
    zs, ze = syms["hello3_start"], syms["hello3_stop"]
    lines = [
        f"init_module == hello_3_init at value 0x{im.value:x} in .init.text (ndx {im.ndx}), hello_3_init bind={hi.bind}",
        f"cleanup_module == hello_3_exit at value 0x{cm.value:x} in .exit.text (ndx {cm.ndx}), hello_3_exit bind={he.bind}",
        f"{dsym.name}: {dsym.bind} {dsym.stype} size={dsym.size} in .init.data (ndx {dsym.ndx}), initial bytes={init_blob[dsym.value:dsym.value+4].hex()} (int 3)",
        f"hello3_start in .init.text (ndx {zs.ndx}), hello3_stop in .text (ndx {ze.ndx})",
        "entry/section check: PASS",
    ]
    text = "\n".join(lines) + "\n"
    if len(args) == 2:
        with open(args[1], "w", encoding="utf-8") as f:
            f.write(text)
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())

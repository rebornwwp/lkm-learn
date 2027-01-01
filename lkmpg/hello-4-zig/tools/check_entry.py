#!/usr/bin/env python3
"""Verify the ELF symbol/section/.modinfo facts taught by lkmpg hello-4 in a built .ko.

hello-4 is "module documentation": MODULE_LICENSE / MODULE_AUTHOR /
MODULE_DESCRIPTION become NUL-terminated "tag=value" strings in the ELF
.modinfo section, which modinfo(8) and the kernel module loader read back.

Checks (via `readelf -sW`, `readelf -SW` and the raw bytes of `.modinfo`):
  1. `module_init(init_hello_4)` makes global `init_module` an alias of
     `init_hello_4`: same Value and same section index, both in `.init.text`;
     `static` gives `init_hello_4` LOCAL binding.
  2. `module_exit(cleanup_hello_4)` makes global `cleanup_module` an alias of
     `cleanup_hello_4`: same Value and same section index, both in `.exit.text`;
     `cleanup_hello_4` is LOCAL.
  3. Zig's `hello4_start` is GLOBAL and placed in `.init.text` (init-only code
     reclaimed after insmod, the hello-3 lesson; no __initdata in this example).
  4. Zig's `hello4_stop` is GLOBAL and placed in ordinary resident `.text`.
  5. `.modinfo` contains exactly one license entry and it is `license=GPL`,
     plus `author=LKMPG` and `description=A sample driver` (upstream's exact
     MODULE_AUTHOR / MODULE_DESCRIPTION strings).
  6. There is NO `.init.data` section: hello-4 has no __initdata variable.

Usage:
  check_entry.py --self-test
  check_entry.py MODULE.ko [REPORT_FILE]
"""

from __future__ import annotations

import re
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


def modinfo_entries(blob: bytes) -> list[str]:
    # .modinfo is a sequence of NUL-terminated "tag=value" strings.
    return [p.decode("utf-8", "replace") for p in blob.split(b"\0") if p]


def verify(syms: dict[str, Sym], sections: dict[str, Sec], modinfo_blob: bytes) -> list[str]:
    errors: list[str] = []

    def need(name: str) -> Sym | None:
        if name not in syms:
            errors.append(f"missing symbol {name!r} in symbol table")
            return None
        return syms[name]

    for sec in (".init.text", ".exit.text", ".text", ".modinfo"):
        if sec not in sections:
            errors.append(f"missing ELF section {sec}")
        elif sections[sec].size == 0:
            errors.append(f"ELF section {sec} is empty (size 0)")

    # hello-4 has no __initdata variable; an .init.data section would mean the
    # example drifted from upstream hello-4.c.
    if ".init.data" in sections:
        errors.append("unexpected ELF section .init.data (hello-4 has no __initdata variable)")

    # 1 & 2: module_init / module_exit alias + static binding + section placement
    im = need("init_module")
    hi = need("init_hello_4")
    cm = need("cleanup_module")
    he = need("cleanup_hello_4")
    zs = need("hello4_start")
    ze = need("hello4_stop")

    if im and hi:
        if im.bind != "GLOBAL" or im.ndx == "UND":
            errors.append(f"init_module must be GLOBAL and defined, got bind={im.bind} ndx={im.ndx}")
        if hi.bind != "LOCAL":
            errors.append(f"init_hello_4 is declared static, expected bind=LOCAL, got {hi.bind}")
        if (im.value, im.ndx) != (hi.value, hi.ndx):
            errors.append(
                f"init_module ({im.value:#x}, ndx {im.ndx}) is not an alias of init_hello_4 ({hi.value:#x}, ndx {hi.ndx})"
            )
        if ".init.text" in sections:
            want = str(sections[".init.text"].ndx)
            if im.ndx != want or hi.ndx != want:
                errors.append(f"__init expected both in .init.text (ndx {want}), got {im.ndx} and {hi.ndx}")

    if cm and he:
        if cm.bind != "GLOBAL" or cm.ndx == "UND":
            errors.append(f"cleanup_module must be GLOBAL and defined, got bind={cm.bind} ndx={cm.ndx}")
        if he.bind != "LOCAL":
            errors.append(f"cleanup_hello_4 is declared static, expected bind=LOCAL, got {he.bind}")
        if (cm.value, cm.ndx) != (he.value, he.ndx):
            errors.append(
                f"cleanup_module ({cm.value:#x}, ndx {cm.ndx}) is not an alias of cleanup_hello_4 ({he.value:#x}, ndx {he.ndx})"
            )
        if ".exit.text" in sections:
            want = str(sections[".exit.text"].ndx)
            if cm.ndx != want or he.ndx != want:
                errors.append(f"__exit expected both in .exit.text (ndx {want}), got {cm.ndx} and {he.ndx}")

    # 3: hello4_start is init-only code, reclaimed with .init.text
    if zs:
        if zs.bind != "GLOBAL" or zs.ndx == "UND":
            errors.append(f"Zig export hello4_start must be GLOBAL defined, got bind={zs.bind} ndx={zs.ndx}")
        if ".init.text" in sections and zs.ndx != str(sections[".init.text"].ndx):
            errors.append(
                f"hello4_start is init-only code and must be in .init.text (ndx {sections['.init.text'].ndx}), got ndx {zs.ndx}"
            )

    # 4: hello4_stop stays in resident .text (runs on rmmod, after init is gone)
    if ze:
        if ze.bind != "GLOBAL" or ze.ndx == "UND":
            errors.append(f"Zig export hello4_stop must be GLOBAL defined, got bind={ze.bind} ndx={ze.ndx}")
        if ".text" in sections and ze.ndx != str(sections[".text"].ndx):
            errors.append(f"hello4_stop expected in resident .text (ndx {sections['.text'].ndx}), got ndx {ze.ndx}")

    # 5: .modinfo metadata strings (the actual lesson of hello-4)
    entries = modinfo_entries(modinfo_blob)
    licenses = [e for e in entries if e.startswith("license=")]
    if len(licenses) != 1:
        errors.append(f".modinfo must contain exactly one license= entry, got {len(licenses)}: {licenses}")
    elif licenses[0] != "license=GPL":
        errors.append(f".modinfo license must be GPL (MODULE_LICENSE(\"GPL\")), got {licenses[0]!r}")
    for want in ("author=LKMPG", "description=A sample driver"):
        if want not in entries:
            tag = want.split("=", 1)[0]
            errors.append(f".modinfo missing {want!r} (MODULE_{tag.upper()} macro missing or wrong in c/main.c)")

    return errors


def self_test() -> None:
    s_text = """\
   Num:    Value          Size Type    Bind   Vis      Ndx Name
    48: 0000000000000000    15 FUNC    GLOBAL DEFAULT    7 cleanup_module
    49: 0000000000000000    15 FUNC    LOCAL  DEFAULT    7 cleanup_hello_4
    50: 0000000000000000    20 FUNC    GLOBAL DEFAULT    5 init_module
    51: 0000000000000000    20 FUNC    LOCAL  DEFAULT    5 init_hello_4
    52: 0000000000000020    27 FUNC    GLOBAL DEFAULT    5 hello4_start
    53: 0000000000000000    27 FUNC    GLOBAL DEFAULT    3 hello4_stop
"""
    sec_text = """\
  [Nr] Name              Type            Address          Off    Size   ES Flg Lk Inf Al
  [ 3] .text             PROGBITS        0000000000000000 0000a0 000020 00  AX  0   0 16
  [ 5] .init.text        PROGBITS        0000000000000000 0000c0 000040 00  AX  0   0 16
  [ 6] .rela.init.text   RELA            0000000000000000 019e18 0001b0 18   I 45   5  8
  [ 7] .exit.text        PROGBITS        0000000000000000 000100 00000f 00  AX  0   0  1
  [ 9] .modinfo          PROGBITS        0000000000000000 000110 0000d0 00   A  0   0  1
"""
    syms = parse_symbols(s_text)
    secs = parse_sections(sec_text)
    good_blob = b"\0".join(
        [
            b"license=GPL",
            b"author=LKMPG",
            b"description=A sample driver",
            b"vermagic=5.15.0-217-generic SMP mod_unload modversions",
            b"name=hello_4",
        ]
    ) + b"\0"
    assert verify(syms, secs, good_blob) == []

    # Case 1: MODULE_LICENSE removed entirely -> no license= entry
    no_lic = b"\0".join([b"author=LKMPG", b"description=A sample driver"]) + b"\0"
    errs = verify(syms, secs, no_lic)
    assert any("exactly one license=" in e for e in errs), errs

    # Case 2: MODULE_LICENSE("Proprietary") -> wrong license string
    prop = good_blob.replace(b"license=GPL", b"license=Proprietary")
    errs2 = verify(syms, secs, prop)
    assert any("must be GPL" in e for e in errs2), errs2

    # Case 3: two MODULE_LICENSE macros -> duplicate license entries
    dup = good_blob + b"license=GPL v2\0"
    errs3 = verify(syms, secs, dup)
    assert any("exactly one license=" in e for e in errs3), errs3

    # Case 4: MODULE_AUTHOR missing
    no_author = good_blob.replace(b"author=LKMPG\0", b"")
    errs4 = verify(syms, secs, no_author)
    assert any("author=LKMPG" in e for e in errs4), errs4

    # Case 5: hello4_start lost linksection(".init.text") -> resident init code
    bad5 = dict(syms)
    bad5["hello4_start"] = Sym("hello4_start", 0x20, 27, "FUNC", "GLOBAL", "3")
    errs5 = verify(bad5, secs, good_blob)
    assert any("must be in .init.text" in e for e in errs5), errs5

    # Case 6: hello4_stop put in .exit.text instead of resident .text
    bad6 = dict(syms)
    bad6["hello4_stop"] = Sym("hello4_stop", 0, 27, "FUNC", "GLOBAL", "7")
    errs6 = verify(bad6, secs, good_blob)
    assert any("hello4_stop expected in resident .text" in e for e in errs6), errs6

    # Case 7: unexpected .init.data (hello-4 has no __initdata variable)
    bad_secs = dict(secs)
    bad_secs[".init.data"] = Sec(24, ".init.data", 0x200, 4)
    errs7 = verify(syms, bad_secs, good_blob)
    assert any("unexpected ELF section .init.data" in e for e in errs7), errs7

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
    modinfo_blob = b""
    if ".modinfo" in secs:
        sec = secs[".modinfo"]
        modinfo_blob = Path(ko).read_bytes()[sec.off : sec.off + sec.size]

    errs = verify(syms, secs, modinfo_blob)
    if errs:
        print(f"{ko}: entry/section/modinfo check FAILED:", file=sys.stderr)
        for e in errs:
            print(f"  - {e}", file=sys.stderr)
        return 1

    im, hi = syms["init_module"], syms["init_hello_4"]
    cm, he = syms["cleanup_module"], syms["cleanup_hello_4"]
    zs, ze = syms["hello4_start"], syms["hello4_stop"]
    entries = modinfo_entries(modinfo_blob)
    meta = [e for e in entries if e.split("=", 1)[0] in ("license", "author", "description")]
    lines = [
        f"init_module == init_hello_4 at value 0x{im.value:x} in .init.text (ndx {im.ndx}), init_hello_4 bind={hi.bind}",
        f"cleanup_module == cleanup_hello_4 at value 0x{cm.value:x} in .exit.text (ndx {cm.ndx}), cleanup_hello_4 bind={he.bind}",
        f"hello4_start in .init.text (ndx {zs.ndx}), hello4_stop in .text (ndx {ze.ndx})",
        f".modinfo ({len(modinfo_blob)} bytes, {len(entries)} entries): " + "; ".join(meta),
        "entry/section/modinfo check: PASS",
    ]
    text = "\n".join(lines) + "\n"
    if len(args) == 2:
        with open(args[1], "w", encoding="utf-8") as f:
            f.write(text)
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())

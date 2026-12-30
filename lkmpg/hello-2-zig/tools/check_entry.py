#!/usr/bin/env python3
"""Verify the ELF symbol/section facts taught by lkmpg hello-2 in a built .ko.

Checks (via `readelf -sW` and `readelf -SW`):
  1. `module_init(hello_2_init)` makes global `init_module` an alias of
     `hello_2_init`: same Value and same section index, in `.init.text`.
  2. `module_exit(hello_2_exit)` makes global `cleanup_module` an alias of
     `hello_2_exit`: same Value and same section index, in `.exit.text`.
  3. `static` gives `hello_2_init`/`hello_2_exit` LOCAL binding (internal
     linkage), while `init_module`/`cleanup_module` remain GLOBAL.
  4. __copy(initfn) / __copy(exitfn) propagate __init/__exit section attributes:
     both the custom name and init_module/cleanup_module land in .init.text /
     .exit.text (non-empty sections).
  5. The Zig bodies (hello2_start / hello2_stop) are GLOBAL and live in `.text`,
     separate from the section-marked C entry glue.

Usage:
  check_entry.py --self-test
  check_entry.py MODULE.ko [REPORT_FILE]
"""

from __future__ import annotations

import re
import subprocess
import sys
from dataclasses import dataclass


@dataclass
class Sym:
    name: str
    value: int
    size: int
    stype: str
    bind: str
    ndx: str


def parse_symbols(readelf_s: str) -> dict[str, Sym]:
    syms: dict[str, Sym] = {}
    # Example line:
    #  50: 0000000000000000    20 FUNC    GLOBAL DEFAULT    5 init_module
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


def parse_sections(readelf_S: str) -> dict[str, int]:
    """Map section name -> section number, ignoring .rela.* relocation sections."""
    sections: dict[str, int] = {}
    # [ 5] .init.text        PROGBITS ...   (or `[Nr]` header line which won't match)
    pat = re.compile(r"^\s*\[\s*(\d+)\]\s+(\S+)\s+(\S+)\s+")
    for line in readelf_S.splitlines():
        m = pat.match(line)
        if not m:
            continue
        num, name, stype = int(m.group(1)), m.group(2), m.group(3)
        if stype == "NULL":
            continue
        if name.startswith(".rela"):
            continue
        sections[name] = num
    return sections


def verify(syms: dict[str, Sym], sections: dict[str, int]) -> list[str]:
    errors: list[str] = []

    def need(name: str) -> Sym | None:
        if name not in syms:
            errors.append(f"missing symbol {name!r} in symbol table")
            return None
        return syms[name]

    for sec in (".init.text", ".exit.text"):
        if sec not in sections:
            errors.append(f"missing ELF section {sec}")

    im = need("init_module")
    hi = need("hello_2_init")
    cm = need("cleanup_module")
    he = need("hello_2_exit")
    zs = need("hello2_start")
    ze = need("hello2_stop")

    if im and hi:
        if im.bind != "GLOBAL" or im.ndx == "UND":
            errors.append(f"init_module must be GLOBAL and defined, got bind={im.bind} ndx={im.ndx}")
        if hi.bind != "LOCAL":
            errors.append(f"hello_2_init is declared static, expected bind=LOCAL, got {hi.bind}")
        if (im.value, im.ndx) != (hi.value, hi.ndx):
            errors.append(
                f"init_module ({im.value:#x}, ndx {im.ndx}) is not an alias of hello_2_init ({hi.value:#x}, ndx {hi.ndx})"
            )
        if ".init.text" in sections:
            want = str(sections[".init.text"])
            if im.ndx != want or hi.ndx != want:
                errors.append(f"__init expected both in .init.text (ndx {want}), got {im.ndx} and {hi.ndx}")

    if cm and he:
        if cm.bind != "GLOBAL" or cm.ndx == "UND":
            errors.append(f"cleanup_module must be GLOBAL and defined, got bind={cm.bind} ndx={cm.ndx}")
        if he.bind != "LOCAL":
            errors.append(f"hello_2_exit is declared static, expected bind=LOCAL, got {he.bind}")
        if (cm.value, cm.ndx) != (he.value, he.ndx):
            errors.append(
                f"cleanup_module ({cm.value:#x}, ndx {cm.ndx}) is not an alias of hello_2_exit ({he.value:#x}, ndx {he.ndx})"
            )
        if ".exit.text" in sections:
            want = str(sections[".exit.text"])
            if cm.ndx != want or he.ndx != want:
                errors.append(f"__exit expected both in .exit.text (ndx {want}), got {cm.ndx} and {he.ndx}")

    for zsym in (zs, ze):
        if zsym:
            if zsym.bind != "GLOBAL" or zsym.ndx == "UND":
                errors.append(f"Zig export {zsym.name} must be GLOBAL defined, got bind={zsym.bind} ndx={zsym.ndx}")
            if zsym.ndx in (str(sections.get(".init.text")), str(sections.get(".exit.text"))):
                errors.append(f"Zig export {zsym.name} unexpectedly placed in init/exit section ndx={zsym.ndx}")
            if ".text" in sections and zsym.ndx != str(sections[".text"]):
                errors.append(f"Zig export {zsym.name} expected in .text (ndx {sections['.text']}), got {zsym.ndx}")

    return errors


def self_test() -> None:
    s_text = """\
   Num:    Value          Size Type    Bind   Vis      Ndx Name
    48: 0000000000000000    15 FUNC    GLOBAL DEFAULT    7 cleanup_module
    49: 0000000000000000    15 FUNC    LOCAL  DEFAULT    7 hello_2_exit
    50: 0000000000000000    20 FUNC    GLOBAL DEFAULT    5 init_module
    51: 0000000000000000    20 FUNC    LOCAL  DEFAULT    5 hello_2_init
    52: 0000000000000020    29 FUNC    GLOBAL DEFAULT    3 hello2_start
    53: 0000000000000040    25 FUNC    GLOBAL DEFAULT    3 hello2_stop
"""
    sec_text = """\
  [Nr] Name              Type            Address          Off    Size   ES Flg Lk Inf Al
  [ 3] .text             PROGBITS        0000000000000000 0000a0 00003d 00  AX  0   0 16
  [ 5] .init.text        PROGBITS        0000000000000000 0000dd 000014 00  AX  0   0  1
  [ 6] .rela.init.text   RELA            0000000000000000 010c78 0000c0 18   I 40   5  8
  [ 7] .exit.text        PROGBITS        0000000000000000 0000f1 00000f 00  AX  0   0  1
"""
    syms = parse_symbols(s_text)
    secs = parse_sections(sec_text)
    assert verify(syms, secs) == []

    # Case 1: non-static hello_2_init -> must fail LOCAL check
    bad = dict(syms)
    bad["hello_2_init"] = Sym("hello_2_init", 0, 20, "FUNC", "GLOBAL", "5")
    errs = verify(bad, secs)
    assert any("LOCAL" in e for e in errs), errs

    # Case 2: init_module not aliasing hello_2_init -> must fail alias check
    bad2 = dict(syms)
    bad2["init_module"] = Sym("init_module", 0x100, 20, "FUNC", "GLOBAL", "3")
    errs2 = verify(bad2, secs)
    assert any("not an alias" in e for e in errs2), errs2

    # Case 3: missing __init section placement -> must fail section check
    bad3 = dict(syms)
    bad3["hello_2_init"] = Sym("hello_2_init", 0, 20, "FUNC", "LOCAL", "3")
    bad3["init_module"] = Sym("init_module", 0, 20, "FUNC", "GLOBAL", "3")
    errs3 = verify(bad3, secs)
    assert any("__init expected" in e for e in errs3), errs3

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
    errs = verify(syms, secs)
    if errs:
        print(f"{ko}: entry/section check FAILED:", file=sys.stderr)
        for e in errs:
            print(f"  - {e}", file=sys.stderr)
        return 1

    im, hi = syms["init_module"], syms["hello_2_init"]
    cm, he = syms["cleanup_module"], syms["hello_2_exit"]
    lines = [
        f"init_module == hello_2_init at value 0x{im.value:x} in .init.text (ndx {im.ndx}), hello_2_init bind={hi.bind}",
        f"cleanup_module == hello_2_exit at value 0x{cm.value:x} in .exit.text (ndx {cm.ndx}), hello_2_exit bind={he.bind}",
        f"hello2_start in .text (ndx {syms['hello2_start'].ndx}), hello2_stop in .text (ndx {syms['hello2_stop'].ndx})",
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

#!/usr/bin/env python3
"""Python port of virtax's worker/kernel/src/externs.rs.

host.c (emitted by `zig build-obj -ofmt=c`) and the C files that include
c/hello_zig.h are compiled as separate translation units. Because zig.c does
not #include c/hello_zig.h, gcc alone cannot catch a signature mismatch
between Zig's `extern fn`/`export fn` and C's prototypes. This script compares
the argument/return widths of every cross-boundary function named with our
prefix (`hello_zig_`) on both sides and fails the build on any mismatch.
"""

from __future__ import annotations

import re
import sys
from dataclasses import dataclass

DEFAULT_PREFIX = "hello_zig_"

# Width is encoded as: "nothing" | "pointer" | ("bytes", n)
Shape = tuple[object, tuple[object, ...]]


@dataclass
class Mismatch:
    kind: str  # "missing" | "differs" | "unread"
    name_or_side: str
    detail: str

    def __str__(self) -> str:
        if self.kind == "missing":
            return f"the Zig declares {self.name_or_side}, and the header has no prototype for it"
        if self.kind == "differs":
            return f"{self.name_or_side} is {self.detail.split(' vs ')[0]} to the Zig and {self.detail.split(' vs ')[1]} in header"
        return f"cannot read a width in {self.name_or_side}: {self.detail}"


def fmt_width(w: object) -> str:
    if w == "nothing":
        return "void"
    if w == "pointer":
        return "a pointer"
    assert isinstance(w, tuple)
    return f"{w[1]} bytes"


def fmt_shape(s: Shape) -> str:
    ret, args = s
    return f"({', '.join(fmt_width(a) for a in args)}) returning {fmt_width(ret)}"


def width(text: str, named: bool):
    if "*" in text:
        return "pointer"
    words = [w for w in text.split() if w not in ("const", "volatile")]
    if named and len(words) > 1:
        words.pop()
    key = " ".join(words)
    if key == "void":
        return "nothing"
    if key in ("bool", "u8", "s8", "uint8_t", "int8_t", "char", "signed char", "unsigned char"):
        return ("bytes", 1)
    if key in ("u16", "s16", "uint16_t", "int16_t", "short", "unsigned short"):
        return ("bytes", 2)
    if key in ("u32", "s32", "uint32_t", "int32_t", "int", "signed int", "unsigned int", "unsigned", "vm_fault_t"):
        return ("bytes", 4)
    if key in (
        "u64", "s64", "uint64_t", "int64_t", "uintptr_t", "intptr_t", "size_t",
        "long", "unsigned long", "signed long", "loff_t", "pgoff_t",
    ):
        return ("bytes", 8)
    return None


def split(decl: str, prefix: str):
    at = decl.find(prefix)
    if at < 0:
        return None
    rel_open = decl[at:].find("(")
    if rel_open < 0:
        return None
    open_idx = at + rel_open
    name = decl[at:open_idx]
    if not name or not all(c.isascii() and (c.isalnum() or c == "_") for c in name):
        return None
    returns = decl[:at].strip()
    rel_close = decl[open_idx:].rfind(")")
    if rel_close < 0:
        return None
    close_idx = open_idx + rel_close
    inside = decl[open_idx + 1 : close_idx].strip()
    if inside == "void":
        return name, returns, []
    args: list[str] = []
    depth = 0
    start = 0
    for i, ch in enumerate(inside):
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth = max(0, depth - 1)
        elif ch == "," and depth == 0:
            args.append(inside[start:i].strip())
            start = i + 1
    args.append(inside[start:].strip())
    return name, returns, args


def declared(declarations, side: str, prefix: str, mismatches: list[Mismatch]) -> dict[str, Shape]:
    found: dict[str, Shape] = {}
    for raw in declarations:
        decl = raw.strip()
        if decl.endswith(";"):
            decl = decl[:-1]
        parts = split(decl, prefix)
        if parts is None:
            continue
        name, returns, args = parts
        ret_w = width(returns, False)
        arg_ws = [width(a, True) for a in args]
        if ret_w is None or any(w is None for w in arg_ws):
            mismatches.append(Mismatch("unread", side, raw))
        else:
            found[name] = (ret_w, tuple(arg_ws))  # type: ignore[arg-type]
    return found


def compare(host_c: str, header: str, prefix: str = DEFAULT_PREFIX) -> int | list[Mismatch]:
    mismatches: list[Mismatch] = []
    zig = declared(
        (line[len("zig_extern ") :] for line in host_c.splitlines() if line.startswith("zig_extern ")),
        "host.c",
        prefix,
        mismatches,
    )
    no_block_comments = re.sub(r"/\*.*?\*/", " ", header, flags=re.S)
    no_line_comments = re.sub(r"//[^\n]*", " ", no_block_comments)
    without_preprocessor = " ".join(
        line for line in no_line_comments.splitlines() if not line.lstrip().startswith("#")
    )
    prototypes = declared(
        (part.strip() for part in without_preprocessor.split(";")),
        "header",
        prefix,
        mismatches,
    )
    for name, shape in zig.items():
        if name not in prototypes:
            mismatches.append(Mismatch("missing", name, ""))
        elif prototypes[name] != shape:
            mismatches.append(Mismatch("differs", name, f"{fmt_shape(shape)} vs {fmt_shape(prototypes[name])}"))
    return len(zig) if not mismatches else mismatches


def self_test() -> None:
    # Exact test strings from virtax's src/externs.rs, using its original "virtax_" prefix.
    host_c = (
        "zig_extern signed int virtax_copy_to_user(uint64_t a0, void const *a1, uintptr_t a2);\n"
        "zig_extern void virtax_parallel(void (*a0)(void *, uint32_t, uint32_t), void *a1, uint32_t a2);\n"
        "zig_extern uint32_t virtax_insert(void *a0, void *a1, bool a2);\n"
        "zig_extern void virtax_lock(void);\n"
    )
    header = (
        "#ifndef X\nint virtax_copy_to_user(u64 to, const void *from, size_t size);\n"
        "void virtax_parallel(void (*run)(void *context, u32 part, u32 parts), void *context, u32 parts);\n"
        "vm_fault_t virtax_insert(struct vm_fault *vmf, struct page *page,\n\t\tbool write);\n"
        "void virtax_lock(void);\n#endif\n"
    )
    assert compare(host_c, header, "virtax_") == 4

    host_c2 = (
        "zig_extern void virtax_free(void *a0);\n"
        "zig_extern uint32_t virtax_fault_retry(void);\n"
        "zig_extern void virtax_zap(void *a0, uint64_t a1, uint64_t a2);\n"
    )
    header2 = "u64 virtax_fault_retry(void);\nvoid virtax_zap(struct inode *inode, u64 first);\n"
    m = compare(host_c2, header2, "virtax_")
    assert isinstance(m, list) and len(m) == 3
    assert Mismatch("missing", "virtax_free", "") in m

    # Our module's prefix smoke test
    good_zig = (
        "zig_extern signed int hello_zig_start(uint32_t a0, uint8_t const *a1);\n"
        "zig_extern void hello_zig_stop(void);\n"
        "zig_extern uint32_t const hello_zig_abi_version;\n"
        "zig_extern void *hello_zig_kmalloc(uintptr_t a0);\n"
    )
    good_h = "int hello_zig_start(u32 abi, const char *who);\nvoid hello_zig_stop(void);\nvoid *hello_zig_kmalloc(u64 size);\n"
    assert compare(good_zig, good_h) == 3

    # Comments containing '(', ';' or our prefix must never pollute adjacent prototypes.
    tricky_h = (
        "/* Implemented in C (c/kernel_ops.c): hello_zig_fake(1); */\n"
        "void hello_zig_log_info(const char *msg); // trailing (comment; hello_zig_x)\n"
    )
    tricky_zig = "zig_extern void hello_zig_log_info(uint8_t const *a0);\n"
    assert compare(tricky_zig, tricky_h) == 1
    print("check_externs.py self-test: PASS")


def main() -> int:
    args = sys.argv[1:]
    if args and args[0] == "--self-test":
        self_test()
        return 0
    if len(args) < 2 or len(args) > 4:
        print(f"usage: {sys.argv[0]} [--self-test] | HOST_C HEADER [OUT_FILE] [PREFIX]", file=sys.stderr)
        return 2
    host_c_path, header_path = args[0], args[1]
    out_path = args[2] if len(args) >= 3 else None
    prefix = args[3] if len(args) >= 4 else DEFAULT_PREFIX

    with open(host_c_path, encoding="utf-8") as f:
        host_c = f.read()
    with open(header_path, encoding="utf-8") as f:
        header = f.read()

    result = compare(host_c, header, prefix)
    if isinstance(result, list):
        print(f"{host_c_path}: {len(result)} function signature mismatch(es) against {header_path}:", file=sys.stderr)
        for m in result:
            print(f"  - {m}", file=sys.stderr)
        return 1

    line = f"{result} functions between the module's Zig and its C, each as {header_path} has it\n"
    if out_path:
        with open(out_path, "w", encoding="utf-8") as f:
            f.write(line)
    sys.stdout.write(line)
    return 0


if __name__ == "__main__":
    sys.exit(main())

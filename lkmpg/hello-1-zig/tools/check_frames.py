#!/usr/bin/env python3
"""Python port of the x86-64 stack-frame reader in virtax's worker/kernel/src/frames.rs.

Reads `objdump -d --no-show-raw-insn module.ko` (AT&T syntax) and sums, per
function (folding `NAME.cold` / `NAME.cold.N` into `NAME`), every downward
movement of %rsp plus 8 bytes per push, with gcc's kept realignment register
handling. Fails on frames larger than MOST_FRAME (1024 = CONFIG_FRAME_WARN)
or on functions whose stack movement cannot be determined statically.

Why this matters: zig.c is compiled by Kbuild outside the kernel's own
-Wframe-larger-than reach on some versions, and kernel stacks are small
(16 KiB on x86-64) and shared with deep syscall/fault stacks.
"""

from __future__ import annotations

import sys

MOST_FRAME = 1024
PROBES = ("__chkstk", "___chkstk_ms", "__probestack", "__rust_probestack")

UnpushSentinel = object()  # not used; see Reading class


class Unreadable(Exception):
    pass


def whole_name(name: str) -> str:
    if name.endswith(".cold"):
        return name[: -len(".cold")]
    if ".cold." in name:
        base, num = name.rsplit(".cold.", 1)
        if num and num.isdigit():
            return base
    return name


def displacement(text: str):
    negative = False
    hex_part = text
    if hex_part.startswith("-"):
        negative = True
        hex_part = hex_part[1:]
    if not hex_part.startswith("0x"):
        return None
    try:
        value = int(hex_part[2:], 16)
    except ValueError:
        return None
    if value < 0 or value >= (1 << 64):
        return None
    signed = value - (1 << 64) if value >= (1 << 63) else value
    return -signed if negative else signed


def immediate(source: str):
    if not source.startswith("$"):
        return None
    return displacement(source[1:])


def kept_in(instruction: str):
    operands = None
    if instruction.startswith("leaq"):
        operands = instruction[4:]
    elif instruction.startswith("lea"):
        operands = instruction[3:]
    if operands is None or ",%" not in operands:
        return None
    source, register = operands.split(",%", 1)
    if not source.endswith("(%rsp)"):
        return None
    above = displacement(source[: -len("(%rsp)")])
    if register not in ("r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"):
        return None
    if above is None:
        return None
    return register, above


class Kept:
    def __init__(self, register: str, above: int):
        self.register = register
        self.above = above
        self.pushed = False

    def touch(self, instruction: str) -> str:
        reg = "%" + self.register
        operands = None
        if instruction.startswith("leaq"):
            operands = instruction[4:]
        elif instruction.startswith("lea"):
            operands = instruction[3:]
        if operands is not None and operands.endswith(",%rsp"):
            source = operands[: -len(",%rsp")]
            suffix = f"({reg})"
            if source.endswith(suffix):
                lands = displacement(source[: -len(suffix)])
                if lands is not None:
                    return ("restores", lands)

        idx = 0
        while idx < len(instruction) and instruction[idx].isascii() and instruction[idx].isalnum():
            idx += 1
        mnemonic = instruction[:idx]
        operands = instruction[idx:]
        last = operands.rsplit(",", 1)[-1]
        written = last == reg or any(last == reg + part for part in ("d", "w", "b"))
        base = mnemonic[:-1] if mnemonic.endswith("q") else mnemonic
        if base == "push" and last == reg:
            return ("pushes",)
        if base == "pop" and last == reg:
            return ("pops",)
        if base in ("push", "cmp", "test", "bt"):
            return ("leaves",)
        if written:
            return ("writes",)
        return ("leaves",)


def stack_move(instruction: str) -> tuple[str, int]:
    idx = 0
    while idx < len(instruction) and instruction[idx].isascii() and instruction[idx].isalnum():
        idx += 1
    mnemonic = instruction[:idx]
    operands = instruction[idx:]
    if mnemonic in ("enter", "enterq"):
        return ("unknown", 0)
    if mnemonic.startswith("push"):
        # AT&T push operands carry %reg, $imm or a (memory) operand; an
        # Intel-syntax `push rbp` has none of these and must not be counted.
        if any(c in operands for c in "%$("):
            return ("push", 0)
        return ("none", 0)
    if mnemonic.startswith("call") and any(f"<{p}" in operands for p in PROBES):
        return ("unknown", 0)
    if not operands.endswith(",%rsp"):
        return ("none", 0)
    source = operands[: -len(",%rsp")]
    if mnemonic.startswith(("cmp", "test")):
        return ("none", 0)
    base = mnemonic[:-1] if mnemonic.endswith("q") else mnemonic
    if base == "sub":
        v = immediate(source)
        if v is None:
            return ("unknown", 0)
        return ("down", abs(v)) if v >= 0 else ("none", 0)
    if base == "add":
        v = immediate(source)
        if v is None:
            return ("unknown", 0)
        return ("down", abs(v)) if v < 0 else ("none", 0)
    if base == "and":
        v = immediate(source)
        if v is not None and v < 0:
            return ("down", abs(v))
        return ("unknown", 0)
    if base == "lea":
        if source.endswith("(%rsp)"):
            v = displacement(source[: -len("(%rsp)")])
            if v is None:
                return ("unknown", 0)
            return ("down", abs(v)) if v < 0 else ("none", 0)
        if source.endswith("(%rbp)"):
            return ("none", 0)
        return ("unknown", 0)
    if base == "mov" and source == "%rbp":
        return ("none", 0)
    return ("unknown", 0)


class Reading:
    def __init__(self, name: str):
        self.name = name
        self.moved = 0
        self.pushes = 0
        self.pending = False
        self.kept: Kept | None = None


def read(disassembly: str, most_frame: int = MOST_FRAME):
    functions = 0
    holding: dict[str, list[int]] = {}
    current: Reading | None = None

    def keep(done: Reading):
        pushes = done.pushes + (1 if done.pending else 0)
        slot = holding.setdefault(whole_name(done.name), [0, 0])
        slot[0] += done.moved
        slot[1] += pushes

    for line in disassembly.splitlines():
        if line.endswith(">:") and " <" in line:
            name = line[:-2].split(" <", 1)[1]
            if current is not None:
                keep(current)
            functions += 1
            current = Reading(name)
            continue
        if current is None or ":" not in line:
            continue
        address, rest = line.split(":", 1)
        address = address.strip()
        if not address or not all(c in "0123456789abcdefABCDEF" for c in address):
            continue
        instruction = "".join(rest.split("#", 1)[0].split())
        if current.pending:
            current.pending = False
            if instruction.startswith("pop"):
                continue
            current.pushes += 1
        kin = kept_in(instruction)
        if kin is not None:
            current.kept = Kept(kin[0], kin[1])
            continue
        if current.kept is not None:
            ev = current.kept.touch(instruction)
            kind = ev[0]
            if kind == "restores" and (not current.kept.pushed) and ev[1] >= -current.kept.above:
                continue
            elif kind == "pushes":
                current.kept.pushed = True
            elif kind == "pops":
                current.kept.pushed = False
            elif kind == "writes":
                if not current.kept.pushed:
                    current.kept = None
            # "leaves" and disallowed "restores": fall through to stack_move

        kind, val = stack_move(instruction)
        if kind == "down":
            current.moved += val
        elif kind == "push":
            current.pending = True
        elif kind == "unknown":
            raise Unreadable(f"{current.name} moves the stack pointer by an amount that cannot be read: {rest.strip()}")

    if current is not None:
        keep(current)
    if functions == 0:
        raise Unreadable("no function was read: the disassembly is not in a form this build knows")

    # A function "moves the stack" if it subtracts from %rsp OR pushes (a
    # push-only frame pointer, e.g. `push %rbp`, is a real 8-byte frame). This
    # keeps trivial modules (lkmpg hello-1) readable while still rejecting
    # Intel-syntax input, whose `push rbp`/`sub rsp,N` are not counted above.
    moving = sum(1 for m, p in holding.values() if m > 0 or p > 0)
    if moving == 0:
        raise Unreadable(
            f"{functions} functions were read and none moves the stack pointer: "
            "the disassembly is not in the form this build reads (AT&T syntax)"
        )
    taken = [(name, m + 8 * p) for name, (m, p) in sorted(holding.items()) if (m + 8 * p) > 0]
    larger = sorted([(n, b) for n, b in taken if b > most_frame], key=lambda x: -x[1])
    return {
        "functions": functions,
        "taken": taken,
        "moving": moving,
        "largest": max(taken, key=lambda x: x[1]) if taken else None,
        "larger": larger,
    }


def self_test() -> None:
    # Verbatim test inputs/expectations from virtax's src/frames.rs.
    f1 = read("0000000000000010 <late>:\n  10:\tcall   15 <late+0x5>\n  15:\ttest   %rdi,%rdi\n  18:\tje     40 <late+0x30>\n  1a:\tpush   %rbp\n  1b:\tsub    $0x1008,%rsp\n  22:\tadd    $0x1008,%rsp\n  29:\tpop    %rbp\n  2a:\tret\n")
    assert f1["taken"] == [("late", 0x1008 + 8)]
    assert f1["larger"] == [("late", 4112)]

    f2 = read(
        "0000000000000010 <a>:\n      10:      \tpushq\t%rbp\n      11:      \tsubq\t$0x20, %rsp           # imm = 0x20\n"
        "0000000000000040 <b>:\n      40:      \taddq\t$-0x500, %rsp\n"
        "0000000000000060 <c>:\n      60:      \tleaq\t-0x600(%rsp), %rsp\n      68:      \tleaq\t-0x10(%rbp), %rsp\n"
        "0000000000000080 <d>:\n      80:      \tadd    $0xfffffffffffffb00,%rsp\n"
    )
    assert f2["functions"] == 4
    assert f2["taken"] == [("a", 0x28), ("b", 0x500), ("c", 0x600), ("d", 0x500)]

    txt3 = (
        "000000000000d0f0 <virtax_control_ioctl>:\n    d0f5:\tlea    0x8(%rsp),%r10\n    d0fa:\tand    $0xfffffffffffffff0,%rsp\n"
        "    d0fe:\tpush   -0x8(%r10)\n    d102:\tpush   %rbp\n    d114:\tsub    $0x100,%rsp\n    d2e5:\tpop    %r10\n"
        "    d2f0:\tlea    -0x8(%r10),%rsp\n    d2f4:\tret\n"
    )
    try:
        read(txt3 + "0000000000000040 <other>:\n      40:\tlea    -0x8(%r10),%rsp\n")
        raise AssertionError("expected Unreadable for other")
    except Unreadable as e:
        assert "other moves the stack pointer" in str(e)
    f3 = read(txt3)
    assert f3["taken"] == [("virtax_control_ioctl", 0x10 + 0x100 + 16)]

    try:
        read("0000000000000010 <a>:\n      10:\tlea    0x8(%rsp),%r10\n      14:\tand    $0xfffffffffffffff0,%rsp\n      18:\tlea    -0x2008(%r10),%rsp\n")
        raise AssertionError("expected Unreadable")
    except Unreadable as e:
        assert "a moves the stack pointer" in str(e)

    base4 = "0000000000000010 <a>:\n      10:\tlea    0x8(%rsp),%r10\n      14:\tand    $0xfffffffffffffff0,%rsp\n      18:\tmov    %rax,%r10\n      1b:\tlea    -0x8(%r10),%rsp\n"
    try:
        read(base4)
        raise AssertionError("expected Unreadable")
    except Unreadable:
        pass
    pushed = "0000000000000010 <a>:\n      10:\tlea    0x8(%rsp),%r10\n      14:\tand    $0xfffffffffffffff0,%rsp\n      18:\tpush   %r10\n      1a:\tsub    $0x20,%rsp\n      1e:\tmov    $0x1000,%r10d\n      24:\txor    %r10d,%r10d\n      27:\tpop    %r10\n      29:\tlea    -0x8(%r10),%rsp\n"
    assert read(pushed)["taken"] == [("a", 0x10 + 0x20 + 8)]

    assert read("0000000000000010 <at>:\n  10:\tsub    $0x400,%rsp\n")["larger"] == []
    assert read("0000000000000010 <over>:\n  10:\tpush   %rbx\n  11:\tsub    $0x3f9,%rsp\n")["larger"] == [("over", 1025)]

    for body in ["  10:\tsub    %rax,%rsp\n", "  10:\tenter  $0x10,$0x0\n", "  10:\tcall   20 <__chkstk>\n", "  10:\tmov    %rax,%rsp\n"]:
        try:
            read(f"0000000000000010 <f>:\n{body}")
            raise AssertionError(f"expected Unreadable for {body!r}")
        except Unreadable:
            pass

    assert read("0000000000000010 <f>:\n  10:\tpush   %rbx\n  11:\tsub    $0x10,%rsp\n  15:\tpush   $0x40\n  17:\tpop    %rax\n  18:\tpush   $0x2\n  1a:\tpop    %rcx\n  1b:\tpush   %r12\n  1d:\tcall   30 <g>\n")["taken"] == [("f", 0x10 + 16)]
    assert read("0000000000000010 <f>:\n  10:\tsub    $0x10,%rsp\n  14:\tcmp    %rcx,%rsp\n  17:\ttest   %rax,%rsp\n      1a:      \tcmpq\t%rcx, %rsp\n")["taken"] == [("f", 0x10)]
    assert read("0000000000000010 <twice>:\n  10:\tsub    $0x400,%rsp\n  17:\tsub    $0x400,%rsp\n")["larger"] == [("twice", 2048)]
    assert read("0000000000000010 <three>:\n  10:\tsub    $0x3e8,%rsp\n  17:\tlea    -0x3e8(%rsp),%rsp\n  1f:\tadd    $0xfffffffffffffc18,%rsp\n")["larger"] == [("three", 3000)]

    assert read("0000000000000010 <f>:\n  10:\tsub    $0x3f0,%rsp\n0000000000000100 <f.cold>:\n 100:\tsub    $0x3f0,%rsp\n")["larger"] == [("f", 2016)]
    assert read("0000000000000010 <Away.coldest>:\n  10:\tsub    $0x300,%rsp\n0000000000000100 <Away.colder>:\n 100:\tsub    $0x300,%rsp\n0000000000000200 <f.cold.12>:\n 200:\tsub    $0x10,%rsp\n0000000000000300 <f>:\n 300:\tsub    $0x10,%rsp\n")["taken"] == [("Away.colder", 0x300), ("Away.coldest", 0x300), ("f", 0x20)]

    try:
        read("0000000000000010 <f>:\n  10:\tpush   rbp\n  11:\tsub    rsp,0x1008\n")
        raise AssertionError("expected Unreadable for intel syntax")
    except Unreadable as e:
        assert "none moves the stack pointer" in str(e)
    try:
        read("not a disassembly\n")
        raise AssertionError("expected Unreadable for empty")
    except Unreadable:
        pass

    # Trivial push-only frame-pointer module (lkmpg hello-1 style): functions
    # use `push %rbp` / `pop %rbp` with no `sub %rsp`. Must read as valid AT&T
    # with 8-byte frames rather than being rejected as "none moves the stack".
    fp = read(
        "0000000000000000 <hello1_start>:\n"
        "  0:\tcall   5 <hello1_start+0x5>\n"
        "  5:\tpush   %rbp\n"
        "  6:\tmov    $0x0,%rdi\n"
        "  d:\tmov    %rsp,%rbp\n"
        "  10:\tcall   15 <hello1_start+0x15>\n"
        "  15:\txor    %eax,%eax\n"
        "  17:\tpop    %rbp\n"
        "  18:\tret\n"
    )
    assert fp["taken"] == [("hello1_start", 8)]
    assert fp["larger"] == []

    print("check_frames.py self-test: PASS")


def main() -> int:
    args = sys.argv[1:]
    if args and args[0] == "--self-test":
        self_test()
        return 0
    if len(args) < 1 or len(args) > 3:
        print(f"usage: {sys.argv[0]} [--self-test] | DISASSEMBLY_OR_DASH [OUT_FILE] [MOST_FRAME]", file=sys.stderr)
        return 2
    dis_path = args[0]
    out_path = args[1] if len(args) >= 2 else None
    most_frame = int(args[2]) if len(args) >= 3 else MOST_FRAME
    if dis_path == "-":
        disassembly = sys.stdin.read()
    else:
        with open(dis_path, encoding="utf-8") as f:
            disassembly = f.read()

    try:
        res = read(disassembly, most_frame)
    except Unreadable as e:
        print(f"stack-frame check failed: {e}", file=sys.stderr)
        return 1

    largest = f"{res['largest'][0]} {res['largest'][1]}" if res["largest"] else "none"
    summary = (
        f"module.ko: {res['functions']} functions read, {len(res['taken'])} with a frame, "
        f"{res['moving']} of them moving the stack pointer, largest {largest}\n"
    )
    listing = "".join(f"{b} {n}\n" for n, b in sorted(res["taken"], key=lambda x: (-x[1], x[0])))
    if out_path:
        with open(out_path, "w", encoding="utf-8") as f:
            f.write(summary + listing)
    sys.stdout.write(summary)
    if res["larger"]:
        names = ", ".join(f"{n} {b}" for n, b in res["larger"])
        print(f"ERROR: module has functions whose stack frame is larger than {most_frame} bytes: {names}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

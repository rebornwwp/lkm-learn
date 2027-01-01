#!/usr/bin/env bash
# Zig -> C -> Kbuild pipeline for the hello-5 example, mirroring hello-3/4-zig:
#   1. Stage sources (Makefile, compiler, Kbuild, c, zig-kernel, zig.c) into build/module.
#   2. Refuse any Zig other than 0.17.1 (zig-kernel/zig.h must match the Zig writing host.c).
#   3. zig build-obj -ofmt=c ... zig/host.zig -> build/module/host.c
#   4. check_externs.py: host.c declarations vs c/hello5.h (prefix hello5_).
#   5. Kbuild (local, or inside the QEMU guest via SSH with --vm), logging to
#      kbuild.log. Extra gate: MODPOST "Section mismatch" is only a WARNING by
#      default (CONFIG_SECTION_MISMATCH_WARN_ONLY=y) and still emits a .ko --
#      here we treat it as a hard build failure.
#   6. check_frames.py (stack frames + zero FPU/SIMD) and check_entry.py
#      (module_init/module_exit aliases + sections, six extern parameter
#      variables in resident .data/.bss with upstream initial values,
#      __param section 5x40B descriptors with exact perm/level/ops/arg,
#      kparam_array {max=2, elemsize=4, num, ops, elem}, and .modinfo
#      license/parm/parmtype strings).
#
# Modes:
#   ./build.sh              local Kbuild against $KERNELDIR
#   ./build.sh --vm         Kbuild inside the QEMU guest (host runs zig; guest runs kernel gcc)
#
# The QEMU VM / SSH config belong to the qemu-lkm-demo project (located by
# walking up to start-vm.sh). Override with LKM_DEMO_ROOT if needed.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR"

MODULE="hello-5"                 # produces hello-5.ko (hyphen in filename)
MOD_PREFIX="hello5_"             # C identifiers cannot contain '-'
MOD_HEADER="c/hello5.h"

# The QEMU VM / SSH config belong to the qemu-lkm-demo project. Find its root by
# walking up from this example dir until start-vm.sh is found. Override with
# LKM_DEMO_ROOT if needed (e.g. when copied to /tmp for reverse experiments).
if [[ -z "${LKM_DEMO_ROOT:-}" ]]; then
    d="$DIR"
    while [[ "$d" != "/" && ! -f "$d/start-vm.sh" ]]; do d="$(dirname "$d")"; done
    LKM_DEMO_ROOT="$d"
fi
MODE="local"
if [[ "${1:-}" == "--vm" ]]; then
    MODE="vm"
elif [[ $# -gt 0 ]]; then
    echo "usage: $0 [--vm]" >&2
    exit 2
fi

ZIG_BIN="${ZIG:-zig}"
if [[ "$("$ZIG_BIN" version 2>/dev/null || echo none)" != "0.17.1" && -x "$HOME/.zvm/0.17.1/zig" ]]; then
    ZIG_BIN="$HOME/.zvm/0.17.1/zig"
fi
ZIG_VERSION="0.17.1"
OUT_DIR="$DIR/build"
STAGE="$OUT_DIR/module"
GUEST_DIR="${GUEST_DIR:-/home/ubuntu/lkmpg_hello5}"
SSH_CONFIG="${SSH_CONFIG:-$LKM_DEMO_ROOT/run/ssh_config}"

# ---- 1. Stage sources ----
rm -rf "$STAGE"
mkdir -p "$STAGE"
for source in Makefile compiler Kbuild c zig-kernel zig.c; do
    cp -r "$DIR/$source" "$STAGE/"
done

# ---- 2. Zig version must match zig-kernel/zig.h ----
zig_ver="$("$ZIG_BIN" version 2>/dev/null || echo none)"
if [[ "$zig_ver" != "$ZIG_VERSION" ]]; then
    echo "build.sh: zig-kernel/zig.h is the one of zig $ZIG_VERSION, and the zig here is $zig_ver" >&2
    echo "          (set ZIG=/path/to/zig-0.17.1 if needed)" >&2
    exit 1
fi

# ---- 3. Write Zig out as C ----
zig_args=()
while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    for word in $line; do zig_args+=("$word"); done
done < "$DIR/zig-as-c"

echo "[1/6] zig $zig_ver build-obj -ofmt=c -> $STAGE/host.c"
echo "      flags: ${zig_args[*]:2}"
"$ZIG_BIN" "${zig_args[@]}" -femit-bin="$STAGE/host.c" zig/host.zig

# ---- 4. Cross-language signature widths (prefix hello5_) ----
echo "[2/6] Checking Zig <-> C function signatures ($STAGE/host.c vs $MOD_HEADER, prefix $MOD_PREFIX)"
python3 "$DIR/tools/check_externs.py" "$STAGE/host.c" "$DIR/$MOD_HEADER" "$STAGE/externs" "$MOD_PREFIX"

# ---- 5. Kernel's own build ----
if [[ "$MODE" == "local" ]]; then
    KERNELDIR="${KERNELDIR:-/lib/modules/$(uname -r)/build}"
    echo "[3/6] Kbuild (local): make -C $STAGE KERNELDIR=$KERNELDIR modules"
    make -C "$STAGE" KERNELDIR="$KERNELDIR" modules 2>&1 | tee "$STAGE/kbuild.log"
    MOST_FRAME=1024
    if [[ -f "$KERNELDIR/include/config/auto.conf" ]]; then
        fw="$(sed -n 's/^CONFIG_FRAME_WARN=//p' "$KERNELDIR/include/config/auto.conf" | tail -n 1)"
        [[ -n "$fw" ]] && MOST_FRAME="$fw"
    fi
else
    if [[ ! -f "$SSH_CONFIG" ]]; then
        echo "build.sh --vm: missing $SSH_CONFIG (start the QEMU VM once via $LKM_DEMO_ROOT/start-vm.sh)" >&2
        exit 1
    fi
    SSH=(ssh -F "$SSH_CONFIG" -o BatchMode=yes -o ConnectTimeout=10 lkm)
    echo "[3/6] Kbuild (QEMU guest via SSH): syncing $STAGE -> guest:$GUEST_DIR"
    "${SSH[@]}" "rm -rf '$GUEST_DIR' && mkdir -p '$GUEST_DIR'"
    # Use -m (--touch) on the guest side so extracted mtimes use the guest's own
    # clock instead of the host's (host/guest clocks can drift by ~1h, which
    # otherwise triggers noisy tar "in the future" and make "Clock skew" warnings).
    tar -C "$STAGE" -cf - . | "${SSH[@]}" "tar -C '$GUEST_DIR' -m -xf -"
    echo "      running make inside guest against /lib/modules/\$(uname -r)/build"
    "${SSH[@]}" "make -C '$GUEST_DIR' KERNELDIR=/lib/modules/\$(uname -r)/build modules" 2>&1 | tee "$STAGE/kbuild.log"
    "${SSH[@]}" "cat '$GUEST_DIR/$MODULE.ko'" > "$STAGE/$MODULE.ko"
    "${SSH[@]}" "cat '$GUEST_DIR/Module.symvers'" > "$STAGE/Module.symvers"
    MOST_FRAME=1024
    fw="$("${SSH[@]}" "sed -n 's/^CONFIG_FRAME_WARN=//p' /lib/modules/\$(uname -r)/build/include/config/auto.conf | tail -n 1" || true)"
    [[ -n "$fw" ]] && MOST_FRAME="$fw"
fi

if [[ ! -f "$STAGE/$MODULE.ko" ]]; then
    echo "build.sh: $STAGE/$MODULE.ko was not built" >&2
    exit 1
fi
cp -f "$STAGE/$MODULE.ko" "$OUT_DIR/$MODULE.ko"

# MODPOST section mismatch is a WARNING by default (CONFIG_SECTION_MISMATCH_WARN_ONLY=y)
# and still produces a .ko; here any section mismatch is a build failure.
if grep -qi "section mismatch" "$STAGE/kbuild.log"; then
    echo "build.sh: FATAL - MODPOST reported a Section mismatch (init/exit section reference error):" >&2
    grep -i -A 4 "section mismatch" "$STAGE/kbuild.log" >&2
    exit 1
fi
echo "      MODPOST section-mismatch check: 0 warnings"

# ---- 6. Stack frame + FPU/SIMD + entry/parameter/section checks ----
echo "[4/6] Checking .ko stack frames (max allowed: $MOST_FRAME bytes, CONFIG_FRAME_WARN)"
objdump -d --no-show-raw-insn "$STAGE/$MODULE.ko" > "$STAGE/$MODULE.ko.disasm"
python3 "$DIR/tools/check_frames.py" "$STAGE/$MODULE.ko.disasm" "$STAGE/frames" "$MOST_FRAME"

if objdump -d "$STAGE/$MODULE.ko" | grep -E '\b(xmm[0-9]+|ymm[0-9]+|zmm[0-9]+)\b' >/dev/null; then
    echo "build.sh: FATAL - .ko contains SSE/AVX vector register instructions, forbidden in kernel code!" >&2
    exit 1
fi
echo "      FPU/SIMD instruction check: 0 vector instructions"

echo "[5/6] Checking module_init/exit aliases, extern parameter variables, __param and .modinfo"
python3 "$DIR/tools/check_entry.py" "$STAGE/$MODULE.ko" "$STAGE/entry"

echo "[6/6] Done: $OUT_DIR/$MODULE.ko"
file "$OUT_DIR/$MODULE.ko" 2>/dev/null || ls -lh "$OUT_DIR/$MODULE.ko"

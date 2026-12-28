#!/usr/bin/env bash
# The Zig -> C -> Kbuild pipeline, mirroring virtax's worker/kernel/build.rs step by step:
#   1. Copy SOURCES (Makefile, compiler, Kbuild, c, zig-kernel, zig.c) into a clean build dir.
#   2. Refuse any Zig other than 0.17.1 (zig-kernel/zig.h must match the Zig that writes host.c).
#   3. Run `zig` with the words of zig-as-c + `-femit-bin=<build>/host.c` on zig/host.zig.
#   4. Compare host.c's zig_extern prototypes against c/hello_zig.h (tools/check_externs.py).
#   5. Run `make -C <build> KERNELDIR=<headers> modules` (Makefile -> ./compiler -> kernel Kbuild).
#   6. Disassemble the resulting .ko and check stack frames <= 1024 bytes (tools/check_frames.py).
#
# Modes:
#   ./build.sh              local Kbuild against $KERNELDIR (default /lib/modules/$(uname -r)/build)
#   ./build.sh --vm         Kbuild inside the QEMU guest via SSH (host runs zig; guest runs kernel gcc)
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
cd "$DIR"

MODE="local"
if [[ "${1:-}" == "--vm" ]]; then
    MODE="vm"
elif [[ $# -gt 0 ]]; then
    echo "usage: $0 [--vm]" >&2
    exit 2
fi

ZIG_BIN="${ZIG:-zig}"
ZIG_VERSION="0.17.1"
OUT_DIR="$DIR/build"
STAGE="$OUT_DIR/module"
GUEST_DIR="${GUEST_DIR:-/home/ubuntu/hello_zig_build}"
SSH_CONFIG="${SSH_CONFIG:-$ROOT/run/ssh_config}"

# ---- 1. Stage sources (same SOURCES list as virtax's build.rs) ----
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

# ---- 3. Write Zig out as C: zig <words of zig-as-c> -femit-bin=host.c zig/host.zig ----
zig_args=()
while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    for word in $line; do
        zig_args+=("$word")
    done
done < "$DIR/zig-as-c"

echo "[1/5] zig $zig_ver build-obj -ofmt=c -> $STAGE/host.c"
echo "      flags: ${zig_args[*]:2}"
"$ZIG_BIN" "${zig_args[@]}" -femit-bin="$STAGE/host.c" zig/host.zig

# ---- 4. Check cross-language function widths (src/externs.rs equivalent) ----
echo "[2/5] Checking Zig <-> C function signatures (host.c vs c/hello_zig.h)"
python3 "$DIR/tools/check_externs.py" "$STAGE/host.c" "$DIR/c/hello_zig.h" "$STAGE/externs"

# ---- 5. Kernel's own build (Makefile -> ./compiler -> Kbuild) ----
if [[ "$MODE" == "local" ]]; then
    KERNELDIR="${KERNELDIR:-/lib/modules/$(uname -r)/build}"
    echo "[3/5] Kbuild (local): make -C $STAGE KERNELDIR=$KERNELDIR modules"
    make -C "$STAGE" KERNELDIR="$KERNELDIR" modules

    MOST_FRAME=1024
    if [[ -f "$KERNELDIR/include/config/auto.conf" ]]; then
        fw="$(sed -n 's/^CONFIG_FRAME_WARN=//p' "$KERNELDIR/include/config/auto.conf" | tail -n 1)"
        if [[ -n "$fw" ]]; then MOST_FRAME="$fw"; fi
    fi
else
    if [[ ! -f "$SSH_CONFIG" ]]; then
        echo "build.sh --vm: missing $SSH_CONFIG (start the QEMU VM once with ../start-vm.sh first)" >&2
        exit 1
    fi
    SSH=(ssh -F "$SSH_CONFIG" -o BatchMode=yes -o ConnectTimeout=10 lkm)
    echo "[3/5] Kbuild (QEMU guest via SSH): syncing $STAGE -> guest:$GUEST_DIR"
    "${SSH[@]}" "rm -rf '$GUEST_DIR' && mkdir -p '$GUEST_DIR'"
    tar -C "$STAGE" -cf - . | "${SSH[@]}" "tar -C '$GUEST_DIR' -xf -"

    echo "      running make inside guest against /lib/modules/\$(uname -r)/build"
    "${SSH[@]}" "make -C '$GUEST_DIR' KERNELDIR=/lib/modules/\$(uname -r)/build modules"

    # Bring built artifacts back so host-side checks and user inspection see the exact .ko
    "${SSH[@]}" "cat '$GUEST_DIR/hello_zig.ko'" > "$STAGE/hello_zig.ko"
    "${SSH[@]}" "cat '$GUEST_DIR/Module.symvers'" > "$STAGE/Module.symvers"
    "${SSH[@]}" "cat '$GUEST_DIR/include/config/kernel.release' 2>/dev/null || cat /lib/modules/\$(uname -r)/build/include/config/kernel.release" > "$STAGE/kernel.release" || true

    MOST_FRAME=1024
    fw="$("${SSH[@]}" "sed -n 's/^CONFIG_FRAME_WARN=//p' /lib/modules/\$(uname -r)/build/include/config/auto.conf | tail -n 1" || true)"
    if [[ -n "$fw" ]]; then MOST_FRAME="$fw"; fi
fi

if [[ ! -f "$STAGE/hello_zig.ko" ]]; then
    echo "build.sh: $STAGE/hello_zig.ko was not built" >&2
    exit 1
fi
cp -f "$STAGE/hello_zig.ko" "$OUT_DIR/hello_zig.ko"

# ---- 6. Stack frame check on the produced .ko (src/frames.rs equivalent) ----
echo "[4/5] Checking .ko stack frames (max allowed: $MOST_FRAME bytes, CONFIG_FRAME_WARN)"
objdump -d --no-show-raw-insn "$STAGE/hello_zig.ko" > "$STAGE/hello_zig.ko.disasm"
python3 "$DIR/tools/check_frames.py" "$STAGE/hello_zig.ko.disasm" "$STAGE/frames" "$MOST_FRAME"

# Sanity check: kernel modules must never use x87/SSE/AVX registers (our zig-as-c -mcpu flags forbid them)
if objdump -d "$STAGE/hello_zig.ko" | grep -E '\b(xmm[0-9]+|ymm[0-9]+|zmm[0-9]+)\b' >/dev/null; then
    echo "build.sh: FATAL - .ko contains SSE/AVX vector register instructions, forbidden in kernel code!" >&2
    exit 1
fi

echo "[5/5] Done: $OUT_DIR/hello_zig.ko"
file "$OUT_DIR/hello_zig.ko" 2>/dev/null || ls -lh "$OUT_DIR/hello_zig.ko"

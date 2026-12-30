#!/usr/bin/env bash
# One-command end-to-end test of the Zig hello-1 module (legacy fixed entry names
# init_module/cleanup_module exported directly from Zig, as in examples/hello-1.c):
#   0. Ensure the VM is reachable and the guest has kernel headers + gcc + make.
#   1. ./build.sh --vm  (host Zig 0.17.1 emits host.c; guest Kbuild compiles hello1.ko),
#      plus nm checks that init_module/cleanup_module are real global symbols in
#      the .ko with no hello1_init/hello1_start wrapper indirection.
#   2. insmod -> lsmod/modinfo -> assert dmesg "Hello world 1." -> assert init_module
#      still resident in kallsyms (.text, not reclaimed like hello-2's .init.text)
#      -> rmmod -> assert module gone and dmesg "Goodbye world 1."
#
# The VM belongs to the qemu-lkm-demo project (LKM_DEMO_ROOT). No host sudo needed.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The QEMU VM / SSH config belong to the qemu-lkm-demo project. Find its root by
# walking up from this example dir until start-vm.sh is found (robust to nesting
# depth, e.g. lkmpg/hello-1-zig). Override with LKM_DEMO_ROOT if needed.
if [[ -z "${LKM_DEMO_ROOT:-}" ]]; then
    d="$DIR"
    while [[ "$d" != "/" && ! -f "$d/start-vm.sh" ]]; do d="$(dirname "$d")"; done
    LKM_DEMO_ROOT="$d"
fi
SSH_CONFIG="${SSH_CONFIG:-$LKM_DEMO_ROOT/run/ssh_config}"
GUEST_DIR="${GUEST_DIR:-/home/ubuntu/lkmpg_hello1}"
MODULE="hello1"

if [[ "$(zig version 2>/dev/null || echo none)" != "0.17.1" && -x "$HOME/.zvm/0.17.1/zig" ]]; then
    export ZIG="$HOME/.zvm/0.17.1/zig"
fi
SSH=(ssh -F "$SSH_CONFIG" -o BatchMode=yes -o ConnectTimeout=5 lkm)

echo "=== 0. Checking QEMU VM is reachable & guest build tools exist ==="
if ! "${SSH[@]}" true 2>/dev/null; then
    echo "VM not reachable (or run/ssh_config missing); starting it via $LKM_DEMO_ROOT/start-vm.sh ..."
    "$LKM_DEMO_ROOT/start-vm.sh"
fi

# Idempotent guest toolchain/headers check before Kbuild runs.
if ! "${SSH[@]}" 'bash -s' <<'REMOTE'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
has_build_env() {
    [ -f "/lib/modules/$(uname -r)/build/Makefile" ] \
        && command -v make >/dev/null 2>&1 \
        && command -v gcc >/dev/null 2>&1
}
if has_build_env; then
    echo "[guest] Build environment ready for kernel $(uname -r)"
    exit 0
fi
echo "[guest] Installing linux-headers-$(uname -r) + build-essential ..."
sudo apt-get update -y
sudo apt-get install -y --no-install-recommends "linux-headers-$(uname -r)" build-essential
if has_build_env; then exit 0; fi
echo "[guest] ERROR: exact headers for $(uname -r) unavailable. Run $LKM_DEMO_ROOT/zig-lkm/run-qemu.sh once" >&2
echo "        (it has the full fallback: install latest linux-generic + reboot into a matching kernel)." >&2
exit 1
REMOTE
then
    echo "run-qemu.sh: guest build environment not ready" >&2
    exit 1
fi

echo "=== 1. Building Zig hello-1 (zig -> host.c -> guest Kbuild -> .ko) ==="
"$DIR/build.sh" --vm

echo "--- nm checks on $MODULE.ko (direct Zig exports, no C wrapper glue) ---"
nm "$DIR/build/$MODULE.ko" | grep -E ' (init_module|cleanup_module|hello1_log_info)$'
nm "$DIR/build/$MODULE.ko" | grep -qE ' T init_module$' || { echo "FAIL: no global T init_module" >&2; exit 1; }
nm "$DIR/build/$MODULE.ko" | grep -qE ' T cleanup_module$' || { echo "FAIL: no global T cleanup_module" >&2; exit 1; }
if nm "$DIR/build/$MODULE.ko" | grep -qE ' (hello1_init|hello1_exit|hello1_start|hello1_stop)$'; then
    echo "FAIL: legacy-style module should not contain wrapper symbols" >&2
    exit 1
fi

echo "=== 2. Load / verify / unload in the guest ==="
"${SSH[@]}" "bash -s" <<REMOTE
set -euo pipefail
cd "$GUEST_DIR"
cleanup() { sudo rmmod $MODULE 2>/dev/null || true; }
trap cleanup EXIT
cleanup

base_init=\$(sudo dmesg | wc -l)
sudo insmod ./$MODULE.ko

echo "--- lsmod ---"; lsmod | grep -E "^$MODULE\b"
echo "--- modinfo ---"; modinfo ./$MODULE.ko | grep -E "description|license|author|vermagic"
[[ "\$(modinfo -F license ./$MODULE.ko)" == "GPL" ]] || { echo "FAIL: license is not GPL" >&2; exit 1; }

echo "--- .text residency check (contrast with hello-2 __init) ---"
if [ -e /sys/module/$MODULE/sections/.init.text ]; then
    echo "FAIL: unexpected .init.text section (no __init in legacy style)" >&2; exit 1
fi
if ! sudo grep '\\[$MODULE\\]' /proc/kallsyms | grep -qE '[[:space:]]init_module[[:space:]]'; then
    echo "FAIL: init_module missing from kallsyms (expected resident in .text)" >&2; exit 1
fi
sudo grep '\\[$MODULE\\]' /proc/kallsyms | grep -E '[[:space:]](init_module|cleanup_module)[[:space:]]'
echo "OK: init_module still resident in .text after insmod (no __init reclamation)"

echo "--- dmesg after insmod (new lines) ---"
sudo dmesg | tail -n "+\$((base_init + 1))"
sudo dmesg | tail -n "+\$((base_init + 1))" | grep -qF "Hello world 1." || { echo "FAIL: no 'Hello world 1.' in new dmesg" >&2; exit 1; }

base_exit=\$(sudo dmesg | wc -l)
sudo rmmod $MODULE
trap - EXIT
if lsmod | grep -qE "^$MODULE\b" || [ -d /sys/module/$MODULE ]; then
    echo "FAIL: $MODULE still present after rmmod" >&2; exit 1
fi
echo "--- dmesg after rmmod (new lines) ---"
sudo dmesg | tail -n "+\$((base_exit + 1))"
sudo dmesg | tail -n "+\$((base_exit + 1))" | grep -qF "Goodbye world 1." || { echo "FAIL: no 'Goodbye world 1.' in new dmesg" >&2; exit 1; }
REMOTE

echo ""
echo "ALL CHECKS PASSED: Zig hello-1 loaded, greeted, and unloaded cleanly."
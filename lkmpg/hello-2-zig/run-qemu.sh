#!/usr/bin/env bash
# One-command end-to-end test of the Zig hello-2 module in the shared QEMU VM:
#   0. Ensure the VM is reachable and the guest has kernel headers + gcc + make.
#   1. ./build.sh --vm  (host Zig 0.17.1 emits host.c; guest Kbuild builds hello-2.ko).
#   2. insmod ./hello-2.ko -> assert kernel module name is `hello_2` (NOT hello-2!)
#      -> lsmod / modinfo / /sys/module/hello_2 -> assert dmesg "Hello, world 2"
#      -> rmmod hello_2 -> assert module gone + dmesg "Goodbye, world 2".
#
# The VM belongs to the qemu-lkm-demo project (LKM_DEMO_ROOT). No host sudo needed.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The QEMU VM / SSH config belong to the qemu-lkm-demo project. Find its root by
# walking up from this example dir until start-vm.sh is found (robust to nesting
# depth, e.g. lkmpg/hello-2-zig). Override with LKM_DEMO_ROOT if needed.
if [[ -z "${LKM_DEMO_ROOT:-}" ]]; then
    d="$DIR"
    while [[ "$d" != "/" && ! -f "$d/start-vm.sh" ]]; do d="$(dirname "$d")"; done
    LKM_DEMO_ROOT="$d"
fi
SSH_CONFIG="${SSH_CONFIG:-$LKM_DEMO_ROOT/run/ssh_config}"
GUEST_DIR="${GUEST_DIR:-/home/ubuntu/lkmpg_hello2}"
MODULE="hello-2"       # .ko filename (has a hyphen, like lkmpg's hello-2.ko)
MOD_KNAME="hello_2"    # in-kernel module name ('-' converted to '_')

if [[ "$(zig version 2>/dev/null || echo none)" != "0.17.1" && -x "$HOME/.zvm/0.17.1/zig" ]]; then
    export ZIG="$HOME/.zvm/0.17.1/zig"
fi
SSH=(ssh -F "$SSH_CONFIG" -o BatchMode=yes -o ConnectTimeout=5 lkm)

echo "=== 0. Checking QEMU VM is reachable & guest build tools exist ==="
if ! "${SSH[@]}" true 2>/dev/null; then
    echo "VM not reachable (or run/ssh_config missing); starting it via $LKM_DEMO_ROOT/start-vm.sh ..."
    "$LKM_DEMO_ROOT/start-vm.sh"
fi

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

echo "=== 1. Building Zig hello-2 (zig -> host.c -> guest Kbuild -> $MODULE.ko) ==="
"$DIR/build.sh" --vm

echo "=== 2. Load / verify name & sections & dmesg / unload in the guest ==="
"${SSH[@]}" "bash -s" <<REMOTE
set -euo pipefail
cd "$GUEST_DIR"

# Pre-clean in case a previous interrupted run left it loaded.
if lsmod | grep -qE "^${MOD_KNAME}\\b"; then
    sudo rmmod ${MOD_KNAME}
fi

base_init=\$(sudo dmesg | wc -l)
sudo insmod ./$MODULE.ko

echo "--- module name checks (hyphen vs underscore) ---"
test -d /sys/module/${MOD_KNAME} || { echo "FAIL: /sys/module/${MOD_KNAME} missing" >&2; exit 1; }
test ! -e "/sys/module/$MODULE" || { echo "FAIL: /sys/module/$MODULE exists; expected underscore" >&2; exit 1; }
lsmod | grep -E "^${MOD_KNAME}\\b"
if lsmod | grep -qE "^${MODULE}\\b"; then
    echo "FAIL: lsmod shows '$MODULE' with hyphen; kernel must normalize to '${MOD_KNAME}'" >&2
    exit 1
fi

echo "--- modinfo (-F name / license / vermagic) ---"
got_name=\$(modinfo -F name ./$MODULE.ko)
got_lic=\$(modinfo -F license ./$MODULE.ko)
echo "name=\$got_name license=\$got_lic vermagic=\$(modinfo -F vermagic ./$MODULE.ko)"
[[ "\$got_name" == "${MOD_KNAME}" ]] || { echo "FAIL: modinfo name is \$got_name" >&2; exit 1; }
[[ "\$got_lic" == "GPL" ]] || { echo "FAIL: license is \$got_lic" >&2; exit 1; }

echo "--- dmesg after insmod (only new lines) ---"
sudo dmesg | tail -n "+\$((base_init + 1))"
sudo dmesg | tail -n "+\$((base_init + 1))" | grep -qF "Hello, world 2" || {
    echo "FAIL: no 'Hello, world 2' in new dmesg lines" >&2; exit 1;
}

base_exit=\$(sudo dmesg | wc -l)
sudo rmmod ${MOD_KNAME}
echo "--- lsmod & /sys after rmmod ---"
if lsmod | grep -qE "^${MOD_KNAME}\\b" || [ -d /sys/module/${MOD_KNAME} ]; then
    echo "FAIL: ${MOD_KNAME} still present after rmmod" >&2; exit 1
fi
echo "unloaded cleanly (not in lsmod, /sys/module/${MOD_KNAME} removed)"
echo "--- dmesg after rmmod (only new lines) ---"
sudo dmesg | tail -n "+\$((base_exit + 1))"
sudo dmesg | tail -n "+\$((base_exit + 1))" | grep -qF "Goodbye, world 2" || {
    echo "FAIL: no 'Goodbye, world 2' in new dmesg lines" >&2; exit 1;
}
REMOTE

echo ""
echo "ALL CHECKS PASSED: Zig hello-2 ($MODULE.ko -> ${MOD_KNAME}) loaded, greeted, and unloaded cleanly."

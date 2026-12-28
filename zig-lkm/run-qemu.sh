#!/usr/bin/env bash
# One-command end-to-end test of the Zig -> C -> .ko module in our QEMU VM:
#   1. Ensure the QEMU VM from ../start-vm.sh is running.
#   2. ./build.sh --vm (host Zig 0.17.1 emits host.c; guest Kbuild compiles it with kernel's gcc).
#   3. In the guest: insmod (default param) -> lsmod/modinfo -> rmmod,
#      then insmod with custom `who=` param -> rmmod -> insmod again,
#      and verify dmesg lines produced by Zig.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
SSH_CONFIG="${SSH_CONFIG:-$ROOT/run/ssh_config}"
GUEST_DIR="${GUEST_DIR:-/home/ubuntu/hello_zig_build}"

if [[ "$(zig version 2>/dev/null || echo none)" != "0.17.1" && -x "$HOME/.zvm/0.17.1/zig" ]]; then
    export ZIG="$HOME/.zvm/0.17.1/zig"
fi

echo "=== 0. Checking QEMU VM is reachable ==="
if ! ssh -F "$SSH_CONFIG" -o BatchMode=yes -o ConnectTimeout=5 lkm true 2>/dev/null; then
    echo "VM not reachable; starting it via $ROOT/start-vm.sh ..."
    "$ROOT/start-vm.sh"
fi

echo "=== 1. Building Zig LKM (zig -> host.c -> guest Kbuild -> .ko) ==="
"$DIR/build.sh" --vm

echo "=== 2. Loading & unloading hello_zig.ko in the guest ==="
ssh -F "$SSH_CONFIG" -o BatchMode=yes lkm bash -s -- "$GUEST_DIR" <<'GUEST_EOF'
set -euo pipefail
GUEST_DIR="$1"
cd "$GUEST_DIR"

sudo rmmod hello_zig 2>/dev/null || true
sudo dmesg -C 2>/dev/null || true

echo "--- Test A: insmod with default parameter (who=\"world\") ---"
sudo insmod ./hello_zig.ko
grep '^hello_zig ' /proc/modules
echo "module param who = $(cat /sys/module/hello_zig/parameters/who)"
sudo rmmod hello_zig

echo "--- Test B: insmod with custom parameter (who='lkm-learn') ---"
sudo insmod ./hello_zig.ko who="lkm-learn"
echo "module param who = $(cat /sys/module/hello_zig/parameters/who)"
echo "--- modinfo of hello_zig.ko ---"
modinfo ./hello_zig.ko | grep -E '^(filename|description|license|vermagic|parm):'
sudo rmmod hello_zig

echo "--- Leaving module loaded for interactive inspection ---"
sudo insmod ./hello_zig.ko
lsmod | grep -E '^(Module|hello_zig)'

echo
echo "=== sudo dmesg produced by this test ==="
sudo dmesg

# Verify the logs actually came from our Zig code paths
sudo dmesg | grep -q "from Zig 0.17.1 (ABI 1)"
sudo dmesg | grep -q "Hello, lkm-learn!"
sudo dmesg | grep -q "Goodbye from Zig! Total greetings sent: 2"
echo
echo "ALL CHECKS PASSED: Zig-generated logic loaded, greeted, freed and unloaded cleanly."
GUEST_EOF

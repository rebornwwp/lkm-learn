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

SSH=(ssh -F "$SSH_CONFIG" -o BatchMode=yes -o ConnectTimeout=5 lkm)

echo "=== 0. Checking QEMU VM is reachable & guest build tools exist ==="
if ! "${SSH[@]}" true 2>/dev/null; then
    echo "VM not reachable (or run/ssh_config missing); starting it via $ROOT/start-vm.sh ..."
    "$ROOT/start-vm.sh"
fi

# Idempotent guest toolchain/headers check (same proven logic as ../run-lkm.sh):
# ensures matching /lib/modules/$(uname -r)/build/Makefile, make and gcc exist before Kbuild runs.
ensure_build_env() {
    "${SSH[@]}" 'bash -s' <<'REMOTE'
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

echo "[guest] Installing exact headers and build-essential for $(uname -r) ..."
sudo apt-get update -y
if sudo apt-get install -y --no-install-recommends "linux-headers-$(uname -r)" build-essential && has_build_env; then
    exit 0
fi

echo "[guest] Exact headers for $(uname -r) are not in archive (kernel ABI superseded)."
echo "[guest] Installing latest linux-generic + headers and rebooting into that kernel ..."
sudo apt-get install -y linux-generic build-essential

TARGET_KVER=""
for d in $(ls -1d /lib/modules/* 2>/dev/null | xargs -n1 basename | sort -V -r); do
    if [ -f "/lib/modules/$d/build/Makefile" ] && [ -f "/boot/vmlinuz-$d" ]; then
        TARGET_KVER="$d"
        break
    fi
done
if [ -z "$TARGET_KVER" ]; then
    echo "[guest] ERROR: could not find any kernel with headers and vmlinuz" >&2
    exit 1
fi

echo "[guest] Configuring GRUB to boot $TARGET_KVER ..."
if [ -f /etc/default/grub ]; then
    if grep -q '^GRUB_DEFAULT=' /etc/default/grub; then
        sudo sed -i "s|^GRUB_DEFAULT=.*|GRUB_DEFAULT=\"Advanced options for Ubuntu>Ubuntu, with Linux $TARGET_KVER\"|" /etc/default/grub
    else
        echo "GRUB_DEFAULT=\"Advanced options for Ubuntu>Ubuntu, with Linux $TARGET_KVER\"" | sudo tee -a /etc/default/grub >/dev/null
    fi
    sudo update-grub
fi

echo "[guest] Rebooting in 2 seconds ..."
(sudo nohup sh -c 'sleep 2; systemctl reboot' >/dev/null 2>&1 &)
exit 42
REMOTE
}

for pass in 1 2; do
    set +e
    OUT="$(ensure_build_env 2>&1)"
    RC=$?
    set -e
    printf '%s\n' "$OUT"
    if [ "$RC" -eq 0 ]; then
        break
    fi
    if [ "$RC" -ne 42 ]; then
        echo "run-qemu.sh: ERROR: failed to prepare guest build environment (rc=$RC)" >&2
        exit "$RC"
    fi
    if [ "$pass" -eq 2 ]; then
        echo "run-qemu.sh: ERROR: still no matching kernel headers after guest reboot" >&2
        exit 1
    fi
    echo "run-qemu.sh: Waiting for guest VM reboot ..."
    sleep 10
    for _ in $(seq 1 100); do
        if "${SSH[@]}" true 2>/dev/null; then
            break
        fi
        sleep 3
    done
    timeout 120 "${SSH[@]}" 'cloud-init status --wait' >/dev/null 2>&1 || true
done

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

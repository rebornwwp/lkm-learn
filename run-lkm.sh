#!/usr/bin/env bash
# Build the hello-world module inside the Ubuntu guest and insmod/rmmod it.
# Usage:
#   ./run-lkm.sh          # build (if needed), insmod, show lsmod + dmesg (leaves module loaded)
#   ./run-lkm.sh build    # only ensure build env + compile module inside guest
#   ./run-lkm.sh rmmod    # rmmod hello_lkm and show goodbye message in dmesg
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACTION="${1:-insmod}"
SSH=(ssh -F "$ROOT_DIR/run/ssh_config" lkm)
SCP=(scp -F "$ROOT_DIR/run/ssh_config")

if ! "${SSH[@]}" true 2>/dev/null; then
    echo "[lkm] VM is not reachable; starting it first ..."
    "$ROOT_DIR/start-vm.sh"
fi

if [ "$ACTION" = "rmmod" ]; then
    echo "[lkm] Unloading module with rmmod ..."
    "${SSH[@]}" '
        if lsmod | grep -q "^hello_lkm\b"; then
            sudo rmmod hello_lkm
        fi
        echo "--- lsmod (after rmmod) ---"
        lsmod | grep hello_lkm || echo "(hello_lkm not present in lsmod)"
        echo "--- dmesg tail ---"
        sudo dmesg | tail -n 8
    '
    exit 0
fi

echo "[lkm] Copying module source to guest:~/hello_lkm/ ..."
"${SSH[@]}" 'mkdir -p ~/hello_lkm'
"${SCP[@]}" "$ROOT_DIR/module/hello_lkm.c" "$ROOT_DIR/module/Makefile" lkm:hello_lkm/ >/dev/null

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

# Pick the newest installed kernel that both has vmlinuz and matching headers.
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

# Try up to 2 passes in case a reboot is required to enter the kernel matching installed headers.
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
        echo "[lkm] ERROR: failed to prepare build environment (rc=$RC)" >&2
        exit "$RC"
    fi
    if [ "$pass" -eq 2 ]; then
        echo "[lkm] ERROR: still no matching headers after reboot" >&2
        exit 1
    fi
    echo "[lkm] Waiting for VM reboot ..."
    sleep 10
    for _ in $(seq 1 100); do
        if "${SSH[@]}" true 2>/dev/null; then
            break
        fi
        sleep 3
    done
    timeout 120 "${SSH[@]}" 'cloud-init status --wait' >/dev/null 2>&1 || true
done

echo "[lkm] Building hello_lkm.ko inside guest ..."
"${SSH[@]}" 'cd ~/hello_lkm && make clean >/dev/null 2>&1 || true; make'

if [ "$ACTION" = "build" ]; then
    "${SSH[@]}" 'ls -lh ~/hello_lkm/hello_lkm.ko && modinfo ~/hello_lkm/hello_lkm.ko'
    exit 0
fi

echo "[lkm] Loading module with insmod and checking kernel ring buffer ..."
"${SSH[@]}" '
    set -e
    if lsmod | grep -q "^hello_lkm\b"; then
        sudo rmmod hello_lkm
    fi
    sudo dmesg -C
    cd ~/hello_lkm
    sudo insmod ./hello_lkm.ko
    echo "--- lsmod | grep hello_lkm ---"
    lsmod | grep hello_lkm
    echo "--- /sys/module/hello_lkm ---"
    ls -ld /sys/module/hello_lkm
    echo "--- dmesg ---"
    sudo dmesg
'

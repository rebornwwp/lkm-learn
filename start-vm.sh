#!/usr/bin/env bash
# Build cloud-init seed disk, create qcow2 overlay and boot Ubuntu in QEMU (daemon mode).
# Optional env vars: SSH_PORT (default 10022), ACCEL (auto|kvm|tcg), SMP (default 2), MEMORY_MB (default 4096)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMG_DIR="$ROOT_DIR/images"
SEED_DIR="$ROOT_DIR/seed"
LOG_DIR="$ROOT_DIR/logs"
RUN_DIR="$ROOT_DIR/run"
KEY_DIR="$ROOT_DIR/keys"

BASE_IMG="$IMG_DIR/jammy-server-cloudimg-amd64.img"
OVERLAY_IMG="$IMG_DIR/ubuntu-lkm.qcow2"
SEED_ISO="$SEED_DIR/seed.iso"
PID_FILE="$RUN_DIR/qemu.pid"
MON_SOCK="$RUN_DIR/monitor.sock"
SERIAL_LOG="$LOG_DIR/serial.log"

SSH_PORT="${SSH_PORT:-10022}"
ACCEL="${ACCEL:-auto}"
SMP="${SMP:-2}"
MEMORY_MB="${MEMORY_MB:-4096}"

mkdir -p "$IMG_DIR" "$SEED_DIR" "$LOG_DIR" "$RUN_DIR"

# 1. Ensure base image exists.
if [ ! -f "$BASE_IMG" ]; then
    "$ROOT_DIR/download-image.sh"
fi

# 2. Ensure dedicated SSH key exists.
if [ ! -f "$KEY_DIR/id_ed25519" ]; then
    ssh-keygen -q -t ed25519 -N '' -C qemu-lkm-demo -f "$KEY_DIR/id_ed25519"
fi
PUB_KEY="$(cat "$KEY_DIR/id_ed25519.pub")"

# 3. Write cloud-init NoCloud config (user-data + meta-data).
cat > "$SEED_DIR/user-data" <<EOF
#cloud-config
hostname: qemu-lkm
preserve_hostname: false
users:
  - name: ubuntu
    gecos: Ubuntu LKM Demo
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: [sudo]
    shell: /bin/bash
    lock_passwd: false
    plain_text_passwd: ubuntu
    ssh_authorized_keys:
      - $PUB_KEY
ssh_pwauth: true
package_update: false
package_upgrade: false
EOF

cat > "$SEED_DIR/meta-data" <<EOF
instance-id: qemu-lkm-hello-001
local-hostname: qemu-lkm
EOF

# Locate genisoimage (or mkisofs); bootstrap a local user-space copy via apt-get download
# if neither is installed, so sudo is never needed.
find_genisoimage() {
    if [ -x "$ROOT_DIR/tools/root/usr/bin/genisoimage" ]; then
        echo "$ROOT_DIR/tools/root/usr/bin/genisoimage"
    elif command -v genisoimage >/dev/null 2>&1; then
        command -v genisoimage
    elif command -v mkisofs >/dev/null 2>&1; then
        command -v mkisofs
    else
        echo "[start] Bootstrapping local genisoimage (no sudo required) ..." >&2
        mkdir -p "$ROOT_DIR/tools/debs" "$ROOT_DIR/tools/root"
        (cd "$ROOT_DIR/tools/debs" && apt-get download genisoimage >/dev/null)
        for deb in "$ROOT_DIR"/tools/debs/genisoimage_*.deb; do
            dpkg-deb -x "$deb" "$ROOT_DIR/tools/root"
        done
        echo "$ROOT_DIR/tools/root/usr/bin/genisoimage"
    fi
}
GENISOIMG="$(find_genisoimage)"

# Build standard NoCloud ISO9660 seed with label "cidata" and Rock Ridge/Joliet names.
mkdir -p "$SEED_DIR/iso-root"
cp -f "$SEED_DIR/user-data" "$SEED_DIR/meta-data" "$SEED_DIR/iso-root/"
rm -f "$SEED_ISO"
"$GENISOIMG" -quiet -output "$SEED_ISO" -volid cidata -joliet -rock "$SEED_DIR/iso-root"
echo "[start] Seed ISO ready: $SEED_ISO (label=cidata, iso9660)"

# 4. Create writable overlay qcow2 on top of the read-only base image.
if [ ! -f "$OVERLAY_IMG" ]; then
    qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMG" "$OVERLAY_IMG" >/dev/null
    qemu-img resize "$OVERLAY_IMG" 20G >/dev/null
    echo "[start] Created overlay disk: $OVERLAY_IMG (20G virtual)"
fi

# 5. Write per-project SSH client config.
cat > "$RUN_DIR/ssh_config" <<EOF
Host lkm
    HostName 127.0.0.1
    Port $SSH_PORT
    User ubuntu
    IdentityFile $KEY_DIR/id_ed25519
    StrictHostKeyChecking no
    UserKnownHostsFile $RUN_DIR/known_hosts
    ConnectTimeout 5
    ServerAliveInterval 10
    LogLevel ERROR
EOF
rm -f "$RUN_DIR/known_hosts"

SSH_CMD=(ssh -F "$RUN_DIR/ssh_config" lkm)

# 6. Check whether VM is already running.
OLD_PID=""
if [ -f "$PID_FILE" ]; then
    OLD_PID="$(cat "$PID_FILE" 2>/dev/null || true)"
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null && \
       ps -p "$OLD_PID" -o args= 2>/dev/null | grep -q 'qemu-system.*ubuntu-lkm'; then
        echo "[start] QEMU already running (pid $OLD_PID)."
    else
        rm -f "$PID_FILE"
        OLD_PID=""
    fi
fi

if [ -z "$OLD_PID" ]; then
    if nc -z 127.0.0.1 "$SSH_PORT" 2>/dev/null; then
        echo "[start] ERROR: port 127.0.0.1:$SSH_PORT is already in use. Use SSH_PORT=10023 $0" >&2
        exit 1
    fi

    if [ "$ACCEL" = "auto" ]; then
        if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
            ACCEL="kvm"
        else
            ACCEL="tcg"
        fi
    fi

    if [ "$ACCEL" = "kvm" ]; then
        CPU_MODEL="host"
    else
        CPU_MODEL="max"
    fi

    rm -f "$MON_SOCK"
    echo "[start] Launching QEMU: accel=$ACCEL cpu=$CPU_MODEL smp=$SMP mem=${MEMORY_MB}M ssh_port=$SSH_PORT"
    qemu-system-x86_64 \
        -name ubuntu-lkm \
        -machine pc,accel="$ACCEL" \
        -cpu "$CPU_MODEL" \
        -smp "$SMP" \
        -m "$MEMORY_MB" \
        -rtc base=utc \
        -drive file="$OVERLAY_IMG",if=virtio,format=qcow2 \
        -cdrom "$SEED_ISO" \
        -netdev user,id=net0,hostfwd=tcp:127.0.0.1:"$SSH_PORT"-:22 \
        -device virtio-net-pci,netdev=net0 \
        -display none \
        -serial file:"$SERIAL_LOG" \
        -monitor unix:"$MON_SOCK",server,nowait \
        -pidfile "$PID_FILE" \
        -daemonize

    echo "$SSH_PORT" > "$RUN_DIR/ssh_port"
    echo "[start] QEMU started (pid $(cat "$PID_FILE")). Serial log: $SERIAL_LOG"
fi

# 7. Wait for SSH (cloud-init creates the ubuntu user on first boot).
echo -n "[start] Waiting for SSH"
READY=0
for _ in $(seq 1 100); do
    if "${SSH_CMD[@]}" true 2>/dev/null; then
        READY=1
        break
    fi
    echo -n "."
    sleep 3
done
echo

if [ "$READY" -ne 1 ]; then
    echo "[start] ERROR: SSH did not become ready. Last 40 lines of serial log:" >&2
    tail -n 40 "$SERIAL_LOG" >&2 || true
    exit 1
fi

# Wait for cloud-init so apt locks are released.
timeout 180 "${SSH_CMD[@]}" 'cloud-init status --wait' >/dev/null 2>&1 || true

echo "[start] VM is ready:"
"${SSH_CMD[@]}" 'uname -a; lsb_release -ds 2>/dev/null || true'
echo "[start] Connect with: $ROOT_DIR/ssh-vm.sh"

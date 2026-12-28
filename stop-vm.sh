#!/usr/bin/env bash
# Gracefully stop the demo QEMU VM.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PID_FILE="$ROOT_DIR/run/qemu.pid"
MON_SOCK="$ROOT_DIR/run/monitor.sock"

if [ ! -f "$PID_FILE" ]; then
    echo "[stop] No pidfile found ($PID_FILE); nothing to stop."
    exit 0
fi

PID="$(cat "$PID_FILE" 2>/dev/null || true)"
if [ -z "$PID" ] || ! kill -0 "$PID" 2>/dev/null; then
    echo "[stop] Process is not running (stale pidfile cleaned)."
    rm -f "$PID_FILE" "$MON_SOCK"
    exit 0
fi

echo "[stop] Sending guest poweroff via SSH ..."
timeout 15 ssh -F "$ROOT_DIR/run/ssh_config" lkm 'sudo poweroff' >/dev/null 2>&1 || true

for _ in $(seq 1 30); do
    if ! kill -0 "$PID" 2>/dev/null; then
        echo "[stop] VM stopped cleanly."
        rm -f "$PID_FILE" "$MON_SOCK"
        exit 0
    fi
    sleep 1
done

echo "[stop] Guest did not power off in time; sending monitor quit ..."
python3 - "$MON_SOCK" <<'PY' || true
import socket, sys, time
try:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(3)
    s.connect(sys.argv[1])
    time.sleep(0.3)
    try:
        s.recv(4096)
    except Exception:
        pass
    s.sendall(b"quit\n")
    time.sleep(1)
    s.close()
except Exception as e:
    print("monitor quit failed:", e)
PY

for _ in $(seq 1 10); do
    if ! kill -0 "$PID" 2>/dev/null; then
        rm -f "$PID_FILE" "$MON_SOCK"
        echo "[stop] VM stopped."
        exit 0
    fi
    sleep 1
done

kill "$PID" 2>/dev/null || true
sleep 2
kill -9 "$PID" 2>/dev/null || true
rm -f "$PID_FILE" "$MON_SOCK"
echo "[stop] VM killed."

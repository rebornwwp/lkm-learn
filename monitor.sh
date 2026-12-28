#!/usr/bin/env bash
# Send an HMP (Human Monitor) command to the running QEMU instance via its unix socket.
# Usage: ./monitor.sh "info block"   (or with no args to list common commands)
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MON_SOCK="$ROOT_DIR/run/monitor.sock"

if [ "${1:-}" = "" ]; then
    echo "Usage: $0 \"<monitor command>\"   e.g.:"
    echo "  $0 \"help\""
    echo "  $0 \"info status\""
    echo "  $0 \"info block\""
    echo "  $0 \"info network\""
    echo "  $0 \"stop\"          # pause vCPUs"
    echo "  $0 \"cont\"          # resume vCPUs"
    echo "  $0 \"system_powerdown\"  # ACPI power button (graceful shutdown)"
    exit 0
fi

[ -S "$MON_SOCK" ] || { echo "Monitor socket not found: $MON_SOCK (is the VM running?)" >&2; exit 1; }

python3 - "$MON_SOCK" "$*" <<'PY'
import re
import socket
import sys
import time

sock_path, cmd = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(3)
s.connect(sock_path)

def recv_until_prompt():
    buf = b""
    deadline = time.time() + 3
    while time.time() < deadline:
        try:
            chunk = s.recv(4096)
        except socket.timeout:
            break
        if not chunk:
            break
        buf += chunk
        if b"(qemu)" in buf:
            # Give readline a tiny moment to finish writing escape sequences
            time.sleep(0.05)
            try:
                s.setblocking(False)
                while True:
                    extra = s.recv(4096)
                    if not extra:
                        break
                    buf += extra
            except Exception:
                pass
            finally:
                s.settimeout(3)
                s.setblocking(True)
            break
    return buf.decode("utf-8", errors="replace")

recv_until_prompt()  # banner + first prompt
s.sendall(cmd.encode() + b"\n")
out = recv_until_prompt()
s.close()

# Minimal terminal line emulator for HMP readline redraw sequences (\x1b[K, \x1b[D, \r, \n).
lines = []
buf = []
col = 0
i = 0
while i < len(out):
    ch = out[i]
    if ch == "\x1b":
        m = re.match(r"\x1b\[([0-9;?]*)([A-Za-z])", out[i:])
        if m:
            param, code = m.group(1), m.group(2)
            n = int(param) if (param and param.isdigit()) else 1
            if code == "K":
                del buf[col:]
            elif code == "D":
                col = max(0, col - n)
            elif code == "C":
                col += n
            i += m.end()
            continue
        i += 2
        continue
    if ch == "\r":
        col = 0
    elif ch == "\n":
        line = "".join(buf).rstrip()
        if line and line not in ("(qemu)", cmd) and not line.startswith("(qemu)"):
            lines.append(line)
        buf = []
        col = 0
    elif ch >= " ":
        if col < len(buf):
            buf[col] = ch
        else:
            while len(buf) < col:
                buf.append(" ")
            buf.append(ch)
        col += 1
    i += 1
last = "".join(buf).rstrip()
if last and last not in ("(qemu)", cmd) and not last.startswith("(qemu)"):
    lines.append(last)
print("\n".join(lines).strip())
PY

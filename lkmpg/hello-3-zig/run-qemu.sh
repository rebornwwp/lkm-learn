#!/usr/bin/env bash
# One-command end-to-end test of the Zig hello-3 module in the shared QEMU VM:
#   0. Ensure the VM is reachable and the guest has kernel headers + gcc + make.
#   1. ./build.sh --vm  (host Zig 0.17.1 emits host.c; guest Kbuild builds hello-3.ko,
#      with MODPOST Section mismatch treated as a hard failure).
#   2. insmod ./hello-3.ko -> kernel module name `hello_3` (not `hello-3`)
#      -> lsmod / modinfo / /sys/module/hello_3
#      -> dmesg new lines end with exact "Hello, world 3"
#      -> init reclamation proofs:
#         a) kallsyms: init_module, hello_3_init, hello3_start and hello3_data are GONE,
#            while cleanup_module, hello_3_exit, hello3_stop, hello3_log_info remain;
#         b) vmallocinfo: /sys/module/.../sections/{.init.text,.init.data} addresses lie
#            OUTSIDE live move_module vmalloc ranges, while .exit.text lies INSIDE one.
#   3. rmmod hello_3 -> assert module gone + dmesg new lines end with "Goodbye, world 3".
#      A trap cleans up the module on any failure so tests never leave it loaded.
#
# The VM belongs to the qemu-lkm-demo project (LKM_DEMO_ROOT). No host sudo needed.
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${LKM_DEMO_ROOT:-}" ]]; then
    d="$DIR"
    while [[ "$d" != "/" && ! -f "$d/start-vm.sh" ]]; do d="$(dirname "$d")"; done
    LKM_DEMO_ROOT="$d"
fi
SSH_CONFIG="${SSH_CONFIG:-$LKM_DEMO_ROOT/run/ssh_config}"
GUEST_DIR="${GUEST_DIR:-/home/ubuntu/lkmpg_hello3}"
MODULE="hello-3"       # .ko filename (has a hyphen, like lkmpg's hello-3.ko)
MOD_KNAME="hello_3"    # in-kernel module name ('-' converted to '_')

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

echo "=== 1. Building Zig hello-3 (zig -> host.c -> guest Kbuild -> $MODULE.ko) ==="
"$DIR/build.sh" --vm

echo "=== 2. Load / verify init-data reclamation & dmesg / unload in the guest ==="
"${SSH[@]}" "bash -s" <<REMOTE
set -euo pipefail
cd "$GUEST_DIR"

cleanup() { sudo rmmod $MOD_KNAME 2>/dev/null || true; }
trap cleanup EXIT
cleanup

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

echo "--- modinfo ---"
got_name=\$(modinfo -F name ./$MODULE.ko)
got_lic=\$(modinfo -F license ./$MODULE.ko)
echo "name=\$got_name license=\$got_lic vermagic=\$(modinfo -F vermagic ./$MODULE.ko)"
[[ "\$got_name" == "${MOD_KNAME}" ]] || { echo "FAIL: modinfo name is \$got_name" >&2; exit 1; }
[[ "\$got_lic" == "GPL" ]] || { echo "FAIL: license is \$got_lic" >&2; exit 1; }

echo "--- dmesg after insmod (only new lines) ---"
sudo dmesg | tail -n "+\$((base_init + 1))"
sudo dmesg | tail -n "+\$((base_init + 1))" | grep -qE 'Hello, world 3\$' || {
    echo "FAIL: no line ending with 'Hello, world 3' in new dmesg lines" >&2; exit 1;
}

echo "--- kallsyms check: init symbols reclaimed, core/exit symbols resident ---"
sudo awk '\$4 == "[${MOD_KNAME}]" {print \$2, \$3}' /proc/kallsyms | sort -k2
mod_syms=\$(sudo awk '\$4 == "[${MOD_KNAME}]" {print \$3}' /proc/kallsyms)
for sym in cleanup_module hello_3_exit hello3_stop hello3_log_info; do
    echo "\$mod_syms" | grep -qxF "\$sym" || { echo "FAIL: expected resident symbol \$sym missing from kallsyms" >&2; exit 1; }
done
for sym in init_module hello_3_init hello3_start; do
    if echo "\$mod_syms" | grep -qxF "\$sym"; then
        echo "FAIL: init-only symbol \$sym still present in kallsyms after insmod" >&2; exit 1
    fi
done
if echo "\$mod_syms" | grep -q "hello3_data"; then
    echo "FAIL: __initdata variable hello3_data still present in kallsyms after insmod" >&2; exit 1
fi
echo "OK: init_module/hello_3_init/hello3_start/hello3_data gone; exit & resident symbols alive."

echo "--- vmallocinfo check: .init.text/.init.data addresses outside live module allocations ---"
sudo python3 - <<'PY'
def sec_addr(name):
    with open(f"/sys/module/${MOD_KNAME}/sections/{name}") as f:
        return int(f.read().strip(), 16)

ranges = []
with open("/proc/vmallocinfo") as f:
    for line in f:
        if " move_module" in line:
            parts = line.split()
            lo_s, hi_s = parts[0].split("-")
            ranges.append((int(lo_s, 16), int(hi_s, 16), line.strip()))

def find_live(addr):
    for lo, hi, text in ranges:
        if lo <= addr < hi:
            return text
    return None

a_it = sec_addr(".init.text")
a_id = sec_addr(".init.data")
a_et = sec_addr(".exit.text")

print(f".init.text  (sysfs recorded): {a_it:#018x} -> live move_module range: {find_live(a_it)}")
print(f".init.data  (sysfs recorded): {a_id:#018x} -> live move_module range: {find_live(a_id)}")
print(f".exit.text  (sysfs recorded): {a_et:#018x} -> live move_module range: {find_live(a_et)}")

assert find_live(a_it) is None, f".init.text {a_it:#x} still inside a live module vmalloc allocation!"
assert find_live(a_id) is None, f".init.data {a_id:#x} still inside a live module vmalloc allocation!"
assert find_live(a_et) is not None, f".exit.text {a_et:#x} not found in any live module vmalloc allocation!"
print("OK: .init.text and .init.data pages have been freed; .exit.text is still in live core memory.")
PY

base_exit=\$(sudo dmesg | wc -l)
sudo rmmod ${MOD_KNAME}
trap - EXIT
echo "--- lsmod & /sys after rmmod ---"
if lsmod | grep -qE "^${MOD_KNAME}\\b" || [ -d /sys/module/${MOD_KNAME} ]; then
    echo "FAIL: ${MOD_KNAME} still present after rmmod" >&2; exit 1
fi
echo "unloaded cleanly (not in lsmod, /sys/module/${MOD_KNAME} removed)"
echo "--- dmesg after rmmod (only new lines) ---"
sudo dmesg | tail -n "+\$((base_exit + 1))"
sudo dmesg | tail -n "+\$((base_exit + 1))" | grep -qE 'Goodbye, world 3\$' || {
    echo "FAIL: no line ending with 'Goodbye, world 3' in new dmesg lines" >&2; exit 1;
}
REMOTE

echo ""
echo "ALL CHECKS PASSED: Zig hello-3 ($MODULE.ko -> ${MOD_KNAME}) loaded, printed formatted __initdata, reclaimed init code+data, and unloaded cleanly."

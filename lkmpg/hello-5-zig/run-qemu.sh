#!/usr/bin/env bash
# One-command end-to-end test of the Zig hello-5 module in the shared QEMU VM:
#   0. Ensure the VM is reachable and the guest has kernel headers + gcc + make.
#   1. ./build.sh --vm  (host Zig 0.17.1 emits host.c; guest Kbuild builds hello-5.ko;
#      MODPOST Section mismatch treated as a hard failure).
#   2. Upload and run a Python verifier INSIDE the guest (its stdin is /dev/null
#      and every subprocess uses stdin=DEVNULL unless input= is given explicitly,
#      so no command can ever swallow lines of the test script -- a real trap we
#      hit with `ssh ... bash -s` + interactive `su`/`sudo`).
#      The verifier checks:
#        - default load: exact 9 dmesg lines ("Hello, world 5" ... "got 0 arguments for myintarray.")
#        - module name hello_5 vs file hello-5.ko; modinfo name/license=parm/parmtype
#          (and empty author/description); taint == "OE" with no license-taint line
#        - init reclamation: kallsyms loses init_module/hello_5_init/hello5_start
#          while keeping hello_5_exit/cleanup_module/hello5_stop/hello5_log_info
#          AND all 6 parameter variables; vmallocinfo proves .init.text is outside
#          live move_module ranges while .exit.text, __param, .rodata, .data,
#          .bss, .text AND all 6 parameter variable addresses are INSIDE them
#        - sysfs parameter exposure & permissions: only myshort(0660), myint(0644),
#          mylong(0400) exist (mystring/myintarray perm=0000 have NO file);
#          root/nobody read & write matrix, mylong EACCES even for root writes,
#          sysfs invalid-value rejection, and fresh defaults after reload
#        - 7 parameter value cases: upstream's two examples from lkmpg.tex,
#          all-parameter override, partial array (unfilled slots stay 420),
#          repeated parameter (last wins), short boundaries, empty string, and
#          printf format-string text `mystring=%x%x%n` printed literally
#        - runtime negative parameter cases: myintarray=1,2,3 (too many elements),
#          mylong=hello (bad type), myshort=40000 / myshort=32768 / myint=2147483648
#          (ERANGE overflow) all fail insmod with no module left loaded; and the
#          counter-intuitive `foo=1` (unknown parameter) SUCCEEDS with dmesg
#          "hello_5: unknown parameter 'foo' ignored".
#   3. A trap on host & guest rmmod cleans up the module on any failure.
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
GUEST_DIR="${GUEST_DIR:-/home/ubuntu/lkmpg_hello5}"
MODULE="hello-5"       # .ko filename (has a hyphen, like lkmpg's hello-5.ko)
MOD_KNAME="hello_5"    # in-kernel module name ('-' converted to '_')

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

echo "=== 1. Building Zig hello-5 (zig -> host.c -> guest Kbuild -> $MODULE.ko) ==="
"$DIR/build.sh" --vm

echo "=== 2. Running guest runtime verifier (parameters, sysfs perms, modinfo, sections, negative cases) ==="
TMP_PY="$(mktemp /tmp/hello5_verify.XXXXXX.py)"
cleanup_host() { rm -f "$TMP_PY"; }
trap cleanup_host EXIT

cat > "$TMP_PY" <<'PYEOF'
#!/usr/bin/env python3
import os
import re
import stat
import subprocess
import sys

MODULE = os.environ.get("MODULE", "hello-5")
MOD_KNAME = os.environ.get("MOD_KNAME", "hello_5")
KO = f"./{MODULE}.ko"
SYS_MOD = f"/sys/module/{MOD_KNAME}"
SYS_PARAM = f"{SYS_MOD}/parameters"


def run(args, user=None, input_text=None):
    """Run a command with stdin=DEVNULL (or PIPE when input_text is given)."""
    cmd = list(args)
    if user == "root":
        cmd = ["sudo", "-n"] + cmd
    elif user is not None:
        cmd = ["sudo", "-n", "-u", user] + cmd
    kwargs = {"capture_output": True, "text": True}
    if input_text is not None:
        kwargs["input"] = input_text  # implies stdin=PIPE; do not pass stdin= too
    else:
        kwargs["stdin"] = subprocess.DEVNULL
    return subprocess.run(cmd, **kwargs)


def dmesg_lines():
    r = run(["dmesg", "-t"], user="root")
    assert r.returncode == 0, f"dmesg failed: {r.stderr}"
    out = r.stdout
    lines = out.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return lines


def is_loaded():
    return os.path.isdir(SYS_MOD)


def cleanup_module():
    if is_loaded():
        r = run(["rmmod", MOD_KNAME], user="root")
        assert r.returncode == 0, f"rmmod cleanup failed: {r.stderr}"


def assert_block_present(new_lines, expected, ctx):
    n = len(expected)
    for i in range(0, len(new_lines) - n + 1):
        if new_lines[i : i + n] == expected:
            print(f"[OK] {ctx}: exact {n}-line dmesg block matched")
            return
    print(f"FAIL: {ctx}: expected block not found verbatim:", file=sys.stderr)
    print("  expected:", file=sys.stderr)
    for line in expected:
        print(f"    |{line}|", file=sys.stderr)
    print("  got new dmesg lines:", file=sys.stderr)
    for line in new_lines:
        print(f"    |{line}|", file=sys.stderr)
    raise AssertionError(f"{ctx}: dmesg block mismatch")


def expected_init(ms, mi, ml, mstr, arr, argc):
    return [
        "Hello, world 5",
        "=============",
        f"myshort is a short integer: {ms}",
        f"myint is an integer: {mi}",
        f"mylong is a long integer: {ml}",
        f"mystring is a string: {mstr}",
        f"myintarray[0] = {arr[0]}",
        f"myintarray[1] = {arr[1]}",
        f"got {argc} arguments for myintarray.",
    ]


def insmod_ok(params, expected, label):
    cleanup_module()
    before = len(dmesg_lines())
    r = run(["insmod", KO, *params], user="root")
    assert r.returncode == 0, f"{label}: insmod failed rc={r.returncode} stderr={r.stderr!r}"
    after_all = dmesg_lines()
    new = after_all[before:]
    for line in new:
        assert "hello5: formatted line too long" not in line, f"{label}: buffer overflow warning: {line}"
    assert_block_present(new, expected, label)
    return new


def rmmod_ok(label):
    before = len(dmesg_lines())
    r = run(["rmmod", MOD_KNAME], user="root")
    assert r.returncode == 0, f"{label}: rmmod failed rc={r.returncode} stderr={r.stderr!r}"
    new = dmesg_lines()[before:]
    assert "Goodbye, world 5" in new, f"{label}: expected 'Goodbye, world 5' in new dmesg lines, got {new}"
    assert not is_loaded(), f"{label}: {SYS_MOD} still exists after rmmod"
    assert all(not l.startswith(MOD_KNAME + " ") for l in run(["lsmod"]).stdout.splitlines()), (
        f"{label}: {MOD_KNAME} still in lsmod"
    )
    print(f"[OK] {label}: rmmod clean, 'Goodbye, world 5' logged, lsmod & /sys clean")


def modinfo_field(field):
    r = run(["modinfo", "-F", field, KO])
    assert r.returncode == 0, f"modinfo -F {field} failed: {r.stderr}"
    return [l for l in r.stdout.split("\n") if l != ""]


def read_sysfs_param(name, user="root"):
    return run(["cat", f"{SYS_PARAM}/{name}"], user=user)


def tee_sysfs_param(name, text, user="root"):
    return run(["tee", f"{SYS_PARAM}/{name}"], user=user, input_text=text)


def main():
    cleanup_module()

    # ------------------------------------------------------------------
    print("=== [A] Default load: dmesg, modinfo, taint, kallsyms, vmallocinfo, sysfs ===")
    new = insmod_ok([], expected_init(1, 420, 9999, "blah", (420, 420), 0), "default insmod")

    assert is_loaded(), f"{SYS_MOD} missing"
    assert not os.path.exists(f"/sys/module/{MODULE}"), f"/sys/module/{MODULE} (hyphen) unexpectedly exists"
    lsmod_lines = [l for l in run(["lsmod"]).stdout.splitlines() if l.startswith(MOD_KNAME + " ")]
    print("lsmod:", lsmod_lines)
    assert lsmod_lines, f"{MOD_KNAME} missing from lsmod"
    assert not any(l.startswith(MODULE + " ") for l in run(["lsmod"]).stdout.splitlines())

    assert modinfo_field("name") == [MOD_KNAME], f"modinfo name: {modinfo_field('name')}"
    assert modinfo_field("license") == ["GPL"], f"modinfo license: {modinfo_field('license')}"
    assert modinfo_field("author") == [], f"modinfo author should be empty: {modinfo_field('author')}"
    assert modinfo_field("description") == [], f"modinfo description should be empty: {modinfo_field('description')}"

    exp_parm = sorted([
        "myshort:A short integer (short)",
        "myint:An integer (int)",
        "mylong:A long integer (long)",
        "mystring:A character string (charp)",
        "myintarray:An array of integers (array of int)",
    ])
    got_parm = modinfo_field("parm")
    print("modinfo -F parm:", got_parm)
    assert sorted(got_parm) == exp_parm, f"parm mismatch: {got_parm} vs {exp_parm}"

    exp_ptype = sorted([
        "myshort:short", "myint:int", "mylong:long",
        "mystring:charp", "myintarray:array of int",
    ])
    got_ptype = modinfo_field("parmtype")
    print("modinfo -F parmtype:", got_ptype)
    assert sorted(got_ptype) == exp_ptype, f"parmtype mismatch: {got_ptype} vs {exp_ptype}"
    print("[OK] modinfo name/license/parm/parmtype exact; author/description empty")

    taint = open(f"{SYS_MOD}/taint").read().strip()
    print(f"[OK] module taint = {taint!r}")
    assert taint == "OE", f"expected taint OE, got {taint!r}"
    assert not any(re.search(r"module license.*taints kernel", l, re.I) for l in new), (
        f"license taint line appeared: {new}"
    )

    # kallsyms: init gone, exit & params resident
    ks_out = run(["awk", f'$4 == "[{MOD_KNAME}]" {{print $1, $2, $3}}', "/proc/kallsyms"], user="root").stdout
    ks_entries = [l.split() for l in ks_out.splitlines() if l.strip()]
    ks_names = {e[2] for e in ks_entries}
    resident_syms = [
        "cleanup_module", "hello_5_exit", "hello5_stop", "hello5_log_info",
        "myshort", "myint", "mylong", "mystring", "myintarray", "arr_argc",
    ]
    gone_syms = ["init_module", "hello_5_init", "hello5_start"]
    for s in resident_syms:
        assert s in ks_names, f"expected resident symbol {s} missing from kallsyms"
    for s in gone_syms:
        assert s not in ks_names, f"init-only symbol {s} still present in kallsyms after insmod"
    io_writer_count = sum(1 for n in ks_names if n.startswith("Io_Writer"))
    print(f"[OK] kallsyms: init symbols {gone_syms} reclaimed; resident symbols + 6 param vars alive; "
          f"resident Io_Writer* symbol count = {io_writer_count}")

    # vmallocinfo + section addresses: .init.text freed; params & __param & exit live
    # Note: `sudo -n python3` resets the environment (sudoers env_reset), so do
    # not read os.environ["MOD_KNAME"] inside the sudo'd child; substitute it here.
    sec_py = r'''
import os
mod = "__MOD_KNAME__"
def sec_addr(name):
    with open(f"/sys/module/{mod}/sections/{name}") as f:
        return int(f.read().strip(), 16)
ranges = []
with open("/proc/vmallocinfo") as f:
    for line in f:
        if " move_module" in line:
            lo_s, hi_s = line.split()[0].split("-")
            ranges.append((int(lo_s, 16), int(hi_s, 16), line.strip()))
def live(a):
    for lo, hi, t in ranges:
        if lo <= a < hi:
            return t
    return None
addrs = {s: sec_addr(s) for s in (".init.text", ".exit.text", "__param", ".rodata", ".data", ".bss", ".text")}
for k, a in addrs.items():
    in_live = live(a) is not None
    print(f"  {k:12s} {a:#018x} live_move_module={in_live}")
assert live(addrs[".init.text"]) is None, ".init.text still in a live move_module allocation!"
for k in (".exit.text", "__param", ".rodata", ".data", ".bss", ".text"):
    assert live(addrs[k]) is not None, f"{k} should be resident in a live move_module allocation"
ks = os.popen(f"awk '$4 == \"[{mod}]\" {{print $1, $3}}' /proc/kallsyms").read()
vars_found = {}
for line in ks.splitlines():
    p = line.split()
    if len(p) == 2 and p[1] in ("myshort", "myint", "mylong", "mystring", "myintarray", "arr_argc"):
        vars_found[p[1]] = int(p[0], 16)
assert len(vars_found) == 6, f"expected 6 param var addresses in kallsyms, got {vars_found}"
for name, a in sorted(vars_found.items()):
    assert a != 0 and live(a) is not None, f"{name} address {a:#x} is NOT in live module memory!"
    print(f"  var {name:10s} {a:#018x} in live core memory")
print("  OK: .init.text freed; __param/.data/.bss/.rodata/.exit.text and all 6 param vars in live memory")
'''.replace("__MOD_KNAME__", MOD_KNAME)
    r = run(["python3", "-c", sec_py], user="root")
    print(r.stdout, end="")
    assert r.returncode == 0, f"vmallocinfo/section check failed:\n{r.stdout}\n{r.stderr}"

    for attr in ("coresize", "initsize", "refcnt", "initstate"):
        val = open(f"{SYS_MOD}/{attr}").read().strip()
        print(f"  sysfs {attr} = {val}")
        if attr == "initstate":
            assert val == "live"

    # sysfs parameter files & permission matrix
    files = sorted(os.listdir(SYS_PARAM))
    modes = {n: oct(stat.S_IMODE(os.stat(f"{SYS_PARAM}/{n}").st_mode)) for n in files}
    print("  parameters dir:", files, "modes:", modes)
    assert files == ["myint", "mylong", "myshort"], (
        f"expected only myint/mylong/myshort in sysfs (perm=0000 hides mystring & myintarray), got {files}"
    )
    assert modes == {"myint": "0o644", "mylong": "0o400", "myshort": "0o660"}, f"wrong modes: {modes}"

    for name, val in (("myshort", "1"), ("myint", "420"), ("mylong", "9999")):
        r = read_sysfs_param(name, user="root")
        assert r.returncode == 0 and r.stdout.strip() == val, f"root cat {name}: {r.stdout!r} {r.stderr!r}"

    r = read_sysfs_param("myint", user="nobody")
    assert r.returncode == 0 and r.stdout.strip() == "420", f"nobody should read 0644 myint: {r.stderr}"
    for name in ("myshort", "mylong"):
        r = read_sysfs_param(name, user="nobody")
        assert r.returncode != 0 and "Permission denied" in r.stderr, (
            f"nobody reading {name} should get EACCES, got rc={r.returncode} stderr={r.stderr!r}"
        )
    r = read_sysfs_param("myshort", user="ubuntu")
    assert r.returncode != 0 and "Permission denied" in r.stderr, (
        f"ubuntu (not in root group) reading 0660 myshort should get EACCES: {r.stderr!r}"
    )
    print("[OK] sysfs read matrix: root reads all 3; nobody reads myint only; ubuntu/nobody EACCES on myshort & mylong")

    # Write tests (on this load; afterwards we reload to show fresh defaults from disk)
    r = tee_sysfs_param("myint", "777\n", user="root")
    assert r.returncode == 0, f"root tee myint failed: {r.stderr}"
    assert read_sysfs_param("myint").stdout.strip() == "777"
    r = tee_sysfs_param("myshort", "77\n", user="root")
    assert r.returncode == 0, f"root tee myshort failed: {r.stderr}"
    assert read_sysfs_param("myshort").stdout.strip() == "77"

    r = tee_sysfs_param("myint", "888\n", user="nobody")
    assert r.returncode != 0 and "Permission denied" in r.stderr, f"nobody write myint should EACCES: {r.stderr!r}"
    r = tee_sysfs_param("myshort", "88\n", user="nobody")
    assert r.returncode != 0 and "Permission denied" in r.stderr, f"nobody write myshort should EACCES: {r.stderr!r}"

    # mylong perm = 0400 has NO write bit for anyone -> root also gets EACCES from VFS!
    r = tee_sysfs_param("mylong", "99\n", user="root")
    assert r.returncode != 0 and "Permission denied" in r.stderr, (
        f"root write 0400 mylong must fail EACCES, got rc={r.returncode} stderr={r.stderr!r}"
    )
    assert read_sysfs_param("mylong").stdout.strip() == "9999"

    # Invalid values via sysfs are rejected by param_set_* and leave old value intact
    r = tee_sysfs_param("myint", "notanum\n", user="root")
    assert r.returncode != 0, f"writing 'notanum' to myint must fail, rc={r.returncode}"
    assert read_sysfs_param("myint").stdout.strip() == "777"
    print(f"  invalid write stderr (myint='notanum'): {r.stderr.strip().splitlines()[-1] if r.stderr.strip() else '(see dmesg)'}")

    r = tee_sysfs_param("myshort", "40000\n", user="root")
    assert r.returncode != 0, f"writing 40000 to short myshort via sysfs must fail, rc={r.returncode}"
    assert read_sysfs_param("myshort").stdout.strip() == "77"
    print("[OK] sysfs write matrix: root writes myint/myshort; nobody EACCES; root tee 0400 mylong EACCES; bad values rejected")

    rmmod_ok("unload after sysfs writes")

    # Reload proves fresh defaults are re-initialized from disk, not carried over from sysfs writes
    insmod_ok([], expected_init(1, 420, 9999, "blah", (420, 420), 0), "reload after sysfs writes restores defaults")
    rmmod_ok("reload cleanup")

    # ------------------------------------------------------------------
    print("=== [B] Parameter value matrix (7 cases) ===")
    value_cases = [
        (
            "upstream ex.1: mystring=bebop myintarray=-1",
            ["mystring=bebop", "myintarray=-1"],
            expected_init(1, 420, 9999, "bebop", (-1, 420), 1),
        ),
        (
            "upstream ex.2: long mystring + myintarray=-1,-1",
            ["mystring=supercalifragilisticexpialidocious", "myintarray=-1,-1"],
            expected_init(1, 420, 9999, "supercalifragilisticexpialidocious", (-1, -1), 2),
        ),
        (
            "all five params overridden",
            ["myshort=-123", "myint=-420", "mylong=123456789012", "mystring=hello123", "myintarray=7,8"],
            expected_init(-123, -420, 123456789012, "hello123", (7, 8), 2),
        ),
        (
            "scalar subset only (string/array keep C initializers)",
            ["myshort=12", "myint=-5", "mylong=0"],
            expected_init(12, -5, 0, "blah", (420, 420), 0),
        ),
        (
            "repeated parameter (last wins) + short min/max boundaries",
            ["myint=7", "myint=8", "myshort=-32768", "myshort=32767", "mylong=-9223372036854775807"],
            expected_init(32767, 8, -9223372036854775807, "blah", (420, 420), 0),
        ),
        (
            "empty string mystring= (trailing space preserved)",
            ["mystring="],
            expected_init(1, 420, 9999, "", (420, 420), 0),
        ),
        (
            "format-string text mystring=%x%x%n printed literally",
            ["mystring=%x%x%n"],
            expected_init(1, 420, 9999, "%x%x%n", (420, 420), 0),
        ),
    ]
    for label, params, exp in value_cases:
        insmod_ok(params, exp, label)
        rmmod_ok(label)

    # 256-byte stack buffer boundary: "mystring is a string: " (22B) + content + "\n" + NUL = content + 24B.
    # So content <= 232 bytes fits exactly; >= 233 bytes hits NoSpaceLeft -> our catch logs the
    # explicit fallback line and hello5_start still returns 0 (insmod still succeeds).
    s232 = "a" * 232
    insmod_ok(["mystring=" + s232], expected_init(1, 420, 9999, s232, (420, 420), 0), "232-byte mystring fits 256B stack buffer exactly")
    rmmod_ok("232-byte mystring case")

    cleanup_module()
    before = len(dmesg_lines())
    r = run(["insmod", KO, "mystring=" + "b" * 233], user="root")
    assert r.returncode == 0, f"233-byte mystring overflow fallback must keep insmod rc=0, got {r.returncode}: {r.stderr}"
    new = dmesg_lines()[before:]
    exp_overflow = [
        "Hello, world 5",
        "=============",
        "myshort is a short integer: 1",
        "myint is an integer: 420",
        "mylong is a long integer: 9999",
        "hello5: formatted line too long for 256-byte stack buffer",
        "myintarray[0] = 420",
        "myintarray[1] = 420",
        "got 0 arguments for myintarray.",
    ]
    assert_block_present(new, exp_overflow, "233-byte mystring documented overflow fallback (insmod rc=0)")
    rmmod_ok("233-byte mystring overflow case")

    # ------------------------------------------------------------------
    print("=== [C] Runtime negative parameter tests (rejected loads & unknown param) ===")
    reject_cases = [
        ("array exceeds max=2: myintarray=1,2,3", ["myintarray=1,2,3"], "Invalid parameters", "can only take 2 arguments"),
        ("wrong type: mylong=hello", ["mylong=hello"], "Invalid parameters", "invalid for parameter `mylong'"),
        ("short overflow: myshort=40000", ["myshort=40000"], "Numerical result out of range", "invalid for parameter `myshort'"),
        ("short overflow: myshort=32768", ["myshort=32768"], "Numerical result out of range", "invalid for parameter `myshort'"),
        ("int overflow: myint=2147483648", ["myint=2147483648"], "Numerical result out of range", "invalid for parameter `myint'"),
    ]
    for label, params, exp_stderr_sub, exp_dmesg_sub in reject_cases:
        cleanup_module()
        before = len(dmesg_lines())
        r = run(["insmod", KO, *params], user="root")
        after = dmesg_lines()[before:]
        assert r.returncode != 0, f"{label}: insmod unexpectedly SUCCEEDED!"
        assert exp_stderr_sub in r.stderr, f"{label}: expected stderr containing {exp_stderr_sub!r}, got {r.stderr!r}"
        assert not is_loaded(), f"{label}: module is loaded after failed insmod!"
        assert any(exp_dmesg_sub in l for l in after), f"{label}: dmesg missing {exp_dmesg_sub!r}; new dmesg={after}"
        print(f"[OK] {label}: rc={r.returncode}, stderr={r.stderr.strip().splitlines()[-1]!r}, not loaded")

    # Unknown parameter `foo=1`: kernel logs a warning but IGNORES it and loads module!
    new = insmod_ok(["foo=1"], expected_init(1, 420, 9999, "blah", (420, 420), 0), "unknown parameter foo=1")
    assert any("hello_5: unknown parameter 'foo' ignored" in l for l in new), (
        f"expected unknown-parameter warning in dmesg, got {new}"
    )
    print("[OK] unknown parameter 'foo=1' IGNORED: insmod rc=0, warning in dmesg, defaults intact")
    rmmod_ok("unknown param case")

    assert not is_loaded()
    print("GUEST VERIFIER: ALL CHECKS PASSED")


if __name__ == "__main__":
    try:
        main()
    finally:
        cleanup_module()
PYEOF

# Upload via stdin, then execute from a file with stdin redirected from /dev/null.
"${SSH[@]}" "cat > '$GUEST_DIR/.hello5_verify.py'" < "$TMP_PY"
"${SSH[@]}" "cd '$GUEST_DIR' && MODULE='$MODULE' MOD_KNAME='$MOD_KNAME' python3 '$GUEST_DIR/.hello5_verify.py' </dev/null; rc=\$?; rm -f '$GUEST_DIR/.hello5_verify.py'; exit \$rc"

echo ""
echo "ALL CHECKS PASSED: Zig hello-5 ($MODULE.ko -> ${MOD_KNAME}) parameters, __param metadata, sysfs permissions, section reclamation, and negative cases verified."

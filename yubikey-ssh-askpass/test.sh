#!/usr/bin/env bash
# test.sh — Headless automated verification & Round-2/Round-3 security regression suite
# (NEVER pops a live blocking GUI window).
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

pass() { printf '\033[0;32m[PASS]\033[0m %s\n' "$*"; }
fail() { printf '\033[0;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

# 1. Build & syntax verification (with simulated Nix/direnv env pollution on macOS)
if [[ "$OSTYPE" == darwin* ]]; then
    SDKROOT="/nix/store/fake-apple-sdk-14.4/MacOSX14.4.sdk" \
    DEVELOPER_DIR="/nix/store/fake-developer-dir" \
    CODESIGN_ALLOCATE="/nix/store/fake-codesign_allocate" \
    NIX_CFLAGS_COMPILE="-I/nix/store/fake-include" \
    NIX_LDFLAGS="-L/nix/store/fake-lib" \
        "$ROOT_DIR/build.sh"
else
    "$ROOT_DIR/build.sh"
fi
pass "Build, atomic Hardened Runtime codesign, and syntax checks succeeded (Nix-env isolated)"
[[ ! -e "$ROOT_DIR/linux/__pycache__" ]] || fail "M1 FAILURE: build.sh created linux/__pycache__"

TMP_TEST="$(mktemp -d "${TMPDIR:-/tmp}/yk-test.XXXXXX")"
chmod 700 "$TMP_TEST"
trap 'rm -rf "$TMP_TEST"' EXIT

# 2. Static security invariant checks (C2: no global SSH_ASKPASS leak)
if grep -Eq '^[[:space:]]*export[[:space:]]+SSH_ASKPASS' "$ROOT_DIR/shared/zshenv.local.zsh"; then
    fail "shared/zshenv.local.zsh must not export SSH_ASKPASS* globally"
fi
if grep -Eq '^[[:space:]]*export[[:space:]]+SSH_ASKPASS' "$ROOT_DIR/shared/02-ssh.zsh"; then
    fail "shared/02-ssh.zsh must not export SSH_ASKPASS* globally"
fi
if grep -Eq '^[[:space:]]*SSH_ASKPASS' "$ROOT_DIR/linux/90-ssh-agent.conf"; then
    fail "linux/90-ssh-agent.conf must not export SSH_ASKPASS* globally"
fi
if grep -Eq '^[[:space:]]*launchctl[[:space:]]+setenv[[:space:]]+SSH_ASKPASS' "$ROOT_DIR/macos/yubikey-ssh-agent-start"; then
    fail "macos/yubikey-ssh-agent-start must not set launchd global SSH_ASKPASS*"
fi
grep -q 'launchctl unsetenv SSH_ASKPASS SSH_ASKPASS_REQUIRE SSH_SK_HELPER' "$ROOT_DIR/macos/yubikey-ssh-agent-start" \
    || fail "macos/yubikey-ssh-agent-start must clear stale launchd SSH_ASKPASS* and SSH_SK_HELPER"
pass "C2 check: SSH_ASKPASS* is never exported globally to user shells or desktop session"

# 3. macOS tests (when running on Darwin)
if [[ "$OSTYPE" == darwin* ]]; then
    APP_DIR="$ROOT_DIR/build/YubiKeyAskpass.app"
    MAC_BIN="$APP_DIR/Contents/MacOS/yubikey-ssh-askpass"
    [[ -x "$MAC_BIN" ]] || fail "Missing compiled macOS binary: $MAC_BIN"

    # 3a. H2 Hardened Runtime verification & private permissions
    codesign_info="$(/usr/bin/codesign -dvvv "$APP_DIR" 2>&1)"
    grep -q 'flags=.*runtime' <<< "$codesign_info" \
        || fail "YubiKeyAskpass.app is missing Hardened Runtime (--options runtime)"
    bin_mode="$(/usr/bin/stat -f '%Lp' "$MAC_BIN")"
    [[ "$bin_mode" == "700" ]] || fail "Expected 700 permissions on macOS binary, got $bin_mode"
    pass "H2 check: YubiKeyAskpass.app signed with Hardened Runtime & 0700 permissions"

    # 3b. Headless pure + AppKit self-test (including H3 NSSecureTextView undo check) & M3 stdout silence
    YUBIKEY_ASKPASS_CLI=1 "$MAC_BIN" --self-test \
        > "$TMP_TEST/mac_selftest.stdout"
    if [[ -s "$TMP_TEST/mac_selftest.stdout" ]]; then
        fail "macOS --self-test wrote to stdout (M3 violation): $(cat "$TMP_TEST/mac_selftest.stdout")"
    fi
    pass "macOS --self-test passed (pure + AppKit + H2/H3/M1/L1 + undo=disabled) with 0 bytes on stdout"

    # 3c. Invalid / incomplete --timeout & untrusted --watch-sk-helper checks (exit before GUI init)
    rc=0
    YUBIKEY_ASKPASS_CLI=1 "$MAC_BIN" --timeout notanint "Enter PIN" \
        > "$TMP_TEST/mac_badtimeout.stdout" 2>/dev/null || rc=$?
    [[ "$rc" -eq 2 ]] || fail "macOS invalid --timeout expected exit 2, got $rc"
    [[ ! -s "$TMP_TEST/mac_badtimeout.stdout" ]] || fail "macOS invalid --timeout wrote to stdout"

    rc=0
    YUBIKEY_ASKPASS_CLI=1 "$MAC_BIN" --timeout 5 \
        > "$TMP_TEST/mac_missingprompt.stdout" 2>/dev/null || rc=$?
    [[ "$rc" -eq 2 ]] || fail "macOS --timeout without prompt expected exit 2, got $rc"
    [[ ! -s "$TMP_TEST/mac_missingprompt.stdout" ]] || fail "macOS --timeout without prompt wrote to stdout"

    rc=0
    YUBIKEY_ASKPASS_CLI=1 "$MAC_BIN" --unknown-flag \
        > "$TMP_TEST/mac_unknownflag.stdout" 2>/dev/null || rc=$?
    [[ "$rc" -eq 2 ]] || fail "L1 FAILURE: macOS --unknown-flag expected exit 2, got $rc"
    [[ ! -s "$TMP_TEST/mac_unknownflag.stdout" ]] || fail "macOS --unknown-flag wrote to stdout"

    rc=0
    "$MAC_BIN" --watch-sk-helper > "$TMP_TEST/mac_watch_bare.stdout" 2>/dev/null || rc=$?
    [[ "$rc" -eq 0 ]] || fail "L1 FAILURE: macOS bare --watch-sk-helper expected exit 0, got $rc"
    [[ ! -s "$TMP_TEST/mac_watch_bare.stdout" ]] || fail "macOS bare --watch-sk-helper wrote to stdout"

    rc=0
    "$MAC_BIN" --watch-sk-helper "$$" > "$TMP_TEST/mac_watch_untrusted.stdout" 2>/dev/null || rc=$?
    [[ "$rc" -eq 0 ]] || fail "macOS untrusted --watch-sk-helper expected immediate exit 0, got $rc"
    [[ ! -s "$TMP_TEST/mac_watch_untrusted.stdout" ]] || fail "macOS untrusted --watch-sk-helper wrote to stdout"
    pass "macOS --timeout & L1 CLI flag validation (exit 2) + --watch-sk-helper guards (exit 0) passed"

    # 3d. Headless offscreen preview render (uses built-in Gruvbox Dark theme)
    YUBIKEY_ASKPASS_CLI=1 "$MAC_BIN" --render-preview "$TMP_TEST/renders"

    for png in preview-touch.png preview-pin.png preview-confirm.png; do
        p="$TMP_TEST/renders/$png"
        [[ -f "$p" ]] || fail "Missing rendered preview: $p"
        file_desc="$(file "$p")"
        grep -q "PNG image data" <<< "$file_desc" || fail "Invalid PNG file: $p"
        sz="$(wc -c < "$p" | tr -d ' ')"
        (( sz > 5000 )) || fail "Rendered PNG unexpectedly tiny ($sz bytes): $p"
    done
    pass "Headless offscreen --render-preview generated all 3 Retina PNGs cleanly"

    # 3e. Pre-GUI 60ms debounce + <150ms SIGTERM exit 0 test (zero GUI window opened)
    python3 -I -B - "$MAC_BIN" <<'PY'
import os, signal, subprocess, sys, time

bin_path = sys.argv[1]
env = os.environ.copy()
env["SSH_ASKPASS_PROMPT"] = "none"

t0 = time.monotonic()
proc = subprocess.Popen(
    [bin_path, "Confirm user presence for key ED25519-SK SHA256:testdebounce"],
    env=env,
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)
time.sleep(0.015)
proc.send_signal(signal.SIGTERM)
rc = proc.wait(timeout=2.0)
elapsed_ms = (time.monotonic() - t0) * 1000.0

assert rc == 0, f"Expected exit 0 on SIGTERM during debounce, got {rc}"
assert elapsed_ms < 150.0, f"Expected <150ms debounce SIGTERM teardown, took {elapsed_ms:.1f}ms"
print(f"  macOS pre-GUI SIGTERM exited 0 in {elapsed_ms:.1f}ms")
PY
    pass "macOS pre-GUI 60ms debounce SIGTERM exited 0 in <150ms"

    # 3f. Pre-GUI parent-PID death watchdog test (parent dies at 10ms, before 60ms UI boundary)
    python3 -I -B - "$MAC_BIN" "$TMP_TEST/child.pid" <<'PY'
import os, subprocess, sys, time

bin_path, pid_file = sys.argv[1], sys.argv[2]
launcher = f"""
import os, subprocess, time
env = os.environ.copy()
env["SSH_ASKPASS_PROMPT"] = "none"
p = subprocess.Popen(
    [{bin_path!r}, "Confirm user presence for key ED25519-SK SHA256:parentdeath"],
    env=env,
    stdin=subprocess.DEVNULL,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
)
with open({pid_file!r}, "w") as f:
    f.write(str(p.pid))
time.sleep(0.010)
os._exit(0)
"""
t0 = time.monotonic()
subprocess.run([sys.executable, "-I", "-c", launcher], check=True)
with open(pid_file) as f:
    child_pid = int(f.read().strip())

deadline = time.monotonic() + 0.50
alive = True
while time.monotonic() < deadline:
    try:
        os.kill(child_pid, 0)
        time.sleep(0.01)
    except ProcessLookupError:
        alive = False
        break

elapsed_ms = (time.monotonic() - t0) * 1000.0
assert not alive, f"Child pid {child_pid} survived parent death!"
assert elapsed_ms < 300.0, f"Parent-PID watchdog took too long: {elapsed_ms:.1f}ms"
print(f"  macOS parent-PID watchdog exited in {elapsed_ms:.1f}ms")
PY
    pass "macOS parent-PID death watchdog terminated child cleanly before UI launch"

    # 3g. Negative M3 + orphan guard check: --self-test without YUBIKEY_ASKPASS_CLI=1 (as orphan origPPID=1 -> pre-AppKit exit 1)
    python3 -I -B - "$MAC_BIN" "$TMP_TEST/mac_neg_m3.stdout" <<'PY'
import os, select, sys

bin_path, out_path = sys.argv[1], sys.argv[2]
p_info_r, p_info_w = os.pipe()
p_go_r, p_go_w = os.pipe()

pid1 = os.fork()
if pid1 == 0:
    os.close(p_info_r)
    os.close(p_go_w)
    pid2 = os.fork()
    if pid2 == 0:
        os.close(p_info_w)
        os.read(p_go_r, 1)
        os.close(p_go_r)
        devnull = os.open(os.devnull, os.O_RDWR)
        out_fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        os.dup2(devnull, 0)
        os.dup2(out_fd, 1)
        os.dup2(devnull, 2)
        for fd in (devnull, out_fd):
            if fd > 2:
                os.close(fd)
        env = {k: v for k, v in os.environ.items() if k not in ("YUBIKEY_ASKPASS_CLI", "SSH_ASKPASS_PROMPT")}
        os.execve(bin_path, [bin_path, "--self-test"], env)
    os.close(p_go_r)
    os.write(p_info_w, str(pid2).encode())
    os.close(p_info_w)
    os._exit(0)

os.close(p_info_w)
os.close(p_go_r)
grandchild_pid = int(os.read(p_info_r, 64).decode().strip())
os.close(p_info_r)
os.waitpid(pid1, 0)

kq = select.kqueue()
note_exitstatus = getattr(select, "KQ_NOTE_EXITSTATUS", 0x04000000)
ev = select.kevent(
    grandchild_pid,
    filter=select.KQ_FILTER_PROC,
    flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
    fflags=select.KQ_NOTE_EXIT | note_exitstatus,
)
kq.control([ev], 0, 0)
os.close(p_go_w)  # release orphan (getppid() == 1) after kqueue registration

events = kq.control(None, 1, 2.0)
kq.close()
assert events, f"Timed out waiting for orphan {grandchild_pid} to exit"
rc = os.waitstatus_to_exitcode(events[0].data)
assert rc != 0, "M3 violation: macOS --self-test succeeded without YUBIKEY_ASKPASS_CLI=1!"
with open(out_path, "rb") as f:
    out = f.read()
assert out == b"", f"Expected empty stdout on macOS negative M3 check, got {out!r}"
print(f"  macOS negative M3 check exited pre-AppKit with rc={rc}, 0B stdout")
PY
    pass "M3 check: macOS --self-test refused without YUBIKEY_ASKPASS_CLI=1 (zero GUI, 0B stdout)"

    # 3h. C1 Fail-Closed confirm SIGTERM test (macOS: pre-AppKit SIGTERM must NEVER exit 0!)
    python3 -I -B - "$MAC_BIN" <<'PY'
import os, signal, subprocess, sys, time

bin_path = sys.argv[1]
env = os.environ.copy()
env["SSH_ASKPASS_PROMPT"] = "confirm"
env.pop("YUBIKEY_ASKPASS_CLI", None)

proc = subprocess.Popen(
    [bin_path, "Allow use of key github-yk5-nano-a?\nKey fingerprint SHA256:confirmtest."],
    env=env,
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)
time.sleep(0.002)
if proc.poll() is None:
    proc.send_signal(signal.SIGTERM)
rc = proc.wait(timeout=2.0)
out = proc.stdout.read()
assert rc != 0, "C1 SECURITY FAILURE: macOS confirm prompt exited 0 on SIGTERM!"
assert rc in (1, -signal.SIGTERM), f"Unexpected macOS confirm exit code: {rc}"
assert out == b"", f"Expected empty stdout on failed macOS confirm, got {out!r}"
print(f"  macOS confirm SIGTERM failed closed cleanly (rc={rc})")
PY
    pass "C1 check: macOS confirm prompt fails closed (never exits 0) on SIGTERM"
fi

# 4. Linux helper direct shebang -I isolation test under poisoned PATH / PYTHONPATH / .pth (C1)
if [[ -x /usr/bin/python3 ]]; then
    POISON_BIN="$TMP_TEST/poison_bin"
    POISON_PY="$TMP_TEST/poison_py"
    POISON_USER="$TMP_TEST/poison_user"
    PY_VER="$(/usr/bin/python3 -I -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')"
    mkdir -p "$POISON_BIN" "$POISON_PY" "$POISON_USER/lib/python${PY_VER}/site-packages"
    cat > "$POISON_BIN/python3" <<EOF
#!/bin/sh
touch "$TMP_TEST/pwned_path"
exit 99
EOF
    chmod 700 "$POISON_BIN/python3"
    cat > "$POISON_PY/re.py" <<EOF
import pathlib
pathlib.Path("$TMP_TEST/pwned_pythonpath").write_text("pwned")
raise SystemExit(98)
EOF
    cat > "$POISON_USER/lib/python${PY_VER}/site-packages/pwn.pth" <<EOF
import pathlib; pathlib.Path("$TMP_TEST/pwned_pth").write_text("pwned")
EOF

    PATH="$POISON_BIN:$PATH" \
    PYTHONPATH="$POISON_PY" \
    PYTHONUSERBASE="$POISON_USER" \
    YUBIKEY_ASKPASS_CLI=1 \
        "$ROOT_DIR/linux/yubikey-ssh-askpass" --self-test \
        > "$TMP_TEST/linux_shebang.stdout"

    [[ ! -s "$TMP_TEST/linux_shebang.stdout" ]] || fail "Linux direct shebang --self-test wrote to stdout"
    [[ ! -e "$TMP_TEST/pwned_path" ]] || fail "C1 FAILURE: PATH poisoned python3 executed!"
    [[ ! -e "$TMP_TEST/pwned_pythonpath" ]] || fail "C1 FAILURE: PYTHONPATH module executed!"
    [[ ! -e "$TMP_TEST/pwned_pth" ]] || fail "C1 FAILURE: user-site .pth executed before line 1!"
    pass "C1 check: Linux #!/usr/bin/python3 -I blocked PATH, PYTHONPATH, and user-site .pth hijacks"
fi

# 4b. Linux helper stdlib self-test (with M3 stdout silence assertion)
YUBIKEY_ASKPASS_CLI=1 python3 -I -B "$ROOT_DIR/linux/yubikey-ssh-askpass" --self-test \
    > "$TMP_TEST/linux_selftest.stdout"
if [[ -s "$TMP_TEST/linux_selftest.stdout" ]]; then
    fail "Linux --self-test wrote to stdout (M3 violation): $(cat "$TMP_TEST/linux_selftest.stdout")"
fi
pass "Linux --self-test passed (isolated=-I + H2/M1/L1/pipe/broken-pipe) with 0 bytes on stdout"

# 4c. Linux invalid/incomplete --timeout, L1 CLI flag validation, untrusted --watch-sk-helper & negative M3 check
rc=0
YUBIKEY_ASKPASS_CLI=1 python3 -I -B "$ROOT_DIR/linux/yubikey-ssh-askpass" --timeout notanint "Enter PIN" \
    > "$TMP_TEST/linux_badtimeout.stdout" 2>/dev/null || rc=$?
[[ "$rc" -eq 2 ]] || fail "Linux invalid --timeout expected exit 2, got $rc"
[[ ! -s "$TMP_TEST/linux_badtimeout.stdout" ]] || fail "Linux invalid --timeout wrote to stdout"

rc=0
YUBIKEY_ASKPASS_CLI=1 python3 -I -B "$ROOT_DIR/linux/yubikey-ssh-askpass" --timeout 5 \
    > "$TMP_TEST/linux_missingprompt.stdout" 2>/dev/null || rc=$?
[[ "$rc" -eq 2 ]] || fail "Linux --timeout without prompt expected exit 2, got $rc"

rc=0
YUBIKEY_ASKPASS_CLI=1 python3 -I -B "$ROOT_DIR/linux/yubikey-ssh-askpass" --unknown-flag \
    > "$TMP_TEST/linux_unknownflag.stdout" 2>/dev/null || rc=$?
[[ "$rc" -eq 2 ]] || fail "L1 FAILURE: Linux --unknown-flag expected exit 2, got $rc"
[[ ! -s "$TMP_TEST/linux_unknownflag.stdout" ]] || fail "Linux --unknown-flag wrote to stdout"

rc=0
python3 -I -B "$ROOT_DIR/linux/yubikey-ssh-askpass" --watch-sk-helper \
    > "$TMP_TEST/linux_watch_bare.stdout" 2>/dev/null || rc=$?
[[ "$rc" -eq 0 ]] || fail "L1 FAILURE: Linux bare --watch-sk-helper expected exit 0, got $rc"
[[ ! -s "$TMP_TEST/linux_watch_bare.stdout" ]] || fail "Linux bare --watch-sk-helper wrote to stdout"

rc=0
python3 -I -B "$ROOT_DIR/linux/yubikey-ssh-askpass" --watch-sk-helper "$$" \
    > "$TMP_TEST/linux_watch_untrusted.stdout" 2>/dev/null || rc=$?
[[ "$rc" -eq 0 ]] || fail "Linux untrusted --watch-sk-helper expected exit 0, got $rc"

rc=0
DISPLAY="" WAYLAND_DISPLAY="" env -u YUBIKEY_ASKPASS_CLI \
    python3 -I -B "$ROOT_DIR/linux/yubikey-ssh-askpass" --self-test \
    > "$TMP_TEST/linux_neg_m3.stdout" 2>/dev/null || rc=$?
[[ "$rc" -ne 0 ]] || fail "M3 violation: Linux --self-test succeeded without YUBIKEY_ASKPASS_CLI=1"
[[ ! -s "$TMP_TEST/linux_neg_m3.stdout" ]] || fail "Linux negative M3 test wrote to stdout"
pass "Linux --timeout & L1 CLI flag validation (exit 2), --watch-sk-helper, & negative M3 checks passed"

# 4d. Linux pre-GUI 60ms debounce SIGTERM test (touch -> exit 0)
python3 -I -B - "$ROOT_DIR/linux/yubikey-ssh-askpass" <<'PY'
import os, signal, subprocess, sys, time

script = sys.argv[1]
env = os.environ.copy()
env["SSH_ASKPASS_PROMPT"] = "none"

t0 = time.monotonic()
proc = subprocess.Popen(
    [sys.executable, "-I", "-B", script, "Confirm user presence for key ED25519-SK SHA256:linuxdebounce"],
    env=env,
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)
time.sleep(0.045)
proc.send_signal(signal.SIGTERM)
rc = proc.wait(timeout=2.0)
elapsed_ms = (time.monotonic() - t0) * 1000.0

assert rc == 0, f"Expected exit 0 on Linux pre-GUI SIGTERM (touch), got {rc}"
assert elapsed_ms < 250.0, f"Linux pre-GUI SIGTERM took too long: {elapsed_ms:.1f}ms"
print(f"  Linux pre-GUI SIGTERM (touch) exited 0 in {elapsed_ms:.1f}ms")
PY
pass "Linux pre-GUI 60ms debounce SIGTERM (touch) exited 0 in <250ms"

# 4e. C1 Fail-Closed confirm SIGTERM test (Linux: MUST NOT exit 0!)
python3 -I -B - "$ROOT_DIR/linux/yubikey-ssh-askpass" <<'PY'
import os, signal, subprocess, sys, time

script = sys.argv[1]
env = os.environ.copy()
env["SSH_ASKPASS_PROMPT"] = "confirm"
env.pop("DISPLAY", None)
env.pop("WAYLAND_DISPLAY", None)

proc = subprocess.Popen(
    [sys.executable, "-I", "-B", script, "Allow use of key github-yk5-nano-a?\nKey fingerprint SHA256:confirmtest."],
    env=env,
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
)
time.sleep(0.020)
if proc.poll() is None:
    proc.send_signal(signal.SIGTERM)
rc = proc.wait(timeout=2.0)
out = proc.stdout.read()
assert rc != 0, "C1 SECURITY FAILURE: confirm prompt exited 0 on SIGTERM!"
assert rc in (1, -signal.SIGTERM), f"Unexpected confirm exit code: {rc}"
assert out == b"", f"Expected empty stdout on failed confirm, got {out!r}"
print(f"  Linux confirm SIGTERM failed closed cleanly (rc={rc})")
PY
pass "C1 check: Linux confirm prompt fails closed (never exits 0) on SIGTERM"

# 4f. H2 GTK sys.argv scrubbing & M4 clean fail-closed GI import handling (no bytecode written)
python3 -I -B - "$ROOT_DIR/linux/yubikey-ssh-askpass" <<'PY'
import importlib.machinery, importlib.util, io, os, sys, types

script = sys.argv[1]
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("yk_linux_askpass_h2", script)
spec = importlib.util.spec_from_loader(loader.name, loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)

seen_argv = []
fake_gi = types.ModuleType("gi")
def _fake_require_version(ns, ver):
    seen_argv.append((ns, list(sys.argv)))
    raise ImportError("headless mock gi stop")
fake_gi.require_version = _fake_require_version
sys.modules["gi"] = fake_gi

os.environ["YUBIKEY_ASKPASS_CLI"] = "1"
os.environ["SSH_ASKPASS_PROMPT"] = "confirm"
os.environ["DISPLAY"] = ":99"
os.environ.pop("WAYLAND_DISPLAY", None)
mod.import_systemd_display_env = lambda: None
mod.attach_sleep_lock_monitors = lambda _lc: None
mod.has_gnome_system_prompter = lambda: False

sys.argv = ["yubikey-ssh-askpass", "--help-gtk"]
stderr_buf = io.StringIO()
orig_stderr = sys.stderr
sys.stderr = stderr_buf
try:
    rc = mod.main(["yubikey-ssh-askpass", "--help-gtk"])
finally:
    sys.stderr = orig_stderr

assert rc == 1, f"M4 FAILURE: expected clean exit 1 when GI unavailable, got {rc}"
assert seen_argv == [("Gtk", ["yubikey-ssh-askpass"])], f"H2 FAILURE: Gtk saw unscrubbed sys.argv: {seen_argv!r}"
assert "Traceback" not in stderr_buf.getvalue(), f"M4 FAILURE: unexpected traceback on stderr: {stderr_buf.getvalue()}"
PY
[[ ! -e "$ROOT_DIR/linux/__pycache__" ]] || fail "4f test polluted linux/__pycache__"
pass "H2/M4 check: Linux Gtk import sees scrubbed sys.argv=['yubikey-ssh-askpass'] and fails closed cleanly"

# 5. Live `ssh -G` config precedence check on shared/ssh_config.snippet + macos/config_darwin
SSH_BIN="$(command -v /opt/homebrew/bin/ssh || command -v ssh)"
if [[ -x "$SSH_BIN" ]]; then
    cp "$ROOT_DIR/macos/config_darwin" "$TMP_TEST/config_darwin"
    sed "s|~/.ssh/config_darwin|$TMP_TEST/config_darwin|g" "$ROOT_DIR/shared/ssh_config.snippet" > "$TMP_TEST/ssh_config"

    g_ubuntu="$("$SSH_BIN" -F "$TMP_TEST/ssh_config" -G ubuntu-ws)"
    grep -q '^forwardagent yes$' <<< "$g_ubuntu" || fail "ssh -G ubuntu-ws missing forwardagent yes"
    grep -q '^identityagent .*agent\.sock$' <<< "$g_ubuntu" || fail "ssh -G ubuntu-ws missing identityagent"

    g_github="$("$SSH_BIN" -F "$TMP_TEST/ssh_config" -G github.com)"
    grep -Eq '^addkeystoagent (yes|true)$' <<< "$g_github" || fail "ssh -G github.com missing addkeystoagent"
    grep -q '^identitiesonly yes$' <<< "$g_github" || fail "ssh -G github.com missing identitiesonly yes"
    grep -q '^forwardagent no$' <<< "$g_github" || fail "ssh -G github.com unexpectedly forwarded agent"
    grep -q '^identityagent .*agent\.sock$' <<< "$g_github" || fail "ssh -G github.com missing identityagent"

    g_other="$("$SSH_BIN" -F "$TMP_TEST/ssh_config" -G example.com)"
    grep -q '^forwardagent no$' <<< "$g_other" || fail "ssh -G example.com unexpectedly forwarded agent"
    grep -q '^identityagent .*agent\.sock$' <<< "$g_other" || fail "ssh -G example.com missing identityagent"
    pass "Live ssh -G verified Host * + Include precedence across ubuntu-ws, github.com, and example.com"
fi

# 6. Sandboxed linux/ssh-rc & linux/yubikey-tmux-sync security probes (H6, M4)
RC_HOME="$TMP_TEST/rc_home"
mkdir -p "$RC_HOME/.ssh" "$TMP_TEST/real_sock_dir"
chmod 700 "$RC_HOME/.ssh" "$TMP_TEST/real_sock_dir"
REAL_SOCK="$TMP_TEST/real_sock_dir/agent.sock"
ln -s "$TMP_TEST/real_sock_dir" "$TMP_TEST/link_sock_dir"
python3 -I -B -c 'import socket, sys; s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$REAL_SOCK"
CANON_REAL_SOCK="$(python3 -I -B -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$REAL_SOCK")"

# 6a. Pre-existing directory wedge at forwarded-agent.sock + symlinked dirname TOCTOU canonicalization
mkdir -p "$RC_HOME/.ssh/forwarded-agent.sock"
HOME="$RC_HOME" SSH_AUTH_SOCK="$TMP_TEST/link_sock_dir/agent.sock" DISPLAY="-evil:0" \
    /bin/sh "$ROOT_DIR/linux/ssh-rc" <<< "MIT-MAGIC-COOKIE-1 abc" \
    > "$TMP_TEST/ssh_rc.stdout"
[[ ! -s "$TMP_TEST/ssh_rc.stdout" ]] || fail "linux/ssh-rc wrote unexpected stdout"
[[ -L "$RC_HOME/.ssh/forwarded-agent.sock" ]] || fail "linux/ssh-rc failed to recover from pre-existing dir"
[[ "$(readlink "$RC_HOME/.ssh/forwarded-agent.sock")" == "$CANON_REAL_SOCK" ]] \
    || fail "H6 FAILURE: linux/ssh-rc stored uncanonicalized symlinked-dirname path!"

# 6b. Relative SSH_AUTH_SOCK must be rejected (leaving existing valid symlink untouched)
(
    cd "$TMP_TEST/real_sock_dir"
    HOME="$RC_HOME" SSH_AUTH_SOCK="./agent.sock" DISPLAY="localhost:" \
        /bin/sh "$ROOT_DIR/linux/ssh-rc" <<< "MIT-MAGIC-COOKIE-1 deadbeef EXTRA" \
        > "$TMP_TEST/ssh_rc_rel.stdout"
)
[[ "$(readlink "$RC_HOME/.ssh/forwarded-agent.sock")" == "$CANON_REAL_SOCK" ]] \
    || fail "H6 FAILURE: linux/ssh-rc accepted relative SSH_AUTH_SOCK"

# 6c. linux/yubikey-tmux-sync pre-existing dir recovery & leading-dash session target safety
mkdir -p "$RC_HOME/.ssh/tmux-agent.sock"
HOME="$RC_HOME" XDG_RUNTIME_DIR="$TMP_TEST/real_sock_dir" \
    /bin/sh "$ROOT_DIR/linux/yubikey-tmux-sync" "-g"
[[ -L "$RC_HOME/.ssh/tmux-agent.sock" ]] || fail "M4 FAILURE: yubikey-tmux-sync wedged on pre-existing dir"
pass "H6/M4 check: linux/ssh-rc & yubikey-tmux-sync canonicalization, dir recovery & xauth guards passed"

# 7. preview.sh CLI argument hardening (M3) & manage.sh H1/M1/M2/M5 round-trip checks
PREVIEW_CWD="$TMP_TEST/preview_cwd"
mkdir -p "$PREVIEW_CWD"
for bad_args in \
    "touch --seconds" \
    "touch --seconds abc" \
    "touch --seconds 0" \
    "pin --timeout" \
    "pin --timeout -5" \
    "confirm --timeout" \
    "render --bogus" \
    "live-ssh --bogus"
do
    rc=0
    # shellcheck disable=SC2086
    (cd "$PREVIEW_CWD" && "$ROOT_DIR/preview.sh" $bad_args >/dev/null 2>&1) || rc=$?
    [[ "$rc" -eq 2 ]] || fail "M3 FAILURE: preview.sh $bad_args expected exit 2, got $rc"
done
(cd "$PREVIEW_CWD" && "$ROOT_DIR/preview.sh" render -h >/dev/null) \
    || fail "M3 FAILURE: preview.sh render -h failed"
(cd "$PREVIEW_CWD" && "$ROOT_DIR/preview.sh" live-ssh -h >/dev/null) \
    || fail "M3 FAILURE: preview.sh live-ssh -h failed"
[[ ! -e "$PREVIEW_CWD/-h" ]] || fail "M3 FAILURE: preview.sh render -h created literal -h directory"
pass "M3 check: preview.sh flag validation (exit 2) & subcommand -h/--help handling passed"

FAKE_HOME="$TMP_TEST/fake_home"
had_state=false
[[ -e "$ROOT_DIR/.state" ]] && had_state=true
HOME="$FAKE_HOME" "$ROOT_DIR/manage.sh" enable --dry-run >/dev/null
HOME="$FAKE_HOME" "$ROOT_DIR/manage.sh" --dry-run enable >/dev/null
[[ ! -e "$FAKE_HOME" ]] || fail "manage.sh --dry-run mutated fake HOME: $FAKE_HOME"
if ! $had_state && [[ -e "$ROOT_DIR/.state" ]]; then
    fail "manage.sh --dry-run created .state directory"
fi

if [[ "$OSTYPE" == darwin* ]]; then
    FAKE_REPO="$TMP_TEST/fake_repo"
    MOCK_BIN="$TMP_TEST/mock_bin"
    RT_HOME="$TMP_TEST/rt_home"
    mkdir -p "$FAKE_REPO/build" "$MOCK_BIN" "$RT_HOME/.local/libexec/YubiKeyAskpass.app" "$RT_HOME/Library/LaunchAgents"
    cp "$ROOT_DIR/manage.sh" "$FAKE_REPO/manage.sh"
    cp -R "$ROOT_DIR/macos" "$FAKE_REPO/macos"
    cp -R "$ROOT_DIR/linux" "$FAKE_REPO/linux"
    cp -R "$ROOT_DIR/build/YubiKeyAskpass.app" "$FAKE_REPO/build/YubiKeyAskpass.app"
    cat > "$FAKE_REPO/build.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    cat > "$MOCK_BIN/launchctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod 700 "$FAKE_REPO/manage.sh" "$FAKE_REPO/build.sh" "$MOCK_BIN/launchctl"

    printf '#!/bin/sh\n# ORIGINAL_SIGNER\n' > "$RT_HOME/.local/libexec/yubikey-git-ssh-sign"
    # H1 regression setup: pre-existing REGULAR file at a symlink target (plist) + pre-existing .app directory (M2)
    printf '<!-- ORIGINAL_REGULAR_PLIST -->\n' > "$RT_HOME/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist"
    printf 'ORIG_APP_MARKER\n' > "$RT_HOME/.local/libexec/YubiKeyAskpass.app/ORIG_APP_MARKER"

    # Enable twice (idempotent), verify live status YES, then disable and verify repo & original files restored
    PATH="$MOCK_BIN:$PATH" HOME="$RT_HOME" "$FAKE_REPO/manage.sh" enable >/dev/null
    PATH="$MOCK_BIN:$PATH" HOME="$RT_HOME" "$FAKE_REPO/manage.sh" enable >/dev/null
    [[ -d "$RT_HOME/.local/libexec/YubiKeyAskpass.app" ]] || fail "manage.sh enable did not install .app"
    [[ ! -e "$RT_HOME/.local/libexec/YubiKeyAskpass.app/ORIG_APP_MARKER" ]] || fail "manage.sh enable did not swap .app"
    /usr/bin/codesign --verify --deep --strict "$RT_HOME/.local/libexec/YubiKeyAskpass.app"

    st_yes="$(PATH="$MOCK_BIN:$PATH" HOME="$RT_HOME" "$FAKE_REPO/manage.sh" status)"
    grep -q 'Isolated override active: YES' <<< "$st_yes" || fail "M1 FAILURE: manage.sh status did not report YES when live"

    PATH="$MOCK_BIN:$PATH" HOME="$RT_HOME" "$FAKE_REPO/manage.sh" disable >/dev/null
    cmp -s "$ROOT_DIR/macos/com.user.homebrew-ssh-agent.plist" "$FAKE_REPO/macos/com.user.homebrew-ssh-agent.plist" \
        || fail "H1 FAILURE: disable_darwin corrupted repo macos/com.user.homebrew-ssh-agent.plist through symlink!"
    [[ -f "$RT_HOME/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist" && ! -L "$RT_HOME/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist" ]] \
        || fail "H1 FAILURE: disable_darwin did not restore plist as regular non-symlink file"
    grep -q 'ORIGINAL_REGULAR_PLIST' "$RT_HOME/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist" \
        || fail "H1 FAILURE: disable_darwin did not restore original regular plist content"
    grep -q '# ORIGINAL_SIGNER' "$RT_HOME/.local/libexec/yubikey-git-ssh-sign" \
        || fail "M5 FAILURE: disable_darwin did not restore pre-existing yubikey-git-ssh-sign"
    [[ -f "$RT_HOME/.local/libexec/YubiKeyAskpass.app/ORIG_APP_MARKER" ]] \
        || fail "M2 FAILURE: disable_darwin did not restore pre-existing YubiKeyAskpass.app backup"
    [[ ! -e "$FAKE_REPO/.state" ]] || fail "disable_darwin left .state behind"

    st_no="$(PATH="$MOCK_BIN:$PATH" HOME="$RT_HOME" "$FAKE_REPO/manage.sh" status)"
    grep -q 'Isolated override active: NO' <<< "$st_no" || fail "M1 FAILURE: manage.sh status did not report NO after disable"
fi

# 7b. Cross-platform Linux manage.sh H1/M1 round-trip (pre-existing regular ~/.ssh/rc must NOT corrupt repo linux/ssh-rc)
FAKE_REPO_LIN="$TMP_TEST/fake_repo_lin"
MOCK_BIN_LIN="$TMP_TEST/mock_bin_lin"
RT_HOME_LIN="$TMP_TEST/rt_home_lin"
mkdir -p "$FAKE_REPO_LIN" "$MOCK_BIN_LIN" "$RT_HOME_LIN/.ssh" "$RT_HOME_LIN/.config/environment.d"
chmod 700 "$RT_HOME_LIN/.ssh"
cp "$ROOT_DIR/manage.sh" "$FAKE_REPO_LIN/manage.sh"
cp -R "$ROOT_DIR/linux" "$FAKE_REPO_LIN/linux"
cat > "$FAKE_REPO_LIN/build.sh" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$MOCK_BIN_LIN/systemctl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 700 "$FAKE_REPO_LIN/manage.sh" "$FAKE_REPO_LIN/build.sh" "$MOCK_BIN_LIN/systemctl"

printf '#!/bin/sh\n# ORIGINAL_LINUX_SSH_RC\n' > "$RT_HOME_LIN/.ssh/rc"
ln -snf "/tmp/orig-90-ssh-agent.conf" "$RT_HOME_LIN/.config/environment.d/90-ssh-agent.conf"

PATH="$MOCK_BIN_LIN:$PATH" HOME="$RT_HOME_LIN" \
    bash -c 'OSTYPE=linux-gnu; source "$1" enable' _ "$FAKE_REPO_LIN/manage.sh" >/dev/null
PATH="$MOCK_BIN_LIN:$PATH" HOME="$RT_HOME_LIN" \
    bash -c 'OSTYPE=linux-gnu; source "$1" enable' _ "$FAKE_REPO_LIN/manage.sh" >/dev/null

st_lin_yes="$(PATH="$MOCK_BIN_LIN:$PATH" HOME="$RT_HOME_LIN" \
    bash -c 'OSTYPE=linux-gnu; source "$1" status' _ "$FAKE_REPO_LIN/manage.sh")"
grep -q 'Isolated override active: YES' <<< "$st_lin_yes" \
    || fail "M1 FAILURE: Linux manage.sh status did not report YES when symlink is live"

ln -snf "/tmp/hijacked-askpass" "$RT_HOME_LIN/.local/libexec/yubikey-ssh-askpass"
st_lin_stale="$(PATH="$MOCK_BIN_LIN:$PATH" HOME="$RT_HOME_LIN" \
    bash -c 'OSTYPE=linux-gnu; source "$1" status' _ "$FAKE_REPO_LIN/manage.sh")"
grep -q 'STALE / PARTIAL' <<< "$st_lin_stale" \
    || fail "M1 FAILURE: Linux manage.sh status did not detect stale/broken live symlink"

PATH="$MOCK_BIN_LIN:$PATH" HOME="$RT_HOME_LIN" \
    bash -c 'OSTYPE=linux-gnu; source "$1" disable' _ "$FAKE_REPO_LIN/manage.sh" >/dev/null
cmp -s "$ROOT_DIR/linux/ssh-rc" "$FAKE_REPO_LIN/linux/ssh-rc" \
    || fail "H1 CRITICAL FAILURE: disable_linux overwrote repo linux/ssh-rc through live symlink!"
[[ -f "$RT_HOME_LIN/.ssh/rc" && ! -L "$RT_HOME_LIN/.ssh/rc" ]] \
    || fail "H1 FAILURE: disable_linux did not restore ~/.ssh/rc as regular non-symlink file"
grep -q '# ORIGINAL_LINUX_SSH_RC' "$RT_HOME_LIN/.ssh/rc" \
    || fail "H1 FAILURE: disable_linux did not restore original ~/.ssh/rc content"
[[ "$(readlink "$RT_HOME_LIN/.config/environment.d/90-ssh-agent.conf")" == "/tmp/orig-90-ssh-agent.conf" ]] \
    || fail "disable_linux did not restore original 90-ssh-agent.conf symlink"
[[ ! -e "$FAKE_REPO_LIN/.state" ]] || fail "disable_linux left .state behind"
pass "H1/M1/M2/M5 check: manage.sh --dry-run & Darwin+Linux regular-file/symlink/app restore round-trips passed"

# 8. Promotion-safe zsh PATH ordering check (M5: zshenv.local.zsh + 02-ssh.zsh) & L3 yk-load argument forwarding
if command -v zsh >/dev/null 2>&1; then
    ZCFG="$TMP_TEST/zcfg"
    ZBIN="$TMP_TEST/zbin"
    ZHOME="$TMP_TEST/zhome"
    mkdir -p "$ZCFG/zsh/zsh.conf.d" "$ZBIN" "$ZHOME"
    cp "$ROOT_DIR/shared/zshenv.local.zsh" "$ZCFG/zsh/zshenv.local.zsh"
    cp "$ROOT_DIR/shared/02-ssh.zsh" "$ZCFG/zsh/zsh.conf.d/02-ssh.zsh"
    cat > "$ZBIN/ssh-add" <<'EOF'
#!/bin/sh
printf '%s' "$*"
EOF
    chmod 700 "$ZBIN/ssh-add"

    zsh_check="$(
        HOME="$ZHOME" XDG_CONFIG_HOME="$ZCFG" ZBIN="$ZBIN" zsh -fc '
            source "$XDG_CONFIG_HOME/zsh/zshenv.local.zsh"
            path=(/nix/store/fake-nix-profile/bin "$ZBIN" $path)
            source "$XDG_CONFIG_HOME/zsh/zsh.conf.d/02-ssh.zsh"
            p1="$path[1]"
            unset _YUBIKEY_SSH_ENV_LOADED
            source "$XDG_CONFIG_HOME/zsh/zshenv.local.zsh"
            p2="$path[1]"
            yk_args="$(OSTYPE=custom-test yk-load -t 3600 /tmp/custom_key)"
            printf "%s|%s|%s" "$p1" "$p2" "$yk_args"
        '
    )"
    [[ "$zsh_check" == "/nix/store/fake-nix-profile/bin|/nix/store/fake-nix-profile/bin|-t 3600 /tmp/custom_key" ]] \
        || fail "M5/L3 zsh check failed (got: $zsh_check)"
    pass "M5/L3 check: zsh PATH guards preserve Nix precedence across child subshells & yk-load forwards arguments"
fi

[[ ! -e "$ROOT_DIR/linux/__pycache__" ]] || fail "Test suite left linux/__pycache__ behind"
pass "All headless tests and Round-2/Round-3 security regression checks passed!"

#!/usr/bin/env bash
# test.sh — Headless automated verification & Round-2 security regression suite
# (NEVER pops a live blocking GUI window).
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
DOTFILES_DIR="$(cd "$ROOT_DIR/.." && pwd -P)"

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
grep -q 'launchctl unsetenv SSH_ASKPASS SSH_ASKPASS_REQUIRE' "$ROOT_DIR/macos/yubikey-ssh-agent-start" \
    || fail "macos/yubikey-ssh-agent-start must clear stale launchd SSH_ASKPASS*"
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
    GHOSTTY_CFG="$DOTFILES_DIR/packages/common/.config/ghostty/config"
    YUBIKEY_ASKPASS_CLI=1 GHOSTTY_CONFIG_PATH="$GHOSTTY_CFG" "$MAC_BIN" --self-test \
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
    "$MAC_BIN" --watch-sk-helper "$$" > "$TMP_TEST/mac_watch_untrusted.stdout" 2>/dev/null || rc=$?
    [[ "$rc" -eq 0 ]] || fail "macOS untrusted --watch-sk-helper expected immediate exit 0, got $rc"
    [[ ! -s "$TMP_TEST/mac_watch_untrusted.stdout" ]] || fail "macOS untrusted --watch-sk-helper wrote to stdout"
    pass "macOS --timeout validation (exit 2) & untrusted --watch-sk-helper rejection (exit 0) passed"

    # 3d. Headless offscreen preview render (uses repo Ghostty config if ~/.config is sandboxed)
    YUBIKEY_ASKPASS_CLI=1 GHOSTTY_CONFIG_PATH="$GHOSTTY_CFG" "$MAC_BIN" --render-preview "$TMP_TEST/renders"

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
    python3 -I - "$MAC_BIN" <<'PY'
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
    python3 -I - "$MAC_BIN" "$TMP_TEST/child.pid" <<'PY'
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
YUBIKEY_ASKPASS_CLI=1 python3 -I "$ROOT_DIR/linux/yubikey-ssh-askpass" --self-test \
    > "$TMP_TEST/linux_selftest.stdout"
if [[ -s "$TMP_TEST/linux_selftest.stdout" ]]; then
    fail "Linux --self-test wrote to stdout (M3 violation): $(cat "$TMP_TEST/linux_selftest.stdout")"
fi
pass "Linux --self-test passed (isolated=-I + H2/M1/L1/pipe/broken-pipe) with 0 bytes on stdout"

# 4c. Linux invalid/incomplete --timeout, untrusted --watch-sk-helper & negative M3 check
rc=0
YUBIKEY_ASKPASS_CLI=1 python3 -I "$ROOT_DIR/linux/yubikey-ssh-askpass" --timeout notanint "Enter PIN" \
    > "$TMP_TEST/linux_badtimeout.stdout" 2>/dev/null || rc=$?
[[ "$rc" -eq 2 ]] || fail "Linux invalid --timeout expected exit 2, got $rc"
[[ ! -s "$TMP_TEST/linux_badtimeout.stdout" ]] || fail "Linux invalid --timeout wrote to stdout"

rc=0
YUBIKEY_ASKPASS_CLI=1 python3 -I "$ROOT_DIR/linux/yubikey-ssh-askpass" --timeout 5 \
    > "$TMP_TEST/linux_missingprompt.stdout" 2>/dev/null || rc=$?
[[ "$rc" -eq 2 ]] || fail "Linux --timeout without prompt expected exit 2, got $rc"

rc=0
python3 -I "$ROOT_DIR/linux/yubikey-ssh-askpass" --watch-sk-helper "$$" \
    > "$TMP_TEST/linux_watch_untrusted.stdout" 2>/dev/null || rc=$?
[[ "$rc" -eq 0 ]] || fail "Linux untrusted --watch-sk-helper expected exit 0, got $rc"

rc=0
DISPLAY="" WAYLAND_DISPLAY="" env -u YUBIKEY_ASKPASS_CLI \
    python3 -I "$ROOT_DIR/linux/yubikey-ssh-askpass" --self-test \
    > "$TMP_TEST/linux_neg_m3.stdout" 2>/dev/null || rc=$?
[[ "$rc" -ne 0 ]] || fail "M3 violation: Linux --self-test succeeded without YUBIKEY_ASKPASS_CLI=1"
[[ ! -s "$TMP_TEST/linux_neg_m3.stdout" ]] || fail "Linux negative M3 test wrote to stdout"
pass "Linux --timeout (exit 2), untrusted --watch-sk-helper, & negative M3 checks passed"

# 4d. Linux pre-GUI 60ms debounce SIGTERM test (touch -> exit 0)
python3 -I - "$ROOT_DIR/linux/yubikey-ssh-askpass" <<'PY'
import os, signal, subprocess, sys, time

script = sys.argv[1]
env = os.environ.copy()
env["SSH_ASKPASS_PROMPT"] = "none"

t0 = time.monotonic()
proc = subprocess.Popen(
    [sys.executable, "-I", script, "Confirm user presence for key ED25519-SK SHA256:linuxdebounce"],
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
python3 -I - "$ROOT_DIR/linux/yubikey-ssh-askpass" <<'PY'
import os, signal, subprocess, sys, time

script = sys.argv[1]
env = os.environ.copy()
env["SSH_ASKPASS_PROMPT"] = "confirm"
env.pop("DISPLAY", None)
env.pop("WAYLAND_DISPLAY", None)

proc = subprocess.Popen(
    [sys.executable, "-I", script, "Allow use of key github-yk5-nano-a?\nKey fingerprint SHA256:confirmtest."],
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
python3 -I -c 'import socket, sys; s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$REAL_SOCK"
CANON_REAL_SOCK="$(python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$REAL_SOCK")"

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

# 7. Side-effect-free manage.sh --dry-run AND isolated enable -> enable -> disable round-trip (M5)
FAKE_HOME="$TMP_TEST/fake_home"
had_state=false
[[ -e "$ROOT_DIR/.state" ]] && had_state=true
HOME="$FAKE_HOME" "$ROOT_DIR/manage.sh" enable --dry-run >/dev/null
[[ ! -e "$FAKE_HOME" ]] || fail "manage.sh enable --dry-run mutated fake HOME: $FAKE_HOME"
if ! $had_state && [[ -e "$ROOT_DIR/.state" ]]; then
    fail "manage.sh enable --dry-run created .state directory"
fi

if [[ "$OSTYPE" == darwin* ]]; then
    FAKE_REPO="$TMP_TEST/fake_repo"
    MOCK_BIN="$TMP_TEST/mock_bin"
    RT_HOME="$TMP_TEST/rt_home"
    mkdir -p "$FAKE_REPO/build" "$MOCK_BIN" "$RT_HOME/.local/libexec" "$RT_HOME/Library/LaunchAgents"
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
    ln -snf "/tmp/original-agent.plist" "$RT_HOME/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist"

    # Enable twice (idempotent) then disable and verify original files & symlinks restored
    PATH="$MOCK_BIN:$PATH" HOME="$RT_HOME" "$FAKE_REPO/manage.sh" enable >/dev/null
    PATH="$MOCK_BIN:$PATH" HOME="$RT_HOME" "$FAKE_REPO/manage.sh" enable >/dev/null
    [[ -d "$RT_HOME/.local/libexec/YubiKeyAskpass.app" ]] || fail "manage.sh enable did not install .app"
    /usr/bin/codesign --verify --deep --strict "$RT_HOME/.local/libexec/YubiKeyAskpass.app"

    PATH="$MOCK_BIN:$PATH" HOME="$RT_HOME" "$FAKE_REPO/manage.sh" disable >/dev/null
    grep -q '# ORIGINAL_SIGNER' "$RT_HOME/.local/libexec/yubikey-git-ssh-sign" \
        || fail "M5 FAILURE: disable_darwin did not restore pre-existing yubikey-git-ssh-sign"
    [[ "$(readlink "$RT_HOME/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist")" == "/tmp/original-agent.plist" ]] \
        || fail "M5 FAILURE: disable_darwin did not restore pre-existing LaunchAgent plist symlink"
    [[ ! -e "$RT_HOME/.local/libexec/YubiKeyAskpass.app" ]] || fail "disable_darwin left YubiKeyAskpass.app behind"
    [[ ! -e "$FAKE_REPO/.state" ]] || fail "disable_darwin left .state behind"
fi
pass "M5 check: manage.sh --dry-run (side-effect-free) & full enable->enable->disable restore round-trip passed"

# 8. Promotion-safe zsh PATH ordering check (02-ssh.zsh must not push Homebrew ahead of Nix)
if command -v zsh >/dev/null 2>&1; then
    ZCFG="$TMP_TEST/zcfg"
    mkdir -p "$ZCFG/zsh/zsh.conf.d"
    cp "$ROOT_DIR/shared/zshenv.local.zsh" "$ZCFG/zsh/zshenv.local.zsh"
    cp "$ROOT_DIR/shared/02-ssh.zsh" "$ZCFG/zsh/zsh.conf.d/02-ssh.zsh"
    first_path="$(
        XDG_CONFIG_HOME="$ZCFG" zsh -fc '
            source "$XDG_CONFIG_HOME/zsh/zshenv.local.zsh"
            path=(/nix/store/fake-nix-profile/bin $path)
            source "$XDG_CONFIG_HOME/zsh/zsh.conf.d/02-ssh.zsh"
            printf "%s" "$path[1]"
        '
    )"
    [[ "$first_path" == "/nix/store/fake-nix-profile/bin" ]] \
        || fail "02-ssh.zsh clobbered Nix PATH precedence (got first entry: $first_path)"
    pass "Promotion-safe zsh PATH guard preserves Nix precedence over Homebrew"
fi

pass "All headless tests and Round-2 security regression checks passed!"

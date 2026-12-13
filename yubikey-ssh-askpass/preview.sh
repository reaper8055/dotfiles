#!/usr/bin/env bash
# preview.sh — Safe interactive preview & isolated live YubiKey test harness.
# Does NOT modify your dotfiles, ~/.ssh, or live launchd/systemd ssh-agent.
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
DOTFILES_DIR="$(cd "$ROOT_DIR/.." && pwd -P)"
SAMPLE_FP="SHA256:DzP8vl1HKuFfr3VBk373vgrxWEq91fq7vtXJEA0POD5"

# Top-level globals so EXIT/INT/TERM traps stay bound under `set -u` after functions return
PREVIEW_TMP_DIR=""
PREVIEW_AGENT_PID=""
PREVIEW_TOUCH_CHILD=""
PREVIEW_TOUCH_TIMER=""

cleanup_live_ssh() {
    if [[ -n "${PREVIEW_AGENT_PID:-}" ]]; then
        kill -TERM "$PREVIEW_AGENT_PID" 2>/dev/null || true
        PREVIEW_AGENT_PID=""
    fi
    if [[ -n "${PREVIEW_TMP_DIR:-}" && -d "$PREVIEW_TMP_DIR" ]]; then
        rm -rf "$PREVIEW_TMP_DIR"
        PREVIEW_TMP_DIR=""
    fi
}

cleanup_touch() {
    if [[ -n "${PREVIEW_TOUCH_TIMER:-}" ]]; then
        kill -TERM "$PREVIEW_TOUCH_TIMER" 2>/dev/null || true
        PREVIEW_TOUCH_TIMER=""
    fi
    if [[ -n "${PREVIEW_TOUCH_CHILD:-}" ]]; then
        kill -TERM "$PREVIEW_TOUCH_CHILD" 2>/dev/null || true
        PREVIEW_TOUCH_CHILD=""
    fi
}

usage() {
    cat <<EOF
preview.sh — Preview the isolated YubiKey SSH system-modal prompts safely

USAGE
    ./yubikey-ssh-askpass/preview.sh <mode> [options]

MODES
    touch [--seconds N | --wait]
        Open the live blocking Touch-only modal (SSH_ASKPASS_PROMPT=none).
        By default auto-dismisses via SIGTERM after 4s to simulate YubiKey touch.
        Pass --wait to keep it open until Esc (or 35s watchdog).

    pin [--timeout N]
        Open the live blocking PIN/Passphrase modal (default timeout: 20s).
        Any typed input is piped straight to wc -c and discarded — never stored or echoed.

    confirm [--timeout N]
        Open the live blocking Allow/Deny confirmation modal (SSH_ASKPASS_PROMPT=confirm).

    live-ssh
        Start an EPHEMERAL isolated ssh-agent in a private temp dir
        (leaving your live ~/.ssh/agent.sock untouched) and sign a harmless test buffer
        with your real YubiKey so you can test physical touch -> instant auto-dismiss.

    render [output_dir]
        Headlessly render preview-touch.png, preview-pin.png, and preview-confirm.png
        (macOS only; no focus steal, no shields, no Secure Event Input).
EOF
}

resolve_askpass_bin() {
    if [[ "$OSTYPE" == darwin* ]]; then
        local bin="$ROOT_DIR/build/YubiKeyAskpass.app/Contents/MacOS/yubikey-ssh-askpass"
        if [[ ! -x "$bin" ]]; then
            "$ROOT_DIR/build.sh"
        fi
        printf '%s\n' "$bin"
    else
        printf '%s\n' "$ROOT_DIR/linux/yubikey-ssh-askpass"
    fi
}

cmd_touch() {
    local seconds=4
    local wait_mode=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --seconds)
                if [[ $# -lt 2 || ! "$2" =~ ^[1-9][0-9]*$ ]]; then
                    echo "Invalid or missing positive integer for --seconds" >&2
                    exit 2
                fi
                seconds="$2"
                shift 2
                ;;
            --wait)    wait_mode=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) echo "Unknown option: $1" >&2; exit 2 ;;
        esac
    done

    local bin
    bin="$(resolve_askpass_bin)"

    if $wait_mode; then
        printf 'Launching live Touch modal (press Esc to cancel; 35s hard watchdog)...\n'
        local rc=0
        YUBIKEY_ASKPASS_CLI=1 SSH_ASKPASS_PROMPT=none "$bin" \
            "Confirm user presence for key ED25519-SK $SAMPLE_FP" || rc=$?
        printf 'Touch modal exited (status %d).\n' "$rc"
    else
        printf 'Launching live Touch modal (auto-dismissing via SIGTERM in %ss; press Esc anytime)...\n' "$seconds"
        trap cleanup_touch INT TERM EXIT
        YUBIKEY_ASKPASS_CLI=1 SSH_ASKPASS_PROMPT=none "$bin" \
            "Confirm user presence for key ED25519-SK $SAMPLE_FP" &
        PREVIEW_TOUCH_CHILD=$!
        (
            sleep "$seconds" &
            sp=$!
            trap 'kill "$sp" 2>/dev/null || true; exit 0' TERM INT
            wait "$sp" 2>/dev/null || true
            kill -TERM "$PREVIEW_TOUCH_CHILD" 2>/dev/null || true
        ) &
        PREVIEW_TOUCH_TIMER=$!
        local rc=0
        wait "$PREVIEW_TOUCH_CHILD" || rc=$?
        PREVIEW_TOUCH_CHILD=""
        kill -TERM "$PREVIEW_TOUCH_TIMER" 2>/dev/null || true
        wait "$PREVIEW_TOUCH_TIMER" 2>/dev/null || true
        PREVIEW_TOUCH_TIMER=""
        trap - INT TERM EXIT
        if [[ "$rc" -eq 0 ]]; then
            printf 'Touch modal auto-dismissed cleanly on SIGTERM (exit 0).\n'
        else
            printf 'Touch modal cancelled by user (exit %d).\n' "$rc"
        fi
    fi
}

cmd_pin() {
    local timeout=20
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --timeout)
                if [[ $# -lt 2 || ! "$2" =~ ^[1-9][0-9]*$ ]]; then
                    echo "Invalid or missing positive integer for --timeout" >&2
                    exit 2
                fi
                timeout="$2"
                shift 2
                ;;
            -h|--help) usage; exit 0 ;;
            *) echo "Unknown option: $1" >&2; exit 2 ;;
        esac
    done

    local bin
    bin="$(resolve_askpass_bin)"
    printf 'Launching live PIN modal (timeout %ss; output piped straight to wc -c)...\n' "$timeout"

    # Pipe stdout directly into wc -c so the typed secret never enters a shell variable.
    local bytes rc=0
    bytes="$(
        unset SSH_ASKPASS_PROMPT
        YUBIKEY_ASKPASS_CLI=1 "$bin" --timeout "$timeout" \
            "Enter PIN and confirm user presence for ED25519-SK key $SAMPLE_FP: " \
            | wc -c | tr -d ' \n'
    )" || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        local secret_bytes=0
        if [[ "$bytes" =~ ^[0-9]+$ && "$bytes" -gt 0 ]]; then
            secret_bytes=$((bytes - 1))
        fi
        printf 'PIN submitted cleanly (%d bytes received; never stored or echoed).\n' "$secret_bytes"
    else
        printf 'PIN prompt cancelled/timed out (exit %d).\n' "$rc"
    fi
}

cmd_confirm() {
    local timeout=20
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --timeout)
                if [[ $# -lt 2 || ! "$2" =~ ^[1-9][0-9]*$ ]]; then
                    echo "Invalid or missing positive integer for --timeout" >&2
                    exit 2
                fi
                timeout="$2"
                shift 2
                ;;
            -h|--help) usage; exit 0 ;;
            *) echo "Unknown option: $1" >&2; exit 2 ;;
        esac
    done

    local bin
    bin="$(resolve_askpass_bin)"
    printf 'Launching live Confirm modal (Return=Allow, Esc=Deny)...\n'

    local rc=0
    YUBIKEY_ASKPASS_CLI=1 SSH_ASKPASS_PROMPT=confirm "$bin" --timeout "$timeout" \
        $'Allow use of key github-yk5-nano-a?\nKey fingerprint '"$SAMPLE_FP"$'.' || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        printf 'Confirmed: Allow (exit 0).\n'
    else
        printf 'Confirmed: Deny/Cancelled (exit %d).\n' "$rc"
    fi
}

cmd_render() {
    local out_dir="$ROOT_DIR/build/previews"
    if [[ $# -gt 0 ]]; then
        case "$1" in
            -h|--help) usage; exit 0 ;;
            -*) echo "Unknown option: $1" >&2; exit 2 ;;
        esac
        if [[ $# -gt 1 ]]; then
            echo "Unexpected argument: $2" >&2
            exit 2
        fi
        out_dir="$1"
    fi
    if [[ "$OSTYPE" != darwin* ]]; then
        echo "render mode is only supported on macOS" >&2
        exit 1
    fi
    local bin
    bin="$(resolve_askpass_bin)"

    YUBIKEY_ASKPASS_CLI=1 "$bin" --render-preview "$out_dir"
    printf 'Rendered previews to %s:\n' "$out_dir"
    ls -lh -- "$out_dir"/preview-*.png
}

cmd_live_ssh() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            -*) echo "Unknown option: $1" >&2; exit 2 ;;
            *)  echo "Unexpected argument: $1" >&2; exit 2 ;;
        esac
    done

    local bin
    bin="$(resolve_askpass_bin)"

    local ssh_agent_bin ssh_add_bin ssh_keygen_bin
    if [[ "$OSTYPE" == darwin* ]]; then
        if [[ -x /opt/homebrew/bin/ssh-agent ]]; then
            ssh_agent_bin="/opt/homebrew/bin/ssh-agent"
            ssh_add_bin="/opt/homebrew/bin/ssh-add"
            ssh_keygen_bin="/opt/homebrew/bin/ssh-keygen"
        elif [[ -x /usr/local/bin/ssh-agent ]]; then
            ssh_agent_bin="/usr/local/bin/ssh-agent"
            ssh_add_bin="/usr/local/bin/ssh-add"
            ssh_keygen_bin="/usr/local/bin/ssh-keygen"
        else
            echo "Homebrew OpenSSH not found in /opt/homebrew/bin or /usr/local/bin" >&2
            exit 1
        fi
    else
        ssh_agent_bin="$(command -v ssh-agent)"
        ssh_add_bin="$(command -v ssh-add)"
        ssh_keygen_bin="$(command -v ssh-keygen)"
    fi

    PREVIEW_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/yk-preview.XXXXXX")"
    chmod 700 "$PREVIEW_TMP_DIR"
    local sock="$PREVIEW_TMP_DIR/agent.sock"
    PREVIEW_AGENT_PID=""

    trap cleanup_live_ssh EXIT INT TERM

    # Redirect agent stderr -> /dev/null so isatty(2)==0 and notify_start spawns SSH_ASKPASS!
    SSH_ASKPASS="$bin" SSH_ASKPASS_REQUIRE="force" \
        "$ssh_agent_bin" -D -a "$sock" </dev/null >/dev/null 2>/dev/null &
    PREVIEW_AGENT_PID=$!

    local i=0
    while [[ ! -S "$sock" && "$i" -lt 40 ]]; do
        sleep 0.05
        i=$((i + 1))
    done
    if [[ ! -S "$sock" ]]; then
        echo "Failed to start ephemeral ssh-agent" >&2
        exit 1
    fi

    local stub="$HOME/.ssh/id_ed25519_sk_git"
    local pub="$HOME/.ssh/id_ed25519_sk_git.pub"
    if [[ ! -f "$pub" ]]; then
        pub="$DOTFILES_DIR/packages/ssh/.ssh/id_ed25519_sk_git.pub"
    fi

    if [[ -f "$stub" ]]; then
        printf 'Loading FIDO2 stub %s into isolated agent...\n' "$stub"
        SSH_AUTH_SOCK="$sock" SSH_ASKPASS="$bin" SSH_ASKPASS_REQUIRE="force" \
            "$ssh_add_bin" "$stub"
    else
        printf 'Stub %s not found; loading resident keys via ssh-add -K...\n' "$stub"
        SSH_AUTH_SOCK="$sock" SSH_ASKPASS="$bin" SSH_ASKPASS_REQUIRE="force" \
            "$ssh_add_bin" -K
    fi

    printf 'preview-sign-payload-%s\n' "$(date +%s)" > "$PREVIEW_TMP_DIR/payload.txt"
    printf 'Signing test payload via isolated agent (touch your YubiKey when modal appears)...\n'
    SSH_AUTH_SOCK="$sock" SSH_ASKPASS="$bin" SSH_ASKPASS_REQUIRE="force" \
        "$ssh_keygen_bin" -Y sign -n yubikey-preview -f "$pub" "$PREVIEW_TMP_DIR/payload.txt"

    printf 'Signature succeeded:\n'
    head -n 3 "$PREVIEW_TMP_DIR/payload.txt.sig"
}

main() {
    local mode="${1:-}"
    shift || true
    case "$mode" in
        touch)    cmd_touch "$@" ;;
        pin)      cmd_pin "$@" ;;
        confirm)  cmd_confirm "$@" ;;
        render)   cmd_render "$@" ;;
        live-ssh) cmd_live_ssh "$@" ;;
        -h|--help|"") usage ;;
        *) echo "Unknown mode: $mode" >&2; usage >&2; exit 2 ;;
    esac
}

main "$@"

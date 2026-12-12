#!/usr/bin/env bash
# manage.sh — Opt-in isolated activation & 1-command clean revert.
# Never edits any file in ~/dotfiles/packages/ or ~/dotfiles/setup.sh.
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
STATE_DIR="$ROOT_DIR/.state"
DRY_RUN=false

info() { printf '\033[0;34m[manage]\033[0m %s\n' "$*"; }
ok()   { printf '\033[0;32m[ok]\033[0m     %s\n' "$*"; }
warn() { printf '\033[0;33m[warn]\033[0m   %s\n' "$*"; }

usage() {
    cat <<EOF
manage.sh — Manage isolated YubiKey SSH system-modal agent activation

USAGE
    ./yubikey-ssh-askpass/manage.sh status
    ./yubikey-ssh-askpass/manage.sh enable [--dry-run]
    ./yubikey-ssh-askpass/manage.sh disable [--dry-run]

NOTES
    - 'enable' builds and installs the isolated agent/askpass override into
      ~/.local/libexec/ and reloads launchd (macOS) or systemd --user (Linux),
      backing up pre-existing targets in yubikey-ssh-askpass/.state/.
    - '--dry-run' performs zero disk writes (including skipping build.sh).
    - 'disable' cleanly restores your previous setup and removes installed artifacts.
    - Nothing inside ~/dotfiles/packages/ or ~/dotfiles/setup.sh is ever modified.
EOF
}

run() {
    if $DRY_RUN; then
        printf '[dry-run] %s\n' "$*"
    else
        "$@"
    fi
}

canon_path() {
    python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1" 2>/dev/null \
        || readlink -f -- "$1" 2>/dev/null \
        || printf '%s\n' "$1"
}

backup_target() {
    local backup_dir="$1"
    local key="$2"
    local dst="$3"
    if [[ -L "$dst" ]]; then
        local raw_target resolved_target
        raw_target="$(readlink "$dst")"
        resolved_target="$(canon_path "$dst")"
        # Skip self-symlinks (including relative Stow-style symlinks resolving inside $ROOT_DIR)
        case "$resolved_target" in
            "$ROOT_DIR"/*) return 0 ;;
        esac
        if ! $DRY_RUN; then
            printf '%s\n' "$raw_target" > "$backup_dir/${key}.symlink"
        else
            printf '[dry-run] backup symlink %s -> %s/%s.symlink\n' "$dst" "$backup_dir" "$key"
        fi
    elif [[ -f "$dst" ]]; then
        run cp -p "$dst" "$backup_dir/${key}.file"
    fi
}

restore_target() {
    local backup_dir="$1"
    local key="$2"
    local dst="$3"
    local sym_meta="$backup_dir/${key}.symlink"
    local file_bak="$backup_dir/${key}.file"

    if [[ -f "$sym_meta" && ! -L "$sym_meta" && -O "$sym_meta" ]]; then
        local prev_target
        prev_target="$(cat "$sym_meta")"
        run ln -snf "$prev_target" "$dst"
        return 0
    elif [[ -f "$file_bak" && ! -L "$file_bak" && -O "$file_bak" ]]; then
        run cp -p "$file_bak" "$dst"
        return 0
    else
        run rm -f "$dst"
        return 1
    fi
}

cmd_status() {
    if [[ "$OSTYPE" == darwin* ]]; then
        local plist="$HOME/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist"
        local app="$HOME/.local/libexec/YubiKeyAskpass.app"
        printf 'Platform: macOS\n'
        printf 'Installed bundle: %s\n' "$( [[ -d "$app" ]] && echo "present ($app)" || echo "not installed" )"
        if [[ -L "$plist" ]]; then
            printf 'LaunchAgent plist symlink -> %s\n' "$(readlink "$plist")"
        elif [[ -f "$plist" ]]; then
            printf 'LaunchAgent plist: regular file (%s)\n' "$plist"
        else
            printf 'LaunchAgent plist: missing\n'
        fi
        printf 'Isolated override active: %s\n' "$( [[ -f "$STATE_DIR/enabled" ]] && echo "YES" || echo "NO" )"
    else
        printf 'Platform: Linux\n'
        printf 'Isolated override active: %s\n' "$( [[ -f "$STATE_DIR/enabled" ]] && echo "YES" || echo "NO" )"
        if command -v systemctl >/dev/null 2>&1; then
            systemctl --user is-active ssh-agent.service 2>/dev/null || true
        fi
    fi
}

enable_darwin() {
    local uid
    uid="$(id -u)"
    local backup_dir="$STATE_DIR/backups"
    local plist_dst="$HOME/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist"
    local app_dst="$HOME/.local/libexec/YubiKeyAskpass.app"
    local agent_start_dst="$HOME/.local/libexec/yubikey-ssh-agent-start"
    local git_sign_dst="$HOME/.local/libexec/yubikey-git-ssh-sign"

    if ! $DRY_RUN; then
        "$ROOT_DIR/build.sh"
    else
        printf '[dry-run] %s/build.sh\n' "$ROOT_DIR"
    fi

    run mkdir -p "$STATE_DIR" "$backup_dir" "$HOME/.local/libexec" "$HOME/Library/LaunchAgents" "$HOME/.ssh"
    run chmod 700 "$STATE_DIR" "$backup_dir" "$HOME/.local/libexec" "$HOME/.ssh"

    # Backup pre-existing plist & libexec launchers once before installing
    if [[ ! -f "$STATE_DIR/backed_up" ]]; then
        backup_target "$backup_dir" "launch_agent_plist" "$plist_dst"
        backup_target "$backup_dir" "yubikey-ssh-agent-start" "$agent_start_dst"
        backup_target "$backup_dir" "yubikey-git-ssh-sign" "$git_sign_dst"
        if ! $DRY_RUN; then
            date -u '+%Y-%m-%dT%H:%M:%SZ' > "$STATE_DIR/backed_up"
        fi
    fi

    # Stage, verify, and atomically swap compiled .app bundle into ~/.local/libexec/
    if ! $DRY_RUN; then
        local stage_app="$HOME/.local/libexec/.YubiKeyAskpass.app.staging.$$"
        local old_app="$HOME/.local/libexec/.YubiKeyAskpass.app.old.$$"
        rm -rf "$stage_app" "$old_app"
        cp -R "$ROOT_DIR/build/YubiKeyAskpass.app" "$stage_app"
        chmod -R go-rwx "$stage_app"
        /usr/bin/codesign --verify --deep --strict "$stage_app"
        if [[ -d "$app_dst" ]]; then
            mv "$app_dst" "$old_app"
        fi
        mv "$stage_app" "$app_dst"
        rm -rf "$old_app"
    else
        printf '[dry-run] stage, codesign --verify, and atomically swap %s -> %s\n' \
            "$ROOT_DIR/build/YubiKeyAskpass.app" "$app_dst"
    fi

    run cp "$ROOT_DIR/macos/yubikey-ssh-agent-start" "$agent_start_dst"
    run cp "$ROOT_DIR/macos/yubikey-git-ssh-sign" "$git_sign_dst"
    run chmod 700 "$agent_start_dst" "$git_sign_dst"

    run ln -snf "$ROOT_DIR/macos/com.user.homebrew-ssh-agent.plist" "$plist_dst"

    if ! $DRY_RUN; then
        launchctl bootout "gui/$uid/com.user.homebrew-ssh-agent" 2>/dev/null || true
        launchctl bootstrap "gui/$uid" "$plist_dst"
        launchctl kickstart -k "gui/$uid/com.user.homebrew-ssh-agent"
        date -u '+%Y-%m-%dT%H:%M:%SZ' > "$STATE_DIR/enabled"
    else
        printf '[dry-run] launchctl bootout/bootstrap/kickstart gui/%s/com.user.homebrew-ssh-agent\n' "$uid"
    fi
    ok "Isolated macOS YubiKey askpass agent enabled"
}

disable_darwin() {
    local uid
    uid="$(id -u)"
    local backup_dir="$STATE_DIR/backups"
    local plist_dst="$HOME/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist"
    local agent_start_dst="$HOME/.local/libexec/yubikey-ssh-agent-start"
    local git_sign_dst="$HOME/.local/libexec/yubikey-git-ssh-sign"

    if ! $DRY_RUN; then
        launchctl bootout "gui/$uid/com.user.homebrew-ssh-agent" 2>/dev/null || true
        launchctl unsetenv SSH_ASKPASS SSH_ASKPASS_REQUIRE 2>/dev/null || true
    else
        printf '[dry-run] launchctl bootout gui/%s/com.user.homebrew-ssh-agent\n' "$uid"
    fi

    run rm -rf "$HOME/.local/libexec/YubiKeyAskpass.app"
    restore_target "$backup_dir" "yubikey-ssh-agent-start" "$agent_start_dst" || true
    restore_target "$backup_dir" "yubikey-git-ssh-sign" "$git_sign_dst" || true

    if restore_target "$backup_dir" "launch_agent_plist" "$plist_dst"; then
        if ! $DRY_RUN; then
            launchctl bootstrap "gui/$uid" "$plist_dst" 2>/dev/null || true
            launchctl kickstart -k "gui/$uid/com.user.homebrew-ssh-agent" 2>/dev/null || true
        fi
    fi

    run rm -rf "$STATE_DIR"
    ok "Isolated macOS override disabled and prior setup restored"
}

LINUX_KEYS=(
    "yubikey-ssh-askpass"
    "yubikey-tmux-sync"
    "ssh-agent.service"
    "90-ssh-agent.conf"
    "gnome-keyring-ssh.desktop"
    "ssh-rc"
)
LINUX_SRCS=(
    "$ROOT_DIR/linux/yubikey-ssh-askpass"
    "$ROOT_DIR/linux/yubikey-tmux-sync"
    "$ROOT_DIR/linux/ssh-agent.service"
    "$ROOT_DIR/linux/90-ssh-agent.conf"
    "$ROOT_DIR/linux/gnome-keyring-ssh.desktop"
    "$ROOT_DIR/linux/ssh-rc"
)
LINUX_DSTS=(
    "$HOME/.local/libexec/yubikey-ssh-askpass"
    "$HOME/.local/libexec/yubikey-tmux-sync"
    "$HOME/.config/systemd/user/ssh-agent.service"
    "$HOME/.config/environment.d/90-ssh-agent.conf"
    "$HOME/.config/autostart/gnome-keyring-ssh.desktop"
    "$HOME/.ssh/rc"
)

enable_linux() {
    local backup_dir="$STATE_DIR/backups"
    run mkdir -p "$STATE_DIR" "$backup_dir" "$HOME/.local/libexec" "$HOME/.config/systemd/user" \
        "$HOME/.config/environment.d" "$HOME/.config/autostart" "$HOME/.ssh"
    run chmod 700 "$STATE_DIR" "$backup_dir" "$HOME/.local/libexec" "$HOME/.ssh"
    run chmod 700 \
        "$ROOT_DIR/linux/yubikey-ssh-askpass" \
        "$ROOT_DIR/linux/yubikey-tmux-sync" \
        "$ROOT_DIR/linux/ssh-rc"

    if [[ ! -f "$STATE_DIR/backed_up" ]]; then
        local idx
        for idx in "${!LINUX_KEYS[@]}"; do
            backup_target "$backup_dir" "${LINUX_KEYS[$idx]}" "${LINUX_DSTS[$idx]}"
        done
        if ! $DRY_RUN; then
            date -u '+%Y-%m-%dT%H:%M:%SZ' > "$STATE_DIR/backed_up"
        fi
    fi

    local idx
    for idx in "${!LINUX_KEYS[@]}"; do
        run ln -snf "${LINUX_SRCS[$idx]}" "${LINUX_DSTS[$idx]}"
    done

    if ! $DRY_RUN; then
        if command -v systemctl >/dev/null 2>&1; then
            systemctl --user mask gcr-ssh-agent.socket gcr-ssh-agent.service 2>/dev/null || true
            systemctl --user daemon-reload
            systemctl --user enable --now ssh-agent.service
            systemctl --user unset-environment SSH_ASKPASS SSH_ASKPASS_REQUIRE 2>/dev/null || true
            systemctl --user set-environment "SSH_AUTH_SOCK=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/ssh-agent.sock" 2>/dev/null || true
        fi
        date -u '+%Y-%m-%dT%H:%M:%SZ' > "$STATE_DIR/enabled"
    else
        printf '[dry-run] systemctl --user mask gcr-ssh-agent, enable --now ssh-agent.service, set-environment SSH_AUTH_SOCK\n'
    fi
    ok "Isolated Linux YubiKey askpass agent enabled"
}

disable_linux() {
    local backup_dir="$STATE_DIR/backups"
    if ! $DRY_RUN && command -v systemctl >/dev/null 2>&1; then
        systemctl --user disable --now ssh-agent.service 2>/dev/null || true
        systemctl --user unmask gcr-ssh-agent.socket gcr-ssh-agent.service 2>/dev/null || true
        systemctl --user unset-environment SSH_AUTH_SOCK SSH_ASKPASS SSH_ASKPASS_REQUIRE 2>/dev/null || true
    fi

    local idx
    for idx in "${!LINUX_KEYS[@]}"; do
        restore_target "$backup_dir" "${LINUX_KEYS[$idx]}" "${LINUX_DSTS[$idx]}" || true
    done
    run rm -f "$HOME/.ssh/tmux-agent.sock" "$HOME/.ssh/forwarded-agent.sock"

    if ! $DRY_RUN && command -v systemctl >/dev/null 2>&1; then
        systemctl --user daemon-reload 2>/dev/null || true
    fi
    run rm -rf "$STATE_DIR"
    ok "Isolated Linux override disabled and prior setup restored"
}

main() {
    local cmd="${1:-}"
    shift || true
    for arg in "$@"; do
        case "$arg" in
            --dry-run) DRY_RUN=true ;;
            -h|--help) usage; exit 0 ;;
            *) echo "Unknown option: $arg" >&2; usage >&2; exit 2 ;;
        esac
    done

    case "$cmd" in
        status) cmd_status ;;
        enable)
            if [[ "$OSTYPE" == darwin* ]]; then enable_darwin; else enable_linux; fi
            ;;
        disable)
            if [[ "$OSTYPE" == darwin* ]]; then disable_darwin; else disable_linux; fi
            ;;
        -h|--help|"") usage ;;
        *) echo "Unknown command: $cmd" >&2; usage >&2; exit 2 ;;
    esac
}

main "$@"

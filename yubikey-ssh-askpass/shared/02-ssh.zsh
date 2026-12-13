# Interactive zsh SSH helper (replaces ineffective macOS ssh-* shell aliases).
# Intended target when promoted into packages/ssh/: ~/.config/zsh/zsh.conf.d/02-ssh.zsh
#
# Only sources zshenv.local.zsh if .zshenv did not already load it — preventing
# 02-ssh.zsh from re-prepending Homebrew ahead of Nix after 01-platform.zsh.

if [[ -z "${_YUBIKEY_SSH_ENV_LOADED:-}" && -r "${XDG_CONFIG_HOME:-$HOME/.config}/zsh/zshenv.local.zsh" ]]; then
    source "${XDG_CONFIG_HOME:-$HOME/.config}/zsh/zshenv.local.zsh"
fi

if [[ "$OSTYPE" == linux* ]]; then
    _yubikey_sync_ssh_env() {
        [[ -n "${TMUX:-}" ]] || return 0
        [[ -x "$HOME/.local/libexec/yubikey-tmux-sync" ]] && "$HOME/.local/libexec/yubikey-tmux-sync" >/dev/null 2>&1 || true
        export SSH_AUTH_SOCK="$HOME/.ssh/tmux-agent.sock"
        unset SSH_ASKPASS SSH_ASKPASS_REQUIRE SSH_ASKPASS_PROMPT
    }
    autoload -Uz add-zsh-hook
    add-zsh-hook preexec _yubikey_sync_ssh_env
fi

# Convenience helper to load the FIDO2 stub (or resident keys if no stub exists).
# Scopes SSH_ASKPASS inline to this single ssh-add invocation only.
yk-load() {
    local stub="$HOME/.ssh/id_ed25519_sk_git"
    local ssh_add_bin="ssh-add"
    local askpass_bin=""

    if [[ "$OSTYPE" == darwin* ]]; then
        if [[ -x /opt/homebrew/bin/ssh-add ]]; then
            ssh_add_bin="/opt/homebrew/bin/ssh-add"
        elif [[ -x /usr/local/bin/ssh-add ]]; then
            ssh_add_bin="/usr/local/bin/ssh-add"
        fi
        askpass_bin="$HOME/.local/libexec/YubiKeyAskpass.app/Contents/MacOS/yubikey-ssh-askpass"
    elif [[ "$OSTYPE" == linux* ]]; then
        if [[ -x /usr/bin/ssh-add ]]; then
            ssh_add_bin="/usr/bin/ssh-add"
        elif [[ -x /run/current-system/sw/bin/ssh-add ]]; then
            ssh_add_bin="/run/current-system/sw/bin/ssh-add"
        fi
        askpass_bin="$HOME/.local/libexec/yubikey-ssh-askpass"
    fi

    if [[ -n "$askpass_bin" && -x "$askpass_bin" && -z "${SSH_CONNECTION:-}" ]]; then
        if (( $# > 0 )); then
            SSH_ASKPASS="$askpass_bin" SSH_ASKPASS_REQUIRE="force" "$ssh_add_bin" "$@"
        elif [[ -f "$stub" ]]; then
            SSH_ASKPASS="$askpass_bin" SSH_ASKPASS_REQUIRE="force" "$ssh_add_bin" "$stub"
        else
            SSH_ASKPASS="$askpass_bin" SSH_ASKPASS_REQUIRE="force" "$ssh_add_bin" -K
        fi
    else
        if (( $# > 0 )); then
            "$ssh_add_bin" "$@"
        elif [[ -f "$stub" ]]; then
            "$ssh_add_bin" "$stub"
        else
            "$ssh_add_bin" -K
        fi
    fi
}

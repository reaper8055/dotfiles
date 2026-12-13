# Cross-platform SSH agent environment for interactive & non-interactive shells.
# Intended target when promoted into packages/ssh/: ~/.config/zsh/zshenv.local.zsh
#
# Security: SSH_ASKPASS and SSH_ASKPASS_REQUIRE are intentionally scoped ONLY to
# ssh-agent (launchd / systemd) and explicit yk-load invocations — never exported
# globally to shells so untrusted remote SSH prompts cannot hijack the YubiKey UI.

unset SSH_ASKPASS SSH_ASKPASS_REQUIRE SSH_ASKPASS_PROMPT

if [[ "$OSTYPE" == darwin* ]]; then
    typeset -U path
    if [[ -d /opt/homebrew/bin ]]; then
        (( ${path[(Ie)/opt/homebrew/bin]} )) || path=(/opt/homebrew/bin /opt/homebrew/sbin $path)
    elif [[ -d /usr/local/bin ]]; then
        (( ${path[(Ie)/usr/local/bin]} )) || path=(/usr/local/bin /usr/local/sbin $path)
    fi
    export SSH_AUTH_SOCK="$HOME/.ssh/agent.sock"
elif [[ "$OSTYPE" == linux* ]]; then
    if [[ -n "${TMUX:-}" ]]; then
        [[ -x "$HOME/.local/libexec/yubikey-tmux-sync" ]] && "$HOME/.local/libexec/yubikey-tmux-sync" >/dev/null 2>&1 || true
        export SSH_AUTH_SOCK="$HOME/.ssh/tmux-agent.sock"
    elif [[ -n "${SSH_CONNECTION:-}" && -S "$HOME/.ssh/forwarded-agent.sock" && -O "$HOME/.ssh/forwarded-agent.sock" ]]; then
        export SSH_AUTH_SOCK="$HOME/.ssh/forwarded-agent.sock"
    else
        export SSH_AUTH_SOCK="${XDG_RUNTIME_DIR:-/run/user/$UID}/ssh-agent.sock"
    fi
fi

# Guard against re-sourcing in 02-ssh.zsh after 01-platform.zsh prepends Nix PATH
_YUBIKEY_SSH_ENV_LOADED=1

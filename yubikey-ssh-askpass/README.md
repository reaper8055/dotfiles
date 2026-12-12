# yubikey-ssh-askpass (Isolated Prototype & Review Directory)

Self-contained, cross-platform (macOS + Linux) system-modal `SSH_ASKPASS` prompt suite for YubiKey FIDO2 OpenSSH keys — isolated from `packages/` and `setup.sh` so you can preview, audit, test, and revert cleanly.

## Architecture

- **macOS (`macos/Sources/*.swift` — 6 single-module Swift 6 files compiled via `swiftc -O -whole-module-optimization` & Hardened Runtime `codesign --options runtime`)**:
  - `Lifecycle.swift` — constants, `AskpassMode`, fail-closed `SIGTERM` policy, pure CLI/env launch parser, unified `os.Logger` diagnostics, and `OSAllocatedUnfairLock`-encapsulated watchdogs.
  - `ProcessAndPinSecurity.swift` — startup hardening (`RLIMIT_CORE = 0`, `SIGPIPE = SIG_IGN`, `FD_CLOEXEC`), `libproc` caller attestation & sibling `ssh-sk-helper` discovery, detached watcher spawn, and `LockedPinBuffer: ~Copyable` (`mmap` + `mlock` + `CFStringGetBytes` + `memset_s` + `munlock` + `munmap`).
  - `PromptAndTheme.swift` — strictly anchored OpenSSH prompt attestation (`-SK`, `-CERT`, software `ssh-add -c`, anti-phishing), safe `O_NOFOLLOW | O_NONBLOCK` file reader, and dynamic Ghostty config/theme resolver (zero hardcoded palettes).
  - `ModalViews.swift` — `PromptCardViewModel`, `PromptCardView`, and single unified `OverlayWindow` (`.screenSaver` `1000`, `sharingType = .none`).
  - `AskpassController.swift` — deterministic `FocusRateLimiter`, Stage-Manager-aware `.regular` + `NSApp.presentationOptions` / `.accessory` locking, in-place display hotplug, and cooperative Fullscreen focus restoration.
  - `AppMainAndTests.swift` — `@main` entry point, offscreen Retina `--render-preview`, and split headless pure + AppKit `--self-test`.
- **Linux (`linux/yubikey-ssh-askpass` — intentionally single-file for symlink deployment without `sys.path[0]` hijack or `__pycache__` pollution)**:
  - **Tier 1 (GNOME Wayland & X11)**: `GcrPromptRunner` (`Gcr.SystemPrompt` → Mutter native `ModalDialog` / `Main.pushModal`, follows GNOME Shell theme natively).
  - **Tier 2 (Non-GNOME Wayland — Sway, Hyprland, KDE, River)**: `GtkModalController` with `GtkLayerShell` (`Layer.OVERLAY`, `exclusive_zone(-1)`, `KeyboardMode.EXCLUSIVE`, dynamic monitor-0 hotplug rebinding, Ghostty/GTK theming). Fails closed if `GtkLayerShell` is unavailable.
  - **Tier 3 (Non-GNOME X11 — i3, XFCE, bspwm)**: `GtkModalController` with override-redirect full-screen shields + synchronous `t=0ms` `Gdk.Seat.grab(ALL)` before enabling PIN input.

## Prerequisites & Diagnostics

- **macOS**: Xcode Command Line Tools (`/usr/bin/xcrun`), Homebrew OpenSSH (`/opt/homebrew/bin/ssh-agent` or `/usr/local/bin/ssh-agent`).
  - View secret-free diagnostics: `log show --last 5m --predicate 'subsystem == "com.grimreaper.yubikey-askpass"'`
- **Linux (Debian/Ubuntu package names)**:
  - Common: `python3-gi`, `gir1.2-gtk-3.0`
  - Tier 1 (GNOME): `gir1.2-gcr-4` (or `gir1.2-gcr-3`)
  - Tier 2 (Non-GNOME Wayland): `gir1.2-gtklayershell-0.1`
  - Fail-closed diagnostics are logged cleanly (secret-free) to `stderr`.

## Quick Preview (Zero Dotfiles Changes)

```bash
# 1. Build & run headless verification + security regression suite
./yubikey-ssh-askpass/test.sh

# 2. Preview Touch-only blocking modal (auto-dismisses after 4s via SIGTERM, or press Esc)
./yubikey-ssh-askpass/preview.sh touch

# 3. Preview PIN/Passphrase modal (output piped straight to wc -c, never stored or echoed)
./yubikey-ssh-askpass/preview.sh pin

# 4. Preview ssh-add -c Allow/Deny confirmation modal
./yubikey-ssh-askpass/preview.sh confirm

# 5. End-to-end physical YubiKey test using a temporary isolated ssh-agent
./yubikey-ssh-askpass/preview.sh live-ssh
```

## Optional Live Activation & One-Command Revert

```bash
# Inspect current state
./yubikey-ssh-askpass/manage.sh status

# Preview exact activation steps (zero disk mutations under --dry-run)
./yubikey-ssh-askpass/manage.sh enable --dry-run

# Temporarily enable isolated LaunchAgent / systemd agent (backs up prior setup in .state/)
./yubikey-ssh-askpass/manage.sh enable

# Revert cleanly back to your previous setup
./yubikey-ssh-askpass/manage.sh disable

# Complete removal of the isolated directory (if not enabled, or after disable)
rm -rf ~/dotfiles/yubikey-ssh-askpass
```

## GNU Stow Promotion Checklist (When Promoting Out of Isolation)

When you are ready to promote this into your main dotfiles repo (`packages/*` + `setup.sh`):

1. **Avoid Stow tree-folding**:
   - Keep Swift sources outside stowed `packages/` (e.g., `scripts/yubikey-askpass/`, excluded via `.stow-local-ignore`).
   - Pre-create `~/.local/libexec` and `~/.ssh` (`chmod 700`) in `setup.sh` *before* running `stow`, and build `YubiKeyAskpass.app` directly into `~/.local/libexec/` in `post_install_darwin_personal()`.
2. **Map files to Stow packages (preserving `--corp` & Nix `PATH` invariants)**:
   - `packages/ssh/` *(personal macOS + Linux; skipped on `--corp`)*: `shared/zshenv.local.zsh` → `.config/zsh/zshenv.local.zsh` (**never** put in `packages/common/`), `shared/02-ssh.zsh` → `.config/zsh/zsh.conf.d/02-ssh.zsh` (guarded by `_YUBIKEY_SSH_ENV_LOADED` so it never re-prepends Homebrew ahead of Nix), `shared/ssh_config.snippet` → `.ssh/config`, and append `[include] path = ~/.config/github/git_config_signing_darwin` to `.config/github/git_config_signing`.
   - `packages/yubikey/` *(personal macOS only)*: unstow and delete legacy `.ssh/sk-askpass`, `.ssh/sk-helper-wrapper`, `.ssh/ssh-agent-start`; add `.local/libexec/{yubikey-ssh-agent-start,yubikey-git-ssh-sign}`, `Library/LaunchAgents/com.user.homebrew-ssh-agent.plist`, `.ssh/config_darwin`, and `.config/github/git_config_signing_darwin`.
   - `packages/linux/` *(personal Linux only)*: replace `.ssh/rc` with `linux/ssh-rc`; add `.local/libexec/{yubikey-ssh-askpass,yubikey-tmux-sync}`, `.config/systemd/user/ssh-agent.service`, `.config/environment.d/90-ssh-agent.conf`, and `.config/autostart/gnome-keyring-ssh.desktop`.
   - `packages/common/`: add conditional `[[ -r "$ZDOTDIR/zshenv.local.zsh" ]] && source "$ZDOTDIR/zshenv.local.zsh"` to `.zshenv`; include `~/.config/github/git_config_global` in `.config/git/config`; insert `shared/tmux.conf.snippet` *before* the bottom `tpm` line in `.config/tmux/tmux.conf`.
3. **Update `setup.sh` lifecycle**:
   - Broaden `linux-gnu*)` checks to `linux*)`; remove any stale `~/.ssh/agent.sock` symlink on Linux; migrate macOS LaunchAgent reload from `launchctl unload/load` to `bootout/bootstrap/kickstart` + `launchctl unsetenv SSH_ASKPASS SSH_ASKPASS_REQUIRE SSH_SK_HELPER`; teach `--clean` to disable the agent and remove compiled `~/.local/libexec/YubiKeyAskpass.app` and runtime socket symlinks.

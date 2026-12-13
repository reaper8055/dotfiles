# yubikey-ssh-askpass (Isolated Prototype & Review Directory)

Self-contained, cross-platform (**macOS + Linux**) system-modal `SSH_ASKPASS` prompt suite for YubiKey FIDO2 OpenSSH keys — kept completely isolated from `packages/` and `setup.sh` so you can build, preview, evaluate daily, revert in one command, and promote into your dotfiles only when ready.

---

## Architecture & Security Model

- **macOS (`macos/Sources/*.swift` — 6 single-module Swift 6 files compiled via `swiftc -O -whole-module-optimization` & Hardened Runtime `codesign --options runtime`)**:
  - `Lifecycle.swift` — constants, `AskpassMode`, fail-closed `SIGTERM` policy, pure CLI/env launch parser, unified `os.Logger` diagnostics, and `OSAllocatedUnfairLock`-encapsulated watchdogs.
  - `ProcessAndPinSecurity.swift` — startup hardening (`RLIMIT_CORE = 0`, `SIGPIPE = SIG_IGN`, `FD_CLOEXEC`), `libproc` caller attestation & sibling `ssh-sk-helper` discovery, detached watcher spawn, and `LockedPinBuffer: ~Copyable` (`mmap` + `mlock` + `CFStringGetBytes` + `memset_s` + `munlock` + `munmap`).
  - `PromptAndTheme.swift` — strictly anchored OpenSSH prompt attestation (`-SK`, `-CERT`, software `ssh-add -c`, anti-phishing) and the built-in Gruvbox Dark `ThemeStyle` (zero runtime config file I/O).
  - `ModalViews.swift` — `PromptCardViewModel`, `PromptCardView`, and single unified `OverlayWindow` (`.screenSaver` `1000`, `sharingType = .none`).
  - `AskpassController.swift` — deterministic `FocusRateLimiter`, Stage-Manager-aware `.regular` + `NSApp.presentationOptions` / `.accessory` locking, in-place display hotplug, and cooperative Fullscreen focus restoration.
  - `AppMainAndTests.swift` — `@main` entry point, offscreen Retina `--render-preview`, and split headless pure + AppKit `--self-test`.
- **Linux (`linux/yubikey-ssh-askpass` — intentionally single-file for symlink deployment without `sys.path[0]` hijack or `__pycache__` pollution)**:
  - **Tier 1 (GNOME Wayland & X11)**: `GcrPromptRunner` (`Gcr.SystemPrompt` → Mutter native `ModalDialog` / `Main.pushModal`, follows GNOME Shell theme natively).
  - **Tier 2 (Non-GNOME Wayland — Sway, Hyprland, KDE, River)**: `GtkModalController` with `GtkLayerShell` (`Layer.OVERLAY`, `exclusive_zone(-1)`, `KeyboardMode.EXCLUSIVE`, dynamic monitor-0 hotplug rebinding, built-in Gruvbox Dark GTK CSS). Fails closed if `GtkLayerShell` is unavailable.
  - **Tier 3 (Non-GNOME X11 — i3, XFCE, bspwm)**: `GtkModalController` with override-redirect full-screen shields + synchronous `t=0ms` `Gdk.Seat.grab(ALL)` before enabling PIN input (built-in Gruvbox Dark GTK CSS).
- **Scoped `SSH_ASKPASS` invariant**: `SSH_ASKPASS` and `SSH_ASKPASS_REQUIRE=force` are scoped **only** to `ssh-agent` (`launchd` / `systemd --user`), `yubikey-git-ssh-sign`, and explicit `yk-load` invocations — never exported globally to shells or desktop sessions. Untrusted remote SSH `keyboard-interactive` or Git HTTPS prompts cannot hijack the YubiKey hardware modal.

---

## Prerequisites & FIDO2 Key-Handle Stub Setup

### macOS

```bash
# Xcode Command Line Tools (provides /usr/bin/xcrun, swiftc, codesign)
xcode-select --install

# Homebrew OpenSSH with FIDO2 (-sk) support (/opt/homebrew/bin/ssh-agent or /usr/local/bin/ssh-agent)
brew install openssh

# Optional: JetBrainsMono Nerd Font (falls back automatically to system monospace)
brew install --cask font-jetbrains-mono-nerd-font
```

### Linux

Install OpenSSH, `systemd --user` support, PyGObject, GTK3, and the backend matching your desktop/compositor:

- **Debian / Ubuntu**:
  ```bash
  # Core (all desktops)
  sudo apt install openssh-client python3-gi gir1.2-gtk-3.0

  # Tier 1 — GNOME (Wayland or X11)
  sudo apt install gir1.2-gcr-4   # or gir1.2-gcr-3 on older releases

  # Tier 2 — Non-GNOME Wayland (Sway, Hyprland, KDE, River)
  sudo apt install gir1.2-gtklayershell-0.1
  ```
- **Fedora**:
  ```bash
  sudo dnf install openssh-clients python3-gobject gtk3
  sudo dnf install gcr            # GNOME (or gcr3)
  sudo dnf install gtk-layer-shell # Non-GNOME Wayland
  ```
- **Arch Linux**:
  ```bash
  sudo pacman -S openssh python-gobject gtk3
  sudo pacman -S gcr-4            # GNOME
  sudo pacman -S gtk-layer-shell  # Non-GNOME Wayland
  ```

### FIDO2 Key-Handle Stub (`~/.ssh/id_ed25519_sk_git`)

Both `macos/yubikey-ssh-agent-start` and `linux/ssh-agent.service` automatically load `~/.ssh/id_ed25519_sk_git` into `ssh-agent` at login with `SSH_ASKPASS_REQUIRE=never` — requiring **zero PIN and zero touch on login**, because the stub stores only the unencrypted FIDO2 key handle (the private key never leaves the YubiKey). Touch (or PIN + touch for `-O verify-required` keys) is requested only when an SSH connection or Git signature actually uses the key.

If a fresh machine does not yet have `~/.ssh/id_ed25519_sk_git`:

```bash
# Extract resident key-handle stubs from your plugged-in YubiKey into ~/.ssh/
mkdir -p ~/.ssh && chmod 700 ~/.ssh
cd ~/.ssh
/opt/homebrew/bin/ssh-keygen -K   # macOS (or `ssh-keygen -K` on Linux)
# Rename the downloaded stub pair if its filename differs from id_ed25519_sk_git{,.pub}

# Or generate a new resident FIDO2 key (add `-O verify-required` for PIN + touch)
/opt/homebrew/bin/ssh-keygen -t ed25519-sk -O resident -O application=ssh:git -f ~/.ssh/id_ed25519_sk_git
```

---

## Step 1 — Isolated Build, Automated Tests & Safe Previews (Zero `$HOME` Changes)

Run these from the root of your dotfiles repo (`~/dotfiles`). Nothing in `$HOME`, `packages/`, or `setup.sh` is touched:

```bash
# 1. Compile & atomically sign macOS YubiKeyAskpass.app (Hardened Runtime) + syntax-check all scripts
./yubikey-ssh-askpass/build.sh

# 2. Run headless build, unit, and security regression suite (never pops a blocking GUI window)
./yubikey-ssh-askpass/test.sh

# 3. Preview Touch-only blocking modal (auto-dismisses after 4s via SIGTERM, or press Esc)
./yubikey-ssh-askpass/preview.sh touch

# 4. Preview PIN/Passphrase modal (output piped straight to wc -c; never stored or echoed)
./yubikey-ssh-askpass/preview.sh pin

# 5. Preview ssh-add -c Allow/Deny confirmation modal (Return = Allow, Esc = Deny)
./yubikey-ssh-askpass/preview.sh confirm

# 6. Render offscreen Retina PNGs on macOS (default output: yubikey-ssh-askpass/build/previews/)
./yubikey-ssh-askpass/preview.sh render

# 7. End-to-end physical YubiKey test using a temporary isolated /tmp ssh-agent
./yubikey-ssh-askpass/preview.sh live-ssh
```

---

## Step 2 — Temporary Live Installation for Daily Evaluation (`manage.sh`)

When you are ready to try the system-modal prompt with real SSH and Git usage — **without editing `packages/` or `setup.sh`** — use `manage.sh`:

```bash
# Inspect current state
./yubikey-ssh-askpass/manage.sh status

# Preview every step with zero disk writes
./yubikey-ssh-askpass/manage.sh enable --dry-run

# Install isolated override & reload launchd (macOS) or systemd --user (Linux)
./yubikey-ssh-askpass/manage.sh enable
```

### What `manage.sh enable` Installs & Backs Up

Pre-existing files or symlinks are backed up once under `yubikey-ssh-askpass/.state/backups/` so `disable` can restore them cleanly:

- **macOS**:
  - Builds, verifies (`codesign --verify --deep --strict`), and atomically installs `~/.local/libexec/YubiKeyAskpass.app`.
  - Copies `macos/yubikey-ssh-agent-start` and `macos/yubikey-git-ssh-sign` (`0700`) into `~/.local/libexec/`.
  - Symlinks `~/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist` → `yubikey-ssh-askpass/macos/com.user.homebrew-ssh-agent.plist`.
  - Reloads `gui/$UID/com.user.homebrew-ssh-agent` (`launchctl bootout` → `bootstrap` → `kickstart -k`), serving `~/.ssh/agent.sock`.
- **Linux**:
  - Symlinks `linux/yubikey-ssh-askpass` and `linux/yubikey-tmux-sync` → `~/.local/libexec/`.
  - Symlinks `linux/ssh-agent.service` → `~/.config/systemd/user/ssh-agent.service`.
  - Symlinks `linux/90-ssh-agent.conf` → `~/.config/environment.d/90-ssh-agent.conf`.
  - Symlinks `linux/gnome-keyring-ssh.desktop` → `~/.config/autostart/gnome-keyring-ssh.desktop` (disables GNOME Keyring's SSH wrapper).
  - Symlinks `linux/ssh-rc` → `~/.ssh/rc`.
  - Masks `gcr-ssh-agent.{socket,service}`, runs `systemctl --user daemon-reload`, enables `ssh-agent.service`, and sets `SSH_AUTH_SOCK=${XDG_RUNTIME_DIR}/ssh-agent.sock` in `systemd --user`.

### Testing Real Workflows During Evaluation

#### macOS

```bash
# 1. Confirm the LaunchAgent is running and ~/.ssh/id_ed25519_sk_git autoloaded
/opt/homebrew/bin/ssh-add -l

# 2. Optional: load the yk-load helper into your current shell without editing packages/
source ~/dotfiles/yubikey-ssh-askpass/shared/zshenv.local.zsh
source ~/dotfiles/yubikey-ssh-askpass/shared/02-ssh.zsh

# 3. Test real SSH authentication (triggers the Gruvbox Dark modal)
/opt/homebrew/bin/ssh -T git@github.com

# 4. Test Git SSH commit signing via yubikey-git-ssh-sign without editing gitconfig
git -c gpg.ssh.program="$HOME/.local/libexec/yubikey-git-ssh-sign" commit --allow-empty -S -m "test yubikey modal"
```

#### Linux

> **Evaluation socket note:** Your current `packages/ssh/.config/zsh/zsh.conf.d/02-ssh.zsh` sets `export SSH_AUTH_SOCK="$HOME/.ssh/agent.sock"`, whereas the isolated `ssh-agent.service` serves `${XDG_RUNTIME_DIR}/ssh-agent.sock` (and `~/.ssh/tmux-agent.sock` inside `tmux`). While evaluating via `manage.sh enable` *before* promoting `shared/*` into `packages/ssh/`, source the updated shell hooks in your test shell:

```bash
# 1. Point the current shell at the isolated systemd ssh-agent & load yk-load
source ~/dotfiles/yubikey-ssh-askpass/shared/zshenv.local.zsh
source ~/dotfiles/yubikey-ssh-askpass/shared/02-ssh.zsh

# 2. Verify the systemd user service and loaded FIDO2 key
systemctl --user status ssh-agent.service
ssh-add -l    # or run `yk-load` if the stub was not present when the agent started

# 3. Test real SSH auth, Git commit signing, and forwarded-agent tmux sync
ssh -T git@github.com
git commit --allow-empty -S -m "test yubikey modal"
```

### One-Command Clean Revert

```bash
# Restore your previous LaunchAgent / systemd unit, symlinks, and libexec files
./yubikey-ssh-askpass/manage.sh disable

# Optional: remove the entire isolated directory after disabling
rm -rf ~/dotfiles/yubikey-ssh-askpass
```

---

## Step 3 — Permanent Dotfiles & GNU Stow Integration (macOS & Linux)

Once evaluation looks good and you are ready to promote this into your main dotfiles repo (`packages/*` + `setup.sh`):

> **First:** If temporary evaluation mode is active, run `./yubikey-ssh-askpass/manage.sh disable` so `.state/backups/` is cleanly restored and removed before restowing with `setup.sh`.

### File-by-File Mapping

| Isolated Source (`yubikey-ssh-askpass/`) | Target in Dotfiles Repo | Stowed `$HOME` Target | Mode | Scope |
| :--- | :--- | :--- | :---: | :--- |
| `build.sh`, `macos/Info.plist`, `macos/Sources/*.swift` | `scripts/yubikey-askpass/` *(outside `packages/`)* | Built into `~/.local/libexec/YubiKeyAskpass.app` | `0700` | macOS personal |
| `macos/yubikey-ssh-agent-start` | `packages/yubikey/.local/libexec/yubikey-ssh-agent-start` | `~/.local/libexec/yubikey-ssh-agent-start` | `0700` | macOS personal |
| `macos/yubikey-git-ssh-sign` | `packages/yubikey/.local/libexec/yubikey-git-ssh-sign` | `~/.local/libexec/yubikey-git-ssh-sign` | `0700` | macOS personal |
| `macos/com.user.homebrew-ssh-agent.plist` | `packages/yubikey/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist` | `~/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist` | `0644` | macOS personal |
| `macos/config_darwin` | `packages/yubikey/.ssh/config_darwin` | `~/.ssh/config_darwin` | `0600` | macOS personal |
| `macos/git_config_signing_darwin` | `packages/yubikey/.config/github/git_config_signing_darwin` | `~/.config/github/git_config_signing_darwin` | `0644` | macOS personal *(use `/usr/local/bin/ssh` on Intel Macs)* |
| `linux/yubikey-ssh-askpass` | `packages/linux/.local/libexec/yubikey-ssh-askpass` | `~/.local/libexec/yubikey-ssh-askpass` | `0700` | Linux personal |
| `linux/yubikey-tmux-sync` | `packages/linux/.local/libexec/yubikey-tmux-sync` | `~/.local/libexec/yubikey-tmux-sync` | `0700` | Linux personal |
| `linux/ssh-rc` | `packages/linux/.ssh/rc` | `~/.ssh/rc` | `0700` | Linux personal |
| `linux/ssh-agent.service` | `packages/linux/.config/systemd/user/ssh-agent.service` | `~/.config/systemd/user/ssh-agent.service` | `0644` | Linux personal |
| `linux/90-ssh-agent.conf` | `packages/linux/.config/environment.d/90-ssh-agent.conf` | `~/.config/environment.d/90-ssh-agent.conf` | `0644` | Linux personal |
| `linux/gnome-keyring-ssh.desktop` | `packages/linux/.config/autostart/gnome-keyring-ssh.desktop` | `~/.config/autostart/gnome-keyring-ssh.desktop` | `0644` | Linux personal |
| `shared/zshenv.local.zsh` | `packages/ssh/.config/zsh/zshenv.local.zsh` | `~/.config/zsh/zshenv.local.zsh` | `0644` | Personal macOS + Linux |
| `shared/02-ssh.zsh` | `packages/ssh/.config/zsh/zsh.conf.d/02-ssh.zsh` | `~/.config/zsh/zsh.conf.d/02-ssh.zsh` | `0644` | Personal macOS + Linux |
| `shared/ssh_config.snippet` | Merge into `packages/ssh/.ssh/config` | `~/.ssh/config` | `0600` | Personal macOS + Linux |
| `shared/git_config.snippet` (part 2) | Append to `packages/ssh/.config/github/git_config_signing` | `~/.config/github/git_config_signing` | `0644` | Personal macOS + Linux |
| `shared/git_config.snippet` (part 1) | Create `packages/common/.config/git/config` | `~/.config/git/config` | `0644` | All machines |
| `shared/tmux.conf.snippet` | Insert into `packages/common/.config/tmux/tmux.conf` | `~/.config/tmux/tmux.conf` | `0644` | All machines |

### Step-by-Step Integration Checklist

1. **Keep Swift build sources outside stowed `packages/`**:
   - Move `build.sh`, `macos/Info.plist`, and `macos/Sources/*.swift` into a non-stowed folder such as `scripts/yubikey-askpass/` so GNU Stow never symlinks raw `.swift` files into `$HOME`.
2. **Update `packages/ssh/`** *(personal macOS + Linux; skipped on `--corp`)*:
   - Place `shared/zshenv.local.zsh` at `packages/ssh/.config/zsh/zshenv.local.zsh` (**never** in `packages/common/`, so `--corp` machines never load personal SSH agent settings).
   - Replace `packages/ssh/.config/zsh/zsh.conf.d/02-ssh.zsh` with `shared/02-ssh.zsh` (guarded by `_YUBIKEY_SSH_ENV_LOADED` so Homebrew `PATH` is never re-prepended ahead of Nix after `01-platform.zsh`).
   - Merge `shared/ssh_config.snippet` into `packages/ssh/.ssh/config`, keeping `Host *` + `Include ~/.ssh/config_darwin` at the very bottom (OpenSSH is first-match-wins; missing `config_darwin` on Linux is silently ignored).
   - Append the `[include]` block from `shared/git_config.snippet` (`path = ~/.config/github/git_config_signing_darwin`) to the bottom of `packages/ssh/.config/github/git_config_signing`.
3. **Update `packages/yubikey/`** *(personal macOS only)*:
   - Unstow and delete legacy `packages/yubikey/.ssh/{sk-askpass,sk-helper-wrapper,ssh-agent-start}`.
   - Copy `macos/yubikey-ssh-agent-start` and `macos/yubikey-git-ssh-sign` (`chmod 700`) into `packages/yubikey/.local/libexec/`.
   - Replace `packages/yubikey/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist` with `macos/com.user.homebrew-ssh-agent.plist`.
   - Copy `macos/config_darwin` (`chmod 600`) to `packages/yubikey/.ssh/config_darwin` and `macos/git_config_signing_darwin` to `packages/yubikey/.config/github/git_config_signing_darwin` (on Intel x86_64 Macs with Homebrew under `/usr/local`, change `sshCommand` in `git_config_signing_darwin` to `/usr/local/bin/ssh`).
4. **Update `packages/linux/`** *(personal Linux only)*:
   - Replace `packages/linux/.ssh/rc` with `linux/ssh-rc` (`chmod 700`).
   - Copy `linux/yubikey-ssh-askpass` and `linux/yubikey-tmux-sync` (`chmod 700`) into `packages/linux/.local/libexec/`.
   - Copy `linux/ssh-agent.service`, `linux/90-ssh-agent.conf`, and `linux/gnome-keyring-ssh.desktop` into `.config/systemd/user/`, `.config/environment.d/`, and `.config/autostart/` respectively.
5. **Update `packages/common/`** *(all machines — safe conditional hooks)*:
   - Append `[[ -r "$ZDOTDIR/zshenv.local.zsh" ]] && source "$ZDOTDIR/zshenv.local.zsh"` to `packages/common/.zshenv`.
   - Create `packages/common/.config/git/config` containing `[include]` / `path = ~/.config/github/git_config_global` so macOS GUI apps/IDEs that do not load `.zshenv` still inherit your Git signing wrapper.
   - Insert `shared/tmux.conf.snippet` into `packages/common/.config/tmux/tmux.conf` **above** the bottom `run '~/.local/share/tmux/plugins/tpm/tpm'` line.
6. **Update `setup.sh` lifecycle**:
   - **Prevent Stow tree-folding**: Pre-create `mkdir -p "$HOME/.ssh" "$HOME/.local/libexec" && chmod 700 "$HOME/.ssh" "$HOME/.local/libexec"` *before* running `stow` so Stow links individual files instead of folding `~/.ssh` or `~/.local/libexec` into a directory symlink.
   - **Broaden Linux check**: Change `linux-gnu*)` matches in `resolve_packages()` and `install()` to `linux*)`.
   - **`post_install_darwin_personal()`**:
     - Enforce OpenSSH `StrictModes`-safe permissions after fresh `git clone`s (since Git does not preserve `0600`/`0700` under `umask 0002`):
       ```bash
       chmod 700 "$HOME/.ssh" "$DOTFILES_DIR/packages/yubikey/.local/libexec/"*
       chmod 600 "$DOTFILES_DIR/packages/ssh/.ssh/config" "$DOTFILES_DIR/packages/yubikey/.ssh/config_darwin"
       ```
     - Compile, sign (`--options runtime`), verify, and atomically swap `YubiKeyAskpass.app` into `~/.local/libexec/YubiKeyAskpass.app` (`chmod -R go-rwx`).
     - Clear any stale global launchd vars and reload via modern `launchctl`:
       ```bash
       launchctl unsetenv SSH_ASKPASS SSH_ASKPASS_REQUIRE SSH_SK_HELPER 2>/dev/null || true
       launchctl bootout "gui/$(id -u)/com.user.homebrew-ssh-agent" 2>/dev/null || true
       launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.user.homebrew-ssh-agent.plist"
       launchctl kickstart -k "gui/$(id -u)/com.user.homebrew-ssh-agent"
       ```
   - **`post_install_linux_personal()`**:
     - Enforce OpenSSH `StrictModes`-safe permissions after fresh `git clone`s and remove any legacy `~/.ssh/agent.sock` symlink (only if it is a symlink):
       ```bash
       chmod 700 "$HOME/.ssh" "$DOTFILES_DIR/packages/linux/.ssh/rc" "$DOTFILES_DIR/packages/linux/.local/libexec/"*
       chmod 600 "$DOTFILES_DIR/packages/ssh/.ssh/config"
       [[ -L "$HOME/.ssh/agent.sock" ]] && rm -f "$HOME/.ssh/agent.sock"
       ```
     - Mask GNOME's competing agent, enable the user unit, update the live `systemd --user` environment, and seed `~/.ssh/tmux-agent.sock`:
       ```bash
       systemctl --user mask gcr-ssh-agent.socket gcr-ssh-agent.service 2>/dev/null || true
       systemctl --user daemon-reload
       systemctl --user enable --now ssh-agent.service
       systemctl --user unset-environment SSH_ASKPASS SSH_ASKPASS_REQUIRE 2>/dev/null || true
       systemctl --user set-environment "SSH_AUTH_SOCK=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/ssh-agent.sock" 2>/dev/null || true
       [[ -x "$HOME/.local/libexec/yubikey-tmux-sync" ]] && "$HOME/.local/libexec/yubikey-tmux-sync" >/dev/null 2>&1 || true
       ```
   - **`clean()` (`./setup.sh --clean`)**:
     - On macOS: `launchctl bootout "gui/$(id -u)/com.user.homebrew-ssh-agent" 2>/dev/null || true`, `launchctl unsetenv SSH_ASKPASS SSH_ASKPASS_REQUIRE SSH_SK_HELPER 2>/dev/null || true`, and `rm -rf "$HOME/.local/libexec/YubiKeyAskpass.app"`.
     - On Linux:
       ```bash
       systemctl --user disable --now ssh-agent.service 2>/dev/null || true
       systemctl --user unmask gcr-ssh-agent.socket gcr-ssh-agent.service 2>/dev/null || true
       systemctl --user unset-environment SSH_AUTH_SOCK SSH_ASKPASS SSH_ASKPASS_REQUIRE 2>/dev/null || true
       rm -f "$HOME/.ssh/tmux-agent.sock" "$HOME/.ssh/forwarded-agent.sock"
       ```
7. **Apply & verify**:
   ```bash
   ./setup.sh --dry-run   # preview Stow links
   ./setup.sh             # apply personal install
   ```

---

## Theming & Adding Custom / Dynamic Theme Support (macOS & Linux)

### Current Built-In Theme (`Gruvbox Dark`)

Both platforms intentionally ship with a single compiled/built-in **Gruvbox Dark** palette and font stack (`"JetBrainsMono Nerd Font"`, `"JetBrainsMono NF"`, `"JetBrains Mono"`, falling back to system monospace) so previews and live prompts match 1:1 with **zero runtime config-file I/O** inside a security-critical credential prompt:

| Platform / Backend | Where the Theme Lives | How It Renders |
| :--- | :--- | :--- |
| **macOS** (`PromptCardView` + `OverlayWindow`) | `ThemeStyle.gruvboxDark` in `macos/Sources/PromptAndTheme.swift` | Native AppKit `NSColor` (`sRGB`) + `NSFontManager` monospace lookup |
| **Linux Tiers 2 & 3** (Non-GNOME Wayland `GtkLayerShell` & X11) | `GRUVBOX_DARK_THEME` + `build_gtk_css()` in `linux/yubikey-ssh-askpass` | Validated GTK3 CSS (`Gtk.CssProvider`) with identical hex tokens & font stack |
| **Linux Tier 1** (GNOME Wayland & X11) | `GcrPromptRunner` in `linux/yubikey-ssh-askpass` | Delegates to `org.gnome.keyring.SystemPrompter` (Mutter native `ModalDialog`), which intentionally follows the active **GNOME Shell theme** rather than application CSS |

### Option 1: Swapping or Adding Built-In Presets (Recommended — Zero File-I/O Surface)

To switch the palette or support a small allowlist of presets without reintroducing runtime file parsing:

1. **macOS**: Add or edit a computed `static var` preset on `ThemeStyle` in `macos/Sources/PromptAndTheme.swift` (e.g., `ThemeStyle.gruvboxDark`, `ThemeStyle.catppuccinMocha`, or native AppKit semantic colors `.windowBackgroundColor` / `.labelColor` / `.controlAccentColor`), then rebuild with `./yubikey-ssh-askpass/build.sh` and verify via `./yubikey-ssh-askpass/preview.sh render`.
2. **Linux (Tiers 2 & 3)**: Add or edit a frozen `ThemeSpec` alongside `GRUVBOX_DARK_THEME` in `linux/yubikey-ssh-askpass` and pass it to `build_gtk_css()`. Keep `build_gtk_css()`'s `SAFE_HEX_RE`, `SAFE_RGBA_RE`, and `SAFE_FONT_RE` assertions intact.

### Option 2: Adding Dynamic Terminal / Config-File Theming Later (macOS & Linux)

If you later want the prompt to follow a terminal config (e.g., `~/.config/ghostty/config`) or a dedicated `~/.config/yubikey-ssh-askpass/theme.conf` at runtime:

1. **Hook points**:
   - **macOS**: Replace `ThemeStyle.gruvboxDark` references in `macos/Sources/AppMainAndTests.swift` with a `ThemeStyle.resolve(cliMode:)` loader that parses your config and falls back to `ThemeStyle.gruvboxDark` (or macOS semantic colors) on any missing/malformed input. Rebuild with `./yubikey-ssh-askpass/build.sh`.
   - **Linux**: Replace `theme = GRUVBOX_DARK_THEME` in `main()` of `linux/yubikey-ssh-askpass` with a loader returning a `ThemeSpec` (falling back to `GRUVBOX_DARK_THEME` or minimal `@borders` / `@error_color` GTK classes). Note that GNOME Tier 1 (`Gcr.SystemPrompt`) will still use the GNOME Shell theme unless bypassed.
2. **Security & dotfiles checklist (do not skip)**:
   - **GNU Stow symlink support**: Do **not** pass `O_NOFOLLOW` when opening `~/.config/...` dotfiles directly, or resolve the target via `realpath()` first. When `~/.config/ghostty/` already exists as a real directory, GNU Stow creates `~/.config/ghostty/config` as a file symlink (`ELOOP` under `O_NOFOLLOW`), silently breaking live theming.
   - **Safe non-blocking POSIX reads**: Always open config and theme files with `O_RDONLY | O_NONBLOCK`, then inspect `fstat(fd)` to require `S_ISREG(st_mode)`, `st_uid in (getuid(), 0)`, `0 <= st_size <= 262_144`, and reject NUL bytes (`0x00`). This prevents FIFO hangs, `/dev/zero` OOM DoS, and reading another user's file even when following Stow symlinks.
   - **Path-traversal & CSS-injection defenses**: Reject theme names containing `/`, `\`, `..`, NUL, or a leading `.`; validate every parsed hex color (`SAFE_HEX_RE`) and font family (`SAFE_FONT_RE`) before interpolating into GTK CSS.
   - **Anti-phishing color invariant**: Keep `danger` mapped to an unmistakable red (`#fb4934` / `NSColor.systemRed` / `@error_color`) — never let it fall back to `accent`, so untrusted/remote prompt warnings always stand out.
   - **Caller-environment isolation**: Ignore config-path override environment variables (such as `GHOSTTY_CONFIG_PATH`) unless `YUBIKEY_ASKPASS_CLI=1` is set so an untrusted SSH environment cannot redirect file reads.

---

## Troubleshooting & Diagnostics

### macOS

- **Unified secret-free logs**:
  ```bash
  log show --last 5m --predicate 'subsystem == "com.grimreaper.yubikey-askpass"'
  ```
- **Inspect LaunchAgent status & socket**:
  ```bash
  launchctl print "gui/$(id -u)/com.user.homebrew-ssh-agent"
  ls -la ~/.ssh/agent.sock
  ```
- **Verify OpenSSH config precedence (`Host *` + `Include ~/.ssh/config_darwin`)**:
  ```bash
  /opt/homebrew/bin/ssh -G github.com | grep -E '^(identityagent|securitykeyprovider|addkeystoagent|identitiesonly|forwardagent)'
  ```
- **Red "Secure Keyboard Input unavailable — protection degraded" banner in PIN mode**: Another process currently holds macOS `EnableSecureEventInput` (commonly iTerm2's *Secure Keyboard Entry* menu toggle, a browser password field, or a password manager popup). Close/toggle that app and click **Retry** inside the modal.

### Linux

- **Inspect systemd user agent logs**:
  ```bash
  journalctl --user -u ssh-agent.service -n 50 --no-pager
  ```
- **Wayland fails closed (`Wayland modal lock unavailable`)**: On GNOME install `gir1.2-gcr-4` (or `gir1.2-gcr-3`); on Sway, Hyprland, KDE, or River install `gir1.2-gtklayershell-0.1` (`gtk-layer-shell`). The helper intentionally refuses to fall back to an unfocused floating Wayland window.
- **Forwarded SSH agent stale inside `tmux`**: Run `~/.local/libexec/yubikey-tmux-sync` (or detach and reattach `tmux` once `shared/tmux.conf.snippet` is active) and check `ls -la ~/.ssh/forwarded-agent.sock ~/.ssh/tmux-agent.sock`.

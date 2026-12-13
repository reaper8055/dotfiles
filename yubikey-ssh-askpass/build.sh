#!/usr/bin/env bash
# build.sh — Compile & atomically stage/sign the isolated macOS Swift 6 YubiKeyAskpass.app bundle
# (6 single-module files with -whole-module-optimization & Hardened Runtime)
# and syntax-check all macOS, Linux, and shared scripts.
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
BUILD_DIR="$ROOT_DIR/build"
APP_DIR="$BUILD_DIR/YubiKeyAskpass.app"
MACOS_BIN="$APP_DIR/Contents/MacOS/yubikey-ssh-askpass"
PLIST_SRC="$ROOT_DIR/macos/Info.plist"
SWIFT_SRCS=(
    "$ROOT_DIR/macos/Sources/Lifecycle.swift"
    "$ROOT_DIR/macos/Sources/ProcessAndPinSecurity.swift"
    "$ROOT_DIR/macos/Sources/PromptAndTheme.swift"
    "$ROOT_DIR/macos/Sources/ModalViews.swift"
    "$ROOT_DIR/macos/Sources/AskpassController.swift"
    "$ROOT_DIR/macos/Sources/AppMainAndTests.swift"
)

info() { printf '\033[0;34m[build]\033[0m %s\n' "$*"; }
ok()   { printf '\033[0;32m[ok]\033[0m    %s\n' "$*"; }
err()  { printf '\033[0;31m[err]\033[0m   %s\n' "$*" >&2; }

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    err "Do not run build.sh as root (sudo); build artifacts must be owned by your user account"
    exit 1
fi

chmod 700 \
    "$ROOT_DIR/macos/yubikey-ssh-agent-start" \
    "$ROOT_DIR/macos/yubikey-git-ssh-sign" \
    "$ROOT_DIR/linux/yubikey-ssh-askpass" \
    "$ROOT_DIR/linux/yubikey-tmux-sync" \
    "$ROOT_DIR/linux/ssh-rc"
chmod 600 "$ROOT_DIR/macos/config_darwin"

# 1. Compile, sign, and verify macOS Swift 6 .app bundle in a staging dir before atomic swap
if [[ "$OSTYPE" == darwin* ]]; then
    [[ -x /usr/bin/xcrun ]] || { err "/usr/bin/xcrun not found (install Xcode Command Line Tools)"; exit 1; }

    # Sanitize environment so direnv / nix-shell SDKROOT, DEVELOPER_DIR,
    # CODESIGN_ALLOCATE, and Nix clang/cctools wrappers never clash with Apple's Swift toolchain.
    CLEAN_APPLE_ENV=(
        env -i
        HOME="$HOME"
        USER="${USER:-$(/usr/bin/id -un)}"
        TMPDIR="${TMPDIR:-/tmp}"
        PATH="/usr/bin:/bin:/usr/sbin:/sbin"
    )
    SDK_PATH="$("${CLEAN_APPLE_ENV[@]}" /usr/bin/xcrun --sdk macosx --show-sdk-path)"
    ARCH="$(/usr/bin/uname -m)"
    TARGET="${ARCH}-apple-macosx14.0"
    MODULE_CACHE="${SWIFT_MODULE_CACHE:-$BUILD_DIR/.swift-module-cache}"

    mkdir -p "$BUILD_DIR" "$MODULE_CACHE"
    chmod 700 "$BUILD_DIR" "$MODULE_CACHE"

    STAGE_APP="$BUILD_DIR/.YubiKeyAskpass.app.staging.$$"
    OLD_APP="$BUILD_DIR/.YubiKeyAskpass.app.old.$$"
    rm -rf "$STAGE_APP" "$OLD_APP" 2>/dev/null || true
    trap 'rm -rf "$STAGE_APP" "$OLD_APP" 2>/dev/null || true' EXIT

    mkdir -p "$STAGE_APP/Contents/MacOS"
    STAGE_BIN="$STAGE_APP/Contents/MacOS/yubikey-ssh-askpass"

    info "Compiling macos/Sources/*.swift ($TARGET, Swift 6, -wmo, -warnings-as-errors)..."
    "${CLEAN_APPLE_ENV[@]}" /usr/bin/xcrun --sdk macosx swiftc \
        -sdk "$SDK_PATH" \
        -module-cache-path "$MODULE_CACHE" \
        -module-name YubiKeyAskpass \
        -O \
        -whole-module-optimization \
        -warnings-as-errors \
        -target "$TARGET" \
        -swift-version 6 \
        -parse-as-library \
        "${SWIFT_SRCS[@]}" \
        -o "$STAGE_BIN"

    chmod 700 "$STAGE_BIN"
    cp "$PLIST_SRC" "$STAGE_APP/Contents/Info.plist"
    chmod 600 "$STAGE_APP/Contents/Info.plist"
    chmod -R go-rwx "$STAGE_APP"

    info "Ad-hoc signing YubiKeyAskpass.app (Hardened Runtime)..."
    "${CLEAN_APPLE_ENV[@]}" /usr/bin/codesign --force --options runtime --sign - "$STAGE_APP" >/dev/null 2>&1
    "${CLEAN_APPLE_ENV[@]}" /usr/bin/codesign --verify --deep --strict "$STAGE_APP"

    # Atomic swap of signed & verified bundle (prevents unsigned-window races and vnode CS SIGKILL)
    if [[ -e "$APP_DIR" && ! -O "$APP_DIR" ]]; then
        err "$APP_DIR is not owned by $(id -un); remove it once with: sudo rm -rf '$APP_DIR'"
        exit 1
    fi
    if [[ -d "$APP_DIR" ]]; then
        mv "$APP_DIR" "$OLD_APP"
    fi
    mv "$STAGE_APP" "$APP_DIR"
    rm -rf "$OLD_APP" 2>/dev/null \
        || printf '\033[0;33m[warn]\033[0m   Could not remove old bundle %s (remove with sudo rm -rf)\n' "$OLD_APP" >&2
    trap - EXIT
    ok "Built & signed (Hardened Runtime): $MACOS_BIN"
else
    info "Non-macOS host ($OSTYPE): skipping Swift bundle build"
fi

# 2. Syntax-check POSIX sh / bash / zsh / Python scripts
info "Syntax-checking shell & Python scripts..."
sh -n "$ROOT_DIR/macos/yubikey-ssh-agent-start"
sh -n "$ROOT_DIR/macos/yubikey-git-ssh-sign"
sh -n "$ROOT_DIR/linux/yubikey-tmux-sync"
sh -n "$ROOT_DIR/linux/ssh-rc"

bash -n "$ROOT_DIR/build.sh"
bash -n "$ROOT_DIR/preview.sh"
bash -n "$ROOT_DIR/test.sh"
bash -n "$ROOT_DIR/manage.sh"

if command -v zsh >/dev/null 2>&1; then
    zsh -n "$ROOT_DIR/shared/zshenv.local.zsh"
    zsh -n "$ROOT_DIR/shared/02-ssh.zsh"
fi

if command -v python3 >/dev/null 2>&1; then
    TMP_PYCACHE="$(mktemp -d "${TMPDIR:-/tmp}/yubikey-pycache.XXXXXX")"
    trap 'rm -rf "$TMP_PYCACHE"' EXIT
    python3 -I -B -c 'import py_compile, sys; py_compile.compile(sys.argv[1], cfile=sys.argv[2], doraise=True)' \
        "$ROOT_DIR/linux/yubikey-ssh-askpass" "$TMP_PYCACHE/askpass.pyc"
    rm -rf "$TMP_PYCACHE"
    trap - EXIT
fi

ok "All syntax checks passed"

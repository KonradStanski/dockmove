#!/bin/sh
set -eu

OWNER="${DOCKMOVE_OWNER:-KonradStanski}"
REPO="${DOCKMOVE_REPO:-dockmove}"
INSTALL_ROOT="${DOCKMOVE_INSTALL_ROOT:-$HOME/.local/opt/dockmove}"
BIN_DIR="${DOCKMOVE_BIN_DIR:-$HOME/.local/bin}"
ASSET_SUFFIX="macos-arm64.tar.gz"

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "missing required command: $1"
}

need_cmd curl
need_cmd tar

[ "$(uname -s)" = "Darwin" ] || fail "dockmove only supports macOS"
[ "$(uname -m)" = "arm64" ] || fail "this build currently supports Apple Silicon only"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

API_URL="https://api.github.com/repos/$OWNER/$REPO/releases/latest"
ASSET_URL="$(curl -fsSL "$API_URL" | awk -F'"' '/browser_download_url/ && /'"$ASSET_SUFFIX"'/ { print $4; exit }')"
[ -n "$ASSET_URL" ] || fail "could not find a release asset ending in $ASSET_SUFFIX"

ARCHIVE="$TMP_DIR/dockmove.tar.gz"
curl -fL "$ASSET_URL" -o "$ARCHIVE"

mkdir -p "$INSTALL_ROOT" "$BIN_DIR"
tar -xzf "$ARCHIVE" -C "$TMP_DIR"

PACKAGE_DIR="$(find "$TMP_DIR" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
[ -n "$PACKAGE_DIR" ] || fail "release archive did not contain a package directory"

cp "$PACKAGE_DIR/dockmove" "$INSTALL_ROOT/dockmove"
cp "$PACKAGE_DIR/dockmove-payload.dylib" "$INSTALL_ROOT/dockmove-payload.dylib"
cp "$PACKAGE_DIR/README.md" "$INSTALL_ROOT/README.md"
cp "$PACKAGE_DIR/LICENSE" "$INSTALL_ROOT/LICENSE"

chmod 755 "$INSTALL_ROOT/dockmove"
chmod 755 "$INSTALL_ROOT/dockmove-payload.dylib"
ln -sf "$INSTALL_ROOT/dockmove" "$BIN_DIR/dockmove"

xattr -dr com.apple.quarantine "$INSTALL_ROOT" 2>/dev/null || true
codesign -s - --force "$INSTALL_ROOT/dockmove" >/dev/null 2>&1 || true
codesign -s - --force "$INSTALL_ROOT/dockmove-payload.dylib" >/dev/null 2>&1 || true

printf '\nInstalled dockmove to %s\n' "$INSTALL_ROOT"
printf 'Binary symlink: %s/dockmove\n' "$BIN_DIR"

cat <<'EOF'

No SIP changes or Dock injection are required on current macOS.

Recommended Mission Control settings:
  - Displays have separate Spaces = On
  - Automatically rearrange Spaces based on most recent use = Off

Try:
  dockmove list-apps
  dockmove list-spaces
  dockmove list-windows
  dockmove move-frontmost --space-index 2
  dockmove move-window --window-id <id> --space-id <sid>

The legacy `sudo dockmove inject` path is retained only as a fallback when the
normal WindowServer bridge is unavailable.
EOF

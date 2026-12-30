#!/usr/bin/env bash
# Install bledropd for the current user (binary + .desktop + optional login enable).
# Works from a source tree or from a package.sh tarball (bin/bledropd beside this script).
# Distro packages should install under /usr and ship bledrop.service instead.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
PREFIX="${PREFIX:-$HOME/.local}"
BIN_DIR="$PREFIX/bin"
DESKTOP_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
ENABLE_LOGIN="${ENABLE_LOGIN:-0}"

mkdir -p "$BIN_DIR" "$DESKTOP_DIR"

if [[ -x "$ROOT/bin/bledropd" ]]; then
  BIN="$ROOT/bin/bledropd"
elif [[ -x "$ROOT/target/release/bledropd" ]]; then
  BIN="$ROOT/target/release/bledropd"
elif command -v cargo >/dev/null 2>&1 && [[ -f "$ROOT/Cargo.toml" ]]; then
  (cd "$ROOT" && cargo build --release)
  BIN="$ROOT/target/release/bledropd"
else
  echo "No bledropd binary found (expected $ROOT/bin/bledropd or a cargo build)." >&2
  exit 1
fi

install -m 755 "$BIN" "$BIN_DIR/bledropd"

DESKTOP_SRC="$ROOT/bledrop.desktop"
[[ -f "$DESKTOP_SRC" ]] || DESKTOP_SRC="$ROOT/applications/bledrop.desktop"
if [[ ! -f "$DESKTOP_SRC" ]]; then
  echo "Missing bledrop.desktop beside install.sh" >&2
  exit 1
fi

# Exec= must be absolute so trayless launchers find it without PATH hacks.
sed "s|^Exec=bledropd|Exec=$BIN_DIR/bledropd|" "$DESKTOP_SRC" >"$DESKTOP_DIR/bledrop.desktop"
chmod 644 "$DESKTOP_DIR/bledrop.desktop"
# The tray, the notifications and the app menu all look the mark up by name.
ICON_SRC="$ROOT/data"
[[ -f "$ICON_SRC/bledrop.svg" ]] || ICON_SRC="$ROOT/icons"
ICON_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor"
install -Dm644 "$ICON_SRC/bledrop.svg" "$ICON_DIR/scalable/apps/bledrop.svg"
for icon in bledrop-symbolic bledrop-off-symbolic; do
  install -Dm644 "$ICON_SRC/$icon.svg" "$ICON_DIR/symbolic/apps/$icon.svg"
done
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -q -t "$ICON_DIR" >/dev/null 2>&1 || true
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$DESKTOP_DIR" >/dev/null 2>&1 || true

echo "Installed $BIN_DIR/bledropd"
echo "Desktop entry: $DESKTOP_DIR/bledrop.desktop"
echo "Run: $BIN_DIR/bledropd"
echo "State: ~/.config/bledrop (device_id, pairs.json)"

if [[ "$ENABLE_LOGIN" == "1" ]]; then
  "$BIN_DIR/bledropd" login on
  echo "Start at login: enabled (systemctl --user status bledrop.service)"
else
  echo "Optional login start: bledropd login on   (or ENABLE_LOGIN=1 $0)"
fi

#!/usr/bin/env bash
# Lay out an installed bledropd under DESTDIR, as every package format here ships it.
#   stage.sh BINARY DESTDIR [PREFIX]      PREFIX defaults to /usr
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$1"
DEST="$2"
PREFIX="${3:-/usr}"
SHARE="$DEST$PREFIX/share"
install -Dm755 "$BIN" "$DEST$PREFIX/bin/bledropd"
install -Dm644 "$ROOT/bledrop.desktop" "$SHARE/applications/bledrop.desktop"
install -Dm644 "$ROOT/bledrop.service" "$DEST$PREFIX/lib/systemd/user/bledrop.service"
install -Dm644 "$ROOT/data/bledrop.svg" "$SHARE/icons/hicolor/scalable/apps/bledrop.svg"
for icon in bledrop-symbolic bledrop-off-symbolic; do
  install -Dm644 "$ROOT/data/$icon.svg" "$SHARE/icons/hicolor/symbolic/apps/$icon.svg"
done
install -Dm644 "$ROOT/../../LICENSE" "$SHARE/licenses/bledrop/LICENSE"

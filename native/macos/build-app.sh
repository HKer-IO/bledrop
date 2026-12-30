#!/usr/bin/env bash
# Build a runnable Sidepass.app (unsigned; Gatekeeper may require Open Anyway).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$ROOT/../.." && pwd)"
OUT="${1:-$ROOT/dist/Sidepass.app}"
CONFIG="${CONFIG:-release}"

"$REPO/scripts/mac-core.sh"
cd "$ROOT"
swift build -c "$CONFIG" --product Bledrop
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Bledrop"

rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp "$BIN" "$OUT/Contents/MacOS/Bledrop"
cp "$ROOT/Info.plist" "$OUT/Contents/Info.plist"
if [[ -f "$ROOT/Resources/AppIcon.icns" ]]; then
  cp "$ROOT/Resources/AppIcon.icns" "$OUT/Contents/Resources/AppIcon.icns"
fi
for f in StatusItem.png StatusItem@2x.png; do
  if [[ -f "$ROOT/Resources/$f" ]]; then
    cp "$ROOT/Resources/$f" "$OUT/Contents/Resources/$f"
  fi
done
chmod +x "$OUT/Contents/MacOS/Bledrop"

# Ad-hoc sign so TCC / notifications attribute to the bundle.
codesign --force --deep --sign - "$OUT"

echo "Built $OUT"
echo "Install: ./install.sh"
echo "State: ~/.config/bledrop (device_id, pairs.json)"
echo "Repo: $REPO"

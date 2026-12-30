#!/usr/bin/env bash
# Install Sidepass.app into /Applications (builds first if needed).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_SRC="$ROOT/dist/Sidepass.app"
DEST="/Applications/Sidepass.app"
# The same app under its earlier names, which would otherwise stay behind as a second copy.
OLD=("/Applications/Bledrop.app" "/Applications/Nearlink.app")

if [[ ! -d "$APP_SRC" ]]; then
  "$ROOT/build-app.sh" "$APP_SRC"
fi

# Start at login (SMAppService) requires a real /Applications path, not App Translocation.
# The executable is still called Bledrop.
if pgrep -xq Bledrop; then
  echo "Quit Sidepass from the menu bar, then re-run install." >&2
  exit 1
fi

rm -rf "$DEST" "${OLD[@]}"
cp -R "$APP_SRC" "$DEST"
echo "Installed $DEST"
echo "Open: open $DEST"
echo "State: ~/.config/bledrop (device_id, pairs.json)"

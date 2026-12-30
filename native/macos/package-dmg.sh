#!/usr/bin/env bash
# Build Sidepass.app and wrap it in a drag-to-Applications DMG.
#
# Default: ad-hoc signed (Gatekeeper may need Open Anyway).
# Optional notarized distribution when all of these are set:
#   BLEDROP_SIGN_IDENTITY  — "Developer ID Application: …"
#   BLEDROP_NOTARY_PROFILE — keychain profile from `xcrun notarytool store-credentials`
# Or App Store Connect API:
#   BLEDROP_NOTARY_KEY / BLEDROP_NOTARY_KEY_ID / BLEDROP_NOTARY_ISSUER
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
VERSION="${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Info.plist" 2>/dev/null || echo 0.1.0)}"
APP_OUT="$ROOT/dist/Sidepass.app"
DMG_OUT="${1:-$ROOT/dist/Sidepass-${VERSION}.dmg}"
STAGE="$ROOT/dist/dmg-stage"

"$ROOT/build-app.sh" "$APP_OUT"

sign_identity="${BLEDROP_SIGN_IDENTITY:-}"
if [[ -n "$sign_identity" ]]; then
  echo "Signing with: $sign_identity"
  codesign --force --options runtime --deep --sign "$sign_identity" "$APP_OUT"
  codesign --verify --deep --strict "$APP_OUT"
else
  echo "Ad-hoc signed only (set BLEDROP_SIGN_IDENTITY for Developer ID)."
fi

rm -rf "$STAGE"
mkdir -p "$STAGE"
cp -R "$APP_OUT" "$STAGE/Sidepass.app"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG_OUT"
hdiutil create \
  -volname "Sidepass" \
  -srcfolder "$STAGE" \
  -ov \
  -format UDZO \
  "$DMG_OUT"
rm -rf "$STAGE"

if [[ -n "$sign_identity" ]]; then
  codesign --force --sign "$sign_identity" "$DMG_OUT" || true
fi

notarize=0
if [[ -n "${BLEDROP_NOTARY_PROFILE:-}" ]]; then
  notarize=1
elif [[ -n "${BLEDROP_NOTARY_KEY:-}" && -n "${BLEDROP_NOTARY_KEY_ID:-}" && -n "${BLEDROP_NOTARY_ISSUER:-}" ]]; then
  notarize=1
fi

if [[ "$notarize" -eq 1 ]]; then
  if [[ -z "$sign_identity" ]]; then
    echo "error: notarization requires BLEDROP_SIGN_IDENTITY (Developer ID Application)" >&2
    exit 1
  fi
  echo "Submitting for notarization…"
  if [[ -n "${BLEDROP_NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$DMG_OUT" --keychain-profile "$BLEDROP_NOTARY_PROFILE" --wait
  else
    xcrun notarytool submit "$DMG_OUT" \
      --key "$BLEDROP_NOTARY_KEY" \
      --key-id "$BLEDROP_NOTARY_KEY_ID" \
      --issuer "$BLEDROP_NOTARY_ISSUER" \
      --wait
  fi
  xcrun stapler staple "$DMG_OUT"
  xcrun stapler validate "$DMG_OUT"
  echo "Notarized + stapled: $DMG_OUT"
else
  echo "DMG: $DMG_OUT"
  echo "Install: open the DMG, drag Sidepass to Applications, then open /Applications/Sidepass.app"
  echo "Note: not notarized — need Developer ID Application + notarytool credentials (see script header)."
fi

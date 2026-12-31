#!/usr/bin/env bash
# Makes the Google Play upload key, once, outside the repository.
#
#   scripts/android-upload-key.sh [keystore]     default: ~/.config/sidepass-release/upload.jks
#
# Google Play signs the app users get with its own app signing key (Play App Signing). This
# key only proves an upload came from you. Losing it is recoverable (Play Console can reset
# it); leaking it lets someone else upload as you. Keep the file and its password backed up
# somewhere other than this machine, and never commit either.
#
# keytool asks for the password. Then add the four lines this prints to
# ~/.gradle/gradle.properties, with the password you chose (docs/play-store.md).
set -euo pipefail
DEST="${1:-$HOME/.config/sidepass-release/upload.jks}"
ALIAS=upload

command -v keytool >/dev/null || { echo "android-upload-key: keytool not found: install a JDK (17 or later)" >&2; exit 1; }
if [ -e "$DEST" ]; then
  echo "android-upload-key: $DEST exists; not replacing an upload key" >&2
  exit 1
fi
mkdir -p "$(dirname "$DEST")"
chmod 700 "$(dirname "$DEST")"

keytool -genkeypair -v \
  -keystore "$DEST" -storetype PKCS12 \
  -alias "$ALIAS" -keyalg RSA -keysize 4096 -validity 10000 \
  -dname "CN=Sidepass upload key"
chmod 600 "$DEST"

cat <<EOF

Made $DEST (alias $ALIAS). Add to ~/.gradle/gradle.properties:

sidepass.upload.keystore=$DEST
sidepass.upload.storePassword=<the password you just chose>
sidepass.upload.keyAlias=$ALIAS
sidepass.upload.keyPassword=<the same password: a PKCS12 keystore has one>

Then build with scripts/android-release.sh.
EOF

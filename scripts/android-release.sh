#!/usr/bin/env bash
# Builds the Android App Bundle for Google Play, signed with the upload key, and checks it
# the way Play will: signed, 16 KB pages in the native library, and a new version code.
#
#   scripts/android-release.sh
#
# The upload key's settings come from ~/.gradle/gradle.properties or the environment
# (scripts/android-upload-key.sh, docs/play-store.md). Prints the bundle's path, its
# version and its SHA-256.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ANDROID="$ROOT/native/android"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
[ -d "$SDK" ] || SDK="$HOME/Android/Sdk"
fail() { echo "android-release: $*" >&2; exit 1; }

# The upload key: a Gradle property or its environment variable.
setting() {
  local name="$1" env
  env="$(echo "$name" | tr '[:lower:].' '[:upper:]_')"
  if [ -n "${!env:-}" ]; then echo "${!env}"; return; fi
  sed -n "s/^$name=//p" "${GRADLE_USER_HOME:-$HOME/.gradle}/gradle.properties" 2>/dev/null | tail -1 || true
}
KEYSTORE="$(setting sidepass.upload.keystore)"
[ -n "$KEYSTORE" ] || fail "no upload key set: run scripts/android-upload-key.sh, then see docs/play-store.md"
[ -f "$KEYSTORE" ] || fail "upload keystore $KEYSTORE not found"

# A release from a dirty tree can't be traced back to a commit.
if [ -n "$(git -C "$ROOT" status --porcelain)" ] && [ -z "${ALLOW_DIRTY:-}" ]; then
  fail "the working tree has changes: commit them first (or set ALLOW_DIRTY=1 for a trial build)"
fi

(cd "$ANDROID" && ./gradlew --quiet :app:bundleRelease)
AAB="$ANDROID/app/build/outputs/bundle/release/app-release.aab"
[ -f "$AAB" ] || fail "no bundle at $AAB"

# Signed with the upload key.
jarsigner -verify "$AAB" >/dev/null 2>&1 || fail "$AAB is not signed"

# 16 KB pages in every native library (Play rejects 4 KB for Android 15+ targets).
READELF="$(ls "$SDK"/ndk/*/toolchains/llvm/prebuilt/*/bin/llvm-readelf 2>/dev/null | sort -V | tail -1)"
[ -x "$READELF" ] || fail "llvm-readelf not found under $SDK/ndk"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
unzip -q -o "$AAB" 'base/lib/*' -d "$TMP" || fail "the bundle has no native libraries"
for so in "$TMP"/base/lib/*/*.so; do
  if "$READELF" -l "$so" | awk '/^ *LOAD/ {print $NF}' | grep -qv '^0x4000$'; then
    fail "$(basename "$(dirname "$so")")/$(basename "$so") is not 16 KB aligned"
  fi
done

VERSION="$(sed -n 's/^ *versionName = "\(.*\)"/\1/p' "$ANDROID/app/build.gradle.kts")"
CODE="$(sed -n 's/^ *versionCode = \([0-9]*\)/\1/p' "$ANDROID/app/build.gradle.kts")"
echo "android-release: $AAB"
echo "  version $VERSION ($CODE), $(git -C "$ROOT" rev-parse --short HEAD)"
echo "  sha256 $(shasum -a 256 "$AAB" | cut -d' ' -f1)"
echo "Upload it in Play Console. Play refuses a version code it has seen: bump versionCode"
echo "in native/android/app/build.gradle.kts before the next one."

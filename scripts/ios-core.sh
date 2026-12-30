#!/usr/bin/env bash
# Builds the Rust core as static libraries for the iPhone app (`native/ios-app/CoreLib`),
# one for devices and one for the simulator, which the app and its share extension link for v3
# through the `BledropCoreC` module.
#
#   scripts/ios-core.sh                 both
#   scripts/ios-core.sh iphoneos        one (the app's Xcode build phase passes $PLATFORM_NAME)
#
# The app's targets run it before they compile, so a stale core can no longer ship: cargo
# rebuilds only what changed, and the library is replaced only when it did change, so an
# unchanged core does not relink the app.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# rustup's cargo before any older system one: the core needs edition 2024 crates.
export PATH="$HOME/.cargo/bin:$PATH"
# Where rustup keeps its proxies elsewhere (a CI runner, a Homebrew rustup), ask it.
if ! command -v cargo >/dev/null; then
  export PATH="$(dirname "$(rustup which cargo)"):$PATH"
fi
# The app's own deployment target (project.yml), so the linker does not warn on every object.
export IPHONEOS_DEPLOYMENT_TARGET=16.0
cd "$ROOT/native/core"
OUT="$ROOT/native/ios-app/CoreLib"
for pair in aarch64-apple-ios:iphoneos aarch64-apple-ios-sim:iphonesimulator; do
  target="${pair%%:*}"
  sdk="${pair##*:}"
  if [ $# -gt 0 ] && [ "$1" != "$sdk" ]; then continue; fi
  rustup target list --installed | grep -qx "$target" || rustup target add "$target" >/dev/null
  cargo build --release --lib --target "$target"
  mkdir -p "$OUT/$sdk"
  built="target/$target/release/libbledrop_core.a"
  # Through a temporary name: the app and its extension may both run this at once.
  if ! cmp -s "$built" "$OUT/$sdk/libbledrop_core.a"; then
    tmp="$(mktemp "$OUT/$sdk/.libbledrop_core.XXXXXX")"
    cp "$built" "$tmp"
    mv -f "$tmp" "$OUT/$sdk/libbledrop_core.a"
  fi
  echo "ios-core: $OUT/$sdk/libbledrop_core.a"
done

#!/usr/bin/env bash
# Builds the Rust core as a static library for the Mac app (`native/macos/CoreLib`), which
# links it through the `BledropCoreC` module. build-app.sh runs it first.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# rustup's cargo before any older system one: the core needs edition 2024 crates.
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=13.0
cd "$ROOT/native/core"
cargo build --release --lib
OUT="$ROOT/native/macos/CoreLib"
mkdir -p "$OUT"
cp target/release/libbledrop_core.a "$OUT/"
echo "mac-core: $OUT/libbledrop_core.a"

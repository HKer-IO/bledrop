#!/usr/bin/env bash
# Builds the Rust core for Android (arm64) with its JNI entry, into the library's jniLibs,
# where the app packs it. bledrop's own Gradle build runs it before packaging (task bledropCore);
# a project that includes the library and calls `org.bledrop.Core` runs it itself.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Gradle from Android Studio runs this without the login shell's PATH.
[ -d "$HOME/.cargo/bin" ] && PATH="$HOME/.cargo/bin:$PATH"
command -v cargo >/dev/null || { echo "android-core: cargo not found: install Rust (rustup.rs) and run: rustup target add aarch64-linux-android" >&2; exit 1; }
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
NDK="${ANDROID_NDK_HOME:-$(ls -d "$SDK"/ndk/* 2>/dev/null | sort -V | tail -1)}"
[ -d "$NDK" ] || { echo "android-core: no Android NDK under $SDK/ndk: install one with the SDK Manager, or set ANDROID_NDK_HOME" >&2; exit 1; }
HOST="$(uname -s | tr '[:upper:]' '[:lower:]')-x86_64"
TC="$NDK/toolchains/llvm/prebuilt/$HOST/bin"
export CC_aarch64_linux_android="$TC/aarch64-linux-android26-clang"
export AR_aarch64_linux_android="$TC/llvm-ar"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$TC/aarch64-linux-android26-clang"
# 16 KB pages: Google Play requires it of apps targeting Android 15 and later. NDK r28 and
# later do this by default; r27 needs it asked for.
export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS="${CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS:-} -C link-arg=-Wl,-z,max-page-size=16384"
cd "$ROOT/native/core"
cargo build --release --features jni --target aarch64-linux-android --lib
OUT="$ROOT/native/android/src/main/jniLibs/arm64-v8a"
mkdir -p "$OUT"
# Only a changed library is copied, so Gradle does not pack it again for nothing.
cmp -s target/aarch64-linux-android/release/libbledrop_core.so "$OUT/libbledrop_core.so" ||
    cp target/aarch64-linux-android/release/libbledrop_core.so "$OUT/"
echo "android-core: $OUT/libbledrop_core.so"

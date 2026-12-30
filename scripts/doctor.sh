#!/usr/bin/env bash
# Says which parts of bledrop this machine can build and test, and what to install for
# the rest. Changes nothing.
#
#   scripts/doctor.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OS="$(uname -s)"
[[ -d "$HOME/.cargo/bin" ]] && export PATH="$HOME/.cargo/bin:$PATH"

if [[ -t 1 ]]; then G=$'\033[32m' Y=$'\033[33m' N=$'\033[0m'; else G='' Y='' N=''; fi
ok()   { printf '  %sok%s      %s\n' "$G" "$N" "$*"; }
miss() { printf '  %smissing%s %s\n' "$Y" "$N" "$1"; printf '          %s\n' "${@:2}"; MISSING=1; }
area() { printf '\n%s\n' "$*"; MISSING=0; }
ready() { if [[ $MISSING == 0 ]]; then printf '  => ready: %s\n' "$*"; else printf '  => not yet: %s\n' "$*"; fi; }

# "1.85.0" >= "1.85"?
at_least() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }

pkg_hint() {
  case "$OS" in
    Darwin) echo "brew install $1" ;;
    *) if command -v apt-get >/dev/null; then echo "sudo apt-get install $2"
       elif command -v pacman >/dev/null; then echo "sudo pacman -S $3"
       elif command -v dnf >/dev/null; then echo "sudo dnf install $4"
       else echo "install $1 with your package manager"; fi ;;
  esac
}

area "Shared: Rust core and host, translations, spec lint (scripts/check.sh)"
command -v git >/dev/null && ok "git" || miss "git" "$(pkg_hint git git git git)"
if command -v rustup >/dev/null && command -v cargo >/dev/null; then
  v="$(cargo --version | awk '{print $2}')"
  if at_least "$v" 1.89; then ok "cargo $v (rustup)"; else miss "cargo 1.89 or later (have $v)" "rustup update stable"; fi
  case "$(command -v cargo)" in
    "$HOME/.cargo/bin/cargo") ;;
    *) miss "rustup's cargo first on PATH" "another cargo ($(command -v cargo)) comes first; put ~/.cargo/bin before it" ;;
  esac
else
  miss "Rust via rustup" "curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh" \
    "(a distro or Homebrew cargo is often too old, and cannot add the iOS, Android or Windows targets)"
fi
if command -v python3 >/dev/null && python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))'; then
  ok "python3 $(python3 -c 'import platform; print(platform.python_version())')"
else
  miss "python3 3.9 or later" "$(pkg_hint python3 python3 python python3)"
fi
ready "cargo test in native/core and native/host, scripts/i18n.py"

area "Omarchy plugin (contrib/omarchy-bledrop)"
if command -v node >/dev/null && at_least "$(node --version | tr -d v)" 18; then ok "node $(node --version)"
else miss "node 18 or later (CI uses 22)" "$(pkg_hint node nodejs nodejs nodejs) or https://nodejs.org"; fi
ready "node contrib/omarchy-bledrop/model.test.js"

if [[ "$OS" == Linux ]]; then
  area "Linux daemon (native/linux)"
  command -v pkg-config >/dev/null && ok "pkg-config" || miss "pkg-config" "$(pkg_hint pkg-config pkg-config pkgconf pkgconf-pkg-config)"
  pkg-config --exists dbus-1 2>/dev/null && ok "libdbus headers" || miss "libdbus headers" "$(pkg_hint dbus libdbus-1-dev dbus dbus-devel)"
  command -v bluetoothctl >/dev/null && ok "BlueZ (bluetoothctl), for running on hardware" || miss "BlueZ, only to run it" "$(pkg_hint bluez bluez bluez bluez)"
  ready "cargo test and cargo build in native/linux"
fi

if [[ "$OS" == Darwin ]]; then
  area "Swift package, Mac app and iPhone app (native/ios, native/macos, native/ios-app)"
  if xcodebuild -version >/dev/null 2>&1; then ok "$(xcodebuild -version | head -1)"
  else miss "Xcode (the full app, not only the command line tools)" "install it from the App Store, then: sudo xcode-select -s /Applications/Xcode.app"; fi
  command -v xcodegen >/dev/null && ok "xcodegen" || miss "xcodegen, for the iPhone app" "brew install xcodegen"
  if command -v rustup >/dev/null; then
    for t in aarch64-apple-ios aarch64-apple-ios-sim; do
      rustup target list --installed | grep -qx "$t" && ok "rust target $t" || miss "rust target $t" "rustup target add $t   (scripts/ios-core.sh also adds it)"
    done
  fi
  [[ -f "$ROOT/native/ios-app/Signing.local.xcconfig" ]] && ok "signing team set for device builds" ||
    printf '  note    device builds need native/ios-app/Signing.local.xcconfig (simulator builds do not)\n'
  ready "swift test, native/macos/build-app.sh, scripts/ios-test.sh"
fi

area "Android library and app (native/android)"
if command -v java >/dev/null; then
  jv="$(java -version 2>&1 | awk -F\" '/version/ {print $2}' | cut -d. -f1)"
  if [[ "$jv" =~ ^[0-9]+$ ]] && (( jv >= 17 )); then ok "JDK $jv"; else miss "JDK 17 or later (have ${jv:-?})" "https://adoptium.net, or Android Studio's bundled JDK (set JAVA_HOME)"; fi
else
  miss "JDK 17 or later" "https://adoptium.net, or Android Studio's bundled JDK (set JAVA_HOME)"
fi
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [[ -z "$SDK" && -f "$ROOT/native/android/local.properties" ]]; then
  SDK="$(sed -n 's/^sdk.dir=//p' "$ROOT/native/android/local.properties")"
fi
[[ -z "$SDK" && -d "$HOME/Library/Android/sdk" ]] && SDK="$HOME/Library/Android/sdk"
[[ -z "$SDK" && -d "$HOME/Android/Sdk" ]] && SDK="$HOME/Android/Sdk"
if [[ -n "$SDK" && -d "$SDK" ]]; then
  ok "Android SDK at $SDK"
  [[ -d "$SDK/platforms/android-36" ]] && ok "SDK platform 36" || miss "SDK platform 36" "sdkmanager 'platforms;android-36'"
  ls -d "$SDK"/ndk/* >/dev/null 2>&1 && ok "NDK $(ls "$SDK/ndk" | sort -V | tail -1), to build the core into the app" ||
    miss "NDK, only to build the app" "sdkmanager 'ndk;27.2.12479018'   (any recent NDK works)"
else
  miss "Android SDK" "install Android Studio, or the command line tools, then set ANDROID_HOME"
fi
if command -v rustup >/dev/null; then
  rustup target list --installed | grep -qx aarch64-linux-android && ok "rust target aarch64-linux-android" ||
    miss "rust target aarch64-linux-android, only to build the app" "rustup target add aarch64-linux-android"
fi
ready "./gradlew test (unit tests need only the JDK and SDK); :app:assembleDebug"

if [[ "$OS" != MINGW* && "$OS" != MSYS* ]]; then
  area "Windows app, cross-built (native/windows; optional)"
  if command -v rustup >/dev/null && rustup target list --installed | grep -qx x86_64-pc-windows-gnu; then ok "rust target x86_64-pc-windows-gnu"
  else miss "rust target x86_64-pc-windows-gnu" "rustup target add x86_64-pc-windows-gnu"; fi
  command -v x86_64-w64-mingw32-gcc >/dev/null && ok "mingw-w64" || miss "mingw-w64" "$(pkg_hint mingw-w64 mingw-w64 mingw-w64-gcc mingw64-gcc)"
  ready "cargo build --target x86_64-pc-windows-gnu in native/windows"
fi

printf '\nThen run scripts/check.sh. It checks what this machine can build and skips the rest.\n'

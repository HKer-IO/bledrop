# Development

How to set up a machine, build each part, run the tests, and test on real devices.
You only need the toolchains for the platforms you work on.

## 1. Get the code and see what is missing

```bash
git clone https://github.com/zerg000000/bledrop.git
cd bledrop
scripts/doctor.sh
```

`scripts/doctor.sh` changes nothing. It lists what this machine can build, and the
command to install whatever is missing for the rest.

## 2. What builds where

| Part | Path | Linux | macOS | Windows |
|---|---|:-:|:-:|:-:|
| Rust core and host library | `native/core`, `native/host` | yes | yes | yes |
| Linux daemon `bledropd` | `native/linux` | yes | — | — |
| Omarchy plugin | `contrib/omarchy-bledrop` | yes | tests only | — |
| Swift package | `native/ios` | — | yes | — |
| Mac app | `native/macos` | — | yes | — |
| iPhone app | `native/ios-app` | — | yes | — |
| Android library and app | `native/android` | yes | yes | yes |
| Windows app | `native/windows` | cross-build | cross-build | yes |

## 3. Tools

Everyone needs:

- **git**
- **Rust from [rustup](https://rustup.rs)**, stable, 1.89 or later. Use rustup's
  `cargo`, not a distro or Homebrew one: those are often too old, and cannot add the
  iOS, Android and Windows targets. If `which cargo` is not `~/.cargo/bin/cargo`, put
  `~/.cargo/bin` first on your `PATH`.
- **Python 3.9 or later**, standard library only, for `scripts/i18n.py` and the spec
  lint.
- **Node 18 or later** (CI uses 22), for the Omarchy plugin's tests.

Then, per platform:

| For | Install |
|---|---|
| Linux daemon | `pkg-config` and the libdbus headers: `sudo apt-get install pkg-config libdbus-1-dev` (Debian, Ubuntu), `sudo pacman -S pkgconf dbus` (Arch), `sudo dnf install pkgconf-pkg-config dbus-devel` (Fedora). BlueZ to run it. |
| Swift package, Mac app | Xcode 15 or later (the app, not only the command line tools) |
| iPhone app | The same, plus `brew install xcodegen` |
| Android | JDK 17 or later, and the Android SDK with platform 36 (Android Studio installs both). To build the app itself, also an NDK and `rustup target add aarch64-linux-android`. |
| Windows, cross-built | `rustup target add x86_64-pc-windows-gnu` and mingw-w64 (`brew install mingw-w64`, or `sudo apt-get install mingw-w64`) |

## 4. The check bar

```bash
scripts/check.sh
```

This is what a pull request must pass. It runs everything this machine can run, and
skips the rest:

- the spec citation lint (`scripts/check_spec_cites.sh`): every `SPEC.md §n` cited in
  code or docs must exist
- the translation check (`scripts/i18n.py --check`): every platform's string files
  match `i18n/`
- the Omarchy plugin's model tests and script syntax
- `swift test` in `native/ios` (macOS)
- `cargo fmt --check` in every Rust crate
- `cargo test` in `native/core` and `native/host`
- `cargo test` in `native/linux` (Linux)
- a cross-build of `native/windows` (when the target and mingw-w64 are installed)

CI runs the same bar on Ubuntu, plus the Rust crates on macOS and Windows, the iPhone
app's tests in a simulator, the Android unit tests, and a license and advisory check
with [cargo-deny](https://github.com/EmbarkStudios/cargo-deny).

## 5. Each part

### Rust core and host

```bash
cd native/core && cargo test
cd native/host && cargo test
```

The core is the reference implementation of [`SPEC.md`](../SPEC.md) and holds every
key. Each crate has its own `Cargo.lock`; there is no workspace, because each app
builds the core on its own terms (a static library for iOS, a `.so` for Android).

### Linux daemon

```bash
cd native/linux
cargo test
cargo build --release
./target/release/bledropd receive on
./target/release/bledropd           # tray, prompts, and the receiver
```

`./install.sh` puts it in `~/.local/bin` with a desktop entry. See
[`native/linux/README.md`](../native/linux/README.md) for packages, BlueZ settings,
and the commands it takes.

### Omarchy plugin

```bash
node contrib/omarchy-bledrop/model.test.js
contrib/omarchy-bledrop/package.sh      # a dev build, on an Omarchy machine
```

The dev loop and the release steps are in
[`contrib/omarchy-bledrop/RELEASING.md`](../contrib/omarchy-bledrop/RELEASING.md).

### Swift package and Mac app

```bash
cd native/ios && swift test
cd native/macos && swift test && ./build-app.sh    # → dist/Sidepass.app, ad-hoc signed
open native/macos/dist/Sidepass.app
```

Run the app bundle, not `swift run`: macOS grants Bluetooth to an app, and a bare
binary started from a terminal is either refused or charged to the terminal.

### iPhone app

```bash
scripts/ios-test.sh                       # unit tests in a simulator; no Apple account
cd native/ios-app && xcodegen generate && open Sidepass.xcodeproj
```

The Xcode project is generated from `project.yml` and is not committed. Run
`xcodegen generate` again after pulling changes to `project.yml` or adding files.
The Rust core is built into the app by its `RustCore` target on every build.

A build for a phone needs a signing team: copy
`native/ios-app/Signing.local.xcconfig.example` to `Signing.local.xcconfig` and set
your team ID. See [`native/ios-app/README.md`](../native/ios-app/README.md#build-and-install).

### Android

```bash
cd native/android
echo "sdk.dir=$HOME/Library/Android/sdk" > local.properties   # or set ANDROID_HOME
./gradlew test                                                 # unit tests
./gradlew :app:assembleDebug                                   # the app
./gradlew :app:installDebug                                    # onto a phone over adb
```

Unit tests need no Rust. Building the app runs `scripts/android-core.sh` first, which
builds the core for arm64 with the NDK. The app runs only on arm64 devices, and the
emulator has no Bluetooth, so testing a send takes a real phone.

### Windows app

On Windows: `cd native/windows && cargo build --release`. From macOS or Linux:

```bash
cd native/windows && cargo build --target x86_64-pc-windows-gnu
```

### Translations

Every string a user reads is in [`i18n/`](../i18n). Edit `i18n/en.json` (and the other
languages if you can), then:

```bash
scripts/i18n.py           # writes the Android, Apple and Omarchy string files
```

Never edit the generated files by hand; `scripts/check.sh` fails when they drift. See
[`i18n/README.md`](../i18n/README.md).

## 6. Testing on real devices

Unit tests and the shared [`vectors/`](../vectors) cover the protocol and the rules.
Bluetooth itself needs two real devices, at least one of them a receiver that is
not a simulator or emulator.

A good minimum before a pull request that touches sending, receiving or Bluetooth:

1. Pair the two devices (the receiver shows a code; type it on the sender).
2. Send a link, a secret, and a file of a few MB, and accept each on the receiver.
3. If you changed the local network path, do it once with both on the same Wi-Fi and
   once with Wi-Fi off on the phone (that forces Bluetooth for everything).

Write down what you tested in the pull request. The current state of every platform
pair is in [`platform-support.md`](platform-support.md).

The Android and iPhone apps have bench modes, started from `adb` or `devicectl`, that
time sends with no taps. See the app READMEs.

### Logs

| Platform | Where |
|---|---|
| Linux | `bledropd` logs to stderr; under systemd, `journalctl --user -u bledrop`; under Omarchy, `~/.local/state/sidepass/bledropd.log` |
| macOS | Console.app, process `Bledrop`; or `log stream --process Bledrop` |
| iPhone | Xcode's console, or `xcrun devicectl device process launch --console …` |
| Android | `adb logcat -s bledrop-v3 bledrop-bench SidepassSend` |
| Windows | the console `sidepass.exe` runs in |

Each send prints one `bledrop timing` line with the time spent in each phase. Include
it in bug reports.

## 7. Common problems

- **`cargo` says an edition 2024 crate is not supported.** Your `cargo` is not
  rustup's. Put `~/.cargo/bin` first on `PATH`.
- **The iPhone or Android app behaves like an older build.** The Rust core is built
  into each app as part of the app's build. If you built it by hand once, delete
  `native/ios-app/CoreLib` or `native/android/src/main/jniLibs` and build again.
- **An iPhone drops off a Linux PC after about 3 seconds.** BlueZ's battery plugin;
  see [`native/linux/README.md`](../native/linux/README.md#iphones-and-bluezs-battery-plugin).
- **The Mac app cannot fetch files.** Allow it under System Settings › Privacy &
  Security › Local Network.
- **`xcodebuild` cannot find a simulator.** `scripts/ios-test.sh` picks one; or name
  one with `SIMULATOR="iPhone 17 Pro" scripts/ios-test.sh`.

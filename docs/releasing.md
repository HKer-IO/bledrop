# Releasing

Each app has its own version and its own release build. There are no store listings
or signed public downloads yet; this page is what exists today, and what is still
missing before there are.

## Versions

| App | Where the version is | Now |
|---|---|---|
| iPhone app and share extension | `native/ios-app/project.yml`: `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in both targets, and `CFBundleShortVersionString` and `CFBundleVersion` under `info` | 0.1.4 (17) |
| Android app | `native/android/app/build.gradle.kts`: `versionName`, `versionCode` | 0.1.0 (1) |
| Mac app | `native/macos/Info.plist`: `CFBundleShortVersionString`, `CFBundleVersion` | 0.1.0 (1) |
| Linux daemon | `native/linux/Cargo.toml`: `version` (the packages take it from there) | 0.1.0 |
| Windows app | `native/windows/Cargo.toml`: `version` | 0.1.0 |
| Omarchy plugin | `contrib/omarchy-bledrop/manifest.json`: `version` | 1.1.0 |

The core and host crates (`native/core`, `native/host`) are not published and keep
0.1.0. The protocol has its own version (3), set by [`SPEC.md`](../SPEC.md) §11.

Bump the build number (`CURRENT_PROJECT_VERSION`, `versionCode`) on every build you
hand to someone, and the version when users would notice a change. Tag a release as
`<app>-v<version>`: `ios-v0.1.4`, `android-v0.1.0`, `macos-v0.1.0`, `bledropd-v0.1.0`,
`windows-v0.1.0`. The Omarchy release already tags its daemon source that way for the
AUR package.

## Before every release

1. `scripts/check.sh` passes, and CI passes on `main`.
2. Run through [`docs/development.md`](development.md#6-testing-on-real-devices) on
   real devices for every app in the release, against at least one other platform.
3. Add the release to [`CHANGELOG.md`](../CHANGELOG.md): move the entries from
   **Unreleased** under a heading with the app, version and date.
4. Bump the version, commit, tag, push the tag.

## Release builds

| App | Build | Signing |
|---|---|---|
| Mac | `native/macos/package-dmg.sh` → `dist/Sidepass-<version>.dmg` | Ad-hoc by default. For a notarized DMG set `BLEDROP_SIGN_IDENTITY` (a Developer ID Application identity) and `BLEDROP_NOTARY_PROFILE`; see [`native/macos/README.md`](../native/macos/README.md). |
| Linux | `native/linux/package.sh` (tarball), `native/linux/packaging/build.sh` (`.deb`, `.rpm`, Arch) | None |
| Omarchy plugin and AUR | [`contrib/omarchy-bledrop/RELEASING.md`](../contrib/omarchy-bledrop/RELEASING.md) | None |
| iPhone | Xcode: Product › Archive, then upload to App Store Connect | The project's Apple Developer team (`Signing.local.xcconfig`) |
| Android | `./gradlew :app:assembleRelease` or `:app:bundleRelease` | Not set up: there is no release signing config yet |
| Windows | `cargo build --release` in `native/windows` | Not set up |

## Missing before a public binary release

- **Android release signing**: a signing config that reads its keystore from outside
  the repository (environment or `~/.gradle/gradle.properties`). The application ID,
  `org.bledrop.app`, cannot change once the app is on Google Play.
- **Third-party licenses in the binaries**: MIT and Apache-2.0 dependencies require
  their license texts to ship with the app. Generate them (for example with
  [cargo-about](https://github.com/EmbarkStudios/cargo-about) for the Rust crates,
  and the Gradle and SwiftPM equivalents) and show them in each app's About.
- **Release builds in CI**, so a tagged commit produces the artifacts and their
  checksums without a maintainer's machine.
- **Windows signing**, or users will see SmartScreen warnings.

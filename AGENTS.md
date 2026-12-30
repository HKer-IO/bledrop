# Notes for coding agents

Read [`CONTRIBUTING.md`](CONTRIBUTING.md) first; its "Project rules" apply to you as
they do to people. The short version:

- `SPEC.md` is the protocol. Wire changes change it and `vectors/` in the same change.
- Keys and crypto live only in `native/core`. Do not add key handling to Swift,
  Kotlin or app code.
- User-facing strings live only in `i18n/`. After editing them run `scripts/i18n.py`;
  never edit the generated `strings.xml`, `.strings`, `.stringsdict` or Omarchy catalogs.
- Run `cargo fmt` in each Rust crate you change; `scripts/check.sh` checks it.
- Do not commit generated or local files: `*.xcodeproj`, `CoreLib/`, `jniLibs/`,
  `local.properties`, `Signing.local.xcconfig`.

Commands:

```bash
scripts/doctor.sh                       # what this machine can build
scripts/check.sh                        # the bar every change must pass
scripts/ios-test.sh                     # iPhone app tests (macOS)
cd native/android && ./gradlew test     # Android unit tests
```

Use rustup's `cargo` (`~/.cargo/bin` first on `PATH`). On macOS, start the Mac app
with `open`, not by running its binary, or macOS refuses it Bluetooth.

Bluetooth behaviour cannot be verified without real devices. Say plainly in your
summary what you could not test on hardware.

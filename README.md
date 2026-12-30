# bledrop

Send a link, a piece of text, a password, or files between your phone and a computer
next to it. No account, no cloud, no cable. Works across iPhone, Android, Mac, Linux
and Windows.

![Sidepass in the Omarchy bar](contrib/omarchy-bledrop/preview.png)

The apps are called **Sidepass**. **bledrop** is the protocol under them, and this
repository.

## How it works

- Bluetooth LE finds the other device. The message itself goes over a Bluetooth L2CAP
  channel, or over your Wi-Fi when both devices are on the same network.
- Pair two devices once: one shows a 6-digit code, you type it on the other. Paired
  sends are end-to-end encrypted and authenticated, with post-quantum protection
  through the pairing.
- Unpaired devices can still send links, text and files, and are shown as "not
  paired". Passwords and other secrets only go between paired devices.
- Nothing is opened, copied or saved until you say so on the receiving side.

The protocol is specified in [`SPEC.md`](SPEC.md). The reference implementation is
the Rust core in [`native/core`](native/core), which every app uses.

## Status

Early. Everything below works on the hardware we have, but there are no store
releases or signed downloads yet: you build from source.

| Platform | Sends | Receives | Code |
|---|:-:|:-:|---|
| iPhone and iPad (iOS 16+) | yes | yes | [`native/ios-app`](native/ios-app) |
| Android 10+ | yes | yes | [`native/android`](native/android) |
| Mac (macOS 13+), menu bar app | yes | yes | [`native/macos`](native/macos) |
| Linux (BlueZ), tray or [Omarchy](contrib/omarchy-bledrop) bar | yes | yes | [`native/linux`](native/linux) |
| Windows 10 and 11 | — | yes, over Wi-Fi only; **not yet tested on hardware** | [`native/windows`](native/windows) |

Details, timings and known issues: [`docs/platform-support.md`](docs/platform-support.md).
The translations were machine-made and have not been reviewed by native speakers yet.

## Build it

```bash
git clone https://github.com/zerg000000/bledrop.git
cd bledrop
scripts/doctor.sh      # what this machine can build, and what to install for the rest
scripts/check.sh       # the tests a pull request must pass
```

Then follow the README of the platform you want, or
[`docs/development.md`](docs/development.md) for all of them.

## Documentation

| | |
|---|---|
| [`SPEC.md`](SPEC.md) | The protocol. Normative. |
| [`docs/architecture.md`](docs/architecture.md) | How the pieces fit together, and where code lives |
| [`docs/development.md`](docs/development.md) | Setting up, building, testing, testing on devices |
| [`docs/platform-support.md`](docs/platform-support.md) | What works on which platform, and known issues |
| [`docs/desktop.md`](docs/desktop.md) | How the desktop apps behave, and the contract they share |
| [`docs/sdk.md`](docs/sdk.md) | Putting bledrop in your own app |
| [`docs/releasing.md`](docs/releasing.md) | Versions and release builds |
| [`i18n/README.md`](i18n/README.md) | Translations |

## Contributing

Bug reports, hardware test reports (Windows especially), translation reviews and code
are all welcome. Start with [`CONTRIBUTING.md`](CONTRIBUTING.md).

Found a security problem? Please report it privately, as [`SECURITY.md`](SECURITY.md)
describes, not in a public issue.

## License

[MIT](LICENSE).

# Changelog

Notable changes, newest first. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Each app keeps its own
version number (see [`docs/releasing.md`](docs/releasing.md)); entries name the
platforms they touch.

## Unreleased

First public release of the source.

### What is in it

- Protocol version 3 ([`SPEC.md`](SPEC.md)) on every platform: one Noise handshake
  per message, pairing with a 6-digit code, links, text, secrets and files, over
  Bluetooth LE L2CAP or the local network.
- Apps: iPhone and iPad, Android, Mac menu bar, Linux daemon with tray and an Omarchy
  bar plugin, and a Windows receiver (local network only, not yet tested on hardware).
- Translations in English, German, Spanish, French, Japanese, Korean, Brazilian
  Portuguese, and Simplified and Traditional Chinese, from one catalog in `i18n/`.

### Security

- Core: `p256` 0.13 → 0.14, which moves `crypto-bigint` from 0.5 to 0.7 and so fixes
  timing variability in operations meant to be constant-time (RUSTSEC-2026-0387).
  Pairing and handshake output is unchanged: the shared test vectors still match.
- `serde_json` (RUSTSEC-2026-0649, -0650), `zbus` and `zvariant` on Linux
  (RUSTSEC-2026-0724, -0740, -0741), and a yanked `serde`, updated.
- Linux daemon: eight dependencies it no longer used (old crypto crates, an HTTP
  client) removed.

### Removed

- Protocol versions 1 and 2, and the Python and Rust command line tools. Older
  builds of the apps cannot talk to this one; install the current build on every
  device.

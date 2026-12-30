# Sidepass for Windows

A v3-only receiver (`SPEC.md`). Bluetooth finds it: it advertises the Sidepass
service and serves NAME and INFO (`psm` 0, no LE CoC on Windows). Every session
runs over the local network (§4.1), on networks Windows calls **Private** only.

## Build

On Windows: `cargo build --release`.

From macOS or Linux, with `rustup target add x86_64-pc-windows-gnu` and mingw-w64
(`brew install mingw-w64`):

    cargo build --release --target x86_64-pc-windows-gnu

The binary is `target/x86_64-pc-windows-gnu/release/sidepass.exe`.

## Run

    sidepass.exe [--name "Desk PC"] [--config <dir>]

- Settings and keys live in `%APPDATA%\bledrop` (`device_id`, `pairs.json`, `lan_port`).
- The first time it listens, Windows Firewall asks: allow it on **private** networks.
- The PC's network must be set to Private (Settings → Network → your network → Private). On
  a Public network it does not listen, and phones cannot reach it.
- The Bluetooth adapter must support the peripheral role (most built-in adapters since 2016
  do); the log says when it does not.
- Prompts are message boxes: links Open / Copy / Ignore, text Copy / Ignore, files Save to
  Downloads / Ignore. A pairing shows its code until it finishes; Cancel declines.

## Senders

Phones and Macs reach it over v3 only: PAIRED once paired; unpaired, ANON for text, links and
files. Unpaired secrets need pairing first. The phone and the PC must share a network.

# Platform support

What works where, as tested on real hardware. Unit tests and shared vectors cover
the logic on every platform; this page is about Bluetooth radios and real devices,
which no test suite can stand in for.

Status values:

- **works**: verified on hardware
- **partial**: some cases verified, or one fails
- **fails**
- **not run**: nobody has tested that pair yet

Every platform speaks protocol version 3 only ([`SPEC.md`](../SPEC.md)).

## By platform

| Platform | Code | Receive | Send | Pair | How the message travels |
|---|---|---|---|---|---|
| macOS 13+ | [`native/macos`](../native/macos) | works | works | works | Bluetooth (L2CAP) and local network, both ways; files over HTTP |
| Linux (BlueZ) | [`native/linux`](../native/linux) | works | works | works | Bluetooth (L2CAP) and local network, both ways; files over HTTP or Bluetooth |
| Windows 10 and 11 | [`native/windows`](../native/windows) | not run | — | not run | Local network only; Bluetooth only finds it |
| iPhone and iPad, iOS 16+ | [`native/ios-app`](../native/ios-app) | works | works | works | Bluetooth (L2CAP) both ways; local network when sending, and when receiving with the app open; files over HTTP |
| Android 10+ | [`native/android`](../native/android) | works | works | works | Bluetooth (L2CAP) and local network, both ways; files over HTTP |

The Windows receiver builds and its unit tests pass in CI, but it has not been run
against a phone yet. If you have a Windows PC with Bluetooth LE, a test report is one
of the most useful contributions you can make (see [below](#reporting-a-hardware-test)).

## Sender × receiver

Last full pass: 2026-12-26, on a MacBook Pro, an Omarchy (Arch Linux) desktop, an
iPhone 17, an iPad and an Android phone (Solana Seeker). Each pair sent a paired link,
a secret and files, accepted by hand on the receiver. Times are measured on the sender,
to a receiver it had reached before.

| Sender ↓ / Receiver → | macOS | Linux | Windows | iOS | Android |
|---|---|---|---|---|---|
| **macOS** | not run (one Mac) | works, 1.5 s | not run | works, 1–4 s | works, 1–4 s |
| **Linux** | works, 5 s (slow to find a Mac without a shared network) | not run (one Linux desktop) | not run | works, 1–4 s | works, 2–8 s |
| **Windows** | — | — | — | — | — |
| **iOS** | works, 1–2 s | works, 0.3 s over the local network | not run | works, 0.5–0.9 s | works, 0.6–0.9 s |
| **Android** | works, about 1 s | works, under 0.1 s over the local network | not run | works, about 0.6 s | not run (one phone; the emulator has no Bluetooth) |

Sends to a device that was never reached before add a Bluetooth scan, usually 2–20 s.

## Known issues

- **Android, screen off:** a files offer is only a notification. Two offers timed out
  unseen with the screen off; with the screen on they were answered at once.
- **Sending with nothing paired:** the sender reads each nearby receiver in turn
  (1–4 s each), so an unpaired send from Linux with four receivers nearby takes
  12–19 s.
- **iPhone to Linux:** stock BlueZ cuts a link an iPhone opens after a few seconds.
  Sends fit inside that window; pairing started on the iPhone and files over Bluetooth
  do not. The fix is one line in `/etc/bluetooth/main.conf`; see
  [`native/linux/README.md`](../native/linux/README.md#iphones-and-bluezs-battery-plugin).
- **Linux to a Mac with no shared network:** BlueZ's default LE supervision timeout
  (420 ms) is shorter than a busy MacBook's radio gaps. See
  [`native/linux/README.md`](../native/linux/README.md#sending-to-a-mac).
- **iPhone receiving in the background:** iOS hides the service from other platforms
  while the app is in the background, and gives a backgrounded app only minutes to
  serve or fetch files.

## Reporting a hardware test

Open an issue with the **Hardware test report** template, or add a row to the tables
above in a pull request. Say:

1. The two devices: model, OS version, and the app or daemon version (commit hash).
2. What you sent (link, text, secret, files and their size), paired or not.
3. Whether both share a Wi-Fi network.
4. The result, and the time the sender reported if it printed one.
5. For a failure, the logs (see [`docs/development.md`](development.md#logs)).

Each platform prints one `bledrop timing` line per send with the time spent in each
phase (scan, connect, session). Paste that line when you have it: it is the same on
every platform, so runs can be compared key for key.

# Architecture

How the pieces fit together. The wire format and its rules are in
[`SPEC.md`](../SPEC.md), which wins whenever this page and it disagree.

## What it does

Send one thing from a device to a nearby device: a link, a piece of text, a secret
(a password or a code), or a set of files. Usually that is a phone and a computer,
in either direction.

- Bluetooth LE finds the receiver.
- The message goes over an LE L2CAP channel (CoC), or over the local network when
  both devices share one.
- Two devices pair once: the receiver shows a 6-digit code and the user types it on
  the sender. Unpaired devices can still send links, text and files, which the
  receiver marks as from a device that is not paired. A secret only goes between
  paired devices.
- Nothing is copied, opened or saved until the person at the receiver says so.

There is no account, no server and no cloud relay. Bluetooth pairing (bonding) is
not used either: pairing is the app's own, and works the same on every OS.

## Roles

| Role | Over Bluetooth | Where |
|---|---|---|
| Receiver | Advertises; serves the NAME and INFO GATT characteristics; accepts the L2CAP channel or a TCP connection | every platform |
| Sender | Scans; reads INFO (and NAME for an unpaired receiver); opens the channel or connects over TCP | every platform except Windows |

The Windows app only receives, and only over the local network: Windows offers no
LE L2CAP channels to apps.

## Layers

```
 Apps:  Mac menu bar app · Linux daemon (bledropd) + Omarchy panel ·
        iPhone app · Android app · Windows app
          │  prompts, Accept, clipboard, Downloads, pair records, UI
          ▼
 Platform libraries:  native/ios (Swift) · native/android (Kotlin) · native/host (Rust)
          │  Bluetooth and TCP I/O, the rules a prompt needs, the files body
          ▼
 Core:  native/core (Rust)
          every key: INFO, records, the Noise handshake, CPace pairing, the files key
```

- **The core** ([`native/core`](../native/core)) is the reference implementation
  of the protocol, and the only place that touches a key. Platforms call it one JSON
  request at a time (`native/core/src/ffi.rs`): from Swift through a C entry point,
  from Kotlin through JNI, and from Rust directly.
- **Platform libraries** own scanning, connecting, advertising, GATT reads, and
  channel and TCP I/O. They never redefine a wire format. They also keep the rules a
  prompt needs (which links may be opened, which addresses a file fetch may use) and
  the chunked files format, each checked against the shared [`vectors/`](../vectors).
- **Apps** own the prompt, the Accept, where things land (clipboard, Downloads,
  Photos), and the list of paired devices.

## One send

1. The sender scans, connects, and reads INFO, plus NAME if the receiver is not
   paired. A paired receiver reached recently is contacted directly, with no scan.
2. It opens the L2CAP channel on the PSM that INFO gives, or connects over TCP when
   INFO offers the local network.
3. Three messages, one Noise handshake: `HELLO` from the receiver, `MSG` from the
   sender carrying the payload, `ACK` from the receiver. A paired send uses
   `NNpsk2` with the pair's key; an unpaired one uses `NN`.
4. For files, `MSG` carries only an offer (names and sizes). After Accept, the
   receiver fetches the body once, over HTTP on the local network or on the same
   channel, sealed in chunks under a key the session derives.

## Trust and Accept

- **Pairing** is explicit and mutual: the receiver shows a code, the sender's user
  types it, and both keep one pair record. A paired send is named by that record,
  never by what the sender calls itself.
- **A secret** goes only to a paired device, or pairs first and then sends.
- **Auto-accept** is per pair, for files only, and off until the user turns it on.
- **A files fetch** happens only after Accept, and only from a local-network address
  literal, never a host name (SPEC §8.7).

## Code map

| Path | What it is |
|---|---|
| [`SPEC.md`](../SPEC.md) | The protocol (normative) |
| [`native/core`](../native/core) | Rust: protocol and crypto, the reference implementation |
| [`native/host`](../native/host) | Rust: pair records, the receive loop, the prompt model and the files fetch, shared by the Linux and Windows apps |
| [`native/linux`](../native/linux) | Rust: `bledropd`, the Linux receiver and sender (BlueZ over D-Bus, desktop notifications) |
| [`native/windows`](../native/windows) | Rust: the Windows receiver (WinRT) |
| [`native/ios`](../native/ios) | Swift package used by the iPhone and Mac apps: v3 over the core, CoreBluetooth, rules, share sheet logic |
| [`native/ios-app`](../native/ios-app) | The iPhone and iPad app (Sidepass) and its share extension |
| [`native/macos`](../native/macos) | The Mac menu bar app (Sidepass) |
| [`native/android`](../native/android) | Kotlin library (v3 over the core, Bluetooth, rules), and the Android app in [`app/`](../native/android/app) |
| [`contrib/omarchy-bledrop`](../contrib/omarchy-bledrop) | Bar widget and panel for the Omarchy desktop, around `bledropd` |
| [`i18n`](../i18n) | Every user-facing string, in every language |
| [`vectors`](../vectors) | Test vectors every platform checks itself against |
| [`scripts`](../scripts) | The check bar, the core builds for iOS and Android, the translation generator |

## Names

- **bledrop** is the protocol and this repository. Code, packages and config folders
  use it: `org.bledrop.*`, `bledropd`, `~/.config/bledrop`.
- **Sidepass** is what users see: the app name on every platform.

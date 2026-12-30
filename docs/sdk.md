# Embedding bledrop in your app

bledrop is an **app-level protocol**. It does not replace OS Continuity, share sheets, or the system clipboard. Apps embed the libraries and work inside public BLE APIs. Users get nearby transfer when **any** app on each side hosts send and/or receive.

Wire rules: [SPEC.md](../SPEC.md). Tested platforms: [platform-support.md](platform-support.md). Desktop receivers: [desktop.md](desktop.md).

## Roles

| Role | What you implement | Typical host |
|---|---|---|
| **Send** | Scan, read INFO (and NAME), open the CoC or TCP, run the v3 handshake | Phone share sheet, desktop app |
| **Receive** | Advertise, serve NAME and INFO, accept the CoC, run the v3 handshake, prompt (SPEC §9) | Desk daemon or app, phone receive service |

Pairing (SPEC §6) is part of both: the receiver shows a code, the sender's user types it, and both keep a pair record.

## The core

Every key operation is in the Rust core ([`native/core`](../native/core)), reached as one JSON request and answer per call: `bledrop_call` from C (Swift through `BledropCoreC`), `org.bledrop.Core.ask` on Android (JNI). The ops are `version` and the `v3_*` family: INFO (`v3_info`), the sender (`v3_send`, `v3_read_ack`), the receiver (`v3_recv_hello`, `v3_recv_msg`, `v3_recv_ack`, `v3_recv_decline`), pairing on both sides (`v3_pair`, `v3_pair_challenge`, `v3_pair_answer`, `v3_pair_end`, `v3_recv_challenge`, `v3_recv_finish`), files (`v3_check_files`), and setup (`v3_new_device_id`, `v3_new_code`, `v3_drop`). The platform code moves records and keeps pair records; it never makes a session key of its own.

There is no stable SDK API yet: the platform layers below are what the first-party apps use, and they change with them.

## Platforms

| Platform | Library | First-party app |
|---|---|---|
| iOS, macOS | Swift package [`native/ios`](../native/ios): `BledropV3`, `BledropBLE`, `BledropProtocol`, `BledropShare` | [`native/ios-app`](../native/ios-app) (iPhone), [`native/macos`](../native/macos) (Mac) |
| Android | [`native/android`](../native/android): `org.bledrop` (`V3Sender`, `V3Receiver`, `V3Pairs`), `org.bledrop.ble` (`V3Peripheral`) | [`native/android/app`](../native/android/app) |
| Linux | [`native/linux`](../native/linux) (`bledropd`), on [`native/host`](../native/host) | the Omarchy plugin, [`contrib/omarchy-bledrop`](../contrib/omarchy-bledrop) |
| Windows | [`native/windows`](../native/windows), on `native/host`: receives over the local network only | — |

Permissions: iOS `NSBluetoothAlwaysUsageDescription`; Android `BLUETOOTH_SCAN`, `BLUETOOTH_CONNECT` and `BLUETOOTH_ADVERTISE`, API 29 or later. Treat iPhone receive as **foreground**: iOS hides the service UUID from other platforms in the background.

## Minimal integrator checklist

1. Link the core, and serve or read INFO as SPEC §3 says.
2. Keep pair records durable, and give the user a paired-devices list with Remove (SPEC §6).
3. Implement the SPEC §9 prompt (Ignore / Copy / Open, Accept for files); never act without Accept, except a user's own auto-accept for a pair (SPEC §8.5).
4. Never send a secret ANON (SPEC §5.4).
5. Test against a real receiver on hardware, and report it as [platform-support.md](platform-support.md#reporting-a-hardware-test) describes, before calling a platform supported.

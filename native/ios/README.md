# bledrop for iOS

A Swift package that sends and receives bledrop v3. The iPhone app ([`../ios-app`](../ios-app)) and the Mac app ([`../macos`](../macos)) are built on it. The wire format and rules are in [`SPEC.md`](../../SPEC.md). Platform status is in [`docs/platform-support.md`](../../docs/platform-support.md).

## Products

- **`BledropV3`.** The v3 sender and receiver steps over the Rust core: `Core` calls `bledrop_call` (`native/core/src/ffi.rs`) through `BledropCoreC`. Pairs (`V3Pairs`), the session channel (`V3Channel`), the LAN path (`V3Lan`) and records (`V3Record`). Each app links the core's static library, which its Xcode project builds.
- **`BledropBLE`.** CoreBluetooth. `BledropCentral` scans and connects, `CentralLink` reads NAME and INFO, and `V3Peripheral` advertises the service, serves NAME and INFO, and opens the v3 CoC.
- **`BledropProtocol`.** What v3 keeps from before it, plus the bulk format: `V3Bulk` (the chunked AES-GCM body, `SPEC.md` §8), held files (`HeldFile`, `OpenFile`), file sinks, the text, URL and Open allowlist rules (`payload(for:)`, `isURL`, `isOpenableURL`, `trustedOpen`), the bulk URL address policy (`classifyBulkHTTPURL`), prompt wording (`PromptModel`), and the plain data a prompt shows (`Message`, `Incoming`, `TransferOffer`).
- **`BledropShare`.** The share sheet's logic (`ShareSession`) over a `Radio`.

## GATT

| Name | UUID | Properties |
|---|---|---|
| service | `b1ed0000-7e57-4c1b-9a3d-5d2c0f1e8a01` | primary |
| NAME | `b1ed0002-7e57-4c1b-9a3d-5d2c0f1e8a01` | read |
| INFO | `6c6a0001-2c8b-4a8e-9b1e-7a3c5f0d0001` | read: `version\|flags\|psm\|device_id[\|lan]` |

Everything else goes over the CoC whose PSM INFO gives.

## Build and test

You need Xcode, or a Swift 5.9 or later toolchain with XCTest, on macOS 12 or later.

```
cd native/ios
swift test
```

The tests read the shared vectors at the repository root, located from each test file's own path: `V3BulkTests` reads `vectors/v3-files.json`, `RulesTests` reads `vectors/bulk-url.json`, and `PromptVectorTests` reads `vectors/prompt-v1.json`, the prompt wording every platform shares.

The iPhone app's tests run in the simulator from [`../ios-app`](../ios-app) (`xcodegen generate`, then `xcodebuild test … -only-testing:SidepassTests`).

## Errors

A rule that fails throws `ProtocolError`. A v3 step throws `V3Error`, or `V3Unsent` when nothing reached the receiver, so a retry is safe. `BledropBLE` adds `BLEError` for Bluetooth state, timeouts, disconnects, and peripherals without the bledrop service. ATT errors pass through as CoreBluetooth's own errors.

## Permission

`NSBluetoothAlwaysUsageDescription` in `Info.plist`.

# bledrop for Android

A Kotlin Android library that sends and receives bledrop v3, and the Sidepass app built on it ([`app/`](app/)). The wire format and rules are in [`SPEC.md`](../../SPEC.md). Platform status is in [`docs/platform-support.md`](../../docs/platform-support.md), where Android works as both sender and receiver.

## Layout

- **The Rust core.** `org.bledrop.Core` loads `libbledrop_core.so`, built from [`native/core`](../core) by Gradle (`bledropCore`, or `scripts/android-core.sh` by hand). Every v3 step that touches a key goes through it as one JSON op: Noise sessions, pairing, records, the bulk key. The Kotlin side never holds a session key of its own making.
- **`org.bledrop`.** The v3 sender (`V3Sender`: send, pair, the direct path and the LAN path), the receiver (`V3Receiver`), pairs (`V3Pairs`), the bulk format (`V3Bulk`) and declines (`V3Declines`). Next to them are the rules v3 keeps: the text and character rules (`sealable`, `SecretRules.checkSecretFields`), the URL rule and the Open allowlists (`isUrl`, `isOpenableUrl`, `trustedOpen`), the bulk URL address policy (`BulkUrls.classifyBulkHttpUrl`), and the plain data a prompt shows (`Message`, `Incoming`, `TransferOffer`).
- **`org.bledrop.ble`.** The platform Bluetooth calls: `GattConnection` runs one GATT operation at a time, and `V3Peripheral` advertises the service and serves NAME and INFO, with the v3 CoC behind them.
- **`org.bledrop.share`.** The share sheet's logic (`ShareSession`) over a `Radio`; `BleRadio` is the real one.

## GATT

| Name | UUID | Properties |
|---|---|---|
| service | `b1ed0000-7e57-4c1b-9a3d-5d2c0f1e8a01` | primary |
| NAME | `b1ed0002-7e57-4c1b-9a3d-5d2c0f1e8a01` | read |
| INFO | `6c6a0001-2c8b-4a8e-9b1e-7a3c5f0d0001` | read: `version\|flags\|psm\|device_id[\|lan]` |

Everything else goes over the CoC whose PSM INFO gives (`SPEC.md`).

## Build and test

You need JDK 17 or later, an Android SDK with platform 36, and a Rust toolchain with the Android targets for the core. Point Gradle at the SDK with `ANDROID_HOME` or with `local.properties`:

```
cd native/android
echo "sdk.dir=$HOME/Library/Android/sdk" > local.properties
./gradlew :testDebugUnitTest :app:testDebugUnitTest :app:assembleDebug
```

Results land in `build/test-results/testDebugUnitTest/`. The unit tests run from this module, and read the shared vectors from `../../vectors/`: `V3BulkTest` reads `v3-files.json`, and `RulesTest` reads `bulk-url.json`. `CharacterizationTest` compares the URL and address rules with `src/test/golden/urlRules.txt`; run it with `BLEDROP_UPDATE_GOLDEN=1` to rewrite the golden after an intended change.

The build also needs `python3`: it runs `scripts/third-party-licenses.py` to make the app's Open-source licenses screen.

For Google Play, `scripts/android-release.sh` builds the signed bundle; the steps, the store listing (in `app/src/main/play/`) and the Console's forms are in [`docs/play-store.md`](../../docs/play-store.md).

The v3 bench (`MainActivity`) sends, pairs and goes direct to a receiver named by its INFO `device_id` prefix; see [`app/README.md`](app/README.md#v3-bench).

## Errors

A rule that fails throws `ProtocolException`, whose `reason` says which. A v3 step throws `V3Exception`: `V3NotSentException` when nothing reached the receiver, so a retry is safe, and `V3MaybeSentException` when it may have. Bluetooth failures are `BluetoothException`, whose `status` holds the GATT status or error code.

## Permissions

`BLUETOOTH_SCAN`, `BLUETOOTH_CONNECT` and `BLUETOOTH_ADVERTISE`. The minimum is API 29, the first with LE CoC (`createInsecureL2capChannel`).

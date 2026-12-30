# Sidepass for iPhone

Sidepass for iPhone and iPad: send links, text, secrets and files to a nearby device, and receive from it. Debug builds also carry test tools for hardware benches.

## Build and install

You need Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) and Rust from [rustup](https://rustup.rs). The Xcode project is generated, not committed.

```bash
cd native/ios-app
xcodegen generate
open Sidepass.xcodeproj            # and Run, or:

# unit tests in the simulator; no Apple account needed
../../scripts/ios-test.sh

# a build for a phone needs your own signing team (see below)
xcodebuild -scheme Sidepass -destination 'id=<DEVICE_UDID>' -allowProvisioningUpdates build
```

**Signing.** Simulator builds need no team. For a device, copy `Signing.local.xcconfig.example` to `Signing.local.xcconfig`, put your Apple Developer team ID in it, and run `xcodegen generate` again. That file is ignored by git. The bundle IDs, the app group `group.org.bledrop.nearlink` and the keychain group are registered to the project's team, so a build signed by another team needs its own: change them in `project.yml`, and the app group in `Shared/LastDesk.swift`, and keep those changes out of your pull request.

The Rust core for v3 (`native/core`) is built into `CoreLib/` by the `RustCore` target, which the app and its extension depend on: every build runs `scripts/ios-core.sh` for the SDK it builds, cargo rebuilds only what changed, and the library is replaced only when it changed. It needs rustup's cargo (`~/.cargo/bin`). `./scripts/ios-core.sh` alone builds both libraries.

Bundle ID **`org.bledrop.nearlink`**, from the app's earlier name: the bundle IDs, the app group and the keychain group keep it so installed apps keep their pairs. Display name **Sidepass**. App icon: `Sources/Assets.xcassets/AppIcon.appiconset`. Share Extension `SidepassShare` (`org.bledrop.nearlink.share`) is embedded and shows the same sheet as the app.

## Use

The app matches the Android app (`native/android/app/README.md`): the same home
screen, the same share sheet with the same words, the same guess of what text is, the same
rules for which PC gets a send, and the same receive prompts. The share engine is the Swift
port of Android's `ShareSession` in `native/ios/Sources/BledropShare`, tested with the
Android cases (`swift test --filter BledropShareTests` in `native/ios`). The words, colours
and drawing are `Shared/Present.swift`, `Shared/Motion.swift` and `Shared/Receiving.swift`,
tested with the Android app's cases in `Tests/`.

### Languages

The app speaks Android's languages with Android's words: English, German, Spanish, French,
Japanese, Korean, Brazilian Portuguese and Simplified and Traditional Chinese. The strings are
`Shared/Localization/<lang>.lproj`, keyed by Android's resource names. They are written by
`scripts/i18n.py` from the shared catalog in `i18n/` (see its README), and a test checks
them word for word against Android's `strings.xml`. Keys that start with `ios_` are the few
places iOS must say something else (Bluetooth permission, the Share Extension's Cancel).

### Home screen

**Files**, **Photos** and **Paste** tiles, the **Receive in background** card with a
**Can't receive yet** row and its fix, the line that says which name and key your PC sees
this phone as (with a breathing green dot while receiving), and "Share in any app sends here
too." Paste reads the clipboard only on the tap; with nothing copied, or when held, the sheet
opens on its field. Text a password manager marks concealed (`org.nspasteboard.ConcealedType`)
opens as a secret, as Android's `IS_SENSITIVE` does. Debug builds link to **Test tools**.

### The sheet

Shown by the app and by the Share Extension (System Share → **Sidepass**, for links, text,
files, photos and videos). Everything in the Android README's "Paste" and "Share → desk"
sections holds: the lock that flips secret and text, the tap on what is shared to edit it,
zero taps to the last PC when it is alone after a one second ring, the picker with key
colours, **last used** and **Different key than last time**, the drawing for each state,
"No PC nearby" after 8 seconds, VoiceOver names and a Done button in place of the auto-close.

Debug builds show any sheet state with no Bluetooth:

```bash
xcrun simctl launch booted org.bledrop.nearlink -demo countdown
# looking countdown secret_guess pick pick_first many different_key sending sent none
# bt_off no_permission no_permission_settings failed key_changed too_long pin_mismatch
# files_offered files_not_fetched files_refused files_no_room files_busy editor
```

`bledrop-share://send?text=…` opens the sheet with that text, and `&secret=1` opens it as a
secret (Android's `EXTRA_SECRET`).

### Files

Files are sealed a piece at a time into a copy in Caches (`BulkStream`, no size cap, memory
flat), served over LAN HTTP from a path nobody can guess, and offered over Bluetooth to the
key the sheet showed. Waiting for Accept ends after 150 seconds; a fetch has no deadline,
only a 60 second limit on standing still. File names are repaired before they are offered.

### Receive on the phone

The phone receives while the home screen is in front, or all the time with **Receive in
background**. Each arrival is a notification with **Ignore**, **Copy**, **Open** for a web
link, or **Accept** for a transfer; no answer in 60 seconds is Ignore. Tapping the
notification itself asks again inside the app. A secret is never shown, and is copied to
this phone only (not Universal Clipboard). Accepted files are fetched a piece at a time
under hidden names, checked (GCM tag, body hash, each name, length and SHA-256), and only
then shown in Files, On My iPhone › Sidepass.

### Paired devices (v3)

**Paired devices** on the home screen lists what this phone is paired with (`SPEC.md`),
with Remove, and **Pair a device**, which looks for receivers nearby that take v3 and asks
for the code the chosen one shows. A device pairing with this phone shows its code here and
as a notification; **Cancel** tells that device "declined", and closing the code only hides
it. Sends to a paired receiver go over v3 from the share sheet: once the sheet has reached
one, later sends go straight over L2CAP with no GATT (`kind=v3-direct`). The pairs and this phone's
`device_id` live in the app group, so the share extension sends over pairs the app made.

With a Linux PC, start the pairing on the PC (`bledropd pair`), not on the phone: BlueZ cuts
a link the iPhone opens a few seconds in (its battery read, then a refused bonding), which a
send fits inside but typing a code does not. A link the PC opens to the phone lasted 36 s.
When that cut ends a pairing started here, the phone says to start it on the PC.

### Where iOS differs, and why

- **No widget.** Android's widget flips receiving. An iOS widget runs outside the app and
  cannot start Bluetooth advertising, so it would show a switch that does nothing.
- **Progress shows on the home screen, not in a notification.** iOS notifications cannot show
  progress. Sends and accepted fetches show a progress card with Cancel there; the outcome is
  a notification.
- **Background time, and the phone locked.** Android keeps a foreground service and a wake lock
  for up to six hours. iOS keeps the Bluetooth advertisement in the background
  (`bluetooth-peripheral`), but serving or fetching files goes on only for the minutes iOS
  grants once the app leaves the screen, so a long transfer with the phone locked can stop.
  Accept opens the app for that reason.
- **The system's own sheet.** In the app the sheet is iOS's sheet, as tall as what it shows.
  It leaves as Android's does: a tap above it or a swipe down closes the share, but not while
  the field is up (what was typed is too easy to lose), and VoiceOver's escape drops an edit
  as Back does. iOS always shows a Share Extension in a full-height card of its own, so there
  the same content fills that card from the top. The card's swipe ends the extension, except
  while the field is up or files are offered (the extension cannot serve them once it is gone;
  **Cancel** stops them).
- **The Share Extension stays up for files.** It ends with its sheet, so for a file share the
  sheet waits until the PC has fetched them (or **Cancel**) instead of stepping aside.
- **Permission words.** iOS asks for Bluetooth, not Nearby devices, and cannot turn Bluetooth
  on for you, so those screens say so and offer **Open Settings**.
- **No "Time to take action".** iOS has no such setting, so the ring is always one second.
- **Shared state.** The app and the extension are two bundles, so the pairs live in the App
  Group `group.org.bledrop.nearlink` (folder `v3`, kept out of backups: a restored phone pairs
  again), and so does the last PC.

## Bench: receive (desk → phone)

Any `-bench…` launch argument opens the test tools in place of the home screen, and their
receiver keeps the app's own one down, so two never advertise at once.

```bash
xcrun devicectl device process launch --device <UDID> --terminate-existing --console --activate org.bledrop.nearlink -- -bench_receive
# stderr: bench_receive: copied from=… type=url chars=…
```

## Bench: v3 (home screen, debug builds)

```bash
# Share text from the real sheet, and press Send once the last PC is picked:
xcrun devicectl device process launch --device <UDID> --terminate-existing --console --activate org.bledrop.nearlink -- \
  -share_text "https://example.org" [-share_secret] -share_to <PC P-256 key hex> -share_send
# stderr: sidepass: v3-direct connect_ms=… session_ms=… total_ms=…

# Share an n MB file of random bytes the same way; -v3_no_url offers it on the CoC only,
# as with no network (SPEC.md §8.6). -accept_transfers accepts what comes in.
xcrun devicectl device process launch --device <UDID> --terminate-existing --console --activate org.bledrop.nearlink -- \
  -share_files 1 -share_to <PC P-256 key hex> -share_send [-v3_no_url]
# stderr: sidepass: v3 files CoC: sent … bytes on the CoC in … ms

# Pair with the receiver whose name starts with <prefix>; put the code it shows in the app's Documents:
xcrun devicectl device process launch --device <UDID> --terminate-existing --console --activate org.bledrop.nearlink -- -pair_with <prefix>
xcrun devicectl device copy to --device <UDID> --domain-type appDataContainer --domain-identifier org.bledrop.nearlink \
  --source code.txt --destination Documents/bench_code.txt
# stderr: pair_with: <name> paired
```

iOS keeps the service of an app that was killed (an older build, or another app that embeds an
older bledrop) in its GATT table, even across a Bluetooth toggle: a connecting central can see
the Sidepass service twice. Only the newest (highest handles) has a live app behind it, and
every sender uses that one.

Integrator overview: [`docs/sdk.md`](../../docs/sdk.md).



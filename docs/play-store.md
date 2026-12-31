# Publishing the Android app on Google Play

What to do in Play Console, and the answers to its forms, worked out from the code. The
listing text and pictures are in
[`native/android/app/src/main/play/`](../native/android/app/src/main/play/), in the layout
[Gradle Play Publisher](https://github.com/Triple-T/gradle-play-publisher) reads, so they
can be uploaded by hand now and by a script later.

## Before the first upload

These are not done yet, and each one blocks a useful public listing:

1. **Downloads for the computers.** The listing says what users need on the computer, but
   there are no public builds of the Mac, Linux or Windows apps yet (see
   [`releasing.md`](releasing.md)). Publish at least the Mac DMG and the Linux packages
   as GitHub releases first, and link them from the README, or users will install the
   phone app and have nothing to send to.
2. **Your Play developer account.** Its type decides the path to production:
   - *Personal* account made after November 2023: Google requires a **closed test with at
     least 12 testers, opted in for 14 days in a row**, before you can apply for
     production. Plan for that: invite testers early.
   - *Organization* account (for example for HKer-IO): no testing requirement, but it
     needs a D-U-N-S number for the organization.

   Either way, Google verifies your identity, and the developer name and contact email are
   shown on the listing.
3. **A trademark search for "Sidepass"** in the USPTO and EUIPO registers, Nice classes 9
   and 42 (see [`store-listing.md`](store-listing.md)).
4. **A short screen recording** for the foreground-service declaration (below): turning on
   **Receive in background**, closing the app, and a computer sending to the phone. Upload
   it unlisted (YouTube) or share it by link (Drive).

## One-time setup

1. **Make the upload key**, on your machine, once:
   ```bash
   scripts/android-upload-key.sh          # ~/.config/sidepass-release/upload.jks
   ```
   Add the four lines it prints to `~/.gradle/gradle.properties`, with your password.
   Back up the keystore and its password somewhere other than this machine. Never commit
   either. The script refuses to replace an existing key.
2. **Create the app** in Play Console: name *Sidepass*, default language English (United
   States), App, Free. A free app can never become paid later.
3. **Play App Signing**: keep Google's default (Google holds the app signing key, your key
   only signs uploads). If the upload key is ever lost or leaked, Play Console can reset it.

## Every release

1. Bump `versionCode` (and `versionName` when users would notice) in
   `native/android/app/build.gradle.kts`. Play refuses a version code it has seen.
   Write the release notes in
   `native/android/app/src/main/play/release-notes/en-US/default.txt` (500 characters at
   most). Commit.
2. Build and check the bundle:
   ```bash
   scripts/android-release.sh
   ```
   It builds `app-release.aab` from a clean tree, signs it with the upload key, checks the
   signature and that the native library uses 16 KB pages (Play rejects anything else for
   apps that target Android 15 and later), and prints the version and SHA-256.
3. Upload it to **Internal testing** first, install it from Play on a phone, and run
   through pairing, a secret and files with a computer. Then promote it to the closed
   test, and later to production.
4. Tag the commit `android-v<version>` ([`releasing.md`](releasing.md)).

## Store listing

| Field | Value |
|---|---|
| App name | `listings/en-US/title.txt`: *Sidepass: phone to computer* (30 characters at most) |
| Short description | `listings/en-US/short-description.txt` (80 at most) |
| Full description | `listings/en-US/full-description.txt` (4000 at most) |
| App icon | `graphics/icon/icon.png`, 512 × 512. Play rounds the corners itself |
| Feature graphic | `graphics/feature-graphic/feature.png`, 1024 × 500 |
| Phone screenshots | `graphics/phone-screenshots/`, five, 1200 × 2400 |
| Category | Tools (Productivity also fits) |
| Contact email | your choice: it is public |
| Website | `https://github.com/HKer-IO/bledrop` |
| Privacy policy | `https://github.com/HKer-IO/bledrop/blob/main/PRIVACY.md` |

The screenshots come from a Seeker running the debug build. The share-sheet ones use its
demo scenes (`--es sidepass_demo pick`, `secret_guess`, `sent`, `files_offered`), so the
receivers in them are made up. The status bar is cropped off. To retake them, see
"Screenshots" below.

The listing is English only. Play can show it in the app's other eight languages once the
text is translated: add `listings/<locale>/` folders with the same three files.

## App content

| Form | Answer | Why |
|---|---|---|
| Privacy policy | the URL above | |
| Ads | No ads | |
| App access | All functionality is available without special access | No login. Add a note for the reviewer: it needs a computer running Sidepass nearby, and link the screen recording |
| Content rating | Utility, productivity or tools. Then *No* to violence, sexuality, language, controlled substances, gambling. *Yes* to "users can share content with other users" (they can send to someone else's computer nearby), *No* to sharing location, *No* to purchases | Expect a low rating (Everyone / PEGI 3) with a "users interact" notice |
| Target audience | 18 and over | Keeps the app out of the Families policy; nothing in it is aimed at children |
| News app | No | |
| Government app | No | |
| Financial features | None | |
| Health | None | |
| Data safety | **No data collected, no data shared.** | Below |

### Data safety

Google counts data as *collected* when it leaves the device for the developer or a third
party, and lists end-to-end encrypted data among what does not need to be disclosed.
Sidepass has no servers. What the user sends goes directly to a device they chose,
end to end encrypted (`SPEC.md`), and the app has no analytics, crash reporting or ad
SDKs (its only libraries are AndroidX and Material Components). So the answer is "No data
collected" and "No data shared". Re-check Google's current definitions when filling the
form, and change the answer if the app ever adds a server, analytics or crash reporting.

### Foreground service declaration

The manifest declares `FOREGROUND_SERVICE_CONNECTED_DEVICE` for two services, and Play asks
why, with a video:

- **ReceiveService** runs only when the user turns on *Receive in background*. It keeps
  the phone's Bluetooth LE receiver (advertising, GATT server, L2CAP listener) running so
  the user's own computers can deliver links, text, passwords and files while the app is
  closed. It shows an ongoing notification with a **Turn off** button, and starts
  again after a reboot only if the user left it on.
- **SendService** runs after the user shares files: it holds them for the chosen computer
  to accept (90 seconds at most) and fetch over Bluetooth or the local network, then
  stops.

Both serve a connection to a companion device the user chose, which is what the
`connectedDevice` type is for.

### Other permissions

No permission here needs its own declaration form: there is no SMS, call log, all-files
access, background location or accessibility service. `ACCESS_FINE_LOCATION` is limited
to Android 10 and 11 (`maxSdkVersion 30`), where Bluetooth scanning requires it; Android
12 and later scan with `neverForLocation`.

## What Play will see in the build

- `targetSdk 36`, `minSdk 29` (Android 10).
- 64-bit ARM only (`arm64-v8a`). Play will not offer the app to x86 Chromebooks or 32-bit
  phones. Adding `x86_64` means another target in `scripts/android-core.sh`.
- No minification (R8 off), so no mapping file to upload. Play may suggest uploading
  native debug symbols; that is optional.
- `usesCleartextTraffic="true"`: needed for file transfers over the local network, where
  the body is already encrypted by Sidepass (`SPEC.md` §8.3), not by TLS.

## Screenshots

On a phone with the debug build and Sidepass receiving:

```bash
adb shell am start -n org.bledrop.app/.HomeActivity
adb exec-out screencap -p > home.png
# A share-sheet scene, over Sidepass's own home screen:
adb shell am start -n org.bledrop.app/.ShareSheetActivity -a android.intent.action.SEND \
  -t text/plain --es android.intent.extra.TEXT "https://example.org/recipes/lemon-tart" \
  --es sidepass_demo pick
adb exec-out screencap -p > pick.png
```

Crop the status bar off, and keep the long side at most twice the short one (Play's
limit): on a 1200 × 2670 screen, rows 150 to 2550.

# Sidepass for Mac

Menu bar app that receives and sends: Bluetooth through `BledropBLE` (CoreBluetooth), prompts through `UNUserNotificationCenter`. The bundle is `Sidepass.app`; its executable, process name, and bundle id stay `Bledrop` / `org.bledrop.Bledrop`.

## Build / install

```bash
cd native/macos
./build-app.sh          # → dist/Sidepass.app (ad-hoc signed)
./install.sh            # → /Applications/Sidepass.app (required for Start at Login); removes an old /Applications/Bledrop.app
# or a shareable disk image:
./package-dmg.sh        # → dist/Sidepass-0.1.0.dmg (drag to Applications)
open /Applications/Sidepass.app
swift test              # send path: sealed files served from disk
```

`./package-dmg.sh` builds `dist/Sidepass-*.dmg`. Default builds are **ad-hoc signed**. Gatekeeper may need **Open Anyway**. For a notarized DMG you need a **Developer ID Application** identity (not Apple Development) plus notary credentials, then:

```bash
export BLEDROP_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
export BLEDROP_NOTARY_PROFILE="bledrop"   # from: xcrun notarytool store-credentials bledrop
./package-dmg.sh
```

Or set `BLEDROP_NOTARY_KEY` / `BLEDROP_NOTARY_KEY_ID` / `BLEDROP_NOTARY_ISSUER` for an App Store Connect API key. Without both, the DMG is ad-hoc signed and is fine for your own Mac.

## Behavior

- Receives v3 only (`SPEC.md`): advertises the service and serves NAME and INFO, with the v3 CoC behind them and TCP on the local network. Pairing shows the code in a panel; paired devices live in `~/.config/bledrop/pairs.json`, with Paired Devices in the menu to remove one or set Accept Files Automatically
- Files **Accept** fetches the body after Local Network Allow (`NSLocalNetworkUsageDescription`; URLSession `waitsForConnectivity`); result toast Copied / Saved N files / Fetch failed. Clicking **Saved** shows the files in Finder
- A secret → clipboard (`NSPasteboard`). Files → `~/Downloads` (stage + exclusive rename, `O_NOFOLLOW`). A name already there is kept: the new file arrives as `notes 2.txt`
- `~/.config/bledrop/status.txt` matches desk schema (`receive` / `login` / `can_prompt` / …) and emits `xfer=` rows while Accept fetches; menu shows transfer % summaries, live while the menu is open
- Menu: one status line (with Cancel, Resume Receiving, Turn On Notifications…, or Open Bluetooth Settings… when that is the fix), Receive from Phones, Start at Login, Send Clipboard… (Send Clipboard as Secret… while Option is held), Send Files…, Quit. Hold Option while opening it to see the key; the tooltip always shows it. The icon dims while nothing advertises
- Start at Login follows System Settings › Login Items (`SMAppService` status)
- First-run asks Turn On / Not Now plus optional Start at login (Receive defaults off on fresh install). Notifications permission is asked once; System Settings opens only from the menu
- Single-instance `flock` on `receive.lock`
- Advertises only while Receive is on, screen unlocked, notifications allowed, and not paused
- Omits BLE local name on macOS so CoreBluetooth keeps the bledrop service UUID in the primary ADV when possible. Apple Continuity manufacturer data can still drop that UUID from the consolidated 31-byte packet; Linux senders then fall back to probing Apple devices over GATT (`native/linux/src/send.rs`)
- Prompt fields from `PromptModel` / `vectors/prompt-v1.json`
- **Send Clipboard…** sends the clipboard as a secret when a password manager marked it concealed (`org.nspasteboard.ConcealedType`: 1Password, Bitwarden and others), else as text; a marked clip never goes as plain text. **Send Clipboard as Secret…**, the Option alternate, sends it as a secret whatever the mark. These and **Send Files…** go over v3 only (`SPEC.md`): PAIRED to a paired receiver, straight to where it was last reached; ANON to an unpaired one that takes it; an unpaired secret pairs first, with the code typed in a dialog. A receiver is found by GATT NAME and INFO and named by INFO's `device_id`; one without INFO needs a newer Sidepass. Files are held open and sealed as they are fetched, over the URL or the CoC; more than 256, or names too long for one offer, are refused before the scan. Advertising pauses only for the scan and the offer, then follows Receive again. The menu says "Waiting for … to accept…" until the receiver has fetched every byte (Sent toast) or 90 s pass with no fetch ("didn't accept"). Cancel in the menu stops a send at any point. Each send first asks which receiver gets it, before any scan: the paired receivers (name and the first 8 digits of the device id, the last target preselected) and **Others Nearby…**, which scans and asks among all it finds. A paired one goes straight to where it was last reached, over the local network or Bluetooth; if it is not there, a scan looks for it alone. With nothing paired, the send scans and asks at once.
- Product contract: [docs/desktop.md](../../docs/desktop.md) (shared status schema, desk send)

## Local Network (transfer bulk)

First Accept→HTTP may show **Local Network**. Allow it, or toggle in System Settings → Privacy & Security → Local Network → Sidepass. Without Allow, setup decrypts but bulk fetch fails.

## Dev binary (no bundle)

```bash
swift run Bledrop
```

TCC may attribute Bluetooth to Terminal unless you run the `.app` bundle.

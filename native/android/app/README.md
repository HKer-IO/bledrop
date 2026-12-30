# Sidepass for Android

The Sidepass app for Android: it sends and receives bledrop v3 (`SPEC.md`) with the desks and the iPhone, and holds the v3 bench used for hardware checks.

## Build / install

```bash
cd native/android
./gradlew :app:installDebug
```

APK: `app/build/outputs/apk/debug/app-debug.apk`. Launcher icons: `res/mipmap-*/ic_launcher{,_round}.png` (Sidepass radar); wired via `android:icon` / `android:roundIcon`.

## Use

### Home screen

The launcher opens `HomeActivity`. Under its title are three jobs:

- The **Files** and **Photos** tiles send what you pick.
- The **Paste** tile sends what you copied, as a link, as text or as a secret (see below).
- The card under the tiles holds the **Receive in background** switch. The line under the card says which name and key your desk sees this phone as, and a green dot beside it breathes while the phone is receiving. When the phone cannot receive, the card adds a **Can't receive yet** row with the button that fixes it, and the line under the card gives the reason.

Share in any other app sends here too, and the screen says so at the bottom. The screen has no text box. Every send opens the same bottom sheet as a share from another app, so the rules below apply.

The v3 bench screen is `MainActivity` (see [v3 bench](#v3-bench)). It has no launcher icon or link: start it with adb.

### Paste

**Paste** reads the clipboard when you tap it, and at no other time. With nothing copied the tile shakes, the screen says "Nothing copied.", and nothing is sent.

The sheet guesses what the text is. The same guess applies to text shared from another app. The first row that fits wins:

| The text | Goes as |
| --- | --- |
| The app it came from flagged it sensitive, as password managers do on Android 13 and up | Secret |
| A link (`http://` or `https://`) | Link |
| One word with no spaces that is 4 to 10 digits | Secret |
| An email address | Text |
| One word with no spaces, 8 characters or more, that mixes two of lower case, upper case, digits and symbols. Letters alone count only with a capital after the first letter | Secret |
| Anything else | Text |

The guess leans toward Secret on purpose. Guessed a secret by mistake, the text is only hidden. Guessed text by mistake, a secret would show on the desk. So `correct-horse`, `hunter22` and `aBcDeFgH` open as secrets, while `Wednesday`, `user@example.com` and `hunter2` open as text.

A lock at the right end of the sheet's header shows the guess: closed for a secret, open for a link or text. One tap flips it, until the sheet starts to send. A flip during the one second before an automatic send starts that second over. The lock is not shown for files, or for text that can go only one way.

The sheet finds the desk as it does for any text: zero taps to the last desk when it is the only one nearby, otherwise the picker. What differs for a secret:

- The sheet shows **Secret** and the length, never the text.
- It goes out only PAIRED (`SPEC.md` §6): to a desk this phone is not paired with, the sheet asks for the code the desk shows, pairs, and sends in the same session. It never goes out ANON.
- It is sent as it was copied, spaces and line ends included. A link or text has the space around it removed.
- A secret that is empty, longer than 2000 characters, or holds control characters is refused before Bluetooth is touched. Flagged text that the secret format refuses is refused too, and is not sent as text.

Any app can start the sheet with the boolean `org.bledrop.app.SECRET` extra. That only makes its own text open as a secret.

### Receive on the phone

`ReceiveService` is a foreground service that advertises this phone and asks about each arrival with a notification: **Ignore**, **Copy**, and **Open** for a web link. No answer in 60 seconds is Ignore. It runs while the home screen is in front, or all the time when **Receive in background** is on. The **Sidepass receive** home screen widget flips the same switch.

It never runs without the Nearby devices permission and notifications, because a sender would report as sent what nobody sees. A secret is never shown in the notification.

A transfer prompts with **Ignore** and **Accept**. The prompt names each file and its size, or the length of a secret, and the address Accept fetches from. Nothing is fetched before Accept. Files are fetched a piece at a time into hidden pending entries in `Downloads/Sidepass` and shown only after the whole transfer checks out (GCM tag, body hash, each name, length and SHA-256); one mismatch removes everything. There is no size cap: the phone's free space is the bound. A notification shows progress while they arrive. A secret transfer goes to the clipboard and never to a file. An offer with no HTTP location, or one at an address the phone refuses, shows a note and no Accept.

The bench screen's **Start receive** stops the service first, so the two never advertise at once.

### Share files → desk

Share files or photos from any app → **Sidepass** (`ACTION_SEND` / `ACTION_SEND_MULTIPLE` with `EXTRA_STREAM`), or use **Files** / **Photos** on the home screen. A `text/plain` share with text stays a text share, even with a picture attached. Only `content://` streams are read.

1. The sheet finds the desk exactly as for text: zero taps to the last desk when it is alone, otherwise the picker.
2. The phone holds the files open and seals them a chunk at a time as the desk fetches them (`V3Bulk`, `SPEC.md` §8), so nothing is copied first.
3. The offer goes over the v3 session: PAIRED to a paired desk, ANON to any other, which the desk then shows as unverified.
4. The sheet shows **Accept on (desk)** for three seconds and steps aside. From there a notification reports the send the way a browser reports a download: **Waiting for (desk) to accept**, then a progress bar with bytes sent and **Cancel**, then **Sent (name) to (desk)** or why it stopped. With notifications blocked, the sheet stays up and reports instead.

There is no size cap. Memory use does not grow with the files: a 4.3 GiB file went through with the app at about 139 MB. What does bound a send:

- One v3 body carries at most 2^40 bytes (`V3Bulk.MAX_PLAIN`).
- The file names must fit the offer, one 16384-byte record. That is hundreds of files with ordinary names.
- Over the local network, phone and desk must be on the same one; mobile data does not count. Without it, the desk fetches over the CoC.
- Waiting for Accept ends after 150 seconds. A fetch has no deadline, only a 60 second limit on standing still.
- One send at a time. A new one replaces the old.

File names are repaired before they are offered (path separators and hidden characters replaced, repeats numbered), because receivers refuse a transfer over one bad name.

### Share a link or text

1. Desk: Mac `Sidepass.app` or Linux `bledropd` advertising.
2. On the phone, Share a link or text → **Sidepass** (`ACTION_SEND` / Process text). A bottom sheet (`ShareSheetActivity`) opens over the app you shared from. Text that looks like a secret opens as one, with the lock in the header to flip it (see Paste above). The rest of this section is about a link or text.
3. The sheet connects to each desk it hears and reads its key.
   - One desk nearby, and it is the desk you sent to last: a ring closes around the desk over one second, beside **Change PC** and **Send now**, then the sheet sends with no further tap.
   - A first desk, a desk with a different key, or several desks: the sheet lists them in one card, each with its 8-hex key and a square in the colour of that key, and puts a checkmark on the chosen row. The desk you sent to last has **last used** beside its key. It sends when you tap **Send to …**. The key is the one the desk prints in its tray menu.
   - A row is chosen for you only when it is the desk you sent to last, or when it is the only desk and you have never sent to one. Otherwise you tap a row first.
   - A desk that shows the last desk's name under another key is marked **Different key than last time** and is never chosen for you. That is a reinstall or a device posing as your desk. Compare the key with the tray menu. The sheet says where the key is printed only when it is needed to tell rows apart: two desks show the same name, or a row has this mark.
4. "Sent" means the desk took it. Accept **Open** / **Copy** on the computer. The sheet closes itself 1.5 seconds after it says Sent, or on a tap. With TalkBack on it stays until **Done**.

Above its title the sheet draws the send: this phone, the desk, and a line between them. One drawing covers every state.

| State | Drawing |
| --- | --- |
| Looking | Rings spread from the phone, and the desk is an empty dashed circle. |
| Countdown | The desk has its colour and first letter, and a ring closes around it over the cancel window. |
| Sending | Dots travel from the phone to the desk. |
| Files offered | Dots travel and the desk pulses. |
| Sent | The line and the desk turn green and a tick draws itself. |
| Failed, with a desk named | The desk turns the warning colour and shakes once. |

The picker and the states that name no desk have no drawing. A desk's colour comes from the first four hex digits of its key, so the same key has the same colour in the picker and in the drawing, and a desk that shows a known name under another key has another colour. The colour is a help and not a check: many keys share a colour, so the key digits stay on screen.

The drawing says nothing the title does not, and a screen reader skips it. The seconds of the countdown are spoken with the title, and the picker is announced as "Choose a PC". With animations turned off in Android's settings, each state shows as a still picture of where its motion ends and nothing shakes.

The sender name the desk shows is the phone's device name. The last desk is remembered by its full key and its name in app preferences. Only the key decides whether a send needs a tap. Desk names are cleaned before they are shown: control, bidi and other invisible characters are dropped and the name is cut at 20 characters.

A slow desk is waited for. One connect and read gets 10 seconds, because a real connect took up to 3.9 seconds and more in tests (multiples of the desk's 1.28 second advertising interval). "No PC nearby" shows after 8 seconds with nothing heard, or once every desk that was heard has failed to answer, at most 18 seconds in.

The sheet follows the system dark theme and font size, and names each row for a screen reader as name, key letter by letter, signal, and whether it was last used or has a different key. Signal is spoken and not drawn. The one second cancel window grows with Android's "Time to take action" accessibility setting.

What the sheet does not defend against:

- Any app on the phone can start the share activity with its own text. That is how Android share targets work. The desk's Accept prompt is the gate, as for any nearby sender.
- If the response to the last write is lost and the sheet retries, the desk can show its prompt twice.
- A device that copies the last desk's public key can receive ciphertext it cannot read and make the sheet say "Sent". The content stays confidential.

Debug builds can show any sheet state with no Bluetooth:

```bash
adb shell "am start -n org.bledrop.app/.ShareSheetActivity -a android.intent.action.SEND -t text/plain \
  --es android.intent.extra.TEXT 'https://example.org/' --es sidepass_demo countdown"
# looking countdown secret_guess pick pick_first many different_key sending sent none bt_off no_permission
# no_permission_settings location_off failed key_changed too_long pin_mismatch
# files_offered files_not_fetched files_refused files_no_room files_busy
```

`secret_guess` shares a made-up password, so the header shows **Secret** with the lock closed, and a tap on the lock starts its 60 second countdown over. Any other demo opens as a secret when its text looks like one, or with `--ez org.bledrop.app.SECRET true`.

Release builds do not read the `sidepass_demo` extra.

### v3 bench

`MainActivity` times v3 sends and writes each step to `adb logcat -s bledrop-bench`. `<id>` is the start of the receiver's device id, as the receiver shows it.

```bash
A="adb shell am start -n org.bledrop.app/.MainActivity"
$A --es v3_send 009bf726                          # one send; PAIRED when paired, else ANON
$A --es v3_send 009bf726 --ez v3_secret true --ei v3_count 5 --es bench_payload s1
$A --es v3_pair 009bf726                          # pair; type the code, or --es v3_code 123456 in a second start
$A --es v3_direct x                               # to the newest pair at its last address, no scan
adb logcat -s bledrop-bench
```

**Share a file from adb (debug builds):** adb cannot grant a read permission on another app's content, so debug builds serve `files/bench/` through their own provider. With Wi-Fi off the v3 offer names only its CoC (`SPEC.md` §8.6).

```bash
cat x.bin | adb shell "run-as org.bledrop.app sh -c 'mkdir -p files/bench && cat > files/bench/x.bin'"
adb shell am start -a android.intent.action.SEND -t application/octet-stream \
  --eu android.intent.extra.STREAM content://org.bledrop.app.benchfiles/bench/x.bin \
  -n org.bledrop.app/.ShareSheetActivity
adb logcat -s bledrop-v3 SidepassSend   # v3 files CoC: sent … bytes on the CoC in … ms
```

Integrator overview: [`docs/sdk.md`](../../../docs/sdk.md).

## Notes

- Depends on the root `:bledrop` library, which carries the Rust core.
- A fetch over the local network needs Wi‑Fi on the same LAN as the desk; the Mac must Allow Local Network.

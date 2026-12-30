# Desktop apps

How the Mac, Linux and Windows receivers behave, and the contract they share. Wire
rules are in [`SPEC.md`](../SPEC.md); each app's README covers building and running it.

## Goal

After one install, a person receives links, text, secrets and files from a phone,
and sends the clipboard or files back, from the menu bar or tray. No terminal needed.

## One process per user

| | macOS | Linux | Windows |
|---|---|---|---|
| App | `Sidepass.app`, Swift ([`native/macos`](../native/macos)) | `bledropd`, Rust ([`native/linux`](../native/linux)) | `sidepass.exe`, Rust ([`native/windows`](../native/windows)) |
| Bluetooth | CoreBluetooth, in process | BlueZ over D-Bus, in process | WinRT, in process |
| Prompts | `UNUserNotificationCenter` | `org.freedesktop.Notifications` with actions | Message boxes |
| Menu | Menu bar item | Tray icon (StatusNotifierItem) | — |

Each runs as the logged-in user, inside the user's session. Nothing runs as root or
as a system service. On Omarchy, the [bar plugin](../contrib/omarchy-bledrop) runs
`bledropd` as its own service and draws the panel.

On macOS and Linux only one receiver runs at a time per user: each takes an exclusive
`flock` on `~/.config/bledrop/receive.lock`.

## When a desktop advertises

```
advertise = Receive is on
        and the session is active and unlocked
        and the app can show a prompt (notifications allowed, actions supported)
        and nobody paused it
```

A locked screen or a switched-away user stops advertising (SPEC §2). An app re-checks
this whenever one of its inputs changes. Linux also offers **Pause for 15 minutes**
when someone ignores several prompts in a row.

## Prompts

Use each OS's own notifications. Do not draw custom banners or work around Focus or
Do Not Disturb.

| Arrives | Buttons | Clicking the notification itself (Linux) |
|---|---|---|
| Link that passes the Open rule | Ignore, Copy, Open | opens it |
| Text, or a link that does not | Ignore, Copy | copies it |
| Secret | Ignore, Copy | copies it |
| Files | Ignore, Accept | accepts |

- An unanswered, dismissed or expired prompt counts as Ignore. On Linux the daemon
  closes its own prompts after 60 seconds.
- A secret's text is never shown.
- The prompt's fields (site, preview, the paired or not paired marker) come from
  `vectors/prompt-v1.json`, which every platform tests against. The app only maps them
  onto what its notification API can show.
- Re-check that a link is `http://` or `https://` right before opening it. If the OS
  cuts a long address, Copy is the safe choice; do not add a custom window.
- Accepted files go to `~/Downloads`, written under hidden names, checked, and renamed
  into place only when the whole transfer checks out (`O_NOFOLLOW`, no overwrites).

## Sending from a desktop

The process that owns the Bluetooth radio also sends, so two programs never fight
over it:

- **macOS:** menu items Send Clipboard…, Send Clipboard as Secret… (hold Option) and
  Send Files….
- **Linux:** the tray's Send clipboard, Send clipboard as secret… and Send files…, the
  same in the Omarchy panel, and `bledropd send` on the command line.

Every send first asks which device gets it: the paired devices, the last one first,
and **Others nearby…**, which scans. The clipboard goes as a secret when a password
manager marked it (`org.nspasteboard.ConcealedType` on macOS,
`x-kde-passwordManagerHint` on Linux); a marked clip never goes as plain text.

## Status contract

The Mac app and `bledropd` publish the same `key=value` lines, which the Omarchy panel
and any other tray can parse. `bledropd status` prints them; the Mac app writes them to
`~/.config/bledrop/status.txt`.

```
name=…
key=…
receive=true|false
login=true|false
locked=true|false
session=true|false
can_prompt=true|false
paused=true|false
advertising=true|false
xfer=<id>|<phase>|<done>|<total>|<from>|<kind>|<count>|<label>
```

There is one `xfer=` line per transfer in progress. On Linux the same controls are on
D-Bus as `org.bledrop.Receiver1` (`Pause`, `Resume`, `Status`, `Send`).

## Start at login

Off until the user turns it on. Never install anything that turns receiving on for
every account on the machine (SPEC §10).

| | How |
|---|---|
| macOS | `SMAppService`, from the menu or the first-run card. The app must be in `/Applications`. |
| Linux | A systemd user unit: the menu's Start at login, or `bledropd login on` |
| Omarchy | The plugin's service starts the daemon; `login on` is not used |

## Name and key

A desktop is known by the computer name set in the OS, cut to 20 bytes on the air,
and by its key: the first 8 hex digits of its device ID, shown in the menu. There is no
rename inside the app.

## Choices we made

These were considered and turned down. Please open an issue before reopening one.

| Considered | Why not |
|---|---|
| Electron or Tauri shell | Too heavy for something that is always running |
| A system service, or running as root | Prompts belong to one user's session, and so does presence on the air |
| Flatpak | It must register a GATT service and an L2CAP listener with the system's BlueZ, which means opening the system bus and the network namespace, at which point the sandbox protects nothing |
| A custom notification window | Each OS's own notifications already handle Focus, Do Not Disturb and accessibility |
| Mac App Store build | The sandbox gets in the way of the Bluetooth and file handling the app needs |

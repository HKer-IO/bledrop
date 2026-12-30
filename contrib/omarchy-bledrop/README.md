# Sidepass for Omarchy

Get links, text, secrets and files from your phone to your Omarchy desktop over Bluetooth or your Wi-Fi, and send the clipboard or files back. No cloud account: every message waits in a notification until you take it.

Sidepass is a bar widget with a panel, and a background service that runs the `bledropd` receiver.

![Sidepass in the Omarchy bar](preview.png)

## What you need

- Omarchy 4.5 or later (`omarchy-shell`)
- A Bluetooth adapter that BlueZ can use for Bluetooth Low Energy, with the `bluetooth` service running
- A phone with a Sidepass sender:
  - TODO(release): link the iOS App Store and Google Play listings here.
- On x86_64 nothing else: the plugin bundles `bledropd`. On other CPUs, install it from the AUR (`yay -S bledropd`) or build it (see [Build the daemon](#build-the-daemon)).

`wl-clipboard`, `xdg-utils`, `jq` and `omarchy-file-select` ship with Omarchy and are used for Copy, Open and sending files.

## Install

```bash
omarchy plugin add https://github.com/zerg000000/sidepass-omarchy --enable
```

Click the mark in the bar and turn receiving on.

To pair a phone, choose **Pair a device** in the phone's app. This computer shows a 6-digit code in a notification; type it on the phone. Unpaired phones can still send links, text and files, which arrive marked *(not paired)*. Secrets only go between paired devices.

## Use

- **Left-click** the mark to open the panel: this computer's name and key, whether it is ready to receive and why not, the receive switch (`a`), **Resume** after a pause (`r`), **Send clipboard…** (`s`), **Send files…** (`f`), and transfers in progress.
- **Right-click** turns receiving on or off.
- The mark is bright while this computer can be found, dim while it cannot, and struck through when receiving is off.

### Receiving

Every message arrives as a notification. A click on the card does the one thing the message is for; closing it ignores the message.

| Arrives | A click | Buttons |
|---|---|---|
| Link | opens it | **Copy**, **Open** |
| Text, or a link that is not safe to open | copies it | **Copy** |
| Secret | copies it | **Copy** |
| Files | accepts them | **Accept** |

Files are saved to `~/Downloads`.

### Sending

**Send clipboard…** sends what you copied: as a secret when a password manager marked it (KeePassXC and `wl-copy --sensitive` do), else as text. For a password copied from somewhere that does not mark it, use **Send clipboard as secret…** in the tray, or `sidepass-send secret`. **Send files…** opens the file chooser. A notification asks at once which receiver gets it: your paired devices, the last one first, and **Others nearby…**, which looks for the rest over Bluetooth. A link, text or secret to a paired device on this network arrives in about a second. Another notification tells how it went. A secret to a device this computer isn't paired with pairs first: that device shows a 6-digit code, and you type it in the field that appears in the panel. The secret goes once the codes match, and later secrets go straight to that device.

### Commands, keys and the Omarchy menu

The plugin answers `omarchy-shell io.github.zerg000000.sidepass <command>`:

| Command | Does |
|---|---|
| `status` | Prints the receiver's state as `key=value` lines |
| `receive on`, `receive off`, `receive toggle` | Turns receiving on or off |
| `resume` | Ends a pause |
| `sendClipboard` | Sends the clipboard: as a secret when a password manager marked it, else as text |
| `sendFiles` | Opens the file chooser, then sends |

Keys, in `~/.config/hypr/bindings.lua` (pick any free keys):

```lua
o.bind("SUPER + ALT + N", "Sidepass", { panel = "io.github.zerg000000.sidepass" })
o.bind("SUPER + ALT + SHIFT + N", "Send clipboard with Sidepass", "omarchy-shell io.github.zerg000000.sidepass sendClipboard")
```

Omarchy menu: plugins cannot add menu rows, so add these yourself under **Share**, inside the braces of `~/.config/omarchy/extensions/omarchy-menu.jsonc`. They hide themselves once the plugin is removed.

```jsonc
"trigger.share.sidepass-clipboard": {"icon":"󰑫","label":"Clipboard with Sidepass","when":"[[ -d $HOME/.config/omarchy/plugins/io.github.zerg000000.sidepass ]]","action":"omarchy-shell io.github.zerg000000.sidepass sendClipboard"},
"trigger.share.sidepass-files": {"icon":"󰑫","label":"Files with Sidepass","when":"[[ -d $HOME/.config/omarchy/plugins/io.github.zerg000000.sidepass ]]","action":"omarchy-shell io.github.zerg000000.sidepass sendFiles"},
```

## Settings

In Setup › Plugins, or the widget's entry in `shell.json`:

| Setting | Default | Meaning |
|---|---|---|
| Check every (seconds) | `5` | How often to look for the receiver while it is not running |
| Custom bledropd path | empty | Run this `bledropd` instead of the one the plugin finds |

## Privacy and security

- While receiving is on, the screen is unlocked and you are the active user, this computer advertises its name and an 8-character key over Bluetooth. Turn receiving off to stop.
- Messages are end-to-end encrypted, and those from a paired device are also authenticated. Nothing goes through a server.
- Nothing is copied, opened or saved until you click.
- This computer's key and its paired devices live in `~/.config/bledrop`. The receiver's log is `~/.local/state/sidepass/bledropd.log`.
- The plugin runs with your user's permissions, like every Omarchy plugin. It needs no root and installs nothing outside its own folder.

## Troubleshooting

- **"bledropd isn't installed"**: there is no bundled daemon for this CPU. Run `yay -S bledropd`, build one (see below), or set **Custom bledropd path**.
- **The mark says "Not running" after `omarchy plugin update`**: run `omarchy-restart-shell`. The shell can load the plugin while the update is still writing it, and keeps that failure until it restarts.
- **"Not ready yet" or the phone does not see this computer**: check `bluetoothctl show` says `Powered: yes`, and read the log above.

## Build the daemon

The AUR package `bledropd` builds the same source: `yay -S bledropd`. A system `bledropd` is used before the bundled one and is updated with the rest of the system.

`src/` holds the source of the bundled `bledropd`, and `bin/SHA256SUMS` the checksum of each bundled build.

```bash
cd src/native/linux
cargo build --release --locked      # needs dbus and pkgconf
```

Put the result on your `PATH` as `bledropd`, or set **Custom bledropd path** to it. A `bledropd` on your `PATH` is used before the bundled one.

## Remove

```bash
omarchy plugin remove io.github.zerg000000.sidepass --yes
```

The receiver stops by itself within half a minute. To forget this computer's key and paired devices as well, delete `~/.config/bledrop` and `~/.local/state/sidepass`.

## License

MIT. See [LICENSE](LICENSE).

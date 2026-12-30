# bledropd

The Linux receiver and sender. One process in the user's session: Bluetooth through BlueZ, a tray menu, and prompts through `org.freedesktop.Notifications`.

Receives v3 only (`SPEC.md`): links, text, secrets and files. While receiving, it listens for the v3 CoC on PSM `0x83` and serves INFO only while that listener is up, and takes v3 over TCP on the local network too. Pairing shows the code in a notification until it ends; `bledropd pairs` lists the pairs and `bledropd unpair` removes one. Files Accept fetches over HTTP (no redirects; local-network address literals only, host names refused), or over the offer's CoC when there is no HTTP location or it does not answer. Secrets and text go to the clipboard (`wl-copy` / `xclip`); files are opened a chunk at a time into staged files under `~/Downloads` (`O_NOFOLLOW`) and renamed only after the last chunk opens, so their size is bounded by the disk and not by memory. The fetch has no overall deadline, only a 30 second limit on standing still.

Advertising runs only while all of these are true: Receive is on, the Wayland or X11 session is active and unlocked, the notification server offers actions, and nobody has paused it.

## Build / install

```bash
cd native/linux
cargo build --release
./install.sh                 # → ~/.local/bin/bledropd + applications/bledrop.desktop
# ENABLE_LOGIN=1 ./install.sh  # also systemctl --user enable bledrop.service
# PREFIX=/usr/local sudo -E ./install.sh   # optional system-wide binary (unit still per-user)
```

Shareable artifact (no root):

```bash
./package.sh                 # → dist/bledropd-0.1.0-linux-<arch>.tar.gz
# on the target host:
tar xf bledropd-*.tar.gz && cd bledropd-* && ./install.sh
```

Distro packages:

```bash
packaging/build.sh           # → dist/bledropd_0.1.0_amd64.deb, bledropd-0.1.0-1.x86_64.rpm, bledropd-0.1.0-1-x86_64.pkg.tar.zst
packaging/build.sh deb       # or one of: deb rpm arch
```

Each is made by its distro's own tool in a rootless podman container. The `.deb` and the `.rpm` carry one binary built on Debian 12, so it runs on that C library and newer. The Arch package builds from source. All three install the layout in `packaging/stage.sh`: `/usr/bin/bledropd`, the user unit, the desktop entry and the three icons. None enables the unit for every account (SPEC §10); a user starts it from the app menu or runs `bledropd login on`.

The AUR package `bledropd` is a separate recipe, `packaging/aur/PKGBUILD`. It builds from the public plugin repository's tag `bledropd-v<version>`, which carries this source under `src/`. `packaging/aur.sh AURDIR` fills in the version and checksum and writes `.SRCINFO`; see [RELEASING.md](../../contrib/omarchy-bledrop/RELEASING.md).

There is no Flatpak. The daemon registers a GATT service and an L2CAP listener with the system's BlueZ, which a Flatpak sandbox only allows with the system bus and the network namespace both opened up, at which point the sandbox protects nothing.

## Desktops

Tested on real sessions with the installed `.deb` (Debian 13 guest):

| Desktop | Tray | Card click | Notes |
| --- | --- | --- | --- |
| KDE Plasma 6.3 | drawn | answers | |
| Xfce 4.20 | drawn | dismisses | The default answer is drawn as a button, so the card does not show that answer twice. |
| GNOME 48 | none without the AppIndicator extension | answers | Launching Sidepass again shows a status card with the switches. The app's right-click menu has Turn on, Turn off and Pause. Buttons show when the banner is expanded. |

Other desktops with a StatusNotifierItem tray and a notification server that offers actions should behave like one of these. None has been tested.

The quick actions talk to a running bledrop. With none running, Turn on and Turn off only save the choice for the next start, and Pause does nothing.

Prompts are plain `org.freedesktop.Notifications`, so every desktop's own notification server draws them. `desktop-test/` holds the harness that proves this on real sessions: `desktop-test/scenario.sh gnome|plasma|xfce OUT` logs a KVM guest into that desktop, installs nothing itself, and drives the installed package with real sends over a virtual radio, capturing the screen at every step.

## Omarchy bar

On Omarchy, [`contrib/omarchy-bledrop`](../../contrib/omarchy-bledrop/) is installed with `omarchy plugin add` (see that README). The plugin ships `bin/bledropd` and does not use `install.sh`. While a transfer is moving bytes, `bledropd status` adds one `xfer=` line per transfer and the panel draws a bar for each.

## iPhones and BlueZ's battery plugin

On a stock BlueZ, bluetoothd drops an iPhone about 3 s after it connects. BlueZ's battery plugin reads the phone's Battery Level. iOS allows that only over an encrypted link, so bluetoothd asks the phone to pair. bledrop does not pair, so the pairing fails, and bluetoothd hangs up two seconds later (`device_bonding_complete` in BlueZ's `src/device.c`). While bluetoothd asks, it also loses its answer to whatever the phone was reading over GATT, and the phone's reads stall until the hang-up.

Both sides work around it:

- Sidepass for iOS remembers a PC's key and name after reading them once, and sends over L2CAP without GATT discovery.
- bledropd removes an unpaired device with a Battery Service from BlueZ once it disconnects. On its next connection, bluetoothd has to discover the phone's services before it can read the battery, and the phone's reads are done by then. Paired devices are never removed. The log line is `forgot dev_… so bluetoothd does not read its battery on the next connection`.

That makes sends work, but a link the phone holds open is still cut about 5 s in: pairing from the iPhone, and files fetched over Bluetooth (no shared network). To stop the cut, turn bluetoothd's GATT client off for links other devices open to it. bluetoothd then reads nothing from a phone that connects; links it opens itself, to keyboards, mice and headphones, still read their battery level. It is one line in bluetoothd's own configuration, so it needs root:

```bash
sudo sed -i 's/^#\?Client = .*/Client = false/' /etc/bluetooth/main.conf   # under [GATT]
grep -n '^Client' /etc/bluetooth/main.conf                                 # Client = false
sudo systemctl restart bluetooth
```

bledropd reads `main.conf` when it starts, and logs either `no battery read to guard` or how to set it. A heavier alternative is to turn the battery plugin off altogether (`bluetoothd -P battery` through `systemctl edit bluetooth`), which also loses the battery level of devices the desktop connects to.

## Sending to a Mac

On a network shared with the receiver nothing needs setting. Every receiver listens on the local network, so a send needs Bluetooth for one GATT read at most (its INFO), and none at all to a paired receiver bledropd reached there in the last 7 days. On BlueZ's defaults a Linux desktop sent to a MacBook Pro five times out of five: paired in about 1.1 s with no Bluetooth, unpaired in 6–20 s, most of it the scan and one read.

With no shared network the whole session runs over Bluetooth, and there BlueZ's 420 ms supervision timeout (`[LE] ConnectionSupervisionTimeout`, default 42 in 10 ms units) can drop a link to a MacBook, whose radio is shared with Wi-Fi: sends fail or take 30–40 s for minutes at a time. Apple asks accessories for 2–6 s. To set 4 s, which needs root and drops Bluetooth for a second:

```sh
sudo sed -i 's/^#\?ConnectionSupervisionTimeout=.*/ConnectionSupervisionTimeout=400/' /etc/bluetooth/main.conf   # under [LE]
sudo systemctl restart bluetooth
```

To go back, set it to 42 and restart: an emptied line leaves the kernel on the last value until the machine restarts. bledropd logs the value from `main.conf` when it registers.

## Run

```bash
bledropd receive on
bledropd
```

The status menu has Receive, Start at login, Send clipboard as secret…, Send files…, and Quit. Product contract: [docs/desktop.md](../../docs/desktop.md).

Desk send runs inside this process so BlueZ is not contended by an external central. The tray's Send clipboard (`send --clipboard`) sends the clipboard as text, or as a secret when a password manager marked it (`x-kde-passwordManagerHint`, which `wl-copy --sensitive` and KeePassXC set): a marked clip never goes as plain text. Send clipboard as secret (`send --secret`) sends it as a secret whatever the mark, for a password copied from somewhere that does not mark it. Files go by `send --files`, and any text by `bledropd send TEXT`. The receiver keeps advertising and serving during the send, so a phone can still reach this desk. Every send from the tray, the panel or `bledropd send` first asks, in a notification and before any scan, which receiver gets it: the paired ones (`name · key`, the last target first, four at most) and **Others nearby…**. A link, text or secret to a paired receiver reached on the local network in the last 7 days goes straight there over TCP with no scan and no Bluetooth, in about a second; files, or a receiver that does not answer there, scan for that receiver alone. **Others nearby…** scans and asks among all it finds. With nothing paired, the send scans and asks at once. The one chosen becomes the last target. Scripted sends (`send --v3`, `BLEDROP_SEND_TO`) are not asked: they go to the receiver named, else straight to the last target, and after a scan a lone receiver that was also the last target gets it directly. The last target is kept in `~/.config/bledrop/send_target`. With no receiver running, `bledropd send` uses the adapter itself.

```bash
bledropd status
bledropd pause 60
bledropd resume
bledropd send https://example.com
bledropd send --clipboard
bledropd send --secret
bledropd send --files ~/shot.png
bledropd login on
```

Start at login writes `~/.config/systemd/user/bledrop.service` (ExecStart = this binary) and enables it for this user only.

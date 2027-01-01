# Privacy policy

This policy covers the Sidepass apps (Android, iPhone and iPad, Mac, Linux, Windows) and
the Omarchy plugin, all built from this repository. Last changed: 2026-12-31.

**Short version:** Sidepass has no servers, no accounts, no ads and no analytics. What you
send goes from your device straight to the device you chose, encrypted, and nowhere else.
We (the maintainers) never receive any of it.

## What you send

Links, text, passwords and files you choose to send go directly to the receiving device,
over Bluetooth or your local network. They are encrypted end to end on the way (the
protocol is described in [`SPEC.md`](SPEC.md)). They are not sent to us or to anyone else.

The receiving device asks its user before it keeps anything. What it keeps (a copied text,
a saved file) stays on that device.

## What stays on your device

- **A device identifier** and, for each **device you paired with**, its name and a shared
  pairing secret, so a paired device can be recognised later. On Android they are kept in
  the app's private storage, which other apps cannot read; on iPhone and iPad, in the
  Keychain; on computers, in your user's configuration folder. Sidepass does not back
  them up to any cloud (Android backup is turned off for the app).
- **The name of the last device you sent to**, so it can be chosen for you next time.
- A short **log** on computers, to help with problems. It does not contain what you sent.

Uninstalling the app removes all of it.

## What nearby devices can see

While your device is set to receive, it tells devices within Bluetooth range that it is
there, with:

- its **display name** (for example, the name of your phone or computer),
- a **device identifier**, the same each time, so devices you paired with can find it,
- if receiving over the local network is on, its **local network addresses and a port**.

Anyone nearby with a Bluetooth scanner can see these. Turn receiving off when you don't
want your device to be found. When your phone only sends, it does not advertise, and its
Bluetooth address changes regularly.

Over your local network, the network's owner can see that two devices talked, when, and
how much, but not what was sent.

## Permissions

| Permission | Why |
|---|---|
| Nearby devices (Bluetooth) | To find computers nearby, to send to them and to receive from them |
| Location (Android 10 and 11 only) | Those Android versions require it for Bluetooth scanning. Sidepass does not read your location |
| Notifications | To show what arrived, pairing codes, and progress |
| Local network, Wi-Fi state | To send files faster over your Wi-Fi |
| Run in the background, start at boot | Only if you turn on **Receive in background**, so computers can reach your phone while the app is closed |

## Children

Sidepass is not directed at children and collects nothing from anyone.

## Changes

Changes to this policy are made in this file. Its history is public in the repository.

## Contact

Questions about privacy: open an issue at
<https://github.com/HKer-IO/bledrop/issues>, or, for something you'd rather not post in
public, report it privately as described in [`SECURITY.md`](SECURITY.md).

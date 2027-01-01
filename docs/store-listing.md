# App Store / Play Store listing (draft)

Consumer-facing copy for later iOS App Store and Android Play publish.
Protocol / repo name remains **bledrop**; store branding below is independent.

Drafted 2026-12-07. Not submitted yet.

## Recommended name

**Sidepass**

Chosen 2026-12-30, replacing "Nearlink", which is also the name of a short-range wireless standard (the SparkLink Alliance's, promoted by Huawei).

Names considered and dropped:

- **Hopdesk**: too close to HopToDesk, an established remote-desktop app with file transfer on the same platforms, and to a new "hopdesk" cross-device project on GitHub. The only HOPDESK US trademark (2011) is abandoned.
- **Deskdrop**: a Google Workspace product (CI&T) uses it.

A web, app store and GitHub search on 2026-12-30 found no app or product called Sidepass. That is not a trademark clearance: search the USPTO and EUIPO registers (software, Nice classes 9 and 42) before submitting to a store.

Do **not** use “AirDrop for …”, “Quick Share …”, or other lookalike competitor branding in the title (review risk).

## Positioning

- Job: phone → nearby computer (links, text, sensitive snippets, files).
- Target: cross-ecosystem users (Android↔Mac, iPhone↔Windows/Linux) who cannot rely on one-vendor AirDrop.
- Lead with **phone → computer** and **nearby**, not cloud sync or clipboard.

## iOS App Store

**Name:** Sidepass

**Subtitle (≤30 characters):** Send phone text to your computer

**Promotional text (optional, ≤170):**  
Send links, text, and files from your phone to a nearby computer — no cables, no pairing dance, no “email it to myself.”

**Description:**

Send from your phone. Catch it on your computer.

Sidepass moves what’s on your phone to the Mac, Windows PC, or Linux box next to you — short links, copied text, passwords you don’t want in chat, and files when you need them.

Built for people who live on two screens
• Android or iPhone → the computer you’re actually using
• No USB cable hunt
• No signing into the same cloud just to move one URL
• No “message myself” workarounds

How it feels
1. Open Share (or paste) on your phone
2. Pick the computer that appears nearby
3. Accept once on the computer — done

What you can send
• Links and snippets — open or paste on the desk
• Sensitive text — copy-only on the computer, not blasted into chat history
• Larger items — handed off over your local Wi‑Fi after you Accept

Why nearby matters
Only computers close enough to see your phone show up. You confirm before anything is kept. No account required for the basic “send this to that desk” loop.

Who it’s for
• Android users with a Mac
• iPhone users with Windows or Linux
• Anyone who shares a desk with a laptop and is tired of the middleman

Install Sidepass on your phone, run the receiver on your computer, and keep the handoff at the desk — where the work is.

**Keyword themes (not final keyword field):** nearby, phone to computer, share link, send to pc, transfer text, desk, cross device, no cable

## Google Play

The listing that goes to Play (title, descriptions, icon, feature graphic, screenshots,
release notes) is in [`native/android/app/src/main/play/`](../native/android/app/src/main/play/),
and the steps and Console answers are in [`play-store.md`](play-store.md). It replaces the
draft that was here: Play's title limit is 30 characters, and the app now pairs with a
6-digit code, takes passwords only to paired devices, and receives from computers too.

## Product notes for publish checklist

- Share sheet / `ACTION_SEND` (and Android `ACTION_PROCESS_TEXT`) → the sender: wired in `native/android/app` (display **Sidepass**) and `native/ios-app` (embedded Share Extension `org.bledrop.nearlink.share` + `bledrop-share://`). See [sdk.md](sdk.md).
- Receiver apps/desktop agents must be installable for Mac / Windows / Linux before store pitch promises “your computer.”
- Icon: Sidepass radar launcher assets checked in — Android `mipmap-*/ic_launcher{,_round}.png` + `AndroidManifest` `android:icon`/`roundIcon`; iOS `Sources/Assets.xcassets/AppIcon.appiconset` (1024 single-size). Source concept remains `native/macos/Resources/`.
- Store name **Sidepass**; iOS bundle `org.bledrop.nearlink` (from the earlier name, kept so installed apps keep their pairs), Android application ID `org.bledrop.app`. Protocol packages remain `org.bledrop.*`.

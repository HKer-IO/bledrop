# Translations

Every string a user reads, on every platform, is written here and nowhere else.
`<lang>.json` holds the text, one flat object per language; `en.json` is the source.
`keys.json` says, for each key, where it shows and how its placeholders print.

After changing anything here, run

    scripts/i18n.py

which writes each platform's own files from it. `scripts/check.sh` runs
`scripts/i18n.py --check` and fails when one of them is out of date. Never edit these by
hand; they say so at the top:

| Platform | Written | From keys whose `on` has |
|---|---|---|
| Linux and Windows (Rust) | nothing: `native/host/src/strings.rs` embeds `<lang>.json` | every key |
| Android | `native/android/app/src/main/res/values*/strings.xml` | `android` |
| iPhone and iPad | `native/ios-app/Shared/Localization/*.lproj/Localizable.strings` and `.stringsdict` | `apple` |
| iPhone and iPad, permission prompts | `native/ios-app/{Sources,ShareExtension}/*.lproj/InfoPlist.strings` | keys named `plist.app.*`, `plist.share.*` |
| Omarchy plugin | `contrib/omarchy-bledrop/i18n/<lang>.json` | keys named `panel.*` |

The English permission prompts stay in each `Info.plist`; the check fails when one differs
from its `plist.*` key here.

## Writing a string

- Placeholders are `{name}` for the Rust code, which fills them by name, and `{1}`, `{2}` for
  Android, Apple and Omarchy, which fill them by position. `keys.json` gives each position
  its type: `"s"` text, `"d"` a number.
- Keep every placeholder of the English string. A test fails otherwise.
- A string that counts something is an object keyed by CLDR plural category. Every language
  needs `other`. On Apple, `count` in `keys.json` names the position of the count.
- A sender's name, a device's name and a key are always placeholders. Sender names arrive
  already in quotation marks.
- Where a phone string names a desktop menu item ("Receive"), each language uses
  the wording of that item's key (`tray.receive`).
- `{sender}` is a quoted name or the `sender.unnamed` phrase, so write `sender.unnamed` in
  the form the titles need.
- `note` in `keys.json` says where a string shows, for translators; Android's English file
  carries it as a comment.
- To add a language, add its file, add it to `LANGS` in `scripts/i18n.py` and to `CATALOGS`
  in `native/host/src/strings.rs`, with a plural rule there if `one` is not "exactly 1".

The translations other than English were written by a machine and have not been read by
a native speaker. The lines about trusting a sender's key deserve that reading most.

Keys still carry the name each platform gave them (`send.to` on Linux, `pair_type_title` on
Android and Apple, `panel.turnOn` in Omarchy). They are being merged into one key per idea
as the wording is made the same everywhere.

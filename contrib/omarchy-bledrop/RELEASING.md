# Sidepass Omarchy plugin: develop and release

Monorepo-only notes. `README.md` is the public page of the plugin repo and is written for users.

## Layout

The public plugin is the generated repository `zerg000000/sidepass-omarchy`, never edited by hand. `release.sh` builds it from this folder and the daemon's source:

| Here | There |
|---|---|
| `manifest.json`, `*.qml`, `Model.js`, `i18n/`, `icon.png`, `preview.png`, `README.md` | the same, at the root |
| `bledropd.sh` | `bin/bledropd` (picks a system or bundled daemon) |
| `sidepass-send.sh` | `bin/sidepass-send` |
| `native/{core,host,linux}`, `vectors/`, `i18n/`, `SPEC.md` | `src/`, minus `desktop-test/` and `packaging/` |
| | `bin/bledropd.<arch>` built from that `src/`, and `bin/SHA256SUMS` |

The ID `io.github.zerg000000.sidepass` is permanent once listed. It must not change again.

## Dev loop (on the Omarchy machine)

```bash
contrib/omarchy-bledrop/package.sh                 # release.sh --dev into native/linux/dist/omarchy-bledrop
omarchy plugin add native/linux/dist/omarchy-bledrop --yes --enable   # first time
omarchy plugin update io.github.zerg000000.sidepass --yes             # after that
omarchy-restart-shell                              # if the service failed to load during the update
```

A dev build carries `.dev`, which makes `bin/bledropd` prefer the bundled daemon over a system one, honour `~/.config/bledrop/air_accept_fp` and `ignore_lock`, and log to `/tmp/bledropd-matrix.log`. A release build does none of that and logs to `~/.local/state/sidepass/bledropd.log`.

`scripts/check.sh` runs the model test, checks the scripts parse, and checks every catalog has every English key. Shell-side errors land in `journalctl --user` (grep `service plugin` or the plugin ID).

## Release

1. Bump `version` in `manifest.json`. Commit everything: `release.sh` refuses a dirty plugin or daemon tree, and README lines marked `TODO(release)`.
2. On an x86_64 Linux machine with the Rust toolchain:
   ```bash
   contrib/omarchy-bledrop/release.sh ~/sidepass-omarchy    # a clone of the public repo, or a new folder
   omarchy plugin validate ~/sidepass-omarchy
   ```
   It commits `Sidepass <version> (bledrop <rev>)` and tags `v<version>`. The first release of each daemon version (`native/linux/Cargo.toml`) is also tagged `bledropd-v<version>`, the AUR package's source. If the daemon source changed since that tag, it stops and asks for a version bump: a pushed tag must keep its tarball, or the AUR checksum breaks. Nothing is pushed.
3. Install it from that folder on a clean account and run through the README: receive a link, text, secret and files; send clipboard and files; `receive toggle`; remove the plugin and see the daemon quit within half a minute.
4. Push: `git -C ~/sidepass-omarchy push origin main --tags`.
5. If a new `bledropd-v<version>` tag went out, update the AUR package (on Arch):
   ```bash
   git clone ssh://aur@aur.archlinux.org/bledropd.git ~/aur-bledropd     # first time
   native/linux/packaging/aur.sh ~/aur-bledropd       # pkgver, sha256sums, .SRCINFO
   cd ~/aur-bledropd && makepkg -f                     # builds and runs the tests
   git add PKGBUILD .SRCINFO .gitignore && git commit -m "bledropd <version>" && git push
   ```
   A packaging-only change on the same daemon version: `aur.sh --pkgrel 2 ~/aur-bledropd`. Before the tag is pushed, try the recipe with `git -C ~/sidepass-omarchy archive --format=tar.gz --prefix=sidepass-omarchy-bledropd-v<version>/ bledropd-v<version> > /tmp/t.tar.gz` and `aur.sh --tarball /tmp/t.tar.gz DIR`.

   The AUR name `bledropd` was free on 2026-12-18. Pushing to a new name creates the package under your AUR account (an SSH key must be set in its profile). The plugin README already points other CPUs at `yay -S bledropd`, so do this before the marketplace submission.

`omarchy plugin update` pulls the repo's HEAD, so a push reaches users at once. The marketplace lists a newer commit only after it is verified there (its "verify plugin" form).

## Marketplace submission

Not before a phone sender is public: the README's `TODO(release)` line names the store listings.

File the issue at `omacom/omarchy-plugin-marketplace` (`issues/new?template=submit-plugin.yml`):

- Repository URL: `https://github.com/zerg000000/sidepass-omarchy`
- Category: `Productivity`
- Tags: `bar`, `quickshell`
- Maintainer notes: the bundled `bin/bledropd.x86_64` is built from `src/` in the same commit (`cd src/native/linux && cargo build --release --locked`), checksum in `bin/SHA256SUMS`; a system `bledropd` on `PATH` is used first. It talks to BlueZ over D-Bus as the user, needs no root, and writes only to `~/.config/bledrop`, `~/.local/state/sidepass` and `~/Downloads`.

Expect the `bundled-executable-binary` review flag; that is a manual review, not a rejection.

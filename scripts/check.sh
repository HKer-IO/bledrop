#!/usr/bin/env bash
# Local / CI verification bar: Rust (core, host, Linux daemon, Windows cross-build),
# the Omarchy plugin's JS, and Swift on Darwin.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# rustup's cargo before any other: a packaged one (Homebrew's) may be too old for the
# dependencies, and the Windows cross-build needs rustup's target.
[[ -d "$HOME/.cargo/bin" ]] && export PATH="$HOME/.cargo/bin:$PATH"

echo "== SPEC cite lint =="
bash "$ROOT/scripts/check_spec_cites.sh"

echo "== i18n: platform string files match i18n/ =="
python3 "$ROOT/scripts/i18n.py" --check

if [[ -f contrib/omarchy-bledrop/model.test.js ]]; then
  echo "== node contrib/omarchy-bledrop/model.test.js =="
  node contrib/omarchy-bledrop/model.test.js
  echo "== omarchy plugin: scripts and JSON =="
  for f in contrib/omarchy-bledrop/*.sh native/linux/packaging/*.sh native/linux/packaging/aur/PKGBUILD; do bash -n "$f"; done
  for f in contrib/omarchy-bledrop/manifest.json contrib/omarchy-bledrop/i18n/*.json; do
    node -e 'JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"))' "$f"
  done
  # Every catalog carries every key the English one does.
  node -e '
    const fs = require("fs"), dir = "contrib/omarchy-bledrop/i18n/"
    const en = Object.keys(JSON.parse(fs.readFileSync(dir + "en.json", "utf8")))
    for (const f of fs.readdirSync(dir)) {
      const keys = JSON.parse(fs.readFileSync(dir + f, "utf8"))
      const gone = en.filter(k => !(k in keys))
      if (gone.length) { console.error(f + " lacks " + gone.join(", ")); process.exit(1) }
    }'
fi

if [[ "$(uname -s)" == "Darwin" ]]; then
  echo "== swift test (native/ios) =="
  (cd native/ios && swift test)
fi

echo "== cargo fmt --check (every crate) =="
for crate in core host linux windows; do
  (cd "native/$crate" && cargo fmt --check) || { echo "native/$crate is not formatted: run cargo fmt there" >&2; exit 1; }
done

echo "== cargo test (core, host) =="
for crate in core host; do
  (cd "native/$crate" && cargo test)
done

if [[ "$(uname -s)" == "Linux" ]]; then
  echo "== cargo test (native/linux) =="
  (cd native/linux && cargo test)
fi
if rustup target list --installed 2>/dev/null | grep -q x86_64-pc-windows-gnu && command -v x86_64-w64-mingw32-gcc >/dev/null; then
  echo "== cargo build (native/windows, cross) =="
  (cd native/windows && cargo build --target x86_64-pc-windows-gnu)
fi
echo "check.sh: ok"

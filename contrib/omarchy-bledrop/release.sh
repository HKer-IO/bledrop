#!/usr/bin/env bash
# Assemble the Sidepass Omarchy plugin as a git repository whose root is the plugin, the
# layout `omarchy plugin add` and the Omarchy plugin marketplace expect:
#
#   manifest.json, *.qml, Model.js, i18n/, icon.png, preview.png, README.md, LICENSE
#   bin/bledropd            wrapper that picks a system or bundled bledropd
#   bin/bledropd.<arch>     bundled daemon, built here from src/ (Linux only)
#   bin/sidepass-send       desk send
#   bin/SHA256SUMS          checksums of the bundled daemons
#   src/                    the daemon's source, so the bundled binary can be rebuilt
#
# release.sh [--dev] [--no-binary] OUT
#   --dev        mark the build as a dev build (.dev): air-test files and the /tmp log
#   --no-binary  ship no bundled daemon; users need a system bledropd
# CARGO_FLAGS adds cargo flags (package.sh passes --offline).
#
# Each run replaces the tree in OUT and commits it, so OUT keeps one commit per release.
# A release build is tagged v<version>, and bledropd-v<daemon version> the first time that
# daemon version ships (the AUR package's source). Nothing is pushed.
set -euo pipefail
PLUGIN="$(cd "$(dirname "$0")" && pwd)"
MONO="$(cd "$PLUGIN/../.." && pwd)"

DEV=0
BINARY=1
OUT=""
for arg in "$@"; do
  case "$arg" in
    --dev) DEV=1 ;;
    --no-binary) BINARY=0 ;;
    -*) echo "release.sh: unknown option $arg" >&2; exit 2 ;;
    *) OUT="$arg" ;;
  esac
done
[[ -n $OUT ]] || { echo "usage: release.sh [--dev] [--no-binary] OUT" >&2; exit 2; }

VERSION="$(jq -r .version "$PLUGIN/manifest.json")"
SOURCE_REV="$(git -C "$MONO" rev-parse --short=12 HEAD)"
if ! git -C "$MONO" diff --quiet HEAD -- native/core native/host native/linux vectors i18n contrib/omarchy-bledrop; then
  ((DEV)) || { echo "release.sh: commit the plugin and daemon sources before a release build" >&2; exit 1; }
  SOURCE_REV="$SOURCE_REV-dirty"
fi
if ((!DEV)) && grep -n "TODO(release)" "$PLUGIN/README.md"; then
  echo "release.sh: README.md still has TODO(release) lines" >&2
  exit 1
fi

# A fresh tree in OUT, keeping only its history.
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
[[ -d $OUT/.git ]] || git -C "$OUT" init -q -b main
find "$OUT" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +

# The plugin.
mkdir -p "$OUT/bin" "$OUT/i18n"
cp "$PLUGIN/manifest.json" "$PLUGIN/BarWidget.qml" "$PLUGIN/Panel.qml" "$PLUGIN/Service.qml" \
  "$PLUGIN/Model.js" "$PLUGIN/README.md" "$PLUGIN/icon.png" "$PLUGIN/preview.png" "$OUT/"
cp "$MONO/LICENSE" "$OUT/LICENSE"
cp "$PLUGIN"/i18n/*.json "$OUT/i18n/"
install -m 755 "$PLUGIN/bledropd.sh" "$OUT/bin/bledropd"
install -m 755 "$PLUGIN/sidepass-send.sh" "$OUT/bin/sidepass-send"
((DEV)) && echo "Dev build: see bin/bledropd." > "$OUT/.dev"

# The daemon's source, laid out as in the monorepo so its relative paths hold.
mkdir -p "$OUT/src"
git -C "$MONO" ls-files -z -- native/core native/host native/linux vectors i18n \
    ':!native/linux/desktop-test' ':!native/linux/packaging' \
  | (cd "$MONO" && xargs -0 tar -cf -) \
  | tar -xf - -C "$OUT/src"
cp "$MONO/SPEC.md" "$OUT/src/SPEC.md"
cat > "$OUT/src/README.md" <<EOF
# bledropd source

The Linux receiver the plugin runs, from bledrop \`$SOURCE_REV\`. Wire protocol: [SPEC.md](SPEC.md).

\`\`\`bash
cd native/linux
cargo build --release --locked      # needs libdbus-1 and pkg-config
\`\`\`

\`../bin/bledropd.<arch>\` is \`native/linux/target/release/bledropd\` from this tree;
\`../bin/SHA256SUMS\` lists its checksum.
EOF

# The bundled daemon, built from the copied source so the two cannot drift.
if ((BINARY)); then
  if [[ $(uname -s) != Linux ]]; then
    echo "release.sh: the bundled bledropd builds on Linux only; use --no-binary here" >&2
    exit 1
  fi
  ARCH="$(uname -m)"
  TARGET="${CARGO_TARGET_DIR:-$MONO/native/linux/target/sidepass-release}"
  # shellcheck disable=SC2086
  (cd "$OUT/src/native/linux" && CARGO_TARGET_DIR="$TARGET" cargo build --release --locked ${CARGO_FLAGS:-})
  install -m 755 "$TARGET/release/bledropd" "$OUT/bin/bledropd.$ARCH"
  (cd "$OUT/bin" && sha256sum bledropd.* > SHA256SUMS)
fi

git -C "$OUT" add -A

# The AUR bledropd package builds from tag bledropd-v<crate version>. A tag, once pushed,
# must keep its tarball: changed daemon source needs a new version in native/linux/Cargo.toml.
DAEMON_VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$MONO/native/linux/Cargo.toml" | head -1)"
DAEMON_TAG="bledropd-v$DAEMON_VERSION"
DAEMON_PATHS=(src/native src/vectors src/i18n src/SPEC.md)
if ((!DEV)) && git -C "$OUT" rev-parse -q --verify "refs/tags/$DAEMON_TAG" >/dev/null \
   && ! git -C "$OUT" diff --cached --quiet "$DAEMON_TAG" -- "${DAEMON_PATHS[@]}"; then
  echo "release.sh: the daemon source changed since $DAEMON_TAG; bump version in native/linux/Cargo.toml" >&2
  exit 1
fi

if ! git -C "$OUT" diff --cached --quiet; then
  git -C "$OUT" -c user.email="${GIT_AUTHOR_EMAIL:-$(git -C "$MONO" config user.email)}" \
    -c user.name="${GIT_AUTHOR_NAME:-$(git -C "$MONO" config user.name)}" \
    commit -q -m "Sidepass $VERSION (bledrop $SOURCE_REV)$( ((DEV)) && echo ', dev build')"
fi
if ((!DEV)); then
  git -C "$OUT" tag -f "v$VERSION" >/dev/null
  git -C "$OUT" rev-parse -q --verify "refs/tags/$DAEMON_TAG" >/dev/null || git -C "$OUT" tag "$DAEMON_TAG"
fi
echo "$OUT"

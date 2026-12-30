#!/usr/bin/env bash
# Build a relocatable user tarball: bledropd + unit template + desktop + install.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
VERSION="${VERSION:-$(sed -n 's/^version = \"\(.*\)\"/\1/p' "$ROOT/Cargo.toml" | head -1)}"
ARCH="$(uname -m)"
NAME="bledropd-${VERSION}-linux-${ARCH}"
OUT_DIR="${1:-$ROOT/dist}"
STAGE="$OUT_DIR/$NAME"

(cd "$ROOT" && cargo build --release)

rm -rf "$STAGE"
mkdir -p "$STAGE/bin" "$STAGE/systemd" "$STAGE/applications"
install -m 755 "$ROOT/target/release/bledropd" "$STAGE/bin/bledropd"
# Distro-style unit points at /usr/bin; user install.sh rewrites via current_exe login path.
cp "$ROOT/bledrop.service" "$STAGE/systemd/bledrop.service"
cp "$ROOT/bledrop.desktop" "$STAGE/applications/bledrop.desktop"
mkdir -p "$STAGE/icons"
cp "$ROOT"/data/bledrop*.svg "$STAGE/icons/"
cp "$ROOT/install.sh" "$STAGE/install.sh"
chmod +x "$STAGE/install.sh"
cat >"$STAGE/README.txt" <<EOF
bledropd ${VERSION} (${ARCH})

User install (no root):
  ./install.sh
  # or: PREFIX=\$HOME/.local ENABLE_LOGIN=1 ./install.sh

Distro packages (.deb, .rpm, Arch) are built by native/linux/packaging/build.sh
in the source tree. They do not enable the unit for every user (SPEC §10).

Keys live in ~/.config/bledrop/.
EOF

mkdir -p "$OUT_DIR"
TAR="$OUT_DIR/${NAME}.tar.gz"
tar -C "$OUT_DIR" -czf "$TAR" "$NAME"
rm -rf "$STAGE"
echo "Tarball: $TAR"

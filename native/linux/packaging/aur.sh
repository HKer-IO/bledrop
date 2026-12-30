#!/usr/bin/env bash
# Write the AUR bledropd package into AURDIR, a clone of ssh://aur@aur.archlinux.org/bledropd.git
# (or any folder, to try it). Run on Arch: .SRCINFO comes from makepkg.
#
#   aur.sh [--tarball FILE] [--pkgrel N] AURDIR
#
# The source is the tag bledropd-v<version> of the public plugin repository, which
# contrib/omarchy-bledrop/release.sh creates and you push. <version> is native/linux/Cargo.toml's.
#   --tarball FILE  use FILE as that tag's GitHub tarball instead of downloading it, and copy it
#                   into AURDIR so makepkg finds it: for building before the tag is pushed
#   --pkgrel N      package release, for a package change on the same daemon version (default 1)
# Nothing is committed or pushed. Then: cd AURDIR && makepkg -sci, and git commit/push there.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

TARBALL=""
PKGREL=1
AURDIR=""
while (($#)); do
  case "$1" in
    --tarball) TARBALL="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"; shift ;;
    --pkgrel) PKGREL="$2"; shift ;;
    -*) echo "aur.sh: unknown option $1" >&2; exit 2 ;;
    *) AURDIR="$1" ;;
  esac
  shift
done
[[ -n $AURDIR ]] || { echo "usage: aur.sh [--tarball FILE] [--pkgrel N] AURDIR" >&2; exit 2; }
command -v makepkg >/dev/null || { echo "aur.sh: needs makepkg (run it on Arch)" >&2; exit 1; }

VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$ROOT/Cargo.toml" | head -1)"
URL="https://github.com/zerg000000/sidepass-omarchy/archive/refs/tags/bledropd-v$VERSION.tar.gz"
mkdir -p "$AURDIR"
AURDIR="$(cd "$AURDIR" && pwd)"
FILE="$AURDIR/bledropd-$VERSION.tar.gz"

if [[ -n $TARBALL ]]; then
  [[ $TARBALL -ef $FILE ]] || cp "$TARBALL" "$FILE"
else
  curl -fsSL -o "$FILE.part" "$URL" || { echo "aur.sh: cannot fetch $URL; is the tag pushed?" >&2; exit 1; }
  mv "$FILE.part" "$FILE"
fi
SUM="$(sha256sum "$FILE" | cut -d' ' -f1)"

sed -e "s/^pkgver=.*/pkgver=$VERSION/" -e "s/^pkgrel=.*/pkgrel=$PKGREL/" \
    -e "s/^sha256sums=.*/sha256sums=('$SUM')/" "$ROOT/packaging/aur/PKGBUILD" > "$AURDIR/PKGBUILD"
(cd "$AURDIR" && makepkg --printsrcinfo > .SRCINFO)
# An AUR repository holds only the recipe.
[[ -f $AURDIR/.gitignore ]] || printf '*\n!PKGBUILD\n!.SRCINFO\n!.gitignore\n' > "$AURDIR/.gitignore"
echo "$AURDIR: bledropd $VERSION-$PKGREL, sha256 $SUM"

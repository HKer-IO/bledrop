#!/usr/bin/env bash
# Build the Linux packages into native/linux/dist: a .deb, an .rpm and an Arch package.
# Each is made by its distro's own tool, in a rootless podman container of that distro.
#   build.sh [deb] [rpm] [arch]           default: all three
#
# One binary serves the .deb and the .rpm. It is built on Debian 12, the oldest C library
# of the distros these packages target. The Arch package builds from source, as Arch does.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$ROOT/../.." && pwd)"
CACHE="${BLEDROP_BUILD_CACHE:-$HOME/.cache/bledrop-desktop-test}"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$ROOT/Cargo.toml" | head -1)"
OUT="$ROOT/dist"
mkdir -p "$OUT" "$CACHE/cargo-home" "$CACHE/target-deb12"
[[ $# -gt 0 ]] || set -- deb rpm arch

run() {
  local image="$1"; shift
  podman run --rm -v "$REPO":/src:ro -v "$OUT":/out -v "$CACHE/cargo-home":/cargo \
    -e CARGO_HOME=/cargo -e RUSTUP_HOME=/cargo/rustup -e VERSION="$VERSION" "$@" "$image" bash -ec "$SCRIPT"
}

binary() {
  [[ -n "${BINARY_DONE:-}" ]] && return 0
  SCRIPT='
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null
    apt-get install -y -qq curl ca-certificates build-essential pkg-config libdbus-1-dev >/dev/null 2>&1
    [ -x /cargo/bin/cargo ] || curl -sSf https://sh.rustup.rs | sh -s -- -y -q --profile minimal >/dev/null 2>&1
    . /cargo/env
    cd /src/native/linux && cargo build --release --locked 2>/tmp/build.log || { grep -E "^error" -A12 /tmp/build.log; exit 1; }
  ' run docker.io/library/debian:12 -v "$CACHE/target-deb12":/target -e CARGO_TARGET_DIR=/target
  BINARY_DONE=1
}

for kind in "$@"; do
  case "$kind" in
    deb)
      binary
      SCRIPT='
        stage=$(mktemp -d)
        chmod 755 "$stage"
        /src/native/linux/packaging/stage.sh /target/release/bledropd "$stage"
        mkdir "$stage/DEBIAN"
        sed "s/@VERSION@/$VERSION/; s/@ARCH@/$(dpkg --print-architecture)/" /src/native/linux/packaging/control >"$stage/DEBIAN/control"
        dpkg-deb --root-owner-group --build "$stage" "/out/bledropd_${VERSION}_$(dpkg --print-architecture).deb" >/dev/null
      ' run docker.io/library/debian:12 -v "$CACHE/target-deb12":/target
      ;;
    rpm)
      binary
      SCRIPT='
        dnf install -y -q rpm-build >/dev/null 2>&1
        rpmbuild -bb --quiet --define "_topdir /tmp/rpm" --define "version $VERSION" \
          --define "_binary /target/release/bledropd" --define "_rpmdir /out" /src/native/linux/packaging/bledropd.spec
        mv /out/*/bledropd-*.rpm /out/ && rmdir /out/x86_64 /out/aarch64 2>/dev/null || true
      ' run registry.fedoraproject.org/fedora:latest -v "$CACHE/target-deb12":/target
      ;;
    arch)
      SCRIPT='
        pacman -Sy --noconfirm --needed base-devel rust dbus >/dev/null 2>&1
        useradd -m build && install -d -o build /build
        cp /src/native/linux/packaging/PKGBUILD /build/
        cd /build && runuser -u build -- env CARGO_HOME=/build/cargo CARGO_TARGET_DIR=/build/target BLEDROP_SRC=/src \
          PKGDEST=/build makepkg --nodeps --noconfirm 2>&1 | grep -E "ERROR|Finished making|error" || true
        cp /build/*.pkg.tar.* /out/
      ' run docker.io/library/archlinux:latest
      ;;
    *) echo "unknown package kind: $kind" >&2; exit 2 ;;
  esac
done
ls -1 "$OUT"

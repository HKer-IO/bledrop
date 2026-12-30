#!/usr/bin/env bash
# Build bledropd in a Debian 12 container, so the binary runs on its C library and on
# every newer one. The result is $BLEDROP_VM_DIR/target-deb12/release/bledropd.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
DIR="${BLEDROP_VM_DIR:-$HOME/.cache/bledrop-desktop-test}"
mkdir -p "$DIR/cargo-home" "$DIR/target-deb12"
podman run --rm -v "$REPO":/src:ro -v "$DIR/cargo-home":/cargo -v "$DIR/target-deb12":/target \
  -e CARGO_HOME=/cargo -e RUSTUP_HOME=/cargo/rustup -e CARGO_TARGET_DIR=/target \
  docker.io/library/debian:12 bash -ec '
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null
    apt-get install -y -qq curl ca-certificates build-essential pkg-config libdbus-1-dev >/dev/null 2>&1
    [ -x /cargo/bin/cargo ] || curl -sSf https://sh.rustup.rs | sh -s -- -y -q --profile minimal >/dev/null 2>&1
    . /cargo/env
    cd /src/native/linux
    cargo build --release --locked 2>&1 | grep -E "^error|Finished" -A8
  '
echo "$DIR/target-deb12/release/bledropd"

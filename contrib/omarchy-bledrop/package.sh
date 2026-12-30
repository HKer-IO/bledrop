#!/usr/bin/env bash
# Dev build of the plugin for this machine: release.sh --dev, offline, into native/linux/dist.
# Install with: omarchy plugin add <that-repo> --yes
set -euo pipefail
PLUGIN="$(cd "$(dirname "$0")" && pwd)"
STAGE="${1:-$PLUGIN/../../native/linux/dist/omarchy-bledrop}"
CARGO_FLAGS="${CARGO_FLAGS:---offline}" exec "$PLUGIN/release.sh" --dev "$STAGE"

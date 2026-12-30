#!/usr/bin/env bash
# Runs the iPhone app's unit tests (SidepassTests) in an iOS simulator. Needs Xcode,
# XcodeGen and rustup; no Apple account or signing team.
#
#   scripts/ios-test.sh                  the first available iPhone simulator
#   SIMULATOR="iPhone 17 Pro" scripts/ios-test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT/native/ios-app"

command -v xcodegen >/dev/null || { echo "ios-test: xcodegen not found: brew install xcodegen" >&2; exit 1; }
xcodegen generate --quiet

# A simulator by name, or the first available iPhone on the newest runtime.
ID="$(xcrun simctl list devices available --json | SIMULATOR="${SIMULATOR:-}" python3 -c '
import json, os, sys
want = os.environ["SIMULATOR"]
runtimes = json.load(sys.stdin)["devices"]
for runtime in sorted((r for r in runtimes if ".iOS-" in r), reverse=True,
                      key=lambda r: [int(x) for x in r.rsplit(".iOS-", 1)[1].split("-")]):
    for d in runtimes[runtime]:
        if (d["name"] == want) if want else d["name"].startswith("iPhone"):
            print(d["udid"]); sys.exit()
')"
[ -n "$ID" ] || { echo "ios-test: no iPhone simulator found; add one in Xcode > Settings > Components" >&2; exit 1; }

xcodebuild test -scheme Sidepass -destination "id=$ID" -only-testing:SidepassTests \
  -derivedDataPath .derivedData-sim -quiet

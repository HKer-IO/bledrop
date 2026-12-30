#!/usr/bin/env bash
# Send from the guest's second virtual controller, as another user on a bus of its own:
# a real sender that shares nothing with the desktop under test.
#   send.sh link|text TEXT      send.sh secret TEXT      send.sh files PATH...
set -euo pipefail
VM="$(dirname "$0")/vm.sh"
kind="$1"; shift
case "$kind" in
  link|text) args=(send "$1") ;;
  secret) args=(send --secret "$1") ;;
  files) args=(send --files "$@") ;;
  *) echo "usage: send.sh link|text|secret|files ..." >&2; exit 2 ;;
esac
quoted="$(printf '%q ' "${args[@]}")"
# A sender that remembers another receiver stops to ask which one. This one starts fresh.
"$VM" ssh "sudo -u sender rm -f /home/sender/.config/bledrop/send_target; sudo -u sender env -i HOME=/home/sender XDG_CONFIG_HOME=/home/sender/.config \
  BLEDROP_ADAPTER=\${BLEDROP_SENDER_ADAPTER:-hci1} LANG=C.UTF-8 PATH=/usr/bin:/bin \
  timeout 90 dbus-run-session -- /usr/local/bin/bledropd-sender $quoted 2>&1 | grep '^bledropd' | tail -4"

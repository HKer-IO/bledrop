#!/usr/bin/env bash
# Sidepass's bledropd: picks the binary, prepares the session environment, and logs the
# long-running daemon. Client commands (status/receive/send/…) keep stdout for the service.
#
# Which bledropd runs, first found:
#   $SIDEPASS_BLEDROPD
#   release: a system bledropd (the AUR package), then the one bundled for this CPU
#   dev:     the bundled one, then a system bledropd
# None found: exit 127, which the plugin shows as "bledropd isn't installed".
#
# A dev build (package.sh, marked by .dev in the plugin root) also honours the air-test
# files in ~/.config/bledrop and logs to /tmp/bledropd-matrix.log, as native/bench expects.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PLUGIN="$(cd "$HERE/.." && pwd)"
DEV=0
[[ -f "$PLUGIN/.dev" ]] && DEV=1

bundled() {
  local bin="$HERE/bledropd.$(uname -m)"
  [[ -x $bin ]] && echo "$bin"
}

system() {
  local bin
  bin="$(command -v bledropd 2>/dev/null)" || return 1
  # This wrapper is called bledropd too; never pick it.
  [[ "$(readlink -f "$bin")" != "$(readlink -f "$0")" ]] && echo "$bin"
}

REAL="${SIDEPASS_BLEDROPD:-}"
if [[ -z $REAL ]]; then
  if ((DEV)); then
    REAL="$(bundled || system || true)"
  else
    REAL="$(system || bundled || true)"
  fi
fi
if [[ -z $REAL ]]; then
  echo "sidepass: no bledropd for $(uname -m); install the bledropd package" >&2
  exit 127
fi

if ((DEV)); then
  # Air harness: auto-Accept one sender key, and receive through a stuck Hyprland lock.
  FP_FILE="${BLEDROP_AIR_ACCEPT_FILE:-$HOME/.config/bledrop/air_accept_fp}"
  if [[ -z "${BLEDROP_AIR_ACCEPT:-}" && -f "$FP_FILE" ]]; then
    export BLEDROP_AIR_ACCEPT="$(tr -d ' \n\r\t' < "$FP_FILE")"
  fi
  if [[ -z "${BLEDROP_IGNORE_LOCK:-}" && -f "${HOME}/.config/bledrop/ignore_lock" ]]; then
    export BLEDROP_IGNORE_LOCK=1
  fi
fi

# The daemon quits once this folder is gone, so removing the plugin stops the receiver.
export BLEDROP_PLUGIN_DIR="$PLUGIN"

# Notifications wear the mark the phone and Mac apps do.
if [[ -z "${BLEDROP_ICON:-}" && -f "$PLUGIN/icon.png" ]]; then
  export BLEDROP_ICON="$PLUGIN/icon.png"
fi

# Open/Copy need the graphical session. A daemon started over ssh often has none.
RUNTIME="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [[ -z "${WAYLAND_DISPLAY:-}" ]]; then
  for sock in wayland-1 wayland-0; do
    if [[ -S "${RUNTIME}/${sock}" ]]; then
      export WAYLAND_DISPLAY="$sock"
      break
    fi
  done
fi
if [[ -z "${DISPLAY:-}" && -S /tmp/.X11-unix/X0 ]]; then
  export DISPLAY=:0
fi
# Screen-lock events (lock>> / unlock>>) when logind LockedHint stays false (Omarchy).
if [[ -z "${HYPRLAND_INSTANCE_SIGNATURE:-}" && -d "${RUNTIME}/hypr" ]]; then
  newest=""
  for d in "${RUNTIME}/hypr"/*; do
    [[ -S "${d}/.socket2.sock" ]] || continue
    if [[ -z "$newest" || "$d" -nt "$newest" ]]; then
      newest=$d
    fi
  done
  if [[ -n "$newest" ]]; then
    export HYPRLAND_INSTANCE_SIGNATURE="$(basename "$newest")"
  fi
fi

for arg in "$@"; do
  case "$arg" in
    status|receive|pause|resume|login|send|--help|-h) exec "$REAL" "$@" ;;
  esac
done

if ((DEV)); then
  LOG=/tmp/bledropd-matrix.log
else
  # Private to the user, and kept to one old copy.
  STATE="${XDG_STATE_HOME:-$HOME/.local/state}/sidepass"
  mkdir -p "$STATE"
  chmod 700 "$STATE"
  LOG="$STATE/bledropd.log"
  if [[ -f $LOG ]] && (($(stat -c %s "$LOG") > 1048576)); then
    mv -f "$LOG" "$LOG.1"
  fi
fi
exec >>"$LOG" 2>&1
exec "$REAL" "$@"

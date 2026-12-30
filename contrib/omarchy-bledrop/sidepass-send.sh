#!/usr/bin/env bash
# Desk send for Omarchy, through the plugin's own bledropd:
#   sidepass-send clipboard        the clipboard: a secret when a password manager marked it, else text
#   sidepass-send secret           the clipboard as a secret, whatever the mark
#   sidepass-send files [PATH...]  files; with no path, the Omarchy file chooser asks
# bledropd picks the receiver in a notification and reports the outcome there.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
BLEDROPD="${SIDEPASS_BLEDROPD:-$HERE/bledropd}"

# The chooser's title, in the Omarchy language when the plugin has it.
title() {
  local lang file
  lang="$(cat "${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/language" 2>/dev/null || true)"
  for file in "$HERE/../i18n/${lang:-en}.json" "$HERE/../i18n/en.json"; do
    if [[ -f $file ]] && command -v jq >/dev/null; then
      jq -er '."send.filesTitle"' "$file" 2>/dev/null && return
    fi
  done
  echo "Send with Sidepass"
}

case "${1:-}" in
  clipboard)
    exec "$BLEDROPD" send --clipboard
    ;;
  secret)
    exec "$BLEDROPD" send --secret
    ;;
  files)
    shift
    if (($# > 0)); then
      exec "$BLEDROPD" send --files "$@"
    fi
    # 1 is "nothing picked", a decision; anything higher is a chooser that failed.
    status=0
    picked="$(omarchy-file-select --title "$(title)" --multiple)" || status=$?
    if ((status > 1)); then
      echo "sidepass-send: the file chooser did not open" >&2
      exit "$status"
    fi
    [[ -n $picked ]] || exit 0
    readarray -t files <<<"$picked"
    exec "$BLEDROPD" send --files "${files[@]}"
    ;;
  *)
    echo "usage: sidepass-send clipboard | secret | files [PATH...]" >&2
    exit 2
    ;;
esac

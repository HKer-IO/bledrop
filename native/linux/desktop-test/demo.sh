#!/usr/bin/env bash
# A short video of bledrop on one desktop: turn it on, see where it lives, then a link,
# a secret and two files arriving from the test sender. The proof is scenario.sh; this
# only shows it.
#   demo.sh gnome|plasma|xfce OUT.mp4
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
VM="$HERE/vm.sh"
DESKTOP="$1"
VIDEO="$(realpath -m "$2")"
OUT="$(mktemp -d)"
UNIT=bledropd-demo
source "$HERE/lib.sh"
READ=2.5 # seconds a card stays up before it is answered, to be read

# A card from the sender: wait for it, leave it up to be read, answer it.
arrives() {
  local button="$1"; shift
  before
  "$HERE/send.sh" "$@" >/dev/null 2>&1 &
  local box; box="$(card card)"
  sleep "$READ"
  click_card "$box" "$button"
  wait $!
  sleep 2
}

"$HERE/desktop.sh" "$DESKTOP" >/dev/null || exit 1
sleep 6
"$VM" key esc
guest 'rm -rf ~/.config/bledrop ~/Downloads/demo-*; echo "meeting notes" >/tmp/demo-notes.txt
  head -c 200000 /dev/urandom >/tmp/demo-photo.jpg; chmod 644 /tmp/demo-*'
before
"$VM" record "$VIDEO" &
RECORDER=$!
sleep 1

start
box="$(card card)"; sleep "$READ"; click_card "$box"; sleep 2

# Where bledrop lives: the tray menu, or on GNOME the card a second launch shows.
case "$DESKTOP" in
  plasma) "$VM" click 951 771 right; sleep 3; "$VM" key esc; "$VM" click 420 330 ;;
  xfce) "$VM" click 1152 13 right; sleep 3; "$VM" key esc; "$VM" click 420 330 ;;
  gnome) before; guest 'INVOCATION_ID=inherited setsid -f gtk-launch bledrop >/dev/null 2>&1'
    box="$(card card)"; sleep "$READ"; close_card "$box" ;;
esac
sleep 1

arrives 150 link "https://example.com/tickets"
arrives 57 secret "demo-secret-value"
arrives 57 files /tmp/demo-notes.txt /tmp/demo-photo.jpg
sleep 3

touch "$VIDEO.stop"; wait "$RECORDER"
guest "systemctl --user stop $UNIT"
rm -rf "$OUT"
echo "$VIDEO"

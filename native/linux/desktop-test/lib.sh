# Shared by scenario.sh and demo.sh, which set VM, DESKTOP, OUT and UNIT first.
# The strip a panel's clock redraws in, kept out of the search for a new card.
case "$DESKTOP" in
  gnome) PANEL="0,0 1280,30" ;;
  plasma) PANEL="0,744 1280,800" ;;
  xfce) PANEL="0,0 1280,32" ;;
  *) echo "desktop must be gnome, plasma or xfce" >&2; exit 2 ;;
esac

guest() { "$VM" ssh "$@"; }
status() { guest "bledropd status" | tr '\n' ' '; }
# This run's log only, read whole so that a search which stops early cannot fail the pipe.
journal() { guest "journalctl --user -u $UNIT --no-pager -o cat --since '$SINCE'"; }
logged() { local log; log="$(journal)"; grep -q "$1" <<<"$log"; }
chose() { journal | grep 'user chose' | tail -1; }
note() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" | tee -a "$RESULTS"; }
check() { if eval "$3"; then note "$1" "$2" VERIFIED "$4"; else note "$1" "$2" "NOT VERIFIED" "$4"; fi; }

start() {
  guest "systemctl --user stop $UNIT 2>/dev/null; systemctl --user reset-failed $UNIT 2>/dev/null; \
    systemd-run --user -q --unit=$UNIT ${1:-} /usr/bin/bledropd"
}

# Where the screen changed between two captures: X Y W H. The panel's clock and the
# parked pointer, which a desktop may turn into a spinner, are left out.
changed() {
  magick "$1" "$2" -compose difference -composite -fill black -draw "rectangle $PANEL" -draw "rectangle 0,390 70,460" \
    -threshold 6% -format '%@' info: | sed -E 's/([0-9]+)x([0-9]+)\+([0-9]+)\+([0-9]+)/\3 \4 \1 \2/'
}

# Captures the screen once a card has come up since BEFORE, and prints the card's box.
# The sender is still running then: it may stay connected until the card is answered.
card() {
  local name="$1" box=""
  for _ in $(seq 1 30); do
    sleep 1
    "$VM" shot "$OUT/$name.png"
    box="$(changed "$OUT/.before.png" "$OUT/$name.png")"
    read -r _ _ w h <<<"$box"
    [[ "${w:-0}" -gt 150 && "${h:-0}" -gt 40 ]] && { echo "$box"; return 0; }
  done
  echo "0 0 0 0"
  return 1
}

before() { "$VM" move 30 420; sleep 0.6; "$VM" shot "$OUT/.before.png"; }
# Answers a card the way this desktop answers its default: a click on the card, or on
# the first button where the server draws the default as one and a card click dismisses.
# That button is 150 pixels from the card's right edge beside a second one, 57 alone.
click_card() {
  read -r x y w h <<<"$1"
  sleep 1
  if [[ "$DESKTOP" == xfce ]]; then "$VM" click $(( x + w - ${2:-150} )) $(( y + h - 31 )); else "$VM" click $(( x + w * 35 / 100 )) $(( y + 46 )); fi
}
close_card() { read -r x y w h <<<"$1"; "$VM" move $(( x + w / 2 )) $(( y + h / 2 )); sleep 0.5; "$VM" click $(( x + w - 18 )) $(( y + 17 )); }

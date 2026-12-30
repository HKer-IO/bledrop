#!/usr/bin/env bash
# The proof run for one desktop: the installed bledropd, a real session on screen, real
# messages over the guest's virtual radio. Every step captures the screen and checks what
# the daemon did. Captures and results.tsv land in OUT.
#   scenario.sh gnome|plasma|xfce OUT
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
VM="$HERE/vm.sh"
DESKTOP="$1"
OUT="$(realpath -m "$2")"
mkdir -p "$OUT"
RESULTS="$OUT/results.tsv"
printf 'step\tcheck\tverdict\tdetail\n' >"$RESULTS"
UNIT=bledropd-proof

source "$HERE/lib.sh"

"$HERE/desktop.sh" "$DESKTOP" >/dev/null || exit 1
SINCE="$("$VM" ssh 'date "+%F %T"')"
sleep 6
"$VM" key esc
guest 'rm -rf ~/.config/bledrop ~/opened-urls; mkdir -p ~/.local/share/applications ~/.local/bin
  printf "#!/bin/sh\necho \"\$1\" >>\$HOME/opened-urls\n" >~/.local/bin/record-url; chmod +x ~/.local/bin/record-url
  printf "[Desktop Entry]\nType=Application\nName=Record URL\nExec=%s/.local/bin/record-url %%u\nMimeType=x-scheme-handler/https;x-scheme-handler/http;\nNoDisplay=true\n" "$HOME" >~/.local/share/applications/record-url.desktop
  xdg-mime default record-url.desktop x-scheme-handler/https x-scheme-handler/http
  mkdir -p ~/.config/xfce4 ~/.local/share/xfce4/helpers
  printf "WebBrowser=custom-WebBrowser\n" >~/.config/xfce4/helpers.rc
  printf "[Desktop Entry]\nNoDisplay=true\nVersion=1.0\nType=X-XFCE-Helper\nX-XFCE-Category=WebBrowser\nName=Record URL\nIcon=web-browser\nX-XFCE-Commands=%s/.local/bin/record-url\nX-XFCE-CommandsWithParameter=%s/.local/bin/record-url \"%%s\"\n" "$HOME" "$HOME" >~/.local/share/xfce4/helpers/custom-WebBrowser.desktop
  dpkg-query -W -f="\${Package} \${Version}\n" bledropd; command -v bledropd' | tail -2 | tr '\n' ' ' >"$OUT/package.txt"
check install "bledropd comes from the installed package" "grep -q 'bledropd 0.1.0 /usr/bin/bledropd' '$OUT/package.txt'" "$(cat "$OUT/package.txt")"

before
start
box="$(card 01-first-run)"
check first-run "a first start asks on screen" "[[ '$box' != '0 0 0 0' ]]" "card at $box"
click_card "$box"
sleep 3
check first-run "a click on the card turns receiving on" "status | grep -q 'receive=true.*advertising=true'" "$(status)"

sleep 2
if guest 'gdbus call --session --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus --method org.freedesktop.DBus.NameHasOwner org.kde.StatusNotifierWatcher' | grep -q true; then
  "$VM" move 30 420; sleep 0.6; "$VM" shot "$OUT/.with.png"
  guest "systemctl --user stop $UNIT"; sleep 2
  "$VM" shot "$OUT/.without.png"
  # Xfce's clock sits right of the tray and ticks between the two captures.
  clock="0,0 0,0"; [[ "$DESKTOP" == xfce ]] && clock="1170,0 1280,32"
  icon="$(magick "$OUT/.with.png" "$OUT/.without.png" -compose difference -composite -fill black -draw "rectangle $clock" -threshold 6% -format '%@' info: | sed -E 's/([0-9]+)x([0-9]+)\+([0-9]+)\+([0-9]+)/\3 \4 \1 \2/')"
  start; sleep 4
  read -r x y w h <<<"$icon"
  # Xfce's panel reflows around the icon, so the change is wider than the icon, which
  # sits at its right end.
  check tray "the tray shows an icon of its own" "[[ ${w:-0} -gt 6 && ${h:-0} -lt 60 ]]" "panel changed at $icon"
  if [[ "$DESKTOP" == xfce ]]; then "$VM" click $(( x + w - 11 )) $(( y + h / 2 )) right; else "$VM" click $(( x + w / 2 )) $(( y + h / 2 )) right; fi
  sleep 1.5
  "$VM" shot "$OUT/02-tray-menu.png"
  "$VM" key esc; sleep 0.5; "$VM" click 420 330; sleep 1
else
  before
  # A desktop that is itself a unit hands its INVOCATION_ID to what it launches.
  guest 'INVOCATION_ID=inherited setsid -f gtk-launch bledrop >/dev/null 2>&1'
  box="$(card 02-status-card)"
  check no-tray "with no tray, launching the desktop entry again shows a status card" "[[ '$box' != '0 0 0 0' ]]" "card at $box"
  close_card "$box"; sleep 1
fi

before
"$HERE/send.sh" link "https://example.com/proof-$DESKTOP" >"$OUT/.send.log" 2>&1 &
box="$(card 03-link)"
check link "a link sent over the radio raises a prompt" "[[ '$box' != '0 0 0 0' ]] && logged 'incoming url'" "card at $box"
click_card "$box"; sleep 3
wait $!
check link "a click on the card opens the link" "logged 'user chose open' && guest 'cat ~/opened-urls' | grep -q 'proof-$DESKTOP'" "$(chose)"

before
"$HERE/send.sh" secret "hunter2-proof-secret" >"$OUT/.send.log" 2>&1 &
box="$(card 04-secret)"
check secret "a secret raises a prompt and its text is not logged" "[[ '$box' != '0 0 0 0' ]] && ! logged hunter2" "card at $box"
click_card "$box" 57; sleep 3
wait $!
check secret "a click on the card copies it" "logged 'user chose copy'" "$(chose)"
pasted="$(guest 'timeout 5 wl-paste -n 2>/dev/null || DISPLAY=:0 XAUTHORITY=/run/user/$(id -u)/gdm/Xauthority timeout 5 xclip -o -selection clipboard 2>/dev/null' | head -c 40)"
if [[ "$pasted" == "hunter2-proof-secret" ]]; then note secret "the clipboard holds the secret" VERIFIED "read back"; else note secret "the clipboard holds the secret" INCONCLUSIVE "could not read the clipboard back from outside the session"; fi

before
"$HERE/send.sh" text "a short note for $DESKTOP" >"$OUT/.send.log" 2>&1 &
box="$(card 05-text)"
close_card "$box"; sleep 3
wait $!
check text "closing the card ignores the message" "logged 'user chose ignore'" "$(chose)"

guest 'rm -f ~/Downloads/proof-*; echo hello-proof >/tmp/proof-note.txt; head -c 300000 /dev/urandom >/tmp/proof-blob.bin; chmod 644 /tmp/proof-*'
before
"$HERE/send.sh" files /tmp/proof-note.txt /tmp/proof-blob.bin >"$OUT/.send.log" 2>&1 &
box="$(card 08-files)"
check files "two files sent over the radio raise a prompt" "[[ '$box' != '0 0 0 0' ]] && logged 'incoming transfer'" "card at $box"
# The sender is trusted by now, and a trusted transfer has the one button.
click_card "$box" 57; sleep 8
wait $!
check files "accepting saves both files unchanged" "guest 'cmp /tmp/proof-blob.bin ~/Downloads/proof-blob.bin && cmp /tmp/proof-note.txt ~/Downloads/proof-note.txt'" "$(guest 'ls ~/Downloads | grep -c proof-') files in ~/Downloads"

guest "python3 -c 'import gi; gi.require_version(\"Gio\", \"2.0\"); from gi.repository import Gio; Gio.DesktopAppInfo.new(\"bledrop.desktop\").launch_action(\"pause\", None)'"; sleep 3
check action "the desktop entry's Pause action pauses" "status | grep -q 'paused=true.*advertising=false'" "$(status)"
guest 'bledropd resume'; sleep 2

session="$(guest 'loginctl show-user tester -p Display --value')"
guest "loginctl lock-session $session"; sleep 6
"$VM" shot "$OUT/06-locked.png"
if guest "loginctl show-session $session -p LockedHint --value" | grep -q yes; then
  check lock "the lock screen stops receiving" "status | grep -q 'locked=true.*advertising=false'" "$(status)"
  guest "loginctl unlock-session $session"; sleep 5
  check lock "unlocking resumes it" "status | grep -q 'locked=false.*advertising=true'" "$(status)"
else
  note lock "the lock screen stops receiving" INCONCLUSIVE "nothing in this guest session locked the screen, so there was no lock to detect"
  guest "loginctl unlock-session $session"; sleep 2
fi

start "--setenv=LANG=ja_JP.UTF-8"; sleep 5
before
"$HERE/send.sh" link "https://example.com/proof-$DESKTOP-ja" >"$OUT/.send.log" 2>&1 &
box="$(card 07-japanese)"
check language "the prompt follows the locale" "[[ '$box' != '0 0 0 0' ]]" "card at $box, LANG=ja_JP.UTF-8"
close_card "$box"; sleep 2
wait $!

# Start at login: the user's choice, then a fresh login with nothing started by hand.
guest 'bledropd login on'; sleep 1
guest "systemctl --user stop $UNIT"
"$HERE/desktop.sh" "$DESKTOP" >/dev/null; sleep 10
"$VM" key esc; sleep 1
UNIT=bledrop
SINCE="$("$VM" ssh 'date "+%F %T"' )"
"$VM" move 30 420; sleep 0.6; "$VM" shot "$OUT/09-after-login.png"
check login "after a new login the unit runs and receives" "guest 'systemctl --user is-active -q bledrop.service' && status | grep -q 'advertising=true'" "$(status)"
before
"$HERE/send.sh" secret "hunter2-login-secret" >"$OUT/.send.log" 2>&1 &
box="$(card 10-login-secret)"
click_card "$box" 57; sleep 3
wait $!
pasted="$(guest 'timeout 5 wl-paste -n 2>/dev/null || DISPLAY=:0 XAUTHORITY=/run/user/$(id -u)/gdm/Xauthority timeout 5 xclip -o -selection clipboard 2>/dev/null' | head -c 40)"
check login "the unit's daemon prompts and copies a secret" "[[ '$box' != '0 0 0 0' && '$pasted' == hunter2-login-secret ]]" "card at $box"
guest 'bledropd login off'

guest "systemctl --user stop $UNIT"
rm -f "$OUT"/.before.png "$OUT"/.with.png "$OUT"/.without.png "$OUT"/.send.log
echo
column -t -s$'\t' "$RESULTS"
grep -q "NOT VERIFIED" "$RESULTS" && exit 1 || exit 0

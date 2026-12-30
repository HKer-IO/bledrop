#!/usr/bin/env bash
# Log the guest's test user into one desktop: gnome, plasma or xfce.
set -euo pipefail
VM="$(dirname "$0")/vm.sh"
case "${1:-}" in
  gnome) session=gnome ;;
  plasma) session=plasma ;;
  xfce) session=xfce ;;
  *) echo "usage: desktop.sh gnome|plasma|xfce" >&2; exit 2 ;;
esac
"$VM" ssh "sudo sh -s" <<EOF
set -e
mkdir -p /var/lib/AccountsService/users
printf '[User]\nSession=$session\nXSession=$session\nSystemAccount=false\n' >/var/lib/AccountsService/users/tester
printf '[daemon]\nAutomaticLoginEnable=true\nAutomaticLogin=tester\n' >/etc/gdm3/daemon.conf
# Two virtual Bluetooth controllers that hear each other: hci0 receives, hci1 sends.
if ! systemctl is-active -q btvirt; then
  systemctl reset-failed btvirt 2>/dev/null || true
  systemd-run -q --unit=btvirt btvirt -l2
  sleep 2
  systemctl restart bluetooth
fi
systemctl stop gdm3
# The user's service manager outlives the session and keeps the last desktop's
# environment. Xfce refuses to start under another desktop's SESSION_MANAGER.
systemctl restart "user@\$(id -u tester).service"
# The software centre's "updates" banner would cover the first card of a fresh login.
for f in /etc/xdg/autostart/org.gnome.Software.desktop /etc/xdg/autostart/org.kde.discover.notifier.desktop; do
  [ -f "\$f" ] && mv "\$f" "\$f.off"
done
# With several desktops installed, D-Bus would start Xfce's notification daemon in any of
# them. A machine with one desktop has only its own.
xfce=/usr/share/dbus-1/services/org.xfce.xfce4-notifyd.Notifications.service
if [ "$session" = xfce ]; then [ -f "\$xfce.off" ] && mv "\$xfce.off" "\$xfce"; else [ -f "\$xfce" ] && mv "\$xfce" "\$xfce.off"; fi
systemctl restart accounts-daemon
systemctl start gdm3
EOF
for _ in $(seq 1 40); do
  if "$VM" ssh 'test -S "/run/user/$(id -u)/bus" && loginctl show-user tester -p Display --value | grep -q .' 2>/dev/null; then
    sleep 8
    "$VM" ssh 'systemctl --user show-environment | grep -E "^XDG_(CURRENT_DESKTOP|SESSION_TYPE)="'
    exit 0
  fi
  sleep 2
done
echo "no graphical session came up" >&2
exit 1

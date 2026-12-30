#!/usr/bin/env bash
# Install a built .deb in the guest, as a user would, and give the test sender the same build.
#   install.sh PATH.deb
set -euo pipefail
VM="$(dirname "$0")/vm.sh"
"$VM" push "$1" /tmp/bledropd.deb
"$VM" ssh 'killall -q bledropd; sudo apt-get install -y -q --reinstall /tmp/bledropd.deb 2>&1 | grep "Setting up"
  sudo install -m755 /usr/bin/bledropd /usr/local/bin/bledropd-sender
  sudo gtk-update-icon-cache -q -f /usr/share/icons/hicolor; sha256sum /usr/bin/bledropd | cut -c1-16'

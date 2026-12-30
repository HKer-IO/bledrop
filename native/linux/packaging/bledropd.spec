Name:           bledropd
Version:        %{version}
Release:        1
Summary:        Receive links, text, secrets and files from your phone over Bluetooth
License:        MIT
URL:            https://github.com/zerg000000/bledrop
Requires:       bluez
Requires:       hicolor-icon-theme
Recommends:     wl-clipboard
Recommends:     xdg-utils
%global debug_package %{nil}
%global __strip /bin/true

%description
bledropd runs in your desktop session. It asks before it keeps anything a phone
sends, through the desktop's own notifications, and shows a tray icon where the
desktop draws one. It does not start by itself: run it from the application
menu, or enable it with "bledropd login on".

%install
/src/native/linux/packaging/stage.sh %{_binary} %{buildroot}

%files
%license /usr/share/licenses/bledrop/LICENSE
/usr/bin/bledropd
/usr/lib/systemd/user/bledrop.service
/usr/share/applications/bledrop.desktop
/usr/share/icons/hicolor/scalable/apps/bledrop.svg
/usr/share/icons/hicolor/symbolic/apps/bledrop-symbolic.svg
/usr/share/icons/hicolor/symbolic/apps/bledrop-off-symbolic.svg

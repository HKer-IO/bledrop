#!/usr/bin/env python3
"""Writes bledrop.desktop, with its translated lines taken from the catalogs in i18n/.

    python3 desktop.py
"""
import json
from pathlib import Path

HERE = Path(__file__).parent
CATALOGS = HERE.parent.parent.parent / "i18n"
# A desktop entry names a locale lang_COUNTRY where a catalog says lang-COUNTRY.
LANGS = sorted(p.stem for p in CATALOGS.glob("*.json") if p.stem not in ("en", "keys"))
ACTIONS = [("on", "card.turnOn", "receive on"), ("off", "card.turnOff", "receive off"), ("pause", "tray.pause", "pause 900")]


def catalog(code):
    return json.loads((CATALOGS / f"{code}.json").read_text())


def localized(field, key):
    lines = [f"{field}={catalog('en')[key]}"]
    lines += [f"{field}[{code.replace('-', '_')}]={catalog(code)[key]}" for code in LANGS]
    return lines


entry = [
    "[Desktop Entry]",
    "Type=Application",
    "Name=Sidepass",
    *localized("Comment", "app.comment"),
    "Exec=bledropd",
    "Icon=bledrop",
    "Terminal=false",
    "Categories=Network;",
    "Keywords=bluetooth;phone;share;clipboard;sidepass;",
    "StartupNotify=false",
    "X-GNOME-UsesNotifications=true",
    "Actions=" + "".join(f"{name};" for name, _, _ in ACTIONS),
]
for name, key, command in ACTIONS:
    entry += ["", f"[Desktop Action {name}]", *localized("Name", key), f"Exec=bledropd {command}"]
(HERE.parent / "bledrop.desktop").write_text("\n".join(entry) + "\n")

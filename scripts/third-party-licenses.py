#!/usr/bin/env python3
"""Writes the license notices of everything built into the Android app, for its
Open-source licenses screen.

    scripts/third-party-licenses.py --maven COORDS.txt --out licenses.txt

The app's Gradle build runs it (task thirdPartyLicenses) and passes COORDS.txt: one
group:name:version per line, the Java and Kotlin libraries in the release build. The Rust
crates come from `cargo metadata` for the core as Android builds it.

MIT, BSD and Apache-2.0 ask that their notices ship with the binary. Each crate's own
license files are copied, with identical texts written once. A crate that ships none gets
the standard text of its license from native/android/licenses/. A Java library is
matched by its group; an unknown group stops the build, so a new dependency gets its
license looked at before it ships.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TEXTS = ROOT / "native" / "android" / "licenses"
TARGET = "aarch64-linux-android"

# Java and Kotlin libraries, by group. All Apache-2.0 today.
MAVEN = [
    (r"androidx(\..*)?", "Apache-2.0", "The Android Open Source Project"),
    (r"com\.google\.android\.material", "Apache-2.0", "The Android Open Source Project"),
    (r"com\.google\.guava", "Apache-2.0", "The Guava Authors"),
    (r"com\.google\.errorprone", "Apache-2.0", "The Error Prone Authors"),
    (r"org\.jetbrains\.kotlinx?", "Apache-2.0", "JetBrains s.r.o. and Kotlin contributors"),
    (r"org\.jetbrains", "Apache-2.0", "JetBrains s.r.o."),
    (r"org\.jspecify", "Apache-2.0", "The JSpecify Authors"),
]
NOTICE_FILE = re.compile(r"^(licen[cs]e|copying|notice|copyright)([-_.].*)?$", re.I)


def standard_text(spdx: str) -> str | None:
    """The bundled text for one license of an SPDX expression, preferring MIT, then Apache."""
    names = re.findall(r"[A-Za-z0-9.+-]+", spdx)
    for want in ("MIT", "Apache-2.0", "BSD-3-Clause", "ISC", "Unicode-3.0", "Zlib"):
        if want in names and (TEXTS / f"{want}.txt").exists():
            return (TEXTS / f"{want}.txt").read_text()
    return None


def crates() -> list[dict]:
    """The crates linked into the Android library: normal dependencies, for the phone's target."""
    meta = json.loads(subprocess.run(
        ["cargo", "metadata", "--format-version", "1", "--locked", "--features", "jni",
         "--filter-platform", TARGET, "--manifest-path", str(ROOT / "native/core/Cargo.toml")],
        check=True, capture_output=True, text=True).stdout)
    packages = {p["id"]: p for p in meta["packages"]}
    nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}
    root = meta["resolve"]["root"]
    seen, todo = set(), [root]
    while todo:
        node = nodes[todo.pop()]
        for dep in node["deps"]:
            # Only what is linked in: build scripts and dev dependencies do not ship.
            if any(k["kind"] is None for k in dep["dep_kinds"]) and dep["pkg"] not in seen:
                seen.add(dep["pkg"])
                todo.append(dep["pkg"])
    return sorted((packages[i] for i in seen), key=lambda p: (p["name"], p["version"]))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--maven", required=True, type=Path)
    ap.add_argument("--out", required=True, type=Path)
    args = ap.parse_args()

    groups: dict[str, list[str]] = {}   # text hash -> who it covers
    texts: dict[str, str] = {}
    missing = []

    def add(text: str, who: str) -> None:
        text = text.replace("\r\n", "\n").strip()
        key = hashlib.sha256(text.encode()).hexdigest()
        texts.setdefault(key, text)
        groups.setdefault(key, []).append(who)

    for p in crates():
        who = f"{p['name']} {p['version']} ({p.get('license') or 'no license given'})"
        folder = Path(p["manifest_path"]).parent
        files = sorted(f for f in folder.iterdir() if f.is_file() and NOTICE_FILE.match(f.name))
        if files:
            for f in files:
                add(f.read_text(errors="replace"), who)
        elif (text := standard_text(p.get("license") or "")) is not None:
            authors = ", ".join(p.get("authors") or []) or f"the {p['name']} authors"
            add(text, f"{who}, by {authors}")
        else:
            missing.append(who)

    for line in args.maven.read_text().split():
        group, name, version = line.split(":")[:3]
        rule = next((r for r in MAVEN if re.fullmatch(r[0], group)), None)
        if rule is None:
            missing.append(f"{group}:{name}:{version} (unknown group: add it to MAVEN in {Path(__file__).name})")
            continue
        add(standard_text(rule[1]), f"{group}:{name} {version} ({rule[1]}, {rule[2]})")

    if missing:
        print("third-party-licenses: no license text for:\n  " + "\n  ".join(missing), file=sys.stderr)
        return 1

    out = [
        "Sidepass is free software under the MIT license:",
        "",
        (ROOT / "LICENSE").read_text().strip(),
        "",
        "It is built with the following libraries, under their own licenses.",
    ]
    for key in sorted(groups, key=lambda k: groups[k][0].lower()):
        out += ["", "-" * 40, ""] + groups[key] + ["", texts[key]]
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text("\n".join(out) + "\n")
    print(f"third-party-licenses: {args.out} ({sum(map(len, groups.values()))} entries, {len(texts)} texts)")
    return 0


if __name__ == "__main__":
    sys.exit(main())

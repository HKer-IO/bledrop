#!/usr/bin/env bash
# Fail when code or docs cite a SPEC.md section that SPEC.md does not have, or a retired
# draft.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# git grep, not rg: rg is often missing, and a missing tool must not pass the lint.
# Tracked files only, so build output and dependencies are left out.
python3 - <<'EOF'
import re, subprocess, sys

heads = set()
for line in open("SPEC.md", encoding="utf-8"):
    m = re.match(r"#{2,4} ([0-9]+(?:\.[0-9]+)*)\.? ", line)
    if m:
        heads.add(m.group(1))

files = subprocess.run(
    ["git", "grep", "-lE", r"SPEC(\.md)?`?|SPEC-[a-z0-9-]+-draft", "--", ".",
     ":!SPEC.md"],
    capture_output=True, text=True, check=True,
).stdout.split()

# "SPEC.md` §5.4", "SPEC §8.7", "SPEC section 9", "`SPEC.md` §5.4, §6": every number after
# one SPEC cite, up to the end of the parenthesis or clause.
cite = re.compile(r"SPEC(?:\.md)?`?,? *(?:§|sections? )([0-9][0-9.]*(?:(?:,? *(?:and )?§? *|–§?)[0-9][0-9.]*)*)")
bad = []
for f in files:
    try:
        text = open(f, encoding="utf-8").read()
    except (UnicodeDecodeError, IsADirectoryError):
        continue
    for n, line in enumerate(text.split("\n"), 1):
        if re.search(r"SPEC-[a-z0-9-]+-draft", line):
            bad.append(f"{f}:{n}: cites a retired draft: {line.strip()}")
        for m in cite.finditer(line):
            for num in re.findall(r"[0-9]+(?:\.[0-9]+)*", m.group(1)):
                if num not in heads:
                    bad.append(f"{f}:{n}: SPEC.md has no section {num}: {line.strip()}")

if bad:
    print("error: stale SPEC cites:", file=sys.stderr)
    print("\n".join(bad), file=sys.stderr)
    sys.exit(1)
EOF

echo "check_spec_cites: ok"

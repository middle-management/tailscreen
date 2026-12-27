#!/usr/bin/env bash
# Date every tracked file by its content, so a restored .build matches a fresh
# checkout. Git dates files by checkout time, which makes SwiftPM rebuild
# everything; dated by content, only files that differ from the cached build
# look changed. For CI: it rewrites the dates of the whole working tree.
set -euo pipefail
cd "$(dirname "$0")/.."
stamp() {
    git -C "$1" ls-files -s -z | python3 -c '
import os, sys
root = sys.argv[1]
for entry in sys.stdin.buffer.read().split(b"\0"):
    if not entry:
        continue
    meta, path = entry.split(b"\t", 1)
    mode, blob, _ = meta.split()
    if mode == b"160000":
        continue
    date = 1_000_000_000 + int(blob[:7], 16)
    full = os.path.join(os.fsencode(root), path)
    if os.path.lexists(full):
        os.utime(full, (date, date), follow_symlinks=False)
' "$1"
}
stamp .
git submodule foreach --quiet --recursive 'pwd' | while read -r module; do stamp "$module"; done

#!/bin/bash
# Diff two run.sh outputs: scripts/verify/cmp.sh <label_a> <label_b>
# Known flakes: "kill" (racy by design) and "stage_write" (the baseline
# sometimes runs one extra `git rev-parse HEAD`).
WORK=${DV_WORK:-/tmp/dv-verify}
norm() { sed -E 's#/var/folders/[^ "]*#TMP#g; s#nvim\.[a-z]+/[A-Za-z0-9]+/[0-9]+#TMP#g' "$1"; }
for f in "$WORK/out/$1"/*.txt; do
  s=$(basename "$f")
  d=$(diff <(norm "$f") <(norm "$WORK/out/$2/$s"))
  if [ -n "$d" ]; then echo "### $s differs"; echo "$d" | head -"${N:-40}"; fi
done

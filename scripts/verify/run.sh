#!/bin/sh
# Run every harness scenario against a plugin checkout and dump observable
# state (entries, panel lines + extmarks, spawned processes, messages).
#
#   scripts/verify/run.sh <label> [plugin_dir]
#
# Output: $DV_WORK/out/<label>/<scenario>.txt (and .time, .stderr).
# Compare two runs with cmp.sh. Set DV_KILL_REPO to a large git repo to also
# run the "close file history mid-stream" scenario (it only runs `git log`).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
LABEL=$1
PLUGIN=${2:-$(cd "$HERE/../.." && pwd)}
WORK=${DV_WORK:-/tmp/dv-verify}
O=$WORK/out/$LABEL
mkdir -p "$O"

run() { # scenario repo
  (cd "$2" && DV_PLUGIN=$PLUGIN DV_REPO=$2 DV_SCEN=$1 DV_OUT=$O/$1.txt DV_TIME=$O/$1.time \
    timeout 30 nvim --headless -u NONE -i NONE -n -c "luafile $HERE/harness.lua" >/dev/null 2>"$O/$1.stderr")
}

for s in open range refresh history history_file history_follow history_range stage_write \
  actions close_early open_paths selected history_L restore help complete options config \
  conflict autocmd_error health deleted_outside worktree_watch; do
  "$HERE/fixture.sh" "$WORK/repo"
  run "$s" "$WORK/repo"
done

if [ -n "${DV_KILL_REPO:-}" ]; then run kill "$DV_KILL_REPO"; fi

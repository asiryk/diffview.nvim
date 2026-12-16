#!/bin/bash
# Median timings (ms) of the open and file history scenarios:
#   PLUGIN=<plugin_dir> scripts/verify/bench.sh <label> [samples]
HERE=$(cd "$(dirname "$0")" && pwd)
LABEL=$1; N=${2:-15}; PLUGIN=${PLUGIN:-$(cd "$HERE/../.." && pwd)}
WORK=${DV_WORK:-/tmp/dv-verify}
O=$WORK/bench/$LABEL; rm -rf "$O"; mkdir -p "$O"
"$HERE/fixture.sh" "$WORK/repo"
for s in open history; do
  for i in $(seq 1 "$N"); do
    (cd "$WORK/repo" && DV_PLUGIN=$PLUGIN DV_REPO=$WORK/repo DV_SCEN=$s DV_OUT=/dev/null DV_TIME=$O/$s.$i \
      nvim --headless -u NONE -i NONE -n -c "luafile $HERE/harness.lua" >/dev/null 2>&1)
  done
  nvim --headless -u NONE -l /dev/stdin "$O" "$s" "$N" <<'LUA'
local dir, s, n = arg[1], arg[2], tonumber(arg[3])
local cols = {}
for i = 1, n do
  local f = io.open(dir .. "/" .. s .. "." .. i); local t = loadstring("return " .. f:read("*a"))(); f:close()
  for k, v in pairs(t) do cols[k] = cols[k] or {}; table.insert(cols[k], v) end
end
local out = {}
for k, v in pairs(cols) do table.sort(v); out[#out+1] = string.format("%s=%.1f", k, v[math.ceil(#v/2)]) end
table.sort(out)
io.stdout:write(s, " median: ", table.concat(out, " "), "\n")
LUA
done

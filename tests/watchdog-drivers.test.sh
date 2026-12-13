#!/usr/bin/env bash
# The watchdog's two "work is not moving" drivers, tested without a fleet.
#
# WHY (Paul, 2026-10-11: "a lot of the lanes idle when there is clearly work to do. It's consistent
# across the fleet"). Two gaps let work stall invisibly:
#   A. an IDLE lane holding a claimed bead: the orphan rule only fires when the holder is NOT RUNNING, so
#      a lane that is up and quiet is nudged by nothing (mwg-train: two implementers idle 21 and 49 min
#      each holding a P1);
#   B. a lane BLOCKED in a command that cannot end: `busy` is true for as long as a tool call runs, so a
#      lane sitting on `tail -f` looks healthy to every other rule. mwg-train's coord was blocked 135 min
#      on `lanes.sh tail hud` - and my first detector MISSED it, because `tail -n 40 -f` puts flags
#      between `tail` and `-f` and the pattern expected them adjacent. That case is asserted below.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
W="$HERE/watchdog/watchdog.mjs"
fails=0
pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }

node --check "$W" 2>/dev/null && pass "watchdog parses" || fail "watchdog does not parse"

# Extract the real `unbounded()` from the source and exercise it, so the test cannot drift from the code.
node - "$W" <<'NODE'
const fs = require("fs");
const src = fs.readFileSync(process.argv[2], "utf8");
const start = src.indexOf("const unbounded = (cmd) => {");
if (start < 0) { console.log("MISSING unbounded()"); process.exit(1); }
const end = src.indexOf("\n    };", start) + "\n    };".length;
const fn = eval("(" + src.slice(src.indexOf("(cmd) => {", start), end).replace(/;$/, "") + ")");
const cases = [
  // [command, should be unbounded]
  ["tail -n 40 -f /home/exedev/.fleet/lanes/hud.events.log", true],   // the exact command that wedged the coord
  ["tail -f x.log", true],
  ["tail -F x.log", true],
  ["tail --follow x.log", true],
  ["tail -n 40 x.log", false],
  ["tail -n 200 /var/log/syslog", false],
  ["watch -n 5 date", true],
  ["inotifywait -m .", true],
  ["journalctl -u x -f", true],
  ["journalctl -u x -n 50", false],
  ["sleep 86400", true],
  ["sleep 30", false],
  ["while true; do date; done", true],
  ["dd if=/dev/zero of=x bs=1M count=10", true],
  ["nc relay.example 443", true],
  ["nc -w 3 relay.example 443", false],
  ["ssh box.example", true],
  ["ssh box.example 'ls'", false],
  ["npm test", false],
  ["bash ~/fleet/remote/lanes.sh tail hud", false],   // the WRAPPER is not the problem; the tail child is
];
let bad = 0;
for (const [cmd, want] of cases) {
  const got = !!fn(cmd);
  if (got !== want) { console.log(`FAIL unbounded('${cmd}') = ${got}, expected ${want}`); bad++; }
}
console.log(bad === 0 ? `OK ${cases.length} command cases` : `FAILED ${bad}/${cases.length}`);
process.exit(bad === 0 ? 0 : 1);
NODE
[ $? -eq 0 ] && pass "the unbounded-command table matches (incl. 'tail -n 40 -f')" || fail "unbounded-command table"

# A) the idle-holder driver: present, fires on idle, skips a busy lane, and escalates.
grep -q "IDLE LANE HOLDING WORK" "$W" && pass "idle-lane-holding-work driver present" || fail "no idle-holder driver"
grep -q "busyLane.has(id)" "$W" && pass "it skips a lane that is mid-tool-call (busy)" || fail "it does not exclude busy lanes"
grep -q "idlehold:" "$W" && pass "it escalates to an alert after repeated nudges" || fail "no escalation for a persistently idle lane"

# B) the blocked-command driver: present and narrow (a long gate must NOT trip it).
grep -q "LANE BLOCKED IN AN UNBOUNDED COMMAND" "$W" && pass "blocked-command driver present" || fail "no blocked-command driver"
grep -q "longToolMin" "$W" && pass "it has a threshold (longToolMin)" || fail "no threshold for a long tool call"

# C) lanes.sh tail must not follow inside a lane - the direct cause.
L="$HERE/remote/lanes.sh"
grep -q 'if \[ -t 1 \] && \[ -z "${FLEET_LANE:-}" \]' "$L" && pass "lanes.sh tail follows only for a human at a terminal" \
  || fail "lanes.sh tail can still block a lane (no TTY/FLEET_LANE guard)"
grep -q '^  log) tail -n ' "$L" && pass "lanes.sh log is the always-safe, non-following variant" || fail "no safe non-following variant"

echo "watchdog drivers: $((6-fails))/6"
[ $fails -eq 0 ]

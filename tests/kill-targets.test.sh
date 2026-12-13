#!/usr/bin/env bash
# fleet-53g8n: a pgid read out of a FILE is data, not authority.
#
# THE SAFETY RULE FOR THESE ROWS, WHICH IS WHY THEY LOOK THE WAY THEY DO: we never EXECUTE a kill against a
# sentinel. A pgid of 1 means every process this user may signal, so a test that ran the old code path with a
# '.who' file naming pid 1 would kill the VM if the fix were WRONG - the test would be the incident. Instead
# kill_group_safe() is called IN-PROCESS with 'kill' overridden by a shell function, so a wrong implementation
# writes to a probe file and signals nothing. That is the only way to assert 'this must not signal' that is
# itself safe. The integration point is then covered by STRUCTURAL rows rather than by a live sentinel run.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  NOT OK - $*"; }
PROBE=$(mktemp /tmp/killt-XXXXXX); trap 'rm -f "$PROBE"' EXIT

would_signal() { # would_signal <SELF_PG> <pgid...> -> prints what kill_group_safe would have signalled
  : > "$PROBE"
  ( SELF_PG="$1"; export SELF_PG; . "$HERE/bin/lib/kill-targets.sh"
    shift; kill() { printf '%s\n' "$*" >> "$PROBE"; }
    for g in "$@"; do kill_group_safe "$g"; done ) >/dev/null 2>&1
  cat "$PROBE"
}

# 1: the sentinels and junk a file can contain must signal NOTHING.
out=$(would_signal "" 1 0 "" abc 2.5 "-1")
[ -z "$out" ] && ok "1 pid 1, 0, empty, non-numeric and '-1' all signal nothing (2 IS allowed: the rule is >1)" || bad "1 a sentinel was signalled" "$out"

# 2: our own process group is refused even when it is otherwise plausible.
out=$(would_signal "24601" 24601)
[ -z "$out" ] && ok "2 our own process group is refused" || bad "2 signalled our own group" "$out"

# 3: POSITIVE CONTROL - without this, rows 1 and 2 would pass against a helper that never signals anything.
out=$(would_signal "" 24601)
[ -n "$out" ] && ok "3 POSITIVE CONTROL: a plausible pgid IS signalled, so 1 and 2 are not vacuous" || bad "3 the helper signals nothing at all" "$out"

# 4: pgid_of is as strict as the killer, because the two are used in sequence.
pgout=$( SELF_PG=""; . "$HERE/bin/lib/kill-targets.sh"; pgid_of "$$" )
case "$pgout" in ''|*[!0-9]*) bad "4 pgid_of \$\$ should print an all-digit pgid" "got '$pgout'";; *) ok "4 pgid_of prints an all-digit pgid for a live pid";; esac
pgerr=$( SELF_PG=""; . "$HERE/bin/lib/kill-targets.sh"; pgid_of abc; echo "rc=$?" )
[ "$pgerr" = "rc=1" ] && ok "5 pgid_of refuses a non-numeric pid and prints nothing" || bad "5 pgid_of abc" "got '$pgerr'"

# 7: and fleet-heavy's preemption really is routed through it.
if grep -q 'kill_group_safe' "$HERE/bin/fleet-heavy" && grep -q 'pgid_of' "$HERE/bin/fleet-heavy"; then ok "7 fleet-heavy preempts through pgid_of + kill_group_safe"; else bad "7 fleet-heavy does not route its preemption through the helper" "$(grep -n 'pgid\|kill' "$HERE/bin/fleet-heavy" | head -5)"; fi

# 6: kill_group_targetable is kill_group_safe's DECISION with no signal, and the pair must agree on every
# class of input, because bin/fleet-heavy now publishes its preemption notice BETWEEN the two (fleet-7x57j):
# targetable decides whether a notice may be written, safe performs the kill the notice describes. If they
# disagreed, a notice could outlive a refused kill (re-queueing a job for a preemption it never suffered) or a
# permitted kill could go unpublished (the consumer misses it and the gate becomes a non-verdict).
targetable_rc() { # targetable_rc <SELF_PG> <pgid> -> rc
  ( SELF_PG="$1"; export SELF_PG; . "$HERE/bin/lib/kill-targets.sh"; kill_group_targetable "$2" ) >/dev/null 2>&1
  echo $?
}
targetable_agrees=1
targetable_checked=0
for pg in '' 0 1 abc 2.5 -1 24601; do
  want=$( [ -n "$(would_signal '' "$pg")" ] && echo 0 || echo 1 )
  got=$(targetable_rc '' "$pg")
  targetable_checked=$((targetable_checked+1))
  [ "$want" = "$got" ] || { targetable_agrees=0; bad "6 kill_group_targetable disagrees with kill_group_safe for pgid '$pg'" "safe would signal=$want, targetable says=$got"; }
done
{ [ "$targetable_agrees" = 1 ] && [ "$targetable_checked" = 7 ]; } \
  && ok "6 kill_group_targetable permits exactly what kill_group_safe signals, over all $targetable_checked input classes" \
  || bad "6 kill_group_targetable and kill_group_safe disagree" "checked $targetable_checked classes"
[ "$(targetable_rc 24601 24601)" = 1 ] && ok "6b it refuses our own process group, without signalling it" || bad "6b our own process group is targetable" ""
[ "$(targetable_rc '' 24601)" = 0 ] && ok "6c POSITIVE CONTROL: a plausible pgid IS targetable, so 6 is not a helper that refuses everything" || bad "6c a plausible pgid is not targetable" ""

# 8: and the NOTICE is published BEFORE the SIGNAL it describes, asserted as an ordering. bin/fleet-heavy must
# touch preempted.$pg on a line ABOVE the kill_group_safe that performs that preemption. Putting the kill back
# first is the fleet-7x57j defect: the consumer wakes on the signal, so it can look before the notice exists -
# measured 4ms of window, covered only by an incidental 0.1s poll in the consumer, which is why the same tree
# failed intermittently under a gate and passed standalone.
notice_line=$(grep -n 'touch "\$dir/preempted\.\$pg"' "$HERE/bin/fleet-heavy" | head -1 | cut -d: -f1)
signal_line=$(grep -n 'kill_group_safe "\$pg" TERM' "$HERE/bin/fleet-heavy" | head -1 | cut -d: -f1)
if [ -n "$notice_line" ] && [ -n "$signal_line" ] && [ "$notice_line" -lt "$signal_line" ]; then
  ok "8 fleet-heavy publishes preempted.\$pg (line $notice_line) before the kill it describes (line $signal_line)"
else
  bad "8 fleet-heavy does not publish the preemption notice before the signal" "notice line '${notice_line:-none}', signal line '${signal_line:-none}' - the notice must come FIRST so a consumer woken by the signal cannot look before it exists"
fi

# 9 (fleet-7hbf6, review P2 on fleet-7x57j): A NOTICE WHOSE WRITE FAILED IS NOT A NOTICE, so the kill must be
# REFUSED rather than performed. Row 8 pins the ORDER of the notice and the signal; this row pins the OUTCOME
# when the notice does not come into existence - a full disk, an unwritable or read-only queue directory, or the
# path being a directory. touch's status was ignored (this script runs `set -uo pipefail`, not -e), so the old
# code printed MARKER_WRITE_FAILED and killed anyway: no notice file, holder dead, and the consumer wakes as an
# ordinary failure that is never re-queued. The refusal must be NAMED, and the holder must SURVIVE it.
# THIS ROW EXECUTES A REAL PREEMPTION, unlike rows 1-6, and that is safe for a specific reason: the only pgid it
# can name comes out of the .who file OUR OWN holder wrote, so the worst case of a wrong fix is that this test's
# own sleep is signalled - never a sentinel, and never the suite's process group. The stub touch fails ONLY for
# */preempted.*, so the queue's own bookkeeping still works and the holder really does take the slot.
# AND THE ROW OWNS ITS OWN QUEUE CONTEXT: `-u FLEET_HEAVY_HELD` is not decoration. bin/fleet-heavy:105 runs the
# command DIRECTLY when FLEET_HEAVY_HELD is set ("already inside a slot"), so under a fast gate - where the
# suite is a heavy job's child - the holder would never register, slot1.who would never appear, and this row
# would report a broken guard that is not broken. Measured: rows 9 and 9b red under `fleet-heavy bash
# tests/kill-targets.test.sh` with H9PG empty, which is ALSO the state in which the first version's cleanup
# TERMed the suite's own gate group. fleet-gate-check.test.sh unsets these in its preamble for the same reason;
# this file has no preamble, so the row clears them for itself rather than depending on its caller.
Q9=$(mktemp -d /tmp/killt9-XXXXXX); H9PG=""; H9PID=""
cleanup9() {
  # fleet-l0g8v (review P2 on fleet-7hbf6): THE CLEANUP MUST NOT SIGNAL A GROUP IT DID NOT VERIFY. This was
  # `kill -TERM -"${H9PG:-0}"`, and `:-0` is not a harmless default: `kill -TERM -0` targets every process in
  # the CALLER's group, so with no holder the EXIT trap TERMed the suite's own gate group - measured, on an
  # isolated run of that command, as exit 143. Same sentinel class as fleet-4nm4 and fleet-53g8n, in the file
  # that exists to guard them. Cleanup goes through the repo's own safe signal path, which refuses empty,
  # non-numeric, 0, 1 and our own group by construction, and 9d asserts the no-holder path signals NOTHING.
  kill_group_safe "${H9PG:-}" TERM >/dev/null 2>&1 || true
  [ -n "${Q9:-}" ] && rm -rf "$Q9"
  return 0
}
. "$HERE/bin/lib/kill-targets.sh"
trap 'cleanup9; rm -f "$PROBE"' EXIT
mkdir -p "$Q9/bin" "$Q9/q"
printf '#!/bin/bash\ncase "$1" in */preempted.*) echo MARKER_WRITE_FAILED >&2; exit 1;; esac\nexec /usr/bin/touch "$@"\n' > "$Q9/bin/touch"
chmod +x "$Q9/bin/touch"
( setsid env -u FLEET_HEAVY_HELD -u FLEET_HEAVY_PRIORITY FLEET_HEAVY_DIR="$Q9/q" FLEET_LANE=kill-targets-holder bash "$HERE/bin/fleet-heavy" sleep 20 >"$Q9/holder.log" 2>&1 & )
for i in $(seq 1 100); do [ -s "$Q9/q/slot1.who" ] && break; sleep 0.2; done
H9PID=$(cut -d' ' -f1 "$Q9/q/slot1.who" 2>/dev/null || true)
H9PG=$(ps -o pgid= -p "${H9PID:-0}" 2>/dev/null | tr -d ' ')
# THE PREMISE IS ASSERTED, not assumed: with no holder there is nothing for the trigger to displace, and rows
# 9-9c would then be describing the environment instead of the guard. Named, so a future surprise reads as a
# premise failure rather than as a verdict about the code under test.
if [ -n "$H9PID" ] && [ -n "$H9PG" ]; then
  ok "9premise the holder OWNS a queue slot (pid $H9PID pgid $H9PG)"
else
  bad "9premise the holder never took its slot" "slot1.who=[$(cat "$Q9/q/slot1.who" 2>/dev/null)] holder.log=[$(head -1 "$Q9/holder.log" 2>/dev/null)]"
fi
# The priority job is DESIGNED to keep waiting once it refuses (it re-tries the touch every pass and takes the
# slot the moment the notice can be written), so this row polls for the refusal and then bounds the job itself
# rather than paying a fixed sleep for a job whose whole point is that it does not proceed.
( env -u FLEET_HEAVY_HELD FLEET_HEAVY_DIR="$Q9/q" FLEET_HEAVY_PRIORITY=1 FLEET_LANE=merger PATH="$Q9/bin:$PATH" bash "$HERE/bin/fleet-heavy" true >"$Q9/priority.log" 2>&1 ) &
P9=$!
for i in $(seq 1 40); do grep -q 'REFUSING to signal' "$Q9/priority.log" 2>/dev/null && break; kill -0 "$P9" 2>/dev/null || break; sleep 0.25; done
kill -TERM "$P9" 2>/dev/null || true; pkill -TERM -P "$P9" 2>/dev/null || true; wait "$P9" 2>/dev/null || true
p9_killed=$(grep -c 'fleet-heavy: preempting' "$Q9/priority.log" 2>/dev/null || true); p9_killed=${p9_killed:-0}
p9_refused=$(grep -c 'could not be published' "$Q9/priority.log" 2>/dev/null || true); p9_refused=${p9_refused:-0}
[ "$p9_killed" = "0" ] && [ "$p9_refused" -ge 1 ] \
  && ok "9 a notice that could not be published refuses the kill (named $p9_refused time(s), never preempted)" \
  || bad "9 a failed notice write still killed the gate" "preempting=$p9_killed refusals=$p9_refused log=$(head -c 200 "$Q9/priority.log" | tr '\n' ' ')"
[ -n "$H9PG" ] && [ ! -f "$Q9/q/preempted.$H9PG" ] \
  && ok "9b no notice is left behind by a kill that never happened" \
  || bad "9b a notice exists for a refused kill" "pgid=${H9PG:-none} path=$Q9/q/preempted.${H9PG:-none}"
# 9b pins the OTHER direction and cannot be the detector for the defect above: when the write fails there is no
# notice to leave behind, so a broken build passes 9b as well. What it catches is a fix that publishes a notice
# and then refuses the kill, which would re-queue a gate for a preemption it never suffered.

# 9d/9e: THE CLEANUP PATH ITSELF, asserted the way rows 1-6 assert refusals - `kill` is overridden in a subshell
# so a wrong cleanup writes to the probe instead of signalling anything real. 9d runs the real failure path with
# an empty pgid, and 9e is the positive control: without it, 9d would pass against a cleanup that never signals
# anything at all, which is the same vacuity 3 and 6c exist to prevent.
cleanup_signal() { # cleanup_signal <H9PG> -> prints what cleanup9 would have signalled
  : > "$PROBE"
  ( H9PG="$1"; Q9=$(mktemp -d /tmp/killt9-XXXXXX); export H9PG
    kill() { printf '%s\n' "$*" >> "$PROBE"; }
    cleanup9 ) >/dev/null 2>&1
  cat "$PROBE"
}
n9d=$(cleanup_signal "")
[ -z "$n9d" ] && ok "9d cleanup with NO holder signals nothing (an empty pgid is not our own group)" || bad "9d cleanup signalled a group with no holder" "signalled: $n9d"
n9e=$(cleanup_signal 24601)
case "$n9e" in *"-TERM -24601"*) ok "9e POSITIVE CONTROL: a verified holder group IS signalled by cleanup";; *) bad "9e cleanup did not signal a verified holder group" "signalled: ${n9e:-nothing}";; esac
kill -0 "${H9PID:-0}" 2>/dev/null \
  && ok "9c the held gate SURVIVED: it was not killed with nothing to re-queue it" \
  || bad "9c the held gate was killed while its notice could not be written" "holder pid=${H9PID:-none} alive=no"

# 10. fleet-doog: THE JOB MUST NOT INHERIT THE SLOT DESCRIPTOR.
# THE COUNT NAMES THE FIXTURE'S OWN PATH, and that is load-bearing: the first version counted any fd whose
# target contained the string "slot", and under the fast gate the suite is itself a child of a heavy job holding
# a slot descriptor - so the row counted THE GATE'S descriptor and went red while 10b, which only ever looks at
# the fixture, stayed green. Measured, and reproduced by inheriting a foreign /tmp/...-slot1 descriptor: 19
# passed / 1 failed with 10b and 10c green, which is the gate's signature exactly. A row must measure the
# condition it names, not a proxy for it. flock locks belong to the open file
# DESCRIPTION, not to the process, so a descendant that inherits it keeps the slot held after the wrapper dies.
# Measured 2026-10-11: two processes WAITING for the slot were themselves holding it, the merger's gate sat 30
# minutes behind a dead owner, and nothing reported it. The fix closes the wrapper's own copy in a subshell
# before exec'ing the job, so the job and everything it spawns start without it. This measures what the JOB
# ITSELF sees, because that is the property; a pid list cannot tell an inherited fd from a missing one.
Q10=$(mktemp -d /tmp/killt10-XXXXXX); mkdir -p "$Q10/q/tickets"
D10PID=""; D10JPID=""
( setsid env -u FLEET_HEAVY_HELD -u FLEET_HEAVY_PRIORITY FLEET_HEAVY_DIR="$Q10/q" FLEET_LANE=doog-descendant \
    bash "$HERE/bin/fleet-heavy" bash -c "ls -l /proc/self/fd 2>/dev/null | grep -cF -- '$Q10/q/slot1' > '$Q10/jobfds'; exec sleep 60" >"$Q10/run.log" 2>&1 & )
for i in $(seq 1 100); do [ -f "$Q10/jobfds" ] && break; sleep 0.2; done
D10PID=$(cut -d' ' -f1 "$Q10/q/slot1.who" 2>/dev/null || true)
D10JPID=$(ps -o pid= --ppid "${D10PID:-0}" 2>/dev/null | tr -d ' ' | head -1)
jfds=$(cat "$Q10/jobfds" 2>/dev/null || echo missing)
# THE PREMISE IS ASSERTED: with no owner and no descendant there is nothing to measure, and the rows below would
# describe the environment rather than the fix.
if [ -n "$D10PID" ] && [ -n "$D10JPID" ]; then
  ok "10premise the job runs as a descendant of the slot owner (owner $D10PID, job $D10JPID)"
else
  bad "10premise no slot owner and job to measure" "who=[$(cat "$Q10/q/slot1.who" 2>/dev/null)] fds=$jfds log=[$(head -1 "$Q10/run.log" 2>/dev/null)]"
fi
[ "$jfds" = "0" ] && ok "10 the job does NOT inherit the slot descriptor (the job itself sees 0)" \
  || bad "10 the job inherited the slot descriptor" "the job sees $jfds slot fd(s), so it would keep the slot held after the owner dies (fleet-doog)"
# CONTROL: the defect is that the descriptor LEAKS, not that the lock is loose. A "fix" that stopped holding the
# lock during the job would pass the row above and silently remove all serialisation, so the exclusivity is
# asserted while the owner is still alive.
flock -n "$Q10/q/slot1" true 2>/dev/null \
  && bad "10c control: the slot was not exclusive while the owner lived" "another process took the slot during the job: serialisation is gone" \
  || ok "10c control: the slot is still exclusive while the owner lives"
# THE INCIDENT ITSELF: kill the OWNER and leave the descendant running. Before the fix the inherited descriptor
# kept the slot locked for as long as that descendant lived - the 30-minute wedge. Pids only, never pkill -f:
# the pattern matches the shell that runs it (measured, and already a lesson in roles/lessons.md).
kill -9 "${D10PID:-0}" 2>/dev/null || true; sleep 1
flock -n "$Q10/q/slot1" true 2>/dev/null \
  && ok "10b a dead owner releases the slot even though its descendant SURVIVES" \
  || bad "10b the slot is still locked by a descendant of a dead owner" "this is the wedge: the fleet waits forever and nothing reports it (fleet-doog)"
[ -n "$D10JPID" ] && kill -9 "${D10JPID:-0}" 2>/dev/null || true
[ -n "$D10PID" ] && kill -9 "${D10PID:-0}" 2>/dev/null || true
rm -rf "$Q10"

printf '1..%d\n' "$((PASS + FAIL))"
echo "-- kill-targets: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

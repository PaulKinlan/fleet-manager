#!/usr/bin/env bash
# fleet-ask-record: the ASK is recorded append-only, because <lane>.model is a mutable pointer (fleet-kf7u).
#
# The bug this exists for, measured: a lane asked for one model can run turns on another - imp-cad and imp-ejdw
# each ran a kimi/k3 turn - and nothing recorded the ask, so "was the model that ran the model that was asked
# for?" could not be answered from any file. <lane>.model is overwritten on every start AND on every failover,
# so it cannot answer it: it is a pointer, not a record.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
REC="$HERE/bin/fleet-ask-record"
RUNNER="$HERE/remote/run-lane.sh"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
LD="$TMP/lanes"; mkdir -p "$LD"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; }
has() { grep -qF -- "$2" <<<"$1"; }

echo "1. it records the ask, one line per start"
[ -x "$REC" ] || { bad "bin/fleet-ask-record is executable" "not executable: $REC"; }
out=$(FLEET_LANES_DIR="$LD" bash "$REC" imp-cad kimi/k3.1-pro:high spawn 2>&1); rc=$?
[ "$rc" = 0 ] && ok "1a a normal ask is recorded (rc 0)" || bad "1a rc" "rc=$rc out=$out"
f="$LD/imp-cad.asks.jsonl"
[ -s "$f" ] && ok "1b the record file exists and is not empty" || bad "1b no record file" "$(ls -la "$LD" 2>&1)"
[ "$(wc -l < "$f" | tr -d ' ')" = 1 ] && ok "1c exactly one line" || bad "1c line count" "$(cat "$f")"
[ "$(jq -r .asked "$f" 2>/dev/null)" = "kimi/k3.1-pro:high" ] \
  && ok "1d the model is recorded VERBATIM, thinking suffix and all" || bad "1d asked field" "$(cat "$f")"
[ "$(jq -r .source "$f" 2>/dev/null)" = "spawn" ] && ok "1e with the source that produced it" || bad "1e source field" "$(cat "$f")"
jq -e '.at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T")' "$f" >/dev/null 2>&1 \
  && ok "1f and a UTC timestamp" || bad "1f at field" "$(cat "$f")"

echo "2. it APPENDS: the previous ask survives the next start"
FLEET_LANES_DIR="$LD" bash "$REC" imp-cad deepseek/deepseek-flash sticky >/dev/null 2>&1
FLEET_LANES_DIR="$LD" bash "$REC" imp-cad kimi/k3 rotation >/dev/null 2>&1
[ "$(wc -l < "$f" | tr -d ' ')" = 3 ] && ok "2a three starts, three records" || bad "2a append" "$(cat "$f")"
sources=$(jq -r .source "$f" 2>/dev/null | paste -sd, -)
[ "$sources" = "spawn,sticky,rotation" ] && ok "2b and every record keeps its own source, so a re-pick is distinguishable from an explicit ask" || bad "2b sources" "$sources"
[ "$(head -1 "$f" | jq -r .asked)" = "kimi/k3.1-pro:high" ] \
  && ok "2c THE POINT: the first ask is still readable after two later starts overwrote the pointer" || bad "2c history" "$(cat "$f")"

echo "3. what it refuses, and what it must not do silently"
out=$(FLEET_LANES_DIR="$LD" bash "$REC" imp-cad "" spawn 2>&1); rc=$?
[ "$rc" = 2 ] && has "$out" "asked model required" && ok "3a an empty ask is a usage error (2), not an empty record" || bad "3a empty ask" "rc=$rc out=$out"
[ "$(wc -l < "$f" | tr -d ' ')" = 3 ] && ok "3b and it wrote nothing" || bad "3b wrote anyway" "$(cat "$f")"
out=$(FLEET_LANES_DIR="$LD" bash "$REC" "Imp-Cad" zai/glm-5.3 spawn 2>&1); rc=$?
[ "$rc" = 2 ] && has "$out" "bad lane name" && ok "3c a lane name that cannot be a lane is refused (2)" || bad "3c bad lane" "rc=$rc out=$out"
out=$(FLEET_LANES_DIR="$LD" bash "$REC" ../escape zai/glm-5.3 spawn 2>&1); rc=$?
[ "$rc" = 2 ] && ok "3d and a name that would escape the lane directory is refused, not deployed" || bad "3d traversal" "rc=$rc out=$out"
out=$(FLEET_LANES_DIR="$TMP/nope" bash "$REC" imp-cad zai/glm-5.3 spawn 2>&1); rc=$?
[ "$rc" = 1 ] && has "$out" "WARNING" && has "$out" "NOT recorded" \
  && ok "3e a missing lane directory FAILS LOUD (1) rather than pretending the ask was recorded" || bad "3e silent success" "rc=$rc out=$out"
# An unwritable destination is the failure that matters: it is the one that would otherwise leave an auditor
# reading a shorter history and believing it complete.
mkdir -p "$LD/locked.asks.jsonl"
out=$(FLEET_LANES_DIR="$LD" bash "$REC" locked zai/glm-5.3 spawn 2>&1); rc=$?
[ "$rc" = 1 ] && has "$out" "WARNING" && ok "3f an unwritable record FAILS LOUD (1)" || bad "3f unwritable" "rc=$rc out=$out"

echo "4. a REAL lane boot: the ask is recorded BEFORE the pointer is overwritten, and a failed record still starts the lane"
# An EXECUTION test, not a grep of the runner's source (review P2): a commented-out or unreachable call would
# satisfy a line-number comparison. A fake HOME with the real tree symlinked in, exactly as tests/lanes.test.sh
# does; FLEET_PREPARE_JSON=1 makes run-lane.sh stop where it would exec pi - AFTER the ask record and the pointer
# write - so the whole path runs without launching a lane. HOME is redirected for every call, because run-lane.sh
# reads $HOME/.fleet/lanes/<lane>.conf and fails closed on a missing role prompt: without it the script reads the
# REAL ~/.fleet and exits 1, which is how this test first failed (rc=1, no output, nothing recorded). The recorder
# is a STUB that writes what it was given
# AND what the pointer contained at that moment: that is what proves the ordering.
H="$TMP/home"; mkdir -p "$H/.fleet/lanes" "$H/journal"
ln -s "$HERE" "$H/fleet"
# A cached model list breaks the preflight loop immediately instead of running `pi --list-models` six times
# (which takes >60s on a starved VM and is why the lanes suite seeds this file too).
printf '{"kimi/k3.1-pro":1000000,"deepseek/deepseek-flash":1000000}\n' > "$H/.fleet/model-windows.json"
export WITNESS="$TMP/witness.txt"
cat > "$TMP/stub-rec" <<'STUB'
#!/usr/bin/env bash
printf '%s|%s|%s|pointer=%s\n' "$1" "$2" "$3" "$(cat "$HOME/.fleet/lanes/$1.model" 2>/dev/null || echo absent)" >> "$WITNESS"
[ "${STUB_RC:-0}" = 0 ] || { echo "stub-rec: simulated failure for $1" >&2; exit "${STUB_RC}"; }
STUB
chmod +x "$TMP/stub-rec"
export FLEET_ASK_RECORD_OVERRIDE="$TMP/stub-rec"
mkconf1() { printf 'ROLE=%s\nMODEL=%s\nWORKDIR=%s\nBEAD=bead-x\n' "$2" "$3" "$H" > "$H/.fleet/lanes/$1.conf"; }

mkconf1 boot-one implementer kimi/k3.1-pro
: > "$WITNESS"
prep=$(timeout 90 env HOME="$H" FLEET_PREPARE_JSON=1 bash "$RUNNER" boot-one 2>/dev/null); rc=$?
w=$(cat "$WITNESS" 2>/dev/null)
[ "$rc" = 0 ] && [ -n "$prep" ] && ok "4a a real lane boot runs end to end and prepares the lane (rc 0, JSON emitted)" || bad "4a boot" "rc=$rc len=${#prep} w=[$w]"
[ "$w" = "boot-one|kimi/k3.1-pro|spawn|pointer=absent" ] \
  && ok "4b EXECUTED: the recorder ran with (lane, model, source=spawn) while the pointer was still ABSENT - ordering measured, not inferred" \
  || bad "4b ordering witness" "witness=[$w]"
[ "$(cat "$H/.fleet/lanes/boot-one.model" 2>/dev/null)" = "kimi/k3.1-pro" ] \
  && ok "4c and the pointer is written afterwards" || bad "4c pointer" "$(cat "$H/.fleet/lanes/boot-one.model" 2>/dev/null)"
# RESTART is not a spawn. <lane>.conf keeps MODEL, so before this was fixed restart #2, #10 and #50 all claimed to
# be an initial spawn (review P2).
: > "$WITNESS"
timeout 90 env HOME="$H" FLEET_PREPARE_JSON=1 bash "$RUNNER" boot-one >/dev/null 2>&1
w=$(cat "$WITNESS" 2>/dev/null)
[ "$w" = "boot-one|kimi/k3.1-pro|explicit|pointer=kimi/k3.1-pro" ] \
  && ok "4d a RESTART of an explicit lane records source=explicit, not a second spawn" \
  || bad "4d restart source" "witness=[$w]"
# An empty MODEL takes the model from the POINTER, and that is a different fact again.
mkconf1 stick-one implementer ""
printf 'deepseek/deepseek-flash' > "$H/.fleet/lanes/stick-one.model"
: > "$WITNESS"
timeout 90 env HOME="$H" FLEET_PREPARE_JSON=1 bash "$RUNNER" stick-one >/dev/null 2>&1
w=$(cat "$WITNESS" 2>/dev/null)
[ "$w" = "stick-one|deepseek/deepseek-flash|sticky|pointer=deepseek/deepseek-flash" ] \
  && ok "4e a lane with no model in its conf records source=sticky with the pointer's model" || bad "4e sticky" "witness=[$w]"

echo "5. the FAILURE POLICY, executed: a failed record is loud, lands in the lane log, and does not stop the lane"
# The old policy was `|| true`: the helper printed to stderr, which the systemd unit sends to journald (nothing
# reads it for lane errors) and the SDK host discards on a zero exit - so a lane could start with no ask recorded
# and nothing anywhere saying so (review P1, measured).
mkconf1 fail-one implementer kimi/k3.1-pro
: > "$WITNESS"; : > "$H/.fleet/lanes/fail-one.log"
prep=$(timeout 90 env HOME="$H" FLEET_PREPARE_JSON=1 STUB_RC=1 bash "$RUNNER" fail-one 2>/dev/null); rc=$?
log=$(cat "$H/.fleet/lanes/fail-one.log" 2>/dev/null)
[ "$rc" = 0 ] && [ -n "$prep" ] && ok "5a a failed record does NOT stop the lane from starting" || bad "5a lane stopped" "rc=$rc"
has "$log" "simulated failure for fail-one" && ok "5b the recorder's own warning is in the LANE LOG, not in a stream nobody reads" || bad "5b recorder warning" "log=[$log]"
has "$log" "NOT recorded" && ok "5c and a run-lane banner says the ask was not recorded, so the gap is visible where an operator looks" || bad "5c no banner" "log=[$log]"
[ -f "$H/.fleet/lanes/fail-one.asks.jsonl" ] && bad "5d nothing recorded" "" || ok "5d nothing was recorded, which is exactly what the log now says"

echo "6. concurrent starts: no false alarm and no false verification (review P1)"
# The old check read `tail -1` and matched only the model, so of two starts appending at once the loser verified
# against the winner's line and reported a failure for a record that had landed perfectly - and an append failure
# could be "verified" by an older line carrying the same model. Read from our own byte offset, match our own pid.
rm -f "$TMP/rcs"
for i in 1 2 3 4 5 6 7 8; do
  ( FLEET_LANES_DIR="$LD" bash "$REC" "conc-$i" zai/glm-5.3 spawn >/dev/null 2>&1; echo $? >> "$TMP/rcs" ) &
done
wait
[ "$(sort -u "$TMP/rcs" | tr -d '\n')" = "0" ] \
  && ok "6a all 8 concurrent starts succeeded - nobody falsely alarmed on another process's line" \
  || bad "6a concurrent rc" "$(sort "$TMP/rcs" | uniq -c | tr '\n' ' ')"
[ "$(cat "$LD"/conc-*.asks.jsonl 2>/dev/null | wc -l | tr -d ' ')" = 8 ] && ok "6b and all 8 records exist" || bad "6b records" "$(cat "$LD"/conc-*.asks.jsonl 2>/dev/null | wc -l)"
[ "$(cat "$LD"/conc-*.asks.jsonl 2>/dev/null | jq -r .pid | sort -u | wc -l | tr -d ' ')" = 8 ] \
  && ok "6c with 8 distinct pids, so each verified against its OWN record" || bad "6c pids" "$(cat "$LD"/conc-*.asks.jsonl 2>/dev/null | jq -r .pid | sort -u | wc -l)"

echo "7. the source vocabulary is closed (review P2)"
out=$(FLEET_LANES_DIR="$LD" bash "$REC" voc-1 zai/glm-5.3 bogus 2>&1); rc=$?
[ "$rc" = 2 ] && has "$out" "bad source" && ok "7a an unrecognized source is refused (2) instead of stored as a fact" || bad "7a bad source" "rc=$rc out=$out"
out=$(FLEET_LANES_DIR="$LD" bash "$REC" voc-2 zai/glm-5.3 "" 2>&1); rc=$?
[ "$rc" = 2 ] && has "$out" "source required" && ok "7b an empty source is refused (2), not defaulted to a guess" || bad "7b empty source" "rc=$rc out=$out"
allok=1
for s in spawn explicit sticky rotation; do
  FLEET_LANES_DIR="$LD" bash "$REC" "voc-$s" zai/glm-5.3 "$s" >/dev/null 2>&1 || allok=0
done
[ "$allok" = 1 ] && ok "7c all four documented sources are accepted" || bad "7c vocabulary" "$(ls "$LD" | grep voc-)"

echo
echo "fleet-ask-record: $((pass+fail)) checks, $fail failed"
[ "$fail" -eq 0 ]

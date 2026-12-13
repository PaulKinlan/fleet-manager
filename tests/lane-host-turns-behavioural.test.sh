#!/usr/bin/env bash
# fleet-bbj2 BEHAVIOURAL proof, not a source guard: drive the real append path and show that a failed
# append is no longer silent. The per-turn record is the only evidence of which model a turn ran, so a
# swallowed failure produces a FALSE CLEAR in the ask-vs-actual audit.
#
# Method: run the real remote/lane-host.mjs with a stubbed `pi` on PATH that emits the two RPC events
# that reach the append - agent_start (which arms `run`) and agent_settled (which writes the record) -
# and make the append itself fail by pre-creating TURNS as a DIRECTORY, which appendFileSync cannot write.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
HOST="$HERE/../remote/lane-host.mjs"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; }
command -v node >/dev/null || { echo "1..1"; echo "  ok   node absent - behavioural test skipped"; echo "PASS=0 FAIL=0"; exit 0; }

ROOT=$(mktemp -d); trap 'chmod -R u+w "$ROOT" 2>/dev/null; rm -rf "$ROOT"' EXIT
mkdir -p "$ROOT/home/.fleet/lanes" "$ROOT/bin"
# a stub pi: the two events that matter, then exit
cat > "$ROOT/bin/pi" <<'PI'
#!/usr/bin/env bash
printf '%s\n' '{"type":"agent_start"}' '{"type":"agent_settled"}'
sleep 0.3
PI
chmod +x "$ROOT/bin/pi"
# make the append fail: a DIRECTORY where the jsonl should be
mkdir -p "$ROOT/home/.fleet/lanes/t1.turns.jsonl"

HOME="$ROOT/home" PATH="$ROOT/bin:$PATH" FLEET_ROLE=implementer \
  timeout -k 5 25 node "$HOST" t1 -- --model x  > "$ROOT/host.log" 2>&1 || true

# the lane writes its own event log; stdout is not where log() goes
EV="$ROOT/home/.fleet/lanes/t1.events.log"
grep -q 'could NOT be appended' "$EV" 2>/dev/null && cp "$EV" "$ROOT/host.log" 2>/dev/null
if grep -q 'could NOT be appended' "$EV" 2>/dev/null; then
  ok "a failed per-turn append is ANNOUNCED, not swallowed"
else
  bad "a failed per-turn append is ANNOUNCED, not swallowed" "events tail: $(tail -2 "$ROOT/host.log" 2>/dev/null | tr '\n' ' ' | cut -c1-140)"
fi
ST="$ROOT/home/.fleet/lanes/t1.state.json"
if [ -f "$ST" ] && grep -q 'turns_append_failed' "$ST"; then
  ok "the failure is COUNTED in lane state, so an audit can see it"
else
  bad "the failure is COUNTED in lane state" "state: $([ -f "$ST" ] && head -c 160 "$ST" || echo 'no state written')"
fi
grep -q 'UNRECORDED' "$EV" 2>/dev/null && ok "the log names the CONSEQUENCE (the model is unrecorded)" \
  || bad "the log names the CONSEQUENCE (the model is unrecorded)"

echo "1..$((PASS+FAIL))"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

#!/usr/bin/env bash
# fleet-bbj2: the per-turn record is the ONLY evidence of which model a turn actually ran, and its append
# was wrapped in an EMPTY catch. A swallowed write error makes a substituted model missing from the audit
# evidence, the comparison then finds a match, and the substitution is CLEARED - a false clear produced by
# a silent failure. This guards the shape: the append must never go back to swallowing its own failure.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC="$HERE/../remote/lane-host.mjs"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; }
grep -q 'appendFileSync(TURNS' "$SRC" || { bad "the per-turn append exists" "no appendFileSync(TURNS...) in lane-host.mjs"; }

# 1. the append must NOT be inside a one-line try with an empty catch
if grep -qE 'appendFileSync\(TURNS,[^)]*\)[^;]*; \} catch \{\}' "$SRC"; then
  bad "the per-turn append does not swallow its failure" "found a single-line 'catch {}' around it"
else
  ok "the per-turn append does not swallow its failure"
fi

# 2. the failure must be RECORDED somewhere a reader can see it, not just logged to a terminal
grep -q 'turns_append_failed' "$SRC" && ok "the failure is counted in lane state" || bad "the failure is counted in lane state"
grep -q 'last_turns_append_error' "$SRC" && ok "the reason is kept" || bad "the reason is kept"
grep -qE 'catch \(e\)' "$SRC" && ok "the catch binds the error" || bad "the catch binds the error"
# 3. and it must be LOUD on the event log, since that is what an operator reads
grep -q 'could NOT be appended' "$SRC" && ok "the failure is announced on the lane log" || bad "the failure is announced on the lane log"
# 4. the model must still be what is recorded - the whole point of the line
grep -q 'model: state.model' "$SRC" && ok "the record still names the model that ran" || bad "the record still names the model that ran"
# 5. and the state must be persisted, or the count dies with the process
grep -q 'saveState' "$SRC" && ok "the state is persisted" || bad "the state is persisted"

echo "1..$((PASS+FAIL))"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

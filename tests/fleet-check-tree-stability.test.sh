#!/usr/bin/env bash
# tests/fleet-check-tree-stability.test.sh — fleet-arx8 + fleet-b5yb: A VERDICT MUST DESCRIBE WHAT THE SUITES
# COULD READ.
#
# THE DEFECT (measured on a real gate, 0c15c7f / tree d233b957): fleet-check captured the worktree's tree ONCE
# before the run, executed CHECK_CMD in that LIVE worktree, and recorded the verdict against the tree captured
# at the start. When another actor wrote to that worktree while the suites ran, the suites read a tree the
# record does not describe, and the gate logged FAIL for a check that PASSES on the recorded tree. A wrong
# failure recruits work, and this one put a plausible cause on a P1 bead.
#
# A SECOND DEFECT SHARES THIS FILE BECAUSE IT SHARES THE ASSERTION (fleet-c050, arm 7): fleet-check published
# its terminal verdict before the notification POST but .witnessed only after it, so a reader that stopped
# polling at `state != RUNNING` could find a final state that did not yet name what it witnessed. That is a
# publication-order defect in the RECORD, and it is asserted here rather than in a special reader because the
# assertion 'the record names what it witnessed' is exactly the one it broke.
#
# THE FIRST FIX WAS INCOMPLETE (found in review, fleet-b5yb) AND THE FIX'S OWN TEST COULD NOT SEE IT: it
# compared HEAD^{tree}, which catches a COMMIT and misses (1) a WORKING-TREE MUTATION and (2) a ROUND TRIP
# A->B->A, because START-AND-END EQUALITY IS NOT CONTINUITY. The old test committed its change, so it exercised
# the path the fix handled - IT WAS BUILT TO THE FIX RATHER THAN TO THE DEFECT. Hence three arms below, each
# phrased as the defect: commit mid-run, mutate mid-run without committing, and mutate-then-revert.
#
# A THIRD DEFECT SHARES THIS FILE BECAUSE IT IS THE SAME ASSERTION READ BACKWARDS (agents-bp6m): the fingerprint
# used to include size and nsec CTIME, so ANY write to a tracked file moved it - including a rewrite that produced
# IDENTICAL BYTES. A suite that regenerates a tracked file therefore turned a genuine verdict into STALE, which is
# a gate reporting "I cannot tell" about a tree it read correctly, and it is INTERMITTENT by nature: it fires when
# a selected suite touches a tracked file inside the run window. The witness is now the CONTENT of every tracked
# path (arm 8 below is the red-first arm for it, and arms 3/5/6 record what that gives up: the two ends of the run
# being content-equal is the WHOLE test, so a write fully reverted inside the run is no longer witnessed).
#
# SELF-CONTAINED: needs no part of the fleet suite, and uses its own heavy queue with 2 slots so it can never
# queue behind the merger's landing. A gate that queues forever is not a test, so the wait is bounded and a
# premise that cannot be met SKIPS LOUDLY rather than silently waiting.
set -uo pipefail

ROOT=$(mktemp -d /tmp/fleet-arx8.XXXXXX)
cleanup() { rm -rf "$ROOT"; }
trap cleanup EXIT

PASS=0; FAIL=0
pass() { echo "  ok   $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL $1: $2"; FAIL=$((FAIL + 1)); }
skip() { echo "  SKIP $1: $2"; }

HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
CHECK="${CHECK_OVERRIDE:-$HERE/bin/fleet-check}"
export FLEET_HEAVY_DIR="$ROOT/heavy"; mkdir -p "$FLEET_HEAVY_DIR"
export FLEET_HEAVY_SLOTS=2          # private slots: never contend with (or queue behind) a real gate
export FLEET_LANE="arx8-test"       # a fixture's notification must not reach a real lane

# fleet-c050: A curl STAND-IN THAT CAN HOLD THE NOTIFICATION POST OPEN, so the ORDER in which bin/fleet-check
# publishes the terminal .state and .witnessed can be asserted WITHOUT depending on machine speed. The defect
# it guards: fleet-check writes the terminal state, THEN posts the notification (curl -m 20), and used to
# write .witnessed only after the POST returned, so a reader that stops polling at `state != RUNNING` - which
# is what the loop in run_arm below does, and what a lane waiting on a gate does - could find the FINAL state
# published while .witnessed was still absent. Whether that happened depended on how slow the POST was, which
# is why the arm it broke failed variably and passed when run alone: a fixed sleep in a test is a coin flip on
# a busy machine. With FLEET_CHECK_TEST_HOLD set the POST blocks until this fixture releases it, so the window
# is open for exactly as long as the assertion needs and no longer. Unset, the stub forwards to the real curl,
# so every other arm behaves exactly as before.
mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
if [ -n "${FLEET_CHECK_TEST_HOLD:-}" ]; then
  i=0
  # Bounded (20s, 0.1s steps) so a fixture that dies cannot wedge a detached worker forever.
  while [ ! -f "$FLEET_CHECK_TEST_HOLD" ] && [ "$i" -lt 200 ]; do sleep 0.1; i=$((i+1)); done
  exit 0
fi
[ -x /usr/bin/curl ] && exec /usr/bin/curl "$@"
exit 0
STUB
chmod +x "$ROOT/bin/curl"
export PATH="$ROOT/bin:$PATH"

# marker_state LOG MARKER -> 0 the log is readable AND carries the marker; 1 the log is readable and does NOT;
# 2 the log cannot be read at all. agents-vl8c: 1 and 2 are DIFFERENT ANSWERS and must never be collapsed into
# "check somewhere else", because the only somewhere else is the launcher's line naming the command.
marker_state() {
  local log="${1:-}" marker="$2"
  [ -n "$log" ] && [ -r "$log" ] || return 2
  grep -q -- "$marker" "$log" 2>/dev/null && return 0
  return 1
}

# run_arm NAME EXPECTED_STATE CHECK_FAST_CMD MARKER [EXTERNAL_TARGET] [HOLD_FILE]
# Builds a clean repo, runs a fast gate whose command does something to the tree, and prints the verdict.
# HOLD_FILE, when given, freezes the gate's notification POST until this function releases it (fleet-c050).
run_arm() {
  local name="$1" expected="$2" cmd="$3" marker="$4" external_target="${5:-}" hold="${6:-}"
  if [ -n "$hold" ]; then export FLEET_CHECK_TEST_HOLD="$hold"; else unset FLEET_CHECK_TEST_HOLD; fi
  local T R rec state tree_before tree_after
  T=$(mktemp -d "$ROOT/arm.XXXXXX"); R="$T/repo"
  git init -q -b main "$R"
  git -C "$R" config user.email test@example.com
  git -C "$R" config user.name "tree stability test"
  if [ -n "$external_target" ]; then
    # fleet-sohq: a TRACKED SYMLINK whose target lives OUTSIDE the repo. The link's own metadata does not move
    # when the target's content does, so witnessing the link alone is blind to it.
    printf 'original' > "$external_target"
    ln -s "$external_target" "$R/input"
  else
    printf 'original' > "$R/input"
  fi
  git -C "$R" add input
  git -C "$R" commit -q -m init
  tree_before=$(git -C "$R" rev-parse 'HEAD^{tree}')

  export HOME="$T/home"
  mkdir -p "$HOME/.fleet"
  { echo "CHECK_FAST_CMD='$cmd'"; echo "CHECK_FAST_TIMEOUT=90"; } > "$HOME/.fleet/check.conf"

  ( cd "$R" && bash "$CHECK" --fast ) > "$T/out" 2>&1 || true

  # fleet-c050: POLL THE CONDITION AT A QUANTUM THAT DOES NOT COST A SECOND PER ARM. This was
  # `for _ in $(seq 1 90) ... sleep 1`: a 90s ceiling with a 1s quantum, so EVERY arm paid up to a second of
  # purely self-inflicted latency and the suite could not finish faster than its arm count in seconds
  # (measured: six arms at ~1.1s each, of which ~0.5s was this quantum). The CEILING IS UNCHANGED at 90s
  # (450 x 0.2s) - only the resolution is finer, so this is strictly more responsive and can never wait
  # longer. It also makes the guard STRICTER rather than weaker: the record is read closer to the instant its
  # terminal state is published, which is the very window arm 7 exists to test.
  rec=""
  for _ in $(seq 1 450); do
    rec=$(ls "$HOME"/.fleet/checks/*.fast.json 2>/dev/null | head -1 || true)
    if [ -n "$rec" ]; then
      state=$(jq -r '.state // "?"' "$rec" 2>/dev/null || echo "?")
      [ "$state" != "RUNNING" ] && break
    fi
    sleep 0.2
  done
  tree_after=$(git -C "$R" rev-parse 'HEAD^{tree}')

  if [ -z "$rec" ] || [ -z "$state" ]; then
    skip "$name" "PREMISE NOT MET: no record produced (gate may not have run)"
    if [ -n "$hold" ]; then : > "$hold"; fi   # let a held POST finish so no detached worker outlives the fixture
    return 0
  fi
  state=$(jq -r '.state // "?"' "$rec")
  local recorded_tree reason status_line
  recorded_tree=$(jq -r '.tree // "?"' "$rec")
  reason=$(jq -r '.state_reason // ""' "$rec")
  status_line=$(git -C "$R" status --porcelain | tr '\n' ' ')

  # THE PRECONDITION IS ASSERTED BEFORE THE CONSEQUENCE: a run that never changed anything proves nothing,
  # and must NOT be printed as a pass. (A test that can pass because the job never ran is the defect this
  # family of beads exists to remove.) The round trip needs its OWN premise, because by design it leaves the
  # tree AND the status IDENTICAL - so for that arm the only evidence that the premise was met is the
  # command's own marker in the log, and an earlier version of this file skipped exactly the arm it exists to
  # prove. A premise assertion that cannot see its own arm is worse than none: it reads as coverage.
  # agents-bp6m: THE PREMISE IS READ FROM THE GATE'S LOG, NOT FROM THE LAUNCHER'S OUTPUT. The launcher's stdout
  # is the 'started the FAST gate for <sha> (`<command>`, bound Ns)' line, so it contains the COMMAND TEXT - and a
  # marker that appears in the command therefore matched $T/out for every arm whose command echoed its marker
  # literally, satisfying the premise without the command ever having run. Measured while adding arm 8: a
  # persistent-symlink arm whose marker was produced by command substitution (echo gate-observed-$(cat input)) had
  # to SKIP, while arms whose marker was a literal word in the command never verified anything. The record names the
  # log, which is where the command's own output actually goes.
  #
  # agents-vl8c (REVIEW FAILURE, FIXED): THE FIRST VERSION OF THIS FIX KEPT $T/out AS A FALLBACK AND SO REOPENED
  # THE SAME HOLE ONE BRANCH OVER. When the log was readable but did NOT carry the marker, the expression fell
  # through to the launcher text - which contains the command - and read "the marker is absent from the evidence" as
  # "the marker is present somewhere else". The reviewer drove it: a readable gate log reading 'fast-gate: passed'
  # with a launcher line naming the marker made prem_seen=1 with no marker in the log at all, so a same-bytes arm
  # could certify a premise its command never met. TWO STATES, NEVER COLLAPSED: the log is readable and carries the
  # marker; the log is readable and does NOT (premise not met, and NO fallback); the log cannot be read (its own
  # answer, also with no fallback, because the only other text available is the command itself). A fallback that
  # turns absence into presence is the defect class, not the fix for it.
  local prem_log prem_state
  prem_log=$(jq -r '.log // ""' "$rec" 2>/dev/null)
  marker_state "$prem_log" "$marker"; prem_state=$?
  if [ "$name" != "clean-run" ] && [ "$tree_before" = "$tree_after" ] && [ -z "$status_line" ] \
     && [ "$prem_state" -ne 0 ]; then
    case "$prem_state" in
      1) skip "$name" "PREMISE NOT MET: the worktree never changed and the gate's own log carries no '$marker', so nothing shows the command ran" ;;
      2) skip "$name" "PREMISE NOT MET: cannot read the log the record names, so the command's output cannot be established (there is deliberately NO fallback to the launcher's output - that text contains the COMMAND)" ;;
    esac
    if [ -n "$hold" ]; then : > "$hold"; fi
    return 0
  fi

  # fleet-sohq (2): THE RECORD MUST CARRY WHAT WAS WITNESSED, so a PASS can never be read as an unqualified
  # claim. This is the assertion for the second half of that change and it is red on the reviewed tip.
  local witnessed; witnessed=$(jq -r '.witnessed // ""' "$rec" 2>/dev/null)
  if [ -n "$witnessed" ]; then
    pass "$name: the record names what it witnessed"
  else
    fail "$name: the record carries no witnessed scope" "state=$state"
  fi
  # agents-bp6m: THE BOUND IS ASSERTED, NOT MERELY DOCUMENTED. Witnessing CONTENT means a write fully reverted
  # inside the run is outside the witness, and a reader must not be able to read PASS as "no byte ever changed".
  # A scope that silently lost that clause would be the false-green shape this file exists to catch, so it is
  # checked here for EVERY arm (the scope is global) rather than in one test of its own.
  if grep -qi "fully reverted\|round trip inside the run" <<<"$witnessed"; then
    pass "$name: the witnessed scope states the content witness's bound"
  else
    fail "$name: the witnessed scope does not state the round-trip bound" "witnessed=[$witnessed]"
  fi

  if [ "$state" = "$expected" ]; then
    pass "$name: verdict recorded $expected (tree=${recorded_tree:0:8} status=[${status_line% }])"
  else
    fail "$name: expected $expected" "state=$state tree=${recorded_tree:0:8} actual=${tree_after:0:8} status=[${status_line% }] reason=$reason"
  fi

  # fleet-c050: release a held POST so the detached worker can finish (and write .done) instead of being left
  # to time out against a directory the fixture's EXIT trap is about to delete.
  if [ -n "$hold" ]; then : > "$hold"; fi
}

# agents-vl8c: THE RULE ITSELF, ASSERTED BEFORE THE ARMS THAT DEPEND ON IT. These three cases are the reviewer's
# scratch scenario and its neighbours, run directly so that a regression in marker_state cannot be masked by an
# arm's other evidence. The middle case is the one that failed review: a READABLE log WITHOUT the marker, plus a
# launcher string that contains the command (and therefore the marker), must NOT read as "found".
vl8c_log="$ROOT/vl8c.log"; printf 'fast-gate: passed\n' > "$vl8c_log"
marker_state "$vl8c_log" rewrote-identical-bytes; vl8c_absent=$?
if [ "$vl8c_absent" = 1 ]; then
  pass "premise rule: a readable log WITHOUT the marker is 'absent' (1), not satisfied from the launcher text"
else
  fail "premise rule: a readable log without the marker was not reported as absent" "state=$vl8c_absent launcher='started gate (exit 0; echo rewrote-identical-bytes)'"
fi
marker_state "$ROOT/no-such-log.$$" rewrote-identical-bytes; vl8c_unreadable=$?
if [ "$vl8c_unreadable" = 2 ]; then
  pass "premise rule: an unreadable log is its own answer (2), never a silent pass"
else
  fail "premise rule: an unreadable log was not distinguished from a missing marker" "state=$vl8c_unreadable"
fi
printf 'the marker rewrote-identical-bytes is here\n' > "$vl8c_log"
marker_state "$vl8c_log" rewrote-identical-bytes; vl8c_present=$?
if [ "$vl8c_present" = 0 ]; then
  pass "premise rule: a log that carries the marker is 'present' (0)"
else
  fail "premise rule: a log carrying the marker was not reported as present" "state=$vl8c_present"
fi

# Arm 1: the ORIGINAL defect - another actor COMMITS while the gate runs.
run_arm commit-mid-run STALE 'echo work; echo two >> input; git commit -q -am mid-run-commit' work
# Arm 2: fleet-b5yb - a WORKING-TREE mutation with NO commit. HEAD^{tree} cannot see this; the content
# fingerprint does. The reviewer's recipe, verbatim.
run_arm mutate-no-commit STALE 'printf corrupt > input; echo gate-observed-$(cat input)' gate-observed-corrupt
# Arm 3: fleet-b5yb - a ROUND TRIP A->B->A. THIS ARM CHANGED ITS EXPECTATION WITH agents-bp6m and the change is
# the point: it asserted STALE while the fingerprint carried nsec ctime, because ctime advanced on the write. With
# the fingerprint limited to CONTENT the two readings are equal by construction, so the round trip is NOT
# witnessed - PASS is now the honest expected state, and the assertion that keeps it honest is the BOUND check
# above, which requires the record's own scope to say so. The arm is kept rather than deleted because deleting it
# would hide a narrowing of the guarantee instead of recording it.
run_arm round-trip PASS 'printf corrupt > input; sleep 7; printf original > input; echo gate-ran' gate-ran
# Arm 5: fleet-iajo - THE REVIEWER'S REPRO, and the one arm whose expectation genuinely had to move with
# agents-bp6m. A round trip that completes inside one interval; it was caught by ctime and by nothing else, because
# the two content readings are equal by construction. Under the content witness it reads PASS, and the bound check
# above is what keeps that from being a silent false green: the record must SAY that a fully reverted write is
# outside what it witnessed. The rest of the arm is unchanged (the restore uses cp, so the bytes are identical
# whatever the fixture committed, making this a genuine round trip rather than a truncation).
run_arm short-round-trip PASS 'cp input /tmp/iajo-orig.$$; printf corrupt > input; echo gate-observed-$(cat input); cp /tmp/iajo-orig.$$ input; rm -f /tmp/iajo-orig.$$; echo flip-finished' flip-finished
# Arm 6: fleet-sohq - THE REVIEWER'S CASE, and agents-bp6m had to keep it alive rather than merely keep it
# passing. This arm used to rewrite the target and RESTORE it, so it passed because ctime moved - the same
# mechanism the content witness removes, which would have left the arm green while the defence it stands for was
# gone. The corruption is now PERSISTENT, so the arm tests what fleet-sohq is actually about: a tracked symlink
# whose target lives outside the repo changes CONTENT, git status stays empty because the link itself is
# unchanged, and the gate must not record a clean verdict for it. `git hash-object` follows the link, so the
# target's bytes are what settles it.
run_arm symlink-target-rewrite STALE 'printf corrupt > input; echo gate-observed-$(cat input)' gate-observed-corrupt "$ROOT/arm6-external-input"
# Arm 7 (fleet-c050): THE PUBLICATION ORDER. bin/fleet-check publishes the terminal verdict BEFORE the
# notification POST and wrote .witnessed only AFTER it, so the reader below - which stops polling as soon as
# `state != RUNNING`, exactly as a lane waiting on a gate does - could read a final state whose .witnessed was
# not yet published. The assertion that catches it is the SAME one every arm makes ('the record names what it
# witnessed'): the defect is in the record's publication order, not in a special reader. The held POST keeps
# the window open until the reader has looked, so this arm is RED on the old order and GREEN once .witnessed is
# published WITH the terminal state - deterministically, whatever the machine is doing.
run_arm delayed-post STALE 'printf corrupt > input; echo gate-observed-$(cat input)' gate-observed-corrupt "" "$ROOT/post-hold"
# Arm 8 (agents-bp6m): THE DEFECT, AS A REWRITE THAT PRODUCES IDENTICAL BYTES. A gate whose suite regenerates a
# tracked file - a formatter, a fixture writer, a test that re-serialises its input - moved nsec ctime without
# changing one byte of content, and the metadata fingerprint called that a mutation, so a run that read the tree
# perfectly recorded STALE and NO VERDICT. This arm is RED on the reviewed tip and GREEN with the content witness,
# and it is the acceptance coord set for this bead: a clean run on a tree whose suites touched tracked files reads
# a genuine verdict rather than STALE. The premise comes from the command's own marker in the log, because a
# same-bytes rewrite leaves the tree and the porcelain identical by design.
run_arm same-bytes-rewrite PASS 'cp input /tmp/bp6m-keep.$$; cp /tmp/bp6m-keep.$$ input; rm -f /tmp/bp6m-keep.$$; echo rewrote-identical-bytes' rewrote-identical-bytes

# Arm 4 (CONTROL): nothing touches the tree - must stay PASS, or the guard fires on healthy runs.
run_arm clean-run PASS 'echo gate work done' 'gate work done'

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

#!/usr/bin/env bash
# Only the MERGER runs the full gate. This is enforced, not merely written down.
#
# WHY (measured 2026-10-11, Paul: "the merger lanes being way too slow and way too aggressive on the
# number of reviews and tests"): across the fleet, 915 of 1781 full-gate runs came from lanes that are NOT
# the merger - 54 of the fleet's 110 hours of gate time. voicebox alone had 166 non-merger full gates on a
# project whose fast gate is 66 s against a 730 s full gate. roles/common.md said implementers run --fast;
# a rule that is only written down gets ignored at volume, so fleet-check now refuses.
#
# Each case gets its OWN commit, because the verdict cache is keyed by commit tree: sharing one tree made
# two cases contend on the same lock (and a "already running" answer is not the thing under test).
set -uo pipefail
# FLEET_CHECK_OVERRIDE runs these same fixtures against another revision of the script under test (the
# repo convention in AGENTS.md): the mutation proof for a placement change is "run the new arms against the
# OLD script and watch the arm written for it go red", and without this knob that proof needs a temporary
# copy of the whole tree rather than one file.
FC=${FLEET_CHECK_OVERRIDE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/fleet-check}
# The manifest producer (fleet-y558r), derived HERE and not inside a case: by the time a case runs, the cwd is
# $T and a relative BASH_SOURCE resolves inside the fixture - the same expression is correct only in the same
# context, and $T has no tests/ directory.
FG=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/remote/fast-gate.sh
fails=0
npass=0
pass() { printf '  ok   %s\n' "$1"; npass=$((npass+1)); }
fail() { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/.fleet/checks"
cd "$T" || exit 1
git init -q . && git config user.email t@t && git config user.name t
newtree() {
  echo "$1" > f.txt
  for _ in $(seq 1 30); do
    if git add f.txt 2>/dev/null && git commit -qm "$1" 2>/dev/null; then return 0; fi
    sleep 0.2
  done
  git add f.txt && git commit -qm "$1"
}

# The gate commands write a marker that can only come from a real run, plus a per-run marker file, so a
# refusal cannot be mistaken for a run (the refusal message QUOTES the command it would have run).
printf 'CHECK_CMD="echo RAN_FULL_MARKER"\nCHECK_FAST_CMD="echo RAN_FAST_MARKER"\n' > "$T/.fleet/check.conf"

# fleet-mpvk6 (P2): EVERY ARM BELOW WAITS FOR A GATE TO LEAVE A TERMINAL STATE, AND EVERY ONE OF THOSE GATES IS
# DISPATCHED THROUGH fleet-heavy - the same single heavy slot the merger's full gate takes. Without this the
# suite is a measurement of how busy the fleet is, not of whether fleet-check works: holding /tmp/fleet-heavy for
# one command turned arm (i) into 'got RUNNING' and the suite into 19/23 (measured on dd2eaad, 2026-10-15T00:2xZ,
# `fleet-heavy sleep 70` in the background), while the same tree gated 207s/0s wait minutes earlier. A test that
# reads machine state makes YOUR suite read red for someone else's reason, so the queue direction is pinned HERE
# and the queue implementation keeps its own suite (fleet-heavy-markers).
mkdir -p "$T/heavy"; export FLEET_HEAVY_DIR="$T/heavy"

# Wait for an async gate to leave a record, then report the command it recorded.
# The fast record is keyed <tree>.fast.json (the kind is part of the cache key), so the suffix is an
# argument - looking for the wrong file is a test bug, not a gate failure.
await_record() { # await_record <tree> [suffix]
  local f="$T/.fleet/checks/$1${2:-}.json" i
  for i in $(seq 1 40); do
    if [ -s "$f" ] && jq -e '.cmd' "$f" >/dev/null 2>&1; then jq -r '.cmd' "$f"; return 0; fi
    sleep 0.5
  done
  echo "NO-RECORD"
}
tree() { git rev-parse 'HEAD^{tree}'; }

# (a) an implementer with no flag: refused, nothing runs, no record
newtree a; tr_a=$(tree)
out=$(HOME="$T" FLEET_LANE=impl-1 timeout 30 bash "$FC" 2>&1); rc=$?
case "$out" in *"FULL gate is the merger's job"*) pass "an implementer is refused the full gate" ;; *) fail "not refused: ${out:0:80}" ;; esac
grep -q '^RAN_FULL_MARKER' <<<"$out" && fail "the refused call actually ran the gate" || pass "a refusal runs nothing"
[ -s "$T/.fleet/checks/$tr_a.json" ] && fail "a refusal wrote a verdict record" || pass "a refusal records no verdict"

# (b) the same lane, meaning it: --full runs
newtree b; tr_b=$(tree)
HOME="$T" FLEET_LANE=impl-1 timeout 40 bash "$FC" --full >/dev/null 2>&1
cmd=$(await_record "$tr_b")
case "$cmd" in *RAN_FULL_MARKER*) pass "--full runs the full gate when the lane means it" ;; *) fail "--full did not run it (recorded: $cmd)" ;; esac

# (c) the merger runs it by default
newtree c; tr_c=$(tree)
HOME="$T" FLEET_LANE=merger timeout 40 bash "$FC" >/dev/null 2>&1
cmd=$(await_record "$tr_c")
case "$cmd" in *RAN_FULL_MARKER*) pass "the merger runs the full gate by default" ;; *) fail "the merger was refused (recorded: $cmd)" ;; esac

# (i) fleet-51b4: A REFUSAL MUST NOT DENY A READ THAT RUNS NOTHING. The lane guard used to fire BEFORE the
# cached-verdict path, so the SAME TREE answered a different thing depending on who asked: 'PASS (cached)'
# rc 0 for the merger, rc 2 'the FULL gate is the merger's job' for an implementer - the identical question,
# two answers. A project whose own tests drive the deployed entrypoint went RED for implementer lanes and
# GREEN for the merger's (agents-factory measured exactly that on a pristine worktree, 2026-10-12, and pinned
# FLEET_LANE as a workaround), so the guard now sits where a RUN would start.
# THE ARMS RUN HERE, BEFORE (d)'s newtree(), ON PURPOSE: a bare invocation answers about HEAD's tree, and the
# record is written STALE if HEAD moves while the worker runs (fleet-arx8, measured in this fixture: the
# records the cases above leave are STALE, which is why they can only assert on `.cmd`). So this pair waits
# for case (c)'s run to settle into a SERVABLE state on its own tree, then asks it from two lanes - and
# starts no new gate: the point is the same tree answering the same way twice.
rec_c="$T/.fleet/checks/$tr_c.json"
st_c=""
for _ in $(seq 1 60); do
  st_c=$(jq -r '.state // ""' "$rec_c" 2>/dev/null || echo "")
  [ -n "$st_c" ] && [ "$st_c" != RUNNING ] && break
  sleep 0.5
done
[ "$st_c" = PASS ] && pass "case (c)'s run settled as a servable PASS on its own tree" \
  || fail "arm (i) needs a servable PASS for $tr_c and got '${st_c:-none}' - STALE here means the fixture moved HEAD mid-run (fleet-arx8), which is a fixture fact, not a guard verdict"
out=$(HOME="$T" FLEET_LANE=merger timeout 30 bash "$FC" 2>&1); rc=$?
case "$out" in
  *"PASS (cached)"*) pass "the merger re-reads the verdict it produced without re-running (rc=$rc)" ;;
  *) fail "the merger did not get its own cached PASS: ${out:0:90}" ;;
esac
out=$(HOME="$T" FLEET_LANE=impl-1 timeout 30 bash "$FC" 2>&1); rc=$?
case "$out" in
  *"PASS (cached)"*) pass "the SAME tree gives an implementer the same cached verdict, and starts no run (fleet-51b4, rc=$rc)" ;;
  *) fail "an implementer was refused a read that runs nothing (rc=$rc): ${out:0:90}" ;;
esac

# (j) fleet-51b4: A STOP SIGNALS A RUNNING RUN, NOT A FINISHED ONE. `--stop` used to read `.pid` and remove
# the record unconditionally, so stopping a tree whose gate had PASSED deleted the cached PASS and signalled a
# pid that may since have been reused. That was survivable while only the merger could reach --stop; now every
# lane can, so the state decides. MUTATION PROOF: restore the unconditional rm and this arm goes red.
out=$(HOME="$T" FLEET_LANE=impl-1 timeout 30 bash "$FC" --stop 2>&1); rc=$?
[ "$rc" -eq 0 ] && pass "--stop is reachable for a non-merger lane (it starts no gate, rc=$rc)" || fail "--stop refused for a non-merger (rc=$rc)"
st_c2=$(jq -r '.state // "GONE"' "$rec_c" 2>/dev/null || echo GONE)
[ "$st_c2" = PASS ] && pass "and the cached PASS survives it (a stop must not delete a verdict)" \
  || fail "--stop deleted a finalized verdict - the shared tree's record is now $st_c2"

# THE OTHER DIRECTION, IN THE SAME PLACE: the same lane on a tree with NO record is still refused, and still
# starts nothing - so the arm above cannot pass because the guard quietly stopped firing.
newtree i; tr_i=$(tree)
out=$(HOME="$T" FLEET_LANE=impl-1 timeout 30 bash "$FC" 2>&1); rc=$?
case "$out" in *"FULL gate is the merger's job"*) pass "the CONTROL: the same lane is STILL refused a tree with no record" ;; *) fail "an ungated tree was not refused: ${out:0:90}" ;; esac
grep -q '^RAN_FULL_MARKER' <<<"$out" && fail "the refused call ran the gate" || pass "and that refusal still runs nothing"
[ -s "$T/.fleet/checks/$tr_i.json" ] && fail "the refusal wrote a record" || pass "and the refusal still records no verdict"

# (d) --fast is never blocked
newtree d; tr_d=$(tree)
HOME="$T" FLEET_LANE=impl-1 timeout 40 bash "$FC" --fast >/dev/null 2>&1
cmd=$(await_record "$tr_d" .fast)
case "$cmd" in *RAN_FAST_MARKER*) pass "--fast runs for any lane" ;; *) fail "--fast was blocked (recorded: $cmd)" ;; esac

# (e) no fast tier configured: allowed, but said out loud - a missing-tier defect, not a lane's fault
printf 'CHECK_CMD="echo RAN_FULL_MARKER"\n' > "$T/.fleet/check.conf"
newtree e; tr_e=$(tree)
out=$(HOME="$T" FLEET_LANE=impl-1 timeout 30 bash "$FC" 2>&1)
case "$out" in *"missing-tier defect"*) pass "with no fast tier it runs the full gate and says why" ;; *) fail "no missing-tier note: ${out:0:80}" ;; esac

# (f) check.conf has CHECK_FAST_CMD but no CHECK_CMD (auto-detected fallback): implementer is still refused (fleet-4n1n)
printf 'CHECK_FAST_CMD="echo RAN_FAST_MARKER"\n' > "$T/.fleet/check.conf"
printf '{"name":"x","scripts":{"test":"echo RAN_AUTODETECTED_FULLGATE"}}' > package.json
git add package.json && git commit -qm "add package.json for auto-detect"
newtree f; tr_f=$(tree)
out=$(HOME="$T" FLEET_LANE=impl-1 timeout 30 bash "$FC" 2>&1); rc=$?
case "$out" in *"FULL gate is the merger's job"*) pass "an implementer is refused even when CHECK_CMD is auto-detected (fleet-4n1n)" ;; *) fail "auto-detected full gate was not refused: ${out:0:80}" ;; esac
[ -s "$T/.fleet/checks/$tr_f.json" ] && fail "auto-detected full gate wrote a record" || pass "refusal of auto-detected full gate records no verdict"

# (k) fleet-a2uua, THE WITNESS FLOOR, measured on the extracted functions instead of through a stub: this
# witness is content-addressed, so a write that is REVERTED and a write that produces IDENTICAL BYTES are both not
# events - while a real content change is (arm (l) below). That floor is what lets the ladder demote on a moved
# start/in-slot pair without re-introducing the false STALE the predecessor bead removed, and it is the guarantee
# .witnessed states. (The end-to-end version of this arm - a gate whose dependency step writes and reverts a
# tracked file, PASS here and STALE before - is measured in fleet-a2uua with /tmp/repro-a2uua.sh.)
witness_funcs_k=$(awk '/^worktree_digest\(\) \{/{f=1} f{print} /^export -f witness_run_start/{exit}' "$FC")
W1=$(mktemp -d)
( cd "$W1" && git init -q . && git config user.email t@t && git config user.name t \
  && printf 'safe\n' > input && git add input && git commit -qm base \
  && eval "$witness_funcs_k" 2>/dev/null
  base=$(worktree_digest)
  printf 'perturbation\n' >> input; git checkout -- input 2>/dev/null            # write, fully reverted
  after_revert=$(worktree_digest)
  cp input keep; mv keep.tmp input 2>/dev/null || true
  cat input > tmp && mv tmp input                                                # rewrite, identical bytes
  after_identical=$(worktree_digest)
  printf 'malicious\n' > input                                                   # a real content change
  after_real=$(worktree_digest)
  [ "$after_revert" = "$base" ] && echo REVERT_SILENT || echo REVERT_SEEN
  [ "$after_identical" = "$base" ] && echo IDENTICAL_SILENT || echo IDENTICAL_SEEN
  [ "$after_real" != "$base" ] && echo REAL_SEEN || echo REAL_BLIND ) > "$W1/out" 2>/dev/null
  for v in REVERT_SILENT IDENTICAL_SILENT REAL_SEEN; do
    grep -qx "$v" "$W1/out" && pass "witness floor: $v" || fail "witness floor: got $(tr '\n' ' ' < "$W1/out")"
  done
  rm -rf "$W1"

# (l) fleet-wclc2, THE INSTRUMENT HALF: the witness must SEE a content change that the index cannot. Extracted
# from the source rather than re-implemented, and run on a scratch repo, so this arm needs no gate, no queue and
# no PATH stub (the end-to-end run - a pre-slot change on an assume-unchanged path recorded PASS before this
# branch and STALE after it - is measured in the bead with /tmp/repro-wclc2.sh, both flags, and is not repeated
# here because the dependency step that creates that window cannot be reached deterministically from a suite).
witness_funcs=$(awk '/^worktree_digest\(\) \{/{f=1} f{print} /^export -f witness_run_start/{exit}' "$FC")
[ -n "$witness_funcs" ] && pass "the witness functions were extracted from $FC" || fail "the witness functions could not be extracted from $FC"
W2=$(mktemp -d)
( cd "$W2" && git init -q . && git config user.email t@t && git config user.name t \
  && printf 'safe\n' > input && git add input && git commit -qm base \
  && eval "$witness_funcs" 2>/dev/null
  pre=$(worktree_digest)
  for flag in --assume-unchanged --skip-worktree; do
    git update-index "$flag" input 2>/dev/null
    printf 'malicious\n' > input
    post=$(worktree_digest)
    por=$(git status --porcelain --untracked-files=no 2>/dev/null | grep -c .)
    idx=$(git diff HEAD 2>/dev/null | grep -c .)
    if [ "$post" != "$pre" ]; then echo "SEEN $flag $por $idx"; else echo "BLIND $flag $por $idx"; fi
    git update-index --no-assume-unchanged input 2>/dev/null; git update-index --no-skip-worktree input 2>/dev/null
    printf 'safe\n' > input
  done ) > "$W2/out" 2>/dev/null
  while read -r verdict flag por idx; do
    [ "$verdict" = SEEN ] && pass "the content witness sees the change porcelain cannot: $flag (porcelain $por, diff $idx)" \
      || fail "the witness is BLIND to a content change on $flag while porcelain and the index show nothing"
    [ "$por" = 0 ] && [ "$idx" = 0 ] && pass "and the index really is blind to it ($flag): porcelain and diff empty" \
      || fail "$flag: the index was NOT blind (porcelain=$por diff=$idx), so this arm would prove nothing"
  done < "$W2/out"
  rm -rf "$W2"

# (m) fleet-7qqab: A MISSING IN-SLOT SAMPLE MUST NOT PRODUCE A VERDICT. Every demotion used to be guarded by
# [ -n "$digest_run" ], so an EMPTY sample skipped the comparisons and PASS stood on the weaker pre-queue
# witness: the degraded instrument was the permissive one, and a warning in a log is not a state. The ladder is
# EXTRACTED from the source rather than re-implemented, so this arm fails if the ladder changes shape, and it
# needs no gate, no queue and no machine state.
ladder=$(awk '/^  if \[ -n "\$tree_after" \] && \[ "\$tree_after" != "\$tree" \]; then$/{f=1} f{print} f&&/^  fi$/{exit}' "$FC")
[ -n "$ladder" ] && pass "the in-slot ladder was extracted from $FC" || fail "the in-slot ladder could not be extracted from $FC"
ladder_case() { # ladder_case <digest_run|UNSET> <digest_start> <digest_end> <run_dirty>
  ( st=PASS; state_reason=""; tree=T; tree_after=T
    digest_start="$2"; digest_end="$3"; run_dirty="$4"
    if [ "$1" = UNSET ]; then unset digest_run; else digest_run="$1"; fi
    eval "$ladder"
    printf '%s|%s' "$st" "$state_reason" )
}
r=$(ladder_case UNSET A A 0)
case "$r" in PASS*) pass "ladder control: an UNSET sample (the extracted-ladder case, not a gate run) still uses the legacy comparison" ;; *) fail "ladder: unset sample with agreeing start/end gave ${r%%|*}" ;; esac
r=$(ladder_case UNSET A B 0)
case "$r" in STALE*) pass "ladder control: unset sample with differing start/end is STALE (legacy path intact)" ;; *) fail "ladder: legacy path gave ${r%%|*}" ;; esac
r=$(ladder_case "" A A 0)
case "$r" in STALE*) pass "ladder: an EMPTY in-slot sample is not a verdict even when start and end agree (fleet-7qqab)" ;; *) fail "ladder: empty sample gave ${r%%|*}" ;; esac
r=$(ladder_case "" "" "" 0)
case "$r" in STALE*) pass "ladder: an empty sample with an empty start is not a verdict either (fleet-7qqab ii)" ;; *) fail "ladder: doubly-empty gave ${r%%|*}" ;; esac
r=$(ladder_case D D D 0)
case "$r" in PASS*) pass "ladder control: agreeing samples on a clean tree still PASS" ;; *) fail "ladder: clean agreeing case gave ${r%%|*}" ;; esac
r=$(ladder_case D S D 0)
case "$r" in STALE*queued*) pass "ladder: a start sample differing from the in-slot sample is STALE (the fifth window, fleet-wclc2)" ;; *) fail "ladder: pre-run content change gave ${r%%|*}" ;; esac
r=$(ladder_case D D D 2)
case "$r" in STALE*) pass "ladder control: a tree dirty at invocation is STALE" ;; *) fail "ladder: dirty case gave ${r%%|*}" ;; esac

# (n) fleet-28fzw: A FORCED FAILURE OF THE TERMINAL WRITE MUST PRODUCE BOTH AN INCONCLUSIVE RECORD **AND** A
# NON-PASS NOTIFICATION. Either half alone is satisfiable by the measured bug: the record said INCONCLUSIVE while
# the [check] message - built from the local st/rc - still said "PASS (exit 0)", which is a false green a lane
# would land on. The seam makes the write path fail on purpose, because a failure path nobody can trigger is a
# failure path nobody has tested.
newtree n; tr_n=$(tree)
FLEET_CHECK_BREAK_STATE_WRITE=1 HOME="$T" FLEET_LANE=merger timeout 90 bash "$FC" --fast >/dev/null 2>&1
st_n=""
for _ in $(seq 1 90); do
  st_n=$(jq -r '.state // ""' "$T/.fleet/checks/$tr_n.fast.json" 2>/dev/null || echo "")
  case "$st_n" in PASS|FAIL|STALE|INCONCLUSIVE) break ;; esac
  sleep 0.5
done
[ "$st_n" = INCONCLUSIVE ] && pass "a failed terminal write records INCONCLUSIVE, not RUNNING and not PASS (fleet-28fzw)" \
  || fail "the record says '$st_n' instead of INCONCLUSIVE"
# fleet-1wse0: THE AUDIT LIVES IN THE RECORD NOW, so this arm reads .notified_state/.notified_rc instead of
# grepping the gate log. Both halves are still asserted, because either alone is satisfiable by the measured bug:
# the RECORD must say INCONCLUSIVE, and the state the LANE was told (which the record now carries) must agree and
# must not be PASS. Poll for the field: it is written on the post-POST write, after the terminal state.
nst=""
for _ in $(seq 1 60); do
  nst=$(jq -r '.notified_state // ""' "$T/.fleet/checks/$tr_n.fast.json" 2>/dev/null || echo "")
  [ -n "$nst" ] && break
  sleep 0.5
done
[ "$nst" = INCONCLUSIVE ] && pass "and the state the lane was told agrees with the record: one source of truth" \
  || fail "the notification disagrees with the record: .notified_state='${nst:-<absent>}'"
case "$nst" in
  PASS) fail "the notified state is PASS for an INCONCLUSIVE record - the false green the reviewer measured" ;;
  *) pass "the false-green notification cannot happen: .notified_state is not PASS" ;;
esac
nrc=$(jq -r '.notified_rc // "-"' "$T/.fleet/checks/$tr_n.fast.json" 2>/dev/null)
[ -n "$nrc" ] && pass "and the exit status the lane was told is recorded beside it (.notified_rc=$nrc)" \
  || fail "the notified exit status was not recorded (fleet-1wse0)"

# (g) THE MANIFEST (fleet-y558r): selected suites, exclusions WITH REASONS, the tree it examined, and
# certifiable - asserted on the path that RUNS and on the path that REFUSES.
#
# WHY THIS CASE BUILDS ITS OWN remote/ AND RUNS THE GATE ITSELF: every case above configures CHECK_FAST_CMD in
# $T/.fleet/check.conf and never invokes remote/fast-gate.sh, and $T has no remote/ directory at all. The
# manifest is emitted by that script, and fast-gate resolves its map as "$PWD/remote/check-map.tsv", falling
# back to the REPO's own map - so a case that writes a map but runs the gate from another directory measures a
# tree it did not build and can emit an empty or absent manifest. That was the three-attempt mystery: not a
# broken feature, a fixture that never reached the emitter. This case cd's into the fixture and writes the map
# the gate will actually read.
# FG is derived next to FC at the top of this file, deliberately: see the note there.
mkdir -p "$T/remote" "$T/tests"
printf 'f.txt\tsuite-g\n' > "$T/remote/check-map.tsv"
printf '#!/bin/sh\nexit 0\n' > "$T/tests/suite-g.test.sh"
printf '.fleet/\n.npm/\nnode_modules/\n' > "$T/.gitignore"
echo unrouted > unrouted.txt
# THE .gitignore IS PART OF THE FIXTURE, NOT DECORATION, AND IT IS A FINDING RATHER THAN A CONVENIENCE: the
# manifest's changed set is "uncommitted + untracked, minus ignored", so the gate records written by the cases
# above ($T/.fleet/checks/*, $T/.fleet/check.conf) are UNMAPPED PATHS in a tree that does not ignore them, and
# the control below could never certify. A tree with gate artifacts it does not ignore can never report
# certifiable true - true of the real repo too, which is why it ignores .fleet/.
git add remote tests unrouted.txt .gitignore && git commit -qm "map f.txt to suite-g, ignore .fleet/, add an unrouted file"
tr_g=$(tree)
# BOTH kinds of change at once: f.txt is tracked+modified and IS mapped; unrouted.txt is tracked+modified and is
# NOT. fast-gate treats an unmapped path as a failure even when another path selected a suite (fleet-y2r0), so
# this single run is BOTH the manifest-present-on-a-refusal case and the exclusions-with-reasons case.
printf 'x\n' >> f.txt; printf 'y\n' >> unrouted.txt
out=$(cd "$T" && bash "$FG" --base HEAD 2>&1); rc=$?
man=$(grep -m1 'fast-gate: manifest:' <<<"$out")
if [ -z "$man" ]; then
  fail "the gate emitted no manifest line at all (rc=$rc)"
else
  j="${man#fast-gate: manifest: }"
  [ "$rc" -ne 0 ] && pass "the manifest appears on the REFUSAL path (rc=$rc), not only on a green run" || fail "expected a refusal with an unmapped path, got rc=$rc"
  case "$(jq -r '.selected[0] // ""' <<<"$j")" in
    suite-g) pass "the manifest names the selected suite" ;;
    *) fail "manifest did not name suite-g: $(jq -c .selected <<<"$j")" ;;
  esac
  r=$(jq -r '.excluded[] | select(.path=="unrouted.txt") | .reason' <<<"$j" 2>/dev/null)
  [ -n "$r" ] && pass "the unrouted path is listed WITH A REASON ($r)" || fail "unrouted.txt absent or reasonless: $(jq -c .excluded <<<"$j")"
  [ "$(jq -r .certifiable <<<"$j")" = false ] && pass "certifiable is false when anything was excluded" || fail "certifiable was true with an excluded path"
  [ "$(jq -r .tree <<<"$j")" = "$tr_g" ] && pass "the manifest carries the tree it examined, not a neighbouring one" || fail "manifest tree $(jq -r .tree <<<"$j") != fixture tree $tr_g"
fi
# (h) THE CONTROL: the same fixture with only the MAPPED file changed must certify. Without this the rows above
# would pass against a gate that always says false.
git checkout -- unrouted.txt
# MAKING THE CONTROL'S INPUT DETERMINISTIC, which is the whole job of a control: the cases above this one leave
# untracked artifacts in $T (.fleet/, .npm/_logs/ from HOME="$T"), and every untracked path with no map row is
# a FAILURE by design. So commit everything first, then make EXACTLY ONE new change and assert on that.
git add -A && git commit -qm "commit run artifacts so the control's changed set is exactly what this case chooses"
printf 'z\n' >> f.txt
man=$(cd "$T" && bash "$FG" --base HEAD 2>&1 | grep -m1 'fast-gate: manifest:')
j="${man#fast-gate: manifest: }"
if jq -e '.certifiable == true and (.excluded|length) == 0' <<<"$j" >/dev/null 2>&1; then
  pass "CONTROL: nothing excluded and something selected reports certifiable true"
else
  fail "control did not certify: $(jq -c '{certifiable,excluded}' <<<"$j" 2>/dev/null)"
fi

# The total is DERIVED, not a literal. It was a literal until now, and it was wrong: the suite printed 9 ok
# rows under a "7/7" summary because pass() only printed and never counted. A summary that disagrees with the
# rows above it is the same defect this whole bead family is about - a number that is not derived from the
# thing it claims to describe - so it is counted, not asserted.
echo "fleet-check scope: ${npass}/$((npass+fails))"
[ $fails -eq 0 ]

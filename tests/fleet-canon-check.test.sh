#!/usr/bin/env bash
# fleet-canon-check answers ONE content question about origin/main, and REFUSES to answer at all
# when its own instrument has not just shown it can say yes and no (fleet-5qipu).
#
# WHY THIS SUITE IS SHAPED THIS WAY: the sweep this tool exists for was built on a premise that a
# measurement refuted - of ten `review-failed` beads only two were resolved on main - so the tool's
# entire value is that its NEGATIVE means something. Section 3 is therefore the important one: with
# a control that cannot pass, the tool must exit 2 and print NO verdict at all, because "not on
# main" from an instrument that has not shown it can say "on main" is exactly the false negative
# that cost a lane a turn before (obs-svc's first control attempt reported NOT-on-main for a ref
# that was on main; the loop's parsing was never printed).
#
# Section 9 covers the OTHER way a measurement lies: a command that did not run at all (fleet-boksl).
# `git grep` exits 128 when the path is not in that tree, and flattening that into "0 matches" made a
# `defect-absent` claim read RESOLVED - a fabricated verdict in the expensive direction. The fix is to
# refuse rather than fall back to the other floor, so 9a-9h force the command to fail and assert the
# tool prints an ERROR and NEITHER verdict. Section 2 is the same failure arrived at honestly, through
# a path that is simply not on canon.
#
# Section 5 is the second most important: the tool claims to be read-only, so the claim is tested
# against HEAD, the worktree and every ref rather than asserted in a comment.
#
# Section 6 pins that ancestry is an opt-in probe and never the default test: a bead can be
# resolved by a DIFFERENT branch than the one that fixed it, which is the very case this exists for.
#
# Every case builds a throwaway repo with its own bare origin. The fleet's real canon is never read
# except in section 7, which only checks that the shipped register is well formed - never a verdict,
# because canon moves and a suite that pins main's content turns red for everyone.
set -uo pipefail
TOOL=${FLEET_CANON_CHECK_OVERRIDE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/fleet-canon-check}
fails=0
pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }
has()  { case $1 in *"$2"*) pass "$3" ;; *) fail "$3 (missing: $2)" ;; esac; }
hasnt(){ case $1 in *"$2"*) fail "$3 (unexpected: $2)" ;; *) pass "$3" ;; esac; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

mkfixture() { # <dir> - a repo whose origin/main carries both controls plus one defect shape
  local d=$1
  git init -q --bare "$d/origin.git"
  git init -q "$d/repo"; git -C "$d/repo" config user.email t@t; git -C "$d/repo" config user.name t
  mkdir -p "$d/repo/bin"
  printf '#!/bin/sh\n# ctl_present_token\n' > "$d/repo/bin/ctl"
  printf 'defect_shape=1\n' > "$d/repo/bin/thing"
  git -C "$d/repo" add -A; git -C "$d/repo" commit -qm one
  git -C "$d/repo" branch -M main
  git -C "$d/repo" remote add origin "$d/origin.git"
  git -C "$d/repo" push -q origin main
  git -C "$d/repo" fetch -q origin
}
R=$T/repo; mkfixture "$T"
run() { out=$("$TOOL" --repo "$1" --control-present bin/ctl ctl_present_token --control-absent bin/thing absent_token "${@:2}" 2>&1); rc=$?; }

echo "1. a verdict is printed, and the controls are printed with it"
run "$R" --present bin/ctl ctl_present_token
[ "$rc" = 0 ] && pass "1a exit 0" || fail "1a exit $rc"
has "$out" RESOLVED-ON-MAIN "1b a fix symbol that is on canon reads RESOLVED"
has "$out" CONTROL-OK "1c the instrument asserted it can say yes and no"
run "$R" --present bin/thing no_such_fix_token
has "$out" STILL-PRESENT-ON-MAIN "1d a fix symbol that is not there reads STILL-PRESENT"
run "$R" --absent bin/thing absent_token
has "$out" RESOLVED-ON-MAIN "1e absent defect text reads RESOLVED (the shape is gone)"
run "$R" --absent bin/thing defect_shape
has "$out" STILL-PRESENT-ON-MAIN "1f defect text still present reads STILL-PRESENT"
run "$R" --exists bin/ctl; has "$out" RESOLVED-ON-MAIN "1g an existing file reads RESOLVED"
run "$R" --exists bin/nope; has "$out" STILL-PRESENT-ON-MAIN "1h a missing file reads STILL-PRESENT"

echo "2. a path that is not on canon is UNMEASURABLE, and the tool refuses rather than guessing"
# fleet-boksl: git grep exits 128 for a path that is not in that tree, which is NOT the same answer as
# "no matches". Reading it as zero once made a defect-absent claim report RESOLVED-ON-MAIN.
run "$R" --present remote/never-existed.sh anything
[ "$rc" = 2 ] && pass "2a exit 2" || fail "2a exit $rc, wanted 2"
has "$out" ERROR "2b it prints an ERROR"
hasnt "$out" RESOLVED-ON-MAIN "2c no invented RESOLVED"
hasnt "$out" STILL-PRESENT-ON-MAIN "2d and no invented STILL-PRESENT either"
run "$R" --absent remote/never-existed.sh anything
hasnt "$out" RESOLVED-ON-MAIN "2e the EXPENSIVE direction is refused (defect-absent on a file main never had)"
hasnt "$out" STILL-PRESENT-ON-MAIN "2f with no fabricated floor to fall back to"

echo "3. a control that cannot pass REFUSES to give a verdict - the point of the tool"
out=$("$TOOL" --repo "$R" --control-present bin/ctl no_such_control_token \
        --control-absent bin/thing absent_token --present bin/ctl ctl_present_token 2>&1); rc=$?
[ "$rc" = 2 ] && pass "3a exit 2 on CONTROL-FAILURE" || fail "3a exit $rc, wanted 2"
has "$out" CONTROL-FAILURE "3b it says the instrument failed"
hasnt "$out" RESOLVED-ON-MAIN "3c NO verdict is printed"
hasnt "$out" STILL-PRESENT-ON-MAIN "3d not even the negative one"
out=$("$TOOL" --repo "$R" --control-present bin/ctl ctl_present_token \
        --control-absent bin/thing defect_shape --absent bin/thing absent_token 2>&1); rc=$?
[ "$rc" = 2 ] && pass "3e an absent-control that IS present also refuses" || fail "3e exit $rc, wanted 2"
hasnt "$out" RESOLVED-ON-MAIN "3f and prints no verdict either"

echo "4. the register is read row by row and counted"
{
  printf '# a comment line must be skipped\n'
  printf 'aa\tfix-present\tbin/ctl\tctl_present_token\tREMOVE-LABEL\tfix is on canon\n'
  printf 'bb\tdefect-absent\tbin/thing\tabsent_token\tREMOVE-LABEL\tdefect is gone\n'
  printf 'cc\tpath-present\tbin/ctl\t-\tREMOVE-LABEL\twhole file exists\n'
} > "$T/claims.tsv"
run "$R" --table "$T/claims.tsv"
[ "$rc" = 0 ] && pass "4a exit 0" || fail "4a exit $rc"
has "$out" "aa" "4b row aa reported"
has "$out" "bb" "4c row bb reported"
has "$out" "cc" "4d row cc reported"
has "$out" "3 resolved on" "4e the summary counts every resolved row"
has "$out" "0 still outstanding" "4f and counts the outstanding ones"
printf 'dd\tfix-present\tbin/ctl\tctl_present_token\n' > "$T/bad.tsv"
run "$R" --table "$T/bad.tsv"
[ "$rc" = 3 ] && pass "4g a row with no action column is a usage error" || fail "4g exit $rc, wanted 3"
has "$out" "no action column" "4h and it names the missing column"

echo "5. it is read-only: HEAD, worktree and refs are identical afterwards"
before_head=$(git -C "$R" rev-parse HEAD)
before_status=$(git -C "$R" status --porcelain)
before_refs=$(git -C "$R" for-each-ref --format='%(refname) %(objectname)')
run "$R" --table "$T/claims.tsv"; run "$R" --present bin/ctl ctl_present_token
if [ "$(git -C "$R" rev-parse HEAD)" = "$before_head" ] \
   && [ "$(git -C "$R" status --porcelain)" = "$before_status" ] \
   && [ "$(git -C "$R" for-each-ref --format='%(refname) %(objectname)')" = "$before_refs" ]; then
  pass "5a the tool changed nothing"
else
  fail "5a the tool changed the repo it was reading"
fi

echo "6. ancestry is an opt-in probe, never the default test"
run "$R" --present bin/ctl ctl_present_token
hasnt "$out" ancestor "6a no ancestry line unless it is asked for"
run "$R" --ancestor "$(git -C "$R" rev-parse HEAD)" --present bin/ctl ctl_present_token
has "$out" "IS an ancestor" "6b --ancestor reports the positive"
run "$R" --ancestor 0000000000000000000000000000000000000000 --present bin/ctl ctl_present_token
has "$out" "is NOT an ancestor" "6c and reports the negative"

echo "7. the shipped register is well formed (a register, so a broken row is a bug)"
TT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/remote/canon-claims.tsv
if [ -r "$TT" ]; then pass "7a remote/canon-claims.tsv is present"; else fail "7a remote/canon-claims.tsv missing"; fi
bad=$(awk -F'\t' '/^[^#]/ && NF != 6 {printf "%d has %d fields; ", NR, NF}' "$TT")
if [ -z "$bad" ]; then pass "7b every row has 6 fields"; else fail "7b $bad"; fi
badshape=$(awk -F'\t' '/^[^#]/ {print $2}' "$TT" | sort -u | grep -vE '^(fix-present|defect-absent|path-present)$' | tr '\n' ' ')
if [ -z "$badshape" ]; then pass "7c every row uses a known shape"; else fail "7c unknown shape(s): $badshape"; fi
dupe=$(awk -F'\t' '/^[^#]/ {print $1}' "$TT" | sort | uniq -d | tr '\n' ' ')
if [ -z "$dupe" ]; then pass "7d one row per bead"; else fail "7d duplicate bead row(s): $dupe"; fi
printf '  (register rows: %s)\n' "$(grep -c '^[^#]' "$TT")"

echo "8. a canon ref that does not exist is a usage error, not a wrong answer"
out=$("$TOOL" --repo "$R" --canon origin/nope --present bin/ctl ctl_present_token 2>&1); rc=$?
[ "$rc" = 3 ] && pass "8a exit 3" || fail "8a exit $rc, wanted 3"
has "$out" "does not exist" "8b and it says why"

echo "9. a measuring command that FAILS is an error, never an empty result (fleet-boksl)"
REAL_GIT=$(command -v git)
mkdir -p "$T/bin"
cat > "$T/bin/git" <<EOS
#!/usr/bin/env bash
# A git that refuses to MEASURE (grep/cat-file) but still answers the tool's own precondition probe,
# so the failure happens inside the measurement rather than at startup.
for a in "\$@"; do case \$a in grep|cat-file) echo "fatal: simulated measurement failure" >&2; exit 128 ;; esac; done
exec $REAL_GIT "\$@"
EOS
chmod +x "$T/bin/git"
stub() { PATH="$T/bin:$PATH" "$TOOL" --repo "$R" --control-present bin/ctl ctl_present_token --control-absent bin/thing absent_token "$@"; }
out=$(stub --absent bin/thing absent_token 2>&1); rc=$?
[ "$rc" = 2 ] && pass "9a exit 2 when the measurement fails" || fail "9a exit $rc, wanted 2"
has "$out" "did not run" "9b it names the failure instead of reporting zero"
hasnt "$out" RESOLVED-ON-MAIN "9c NO fabricated RESOLVED - the false-green direction"
hasnt "$out" STILL-PRESENT-ON-MAIN "9d NO fabricated STILL-PRESENT either"
out=$(stub --present bin/ctl ctl_present_token 2>&1); rc=$?
[ "$rc" = 2 ] && pass "9e a fix-present claim refuses too" || fail "9e exit $rc, wanted 2"
hasnt "$out" RESOLVED-ON-MAIN "9f with no verdict in either direction"
out=$(stub --controls 2>&1); rc=$?
[ "$rc" = 2 ] && pass "9g an unmeasurable CONTROL is a CONTROL-FAILURE" || fail "9g exit $rc, wanted 2"
has "$out" CONTROL-FAILURE "9h and it says so rather than guessing"
out=$(stub --exists bin/ctl 2>&1); rc=$?
[ "$rc" = 2 ] && pass "9i a failing cat-file refuses" || fail "9i exit $rc, wanted 2"
hasnt "$out" RESOLVED-ON-MAIN "9j with no verdict"
out=$(stub --table "$T/claims.tsv" 2>&1); rc=$?
[ "$rc" = 2 ] && pass "9k a table run whose CONTROLS cannot be measured exits 2" || fail "9k exit $rc, wanted 2"
has "$out" CONTROL-FAILURE "9l and refuses before judging a single row"
printf 'zz\tdefect-absent\tremote/never-existed.sh\tanything\tREMOVE-LABEL\tunmeasurable row\n' > "$T/unmeasurable.tsv"
out=$("$TOOL" --repo "$R" --control-present bin/ctl ctl_present_token --control-absent bin/thing absent_token --table "$T/unmeasurable.tsv" 2>&1); rc=$?
[ "$rc" = 2 ] && pass "9m one unmeasurable ROW in an otherwise-good table exits 2" || fail "9m exit $rc, wanted 2"
has "$out" "unmeasurable" "9n and counts it separately from resolved and outstanding"
has "$out" NO-VERDICT "9o the row gets no verdict"
hasnt "$out" RESOLVED-ON-MAIN "9p rather than being resolved by a command that did not run"

echo
if [ "$fails" -gt 0 ]; then printf 'fleet-canon-check.test.sh: %d FAILED\n' "$fails"; exit 1; fi
printf 'fleet-canon-check.test.sh: all passed\n'

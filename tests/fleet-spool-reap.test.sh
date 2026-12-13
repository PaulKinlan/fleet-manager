#!/usr/bin/env bash
# fleet-2jgv8: the acceptance for bin/fleet-spool-reap is that the PREDICATE is right, not that it deletes.
# The defect being replaced was a global pgrep precondition ("is any bd/dolt/git-fetch producer running anywhere
# on this machine") that is almost always true on a busy fleet VM, so the reaper aborted with zero deletions and
# said nothing useful about it. So this fixture creates fake spools and asserts BOTH directions, which is what
# makes the control able to fail:
#   - an UNHELD spool, older than the age guard, is reaped with --apply and only reported without it;
#   - a HELD spool (a live process with an open fd on it) SURVIVES, in dry run AND with --apply;
#   - a YOUNG unheld spool SURVIVES, because a spool created milliseconds ago is one a writer is about to open;
#   - the summary always prints counts and bytes, and says which condition stopped it when nothing is reapable.
set -u
SRC=${FLEET_SPOOL_REAP_OVERRIDE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/fleet-spool-reap}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0; npass=0
pass() { printf '  ok   %s\n' "$1"; npass=$((npass+1)); }
fail() { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }

[ -x "$SRC" ] || { echo "  FAIL bin/fleet-spool-reap is not executable at $SRC"; exit 1; }

# liveness must not be a blanket pgrep: assert that this tool never consults one, since that IS the defect.
# no pgrep as a COMMAND: comments and message text may name it (the refusal message explains the old failure),
# but nothing in this tool may ask "is some producer alive somewhere" - that predicate is the defect.
grep -v '^[[:space:]]*#' "$SRC" | grep -v '^[[:space:]]*echo ' | grep -q 'pgrep' \
  && fail "the reaper still consults pgrep (outside comments and messages)" \
  || pass "the reaper runs no pgrep: liveness is per entry"

ROOT="$T/spools"; mkdir -p "$ROOT"

# young unheld spool (mtime now) and old unheld spool (mtimes back-dated past the guard)
mkdir -p "$ROOT/nbs-spool-1-young" && printf 'x%.0s' $(seq 1 100) > "$ROOT/nbs-spool-1-young/blob"
mkdir -p "$ROOT/nbs-spool-2-old" && printf 'y%.0s' $(seq 1 500) > "$ROOT/nbs-spool-2-old/blob"
mkdir -p "$ROOT/nbs-spool-3-held" && printf 'z%.0s' $(seq 1 700) > "$ROOT/nbs-spool-3-held/blob"
touch -d '1 hour ago' "$ROOT/nbs-spool-2-old" "$ROOT/nbs-spool-3-held"

# HOLD the third one: a live process with an open file descriptor under it. This is the control - if the tool
# cannot tell this apart from the others, it will delete a spool a writer is using.
( exec 9< "$ROOT/nbs-spool-3-held/blob"; sleep 30 ) &
holder=$!
sleep 0.3

# (1) dry run is the DEFAULT and must delete nothing
out=$("$SRC" --root "$ROOT" --glob 'nbs-spool-*' --max-age 60 2>&1); rc=$?
[ "$rc" = 0 ] && pass "dry run exits 0" || fail "dry run exited $rc: $out"
[ -d "$ROOT/nbs-spool-2-old" ] && pass "dry run deletes nothing (the old unheld spool is still there)" || fail "dry run DELETED an entry"
case "$out" in *"would reap"*"nbs-spool-2-old"*) pass "dry run reports the entry it would reap" ;; *) fail "dry run did not name the reapable entry: $out" ;; esac
case "$out" in *"[dry run]"*) pass "dry run says so in the summary" ;; *) fail "dry run did not label itself: $out" ;; esac
case "$out" in *"1 held"*|*"skipped 1 held"*) pass "the summary counts the HELD entry" ;; *) fail "the summary does not count held entries: $out" ;; esac

# (2) the real run: unheld+old goes, held stays, young stays
out=$("$SRC" --root "$ROOT" --glob 'nbs-spool-*' --max-age 60 --apply 2>&1); rc=$?
[ "$rc" = 0 ] && pass "--apply exits 0" || fail "--apply exited $rc: $out"
[ -d "$ROOT/nbs-spool-2-old" ] && fail "the unheld, old spool was NOT reaped" || pass "an unheld spool past the age guard is reaped"
[ -d "$ROOT/nbs-spool-3-held" ] && pass "THE CONTROL: a spool held by a live process SURVIVES --apply" || fail "a HELD spool was deleted - the predicate is wrong, which is the defect this replaces"
[ -d "$ROOT/nbs-spool-1-young" ] && pass "a YOUNG unheld spool survives (a writer is about to open it)" || fail "a spool younger than --max-age was deleted"
case "$out" in *reaped*) pass "the summary reports what it reaped" ;; *) fail "the summary does not report the reap: $out" ;; esac
case "$out" in *"skipped 1 held"*) pass "and it reports the held count next to it" ;; *) fail "held count missing: $out" ;; esac
case "$out" in *"younger than 60s"*) pass "and the age guard's value, so a silent no-op is impossible" ;; *) fail "age guard not reported: $out" ;; esac

kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null

# (3) EVERYTHING HELD OR YOUNG: the loud path. This is the state the old reaper sat in for a whole night.
out=$("$SRC" --root "$ROOT" --glob 'nbs-spool-*' --max-age 99999 --apply 2>&1); rc=$?
[ "$rc" = 0 ] && pass "a run that reaps nothing still exits 0" || fail "no-reap run exited $rc: $out"
case "$out" in *"nothing reapable"*) pass "and it says WHY nothing was reapable instead of going quiet" ;; *) fail "a no-reap run said nothing useful: $out" ;; esac
case "$out" in *"younger than 99999s"*) pass "naming the condition that stopped it" ;; *) fail "the stopping condition is not named: $out" ;; esac
mkdir -p "$ROOT/other-thing"; touch -d '1 hour ago' "$ROOT/other-thing"
out=$("$SRC" --root "$ROOT" --glob 'no-such-pattern-*' 2>&1)
case "$out" in *"nothing to do"*) pass "an empty match set is reported, not silent" ;; *) fail "empty match set was silent: $out" ;; esac
[ -d "$ROOT/other-thing" ] && pass "and a non-matching entry is never touched (the glob decides the candidate set)" || fail "an entry outside the glob was removed"
case "$out" in *"no entry matched"*) pass "the empty case says what it looked for" ;; *) fail "empty case does not name the pattern: $out" ;; esac

# (3b) HARDER HOLDERS, the shapes a per-entry predicate has to get right and a blanket pgrep never did.
mkdir -p "$ROOT/nbs-spool-6-deep/sub"; printf 'd%.0s' $(seq 1 200) > "$ROOT/nbs-spool-6-deep/sub/blob"
touch -d '2 hours ago' "$ROOT/nbs-spool-6-deep"
( exec 8< "$ROOT/nbs-spool-6-deep/sub/blob"; sleep 30 ) & holder_deep=$!
mkdir -p "$ROOT/nbs-spool-7-unlinked"; printf 'u%.0s' $(seq 1 200) > "$ROOT/nbs-spool-7-unlinked/blob"
touch -d '2 hours ago' "$ROOT/nbs-spool-7-unlinked"
( exec 7< "$ROOT/nbs-spool-7-unlinked/blob"; sleep 30 ) & holder_unlinked=$!
sleep 0.3
rm -f "$ROOT/nbs-spool-7-unlinked/blob"   # the fd keeps the inode; the kernel now reports "<path> (deleted)"
out=$("$SRC" --root "$ROOT" --glob 'nbs-spool-*' --max-age 60 --apply 2>&1)
[ -d "$ROOT/nbs-spool-6-deep" ] && pass "a holder TWO LEVELS DOWN keeps its entry (dir/sub/blob open)" || fail "deleted an entry whose SECOND-level file was open"
[ -d "$ROOT/nbs-spool-7-unlinked" ] && pass "a holder on an UNLINKED file keeps its entry (the (deleted) suffix is stripped before matching)" || fail "deleted an entry whose writer still holds an unlinked file"
kill "$holder_deep" "$holder_unlinked" 2>/dev/null; wait "$holder_deep" "$holder_unlinked" 2>/dev/null

# (3b2) fleet-r256g: THE PATH SHAPE MUST NOT DISABLE THE SAFETY CHECK. The reviewer's repro: a trailing slash or
# a relative --root left the candidate unnormalised while readlink returns canonical paths, so the prefix match
# failed, proc_held said "not held", and HAVE_PROC short-circuited before lsof could catch it - a LIVE HELD spool
# was deleted and reported as "skipped 0 held". Three shapes, all of which a shell completion or a config line
# produces by accident.
for shape in "$ROOT/" "$ROOT//" ; do
  mkdir -p "$ROOT/nbs-spool-9-shape"; printf 'q%.0s' $(seq 1 300) > "$ROOT/nbs-spool-9-shape/blob"
  touch -d '2 hours ago' "$ROOT/nbs-spool-9-shape"
  ( exec 6< "$ROOT/nbs-spool-9-shape/blob"; sleep 20 ) & sh=$!
  sleep 0.3
  out=$("$SRC" --root "$shape" --glob 'nbs-spool-*' --max-age 60 --apply 2>&1)
  [ -d "$ROOT/nbs-spool-9-shape" ] && pass "a held spool survives --root '$shape' (trailing/duplicated slash)" \
    || fail "DELETED a held spool with --root '$shape' - the path shape disabled the liveness check"
  case "$out" in *"skipped 1 held"*) pass "and it is counted as HELD with --root '$shape' (not as unheld)" ;; *) fail "held count wrong for '$shape': $out" ;; esac
  kill "$sh" 2>/dev/null; wait "$sh" 2>/dev/null
  rm -rf "$ROOT/nbs-spool-9-shape"
done
mkdir -p "$ROOT/nbs-spool-9-rel"; printf 'r%.0s' $(seq 1 300) > "$ROOT/nbs-spool-9-rel/blob"
touch -d '2 hours ago' "$ROOT/nbs-spool-9-rel"
( exec 5< "$ROOT/nbs-spool-9-rel/blob"; sleep 20 ) & sh=$!
sleep 0.3
out=$(cd "$T" && "$SRC" --root spools --glob 'nbs-spool-*' --max-age 60 --apply 2>&1)
[ -d "$ROOT/nbs-spool-9-rel" ] && pass "a held spool survives a RELATIVE --root (resolved to a canonical path first)" \
  || fail "DELETED a held spool with a relative --root"
kill "$sh" 2>/dev/null; wait "$sh" 2>/dev/null
rm -rf "$ROOT/nbs-spool-9-rel"
out=$("$SRC" --root "$T/definitely-not-here" 2>&1); rc=$?
[ "$rc" = 2 ] && pass "a ROOT THAT DOES NOT EXIST refuses (exit 2) instead of reading as 'nothing to do'" || fail "missing root gave exit $rc: $out"

# (3b3) fleet-uli87: THE REAPER MUST NOT BE THE HAZARD. The first version forked readlink per fd per candidate:
# 100 entries took 1m49s of a full core (measured), about nine minutes at the default --max 500, on the 2-vCPU box
# whose heavy queue this tool competes with. This arm is deliberately loose - it catches the O(N*M) shape without
# being a stopwatch: 40 candidates with one holder must finish well inside 25 s.
mkdir -p "$ROOT/perf"; for i in $(seq 1 40); do mkdir -p "$ROOT/perf/nbs-spool-p$i"; printf 'p%.0s' $(seq 1 50) > "$ROOT/perf/nbs-spool-p$i/blob"; done
touch -d '3 hours ago' "$ROOT/perf"/nbs-spool-p*
( exec 4< "$ROOT/perf/nbs-spool-p1/blob"; sleep 30 ) & ph=$!
sleep 0.3
start=$SECONDS
out=$("$SRC" --root "$ROOT/perf" --glob 'nbs-spool-*' --max-age 0 --max 40 --apply 2>&1); rc=$?
elapsed=$((SECONDS - start))
kill "$ph" 2>/dev/null; wait "$ph" 2>/dev/null
[ "$rc" = 0 ] && pass "a 40-candidate run completes (exit 0)" || fail "40-candidate run exited $rc: $out"
[ "$elapsed" -le 25 ] && pass "40 candidates in ${elapsed}s - the per-fd fork shape would need about 45s here (1m49s for 100 measured)" \
  || fail "40 candidates took ${elapsed}s: the reaper is spending the CPU it was written to save"
case "$out" in *"decided_by="*) pass "the summary names which instrument decided, not only which exist" ;; *) fail "decided_by missing: $out" ;; esac
rm -rf "$ROOT/perf"

# (3c) THE REFUSAL, PROVEN REACHABLE. An unreachable refusal is an assumption, and a fallback that cannot tell
# "no holder" from "no instrument" is the original defect in a new coat. The seam removes every instrument, so
# the arm asserts the tool exits 2 AND that it deleted nothing on the way out.
mkdir -p "$ROOT/nbs-spool-8-sentinel"; printf 's%.0s' $(seq 1 100) > "$ROOT/nbs-spool-8-sentinel/blob"
touch -d '3 hours ago' "$ROOT/nbs-spool-8-sentinel"
out=$(FLEET_SPOOL_REAP_FORCE_NO_INSTRUMENT=1 "$SRC" --root "$ROOT" --glob 'nbs-spool-*' --max-age 60 --apply 2>&1); rc=$?
[ "$rc" = 2 ] && pass "with no liveness test available the tool REFUSES with exit 2 instead of falling through" || fail "expected exit 2, got $rc: $out"
case "$out" in *REFUSING*) pass "and it says why: an unheld entry cannot be distinguished from an untestable one" ;; *) fail "the refusal is not explained: $out" ;; esac
[ -d "$ROOT/nbs-spool-8-sentinel" ] && pass "and nothing was deleted on the refusal path" || fail "the refusal path deleted an entry"

# (4) no liveness test at all must REFUSE rather than delete: run with PATH stripped and /proc hidden for the
# probe by pointing the tool at a root it cannot inspect... the honest form is a PATH with no fuser/lsof, and the
# /proc fallback is the tool's own; so this arm asserts the refusal message exists in the source and, when we can
# simulate it (a PATH without fuser/lsof and a root glob that matches nothing is not a refusal), we assert the
# source still carries the refusal path rather than inventing an unreachable test.
grep -q 'REFUSING: no liveness test available' "$SRC" && pass "the no-liveness-test refusal is in the tool (it must not delete without one)" || fail "the refusal path is missing"

echo "fleet-spool-reap: $npass passed, $fails failed"
[ "$fails" -eq 0 ] || exit 1
exit 0

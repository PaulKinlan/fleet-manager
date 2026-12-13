#!/usr/bin/env bash
# fleet-disk-hygiene: the destructive parts must be BOUNDED, and it must never race a running git.
#
# WHY (fleet-9jq2): a project VM hit 90% full from 48,013 loose git objects (5.84 GiB) against a 268 MiB pack,
# with gc BLOCKED by stale locks from an interrupted worker and NOTHING scheduling it. Making that automatic
# means the risk moves from "a human forgets" to "a timer runs unattended" - so the tests below are mostly
# about what it must NOT do: not race a running git, not prune unreachable objects, not touch the shared
# journal, not remove a lock that is held, not delete evidence that is fresh.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fails=0
pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }

T=$(mktemp -d); export HOME="$T" FLEET_TMP_DIR="$T/tmp"; mkdir -p "$HOME/.fleet" "$FLEET_TMP_DIR"
trap 'kill "${GIT_PID:-}" "${HOLDER:-}" 2>/dev/null || true; chmod -R u+w "$T" 2>/dev/null || true; rm -rf "$T"' EXIT
# The production threshold is 5000 loose objects (a healthy repo sits in the hundreds; the incident hit 48,013).
# A fixture with 5000 commits would take minutes to build, so the tests drive the MECHANISM with a low bound -
# which is what the setting is for. Using the real number here would have made the suite too slow to run and
# would have tested the threshold rather than the collection.
export FLEET_HYGIENE_LOOSE_MIN=50
H="$HERE/bin/fleet-disk-hygiene"
run() { bash "$H" "$@" 2>&1; }

mkrepo() { # <dir> <commits> -> a repo with real loose objects
  local d=$1 n=${2:-40}
  rm -rf "$d"; git init -q "$d" 2>/dev/null
  git -C "$d" config user.email t@t; git -C "$d" config user.name t
  local i; for i in $(seq 1 "$n"); do echo "$i" > "$d/f$i"; git -C "$d" add "f$i" 2>/dev/null; git -C "$d" commit -qm "c$i"; done
}
loose() { git -C "$1" count-objects -v 2>/dev/null | awk -F': ' '/^count:/{print $2}'; }

echo "1. it collects loose-object litter, and the count actually drops"
mkrepo "$HOME/proj" 60
before=$(loose "$HOME/proj")
[ "$before" -gt 0 ] && pass "the fixture really has loose objects ($before)" || fail "fixture has none"
out=$(run --quiet)
after=$(loose "$HOME/proj")
[ "$after" -lt "$before" ] && pass "loose objects fell $before -> $after" || fail "no collection happened ($before -> $after)"

echo "2. IT MUST NOT RUN WHILE GIT IS RUNNING IN THAT REPO - gc prunes unreachable objects a lane may hold"
mkrepo "$HOME/proj" 120
# Keep a real git process blocked on stdin rather than relying on fsck taking long enough.
( sleep 8 | git -C "$HOME/proj" hash-object --stdin >/dev/null ) &
GIT_PID=$!
for _ in $(seq 1 50); do pgrep -x git >/dev/null 2>&1 && break; sleep 0.1; done
if pgrep -x git >/dev/null 2>&1; then
  out=$(run)
  case "$out" in *"git is RUNNING"*|*"skipped"*) pass "a running git makes it SKIP the repo" ;;
    *) fail "it ran anyway while git was active: $(echo "$out" | head -2)" ;; esac
  kill "$GIT_PID" 2>/dev/null || true
  wait "$GIT_PID" 2>/dev/null
else
  fail "could not start a git process to test the skip path"
fi

echo "3. a lock that is HELD must survive; an orphaned one must go"
mkdir -p "$HOME/.fleet/checks"
touch -d "3 hours ago" "$HOME/.fleet/checks/orphan.lock"                 # old, unheld
( flock -x 9; sleep 4 ) 9>"$HOME/.fleet/checks/held.lock" & HOLDER=$!
touch -d "3 hours ago" "$HOME/.fleet/checks/held.lock"
sleep 0.5
run --quiet >/dev/null
[ ! -e "$HOME/.fleet/checks/orphan.lock" ] && pass "an old UNHELD lock is removed" || fail "orphaned lock survived"
[ -e "$HOME/.fleet/checks/held.lock" ] && pass "a HELD lock is left alone (flock decides, not age)" || fail "it removed a lock someone holds"
kill $HOLDER 2>/dev/null

echo "4. check records are KEPT - only logs are pruned (a re-run gate is the expensive thing)"
touch -d "30 days ago" "$HOME/.fleet/checks/tree1.log" "$HOME/.fleet/checks/tree1.json"
touch "$HOME/.fleet/checks/tree2.log"
run --quiet >/dev/null
[ ! -e "$HOME/.fleet/checks/tree1.log" ] && pass "an old LOG is pruned" || fail "old log survived"
[ -e "$HOME/.fleet/checks/tree1.json" ] && pass "the JSON verdict RECORD is kept" || fail "it deleted a gate record"
[ -e "$HOME/.fleet/checks/tree2.log" ] && pass "a recent log is kept" || fail "it pruned a fresh log"

echo "5. evidence is COMPRESSED AND ARCHIVED, not deleted (Paul: 'we could always compress it and archive it')"
mkdir -p "$HOME/cap-evidence/old-run" "$HOME/cap-evidence/new-run"
printf 'a finding and how it was proved\n' > "$HOME/cap-evidence/old-run/evidence.txt"
touch -d "30 days ago" "$HOME/cap-evidence/old-run"
run --quiet >/dev/null
[ ! -e "$HOME/cap-evidence/old-run" ] && pass "old evidence is moved OUT of the working directory" \
  || fail "old evidence was left in place (the disk win is the point)"
[ -e "$HOME/cap-evidence/new-run" ] && pass "recent evidence is untouched" || fail "it touched fresh evidence"
ARCH=$(ls "$HOME/.fleet/evidence-archive/"*.tar.gz 2>/dev/null | head -1)
[ -n "$ARCH" ] && pass "an archive was written ($(basename "$ARCH"))" || fail "no archive written"
# THE ASSERTION THAT MAKES IT ARCHIVING RATHER THAN DELETION: the content must be READABLE from the archive.
if [ -n "$ARCH" ]; then
  tar xzf "$ARCH" -O ./old-run/evidence.txt 2>/dev/null | grep -q "how it was proved" \
    && pass "and its content is RECOVERABLE from the archive" || fail "the archive does not contain the evidence"
fi
# A failed archive must NOT delete the input - an archive step that removes its input on failure is a deletion
# step wearing an archive's name. Simulate by making the archive directory unwritable.
chmod 500 "$HOME/.fleet/evidence-archive" 2>/dev/null
mkdir -p "$HOME/cap-evidence/old-run2"; touch -d "30 days ago" "$HOME/cap-evidence/old-run2"
run --quiet >/dev/null
[ -e "$HOME/cap-evidence/old-run2" ] && pass "a FAILED archive leaves the evidence in place" \
  || fail "it deleted evidence whose archive failed - that is deletion, not archiving"
chmod 700 "$HOME/.fleet/evidence-archive" 2>/dev/null
# archives are pruned on a much longer bound than the evidence itself
touch -d "400 days ago" "$HOME/.fleet/evidence-archive/ancient.tar.gz"
run --quiet >/dev/null
[ ! -e "$HOME/.fleet/evidence-archive/ancient.tar.gz" ] && pass "archives older than the archive bound are pruned" \
  || fail "ancient archive survived"

echo "6. the JOURNAL is never collected - it is shared with Paul's tmux fleet"
mkrepo "$HOME/journal" 40
jbefore=$(loose "$HOME/journal")
out=$(run)
[ "$(loose "$HOME/journal")" = "$jbefore" ] && pass "journal loose objects are untouched ($jbefore)" \
  || fail "it collected the shared journal"
case "$out" in *journal*skipped*|*"shared with Paul"*) pass "and it SAYS why it skipped it" ;; *) fail "no reason given for skipping the journal" ;; esac

echo "7. a timer must never destroy recoverable work: plain gc, no --prune=now"
# Grep the EXECUTED lines, not the whole file: the script explains in a comment WHY it does not use
# `--prune=now`, and my first version of this assertion matched that prose and failed on correct code - a test
# reading comments instead of behaviour, which is the same mistake the comment it matched is warning about.
CODE=$(grep -v '^[[:space:]]*#' "$H")
case "$CODE" in *'--prune=now'*) fail "the script RUNS --prune=now (unreachable objects destroyed)" ;;
  *) pass "no --prune=now in any executed line, so unreachable objects are not destroyed" ;; esac
# Assert a CONTIGUOUS phrase: my first version grepped for "does not use", which is split across a line break
# in the comment ("does\n  # not use"), so the assertion failed on correct code - a test reading prose it had
# not verified was there.
grep -q "NOT for a timer that runs unattended" "$H" && pass "and the reason it avoids it is recorded at the site" \
  || fail "the reasoning is not recorded at the site"
grep -q 'gc --quiet' "$H" && pass "it runs a plain gc" || fail "no plain gc call found"

echo "8. dry run changes nothing"
mkrepo "$HOME/proj" 80
d1=$(loose "$HOME/proj")
touch -d "30 days ago" "$HOME/.fleet/checks/dry.log"
run --dry-run --quiet >/dev/null
[ "$(loose "$HOME/proj")" = "$d1" ] && pass "dry run leaves the repo alone" || fail "dry run collected"
[ -e "$HOME/.fleet/checks/dry.log" ] && pass "dry run leaves logs alone" || fail "dry run pruned a log"

echo "9. it never fails the timer: exit 0 even on a hostile/unreadable subject"
mkdir -p "$HOME/broken/.git"                      # a .git that is not a repository
chmod 000 "$HOME/broken/.git" 2>/dev/null || true
run --quiet >/dev/null; rc=$?
[ "$rc" = 0 ] && pass "a broken .git does not fail the run (rc=$rc)" || fail "exit $rc on a broken repo"
chmod 755 "$HOME/broken/.git" 2>/dev/null || true

echo "10. it reports what it reclaimed, so growth is visible rather than silent"
out=$(run --dry-run)
case "$out" in *"used,"*"free"*) pass "the report states disk before/after" ;; *) fail "no disk report" ;; esac
case "$out" in *"stale lock"*) pass "and it reports orphaned locks it would remove" ;; *) fail "no lock report" ;; esac
[ -f "$HOME/.fleet/disk-hygiene.log" ] && pass "and it writes a bounded log" || fail "no log written"

echo "11. the never-touch list holds: uncommitted work survives"
mkrepo "$HOME/proj" 60
echo "uncommitted" > "$HOME/proj/UNTRACKED.txt"; echo "modified" >> "$HOME/proj/f1"
run --quiet >/dev/null
[ -f "$HOME/proj/UNTRACKED.txt" ] && pass "an untracked file survives" || fail "it deleted untracked work"
grep -q "modified" "$HOME/proj/f1" && pass "an uncommitted modification survives" || fail "it reverted working-tree edits"

echo
printf 'disk hygiene: %s passed, %s failed\n' "$((26-fails))" "$fails"
[ "$fails" -eq 0 ]

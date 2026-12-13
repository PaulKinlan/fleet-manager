#!/usr/bin/env bash
# tests/fleet-tmp-clean.test.sh — regression suite for fleet-tmp-clean (fleet-7qt2)
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$HERE"

passes=0; fails=0
pass() { echo "  ok   $1"; passes=$((passes+1)); }
fail() { echo "  FAIL $1: $2"; fails=$((fails+1)); }

TEST_DIR=$(mktemp -d /tmp/fleet-tmp-clean-test-XXXXXX)
trap 'kill "${cwd_pid:-}" "${fd_pid:-}" 2>/dev/null || true; rm -rf "$TEST_DIR"' EXIT

MOCK_TMP="$TEST_DIR/tmp"
MOCK_HOME="$TEST_DIR/home"
mkdir -p "$MOCK_TMP" "$MOCK_HOME/.fleet/checks" "$MOCK_HOME/.npm/_npx" "$MOCK_HOME/.cache/fleet-deps" "$MOCK_HOME/worktrees/wt1" "$MOCK_HOME/.beads"

echo "1. syntax check"
bash -n bin/fleet-tmp-clean && pass "1a bin/fleet-tmp-clean syntax is valid" || fail "1a syntax" "syntax error"

echo "2. dead-PID run directory removal vs live PID preservation"
# Find a dead PID
DEAD_PID=999998
while kill -0 "$DEAD_PID" 2>/dev/null; do
  DEAD_PID=$((DEAD_PID - 1))
done

mkdir -p "$MOCK_TMP/capreview-ctl.$DEAD_PID" "$MOCK_TMP/unknown-review.$DEAD_PID"
echo 'fleet-tmp-clean:v1' > "$MOCK_TMP/capreview-ctl.$DEAD_PID/.fleet-disposable"
echo "dead pid run scratch" > "$MOCK_TMP/capreview-ctl.$DEAD_PID/data.bin"
echo "sole uncommitted patch" > "$MOCK_TMP/unknown-review.$DEAD_PID/change.patch"
touch -d '30 minutes ago' "$MOCK_TMP/capreview-ctl.$DEAD_PID" "$MOCK_TMP/capreview-ctl.$DEAD_PID/data.bin" "$MOCK_TMP/unknown-review.$DEAD_PID"

LIVE_PID=$$
mkdir -p "$MOCK_TMP/capev-ctl.$LIVE_PID"
echo "live pid run scratch" > "$MOCK_TMP/capev-ctl.$LIVE_PID/data.bin"
touch -d '30 minutes ago' "$MOCK_TMP/capev-ctl.$LIVE_PID" "$MOCK_TMP/capev-ctl.$LIVE_PID/data.bin"

# Aged live-PID directory (> 3 days old) must ALSO be preserved because PID is alive
mkdir -p "$MOCK_TMP/longrunning-ctl.$LIVE_PID"
echo "long running live pid run scratch" > "$MOCK_TMP/longrunning-ctl.$LIVE_PID/data.bin"
touch -d '3 days ago' "$MOCK_TMP/longrunning-ctl.$LIVE_PID" "$MOCK_TMP/longrunning-ctl.$LIVE_PID/data.bin"

# Test dry-run first
HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean --dry-run > "$TEST_DIR/dry_run.out"
if [ -d "$MOCK_TMP/capreview-ctl.$DEAD_PID" ]; then
  pass "2a dry-run does not delete dead-PID dir"
else
  fail "2a dry-run" "deleted dead-PID dir during dry-run"
fi

# Run real clean
HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean > "$TEST_DIR/clean1.out"
if [ ! -d "$MOCK_TMP/capreview-ctl.$DEAD_PID" ]; then
  pass "2b dead-PID run directory was removed"
else
  fail "2b dead-PID removal" "dead-PID directory was not removed"
fi

[ -f "$MOCK_TMP/unknown-review.$DEAD_PID/change.patch" ] && grep -q 'reason=unmarked-unknown size=[0-9]*KB' "$TEST_DIR/clean1.out" && pass "2b2 dead-PID age does not delete an unmarked patch tree" || fail "2b2 unmarked dead-PID" "unrecoverable patch deleted or not reported"

if [ -d "$MOCK_TMP/capev-ctl.$LIVE_PID" ]; then
  pass "2c live-PID run directory was preserved"
else
  fail "2c live-PID preservation" "live-PID directory was incorrectly removed"
fi

if [ -d "$MOCK_TMP/longrunning-ctl.$LIVE_PID" ]; then
  pass "2d aged (>2d) live-PID run directory was preserved"
else
  fail "2d aged live-PID preservation" "aged live-PID directory was deleted"
fi

echo "3. protected live infrastructure in /tmp is preserved"
mkdir -p "$MOCK_TMP/pi-subagents-uid-1000/runs" \
         "$MOCK_TMP/tmux-1000/default" \
         "$MOCK_TMP/node-compile-cache/v1" \
         "$MOCK_TMP/tsx-1000/cache"
touch -d '5 days ago' "$MOCK_TMP/pi-subagents-uid-1000" \
                      "$MOCK_TMP/tmux-1000" \
                      "$MOCK_TMP/node-compile-cache" \
                      "$MOCK_TMP/tsx-1000"

HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean > /dev/null

[ -d "$MOCK_TMP/pi-subagents-uid-1000" ] && pass "3a pi-subagents infrastructure preserved" || fail "3a pi-subagents" "removed"
[ -d "$MOCK_TMP/tmux-1000" ] && pass "3b tmux socket directory preserved" || fail "3b tmux" "removed"
[ -d "$MOCK_TMP/node-compile-cache" ] && pass "3c node compile cache preserved" || fail "3c node-compile-cache" "removed"
[ -d "$MOCK_TMP/tsx-1000" ] && pass "3d tsx compile cache preserved" || fail "3d tsx" "removed"

echo "4. unmarked /tmp work is retained; explicitly disposable scratch is reclaimed"
echo "unrecoverable patch" > "$MOCK_TMP/old_run.txt"
mkdir -p "$MOCK_TMP/old-unmarked-dir"
echo "sole work copy" > "$MOCK_TMP/old-unmarked-dir/patch.diff"
touch -d '3 days ago' "$MOCK_TMP/old_run.txt" "$MOCK_TMP/old-unmarked-dir"
mkdir -p "$MOCK_TMP/marked-old" "$MOCK_TMP/wrong-marker"
echo 'fleet-tmp-clean:v1' > "$MOCK_TMP/marked-old/.fleet-disposable"
echo 'not-this-protocol' > "$MOCK_TMP/wrong-marker/.fleet-disposable"
echo expendable > "$MOCK_TMP/marked-old/data"
echo still-work > "$MOCK_TMP/wrong-marker/data"
echo expendable > "$MOCK_TMP/marked-file.txt"
echo 'fleet-tmp-clean:v1' > "$MOCK_TMP/marked-file.txt.fleet-disposable"
touch -d '3 days ago' "$MOCK_TMP/marked-old" "$MOCK_TMP/wrong-marker" "$MOCK_TMP/marked-file.txt" "$MOCK_TMP/old_run.txt"
echo "fresh data" > "$MOCK_TMP/fresh_run.txt"
touch -d '1 hour ago' "$MOCK_TMP/fresh_run.txt"

HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean > "$TEST_DIR/policy.out"

[ -f "$MOCK_TMP/old_run.txt" ] && grep -q 'path=.*old_run.txt reason=unmarked-unknown size=[0-9]*KB' "$TEST_DIR/policy.out" && pass "4a unmarked old file retained and sized (deliberate policy change)" || fail "4a unmarked tmp" "old uncommitted work deleted or not reported"
[ -f "$MOCK_TMP/old-unmarked-dir/patch.diff" ] && grep -q 'path=.*old-unmarked-dir reason=unmarked-unknown size=[0-9]*KB' "$TEST_DIR/policy.out" && pass "4a2 old markerless directory retains the only copy of a patch" || fail "4a2 unmarked directory" "markerless work deleted or not reported"
[ -f "$MOCK_TMP/fresh_run.txt" ] && pass "4b fresh /tmp file preserved" || fail "4b fresh tmp" "fresh file was removed"
[ ! -d "$MOCK_TMP/marked-old" ] && [ ! -f "$MOCK_TMP/marked-file.txt" ] && [ ! -e "$MOCK_TMP/marked-file.txt.fleet-disposable" ] && pass "4b2 exact disposable markers reclaim old scratch directory/file" || fail "4b2 disposable" "marked scratch not reclaimed"
[ -d "$MOCK_TMP/wrong-marker" ] && pass "4b3 incorrect marker does not authorize deletion" || fail "4b3 invalid marker" "wrong marker was accepted"
grep -Eq 'protected=[1-9][0-9]*KB_not_reclaimed.*protected_paths=[1-9]' "$TEST_DIR/policy.out" && pass "4b4 summary measures protected bytes and paths" || fail "4b4 retained bytes" "retained bytes not reported"

echo "4c. stale scratch with a live cwd or open FD is not disposable"
mkdir -p "$MOCK_TMP/old-cwd" "$MOCK_TMP/old-fd"
echo held > "$MOCK_TMP/old-fd/data"
touch -d '3 days ago' "$MOCK_TMP/old-cwd" "$MOCK_TMP/old-fd" "$MOCK_TMP/old-fd/data"
( cd "$MOCK_TMP/old-cwd"; exec sleep 15 ) & cwd_pid=$!
( exec 9<"$MOCK_TMP/old-fd/data"; exec sleep 15 ) & fd_pid=$!
sleep 0.1
HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean > "$TEST_DIR/live.out"
[ -d "$MOCK_TMP/old-cwd" ] && pass "4c live cwd tree preserved" || fail "4c cwd" "removed active directory"
[ -d "$MOCK_TMP/old-fd" ] && pass "4d live FD tree preserved" || fail "4d fd" "removed active directory"
kill "$cwd_pid" "$fd_pid" 2>/dev/null || true
wait "$cwd_pid" "$fd_pid" 2>/dev/null || true

echo "4e. large scratch is identified, nested checkouts never reclaimed"
mkdir -p "$MOCK_TMP/old-review/static/site/.git"
echo 'fleet-tmp-clean:v1' > "$MOCK_TMP/old-review/.fleet-disposable"
echo commit > "$MOCK_TMP/old-review/static/site/.git/HEAD"
touch -d '3 days ago' "$MOCK_TMP/old-review"
mkdir -p "$MOCK_TMP/large-old"; dd if=/dev/zero of="$MOCK_TMP/large-old/blob" bs=4096 count=1 status=none
echo 'fleet-tmp-clean:v1' > "$MOCK_TMP/large-old/.fleet-disposable"
touch -d '3 days ago' "$MOCK_TMP/large-old"
HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" FLEET_TMP_LARGE_KB=1 bin/fleet-tmp-clean > "$TEST_DIR/large.out"
[ -d "$MOCK_TMP/old-review/static/site/.git" ] && pass "4e nested git checkout preserved" || fail "4e checkout" "nested repo deleted"
[ ! -d "$MOCK_TMP/large-old" ] && grep -q 'large scratch:.*large-old' "$TEST_DIR/large.out" && pass "4f large scratch threshold report precedes reclaim" || fail "4f large report" "no per-tree finding"

echo "4g. unheld pi-bash tool logs are pruned when stale or large, fresh/held preserved"
echo "stale bash log" > "$MOCK_TMP/pi-bash-deadbeef12345678.log"
touch -d '45 minutes ago' "$MOCK_TMP/pi-bash-deadbeef12345678.log"
echo "fresh bash log" > "$MOCK_TMP/pi-bash-fresh00012345678.log"
touch -d '5 minutes ago' "$MOCK_TMP/pi-bash-fresh00012345678.log"
echo "held bash log" > "$MOCK_TMP/pi-bash-held000012345678.log"
touch -d '45 minutes ago' "$MOCK_TMP/pi-bash-held000012345678.log"
( exec 8<"$MOCK_TMP/pi-bash-held000012345678.log"; exec sleep 15 ) & held_log_pid=$!
sleep 0.1
HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean > "$TEST_DIR/pibash.out"
[ ! -f "$MOCK_TMP/pi-bash-deadbeef12345678.log" ] && pass "4g1 stale unheld pi-bash log pruned" || fail "4g1 stale pi-bash" "stale unheld log retained"
[ -f "$MOCK_TMP/pi-bash-fresh00012345678.log" ] && pass "4g2 fresh pi-bash log preserved" || fail "4g2 fresh pi-bash" "fresh log was deleted"
[ -f "$MOCK_TMP/pi-bash-held000012345678.log" ] && pass "4g3 held pi-bash log preserved" || fail "4g3 held pi-bash" "held log was deleted"
kill "$held_log_pid" 2>/dev/null || true
wait "$held_log_pid" 2>/dev/null || true

echo "5. package cache pruning (npx and fleet-deps)"
mkdir -p "$MOCK_HOME/.npm/_npx/old_npx_pkg" "$MOCK_HOME/.npm/_npx/new_npx_pkg"
touch -d '4 days ago' "$MOCK_HOME/.npm/_npx/old_npx_pkg"
touch -d '1 hour ago' "$MOCK_HOME/.npm/_npx/new_npx_pkg"

mkdir -p "$MOCK_HOME/.cache/fleet-deps/old_dep_entry" "$MOCK_HOME/.cache/fleet-deps/new_dep_entry"
touch "$MOCK_HOME/.cache/fleet-deps/old_dep_entry/.ok" "$MOCK_HOME/.cache/fleet-deps/new_dep_entry/.ok"
touch -d '8 days ago' "$MOCK_HOME/.cache/fleet-deps/old_dep_entry/.ok" "$MOCK_HOME/.cache/fleet-deps/old_dep_entry"
touch -d '1 hour ago' "$MOCK_HOME/.cache/fleet-deps/new_dep_entry/.ok" "$MOCK_HOME/.cache/fleet-deps/new_dep_entry"

HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean > /dev/null

[ ! -d "$MOCK_HOME/.npm/_npx/old_npx_pkg" ] && pass "5a stale npx package (>3d) pruned" || fail "5a npx" "stale npx not pruned"
[ -d "$MOCK_HOME/.npm/_npx/new_npx_pkg" ] && pass "5b fresh npx package (<3d) preserved" || fail "5b npx" "fresh npx was pruned"

[ ! -d "$MOCK_HOME/.cache/fleet-deps/old_dep_entry" ] && pass "5c stale fleet-deps entry (>7d) pruned" || fail "5c fleet-deps" "stale entry not pruned"
[ -d "$MOCK_HOME/.cache/fleet-deps/new_dep_entry" ] && pass "5d fresh fleet-deps entry (<7d) preserved" || fail "5d fleet-deps" "fresh entry was pruned"

echo "5e. home cache scope: stale downloads removed, fresh files and installed versions preserved"
mkdir -p "$MOCK_HOME/.cache/deno/deps" "$MOCK_HOME/.npm/_cacache/content-v2" \
  "$MOCK_HOME/.nvm/.cache/bin" "$MOCK_HOME/.nvm/versions/node/v22/bin" \
  "$MOCK_HOME/.cache/puppeteer/chrome/linux-old" "$MOCK_HOME/.cache/puppeteer/chrome/linux-new"
for dir in "$MOCK_HOME/.cache/deno/deps" "$MOCK_HOME/.npm/_cacache/content-v2" "$MOCK_HOME/.nvm/.cache/bin"; do
  echo old > "$dir/old"; echo fresh > "$dir/new"
  touch -d '8 days ago' "$dir/old"
done
echo installed > "$MOCK_HOME/.nvm/versions/node/v22/bin/node"
echo old > "$MOCK_HOME/.cache/puppeteer/chrome/linux-old/browser"
echo fresh > "$MOCK_HOME/.cache/puppeteer/chrome/linux-new/browser"
touch -d '15 days ago' "$MOCK_HOME/.cache/puppeteer/chrome/linux-old"
touch -d '1 day ago' "$MOCK_HOME/.cache/puppeteer/chrome/linux-new"
HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean --dry-run > "$TEST_DIR/cache-dry.out"
[ -f "$MOCK_HOME/.cache/deno/deps/old" ] && [ -d "$MOCK_HOME/.cache/puppeteer/chrome/linux-old" ] && pass "5e dry-run preserves stale home caches" || fail "5e dry-run" "removed cache"
if grep -q 'whole-tree map before reclaim' "$TEST_DIR/cache-dry.out" && grep -q "$MOCK_HOME/.cache/deno" "$TEST_DIR/cache-dry.out"; then
  pass "5f map identifies home cache before reclaim"
else
  fail "5f map" "home cache absent from pre-reclaim map"
fi
HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean > "$TEST_DIR/cache-clean.out"
for dir in "$MOCK_HOME/.cache/deno/deps" "$MOCK_HOME/.npm/_cacache/content-v2" "$MOCK_HOME/.nvm/.cache/bin"; do
  [ ! -f "$dir/old" ] && [ -f "$dir/new" ] && pass "5g stale file removed, fresh cache preserved: $dir" || fail "5g cache age: $dir" "wrong retention"
done
[ -f "$MOCK_HOME/.nvm/versions/node/v22/bin/node" ] && pass "5h installed nvm node preserved" || fail "5h nvm" "installed node removed"
[ ! -d "$MOCK_HOME/.cache/puppeteer/chrome/linux-old" ] && [ -d "$MOCK_HOME/.cache/puppeteer/chrome/linux-new" ] && pass "5i stale puppeteer download removed, fresh preserved" || fail "5i puppeteer" "wrong retention"
grep -Eq 'home_caches=[1-9][0-9]*KB' "$TEST_DIR/cache-clean.out" && pass "5j home cache reclamation measured" || fail "5j summary" "no reclaim recorded"

echo "6. negative constraints: worktrees, check logs, and beads data never touched"
touch "$MOCK_HOME/.fleet/checks/test_check.log"
touch "$MOCK_HOME/worktrees/wt1/file.txt"
touch "$MOCK_HOME/.beads/dolt.db"

# A real linked worktree has a .git FILE. Dirty and clean checkouts both stay protected,
# even with a disposable marker; only the dirty one should be reported as dirty-worktree.
mkdir -p "$MOCK_TMP/tmprepo" "$MOCK_TMP/tmpworktree/.beads"
git -C "$MOCK_TMP/tmprepo" init -q -b main
printf 'base\n' > "$MOCK_TMP/tmprepo/tracked"
git -C "$MOCK_TMP/tmprepo" add tracked
git -C "$MOCK_TMP/tmprepo" -c user.name=test -c user.email=test@example.com commit -qm base
git -C "$MOCK_TMP/tmprepo" worktree add -q -b dirty "$MOCK_TMP/dirty-linked"
echo uncommitted >> "$MOCK_TMP/dirty-linked/tracked"
echo 'fleet-tmp-clean:v1' > "$MOCK_TMP/dirty-linked/.fleet-disposable"
echo 'fleet-tmp-clean:v1' > "$MOCK_TMP/tmprepo/.fleet-disposable"
touch "$MOCK_TMP/tmpworktree/.beads/issues.jsonl"

touch -d '10 days ago' "$MOCK_HOME/.fleet/checks/test_check.log" \
                      "$MOCK_HOME/worktrees/wt1/file.txt" \
                      "$MOCK_HOME/.beads/dolt.db" \
                      "$MOCK_TMP/tmprepo" "$MOCK_TMP/dirty-linked" \
                      "$MOCK_TMP/tmpworktree" "$MOCK_TMP/tmpworktree/.beads" "$MOCK_TMP/tmpworktree/.beads/issues.jsonl"

HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean > "$TEST_DIR/worktree.out"

[ -f "$MOCK_HOME/.fleet/checks/test_check.log" ] && pass "6a check logs are never touched" || fail "6a checks" "check log was removed"
[ -f "$MOCK_HOME/worktrees/wt1/file.txt" ] && pass "6b git worktrees in home are never touched" || fail "6b worktrees" "worktree file was removed"
[ -f "$MOCK_HOME/.beads/dolt.db" ] && pass "6c beads database in home is never touched" || fail "6c beads" "beads db was removed"
[ -d "$MOCK_TMP/tmprepo" ] && pass "6d git repo/worktree under /tmp is never touched" || fail "6d tmp repo" "git repo under /tmp was removed"
[ -d "$MOCK_TMP/tmpworktree" ] && pass "6e beads directory under /tmp is never touched" || fail "6e tmp beads" "beads dir under /tmp was removed"
[ -f "$MOCK_TMP/dirty-linked/tracked" ] && grep -q 'path=.*dirty-linked reason=dirty-worktree size=[0-9]*KB' "$TEST_DIR/worktree.out" && pass "6f linked dirty worktree preserved and sized despite disposable marker" || fail "6f dirty linked worktree" "dirty work or its status was lost"
[ -d "$MOCK_TMP/tmprepo/.git" ] && pass "6g clean repository preserved despite disposable marker" || fail "6g clean repo" "git checkout deleted"

echo "7. log reporting and bounded size"
if [ -f "$MOCK_HOME/.fleet/tmp-clean.log" ]; then
  pass "7a tmp-clean.log exists"
else
  fail "7a log exists" "tmp-clean.log was not created"
fi

if grep -q "reclaimed=" "$MOCK_HOME/.fleet/tmp-clean.log"; then
  pass "7b log contains structured reclamation summary"
else
  fail "7b summary" "reclaimed summary missing in log"
fi

# Test bounding to 500 lines
python3 -c '
with open("'"$MOCK_HOME"'/.fleet/tmp-clean.log", "w") as f:
    for i in range(600):
        f.write(f"log line {i}\n")
'
HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean > /dev/null
log_lines=$(wc -l < "$MOCK_HOME/.fleet/tmp-clean.log")
if [ "$log_lines" -le 500 ]; then
  pass "7c log size bounded to <= 500 lines (got $log_lines)"
else
  fail "7c log bounding" "log has $log_lines lines (>500)"
fi

# 8. Chrome user-data-dirs are disposable by content; a profile inside a checkout is not (2026-10-19)
mkdir -p "$MOCK_TMP/vb-accept-profile-1415477/Default" "$MOCK_TMP/scratch-with-profile/Default" "$MOCK_TMP/notes-local-state"
echo '{}' > "$MOCK_TMP/vb-accept-profile-1415477/Local State"
echo '{}' > "$MOCK_TMP/scratch-with-profile/Local State"; git init -q "$MOCK_TMP/scratch-with-profile"
echo 'my notes' > "$MOCK_TMP/notes-local-state/Local State"
touch -d '3 days ago' "$MOCK_TMP/vb-accept-profile-1415477" "$MOCK_TMP/scratch-with-profile" "$MOCK_TMP/notes-local-state"
HOME="$MOCK_HOME" FLEET_TMP_DIR="$MOCK_TMP" bin/fleet-tmp-clean > /dev/null
[ ! -e "$MOCK_TMP/vb-accept-profile-1415477" ] && pass "8a stale Chrome profile dir is reclaimed" || fail "8a" "profile dir kept"
[ -d "$MOCK_TMP/scratch-with-profile" ] && pass "8b profile inside a git checkout is protected" || fail "8b" "checkout removed"
[ -d "$MOCK_TMP/notes-local-state" ] && pass "8c a lone 'Local State' file without a profile layout is kept" || fail "8c" "removed"

echo ""
echo "$passes passed, $fails failed"
[ "$fails" -eq 0 ]

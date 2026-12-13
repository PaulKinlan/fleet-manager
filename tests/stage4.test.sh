#!/usr/bin/env bash
# tests/stage4.test.sh — regression tests for Stage 4 SDLC & Fleet Optimization upgrades.
#
# Tests:
#   1. bin/fleet-handoff: worktree check, git push, gate verification, LAND-SUMMARY, reviewer spawn.
#   2. bin/fleet-verdict: verdict validation, comment formatting, label state machine, reviewer retirement.
#   3. bin/fleet-merge-train: lock acquisition, merge processing, conflict handling, landing recording.
#   4. bin/fleet-heavy: --pool fast separation and slot configuration.
#   5. remote/run-lane.sh: pre-flight context hydration.
#   6. remote/autopilot.sh: quiet operation and hotspot calculation.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0; FAIL=0
FAILED_TESTS=()
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: '$2' in: '$1'"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: '$2' in: '$1'" || ok "$3"; }
eq()   { [ "$1" = "$2" ] && ok "$3" || bad "$3" "got [$1] want [$2]"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"
mkdir -p "$HOME/.fleet" "$HOME/bin" "$ROOT/repo" "$ROOT/fix"
echo main > "$HOME/.fleet/default-branch"

# Stub binaries
export PATH="$HOME/bin:/opt/homebrew/bin:$PATH"

cat > "$HOME/bin/bd" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  show)
    if [ -f "$FIX/show.json" ]; then cat "$FIX/show.json"; else echo '[{"id":"test-1","title":"Test bead","labels":[]}]'; fi ;;
  comments)
    if [ "${2:-}" = "add" ]; then
      echo "added comment on $3: ${4:-}" >> "$FIX/bd-comments.log"
      exit 0
    fi
    if [ -f "$FIX/comments.json" ]; then cat "$FIX/comments.json"; else echo '[]'; fi ;;
  update)
    echo "bd update $*" >> "$FIX/bd-updates.log" ;;
  list)
    if [ -f "$FIX/list.json" ]; then cat "$FIX/list.json"; else echo '[]'; fi ;;
  dolt)
    echo "bd $*" >> "$FIX/bd-dolt.log" ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$HOME/bin/bd"

cat > "$HOME/bin/fleet-check" <<'STUB'
#!/usr/bin/env bash
echo "fleet-check $*" >> "$FIX/fleet-check-calls.log"
case "${1:-}" in
  --status|--fast)
    case " $* " in
      *" --fast "*|" --fast "*)
        if [ -f "$FIX/gate-status-fast.json" ]; then cat "$FIX/gate-status-fast.json"
        elif [ -f "$FIX/gate-status.json" ]; then cat "$FIX/gate-status.json"
        else echo '{"state":"PASS","kind":"fast"}'; fi ;;
      *)
        if [ -f "$FIX/gate-status.json" ]; then cat "$FIX/gate-status.json"; else echo '{"state":"PASS","kind":"fast"}'; fi ;;
    esac ;;
  *) echo "fleet-check $*" >> "$FIX/fleet-check.log" ;;
esac
STUB
chmod +x "$HOME/bin/fleet-check"

cat > "$HOME/bin/fleet-send" <<'STUB'
#!/usr/bin/env bash
echo "fleet-send $*" >> "$FIX/fleet-send.log"
STUB
chmod +x "$HOME/bin/fleet-send"

export FIX="$ROOT/fix"

# Initialize git repository
cd "$ROOT/repo"
git init -q -b main
git config user.name "Fleet Test"
git config user.email "test@fleet.local"
echo "base" > file.txt
git add file.txt
git commit -q -m "initial commit"

# ==============================================================================
# 1. bin/fleet-handoff
# ==============================================================================
echo "=== 1. bin/fleet-handoff tests ==="

# 1a. Refuses uncommitted dirty worktree
echo "dirty" >> file.txt
set +e
out=$(bash "$HERE/bin/fleet-handoff" "test-1" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] && ok "1a refuses dirty worktree" || bad "1a did not refuse dirty worktree"
has "$out" "uncommitted changes" "1b dirty worktree error message explains reason"
git checkout -- file.txt

# 1c. Refuses missing LAND-SUMMARY block
git checkout -q -b fleet/imp-1
echo "change" >> file.txt
git commit -q -am "feat: imp change"
echo '[]' > "$FIX/comments.json"
set +e
out=$(bash "$HERE/bin/fleet-handoff" "test-1" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] && ok "1c refuses missing LAND-SUMMARY" || bad "1c did not refuse missing LAND-SUMMARY"
has "$out" "no valid LAND-SUMMARY block" "1d error message names LAND-SUMMARY requirement"

# 1e. Refuses when fast gate is not PASS
cat > "$FIX/comments.json" <<'JSON'
[
  {
    "text": "LAND-SUMMARY\nWHAT: Updated tests\nWHY: Fix issue\nEFFECT: none: internal",
    "author": "imp-1",
    "created_at": "2026-10-15T20:00:00Z"
  }
]
JSON
echo '{"state":"FAIL","kind":"fast"}' > "$FIX/gate-status.json"
set +e
out=$(bash "$HERE/bin/fleet-handoff" "test-1" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] && ok "1e refuses when fast gate is FAIL" || bad "1e did not refuse FAIL gate"
has "$out" "gate for HEAD is not PASS" "1f error message states gate status"

# 1f2. Falls back to full gate when fast gate is not PASS (e.g. selector edited)
echo '{"state":"NONE","kind":"fast"}' > "$FIX/gate-status-fast.json"
echo '{"state":"PASS","kind":"full"}' > "$FIX/gate-status.json"
# Temporarily stub lanes.sh for reviewer spawn
mkdir -p "$ROOT/remote"
cat > "$ROOT/remote/lanes.sh" <<'STUB'
#!/usr/bin/env bash
echo "lanes.sh $*" >> "$FIX/lanes.log"
STUB
chmod +x "$ROOT/remote/lanes.sh"
export FLEET_LANES_SH="$ROOT/remote/lanes.sh"

out_full=$(bash "$HERE/bin/fleet-handoff" "test-1" 2>&1)
has "$out_full" "handoff complete for test-1" "1f2 fleet-handoff falls back to full gate PASS"
rm -f "$FIX/gate-status-fast.json"

# 1g. Passes when clean, valid LAND-SUMMARY, and fast gate PASS
echo '{"state":"PASS","kind":"fast"}' > "$FIX/gate-status.json"
# Stub lanes.sh for reviewer spawn
mkdir -p "$ROOT/remote"
cat > "$ROOT/remote/lanes.sh" <<'STUB'
#!/usr/bin/env bash
echo "lanes.sh $*" >> "$FIX/lanes.log"
STUB
chmod +x "$ROOT/remote/lanes.sh"
export FLEET_LANES_SH="$ROOT/remote/lanes.sh"

out=$(bash "$HERE/bin/fleet-handoff" "test-1" 2>&1)
has "$out" "handoff complete for test-1" "1g fleet-handoff succeeds with valid prerequisites"
has "$(cat "$FIX/lanes.log" 2>/dev/null)" "spawn rev-test1" "1h reviewer lane spawned"
has "$(cat "$FIX/lanes.log" 2>/dev/null)" "test-1 reviewer" "1h bead and role passed to reviewer"
has "$(cat "$FIX/bd-dolt.log" 2>/dev/null)" "bd dolt push" "1i Dolt pushed during handoff"
hasnt "$(cat "$FIX/bd-updates.log" 2>/dev/null || true)" "merge-queue" "1j handoff does NOT add merge-queue"

# ==============================================================================
# 2. bin/fleet-verdict
# ==============================================================================
echo "=== 2. bin/fleet-verdict tests ==="

# 2a. Requires valid verdict and --reproduced
set +e
out=$(bash "$HERE/bin/fleet-verdict" "test-1" "INVALID" --reproduced "all tests green" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] && ok "2a refuses invalid verdict word" || bad "2a did not refuse invalid verdict word"

set +e
out=$(bash "$HERE/bin/fleet-verdict" "test-1" "PASS" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] && ok "2b requires --reproduced" || bad "2b allowed missing --reproduced"

# 2c. PASS verdict records canonical comment and sets labels: reviewed, cleared:<sha>, merge-queue
rm -f "$FIX/bd-comments.log" "$FIX/bd-updates.log"
echo '{"state":"PASS","record":{"lane":"imp-1","at":"2026-10-15T21:00:00Z"}}' > "$FIX/gate-status.json"

export FLEET_LANE="rev-1"
export FLEET_MODEL="antigravity/gemini-3.8-flash"
out=$(bash "$HERE/bin/fleet-verdict" "test-1" "PASS" \
  --reproduced "unit tests pass" \
  --author-model "deepseek/deepseek-flash" \
  --branch "fleet/imp-1" 2>&1)

has "$out" "recorded PASS for test-1" "2c fleet-verdict executes PASS cleanly"
vcomm=$(cat "$FIX/bd-comments.log" 2>/dev/null || true)
has "$vcomm" "VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)" "2d canonical verdict format"
has "$vcomm" "Delta: test-1" "2e Delta pinned"
has "$vcomm" "Reproduced: unit tests pass" "2f Reproduced field recorded"

vupd=$(cat "$FIX/bd-updates.log" 2>/dev/null || true)
has "$vupd" "--add-label reviewed" "2g reviewed label added"
has "$vupd" "--add-label cleared:" "2h cleared:<sha> label added"
has "$vupd" "--add-label merge-queue" "2i merge-queue label added on PASS"

# 2j. FAIL verdict sets reviewed and review-failed, strips merge-queue
rm -f "$FIX/bd-comments.log" "$FIX/bd-updates.log"
out=$(bash "$HERE/bin/fleet-verdict" "test-1" "FAIL" \
  --reproduced "assertion error in step 2" \
  --author-model "deepseek/deepseek-flash" \
  --branch "fleet/imp-1" 2>&1)

has "$out" "recorded FAIL for test-1" "2j fleet-verdict executes FAIL cleanly"
vupd=$(cat "$FIX/bd-updates.log" 2>/dev/null || true)
has "$vupd" "--add-label review-failed" "2k review-failed label added"
has "$vupd" "--remove-label merge-queue" "2l merge-queue removed on FAIL"

# 2m. Self-retires reviewer lane when queue is empty
echo '[]' > "$FIX/list.json" # No remaining beads assigned to rev-1
rm -f "$FIX/lanes.log"
out=$(bash "$HERE/bin/fleet-verdict" "test-1" "PASS" \
  --reproduced "verified" \
  --author-model "deepseek/deepseek-flash" \
  --branch "fleet/imp-1" 2>&1)

sleep 0.5
has "$(cat "$FIX/lanes.log" 2>/dev/null)" "retire rev-1" "2m self-retires idle reviewer lane"

# 2n. fleet-g8lxv: no full record (implementer tip) falls back to the cached FAST gate
rm -f "$FIX/bd-comments.log" "$FIX/fleet-check-calls.log"
echo '{"state":"NONE","kind":"full"}' > "$FIX/gate-status.json"
echo '{"state":"PASS","kind":"fast","lane":"imp-1","at":"2026-10-15T21:30:00Z"}' > "$FIX/gate-status-fast.json"
out=$(bash "$HERE/bin/fleet-verdict" "test-1" "PASS" \
  --reproduced "unit tests pass" \
  --author-model "deepseek/deepseek-flash" \
  --branch "fleet/imp-1" 2>&1)
has "$out" "recorded PASS for test-1" "2n fleet-verdict executes with fast-only gate"
vcomm=$(cat "$FIX/bd-comments.log" 2>/dev/null || true)
has "$vcomm" "Gate: fleet-check PASS for " "2o fast PASS is quoted, not UNKNOWN"
has "$vcomm" "(fast gate, cached, run by imp-1 at 2026-10-15T21:30:00Z)" "2p gate line names the fast gate and its provenance"
has "$(cat "$FIX/fleet-check-calls.log" 2>/dev/null)" "--status --fast" "2q the fast record was actually queried"

# 2r. A full record wins over a fast one (full FAIL is not masked by fast PASS)
rm -f "$FIX/bd-comments.log"
echo '{"state":"FAIL","kind":"full","lane":"merger","at":"2026-10-15T22:00:00Z"}' > "$FIX/gate-status.json"
out=$(bash "$HERE/bin/fleet-verdict" "test-1" "FAIL" \
  --reproduced "full gate failed" \
  --author-model "deepseek/deepseek-flash" \
  --branch "fleet/imp-1" 2>&1)
vcomm=$(cat "$FIX/bd-comments.log" 2>/dev/null || true)
has "$vcomm" "Gate: fleet-check FAIL for " "2r full FAIL wins over fast PASS"
has "$vcomm" "(full gate, cached, run by merger at 2026-10-15T22:00:00Z)" "2r2 gate line names the full gate"

# 2s. Neither gate cached: Gate stays UNKNOWN (no invented verdict)
rm -f "$FIX/bd-comments.log"
echo '{"state":"NONE","kind":"full"}' > "$FIX/gate-status.json"
echo '{"state":"NONE","kind":"fast"}' > "$FIX/gate-status-fast.json"
out=$(bash "$HERE/bin/fleet-verdict" "test-1" "PASS" \
  --reproduced "manual check only" \
  --author-model "deepseek/deepseek-flash" \
  --branch "fleet/imp-1" 2>&1)
vcomm=$(cat "$FIX/bd-comments.log" 2>/dev/null || true)
has "$vcomm" "Gate: UNKNOWN: no cached verdict" "2s no cached gate of either kind stays UNKNOWN"
rm -f "$FIX/gate-status-fast.json"
echo '{"state":"PASS","record":{"lane":"imp-1","at":"2026-10-15T21:00:00Z"}}' > "$FIX/gate-status.json"

# 2t. Refuses when --commit points to default branch tip
main_sha=$(git rev-parse main)
set +e
out=$(bash "$HERE/bin/fleet-verdict" "test-1" "PASS" \
  --reproduced "test" \
  --branch "fleet/imp-1" \
  --commit "$main_sha" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] && ok "2t refuses commit pointing to default branch tip" || bad "2t allowed default branch tip as commit"
has "$out" "tip of default branch" "2u refusal explains default branch tip"

# 2v. Refuses when --commit is not in branch
git checkout -q -b other-branch
echo "other" >> file.txt
git commit -q -am "other change"
other_sha=$(git rev-parse HEAD)
git checkout -q fleet/imp-1
set +e
out=$(bash "$HERE/bin/fleet-verdict" "test-1" "PASS" \
  --reproduced "test" \
  --branch "fleet/imp-1" \
  --commit "$other_sha" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] && ok "2v refuses commit not in branch" || bad "2v allowed commit not in branch"
has "$out" "not an ancestor of branch" "2w refusal explains commit not in branch"
git branch -q -D other-branch

# ==============================================================================
# 3. bin/fleet-merge-train
# ==============================================================================
echo "=== 3. bin/fleet-merge-train tests ==="

# Wait for any background merge-train to complete
sleep 0.5

# 3a. Exits cleanly when no beads in merge-queue
echo '[]' > "$FIX/list.json"
out=$(bash "$HERE/bin/fleet-merge-train" 2>&1)
has "$out" "no beads in merge-queue" "3a clean exit when queue empty"

# 3b. Single-instance lock blocks concurrent execution
(
  exec 9>"$HOME/.fleet/merge-train.lock"
  flock 9
  out=$(bash "$HERE/bin/fleet-merge-train" 2>&1)
  has "$out" "another merge train is currently running" "3b flock detects concurrent merge train"
)

# 3c. Successful merge and landing
cat > "$FIX/list.json" <<'JSON'
[
  {
    "id": "test-1",
    "title": "Test bead",
    "labels": ["reviewed", "cleared:1234567", "merge-queue"],
    "created_at": "2026-10-15T18:00:00Z"
  }
]
JSON

# Prepare branches in repo
cd "$ROOT/repo"
git checkout -q main
echo "main change" > main.txt
git add main.txt
git commit -q -m "chore: main branch update"

git checkout -q -b fleet/train-imp-1
echo "imp change" > imp.txt
git add imp.txt
git commit -q -m "feat: imp feature"

git checkout -q main

# Configure comments for branch and summary
cat > "$FIX/comments.json" <<'JSON'
[
  {
    "text": "branch fleet/train-imp-1\nLAND-SUMMARY\nWHAT: Added imp.txt\nWHY: Feature request\nEFFECT: New capability",
    "author": "train-imp-1",
    "created_at": "2026-10-15T19:00:00Z"
  },
  {
    "text": "VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: test-1 base..tip branch fleet/train-imp-1\nGate: fleet-check PASS for tip",
    "author": "rev-1",
    "created_at": "2026-10-15T20:00:00Z"
  }
]
JSON

export FLEET_MERGE_TRAIN_SKIP_GATE=1
export FLEET_MERGE_TRAIN_SKIP_VALIDATION=1
rm -f "$FIX/bd-updates.log" "$FIX/bd-comments.log"
out=$(bash "$HERE/bin/fleet-merge-train" 2>&1)

has "$out" "landed test-1" "3c successfully merged and landed candidate"
vupd=$(cat "$FIX/bd-updates.log" 2>/dev/null || true)
has "$vupd" "--add-label merged" "3d labeled merged"
has "$vupd" "--remove-label merge-queue" "3e removed merge-queue"

# 3f. Merge conflict handling
echo "base conflict line" > conflict.txt
git add conflict.txt
git commit -q -m "base conflict commit"

git checkout -q -b fleet/conflict-branch
echo "conflict from branch A" > conflict.txt
git add conflict.txt
git commit -q -m "branch conflict A"

git checkout -q main
echo "conflict from main B" > conflict.txt
git add conflict.txt
git commit -q -m "main conflict B"

cat > "$FIX/list.json" <<'JSON'
[
  {
    "id": "test-conflict",
    "title": "Conflict bead",
    "labels": ["reviewed", "cleared:abcdef0", "merge-queue"],
    "created_at": "2026-10-15T18:30:00Z"
  }
]
JSON

cat > "$FIX/comments.json" <<'JSON'
[
  {
    "text": "branch fleet/conflict-branch\nLAND-SUMMARY\nWHAT: Conflict file\nWHY: Test conflict\nEFFECT: None",
    "author": "imp-conf",
    "created_at": "2026-10-15T19:00:00Z"
  },
  {
    "text": "VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: test-conflict base..tip branch fleet/conflict-branch\nGate: fleet-check PASS for tip",
    "author": "rev-1",
    "created_at": "2026-10-15T20:00:00Z"
  }
]
JSON

rm -f "$FIX/fleet-send.log" "$FIX/bd-updates.log"
out=$(bash "$HERE/bin/fleet-merge-train" 2>&1)

has "$out" "MERGE CONFLICT" "3f detected merge conflict"
has "$(cat "$FIX/fleet-send.log" 2>/dev/null)" "[urgent] Merge conflict on test-conflict (fleet/conflict-branch)" "3g sent [urgent] message to merger"
vupd=$(cat "$FIX/bd-updates.log" 2>/dev/null || true)
has "$vupd" "--add-label merge-blocked" "3h marked bead merge-blocked"

# ==============================================================================
# 4. bin/fleet-heavy --pool fast
# ==============================================================================
echo "=== 4. bin/fleet-heavy pool separation tests ==="

out_fast=$(bash "$HERE/bin/fleet-heavy" --pool fast echo "pool-fast-ok" 2>&1)
has "$out_fast" "pool-fast-ok" "4a fleet-heavy --pool fast executes command"

out_full=$(bash "$HERE/bin/fleet-heavy" echo "pool-full-ok" 2>&1)
has "$out_full" "pool-full-ok" "4b fleet-heavy default pool executes command"

# Check pool dir separation
[ -d "/tmp/fleet-heavy-fast" ] && ok "4c /tmp/fleet-heavy-fast directory created" || bad "4c /tmp/fleet-heavy-fast missing"

# ==============================================================================
# 5. remote/run-lane.sh Pre-Flight Hydration
# ==============================================================================
echo "=== 5. remote/run-lane.sh context hydration tests ==="

has "$(cat "$HERE/remote/run-lane.sh")" "Pre-Hydrated Context for" "5a run-lane.sh contains Pre-Hydrated Context header"
has "$(cat "$HERE/remote/run-lane.sh")" "FLEET_HYDRATE_CONTEXT" "5b run-lane.sh checks FLEET_HYDRATE_CONTEXT toggle"

# ==============================================================================
# 6. remote/autopilot.sh Hotspots & Quiet Operation
# ==============================================================================
echo "=== 6. remote/autopilot.sh tests ==="

has "$(cat "$HERE/remote/autopilot.sh")" "origin/fleet/*" "6a autopilot calculates hotspots from origin/fleet/*"
has "$(cat "$HERE/remote/autopilot.sh")" "coord.state.json" "6b autopilot checks coord busy state"
has "$(cat "$HERE/remote/autopilot.sh")" "180" "6c autopilot uses 180s cooldown"
hasnt "$(cat "$HERE/remote/autopilot.sh")" "claimed bead; waking coord" "6d chatty line 33 removed"

echo
echo "=================================================="
echo "STAGE 4 TEST RESULTS: PASS=$PASS FAIL=$FAIL"
if [ "$FAIL" -gt 0 ]; then
  echo "FAILED TESTS:"
  for ft in "${FAILED_TESTS[@]}"; do
    echo "  - $ft"
  done
  exit 1
fi
exit 0

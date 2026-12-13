#!/usr/bin/env bash
# tests/prune-landed.test.sh — verify remote branch and worktree pruning rules (fleet-qg74)
set -euo pipefail

PASS=0
FAIL=0

ok() { echo "  ok   $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL $1"; [ -n "${2:-}" ] && echo "      $2"; FAIL=$((FAIL + 1)); }
has() {
  local haystack="$1" needle="$2" msg="$3"
  if grep -qF -- "$needle" <<<"$haystack"; then ok "$msg"; else bad "$msg" "expected to find: $needle"; fi
}
hasnt() {
  local haystack="$1" needle="$2" msg="$3"
  if ! grep -qF -- "$needle" <<<"$haystack"; then ok "$msg"; else bad "$msg" "expected NOT to find: $needle"; fi
}

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 1. Syntax checks
echo "1. syntax checks"
bash -n "$DIR/remote/prune-landed.sh" && ok "1a remote/prune-landed.sh syntax is valid" || bad "1a syntax error in prune-landed.sh" ""
[ -f "$DIR/systemd/fleet-prune-landed.service" ] && ok "1b fleet-prune-landed.service exists" || bad "1b service missing" ""
[ -f "$DIR/systemd/fleet-prune-landed.timer" ] && ok "1c fleet-prune-landed.timer exists" || bad "1c timer missing" ""

# Set up test environment
TMP_ROOT="$(mktemp -d /tmp/prune-landed-test-XXXXXX)"
trap 'rm -rf "$TMP_ROOT"' EXIT

MOCK_HOME="$TMP_ROOT/home"
MOCK_FLEET="$MOCK_HOME/.fleet"
REMOTE_REPO="$TMP_ROOT/remote.git"
mkdir -p "$MOCK_HOME" "$MOCK_FLEET"

# Create bare remote repository
git init --bare -q "$REMOTE_REPO"

# Set up git user
export GIT_AUTHOR_NAME="test" GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="test" GIT_COMMITTER_EMAIL="test@example.com"

# Clone to seed remote main
CLONE_SEED="$TMP_ROOT/seed"
git clone -q "$REMOTE_REPO" "$CLONE_SEED"
(
  cd "$CLONE_SEED"
  git checkout -q -b main
  echo "init" > README.md
  git add README.md
  git commit -q -m "initial commit"
  git push -q origin main
)

# 2. Hub remote pruning behavior (is_hub=1)
echo "2. hub remote pruning behavior (is_hub=1)"
old_ts=$(( $(date +%s) - 100000 ))

# Create remote branches with backdated timestamps:
# Branch A: fleet/merged-ancestor (merged into main, idle > 1h)
(
  cd "$CLONE_SEED"
  git checkout -q -b fleet/merged-ancestor main
  echo "feature A" > a.txt
  git add a.txt
  GIT_COMMITTER_DATE="@$old_ts" git commit -q -m "feature A" --date="@$old_ts"
  git push -q origin fleet/merged-ancestor
  git checkout -q main
  git merge -q --no-ff fleet/merged-ancestor -m "Merge fleet/merged-ancestor"
  git push -q origin main
)

# Branch B: fleet/unmerged-work (NOT an ancestor, idle > 1h)
(
  cd "$CLONE_SEED"
  git checkout -q -b fleet/unmerged-work main
  echo "unmerged work" > b.txt
  git add b.txt
  GIT_COMMITTER_DATE="@$old_ts" git commit -q -m "unmerged feature B" --date="@$old_ts"
  git push -q origin fleet/unmerged-work
)

# Branch C: non-fleet/merged (tmux or personal branch, merged into main, idle > 24h)
(
  cd "$CLONE_SEED"
  git checkout -q -b tmux/merged-branch main
  echo "tmux feature" > c.txt
  git add c.txt
  GIT_COMMITTER_DATE="@$old_ts" git commit -q -m "tmux commit" --date="@$old_ts"
  git push -q origin tmux/merged-branch
  git checkout -q main
  git merge -q --no-ff tmux/merged-branch -m "Merge tmux/merged-branch"
  git push -q origin main
)

# Create hub checkout at $MOCK_HOME/fleet (simulating hub layout where $P=fleet-manager but repo is ~/fleet)
git clone -q "$REMOTE_REPO" "$MOCK_HOME/fleet"
echo "fleet-manager" > "$MOCK_FLEET/project"
echo "fleet-manager" > "$MOCK_FLEET/vm"
echo "main" > "$MOCK_FLEET/default-branch"

# Run prune-landed on the hub
HOME="$MOCK_HOME" FLEET_VM="fleet-manager" bash "$DIR/remote/prune-landed.sh"

# Verify remote branches on origin:
remote_branches=$(git -C "$REMOTE_REPO" branch --list)
hasnt "$remote_branches" "fleet/merged-ancestor" "2a merged ancestor under fleet/* was pruned on the hub"
has "$remote_branches" "fleet/unmerged-work" "2b unmerged work under fleet/* was preserved on the hub"
has "$remote_branches" "tmux/merged-branch" "2c non-fleet branch was preserved on the hub (never deleted)"

# 2d. Lease protection against race conditions: concurrent push prevents deletion
echo "2d. lease protection against concurrent push race (force-with-lease)"
(
  cd "$CLONE_SEED"
  git checkout -q -b fleet/raced-branch main
  echo "raced feature" > raced.txt
  git add raced.txt
  GIT_COMMITTER_DATE="@$old_ts" git commit -q -m "raced feature" --date="@$old_ts"
  git push -q origin fleet/raced-branch
  git checkout -q main
  git merge -q --no-ff fleet/raced-branch -m "Merge fleet/raced-branch"
  git push -q origin main
)

# Fetch into hub clone so it knows the old SHA
git -C "$MOCK_HOME/fleet" fetch -q origin "+refs/heads/*:refs/remotes/origin/*"

# Now simulate concurrent push on origin right after fetch
(
  cd "$CLONE_SEED"
  git checkout -q fleet/raced-branch
  echo "concurrent commit" >> raced.txt
  git commit -q -am "concurrent commit"
  git push -q origin fleet/raced-branch
  git checkout -q main
)

# Run prune-landed with git fetch stubbed to simulate concurrent push occurring between fetch and push
BIN_DIR="$TMP_ROOT/bin"
mkdir -p "$BIN_DIR"
cat << 'EOF' > "$BIN_DIR/git"
#!/usr/bin/env bash
if [ "$1" = "fetch" ]; then
  exit 0
fi
exec /usr/bin/git "$@"
EOF
chmod +x "$BIN_DIR/git"

PATH="$BIN_DIR:$PATH" HOME="$MOCK_HOME" FLEET_VM="fleet-manager" bash "$DIR/remote/prune-landed.sh"

remote_branches_after_race=$(git -C "$REMOTE_REPO" branch --list)
has "$remote_branches_after_race" "fleet/raced-branch" "2d concurrent push prevented deletion via lease check"

# 3. Lock coordination with sync-canonical.lock
echo "3. lock coordination with sync-canonical.lock"
# Acquire lock
exec 7>"$MOCK_FLEET/sync-canonical.lock"
flock 7

# Run prune-landed with lock held
rm -f "$MOCK_FLEET/prune.log"
HOME="$MOCK_HOME" FLEET_VM="fleet-manager" FLEET_LOCK_WAIT=1 timeout 5 bash "$DIR/remote/prune-landed.sh" || true

has "$(cat "$MOCK_FLEET/prune.log" 2>/dev/null || echo "")" "sync-canonical.lock is held" "3a prune-landed skips cleanly when sync-canonical.lock held"

flock -u 7
exec 7>&-

# 3b. Hub local worktree preservation and missing project fallback
echo "3b. hub local worktree preservation and missing project fallback"
# On the hub, non-fleet worktrees must be preserved
MOCK_WT_TMUX="$MOCK_HOME/worktrees/tmux-worktree"
(
  cd "$MOCK_HOME/fleet"
  git checkout -q main
  git branch -q tmux/local-branch main
  git worktree add -q "$MOCK_WT_TMUX" tmux/local-branch
)
find "$MOCK_WT_TMUX" -exec touch -d '3 hours ago' {} +

# Run prune-landed on the hub
HOME="$MOCK_HOME" FLEET_VM="fleet-manager" bash "$DIR/remote/prune-landed.sh"
[ -d "$MOCK_WT_TMUX" ] && ok "3b non-fleet local worktree preserved on the hub" || bad "3b non-fleet worktree was removed on hub"
grep -q "tmux/local-branch" <<<"$(git -C "$MOCK_HOME/fleet" branch --list)" && ok "3c non-fleet local branch preserved on the hub" || bad "3c non-fleet local branch deleted on hub"

# Test missing ~/.fleet/project on hub: should fall back to ~/fleet
rm -f "$MOCK_FLEET/project"
HOME="$MOCK_HOME" FLEET_VM="fleet-manager" bash "$DIR/remote/prune-landed.sh"
ok "3d fresh hub without ~/.fleet/project falls back to ~/fleet"

# 4. Project VM remote pruning behavior (is_hub=0)
echo "4. project VM remote pruning behavior (is_hub=0)"
echo "test-project" > "$MOCK_FLEET/project"
echo "test-vm" > "$MOCK_FLEET/vm"
mv "$MOCK_HOME/fleet" "$MOCK_HOME/test-project"

# On a project VM, tmux/merged-branch (idle > 24h, merged into main) can be pruned per project policy
HOME="$MOCK_HOME" FLEET_VM="test-vm" bash "$DIR/remote/prune-landed.sh"

remote_branches_vm=$(git -C "$REMOTE_REPO" branch --list)
hasnt "$remote_branches_vm" "tmux/merged-branch" "4a non-fleet merged branch pruned on project VM after 24h idle"
has "$remote_branches_vm" "fleet/unmerged-work" "4b unmerged work under fleet/* still preserved on project VM"

# 4b2. fleet-x9rkb: unlanded round-2 tip on remote fleet/* branch referencing closed bead MUST be preserved
(
  cd "$MOCK_HOME/test-project"
  git checkout -q -b fleet/impl-round2 main
  echo "round 2 unlanded code" > r2.txt
  git add r2.txt
  GIT_COMMITTER_DATE="@$old_ts" git commit -q -m "tp-aaa: round 2 fix" --date="@$old_ts"
  git push -q origin fleet/impl-round2
  git checkout -q main
)
HOME="$MOCK_HOME" FLEET_VM="test-vm" bash "$DIR/remote/prune-landed.sh"
remote_branches_vm2=$(git -C "$REMOTE_REPO" branch --list)
has "$remote_branches_vm2" "fleet/impl-round2" "4b2 unlanded round-2 tip on fleet/* branch preserved even if bead closed (fleet-x9rkb)"

# 4c. Project VM missing project directory must NOT fall back to ~/fleet
# Create real tooling git repo at ~/fleet with a non-fleet branch that would be pruned under project VM rules
TOOLING_REMOTE="$TMP_ROOT/tooling.git"
git init --bare -q "$TOOLING_REMOTE"
git clone -q "$TOOLING_REMOTE" "$MOCK_HOME/fleet"
(
  cd "$MOCK_HOME/fleet"
  git checkout -q -b main
  echo "tooling init" > t.txt
  git add t.txt
  git commit -q -m "tooling init"
  git push -q origin main
  git checkout -q -b tmux/tooling-test main
  echo "tmux tool" > tt.txt
  git add tt.txt
  GIT_COMMITTER_DATE="@$old_ts" git commit -q -m "tmux tool" --date="@$old_ts"
  git push -q origin tmux/tooling-test
  git checkout -q main
  git merge -q --no-ff tmux/tooling-test -m "Merge tmux tool"
  git push -q origin main
)

# Test with nonexistent project: must exit 0 and NOT touch ~/fleet or delete tmux/tooling-test
echo "nonexistent-project" > "$MOCK_FLEET/project"
HOME="$MOCK_HOME" FLEET_VM="test-vm" bash "$DIR/remote/prune-landed.sh"

tooling_branches=$(git -C "$TOOLING_REMOTE" branch --list)
has "$tooling_branches" "tmux/tooling-test" "4c missing project dir on project VM exits without pruning ~/fleet"

# Also test with missing ~/.fleet/project on a project VM (FLEET_VM=test-vm): must NOT treat as hub
rm -f "$MOCK_FLEET/project"
HOME="$MOCK_HOME" FLEET_VM="test-vm" bash "$DIR/remote/prune-landed.sh"
tooling_branches_after=$(git -C "$TOOLING_REMOTE" branch --list)
has "$tooling_branches_after" "tmux/tooling-test" "4d missing project file on project VM does not fall back to hub"

echo "test-project" > "$MOCK_FLEET/project"
rm -rf "$MOCK_HOME/fleet"

# 5. Local worktree and branch pruning (project VM)
echo "5. local worktree and branch pruning (project VM)"
MOCK_WT="$MOCK_HOME/worktrees/test-project-landed"
(
  cd "$MOCK_HOME/test-project"
  git checkout -q main
  git branch -q fleet/local-landed main
  git worktree add -q "$MOCK_WT" fleet/local-landed
)

# Backdate worktree directory and all files inside so it appears idle (> 3h old)
find "$MOCK_WT" -exec touch -d '3 hours ago' {} +

# Run prune-landed
HOME="$MOCK_HOME" FLEET_VM="test-vm" bash "$DIR/remote/prune-landed.sh"

[ ! -d "$MOCK_WT" ] && ok "5a landed local worktree was pruned" || bad "5a landed worktree still exists"
local_branches=$(git -C "$MOCK_HOME/test-project" branch --list)
hasnt "$local_branches" "fleet/local-landed" "5b landed local branch was deleted"

# 6. Local-only fleet/* branches that landed in another form (bead closed + merged), 2026-10-19
echo "6. local-only branches landed in another form (project VM)"
STUB="$TMP_ROOT/stubbin"; mkdir -p "$STUB"
cat > "$STUB/bd" <<'BD'
#!/usr/bin/env bash
case "$1 $2" in
  "config get") echo 'tp' ;;
  "list --all") echo '[{"id":"tp-merge-slot"}]' ;;
  "show tp-aaa") echo '[{"id":"tp-aaa","status":"closed","labels":["merged","reviewed"]}]' ;;
  "show tp-bbb") echo '[{"id":"tp-bbb","status":"open","labels":[]}]' ;;
  "show tp-ccc") echo '[{"id":"tp-ccc","status":"closed","labels":["merge-queue"]}]' ;;
  "show tp-ddd") echo '[{"id":"tp-ddd","status":"closed","labels":["merged","parked"]}]' ;;
  *) echo '[]' ;;
esac
BD
chmod +x "$STUB/bd"
(
  cd "$MOCK_HOME/test-project"
  mk() { git checkout -q -b "$1" main; echo "$1" > "f-${1#fleet/}"; git add .; GIT_COMMITTER_DATE="@$3" git commit -q -m "$2" --date="@$3"; git checkout -q main; }
  old=$(( $(date +%s) - 300000 ))
  mk fleet/lo-merged "tp-aaa: redone on main" "$old"
  mk fleet/lo-open "tp-bbb: still open" "$old"
  mk fleet/lo-queue "tp-ccc: closed but never merged" "$old"
  mk fleet/lo-parked "tp-ddd: parked" "$old"
  mk fleet/lo-mixed "tp-aaa and tp-bbb" "$old"
  mk fleet/lo-fresh "tp-aaa: recent" "$(date +%s)"
)
PATH="$STUB:$PATH" HOME="$MOCK_HOME" FLEET_VM="test-vm" bash "$DIR/remote/prune-landed.sh"
lb=$(git -C "$MOCK_HOME/test-project" branch --list)
hasnt "$lb" "fleet/lo-merged" "6a local branch whose bead is closed+merged, idle 2d, is deleted"
[ -s "$MOCK_FLEET/archive/branches/fleet_lo-merged.bundle" ] && ok "6b it is bundled to ~/.fleet/archive first" || bad "6b no bundle"
git -C "$MOCK_HOME/test-project" bundle verify -q "$MOCK_FLEET/archive/branches/fleet_lo-merged.bundle" >/dev/null 2>&1 && ok "6c the bundle verifies" || bad "6c bundle does not verify"
has "$lb" "fleet/lo-open" "6d open bead keeps the branch"
has "$lb" "fleet/lo-queue" "6e closed but not labelled merged keeps the branch"
has "$lb" "fleet/lo-parked" "6f parked keeps the branch"
has "$lb" "fleet/lo-mixed" "6g one open bead among several keeps the branch"
has "$lb" "fleet/lo-fresh" "6h a branch touched in the last 2 days is kept"

echo
echo "prune-landed tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

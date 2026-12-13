#!/usr/bin/env bash
# tests/sync-canonical.test.sh — tests for remote/sync-canonical.sh (fleet-j8pe)
set -euo pipefail

ROOT=$(mktemp -d /tmp/sync-canonical-test.XXXXXX)
cleanup() {
  rm -rf "$ROOT"
}
trap cleanup EXIT

MOCK_HOME="$ROOT/home"
mkdir -p "$MOCK_HOME/.fleet"
MOCK_ORIGIN="$ROOT/origin.git"

# Initialize bare origin repository
git init -q --bare -b main "$MOCK_ORIGIN"
init_work="$ROOT/init-work"
git init -q -b main "$init_work"
git -C "$init_work" config user.name "Test Committer"
git -C "$init_work" config user.email "test@example.com"
echo "hello from origin" > "$init_work/README.md"
git -C "$init_work" add README.md
git -C "$init_work" commit -q -m "initial commit on main"
git -C "$init_work" remote add origin "$MOCK_ORIGIN"
git -C "$init_work" push -q origin main

# Clone fleet checkout (which FLEET_REPO_DIR points to)
git clone -q "$MOCK_ORIGIN" "$MOCK_HOME/fleet"
git -C "$MOCK_HOME/fleet" config user.name "Test Committer"
git -C "$MOCK_HOME/fleet" config user.email "test@example.com"

# Clone a second clone at fleet-manager (matching the hub layout: ~/fleet and ~/fleet-manager)
git clone -q "$MOCK_ORIGIN" "$MOCK_HOME/fleet-manager"
git -C "$MOCK_HOME/fleet-manager" config user.name "Test Committer"
git -C "$MOCK_HOME/fleet-manager" config user.email "test@example.com"

PASS=0
FAIL=0

pass() { echo "  ok   $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL $1: $2"; FAIL=$((FAIL + 1)); }

echo "1. directory resolution precedence and isolation (fleet-j8pe)"

# Set up ~/.fleet/env and ~/.fleet/project
cat > "$MOCK_HOME/.fleet/env" << EOF
export FLEET_VM=fleet-manager FLEET_PROJECT=fleet-manager FLEET_PROJECT_DIR=$MOCK_HOME/fleet FLEET_REPO_DIR=$MOCK_HOME/fleet FLEET_HUB=fleet-manager
EOF
echo "fleet-manager" > "$MOCK_HOME/.fleet/project"
echo "main" > "$MOCK_HOME/.fleet/default-branch"

# 1a. Verify FLEET_REPO_DIR in ~/.fleet/env takes precedence over ~/$P
# Advance origin with a new commit
echo "commit 2" >> "$init_work/README.md"
git -C "$init_work" commit -q -am "commit 2"
git -C "$init_work" push -q origin main

# Run sync-canonical.sh with HOME=$MOCK_HOME
HOME="$MOCK_HOME" bash remote/sync-canonical.sh

tip_fleet=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)
tip_origin=$(git -C "$init_work" rev-parse HEAD)
tip_manager=$(git -C "$MOCK_HOME/fleet-manager" rev-parse HEAD)

if [ "$tip_fleet" = "$tip_origin" ]; then
  pass "1a sync-canonical resolves FLEET_REPO_DIR from env and updates ~/fleet to origin tip"
else
  fail "1a fleet update" "fleet=$tip_fleet expected=$tip_origin"
fi

if [ "$tip_manager" != "$tip_origin" ]; then
  pass "1b ~/fleet-manager is not touched because FLEET_REPO_DIR took precedence"
else
  fail "1b fleet-manager touched" "manager=$tip_manager origin=$tip_origin"
fi

# 1c. Caller's inherited environment does not override ~/.fleet/env
echo "commit 3" >> "$init_work/README.md"
git -C "$init_work" commit -q -am "commit 3"
git -C "$init_work" push -q origin main

stray_dir="$ROOT/stray-worktree"
mkdir -p "$stray_dir"
HOME="$MOCK_HOME" FLEET_REPO_DIR="$stray_dir" FLEET_PROJECT_DIR="$stray_dir" bash remote/sync-canonical.sh

tip_fleet3=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)
tip_origin3=$(git -C "$init_work" rev-parse HEAD)
if [ "$tip_fleet3" = "$tip_origin3" ]; then
  pass "1c caller inherited FLEET_REPO_DIR does not hijack sync-canonical directory resolution"
else
  fail "1c inherited env isolation" "fleet=$tip_fleet3 expected=$tip_origin3"
fi

echo "2. clean off-main reset and rescue test (fleet-xhi8)"

# 2a. Check ~/fleet out to a feature branch while clean; sync-canonical resets it back to main
git -C "$MOCK_HOME/fleet" checkout -q -b fleet/idle-lanes
git -C "$MOCK_HOME/fleet" push -q origin fleet/idle-lanes
rm -f "$MOCK_HOME/.fleet/provision-warnings"

# Run sync-canonical.sh
HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
curr_branch_after=$(git -C "$MOCK_HOME/fleet" rev-parse --abbrev-ref HEAD)
if [ "$curr_branch_after" = "main" ] && grep -q "canonical ~/fleet was on clean pushed fleet/idle-lanes; switching to main" <<<"$warns"; then
  pass "2a clean pushed off-main checkout is reset back to main"
else
  fail "2a clean off-main reset" "branch=$curr_branch_after warns=$warns"
fi

# 2b. Clean off-main checkout with local unpushed commits rescues commits before resetting
git -C "$MOCK_HOME/fleet" checkout -q -b fleet/unpushed-work
echo "unpushed feature code" >> "$MOCK_HOME/fleet/feature.txt"
git -C "$MOCK_HOME/fleet" add feature.txt && git -C "$MOCK_HOME/fleet" commit -q -m "unpushed feature"
unpushed_sha=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)
rm -f "$MOCK_HOME/.fleet/provision-warnings"

HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_unpushed=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
branch_after_2b=$(git -C "$MOCK_HOME/fleet" rev-parse --abbrev-ref HEAD)
rescued_offmain=$(grep -o "fleet/rescued-[^ ;]*" <<<"$warns_unpushed" | head -n1 || echo "")
if [ "$branch_after_2b" = "main" ] && [ -n "$rescued_offmain" ] && [ "$(git -C "$MOCK_HOME/fleet" rev-parse "$rescued_offmain")" = "$unpushed_sha" ]; then
  pass "2b clean off-main checkout with unpushed commits rescues commits to $rescued_offmain and resets to main"
else
  fail "2b unpushed off-main rescue" "branch=$branch_after_2b rescued=$rescued_offmain warns=$warns_unpushed"
fi

# 2c. Local main has unpushed commits while checked out on another clean branch;
# switching back does not overwrite main's commits; they are rescued to fleet/rescued-*
git -C "$MOCK_HOME/fleet" checkout -q main
echo "local main work" >> "$MOCK_HOME/fleet/README.md"
git -C "$MOCK_HOME/fleet" commit -q -am "unpushed on main"
main_unpushed_sha=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)

# Now switch to clean pushed branch
git -C "$MOCK_HOME/fleet" checkout -q fleet/idle-lanes
rm -f "$MOCK_HOME/.fleet/provision-warnings"

HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_main_unpushed=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
branch_after_2c=$(git -C "$MOCK_HOME/fleet" rev-parse --abbrev-ref HEAD)
rescued_main=$(grep -o "fleet/rescued-[^ ;]*" <<<"$warns_main_unpushed" | head -n1 || echo "")
if [ "$branch_after_2c" = "main" ] && [ -n "$rescued_main" ] && [ "$(git -C "$MOCK_HOME/fleet" rev-parse "$rescued_main")" = "$main_unpushed_sha" ]; then
  pass "2c unpushed commits on main are rescued when switching from another clean branch"
else
  fail "2c unpushed commits on main rescue" "branch=$branch_after_2c rescued=$rescued_main warns=$warns_main_unpushed"
fi

# 2d. Untracked file colliding with tracked file on main prevents switch safely
# Add a new file on origin/main
echo "origin content" > "$init_work/colliding-file.txt"
git -C "$init_work" add colliding-file.txt && git -C "$init_work" commit -q -m "add colliding file"
git -C "$init_work" push -q origin main

# Switch to off-main branch and create untracked file with same name
git -C "$MOCK_HOME/fleet" checkout -q -b fleet/colliding-branch
echo "untracked local content" > "$MOCK_HOME/fleet/colliding-file.txt"
rm -f "$MOCK_HOME/.fleet/provision-warnings"

HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_colliding=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
branch_after_2d=$(git -C "$MOCK_HOME/fleet" rev-parse --abbrev-ref HEAD)
if [ "$branch_after_2d" = "fleet/colliding-branch" ] && grep -q "has local file colliding with reset target main.*colliding-file.txt.*not resetting" <<<"$warns_colliding" && [ -f "$MOCK_HOME/fleet/colliding-file.txt" ]; then
  pass "2d untracked file collision prevents switch safely without destroying untracked file"
else
  fail "2d collision safety" "branch=$branch_after_2d warns=$warns_colliding"
fi

# Clean up colliding file and switch back
rm -f "$MOCK_HOME/fleet/colliding-file.txt"
git -C "$MOCK_HOME/fleet" checkout -q main

# 2e. Untracked parent directory file collision (origin adds sub/file.txt while sub is untracked file) (review finding)
mkdir -p "$init_work/nested"
echo "origin nested content" > "$init_work/nested/file.txt"
git -C "$init_work" add nested/file.txt && git -C "$init_work" commit -q -m "add nested file"
git -C "$init_work" push -q origin main

# Switch to off-main branch and create untracked regular file at parent path 'nested'
git -C "$MOCK_HOME/fleet" checkout -q -b fleet/parent-colliding
echo "untracked parent regular file" > "$MOCK_HOME/fleet/nested"
rm -f "$MOCK_HOME/.fleet/provision-warnings"

HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_parent_col=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
branch_after_2e=$(git -C "$MOCK_HOME/fleet" rev-parse --abbrev-ref HEAD)
if [ "$branch_after_2e" = "fleet/parent-colliding" ] && grep -q "has local file colliding with reset target main" <<<"$warns_parent_col" && [ -f "$MOCK_HOME/fleet/nested" ]; then
  pass "2e untracked parent file collision prevents switch safely without destroying parent file"
else
  fail "2e parent collision safety" "branch=$branch_after_2e warns=$warns_parent_col"
fi

rm -f "$MOCK_HOME/fleet/nested"
git -C "$MOCK_HOME/fleet" checkout -q main

# 2f. Rename in origin target with local untracked file at destination path (review finding)
echo "rename source" > "$init_work/rename-source.txt"
git -C "$init_work" add rename-source.txt && git -C "$init_work" commit -q -m "add rename source"
git -C "$init_work" push -q origin main
git -C "$MOCK_HOME/fleet" pull -q origin main

# Origin renames rename-source.txt -> rename-dest.txt
git -C "$init_work" mv rename-source.txt rename-dest.txt
git -C "$init_work" commit -q -m "rename source to dest"
git -C "$init_work" push -q origin main

# Switch to off-main branch and create untracked file at rename-dest.txt
git -C "$MOCK_HOME/fleet" checkout -q -b fleet/rename-colliding
echo "untracked content at destination" > "$MOCK_HOME/fleet/rename-dest.txt"
rm -f "$MOCK_HOME/.fleet/provision-warnings"

HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_rename=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
branch_after_2f=$(git -C "$MOCK_HOME/fleet" rev-parse --abbrev-ref HEAD)
if [ "$branch_after_2f" = "fleet/rename-colliding" ] && grep -q "has local file colliding with reset target main" <<<"$warns_rename" && [ -f "$MOCK_HOME/fleet/rename-dest.txt" ]; then
  pass "2f origin rename colliding with local untracked destination file prevents reset safely (--no-renames)"
else
  fail "2f rename collision safety" "branch=$branch_after_2f warns=$warns_rename"
fi

rm -f "$MOCK_HOME/fleet/rename-dest.txt"
git -C "$MOCK_HOME/fleet" checkout -q main
git -C "$MOCK_HOME/fleet" reset -q --hard origin/main

# 2g. Tracked parent file transition is permitted without false collision (review finding)
# Off-main branch has tracked file 'item'
git -C "$MOCK_HOME/fleet" checkout -q -b fleet/tracked-parent
echo "tracked single file" > "$MOCK_HOME/fleet/item"
git -C "$MOCK_HOME/fleet" add item && git -C "$MOCK_HOME/fleet" commit -q -m "track item file"
git -C "$MOCK_HOME/fleet" push -q origin fleet/tracked-parent

# Origin main has item/child.txt
mkdir -p "$init_work/item"
echo "child file" > "$init_work/item/child.txt"
git -C "$init_work" add item/child.txt && git -C "$init_work" commit -q -m "add item child"
git -C "$init_work" push -q origin main

rm -f "$MOCK_HOME/.fleet/provision-warnings"
HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_tracked=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
branch_after_2g=$(git -C "$MOCK_HOME/fleet" rev-parse --abbrev-ref HEAD)
if [ "$branch_after_2g" = "main" ] && [ -f "$MOCK_HOME/fleet/item/child.txt" ]; then
  pass "2g tracked parent file replacement by directory/file on main is permitted cleanly"
else
  fail "2g tracked parent replacement" "branch=$branch_after_2g warns=$warns_tracked"
fi

# 2h. Untracked file with brackets in filename does not match tracked glob target (review finding)
echo "tracked plain file" > "$init_work/a1.txt"
git -C "$init_work" add a1.txt && git -C "$init_work" commit -q -m "add a1.txt"
git -C "$init_work" push -q origin main
git -C "$MOCK_HOME/fleet" pull -q origin main

# Origin adds a[1].txt
echo "origin a[1].txt content" > "$init_work/a[1].txt"
git -C "$init_work" add "a[1].txt" && git -C "$init_work" commit -q -m "add a[1].txt"
git -C "$init_work" push -q origin main

# Switch to off-main branch and create untracked file at a[1].txt
git -C "$MOCK_HOME/fleet" checkout -q -b fleet/glob-colliding
echo "untracked local bracket file" > "$MOCK_HOME/fleet/a[1].txt"
rm -f "$MOCK_HOME/.fleet/provision-warnings"

HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_glob=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
branch_after_2h=$(git -C "$MOCK_HOME/fleet" rev-parse --abbrev-ref HEAD)
if [ "$branch_after_2h" = "fleet/glob-colliding" ] && grep -q "has local file colliding with reset target main" <<<"$warns_glob" && [ -f "$MOCK_HOME/fleet/a[1].txt" ]; then
  pass "2h untracked bracket file does not falsely match tracked pathspec and prevents reset safely (:(literal))"
else
  fail "2h bracket collision safety" "branch=$branch_after_2h warns=$warns_glob"
fi

rm -f "$MOCK_HOME/fleet/a[1].txt"
git -C "$MOCK_HOME/fleet" checkout -q main
git -C "$MOCK_HOME/fleet" reset -q --hard origin/main

# 2i. Untracked ignored file is not overwritten when switching to branch tracking that path (review finding)
# On local main, add and commit cache.bin
echo "committed main cache" > "$MOCK_HOME/fleet/cache.bin"
git -C "$MOCK_HOME/fleet" add cache.bin && git -C "$MOCK_HOME/fleet" commit -q -m "commit cache on main"

# Switch to off-main branch and ignore cache.bin, with local untracked content
git -C "$MOCK_HOME/fleet" checkout -q -b fleet/ignored-colliding
git -C "$MOCK_HOME/fleet" rm -q cache.bin
echo "cache.bin" >> "$MOCK_HOME/fleet/.gitignore"
git -C "$MOCK_HOME/fleet" add .gitignore && git -C "$MOCK_HOME/fleet" commit -q -m "ignore cache.bin"
git -C "$MOCK_HOME/fleet" push -q origin fleet/ignored-colliding
echo "precious local untracked ignored cache" > "$MOCK_HOME/fleet/cache.bin"
rm -f "$MOCK_HOME/.fleet/provision-warnings"

HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_ignored=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
branch_after_2i=$(git -C "$MOCK_HOME/fleet" rev-parse --abbrev-ref HEAD)
if [ "$branch_after_2i" = "fleet/ignored-colliding" ] && grep -q "failed to switch to main; not resetting" <<<"$warns_ignored" && grep -q "precious local untracked ignored cache" "$MOCK_HOME/fleet/cache.bin"; then
  pass "2i untracked ignored file is protected from overwrite on switch (--no-overwrite-ignore)"
else
  fail "2i ignored file safety" "branch=$branch_after_2i warns=$warns_ignored"
fi

rm -f "$MOCK_HOME/fleet/cache.bin"
git -C "$MOCK_HOME/fleet" checkout -q main
git -C "$MOCK_HOME/fleet" reset -q --hard origin/main

# 2j. Directory-to-file collision: origin replaces directory with file while directory contains untracked file (review finding)
# On origin main, have directory bundle/ with file tracked.txt
mkdir -p "$init_work/bundle"
echo "tracked bundle file" > "$init_work/bundle/tracked.txt"
git -C "$init_work" add bundle/tracked.txt && git -C "$init_work" commit -q -m "add bundle directory"
git -C "$init_work" push -q origin main
git -C "$MOCK_HOME/fleet" pull -q origin main

# Switch to off-main branch and add untracked precious file in bundle/
git -C "$MOCK_HOME/fleet" checkout -q -b fleet/dir-file-colliding
echo "precious local untracked file in bundle" > "$MOCK_HOME/fleet/bundle/precious.txt"

# On origin main, remove bundle/ directory and replace with regular file named 'bundle'
rm -rf "$init_work/bundle"
echo "replacement regular file" > "$init_work/bundle"
git -C "$init_work" add -A bundle && git -C "$init_work" commit -q -m "replace bundle dir with file"
git -C "$init_work" push -q origin main

rm -f "$MOCK_HOME/.fleet/provision-warnings"
HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_dir_col=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
branch_after_2j=$(git -C "$MOCK_HOME/fleet" rev-parse --abbrev-ref HEAD)
if [ "$branch_after_2j" = "fleet/dir-file-colliding" ] && grep -q "has local file colliding with reset target main" <<<"$warns_dir_col" && [ -f "$MOCK_HOME/fleet/bundle/precious.txt" ]; then
  pass "2j directory-to-file collision with untracked contents prevents reset safely"
else
  fail "2j directory-to-file collision" "branch=$branch_after_2j warns=$warns_dir_col"
fi

rm -rf "$MOCK_HOME/fleet/bundle"
git -C "$MOCK_HOME/fleet" checkout -q main
git -C "$MOCK_HOME/fleet" reset -q --hard origin/main

# 2k. Failed rescue branch creation refuses reset safely (review finding)
git -C "$MOCK_HOME/fleet" checkout -q -b fleet/rescue-fail
echo "unpushed rescue work" >> "$MOCK_HOME/fleet/README.md"
git -C "$MOCK_HOME/fleet" commit -q -am "unpushed rescue commit"
unpushed_sha_2k=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)

chmod -R 555 "$MOCK_HOME/fleet/.git/refs"
rm -f "$MOCK_HOME/.fleet/provision-warnings"

HOME="$MOCK_HOME" bash remote/sync-canonical.sh

chmod -R 755 "$MOCK_HOME/fleet/.git/refs"

warns_rf=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
branch_after_2k=$(git -C "$MOCK_HOME/fleet" rev-parse --abbrev-ref HEAD)
curr_sha_2k=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)
if [ "$branch_after_2k" = "fleet/rescue-fail" ] && grep -q "failed to create rescue branch for fleet/rescue-fail; not resetting" <<<"$warns_rf" && [ "$curr_sha_2k" = "$unpushed_sha_2k" ]; then
  pass "2k failed rescue branch creation stops reset safely without losing unpushed commits"
else
  fail "2k rescue branch failure" "branch=$branch_after_2k warns=$warns_rf"
fi

git -C "$MOCK_HOME/fleet" checkout -q main
git -C "$MOCK_HOME/fleet" reset -q --hard origin/main

echo "3. second defence: refusal when FLEET_REPO_DIR is invalid (fleet-j8pe)"

# 3a. When FLEET_REPO_DIR points to non-existent directory or non-git directory
cat > "$MOCK_HOME/.fleet/env" << EOF
export FLEET_VM=fleet-manager FLEET_PROJECT=fleet-manager FLEET_PROJECT_DIR=$MOCK_HOME/fleet FLEET_REPO_DIR=$MOCK_HOME/nonexistent-dir FLEET_HUB=fleet-manager
EOF
rm -f "$MOCK_HOME/.fleet/provision-warnings"
rc_def=0
HOME="$MOCK_HOME" bash remote/sync-canonical.sh >/dev/null 2>&1 || rc_def=$?

warns_def=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
if [ "$rc_def" -eq 1 ] && grep -q "canonical sync REFUSING: FLEET_REPO_DIR.*is not a git repository" <<<"$warns_def"; then
  pass "3a refuses loudly and exits 1 when FLEET_REPO_DIR is not a git repository"
else
  fail "3a non-git FLEET_REPO_DIR" "rc=$rc_def warns=$warns_def"
fi

# Restore ~/.fleet/env
cat > "$MOCK_HOME/.fleet/env" << EOF
export FLEET_VM=fleet-manager FLEET_PROJECT=fleet-manager FLEET_PROJECT_DIR=$MOCK_HOME/fleet FLEET_REPO_DIR=$MOCK_HOME/fleet FLEET_HUB=fleet-manager
EOF

echo "4. dirty working tree and local commits rescue (fleet-j8pe)"

# 4a. Dirty working tree outside .beads is preserved and warns
echo "local uncommitted edit" >> "$MOCK_HOME/fleet/README.md"
rm -f "$MOCK_HOME/.fleet/provision-warnings"
HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_dirty=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
if grep -q "canonical ~/fleet is dirty (uncommitted changes); not touching it" <<<"$warns_dirty" && grep -q "local uncommitted edit" "$MOCK_HOME/fleet/README.md"; then
  pass "4a dirty working tree is not touched and warns"
else
  fail "4a dirty working tree" "warns=$warns_dirty"
fi

# Clean up working tree edit
git -C "$MOCK_HOME/fleet" checkout -q -- README.md

# 4b. Local ahead commits are rescued to a branch before resetting
echo "local committed work" >> "$MOCK_HOME/fleet/README.md"
git -C "$MOCK_HOME/fleet" commit -q -am "local unpushed commit"
local_sha=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)

rm -f "$MOCK_HOME/.fleet/provision-warnings"
HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_rescue=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
rescued_branch=$(grep -o "fleet/rescued-[^ ;]*" <<<"$warns_rescue" | head -n1 || echo "")
if [ -n "$rescued_branch" ] && [ "$(git -C "$MOCK_HOME/fleet" rev-parse "$rescued_branch")" = "$local_sha" ]; then
  pass "4b local ahead commits are saved to $rescued_branch before resetting"
else
  fail "4b local commit rescue" "branch=$rescued_branch warns=$warns_rescue"
fi

# 4c. Tracked .beads churn is rescued to a patch and reset
mkdir -p "$MOCK_HOME/fleet/.beads"
echo "sync.remote: something" > "$MOCK_HOME/fleet/.beads/config.yaml"
git -C "$MOCK_HOME/fleet" add .beads/config.yaml
git -C "$MOCK_HOME/fleet" commit -q -m "track beads config"
git -C "$MOCK_HOME/fleet" push -q origin main

# Mutate tracked .beads/config.yaml locally
echo "tracker local churn" >> "$MOCK_HOME/fleet/.beads/config.yaml"
rm -f "$MOCK_HOME/.fleet/provision-warnings"
HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_beads=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
if grep -q "canonical ~/fleet had tracker-local .beads changes; saved to rescued-.*.beads.patch and reset" <<<"$warns_beads"; then
  pass "4c tracker-local .beads changes are rescued to patch and reset"
else
  fail "4c tracker-local beads" "warns=$warns_beads"
fi

echo "5. review findings: unreadable env, is_hub guard, and dead code removal (fleet-85wu, fleet-y5sm, fleet-ubl2)"

# 5a. Unreadable ~/.fleet/env (syntax error) logs refusal, exits 1, and touches neither checkout (fleet-85wu)
echo "this is (((not bash" > "$MOCK_HOME/.fleet/env"
rm -f "$MOCK_HOME/.fleet/provision-warnings"
tip_fleet_before=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)
tip_manager_before=$(git -C "$MOCK_HOME/fleet-manager" rev-parse HEAD)

rc_5a=0
err_out5a=$(HOME="$MOCK_HOME" bash remote/sync-canonical.sh 2>&1) || rc_5a=$?
warns_5a=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")

tip_fleet_after=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)
tip_manager_after=$(git -C "$MOCK_HOME/fleet-manager" rev-parse HEAD)

if [ "$rc_5a" -eq 1 ] && grep -q "canonical sync REFUSING: cannot read ~/.fleet/env" <<<"$warns_5a" && \
   [ "$tip_fleet_before" = "$tip_fleet_after" ] && [ "$tip_manager_before" = "$tip_manager_after" ]; then
  pass "5a unreadable ~/.fleet/env refuses loudly, exits 1, and leaves all checkouts untouched"
else
  fail "5a unreadable ~/.fleet/env refusal" "rc=$rc_5a warns=$warns_5a fleet_changed=$([ "$tip_fleet_before" != "$tip_fleet_after" ] && echo yes || echo no)"
fi

# 5a2. Partial source failure in ~/.fleet/env (sets variable then fails) refuses, exits 1, and touches neither checkout (review finding)
cat > "$MOCK_HOME/.fleet/env" << 'EOF'
export FLEET_REPO_DIR=/tmp/fake
this is (((broken
EOF
rm -f "$MOCK_HOME/.fleet/provision-warnings"
tip_fleet_before2=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)
tip_manager_before2=$(git -C "$MOCK_HOME/fleet-manager" rev-parse HEAD)

rc_5a2=0
err_out5a2=$(HOME="$MOCK_HOME" bash remote/sync-canonical.sh 2>&1) || rc_5a2=$?
warns_5a2=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")

tip_fleet_after2=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)
tip_manager_after2=$(git -C "$MOCK_HOME/fleet-manager" rev-parse HEAD)

if [ "$rc_5a2" -eq 1 ] && grep -q "canonical sync REFUSING: cannot read ~/.fleet/env" <<<"$warns_5a2" && \
   [ "$tip_fleet_before2" = "$tip_fleet_after2" ] && [ "$tip_manager_before2" = "$tip_manager_after2" ]; then
  pass "5a2 partial-source failure in ~/.fleet/env refuses loudly, exits 1, and leaves all checkouts untouched"
else
  fail "5a2 partial-source failure refusal" "rc=$rc_5a2 warns=$warns_5a2"
fi

# 5a3. Ambient env_rc in caller environment does not cause successful sync to falsely refuse (review P2 finding)
cat > "$MOCK_HOME/.fleet/env" << EOF
export FLEET_VM=fleet-manager FLEET_PROJECT=fleet-manager FLEET_PROJECT_DIR=$MOCK_HOME/fleet FLEET_REPO_DIR=$MOCK_HOME/fleet FLEET_HUB=fleet-manager
export env_rc=1
EOF
rm -f "$MOCK_HOME/.fleet/provision-warnings"
rc_5a3=0
env_rc=1 HOME="$MOCK_HOME" bash remote/sync-canonical.sh >/dev/null 2>&1 || rc_5a3=$?
warns_5a3=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")

if [ "$rc_5a3" -eq 0 ] && ! grep -q "canonical sync REFUSING: cannot read ~/.fleet/env" <<<"$warns_5a3"; then
  pass "5a3 ambient or exported env_rc=1 does not cause successful sync to falsely refuse"
else
  fail "5a3 ambient env_rc false refusal" "rc=$rc_5a3 warns=$warns_5a3"
fi

# 5b. On non-hub VM, ~/fleet is NOT reset when project is unresolvable (fleet-y5sm)
cat > "$MOCK_HOME/.fleet/env" << EOF
export FLEET_VM=project-vm FLEET_PROJECT=ghost-project FLEET_HUB=fleet-manager
EOF
echo "ghost-project" > "$MOCK_HOME/.fleet/project"
# Advance origin main with new commit
git -C "$init_work" pull -q origin main
echo "ghost origin update" >> "$init_work/README.md"
git -C "$init_work" commit -q -am "ghost origin update"
git -C "$init_work" push -q origin main

fleet_before=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)
HOME="$MOCK_HOME" bash remote/sync-canonical.sh
fleet_after=$(git -C "$MOCK_HOME/fleet" rev-parse HEAD)

if [ "$fleet_before" = "$fleet_after" ]; then
  pass "5b on non-hub VM with unresolvable project, ~/fleet is not touched"
else
  fail "5b non-hub ~/fleet touched" "before=$fleet_before after=$fleet_after"
fi

# NOTE: fleet-2ry8's FIRST half - a FAILED candidate enumeration must refuse instead of resetting - is NOT
# covered by a case here, and the reason is recorded rather than hidden. The only way to make
# `git diff-tree ... refs/remotes/origin/$D` fail in a fixture is to point $D at a ref that does not exist,
# which makes sync-canonical refuse EARLIER with a different message, so it never reaches the collision block;
# any other failure needs an artificially corrupt repository. A case could therefore only assert that the
# handler EXISTS, which is not the same as exercising it. The change is still correct and still warns; if a
# real enumeration failure is ever observed, this is the place to add the case that reproduces it.

# 2l. REGRESSION GUARD, NOT A CONTROL FOR THE CHANGE - MEASURED. A reset target that is a DIRECTORY locally,
# holding IGNORED files, counts as a collision. THIS CASE PASSES ON UNFIXED CODE TOO, and that is the finding:
# plain `git ls-files --others` ALREADY lists ignored files - the --ignored/--exclude-standard flags filter its
# output rather than adding to it - so the rescued change's second hunk, which added a longer invocation here,
# was a NO-OP and has been dropped. The case is kept because the behaviour is worth pinning, and it is labelled
# because a test that passes on both arms is evidence about NEITHER.
mkdir -p "$MOCK_HOME/fleet/dropin"
echo "precious IGNORED local file" > "$MOCK_HOME/fleet/dropin/precious.log"
echo "dropin/" >> "$MOCK_HOME/fleet/.git/info/exclude"

# Origin adds 'dropin' as a regular FILE, while locally 'dropin' is a DIRECTORY. That is 2j's shape - which
# is why 2j does not discriminate: its local contents are UNTRACKED and `git ls-files --others` sees them.
# Here they are IGNORED, which `--others` alone does NOT list, so unfixed code finds no collision, replaces
# the directory, and the ignored file is gone. The fix adds --ignored --exclude-standard and refuses.
#
# Section 5 leaves the mock in a NON-HUB state and runs before this case, so restore the hub layout this case
# needs - the same block the file uses between sections, so it does not depend on which case ran last.
cat > "$MOCK_HOME/.fleet/env" << EOF
export FLEET_VM=fleet-manager FLEET_PROJECT=fleet-manager FLEET_PROJECT_DIR=$MOCK_HOME/fleet FLEET_REPO_DIR=$MOCK_HOME/fleet FLEET_HUB=fleet-manager
EOF
echo "fleet-manager" > "$MOCK_HOME/.fleet/project"

git -C "$MOCK_HOME/fleet" checkout -q main
git -C "$MOCK_HOME/fleet" reset -q --hard origin/main
git -C "$MOCK_HOME/fleet" checkout -q -b fleet/ignored-dir-colliding
rm -rf "$MOCK_HOME/fleet/dropin"
echo "from origin" > "$init_work/dropin"
git -C "$init_work" add dropin && git -C "$init_work" commit -q -m "origin adds file dropin"
git -C "$init_work" push -q origin main
mkdir -p "$MOCK_HOME/fleet/dropin"
echo "precious IGNORED local file" > "$MOCK_HOME/fleet/dropin/precious.log"
rm -f "$MOCK_HOME/.fleet/provision-warnings"

HOME="$MOCK_HOME" bash remote/sync-canonical.sh

warns_2m=$(cat "$MOCK_HOME/.fleet/provision-warnings" 2>/dev/null || echo "")
precious_2m=$(cat "$MOCK_HOME/fleet/dropin/precious.log" 2>/dev/null || echo "GONE")
if [ "$precious_2m" = "precious IGNORED local file" ] && grep -q "has local file colliding with reset target" <<<"$warns_2m"; then
  pass "2l an ignored file inside a reset-target directory counts as a collision"
else
  fail "2l ignored-directory collision safety" "warns=$warns_2m precious=$precious_2m"
fi

rm -rf "$MOCK_HOME/fleet/dropin"

# Restore ~/.fleet/env and ~/.fleet/project for clean finish
cat > "$MOCK_HOME/.fleet/env" << EOF
export FLEET_VM=fleet-manager FLEET_PROJECT=fleet-manager FLEET_PROJECT_DIR=$MOCK_HOME/fleet FLEET_REPO_DIR=$MOCK_HOME/fleet FLEET_HUB=fleet-manager
EOF
echo "fleet-manager" > "$MOCK_HOME/.fleet/project"

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

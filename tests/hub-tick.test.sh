#!/usr/bin/env bash
# tests/hub-tick.test.sh — verify journal pull concurrency, locking, and conflict handling (fleet-rxmr)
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

# Test 1: syntax check
echo "1. syntax check"
if bash -n "$DIR/remote/hub-tick.sh"; then
  ok "1a remote/hub-tick.sh syntax is valid"
else
  bad "1a syntax check failed" ""
fi

# Set up test environment
TMP_ROOT="$(mktemp -d /tmp/hub-tick-test-XXXXXX)"
trap 'rm -rf "$TMP_ROOT"' EXIT

MOCK_HOME="$TMP_ROOT/home"
MOCK_FLEET="$MOCK_HOME/.fleet"
MOCK_JOURNAL="$MOCK_HOME/journal"
REMOTE_JOURNAL="$TMP_ROOT/remote-journal.git"
CURL_LOG="$TMP_ROOT/curl.log"

mkdir -p "$MOCK_HOME" "$MOCK_FLEET"

# Create fake fleet-send stub to capture alerts
mkdir -p "$MOCK_HOME/fleet/bin"
cat > "$MOCK_HOME/fleet/bin/fleet-send" <<STUB
#!/usr/bin/env bash
echo "\$@" >> "$CURL_LOG"
STUB
chmod +x "$MOCK_HOME/fleet/bin/fleet-send"

# Create fake fleet CLI stub to bypass tokens-all
cat > "$MOCK_HOME/fleet/bin/fleet" <<STUB
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$MOCK_HOME/fleet/bin/fleet"

# Create bare remote journal repo
git init --bare -q "$REMOTE_JOURNAL"

# Clone into mock journal
git clone -q "$REMOTE_JOURNAL" "$MOCK_JOURNAL"
(
  cd "$MOCK_JOURNAL"
  git config user.name "test-user"
  git config user.email "test@example.com"
  echo "initial entry" > entry.md
  git add entry.md
  git commit -q -m "initial commit"
  git push -q origin HEAD:main
  git branch -u origin/main main
)

# Also create another clone to simulate tmux fleet pushing new edits
TMUX_JOURNAL="$TMP_ROOT/tmux-journal"
git clone -q "$REMOTE_JOURNAL" "$TMUX_JOURNAL"
(
  cd "$TMUX_JOURNAL"
  git config user.name "tmux-user"
  git config user.email "tmux@example.com"
)

# Test 2: Clean pull under lock
echo "2. clean journal pull under lock"
(
  cd "$TMUX_JOURNAL"
  echo "tmux edit 1" >> entry.md
  git add entry.md
  git commit -q -m "tmux commit 1"
  git push -q origin main
)

rm -f "$CURL_LOG"
touch "$MOCK_FLEET/tokens-refreshed"
touch "$MOCK_FLEET/watchdog-down.alerted" # suppress watchdog alerts
HOME="$MOCK_HOME" FLEET_HUB="fleet-manager" bash "$DIR/remote/hub-tick.sh" >/dev/null 2>&1

head_msg=$(git -C "$MOCK_JOURNAL" log -1 --pretty=%B)
has "$head_msg" "tmux commit 1" "2a journal pulled tmux commit under lock"
[ ! -f "$CURL_LOG" ] && ok "2b no spurious alerts sent on clean pull" || bad "2b alert was sent on clean pull"

# Test 3: Lock contention (coord holds ~/.fleet/journal.lock)
echo "2c. fleet-sba6: journal on a stray lane branch"
git -C "$MOCK_JOURNAL" checkout -q -b fleet/imp-stray 2>/dev/null || true
git -C "$MOCK_JOURNAL" checkout -q main
[ -x "$MOCK_JOURNAL/.git/hooks/reference-transaction" ] && ok "2c ref hook installed in the journal" || bad "2c ref hook missing"
if git -C "$MOCK_JOURNAL" checkout -q -b fleet/imp-new 2>/dev/null; then bad "2d hook let a fleet/* branch be created"; git -C "$MOCK_JOURNAL" checkout -q main; else ok "2d hook refuses creating fleet/* in the journal"; fi
git -C "$MOCK_JOURNAL" branch -D fleet/imp-stray >/dev/null 2>&1 || true
mv "$MOCK_JOURNAL/.git/hooks/reference-transaction" "$TMP_ROOT/rt.hook"
git -C "$MOCK_JOURNAL" checkout -q -b fleet/imp-j8pe
rm -f "$CURL_LOG"
HOME="$MOCK_HOME" FLEET_HUB="fleet-manager" bash "$DIR/remote/hub-tick.sh" >/dev/null 2>&1
[ "$(git -C "$MOCK_JOURNAL" symbolic-ref --short HEAD)" = main ] && ok "2e HEAD on a stray branch with nothing unique is moved back to main" || bad "2e HEAD still on $(git -C "$MOCK_JOURNAL" symbolic-ref --short HEAD)"
git -C "$MOCK_JOURNAL" branch -D fleet/imp-j8pe >/dev/null 2>&1 || true

echo "3. lock contention skips pull cleanly without alert"
(
  cd "$TMUX_JOURNAL"
  echo "tmux edit 2" >> entry.md
  git add entry.md
  git commit -q -m "tmux commit 2"
  git push -q origin main
)

# Acquire lock in background
exec 8>"$MOCK_FLEET/journal.lock"
flock 8

rm -f "$CURL_LOG"
HOME="$MOCK_HOME" FLEET_HUB="fleet-manager" bash "$DIR/remote/hub-tick.sh" >/dev/null 2>&1

head_msg=$(git -C "$MOCK_JOURNAL" log -1 --pretty=%B)
hasnt "$head_msg" "tmux commit 2" "3a journal pull skipped while lock held"
[ ! -f "$CURL_LOG" ] && ok "3b no spurious alert sent on lock contention" || bad "3b alert was sent on lock contention"
has "$(cat "$MOCK_FLEET/hub-tick.log")" "journal.lock is held" "3c hub-tick log notes lock contention"
has "$(cat "$DIR/roles/hub.md")" "hold \`journal.lock\` through your pull, edits, and commit" "3d roles/hub.md instructs coord to hold journal.lock through pull, edits, and commit"

# Release lock
flock -u 8
exec 8>&-

# Test 4: Active rebase in progress skips pull and does NOT abort rebase
echo "4. active rebase in progress skips pull and does NOT abort rebase"
mkdir -p "$MOCK_JOURNAL/.git/rebase-merge"
echo "1" > "$MOCK_JOURNAL/.git/rebase-merge/interactive"

rm -f "$CURL_LOG"
HOME="$MOCK_HOME" FLEET_HUB="fleet-manager" bash "$DIR/remote/hub-tick.sh" >/dev/null 2>&1

[ -d "$MOCK_JOURNAL/.git/rebase-merge" ] && ok "4a existing in-flight rebase preserved (not aborted)" || bad "4a existing rebase was aborted!"
[ ! -f "$CURL_LOG" ] && ok "4b no spurious alert sent during active rebase" || bad "4b alert sent during active rebase"
has "$(cat "$MOCK_FLEET/hub-tick.log")" "already active in ~/journal" "4c hub-tick log notes git rebase already active"

rm -rf "$MOCK_JOURNAL/.git/rebase-merge"

# Test 5: Active index lock skips pull cleanly
echo "5. active index lock skips pull cleanly"
touch "$MOCK_JOURNAL/.git/index.lock"

rm -f "$CURL_LOG"
HOME="$MOCK_HOME" FLEET_HUB="fleet-manager" bash "$DIR/remote/hub-tick.sh" >/dev/null 2>&1

[ -f "$MOCK_JOURNAL/.git/index.lock" ] && ok "5a existing index lock preserved" || bad "5a index lock removed"
[ ! -f "$CURL_LOG" ] && ok "5b no spurious alert sent on index lock" || bad "5b alert sent on index lock"
has "$(cat "$MOCK_FLEET/hub-tick.log")" "index operation already active" "5c hub-tick log notes index lock"

rm -f "$MOCK_JOURNAL/.git/index.lock"

# Test 6: Concurrency / fatal collision does not abort external state or send conflict alert
echo "6. concurrency collision deferred cleanly without rebase --abort or alert"
# Pull the latest commit first so tree is clean
( cd "$MOCK_JOURNAL" && git pull -q --rebase )

(
  cd "$TMUX_JOURNAL"
  echo "tmux edit 3" >> entry.md
  git add entry.md
  git commit -q -m "tmux commit 3"
  git push -q origin main
)

# Stub git to simulate concurrency error "fatal: Cannot rebase onto multiple branches."
mkdir -p "$TMP_ROOT/stub-bin"
cat > "$TMP_ROOT/stub-bin/git" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" =~ pull.*--rebase ]]; then
  echo "fatal: Cannot rebase onto multiple branches." >&2
  exit 1
fi
exec /usr/bin/git "$@"
STUB
chmod +x "$TMP_ROOT/stub-bin/git"

rm -f "$CURL_LOG"
PATH="$TMP_ROOT/stub-bin:$PATH" HOME="$MOCK_HOME" FLEET_HUB="fleet-manager" bash "$DIR/remote/hub-tick.sh" >/dev/null 2>&1

[ ! -f "$CURL_LOG" ] && ok "6a concurrency fatal did NOT trigger conflict alert" || bad "6a conflict alert sent on concurrency collision"
has "$(cat "$MOCK_FLEET/hub-tick.log")" "journal pull --rebase deferred" "6b hub-tick log notes pull deferred"

# Test 7: Real merge conflict aborts cleanly and alerts coord
echo "7. real merge conflict aborts cleanly and alerts coord"
(
  cd "$MOCK_JOURNAL"
  echo "hub conflict line" > conflict.md
  git add conflict.md
  git commit -q -m "hub conflicting commit"
)
(
  cd "$TMUX_JOURNAL"
  echo "tmux conflict line" > conflict.md
  git add conflict.md
  git commit -q -m "tmux conflicting commit"
  git push -q origin main
)

rm -f "$CURL_LOG"
HOME="$MOCK_HOME" FLEET_HUB="fleet-manager" bash "$DIR/remote/hub-tick.sh" >/dev/null 2>&1

[ -f "$CURL_LOG" ] && ok "7a real conflict sent alert to coord" || bad "7a real conflict did not alert coord"
has "$(cat "$CURL_LOG")" "conflict with an outside edit" "7b alert text identifies conflict"
has "$(cat "$MOCK_FLEET/hub-tick.log")" "failed on merge conflict; left untouched" "7c hub-tick log records merge conflict"
[ ! -d "$MOCK_JOURNAL/.git/rebase-merge" ] && ok "7d rebase was cleanly aborted after real conflict" || bad "7d rebase left un-aborted"

# Test 8: Uncommitted edits skip pull
echo "8. uncommitted edits skip pull"
# fleet-jkg0: REACHABILITY FIRST. Section 7 leaves the journal mid-conflict, so without normalising it the pull
# path here is unreachable and the pair cannot tell a skip from a pull - which I found by A/B (neutralise the
# append and the head does not move either, because the pull dies on section 7's conflict). Section 8 is the
# last section, so it owns the shared fixture from here on.
git -C "$MOCK_JOURNAL" rebase --abort 2>/dev/null || true
git -C "$MOCK_JOURNAL" checkout -q -- . 2>/dev/null || true
git -C "$MOCK_JOURNAL" fetch -q origin 2>/dev/null || true
git -C "$MOCK_JOURNAL" reset -q --hard FETCH_HEAD 2>/dev/null || git -C "$MOCK_JOURNAL" reset -q --hard origin/main 2>/dev/null || true
# ...and give section 8 something the tick WOULD pull. Without it a setup failure is invisible, because a clean
# tree also sends no alert (8b) and the tick simply has nothing to do - and 'a test pair whose two branches
# agree is not a test pair'. The commit stays unpulled only while the tree is genuinely dirty.
(
  cd "$TMUX_JOURNAL"
  git fetch -q origin 2>/dev/null || true
  git reset -q --hard origin/main 2>/dev/null || true
  echo "tmux edit 8" >> entry.md
  git add entry.md
  git commit -q -m "tmux commit 8"
  git push -q origin main
)
head_before=$(git -C "$MOCK_JOURNAL" rev-parse HEAD)

printf 'dirty edit\n' >> "$MOCK_JOURNAL/entry.md"
# THE PRECONDITION IS A WRITE, SO VERIFY IT LANDED. If it did not, this run is SETUP failing, not the behaviour
# under test - and before this assertion the suite could not tell the difference: 8a failed (no skip message)
# while 8b passed (the pull path sends no alert either), so the pair agreed on the wrong answer.
grep -q 'dirty edit' "$MOCK_JOURNAL/entry.md" \
  && ok "8p dirty-edit precondition landed (a failure here is SETUP, not the behaviour under test)" \
  || bad "8p dirty-edit precondition landed (a failure here is SETUP, not the behaviour under test)" ""

rm -f "$CURL_LOG"
# ONLY THIS TICK'S LINES COUNT: the log accumulates every tick in the suite, so a reason printed by section 3 or
# 5 is still sitting in it. Reading the whole file would let an earlier section's skip message stand in for this
# one - the same 'the assertion is about a state the test did not create here' mistake this bead is about.
log_before=0
[ -f "$MOCK_FLEET/hub-tick.log" ] && log_before=$(wc -l < "$MOCK_FLEET/hub-tick.log")
HOME="$MOCK_HOME" FLEET_HUB="fleet-manager" bash "$DIR/remote/hub-tick.sh" >/dev/null 2>&1

tick_log=$(tail -n +$((log_before + 1)) "$MOCK_FLEET/hub-tick.log" 2>/dev/null)
has "$tick_log" "journal has uncommitted edits; skipping pull" "8a hub-tick skips pull when uncommitted edits present"
[ ! -f "$CURL_LOG" ] && ok "8b no alert on uncommitted edits" || bad "8b alert sent on uncommitted edits"
# THE DISAGREEING HALF OF THE PAIR: 8b cannot distinguish a skip from a pull, because neither alerts. This can.
# If the precondition write did not land, the tree is clean, the tick pulls the commit pushed above, the head
# moves, and this fails - so 8a and 8b can no longer both hold on the pull path.
head_after=$(git -C "$MOCK_JOURNAL" rev-parse HEAD)
[ "$head_after" = "$head_before" ] \
  && ok "8c uncommitted edits really did prevent the pull (journal head unchanged)" \
  || bad "8c uncommitted edits really did prevent the pull" "head moved to $head_after - the precondition write never landed (tmux commit 8 was pulled)"
# ...and NAME the reason, so a skip for a lock or a rebase cannot pass as this one (sections 3 and 5 cover those)
hasnt "$tick_log" "journal.lock is held" "8d the skip is not the lock-contention skip"
hasnt "$tick_log" "cannot open lock file" "8e the skip is not the lock-file skip"
hasnt "$tick_log" "rebase or index operation already active" "8f the skip is not the rebase/index-lock skip"

echo
echo "hub-tick tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

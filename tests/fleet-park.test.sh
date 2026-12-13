#!/usr/bin/env bash
# tests/fleet-park.test.sh — test fleet-park CLI and inbox /park branch handling (fleet-je9e)
set -euo pipefail

SERVER_PID=""
ROOT=$(mktemp -d /tmp/fleet-park-test.XXXXXX)

cleanup() {
  if [ -n "${SERVER_PID:-}" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    for _ in {1..20}; do
      if ! kill -0 "$SERVER_PID" 2>/dev/null; then
        break
      fi
      sleep 0.05
    done
    if kill -0 "$SERVER_PID" 2>/dev/null; then
      kill -9 "$SERVER_PID" 2>/dev/null || true
    fi
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$ROOT"
}
trap cleanup EXIT INT TERM

TEST_HOME="$ROOT/home"
mkdir -p "$TEST_HOME/.fleet" "$TEST_HOME/.fleet/spool/pending"
export HOME="$TEST_HOME"

INBOX_PORT=$(( 18000 + (RANDOM % 5000) ))
while grep -q ":$INBOX_PORT " <<<"$(ss -tlpn 2>/dev/null)"; do
  INBOX_PORT=$(( 18000 + (RANDOM % 5000) ))
done
export FLEET_INBOX_PORT="$INBOX_PORT"

# Start inbox server in background
node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!

# Wait for server readiness: verify our SERVER_PID is actually the listener on $INBOX_PORT (fleet-ihj2)
server_ready=0
for i in {1..50}; do
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    echo "FATAL: inbox server (pid $SERVER_PID) failed to start on port $INBOX_PORT" >&2
    exit 1
  fi
  if grep -q "pid=$SERVER_PID," <<<"$(ss -tlpnH "sport = :$INBOX_PORT" 2>/dev/null)"; then
    if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then
      server_ready=1
      break
    fi
  fi
  sleep 0.1
done
if [ "$server_ready" -eq 0 ]; then
  echo "FATAL: inbox server (pid $SERVER_PID) failed to bind and become ready on port $INBOX_PORT" >&2
  exit 1
fi

PASS=0
FAIL=0

pass() { echo "  ok   $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL $1: $2"; FAIL=$((FAIL + 1)); }

echo "1. fleet-park CLI and /park endpoint on various branch shapes (fleet-je9e)"

# 1a. Park a canonical fleet/ branch
out1a=$(bin/fleet-park "fleet/imp-123" "Waiting on review" "fleet-123" 2>&1)
rc1a=$?
if [ "$rc1a" -eq 0 ] && grep -q '"ok":true' <<<"$out1a"; then
  pass "1a park fleet/ branch succeeds"
else
  fail "1a park fleet/ branch" "rc=$rc1a, out=$out1a"
fi

# 1b. Park a non-fleet branch (Paul's or external/tmux branch)
out1b=$(bin/fleet-park "paul/experiment" "Investigating alternative approach" "fleet-456" 2>&1)
rc1b=$?
if [ "$rc1b" -eq 0 ] && grep -q '"ok":true' <<<"$out1b"; then
  pass "1b park non-fleet branch (paul/experiment) succeeds"
else
  fail "1b park non-fleet branch" "rc=$rc1b, out=$out1b"
fi

# 1c. Park a bare branch name (e.g. main or feature-xyz)
out1c=$(bin/fleet-park "feature-xyz" "Held for testing" 2>&1)
rc1c=$?
if [ "$rc1c" -eq 0 ] && grep -q '"ok":true' <<<"$out1c"; then
  pass "1c park bare branch (feature-xyz) succeeds"
else
  fail "1c park bare branch" "rc=$rc1c, out=$out1c"
fi

# 1c2. Park git branches with +, @, and apostrophe characters (finding P2)
out1c2=$(bin/fleet-park "topic/foo+bar" "Testing plus character" 2>&1)
out1c3=$(bin/fleet-park "user@experiment" "Testing at character" 2>&1)
out1c5=$(bin/fleet-park "topic/o'hare" "Testing apostrophe character" 2>&1)
if grep -q '"ok":true' <<<"$out1c2" && grep -q '"ok":true' <<<"$out1c3" && grep -q '"ok":true' <<<"$out1c5"; then
  pass "1c2 park branches containing +, @, and apostrophe succeeds"
else
  fail "1c2 branches with +, @, apostrophe" "out1=$out1c2, out2=$out1c3, out3=$out1c5"
fi

# 1c3. Park valid branch __proto__ (null-prototype persistence)
out1c4=$(bin/fleet-park "__proto__" "Testing proto key" 2>&1)
has_proto=0
if [ -f "$TEST_HOME/.fleet/parked" ] && jq -e 'has("__proto__")' "$TEST_HOME/.fleet/parked" >/dev/null 2>&1; then
  has_proto=1
fi
if grep -q '"ok":true' <<<"$out1c4" && [ "$has_proto" -eq 1 ]; then
  pass "1c3 park branch __proto__ persists cleanly without prototype poisoning"
else
  fail "1c3 park branch __proto__" "out=$out1c4"
fi

# 1d. ~/.fleet/parked contains all parked branches
parked_json=$(cat "$TEST_HOME/.fleet/parked" 2>/dev/null || echo "{}")
if jq -e '.["fleet/imp-123"] and .["paul/experiment"] and .["feature-xyz"] and .["topic/foo+bar"] and .["user@experiment"] and has("__proto__")' <<<"$parked_json" >/dev/null 2>&1; then
  pass "1d ~/.fleet/parked records entries for fleet and non-fleet branches"
else
  fail "1d ~/.fleet/parked entries missing" "got: $parked_json"
fi

# 1e. Unpark a branch
out1e=$(bin/fleet-park --unpark "paul/experiment" 2>&1)
rc1e=$?
parked_after=$(cat "$TEST_HOME/.fleet/parked" 2>/dev/null || echo "{}")
if [ "$rc1e" -eq 0 ] && jq -e '.["paul/experiment"] == null and .["fleet/imp-123"] != null' <<<"$parked_after" >/dev/null 2>&1; then
  pass "1e unpark branch successfully removes it from ~/.fleet/parked"
else
  fail "1e unpark branch" "rc=$rc1e, parked=$parked_after"
fi

echo "2. fleet-park CLI error handling and loud failures (fleet-je9e)"

# 2a. Reject branch starting with dash (-)
err2a=$(bin/fleet-park "-invalid" "test" 2>&1 || true)
rc2a=0; bin/fleet-park "-invalid" "test" >/dev/null 2>&1 || rc2a=$?
if [ "$rc2a" -ne 0 ] && grep -qi "failed to park branch '-invalid'.*invalid branch name" <<<"$err2a"; then
  pass "2a reject branch starting with dash exits non-zero and prints loud error"
else
  fail "2a dash branch" "rc=$rc2a, err=$err2a"
fi

# 2b. Reject branch with double dots (..)
err2b=$(bin/fleet-park "bad..branch" "test" 2>&1 || true)
rc2b=0; bin/fleet-park "bad..branch" "test" >/dev/null 2>&1 || rc2b=$?
if [ "$rc2b" -ne 0 ] && grep -qi "failed to park branch 'bad..branch'.*invalid branch name" <<<"$err2b"; then
  pass "2b reject branch with double dots exits non-zero and prints loud error"
else
  fail "2b double dot branch" "rc=$rc2b, err=$err2b"
fi

# 2c. Reject missing reason
err2c=$(bin/fleet-park "some-branch" "" 2>&1 || true)
rc2c=0; bin/fleet-park "some-branch" "" >/dev/null 2>&1 || rc2c=$?
if [ "$rc2c" -ne 0 ] && grep -qi "usage: fleet-park" <<<"$err2c"; then
  pass "2c missing reason prints usage and exits non-zero"
else
  fail "2c missing reason" "rc=$rc2c, err=$err2c"
fi

# 2d. Reject missing branch for --unpark
err2d=$(bin/fleet-park --unpark "" 2>&1 || true)
rc2d=0; bin/fleet-park --unpark "" >/dev/null 2>&1 || rc2d=$?
if [ "$rc2d" -ne 0 ] && grep -qi "error: branch required for --unpark" <<<"$err2d"; then
  pass "2d unpark without branch prints error and exits non-zero"
else
  fail "2d unpark without branch" "rc=$rc2d, err=$err2d"
fi

# 2e. Server unreachable/failure prints loud error with branch and reason
err2e=$(FLEET_INBOX_PORT=19999 bin/fleet-park "test-branch" "test reason" 2>&1 || true)
rc2e=0; FLEET_INBOX_PORT=19999 bin/fleet-park "test-branch" "test reason" >/dev/null 2>&1 || rc2e=$?
if [ "$rc2e" -ne 0 ] && grep -qi "failed to park branch 'test-branch'" <<<"$err2e"; then
  pass "2e unreachable server prints loud error with branch name and exits non-zero"
else
  fail "2e unreachable server" "rc=$rc2e, err=$err2e"
fi

# 2f. Reject invalid git ref shapes (@, dot component, .lock component)
err2f1=$(bin/fleet-park "@" "test" 2>&1 || true)
err2f2=$(bin/fleet-park "topic/.hidden" "test" 2>&1 || true)
err2f3=$(bin/fleet-park "topic/foo.lock/bar" "test" 2>&1 || true)
if grep -qi "invalid branch name" <<<"$err2f1" && grep -qi "invalid branch name" <<<"$err2f2" && grep -qi "invalid branch name" <<<"$err2f3"; then
  pass "2f reject invalid git ref shapes (@, dot component, .lock component)"
else
  fail "2f invalid ref shapes" "e1=$err2f1, e2=$err2f2, e3=$err2f3"
fi

echo "3. dashboard / mergeQueue visibility for non-fleet parked branches (fleet-je9e)"

# Re-park paul/experiment
bin/fleet-park "paul/experiment" "Investigating alternative approach" "fleet-456" >/dev/null 2>&1

mq_json=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
if jq -e '.queues[0].parked[] | select(.key == "paul/experiment" and .reason == "Investigating alternative approach" and .for_bead == "fleet-456")' <<<"$mq_json" >/dev/null 2>&1; then
  pass "3a non-fleet parked branch appears in mergeQueue / dashboard response with details"
else
  fail "3a non-fleet branch missing in mergeQueue" "got: $mq_json"
fi

# 3b. Verify multi-database deduplication (finding P2)
multi_origin="$ROOT/multi-origin.git"
git init --bare -q -b main "$multi_origin"

multi_setup="$ROOT/multi-setup"
git clone -q "$multi_origin" "$multi_setup" 2>/dev/null
git -C "$multi_setup" config user.name "Test Committer"
git -C "$multi_setup" config user.email "test@example.com"
echo "init" > "$multi_setup/init.txt"
git -C "$multi_setup" add init.txt
git -C "$multi_setup" commit -q -m "initial commit"
git -C "$multi_setup" push -q origin main

git -C "$multi_setup" checkout -q -b fleet/shared-feature
echo "shared" > "$multi_setup/shared.txt"
git -C "$multi_setup" add shared.txt
git -C "$multi_setup" commit -q -m "shared feature ahead of main"
git -C "$multi_setup" push -q origin fleet/shared-feature

db1_dir="$ROOT/multi-db1"
db2_dir="$ROOT/multi-db2"
git clone -q "$multi_origin" "$db1_dir" 2>/dev/null
git clone -q "$multi_origin" "$db2_dir" 2>/dev/null
mkdir -p "$db1_dir/.beads" "$db2_dir/.beads"

# Set up common parked fleet branch in parked file
bin/fleet-park "fleet/shared-feature" "Shared branch parked" >/dev/null 2>&1

echo "db1 $db1_dir" > "$TEST_HOME/.fleet/beads-dbs"
echo "db2 $db2_dir" >> "$TEST_HOME/.fleet/beads-dbs"

mq_multi=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
paul_count=$(jq '[.queues[].parked[] | select(.key == "paul/experiment")] | length' <<<"$mq_multi" 2>/dev/null || echo 0)
shared_count=$(jq '[.queues[].parked[] | select(.key == "fleet/shared-feature")] | length' <<<"$mq_multi" 2>/dev/null || echo 0)
shared_active_count=$(jq '[.queues[].branches[] | select(.branch == "fleet/shared-feature")] | length' <<<"$mq_multi" 2>/dev/null || echo 0)

if [ "$paul_count" -eq 1 ] && [ "$shared_count" -eq 1 ] && [ "$shared_active_count" -eq 0 ]; then
  pass "3b parked branches appear exactly once in parked and never leak into active branches"
else
  fail "3b parked branch multi-db deduplication or active branch leak" "paul=$paul_count, shared_parked=$shared_count, shared_active=$shared_active_count"
fi
rm -f "$TEST_HOME/.fleet/beads-dbs"

echo "4. branch-triage excludes parked branches from decision list (fleet-je9e)"

triage_origin="$ROOT/triage-origin.git"
git init --bare -q -b main "$triage_origin"

triage_work="$ROOT/triage-work"
git clone -q "$triage_origin" "$triage_work" 2>/dev/null
git -C "$triage_work" config user.name "Test Committer"
git -C "$triage_work" config user.email "test@example.com"
echo "init" > "$triage_work/init.txt"
git -C "$triage_work" add init.txt
git -C "$triage_work" commit -q -m "initial commit"
git -C "$triage_work" push -q origin main

past_date=$(date -d "3 days ago" -u +%FT%TZ)
git -C "$triage_work" checkout -q -b paul/feature-a
echo "a" > "$triage_work/a.txt"
git -C "$triage_work" add a.txt
GIT_COMMITTER_DATE="$past_date" git -C "$triage_work" commit -q -m "feature a" --date "$past_date"
git -C "$triage_work" push -q origin paul/feature-a

git -C "$triage_work" checkout -q -b paul/feature-b
echo "b" > "$triage_work/b.txt"
git -C "$triage_work" add b.txt
GIT_COMMITTER_DATE="$past_date" git -C "$triage_work" commit -q -m "feature b" --date "$past_date"
git -C "$triage_work" push -q origin paul/feature-b

echo "triage-work" > "$TEST_HOME/.fleet/project"
echo "main" > "$TEST_HOME/.fleet/default-branch"
ln -sf "$triage_work" "$TEST_HOME/triage-work"

triage_out1=$(remote/branch-triage.sh --print 2>/dev/null || true)
has_a1=0; grep -q "paul/feature-a" <<<"$triage_out1" && has_a1=1
has_b1=0; grep -q "paul/feature-b" <<<"$triage_out1" && has_b1=1

if [ "$has_a1" -eq 1 ] && [ "$has_b1" -eq 1 ]; then
  pass "4a branch-triage initially lists both unmerged branches"
else
  fail "4a initial triage" "out=$triage_out1"
fi

# Park paul/feature-a using fleet-park
bin/fleet-park "paul/feature-a" "Parked for Paul decision" "fleet-999" >/dev/null 2>&1

# Seed loop/assertion variables to failing values so passing requires positive confirmation
has_a2=1
has_b2=0
triage_out2=$(remote/branch-triage.sh --print 2>/dev/null || true)
has_a2=0; grep -q "paul/feature-a" <<<"$triage_out2" && has_a2=1
has_b2=0; grep -q "paul/feature-b" <<<"$triage_out2" && has_b2=1

if [ "$has_a2" -eq 0 ] && [ "$has_b2" -eq 1 ]; then
  pass "4b branch-triage excludes parked branch (paul/feature-a) while keeping unparked branch"
else
  fail "4b triage after parking feature-a" "out=$triage_out2"
fi

echo "5. mergeQueue clearance status reporting on queued beads (fleet-60zh)"

# Set up mock repository with fleet branches and a mock bd wrapper
mock_repo="$ROOT/mq-test-repo"
git init -q -b main "$mock_repo"
git -C "$mock_repo" config user.name "Test Committer"
git -C "$mock_repo" config user.email "test@example.com"
echo "init" > "$mock_repo/init.txt"
git -C "$mock_repo" add init.txt
git -C "$mock_repo" commit -q -m "initial commit"

# Set up fleet origin
mock_origin="$ROOT/mq-origin.git"
git clone --bare -q "$mock_repo" "$mock_origin"
git -C "$mock_repo" remote add origin "$mock_origin"
git -C "$mock_repo" push -q origin main

# Create branch 1: fleet/imp-cleared at tip1
git -C "$mock_repo" checkout -q -b fleet/imp-cleared
echo "cleared feature" > "$mock_repo/feat1.txt"
git -C "$mock_repo" add feat1.txt
git -C "$mock_repo" commit -q -m "feat: cleared work (fleet-101)"
tip1=$(git -C "$mock_repo" rev-parse --short HEAD)
git -C "$mock_repo" push -q origin fleet/imp-cleared

# Create branch 2: fleet/imp-stale originally at old_tip, now moved to new_tip
git -C "$mock_repo" checkout -q -b fleet/imp-stale main
echo "stale feature" > "$mock_repo/feat2.txt"
git -C "$mock_repo" add feat2.txt
git -C "$mock_repo" commit -q -m "feat: initial work (fleet-102)"
old_tip=$(git -C "$mock_repo" rev-parse --short HEAD)
echo "extra unreviewed" >> "$mock_repo/feat2.txt"
git -C "$mock_repo" commit -q -am "feat: unreviewed addition (fleet-102)"
new_tip=$(git -C "$mock_repo" rev-parse --short HEAD)
git -C "$mock_repo" push -q origin fleet/imp-stale

# Create branch 3: fleet/imp-unpinned
git -C "$mock_repo" checkout -q -b fleet/imp-unpinned main
echo "unpinned feature" > "$mock_repo/feat3.txt"
git -C "$mock_repo" add feat3.txt
git -C "$mock_repo" commit -q -m "feat: unpinned work (fleet-103)"
git -C "$mock_repo" push -q origin fleet/imp-unpinned

# Create branch 4: fleet/imp-cad testing branch-reuse (fleet-xnug @ cad_tip1, then fleet-cgj4 @ cad_tip2)
git -C "$mock_repo" checkout -q -b fleet/imp-cad main
echo "xnug feature" > "$mock_repo/feat4.txt"
git -C "$mock_repo" add feat4.txt
git -C "$mock_repo" commit -q -m "feat: xnug initial work (fleet-xnug)"
cad_tip1=$(git -C "$mock_repo" rev-parse --short HEAD)
echo "cgj4 addition" >> "$mock_repo/feat4.txt"
git -C "$mock_repo" commit -q -am "feat: cgj4 work on same branch (fleet-cgj4)"
cad_tip2=$(git -C "$mock_repo" rev-parse --short HEAD)
git -C "$mock_repo" push -q origin fleet/imp-cad

# Create overlapping stem branches: fleet/imp-1012 (older) and fleet/imp-101 (newer)
git -C "$mock_repo" checkout -q -b fleet/imp-1012 main
echo "1012 feature" > "$mock_repo/feat1012.txt"
git -C "$mock_repo" add feat1012.txt
git -C "$mock_repo" commit -q -m "feat: 1012 work (fleet-1012)"
tip1012=$(git -C "$mock_repo" rev-parse --short HEAD)
git -C "$mock_repo" push -q origin fleet/imp-1012

git -C "$mock_repo" checkout -q -b fleet/imp-101 main
echo "101 feature" > "$mock_repo/feat101.txt"
git -C "$mock_repo" add feat101.txt
git -C "$mock_repo" commit -q -m "feat: 101 work (fleet-101)"
tip101=$(git -C "$mock_repo" rev-parse --short HEAD)
git -C "$mock_repo" push -q origin fleet/imp-101

# Create dotted-id test branches: fleet/imp-101x2 (earlier) and fleet/imp-101.2 (later)
git -C "$mock_repo" checkout -q -b fleet/imp-101x2 main
echo "101x2 feature" > "$mock_repo/feat101x2.txt"
git -C "$mock_repo" add feat101x2.txt
git -C "$mock_repo" commit -q -m "feat: 101x2 work (fleet-101x2)"
git -C "$mock_repo" push -q origin fleet/imp-101x2

git -C "$mock_repo" checkout -q -b fleet/imp-101.2 main
echo "101.2 feature" > "$mock_repo/feat101.2.txt"
git -C "$mock_repo" add feat101.2.txt
git -C "$mock_repo" commit -q -m "feat: 101.2 work (fleet-101.2)"
git -C "$mock_repo" push -q origin fleet/imp-101.2

# Create child branch for parent-vs-dotted-child test (fleet/imp-201.2 exists, parent fleet/imp-201 does NOT)
git -C "$mock_repo" checkout -q -b fleet/imp-201.2 main
echo "201.2 feature" > "$mock_repo/feat201.2.txt"
git -C "$mock_repo" add feat201.2.txt
git -C "$mock_repo" commit -q -m "feat: child 201.2 work (fleet-201.2)"
git -C "$mock_repo" push -q origin fleet/imp-201.2

# Create branch for failed-review test with matching pin
git -C "$mock_repo" checkout -q -b fleet/imp-fail main
echo "fail feature" > "$mock_repo/featfail.txt"
git -C "$mock_repo" add featfail.txt
git -C "$mock_repo" commit -q -m "feat: fail work (fleet-fail)"
tipfail=$(git -C "$mock_repo" rev-parse --short HEAD)
git -C "$mock_repo" push -q origin fleet/imp-fail

# Create stale branch where an unrelated branch sits at the old reviewed tip (fleet-stale-iso @ iso_old_tip -> iso_new_tip)
git -C "$mock_repo" checkout -q -b fleet/imp-stale-iso main
echo "stale iso" > "$mock_repo/featstaleiso.txt"
git -C "$mock_repo" add featstaleiso.txt
git -C "$mock_repo" commit -q -m "feat: stale iso initial (fleet-stale-iso)"
iso_old_tip=$(git -C "$mock_repo" rev-parse --short HEAD)
echo "stale iso advanced" >> "$mock_repo/featstaleiso.txt"
git -C "$mock_repo" commit -q -am "feat: stale iso moved (fleet-stale-iso)"
iso_new_tip=$(git -C "$mock_repo" rev-parse --short HEAD)
git -C "$mock_repo" push -q origin fleet/imp-stale-iso

# Branch fleet/imp-unrelated-sitting sitting at iso_old_tip
git -C "$mock_repo" checkout -q -b fleet/imp-unrelated-sitting "$iso_old_tip"
git -C "$mock_repo" push -q origin fleet/imp-unrelated-sitting

# Create branch for remote deletion test (fleet/imp-deleted)
git -C "$mock_repo" checkout -q -b fleet/imp-deleted main
echo "to be deleted" > "$mock_repo/featdel.txt"
git -C "$mock_repo" add featdel.txt
git -C "$mock_repo" commit -q -m "feat: deleted work (fleet-del)"
tip_del=$(git -C "$mock_repo" rev-parse --short HEAD)
git -C "$mock_repo" push -q origin fleet/imp-deleted

# Create branch for byte-identical rebase test (fleet/imp-rebase)
git -C "$mock_repo" checkout -q -b fleet/imp-rebase main
echo "rebase feature" > "$mock_repo/featrebase.txt"
git -C "$mock_repo" add featrebase.txt
git -C "$mock_repo" commit -q -m "feat: rebase work (fleet-rebase)"
pre_rebase_sha=$(git -C "$mock_repo" rev-parse --short HEAD)
git -C "$mock_repo" push -q origin fleet/imp-rebase

# Set up a separate clone to advance main upstream (testing stale default-branch tracking ref in mock_repo)
mock_upstream="$ROOT/mq-upstream-clone"
git clone -q "$mock_origin" "$mock_upstream"
git -C "$mock_upstream" config user.name "Upstream Committer"
git -C "$mock_upstream" config user.email "upstream@example.com"
echo "upstream main advanced" >> "$mock_upstream/init.txt"
git -C "$mock_upstream" commit -q -am "chore: advance main upstream"
git -C "$mock_upstream" push -q origin main

# Rebase fleet/imp-rebase onto the new main in upstream clone and push to origin
git -C "$mock_upstream" checkout -q fleet/imp-rebase
git -C "$mock_upstream" rebase -q main
post_rebase_sha=$(git -C "$mock_upstream" rev-parse --short HEAD)
git -C "$mock_upstream" push -q -f origin fleet/imp-rebase

git -C "$mock_repo" checkout -q main
mkdir -p "$mock_repo/.beads"

# Create mock bd wrapper in a temp bin
mock_bin="$ROOT/mock-bin"
mkdir -p "$mock_bin"
cat > "$mock_bin/bd" << EOF
#!/usr/bin/env bash
if [[ " \$* " =~ " comments " ]]; then
  bead_id=""
  for arg in "\$@"; do
    case "\$arg" in
      fleet-*) bead_id="\$arg" ;;
    esac
  done
  if [ -n "\$bead_id" ] && [ -f "$ROOT/comments-\$bead_id.json" ]; then
    cat "$ROOT/comments-\$bead_id.json"
    exit 0
  fi
  case "\$bead_id" in
    fleet-101) echo '[{"text":"VERDICT: PASS Delta: origin/main..'$tip101'"}]'; exit 0 ;;
    fleet-del) echo '[{"text":"VERDICT: PASS Delta: origin/main..'$tip_del'"}]'; exit 0 ;;
    fleet-rebase) echo '[{"text":"VERDICT: PASS Delta: origin/main..'$pre_rebase_sha'"}]'; exit 0 ;;
    fleet-1012) echo '[{"text":"VERDICT: PASS Delta: origin/main..'$tip1012'"}]'; exit 0 ;;
    fleet-recleared) echo '[{"text":"VERDICT: PASS Delta: origin/main..'$tipfail'"}]'; exit 0 ;;
    fleet-stale-iso) echo '[{"text":"VERDICT: PASS Delta: origin/main..'$iso_old_tip'"}]'; exit 0 ;;
    fleet-102) echo '[{"text":"VERDICT: PASS Delta: origin/main..'$old_tip'"}]'; exit 0 ;;
    fleet-xnug) echo '[{"text":"VERDICT: PASS Delta: origin/main..'$cad_tip1'"}]'; exit 0 ;;
    fleet-cgj4) echo '[{"text":"VERDICT: PASS Delta: origin/main..'$cad_tip2'"}]'; exit 0 ;;
    fleet-multipin) echo '[{"text":"VERDICT: PASS Delta: origin/main..'$tip101'"}]'; exit 0 ;;
    fleet-fail) echo '[{"text":"VERDICT: FAIL"}]'; exit 0 ;;
  esac
  echo "[]"
  exit 0
fi
if [[ " \$* " =~ " --label merge-queue " ]]; then
  cat << 'JSON'
[
  {"id":"fleet-101","title":"Cleared task","status":"open","labels":["merge-queue","cleared:$tip101"],"assignee":"imp-1"},
  {"id":"fleet-del","title":"Deleted task","status":"open","labels":["merge-queue","cleared:$tip_del"],"assignee":"imp-del"},
  {"id":"fleet-rebase","title":"Rebased task","status":"open","labels":["merge-queue","cleared:$pre_rebase_sha"],"assignee":"imp-rebase"},
  {"id":"fleet-1012","title":"Stem overlap task","status":"open","labels":["merge-queue","cleared:$tip1012"],"assignee":"imp-1012"},
  {"id":"fleet-101.2","title":"Dotted unpinned task","status":"open","labels":["merge-queue"],"assignee":"imp-dot"},
  {"id":"fleet-201","title":"Parent task","status":"open","labels":["merge-queue"],"assignee":"imp-parent"},
  {"id":"fleet-fail","title":"Failed review task","status":"open","labels":["merge-queue","cleared:$tipfail","review-failed"],"assignee":"imp-fail"},
  {"id":"fleet-recleared","title":"Re-cleared task on fleet/imp-fail (FAIL->PASS transition)","status":"open","labels":["merge-queue","cleared:$tipfail"],"assignee":"imp-fail"},
  {"id":"fleet-stale-iso","title":"Stale task with unrelated sitting at old tip","status":"open","labels":["merge-queue","cleared:$iso_old_tip"],"assignee":"imp-stale-iso"},
  {"id":"fleet-102","title":"Stale task","status":"open","labels":["merge-queue","cleared:$old_tip"],"assignee":"imp-2"},
  {"id":"fleet-103","title":"Unpinned task","status":"open","labels":["merge-queue"],"assignee":"imp-3"},
  {"id":"fleet-xnug","title":"Xnug task","status":"open","labels":["merge-queue","cleared:$cad_tip1"],"assignee":"imp-cad"},
  {"id":"fleet-cgj4","title":"Cgj4 task","status":"open","labels":["merge-queue","cleared:$cad_tip2"],"assignee":"imp-cad"},
  {"id":"fleet-orphan","title":"Orphan task","status":"open","labels":["merge-queue","cleared:9999999"],"assignee":"imp-none"},
  {"id":"fleet-multipin","title":"Multipin task on fleet/imp-101","status":"open","labels":["merge-queue","cleared:1111111","cleared:$tip101"],"assignee":"imp-1"}
]
JSON
  exit 0
fi
echo "[]"
exit 0
EOF
chmod +x "$mock_bin/bd"

cat > "$mock_bin/git" << EOF
#!/usr/bin/env bash
if [ -f "$ROOT/fail-diff.flag" ] && [ "\$1" = "diff" ]; then
  echo "fatal: simulated diff error" >&2
  exit 1
fi
exec /usr/bin/git "\$@"
EOF
chmod +x "$mock_bin/git"

# Restart server with mock_bin in PATH and beads-dbs configured
if [ -n "${SERVER_PID:-}" ]; then
  kill "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
fi

echo "mockdb $mock_repo" > "$TEST_HOME/.fleet/beads-dbs"
PATH="$mock_bin:$PATH" node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!

for i in {1..50}; do
  if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done

mq_res=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")
b101_sha=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .cleared_sha' <<<"$mq_res" 2>/dev/null || echo "")
b102_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-102") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")
b102_sha=$(jq -r '.queues[0].queued[] | select(.id == "fleet-102") | .cleared_sha' <<<"$mq_res" 2>/dev/null || echo "")
b103_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-103") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")

if [ "$b101_sync" = "cleared" ] && [ "$b101_sha" = "$tip101" ]; then
  pass "5a matching cleared SHA reports sync_state=cleared and carries cleared_sha"
else
  fail "5a cleared state" "sync=$b101_sync sha=$b101_sha expected $tip101"
fi

if [ "$b102_sync" = "stale" ] && [ "$b102_sha" = "$old_tip" ]; then
  pass "5b moved branch tip reports sync_state=stale and preserves reviewed sha"
else
  fail "5b stale state" "sync=$b102_sync sha=$b102_sha expected $old_tip"
fi

if [ "$b103_sync" = "unpinned" ]; then
  pass "5c bead without cleared label reports sync_state=unpinned"
else
  fail "5c unpinned state" "sync=$b103_sync"
fi

# 5d: branch-reuse case: bead xnug matches branch history and detects tip moved to cgj4
xnug_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-xnug") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")
xnug_branch=$(jq -r '.queues[0].queued[] | select(.id == "fleet-xnug") | .branch' <<<"$mq_res" 2>/dev/null || echo "")
xnug_bsha=$(jq -r '.queues[0].queued[] | select(.id == "fleet-xnug") | .branch_sha' <<<"$mq_res" 2>/dev/null || echo "")
xnug_csha=$(jq -r '.queues[0].queued[] | select(.id == "fleet-xnug") | .cleared_sha' <<<"$mq_res" 2>/dev/null || echo "")

if [ "$xnug_sync" = "stale" ] && [ "$xnug_branch" = "fleet/imp-cad" ] && [ "$xnug_bsha" = "$cad_tip2" ] && [ "$xnug_csha" = "$cad_tip1" ]; then
  pass "5d branch reuse: bead xnug detects overtaken tip on fleet/imp-cad as stale"
else
  fail "5d branch reuse xnug" "sync=$xnug_sync branch=$xnug_branch bsha=$xnug_bsha csha=$xnug_csha"
fi

# 5e: branch-reuse case: newer bead cgj4 matches tip and reports cleared
cgj4_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-cgj4") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")
cgj4_csha=$(jq -r '.queues[0].queued[] | select(.id == "fleet-cgj4") | .cleared_sha' <<<"$mq_res" 2>/dev/null || echo "")

if [ "$cgj4_sync" = "cleared" ] && [ "$cgj4_csha" = "$cad_tip2" ]; then
  pass "5e branch reuse: newer bead cgj4 reports sync_state=cleared at current tip"
else
  fail "5e branch reuse cgj4" "sync=$cgj4_sync csha=$cgj4_csha expected $cad_tip2"
fi

# 5f: unmatched bead with cleared sha reports no_branch (never falsely cleared)
orphan_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-orphan") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")
if [ "$orphan_sync" = "no_branch" ]; then
  pass "5f unmatched bead reports sync_state=no_branch instead of false cleared"
else
  fail "5f unmatched bead" "sync=$orphan_sync"
fi

# 5g: multiple cleared labels prefers the one matching branch tip
multi_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-multipin") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")
multi_sha=$(jq -r '.queues[0].queued[] | select(.id == "fleet-multipin") | .cleared_sha' <<<"$mq_res" 2>/dev/null || echo "")
if [ "$multi_sync" = "cleared" ] && [ "$multi_sha" = "$tip101" ]; then
  pass "5g multiple cleared labels selects matching branch tip SHA"
else
  fail "5g multiple cleared labels" "sync=$multi_sync sha=$multi_sha expected $tip101"
fi

# 5h: overlapping stem branches do not cross-match
b101_branch=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .branch' <<<"$mq_res" 2>/dev/null || echo "")
b1012_branch=$(jq -r '.queues[0].queued[] | select(.id == "fleet-1012") | .branch' <<<"$mq_res" 2>/dev/null || echo "")
b1012_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-1012") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")

if [ "$b101_branch" = "fleet/imp-101" ] && [ "$b1012_branch" = "fleet/imp-1012" ] && [ "$b1012_sync" = "cleared" ]; then
  pass "5h overlapping stem branches (fleet/imp-1012 vs fleet/imp-101) match their exact respective beads"
else
  fail "5h overlapping stem branches" "b101_branch=$b101_branch b1012_branch=$b1012_branch b1012_sync=$b1012_sync"
fi

# 5i: unpinned dotted bead ID (fleet-101.2) matches literal dot branch (fleet/imp-101.2) and NOT wildcard fleet/imp-101x2
bdot_branch=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101.2") | .branch' <<<"$mq_res" 2>/dev/null || echo "")
bdot_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101.2") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")

if [ "$bdot_branch" = "fleet/imp-101.2" ] && [ "$bdot_sync" = "unpinned" ]; then
  pass "5i unpinned dotted bead ID (fleet-101.2) matches literal branch fleet/imp-101.2 and not fleet/imp-101x2"
else
  fail "5i dotted bead ID match" "bdot_branch=$bdot_branch bdot_sync=$bdot_sync"
fi

# 5j: parent bead fleet-201 does NOT match dotted child branch fleet/imp-201.2
b201_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-201") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")
b201_branch=$(jq -r '.queues[0].queued[] | select(.id == "fleet-201") | .branch' <<<"$mq_res" 2>/dev/null || echo "")

if [ "$b201_sync" = "no_branch" ] && [ "$b201_branch" = "null" ]; then
  pass "5j parent bead fleet-201 does not match dotted child branch fleet/imp-201.2 and reports no_branch"
else
  fail "5j parent vs dotted child" "b201_sync=$b201_sync b201_branch=$b201_branch"
fi

# 5k: queued bead with matching pin but review-failed label reports sync_state=review_failed
bfail_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-fail") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")

if [ "$bfail_sync" = "review_failed" ]; then
  pass "5k queued bead with matching pin but review-failed label reports sync_state=review_failed"
else
  fail "5k review-failed status" "bfail_sync=$bfail_sync"
fi

# 5l: stale branch with unrelated branch sitting at old tip reports stale on its own branch
biso_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-stale-iso") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")
biso_branch=$(jq -r '.queues[0].queued[] | select(.id == "fleet-stale-iso") | .branch' <<<"$mq_res" 2>/dev/null || echo "")

if [ "$biso_sync" = "stale" ] && [ "$biso_branch" = "fleet/imp-stale-iso" ]; then
  pass "5l stale branch with unrelated branch sitting at old tip matches attributable branch and reports stale"
else
  fail "5l stale branch isolation" "biso_sync=$biso_sync biso_branch=$biso_branch expected stale on fleet/imp-stale-iso"
fi

# 5m: re-cleared bead (FAIL -> PASS re-review where review-failed was removed) reports cleared
breclear_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-recleared") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")

if [ "$breclear_sync" = "cleared" ]; then
  pass "5m re-cleared bead (FAIL -> PASS transition) reports sync_state=cleared"
else
  fail "5m FAIL->PASS transition" "breclear_sync=$breclear_sync"
fi

# 5n: valid rebase with byte-identical delta preserves cleared status with rebased=true
brebase_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-rebase") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")
brebase_rebased=$(jq -r '.queues[0].queued[] | select(.id == "fleet-rebase") | .rebased' <<<"$mq_res" 2>/dev/null || echo "")
brebase_bsha=$(jq -r '.queues[0].queued[] | select(.id == "fleet-rebase") | .branch_sha' <<<"$mq_res" 2>/dev/null || echo "")
brebase_csha=$(jq -r '.queues[0].queued[] | select(.id == "fleet-rebase") | .cleared_sha' <<<"$mq_res" 2>/dev/null || echo "")

if [ "$brebase_sync" = "cleared" ] && [ "$brebase_rebased" = "true" ] && [ "$brebase_bsha" = "$post_rebase_sha" ] && [ "$brebase_csha" = "$pre_rebase_sha" ]; then
  pass "5n valid rebase with identical delta preserves cleared status (rebased=true)"
else
  fail "5n rebase delta identity" "sync=$brebase_sync rebased=$brebase_rebased bsha=$brebase_bsha csha=$brebase_csha"
fi

# 5o: deleted remote branch is pruned on refresh and reports no_branch instead of false cleared
bdel_sync_before=$(jq -r '.queues[0].queued[] | select(.id == "fleet-del") | .sync_state' <<<"$mq_res" 2>/dev/null || echo "")
# Delete branch on origin
git -C "$mock_repo" push -q origin --delete fleet/imp-deleted
# Query mergequeue again (triggers git fetch --prune)
mq_res2=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
bdel_sync_after=$(jq -r '.queues[0].queued[] | select(.id == "fleet-del") | .sync_state' <<<"$mq_res2" 2>/dev/null || echo "")

if [ "$bdel_sync_before" = "cleared" ] && [ "$bdel_sync_after" = "no_branch" ]; then
  pass "5o remote branch deletion is pruned on fetch and reports no_branch instead of false cleared"
else
  fail "5o remote branch prune" "before=$bdel_sync_before after=$bdel_sync_after expected cleared -> no_branch"
fi

# 5p: fetch failure marks clearance state unknown rather than falsely green
git -C "$mock_repo" remote set-url origin "$ROOT/nonexistent-remote.git"
mq_res_err=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_sync_err=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_err" 2>/dev/null || echo "")
fetch_ok_err=$(jq -r '.queues[0].fetch_ok' <<<"$mq_res_err" 2>/dev/null || echo "")

# Restore origin URL
git -C "$mock_repo" remote set-url origin "$mock_origin"
mq_res_restored=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_sync_restored=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_restored" 2>/dev/null || echo "")

if [ "$b101_sync_err" = "unknown" ] && [ "$fetch_ok_err" = "false" ] && [ "$b101_sync_restored" = "cleared" ]; then
  pass "5p remote fetch failure marks clearance state unknown rather than falsely cleared"
else
  fail "5p remote fetch failure" "sync_err=$b101_sync_err fetch_ok=$fetch_ok_err restored=$b101_sync_restored"
fi

# 5q: fresh clone where old cleared commit was never fetched reports unknown rather than false stale
git -C "$mock_origin" gc --prune=now -q 2>/dev/null || true
mock_fresh="$ROOT/mq-fresh-clone"
git clone -q "$mock_origin" "$mock_fresh"
mkdir -p "$mock_fresh/.beads"

echo "mockdb $mock_fresh" > "$TEST_HOME/.fleet/beads-dbs"
mq_res_fresh=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
bfresh_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-rebase") | .sync_state' <<<"$mq_res_fresh" 2>/dev/null || echo "")
echo "mockdb $mock_repo" > "$TEST_HOME/.fleet/beads-dbs"

if [ "$bfresh_sync" = "unknown" ]; then
  pass "5q fresh clone with unresolvable reviewed commit reports sync_state=unknown rather than false stale"
else
  fail "5q fresh clone unresolvable commit" "bfresh_sync=$bfresh_sync expected unknown"
fi

# 5r: git diff error during delta comparison reports unknown rather than false stale
touch "$ROOT/fail-diff.flag"
mq_res_differr=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
rm -f "$ROOT/fail-diff.flag"
bdifferr_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-rebase") | .sync_state' <<<"$mq_res_differr" 2>/dev/null || echo "")

if [ "$bdifferr_sync" = "unknown" ]; then
  pass "5r git diff failure during delta check reports sync_state=unknown rather than false stale"
else
  fail "5r diff error handling" "sync=$bdifferr_sync expected unknown"
fi

# 5s: bead with cleared label whose comments contain VERDICT: FAIL reports review_failed (fleet-neo6 repro)
cat > "$ROOT/comments-fleet-101.json" << 'JSON'
[
  {"id":"c1","text":"Implementation complete.","created_at":"2026-10-11T10:00:00Z"},
  {"id":"c2","text":"VERDICT: FAIL - missing tests and edge cases","created_at":"2026-10-11T10:05:00Z"}
]
JSON
# Restart server to ensure clean verdict cache
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
PATH="$mock_bin:$PATH" node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!
for i in {1..50}; do
  if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

mq_res_vfail=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_vfail_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_vfail" 2>/dev/null || echo "")

if [ "$b101_vfail_sync" = "review_failed" ]; then
  pass "5s bead with cleared label whose comment verdict is FAIL reports sync_state=review_failed (fleet-neo6)"
else
  fail "5s comment VERDICT: FAIL precedence" "b101_sync=$b101_vfail_sync expected review_failed"
fi

# 5t: bead whose verdict comment pins an older SHA reports stale even if cleared label was updated to tip (fleet-neo6 shape 2)
cat > "$ROOT/comments-fleet-101.json" << EOF
[
  {"id":"c1","text":"Implementation complete.","created_at":"2026-10-11T10:00:00Z"},
  {"id":"c2","text":"VERDICT: PASS Delta: origin/main..$old_tip","created_at":"2026-10-11T10:05:00Z"}
]
EOF
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
PATH="$mock_bin:$PATH" node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!
for i in {1..50}; do
  if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

mq_res_vstale=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_vstale_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_vstale" 2>/dev/null || echo "")
b101_vstale_sha=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .cleared_sha' <<<"$mq_res_vstale" 2>/dev/null || echo "")

if [ "$b101_vstale_sync" = "stale" ] && [ "$b101_vstale_sha" = "$old_tip" ]; then
  pass "5t verdict comment pin overrides label and reports stale when branch tip moved (fleet-neo6)"
else
  fail "5t comment verdict pin authority" "sync=$b101_vstale_sync sha=$b101_vstale_sha expected stale with sha $old_tip"
fi

# 5u: bead with comments but no PASS verdict and no reviewed label reports unreviewed (fleet-neo6)
cat > "$ROOT/comments-fleet-101.json" << 'JSON'
[
  {"id":"c1","text":"Working on changes, please review.","created_at":"2026-10-11T10:00:00Z"}
]
JSON
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
PATH="$mock_bin:$PATH" node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!
for i in {1..50}; do
  if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

mq_res_unrev=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_unrev_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_unrev" 2>/dev/null || echo "")

if [ "$b101_unrev_sync" = "unreviewed" ]; then
  pass "5u bead with comments lacking PASS verdict and reviewed label reports unreviewed (fleet-neo6)"
else
  fail "5u unreviewed status" "sync=$b101_unrev_sync expected unreviewed"
fi

# 5v: prose mentioning VERDICT: PASS under negation does NOT clear the bead (fleet-neo6 Finding P1)
cat > "$ROOT/comments-fleet-101.json" << EOF
[
  {"text":"No reviewer has written VERDICT: PASS for this delta yet. It would pin Delta: origin/main..$tip101."}
]
EOF
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
PATH="$mock_bin:$PATH" node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!
for i in {1..50}; do
  if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

mq_res_vneg=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_vneg_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_vneg" 2>/dev/null || echo "")

if [ "$b101_vneg_sync" = "unreviewed" ]; then
  pass "5v prose mentioning VERDICT: PASS under negation does not clear bead (fleet-neo6)"
else
  fail "5v prose negation false clearance" "sync=$b101_vneg_sync expected unreviewed"
fi

rm -f "$ROOT"/comments-*.json

# 5w: op() clears verdictCache on successful bead write (fleet-neo6 Finding P2)
# 1. Warm cache with default PASS for fleet-101
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
PATH="$mock_bin:$PATH" node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!
for i in {1..50}; do
  if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
mq_res_w1=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_w1_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_w1" 2>/dev/null || echo "")

# 2. Put a new FAIL comment on disk for mock bd
cat > "$ROOT/comments-fleet-101.json" << 'JSON'
[
  {"id":"c1","text":"VERDICT: FAIL","created_at":"2026-10-11T12:00:00Z"}
]
JSON

# 3. Post a comment write through /beads/op (which invalidates verdictCache)
op_res=$(curl -s -X POST -H "content-type: application/json" -d '{"db":"mockdb","op":"comment","id":"fleet-101","text":"VERDICT: FAIL"}' "http://127.0.0.1:$INBOX_PORT/beads/op" 2>/dev/null || echo "{}")

# 4. Immediate mergequeue query should see updated review_failed verdict without waiting 30s TTL
mq_res_w2=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_w2_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_w2" 2>/dev/null || echo "")

if [ "$b101_w1_sync" = "cleared" ] && [ "$b101_w2_sync" = "review_failed" ]; then
  pass "5w op() invalidates verdict cache so new comment verdict reflects immediately (fleet-neo6)"
else
  fail "5w verdictCache invalidation on op" "before=$b101_w1_sync after=$b101_w2_sync expected cleared -> review_failed"
fi

rm -f "$ROOT"/comments-*.json

# 5x: unpinned VERDICT: PASS without commit SHA reports unpinned even with cleared label (fleet-neo6 Finding P1)
cat > "$ROOT/comments-fleet-101.json" << 'JSON'
[
  {"text":"VERDICT: PASS - looks good overall"}
]
JSON
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
PATH="$mock_bin:$PATH" node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!
for i in {1..50}; do
  if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

mq_res_unpin=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_unpin_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_unpin" 2>/dev/null || echo "")

if [ "$b101_unpin_sync" = "unpinned" ]; then
  pass "5x unpinned VERDICT: PASS comment without commit SHA reports sync_state=unpinned (fleet-neo6)"
else
  fail "5x unpinned verdict false clearance" "sync=$b101_unpin_sync expected unpinned"
fi

rm -f "$ROOT"/comments-*.json

# 5y: OK-with-notes from shared vocabulary clears landing (fleet-neo6 Finding P2)
cat > "$ROOT/comments-fleet-101.json" << EOF
[
  {"text":"VERDICT: OK-with-notes Delta: origin/main..$tip101\nNotes: all good"}
]
EOF
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
PATH="$mock_bin:$PATH" node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!
for i in {1..50}; do
  if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

mq_res_oknotes=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_oknotes_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_oknotes" 2>/dev/null || echo "")

if [ "$b101_oknotes_sync" = "cleared" ]; then
  pass "5y OK-with-notes from shared vocabulary reports sync_state=cleared (fleet-neo6)"
else
  fail "5y OK-with-notes acceptance" "sync=$b101_oknotes_sync expected cleared"
fi

rm -f "$ROOT"/comments-*.json

# 5z1: reviewer standard format 'Delta: <bead> <base>..<tip>' clears the bead (fleet-neo6 Round 2 Finding P1)
cat > "$ROOT/comments-fleet-101.json" << EOF
[
  {"text":"VERDICT: PASS\nDelta: fleet-101 origin/main..$tip101\nNotes: verified"}
]
EOF
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
PATH="$mock_bin:$PATH" node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!
for i in {1..50}; do
  if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

mq_res_std_delta=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_std_delta_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_std_delta" 2>/dev/null || echo "")

if [ "$b101_std_delta_sync" = "cleared" ]; then
  pass "5z1 Delta: <bead> <base>..<tip> format recognized and reports sync_state=cleared (fleet-neo6)"
else
  fail "5z1 standard Delta format recognition" "sync=$b101_std_delta_sync expected cleared"
fi

rm -f "$ROOT"/comments-*.json

# 5z2: compound token VERDICT: PASS-FAIL is rejected and reports unreviewed (fleet-neo6 Round 2 Finding P1)
cat > "$ROOT/comments-fleet-101.json" << EOF
[
  {"text":"VERDICT: PASS-FAIL Delta: origin/main..$tip101\nNotes: conflicting"}
]
EOF
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
PATH="$mock_bin:$PATH" node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!
for i in {1..50}; do
  if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

mq_res_passfail=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_passfail_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_passfail" 2>/dev/null || echo "")

if [ "$b101_passfail_sync" = "unreviewed" ]; then
  pass "5z2 compound VERDICT: PASS-FAIL rejected as unparseable and reports unreviewed (fleet-neo6)"
else
  fail "5z2 PASS-FAIL rejection" "sync=$b101_passfail_sync expected unreviewed"
fi

rm -f "$ROOT"/comments-*.json

# 5z3: conflicting verdict tokens like 'VERDICT: PASS: FAIL' reject and report unreviewed (fleet-neo6 Round 3 Finding P1)
cat > "$ROOT/comments-fleet-101.json" << EOF
[
  {"text":"VERDICT: PASS: FAIL\nDelta: fleet-101 origin/main..$tip101\nFindings: colon conflicting"}
]
EOF
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
PATH="$mock_bin:$PATH" node inbox/server.mjs "$INBOX_PORT" >/dev/null 2>&1 &
SERVER_PID=$!
for i in {1..50}; do
  if curl -s "http://127.0.0.1:$INBOX_PORT/status" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

mq_res_colonfail=$(curl -s "http://127.0.0.1:$INBOX_PORT/mergequeue" 2>/dev/null || echo "{}")
b101_colonfail_sync=$(jq -r '.queues[0].queued[] | select(.id == "fleet-101") | .sync_state' <<<"$mq_res_colonfail" 2>/dev/null || echo "")

if [ "$b101_colonfail_sync" = "unreviewed" ]; then
  pass "5z3 conflicting VERDICT: PASS: FAIL rejected and reports unreviewed (fleet-neo6)"
else
  fail "5z3 PASS: FAIL rejection" "sync=$b101_colonfail_sync expected unreviewed"
fi

rm -f "$ROOT"/comments-*.json

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

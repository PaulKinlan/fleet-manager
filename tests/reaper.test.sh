#!/usr/bin/env bash
# tests/reaper.test.sh — regression and behavior tests for remote/reaper.mjs
# Verifies crashpad helper handling (fleet-9agp):
# - Detached PPID 1 chrome_crashpad_handler helpers belonging to active browser runs are NOT killed
# - Leaked / orphaned crashpad helpers whose browser has ended ARE collected
# - Runaway browsers (>= 45m) and declared bounds are respected
set -uo pipefail

# fleet-gp8e: fixtures must not INHERIT the real inbox port, which includes inheriting it from the environment.
# reaper.mjs now reads FLEET_INBOX_PORT from the env first (so a fixture can aim delivery), which means an
# ambient export in the caller's shell would otherwise reach every run here - and test 21b, which exists to
# prove an un-redirected fixture REFUSES, would instead post to whatever arrived. Measured with
# FLEET_INBOX_PORT=7777 exported: 21b failed because the fixture posted to the real hub inbox. Clearing it
# here makes the suite hermetic and 21b's premise true. No test may assume the caller's environment is clean.
unset FLEET_INBOX_PORT

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0; FAIL=0

ok()   { PASS=$((PASS + 1)); printf "  ok %02d - %s\n" "$PASS" "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf "  NOT OK - %s\n" "$1"; echo "    line: ${BASH_LINENO[0]}"; }
has()  { [[ "$1" == *"$2"* ]] && ok "$3" || { bad "$3"; echo "    expected to find: '$2'"; echo "    got: '$1'"; }; }
nhas() { [[ "$1" != *"$2"* ]] && ok "$3" || { bad "$3"; echo "    expected NOT to find: '$2'"; echo "    got: '$1'"; }; }


# Hermetic test environment created upfront to keep dry-run from mutating real ~/.fleet state
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
# fleet-gp8e: every LIVE (non --dry-run) run below must be aimed at THIS port, never the shared hub inbox. The
# reaper addresses the inbox by port and used to take that port only from a file under HOME, so isolating HOME
# did not isolate the target and these very runs delivered "[reaper] ... on test-vm" into the real inbox. The
# reaper now also refuses to notify from a fixture that did not set this, so the two guards cover each other.
FIXTURE_INBOX_PORT=19873
MOCK_BIN="$TEST_DIR/bin"
mkdir -p "$MOCK_BIN" "$TEST_DIR/home/.fleet"
cat > "$TEST_DIR/home/.fleet/env" <<'EOF'
FLEET_VM=test-vm
EOF

PS_STUB="$MOCK_BIN/ps"

run_reaper() {
  HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" node "$HERE/remote/reaper.mjs" --dry-run --list 2>&1
}

echo "# --- test 1: syntax check ---"
node --check "$HERE/remote/reaper.mjs" 2>/dev/null && ok "reaper.mjs syntax is valid" || bad "reaper.mjs syntax check failed"

echo "# --- test 2: dry-run with isolated HOME ---"
out=$(HOME="$TEST_DIR/home" node "$HERE/remote/reaper.mjs" --dry-run 2>&1); rc=$?
if [ $rc -eq 0 ] && [[ "$out" == *"reaper:"* ]]; then
  ok "reaper.mjs runs dry-run with isolated HOME"
else
  bad "reaper.mjs failed live dry-run (rc=$rc)"
  echo "    $out"
fi

echo "# --- test 3: active browser gate with detached crashpad helper (fleet-9agp) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# Lane host / runner
echo "   10     1   800   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# Live browser running for 12m (720s)
echo "   50    10   720   1.0  200000 exedev chrome /usr/bin/google-chrome --headless --user-data-dir=/tmp/p1"
# Detached crashpad helper with PPID 1 running for 12m (720s)
echo "  100     1   720   0.0   15000 exedev chrome_crashpad /opt/google/chrome/chrome_crashpad_handler --database=/tmp/p1/Crash Reports"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "0 would be killed" "active crashpad helper is not killed while browser runs"
nhas "$out" "KILL" "no kill actions during active browser run"

echo "# --- test 4: ended browser gate (orphaned helper collected) (fleet-9agp) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# Browser process has exited. Only detached crashpad helper remains at age 12m (720s)
echo "  100     1   720   0.0   15000 exedev chrome_crashpad /opt/google/chrome/chrome_crashpad_handler --database=/tmp/p1/Crash Reports"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "1 would be killed" "orphaned crashpad helper is collected after browser exits"
has "$out" "KILL orphaned browser (12 min, nobody will close it)" "reaper names orphaned browser reason for leaked helper"

echo "# --- test 5: old leaked helper vs new active browser ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1   800   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# New active browser started 2m ago (120s)
echo "   50    10   120   1.0  200000 exedev chrome /usr/bin/google-chrome --headless --user-data-dir=/tmp/new-run"
# Old leaked helper from previous run 30m ago (1800s)
echo "  100     1  1800   0.0   15000 exedev chrome_crashpad /opt/google/chrome/chrome_crashpad_handler --database=/tmp/old-run/Crash Reports"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "1 would be killed" "old leaked helper is killed while new browser is spared"
has "$out" "KILL orphaned browser (30 min, nobody will close it)" "identifies leaked helper as orphaned"

echo "# --- test 6: runaway browser (>= 45m limit) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1  3000   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# Runaway browser running for 46m (2760s)
echo "   50    10  2760   1.0  200000 exedev chrome /usr/bin/google-chrome --headless --user-data-dir=/tmp/p1"
# Crashpad helper running for 46m (2760s)
echo "  100     1  2760   0.0   15000 exedev chrome_crashpad /opt/google/chrome/chrome_crashpad_handler --database=/tmp/p1/Crash Reports"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "2 would be killed" "runaway browser and helper are both killed at >= 45m"
has "$out" "KILL browser running 46 min (limit 45)" "names 45 min browser limit"

echo "# --- test 7: browser within declared timeout bound ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1  1200   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# Runner under timeout 1800s (30m) running for 15m (900s)
echo "   40    10   900   0.0    2000 exedev timeout /usr/bin/timeout 1800 bash run.sh"
echo "   50    40   900   1.0  200000 exedev chrome /usr/bin/google-chrome --headless --user-data-dir=/tmp/p1"
echo "  100     1   900   0.0   15000 exedev chrome_crashpad /opt/google/chrome/chrome_crashpad_handler --database=/tmp/p1/Crash Reports"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "0 would be killed" "browser and helper within declared bound are spared"

echo "# --- test 8: reverse iteration order bound inheritance (P2 finding) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# Both helper and browser root are PPID 1 orphans; helper listed before browser root in ps output
echo "   10     1  3600   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# Crashpad helper PID 20 is visited before browser job PID 40/50
echo "   20     1  2760   0.0   15000 exedev chrome_crashpad /opt/google/chrome/chrome_crashpad_handler --database=/tmp/p1/Crash Reports"
echo "   40     1  2760   0.0    2000 exedev timeout /usr/bin/timeout 3600 bash run.sh"
echo "   50    40  2760   1.0  200000 exedev chrome /usr/bin/google-chrome --headless --user-data-dir=/tmp/p1"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "0 would be killed" "helper inherits boundMin regardless of job iteration order"

echo "# --- test 9: leaked helper from ended run not spared by unrelated older browser (P2 finding) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1  2000   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# Unrelated older browser on lane-b running for 20m (1200s)
echo "   30    10  1200   1.0  200000 exedev chrome /usr/bin/google-chrome --headless --user-data-dir=/tmp/lane-b"
# Leaked helper from lane-a ended run (12m old = 720s) with different database and lifetime
echo "  100     1   720   0.0   15000 exedev chrome_crashpad /opt/google/chrome/chrome_crashpad_handler --database=/tmp/lane-a/Crash Reports"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "1 would be killed" "unrelated older browser does not spare leaked helper from ended run"
has "$out" "KILL orphaned browser (12 min, nobody will close it)" "identifies leaked helper as orphaned"

echo "# --- test 10: crashpad helper inherits bound beyond 45m (P2 finding) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1  3600   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# Browser run bounded by timeout 3600 running for 46m (2760s)
echo "   40    10  2760   0.0    2000 exedev timeout /usr/bin/timeout 3600 bash run.sh"
echo "   50    40  2760   1.0  200000 exedev chrome /usr/bin/google-chrome --headless --user-data-dir=/tmp/p1"
# Helper running for 46m (2760s) matching database path
echo "  100     1  2760   0.0   15000 exedev chrome_crashpad /opt/google/chrome/chrome_crashpad_handler --database=/tmp/p1/Crash Reports"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "0 would be killed" "helper survives past 45m when parent browser is inside declared bound"

echo "# --- test 11: unbounded lane-owned runaway CPU hog (fleet-qt2k) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# Lane host
echo "   10     1  3000   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# Tool call process (unbounded bash)
echo "   40    10  2100   0.0    2000 exedev bash /tmp/dty7.sh"
# Child python3 burning 96.8% CPU for 35 min (2100s)
echo "   4200001    40  2100  96.8   40000 exedev python3 /tmp/script.py"
STUB
chmod +x "$PS_STUB"

# fleet-7wiie: the kill now needs a MEASURED busy duration, not a process lifetime, so this fixture seeds the
# busy clock 31 minutes back for the hot pid. That is the honest version of "it has been a hog for 30m": the
# reaper saw it hot 31 minutes ago and has seen it hot since.
mkdir -p "$TEST_DIR/home/.fleet"
jq -nc --argjson s "$(( $(date +%s) * 1000 - 31 * 60000 ))" '{pressure:0,busy:{"4200001:etimes:2100":{since:$s}}}' > "$TEST_DIR/home/.fleet/reaper-state.json"
out=$(run_reaper)
has "$out" "1 would be killed" "lane-owned runaway CPU hog is killed after 30m of MEASURED busy time"
has "$out" "KILL runaway busy process at 97% CPU" "reaper names runaway busy process and CPU %"
has "$out" "measured busy 31 min" "and the notice reports the busy time it measured"
nhas "$out" "for 35 min" "and it no longer claims a busy duration taken from the process age (fleet-7wiie)"

echo "# --- test 11c: a RECYCLED pid does not inherit the old hot streak (fleet-5450r) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1  3000   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
echo "   40    10  2100   0.0    2000 exedev bash /tmp/dty7.sh"
echo "   4200001    40  2100  96.8   40000 exedev python3 /tmp/script.py"
STUB
chmod +x "$PS_STUB"
# pid 50 is busy, but this is a NEW process wearing a recycled number: its start time is not the one the stored
# entry was written for. Before the fix the key was the bare pid, so it inherited a 31-minute hot streak and was
# killed on first sight.
mkdir -p "$TEST_DIR/home/.fleet"
jq -nc --argjson s "$(( $(date +%s) * 1000 - 31 * 60000 ))" '{pressure:0,busy:{"4200001:etimes:400":{since:$s}}}' > "$TEST_DIR/home/.fleet/reaper-state.json"
out=$(run_reaper)
has "$out" "0 would be killed" "a recycled pid does not inherit the previous process's hot streak"
echo "# --- test 11d: control - the SAME identity still carries its streak, so 11c has teeth ---"
jq -nc --argjson s "$(( $(date +%s) * 1000 - 31 * 60000 ))" '{pressure:0,busy:{"4200001:etimes:2100":{since:$s}}}' > "$TEST_DIR/home/.fleet/reaper-state.json"
out=$(run_reaper)
has "$out" "1 would be killed" "the same pid AND the same start time still accumulates busy time"

echo "# --- test 11b: a LONG-LIVED process hot for the first time is NOT killed (fleet-7wiie) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1  3000   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
echo "   40    10  2100   0.0    2000 exedev bash /tmp/dty7.sh"
echo "   4200001    40  2100  96.8   40000 exedev python3 /tmp/script.py"
STUB
chmod +x "$PS_STUB"
rm -f "$TEST_DIR/home/.fleet/reaper-state.json"
out=$(run_reaper)
has "$out" "0 would be killed" "a 35-minute-old process seen hot for the FIRST time is not killed"
nhas "$out" "KILL" "and nothing is killed for it"

echo "# --- test 12: newly started lane-owned busy process (< 30m) is spared (fleet-qt2k) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1  3000   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# Tool call running for 35 min, but python3 started only 5 min ago (300s)
echo "   40    10  2100   0.0    2000 exedev bash /tmp/test-runner.sh"
echo "   50    40   300  96.8   40000 exedev python3 /tmp/compute.py"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "0 would be killed" "newly started busy process is not prematurely killed"

echo "# --- test 13: lane-owned busy process within declared bound is spared (fleet-qt2k) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1  3000   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# Tool call running under timeout 3600 (60m)
echo "   40    10  2100   0.0    2000 exedev timeout /usr/bin/timeout 3600 bash run.sh"
echo "   4200001    40  2100  96.8   40000 exedev python3 /tmp/heavy_job.py"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "0 would be killed" "busy process within declared bound is spared"

echo "# --- test 14: multi-process pool summing to >90% CPU for >30m is killed (fleet-qt2k) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1  3000   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# Unbounded tool call running for 35 min with two worker processes at 50% CPU each
echo "   40    10  2100   0.0    2000 exedev bash /tmp/pool_runner.sh"
echo "   4200001    40  2100  50.0   40000 exedev python3 /tmp/worker1.py"
echo "   4200002    40  2100  50.0   40000 exedev python3 /tmp/worker2.py"
STUB
chmod +x "$PS_STUB"

# fleet-7wiie: same as the single-process case - the kill needs a MEASURED busy duration, so the two hot
# workers get a clock that started 31 minutes ago. Their individual 50% each is what makes them "busy"; the
# job's summed 100% is what the rule tests.
mkdir -p "$TEST_DIR/home/.fleet"
jq -nc --argjson s "$(( $(date +%s) * 1000 - 31 * 60000 ))" '{pressure:0,busy:{"4200001:etimes:2100":{since:$s},"4200002:etimes:2100":{since:$s}}}' > "$TEST_DIR/home/.fleet/reaper-state.json"
out=$(run_reaper)
has "$out" "1 would be killed" "multi-process pool summing to 100% CPU and busy for 31 measured minutes is killed"

echo "# --- test 15: unreapable PID in state.unreaped is spared from repeat kill, notice, and log (fleet-ezsf) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# Orphaned zombie Chrome process running for 25 min (1500s)
echo "   50     1  1500   0.0       0 exedev chrome [chrome] <defunct>"
STUB
chmod +x "$PS_STUB"

# Pre-populate reaper-state.json with unreaped record from previous kill
cat > "$TEST_DIR/home/.fleet/reaper-state.json" <<'EOF'
{
  "pressure": 0,
  "unreaped": {
    "50": {
      "firstKilledAt": 1700000000000,
      "age": 1400,
      "why": "orphaned browser (23 min, nobody will close it)",
      "cmd": "[chrome] <defunct>"
    }
  }
}
EOF

out=$(run_reaper)
has "$out" "0 would be killed" "unreapable zombie is not re-killed"
nhas "$out" "KILL" "no kill action executed for unreapable zombie"
has "$out" "[unreaped] 25m" "marked as unreaped in job list"
has "$out" "(killed, unreapable)" "annotated as killed and unreapable"

echo "# --- test 16: recycled PID is purged from unreaped and evaluated freshly (fleet-ezsf) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# A new process that recycled PID 50, started only 2 min ago (120s)
echo "   10     1  3000   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
echo "   50    10   120   0.0    2000 exedev bash /tmp/job.sh"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
state_after=$(cat "$TEST_DIR/home/.fleet/reaper-state.json")
nhas "$state_after" '"50"' "recycled PID is removed from state.unreaped"
has "$out" "0 would be killed" "fresh process with recycled PID is evaluated normally"

echo "# --- test 17: absent PID is cleaned up from state.unreaped (fleet-ezsf) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1  3000   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
STUB
chmod +x "$PS_STUB"

cat > "$TEST_DIR/home/.fleet/reaper-state.json" <<'EOF'
{
  "pressure": 0,
  "unreaped": {
    "99": {
      "firstKilledAt": 1700000000000,
      "age": 1400,
      "why": "orphaned browser",
      "cmd": "chrome"
    }
  }
}
EOF

out=$(run_reaper)
state_after=$(cat "$TEST_DIR/home/.fleet/reaper-state.json")
nhas "$state_after" '"99"' "terminated PID is pruned from state.unreaped"

echo "# --- test 18: live kill records surviving PID in state.unreaped and dedupes subsequent runs (fleet-ezsf) ---"
# Spawn a real zombie process using python whose parent reaps on SIGTERM (P1 finding)
PID_FILE="$TEST_DIR/zombie.pid"
python3 -c "
import os, time, sys, signal
pid = os.fork()
if pid == 0:
    os._exit(0)
with open('$PID_FILE', 'w') as f:
    f.write(f'{pid} {os.getpid()}\n')
def cleanup(signum, frame):
    try:
        os.waitpid(pid, 0)
    except Exception:
        pass
    sys.exit(0)
signal.signal(signal.SIGTERM, cleanup)
signal.signal(signal.SIGINT, cleanup)
for _ in range(300):
    time.sleep(0.1)
try:
    os.waitpid(pid, 0)
except Exception:
    pass
" &
PY_PID=$!
# Wait for zombie pid to be written
for _ in {1..50}; do
  [ -f "$PID_FILE" ] && break
  sleep 0.1
done
read Z_PID PARENT_PID < "$PID_FILE"

cat > "$PS_STUB" <<STUB
#!/usr/bin/env bash
# Real zombie process with age 25m (1500s)
echo "  $Z_PID     1  1500   0.0       0 exedev chrome [chrome] <defunct>"
STUB
chmod +x "$PS_STUB"

rm -f "$TEST_DIR/home/.fleet/reaper.jsonl" "$TEST_DIR/home/.fleet/reaper-state.json"

# First run: live (non-dry-run) with fast kill wait
out1=$(HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" FLEET_INBOX_PORT="$FIXTURE_INBOX_PORT" FLEET_REAP_KILL_WAIT_MS=50 node "$HERE/remote/reaper.mjs" 2>&1)
has "$out1" "1 killed" "live run attempts kill of zombie"

state1=$(cat "$TEST_DIR/home/.fleet/reaper-state.json")
has "$state1" "\"$Z_PID\"" "surviving zombie PID recorded in state.unreaped"

log1_lines=$(wc -l < "$TEST_DIR/home/.fleet/reaper.jsonl")
[ "$log1_lines" -eq 1 ] && ok "reaper.jsonl recorded exactly 1 kill record" || bad "expected 1 log line, got $log1_lines"
has "$(cat "$TEST_DIR/home/.fleet/reaper.jsonl")" "\"unreaped_pids\":[$Z_PID]" "reaper.jsonl marks unreaped_pids"

# Second run: 2 minutes later
out2=$(HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" FLEET_INBOX_PORT="$FIXTURE_INBOX_PORT" FLEET_REAP_KILL_WAIT_MS=50 node "$HERE/remote/reaper.mjs" 2>&1)
has "$out2" "0 killed" "second run spares already-unreaped zombie without re-killing"

log2_lines=$(wc -l < "$TEST_DIR/home/.fleet/reaper.jsonl")
[ "$log2_lines" -eq 1 ] && ok "no duplicate kill appended to reaper.jsonl on second run" || bad "expected 1 log line after rerun, got $log2_lines"

# Clean up: parent receives SIGTERM and reaps the child zombie (fleet-ezsf P1 finding)
kill -TERM "$PARENT_PID" 2>/dev/null || true
wait "$PY_PID" 2>/dev/null || true
sleep 0.1
if ! kill -0 "$Z_PID" 2>/dev/null; then
  ok "zombie process reaped cleanly without leaking"
else
  bad "zombie process leaked after parent cleanup"
fi

echo "# --- test 19: memory pressure fallback excludes unreaped jobs (fleet-ezsf P2 finding) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# Orphan process holding 500 MB RAM for 20m (1200s), but CPU is 0 so normal rules spare it
echo "   50     1  1200   0.0  500000 exedev process /usr/bin/big_process"
STUB
chmod +x "$PS_STUB"

cat > "$TEST_DIR/home/.fleet/reaper-state.json" <<'EOF'
{
  "pressure": 1,
  "unreaped": {
    "50": {
      "firstKilledAt": 1700000000000,
      "age": 1100,
      "why": "using 500 MB RAM",
      "cmd": "/usr/bin/big_process"
    }
  }
}
EOF

# 19a: Under memory pressure (FLEET_TEST_MEM_PCT=95), pressure increments to 2, but unreaped job is excluded
out=$(FLEET_TEST_MEM_PCT=95 run_reaper)
has "$out" "0 would be killed" "unreaped job is not killed under memory pressure"
nhas "$out" "VM out of memory" "no memory pressure kill for unreaped job"

# 19b: When job is NOT unreaped, under memory pressure fallback triggers and targets it
cat > "$TEST_DIR/home/.fleet/reaper-state.json" <<'EOF'
{
  "pressure": 1
}
EOF
out2=$(FLEET_TEST_MEM_PCT=95 run_reaper)
has "$out2" "1 would be killed" "unrecorded job holding memory is killed under pressure fallback"
has "$out2" "VM out of memory" "memory pressure kill reason named"

echo "# --- test 20: surviving root with unrecorded child process is not skipped (fleet-ezsf P1 finding) ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# Orphaned browser root PID 50 running for 25m (1500s)
echo "   50     1  1500   0.0   10000 exedev chrome /usr/bin/chrome"
# Newly spawned child process PID 60 not in state.unreaped
echo "   60    50   120   0.0   10000 exedev chrome /usr/bin/chrome --child"
STUB
chmod +x "$PS_STUB"

cat > "$TEST_DIR/home/.fleet/reaper-state.json" <<'EOF'
{
  "pressure": 0,
  "unreaped": {
    "50": {
      "firstKilledAt": 1700000000000,
      "age": 1400,
      "why": "orphaned browser",
      "cmd": "/usr/bin/chrome"
    }
  }
}
EOF

out=$(run_reaper)
has "$out" "1 would be killed" "job with unrecorded child is not skipped by isUnreaped"

echo "# --- test 21: a fixture must not notify the SHARED inbox (fleet-gp8e) ---"
# Why this is the boundary and not a tell() special case: the inbox is addressed by PORT, and the port was the
# ONE thing reaper.mjs took from a file under HOME (conf.FLEET_INBOX_PORT) instead of the environment like
# every other fleet caller. Isolating HOME therefore did NOT isolate the target - the fixture has no
# fleet.conf, the lookup fell through to 7777, and this very test file's live runs delivered "on test-vm"
# alerts into the REAL hub inbox (the recurring fleet-pzim noise). Both halves are pinned here: an explicit
# private port is honoured (so delivery is still testable), and an un-redirected fixture refuses loudly.
NOTIF_LOG="$TEST_DIR/notif.log"; : > "$NOTIF_LOG"
NOTIF_PORT="$FIXTURE_INBOX_PORT"
node -e '
const http=require("http"),fs=require("fs");
const [port,log]=process.argv.slice(1);
http.createServer((q,r)=>{let b="";q.on("data",c=>b+=c);q.on("end",()=>{fs.appendFileSync(log,b+"\n");r.writeHead(200,{"content-type":"application/json"});r.end("{}")})}).listen(Number(port));
setTimeout(()=>process.exit(0), 60000);
' "$NOTIF_PORT" "$NOTIF_LOG" &
NOTIF_PID=$!
for _ in {1..40}; do (exec 3<>/dev/tcp/127.0.0.1/$NOTIF_PORT) 2>/dev/null && break; sleep 0.1; done

cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "  999999     1  1500   0.0       0 exedev chrome [chrome] <defunct>"
STUB
chmod +x "$PS_STUB"

# (a) an explicit private port is honoured, so the notification path stays testable from a fixture
rm -f "$TEST_DIR/home/.fleet/reaper.jsonl" "$TEST_DIR/home/.fleet/reaper-state.json"
out=$(HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" FLEET_INBOX_PORT="$NOTIF_PORT" FLEET_REAP_KILL_WAIT_MS=50 node "$HERE/remote/reaper.mjs" 2>&1)
sleep 0.5
has "$(cat "$NOTIF_LOG")" "on test-vm" "a fixture with an explicit private port notifies THAT port (the env redirect works)"

# (b) with no redirect, the only target left is the shared inbox: refuse, do not post
: > "$NOTIF_LOG"
rm -f "$TEST_DIR/home/.fleet/reaper.jsonl" "$TEST_DIR/home/.fleet/reaper-state.json"
out=$(HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" FLEET_REAP_KILL_WAIT_MS=50 node "$HERE/remote/reaper.mjs" 2>&1)
sleep 0.5
has "$out" "not notifying" "an un-redirected fixture refuses to notify the shared inbox"
nhas "$(cat "$NOTIF_LOG")" "on test-vm" "and nothing was delivered to the notification target"
kill "$NOTIF_PID" 2>/dev/null || true

echo "# --- test 22: a fixture never reaches the SHARED port, even when it names it (fleet-gp8e review) ---"
# The guard now reads "a fixture home never reaches the production port, however that port was supplied". Two
# ways to get it wrong: say nothing (the original bug - the 7777 fallback) or NAME 7777. The second is not
# hypothetical: probing this fix with FLEET_INBOX_PORT=7777 delivered a real message to the live hub inbox.
# Testing it must not repeat that, so fetch is replaced by a RECORDER through --import: if the guard ever
# regresses, the request lands in the recorder file instead of on the hub. A test whose failure mode is
# "post into production" would be worse than the gap it covers.
NOTIF_PROBE="$TEST_DIR/notif-probe.log"; : > "$NOTIF_PROBE"
cat > "$TEST_DIR/nofetch.mjs" <<'JSEOF'
import { appendFileSync } from "node:fs";
globalThis.fetch = async (url) => {
  try { appendFileSync(process.env.NOTIF_PROBE, String(url) + "\n"); } catch {}
  return { ok: true, json: async () => ({}), text: async () => "" };
};
JSEOF
rm -f "$TEST_DIR/home/.fleet/reaper.jsonl" "$TEST_DIR/home/.fleet/reaper-state.json"
out=$(HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" FLEET_INBOX_PORT=7777 NOTIF_PROBE="$NOTIF_PROBE" \
  node --import "file://$TEST_DIR/nofetch.mjs" "$HERE/remote/reaper.mjs" 2>&1)
has "$out" "not notifying" "a fixture naming the SHARED port is refused"
nhas "$(cat "$NOTIF_PROBE" 2>/dev/null)" "7777" "and no request was made to it"

# and a private port is still allowed, so the refusal is specific to the shared one rather than a blanket ban
: > "$NOTIF_PROBE"
rm -f "$TEST_DIR/home/.fleet/reaper.jsonl" "$TEST_DIR/home/.fleet/reaper-state.json"
out=$(HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" FLEET_INBOX_PORT="$FIXTURE_INBOX_PORT" NOTIF_PROBE="$NOTIF_PROBE" \
  node --import "file://$TEST_DIR/nofetch.mjs" "$HERE/remote/reaper.mjs" 2>&1)
has "$(cat "$NOTIF_PROBE" 2>/dev/null)" "$FIXTURE_INBOX_PORT" "a private port is still delivered to (the ban is specific, not blanket)"

echo "# --- test 35: fleet-qybl9 — a job that waited in fleet-heavy's queue is not a job that has been RUNNING ---"
# The measurement this comes from: a fast gate was queued 15:15, got the slot at 17:17, worked 14 SECONDS and
# was killed for 'running 123 min (limit 120)'. The 123 min was queue wait. fleet-heavy occupies ONE process
# for the whole wait + run (it forks the command as a child and waits), so the tree root's age is WAIT + WORK.
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# lane host
echo "   10     1   900   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# the waiter: 2h old, but only WAITING (low CPU). It forked the work as a child.
echo "  200    10  7200   0.0   20000 exedev bash /home/exedev/fleet/bin/fleet-heavy timeout -k 30 1500 bash -c bash remote/fast-gate.sh"
# the work: 14 SECONDS old and busy — this is the process whose age is the slot age
echo "  201   200    14  62.0  150000 exedev nice -n 10 bash -c bash remote/fast-gate.sh"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "0 would be killed" "35a a job that waited 2h then worked 14s is NOT killed for the wait"
nhas "$out" "KILL" "35b nothing in this tree is reaped at all"

echo "# --- test 36: fleet-qybl9 SAFETY — a job whose WORK has run past MAX_MIN is still killed ---"
# The row that makes this safe to land: the fix must not make the reaper less willing to kill. If the WORK
# process is itself older than the limit, the same rule fires — and it fires for the same reason as before.
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1  9999   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
echo "  200    10  7400   0.0   20000 exedev bash /home/exedev/fleet/bin/fleet-heavy bash remote/fast-gate.sh"
echo "  201   200  7380  20.0  150000 exedev nice -n 10 bash -c a-genuinely-runaway-workload"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "1 would be killed" "36a work that has itself run past MAX_MIN is STILL killed (the safety property)"
has "$out" "running 123 min (limit 120)" "36b and the reason quotes the WORK's age, which is the age that decided it"

echo "# --- test 37: fleet-qybl9 CONTROL — no fleet-heavy waiter means the old clock, unchanged ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1   900   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
echo "  300    10  7260  40.0  150000 exedev bash -c a-plain-old-job"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "1 would be killed" "37a without a fleet-heavy waiter an old job is still killed (nothing else changed)"
has "$out" "running 121 min (limit 120)" "37b with the root's age, exactly as before"

echo "# --- test 38: fleet-qybl9 — a tree still WAITING for the slot is left alone ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1   900   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
echo "  200    10  7400   0.0   20000 exedev bash /home/exedev/fleet/bin/fleet-heavy bash remote/fast-gate.sh"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "0 would be killed" "38a a job still waiting for the slot is not killed"

echo "# --- test 39: fleet-qybl9 PRODUCTION SHAPE — the detached gate worker is an ANCESTOR of fleet-heavy ---"
# bin/fleet-check:764 starts the worker at QUEUE time ('setsid nohup bash "$worker_script" ...') and :739 runs
# 'fleet-heavy timeout ...' inside it, so the real tree is worker(waited) -> fleet-heavy(waited) -> work.
# A fix that clocks 'everything that is not a waiter' still reads the WORKER's age and kills a job after 14s
# of work. The reviewer found this by reading bin/fleet-check and building this stub; row 35's fixture made
# fleet-heavy itself the root, which is a shape production does not have - a suite that falsifies a fixture
# proves the fixture, not the production shape.
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1   999   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
# the gate worker: started at queue time, so its age carries the whole wait
echo "  190    10  7380   0.0   30000 exedev bash /home/exedev/.fleet/checks/abc.fast.worker.sh /home/exedev/.fleet/checks/abc.fast.json /tmp/x 1500"
# the waiter: also waited, a few minutes younger
echo "  200   190  7200   0.0   20000 exedev bash /home/exedev/fleet/bin/fleet-heavy timeout -k 30 1500 bash -c bash remote/fast-gate.sh"
# the work: 14 SECONDS old and busy
echo "  201   200    14  62.0  150000 exedev nice -n 10 timeout -k 30 1500 bash -c bash remote/fast-gate.sh"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "0 would be killed" "39a the production shape (worker -> waiter -> work) is NOT killed after 14s of work"
nhas "$out" "KILL" "39b nothing in the production shape is reaped"

echo "# --- test 40: fleet-qybl9 PRODUCTION SHAPE, SAFETY — old WORK under old ancestors is still killed ---"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
echo "   10     1   999   0.0   50000 exedev node /home/exedev/fleet/sdk-host/host.mjs"
echo "  190    10  7380   0.0   30000 exedev bash /home/exedev/.fleet/checks/abc.fast.worker.sh /home/exedev/.fleet/checks/abc.fast.json /tmp/x 1500"
echo "  200   190  7200   0.0   20000 exedev bash /home/exedev/fleet/bin/fleet-heavy timeout -k 30 1500 bash -c a-genuinely-runaway-workload"
echo "  201   200  7380  20.0  150000 exedev nice -n 10 timeout -k 30 1500 bash -c a-genuinely-runaway-workload"
STUB
chmod +x "$PS_STUB"

out=$(run_reaper)
has "$out" "1 would be killed" "40a old WORK below old ancestors is STILL killed (the safety property holds in the production shape)"
has "$out" "running 123 min (limit 120)" "40b and the reason quotes the WORK's age"
echo "# --- test 20: a lane's Muse model host is NOT a job, a stranded one still is (fleet-muse) ---"
# Measured on the hub 2026-10-13 with a lane actually running on muse-msp: the host is a CHILD of the lane
# process, which is precisely how this file defines a job root, so it was listed as a job
# (`[?] 1m 5% 224MB .../muse-bin-1.4.7-R6101.1 serve`). Left there, `running 120 min (limit 120)` kills every
# muse lane's model host mid-session, and on a memory-pressured VM the ~200 MB host is a plausible "largest
# job". Both directions are asserted: it must NOT be a job under a live lane, and a host whose lane is gone
# MUST still be collected (the age rule exempts low-CPU orphans, so nothing else would ever collect it).
PROC_FIXTURE="$HOME/.fleet/test-proc"
mkdir -p "$PROC_FIXTURE/20"
ln -sf "/home/exedev/.local/bin/muse-bin-1.4.7-R6101.1" "$PROC_FIXTURE/20/exe"
export FLEET_TEST_PROC_DIR="$PROC_FIXTURE"

cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# A LIVE lane (the shape run-lane.sh produces) and the MSP model host it spawned
echo "   10     1   800   0.0   50000 exedev node /home/exedev/.local/pi/pi --mode rpc --session-id 111"
echo "   20    10   800   0.0  120000 exedev muse-bin-1.4.7-R6101.1 /home/exedev/.local/bin/muse-bin-1.4.7-R6101.1 serve --trust-workspace --disable-sandbox"
STUB
chmod +x "$PS_STUB"
out=$(run_reaper)
nhas "$out" "muse-bin" "a lane's live Muse host is not listed as a job"
has "$out" "0 would be killed" "and nothing is killed while the lane is alive"

cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# The lane was SIGKILLed: its host re-parented to init and nothing will ever speak MSP to it again
echo "   20     1   900   0.0  120000 exedev muse-bin-1.4.7-R6101.1 /home/exedev/.local/bin/muse-bin-1.4.7-R6101.1 serve --trust-workspace --disable-sandbox"
STUB
chmod +x "$PS_STUB"
out=$(run_reaper)
has "$out" "1 would be killed" "a stranded Muse host whose lane is gone IS collected (~200 MB would otherwise leak)"
has "$out" "stranded model host" "and the reason says what it is, so an operator reading reaper.jsonl is not left guessing"

cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# Same host, still owned: young, so the orphan rule must not fire early either
echo "   10     1   800   0.0   50000 exedev node /home/exedev/.local/pi/pi --mode rpc --session-id 111"
echo "   20    10   300   0.0  120000 exedev muse-bin-1.4.7-R6101.1 /home/exedev/.local/bin/muse-bin-1.4.7-R6101.1 serve --trust-workspace --disable-sandbox"
STUB
chmod +x "$PS_STUB"
out=$(run_reaper)
has "$out" "0 would be killed" "a young lane-owned host is untouched (the exclusion is not the orphan rule in disguise)"

# fleet-ecpcz: an unrelated command whose args merely mention muse-bin must NOT evade reaping
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# Unrelated 180-minute tool job whose argv contains muse-bin (e.g. bash /tmp/muse-bin-watch.sh)
echo "   10     1   800   0.0   50000 exedev node /home/exedev/.local/pi/pi --mode rpc --session-id 111"
echo "   20    10 10800   0.0   12000 exedev bash bash /tmp/muse-bin-watch.sh"
STUB
chmod +x "$PS_STUB"
out=$(run_reaper)
has "$out" "1 would be killed" "an unrelated tool job with muse-bin in args is STILL killed (fleet-ecpcz)"
has "$out" "running 180 min (limit 120)" "and the reason cites the 120-minute limit"

# fleet-ecpcz FAIL-CLOSED: if /proc/[pid]/exe cannot be read/resolved, the process is NOT exempt and is killed
rm -f "$PROC_FIXTURE/20/exe"
cat > "$PS_STUB" <<'STUB'
#!/usr/bin/env bash
# Unreadable exe (missing /proc/20/exe): even with valid muse serve args, fail-closed means it is NOT exempt
echo "   10     1   800   0.0   50000 exedev node /home/exedev/.local/pi/pi --mode rpc --session-id 111"
echo "   20    10 10800   0.0  120000 exedev muse-bin-1.4.7-R6101.1 /home/exedev/.local/bin/muse-bin-1.4.7-R6101.1 serve --trust-workspace --disable-sandbox"
STUB
chmod +x "$PS_STUB"
out=$(run_reaper)
has "$out" "1 would be killed" "an unreadable exe is NOT exempt: fail-closed reaping kills it (fleet-ecpcz)"
has "$out" "running 180 min (limit 120)" "and the reason cites the 120-minute limit"
rm -rf "$PROC_FIXTURE"
unset FLEET_TEST_PROC_DIR

echo "# --- test 21: process-count-per-worktree guard (fleet-7dwq) ---"
# The shape that hid on agents-factory 2026-10-12: 572 `tools/fast-gate.sh` processes, one new every ~7 s, the
# script re-invoking itself. Every process idle-waits (0% CPU), every child is young, RSS stays small - so the
# CPU, age and memory rules cannot fire, and the first resource to run out is the process table. Each
# generation here is DETACHED (ppid 1), which is exactly the case a per-job tree count would miss: it sees 105
# jobs of one process each. The count is keyed by the WORKTREE for that reason.
WT="$TEST_DIR/worktrees/wt-demo"
PROC_FIXTURE="$TEST_DIR/proc-wq"
export FLEET_TEST_PROC_DIR="$PROC_FIXTURE"
wt_stub() { # <count> [argv prefix] - count NON-browser processes, all in $WT, all detached (ppid 1)
  local n=$1 prefix=${2:-} i pid
  mkdir -p "$WT" "$PROC_FIXTURE"
  {
    echo '#!/usr/bin/env bash'
    echo 'echo "   10     1   800   0.0   50000 exedev bash /bin/bash"'
    for ((i = 0; i < n; i++)); do
      pid=$((1000 + i))
      mkdir -p "$PROC_FIXTURE/$pid"; ln -sfn "$WT" "$PROC_FIXTURE/$pid/cwd"
      echo "echo \"  $pid     1    10   0.0    1200 exedev bash ${prefix}tools/fast-gate.sh\""
    done
  } > "$PS_STUB"
  chmod +x "$PS_STUB"
}
browser_stub() { # <count> - a legitimate sharded browser gate: all in $WT, all Chrome
  local n=$1 i pid
  mkdir -p "$WT" "$PROC_FIXTURE"
  {
    echo '#!/usr/bin/env bash'
    for ((i = 0; i < n; i++)); do
      pid=$((2000 + i))
      mkdir -p "$PROC_FIXTURE/$pid"; ln -sfn "$WT" "$PROC_FIXTURE/$pid/cwd"
      echo "echo \"  $pid     1    10   1.0   30000 exedev chrome /usr/bin/google-chrome --headless --user-data-dir=/tmp/c$pid\""
    done
  } > "$PS_STUB"
  chmod +x "$PS_STUB"
}
seed_procs() { # <since-ms> - pre-seed the worktree streak, as a previous reaper run would have left it
  jq -nc --arg wt "$WT" --argjson s "$1" '{pressure:0,procs:{($wt):{since:$s,count:105}}}' > "$TEST_DIR/home/.fleet/reaper-state.json"
}
rm -f "$TEST_DIR/home/.fleet/reaper-state.json"
wt_stub 105
out=$(run_reaper)
has "$out" "WARN 105 live processes in $WT" "21a a worktree over the process limit is logged loudly on FIRST sight"
has "$out" "0 would be killed" "21b and nothing is killed on first sight (a transient burst is not a victim)"
has "$(cat "$TEST_DIR/home/.fleet/reaper-state.json")" "$WT" "21c the streak is recorded so the next run can decide"

seed_procs "$(( $(date +%s) * 1000 - 3 * 60000 ))"
rm -f "$TEST_DIR/home/.fleet/reaper.jsonl"
out=$(run_reaper)
has "$out" "1 would be killed" "21d sustained above the limit, the worktree is killed as ONE victim"
has "$out" "105 live processes in one worktree (limit 100)" "21e and the reason quotes the count and the limit"
has "$out" "unbounded fork/recursion loop" "21f and says what the shape is, for whoever reads reaper.jsonl"
has "$(cat "$TEST_DIR/home/.fleet/reaper.jsonl")" '"pids":105' "21g the ONE victim carries all 105 pids, not 105 one-process jobs each paying a kill wait"

wt_stub 99
seed_procs "$(( $(date +%s) * 1000 - 3 * 60000 ))"
out=$(run_reaper)
has "$out" "0 would be killed" "21h a worktree UNDER the limit is untouched even with a stale streak"
nhas "$out" "live processes in" "21i and it does not even warn"

# A legitimate sharded browser gate (fleet-1ojy.1: 4 workers) holds ~100 Chrome processes in one worktree.
# Counting them would kill the speed work this guard exists to protect.
browser_stub 150
seed_procs "$(( $(date +%s) * 1000 - 3 * 60000 ))"
out=$(run_reaper)
has "$out" "0 would be killed" "21j 150 browser processes are NOT counted (a sharded browser gate must survive)"
nhas "$out" "live processes in one worktree" "21k and no fork-loop reason is claimed for them"

# A loop that re-invokes itself re-arms timeout on every generation, so a declared bound is not a reason to
# spare it - the count rule is deliberately NOT suppressed by j.boundMin (or by the fleet-heavy queue wait).
wt_stub 105 "timeout -k 30 1500 "
seed_procs "$(( $(date +%s) * 1000 - 3 * 60000 ))"
out=$(run_reaper)
has "$out" "1 would be killed" "21l a declared timeout bound does not hide a growing recursion loop"

# Parity with every other kill: a group already killed that could not be reaped is not re-alerted every run.
wt_stub 105
python3 - "$WT" <<'PY' > "$TEST_DIR/home/.fleet/reaper-state.json"
import json, sys
wt = sys.argv[1]
unreaped = {str(1000 + i): {"firstKilledAt": 1700000000000, "age": 10} for i in range(105)}
print(json.dumps({"pressure": 0, "procs": {wt: {"since": 1700000000000, "count": 105}}, "unreaped": unreaped}))
PY
out=$(run_reaper)
has "$out" "0 would be killed" "21m a group already killed and unreapable is not re-alerted every run"

# fleet-br2tv: `ps` prints the WHOLE command line in args INCLUDING argv[0], so a fallback that captured the
# command prefix made `bash /wt/x.sh` and `python3 /wt/x.py` two keys of 55 processes each - a mixed-interpreter
# fork loop walked straight through a limit of 100, and the state key and the log named a worktree that was not
# one. Both directions are pinned: the MIXED case IS one victim, and the HOMOGENEOUS case still is.
mkdir -p "$TEST_DIR/elsewhere"
argv_stub() { # <start pid> <count> <comm and argv[0]> <file under $WT>
  local start=$1 n=$2 cmd=$3 file=$4 i pid
  mkdir -p "$WT" "$PROC_FIXTURE" "$TEST_DIR/elsewhere"
  for ((i = 0; i < n; i++)); do
    pid=$((start + i))
    mkdir -p "$PROC_FIXTURE/$pid"; ln -sfn "$TEST_DIR/elsewhere" "$PROC_FIXTURE/$pid/cwd"
    echo "echo \"  $pid     1    10   0.0    1200 exedev $cmd $cmd $WT/$file\""
  done
}
seed_wt() { # <since-ms> <count> - the FIXED key is the worktree root, never a command prefix
  jq -nc --arg wt "$WT" --argjson s "$1" --argjson c "$2" '{pressure:0,procs:{($wt):{since:$s,count:$c}}}' > "$TEST_DIR/home/.fleet/reaper-state.json"
}
{ echo '#!/usr/bin/env bash'; argv_stub 3000 55 bash tools/gate.sh; argv_stub 3055 55 python3 tools/gate.py; } > "$PS_STUB"
chmod +x "$PS_STUB"
rm -f "$TEST_DIR/home/.fleet/reaper.jsonl"
seed_wt "$(( $(date +%s) * 1000 - 3 * 60000 ))" 55
out=$(run_reaper)
has "$out" "1 would be killed" "21n a MIXED-interpreter loop (55 bash + 55 python3) is ONE victim, not two sub-limit groups"
has "$out" "110 live processes in one worktree (limit 100)" "21o and the reason counts all 110"
has "$(cat "$TEST_DIR/home/.fleet/reaper.jsonl")" '"pids":110' "21p and the record's pids covers every process in the worktree"
nhas "$(jq -r '.procs | keys | join(",")' "$TEST_DIR/home/.fleet/reaper-state.json")" "bash " "21q the state key is the worktree root, never the command prefix that argv carried"
[ "$(jq -r '.procs | keys | join(",")' "$TEST_DIR/home/.fleet/reaper-state.json")" = "$WT" ] \
  && ok "21r and the worktree root is the ONLY key (no per-interpreter split)" \
  || bad "21r expected the single key $WT" "got: $(jq -r '.procs | keys | join(",")' "$TEST_DIR/home/.fleet/reaper-state.json")"

rm -f "$TEST_DIR/home/.fleet/reaper-state.json"   # first sighting: the WARN must name the real worktree
out=$(run_reaper)
has "$out" "WARN 110 live processes in $WT (limit" "21s the first-sighting WARN names the worktree root, not the argv prefix"

{ echo '#!/usr/bin/env bash'; argv_stub 4000 105 bash tools/gate.sh; } > "$PS_STUB"
chmod +x "$PS_STUB"
seed_wt "$(( $(date +%s) * 1000 - 3 * 60000 ))" 105
out=$(run_reaper)
has "$out" "1 would be killed" "21t the HOMOGENEOUS argv-only shape still kills (the fix is not a loosening)"
has "$out" "105 live processes in one worktree (limit 100)" "21u and it still counts every process"

rm -rf "$WT" "$PROC_FIXTURE"
unset FLEET_TEST_PROC_DIR

printf '1..%d\n' "$((PASS + FAIL))"   # fleet-ty5m: derive the plan; a hard-coded one is a measurement with a shelf life
echo "# --- summary ---"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

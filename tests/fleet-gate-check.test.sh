#!/usr/bin/env bash
# tests/fleet-gate-check.test.sh — regression tests for bin/fleet-gate and bin/fleet-check:
# preemption survival, bounded retry, SIGTERM trapping, grandchild cleanup on timeout,
# clean stop during dependency setup, and clean reporting without stranded state.
#
# Supports GATE_OVERRIDE, CHECK_OVERRIDE, HEAVY_OVERRIDE.
#
# Self-contained: fake HOME, isolated FLEET_HEAVY_DIR, stub curl logging to $CURL_LOG.
#
#   bash tests/fleet-gate-check.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
GATE="${GATE_OVERRIDE:-$HERE/bin/fleet-gate}"
CHECK="${CHECK_OVERRIDE:-$HERE/bin/fleet-check}"
HEAVY="${HEAVY_OVERRIDE:-$HERE/bin/fleet-heavy}"

PASS=0; FAIL=0
FAILED_TESTS=()
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }

ORIG_HOME="${HOME:-}"
ORIG_CONF=""
# fleet-5h8w: these $ORIG_HOME reads are the PROTECTION, not the hazard - they snapshot the host's real
# config so it can be verified unchanged and restored. Do NOT sweep them into $CHECK_CONF: read-only
# access to the host path is what makes the rest of the suite safe. The hazard was always the WRITES.
if [ -n "$ORIG_HOME" ] && [ -f "$ORIG_HOME/.fleet/check.conf" ]; then
  ORIG_CONF=$(cat "$ORIG_HOME/.fleet/check.conf")
fi

# fleet-2o7hq: the EXIT trap used to DELETE the fixture root on every green run, so the evidence that explains an
# unhealthy inner run - a worker record reading UNKNOWN, a log with no output after the start marker - was destroyed
# by the run that produced it. That is an instrument weaker than the run it judges, and it makes a red
# irreproducible. Retention is now OUTCOME-INDEPENDENT: the root is kept for EVERY run and its path is printed,
# while disk is bounded by COUNT and AGE, which is what the deletion was actually for. Measured before this change,
# with the suite's own trap and tail: FAIL=0 deleted the root, FAIL=1 kept it.
# The trap may only name things that exist in this preamble: section 15b extracts this text and runs it under
# set -euo pipefail (fleet-qjti), so the prune lives here rather than in the cleanup section.
GATE_CHECK_KEEP="${GATE_CHECK_KEEP:-10}"              # newest N fixture roots to keep
GATE_CHECK_KEEP_HOURS="${GATE_CHECK_KEEP_HOURS:-48}"  # ...and nothing older than this
prune_gate_check_roots() {
  local base="${FLEET_GATE_ROOT_BASE:-${TMPDIR:-/tmp}}" d
  for d in "$base"/fleet-gate-check-*; do
    [ -d "$d" ] || continue
    [ "$d" = "$ROOT" ] && continue
    find "$d" -maxdepth 0 -mmin +$((GATE_CHECK_KEEP_HOURS * 60)) -exec rm -rf {} + 2>/dev/null || true
  done
  ls -1dt "$base"/fleet-gate-check-* 2>/dev/null | tail -n +$((GATE_CHECK_KEEP + 1)) | while IFS= read -r d; do
    [ "$d" = "$ROOT" ] && continue
    rm -rf "$d" 2>/dev/null || true
  done
  return 0
}
ROOT=$(mktemp -d "${FLEET_GATE_ROOT_BASE:-${TMPDIR:-/tmp}}/fleet-gate-check-XXXXXX"); trap 'prune_gate_check_roots' EXIT
unset FLEET_REPO_DIR FLEET_HEAVY_HELD FLEET_HEAVY_PRIORITY FLEET_CHECK_CONF
export HOME="$ROOT/home"
# fleet-5h8w: the suite writes a gate config in many places. It used to write "$HOME/.fleet/check.conf",
# which is safe only while the export above holds - a runner that EXTRACTS a section inherits the real
# HOME and clobbers the VM's config (the 03:34 false-green generator). Every write now goes to a path
# THIS RUN OWNS, and fleet-check is told to read the same one via FLEET_CHECK_CONF, so the path is no
# longer $HOME-derived and cannot be reached from a clone or an extracted section by accident.
CHECK_CONF="$ROOT/check.conf"
export FLEET_CHECK_CONF="$CHECK_CONF"
mkdir -p "$HOME/.fleet/checks" "$HOME/bin" "$ROOT/fleet-heavy"
LANE_TAG="test-lane-$$"
export FLEET_LANE="$LANE_TAG" FLEET_INBOX_PORT=9999
export FLEET_HEAVY_DIR="$ROOT/fleet-heavy"

# fleet-y2wd: ONE way to name a queue. FLEET_HEAVY_DIR selects WHICH QUEUE a process
# joins, not merely a directory - a holder in one dir and a wait in another are two
# independent queues, so a test that holds a slot and asserts something waited can
# silently stop testing contention. Three lanes got that wrong in one night: a test
# that isolated HOME but not this, a load harness that could not prove its own load,
# and section 19 pinning only the inner side. Every site resolves through heavy_dir(),
# which RECORDS what it handed out so the preamble can assert afterwards that nothing
# bypassed it. A helper nobody is required to use is a green that means "the sites I
# remembered are fine".
HEAVY_DIRS_USED=""
heavy_dir() { # heavy_dir [suffix] -> the queue dir, created and recorded
  _hd="$ROOT/fleet-heavy"
  [ -n "${1:-}" ] && _hd="$ROOT/fleet-heavy-$1"
  mkdir -p "$_hd"
  HEAVY_DIRS_USED="$HEAVY_DIRS_USED $_hd"
  printf '%s' "$_hd"
}
# A per-run lane tag (fleet-zo29). fleet-gate/check name their /tmp files after FLEET_LANE and
# the gate name, so a fixed "test-lane" makes two concurrent copies of THIS suite share the same
# pid/exit/log paths and fail each other on tests 1-3 and 7. Deriving the tag from $$ makes every
# run's files its own, which is what lets the merger's gate and an implementer's gate coexist.
export CURL_LOG="$ROOT/curl.log"

# stub curl that logs all POST requests
cat > "$HOME/bin/curl" <<'STUB'
#!/usr/bin/env bash
if [ -n "$CURL_FAIL" ]; then
  exit 7
fi
if [ -n "$CURL_PROBE_REC" ] && [ -f "$CURL_PROBE_REC" ]; then
  jq '{state: .state, has_done: (.done != null)}' "$CURL_PROBE_REC" > "$CURL_PROBE_OUT" 2>/dev/null || true
  if [ -n "$CURL_SIGNAL_WORKER" ]; then
    wpid=$(jq -r '.pid // empty' "$CURL_PROBE_REC" 2>/dev/null)
    [ -n "$wpid" ] && kill -TERM "$wpid" 2>/dev/null || true
  fi
fi
for arg in "$@"; do
  if [ "$arg" = "--data-binary" ]; then
    shift
    echo "$1" >> "$CURL_LOG"
    exit 0
  fi
  shift
done
STUB

# default stub fleet-deps (fast exit 0)
cat > "$HOME/bin/fleet-deps" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB

chmod +x "$HOME/bin/curl" "$HOME/bin/fleet-deps"
export PATH="$HOME/bin:$HERE/bin:$PATH"

# A gate still QUEUED when this suite exits would wait FOREVER: the EXIT trap deletes the slot directory it
# is queued in, so it can never acquire the slot it waits for. Five such processes were found alive on the hub,
# aged 2h44m-3h26m, one leaked per failed run (fleet-qjti). Every record in this fixture HOME names the
# wrapper's pid, and fleet-check setsids the wrapper, so that pid is its own process group.
# Deliberately NOT part of the EXIT trap: section 15b extracts the preamble by text and executes it under
# set -euo pipefail, so anything the trap names must exist inside that extracted preamble (fleet-qjti).
# fleet-4nm4: A NEGATIVE PID IS A PROCESS GROUP, SO A SENTINEL PID IS NOT AN IDENTITY. The loop below
# signals `-$p`, and POSIX defines 1 as "every process the caller may signal" and 0 as the caller's own
# group - while the guard it used allowed 1 through. Section 21 plants a fixture record with `pid:1`, so the
# end-of-suite cleanup call issued `kill -TERM -1`: as the suite's unprivileged user that is EVERY process
# that user owns - on the hub, sdk-host (and with it every lane), shelley, inbox, dashboard, vmui, canonical,
# and the gate worker running this very suite. It killed the suite that ran it, which is why every green gate
# run on 2026-10-13 died between `N passed, 0 failed` and fast-gate.sh's own summary line, and why the wave
# looked external. Proven from the kernel, not inferred: auditd key=sigterm, serial 59641 at 13:41:46.630Z,
# syscall=kill a0=ffffffff a1=f, proctitle "bash tests/fleet-gate-check.test.sh".
# A record's `pid` is DATA read out of a file we did not write, so it is never an identity we hold: never
# signal a value below 2, and never our own group.
SELF_PG=$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')

kill_group_safe() {  # kill_group_safe <pgid> [signal] - refuse sentinels, non-digits, our own group
  local pg=${1:-} sig=${2:-TERM}
  case "$pg" in ''|*[!0-9]*) return 0;; esac
  [ "$pg" -gt 1 ] || return 0
  [ -z "$SELF_PG" ] || [ "$pg" != "$SELF_PG" ] || return 0
  kill -"$sig" -"$pg" 2>/dev/null || true
}

cleanup_nested_gates() {
  local r p
  for r in "$HOME"/.fleet/checks/*.json; do
    [ -f "$r" ] || continue
    p=$(jq -r '.pid // empty' "$r" 2>/dev/null || true)
    kill_group_safe "$p"
  done
  return 0
}

gate()  { bash "$GATE" "$@"; }
# The suite exercises the FULL gate, which only the merger may run (fleet-1ojy.5), so the harness keeps the
# merger's LANE for identity: the records this suite writes stay attributed to the merger and the
# notification assertion (20c2) reads the same variable it always has.
#
# fleet-92h7: and it must NOT inherit the merger's PREEMPTION RIGHTS. bin/fleet-heavy used to give a merger
# ticket front-of-queue and stop the holder's whole process group for it, so an inner gate that kept the
# priority SIGTERMed whatever held the slot - this suite's own fixtures, its parent fleet-check, and
# (measured, fleet-qjti) the OUTER gate itself, which once died as a 143 that read as a hang.
# FLEET_HEAVY_PRIORITY=0 makes the ticket non-priority, so the inner gate queues like any other job.
#
# fleet-j7af: and it must not queue behind the slot its own PARENT holds either. The suite runs under a
# fleet-heavy slot, so an inner check sharing the parent's queue waits for the parent to finish - and with
# the merger's never-wait policy it was preempted instead. Observed on the merger's full gate for fleet-jkg0
# (tree 8e19a08b): fleet-heavy PREEMPTED this suite's own child, and the preserved slot state had
# .ticket.next = 98 with tickets/ EMPTY - the suite queued its children en masse and lost every one, so
# 14a/14b/14h/19i failed as 'timeout waiting for curl notification' and a full gate could not go green.
# The dir IS the queue (bin/fleet-heavy:13), so each inner call gets a dir under $ROOT and the EXIT trap
# above still cleans it. Deliberately NOT a retry and NOT a raised bound: a green from a retry loop is not
# a verdict.
#
# BOTH PROPERTIES TOGETHER ARE THE POINT: the inner gate has its OWN queue (j7af) and is NOT a priority
# ticket (92h7). Either alone leaves a real failure mode - a shared queue waits for the parent; a priority
# ticket kills whatever holds the slot.
check() { mkdir -p "$ROOT/inner-heavy"; FLEET_HEAVY_DIR="$ROOT/inner-heavy" FLEET_HEAVY_PRIORITY=0 FLEET_LANE="$CHECK_FORCED_LANE" bash "$CHECK" "$@"; }
CHECK_FORCED_LANE="${CHECK_FORCED_LANE:-merger}"
heavy() { bash "$HEAVY" "$@"; }
# fleet-7x57j: A PREEMPTION FIXTURE MUST FIRE AT A JOB THAT HOLDS THE SLOT, AND "THE WRAPPER EXISTS" IS NOT
# THAT. `FLEET_HEAVY_PRIORITY=1 heavy true` displaces whatever holds the slot in ITS queue, so a fixture that
# fires while its own wrapper is still QUEUED displaces NOTHING, and the preemption path is never exercised -
# which is exactly what 5d's own message reports ("only one 'gate started' marker"). It is intermittent and
# load-dependent because the gap between "wrapper started" and "job took the slot" is milliseconds on a free
# box and seconds on a loaded one: the union gate is the loaded case. A pid read out of a check RECORD is not
# the registration either - the record is written before the heavy job takes the slot - so the thing to wait on
# is the slot label itself, and it must name a LIVE process (a killed job leaves its label behind, and a stale
# file with a matching label would otherwise satisfy the wait instantly).
wait_heavy_slot() { # wait_heavy_slot <queue-dir> <label-substring> [bound-s] -> 0 when that job holds the slot
  local dir=$1 want=$2 bound=${3:-20} deadline hp rest
  deadline=$((SECONDS + bound))
  while [ $SECONDS -lt $deadline ]; do
    if [ -s "$dir/slot1.who" ]; then
      { IFS=' ' read -r hp rest < "$dir/slot1.who"; } 2>/dev/null || true
      if [ -n "${hp:-}" ] && kill -0 "$hp" 2>/dev/null && grep -qF -- "$want" <<<"${rest:-}"; then
        return 0
      fi
    fi
    sleep 0.1
  done
  return 1
}
wait_check() {
  local rec=$1
  local timeout=${2:-}
  if [ -z "$timeout" ]; then
    local real_load1 real_loadi
    real_load1=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || printf '0')
    real_loadi=${real_load1%%.*}
    case ${real_loadi:-} in ''|*[!0-9]*) real_loadi=0 ;; esac
    timeout=$(( 60 * (1 + real_loadi) ))
    [ "$timeout" -gt 180 ] && timeout=180
  fi
  local deadline=$((SECONDS + timeout))
  while [ $SECONDS -lt $deadline ]; do
    if [ -s "$rec" ]; then
      local notif_val
      notif_val=$(jq -r '.notified // empty' "$rec" 2>/dev/null || true)
      if [ -n "$notif_val" ]; then
        return 0
      fi
      local done_val
      done_val=$(jq -r '.done // empty' "$rec" 2>/dev/null || true)
      if [ -n "$done_val" ]; then
        local wpid
        wpid=$(jq -r '.pid // empty' "$rec" 2>/dev/null || true)
        if [ -n "$wpid" ] && ! kill -0 "$wpid" 2>/dev/null; then
          return 0
        fi
      fi
    fi
    sleep 0.1
  done
  bad "timeout waiting for check record: $rec" ""
  return 1
}

# A notification wait must not be a WALL-CLOCK GUESS on a saturated host (fleet-txtu). The old default was
# 15s, and the full gate can saturate a 2-vCPU host for minutes - the ledger is that the wait expired, and
# because every dependent assertion reads the same $CURL_LOG, ONE expiry cascaded into six more reds that look
# exactly like a real regression, in a run that is also CACHED BY TREE as the verdict for that content.
# WHAT THE SOURCE ACTUALLY SAYS, corrected after review (a first version of this comment was WRONG and the
# reviewer caught it): .pid in the record is the WORKER's pid - it is written by the foreground check at
# bin/fleet-check:~423, OUTSIDE the worker body, from $! of `setsid nohup bash -c '...' &`; the heavy job's pid
# is job_pid, which is never recorded. So on the SUCCESS path, wait_check returning (.done set AND the worker
# gone) means the worker has already run its curl POST before exiting, and the notification is NOT still in
# flight. The expiring 15s window therefore happens when wait_check itself gives up on its own bound and the
# caller FALLS THROUGH into wait_curl with a stalled worker - and the damage is the cascade, not the constant.
# What has NOT been established (so it is not asserted here) is which of load-driven slowness or a record that
# already looked done when wait_check ran is responsible for a given expiry; both are consistent with the
# observed log, which reported the curl timeouts and the six dependants and no check-record timeout.
# So the bound now SCALES WITH THE HOST'S LOAD (the gate is the load), an explicit bound is still honoured
# exactly (section 16 depends on that), and an expiry REPORTS what it waited and under what load, so a timing
# artefact is legible as one instead of being indistinguishable from a real break.
WAIT_CURL_BASE=${WAIT_CURL_BASE:-30}
# 60 rather than 120: section 14 makes ~34 default waits, so a genuinely broken notification path would spend
# up to 34 x the cap before the suite could even print a summary - and the gate bound is 900s, so 120 would let
# a broken run be KILLED (no verdict, no summary) instead of failing visibly (review P2).
WAIT_CURL_CAP=${WAIT_CURL_CAP:-60}
WAIT_CURL_FAILED=${WAIT_CURL_FAILED:-0}
# THE SUITE MUST NOT READ THE MACHINE IT RUNS ON (fleet-txtu, found by coord 2026-10-11): wait_curl scales its
# bound by the HOST'S LOAD unless this seam pins it, and only 2 of the file's 57 calls pinned it - so every case
# that is not ABOUT scaling inherited whatever the box was doing, the suite's timing changed with the box, and
# the assertions about exact bounds and reported load went red at load 5.75 on a tree that had passed at load 1.
# The default is now 0, which makes the bound exactly the base for every case that does not say otherwise, and
# the two cases that ARE about the scaling override it inline (16i at load 0, 16j at load 3, which 16k asserts on)
# so the scaling path is still exercised - deliberately, in the place that names it, rather than accidentally by
# whichever machine is running the suite.
WAIT_CURL_LOAD1=${WAIT_CURL_LOAD1:-0}
# THE SUITE'S READER MUST NOT EAT ITS PARENT'S MAIL (fleet-j7af investigation, imp-mainfix 2026-10-12).
# A landing gate runs this suite UNDER `fleet-check`, so the PARENT's own [check] notification arrives in the
# same inbox the suite waits on. wait_curl matched the FIRST line containing a bare substring, so section 14
# consumed the parent's notification instead of its own - nine red assertions in the merger's gate while the
# same suite and the same tree were green when run under fleet-gate alone, with no parent to collide with.
# THE FIX IS NOT IN bin/fleet-check: the notification already carries the identity that distinguishes it - its
# job id names the tree the check was for. The CONSUMER was wrong, so the consumer matches.
# WAIT_CURL_SUBJECT, when set, is an additional required substring, so a caller that knows which check it is
# waiting on can refuse a notification for anything else. It defaults to EMPTY, which makes every existing call
# site behave exactly as before: this narrows a reader that was too permissive, it does not change the protocol.
_wait_curl_matches() {
  local pattern=$1 log=$2
  [ -s "$log" ] || return 1
  if [ -n "${WAIT_CURL_SUBJECT:-}" ]; then
    grep -qiF -- "$WAIT_CURL_SUBJECT" <<<"$(grep -iF "$pattern" "$log" 2>/dev/null)" || return 1
    return 0
  fi
  grep -qiF "$pattern" "$log" 2>/dev/null
}

wait_curl() {
  local pattern=$1
  local explicit=${2:-}
  local log="${3:-${CURL_LOG:-$ROOT/curl.log}}"
  local timeout load1=""
  if [ -n "$explicit" ]; then
    timeout=$explicit
  elif [ "$log" != "$ROOT/empty.log" ]; then
    # REAL-INBOX WAITS (fleet-patg): when waiting for real notifications from background checks
    # and inbox delivery, latency scales with host load (especially when heavy jobs run concurrently).
    # Scale by real loadavg and allow up to WAIT_CURL_REAL_CAP (default 180s) so a loaded box delays
    # the check rather than failing with a false red.
    local real_load1 real_loadi
    real_load1=${WAIT_CURL_REAL_LOAD1:-$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || printf '0')}
    real_loadi=${real_load1%%.*}
    case ${real_loadi:-} in ''|*[!0-9]*) real_loadi=0 ;; esac
    local real_base=${WAIT_CURL_REAL_BASE:-45}
    local real_cap=${WAIT_CURL_REAL_CAP:-180}
    timeout=$(( real_base * (1 + real_loadi) ))
    [ "$timeout" -gt "$real_cap" ] && timeout=$real_cap
    load1=$real_load1
  else
    local loadi
    # WAIT_CURL_LOAD1 is a test seam: the reviewer of the first version pointed out that 16i could not actually
    # prove load scaling, because overriding base+cap made the assertion pass even if the scaling never ran.
    load1=${WAIT_CURL_LOAD1:-0}
    loadi=${load1%%.*}
    case ${loadi:-} in ''|*[!0-9]*) loadi=0 ;; esac
    timeout=$(( WAIT_CURL_BASE * (1 + loadi) ))
    [ "$timeout" -gt "$WAIT_CURL_CAP" ] && timeout=$WAIT_CURL_CAP
  fi
  # FAST-FAIL after the first expiry for THIS LOG (fleet-txtu, found by coord 2026-10-11 - SCOPE FIX). Once the
  # notification path has failed once, waiting the full bound ~34 more times buys nothing and can exhaust the
  # caller's bound, turning a visible failure into a killed run with no summary. The failure is still reported per
  # group - it just stops paying the clock.
  # THE SCOPE WAS THE DEFECT. The flag was global, so ONE expiry anywhere in the file made EVERY later wait return
  # through this branch WITHOUT MEASURING - printing "failing fast" instead of the "waited Xs of a Ys bound" line
  # that section 16's assertions are about. An expiry in section 14 (real inbox) therefore converted 16g/16i/16j/
  # 16k into false failures reported under those names, at any load and whatever the seams said - the same shape as
  # 260l: a result depending on something other than the fact it represents. The flag is now keyed to the LOG being
  # waited on: the real notification log still fast-fails its dependants (the cascade protection is intact), and a
  # wait against a fixture log measures exactly as it always did.
  # LOOK BEFORE YOU SKIP (rev-txtu, 2026-10-11, MEASURED): a later wait on the SAME log for a pattern that HAS
  # arrived must SUCCEED even after an earlier expiry, and the log-keyed fast-fail alone still called that a
  # failure without measuring - one real expiry then produced false reds for its own already-satisfied groups,
  # which is the shape section 14's remaining groups have. The check is cheap and it is the only thing that
  # distinguishes "the notification never came" from "the notification came and an EARLIER wait timed out".
  if [ -s "$log" ] && _wait_curl_matches "$pattern" "$log"; then
    return 0
  fi
  if [ "$WAIT_CURL_FAILED" = 1 ] && [ "${WAIT_CURL_FAILED_LOG:-}" = "$log" ]; then
    bad "timeout waiting for curl notification: $pattern (notification path already failed earlier in this run: failing fast, dependent assertions skipped)" ""
    return 1
  fi
  local start=$SECONDS deadline=$((SECONDS + timeout))
  while [ $SECONDS -lt $deadline ]; do
    if [ -s "$log" ]; then
      if _wait_curl_matches "$pattern" "$log"; then
        return 0
      fi
    fi
    sleep 0.1
  done
  WAIT_CURL_FAILED=1
  WAIT_CURL_FAILED_LOG=$log
  # ONE failure, and it SAYS that the dependants were skipped: the wrapped groups in section 14 skip them, so
  # a reader is not left guessing whether 14d..14h passed or never ran (fleet-txtu option (c)).
  bad "timeout waiting for curl notification: $pattern (dependent assertions skipped: this is ONE failure, not one per assertion)" ""
  printf '       waited %ss of a %ss bound (load %s) for %s; %s\n' \
    "$((SECONDS-start))" "$timeout" "${load1:-?}" \
    "$pattern" "$( [ -s "$log" ] && printf 'last line in the log: %s' "$(tail -1 "$log" | cut -c1-120)" || printf 'the log was never written' )"
  return 1
}


# Test 1: fleet-gate normal completion
echo "1. fleet-gate runs to normal completion"
rm -f "$CURL_LOG" /tmp/$LANE_TAG-normal.*
gate normal -t 30 -- echo "normal output"
sleep 0.5
wpid=$(cat /tmp/$LANE_TAG-normal.pid)
for i in $(seq 1 30); do ps -p "$wpid" >/dev/null 2>&1 || break; sleep 0.2; done
[ -f /tmp/$LANE_TAG-normal.exit ] && ok "1a exit file written" || bad "1a exit file missing" ""
[ "$(cat /tmp/$LANE_TAG-normal.exit 2>/dev/null)" = "0" ] && ok "1b exit code is 0" || bad "1b exit code not 0" ""
has "$(cat "$CURL_LOG" 2>/dev/null)" "[gate] 'normal' finished: exit 0" "1c inbox notification sent"
rm -f /tmp/$LANE_TAG-normal.*

# Test 2: fleet-gate survives preemption and retries
echo "2. fleet-gate survives preemption and retries"
rm -f "$CURL_LOG" /tmp/$LANE_TAG-preempt.*
gate preempt -t 30 -- sleep 4
# fleet-7x57j: the trigger fires only once the wrapper's heavy job HOLDS the slot. Firing on a fixed sleep is
# what made this red intermittently under a gate and green standalone on the same tree.
wait_heavy_slot "$FLEET_HEAVY_DIR" "$LANE_TAG" 20 || bad "2-pre the wrapper's job never took the slot before the trigger" "slot1.who: $(cat "$FLEET_HEAVY_DIR/slot1.who" 2>/dev/null)"
wpid=$(cat /tmp/$LANE_TAG-preempt.pid)
FLEET_HEAVY_PRIORITY=1 FLEET_LANE="test-merger-$$" heavy true
ps -p "$wpid" >/dev/null 2>&1 && ok "2a wrapper survived preemption" || bad "2a wrapper died on preemption" ""
for i in $(seq 1 40); do ps -p "$wpid" >/dev/null 2>&1 || break; sleep 0.3; done
[ -f /tmp/$LANE_TAG-preempt.exit ] && ok "2b exit file written after retry" || bad "2b exit file missing" ""
has "$(cat /tmp/$LANE_TAG-preempt.log 2>/dev/null)" "requeueing preempt (attempt 2)" "2c retry logged"
has "$(cat "$CURL_LOG" 2>/dev/null)" "preempted by a priority job" "2d preemption note in notification"
rm -f /tmp/$LANE_TAG-preempt.*

# Test 3: fleet-gate traps SIGTERM
echo "3. fleet-gate traps SIGTERM and records exit 143"
rm -f "$CURL_LOG" /tmp/$LANE_TAG-term.*
gate term -t 30 -- sleep 30
sleep 0.5
wpid=$(cat /tmp/$LANE_TAG-term.pid)
kill -TERM "$wpid"
sleep 0.5
ps -p "$wpid" >/dev/null 2>&1 && bad "3a wrapper did not terminate on SIGTERM" "" || ok "3a wrapper terminated cleanly"
[ -f /tmp/$LANE_TAG-term.exit ] && ok "3b exit file written on SIGTERM" || bad "3b exit file missing" ""
[ "$(cat /tmp/$LANE_TAG-term.exit 2>/dev/null)" = "143" ] && ok "3c exit code is 143" || bad "3c exit code not 143" ""
has "$(cat "$CURL_LOG" 2>/dev/null)" "exit 143" "3d inbox notification sent with exit 143"
rm -f /tmp/$LANE_TAG-term.*

# Test 4: fleet-check runs to normal PASS
echo "4. fleet-check runs to normal PASS"
rm -f "$CURL_LOG"
TEST_REPO="$ROOT/test-repo"; mkdir -p "$TEST_REPO"
( cd "$TEST_REPO" && git init -q . && echo "test4" > a.txt && git add a.txt \
  && git -c user.email=t@t -c user.name=t commit -q -m "test4" )
tree=$(git -C "$TEST_REPO" rev-parse 'HEAD^{tree}')
rec="$HOME/.fleet/checks/$tree.json"
echo 'CHECK_CMD="echo test ok"; CHECK_TIMEOUT=30' > "$CHECK_CONF"

( cd "$TEST_REPO" && check )
sleep 0.5
wpid=$(jq -r '.pid // empty' "$rec" 2>/dev/null)
for i in $(seq 1 40); do ps -p "$wpid" >/dev/null 2>&1 || break; sleep 0.2; done
[ -f "$rec" ] && ok "4a check record exists" || bad "4a check record missing" ""
[ "$(jq -r .state "$rec" 2>/dev/null)" = "PASS" ] && ok "4b check state is PASS" || bad "4b check state not PASS" ""
has "$(cat "$CURL_LOG" 2>/dev/null)" "[check] full gate for" "4c inbox notification sent to waiters"

# Test 5: fleet-check survives preemption and retries
echo "5. fleet-check survives preemption and retries"
rm -f "$CURL_LOG"
( cd "$TEST_REPO" && echo "test5" >> a.txt && git commit -q -am "test5" )
tree=$(git -C "$TEST_REPO" rev-parse 'HEAD^{tree}')
rec="$HOME/.fleet/checks/$tree.fast.json"
echo 'CHECK_FAST_CMD="echo gate-ran; sleep 4"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$TEST_REPO" && FLEET_LANE=test-lane bash "$CHECK" --fast )
sleep 0.5
# fleet-7x57j: same precondition as test 2, and here it bit hardest - the wait used to be for the RECORD's pid,
# which fleet-check writes BEFORE the worker takes the slot, so under load the trigger displaced nothing and 5d
# failed with its own message ("the preemption path was never exercised") on trees that were fine.
wait_heavy_slot "$FLEET_HEAVY_DIR" "test-lane" 20 || bad "5-pre the heavy job never took the slot before the trigger" "slot1.who: $(cat "$FLEET_HEAVY_DIR/slot1.who" 2>/dev/null)"
wpid=$(jq -r '.pid // empty' "$rec" 2>/dev/null)
[ -n "$wpid" ] || bad "5-pre no wrapper pid in the record" "record: $rec"
FLEET_HEAVY_PRIORITY=1 FLEET_LANE=merger heavy true
ps -p "$wpid" >/dev/null 2>&1 && ok "5a fleet-check wrapper survived preemption" || bad "5a wrapper died on preemption" ""
for i in $(seq 1 40); do ps -p "$wpid" >/dev/null 2>&1 || break; sleep 0.3; done
[ "$(jq -r .state "$rec" 2>/dev/null)" = "PASS" ] && ok "5b check state is PASS after retry" || bad "5b check state not PASS" ""
has "$(cat "$HOME/.fleet/checks/$tree.fast.log" 2>/dev/null)" "preempted by the merger; re-queued (attempt 2)" "5c retry logged in check log"
[ "$(grep -c '^=== fleet-check gate started' "$HOME/.fleet/checks/$tree.fast.log" 2>/dev/null)" -ge 2 ] \
  && ok "5d preemption genuinely re-ran the gate (two 'gate started' markers)" \
  || bad "5d only one 'gate started' marker - the preemption path was never exercised"

# Test 6: fleet-check traps SIGTERM and KEEPS the record as INTERRUPTED (fleet-1n2q3)
echo "6. fleet-check traps SIGTERM: the record is KEPT as INTERRUPTED, never as a stranded RUNNING one"
rm -f "$CURL_LOG"
( cd "$TEST_REPO" && echo "test6" >> a.txt && git commit -q -am "test6" )
tree=$(git -C "$TEST_REPO" rev-parse 'HEAD^{tree}')
rec="$HOME/.fleet/checks/$tree.json"
echo 'CHECK_CMD="sleep 30"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
( cd "$TEST_REPO" && check )
sleep 0.5
wpid=$(jq -r '.pid // empty' "$rec" 2>/dev/null)
kill -TERM "$wpid"
for i in $(seq 1 40); do ps -p "$wpid" >/dev/null 2>&1 || break; sleep 0.1; done
ps -p "$wpid" >/dev/null 2>&1 && bad "6a wrapper did not terminate on SIGTERM" "" || ok "6a wrapper terminated cleanly"
# The INTERRUPTED rewrite in finish() happens AFTER the notification POST, so wait for that terminal shape
# rather than assuming the record is already final the instant the process is gone (the same race the old
# 6b ran into from the other side, where "absent" was satisfied by the file never being written at all).
for i in $(seq 1 60); do [ "$(jq -r '.state // empty' "$rec" 2>/dev/null)" = "INTERRUPTED" ] && break; sleep 0.1; done
st6=$(jq -r '.state // "MISSING"' "$rec" 2>/dev/null || echo MISSING)
# 6b USED TO ASSERT THE OPPOSITE ("record cleanly unlinked"). That erasure WAS the defect: a deleted record is
# indistinguishable from a run that never happened, which is how a killed-but-green pass became a silent
# absence. "NO VERDICT" AND "NO RECORD" ARE DIFFERENT FACTS, and this asserts the record survives as the
# first one - carrying the signal and the time, so the fact outlives the process.
[ "$st6" = "INTERRUPTED" ] && ok "6b the killed run leaves a record, state INTERRUPTED (was: 'record cleanly unlinked')" \
  || bad "6b state is INTERRUPTED" "got '$st6' (record $([ -f "$rec" ] && echo present || echo absent))"
case $st6 in RUNNING|PASS|FAIL) bad "6b2 INTERRUPTED is none of the verdict states" "got $st6" ;; *) ok "6b2 ...and it is not RUNNING, PASS or FAIL" ;; esac
has  "$(jq -r '.interrupted_from // ""' "$rec" 2>/dev/null)" "KILLED" "6b3 ...carrying the classifier's own word (interrupted_from=KILLED)"
has  "$(jq -r '.signal // ""' "$rec" 2>/dev/null)" "TERM" "6b4 ...and the SIGNAL that ended it (TERM)"
has  "$(jq -r '.interrupted_by // ""' "$rec" 2>/dev/null)" "sigterm" "6b5 ...and the cause it was classified by (sigterm)"
[ -n "$(jq -r '.interrupted_at // ""' "$rec" 2>/dev/null)" ] && ok "6b6 ...and the TIME of the interruption" || bad "6b6 interrupted_at is empty" ""
[ "$(jq -r '.rc // ""' "$rec" 2>/dev/null)" = "143" ] && ok "6b7 ...and the exit code it was killed with (143)" || bad "6b7 rc is 143" "got $(jq -r '.rc // ""' "$rec" 2>/dev/null)"
has  "$(cat "$CURL_LOG" 2>/dev/null)" "KILLED" "6c waiters notified of KILLED gate"
has  "$(cat "$CURL_LOG" 2>/dev/null)" "INTERRUPTED" "6c2 the notification says the record was KEPT as INTERRUPTED, not that nothing is cached"
# 6d-6e: THE KEPT RECORD MUST NOT SATISFY A STATUS ASK (fleet-1n2q3 ruling (3))
status6=$(check --status "$tree")
has   "$status6" '"state":"INTERRUPTED"' "6d --status reports the kept record plainly as INTERRUPTED"
hasnt "$status6" '"state":"PASS"'      "6e ...and never as PASS"
# 6f-6g: AND IT MUST NOT BLOCK ITS OWN RETRY. The old deletion was LOAD-BEARING - it was what made the next
# ask re-run the gate - so keeping the record requires proving it cannot be read as a cache hit, or a killed
# run would block its own retry, a new bug in place of the old one. The only way to prove that is to ask again
# and watch the gate RUN.
echo 'CHECK_CMD="echo gate-ran"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
( cd "$TEST_REPO" && check )
# THE GATE RUNS ASYNCHRONOUSLY - that is why the [check] message exists at all - so wait for the run to reach
# its terminal state instead of reading the record the moment the launcher returns. The first version of this
# case read the state immediately and failed with 'got RUNNING': not a defect in the rule under test, a race in
# the assertion. wait_check is the suite's own bounded, load-scaled helper (section 22 uses it the same way).
wait_check "$rec"
st6b=$(jq -r '.state // "MISSING"' "$rec" 2>/dev/null || echo MISSING)
[ "$st6b" = "PASS" ] && ok "6f a fresh ask re-RAN the gate over the kept record (state PASS)" \
  || bad "6f retry over a kept INTERRUPTED record" "got '$st6b'"
[ "$(jq -r '.state // ""' "${rec}.1" 2>/dev/null)" = "INTERRUPTED" ] && ok "6g ...and the interrupted record survived that retry (preserved at .1)" \
  || bad "6g interrupted record preserved at .1" "got '$(jq -r '.state // "missing"' "${rec}.1" 2>/dev/null)'"

# Test 7: fleet-gate timeout cleans up grandchild processes (even those ignoring SIGTERM)
echo "7. fleet-gate timeout cleans up grandchild processes"
rm -f "$CURL_LOG" /tmp/$LANE_TAG-timeout-test.*
gate timeout-test -t 2 -- bash -c "( trap \"\" TERM; exec -a \"$LANE_TAG-hog\" sleep 30.777 & ); sleep 10"
sleep 0.5
wpid=$(cat /tmp/$LANE_TAG-timeout-test.pid)
for i in $(seq 1 40); do ps -p "$wpid" >/dev/null 2>&1 || break; sleep 0.2; done
[ -f /tmp/$LANE_TAG-timeout-test.exit ] && ok "7a exit file written on timeout" || bad "7a exit file missing" ""
[ "$(cat /tmp/$LANE_TAG-timeout-test.exit 2>/dev/null)" = "124" ] && ok "7b exit code is 124" || bad "7b exit code not 124" ""
# Match THIS run's grandchild by name (fleet-zo29), not a bare `pgrep -f "sleep 30.777"`:
# three concurrent copies of this suite each launch one, so a generic pattern reports another
# run's survivor and turns the gate red on code that did not change.
for i in $(seq 1 30); do pgrep -f "$LANE_TAG-hog" >/dev/null 2>&1 || break; sleep 0.1; done
pgrep -f "$LANE_TAG-hog" >/dev/null 2>&1 && bad "7c grandchild process survived timeout" "" || ok "7c grandchild cleanly terminated"
rm -f /tmp/$LANE_TAG-timeout-test.*

# Test 8: fleet-check --stop terminates fleet-deps during dependency setup
echo "8. fleet-check --stop terminates fleet-deps during dependency setup"
rm -f "$CURL_LOG"
DEPS_PIDFILE="$ROOT/fleet-deps.pid"; rm -f "$DEPS_PIDFILE"
cat > "$HOME/bin/fleet-deps" <<STUB
#!/usr/bin/env bash
# Record OUR OWN pid under THIS run's path, then exec (which keeps the same pid), so the two
# assertions below are about this run's child and nothing else (fleet-wknw / fleet-zo29).
# A literal command-line marker is NOT unique: a lane running this same suite concurrently
# launches an identical one, and a global pgrep then reports that OTHER process as ours.
# Process identity is the only thing that distinguishes the two runs.
echo \$\$ > "$DEPS_PIDFILE"
exec sleep 308.777
STUB
( cd "$TEST_REPO" && echo "test8" >> a.txt && git commit -q -am "test8" )
tree=$(git -C "$TEST_REPO" rev-parse 'HEAD^{tree}')
rec="$HOME/.fleet/checks/$tree.json"
( cd "$TEST_REPO" && check )
for i in $(seq 1 30); do [ -s "$DEPS_PIDFILE" ] && break; sleep 0.1; done
dpid=$(cat "$DEPS_PIDFILE" 2>/dev/null)
{ [ -n "$dpid" ] && kill -0 "$dpid" 2>/dev/null; } && ok "8a fleet-deps is running" || bad "8a fleet-deps not running" ""
( cd "$TEST_REPO" && check --stop )
for i in $(seq 1 30); do kill -0 "$dpid" 2>/dev/null || break; sleep 0.1; done
kill -0 "$dpid" 2>/dev/null && bad "8b fleet-deps survived --stop" "" || ok "8b fleet-deps cleanly terminated by --stop"
[ -f "$rec" ] && bad "8c record still exists after --stop" "" || ok "8c record cleanly removed by --stop"

# Test 9: fleet-check marks vanished worktree / rc 7 as INCONCLUSIVE without caching FAIL (fleet-w8mx)
echo "9. fleet-check marks vanished worktree / rc 7 as INCONCLUSIVE without caching FAIL"
rm -f "$CURL_LOG"
cat > "$HOME/bin/fleet-deps" <<'STUB'
#!/usr/bin/env bash
echo "fleet-deps: linking node_modules from store"
exit 0
STUB
chmod +x "$HOME/bin/fleet-deps"

DISP_REPO="$ROOT/disposable-repo"; mkdir -p "$DISP_REPO"
( cd "$DISP_REPO" && git init -q . && echo "test9" > a.txt && git add a.txt \
  && git -c user.email=t@t -c user.name=t commit -q -m "test9" )
tree=$(git -C "$DISP_REPO" rev-parse 'HEAD^{tree}')
rec="$HOME/.fleet/checks/$tree.json"
echo 'CHECK_CMD="sleep 3 && exit 0"; CHECK_TIMEOUT=30' > "$CHECK_CONF"

( cd "$DISP_REPO" && check )
sleep 0.5
wpid=$(jq -r '.pid // empty' "$rec" 2>/dev/null)
# Remove the disposable worktree out from under the running gate
rm -rf "$DISP_REPO"
for i in $(seq 1 40); do ps -p "$wpid" >/dev/null 2>&1 || break; sleep 0.2; done

[ -f "$rec" ] && ok "9a check record exists for inconclusive run" || bad "9a check record missing" ""
st=$(jq -r .state "$rec" 2>/dev/null)
[ "$st" = "INCONCLUSIVE" ] && ok "9b state is INCONCLUSIVE (not FAIL)" || bad "9b expected INCONCLUSIVE" "got $st"
has "$(cat "$CURL_LOG" 2>/dev/null)" "INCONCLUSIVE" "9c inbox notification sent with INCONCLUSIVE verdict"
has "$(cat "$CURL_LOG" 2>/dev/null)" "NOT a verdict" "9d inbox notification explains not a verdict"

# Verify that fleet-check --status reports INCONCLUSIVE plainly
status_json=$(check --status "$tree")
has "$status_json" '"state":"INCONCLUSIVE"' "9e fleet-check --status reports INCONCLUSIVE plainly"

# Verify that rc 7 exit with zero output maps to INCONCLUSIVE (fleet-w8mx)
TEST_REPO9="$ROOT/test-repo-rc7"; mkdir -p "$TEST_REPO9"
( cd "$TEST_REPO9" && git init -q . && echo "test9-rc7" > a.txt && git add a.txt \
  && git -c user.email=t@t -c user.name=t commit -q -m "test9-rc7" )
tree7=$(git -C "$TEST_REPO9" rev-parse 'HEAD^{tree}')
rec7="$HOME/.fleet/checks/$tree7.json"
echo 'CHECK_CMD="exit 7"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
rm -f "$CURL_LOG"
( cd "$TEST_REPO9" && check )
sleep 0.5
wpid7=$(jq -r '.pid // empty' "$rec7" 2>/dev/null)
for i in $(seq 1 40); do ps -p "$wpid7" >/dev/null 2>&1 || break; sleep 0.2; done
st7=$(jq -r .state "$rec7" 2>/dev/null)
[ "$st7" = "INCONCLUSIVE" ] && ok "9f1 rc 7 with zero output maps to INCONCLUSIVE (not FAIL)" || bad "9f1 expected INCONCLUSIVE on rc 7 zero output" "got $st7"

# Verify that rc 7 exit WITH real output in an existing worktree maps to FAIL (P1 finding)
TEST_REPO9B="$ROOT/test-repo-rc7-out"; mkdir -p "$TEST_REPO9B"
( cd "$TEST_REPO9B" && git init -q . && echo "test9-rc7-out" > a.txt && git add a.txt \
  && git -c user.email=t@t -c user.name=t commit -q -m "test9-rc7-out" )
tree7b=$(git -C "$TEST_REPO9B" rev-parse 'HEAD^{tree}')
rec7b="$HOME/.fleet/checks/$tree7b.json"
echo 'CHECK_CMD="echo failure diagnostics; exit 7"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
rm -f "$CURL_LOG"
( cd "$TEST_REPO9B" && check )
sleep 0.5
wpid7b=$(jq -r '.pid // empty' "$rec7b" 2>/dev/null)
for i in $(seq 1 40); do ps -p "$wpid7b" >/dev/null 2>&1 || break; sleep 0.2; done
st7b=$(jq -r .state "$rec7b" 2>/dev/null)
[ "$st7b" = "FAIL" ] && ok "9f2 rc 7 with failure output maps to FAIL" || bad "9f2 expected FAIL on rc 7 with output" "got $st7b"

# Verify that deletion of worktree before worker startup maps to INCONCLUSIVE (P2 finding)
DISP_REPO2="$ROOT/disposable-repo-early"; mkdir -p "$DISP_REPO2"
( cd "$DISP_REPO2" && git init -q . && echo "test9-early" > a.txt && git add a.txt \
  && git -c user.email=t@t -c user.name=t commit -q -m "test9-early" )
tree_early=$(git -C "$DISP_REPO2" rev-parse 'HEAD^{tree}')
rec_early="$HOME/.fleet/checks/$tree_early.json"
echo 'CHECK_CMD="exit 0"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
rm -f "$CURL_LOG"

# Start gate then remove directory immediately
( cd "$DISP_REPO2" && check )
rm -rf "$DISP_REPO2"
sleep 0.5
wpid_early=$(jq -r '.pid // empty' "$rec_early" 2>/dev/null)
for i in $(seq 1 40); do ps -p "$wpid_early" >/dev/null 2>&1 || break; sleep 0.2; done
st_early=$(jq -r .state "$rec_early" 2>/dev/null)
[ "$st_early" = "INCONCLUSIVE" ] && ok "9g deletion before cd maps to INCONCLUSIVE" || bad "9g expected INCONCLUSIVE" "got $st_early"

# Verify uncached 40-character tree hash resolves directly outside git repo (P2 finding)
# fleet-maq2: run this from a directory that is genuinely NOT a git worktree, which is what
# this block's own description has always said. Inside a repo an unverifiable 40-char id is
# now refused (test 13), because there it is indistinguishable from a wrong-repo commit sha.
status_uncached=$( cd "$ROOT" && check --status "0123456789abcdef0123456789abcdef01234567" )
has "$status_uncached" '"state":"NONE"' "9h uncached tree hash reports NONE outside git repo"
has "$status_uncached" '"tree":"0123456789abcdef0123456789abcdef01234567"' "9i uncached tree hash preserves tree identifier"

# Verify full 40-character commit SHA inside git repo resolves commit to its tree (P1 finding)
# fleet-yf7o: HEAD~3, not HEAD~2 - case 5 now runs the FAST gate (the preemptable path), so test5's
# record is <tree>.fast.json; the newest FULL-gate record in this history is test4 (HEAD~3). Keep this
# in sync if a case before 9j adds a commit or changes which kind of gate it runs.
full_commit_sha=$(git -C "$TEST_REPO" rev-parse HEAD~3)
status_full_sha=$(cd "$TEST_REPO" && check --status "$full_commit_sha")
has "$status_full_sha" '"state":"PASS"' "9j full 40-char commit SHA resolves to its tree and finds cached PASS"

# Test 10: fleet-check does not reuse cached PASS when CHECK_CMD changes (fleet-y856)
echo "10. fleet-check does not reuse cached PASS when CHECK_CMD changes"
TEST_REPO10="$ROOT/test-repo-cmd"; mkdir -p "$TEST_REPO10"
( cd "$TEST_REPO10" && git init -q . && echo "test10" > a.txt && git add a.txt \
  && git -c user.email=t@t -c user.name=t commit -q -m "test10" )
tree10=$(git -C "$TEST_REPO10" rev-parse 'HEAD^{tree}')
rec10="$HOME/.fleet/checks/$tree10.json"
echo 'CHECK_CMD="echo initial cmd ok"; CHECK_TIMEOUT=30' > "$CHECK_CONF"

( cd "$TEST_REPO10" && check )
sleep 0.5
wpid10=$(jq -r '.pid // empty' "$rec10" 2>/dev/null)
for i in $(seq 1 40); do ps -p "$wpid10" >/dev/null 2>&1 || break; sleep 0.2; done
[ "$(jq -r .state "$rec10" 2>/dev/null)" = "PASS" ] && ok "10a initial check is PASS" || bad "10a initial check not PASS" ""
[ "$(jq -r .repo "$rec10" 2>/dev/null)" = "$TEST_REPO10" ] && ok "10a2 check record stores repo path" || bad "10a2 check record stores repo path" ""

# Now strengthen/change CHECK_CMD
echo 'CHECK_CMD="echo strengthened cmd ok"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
out_rerun=$(cd "$TEST_REPO10" && check)
has "$out_rerun" "started the full gate" "10b strengthening CHECK_CMD triggers new gate instead of stale PASS"
hasnt "$out_rerun" "PASS (cached)" "10c stale PASS not returned when CHECK_CMD differs"
has "$out_rerun" "cached PASS was for a different command; re-running gate" "10d cache mismatch notice emitted when command changes"
( cd "$TEST_REPO10" && check --stop >/dev/null 2>&1 || true )

# Test 11: fleet-check --status repository resolution and cwd sensitivity (fleet-3687)
echo "11. fleet-check --status repository resolution and cwd sensitivity (fleet-3687)"
# 11a: inside git worktree, status output explicitly names repo and branch
repo_branch=$(git -C "$TEST_REPO" rev-parse --abbrev-ref HEAD)
st_repo=$(cd "$TEST_REPO" && check --status HEAD)
has "$st_repo" "\"repo\":\"$TEST_REPO\"" "11a status inside repo explicitly names repo path"
has "$st_repo" "\"branch\":\"$repo_branch\"" "11b status inside repo names current branch"

# 11c: inside unrelated repo, status names that repo and reports state NONE
TEST_REPO11="$ROOT/unrelated-repo"; mkdir -p "$TEST_REPO11"
( cd "$TEST_REPO11" && git init -q . && echo "other" > other.txt && git add other.txt \
  && git -c user.email=t@t -c user.name=t commit -q -m "other" )
st_unrelated=$(cd "$TEST_REPO11" && check --status HEAD)
has "$st_unrelated" "\"repo\":\"$TEST_REPO11\"" "11c status in unrelated repo names unrelated repo path"
has "$st_unrelated" '"state":"NONE"' "11d status in unrelated repo reports NONE"

# 11e: outside git repo, fails loudly with UNKNOWN and names cwd
NON_GIT_DIR="$ROOT/outside-git"; mkdir -p "$NON_GIT_DIR"
st_nongit=$(cd "$NON_GIT_DIR" && check --status HEAD 2>&1 || true)
has "$st_nongit" '"state":"UNKNOWN"' "11e status outside git repo reports UNKNOWN"
has "$st_nongit" "\"repo\":\"$NON_GIT_DIR\"" "11f status outside git repo names caller cwd"
has "$st_nongit" "not in a git worktree" "11g status outside git repo explains not in a git worktree"

# 11h: outside git repo with explicit --repo/--worktree resolves target repo verdict
st_explicit=$(cd "$NON_GIT_DIR" && check --status "$full_commit_sha" --repo "$TEST_REPO")
has "$st_explicit" '"state":"PASS"' "11h --status with --repo resolves target repo verdict from outside"
has "$st_explicit" "\"repo\":\"$TEST_REPO\"" "11i --status with --repo reports resolved repo path"

# 11j: missing or empty --repo argument rejected with UNKNOWN (P1 finding)
st_missing_repo=$(check --status HEAD --repo 2>&1 || true)
has "$st_missing_repo" '"state":"UNKNOWN"' "11j missing --repo arg rejected with UNKNOWN"
has "$st_missing_repo" "missing path argument" "11k missing --repo arg explains missing path"

st_empty_repo=$(check --status HEAD --repo= 2>&1 || true)
has "$st_empty_repo" '"state":"UNKNOWN"' "11l empty --repo= arg rejected with UNKNOWN"
has "$st_empty_repo" "empty path argument" "11m empty --repo= arg explains empty path"

# 11n: paths with spaces, quotes, and special characters format valid JSON (P2 finding)
SPECIAL_DIR="$ROOT/path with 'quotes' & \"special\""; mkdir -p "$SPECIAL_DIR"
st_special=$(cd "$SPECIAL_DIR" && check --status HEAD 2>&1 || true)
echo "$st_special" | jq -e . >/dev/null 2>&1 && ok "11n special character directory outputs valid JSON" || bad "11n invalid JSON produced for special directory" "$st_special"
has "$st_special" '"state":"UNKNOWN"' "11o special character directory state is UNKNOWN"

# 12 (fleet-v7j3): --fast is accepted in ANY position, and an unknown flag is REFUSED BY NAME.
# The old code tested only "$1", so `--status --fast <tree>` dropped --fast, went looking for the
# FULL record and answered {"state":"NONE","kind":"full"} for a tree that had a fast PASS - a
# confident answer to a question nobody asked. Four sightings across two lanes in one day.
echo "12. fleet-check --fast in any position, and unknown flags refused (fleet-v7j3)"
# a REAL tree object in this repo, so this test exercises the argument order and not the
# id-verification path added for fleet-maq2
TREE_FAST=$(git -C "$HERE" rev-parse "HEAD^{tree}" 2>/dev/null || echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
# fleet-uq2ap: this argument-order control used to assert PASS on a planted record with NO
# preserved evidence. That is no longer a producible verdict. Give its positive control a
# final-attempt producer PASS log, known coverage and a LIVE producer checkout
# matching this reader; leave missing checkout/log refusals to their own tests.
PRODUCER_PASS_LOG="$ROOT/producer-pass-control.log"
printf '=== fleet-check gate started 00:00:00\n== tests/control.test.sh\nfast-gate: PASS (1 suite(s) for 1 changed path(s))\n' > "$PRODUCER_PASS_LOG"
PRODUCER_PASS_RE='^fast-gate: PASS \([1-9][0-9]* suite\(s\) for [0-9]+ changed path\(s\)\)$'
jq -nc --arg t "$TREE_FAST" --arg log "$PRODUCER_PASS_LOG" --arg repo "$HERE" '{state:"PASS",kind:"fast",tree:$t,sha:"deadbee",lane:"t",secs:1,log:$log,repo:$repo,coverage:{coverage:"KNOWN"}}' > "$HOME/.fleet/checks/$TREE_FAST.fast.json"

st_wrong_order=$(cd "$HERE" && CHECK_FAST_PASS_RE="$PRODUCER_PASS_RE" check --status --fast "$TREE_FAST" 2>&1 || true)
has   "$st_wrong_order" '"state":"PASS"'  "12a --status --fast finds the FAST record (was NONE)"
has   "$st_wrong_order" '"kind":"fast"'    "12b --status --fast reports kind=fast"

st_right_order=$(cd "$HERE" && CHECK_FAST_PASS_RE="$PRODUCER_PASS_RE" check --fast --status "$TREE_FAST" 2>&1 || true)
has   "$st_right_order" '"state":"PASS"'  "12c --fast --status still works"

st_trailing=$(cd "$HERE" && CHECK_FAST_PASS_RE="$PRODUCER_PASS_RE" check --status "$TREE_FAST" --fast 2>&1 || true)
has   "$st_trailing" '"state":"PASS"'     "12d --fast in trailing position works"

st_bogus=$(check --status --bogus 2>&1 || true)
has   "$st_bogus" 'unknown flag --bogus'    "12e unknown flag refused by name"
hasnt "$st_bogus" 'cannot resolve --bogus'  "12f unknown flag NOT reported as an unresolvable sha"

# 13 (fleet-maq2): inside a repo, a 40-char id that is not a tree object here AND has no cached
# verdict is REFUSED, because there it is indistinguishable from a commit sha belonging to another
# repo - and every downstream reader treats NONE as "never measured". Two cases must survive it:
# outside a repo (bare-hash mode, 9h/9i) and a cached verdict after the worktree is gone (9e).
echo "13. fleet-check --status refuses an unverifiable 40-char id inside a repo (fleet-maq2)"
UNVERIFIED=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
st_unver=$(check --status "$UNVERIFIED" 2>&1); rc_unver=$?
has   "$st_unver" '"state":"UNKNOWN"'           "13a unverifiable id inside a repo is REFUSED"
has   "$st_unver" 'is not a commit or tree in'  "13b refusal explains why"
hasnt "$st_unver" '"state":"NONE"'              "13c unverifiable id does NOT yield a plausible NONE"
[ "$rc_unver" != 0 ] && ok "13d refusal exits non-zero (rc=$rc_unver)" || bad "13d refusal exited 0" "rc=$rc_unver"

# record-first: an id that HAS a cached verdict is answered even if no object is present here,
# which is what keeps a merger able to read a verdict after the worktree is cleaned up (9e).
TREE_REAL=$(git -C "$HERE" rev-parse "HEAD^{tree}" 2>/dev/null || echo "")
if [ -n "$TREE_REAL" ]; then
  st_ok=$(check --status "$TREE_REAL" 2>&1 || true)
  hasnt "$st_ok" '"state":"UNKNOWN"' "13e a real tree object is not refused"
  hasnt "$st_ok" '"verified":false'  "13f a real tree object is not marked unverified"
else
  ok "13e skipped"; ok "13f skipped"
fi

# and the bare-hash case outside a repo still reports NONE with the tree id (9h/9i regression guard)
has "$status_uncached" '"state":"NONE"' "13g outside a repo an uncached tree hash still reports NONE"
has "$status_uncached" '0123456789abcdef0123456789abcdef01234567' "13h and still preserves the tree id"


# 14. fast gate coverage reporting and unmapped suite detection (fleet-1n0z)
echo "14. fast gate coverage reporting and unmapped suite detection (fleet-1n0z)"

# Complete mapping: changed module findings.py covered by test_findings.py
rm -f "$CURL_LOG"
COV_REPO="$ROOT/cov-repo"; mkdir -p "$COV_REPO/lib" "$COV_REPO/tests"
( cd "$COV_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TF(unittest.TestCase):\n  def test_f(self): self.assertTrue(True)\n' > tests/test_findings.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo "def findings_v2(): pass  # fleet-9o8n run-$$" >> lib/findings.py \
  && git commit -q -am "update findings" )
cov_tree=$(git -C "$COV_REPO" rev-parse 'HEAD^{tree}')
cov_rec="$HOME/.fleet/checks/$cov_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest -v tests.test_findings"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$COV_REPO" && check --fast )
wait_check "$cov_rec"
[ "$(jq -r .state "$cov_rec" 2>/dev/null)" = "PASS" ] && ok "14a fast check state is PASS on complete mapping" || bad "14a expected PASS" "state=$(jq -r .state "$cov_rec" 2>/dev/null) reason=$(jq -r .state_reason "$cov_rec" 2>/dev/null | cut -c1-140) | cov-repo HEAD tree NOW $(git -C "$COV_REPO" rev-parse 'HEAD^{tree}' 2>/dev/null | cut -c1-12) | reflog (the mover names itself here): $(git -C "$COV_REPO" reflog --date=iso -4 2>/dev/null | tr '\n' ';' | cut -c1-220)"
has "$(jq -c .suites "$cov_rec" 2>/dev/null)" "tests.test_findings" "14b record captures executed suite from unittest runner"
[ "$(jq -r '.unmapped | length' "$cov_rec" 2>/dev/null)" = "0" ] && ok "14c record has 0 unmapped files on complete mapping" || bad "14c expected 0 unmapped" ""
  # fleet-j7af crosstalk: name the check this wait belongs to. A landing gate runs this suite UNDER
  # fleet-check, so the PARENT's [check] arrives in this same inbox; without a subject this wait
  # consumed it and 14a/14b/14h went red against a tree that was never ours.
if WAIT_CURL_SUBJECT="$cov_tree" wait_curl "coverage: ran 1 suite"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "coverage: ran 1 suite" "14d inbox notification surfaces executed suite coverage"
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14e complete mapping produces no false alarm"
fi

st_cov=$(cd "$COV_REPO" && check --status --fast "$cov_tree" 2>&1)
has "$st_cov" '"unmapped":[]' "14g status JSON surfaces empty unmapped array"
cached_fast_out=$(cd "$COV_REPO" && check --fast 2>&1)
has "$cached_fast_out" "Coverage: ran 1 suite" "14h cached PASS output surfaces suite coverage"

# Blinded fast gate: changed extra.py not tested by test_findings.py
rm -f "$CURL_LOG"
( cd "$COV_REPO" && echo 'def extra(): pass' > lib/extra.py \
  && git add lib/extra.py && git commit -q -m "add extra" )
blind_tree=$(git -C "$COV_REPO" rev-parse 'HEAD^{tree}')
blind_rec="$HOME/.fleet/checks/$blind_tree.fast.json"
( cd "$COV_REPO" && check --fast )
wait_check "$blind_rec"
[ "$(jq -r .state "$blind_rec" 2>/dev/null)" = "PASS" ] && ok "14i blinded fast gate finishes PASS" || bad "14i expected PASS" ""
has "$(jq -c .unmapped "$blind_rec" 2>/dev/null)" "lib/extra.py" "14j record flags unmapped changed file"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING: 1 unmapped" "14k inbox notification carries COVERAGE WARNING for unmapped file"
  has "$(cat "$CURL_LOG" 2>/dev/null)" "ran 1 suite(s): tests.test_findings" "14l notification mentions executed suite alongside warning"
fi

st_blind=$(cd "$COV_REPO" && check --status --fast "$blind_tree" 2>&1)
has "$st_blind" '"unmapped":["lib/extra.py"]' "14m status JSON surfaces unmapped changed file"
cached_blind_out=$(cd "$COV_REPO" && check --fast 2>&1)
has "$cached_blind_out" "Coverage warning: lib/extra.py unmapped" "14n cached PASS output surfaces unmapped warning"

# Single-letter stem src/a.ts must not match unrelated test tests/test_findings.py (P1 finding)
rm -f "$CURL_LOG"
( cd "$COV_REPO" && mkdir -p src && echo 'export const a = 1;' > src/a.ts \
  && git add src/a.ts && git commit -q -m "add a.ts" )
a_tree=$(git -C "$COV_REPO" rev-parse 'HEAD^{tree}')
a_rec="$HOME/.fleet/checks/$a_tree.fast.json"
( cd "$COV_REPO" && check --fast )
wait_check "$a_rec"
has "$(jq -c .unmapped "$a_rec" 2>/dev/null)" "src/a.ts" "14o single-letter stem src/a.ts not falsely matched by unrelated suite"

# File extension coverage: tsx/jsx/mjs files detected when unmapped
( cd "$COV_REPO" && echo 'export const App = () => null;' > src/App.tsx \
  && git add src/App.tsx && git commit -q -m "add App.tsx" )
app_tree=$(git -C "$COV_REPO" rev-parse 'HEAD^{tree}')
app_rec="$HOME/.fleet/checks/$app_tree.fast.json"
( cd "$COV_REPO" && check --fast )
wait_check "$app_rec"
has "$(jq -c .unmapped "$app_rec" 2>/dev/null)" "src/App.tsx" "14p changed tsx module flagged as unmapped when not tested"

# Explicit protocol markers in fast gate stdout
rm -f "$CURL_LOG"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "fast-gate: unmapped: lib/extra.py"; echo "running 1 tests from ./tests/auth.test.ts"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$COV_REPO" && check --fast )
wait_check "$app_rec"
has "$(jq -c .unmapped "$app_rec" 2>/dev/null)" "lib/extra.py" "14q explicit unmapped file captured in record"
has "$(jq -c .suites "$app_rec" 2>/dev/null)" "tests/auth.test.ts" "14r deno test line captured in suites"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14s explicit unmapped produces COVERAGE WARNING notification"
fi

# Zero-test runner lines must not count as executed suites
rm -f "$CURL_LOG"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "running 0 tests from ./tests/auth.test.ts"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$COV_REPO" && check --fast )
wait_check "$app_rec"
hasnt "$(jq -c .suites "$app_rec" 2>/dev/null)" "tests/auth.test.ts" "14s2 zero-test deno runner line not captured in suites"

# Vitest and class-qualified pytest output
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='printf "✓ tests/vitest.test.ts (1 test)\ntests/test_cls.py::TestClass::test_method PASSED\n"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$COV_REPO" && check --fast )
wait_check "$app_rec"
has "$(jq -c .suites "$app_rec" 2>/dev/null)" "tests/vitest.test.ts" "14t vitest checkmark output captured in suites"
has "$(jq -c .suites "$app_rec" 2>/dev/null)" "tests/test_cls.py" "14u class-qualified pytest output captured in suites"
wait_curl "[check] FAST gate for"

# Full check does NOT run coverage extractor or warn on coverage
rm -f "$CURL_LOG"
full_rec="$HOME/.fleet/checks/$app_tree.json"
echo 'CHECK_CMD="echo test ok"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
( cd "$COV_REPO" && check )
wait_check "$full_rec"
hasnt "$(jq -c . "$full_rec" 2>/dev/null)" '"coverage"' "14v full gate record omits coverage field"
if wait_curl "[check] full gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14w full gate notification omits coverage warning"
fi

# fast-gate: running: line without test completion must not count as executed
rm -f "$CURL_LOG"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "fast-gate: running: tests/test_fake.py"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$COV_REPO" && check --fast )
wait_check "$app_rec"
has "$(jq -c .unmapped "$app_rec" 2>/dev/null)" "src/App.tsx" "14x running line without runner results treated as unmapped"

# Base commit without changes compared to main has 0 unmapped
( cd "$COV_REPO" && git checkout -q main )
main_tree=$(git -C "$COV_REPO" rev-parse 'HEAD^{tree}')
main_rec="$HOME/.fleet/checks/$main_tree.fast.json"
( cd "$COV_REPO" && check --fast )
wait_check "$main_rec"
[ "$(jq -r '.coverage.changed_files | length' "$main_rec" 2>/dev/null)" = "0" ] && ok "14y commit at main base reports empty changed files list" || bad "14y expected empty changed files" ""
[ "$(jq -r '.unmapped | length' "$main_rec" 2>/dev/null)" = "0" ] && ok "14z commit at main base produces no unmapped false alarm" || bad "14z expected 0 unmapped" ""

# Quiet unittest discovery without -v
rm -f "$CURL_LOG"
( cd "$COV_REPO" && git checkout -q -b quiet-feat \
  && echo 'def findings_v3(): pass' >> lib/findings.py \
  && git commit -q -am "quiet update" )
quiet_tree=$(git -C "$COV_REPO" rev-parse 'HEAD^{tree}')
quiet_rec="$HOME/.fleet/checks/$quiet_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest tests.test_findings"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$COV_REPO" && check --fast )
wait_check "$quiet_rec"
[ "$(jq -r .state "$quiet_rec" 2>/dev/null)" = "PASS" ] && ok "14aa quiet unittest fast check finishes PASS" || bad "14aa expected PASS" ""
[ "$(jq -r '.unmapped | length' "$quiet_rec" 2>/dev/null)" = "0" ] && ok "14ab quiet unittest produces 0 unmapped files" || bad "14ab expected 0 unmapped" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14ac quiet unittest produces no false alarm"
fi

# Partial mapping (fleet-cud4): candidate test discovery oracle
rm -f "$CURL_LOG"
PART_REPO="$ROOT/part-repo"; mkdir -p "$PART_REPO/lib" "$PART_REPO/tests"
( cd "$PART_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TF(unittest.TestCase):\n  def test_f(self): self.assertTrue(True)\n' > tests/test_findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TI(unittest.TestCase):\n  def test_i(self): self.assertTrue(True)\n' > tests/test_findings_integration.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def findings_v2(): pass' >> lib/findings.py \
  && git commit -q -am "update findings" )
part_tree=$(git -C "$PART_REPO" rev-parse 'HEAD^{tree}')
part_rec="$HOME/.fleet/checks/$part_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest -v tests.test_findings"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$PART_REPO" && check --fast )
wait_check "$part_rec"
# fleet-rfny2: a changed path whose candidate suites PARTLY ran is not "unmapped" - it is placed by the
# suites that ran, so it is reported PARTIAL and named in .coverage.partial_reason, with the suites that
# did not run still listed in .omitted. These assertions therefore come in pairs: NOT in unmapped (so the
# headline count stops over-stating), and STILL flagged by name (so the gap is not silenced). A run that
# placed NOTHING for a path with candidates stays unmapped, which is why the zero-test cases are unchanged.
hasnt "$(jq -c .unmapped "$part_rec" 2>/dev/null)" "lib/findings.py" "14ad a partly placed changed file is no longer reported unmapped"
has "$(jq -r .coverage.partial_reason "$part_rec" 2>/dev/null)" "lib/findings.py" "14ad-b and it is still flagged: the partial reason names it"
hasnt "$(jq -r .coverage.partial_reason "$part_rec" 2>/dev/null)" "were not placed by any executed suite" "14ad-c and it is not described by the old wording (so this half discriminates too)"
has "$(jq -c .omitted "$part_rec" 2>/dev/null)" "tests/test_findings_integration.py" "14ae partial mapping flags omitted covering suite"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14af inbox notification carries COVERAGE WARNING for partial mapping"
fi

# Subdirectory candidate matching: tests/unit/test_findings.py vs tests/integration/test_findings.py
rm -f "$CURL_LOG"
DIR_REPO="$ROOT/dir-repo"; mkdir -p "$DIR_REPO/lib" "$DIR_REPO/tests/unit" "$DIR_REPO/tests/integration"
( cd "$DIR_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TU(unittest.TestCase):\n  def test_u(self): self.assertTrue(True)\n' > tests/unit/test_findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TI(unittest.TestCase):\n  def test_i(self): self.assertTrue(True)\n' > tests/integration/test_findings.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def findings_v2(): pass' >> lib/findings.py \
  && git commit -q -am "update findings" )
dir_tree=$(git -C "$DIR_REPO" rev-parse 'HEAD^{tree}')
dir_rec="$HOME/.fleet/checks/$dir_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest -v tests/unit/test_findings.py"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$DIR_REPO" && check --fast )
wait_check "$dir_rec"
has "$(jq -c .omitted "$dir_rec" 2>/dev/null)" "tests/integration/test_findings.py" "14ag omitted suite with identical basename not masked"
hasnt "$(jq -c .unmapped "$dir_rec" 2>/dev/null)" "lib/findings.py" "14ah a partly placed module is no longer reported unmapped"
has "$(jq -r .coverage.partial_reason "$dir_rec" 2>/dev/null)" "lib/findings.py" "14ah-b and it is still flagged: the partial reason names it"
hasnt "$(jq -r .coverage.partial_reason "$dir_rec" 2>/dev/null)" "were not placed by any executed suite" "14ah-c and it is not described by the old wording (so this half discriminates too)"
wait_curl "[check] FAST gate for"

# python3 -m unittest discover must not record "discover" as a suite name
rm -f "$CURL_LOG"
DISC_REPO="$ROOT/disc-repo"; mkdir -p "$DISC_REPO/lib" "$DISC_REPO/tests"
( cd "$DISC_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TD(unittest.TestCase):\n  def test_d(self): self.assertTrue(True)\n' > tests/test_findings.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def findings_v2(): pass' >> lib/findings.py \
  && git commit -q -am "update findings" )
disc_tree=$(git -C "$DISC_REPO" rev-parse 'HEAD^{tree}')
disc_rec="$HOME/.fleet/checks/$disc_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -v -s tests"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$DISC_REPO" && check --fast )
wait_check "$disc_rec"
hasnt "$(jq -c .suites "$disc_rec" 2>/dev/null)" "discover" "14ai discover token not recorded as suite name"
[ "$(jq -r '.unmapped | length' "$disc_rec" 2>/dev/null)" = "0" ] && ok "14aj discover mode produces 0 unmapped files" || bad "14aj expected 0 unmapped" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14ak discover mode produces no false alarm"
fi

# Quiet discovery (python3 -m unittest discover -s tests without -v)
rm -f "$CURL_LOG"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$DISC_REPO" && check --fast )
wait_check "$disc_rec"
[ "$(jq -r '.unmapped | length' "$disc_rec" 2>/dev/null)" = "0" ] && ok "14aj2 quiet discover mode produces 0 unmapped files" || bad "14aj2 expected 0 unmapped" ""
[ "$(jq -r '.coverage.indeterminate' "$disc_rec" 2>/dev/null)" = "true" ] && ok "14aj3 quiet discover reports indeterminate coverage without overstating suites" || bad "14aj3 expected indeterminate: true" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14ak2 quiet discover mode produces no false alarm"
fi

# Bare ./basename in passed suite must not mask candidate suites with directory paths
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "fast-gate: passed: ./test_findings.py"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$DIR_REPO" && check --fast )
wait_check "$dir_rec"
has "$(jq -c .omitted "$dir_rec" 2>/dev/null)" "tests/integration/test_findings.py" "14al bare ./basename does not mask candidate suites with directory paths"

# Test file itself changed: unittest discovery must map it
rm -f "$CURL_LOG"
( cd "$DISC_REPO" && printf '  def test_d2(self): self.assertTrue(True)\n' >> tests/test_findings.py \
  && git commit -q -am "update test" )
disc2_tree=$(git -C "$DISC_REPO" rev-parse 'HEAD^{tree}')
disc2_rec="$HOME/.fleet/checks/$disc2_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -v -s tests"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$DISC_REPO" && check --fast )
wait_check "$disc2_rec"
[ "$(jq -r '.unmapped | length' "$disc2_rec" 2>/dev/null)" = "0" ] && ok "14am changed test file in discover mode produces 0 unmapped files" || bad "14am expected 0 unmapped" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14an changed test file in discover mode produces no false alarm"
fi

# Quiet discovery with 0 tests run (e.g. pattern didn't match) flags unmapped (fleet-xoey)
rm -f "$CURL_LOG"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests -p \"nomatch*.py\"; echo test ok"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$DISC_REPO" && check --fast )
wait_check "$disc2_rec"
has "$(jq -c .unmapped "$disc2_rec" 2>/dev/null)" "tests/test_findings.py" "14ao zero-test discovery flags changed file as unmapped"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14ap zero-test discovery emits COVERAGE WARNING"
  has "$(cat "$CURL_LOG" 2>/dev/null)" "tests/test_findings.py" "14aq notification names unmapped file"
fi

# Selective pattern discovery flags unmatching candidate tests (fleet-xoey)
rm -f "$CURL_LOG"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests -p \"test_findings.py\""; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$PART_REPO" && check --fast )
wait_check "$part_rec"
has "$(jq -c .omitted "$part_rec" 2>/dev/null)" "tests/test_findings_integration.py" "14ar selective discovery flags omitted covering suite"
hasnt "$(jq -c .unmapped "$part_rec" 2>/dev/null)" "lib/findings.py" "14as selective discovery no longer reports the module unmapped"
has "$(jq -r .coverage.partial_reason "$part_rec" 2>/dev/null)" "lib/findings.py" "14as-b and the partial reason still names it"
hasnt "$(jq -r .coverage.partial_reason "$part_rec" 2>/dev/null)" "were not placed by any executed suite" "14as-c and it is not described by the old wording (so this half discriminates too)"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14at selective discovery emits COVERAGE WARNING"
fi

# Discovery with -s subdirectory tests/unit does not mask tests/integration
rm -f "$CURL_LOG"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests/unit -p \"test_findings.py\""; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$DIR_REPO" && check --fast )
wait_check "$dir_rec"
has "$(jq -c .omitted "$dir_rec" 2>/dev/null)" "tests/integration/test_findings.py" "14au discovery -s tests/unit does not mask same-basename integration suite"
hasnt "$(jq -c .unmapped "$dir_rec" 2>/dev/null)" "lib/findings.py" "14av a module whose integration suite was skipped by -s is not reported unmapped"
has "$(jq -r .coverage.partial_reason "$dir_rec" 2>/dev/null)" "lib/findings.py" "14av-b and the partial reason still names it"
hasnt "$(jq -r .coverage.partial_reason "$dir_rec" 2>/dev/null)" "were not placed by any executed suite" "14av-c and it is not described by the old wording (so this half discriminates too)"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14aw discovery with -s directory emits COVERAGE WARNING"
fi

# Discovery with -s tests/unit does not mask root-level test file test_findings.py
rm -f "$CURL_LOG"
ROOT_REPO="$ROOT/root-repo"; mkdir -p "$ROOT_REPO/lib" "$ROOT_REPO/tests/unit"
( cd "$ROOT_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TU(unittest.TestCase):\n  def test_u(self): self.assertTrue(True)\n' > tests/unit/test_findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TR(unittest.TestCase):\n  def test_r(self): self.assertTrue(True)\n' > test_findings.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def findings_v2(): pass' >> lib/findings.py \
  && git commit -q -am "update findings" )
root_tree=$(git -C "$ROOT_REPO" rev-parse 'HEAD^{tree}')
root_rec="$HOME/.fleet/checks/$root_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests/unit -p \"test_findings.py\""; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$ROOT_REPO" && check --fast )
wait_check "$root_rec"
has "$(jq -c .omitted "$root_rec" 2>/dev/null)" "test_findings.py" "14ax root-level test file not masked by -s tests/unit pattern"
hasnt "$(jq -c .suites "$root_rec" 2>/dev/null)" "test_findings.py" "14ay bare pattern string not injected into executed suites list"

# Cross-language extension protection: TypeScript file not covered by Python test
rm -f "$CURL_LOG"
MIX_REPO="$ROOT/mix-repo"; mkdir -p "$MIX_REPO/lib" "$MIX_REPO/tests"
( cd "$MIX_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TF(unittest.TestCase):\n  def test_f(self): self.assertTrue(True)\n' > tests/test_findings.py \
  && echo 'export const findings = 1;' > tests/test_findings.ts \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'export const findings2 = 2;' >> tests/test_findings.ts \
  && git commit -q -am "update ts test" )
mix_tree=$(git -C "$MIX_REPO" rev-parse 'HEAD^{tree}')
mix_rec="$HOME/.fleet/checks/$mix_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -v -s tests"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$MIX_REPO" && check --fast )
wait_check "$mix_rec"
has "$(jq -c .unmapped "$mix_rec" 2>/dev/null)" "tests/test_findings.ts" "14az mixed repo flags unexecuted ts test file as unmapped"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14ba mixed repo emits COVERAGE WARNING for unexecuted ts test"
fi

# Bare Python unittest module does not mask same-stem TypeScript test file
rm -f "$CURL_LOG"
echo 'CHECK_FAST_CMD="python3 -m unittest -v tests.test_findings"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$MIX_REPO" && check --fast )
wait_check "$mix_rec"
has "$(jq -c .unmapped "$mix_rec" 2>/dev/null)" "tests/test_findings.ts" "14bb same-stem ts test not masked by bare python unittest module"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14bc same-stem ts test emits COVERAGE WARNING"
fi

# Selective discovery with test_*.py pattern does not mask *_test.py
rm -f "$CURL_LOG"
SUFFIX_REPO="$ROOT/suffix-repo"; mkdir -p "$SUFFIX_REPO/lib" "$SUFFIX_REPO/tests"
( cd "$SUFFIX_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TF(unittest.TestCase):\n  def test_f(self): self.assertTrue(True)\n' > tests/test_findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TS(unittest.TestCase):\n  def test_s(self): self.assertTrue(True)\n' > tests/findings_test.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def findings_v2(): pass' >> lib/findings.py \
  && git commit -q -am "update findings" )
suffix_tree=$(git -C "$SUFFIX_REPO" rev-parse 'HEAD^{tree}')
suffix_rec="$HOME/.fleet/checks/$suffix_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests -p \"test_findings.py\""; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$SUFFIX_REPO" && check --fast )
wait_check "$suffix_rec"
has "$(jq -c .omitted "$suffix_rec" 2>/dev/null)" "tests/findings_test.py" "14bd selective discovery does not mask unmatching *_test.py file"

# Default discovery start directory without -s defaults to repo root
rm -f "$CURL_LOG"
DEF_REPO="$ROOT/def-repo"; mkdir -p "$DEF_REPO/lib"
( cd "$DEF_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TR(unittest.TestCase):\n  def test_r(self): self.assertTrue(True)\n' > test_findings.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def findings_v2(): pass' >> lib/findings.py \
  && git commit -q -am "update findings" )
def_tree=$(git -C "$DEF_REPO" rev-parse 'HEAD^{tree}')
def_rec="$HOME/.fleet/checks/$def_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$DEF_REPO" && check --fast )
wait_check "$def_rec"
[ "$(jq -r '.unmapped | length' "$def_rec" 2>/dev/null)" = "0" ] && ok "14be default discovery without -s covers root-level test file" || bad "14be expected 0 unmapped" ""

# Source file containing 'test' substring in stem (e.g. latest.ts vs tests/latest.test.ts)
rm -f "$CURL_LOG"
LATEST_REPO="$ROOT/latest-repo"; mkdir -p "$LATEST_REPO/src" "$LATEST_REPO/tests"
( cd "$LATEST_REPO" && git init -q -b main . \
  && echo 'export const latest = 1;' > src/latest.ts \
  && printf 'import { latest } from "../src/latest";\n' > tests/latest.test.ts \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'export const latest2 = 2;' >> src/latest.ts \
  && git commit -q -am "update latest" )
latest_tree=$(git -C "$LATEST_REPO" rev-parse 'HEAD^{tree}')
latest_rec="$HOME/.fleet/checks/$latest_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "✓ tests/latest.test.ts (1 test)"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$LATEST_REPO" && check --fast )
wait_check "$latest_rec"
[ "$(jq -r '.unmapped | length' "$latest_rec" 2>/dev/null)" = "0" ] && ok "14bf source with test substring in stem covered by tests/latest.test.ts" || bad "14bf false unmapped on latest.ts" ""

# Changed empty test file in quiet unittest discovery flags unmapped (fleet-sisk)
rm -f "$CURL_LOG"
EMPTY_REPO="$ROOT/empty-repo"; mkdir -p "$EMPTY_REPO/lib" "$EMPTY_REPO/tests"
( cd "$EMPTY_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TR(unittest.TestCase):\n  def test_r(self): pass\n' > tests/test_real.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && touch tests/test_empty.py \
  && git add . && git commit -q -m "add empty test" )
empty_tree=$(git -C "$EMPTY_REPO" rev-parse 'HEAD^{tree}')
empty_rec="$HOME/.fleet/checks/$empty_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$EMPTY_REPO" && check --fast )
wait_check "$empty_rec"
has "$(jq -c .unmapped "$empty_rec" 2>/dev/null)" "tests/test_empty.py" "14bg changed empty test file flagged as unmapped in quiet discovery"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14bh changed empty test file emits COVERAGE WARNING"
fi

# Root-level source file must not match itself as a candidate test
rm -f "$CURL_LOG"
ROOT_SRC_REPO="$ROOT/rootsrc-repo"; mkdir -p "$ROOT_SRC_REPO/tests"
( cd "$ROOT_SRC_REPO" && git init -q -b main . \
  && echo 'def foo(): pass' > foo.py \
  && printf 'import unittest\nimport foo\nclass TF(unittest.TestCase):\n  def test_f(self): pass\n' > tests/test_foo.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def foo2(): pass' >> foo.py \
  && git commit -q -am "update foo" )
root_src_tree=$(git -C "$ROOT_SRC_REPO" rev-parse 'HEAD^{tree}')
root_src_rec="$HOME/.fleet/checks/$root_src_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest -v tests/test_foo.py"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$ROOT_SRC_REPO" && check --fast )
wait_check "$root_src_rec"
wait_curl "[check] FAST gate for"
[ "$(jq -r '.unmapped | length' "$root_src_rec" 2>/dev/null)" = "0" ] && ok "14bi root-level source file not misidentified as its own candidate test" || bad "14bi root-level source misidentified" ""
hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14bi2 root-level source produces no false coverage warning"

# Changed test file with standalone functions (no unittest.TestCase) does not escape unmapped warning (fleet-sisk)
rm -f "$CURL_LOG"
FUNC_REPO="$ROOT/func-repo"; mkdir -p "$FUNC_REPO/lib" "$FUNC_REPO/tests"
( cd "$FUNC_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TR(unittest.TestCase):\n  def test_r(self): pass\n' > tests/test_real.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def test_standalone(): pass' > tests/test_standalone.py \
  && git add . && git commit -q -m "add standalone function test" )
func_tree=$(git -C "$FUNC_REPO" rev-parse 'HEAD^{tree}')
func_rec="$HOME/.fleet/checks/$func_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$FUNC_REPO" && check --fast )
wait_check "$func_rec"
wait_curl "COVERAGE WARNING"
has "$(jq -c .unmapped "$func_rec" 2>/dev/null)" "tests/test_standalone.py" "14bj standalone function test file flagged as unmapped in quiet discovery"
has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14bk standalone function test emits COVERAGE WARNING"

# Ghost test file with no test cases flags unmapped
rm -f "$CURL_LOG"
GHOST_REPO="$ROOT/ghost-repo"; mkdir -p "$GHOST_REPO/lib" "$GHOST_REPO/tests"
( cd "$GHOST_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TR(unittest.TestCase):\n  def test_r(self): pass\n' > tests/test_real.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'x = 1' > tests/test_ghost.py \
  && git add . && git commit -q -m "add ghost test" )
ghost_tree=$(git -C "$GHOST_REPO" rev-parse 'HEAD^{tree}')
ghost_rec="$HOME/.fleet/checks/$ghost_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$GHOST_REPO" && check --fast )
wait_check "$ghost_rec"
wait_curl "COVERAGE WARNING"
has "$(jq -c .unmapped "$ghost_rec" 2>/dev/null)" "tests/test_ghost.py" "14bl ghost test file without TestCase flagged as unmapped in quiet discovery"
has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14bm ghost test emits COVERAGE WARNING"

# Fake TestCase class (not inheriting unittest.TestCase) flags unmapped
rm -f "$CURL_LOG"
FAKE_REPO="$ROOT/fake-repo"; mkdir -p "$FAKE_REPO/lib" "$FAKE_REPO/tests"
( cd "$FAKE_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TR(unittest.TestCase):\n  def test_r(self): pass\n' > tests/test_real.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && printf 'class FakeTestCase:\n  def test_f(self): pass\n' > tests/test_fake.py \
  && git add . && git commit -q -m "add fake test" )
fake_tree=$(git -C "$FAKE_REPO" rev-parse 'HEAD^{tree}')
fake_rec="$HOME/.fleet/checks/$fake_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$FAKE_REPO" && check --fast )
wait_check "$fake_rec"
wait_curl "COVERAGE WARNING"
has "$(jq -c .unmapped "$fake_rec" 2>/dev/null)" "tests/test_fake.py" "14bn ghost test with FakeTestCase flagged as unmapped in quiet discovery"
has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14bo ghost test with FakeTestCase emits COVERAGE WARNING"

# Aliased TestCase import is recognized as in scope in quiet discovery
rm -f "$CURL_LOG"
ALIAS_REPO="$ROOT/alias-repo"; mkdir -p "$ALIAS_REPO/lib" "$ALIAS_REPO/tests"
( cd "$ALIAS_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'from unittest import TestCase as TC\nfrom lib import findings\nclass TA(TC):\n  def test_a(self): pass\n' > tests/test_alias.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && printf '  def test_a2(self): pass\n' >> tests/test_alias.py \
  && git commit -q -am "update alias test" )
alias_tree=$(git -C "$ALIAS_REPO" rev-parse 'HEAD^{tree}')
alias_rec="$HOME/.fleet/checks/$alias_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$ALIAS_REPO" && check --fast )
wait_check "$alias_rec"
[ "$(jq -r '.unmapped | length' "$alias_rec" 2>/dev/null)" = "0" ] && ok "14bp aliased TestCase import recognized as in scope in quiet discovery" || bad "14bp expected 0 unmapped" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14bq aliased TestCase produces no false alarm"
fi

# Chained local inheritance: BaseCase -> TestCase, DerivedCase -> BaseCase
rm -f "$CURL_LOG"
CHAIN_REPO="$ROOT/chain-repo"; mkdir -p "$CHAIN_REPO/lib" "$CHAIN_REPO/tests"
( cd "$CHAIN_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nclass BaseCase(unittest.TestCase):\n  pass\nclass DerivedCase(BaseCase):\n  def test_d(self): pass\n' > tests/test_chain.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && printf '  def test_d2(self): pass\n' >> tests/test_chain.py \
  && git commit -q -am "update chain test" )
chain_tree=$(git -C "$CHAIN_REPO" rev-parse 'HEAD^{tree}')
chain_rec="$HOME/.fleet/checks/$chain_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$CHAIN_REPO" && check --fast )
wait_check "$chain_rec"
[ "$(jq -r '.unmapped | length' "$chain_rec" 2>/dev/null)" = "0" ] && ok "14br chained local inheritance to external base recognized as in scope in quiet discovery" || bad "14br expected 0 unmapped" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14bs chained local inheritance produces no false alarm"
fi

# External FakeTestCase derived class in separate file flagged as unmapped
rm -f "$CURL_LOG"
EXT_FAKE_REPO="$ROOT/ext-fake-repo"; mkdir -p "$EXT_FAKE_REPO/lib" "$EXT_FAKE_REPO/tests"
( cd "$EXT_FAKE_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nclass RealBase(unittest.TestCase):\n  pass\nclass FakeBase:\n  pass\n' > tests/helpers.py \
  && printf 'import unittest\nfrom tests.helpers import RealBase\nclass TR(RealBase):\n  def test_r(self): pass\n' > tests/test_real.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && printf 'from tests.helpers import FakeBase\nclass TF(FakeBase):\n  def test_f(self): pass\n' > tests/test_fake.py \
  && git add . && git commit -q -m "add test_fake" )
ext_fake_tree=$(git -C "$EXT_FAKE_REPO" rev-parse 'HEAD^{tree}')
ext_fake_rec="$HOME/.fleet/checks/$ext_fake_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest discover -s tests"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$EXT_FAKE_REPO" && check --fast )
wait_check "$ext_fake_rec"
wait_curl "COVERAGE WARNING"
has "$(jq -c .unmapped "$ext_fake_rec" 2>/dev/null)" "tests/test_fake.py" "14bt external FakeBase derived class flagged as unmapped in quiet discovery"
has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14bu external FakeBase emits COVERAGE WARNING"

# Fixtures like conftest.py excluded from candidate tests
rm -f "$CURL_LOG"
CONF_REPO="$ROOT/conf-repo"; mkdir -p "$CONF_REPO/lib" "$CONF_REPO/tests"
( cd "$CONF_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TF(unittest.TestCase):\n  def test_f(self): pass\n' > tests/test_findings.py \
  && printf 'import pytest\nfrom lib import findings\n' > tests/conftest.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def findings_v2(): pass' >> lib/findings.py \
  && git commit -q -am "update findings" )
conf_tree=$(git -C "$CONF_REPO" rev-parse 'HEAD^{tree}')
conf_rec="$HOME/.fleet/checks/$conf_tree.fast.json"
echo 'CHECK_FAST_CMD="python3 -m unittest -v tests/test_findings.py"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$CONF_REPO" && check --fast )
wait_check "$conf_rec"
[ "$(jq -r '.unmapped | length' "$conf_rec" 2>/dev/null)" = "0" ] && ok "14bv fixture file tests/conftest.py not treated as candidate test suite" || bad "14bv fixture treated as candidate" ""
hasnt "$(jq -c .omitted "$conf_rec" 2>/dev/null)" "tests/conftest.py" "14bw conftest.py not in omitted suites list"

# Nested test directory candidate discovery (e.g. src/tests/widget.spec.ts)
rm -f "$CURL_LOG"
NEST_REPO="$ROOT/nest-repo"; mkdir -p "$NEST_REPO/src/tests"
( cd "$NEST_REPO" && git init -q -b main . \
  && echo 'export const widget = 1;' > src/widget.ts \
  && printf 'import { widget } from "../widget";\n' > src/tests/widget.spec.ts \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'export const widgetV2 = 2;' >> src/widget.ts \
  && git commit -q -am "update widget" )
nest_tree=$(git -C "$NEST_REPO" rev-parse 'HEAD^{tree}')
nest_rec="$HOME/.fleet/checks/$nest_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "✓ tests/test_widget.ts (1 test)"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$NEST_REPO" && check --fast )
wait_check "$nest_rec"
has "$(jq -c .omitted "$nest_rec" 2>/dev/null)" "src/tests/widget.spec.ts" "14bx nested test in src/tests/ detected as omitted candidate"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14by nested test omission emits COVERAGE WARNING"
fi

# Comments mentioning stem in unrelated test do not create false candidate tests
rm -f "$CURL_LOG"
COMM_REPO="$ROOT/comm-repo"; mkdir -p "$COMM_REPO/src" "$COMM_REPO/tests"
( cd "$COMM_REPO" && git init -q -b main . \
  && echo 'export const widget = 1;' > src/widget.ts \
  && printf 'import { widget } from "../src/widget";\n' > tests/test_widget.ts \
  && printf '// Note: unrelated test mentioning widget in comment\nexport const x = 2;\n' > tests/test_unrelated.ts \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'export const widgetV2 = 2;' >> src/widget.ts \
  && git commit -q -am "update widget" )
comm_tree=$(git -C "$COMM_REPO" rev-parse 'HEAD^{tree}')
comm_rec="$HOME/.fleet/checks/$comm_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "✓ tests/test_widget.ts (1 test)"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$COMM_REPO" && check --fast )
wait_check "$comm_rec"
[ "$(jq -r '.unmapped | length' "$comm_rec" 2>/dev/null)" = "0" ] && ok "14bz unrelated test with comment not treated as candidate test" || bad "14bz comment created false candidate" ""
hasnt "$(jq -c .omitted "$comm_rec" 2>/dev/null)" "tests/test_unrelated.ts" "14ca unrelated test not in omitted suites list"

# Semicolon-free test file with following line mentioning stem does not become candidate test
rm -f "$CURL_LOG"
SEMI_REPO="$ROOT/semi-repo"; mkdir -p "$SEMI_REPO/src" "$SEMI_REPO/tests"
( cd "$SEMI_REPO" && git init -q -b main . \
  && echo 'export const widget = 1;' > src/widget.ts \
  && printf 'import { widget } from "../src/widget";\n' > tests/test_widget.ts \
  && printf 'import { foo } from "./foo"\nconst widget = 1\n' > tests/test_unrelated.ts \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'export const widgetV2 = 2;' >> src/widget.ts \
  && git commit -q -am "update widget" )
semi_tree=$(git -C "$SEMI_REPO" rev-parse 'HEAD^{tree}')
semi_rec="$HOME/.fleet/checks/$semi_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "✓ tests/test_widget.ts (1 test)"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$SEMI_REPO" && check --fast )
wait_check "$semi_rec"
[ "$(jq -r '.unmapped | length' "$semi_rec" 2>/dev/null)" = "0" ] && ok "14cb semicolon-free following line not treated as candidate test" || bad "14cb semicolon-free line created false candidate" ""
hasnt "$(jq -c .omitted "$semi_rec" 2>/dev/null)" "tests/test_unrelated.ts" "14cc semicolon-free test not in omitted suites list"

# Multiline template literal containing import shape does not become candidate test (Finding P2)
rm -f "$CURL_LOG"
TMPL_REPO="$ROOT/tmpl-repo"; mkdir -p "$TMPL_REPO/src" "$TMPL_REPO/tests"
( cd "$TMPL_REPO" && git init -q -b main . \
  && echo 'export const widget = 1;' > src/widget.ts \
  && printf 'import { widget } from "../src/widget";\n' > tests/test_widget.ts \
  && printf 'const fixture = `\nimport { widget } from "../src/widget";\n`;\nexport const x = 2;\n' > tests/test_unrelated.ts \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'export const widgetV2 = 2;' >> src/widget.ts \
  && git commit -q -am "update widget" )
tmpl_tree=$(git -C "$TMPL_REPO" rev-parse 'HEAD^{tree}')
tmpl_rec="$HOME/.fleet/checks/$tmpl_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "✓ tests/test_widget.ts (1 test)"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$TMPL_REPO" && check --fast )
wait_check "$tmpl_rec"
[ "$(jq -r '.unmapped | length' "$tmpl_rec" 2>/dev/null)" = "0" ] && ok "14cd multiline template literal not treated as candidate test" || bad "14cd template literal created false candidate" ""
hasnt "$(jq -c .omitted "$tmpl_rec" 2>/dev/null)" "tests/test_unrelated.ts" "14ce template literal test not in omitted suites list"

# Subprocess contract testing: tests/test_redaction.py exercises lib/findings.py via subprocess (Finding P1)
rm -f "$CURL_LOG"
SUBP_REPO="$ROOT/subp-repo"; mkdir -p "$SUBP_REPO/lib" "$SUBP_REPO/tests"
( cd "$SUBP_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TF(unittest.TestCase):\n  def test_f(self): pass\n' > tests/test_findings.py \
  && printf 'import unittest, subprocess\nclass TR(unittest.TestCase):\n  def test_redact(self):\n    subprocess.run(["python3", "lib/findings.py"])\n' > tests/test_redaction.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def findings_v2(): pass' >> lib/findings.py \
  && git commit -q -am "update findings" )
subp_tree=$(git -C "$SUBP_REPO" rev-parse 'HEAD^{tree}')
subp_rec="$HOME/.fleet/checks/$subp_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "✓ tests/test_findings.py (1 test)"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$SUBP_REPO" && check --fast )
wait_check "$subp_rec"
hasnt "$(jq -c .unmapped "$subp_rec" 2>/dev/null)" "lib/findings.py" "14cf an omitted subprocess test no longer reports the module unmapped"
has "$(jq -r .coverage.partial_reason "$subp_rec" 2>/dev/null)" "lib/findings.py" "14cf-b and the partial reason still names it"
hasnt "$(jq -r .coverage.partial_reason "$subp_rec" 2>/dev/null)" "were not placed by any executed suite" "14cf-c and it is not described by the old wording (so this half discriminates too)"
has "$(jq -c .omitted "$subp_rec" 2>/dev/null)" "tests/test_redaction.py" "14cg subprocess test detected in omitted suites"

# Coverage contract file (.fleet/coverage-contract.json) mapping
rm -f "$CURL_LOG"
mkdir -p "$SUBP_REPO/.fleet"
echo '{"lib/findings.py": ["tests/test_custom_contract.py"]}' > "$SUBP_REPO/.fleet/coverage-contract.json"
printf 'import unittest\nclass TC(unittest.TestCase):\n  def test_c(self): pass\n' > "$SUBP_REPO/tests/test_custom_contract.py"
( cd "$SUBP_REPO" && git add . && git commit -q -m "add contract" )
contract_tree=$(git -C "$SUBP_REPO" rev-parse 'HEAD^{tree}')
contract_rec="$HOME/.fleet/checks/$contract_tree.fast.json"
( cd "$SUBP_REPO" && check --fast )
wait_check "$contract_rec"
has "$(jq -c .omitted "$contract_rec" 2>/dev/null)" "tests/test_custom_contract.py" "14ch contract file mapping detects omitted suite"
wait_curl "[check] FAST gate for"

# Changed helper file tests/helpers.py not treated as direct test suite (Finding P2)
rm -f "$CURL_LOG"
HLP_REPO="$ROOT/hlp-repo"; mkdir -p "$HLP_REPO/lib" "$HLP_REPO/tests"
( cd "$HLP_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && echo 'class BaseHelper: pass' > tests/helpers.py \
  && printf 'import unittest\nfrom tests.helpers import BaseHelper\nclass TR(unittest.TestCase):\n  def test_r(self): pass\n' > tests/test_real.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'class ExtraHelper: pass' >> tests/helpers.py \
  && git commit -q -am "update helpers" )
hlp_tree=$(git -C "$HLP_REPO" rev-parse 'HEAD^{tree}')
hlp_rec="$HOME/.fleet/checks/$hlp_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "✓ tests/test_real.py (1 test)"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$HLP_REPO" && check --fast )
wait_check "$hlp_rec"
[ "$(jq -r '.unmapped | length' "$hlp_rec" 2>/dev/null)" = "0" ] && ok "14ci changed helper file covered by executing caller test" || bad "14ci helper falsely flagged unmapped" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14cj changed helper produces no false alarm"
fi

# Subprocess call followed by comment mentioning stem does not become candidate test (Finding P2)
rm -f "$CURL_LOG"
COMM_SUBP_REPO="$ROOT/comm-subp-repo"; mkdir -p "$COMM_SUBP_REPO/lib" "$COMM_SUBP_REPO/tests"
( cd "$COMM_SUBP_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TF(unittest.TestCase):\n  def test_f(self): pass\n' > tests/test_findings.py \
  && printf 'import unittest, subprocess\nclass TU(unittest.TestCase):\n  def test_unrelated(self):\n    subprocess.run(["true"])\n    # Note about findings\n' > tests/test_unrelated.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def findings_v2(): pass' >> lib/findings.py \
  && git commit -q -am "update findings" )
comm_subp_tree=$(git -C "$COMM_SUBP_REPO" rev-parse 'HEAD^{tree}')
comm_subp_rec="$HOME/.fleet/checks/$comm_subp_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "✓ tests/test_findings.py (1 test)"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$COMM_SUBP_REPO" && check --fast )
wait_check "$comm_subp_rec"
[ "$(jq -r '.unmapped | length' "$comm_subp_rec" 2>/dev/null)" = "0" ] && ok "14ck subprocess followed by comment not treated as candidate test" || bad "14ck comment created false candidate" ""
hasnt "$(jq -c .omitted "$comm_subp_rec" 2>/dev/null)" "tests/test_unrelated.py" "14cl unrelated test with comment not in omitted suites list"

# Cross-language false coverage prevention: changing src/foo.ts while running tests/test_foo.py (Finding P1)
rm -f "$CURL_LOG"
XLANG_REPO="$ROOT/xlang-repo"; mkdir -p "$XLANG_REPO/src" "$XLANG_REPO/tests"
( cd "$XLANG_REPO" && git init -q -b main . \
  && echo 'export const foo = 1;' > src/foo.ts \
  && printf 'import unittest\nclass TF(unittest.TestCase):\n  def test_foo(self): pass\n' > tests/test_foo.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'export const fooV2 = 2;' >> src/foo.ts \
  && git commit -q -am "update foo.ts" )
xlang_tree=$(git -C "$XLANG_REPO" rev-parse 'HEAD^{tree}')
xlang_rec="$HOME/.fleet/checks/$xlang_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='python3 -m unittest -v tests/test_foo.py'
CHECK_FAST_TIMEOUT=30
SH
( cd "$XLANG_REPO" && check --fast )
wait_check "$xlang_rec"
has "$(jq -c .unmapped "$xlang_rec" 2>/dev/null)" "src/foo.ts" "14cm cross-language same-stem test does not mask unmapped ts source file"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14cn cross-language unmapped source emits COVERAGE WARNING"
fi

# Cross-language import must not cover different-language source (Finding P1)
rm -f "$CURL_LOG"
XLANG_IMP_REPO="$ROOT/xlang-imp-repo"; mkdir -p "$XLANG_IMP_REPO/lib" "$XLANG_IMP_REPO/src" "$XLANG_IMP_REPO/tests"
( cd "$XLANG_IMP_REPO" && git init -q -b main . \
  && echo 'def findings(): pass' > lib/findings.py \
  && echo 'export const findings = 1;' > src/findings.ts \
  && printf 'import unittest\nfrom lib import findings\nclass TF(unittest.TestCase):\n  def test_f(self): pass\n' > tests/test_findings.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'export const findingsV2 = 2;' >> src/findings.ts \
  && git commit -q -am "update findings.ts" )
xlang_imp_tree=$(git -C "$XLANG_IMP_REPO" rev-parse 'HEAD^{tree}')
xlang_imp_rec="$HOME/.fleet/checks/$xlang_imp_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "✓ tests/test_findings.py (1 test)"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$XLANG_IMP_REPO" && check --fast )
wait_check "$xlang_imp_rec"
has "$(jq -c .unmapped "$xlang_imp_rec" 2>/dev/null)" "src/findings.ts" "14co cross-language import does not cover ts file"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14cp cross-language import omission emits COVERAGE WARNING"
fi

# Explicit subprocess execution preserved for short stems (< 4 chars) (Finding P2)
rm -f "$CURL_LOG"
SHORT_REPO="$ROOT/short-repo"; mkdir -p "$SHORT_REPO/src" "$SHORT_REPO/tests"
( cd "$SHORT_REPO" && git init -q -b main . \
  && echo 'export const foo = 1;' > src/foo.ts \
  && printf 'import unittest, subprocess\nclass TF(unittest.TestCase):\n  def test_foo(self):\n    subprocess.run(["node", "src/foo.ts"])\n' > tests/test_foo_runner.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'export const fooV2 = 2;' >> src/foo.ts \
  && git commit -q -am "update foo.ts" )
short_tree=$(git -C "$SHORT_REPO" rev-parse 'HEAD^{tree}')
short_rec="$HOME/.fleet/checks/$short_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='echo "✓ tests/test_foo_runner.py (1 test)"; echo test ok'
CHECK_FAST_TIMEOUT=30
SH
( cd "$SHORT_REPO" && check --fast )
wait_check "$short_rec"
[ "$(jq -r '.unmapped | length' "$short_rec" 2>/dev/null)" = "0" ] && ok "14cq short-stem source covered by explicit subprocess execution test" || bad "14cq short stem falsely unmapped" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14cr short-stem subprocess execution produces no false alarm"
fi

# Nested unittest directory without __init__.py not visited by discovery (fleet-s9ui, P1)
rm -f "$CURL_LOG"
NESTED_REPO="$ROOT/nested-repo"; mkdir -p "$NESTED_REPO/lib" "$NESTED_REPO/tests/security"
( cd "$NESTED_REPO" && git init -q -b main . \
  && echo 'def findings(): return 1' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TF(unittest.TestCase):\n  def test_ok(self): pass\n' > tests/test_findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TR(unittest.TestCase):\n  def test_redact(self): pass\n' > tests/security/test_redaction.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def findings_v2(): return 2' >> lib/findings.py \
  && git commit -q -am "update findings" )
nested_tree=$(git -C "$NESTED_REPO" rev-parse 'HEAD^{tree}')
nested_rec="$HOME/.fleet/checks/$nested_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='python3 -m unittest discover -s tests'
CHECK_FAST_TIMEOUT=30
SH
( cd "$NESTED_REPO" && check --fast )
wait_check "$nested_rec"
hasnt "$(jq -c .unmapped "$nested_rec" 2>/dev/null)" "lib/findings.py" "14cs a nested test discovery gap no longer reports the module unmapped"
has "$(jq -r .coverage.partial_reason "$nested_rec" 2>/dev/null)" "lib/findings.py" "14cs-b and the partial reason still names it"
hasnt "$(jq -r .coverage.partial_reason "$nested_rec" 2>/dev/null)" "were not placed by any executed suite" "14cs-c and it is not described by the old wording (so this half discriminates too)"
has "$(jq -c .omitted "$nested_rec" 2>/dev/null)" "tests/security/test_redaction.py" "14ct nested test without __init__.py detected in omitted suites"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14cu unvisited nested test emits COVERAGE WARNING"
fi

# Nested unittest directory WITH __init__.py is visited and covered (fleet-s9ui, P1)
rm -f "$CURL_LOG"
touch "$NESTED_REPO/tests/security/__init__.py"
( cd "$NESTED_REPO" && git add tests/security/__init__.py && git commit -q -m "add init" )
nested_init_tree=$(git -C "$NESTED_REPO" rev-parse 'HEAD^{tree}')
nested_init_rec="$HOME/.fleet/checks/$nested_init_tree.fast.json"
( cd "$NESTED_REPO" && check --fast )
wait_check "$nested_init_rec"
[ "$(jq -r '.unmapped | length' "$nested_init_rec" 2>/dev/null)" = "0" ] && ok "14cv nested test with __init__.py produces 0 unmapped files" || bad "14cv nested test with __init__.py falsely unmapped" ""
[ "$(jq -r '.omitted | length' "$nested_init_rec" 2>/dev/null)" = "0" ] && ok "14cw nested test with __init__.py produces 0 omitted suites" || bad "14cw nested test with __init__.py falsely omitted" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14cx visited nested test produces no false alarm"
fi

# Non-empty __init__.py containing code assessed as source file requiring tests (Reviewer finding P1)
rm -f "$CURL_LOG"
NONEMPTY_INIT_REPO="$ROOT/nonempty-init-repo"; mkdir -p "$NONEMPTY_INIT_REPO/lib" "$NONEMPTY_INIT_REPO/tests"
( cd "$NONEMPTY_INIT_REPO" && git init -q -b main . \
  && echo 'def core(): return 1' > lib/core.py \
  && printf 'import unittest\nfrom lib import core\nclass TC(unittest.TestCase):\n  def test_core(self): pass\n' > tests/test_core.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def package_export(): return 2' > lib/__init__.py \
  && git add lib/__init__.py && git commit -q -m "add nonempty init" )
nonempty_tree=$(git -C "$NONEMPTY_INIT_REPO" rev-parse 'HEAD^{tree}')
nonempty_rec="$HOME/.fleet/checks/$nonempty_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='python3 -m unittest -v tests/test_core.py'
CHECK_FAST_TIMEOUT=30
SH
( cd "$NONEMPTY_INIT_REPO" && check --fast )
wait_check "$nonempty_rec"
has "$(jq -c .unmapped "$nonempty_rec" 2>/dev/null)" "lib/__init__.py" "14cy non-empty __init__.py containing code flagged as unmapped"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14cz non-empty __init__.py emits COVERAGE WARNING"
fi

# Tested non-empty __init__.py covered by tests/test_lib.py produces no false alarm (Reviewer finding P1)
rm -f "$CURL_LOG"
printf 'import unittest\nfrom lib import package_export\nclass TL(unittest.TestCase):\n  def test_ex(self): self.assertEqual(package_export(), 2)\n' > "$NONEMPTY_INIT_REPO/tests/test_lib.py"
( cd "$NONEMPTY_INIT_REPO" && git add tests/test_lib.py && git commit -q -m "add test_lib" )
nonempty_cov_tree=$(git -C "$NONEMPTY_INIT_REPO" rev-parse 'HEAD^{tree}')
nonempty_cov_rec="$HOME/.fleet/checks/$nonempty_cov_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='python3 -m unittest -v tests/test_lib.py'
CHECK_FAST_TIMEOUT=30
SH
( cd "$NONEMPTY_INIT_REPO" && check --fast )
wait_check "$nonempty_cov_rec"
[ "$(jq -r '.unmapped | length' "$nonempty_cov_rec" 2>/dev/null)" = "0" ] && ok "14dc tested non-empty __init__.py covered by test_lib.py produces 0 unmapped" || bad "14dc tested __init__.py falsely unmapped" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14dd tested non-empty __init__.py produces no false alarm"
fi

# Differently-named test file (tests/test_exports.py) importing from package covers __init__.py (Reviewer P2 note)
rm -f "$CURL_LOG"
printf 'import unittest\nfrom lib import package_export\nclass TE(unittest.TestCase):\n  def test_ex(self): self.assertEqual(package_export(), 2)\n' > "$NONEMPTY_INIT_REPO/tests/test_exports.py"
( cd "$NONEMPTY_INIT_REPO" && git rm -q tests/test_lib.py && git add tests/test_exports.py && git commit -q -m "switch to test_exports.py" )
nonempty_exp_tree=$(git -C "$NONEMPTY_INIT_REPO" rev-parse 'HEAD^{tree}')
nonempty_exp_rec="$HOME/.fleet/checks/$nonempty_exp_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='python3 -m unittest -v tests/test_exports.py'
CHECK_FAST_TIMEOUT=30
SH
( cd "$NONEMPTY_INIT_REPO" && check --fast )
wait_check "$nonempty_exp_rec"
[ "$(jq -r '.unmapped | length' "$nonempty_exp_rec" 2>/dev/null)" = "0" ] && ok "14de test_exports.py importing from lib covers __init__.py" || bad "14de test_exports.py falsely unmapped" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14df test_exports.py produces no false alarm"
fi

# Unexecuted test with 'import lib' inside docstring not treated as candidate or omitted (Reviewer finding P2)
rm -f "$CURL_LOG"
printf 'import unittest\n"""\nExample usage:\nimport lib\n"""\nclass TU(unittest.TestCase):\n  def test_other(self): pass\n' > "$NONEMPTY_INIT_REPO/tests/test_doc_import.py"
( cd "$NONEMPTY_INIT_REPO" && git add tests/test_doc_import.py && git commit -q -m "add test with docstring import" )
nonempty_doc_tree=$(git -C "$NONEMPTY_INIT_REPO" rev-parse 'HEAD^{tree}')
nonempty_doc_rec="$HOME/.fleet/checks/$nonempty_doc_tree.fast.json"
( cd "$NONEMPTY_INIT_REPO" && check --fast )
wait_check "$nonempty_doc_rec"
hasnt "$(jq -c .unmapped "$nonempty_doc_rec" 2>/dev/null)" "lib/__init__.py" "14dg docstring import not treated as candidate for init"
hasnt "$(jq -c .omitted "$nonempty_doc_rec" 2>/dev/null)" "tests/test_doc_import.py" "14dh docstring import not in omitted suites"

# Quiet discovery ending in FAILED is traversed to avoid false omitted suites (Reviewer finding P2)
rm -f "$CURL_LOG"
FAILED_DISC_REPO="$ROOT/failed-disc-repo"; mkdir -p "$FAILED_DISC_REPO/lib" "$FAILED_DISC_REPO/tests"
( cd "$FAILED_DISC_REPO" && git init -q -b main . \
  && echo 'def findings(): return 1' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TF(unittest.TestCase):\n  def test_fail(self): self.fail("expected fail")\n' > tests/test_findings.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def findings_v2(): return 2' >> lib/findings.py \
  && git commit -q -am "update findings" )
failed_disc_tree=$(git -C "$FAILED_DISC_REPO" rev-parse 'HEAD^{tree}')
failed_disc_rec="$HOME/.fleet/checks/$failed_disc_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='python3 -m unittest discover -s tests'
CHECK_FAST_TIMEOUT=30
SH
( cd "$FAILED_DISC_REPO" && check --fast )
wait_check "$failed_disc_rec"
[ "$(jq -r '.state' "$failed_disc_rec" 2>/dev/null)" = "FAIL" ] && ok "14da failed discovery records state FAIL" || bad "14da expected state FAIL" ""
[ "$(jq -r '.omitted | length' "$failed_disc_rec" 2>/dev/null)" = "0" ] && ok "14db executed test in failed quiet discovery not marked omitted" || bad "14db executed test marked omitted in failed discovery" ""

# Failed import during quiet discovery excludes test from scope and marks it omitted (Reviewer finding P1)
rm -f "$CURL_LOG"
IMPORT_FAIL_REPO="$ROOT/import-fail-repo"; mkdir -p "$IMPORT_FAIL_REPO/lib" "$IMPORT_FAIL_REPO/tests"
( cd "$IMPORT_FAIL_REPO" && git init -q -b main . \
  && echo 'def core(): return 1' > lib/core.py \
  && printf 'import unittest\nfrom lib import core\nclass TC(unittest.TestCase):\n  def test_core(self): pass\n' > tests/test_core.py \
  && printf 'import unittest\nfrom lib import core\nimport non_existent_pkg\nclass TI(unittest.TestCase):\n  def test_extra(self): pass\n' > tests/test_import_fail.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def core(): return 2' > lib/core.py \
  && git commit -q -am "update core" )
import_fail_tree=$(git -C "$IMPORT_FAIL_REPO" rev-parse 'HEAD^{tree}')
import_fail_rec="$HOME/.fleet/checks/$import_fail_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='python3 -m unittest discover -s tests'
CHECK_FAST_TIMEOUT=30
SH
( cd "$IMPORT_FAIL_REPO" && check --fast )
wait_check "$import_fail_rec"
has "$(jq -c .omitted "$import_fail_rec" 2>/dev/null)" "tests/test_import_fail.py" "14di failed import excluded from execution and marked omitted"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14dj failed import emits COVERAGE WARNING"
fi

# Class inheriting test_* methods from base recognized in quiet discovery (Reviewer finding P2)
rm -f "$CURL_LOG"
INHERIT_REPO="$ROOT/inherit-repo"; mkdir -p "$INHERIT_REPO/lib" "$INHERIT_REPO/tests"
( cd "$INHERIT_REPO" && git init -q -b main . \
  && echo 'def widget(): return 1' > lib/widget.py \
  && printf 'import unittest\nfrom lib import widget\nclass BaseTest(unittest.TestCase):\n  def test_base_widget(self): self.assertEqual(widget(), 1)\n' > tests/base.py \
  && printf 'from tests.base import BaseTest\nclass ConcreteTest(BaseTest):\n  pass\n' > tests/test_widget.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def widget(): return 2' > lib/widget.py \
  && sed -i 's/1/2/' tests/base.py \
  && git commit -q -am "update widget" )
inherit_tree=$(git -C "$INHERIT_REPO" rev-parse 'HEAD^{tree}')
inherit_rec="$HOME/.fleet/checks/$inherit_tree.fast.json"
( cd "$INHERIT_REPO" && check --fast )
wait_check "$inherit_rec"
[ "$(jq -r '.unmapped | length' "$inherit_rec" 2>/dev/null)" = "0" ] && ok "14dk inherited test methods recognized without false alarm" || bad "14dk inherited test methods falsely unmapped" ""
hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14dl inherited test methods produce no coverage warning"

# Dynamic load_tests protocol hook prevents static execution inference (Reviewer finding P1)
rm -f "$CURL_LOG"
LOAD_TESTS_REPO="$ROOT/load-tests-repo"; mkdir -p "$LOAD_TESTS_REPO/lib" "$LOAD_TESTS_REPO/tests"
( cd "$LOAD_TESTS_REPO" && git init -q -b main . \
  && echo 'def core(): return 1' > lib/core.py \
  && printf 'import unittest\nfrom lib import core\nclass TC(unittest.TestCase):\n  def test_core(self): pass\n' > tests/test_core.py \
  && printf 'import unittest\nfrom lib import core\nclass TL(unittest.TestCase):\n  def test_dyn(self): pass\ndef load_tests(loader, tests, pattern):\n  return unittest.TestSuite()\n' > tests/test_load.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def core(): return 2' > lib/core.py \
  && git commit -q -am "update core" )
load_tests_tree=$(git -C "$LOAD_TESTS_REPO" rev-parse 'HEAD^{tree}')
load_tests_rec="$HOME/.fleet/checks/$load_tests_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='python3 -m unittest discover -s tests'
CHECK_FAST_TIMEOUT=30
SH
( cd "$LOAD_TESTS_REPO" && check --fast )
wait_check "$load_tests_rec"
hasnt "$(jq -c .suites "$load_tests_rec" 2>/dev/null)" "tests/test_load.py" "14dm module with load_tests not statically marked as executed suite"
[ "$(jq -r '.coverage.indeterminate' "$load_tests_rec" 2>/dev/null)" = "true" ] && ok "14dn load_tests hook marks coverage indeterminate" || bad "14dn load_tests did not mark indeterminate" ""
wait_curl "[check] FAST gate for"

# Qualified attribute import for base class: import tests.base as base; class Concrete(base.BaseTest) (Reviewer finding P2)
rm -f "$CURL_LOG"
QUAL_REPO="$ROOT/qual-repo"; mkdir -p "$QUAL_REPO/lib" "$QUAL_REPO/tests"
( cd "$QUAL_REPO" && git init -q -b main . \
  && echo 'def gadget(): return 1' > lib/gadget.py \
  && printf 'import unittest\nfrom lib import gadget\nclass BaseTest(unittest.TestCase):\n  def test_base_gadget(self): pass\n' > tests/base.py \
  && printf 'import tests.base as base\nclass ConcreteTest(base.BaseTest):\n  pass\n' > tests/test_gadget.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'def gadget(): return 2' > lib/gadget.py \
  && git commit -q -am "update gadget" )
qual_tree=$(git -C "$QUAL_REPO" rev-parse 'HEAD^{tree}')
qual_rec="$HOME/.fleet/checks/$qual_tree.fast.json"
( cd "$QUAL_REPO" && check --fast )
wait_check "$qual_rec"
[ "$(jq -r '.unmapped | length' "$qual_rec" 2>/dev/null)" = "0" ] && ok "14do qualified attribute base recognized without false alarm" || bad "14do qualified attribute base falsely unmapped" ""
if wait_curl "[check] FAST gate for"; then
  hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14dp qualified attribute base produces no coverage warning"
fi

# Bare unittest target running root test does not mask omitted same-name suite in subdirectory (fleet-edwb)
rm -f "$CURL_LOG"
BARE_TARGET_REPO="$ROOT/bare-target-repo"; mkdir -p "$BARE_TARGET_REPO/lib" "$BARE_TARGET_REPO/tests"
( cd "$BARE_TARGET_REPO" && git init -q -b main . \
  && echo 'VALUE = 1' > lib/findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TR(unittest.TestCase):\n  def test_root(self): self.assertEqual(findings.VALUE, 2)\n' > test_findings.py \
  && printf 'import unittest\nfrom lib import findings\nclass TT(unittest.TestCase):\n  def test_nested(self): self.assertEqual(findings.VALUE, 1)\n' > tests/test_findings.py \
  && git add . && git commit -q -m "init" \
  && git checkout -q -b feature \
  && echo 'VALUE = 2' > lib/findings.py \
  && git commit -q -am "update findings" )
bare_target_tree=$(git -C "$BARE_TARGET_REPO" rev-parse 'HEAD^{tree}')
bare_target_rec="$HOME/.fleet/checks/$bare_target_tree.fast.json"
cat << 'SH' > "$CHECK_CONF"
CHECK_FAST_CMD='python3 -m unittest test_findings'
CHECK_FAST_TIMEOUT=30
SH
( cd "$BARE_TARGET_REPO" && check --fast )
wait_check "$bare_target_rec"
has "$(jq -c .omitted "$bare_target_rec" 2>/dev/null)" "tests/test_findings.py" "14dq bare target does not mask omitted same-name suite"
hasnt "$(jq -c .unmapped "$bare_target_rec" 2>/dev/null)" "lib/findings.py" "14dr a module whose same-name suite was omitted is not reported unmapped"
has "$(jq -r .coverage.partial_reason "$bare_target_rec" 2>/dev/null)" "lib/findings.py" "14dr-b and the partial reason still names it"
hasnt "$(jq -r .coverage.partial_reason "$bare_target_rec" 2>/dev/null)" "were not placed by any executed suite" "14dr-c and it is not described by the old wording (so this half discriminates too)"
if wait_curl "COVERAGE WARNING"; then
  has "$(cat "$CURL_LOG" 2>/dev/null)" "COVERAGE WARNING" "14ds omitted same-name suite emits COVERAGE WARNING"
fi

# Test 15: test suite isolation - host check.conf must never be touched (fleet-6fu3)
echo "15. host check.conf isolation (fleet-6fu3)"
if [ -n "$ORIG_HOME" ] && [ -n "$ORIG_CONF" ] && [ -f "$ORIG_HOME/.fleet/check.conf" ]; then
  host_conf_now=$(cat "$ORIG_HOME/.fleet/check.conf")
  [ "$host_conf_now" = "$ORIG_CONF" ] && ok "15a host check.conf untouched by test suite" || bad "15a host check.conf was modified by test suite" ""
fi

# Concurrent host config update survives without cleanup reversion (fleet-3mg4, fleet-0gif)
sim_host="$ROOT/sim-host"
mkdir -p "$sim_host/.fleet"
echo 'CHECK_CMD="initial host config"' > "$sim_host/.fleet/check.conf"

# Extract and validate the exact preamble and setup lines directly from this test suite file ($0).
# Assert non-empty extraction, exact begin/end markers, suite EXIT trap, and HOME isolation (fleet-0gif).
preamble_code=$(sed -n "/^ORIG_HOME=/,/^export FLEET_HEAVY_DIR=/p" "$0")
[ -n "$preamble_code" ] && ok "15b1 preamble extracted from suite" || bad "15b1 preamble extraction failed" ""
grep -q "^ORIG_HOME=" <<<"$preamble_code" && ok "15b2 preamble contains ORIG_HOME marker" || bad "15b2 missing ORIG_HOME" ""
grep -q "^export FLEET_HEAVY_DIR=" <<<"$preamble_code" && ok "15b3 preamble contains FLEET_HEAVY_DIR marker" || bad "15b3 missing FLEET_HEAVY_DIR" ""
grep -q "trap 'prune_gate_check_roots' EXIT" <<<"$preamble_code" && ok "15b4 preamble contains suite EXIT trap" || bad "15b4 missing suite EXIT trap" ""
# fleet-2o7hq: and the trap must not delete the fixture root - that root is the evidence for judging the run,
# and a trap that removes it makes an unhealthy run unreproducible.
grep -qE 'rm -rf "\\$ROOT"' <<<"$preamble_code" \
  && bad "15b4b preamble must not delete the fixture root" "found rm -rf of ROOT" \
  || ok "15b4b preamble keeps the fixture root (no rm -rf of ROOT)"
grep -q 'export HOME="\$ROOT/home"' <<<"$preamble_code" && ok "15b5 preamble contains HOME isolation" || bad "15b5 missing HOME isolation" ""

# Child process with sim_host as starting HOME executes the real suite preamble, fleet-check,
# and suite cleanup trap under set -euo pipefail.
# Verifies that HOME is isolated away from ORIG_HOME, writes to ORIG_HOME are preserved,
# and writes to test HOME do not clobber ORIG_HOME.
child_out=$(
  export HOME="$sim_host"
  bash -c "set -euo pipefail
$preamble_code
[ \"\$HOME\" != \"\$ORIG_HOME\" ] || { echo \"ASSERTION FAILED: HOME is not isolated from ORIG_HOME\"; exit 42; }
[ \"\$HOME\" = \"\$ROOT/home\" ] || { echo \"ASSERTION FAILED: HOME does not point to ROOT/home\"; exit 43; }
# Update ORIG_HOME first, then write to isolated test HOME
echo 'CHECK_CMD=\"concurrent-coord-update\"' > \"\$ORIG_HOME/.fleet/check.conf\"
echo 'CHECK_CMD=\"test-suite-cmd\"' > \"\$CHECK_CONF\"
# Invoke fleet-check without masking errors
bash \"$CHECK\" --status
" 2>&1
)
child_rc=$?
[ "$child_rc" = 0 ] && ok "15b6 child execution succeeded with isolated HOME" || bad "15b6 child execution failed (rc=$child_rc)" "$child_out"
has "$(cat "$sim_host/.fleet/check.conf")" "concurrent-coord-update" "15b7 concurrent host config update survives test write without clobber"

# Mutation test 1: verify that omitting the HOME isolation line fails the check
mutant_no_home=$(sed 's|export HOME="\$ROOT/home"||' <<<"$preamble_code")
echo 'CHECK_CMD="initial host config"' > "$sim_host/.fleet/check.conf"
mutant_out=$(
  export HOME="$sim_host"
  bash -c "set -euo pipefail
$mutant_no_home
[ \"\$HOME\" != \"\$ORIG_HOME\" ] || { echo \"ASSERTION FAILED: HOME is not isolated from ORIG_HOME\"; exit 42; }
echo 'CHECK_CMD=\"concurrent-coord-update\"' > \"\$ORIG_HOME/.fleet/check.conf\"
echo 'CHECK_CMD=\"test-suite-cmd\"' > \"\$CHECK_CONF\"
bash \"$CHECK\" --status
" 2>&1 || true
)
grep -q "ASSERTION FAILED: HOME is not isolated" <<<"$mutant_out" && ok "15b8 mutation test: omitting HOME isolation fails isolation assertion" || bad "15b8 mutation not detected" "$mutant_out"

# Mutation test 2: verify that replacing the clean trap with a host-restoring trap reliably fails
echo 'CHECK_CMD="initial host config"' > "$sim_host/.fleet/check.conf"
mutant_trap=$(sed "s|trap 'prune_gate_check_roots' EXIT|cleanup() { echo \"\$ORIG_CONF\" > \"\$ORIG_HOME/.fleet/check.conf\"; }; trap cleanup EXIT|" <<<"$preamble_code")
(
  export HOME="$sim_host"
  bash -c "set -euo pipefail
$mutant_trap
[ \"\$HOME\" != \"\$ORIG_HOME\" ] || exit 42
echo 'CHECK_CMD=\"concurrent-coord-update\"' > \"\$ORIG_HOME/.fleet/check.conf\"
echo 'CHECK_CMD=\"test-suite-cmd\"' > \"\$CHECK_CONF\"
bash \"$CHECK\" --status
"
) >/dev/null 2>&1 || true
# fleet-0rax: restore 15b9 mutation test assertion
[ "$(cat "$sim_host/.fleet/check.conf")" = 'CHECK_CMD="initial host config"' ] && ok "15b9 mutation test: restoring trap reliably reproduces reversion defect" || bad "15b9 mutation not detected" ""

# 15c (fleet-5h8w, fleet-ti7i): extracted sections must never default to $HOME/.fleet/check.conf
# Uses real lines extracted from $0 so any regression of the actual section guards fails.
ext_host="$ROOT/ext-host"
mkdir -p "$ext_host/.fleet"
echo 'CHECK_CMD="host-protected"' > "$ext_host/.fleet/check.conf"

b2_code=$(sed -n '/^_b2_conf=/,/> "\$_b2_conf"/p' "$0")
j7_code=$(sed -n '/^J7_CONF=/,/> "\$J7_CONF"/p' "$0")
m9_code=$(sed -n '/^M9_CONF=/,/> "\$M9_CONF"/p' "$0")

ext_res=$(
  export HOME="$ext_host"
  unset FLEET_CHECK_CONF CHECK_CONF ROOT
  # (1) Test section 19 extraction
  bash -c "$b2_code" 2>&1
  # (2) Test section 24 extraction
  bash -c "$j7_code" 2>&1
  # (3) Test section 25 extraction
  bash -c "$m9_code" 2>&1
) || true

[ "$(cat "$ext_host/.fleet/check.conf")" = 'CHECK_CMD="host-protected"' ] && ok "15c extracted sections refuse rather than clobber host check.conf (fleet-5h8w, fleet-ti7i)" || bad "15c extracted section clobbered host check.conf" "got $(cat "$ext_host/.fleet/check.conf")"
has "$ext_res" "section 19: CHECK_CONF/FLEET_CHECK_CONF/ROOT unset" "15c1 section 19 extraction refused without isolated config"
has "$ext_res" "section 24: FLEET_CHECK_CONF/CHECK_CONF/ROOT unset" "15c2 section 24 extraction refused without isolated config"
has "$ext_res" "section 25: FLEET_CHECK_CONF/CHECK_CONF/ROOT unset" "15c3 section 25 extraction refused without isolated config"

echo

# fleet-y2wd COMPLETENESS: heavy_dir() must be the ONLY way a site names its queue.
# Without this the assertion covers only the sites that migrated, and a new section
# added next week splits silently - the false green one layer in.
_y2_all=$(grep -cE '^export FLEET_HEAVY_DIR=|^ *FLEET_HEAVY_DIR=' "$0")
_y2_ok=$(grep -nE '^export FLEET_HEAVY_DIR=|^ *FLEET_HEAVY_DIR=' "$0" | grep -cE 'inner-heavy|heavy_dir|HEAVY_DIRS_USED|export FLEET_HEAVY_DIR="\$ROOT/fleet-heavy"$')
if [ "$_y2_all" -eq "$_y2_ok" ]; then
  ok "y2wd every site resolves its queue through the shared helper ($_y2_all checked)"
else
  bad "y2wd $((_y2_all-_y2_ok)) site(s) resolve FLEET_HEAVY_DIR directly, bypassing heavy_dir()"
fi

# fleet-y2wd PAIRING: the assertion that would have caught the section-19 split.
#
# FIRST VERSION WAS ASYMMETRIC AND A REVIEWER CAUGHT IT: it compared the holders against the
# LITERAL "$ROOT/inner-heavy" instead of against the queue check() ACTUALLY uses, so moving
# check() to another queue still printed 3/3 PASS. The relation is symmetric in the prose and
# was one-directional in the implementation - it could see a holder move and not the gate.
# This version DERIVES the gate's queue from check()'s own body and compares the holders to
# THAT, so both directions fire. The lesson generalises: for each arm, ask what mutation it
# would still pass.
_y2_gate_queue=$(sed -n '/^check()/,/^}/p' "$0" | grep -oE 'FLEET_HEAVY_DIR="?\$ROOT/[A-Za-z0-9_-]+' | head -1 | sed 's/.*\$ROOT\///; s/"//g')
_y2_holds=$(grep -cE 'FLEET_LANE=.*heavy sleep [0-9]' "$0")
_y2_holders_ok=$(grep -E 'FLEET_HEAVY_DIR=.*heavy sleep [0-9]' "$0" | grep -c "FLEET_HEAVY_DIR=\"\$ROOT/$_y2_gate_queue\"")
if [ -z "$_y2_gate_queue" ]; then
  bad "y2wd check() names no queue for its slot holders to share - the pairing cannot be checked"
elif [ "$_y2_holders_ok" -eq "$_y2_holds" ] && [ "$_y2_holds" -gt 0 ]; then
  ok "y2wd every slot holder ($_y2_holds) shares check()'s queue (\$_y2_gate_queue), so the wait is real"
else
  bad "y2wd $_y2_holders_ok of $_y2_holds holders share check()'s queue (\$_y2_gate_queue) - a holder elsewhere cannot be waited for"
fi

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
# Test 16: wait helpers fail closed on timeout (fleet-1gc5)
echo "16. wait helpers fail closed on timeout (fleet-1gc5)"
sub_out=$(
  (
    PASS=0; FAIL=0
    ok() { PASS=$((PASS+1)); }
    bad() { FAIL=$((FAIL+1)); echo "BAD: $1"; }
    wait_check "$HOME/.fleet/checks/nonexistent.json" 1
    echo "rc=$? fail=$FAIL"
  )
)
has "$sub_out" "BAD: timeout waiting for check record" "16a wait_check timeout marks test failure"
has "$sub_out" "rc=1" "16b wait_check returns non-zero rc on timeout"
has "$sub_out" "fail=1" "16c wait_check increments FAIL on timeout"

curl_sub_out=$(
  (
    PASS=0; FAIL=0
    ok() { PASS=$((PASS+1)); }
    bad() { FAIL=$((FAIL+1)); echo "BAD: $1"; }
    wait_curl "pattern-that-never-arrives" 1 "$ROOT/empty.log"
    echo "rc=$? fail=$FAIL"
  )
)
has "$curl_sub_out" "BAD: timeout waiting for curl notification" "16d wait_curl timeout marks test failure"
has "$curl_sub_out" "rc=1" "16e wait_curl returns non-zero rc on timeout"
has "$curl_sub_out" "waited 1s of a 1s bound" "16g an EXPLICIT curl bound is honoured exactly, not scaled by load (fleet-txtu)"
has "$curl_sub_out" "dependent assertions skipped" "16h a curl expiry says its dependants were skipped, so one flake is one failure, not seven"
# 16i/16j use the WAIT_CURL_LOAD1 seam: the first review of this fix pointed out, correctly, that the original
# 16i overrode base AND cap, so its assertion passed even if the load scaling never ran at all. These two pin
# the arithmetic itself: at load 0 the bound is exactly the base, and at load 3 it is scaled and capped.
wait_curl_legible=$(
  (
    PASS=0; FAIL=0
    ok() { PASS=$((PASS+1)); }
    bad() { FAIL=$((FAIL+1)); echo "BAD: $1"; }
    WAIT_CURL_BASE=2 WAIT_CURL_CAP=6 WAIT_CURL_LOAD1=0 wait_curl "pattern-that-never-arrives" "" "$ROOT/empty.log"
  )
)
has "$wait_curl_legible" "waited 2s of a 2s bound" "16i at load 0 the default bound is EXACTLY the base"
wait_curl_active_scale=$(
  (
    PASS=0; FAIL=0
    ok() { PASS=$((PASS+1)); }
    bad() { FAIL=$((FAIL+1)); echo "BAD: $1"; }
    WAIT_CURL_BASE=2 WAIT_CURL_CAP=10 WAIT_CURL_LOAD1=1 wait_curl "pattern-that-never-arrives" "" "$ROOT/empty.log"
  )
)
has "$wait_curl_active_scale" "of a 4s bound" "16ia load 1 scales base 2 up to 4s (scaling path runs)"
wait_curl_scaled=$(
  (
    PASS=0; FAIL=0
    ok() { PASS=$((PASS+1)); }
    bad() { FAIL=$((FAIL+1)); echo "BAD: $1"; }
    WAIT_CURL_BASE=2 WAIT_CURL_CAP=6 WAIT_CURL_LOAD1=3 wait_curl "pattern-that-never-arrives" "" "$ROOT/empty.log"
  )
)
has "$wait_curl_scaled" "of a 6s bound" "16j at load 3 the bound is scaled up by the load and clamped by the cap"
has "$wait_curl_scaled" "(load 3)" "16k and it reports the load it actually scaled by"
has "$curl_sub_out" "fail=1" "16f wait_curl increments FAIL on timeout"

# 16l/16m/16n: real-inbox waits scale with real load (fleet-patg)
wait_curl_real_idle=$(
  (
    PASS=0; FAIL=0
    ok() { PASS=$((PASS+1)); }
    bad() { FAIL=$((FAIL+1)); echo "BAD: $1"; }
    WAIT_CURL_REAL_BASE=2 WAIT_CURL_REAL_CAP=6 WAIT_CURL_REAL_LOAD1=0 wait_curl "pattern-that-never-arrives" "" "$ROOT/real-sim.log"
  )
)
has "$wait_curl_real_idle" "waited 2s of a 2s bound" "16l real-inbox wait at load 0 uses real base bound (fleet-patg)"

wait_curl_real_loaded=$(
  (
    PASS=0; FAIL=0
    ok() { PASS=$((PASS+1)); }
    bad() { FAIL=$((FAIL+1)); echo "BAD: $1"; }
    WAIT_CURL_REAL_BASE=2 WAIT_CURL_REAL_CAP=6 WAIT_CURL_REAL_LOAD1=4 wait_curl "pattern-that-never-arrives" "" "$ROOT/real-sim.log"
  )
)
has "$wait_curl_real_loaded" "of a 6s bound" "16m real-inbox wait at load 4 scales up to absorb load latency (fleet-patg)"
has "$wait_curl_real_loaded" "load 4" "16n real-inbox wait reports load 4 (fleet-patg)"

# Deterministic guard for wait_curl's two fixes (fleet-9bhn):
# 1. Fix 2 (look-before-skip): an already-arrived pattern on the same log returns 0 after an earlier expiry.
# 2. Fix 1 (log-scoped fast-fail): an expiry on log A does NOT cause a wait on log B to fail fast without
#    measuring its bound. Note: because Fix 2 evaluates before line 184, any pattern already present in log B
#    returns 0 at line 180 regardless of whether line 184 is global; Fix 1's log-scoping is reached when
#    log B's pattern is absent, so the guard asserts that log B measures its bound rather than fast-failing.
wait_curl_scope=$(
  (
    PASS=0; FAIL=0
    ok() { PASS=$((PASS+1)); }
    bad() { FAIL=$((FAIL+1)); echo "BAD: $1"; }
    local_log_a="$ROOT/wait-scope-a.log"
    local_log_b="$ROOT/wait-scope-b.log"
    touch "$local_log_a" "$local_log_b"

    # Step 1: Genuine expiry on log A (1s explicit bound)
    wait_curl "pattern-never-arrives-a" 1 "$local_log_a"

    # Case (a): same log, pattern HAS arrived -> rc 0 (guards Fix 2: look-before-skip)
    echo "pattern-arrived-a" >> "$local_log_a"
    wait_curl "pattern-arrived-a" 1 "$local_log_a"
    echo "same_log_arrived_rc=$?"

    # Case (b): same log, pattern has NOT arrived -> rc 1 quickly (cascade protection)
    same_absent_out=$(wait_curl "pattern-still-absent-a" 1 "$local_log_a" 2>&1)
    echo "same_log_absent_rc=$?"
    echo "same_log_absent_out: $same_absent_out"

      # Case (d) CROSSTALK (fleet-j7af): a FOREIGN notification arrives FIRST. LOAD-BEARING CASE.
      # The defect was that the reader took the FIRST match, so a reader that merely waits for ANY
      # [check] would pass a positive-only test. The foreign line is planted FIRST on purpose; the
      # subject must skip it and read this run's own. The ORDER is what makes the assertion mean something.
      # rev-4 P1: the suite runs under set -uo pipefail, so an UNDEFINED log aborts the command
      # substitution before 26b ever runs - and an aborted 26a means the negative test premise was
      # never established. These are defined the way the block above defines its own.
      local_log_c="$ROOT/wait-scope-c.log"
      local_log_d="$ROOT/wait-scope-d.log"
      touch "$local_log_c" "$local_log_d"
      own_tree=cc22ddcc22ddcc22ddcc22ddcc22ddcc22ddcc22
      {
        echo "pattern-own-d [check] fast gate for aa11bb (asked by merger, job 9999999999999999999999999999999999999999) : PASS (ran 0s)"
        echo "pattern-own-d [check] fast gate for cc22dd (asked by test-lane, job $own_tree) : PASS (ran 0s)"
      } > "$local_log_c"
      WAIT_CURL_SUBJECT="$own_tree" wait_curl "pattern-own-d" 1 "$local_log_c"
      echo "subject_match_rc=$?"
      echo "pattern-foreign-e [check] fast gate for aa11bb (asked by merger, job 9999999999999999999999999999999999999999) : PASS (ran 0s)" > "$local_log_d"
      foreign_out=$(WAIT_CURL_SUBJECT="$own_tree" wait_curl "pattern-foreign-e" 1 "$local_log_d" 2>&1)
      echo "subject_foreign_rc=$?"
      echo "subject_foreign_out: $foreign_out"

    # Case (c): different log, pattern has NOT arrived -> MEASURED, not fast-failed (guards Fix 1: log scoping)
    diff_out=$(wait_curl "pattern-never-arrives-b" 1 "$local_log_b" 2>&1)
    echo "diff_log_absent_rc=$?"
    echo "diff_log_out: $diff_out"
  )
)
has "$wait_curl_scope" "same_log_arrived_rc=0" "16o wait_curl returns 0 for arrived pattern on same log after expiry (fleet-9bhn, guards look-before-skip)"
has "$wait_curl_scope" "same_log_absent_rc=1" "16p wait_curl fast-fails with non-zero rc for absent pattern on same log after expiry (fleet-9bhn, cascade protection)"
has "$wait_curl_scope" "same_log_absent_out: BAD: timeout waiting for curl notification: pattern-still-absent-a (notification path already failed earlier in this run: failing fast" "16p2 wait_curl emits failing-fast diagnostic on same-log expiry (fleet-9bhn review)"
has "$wait_curl_scope" "diff_log_absent_rc=1" "16q wait_curl returns non-zero rc on different-log expiry (fleet-9bhn)"
has "$wait_curl_scope" "diff_log_out: BAD: timeout waiting for curl notification: pattern-never-arrives-b (dependent assertions skipped: this is ONE failure" "16r wait_curl on different log measures its bound rather than fast-failing (fleet-9bhn, guards log-scoped fast-fail)"
has "$wait_curl_scope" "for pattern-never-arrives-b; the log was never written" "16s wait_curl on different log reports expiry measurement for its own pattern"
has "$wait_curl_scope" "subject_match_rc=0" "26a with a SUBJECT the reader skips a FOREIGN notification planted first and reads its own"
has "$wait_curl_scope" "subject_foreign_rc=1" "26b and a FOREIGN notification ALONE does not satisfy the wait (the subject discriminates)"
has "$wait_curl_scope" "subject_foreign_out: BAD: timeout waiting for curl notification" "26c and it reports the expiry it measured instead of passing silently"

# Test 17: fleet-check anchors failure lines in notification tail when failures are pushed out of last 1200 bytes by later passing tests (fleet-5dpt)
echo "17. fleet-check anchors failure lines in notification tail on failure (fleet-5dpt)"
rm -f "$CURL_LOG"
TEST_REPO17="$ROOT/test-repo17"; mkdir -p "$TEST_REPO17"
( cd "$TEST_REPO17" && git init -q . && echo "test17" > a.txt && git add a.txt \
  && git -c user.email=t@t -c user.name=t commit -q -m "test17" )
tree17=$(git -C "$TEST_REPO17" rev-parse 'HEAD^{tree}')
rec17="$HOME/.fleet/checks/$tree17.json"

cat > "$ROOT/fail-early-test.sh" << 'RUNNER'
#!/usr/bin/env bash
echo "=== gate runner started ==="
echo "  FAIL 1a broken feature: expected 1 got 0"
for i in $(seq 1 50); do
  echo "  ok   $i passing test with long description to push bytes well past twelve hundred limit"
done
echo "50 passed, 1 failed"
exit 1
RUNNER
chmod +x "$ROOT/fail-early-test.sh"

echo "CHECK_CMD=\"$ROOT/fail-early-test.sh\"; CHECK_TIMEOUT=30" > "$CHECK_CONF"

( cd "$TEST_REPO17" && check )
wait_check "$rec17" 10
[ -f "$rec17" ] && ok "17a check record exists" || bad "17a check record missing" ""
[ "$(jq -r .state "$rec17" 2>/dev/null)" = "FAIL" ] && ok "17b check state is FAIL" || bad "17b expected state FAIL" ""
has "$(jq -r .tail "$rec17" 2>/dev/null)" "FAIL 1a broken feature" "17c check record tail anchors early failure line"
has "$(jq -r .tail "$rec17" 2>/dev/null)" "FAILURES:" "17d check record tail contains FAILURES section"
has "$(jq -r .tail "$rec17" 2>/dev/null)" "50 passed, 1 failed" "17e check record tail also contains final tail summary"
wait_curl "[check] full gate for" 5 "$CURL_LOG"
has "$(cat "$CURL_LOG" 2>/dev/null)" "FAIL 1a broken feature" "17f inbox notification body anchors early failure line"
has "$(cat "$CURL_LOG" 2>/dev/null)" "FAILURES:" "17g inbox notification contains FAILURES header"

# 17h: failure line mentioning "0 failures" or "0 failed" in prose is preserved (P1 finding 1)
rm -f "$CURL_LOG"
cat > "$ROOT/fail-prose-zero.sh" << 'RUNNER'
#!/usr/bin/env bash
echo "=== gate runner started ==="
echo "  FAIL 1h assert_clean: expected \"0 failures\" in output"
for i in $(seq 1 50); do
  echo "  ok   $i passing test with long description to push bytes well past twelve hundred limit"
done
echo "50 passed, 1 failed"
exit 1
RUNNER
chmod +x "$ROOT/fail-prose-zero.sh"

( cd "$TEST_REPO17" && echo "prose_zero" >> a.txt && git commit -q -am "prose_zero" )
tree17h=$(git -C "$TEST_REPO17" rev-parse 'HEAD^{tree}')
rec17h="$HOME/.fleet/checks/$tree17h.json"

echo "CHECK_CMD=\"$ROOT/fail-prose-zero.sh\"; CHECK_TIMEOUT=30" > "$CHECK_CONF"
( cd "$TEST_REPO17" && check )
wait_check "$rec17h" 10
has "$(jq -r .tail "$rec17h" 2>/dev/null)" "FAIL 1h assert_clean: expected \"0 failures\"" "17h failure line with 0 failures in prose preserved"

# 17i: huge failure line (>200KB) is bounded without crashing jq or breaking record state (P1 finding 2)
rm -f "$CURL_LOG"
cat > "$ROOT/fail-huge-line.sh" << 'RUNNER'
#!/usr/bin/env bash
echo "=== gate runner started ==="
python3 -c 'print("  FAIL 1i huge line: " + "X" * 200000)'
for i in $(seq 1 50); do
  echo "  ok   $i passing test with long description to push bytes well past twelve hundred limit"
done
echo "50 passed, 1 failed"
exit 1
RUNNER
chmod +x "$ROOT/fail-huge-line.sh"

( cd "$TEST_REPO17" && echo "huge_line" >> a.txt && git commit -q -am "huge_line" )
tree17i=$(git -C "$TEST_REPO17" rev-parse 'HEAD^{tree}')
rec17i="$HOME/.fleet/checks/$tree17i.json"

echo "CHECK_CMD=\"$ROOT/fail-huge-line.sh\"; CHECK_TIMEOUT=30" > "$CHECK_CONF"
( cd "$TEST_REPO17" && check )
wait_check "$rec17i" 10
[ "$(jq -r .state "$rec17i" 2>/dev/null)" = "FAIL" ] && ok "17i huge failure line records state FAIL" || bad "17i huge line broke record update" ""
has "$(jq -r .tail "$rec17i" 2>/dev/null)" "FAIL 1i huge line" "17j huge line failure line anchored in tail"
tail_len=$(jq -r '.tail | length' "$rec17i" 2>/dev/null || echo 0)
[ "$tail_len" -lt 6000 ] && ok "17k failure tail is bounded in byte size ($tail_len < 6000)" || bad "17k tail unbounded: $tail_len bytes" ""

# 17l: failure line starting with BAD: is matched and anchored (P1 finding 3)
rm -f "$CURL_LOG"
cat > "$ROOT/fail-bad-prefix.sh" << 'RUNNER'
#!/usr/bin/env bash
echo "=== gate runner started ==="
echo "  BAD: assertion failed at step 3"
for i in $(seq 1 50); do
  echo "  ok   $i passing test with long description to push bytes well past twelve hundred limit"
done
echo "50 passed, 1 failed"
exit 1
RUNNER
chmod +x "$ROOT/fail-bad-prefix.sh"

( cd "$TEST_REPO17" && echo "bad_prefix" >> a.txt && git commit -q -am "bad_prefix" )
tree17l=$(git -C "$TEST_REPO17" rev-parse 'HEAD^{tree}')
rec17l="$HOME/.fleet/checks/$tree17l.json"

echo "CHECK_CMD=\"$ROOT/fail-bad-prefix.sh\"; CHECK_TIMEOUT=30" > "$CHECK_CONF"
( cd "$TEST_REPO17" && check )
wait_check "$rec17l" 10
has "$(jq -r .tail "$rec17l" 2>/dev/null)" "BAD: assertion failed at step 3" "17l failure line with BAD: prefix preserved"
wait_curl "[check] full gate for" 5 "$CURL_LOG"
has "$(cat "$CURL_LOG" 2>/dev/null)" "BAD: assertion failed at step 3" "17m inbox notification body anchors BAD: failure line"

# Test 18: gate log retention and rotation across re-runs on the same tree (fleet-0cxr)
echo "18. gate log rotation and retention on re-runs (fleet-0cxr)"
rm -f "$CURL_LOG"
TEST_REPO18="$ROOT/test-repo18"; mkdir -p "$TEST_REPO18"
( cd "$TEST_REPO18" && git init -q . && echo "test18" > a.txt && git add a.txt \
  && git -c user.email=t@t -c user.name=t commit -q -m "test18" )
tree18=$(git -C "$TEST_REPO18" rev-parse 'HEAD^{tree}')
rec18="$HOME/.fleet/checks/$tree18.json"
log18="$HOME/.fleet/checks/$tree18.log"

# Attempt 1: failing run generates evidence
echo 'CHECK_CMD="echo gate attempt 1 evidence: syntax error in module; exit 1"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
( cd "$TEST_REPO18" && check )
wait_check "$rec18" 10
[ -f "$log18" ] && ok "18a initial attempt log exists" || bad "18a initial attempt log missing" ""
has "$(cat "$log18" 2>/dev/null)" "gate attempt 1 evidence: syntax error in module" "18b initial log contains failure evidence"
[ "$(jq -r .state "$rec18" 2>/dev/null)" = "FAIL" ] && ok "18c initial attempt recorded state FAIL" || bad "18c initial state not FAIL" ""

# Attempt 2: command strengthens/changes or re-run forced on same tree
rm -f "$CURL_LOG"
echo 'CHECK_CMD="echo gate attempt 2 rerun output; exit 0"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
rerun_out=$(cd "$TEST_REPO18" && check)
has "$rerun_out" "previous attempt on this tree: FAIL (exit 1)" "18d re-run announces previous attempt verdict"
has "$rerun_out" "log preserved at $log18.1" "18e re-run announces preserved log path"

wait_check "$rec18" 10
[ -f "$log18.1" ] && ok "18f rotated prior log exists at .log.1" || bad "18f prior log missing at .log.1" ""
has "$(cat "$log18.1" 2>/dev/null)" "gate attempt 1 evidence: syntax error in module" "18g rotated .log.1 preserves original failure evidence intact"
has "$(cat "$log18" 2>/dev/null)" "gate attempt 2 rerun output" "18h new .log contains attempt 2 output"
hasnt "$(cat "$log18" 2>/dev/null)" "gate attempt 1 evidence" "18i new .log is not corrupted by attempt 1"

[ "$(jq -r .prev_log "$rec18" 2>/dev/null)" = "$log18.1" ] && ok "18j check record stores prev_log" || bad "18j check record missing prev_log" ""
has "$(jq -r .prev_attempt "$rec18" 2>/dev/null)" "previous attempt on this tree: FAIL (exit 1)" "18k check record stores prev_attempt"
[ "$(jq -r .log "$rec18.1" 2>/dev/null)" = "$log18.1" ] && ok "18k2 archived record rec.1 updates .log to point to rotated log.1" || bad "18k2 archived record rec.1 log path mismatch" "got $(jq -r .log "$rec18.1" 2>/dev/null)"

wait_curl "[check] full gate for" 5 "$CURL_LOG"
has "$(cat "$CURL_LOG" 2>/dev/null)" "previous attempt on this tree: FAIL (exit 1)" "18l inbox notification includes previous attempt details"

# Attempt 3: a third run rotates .log.1 -> .log.2 and keeps both prior attempts
echo 'CHECK_CMD="echo gate attempt 3 output; exit 0"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
rerun3_out=$(cd "$TEST_REPO18" && check)
wait_check "$rec18" 10
[ -f "$log18.2" ] && ok "18m attempt 1 log rotated to .log.2" || bad "18m missing .log.2" ""
[ -f "$log18.1" ] && ok "18n attempt 2 log rotated to .log.1" || bad "18n missing .log.1" ""
has "$(cat "$log18.2" 2>/dev/null)" "gate attempt 1 evidence: syntax error in module" "18o attempt 1 evidence preserved in .log.2"
has "$(cat "$log18.1" 2>/dev/null)" "gate attempt 2 rerun output" "18p attempt 2 evidence preserved in .log.1"
has "$(cat "$log18" 2>/dev/null)" "gate attempt 3 output" "18q attempt 3 output in current .log"
[ "$(jq -r .log "$rec18.2" 2>/dev/null)" = "$log18.2" ] && ok "18q2 archived record rec.2 updates .log to point to rotated log.2" || bad "18q2 archived record rec.2 log path mismatch" "got $(jq -r .log "$rec18.2" 2>/dev/null)"
[ "$(jq -r .log "$rec18.1" 2>/dev/null)" = "$log18.1" ] && ok "18q3 archived record rec.1 updates .log to point to rotated log.1" || bad "18q3 rec.1 log path mismatch" "got $(jq -r .log "$rec18.1" 2>/dev/null)"
[ "$(jq -r .prev_log "$rec18.1" 2>/dev/null)" = "$log18.2" ] && ok "18q4 archived record rec.1 updates prev_log to point to rotated log.2" || bad "18q4 rec.1 prev_log stale" "got $(jq -r .prev_log "$rec18.1" 2>/dev/null)"
has "$(jq -r .prev_attempt "$rec18.1" 2>/dev/null)" "$log18.2" "18q5 rec.1 prev_attempt embeds updated log.2 path"
[ "$(jq -r '.prev_log // null' "$rec18.2" 2>/dev/null)" = "null" ] && ok "18q6 archived record rec.2 has no prev_log" || bad "18q6 rec.2 unexpected prev_log" ""

# Attempt 4: re-run when record was removed (e.g. flaky re-run via rm rec) still preserves log
rm -f "$rec18"
echo 'CHECK_CMD="echo gate attempt 4 output; exit 0"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
rerun4_out=$(cd "$TEST_REPO18" && check)
has "$rerun4_out" "previous attempt log on this tree preserved at $log18.1" "18r re-run with unlinked record still preserves log"
[ -f "$log18.3" ] && ok "18s log rotated to .log.3" || bad "18s missing .log.3" ""
has "$(cat "$log18.3" 2>/dev/null)" "gate attempt 1 evidence: syntax error in module" "18t attempt 1 evidence preserved in .log.3"

# Rotation bound verification: ensure rotation never exceeds .8
for extra in $(seq 5 12); do
  ( cd "$TEST_REPO18" && check --stop >/dev/null 2>&1 || true )
  touch "$log18"
  echo "CHECK_CMD=\"echo gate attempt $extra; exit 0\"; CHECK_TIMEOUT=30" > "$CHECK_CONF"
  ( cd "$TEST_REPO18" && check >/dev/null 2>&1 )
done
[ -f "$log18.8" ] && ok "18u rotation preserves up to .log.8" || bad "18u missing .log.8" ""
[ ! -f "$log18.9" ] && ok "18v rotation caps at .log.8 (does not create .log.9)" || bad "18v rotation exceeded .8 ceiling" ""
rec18_8="$HOME/.fleet/checks/$tree18.json.8"
[ -f "$rec18_8" ] && [ "$(jq -r .log "$rec18_8" 2>/dev/null)" = "$log18.8" ] && ok "18w rec.8 points to log.8" || bad "18w rec.8 log path mismatch" "got $(jq -r .log "$rec18_8" 2>/dev/null)"
[ "$(jq -r '.prev_log // null' "$rec18_8" 2>/dev/null)" = "null" ] && ok "18x rec.8 has no prev_log when expired" || bad "18x rec.8 unexpected prev_log" "got $(jq -r .prev_log "$rec18_8" 2>/dev/null)"
hasnt "$(jq -r '.prev_attempt // ""' "$rec18_8" 2>/dev/null)" "$log18.8" "18y rec.8 prev_attempt does not embed expired or mispointed log path"
hasnt "$(jq -r '.prev_attempt // ""' "$rec18_8" 2>/dev/null)" "$log18.9" "18z rec.8 prev_attempt does not embed non-existent log.9"

# 19. the queue wait must be able to say UNKNOWN, never a silent 0 (fleet-d2ny)
# Why: finish() DERIVES the wait from the log - gs=$(grep -o "gate started [0-9:]*"), run=now-gs, wait=secs-run.
# With no marker, run=secs and wait_s=0, so a gate that waited 20 minutes and one that started instantly are
# IDENTICAL in the record: a measurement that cannot tell "no wait happened" from "the evidence of the wait is
# gone". The old code had a second silent-zero path too - a marker whose clock date(1) cannot read went through
# "|| echo 0", i.e. epoch 0, a 56-year run clamped to 0. Both now record an explicit UNKNOWN.
echo "19. a gate that cannot prove when it started reports an UNKNOWN queue wait, never 0 (fleet-d2ny)"
D2REPO="$ROOT/d2ny-repo"; mkdir -p "$D2REPO"
( cd "$D2REPO" && git init -q -b main . && echo one > f.txt && git add -A \
  && git -c user.email=t@e -c user.name=t commit -qm init )
d2tree=$(git -C "$D2REPO" rev-parse 'HEAD^{tree}')
d2rec="$HOME/.fleet/checks/$d2tree.json"

# (a) positive control - the ordinary record must not change
rm -f "$CURL_LOG" "$d2rec" "$HOME/bin/fleet-heavy"
export FLEET_HEAVY_DIR=$(heavy_dir 19a)
echo 'CHECK_CMD="echo gate ran fine"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
( cd "$D2REPO" && check )
wait_check "$d2rec"
[ "$(jq -r .state "$d2rec" 2>/dev/null)" = "PASS" ] && ok "19a a normal gate is still PASS" || bad "19a expected PASS" "got $(jq -r .state "$d2rec" 2>/dev/null)"
[ "$(jq -r .wait_s "$d2rec" 2>/dev/null)" = "0" ] && ok "19b an unwaited gate still records a numeric 0" || bad "19b expected numeric 0" "got $(jq -r .wait_s "$d2rec" 2>/dev/null)"
[ "$(jq -r .wait_unknown "$d2rec" 2>/dev/null)" = "false" ] && ok "19c and is explicitly not unknown" || bad "19c expected wait_unknown=false" "got $(jq -r .wait_unknown "$d2rec" 2>/dev/null)"
has "$(cat "$CURL_LOG" 2>/dev/null)" "after 0s waiting for the heavy slot" "19d the ordinary notification text is unchanged"

# (b) a gate that really waited records the wait (the acceptance property for the landable half)
rm -f "$CURL_LOG" "$d2rec"
export FLEET_HEAVY_DIR=$(heavy_dir 19)
# merger-LABELLED on purpose (fleet-qjti). This holder must not be PREEMPTABLE: the nested gate launched a
# few lines below runs with FLEET_LANE=merger (check() forces it, fleet-1ojy.5), and bin/fleet-heavy exempts
# only a holder whose label ends in "-merger" (case "$hl" in *-merger) continue;; esac). Preemption kills the
# HOLDER'S PROCESS GROUP (fleet-uhxq) - and this holder shares its process group with this suite, with the
# outer fleet-check wrapper, and with the outer gate ITSELF. So without the label the suite's own nested gate
# SIGTERMed the whole outer gate mid-section-19: the log stopped dead and the gate exited 143, which read as a
# hang for a day. Measured both ways in a fixture dir: holder labelled like a lane job -> the process dies
# before its next line; labelled merger -> it survives with zero preempted. markers.
# fleet-92h7: check() no longer inherits the merger's preemption rights (it sets FLEET_HEAVY_PRIORITY=0), so
# this holder is not preemptable whatever its label. The merger label is kept as belt-and-braces and as the
# record of fleet-qjti's measurement.
FLEET_HEAVY_DIR="$ROOT/inner-heavy" FLEET_LANE=merger heavy sleep 4 &            # hold the single heavy slot
holder=$!
sleep 1
( cd "$D2REPO" && check )
wait_check "$d2rec" 90
d2wait=$(jq -r .wait_s "$d2rec" 2>/dev/null)
[ "$(jq -r .state "$d2rec" 2>/dev/null)" = "PASS" ] && ok "19e a gate that waited for the slot still finishes PASS" || bad "19e expected PASS" "got $(jq -r .state "$d2rec" 2>/dev/null)"
{ [ "$d2wait" != "null" ] && [ "$d2wait" -ge 1 ] 2>/dev/null; } && ok "19f its wait is recorded as a number of seconds" || bad "19f expected a numeric wait >= 1" "got $d2wait"
[ "$(jq -r .wait_unknown "$d2rec" 2>/dev/null)" = "false" ] && ok "19g and it is not flagged unknown" || bad "19g expected wait_unknown=false" "got $(jq -r .wait_unknown "$d2rec" 2>/dev/null)"
wait "$holder" 2>/dev/null || true

# (b2) fleet-92h7: the harness must not inherit the merger's PREEMPTION RIGHTS. A holder labelled like a LANE
# job is exactly what bin/fleet-heavy stops for a priority ticket, so if check() ever regains the merger's
# priority this holder is SIGTERMed and its exit is 143 rather than 0. fleet-qjti measured that both ways;
# this is the assertion that keeps it measured. The record is removed first so the gate really runs.
rm -f "$CURL_LOG" "$d2rec" "$HOME/bin/fleet-heavy"
export FLEET_HEAVY_DIR=$(heavy_dir 19m)
# fleet-5h8w: write to isolated config path, never default to $HOME/.fleet/check.conf
_b2_conf="${CHECK_CONF:-${FLEET_CHECK_CONF:-${ROOT:+$ROOT/check.conf}}}"
[ -n "$_b2_conf" ] || { echo "section 19: CHECK_CONF/FLEET_CHECK_CONF/ROOT unset; refusing to write $HOME/.fleet/check.conf" >&2; exit 2; }
export FLEET_CHECK_CONF="$_b2_conf"
echo 'CHECK_CMD="echo gate ran after waiting"; CHECK_TIMEOUT=30' > "$_b2_conf"
FLEET_HEAVY_DIR="$ROOT/inner-heavy" FLEET_LANE="$LANE_TAG" heavy sleep 3 &       # the PREEMPTABLE holder: a plain lane label, not *-merger
holder2=$!
sleep 1
( cd "$D2REPO" && check )                    # check() must QUEUE behind it, never kill it
wait_check "$d2rec" 60
wait "$holder2" 2>/dev/null; hrc=$?
[ "$hrc" -eq 0 ] && ok "19m check() does not preempt the slot holder (it exited 0, not 143)" || bad "19m check() PREEMPTED the slot holder" "exit $hrc (143 = SIGTERM: the merger's priority was inherited)"
[ "$(jq -r .state "$d2rec" 2>/dev/null)" = "PASS" ] && ok "19n and the queued gate still finishes PASS" || bad "19n expected PASS" "got $(jq -r .state "$d2rec" 2>/dev/null)"
w2=$(jq -r .wait_s "$d2rec" 2>/dev/null)
{ [ "$w2" != "null" ] && [ "$w2" -ge 1 ] 2>/dev/null; } && ok "19o and it records that it waited for the holder" || bad "19o expected a numeric wait >= 1" "got $w2"

# (c) the lost stream: the gate runs and its exit code is true, but nothing of it reaches the log
cat > "$HOME/bin/fleet-heavy" <<'STUB'
#!/usr/bin/env bash
# a heavy runner whose job stream never reaches the log - the shape agents-6jmx reports
"$@" >/dev/null 2>&1
STUB
chmod +x "$HOME/bin/fleet-heavy"
rm -f "$CURL_LOG" "$d2rec"
echo 'CHECK_CMD="echo output that never reaches the log"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
( cd "$D2REPO" && check )
wait_curl "queue wait UNKNOWN" 60
[ "$(jq -r .state "$d2rec" 2>/dev/null)" = "PASS" ] && bad "19h a gate with no evidence of its own start is not PASS" "" || ok "19h a gate with no evidence of its own start is not PASS (fails closed)"
wait_curl "queue wait UNKNOWN" 60
has "$(cat "$CURL_LOG" 2>/dev/null)" "queue wait UNKNOWN" "19i the notification says the wait is UNKNOWN"
hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "after 0s waiting for the heavy slot" "19j and does NOT claim it waited 0s"

# (d) the marker exists but its clock cannot be read (the second silent-zero path)
cat > "$HOME/bin/fleet-heavy" <<'STUB'
#!/usr/bin/env bash
# a marker that reached the log but not intact: date(1) cannot turn it into a time
echo "=== fleet-check gate started 12:"
echo "a line of the gate's own output (fleet-opl3: a PASS needs evidence the command ran)"
"$@" >/dev/null 2>&1
STUB
chmod +x "$HOME/bin/fleet-heavy"
rm -f "$CURL_LOG" "$d2rec"
( cd "$D2REPO" && check )
wait_check "$d2rec" 90 || true
[ "$(jq -r .state "$d2rec" 2>/dev/null)" = "PASS" ] && ok "19k a readable-rc gate with an unreadable start marker is still a verdict" || bad "19k expected PASS" "got $(jq -r .state "$d2rec" 2>/dev/null)"
[ "$(jq -r .wait_s "$d2rec" 2>/dev/null)" = "null" ] && ok "19l its wait is null, not 0 (absence of evidence is not a measurement)" || bad "19l expected null" "got $(jq -r .wait_s "$d2rec" 2>/dev/null)"
[ "$(jq -r .wait_unknown "$d2rec" 2>/dev/null)" = "true" ] && ok "19m and it is marked unknown" || bad "19m expected wait_unknown=true" "got $(jq -r .wait_unknown "$d2rec" 2>/dev/null)"
hasnt "$(cat "$CURL_LOG" 2>/dev/null)" "after 0s waiting for the heavy slot" "19n its notification does not claim 0s either"
rm -f "$HOME/bin/fleet-heavy"
export FLEET_HEAVY_DIR=$(heavy_dir)

# (d) fleet-cph0: DEPENDENCY SETUP IS NOT QUEUE WAITING. The wait used to be derived as secs-run, and `secs`
# starts before `cd` and before fleet-deps - so any >=1s of preamble made an UNWAITED gate record wait_s=1 and
# fail 19b. Reproduced deterministically before the fix: a fleet-deps stub sleeping 0.4s gave wait_s=1 with
# wait_unknown=false. The gate here never contends for the slot (the stub heavy below never queues), so the
# only variable is the preamble length.
echo "19o. dependency setup is not queue waiting (fleet-cph0)"
cat > "$HOME/bin/fleet-deps" <<'STUB'
#!/usr/bin/env bash
sleep 1.3
STUB
chmod +x "$HOME/bin/fleet-deps"
rm -f "$CURL_LOG" "$d2rec"
echo 'CHECK_CMD="echo gate ran fine"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
( cd "$D2REPO" && check )
wait_check "$d2rec" 90 || true
[ "$(jq -r .state "$d2rec" 2>/dev/null)" = "PASS" ] && ok "19o1 the gate with a slow preamble still finishes PASS" || bad "19o1 expected PASS" "got $(jq -r .state "$d2rec" 2>/dev/null)"
[ "$(jq -r .wait_s "$d2rec" 2>/dev/null)" = "0" ] && ok "19o2 a 1.3s dependency setup does NOT become queue wait (wait_s stays 0)" || bad "19o2 slow preamble leaked into wait_s" "got $(jq -r .wait_s "$d2rec" 2>/dev/null)"
[ "$(jq -r .wait_unknown "$d2rec" 2>/dev/null)" = "false" ] && ok "19o3 and it is still a measurement, not unknown" || bad "19o3 expected wait_unknown=false" "got $(jq -r .wait_unknown "$d2rec" 2>/dev/null)"
has "$(cat "$CURL_LOG" 2>/dev/null)" "after 0s waiting for the heavy slot" "19o4 the notification still reports 0s of queue wait"
rm -f "$HOME/bin/fleet-deps"

# (e) fleet-cph0 review: the start marker is WRITTEN in UTC (`date -u +%T`), so it must be READ in UTC. The old
# parse used the host timezone, which is only coincidentally UTC on fleet VMs. Under a positive offset the
# marker lands in the PAST, so a gate that genuinely waited reported wait_s=0 - a real wait silently lost,
# which is precisely the silent-zero fleet-d2ny removed. Reproduced: with TZ=Asia/Tokyo, main's bin/fleet-check
# recorded wait_s=0 for a ~3s queue wait.
echo "19p. the UTC start marker is read as UTC, whatever the host timezone (fleet-cph0)"
rm -f "$CURL_LOG" "$d2rec"
export FLEET_HEAVY_DIR=$(heavy_dir 19)
FLEET_HEAVY_DIR="$ROOT/inner-heavy" FLEET_LANE=merger heavy sleep 4 &   # merger-labelled for the same reason as 19(b) above (fleet-qjti)
holder=$!
sleep 1
( cd "$D2REPO" && TZ=Asia/Tokyo check )
wait_check "$d2rec" 90 || true
d2wait=$(jq -r .wait_s "$d2rec" 2>/dev/null)
{ [ "$d2wait" != "null" ] && [ "$d2wait" -ge 1 ] 2>/dev/null; } && ok "19p1 a real queue wait is not lost under a non-UTC host timezone" || bad "19p1 real wait lost under non-UTC TZ" "got $d2wait"
[ "$(jq -r .wait_unknown "$d2rec" 2>/dev/null)" = "false" ] && ok "19p2 and it is not flagged unknown" || bad "19p2 expected wait_unknown=false" "got $(jq -r .wait_unknown "$d2rec" 2>/dev/null)"
wait "$holder" 2>/dev/null || true

# 19q. the DETERMINISTIC half: a nested gate still queued when the suite exits does not survive it (fleet-qjti)
# Part 2 (the preemption race) CANNOT be forced deterministically - it is justified by evidence (the preempted.
# markers) and by the absence of deadlocks across real gates over time. THIS half is deterministic, so it is
# asserted rather than described in a comment. Five leaked wrappers were found alive on the hub, ppid 1, aged
# 2h44m-3h26m, FLEET_HEAVY_DIR pointing at a fixture dir that NO LONGER EXISTED, one per failed run: a gate
# queued when the suite exits waits forever, because the EXIT trap deletes the slot directory it queues in.
echo "19q. a gate still queued at exit is reaped, not left waiting in a deleted directory (fleet-qjti)"
setsid bash -c 'echo $$ > "'"$ROOT"'/qprobe.pid"; exec sleep 300' >/dev/null 2>&1 &
sleep 0.4
qprobe=$(cat "$ROOT/qprobe.pid" 2>/dev/null)
case "$qprobe" in ''|*[!0-9]*) qprobe="";; esac
[ -n "$qprobe" ] && [ "$(ps -o pgid= -p "$qprobe" 2>/dev/null | tr -d ' ')" = "$qprobe" ] \
  && ok "19q1 a stand-in queued gate is running in its OWN process group" \
  || bad "19q1 the stand-in gate did not start, or is not its own group leader" "pid='$qprobe'"
mkdir -p "$HOME/.fleet/checks"
printf '{"pid":%s,"state":"RUNNING","lane":"test-lane"}' "$qprobe" > "$HOME/.fleet/checks/qjti-probe.json"
cleanup_nested_gates
sleep 0.6
if [ -n "$qprobe" ] && kill -0 "$qprobe" 2>/dev/null; then
  bad "19q2 a queued nested gate SURVIVED the reaper" "pid $qprobe still alive"
else
  ok "19q2 the reaper killed it by the pid recorded in its check record"
fi
kill -KILL "$qprobe" 2>/dev/null || true
rm -f "$HOME/.fleet/checks/qjti-probe.json" "$ROOT/qprobe.pid"
export FLEET_HEAVY_DIR=$(heavy_dir)

# 20. worker script heredoc representation and notification ordering (fleet-5bzu, fleet-wq10)
echo "20. worker script heredoc representation and notification ordering (fleet-5bzu, fleet-wq10)"
REPO20="$ROOT/repo20"; mkdir -p "$REPO20"
( cd "$REPO20" && git init -q -b main . && echo "twenty" > file.txt && git add -A \
  && git -c user.email=t@e -c user.name=t commit -qm "init twenty" )
tree20=$(git -C "$REPO20" rev-parse 'HEAD^{tree}')
rec20="$HOME/.fleet/checks/$tree20.json"

# (a) heredoc worker body parses without syntax errors (fleet-5bzu)
worker_body=$(awk '/^cat << .WORKER_EOF./{f=1;next} /^WORKER_EOF/{f=0} f' "$CHECK")
if bash -n <<<"$worker_body" >/dev/null 2>&1; then
  ok "20a1 worker heredoc script passes bash -n syntax check without quoting hazards (fleet-5bzu)"
else
  bad "20a1 worker heredoc failed syntax check" ""
fi

# (a2) worker executes cleanly with embedded single-quotes and complex syntax in CHECK_CMD
rm -f "$CURL_LOG" "$rec20" "$ROOT/curl-probe.json"
export CURL_PROBE_REC="$rec20" CURL_PROBE_OUT="$ROOT/curl-probe.json"
echo 'CHECK_CMD="python3 -c \"print('\''single quote test'\'')\"; echo test ok"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
( cd "$REPO20" && check )
wait_check "$rec20"
[ "$(jq -r .state "$rec20" 2>/dev/null)" = "PASS" ] && ok "20a2 worker executes commands with complex quotes in CHECK_CMD" || bad "20a2 state not PASS" "got $(jq -r .state "$rec20" 2>/dev/null)"
[ "$(jq -r '.state // empty' "$ROOT/curl-probe.json" 2>/dev/null)" = "PASS" ] && ok "20b0 final verdict state persisted before inbox POST (P1 finding)" || bad "20b0 verdict state was not persisted before POST" "$(cat "$ROOT/curl-probe.json" 2>/dev/null)"
[ "$(jq -r '.has_done' "$ROOT/curl-probe.json" 2>/dev/null)" = "false" ] && ok "20b1 .done timestamp not set until after inbox POST (P1 finding)" || bad "20b1 .done was already set before inbox POST" "$(cat "$ROOT/curl-probe.json" 2>/dev/null)"
unset CURL_PROBE_REC CURL_PROBE_OUT
[ -n "$(jq -r '.notified // empty' "$rec20" 2>/dev/null)" ] && ok "20b rec records .notified timestamp (fleet-wq10)" || bad "20b .notified timestamp missing in rec" ""
has "$(cat "$CURL_LOG" 2>/dev/null)" "[check] full gate for $(git -C "$REPO20" rev-parse --short HEAD)" "20c inbox notification was delivered"
has "$(cat "$CURL_LOG" 2>/dev/null)" "asked by $CHECK_FORCED_LANE" "20c2 inbox notification names the EFFECTIVE asking lane (the harness forces $CHECK_FORCED_LANE; asserting \$LANE_TAG here is the stale expectation the folded union's gate caught)"
has "$(cat "$CURL_LOG" 2>/dev/null)" "job $tree20" "20c3 inbox notification names job tree"
# assert temp worker script is cleaned up without race (fleet-gbct)
wpid20=$(jq -r '.pid // empty' "$rec20" 2>/dev/null || true)
if [ -n "$wpid20" ]; then
  for i in $(seq 1 30); do kill -0 "$wpid20" 2>/dev/null || break; sleep 0.1; done
fi
for i in $(seq 1 30); do
  w_scripts=$(ls "$HOME/.fleet/checks/"*.worker.*.sh 2>/dev/null || true)
  [ -z "$w_scripts" ] && break
  sleep 0.1
done
[ -z "$w_scripts" ] && ok "20d temp worker script cleaned up on completion" || bad "20d temp worker script leaked: $w_scripts" ""

# (b) inbox notification failure does not claim .notified (fleet-nrrt)
rm -f "$CURL_LOG" "$rec20"
export CURL_FAIL=1
( cd "$REPO20" && check )
wait_check "$rec20"
[ "$(jq -r .state "$rec20" 2>/dev/null)" = "PASS" ] && ok "20e gate completes to PASS even if inbox POST fails" || bad "20e state not PASS" "got $(jq -r .state "$rec20" 2>/dev/null)"
[ -z "$(jq -r '.notified // empty' "$rec20" 2>/dev/null)" ] && ok "20f .notified not set when inbox POST fails (fleet-nrrt)" || bad "20f .notified falsely set on failed inbox POST" "$(jq -r .notified "$rec20")"
unset CURL_FAIL

# (c) empty sha suppresses notification (fleet-i1vf, P2 finding)
rm -f "$CURL_LOG"
# fleet-2l38: THE EXTRACTION CONTRACT, DECLARED RATHER THAN IMPLIED.
# 20g1/20g2/20g3 REMOVED (fleet-628r, fleet-2l38): THE EXTRACTION ARM CERTIFIED A SCOPE IT DID NOT COVER.
# It obtained finish() by textual extraction and ran it in a private shell, and THREE consecutive reviews found
# a different way for that to be wrong: an unquoted heredoc meant it blamed a missing file for an unbound
# variable (fleet-yv92); a command absent from the source function list is invisible to any scanner over it
# (fleet-2azf); and the fragment's own redirections hide the error, because bin/fleet-check has THIRTY-TWO
# instances of 2>/dev/null inside finish() - so a missing command behind one of them is invisible to the arm's
# own assertion (fleet-628r; measured: the mutated fragment still reports ok with rc=0).
# A THIRD VERDICT ON ONE APPROACH IS NOT A CONVERGING SERIES, IT IS AN ENUMERATION, AND ENUMERATION ALWAYS HAS
# A NEXT CASE. Running the real worker instead was measured and is NOT affordable for this path: the empty-sha
# state it tested cannot be produced by any real run, because a repository with no commits is refused before
# finish() is reached (measured: 'fleet-check: not in a git worktree', no record produced).
# SO THE ARM IS DELETED RATHER THAN REPAIRED, BECAUSE AN ARM THAT PASSES WHILE THE FRAGMENT RUNS WRONG IS
# WORSE THAN NO ARM - IT CERTIFIES.
# THE GAP IS RECORDED RATHER THAN HIDDEN: THE EMPTY-SHA NOTIFICATION SUPPRESSION (fleet-i1vf) NOW HAS NO
# WITNESS. What that leaves unwitnessed is a DEFENSIVE branch - finish() suppresses the notification when the
# sha is empty, a state no real run reaches - not a behaviour any caller depends on. Any future attempt to
# witness it must run the REAL worker rather than reconstruct a fragment of it.

# (d) TERM arriving during inbox POST does not interrupt finish() or corrupt completion record
rm -f "$CURL_LOG" "$rec20" "$ROOT/curl-probe.json"
export CURL_PROBE_REC="$rec20" CURL_PROBE_OUT="$ROOT/curl-probe.json" CURL_SIGNAL_WORKER=1
echo 'CHECK_CMD="echo term during post test; echo test ok"; CHECK_TIMEOUT=30' > "$CHECK_CONF"
( cd "$REPO20" && check )
wait_check "$rec20"
[ "$(jq -r .state "$rec20" 2>/dev/null)" = "PASS" ] && ok "20h1 worker finishes PASS despite TERM during POST" || bad "20h1 state not PASS" "got $(jq -r .state "$rec20" 2>/dev/null)"
[ -n "$(jq -r '.done // empty' "$rec20" 2>/dev/null)" ] && ok "20h2 .done timestamp recorded despite TERM" || bad "20h2 missing .done" ""
[ -n "$(jq -r '.notified // empty' "$rec20" 2>/dev/null)" ] && ok "20h3 .notified timestamp recorded despite TERM" || bad "20h3 missing .notified" ""
has "$(cat "$CURL_LOG" 2>/dev/null)" "[check] full gate for" "20h4 notification delivered despite TERM during POST"
unset CURL_PROBE_REC CURL_PROBE_OUT CURL_SIGNAL_WORKER

echo
if [ "$FAIL" -gt 0 ]; then
  echo "Failed tests ($FAIL):"
  for f in "${FAILED_TESTS[@]}"; do
    echo "  - $f"
  done
fi
# 21. the CACHED PASS path renders UNKNOWN coverage exactly as the fresh path does (fleet-265v, review P2)
# The record stores the coverage OBJECT at .coverage, so the state is .coverage.coverage and changed and
# unknown_reason live INSIDE it. The first cut of the agch fix read them from the top level, so cov_state
# became the serialized object, never equalled "UNKNOWN", and a cached UNKNOWN silently degraded to the
# indeterminate fallback - a state present in the code and absent from the artifact the merger reads.
# This case builds the reviewer's exact input and runs the path they ran.
echo "21. cached PASS renders UNKNOWN coverage identically to the fresh path (fleet-265v)"
CACHED_REPO="$ROOT/agch-cached-repo"; mkdir -p "$CACHED_REPO/src"
( cd "$CACHED_REPO"   && git init -q -b main .   && echo 'export const x = 1;' > src/x.ts   && git add . && git commit -q -m init )
ctree=$(git -C "$CACHED_REPO" rev-parse 'HEAD^{tree}')
crec="$HOME/.fleet/checks/$ctree.fast.json"
echo 'CHECK_FAST_CMD="echo hi"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
# fleet-4nm4: a fixture pid must not be a SENTINEL. `1` here was fed to a process-GROUP kill by the
# end-of-suite cleanup (see kill_group_safe above): POSIX reads it as "every process the caller may signal".
# Use a pid that cannot be a live process group instead - this record only models a cached PASS whose
# wrapper is long gone, and nothing reads its pid.
jq -n --arg tree "$ctree" --arg repo "$CACHED_REPO" --arg log "$ROOT/agch-cached.log" \
  '{state:"PASS",kind:"fast",tree:$tree,sha:"0ba1e57",lane:"merger",waiters:["merger"],
    cmd:"echo hi",log:$log,repo:$repo,at:"2026-10-12T00:00:00Z",pid:9999999,rc:0,secs:1,run_s:1,wait_s:0,
    suites:[],unmapped:[],omitted:[],
    coverage:{suites:[],unmapped:[],omitted:[],changed:["src/x.ts"],indeterminate:true,
              coverage:"UNKNOWN",
              unknown_reason:"the gate log names no executed suite (no fast-gate marker and no runner evidence): coverage cannot be determined from this run"}}' > "$crec"
cached_out=$( cd "$CACHED_REPO" && check --fast )
has "$cached_out" "PASS (cached)" "21a the cached path is the one under test (no gate ran)"
has "$cached_out" "coverage UNKNOWN: the gate log names no executed suite" "21b the cached path names the UNKNOWN state with the reason from inside .coverage"
has "$cached_out" "1 changed file(s) NOT demonstrated to be exercised" "21c and counts .coverage.changed, not a top-level null"
hasnt "$cached_out" "indeterminate (aggregate quiet runner)" "21d and does NOT degrade to the indeterminate fallback"
# the two paths must emit the same string, so the fresh path's expectation is asserted here too
FRESH_NOTE="[coverage UNKNOWN: the gate log names no executed suite (no fast-gate marker and no runner evidence): coverage cannot be determined from this run - 1 changed file(s) NOT demonstrated to be exercised]"
has "$cached_out" "$FRESH_NOTE" "21e the cached string is byte-identical to the fresh path's"
rm -f "$crec"

echo "22. a PASS filed over an empty log is not a PASS (fleet-opl3)"
# The measured shape: an orphaned worker (setsid, so a queued job survives the death of the unrelated parent
# that asked for the gate) can print the start marker and write rc=0 with NOTHING after it. Every later
# reader then sees a record it cannot tell apart from a suite that ran and passed - and
# bin/fleet-land-message reads state=PASS as a gate verdict for the tree it is landing. run_s=0 correlates
# but is NOT the detector: a genuinely fast suite also lands under a second (WITH output).
OPL3_REPO="$ROOT/opl3-repo"; mkdir -p "$OPL3_REPO/tests"
( cd "$OPL3_REPO" \
  && git init -q -b main . \
  && printf 'import unittest\nclass T(unittest.TestCase):\n  def test_x(self): self.assertTrue(True)\n' > tests/test_x.py \
  && git add . && git -c user.email=t@t -c user.name=t commit -q -m init \
  && git checkout -q -b feature \
  && printf '# change\n' >> tests/test_x.py \
  && git -c user.email=t@t -c user.name=t commit -q -am "change the test" )
otree=$(git -C "$OPL3_REPO" rev-parse 'HEAD^{tree}')
orec="$HOME/.fleet/checks/$otree.fast.json"
olog="$HOME/.fleet/checks/$otree.fast.log"
rm -f "$CURL_LOG"
# a command that exits 0 and prints NOTHING: the marker is there, the evidence is not
echo 'CHECK_FAST_CMD="true"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
( cd "$OPL3_REPO" && check --fast >/dev/null 2>&1 )
wait_check "$orec"
ost=$(jq -r '.state' "$orec" 2>/dev/null)
[ "$ost" = "UNKNOWN" ] && ok "22a a run that produced no command output records UNKNOWN, not PASS" || bad "22a expected UNKNOWN" "got $ost"
has "$(jq -r '.state_reason' "$orec" 2>/dev/null)" "no command output after its start marker" "22b and the record names the reason"
[ "$(jq -r '.rc' "$orec" 2>/dev/null)" = "0" ] && ok "22c even though the exit code was 0: rc alone is not evidence that anything ran" || bad "22c expected rc 0" "got $(jq -r .rc "$orec" 2>/dev/null)"
has "$(cat "$olog" 2>/dev/null)" "=== fleet-check gate started" "22d the start marker IS in the log (the empty-after-marker case, not a missing log)"
hasnt "$(cat "$olog" 2>/dev/null)" "Ran 1 test" "22e and no command output followed it"
[ "$(jq -r '.coverage.coverage' "$orec" 2>/dev/null)" = "UNKNOWN" ] && ok "22f coverage is UNKNOWN too, so the changed files are named as NOT demonstrated" || bad "22f expected coverage UNKNOWN" "got $(jq -r .coverage.coverage "$orec" 2>/dev/null)"
has "$(cat "$CURL_LOG" 2>/dev/null)" "NOT a verdict (the log carries no command output after its start marker" "22g the [check] message tells the asker it is not a verdict"
# The merger reads the record, so the non-verdict contract is pinned against the shared source rather than
# reimplemented here (fleet-4hct's lesson: assert against the source that decides, not a copy of it).
grep -qF '[ "$st" = NONE ] || [ "$st" = UNKNOWN ] && return 0' "$HERE/bin/fleet-land-message" \
  && ok "22h bin/fleet-land-message still treats an UNKNOWN record as no gate verdict" \
  || bad "22h the merger helper no longer skips UNKNOWN records" "without this a non-run is handed to the merger as a gate"
# A re-run with a real command must not be blocked by the non-verdict, and the record must be kept as evidence
echo 'CHECK_FAST_CMD="python3 -m unittest -v tests.test_x"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"
rerun_out=$( cd "$OPL3_REPO" && check --fast 2>&1 )
wait_check "$orec"
has "$rerun_out" "recorded state UNKNOWN" "22i the reader names the cached non-verdict before re-running"
[ "$(jq -r '.state' "$orec" 2>/dev/null)" = "PASS" ] && ok "22j a real run then records PASS (the non-verdict does not block the tree)" || bad "22j expected PASS" "got $(jq -r .state "$orec" 2>/dev/null)"
has "$(jq -r '.suites | join(",")' "$orec" 2>/dev/null)" "tests.test_x" "22k and it carries the suite it actually ran"
[ "$(jq -r '.state' "$orec.1" 2>/dev/null)" = "UNKNOWN" ] && ok "22l the non-verdict record is preserved at .1, not dropped" || bad "22l expected .1 to hold the UNKNOWN record" "got $(jq -r .state "$orec.1" 2>/dev/null)"
rm -f "$orec" "$orec.1" "$olog" "$olog.1"

# ===== fleet-8pqa: a cached record is a verdict for the TREE it was produced against =====
# audio-feed reported the shape: the cached fast-gate PASS for a branch's tree ran ANOTHER tree's suites
# (its record named a different tree) while the branch's own test file never ran at all. The key is not the
# identity - the reader looked the record up BY the target tree and then asked the artifact nothing about
# which tree it had exercised, so a record that arrived under this key describing another tree was served as
# this tree's verdict. THESE TESTS ARE THE DELIVERABLE: they plant exactly that record under the target's OWN
# key and require a refusal, so they fail against the code that served it.
echo "23. a cached record must name the tree it exercised (fleet-8pqa)"
S8_REPO="$ROOT/8pqa-repo"; mkdir -p "$S8_REPO/tests"
( cd "$S8_REPO" \
  && git init -q -b main . \
  && printf 'import unittest\nclass T(unittest.TestCase):\n  def test_x(self): self.assertTrue(True)\n' > tests/test_x.py \
  && git add . && git -c user.email=t@t -c user.name=t commit -q -m init \
  && git checkout -q -b feature \
  && printf '# change\n' >> tests/test_x.py \
  && git -c user.email=t@t -c user.name=t commit -q -am "change the test" )
ptree=$(git -C "$S8_REPO" rev-parse 'HEAD^{tree}')
( cd "$S8_REPO" && git checkout -q main && printf 'other\n' > other.txt && git add . && git -c user.email=t@t -c user.name=t commit -q -m other )
ptree2=$(git -C "$S8_REPO" rev-parse 'HEAD^{tree}')
psha2=$(git -C "$S8_REPO" rev-parse HEAD)
( cd "$S8_REPO" && git checkout -q feature )
prec="$HOME/.fleet/checks/$ptree.fast.json"
echo 'CHECK_FAST_CMD="echo gate-ran"; CHECK_FAST_TIMEOUT=30' > "$CHECK_CONF"

plant() {  # plant <path> <json>
  printf '%s\n' "$2" > "$1"
}
# a PASS record under the TARGET's OWN key that describes a DIFFERENT tree
plant "$prec" "{\"state\":\"PASS\",\"kind\":\"fast\",\"tree\":\"$ptree2\",\"sha\":\"deadbeef\",\"lane\":\"some-lane\",\"cmd\":\"echo gate-ran\",\"log\":\"x.log\",\"repo\":\"$S8_REPO\",\"at\":\"2026-10-12T01:00:00Z\",\"pid\":1,\"rc\":0,\"secs\":1,\"run_s\":1,\"wait_s\":0,\"suites\":[\"tests.other\"],\"unmapped\":[],\"omitted\":[]}"
st_out=$( cd "$S8_REPO" && check --fast --status "$ptree" --repo "$S8_REPO" )
hasnt "$st_out" '"state":"PASS"' "23a STALE/UNKNOWN, never PASS, when the record names another tree"
has "$st_out" '"state":"STALE"' "23b the refusal is STALE (the record exists, it is simply not for this tree)"
has "$st_out" "$ptree2" "23c and it NAMES the tree the record actually describes"
has "$st_out" "$ptree" "23d and the tree that was asked for"
has "$st_out" "DIFFERENT tree" "23e with the mismatch spelled out rather than implied"

# a record that does not say which tree it exercised cannot vouch for one either
k40=1111111111111111111111111111111111111111
plant "$HOME/.fleet/checks/$k40.fast.json" '{"state":"PASS","kind":"fast","sha":"x","lane":"l","cmd":"echo hi","log":"x.log","repo":"/tmp/x","at":"z"}'
notree_out=$( cd "$S8_REPO" && check --fast --status "$k40" --repo "$S8_REPO" )
hasnt "$notree_out" '"state":"PASS"' "23f a record with no .tree field is never served as PASS"
has "$notree_out" '"state":"UNKNOWN"' "23g it is UNKNOWN: an absence of the field is not a match"
has "$notree_out" "does not name the tree it exercised" "23h and the reason says so"

# the KIND is part of the record's identity too
plant "$HOME/.fleet/checks/$ptree2.fast.json" "{\"state\":\"PASS\",\"kind\":\"full\",\"tree\":\"$ptree2\",\"sha\":\"x\",\"lane\":\"l\",\"cmd\":\"echo hi\",\"log\":\"x.log\",\"at\":\"z\"}"
kind_out=$( cd "$S8_REPO" && check --fast --status "$ptree2" --repo "$S8_REPO" )
has "$kind_out" '"state":"STALE"' "23i a full-gate record is not a fast-gate verdict"
has "$kind_out" "but a fast gate was asked for" "23j and the refusal names the kind it is and the kind asked for"

# the record for ptree2 is currently the deliberately kind-mismatched one; put a VALID fast record back so the
# cross-lane case below tests the repo difference and nothing else
# fleet-uq2ap: this cross-checkout positive control also asserted PASS with log=x.log (missing).
# Use the same simulated preserved producer log and KNOWN coverage so it tests repo identity,
# not a missing-evidence refusal.
plant "$HOME/.fleet/checks/$ptree2.fast.json" "{\"state\":\"PASS\",\"kind\":\"fast\",\"tree\":\"$ptree2\",\"sha\":\"abc1234\",\"lane\":\"lane-a\",\"cmd\":\"echo gate-ran\",\"log\":\"$PRODUCER_PASS_LOG\",\"repo\":\"$S8_REPO\",\"at\":\"2026-10-12T01:00:00Z\",\"pid\":1,\"rc\":0,\"secs\":1,\"run_s\":1,\"wait_s\":0,\"suites\":[\"tests.a\"],\"unmapped\":[],\"omitted\":[],\"coverage\":{\"coverage\":\"KNOWN\"}}"

# THE SHARED CACHE MUST SURVIVE THIS FIX: the cache is shared by every lane on the VM on purpose, so a
# record produced in ANOTHER checkout of the SAME tree is legitimate - bin/fleet-land-message:read_gate asks
# with its OWN --repo for exactly that reason. A repo difference alone must therefore NOT be a refusal; it is
# disclosed as produced_in instead. This test is why the fix refuses on .tree and .kind but not on .repo.
S8_WT="$ROOT/8pqa-wt"; git -C "$S8_REPO" worktree add -q --detach "$S8_WT" "$psha2" 2>/dev/null
cross_out=$( cd "$S8_REPO" && CHECK_FAST_PASS_RE="$PRODUCER_PASS_RE" check --fast --status "$ptree2" --repo "$S8_WT" )
has "$cross_out" '"state":"PASS"' "23k same tree in another checkout is STILL a valid verdict (the shared cache)"
has "$cross_out" "$S8_WT" "23l the asking checkout is reported as repo"
has "$cross_out" "$S8_REPO" "23m and the checkout that actually ran is disclosed as produced_in"

# and the RUN path must refuse too: it must not print PASS (cached) and must run the gate instead
plant "$prec" "{\"state\":\"PASS\",\"kind\":\"fast\",\"tree\":\"$ptree2\",\"sha\":\"deadbeef\",\"lane\":\"some-lane\",\"cmd\":\"echo gate-ran\",\"log\":\"x.log\",\"repo\":\"$S8_REPO\",\"at\":\"2026-10-12T01:00:00Z\",\"pid\":1,\"rc\":0,\"secs\":1,\"run_s\":1,\"wait_s\":0,\"suites\":[\"tests.other\"],\"unmapped\":[],\"omitted\":[]}"
run8_out=$( cd "$S8_REPO" && check --fast 2>&1 )
hasnt "$run8_out" "PASS (cached)" "23n the RUN path does not serve a cached PASS for another tree either"
has "$run8_out" "NOT serving the cached PASS" "23o it says the cached verdict was not used"
has "$run8_out" "$ptree2" "23p naming the record's tree"
wait_check "$prec"
has "$(jq -r '.tree' "$prec" 2>/dev/null)" "$ptree" "23q and the gate that then ran recorded THIS tree"
rm -f "$prec" "$HOME/.fleet/checks/$k40.fast.json" "$HOME/.fleet/checks/$ptree2.fast.json" "$prec.1"

# 24. fleet-j7af: an INNER gate must complete while the slot its parent holds is occupied. The failure this
# IF YOU EXTRACT THIS SECTION TO DEBUG IT (the review recipe does), OVERRIDE CHECK AND HEAVY, NOT JUST HERE:
# the preamble derives them from 'readlink -f "$0"', so a /tmp copy points them at /bin/fleet-check and the
# inner gate silently never runs - which reads exactly like the defect, since the gate's output is discarded
# a few lines below. Measured: arm 'old fixture + a holder that never acquires' reports 24a ok (vacuous),
# while the same section with the overrides reports 24a ok only when 24premise has proved the slot is held.
# pins is a full gate that can never go green: the suite runs under a heavy slot, a section calls the real
# fleet-check, and that inner check queues behind the parent.
# TWO FIXTURE DEFECTS FIXED HERE (found by running it in situ, both the fleet-rs8w family - a fixture written
# before the rules it now has to satisfy): (1) the command must EMIT OUTPUT, because since fleet-opl3 a silent
# post-marker log is an INCOMPLETE RUN and records state=UNKNOWN rather than PASS, so 24b failed on a control
# that had actually run; (2) the marker assertion must POLL, and the polling window must fall INSIDE the
# hold - asserting immediately raced an asynchronous check, and a poll longer than the hold would pass even
# if the inner gate HAD queued, which would make the test non-discriminating. 20s of polling inside a 45s
# hold: with the fix the marker appears in a second or two, without it the inner gate is still waiting when
# the window closes.
echo "24. fleet-j7af: inner gates get their own queue, so a full gate can go green"
J7_CMD="$ROOT/j7af-ran"; rm -f "$J7_CMD"
J7="$ROOT/j7af-repo"; mkdir -p "$J7"
( cd "$J7" && git init -q -b main . && echo x > x.txt && git add . && git commit -q -m init )
J7_TREE=$(git -C "$J7" rev-parse 'HEAD^{tree}')
J7_REC="$HOME/.fleet/checks/$J7_TREE.fast.json"
rm -f "$J7_REC"
# TWO FIXTURE DEPENDENCIES REMOVED (fleet-j7af, found by running this section EXTRACTED rather than in situ):
# (1) the conf must go where the gate will READ it - bin/fleet-check honours FLEET_CHECK_CONF, so writing only
# $HOME/.fleet/check.conf left the inner gate refusing with 'no CHECK_FAST_CMD' and 24a failing for a reason
# that has nothing to do with queues; (2) the REAL fleet-heavy must be the one on PATH - earlier sections in
# this file install a stub there and only some of them remove it, so without this line the section passes or
# fails on what ran before it. Both made the test order-dependent, which is the one thing a gate test in this
# repo must not be.
rm -f "$HOME/bin/fleet-heavy"
# fleet-5h8w: resolve config from isolated variable, never default to $HOME/.fleet/check.conf
J7_CONF="${FLEET_CHECK_CONF:-${CHECK_CONF:-${ROOT:+$ROOT/check.conf}}}"
[ -n "$J7_CONF" ] || { echo "section 24: FLEET_CHECK_CONF/CHECK_CONF/ROOT unset; refusing to write $HOME/.fleet/check.conf" >&2; exit 2; }
export FLEET_CHECK_CONF="$J7_CONF"
echo "CHECK_FAST_CMD=\"echo j7-ran; touch $J7_CMD\"; CHECK_FAST_TIMEOUT=60" > "$J7_CONF"
# occupy the suite's OWN heavy dir - the queue the outer gate holds in production
( setsid env FLEET_HEAVY_DIR="$ROOT/fleet-heavy" fleet-heavy timeout --foreground -k 30 45 sleep 45 ) >/dev/null 2>&1 & J7_HOLD=$!
# fleet-j7af REPAIR, PART 1 (fleet-wdms): ASSERT THE PREMISE BEFORE THE CONSEQUENCE. This was a bare 'sleep 1'
# and it only ASSUMED the holder had taken the slot. If it has not - slow start, a slot the suite's other
# sections hold, anything - then the inner gate runs immediately, $J7_CMD appears, and 24a is green VACUOUSLY:
# the test asserts the outcome it wants and never the premise that makes it mean anything. The reviewer proved
# it by swapping this holder for '( sleep 30 ) &', which passed this section unchanged. So poll the queue's OWN
# owner file - fleet-heavy writes slotN.who, with the owning pid, only after it takes a slot - and fail loudly
# if no holder ever owns one. The consequence assertions below are SKIPPED in that case, so a vacuous pass
# cannot be reported as '24a ok'.
J7_OWNER=""
for i in $(seq 1 40); do
  for w in "$ROOT"/fleet-heavy/*.who; do
    [ -e "$w" ] || continue
    opid=$(awk '{print $1}' "$w" 2>/dev/null)
    if [ -n "$opid" ] && kill -0 "$opid" 2>/dev/null; then J7_OWNER="$w"; break; fi
  done
  [ -n "$J7_OWNER" ] && break
  sleep 0.25
done
J7_PG=$(ps -o pgid= -p "$(awk '{print $1}' "${J7_OWNER:-/dev/null}" 2>/dev/null)" 2>/dev/null | tr -d ' ')
[ -n "$J7_PG" ] || J7_PG=$(ps -o pgid= -p "$J7_HOLD" 2>/dev/null | tr -d ' ')
if [ -n "$J7_OWNER" ]; then
  ok "24premise the holder OWNS a queue slot: $(basename "$J7_OWNER") pid $(awk '{print $1}' "$J7_OWNER") pgid $J7_PG"
else
  bad "24premise no holder ever acquired a slot - 24a would be vacuous, so this section proves nothing"
fi
( cd "$J7" && check --fast ) >/dev/null 2>&1 || true
if [ -n "$J7_OWNER" ]; then
  for i in $(seq 1 20); do [ -e "$J7_CMD" ] && break; sleep 1; done
  [ -e "$J7_CMD" ] && ok "24a an inner gate RUNS while the parent slot is held" || bad "24a an inner gate RUNS while the parent slot is held" "nothing ran within 20s inside a 45s hold: the inner gate queued behind the queue its own parent holds (fleet-j7af)"
else
  printf 'SKIP 24a: the premise failed above (no holder owned a slot), so 24a could only be vacuously green\n'
fi
# fleet-j7af REPAIR, PART 2 (fleet-3r9g): kill the holder's PROCESS GROUP, not the subshell. 'kill $J7_HOLD'
# left fleet-heavy's 'timeout --foreground -k 30 45 sleep 45' tree reparented to init - the reviewer had to reap
# two pids by hand - and a suite that leaves processes behind is the same defect class as a gate that counts a
# killed child as a pass. The group is killed, then ASSERTED empty, so a future regression is a red assertion
# rather than a note in a review.
if [ -n "$J7_PG" ]; then kill_group_safe "$J7_PG" TERM; fi
wait "$J7_HOLD" 2>/dev/null || true
J7_LEFT=""
for i in $(seq 1 40); do
  J7_LEFT=$(ps -eo pid,pgid 2>/dev/null | awk -v g="$J7_PG" '$2 == g {print $1}' | tr '\n' ' ')
  [ -z "$J7_LEFT" ] && break
  sleep 0.25
done
if [ -n "$J7_PG" ] && [ -z "$J7_LEFT" ]; then
  ok "24c the fixture leaves no descendant behind (group $J7_PG empty)"
else
  [ -n "$J7_PG" ] && kill_group_safe "$J7_PG" KILL
  bad "24c the holder's tree survived cleanup (pgid $J7_PG, pids: $J7_LEFT)"
fi
if [ -n "$J7_OWNER" ]; then
  wait_check "$J7_REC" 60
  [ "$(jq -r .state "$J7_REC" 2>/dev/null)" = "PASS" ] && ok "24b and caches its own PASS" || bad "24b and caches its own PASS" "state=$(jq -r .state "$J7_REC" 2>/dev/null)"
else
  printf 'SKIP 24b: same reason as 24a - without a held slot, a PASS here proves nothing\n'
fi
rm -f "$J7_CMD"

# 25. fleet-m9cr: a queued check must run the tree it was QUEUED for. The worker inherits the caller cwd, and
# the command is evaluated when the heavy slot opens - 300+ seconds later - so a lane that switches branch
# while it waits would have another tree's suites run and a PASS cached under the queued sha. The write-side
# half of fleet-8pqa. TESTED BY MOVING THE WORKTREE, not by reading the quoting: $cmd/$tree/$log expand in
# the fleet-check shell while the escaped ones run inside bash -c, and that nesting is exactly the kind that
# works on one path and silently fails on another.
echo "25. fleet-m9cr: the queued tree is validated inside the heavy invocation (write-side half of fleet-8pqa)"
M9="$ROOT/m9cr-repo"; mkdir -p "$M9"
( cd "$M9" && git init -q -b main . && echo one > a.txt && git add . && git commit -q -m one )
M9_CMD="$ROOT/m9cr-ran"
m9_tree=$(git -C "$M9" rev-parse 'HEAD^{tree}')
m9_rec="$HOME/.fleet/checks/$m9_tree.fast.json"
m9_log="$HOME/.fleet/checks/$m9_tree.fast.log"
rm -f "$m9_rec" "$m9_log" "$M9_CMD"
# fleet-rs8w (review finding, rev-2): the command MUST produce output. `touch` is silent, and since fleet-opl3
# (2dd6cef) a zero-output post-marker log is an INCOMPLETE RUN - bin/fleet-check records state=UNKNOWN rather
# than PASS - so 25g failed deterministically before the guard was even reached. Same treatment as the
# fixtures in sections 5b, 19k and 22: the first word of the command emits something. Note what this means:
# the POSITIVE CONTROL added specifically to show the guard discriminates was itself the thing that broke,
# because a control built on silence cannot be told from a non-run. The rule is right and the fixture assumed
# silence was free.
# fleet-5h8w: resolve config from isolated variable, never default to $HOME/.fleet/check.conf
M9_CONF="${FLEET_CHECK_CONF:-${CHECK_CONF:-${ROOT:+$ROOT/check.conf}}}"
[ -n "$M9_CONF" ] || { echo "section 25: FLEET_CHECK_CONF/CHECK_CONF/ROOT unset; refusing to write $HOME/.fleet/check.conf" >&2; exit 2; }
export FLEET_CHECK_CONF="$M9_CONF"
echo "CHECK_FAST_CMD=\"echo gate-ran; touch $M9_CMD\"; CHECK_FAST_TIMEOUT=60" > "$M9_CONF"

# hold the slot so the queued check cannot run before HEAD moves. A FIXED SLEEP IS NOT A SYNCHRONISATION
# PRIMITIVE: measured 2026-10-13 16:05 on a loaded hub, `sleep 8` expired BEFORE this section finished
# moving HEAD - the gate's own log said "fleet-heavy: got slot 1 after 10s" then "gate-ran", so it ran
# before the move, the write-side refusal could not fire, and 25a-25d went red against a tool that had
# behaved correctly. The holder waits for a RELEASE FILE instead, so the order is enforced rather than
# timed: hold -> queue the check -> move HEAD -> release. Bounded (600 * 0.2s) so it can never run
# forever. And the premise is ASSERTED rather than assumed: 25premise fails if the holder died early,
# which is the one way this section could pass while not testing what it claims to test.
M9_RELEASE="$ROOT/m9cr-release"; rm -f "$M9_RELEASE"
FLEET_HEAVY_DIR="$ROOT/inner-heavy" FLEET_LANE=merger heavy sh -c "i=0; while [ ! -e '$M9_RELEASE' ] && [ \$i -lt 600 ]; do sleep 0.2; i=\$((i+1)); done" &
M9_HOLD=$!
sleep 1
( cd "$M9" && check --fast ) >/dev/null 2>&1 || true
# THE MOVE IS THE PREMISE, AND IT WAS NEVER ASSERTED (found by the gate on c602e74). This fixture builds its
# condition by moving the worktree, and then asserted only that the HOLDER was still alive - a proxy for the
# condition instead of the condition. When the move does not happen (measured: the m9 reflog has no `moved`
# checkout and a.txt still reads "one three", so the subshell aborted at the checkout; once on c602e74 and once
# on tree 60d5f34 on 2026-10-12, before any of this work existed), the queued check runs against the tree it was
# queued for - which is CORRECT - and 25a-25d then report the m9cr guard as broken.
# THE FAMILY, because this is the third instance in this file and it is one lesson rather than three bugs: A
# FIXTURE THAT ASSERTS A PROXY FOR THE CONDITION INSTEAD OF THE CONDITION. Section 5 waited for the check
# RECORD's pid, which fleet-check writes before its worker takes the slot (the same mistake as fleet-7x57j's
# trigger firing at a job that did not hold one); section 27's holder had to wait for the slot label to name a
# LIVE pid rather than a stale label; and this section asserted the holder's liveness rather than the move.
# So the move is RETRIED (a checkout can fail for a reason that is gone a moment later), its output is CAPTURED
# (the failing run left no error text anywhere in the log), and HEAD^{tree} is asserted to have actually changed,
# so it reads as a premise that could not be met rather than as a verdict about the code under test.
m9_move_out=""
m9_moved=0
for _ in $(seq 1 20); do
  m9_move_out=$( ( cd "$M9" \
    && { [ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" = "moved" ] || git checkout -q -b moved; } \
    && echo two >> a.txt && git commit -q -am "move the worktree" ) 2>&1 )
  [ "$(git -C "$M9" rev-parse 'HEAD^{tree}' 2>/dev/null)" != "$m9_tree" ] && { m9_moved=1; break; }
  sleep 0.25
done
kill -0 "$M9_HOLD" 2>/dev/null && ok "25premise the holder was still holding the slot when HEAD moved" || bad "25premise the holder died before HEAD moved" "so the queued check could have run first: this section did not test the refusal, it tested its own timing"
[ "$m9_moved" = 1 ] && ok "25premise2 the worktree MOVED (HEAD^{tree} is no longer the queued tree)" || bad "25premise2 the worktree never moved, so the queued check had nothing to refuse" "git said: $(printf '%s' "$m9_move_out" | tr '\n' ' ' | cut -c1-200) - this is a PREMISE failure, not evidence about the m9cr guard"
touch "$M9_RELEASE"
wait "$M9_HOLD" 2>/dev/null || true
wait_check "$m9_rec" 90
[ -e "$M9_CMD" ] && bad "25a the queued command did NOT run" "it ran, so another tree's suites executed under $m9_tree" || ok "25a the queued command did NOT run"
has "$(cat "$m9_log" 2>/dev/null)" "REFUSING to run" "25b the log says why"
has "$(cat "$m9_log" 2>/dev/null)" "queued tree $m9_tree" "25c and names the queued tree"
[ "$(jq -r .state "$m9_rec" 2>/dev/null)" = "PASS" ] && bad "25d no PASS is cached for the moved-away tree" "the refusal was cached as a PASS" || ok "25d no PASS is cached for the moved-away tree"
has "$(jq -r .tree "$m9_rec" 2>/dev/null)" "$m9_tree" "25e the refusal is filed under the queued tree, not the moved-to one"

# positive control: with HEAD unchanged the same command RUNS and caches a PASS. Without this a guard that
# refuses unconditionally would pass 25a-25e, which is the failure mode this whole bead family is about.
( cd "$M9" && git checkout -q main && echo three >> a.txt && for _ in $(seq 1 30); do git commit -q -am three 2>/dev/null && break; sleep 0.2; done )
m9_tree2=$(git -C "$M9" rev-parse 'HEAD^{tree}')
m9_rec2="$HOME/.fleet/checks/$m9_tree2.fast.json"
rm -f "$M9_CMD" "$m9_rec2"
( cd "$M9" && check --fast ) >/dev/null 2>&1 || true
wait_check "$m9_rec2" 90
[ -e "$M9_CMD" ] && ok "25f unchanged HEAD still RUNS the command" || bad "25f unchanged HEAD still RUNS the command" "the command did not run"
[ "$(jq -r .state "$m9_rec2" 2>/dev/null)" = "PASS" ] && ok "25g and caches a PASS for it" || bad "25g and caches a PASS for it" "state=$(jq -r .state "$m9_rec2" 2>/dev/null)"
rm -f "$M9_CMD"

# 26. fleet-4nm4: the nested-gate cleanup must NEVER signal a sentinel pid. cleanup_nested_gates reads .pid
# out of records it did not write and signals it as a PROCESS GROUP, and `kill -TERM -1` is POSIX for
# "every process the caller may signal" (-0 is the caller's own group). Section 21 planted a fixture record
# with pid:1, so the cleanup below issued exactly that: on the hub it took sdk-host (and with it every lane),
# shelley, inbox, dashboard, vmui and the gate worker down with the suite, on every green run - the run died
# between 'N passed, 0 failed' and fast-gate's summary line, which is why the wave looked external.
# `kill` is SHIMMED in this section: the probe records what the code WOULD signal and never signals anything,
# so the regression test cannot itself become the incident it guards against.
echo "26. fleet-4nm4: a sentinel pid in a record never becomes a whole-user kill"
KILL_PROBE="$ROOT/killprobe-4nm4.log"; : > "$KILL_PROBE"
sentinel_home="$ROOT/sentinel-home"; mkdir -p "$sentinel_home/.fleet/checks"
printf '{"state":"PASS","pid":1,"tree":"4nm4pid1"}\n'       > "$sentinel_home/.fleet/checks/pid-1.json"
printf '{"state":"PASS","pid":0,"tree":"4nm4pid0"}\n'       > "$sentinel_home/.fleet/checks/pid-0.json"
printf '{"state":"PASS","pid":"","tree":"4nm4pidnone"}\n'  > "$sentinel_home/.fleet/checks/pid-empty.json"
printf '{"state":"PASS","pid":"7x","tree":"4nm4pidstr"}\n' > "$sentinel_home/.fleet/checks/pid-string.json"
printf '{"state":"PASS","pid":4194001,"tree":"4nm4pidreal"}\n' > "$sentinel_home/.fleet/checks/pid-real.json"
(
  HOME="$sentinel_home"
  kill() { printf '%s\n' "$*" >> "$KILL_PROBE"; }
  SELF_PG=""
  cleanup_nested_gates
)
sentinel_probe=$(cat "$KILL_PROBE" 2>/dev/null)
grep -qE -- '(^| )-1$' <<<"$sentinel_probe" && bad "26a a pid:1 record is not turned into kill -1" "cleanup signalled: $sentinel_probe" || ok "26a a pid:1 record signals nothing (no whole-user kill)"
grep -qE -- '(^| )-0$' <<<"$sentinel_probe" && bad "26b a pid:0 record is not turned into kill -0" "cleanup signalled: $sentinel_probe" || ok "26b a pid:0 record signals nothing (no own-group kill)"
has "$sentinel_probe" "-4194001" "26c POSITIVE CONTROL: a plausible pid is still signalled, so 26a/26b are not vacuous"
: > "$KILL_PROBE"
( kill() { printf '%s\n' "$*" >> "$KILL_PROBE"; }; SELF_PG=""; kill_group_safe 1; kill_group_safe 0; kill_group_safe ""; kill_group_safe abc; kill_group_safe 24601 )
sentinel_probe2=$(cat "$KILL_PROBE" 2>/dev/null)
grep -qE -- '(^| )-1$|(^| )-0$' <<<"$sentinel_probe2" && bad "26d kill_group_safe refuses sentinel pids" "signalled: $sentinel_probe2" || ok "26d kill_group_safe refuses sentinel pids directly"
has "$sentinel_probe2" "-24601" "26e and still signals a real pgid"
: > "$KILL_PROBE"
( kill() { printf '%s\n' "$*" >> "$KILL_PROBE"; }; SELF_PG=24601; kill_group_safe 24601 )
[ -s "$KILL_PROBE" ] && bad "26f kill_group_safe refuses our own process group" "signalled: $(cat "$KILL_PROBE")" || ok "26f kill_group_safe refuses our own process group (the suite cannot kill itself)"

# Section 27 (fleet-7x57j): the preemption NOTICE is published before the SIGNAL, measured end to end.
#
# THE DEFECT THIS PINS: bin/fleet-heavy killed FIRST and wrote preempted.<pgid> THIRD. fleet-gate and
# fleet-check `wait` on the heavy job, so the wrapper returns the instant the signal kills it and immediately
# decides whether to re-queue by looking for that file - it looked BETWEEN the signal and the notice. The only
# thing that ever covered the gap was the consumer's incidental 0.1s poll loop inside sweep_group, so on a
# loaded host (every gate is a loaded host) the wrapper concluded "not preempted" and exited as a plain
# failure. Measured in the failing union gate: signal at .514748, the consumer's wait-return at .519812, the
# notice written at .524104. That is the intermittent 5a-5d red, and test 2 red with it, on every union gate.
# Publishing first removes the window by construction; the assertion below IS that property, so it is
# deterministic once the notice is published first and it detects the old ordering under load.
#
# The fixture is SHAPED LIKE A REAL CONSUMER, which is the only shape in which this is observable at all:
# fleet-gate and fleet-check run the heavy job in its OWN process group and `wait` on it, then decide
# "preempted?" the instant it dies - and that decision point, not the signal itself, is what races the notice.
# A holder that merely traps TERM does NOT reproduce it: its shell has to be scheduled to run the handler, so
# it reliably lost that race on the OLD ordering too (measured: 5/5 green against the mutant), which would have
# made this section a green light for the defect. The holder below waits on its own heavy job and checks the
# notice on the line after `wait` returns, with no poll in between - the incidental 0.1s poll in the real
# consumers' sweep_group is exactly what hid this defect, so the fixture must not have one.
echo "27. the preemption notice is published before the signal (fleet-7x57j)"
NOTICE_DIR=$(heavy_dir 27)
NOTICE_LOG="$ROOT/notice-holder.log"
NOTICE_HOLDER="$ROOT/notice-holder.sh"
NOTICE_READY="$ROOT/notice-holder.ready"
cat > "$NOTICE_HOLDER" <<'HOLDER'
#!/usr/bin/env bash
# Consumer-shaped: the job is run through fleet-heavy in its own process group, and the decision is taken the
# instant `wait` returns. The notice is named for the process group fleet-heavy stopped, which is the pid of
# the job this shell waits on (set -m makes that job its own group leader).
set -m
bash "$FLEET_HEAVY_BIN" sleep 60 &
job=$!
set +m
for i in $(seq 1 80); do [ -s "$FLEET_HEAVY_DIR/slot1.who" ] && break; sleep 0.25; done
: > "$FLEET_NOTICE_READY"    # the job holds the slot; only now may the trigger fire
wait "$job"; rc=$?
if [ -e "$FLEET_HEAVY_DIR/preempted.$job" ]; then echo "NOTICE-VISIBLE job=$job"; else echo "NOTICE-ABSENT job=$job"; fi
exit $rc
HOLDER
chmod +x "$NOTICE_HOLDER"
# setsid: the consumer must hold its job in its OWN process group. Preemption stops the job's group, and
# kill_group_safe refuses the caller's own group - which is what keeps this trigger from killing this suite.
setsid env FLEET_HEAVY_DIR="$NOTICE_DIR" FLEET_LANE="$LANE_TAG" FLEET_NOTICE_READY="$NOTICE_READY" \
  FLEET_HEAVY_BIN="$HEAVY" bash "$NOTICE_HOLDER" > "$NOTICE_LOG" 2>&1 &
notice_pid=$!
# WAIT FOR THE JOB TO HOLD THE SLOT, NOT MERELY FOR THE CONSUMER TO EXIST: the trigger must have a running
# holder to displace, or it preempts nothing and the row fails for a reason that is not the ordering.
notice_registered=0
for i in $(seq 1 60); do [ -f "$NOTICE_READY" ] && { notice_registered=1; break; }; sleep 0.25; done
[ "$notice_registered" = 1 ] && ok "27a the consumer's heavy job took the slot" || bad "27a the consumer never became ready" "slot: $(cat "$NOTICE_DIR/slot1.who" 2>/dev/null), log: $(head -3 "$NOTICE_LOG" 2>/dev/null)"
notice_trigger_out=$(FLEET_HEAVY_DIR="$NOTICE_DIR" FLEET_HEAVY_PRIORITY=1 FLEET_LANE=merger heavy true 2>&1)
for i in $(seq 1 80); do kill -0 "$notice_pid" 2>/dev/null || break; sleep 0.25; done
if kill -0 "$notice_pid" 2>/dev/null; then
  bad "27b the priority job never displaced the holder" "holder $notice_pid still alive 20s after the trigger; trigger said: $(printf '%s' "$notice_trigger_out" | head -2)"
  kill -KILL "$notice_pid" 2>/dev/null
else
  ok "27b the priority job displaced the holder"
fi
has "$notice_trigger_out" "preempting" "27c POSITIVE CONTROL: the trigger really preempted (it was not a refused kill), so 27d is not vacuous"
has "$(cat "$NOTICE_LOG" 2>/dev/null)" "NOTICE-VISIBLE" "27d the notice already existed the instant the signal arrived (published before it)"
hasnt "$(cat "$NOTICE_LOG" 2>/dev/null)" "NOTICE-ABSENT" "27e and the holder never saw the signal without the notice"

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
cleanup_nested_gates
# fleet-opl3 (coord: "we get the intermittent non-run as a FILE rather than as a description"): A RED RUN
# MUST LEAVE THE EVIDENCE IN PLACE. Everything that explains an inner gate is under $ROOT - the gate records
# and their logs ($ROOT/home/.fleet/checks) and the heavy-slot state ($ROOT/fleet-heavy) - and the EXIT trap
# above is what deletes it, which is why the intermittent non-run (a record with state=PASS and NO command
# output, the 23rm shape) has only ever been described rather than shown. Disabling the trap keeps the tree
# for a red run, and KEEP_FIXTURES=1 does it on demand for a run that merely looked clean. Deliberately NOT
# done by rewriting the preamble's trap line: 15b4/15b9 pin that line and its mutation behaviour, and a
# self-check is not something to edit to accommodate a change (the property they pin is unchanged).
echo
echo "lfo14. a status record names the branch that points at the MEASURED tree, not the caller's checkout (fleet-lfo14)"
# The defect this pins: `branch` was `git -C <requested worktree> rev-parse --abbrev-ref HEAD`, so a status read
# made from a worktree checked out on another branch published THAT branch for a tree it never looked at - the
# same shape as the re-queue that gated the wrong branch after a worktree switch, caught only by reading the
# TREE field instead of trusting the command. Reproduced with two branches in one repo, read made from the
# branch the measured commit is NOT on.
LFO14_REPO=$(mktemp -d "$ROOT/lfo14.XXXXXX")
( cd "$LFO14_REPO" && git init -q . && git config user.email t@t && git config user.name t \
    && echo one > a.txt && git add a.txt && git commit -qm one ) >/dev/null 2>&1
lfo14_default=$(git -C "$LFO14_REPO" rev-parse --abbrev-ref HEAD 2>/dev/null || echo master)
( cd "$LFO14_REPO" && git checkout -q -b measured && echo two > b.txt && git add b.txt && git commit -qm two ) >/dev/null 2>&1
lfo14_sha=$(git -C "$LFO14_REPO" rev-parse measured 2>/dev/null || echo "")
git -C "$LFO14_REPO" checkout -q "$lfo14_default" 2>/dev/null || true
lfo14_got=$("$CHECK" --status --fast --worktree "$LFO14_REPO" "$lfo14_sha" 2>/dev/null | jq -r '.branch // ""' 2>/dev/null || echo "")
[ "$lfo14_got" = "measured" ] \
  && ok "the record names the branch that points at the measured tree ($lfo14_got), not the caller's $lfo14_default" \
  || bad "the record published a branch it did not measure" "expected 'measured', got '$lfo14_got'"

# 28. fixture retention is outcome-independent (fleet-2o7hq)
echo "28. fixture retention is outcome-independent (fleet-2o7hq)"
# These rows drive the PRUNE directly with a synthetic base and a synthetic current root, because the policy is
# what has to be true rather than the wording: keep the newest N, drop anything older than the age bound, and
# NEVER drop the root the run is currently using - that root holds the worker records and logs that explain a
# failure, which is exactly what an unhealthy-but-green-looking run used to delete.
ret_base=$(mktemp -d)
ret_mkroot(){ mkdir -p "$ret_base/fleet-gate-check-$1"; : > "$ret_base/fleet-gate-check-$1/evidence.json"; touch -d "-$2 minutes" "$ret_base/fleet-gate-check-$1"; }
ret_mkroot oldest 9; ret_mkroot middle 6; ret_mkroot newest 3
FLEET_GATE_ROOT_BASE="$ret_base" GATE_CHECK_KEEP=2 GATE_CHECK_KEEP_HOURS=48 prune_gate_check_roots
[ -d "$ret_base/fleet-gate-check-newest" ] && [ -d "$ret_base/fleet-gate-check-middle" ] \
  && ok "28a the newest N roots are kept" || bad "28a newest roots were pruned" "$(ls "$ret_base" 2>/dev/null | tr '\n' ' ')"
[ -d "$ret_base/fleet-gate-check-oldest" ] \
  && bad "28b the count bound prunes the oldest root" "still present" \
  || ok "28b the count bound prunes the oldest root"
ret_mkroot ancient 3000
FLEET_GATE_ROOT_BASE="$ret_base" GATE_CHECK_KEEP=99 GATE_CHECK_KEEP_HOURS=48 prune_gate_check_roots
[ -d "$ret_base/fleet-gate-check-ancient" ] \
  && bad "28c the AGE bound prunes old roots even under a loose count bound" "still present" \
  || ok "28c the AGE bound prunes old roots even under a loose count bound"
ret_saved_root=$ROOT
ret_mkroot current-is-oldest 9999
ROOT="$ret_base/fleet-gate-check-current-is-oldest" FLEET_GATE_ROOT_BASE="$ret_base" GATE_CHECK_KEEP=1 GATE_CHECK_KEEP_HOURS=1 prune_gate_check_roots
[ -d "$ret_base/fleet-gate-check-current-is-oldest" ] \
  && ok "28d the run's OWN root is never pruned, even as the oldest thing in the base" \
  || bad "28d the run pruned its own evidence root" ""
ROOT=$ret_saved_root
rm -rf "$ret_base"
# and no other line in the suite may delete the fixture root outright
grep -qE 'rm -rf "\\$ROOT"' "$0" \
  && bad "28e nothing deletes the fixture root outright" "found rm -rf of ROOT" \
  || ok "28e nothing deletes the fixture root outright"
ret_tail=$(sed -n '/fleet-2o7hq: the fixture root is kept for EVERY run/,$p' "$0")
has "$ret_tail" 'fixtures at $ROOT' "28f the fixture path is printed on every run"
grep -q "^  trap - EXIT" <<<"$ret_tail" \
  && bad "28g retention is not re-armed only for a red run" "trap - EXIT still present" \
  || ok "28g the trap is not disarmed, so retention cannot depend on the outcome"

# fleet-2o7hq: the fixture root is kept for EVERY run and its path is printed on EVERY run. The old form
# disarmed the trap when FAIL>0 and let it delete when FAIL=0, so a run whose inner records were unhealthy but
# whose counter was 0 destroyed the evidence for its own diagnosis (measured: FAIL=0 deleted, FAIL=1 kept - an
# instrument weaker than the run). Keeping is now unconditional and the EXIT trap is NOT disarmed, so the
# count/age pruning still runs; it never removes the current root.
echo "fleet-gate-check: fixtures at $ROOT (kept for both outcomes; pruned by $GATE_CHECK_KEEP newest and ${GATE_CHECK_KEEP_HOURS}h)"
if [ "$FAIL" -gt 0 ] || [ "${KEEP_FIXTURES:-0}" = 1 ]; then
  echo "  inner gate records + logs: $ROOT/home/.fleet/checks   heavy-slot state: $ROOT/fleet-heavy"
  echo "  non-run shape (state=PASS, no command output): jq -r 'select(.extraction.log_bytes < 300) | .state + \" \" + (.extraction.log_bytes|tostring) + \" \" + .cmd' $ROOT/home/.fleet/checks/*.fast.json 2>/dev/null"
fi


[ "$FAIL" = 0 ]

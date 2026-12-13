#!/usr/bin/env bash
# fleet-budget must refuse to certify a gate it cannot see (fleet-mace).
#
# WHY: fleet-budget judged "the current gate" by the NEWEST RECORD on disk and never read the config, so
# it reported OK + exit 0 for RETIRED gate commands (check.conf had moved on, ~/.fleet/checks had not),
# and OK for gates configured NOWHERE at all — and its 'obsolete' flag was unreachable dead code, so no
# input could ever have tripped it. A budget checker's whole value is that its green means something:
# the state must say WHICH of "not configured", "never run", "only retired records", "no PASS to judge",
# "over budget" or "fine" is true, and everything but "fine" must exit non-zero.
#
# AND (fleet-1ojy.7) A GATE IS JUDGED ON THE TIME IT RAN, NOT THE TIME IT QUEUED: `secs` is stamped BEFORE
# the job contends for the heavy slot, so judging a budget by it charges queue time to the gate, and crediting
# it to a lane charges it to a lane that was not running anything. Sections 12-14 pin that, and 13 is the
# negative control, so the fix can never degrade into "stop reporting slow gates".
#
# Every case builds a throwaway HOME: the real ~/.fleet is never read or written.
set -uo pipefail
FB=${FLEET_BUDGET_OVERRIDE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/fleet-budget}
fails=0
pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
newvm() { local d="$T/$1"; mkdir -p "$d/.fleet/checks"; echo "$d"; }
rec() { # rec <home> <file> <kind> <state> <secs> <at> <cmd>
  jq -nc --arg k "$3" --arg s "$4" --argjson secs "$5" --arg a "$6" --arg c "$7" \
    '{state:$s, kind:$k, secs:$secs, at:$a, cmd:$c}' > "$1/.fleet/checks/$2"
}
json() { jq -r "$1" <<<"$2"; }
rec2() { # rec2 <home> <file> <kind> <state> <secs> <at> <cmd> <run_s> <wait_s>  (fleet-1ojy.7: the split)
  jq -nc --arg k "$3" --arg s "$4" --argjson secs "$5" --arg a "$6" --arg c "$7" --argjson run "$8" --argjson wait "$9" \
    '{state:$s, kind:$k, secs:$secs, run_s:$run, wait_s:$wait, at:$a, cmd:$c}' > "$1/.fleet/checks/$2"
}
mkfull() { # mkfull <home> <file> <lane> <run_s> <wait_s>
  jq -nc --arg l "$3" --argjson r "$4" --argjson w "$5" \
    '{state:"PASS", kind:"full", secs:($r+$w), run_s:$r, wait_s:$w, at:"2026-10-10T01:00:00Z", cmd:"npm test", lane:$l}' \
    > "$1/.fleet/checks/$2"
}

# --- 1. THE reproduction (fleet-mace): check.conf configures new gates, checks/ holds only retired ones.
# On 6cefbbf this printed OK verdicts and exited 0.
V=$(newvm repro)
printf 'CHECK_CMD="new expensive gate"\nCHECK_FAST_CMD="fast gate"\n' > "$V/.fleet/check.conf"
rec "$V" old_full.json full PASS 5 2026-10-10T01:00:00Z "retired cheap gate"
rec "$V" old_fast.json fast PASS 2 2026-10-10T01:00:00Z "retired cheap fast gate"
out=$(HOME="$V" bash "$FB" --json); rc=$?
[ $rc -ne 0 ] && pass "repro --json: exits non-zero when only retired-command records exist" || fail "repro --json: still exits 0"
[ "$(json .full.state "$out")" = "OBSOLETE" ] && pass "repro --json: full state OBSOLETE" || fail "repro --json: full state is $(json .full.state "$out")"
[ "$(json .fast.state "$out")" = "OBSOLETE" ] && pass "repro --json: fast state OBSOLETE" || fail "repro --json: fast state is $(json .fast.state "$out")"
[ "$(json .full.obsolete "$out")" = "true" ] && pass "repro --json: obsolete flag reachable and true" || fail "repro --json: obsolete flag is $(json .full.obsolete "$out")"
[ "$(json .full_cmd "$out")" = "new expensive gate" ] && pass "repro --json: full_cmd is the CONFIGURED command" || fail "repro --json: full_cmd is $(json .full_cmd "$out")"
out=$(HOME="$V" bash "$FB"); rc=$?
[ $rc -ne 0 ] && pass "repro human mode: exits non-zero" || fail "repro human mode: still exits 0"
case "$out" in *OBSOLETE*) pass "repro human mode: says OBSOLETE" ;; *) fail "repro human mode: no OBSOLETE verdict" ;; esac
case "$out" in *"-> OK"*) fail "repro human mode: still prints an OK verdict" ;; *) pass "repro human mode: no OK verdict for a retired gate" ;; esac

# --- 2. Current-generation records are judged normally and exit 0.
V=$(newvm current)
printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="npm run test:changed"\n' > "$V/.fleet/check.conf"
rec "$V" a.json full PASS 100 2026-10-09T01:00:00Z "npm test"
rec "$V" b.json full PASS 110 2026-10-10T01:00:00Z "npm test"
rec "$V" c.json fast PASS 20 2026-10-10T01:00:00Z "npm run test:changed"
out=$(HOME="$V" bash "$FB"); rc=$?
[ $rc -eq 0 ] && pass "current records: exits 0" || fail "current records: exit $rc"
[ "$(grep -c -- '-> OK' <<<"$out")" = "2" ] && pass "current records: both verdicts OK" || fail "current records: verdicts not both OK"
out=$(HOME="$V" bash "$FB" --json)
[ "$(json '.full.median == 105' "$out")" = "true" ] && pass "current records: median 105 over the two PASS runs" || fail "current records: median is $(json .full.median "$out")"

# --- 3. Retired records are excluded from the median even when they are the NEWEST (the old tool made
# the newest record's cmd define "current", so this case reported the retired gate's 5s as the median).
V=$(newvm mixed)
printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$V/.fleet/check.conf"
rec "$V" newest_retired.json full PASS 5 2026-10-12T00:00:00Z "old gate"
rec "$V" c1.json full PASS 100 2026-10-09T01:00:00Z "npm test"
rec "$V" c2.json full PASS 110 2026-10-10T01:00:00Z "npm test"
rec "$V" c3.json fast PASS 20 2026-10-10T01:00:00Z "fast"
out=$(HOME="$V" bash "$FB" --json); rc=$?
[ "$(json '.full.median == 105' "$out")" = "true" ] && pass "mixed: median comes from the CONFIGURED command's records only" || fail "mixed: median is $(json .full.median "$out")"
[ "$(json .full.obsolete_n "$out")" = "1" ] && pass "mixed: retired record counted in obsolete_n" || fail "mixed: obsolete_n is $(json .full.obsolete_n "$out")"
[ "$(json .full.state "$out")" = "OK" ] && pass "mixed: current gate still judged OK" || fail "mixed: full state $(json .full.state "$out")"
[ $rc -eq 0 ] && pass "mixed: exits 0 (the current gate is fine)" || fail "mixed: exit $rc"
case "$(HOME="$V" bash "$FB")" in *"retired gate commands are excluded"*) pass "mixed: human mode names the exclusion" ;; *) fail "mixed: human mode does not name the exclusion" ;; esac

# --- 4. A gate missing from check.conf is NOT-CONFIGURED and fails the run, even with records on disk.
V=$(newvm nofast)
printf 'CHECK_CMD="npm test"\n' > "$V/.fleet/check.conf"
rec "$V" a.json full PASS 100 2026-10-10T01:00:00Z "npm test"
rec "$V" b.json fast PASS 20 2026-10-10T01:00:00Z "some fast cmd"
out=$(HOME="$V" bash "$FB" --json); rc=$?
[ "$(json .fast.state "$out")" = "NOT-CONFIGURED" ] && pass "missing CHECK_FAST_CMD: fast state NOT-CONFIGURED" || fail "missing CHECK_FAST_CMD: fast state $(json .fast.state "$out")"
[ "$(json .full.state "$out")" = "OK" ] && pass "missing CHECK_FAST_CMD: full still judged" || fail "missing CHECK_FAST_CMD: full state $(json .full.state "$out")"
[ $rc -ne 0 ] && pass "missing CHECK_FAST_CMD: exits non-zero (R3)" || fail "missing CHECK_FAST_CMD: exits 0"

# --- 5. No check.conf at all: nothing can be certified (pre-fix this exited 0 with OK verdicts).
V=$(newvm noconf)
rec "$V" a.json full PASS 5 2026-10-10T01:00:00Z "gate v1"
rec "$V" b.json fast PASS 2 2026-10-10T01:00:00Z "fast v1"
out=$(HOME="$V" bash "$FB" --json); rc=$?
[ "$(json .full.state "$out")" = "NOT-CONFIGURED" ] && pass "no conf: full state NOT-CONFIGURED" || fail "no conf: full state $(json .full.state "$out")"
[ "$(json .fast.state "$out")" = "NOT-CONFIGURED" ] && pass "no conf: fast state NOT-CONFIGURED" || fail "no conf: fast state $(json .fast.state "$out")"
[ $rc -ne 0 ] && pass "no conf: exits non-zero" || fail "no conf: exits 0"

# --- 6. Configured but never run: NO-RECORDS, non-zero (a budget nobody measures is an aspiration).
V=$(newvm empty)
printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$V/.fleet/check.conf"
out=$(HOME="$V" bash "$FB" --json); rc=$?
[ "$(json .full.state "$out")" = "NO-RECORDS" ] && pass "never run: full state NO-RECORDS" || fail "never run: full state $(json .full.state "$out")"
[ $rc -ne 0 ] && pass "never run: exits non-zero" || fail "never run: exits 0"

# --- 7. Current records but none PASS: no median to judge, non-zero.
V=$(newvm nofail)
printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$V/.fleet/check.conf"
rec "$V" a.json full FAIL 90 2026-10-10T01:00:00Z "npm test"
rec "$V" b.json fast PASS 20 2026-10-10T01:00:00Z "fast"
out=$(HOME="$V" bash "$FB" --json); rc=$?
[ "$(json .full.state "$out")" = "NO-PASS" ] && pass "all FAIL: full state NO-PASS" || fail "all FAIL: full state $(json .full.state "$out")"
[ $rc -ne 0 ] && pass "all FAIL: exits non-zero" || fail "all FAIL: exits 0"

# --- 8. Over budget still fails, now via an explicit state.
V=$(newvm over)
printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$V/.fleet/check.conf"
rec "$V" a.json full PASS 400 2026-10-10T01:00:00Z "npm test"
rec "$V" b.json fast PASS 20 2026-10-10T01:00:00Z "fast"
out=$(HOME="$V" bash "$FB" --json); rc=$?
[ "$(json .full.state "$out")" = "OVER-BUDGET" ] && pass "over budget: full state OVER-BUDGET" || fail "over budget: full state $(json .full.state "$out")"
[ $rc -ne 0 ] && pass "over budget: exits non-zero" || fail "over budget: exits 0"

# --- 9. --fast inspects only the fast gate: a retired full gate must not fail that mode.
V=$(newvm scope)
printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$V/.fleet/check.conf"
rec "$V" a.json full PASS 5 2026-10-10T01:00:00Z "retired full gate"
rec "$V" b.json fast PASS 20 2026-10-10T01:00:00Z "fast"
HOME="$V" bash "$FB" --fast >/dev/null 2>&1 && pass "--fast: a retired FULL gate does not fail the fast-only mode" || fail "--fast: failed on a gate it does not inspect"
HOME="$V" bash "$FB" >/dev/null 2>&1 && fail "default mode: passed with a retired full gate" || pass "default mode: fails on the retired full gate"

# --- 10. A multi-line CHECK_CMD (the hub's real conf shape: ANSI-C quoted) is captured whole and matched.
V=$(newvm multiline)
printf "CHECK_CMD=\$'line one\\nline two'\nCHECK_FAST_CMD=\"fast\"\n" > "$V/.fleet/check.conf"
rec "$V" a.json full PASS 100 2026-10-10T01:00:00Z "$(printf 'line one\nline two')"
rec "$V" b.json fast PASS 20 2026-10-10T01:00:00Z "fast"
out=$(HOME="$V" bash "$FB" --json); rc=$?
[ "$(json .full.state "$out")" = "OK" ] && pass "multi-line cmd: captured and matched exactly" || fail "multi-line cmd: full state $(json .full.state "$out")"
[ $rc -eq 0 ] && pass "multi-line cmd: exits 0" || fail "multi-line cmd: exit $rc"

# --- 11. Usage guard unchanged.
bash "$FB" --bogus >/dev/null 2>&1; [ $? = 2 ] && pass "unknown flag still exits 2" || fail "unknown flag no longer exits 2"

# --- 12. THE GATE'S DURATION IS ITS RUN TIME, NOT ITS QUEUE TIME (fleet-1ojy.7).
# `secs` is stamped BEFORE the job contends for the heavy slot, so it includes the queue. On the hub that made
# fleet-budget report the fast gate OVER BUDGET (median secs 64s against a 60s budget) when its median RUN time
# was 22s, and it charged waits of up to 2143s to the gate and to whichever lane had asked for it.
V=$(newvm queue)
printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$V/.fleet/check.conf"
rec2 "$V" a.json fast PASS 620 2026-10-10T01:00:00Z fast 20 600
rec2 "$V" b.json fast PASS 600 2026-10-11T01:00:00Z fast 25 575
rec2 "$V" c.json full PASS 400 2026-10-10T01:00:00Z "npm test" 100 300
out=$(HOME="$V" bash "$FB" --json); rc=$?
[ $rc -eq 0 ] && pass "queue: a queued-but-fast gate is NOT over budget" || fail "queue: exit $rc (queue time charged to the gate)"
[ "$(json .fast.state "$out")" = "OK" ] && pass "queue: fast state OK (run_s 20/25 behind secs 620/600)" || fail "queue: fast state $(json .fast.state "$out")"
[ "$(json '.fast.median == 22.5' "$out")" = "true" ] && pass "queue: fast median is RUN time 22.5s, not wall time 610s" || fail "queue: fast median is $(json .fast.median "$out")"
[ "$(json .fast.queue_total "$out")" = "1175" ] && pass "queue: the excluded queue time is reported (1175s), not silently dropped" || fail "queue: queue_total is $(json .fast.queue_total "$out")"
case "$(HOME="$V" bash "$FB")" in *"is NOT gate time"*) pass "queue: human mode states the exclusion" ;; *) fail "queue: human mode does not state the exclusion" ;; esac

# --- 13. NEGATIVE CONTROL: a gate whose RUN time is over budget is STILL over budget. The fix is "do not count
# waiting", not "stop reporting slow gates", so this arm must stay red in both directions.
V=$(newvm slowrun)
printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$V/.fleet/check.conf"
rec2 "$V" a.json fast PASS 120 2026-10-10T01:00:00Z fast 400 0
rec "$V" b.json full PASS 100 2026-10-10T01:00:00Z "npm test"
out=$(HOME="$V" bash "$FB" --json); rc=$?
[ "$(json .fast.state "$out")" = "OVER-BUDGET" ] && pass "control: a 400s RUN is still over the 60s budget" || fail "control: fast state $(json .fast.state "$out")"
[ $rc -ne 0 ] && pass "control: exits non-zero on a genuinely slow gate" || fail "control: exits 0 on a genuinely slow gate"

# --- 14. Queue time is not attributed to the lane that queued: a lane that waited an hour is not a lane that
# spent an hour of VM time. Both lanes ran 60s, so both must read 50%.
V=$(newvm lanes)
printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$V/.fleet/check.conf"
mkfull "$V" a.json waited 60 3600
mkfull "$V" b.json ran 60 0
out=$(HOME="$V" bash "$FB" --lanes)
pa=$(grep -E '^  waited ' <<<"$out" | grep -oE '[0-9.]+%' | head -1)
pb=$(grep -E '^  ran ' <<<"$out" | grep -oE '[0-9.]+%' | head -1)
[ "$pa" = "50.0%" ] && [ "$pb" = "50.0%" ] && pass "lanes: a 3600s QUEUE WAIT is not credited to the lane (both 50.0%)" || fail "lanes: waited=$pa ran=$pb - queue time was credited to a lane"
case "$out" in *"a lane waiting is not a lane running"*) pass "lanes: the excluded queue wait is stated" ;; *) fail "lanes: the excluded queue wait is not stated" ;; esac

# --- 15. fleet-1ojy.5 (R13): THE SHARE NEEDS A WINDOW, BECAUSE A LIFETIME AVERAGE CANNOT FALL.
# Measured on the hub 2026-10-13: 84% merger over ALL history, but 3.2% since the refusal landed - the same
# rule, two answers, and only one of them is about the rule being obeyed. A budget judged on history is a
# number nobody can move, so --since is how "weekly" becomes possible; it must exclude older records AND
# say how many it excluded, and it must apply to every VM in --fleet (see section 17).
mkfull_at() { # mkfull_at <home> <file> <lane> <run_s> <at>
  jq -nc --arg l "$3" --argjson r "$4" --arg a "$5" \
    '{state:"PASS", kind:"full", secs:$r, run_s:$r, wait_s:0, at:$a, cmd:"npm test", lane:$l}' \
    > "$1/.fleet/checks/$2"
}
NOW=$(date -u +%Y-%m-%dT%H:%M:%SZ); OLD=2026-01-01T00:00:00Z
V=$(newvm window); printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$V/.fleet/check.conf"
mkfull_at "$V" a.json merger 100 "$NOW"
mkfull_at "$V" b.json impl 100 "$NOW"
mkfull_at "$V" c.json impl 10000 "$OLD"
out=$(HOME="$V" bash "$FB" --lanes --since 7d)
case "$out" in *"since "*) pass "window: the window used is stated" ;; *) fail "window: no window stated" ;; esac
share=$(grep -oE 'R13: non-merger share.*' <<<"$out" | grep -oE '[0-9.]+%' | head -1)
[ "$share" = "50.0%" ] && pass "window: the 10000s out-of-window run is excluded (50.0%)" || fail "window: share is $share, expected 50.0%"
outall=$(HOME="$V" bash "$FB" --lanes)
shareAll=$(grep -oE 'R13: non-merger share.*' <<<"$outall" | grep -oE '[0-9.]+%' | head -1)
[ "$shareAll" != "50.0%" ] && pass "window (control): without --since the old run still counts ($shareAll)" || fail "window: --since made no difference"
# a record with no usable `at` cannot be shown to be inside the window: excluded, and counted out loud
jq -nc '{state:"PASS",kind:"full",secs:500,run_s:500,wait_s:0,cmd:"npm test",lane:"impl"}' > "$V/.fleet/checks/undated.json"
out=$(HOME="$V" bash "$FB" --lanes --since 7d)
case "$out" in *"carry no usable"*) pass "window: an undated record is excluded from the window and counted" ;; *) fail "window: undated exclusion is silent" ;; esac

# --- 16. fleet-1ojy.5: THE EXIT CODE IS THE CHECK, and a verdict the report does not show must not decide
# it. `--lanes` never prints the gate medians, so an over-median gate must not fail an R13 sweep - and the
# report says so. --check is the R13 verdict; --non-merger-max moves the line.
V=$(newvm check); printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$V/.fleet/check.conf"
mkfull_at "$V" m.json merger 400 "$NOW"
mkfull_at "$V" i.json impl 400 "$NOW"
HOME="$V" bash "$FB" --lanes >/dev/null 2>&1; [ $? -eq 0 ] && pass "check: --lanes alone exits 0 (60% non-merger, reported not enforced)" || fail "check: --lanes alone exited $?"
HOME="$V" bash "$FB" --lanes --check >/dev/null 2>&1; [ $? -eq 1 ] && pass "check: --check exits 1 when the share is over budget" || fail "check: --check exited $? (expected 1)"
HOME="$V" bash "$FB" --lanes --check --non-merger-max 90 >/dev/null 2>&1; [ $? -eq 0 ] && pass "check: --non-merger-max 90 passes the same tree" || fail "check: --non-merger-max ignored"
mkfull_at "$V" m2.json merger 100000 "$NOW"   # 100000s median run: over the 300s FULL_BUDGET
HOME="$V" bash "$FB" --lanes --check --non-merger-max 90 >/dev/null 2>&1; [ $? -eq 0 ] && pass "check: an over-median gate does NOT fail the R13 check (invisible verdict)" || fail "check: median budget decided the R13 exit code"
case "$(HOME="$V" bash "$FB" --lanes 2>&1)" in *"median budgets are ALSO over"*) pass "check: the over-median gate is disclosed in --lanes output" ;; *) fail "check: over-median gate is not disclosed" ;; esac

# --- 17. fleet-1ojy.5: --fleet is the per-VM view, and THE WINDOW APPLIES TO REMOTE VMs TOO.
# The first version filtered only this VM's records and let one old out-of-window run on another VM decide
# its share - the stub below reproduces exactly that (vmA: 3600s merger + 10800s miniapps in the window, plus
# a 99999s merger run outside it; if the window leaks, vmA reads ~9% instead of 75%).
STUB="$T/stub.sh"
cat > "$STUB" <<'STUBEOF'
#!/usr/bin/env bash
vm=$1; shift
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
case "$vm" in
  vmA) printf '%s\n' \
    "{\"kind\":\"full\",\"lane\":\"merger\",\"at\":\"$now\",\"run_s\":3600,\"secs\":3600,\"wait_s\":0,\"state\":\"PASS\"}" \
    "{\"kind\":\"full\",\"lane\":\"miniapps\",\"at\":\"$now\",\"run_s\":10800,\"secs\":10800,\"wait_s\":0,\"state\":\"PASS\"}" \
    "{\"kind\":\"full\",\"lane\":\"merger\",\"at\":\"2026-01-01T00:00:00Z\",\"run_s\":99999,\"secs\":99999,\"wait_s\":0,\"state\":\"PASS\"}" ;;
  vmB) printf '%s\n' \
    "{\"kind\":\"full\",\"lane\":\"merger\",\"at\":\"$now\",\"run_s\":1800,\"secs\":1800,\"wait_s\":0,\"state\":\"PASS\"}" ;;
  vmc) exit 1 ;;
esac
STUBEOF
chmod +x "$STUB"
V=$(newvm fleet); printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$V/.fleet/check.conf"
out=$(FLEET_BUDGET_VMS="vmA vmB vmc" FLEET_BUDGET_SSH="$STUB" HOME="$V" bash "$FB" --lanes --fleet --since 7d 2>&1)
case "$out" in *"75.0%"*) pass "fleet: vmA reads 75.0% - the out-of-window remote run is excluded" ;; *) fail "fleet: vmA share wrong: $(grep -E '^  vmA' <<<"$out")" ;; esac
case "$out" in *"vmB"*"0.0%"*) pass "fleet: vmB is a merger-only VM (0.0%)" ;; *) fail "fleet: vmB row wrong" ;; esac
case "$out" in *"OVER the 10% non-merger budget: vmA 75.0%"*) pass "fleet: the over-budget VM is named" ;; *) fail "fleet: no over-budget VM named" ;; esac
case "$out" in *"NOT a pass for them: vmc"*) pass "fleet: an unreadable VM is named, not skipped" ;; *) fail "fleet: vmc absence not reported" ;; esac
FLEET_BUDGET_VMS="vmA vmc" FLEET_BUDGET_SSH="$STUB" HOME="$V" bash "$FB" --lanes --fleet --since 7d --check >/dev/null 2>&1
[ $? -eq 2 ] && pass "fleet: --check exits 2 when a VM could not be read (verified-and-passed is not 'could not verify')" || fail "fleet: --check exited $? with an unreadable VM (expected 2)"
FLEET_BUDGET_VMS="vmA vmB" FLEET_BUDGET_SSH="$STUB" HOME="$V" bash "$FB" --lanes --fleet --since 7d --check >/dev/null 2>&1
[ $? -eq 1 ] && pass "fleet: --check exits 1 when a read VM is over budget" || fail "fleet: --check exited $? for an over-budget VM (expected 1)"
FLEET_BUDGET_VMS="vmB" FLEET_BUDGET_SSH="$STUB" HOME="$V" bash "$FB" --lanes --fleet --since 7d --check >/dev/null 2>&1
[ $? -eq 0 ] && pass "fleet: --check exits 0 when every VM was read and none is over" || fail "fleet: --check exited $? for a clean VM (expected 0)"
out=$(FLEET_BUDGET_VMS="vmA vmB" FLEET_BUDGET_SSH="$STUB" HOME="$V" bash "$FB" --json --fleet --since 7d 2>&1)
[ "$(json .r13_by_vm.vmA.over_budget "$out")" = "true" ] && pass "fleet --json: vmA over_budget is true" || fail "fleet --json: vmA over_budget is $(json .r13_by_vm.vmA.over_budget "$out")"
[ "$(json '.r13_by_vm.vmA.non_merger_lanes[0].lane' "$out")" = "miniapps" ] && pass "fleet --json: the violating lane is named" || fail "fleet --json: violating lane is $(json '.r13_by_vm.vmA.non_merger_lanes[0].lane' "$out")"
[ "$(json '.r13_fleet.non_merger_pct == 66.67' "$out")" = "true" ] && pass "fleet --json: the fleet-wide share is 66.67% (10800s of 16200s)" || fail "fleet --json: fleet share is $(json .r13_fleet.non_merger_pct "$out")"

# --- 18. fleet-1ojy.5: --json must stay a MACHINE surface. Human lines go through say(), which --json
# suppresses WITHOUT skipping the computation, so a sweep can parse the output and still get the numbers.
VJ=$(newvm json); printf 'CHECK_CMD="npm test"\nCHECK_FAST_CMD="fast"\n' > "$VJ/.fleet/check.conf"
mkfull_at "$VJ" m.json merger 180 "$NOW"
jq -nc --arg a "$NOW" '{state:"PASS",kind:"fast",secs:20,run_s:20,wait_s:0,at:$a,cmd:"fast",lane:"impl"}' > "$VJ/.fleet/checks/f.json"
mkfull_at "$VJ" i.json impl 20 "$NOW"     # exactly 10.0% of the VM's full-gate time: AT budget is not OVER
                                        # (and 180/20 keep the medians inside the 300s budget, so this
                                        #  payload is about R13's exit code and not the median one)
out=$(HOME="$VJ" bash "$FB" --json --since 7d 2>&1)
json .r13.non_merger_pct "$out" >/dev/null 2>&1 && pass "json: --json output parses as JSON (no prose in front of it)" || fail "json: --json output is not parseable"
[ "$(json .r13.non_merger_pct "$out")" = "10.0" ] && pass "json: the share is 10.0% (the boundary case)" || fail "json: share is $(json .r13.non_merger_pct "$out")"
[ "$(json .r13_checked "$out")" = "false" ] && pass "json: r13_checked is false without --check (reported, not enforced)" || fail "json: r13_checked is $(json .r13_checked "$out")"
out=$(HOME="$VJ" bash "$FB" --json --since 7d --check 2>&1)
[ "$(json .exit_code "$out")" = "0" ] && pass "json: exit_code 0 at exactly the budget (a share AT the budget is not over it)" || fail "json: exit_code is $(json .exit_code "$out")"

# --- 19. Usage/arg handling: the new flags are additive, and an unknown flag is still a usage error.
HOME="$V" bash "$FB" --nonsense >/dev/null 2>&1; [ $? -eq 2 ] && pass "args: an unknown flag exits 2 with usage" || fail "args: unknown flag exited $?"
HOME="$V" bash "$FB" --lanes --since nonsense >/dev/null 2>&1; [ $? -eq 2 ] && pass "args: an unparseable --since exits 2" || fail "args: --since nonsense exited $?"
case "$(HOME="$V" bash "$FB" --both 2>&1)" in *"full gate command"*) pass "args: --both still works alongside the new flag parser" ;; *) fail "args: --both output changed" ;; esac

echo
[ $fails -eq 0 ] && echo "fleet-budget: PASS" || echo "fleet-budget: FAIL ($fails)"
exit $([ $fails -eq 0 ] && echo 0 || echo 1)

#!/usr/bin/env bash
# tools/verify-kinds.test.sh — the suite for tools/verify-kinds.sh.
#
# WHY THIS FILE EXISTS, AND WHAT IT DELIBERATELY DOES NOT DO. The tool it tests SCAFFOLDS: three kinds, each with
# its own full gate, is about a minute. That is fine for a thoroughness check a person or a release step asks for
# and it is not fine inside the fast tier (docs/speed.md: 60 s), so the default run here asserts the tool's
# CONTRACT - its arguments, its refusals, and the verdict vocabulary a caller keys on - and does not scaffold.
# The expensive path is exercised only when VERIFY_KINDS_REAL=1, and when it is not, this suite SAYS SO rather
# than letting a green line imply it ran: an unexercised tier that reports nothing is the fail-open shape this
# fleet has filed all day.
#
#   bash tools/verify-kinds.test.sh                 # contract only (fast)
#   VERIFY_KINDS_REAL=1 bash tools/verify-kinds.test.sh   # ... and one real end-to-end scaffold (web-service)
#
# Exit: 0 when every assertion held, 1 when any did not.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
TOOL="$HERE/verify-kinds.sh"

PASS=0; FAIL=0; FAILED=()
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); FAILED+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()   { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt() { grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }
eq() { [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected '$2', got '$3'"; }

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

# ---- which tree is this? ----------------------------------------------------------------------------------
# The contract below is the TEMPLATE's: a scaffolded repo gets exit 78 from the tool, so asserting template
# behaviour there would fail a correct tool (and it did, in the fleet's suite, before this guard existed). In a
# scaffold the true contract is the inert one, and this suite says so rather than passing quietly.
KIND=$(sed -n 's/^export const ARTEFACT_KIND: string = "\(.*\)";$/\1/p' "$ROOT/src/obs/config.ts" 2>/dev/null | head -1)
case "$KIND" in
  web-service|non-web-service|library)
    echo "tools/verify-kinds.test.sh: kind is \"$KIND\" - this is a SCAFFOLDED repo, so the template contract"
    echo "  (arguments, --list, refusals) is NOT APPLICABLE and was not asserted. The true contract here is that"
    echo "  the tool is INERT and points at this repo's own gate, which is what this run asserts."
    out=$(bash "$TOOL" 2>&1); rc=$?
    eq "in a scaffolded repo the tool is inert" "78" "$rc"
    has "$out" "scaffolded repo" "and says why, rather than being mistaken for a failure"
    has "$out" "tools/full-gate.sh" "and names the gate that does cover this repo"
    printf '\n%s passed, %s failed (template contract not applicable: kind is substituted)\n' "$PASS" "$FAIL"
    [ "$FAIL" -gt 0 ] && exit 1
    exit 0 ;;
esac

# ---- the contract -----------------------------------------------------------------------------------------
out=$(bash "$TOOL" --help 2>&1); rc=$?
eq "--help exits 0" "0" "$rc"
has "$out" "--kinds" "and documents the arguments"

out=$(bash "$TOOL" --list 2>&1); rc=$?
eq "--list exits 0" "0" "$rc"
for k in web-service non-web-service library; do
  has "$out" "$k" "--list names the $k kind it would certify"
done
# the tool resolves the path before printing it (cd ... && pwd), so assert on the RESOLVED form: comparing to
# the relative spelling would assert the string I happened to write rather than the path a caller receives.
FLEET_RESOLVED=$(cd "$ROOT/../.." && pwd)
has "$out" "$FLEET_RESOLVED" "--list names where it will scaffold from"
hasnt "$out" "scaffolding into" "--list scaffolds NOTHING (it is the cheap question)"

out=$(bash "$TOOL" --kinds 2>&1); rc=$?
[ "$rc" != 0 ] && ok "--kinds with no value fails" || bad "--kinds with no value fails" "rc=0"

out=$(bash "$TOOL" --nope 2>&1); rc=$?
eq "an unknown argument is configuration" "2" "$rc"
has "$out" "unknown argument" "and it says which one"

out=$(bash "$TOOL" --kinds banana 2>&1); rc=$?
eq "an unknown kind is configuration" "2" "$rc"
has "$out" "web-service non-web-service library" "and it names the kinds it does know"

# fleet-4gv3: a request that resolves to NO kinds used to be certified as a pass. `--kinds=''`, a bare comma and
# whitespace all hand the loops an empty word list, so both ran zero times, rc was 0, and the tool printed
# "PASS - every requested kind certified" having certified nothing. These three assert the direction the old suite
# never looked at - the failure - because a suite that only ever checks the happy path is how the false pass
# survived: the fix is not "an empty list now fails", it is "an empty list cannot be reported as a pass".
for v in '' ',' '   '; do
  out=$(bash "$TOOL" --kinds="$v" 2>&1); rc=$?
  eq "no kinds requested ('$v') is configuration" "2" "$rc"
  has "$out" "no valid kinds requested" "and it says so for '$v'"
  hasnt "$out" "PASS" "and it does NOT report a pass for '$v'"
done

# A tree whose kind was substituted is a SCAFFOLDED repo, and there is nothing here to verify: the behaviour this
# tool certifies is already that repo's own gate. Refusing (78) rather than scaffolding a template that is not
# there is the difference between a tool that is inert and one that is wrong.
fake="$WORK/scaffolded"; mkdir -p "$fake/src/obs" "$fake/tools"
printf 'export const ARTEFACT_KIND: string = "web-service";\n' > "$fake/src/obs/config.ts"
cp "$TOOL" "$fake/tools/verify-kinds.sh"
out=$(cd "$fake" && bash tools/verify-kinds.sh 2>&1); rc=$?
eq "a scaffolded repo is told there is nothing to verify" "78" "$rc"
has "$out" "scaffolded repo" "in those words, so the reason is not mistaken for a failure"
has "$out" "tools/full-gate.sh" "and it points at the gate that does cover that repo"

# An unknown kind in the config is a broken scaffold, not a template: refuse, do not guess.
printf 'export const ARTEFACT_KIND: string = "nonsense";\n' > "$fake/src/obs/config.ts"
out=$(cd "$fake" && bash tools/verify-kinds.sh 2>&1); rc=$?
eq "an unknown kind in the config is refused" "78" "$rc"
has "$out" "unknown kind" "by name"

# Without the fleet's own scaffold this tool would certify the wrong thing, so it refuses and says how to fix it.
out=$(bash "$TOOL" --fleet "$WORK/nowhere" 2>&1); rc=$?
eq "a missing fleet checkout is refused" "78" "$rc"
has "$out" "--fleet" "with the remedy in the message"

# ---- the cleanup survives a KILL, proven by killing it ------------------------------------------------------
# The trees this tool makes are throwaway scaffolds; a lane's untrapped scratch directory filled two VMs today.
# A trap that is only ever READ is not a guard, so this kills the tool mid-run and looks for the tree. The bound
# is short because the point is the signal, not the scaffold: whatever it had created must be gone.
killmarked="$WORK/kill"; mkdir -p "$killmarked"
# DETERMINISTIC KILL, NOT A WALL-CLOCK BOUND (fleet-0m3tx, fleet-pdrj9). This used to be `timeout -s TERM 5`
# asserting rc 124/143, which is a claim about MACHINE SPEED, not about cleanup: on an idle VM `--kinds library`
# finished inside the 5s bound, the bound never fired, and the suite went red on exactly the runs where the
# fleet was healthy - and that red then blocked the union gate for unrelated branches (a P1 spawn-outage fix
# sat behind it and could not land). Wait for the tool to ANNOUNCE its scratch tree - it prints that the moment
# it has installed its traps, before any slow work - then TERM it while it is provably mid-run.
bash "$TOOL" --kinds library > "$killmarked/out.log" 2>&1 &
ktool=$!
ktmp=""
for _ in $(seq 1 600); do
  ktmp=$(grep -o '/tmp/tmp\.[A-Za-z0-9]*' "$killmarked/out.log" 2>/dev/null | head -1)
  [ -n "$ktmp" ] && break
  kill -0 "$ktool" 2>/dev/null || break
  sleep 0.01
done
killed=0
# Enforce successful signal delivery: kill -TERM must return 0 to prove the signal was
# actually delivered to the running process rather than racing normal exit (fleet-0m3tx).
if [ -n "$ktmp" ]; then
  if kill -TERM "$ktool" 2>/dev/null; then
    killed=1
  fi
fi

# Bounded wait: poll for child process exit up to 5s (500 x 0.01s). If still alive,
# SIGKILL so a hanging trap or failed kill cannot wedge the test suite (fleet-0m3tx).
for _ in $(seq 1 500); do
  kill -0 "$ktool" 2>/dev/null || break
  sleep 0.01
done
if kill -0 "$ktool" 2>/dev/null; then
  kill -9 "$ktool" 2>/dev/null || true
fi
wait "$ktool" 2>/dev/null; krc=$?

[ "$killed" = 1 ] && ok "the tool is still running when the TERM is delivered" || bad "the tool was killed mid-run" "kill -TERM failed (process exited with rc=$krc before signal could be delivered)"
case "$krc" in
  143) ok "the tool exited by signal (rc=143)" ;;
  *) bad "the tool was killed mid-run" "expected exit 143 on SIGTERM, got rc=$krc" ;;
esac
if [ -n "$ktmp" ]; then
  [ -d "$ktmp" ] && bad "a TERM removes the scratch tree" "still present: $ktmp" || ok "a TERM removes the scratch tree"
else
  bad "a TERM removes the scratch tree" "the tool never announced a scratch dir to check"
fi

# ---- the expensive path, opt-in and announced --------------------------------------------------------------
if [ "${VERIFY_KINDS_REAL:-0}" = 1 ]; then
  printf '  ..   VERIFY_KINDS_REAL=1: running one real scaffold (web-service) - this takes about 25s\n'
  out=$(bash "$TOOL" --kinds web-service 2>&1); rc=$?
  eq "a real web-service kind certifies end to end" "0" "$rc"
  has "$out" "verify-kinds: PASS" "with the tool's own summary"
  has "$out" "web-service: PASS" "and a per-kind verdict"
  has "$out" "full gate: PASS" "quoting the scaffolded repo's own gate, not the tool's opinion"
else
  printf '  note VERIFY_KINDS_REAL is not set: the SCAFFOLDING path was NOT exercised by this run.\n'
  printf '       That path is about a minute; the contract above is what is cheap and it is not a substitute.\n'
fi

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then printf 'failed:\n'; printf '  %s\n' "${FAILED[@]}"; exit 1; fi
exit 0

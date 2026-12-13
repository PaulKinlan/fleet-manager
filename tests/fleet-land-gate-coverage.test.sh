#!/usr/bin/env bash
# fleet-596p: a gate PASS that demonstrated nothing must not travel as a bare PASS into the
# landing message. bin/fleet-land-message's read_gate() builds gatestate from state ALONE, so an
# indeterminate record (coverage could not be determined from the run) was re-stated clean.
# This drives the REAL read_gate() with a stubbed fleet-check and planted records - it does not
# re-implement the derivation, so it fails if the derivation regresses.
set -uo pipefail
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'ok %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
sed -n '/^read_gate() {/,/^}/p' "$root/bin/fleet-land-message" > "$tmp/fn.sh"
if [ ! -s "$tmp/fn.sh" ] || ! grep -q 'gatestate=' "$tmp/fn.sh"; then
  echo "could not extract read_gate() from bin/fleet-land-message - refusing to report a pass"; exit 1
fi
cat > "$tmp/bin/fleet-check" <<'SH'
#!/usr/bin/env bash
cat "$PLANTED"
SH
chmod +x "$tmp/bin/fleet-check"
cat > "$tmp/drive.sh" <<'SH'
#!/usr/bin/env bash
export PATH="__TMP__/bin:$PATH"
target_tree="T"; repo="__TMP__"; gatestate="NONE"
source "__TMP__/fn.sh"
read_gate "$1"
printf '%s' "$gatestate"
SH
sed -i "s#__TMP__#$tmp#g" "$tmp/drive.sh"; chmod +x "$tmp/drive.sh"
plant() { printf '%s' "$2" > "$tmp/$1.json"; PLANTED="$tmp/$1.json" "$tmp/drive.sh" "${3:-fast}"; }
# 1. THE NEGATIVE, and the reason this file exists: indeterminate must NOT be a bare PASS
got=$(plant indet '{"state":"PASS","tree":"T","coverage":{"suites":[],"indeterminate":true,"coverage":"UNKNOWN"}}')
case "$got" in *"COVERAGE UNKNOWN"*) ok "596p: an indeterminate PASS is qualified in the landing message";; *) bad "596p: indeterminate PASS travelled as '$got'";; esac
# 2. POSITIVE CONTROL: a demonstrated PASS must stay clean - otherwise the check is just noise
got=$(plant healthy '{"state":"PASS","tree":"T","coverage":{"suites":["tests/x.test.sh"],"indeterminate":false,"coverage":"KNOWN"}}')
[ "$got" = "PASS (fast gate)" ] && ok "596p: a demonstrated PASS is unchanged" || bad "596p: healthy PASS became '$got'"
# 3. the coverage WORD alone also qualifies (the record carries both, and either is enough)
got=$(plant word '{"state":"PASS","tree":"T","coverage":{"suites":[],"indeterminate":false,"coverage":"UNKNOWN"}}')
case "$got" in *"COVERAGE UNKNOWN"*) ok "596p: coverage=UNKNOWN qualifies even when indeterminate is unset";; *) bad "596p: coverage-word case gave '$got'";; esac
# 4. FAIL is never qualified - this qualifies a PASS, it does not relabel verdicts
got=$(plant failed '{"state":"FAIL","tree":"T","coverage":{"suites":[],"indeterminate":true,"coverage":"UNKNOWN"}}')
[ "$got" = "FAIL (fast gate)" ] && ok "596p: FAIL is untouched" || bad "596p: FAIL became '$got'"
# 5. THE BOUNDARY, PINNED SO IT IS NOT SILENTLY CLAIMED: the x81c shape (suites empty,
#    indeterminate false, no coverage word) is a PRODUCER-side gap and stays bare here.
got=$(plant old '{"state":"PASS","tree":"T","coverage":{"suites":[],"indeterminate":false}}')
[ "$got" = "PASS (fast gate)" ] && ok "596p: x81c shape unchanged - read-side fix does not claim the producer gap" || bad "596p: x81c shape gave '$got'"
# 6. THE CAPTURED REPRODUCTION ITSELF (fleet-596p): state PASS, rc 0, a real changed file, an
#    EMPTY suite list, indeterminate true - the record my probe produced in the heavy window. If
#    this test cannot fail on that record, it is not testing the defect.
got=$(plant repro '{"state":"PASS","rc":0,"tree":"T","changed":["tests/fleet-gate-check.test.sh"],"coverage":{"suites":[],"unmapped":[],"omitted":[],"changed":["tests/fleet-gate-check.test.sh"],"indeterminate":true,"coverage":"UNKNOWN","unknown_reason":"the gate log names no executed suite (no fast-gate marker and no runner evidence): coverage cannot be determined from this run"}}')
case "$got" in *"COVERAGE UNKNOWN"*) ok "596p: the captured reproduction is not quotable as clearance";; *) bad "596p: the CAPTURED REPRODUCTION travelled as '$got'";; esac
# 7. (1) THE PRODUCER FIELD, BOTH DIRECTIONS - indeterminate true MUST write verified:false,
#    and indeterminate false MUST NOT. Asserted against bin/fleet-check's own jq expression so the
#    field's meaning is pinned where it is written, not only where it is read.
expr=$(grep -o '\.coverage_verified=([^)]*)' "$root/bin/fleet-check" | head -1)
if [ -z "$expr" ]; then bad "596p: could not read the .verified expression from bin/fleet-check"; else
  ok "596p: bin/fleet-check writes $expr"
  for pair in "true false" "false true"; do
    set -- $pair
    out=$(jq -nc --argjson cov "[{\"indeterminate\":$1}]" ".junk=0 | $expr" 2>/dev/null | jq -r '.coverage_verified')
    [ "$out" = "$2" ] && ok "596p: indeterminate=$1 -> verified=$2 (via the tool's own expression)" || bad "596p: indeterminate=$1 produced verified=$out"
  done
fi

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

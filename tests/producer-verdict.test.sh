#!/usr/bin/env bash
# Hermetic producer-verdict regression; no real gate, cache or network.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" FLEET_CHECK_CONF="$T/check.conf"
mkdir -p "$HOME/.fleet/checks"
C="$HOME/.fleet/checks"
mkdir -p "$T/repo" "$T/foreign"
git -C "$T/repo" init -q -b main
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
git -C "$T/foreign" init -q -b main
printf '%s\n' "CHECK_FAST_PASS_RE='^fast-gate: PASS \\([1-9][0-9]* suite\\(s\\) for [0-9]+ changed path\\(s\\)\\)\$'" "CHECK_FAST_NO_WORK_RE='^fast-gate: no changed files'" > "$FLEET_CHECK_CONF"
printf 'CHECK_FAST_CONTRACT_OWNER=%q\n' "$T/repo/.git" >> "$FLEET_CHECK_CONF"
verifier="$HERE/remote/producer-verdict.py"
pass_re='^fast-gate: PASS \([1-9][0-9]* suite\(s\) for [0-9]+ changed path\(s\)\)$'
no_work_re='^fast-gate: no changed files'
printf '=== fleet-check gate started 10:00:00\n== tests/a.test.sh\nfast-gate: PASS (1 suite(s) for 1 changed path(s))\n' > "$T/pass.log"
printf '=== fleet-check gate started 10:00:00\nfast-gate: no changed files (base abc) - nothing to run\n' > "$T/no-work.log"
printf '=== fleet-check gate started 10:00:00\nfast-gate: PASS (1 suite(s) for 1 changed path(s))\n=== fleet-check gate started 10:00:02\nsynthetic output only\n' > "$T/preempted.log"
[ "$(python3 "$verifier" log "$T/pass.log" "$pass_re" "$no_work_re" | jq -r .state)" = PASS ]
printf '=== fleet-check gate started 10:00:00\n== tests/a.test.sh\nfast-gate: PASS (1 suite(s) for 0 changed path(s))\n' > "$T/historical-count.log"
[ "$(python3 "$verifier" log "$T/historical-count.log" "$pass_re" "$no_work_re" | jq -r .state)" = PASS ]
manifest_re='^GATE-COVERAGE-MANIFEST( [a-z][a-z0-9_-]*=[^ ]*)+$'
printf '=== fleet-check gate started 10:00:00\nSKIPPED   optional — not selected\nNOT-RUN   browser — CI runs it as its own step\nGATE-COVERAGE-MANIFEST tier=fast tree=abc123 changed=0 ran=0 skipped=5 browser=none unknown=0 escalated=no graph=git-ls-files(123) failed=0 total_ms=5\n' > "$T/manifest.log"
[ "$(python3 "$verifier" log "$T/manifest.log" '' "$no_work_re" "$manifest_re" | jq -r .state)" = PASS ]
# Exact observed gendn field order/counts can be declared without hardcoding them
# in the generic parser; zero selected suites plus failed=0 is valid.
gendn_re='^GATE-COVERAGE-MANIFEST tier=(full|fast|escalated) tree=[0-9a-f]+ changed=[0-9]+ ran=[0-9]+ skipped=[0-9]+ browser=[^ ]+ unknown=[0-9]+ escalated=(yes|no) graph=(git-ls-files\([0-9]+\)|INCOMPLETE) failed=[0-9]+ total_ms=[0-9]+$'
[ "$(python3 "$verifier" log "$T/manifest.log" '' "$no_work_re" "$gendn_re" | jq -r .state)" = PASS ]
printf '=== fleet-check gate started 10:00:00\nGATE-COVERAGE-MANIFEST failed=0 ran=0 changed= graph=git-ls-files(123) tree=abc123 tier=fast\n' > "$T/manifest-rerun.log"
[ "$(python3 "$verifier" log "$T/manifest-rerun.log" '' "$no_work_re" "$manifest_re" | jq -r .state)" = PASS ]
printf '=== fleet-check gate started 10:00:00\nGATE-COVERAGE-MANIFEST graph=INCOMPLETE failed=0 ran=0\n' > "$T/manifest-minimal.log"
[ "$(python3 "$verifier" log "$T/manifest-minimal.log" '' "$no_work_re" "$manifest_re" | jq -r .state)" = PASS ]
[ "$(python3 "$verifier" log "$T/manifest-minimal.log" '' "$no_work_re" "$manifest_re" | jq -r .escalation)" = graph-incomplete ]
printf '=== fleet-check gate started 10:00:00\nGATE-COVERAGE-MANIFEST tier=fast tree=abc123 changed=1 ran=1 graph=git-ls-files(123) failed=1\n' > "$T/manifest-empty.log"
[ "$(python3 "$verifier" log "$T/manifest-empty.log" '' "$no_work_re" "$manifest_re" | jq -r .state)" = UNKNOWN ]
printf '=== fleet-check gate started 10:00:00\nGATE-COVERAGE-MANIFEST tier=fast tree=abc123 changed=1 ran=1 graph=git-ls-files(123) failed=0\ntrailing log, no longer terminal\n' > "$T/manifest-trailing.log"
[ "$(python3 "$verifier" log "$T/manifest-trailing.log" '' "$no_work_re" "$manifest_re" | jq -r .state)" = UNKNOWN ]
printf '=== fleet-check gate started 10:00:00\nGATE-COVERAGE-MANIFEST tier=fast tree=abc123 changed=1 ran=1 graph=git-ls-files(123) failed=0\n=== fleet-check gate started 10:00:01\nno manifest in final attempt\n' > "$T/manifest-preempted.log"
[ "$(python3 "$verifier" log "$T/manifest-preempted.log" '' "$no_work_re" "$manifest_re" | jq -r .state)" = UNKNOWN ]
printf '=== fleet-check gate started 10:00:00\nNOT-RUN   unit — CI runs it as its own step\n' > "$T/not-run.log"
[ "$(python3 "$verifier" log "$T/not-run.log" '' "$no_work_re" "$manifest_re" | jq -r .state)" = UNKNOWN ]
jq -n --arg log "$T/manifest.log" '{state:"PASS",log:$log,coverage:{coverage:"UNKNOWN"}}' > "$T/manifest-record.json"
[ "$(python3 "$verifier" record "$T/manifest-record.json" '' "$no_work_re" "$manifest_re" | jq -r .state)" = PASS ]
[ "$(python3 "$verifier" record "$T/manifest-record.json" '' "$no_work_re" "$manifest_re" --coverage-required | jq -r .state)" = UNKNOWN ]
[ "$(python3 "$verifier" log "$T/no-work.log" "$pass_re" "$no_work_re" | jq -r .state)" = UNKNOWN ]
[ "$(python3 "$verifier" log "$T/no-work.log" "$pass_re" "$no_work_re" --no-work-policy pass | jq -r .producer_kind)" = no-work-exempt ]
printf '=== fleet-check gate started 10:00:00\nfast-gate: no suites affected by 2 changed file(s)\n' > "$T/docs-only.log"
[ "$(python3 "$verifier" log "$T/docs-only.log" "$pass_re" '^fast-gate: no suites affected by' --no-work-policy pass | jq -r .state)" = PASS ]
[ "$(python3 "$verifier" log "$T/preempted.log" "$pass_re" "$no_work_re" | jq -r .state)" = UNKNOWN ]
[ "$(python3 "$verifier" log "$T/pass.log" '^different: PASS$' "$no_work_re" | jq -r .state)" = UNKNOWN ]
printf '=== fleet-check gate started 10:00:00\nfast-gate: PASS (1 suite(s) for 1 changed path(s))' > "$T/truncated.log"
[ "$(python3 "$verifier" log "$T/truncated.log" "$pass_re" "$no_work_re" | jq -r .state)" = UNKNOWN ]
for name in pass no-work missing; do
  log="$T/$name.log"
  [ "$name" = missing ] && log="$T/absent.log"
  jq -n --arg log "$log" --arg name "$name" --arg repo "$T/repo" '{state:"PASS",kind:"fast",tree:$name,repo:$repo,log:$log,coverage:{coverage:"KNOWN"}}' > "$C/$name.fast.json"
done
# A PASS stamped implied before this VM installs its declaration must also be
# eligible for retrospective migration once the contract is installed.
jq -n --arg log "$T/pass.log" --arg repo "$T/repo" '{state:"PASS",kind:"fast",tree:"implied",repo:$repo,log:$log,coverage:{coverage:"KNOWN"},verdict_source:"implied-from-rc-so-output"}' > "$C/implied.fast.json"
jq -n --arg log "$T/pass.log" --arg repo "$T/repo" '{state:"PASS",kind:"fast",tree:"legacy",repo:$repo,log:$log}' > "$C/legacy.fast.json"
jq -n --arg log "$T/no-work.log" --arg repo "$T/foreign" '{state:"PASS",kind:"fast",tree:"foreign",repo:$repo,log:$log,coverage:{coverage:"KNOWN"}}' > "$C/foreign.fast.json"
foreign_proof=$(python3 "$verifier" record "$C/foreign.fast.json" "$pass_re" "$no_work_re" --owner-git-dir "$T/repo/.git")
# A foreign raw PASS stays historical data, never owner-cleared evidence.
[ "$(jq -r .state <<<"$foreign_proof")" = UNKNOWN ]
[ "$(jq -r .identity_basis <<<"$foreign_proof")" = legacy-live-path ]
[ "$(jq -r .state "$C/foreign.fast.json")" = PASS ]
[ "$(python3 "$verifier" record "$C/legacy.fast.json" "$pass_re" "$no_work_re" --coverage-required | jq -r .state)" = PASS ]
jq -n --arg log "$T/pass.log" '{state:"PASS",kind:"fast",tree:"fresh-absent",log:$log,verdict_policy:1,verdict_source:"implied-from-rc-so-output"}' > "$T/fresh-absent.json"
[ "$(python3 "$verifier" record "$T/fresh-absent.json" "$pass_re" "$no_work_re" --coverage-required | jq -r .state)" = UNKNOWN ]
before=$(sha256sum "$C"/*.fast.json)
dry=$(bash "$HERE/bin/fleet-check" --migrate-fast)
[ "$(jq -r .examined <<<"$dry")" = 5 ]
[ "$(jq -r .keep_pass <<<"$dry")" = 3 ]
[ "$(jq -r .demote_unknown <<<"$dry")" = 2 ]
[ "$(jq -r .skipped_foreign_or_unattributed <<<"$dry")" = 1 ]
[ "$before" = "$(sha256sum "$C"/*.fast.json)" ] || { echo 'dry run mutated records' >&2; exit 1; }
# A temporary preview contract must NEVER authorize migration on a VM whose real
# ~/.fleet/check.conf has no declaration. Then install the real fixture contract.
if (cd "$T/repo" && bash "$HERE/bin/fleet-check" --migrate-fast --apply) >"$T/refused.out" 2>&1; then
  echo 'apply accepted a preview-only contract' >&2; exit 1
fi
grep -q 'real ~/.fleet/check.conf has no CHECK_FAST_PASS_RE or CHECK_FAST_MANIFEST_RE' "$T/refused.out"
cp "$FLEET_CHECK_CONF" "$HOME/.fleet/check.conf"
# The rewrite must actually wait on the same per-tree lock as fleet-check, not merely
# call flock somewhere unrelated. Hold the PASS record lock and witness no write until release.
exec 8>"$C/pass.lock" 7>"$C/no-work.lock" 6>"$C/missing.lock" 5>"$C/implied.lock" 4>"$C/legacy.lock"
flock -x 8; flock -x 7; flock -x 6; flock -x 5; flock -x 4
(cd "$T/repo" && bash "$HERE/bin/fleet-check" --migrate-fast --apply) > "$T/apply.out" &
apply_pid=$!
# Wait for the migration's flushed preflight: only then does a no-write observation
# prove it reached the write phase while locks were held.
limit=$((SECONDS+5))
while [ ! -s "$T/apply.out" ] && [ "$SECONDS" -lt "$limit" ]; do sleep .05; done
[ -s "$T/apply.out" ] && kill -0 "$apply_pid" 2>/dev/null
[ "$before" = "$(sha256sum "$C"/*.fast.json)" ] || { echo 'migration wrote through a held record lock' >&2; exit 1; }
flock -u 8; flock -u 7; flock -u 6; flock -u 5; flock -u 4
exec 8>&- 7>&- 6>&- 5>&- 4>&-
wait "$apply_pid"
[ "$(tail -1 "$T/apply.out" | jq -r .written)" = 5 ]
[ "$(jq -r .state "$C/pass.fast.json")" = PASS ]
[ "$(jq -r .verdict_source "$C/pass.fast.json")" = producer-line-verified-by-retrospective-log ]
[ "$(jq -r .verdict_source "$C/implied.fast.json")" = producer-line-verified-by-retrospective-log ]
[ "$(jq -r .coverage_basis "$C/legacy.fast.json")" = legacy-absent ]
[ "$(python3 "$verifier" record "$C/legacy.fast.json" "$pass_re" "$no_work_re" --coverage-required | jq -r .state)" = PASS ]
[ "$(jq -r .state "$C/no-work.fast.json")" = UNKNOWN ]
[ "$(jq -r .state "$C/missing.fast.json")" = UNKNOWN ]
[ "$(jq -r .state "$C/foreign.fast.json")" = PASS ]
[ "$(jq -r '.verdict_source // "absent"' "$C/foreign.fast.json")" = absent ]
[ "$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --migrate-fast --apply | tail -1 | jq -r .written)" = 0 ]
# The read resolver upgrades an unmigrated legacy PASS without rewriting its on-disk file.
tree=$(git -C "$T/repo" rev-parse 'HEAD^{tree}')
jq -n --arg tree "$tree" --arg log "$T/pass.log" --arg repo "$T/repo" '{state:"PASS",kind:"fast",tree:$tree,repo:$repo,log:$log,coverage:{coverage:"KNOWN"}}' > "$C/$tree.fast.json"
resolved=$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD)
[ "$(jq -r .state <<<"$resolved")" = PASS ]
[ "$(jq -r .verdict_source <<<"$resolved")" = producer-line-verified-by-retrospective-log ]
[ "$(jq -r '.verdict_source // "absent"' "$C/$tree.fast.json")" = absent ]
jq --arg log "$T/no-work.log" '.log=$log' "$C/$tree.fast.json" > "$C/$tree.tmp" && mv "$C/$tree.tmp" "$C/$tree.fast.json"
[ "$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD | jq -r .state)" = UNKNOWN ]
# A real worker obeys the declaration; helper-only tests cannot prove the consumer calls it.
git -C "$T/repo" switch -q -c fleet/test
printf '#!/bin/sh\nexit 0\n' > "$T/fleet-deps"
chmod +x "$T/fleet-deps"
export PATH="$T:$HERE/bin:$PATH" FLEET_LANE="producer-$$" FLEET_INBOX_PORT=9999 FLEET_HEAVY_DIR="$T/heavy" FLEET_HEAVY_PRIORITY=0
mkdir -p "$FLEET_HEAVY_DIR"
printf '#!/bin/sh\nexit 0\n' > "$T/curl" && chmod +x "$T/curl"
printf 'source change\n' > "$T/repo/source.py"
git -C "$T/repo" add source.py
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q -m source
tree=$(git -C "$T/repo" rev-parse 'HEAD^{tree}')
rec="$C/$tree.fast.json"
wait_record() {
  local end=$((SECONDS+20))
  while [ "$SECONDS" -lt "$end" ]; do
    [ -f "$rec" ] && [ -n "$(jq -r '.done // empty' "$rec" 2>/dev/null)" ] && return 0
    sleep .1
  done
  echo 'worker timed out' >&2; return 1
}
printf 'CHECK_FAST_CMD=%q\nCHECK_FAST_TIMEOUT=15\n' 'echo "fast-gate: passed: tests/source.test.py"; echo "fast-gate: PASS (1 suite(s) for 1 changed path(s))"' >> "$FLEET_CHECK_CONF"
(cd "$T/repo" && bash "$HERE/bin/fleet-check" --fast) >/dev/null
wait_record
[ "$(jq -r .state "$rec")" = PASS ]
[ "$(jq -r .verdict_source "$rec")" = producer-line ]
# A declared producer that prints a suite-shaped line but no declared PASS must
# not manufacture a verdict from rc=0 and output.
printf 'synthetic branch change\n' >> "$T/repo/source.py"
git -C "$T/repo" add source.py
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q -m synthetic
tree=$(git -C "$T/repo" rev-parse 'HEAD^{tree}')
rec="$C/$tree.fast.json"
printf 'CHECK_FAST_CMD=%q\nCHECK_FAST_TIMEOUT=15\n' 'echo "fast-gate: passed: tests/source.test.py"; echo synthetic-output' >> "$FLEET_CHECK_CONF"
(cd "$T/repo" && bash "$HERE/bin/fleet-check" --fast) >/dev/null
wait_record
[ "$(jq -r .state "$rec")" = UNKNOWN ]
[ "$(jq -r .verdict_source "$rec")" = unverified ]
# A declared producer can honestly PASS with unknown scope (e.g. aifocus), unless
# this repository itself opts into required coverage.
printf 'opaque scope\n' >> "$T/repo/source.py"
git -C "$T/repo" add source.py
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q -m opaque
tree=$(git -C "$T/repo" rev-parse 'HEAD^{tree}')
rec="$C/$tree.fast.json"
printf 'CHECK_FAST_CMD=%q\nCHECK_FAST_PASS_RE=%q\nCHECK_FAST_TIMEOUT=15\n' 'echo "gate: OK"' '^gate: OK$' >> "$FLEET_CHECK_CONF"
(cd "$T/repo" && bash "$HERE/bin/fleet-check" --fast) >/dev/null
wait_record
[ "$(jq -r .state "$rec")" = PASS ]
[ "$(jq -r .coverage.coverage "$rec")" = UNKNOWN ]
[ "$(jq -r .verdict_source "$rec")" = producer-line ]
[ "$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD | jq -r .state)" = PASS ]
# The same declared producer contract must CLEAR with real suite evidence when
# this repo REQUIRES coverage. Without this positive arm, a blanket refusal of
# every required-coverage PASS would satisfy the UNKNOWN-only fixture below.
printf 'required positive change\n' >> "$T/repo/source.py"
git -C "$T/repo" add source.py
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q -m required-positive
tree=$(git -C "$T/repo" rev-parse 'HEAD^{tree}')
rec="$C/$tree.fast.json"
printf 'CHECK_FAST_COVERAGE_REQUIRED=1\nCHECK_FAST_CMD=%q\n' 'echo "fast-gate: passed: tests/source.test.py"; echo "gate: OK"' >> "$FLEET_CHECK_CONF"
(cd "$T/repo" && bash "$HERE/bin/fleet-check" --fast) >/dev/null
wait_record
[ "$(jq -r .state "$rec")" = PASS ]
[ "$(jq -r .coverage.coverage "$rec")" = KNOWN ]
[ "$(jq -r .verdict_source "$rec")" = producer-line ]
[ "$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD | jq -r .state)" = PASS ]
# Keep the producer PASS contract and required-coverage flag unchanged, but
# remove only the suite evidence. The producer still says PASS; coverage must
# now make this a non-verdict, including on later status reads.
printf 'requires coverage\n' >> "$T/repo/source.py"
git -C "$T/repo" add source.py
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q -m required
tree=$(git -C "$T/repo" rev-parse 'HEAD^{tree}')
rec="$C/$tree.fast.json"
printf 'CHECK_FAST_CMD=%q\n' 'echo "gate: OK"' >> "$FLEET_CHECK_CONF"
(cd "$T/repo" && bash "$HERE/bin/fleet-check" --fast) >/dev/null
wait_record
[ "$(jq -r .state "$rec")" = UNKNOWN ]
[ "$(jq -r .state_reason "$rec")" = 'declared fast gate requires recognized coverage' ]
[ "$(jq -r .coverage.coverage "$rec")" = UNKNOWN ]
[ "$(python3 "$verifier" log "$(jq -r .log "$rec")" '^gate: OK$' "$no_work_re" | jq -r .state)" = PASS ]
[ "$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD | jq -r .state)" = UNKNOWN ]
# A fresh POLICY-ERA record with coverage entirely MISSING also cannot clear;
# unlike a pre-policy legacy record, this absence is not grandfathered. Plant a
# raw PASS with valid declared proof so coverage absence alone decides the read.
contract=$(python3 "$verifier" log "$(jq -r .log "$rec")" '^gate: OK$' "$no_work_re" | jq -r .pass_contract)
jq --arg contract "$contract" 'del(.coverage) | .state="PASS" | .verdict_policy=1 | .verdict_source="producer-line" | .pass_contract=$contract | .coverage={coverage:"KNOWN"}' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"
[ "$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD | jq -r .state)" = PASS ]
jq 'del(.coverage)' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"
missing_status=$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD)
[ "$(jq -r .state <<<"$missing_status")" = UNKNOWN ]
[ "$(jq -r .error <<<"$missing_status")" = 'declared fast gate requires recognized coverage' ]
[ "$(jq -r .state "$rec")" = PASS ]  # reading must not rewrite the raw record
# Exempt changed files can be a certified no-suite PASS only when the repo declares
# that exact no-work line as an accepted outcome; required suite coverage is bypassed.
printf 'documentation only\n' >> "$T/repo/source.py"
git -C "$T/repo" add source.py
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q -m exempt
tree=$(git -C "$T/repo" rev-parse 'HEAD^{tree}')
rec="$C/$tree.fast.json"
printf 'CHECK_FAST_CMD=%q\nCHECK_FAST_NO_WORK_RE=%q\nCHECK_FAST_NO_WORK_POLICY=pass\n' 'echo "fast-gate: no suites affected by 1 changed file(s)"' '^fast-gate: no suites affected by' >> "$FLEET_CHECK_CONF"
(cd "$T/repo" && bash "$HERE/bin/fleet-check" --fast) >/dev/null
wait_record
[ "$(jq -r .state "$rec")" = PASS ]
[ "$(jq -r .verdict_source "$rec")" = producer-no-work-exempt ]
[ "$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD | jq -r .state)" = PASS ]
# A manifest-only producer certifies ran=0 with failed=0 and exposes its distinct
# basis in the raw record; no bare PASS token or mapped suite is required.
printf 'manifest-only change\n' >> "$T/repo/source.py"
git -C "$T/repo" add source.py
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q -m manifest
tree=$(git -C "$T/repo" rev-parse 'HEAD^{tree}')
rec="$C/$tree.fast.json"
printf 'CHECK_FAST_CMD=%q\nCHECK_FAST_MANIFEST_RE=%q\nCHECK_FAST_TIMEOUT=15\n' 'echo "GATE-COVERAGE-MANIFEST tier=escalated tree=abc changed=0 ran=0 skipped=1 browser=none unknown=0 escalated=yes graph=INCOMPLETE failed=0 total_ms=2"' "$manifest_re" > "$FLEET_CHECK_CONF"
(cd "$T/repo" && bash "$HERE/bin/fleet-check" --fast) >/dev/null
wait_record
[ "$(jq -r .state "$rec")" = PASS ]
[ "$(jq -r .verdict_source "$rec")" = producer-manifest ]
[ "$(jq -r .producer_escalation "$rec")" = graph-incomplete ]
manifest_status=$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD)
[ "$(jq -r .state <<<"$manifest_status")" = PASS ]
[ "$(jq -r .verdict_escalation <<<"$manifest_status")" = graph-incomplete ]
# An undeclared producer keeps its old rc-derived PASS, but labels it honestly.
printf 'another change\n' >> "$T/repo/source.py"
git -C "$T/repo" add source.py
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q -m undeclared
tree=$(git -C "$T/repo" rev-parse 'HEAD^{tree}')
rec="$C/$tree.fast.json"
printf 'CHECK_FAST_CMD=%q\nCHECK_FAST_TIMEOUT=15\n' 'echo "fast-gate: passed: tests/source.test.py"; echo synthetic-output' > "$FLEET_CHECK_CONF"
(cd "$T/repo" && bash "$HERE/bin/fleet-check" --fast) >/dev/null
wait_record
[ "$(jq -r .state "$rec")" = PASS ]
[ "$(jq -r .verdict_source "$rec")" = implied-from-rc-so-output ]
resolved=$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD)
[ "$(jq -r .state <<<"$resolved")" = PASS ]
[ "$(jq -r .verdict_source <<<"$resolved")" = implied-from-rc-so-output ]
[ "$(jq -r .verdict_reason <<<"$resolved")" = 'no producer contract declared' ]
# P2 reviewer repro: a pre-policy PASS with NO log/source must never be quoted
# as retrospectively verified in the human cached-PASS line.
jq --arg log "$T/no-such-log" 'del(.verdict_source, .verdict_policy) | .log=$log' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"
cached_human=$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --fast)
[[ "$cached_human" == *'PASS (cached) [implied-from-rc-so-output (no producer contract declared)]'* ]]
[[ "$cached_human" != *'producer-line-verified-by-retrospective-log'* ]]
# P1 fleet-l70fk: the merger can be a SEPARATE clone with a different
# git-common-dir, yet the same remote repository. Produce in one checkout and
# read from both; repo stays provenance rather than a read gate.
git -C "$T/repo" remote add origin https://github.int.exe.xyz/example/same.git
git clone -q -b fleet/test "$T/repo" "$T/merger"
git -C "$T/merger" remote set-url origin https://github.int.exe.xyz/example/same.git
[ "$(git -C "$T/repo" rev-parse --path-format=absolute --git-common-dir)" != "$(git -C "$T/merger" rev-parse --path-format=absolute --git-common-dir)" ]
contract=$(python3 "$verifier" log "$T/pass.log" "$pass_re" "$no_work_re" | jq -r .pass_contract)
old_cited=$(jq -r .verdict_log "$rec")
# The certified source must cite the SAME preserved PASS log it reads; rq5ix
# refuses a record that merely changes .log while retaining an earlier cited
# .verdict_log from a synthetic attempt.
jq --arg log "$T/pass.log" --arg contract "$contract" --arg repo "$T/repo" '.repo=$repo | .log=$log | .verdict_log=$log | .coverage={coverage:"KNOWN"} | .verdict_policy=1 | .verdict_source="producer-line" | .pass_contract=$contract' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"
printf 'CHECK_FAST_PASS_RE=%q\nCHECK_FAST_NO_WORK_RE=%q\nCHECK_FAST_CONTRACT_OWNER=%q\n' "$pass_re" "$no_work_re" "$T/repo/.git" > "$FLEET_CHECK_CONF"
# rq5ix: switching only .log back to PASS must NOT override a stale cited
# .verdict_log. Keep that negative control before restoring the aligned proof.
jq --arg cited "$old_cited" '.verdict_log=$cited' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"
[ "$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD | jq -r .state)" = UNKNOWN ]
jq --arg log "$T/pass.log" '.verdict_log=$log' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"
producer_status=$(cd "$T/repo" && bash "$HERE/bin/fleet-check" --status --fast HEAD)
merger_status=$(cd "$T/merger" && bash "$HERE/bin/fleet-check" --status --fast HEAD)
[ "$(jq -r .state <<<"$producer_status")" = PASS ]
[ "$(jq -r .state <<<"$merger_status")" = PASS ]
[ "$(jq -r .verdict_source <<<"$merger_status")" = producer-line ]
[ "$(jq -r .produced_in <<<"$merger_status")" = "$T/repo" ]
# A genuine declaration change is still a refusal from either reader.
printf 'CHECK_FAST_PASS_RE=%q\nCHECK_FAST_NO_WORK_RE=%q\nCHECK_FAST_CONTRACT_OWNER=%q\n' '^different: PASS$' "$no_work_re" "$T/repo/.git" > "$FLEET_CHECK_CONF"
changed_status=$(cd "$T/merger" && bash "$HERE/bin/fleet-check" --status --fast HEAD)
[ "$(jq -r .state <<<"$changed_status")" = UNKNOWN ]
[[ "$(jq -r .error <<<"$changed_status")" == *'contract changed'* ]]
# A different origin with an identical tree does not inherit this declaration.
git clone -q -b fleet/test "$T/repo" "$T/foreign-clone"
git -C "$T/foreign-clone" remote set-url origin https://github.int.exe.xyz/example/other.git
foreign_status=$(cd "$T/foreign-clone" && bash "$HERE/bin/fleet-check" --status --fast HEAD)
[ "$(jq -r .state <<<"$foreign_status")" = UNKNOWN ]
# Fresh records stamp an origin identity BEFORE the worker starts. A merger
# reads the same tree after its producer checkout has been removed; the owner
# config lives in a third persistent clone, not in the ephemeral producer.
git clone -q -b fleet/test "$T/repo" "$T/owner"
git -C "$T/owner" remote set-url origin https://github.int.exe.xyz/example/same.git
printf 'stamped producer change\n' >> "$T/repo/source.py"
git -C "$T/repo" add source.py
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q -m stamped
tree=$(git -C "$T/repo" rev-parse 'HEAD^{tree}')
rec="$C/$tree.fast.json"
printf 'CHECK_FAST_CMD=%q\nCHECK_FAST_PASS_RE=%q\nCHECK_FAST_NO_WORK_RE=%q\nCHECK_FAST_CONTRACT_OWNER=%q\nCHECK_FAST_TIMEOUT=15\n' 'echo "fast-gate: passed: tests/source.test.py"; echo "fast-gate: PASS (1 suite(s) for 1 changed path(s))"' "$pass_re" "$no_work_re" "$T/owner/.git" > "$FLEET_CHECK_CONF"
(cd "$T/repo" && bash "$HERE/bin/fleet-check" --fast) >/dev/null
wait_record
[ "$(jq -r .state "$rec")" = PASS ]
[ "$(jq -r .producer_repo_id "$rec")" = example/same ]
[ "$(jq -r .identity_basis "$rec")" = stamped-origin ]
git -C "$T/merger" fetch -q "$T/repo" fleet/test
git -C "$T/merger" checkout -q --detach FETCH_HEAD
# A contradicting stamp must refuse even while the legacy .repo still exists.
jq '.producer_repo_id="example/other"' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"
[ "$(cd "$T/merger" && bash "$HERE/bin/fleet-check" --status --fast HEAD | jq -r .state)" = UNKNOWN ]
jq '.producer_repo_id="example/same"' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"
rm -rf "$T/repo"
stamped_status=$(cd "$T/merger" && bash "$HERE/bin/fleet-check" --status --fast HEAD)
[ "$(jq -r .state <<<"$stamped_status")" = PASS ]
[ "$(jq -r .identity_basis <<<"$stamped_status")" = stamped-origin ]
# Legacy has no stable id. Losing its producer PATH removes clearance, not the
# historical account: --history is explicitly not a decision read.
jq 'del(.producer_repo_id, .identity_basis)' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"
before=$(sha256sum "$rec" | cut -d' ' -f1)
legacy_status=$(cd "$T/merger" && bash "$HERE/bin/fleet-check" --status --fast HEAD)
[ "$(jq -r .state <<<"$legacy_status")" = UNKNOWN ]
[ "$(jq -r .error <<<"$legacy_status")" = 'legacy producer checkout missing; identity and independence unverified' ]
history=$(cd "$T/merger" && bash "$HERE/bin/fleet-check" --history --fast HEAD)
[ "$(jq -r .state <<<"$history")" = HISTORICAL ]
[ "$(jq -r .raw_state <<<"$history")" = PASS ]
[ "$(jq -r .record.repo <<<"$history")" = "$T/repo" ]
[ "$before" = "$(sha256sum "$rec" | cut -d' ' -f1)" ]
# Even a cache MISS on either read API must not create ~/.fleet/checks.
mkdir -p "$T/empty-home"
[ "$(cd "$T/merger" && HOME="$T/empty-home" bash "$HERE/bin/fleet-check" --status --fast HEAD | jq -r .state)" = NONE ]
[ "$(cd "$T/merger" && HOME="$T/empty-home" bash "$HERE/bin/fleet-check" --history --fast HEAD | jq -r .state)" = NONE ]
[ ! -e "$T/empty-home/.fleet/checks" ]
printf 'producer verdict: passed\n'

#!/usr/bin/env bash
# The fast gate must RUN EVERY ROW that matches, not just the first (fleet-w7so).
#
# WHY (an independent reviewer found this in the new-project scaffold, and the hub's own gate had the same
# shape): `suites_for()` returned after the first matching row, so a row APPENDED for a module that already
# had one was silently dropped. A lane could add coverage to suite-map.tsv, watch the gate stay green, and
# believe its new suite had run. That is a false green in the core gate of every scaffolded project - the
# one failure the gate exists to prevent - and it is the same class as a suite that runs nothing and exits 0.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fails=0; total=0
pass() { total=$((total+1)); printf '  ok   %s\n' "$1"; }
fail() { total=$((total+1)); printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }

# Exercise the real hub gate against a throwaway repo with two rows for ONE module.
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/tests" "$T/src" "$T/remote"
cp "$HERE/remote/fast-gate.sh" "$T/remote/"
for s in alpha beta gamma; do printf '#!/bin/bash\necho "RAN %s"\nexit 0\n' "$s" > "$T/tests/$s.test.sh"; done
cat > "$T/remote/check-map.tsv" <<'MAP'
src/mod.js	alpha
src/mod.js	beta
src/other.js	gamma
MAP
cd "$T" || exit 1
git init -q . && git config user.email t@t && git config user.name t
echo x > src/mod.js && git add src remote tests && git commit -qm init
echo y >> src/mod.js

out=$(bash remote/fast-gate.sh --base HEAD 2>&1)
case "$out" in *"RAN alpha"*) pass "the first matching row runs" ;; *) fail "first row did not run: $(printf '%s' "$out" | tail -3)" ;; esac
case "$out" in *"RAN beta"*) pass "a SECOND row for the same module also runs (fleet-w7so)" ;; *) fail "second row silently dropped - the false green this test exists for" ;; esac
case "$out" in *"RAN gamma"*) fail "an unrelated module's suite ran" ;; *) pass "an unrelated module's suite is not selected" ;; esac

# The PASS summary must count the paths it actually gated (fleet-lfo14). It counted SEPARATORS in a
# newline-joined list, so this run - exactly one changed path, src/mod.js - printed "0 changed path(s)" while
# the same run's coverage block named that file: two numbers about one run, disagreeing, with nothing to
# arbitrate. Asserted on the printed artefact, so a rewrite of the line has to keep the number honest.
case "$out" in
  *"for 1 changed path(s)"*) pass "the summary counts the one changed path it gated" ;;
  *) fail "the PASS summary miscounts changed paths: $(printf '%s' "$out" | grep -m1 '^fast-gate:') (fleet-lfo14)" ;;
esac

# A module with no row must still fail loudly. Commit the mapped change first, so THIS case changes exactly
# one file: otherwise src/mod.js is still modified from the case above, its suites run, and the gate exits 1
# for the suite reason rather than the unmapped reason - which is what my first version measured.
git add src/mod.js && git commit -qm "the mapped change from the case above"
echo z > src/unmapped.js
# The gate's scratch output MUST live in THIS run's temp dir ($T, whose removal is already the EXIT trap above):
# a fixed /tmp path is shared state that two concurrent gates disagree about - one run's grep reads the other
# run's output, which is a false PASS or a false FAIL depending on which run won. This suite now runs on every
# map edit (fleet-mvsx), so the collision stopped being rare.
#
# Asserted on the ARTEFACT, not on the name of the variable (fleet-3p8q): the previous guard was
# `case "$out_file" in "$T"/*) ;; ...` and $out_file is assigned one line above it, so it was true by
# CONSTRUCTION - an edit that redirected the gate elsewhere while leaving the variable alone would have passed
# it, and the guard proved nothing about where the bytes went. So instead: delete the file first, so its
# existence afterwards proves THIS run wrote it; require it to be non-empty and to name the unmapped path; and
# require the historical shared path to be untouched by this run.
out_file="$T/fg.out"
rm -f "$out_file"
shared=/tmp/.fg.out                      # the fixed path this suite itself used to write (fleet-mvsx)
# Fingerprint CONTENT + nanosecond mtime + inode, not second-resolution mtime + size (fleet-xuiky): a gate run's
# output is the same shape for any run, so an overwrite that lands inside the same second with the same byte
# count leaves `%Y.%s` unchanged - this assertion would pass while the file had in fact been written, which is
# exactly the false green it exists to prevent. Content catches an equal-size rewrite, `%y` (nanosecond
# resolution) catches a fast one, and the inode catches a rename-into-place.
fingerprint() { if [ -e "$1" ]; then stat -c '%y|%s|%i' "$1"; cksum < "$1"; else echo absent; fi; }
shared_before=$(fingerprint "$shared")
bash remote/fast-gate.sh --base HEAD >"$out_file" 2>&1; rc=$?
[ "$rc" -ne 0 ] && pass "an unmapped changed file fails the gate (exit $rc)" || fail "an unmapped changed file exited 0 - a silent no-op gate"
[ -s "$out_file" ] && pass "the gate's output is in a file THIS run wrote under \$T" || fail "no scratch output was written under \$T"
grep -q "src/unmapped.js" "$out_file" && pass "and it names the file" || fail "it does not name the unmapped file"
shared_after=$(fingerprint "$shared")
[ "$shared_before" = "$shared_after" ] \
  && pass "and this run wrote nothing to the shared path $shared (fleet-mvsx)" \
  || fail "this run wrote to the shared path $shared - concurrent gates would collide (fleet-mvsx)"

# A check-map row that names a suite which does not exist is a CONFIGURATION ERROR,
# not an unmapped path (fleet-5vkn). It must fail loudly with a distinct error message at map-load time.
cat > "$T/remote/check-map.tsv" <<'MAP'
src/mod.js	alpha
src/broken.js	missing-suite
MAP
echo "broken" > src/broken.js
out_broken="$T/fg-broken.out"
bash remote/fast-gate.sh --base HEAD >"$out_broken" 2>&1; rc_broken=$?
[ "$rc_broken" -ne 0 ] && pass "a row naming a missing suite fails the gate (exit $rc_broken)" || fail "missing suite exited 0"
if grep -q "check-map configuration error" "$out_broken" && grep -q "tests/missing-suite.test.sh does not exist" "$out_broken"; then
  pass "and it reports a check-map configuration error naming the missing suite"
else
  fail "missing suite output: $(cat "$out_broken")"
fi

# A check-map row with an inline comment is a format error (fleet-y2r0 / fleet-5vkn).
cat > "$T/remote/check-map.tsv" <<'MAP'
src/inline.js	alpha # inline comment forbidden
MAP
echo "inline" > src/inline.js
out_inline="$T/fg-inline.out"
bash remote/fast-gate.sh --base HEAD >"$out_inline" 2>&1; rc_inline=$?
[ "$rc_inline" -ne 0 ] && pass "an inline comment in check-map fails the gate (exit $rc_inline)" || fail "inline comment exited 0"
grep -q "INLINE comment" "$out_inline" && pass "and it reports an inline comment format error" || fail "inline comment output: $(cat "$out_inline")"

# An on-disk suite that is unreachable from every row in check-map must be detected (fleet-pf4t).
# This is the reviewer's reproduction: an orphan suite in tests/ must not pass unnoticed.
cat > "$T/remote/check-map.tsv" <<'MAP'
src/mod.js	alpha
MAP
printf '#!/bin/bash\nexit 0\n' > "$T/tests/orphan-fixture.test.sh"
t_unreachable=()
t_mapped=()
while IFS=$'\t' read -r _p list _r || [ -n "$_p" ]; do
  case "$_p" in ''|\#*) continue ;; esac
  for s in $list; do [ "$s" != '<the suite itself>' ] && t_mapped+=("$s"); done
done < "$T/remote/check-map.tsv"
for tf in "$T/tests/"*.test.sh; do
  [ -f "$tf" ] || continue
  ts=$(basename "$tf" .test.sh)
  case " ${t_mapped[*]-} " in
    *" $ts "*) ;;
    *) t_unreachable+=("$ts") ;;
  esac
done
if [ ${#t_unreachable[@]} -gt 0 ] && case " ${t_unreachable[*]} " in *" orphan-fixture "*) true ;; *) false ;; esac; then
  pass "an unreachable on-disk suite is detected as unmapped (fleet-pf4t)"
else
  fail "unreachable on-disk suite was not detected: ${t_unreachable[*]-none}"
fi
rm -f "$T/tests/orphan-fixture.test.sh"

# Documented deliberate omission satisfies reachability without adding gate cost (fleet-5hh7).
cat > "$T/remote/check-map.tsv" <<'MAP'
src/mod.js	alpha
src/other.js	gamma
#   omitted-from-fast: beta (deliberate omission fixture)
MAP
printf '#!/bin/bash\nexit 0\n' > "$T/tests/beta.test.sh"
t_unreachable=()
t_mapped=()
t_omitted=()
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    *'omitted-from-fast:'*)
      t_omitted_name=$(sed -E 's/.*omitted-from-fast:[[:space:]]*([a-zA-Z0-9_-]+).*/\1/' <<<"$line")
      [ -n "$t_omitted_name" ] && t_omitted+=("$t_omitted_name")
      continue
      ;;
    ''|\#*) continue ;;
  esac
  IFS=$'\t' read -r _p list _r <<<"$line"
  for s in $list; do [ "$s" != '<the suite itself>' ] && t_mapped+=("$s"); done
done < "$T/remote/check-map.tsv"
for tf in "$T/tests/"*.test.sh; do
  [ -f "$tf" ] || continue
  ts=$(basename "$tf" .test.sh)
  case " ${t_mapped[*]-} ${t_omitted[*]-} " in
    *" $ts "*) ;;
    *) t_unreachable+=("$ts") ;;
  esac
done
if [ ${#t_unreachable[@]} -eq 0 ]; then
  pass "documented deliberate omission satisfies reachability without adding row (fleet-5hh7)"
else
  fail "omitted suite was flagged unreachable: ${t_unreachable[*]}"
fi
rm -f "$T/tests/beta.test.sh"

# --- COMMAND-NOT-FOUND LEAK DETECTION (fleet-twyga) ---
# A suite whose own output contains bash's "line N: <cmd>: command not found" or "not found" must fail
# the gate even when it exits 0: an unexecutable arm never ran and reads as false coverage.
cat > "$T/tests/leak.test.sh" <<'EOF'
#!/bin/bash
echo "LEAK_STUB_HEADER"
this_nonexistent_command_call_fails
echo "LEAK_STUB_TRAILER"
exit 0
EOF
chmod +x "$T/tests/leak.test.sh"

cat > "$T/tests/control.test.sh" <<'EOF'
#!/bin/bash
echo "CONTROL_STUB_HEADER"
echo "eq: command not found"
echo "eq: not found"
echo "CONTROL_STUB_TRAILER"
exit 0
EOF
chmod +x "$T/tests/control.test.sh"

cat > "$T/tests/failing.test.sh" <<'EOF'
#!/bin/bash
echo "FAILING_STUB_HEADER"
exit 42
EOF
chmod +x "$T/tests/failing.test.sh"

cat > "$T/remote/check-map.tsv" <<'MAP'
src/leak.js	leak
src/control.js	control
src/failing.js	failing
MAP

touch "$T/src/leak.js" "$T/src/control.js" "$T/src/failing.js"
git add -A && git commit -qm "clean untracked and add leak/control/failing test fixtures"

# Arm 1 & 2: leak fixture (exits 0, but leaks real bash not-found diagnostic)
echo "trigger-leak" >> "$T/src/leak.js"
out_leak=$(bash remote/fast-gate.sh --base HEAD 2>&1); rc_leak=$?
git checkout -q src/leak.js

[ "$rc_leak" -ne 0 ] \
  && pass "a stub suite that exits 0 but leaks a real bash not-found diagnostic fails the gate (fleet-twyga)" \
  || fail "suite with leaked not-found diagnostic exited 0 (rc=$rc_leak)"

if grep -q "fast-gate: FAIL - leak leaked a not-found diagnostic while reporting its own result:" <<<"$out_leak" && \
   grep -E -q "line [0-9]+: this_nonexistent_command_call_fails: command not found" <<<"$out_leak"; then
  pass "and the gate names that suite and quotes the offending diagnostic line"
else
  fail "gate output did not name leak suite and quote diagnostic: $(printf '%s\n' "$out_leak" | tail -4)"
fi

# Arm 3: CONTROL fixture (exits 0, prints bare "eq: command not found" and "eq: not found" -> gate PASSes)
echo "trigger-control" >> "$T/src/control.js"
out_control=$(bash remote/fast-gate.sh --base HEAD 2>&1); rc_control=$?
git checkout -q src/control.js

if [ "$rc_control" -eq 0 ] && grep -q "fast-gate: PASS" <<<"$out_control" && ! grep -q "leaked a not-found diagnostic" <<<"$out_control"; then
  pass "CONTROL: a stub suite printing bare 'command not found' with no line number still PASSes (hazard guard)"
  pass "fleet-kap6p CONTROL: bare-prose 'not found' without line number still PASSes (hazard guard)"
else
  fail "control suite with bare phrase failed the gate (rc=$rc_control): $(printf '%s\n' "$out_control" | tail -4)"
fi

# Arm 4: regression guard on non-zero exit (exits non-zero without leaked diagnostic -> still FAILs)
echo "trigger-failing" >> "$T/src/failing.js"
out_failing=$(bash remote/fast-gate.sh --base HEAD 2>&1); rc_failing=$?
git checkout -q src/failing.js

if [ "$rc_failing" -ne 0 ] && grep -q "fast-gate: FAIL (failing)" <<<"$out_failing" && ! grep -q "leaked a not-found diagnostic" <<<"$out_failing"; then
  pass "a stub suite that exits non-zero as before still fails the gate (regression guard)"
else
  fail "failing suite regression guard failed (rc=$rc_failing): $(printf '%s\n' "$out_failing" | tail -4)"
fi

# Arm 5: assert gate log still CONTAINS stub suites' output (capture did not swallow it)
if grep -q "LEAK_STUB_HEADER" <<<"$out_leak" && grep -q "LEAK_STUB_TRAILER" <<<"$out_leak" && \
   grep -q "CONTROL_STUB_HEADER" <<<"$out_control" && grep -q "CONTROL_STUB_TRAILER" <<<"$out_control" && \
   grep -q "FAILING_STUB_HEADER" <<<"$out_failing"; then
  pass "the gate log still contains the stub suites' output (capture is replayed)"
else
  fail "gate log swallowed suite output: leak_out=$(grep -c 'STUB' <<<"$out_leak") control_out=$(grep -c 'STUB' <<<"$out_control") fail_out=$(grep -c 'STUB' <<<"$out_failing")"
fi

# Arm 6: verify unmatched and matched cases do not duplicate suite name in summary
if ! grep -q "fast-gate: FAIL (.*failing.*failing.*)" <<<"$out_failing" && ! grep -q "fast-gate: FAIL (.*leak.*leak.*)" <<<"$out_leak"; then
  pass "neither matched nor unmatched case reports the failing suite twice in summary"
else
  fail "failing suite reported multiple times in summary"
fi

# fleet-7nc6d: reproduce the reviewer's PATH-first tee shim. The diagnostic and verdict must be
# identical whether tee is present or broken: the gate must never depend on tee for its capture.
mkdir -p "$T/.git/shims"
cat > "$T/.git/shims/tee" <<'EOF'
#!/bin/bash
cat
echo "tee: forced capture failure" >&2
exit 1
EOF
chmod +x "$T/.git/shims/tee"
echo "trigger-leak" >> "$T/src/leak.js"
out_shim=$(PATH="$T/.git/shims:$PATH" bash remote/fast-gate.sh --base HEAD 2>&1); rc_shim=$?
git checkout -q src/leak.js
if [ "$rc_shim" -eq "$rc_leak" ] && [ "$rc_shim" -ne 0 ] &&
   grep -q "fast-gate: FAIL (leak)" <<<"$out_shim" &&
   grep -q "this_nonexistent_command_call_fails: command not found" <<<"$out_shim" &&
   grep -q "fast-gate: FAIL - leak leaked a not-found diagnostic" <<<"$out_shim" &&
   ! grep -q "tee: forced capture failure" <<<"$out_shim"; then
  pass "REVIEWER REPRO: a PATH-first failing tee shim leaves the diagnostic and FAIL verdict unchanged"
else
  fail "tee shim changed the result (normal=$rc_leak shim=$rc_shim): $(printf '%s\n' "$out_shim" | tail -5)"
fi

# fleet-7lucc: the "uncreatable capture directory fails closed" arm is obsolete because there is
# no capture directory (output is held in memory). Its intent is preserved: with TMPDIR pointed
# at a nonexistent path, a suite that leaks a diagnostic still FAILs (a broken TMPDIR cannot mask evidence).
mkdir -p "$T/missing-parent"
echo "trigger-leak" >> "$T/src/leak.js"
out_no_dir=$(TMPDIR="$T/missing-parent/no-such-dir" bash remote/fast-gate.sh --base HEAD 2>&1); rc_no_dir=$?
git checkout -q src/leak.js
if [ "$rc_no_dir" -ne 0 ] && grep -q "fast-gate: FAIL - leak leaked a not-found diagnostic" <<<"$out_no_dir" &&
   grep -q "fast-gate: FAIL (leak)" <<<"$out_no_dir" &&
   grep -q "this_nonexistent_command_call_fails: command not found" <<<"$out_no_dir" &&
   ! grep -q "fast-gate: PASS" <<<"$out_no_dir"; then
  pass "with broken TMPDIR, a suite that leaks a diagnostic still fails (broken TMPDIR cannot mask evidence)"
else
  fail "broken TMPDIR did not fail suite leaking diagnostic (rc=$rc_no_dir): $out_no_dir"
fi

# grep exit 2 is a scan failure, not the normal "no matching diagnostic" status 1.
# fleet-7lucc: with in-memory capture, grep scans stdin rather than a .log file,
# so the shim triggers on the diagnostic scan's -m flag rather than a .log filename.
cat > "$T/.git/shims/grep" <<'EOF'
#!/bin/bash
for a in "$@"; do [ "$a" = "-m" ] && exit 2; done
exec /usr/bin/grep "$@"
EOF
chmod +x "$T/.git/shims/grep"
echo "trigger-control" >> "$T/src/control.js"
out_scan=$(PATH="$T/.git/shims:$PATH" bash remote/fast-gate.sh --base HEAD 2>&1); rc_scan=$?
git checkout -q src/control.js
rm -f "$T/.git/shims/grep"
if [ "$rc_scan" -ne 0 ] && grep -q "fast-gate: FAIL - control output capture could not be scanned (grep exit 2)" <<<"$out_scan" &&
   grep -q "fast-gate: FAIL (control)" <<<"$out_scan" && ! grep -q "fast-gate: PASS" <<<"$out_scan"; then
  pass "a grep scan error fails closed instead of certifying a suite"
else
  fail "grep scan error did not fail closed (rc=$rc_scan): $out_scan"
fi

# A silent success creates an empty, readable capture; it is not a capture failure.
printf '#!/bin/bash\nexit 0\n' > "$T/tests/silent.test.sh"
echo -e 'src/silent.js\tsilent' >> "$T/remote/check-map.tsv"
touch "$T/src/silent.js"
git add src/silent.js tests/silent.test.sh remote/check-map.tsv && git commit -qm 'add silent suite control'
echo "trigger-silent" >> "$T/src/silent.js"
out_silent=$(bash remote/fast-gate.sh --base HEAD 2>&1); rc_silent=$?
git checkout -q src/silent.js
if [ "$rc_silent" -eq 0 ] && grep -q "fast-gate: PASS (1 suite(s)" <<<"$out_silent" &&
   ! grep -q "capture.*missing\|capture.*scanned" <<<"$out_silent"; then
  pass "CONTROL: a silent zero-exit suite produces an empty capture and PASSes"
else
  fail "silent suite failed (rc=$rc_silent): $out_silent"
fi

# fleet-7lucc: reviewer repro. Under a file-size limit (simulating full /tmp via ulimit -f 4),
# file-based capture was truncated at 4 KiB, dropping later diagnostics and falsely passing.
# With in-memory capture, the late diagnostic reaches the gate, the gate exits non-zero,
# and quotes the offending line.
cat > "$T/tests/trunc.test.sh" <<'EOF'
#!/bin/bash
for i in $(seq 1 200); do
  echo "ok $i - padding output line to exceed 4 KiB file limit"
done
undefined_helper_call_late
exit 0
EOF
chmod +x "$T/tests/trunc.test.sh"
echo -e 'src/trunc.js\ttrunc' >> "$T/remote/check-map.tsv"
touch "$T/src/trunc.js"
git add src/trunc.js tests/trunc.test.sh remote/check-map.tsv && git commit -qm 'add trunc repro fixture'
echo "trigger-trunc" >> "$T/src/trunc.js"
out_trunc=$( ( trap '' XFSZ; ulimit -f 4; bash remote/fast-gate.sh --base HEAD 2>&1 ) ); rc_trunc=$?
git checkout -q src/trunc.js

if [ "$rc_trunc" -ne 0 ] && grep -q "fast-gate: FAIL (trunc)" <<<"$out_trunc" &&
   grep -q "fast-gate: FAIL - trunc leaked a not-found diagnostic while reporting its own result:" <<<"$out_trunc" &&
   grep -E -q "line [0-9]+: undefined_helper_call_late: command not found" <<<"$out_trunc" &&
   ! grep -q "fast-gate: PASS" <<<"$out_trunc"; then
  pass "fleet-7lucc REGRESSION: late diagnostic under ulimit -f 4 reaches the gate and fails (reviewer repro)"
else
  fail "fleet-7lucc repro failed to fail or quote late diagnostic (rc=$rc_trunc): $(printf '%s\n' "$out_trunc" | tail -5)"
fi

# fleet-7lucc CONTROL: under the same file-size limit, a clean suite that prints and exits 0 still PASSes.
cat > "$T/tests/trunc_clean.test.sh" <<'EOF'
#!/bin/bash
for i in $(seq 1 200); do
  echo "ok $i - padding output line to exceed 4 KiB file limit"
done
exit 0
EOF
chmod +x "$T/tests/trunc_clean.test.sh"
echo -e 'src/trunc_clean.js\ttrunc_clean' >> "$T/remote/check-map.tsv"
touch "$T/src/trunc_clean.js"
git add src/trunc_clean.js tests/trunc_clean.test.sh remote/check-map.tsv && git commit -qm 'add trunc clean fixture'
echo "trigger-trunc-clean" >> "$T/src/trunc_clean.js"
out_trunc_clean=$( ( trap '' XFSZ; ulimit -f 4; bash remote/fast-gate.sh --base HEAD 2>&1 ) ); rc_trunc_clean=$?
git checkout -q src/trunc_clean.js

if [ "$rc_trunc_clean" -eq 0 ] && grep -q "fast-gate: PASS" <<<"$out_trunc_clean" &&
   ! grep -q "leaked a not-found diagnostic" <<<"$out_trunc_clean"; then
  pass "fleet-7lucc CONTROL: clean suite under ulimit -f 4 still PASSes (no false red)"
else
  fail "fleet-7lucc clean control failed under ulimit (rc=$rc_trunc_clean): $(printf '%s\n' "$out_trunc_clean" | tail -5)"
fi

# fleet-kap6p: a bash suite that runs an sh sub-script containing an undefined command,
# emitting dash's "path: N: cmd: not found" shape, then exits 0. The gate must fail and quote the not found line.
cat > "$T/tests/dash_leak.test.sh" <<'EOF'
#!/bin/bash
sh -c 'missing_dash_subscript_cmd'
exit 0
EOF
chmod +x "$T/tests/dash_leak.test.sh"
echo -e 'src/dash_leak.js\tdash_leak' >> "$T/remote/check-map.tsv"
touch "$T/src/dash_leak.js"
git add src/dash_leak.js tests/dash_leak.test.sh remote/check-map.tsv && git commit -qm 'add dash leak fixture'
echo "trigger-dash-leak" >> "$T/src/dash_leak.js"
out_dash=$(bash remote/fast-gate.sh --base HEAD 2>&1); rc_dash=$?
git checkout -q src/dash_leak.js

if [ "$rc_dash" -ne 0 ] && grep -q "fast-gate: FAIL (dash_leak)" <<<"$out_dash" &&
   grep -q "fast-gate: FAIL - dash_leak leaked a not-found diagnostic while reporting its own result:" <<<"$out_dash" &&
   grep -E -q ": [0-9]+: missing_dash_subscript_cmd: not found" <<<"$out_dash" &&
   ! grep -q "fast-gate: PASS" <<<"$out_dash"; then
  pass "fleet-kap6p: bash suite running sh sub-script with missing command fails gate and quotes not-found"
else
  fail "fleet-kap6p dash leak did not fail or quote diagnostic (rc=$rc_dash): $(printf '%s\n' "$out_dash" | tail -5)"
fi

# Static self-check: assert the diagnostic pattern matches bash and dash shapes and rejects bare prose
pattern_extracted=$(sed -n 's/.*matched_diag=\$(grep -E -m 1 "\([^"]*\)".*/\1/p' "$HERE/remote/fast-gate.sh")
static_failed=0
static_err=""

check_pos() {
  if ! grep -E -q "$pattern_extracted" <<<"$1"; then
    static_failed=1; static_err="expected match for: $1"
  fi
}
check_neg() {
  if grep -E -q "$pattern_extracted" <<<"$1"; then
    static_failed=1; static_err="expected NO match for: $1"
  fi
}

check_pos "tests/review-cadence.test.sh: line 1253: eq: command not found"
check_pos "tests/review-cadence.test.sh: line 1253: eq: not found"
check_pos "bash: line 1: foo_bar: command not found"
check_pos "bash: line 42: my_cmd: not found"
check_pos "sh: 1: eq: not found"
check_pos "dash: 10: helper: not found"
check_pos "/tmp/test.sh: 1: undefined_fn: not found"
check_pos "sub.sh: 999: some-tool: not found"

check_neg "eq: command not found"
check_neg "eq: not found"
check_neg "error: file not found"
check_neg "404: not found"
check_neg "line 12: not found"
check_neg ": not found"
check_neg ": 123: not found"
check_neg "CONTROL: a stub suite printing bare 'command not found' with no line number still PASSes (hazard guard)"
check_neg "fleet-kap6p CONTROL: bare-prose 'not found' without line number still PASSes (hazard guard)"
check_neg "a bash suite that runs an sh sub-script containing an undefined command, then exits 0 -> gate FAILs and quotes the not found line"

if [ "$static_failed" -eq 0 ]; then
  pass "static check: diagnostic pattern matches bash/dash shapes and rejects bare prose"
else
  fail "static check failed ($static_err)"
fi

rm -f "$T/tests/leak.test.sh" "$T/tests/control.test.sh" "$T/tests/failing.test.sh" "$T/tests/silent.test.sh" "$T/tests/trunc.test.sh" "$T/tests/trunc_clean.test.sh" "$T/tests/dash_leak.test.sh"

# --- STATIC INTEGRITY CHECK OF THE REPO'S REAL check-map.tsv (fleet-5vkn / fleet-pf4t / fleet-5hh7) ---
# A test that:
#   1. Every suite named in check-map.tsv exists on disk (forward check, fleet-5vkn)
#   2. Every suite on disk is reachable or deliberately omitted (reverse check, fleet-pf4t / fleet-5hh7)
REAL_MAP="$HERE/remote/check-map.tsv"
missing_suites=()
mapped_suites=()
omitted_suites=()
bad_rows=()
bin_fleet_row=""
lane_host_row=""
pick_model_row=""
verdict_words_row=""
lanes_row=""

while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    *'omitted-from-fast:'*)
      omitted_name=$(sed -E 's/.*omitted-from-fast:[[:space:]]*([a-zA-Z0-9_-]+).*/\1/' <<<"$line")
      omitted_reason=$(sed -E 's/.*omitted-from-fast:[[:space:]]*[a-zA-Z0-9_-]+[[:space:]]*(.*)/\1/' <<<"$line")
      if [ -n "$omitted_name" ]; then
        omitted_suites+=("$omitted_name")
        if [ ! -f "$HERE/tests/$omitted_name.test.sh" ]; then
          missing_suites+=("omitted-from-fast -> $omitted_name (tests/$omitted_name.test.sh does not exist)")
        fi
        # Deliberate omissions must state a reason (coord ruling on fleet-5vkn):
        if [ -z "$omitted_reason" ] || [ "$omitted_reason" = "$omitted_name" ]; then
          bad_rows+=("omitted-from-fast: $omitted_name lacks a stated reason")
        fi
      fi
      continue
      ;;
    ''|\#*) continue ;;
  esac
  IFS=$'\t' read -r pat list _rest <<<"$line"
  case "$list" in
    *'#'*) bad_rows+=("$pat: has an inline comment") ;;
  esac
  list="${list#"${list%%[![:space:]]*}"}"; list="${list%"${list##*[![:space:]]}"}"
  [ -z "$list" ] && { bad_rows+=("$pat: empty suite list"); continue; }
  [ "$pat" = "bin/fleet" ] && bin_fleet_row="$list"
  [ "$pat" = "remote/lane-host.mjs" ] && lane_host_row="$list"
  [ "$pat" = "remote/pick-model.sh" ] && pick_model_row="$list"
  [ "$pat" = "bin/fleet-verdict-words.sh" ] && verdict_words_row="$list"
  [ "$pat" = "remote/lanes.sh" ] && lanes_row="$list"
  if [ "$list" != '<the suite itself>' ]; then
    for s in $list; do
      mapped_suites+=("$s")
      if [ ! -f "$HERE/tests/$s.test.sh" ]; then
        missing_suites+=("$pat -> $s (tests/$s.test.sh does not exist)")
      fi
    done
  fi
done < "$REAL_MAP"

if [ ${#missing_suites[@]} -eq 0 ]; then
  pass "every suite named in remote/check-map.tsv exists on disk (fleet-5vkn)"
else
  fail "check-map names suites that do not exist: ${missing_suites[*]}"
fi

if [ ${#omitted_suites[@]} -gt 0 ]; then
  pass "deliberate fast-tier omissions are documented and exist on disk: ${omitted_suites[*]} (fleet-5hh7)"
else
  pass "no deliberate omissions"
fi

# Reverse check: every suite on disk must be reachable from check-map.tsv or documented as omitted (fleet-pf4t / fleet-5hh7).
# Discovered from the filesystem by construction, avoiding any hand-maintained list.
unreachable_suites=()
for t in "$HERE/tests/"*.test.sh; do
  [ -f "$t" ] || continue
  sname=$(basename "$t" .test.sh)
  case " ${mapped_suites[*]-} ${omitted_suites[*]-} " in
    *" $sname "*) ;;
    *) unreachable_suites+=("$sname") ;;
  esac
done

if [ ${#unreachable_suites[@]} -eq 0 ]; then
  pass "every suite on disk is reachable or deliberately omitted (fleet-pf4t / fleet-5hh7)"
else
  fail "suites on disk unreachable from check-map: ${unreachable_suites[*]}"
fi

if [ ${#bad_rows[@]} -eq 0 ]; then
  pass "every row in remote/check-map.tsv is well-formed"
else
  fail "check-map has malformed rows: ${bad_rows[*]}"
fi

# Regression guards for the two rows in fleet-5vkn and fleet-nj4b:
case " $bin_fleet_row " in
  *" lanes "*|*"lanes "*)
    case " $bin_fleet_row " in
      *" fleet-lanes-scope "*) fail "bin/fleet still maps to nonexistent fleet-lanes-scope" ;;
      *) pass "bin/fleet maps to lanes and not fleet-lanes-scope (fleet-5vkn)" ;;
    esac
    ;;
  *) fail "bin/fleet does not map to lanes ($bin_fleet_row)" ;;
esac

case " $bin_fleet_row " in
  *" project-template "*|*"project-template "*)
    pass "bin/fleet maps to project-template scaffold suite (fleet-nj4b)"
    ;;
  *) fail "bin/fleet does not map to project-template ($bin_fleet_row)" ;;
esac

case " $lane_host_row " in
  *" lane-host-guard "*|*"lane-host-guard "*)
    case " $lane_host_row " in
      *" lane-host "*) fail "remote/lane-host.mjs still maps to nonexistent lane-host" ;;
      *) pass "remote/lane-host.mjs maps to real lane-host suites, not missing lane-host (fleet-5vkn)" ;;
    esac
    ;;
  *) fail "remote/lane-host.mjs does not map to lane-host suites ($lane_host_row)" ;;
esac

case " $pick_model_row " in
  *" lanes "*) pass "remote/pick-model.sh maps to lanes" ;;
  *) fail "remote/pick-model.sh does not map to lanes ($pick_model_row)" ;;
esac

case " $verdict_words_row " in
  *" fleet-land-message "*) pass "bin/fleet-verdict-words.sh maps to fleet-land-message" ;;
  *) fail "bin/fleet-verdict-words.sh does not map to fleet-land-message ($verdict_words_row)" ;;
esac

case " $lanes_row " in
  *" lanes-spawn-failure "*) pass "remote/lanes.sh maps to lanes-spawn-failure" ;;
  *) fail "remote/lanes.sh does not map to lanes-spawn-failure ($lanes_row)" ;;
esac

echo "fast-gate map: $((total-fails))/$total"
[ $fails -eq 0 ]

#!/usr/bin/env bash
# tests/check-coverage.test.sh — name-correspondence tests for remote/check-coverage.py (fleet-hlfy).
#
# The reported defect (audio-feed/ttsbrittle, reproduced against this tool): scripts/fast-check.ts is
# covered by tests/fast_check_test.ts, but the stem correspondence keeps the HYPHEN on the source side
# (fast-check) while the test file uses UNDERSCORES (fast_check_test), so the tool reports the covered
# change as unmapped on EVERY run - a warning that always fires is a warning everyone learns to ignore,
# and this one exists to catch a genuinely uncovered change.
#
# The fix under test: '-' and '_' compare as equal SEPARATORS when stems are matched, in the candidate
# oracle (find_candidate_tests_for_file), the name-correspondence fallback, and the bare-stem execution
# match - with a documented trade: a repo holding BOTH fast-check.ts and fast_check.ts as distinct
# sources can now have a suite cover the wrong one of the pair (case 5). Under-match fails always and
# loudly; over-match fails rarely and silently - which is why the fix normalizes only stems, keeps
# extension compatibility, and the tests pin the exact behavior on both sides of the trade.
#
#   bash tests/check-coverage.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
TOOL="${COV_OVERRIDE:-$HERE/remote/check-coverage.py}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }

# run <repo> <log> <sha> -> JSON from the tool
run() { python3 "$TOOL" "$2" "$1" "$3" "" 2>/dev/null; }
jq_get() { python3 -c "import json,sys; d=json.load(sys.stdin); print(' '.join(d['$1']))"; }
jq_field() { python3 -c "import json,sys; d=json.load(sys.stdin); v=d.get('$1'); print('' if v is None else v)"; }

new_repo() { # new_repo <dir>: base commit on main, then a work branch for the change
  # (the tool diffs merge-base(main..HEAD): committing on main itself reads as "already merged" -> changed=[])
  git -C "$1" init -q -b main 2>/dev/null || { git -C "$1" init -q; git -C "$1" branch -m main; }
  git -C "$1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git -C "$1" checkout -q -b work
}

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT

echo "1. the reported case: hyphenated source, underscored test (fleet-hlfy)"
R=$ROOT/one; mkdir -p "$R/scripts" "$R/tests"; new_repo "$R"
cat > "$R/scripts/fast-check.ts" <<'EOF'
export function fastCheck() { return 1; }
EOF
cat > "$R/tests/fast_check_test.ts" <<'EOF'
// the reporter's shape: the script is EXECUTED, not imported - no literal-path import exists for the
// content oracle to find, so coverage rests entirely on the stem correspondence (fast-check vs fast_check)
Deno.test("fast-check script works", async () => {
  const cmd = new Deno.Command(Deno.execPath(), { args: ["run", "scripts/fast-check.ts"] });
  const { success } = await cmd.output();
  if (!success) throw new Error("script failed");
});
EOF
git -C "$R" add -A && git -C "$R" -c user.email=t@t -c user.name=t commit -q -m "add fast-check"
SHA=$(git -C "$R" rev-parse HEAD)
printf 'fast-gate: passed: tests/fast_check_test.ts\n' > "$ROOT/log-marker.txt"
: > "$ROOT/log-empty.txt"

out=$(run "$R" "$ROOT/log-marker.txt" "$SHA")
u=$(jq_get unmapped <<<"$out"); s=$(jq_get suites <<<"$out")
[ -z "${u// /}" ] && ok "1a WITH the suite marker the hyphenated source reads mapped (was: unmapped [scripts/fast-check.ts])" || bad "1a covered change still reported unmapped" "unmapped [$u]"
[ "$s" = "tests/fast_check_test.ts" ] && ok "1b the marker path still names the suite" || bad "1b suite extraction changed" "[$s]"
# fleet-agch: an EMPTY log carries no evidence of anything, so the honest answer is UNKNOWN - the change
# was not DEMONSTRATED to be exercised - and it must NOT be published as an unmapped file, which asserts
# that the file maps to no suite when the truth is that nothing was said. A genuine miss WITH evidence is
# still flagged unmapped: 2b and 3a below.
out=$(run "$R" "$ROOT/log-empty.txt" "$SHA")
u=$(jq_get unmapped <<<"$out"); st=$(jq_field coverage <<<"$out")
[ "$st" = "UNKNOWN" ] && ok "1c an empty log reports coverage UNKNOWN instead of implying zero" || bad "1c expected coverage UNKNOWN, got [$st]" ""
case " $u " in *" scripts/fast-check.ts "*) bad "1c2 a no-evidence run must not publish the changed file as unmapped" "[$u]";; *) ok "1c2 a no-evidence run publishes no unmapped file list";; esac
c=$(jq_get changed <<<"$out")
case " $c " in *" scripts/fast-check.ts "*) ok "1d the change set is seen" || bad "1d" "";; *) bad "1d scripts/fast-check.ts not in changed" "[$c]";; esac

echo "2. non-hyphenated correspondence is BYTE-IDENTICAL behavior (the trade's safe side)"
R=$ROOT/two; mkdir -p "$R/src" "$R/tests"; new_repo "$R"
cat > "$R/src/foo.ts" <<'EOF'
export const foo = 2;
EOF
cat > "$R/tests/foo_test.ts" <<'EOF'
import { foo } from "../src/foo.ts";
Deno.test("foo", () => { if (foo !== 2) throw new Error("no"); });
EOF
git -C "$R" add -A && git -C "$R" -c user.email=t@t -c user.name=t commit -q -m "add foo"
SHA2=$(git -C "$R" rev-parse HEAD)
printf 'fast-gate: passed: tests/foo_test.ts\n' > "$ROOT/log-foo.txt"
out=$(run "$R" "$ROOT/log-foo.txt" "$SHA2"); u=$(jq_get unmapped <<<"$out")
[ -z "${u// /}" ] && ok "2a underscore-source to underscore-test still maps (unchanged)" || bad "2a non-hyphenated mapping regressed" "[$u]"
printf 'fast-gate: passed: tests/other_test.ts\n' > "$ROOT/log-foo-wrong.txt"
out=$(run "$R" "$ROOT/log-foo-wrong.txt" "$SHA2"); u=$(jq_get unmapped <<<"$out")
case " $u " in *" src/foo.ts "*) ok "2b a genuinely uncovered non-hyphenated change is still flagged (no over-match)" || bad "2b" "";; *) bad "2b wrong-suite run must leave src/foo.ts unmapped" "[$u]";; esac

echo "3. the hyphen fix does not over-match a DIFFERENT suite"
R=$ROOT/three; mkdir -p "$R/scripts" "$R/tests"; new_repo "$R"
cat > "$R/scripts/fast-check.ts" <<'EOF'
export function fastCheck() { return 1; }
EOF
cat > "$R/tests/fast_check_test.ts" <<'EOF'
import { fastCheck } from "../scripts/fast-check.ts";
Deno.test("fast-check works", () => { if (!fastCheck()) throw new Error("no"); });
EOF
git -C "$R" add -A && git -C "$R" -c user.email=t@t -c user.name=t commit -q -m "add fast-check"
SHA3=$(git -C "$R" rev-parse HEAD)
printf 'fast-gate: passed: tests/unrelated_test.ts\n' > "$ROOT/log-wrong.txt"
out=$(run "$R" "$ROOT/log-wrong.txt" "$SHA3"); u=$(jq_get unmapped <<<"$out")
case " $u " in *" scripts/fast-check.ts "*) ok "3a a wrong suite run still leaves the hyphenated source unmapped (no blanket pass)" || bad "3a" "";; *) bad "3a normalization must not cover via an unrelated suite" "[$u]";; esac
o=$(jq_get omitted <<<"$out")
case " $o " in *" tests/fast_check_test.ts "*) ok "3b the omitted-suite hint names the test that should have run" || bad "3b" "";; *) bad "3b fast_check_test.ts should be listed in omitted" "[$o]";; esac

echo "4. hyphen-to-hyphen and the .test convention still map"
R=$ROOT/four; mkdir -p "$R/scripts" "$R/tests"; new_repo "$R"
cat > "$R/scripts/fast-check.ts" <<'EOF'
export function fastCheck() { return 1; }
EOF
cat > "$R/tests/fast-check.test.ts" <<'EOF'
import { fastCheck } from "../scripts/fast-check.ts";
Deno.test("works", () => { if (!fastCheck()) throw new Error("no"); });
EOF
git -C "$R" add -A && git -C "$R" -c user.email=t@t -c user.name=t commit -q -m "add fast-check dot-test"
SHA4=$(git -C "$R" rev-parse HEAD)
printf 'fast-gate: passed: tests/fast-check.test.ts\n' > "$ROOT/log-dot.txt"
out=$(run "$R" "$ROOT/log-dot.txt" "$SHA4"); u=$(jq_get unmapped <<<"$out")
[ -z "${u// /}" ] && ok "4a hyphenated .test convention still maps (unchanged)" || bad "4a hyphen-hyphen mapping regressed" "[$u]"

echo "5. the documented cost: both separator spellings as DISTINCT sources is a collision we accept"
R=$ROOT/five; mkdir -p "$R/scripts" "$R/lib" "$R/tests"; new_repo "$R"
cat > "$R/scripts/fast-check.ts" <<'EOF'
export function a() { return 1; }
EOF
cat > "$R/lib/fast_check.ts" <<'EOF'
export function b() { return 2; }
EOF
cat > "$R/tests/fast_check_test.ts" <<'EOF'
import { b } from "../lib/fast_check.ts";
Deno.test("lib fast_check", () => { if (b() !== 2) throw new Error("no"); });
EOF
git -C "$R" add -A && git -C "$R" -c user.email=t@t -c user.name=t commit -q -m "both spellings"
SHA5=$(git -C "$R" rev-parse HEAD)
printf 'fast-gate: passed: tests/fast_check_test.ts\n' > "$ROOT/log-collide.txt"
out=$(run "$R" "$ROOT/log-collide.txt" "$SHA5"); u=$(jq_get unmapped <<<"$out")
if [ -z "${u// /}" ]; then
  ok "5a scripts/fast-check.ts reads covered via the shared normalized stem - the ACCEPTED over-match (documented in the header)"
else
  bad "5a expected the documented collision over-match, got unmapped [$u]" "behavior changed from the documented trade - inspect"
fi

echo "6. fleet-agch: the marker vocabulary is anchored, and both run outcomes are read"
R=$ROOT/six; mkdir -p "$R/src" "$R/tests"; new_repo "$R"
cat > "$R/src/thing.ts" <<'EOF'
export const thing = 1;
EOF
cat > "$R/tests/thing_test.ts" <<'EOF'
import { thing } from "../src/thing.ts";
Deno.test("thing", () => { if (thing !== 1) throw new Error("no"); });
EOF
git -C "$R" add -A && git -C "$R" -c user.email=t@t -c user.name=t commit -q -m "add thing"
SHA6=$(git -C "$R" rev-parse HEAD)

# (a) A FAILING run reports the suites it dispatched with `fast-gate: ran:`. The old marker keyed only on
# passed|completed, found nothing, and published every changed file as unmapped at the moment every suite
# had in fact run - the opposite of the truth.
printf 'fast-gate: running: tests/thing_test.ts
fast-gate: failed: tests/thing_test.ts
fast-gate: ran: tests/thing_test.ts
' > "$ROOT/log-failed-run.txt"
out=$(run "$R" "$ROOT/log-failed-run.txt" "$SHA6"); u=$(jq_get unmapped <<<"$out"); st=$(jq_field coverage <<<"$out")
[ -z "${u// /}" ] && ok "6a a FAILING run's ran:/failed: markers name the suite, so the change is not unmapped" || bad "6a failing-run coverage misread as unmapped" "[$u]"
[ "$st" = "KNOWN" ] && ok "6b coverage is KNOWN for a failing run that reported its suites" || bad "6b expected KNOWN, got [$st]" ""

# (b) PROSE HARVEST: a test NAME in the log contains the marker word. The old pattern had an OPTIONAL
# `fast-gate:` prefix, so it matched any line containing the token and published the rest of the test name
# as changed file names - English words became filenames on a run that had four files.
printf 'ok 1 - unmapped: files are loud and for line out said the coverage 1.20s
' > "$ROOT/log-prose.txt"
out=$(run "$R" "$ROOT/log-prose.txt" "$SHA6"); u=$(jq_get unmapped <<<"$out")
case " $u " in *" loud "*|*" said "*|*" coverage "*) bad "6c the test name was harvested into filenames" "[$u]";; *) ok "6c a test name containing the marker word is not harvested as filenames";; esac

# (d) A ZERO-TEST RUN IS EVIDENCE, NOT SILENCE (integration case 14ao). The runner ran and selected
# nothing, so the changed file is genuinely uncovered and must be reported as unmapped - UNKNOWN is only
# for runs that tell us nothing at all. The first cut of this fix read "Ran 0 tests" as no evidence and
# answered UNKNOWN where the truth was "not covered"; the integration suite caught it.
printf 'test discovery\nRan 0 tests in 0.000s\n\nOK\n' > "$ROOT/log-zerotest.txt"
out=$(run "$R" "$ROOT/log-zerotest.txt" "$SHA6"); u=$(jq_get unmapped <<<"$out"); st=$(jq_field coverage <<<"$out")
case " $u " in *" src/thing.ts "*) ok "6f a zero-test run reports the changed file as unmapped, not UNKNOWN";; *) bad "6f zero-test run must flag src/thing.ts" "unmapped [$u] coverage [$st]";; esac
# fleet-84wna: THIS ASSERTION WAS THE DEFECT. It said coverage is KNOWN while the case directly above it asserts
# that the changed file was reported as UNMAPPED - two facts that cannot both hold, in one record, asserted by
# consecutive lines of this file. KNOWN is the field a reviewer uses to decide whether to reproduce something, so
# "KNOWN with a footnote" tells them the work was covered when the tool has just said it was not. The run happened
# (so this is not UNKNOWN) and the change was not placed (so it is not KNOWN): PARTIAL is the honest word, and the
# pair 6f+6g is now consistent instead of contradictory.
[ "$st" = "PARTIAL" ] && ok "6g and coverage is PARTIAL: the run happened, the change was not placed" || bad "6g expected PARTIAL, got [$st]" ""

# fleet-84wna: THE INVARIANT, asserted directly rather than by example - a record may never claim KNOWN coverage
# while it carries a non-empty unmapped list. Written as a check on the PAIR of fields so it catches the
# contradiction wherever it is produced, not just in this fixture.
out=$(run "$R" "$ROOT/log-zerotest.txt" "$SHA6"); u=$(jq_get unmapped <<<"$out"); st=$(jq_field coverage <<<"$out")
if [ -n "${u// /}" ] && [ "$st" = "KNOWN" ]; then
  bad "6h a record with unmapped paths must not report coverage KNOWN" "unmapped=[$u] coverage=[$st]"
else
  ok "6h no record pairs a non-empty unmapped list with coverage KNOWN"
fi

# (c) The gate's explicit UNKNOWN marker (a fmt/lint failure that never reached the harness) is reported
# as UNKNOWN with its reason, never as zero coverage.
printf 'fast-gate: unknown: lint failed before the harness ran
' > "$ROOT/log-unknown.txt"
out=$(run "$R" "$ROOT/log-unknown.txt" "$SHA6"); st=$(jq_field coverage <<<"$out"); why=$(jq_field unknown_reason <<<"$out")
[ "$st" = "UNKNOWN" ] && ok "6d an explicit unknown: marker reports coverage UNKNOWN" || bad "6d expected UNKNOWN, got [$st]" ""
case "$why" in *lint*) ok "6e the gate's own reason is carried through";; *) bad "6e reason lost" "[$why]";; esac

echo "7. a changed TEST file is matched to its own run (fleet-agch: imp-mainfix's 260l measurement)"
# The hub gate names every suite it runs ("== tests/<s>.test.sh", "-- <s> finished in Ns") and names NO
# suite in its PASS summary. Without reading those markers the reporter looked for a candidate test by
# stem for a file that IS the test, found none, and flagged the changed test file unmapped on every
# change - a warning that is always on, which is the defect family this bead exists to remove.
R7=$ROOT/seven; mkdir -p "$R7/tests"; new_repo "$R7"
printf 'echo t\n' > "$R7/tests/thing.test.sh"
printf 'echo o\n' > "$R7/tests/other.test.sh"
git -C "$R7" add -A && git -C "$R7" -c user.email=t@t -c user.name=t commit -q -m "add tests"
printf 'echo more\n' >> "$R7/tests/thing.test.sh"
git -C "$R7" add -A && git -C "$R7" -c user.email=t@t -c user.name=t commit -q -m "change the test file"
SHA7=$(git -C "$R7" rev-parse HEAD)

# (a) the gate RAN the changed suite: the hub-style markers name it -> not unmapped
printf '== tests/thing.test.sh\nok 1 - runs\n-- thing finished in 1s\n' > "$ROOT/log-hub-ran.txt"
out=$(run "$R7" "$ROOT/log-hub-ran.txt" "$SHA7"); u=$(jq_get unmapped <<<"$out"); su=$(jq_get suites <<<"$out")
# (other.test.sh is also part of the change set and the gate did not run it, so it stays flagged; the
# assertion is that the file the gate DID run is not.)
case " $u " in *" tests/thing.test.sh "*) bad "7a the ran test file is still reported unmapped" "[$u]";; *) ok "7a a changed test file the gate ran is not reported unmapped";; esac
case " $su " in *" tests/thing.test.sh "*) ok "7b the hub's own suite marker is read as executed";; *) bad "7b hub marker not parsed" "[$su]";; esac

# (b) the gate ran a DIFFERENT suite only: the changed test file genuinely did not run -> still flagged
printf '== tests/other.test.sh\n-- other finished in 1s\n' > "$ROOT/log-hub-other.txt"
out=$(run "$R7" "$ROOT/log-hub-other.txt" "$SHA7"); u=$(jq_get unmapped <<<"$out")
case " $u " in *" tests/thing.test.sh "*) ok "7c a changed test file the gate did NOT run is still flagged (the warning keeps its meaning)";; *) bad "7c unexecuted test file must stay unmapped" "[$u]";; esac

echo "8. gate bookkeeping takes precedence over test runner heuristics (fleet-1v7aq)"
# Simulated gate runs inside test suites (e.g. tests/fleet-gate-check.test.sh) echo test-shaped lines
# and command strings into the gate log. With gate-level bookkeeping (manifest, hub markers, or suite markers)
# present, runner regexes must not harvest text from suite stdout into executed suites, preventing
# false-green coverage on unrelated changed files.
R8=$ROOT/eight; mkdir -p "$R8/src" "$R8/tests"; new_repo "$R8"
cat > "$R8/src/auth.ts" <<'EOF'
export const auth = 1;
EOF
cat > "$R8/src/vitest.ts" <<'EOF'
export const vitestMod = 2;
EOF
cat > "$R8/tests/fleet-gate-check.test.sh" <<'EOF'
echo ok
EOF
git -C "$R8" add -A && git -C "$R8" -c user.email=t@t -c user.name=t commit -q -m "base files"

# Now change auth.ts and vitest.ts, and add a test commit
cat > "$R8/src/auth.ts" <<'EOF'
export const auth = 10;
EOF
cat > "$R8/src/vitest.ts" <<'EOF'
export const vitestMod = 20;
EOF
git -C "$R8" add -A && git -C "$R8" -c user.email=t@t -c user.name=t commit -q -m "change auth and vitest"
SHA8=$(git -C "$R8" rev-parse HEAD)

cat > "$ROOT/log-gate-bookkeeping.txt" <<'EOF'
=== fleet-check gate started 00:00:00
== tests/fleet-gate-check.test.sh
ok 1 - test
fleet-check: started the FAST gate for 8ad7e5f (echo "fast-gate: unmapped: lib/extra.py"; echo "running 1 tests from ./tests/auth.test.ts"; echo test ok, bound 30s)
running 1 tests from ./tests/auth.test.ts
✓ tests/vitest.test.ts (1 test)
tests/test_cls.py::TestClass::test PASSED
-- fleet-gate-check finished in 10s
fast-gate: PASS (1 suite(s) for 1 changed path(s))
fast-gate: manifest: {"version":1,"repo":"/test","tree":"abc","selected":["fleet-gate-check"],"executed":1,"certifiable":true}
EOF

out=$(run "$R8" "$ROOT/log-gate-bookkeeping.txt" "$SHA8")
su=$(jq_get suites <<<"$out")
u=$(jq_get unmapped <<<"$out")
st=$(jq_field coverage <<<"$out")

case " $su " in *" tests/fleet-gate-check.test.sh "*|*" fleet-gate-check "*) ok "8a gate's own suite is present in suites";; *) bad "8a gate suite missing" "[$su]";; esac
case " $su " in *" tests/auth.test.ts "*) bad "8b echoed runner line in suite stdout falsely entered suites" "[$su]";; *) ok "8b echoed runner line in suite stdout does not enter suites";; esac
case " $su " in *" tests/vitest.test.ts "*) bad "8c vitest output inside suite stdout falsely entered suites" "[$su]";; *) ok "8c vitest output inside suite stdout does not enter suites";; esac
case " $su " in *" tests/test_cls.py "*) bad "8d pytest output inside suite stdout falsely entered suites" "[$su]";; *) ok "8d pytest output inside suite stdout does not enter suites";; esac
case " $u " in *" src/auth.ts "*) ok "8e changed file whose candidate was only echoed is not false-green covered";; *) bad "8e changed file was falsely marked covered" "unmapped=[$u]";; esac
case " $u " in *" src/vitest.ts "*) ok "8f changed file whose test was only in fixture output is unmapped";; *) bad "8f changed file was falsely marked covered" "unmapped=[$u]";; esac
[ "$st" = "PARTIAL" ] && ok "8g coverage is PARTIAL due to unmapped files, not false-green KNOWN" || bad "8g expected PARTIAL, got [$st]" ""

echo "9. selected is not executed: executed:0 in manifest places nothing (fleet-4ssk3)"
# A suite selected by the gate selector but skipped at execution (e.g. missing suite or execution failure)
# must not be treated as executed. When manifest reports executed:0, suites must be empty and changed files
# must not be placed as covered (coverage cannot be KNOWN).
R9=$ROOT/nine; mkdir -p "$R9/src" "$R9/tests"; new_repo "$R9"
cat > "$R9/src/auth.ts" <<'EOF'
export const auth = 1;
EOF
git -C "$R9" add -A && git -C "$R9" -c user.email=t@t -c user.name=t commit -q -m "base"
cat > "$R9/src/auth.ts" <<'EOF'
export const auth = 2;
EOF
git -C "$R9" add -A && git -C "$R9" -c user.email=t@t -c user.name=t commit -q -m "change auth"
SHA9=$(git -C "$R9" rev-parse HEAD)

cat > "$ROOT/log-selected-not-executed.txt" <<'EOF'
fast-gate: SKIP auth (no such suite)
fast-gate: manifest: {"version":1,"selected":["auth"],"executed":0,"certifiable":false}
EOF

out=$(run "$R9" "$ROOT/log-selected-not-executed.txt" "$SHA9")
su=$(jq_get suites <<<"$out")
u=$(jq_get unmapped <<<"$out")
st=$(jq_field coverage <<<"$out")
src=$(jq_field coverage_source <<<"$out")

[ -z "${su// /}" ] && ok "9a executed:0 yields empty suites list (selected auth not executed)" || bad "9a expected empty suites, got [$su]" ""
[ "$st" != "KNOWN" ] && ok "9b coverage is not KNOWN when executed:0 (got $st)" || bad "9b expected non-KNOWN coverage, got [$st]" ""
[ "$src" = "manifest" ] && ok "9c coverage source is recorded as manifest" || bad "9c coverage_source was [$src]" ""

echo "10. suite stdout cannot forge gate boundaries when manifest exists (fleet-gb78b)"
# When a manifest exists, executed suites are derived strictly from the manifest alone.
# Counterfeit boundary lines (e.g. == tests/auth.test.sh) printed inside a suite's output are ignored.
cat > "$ROOT/log-forged-boundaries.txt" <<'EOF'
== tests/fleet-gate-check.test.sh
== tests/auth.test.sh
-- fleet-gate-check finished in 1s
fast-gate: manifest: {"version":1,"selected":["fleet-gate-check"],"executed":1,"certifiable":true}
EOF

out=$(run "$R9" "$ROOT/log-forged-boundaries.txt" "$SHA9")
su=$(jq_get suites <<<"$out")
u=$(jq_get unmapped <<<"$out")
st=$(jq_field coverage <<<"$out")

case " $su " in *" tests/fleet-gate-check.test.sh "*|*" fleet-gate-check "*) ok "10a manifest selected suite is in suites";; *) bad "10a missing fleet-gate-check" "[$su]";; esac
case " $su " in *" tests/auth.test.sh "*|*" auth "*) bad "10b forged boundary line in suite stdout entered suites" "[$su]";; *) ok "10b forged boundary line in suite stdout does not enter suites";; esac
case " $u " in *" src/auth.ts "*) ok "10c changed file is not falsely covered by forged boundary";; *) bad "10c auth.ts should be unmapped" "[$u]";; esac
[ "$st" = "PARTIAL" ] && ok "10d coverage is PARTIAL due to unmapped auth.ts" || bad "10d expected PARTIAL, got [$st]" ""

echo "11. pre-run manifest with absent executed field places nothing (fleet-q8uhn)"
# When a gate aborts before execution (e.g. check-map error, pre-run unmapped refusal),
# fast-gate emits a manifest without an 'executed' field and with 'certifiable: false'.
# An absent executed field must not fall through to selected: suites must be empty and
# modified files must remain unplaced (coverage cannot be KNOWN).
R11=$ROOT/eleven; mkdir -p "$R11/tests"; new_repo "$R11"
cat > "$R11/tests/auth.test.sh" <<'EOF'
#!/bin/bash
exit 0
EOF
git -C "$R11" add -A && git -C "$R11" -c user.email=t@t -c user.name=t commit -q -m "base"
cat > "$R11/tests/auth.test.sh" <<'EOF'
#!/bin/bash
echo modified
exit 0
EOF
git -C "$R11" add -A && git -C "$R11" -c user.email=t@t -c user.name=t commit -q -m "modify auth test"
SHA11=$(git -C "$R11" rev-parse HEAD)

cat > "$ROOT/log-prerun-manifest.txt" <<'EOF'
fast-gate: FAIL - check-map configuration error:
fast-gate: manifest: {"version":1,"selected":["auth"],"certifiable":false}
EOF

out=$(run "$R11" "$ROOT/log-prerun-manifest.txt" "$SHA11")
su=$(jq_get suites <<<"$out")
u=$(jq_get unmapped <<<"$out")
st=$(jq_field coverage <<<"$out")
src=$(jq_field coverage_source <<<"$out")

[ -z "${su// /}" ] && ok "11a pre-run manifest without executed field yields empty suites" || bad "11a expected empty suites, got [$su]" ""
[ "$st" != "KNOWN" ] && ok "11b coverage cannot be KNOWN when certifiable is false and nothing ran (got $st)" || bad "11b expected non-KNOWN coverage, got [$st]" ""
[ "$src" = "manifest" ] && ok "11c coverage source is manifest" || bad "11c coverage_source was [$src]" ""

echo "12. fleet-rfny2: a PARTLY placed path is not 'unmapped' - unmapped is reserved for a path no suite placed"
# The defect this pins: mode (b) called a changed path unmapped when its candidate suites existed but only
# some ran. The path IS placed - by the suite that ran - so the honest state is partial, and the count
# printed as a headline on every project's gate ("N unmapped changed file(s)") was over-stating files that
# had no such problem. audio-feed measured the real case: the repo ran synthesis_upload_budget_test.ts for
# src/worker/synthesis.ts, and the harness ALSO named two suites it had merely guessed at, so the path the
# repo had attributed correctly was published as unmapped.
R12=$ROOT/twelve; mkdir -p "$R12/src/worker" "$R12/tests"; new_repo "$R12"
cat > "$R12/src/worker/synthesis.ts" <<'EOF'
export function synth() { return 1; }
EOF
cat > "$R12/tests/synthesis_upload_budget_test.ts" <<'EOF'
import { synth } from "../src/worker/synthesis.ts";
Deno.test("budget", () => { if (!synth()) throw new Error("no"); });
EOF
# A second candidate for the SAME source: it really does drive the file, and it did NOT run in the log below.
cat > "$R12/tests/synthesis_slow_test.ts" <<'EOF'
import { synth } from "../src/worker/synthesis.ts";
Deno.test("slow", () => { if (!synth()) throw new Error("no"); });
EOF
# A path nothing tests at all - the control that must not be silenced.
cat > "$R12/src/worker/lonely.ts" <<'EOF'
export function lonely() { return 2; }
EOF
git -C "$R12" add -A && git -C "$R12" -c user.email=t@t -c user.name=t commit -q -m "add worker"
SHA12=$(git -C "$R12" rev-parse HEAD)
printf 'fast-gate: passed: tests/synthesis_upload_budget_test.ts\n' > "$ROOT/log-partial.txt"
out=$(run "$R12" "$ROOT/log-partial.txt" "$SHA12")
u=$(jq_get unmapped <<<"$out"); o=$(jq_get omitted <<<"$out"); st=$(jq_field coverage <<<"$out"); why=$(jq_field partial_reason <<<"$out")
case " $u " in *" src/worker/synthesis.ts "*) bad "12a a partly placed path is still reported unmapped" "unmapped=[$u] (the headline count this bead is about)";; *) ok "12a a path whose candidate suite RAN is not reported unmapped";; esac
case " $o " in *" tests/synthesis_slow_test.ts "*) ok "12b the candidate that did not run is still named as omitted (the hint to run it)";; *) bad "12b the omitted hint lost the suite that should have run" "omitted=[$o]";; esac
[ "$st" = "PARTIAL" ] && ok "12c coverage is PARTIAL, not KNOWN: the path was not fully placed" || bad "12c expected PARTIAL, got [$st]" ""
case "$why" in *"partially placed"*"src/worker/synthesis.ts"*) ok "12d and the reason NAMES the path, so it is not unmentioned just because it is no longer unmapped";; *) bad "12d partial_reason does not name the partly placed path" "[$why]";; esac
case " $u " in *" src/worker/lonely.ts "*) ok "12e the control: a path nothing tests is still unmapped (the fix does not silence a real gap)";; *) bad "12e a zero-candidate path was silenced" "unmapped=[$u]";; esac
# The other control, at the same tree: a run that placed NOTHING must still report unmapped rather than
# the weaker partial (fleet-84wna case 6f, and the reason this fix keys on 'some candidate ran').
printf 'fast-gate: passed: tests/unrelated_test.ts\n' > "$ROOT/log-none.txt"
out=$(run "$R12" "$ROOT/log-none.txt" "$SHA12"); u=$(jq_get unmapped <<<"$out")
case " $u " in *" src/worker/synthesis.ts "*) ok "12f a run that ran NO candidate still reports the path unmapped (not the weaker partial)";; *) bad "12f no-candidate-ran case was weakened" "unmapped=[$u]";; esac

if [ "$FAIL" -gt 0 ]; then echo "Failed tests: $FAIL"; fi
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

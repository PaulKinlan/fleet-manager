#!/usr/bin/env bash
# tests/fleet-test-root.test.sh — fleet-fbap: THE ONE ROOT IS TOLD, NOT INFERRED.
#
# The mechanism is tests/lib/root.sh plus one export in remote/fast-gate.sh. The property this file proves is
# the one that matters: when the runner TELLS the suites which tree they are running against, the suites use
# that value no matter where they are invoked from or what the cwd is - and when nothing tells them, the old
# inference still works, so existing callers are unchanged.
#
# It exercises the REAL file: the scratch tree below gets a COPY of tests/lib/root.sh as it is on disk, and a
# scratch suite that sources it exactly the way a migrated suite would. Nothing here is a re-typed excerpt of
# the thing under test.
#
# No gate, no heavy slot, no network: this runs in well under a second, which is deliberate - a mechanism test
# that needs a slot is a mechanism test that does not get run.
set -uo pipefail

ROOT=$(mktemp -d /tmp/fleet-test-root.XXXXXX)
cleanup() { rm -rf "$ROOT"; }
trap cleanup EXIT

PASS=0; FAIL=0
pass() { echo "  ok   $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL $1: $2"; FAIL=$((FAIL + 1)); }

HERE_SELF=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
LIB="$HERE_SELF/tests/lib/root.sh"
if [ ! -f "$LIB" ]; then
  echo "  FAIL root.sh exists: $LIB not found"
  echo ""; echo "0 passed, 1 failed"; exit 1
fi

# A scratch tree that looks like the repo from a suite's point of view: <tree>/tests/suite.test.sh and
# <tree>/tests/lib/root.sh. The suite prints HERE so the assertion can see which root won.
TREE="$ROOT/tree"
mkdir -p "$TREE/tests/lib"
cp "$LIB" "$TREE/tests/lib/root.sh"
cat > "$TREE/tests/probe.test.sh" <<'PROBE'
. "$(dirname "$(readlink -f "$0")")/lib/root.sh" || exit 9
echo "HERE=$HERE"
PROBE

OTHER="$ROOT/other"; mkdir -p "$OTHER"

probe() { ( cd "$1" && shift && env "$@" bash "$TREE/tests/probe.test.sh" ) 2>&1; }

# ARM 1: THE PROPERTY. The runner tells the suites the tree; told wins even though the probe lives elsewhere
# and even though the cwd is somewhere else entirely. This is the arm that would fail if root.sh ignored the
# variable, so it is a control on the mechanism rather than a description of it.
out=$(probe /tmp FLEET_TEST_ROOT="$OTHER")
if [ "$out" = "HERE=$OTHER" ]; then
  pass "a TOLD root wins over inference, from a different cwd and a probe in another tree"
else
  fail "told root wins" "expected HERE=$OTHER, got: $out"
fi

# ARM 2: existing callers are unchanged. With nothing set, the old derivation still resolves to the tree the
# suite is actually in - so migrating a suite to root.sh is behaviour-preserving when no runner is involved.
out=$(probe "$TREE" -u FLEET_TEST_ROOT)
if [ "$out" = "HERE=$TREE" ]; then
  pass "unset FLEET_TEST_ROOT falls back to the old derivation (existing callers unchanged)"
else
  fail "fallback derivation" "expected HERE=$TREE, got: $out"
fi

# ARM 3: a set-but-unusable root is LOUD and does NOT silently fall back - a quiet fallback is exactly how two
# resolutions drift apart again, which is the failure class this whole bead belongs to.
out=$(probe "$TREE" FLEET_TEST_ROOT=/nonexistent-fbap-root-xyz)
rc=$?
if grep -q "REFUSING to fall back" <<<"$out"; then
  pass "an unusable FLEET_TEST_ROOT refuses loudly instead of falling back to inference"
else
  fail "unusable root refuses" "no refusal in output (rc=$rc): $out"
fi

# ARM 4 (REGRESSION GUARD, not a control): the runner must actually export it. Static, because running the
# real gate here would need a slot; this catches the export being deleted or moved in a refactor, which is the
# realistic way the mechanism silently stops being wired up.
if grep -q '^export FLEET_TEST_ROOT=' "$HERE_SELF/remote/fast-gate.sh"; then
  pass "remote/fast-gate.sh exports FLEET_TEST_ROOT (regression guard, static)"
else
  fail "runner exports the root" "no 'export FLEET_TEST_ROOT=' line in remote/fast-gate.sh"
fi

# ARM 5: THE MAPPING, END TO END, using the gate's own selector on a scratch repo. This is the arm that
# caught the real wiring gap: tests/lib/root.sh was silently read as a suite called 'root.sh', because the
# general 'tests/* -> <the suite itself>' row also matches (a case pattern's * crosses /) and the PLACEHOLDER
# WON, discarding the explicit mapping - the same shape as fleet-w7so one level up. It also covers the reader
# fix and, in ARM 6, the concatenation defect that survived both earlier patches: a row mapping ONE FILE TO
# TWO SUITES, which the old suite structure could not express and which 'explicit="${explicit// /}"' turned
# into a single name. The real files are COPIED, never re-typed.
SCRATCH="$ROOT/scratch"
mkdir -p "$SCRATCH/remote" "$SCRATCH/tests/lib"
cp "${FAST_GATE_OVERRIDE:-$HERE_SELF/remote/fast-gate.sh}" "$SCRATCH/remote/fast-gate.sh"   # an override runs the same arms against another revision of the selector
printf '#!/usr/bin/env bash\necho alpha\n' > "$SCRATCH/tests/alpha.test.sh"
printf '#!/usr/bin/env bash\necho beta\n' > "$SCRATCH/tests/beta.test.sh"
printf '#!/usr/bin/env bash\necho placeholder\n' > "$SCRATCH/tests/fleet-test-root.test.sh"
# THE SCRATCH MAP, written in the DEFINED format: TAB-separated, space-separated list, comments on their own
# line. It maps one path to TWO suites (the case that could not be expressed before), the preamble to one
# suite, and a third path to a suite that does NOT exist.
{
  printf '# a row format check for fleet-y2r0\n'
  printf 'tests/lib/root.sh\tfleet-test-root\n'
  printf 'docs/*\talpha beta\n'
  printf "# no catch-all row: a changed suite is handled before the map\n"
} > "$SCRATCH/remote/check-map.tsv"
printf '# base\n' > "$SCRATCH/tests/lib/root.sh"
mkdir -p "$SCRATCH/docs"; printf 'x\n' > "$SCRATCH/docs/a.md"; printf 'base\n' > "$SCRATCH/README.md"
git init -q -b main "$SCRATCH"
git -C "$SCRATCH" config user.email test@example.com
git -C "$SCRATCH" config user.name "fbap mapping test"
git -C "$SCRATCH" add -A && git -C "$SCRATCH" commit -q -m base
printf '# changed\n' >> "$SCRATCH/tests/lib/root.sh"   # the preamble changes -> its own suite must be selected
listed=$(cd /tmp && bash "$SCRATCH/remote/fast-gate.sh" --list --tree "$SCRATCH" 2>&1)
if [ "$listed" = "fleet-test-root" ]; then
  pass "a changed preamble maps to its own suite (not to a made-up suite named after the file)"
else
  fail "preamble maps to its suite" "expected exactly 'fleet-test-root', got: $(printf '%s' "$listed" | tr '\n' ' ')"
fi

# ARM 6: ONE FILE MAPPED TO TWO SUITES. This is the defect from review (fleet-y2r0): the explicit portion was
# passed through a space-stripper, so 'alpha beta' became the single name 'alphabeta', tests/alphabeta.test.sh
# did not exist, the gate SKIPPED it and reported success. A row's list must arrive as two names.
printf 'y\n' >> "$SCRATCH/docs/a.md"
listed=$(cd /tmp && bash "$SCRATCH/remote/fast-gate.sh" --list --tree "$SCRATCH" 2>&1 | tr '\n' ' ')
if [ "$listed" = "alpha beta fleet-test-root " ] || [ "$listed" = "alpha beta fleet-test-root" ]; then
  pass "a file mapped to TWO suites selects both (they are not concatenated into one name)"
else
  fail "two suites per row" "expected 'alpha beta fleet-test-root', got: '$listed'"
fi

# ARM 7: A ROW NAMING A SUITE THAT DOES NOT EXIST MUST FAIL LOUDLY. This is the keystone, and it is the
# property this test asserts elsewhere: a gate that selects a suite which is not there skips it and still
# reports success.
printf 'README.md\tsuite-that-does-not-exist\n' >> "$SCRATCH/remote/check-map.tsv"
printf 'z\n' >> "$SCRATCH/README.md"   # UNCOMMITTED: the selector reads working-tree changes, so committing would hide it
out=$(cd /tmp && bash "$SCRATCH/remote/fast-gate.sh" --tree "$SCRATCH" 2>&1); rc=$?
if [ "$rc" -ne 0 ] && grep -q "does not exist" <<<"$out"; then
  pass "a row naming a suite that does not exist FAILS the gate loudly (rc=$rc), it is not skipped"
else
  fail "missing suite fails loudly" "rc=$rc, output: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160)"
fi
# and the mapped name must be a suite that EXISTS, or the gate would skip it and report success anyway
if [ -f "$SCRATCH/tests/fleet-test-root.test.sh" ]; then
  pass "the mapped name resolves to a real suite file"
else
  fail "mapped name is real" "tests/fleet-test-root.test.sh missing in the scratch tree"
fi

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

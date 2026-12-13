#!/usr/bin/env bash
# tests/project-template-kinds.test.sh — the FLEET'S CALLER for templates/new-project/tools/verify-kinds.sh
# (fleet-uoac). The tool is the one implementation; this suite and the author's shell are its two callers.
#
# WHY THIS EXISTS AT ALL, AND WHY IT IS A SEPARATE FILE FROM tests/project-template.test.sh:
# the artefact kind is substituted by `fleet scaffold --kind`, so inside the template every kind-gated tier
# skips - reporting, the admin view, tracing, redaction and the browser contract are never executed there, and
# a green run in the template therefore verified NOTHING about them. The tiers now say so, which is honest but
# still not a certification. The tool certifies a kind by scaffolding a throwaway tree and running THAT tree's
# own gate; a tool nobody runs is a habit, so this suite is what makes it a check.
#
# AND WHY IT DOES NOT RUN ALL THREE KINDS: tests/project-template.test.sh already scaffolds a web-service and
# runs its full gate including the browser tier (case D13). Re-running it here is cost without information, so
# this caller covers exactly the two kinds D13 does not: non-web-service and library. Those are not the lesser
# cases - they certify the OPPOSITE property, that the library half works AND that the HTTP surface, the
# collector and the browser contract are ABSENT rather than broken.
#
# COST: about 40s (two scaffolds, no browser tier). That is why it is NOT in the fast gate's way: this file
# only runs in the fast gate when it or a mapped path changes (the gate runs a changed suite itself), and it
# always runs in the FULL gate, which is ~600s already. A completeness check belongs in the thorough tier.
#
# Self-contained: it uses the tree it is in (`bin/fleet`, the template), writes only under `mktemp -d`, and
# needs no VM, no network and no beads DB.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
PASS=0; FAIL=0; FAILED_TESTS=()
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qE -- "$2" <<<"$1" && bad "$3" "expected NOT to match: $2" || ok "$3"; }
eq()   { [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected '$3', got '$2'"; }

TOOL="$HERE/templates/new-project/tools/verify-kinds.sh"
NICE="nice -n 10"
BOUND="${VERIFY_KINDS_BOUND:-300}"

echo "== project-template-kinds: the fleet's caller for the kind certification tool"
[ -x "$TOOL" ] || [ -f "$TOOL" ] && ok "the tool ships in the template" || bad "the tool ships in the template" "missing: $TOOL"

# The kinds D13 does not cover. Passing them explicitly is the contract: the tool must run exactly what it is
# asked for, so the fleet pays only for the gap.
out=$($NICE bash "$TOOL" --kinds non-web-service,library --host deno --bound "$BOUND" 2>&1); rc=$?
eq "the tool certifies the two kinds D13 does not cover" "$rc" "0"
has "$out" "non-web-service" "and names non-web-service"
has "$out" "library" "and names library"
# Assert on the per-kind HEADINGS, not a substring: `hasnt "web-service"` would match inside the words
# "non-web-service" and would have passed a tool that ran everything (measured - my first attempt did exactly
# that). The count is asserted too, so "it ran nothing" cannot pass as "it ran the two that matter".
runs=$(grep -cE '^== [a-z][a-z-]* ==$' <<<"$out")
eq "it scaffolds exactly the two kinds asked for" "$runs" "2"
hasnt "$out" '^== web-service ==$' "and does NOT re-run the kind D13 already scaffolds (cost without information)"
# A per-kind verdict must be a PASS, not merely a zero exit: a tool that silently skipped both kinds and
# returned 0 would otherwise read as a certification (the whole lesson family this bead came from).
passes=$(grep -cE 'PASS' <<<"$out")
[ "$passes" -ge 2 ] && ok "each kind carries its own PASS verdict" || bad "each kind carries its own PASS verdict" "found $passes PASS line(s): $out"

# An empty tool run is the failure this suite exists to make impossible: if the tool ever returns 0 while
# certifying nothing, the fleet's gate would go green over an unverified template.
if grep -qE 'verify-kinds: PASS' <<<"$out"; then ok "the tool prints an overall verdict the gate can read"
else bad "the tool prints an overall verdict the gate can read" "$out"; fi

echo
if [ "$FAIL" -gt 0 ]; then printf 'project-template-kinds: %s passed, %s FAILED\n' "$PASS" "$FAIL"; printf '  FAILED: %s\n' "${FAILED_TESTS[@]}"; exit 1; fi
printf 'project-template-kinds: %s passed, 0 failed\n' "$PASS"

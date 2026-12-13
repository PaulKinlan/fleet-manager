#!/usr/bin/env bash
# tools/browser-gate.sh — the BROWSER tier: a real browser drives the real service, so the claims a static
# check cannot make (an enforced CSP, a violation report that actually arrives, an admin view that actually
# denies) are made by the browser rather than by our own reading of a header.
#
# Why a separate command rather than a third directory in `deno test`:
#   * Deno's per-test `permissions` option can only RESTRICT. Measured on this fleet (Deno 2.9.7):
#     `Deno.test({ permissions: { run: true } })` under a bare `deno test` dies with "NotCapable: Can't
#     escalate parent thread permissions". So the flags have to come from the invocation, which means this
#     file exists.
#   * the web module is required to start a browser, which is the fleet's scarcest resource
#     (`~/fleet/roles/common.md`): the FAST tier must stay cheap, so the browser is paid for once per landing
#     by the FULL gate, and the requirement that it is closed lives in a `finally` in the suite itself.
#
# It REFUSES TO PRETEND, in both directions:
#   * a non-web service has no browser contract at all (`fleet-bopq`), so this prints SKIP and exits 0 - a
#     gate that goes red on a repo which must not emit headers is a gate failing for reasons outside the diff;
#   * no browser on the machine is NOT a skip: for a web service it exits 78, because a full gate that passes
#     without driving a browser certifies the one claim this tier exists to make. The operator who has decided
#     to accept an unverified run says so explicitly with BROWSER_GATE_ALLOW_SKIP=1, and both this gate and
#     the full gate's final line then say the tier did not run.
#
# Usage:
#   bash tools/browser-gate.sh            # run the tier, or explain why it did not run
#   bash tools/browser-gate.sh --list     # what it would run, and nothing else
#
# Exit codes: 0 = the browser suite passed, or the tier does not apply here (non-web kind, or an explicitly
# allowed skip). 1 = the suite FAILED. 78 = the machine cannot run the tier. 124/137/143 = the bound killed
# it. Anything but 0 is "unknown", and never a pass.
#   * the FAST tier never runs any of this: the browser is paid for once per landing by the FULL gate, and the
#     requirement that it is closed lives in a `finally` in the suite itself.
set -uo pipefail

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
CONFIG="$ROOT/src/obs/config.ts"
SUITE_DIR="tests/browser"
# The permissions the browser suite genuinely needs, and no more: net (a local port + the browser's CDP
# socket), run (Chrome), read/write (its profile directory and the DevToolsActivePort file), env (Chrome's
# own environment). Nothing is granted for the whole repo - only this invocation carries them.
DENO_FLAGS=(--allow-net --allow-run --allow-read --allow-write --allow-env)

LIST=0
case "${1:-}" in
  --list) LIST=1 ;;
  "") ;;
  *) echo "browser-gate: unknown argument '$1'" >&2; exit 2 ;;
esac

[ -f "$CONFIG" ] || { echo "browser-gate: $CONFIG is missing; this is not the scaffold the gate expects" >&2; exit 1; }
# The kind is substituted by `fleet scaffold --kind`. An unsubstituted tree is the TEMPLATE, not a project:
# running the browser tier against it would assert a kind nobody chose.
kind=$(sed -n 's/^export const ARTEFACT_KIND: string = "\(.*\)";$/\1/p' "$CONFIG")
[ -n "$kind" ] || { echo "browser-gate: could not read ARTEFACT_KIND from $CONFIG" >&2; exit 1; }
# The marker is built from its pieces on purpose: writing the braced form literally here would put a
# placeholder-looking sequence in the TEMPLATE, and the scaffold refuses to ship any surviving one.
PLACEHOLDER_MARK=$'{\x7b'
case $kind in
  *"$PLACEHOLDER_MARK"*)
    echo "browser-gate: FAIL this tree still carries the scaffold's KIND placeholder - it is the template, not a scaffolded repo. Run 'fleet scaffold --kind web-service'." >&2
    exit 1 ;;
  web-service|non-web-service|library) ;;
  *) echo "browser-gate: unknown kind '$kind' in $CONFIG" >&2; exit 1 ;;
esac

if [ "$kind" != web-service ]; then
  echo "browser-gate: SKIP kind=$kind has no browser contract (no CSP, no collector, no admin view) - fleet-bopq"
  echo "gate-tier: not-applicable"
  exit 0
fi

[ -d "$ROOT/$SUITE_DIR" ] || { echo "browser-gate: FAIL $SUITE_DIR is missing for a web service" >&2; exit 1; }
mapfile -t SUITES < <(find "$ROOT/$SUITE_DIR" -name '*.test.ts' -type f | sort)
[ "${#SUITES[@]}" -gt 0 ] || { echo "browser-gate: FAIL no suites in $SUITE_DIR for a web service" >&2; exit 1; }
if [ "$LIST" -eq 1 ]; then
  printf '%s\n' "${SUITES[@]#"$ROOT/"}"; exit 0
fi

command -v deno >/dev/null 2>&1 || { echo "browser-gate: FAIL no deno on PATH (it is this project's declared toolchain)" >&2; exit 1; }

BROWSER=""
# The candidate list is overridable so this gate's own suite can simulate a VM with NO browser without a
# filesystem trick - the hub has a real Chrome at /usr/bin/google-chrome, so hiding one by reordering PATH
# tests nothing (measured: the first version of the suite "skipped" straight into a real browser).
# An explicitly exported value wins, the same convention as FAST_GATE_RUNNER in tools/fast-gate.sh.
for candidate in ${BROWSER_GATE_BROWSERS:-google-chrome google-chrome-stable chromium chromium-browser}; do
  if command -v "$candidate" >/dev/null 2>&1; then BROWSER=$candidate; break; fi
done
if [ -z "$BROWSER" ]; then
  if [ "${BROWSER_GATE_ALLOW_SKIP:-}" = "1" ]; then
    echo "browser-gate: SKIPPED by BROWSER_GATE_ALLOW_SKIP=1 - the browser tier DID NOT RUN, so this project's web-service acceptance is UNVERIFIED here"
    echo "gate-tier: unverified"
    exit 0
  fi
  cat >&2 <<'MSG'
browser-gate: FAIL no chrome/chromium on this VM, so the browser tier CANNOT RUN.

Why this is a FAILURE and not a quiet SKIP: for a web-service artefact this tier is the only thing that
drives the claims the project rests on (an enforced CSP, a violation report that really arrives, an admin
view that really denies). A full gate that printed PASS after skipping it would certify exactly what the
Functional Verification Mandate forbids - "if you cannot drive it in a browser, say so explicitly and mark it
unverified" (Paul, 2026-08-14) - and the first version of this file did precisely that (review finding,
fleet-rs5x).

  * every project VM gets a browser from remote/provision.sh - install one, or
  * if you have decided to accept an explicitly UNVERIFIED run, say so out loud:
        BROWSER_GATE_ALLOW_SKIP=1 bash tools/browser-gate.sh
    (the gate then prints that the tier did not run, and the full gate's final line says so too)
MSG
  # 78 = EX_CONFIG: this MACHINE cannot run the tier. Distinct from 1 (the tier ran and failed) and from 124
  # (the bound killed it), because "unknown" must never be spelled like "green".
  exit 78
fi

# A hard bound, because this is the tier that can hang: `timeout` sends SIGTERM and the browser ignores it,
# so the -k is what actually ends it (`roles/lessons.md`, and the reason a bound must exceed the real run).
BOUND=${BROWSER_GATE_TIMEOUT:-180}
echo "browser-gate: running ${#SUITES[@]} suite(s) in $SUITE_DIR with $BROWSER (bound ${BOUND}s)"
if command -v timeout >/dev/null 2>&1; then
  ( cd "$ROOT" && timeout -k 30 "$BOUND" deno test "${DENO_FLAGS[@]}" "$SUITE_DIR" )
else
  ( cd "$ROOT" && deno test "${DENO_FLAGS[@]}" "$SUITE_DIR" )
fi
rc=$?
if [ "$rc" -eq 0 ]; then
  echo "browser-gate: PASS (kind=$kind, browser=$BROWSER)"
else
  echo "browser-gate: FAIL (deno test rc=$rc; 124/137/143 mean the bound killed it, which is 'unknown', not 'pass')" >&2
fi
exit $rc

#!/usr/bin/env bash
# tools/full-gate.sh — the FULL gate: the static checks, every suite in both test tiers, and the browser tier.
#
# Who runs it, and when (`~/fleet/docs/speed.md`):
#   * the MERGER, once per landing, on the merged union of every cleared branch (R1, R11, R13);
#   * never an implementer lane while iterating — that is `tools/fast-gate.sh` / `fleet-check --fast` (R2).
#   `bin/fleet-check` enforces this: a non-merger lane asking for the full gate is refused.
# Budget: <= 300 s median on 8 vCPU (R1). Record the first measurement on this project's bead.
#
# THREE steps, deliberately: static, tests, browser. The browser tier is the only place the browser-facing
# claims are DRIVEN rather than read (an enforced CSP, a violation report that really arrives, an admin view
# that really denies — `fleet-rs5x`), and it is here rather than in the fast gate because it starts a browser
# and does not need to run on every iteration. tools/browser-gate.sh decides whether the tier applies at all
# and never fails for a reason outside the diff: for a non-web kind (`fleet-bopq`) it skips and says so in the
# final line, and a machine with no browser is a FAILURE unless the operator explicitly accepts an unverified
# run - because a gate that goes green without running the tier would certify exactly the claim the tier
# exists to make (`fleet-rs5x` review; Paul, 2026-08-14).
#
# It is also the independent oracle the fast gate cannot be: the fast gate proves that every changed file
# HAD a suite (fleet-1n0z mode (a)). It cannot prove that the suites it selected were ALL of them (mode (b)).
# This run is what can.
set -uo pipefail

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
CONF="$HERE/gate.conf"
# An explicitly exported value wins over the profile's: capture before sourcing tools/gate.conf.
# (Plain assignment in gate.conf + this capture, rather than `${VAR:-default}` there, because a placeholder
# inside a default form is parsed wrong - see the comment in tools/gate.conf.)
_ENV_FAST=${FAST_GATE_RUNNER-}; _ENV_FULL=${FULL_TIER_CMD-}; _ENV_STATIC=${STATIC_CMD-}
# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"
[ -n "$_ENV_FAST" ] && FAST_GATE_RUNNER=$_ENV_FAST
[ -n "$_ENV_FULL" ] && FULL_TIER_CMD=$_ENV_FULL
[ -n "$_ENV_STATIC" ] && STATIC_CMD=$_ENV_STATIC
STATIC_CMD=${STATIC_CMD:-true}
FULL_TIER_CMD=${FULL_TIER_CMD:-deno test tests/unit tests/integration}
: "${FULL_TIER_CMD:?tools/gate.conf did not set FULL_TIER_CMD and no override was given}"

rc=0
step() { printf '\n[gate] %s\n' "$1"; }

step "static: $STATIC_CMD"
( cd "$ROOT" && eval "$STATIC_CMD" ) || rc=1

step "tests: $FULL_TIER_CMD"
( cd "$ROOT" && eval "$FULL_TIER_CMD" ) || rc=1

if [ -f "$ROOT/tools/browser-gate.sh" ]; then
  step "browser: bash tools/browser-gate.sh"
  # Captured rather than streamed, so that "the tier did not run" reaches the FINAL line. A verdict of PASS
  # that hides a skipped acceptance tier is a false green, and the first version of this gate did exactly that
  # (review finding, fleet-rs5x).
  browser_log=$( cd "$ROOT" && eval "bash tools/browser-gate.sh" 2>&1 ); brc=$?
  printf '%s\n' "$browser_log"
  [ "$brc" -eq 0 ] || rc=1
  # READ THE TIER, DO NOT RE-DERIVE IT (fleet-l2vu8). This used to classify the tier by matching ENGLISH in the
  # captured log ('DID NOT RUN', 'SKIP kind='), which meant browser-gate's own machine-readable verdict was
  # produced and then thrown away by its first consumer - the same defect one layer up from the one
  # fleet-040tx fixed, and the same sentence: consumers read codes, logs and records, not prose. The token is
  # now the SINGLE definition of the tier; an unrecognised or absent token is reported as unknown rather than
  # assumed to be 'ran', because assuming ran is exactly the false green this whole change exists to remove.
  case "$browser_log" in
    *"gate-tier: unverified"*)     BROWSER_TIER=unverified ;;
    *"gate-tier: not-applicable"*) BROWSER_TIER=not-applicable ;;
    *"gate-tier: ran"*)            BROWSER_TIER=ran ;;
    *)                             BROWSER_TIER=unknown ;;
  esac
fi

if [ "$rc" -eq 0 ]; then
  case "$BROWSER_TIER" in
    unverified)
      echo "full gate: PASS (WITHOUT the browser tier - no browser on this VM and BROWSER_GATE_ALLOW_SKIP=1 was set, so the web-service acceptance is UNVERIFIED)" ;;
    not-applicable)
      echo "full gate: PASS (no browser tier for this artefact kind - fleet-bopq)" ;;
    *)
      echo "full gate: PASS" ;;
  esac
else
  echo "full gate: FAIL" >&2
fi

# THE TIER TOKEN IS FOR CONSUMERS, NOT FOR READERS (fleet-040tx). The three cases below were already computed
# and already labelled in the prose line above - and the prose was the ONLY place they existed, so every
# consumer that reads the exit code saw one value for three different situations: a run with its acceptance
# tier exercised, a kind that legitimately has no such tier, and a kind that REQUIRES it and did not get it.
# The exit code stays the verdict (rc is unchanged); this line carries the fact the verdict cannot express,
# so a consumer can tell 'PASS' from 'PASS with an unrun, kind-required tier' without parsing English.
echo "gate-tier: ${BROWSER_TIER:-not-run}"
exit $rc

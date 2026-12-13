#!/usr/bin/env bash
# tests/lib/root.sh — THE ONE ROOT, TOLD RATHER THAN INFERRED (fleet-fbap).
#
# Source this to learn which tree the suites are being run against:
#
#   HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)     # the old way: inferred
#   . "$(dirname "$(readlink -f "$0")")/lib/root.sh"            # the new way: told
#
# WHY THIS EXISTS, AND WHY IT IS NOT A WRONG-ROOT BUG FIX. 23 suites each inferred their own root from where
# the test file happens to live. Measured (fleet-fbap): those inferences resolve to the SAME tree as the
# runner's today, every time, because `readlink -f "$0"` resolves against the caller's cwd and the gate cds
# into the tree before running suites - a probe run cwd-relative from inside the tree AND by absolute path
# from /tmp printed the tree both times. The failure that looked like this (l59d) was BYTES CHANGING UNDER A
# CORRECT TREE, which is what fleet-arx8 now records as STALE.
#
# So this removes a SECOND PLACE THAT RESOLVES THE SAME THING - the class that produced arx8, y2wd and vtvb -
# rather than fixing a live wrong-root bug. A root that is TOLD cannot disagree with the runner's by
# construction. It is deliberately a migration rather than a big bang: suites adopt it as they are touched,
# and an arm asserting "no suite derives its own root" only becomes a gate when the last suite moves.
#
# CONTRACT:
#   * FLEET_TEST_ROOT set and a directory  -> HERE is that value. Told wins, always, whatever the cwd.
#   * FLEET_TEST_ROOT set but NOT usable   -> LOUD failure, no fallback. A quiet fall back to inference is
#     exactly how two resolutions drift apart again, which is the whole point of the file.
#   * FLEET_TEST_ROOT unset                -> derive from $0, so every existing caller keeps working unchanged.
#
# $0 here is the SOURCING script, not this file: bash sets $0 to the script that was invoked, including
# inside a sourced file. That is what makes the fallback below behave identically to the line it replaces.

if [ -n "${FLEET_TEST_ROOT:-}" ]; then
  if [ -d "$FLEET_TEST_ROOT" ]; then
    HERE="$FLEET_TEST_ROOT"
  else
    echo "tests/lib/root.sh: FLEET_TEST_ROOT='$FLEET_TEST_ROOT' is not a directory - REFUSING to fall back to inferring a root from \$0, because a silent fallback is exactly the disagreement this file exists to remove (fleet-fbap). Fix FLEET_TEST_ROOT or unset it." >&2
    return 1 2>/dev/null || exit 1
  fi
else
  HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
fi

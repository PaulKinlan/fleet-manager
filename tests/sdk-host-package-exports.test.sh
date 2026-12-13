#!/usr/bin/env bash
# fleet-fhda: the host must use only what the pi package EXPORTS.
#
# THE GAP THIS FILLS: tests/sdk-host-shutdown.test.sh already proves the behaviour - it extracts the real
# stop() from host.mjs and INVOKES it, observing hasHandlers:session_shutdown -> emit:session_shutdown ->
# dispose in that order, which is better than any source grep. But it supplies its OWN stub runner, so it
# passes against any host that calls the right METHOD on whatever runner it is handed. If a pi release stops
# exporting ExtensionRunner from its root, host.mjs's shutdown path degrades to the catch-and-log branch
# again and THAT suite still goes green. This suite is the one that notices the upgrade, and it is why it is
# separate: the behavioural suite owns the behaviour, this owns the dependency.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PKG="${PI_PKG:-/home/exedev/fleet/sdk-host/node_modules/@earendil-works/pi-coding-agent}"
HOST="$HERE/sdk-host/host.mjs"
PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); echo "  ok   $1"; }
fail() { FAIL=$((FAIL+1)); echo "  NOT OK - $1"; }

# 1: the exact regression from the bead - a package-INTERNAL import. Comments are excluded, because
# host.mjs deliberately quotes the old path in the comment explaining why it is gone.
hits=$(grep -nE "['\"]@earendil-works/pi-coding-agent/(dist|src)/" "$HOST" 2>/dev/null | grep -vE '^[0-9]+: *//' || true)
if [ -z "$hits" ]; then pass "no package-internal import in host.mjs (the fleet-fhda cause is gone)"
else fail "host.mjs imports a package internal again: $hits"; fi

# 2: the API the fix depends on is really exported by the installed package root. Imported by FILE PATH on
# purpose: it is the exports-restriction-free way to ask the same question the host asks by package name.
if node --input-type=module -e "import('$PKG/dist/index.js').then(m => process.exit(typeof m.ExtensionRunner === 'function' ? 0 : 1)).catch(() => process.exit(1));" 2>/dev/null; then
  pass "the installed pi package still exports ExtensionRunner from its root"
else
  fail "the installed pi package no longer exports ExtensionRunner - host.mjs would silently stop telling lanes they are shutting down"
fi

# 3: and the host uses that exported instance rather than a private path.
grep -q 'extensionRunner' "$HOST" && pass "host.mjs drives the exported runner instance" || fail "host.mjs no longer reads extensionRunner"

printf '1..%d\n' "$((PASS + FAIL))"
echo "-- sdk-host package exports: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]

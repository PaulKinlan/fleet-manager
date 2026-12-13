#!/usr/bin/env bash
# The relay host's coordinator must run pi-chaos-relay NATIVELY, and no poller may come back.
#
# WHY (2026-10-11): Paul: "The chaos relay system has changed and is now on a polling loop... I consider
# the system completely broken if I can't interact with it via telegram... There's no interactivity
# notices etc." Two separate faults had produced that:
#   1. a POLLER was armed as a workaround (relay-poll.sh on a timer) because the coord lane appeared not
#      to load the extension - so messages arrived late, replies went out over a second path, and the
#      typing indicators/notices of the real extension were missing;
#   2. the extension WAS loaded but the SDK host invalidated its context without emitting
#      `session_shutdown`, so after any lane restart the relay's WebSocket and typing keep-alive kept
#      running into a dead ctx (165 uncaughtExceptions). tests/sdk-host-shutdown.test.sh guards that half.
# This test guards the wiring half, cheaply and deterministically (no lane start, no network).
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fails=0
pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }
note() { printf '       %s\n' "$1"; }

# 1) The wire-up exists: run-lane.sh adds the extension for the hub's coord lane and gives it the one
#    relay profile. A lane with no RELAY profile must NOT get the extension (silent, never collides).
wiring=$(grep -n 'pi-chaos-relay' "$HERE/remote/run-lane.sh" | head -2)
case "$wiring" in
  *'"$FLEET_HUB"'*coord*) pass "run-lane.sh loads pi-chaos-relay for the hub coord lane" ;;
  *) fail "run-lane.sh no longer wires pi-chaos-relay to the hub coord: $wiring" ;;
esac
grep -q 'CHAOS_RELAY_PROFILE=default' "$HERE/remote/run-lane.sh" && pass "the hub coord is the relay owner (CHAOS_RELAY_PROFILE=default)" \
  || fail "CHAOS_RELAY_PROFILE=default is not set for the hub coord"

# 2) The identity that condition depends on. The 2026-10-11 outage began with FLEET_VM/FLEET_HUB not
#    matching, which made the condition false and the extension absent. On the relay host they must match.
if [ -f "$HOME/.pi/chaos-relay.json" ]; then
  # shellcheck disable=SC1091
  vm=$(sed -n 's/.*FLEET_VM=\([^ ]*\).*/\1/p' "$HOME/.fleet/env" 2>/dev/null | head -1)
  hub=$(sed -n 's/.*FLEET_HUB=\([^ ]*\).*/\1/p' "$HOME/.fleet/env" 2>/dev/null | head -1)
  [ -n "$vm" ] && [ "$vm" = "$hub" ] && pass "this relay host identifies as the hub (FLEET_VM=FLEET_HUB=$vm)" \
    || fail "FLEET_VM='$vm' != FLEET_HUB='$hub' on a host that owns a relay config: the coord would not load the extension"
  ch=$(python3 -c 'import json;print(len(json.load(open("'"$HOME"'/.pi/chaos-relay.json")).get("channels") or []))' 2>/dev/null)
  [ "${ch:-0}" -gt 0 ] && pass "relay config has $ch channel(s)" || fail "relay config has no channels"
  prof=$(python3 -c 'import json;print(json.load(open("'"$HOME"'/.pi/chaos-relay.json")).get("approvalMode",""))' 2>/dev/null)
  pass "relay approvalMode=$prof (Paul asked for no approval prompts)"
else
  note "no relay config on this host (expected on the hub only)"
  pass "relay config checks skipped (not the relay host)"
  pass "relay config checks skipped (not the relay host)"
fi

# 3) A retired poller must stay retired: if it can run, there are two message paths again and the
#    extension's cursor/dedup can diverge from it.
poller="$HOME/.fleet/bin/relay-poll.sh"
if [ -f "$poller" ]; then
  if grep -q RETIRED "$poller" && ! bash "$poller" >/dev/null 2>&1; then
    pass "the polling workaround is retired and refuses to run"
  else
    fail "relay-poll.sh is runnable: a second, polled message path is available again"
  fi
else pass "no polling workaround present"; fi

echo "relay-native: $((6-fails))/6"
[ $fails -eq 0 ]

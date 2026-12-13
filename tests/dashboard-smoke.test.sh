#!/usr/bin/env bash
# Start the dashboard server and ask it for its pages, so an import or startup error is caught before a
# landing. WHY: on 2026-10-09 a new module imported `spawn` from node:fs. `node --check` passed (it is
# valid syntax); the fleet gate passed (it only syntax-checked); the live dashboard then failed to boot
# and Paul would have found it. Same class as the watchdog ReferenceError the same day - a check is not a
# run - so this runs the thing, on a throwaway port, and asserts it answers.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PORT=${DASH_TEST_PORT:-8049}
fails=0
pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }

log=$(mktemp)
FLEET_DASHBOARD_PORT=$PORT node "$HERE/dashboard/server.mjs" >"$log" 2>&1 &
pid=$!
trap 'kill $pid 2>/dev/null' EXIT

up=""
for i in $(seq 1 25); do
  sleep 0.4
  if curl -fsS -m 3 -H 'x-exedev-email: test@local' "http://localhost:$PORT/" -o /dev/null 2>/dev/null; then up=1; break; fi
  kill -0 $pid 2>/dev/null || break
done
if [ -n "$up" ]; then pass "server started on :$PORT"
else fail "server did not start"; sed 's/^/       /' "$log" | tail -8; echo "dashboard smoke: $((2-fails))/2"; exit 1; fi

# The endpoints the UI depends on. /api/state and /api/beads fan out to every VM and are slow by design;
# they are allowed to be slow, not to 500. Everything here must answer with JSON.
for path in /api/logins /api/secrets /api/services /api/watchdog; do
  code=$(curl -s -o /tmp/.dash.out -w '%{http_code}' -m 60 -H 'x-exedev-email: test@local' "http://localhost:$PORT$path")
  if [ "$code" = 200 ] && grep -q '[{[]' <<<"$(head -c 1 /tmp/.dash.out)"; then pass "$path 200 json"
  else fail "$path -> $code"; head -c 200 /tmp/.dash.out | sed 's/^/       /'; fi
done
# Refusals must be refusals, not silent successes. Loopback counts as the owner on purpose: the dashboard
# runs on the hub and the fleet's own tooling talks to it locally. So the gate to test is a request that
# arrives from OFF the VM (a peer, or anything relayed), which must be refused.
IP=$(hostname -I 2>/dev/null | awk '{print $1}')
if [ -n "$IP" ]; then
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 -X POST -H 'content-type: application/json' -d '{"op":"start"}' "http://$IP:$PORT/api/logins")
  [ "$code" = 403 ] && pass "POST /api/logins from off-VM ($IP) -> 403" || fail "POST from off-VM -> $code (expected 403)"
else
  pass "off-VM refusal check skipped (no non-loopback address)"
fi

# /api/usage-agg returns valid JSON shape (and folds archive/usage/ snapshots if any are present locally).
uxtry() { curl -s -o /tmp/.dash.ux -w '%{http_code}' -m 120 -H 'x-exedev-email: test@local' "http://localhost:$PORT/api/usage-agg?range=all&bucket=day"; }
uxok() { node -e '
const d = JSON.parse(require("node:fs").readFileSync("/tmp/.dash.ux", "utf8"));
if (!Array.isArray(d.rows)) throw new Error("rows[] missing from /api/usage-agg response");
const gone = new Set((d.archived?.vms || []).map((c) => c.vm));
if (gone.size && !d.rows.some((r) => gone.has(r[1]))) throw new Error("archived rows missing from rows[]");
' 2>/dev/null; }
code=$(uxtry); uxok || { sleep 2; code=$(uxtry); }
if [ "$code" = 200 ] && uxok; then pass "/api/usage-agg returns valid JSON shape"
else fail "/api/usage-agg -> $code (invalid usage-agg payload)"; head -c 300 /tmp/.dash.ux | sed 's/^/       /'; fi

echo "dashboard smoke: $((6-fails))/6"
[ $fails -eq 0 ]

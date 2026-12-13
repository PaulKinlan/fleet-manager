#!/usr/bin/env bash
# tests/http-authz.test.sh — regression suite for HTTP caller authorization (fleet-juev)
# Verifies:
# 1. inbox /park route enforces the same hub-only source gate as sibling mutating routes
# 2. inbox fails closed: absence of attestation headers on network requests is rejected, not treated as local VM
# 3. dashboard mutating endpoints enforce the owner authorization gate (owner email or loopback)
# 4. properly attested requests (hub, owner, local loopback) continue to be allowed
set -euo pipefail

passes=0; fails=0
pass() { echo "  ok   $1"; passes=$((passes+1)); }
fail() { echo "  FAIL $1: $2"; fails=$((fails+1)); }

TEST_DIR=$(mktemp -d /tmp/fleet-authz-test-XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT

# Find non-loopback IP for simulating external/network caller
NON_LOOPBACK_IP=$(ip -o -4 addr show scope global | awk '{print $4}' | cut -d/ -f1 | head -n1)
if [ -z "$NON_LOOPBACK_IP" ]; then
  echo "SKIP: No non-loopback IPv4 interface found"
  exit 0
fi

INBOX_PORT=19781
DASH_PORT=19782
VMUI_PORT=19783

MOCK_HOME="$TEST_DIR/home"
mkdir -p "$MOCK_HOME/.fleet/lanes" "$MOCK_HOME/.fleet/spool/pending" "$MOCK_HOME/.fleet/spool/delivered" "$MOCK_HOME/fleet/bin"
touch "$MOCK_HOME/.fleet/lanes/coord.conf"

# Start inbox server in background
FLEET_INBOX_PORT="$INBOX_PORT" HOME="$MOCK_HOME" FLEET_VM="test-vm" node inbox/server.mjs > "$TEST_DIR/inbox.log" 2>&1 &
INBOX_PID=$!

# Start dashboard server in background
FLEET_DASHBOARD_PORT="$DASH_PORT" FLEET_INBOX_PORT="$INBOX_PORT" HOME="$MOCK_HOME" FLEET_VM="fleet-manager" node dashboard/server.mjs > "$TEST_DIR/dash.log" 2>&1 &
DASH_PID=$!

# Start vmui server in background
FLEET_VMUI_PORT="$VMUI_PORT" FLEET_INBOX_PORT="$INBOX_PORT" HOME="$MOCK_HOME" FLEET_VM="fleet-manager" node vmui/server.mjs > "$TEST_DIR/vmui.log" 2>&1 &
VMUI_PID=$!

trap 'kill -9 "$INBOX_PID" "$DASH_PID" "$VMUI_PID" 2>/dev/null || true; rm -rf "$TEST_DIR"' EXIT

# Wait for servers to be listening
for i in $(seq 1 40); do
  curl -s "http://127.0.0.1:$INBOX_PORT/health" >/dev/null 2>&1 && \
  curl -s "http://127.0.0.1:$DASH_PORT/api/services" >/dev/null 2>&1 && \
  curl -s "http://127.0.0.1:$VMUI_PORT/api/services" >/dev/null 2>&1 && break
  sleep 0.1
done

echo "1. syntax checks"
node --check inbox/server.mjs && pass "1a inbox/server.mjs syntax is valid" || fail "1a syntax" "inbox/server.mjs syntax error"
node --check dashboard/server.mjs && pass "1b dashboard/server.mjs syntax is valid" || fail "1b syntax" "dashboard/server.mjs syntax error"
node --check vmui/server.mjs && pass "1c vmui/server.mjs syntax is valid" || fail "1c syntax" "vmui/server.mjs syntax error"

echo "2. inbox caller authorization and fail-closed defaults (inbox/server.mjs)"

# 2a: /park from non-loopback without attestation returns 403
code=$(curl -s -o "$TEST_DIR/res2a.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/park" \
  -H "content-type: application/json" -d '{"branch":"fleet/b1","reason":"park test"}')
if [ "$code" = "403" ] && grep -q '"hub only"' "$TEST_DIR/res2a.json"; then
  pass "2a /park without attestation from non-loopback rejected with 403"
else
  fail "2a /park without attestation" "got HTTP $code: $(cat "$TEST_DIR/res2a.json")"
fi

# 2b: /hold from non-loopback without attestation returns 403
code=$(curl -s -o "$TEST_DIR/res2b.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/hold" \
  -H "content-type: application/json" -d '{"mode":"full"}')
if [ "$code" = "403" ] && grep -q '"hub only"' "$TEST_DIR/res2b.json"; then
  pass "2b /hold without attestation from non-loopback rejected with 403"
else
  fail "2b /hold without attestation" "got HTTP $code: $(cat "$TEST_DIR/res2b.json")"
fi

# 2c: /autopilot from non-loopback without attestation returns 403
code=$(curl -s -o "$TEST_DIR/res2c.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/autopilot" \
  -H "content-type: application/json" -d '{"on":true}')
if [ "$code" = "403" ] && grep -q '"hub only"' "$TEST_DIR/res2c.json"; then
  pass "2c /autopilot without attestation from non-loopback rejected with 403"
else
  fail "2c /autopilot without attestation" "got HTTP $code: $(cat "$TEST_DIR/res2c.json")"
fi

# 2d: /lanes from non-loopback without attestation returns 403
code=$(curl -s -o "$TEST_DIR/res2d.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/lanes" \
  -H "content-type: application/json" -d '{"action":"restart","lane":"coord"}')
if [ "$code" = "403" ] && grep -q '"hub only"' "$TEST_DIR/res2d.json"; then
  pass "2d /lanes without attestation from non-loopback rejected with 403"
else
  fail "2d /lanes without attestation" "got HTTP $code: $(cat "$TEST_DIR/res2d.json")"
fi

# 2e: /beads/dispatch from non-loopback without attestation returns 403
code=$(curl -s -o "$TEST_DIR/res2e.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/beads/dispatch" \
  -H "content-type: application/json" -d '{"db":"test","id":"b1"}')
if [ "$code" = "403" ] && grep -q '"hub only"' "$TEST_DIR/res2e.json"; then
  pass "2e /beads/dispatch without attestation from non-loopback rejected with 403"
else
  fail "2e /beads/dispatch without attestation" "got HTTP $code: $(cat "$TEST_DIR/res2e.json")"
fi

# 2f: /beads/op from non-loopback without attestation returns 403
code=$(curl -s -o "$TEST_DIR/res2f.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/beads/op" \
  -H "content-type: application/json" -d '{"db":"test","op":"create"}')
if [ "$code" = "403" ]; then
  pass "2f /beads/op without attestation from non-loopback rejected with 403"
else
  fail "2f /beads/op without attestation" "got HTTP $code: $(cat "$TEST_DIR/res2f.json")"
fi

# 2g: /msg from non-loopback without attestation returns 401
code=$(curl -s -o "$TEST_DIR/res2g.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/msg" \
  -H "content-type: application/json" -d '{"to":"coord","text":"hello"}')
if [ "$code" = "401" ] && grep -q '"unauthenticated' "$TEST_DIR/res2g.json"; then
  pass "2g /msg without attestation from non-loopback rejected with 401"
else
  fail "2g /msg without attestation" "got HTTP $code: $(cat "$TEST_DIR/res2g.json")"
fi

# 2h: /park with valid HUB attestation header is permitted (200)
code=$(curl -s -o "$TEST_DIR/res2h.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/park" \
  -H "content-type: application/json" -H "x-exedev-source-vm: fleet-manager" \
  -d '{"branch":"fleet/b1","reason":"park test"}')
if [ "$code" = "200" ] && grep -q '"ok":true' "$TEST_DIR/res2h.json"; then
  pass "2h /park with HUB source attestation permitted"
else
  fail "2h /park with HUB source attestation" "got HTTP $code: $(cat "$TEST_DIR/res2h.json")"
fi

# 2i: /park with valid HUB token ctx is permitted (200)
code=$(curl -s -o "$TEST_DIR/res2i.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/park" \
  -H "content-type: application/json" -H 'x-exedev-token-ctx: {"fleet_vm":"fleet-manager"}' \
  -d '{"branch":"fleet/b2","reason":"park test 2"}')
if [ "$code" = "200" ] && grep -q '"ok":true' "$TEST_DIR/res2i.json"; then
  pass "2i /park with HUB token context permitted"
else
  fail "2i /park with HUB token context" "got HTTP $code: $(cat "$TEST_DIR/res2i.json")"
fi

# 2j: /park with unverified owner email from non-loopback is rejected with 403 (fleet-k55s)
code=$(curl -s -o "$TEST_DIR/res2j.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/park" \
  -H "content-type: application/json" -H "x-exedev-email: paul@example.com" \
  -d '{"branch":"fleet/b3","reason":"park test 3"}')
if [ "$code" = "403" ] && grep -q '"hub only"' "$TEST_DIR/res2j.json"; then
  pass "2j /park with unverified owner email from non-loopback rejected with 403 (fleet-k55s)"
else
  fail "2j /park with unverified owner email" "got HTTP $code: $(cat "$TEST_DIR/res2j.json")"
fi

# 2k: /park via loopback connection permitted as local VM (200)
code=$(curl -s -o "$TEST_DIR/res2k.json" -w "%{http_code}" -X POST "http://127.0.0.1:$INBOX_PORT/park" \
  -H "content-type: application/json" -d '{"branch":"fleet/b4","reason":"park test 4"}')
if [ "$code" = "200" ] && grep -q '"ok":true' "$TEST_DIR/res2k.json"; then
  pass "2k /park via loopback permitted as local VM"
else
  fail "2k /park via loopback" "got HTTP $code: $(cat "$TEST_DIR/res2k.json")"
fi

# 2l: /park from non-hub peer VM rejected with 403
code=$(curl -s -o "$TEST_DIR/res2l.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/park" \
  -H "content-type: application/json" -H "x-exedev-source-vm: voicebox" \
  -d '{"branch":"fleet/b5","reason":"park test 5"}')
if [ "$code" = "403" ] && grep -q '"hub only"' "$TEST_DIR/res2l.json"; then
  pass "2l /park from non-hub peer VM rejected with 403"
else
  fail "2l /park from non-hub peer VM" "got HTTP $code: $(cat "$TEST_DIR/res2l.json")"
fi

# 2m: /msg from peer VM accepted with 202
code=$(curl -s -o "$TEST_DIR/res2m.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$INBOX_PORT/msg" \
  -H "content-type: application/json" -H "x-exedev-source-vm: voicebox" \
  -d '{"to":"coord","text":"cross-vm message from voicebox"}')
if [ "$code" = "202" ]; then
  pass "2m /msg with peer attestation accepted with 202"
else
  fail "2m /msg with peer attestation" "got HTTP $code: $(cat "$TEST_DIR/res2m.json")"
fi

echo "3. dashboard owner authorization (dashboard/server.mjs)"

# 3a: /api/secrets without owner header rejected with 403
code=$(curl -s -o "$TEST_DIR/res3a.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/secrets" \
  -H "content-type: application/json" -d '{"name":"FOO","value":"bar"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3a.json"; then
  pass "3a /api/secrets without owner rejected with 403"
else
  fail "3a /api/secrets without owner" "got HTTP $code: $(cat "$TEST_DIR/res3a.json")"
fi

# 3b: /api/beads/dispatch without owner header rejected with 403
code=$(curl -s -o "$TEST_DIR/res3b.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/beads/dispatch" \
  -H "content-type: application/json" -d '{"vm":"voicebox","db":"voicebox","id":"vb-1"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3b.json"; then
  pass "3b /api/beads/dispatch without owner rejected with 403"
else
  fail "3b /api/beads/dispatch without owner" "got HTTP $code: $(cat "$TEST_DIR/res3b.json")"
fi

# 3c: /api/watchdog without owner header rejected with 403
code=$(curl -s -o "$TEST_DIR/res3c.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/watchdog" \
  -H "content-type: application/json" -d '{}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3c.json"; then
  pass "3c /api/watchdog without owner rejected with 403"
else
  fail "3c /api/watchdog without owner" "got HTTP $code: $(cat "$TEST_DIR/res3c.json")"
fi

# 3d: /api/park without owner header rejected with 403
code=$(curl -s -o "$TEST_DIR/res3d.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/park" \
  -H "content-type: application/json" -d '{"vm":"voicebox","branch":"fleet/b1","reason":"test"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3d.json"; then
  pass "3d /api/park without owner rejected with 403"
else
  fail "3d /api/park without owner" "got HTTP $code: $(cat "$TEST_DIR/res3d.json")"
fi

# 3e: /api/hold without owner header rejected with 403
code=$(curl -s -o "$TEST_DIR/res3e.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/hold" \
  -H "content-type: application/json" -d '{"vm":"voicebox","mode":"full"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3e.json"; then
  pass "3e /api/hold without owner rejected with 403"
else
  fail "3e /api/hold without owner" "got HTTP $code: $(cat "$TEST_DIR/res3e.json")"
fi

# 3f: /api/autopilot without owner header rejected with 403
code=$(curl -s -o "$TEST_DIR/res3f.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/autopilot" \
  -H "content-type: application/json" -d '{"vm":"voicebox","on":true}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3f.json"; then
  pass "3f /api/autopilot without owner rejected with 403"
else
  fail "3f /api/autopilot without owner" "got HTTP $code: $(cat "$TEST_DIR/res3f.json")"
fi

# 3g: /api/beads/op without owner header rejected with 403
code=$(curl -s -o "$TEST_DIR/res3g.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/beads/op" \
  -H "content-type: application/json" -d '{"vm":"voicebox","op":"create"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3g.json"; then
  pass "3g /api/beads/op without owner rejected with 403"
else
  fail "3g /api/beads/op without owner" "got HTTP $code: $(cat "$TEST_DIR/res3g.json")"
fi

# 3h: /api/park with unverified owner email header from non-loopback rejected with 403 (fleet-k55s)
code=$(curl -s -o "$TEST_DIR/res3h.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/park" \
  -H "content-type: application/json" -H "x-exedev-email: paul@example.com" \
  -d '{"vm":"voicebox","branch":"fleet/b1","reason":"test"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3h.json"; then
  pass "3h /api/park with unverified owner email rejected with 403 (fleet-k55s)"
else
  fail "3h /api/park with unverified owner email" "got HTTP $code: $(cat "$TEST_DIR/res3h.json")"
fi

# 3i: /api/hold with unverified owner email header from non-loopback rejected with 403 (fleet-k55s)
code=$(curl -s -o "$TEST_DIR/res3i.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/hold" \
  -H "content-type: application/json" -H "x-exedev-email: paul@example.com" \
  -d '{"vm":"voicebox","mode":"full"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3i.json"; then
  pass "3i /api/hold with unverified owner email rejected with 403 (fleet-k55s)"
else
  fail "3i /api/hold with unverified owner email" "got HTTP $code: $(cat "$TEST_DIR/res3i.json")"
fi

# 3j: /api/autopilot with unverified owner email header from non-loopback rejected with 403 (fleet-k55s)
code=$(curl -s -o "$TEST_DIR/res3j.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/autopilot" \
  -H "content-type: application/json" -H "x-exedev-email: paul@example.com" \
  -d '{"vm":"voicebox","on":true}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3j.json"; then
  pass "3j /api/autopilot with unverified owner email rejected with 403 (fleet-k55s)"
else
  fail "3j /api/autopilot with unverified owner email" "got HTTP $code: $(cat "$TEST_DIR/res3j.json")"
fi

# 3k: /api/beads/op with unverified owner email header from non-loopback rejected with 403 (fleet-k55s)
code=$(curl -s -o "$TEST_DIR/res3k.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/beads/op" \
  -H "content-type: application/json" -H "x-exedev-email: paul@example.com" \
  -d '{"vm":"voicebox","op":"create"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3k.json"; then
  pass "3k /api/beads/op with unverified owner email rejected with 403 (fleet-k55s)"
else
  fail "3k /api/beads/op with unverified owner email" "got HTTP $code: $(cat "$TEST_DIR/res3k.json")"
fi

# 3l: /api/park via loopback connection passes owner authorization (not 403)
code=$(curl -s -o "$TEST_DIR/res3l.json" -w "%{http_code}" -X POST "http://127.0.0.1:$DASH_PORT/api/park" \
  -H "content-type: application/json" \
  -d '{"vm":"voicebox","branch":"fleet/b1","reason":"test"}')
if [ "$code" != "403" ]; then
  pass "3l /api/park via loopback passed owner authorization (status $code, not 403)"
else
  fail "3l /api/park via loopback" "unexpected 403: $(cat "$TEST_DIR/res3l.json")"
fi

# 3m: /api/park with unverified token context from non-loopback is rejected with 403 (fleet-k55s review finding)
code=$(curl -s -o "$TEST_DIR/res3m.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$DASH_PORT/api/park" \
  -H "content-type: application/json" -H 'x-exedev-token-ctx: {"fleet_vm":"fleet-manager"}' \
  -d '{"vm":"voicebox","branch":"fleet/b1","reason":"test"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res3m.json"; then
  pass "3m /api/park with unverified token context from non-loopback rejected with 403 (fleet-k55s)"
else
  fail "3m /api/park with unverified token context" "got HTTP $code: $(cat "$TEST_DIR/res3m.json")"
fi

echo "4. VM UI owner authorization (vmui/server.mjs)"

# 4a: /api/lane/msg without owner rejected with 403
code=$(curl -s -o "$TEST_DIR/res4a.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$VMUI_PORT/api/lane/msg" \
  -H "content-type: application/json" -d '{"lane":"coord","text":"hello"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res4a.json"; then
  pass "4a vmui /api/lane/msg without owner rejected with 403"
else
  fail "4a vmui /api/lane/msg without owner" "got HTTP $code: $(cat "$TEST_DIR/res4a.json")"
fi

# 4b: /api/lane/msg with unverified owner email from non-loopback rejected with 403 (fleet-k55s)
code=$(curl -s -o "$TEST_DIR/res4b.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$VMUI_PORT/api/lane/msg" \
  -H "content-type: application/json" -H "x-exedev-email: attacker@evil.com" \
  -d '{"lane":"coord","text":"hello"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res4b.json"; then
  pass "4b vmui /api/lane/msg with unverified owner email rejected with 403 (fleet-k55s)"
else
  fail "4b vmui /api/lane/msg with unverified owner email" "got HTTP $code: $(cat "$TEST_DIR/res4b.json")"
fi

# 4c: /api/lane/msg with unverified token context from non-loopback rejected with 403 (fleet-k55s review finding)
code=$(curl -s -o "$TEST_DIR/res4c.json" -w "%{http_code}" -X POST "http://$NON_LOOPBACK_IP:$VMUI_PORT/api/lane/msg" \
  -H "content-type: application/json" -H 'x-exedev-token-ctx: {"fleet_vm":"fleet-manager"}' \
  -d '{"lane":"coord","text":"hello"}')
if [ "$code" = "403" ] && grep -q '"owner only"' "$TEST_DIR/res4c.json"; then
  pass "4c vmui /api/lane/msg with unverified token context rejected with 403 (fleet-k55s)"
else
  fail "4c vmui /api/lane/msg with unverified token context" "got HTTP $code: $(cat "$TEST_DIR/res4c.json")"
fi

# 4d: /api/lane/msg via loopback connection passes owner authorization (not 403)
code=$(curl -s -o "$TEST_DIR/res4d.json" -w "%{http_code}" -X POST "http://127.0.0.1:$VMUI_PORT/api/lane/msg" \
  -H "content-type: application/json" -d '{"lane":"coord","text":"hello"}')
if [ "$code" != "403" ]; then
  pass "4d vmui /api/lane/msg via loopback passed owner authorization (status $code, not 403)"
else
  fail "4d vmui /api/lane/msg via loopback" "unexpected 403: $(cat "$TEST_DIR/res4d.json")"
fi

echo ""
echo "$passes passed, $fails failed"
[ "$fails" -eq 0 ]
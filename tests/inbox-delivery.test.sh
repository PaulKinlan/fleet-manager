#!/usr/bin/env bash
# inbox-delivery.test.sh — regression suite for inbox message delivery & replay dedup (fleet-u566)
set -euo pipefail

passes=0; fails=0
pass() { echo "  ok   $1"; passes=$((passes+1)); }
fail() { echo "  FAIL $1"; fails=$((fails+1)); }

TEST_DIR=$(mktemp -d /tmp/fleet-inbox-test-XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT

PORT=17789
MOCK_HOME="$TEST_DIR/home"
mkdir -p "$MOCK_HOME/.fleet/lanes" "$MOCK_HOME/.fleet/spool/pending" "$MOCK_HOME/.fleet/spool/delivered" "$MOCK_HOME/fleet/inbox" "$MOCK_HOME/fleet/bin"
touch "$MOCK_HOME/.fleet/lanes/coord.conf"
cp bin/fleet-send "$MOCK_HOME/fleet/bin/fleet-send"
cp fleet.conf "$MOCK_HOME/fleet/fleet.conf"
chmod +x "$MOCK_HOME/fleet/bin/fleet-send"

# Create a mock socket for coord that answers sockSend
SOCK="$MOCK_HOME/.fleet/lanes/coord.sock"
DELIVERED_LOG="$TEST_DIR/delivered_messages.log"
: > "$DELIVERED_LOG"
# Wait for delivery instead of a fixed 0.2 s sleep, which lost the race on a loaded 2-CPU hub (2026-10-15).
settle() { local want=${1:-1}; for _ in $(seq 1 100); do [ "$(wc -l < "$DELIVERED_LOG")" -ge "$want" ] && break; sleep 0.1; done; sleep 0.3; }

node -e '
import net from "node:net";
import { appendFileSync, unlinkSync } from "node:fs";
const sockPath = process.argv[1];
const logPath = process.argv[2];
try { unlinkSync(sockPath); } catch {}
const server = net.createServer((c) => {
  let buf = "";
  c.on("data", (d) => {
    buf += d.toString();
    while (buf.includes("\n")) {
      const line = buf.slice(0, buf.indexOf("\n"));
      buf = buf.slice(buf.indexOf("\n") + 1);
      if (!line) continue;
      try {
        const cmd = JSON.parse(line);
        appendFileSync(logPath, JSON.stringify(cmd) + "\n");
        c.write(JSON.stringify({ ok: true, busy: false }) + "\n");
      } catch (e) {
        c.write(JSON.stringify({ ok: false, error: e.message }) + "\n");
      }
    }
  });
});
server.listen(sockPath, () => {
  console.log("READY");
});
' "$SOCK" "$DELIVERED_LOG" > "$TEST_DIR/mock_sock.out" 2>&1 &
SOCK_PID=$!
trap 'kill -9 "$SOCK_PID" 2>/dev/null || true; rm -rf "$TEST_DIR"' EXIT

# Wait for mock socket server
for i in $(seq 1 30); do
  [ -S "$SOCK" ] && grep -q "READY" "$TEST_DIR/mock_sock.out" 2>/dev/null && break
  sleep 0.1
done

# Start inbox server in TEST_DIR with 1s immediate-dedup window
FLEET_DIGEST_LOCAL_TO="" FLEET_DEDUP_IMMEDIATE_SEC=1 FLEET_INBOX_PORT="$PORT" HOME="$MOCK_HOME" FLEET_VM="test-vm" node inbox/server.mjs > "$TEST_DIR/inbox.log" 2>&1 &
INBOX_PID=$!
trap 'kill -9 "$INBOX_PID" "$SOCK_PID" 2>/dev/null || true; rm -rf "$TEST_DIR"' EXIT

for i in $(seq 1 30); do
  curl -s "http://127.0.0.1:$PORT/pending" >/dev/null 2>&1 && break
  sleep 0.1
done

echo "1. initial message delivery"
RESP1=$(curl -sS -w "\n%{http_code}" -X POST "http://127.0.0.1:$PORT/msg" \
  -H "content-type: application/json" \
  -d '{"to":"coord","from_lane":"test","text":"instruction 1","client_id":"cid-001"}')
CODE1=$(echo "$RESP1" | tail -1)
BODY1=$(echo "$RESP1" | sed '$d')

ID1=$(echo "$BODY1" | jq -r '.id')
[ "$CODE1" = "202" ] && [ -n "$ID1" ] && [ "$ID1" != "null" ] && pass "1a message accepted with HTTP 202 and id" || fail "1a delivery failed: $RESP1"

settle 1
DELIVERED_COUNT1=$(wc -l < "$DELIVERED_LOG")
[ "$DELIVERED_COUNT1" -eq 1 ] && pass "1b message delivered to lane socket" || fail "1b expected 1 delivered, got $DELIVERED_COUNT1"

FIRST_MSG=$(head -1 "$DELIVERED_LOG")
echo "$FIRST_MSG" | jq -e '.message | test("\\[fleet-link [a-f0-9]{8}\\]")' >/dev/null && pass "1c standard fleet-link header formatted" || fail "1c bad format: $FIRST_MSG"

echo "2. transport retry deduplication (same client_id)"
# Immediate identical send with same client_id simulates transport timeout fallback (fleet-u566)
RESP2=$(curl -sS -w "\n%{http_code}" -X POST "http://127.0.0.1:$PORT/msg" \
  -H "content-type: application/json" \
  -d '{"to":"coord","from_lane":"test","text":"instruction 1","client_id":"cid-001"}')
CODE2=$(echo "$RESP2" | tail -1)
BODY2=$(echo "$RESP2" | sed '$d')

IS_DUP=$(echo "$BODY2" | jq -r '.duplicate')
REPEAT_COUNT=$(echo "$BODY2" | jq -r '.repeat_count')
RETRY_COUNT=$(echo "$BODY2" | jq -r '.retry_count')
DELIVERED_RECEIPT=$(echo "$BODY2" | jq -r '.delivered')
[ "$CODE2" = "202" ] && [ "$IS_DUP" = "true" ] && [ "$REPEAT_COUNT" = "1" ] && [ "$RETRY_COUNT" = "2" ] && [ "$DELIVERED_RECEIPT" = "true" ] && pass "2a transport retry recognized as duplicate without incrementing send repeat_count" || fail "2a expected duplicate response: $RESP2"

settle 1
DELIVERED_COUNT2=$(wc -l < "$DELIVERED_LOG")
[ "$DELIVERED_COUNT2" -eq 1 ] && pass "2b transport retry did not enqueue duplicate delivery to lane" || fail "2b expected still 1 delivered, got $DELIVERED_COUNT2"

echo "3. genuine retry delivery with explicit repeat markers (distinct sends)"
# Second transmission with different client_id is delivered with repeat #2 markers
RESP3=$(curl -sS -w "\n%{http_code}" -X POST "http://127.0.0.1:$PORT/msg" \
  -H "content-type: application/json" \
  -d '{"to":"coord","from_lane":"test","text":"instruction 1","client_id":"cid-002"}')
CODE3=$(echo "$RESP3" | tail -1)
BODY3=$(echo "$RESP3" | sed '$d')

ID3=$(echo "$BODY3" | jq -r '.id')
DUP3=$(echo "$BODY3" | jq -r '.duplicate')
REP3=$(echo "$BODY3" | jq -r '.repeat_count')
ORIG3=$(echo "$BODY3" | jq -r '.original_id')

[ "$CODE3" = "202" ] && [ "$DUP3" = "true" ] && [ "$REP3" = "2" ] && [ "$ORIG3" = "$ID1" ] && pass "3a second distinct send returns 202 with repeat #2 and original id reference" || fail "3a bad retry response: $RESP3"

settle 2
DELIVERED_COUNT3=$(wc -l < "$DELIVERED_LOG")
[ "$DELIVERED_COUNT3" -eq 2 ] && pass "3b genuine retry is delivered to the lane rather than silently dropped" || fail "3b expected 2 delivered, got $DELIVERED_COUNT3"

SECOND_MSG=$(tail -1 "$DELIVERED_LOG")
echo "$SECOND_MSG" | jq -e --arg orig "${ID1:0:8}" '.message | test("\\[fleet-link [a-f0-9]{8} repeat #2 \\(original " + $orig + "\\)\\]")' >/dev/null && pass "3c delivered message contains explicit repeat tag and original link id" || fail "3c missing repeat tag: $SECOND_MSG"

echo "$SECOND_MSG" | jq -e --arg orig "${ID1:0:8}" '.message | test("NOTE: This is repeat #2 of earlier message " + $orig)' >/dev/null && pass "3d delivered message contains check-if-already-acted note" || fail "3d missing repeat note: $SECOND_MSG"

# Third distinct send: verifies original_id is preserved and not replaced by second send's ID
RESP4=$(curl -sS -w "\n%{http_code}" -X POST "http://127.0.0.1:$PORT/msg" \
  -H "content-type: application/json" \
  -d '{"to":"coord","from_lane":"test","text":"instruction 1","client_id":"cid-003"}')
CODE4=$(echo "$RESP4" | tail -1)
BODY4=$(echo "$RESP4" | sed '$d')

DUP4=$(echo "$BODY4" | jq -r '.duplicate')
REP4=$(echo "$BODY4" | jq -r '.repeat_count')
ORIG4=$(echo "$BODY4" | jq -r '.original_id')

[ "$CODE4" = "202" ] && [ "$DUP4" = "true" ] && [ "$REP4" = "3" ] && [ "$ORIG4" = "$ID1" ] && pass "3e third distinct send preserves original ID1 reference" || fail "3e original id not preserved: $RESP4"

settle 3
THIRD_MSG=$(tail -1 "$DELIVERED_LOG")
echo "$THIRD_MSG" | jq -e --arg orig "${ID1:0:8}" '.message | test("\\[fleet-link [a-f0-9]{8} repeat #3 \\(original " + $orig + "\\)\\]")' >/dev/null && pass "3f third message references original ID1 in repeat header" || fail "3f missing original in repeat #3: $THIRD_MSG"

# Retry of second distinct send (cid-002): verifies retry_count is cleanly isolated to that send
RESP_RETRY2=$(curl -sS -w "\n%{http_code}" -X POST "http://127.0.0.1:$PORT/msg" \
  -H "content-type: application/json" \
  -d '{"to":"coord","from_lane":"test","text":"instruction 1","client_id":"cid-002"}')
BODY_RETRY2=$(echo "$RESP_RETRY2" | sed '$d')
REP_R2=$(echo "$BODY_RETRY2" | jq -r '.repeat_count')
RETRY_R2=$(echo "$BODY_RETRY2" | jq -r '.retry_count')
[ "$REP_R2" = "2" ] && [ "$RETRY_R2" = "2" ] && pass "3g retry of send #2 reports isolated repeat_count: 2 and retry_count: 2" || fail "3g retry counts not isolated: $BODY_RETRY2"

echo "4. fleet-send command verification"
OUT_FS=$(HOME="$MOCK_HOME" FLEET_INBOX_PORT="$PORT" FLEET_VM="test-vm" bash "$MOCK_HOME/fleet/bin/fleet-send" test-vm coord "fleet send test msg")
echo "$OUT_FS" | jq -e '.delivered == true and .id != null' >/dev/null && pass "4a fleet-send delivers successfully and outputs receipt" || fail "4a fleet-send output invalid: $OUT_FS"

# Re-send via fleet-send: separate send generates new client_id, delivers with repeat marker, exits 0 cleanly
OUT_FS_DUP=$(HOME="$MOCK_HOME" FLEET_INBOX_PORT="$PORT" FLEET_VM="test-vm" bash "$MOCK_HOME/fleet/bin/fleet-send" test-vm coord "fleet send test msg")
echo "$OUT_FS_DUP" | jq -e '.duplicate == true and .repeat_count == 2' >/dev/null && pass "4b fleet-send re-send returns duplicate status and exits 0" || fail "4b duplicate fleet-send failed: $OUT_FS_DUP"

echo
echo "5. staleness is visible in the header (fleet-aese: sent time, delivery delay, queued-behind)"
# A fresh message (case 1) must carry the SENT timestamp and no delay note
echo "$FIRST_MSG" | jq -e '.message | test("sent 2[0-9]{3}-[0-9]{2}-[0-9]{2}T")' >/dev/null \
  && pass "5a header carries the sent timestamp" || fail "5a no sent timestamp: $FIRST_MSG"
echo "$FIRST_MSG" | jq -e '.message | test("after send")' >/dev/null \
  && fail "5b fresh message must not carry a delay note" || pass "5b fresh message has no delay note"

# A message whose 'at' is 2 hours old, delivered now, must SAY how late it is (stable: computed once at delivery)
OLD_AT=$(date -u -d '2 hours ago' +%Y-%m-%dT%H:%M:%S.000Z)
OLD_ID=$(cat /proc/sys/kernel/random/uuid)
cat > "$MOCK_HOME/.fleet/spool/pending/$(date +%s%3N)-${OLD_ID}.json" <<OLDMSG
{"id":"$OLD_ID","at":"$OLD_AT","from_vm":"fleet-manager","from_lane":"coord","to":"coord","text":"the stale instruction"}
OLDMSG
# And a second queued message behind it, so the first must report the queue
Q_ID=$(cat /proc/sys/kernel/random/uuid)
cat > "$MOCK_HOME/.fleet/spool/pending/$(date +%s%3N)-${Q_ID}.json" <<QMSG
{"id":"$Q_ID","at":"$OLD_AT","from_vm":"fleet-manager","from_lane":"coord","to":"coord","text":"queued behind"}
QMSG
BEFORE=$(wc -l < "$DELIVERED_LOG")
# BOUNDED wait for the 15s sweep to deliver both (a poll with a deadline, not a fixed sleep - fleet-8sq0's own lesson)
for i in $(seq 1 60); do [ "$(wc -l < "$DELIVERED_LOG")" -ge $((BEFORE + 2)) ] && break; sleep 0.5; done
STALE_MSG=$(grep "the stale instruction" "$DELIVERED_LOG" | head -1 | jq -r '.message')
grep -q "sent $OLD_AT" <<<"$STALE_MSG" \
  && pass "5c stale header names its exact sent timestamp" || fail "5c sent timestamp missing: $STALE_MSG"
grep -qE "delivered (11[5-9]|12[0-5])m after send" <<<"$STALE_MSG" \
  && pass "5d stale header states the delivery delay (~120m)" || fail "5d delay note missing: $STALE_MSG"
grep -q "1 more message(s) for this lane were queued behind this one" <<<"$STALE_MSG" \
  && pass "5e queued-behind count is visible" || fail "5e queued note missing: $STALE_MSG"
grep -q "newer state may exist" <<<"$STALE_MSG" \
  && pass "5f it says newer state may exist" || fail "5f warning missing: $STALE_MSG"

echo "6. an unknown lane must never be reported as delivered (fleet-a3gy0)"
# The DEAD-DROP path inside deliverOnce moves a message to spool/dead and used to return true, so the
# function logged "dropped" and reported "delivered" at once. This case locks in the reachable half of the
# contract, and its assertion was CORRECTED by measurement: my first version expected 202 with
# delivered:false, and the server is STRICTER - it refuses an unknown lane outright. The assertion follows
# the tool rather than my expectation.
RESP6=$(curl -sS -w "\n%{http_code}" -X POST "http://127.0.0.1:$PORT/msg" \
  -H "content-type: application/json" \
  -d '{"to":"retired-lane","from_lane":"test","text":"to a lane that is gone","client_id":"cid-dead-001"}')
CODE6=$(echo "$RESP6" | tail -1)
BODY6=$(echo "$RESP6" | sed '$d')
[ "$CODE6" != "202" ] \
  && pass "6a a message for an unknown lane is REFUSED, not accepted" \
  || fail "6a expected a non-202 for an unknown lane, got: $RESP6"
if echo "$BODY6" | jq -e '.delivered == true' >/dev/null 2>&1; then
  fail "6b the refusal must never carry delivered:true"
else
  pass "6b and the refusal never carries delivered:true"
fi


echo "7. /status carries the CORE TOOLS field (fleet-4v0z) - RUNTIME, not source"
# The field exists so a VM missing a tool is VISIBLE instead of looking idle: /usr/bin/npm was missing on six of
# eleven VMs for a day because npm is touched only by gates, nightlies and installs. tests/toolchain-set.test.sh
# asserts the SOURCE contains the clean-context probe; THIS asserts the payload the running server publishes,
# which is what the dashboard and the watchdog's missing-core-tools alert actually read. It runs here because
# this suite already starts the real inbox/server.mjs - the assertion goes where the production path runs rather
# than into a fixture that rebuilds it and can therefore fail for different reasons than production would.
STATUS_JSON=$(curl -sS "http://127.0.0.1:$PORT/status" 2>/dev/null)
TOOLS_JSON=$(jq -c '.tools' <<<"$STATUS_JSON" 2>/dev/null)
if [ -n "$TOOLS_JSON" ] && [ "$TOOLS_JSON" != "null" ]; then
  pass "7a /status publishes a tools field (what the watchdog reads to alert on a missing core tool)"
else
  fail "7a /status publishes no tools field, so nothing can report a missing core tool (fleet-4v0z)"
fi
# THE INVARIANT that makes the field usable: ok is exactly "nothing is missing", and every core tool is either
# present with a path or named in the missing list. A field reporting ok:true while listing a missing tool would
# hide the very fault it exists to surface.
if jq -e '((.tools.missing|type)=="array") and ((.tools.detail|type)=="object") and (.tools.ok == ((.tools.missing|length)==0))' <<<"$STATUS_JSON" >/dev/null 2>&1; then
  pass "7b the flag agrees with the list (ok is exactly 'nothing missing')"
else
  fail "7b the tools field is internally inconsistent" "$(echo "$TOOLS_JSON" | head -c 200)"
fi
unspoken=""
for t in node npm npx git bd; do
  jq -e --arg t "$t" '(.tools.detail[$t] != null) or ((.tools.missing|index($t)) != null)' <<<"$STATUS_JSON" >/dev/null 2>&1 \
    || unspoken="$unspoken $t"
done
[ -z "$unspoken" ] && pass "7c every core tool is either present with a path or named as missing" \
  || fail "7c /status says nothing about:${unspoken}" "tools=$(echo "$TOOLS_JSON" | head -c 200)"

echo "inbox delivery: $passes passed, $fails failed"
[ $fails -eq 0 ]

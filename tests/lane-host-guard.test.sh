#!/usr/bin/env bash
# tests/lane-host-guard.test.sh — fleet-aese (P1 half): a second lane-host must REFUSE to steal a live
# instance's control socket.
#
# THE DEFECT (measured on imp-ejdw, 2026-10-11): lane-host did unlinkSync(SOCK) unconditionally, so a
# restart while the first instance still lived stole delivery - and every message already queued inside
# the first instance's pi was orphaned. 13 delivered messages were never read. The guard is
# connect-before-unlink: if anything answers on the socket, a live instance owns the lane and the new
# process exits 3 with the reason, unless FLEET_LANE_TAKEOVER=1 forces it.
#
# Hermetic: HOME is a fixture, `pi` is a stub that holds stdin open, two REAL lane-host.mjs instances
# are launched against it. Cleanup kills everything it started.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
LH="${LH_OVERRIDE:-$HERE/remote/lane-host.mjs}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }

ROOT=$(mktemp -d); trap 'kill -9 "${P0:-0}" "${P1:-0}" "${P2:-0}" "${P3:-0}" 2>/dev/null || true; rm -rf "$ROOT"' EXIT
H="$ROOT/home"; mkdir -p "$H/.fleet/lanes" "$H/bin"

# stub pi: RPC-mode shape - reads stdin forever, writes nothing. lane-host only needs it to exist.
cat > "$H/bin/pi" <<'EOF'
#!/usr/bin/env bash
while IFS= read -r line; do :; done
EOF
chmod +x "$H/bin/pi"

SOCK="$H/.fleet/lanes/guard-test.sock"
LOG="$H/.fleet/lanes/guard-test.events.log"

live_on_sock() {  # bounded probe: does anything answer?
  HOME="$H" node -e '
import net from "node:net";
const c = net.connect(process.argv[1]);
c.setTimeout(1500);
c.on("connect", () => { c.end(); process.exit(0); });
c.on("error", () => process.exit(1));
c.on("timeout", () => { c.destroy(); process.exit(1); });
' "$SOCK"
}

echo "0. a DEAD socket (stale from a crashed instance) must NOT block a restart"
python3 -c "import socket, sys; s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()" "$SOCK"
HOME="$H" PATH="$H/bin:$PATH" node "$LH" guard-test -- > "$ROOT/i0.out" 2>&1 &
P0=$!
for i in $(seq 1 100); do [ -S "$SOCK" ] && live_on_sock && break; sleep 0.05; done
live_on_sock && kill -0 "$P0" 2>/dev/null \
  && ok "0a a stale socket is unlinked and rebound (the normal restart path)" || bad "0a restart blocked by stale socket" "$(cat "$ROOT/i0.out")"
kill -9 "$P0" 2>/dev/null; wait "$P0" 2>/dev/null || true; rm -f "$SOCK"

echo "1. the first instance owns the socket"
HOME="$H" PATH="$H/bin:$PATH" node "$LH" guard-test -- > "$ROOT/i1.out" 2>&1 &
P1=$!
for i in $(seq 1 100); do [ -S "$SOCK" ] && live_on_sock && break; sleep 0.05; done
live_on_sock && ok "1a instance 1 is listening on its control socket" || bad "1a no live socket" "$(cat "$ROOT/i1.out")"
kill -0 "$P1" 2>/dev/null && ok "1b instance 1 is running" || bad "1b instance 1 died" "$(cat "$ROOT/i1.out")"

echo "2. a SECOND instance must refuse the takeover (fleet-aese)"
HOME="$H" PATH="$H/bin:$PATH" node "$LH" guard-test -- > "$ROOT/i2.out" 2>&1 &
P2=$!
RC2=0
for i in $(seq 1 100); do ! kill -0 "$P2" 2>/dev/null && break; sleep 0.05; done
if kill -0 "$P2" 2>/dev/null; then wait "$P2"; RC2=$?; else wait "$P2" 2>/dev/null; RC2=$?; fi
[ "$RC2" = 3 ] && ok "2a the second instance exits 3" || bad "2a second instance rc=$RC2 (want 3)" "$(cat "$ROOT/i2.out")"
grep -q "REFUSING TO START" "$LOG" && ok "2b the refusal is in the event log, loudly" || bad "2b no refusal logged" "$(tail -3 "$LOG")"
grep -q "queued" "$LOG" && ok "2c it says WHY: the old queue would be orphaned" || bad "2c rationale missing" "$(tail -3 "$LOG")"
grep -q "FLEET_LANE_TAKEOVER" "$LOG" && ok "2d it names the escape hatch" || bad "2d no escape hatch named" "$(tail -3 "$LOG")"
kill -0 "$P1" 2>/dev/null && ok "2e the FIRST instance still owns the socket (nothing stolen)" || bad "2e instance 1 was killed by the attempt" ""

echo "3. the forced takeover still works when the operator insists"
HOME="$H" PATH="$H/bin:$PATH" FLEET_LANE_TAKEOVER=1 node "$LH" guard-test -- > "$ROOT/i3.out" 2>&1 &
P3=$!
for i in $(seq 1 100); do [ -S "$SOCK" ] && kill -0 "$P3" 2>/dev/null && live_on_sock && break; sleep 0.05; done
kill -0 "$P3" 2>/dev/null && live_on_sock && ok "3a FLEET_LANE_TAKEOVER=1 starts and binds" || bad "3a forced takeover failed" "$(cat "$ROOT/i3.out")"
kill -9 "$P3" 2>/dev/null; wait "$P3" 2>/dev/null || true
ok "3b cleanup" ""

if [ "$FAIL" -gt 0 ]; then echo "Failed tests: $FAIL"; fi
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

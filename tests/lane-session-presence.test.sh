#!/usr/bin/env bash
# fleet-74z1e: the sdk host serves EVERY lane from ONE process, so a lane's state file publishes the SAME
# pid for all of them. Liveness for an sdk lane therefore cannot be read from a pid: `running` and
# `pi_alive` both derive from that one host, and `running && pi_alive === false` is a contradiction that
# can never fire (the dead-lane rule was unreachable). The independent fact is SESSION PRESENCE: does the
# LIVE host hold a session for THIS lane. This suite drives the real inbox/status.mjs against a fixture
# HOME and a fake host control socket, and pins all four answers: present, absent, unknown (host cannot be
# asked), and the non-sdk fallback. No real lane, socket, bd database or VM is touched.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
ROOT=$(mktemp -d); export HOME="$ROOT/home"
mkdir -p "$HOME/.fleet/lanes" "$HOME/fleet/bin"
echo sdk > "$HOME/.fleet/lane-mode"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }

HOST_PID=""; SOCK_PID=""; INBOX_PID=""
cleanup() { for p in "$SOCK_PID" "$INBOX_PID" "$HOST_PID"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done; rm -rf "$ROOT"; }
trap cleanup EXIT

# A live process stands in for the shared host: its pid is what the lane's state file names.
sleep 300 & HOST_PID=$!

mkconf() { printf 'ROLE=%s\nMODEL=deepseek/deepseek-flash\n' "$1" > "$HOME/.fleet/lanes/$2.conf"; }
mkstate() { jq -nc --arg l "$1" --arg h "$2" --argjson p "$3" \
  '{lane:$l,pid:$p,host_pid:$p,host:$h,busy:false,since:"2026-10-14T00:00:00Z"}' > "$HOME/.fleet/lanes/$1.state.json"; }

# fake host control socket: answers {"cmd":"list"} with the lanes it HOLDS SESSIONS FOR, then closes
# exactly the way sdk-host/host.mjs does (one JSON line, c.end on the host side).
start_host_socket() {
  [ -n "$SOCK_PID" ] && kill "$SOCK_PID" 2>/dev/null
  node -e '
const net = require("node:net"), fs = require("node:fs");
const [sock, ...lanes] = process.argv.slice(1);
try { fs.unlinkSync(sock); } catch {}
net.createServer((c) => {
  let b = "";
  c.on("data", (d) => {
    b += d; const i = b.indexOf("\n"); if (i < 0) return;
    let cmd = {}; try { cmd = JSON.parse(b.slice(0, i)); } catch {}
    const out = cmd.cmd === "list" ? lanes.map((lane) => ({ lane, busy: false })) : [];
    c.end(JSON.stringify({ ok: true, out }) + "\n");
  });
  c.on("error", () => {});
}).listen(sock);
' "$HOME/.fleet/sdk-host.sock" "$@" &
  SOCK_PID=$!
  for _ in $(seq 1 100); do [ -S "$HOME/.fleet/sdk-host.sock" ] && break; sleep 0.02; done
}

# the real status() for this VM, as the inbox serves it to the watchdog
lane_json() {
  node --input-type=module -e "
import { status } from 'file://$HERE/inbox/status.mjs';
const s = await status({ vm: 'test-hub' });
console.log(JSON.stringify(s.lanes));
" 2>/dev/null
}
field() { jq -r --arg l "$1" --arg f "$2" '.[] | select(.lane==$l) | if has($f) then .[$f] else "MISSING" end' <<<"$3"; }

# --- fixture
mkconf implementer sdk-a;  mkstate sdk-a sdk "$HOST_PID"      # sdk lane, no session held (the defect)
mkconf implementer sdk-b;  mkstate sdk-b sdk "$HOST_PID"      # sdk lane WITH a session (control)
mkconf implementer legacy; mkstate legacy "" "$HOST_PID"      # per-lane host process, alive (fallback)
mkconf implementer dead;                                          # no state file at all

echo "1. an sdk lane's session presence comes from the live host, not from the shared pid"
start_host_socket sdk-b
out=$(lane_json)
[ "$(field sdk-a session "$out")" = "false" ] && ok "1a sdk lane the host does NOT hold a session for reads session:false" \
  || bad "1a expected session:false for sdk-a, got $(field sdk-a session "$out")"
[ "$(field sdk-a running "$out")" = "true" ] && ok "1b its host is still alive, so running stays true (unchanged meaning)" \
  || bad "1b expected running:true for sdk-a, got $(field sdk-a running "$out")"
[ "$(field sdk-a pi_alive "$out")" = "true" ] && ok "1c pi_alive still describes the host process, not the lane's session" \
  || bad "1c expected pi_alive:true for sdk-a, got $(field sdk-a pi_alive "$out")"

echo "2. the control: a lane the host DOES hold a session for reads session:true"
[ "$(field sdk-b session "$out")" = "true" ] && ok "2a sdk lane with a live session reads session:true" \
  || bad "2a expected session:true for sdk-b, got $(field sdk-b session "$out")"

echo "3. an unanswerable host is UNKNOWN, never a defect"
kill "$SOCK_PID" 2>/dev/null; SOCK_PID=""; rm -f "$HOME/.fleet/sdk-host.sock"
out=$(lane_json)
if [ "$(field sdk-a session "$out")" = "null" ]; then ok "3a no host socket -> session is null (unknown), not false"; else bad "3a expected null session when the host cannot be asked, got $(field sdk-a session "$out")"; fi

echo "4. non-sdk lanes keep the per-lane process fallback"
out=$(lane_json)
[ "$(field legacy session "$out")" = "true" ] && ok "4a legacy lane with a live per-lane pid reads session:true" \
  || bad "4a expected session:true for legacy, got $(field legacy session "$out")"
[ "$(field dead session "$out")" = "false" ] && ok "4b lane with no live host process reads session:false" \
  || bad "4b expected session:false for dead, got $(field dead session "$out")"

echo "5. END TO END: the real status() output drives the real watchdog into recovery (fleet-74z1e)"
# The acceptance test for a check that could never fire is not a field assertion: it is the case where the
# OLD consumer misses a dead lane and the NEW one acts. So the lane is driven through the actual pipeline -
# real status.mjs served as /status, the real watchdog consuming it, and the recovery request it then sends.
start_host_socket sdk-b
mkdir -p "$HOME/.fleet/watchdog" "$HOME/fleet/bin" "$HOME/.fleet"
printf 'on\n' > "$HOME/.fleet/autopilot"
printf '{"at":"%s","files":1,"stale":0}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$HOME/.fleet/tooling.json"
printf 'ROLE=implementer\nMODEL=deepseek/deepseek-flash\n' > "$HOME/.fleet/lanes/sdk-a.conf"
rm -f "$HOME/.fleet/lanes/legacy.conf" "$HOME/.fleet/lanes/dead.conf" "$HOME/.fleet/lanes/legacy.state.json"
RECV="$HOME/inbox-received.log"; : > "$RECV"
PORT_FILE="$HOME/inbox-port"
# The server script is written with a QUOTED heredoc and takes the repo root as an argument, so nothing in
# the JS is expanded or word-split by the shell (a stray quote here silently truncates the program).
cat > "$ROOT/inbox-server.mjs" <<'SERVER'
import http from "node:http";
import { appendFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const [repo, portFile, recv] = process.argv.slice(2);
const { status } = await import(pathToFileURL(`${repo}/inbox/status.mjs`).href);
const server = http.createServer((req, res) => {
  let body = "";
  req.on("data", (d) => (body += d));
  req.on("end", async () => {
    appendFileSync(recv, JSON.stringify({ path: req.url, body }) + "\n");
    res.writeHead(200, { "content-type": "application/json" });
    res.end(req.url === "/status" ? JSON.stringify(await status({ vm: "test-hub" })) : "{}");
  });
});
server.listen(0, "127.0.0.1", () => writeFileSync(portFile, String(server.address().port)));
SERVER
node "$ROOT/inbox-server.mjs" "$HERE" "$PORT_FILE" "$RECV" &
INBOX_PID=$!
for _ in $(seq 1 100); do [ -f "$PORT_FILE" ] && break; sleep 0.02; done
PORT=$(cat "$PORT_FILE")
cat > "$HOME/fleet/fleet.conf" <<EOF
FLEET_HUB=test-hub
FLEET_INBOX_PORT=$PORT
FLEET_ALERT_EMAIL=test@example.com
EOF
printf '#!/usr/bin/env bash\ncase "$1" in vms) exit 0;; api) echo "{}";; sh) exit 0;; esac\nexit 0\n' > "$HOME/fleet/bin/fleet"
chmod +x "$HOME/fleet/bin/fleet"

HOME="$HOME" timeout -k 10 90 node "$HERE/watchdog/watchdog.mjs" >/tmp/74z1e-e2e-wd.log 2>&1; wd_rc=$?
[ "$wd_rc" = 0 ] && ok "5a the real watchdog sweep completes over the real status payload" || bad "5a watchdog rc=$wd_rc: $(tail -3 /tmp/74z1e-e2e-wd.log)"
act=$(jq -r '.actions[] | select(.what | test("fresh session for hung lane sdk-a.*no live session")) | .what' "$HOME/.fleet/watchdog/latest.json" 2>/dev/null)
[ -n "$act" ] && ok "5b a lane whose host is alive with NO session is detected and refreshed" \
  || bad "5b sessionless lane not detected end to end: actions=$(jq -c '.actions' "$HOME/.fleet/watchdog/latest.json" 2>/dev/null)"
hit=$(jq -r 'select(.path=="/lanes") | .body' "$RECV" 2>/dev/null | jq -r 'select(.lane=="sdk-a" and .action=="fresh") | .action' | head -1)
[ "$hit" = "fresh" ] && ok "5c the recovery request it sent is the lane's fresh (not a blind start)" \
  || bad "5c no fresh request for sdk-a was delivered: $(jq -c 'select(.path=="/lanes")|.body' "$RECV" 2>/dev/null | head -3)"
other=$(jq -r 'select(.path=="/lanes") | .body' "$RECV" 2>/dev/null | jq -r 'select(.lane=="sdk-b") | .action' | head -1)
[ -z "$other" ] && ok "5d the lane the host DOES hold a session for is left alone (control)" \
  || bad "5d healthy lane was acted on: $other"

echo "6. the same payload with the old consumer limb is silent (the check buys nothing without the fix)"
# The mutant is the OLD comparison. The point of the bead is that the instrument could not fire, so this
# asserts the negative directly: with the session limb removed the identical end-to-end run detects NOTHING.
sed 's/const deadPi = l.running \&\& (l.session === false || l.pi_alive === false);/const deadPi = l.running \&\& l.pi_alive === false;/' \
  "$HERE/watchdog/watchdog.mjs" > "$ROOT/watchdog-old.mjs"
rm -f "$HOME/.fleet/watchdog/latest.json" "$HOME/.fleet/watchdog/state.json"; : > "$RECV"
HOME="$HOME" timeout -k 10 90 node "$ROOT/watchdog-old.mjs" >/dev/null 2>&1
old_act=$(jq -r '.actions[] | select(.what | test("sdk-a")) | .what' "$HOME/.fleet/watchdog/latest.json" 2>/dev/null)
[ -z "$old_act" ] && ok "6a the OLD limb detects nothing for the same sessionless lane (the defect)" \
  || bad "6a old limb unexpectedly detected: $old_act"
[ -s "$RECV" ] || ok "6b and it sends no recovery request at all"

printf 'lane session presence: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

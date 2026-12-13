#!/usr/bin/env bash
# tests/runner-host.test.sh — Hermetic tests for remote/runner-host.mjs (Fleet v2 Phase 2B).
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d /tmp/runner-host-XXXXXX)
trap 'kill "${HOST_PID:-}" 2>/dev/null || true; rm -rf "$TMP"' EXIT

mkdir -p "$TMP/home/.fleet/lanes" "$TMP/bin" "$TMP/work"

# Stub `codex` binary that emits structured JSONL events and exits 0
cat > "$TMP/bin/codex" <<'EOF'
#!/usr/bin/env bash
printf '{"type":"tool_use","name":"bash","input":"echo hi"}\n'
printf '{"type":"message","text":"Implemented slice cleanly"}\n'
printf '{"type":"usage","input_tokens":1200,"output_tokens":340,"cost_usd":0.015}\n'
exit 0
EOF
chmod +x "$TMP/bin/codex"

echo "# Test System Prompt" > "$TMP/home/.fleet/lanes/gh-42.prompt.md"

HOME="$TMP/home" \
PATH="$TMP/bin:$PATH" \
FLEET_LANE_CWD="$TMP/work" \
FLEET_MODEL="openai/gpt-5.4" \
LANE_MSG="Implement vertical slice #42" \
node "$REPO/remote/runner-host.mjs" gh-42 codex-cli &
HOST_PID=$!

SOCK="$TMP/home/.fleet/lanes/gh-42.sock"
TURNS="$TMP/home/.fleet/lanes/gh-42.turns.jsonl"
STATE="$TMP/home/.fleet/lanes/gh-42.state.json"
EVENTS="$TMP/home/.fleet/lanes/gh-42.events.log"

# Wait for socket and first turn completion (up to 10s)
for _ in $(seq 1 100); do
  [ -S "$SOCK" ] && [ -s "$TURNS" ] && break
  sleep 0.1
done

[ -S "$SOCK" ] || { echo "FAIL: lane socket not created at $SOCK"; exit 1; }
[ -s "$STATE" ] || { echo "FAIL: state.json not written"; exit 1; }
[ -s "$TURNS" ] || { echo "FAIL: turns.jsonl not written"; exit 1; }
[ -s "$EVENTS" ] || { echo "FAIL: events.log not written"; exit 1; }

# Verify socket JSON-line protocol: state, steer, abort
node - "$SOCK" "$STATE" "$TURNS" "$EVENTS" <<'NODE'
import net from "node:net";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const [sockPath, statePath, turnsPath, eventsPath] = process.argv.slice(2);

function sendCmd(obj) {
  return new Promise((resolve, reject) => {
    const c = net.createConnection(sockPath);
    let buf = "";
    const t = setTimeout(() => { c.destroy(); reject(new Error("socket timeout")); }, 5000);
    c.on("connect", () => c.write(JSON.stringify(obj) + "\n"));
    c.on("data", (d) => {
      buf += d.toString("utf8");
      if (buf.includes("\n")) {
        clearTimeout(t);
        c.destroy();
        resolve(JSON.parse(buf.split("\n")[0]));
      }
    });
    c.on("error", (e) => { clearTimeout(t); reject(e); });
  });
}

// 1. State file and initial turn record
const stFile = JSON.parse(readFileSync(statePath, "utf8"));
assert.equal(stFile.lane, "gh-42");
assert.equal(stFile.runner, "codex-cli");
assert.equal(stFile.host, "runner:codex-cli");
assert.equal(stFile.turns, 1);

const turn1 = JSON.parse(readFileSync(turnsPath, "utf8").trim().split("\n")[0]);
assert.equal(turn1.runner, "codex-cli");
assert.equal(turn1.ok, true);
assert.equal(turn1.exit_code, 0);

const events = readFileSync(eventsPath, "utf8");
assert.match(events, /started on runner-host \(codex-cli/);
assert.match(events, /turn 1 finished/);

// 2. Socket state query
const stReply = await sendCmd({ type: "state" });
assert.equal(stReply.ok, true);
assert.equal(stReply.state.lane, "gh-42");
assert.equal(stReply.state.runner, "codex-cli");

// 3. Socket steer triggers turn 2
const steerReply = await sendCmd({ type: "steer", message: "Add integration test" });
assert.equal(steerReply.ok, true);

// Wait for turn 2 to appear in turns.jsonl
for (let i = 0; i < 50; i++) {
  const lines = readFileSync(turnsPath, "utf8").trim().split("\n");
  if (lines.length >= 2) break;
  await new Promise((r) => setTimeout(r, 100));
}
const lines = readFileSync(turnsPath, "utf8").trim().split("\n");
assert.ok(lines.length >= 2, "expected second turn after steer");

// 4. Socket abort succeeds cleanly
const abortReply = await sendCmd({ type: "abort" });
assert.equal(abortReply.ok, true);

// 5. Unknown command returns ok: false
const badReply = await sendCmd({ type: "bogus" });
assert.equal(badReply.ok, false);

console.log("PASS: runner-host multi-harness socket/state/turns/events contract");
NODE

kill "$HOST_PID" 2>/dev/null || true
wait "$HOST_PID" 2>/dev/null || true
echo "runner-host.test.sh: ALL PASS"

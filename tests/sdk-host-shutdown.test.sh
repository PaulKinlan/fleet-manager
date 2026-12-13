#!/usr/bin/env bash
# The SDK lane host must tell extensions the session is ending BEFORE it invalidates their context.
#
# WHY (2026-10-11): Paul reported the Telegram relay "completely broken... no interactivity notices".
# The relay extension holds a WebSocket and a typing keep-alive. This host called session.dispose()
# directly, which marks every extension ctx stale but does NOT emit `session_shutdown` (only the SDK's
# own AgentSessionRuntime does). So after any lane restart the relay kept running against a dead ctx:
# 165 uncaughtExceptions in ~/.fleet/sdk-host.log, and the relay silently lost its interactivity.
# The extension already has a session_shutdown handler that requeues in-flight messages and stops the
# socket; it simply was never called.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HOST="$HERE/sdk-host/host.mjs"
fails=0
pass() { printf '  ok   %s\n' "$1"; }
fail() { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); }

[ -f "$HOST" ] || { echo "no $HOST"; exit 1; }
node --check "$HOST" 2>/dev/null && pass "host parses" || fail "host does not parse"

# BEHAVIOURAL, not a source grep (fleet-3qjo). The previous version grepped host.mjs for a call
# shape, so it passed 4/4 against the OLD host whose private import throws ERR_PACKAGE_PATH_NOT_EXPORTED -
# a grep cannot show that any handler ran. This extracts the real `stop()` method from host.mjs and
# INVOKES it against a mock ExtensionRunner, asserting the observable contract:
#   runner.emit({type:"session_shutdown"}) is called, and it is called BEFORE this.session.dispose().
cat > "$HERE/tests/.shutdown-harness.mjs" <<'HARNESS'
import { readFileSync } from "node:fs";
const HOST = process.argv[2];
const src = readFileSync(HOST, "utf8");
// Pull the class body's `async stop(why) { ... }` method out by brace matching.
const i = src.indexOf("async stop(why)");
if (i < 0) { console.error("NO_STOP_METHOD"); process.exit(3); }
let depth = 0, j = src.indexOf("{", i), end = -1;
for (let k = j; k < src.length; k++) {
  if (src[k] === "{") depth++;
  else if (src[k] === "}") { depth--; if (depth === 0) { end = k; break; } }
}
if (end < 0) { console.error("UNBALANCED"); process.exit(3); }
const body = src.slice(j + 1, end);
const order = [];
const runner = {
  hasHandlers: (t) => { order.push("hasHandlers:" + t); return true; },
  emit: async (ev) => { order.push("emit:" + ev.type); },
};
const session = { extensionRunner: runner, dispose: () => { order.push("dispose"); } };
const ctx = { session, state: { busy: true, host_pid: 1, pid: 1 }, log: () => {}, save: () => {} };
const stop = new Function("return (async function(why){" + body + "})");
const fn = stop.call(ctx);
await fn.call(ctx, "test");
const emitted = order.some((o) => o === "emit:session_shutdown");
const ei = order.indexOf("emit:session_shutdown"), di = order.indexOf("dispose");
if (!emitted) { console.error("NO_EMIT:" + JSON.stringify(order)); process.exit(4); }
if (di >= 0 && ei > di) { console.error("DISPOSE_FIRST:" + JSON.stringify(order)); process.exit(5); }
console.log("OK:" + JSON.stringify(order));
HARNESS
if node "$HERE/tests/.shutdown-harness.mjs" "$HOST" >/tmp/shutdown-calls.txt 2>&1; then
  pass "stop() emits session_shutdown before dispose, observed by INVOKING stop() ($(cat /tmp/shutdown-calls.txt))"
else
  fail "stop() does not emit session_shutdown before dispose ($(cat /tmp/shutdown-calls.txt))"
fi
rm -f "$HERE/tests/.shutdown-harness.mjs"

# A stopped lane must still record itself as stopped.
grep -q 'state.busy = false' "$HOST" && pass "stop still completes (state cleared)" || fail "stop does not clear state"

# fleet-2p0x: uncaughtException must exit non-zero (exit 1), never status=0/SUCCESS.
# BEHAVIOURAL: execute host.mjs in a child process where an import fails (missing @earendil-works/pi-coding-agent,
# reproducing fleet-tozj) and assert:
# 1. The child process exits non-zero (exit 1).
# 2. ~/.fleet/sdk-host.log records the uncaughtException and error stack.
SANDBOX=$(mktemp -d /tmp/sdk-host-fault.XXXXXX)
cleanup_sandbox() { rm -rf "$SANDBOX"; }
trap cleanup_sandbox EXIT

mkdir -p "$SANDBOX/sdk-host" "$SANDBOX/.fleet"
cp "$HOST" "$SANDBOX/sdk-host/host.mjs"
ln -s "$HERE/remote" "$SANDBOX/remote"

fault_rc=0
fault_out=$(
  HOME="$SANDBOX" node "$SANDBOX/sdk-host/host.mjs" 2>&1
) || fault_rc=$?

[ "$fault_rc" -eq 1 ] && pass "uncaughtException exits non-zero (rc=1, not status 0)" || fail "uncaughtException exited $fault_rc (expected 1)"

if [ -f "$SANDBOX/.fleet/sdk-host.log" ] && grep -q "uncaughtException Error.*pi-coding-agent" "$SANDBOX/.fleet/sdk-host.log"; then
  pass "uncaughtException error stack recorded in sdk-host.log"
else
  fail "uncaughtException not recorded in sdk-host.log"
fi

echo "sdk-host lifecycle: $((5-fails))/5"
[ $fails -eq 0 ]

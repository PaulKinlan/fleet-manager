#!/usr/bin/env bash
# tests/failover-preflight.test.sh — regression tests for failover candidate preflight against registered models (fleet-g505)
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SDK_HOST="$HERE/sdk-host/host.mjs"
LANE_HOST="$HERE/remote/lane-host.mjs"
STATUS_MJS="$HERE/inbox/status.mjs"

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf "  ok %02d - %s\n" "$PASS" "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf "  NOT OK - %s\n" "$1"; echo "    line: ${BASH_LINENO[0]}"; }
has()  { [[ "$1" == *"$2"* ]] && ok "$3" || { bad "$3"; echo "    expected to find: '$2'"; echo "    got: '$1'"; }; }
nhas() { [[ "$1" != *"$2"* ]] && ok "$3" || { bad "$3"; echo "    expected NOT to find: '$2'"; echo "    got: '$1'"; }; }

echo "1..12"

# 1. Syntax checks
node --check "$SDK_HOST" && ok "1a sdk-host/host.mjs syntax is valid" || bad "1a syntax check failed"
node --check "$LANE_HOST" && ok "1b remote/lane-host.mjs syntax is valid" || bad "1b syntax check failed"
node --check "$STATUS_MJS" && ok "1c inbox/status.mjs syntax is valid" || bad "1c syntax check failed"

# 2. Structural checks in sdk-host/host.mjs
if grep -q 'failover candidate.*not registered in runtime; checking next' "$SDK_HOST"; then
  ok "2a sdk-host searches rotation when candidate is not registered in runtime"
else
  bad "2a missing search loop in sdk-host failover"
fi

if grep -q 'state\.stuck = `failover failed: no registered model available' "$SDK_HOST"; then
  ok "2b sdk-host marks state.stuck when no registered candidate is available"
else
  bad "2b missing state.stuck marking on failover failure in sdk-host"
fi

if grep -q 'FLEET_INBOX_PORT' "$SDK_HOST" && grep -q 'http://localhost:\${port}/msg' "$SDK_HOST"; then
  ok "2c sdk-host alerts coord via inbox POST when failover fails"
else
  bad "2c missing coord alert dispatch in sdk-host failover"
fi

# 3. Structural checks in remote/lane-host.mjs and inbox/status.mjs
if grep -q 'failover candidate.*not in model-windows.json; checking next' "$LANE_HOST"; then
  ok "3a lane-host searches rotation when candidate is not in model-windows.json"
else
  bad "3a missing search loop in lane-host failover"
fi

if grep -q 'state\.stuck = `failover failed: no registered model available' "$LANE_HOST"; then
  ok "3b lane-host marks state.stuck when failover has no registered model"
else
  bad "3b missing state.stuck marking on failover failure in lane-host"
fi

if grep -Fq 'stuck = hs?.stuck || null' "$STATUS_MJS"; then
  ok "3c inbox/status.mjs propagates hs.stuck to published lane status"
else
  bad "3c missing hs.stuck propagation in inbox/status.mjs"
fi

# 4. Production-path test of lane-host failover implementation
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
MOCK_HOME="$TEST_DIR/home"
mkdir -p "$MOCK_HOME/.fleet/lanes" "$MOCK_HOME/fleet/remote" "$MOCK_HOME/bin"

# Extract failover function directly from remote/lane-host.mjs
FAILOVER_SRC=$(awk '/^function failover\(errMsg\) \{/{f=1} f{print} /^}$/{if(f){exit}}' "$LANE_HOST")
if [ -z "$FAILOVER_SRC" ]; then
  echo "FIXTURE ERROR: failed to extract failover from $LANE_HOST" >&2
  exit 1
fi

# Mock curl in PATH to capture inbox POST without event-loop deadlock
cat > "$MOCK_HOME/bin/curl" << 'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
  if [ "$1" = "--data-binary" ] || [ "$1" = "-d" ] || [ "$1" = "--data" ]; then
    echo "$2" > "${HOME:-/tmp}/curl.payload"
    shift 2
  else
    shift
  fi
done
exit 0
EOF
chmod +x "$MOCK_HOME/bin/curl"

cat > "$TEST_DIR/run-production-failover.mjs" << EOF
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";
import assert from "node:assert";
// fleet-2y1x: the extracted failover() calls cooldownUntil() (quota horizons); the harness must import it
// from the same tree it extracted the function from, or the run dies with ReferenceError.
import { cooldownUntil } from '$HERE/remote/quota-horizon.mjs';

process.env.FLEET_INBOX_PORT = "7777";
process.env.PATH = \`\${join(homedir(), "bin")}:\${process.env.PATH}\`;

const LD = join(homedir(), ".fleet", "lanes");
const CD = join(homedir(), ".fleet", "model-cooldown.json");
const lane = "rev-test";
let curModel = "qwen-token-plan-individual/qwen3.8-max";
let lastSwitch = 0;
const state = {};
const sent = [];
const logs = [];

function log(s) { logs.push(s); }
function short(s, n) { return String(s).slice(0, n); }
function send(obj) { sent.push(obj); }
function writePointer(ld, l, m, lg) {}
function saveState() {}
function queue(m) {}

// Stub pi-config.sh and mock pick-model.sh
writeFileSync(join(homedir(), "fleet", "remote", "pi-config.sh"), "#!/usr/bin/env bash\nexit 0\n", { mode: 0o755 });
writeFileSync(join(homedir(), "fleet", "remote", "pick-model.sh"), \`#!/usr/bin/env bash
if [ "\\\$3" = "--next" ]; then
  case "\\\$4" in
    qwen-token-plan-individual/qwen3.8-max) echo "pi-claude-code-provider/sonnet";;
    pi-claude-code-provider/sonnet) echo "antigravity/gemini-3.8-flash";;
    *) echo "qwen-token-plan-individual/qwen3.8-max";;
  esac
fi
\`, { mode: 0o755 });

// Injected production function extracted from remote/lane-host.mjs:
$FAILOVER_SRC

function getCapturedAlert() {
  const p = join(homedir(), "curl.payload");
  if (!existsSync(p)) return null;
  try { return JSON.parse(readFileSync(p, "utf8")); } catch { return null; }
}

// Case 1 (Finding P1): model-windows.json is absent -> MUST NOT treat absent cache as registered!
// Must fail loudly, alert coord, mark state.stuck, and send abort!
curModel = "qwen-token-plan-individual/qwen3.8-max";
lastSwitch = 0;
sent.length = 0;
failover("token quota exceeded");

assert(state.stuck && state.stuck.includes("no registered model available"), "Must mark state.stuck when cache is absent");
const alert1 = getCapturedAlert();
assert(alert1 !== null && alert1.to === "coord", "Must POST alert to coord");
assert(alert1.text.includes("no registered candidate is available in rotation"), "Alert text must explain failure");
assert(sent.some(s => s.type === "abort"), "Must send abort when cache is absent");

// Case 1b: model-windows.json is explicitly an empty object {}
writeFileSync(join(homedir(), ".fleet", "model-windows.json"), "{}");
curModel = "qwen-token-plan-individual/qwen3.8-max";
lastSwitch = 0;
state.stuck = null;
sent.length = 0;
failover("token quota exceeded");

assert(state.stuck && state.stuck.includes("no registered model available"), "Must mark state.stuck when cache is empty {}");
assert(sent.some(s => s.type === "abort"), "Must send abort when cache is empty {}");

// Case 2: model-windows.json is populated with ONLY antigravity/gemini-3.8-flash (sonnet is unregistered)
// Must skip sonnet and fail over to gemini-3.8-flash!
writeFileSync(join(homedir(), ".fleet", "model-windows.json"), JSON.stringify({
  "antigravity/gemini-3.8-flash": 1000000
}));

curModel = "qwen-token-plan-individual/qwen3.8-max";
lastSwitch = 0;
state.stuck = null;
sent.length = 0;
failover("token quota exceeded");

assert.strictEqual(curModel, "antigravity/gemini-3.8-flash", "Must skip unregistered sonnet and switch to registered gemini");
assert(sent.some(s => s.type === "set_model" && s.provider === "antigravity" && s.modelId === "gemini-3.8-flash"), "Must send set_model for gemini");
assert(logs.some(l => l.includes("pi-claude-code-provider/sonnet not in model-windows.json")), "Must log that sonnet was skipped");

console.log("PRODUCTION_FAILOVER_TESTS_PASSED");
EOF

p_out=$(HOME="$MOCK_HOME" node "$TEST_DIR/run-production-failover.mjs" 2>&1)
if grep -q "PRODUCTION_FAILOVER_TESTS_PASSED" <<<"$p_out"; then
  ok "4a production lane-host failover rejects absent/empty cache and fails closed"
  ok "4b production lane-host failover skips unregistered candidate and switches to registered model"
else
  bad "4 production failover test failed"
  echo "    got: $p_out"
fi

# 5. Test status propagation of hs.stuck
mkdir -p "$MOCK_HOME/.fleet/lanes"
cat > "$MOCK_HOME/.fleet/lanes/imp-x.conf" << 'EOF'
ROLE=implementer
MODEL=deepseek/deepseek-flash
EOF
cat > "$MOCK_HOME/.fleet/lanes/imp-x.state.json" << EOF
{"lane":"imp-x","host_pid":$$, "host":"sdk","stuck":"failover failed: no registered model available (quota exceeded)"}
EOF

status_out=$(HOME="$MOCK_HOME" node -e "
import { status } from '$STATUS_MJS';
const s = await status({ vm: 'test-vm' });
const lx = s.lanes.find(l => l.lane === 'imp-x');
if (lx && lx.stuck === 'failover failed: no registered model available (quota exceeded)') {
  console.log('STATUS_STUCK_PROPAGATED');
} else {
  console.log('STATUS_STUCK_FAILED', JSON.stringify(lx));
}
" 2>&1 || echo "ERROR: $?")

if grep -q "STATUS_STUCK_PROPAGATED" <<<"$status_out"; then
  ok "5a inbox/status.mjs surfaces hs.stuck in lane status output"
else
  bad "5a status failed to propagate stuck"
  echo "    got: $status_out"
fi

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

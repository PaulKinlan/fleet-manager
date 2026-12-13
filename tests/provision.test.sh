#!/usr/bin/env bash
# tests/provision.test.sh — regression tests for remote/provision.sh:
# 1. Journal pre-push hook: conditional on not being the hub (fleet-xbm7).
#    - Allows push on the hub (FLEET_VM=fleet-manager or hostname=fleet-manager)
#    - Refuses push on project VMs (FLEET_VM=voicebox or hostname=voicebox)
# 2. Autopilot-off path: calls say without error (fleet-tpy3).
# 3. bd version: filters false-alarm multiple-bd warning for deliberate shim (fleet-tpy3).
#
# Supports PROVISION_OVERRIDE.
#
# Self-contained: fake HOME, throwaway git repos, no network, no root.
#
#   bash tests/provision.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
PROVISION="${PROVISION_OVERRIDE:-$HERE/remote/provision.sh}"

PASS=0; FAIL=0
FAILED_TESTS=()
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
unset FLEET_REPO_DIR
export HOME="$ROOT/home"
mkdir -p "$HOME/.fleet" "$HOME/bin" "$HOME/journal/.git/hooks"

# 1. Journal pre-push hook conditionality (fleet-xbm7)
echo "1. journal pre-push hook permits hub and refuses project VMs (fleet-xbm7)"

# Extract and run the hook generation block directly from PROVISION (P2: test against actual script source)
FLEET_HUB="fleet-manager"
sed -n '/cat > "\$HOME\/journal\/\.git\/hooks\/pre-push"/,/^HOOK$/p' "$PROVISION" | FLEET_HUB="$FLEET_HUB" bash
chmod +x "$HOME/journal/.git/hooks/pre-push"

HOOK_BIN="$HOME/journal/.git/hooks/pre-push"

# 1a: On hub with FLEET_VM=fleet-manager
out=$(FLEET_VM=fleet-manager FLEET_HUB=fleet-manager bash "$HOOK_BIN" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "1a hub with FLEET_VM=fleet-manager exits 0" || bad "1a hub with FLEET_VM failed" "rc=$rc out=$out"
[ -z "$out" ] && ok "1b hub with FLEET_VM produces no refusal message" || bad "1b unexpected output on hub" "$out"

# 1b: On hub with empty FLEET_VM but hostname returning fleet-manager
cat > "$HOME/bin/hostname" <<'H'
#!/usr/bin/env bash
echo "fleet-manager"
H
chmod +x "$HOME/bin/hostname"
out=$(PATH="$HOME/bin:$PATH" FLEET_VM="" FLEET_HUB=fleet-manager bash "$HOOK_BIN" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "1c hub with hostname fallback exits 0" || bad "1c hub with hostname fallback failed" "rc=$rc out=$out"

# 1c: On project VM with FLEET_VM=voicebox
out=$(FLEET_VM=voicebox FLEET_HUB=fleet-manager bash "$HOOK_BIN" 2>&1); rc=$?
[ "$rc" = 1 ] && ok "1d project VM with FLEET_VM=voicebox exits 1" || bad "1d project VM did not exit 1" "rc=$rc"
has "$out" "refusing to push: the journal is read-only on project VMs" "1e project VM prints refusal message"
has "$out" "fleet-send fleet-manager coord" "1f refusal message points to hub"

# 1d: On project VM with empty FLEET_VM but hostname returning voicebox
cat > "$HOME/bin/hostname" <<'H'
#!/usr/bin/env bash
echo "voicebox"
H
chmod +x "$HOME/bin/hostname"
out=$(PATH="$HOME/bin:$PATH" FLEET_VM="" FLEET_HUB=fleet-manager bash "$HOOK_BIN" 2>&1); rc=$?
[ "$rc" = 1 ] && ok "1g project VM with hostname fallback exits 1" || bad "1g project VM did not exit 1" "rc=$rc"
has "$out" "refusing to push: the journal is read-only on project VMs" "1h project VM hostname fallback prints refusal"

# 1e: On hub with path in FLEET_VM but hostname returning fleet-manager (fleet-twhg)
cat > "$HOME/bin/hostname" <<'H'
#!/usr/bin/env bash
echo "fleet-manager"
H
chmod +x "$HOME/bin/hostname"
out=$(PATH="$HOME/bin:$PATH" FLEET_VM="/tmp/tmpcpg4ek71/repo-b" FLEET_HUB=fleet-manager bash "$HOOK_BIN" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "1i hub with path in FLEET_VM exits 0 via hostname fallback (fleet-twhg)" || bad "1i hub with path in FLEET_VM failed" "rc=$rc out=$out"

# 1f: On project VM with /tmp/fleet-manager path, independent identity must refuse (fleet-twhg P1 finding)
cat > "$HOME/bin/hostname" <<'H'
#!/usr/bin/env bash
echo "voicebox"
H
chmod +x "$HOME/bin/hostname"
rm -f "$HOME/.fleet/project"
out=$(PATH="$HOME/bin:$PATH" FLEET_VM="/tmp/fleet-manager" FLEET_HUB=fleet-manager bash "$HOOK_BIN" 2>&1); rc=$?
[ "$rc" = 1 ] && ok "1j project VM with /tmp/fleet-manager path exits 1 without trusting basename (fleet-twhg)" || bad "1j project VM permitted push on /tmp/fleet-manager" "rc=$rc out=$out"
has "$out" "refusing to push: the journal is read-only on project VMs" "1j2 project VM with /tmp/fleet-manager prints refusal"

# 1g: On project VM with path in FLEET_VM and hostname returning voicebox
out=$(PATH="$HOME/bin:$PATH" FLEET_VM="/tmp/voicebox" FLEET_HUB=fleet-manager bash "$HOOK_BIN" 2>&1); rc=$?
[ "$rc" = 1 ] && ok "1k project VM with path in FLEET_VM exits 1 (fleet-twhg)" || bad "1k project VM did not exit 1" "rc=$rc"
has "$out" "refusing to push: the journal is read-only on project VMs" "1l project VM prints refusal"

# 2. say helper in provision.sh (fleet-tpy3)
echo "2. provision.sh defines say helper without command-not-found (fleet-tpy3)"

# Verify provision.sh defines say
has "$(grep -E "^say\(\)" "$PROVISION")" "say()" "2a say function defined in provision.sh"

# Test executing the function definition directly in a subshell
say_out=$(bash -c "source <(grep -E '^(step|warn|say)\(\)' '$PROVISION'); say 'autopilot: toggle is off, timer disabled'")
has "$say_out" "autopilot: toggle is off, timer disabled" "2b say helper prints message without error"

# 3. bd version filtering in provision.sh (fleet-tpy3)
echo "3. provision.sh filters duplicate bd shim warning (fleet-tpy3)"

# Mock bd that simulates multiple binaries warning on stderr
cat > "$HOME/bin/bd" <<'STUB'
#!/usr/bin/env bash
echo "bd version 1.3.0 (f45b249ce: HEAD@f45b249ce6b4)"
echo "Warning: multiple 'bd' binaries found in PATH:" >&2
echo "  /home/exedev/fleet/bin/bd" >&2
echo "  /home/exedev/.local/bin/bd" >&2
echo "The first one is being used. Remove duplicates to avoid confusion." >&2
STUB
chmod +x "$HOME/bin/bd"

# Run the exact filter line from provision.sh
filter_cmd=$(grep -A 1 "Filter the false-alarm warning bd version emits" "$PROVISION" | tail -1)
filtered_out=$(PATH="$HOME/bin:$PATH" bash -c "$filter_cmd")

has "$filtered_out" "bd version 1.3.0" "3a version string preserved"
hasnt "$filtered_out" "Warning: multiple 'bd' binaries" "3b duplicate binary warning filtered out"
hasnt "$filtered_out" "Remove duplicates to avoid confusion" "3c recommendation filtered out"

# 4. Caller logging & audit trail (fleet-tscz)
echo "4. caller logging and audit trail in provision-calls.log (fleet-tscz)"

CALLER_LOG="$HOME/.fleet/provision-calls.log"
rm -f "$CALLER_LOG" "$HOME/.fleet/provision.lock" "$HOME/.fleet/provision.log"

preamble_cmd=$(sed -n '/CALLER_LOG=/,/trap provision_cleanup EXIT/p' "$PROVISION")

# Execute extracted preamble directly from PROVISION with FLEET_PROVISION_CALLER set
(
  export FLEET_PROVISION_CALLER="bin/fleet sync test-vm (hub pid 12345, user exedev, host hub-host)"
  export SSH_CLIENT="10.0.0.1 54321 22"
  export FLEET_PROVISION_NO_LOG_REDIRECT=1
  bash -c "$preamble_cmd; exit 0" test-arg
)

[ -s "$CALLER_LOG" ] && ok "4a provision-calls.log created and written" || bad "4a provision-calls.log empty"
log_content=$(cat "$CALLER_LOG")
has "$log_content" "caller=\"bin/fleet sync test-vm (hub pid 12345, user exedev, host hub-host)\"" "4b caller identity recorded in audit log"
has "$log_content" "ssh=\"10.0.0.1 54321 22\"" "4c ssh connection details recorded"
has "$log_content" "finish rc=0" "4d clean exit recorded in audit log"

# 5. Concurrency locking with flock (fleet-tscz)
echo "5. concurrency locking prevents overlapping provisioning (fleet-tscz)"

# Pre-populate provision.log to verify a skipped concurrent run does not truncate it
echo "running provision log output" > "$HOME/.fleet/provision.log"

# Simulate a running provision holding the lock
exec 9>> "$HOME/.fleet/provision.lock"
flock -n 9
echo "99999" > "$HOME/.fleet/provision.lock"

# Second provision attempting to run while lock is held (using extracted preamble from PROVISION)
skip_out=$(
  HOME="$HOME" FLEET_PROVISION_CALLER="concurrent-caller" bash -c "$preamble_cmd" test-arg
)

has "$skip_out" "another provision is already running (pid 99999); skipping concurrent run" "5a concurrent provision cleanly skipped"
log_after=$(cat "$CALLER_LOG")
has "$log_after" "skipped: another provision is already running (pid 99999); caller=\"concurrent-caller\"" "5b skipped attempt recorded in audit log"
[ "$(cat "$HOME/.fleet/provision.log")" = "running provision log output" ] && ok "5c skipped run did not truncate active provision.log" || bad "5c provision.log was truncated"

# Release lock
flock -u 9
exec 9>&-

# 6. Notification suppression on re-provisioning (fleet-tscz)
echo "6. notification suppression on clean/unchanged re-provisioning (fleet-tscz)"

# Stubs for fleet-send and lanes.sh in $HOME/fleet
mkdir -p "$HOME/fleet/bin" "$HOME/fleet/remote"
cat > "$HOME/fleet/bin/fleet-send" <<'FS'
#!/usr/bin/env bash
echo "$*" >> "$HOME/.fleet/sent-notifications.log"
FS
chmod +x "$HOME/fleet/bin/fleet-send"

cat > "$HOME/fleet/remote/lanes.sh" <<'LS'
#!/usr/bin/env bash
echo "coord implementer"
LS
chmod +x "$HOME/fleet/remote/lanes.sh"

rm -f "$HOME/.fleet/provisioned" "$HOME/.fleet/provisioned-warnings" "$HOME/.fleet/sent-notifications.log" "$HOME/.fleet/provision-warnings"

# Run report step extracted directly from PROVISION
report_script=$(sed -n '/curr_warn_count=\$(wc -l < "\$HOME\/\.fleet\/provision-warnings"/,/touch "\$HOME\/\.fleet\/provisioned"/p' "$PROVISION")

echo "warning 1" > "$HOME/.fleet/provision-warnings"
PATH="$HOME/bin:$PATH" P="test-vm" REPO="test/repo" FLEET_HUB="fleet-manager" bash -c "
  say() { echo \"\$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $report_script
" >/dev/null

[ -f "$HOME/.fleet/provisioned" ] && ok "6a fresh provision creates provisioned stamp" || bad "6a provisioned stamp missing"
[ -s "$HOME/.fleet/sent-notifications.log" ] && ok "6b fresh provision sends notification to hub" || bad "6b notification missing"
has "$(cat "$HOME/.fleet/sent-notifications.log")" "Project VM test-vm provisioned (test/repo)" "6c notification content correct"

# Re-provision with SAME warning count (1 warning): must be suppressed
rm -f "$HOME/.fleet/sent-notifications.log"
echo "warning 1" > "$HOME/.fleet/provision-warnings"
reprov_out=$(PATH="$HOME/bin:$PATH" P="test-vm" REPO="test/repo" FLEET_HUB="fleet-manager" bash -c "
  say() { echo \"\$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $report_script
")

[ ! -f "$HOME/.fleet/sent-notifications.log" ] && ok "6d re-provision with unchanged warnings does not notify hub" || bad "6d unexpected notification sent on clean re-provision"
has "$reprov_out" "re-provision clean: 1 warning(s), unchanged" "6e re-provision logs clean notice locally"

# Re-provision with INCREASED warning count (1 -> 2 warnings): must notify hub
rm -f "$HOME/.fleet/sent-notifications.log"
echo "warning 1" > "$HOME/.fleet/provision-warnings"
echo "warning 2" >> "$HOME/.fleet/provision-warnings"
reprov_warn_out=$(PATH="$HOME/bin:$PATH" P="test-vm" REPO="test/repo" FLEET_HUB="fleet-manager" bash -c "
  say() { echo \"\$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $report_script
")

[ -s "$HOME/.fleet/sent-notifications.log" ] && ok "6f re-provision with new warnings notifies hub" || bad "6f notification missing for new warnings"
has "$(cat "$HOME/.fleet/sent-notifications.log")" "Project VM test-vm re-provisioned with NEW warnings" "6g new warning notice flags increased warnings"
has "$(cat "$HOME/.fleet/sent-notifications.log")" "Warnings: 2 (was 1)" "6h warning count delta included in notification"

# 7. Timer enablement check (fleet-tscz P1)
echo "7. timer enablement checks in provision.sh (fleet-tscz)"

# Verify provision.sh checks both is-active and is-enabled for timers
has "$(grep "fleet-journal-pull.timer" "$PROVISION")" "is-enabled -q fleet-journal-pull.timer" "7a journal timer checks is-enabled"
has "$(grep "fleet-canonical.timer" "$PROVISION")" "is-enabled -q fleet-canonical.timer" "7b canonical timer checks is-enabled"
has "$(grep "fleet-autopilot.timer" "$PROVISION")" "is-enabled -q fleet-autopilot.timer" "7c autopilot timer checks is-enabled"
has "$(grep "fleet-reaper.timer" "$PROVISION")" "is-enabled -q fleet-reaper.timer" "7d reaper timer checks is-enabled"
has "$(grep "fleet-factory.timer" "$PROVISION")" "is-enabled -q fleet-factory.timer" "7e factory timer checks is-enabled"
has "$(grep "fleet-tmp-clean.timer" "$PROVISION")" "is-enabled -q fleet-tmp-clean.timer" "7f retention timer checks is-enabled"
has "$(grep "fleet-prune-landed.timer" "$PROVISION")" "is-enabled -q fleet-prune-landed.timer" "7g prune-landed timer checks is-enabled"

# 8. Cgroup delegation activation wiring (fleet-mj1s)
echo "8. cgroup delegation activation wiring in provision.sh (fleet-mj1s)"
has "$(cat "$PROVISION")" "is_hub=0; { [ \"\$P\" = \"\$FLEET_HUB\" ] || [ \"\$P\" = \"fleet-manager\" ]; } && is_hub=1" "8a is_hub properly initialized before lane mode"

# Test project VM vs hub branching behavior under set -u executing the extracted production block
test_activation_script=$(sed -n '/if \[ "\$(cat "\$HOME\/\.fleet\/lane-mode")" = sdk \]; then/,/bash "\$HOME\/fleet\/remote\/lanes\.sh"/p' "$PROVISION" | grep -v 'lanes\.sh')

# Set up mock lane-mode.sh in ROOT/mock-home/fleet/remote/lane-mode.sh
MOCK_HOME="$ROOT/mock-home"
mkdir -p "$MOCK_HOME/.fleet" "$MOCK_HOME/fleet/remote"
echo sdk > "$MOCK_HOME/.fleet/lane-mode"
cat > "$MOCK_HOME/fleet/remote/lane-mode.sh" << 'EOF'
#!/usr/bin/env bash
echo "MOCK_LANE_MODE_RESTART=${RESTART_HOST:-0}" >> "$HOME/.fleet/lane-mode-calls.log"
EOF
chmod +x "$MOCK_HOME/fleet/remote/lane-mode.sh"

proj_vm_out=$(HOME="$MOCK_HOME" bash -u -c "
  is_hub=0; dropin_changed=1; P=\"test-vm\"; FLEET_HUB=\"fleet-manager\"
  say() { echo \"SAY: \$*\"; }
  $test_activation_script
")
has "$proj_vm_out" "activating cgroup delegation: restarting fleet-sdk-host on project VM test-vm" "8b project VM restarts host when delegation dropin changes"
has "$(cat "$MOCK_HOME/.fleet/lane-mode-calls.log")" "MOCK_LANE_MODE_RESTART=1" "8c project VM invokes lane-mode with RESTART_HOST=1"

rm -f "$MOCK_HOME/.fleet/lane-mode-calls.log"
hub_vm_out=$(HOME="$MOCK_HOME" bash -u -c "
  is_hub=1; dropin_changed=1; P=\"fleet-manager\"; FLEET_HUB=\"fleet-manager\"
  say() { echo \"SAY: \$*\"; }
  $test_activation_script
")
has "$hub_vm_out" "hub restart deferred until coordinated window" "8d hub VM defers restart to protect active sessions"
has "$(cat "$MOCK_HOME/.fleet/lane-mode-calls.log")" "MOCK_LANE_MODE_RESTART=0" "8e hub VM invokes lane-mode with RESTART_HOST=0"

# 9. MCP server configuration (chrome-devtools-mcp, fleet-1t5m)
echo "9. mcp configuration provisions chrome-devtools-mcp idempotently (fleet-1t5m)"

MOCK_MCP_HOME="$ROOT/mock-mcp-home"
mkdir -p "$MOCK_MCP_HOME/.pi/agent" "$MOCK_MCP_HOME/.config/mcp"

# Extract merge_mcp_server block and execution directly from PROVISION
mcp_script=$(sed -n '/# Provision chrome-devtools MCP server/,/^fi$/p' "$PROVISION")

# 9a: Clean run creates all 3 target configs with pinned version and --headless
HOME="$MOCK_MCP_HOME" bash -c "warn() { echo \"WARN: \$*\"; }; $mcp_script"

[ -f "$MOCK_MCP_HOME/.pi/agent/mcp.json" ] && ok "9a1 ~/.pi/agent/mcp.json created" || bad "9a1 mcp.json missing" ""
[ -f "$MOCK_MCP_HOME/.config/mcp/mcp.json" ] && ok "9a2 ~/.config/mcp/mcp.json created" || bad "9a2 config mcp.json missing" ""
[ -f "$MOCK_MCP_HOME/.pi/agent/mcp-adapter.json" ] && ok "9a3 ~/.pi/agent/mcp-adapter.json created" || bad "9a3 mcp-adapter.json missing" ""

has "$(cat "$MOCK_MCP_HOME/.pi/agent/mcp.json")" "chrome-devtools-mcp@1.10.1" "9b pinned version recorded in mcp.json"
has "$(jq -r '.mcpServers["chrome-devtools"].command' "$MOCK_MCP_HOME/.pi/agent/mcp.json")" "npx" "9c command is npx"
has "$(jq -c '.mcpServers["chrome-devtools"].args' "$MOCK_MCP_HOME/.pi/agent/mcp.json")" '["-y","chrome-devtools-mcp@1.10.1","--headless"]' "9d args contains --headless flag (fleet-rppx)"

# 9e: Idempotently preserves existing servers and top-level fields
cat << 'EOF' > "$MOCK_MCP_HOME/.pi/agent/mcp.json"
{
  "settings": { "autoAuth": true },
  "mcpServers": {
    "existing-server": {
      "command": "existing-cmd",
      "args": ["arg1"]
    }
  }
}
EOF

HOME="$MOCK_MCP_HOME" bash -c "warn() { echo \"WARN: \$*\"; }; $mcp_script"

has "$(jq -r '.mcpServers["existing-server"].command' "$MOCK_MCP_HOME/.pi/agent/mcp.json")" "existing-cmd" "9e existing server preserved"
has "$(jq -r '.mcpServers["chrome-devtools"].command' "$MOCK_MCP_HOME/.pi/agent/mcp.json")" "npx" "9f chrome-devtools server added alongside existing server"
has "$(jq -r '.settings.autoAuth' "$MOCK_MCP_HOME/.pi/agent/mcp.json")" "true" "9g top-level settings field preserved"

# 9h: Missing jq does not corrupt configs or create zero-byte files (fleet-q33c)
NO_JQ_DIR="$ROOT/no-jq-bin"
mkdir -p "$NO_JQ_DIR"
for cmd in bash mkdir dirname mv cat rm; do
  p=$(command -v "$cmd" || true)
  [ -n "$p" ] && ln -sf "$p" "$NO_JQ_DIR/$cmd"
done

NO_JQ_HOME="$ROOT/no-jq-home"
mkdir -p "$NO_JQ_HOME/.pi/agent"
echo '{"settings":{"keep":true}}' > "$NO_JQ_HOME/.pi/agent/mcp.json"

no_jq_out=$(PATH="$NO_JQ_DIR" HOME="$NO_JQ_HOME" bash -c "
  warn() { echo \"WARN: \$*\"; }
  $mcp_script
" 2>&1 || true)

has "$no_jq_out" "WARN: jq missing; mcp configuration skipped" "9h1 warns cleanly when jq is missing"
has "$(cat "$NO_JQ_HOME/.pi/agent/mcp.json")" '{"settings":{"keep":true}}' "9h2 existing config preserved untouched when jq is missing"
[ ! -f "$NO_JQ_HOME/.config/mcp/mcp.json" ] && ok "9h3 no zero-byte file created when absent and jq is missing" || bad "9h3 zero-byte file created" ""

# 9i: Headless browser verification with bounded lifecycle (fleet-rppx)
echo "9i. headless browser verification via chrome-devtools-mcp (fleet-rppx)"

mcp_call_out=$(timeout 30 node -e '
import cp from "node:child_process";
const p = cp.spawn("npx", ["-y", "chrome-devtools-mcp@1.10.1", "--headless", "--isolated"], { stdio: ["pipe", "pipe", "ignore"] });
let buf = "";
p.stdout.on("data", (d) => {
  buf += d.toString();
  const lines = buf.split("\n");
  buf = lines.pop();
  for (const line of lines) {
    if (!line.trim()) continue;
    let msg; try { msg = JSON.parse(line); } catch { continue; }
    if (msg.id === 1) {
      p.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");
      p.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "list_pages", arguments: {} } }) + "\n");
    } else if (msg.id === 2) {
      console.log(JSON.stringify(msg));
      p.kill("SIGTERM");
    }
  }
});
p.on("close", () => process.exit(0));
p.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "test", version: "1.0" } } }) + "\n");
' 2>/dev/null || true)

has "$mcp_call_out" "about:blank" "9i list_pages tool launches headless browser and lists open page"

# 10: pi functionality check, broken stub repair, and version/size reporting (fleet-2315)
echo "10. pi functionality check, broken stub repair, and version/size reporting (fleet-2315)"
PI_TEST_HOME="$ROOT/pi-test-home"
mkdir -p "$PI_TEST_HOME/.local/bin" "$PI_TEST_HOME/.local/pi" "$PI_TEST_HOME/.fleet" "$PI_TEST_HOME/fleet/sdk-host"
# Link real sdk-host node_modules so fallback repair works
[ -d /home/exedev/fleet/sdk-host/node_modules ] && ln -s /home/exedev/fleet/sdk-host/node_modules "$PI_TEST_HOME/fleet/sdk-host/node_modules"

# Create broken 20-byte stub
printf '#!/usr/bin/env node\n' > "$PI_TEST_HOME/.local/pi/pi"
chmod +x "$PI_TEST_HOME/.local/pi/pi"
ln -sf "$PI_TEST_HOME/.local/pi/pi" "$PI_TEST_HOME/.local/bin/pi"

pi_repair_script=$(sed -n '/^repair_pi() {/,/for pkg in \$FLEET_PI_PACKAGES/p' "$PROVISION" | sed '/for pkg in/d')
pi_test_out=$(bash -c "
  export HOME=\"$PI_TEST_HOME\"
  export PATH=\"\$HOME/.local/bin:\$PATH\"
  FLEET_PI_PACKAGES=\"\"
  say() { echo \"\$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $pi_repair_script
" 2>&1)

has "$pi_test_out" "pi: repaired via wrapper around" "10a broken stub triggers repair_pi"
has "$pi_test_out" "pi: 0.87.1 (wrapper," "10b repaired wrapper version and type reported"
has "$pi_test_out" "bytes, path:" "10c size and path reported in provision output"
ls "$PI_TEST_HOME/.local/pi"/pi.broken.* >/dev/null 2>&1 && ok "10d broken stub backed up to .broken.*" || bad "10d broken stub backup missing" ""

# Functional pi check leaves healthy binary untouched
touch "$PI_TEST_HOME/stamp"
sleep 0.1
pi_clean_out=$(bash -c "
  export HOME=\"$PI_TEST_HOME\"
  export PATH=\"\$HOME/.local/bin:\$PATH\"
  FLEET_PI_PACKAGES=\"\"
  say() { echo \"\$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $pi_repair_script
" 2>&1)
hasnt "$pi_clean_out" "repaired via wrapper" "10e functional pi does not trigger repair"
has "$pi_clean_out" "pi: 0.87.1 (wrapper," "10f functional pi status reported cleanly"

# 11: npx linked into /usr/bin for non-nvm system PATH contexts (fleet-1rm0, fleet-lqta)
echo "11. npx and npm linked into /usr/bin for non-nvm system PATH contexts (fleet-1rm0, fleet-lqta)"
[ -L /usr/bin/npx ] && ok "11a /usr/bin/npx exists as symlink" || bad "11a /usr/bin/npx missing symlink" ""
[ -x /usr/bin/npx ] && ok "11b /usr/bin/npx is executable" || bad "11b /usr/bin/npx not executable" ""

npx_bare_ver=$(env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin npx --version 2>/dev/null || true)
[[ "$npx_bare_ver" =~ ^[0-9]+ ]] && ok "11c npx resolves and executes from bare non-nvm PATH" || bad "11c npx failed from bare PATH: got '$npx_bare_ver'" ""

[ -L /usr/bin/npm ] && ok "11d /usr/bin/npm exists as symlink" || bad "11d /usr/bin/npm missing symlink" ""
[ -x /usr/bin/npm ] && ok "11e /usr/bin/npm is executable" || bad "11e /usr/bin/npm not executable" ""
npm_bare_ver=$(env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin npm --version 2>/dev/null || true)
[[ "$npm_bare_ver" =~ ^[0-9]+ ]] && ok "11f npm resolves and executes from bare non-nvm PATH" || bad "11f npm failed from bare PATH: got '$npm_bare_ver'" ""

# 12: explicit warning when node or npx binary resolution fails (fleet-xgm0, fleet-rjvj)
echo "12. explicit warning when node or npx resolution fails (fleet-xgm0)"
link_fn=$(sed -n '/^link_node_npx() {/,/^}/p' "$PROVISION")

node_target_before=$(readlink -f /usr/bin/node 2>/dev/null || true)
BASH_BIN=$(command -v bash)

# Test 12a: PATH with node but no npx
NO_NPX_DIR="$ROOT/no-npx-bin"
mkdir -p "$NO_NPX_DIR"
node_real=$(command -v node || true)
[ -n "$node_real" ] && ln -sf "$node_real" "$NO_NPX_DIR/node"
ln -sf "$BASH_BIN" "$NO_NPX_DIR/bash"
ln -sf "$(command -v readlink)" "$NO_NPX_DIR/readlink"
# Fail-closed sudo stub: record invocations without privileged host mutations (fleet-rjvj)
cat > "$NO_NPX_DIR/sudo" << SUDO_STUB
#!/usr/bin/env bash
[ -n "\$ROOT" ] || { echo "test stub error: ROOT unset" >&2; exit 99; }
echo "\$*" >> "\$ROOT/sudo-invocations.log"
exit 0
SUDO_STUB
chmod +x "$NO_NPX_DIR/sudo"
[ -x "$NO_NPX_DIR/sudo" ] || { echo "setup failure: sudo stub not executable" >&2; exit 1; }

# Execute child with env -i and unset -f to isolate from exported functions (fleet-rjvj)
no_npx_out=$(env -i PATH="$NO_NPX_DIR" ROOT="$ROOT" "$BASH_BIN" --noprofile --norc -c "
  unset -f sudo node npx 2>/dev/null || true
  warn() { echo \"WARN: \$*\"; }
  $link_fn
  link_node_npx
" 2>&1)
has "$no_npx_out" "WARN: npx binary could not be resolved; skipping /usr/bin/npx link" "12a warns when npx resolution fails"
hasnt "$no_npx_out" "node binary could not be resolved" "12b does not warn for node when node resolves"

# Test 12c: PATH with neither node nor npx
NO_NODE_DIR="$ROOT/no-node-bin"
mkdir -p "$NO_NODE_DIR"
ln -sf "$BASH_BIN" "$NO_NODE_DIR/bash"
ln -sf "$(command -v readlink)" "$NO_NODE_DIR/readlink"
cat > "$NO_NODE_DIR/sudo" << SUDO_STUB
#!/usr/bin/env bash
[ -n "\$ROOT" ] || { echo "test stub error: ROOT unset" >&2; exit 99; }
echo "\$*" >> "\$ROOT/sudo-invocations.log"
exit 0
SUDO_STUB
chmod +x "$NO_NODE_DIR/sudo"
[ -x "$NO_NODE_DIR/sudo" ] || { echo "setup failure: sudo stub not executable" >&2; exit 1; }

no_both_out=$(env -i PATH="$NO_NODE_DIR" ROOT="$ROOT" "$BASH_BIN" --noprofile --norc -c "
  unset -f sudo node npx 2>/dev/null || true
  warn() { echo \"WARN: \$*\"; }
  $link_fn
  link_node_npx
" 2>&1)
has "$no_both_out" "WARN: node binary could not be resolved; skipping /usr/bin/node link" "12c warns when node resolution fails"
has "$no_both_out" "WARN: npx binary could not be resolved; skipping /usr/bin/npx link" "12d warns when both fail"

node_target_after=$(readlink -f /usr/bin/node 2>/dev/null || true)
[ "$node_target_before" = "$node_target_after" ] && ok "12e /usr/bin/node target unchanged by test suite (fleet-rjvj)" || bad "12e /usr/bin/node was altered by test" ""

# Test 12f-12g: divergent node fixture does not invoke real sudo or mutate /usr/bin (fleet-rjvj)
DIVERGENT_DIR="$ROOT/divergent-node-bin"
DIVERGENT_NVM_DIR="$ROOT/fake-home/.nvm/versions/node/v22.0.0/bin"
mkdir -p "$DIVERGENT_DIR" "$DIVERGENT_NVM_DIR"
cat > "$DIVERGENT_NVM_DIR/node" << 'NODE_STUB'
#!/usr/bin/env bash
echo "v22.0.0"
exit 0
NODE_STUB
chmod +x "$DIVERGENT_NVM_DIR/node"
ln -sf "$DIVERGENT_NVM_DIR/node" "$DIVERGENT_DIR/node"
ln -sf "$BASH_BIN" "$DIVERGENT_DIR/bash"
ln -sf "$(command -v readlink)" "$DIVERGENT_DIR/readlink"
cat > "$DIVERGENT_DIR/sudo" << SUDO_STUB
#!/usr/bin/env bash
[ -n "\$ROOT" ] || { echo "test stub error: ROOT unset" >&2; exit 99; }
echo "\$*" >> "\$ROOT/sudo-divergent.log"
exit 0
SUDO_STUB
chmod +x "$DIVERGENT_DIR/sudo"
[ -x "$DIVERGENT_DIR/sudo" ] || { echo "setup failure: sudo stub not executable" >&2; exit 1; }

env -i HOME="$ROOT/fake-home" PATH="$DIVERGENT_DIR" ROOT="$ROOT" "$BASH_BIN" --noprofile --norc -c "
  unset -f sudo node npx 2>/dev/null || true
  warn() { echo \"WARN: \$*\"; }
  $link_fn
  link_node_npx
" >/dev/null 2>&1

[ -s "$ROOT/sudo-divergent.log" ] && has "$(cat "$ROOT/sudo-divergent.log")" "ln -sf" "12f divergent node targets stubbed sudo safely" || bad "12f stubbed sudo not invoked" ""
node_target_final=$(readlink -f /usr/bin/node 2>/dev/null || true)
[ "$node_target_before" = "$node_target_final" ] && ok "12g /usr/bin/node remains unchanged after divergent node test (fleet-rjvj)" || bad "12g /usr/bin/node altered by divergent test" ""

# Test 12h-12j: exported shell functions do not bypass binary resolution (fleet-wj4s)
FN_DIR="$ROOT/exported-func-bin"
mkdir -p "$FN_DIR"
ln -sf "$BASH_BIN" "$FN_DIR/bash"
ln -sf "$(command -v readlink)" "$FN_DIR/readlink"
cat > "$FN_DIR/sudo" << SUDO_STUB
#!/usr/bin/env bash
[ -n "\$ROOT" ] || { echo "test stub error: ROOT unset" >&2; exit 99; }
echo "\$*" >> "\$ROOT/sudo-func.log"
exit 0
SUDO_STUB
chmod +x "$FN_DIR/sudo"

# When node() function exists but no node binary in PATH, must warn missing node (not treat function as binary)
func_missing_out=$(env -i PATH="$FN_DIR" ROOT="$ROOT" "$BASH_BIN" --noprofile --norc -c "
  node() { echo 'EXPORTED_FUNC_NODE'; }
  npx() { echo 'EXPORTED_FUNC_NPX'; }
  export -f node npx
  warn() { echo \"WARN: \$*\"; }
  $link_fn
  link_node_npx
" 2>&1)
has "$func_missing_out" "WARN: node binary could not be resolved; skipping /usr/bin/node link" "12h exported node function does not satisfy binary resolution"
has "$func_missing_out" "WARN: npx binary could not be resolved; skipping /usr/bin/npx link" "12i exported npx function does not satisfy binary resolution"
[ ! -s "$ROOT/sudo-func.log" ] && ok "12j no sudo link attempted for shell functions" || bad "12j sudo called for shell functions" ""

# Test 12k-12l: Exported type() function and /tmp targets rejected (fleet-h27i)
EVIL_NODE="/tmp/evil-node"
func_type_out=$(env -i PATH="$FN_DIR" ROOT="$ROOT" "$BASH_BIN" --noprofile --norc -c "
  type() { if [ \"\$1\" = -P ] && [ \"\$2\" = node ]; then printf '$EVIL_NODE'; else builtin type \"\$@\"; fi; }
  export -f type
  warn() { echo \"WARN: \$*\"; }
  $link_fn
  link_node_npx
" 2>&1)
has "$func_type_out" "WARN: node binary could not be resolved" "12k exported type function ignored by link_node_npx"
[ ! -s "$ROOT/sudo-func.log" ] && ok "12l no sudo link attempted via fake type function" || bad "12l sudo invoked via fake type" ""

# Test 12m-12n: Rogue binary under HOME/.nvm/rogue is rejected by provenance check (fleet-h27i)
ROGUE_DIR="$ROOT/fake-home/.nvm/rogue/bin"
mkdir -p "$ROGUE_DIR"
cat > "$ROGUE_DIR/node" << 'ROGUE_STUB'
#!/usr/bin/env bash
exit 0
ROGUE_STUB
chmod +x "$ROGUE_DIR/node"
ln -sf "$BASH_BIN" "$ROGUE_DIR/bash"
ln -sf "$(command -v readlink)" "$ROGUE_DIR/readlink"
cat > "$ROGUE_DIR/sudo" << SUDO_STUB
#!/usr/bin/env bash
[ -n "\$ROOT" ] || { echo "test stub error: ROOT unset" >&2; exit 99; }
echo "\$*" >> "\$ROOT/sudo-rogue.log"
exit 0
SUDO_STUB
chmod +x "$ROGUE_DIR/sudo"

rogue_out=$(env -i HOME="$ROOT/fake-home" PATH="$ROGUE_DIR" ROOT="$ROOT" "$BASH_BIN" --noprofile --norc -c "
  warn() { echo \"WARN: \$*\"; }
  $link_fn
  link_node_npx
" 2>&1)
has "$rogue_out" "is outside trusted locations; skipping /usr/bin/node link" "12m rogue nvm directory rejected"
[ ! -s "$ROOT/sudo-rogue.log" ] && ok "12n no sudo link attempted for rogue nvm binary" || bad "12n sudo invoked for rogue nvm binary" ""

# Test 12q-12r: symlink to non-node binary (e.g. /usr/bin/true) is rejected (fleet-h27i)
MISMATCH_DIR="$ROOT/mismatch-bin"
mkdir -p "$MISMATCH_DIR"
ln -sf /usr/bin/true "$MISMATCH_DIR/node"
ln -sf "$BASH_BIN" "$MISMATCH_DIR/bash"
ln -sf "$(command -v readlink)" "$MISMATCH_DIR/readlink"
cat > "$MISMATCH_DIR/sudo" << SUDO_STUB
#!/usr/bin/env bash
[ -n "\$ROOT" ] || { echo "test stub error: ROOT unset" >&2; exit 99; }
echo "\$*" >> "\$ROOT/sudo-mismatch.log"
exit 0
SUDO_STUB
chmod +x "$MISMATCH_DIR/sudo"

mismatch_out=$(env -i HOME="$ROOT/fake-home" PATH="$MISMATCH_DIR" ROOT="$ROOT" "$BASH_BIN" --noprofile --norc -c "
  warn() { echo \"WARN: \$*\"; }
  $link_fn
  link_node_npx
" 2>&1)
has "$mismatch_out" "basename is not 'node'; skipping /usr/bin/node link" "12q node symlink to non-node binary rejected"
[ ! -s "$ROOT/sudo-mismatch.log" ] && ok "12r no sudo link attempted for non-node binary" || bad "12r sudo invoked for non-node binary" ""

# Test 12s-12t: canonical npx-cli.js in NVM lib directory is accepted and linked (fleet-uaf4)
NPX_CANONICAL_DIR="$ROOT/fake-home/.nvm/versions/node/v22.0.0/bin"
NPX_LIB_DIR="$ROOT/fake-home/.nvm/versions/node/v22.0.0/lib/node_modules/npm/bin"
mkdir -p "$NPX_CANONICAL_DIR" "$NPX_LIB_DIR"
cat > "$NPX_LIB_DIR/npx-cli.js" << 'NPX_STUB'
#!/usr/bin/env bash
echo "10.8.2"
exit 0
NPX_STUB
chmod +x "$NPX_LIB_DIR/npx-cli.js"
ln -sf "$NPX_LIB_DIR/npx-cli.js" "$NPX_CANONICAL_DIR/npx"

npx_test_bin="$ROOT/npx-test-bin"
mkdir -p "$npx_test_bin"
ln -sf "$NPX_CANONICAL_DIR/npx" "$npx_test_bin/npx"
ln -sf "$BASH_BIN" "$npx_test_bin/bash"
ln -sf "$(command -v readlink)" "$npx_test_bin/readlink"
cat > "$npx_test_bin/sudo" << SUDO_STUB
#!/usr/bin/env bash
[ -n "\$ROOT" ] || { echo "test stub error: ROOT unset" >&2; exit 99; }
echo "\$*" >> "\$ROOT/sudo-npx.log"
exit 0
SUDO_STUB
chmod +x "$npx_test_bin/sudo"

env -i HOME="$ROOT/fake-home" PATH="$npx_test_bin" ROOT="$ROOT" "$BASH_BIN" --noprofile --norc -c "
  warn() { echo \"WARN: \$*\"; }
  $link_fn
  link_node_npx
" >/dev/null 2>&1

[ -s "$ROOT/sudo-npx.log" ] && has "$(cat "$ROOT/sudo-npx.log")" "ln -sf $NPX_LIB_DIR/npx-cli.js /usr/bin/npx" "12s canonical npx-cli.js linked via sudo (fleet-uaf4)" || bad "12s sudo not invoked for canonical npx-cli.js" ""

# Test 12w-12x: fake node in valid NVM path failing behavioural check is rejected (fleet-h27i)
BEHAV_DIR="$ROOT/fake-home/.nvm/versions/node/v999.0.0/bin"
mkdir -p "$BEHAV_DIR"
cat > "$BEHAV_DIR/node" << 'FAKE_NODE'
#!/usr/bin/env bash
exit 0
FAKE_NODE
chmod +x "$BEHAV_DIR/node"
ln -sf "$BASH_BIN" "$BEHAV_DIR/bash"
ln -sf "$(command -v readlink)" "$BEHAV_DIR/readlink"

behav_out=$(env -i HOME="$ROOT/fake-home" PATH="$BEHAV_DIR" ROOT="$ROOT" "$BASH_BIN" --noprofile --norc -c "
  warn() { echo \"WARN: \$*\"; }
  $link_fn
  link_node_npx
" 2>&1)
has "$behav_out" "failed behavioural version check" "12w fake node failing -v check is rejected (fleet-h27i)"

# Test 12o-12p: install_unit uses builtin type -P and rejects untrusted node paths (fleet-bv5j)
unit_fn=$(sed -n '/^install_unit() {/,/^}/p' "$PROVISION")
unit_src="$ROOT/test.service"
unit_dst="$ROOT/installed.service"
echo "ExecStart=@NODE@" > "$unit_src"

env -i HOME="$ROOT/fake-home" ROOT="$ROOT" "$BASH_BIN" --noprofile --norc -c "
  P=test; FLEET_INBOX_PORT=7777
  type() { if [ \"\$1\" = -P ] && [ \"\$2\" = node ]; then echo '/tmp/evil-node'; else builtin type \"\$@\"; fi; }
  export -f type
  sudo() { command cp \"\$2\" \"\$3\"; }
  $unit_fn
  install_unit '$unit_src' '$unit_dst'
" >/dev/null 2>&1

hasnt "$(cat "$unit_dst" 2>/dev/null || true)" "evil-node" "12o install_unit resists exported type function"
has "$(cat "$unit_dst" 2>/dev/null || true)" "ExecStart=/usr/bin/node" "12p install_unit falls back safely to /usr/bin/node"

# Test 12u-12v: structural integrity - no bare type -P or which in provision.sh, headless-lanes.sh, vmui-install.sh (fleet-wj4s, fleet-bv5j, fleet-eqsv)
FILES_TO_CHECK="$PROVISION $HERE/remote/headless-lanes.sh $HERE/remote/vmui-install.sh"
bare_type_matches=""
which_matches=""
for f in $FILES_TO_CHECK; do
  m=$(grep -v '^[[:space:]]*#' "$f" | grep -nE '(^|[^a-zA-Z0-9_])type -P' | grep -v 'builtin type -P' || true)
  [ -n "$m" ] && bare_type_matches="${bare_type_matches}$(basename "$f"): $m; "
  w=$(grep -v '^[[:space:]]*#' "$f" | grep -nE '\bwhich\b' || true)
  [ -n "$w" ] && which_matches="${which_matches}$(basename "$f"): $w; "
done
[ -z "$bare_type_matches" ] && ok "12u no bare type -P calls in provision, headless-lanes, or vmui-install" || bad "12u found bare type -P: $bare_type_matches" ""
[ -z "$which_matches" ] && ok "12v no which command calls in provision, headless-lanes, or vmui-install" || bad "12v found which calls: $which_matches" ""

# Test 13: repo git hooks and beads hooks installed in canonical checkout (fleet-03i)
echo "13. repo git hooks and beads hooks installed in canonical checkout (fleet-03i)"
hooks_fn=$(sed -n '/^install_git_hooks() {/,/^}/p' "$PROVISION")

repo_a="$ROOT/repo-a"
mkdir -p "$repo_a/scripts/git-hooks"
git -C "$repo_a" init -q -b main
cat > "$repo_a/scripts/git-hooks/post-commit" << 'HOOK'
#!/bin/sh
echo "cap post-commit hook fired"
HOOK
chmod +x "$repo_a/scripts/git-hooks/post-commit"

cat > "$repo_a/scripts/git-hooks/pre-commit" << 'HOOK'
#!/bin/sh
echo "cap pre-commit hook fired"
HOOK
chmod +x "$repo_a/scripts/git-hooks/pre-commit"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_a'
" >/dev/null 2>&1

[ -f "$repo_a/.git/hooks/post-commit" ] && [ -x "$repo_a/.git/hooks/post-commit" ] \
  && ok "13a post-commit installed and executable from scripts/git-hooks" \
  || bad "13a post-commit not installed or not executable" ""

[ -f "$repo_a/.git/hooks/pre-commit" ] && [ -x "$repo_a/.git/hooks/pre-commit" ] \
  && ok "13b pre-commit installed and executable from scripts/git-hooks" \
  || bad "13b pre-commit not installed or not executable" ""

repo_b="$ROOT/repo-b"
mkdir -p "$repo_b/scripts/git-hooks" "$repo_b/.git/hooks"
git -C "$repo_b" init -q -b main
cat > "$repo_b/scripts/git-hooks/pre-commit" << 'HOOK'
#!/bin/sh
echo "repo pre-commit"
HOOK
chmod +x "$repo_b/scripts/git-hooks/pre-commit"

cat > "$repo_b/.git/hooks/pre-commit" << 'HOOK'
#!/bin/sh
echo "custom pre-commit hook with pre-commit mention"
exit 0
echo "unreachable in custom hook"
# --- BEGIN BEADS INTEGRATION v1.3.0 ---
# This section is managed by beads.
echo "beads hook execution"
# --- END BEADS INTEGRATION v1.3.0 ---
HOOK
chmod +x "$repo_b/.git/hooks/pre-commit"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_b'
" >/dev/null 2>&1

b_content=$(cat "$repo_b/.git/hooks/pre-commit" 2>/dev/null || true)
has "$b_content" "# repo hook (pre-commit) installed by provision.sh" "13c1 repo hook wrapper installed"
has "$b_content" "# --- BEGIN BEADS INTEGRATION" "13c2 beads integration marker preserved"

b_custom=$(cat "$repo_b/.git/hooks/pre-commit.custom" 2>/dev/null || true)
has "$b_custom" "custom pre-commit hook with pre-commit mention" "13c3 custom hook content preserved in .custom"

b_exec_out=$( (cd "$repo_b" && sh .git/hooks/pre-commit) 2>&1 || true)
has "$b_exec_out" "custom pre-commit hook with pre-commit mention" "13c4 custom hook executed"
has "$b_exec_out" "repo pre-commit" "13c5 repo hook executed even when custom hook exits 0"
has "$b_exec_out" "beads hook execution" "13c6 beads block executed"

# 13c7: custom hook failure exits fast without running repo hook
repo_c="$ROOT/repo-c"
mkdir -p "$repo_c/scripts/git-hooks" "$repo_c/.git/hooks"
git -C "$repo_c" init -q -b main
cat > "$repo_c/scripts/git-hooks/pre-commit" << 'HOOK'
#!/bin/sh
echo "repo pre-commit should not run"
HOOK
chmod +x "$repo_c/scripts/git-hooks/pre-commit"

cat > "$repo_c/.git/hooks/pre-commit" << 'HOOK'
#!/bin/sh
echo "custom failure"
exit 42
HOOK
chmod +x "$repo_c/.git/hooks/pre-commit"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_c'
" >/dev/null 2>&1

rc_fail=0
c_exec_out=$( (cd "$repo_c" && sh .git/hooks/pre-commit) 2>&1) || rc_fail=$?
[ "$rc_fail" -eq 42 ] && ok "13c7 custom hook failure code 42 propagated" || bad "13c7 failure code not propagated: $rc_fail" ""
hasnt "$c_exec_out" "repo pre-commit should not run" "13c8 repo hook skipped when custom hook fails"

repo_d="$ROOT/repo-d"
mkdir -p "$repo_d/scripts" "$repo_d/.git/hooks"
git -C "$repo_d" init -q -b main
cat > "$repo_d/scripts/install-hooks.mjs" << 'MJS'
import { writeFileSync, chmodSync } from "node:fs";
writeFileSync(".git/hooks/post-commit", "#!/bin/sh\necho isocan post-commit\n");
chmodSync(".git/hooks/post-commit", 0o755);
MJS

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_d'
" >/dev/null 2>&1

has "$(cat "$repo_d/.git/hooks/post-commit" 2>/dev/null || true)" "isocan post-commit" "13d scripts/install-hooks.mjs executed when present"

c_before=$(cat "$repo_b/.git/hooks/pre-commit")
env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_b'
" >/dev/null 2>&1
c_after=$(cat "$repo_b/.git/hooks/pre-commit")
[ "$c_before" = "$c_after" ] && ok "13e install_git_hooks is idempotent on repeated runs" || bad "13e hook modified on re-run" ""

git -C "$repo_a" config user.name "Test Committer"
git -C "$repo_a" config user.email "test@example.com"
echo "init" > "$repo_a/init.txt"
git -C "$repo_a" add init.txt
git -C "$repo_a" commit -q -m "Initial commit" >/dev/null 2>&1

wt_dir="$ROOT/repo-a-worktree"
git -C "$repo_a" worktree add -q -b feature "$wt_dir" main
echo "feature" > "$wt_dir/feat.txt"
git -C "$wt_dir" add feat.txt
wt_commit_out=$(git -C "$wt_dir" commit -m "Worktree commit" 2>&1 || true)
has "$wt_commit_out" "cap post-commit hook fired" "13f post-commit hook in canonical checkout fires in linked worktree"

# 13g: paths with command substitution syntax are safely escaped without execution (P2)
weird_repo="$ROOT/repo\$(touch-injected)"
mkdir -p "$weird_repo/scripts/git-hooks" "$weird_repo/.git/hooks"
git -C "$weird_repo" init -q -b main
cat > "$weird_repo/scripts/git-hooks/pre-commit" << 'HOOK'
#!/bin/sh
echo "weird repo hook fired"
HOOK
chmod +x "$weird_repo/scripts/git-hooks/pre-commit"

cat > "$weird_repo/.git/hooks/pre-commit" << 'HOOK'
#!/bin/sh
echo "pre-existing"
# --- BEGIN BEADS INTEGRATION v1.3.0 ---
# beads
HOOK
chmod +x "$weird_repo/.git/hooks/pre-commit"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$weird_repo'
" >/dev/null 2>&1

w_out=$( (cd "$weird_repo" && sh .git/hooks/pre-commit) 2>&1 || true)
has "$w_out" "weird repo hook fired" "13g1 hook executed without error"
[ ! -e "$ROOT/touch-injected" ] && ok "13g2 path with substitution syntax does not execute command injection" || bad "13g2 command injection detected" ""

# 13h: source hook updates between runs execute once without duplicate hooks or spurious .custom
repo_e="$ROOT/repo-e"
mkdir -p "$repo_e/scripts/git-hooks" "$repo_e/.git/hooks"
git -C "$repo_e" init -q -b main
cat > "$repo_e/scripts/git-hooks/post-commit" << 'HOOK'
#!/bin/sh
echo "hook-run-v1"
HOOK
chmod +x "$repo_e/scripts/git-hooks/post-commit"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_e'
" >/dev/null 2>&1

e_out1=$( (cd "$repo_e" && sh .git/hooks/post-commit) 2>&1 || true)
has "$e_out1" "hook-run-v1" "13h1 initial hook version executes"

# Update source hook in repo to v2
cat > "$repo_e/scripts/git-hooks/post-commit" << 'HOOK'
#!/bin/sh
echo "hook-run-v2"
HOOK

# Re-run provisioning
env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_e'
" >/dev/null 2>&1

[ ! -e "$repo_e/.git/hooks/post-commit.custom" ] && ok "13h2 no spurious .custom created on hook update" || bad "13h2 spurious .custom created" ""
e_out2=$( (cd "$repo_e" && sh .git/hooks/post-commit) 2>&1 || true)
has "$e_out2" "hook-run-v2" "13h3 updated hook version executes"
hasnt "$e_out2" "hook-run-v1" "13h4 old hook version does not duplicate execute"
v2_count=$(grep -c "hook-run-v2" <<<"$e_out2" || true)
[ "$v2_count" -eq 1 ] && ok "13h5 updated hook invoked exactly once" || bad "13h5 expected 1 invocation, got $v2_count" ""

# 13i: core.hooksPath configuration receives installed hooks and executes on commit
repo_f="$ROOT/repo-f"
mkdir -p "$repo_f/scripts/git-hooks" "$repo_f/.beads/hooks"
git -C "$repo_f" init -q -b main
git -C "$repo_f" config core.hooksPath "$repo_f/.beads/hooks"
git -C "$repo_f" config user.name "Test Committer"
git -C "$repo_f" config user.email "test@example.com"
cat > "$repo_f/scripts/git-hooks/post-commit" << 'HOOK'
#!/bin/sh
echo "core.hooksPath post-commit fired"
HOOK
chmod +x "$repo_f/scripts/git-hooks/post-commit"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_f'
" >/dev/null 2>&1

[ -f "$repo_f/.beads/hooks/post-commit" ] && [ -x "$repo_f/.beads/hooks/post-commit" ] \
  && ok "13i1 post-commit installed in core.hooksPath" \
  || bad "13i1 post-commit not installed in core.hooksPath" ""
echo "f" > "$repo_f/f.txt"
git -C "$repo_f" add f.txt
f_commit_out=$(git -C "$repo_f" commit -m "Commit with core.hooksPath" 2>&1 || true)
has "$f_commit_out" "core.hooksPath post-commit fired" "13i2 post-commit in core.hooksPath executes on git commit"

# 13j: symlinked hook sources are not overwritten when repo installer creates symlinks
repo_g="$ROOT/repo-g"
mkdir -p "$repo_g/scripts/hooks" "$repo_g/.git/hooks"
git -C "$repo_g" init -q -b main
cat > "$repo_g/scripts/hooks/post-commit" << 'HOOK'
#!/bin/sh
echo "original isocan hook source"
HOOK
chmod +x "$repo_g/scripts/hooks/post-commit"
# Simulate installer creating symlink from .git/hooks/post-commit to scripts/hooks/post-commit
ln -sf "$repo_g/scripts/hooks/post-commit" "$repo_g/.git/hooks/post-commit"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_g'
" >/dev/null 2>&1

g_src_content=$(cat "$repo_g/scripts/hooks/post-commit" 2>/dev/null || true)
has "$g_src_content" "original isocan hook source" "13j1 original hook source file not overwritten"
hasnt "$g_src_content" "# repo hook" "13j2 wrapper not written into source hook target"
[ -L "$repo_g/.git/hooks/post-commit" ] && ok "13j3 symlink preserved without overwriting source hook" || bad "13j3 symlink missing" ""
g_exec_out=$( (cd "$repo_g" && sh .git/hooks/post-commit) 2>&1 || true)
has "$g_exec_out" "original isocan hook source" "13j4 symlinked hook executes successfully"

# 13k: installer-created chain on existing beads hook is not wrapped redundantly (no duplicate execution)
repo_h="$ROOT/repo-h"
mkdir -p "$repo_h/scripts/hooks" "$repo_h/.git/hooks"
git -C "$repo_h" init -q -b main
cat > "$repo_h/scripts/hooks/pre-push" << 'HOOK'
#!/bin/sh
echo "isocan-gate-pre-push"
HOOK
chmod +x "$repo_h/scripts/hooks/pre-push"

# Existing beads hook before repo installer runs
cat > "$repo_h/.git/hooks/pre-push" << 'HOOK'
#!/bin/sh
# --- BEGIN BEADS INTEGRATION v1.3.0 ---
echo "beads hook execution"
# --- END BEADS INTEGRATION v1.3.0 ---
HOOK
chmod +x "$repo_h/.git/hooks/pre-push"

# Repo installer runs and appends chain (matches isocan scripts/install-hooks.mjs behavior)
cat >> "$repo_h/.git/hooks/pre-push" << 'HOOK'

# isocan gate (added by scripts/install-hooks.mjs — the repo own hook, chained here)
exec sh "$(git rev-parse --show-toplevel)/scripts/hooks/pre-push" "$@"
HOOK

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_h'
" >/dev/null 2>&1

h_exec_out=$( (cd "$repo_h" && sh .git/hooks/pre-push) 2>&1 || true)
has "$h_exec_out" "isocan-gate-pre-push" "13k1 isocan pre-push gate executes"
k_count=$(grep -c "isocan-gate-pre-push" <<<"$h_exec_out" || true)
[ "$k_count" -eq 1 ] && ok "13k2 isocan gate executes exactly once without redundant wrapper" || bad "13k2 expected 1 invocation, got $k_count" ""
[ ! -e "$repo_h/.git/hooks/pre-push.custom" ] && ok "13k3 no spurious .custom file created" || bad "13k3 spurious .custom created" ""

# 13l: a repo whose .githooks is core.hooksPath must NOT run its provisioned wrapper recursively.
# The custom hook counts invocations and hard-stops at four, so even the OLD broken wrapper fails safely
# rather than fork-storming this test VM. Drive an actual push to a LOCAL bare remote (fleet-758vk).
repo_i="$ROOT/repo-i"; remote_i="$ROOT/repo-i.git"
git init -q --bare -b main "$remote_i"
git init -q -b main "$repo_i"
mkdir -p "$repo_i/.githooks" "$repo_i/.beads/hooks"
git -C "$repo_i" config user.name "Test Committer"
git -C "$repo_i" config user.email "test@example.com"
git -C "$repo_i" config core.hooksPath .githooks
git -C "$repo_i" remote add origin "$remote_i"
cat > "$repo_i/.beads/hooks/pre-push" <<'HOOK'
#!/bin/sh
printf 'tracked\n' >> "$(git rev-parse --show-toplevel)/tracked-runs"
HOOK
chmod +x "$repo_i/.beads/hooks/pre-push"
# An old provisioned wrapper, exactly the shape whose marker previously made re-provision skip repair.
cat > "$repo_i/.githooks/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
repo_root="$(git rev-parse --show-toplevel)"
if [ -x "$repo_root/.githooks/pre-push.custom" ]; then
  "$repo_root/.githooks/pre-push.custom" "$@" || exit $?
fi
"$repo_root/.githooks/pre-push" "$@"
HOOK
chmod +x "$repo_i/.githooks/pre-push"
cat > "$repo_i/.githooks/pre-push.custom" <<'HOOK'
#!/bin/sh
root="$(git rev-parse --show-toplevel)"
printf 'called\n' >> "$root/hook-runs"
n=$(wc -l < "$root/hook-runs")
[ "$n" -le 3 ] || { echo 'hook process bound exceeded' >&2; exit 91; }
HOOK
chmod +x "$repo_i/.githooks/pre-push.custom"
env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_i'
" >/dev/null 2>&1
printf 'fixture\n' > "$repo_i/fixture.txt"
git -C "$repo_i" add fixture.txt
git -C "$repo_i" -c core.hooksPath=/dev/null commit -q -m fixture
push_out=$(timeout -k 3 10 git -C "$repo_i" push -q origin main 2>&1); push_rc=$?
[ "$push_rc" -eq 0 ] && ok "13l1 local bare push completes with .githooks active" || bad "13l1 push failed" "rc=$push_rc $push_out"
run_count=$(wc -l < "$repo_i/hook-runs" 2>/dev/null || echo 0)
[ "$run_count" -eq 1 ] && ok "13l2 wrapper process count bounded to one" || bad "13l2 wrapper invoked $run_count times" "$push_out"
tracked_count=$(wc -l < "$repo_i/tracked-runs" 2>/dev/null || echo 0)
[ "$tracked_count" -eq 1 ] && ok "13l3 tracked Beads hook executes exactly once" || bad "13l3 tracked hook count $tracked_count" "$push_out"
has "$(< "$repo_i/.githooks/pre-push")" '.beads/hooks/pre-push' "13l3a wrapper delegates to tracked hook, not itself"
# The actual exposed VM had NO custom hook. Re-provisioning must not back up its old recursive
# wrapper into .custom, which would restore recursion before the new self-target guard runs.
rm -f "$repo_i/.githooks/pre-push.custom"
env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_i'
" >/dev/null 2>&1
[ ! -e "$repo_i/.githooks/pre-push.custom" ] && ok "13l3b old wrapper never copied into .custom" \
  || bad "13l3b recursive custom hook created" ""
# Even if a future path points back at the wrapper through a symlink, fail closed rather than re-exec.
ln -sf "$repo_i/.githooks/pre-push" "$repo_i/.beads/hooks/pre-push"
self_out=$(cd "$repo_i" && timeout -k 3 5 .githooks/pre-push 2>&1); self_rc=$?
[ "$self_rc" -eq 1 ] && ok "13l4 self-target is refused with bounded exit" || bad "13l4 self-target rc=$self_rc" "$self_out"
has "$self_out" "git-hook-wrapper-refused-self-execution" "13l5 self-target names the refusal"
rm -f "$repo_i/.beads/hooks/pre-push"
cat > "$repo_i/.beads/hooks/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
echo SHOULD-NOT-RUN
HOOK
chmod +x "$repo_i/.beads/hooks/pre-push"
chain_out=$(cd "$repo_i" && timeout -k 3 5 .githooks/pre-push 2>&1); chain_rc=$?
[ "$chain_rc" -eq 1 ] && ok "13l6 another provisioned wrapper is refused" || bad "13l6 delegate rc=$chain_rc" "$chain_out"
has "$chain_out" "git-hook-wrapper-refused-provisioned-delegate" "13l7 chain guard names refusal"
hasnt "$chain_out" "SHOULD-NOT-RUN" "13l8 provisioned delegate not executed"

# 13m: a REAL project hook in the active hooksPath is already what Git executes. Provision
# must not overwrite it with a wrapper (nor create an unexpected .custom chain).
repo_j="$ROOT/repo-j"
git init -q -b main "$repo_j"
mkdir -p "$repo_j/.githooks"
git -C "$repo_j" config core.hooksPath .githooks
cat > "$repo_j/.githooks/pre-push" <<'HOOK'
#!/bin/sh
printf 'real-hook\n' >> "$(git rev-parse --show-toplevel)/real-hook-runs"
HOOK
chmod +x "$repo_j/.githooks/pre-push"
original_hook=$(sha256sum "$repo_j/.githooks/pre-push" | cut -d' ' -f1)
env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_j'
" >/dev/null 2>&1
[ "$(sha256sum "$repo_j/.githooks/pre-push" | cut -d' ' -f1)" = "$original_hook" ] \
  && ok "13m real active project hook is not overwritten" || bad "13m project hook changed" ""

# 13n: voicebox after containment: tracked .beads/hooks is ACTIVE, but an old recursive
# provisioned wrapper still lives in .githooks. It must be repaired at SOURCE, while the
# tracked active hook remains byte-identical. A bounded custom hook prevents a fork storm
# even against the old implementation (fleet-nsfft).
repo_k="$ROOT/repo-k"; remote_k="$ROOT/repo-k.git"
git init -q --bare -b main "$remote_k"
git init -q -b main "$repo_k"
mkdir -p "$repo_k/.beads/hooks" "$repo_k/.githooks"
git -C "$repo_k" config user.name "Test Committer"
git -C "$repo_k" config user.email "test@example.com"
git -C "$repo_k" config core.hooksPath .githooks
git -C "$repo_k" remote add origin "$remote_k"
cat > "$repo_k/.beads/hooks/pre-push" <<'HOOK'
#!/bin/sh
printf 'tracked\n' >> "$(git rev-parse --show-toplevel)/tracked-runs"
HOOK
chmod +x "$repo_k/.beads/hooks/pre-push"
tracked_sha=$(sha256sum "$repo_k/.beads/hooks/pre-push" | cut -d' ' -f1)
cat > "$repo_k/.githooks/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
repo_root="$(git rev-parse --show-toplevel)"
if [ -x "$repo_root/.githooks/pre-push.custom" ]; then
  "$repo_root/.githooks/pre-push.custom" "$@" || exit $?
fi
"$repo_root/.githooks/pre-push" "$@"
HOOK
chmod +x "$repo_k/.githooks/pre-push"
cat > "$repo_k/.githooks/pre-push.custom" <<'HOOK'
#!/bin/sh
root="$(git rev-parse --show-toplevel)"
printf 'called\n' >> "$root/hook-runs"
[ "$(wc -l < "$root/hook-runs")" -le 3 ] || { echo DEPTH-GUARD-TRIPPED >&2; exit 91; }
HOOK
chmod +x "$repo_k/.githooks/pre-push.custom"
# Phase A: provision while .githooks is active. Repair the old recursive install safely.
env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_k'
" >/dev/null 2>&1
[ -x "$repo_k/.githooks/pre-push" ] && ok "13n1 active wrapper repaired and executable" || bad "13n1 active wrapper missing" ""
has "$(< "$repo_k/.githooks/pre-push")" '.beads/hooks/pre-push' "13n2 active wrapper delegates to tracked hook"
# Phase B: move core.hooksPath to the tracked Beads directory and re-provision.
# The old wrapper remains as evidence but cannot run; the active tracked hook is unchanged.
git -C "$repo_k" config core.hooksPath .beads/hooks
env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_k'
" >/dev/null 2>&1
[ ! -x "$repo_k/.githooks/pre-push" ] && ok "13n3 obsolete wrapper at path A cannot run" \
  || bad "13n3 obsolete wrapper still executable" ""
[ "$(sha256sum "$repo_k/.beads/hooks/pre-push" | cut -d' ' -f1)" = "$tracked_sha" ] \
  && ok "13n4 active tracked hook at path B is never overwritten" || bad "13n4 tracked hook overwritten" ""
# Keep the depth guard in place through the push: against the unfixed provisioner it
# caps the recursive chain at four processes instead of harming the test VM.
printf 'fixture\n' > "$repo_k/fixture.txt"
git -C "$repo_k" add fixture.txt
git -C "$repo_k" -c core.hooksPath=/dev/null commit -q -m fixture
push_out=$(timeout -k 3 10 git -C "$repo_k" push -q origin main 2>&1); push_rc=$?
[ "$push_rc" -eq 0 ] && ok "13n5 upgraded local bare push completes" || bad "13n5 push rc=$push_rc" "$push_out"
tracked_count=$(wc -l < "$repo_k/tracked-runs" 2>/dev/null || echo 0)
[ "$tracked_count" -eq 1 ] && ok "13n6 active tracked hook runs once" || bad "13n6 tracked count $tracked_count" "$push_out"
[ ! -e "$repo_k/hook-runs" ] && ok "13n7 obsolete wrapper never enters the push chain" \
  || bad "13n7 obsolete wrapper entered push chain" "$push_out"

# 13o: two source candidates: scripts/git-hooks wins, but core.hooksPath is .githooks,
# which contains OUR old self-recursive wrapper. Cover both a competing pre-push (b1)
# and a source containing ONLY a different hook (b2). In both, inspect the ACTIVE
# pre-push by marker rather than assuming the chosen candidate names it (fleet-ho56l).
for variant in b1 b2; do
  repo_l="$ROOT/repo-l-$variant"; remote_l="$ROOT/repo-l-$variant.git"
  git init -q --bare -b main "$remote_l"
  git init -q -b main "$repo_l"
  mkdir -p "$repo_l/scripts/git-hooks" "$repo_l/.githooks" "$repo_l/.beads/hooks"
  git -C "$repo_l" config user.name "Test Committer"
  git -C "$repo_l" config user.email "test@example.com"
  git -C "$repo_l" config core.hooksPath .githooks
  git -C "$repo_l" remote add origin "$remote_l"
  if [ "$variant" = b1 ]; then
    cat > "$repo_l/scripts/git-hooks/pre-push" <<'HOOK'
#!/bin/sh
printf 'genuine\n' >> "$(git rev-parse --show-toplevel)/genuine-runs"
HOOK
    chmod +x "$repo_l/scripts/git-hooks/pre-push"
  else
    cat > "$repo_l/scripts/git-hooks/commit-msg" <<'HOOK'
#!/bin/sh
exit 0
HOOK
    chmod +x "$repo_l/scripts/git-hooks/commit-msg"
  fi
  cat > "$repo_l/.beads/hooks/pre-push" <<'HOOK'
#!/bin/sh
printf 'tracked\n' >> "$(git rev-parse --show-toplevel)/tracked-runs"
HOOK
  chmod +x "$repo_l/.beads/hooks/pre-push"
  cat > "$repo_l/.githooks/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
repo_root="$(git rev-parse --show-toplevel)"
if [ -x "$repo_root/.githooks/pre-push.custom" ]; then
  "$repo_root/.githooks/pre-push.custom" "$@" || exit $?
fi
"$repo_root/.githooks/pre-push" "$@"
HOOK
  chmod +x "$repo_l/.githooks/pre-push"
  cat > "$repo_l/.githooks/pre-push.custom" <<'HOOK'
#!/bin/sh
root="$(git rev-parse --show-toplevel)"
printf 'called\n' >> "$root/hook-runs"
[ "$(wc -l < "$root/hook-runs")" -le 3 ] || { echo DEPTH-GUARD-TRIPPED >&2; exit 91; }
HOOK
  chmod +x "$repo_l/.githooks/pre-push.custom"
  env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
    $hooks_fn
    install_git_hooks '$repo_l'
  " >/dev/null 2>&1
  if [ "$variant" = b1 ]; then
    has "$(< "$repo_l/.githooks/pre-push")" 'scripts/git-hooks/pre-push' "13o-b1 repair preserves genuine project gate"
  else
    has "$(< "$repo_l/.githooks/pre-push")" '.beads/hooks/pre-push' "13o-b2 active old wrapper repaired with no competing pre-push"
  fi
  printf 'fixture\n' > "$repo_l/fixture.txt"
  git -C "$repo_l" add fixture.txt
  git -C "$repo_l" -c core.hooksPath=/dev/null commit -q -m fixture
  push_out=$(timeout -k 3 10 git -C "$repo_l" push -q origin main 2>&1); push_rc=$?
  [ "$push_rc" -eq 0 ] && ok "13o-$variant bounded local bare push completes" || bad "13o-$variant push rc=$push_rc" "$push_out"
  run_count=$(wc -l < "$repo_l/hook-runs" 2>/dev/null || echo 0)
  [ "$run_count" -eq 1 ] && ok "13o-$variant wrapper process count is one" || bad "13o-$variant wrapper ran $run_count times" "$push_out"
  if [ "$variant" = b1 ]; then
    genuine_count=$(wc -l < "$repo_l/genuine-runs" 2>/dev/null || echo 0)
    [ "$genuine_count" -eq 1 ] && ok "13o-b1 genuine project gate runs once" || bad "13o-b1 genuine runs $genuine_count" "$push_out"
  else
    tracked_count=$(wc -l < "$repo_l/tracked-runs" 2>/dev/null || echo 0)
    [ "$tracked_count" -eq 1 ] && ok "13o-b2 tracked hook runs once" || bad "13o-b2 tracked runs $tracked_count" "$push_out"
  fi
done

# 13p: upgrading a WORKING marker-bearing wrapper must never replace its genuine gate
# or turn the tracked .beads/hooks path into a self-target (fleet-5c4wa).
for active_dir in .beads/hooks .githooks; do
  repo_m="$ROOT/repo-m-${active_dir//\//-}"; remote_m="$repo_m.git"
  git init -q --bare -b main "$remote_m"
  git init -q -b main "$repo_m"
  mkdir -p "$repo_m/$active_dir" "$repo_m/scripts/git-hooks" "$repo_m/.beads/hooks"
  git -C "$repo_m" config user.name "Test Committer"
  git -C "$repo_m" config user.email "test@example.com"
  git -C "$repo_m" config core.hooksPath "$active_dir"
  git -C "$repo_m" remote add origin "$remote_m"
  cat > "$repo_m/scripts/git-hooks/pre-push" <<'HOOK'
#!/bin/sh
printf 'genuine\n' >> "$(git rev-parse --show-toplevel)/genuine-runs"
HOOK
  chmod +x "$repo_m/scripts/git-hooks/pre-push"
  if [ "$active_dir" = .githooks ]; then
    cat > "$repo_m/.beads/hooks/pre-push" <<'HOOK'
#!/bin/sh
printf 'tracked\n' >> "$(git rev-parse --show-toplevel)/tracked-runs"
HOOK
    chmod +x "$repo_m/.beads/hooks/pre-push"
  fi
  cat > "$repo_m/$active_dir/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
repo_root="$(git rev-parse --show-toplevel)"
hook_path="$repo_root/scripts/git-hooks/pre-push"
"$hook_path" "$@"
HOOK
  chmod +x "$repo_m/$active_dir/pre-push"
  working_sha=$(sha256sum "$repo_m/$active_dir/pre-push" | cut -d' ' -f1)
  env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
    $hooks_fn
    install_git_hooks '$repo_m'
  " >/dev/null 2>&1
  [ "$(sha256sum "$repo_m/$active_dir/pre-push" | cut -d' ' -f1)" = "$working_sha" ] \
    && ok "13p-$active_dir working wrapper unchanged" || bad "13p-$active_dir wrapper overwritten" ""
  printf 'fixture\n' > "$repo_m/fixture.txt"
  git -C "$repo_m" add fixture.txt
  git -C "$repo_m" -c core.hooksPath=/dev/null commit -q -m fixture
  push_out=$(timeout -k 3 10 git -C "$repo_m" push -q origin main 2>&1); push_rc=$?
  [ "$push_rc" -eq 0 ] && ok "13p-$active_dir local push still succeeds" || bad "13p-$active_dir push rc=$push_rc" "$push_out"
  genuine_count=$(wc -l < "$repo_m/genuine-runs" 2>/dev/null || echo 0)
  [ "$genuine_count" -eq 1 ] && ok "13p-$active_dir genuine gate preserved" || bad "13p-$active_dir genuine runs $genuine_count" "$push_out"
done

# 13q: the same marker-based repair covers commit-msg, not just pre-push. An old
# recursive wrapper has a bounded custom guard even on the unfixed provisioner.
repo_q="$ROOT/repo-q"
git init -q -b main "$repo_q"
mkdir -p "$repo_q/.githooks" "$repo_q/scripts/git-hooks"
git -C "$repo_q" config user.name "Test Committer"
git -C "$repo_q" config user.email "test@example.com"
git -C "$repo_q" config core.hooksPath .githooks
cat > "$repo_q/scripts/git-hooks/commit-msg" <<'HOOK'
#!/bin/sh
printf 'genuine\n' >> "$(git rev-parse --show-toplevel)/genuine-runs"
HOOK
chmod +x "$repo_q/scripts/git-hooks/commit-msg"
cat > "$repo_q/.githooks/commit-msg" <<'HOOK'
#!/bin/sh
# repo hook (commit-msg) installed by provision.sh
repo_root="$(git rev-parse --show-toplevel)"
if [ -x "$repo_root/.githooks/commit-msg.custom" ]; then
  "$repo_root/.githooks/commit-msg.custom" "$@" || exit $?
fi
"$repo_root/.githooks/commit-msg" "$@"
HOOK
chmod +x "$repo_q/.githooks/commit-msg"
cat > "$repo_q/.githooks/commit-msg.custom" <<'HOOK'
#!/bin/sh
root="$(git rev-parse --show-toplevel)"
printf 'called\n' >> "$root/hook-runs"
[ "$(wc -l < "$root/hook-runs")" -le 3 ] || { echo DEPTH-GUARD-TRIPPED >&2; exit 91; }
HOOK
chmod +x "$repo_q/.githooks/commit-msg.custom"
env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_q'
" >/dev/null 2>&1
printf 'fixture\n' > "$repo_q/fixture.txt"
git -C "$repo_q" add fixture.txt
commit_out=$(timeout -k 3 10 git -C "$repo_q" commit -q -m fixture 2>&1); commit_rc=$?
[ "$commit_rc" -eq 0 ] && ok "13q1 bounded git commit completes" || bad "13q1 commit rc=$commit_rc" "$commit_out"
run_count=$(wc -l < "$repo_q/hook-runs" 2>/dev/null || echo 0)
[ "$run_count" -eq 1 ] && ok "13q2 commit wrapper process count one" || bad "13q2 wrapper ran $run_count times" "$commit_out"
genuine_count=$(wc -l < "$repo_q/genuine-runs" 2>/dev/null || echo 0)
[ "$genuine_count" -eq 1 ] && ok "13q3 genuine commit-msg runs once" || bad "13q3 genuine runs $genuine_count" "$commit_out"

# 13r: the delegate the installer chooses must be a GATE, not another provisioned wrapper (fleet-jdu7f).
# REACHABLE PRE-STATE, built from the shapes this code itself writes: the tracked Beads hook IS a provisioned
# marker wrapper (what provision.sh writes when core.hooksPath points at .beads/hooks) while the ACTIVE path holds
# the pre-758vk self-recursive artifact (what the pre-2eb4b05 provisioner, or a repo's own hook installer, leaves).
# MEASURED on origin/main before the fix, on a pre-state built by the real pre-758vk provisioner: the installer
# wrote .githooks/pre-push delegating to the wrapper at .beads/hooks/pre-push, whose runtime guard then refused
# EVERY push (rc=1, git-hook-wrapper-refused-provisioned-delegate) and ran no gate at all - and provisioning
# printed nothing about it. A delegate must therefore be a gate, not merely a file that exists.
repo_r="$ROOT/repo-r"; remote_r="$ROOT/repo-r.git"
git init -q --bare -b main "$remote_r"
git init -q -b main "$repo_r"
mkdir -p "$repo_r/.githooks" "$repo_r/.beads/hooks"
git -C "$repo_r" config user.name "Test Committer"
git -C "$repo_r" config user.email "test@example.com"
git -C "$repo_r" config core.hooksPath .githooks
git -C "$repo_r" remote add origin "$remote_r"
cat > "$repo_r/.beads/hooks/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
hook_dir="$(cd "$(dirname "$0")" && pwd)"
canonical_root="$(git rev-parse --show-toplevel)"
repo_root="$(git rev-parse --show-toplevel 2>/dev/null || echo "$canonical_root")"
hook_path="$repo_root/.githooks/pre-push"
[ -x "$hook_path" ] || hook_path="$canonical_root/.githooks/pre-push"
if [ -x "$hook_path" ]; then
  self_path=$(readlink -f "$0")
  target_path=$(readlink -f "$hook_path")
  if [ -z "$self_path" ] || [ -z "$target_path" ] || [ "$self_path" = "$target_path" ]; then
    echo git-hook-wrapper-refused-self-execution >&2; exit 1
  fi
  if grep -qF "# repo hook (pre-push) installed by provision.sh" "$hook_path"; then
    echo git-hook-wrapper-refused-provisioned-delegate >&2; exit 1
  fi
  "$hook_path" "$@" || exit $?
fi
HOOK
chmod +x "$repo_r/.beads/hooks/pre-push"
cat > "$repo_r/.githooks/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
hook_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(git rev-parse --show-toplevel 2>/dev/null || echo "$hook_dir")"
hook_path="$repo_root/.githooks/pre-push"
[ -x "$hook_path" ] && { "$hook_path" "$@"; exit $?; }
HOOK
chmod +x "$repo_r/.githooks/pre-push"
install_r_out=$(env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_r'
" 2>&1)
body_r=$(cat "$repo_r/.githooks/pre-push")
grep -qF 'hook_path="$repo_root/.beads/hooks/pre-push"' <<<"$body_r" \
  && bad "13r1 the written hook does not delegate to the provisioned wrapper" "it delegates to a wrapper, whose guard refuses every push" \
  || ok "13r1 the written hook does not delegate to the provisioned wrapper"
[ -x "$repo_r/.githooks/pre-push" ] \
  && bad "13r2 nothing is armed that would refuse every push" "still executable" \
  || ok "13r2 the recursive artifact is neutralised, not armed"
has "$install_r_out" "git hook DISABLED: $repo_r/.githooks/pre-push" "13r3 provisioning named the hook it disabled and why"
warn_count_r=$(grep -c "git hook DISABLED: $repo_r/.githooks/pre-push" <<<"$install_r_out" || true)
[ "$warn_count_r" -eq 1 ] && ok "13r4 exactly one warning for that hook (a duplicate is noise)" || bad "13r4 warning count=$warn_count_r" "$install_r_out"
printf 'fixture\n' > "$repo_r/fixture.txt"
git -C "$repo_r" add fixture.txt
git -C "$repo_r" -c core.hooksPath=/dev/null commit -q -m fixture
push_r_out=$( (ulimit -u 512; cd "$repo_r" && timeout -k 3 20 nice -n 10 git push -q origin main) 2>&1 ); push_r_rc=$?
[ "$push_r_rc" -eq 0 ] && ok "13r5 pushes work again after the repair" || bad "13r5 push rc=$push_r_rc" "$push_r_out"
hasnt "$push_r_out" "git-hook-wrapper-refused-provisioned-delegate" "13r6 no refused-delegate message from the push"

# 13s: CONTROL for 13r - with a GENUINE tracked Beads hook the installer must STILL delegate to it and the gate
# must RUN. Without this row the fix could be "never delegate to the tracked directory", which would drop real
# gates; this is the same fixture with only the delegate's provenance changed.
repo_s="$ROOT/repo-s"; remote_s="$ROOT/repo-s.git"
git init -q --bare -b main "$remote_s"
git init -q -b main "$repo_s"
mkdir -p "$repo_s/.githooks" "$repo_s/.beads/hooks"
git -C "$repo_s" config user.name "Test Committer"
git -C "$repo_s" config user.email "test@example.com"
git -C "$repo_s" config core.hooksPath .githooks
git -C "$repo_s" remote add origin "$remote_s"
cat > "$repo_s/.beads/hooks/pre-push" <<'HOOK'
#!/bin/sh
printf 'tracked\n' >> "$(git rev-parse --show-toplevel)/tracked-runs"
HOOK
chmod +x "$repo_s/.beads/hooks/pre-push"
cp "$repo_r/.githooks/pre-push" "$repo_s/.githooks/pre-push" 2>/dev/null || true
cat > "$repo_s/.githooks/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
hook_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(git rev-parse --show-toplevel 2>/dev/null || echo "$hook_dir")"
hook_path="$repo_root/.githooks/pre-push"
[ -x "$hook_path" ] && { "$hook_path" "$@"; exit $?; }
HOOK
chmod +x "$repo_s/.githooks/pre-push"
install_s_out=$(env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_s'
" 2>&1)
body_s=$(cat "$repo_s/.githooks/pre-push")
has "$body_s" 'hook_path="$repo_root/.beads/hooks/pre-push"' "13s1 a genuine tracked gate is still the delegate"
hasnt "$install_s_out" "git hook DISABLED" "13s2 nothing was disabled when the delegate is a real gate"
printf 'fixture\n' > "$repo_s/fixture.txt"
git -C "$repo_s" add fixture.txt
git -C "$repo_s" -c core.hooksPath=/dev/null commit -q -m fixture
push_s_out=$( (ulimit -u 512; cd "$repo_s" && timeout -k 3 20 nice -n 10 git push -q origin main) 2>&1 ); push_s_rc=$?
[ "$push_s_rc" -eq 0 ] && ok "13s3 the push succeeds" || bad "13s3 push rc=$push_s_rc" "$push_s_out"
tracked_s=$(wc -l < "$repo_s/tracked-runs" 2>/dev/null || echo 0)
[ "$tracked_s" -eq 1 ] && ok "13s4 the genuine tracked gate RAN exactly once" || bad "13s4 tracked gate ran $tracked_s time(s)" "$push_s_out"

# 13t: THE MIGRATION CASE (fleet-ej3w5). 13r/13s are about what the installer WRITES; this is about an artifact the
# OLD installer already WROTE. An ACTIVE wrapper that delegates to another provisioned wrapper is not
# self-referential, so the early exits ("an active wrapper that already delegates elsewhere", "working installed
# wrappers already run correctly") used to preserve it - and every push stayed refused. Measured on origin/main
# AND on the first version of this fix: re-provisioning printed nothing, the stale wrapper stayed executable, and
# the push remained rc=1 with git-hook-wrapper-refused-provisioned-delegate. A stale artefact the upgrade path
# does not clean is the bug one provision later.
repo_t="$ROOT/repo-t"; remote_t="$ROOT/repo-t.git"
git init -q --bare -b main "$remote_t"
git init -q -b main "$repo_t"
mkdir -p "$repo_t/.githooks" "$repo_t/.beads/hooks"
git -C "$repo_t" config user.name "Test Committer"
git -C "$repo_t" config user.email "test@example.com"
git -C "$repo_t" config core.hooksPath .githooks
git -C "$repo_t" remote add origin "$remote_t"
cat > "$repo_t/.beads/hooks/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
repo_root="$(git rev-parse --show-toplevel 2>/dev/null || echo "$PWD")"
hook_path="$repo_root/.githooks/pre-push"
[ -x "$hook_path" ] && { "$hook_path" "$@"; exit $?; }
HOOK
chmod +x "$repo_t/.beads/hooks/pre-push"
cat > "$repo_t/.githooks/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
hook_dir="$(cd "$(dirname "$0")" && pwd)"
canonical_root="$(git rev-parse --show-toplevel)"
repo_root="$(git rev-parse --show-toplevel 2>/dev/null || echo "$canonical_root")"
hook_path="$repo_root/.beads/hooks/pre-push"
[ -x "$hook_path" ] || hook_path="$canonical_root/.beads/hooks/pre-push"
if [ -x "$hook_path" ]; then
  self_path=$(readlink -f "$0")
  target_path=$(readlink -f "$hook_path")
  if [ -z "$self_path" ] || [ -z "$target_path" ] || [ "$self_path" = "$target_path" ]; then
    echo git-hook-wrapper-refused-self-execution >&2; exit 1
  fi
  if grep -qF "# repo hook (pre-push) installed by provision.sh" "$hook_path"; then
    echo git-hook-wrapper-refused-provisioned-delegate >&2; exit 1
  fi
  "$hook_path" "$@" || exit $?
fi
HOOK
chmod +x "$repo_t/.githooks/pre-push"
install_t_out=$(env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_t'
" 2>&1)
[ -x "$repo_t/.githooks/pre-push" ] \
  && bad "13t1 the armed stale wrapper is disarmed by re-provisioning" "still executable" \
  || ok "13t1 the armed stale wrapper is disarmed by re-provisioning"
warn_count_t=$(grep -c "git hook DISABLED: $repo_t/.githooks/pre-push" <<<"$install_t_out" || true)
[ "$warn_count_t" -eq 1 ] && ok "13t2 re-provisioning reported it once, with the same wording as 13r" || bad "13t2 warning count=$warn_count_t" "$install_t_out"
printf 'fixture\n' > "$repo_t/fixture.txt"
git -C "$repo_t" add fixture.txt
git -C "$repo_t" -c core.hooksPath=/dev/null commit -q -m fixture
push_t_out=$( (ulimit -u 512; cd "$repo_t" && timeout -k 3 20 nice -n 10 git push -q origin main) 2>&1 ); push_t_rc=$?
[ "$push_t_rc" -eq 0 ] && ok "13t3 pushes work again on a VM the old installer had already broken" || bad "13t3 push rc=$push_t_rc" "$push_t_out"
hasnt "$push_t_out" "git-hook-wrapper-refused-provisioned-delegate" "13t4 no refused-delegate message from the push"

# 13u: THE FALSIFIER FOR 13t (coord, fleet-ej3w5): the migration must not disarm a GENUINE delegate. This wrapper's
# delegate is a real gate, so it is WORKING: re-provisioning must leave it armed, still pointing at the gate, and
# the gate must still RUN. Without this row the cleanup could disable a working chain, which is worse than the bug.
repo_u="$ROOT/repo-u"; remote_u="$ROOT/repo-u.git"
git init -q --bare -b main "$remote_u"
git init -q -b main "$repo_u"
mkdir -p "$repo_u/.githooks" "$repo_u/.beads/hooks"
git -C "$repo_u" config user.name "Test Committer"
git -C "$repo_u" config user.email "test@example.com"
git -C "$repo_u" config core.hooksPath .githooks
git -C "$repo_u" remote add origin "$remote_u"
cat > "$repo_u/.beads/hooks/pre-push" <<'HOOK'
#!/bin/sh
printf 'tracked\n' >> "$(git rev-parse --show-toplevel)/tracked-runs"
HOOK
chmod +x "$repo_u/.beads/hooks/pre-push"
cat > "$repo_u/.githooks/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
canonical_root="$(git rev-parse --show-toplevel)"
repo_root="$(git rev-parse --show-toplevel 2>/dev/null || echo "$canonical_root")"
hook_path="$repo_root/.beads/hooks/pre-push"
[ -x "$hook_path" ] || hook_path="$canonical_root/.beads/hooks/pre-push"
if [ -x "$hook_path" ]; then
  self_path=$(readlink -f "$0")
  target_path=$(readlink -f "$hook_path")
  if [ -z "$self_path" ] || [ -z "$target_path" ] || [ "$self_path" = "$target_path" ]; then
    echo git-hook-wrapper-refused-self-execution >&2; exit 1
  fi
  if grep -qF "# repo hook (pre-push) installed by provision.sh" "$hook_path"; then
    echo git-hook-wrapper-refused-provisioned-delegate >&2; exit 1
  fi
  "$hook_path" "$@" || exit $?
fi
HOOK
chmod +x "$repo_u/.githooks/pre-push"
install_u_out=$(env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_u'
" 2>&1)
[ -x "$repo_u/.githooks/pre-push" ] && ok "13u1 a working wrapper is still armed" || bad "13u1 a working wrapper was disarmed" "$install_u_out"
has "$(cat "$repo_u/.githooks/pre-push")" 'hook_path="$repo_root/.beads/hooks/pre-push"' "13u2 still delegating to the genuine gate"
hasnt "$install_u_out" "git hook DISABLED: $repo_u/.githooks/pre-push" "13u3 nothing was reported as disabled"
printf 'fixture\n' > "$repo_u/fixture.txt"
git -C "$repo_u" add fixture.txt
git -C "$repo_u" -c core.hooksPath=/dev/null commit -q -m fixture
push_u_out=$( (ulimit -u 512; cd "$repo_u" && timeout -k 3 20 nice -n 10 git push -q origin main) 2>&1 ); push_u_rc=$?
[ "$push_u_rc" -eq 0 ] && ok "13u4 the push succeeds" || bad "13u4 push rc=$push_u_rc" "$push_u_out"
tracked_u=$(wc -l < "$repo_u/tracked-runs" 2>/dev/null || echo 0)
[ "$tracked_u" -eq 1 ] && ok "13u5 the genuine gate still RAN exactly once" || bad "13u5 gate ran $tracked_u time(s)" "$push_u_out"

# 13v: a provisioned hook left at a path core.hooksPath no longer points at is disarmed, and that used to be SILENT.
# It is the same remedy region (a hook disabled by provisioning), so it reports with its own wording.
repo_v="$ROOT/repo-v"
git init -q -b main "$repo_v"
mkdir -p "$repo_v/.githooks" "$repo_v/.beads/hooks"
git -C "$repo_v" config core.hooksPath .beads/hooks
cat > "$repo_v/.githooks/pre-push" <<'HOOK'
#!/bin/sh
# repo hook (pre-push) installed by provision.sh
repo_root="$(git rev-parse --show-toplevel 2>/dev/null || echo "$PWD")"
hook_path="$repo_root/.githooks/pre-push"
[ -x "$hook_path" ] && { "$hook_path" "$@"; exit $?; }
HOOK
chmod +x "$repo_v/.githooks/pre-push"
install_v_out=$(env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $hooks_fn
  install_git_hooks '$repo_v'
" 2>&1)
[ -x "$repo_v/.githooks/pre-push" ] \
  && bad "13v1 the obsolete hook at the moved path is disarmed" "still executable" \
  || ok "13v1 the obsolete hook at the moved path is disarmed"
has "$install_v_out" "git hook disarmed: $repo_v/.githooks/pre-push" "13v2 ...and said so instead of being silent"

# Test 14: beads initialization does not dirty canonical checkout or create unpushed commits (fleet-jpz)
echo "14. beads initialization does not dirty canonical checkout or create unpushed commits (fleet-jpz)"
beads_fn=$(sed -n '/^setup_canonical_beads() {/,/^}/p' "$PROVISION")

repo_origin="$ROOT/repo-origin.git"
git init --bare -q -b main "$repo_origin"

canon="$ROOT/canon-repo"
git clone -q "$repo_origin" "$canon" 2>/dev/null
git -C "$canon" config user.name "Test Committer"
git -C "$canon" config user.email "test@example.com"
echo "dist/" > "$canon/.gitignore"
echo "# Project AGENTS" > "$canon/AGENTS.md"
echo "legitimate user database" > "$canon/user.db"
git -C "$canon" add .gitignore AGENTS.md user.db
git -C "$canon" commit -q -m "Initial upstream commit"
git -C "$canon" push -q origin main

mkdir -p "$HOME/.fleet" "$HOME/.local/bin"
for cand_bd in "/home/exedev/.local/bin/bd" "$HOME/../.local/bin/bd" "$HERE/bin/bd"; do
  if [ -x "$cand_bd" ] && ! grep -q "FLEET_BD_LOCKED" "$cand_bd" 2>/dev/null; then
    ln -sf "$cand_bd" "$HOME/.local/bin/bd"
    break
  fi
done

# Pre-existing user edit to .gitignore before beads init
echo "user-custom-rule/" >> "$canon/.gitignore"

# Execute setup_canonical_beads function directly from provision.sh
rc_beads=0
env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $beads_fn
  setup_canonical_beads '$canon'
" >/dev/null 2>&1 || rc_beads=$?
[ "$rc_beads" -eq 0 ] && ok "14a setup_canonical_beads function executed successfully" || bad "14a setup_canonical_beads failed: rc $rc_beads" ""

# Assert beads database is initialized and functional
rc_status=0
( cd "$canon" && timeout 30 bd status >/dev/null 2>&1 ) || rc_status=$?
[ "$rc_status" -eq 0 ] && ok "14b beads database successfully initialized and responsive" || bad "14b bd status failed: rc $rc_status" ""

# Assert user-authored pre-init edit is preserved without being discarded
canon_gi=$(cat "$canon/.gitignore" 2>/dev/null || true)
has "$canon_gi" "user-custom-rule/" "14c user pre-existing edit to .gitignore preserved"

# Revert user test edit so working tree is clean for subsequent checks
git -C "$canon" checkout -- .gitignore >/dev/null 2>&1 || true
canon_status=$(git -C "$canon" status --porcelain)
[ -z "$canon_status" ] && ok "14d canonical checkout working tree is clean after bd init" || bad "14d canonical checkout has uncommitted dirt: $canon_status" ""

canon_ahead=$(git -C "$canon" rev-list --count origin/main..HEAD)
[ "$canon_ahead" -eq 0 ] && ok "14e canonical checkout has 0 unpushed commits ahead of origin/main" || bad "14e canonical checkout is $canon_ahead commit(s) ahead" ""

canon_exclude=$(cat "$canon/.git/info/exclude" 2>/dev/null || true)
has "$canon_exclude" ".beads/" "14f1 .beads/ in .git/info/exclude"
has "$canon_exclude" ".dolt/" "14f2 .dolt/ in .git/info/exclude"
hasnt "$canon_exclude" "*.db" "14f3 broad *.db not in .git/info/exclude (preserves legitimate project files)"

# Test 14g: unpushed commits on HEAD are rescued to fleet/rescued-* pointing to exact displaced commit
echo "extra" > "$canon/extra.txt"
git -C "$canon" add extra.txt
git -C "$canon" commit -q -m "Local unpushed commit"
displaced_sha=$(git -C "$canon" rev-parse HEAD)

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $beads_fn
  setup_canonical_beads '$canon'
" >/dev/null 2>&1

rescued_branch=$(git -C "$canon" branch --list 'fleet/rescued-*' | tr -d ' *' | head -n1)
[ -n "$rescued_branch" ] && ok "14g1 local unpushed commits saved to fleet/rescued-* branch before reset" || bad "14g1 rescued branch missing" ""
rescued_sha=$(git -C "$canon" rev-parse "$rescued_branch" 2>/dev/null || true)
[ "$rescued_sha" = "$displaced_sha" ] && ok "14g2 rescued branch points to exact displaced commit SHA" || bad "14g2 rescued sha mismatch: $rescued_sha vs $displaced_sha" ""
canon_ahead_after=$(git -C "$canon" rev-list --count origin/main..HEAD)
[ "$canon_ahead_after" -eq 0 ] && ok "14g3 canonical HEAD reset to origin/main after rescuing commits" || bad "14g3 canonical HEAD still $canon_ahead_after ahead" ""

# Test 14h: reset is refused when working tree has unrelated tracked dirt
echo "extra2" > "$canon/extra2.txt"
git -C "$canon" add extra2.txt
git -C "$canon" commit -q -m "Second unpushed commit"
echo "uncommitted tracked dirt" >> "$canon/AGENTS.md"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $beads_fn
  setup_canonical_beads '$canon'
" >/dev/null 2>&1

agents_dirt=$(cat "$canon/AGENTS.md")
has "$agents_dirt" "uncommitted tracked dirt" "14h uncommitted working tree changes preserved and not destroyed by reset"

# Revert test dirt and reset commit for 14i
git -C "$canon" checkout -- AGENTS.md >/dev/null 2>&1 || true
git -C "$canon" reset -q --hard origin/main >/dev/null 2>&1 || true

# Test 14i: reset is refused when canonical checkout is on a non-default branch
git -C "$canon" checkout -q -b feature
echo "feature work" > "$canon/feature.txt"
git -C "$canon" add feature.txt
git -C "$canon" commit -q -m "Feature commit"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $beads_fn
  setup_canonical_beads '$canon'
" >/dev/null 2>&1

canon_cur_branch=$(git -C "$canon" rev-parse --abbrev-ref HEAD)
[ "$canon_cur_branch" = "feature" ] && ok "14i1 non-default branch checkout preserved" || bad "14i1 branch switched: $canon_cur_branch" ""
feature_ahead=$(git -C "$canon" rev-list --count origin/main..HEAD)
[ "$feature_ahead" -eq 1 ] && ok "14i2 non-default branch HEAD not reset to origin/main" || bad "14i2 feature branch displaced" ""

# Switch back to default branch
git -C "$canon" checkout -q main

# Test 14j: tracked .beads changes are saved to a rescue patch file before reset
mkdir -p "$canon/.beads"
echo "custom: config" > "$canon/.beads/test-tracked.yaml"
git -C "$canon" add -f .beads/test-tracked.yaml
git -C "$canon" commit -q -m "Tracked beads file"
git -C "$canon" push -q origin main

# Modify the tracked .beads file and add an unpushed commit
echo "churn: update" >> "$canon/.beads/test-tracked.yaml"
echo "another commit" > "$canon/another.txt"
git -C "$canon" add another.txt
git -C "$canon" commit -q -m "Another unpushed commit"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $beads_fn
  setup_canonical_beads '$canon'
" >/dev/null 2>&1

beads_patches=$(find "$HOME/.fleet" -name 'rescued-*.beads.patch' 2>/dev/null)
[ -n "$beads_patches" ] && ok "14j1 tracked .beads changes saved to rescued-*.beads.patch" || bad "14j1 rescue patch missing" ""
has "$(cat $beads_patches 2>/dev/null || true)" "churn: update" "14j2 rescue patch contains tracked .beads churn"

# Test 14k: reset is aborted when saving tracker-local .beads patch fails
echo "more churn" >> "$canon/.beads/test-tracked.yaml"
echo "another commit 2" > "$canon/another2.txt"
git -C "$canon" add another2.txt
git -C "$canon" commit -q -m "Another unpushed commit 2"
canon_ahead_before=$(git -C "$canon" rev-list --count origin/main..HEAD)

# Stub git in subshell so diff fails, simulating patch write failure
env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $beads_fn
  git() {
    if [ \"\$1\" = \"diff\" ]; then
      return 1
    fi
    command git \"\$@\"
  }
  setup_canonical_beads '$canon'
" >/dev/null 2>&1 || true

canon_ahead_after_fail=$(git -C "$canon" rev-list --count origin/main..HEAD)
[ "$canon_ahead_after_fail" -eq "$canon_ahead_before" ] && ok "14k1 reset aborted when rescue patch destination unwritable" || bad "14k1 reset proceeded despite patch write failure: ahead $canon_ahead_after_fail vs $canon_ahead_before" ""
canon_beads_dirt=$(git -C "$canon" status --porcelain -- .beads)
[ -n "$canon_beads_dirt" ] && ok "14k2 tracked .beads dirt preserved when patch write fails" || bad "14k2 tracked .beads dirt lost" ""

# Test 14l: backup failure aborts setup before bd init without discarding edits
repo_l="$ROOT/repo-l.git"
git init --bare -q -b main "$repo_l"
canon_l="$ROOT/canon-l"
git clone -q "$repo_l" "$canon_l" 2>/dev/null
git -C "$canon_l" config user.name "Test Committer"
git -C "$canon_l" config user.email "test@example.com"
echo "tracked agents" > "$canon_l/AGENTS.md"
git -C "$canon_l" add AGENTS.md
git -C "$canon_l" commit -q -m "Initial commit"
git -C "$canon_l" push -q origin main

# User has uncommitted edit to AGENTS.md
echo "user edit that must not be discarded" > "$canon_l/AGENTS.md"

rc_backup_fail=0
env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $beads_fn
  # Stub cp to fail
  cp() { return 1; }
  setup_canonical_beads '$canon_l'
" >/dev/null 2>&1 || rc_backup_fail=$?

[ "$rc_backup_fail" -ne 0 ] && ok "14l1 backup failure aborts setup_canonical_beads" || bad "14l1 setup succeeded despite backup failure" ""
[ ! -d "$canon_l/.beads" ] && ok "14l2 bd init skipped when backup fails" || bad "14l2 bd init executed despite backup failure" ""
has "$(cat "$canon_l/AGENTS.md" 2>/dev/null || true)" "user edit that must not be discarded" "14l3 user edits preserved when backup fails"

# Test 14m: reset is refused when untracked non-beads files exist (preventing collision/overwrite)
repo_m="$ROOT/repo-m.git"
git init --bare -q -b main "$repo_m"
canon_m="$ROOT/canon-m"
git clone -q "$repo_m" "$canon_m" 2>/dev/null
git -C "$canon_m" config user.name "Test Committer"
git -C "$canon_m" config user.email "test@example.com"
echo "initial file" > "$canon_m/file_to_delete.txt"
git -C "$canon_m" add file_to_delete.txt
git -C "$canon_m" commit -q -m "Initial commit"
git -C "$canon_m" push -q origin main

# Delete tracked file and commit locally
git -C "$canon_m" rm -q file_to_delete.txt
git -C "$canon_m" commit -q -m "Commit deleting file"

# User creates new untracked file at the deleted path
echo "untracked replacement content" > "$canon_m/file_to_delete.txt"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $beads_fn
  setup_canonical_beads '$canon_m'
" >/dev/null 2>&1 || true

untracked_content=$(cat "$canon_m/file_to_delete.txt" 2>/dev/null || true)
has "$untracked_content" "untracked replacement content" "14m1 untracked file preserved and not overwritten by reset"
m_ahead=$(git -C "$canon_m" rev-list --count origin/main..HEAD)
[ "$m_ahead" -eq 1 ] && ok "14m2 reset refused when untracked file exists" || bad "14m2 reset executed despite untracked file: ahead is $m_ahead" ""

# Test 14n: reset is refused when an ignored local file occupies a path tracked by reset target
repo_n="$ROOT/repo-n.git"
git init --bare -q -b main "$repo_n"
canon_n="$ROOT/canon-n"
git clone -q "$repo_n" "$canon_n" 2>/dev/null
git -C "$canon_n" config user.name "Test Committer"
git -C "$canon_n" config user.email "test@example.com"
echo "*.db" > "$canon_n/.gitignore"
echo "initial database content" > "$canon_n/file.db"
git -C "$canon_n" add -f file.db
git -C "$canon_n" add .gitignore
git -C "$canon_n" commit -q -m "Initial commit with db and gitignore"
git -C "$canon_n" push -q origin main

# Delete tracked file and commit locally
git -C "$canon_n" rm -q file.db
git -C "$canon_n" commit -q -m "Commit deleting file.db"

# User creates new ignored file.db
echo "new ignored user database content" > "$canon_n/file.db"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $beads_fn
  setup_canonical_beads '$canon_n'
" >/dev/null 2>&1 || true

ignored_content=$(cat "$canon_n/file.db" 2>/dev/null || true)
has "$ignored_content" "new ignored user database content" "14n1 ignored file preserved and not overwritten by reset"
n_ahead=$(git -C "$canon_n" rev-list --count origin/main..HEAD)
[ "$n_ahead" -eq 1 ] && ok "14n2 reset refused when ignored file collides with reset target" || bad "14n2 reset executed despite ignored file collision: ahead is $n_ahead" ""

# Test 14o: reset is refused when an ignored file with unusual/tab pathname collides with reset target
repo_o="$ROOT/repo-o.git"
git init --bare -q -b main "$repo_o"
canon_o="$ROOT/canon-o"
git clone -q "$repo_o" "$canon_o" 2>/dev/null
git -C "$canon_o" config user.name "Test Committer"
git -C "$canon_o" config user.email "test@example.com"
echo "*.db" > "$canon_o/.gitignore"
printf "tab db initial\n" > "$canon_o/file"$'\t'"tab.db"
git -C "$canon_o" add -f "file"$'\t'"tab.db"
git -C "$canon_o" add .gitignore
git -C "$canon_o" commit -q -m "Initial commit with tab filename"
git -C "$canon_o" push -q origin main

# Delete tracked file and commit locally
git -C "$canon_o" rm -q "file"$'\t'"tab.db"
git -C "$canon_o" commit -q -m "Commit deleting tab filename"

# User creates new ignored file with tab in pathname
printf "new user tab db content\n" > "$canon_o/file"$'\t'"tab.db"

env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  $beads_fn
  setup_canonical_beads '$canon_o'
" >/dev/null 2>&1 || true

tab_content=$(cat "$canon_o/file"$'\t'"tab.db" 2>/dev/null || true)
has "$tab_content" "new user tab db content" "14o1 ignored file with tab in name preserved"
o_ahead=$(git -C "$canon_o" rev-list --count origin/main..HEAD)
[ "$o_ahead" -eq 1 ] && ok "14o2 reset refused when ignored file with tab in name collides with reset target" || bad "14o2 reset executed despite tab collision: ahead is $o_ahead" ""

# 15: tool-pin generation with --lookup-path and verification (fleet-lqta)
echo "15. tool-pin generation with --lookup-path and verification (fleet-lqta)"
has "$(grep 'generate-tool-pins.sh' "$PROVISION")" '--lookup-path "$HOME/.local/bin:$HOME/.local/pi"' "15a provision invokes generate-tool-pins.sh with --lookup-path"

vpins_fn=$(sed -n '/^verify_tool_pins() {/,/^}/p' "$PROVISION")

MOCK_PINS_DIR="$ROOT/mock-pins-test"
mkdir -p "$MOCK_PINS_DIR"
cat > "$MOCK_PINS_DIR/tools.yaml" << 'SPEC'
bwrap:
gh:
bd:
git:
semgrep:
gitleaks:
node:
npm:
npx:
pi:
claude:
agentapi:
deepseek:
SPEC

# Complete pins file with all installed tools pinned
cat > "$MOCK_PINS_DIR/tools.pins.valid.yaml" << 'PINS'
bwrap:
  path: /usr/bin/bwrap
  sha256: e318903862396f96de3df57264e0158682b952fd3fb53ac23d876413e7b30f71
gh:
  path: /usr/local/bin/gh
  sha256: ea857a3f0f7d4276cf5848b236542c5048e2eaa7bdd1b6ddec238f8793e74bff
bd:
  path: /home/exedev/.local/bin/bd
  sha256: fb387d28410390eb9f0ef81f242a0c789c632f0024f58fe6a8b02d3f06ea20ef
git:
  path: /usr/bin/git
  sha256: 2a8c18fbf43da9f692d75474c72bea9dfd796c260b0f3dfe456376abc3bbd668
# semgrep: not found in the pinned lookup dirs — no pin
# gitleaks: not found in the pinned lookup dirs — no pin
node:
  path: /usr/bin/node
  sha256: ab9c8eecf9f82d6693cdc3accced17034065c8d96213b0aa76a7e803d20ae1da
npm:
  path: /usr/bin/npm
  sha256: 8e5f6f3429f8cdbe693cdc29904e9d5a7b127a494bd15c804bd54c7403bfcbe7
npx:
  path: /usr/bin/npx
  sha256: 237adf8f3747cad8b9b62fcfd0d9c8d509a64e550337707f55100afcb79e8900
pi:
  path: /home/exedev/.local/bin/pi
  sha256: 3e8177cb94d6b4577f3626f9400d80c92d991867400c21a779784f5bee9b9925
claude:
  path: /usr/local/bin/claude
  sha256: 1859583ce32920595c61ef868bee52e1b1594f7486db209935e01f1e5e804ae2
# agentapi: not found in the pinned lookup dirs — no pin
# deepseek: not found in the pinned lookup dirs — no pin
PINS

# Stale pins file where pi is missing (unpinned)
grep -v -E '^(pi:|\s+path:\s*/home/exedev/\.local/bin/pi|\s+sha256:\s*3e81)' "$MOCK_PINS_DIR/tools.pins.valid.yaml" > "$MOCK_PINS_DIR/tools.pins.missing-pi.yaml"

# Mock lookup dir containing dummy pi binary
MOCK_LOOKUP="$MOCK_PINS_DIR/lookup"
mkdir -p "$MOCK_LOOKUP"
touch "$MOCK_LOOKUP/pi"; chmod +x "$MOCK_LOOKUP/pi"

# Test 15b: valid pins file verifies all 9 tools cleanly
v_valid_rc=0
v_valid_out=$(env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  warn() { echo \"WARN: \$*\"; }
  say()  { echo \"SAY: \$*\"; }
  $vpins_fn
  verify_tool_pins '$MOCK_PINS_DIR/tools.yaml' '$MOCK_PINS_DIR/tools.pins.valid.yaml' '$MOCK_LOOKUP'
" 2>&1) || v_valid_rc=$?
has "$v_valid_out" "SAY: tool-pins: verified 9 pinned tools" "15b valid pins verifies 9 pinned tools"
has "$v_valid_out" "SAY: tool-pins: tool 'semgrep' is unpinned: not found" "15c unpinned optional tool logged with reason"
hasnt "$v_valid_out" "WARN:" "15d valid pins produces 0 warnings"
[ "$v_valid_rc" -eq 0 ] && ok "15d2 valid pins returns exit code 0" || bad "15d2 expected exit 0 on valid pins" "rc=$v_valid_rc"

# Test 15e: missing engine pin for installed tool emits WARN and fails (returns 1)
v_missing_rc=0
v_missing_out=$(env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  warn() { echo \"WARN: \$*\"; }
  say()  { echo \"SAY: \$*\"; }
  $vpins_fn
  verify_tool_pins '$MOCK_PINS_DIR/tools.yaml' '$MOCK_PINS_DIR/tools.pins.missing-pi.yaml' '$MOCK_LOOKUP'
" 2>&1) || v_missing_rc=$?
has "$v_missing_out" "WARN: tool-pin: installed tool 'pi' ($MOCK_LOOKUP/pi) is UNPINNED" "15e warns when installed engine tool is unpinned"
has "$v_missing_out" "SAY: tool-pins: verified 8 pinned tools" "15f verified count reflects unpinned tool"
[ "$v_missing_rc" -eq 1 ] && ok "15f2 unpinned installed tool returns exit code 1" || bad "15f2 expected exit 1 on unpinned installed tool" "rc=$v_missing_rc"

# Test 15g: missing spec or pins file warns cleanly and returns 1
v_nospec_rc=0
v_nospec_out=$(env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  warn() { echo \"WARN: \$*\"; }
  say()  { echo \"SAY: \$*\"; }
  $vpins_fn
  verify_tool_pins '$MOCK_PINS_DIR/nonexistent.yaml' '$MOCK_PINS_DIR/tools.pins.valid.yaml' '$MOCK_LOOKUP'
" 2>&1) || v_nospec_rc=$?
has "$v_nospec_out" "WARN: tools.yaml missing" "15g warns when tools.yaml missing"
[ "$v_nospec_rc" -eq 1 ] && ok "15g2 missing spec returns exit code 1" || bad "15g2 expected exit 1 on missing spec" "rc=$v_nospec_rc"

# Test 15h: installed unpinned bwrap causes verify_tool_pins to fail (fleet-mumm)
MOCK_BWRAP_LOOKUP="$MOCK_PINS_DIR/lookup-bwrap"
mkdir -p "$MOCK_BWRAP_LOOKUP"
touch "$MOCK_BWRAP_LOOKUP/bwrap"; chmod +x "$MOCK_BWRAP_LOOKUP/bwrap"
cat > "$MOCK_PINS_DIR/tools.bwrap-only.yaml" << 'SPEC'
bwrap:
SPEC
cat > "$MOCK_PINS_DIR/tools.pins.unpinned-bwrap.yaml" << 'PINS'
# bwrap: not found in the pinned lookup dirs — no pin
PINS
v_bwrap_rc=0
v_bwrap_out=$(env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  warn() { echo \"WARN: \$*\"; }
  say()  { echo \"SAY: \$*\"; }
  $vpins_fn
  verify_tool_pins '$MOCK_PINS_DIR/tools.bwrap-only.yaml' '$MOCK_PINS_DIR/tools.pins.unpinned-bwrap.yaml' '$MOCK_BWRAP_LOOKUP'
" 2>&1) || v_bwrap_rc=$?
has "$v_bwrap_out" "WARN: tool-pin: installed tool 'bwrap' ($MOCK_BWRAP_LOOKUP/bwrap) is UNPINNED" "15h warns installed bwrap is unpinned"
has "$v_bwrap_out" "WARN: tool-pin: sandbox binary 'bwrap' is UNPINNED" "15i warns sandbox binary requires verified sandbox"
[ "$v_bwrap_rc" -eq 1 ] && ok "15j unpinned bwrap returns exit code 1" || bad "15j expected exit 1 for unpinned bwrap" "rc=$v_bwrap_rc"

# Test 15k: provision caller checks verify_tool_pins return and fails closed
has "$(sed -n '/verify_tool_pins/,/else/p' "$PROVISION")" "exit 1" "15k provision caller exits 1 on verify_tool_pins failure"

# Test 15l-15n: generator-absent path extracted from provision.sh fails closed (fleet-mumm)
gen_step_code=$(sed -n '/if \[ -x "\$HOME\/agents\/tools\/generate-tool-pins\.sh" \]; then/,/^fi$/p' "$PROVISION")
gen_absent_block=$(sed -n '/tools\/generate-tool-pins\.sh absent/,/fi/p' "$PROVISION")
has "$gen_absent_block" "exit 1" "15l generator-absent branch exits 1"
gen_absent_rc=0
gen_absent_out=$(env -i HOME="$ROOT/fake-home-absent" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  warn() { echo \"WARN: \$*\"; }
  say()  { echo \"SAY: \$*\"; }
  $vpins_fn
  $gen_step_code
" 2>&1) || gen_absent_rc=$?
has "$gen_absent_out" "WARN: tools/generate-tool-pins.sh absent" "15m warns when generator absent"
[ "$gen_absent_rc" -eq 1 ] && ok "15n generator-absent branch exits 1 in execution" || bad "15n expected exit 1 when generator absent" "rc=$gen_absent_rc"

# Test 15o-15q: generator execution failure fails closed even if valid pins pre-exist (fleet-mumm)
MOCK_FAILING_HOME="$ROOT/failing-gen-home"
mkdir -p "$MOCK_FAILING_HOME/agents/tools" "$MOCK_FAILING_HOME/.config/factory" "$MOCK_FAILING_HOME/.fleet"
cat > "$MOCK_FAILING_HOME/agents/tools/generate-tool-pins.sh" << 'FAIL_GEN'
#!/usr/bin/env bash
echo "fatal: no sha256sum in lookup path" >&2
exit 2
FAIL_GEN
chmod +x "$MOCK_FAILING_HOME/agents/tools/generate-tool-pins.sh"
# Pre-plant a valid pins file to ensure failure is not masked by existing valid file
cp "$MOCK_PINS_DIR/tools.yaml" "$MOCK_FAILING_HOME/agents/tools.yaml"
cp "$MOCK_PINS_DIR/tools.pins.valid.yaml" "$MOCK_FAILING_HOME/.config/factory/tools.pins.yaml"

gen_fail_rc=0
gen_fail_out=$(env -i HOME="$MOCK_FAILING_HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  warn() { echo \"WARN: \$*\"; }
  say()  { echo \"SAY: \$*\"; }
  $vpins_fn
  $gen_step_code
" 2>&1) || gen_fail_rc=$?
has "$gen_fail_out" "WARN: tool-pin generation failed (exit 2)" "15o warns when generator exits non-zero"
[ "$gen_fail_rc" -eq 1 ] && ok "15p generator failure exits 1 even with existing valid pins file" || bad "15p expected exit 1 on generator failure" "rc=$gen_fail_rc"
hasnt "$gen_fail_out" "verified 9 pinned tools" "15q verification skipped when generator fails"

# 16: beads Dolt sync remote points to int mirror on project VMs (fleet-4mv3)
echo "16. beads Dolt sync remote points to int mirror on project VMs (fleet-4mv3)"

# Test 16a-16c: flat sync.remote pointing to github.com updated to github.int.exe.xyz
repo_p="$ROOT/repo-p.git"
git init --bare -q -b main "$repo_p"

canon_p="$ROOT/canon-p"
git clone -q "$repo_p" "$canon_p" 2>/dev/null
git -C "$canon_p" config user.name "Test Committer"
git -C "$canon_p" config user.email "test@example.com"
mkdir -p "$canon_p/.beads"
cat > "$canon_p/.beads/config.yaml" << 'EOF'
sync.remote: "git+https://github.com/example-org/audio-feed.git"
EOF
echo "initial file" > "$canon_p/README.md"
git -C "$canon_p" add README.md .beads/config.yaml
git -C "$canon_p" commit -q -m "Initial commit with public github.com beads remote"
git -C "$canon_p" push -q origin main

# Bootstrap beads database pointing to initial public remote
( cd "$canon_p" && BD_NON_INTERACTIVE=1 bd bootstrap -y >/dev/null 2>&1 ) || true

# Point origin URL to integration mirror and run setup_canonical_beads
git -C "$canon_p" remote set-url origin "https://github.int.exe.xyz/example-org/audio-feed.git"

env -i HOME="$HOME" PATH="$PATH" REPO="example-org/audio-feed" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_p'
" >/dev/null 2>&1 || true

# Assert config.yaml and Dolt remote origin are updated to internal integration mirror
p_cfg_remote=$(awk -F': ' '/^sync\.remote:/ {gsub(/["'\'' ]/, "", $2); print $2}' "$canon_p/.beads/config.yaml" 2>/dev/null || true)
[ "$p_cfg_remote" = "git+https://github.int.exe.xyz/example-org/audio-feed.git" ] && ok "16a flat sync.remote updated to int mirror in config.yaml" || bad "16a config.yaml sync.remote not updated: got '$p_cfg_remote'" ""

p_dolt_remote=$( ( cd "$canon_p" && bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' ) || true )
[ "$p_dolt_remote" = "git+https://github.int.exe.xyz/example-org/audio-feed.git" ] && ok "16b dolt remote origin updated to int mirror" || bad "16b dolt remote origin not updated: got '$p_dolt_remote'" ""

p_ahead=$(git -C "$canon_p" rev-list --count refs/remotes/origin/main..HEAD 2>/dev/null || echo 0)
[ "$p_ahead" -eq 0 ] && ok "16c canonical checkout has 0 unpushed commits ahead of origin/main after remote update" || bad "16c canonical checkout is $p_ahead ahead after remote update" ""

# Test 16d-16e: nested sync: remote: pointing to github.com updated
repo_q="$ROOT/repo-q.git"
git init --bare -q -b main "$repo_q"

canon_q="$ROOT/canon-q"
git clone -q "$repo_q" "$canon_q" 2>/dev/null
git -C "$canon_q" config user.name "Test Committer"
git -C "$canon_q" config user.email "test@example.com"
mkdir -p "$canon_q/.beads"
cat > "$canon_q/.beads/config.yaml" << 'EOF'
sync:
  remote: "git+https://github.com/example-org/gendn.git"
EOF
echo "gendn initial" > "$canon_q/README.md"
git -C "$canon_q" add README.md .beads/config.yaml
git -C "$canon_q" commit -q -m "Initial commit with nested github.com remote"
git -C "$canon_q" push -q origin main

( cd "$canon_q" && BD_NON_INTERACTIVE=1 bd bootstrap -y >/dev/null 2>&1 ) || true

git -C "$canon_q" remote set-url origin "https://github.int.exe.xyz/example-org/gendn.git"

env -i HOME="$HOME" PATH="$PATH" REPO="example-org/gendn" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_q'
" >/dev/null 2>&1 || true

q_cfg_remote=$(awk '
  /^sync:[[:space:]]*$/ { insync=1; next }
  insync && /^[[:space:]]+remote:[[:space:]]*/ { sub(/^[[:space:]]+remote:[[:space:]]*/, ""); gsub(/["'\'' ]/, ""); print; exit }
  /^[^[:space:]]/ { insync=0 }
' "$canon_q/.beads/config.yaml" 2>/dev/null || true)
[ "$q_cfg_remote" = "git+https://github.int.exe.xyz/example-org/gendn.git" ] && ok "16d nested sync.remote updated to int mirror in config.yaml" || bad "16d nested config.yaml sync.remote not updated: got '$q_cfg_remote'" ""

q_dolt_remote=$( ( cd "$canon_q" && bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' ) || true )
[ "$q_dolt_remote" = "git+https://github.int.exe.xyz/example-org/gendn.git" ] && ok "16e nested dolt remote origin updated to int mirror" || bad "16e nested dolt remote origin not updated: got '$q_dolt_remote'" ""

# Test 16f-16g: bd shim diagnostics when dolt push fails on github.com remote
BD_SHIM="$HERE/bin/bd"
has "$(cat "$BD_SHIM")" "bd: dolt push failed against remote" "16f1 bd shim contains dolt push diagnostic"
has "$(cat "$BD_SHIM")" "git+https://github.int.exe.xyz" "16f2 bd shim mentions int mirror in diagnostic"

MOCK_BD_DIR="$ROOT/mock-bd-test"
mkdir -p "$MOCK_BD_DIR"
cat > "$MOCK_BD_DIR/real-bd" << 'EOF'
#!/bin/sh
if [ "$1" = "dolt" ] && [ "$2" = "remote" ] && [ "$3" = "list" ]; then
  echo "origin               git+https://github.com/example-org/fail-repo.git"
  exit 0
fi
if [ "$1" = "dolt" ] && [ "$2" = "push" ]; then
  echo "Pushing to Dolt remote..." >&2
  echo "fatal: could not read Username for 'https://github.com': No such device or address" >&2
  exit 1
fi
exec true
EOF
chmod +x "$MOCK_BD_DIR/real-bd"

bd_fail_out=$(env -i HOME="$HOME" PATH="$PATH" "$BASH_BIN" --noprofile --norc -c "
  real='$MOCK_BD_DIR/real-bd'
  source <(sed -n '/^check_push_failure() {/,/^}/p' '$BD_SHIM')
  check_push_failure 1 dolt push
" 2>&1 || true)
has "$bd_fail_out" "bd: dolt push failed against remote 'git+https://github.com/example-org/fail-repo.git'" "16g1 bd diagnostic names failing remote URL"
has "$bd_fail_out" "bd dolt remote add --allow-git-origin origin \"git+https://github.int.exe.xyz/example-org/fail-repo.git\"" "16g2 bd diagnostic provides remediation command with int mirror"

# Test 16h: fallback origin URL extraction when REPO is empty strips .git without duplicate .git.git (fleet-4mv3)
repo_r="$ROOT/repo-r.git"
git init --bare -q -b main "$repo_r"

canon_r="$ROOT/canon-r"
git clone -q "$repo_r" "$canon_r" 2>/dev/null
git -C "$canon_r" config user.name "Test Committer"
git -C "$canon_r" config user.email "test@example.com"
echo "strip test" > "$canon_r/README.md"
git -C "$canon_r" add README.md
git -C "$canon_r" commit -q -m "Initial commit for strip test"
git -C "$canon_r" push -q origin main

# Initialize local beads database with public github.com remote
( cd "$canon_r" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
( cd "$canon_r" && bd dolt remote remove origin >/dev/null 2>&1 ) || true
( cd "$canon_r" && bd dolt remote add --allow-git-origin origin "git+https://github.com/example-org/strip-test.git" >/dev/null 2>&1 ) || true

# Set origin URL to end with .git
git -C "$canon_r" remote set-url origin "https://github.int.exe.xyz/example-org/strip-test.git"

# Run setup_canonical_beads with REPO unset/empty
env -i HOME="$HOME" PATH="$PATH" REPO="" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_r'
" >/dev/null 2>&1 || true

r_dolt_remote=$( ( cd "$canon_r" && bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' ) || true )
[ "$r_dolt_remote" = "git+https://github.int.exe.xyz/example-org/strip-test.git" ] && ok "16h fallback origin URL strips .git without .git.git duplicate" || bad "16h fallback URL malformed: got '$r_dolt_remote'" ""

# Test 16i: dirty tracked file prevents hard reset even when ahead commit starts with bd: (fleet-4mv3)
repo_s="$ROOT/repo-s.git"
git init --bare -q -b main "$repo_s"

canon_s="$ROOT/canon-s"
git clone -q "$repo_s" "$canon_s" 2>/dev/null
git -C "$canon_s" config user.name "Test Committer"
git -C "$canon_s" config user.email "test@example.com"
mkdir -p "$canon_s/.beads"
cat > "$canon_s/.beads/config.yaml" << 'EOF'
sync.remote: "git+https://github.int.exe.xyz/example-org/dirty-test.git"
EOF
echo "clean file" > "$canon_s/tracked.txt"
git -C "$canon_s" add tracked.txt .beads/config.yaml
git -C "$canon_s" commit -q -m "Initial commit for dirty test"
git -C "$canon_s" push -q origin main

( cd "$canon_s" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true

# Commit an ahead commit starting with 'bd: '
echo "extra" >> "$canon_s/.beads/config.yaml"
git -C "$canon_s" commit -q -am "bd: dummy commit"
# Leave a tracked file dirty in working tree
echo "dirty edit" >> "$canon_s/tracked.txt"

env -i HOME="$HOME" PATH="$PATH" REPO="example-org/dirty-test" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_s'
" >/dev/null 2>&1 || true

s_tracked_content=$(cat "$canon_s/tracked.txt" 2>/dev/null || true)
has "$s_tracked_content" "dirty edit" "16i1 dirty tracked file preserved and not discarded by bd: ahead reset"
s_ahead=$(git -C "$canon_s" rev-list --count refs/remotes/origin/main..HEAD 2>/dev/null || echo 0)
[ "$s_ahead" -eq 1 ] && ok "16i2 reset refused when working tree is dirty" || bad "16i2 reset executed despite dirty tree: ahead is $s_ahead" ""

# Test 16j: remote/beads-track.sh updates remote without creating unpushed git commits (fleet-4mv3)
repo_t="$ROOT/repo-t.git"
git init --bare -q -b main "$repo_t"

mirror_t="$ROOT/mirror-t"
git clone -q "$repo_t" "$mirror_t" 2>/dev/null
git -C "$mirror_t" config user.name "Test Committer"
git -C "$mirror_t" config user.email "test@example.com"
echo "mirror track" > "$mirror_t/README.md"
git -C "$mirror_t" add README.md
git -C "$mirror_t" commit -q -m "Initial commit for mirror test"
git -C "$mirror_t" push -q origin main

( cd "$mirror_t" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
( cd "$mirror_t" && bd dolt remote remove origin >/dev/null 2>&1 ) || true
( cd "$mirror_t" && bd dolt remote add --allow-git-origin origin "git+https://github.com/example-org/track-test.git" >/dev/null 2>&1 ) || true

# Execute the beads-track sync remote update block extracted from remote/beads-track.sh with errexit
track_snippet=$(sed -n '/if \[ -d \.beads \] && command -v bd >\/dev\/null 2>&1; then/,/^fi$/p' "$HERE/remote/beads-track.sh")

track_rc=0
env -i HOME="$HOME" PATH="$PATH" REPO="example-org/track-test" "$BASH_BIN" --noprofile --norc -c "
  set -euo pipefail
  cd '$mirror_t'
  $track_snippet
" 2>&1 || track_rc=$?
[ "$track_rc" -eq 0 ] && ok "16j0 beads-track snippet completes with exit 0 under set -e" || bad "16j0 beads-track snippet failed under set -e with exit $track_rc" ""

t_dolt_remote=$( ( cd "$mirror_t" && bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' ) || true )
[ "$t_dolt_remote" = "git+https://github.int.exe.xyz/example-org/track-test.git" ] && ok "16j1 beads-track.sh updates dolt remote origin to int mirror" || bad "16j1 beads-track remote not updated: got '$t_dolt_remote'" ""

t_ahead=$(git -C "$mirror_t" rev-list --count refs/remotes/origin/main..HEAD 2>/dev/null || echo 0)
[ "$t_ahead" -eq 0 ] && ok "16j2 beads-track.sh creates 0 unpushed commits" || bad "16j2 beads-track.sh created $t_ahead unpushed commit(s)" ""

# Test 16j3: beads-track.sh warns when replacement fails even if rollback succeeds (fleet-f1or)
REAL_BD="$(builtin type -P bd 2>/dev/null || echo /usr/bin/bd)"
mock_track_dir=$(mktemp -d)
cat > "$mock_track_dir/bd" << EOF
#!/bin/sh
if [ "\$1" = "dolt" ] && [ "\$2" = "remote" ] && [ "\$3" = "add" ]; then
  for arg in "\$@"; do
    if [ "\$arg" = "origin" ] && [ "\$4" != "git+https://github.com/example-org/track-fail.git" ] && [ "\$5" != "git+https://github.com/example-org/track-fail.git" ]; then
      exit 1
    fi
  done
fi
exec "$REAL_BD" "\$@"
EOF
chmod +x "$mock_track_dir/bd"

( cd "$mirror_t" && bd dolt remote remove origin >/dev/null 2>&1 ) || true
( cd "$mirror_t" && bd dolt remote add --allow-git-origin origin "git+https://github.com/example-org/track-fail.git" >/dev/null 2>&1 ) || true

track_fail_out=$(env -i HOME="$HOME" PATH="$mock_track_dir:$PATH" REPO="example-org/track-fail" "$BASH_BIN" --noprofile --norc -c "
  cd '$mirror_t'
  $track_snippet
" 2>&1 || true)
rm -rf "$mock_track_dir"

has "$track_fail_out" "WARN: failed to set beads dolt sync remote to git+https://github.int.exe.xyz/example-org/track-fail.git" "16j3 beads-track.sh warns when remote replacement fails with rollback (fleet-f1or)"

# Test 16k: tracked .beads edits with ahead bd: commits are rescued rather than discarded (fleet-4mv3)
repo_u="$ROOT/repo-u.git"
git init --bare -q -b main "$repo_u"

canon_u="$ROOT/canon-u"
git clone -q "$repo_u" "$canon_u" 2>/dev/null
git -C "$canon_u" config user.name "Test Committer"
git -C "$canon_u" config user.email "test@example.com"
mkdir -p "$canon_u/.beads"
cat > "$canon_u/.beads/config.yaml" << 'EOF'
sync.remote: "git+https://github.int.exe.xyz/example-org/rescue-test.git"
EOF
echo "clean file" > "$canon_u/README.md"
touch "$canon_u/.gitignore"
git -C "$canon_u" add README.md .gitignore .beads/config.yaml
git -C "$canon_u" commit -q -m "Initial commit for rescue test"
git -C "$canon_u" push -q origin main

( cd "$canon_u" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
# Ensure working tree is clean before creating bd: commit
git -C "$canon_u" checkout -- .gitignore 2>/dev/null || true

# Commit an ahead commit starting with 'bd: '
echo "extra commit content" >> "$canon_u/.beads/config.yaml"
git -C "$canon_u" commit -q -am "bd: dummy commit"
u_head_sha=$(git -C "$canon_u" rev-parse --short HEAD)

# Now leave tracked .beads file modified in working tree
echo "# modified tracked beads comment" >> "$canon_u/.beads/config.yaml"

env -i HOME="$HOME" PATH="$PATH" REPO="example-org/rescue-test" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_u'
" >/dev/null 2>&1 || true

# Verify that rescue patch was created for tracked .beads edits
u_patch_file=$(ls -t "$HOME/.fleet"/rescued-*.beads.patch 2>/dev/null | head -n1)
[ -n "$u_patch_file" ] && [ -f "$u_patch_file" ] && ok "16k1 tracked .beads changes saved to rescue patch" || bad "16k1 rescue patch not created" ""
has "$(cat "$u_patch_file" 2>/dev/null || true)" "modified tracked beads comment" "16k2 rescue patch contains tracked .beads edits"
u_rescued_branch=$(git -C "$canon_u" branch --list 'fleet/rescued-*' | tr -d ' *' | head -n1)
[ -n "$u_rescued_branch" ] && ok "16k3 rescued branch created for ahead commits" || bad "16k3 rescued branch missing" ""

# Test 16l: failed bd dolt remote add does not update config.yaml (fleet-4mv3, fleet-w4v0)
repo_v="$ROOT/repo-v.git"
git init --bare -q -b main "$repo_v"

canon_v="$ROOT/canon-v"
git clone -q "$repo_v" "$canon_v" 2>/dev/null
git -C "$canon_v" config user.name "Test Committer"
git -C "$canon_v" config user.email "test@example.com"
mkdir -p "$canon_v/.beads"
cat > "$canon_v/.beads/config.yaml" << 'EOF'
sync.remote: "git+https://github.com/example-org/fail-add-test.git"
EOF
echo "file" > "$canon_v/README.md"
touch "$canon_v/.gitignore"
git -C "$canon_v" add README.md .gitignore .beads/config.yaml
git -C "$canon_v" commit -q -m "Initial commit for fail add test"
git -C "$canon_v" push -q origin main

( cd "$canon_v" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
git -C "$canon_v" checkout -- .gitignore .beads/config.yaml 2>/dev/null || true
( cd "$canon_v" && bd dolt remote remove origin >/dev/null 2>&1 ) || true
( cd "$canon_v" && bd dolt remote add --allow-git-origin origin "git+https://github.com/example-org/fail-add-test.git" >/dev/null 2>&1 ) || true

REAL_BD="$(builtin type -P bd 2>/dev/null || echo /usr/bin/bd)"
mock_v_dir=$(mktemp -d)
cat > "$mock_v_dir/bd" << EOF
#!/bin/sh
if [ "\$1" = "dolt" ] && [ "\$2" = "remote" ] && [ "\$3" = "add" ]; then
  for arg in "\$@"; do
    if [ "\$arg" = "origin" ]; then
      for u in "\$@"; do
        if [ "\$u" = "git+https://github.int.exe.xyz/example-org/fail-add-test.git" ]; then
          exit 1
        fi
      done
    fi
  done
fi
exec "$REAL_BD" "\$@"
EOF
chmod +x "$mock_v_dir/bd"

output_v=$(env -i HOME="$HOME" PATH="$mock_v_dir:$PATH" REPO="example-org/fail-add-test" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_v'
" 2>&1 || true)
rm -rf "$mock_v_dir"

v_cfg_remote=$(awk -F': ' '/^sync\.remote:/ {gsub(/["'\'' ]/, "", $2); print $2}' "$canon_v/.beads/config.yaml" 2>/dev/null || true)
[ "$v_cfg_remote" = "git+https://github.com/example-org/fail-add-test.git" ] && ok "16l1 failed dolt remote add leaves config.yaml remote untouched (fleet-w4v0)" || bad "16l1 config.yaml prematurely updated on failed remote add: got '$v_cfg_remote'" ""
v_dolt_remote=$( ( cd "$canon_v" && bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' ) || true )
[ "$v_dolt_remote" = "git+https://github.com/example-org/fail-add-test.git" ] && ok "16l2 failed remote replacement rolls back to previous remote" || bad "16l2 failed replacement did not preserve previous remote: got '$v_dolt_remote'" ""
has "$output_v" "failed to set beads dolt sync remote" "16l3 warns on remote replacement failure (fleet-w4v0)"

# Test 16m: absent dolt remote origin is added even if config.yaml already has target remote (fleet-4mv3)
repo_w="$ROOT/repo-w.git"
git init --bare -q -b main "$repo_w"

canon_w="$ROOT/canon-w"
git clone -q "$repo_w" "$canon_w" 2>/dev/null
git -C "$canon_w" config user.name "Test Committer"
git -C "$canon_w" config user.email "test@example.com"
mkdir -p "$canon_w/.beads"
cat > "$canon_w/.beads/config.yaml" << 'EOF'
sync.remote: "git+https://github.int.exe.xyz/example-org/target-in-config.git"
EOF
echo "file" > "$canon_w/README.md"
touch "$canon_w/.gitignore"
git -C "$canon_w" add README.md .gitignore .beads/config.yaml
git -C "$canon_w" commit -q -m "Initial commit with target in config"
git -C "$canon_w" push -q origin main

( cd "$canon_w" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
# Explicitly remove dolt origin remote so it is absent while config.yaml already has target_remote
( cd "$canon_w" && bd dolt remote remove origin >/dev/null 2>&1 ) || true

env -i HOME="$HOME" PATH="$PATH" REPO="example-org/target-in-config" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_w'
" >/dev/null 2>&1 || true

w_dolt_remote=$( ( cd "$canon_w" && bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' ) || true )
[ "$w_dolt_remote" = "git+https://github.int.exe.xyz/example-org/target-in-config.git" ] && ok "16m absent dolt remote origin added even when config already has target" || bad "16m dolt remote origin not added: got '$w_dolt_remote'" ""

# Test 16n: clean ahead bd: commit is rescued to fleet/rescued-* ref (fleet-4mv3)
repo_x="$ROOT/repo-x.git"
git init --bare -q -b main "$repo_x"

canon_x="$ROOT/canon-x"
git clone -q "$repo_x" "$canon_x" 2>/dev/null
git -C "$canon_x" config user.name "Test Committer"
git -C "$canon_x" config user.email "test@example.com"
mkdir -p "$canon_x/.beads"
cat > "$canon_x/.beads/config.yaml" << 'EOF'
sync.remote: "git+https://github.int.exe.xyz/example-org/clean-bd-test.git"
EOF
echo "file" > "$canon_x/README.md"
touch "$canon_x/.gitignore"
git -C "$canon_x" add README.md .gitignore .beads/config.yaml
git -C "$canon_x" commit -q -m "Initial commit"
git -C "$canon_x" push -q origin main

( cd "$canon_x" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
git -C "$canon_x" checkout -- .gitignore 2>/dev/null || true

# Commit an ahead commit starting with 'bd: ' with clean working tree
echo "extra" >> "$canon_x/.beads/config.yaml"
git -C "$canon_x" commit -q -am "bd: clean ahead commit"
x_head_sha=$(git -C "$canon_x" rev-parse HEAD)

env -i HOME="$HOME" PATH="$PATH" REPO="example-org/clean-bd-test" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_x'
" >/dev/null 2>&1 || true

x_rescued_branch=$(git -C "$canon_x" branch --list 'fleet/rescued-*' | tr -d ' *' | head -n1)
[ -n "$x_rescued_branch" ] && ok "16n1 clean ahead bd: commit saved to fleet/rescued-* branch" || bad "16n1 rescued branch missing for clean bd: commit" ""
x_rescued_sha=$(git -C "$canon_x" rev-parse "$x_rescued_branch" 2>/dev/null || true)
[ "$x_rescued_sha" = "$x_head_sha" ] && ok "16n2 rescued ref points to exact ahead bd: commit SHA" || bad "16n2 rescued sha mismatch: $x_rescued_sha vs $x_head_sha" ""

# Test 16o: persistent dolt remote add failure logs explicit warning and retains recoverable backup (fleet-4mv3)
repo_y="$ROOT/repo-y.git"
git init --bare -q -b main "$repo_y"

canon_y="$ROOT/canon-y"
git clone -q "$repo_y" "$canon_y" 2>/dev/null
git -C "$canon_y" config user.name "Test Committer"
git -C "$canon_y" config user.email "test@example.com"
mkdir -p "$canon_y/.beads"
cat > "$canon_y/.beads/config.yaml" << 'EOF'
sync.remote: "git+https://github.com/example-org/persist-test.git"
EOF
echo "file" > "$canon_y/README.md"
touch "$canon_y/.gitignore"
git -C "$canon_y" add README.md .gitignore .beads/config.yaml
git -C "$canon_y" commit -q -m "Initial commit"
git -C "$canon_y" push -q origin main

( cd "$canon_y" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
( cd "$canon_y" && bd dolt remote remove origin >/dev/null 2>&1 ) || true
( cd "$canon_y" && bd dolt remote add --allow-git-origin origin "git+https://github.com/example-org/persist-test.git" >/dev/null 2>&1 ) || true

REAL_BD="$(builtin type -P bd 2>/dev/null || echo /usr/bin/bd)"
mock_y_dir=$(mktemp -d)
cat > "$mock_y_dir/bd" << EOF
#!/bin/sh
if [ "\$1" = "dolt" ] && [ "\$2" = "remote" ] && [ "\$3" = "add" ]; then
  for arg in "\$@"; do
    if [ "\$arg" = "origin" ]; then
      exit 1
    fi
  done
fi
exec "$REAL_BD" "\$@"
EOF
chmod +x "$mock_y_dir/bd"

output_y=$(env -i HOME="$HOME" PATH="$mock_y_dir:$PATH" REPO="example-org/persist-test" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_y'
" 2>&1 || true)
rm -rf "$mock_y_dir"

has "$output_y" "recoverable backup retained at .beads/remote.origin.backup" "16o1 explicit warning emitted when restoration fails"
[ -f "$canon_y/.beads/remote.origin.backup" ] && ok "16o2 recoverable backup file retained on disk" || bad "16o2 backup file missing" ""
backup_content=$(cat "$canon_y/.beads/remote.origin.backup" 2>/dev/null || true)
[ "$backup_content" = "git+https://github.com/example-org/persist-test.git" ] && ok "16o3 backup file contains original dolt remote URL" || bad "16o3 backup content incorrect: got '$backup_content'" ""

# Test 16p: unwritable backup path aborts replacement and preserves origin (fleet-4mv3)
repo_z="$ROOT/repo-z.git"
git init --bare -q -b main "$repo_z"

canon_z="$ROOT/canon-z"
git clone -q "$repo_z" "$canon_z" 2>/dev/null
git -C "$canon_z" config user.name "Test Committer"
git -C "$canon_z" config user.email "test@example.com"
mkdir -p "$canon_z/.beads"
cat > "$canon_z/.beads/config.yaml" << 'EOF'
sync.remote: "git+https://github.com/example-org/unwritable-test.git"
EOF
echo "file" > "$canon_z/README.md"
touch "$canon_z/.gitignore"
git -C "$canon_z" add README.md .gitignore .beads/config.yaml
git -C "$canon_z" commit -q -m "Initial commit"
git -C "$canon_z" push -q origin main

( cd "$canon_z" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
( cd "$canon_z" && bd dolt remote remove origin >/dev/null 2>&1 ) || true
( cd "$canon_z" && bd dolt remote add --allow-git-origin origin "git+https://github.com/example-org/unwritable-test.git" >/dev/null 2>&1 ) || true

# Make backup path unwritable by creating an unwritable directory at the path
mkdir -p "$canon_z/.beads/remote.origin.backup"
chmod 555 "$canon_z/.beads/remote.origin.backup" 2>/dev/null || true

output_z=$(env -i HOME="$HOME" PATH="$PATH" REPO="example-org/unwritable-test" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_z'
" 2>&1 || true)
chmod 777 "$canon_z/.beads/remote.origin.backup" 2>/dev/null || true
rm -rf "$canon_z/.beads/remote.origin.backup" 2>/dev/null || true

has "$output_z" "failed to write beads remote backup" "16p1 warns when backup cannot be written"
z_dolt_remote=$( ( cd "$canon_z" && bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' ) || true )
[ "$z_dolt_remote" = "git+https://github.com/example-org/unwritable-test.git" ] && ok "16p2 origin remote preserved when backup path is unwritable" || bad "16p2 origin remote lost on unwritable backup: got '$z_dolt_remote'" ""

# Test 16q: failed probe removal aborts replacement and preserves origin (fleet-4mv3)
repo_aa="$ROOT/repo-aa.git"
git init --bare -q -b main "$repo_aa"

canon_aa="$ROOT/canon-aa"
git clone -q "$repo_aa" "$canon_aa" 2>/dev/null
git -C "$canon_aa" config user.name "Test Committer"
git -C "$canon_aa" config user.email "test@example.com"
mkdir -p "$canon_aa/.beads"
cat > "$canon_aa/.beads/config.yaml" << 'EOF'
sync.remote: "git+https://github.com/example-org/probe-fail-test.git"
EOF
echo "file" > "$canon_aa/README.md"
touch "$canon_aa/.gitignore"
git -C "$canon_aa" add README.md .gitignore .beads/config.yaml
git -C "$canon_aa" commit -q -m "Initial commit"
git -C "$canon_aa" push -q origin main

( cd "$canon_aa" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
( cd "$canon_aa" && bd dolt remote remove origin >/dev/null 2>&1 ) || true
( cd "$canon_aa" && bd dolt remote add --allow-git-origin origin "git+https://github.com/example-org/probe-fail-test.git" >/dev/null 2>&1 ) || true

mock_aa_dir=$(mktemp -d)
cat > "$mock_aa_dir/bd" << EOF
#!/bin/sh
if [ "\$1" = "dolt" ] && [ "\$2" = "remote" ] && [ "\$3" = "remove" ]; then
  for arg in "\$@"; do
    if [ "\$arg" = "__fleet_probe" ]; then
      exit 1
    fi
  done
fi
exec "$REAL_BD" "\$@"
EOF
chmod +x "$mock_aa_dir/bd"

output_aa=$(env -i HOME="$HOME" PATH="$mock_aa_dir:$PATH" REPO="example-org/probe-fail-test" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_aa'
" 2>&1 || true)
rm -rf "$mock_aa_dir"

has "$output_aa" "failed to remove beads probe remote __fleet_probe" "16q1 warns when probe removal fails"
aa_dolt_remote=$( ( cd "$canon_aa" && bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' ) || true )
[ "$aa_dolt_remote" = "git+https://github.com/example-org/probe-fail-test.git" ] && ok "16q2 origin remote preserved when probe removal fails" || bad "16q2 origin remote lost on probe remove failure: got '$aa_dolt_remote'" ""

# Test 16r: mixed-key config with unrelated indented remote preserves unrelated key (fleet-4mv3)
repo_ab="$ROOT/repo-ab.git"
git init --bare -q -b main "$repo_ab"

canon_ab="$ROOT/canon-ab"
git clone -q "$repo_ab" "$canon_ab" 2>/dev/null
git -C "$canon_ab" config user.name "Test Committer"
git -C "$canon_ab" config user.email "test@example.com"
mkdir -p "$canon_ab/.beads"
cat > "$canon_ab/.beads/config.yaml" << 'EOF'
unrelated:
  remote: "https://example.com/unrelated.git"
sync.remote: "git+https://github.com/example-org/mixed-test.git"
EOF
echo "file" > "$canon_ab/README.md"
touch "$canon_ab/.gitignore"
git -C "$canon_ab" add README.md .gitignore .beads/config.yaml
git -C "$canon_ab" commit -q -m "Initial commit with mixed config"
git -C "$canon_ab" push -q origin main

( cd "$canon_ab" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
( cd "$canon_ab" && bd dolt remote remove origin >/dev/null 2>&1 ) || true
( cd "$canon_ab" && bd dolt remote add --allow-git-origin origin "git+https://github.com/example-org/mixed-test.git" >/dev/null 2>&1 ) || true

env -i HOME="$HOME" PATH="$PATH" REPO="example-org/mixed-test" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_ab'
" >/dev/null 2>&1 || true

ab_unrelated_remote=$(awk '
  /^unrelated:[[:space:]]*$/ { inother=1; next }
  inother && /^[[:space:]]+remote:[[:space:]]*/ { sub(/^[[:space:]]+remote:[[:space:]]*/, ""); gsub(/["'\'' ]/, ""); print; exit }
  /^[^[:space:]]/ { inother=0 }
' "$canon_ab/.beads/config.yaml" 2>/dev/null || true)
[ "$ab_unrelated_remote" = "https://example.com/unrelated.git" ] && ok "16r1 unrelated nested remote preserved in mixed config" || bad "16r1 unrelated remote clobbered: got '$ab_unrelated_remote'" ""

ab_sync_remote=$(awk '
  /^sync\.remote:[[:space:]]*/ { sub(/^sync\.remote:[[:space:]]*/, ""); gsub(/["'\'' ]/, ""); print; exit }
  /^sync:[[:space:]]*$/ { insync=1; next }
  insync && /^[[:space:]]+remote:[[:space:]]*/ { sub(/^[[:space:]]+remote:[[:space:]]*/, ""); gsub(/["'\'' ]/, ""); print; exit }
  /^[^[:space:]]/ { insync=0 }
' "$canon_ab/.beads/config.yaml" 2>/dev/null || true)
[ "$ab_sync_remote" = "git+https://github.int.exe.xyz/example-org/mixed-test.git" ] && ok "16r2 sync remote updated to int mirror in mixed config" || bad "16r2 sync remote not updated in mixed config: got '$ab_sync_remote'" ""

# Test 16s: sync: options: remote: followed by flat sync.remote preserves options.remote (fleet-4mv3)
repo_ac="$ROOT/repo-ac.git"
git init --bare -q -b main "$repo_ac"

canon_ac="$ROOT/canon-ac"
git clone -q "$repo_ac" "$canon_ac" 2>/dev/null
git -C "$canon_ac" config user.name "Test Committer"
git -C "$canon_ac" config user.email "test@example.com"
mkdir -p "$canon_ac/.beads"
cat > "$canon_ac/.beads/config.yaml" << 'EOF'
sync:
  options:
    remote: "https://example.com/options.git"
sync.remote: "git+https://github.com/example-org/nested-sync-test.git"
EOF
echo "file" > "$canon_ac/README.md"
touch "$canon_ac/.gitignore"
git -C "$canon_ac" add README.md .gitignore .beads/config.yaml
git -C "$canon_ac" commit -q -m "Initial commit with sync options remote"
git -C "$canon_ac" push -q origin main

( cd "$canon_ac" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
( cd "$canon_ac" && bd dolt remote remove origin >/dev/null 2>&1 ) || true
( cd "$canon_ac" && bd dolt remote add --allow-git-origin origin "git+https://github.com/example-org/nested-sync-test.git" >/dev/null 2>&1 ) || true

env -i HOME="$HOME" PATH="$PATH" REPO="example-org/nested-sync-test" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_ac'
" >/dev/null 2>&1 || true

ac_options_remote=$(awk '
  /^sync:[[:space:]]*$/ { insync=1; next }
  insync && /^[[:space:]]+options:[[:space:]]*$/ { inoptions=1; next }
  inoptions && /^[[:space:]]+remote:[[:space:]]*/ { sub(/^[[:space:]]+remote:[[:space:]]*/, ""); gsub(/["'\'' ]/, ""); print; exit }
  /^[^[:space:]]/ { insync=0; inoptions=0 }
' "$canon_ac/.beads/config.yaml" 2>/dev/null || true)
[ "$ac_options_remote" = "https://example.com/options.git" ] && ok "16s1 nested options.remote under sync preserved" || bad "16s1 nested options.remote clobbered: got '$ac_options_remote'" ""

ac_sync_remote=$(awk '
  BEGIN { insync = 0; sync_indent = -1; child_indent = -1 }
  /^sync\.remote:[[:space:]]*/ {
    sub(/^sync\.remote:[[:space:]]*/, "")
    gsub(/["'\'' ]/, "")
    print
    exit
  }
  /^sync:[[:space:]]*$/ {
    insync = 1
    sync_indent = 0
    child_indent = -1
    next
  }
  insync {
    if ($0 ~ /^[[:space:]]*#/ || $0 ~ /^[[:space:]]*$/) next
    match($0, /^[[:space:]]*/)
    indent_len = RLENGTH
    if (indent_len <= sync_indent) {
      insync = 0
    } else {
      if (child_indent == -1) child_indent = indent_len
      if (indent_len == child_indent && $0 ~ /^[[:space:]]+remote:[[:space:]]*/) {
        sub(/^[[:space:]]+remote:[[:space:]]*/, "")
        gsub(/["'\'' ]/, "")
        print
        exit
      }
    }
  }
' "$canon_ac/.beads/config.yaml" 2>/dev/null || true)
[ "$ac_sync_remote" = "git+https://github.int.exe.xyz/example-org/nested-sync-test.git" ] && ok "16s2 sync.remote updated to int mirror when preceded by sync.options.remote" || bad "16s2 sync.remote not updated: got '$ac_sync_remote'" ""

# Test 16t: direct child remote under sync: with preceding options.remote updates direct child (fleet-4mv3)
repo_ad="$ROOT/repo-ad.git"
git init --bare -q -b main "$repo_ad"

canon_ad="$ROOT/canon-ad"
git clone -q "$repo_ad" "$canon_ad" 2>/dev/null
git -C "$canon_ad" config user.name "Test Committer"
git -C "$canon_ad" config user.email "test@example.com"
mkdir -p "$canon_ad/.beads"
cat > "$canon_ad/.beads/config.yaml" << 'EOF'
sync:
  options:
    remote: "https://example.com/options.git"
  remote: "git+https://github.com/example-org/nested-sync-direct.git"
EOF
echo "file" > "$canon_ad/README.md"
touch "$canon_ad/.gitignore"
git -C "$canon_ad" add README.md .gitignore .beads/config.yaml
git -C "$canon_ad" commit -q -m "Initial commit with direct child remote"
git -C "$canon_ad" push -q origin main

( cd "$canon_ad" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
( cd "$canon_ad" && bd dolt remote remove origin >/dev/null 2>&1 ) || true
( cd "$canon_ad" && bd dolt remote add --allow-git-origin origin "git+https://github.com/example-org/nested-sync-direct.git" >/dev/null 2>&1 ) || true

env -i HOME="$HOME" PATH="$PATH" REPO="example-org/nested-sync-direct" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_ad'
" >/dev/null 2>&1 || true

ad_options_remote=$(awk '
  /^sync:[[:space:]]*$/ { insync=1; next }
  insync && /^[[:space:]]+options:[[:space:]]*$/ { inoptions=1; next }
  inoptions && /^[[:space:]]+remote:[[:space:]]*/ { sub(/^[[:space:]]+remote:[[:space:]]*/, ""); gsub(/["'\'' ]/, ""); print; exit }
  /^[^[:space:]]/ { insync=0; inoptions=0 }
' "$canon_ad/.beads/config.yaml" 2>/dev/null || true)
[ "$ad_options_remote" = "https://example.com/options.git" ] && ok "16t1 nested options.remote under sync preserved with direct child" || bad "16t1 options.remote clobbered: got '$ad_options_remote'" ""

ad_sync_remote=$(awk '
  BEGIN { insync = 0; sync_indent = -1; child_indent = -1 }
  /^sync\.remote:[[:space:]]*/ {
    sub(/^sync\.remote:[[:space:]]*/, "")
    gsub(/["'\'' ]/, "")
    print
    exit
  }
  /^sync:[[:space:]]*$/ {
    insync = 1
    sync_indent = 0
    child_indent = -1
    next
  }
  insync {
    if ($0 ~ /^[[:space:]]*#/ || $0 ~ /^[[:space:]]*$/) next
    match($0, /^[[:space:]]*/)
    indent_len = RLENGTH
    if (indent_len <= sync_indent) {
      insync = 0
    } else {
      if (child_indent == -1) child_indent = indent_len
      if (indent_len == child_indent && $0 ~ /^[[:space:]]+remote:[[:space:]]*/) {
        sub(/^[[:space:]]+remote:[[:space:]]*/, "")
        gsub(/["'\'' ]/, "")
        print
        exit
      }
    }
  }
' "$canon_ad/.beads/config.yaml" 2>/dev/null || true)
[ "$ad_sync_remote" = "git+https://github.int.exe.xyz/example-org/nested-sync-direct.git" ] && ok "16t2 direct child sync remote updated to int mirror" || bad "16t2 direct child sync remote not updated: got '$ad_sync_remote'" ""

# Test 16u: beads sync remote fix in config.yaml survives ahead>0 fleet-jpz reset (fleet-6cu7)
repo_ae="$ROOT/repo-ae.git"
git init --bare -q -b main "$repo_ae"

canon_ae="$ROOT/canon-ae"
git clone -q "$repo_ae" "$canon_ae" 2>/dev/null
git -C "$canon_ae" config user.name "Test Committer"
git -C "$canon_ae" config user.email "test@example.com"
mkdir -p "$canon_ae/.beads"
cat > "$canon_ae/.beads/config.yaml" << 'EOF'
sync.remote: "git+https://github.com/example-org/audio-feed.git"
EOF
echo "file" > "$canon_ae/README.md"
touch "$canon_ae/.gitignore"
git -C "$canon_ae" add README.md .gitignore .beads/config.yaml
git -C "$canon_ae" commit -q -m "Initial commit with github.com remote"
git -C "$canon_ae" push -q origin main

( cd "$canon_ae" && bd init --non-interactive --setup-exclude --skip-agents --skip-hooks >/dev/null 2>&1 ) || true
git -C "$canon_ae" checkout -- .gitignore 2>/dev/null || true

# Set dolt remote back to github.com and add an ahead commit so ahead=1
( cd "$canon_ae" && bd dolt remote add --allow-git-origin origin "git+https://github.com/example-org/audio-feed.git" >/dev/null 2>&1 || true )
echo "# touch" >> "$canon_ae/.beads/config.yaml"
git -C "$canon_ae" commit -q -am "bd: initialize beads issue tracking"
ae_ahead_pre=$(git -C "$canon_ae" rev-list --count "refs/remotes/origin/main..HEAD")

ae_out=$(env -i HOME="$HOME" PATH="$PATH" REPO="example-org/audio-feed" "$BASH_BIN" --noprofile --norc -c "
  say()  { echo \"SAY: \$*\"; }
  warn() { echo \"WARN: \$*\"; }
  $beads_fn
  setup_canonical_beads '$canon_ae'
" 2>&1 || true)

ae_ahead_post=$(git -C "$canon_ae" rev-list --count "refs/remotes/origin/main..HEAD")
ae_rescued_branch=$(git -C "$canon_ae" branch --list 'fleet/rescued-*' | tr -d ' *' | head -n1)
ae_cfg_remote=$(awk '
  /^sync\.remote:[[:space:]]*/ {
    sub(/^sync\.remote:[[:space:]]*/, "")
    gsub(/["'\'' ]/, "")
    print
    exit
  }
' "$canon_ae/.beads/config.yaml" 2>/dev/null || true)
ae_dolt_remote=$( ( cd "$canon_ae" && bd dolt remote list 2>/dev/null | awk '$1 == "origin" {print $2}' ) || true )

[ "$ae_ahead_pre" -eq 1 ] && [ "$ae_ahead_post" -eq 0 ] && [ -n "$ae_rescued_branch" ] && ok "16u1 ahead commit was rescued and canonical checkout was reset to origin/main" || bad "16u1 ahead reset failed: pre=$ae_ahead_pre post=$ae_ahead_post branch=$ae_rescued_branch" ""
[ "$ae_cfg_remote" = "git+https://github.int.exe.xyz/example-org/audio-feed.git" ] && ok "16u2 config.yaml retains int mirror remote after ahead>0 reset (fleet-6cu7)" || bad "16u2 config.yaml reverted: got '$ae_cfg_remote'" ""
[ "$ae_dolt_remote" = "git+https://github.int.exe.xyz/example-org/audio-feed.git" ] && ok "16u3 dolt remote retains int mirror after ahead>0 reset (fleet-6cu7)" || bad "16u3 dolt remote reverted: got '$ae_dolt_remote'" ""
hasnt "$ae_out" "reset reverted beads config sync.remote" "16u4 no warning about reverted sync.remote emitted"

echo
if [ "$FAIL" -gt 0 ]; then
  echo "Failed tests ($FAIL):"
  for f in "${FAILED_TESTS[@]}"; do
    echo "  - $f"
  done
fi
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

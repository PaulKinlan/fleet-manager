#!/usr/bin/env bash
# tests/auth-broker.test.sh — regression and behavior tests for remote/auth-broker.sh
# Verifies claude expiresAt=0 sentinel handling (fleet-d5bm):
# - expiresAt=0 sentinel with successful probe builds credential bundle and avoids false warning
# - genuine expired tokens or failed refresh probes report expired and withhold brokering
# - unexpired tokens (> now_ms) build credential bundle without probe
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0; FAIL=0

ok()   { PASS=$((PASS + 1)); printf "  ok %02d - %s\n" "$PASS" "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf "  NOT OK - %s\n" "$1"; echo "    line: ${BASH_LINENO[0]}"; }
has()  { [[ "$1" == *"$2"* ]] && ok "$3" || { bad "$3"; echo "    expected to find: '$2'"; echo "    got: '$1'"; }; }
nhas() { [[ "$1" != *"$2"* ]] && ok "$3" || { bad "$3"; echo "    expected NOT to find: '$2'"; echo "    got: '$1'"; }; }

echo "1..14"

# fleet-fzceg: an absent probe is not a pass. Self-contained so it does not depend on the harness above.
echo "# --- test 15: an ABSENT muse-fresh.sh must refuse the muse push (fleet-fzceg) ---"
FT=$(mktemp -d); mkdir -p "$FT/home/.fleet" "$FT/home/fleet/remote" "$FT/home/fleet/bin" "$FT/home/.pi/agent" "$FT/home/.claude" "$FT/home/fleet"
cp "$HERE/fleet.conf" "$FT/home/fleet/fleet.conf"
echo '{"claude":{"type":"oauth","expires":0}}' > "$FT/home/.pi/agent/auth.json"
echo 'FLEET_VM=test-hub' > "$FT/home/.fleet/env"
printf '#!/bin/bash\necho "$*" >> "%s/pushes"\nexit 0\n' "$FT" > "$FT/home/fleet/bin/fleet"; chmod +x "$FT/home/fleet/bin/fleet"
printf '#!/bin/bash\necho "{\"meta\":{\"api_key\":\"fixture\"}}"\nexit 0\n' > "$FT/home/fleet/remote/muse-cred.sh"
chmod +x "$FT/home/fleet/remote/muse-cred.sh"
# muse-fresh.sh deliberately ABSENT from this bundle
out15=$(HOME="$FT/home" FLEET_SHARED_MUSE=1 FLEET_AUTH_VMS=fake bash "$HERE/remote/auth-broker.sh" 2>&1)
has "$out15" "MUSE LOGIN CANNOT BE CHECKED" "15a an absent probe is reported as uncheckable, not as a pass"
nhas "$out15" "pushed the muse login" "15b and the muse login is NOT pushed to the VM"
nhas "$(cat "$FT/pushes" 2>/dev/null || true)" "meta" "15c no push carried the muse credential bundle"
# the control: the same fixture WITH a failing probe refuses too
printf '#!/bin/bash\nexit 1\n' > "$FT/home/fleet/remote/muse-fresh.sh"; chmod +x "$FT/home/fleet/remote/muse-fresh.sh"
: > "$FT/pushes"
out15b=$(HOME="$FT/home" FLEET_SHARED_MUSE=1 FLEET_AUTH_VMS=fake bash "$HERE/remote/auth-broker.sh" 2>&1)
has "$out15b" "MUSE LOGIN IS DEAD" "15d a failing probe refuses with its own sentence"
nhas "$(cat "$FT/pushes" 2>/dev/null || true)" "meta" "15e and also pushes no muse credential"
rm -rf "$FT"

echo "# --- test 1: syntax check ---"
bash -n "$HERE/remote/auth-broker.sh" && ok "remote/auth-broker.sh syntax is valid" || bad "remote/auth-broker.sh syntax failed"

# Hermetic test environment
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
MOCK_BIN="$TEST_DIR/bin"
mkdir -p "$MOCK_BIN" "$TEST_DIR/home/.fleet" "$TEST_DIR/home/.pi/agent" "$TEST_DIR/home/.claude" "$TEST_DIR/home/fleet/bin"
cp -r "$HERE/fleet.conf" "$TEST_DIR/home/fleet/"
cat > "$TEST_DIR/home/.fleet/env" <<'EOF'
FLEET_VM=test-hub
EOF

# Dummy auth.json so auth-broker proceeds past line 11
echo '{"claude":{"type":"oauth","expires":0}}' > "$TEST_DIR/home/.pi/agent/auth.json"

# Mock fleet CLI to prevent network calls during testing and capture push command
cat > "$TEST_DIR/home/fleet/bin/fleet" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "sh" ]; then
  echo "\$3" > "$TEST_DIR/last_fleet_sh_cmd"
fi
exit 0
EOF
chmod +x "$TEST_DIR/home/fleet/bin/fleet"

# Mock claude CLI
MOCK_CLAUDE="$MOCK_BIN/claude"

run_broker() {
  HOME="$TEST_DIR/home" PATH="$MOCK_BIN:$PATH" FLEET_SHARED_OAUTH="claude" FLEET_AUTH_VMS="mock-vm" bash "$HERE/remote/auth-broker.sh" 2>&1
}

NOW_MS=$(( $(date +%s) * 1000 ))
FUTURE_MS=$(( NOW_MS + 86400 * 1000 * 30 ))
PAST_MS=$(( NOW_MS - 3600 * 1000 * 2 ))

echo "# --- test 2: expiresAt=0 sentinel with working probe (fleet-d5bm) ---"
cat > "$TEST_DIR/home/.claude/.credentials.json" <<EOF
{
  "claudeAiOauth": {
    "accessToken": "sk-ant-test-token",
    "refreshToken": "rt-test-token",
    "expiresAt": 0,
    "refreshTokenExpiresAt": $FUTURE_MS
  }
}
EOF
cat > "$MOCK_CLAUDE" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$MOCK_CLAUDE"

out=$(run_broker)
nhas "$out" "claude login expired on hub" "expiresAt=0 does not emit false expired notice"
nhas "$out" "claude refresh call failed" "successful probe does not log refresh failure"

echo "# --- test 2b: ccb bundle is built and pushed with hub-brokered refreshToken ---"
pushed_cmd=$(cat "$TEST_DIR/last_fleet_sh_cmd" 2>/dev/null || echo "")
has "$pushed_cmd" "echo '" "fleet sh received credentials bundle"
pushed_b64=$(echo "$pushed_cmd" | grep -o "echo '[^']*' | base64 -d > ~/.claude/.credentials.json" | cut -d"'" -f2 || echo "")
pushed_json=$(echo "$pushed_b64" | base64 -d 2>/dev/null || echo "{}")
rt=$(echo "$pushed_json" | jq -r '.claudeAiOauth.refreshToken // "MISSING"')
[[ "$rt" == "hub-brokered" ]] && ok "ccb bundle has hub-brokered refreshToken" || bad "ccb bundle missing hub-brokered refreshToken"

echo "# --- test 3: expiresAt=0 sentinel with failing probe ---"
cat > "$TEST_DIR/home/.claude/.credentials.json" <<EOF
{
  "claudeAiOauth": {
    "accessToken": "sk-ant-test-token",
    "refreshToken": "rt-test-token",
    "expiresAt": 0,
    "refreshTokenExpiresAt": $FUTURE_MS
  }
}
EOF
cat > "$MOCK_CLAUDE" <<'EOF'
#!/usr/bin/env bash
echo "401 Unauthorized" >&2
exit 1
EOF
chmod +x "$MOCK_CLAUDE"

out=$(run_broker)
has "$out" "auth-broker: claude refresh call failed" "failing probe logs refresh failure"
has "$out" "auth-broker: claude login expired on hub - run: claude auth login" "failing probe reports expired login"

echo "# --- test 4: genuinely expired access token with failing probe ---"
cat > "$TEST_DIR/home/.claude/.credentials.json" <<EOF
{
  "claudeAiOauth": {
    "accessToken": "sk-ant-test-token",
    "refreshToken": "rt-test-token",
    "expiresAt": $PAST_MS,
    "refreshTokenExpiresAt": $FUTURE_MS
  }
}
EOF
cat > "$MOCK_CLAUDE" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$MOCK_CLAUDE"

out=$(run_broker)
has "$out" "auth-broker: claude refresh call failed" "expired token with failed probe logs refresh failure"
has "$out" "auth-broker: claude login expired on hub - run: claude auth login" "expired token reports expired login"

echo "# --- test 5: unexpired access token (future expiresAt) skips probe ---"
cat > "$TEST_DIR/home/.claude/.credentials.json" <<EOF
{
  "claudeAiOauth": {
    "accessToken": "sk-ant-test-token",
    "refreshToken": "rt-test-token",
    "expiresAt": $FUTURE_MS,
    "refreshTokenExpiresAt": $FUTURE_MS
  }
}
EOF
cat > "$MOCK_CLAUDE" <<EOF
#!/usr/bin/env bash
touch "$TEST_DIR/probe_called"
exit 0
EOF
chmod +x "$MOCK_CLAUDE"
rm -f "$TEST_DIR/probe_called"

out=$(run_broker)
[ ! -f "$TEST_DIR/probe_called" ] && ok "unexpired token does not call refresh probe" || bad "unexpired token unexpectedly called refresh probe"
nhas "$out" "claude login expired on hub" "unexpired token does not emit expired notice"

echo "# --- test 6: expired refreshTokenExpiresAt reports expired even if probe passes ---"
cat > "$TEST_DIR/home/.claude/.credentials.json" <<EOF
{
  "claudeAiOauth": {
    "accessToken": "sk-ant-test-token",
    "refreshToken": "rt-test-token",
    "expiresAt": 0,
    "refreshTokenExpiresAt": $PAST_MS
  }
}
EOF
cat > "$MOCK_CLAUDE" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$MOCK_CLAUDE"

out=$(run_broker)
has "$out" "auth-broker: claude login expired on hub - run: claude auth login" "expired refresh token reports expired login"

echo "# --- test 7: missing access token reports expired ---"
cat > "$TEST_DIR/home/.claude/.credentials.json" <<EOF
{
  "claudeAiOauth": {
    "refreshToken": "rt-test-token",
    "expiresAt": 0,
    "refreshTokenExpiresAt": $FUTURE_MS
  }
}
EOF
out=$(run_broker)
has "$out" "auth-broker: claude login expired on hub - run: claude auth login" "missing access token reports expired login"

echo "# --- test 7b: empty access token reports expired ---"
cat > "$TEST_DIR/home/.claude/.credentials.json" <<EOF
{
  "claudeAiOauth": {
    "accessToken": "",
    "refreshToken": "rt-test-token",
    "expiresAt": 0,
    "refreshTokenExpiresAt": $FUTURE_MS
  }
}
EOF
out=$(run_broker)
has "$out" "auth-broker: claude login expired on hub - run: claude auth login" "empty access token reports expired login"

# fleet (2026-10-14): Codex died because the hub's own auth.json held the VMs' placeholder refresh token.
echo "# --- test 8: the broker never pushes to the hub itself ---"
HT=$(mktemp -d); mkdir -p "$HT/home/.fleet" "$HT/home/fleet/bin" "$HT/home/.pi/agent"
cp "$HERE/fleet.conf" "$HT/home/fleet/fleet.conf"; echo 'FLEET_VM=fleet-manager' > "$HT/home/.fleet/env"
printf '#!/bin/bash\necho "$*" >> "%s/pushes"\nexit 0\n' "$HT" > "$HT/home/fleet/bin/fleet"; chmod +x "$HT/home/fleet/bin/fleet"
FUT=$(( ($(date +%s) + 7200) * 1000 ))
echo "{\"openai-codex\":{\"type\":\"oauth\",\"access\":\"a1\",\"refresh\":\"REAL-RT\",\"expires\":$FUT}}" > "$HT/home/.pi/agent/auth.json"
out8=$(HOME="$HT/home" FLEET_SHARED_OAUTH="openai-codex" FLEET_SHARED_OAUTH_FULL="" FLEET_AUTH_VMS="fleet-manager other-vm" bash "$HERE/remote/auth-broker.sh" 2>&1)
has "$out8" "not pushing to fleet-manager" "8a the hub is refused as a push target"
nhas "$(cat "$HT/pushes")" "sh fleet-manager" "8b no fleet sh to the hub"
has "$(cat "$HT/pushes")" "sh other-vm" "8c other VMs still get the push"
has "$(jq -r '."openai-codex".refresh' "$HT/home/.fleet/oauth-lastgood.json")" "REAL-RT" "8d the real refresh token is kept as last-good"
[ "$(stat -c %a "$HT/home/.fleet/oauth-lastgood.json")" = 600 ] && ok "8e last-good is 0600" || bad "8e last-good is 0600"

echo "# --- test 9: a stomped hub refresh token is restored from last-good ---"
echo "{\"openai-codex\":{\"type\":\"oauth\",\"access\":\"a2\",\"refresh\":\"hub-brokered\",\"expires\":$FUT}}" > "$HT/home/.pi/agent/auth.json"
: > "$HT/pushes"
out9=$(HOME="$HT/home" FLEET_SHARED_OAUTH="openai-codex" FLEET_SHARED_OAUTH_FULL="" FLEET_AUTH_VMS="other-vm" bash "$HERE/remote/auth-broker.sh" 2>&1)
has "$out9" "restored the last good one" "9a the broker says it healed the hub"
has "$(jq -r '."openai-codex".refresh' "$HT/home/.pi/agent/auth.json")" "REAL-RT" "9b the hub holds the real refresh token again"
[ ! -e "$HT/home/.pi/agent/auth.json.lock" ] && ok "9c the auth.json lock is released" || bad "9c the auth.json lock is released"

echo "# --- test 10: stomped with nothing saved says to log in ---"
rm -f "$HT/home/.fleet/oauth-lastgood.json"
echo "{\"openai-codex\":{\"type\":\"oauth\",\"access\":\"a2\",\"refresh\":\"hub-brokered\",\"expires\":$FUT}}" > "$HT/home/.pi/agent/auth.json"
out10=$(HOME="$HT/home" FLEET_SHARED_OAUTH="openai-codex" FLEET_SHARED_OAUTH_FULL="" FLEET_AUTH_VMS="other-vm" bash "$HERE/remote/auth-broker.sh" 2>&1)
has "$out10" "log in again" "10a no saved credential: the operator is told to log in"
rm -rf "$HT"

echo "# --- summary ---"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

#!/usr/bin/env bash
# tests/hub-setup.test.sh — regression tests for remote/hub-setup.sh (fleet-xkvx)
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0; FAIL=0

ok()   { PASS=$((PASS + 1)); printf "  ok %02d - %s\n" "$PASS" "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf "  NOT OK - %s\n" "$1"; echo "    line: ${BASH_LINENO[0]}"; }
has()  { [[ "$1" == *"$2"* ]] && ok "$3" || { bad "$3"; echo "    expected to find: '$2'"; echo "    got: '$1'"; }; }
nhas() { [[ "$1" != *"$2"* ]] && ok "$3" || { bad "$3"; echo "    expected NOT to find: '$2'"; echo "    got: '$1'"; }; }

echo "1..25"

# 1. Syntax check
bash -n "$HERE/remote/hub-setup.sh" && ok "1. hub-setup.sh syntax is valid" || bad "1. syntax check failed"

TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
MOCK_HOME="$TEST_DIR/home"
mkdir -p "$MOCK_HOME/fleet" "$MOCK_HOME/.fleet"
cp -r "$HERE/systemd" "$MOCK_HOME/fleet/"
cp "$HERE/fleet.conf" "$MOCK_HOME/fleet/"
# Mirror the shipped remote scripts, not a stale hand-maintained subset. Later stub only
# the commands this fixture intentionally does not exercise.
mkdir -p "$MOCK_HOME/fleet/remote" "$MOCK_HOME/fleet/bin"
cp "$HERE"/remote/*.sh "$MOCK_HOME/fleet/remote/"
cp "$HERE/bin/fleet-disk-hygiene" "$MOCK_HOME/fleet/bin/"

# 2. Hostile FLEET_HUB with command substitution is refused and never executed (P0 fleet-xkvx)
INJ_MARKER="$TEST_DIR/injected_marker"
rm -f "$INJ_MARKER"
cat > "$MOCK_HOME/.fleet/local.conf" <<EOF
FLEET_HUB='/tmp/tmpz8015oes/repo\$(touch "$INJ_MARKER")'
EOF

set +e
out=$(HOME="$MOCK_HOME" bash "$HERE/remote/hub-setup.sh" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] && ok "2a hostile FLEET_HUB with substitution exits with rc 2" || bad "2a did not exit 2 (rc=$rc)"
[ ! -f "$INJ_MARKER" ] && ok "2b command substitution was NEVER executed" || bad "2b hostile substitution executed"
has "$out" "refusing invalid FLEET_HUB identifier" "2c refusal message explains reason"
[ ! -f "$MOCK_HOME/.fleet/env" ] && ok "2d ~/.fleet/env was NOT written with hostile value" || bad "2d ~/.fleet/env was created"

# 2e: Audit log records refusal using %q
audit_log="$MOCK_HOME/.fleet/provision-calls.log"
[ -f "$audit_log" ] && ok "2e provision-calls.log was created" || bad "2e provision-calls.log missing"
has "$(cat "$audit_log" 2>/dev/null)" "refused entry=" "2f refusal was recorded in audit log"
has "$(cat "$audit_log" 2>/dev/null)" "touch" "2g escaped entry preserved in audit log"

# 3. Path injection in FLEET_HUB is refused
cat > "$MOCK_HOME/.fleet/local.conf" <<'EOF'
FLEET_HUB="/tmp/tmpdeadroot/repo-b"
EOF
set +e
out=$(HOME="$MOCK_HOME" bash "$HERE/remote/hub-setup.sh" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] && ok "3a path in FLEET_HUB exits with rc 2" || bad "3a did not exit 2 (rc=$rc)"
has "$out" "refusing invalid FLEET_HUB identifier" "3b path refusal message explains reason"

# 4. Sed delimiter '#' injection in FLEET_HUB is refused
cat > "$MOCK_HOME/.fleet/local.conf" <<'EOF'
FLEET_HUB="fleet#manager"
EOF
set +e
out=$(HOME="$MOCK_HOME" bash "$HERE/remote/hub-setup.sh" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] && ok "4a sed delimiter # in FLEET_HUB exits with rc 2" || bad "4a did not exit 2 (rc=$rc)"
has "$out" "refusing invalid FLEET_HUB identifier" "4b delimiter refusal message explains reason"

# 5. Invalid FLEET_INBOX_PORT is refused
cat > "$MOCK_HOME/.fleet/local.conf" <<'EOF'
FLEET_HUB="fleet-manager"
FLEET_INBOX_PORT="7777#inject"
EOF
set +e
out=$(HOME="$MOCK_HOME" bash "$HERE/remote/hub-setup.sh" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] && ok "5a invalid FLEET_INBOX_PORT exits with rc 2" || bad "5a did not exit 2 (rc=$rc)"
has "$out" "refusing invalid FLEET_INBOX_PORT" "5b port refusal message explains reason"
[ -f "$MOCK_HOME/.fleet/provision-calls.log" ] && ok "5c provision-calls.log was created for port refusal" || bad "5c provision-calls.log missing"
has "$(cat "$MOCK_HOME/.fleet/provision-calls.log" 2>/dev/null)" "refused invalid FLEET_INBOX_PORT: 7777#inject" "5d port refusal recorded in audit log"

# 6. Valid FLEET_HUB writes clean ~/.fleet/env and interpolates cleanly into service unit
MOCK_ETC="$TEST_DIR/etc"
mkdir -p "$MOCK_ETC/systemd/system"
mkdir -p "$MOCK_HOME/.local/bin" "$MOCK_HOME/fleet/remote" "$MOCK_HOME/fleet/bin" "$MOCK_HOME/.pi/agent"
echo "{}" > "$MOCK_HOME/.pi/agent/settings.json"
cat > "$MOCK_HOME/.local/bin/sudo" <<EOF
#!/usr/bin/env bash
# Intercept and redirect /etc writes into mock directory (prevents host mutation)
args=()
for arg in "\$@"; do
  if [[ "\$arg" == /etc/* ]]; then
    rel="\${arg#/etc/}"
    mkdir -p "$MOCK_ETC/\$(dirname "\$rel")"
    args+=("$MOCK_ETC/\$rel")
  else
    args+=("\$arg")
  fi
done
exec "\${args[@]}"
EOF
cat > "$MOCK_HOME/.local/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = show ]; then
  case "$4" in
    FragmentPath) echo "/etc/systemd/system/$2" ;;
    User) id -un ;;
    Group) id -gn ;;
    Environment) echo "HOME=$HOME PATH=$PATH" ;;
  esac
fi
exit 0
EOF
cat > "$MOCK_HOME/.local/bin/curl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$MOCK_HOME/.local/bin/pi" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$MOCK_HOME/.local/bin/sudo" "$MOCK_HOME/.local/bin/systemctl" "$MOCK_HOME/.local/bin/curl" "$MOCK_HOME/.local/bin/pi"

cat > "$MOCK_HOME/.fleet/local.conf" <<'EOF'
FLEET_HUB="fleet-manager"
FLEET_INBOX_PORT=7777
FLEET_PI_PACKAGES=""
FLEET_HUB_EXTRA_PACKAGES=""
EOF
# Stub scripts called by hub-setup.sh
for s in pi-config.sh migrate-lanes.sh headless-lanes.sh vmui-install.sh skills.sh lanes.sh; do
  cat > "$MOCK_HOME/fleet/remote/$s" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
  chmod +x "$MOCK_HOME/fleet/remote/$s"
done

# Run hub-setup with PATH prepending stub tools
set +e
out=$(PATH="$MOCK_HOME/.local/bin:$PATH" HOME="$MOCK_HOME" bash "$HERE/remote/hub-setup.sh" 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] && ok "6a hub-setup.sh completed with exit code 0" || bad "6a hub-setup.sh failed (rc=$rc): $out"
[ -f "$MOCK_HOME/.fleet/env" ] && ok "6b ~/.fleet/env was written on valid FLEET_HUB" || bad "6b ~/.fleet/env not written"
has "$(cat "$MOCK_HOME/.fleet/env")" "export FLEET_VM=fleet-manager" "6c env contains valid FLEET_VM"
has "$(cat "$MOCK_HOME/.fleet/env")" "FLEET_HUB=fleet-manager" "6d env contains valid FLEET_HUB"
[ -f "$MOCK_ETC/systemd/system/fleet-inbox.service" ] && ok "6e fleet-inbox.service written to isolated mock etc" || bad "6e fleet-inbox.service missing"
inbox_unit="$(cat "$MOCK_ETC/systemd/system/fleet-inbox.service" 2>/dev/null || true)"
has "$inbox_unit" "Environment=FLEET_VM=fleet-manager" "6f unit file contains interpolated FLEET_VM"
has "$inbox_unit" "Environment=FLEET_INBOX_PORT=7777" "6g unit file contains interpolated FLEET_INBOX_PORT"
nhas "$inbox_unit" "@VM@" "6h unit file contains no unexpanded @VM@ marker"
nhas "$inbox_unit" "@PORT@" "6i unit file contains no unexpanded @PORT@ marker"

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

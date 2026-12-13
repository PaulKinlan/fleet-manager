#!/usr/bin/env bash
# tests/factory-nightly-pins.test.sh — regression tests for tool-pin preflight in remote/factory-nightly.sh (fleet-xh89)
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$HERE/remote/factory-nightly.sh"

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf "  ok %02d - %s\n" "$PASS" "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf "  NOT OK - %s\n" "$1"; echo "    line: ${BASH_LINENO[0]}"; }
has()  { [[ "$1" == *"$2"* ]] && ok "$3" || { bad "$3"; echo "    expected to find: '$2'"; echo "    got: '$1'"; }; }
nhas() { [[ "$1" != *"$2"* ]] && ok "$3" || { bad "$3"; echo "    expected NOT to find: '$2'"; echo "    got: '$1'"; }; }

echo "1..15"

# 1. Syntax check
bash -n "$SCRIPT" && ok "1. factory-nightly.sh syntax is valid" || bad "1. syntax check failed"

# 2. Structure check: script invokes generate-tool-pins.sh with --lookup-path and same-directory temp file
if grep -q 'tmp_pins=\$(mktemp "\$HOME/\.config/factory/tools\.pins\..*\.yaml"' "$SCRIPT"; then
  ok "2. factory-nightly.sh confines temporary pins file to config directory"
else
  bad "2. temp file not confined to config directory"
fi

# 3. Structure check: exports FACTORY_TOOL_PINS
if grep -q 'export FACTORY_TOOL_PINS="\$HOME/\.config/factory/tools\.pins\.yaml"' "$SCRIPT"; then
  ok "3. factory-nightly.sh exports FACTORY_TOOL_PINS pointing to config file"
else
  bad "3. missing export FACTORY_TOOL_PINS"
fi

# Behavioural testing with mock environment
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
MOCK_HOME="$TEST_DIR/home"
mkdir -p "$MOCK_HOME/.fleet" "$MOCK_HOME/.config/factory" "$MOCK_HOME/agents/tools" "$MOCK_HOME/fleet/remote" "$MOCK_HOME/fleet/bin"
LOG="$TEST_DIR/test.log"

# Extract preflight block
PREFLIGHT_BLOCK=$(awk '/^# Preflight: regenerate host tool pins/{f=1} f{print} /^export FACTORY_TOOL_PINS=/{print; exit}' "$SCRIPT")
if [ -z "$PREFLIGHT_BLOCK" ]; then
  echo "FIXTURE ERROR: failed to extract preflight block from $SCRIPT" >&2
  exit 1
fi

# 4. Successful generator creates tools.pins.yaml and logs success
cat > "$MOCK_HOME/agents/tools/generate-tool-pins.sh" << 'EOF'
#!/usr/bin/env bash
target="${3:-$HOME/.config/factory/tools.pins.yaml}"
echo "bwrap: { path: /usr/bin/bwrap, sha256: 1234 }" > "$target"
echo "generated pins"
exit 0
EOF
chmod +x "$MOCK_HOME/agents/tools/generate-tool-pins.sh"
: > "$LOG"

set +e
out=$(HOME="$MOCK_HOME" LOG="$LOG" bash -c "$PREFLIGHT_BLOCK" 2>&1)
rc=$?
set -e

[ "$rc" -eq 0 ] && ok "4a preflight block executes cleanly on success" || bad "4a preflight failed (rc=$rc)"
[ -f "$MOCK_HOME/.config/factory/tools.pins.yaml" ] && ok "4b tools.pins.yaml created by generator" || bad "4b tools.pins.yaml missing"
has "$(cat "$LOG")" "generated tool pins in" "4c successful generation logged"

# 5. Generator absent and no pins file -> fails closed with exit 1 (Finding P1 #1)
rm -f "$MOCK_HOME/.config/factory/tools.pins.yaml" "$MOCK_HOME/agents/tools/generate-tool-pins.sh"
: > "$LOG"

set +e
out=$(HOME="$MOCK_HOME" LOG="$LOG" D="main" sha="1234" FACTORY_REV="test" FLEET_VM="test-vm" bash -c "$PREFLIGHT_BLOCK" 2>&1)
rc=$?
set -e

[ "$rc" -eq 1 ] && ok "5a absent generator without pins file fails closed with exit 1" || bad "5a expected exit 1, got $rc"
has "$(cat "$LOG")" "generator absent" "5b absent generator logged"

# 6. Generator failure with existing pins file does NOT corrupt or destroy existing pins (Finding P1 #2)
echo "ORIGINAL_VALID_PINS_CONTENT" > "$MOCK_HOME/.config/factory/tools.pins.yaml"
cat > "$MOCK_HOME/agents/tools/generate-tool-pins.sh" << 'EOF'
#!/usr/bin/env bash
target="${3:-$HOME/.config/factory/tools.pins.yaml}"
echo "CORRUPTED_PARTIAL_WRITE" > "$target"
echo "fatal: disk full error" >&2
exit 1
EOF
chmod +x "$MOCK_HOME/agents/tools/generate-tool-pins.sh"
: > "$LOG"

set +e
out=$(HOME="$MOCK_HOME" LOG="$LOG" D="main" sha="1234" FACTORY_REV="test" FLEET_VM="test-vm" bash -c "$PREFLIGHT_BLOCK" 2>&1)
rc=$?
set -e

[ "$rc" -eq 0 ] && ok "6a preflight does not abort when fallback pins file exists" || bad "6a failed on existing fallback (rc=$rc)"
[ "$(cat "$MOCK_HOME/.config/factory/tools.pins.yaml")" = "ORIGINAL_VALID_PINS_CONTENT" ] && ok "6b existing pins file preserved byte-for-byte on failed generation" || bad "6b existing pins file was corrupted!"
has "$(cat "$LOG")" "tool-pin generation failed" "6c generation failure logged"
tmp_count=$(ls "$MOCK_HOME/.config/factory/tools.pins."*.yaml 2>/dev/null | grep -v 'tools\.pins\.yaml$' || true)
tmp_n=$(echo "$tmp_count" | grep -c '[^[:space:]]' || true)
[ "$tmp_n" -eq 0 ] && ok "6d temporary pins file cleaned up after failure" || bad "6d temporary files leaked: $tmp_count"

# 7. Temp file allocation failure retains existing pins (P1 review finding)
echo "ORIGINAL_VALID_PINS_CONTENT_CASE7" > "$MOCK_HOME/.config/factory/tools.pins.yaml"
mkdir -p "$MOCK_HOME/.local/bin"
# Stub mktemp to fail
cat > "$MOCK_HOME/.local/bin/mktemp" << 'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$MOCK_HOME/.local/bin/mktemp"

set +e
out=$(PATH="$MOCK_HOME/.local/bin:$PATH" HOME="$MOCK_HOME" LOG="$LOG" D="main" sha="1234" FACTORY_REV="test" FLEET_VM="test-vm" bash -c "$PREFLIGHT_BLOCK" 2>&1)
rc=$?
set -e
rm -f "$MOCK_HOME/.local/bin/mktemp"

[ "$rc" -eq 0 ] && ok "7a preflight succeeds using existing pins when temp file allocation fails" || bad "7a preflight failed on mktemp failure (rc=$rc)"
[ "$(cat "$MOCK_HOME/.config/factory/tools.pins.yaml")" = "ORIGINAL_VALID_PINS_CONTENT_CASE7" ] && ok "7b existing pins preserved when temp allocation fails" || bad "7b existing pins damaged on mktemp failure"
has "$(cat "$LOG")" "failed to allocate temp file" "7c mktemp failure logged"

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

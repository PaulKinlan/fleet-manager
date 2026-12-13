#!/usr/bin/env bash
# tests/fleet-env.test.sh — verify fleet-wide shared env distribution, provisioning preservation,
# --b64 sync transport, and live ~/.fleet/env status reporting (fleet-hhrd).
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0; FAIL=0

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }

ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT

# 1. remote/push-env.sh behavior: stdin, --b64, identifier validation, marked block preservation, empty object clearing
echo "1. remote/push-env.sh execution and marked block updating"
MOCK_HOME="$ROOT/mock-push"
mkdir -p "$MOCK_HOME/.fleet" "$MOCK_HOME/fleet"
ln -s "$HERE" "$MOCK_HOME/fleet/repo"

# 1a: push via stdin writes to ~/.fleet/env and ~/.fleet/env-vars.json
echo '{"FOO":"bar","BAZ":"qux 123"}' | HOME="$MOCK_HOME" bash "$HERE/remote/push-env.sh" >/dev/null
[ -s "$MOCK_HOME/.fleet/env" ] && ok "1a ~/.fleet/env written by push-env" || bad "1a ~/.fleet/env missing"
[ -s "$MOCK_HOME/.fleet/env-vars.json" ] && ok "1b ~/.fleet/env-vars.json written by push-env" || bad "1b ~/.fleet/env-vars.json missing"
has "$(cat "$MOCK_HOME/.fleet/env")" "export FOO='bar'" "1c FOO exported in ~/.fleet/env"
has "$(cat "$MOCK_HOME/.fleet/env")" "export BAZ='qux 123'" "1d BAZ exported in ~/.fleet/env"

# 1b: push via --b64 works without stdin
b64_val=$(printf '{"NPM_TOKEN":"npm_test123"}' | base64 -w0)
HOME="$MOCK_HOME" bash "$HERE/remote/push-env.sh" --b64 "$b64_val" >/dev/null
has "$(cat "$MOCK_HOME/.fleet/env")" "# secret: NPM_TOKEN" "1e --b64 updates ~/.fleet/env (secret as a marker)"
hasnt "$(cat "$MOCK_HOME/.fleet/env")" "npm_test123" "1e2 secret VALUE is not in the sourced ~/.fleet/env (fleet-eyb3)"
has "$(cat "$MOCK_HOME/.fleet/secrets.env")" "export NPM_TOKEN='npm_test123'" "1e3 secret value is in ~/.fleet/secrets.env"
[ "$(stat -c %a "$MOCK_HOME/.fleet/secrets.env")" = 600 ] && ok "1e4 secrets.env is 0600" || bad "1e4 secrets.env mode $(stat -c %a "$MOCK_HOME/.fleet/secrets.env")"
has "$(cat "$MOCK_HOME/.npmrc")" "//registry.npmjs.org/:_authToken=npm_test123" "1e5 NPM_TOKEN written to ~/.npmrc for npm"
[ "$(HOME="$MOCK_HOME" "$HERE/bin/fleet-secret" NPM_TOKEN)" = npm_test123 ] && ok "1e6 fleet-secret NAME prints the value" || bad "1e6 fleet-secret NAME"
[ "$(HOME="$MOCK_HOME" "$HERE/bin/fleet-secret" run -- bash -c 'echo "$NPM_TOKEN"')" = npm_test123 ] && ok "1e7 fleet-secret run exports secrets to one command" || bad "1e7 fleet-secret run"
[ -z "$(HOME="$MOCK_HOME" bash -c '. "$HOME/.fleet/env"; echo "${NPM_TOKEN:-}"')" ] && ok "1e8 sourcing ~/.fleet/env does not export the secret" || bad "1e8 secret exported"
hasnt "$(cat "$MOCK_HOME/.fleet/env")" "export FOO=" "1f previous keys removed when full object replaced"

# 1c: push-env preserves hand-edited lines outside marked block
echo "export CUSTOM_LOCAL_VAR=persists" >> "$MOCK_HOME/.fleet/env"
b64_val2=$(printf '{"NEW_VAR":"value2"}' | base64 -w0)
HOME="$MOCK_HOME" bash "$HERE/remote/push-env.sh" --b64 "$b64_val2" >/dev/null
has "$(cat "$MOCK_HOME/.fleet/env")" "export CUSTOM_LOCAL_VAR=persists" "1g hand-edited custom line preserved across push-env"
has "$(cat "$MOCK_HOME/.fleet/env")" "export NEW_VAR='value2'" "1h new var present in updated block"

# 1d: refuses non-identifier names
err_bad_id=$(echo '{"BAD-NAME":"1"}' | HOME="$MOCK_HOME" bash "$HERE/remote/push-env.sh" 2>&1 || true)
has "$err_bad_id" "refusing non-identifier names" "1i push-env rejects invalid identifier names"

# 1e: pushing empty object {} clears previous exports and leaves record empty
b64_empty=$(printf '{}' | base64 -w0)
HOME="$MOCK_HOME" bash "$HERE/remote/push-env.sh" --b64 "$b64_empty" >/dev/null
hasnt "$(cat "$MOCK_HOME/.fleet/env")" "export NEW_VAR=" "1j empty object {} clears previously exported vars"
has "$(cat "$MOCK_HOME/.fleet/env")" "export CUSTOM_LOCAL_VAR=persists" "1k custom hand-edited lines preserved when block emptied"
[ "$(cat "$MOCK_HOME/.fleet/env-vars.json")" = "{}" ] && ok "1l durable record updated to empty object {}" || bad "1l record not empty object"

# 2. remote/provision.sh preservation of hub-managed env vars and custom lines
echo "2. remote/provision.sh ~/.fleet/env preservation"
PROV_HOME="$ROOT/mock-prov"
mkdir -p "$PROV_HOME/.fleet"; ln -s "$HERE" "$PROV_HOME/fleet"
BEGIN="# --- fleet env vars (hub-managed; edit with: fleet env set NAME=value) ---"
END="# --- end fleet env vars ---"

# Set up initial ~/.fleet/env with base vars, custom line, and hub-managed block
cat > "$PROV_HOME/.fleet/env" << EOF
export FLEET_VM=test-vm FLEET_PROJECT=test-vm FLEET_PROJECT_DIR=/home/test FLEET_REPO_DIR=/home/test FLEET_HUB=fleet-manager
export GH_HOST=github.int.exe.xyz BD_NON_INTERACTIVE=1 BD_NO_REMOTE_ADOPT=1
export NVM_DIR=\$HOME/.nvm
export GIT_EDITOR=true GIT_SEQUENCE_EDITOR=true GIT_MERGE_AUTOEDIT=no GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat PAGER=cat EDITOR=true VISUAL=true
export PATH=\$HOME/fleet/bin:\$HOME/.local/bin:\$PATH
export USER_CUSTOM_SECRET='dont_wipe_me'
$BEGIN
export NPM_TOKEN='npm_token_persists'
$END
EOF
echo '{"NPM_TOKEN":"npm_token_persists"}' > "$PROV_HOME/.fleet/env-vars.json"

# Extract and run the "fleet env" step of provision.sh
prov_env_step=$(sed -n '/step "fleet env"/,/grep -q '\''\.fleet\/env'\''/p' "$HERE/remote/provision.sh" | grep -v 'grep -q' | grep -v 'step "fleet env"')

HOME="$PROV_HOME" P="test-vm" PROJDIR="/home/test" FLEET_HUB="fleet-manager" bash -u -c "$prov_env_step"

has "$(cat "$PROV_HOME/.fleet/env")" "# secret: NPM_TOKEN" "2a provision keeps the hub-managed block in ~/.fleet/env"
hasnt "$(cat "$PROV_HOME/.fleet/env")" "npm_token_persists" "2a2 provision MIGRATES an exported secret out of ~/.fleet/env (fleet-eyb3)"
has "$(cat "$PROV_HOME/.fleet/secrets.env")" "export NPM_TOKEN='npm_token_persists'" "2a3 provision re-applies the secret to secrets.env"
has "$(cat "$PROV_HOME/.fleet/env")" "export USER_CUSTOM_SECRET='dont_wipe_me'" "2b provision preserves user custom lines"
has "$(cat "$PROV_HOME/.fleet/env")" "export FLEET_VM=test-vm" "2c provision updates standard base exports"

# 2d: provision restores block from env-vars.json if ~/.fleet/env was completely missing
rm -f "$PROV_HOME/.fleet/env"
HOME="$PROV_HOME" P="test-vm" PROJDIR="/home/test" FLEET_HUB="fleet-manager" bash -u -c "$prov_env_step"
has "$(cat "$PROV_HOME/.fleet/env")" "# secret: NPM_TOKEN" "2d provision restores block from env-vars.json when env file missing"

# 3. bin/fleet sync shared env vars push logic & lock coordination
echo "3. bin/fleet sync shared env push logic & lock coordination"
SYNC_ROOT="$ROOT/mock-sync"
mkdir -p "$SYNC_ROOT/bin" "$SYNC_ROOT/home/.fleet" "$SYNC_ROOT/fleet/bin" "$SYNC_ROOT/fleet/remote"
echo '{"NPM_TOKEN":"sec123","VOICE_KEY":"vk456"}' > "$SYNC_ROOT/home/.fleet/env-vars.json"
echo '{"NPM_TOKEN":{"scope":"all"},"VOICE_KEY":{"scope":["voicebox"]}}' > "$SYNC_ROOT/home/.fleet/env-meta.json"

# Test sync execution flow with stubbed vmsh and provision
cat > "$SYNC_ROOT/bin/vmsh" << 'EOF'
#!/usr/bin/env bash
target=$1; shift
echo "VMSH: target=$target cmd=$*" >> "$TEST_LOG"
if [[ "$*" == *"push-env.sh --b64"* ]]; then
  cmd="$*"
  b64_arg="${cmd#*--b64 }"
  b64_arg="${b64_arg%% *}"
  decoded=$(printf "%s" "$b64_arg" | base64 -d 2>/dev/null)
  echo "PUSH_DATA: target=$target json=$decoded" >> "$TEST_LOG"
  echo "push-env: wrote 1 variable(s) to ~/.fleet/env"
fi
EOF
chmod +x "$SYNC_ROOT/bin/vmsh"

push_shared_env_script=$(sed -n '/push_shared_env() {/,/^}/p' "$HERE/bin/fleet")
sync_test_script=$(sed -n '/cmd_sync() {/,/^}/p' "$HERE/bin/fleet")

# Run sync for target 'voicebox' (should get both NPM_TOKEN and VOICE_KEY)
TEST_LOG="$SYNC_ROOT/test.log"
rm -f "$TEST_LOG"
FLEET_DIR="$HERE" HOME="$SYNC_ROOT/home" PATH="$SYNC_ROOT/bin:$PATH" bash -u -c "
  export TEST_LOG=\"$TEST_LOG\"
  $push_shared_env_script
  $sync_test_script
  project_repo() { echo 'org/repo'; }
  wire_integrations() { return 0; }
  push_bundle() { return 0; }
  push_hub_token() { return 0; }
  provision() { echo \"PROVISION: target=\$1 repo=\$2\" >> \"\$TEST_LOG\"; }
  FLEET_HUB=fleet-manager
  vmsh() { \"$SYNC_ROOT/bin/vmsh\" \"\$@\"; }
  cmd_sync voicebox
"
has "$(cat "$TEST_LOG")" "PUSH_DATA: target=voicebox json={\"NPM_TOKEN\":\"sec123\",\"VOICE_KEY\":\"vk456\"}" "3a scoped VM receives matching scoped variables"

# Run sync for target 'other-vm' (should get only NPM_TOKEN, not VOICE_KEY)
rm -f "$TEST_LOG"
FLEET_DIR="$HERE" HOME="$SYNC_ROOT/home" PATH="$SYNC_ROOT/bin:$PATH" bash -u -c "
  export TEST_LOG=\"$TEST_LOG\"
  $push_shared_env_script
  $sync_test_script
  project_repo() { echo 'org/repo'; }
  wire_integrations() { return 0; }
  push_bundle() { return 0; }
  push_hub_token() { return 0; }
  provision() { echo \"PROVISION: target=\$1 repo=\$2\" >> \"\$TEST_LOG\"; }
  FLEET_HUB=fleet-manager
  vmsh() { \"$SYNC_ROOT/bin/vmsh\" \"\$@\"; }
  cmd_sync other-vm
"
has "$(cat "$TEST_LOG")" "PUSH_DATA: target=other-vm json={\"NPM_TOKEN\":\"sec123\"}" "3b other VM receives only global variables"

# Verify execution order: push-env occurs BEFORE provision call
order_check=$(grep -E 'PUSH_DATA|PROVISION' "$TEST_LOG" | awk '{print $1}')
has "$order_check" $'PUSH_DATA:\nPROVISION:' "3c env push happens before provision launch"

# Test subset failure fail-closed behavior: invalid fleet-env does NOT leak all variables and returns nonzero rc
echo '{"SECRET":"leaked"}' > "$SYNC_ROOT/home/.fleet/env-vars.json"
rm -f "$TEST_LOG"
sync_subset_rc=0
err_fail_closed=$(FLEET_DIR="$HERE" HOME="$SYNC_ROOT/home" PATH="$SYNC_ROOT/bin:$PATH" bash -u -c "
  $push_shared_env_script
  $sync_test_script
  project_repo() { echo 'org/repo'; }
  wire_integrations() { return 0; }
  push_bundle() { return 0; }
  push_hub_token() { return 0; }
  provision() { return 0; }
  FLEET_HUB=fleet-manager
  # Mock fleet-env subset that fails with error
  FLEET_DIR=\"$SYNC_ROOT/fleet\"
  mkdir -p \"\$FLEET_DIR/bin\"
  cat > \"\$FLEET_DIR/bin/fleet-env\" << 'SUB_EOF'
#!/usr/bin/env bash
if [ \"\$1\" = subset ]; then exit 1; fi
SUB_EOF
  chmod +x \"\$FLEET_DIR/bin/fleet-env\"
  vmsh() { \"$SYNC_ROOT/bin/vmsh\" \"\$@\"; }
  cmd_sync target-vm
" 2>&1) || sync_subset_rc=$?
has "$err_fail_closed" "could not generate env-vars subset for target-vm" "3d fail-closed error emitted when subset generation fails"
hasnt "$(cat "$TEST_LOG" 2>/dev/null || echo "")" "PUSH_DATA" "3e push aborted when subset generation fails (no secret leak)"
[ "$sync_subset_rc" -ne 0 ] && ok "3e2 cmd_sync returns nonzero rc on subset generation failure" || bad "3e2 cmd_sync did not return nonzero rc on subset failure"

# Test missing fleet-env binary fail-closed behavior: missing fleet-env does NOT leak all variables and returns nonzero rc
rm -f "$TEST_LOG"
sync_missing_tool_rc=0
err_missing_tool=$(FLEET_DIR="$SYNC_ROOT/nonexistent-fleet" HOME="$SYNC_ROOT/home" PATH="$SYNC_ROOT/bin:$PATH" bash -u -c "
  $push_shared_env_script
  $sync_test_script
  project_repo() { echo 'org/repo'; }
  wire_integrations() { return 0; }
  push_bundle() { return 0; }
  push_hub_token() { return 0; }
  provision() { return 0; }
  FLEET_HUB=fleet-manager
  vmsh() { \"$SYNC_ROOT/bin/vmsh\" \"\$@\"; }
  cmd_sync target-vm
" 2>&1) || sync_missing_tool_rc=$?
has "$err_missing_tool" "fleet-env not found" "3f missing fleet-env logs warning"
hasnt "$(cat "$TEST_LOG" 2>/dev/null || echo "")" "PUSH_DATA" "3g push aborted when fleet-env missing (no secret leak)"
[ "$sync_missing_tool_rc" -ne 0 ] && ok "3g2 cmd_sync returns nonzero rc when fleet-env missing" || bad "3g2 cmd_sync did not return nonzero rc when fleet-env missing"

# Test remote push failure sets rc=1 without leaking secret payload
rm -f "$TEST_LOG"
sync_push_fail_rc=0
echo '{"SECRET":"leaked"}' > "$SYNC_ROOT/home/.fleet/env-vars.json"
echo '{"SECRET":{"scope":"all"}}' > "$SYNC_ROOT/home/.fleet/env-meta.json"
err_push_fail=$(FLEET_DIR="$HERE" HOME="$SYNC_ROOT/home" PATH="$SYNC_ROOT/bin:$PATH" bash -u -c "
  export TEST_LOG=\"$TEST_LOG\"
  $push_shared_env_script
  $sync_test_script
  project_repo() { echo 'org/repo'; }
  wire_integrations() { return 0; }
  push_bundle() { return 0; }
  push_hub_token() { return 0; }
  provision() { echo \"PROVISION: called\" >> \"\$TEST_LOG\"; }
  FLEET_HUB=fleet-manager
  # Mock vmsh that fails on push-env and emits command diagnostics
  vmsh() {
    if [[ \"\$*\" == *\"push-env.sh\"* ]]; then
      echo \"fleet: API HTTP 500 for: bash ~/fleet/remote/push-env.sh --b64 eyJTRUNSRVQiOiJsZWFrZ\" >&2
      return 1
    fi
    return 0
  }
  cmd_sync target-vm
" 2>&1) || sync_push_fail_rc=$?
has "$err_push_fail" "shared env vars push failed" "3g3 generic remote push failure logged"
has "$err_push_fail" "could not push shared env vars; skipping provision" "3g3c skipping provision message logged on env push failure"
hasnt "$err_push_fail" "eyJTRUNSRVQi" "3g3b base64 secret data not leaked in error output"
hasnt "$(cat "$TEST_LOG" 2>/dev/null || echo "")" "PROVISION:" "3g3d provision not invoked when env push fails in cmd_sync"
[ "$sync_push_fail_rc" -ne 0 ] && ok "3g4 cmd_sync returns nonzero rc on remote push failure" || bad "3g4 cmd_sync did not return nonzero rc on remote push failure"

# 3h: lock release verification: push-env.sh and provision.sh release env.lock immediately after file update
LOCK_TEST_HOME="$ROOT/mock-lock"
mkdir -p "$LOCK_TEST_HOME/.fleet"
echo '{"TEST_LOCK":"1"}' | HOME="$LOCK_TEST_HOME" bash "$HERE/remote/push-env.sh" >/dev/null
# Verify lock file can be acquired in non-blocking mode immediately after push-env exits
( flock -n 9 ) 9>"$LOCK_TEST_HOME/.fleet/env.lock" && ok "3h push-env released env.lock upon exit" || bad "3h push-env held env.lock"

HOME="$LOCK_TEST_HOME" P="lock-vm" PROJDIR="/home/lock" FLEET_HUB="fleet-manager" bash -u -c "$prov_env_step"
( flock -n 9 ) 9>"$LOCK_TEST_HOME/.fleet/env.lock" && ok "3i provision released env.lock upon exit" || bad "3i provision held env.lock"

# 3j: missing metadata fails closed in subset()
SUB_FAIL_HOME="$ROOT/mock-sub-fail"
mkdir -p "$SUB_FAIL_HOME/.fleet"
echo '{"UNMETADATA_SECRET":"secret123","SCOPED_SECRET":"secret456"}' > "$SUB_FAIL_HOME/.fleet/env-vars.json"
echo '{"SCOPED_SECRET":{"scope":["target-vm"]}}' > "$SUB_FAIL_HOME/.fleet/env-meta.json"
sub_result=$(FLEET_DIR="$HERE" HOME="$SUB_FAIL_HOME" "$HERE/bin/fleet-env" subset target-vm)
has "$sub_result" "SCOPED_SECRET" "3j explicit scoped secret included in subset"
hasnt "$sub_result" "UNMETADATA_SECRET" "3k variable without scope metadata excluded (fails closed)"

# 3l: cmd_sync aborts, skips provision, and returns nonzero exit code when push_bundle fails
rm -f "$TEST_LOG"
sync_rc=0
sync_fail_bundle=$(FLEET_DIR="$HERE" HOME="$SYNC_ROOT/home" PATH="$SYNC_ROOT/bin:$PATH" bash -u -c "
  $push_shared_env_script
  $sync_test_script
  project_repo() { echo 'org/repo'; }
  wire_integrations() { return 0; }
  push_bundle() { return 1; }
  push_hub_token() { return 0; }
  provision() { echo \"PROVISION: called\" >> \"$TEST_LOG\"; }
  FLEET_HUB=fleet-manager
  vmsh() { \"$SYNC_ROOT/bin/vmsh\" \"\$@\"; }
  cmd_sync fail-bundle-vm
" 2>&1) || sync_rc=$?
has "$sync_fail_bundle" "could not push bundle or hub token; skipping provision" "3l cmd_sync aborts when push_bundle fails"
hasnt "$(cat "$TEST_LOG" 2>/dev/null || echo "")" "PROVISION:" "3m provision not invoked after failed push_bundle"
[ "$sync_rc" -ne 0 ] && ok "3n cmd_sync returns nonzero exit code on failed target" || bad "3n cmd_sync did not return nonzero exit code"

# 3o: real push_bundle returns nonzero rather than calling die
push_bundle_script=$(sed -n '/push_bundle() {/,/^}/p' "$HERE/bin/fleet")
bundle_rc=0
bundle_err=$(bash -u -c "
  check_prompts() { return 0; }
  bundle() { echo 'mockbundle'; }
  vmsh() { return 1; }
  $push_bundle_script
  push_bundle test-vm
" 2>&1) || bundle_rc=$?
[ "$bundle_rc" -ne 0 ] && ok "3o push_bundle returns nonzero when vmsh fails" || bad "3o push_bundle did not return nonzero"
has "$bundle_err" "bundle chunk 0 failed for test-vm" "3p push_bundle reports failure reason without calling die"

# 3q: cmd_new pushes shared env vars before provisioning on fresh VM
cmd_new_script=$(sed -n '/cmd_new() {/,/^}/p' "$HERE/bin/fleet")
push_shared_env_script=$(sed -n '/push_shared_env() {/,/^}/p' "$HERE/bin/fleet")
echo '{"NPM_TOKEN":"sec123"}' > "$SYNC_ROOT/home/.fleet/env-vars.json"
echo '{"NPM_TOKEN":{"scope":"all"}}' > "$SYNC_ROOT/home/.fleet/env-meta.json"
rm -f "$TEST_LOG"
FLEET_DIR="$HERE" HOME="$SYNC_ROOT/home" PATH="$SYNC_ROOT/bin:$PATH" bash -u -c "
  export TEST_LOG=\"$TEST_LOG\"
  $push_shared_env_script
  $cmd_new_script
  valid_name() { return 0; }
  FLEET_GH_OWNER=org
  FLEET_HUB=fleet-manager
  FLEET_TAG=tag
  FLEET_AUTH_VMS=\"\"
  sq() { echo \"\$1\"; }
  api() {
    if [[ \"\$*\" == *\"ls --json\"* ]]; then
      echo '{\"vms\":[]}'
      return 0
    fi
    return 0
  }
  wire_integrations() { return 0; }
  wait_ssh() { return 0; }
  push_bundle() { return 0; }
  push_hub_token() { return 0; }
  provision() { echo \"PROVISION: target=\$1 repo=\$2\" >> \"\$TEST_LOG\"; }
  vmsh() { \"$SYNC_ROOT/bin/vmsh\" \"\$@\"; }
  cmd_new fresh-vm org/fresh-repo
" >/dev/null 2>&1
has "$(cat "$TEST_LOG" 2>/dev/null || echo "")" "PUSH_DATA: target=fresh-vm json={\"NPM_TOKEN\":\"sec123\"}" "3q cmd_new pushes scoped env vars to fresh VM"
has "$(cat "$TEST_LOG" 2>/dev/null || echo "")" "PROVISION: target=fresh-vm repo=org/fresh-repo" "3r cmd_new provisions fresh VM after env push"
new_order_check=$(grep -E 'PUSH_DATA|PROVISION' "$TEST_LOG" | awk '{print $1}')
has "$new_order_check" $'PUSH_DATA:\nPROVISION:' "3s cmd_new env push occurs before provision"

# 3t: cmd_new dies and skips provision if push_shared_env fails
rm -f "$TEST_LOG"
new_fail_rc=0
err_new_fail=$(FLEET_DIR="$HERE" HOME="$SYNC_ROOT/home" PATH="$SYNC_ROOT/bin:$PATH" bash -u -c "
  export TEST_LOG=\"$TEST_LOG\"
  push_shared_env() { return 1; }
  die() { echo \"DIE: \$*\" >&2; exit 1; }
  $cmd_new_script
  valid_name() { return 0; }
  FLEET_GH_OWNER=org
  FLEET_HUB=fleet-manager
  FLEET_TAG=tag
  FLEET_AUTH_VMS=\"\"
  sq() { echo \"\$1\"; }
  api() {
    if [[ \"\$*\" == *\"ls --json\"* ]]; then
      echo '{\"vms\":[]}'
      return 0
    fi
    return 0
  }
  wire_integrations() { return 0; }
  wait_ssh() { return 0; }
  push_bundle() { return 0; }
  push_hub_token() { return 0; }
  provision() { echo \"PROVISION: target=\$1 repo=\$2\" >> \"\$TEST_LOG\"; }
  vmsh() { \"$SYNC_ROOT/bin/vmsh\" \"\$@\"; }
  cmd_new fail-fresh-vm org/fresh-repo
" 2>&1) || new_fail_rc=$?
has "$err_new_fail" "shared env vars push failed on fail-fresh-vm" "3t cmd_new fails fast when push_shared_env fails"
hasnt "$(cat "$TEST_LOG" 2>/dev/null || echo "")" "PROVISION:" "3u provision not invoked when push_shared_env fails in cmd_new"
[ "$new_fail_rc" -ne 0 ] && ok "3v cmd_new exits nonzero when push_shared_env fails" || bad "3v cmd_new did not exit nonzero"

# 4. bin/fleet env command-level status reporting & argument handling
echo "4. bin/fleet env command-level status reporting and argument handling"

# 4a: fleet env invocation without arguments does not error on shift
has "$(cat "$HERE/bin/fleet")" "env) exec \"\$FLEET_DIR/bin/fleet-env\" \"\$@\";;" "4a bin/fleet env does not perform redundant shift"

# Test fleet-env list command invoking real bin/fleet-env against stubbed fleet sh
MOCK_CLI_HOME="$ROOT/mock-cli-home"
mkdir -p "$MOCK_CLI_HOME/.fleet" "$MOCK_CLI_HOME/bin"
echo '{"API_TOKEN":"token1","UNMETADATA_SECRET":"token2"}' > "$MOCK_CLI_HOME/.fleet/env-vars.json"
echo '{"API_TOKEN":{"desc":"test api token","scope":"all"}}' > "$MOCK_CLI_HOME/.fleet/env-meta.json"

# Hub ~/.fleet/env has API_TOKEN
cat > "$MOCK_CLI_HOME/.fleet/env" << EOF
export FLEET_VM=fleet-manager
$BEGIN
export API_TOKEN='token1'
$END
EOF

# Mock fleet CLI for fleet sh calls
MOCK_FLEET_BIN="$ROOT/mock-bin/fleet"
mkdir -p "$ROOT/mock-bin"
cat > "$MOCK_FLEET_BIN" << 'EOF'
#!/usr/bin/env bash
if [ "$1" = "vms" ]; then
  echo "vm-with-token"
  echo "vm-empty-block"
  echo "vm-missing-block"
  echo "vm-missing-file"
  exit 0
fi
if [ "$1" = "sh" ]; then
  vm=$2
  cmd=$3
  case "$vm" in
    vm-with-token)
      echo "API_TOKEN" ;;
    vm-empty-block)
      echo "none" ;;
    vm-missing-block)
      echo "none (block missing)" ;;
    vm-missing-file)
      echo "(missing ~/.fleet/env)" ;;
    *)
      echo "none" ;;
  esac
  exit 0
fi
EOF
chmod +x "$MOCK_FLEET_BIN"

# Run bin/fleet-env list
list_output=$(FLEET_DIR="$HERE" HOME="$MOCK_CLI_HOME" FLEET_HUB="fleet-manager" PATH="$ROOT/mock-bin:$PATH" "$HERE/bin/fleet-env" list)

has "$list_output" "API_TOKEN" "4b list outputs registered variable name"
has "$list_output" "test api token" "4c list outputs registered variable description"
has "$list_output" "(unscoped)" "4c2 list displays unscoped for missing metadata"
has "$list_output" "on each VM in ~/.fleet/env (names only):" "4d list outputs live VM section header"
has "$list_output" "fleet-manager            API_TOKEN" "4e hub live ~/.fleet/env reports API_TOKEN"
has "$list_output" "vm-with-token            API_TOKEN" "4f remote VM with token reports API_TOKEN"
has "$list_output" "vm-empty-block           none" "4g remote VM with empty block reports none"
has "$list_output" "vm-missing-block         none (block missing)" "4h remote VM with missing block reports none (block missing)"
has "$list_output" "vm-missing-file          (missing ~/.fleet/env)" "4i remote VM with missing env file reports (missing ~/.fleet/env)"

# 5. Round trip verification: push-env -> provision -> source in subshell
echo "5. round trip verification across push, provision, and subshell sourcing"
RT_HOME="$ROOT/mock-rt"
mkdir -p "$RT_HOME/.fleet"; ln -s "$HERE" "$RT_HOME/fleet"

# Hub sets variable
echo '{"SHARED_TOKEN":"secret_token_abc123"}' | HOME="$RT_HOME" bash "$HERE/remote/push-env.sh" >/dev/null

# Remote VM runs provisioning
HOME="$RT_HOME" P="rt-vm" PROJDIR="/home/rt" FLEET_HUB="fleet-manager" bash -u -c "$prov_env_step"

# Subshell sources ~/.fleet/env and verifies value
val_seen=$(HOME="$RT_HOME" bash -c '. "$HOME/.fleet/env"; echo "TOKEN=$SHARED_TOKEN"')
has "$val_seen" "TOKEN=" "5a sourcing ~/.fleet/env after provisioning runs"
hasnt "$val_seen" "secret_token_abc123" "5a2 shared TOKEN is NOT inherited by a shell sourcing ~/.fleet/env (fleet-eyb3)"
[ "$(HOME="$RT_HOME" "$HERE/bin/fleet-secret" SHARED_TOKEN)" = secret_token_abc123 ] && ok "5b shared token reachable on demand via fleet-secret" || bad "5b fleet-secret after provisioning"
echo '{"PLAIN_SETTING":"on"}' | HOME="$RT_HOME" bash "$HERE/remote/push-env.sh" >/dev/null
has "$(HOME="$RT_HOME" bash -c '. "$HOME/.fleet/env"; echo "P=$PLAIN_SETTING"')" "P=on" "5c a non-secret name is still exported to lanes"
hasnt "$(cat "$RT_HOME/.fleet/secrets.env")" "secret_token_abc123" "5d unsetting a secret removes it from secrets.env"

echo
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

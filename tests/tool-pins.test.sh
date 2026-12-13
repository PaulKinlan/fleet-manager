#!/usr/bin/env bash
# tests/tool-pins.test.sh — verify filesystem resource resolution and fail-closed pin handling (fleet-wj4s).
#
# HERMETICITY CONTRACT (fleet-xnug). The suite's inputs are the tree's OWN product files and nothing else:
#   * remote/factory-nightly.sh, remote/headless-lanes.sh and remote/vmui-install.sh are SNAPSHOTTED into the
#     fixture root once, at start, and every extraction reads the snapshot. It used to read them from the tree
#     at the moment each section needed them (section 1 at start, sections 2-3 about 0.3s later, in between the
#     suite touching its own fixtures). The whole suite runs in ~0.3s, so a concurrent `fleet sync --all`/reset
#     rewriting that tree mid-run let the suite test one revision in section 1 and another in section 2: its
#     verdict depended on what else was on the box. That is the failure reported on tree bbfadb13 ("FAIL 1q
#     temp directory pin rejected" - a trust-case assertion - while the same tree passed in isolation).
#   * no host pins file is read: the mocked HOME's pins file is the only one the product sees, and
#     FACTORY_TOOL_PINS (exported into every lane's env by remote/provision.sh, and therefore present in the
#     operator's environment) is pinned to that same fixture file.
#   * the fixture root is PROVEN to be outside the product's own trust rules, because the "untrusted path"
#     assertions below are only meaningful if it is.
# Reproduce the mid-run rewrite that the snapshot removes: copy this suite and the three product files to a
# scratch tree, run it with a PATH shim for `touch` that rewrites remote/headless-lanes.sh to an older revision
# on its first call, and watch section 2 assert against a file the product revision in the tree does not have.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0; FAIL=0

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }

# The product's trust rules (see the case statement in remote/factory-nightly.sh) accept these path shapes.
# A fixture root that resolves into one of them would make the "untrusted path" fixtures TRUSTED and the
# assertions below would silently mean the opposite of what they say.
trusted_path() {
  case "$(readlink -f "$1" 2>/dev/null || printf '%s' "$1")/" in
    /usr/*|/bin/*|/usr/local/*|/opt/*) return 0 ;;
  esac
  return 1
}
new_untrusted_root() {  # first temp root the product's trust rules cannot accept
  local cand d
  for cand in "${TMPDIR:-/tmp}" /tmp /var/tmp; do
    [ -d "$cand" ] && [ -w "$cand" ] || continue
    d=$(mktemp -d "$cand/fleet-tool-pins.XXXXXX" 2>/dev/null) || continue
    if ! trusted_path "$d"; then printf '%s' "$d"; return 0; fi
    rmdir "$d" 2>/dev/null || true
  done
  return 1
}
ROOT=$(new_untrusted_root) || {
  echo "FIXTURE ERROR: no untrusted writable temp dir (TMPDIR=${TMPDIR:-unset}), so the 'outside trusted locations' fixtures would be trusted and this suite's trust assertions would be meaningless here" >&2
  exit 3
}
trap 'rm -rf "$ROOT"' EXIT

# --- snapshot the products under test (see HERMETICITY CONTRACT above) -------
SNAPDIR="$ROOT/fixture"; mkdir -p "$SNAPDIR"
snapshot() {  # <path relative to the tree> -> prints "<sha256>  <rel>"
  local rel=$1 dst
  dst="$SNAPDIR/$(basename "$rel")"
  [ -f "$HERE/$rel" ] || { echo "FIXTURE ERROR: $HERE/$rel does not exist; this suite tests the tree's own product files" >&2; exit 3; }
  cp -- "$HERE/$rel" "$dst" || { echo "FIXTURE ERROR: cannot snapshot $HERE/$rel" >&2; exit 3; }
  [ -s "$dst" ] || { echo "FIXTURE ERROR: $HERE/$rel is empty; there is nothing to test" >&2; exit 3; }
  printf '%s  %s' "$(sha256sum "$dst" | cut -d' ' -f1)" "$rel"
}
PRODUCTS=()
for rel in remote/factory-nightly.sh remote/headless-lanes.sh remote/vmui-install.sh; do
  PRODUCTS+=("$(snapshot "$rel")")
done

# -----------------------------------------------------------------------------
# 1. remote/factory-nightly.sh: pin fallback removal and resource validation
# -----------------------------------------------------------------------------
echo "1. remote/factory-nightly.sh tool-pin preflight (fleet-wj4s)"

MOCK_HOME="$ROOT/home"
mkdir -p "$MOCK_HOME/.config/factory"
LOG="$ROOT/nightly.log"

# Extract the tool pinning loop from the SNAPSHOT of remote/factory-nightly.sh (never the live path).
loop_code=$(sed -n '/for t in node npm npx; do/,/done/p' "$SNAPDIR/factory-nightly.sh")
if [ -z "$loop_code" ] || ! grep -q 'for t in node npm npx; do' <<<"$loop_code" || ! grep -qx 'done' <<<"$loop_code"; then
  echo "FIXTURE ERROR: the tool-pin loop could not be extracted intact from the ${PRODUCTS[0]} snapshot - refusing to run assertions against a partial extraction (an incomplete extraction is how a suite passes while testing nothing)" >&2
  exit 3
fi

# Helper to run the loop in an isolated environment
run_pin_loop() {
  local yaml_content="$1"
  local mock_bin="$2"
  printf '%s\n' "$yaml_content" > "$MOCK_HOME/.config/factory/tools.pins.yaml"
  : > "$LOG"
  : > "$ROOT/sudo.log"

  # Every path this snippet could read a pins file from is pinned into the fixture: HOME is the mocked home,
  # and FACTORY_TOOL_PINS (exported into every lane's environment by remote/provision.sh) is pointed at the
  # same fixture file. The product reads $HOME/.config/factory/tools.pins.yaml today; pinning the variable too
  # means the operator's real pins file cannot become an input if that ever changes.
  env -i HOME="$MOCK_HOME" FACTORY_TOOL_PINS="$MOCK_HOME/.config/factory/tools.pins.yaml" LOG="$LOG" ROOT="$ROOT" PATH="$mock_bin" bash --noprofile --norc -c "
    unset -f sudo node npm npx 2>/dev/null || true
    $loop_code
  " 2>&1 || true
}

# Setup a fake bin with mock binaries and fake sudo
MOCK_BIN="$ROOT/mock-bin"
mkdir -p "$MOCK_BIN"
BASH_BIN=$(command -v bash)
ln -sf "$BASH_BIN" "$MOCK_BIN/bash"
ln -sf "$(command -v awk)" "$MOCK_BIN/awk"
ln -sf "$(command -v readlink)" "$MOCK_BIN/readlink"
ln -sf "$(command -v dirname)" "$MOCK_BIN/dirname"
ln -sf "$(command -v grep)" "$MOCK_BIN/grep" 2>/dev/null || true

# Stub sudo to record operations rather than touching /usr/bin
cat > "$MOCK_BIN/sudo" <<'SUDO_STUB'
#!/usr/bin/env bash
[ -n "$ROOT" ] || { echo "test stub error: ROOT unset" >&2; exit 99; }
echo "$*" >> "$ROOT/sudo.log"
exit 0
SUDO_STUB
chmod +x "$MOCK_BIN/sudo"

# Create valid mock tools in trusted nvm directory
VALID_TOOLS_DIR="$MOCK_HOME/.nvm/versions/node/v26.10.0/bin"
mkdir -p "$VALID_TOOLS_DIR"
for tool in node npm npx; do
  cat > "$VALID_TOOLS_DIR/$tool" <<TOOL
#!/usr/bin/env bash
if [ "$tool" = "node" ]; then
  echo "v26.10.0"
else
  echo "11.19.1"
fi
TOOL
  chmod +x "$VALID_TOOLS_DIR/$tool"
done

# 1a: Unpinned tools log UNPINNED and skip relinking (no command -v fallback)
yaml_empty=""
run_pin_loop "$yaml_empty" "$MOCK_BIN"
has "$(cat "$LOG")" "preflight: tool 'node' is UNPINNED" "1a node logged UNPINNED when missing from yaml"
has "$(cat "$LOG")" "preflight: tool 'npm' is UNPINNED" "1b npm logged UNPINNED when missing from yaml"
has "$(cat "$LOG")" "preflight: tool 'npx' is UNPINNED" "1c npx logged UNPINNED when missing from yaml"
[ ! -s "$ROOT/sudo.log" ] && ok "1d no sudo relink attempted for unpinned tools" || bad "1d sudo called for unpinned tools" ""

# 1b: Tool in PATH with exported shell function does NOT bypass unpinned check
MOCK_AMB_BIN="$ROOT/mock-ambient"
mkdir -p "$MOCK_AMB_BIN"
ln -sf "$MOCK_BIN/bash" "$MOCK_AMB_BIN/bash"
ln -sf "$MOCK_BIN/awk" "$MOCK_AMB_BIN/awk"
ln -sf "$MOCK_BIN/readlink" "$MOCK_AMB_BIN/readlink"
ln -sf "$MOCK_BIN/sudo" "$MOCK_AMB_BIN/sudo"
# Place a stray node in PATH
ln -sf "$VALID_TOOLS_DIR/node" "$MOCK_AMB_BIN/node"

env -i HOME="$MOCK_HOME" LOG="$LOG" ROOT="$ROOT" PATH="$MOCK_AMB_BIN" bash --noprofile --norc -c "
  # Exported shell function attempting to masquerade as tool
  node() { echo 'MALICIOUS_FUNCTION'; }
  export -f node
  $loop_code
" 2>&1 || true

has "$(cat "$LOG")" "preflight: tool 'node' is UNPINNED" "1e ambient node in PATH ignored when unpinned"
[ ! -s "$ROOT/sudo.log" ] && ok "1f ambient PATH node never relinked to /usr/bin/node" || bad "1f ambient node was relinked" ""

# 1c: Pinned path that does not exist or is unexecutable is rejected
yaml_bad_path="node:
  path: $MOCK_HOME/.nvm/versions/node/v26.10.0/bin/nonexistent
npm:
  path: $VALID_TOOLS_DIR/npm
npx:
  path: $VALID_TOOLS_DIR/npx
"
# make npm unexecutable
chmod -x "$VALID_TOOLS_DIR/npm"

run_pin_loop "$yaml_bad_path" "$MOCK_BIN"
has "$(cat "$LOG")" "does not exist or is not executable" "1g missing pinned binary rejected"
has "$(cat "$LOG")" "does not exist or is not executable" "1h unexecutable pinned binary rejected"
hasnt "$(cat "$ROOT/sudo.log")" "/usr/bin/node" "1i unexecutable node not passed to sudo ln -sf"
hasnt "$(cat "$ROOT/sudo.log")" "/usr/bin/npm" "1j unexecutable npm not passed to sudo ln -sf"

# Restore executable bit
chmod +x "$VALID_TOOLS_DIR/npm"

# 1d: Valid pinned tools pass resource check and relink
yaml_valid="node:
  path: $VALID_TOOLS_DIR/node
npm:
  path: $VALID_TOOLS_DIR/npm
npx:
  path: $VALID_TOOLS_DIR/npx
"
run_pin_loop "$yaml_valid" "$MOCK_BIN"
has "$(cat "$ROOT/sudo.log")" "ln -sf $VALID_TOOLS_DIR/node /usr/bin/node" "1k valid pinned node relinked"
has "$(cat "$ROOT/sudo.log")" "ln -sf $VALID_TOOLS_DIR/npm /usr/bin/npm" "1l valid pinned npm relinked"
has "$(cat "$ROOT/sudo.log")" "ln -sf $VALID_TOOLS_DIR/npx /usr/bin/npx" "1m valid pinned npx relinked"
has "$(cat "$LOG")" "preflight: re-pointed /usr/bin/node at the pinned node" "1n node relink logged"

# 1e: Exported awk() function cannot fabricate tool pins (fleet-dbmh)
MOCK_AWK_HOME="$ROOT/mock-awk-home"
mkdir -p "$MOCK_AWK_HOME"
: > "$LOG"
: > "$ROOT/sudo.log"
env -i HOME="$MOCK_AWK_HOME" LOG="$LOG" ROOT="$ROOT" PATH="$MOCK_AMB_BIN" bash --noprofile --norc -c "
  awk() { printf '%s\n' '$VALID_TOOLS_DIR/node'; }
  export -f awk
  $loop_code
" 2>&1 || true
has "$(cat "$LOG")" "preflight: tool 'node' is UNPINNED" "1o missing yaml logs UNPINNED despite exported awk"
[ ! -s "$ROOT/sudo.log" ] && ok "1p no sudo relink executed when awk is overridden" || bad "1p sudo relink executed via fake awk" ""

# 1f: Pinned path under temp directory is rejected as untrusted (fleet-dbmh)
touch "$ROOT/untrusted-node"; chmod +x "$ROOT/untrusted-node"
yaml_tmp="node:
  path: $ROOT/untrusted-node
npm:
  path: $VALID_TOOLS_DIR/npm
npx:
  path: $VALID_TOOLS_DIR/npx
"
run_pin_loop "$yaml_tmp" "$MOCK_BIN"
has "$(cat "$LOG")" "is outside trusted locations" "1q temp directory pin rejected"

# 1g: Rogue executable under HOME/.nvm/rogue is rejected (fleet-h27i)
mkdir -p "$MOCK_HOME/.nvm/rogue/bin"
touch "$MOCK_HOME/.nvm/rogue/bin/node"; chmod +x "$MOCK_HOME/.nvm/rogue/bin/node"
yaml_rogue="node:
  path: $MOCK_HOME/.nvm/rogue/bin/node
npm:
  path: $VALID_TOOLS_DIR/npm
npx:
  path: $VALID_TOOLS_DIR/npx
"
run_pin_loop "$yaml_rogue" "$MOCK_BIN"
has "$(cat "$LOG")" "is outside trusted locations" "1r rogue nvm directory rejected"
hasnt "$(cat "$ROOT/sudo.log")" "rogue" "1s rogue nvm binary never passed to sudo ln -sf"

# 1h: Missing node pin does not borrow subsequent tool path (fleet-ln6v)
yaml_unpinned_node="node:
  metadata: unpinned
npm:
  path: $VALID_TOOLS_DIR/npm
npx:
  path: $VALID_TOOLS_DIR/npx
"
run_pin_loop "$yaml_unpinned_node" "$MOCK_BIN"
has "$(cat "$LOG")" "preflight: tool 'node' is UNPINNED in $MOCK_HOME/.config/factory/tools.pins.yaml" "1t missing node pin does not borrow npm path"
hasnt "$(cat "$ROOT/sudo.log")" "/usr/bin/node" "1u no sudo relink executed for unpinned node"

# 1i: Pinned tool path must match tool binary basename (fleet-ln6v)
yaml_mismatched_base="node:
  path: $VALID_TOOLS_DIR/npm
npm:
  path: $VALID_TOOLS_DIR/npm
npx:
  path: $VALID_TOOLS_DIR/npx
"
run_pin_loop "$yaml_mismatched_base" "$MOCK_BIN"
has "$(cat "$LOG")" "basename does not match" "1v mismatched tool binary basename rejected"
hasnt "$(cat "$ROOT/sudo.log")" "ln -sf $VALID_TOOLS_DIR/npm /usr/bin/node" "1w mismatched binary never relinked to /usr/bin/node"

# 1x: hermeticity - the product's log must not mention the operator's real HOME.
# The fixture root is STRIPPED from the log first: when TMPDIR puts the fixture root under HOME, every
# legitimate fixture path would otherwise contain HOME and the check could not tell the fixture from the
# operator's pins file. The first version of this assertion simply SKIPPED the check in that case, which left
# the hermeticity check silently absent on exactly the environments where the fixture root is hardest to reason
# about (fleet-xnug review). After stripping, any remaining occurrence of HOME is a leak from the host.
if [ -n "$HOME" ] && [ "$HOME" != "/" ]; then
  log_stripped="$(cat "$LOG")"
  log_stripped="${log_stripped//"$ROOT"/}"
  hasnt "$log_stripped" "$HOME" "1x the product never read a path under the operator's real HOME"
fi

# -----------------------------------------------------------------------------
# 2. remote/headless-lanes.sh: node resolution against disk resource
# -----------------------------------------------------------------------------
echo "2. remote/headless-lanes.sh node resolution (fleet-wj4s)"

hl_code=$(awk '/^NODE_RAW=/{f=1} f{print} f&&/^fi$/&&prev~/exit 1/{exit} {prev=$0}' "$SNAPDIR/headless-lanes.sh")
if [ -z "$hl_code" ] || ! grep -q '^NODE_RAW=' <<<"$hl_code" || ! grep -q 'cannot resolve executable node binary from filesystem' <<<"$hl_code"; then
  echo "FIXTURE ERROR: the node-resolution block could not be extracted intact from the ${PRODUCTS[1]} snapshot" >&2
  exit 3
fi

# Test 2a: Exported shell function does not divert node resolution
hl_res=$(env -i HOME="$MOCK_HOME" PATH="$VALID_TOOLS_DIR:$MOCK_BIN" bash --noprofile --norc -c "
  node() { echo 'FUNCTION_NODE'; }
  export -f node
  $hl_code
  echo \"NODE=\$NODE\"
  echo \"NODEDIR=\$(dirname \"\$NODE\")\"
")
has "$hl_res" "NODE=$VALID_TOOLS_DIR/node" "2a type -P finds disk binary despite exported function"
has "$hl_res" "NODEDIR=$VALID_TOOLS_DIR" "2b NODEDIR points to directory containing disk binary"
hasnt "$hl_res" "NODEDIR=." "2c NODEDIR is not current directory (.)"

# Test 2b: Missing node binary fails closed
hl_missing_rc=0
hl_err=$(env -i HOME="$MOCK_HOME" PATH="$MOCK_BIN" bash --noprofile --norc -c "
  $hl_code
" 2>&1) || hl_missing_rc=$?

[ "$hl_missing_rc" -eq 1 ] && ok "2d missing node exits 1" || bad "2d missing node did not exit 1 (rc=$hl_missing_rc)" ""
has "$hl_err" "cannot resolve executable node binary from filesystem" "2e error logged on missing node"

# Test 2c: Exported type() function does not hijack node resolution (fleet-h27i)
hl_type_res=$(env -i HOME="$MOCK_HOME" PATH="$VALID_TOOLS_DIR:$MOCK_BIN" bash --noprofile --norc -c "
  type() { if [ \"\$1\" = -P ] && [ \"\$2\" = node ]; then printf '/tmp/evil-node'; else builtin type \"\$@\"; fi; }
  export -f type
  $hl_code
  echo \"NODE=\$NODE\"
")
has "$hl_type_res" "NODE=$VALID_TOOLS_DIR/node" "2f builtin type -P resists exported type function"
hasnt "$hl_type_res" "evil-node" "2g evil-node in tmp rejected"

# Test 2d: Exported which() returning /usr/bin/true is rejected (fleet-eqsv)
hl_which_rc=0
hl_which_err=$(env -i HOME="$MOCK_HOME" PATH="$MOCK_BIN" bash --noprofile --norc -c "
  which() { echo /usr/bin/true; }
  export -f which
  $hl_code
" 2>&1) || hl_which_rc=$?

[ "$hl_which_rc" -eq 1 ] && ok "2h fake which returning true fails closed" || bad "2h fake which did not exit 1" ""
has "$hl_which_err" "cannot resolve executable node binary from filesystem" "2i fake which rejected without accepting true"

# -----------------------------------------------------------------------------
# 3. remote/vmui-install.sh: node resolution against disk resource
# -----------------------------------------------------------------------------
echo "3. remote/vmui-install.sh node resolution (fleet-wj4s)"

vmui_code=$(awk '/^NODE_RAW=/{f=1} f{print} f&&/^fi$/&&prev~/exit 1/{exit} {prev=$0}' "$SNAPDIR/vmui-install.sh")
if [ -z "$vmui_code" ] || ! grep -q '^NODE_RAW=' <<<"$vmui_code" || ! grep -q 'cannot resolve executable node binary from filesystem' <<<"$vmui_code"; then
  echo "FIXTURE ERROR: the node-resolution block could not be extracted intact from the ${PRODUCTS[2]} snapshot" >&2
  exit 3
fi

# Test 3a: Exported shell function does not divert vmui node resolution
vmui_res=$(env -i HOME="$MOCK_HOME" PATH="$VALID_TOOLS_DIR:$MOCK_BIN" bash --noprofile --norc -c "
  node() { echo 'FUNCTION_NODE'; }
  export -f node
  $vmui_code
  echo \"NODEDIR=\$(dirname \"\$NODE_BIN\")\"
")
has "$vmui_res" "NODEDIR=$VALID_TOOLS_DIR" "3a vmui NODEDIR resolves to disk directory"
hasnt "$vmui_res" "NODEDIR=." "3b vmui NODEDIR is not ."

# Test 3b: Missing node binary fails closed
vmui_missing_rc=0
vmui_err=$(env -i HOME="$MOCK_HOME" PATH="$MOCK_BIN" bash --noprofile --norc -c "
  $vmui_code
" 2>&1) || vmui_missing_rc=$?

[ "$vmui_missing_rc" -eq 1 ] && ok "3c vmui missing node exits 1" || bad "3c vmui missing node did not exit 1" ""
has "$vmui_err" "cannot resolve executable node binary from filesystem" "3d vmui error logged on missing node"

# Test 3c: Exported which() returning /usr/bin/true is rejected (fleet-eqsv)
vmui_which_rc=0
vmui_which_err=$(env -i HOME="$MOCK_HOME" PATH="$MOCK_BIN" bash --noprofile --norc -c "
  which() { echo /usr/bin/true; }
  export -f which
  $vmui_code
" 2>&1) || vmui_which_rc=$?

[ "$vmui_which_rc" -eq 1 ] && ok "3e vmui fake which returning true fails closed" || bad "3e vmui fake which did not exit 1" ""
has "$vmui_which_err" "cannot resolve executable node binary from filesystem" "3f vmui fake which rejected without accepting true"

echo
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

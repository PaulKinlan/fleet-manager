#!/usr/bin/env bash
# The toolchain is a SET: node, npm and npx come from one installation and are all reachable from /usr/bin.
#
# WHY (fleet-4v0z): on 2026-10-11 /usr/bin/npm was MISSING on six of eleven VMs. node and npx had been linked,
# npm had not, and nothing noticed for a day: npm is touched only by gates, nightlies and installs, so a
# broken toolchain was indistinguishable from an idle VM. The first version of this guard PASSED the broken
# case, because it asked "does npm resolve?" and npm resolved through nvm on an interactive PATH - while a
# gate, which has no nvm, could not see it at all. These cases pin the CLEAN-CONTEXT question instead.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fails=0; total=0
# The total is COUNTED, not written down: a literal row count is a claim about the suite that silently goes stale
# the moment someone adds a row, and this fleet has spent the night on controls that claimed more than they did.
ok()  { total=$((total+1)); printf '  ok   %s\n' "$1"; }
bad() { total=$((total+1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; fails=$((fails+1)); return 0; }

# Extract the guard under test so it runs against a fake /usr/bin (FLEET_USRBIN). Extract by MARKER, not by
# brace matching: a brace-matching extractor silently truncates when the block changes shape, and an extractor
# that quietly returns the wrong text is a test that passes for the wrong reason (which this suite exists to
# catch elsewhere).
FN=$(awk '/^# >>> TOOLCHAIN GUARD/,/^# <<< TOOLCHAIN GUARD/' "$HERE/remote/provision.sh" | grep -v '^# [<>]\{3\}')
[ -n "$FN" ] && ok "the guard is present in provision.sh" || { bad "TOOLCHAIN GUARD markers not found"; exit 1; }
# The recorder the failure path must reach, taken from provision.sh so a deleted definition cannot be masked.
REAL_FAIL=$(grep -m1 '^fail() {' "$HERE/remote/provision.sh")
[ -n "$REAL_FAIL" ] && ok "the failure path's recorder is DEFINED in provision.sh (fleet-8l2el)" \
  || bad "provision.sh defines no fail(): the guard's failure path is a 'command not found' and nothing is recorded"
# Assert the PROPERTY that makes it a recorder, not the shape of the definition. A line-RANGE extractor here
# silently returned 39 lines (awk's /^}/ waited for a later brace), and a suite that eval's the wrong text tests
# the wrong thing - so the extraction is checked for what it must contain and that it parses.
printf '%s\n' "$REAL_FAIL" | bash -n - 2>/dev/null && ok "and the extracted recorder parses on its own" \
  || bad "the extracted recorder is not valid bash: $REAL_FAIL"
grep -q 'provision-warnings' <<<"$REAL_FAIL" && ok "and it writes provision-warnings, which is what the hub reads" \
  || bad "the recorder does not write provision-warnings: $REAL_FAIL"
echo "$FN" | bash -n - 2>/dev/null && ok "and it parses standalone" || bad "extracted guard has a syntax error"
# The defect this fixes: the linking was three independent branches each free to skip. Assert the guard is
# actually CALLED from provision.sh, or it is decoration.
grep -qE '^assert_toolchain \|\| true$' "$HERE/remote/provision.sh" && ok "provision.sh CALLS the guard" \
  || bad "the guard is defined but never called"
grep -q 'assert_toolchain() {' "$HERE/remote/provision.sh" && ok "and the guard is defined" || bad "no definition"

# Fixture paths MIRROR PRODUCTION (~/.nvm/versions/node/vX/bin), because the coherence rule reads the node
# version out of the resolved path: a fixture with tidy invented paths would test nothing but itself.
NODE_V=v22.0.0
setup() { # $1=which of node/npm/npx to LINK into usrbin
  ROOT=$(mktemp -d)
  mkdir -p "$ROOT/.nvm/versions/node/$NODE_V/bin" "$ROOT/.nvm/versions/node/$NODE_V/lib/node_modules/npm/bin" "$ROOT/usrbin" "$ROOT/bin"
  printf '#!/bin/bash\necho %s\n' "$NODE_V" > "$ROOT/.nvm/versions/node/$NODE_V/bin/node"; chmod +x "$ROOT/.nvm/versions/node/$NODE_V/bin/node"
  printf '#!/bin/bash\necho 10.9.0\n' > "$ROOT/.nvm/versions/node/$NODE_V/lib/node_modules/npm/bin/npm-cli.js"; chmod +x "$ROOT/.nvm/versions/node/$NODE_V/lib/node_modules/npm/bin/npm-cli.js"
  ln -sf "$ROOT/.nvm/versions/node/$NODE_V/lib/node_modules/npm/bin/npm-cli.js" "$ROOT/.nvm/versions/node/$NODE_V/bin/npm"
  printf '#!/bin/bash\necho 10.9.0\n' > "$ROOT/.nvm/versions/node/$NODE_V/bin/npx"; chmod +x "$ROOT/.nvm/versions/node/$NODE_V/bin/npx"
  for t in git bd; do printf '#!/bin/bash\nexit 0\n' > "$ROOT/bin/$t"; chmod +x "$ROOT/bin/$t"; done
  for t in $1; do ln -sf "$ROOT/.nvm/versions/node/$NODE_V/bin/$t" "$ROOT/usrbin/$t"; done
}
run_guard() {
  export FLEET_USRBIN="$ROOT/usrbin"
  export PATH="$ROOT/.nvm/versions/node/$NODE_V/bin:$ROOT/bin:$ROOT/usrbin:/usr/bin:/bin"
  say() { echo "    $*"; }
  # fleet-8l2el: the REAL fail() from provision.sh, never a stub. The suite that stubbed it went green while the
  # definition was deleted from provision.sh, so the guard's failure path was `command not found` and
  # ~/.fleet/provision-warnings was NEVER WRITTEN - the suite could not see the deletion because it supplied
  # the very thing that was missing. A stubbed recorder cannot see a deleted recorder.
  export HOME="$ROOT/home"; mkdir -p "$HOME/.fleet"
  eval "$REAL_FAIL"
  sudo() { "$@"; }
  eval "$FN"
  assert_toolchain
}

# 1. A coherent set passes.
setup "node npm npx"
out=$(run_guard 2>&1); rc=$?
[ $rc -eq 0 ] && ok "a complete, coherent set passes" || bad "a complete set was rejected: $out"

# 2. THE BUG: npm not linked into /usr/bin, though it resolves via PATH (nvm). Must be caught.
setup "node npx"
out=$(run_guard 2>&1); rc=$?
if echo "$out" | grep -qi "repaired\|INCOMPLETE"; then ok "a missing /usr/bin/npm is caught even though npm resolves on PATH"
else bad "the half-linked set PASSED (this is how fleet-4v0z hid): $out"; fi
[ -x "$ROOT/usrbin/npm" ] && ok "and the repair relinked the WHOLE set (npm now present)" \
  || bad "the repair did not relink npm"

# 3. Unrepairable (node's own dir has no npm): must fail loudly and name the tool.
ROOT=$(mktemp -d); mkdir -p "$ROOT/.nvm/versions/node/$NODE_V/bin" "$ROOT/usrbin" "$ROOT/bin"
printf '#!/bin/bash\necho %s\n' "$NODE_V" > "$ROOT/.nvm/versions/node/$NODE_V/bin/node"; chmod +x "$ROOT/.nvm/versions/node/$NODE_V/bin/node"
ln -sf "$ROOT/.nvm/versions/node/$NODE_V/bin/node" "$ROOT/usrbin/node"
for t in git bd npm npx; do printf '#!/bin/bash\nexit 0\n' > "$ROOT/bin/$t"; chmod +x "$ROOT/bin/$t"; done
out=$(run_guard 2>&1); rc=$?
[ $rc -ne 0 ] && ok "an unrepairable set fails (non-zero) rather than passing quietly" \
  || bad "an unrepairable set returned 0"
echo "$out" | grep -q "fleet-4v0z" && ok "and the failure names the incident, so the reader finds the history" \
  || bad "the failure does not name the incident"

# 4. Coherence: npm from a DIFFERENT node installation must not pass as coherent.
setup "node npx"
# an npm from a DIFFERENT node version: the thing that actually breaks a gate.
mkdir -p "$ROOT/.nvm/versions/node/v18.0.0/lib/node_modules/npm/bin"
printf '#!/bin/bash\necho 9.0.0\n' > "$ROOT/.nvm/versions/node/v18.0.0/lib/node_modules/npm/bin/npm-cli.js"
chmod +x "$ROOT/.nvm/versions/node/v18.0.0/lib/node_modules/npm/bin/npm-cli.js"
export PATH="$ROOT/.nvm/versions/node/v18.0.0/lib/node_modules/npm/bin:$PATH"
out=$(run_guard 2>&1); rc=$?
echo "$out" | grep -qi "repaired\|INCOMPLETE\|still" && ok "a set drawn from two installations is not accepted silently" \
  || bad "a two-installation set passed: $out"

# 5. THE HEALTH CHECK: the class must be VISIBLE, not merely fixed. A missing tool has to reach /status (so
#    the dashboard shows it) and the watchdog (so Paul is told), or the next occurrence hides exactly as this
#    one did - and the check must ask the CLEAN-CONTEXT question, not "is it on PATH?".
grep -q "missing core tools" "$HERE/watchdog/watchdog.mjs" && ok "the watchdog alerts on missing core tools" \
  || bad "nothing alerts when a core tool is missing"
grep -q "fleet-4v0z" "$HERE/watchdog/watchdog.mjs" && ok "the alert names the incident" \
  || bad "the alert does not name the incident"
grep -q "PATH=/usr/bin:/bin command -v" "$HERE/inbox/status.mjs" && ok "/status checks tools in the clean context a gate gets" \
  || bad "/status checks tools with the login PATH, which is the check that MISSED the bug"
grep -q "tools," "$HERE/inbox/status.mjs" && ok "/status reports the tools field (the dashboard can show it)" \
  || bad "/status does not report the tools field"
for t in node npm npx git bd; do
  grep -q "\\b$t\\b" "$HERE/inbox/status.mjs" && : || bad "status omits $t"
done
ok "status covers node, npm, npx, git and bd"

# 6. THE REPAIR MUST NOT BREAK WHAT WORKS. On voicebox /usr/bin/node is a REAL binary while npm/npx link into
#    nvm at the SAME version. A path-prefix rule calls that broken; a repair that relinks node from "/usr/bin"
#    makes /usr/bin/node a symlink to ITSELF. Both were real in my first drafts.
ROOT=$(mktemp -d); mkdir -p "$ROOT/.nvm/versions/node/v22.0.0/lib/node_modules/npm/bin" "$ROOT/usrbin" "$ROOT/bin"
printf '#!/bin/bash\necho v22.0.0\n' > "$ROOT/usrbin/node"; chmod +x "$ROOT/usrbin/node"   # REAL file, not a link
printf '#!/bin/bash\necho 10.9.0\n' > "$ROOT/.nvm/versions/node/v22.0.0/lib/node_modules/npm/bin/npm-cli.js"
chmod +x "$ROOT/.nvm/versions/node/v22.0.0/lib/node_modules/npm/bin/npm-cli.js"
for t in npm npx; do ln -sf "$ROOT/.nvm/versions/node/v22.0.0/lib/node_modules/npm/bin/npm-cli.js" "$ROOT/usrbin/$t"; done
for t in git bd; do printf '#!/bin/bash\nexit 0\n' > "$ROOT/bin/$t"; chmod +x "$ROOT/bin/$t"; done
out=$(run_guard 2>&1); rc=$?
[ $rc -eq 0 ] && ok "a real /usr/bin/node with same-version npm in nvm is coherent (the voicebox shape)" \
  || bad "the voicebox shape was rejected as broken: $out"
[ -f "$ROOT/usrbin/node" ] && [ ! -L "$ROOT/usrbin/node" ] && ok "and node was NOT relinked into a self-symlink" \
  || bad "node was relinked to point at itself"

# 7. A MISMATCH must fail AND must not break the npm it found, and the advice must not be the relink recipe
#    (relinking is what produces the self-link).
ROOT=$(mktemp -d); mkdir -p "$ROOT/.nvm/versions/node/v18.0.0/lib/node_modules/npm/bin" "$ROOT/usrbin" "$ROOT/bin"
printf '#!/bin/bash\necho v22.0.0\n' > "$ROOT/usrbin/node"; chmod +x "$ROOT/usrbin/node"
printf '#!/bin/bash\necho 9.0.0\n' > "$ROOT/.nvm/versions/node/v18.0.0/lib/node_modules/npm/bin/npm-cli.js"
chmod +x "$ROOT/.nvm/versions/node/v18.0.0/lib/node_modules/npm/bin/npm-cli.js"
for t in npm npx; do ln -sf "$ROOT/.nvm/versions/node/v18.0.0/lib/node_modules/npm/bin/npm-cli.js" "$ROOT/usrbin/$t"; done
for t in git bd; do printf '#!/bin/bash\nexit 0\n' > "$ROOT/bin/$t"; chmod +x "$ROOT/bin/$t"; done
out=$(run_guard 2>&1); rc=$?
[ $rc -ne 0 ] && ok "tools from different node versions fail (relinking cannot fix it)" || bad "a mismatch returned 0"
[ -L "$ROOT/usrbin/npm" ] && [ -x "$(readlink -f "$ROOT/usrbin/npm")" ] && ok "and the existing npm is left WORKING, not turned into a self-link" \
  || bad "the mismatch repair broke npm"
echo "$out" | grep -q "Do NOT relink" && ok "and the advice does not recommend the relink that would break it" \
  || bad "the failure still recommends relinking"

# 8. THE FAILURE PATH MUST REACH THE WARNINGS FILE (fleet-8l2el). The guard returning 1 is not enough: the hub
#    reads ~/.fleet/provision-warnings, and the incident shape was a failure that recorded NOTHING.
ROOT=$(mktemp -d); mkdir -p "$ROOT/.nvm/versions/node/$NODE_V/bin" "$ROOT/usrbin" "$ROOT/bin"
printf '#!/bin/bash\necho %s\n' "$NODE_V" > "$ROOT/.nvm/versions/node/$NODE_V/bin/node"; chmod +x "$ROOT/.nvm/versions/node/$NODE_V/bin/node"
ln -sf "$ROOT/.nvm/versions/node/$NODE_V/bin/node" "$ROOT/usrbin/node"
for t in git bd npm npx; do printf '#!/bin/bash\nexit 0\n' > "$ROOT/bin/$t"; chmod +x "$ROOT/bin/$t"; done
out=$(run_guard 2>&1); rc=$?
[ $rc -ne 0 ] && ok "an unrepairable set still fails non-zero" || bad "unrepairable set returned 0"
REC="$ROOT/home/.fleet/provision-warnings"   # run_guard runs in a command substitution: its HOME export does not reach us
[ -s "$REC" ] && ok "and the failure is RECORDED in provision-warnings, so the hub is told" \
  || bad "the guard failed without recording anything - the hub sees an idle VM (this is fleet-8l2el)" "looked in $REC; dir: $(ls -la "$ROOT/home/.fleet" 2>&1 | head -3 | tr '\n' ' ')"
grep -qi "toolchain" "$REC" 2>/dev/null && ok "and the record names the fault" \
  || bad "the record does not name the toolchain fault" "provision-warnings holds: $(head -c 300 "$REC" 2>/dev/null)"

# 9. THE REACHABLE SELF-LINK (fleet-661p2). The destination is a SYMLINK whose resolution stays inside $u: ln -sf
#    would unlink and recreate it, so $u/node becomes a symlink to $u/node. (For a REAL file GNU ln refuses by
#    itself, which is why the earlier claim about the voicebox shape was unsupported - the guard covers THIS shape.)
ROOT=$(mktemp -d); mkdir -p "$ROOT/.nvm/versions/node/v22.0.0/bin" "$ROOT/.nvm/versions/node/v22.0.0/lib/node_modules/npm/bin" "$ROOT/usrbin" "$ROOT/bin"
printf '#!/bin/bash\necho v22.0.0\n' > "$ROOT/usrbin/node.real"; chmod +x "$ROOT/usrbin/node.real"
ln -sf "$ROOT/usrbin/node.real" "$ROOT/usrbin/node"          # a symlink that RESOLVES inside $u
printf '#!/bin/bash\necho 10.9.0\n' > "$ROOT/.nvm/versions/node/v22.0.0/lib/node_modules/npm/bin/npm-cli.js"; chmod +x "$ROOT/.nvm/versions/node/v22.0.0/lib/node_modules/npm/bin/npm-cli.js"
for t in npm npx; do ln -sf "$ROOT/.nvm/versions/node/v22.0.0/lib/node_modules/npm/bin/npm-cli.js" "$ROOT/usrbin/$t"; done
for t in git bd; do printf '#!/bin/bash\nexit 0\n' > "$ROOT/bin/$t"; chmod +x "$ROOT/bin/$t"; done
out=$(run_guard 2>&1); rc=$?
r="$(readlink -f "$ROOT/usrbin/node" 2>/dev/null)"
[ -n "$r" ] && [ "$r" != "$ROOT/usrbin/node" ] && ok "a symlinked /usr/bin/node is not turned into a symlink to itself (fleet-661p2)" \
  || bad "the repair made node point at itself: $out"
[ -x "$ROOT/usrbin/node" ] && ok "and node still works after the repair" || bad "node was broken by the repair"
rm -rf "$ROOT"

rm -rf "${ROOT:-}"
echo "toolchain set: $((total-fails))/$total"
[ $fails -eq 0 ]

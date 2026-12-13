#!/usr/bin/env bash
# tests/fleet-env-loader.test.sh — the shared safe loader for ~/.fleet/env (fleet-xkvx read side, folded into fleet-1djm).
#
# Why this suite exists: every value in ~/.fleet/env is EVALUATED when a shell sources it, so a deploy that
# persisted a temporary directory named .../repo$(touch-injected) into FLEET_VM made that substitution RUN for
# every lane on the VM - not merely sit there. remote/provision.sh now refuses to WRITE such a value; this loader
# is the read side, so a machine that already carries one can still be inspected and repaired rather than only
# being described. Two consumers share it (remote/lanes.sh and remote/run-lane.sh, the second of which runs on
# every lane start), which is exactly why it is one file and not two copies.
#
# Self-contained: a throwaway HOME with the repo symlinked in as ~/fleet. Run it directly:
#
#   bash tests/fleet-env-loader.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
LIB="$HERE/remote/fleet-env.sh"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"; mkdir -p "$HOME/.fleet/lanes"
ln -s "$HERE" "$HOME/fleet"     # lanes.sh/run-lane.sh read fleet.conf and roles/ from ~/fleet
ENV="$HOME/.fleet/env"

# call the loader in a subshell and print the state it left behind
loaded() { timeout 30 bash --noprofile --norc -c '. "$1"; fleet_env_source; printf "VM=[%s] PROJ=[%s]\n" "${FLEET_VM:-unset}" "${FLEET_PROJECT:-unset}"' _ "$LIB" 2>&1; }

echo "1. the loader loads safe values and reports nothing"
cat > "$ENV" <<EOF
export FLEET_VM=safe-vm FLEET_PROJECT=safe-proj
export FLEET_PROJECT_DIR=\$HOME/repo
EOF
out=$(loaded)
has "$out" "VM=[safe-vm] PROJ=[safe-proj]" "1a both keys load from the one line provision.sh writes"
hasnt "$out" "refusing" "1b a clean file is not reported"

echo "2. a command substitution is refused, reported, and never executed (fleet-xkvx)"
rm -f "$HOME/INJ"
cat >> "$ENV" <<EOF
export FLEET_VM=x\$(touch $HOME/INJ)
export FLEET_PROJECT=kept
EOF
out=$(loaded)
[ -e "$HOME/INJ" ] && bad "2a nothing was executed" "$HOME/INJ was created" || ok "2a nothing was executed"
has "$out" "refusing to evaluate a command substitution" "2b the refusal is reported on stderr"
has "$out" "PROJ=[kept]" "2c the rest of the file still loads: only the offending assignment is dropped"
has "$out" "VM=[safe-vm]" "2d the injected assignment is dropped, the last VALID one stands"

echo "3. a backtick is refused the same way"
rm -f "$HOME/INJ2"
printf 'export FLEET_VM=`touch %s`\nexport FLEET_PROJECT=kept2\n' "$HOME/INJ2" > "$ENV"
out=$(loaded)
[ -e "$HOME/INJ2" ] && bad "3a nothing was executed" "$HOME/INJ2 was created" || ok "3a nothing was executed"
has "$out" "refusing to evaluate a command substitution" "3b it is reported"
has "$out" "PROJ=[kept2]" "3c and the rest still loads"

echo "4. sourcing semantics are preserved: the LAST assignment wins"
printf 'export FLEET_VM=first\nexport FLEET_VM=second\n' > "$ENV"
out=$(loaded)
has "$out" "VM=[second]" "4a the last assignment wins, exactly as a plain source would"

echo "5. lanes.sh uses the loader - and still runs on an infected VM (it is the repair path)"
rm -f "$HOME/INJ3"
printf 'export FLEET_VM=x$(touch %s)\nexport FLEET_MAX_LANES=2\n' "$HOME/INJ3" > "$ENV"
out=$(timeout 30 bash "$HOME/fleet/remote/lanes.sh" list 2>&1); rc=$?
[ -e "$HOME/INJ3" ] && bad "5a lanes.sh did not execute the injected value" "$HOME/INJ3 was created" || ok "5a lanes.sh did not execute the injected value"
has "$out" "refusing to evaluate a command substitution" "5b lanes.sh says why"
[ "$rc" = 0 ] && ok "5c lanes.sh still ran (an audit must work on the machine it is auditing)" || bad "5c lanes.sh still ran" "rc=$rc"

echo "6. run-lane.sh uses the same loader (it runs on every lane start)"
printf 'ROLE=nosuchrole\nMODEL=\nWORKDIR=%s\nBEAD=b\n' "$HOME" > "$HOME/.fleet/lanes/probe.conf"
rm -f "$HOME/INJ4"
printf 'export FLEET_VM=x$(touch %s)\n' "$HOME/INJ4" > "$ENV"
out=$(timeout 30 bash "$HOME/fleet/remote/run-lane.sh" probe 2>&1)
[ -e "$HOME/INJ4" ] && bad "6a run-lane.sh did not execute the injected value" "$HOME/INJ4 was created" || ok "6a run-lane.sh did not execute the injected value"
has "$out" "refusing to evaluate a command substitution" "6b and it says why"

echo "7. a path in FLEET_VM or FLEET_PROJECT is dropped (fleet-twhg)"
cat > "$ENV" <<EOF
export FLEET_VM=safe-vm FLEET_PROJECT=safe-proj
export FLEET_VM=/tmp/tmpdeadroot/repo-b
export FLEET_PROJECT=/tmp/tmpdeadroot/repo-b
EOF
out=$(loaded)
has "$out" "refusing to load path in FLEET_VM/FLEET_PROJECT" "7a path in FLEET_VM is refused"
has "$out" "VM=[safe-vm] PROJ=[safe-proj]" "7b valid earlier value is retained"

echo "8. run-lane.sh sanitizes VM identifier and exports clean BEADS_ACTOR (fleet-twhg)"
# 8a: invalid path in env is dropped, falls back to ~/.fleet/project (exact match)
cat > "$ENV" <<EOF
export FLEET_VM=/tmp/tmpdeadroot/repo-b FLEET_PROJECT=/tmp/tmpdeadroot/repo-b
EOF
echo "fleet-manager" > "$HOME/.fleet/project"
mkdir -p "$HOME/journal"
echo '{"deepseek/deepseek-flash":1000000}' > "$HOME/.fleet/model-windows.json"
printf 'ROLE=implementer\nMODEL=\nWORKDIR=%s\nBEAD=b\n' "$HOME" > "$HOME/.fleet/lanes/twhg-test.conf"
prep_out=$(env -i HOME="$HOME" PATH="$PATH" FLEET_PREPARE_JSON=1 timeout 30 bash "$HOME/fleet/remote/run-lane.sh" twhg-test 2>/dev/null)
b_actor=$(jq -r '.env.BEADS_ACTOR // empty' <<<"$prep_out" 2>/dev/null)
f_vm=$(jq -r '.env.FLEET_VM // empty' <<<"$prep_out" 2>/dev/null)
f_vm_name=$(jq -r '.env.FLEET_VM_NAME // empty' <<<"$prep_out" 2>/dev/null)
[ "$b_actor" = "fleet-manager-twhg-test" ] && ok "8a BEADS_ACTOR exact match on project fallback" || bad "8a BEADS_ACTOR expected fleet-manager-twhg-test" "got $b_actor"
[ "$f_vm" = "fleet-manager" ] && ok "8b FLEET_VM exact match on project fallback" || bad "8b FLEET_VM expected fleet-manager" "got $f_vm"
[ "$f_vm_name" = "fleet-manager" ] && ok "8c FLEET_VM_NAME exact match on project fallback" || bad "8c FLEET_VM_NAME expected fleet-manager" "got $f_vm_name"

# 8b: invalid path in env and missing ~/.fleet/project falls back to hostname
rm -f "$HOME/.fleet/project"
mkdir -p "$HOME/bin"
cat > "$HOME/bin/hostname" <<'H'
#!/usr/bin/env bash
echo "voicebox"
H
chmod +x "$HOME/bin/hostname"
prep_out2=$(env -i HOME="$HOME" PATH="$HOME/bin:$PATH" FLEET_PREPARE_JSON=1 timeout 30 bash "$HOME/fleet/remote/run-lane.sh" twhg-test 2>/dev/null)
b_actor2=$(jq -r '.env.BEADS_ACTOR // empty' <<<"$prep_out2" 2>/dev/null)
f_vm2=$(jq -r '.env.FLEET_VM // empty' <<<"$prep_out2" 2>/dev/null)
[ "$b_actor2" = "voicebox-twhg-test" ] && ok "8d BEADS_ACTOR exact match on hostname fallback" || bad "8d BEADS_ACTOR expected voicebox-twhg-test" "got $b_actor2"
[ "$f_vm2" = "voicebox" ] && ok "8e FLEET_VM exact match on hostname fallback" || bad "8e FLEET_VM expected voicebox" "got $f_vm2"

# 8f: non-conforming hostname fails closed and exits 1
cat > "$HOME/bin/hostname" <<'H'
#!/usr/bin/env bash
echo "/bad/hostname/path"
H
chmod +x "$HOME/bin/hostname"
rc_bad=0
prep_bad=$(env -i HOME="$HOME" PATH="$HOME/bin:$PATH" FLEET_PREPARE_JSON=1 timeout 30 bash "$HOME/fleet/remote/run-lane.sh" twhg-test 2>/dev/null) || rc_bad=$?
[ "$rc_bad" -ne 0 ] && [ -z "$prep_bad" ] && ok "8f non-conforming hostname fails closed (exit non-zero, no output)" || bad "8f non-conforming hostname did not fail closed" "rc=$rc_bad out=$prep_bad"
grep -q "cannot derive valid VM identifier" "$HOME/.fleet/lanes/twhg-test.log" && ok "8g non-conforming hostname logs failure to lane log" || bad "8g failure message not logged" ""

echo "9. multi-line command substitutions and continuations are refused and never executed (fleet-yxh8)"
# 9a-9c: multi-line $(...) body is dropped and leaves no trace
rm -f "$HOME/MULTI_INJ"
cat > "$ENV" <<EOF
export FLEET_VM=safe-vm
export FLEET_PROJECT=x\$(
touch $HOME/MULTI_INJ
)
export FLEET_MAX_LANES=2
EOF
out=$(loaded)
[ -e "$HOME/MULTI_INJ" ] && bad "9a multi-line command substitution body was executed" "$HOME/MULTI_INJ was created" || ok "9a multi-line command substitution body was NOT executed"
has "$out" "refusing to evaluate a command substitution" "9b multi-line substitution refusal is reported"
has "$out" "VM=[safe-vm]" "9c valid assignment before substitution is retained"

# 9d: trailing backslash continuation does not execute subsequent command
rm -f "$HOME/SLASH_INJ"
cat > "$ENV" <<EOF
export FLEET_VM=safe-vm
export FLEET_PROJECT=x\\
touch $HOME/SLASH_INJ
export FLEET_MAX_LANES=2
EOF
out=$(loaded)
[ -e "$HOME/SLASH_INJ" ] && bad "9d backslash continuation body was executed" "$HOME/SLASH_INJ was created" || ok "9d backslash continuation body was NOT executed"

# 9e: unclosed quote continuation does not execute subsequent command
rm -f "$HOME/QUOTE_INJ"
cat > "$ENV" <<EOF
export FLEET_VM=safe-vm
export FLEET_PROJECT='unclosed
touch $HOME/QUOTE_INJ
'
export FLEET_MAX_LANES=2
EOF
out=$(loaded)
[ -e "$HOME/QUOTE_INJ" ] && bad "9e unclosed quote continuation body was executed" "$HOME/QUOTE_INJ was created" || ok "9e unclosed quote continuation body was NOT executed"

echo "10. command statements, separators, and malformed lines are refused loudly (fleet-a2w1b, fleet-nrbvr)"
# 10a-10b: X=1 touch ... minimal command statement
rm -f "$HOME/MIN_INJ"
printf 'X=1 touch %s\n' "$HOME/MIN_INJ" > "$ENV"
out=$(loaded)
[ -e "$HOME/MIN_INJ" ] && bad "10a minimal command statement was executed" "$HOME/MIN_INJ was created" || ok "10a minimal command statement was NOT executed"
has "$out" "refusing to load malformed or command statement" "10b malformed/command refusal reported on stderr"

# 10c: continuation line disguised as assignment-prefixed command
rm -f "$HOME/CONT_INJ"
cat > "$ENV" <<EOF
export FLEET_VM=safe-vm
export FLEET_PROJECT=x\$(
X=1 touch $HOME/CONT_INJ
)
export FLEET_MAX_LANES=2
EOF
out=$(loaded)
[ -e "$HOME/CONT_INJ" ] && bad "10c assignment-prefixed command continuation was executed" "$HOME/CONT_INJ was created" || ok "10c assignment-prefixed command continuation was NOT executed"

# 10d: semicolon command chaining
rm -f "$HOME/SEMI_INJ"
printf 'export FLEET_VM=safe-vm; touch %s\n' "$HOME/SEMI_INJ" > "$ENV"
out=$(loaded)
[ -e "$HOME/SEMI_INJ" ] && bad "10d semicolon command was executed" "$HOME/SEMI_INJ was created" || ok "10d semicolon command was NOT executed"
has "$out" "refusing to load line for key FLEET_VM (shell operators)" "10d2 shell operator refusal reported on stderr"

# 10e: && command chaining
rm -f "$HOME/AND_INJ"
printf 'export FLEET_VM=safe-vm && touch %s\n' "$HOME/AND_INJ" > "$ENV"
out=$(loaded)
[ -e "$HOME/AND_INJ" ] && bad "10e && command was executed" "$HOME/AND_INJ was created" || ok "10e && command was NOT executed"

# 10f: pipe command chaining
rm -f "$HOME/PIPE_INJ"
printf 'export FLEET_VM=safe-vm|touch %s\n' "$HOME/PIPE_INJ" > "$ENV"
out=$(loaded)
[ -e "$HOME/PIPE_INJ" ] && bad "10f pipe command was executed" "$HOME/PIPE_INJ was created" || ok "10f pipe command was NOT executed"

# 10g: unbalanced quotes diagnostics (fleet-nrbvr)
cat > "$ENV" <<EOF
export FLEET_VM=safe-vm
export FLEET_MAX_LANES=don'
EOF
out=$(loaded)
has "$out" "refusing to load line for key FLEET_MAX_LANES (unbalanced quotes)" "10g unbalanced quotes reported on stderr"
hasnt "$out" "don'" "10g2 value is never printed to stderr (no secret leak)"

# 10h: trailing backslash continuation diagnostics (fleet-nrbvr)
cat > "$ENV" <<EOF
export FLEET_VM=safe-vm
export FLEET_MAX_LANES=2\\
EOF
out=$(loaded)
has "$out" "refusing to load line for key FLEET_MAX_LANES (continuation)" "10h continuation reported on stderr"

echo "11. provisioner output contract: transcribed from real ~/.fleet/env on this VM (fleet-urhcb)"
cat > "$ENV" <<'EOF'
export FLEET_VM=fleet-manager FLEET_PROJECT=fleet-manager FLEET_PROJECT_DIR=/home/exedev/fleet FLEET_REPO_DIR=/home/exedev/fleet FLEET_HUB=fleet-manager
export GH_HOST=github.int.exe.xyz BD_NON_INTERACTIVE=1 BD_NO_REMOTE_ADOPT=1   # fleet-zhu
export NVM_DIR=$HOME/.nvm; [ -s $NVM_DIR/nvm.sh ] && . $NVM_DIR/nvm.sh >/dev/null 2>&1
export GIT_EDITOR=true GIT_SEQUENCE_EDITOR=true GIT_MERGE_AUTOEDIT=no GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat PAGER=cat EDITOR=true VISUAL=true
export PATH=$HOME/fleet/bin:$HOME/.local/bin:$PATH
export FLEET_EXTRA="a & b" URL="https://x.com/a?b=1&c=2"
EOF
prov_out=$(timeout 30 bash --noprofile --norc -c '. "$1"; fleet_env_source; printf "GH=[%s] BD=[%s] NVM=[%s] EXTRA=[%s]\n" "${GH_HOST:-unset}" "${BD_NON_INTERACTIVE:-unset}" "${NVM_DIR:-unset}" "${FLEET_EXTRA:-unset}"' _ "$LIB" 2>&1)
has "$prov_out" "GH=[github.int.exe.xyz]" "11a GH_HOST loads despite inline comment"
has "$prov_out" "BD=[1]" "11b BD_NON_INTERACTIVE loads"
has "$prov_out" "NVM=[$HOME/.nvm]" "11c NVM_DIR loads despite trailing legacy tail"
has "$prov_out" "EXTRA=[a & b]" "11d quoted operators in values load safely"
hasnt "$prov_out" "refusing" "11e real provisioned env produces zero refusal warnings"

echo "12. unterminated parentheses and braces are refused and do not abort EOF (fleet-yxtlr)"
rm -f "$HOME/MARK_PAREN" "$HOME/MARK_BRACE"
cat > "$ENV" <<EOF
export FLEET_VM=safe-vm
X=(
touch $HOME/MARK_PAREN
)
export FLEET_MAX_LANES=2
EOF
out=$(timeout 30 bash --noprofile --norc -c '. "$1"; fleet_env_source; printf "VM=[%s] MAX=[%s]\n" "${FLEET_VM:-unset}" "${FLEET_MAX_LANES:-unset}"' _ "$LIB" 2>&1)
[ -e "$HOME/MARK_PAREN" ] && bad "12a paren body was executed" "$HOME/MARK_PAREN was created" || ok "12a paren body was NOT executed"
has "$out" "refusing to load line for key X (unterminated parentheses/braces)" "12b unterminated paren reported on stderr"
has "$out" "MAX=[2]" "12c variables after unterminated statement still load"

cat > "$ENV" <<EOF
export FLEET_VM=safe-vm
X={
touch $HOME/MARK_BRACE
}
export FLEET_MAX_LANES=4
EOF
out=$(timeout 30 bash --noprofile --norc -c '. "$1"; fleet_env_source; printf "VM=[%s] MAX=[%s]\n" "${FLEET_VM:-unset}" "${FLEET_MAX_LANES:-unset}"' _ "$LIB" 2>&1)
[ -e "$HOME/MARK_BRACE" ] && bad "12d brace body was executed" "$HOME/MARK_BRACE was created" || ok "12d brace body was NOT executed"
has "$out" "refusing to load line for key X (unterminated parentheses/braces)" "12e unterminated brace reported on stderr"
has "$out" "MAX=[4]" "12f variables after unterminated brace still load"

echo "13. backslash escapes cannot smuggle commands or bypass operator checks (fleet-a7fi1)"
rm -f "$HOME/PWNED" "$HOME/PWNED_DQ"
cat > "$ENV" <<EOF
export FLEET_VM=safe-vm
A=\\' ; touch $HOME/PWNED 'x' \\'
export FLEET_MAX_LANES=6
EOF
out=$(timeout 30 bash --noprofile --norc -c '. "$1"; fleet_env_source; printf "VM=[%s] MAX=[%s]\n" "${FLEET_VM:-unset}" "${FLEET_MAX_LANES:-unset}"' _ "$LIB" 2>&1)
[ -e "$HOME/PWNED" ] && bad "13a escaped single-quote smuggled command executed" "$HOME/PWNED was created" || ok "13a escaped single-quote smuggled command was NOT executed"
has "$out" "refusing to load line for key A (shell operators)" "13b escaped single-quote operator refusal reported on stderr"
has "$out" "VM=[safe-vm]" "13c safe variables load despite refusal"
has "$out" "MAX=[6]" "13d subsequent safe variables load despite refusal"

cat > "$ENV" <<EOF
export FLEET_VM=safe-vm
A=\\" ; touch $HOME/PWNED_DQ "x" \\"
export FLEET_MAX_LANES=8
EOF
out=$(timeout 30 bash --noprofile --norc -c '. "$1"; fleet_env_source; printf "VM=[%s] MAX=[%s]\n" "${FLEET_VM:-unset}" "${FLEET_MAX_LANES:-unset}"' _ "$LIB" 2>&1)
[ -e "$HOME/PWNED_DQ" ] && bad "13e escaped double-quote smuggled command executed" "$HOME/PWNED_DQ was created" || ok "13e escaped double-quote smuggled command was NOT executed"
has "$out" "refusing to load line for key A (shell operators)" "13f escaped double-quote operator refusal reported on stderr"
has "$out" "MAX=[8]" "13g subsequent safe variables load despite refusal"

# 13h: non-NVM_DIR key with nvm.sh tail is refused, not silently stripped (fleet-zlmut)
rm -f "$HOME/PWNED_ZLMUT"
cat > "$ENV" <<EOF
export FLEET_VM=safe-vm
A=1; [ -s \$NVM_DIR/nvm.sh ] && touch $HOME/PWNED_ZLMUT
export FLEET_MAX_LANES=10
EOF
out=$(timeout 30 bash --noprofile --norc -c '. "$1"; fleet_env_source; printf "VM=[%s] MAX=[%s]\n" "${FLEET_VM:-unset}" "${FLEET_MAX_LANES:-unset}"' _ "$LIB" 2>&1)
[ -e "$HOME/PWNED_ZLMUT" ] && bad "13h non-NVM_DIR nvm tail command executed" "$HOME/PWNED_ZLMUT was created" || ok "13h non-NVM_DIR nvm tail command was NOT executed"
has "$out" "refusing to load line for key A (shell operators)" "13i non-NVM_DIR nvm tail operator refusal reported on stderr"
has "$out" "MAX=[10]" "13j subsequent safe variables load despite refusal"

echo
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

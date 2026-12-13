#!/usr/bin/env bash
# tests/provision-guard.test.sh — the project name is a NAME, not a path (fleet-1djm).
#
# Why this is its own file: remote/provision.sh is being edited in parallel by another lane (fleet-lqta, the
# generate-tool-pins call site, ~710 lines further down), so the tests for this guard live here rather than
# appending a section to tests/provision.test.sh and colliding with theirs.
#
# Why the guard: provision.sh persists $1 into state that OUTLIVES the deploy — ~/.fleet/project,
# ~/.fleet/project-dir, FLEET_VM/FLEET_PROJECT in ~/.fleet/env (which every lane SOURCES), the checkout ~/$P and
# every lane worktree ~/worktrees/$P-<lane>. A deploy that passed its own temporary directory here caused
# four separate incidents: fleet-1djm (a lane's .git pointed at a deleted checkout), fleet-l891 (a temp FLEET_VM
# broke the relay guard and the hub had no inbound channel for nine hours), fleet-osjw (split-brain beads
# databases where work became invisible), and fleet-xkvx (a value carrying a command substitution was EVALUATED
# on every source, because that file is sourced).
#
# Self-contained: a throwaway HOME, minimal PATH, and nothing is cloned. Run it directly:
#
#   bash tests/provision-guard.test.sh
#   PROV_OVERRIDE=$(mktemp) ...   # run the same fixtures against another revision of provision.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
PROV="${PROV_OVERRIDE:-$HERE/remote/provision.sh}"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"; mkdir -p "$HOME"

# env -i so the fixture cannot pick up the operator's own environment (this suite tests a refusal, which needs
# only shell builtins - so it must not depend on anything outside the script being clean).
run() { timeout 30 env -i HOME="$HOME" PATH="/usr/bin:/bin" bash "$PROV" "$@" 2>&1; }

echo "1. a project name that is a PATH is refused, and nothing durable is written (fleet-1djm)"
out=$(run /tmp/tmpdeadroot/repo-b); rc=$?
has "$out" "refusing project name" "1a the refusal says what happened"
has "$out" "/tmp/tmpdeadroot/repo-b" "1b it quotes the name it was given"
has "$out" "fleet-1djm" "1c it names the incident it prevents"
has "$out" "sourced by every lane" "1d and why the sourced env file matters"
[ "$rc" != 0 ] && ok "1e exits non-zero so the deploy sees it" || bad "1e non-zero exit" "rc=$rc"
[ -e "$HOME/.fleet/project" ] && bad "1f nothing persisted" ".fleet/project exists" || ok "1f nothing written to ~/.fleet/project"
[ -e "$HOME/.fleet/env" ] && bad "1g nothing written to the sourced env" ".fleet/env exists" || ok "1g nothing written to ~/.fleet/env"
[ -d "$HOME/tmp" ] && bad "1h no checkout created" "~/\$P exists" || ok "1h no checkout created under ~/\$P"
[ -e "$HOME/worktrees" ] && bad "1i no worktree root created" "" || ok "1i nothing created under ~/worktrees"
has "$out" "fleet-osjw" "1j it names the split-brain beads incident (fleet-osjw)"

echo "2. shell metacharacters are refused: a value in the sourced env would be EVALUATED (fleet-xkvx)"
out=$(run "repo\$(touch $HOME/INJECTED-RAN)"); rc=$?
has "$out" "refusing project name" "2a a command substitution in the name is refused"
[ -e "$HOME/INJECTED-RAN" ] && bad "2b the name is never evaluated" "INJECTED-RAN was created" || ok "2b nothing in the name was evaluated"
[ "$rc" != 0 ] && ok "2c exits non-zero" || bad "2c non-zero exit" "rc=$rc"
for bad_name in "../etc" "a b" "x;touch $HOME/PWNED" 'a`id`b' "." ".." "-flag" "/abs/path"; do
  out=$(run "$bad_name")
  has "$out" "refusing project name" "2d refused: $bad_name"
done
[ -e "$HOME/PWNED" ] && bad "2e no metacharacter name executed" "PWNED exists" || ok "2e no metacharacter name executed"

echo "3. a plain project name is NOT refused by the guard (it must not block real provisioning)"
out=$(run fleet-manager)
hasnt "$out" "refusing project name" "3a a plain name passes the guard"
for good_name in fleet-manager chrome-platform-showcase mwg-train agents-factory vm02 a.b my_vm; do
  out=$(run "$good_name")
  hasnt "$out" "refusing project name" "3b still allowed: $good_name"
done

echo "4. a refused attempt is RECORDED, escaped, and never evaluated"
# Why: a silent refusal would make the guard quietly absorb the very condition it detects - something upstream
# is still handing it a deploy-loop path, and with no record nothing ever learns that. The refused name is
# hostile text, so it is written with %q, and nothing ever sources this log.
log="$HOME/.fleet/provision-calls.log"
rm -f "$log"
hostile="/tmp/tmpdeadroot/repo\$(touch $HOME/INJ3)"
out=$(run "$hostile"); rc=$?
has "$(cat "$log" 2>/dev/null)" "refused" "4a the refusal is recorded in provision-calls.log"
has "$(cat "$log" 2>/dev/null)" 'entry=/tmp/tmpdeadroot/repo\$\(' "4b the name is written %q-escaped, not raw"
grep -qF 'repo$(touch' "$log" 2>/dev/null && bad "4c the raw hostile text is not written" "$(cat "$log")" || ok "4c the raw hostile text is not written"
[ -e "$HOME/INJ3" ] && bad "4d nothing was evaluated while logging" "" || ok "4d nothing was evaluated while logging"
[ "$rc" != 0 ] && ok "4e it still refuses" || bad "4e still refuses" "rc=$rc"
refusals_before=$(grep -c 'refused' "$log" 2>/dev/null || true)
out=$(run fleet-manager)
refusals_after=$(grep -c 'refused' "$log" 2>/dev/null || true)
[ "$refusals_before" = "$refusals_after" ] && ok "4f a plain name appends no refusal record (the refusal is evidence, not noise)" || bad "4f no refusal record for a plain name" "$refusals_before -> $refusals_after"

echo
echo "5. disabled Beads never probes or moves an existing database"
if (
  set -e
  fixture=$(mktemp -d "$HOME/beads-off.XXXXXX")
  mkdir -p "$fixture/.git" "$fixture/.beads"
  echo preserved > "$fixture/.beads/sentinel"
  source <(sed -n '/^setup_canonical_beads() {/,/^}/p' "$PROV")
  timeout() { touch "$fixture/probed"; return 1; }
  FLEET_BEADS=off setup_canonical_beads "$fixture" project || exit 1
  test ! -e "$fixture/probed" && grep -qx preserved "$fixture/.beads/sentinel"
); then ok "5a Beads off leaves project data alone"; else bad "5a disabled Beads touched the checkout"; fi
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

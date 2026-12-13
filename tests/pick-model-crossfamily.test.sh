#!/usr/bin/env bash
# tests/pick-model-crossfamily.test.sh — regression tests for the fleet-ccfq fix: a REVIEWER rotation pick
# must not land on the implementer's own model family when the implementer's model is known
# (FLEET_IMPL_MODEL), and must fail closed when the rotation cannot avoid it. The subagent picker has had
# the parent-provider skip since birth; the lane picker did not, which is how rev-<n> silently ran the VM
# default - the implementer's model on deepseek-defaulting VMs (web-uplift, fleet-ql8a).
#
# Self-contained: a fixture HOME with a minimal fleet.conf; no network, no real models, no lane started.
#   bash tests/pick-model-crossfamily.test.sh
# The same fixtures run against another revision via PICK_OVERRIDE (before/after evidence):
#   git show <old-sha>:remote/pick-model.sh > /tmp/old-pick && PICK_OVERRIDE=/tmp/old-pick bash tests/pick-model-crossfamily.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
PICK="${PICK_OVERRIDE:-$HERE/remote/pick-model.sh}"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
eq()   { [ "$1" = "$2" ] && ok "$3" || bad "$3" "got [$1] want [$2]"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"; mkdir -p "$HOME/.fleet/lanes" "$ROOT/fleet/remote"
export FLEET_VM=test-vm
# pick-model sources the fleet.conf NEXT TO ITSELF ($HERE/fleet.conf), so the fixture must carry its own
# copy of the script + conf (same approach as tests/subagent-cooldown.test.sh). PICK_OVERRIDE lands as the
# script copy so before/after runs use the identical fixture conf.
cp "${PICK_OVERRIDE:-$HERE/remote/pick-model.sh}" "$ROOT/fleet/remote/pick-model.sh"
PICK="$ROOT/fleet/remote/pick-model.sh"
# a reviewer rotation with a deepseek entry (like the hub's) and a single-provider rotation for the
# fail-closed case; cooldown and model-windows files ABSENT so everything counts as healthy
cat > "$ROOT/fleet/fleet.conf" <<'C'
FLEET_MODEL_IMPL="deepseek/deepseek-flash"
FLEET_ROTATION_IMPL="deepseek/deepseek-flash antigravity/gemini-3.8-flash zai/glm-5.3"
FLEET_ROTATION_REVIEWER="antigravity/gemini-3.8-flash deepseek/deepseek-flash zai/glm-5.3"
C

# --- the fix: implementer known -> reviewer never lands on its family -------------------------
echo "1. reviewer rotation skips the implementer's family (fleet-ccfq)"
for lane in r1 r2 r3 r4 r5 r6 r7 r8; do
  if m=$(FLEET_IMPL_MODEL="deepseek/deepseek-flash" bash "$PICK" reviewer "$lane"); then
    if [ "${m%%/*}" != "deepseek" ]; then ok "1.$lane reviewer '$lane' -> $m (not the implementer's family)"; else bad "1.$lane reviewer resolved to the implementer's family" "$m"; fi
  else
    bad "1.$lane pick exited nonzero" "$m"
  fi
done

echo "2. implementer on antigravity -> deepseek becomes pickable again"
m=$(FLEET_IMPL_MODEL="antigravity/gemini-3.1-pro" bash "$PICK" reviewer some-lane)
[ "${m%%/*}" != "antigravity" ] && ok "2a antigravity implementer excluded (got $m)" || bad "2a reviewer resolved to antigravity" "$m"

echo "3. fail closed: rotation is only the implementer's family"
printf 'FLEET_MODEL_IMPL="deepseek/deepseek-flash"\nFLEET_ROTATION_REVIEWER="zai/glm-5.3 zai/glm-5.1"\n' > "$ROOT/fleet/fleet.conf"
m=$(FLEET_IMPL_MODEL="zai/glm-5.3" bash "$PICK" reviewer some-lane 2>"$ROOT/err"); rc=$?
[ "$rc" = 1 ] && ok "3a single-family rotation refuses (exit 1)" || bad "3a expected exit 1, got $rc" "$m"
[ -z "$m" ] && ok "3b refusal prints no model on stdout" || bad "3b stdout not empty" "$m"
has "$(cat "$ROOT/err")" "fleet-ccfq" "3c refusal names the rule and the bead"
has "$(cat "$ROOT/err")" "implementer runs zai/glm-5.3" "3d refusal says what blocked it"

echo "4. unknown implementer (no env) -> old behavior preserved, unguarded"
printf 'FLEET_MODEL_IMPL="deepseek/deepseek-flash"\nFLEET_ROTATION_IMPL="deepseek/deepseek-flash antigravity/gemini-3.8-flash zai/glm-5.3"\nFLEET_ROTATION_REVIEWER="antigravity/gemini-3.8-flash deepseek/deepseek-flash zai/glm-5.3"\n' > "$ROOT/fleet/fleet.conf"
m=$(bash "$PICK" reviewer r1)
[ -n "$m" ] && ok "4a unguarded pick still resolves ($m)" || bad "4a unguarded pick returned nothing"
case ${m%%/*} in deepseek|antigravity|zai) ok "4b unguarded pick stays in the rotation";; *) bad "4b unguarded pick left the rotation" "$m";; esac

echo "5. the guard is reviewer-specific: implementer/coordinator picks are untouched"
m=$(FLEET_IMPL_MODEL="deepseek/deepseek-flash" bash "$PICK" implementer any-lane)
eq "${m%%/*}" "deepseek" "5a implementer still resolves from its own rotation (may be the VM default)"
m=$(FLEET_IMPL_MODEL="deepseek/deepseek-flash" bash "$PICK" architect any-lane 2>/dev/null)
[ -n "$m" ] && ok "5b architect unaffected ($m)" || bad "5b architect pick broke" "$m"

echo "5b. the --next failover walk applies the same exclusion (review round-1 P1)"
m=$(FLEET_IMPL_MODEL="deepseek/deepseek-flash" bash "$PICK" reviewer some-lane --next openai-codex/gpt-6-sol)
[ "${m%%/*}" != "deepseek" ] && ok "5b.1 failover cannot land on the implementer's family (got $m)" || bad "5b.1 failover leaked to the implementer's family" "$m"
m=$(bash "$PICK" reviewer some-lane --next openai-codex/gpt-6-sol)
[ -n "$m" ] && ok "5b.2 unguarded failover still resolves ($m)" || bad "5b.2 unguarded --next returned nothing" ""

echo "6. impl-model resolver: assignee lane first, spawner second, nothing third"
cat > "$HOME/bin-bd" <<'S'
#!/usr/bin/env bash
case "$1" in show) echo "title"; echo "Assignee: test-vm-imp-x · Type: bug";; *) echo '[]' ;; esac
S
chmod +x "$HOME/bin-bd"
mkdir -p "$HOME/bin"; cp "$HOME/bin-bd" "$HOME/bin/bd"
printf 'zai/glm-5.3\n' > "$HOME/.fleet/lanes/imp-x.model"
export FLEET_LANE=coord-lane
printf 'deepseek/deepseek-flash\n' > "$HOME/.fleet/lanes/coord-lane.model"
m=$(cd "$ROOT" && PATH="$HOME/bin:$PATH" bash "$HERE/remote/impl-model.sh" tk-9)
eq "$m" "zai/glm-5.3" "6a assignee lane model wins"
# 6a2 (review round-1 P1): bd's DB follows the working directory, and lanes run from ~/journal - so the
# resolver must walk the candidate checkouts until one knows the bead, not give up on the first miss
cat > "$HOME/bin/bd" <<'S'
#!/usr/bin/env bash
# knows the bead ONLY under -C $HOME/proj (simulates the project checkout owning the DB)
if [ "$1" = "-C" ] && [ "$2" = "$BD_PROJ_DIR" ]; then echo "t"; echo "Assignee: test-vm-imp-x · Type: bug"; exit 0; fi
exit 1
S
chmod +x "$HOME/bin/bd"
BD_PROJ_DIR="$HOME/proj" mkdir -p "$HOME/proj"
m=$(cd "$ROOT" && BD_PROJ_DIR="$HOME/proj" PATH="$HOME/bin:$PATH" FLEET_REPO_DIR="$HOME/proj" bash "$HERE/remote/impl-model.sh" tk-9)
eq "$m" "zai/glm-5.3" "6a2 assignee resolved via a -C candidate when the caller's directory does not know the bead"
cat > "$HOME/bin-bd" <<'S2'
#!/usr/bin/env bash
exit 1
S2
chmod +x "$HOME/bin-bd"
rm -f "$HOME/.fleet/lanes/imp-x.model"
m=$(PATH="$HOME/bin:$PATH" bash "$HERE/remote/impl-model.sh" tk-9)
eq "$m" "deepseek/deepseek-flash" "6b spawner lane model is the fallback"
m=$(PATH="$HOME/bin:$PATH" bash "$HERE/remote/impl-model.sh" "")
eq "$m" "deepseek/deepseek-flash" "6c empty bead -> spawner fallback (no assignee to consult)"
rm -f "$HOME/.fleet/lanes/coord-lane.model"
m=$(PATH="$HOME/bin:$PATH" bash "$HERE/remote/impl-model.sh" tk-9)
eq "$m" "" "6d nothing determinable -> empty (caller proceeds unguarded)"

if [ "$FAIL" -gt 0 ]; then
  echo "Failed tests: $FAIL"
fi
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

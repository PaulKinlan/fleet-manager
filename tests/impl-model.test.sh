#!/usr/bin/env bash
# tests/impl-model.test.sh — remote/impl-model.sh, the CROSS-FAMILY GUARD's owner resolver (fleet-idjsf).
#
# What it is for: a reviewer lane must not run the implementer's own model family (fleet-ccfq). This resolver
# answers "whose work is this bead, and what model does that lane run?", and the spawn path excludes that
# family. Two failure modes are covered here, both measured on 2026-10-15:
#
#   * it read `<lane>.model` - a MUTABLE POINTER (the model run-lane ASKED for, rewritten on failover,
#     absent on a rotation spawn). A reviewer lane that ran on openai-codex/gpt-6-sol was resolved as
#     deepseek/deepseek-flash, the implementer's own family, and a valid cross-family review was thrown away
#     (fleet-nwjy). The resolver now uses the same run records `lanes.sh list` reports.
#   * an owner it could NOT resolve produced no model AND no reason, which is indistinguishable from a
#     guarded spawn whose conf simply has no IMPL_MODEL - so a same-family review looked qualified until the
#     reviewer volunteered its own family (fleet-idjsf). It now names the step that failed, and does not
#     quietly fall back to the SPAWNER's family when the owner is known.
#
# Self-contained: a fixture HOME plus a stub `bd` driven by a table; no network, no lanes, no models.
#   bash tests/impl-model.test.sh
# Before/after evidence against another revision:
#   git show <old-sha>:remote/impl-model.sh > /tmp/old-impl && IMPL_OVERRIDE=/tmp/old-impl bash tests/impl-model.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
IM="${IMPL_OVERRIDE:-$HERE/remote/impl-model.sh}"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
eq()   { [ "$1" = "$2" ] && ok "$3" || bad "$3" "got [$1] want [$2]"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"; LD="$HOME/.fleet/lanes"; mkdir -p "$LD" "$HOME/bin" "$HOME/repo"
export FLEET_VM=test-vm

# A stub bd answering from $ROOT/beads.tsv: "<dir>|<bead>|<assignee or ->". A bead absent from the table is
# "not found" (exit 1), which is what a checkout that cannot see the bead must look like.
cat > "$HOME/bin/bd" <<'S'
#!/usr/bin/env bash
dir="$PWD"; bead=""
while [ $# -gt 0 ]; do case "$1" in -C) dir=$2; shift 2;; *) bead=$1; shift;; esac; done
while IFS='|' read -r d b who; do
  [ "$d" = "$dir" ] || continue
  [ "$b" = "$bead" ] || continue
  echo "Issue $bead"
  [ "$who" != "-" ] && echo "Assignee: $who"
  exit 0
done < "$HOME/../beads.tsv"
exit 1
S
chmod +x "$HOME/bin/bd"
export PATH="$HOME/bin:/usr/bin:/bin"
cd "$HOME/repo"

explain() { # explain <bead> [extra env assignments...]
  local b=$1; shift
  env FLEET_LANE= "$@" bash "$IM" --explain "$b" 2>/dev/null
}
field() { sed -n "s/^$2=//p" <<<"$1" | head -1; }

# The table: owner-a is a lane this VM owns; other-vm-lane is an assignee from another VM (so the lane name is
# not an owner we can read); unassigned names no assignee at all.
printf '%s\n' \
  "$HOME/repo|tk-owner|test-vm-owner-a" \
  "$HOME/repo|tk-global|other-vm-someone" \
  "$HOME/repo|tk-none|-" > "$ROOT/beads.tsv"
export FLEET_REPO_DIR="$HOME/repo"

echo "1. the owner's model comes from the lane's own RUN RECORDS, not from the pointer (fleet-nwjy)"
mkdir -p "$LD"
cat > "$LD/owner-a.state.json" <<'J'
{"lane":"owner-a","model":"openai-codex/gpt-6-sol"}
J
echo "deepseek/deepseek-flash" > "$LD/owner-a.model"
out=$(explain tk-owner)
eq "$(field "$out" model)" "openai-codex/gpt-6-sol" "1a state.json (the runtime's own view) wins over the pointer"
eq "$(field "$out" source)" "owner" "1b and the step is named"
eq "$(field "$out" reason)" "" "1c a resolved owner needs no reason"
rm -f "$LD/owner-a.state.json"
printf '%s\n' "2026-10-15T08:22:30Z start owner-a sid=abc model=zai/glm-5.3 (headless rpc)" > "$LD/owner-a.log"
out=$(explain tk-owner)
eq "$(field "$out" model)" "zai/glm-5.3" "1d the lane's own start line is the next authority"
echo "deepseek/deepseek-flash" > "$LD/owner-a.model"
out=$(explain tk-owner)
eq "$(field "$out" model)" "zai/glm-5.3" "1e ...and it still beats the pointer when the two disagree"
hasnt "$out" "deepseek" "1f the pointer's family is not what the guard is handed (the measured bug)"
eq "$(field "$out" source)" "owner" "1g source is owner, not pointer"

echo "2. pointer-only: the weakest owner record is used, and SAID to be UNVERIFIED (fleet-zkcc9)"
rm -f "$LD/owner-a.log"
out=$(explain tk-owner)
eq "$(field "$out" model)" "deepseek/deepseek-flash" "2a a lane with only a pointer still resolves"
eq "$(field "$out" source)" "owner-pointer" "2b ...as the pointer, which the caller can weigh"
# The reviewer's finding: a pointer is the MUTABLE value the wrong-family bug came from, so a spawn that used
# it must not look verified. The reason is what makes lanes.sh mark it unguarded (and record it).
has "$(field "$out" reason)" "owner-pointer-only" "2c a pointer-only owner carries a reason, not an empty one"
has "$(field "$out" reason)" "mutable pointer" "2d ...that says the family is a guess"
eq "$(env FLEET_LANE= bash "$IM" tk-owner 2>/dev/null)" "deepseek/deepseek-flash" "2e the plain form still answers with the model (the exclusion is applied, only its currency is caveated)"

echo "3. the owner is known but this VM has NO record of its model: refuse the fall-through (fleet-idjsf)"
rm -f "$LD/owner-a.model"
# the SPAWNER has a model - the old resolver returned it, which guards the spawner's family and calls it a guard
echo "zai/glm-5.3" > "$LD/spawner-lane.model"
out=$(FLEET_LANE=spawner-lane bash "$IM" --explain tk-owner 2>/dev/null)
eq "$(field "$out" model)" "" "3a no model is produced when the owner's is unknown"
eq "$(field "$out" source)" "none" "3b nothing is claimed as the source"
has "$(field "$out" reason)" "owner-not-local" "3c the reason names the step that failed"
has "$(field "$out" reason)" "test-vm-owner-a" "3d ...and the owner it could not read"
hasnt "$out" "zai/glm-5.3" "3e the SPAWNER's model is not substituted for the owner's"

echo "4. an assignee on another VM is the same failure, not a fall-through"
out=$(FLEET_LANE=spawner-lane bash "$IM" --explain tk-global 2>/dev/null)
eq "$(field "$out" model)" "" "4a another VM's lane yields no model"
has "$(field "$out" reason)" "owner-not-local" "4b and says so"
hasnt "$out" "zai/glm-5.3" "4c and does not borrow the spawner's"

echo "5. no owner named at all: the spawner's model IS the fallback, and the reason says which"
out=$(FLEET_LANE=spawner-lane bash "$IM" --explain tk-none 2>/dev/null)
eq "$(field "$out" model)" "zai/glm-5.3" "5a an unassigned bead falls back to the spawner"
eq "$(field "$out" source)" "spawner" "5b and says the source is the spawner"
has "$(field "$out" reason)" "bead-unassigned" "5c with the reason recorded, so the guard's weakness is legible"
out=$(FLEET_LANE=spawner-lane bash "$IM" --explain tk-not-in-any-db 2>/dev/null)
has "$(field "$out" reason)" "bead-not-visible" "5d a bead no checkout can show is a DIFFERENT reason (fleet-idjsf (d))"

echo "6. shape: the plain form is unchanged (one line, the model, or nothing) so existing callers keep working"
out=$(env FLEET_LANE= bash "$IM" tk-owner 2>/dev/null)
eq "$(wc -l <<<"$out")" "1" "6a the plain answer is a single line"
eq "$out" "" "6b and empty when nothing resolves (an empty answer stays a valid answer)"
echo "openai-codex/gpt-6-sol" > "$LD/owner-a.model"
eq "$(env FLEET_LANE= bash "$IM" tk-owner 2>/dev/null)" "openai-codex/gpt-6-sol" "6c and the model alone when it does"

echo "7. the PLAIN form (what lanes.sh spawn called before this change) behaves differently too, not just the new interface"
# Without these, a before/after run could only fail on 'the old script does not know --explain', which is an
# interface difference rather than the behaviour the bead is about.
cat > "$LD/owner-a.state.json" <<'J'
{"lane":"owner-a","model":"muse-msp/muse-wonder-full-1.0"}
J
eq "$(env FLEET_LANE= bash "$IM" tk-owner 2>/dev/null)" "muse-msp/muse-wonder-full-1.0" "7a the plain form returns the lane's run record, not its pointer (the measured bug)"
rm -f "$LD/owner-a.state.json"
eq "$(env FLEET_LANE=spawner-lane bash "$IM" tk-global 2>/dev/null)" "" "7b nothing is returned when the owner is on another VM - not the spawner's family"
eq "$(env FLEET_LANE=spawner-lane bash "$IM" tk-none 2>/dev/null)" "zai/glm-5.3" "7c ...while a bead with no owner still falls back to the spawner"

echo
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

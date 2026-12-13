#!/usr/bin/env bash
# fleet-4vve: a read-only lane may only READ and ANNOTATE - it may not destroy a bead (the bin/bd guard).
#
# NO TEST HERE CAN TOUCH A REAL BEAD. The only bd that exists in this run is a recorder inside a
# fixture HOME, so if the guard fails, the damage is confined to a directory that is deleted at exit -
# the same discipline the reaper test uses for the shared inbox port (fleet-gp8e).
#
# EVERY REFUSAL BELOW WAS FIRST A MEASURED BYPASS. Round 1 of cross-family review defeated the original
# deny-list five ways, and each one is now a named case in section 9 rather than a paragraph in a report.
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
BD="$HERE/bin/bd"
PASS=0 FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
chk() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$3', got '$2')"; fi; }

ROOT="$(mktemp -d)"; trap 'rm -rf "$ROOT"' EXIT
FHOME="$ROOT/home"; mkdir -p "$FHOME/.local/bin" "$FHOME/.fleet"
LOG="$ROOT/calls.log"; : > "$LOG"

cat > "$FHOME/.local/bin/bd" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BD_LOG"
[ "${1:-}" = show ] || exit 0
case "${2:-}" in
  foreign)    printf '[{"created_by":"sotw-astra","assignee":"sotw-astra"}]\n' ;;
  sibling)    printf '[{"created_by":"fleet-manager-merger","assignee":""}]\n' ;;
  owned)      printf '[{"created_by":"fleet-manager-imp-mainfix","assignee":""}]\n' ;;
  *)          exit 1 ;;   # missing or unreadable: the old fail-open risk
esac
FAKE
chmod +x "$FHOME/.local/bin/bd"

# bdrun <role> <vm> [--locked] <bd args...>
bdrun() {
  local role="$1" vm="$2"; shift 2
  local envs=("HOME=$FHOME" "PATH=$PATH" "BD_LOG=$LOG" "FLEET_ROLE=$role" "FLEET_VM=$vm")
  if [ "${1:-}" = "--locked" ]; then envs+=("FLEET_BD_LOCKED=1"); shift; fi
  env -i "${envs[@]}" bash "$BD" "$@"
}
attempted() { grep -Fq -- "$1" "$LOG"; }

echo "1. a reviewer cannot destroy a bead it does not own"
out="$(bdrun reviewer fleet-manager close foreign 2>&1)"; rc=$?
chk "1a closing a foreign bead is refused (exit 2)" "$rc" "2"
case "$out" in *sotw-astra*) ok "1b and the refusal names the owner" ;; *) bad "1b owner not named: $out" ;; esac
case "$out" in *"bd reopen foreign"*) ok "1c and names the owner's one-line remedy" ;; *) bad "1c remedy not named: $out" ;; esac
! attempted "close foreign" && ok "1d and the real bd was NEVER reached" || bad "1d the close was executed anyway"

echo "2. the whole destructive family, not just 'close'"
out="$(bdrun reviewer fleet-manager update foreign --status closed 2>&1)"; rc=$?
chk "2a 'update --status closed' is refused" "$rc" "2"
out="$(bdrun reviewer fleet-manager update foreign --status=closed 2>&1)"; rc=$?
chk "2b the --status=closed spelling is refused as well" "$rc" "2"
out="$(bdrun reviewer fleet-manager delete foreign 2>&1)"; rc=$?
chk "2c delete is refused" "$rc" "2"
! attempted "update foreign --status closed" && ok "2d and none of them reached the real bd" || bad "2d one was executed anyway"

echo "3. the reviewer's real work still works (the role depends on it)"
for c in "create -t bug -p 2 -l review-finding" "comment foreign --stdin" "label foreign --add reviewed" "dep add foreign other" "show foreign --json" "list" "comments foreign"; do
  # shellcheck disable=SC2086
  bdrun reviewer fleet-manager $c <<< "review note" >/dev/null 2>&1; rc=$?
# ^ fleet-3h7ip: row 3 tests the READONLY VOCABULARY (may a reviewer call this at all), not the
# body, but it used to invoke `comment foreign --stdin` with whatever stdin the harness had - under
# the gate that is empty, and the empty-body refusal fires first, so the row saw rc=2 where it
# expects 0. bdrun clears the ENVIRONMENT, not stdin, so a body supplied here reaches the shim.
# The refusal is NOT narrowed to suit this row: refusing an empty body is the specified behaviour.
  chk "3 the reviewer may still run: bd $c" "$rc" "0"
done
attempted "create -t bug -p 2 -l review-finding" && ok "3b and those calls reached the real bd" || bad "3b additive call did not reach bd"
# fleet-3h7ip positive control: the new empty-comment check runs before the readonly guard.
# A destructive update WITH a real body still reaches guard_readonly_destruction and refuses
# for its own reason, not because the body was empty. The stub must never receive the update.
out="$(bdrun reviewer fleet-manager update foreign --comment 'review note' --status closed <<< 'review note' 2>&1)"; rc=$?
chk "3c non-empty body does not bypass readonly destructive refusal" "$rc" "2"
case "$out" in *"REFUSED (fleet-4vve)"*) ok "3d readonly guard names its own refusal" ;; *) bad "3d expected readonly refusal, got: $out" ;; esac
! attempted "update foreign --comment review note --status closed" && ok "3e destructive update never reached real bd" || bad "3e destructive update executed"

echo "4. scope: a reviewer may not close ANY bead, including its own VM's sibling"
# Widened after round 1, on the reviewer's own finding: a reviewer has no legitimate close at all, so the
# ownership read is gone and this refusal is unconditional. That is also what makes fail-closed structural.
bdrun reviewer fleet-manager close sibling >/dev/null 2>&1; rc=$?
chk "4a closing a same-VM sibling bead is refused too" "$rc" "2"
bdrun reviewer fleet-manager close owned >/dev/null 2>&1; rc=$?
chk "4b and so is closing a bead of its own" "$rc" "2"
! attempted "close sibling" && ok "4c and neither reached the real bd" || bad "4c a close was executed"

echo "5. a non-reviewer role is untouched by this guard"
for role in implementer merger coord architect; do
  bdrun "$role" fleet-manager close foreign >/dev/null 2>&1; rc=$?
  chk "5 $role may still close (the guard is reviewer-only)" "$rc" "0"
done

echo "6. FAIL CLOSED is now structural: the refusal cannot depend on a read"
# The old version refused only a FOREIGN bead, so an unreadable one had to be judged - and failing open
# there meant a close could slip through under a locked DB. The refusal no longer reads at all.
out="$(bdrun reviewer fleet-manager close no-such-bead 2>&1)"; rc=$?
chk "6a an unreadable/absent bead is refused like any other" "$rc" "2"
! attempted "close no-such-bead" && ok "6b and the real bd was never reached" || bad "6b it was executed anyway"

echo "7. the FLEET_BD_LOCKED escape is a third path and is covered too"
bdrun reviewer fleet-manager --locked close foreign >/dev/null 2>&1; rc=$?
chk "7a the nesting escape cannot skip the refusal" "$rc" "2"
bdrun reviewer fleet-manager --locked update foreign --status closed >/dev/null 2>&1; rc=$?
chk "7b including the update path on the escape" "$rc" "2"
bdrun reviewer fleet-manager --locked create -t bug -p 2 >/dev/null 2>&1; rc=$?
chk "7c and the escape path still allows the reviewer's real work" "$rc" "0"
bdrun implementer fleet-manager --locked close foreign >/dev/null 2>&1; rc=$?
chk "7d and still leaves other roles alone" "$rc" "0"

echo "9. the five measured bypasses from round 1 are all refused"
# Each line here was a demonstrated escape against the deny-list version.
SNAP=$(wc -l < "$LOG")
out="$(bdrun reviewer fleet-manager update sibling foreign --status closed 2>&1)"; rc=$?
chk "9a [round 1 #1] a SECOND id on 'update' no longer walks past the guard" "$rc" "2"
out="$(bdrun reviewer fleet-manager --no-color close foreign 2>&1)"; rc=$?
chk "9b [round 1 #2] a leading global flag no longer moves the subcommand out of argv[1]" "$rc" "2"
out="$(bdrun reviewer fleet-manager done foreign 2>&1)"; rc=$?
chk "9c [round 1 #3] the 'done' alias of close is refused" "$rc" "2"
out="$(bdrun reviewer fleet-manager delete --from-file=list.txt --force 2>&1)"; rc=$?
chk "9d [round 1 #4] delete --from-file (ids in a file, not argv) is refused" "$rc" "2"
out="$(printf 'close foreign\n' | bdrun reviewer fleet-manager batch 2>&1)"; rc=$?
chk "9e [round 1 #5] 'bd batch' (closures piped on stdin) is refused" "$rc" "2"
for c in "close foreign" "done foreign" "delete --from-file=list.txt" "batch" "close"; do
  grep -Fq -- "$c" <<<"$(tail -n +"$((SNAP + 1))" "$LOG" 2>/dev/null)" && bad "9f a refused call reached the real bd: $c"
done
# Only lines written SINCE the snapshot count - earlier sections legitimately log "close foreign" via the
# implementer and mutant cases - and the guard's OWN ownership read (`show <id> --json`, used only to make the
# refusal message useful) is allowed through, because refusing the refusal's own read would be a false alarm.
NEWLINES=$(tail -n +"$((SNAP + 1))" "$LOG" 2>/dev/null | grep -v -E '^show .* --json$' || true)
if [ -z "$NEWLINES" ]; then
  ok "9f none of the bypasses reached the real bd (only the guard's own ownership read did)"
else
  bad "9f a refused call reached the real bd: $(printf '%s' "$NEWLINES" | tr '\n' ';')"
fi
out="$(bdrun reviewer fleet-manager close 2>&1)"; rc=$?
chk "9g [round 1 #6] a no-id close (the last-touched fallback) is refused" "$rc" "2"

echo "11. round 2 findings: the attached short value and the dolt namespace"
# Round 2 of review found both of these statically (it had no shell), and both are confirmed against the
# repo's own documentation: `bd update --help` lists `-s, --status string`, and roles/lessons.md:344 says
# `bd dolt remote remove origin` "is for the throwaway dir ONLY. In a live repo it strips sync.remote: harmful".
SNAP=$(wc -l < "$LOG")
out="$(bdrun reviewer fleet-manager update foreign -sclosed 2>&1)"; rc=$?
chk "11a [round 2 #1] the ATTACHED short value -sclosed is refused" "$rc" "2"
out="$(bdrun reviewer fleet-manager update foreign -s=closed 2>&1)"; rc=$?
chk "11b and -s=closed is still refused" "$rc" "2"
out="$(bdrun reviewer fleet-manager update foreign --status closed --force 2>&1)"; rc=$?
chk "11c and the --force override does not unlock it" "$rc" "2"
out="$(bdrun reviewer fleet-manager dolt remote remove origin 2>&1)"; rc=$?
chk "11d [round 2 #2] 'dolt remote remove origin' is refused (it strips sync.remote fleet-wide)" "$rc" "2"
out="$(bdrun reviewer fleet-manager dolt remote add --allow-git-origin origin x 2>&1)"; rc=$?
chk "11e and so is re-adding a remote" "$rc" "2"
out="$(bdrun reviewer fleet-manager dolt remote reset-data origin 2>&1)"; rc=$?
chk "11f and the history-squash data-plane path" "$rc" "2"
bdrun reviewer fleet-manager dolt push >/dev/null 2>&1; rc=$?
chk "11g but the reviewer CAN still publish its findings (bd dolt push)" "$rc" "0"
bdrun reviewer fleet-manager dolt remote list >/dev/null 2>&1; rc=$?
chk "11h and can still read the remotes" "$rc" "0"
for c in "update foreign -sclosed" "dolt remote remove origin"; do
  grep -Fq -- "$c" <<<"$(tail -n +"$((SNAP + 1))" "$LOG" 2>/dev/null)" && bad "11i a refused call reached the real bd: $c"
done
NEWLINES=$(tail -n +"$((SNAP + 1))" "$LOG" 2>/dev/null | grep -v -E '^show .* --json$|^dolt (push|remote list)$' || true)
if [ -z "$NEWLINES" ]; then ok "11i nothing refused reached the real bd"; else bad "11i refused call reached bd: $(printf '%s' "$NEWLINES" | tr '\n' ';')"; fi

# coordinator-only machinery is refused by default rather than allowed by omission
for c in "gate list" "sync" "heartbeat"; do
  # shellcheck disable=SC2086
  bdrun reviewer fleet-manager $c >/dev/null 2>&1; rc=$?
  chk "11j a reviewer is refused the coordinator machinery: bd $c" "$rc" "2"
done

echo "12. round 3 findings: leading global flags, and ANY --status on update"
# Round 3 executed this first one against the previous guard: `bd --actor show close foreign` consumed `show`
# as the actor value, the guard saw an allowed subcommand and returned 0, and cobra ran `close` on a foreign
# bead. The second is `bd update <closed-bead> --status open`, which REOPENS a bead.
SNAP=$(wc -l < "$LOG")
for c in "--actor show close foreign" "--actor show delete foreign --force" "--actor show update foreign --status closed" "--actor show dolt remote remove origin"; do
  # shellcheck disable=SC2086
  bdrun reviewer fleet-manager $c >/dev/null 2>&1; rc=$?
  chk "12a [round 3 #1] refused: bd $c" "$rc" "2"
done
bdrun reviewer fleet-manager update foreign --status open >/dev/null 2>&1; rc=$?
chk "12b [round 3 #2] reopening via --status open is refused too" "$rc" "2"
bdrun reviewer fleet-manager update foreign -sopen >/dev/null 2>&1; rc=$?
chk "12c and the attached form -sopen" "$rc" "2"
bdrun reviewer fleet-manager update foreign --add-label reviewed >/dev/null 2>&1; rc=$?
chk "12d but the reviewer's real annotation still works (update --add-label)" "$rc" "0"
bdrun reviewer fleet-manager --help >/dev/null 2>&1; rc=$?
chk "12e flags with no subcommand still print usage (bd --help)" "$rc" "0"
NEWLINES=$(tail -n +"$((SNAP + 1))" "$LOG" 2>/dev/null | grep -v -E '^show .* --json$|^update foreign --add-label reviewed$|^--help$' || true)
if [ -z "$NEWLINES" ]; then ok "12f no refused call reached the real bd"; else bad "12f refused call reached bd: $(printf '%s' "$NEWLINES" | tr '\n' ';')"; fi

echo "13. round 4 finding: an EMPTY first argument hides the subcommand"
# Round 4 executed this against the previous guard: `bd "" close foreign` assigned an empty sub, the guard
# returned 0, cobra SKIPPED the empty word and ran `close`. Measured against the real CLI: `bd "" sync` ran the
# coordinator machinery and `bd "" compact` ran. Cobra is lenient about the empty word; the guard was not.
SNAP=$(wc -l < "$LOG")
for c in "close foreign" "delete foreign --force" "update foreign --status closed" "sync" "gc" "compact --dry-run"; do
  # shellcheck disable=SC2086
  bdrun reviewer fleet-manager "" $c >/dev/null 2>&1; rc=$?
  chk "13a [round 4] refused: bd \"\" $c" "$rc" "2"
done
bdrun reviewer fleet-manager "" show foreign --json >/dev/null 2>&1; rc=$?
chk "13b and even an empty-prefixed READ is refused rather than resolved ambiguously" "$rc" "2"
out="$(bdrun reviewer fleet-manager "" close foreign 2>&1)"; rc=$?
chk "13c the refusal still exits 2 with a message" "$rc" "2"
case "$out" in *REFUSED*) ok "13d and it says REFUSED rather than silently doing nothing" ;; *) bad "13d unclear refusal: $out" ;; esac
NEWLINES=$(tail -n +"$((SNAP + 1))" "$LOG" 2>/dev/null | grep -v -E '^show .* --json$' || true)
if [ -z "$NEWLINES" ]; then ok "13e nothing from an empty-first-argument call reached the real bd"; else bad "13e reached bd: $(printf '%s' "$NEWLINES" | tr '\n' ';')"; fi

echo "14. round 5 findings: combined short flags, and a flag between dolt and its operation"
# Both were executed against the previous guard: `-qsclosed` CLOSED a bead (the scanner matched only tokens
# starting with -s, and in a combined flag the s never starts the token), and `dolt --actor push remote remove
# origin` let the flag VALUE `push` be read as the operation while cobra ran `remote remove origin`.
SNAP=$(wc -l < "$LOG")
for c in "update foreign -qsclosed" "update foreign -qs closed" "update foreign -qsopen" "update foreign -qvsclosed" "update foreign -vsclosed" "update foreign --status=open"; do
  # shellcheck disable=SC2086
  bdrun reviewer fleet-manager $c >/dev/null 2>&1; rc=$?
  chk "14a [round 5 #1] refused: bd $c" "$rc" "2"
done
for c in "update foreign --add-label reviewed" "update foreign --remove-label reviewed" "update foreign --assignee someone" "update foreign -a someone"; do
  # shellcheck disable=SC2086
  bdrun reviewer fleet-manager $c >/dev/null 2>&1; rc=$?
  chk "14b but annotation still works: bd $c" "$rc" "0"
done
for c in "dolt --actor push remote remove origin" "dolt --actor push clean-databases --help" "dolt --db x reset-data origin"; do
  # shellcheck disable=SC2086
  bdrun reviewer fleet-manager $c >/dev/null 2>&1; rc=$?
  chk "14c [round 5 #2] refused: bd $c" "$rc" "2"
done
bdrun reviewer fleet-manager dolt push >/dev/null 2>&1; rc=$?
chk "14d and publishing still works (bd dolt push)" "$rc" "0"
bdrun reviewer fleet-manager dolt remote list >/dev/null 2>&1; rc=$?
chk "14e and reading the remotes still works" "$rc" "0"
NEWLINES=$(tail -n +"$((SNAP + 1))" "$LOG" 2>/dev/null | grep -v -E '^show .* --json$|^update foreign (--add-label|--remove-label|--assignee) |^update foreign -a |^dolt (push|remote list)$' || true)
if [ -z "$NEWLINES" ]; then ok "14f nothing refused reached the real bd"; else bad "14f reached bd: $(printf '%s' "$NEWLINES" | tr '\n' ';')"; fi

echo "10. teeth: the assertions fail if the guard is not called"
MUT="$ROOT/bd-mutant"; sed '/^guard_readonly_destruction "\$@"/d' "$BD" > "$MUT"; chmod +x "$MUT"
env -i "HOME=$FHOME" "PATH=$PATH" "BD_LOG=$LOG" "FLEET_ROLE=reviewer" "FLEET_VM=fleet-manager" bash "$MUT" close foreign >/dev/null 2>&1; rc=$?
chk "10a with the guard removed, the foreign close SUCCEEDS (so the tests above have teeth)" "$rc" "0"
env -i "HOME=$FHOME" "PATH=$PATH" "BD_LOG=$LOG" "FLEET_ROLE=reviewer" "FLEET_VM=fleet-manager" bash "$MUT" done foreign >/dev/null 2>&1; rc=$?
chk "10b and the deny-list bypasses would have succeeded too" "$rc" "0"

echo
printf 'bd guard: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

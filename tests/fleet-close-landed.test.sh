#!/usr/bin/env bash
# tests/fleet-close-landed.test.sh - regression tests for bin/fleet-close-landed.
#
# Self-contained: a throwaway git repo, a fake HOME and a stub `bd`. No network, no beads DB, no real repo.
# Run it directly:  bash tests/fleet-close-landed.test.sh
#
# The point of the sweep is that it closes ONLY on verifiable evidence (the merger's `MERGED <sha>` record,
# and that sha an ancestor of the default branch). Every fixture below is a way that rule could be got wrong:
# closing on a bare label (1f), closing an unlanded sha (1d), closing an epic with open children (1e), or
# closing something under --dry-run (1g). A false close destroys the record, so the conservative cases matter
# more than the happy path.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
CL="${CL_OVERRIDE:-$HERE/bin/fleet-close-landed}"
PASS=0; FAIL=0; FAILED_TESTS=()
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }
eq()   { [ "$1" = "$2" ] && ok "$3" || bad "$3" "got [$1] want [$2]"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"; export FIX="$ROOT/fix"
mkdir -p "$HOME/.fleet" "$HOME/bin" "$ROOT/repo" "$FIX"

# --- a real (small) git repo with a landed sha and an unlanded sha -----------------
repo="$ROOT/repo"; git -C "$repo" init -q -b main
landed=$(cd "$repo" && echo x > f && git add f && git -c user.email=t@t -c user.name=t commit -qm landed && git rev-parse HEAD)
git -C "$repo" checkout -q -b side; (cd "$repo" && echo y >> f && git add f && git -c user.email=t@t -c user.name=t commit -qm side && git rev-parse HEAD > "$FIX/unlanded")
unlanded=$(cat "$FIX/unlanded")
git -C "$repo" checkout -q main
git -C "$repo" update-ref refs/remotes/origin/main "$landed"

# --- stub bd ---------------------------------------------------------------------
cat > "$HOME/bin/bd" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  list) cat "$FIX/list.json" ;;
  show) id="${2:-}"; cat "$FIX/show-$id.json" 2>/dev/null || echo '[]' ;;
  comments)
    id="${2:-}"; cat "$FIX/comments-$id.json" 2>/dev/null || echo '[]' ;;
  close)
    echo "bd $*" >> "$FIX/closes.log";  echo "closed ${2:-}" ;;
  *) echo '[]' ;;
esac
STUB
chmod +x "$HOME/bin/bd"
export PATH="$HOME/bin:$PATH"

# Fixtures: a=landed+record -> close; b=labelled merged, no record -> skip;
#           d=record not an ancestor -> skip; e=epic -> skip; f=no label at all
cat > "$FIX/list.json" <<JSON
[{"id":"fleet-a","status":"open"},
 {"id":"fleet-b","status":"open"},
 {"id":"fleet-d","status":"open"},
 {"id":"fleet-e","status":"open"},
 {"id":"fleet-f","status":"closed"}]
JSON
for id in a b d e f; do echo "[{\"id\":\"fleet-$id\",\"status\":\"open\",\"issue_type\":\"task\"}]" > "$FIX/show-fleet-$id.json"; done
echo "[{\"id\":\"fleet-e\",\"status\":\"open\",\"issue_type\":\"epic\"}]" > "$FIX/show-fleet-e.json"
echo "[]" > "$FIX/comments-fleet-b.json"
printf '[{"text":"MERGED %s - did a thing"}]' "$landed"   > "$FIX/comments-fleet-a.json"
printf '[{"text":"MERGED %s - did a thing"}]' "$unlanded" > "$FIX/comments-fleet-d.json"
printf '[{"text":"MERGED %s - epic child work"}]' "$landed" > "$FIX/comments-fleet-e.json"

run() { bash "$CL" "$@" 2>&1; }

# --- 1 ---------------------------------------------------------------------------
echo '1. the sweep'
out=$(run --repo "$repo")
has "$out" "CLOSED fleet-a"                            '1a closes a bead whose MERGED sha is on the default branch'
hasnt "$out" "CLOSED fleet-b"                          '1b will not close on a bare `merged` label with no record'
has "$out" "no 'MERGED <sha>' record"                 '1c says why fleet-b was skipped'
hasnt "$out" "CLOSED fleet-d"                          '1d will not close when the recorded sha is not an ancestor'
has "$out" "not an ancestor"                           '1e says why fleet-d was skipped'
hasnt "$out" "CLOSED fleet-e"                          '1f will not close an epic'
hasnt "$out" "fleet-f"                                 '1g ignores beads that are already closed'
grep -qF "bd close fleet-a --force" "$FIX/closes.log" && ok '1h closes with --force (a lane may hold the bead)' || bad '1h closes with --force' "$(cat "$FIX/closes.log" 2>/dev/null)"
grep -qF "$landed" "$FIX/closes.log" && ok '1i the close reason carries the landing sha' || bad '1i reason carries the sha'

# --- 2: dry run closes nothing ---------------------------------------------------
echo '2. --dry-run'
rm -f "$FIX/closes.log"
out=$(run --repo "$repo" --dry-run)
has "$out" "WOULD CLOSE fleet-a"            '2a dry-run reports the bead it would close'
[ ! -s "$FIX/closes.log" ] && ok '2b dry-run writes no close' || bad '2b dry-run must not close' "$(cat "$FIX/closes.log")"

# --- 3: nothing to do exits 0, quietly with --quiet ------------------------------
echo '3. no candidates'
echo '[]' > "$FIX/list.json"
run --repo "$repo" --quiet >/dev/null; eq "$?" 0 '3a exits 0 when there is nothing to close'
out=$(run --repo "$repo" --quiet); eq "$out" '' '3b --quiet prints nothing when there is nothing to close'

# --- 4: a bad repo fails loudly --------------------------------------------------
echo '4. bad arguments'
run --repo /nonexistent >/dev/null 2>&1; [ "$?" -ne 0 ] && ok '4a a missing repo exits non-zero' || bad '4a missing repo must fail'
out=$(run --frobnicate); has "$out" 'unknown argument' '4b an unknown flag is rejected'

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then printf 'failed: %s\n' "${FAILED_TESTS[*]}"; exit 1; fi
exit 0

#!/usr/bin/env bash
# tests/bd-shim.test.sh — guards for bin/bd's comment-dash handling (fleet-w9ot).
#
# THE DEFECT: 'bd comment <id> -' stores the literal string '-' as the whole comment body, exits 0
# and prints "Comment added" - a silent data-loss mode that discarded thirty substantive comments on
# six beads on 2026-10-11. bd DOES support stdin, via the documented --stdin flag; '-' is just not
# its marker. The shim (which every bd call on this VM reaches through) now rewrites a bare '-' under
# `comment` to --stdin when stdin is a pipe/file, and refuses it loudly when stdin is a terminal.
#
# Hermetic by construction: a stub $HOME/.local/bin/bd records argv and stdin, so no real bead is
# written and the suite is safe for gates and reviewers. The live-DB proof (read-backs with
# 'bd comments --json') lives on the bead as evidence, not here, so a gate re-run never writes.
#
#   bash tests/bd-shim.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
SHIM="${BD_SHIM_OVERRIDE:-$HERE/bin/bd}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
eq()   { [ "$1" = "$2" ] && ok "$3" || bad "$3" "got [$1] want [$2]"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
T="$ROOT/home"; mkdir -p "$T/.local/bin" "$T/.fleet"

# stub real bd: record argv (one arg per line, delimited) and drain stdin to a file
cat > "$T/.local/bin/bd" <<'STUB'
#!/usr/bin/env bash
{ printf 'ARG:%s\n' "$@"; printf 'END\n'; } >> "$BD_LOG"
cat > "$BD_STDIN_LOG" 2>/dev/null || true
echo "stub-bd: ok"
STUB
chmod +x "$T/.local/bin/bd"
export BD_LOG="$ROOT/argv.log" BD_STDIN_LOG="$ROOT/stdin.log"

shim() { HOME="$T" bash "$SHIM" "$@"; }

echo "1. the dash is REWRITTEN to --stdin when stdin is a pipe (never stored as a body)"
: > "$BD_LOG"; : > "$BD_STDIN_LOG"
printf 'hello w9ot body' | shim comment bd-test -
grep -qx -- "ARG:--stdin" "$BD_LOG" && ok "1a the stub received --stdin in place of the dash" || bad "1a no --stdin in argv" "$(tr '\n' ' ' < "$BD_LOG")"
if grep -qx -- "ARG:-" "$BD_LOG"; then bad "1b a bare dash still reached bd" "$(tr '\n' ' ' < "$BD_LOG")"; else ok "1b no bare dash reached the real bd"; fi
eq "$(cat "$BD_STDIN_LOG")" "hello w9ot body" "1c the piped body flows through the exec chain to stdin"
eq "$(grep -c '^ARG:' "$BD_LOG")" "3" "1d argv shape preserved (comment <id> --stdin)"

echo "2. the documented --stdin path is untouched by the guard"
: > "$BD_LOG"; : > "$BD_STDIN_LOG"
printf 'documented path body' > "$ROOT/file.txt"
shim comment bd-test --stdin < "$ROOT/file.txt"
grep -qx -- "ARG:--stdin" "$BD_LOG" && ok "2a --stdin passed through" || bad "2a --stdin missing" ""
if grep -qx -- "ARG:-" "$BD_LOG"; then bad "2b guard rewrote a dash that was not there" ""; else ok "2b no phantom rewrite"; fi
eq "$(cat "$BD_STDIN_LOG")" "documented path body" "2c stdin content intact"

echo "3. a plain argument body is stored exactly as given"
: > "$BD_LOG"; : > "$BD_STDIN_LOG"
shim comment bd-test "plain argument body with spaces"
if grep -qx -- "ARG:--stdin" "$BD_LOG"; then bad "3a a plain argument was rewritten" ""; else ok "3a no rewrite for plain arguments"; fi
eq "$(grep '^ARG:' "$BD_LOG" | sed -n 3p)" "ARG:plain argument body with spaces" "3b the exact text reached bd as one argument"

echo "4. a dash with a TERMINAL stdin is refused loudly, not stored"
OUT="$ROOT/tty.out"; script -qec "HOME='$T' BD_LOG='$BD_LOG' BD_STDIN_LOG='$BD_STDIN_LOG' bash '$SHIM' comment bd-test -" /dev/null > "$OUT" 2>&1
rc=$?
[ "$rc" -ne 0 ] && ok "4a tty-dash exits non-zero (rc=$rc)" || bad "4a tty-dash exited 0 - the silent path" ""
grep -q -- "--stdin" "$OUT" && ok "4b the refusal names --stdin" || bad "4b refusal does not name --stdin" "$(head -3 "$OUT")"
grep -q -- "--file" "$OUT" && ok "4c the refusal names --file" || bad "4c refusal does not name --file" ""
if [ -f "$BD_LOG" ] && grep -qx -- "ARG:-" "$BD_LOG"; then bad "4d the dash reached bd despite the refusal" ""; else ok "4d the real bd never ran (or never saw a dash)"; fi

echo "5. the lock still serialises, and the nesting escape still bypasses"
: > "$BD_LOG"
cp "$T/.local/bin/bd" "$ROOT/bd-backup"
export BD_LOCKLOG="$ROOT/lock.log"
cat > "$T/.local/bin/bd" <<'STUB3'
#!/usr/bin/env bash
[ "$1" = "slow" ] || { { printf 'ARG:%s\n' "$@"; printf 'END\n'; } >> "$BD_LOG"; exit 0; }
echo "start $2" >> "$BD_LOCKLOG"; sleep 0.4; echo "end $2" >> "$BD_LOCKLOG"
STUB3
chmod +x "$T/.local/bin/bd"
HOME="$T" bash "$SHIM" slow A &
HOME="$T" bash "$SHIM" slow B &
wait
L=$(cat "$BD_LOCKLOG")
[ "$L" = "$(printf 'start A\nend A\nstart B\nend B')" ] || [ "$L" = "$(printf 'start B\nend B\nstart A\nend A')" ] \
  && ok "5a two concurrent calls serialised (no interleaving)" || bad "5a lock interleaved" "$(echo "$L" | tr '\n' '|')"
: > "$BD_LOG"
FLEET_BD_LOCKED=1 HOME="$T" bash "$SHIM" comment bd-test --stdin <<< "bypass body"
grep -q '^ARG:comment' "$BD_LOG" && ok "5b FLEET_BD_LOCKED nesting escape still reaches bd" || bad "5b bypass path broken" ""

echo "6. an empty body is REFUSED rather than recorded as a success (fleet-3h7ip)"
: > "$BD_LOG"
cat > "$T/.local/bin/bd" <<'STUB4'
#!/usr/bin/env bash
{ printf 'ARG:%s\n' "$@"; printf 'END\n'; } >> "$BD_LOG"
exit 0
STUB4
chmod +x "$T/.local/bin/bd"
if HOME="$T" bash "$SHIM" comment bd-test --stdin </dev/null >/dev/null 2>"$ROOT/6a.err"; then bad "6a an EMPTY --stdin body was not refused (bd reported success for nothing)" "$(head -1 "$ROOT/6a.err")"; else ok "6a an empty --stdin body is refused with a non-zero exit"; fi
grep -q '^ARG:comment' "$BD_LOG" && bad "6b the empty body still REACHED the real bd" "$(tr '\n' '|' < "$BD_LOG")" || ok "6b the real bd never ran for the empty body"
: > "$BD_LOG"
if HOME="$T" bash "$SHIM" comment bd-test --stdin <<< '   ' >/dev/null 2>&1; then bad "6c a whitespace-only body was not refused" ""; else ok "6c a whitespace-only body is refused"; fi
grep -q '^ARG:comment' "$BD_LOG" && bad "6d the whitespace-only body still reached bd" "$(tr '\n' '|' < "$BD_LOG")" || ok "6d the real bd never ran for the whitespace-only body"
: > "$BD_LOG"
HOME="$T" bash "$SHIM" comment bd-test --stdin <<< "a substantive verdict body" >/dev/null 2>&1
grep -q '^ARG:comment' "$BD_LOG" && ok "6e a REAL body still reaches the real bd - the guard is not refusing everything" || bad "6e the guard blocked a real body" "$(tr '\n' '|' < "$BD_LOG")"
grep -q '^ARG:--stdin' "$BD_LOG" && ok "6f the argv still carries --stdin - the guard REFUSES, it does not rewrite the documented call" || bad "6f --stdin was dropped from the argv" "$(tr '\n' '|' < "$BD_LOG")"
: > "$BD_LOG"
HOME="$T" bash "$SHIM" comment bd-test --stdin <<< "   indented but substantive" >/dev/null 2>&1
grep -q '^ARG:comment' "$BD_LOG" && ok "6g leading whitespace WITH content is not refused - the refusal is whitespace-ONLY" || bad "6g the guard is too broad: it refused a body that has content" "$(tr '\n' '|' < "$BD_LOG")"

if [ "$FAIL" -gt 0 ]; then echo "Failed tests: $FAIL"; fi
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

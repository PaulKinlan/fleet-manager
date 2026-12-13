#!/usr/bin/env bash
# tests/lanes-send-stdin.test.sh — remote/lanes.sh "send" (fleet-f60xy)
#
# `lanes.sh send <lane> -` is the documented "text on stdin" form — the same convention bin/fleet-send
# implements at its line 17 (`text=$1; [ "$text" = "-" ] && text=$(cat)`). lanes.sh did not implement it:
# it interpolated the argument list directly, so the lane received a LITERAL "-" as its prompt, could do
# nothing with it, and the command still exited 0. A delegation that reports success and delivers nothing
# is worse than one that fails, so both halves are pinned here: "-" must carry stdin, and a message that
# carries nothing must fail loudly instead of claiming a send.
#
# The lane's control socket is a real one-shot UNIX listener, so what is asserted is what a lane would
# actually receive, not a string built in a variable.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LANES="$HERE/remote/lanes.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
T=$(mktemp -d); trap 'pkill -f "$T" 2>/dev/null; rm -rf "$T"' EXIT

LD="$T/home/.fleet/lanes"; mkdir -p "$LD"
# lanes.sh derives its lane directory from $HOME, and sources $HOME/fleet/fleet.conf, so the fixture owns HOME
# and the sender under test is pointed at it. The listener therefore binds the socket the sender really uses.
printf 'ROLE=implementer\n' > "$LD/imp.conf"
mkdir -p "$T/home/fleet" && printf 'FLEET_PROJECT=fleet\nFLEET_VM=test-vm\n' > "$T/home/fleet/fleet.conf"

SEND_RC=0; GOT=""
# send_with <script> <stdin|EMPTY> [args...] — run a sender against a fresh listener and capture exactly
# what arrived. stdin=EMPTY means no input is piped (an empty stdin, not a closed one).
send_with() {
  local script=$1 label=$2 stdin_text=$3; shift 3
  rm -f "$LD/imp.sock" "$T/$label.json"
  timeout -k 5 20 nc -lU "$LD/imp.sock" > "$T/$label.json" 2>/dev/null &
  local lp=$!
  for _ in $(seq 1 100); do [ -S "$LD/imp.sock" ] && break; sleep 0.02; done
  if [ "$stdin_text" = EMPTY ]; then
    HOME="$T/home" timeout -k 5 20 bash "$script" "$@" </dev/null >"$T/$label.out" 2>"$T/$label.err"; SEND_RC=$?
  else
    printf '%s' "$stdin_text" | HOME="$T/home" timeout -k 5 20 bash "$script" "$@" >"$T/$label.out" 2>"$T/$label.err"; SEND_RC=$?
  fi
  kill "$lp" 2>/dev/null; wait "$lp" 2>/dev/null
  GOT=$(cat "$T/$label.json" 2>/dev/null)
}

echo "1. the literal forms still work exactly as before"
send_with "$LANES" lit EMPTY send imp "hello lane"
[ "$SEND_RC" = 0 ] && ok "1a literal text sends and exits 0" || bad "1a literal text rc=$SEND_RC"
[ "$GOT" = '{"type":"prompt","message":"hello lane"}' ] && ok "1b the lane receives that exact prompt" || bad "1b lane got: $GOT"
send_with "$LANES" multi EMPTY send imp "hello" "lane"
[ "$(jq -r .message <<<"$GOT")" = "hello lane" ] && ok "1c several arguments still join with single spaces" \
  || bad "1c lane got: $GOT"

echo "2. '-' carries stdin, which is the convention bin/fleet-send already documents"
send_with "$LANES" stdin $'line one\nline two' send imp -
[ "$SEND_RC" = 0 ] && ok "2a the stdin form exits 0" || bad "2a rc=$SEND_RC"
[ "$(jq -r .message <<<"$GOT")" = $'line one\nline two' ] && ok "2b the lane receives the piped text" \
  || bad "2b lane got: $GOT"
[ "$(jq -r .message <<<"$GOT")" != "-" ] && ok "2c and specifically not a literal dash" || bad "2c a literal dash was delivered"
[ "$(jq -r .type <<<"$GOT")" = prompt ] && ok "2d the payload shape is unchanged" || bad "2d payload: $GOT"

echo "3. the control: the code as it was before this change delivers the dash (so 2b can discriminate)"
sed 's|.*text=\$(cat).*|    text="$*"|' "$LANES" > "$T/old-lanes.sh"
grep -qF 'text="$*"' "$T/old-lanes.sh" && ok "3a the mutant really is the old behaviour" \
  || bad "3a the mutant did not apply (the test would be vacuous): $(grep -n 'text=' "$T/old-lanes.sh" | head -2)"
send_with "$T/old-lanes.sh" old $'line one\nline two' send imp -
[ "$(jq -r .message <<<"$GOT")" = "-" ] && ok "3b the old code delivers '-' - the delegation is silently lost" \
  || bad "3b the old code delivered: $GOT"
[ "$SEND_RC" = 0 ] && ok "3c and it exits 0 anyway - the false success this bead is about" || bad "3c old rc=$SEND_RC"

echo "4. a message that carries nothing fails loudly instead of claiming a send"
send_with "$LANES" emptystdin "" send imp -
[ "$SEND_RC" != 0 ] && ok "4a empty stdin with '-' exits non-zero" || bad "4a rc=$SEND_RC - an empty send reported success"
[ -z "$GOT" ] && ok "4b and nothing was delivered to the lane" || bad "4b lane got: $GOT"
grep -qi 'empty message' "$T/emptystdin.err" && ok "4c and it says why (empty message)" || bad "4c stderr: $(cat "$T/emptystdin.err")"
send_with "$LANES" noargs EMPTY send imp
[ "$SEND_RC" != 0 ] && ok "4d a missing message also exits non-zero" || bad "4d rc=$SEND_RC - a message-less send reported success"
[ -z "$GOT" ] && ok "4e and delivers nothing" || bad "4e lane got: $GOT"

echo "5. it never hangs waiting for a message that was not asked for"
start=$(date +%s); send_with "$LANES" noreturn EMPTY send imp; elapsed=$(( $(date +%s) - start ))
[ "$elapsed" -lt 10 ] && ok "5a the message-less form returns immediately (${elapsed}s, no stdin read)" \
  || bad "5a it took ${elapsed}s - it waited on stdin"

printf 'lanes send stdin: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

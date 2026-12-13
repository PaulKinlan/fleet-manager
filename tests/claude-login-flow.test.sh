#!/usr/bin/env bash
# The Claude lease-renewal flow, tested against a STUB CLI (no network, no account): the state machine
# must publish the OAuth URL, accept a code, report a rejected code without hanging, and finish by
# reading the credential the CLI writes rather than by trusting its output.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
fails=0; checks=0
# The total is COUNTED, not declared. This suite printed "/6" while making seven checks on main, and my section
# made it "/11" while making twelve - a hand-maintained total drifts the moment a check is added, and a summary
# that under-reports its own coverage is the same class of dishonesty as a gate that reports a wait it did not
# measure (fleet-d2ny). Counting the calls cannot drift.
pass() { printf '  ok   %s\n' "$1"; checks=$((checks+1)); }
fail() { printf '  FAIL %s\n' "$1"; fails=$((fails+1)); checks=$((checks+1)); }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/state" "$TMP/home/.claude"
cp /tmp/stubbin/claude "$TMP/bin/claude" 2>/dev/null || {
  # self-contained fallback so the suite does not depend on a scratch path
  cat > "$TMP/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo "If the browser didn't open, visit: https://claude.com/cai/oauth/authorize?code=true&client_id=stub&state=abc"
printf 'Paste code here if prompted > '
read -r code
if [ "$code" = "good-code" ]; then
  mkdir -p "$HOME/.claude"
  python3 -c "import json,time;open('$HOME/.claude/.credentials.json','w').write(json.dumps({'claudeAiOauth':{'accessToken':'tok','refreshToken':'r','expiresAt':int((time.time()+3600)*1000)}}))"
  echo "Logged in."
else
  echo "Invalid code."; printf 'Paste code here if prompted > '; read -r c2
  if [ "$c2" = "good-code" ]; then mkdir -p "$HOME/.claude"; python3 -c "import json,time;open('$HOME/.claude/.credentials.json','w').write(json.dumps({'claudeAiOauth':{'accessToken':'tok','refreshToken':'r','expiresAt':int((time.time()+3600)*1000)}}))"; echo "Logged in."; else echo "Invalid code."; fi
fi
STUB
  chmod +x "$TMP/bin/claude"
}

state() { python3 -c "import json,sys;print(json.load(open('$TMP/state/state.json')).get('$1',''))" 2>/dev/null; }

PATH="$TMP/bin:$PATH" HOME="$TMP/home" python3 "$HERE/bin/claude-login-flow.py" --dir "$TMP/state" \
  --unused-code-timeout 20 --total-timeout 60 >"$TMP/out.log" 2>&1 &
pid=$!

ok=0; for i in $(seq 1 20); do sleep 0.5; [ "$(state state)" = "waiting_code" ] && { ok=1; break; }; done
[ $ok -eq 1 ] && pass "publishes waiting_code" || fail "never reached waiting_code ($(state state))"
case "$(state url)" in https://claude.com/*oauth*) pass "publishes the OAuth URL" ;; *) fail "no URL: $(state url)" ;; esac

# A rejected code must be reported and the flow must still be usable (the regression I hit by hand).
echo "wrong-code" > "$TMP/state/code.txt"
ok=0; for i in $(seq 1 30); do sleep 0.5; case "$(state detail)" in *"not accepted"*) ok=1; break ;; esac; done
[ $ok -eq 1 ] && pass "a rejected code is reported, not hung" || fail "no rejection reported: $(state detail)"
[ "$(state state)" = "waiting_code" ] && pass "still waiting after a rejection" || fail "state after rejection: $(state state)"
kill -0 $pid 2>/dev/null && pass "helper still alive" || fail "helper died"

echo "good-code" > "$TMP/state/code.txt"
ok=0; for i in $(seq 1 40); do sleep 0.5; [ "$(state state)" = "ok" ] && { ok=1; break; }; done
[ $ok -eq 1 ] && pass "accepts a good code and reports ok" || fail "final state: $(state state) / $(state detail)"
grep -q "good-code" "$TMP/state/state.json" && fail "the code was written into the state file" || pass "no code retained in the state file"

state2() { python3 -c "import json,sys;print(json.load(open('$TMP/state2/state.json')).get('$1',''))" 2>/dev/null; }

# The code must not survive in state.json when the CLI stalls AFTER receiving it (fleet-ikh3).
# Why: a pty ECHOES what is written to it, so the pasted code sits in the buffer the helper keeps for diagnosis.
# The "sent but the CLI never completed" branch wrote that buffer into detail; detail is exactly what
# logins.status() returns and the dashboard renders in #clnote, so the pasted code reached an HTTP response and
# a page. The docstring's contract ("deleted as soon as it is used") held for code.txt and not for the echo.
echo "2. a stalled exchange must not retain the pasted code in the state file"
mkdir -p "$TMP/bin2" "$TMP/state2" "$TMP/home2"
cat > "$TMP/bin2/claude" <<'STUB'
#!/usr/bin/env bash
echo "If the browser didn't open, visit: https://claude.com/cai/oauth/authorize?code=true&client_id=stub&state=abc"
read -r code          # take the code and say nothing: a "Paste code here" prompt ARRIVING AFTER the send is
sleep 30              # correctly read as a rejection re-prompt (that is what section 3 now tests), so this stub
                      # must stay silent to reach the stalled-exchange branch
STUB
chmod +x "$TMP/bin2/claude"
PATH="$TMP/bin2:$PATH" HOME="$TMP/home2" python3 "$HERE/bin/claude-login-flow.py" --dir "$TMP/state2" \
  --unused-code-timeout 20 --total-timeout 60 --exchange-timeout 3 >"$TMP/out2.log" 2>&1 &
pid2=$!
ok=0; for i in $(seq 1 20); do sleep 0.5; [ "$(state2 state)" = "waiting_code" ] && { ok=1; break; }; done
[ $ok -eq 1 ] && pass "stalled exchange: reaches waiting_code" || fail "stalled exchange: never reached waiting_code ($(state2 state))"
echo "SECRETCODE123" > "$TMP/state2/code.txt"
ok=0; for i in $(seq 1 40); do sleep 0.5; [ "$(state2 state)" = "error" ] && { ok=1; break; }; done
[ $ok -eq 1 ] && pass "stalled exchange: the failure is reported" || fail "stalled exchange: no error state ($(state2 state))"
grep -q "SECRETCODE123" "$TMP/state2/state.json" && fail "stalled exchange: THE CODE IS IN state.json (so /api/logins serves it and the dashboard shows it)" || pass "stalled exchange: the code is not in the state file"
grep -q "SECRETCODE" "$TMP/state2/state.json" && fail "stalled exchange: a TRUNCATED code is in state.json" || pass "stalled exchange: no truncated code either"
case "$(state2 detail)" in *"never completed"*) pass "stalled exchange: the diagnosis is kept" ;; *) fail "stalled exchange: lost the diagnosis: $(state2 detail)" ;; esac
kill $pid2 2>/dev/null; wait $pid2 2>/dev/null

# A SECOND code after a rejection must be SENT, not read as another rejection (fleet-dvkb).
# Why: the helper matched "Paste code here" across the WHOLE pty buffer, and that buffer is cumulative, so the
# ORIGINAL prompt was still in it - the first chunk to arrive after any send was read as a rejection, the
# operator was told their code was refused when it had never been judged, and the stalled-exchange path could
# never be reached. Section 2's stub above had to avoid printing a prompt at all for that reason. With the fix,
# the same shape must work AND the earlier code must still be scrubbed: detail used to be redacted with the
# most recent paste only, so a superseded code would have been persisted in the clear.
echo "3. a rejected code then a second paste: the second code is sent, and both are redacted"
mkdir -p "$TMP/bin3" "$TMP/state3" "$TMP/home3"
cat > "$TMP/bin3/claude" <<'STUB'
#!/usr/bin/env bash
echo "If the browser didn't open, visit: https://claude.com/cai/oauth/authorize?code=true&client_id=stub&state=abc"
printf 'Paste code here if prompted > '
read -r first
echo "Invalid code."
printf 'Paste code here if prompted > '
read -r second      # take the second code and then say nothing: the stalled-exchange path must fire
sleep 30
STUB
chmod +x "$TMP/bin3/claude"
state3() { python3 -c "import json,sys;print(json.load(open('$TMP/state3/state.json')).get('$1',''))" 2>/dev/null; }
PATH="$TMP/bin3:$PATH" HOME="$TMP/home3" python3 "$HERE/bin/claude-login-flow.py" --dir "$TMP/state3" \
  --unused-code-timeout 20 --total-timeout 60 --exchange-timeout 4 >"$TMP/out3.log" 2>&1 &
pid3=$!
ok=0; for i in $(seq 1 20); do sleep 0.5; [ "$(state3 state)" = "waiting_code" ] && { ok=1; break; }; done
[ $ok -eq 1 ] && pass "two pastes: reaches waiting_code" || fail "two pastes: never reached waiting_code ($(state3 state))"
echo "FIRSTCODE111" > "$TMP/state3/code.txt"
ok=0; for i in $(seq 1 30); do sleep 0.5; case "$(state3 detail)" in *"not accepted"*) ok=1; break ;; esac; done
[ $ok -eq 1 ] && pass "two pastes: the first code is reported as rejected (it really was)" || fail "two pastes: no rejection reported ($(state3 detail))"
echo "SECONDCODE222" > "$TMP/state3/code.txt"
# Sample the detail WHILE the flow runs, not just at the end: with the old code the second code is misread as a
# rejection and the state only becomes 'expired' later, so a single final read cannot tell the two apart.
ok=0; rejection2=0
for i in $(seq 1 60); do
  sleep 0.25
  case "$(state3 detail)" in *"not accepted (2"*) rejection2=1 ;; esac
  [ "$(state3 state)" = "error" ] && { ok=1; break; }
done
[ $ok -eq 1 ] && pass "two pastes: the second code is sent and its stall is reported" || fail "two pastes: the second code was never sent - state $(state3 state), detail $(state3 detail)"
case "$(state3 detail)" in *"never completed"*) pass "two pastes: the stalled-exchange diagnosis is kept" ;; *) fail "two pastes: wrong diagnosis: $(state3 detail)" ;; esac
[ $rejection2 -eq 0 ] && pass "two pastes: the second code is never reported as another rejection" || fail "two pastes: the second code was misreported as a rejection - the old prompt was matched in the WHOLE buffer"
grep -q "FIRSTCODE111" "$TMP/state3/state.json" && fail "two pastes: THE EARLIER code is in state.json (only the most recent paste used to be redacted)" || pass "two pastes: the earlier rejected code is not in the state file"
grep -q "SECONDCODE222" "$TMP/state3/state.json" && fail "two pastes: the second code is in state.json" || pass "two pastes: the second code is not in the state file either"
grep -qE "FIRSTCODE|SECONDCODE" "$TMP/state3/state.json" && fail "two pastes: a truncated code is in state.json" || pass "two pastes: no truncated form either"
kill $pid3 2>/dev/null; wait $pid3 2>/dev/null

echo "claude login flow: $((checks-fails))/$checks passed"
[ $fails -eq 0 ]

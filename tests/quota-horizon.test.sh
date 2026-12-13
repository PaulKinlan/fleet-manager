#!/usr/bin/env bash
# tests/quota-horizon.test.sh — regression tests for fleet-2y1x: a provider error that carries its own
# horizon (a reset date in the 429 body) must cool down UNTIL THAT HORIZON, not for the flat 90 minutes
# the failover used to write; and when every rotation entry is cooling, the fail-open pick must choose
# the entry that recovers SOONEST rather than the hash-default slot.
#
# Live shapes this pins (both measured 2026-10-11):
#   zai:  "[1310][Weekly/Monthly Limit Exhausted ... reset at 2026-10-11 17:10:20]"   (ISO date)
#   qwen: "Your token-plan 1-month quota has been exhausted. The quota will reset at 10-24 16:00:00 UTC."
#   and the hub's own cooldown file held kimi=+90min for a WEEKLY exhaustion - the flapping this fixes.
#
# Self-contained: node for the module half, a fixture HOME for the pick-model half.
#   bash tests/quota-horizon.test.sh
# PICK_OVERRIDE / LANES-style override:
#   git show <old-sha>:remote/pick-model.sh > /tmp/old-pick && PICK_OVERRIDE=/tmp/old-pick bash tests/quota-horizon.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
eq()   { [ "$1" = "$2" ] && ok "$3" || bad "$3" "got [$1] want [$2]"; }

hz() { # hz <fixed-now-ms> <error-text> -> "<untilMs> <reason>"
  node --input-type=module -e '
import { cooldownUntil } from "'"$HERE"'/remote/quota-horizon.mjs";
const r = cooldownUntil(process.argv[2], Number(process.argv[1]));
console.log(r.untilMs + " " + r.reason);' "$1" "$2"
}
epoch() { date -u -d "$1" +%s; } # expectations derived, never hand-computed

echo "1. a 429 carrying a reset date cools down until that date"
# fixed now = 2026-10-11T18:00:00Z
NOW=$(( $(epoch 2026-10-11T18:00:00Z) * 1000 ))
out=$(hz $NOW '429: {"message":"[1310][Weekly/Monthly Limit Exhausted ... reset at 2026-10-11 21:10:20]"}')
eq "$out" "$(( $(epoch 2026-10-11T21:10:20Z) * 1000 + 60000 )) reset-date" "1a ISO reset date honored (+1 min buffer)"
out=$(hz $NOW '429: "Your token-plan 1-month quota has been exhausted. The quota will reset at 10-24 16:00:00 UTC."')
eq "$out" "$(( $(epoch 2026-10-24T16:00:00Z) * 1000 + 60000 )) reset-date" "1b month-day reset resolved to this year, Oct 24 16:00Z (+1 min)"
out=$(hz $NOW 'quota exhausted, will reset at 01-05 09:00:00')
# review P1: a month-day whose this-year reading is past is a STALE message - rolling it to next year
# (always beyond the 31-day cap) used to wedge the provider for a month; it must fall to the class default
eq "$out" "$((NOW + 90*60000)) quota" "1c a stale month-day falls to the quota class, never a 31-day wedge"
out=$(hz $NOW 'quota exhausted, will reset at 10-11 17:00:00')
eq "$out" "$((NOW + 90*60000)) quota" "1d a month-day from one hour ago is stale (the review's exact repro)"
out=$(hz $NOW 'Quota last reset at 2026-10-10 00:00:00; next quota resets at 2026-10-15 00:00:00')
# review P2: the FIRST date in a message can be a stale "last reset" - the future one must still win
eq "$out" "$(( $(epoch 2026-10-15T00:00:00Z) * 1000 + 60000 )) reset-date" "1e a stale leading date does not discard the future horizon after it"

echo "2. stale, absent and garbage horizons fall to the class defaults"
out=$(hz $NOW '429 quota exceeded, resets at 2026-10-11 08:00:00 (this morning)')
eq "$out" "$((NOW + 90*60000)) quota" "2a a reset date already in the past is stale -> quota class 90 min"
out=$(hz $NOW 'insufficient_quota: usage limit exceeded')
eq "$out" "$((NOW + 90*60000)) quota" "2b quota class without any date -> 90 min (old default)"
out=$(hz $NOW '429 rate limited, try again soon')
eq "$out" "$((NOW + 20*60000)) rate/auth" "2c rate-limit class -> 20 min (old default)"
out=$(hz $NOW 'weird gateway noise')
eq "$out" "$((NOW + 20*60000)) rate/auth" "2d unknown -> 20 min (old default)"

echo "3. unregistered failover targets cool down for a day, not a rate-limit window"
out=$(hz $NOW 'error: model pi-claude-code-provider/sonnet not registered on this host')
eq "$out" "$((NOW + 24*60*60000)) unregistered" "3a not-registered -> 24 h"
out=$(hz $NOW 'Model not found: no such model "x"')
eq "$out" "$((NOW + 24*60*60000)) unregistered" "3b model-not-found -> 24 h"

echo "4. a far-future reset is capped at 31 days"
out=$(hz $NOW 'quota reset at 2027-03-01 00:00:00')
eq "$out" "$((NOW + 31*24*60*60000)) reset-date" "4a capped at now + 31 d"

echo "5. pick-model fail-open bottom chooses the SOONEST-recovering entry (fleet-2y1x)"
ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"; mkdir -p "$HOME/.fleet/lanes" "$ROOT/fleet/remote"
export FLEET_VM=test-vm
cp "${PICK_OVERRIDE:-$HERE/remote/pick-model.sh}" "$ROOT/fleet/remote/pick-model.sh"
cat > "$ROOT/fleet/fleet.conf" <<'C'
FLEET_MODEL_IMPL="deepseek/deepseek-flash"
FLEET_ROTATION_IMPL="deepseek/deepseek-flash zai/glm-5.3 kimi/k3"
C
# deepseek recovers in 5 minutes; zai is quota-dead for 12 days; kimi has NO entry (healthy as far as we know)
now=$(date -u +%s)
printf '{"deepseek":"%s","zai":"%s"}\n' \
  "$(date -u -d "@$((now + 300))" +%FT%TZ)" \
  "$(date -u -d "@$((now + 12*86400))" +%FT%TZ)" > "$HOME/.fleet/model-cooldown.json"
# find a lane whose hash-default slot IS zai (the 12-days-dead one): scan until one is found
victim=""
for i in $(seq 1 40); do
  cand="bot-$i"
  R=$(bash "$ROOT/fleet/remote/pick-model.sh" implementer "$cand" 2>/dev/null) || true
  # with every entry cooling EXCEPT kimi, pass 1 skips used+cooling; the bottom must prefer deepseek over zai
  case "$R" in
    deepseek/deepseek-flash|kimi/k3) : ;;
    *) victim="$cand"; R_OLD="$R"; break ;;
  esac
done
if [ -n "$victim" ]; then
  bad "5a no lane hash should land outside the rotation" "lane $victim -> ${R_OLD:-nothing}"
else
  ok "5a every hash lands on a rotation entry that is healthy or soonest-recovering"
fi
m=$(bash "$ROOT/fleet/remote/pick-model.sh" implementer any-lane)
case "$m" in
  zai/glm-5.3) bad "5b the 12-day-dead entry must never be the fail-open pick" "$m" ;;
  *) ok "5b fail-open picks a healthy or soon entry ($m), never the 12-day-dead zai" ;;
esac
# and with NO healthy entry at all, the soonest (deepseek, +5 min) wins over zai (+12 d)
printf '{"deepseek":"%s","zai":"%s","kimi":"%s"}\n' \
  "$(date -u -d "@$((now + 300))" +%FT%TZ)" \
  "$(date -u -d "@$((now + 12*86400))" +%FT%TZ)" \
  "$(date -u -d "@$((now + 3*86400))" +%FT%TZ)" > "$HOME/.fleet/model-cooldown.json"
zai_n=0; ds_n=0; km_n=0
for i in $(seq 1 40); do
  m=$(bash "$ROOT/fleet/remote/pick-model.sh" implementer "bot-$i")
  case "$m" in
    deepseek/deepseek-flash) ds_n=$((ds_n+1)) ;;
    zai/glm-5.3) zai_n=$((zai_n+1)) ;;
    kimi/k3) km_n=$((km_n+1)) ;;
  esac
done
[ "$zai_n" = 0 ] && ok "5c the 12-day-dead entry is never handed out across 40 hash slots" || bad "5c the 12-day-dead entry was handed out $zai_n/40 times" ""
[ "$ds_n" -gt 0 ] && ok "5d the soonest-recovering entry (+5 min) is the fail-open pick ($ds_n/40 slots)" || bad "5d soonest entry never chosen" "ds=$ds_n km=$km_n zai=$zai_n"

echo "6. the failover actually TRIGGERS on unregistered-model errors (review P1: the horizon was dead code)"
# structural, honestly so: lane-host is a long-running script, not an importable module - the assertion is
# that every failover trigger site includes the unregistered class alongside quota and auth
triggers=$(grep -c "QUOTA_RE.test.*AUTH_RE.test.*UNREG_RE.test\|QUOTA_RE.test(em) || AUTH_RE.test(em) || UNREG_RE.test(em)\|UNREG_RE.test(r.finalError" "$HERE/remote/lane-host.mjs")
[ "$triggers" -ge 2 ] && ok "6a both failover trigger sites match unregistered-model errors ($triggers sites)" || bad "6a failover triggers do not cover unregistered errors" "$triggers site(s)"
grep -q "const UNREG_RE = /not registered|model not found|no such model/i;" "$HERE/remote/lane-host.mjs" \
  && ok "6b the unregistered pattern matches tonight's live error texts" || bad "6b UNREG_RE definition missing" ""
grep -q 'if (hz.reason === "unregistered")' "$HERE/remote/lane-host.mjs" \
  && ok "6c an unregistered error cools the provider it NAMES, not blindly curModel's" || bad "6c named-provider guard missing" ""

if [ "$FAIL" -gt 0 ]; then echo "Failed tests: $FAIL"; fi
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

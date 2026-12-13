#!/usr/bin/env bash
# tests/model-policy.test.sh - remote/model-policy.sh (fleet.conf FLEET_MODEL_ONLY / FLEET_MODEL_DENY, 2026-10-19).
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); MP=${MODEL_POLICY_OVERRIDE:-$ROOT/remote/model-policy.sh}
pass=0; fail=0
ok() { if eval "$2"; then pass=$((pass+1)); echo "  ok   $1"; else fail=$((fail+1)); echo "  FAIL $1"; fi; }
export FLEET_MODEL_ONLY="zai/glm-5.3-flash deepseek/deepseek-flash" FLEET_MODEL_DENY="*/deepseek-v4-pro* exe-dev-*"
source "$MP"
ok "1a only-list keeps the named zai model"      'model_allowed zai/glm-5.3-flash'
ok "1b ...and drops the big one"                 '! model_allowed zai/glm-5.3'
ok "1c ...and a future zai model by default"     '! model_allowed zai/glm-6'
ok "1d deepseek-flash allowed"                   'model_allowed deepseek/deepseek-flash'
ok "1e deepseek-v4-pro dropped"                  '! model_allowed deepseek/deepseek-v4-pro'
ok "2a deny glob reaches other providers"        '! model_allowed qwen-token-plan-individual/deepseek-v4-pro-0813'
ok "2b exe-dev-* denied"                         '! model_allowed "exe-dev-zai/glm-5@zai"'
ok "2c unlisted provider untouched"              'model_allowed muse-msp/muse-wonder-full-1.0'
ok "2d glob is not expanded against the cwd"     '(cd "$ROOT" && model_allowed antigravity/gemini-3.8-flash)'
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
echo '{"zai/glm-5.3":1,"zai/glm-5.3-flash":2,"deepseek/deepseek-v4-pro":3,"deepseek/deepseek-flash":4,"kimi/k3":5}' > "$T/mw.json"
HOME=$T bash "$MP" filter-windows "$T/mw.json"
ok "3a filter-windows keeps exactly the allowed rows" '[ "$(jq -c "keys" "$T/mw.json")" = "[\"deepseek/deepseek-flash\",\"kimi/k3\",\"zai/glm-5.3-flash\"]" ]'
unset FLEET_MODEL_ONLY FLEET_MODEL_DENY
ok "4a no policy set: everything allowed"         'model_allowed zai/glm-5.3'
echo "$pass passed, $fail failed"; [ "$fail" = 0 ]

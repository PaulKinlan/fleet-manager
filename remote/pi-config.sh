#!/usr/bin/env bash
# pi-config.sh — apply the fleet's pi model config (idempotent): BYOK provider routing, subagent model
# policy, and compaction at FLEET_COMPACT_PCT (default 90%) of EACH model's own context window.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[ -f "$HERE/fleet.conf" ] && source "$HERE/fleet.conf" || { [ -f "$HOME/fleet/fleet.conf" ] && source "$HOME/fleet/fleet.conf"; }
[ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf" || true

if [ "${1:-}" = "--subagents-only" ]; then
  A="$HOME/.pi/agent"; mkdir -p "$A"
  [ -f "$A/settings.json" ] || echo '{}' > "$A/settings.json"
  subagents_cfg=$(bash "$HERE/remote/pick-model.sh" --subagents-json 2>/dev/null || echo '{}')
  if [ -n "$subagents_cfg" ] && [ "$subagents_cfg" != "{}" ]; then
    jq --argjson sub "$subagents_cfg" '.subagents = ((.subagents // {}) * $sub) | (if $sub.agentOverridesByProvider then .subagents.agentOverridesByProvider = $sub.agentOverridesByProvider else . end)' "$A/settings.json" > "$A/settings.json.tmp" && mv "$A/settings.json.tmp" "$A/settings.json"
  fi
  exit 0
fi

A="$HOME/.pi/agent"; mkdir -p "$A" "$HOME/.fleet"
cp "$HOME/fleet/pi/models.json" "$A/models.json"
[ -f "$A/settings.json" ] || echo '{}' > "$A/settings.json"
[ -f "$A/exe-dev-llm-integration.json" ] || echo '{"version":1,"useExeIntegration":true}' > "$A/exe-dev-llm-integration.json"

# context windows of every model pi can see -> ~/.fleet/model-windows.json {"provider/id": tokens}
pct=${FLEET_COMPACT_PCT:-90}
if timeout -k 15 120 pi --list-models 2>/dev/null | awk 'NR>1 && NF>=3 {print $1"/"$2"\t"$3}' > /tmp/.pi-models.$$; then
  jq -R -s 'split("\n") | map(select(length>0) | split("\t")) | map({key: .[0], value: (.[1] | ascii_upcase |
      if endswith("M") then (.[:-1]|tonumber*1000000) elif endswith("K") then (.[:-1]|tonumber*1000) else tonumber end | floor)}) | from_entries' \
    /tmp/.pi-models.$$ > "$HOME/.fleet/model-windows.json.tmp" && mv "$HOME/.fleet/model-windows.json.tmp" "$HOME/.fleet/model-windows.json"
fi
rm -f /tmp/.pi-models.$$

# MUSE MODELS ARE WITHHELD UNLESS THE VM CAN ACTUALLY RUN THEM (fleet-msp, measured 2026-10-12).
# The pi provider ships a STATIC catalog and lists `muse-msp/*` whether or not the `muse` CLI exists — verified
# here: with PI_MUSE_BINARY pointed at a nonexistent binary, `pi --list-models` still printed all seven muse rows
# and exited 0. So the provider's word is not evidence the model can run, and this file is what `pick-model.sh`
# treats as the list of runnable models (`known()`). Left alone, a VM whose CLI install failed would look like a
# VM with a working Muse, the picker would hand a lane a muse model, the lane would pass its preflight (the
# cached window exists) and then fail every single call on "Failed to spawn `muse serve`" — an outage that reads
# as a model problem. Dropping the rows here means the rotation simply never picks it: the fleet's normal
# "that model is not on this VM" behaviour, which needs no special case anywhere else.
# The check is deliberately the SAME two facts the clients check (binary, credential): a CLI that cannot
# authenticate is exactly as unable to run a turn as one that is not installed.
# >>> MUSE WINDOW GATE   (tests/muse.test.sh extracts and runs exactly this block; the markers are the contract,
#                         because an extractor that matches on `fi` truncates silently the moment the block
#                         grows another branch — the failure mode tests/toolchain-set.test.sh documents)
muse_ok=0
if command -v muse >/dev/null 2>&1 || [ -x "$HOME/.local/bin/muse" ]; then
  if [ -n "${META_API_KEY:-}" ]; then muse_ok=1
  elif [ -r "$HOME/.config/muse/auth.json" ] && jq -e '(.providers.meta.api_key // "") != "" or (.providers.meta.access_token // "") != ""' "$HOME/.config/muse/auth.json" >/dev/null 2>&1; then muse_ok=1
  fi
fi
if [ "$muse_ok" = 0 ] && [ -s "$HOME/.fleet/model-windows.json" ]; then
  jq 'with_entries(select(.key | startswith("muse-msp/") | not))' "$HOME/.fleet/model-windows.json" > "$HOME/.fleet/model-windows.json.tmp" \
    && mv "$HOME/.fleet/model-windows.json.tmp" "$HOME/.fleet/model-windows.json"
  echo "pi config: muse-msp models WITHHELD from the model list (no muse CLI or no credential on this VM), so no rotation can pick one"
fi
# <<< MUSE WINDOW GATE
# MODEL POLICY (fleet.conf FLEET_MODEL_ONLY / FLEET_MODEL_DENY): a model the fleet must not run is not "runnable".
if [ -s "$HOME/.fleet/model-windows.json" ]; then
  bash "$HERE/remote/model-policy.sh" filter-windows "$HOME/.fleet/model-windows.json" || echo "pi config: WARNING model policy filter failed"
fi
# Compact at min(pct% of the window, FLEET_COMPACT_MAX_TOKENS). A 1M-token window at 90% meant lanes ran
# 500-900k-token contexts: every turn re-sends all of it, which was most of the fleet's token burn.
cmax=${FLEET_COMPACT_MAX_TOKENS:-300000}
overrides=$(jq -c --argjson pct "$pct" --argjson cmax "$cmax" 'with_entries(.value = {reserveTokens: ([16384, ((.value * (100 - $pct) / 100) | floor), (.value - $cmax)] | max), keepRecentTokens: ([40000, ((.value * 0.15) | floor)] | min)})' "$HOME/.fleet/model-windows.json" 2>/dev/null || echo '{}')
# agentOverridesByProvider is REPLACED, not deep-merged: a removed provider (antigravity, 2026-11-14) must not
# linger as a stale row. pi-antigravity is dropped from the global packages for the same reason.
subagents_cfg=$(bash "$HERE/remote/pick-model.sh" --subagents-json 2>/dev/null || echo '{}')
jq -s --argjson o "$overrides" --argjson sub "$subagents_cfg" \
  '(.[0] * .[1]) | .compaction = ((.compaction // {}) | del(.modelOverrides) + {modelOverrides: $o}) | (if ($sub | length) > 0 then .subagents = ((.subagents // {}) * $sub) | (if $sub.agentOverridesByProvider then .subagents.agentOverridesByProvider = $sub.agentOverridesByProvider else . end) else . end)
   | .packages = ((.packages // []) | map(select((if type == "object" then .source else . end) != "npm:pi-antigravity")))' \
  "$A/settings.json" "$HOME/fleet/pi/settings.fleet.json" > "$A/settings.json.tmp" && mv "$A/settings.json.tmp" "$A/settings.json"
# Global packages = what SUB-AGENTS and print-mode runs load (lanes pick their own list in run-lane.sh).
# Keep them light: each sub-agent paid ~3.6 s of startup CPU for extensions it never used. Packages stay
# installed (skills/prompts still load); only their extensions are filtered off here:
#  - pi-chaos-relay: in print mode it injects a prompt and kills the run (fleet-0ql); hub coord loads it via -e
#  - pi-beads-extension: `bd prime` before every prompt + bd refresh after every turn
#  - pi-intercom, pi-mcp-adapter, pi-autoresearch: not used by sub-agents
off='["npm:pi-chaos-relay","npm:pi-beads-extension","npm:pi-intercom","npm:pi-mcp-adapter","npm:pi-autoresearch"]'
jq --argjson off "$off" '.packages = ((.packages // []) | map((if type == "object" then .source else . end) as $src | if ($off | index($src)) then {source: $src, extensions: []} else . end))' \
  "$A/settings.json" > "$A/settings.json.tmp" && mv "$A/settings.json.tmp" "$A/settings.json"
# pi-subagents' live fleet view + async status widget re-render every 0.5 s and stream each render over
# RPC stdout. Headless lanes have no screen: profiled on gendn 2026-10-06 that was ~1/3 of the lane's pi
# CPU (async-job-tracker refresh, fleet-status, renderWidget, stdout writes). Off.
mkdir -p "$A/extensions/subagent"; f="$A/extensions/subagent/config.json"; [ -s "$f" ] || echo '{}' > "$f"
jq '.fleetView = false | .asyncWidget = false' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
echo "pi config applied (compaction at ${pct}% of each model's window, $(echo "$overrides" | jq length) models)"

# MUSE (2026-10-12). npm:pi-muse-msp is DELIBERATELY absent from the `off` list above, and this comment is here
# so the next person who audits that list does not "fix" it: the list exists to stop sub-agents paying startup
# CPU for a package's EXTENSION when the extension is useless to them (relay, beads, intercom, mcp, autoresearch
# all inject prompt text or spawn watchers). pi-muse-msp is different in kind - it is a PROVIDER. A sub-agent
# asked for muse-wonder-full-1.0 through the extension-less path would not fail loudly; it would be refused by
# the model registry and fall back, which is the same silent-substitution defect fleet-ry7m was filed for. Keep
# its extensions enabled; the cost is a module load, and the `muse serve` host is spawned only on demand.
if command -v muse >/dev/null 2>&1 || [ -x "$HOME/.local/bin/muse" ]; then
  # Make the model list visible to pick-model.sh's `known()` check on the FIRST provision, not the second:
  # model-windows.json is written above from `pi --list-models`, and a provider whose binary landed in this same
  # provision run is only listed if the install happened first (provision.sh orders it that way).
  echo "pi config: muse present ($(bash "$HERE/remote/muse.sh" version 2>/dev/null || echo version-unknown))"
else
  echo "pi config: muse CLI absent; muse-msp models will not be offered by pick-model.sh (install: bash $HERE/remote/muse.sh install)"
fi

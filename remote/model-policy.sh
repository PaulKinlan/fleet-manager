#!/usr/bin/env bash
# remote/model-policy.sh - which models the fleet may run at all (Paul, 2026-10-19).
#   source it:   model_allowed <provider/id>   -> 0 allowed, 1 not
#   run it:      model-policy.sh check <provider/id>   (exit status)
#                model-policy.sh filter-windows <file>  (drop disallowed keys in place)
# Two settings in fleet.conf (override per VM in ~/.fleet/local.conf):
#   FLEET_MODEL_ONLY  "provider/id ..." - for every PROVIDER named here, ONLY the listed ids may run.
#                     A new model the provider ships later is excluded by default, which is the point.
#   FLEET_MODEL_DENY  space-separated globs on provider/id, any provider (e.g. */deepseek-v4-pro*).
# This is the single gate: pi-config.sh drops disallowed rows from ~/.fleet/model-windows.json (the
# "runnable" list pick-model.sh, run-lane.sh and subagent-guard.mjs all read), pick-model.sh's known()
# re-checks, and run-lane.sh / lanes.sh spawn refuse an explicit disallowed model.
model_allowed() {
  local m=$1 p=${1%%/*} e g only_hit=0 prov_listed=0
  for e in ${FLEET_MODEL_ONLY:-}; do
    [ "${e%%/*}" = "$p" ] || continue
    prov_listed=1; [ "$e" = "$m" ] && only_hit=1
  done
  [ "$prov_listed" = 1 ] && [ "$only_hit" = 0 ] && return 1
  set -f
  for g in ${FLEET_MODEL_DENY:-}; do
    # shellcheck disable=SC2053
    if [[ $m == $g ]]; then set +f; return 1; fi
  done
  set +f
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
  [ -f "$HERE/fleet.conf" ] && source "$HERE/fleet.conf"
  [ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf"
  case "${1:-}" in
    check) model_allowed "${2:?model}" ;;
    filter-windows)
      f=${2:?file}; [ -s "$f" ] || exit 0
      keep=$(jq -r 'keys[]' "$f" | while read -r k; do model_allowed "$k" && printf '%s\n' "$k"; done | jq -R . | jq -s .)
      jq --argjson keep "$keep" 'with_entries(select(.key as $k | $keep | index($k)))' "$f" > "$f.tmp" && mv "$f.tmp" "$f" ;;
    *) echo "usage: model-policy.sh check <provider/id> | filter-windows <file>" >&2; exit 2 ;;
  esac
fi

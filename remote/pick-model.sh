#!/usr/bin/env bash
# pick-model.sh <role> <lane> [--next <current-model>]
# Print the model a lane should run on. Deterministic: rotation for the role (fleet.conf
# FLEET_ROTATION_*), starting offset = hash(vm:lane) so lanes/VMs spread across providers, skipping
# providers in cooldown (~/.fleet/model-cooldown.json {"provider": "<iso until>"}).
# --next: the model after <current-model> in the rotation that is not cooling down.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[ -f "$HERE/fleet.conf" ] && source "$HERE/fleet.conf" || { [ -f "$HOME/fleet/fleet.conf" ] && source "$HOME/fleet/fleet.conf"; }
[ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf" || true

CD="${FLEET_COOLDOWN_FILE:-$HOME/.fleet/model-cooldown.json}"; now=$(date -u +%FT%TZ)
MW="${FLEET_WINDOWS_FILE:-$HOME/.fleet/model-windows.json}"
cooling() { [ -f "$CD" ] && jq -e --arg p "${1%%/*}" --arg now "$now" '(.[$p] // "") > $now' "$CD" >/dev/null 2>&1; }
_mp="$(dirname "${BASH_SOURCE[0]}")/model-policy.sh"; [ -f "$_mp" ] || _mp="$HOME/fleet/remote/model-policy.sh"
source "$_mp" 2>/dev/null || model_allowed() { return 0; }   # model_allowed: fleet.conf FLEET_MODEL_ONLY / FLEET_MODEL_DENY
known() { model_allowed "$1" && { [ ! -s "$MW" ] || jq -e --arg m "$1" 'has($m)' "$MW" >/dev/null 2>&1; }; }
is_healthy() { ! cooling "$1" && known "$1"; }

# The value of a review is an INDEPENDENT read, so these maps are keyed on the parent's provider and must name
# a DIFFERENT family. `muse-msp` is Muse's provider id in pi (the pi-muse-msp extension), added 2026-10-12 with
# the model itself: without a row here a muse implementer's reviewer falls through to the rotation's first entry,
# which is fine today and silently wrong the day the rotation leads with muse.
preferred_reviewer() {
  case $1 in
    muse-msp) echo "openai-codex/gpt-6-sol" ;;
    deepseek) echo "muse-msp/muse-wonder-full-1.0" ;;   # 2026-10-19: deepseek parents are the bulk; muse gets real use (rotation on cooldown)
    openai-codex) echo "pi-claude-code-provider/sonnet" ;;
    pi-claude-code-provider) echo "openai-codex/gpt-6-sol" ;;
    zai) echo "deepseek/deepseek-flash" ;;
    kimi) echo "deepseek/deepseek-flash" ;;
    qwen-token-plan-individual) echo "deepseek/deepseek-flash" ;;
    *) echo "" ;;
  esac
}

preferred_auditor() {
  case $1 in
    muse-msp) echo "qwen-token-plan-individual/qwen4-max" ;;
    deepseek) echo "qwen-token-plan-individual/qwen4-max" ;;
    qwen-token-plan-individual) echo "zai/glm-5.3-flash" ;;
    zai) echo "qwen-token-plan-individual/qwen4-max" ;;
    openai-codex) echo "qwen-token-plan-individual/qwen4-max" ;;
    pi-claude-code-provider) echo "qwen-token-plan-individual/qwen4-max" ;;
    kimi) echo "qwen-token-plan-individual/qwen4-max" ;;
    *) echo "" ;;
  esac
}

pick_subagent_model() {
  local agent=$1 parent_prov=${2:-}
  local rot_str="" preferred=""
  case $agent in
    reviewer)
      rot_str="${FLEET_ROTATION_REVIEWER:-$FLEET_MODEL_IMPL}"
      preferred=$(preferred_reviewer "$parent_prov")
      ;;
    evidence-auditor)
      rot_str="${FLEET_ROTATION_IMPL:-$FLEET_MODEL_IMPL}"
      preferred=$(preferred_auditor "$parent_prov")
      ;;
    oracle)
      # Muse first (Paul, 2026-10-19: "Muse-wonder-full is hardly being used"; 77 of ~83k requests in 72h, because
      # sub-agents - most of the fleet's traffic - only reached it as a fallback). Codex is the next entry.
      preferred="muse-msp/muse-wonder-full-1.0"
      rot_str="muse-msp/muse-wonder-full-1.0 openai-codex/gpt-6-sol ${FLEET_ROTATION_ARCHITECT:-$FLEET_MODEL_IMPL}"
      ;;
    scout)
      rot_str="deepseek/deepseek-flash openai-codex/gpt-6-sol"
      preferred="deepseek/deepseek-flash"
      ;;
    worker)
      rot_str="${FLEET_ROTATION_IMPL:-$FLEET_MODEL_IMPL}"
      preferred="deepseek/deepseek-flash"
      ;;
    *)
      rot_str="${FLEET_ROTATION_IMPL:-$FLEET_MODEL_IMPL}"
      preferred="deepseek/deepseek-flash"
      ;;
  esac

  # If preferred is specified, matches cross-family constraint, and is healthy, use it
  if [ -n "$preferred" ] && is_healthy "$preferred"; then
    local pref_prov="${preferred%%/*}"
    if [ -z "$parent_prov" ] || [ "$pref_prov" != "$parent_prov" ]; then
      echo "$preferred"
      return 0
    fi
  fi

  read -ra r_arr <<< "$rot_str"
  for m in "${r_arr[@]}"; do
    local p="${m%%/*}"
    [ -n "$parent_prov" ] && [ "$p" = "$parent_prov" ] && continue
    if is_healthy "$m"; then
      echo "$m"
      return 0
    fi
  done

  # If all cross-family models are cooling or unavailable, check if any healthy model
  # exists in the rotation (e.g. parent provider) before failing open to a cooling provider
  for m in "${r_arr[@]}"; do
    if is_healthy "$m"; then
      echo "$m"
      return 0
    fi
  done

  # Fallback: fail open avoiding parent provider if possible
  for m in "${r_arr[@]}"; do
    local p="${m%%/*}"
    if [ -z "$parent_prov" ] || [ "$p" != "$parent_prov" ]; then
      echo "$m"
      return 0
    fi
  done
  echo "${r_arr[0]}"
}

subagents_json() {
  local default_m scout_m worker_m oracle_m
  default_m=$(pick_subagent_model default)
  scout_m=$(pick_subagent_model scout)
  worker_m=$(pick_subagent_model worker)
  oracle_m=$(pick_subagent_model oracle)

  local provs=("deepseek" "qwen-token-plan-individual" "zai" "openai-codex" "pi-claude-code-provider" "kimi" "muse-msp")
  local by_prov="{}"
  for p in "${provs[@]}"; do
    local rev_m aud_m
    rev_m=$(pick_subagent_model reviewer "$p")
    aud_m=$(pick_subagent_model evidence-auditor "$p")
    by_prov=$(jq -c --arg p "$p" --arg rm "$rev_m" --arg am "$aud_m" \
      '.[$p] = {reviewer: {model: $rm}, "evidence-auditor": {model: $am}}' <<< "$by_prov")
  done

  jq -n \
    --arg def "$default_m" \
    --arg scout "$scout_m" \
    --arg worker "$worker_m" \
    --arg oracle "$oracle_m" \
    --argjson by_prov "$by_prov" \
    '{
      defaultModel: $def,
      agentOverrides: {
        scout: {model: $scout},
        worker: {model: $worker},
        oracle: {model: $oracle},
        reviewer: {
          tools: ["read", "grep", "find", "ls", "bash", "watchdog_diff", "contact_supervisor"]
        }
      },
      agentOverridesByProvider: $by_prov
    }'
}

case "${1:-}" in
  subagent|--subagent)
    shift
    pick_subagent_model "${1:-default}" "${2:-}"
    exit 0
    ;;
  --subagents-json|subagents-json)
    subagents_json
    exit 0
    ;;
  --check|--is-healthy)
    shift
    is_healthy "${1:?model}" && exit 0 || exit 1
    ;;
  --safe)
    shift
    model="${1:-}"
    agent="${2:-default}"
    parent_prov="${3:-}"
    if [ -n "$model" ] && is_healthy "$model"; then
      echo "$model"
    else
      pick_subagent_model "$agent" "$parent_prov"
    fi
    exit 0
    ;;
esac

role=${1:?role}; lane=${2:?lane}
VM=${FLEET_VM:-$(hostname -s)}
case $role in
  hub) R=${FLEET_ROTATION_HUB:-$FLEET_MODEL_HUB};;
  coord) R=${FLEET_ROTATION_COORD:-$FLEET_MODEL_COORD};;
  merger) R=${FLEET_ROTATION_MERGER:-$FLEET_MODEL_MERGER};;
  # Specialist lanes (roles/reviewer.md, architect.md, designer.md). Each has its own rotation in fleet.conf so
  # a review can be a DIFFERENT family from the implementers (that is the role's value), the designer can be
  # pinned to Opus 5.5 (Paul's ask), and the architect can get a strong reasoner - all still spread by VM/lane.
  reviewer) R=${FLEET_ROTATION_REVIEWER:-$FLEET_MODEL_IMPL};;   # muse-msp is NOT in this rotation on purpose: it is the pool's newest family and the reviewer's whole value is being unlike the author
  investigator) R=${FLEET_ROTATION_INVESTIGATOR:-$FLEET_MODEL_IMPL};;
  architect) R=${FLEET_ROTATION_ARCHITECT:-$FLEET_MODEL_IMPL};;
  designer) R=${FLEET_ROTATION_DESIGNER:-$FLEET_MODEL_IMPL};;
  # GitHub-repo stewardship lanes (Paul, 2026-12-12; roles/pr-steward.md, planner.md, triager.md). The steward is
  # an orchestrator whose specialist reviews run as sub-agents (the reviewer sub-agent policy picks those models).
  planner) R=${FLEET_ROTATION_PLANNER:-${FLEET_ROTATION_ARCHITECT:-$FLEET_MODEL_IMPL}};;
  # Any other role: FLEET_ROTATION_<ROLE> (upper case, - -> _) if fleet.conf defines one (pr-steward, triager,
  # qa, ops, deps, docs, perf; 2026-12-12), else the implementer rotation.
  *) rv="FLEET_ROTATION_$(echo "$role" | tr 'a-z-' 'A-Z_')"; R=${!rv:-${FLEET_ROTATION_IMPL:-$FLEET_MODEL_IMPL}};; esac

# fleet-ccfq: a reviewer rotation pick must not land on the implementer's own family when the implementer's
# model is known (env FLEET_IMPL_MODEL, resolved by remote/impl-model.sh from the bead's assignee lane, or
# the spawner). The SUBAGENT picker has enforced this since its parent-provider skip; the LANE picker did
# not, which is how rev-<n> silently ran the VM default - the implementer's model on deepseek-defaulting
# VMs (observed twice: web-uplift's P2 security fix, fleet-ql8a). Filtering happens BEFORE the passes, so
# even the fail-open bottom (everything cooling: stay in rotation) cannot return a same-family reviewer.
# And for a reviewer this fails CLOSED rather than open: a same-family review created silently is exactly
# the defect; a spawn that refuses and names an explicit cross-family model is the honest alternative.
if [ "$role" = reviewer ] && [ -n "${FLEET_IMPL_MODEL:-}" ]; then
  _ip=${FLEET_IMPL_MODEL%%/*}
  _filt=""
  read -ra _rot <<<"$R"
  for m in "${_rot[@]}"; do [ "${m%%/*}" != "$_ip" ] && _filt="$_filt $m"; done
  R=${_filt# }
  if [ -z "$R" ]; then
    echo "pick-model: the reviewer rotation has no model outside the implementer's family (implementer runs ${FLEET_IMPL_MODEL}, provider ${_ip}); pass an explicit cross-family model to spawn (fleet-ccfq)" >&2
    exit 1
  fi
fi

read -ra rot <<< "$R"; n=${#rot[@]}
# PREFERENCE ORDER vs SPREAD (fleet-muse, 2026-10-13). For most roles the rotation is a POOL and the vm/lane hash
# decides where in it to start, which is how Paul gets model variety across the fleet. A role listed in
# FLEET_ROTATION_PIN_FIRST is different: its rotation is read as priority, so the walk starts at the FIRST entry
# and the later entries are fallbacks -- reached only when the earlier ones are cooling down or already held by
# another lane on this VM (the `used` pass below), never by the luck of a hash.
# WHY THIS EXISTS RATHER THAN A ONE-ENTRY ROTATION: the designer role used to be pinned to Opus 5.5 by having a
# single-entry list, with a comment forbidding a second entry because the hash would spread the role across it.
# That pinned by arithmetic, not by intent, so it could only ever be "one model, always" or "a coin toss" -- and
# Paul has since asked for muse in the DESIGN rotation too (2026-10-13). Preference order expresses both
# instructions at once: Opus stays the designer's model while it is available, muse takes the lane after the
# first on a VM and covers a cooldown, and the pin no longer depends on how many entries the list happens to
# have. `--next` (failover) is untouched: it walks on from the model that failed, which is the point of it.
pin_first=0
case " ${FLEET_ROTATION_PIN_FIRST:-} " in *" $role "*) pin_first=1;; esac
# FLEET_ROTATION_PIN_STRICT (Paul, 2026-12-12: "the best models working on the code directly"): preference order
# WITHOUT the spread. Every lane of the role takes the first healthy entry even when other lanes already use it;
# later entries are reached only through cooldown/failover. Implies PIN_FIRST.
strict=0
case " ${FLEET_ROTATION_PIN_STRICT:-} " in *" $role "*) strict=1; pin_first=1;; esac
if [ "${3:-}" = --next ]; then
  start=0; for i in "${!rot[@]}"; do [ "${rot[$i]}" = "${4:-}" ] && start=$((i + 1)); done
elif [ "$pin_first" = 1 ]; then
  start=0
else
  h=$(printf '%s' "$VM:$lane" | md5sum); start=$(( 16#${h:0:6} % n ))
fi
# models other lanes on this VM already use: prefer one nobody here is on (spreads quota use)
used=" $(cat "$HOME/.fleet/lanes/"*.model 2>/dev/null | grep -v "^$" | tr '\n' ' ') "
own=$(cat "$HOME/.fleet/lanes/$lane.model" 2>/dev/null); used=${used/ $own / }
for pass in 1 2; do
  for k in $(seq 0 $((n - 1))); do m=${rot[$(( (start + k) % n ))]}
    [ "${3:-}" = --next ] && [ "$m" = "${4:-}" ] && continue
    [ $pass = 1 ] && [ "$strict" = 0 ] && [[ "$used" == *" $m "* ]] && continue
    cooling "$m" || ! known "$m" || { echo "$m"; exit 0; }; done
done
# fleet-2y1x: everything cooling - fail open on the entry that RECOVERS SOONEST rather than the
# hash-default slot. A rotation where one provider is rate-limited for 15 more minutes and another is
# quota-dead for 12 more days must not hand out the dead one because of where the hash landed; an entry
# with no cooldown record at all is healthy as far as we know and wins immediately. Still fail-open:
# cooldowns can be stale, and a lane must run on something.
best=""; best_at=""
for k in $(seq 0 $((n - 1))); do m=${rot[$(( (start + k) % n ))]}; p=${m%%/*}
  at=$(jq -r --arg p "$p" '(.[$p] // "")' "$CD" 2>/dev/null || true)
  at=$(sed 's/\.[0-9]\{1,3\}Z$/Z/' <<<"$at")   # normalize ms precision: ".832Z" vs "Z" must order equally (fleet-2y1x rev P3)
  if [ -z "$at" ]; then best="$m"; best_at=""; break; fi
  if [ -z "$best" ] || [ "$at" \< "$best_at" ]; then best="$m"; best_at="$at"; fi
done
echo "${best:-${rot[$((start % n))]}}"   # everything cooling: stay in rotation anyway (fail open)

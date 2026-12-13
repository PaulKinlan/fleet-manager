#!/usr/bin/env bash
# run-lane.sh <lane> — start one pi lane, headless (systemd unit fleet-lane@<lane>; restarts are systemd's job).
# pi always starts in ~/journal (journal rule), resumes the same session after a crash,
# and gets its role prompt appended to the system prompt.
set -uo pipefail
lane=${1:?lane}
source "$HOME/fleet/fleet.conf"; [ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf"
# ~/.fleet/env is sourced, so a value carrying a command substitution RUNS here on every lane start (fleet-xkvx).
# Guarded via remote/fleet-env.sh, the same loader lanes.sh uses, so the read side and the write-time refusal in
# remote/provision.sh cannot drift apart.
FLEET_ENV_LIB="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/fleet-env.sh"
[ -r "$FLEET_ENV_LIB" ] || FLEET_ENV_LIB="$HOME/fleet/remote/fleet-env.sh"
# shellcheck source=remote/fleet-env.sh
[ -r "$FLEET_ENV_LIB" ] && . "$FLEET_ENV_LIB" && fleet_env_source
VM=${FLEET_VM:-}
if ! [[ "$VM" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  # If FLEET_VM is not a valid VM identifier (e.g. contains a path or is unset), try ~/.fleet/project then hostname -s (fleet-twhg)
  proj=$(head -1 "$HOME/.fleet/project" 2>/dev/null || true)
  if [[ "$proj" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    VM="$proj"
  else
    h=$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)
    if [[ "$h" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      VM="$h"
    else
      echo "$(date -u +%FT%TZ) run-lane: cannot derive valid VM identifier from FLEET_VM, ~/.fleet/project, or hostname ($h); not starting $lane" >> "$HOME/.fleet/lanes/$lane.log"
      exit 1
    fi
  fi
fi
P=${FLEET_PROJECT:-$VM}
if ! [[ "$P" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  P="$VM"
fi
LD="$HOME/.fleet/lanes"
[ -f "$LD/$lane.conf" ] || {
  echo "$(date -u +%FT%TZ) run-lane: no conf for lane $lane at $LD/$lane.conf; not starting" >> "$LD/$lane.log"
  exit 1
}
source "$LD/$lane.conf"
# fleet-ccfq: IMPL_MODEL (written by lanes.sh spawn for reviewer lanes) is the implementer's model this
# reviewer must never share a family with. Exported so every re-pick below and every child process
# (including lane-host's failover path, which re-reads the conf itself) can apply the same exclusion.
if [ -n "${IMPL_MODEL:-}" ]; then export FLEET_IMPL_MODEL="$IMPL_MODEL"; fi
# A lane must have a role prompt: roles/<ROLE>.md. Fail closed rather than run a lane on common.md alone,
# which silently drops every role rule (and is what a typo in `lanes.sh spawn ... <role>` would cause).
[ -f "$HOME/fleet/roles/${ROLE:-}.md" ] || { echo "$(date -u +%FT%TZ) run-lane: no roles/${ROLE:-<unset>}.md; not starting $lane" >> "$LD/$lane.log"; exit 1; }
# Empty MODEL => the role's rotation (fleet.conf FLEET_ROTATION_*, remote/pick-model.sh), sticky in
# <lane>.model; lane-host rewrites that file when it fails a lane over to another provider.
# ask_src records WHICH of those three happened, because they are different facts: an explicit model named at
# spawn, the pointer carried over from the last start, and a rotation re-pick are not the same ask, and an audit
# that cannot tell them apart cannot say who asked for what (fleet-kf7u).
ask_src=spawn
# ... and a RESTART of a lane whose conf names an explicit model is not a spawn: <lane>.conf keeps MODEL set, so
# the block below never runs again and every restart would be recorded as an initial spawn (review P2, measured).
# <lane>.started is written at the END of a successful boot, so its presence means this lane has started before.
[ -f "$LD/$lane.started" ] && ask_src=explicit
# MODEL POLICY (fleet.conf FLEET_MODEL_ONLY/DENY, Paul 2026-10-19): an explicit model the fleet no longer runs
# (e.g. a conf written before zai/glm-5.3 was dropped) falls back to the role's rotation instead of starting.
_mp="$(dirname "${BASH_SOURCE[0]}")/model-policy.sh"; [ -f "$_mp" ] || _mp="$HOME/fleet/remote/model-policy.sh"
source "$_mp" 2>/dev/null || model_allowed() { return 0; }
if [ -n "${MODEL:-}" ] && ! model_allowed "$MODEL"; then
  echo "$(date -u +%FT%TZ) run-lane: $lane conf names $MODEL, which the model policy disallows; using the role rotation" >> "$LD/$lane.log"
  MODEL=""
fi
if [ -z "${MODEL:-}" ]; then
  MODEL=$(cat "$LD/$lane.model" 2>/dev/null)
  model_allowed "${MODEL:-x/x}" || MODEL=""
  # A reused reviewer lane may have a sticky pick from a different assignment.
  if [[ ${ROLE:-} = reviewer && -n ${FLEET_IMPL_MODEL:-} && ${MODEL%%/*} = "${FLEET_IMPL_MODEL%%/*}" ]]; then
    MODEL=""
  fi
  # A strictly pinned role (FLEET_ROTATION_PIN_STRICT) re-picks on every start, so it returns to its first choice
  # once a cooldown that moved it has passed.
  case " ${FLEET_ROTATION_PIN_STRICT:-} " in *" ${ROLE:-} "*) MODEL="";; esac
  ask_src=sticky
  # re-pick if: no pick yet, its provider is cooling down, or it isn't registered on this VM (fleet-2yo)
  if [ -z "$MODEL" ] || jq -e --arg p "${MODEL%%/*}" --arg now "$(date -u +%FT%TZ)" '(.[$p] // "") > $now' "$HOME/.fleet/model-cooldown.json" >/dev/null 2>&1 \
     || { [ -s "$HOME/.fleet/model-windows.json" ] && ! jq -e --arg m "$MODEL" 'has($m)' "$HOME/.fleet/model-windows.json" >/dev/null 2>&1; }; then
    # fleet-ccfq: a reviewer re-pick must exclude the implementer's family (IMPL_MODEL from the conf,
    # resolved at spawn; exported above) and fail closed when the rotation cannot avoid it - the same rule
    # lanes.sh spawn enforces at creation. An absent IMPL_MODEL proceeds unguarded (the verdict-time
    # provenance check, fleet-ry7m, is the backstop), which is today's behavior.
    if [ "${ROLE:-}" = reviewer ] && [ -n "${FLEET_IMPL_MODEL:-}" ]; then
      if ! MODEL=$(FLEET_IMPL_MODEL="$FLEET_IMPL_MODEL" bash "${FLEET_PICK_MODEL_OVERRIDE:-$HOME/fleet/remote/pick-model.sh}" "$ROLE" "$lane"); then
        echo "$(date -u +%FT%TZ) run-lane: reviewer $lane cannot start: the rotation has no model outside the implementer's family (implementer $FLEET_IMPL_MODEL); set an explicit cross-family MODEL in $LD/$lane.conf (fleet-ccfq)" >> "$LD/$lane.log"
        exit 1
      fi
      ask_src=rotation
    else
      MODEL=$(bash "${FLEET_PICK_MODEL_OVERRIDE:-$HOME/fleet/remote/pick-model.sh}" "$ROLE" "$lane")
      ask_src=rotation
    fi
  fi
fi
# RECORD THE ASK APPEND-ONLY, BEFORE the pointer is overwritten (fleet-kf7u). <lane>.model is a MUTABLE POINTER:
# this line and lane-host's failover both rewrite it, destroying what was asked, so asked-vs-actual cannot be
# reconstructed from it afterwards. A failure here must not stop a lane from starting - and it must not be SILENT
# either, which is why the warning goes to $LD/<lane>.log, where an operator actually looks: the systemd unit
# sends stderr to journald, which no operational tool reads for lane errors, and the SDK host discards the stderr
# of a zero exit (fleet-kf7u review P1, measured). The lane still starts, with a banner in its own log.
if ! bash "${FLEET_ASK_RECORD_OVERRIDE:-$HOME/fleet/bin/fleet-ask-record}" "$lane" "$MODEL" "$ask_src" >>"$LD/$lane.log" 2>&1; then
  echo "$(date -u +%FT%TZ) run-lane: WARNING: the ask for $lane (model '$MODEL', source $ask_src) was NOT recorded; asked-vs-actual for this start cannot be audited" >> "$LD/$lane.log"
fi
echo "$MODEL" > "$LD/$lane.model"
case $ROLE in
  hub) FLEET_ROTATION="$FLEET_ROTATION_HUB" ;;
  coord) FLEET_ROTATION="$FLEET_ROTATION_COORD" ;;
  merger) FLEET_ROTATION="$FLEET_ROTATION_MERGER" ;;
  reviewer) FLEET_ROTATION="$FLEET_ROTATION_REVIEWER" ;;
  architect) FLEET_ROTATION="$FLEET_ROTATION_ARCHITECT" ;;
  designer) FLEET_ROTATION="$FLEET_ROTATION_DESIGNER" ;;
  *) FLEET_ROTATION="$FLEET_ROTATION_IMPL" ;;
esac
export FLEET_ROTATION
case $ROLE in hub) TH=$FLEET_THINKING_HUB;; coord) TH=$FLEET_THINKING_COORD;; merger) TH=$FLEET_THINKING_MERGER;; reviewer) TH=$FLEET_THINKING_REVIEWER;; architect) TH=$FLEET_THINKING_ARCHITECT;; designer) TH=$FLEET_THINKING_DESIGNER;; *) tv="FLEET_THINKING_$(echo "$ROLE" | tr 'a-z-' 'A-Z_')"; TH=${!tv:-$FLEET_THINKING_IMPL};; esac
export FLEET_MODEL=$MODEL FLEET_MODEL_POOL FLEET_MIN_PARALLEL FLEET_MAX_LANES FLEET_HEAVY_SLOTS
export FLEET_VM=$VM FLEET_VM_NAME=$VM FLEET_LANE=$lane FLEET_ROLE=$ROLE FLEET_WORKDIR=$WORKDIR BEADS_ACTOR="$VM-$lane"
# fleet-vor5: this line is WHY a lane's bd is not the pinned one, and the difference is intentional. The factory
# pin names the upstream binary at ~/.local/bin/bd because the SANDBOX resolves that one - remote/factory-
# nightly.sh strips $HOME/fleet/bin from PATH on purpose, since ~/fleet/bin/pi breaks engine auth and
# agents/lib/sandbox.py authenticates every PATH resolution of a pinned tool, so a second differing copy on PATH
# fails the nightly closed. Here the order is the whole point: a lane gets the 12,800-byte shim (serialising bd
# against the embedded Dolt DB) while the pin describes the upstream. Do not "reconcile" the two by moving the
# shim to ~/.local/bin - the shim's real=$HOME/.local/bin/bd would then reference itself, and its non-reentrant
# flock -w 300 would make every station call block five minutes and fail (fleet-vor5, measured).
export PATH="$HOME/fleet/bin:$HOME/.local/bin:$PATH"
export GIT_EDITOR=true GIT_SEQUENCE_EDITOR=true GIT_MERGE_AUTOEDIT=no GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat PAGER=cat EDITOR=true VISUAL=true

if [ "$VM" = "$FLEET_HUB" ] && [ "$lane" = coord ]; then export CHAOS_RELAY_PROFILE=default   # the ONE relay owner
else export CHAOS_RELAY_PROFILE="no-relay-$VM-$lane"; fi                                          # silent, never collides

# Stable session id per lane so a crash/restart resumes the same conversation.
if [ ! -s "$LD/$lane.sid" ]; then
  h=$(printf '%s' "fleet:$VM:$lane:$(stat -c %Y "$LD/$lane.conf")" | md5sum)
  echo "${h:0:8}-${h:8:4}-${h:12:4}-${h:16:4}-${h:20:12}" > "$LD/$lane.sid"
fi
SID=$(cat "$LD/$lane.sid")      # delete this file to give the lane a fresh conversation

# Render role prompt: common rules + role file, with env vars substituted.
PROMPT="$LD/$lane.prompt.md"
export FLEET_HUB FLEET_PROJECT=$P FLEET_BEAD=${BEAD:-} FLEET_REPO=$(cat "$HOME/.fleet/repo" 2>/dev/null) FLEET_DEFAULT_BRANCH=$(cat "$HOME/.fleet/default-branch" 2>/dev/null || echo main)
# FLEET_MODE=lean (per VM, local.conf; project-vm): the repo's AGENTS.md is the process. The lane
# runs IN its worktree, so pi loads the repo's AGENTS.md itself, and the fleet adds only roles/lean/header.md plus a
# short job (roles/lean/<role>.md, or sweep.md + the role's domain file for scheduled passes). The full mode gave
# every lane ~30 KB of fleet rules AND, because it ran in ~/journal, the journal's 57 KB AGENTS.md instead of the
# repo's: lanes never saw the repo's process unless they went looking.
FLEET_MODE=${FLEET_MODE:-full}; export FLEET_MODE
if [ "$FLEET_MODE" = lean ]; then
  L="$HOME/fleet/roles/lean"
  if [ -f "$L/$ROLE.md" ] && ! [[ ${BEAD:-} == review:* ]]; then lean_files=("$L/header.md" "$L/$ROLE.md")
  else lean_files=("$L/header.md" "$L/sweep.md" "$HOME/fleet/roles/$ROLE.md"); fi
  cat "${lean_files[@]}" | envsubst '$FLEET_VM $FLEET_LANE $FLEET_ROLE $FLEET_WORKDIR $FLEET_HUB $FLEET_PROJECT $FLEET_BEAD $FLEET_REPO $FLEET_DEFAULT_BRANCH' > "$PROMPT"
  [[ ${BEAD:-} == review:* ]] && [ -f "$HOME/.fleet/reviews/${BEAD#review:}.md" ] && { printf '\n\n## Your brief\n'; cat "$HOME/.fleet/reviews/${BEAD#review:}.md"; } >> "$PROMPT"
else
cat "$HOME/fleet/roles/common.md" "$HOME/fleet/roles/$ROLE.md" | envsubst '$FLEET_MIN_PARALLEL $FLEET_MAX_LANES $FLEET_MODEL $FLEET_MODEL_POOL $FLEET_VM $FLEET_LANE $FLEET_ROLE $FLEET_WORKDIR $FLEET_HUB $FLEET_PROJECT $FLEET_BEAD $FLEET_REPO $FLEET_DEFAULT_BRANCH' > "$PROMPT"
fi
# FLEET_BEADS=off (per VM, local.conf; project-vm): GitHub is the only tracker. The overlay goes
# LAST so it overrides every bd instruction in common.md and the role file; bin/bd refuses on such a VM.
export FLEET_BEADS=${FLEET_BEADS:-on}
[ "$FLEET_BEADS" = off ] && [ "$FLEET_MODE" != lean ] && cat "$HOME/fleet/roles/overlays/no-beads.md" >> "$PROMPT"

# Pre-flight hydration (fleet-ej0xy): reduce work-pickup latency by supplying bead and repo status upfront
if [ -n "${BEAD:-}" ] && [ "${FLEET_HYDRATE_CONTEXT:-1}" != "0" ]; then
  hydrate=""
  if [[ $BEAD =~ ^(gh|pr)#([0-9]+)$ ]]; then
    b_show=$(GH_HOST=github.int.exe.xyz timeout 10 gh issue view "${BASH_REMATCH[2]}" -R "${FLEET_REPO:-}" 2>/dev/null | head -60 || true)
    [ -n "$b_show" ] && hydrate+="### GitHub #${BASH_REMATCH[2]}"$'\n'"$b_show"$'\n\n'
  elif [ "$FLEET_BEADS" != off ] && command -v bd >/dev/null 2>&1; then
    b_show=$(timeout 5 bd show "$BEAD" 2>/dev/null || true)
    [ -n "$b_show" ] && hydrate+="### Bead Details ($BEAD)"$'\n'"$b_show"$'\n\n'
  fi
  if [ -d "${WORKDIR:-}" ] && git -C "$WORKDIR" rev-parse --git-dir >/dev/null 2>&1; then
    g_status=$(timeout 5 git -C "$WORKDIR" status -s 2>/dev/null | head -30 || true)
    [ -n "$g_status" ] && hydrate+="### Git Status"$'\n'"$g_status"$'\n\n'
    g_log=$(timeout 5 git -C "$WORKDIR" log -n 5 --oneline 2>/dev/null || true)
    [ -n "$g_log" ] && hydrate+="### Recent Commits"$'\n'"$g_log"$'\n\n'
    if [ "${ROLE:-}" = "reviewer" ]; then
      def_br="${FLEET_DEFAULT_BRANCH:-main}"
      r_diff=$(timeout 5 git -C "$WORKDIR" diff --stat "origin/${def_br}...HEAD" 2>/dev/null || true)
      [ -n "$r_diff" ] && hydrate+="### Diff Stat (origin/${def_br}...HEAD)"$'\n'"$r_diff"$'\n\n'
      if command -v fleet-check >/dev/null 2>&1; then
        r_gate=$(timeout 5 fleet-check --status --fast HEAD --repo "$WORKDIR" 2>/dev/null || true)
        [ -n "$r_gate" ] && hydrate+="### Fast Gate Status"$'\n'"$r_gate"$'\n\n'
      fi
    fi
  fi
  if [ -n "$hydrate" ]; then
    # TOTAL cap, not per line: `cut -c` bounds each LINE, so a worktree mid-checkout (`git status` listing every
    # file as deleted) put 571 KB into a project-vm lane's system prompt, sent with every request (2026-12-12).
    bounded_hydrate=$(printf '%s' "$hydrate" | head -c 6000)
    printf '\n\n## Pre-Hydrated Context for %s\n%s\n' "$BEAD" "$bounded_hydrate" >> "$PROMPT"
  fi
  # Fleet v2 Phase 2B: build a deterministic Context Pack (<=16KB) for lean implementers before turn 1
  if [ "$FLEET_MODE" = lean ] && [ "${ROLE:-}" = implementer ] && [ -d "${WORKDIR:-}" ] && [ -f "$HOME/fleet/remote/context-pack.mjs" ] && command -v node >/dev/null 2>&1; then
    cp_out="$HOME/.fleet/context/$lane.md"
    mkdir -p "$HOME/.fleet/context"
    if timeout 10 node "$HOME/fleet/remote/context-pack.mjs" "$WORKDIR" "${BEAD:-Task}" "${b_show:-}" > "$cp_out.tmp" 2>/dev/null && [ -s "$cp_out.tmp" ]; then
      mv "$cp_out.tmp" "$cp_out"
      export FLEET_CONTEXT_PACK="$cp_out"
      printf '\n\n## Deterministic Context Pack\nRead `%s` first for milestone context, referenced file symbol outlines, and repo workflow invariants.\n' "$cp_out" >> "$PROMPT"
    else
      rm -f "$cp_out.tmp"
    fi
  fi
fi

LANE_CWD="$HOME/journal"; [ "$FLEET_MODE" = lean ] && [ -d "${WORKDIR:-}" ] && LANE_CWD=$WORKDIR
export FLEET_LANE_CWD=$LANE_CWD
cd "$LANE_CWD"
# Preflight: never start a lane on a fallback model. Check the cached model list first (pi-config.sh
# writes it); `pi --list-models` runs every provider's auth check (e.g. `claude auth status`) and takes
# >60 s on a CPU-starved VM, which once left web-uplift's merger looping here for hours. Fail open after
# ~6 min: a lane on the right model a bit late beats a lane that never starts.
for i in $(seq 1 6); do
  jq -e --arg m "$MODEL" 'has($m)' "$HOME/.fleet/model-windows.json" >/dev/null 2>&1 && break
  grep -qx "$MODEL" <<<"$(timeout -k 15 240 pi --list-models "${MODEL#*/}" 2>/dev/null | awk '{print $1"/"$2}')" && break
  echo "$(date -u +%FT%TZ) waiting for model $MODEL to be available ($i/6)" >> "$LD/$lane.log"; sleep 30
done
# A MUSE MODEL NEEDS THE CLI AND THE CREDENTIAL, NOT JUST A REGISTRATION (fleet-msp, measured 2026-10-12).
# The provider lists `muse-msp/*` from a static catalog even when the `muse` binary is absent, so the checks above
# pass on a VM that cannot run a single turn. pi-config.sh withholds the rows for exactly that reason (see the
# comment there); this is the second gate, for a lane spawned with an EXPLICIT muse model, where nothing upstream
# filtered anything. Fail closed, naming both facts: starting anyway would run a DIFFERENT model than the one the
# lane's record, .model pointer and bead provenance all claim.
case "${MODEL:-}" in
  muse-msp/*)
    muse_why=""
    command -v muse >/dev/null 2>&1 || [ -x "$HOME/.local/bin/muse" ] || muse_why="the muse CLI is not on this VM (bash ~/fleet/remote/muse.sh install)"
    if [ -z "$muse_why" ] && [ -z "${META_API_KEY:-}" ]; then
      jq -e '(.providers.meta.api_key // "") != ""' "$HOME/.config/muse/auth.json" >/dev/null 2>&1 \
        || muse_why="no Muse credential at ~/.config/muse/auth.json (hub brokers it: fleet auth-push)"
    fi
    if [ -n "$muse_why" ]; then
      echo "$(date -u +%FT%TZ) run-lane: refusing to start $lane on $MODEL: $muse_why" >> "$LD/$lane.log"
      exit 1
    fi
    ;;
esac
[ -f "$LD/$lane.stop" ] && exit 0
if [ -f "$LD/$lane.started" ]; then
  reason=""
  [ -f "$LD/$lane.reason" ] && reason=$(cat "$LD/$lane.reason" 2>/dev/null)
  reason="${reason#"${reason%%[![:space:]]*}"}"
  reason="${reason%"${reason##*[![:space:]]}"}"
  [ -n "$reason" ] || reason="restart reason not recorded"
  rm -f "$LD/$lane.reason"
  msg="[fleet] Lane $VM-$lane restarted at $(date -u +%FT%TZ). Reason: $reason. Do not guess other reasons. Re-read your role, check bd for your claimed work and any pending fleet-link/intercom messages, then carry on."
  [ "$FLEET_MODE" = lean ] && msg="[fleet] Lane $VM-$lane restarted at $(date -u +%FT%TZ) ($reason). Check GitHub for where your job stands (your issue/PR, its comments, your branch) and carry on."
  [ "${FLEET_BEADS:-on}" = off ] && msg="${msg/check bd for your claimed work/check GitHub for your claimed issues and open PRs (no beads on this VM)}"
else
  msg="[fleet] You are lane $VM-$lane (role: $ROLE). Boot now: follow the 'On boot' steps in your role prompt."
  [ "$FLEET_MODE" = lean ] && msg="[fleet] You are lane $VM-$lane (role: $ROLE). Start on your job now (your prompt says what it is)."
  if [ -f "$LD/$lane.fresh" ]; then
    [ "$FLEET_MODE" = lean ] && msg="$msg This is a FRESH session ($(cat "$LD/$lane.fresh")): recover where your job stands from GitHub (issue, PR, comments) and your worktree (git status, git log -5)." || msg="$msg This is a FRESH session ($(cat "$LD/$lane.fresh")); your previous conversation is gone on purpose. Recover your state from the record: bd list --assignee $VM-$lane (and --status in_progress), read the comments on those beads, check your worktree (git status, git log -5) and fleet/* branch, then carry on where the beads say you were. If a bead's last comment doesn't tell you enough to continue, that's a lesson: keep bead comments current enough to resume from."
    rm -f "$LD/$lane.fresh"
  fi
  touch "$LD/$lane.started"
fi
# fleet-omee: ensure restarted or booting lanes know current hold state so they never assume an expired hold
hold_mode="off"
hold_detail=" (no hold active; any earlier hold in your history is expired or lifted)"
if [ -f "$HOME/.fleet/hold" ]; then
  h_mode=$(jq -r '.mode // "off"' "$HOME/.fleet/hold" 2>/dev/null || echo off)
  h_until=$(jq -r '.until // empty' "$HOME/.fleet/hold" 2>/dev/null || echo "")
  if [ "$h_mode" != "off" ] && [ -n "$h_until" ]; then
    until_s=$(date -d "$h_until" +%s 2>/dev/null || echo 0)
    now_s=$(date +%s)
    if [ "$until_s" -gt "$now_s" ]; then
      hold_mode="$h_mode"
      hold_detail=" (active until $h_until: $(jq -r '.reason // "no reason"' "$HOME/.fleet/hold" 2>/dev/null))"
    fi
  elif [ "$h_mode" != "off" ]; then
    hold_mode="$h_mode"
    hold_detail=" (active: $(jq -r '.reason // "no reason"' "$HOME/.fleet/hold" 2>/dev/null))"
  fi
fi
msg="$msg Current hold state: $hold_mode$hold_detail."
echo "$(date -u +%FT%TZ) start $lane sid=$SID model=$MODEL (headless rpc)" >> "$LD/$lane.log"
export LANE_MSG="$msg"
# Extensions per role, measured 2026-10-06 (print-mode startup CPU: 0.8 s bare, 4.4 s with every package):
#  - every lane: pi-subagents + the subscription providers (claude-code, kimi-code) its models need
#  - implementers add mcp + autoresearch; ONLY the hub coord adds pi-chaos-relay (Paul's Telegram relay)
#  - NOT loaded: pi-intercom (lanes take messages on lane-host's socket; same-VM messages use fleet-send, so
#    no per-VM tsx broker), pi-beads-extension (ran `bd prime` before EVERY prompt and a bd refresh after
#    every turn, 2-10 s CPU each on a starved VM, and appended 7.5 KB to the system prompt; the role
#    prompts already cover bd), exe-dev (it only adds exe-dev-* models, which lanes must not use).
N="$HOME/.pi/agent/npm/node_modules"; EXT=(--no-extensions)
add_ext() { for e in "$@"; do [ -e "$e" ] && EXT+=(-e "$e"); done; }
# pi-muse-msp registers the `muse-msp` provider: the client half of Muse's MSP session host (`muse serve`).
# Loaded for EVERY lane because the rotation can pick a muse model for any role (fleet.conf FLEET_ROTATION_IMPL)
# and a provider that is only loaded for some roles turns "the model is unavailable" into "the rotation is
# broken" - the failure lands on whoever draws the model, not on whoever wired it. It is cheap when unused:
# the `muse serve` host is spawned LAZILY, on the first turn that actually targets a muse model, and the
# provider lists a static catalog until then (measured on the hub 2026-10-12: `pi --list-models` with the
# extension loaded is ~1 s and spawns nothing).
# 2026-12-12 (fleet-tuss0): no longer lazy since pi 1.10 - the provider starts `muse serve` with the session, and
# on project-vm that held coord's restart 2-3 min. So: only lanes whose model or rotation can draw a muse model.
add_ext "$N/pi-subagents" "$N/pi-claude-code-provider" "$N/pi-provider-kimi-code"
case "$MODEL $FLEET_ROTATION" in *muse*) add_ext "$N/pi-muse-msp" ;; esac
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
[ -f "$HERE/remote/subagent-guard.mjs" ] && add_ext "$HERE/remote/subagent-guard.mjs" || add_ext "$HOME/fleet/remote/subagent-guard.mjs"
[ "$ROLE" = implementer ] && add_ext "$N/pi-mcp-adapter" "$N/pi-autoresearch"
[ "$VM" = "$FLEET_HUB" ] && [ "$lane" = coord ] && add_ext "$N/pi-chaos-relay"
export FLEET_PI_EXT="${EXT[*]}"
# SDK host mode (sdk-host/host.mjs): print everything the host needs to create this lane's session in
# its own process, instead of starting a pi process. Same model pick, prompt, boot/restart message.
if [ -n "${FLEET_PREPARE_JSON:-}" ]; then
  exts=(); for ((i=0; i<${#EXT[@]}; i++)); do [ "${EXT[$i]}" = -e ] && exts+=("${EXT[$((i+1))]}"); done
  env -0 | jq -c -Rs --arg lane "$lane" --arg sid "$SID" --arg model "$MODEL" --arg th "${THINKING:-$TH}" --arg prompt "$PROMPT" \
    --arg name "$VM-$lane" --arg msg "$msg" --arg role "$ROLE" --args '{lane:$lane, sid:$sid, model:$model, thinking:$th, prompt:$prompt, name:$name, msg:$msg, role:$role, exts:$ARGS.positional,
      env:(split("\u0000") | map(select(length>0) | capture("^(?<k>[^=]*)=(?<v>.*)$"; "s")) | map({(.k):.v}) | add)}' "${exts[@]}"
  exit 0
fi
# Fleet v2 Phase 2B: honor pluggable FLEET_RUNNER / FLEET_RUNNER_<ROLE> for non-pi harnesses
role_upper=$(printf '%s' "${ROLE:-implementer}" | tr '[:lower:]-' '[:upper:]_')
role_runner_var="FLEET_RUNNER_${role_upper}"
RUNNER_CHOICE="${!role_runner_var:-${FLEET_RUNNER:-pi-rpc}}"
case "$RUNNER_CHOICE" in
  codex-cli|claude-code|gemini-cli)
    echo "$(date -u +%FT%TZ) start $lane runner=$RUNNER_CHOICE model=$MODEL" >> "$LD/$lane.log"
    exec node "$HOME/fleet/remote/runner-host.mjs" "$lane" "$RUNNER_CHOICE"
    ;;
esac
exec node "$HOME/fleet/remote/lane-host.mjs" "$lane" -- "${EXT[@]}" --approve --name "$VM-$lane" --session-id "$SID" --model "$MODEL" --thinking "${THINKING:-$TH}" --append-system-prompt "$PROMPT"

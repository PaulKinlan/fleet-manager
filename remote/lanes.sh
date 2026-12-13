#!/usr/bin/env bash
# lanes.sh — manage the pi lanes on this VM: one headless systemd service per lane (fleet-lane@<lane>).
#   Watch a lane: lanes.sh tail <lane>   (follows only from a terminal; a lane gets a bounded print)
#   Read a lane:  lanes.sh log <lane> [n] (last n lines, never follows - the safe one for lanes)
#   lanes.sh start [lane...]          start the default lanes (or the named ones)
#   lanes.sh spawn <name> [model] <bead-id|none> [role]
#                                     new lane in its own worktree on branch fleet/<name>.
#                                     role is one of implementer (default), reviewer, architect, designer, founder
#                                     (roles/<role>.md); non-implementer roles are capped separately.
#   lanes.sh stop <lane>              stop a lane (keeps its worktree + session)
#   lanes.sh retire <lane>            stop + remove its worktree if clean and merged
#   lanes.sh restart <lane> [reason]  restart a lane (pi resumes the same session; reason is told to the lane)
#   lanes.sh fresh <lane> [reason]    restart the lane on a NEW session (state recovered from beads)
#   lanes.sh list                     lanes with role/model/state (a checkout that is gone or broken is
#                                     marked at the end of the line: [checkout-missing], [checkout-broken])
#   lanes.sh check                    report lanes whose checkout the deploy temp path leaked into, and
#                                     a leaked FLEET_VM/FLEET_PROJECT in ~/.fleet/env; exit 1 if any (fleet-1djm)
#   lanes.sh running <lane>           check if lane is running (exit 0) or stopped/parked (exit 1)
set -uo pipefail
source "$HOME/fleet/fleet.conf"; [ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf"
# ~/.fleet/env is sourced, so a value carrying a command substitution is EVALUATED rather than merely stored
# (fleet-xkvx). The guard lives in remote/fleet-env.sh so this file and run-lane.sh cannot drift apart; it is the
# read side of the write-time refusal in remote/provision.sh, and it is what lets `lanes.sh check` run on a VM
# that already carries such a value - an audit must not fire the thing it audits.
FLEET_ENV_LIB="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/fleet-env.sh"
[ -r "$FLEET_ENV_LIB" ] || FLEET_ENV_LIB="$HOME/fleet/remote/fleet-env.sh"   # e.g. when this script is run from
#                                                                            an override path in the test harness
# shellcheck source=remote/fleet-env.sh
[ -r "$FLEET_ENV_LIB" ] && . "$FLEET_ENV_LIB" && fleet_env_source
VM=${FLEET_VM:-$(hostname -s)}; P=${FLEET_PROJECT:-$VM}
# The project checkout for worktrees/branches. On a project VM that is ~/<project>; on the hub the repo
# this fleet actually works in is the fleet tooling checkout (~/fleet), because the hub was provisioned
# with no project repo of its own (fleet-u3rn: FLEET_PROJECT=fleet-manager but ~/fleet-manager does not
# exist, so every spawn on the hub died at the worktree step and no lane could be started here).
repo_dir() {
  local d="${FLEET_REPO_DIR:-$HOME/$P}"
  [ -d "$d/.git" ] || [ -e "$d/HEAD" ] || d="$HOME/$P"
  if [ ! -d "$d/.git" ] && [ ! -e "$d/HEAD" ] && [ "$VM" = "${FLEET_HUB:-}" ] && [ -d "$HOME/fleet/.git" ]; then d="$HOME/fleet"; fi
  printf '%s' "$d"
}
LD="$HOME/.fleet/lanes"; mkdir -p "$LD"
unit() { echo "fleet-lane@$1.service"; }

is_hub() { [ "$VM" = "$FLEET_HUB" ]; }

write_conf() { # lane role model workdir [bead] [impl-model] [impl-unresolved]
  # IMPL_MODEL records the implementer's model a REVIEWER was guarded against at spawn (fleet-ccfq): the
  # conf keeps MODEL empty for rotation lanes (cooldown and failover semantics live in run-lane.sh), and
  # run-lane.sh + lane-host.mjs re-apply the family exclusion on every re-pick using this field.
  # IMPL_UNRESOLVED is the reason the owner could NOT be resolved, or empty when it was (fleet-idjsf):
  # without it an unguarded reviewer and a guarded one carry the SAME state (`IMPL_MODEL=''`), so a
  # same-family review is invisible from the lane's own record until the reviewer volunteers it.
  printf 'ROLE=%q\nMODEL=%q\nWORKDIR=%q\nBEAD=%q\nIMPL_MODEL=%q\nIMPL_UNRESOLVED=%q\n' "$2" "$3" "$4" "${5:-}" "${6:-}" "${7:-}" > "$LD/$1.conf"
}

observed_model() { # observed_model <lane> -> the model the lane is actually RUNNING on, if anything records it
  # fleet-nwjy: <lane>.model is a MUTABLE POINTER, not an observation. run-lane.sh writes the model it ASKED
  # for, the runtime rewrites it when it fails a lane over, and a rotation spawn (`spawn <lane> "" ...`) never
  # writes one at all while the lane still starts on a real model - so a reader that wants the model a lane
  # RUNS ON cannot use it, and must not be shown it unlabelled. Measured 2026-10-15: a reviewer lane started -
  # and ran - on openai-codex/gpt-6-sol was listed as deepseek/deepseek-flash, the implementer's own family,
  # and that one stale word inverted a live review-family decision.
  #
  # Two records DO describe the run, in this order of authority:
  #   1. <lane>.state.json .model - the runtime host's own view of the model in use.
  #   2. the newest `start <lane> sid=... model=<X>` line in <lane>.log - what the lane booted with.
  # Everything else (<lane>.model, the conf's MODEL, <lane>.asks.jsonl) is an ASK, which is a different fact.
  local lane=$1 m=""
  if [ -s "$LD/$lane.state.json" ]; then
    m=$(jq -r '.model // empty' "$LD/$lane.state.json" 2>/dev/null || true)
    [ -n "$m" ] && { printf '%s' "$m"; return 0; }
  fi
  if [ -s "$LD/$lane.log" ]; then
    m=$(sed -n 's/.*[[:space:]]start '"$lane"' sid=[^ ]* model=\([^ ]*\).*/\1/p' "$LD/$lane.log" 2>/dev/null | tail -1)
    [ -n "$m" ] && { printf '%s' "$m"; return 0; }
  fi
  return 1
}

model_cooldown_until() {
  local m=$1
  [ -z "$m" ] && return 1
  local cd="${FLEET_COOLDOWN_FILE:-$HOME/.fleet/model-cooldown.json}"
  [ -f "$cd" ] || return 1
  local p="${m%%/*}"
  local now
  now=$(date -u +%FT%TZ)
  jq -r --arg p "$p" --arg now "$now" 'if (.[$p] // "") > $now then .[$p] else empty end' "$cd" 2>/dev/null
}

admit_worktree() {
  [ -d "$1" ] && return 0
  local used
  used=$(df -Pk "$HOME" | awk 'NR==2 {sub(/%$/, "", $5); print $5}')
  [[ $used =~ ^[0-9]+$ ]] && ((used < 85)) && return 0
  echo "new worktree paused: disk ${used:-unknown}% (limit 85%)" >&2
  return 1
}
default_conf() {
  local lane=$1 dflt; dflt=$(cat "$HOME/.fleet/default-branch" 2>/dev/null || echo main)
  case $lane in
    coord) if is_hub; then write_conf coord hub "" "$HOME/journal"
           else write_conf coord coord "" "$HOME/$P"; fi ;;
    merger)
      local wt="$HOME/worktrees/$P-merger"; local R; R=$(repo_dir)
      admit_worktree "$wt" || return 1
      [ -d "$wt" ] || git -C "$R" worktree add -q --detach "$wt" "refs/remotes/origin/$dflt" 2>/dev/null || true
      write_conf merger merger "" "$wt" ;;
    pr-steward|planner|triager|qa|ops|deps|docs)   # GitHub stewardship lanes: own detached worktree (reproductions, PR checkouts)
      local wt="$HOME/worktrees/$P-$lane"; local R; R=$(repo_dir)
      admit_worktree "$wt" || return 1
      [ -d "$wt" ] || git -C "$R" worktree add -q --detach "$wt" "refs/remotes/origin/$dflt" 2>/dev/null || true
      write_conf "$lane" "$lane" "" "$wt" ;;
  esac
}

# Two hosting modes (remote/lane-mode.sh): "rpc" = a systemd unit + pi process per lane; "sdk" = all lanes
# in one process (fleet-sdk-host), driven over ~/.fleet/sdk-host.sock.
MODE=$(cat "$HOME/.fleet/lane-mode" 2>/dev/null || echo rpc)
# Do NOT pass nc -N: it half-closes the socket after the request. Node's default net server then
# closes its side before an asynchronous SDK start can reply. The empty reply used to be treated as
# a failed start and spawn_failed deleted the conf while run-lane was still preparing (fleet-dgi7g).
# With nc -U, the client waits for the host's explicit c.end(reply) instead.
host() { jq -nc --arg c "$1" --arg l "$2" --arg r "${3:-}" '{cmd:$c,lane:$l,reason:$r}' | timeout -k 2 "${FLEET_HOST_TIMEOUT:-660}" nc -U "$HOME/.fleet/sdk-host.sock" | jq -r '.out | if type=="string" then . else tostring end'; }
sock_live() {
  local sock=$1
  [ -S "$sock" ] || return 1
  if command -v nc >/dev/null 2>&1; then
    local rc=0
    timeout 1 nc -z -U "$sock" 2>/dev/null || rc=$?
    # 0 = connected, 124 = timeout (listener alive with saturated backlog)
    if [ "$rc" -eq 0 ] || [ "$rc" -eq 124 ]; then
      return 0
    fi
  fi
  python3 -c 'import socket, sys, errno
s = socket.socket(socket.AF_UNIX)
s.settimeout(0.5)
try:
    s.connect(sys.argv[1])
    sys.exit(0)
except OSError as e:
    if e.errno in (errno.EAGAIN, errno.EWOULDBLOCK, errno.EINPROGRESS, errno.ETIMEDOUT) or isinstance(e, socket.timeout):
        sys.exit(0)
    sys.exit(1)' "$sock" 2>/dev/null
}
win_exists() {   # name kept for compatibility: is this lane running?
  [ -f "$LD/$1.stop" ] && return 1
  if [ "$MODE" = sdk ]; then
    # A retired or stopped lane's state.json has host_pid null, and `jq '.host_pid // 0'` turns that into 0 -
    # and `kill -0 0` SUCCEEDS, because 0 means "every process in the caller's group". So a stopped
    # lane reported running and counted against FLEET_MAX_LANES until its state.json was deleted by
    # hand (found by chrome-platform-showcase, 2026-10-08). Guard the pid as a non-zero number > 1
    # and verify the active lane socket is listening (fleet-1jny).
    local st="$LD/$1.state.json" pid
    [ -f "$st" ] || return 1
    [ "$(jq -r '.host // ""' "$st")" = sdk ] || return 1
    pid=$(jq -r '.host_pid // empty' "$st")
    case "$pid" in ''|*[!0-9]*) return 1;; esac
    [ "$pid" -gt 1 ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    sock_live "$LD/$1.sock" || return 1
  else
    systemctl is-active -q "$(unit "$1")" && sock_live "$LD/$1.sock"
  fi
}

durable_value_problem() {   # <mode: name|path> <value> -> reason, or "" when the value is fine
  # The deploy writes its project name into files that OUTLIVE it, and one of them - ~/.fleet/env - is SOURCED
  # by every lane. So a value carrying a command substitution is not merely stored, it is EVALUATED on every
  # source: fleet-xkvx reads `export FLEET_VM=/tmp/tmpz8015oes/repo$(touch-injected)`. Nothing we write
  # legitimately contains those characters, in a name or a path, so they are reported for both modes.
  case "$2" in
    *'$('*|*'`'*)  printf 'carries a command substitution, which EXECUTES every time the file is sourced'; return 0 ;;
  esac
  # $HOME is a LITERAL template in the paths hub-setup.sh writes (FLEET_PROJECT_DIR=\$HOME/fleet, expanded when
  # the file is sourced - exactly as its author intends), so it is not a metacharacter finding in a PATH. It still
  # is in a name, where no $ belongs at all. Without this distinction, `lanes check` on a VM set up by
  # hub-setup.sh reported its own correct environment and exited 1 (reviewer P2).
  local scanned=$2
  if [ "$1" = path ]; then scanned=${scanned//'${HOME}'/}; scanned=${scanned//'$HOME'/}; fi
  case "$scanned" in
    *'$'*|*';'*|*'|'*|*'&'*|*' '*|*'>'*|*'<'*) printf 'carries shell metacharacters'; return 0 ;;
  esac
  if [ "$1" = name ]; then
    case "$2" in */?*) printf 'is a PATH, not a project name'; return 0 ;; esac
  fi
  local rest=$scanned
  case "$rest" in "$HOME"/*) rest=${rest#"$HOME"/} ;; esac
  case "$rest" in *'/tmp/tmp'*) printf 'holds a deploy temp root, which the deploy deletes'; return 0 ;; esac
  printf ''
}
checkout_state() {   # <lane> -> "" when its checkout is usable, else a short token (fleet-1djm)
  # A lane's registration is not its checkout: `list`, the caps and the watchdog all read the conf, and a conf
  # can point at a checkout that is gone or whose .git is dead. Until this existed, `lanes list` printed a path
  # that no longer worked with no indication (the hub's merger row read normal while its .git pointed at a
  # deleted directory). Tokens are short so `list` stays parseable: list consumers read $1..$3 positionally.
  local lane=$1 wd
  wd=$( ( source "$LD/$lane.conf" 2>/dev/null; printf '%s' "${WORKDIR:-}" ) )
  [ -n "$wd" ] || { printf 'no-checkout'; return 0; }
  # The path itself can be the leak and it can still work: $HOME/worktrees/<absolute $P>-<lane> gives a nested
  # path that resolves while the deploy's directory exists. lanes always live directly under $HOME/worktrees, so
  # anything DEEPER is a project name that was a path. Deliberately not "contains /tmp/": a VM whose HOME is
  # itself under a temp root (and this suite's own fixtures) would otherwise flag every healthy lane.
  case "$wd" in
    "$HOME"/worktrees/*) case "${wd#"$HOME"/worktrees/}" in */*) printf 'checkout-leaked'; return 0 ;; esac ;;
  esac
  [ -d "$wd" ] || { printf 'checkout-missing'; return 0; }
  git -C "$wd" rev-parse --git-dir >/dev/null 2>&1 && return 0
  printf 'checkout-broken'   # .git exists but is not a working repo: its gitdir target is gone, or it is not one
}
dead_gitdir() {    # <lane> -> the gitdir a broken checkout points at, when we can read it (for the message)
  local lane=$1 wd t
  wd=$( ( source "$LD/$lane.conf" 2>/dev/null; printf '%s' "${WORKDIR:-}" ) )
  [ -n "$wd" ] && [ -f "$wd/.git" ] || return 0
  t=$(sed -n 's/^gitdir:[[:space:]]*//p' "$wd/.git" 2>/dev/null | head -1)
  printf '%s' "$t"
}
lane_has_live_gate() {   # <lane> -> 0 when this lane's worktree tree has a RUNNING record whose worker is alive
  # fleet-4nm4: has_kids counts IMMEDIATE children only, and the gate worker is setsid-DETACHED BY DESIGN
  # (bin/fleet-check:912, design note at :560), so a lane whose real work is an in-flight gate looks
  # childless and was declared hung WHILE WORKING. A restart then killed the worker, and the worker's own
  # TERM trap erased its record - so a correct PASS left no .json. Ask the evidence we already own instead
  # of sweeping an environment: the gate's own record for THIS lane's worktree tree.
  # A pid alone is NOT liveness (pids are reused, and a stale RUNNING record would make a dead lane
  # immortal), so the record must also be younger than the run can possibly be - the same hour bound the
  # hung test below uses. No new interface, and no /proc/*/environ scan (coord's condition).
  local lane=$1 wd tree rec rpid rat rat_s
  wd=$( ( source "$LD/$lane.conf" 2>/dev/null; printf '%s' "${WORKDIR:-}" ) )
  [ -n "$wd" ] && [ -d "$wd" ] || return 1
  tree=$(git -C "$wd" rev-parse -q --verify 'HEAD^{tree}' 2>/dev/null) || return 1
  [ -n "$tree" ] || return 1
  rec="$HOME/.fleet/checks/$tree.fast.json"
  [ -f "$rec" ] || rec="$HOME/.fleet/checks/$tree.json"
  [ -f "$rec" ] || return 1
  [ "$(jq -r '.state // empty' "$rec" 2>/dev/null)" = RUNNING ] || return 1
  rpid=$(jq -r '.pid // empty' "$rec" 2>/dev/null)
  case "$rpid" in ''|*[!0-9]*) return 1;; esac
  [ "$rpid" -gt 1 ] || return 1
  kill -0 "$rpid" 2>/dev/null || return 1
  rat=$(jq -r '.at // empty' "$rec" 2>/dev/null)
  [ -n "$rat" ] || return 1
  rat_s=$(date -d "$rat" +%s 2>/dev/null) || return 1
  [ -n "$rat_s" ] && [ "$rat_s" -gt 0 ] || return 1
  [ $(( $(date +%s) - rat_s )) -le 3600 ]
}
lane_status() {
  local lane=$1
  [ -f "$LD/$lane.stop" ] && { echo "parked"; return 0; }
  win_exists "$lane" || { echo "stopped"; return 0; }
  local st="$LD/$lane.state.json"
  [ -f "$st" ] || { echo "running"; return 0; }
  local busy ev turn_start
  busy=$(jq -r 'if has("busy") then .busy else empty end' "$st" 2>/dev/null)
  ev=$(jq -r '.last_event_at // empty' "$st" 2>/dev/null)
  turn_start=$(jq -r '.turn_start_at // empty' "$st" 2>/dev/null)
  local now_s
  now_s=$(date +%s)
  local l_pid
  l_pid=$(jq -r '.pid // .host_pid // empty' "$st" 2>/dev/null)
  local has_kids=0
  if [ -n "$l_pid" ] && [ "$l_pid" -gt 1 ] 2>/dev/null; then
    local host_type
    host_type=$(jq -r '.host // ""' "$st" 2>/dev/null)
    if [ "$host_type" = "sdk" ]; then
      # In SDK mode, sdk-host shares host_pid across all lanes.
      # A child process belongs to this lane only if its environ contains FLEET_LANE=$lane.
      for cpid in $(pgrep -P "$l_pid" 2>/dev/null); do
        local clane
        clane=$(tr '\0' '\n' < "/proc/$cpid/environ" 2>/dev/null | grep -E '^FLEET_LANE=' | head -1 | cut -d= -f2-)
        if [ "$clane" = "$lane" ]; then
          has_kids=1; break
        fi
      done
    else
      pgrep -P "$l_pid" >/dev/null 2>&1 && has_kids=1
    fi
  fi
  if [ "$busy" = "true" ]; then
    if [ "$has_kids" -eq 0 ] && [ -n "$turn_start" ]; then
      local turn_s
      turn_s=$(date -d "$turn_start" +%s 2>/dev/null || echo 0)
      if [ "$turn_s" -gt 0 ] && [ $((now_s - turn_s)) -gt 3600 ]; then
        if lane_has_live_gate "$lane"; then echo "busy"; return 0; fi
        echo "hung"; return 0
      fi
    fi
    echo "busy"; return 0
  elif [ "$busy" = "false" ]; then
    # An idle session can legitimately have no child processes or events for hours. win_exists already
    # checked the live per-lane socket (and the unit/host PID); age alone cannot prove a dead session.
    # Do not label it zombie or free its specialist slot based on a quiet work queue (fleet-ehyo).
    echo "idle"; return 0
  fi
  echo "running"
}
lane_down() { if [ "$MODE" = sdk ]; then host stop "$1" >/dev/null; else sudo systemctl disable -q --now "$(unit "$1")"; fi; }
lane_restart() {
  if [ "$MODE" = sdk ]; then systemctl is-active -q fleet-sdk-host || sudo systemctl start fleet-sdk-host; host restart "$1"
  else sudo systemctl reset-failed "$(unit "$1")" 2>/dev/null; sudo systemctl enable -q "$(unit "$1")"; sudo systemctl restart "$(unit "$1")" && echo "restarted $1"; fi; }

start_lane() {
  local lane=$1
  [ -f "$LD/$lane.conf" ] || default_conf "$lane"
  [ -f "$LD/$lane.conf" ] || { echo "no config for lane $lane" >&2; return 1; }
  win_exists "$lane" && { echo "$lane already running"; return 0; }
  rm -f "$LD/$lane.stop"
  if [ "$MODE" = sdk ]; then
    systemctl is-active -q fleet-sdk-host || { sudo systemctl start fleet-sdk-host || return 1; sleep 15; }
    local result
    result=$(host start "$lane") || return 1
    printf '%s\n' "$result"
    # An empty answer is transport UNKNOWN, not a refusal: the host may still be booting the lane.
    # Never delete its conf under run-lane on this evidence alone.
    [ -n "$result" ] || return 2
    [[ $result == "started $lane" || $result == "$lane already running" ]]
    return
  fi
  sudo systemctl reset-failed "$(unit "$lane")" 2>/dev/null
  sudo systemctl enable -q --now "$(unit "$lane")" && echo "started $lane"
}

c=${1:-list}; shift || true
case $c in
  start)
    lanes=("$@"); [ ${#lanes[@]} -eq 0 ] && { if is_hub; then lanes=(coord); else read -ra lanes <<< "$FLEET_LANES"; fi
      for f in "$LD"/*.conf; do [ -f "$f" ] || continue; l=$(basename "$f" .conf); [ -f "$LD/$l.stop" ] || [[ " ${lanes[*]} " == *" $l "* ]] || lanes+=("$l"); done; }
    for l in "${lanes[@]}"; do start_lane "$l"; done ;;
  spawn)
    name=${1:?lane name}; model=${2:-}; bead=${3:-}; role=${4:-implementer}   # empty model = role rotation (pick-model.sh)
    if [ -n "$model" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/model-policy.sh" ] && ! bash "$(dirname "${BASH_SOURCE[0]}")/model-policy.sh" check "$model"; then
      echo "refusing to spawn '$name' on '$model': the fleet model policy disallows it (fleet.conf FLEET_MODEL_ONLY/FLEET_MODEL_DENY). Omit the model to use the role rotation." >&2
      exit 1
    fi
    [[ $name =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] || { echo "bad lane name" >&2; exit 1; }
    [[ $name == coord || $name == merger ]] && { echo "reserved lane name" >&2; exit 1; }
    # Serialize same-name spawns, including validation and cleanup, so a failed attempt cannot stop
    # or unlink a concurrent successful attempt's state.
    exec 9>"$LD/$name.spawn.lock"
    flock -n 9 || { echo "lane $name spawn already in progress" >&2; exit 1; }

    # A role must have a prompt file: a typo would otherwise run a lane on common.md alone (run-lane.sh fails
    # closed on this too, but the error belongs at spawn time and in front of the caller).
    [[ $role =~ ^(implementer|reviewer|architect|designer|founder)$ ]] || { echo "bad role '$role' (implementer|reviewer|architect|designer|founder)" >&2; exit 1; }
    [ -f "$HOME/fleet/roles/$role.md" ] || { echo "no roles/$role.md in ~/fleet" >&2; exit 1; }

    R=$(repo_dir)
    # The worktree is cut from the project checkout, which `repo_dir` resolves honestly: ~/<project> on a
    # project VM, and on the hub the fleet tooling checkout (~/fleet), because the hub has no repo of its own
    # (fleet-u3rn, decided by Paul 2026-10-09). Say WHICH candidates were tried when none exists - the bare git
    # fatal this replaces ("cannot change to .../worktree failed") reads like a worktree problem, not a
    # provisioning one, and that cost the coord a claim/un-claim cycle.
    [ -d "$R" ] || { echo "no project checkout: neither ~/$P nor ~/fleet (or \$FLEET_REPO_DIR) is a git repo on this VM, so a lane's worktree cannot be cut - see fleet-u3rn" >&2; exit 1; }

    # RESOLVE BEAD AT SPAWN (fleet-kjm5): lanes.sh spawn must resolve the bead before launching anything,
    # and refuse with a one-line reason if it does not resolve in this repository's beads database.
    # A nonexistent id, an id from another project's database on this host, or a typo would otherwise start a lane
    # with an empty FLEET_BEAD and no subject. Fail closed: no worktree, no lane record, no model file.
    if [ -z "$bead" ]; then
      echo "refusing to spawn lane '$name': bead id required; pass a valid bead id, or 'none' for an untracked lane (fleet-kjm5)" >&2
      exit 1
    elif [ "$bead" = "none" ] || [ "$bead" = "-" ]; then
      bead=""
    else
      # NO-BEADS VMs: the issue/PR number is the ledger (roles/overlays/no-beads.md), and the documented
      # spawn form is `spawn <name> "" gh#<n> reviewer`. That could never work before: the resolver was never
      # installed there, so the check fell through to `bd show`, bd refuses to run when beads are off, and the
      # spawn was refused as "did not resolve" (project-vm 2026-12-12). Default the resolver on those VMs.
      if [ -z "${FLEET_BEAD_RESOLVER:-}" ] && [ "${FLEET_BEADS:-}" = off ]; then
        FLEET_BEAD_RESOLVER="$HOME/fleet/remote/gh-bead-resolver.sh"
      fi
      if [ -n "${FLEET_BEAD_RESOLVER:-}" ]; then
        res_rc=0; "$FLEET_BEAD_RESOLVER" "$bead" "$R" >/dev/null 2>&1 || res_rc=$?
        if [ "$res_rc" -eq 2 ]; then
          # exit 2 = "not an issue/PR reference, not mine" - fall through to the beads path below
          :
        elif [ "$res_rc" -ne 0 ]; then
          echo "refusing to spawn lane '$name': bead '$bead' did not resolve in $R (the injected FLEET_BEAD_RESOLVER exited $res_rc); that is a RESOLVER failure, not proof the bead is missing - check the resolver, or pass 'none' for an untracked lane (fleet-kjm5)" >&2
          exit 1
        else
          bead_ok=1
        fi
      fi
      if [ "${bead_ok:-0}" = 1 ]; then :; else
        # ABSENT vs DID-NOT-ANSWER (fleet-kjm5). One `bd show` is a single sample of a distribution: this same
        # lookup measured 1375 ms on a quiet hub and 5601/6600/7758/11762/17255 ms under embedded-Dolt
        # contention on 2026-10-13, so a fixed 10 s bound sat INSIDE the spread and refused REAL beads as
        # "not found" about half the time. The old message made it worse by asserting absence, so an operator
        # (correctly) went looking for a typo in their own argument instead of at the lookup. A timeout now says
        # it is a timeout and is retried once inside a stated tolerance; only a fast non-zero answer is reported
        # as absent. Instrumented per roles/lessons.md ("instrument, don't enlarge"): the elapsed time of both
        # attempts is reported, so a bound that has become marginal is visible instead of silent.
        bead_t=${FLEET_BEAD_LOOKUP_TIMEOUT:-30}
        bead_rc=0; bead_ms=0
        for bead_try in 1 2; do
          bead_rc=0
          bead_t0=$(date +%s%3N)
          ( cd "$R" 2>/dev/null && timeout "$bead_t" bd show "$bead" ) >/dev/null 2>&1 || bead_rc=$?
          bead_el=$(( $(date +%s%3N) - bead_t0 )); bead_ms=$(( bead_ms + bead_el ))
          [ "$bead_rc" -eq 0 ] && break
          [ "$bead_rc" -eq 124 ] || break
          if [ "$bead_try" -eq 1 ]; then
            bead_t=$(( bead_t * 3 ))
            echo "lanes.sh: 'bd show $bead' did not answer in ${FLEET_BEAD_LOOKUP_TIMEOUT:-30}s (${bead_el} ms; embedded-Dolt contention is the measured cause) - a TIMEOUT is not evidence the bead is missing; retrying once with ${bead_t}s ..." >&2
          fi
        done
        case "$bead_rc" in
          0) : ;;
          124)
            # fleet-tozcl: a reviewer needs the bead only for cross-family model selection.
            # If the beads DB is contended and times out, do NOT fail the spawn; degrade to UNGUARDED.
            if [ "$role" = reviewer ]; then
              echo "lanes.sh: could not read bead '$bead' in ${bead_ms} ms (bd lock contended); spawning UNGUARDED (fleet-tozcl)" >&2
            else
              echo "refusing to spawn lane '$name': bead '$bead' did not resolve in $R after 2 attempts / ${bead_ms} ms - the beads DB never answered, so this is a LOOKUP TIMEOUT and '$bead' may well exist: retry the spawn (and see the embedded-Dolt lesson in roles/lessons.md) rather than assuming a typo; or pass 'none' for an untracked lane (fleet-kjm5)" >&2
              exit 1
            fi ;;
          *) echo "refusing to spawn lane '$name': bead '$bead' not found in $R (bd show exited $bead_rc after ${bead_ms} ms); pass a valid bead id, or 'none' for an untracked lane (fleet-kjm5)" >&2
               exit 1 ;;
        esac
      fi
    fi

    # RESOLVE MODEL COOLDOWN (fleet-td3w): if an explicit model is passed, ensure its provider is not
    # in cooldown (~/.fleet/model-cooldown.json). If in cooldown, refuse with the remaining cooldown named.
    if [ -n "$model" ]; then
      until=$(model_cooldown_until "$model")
      if [ -n "$until" ]; then
        p="${model%%/*}"
        echo "refusing to spawn lane '$name' on '$model': provider '$p' is in cooldown until $until (fleet-td3w); choose a model from a live provider or use rotation" >&2
        exit 1
      fi
    fi

    # VALIDATE FIRST, SHORT-CIRCUIT SECOND (fleet-7n5q): bead, model, role, and repo validation
    # must precede already-running detection so invalid inputs (nonexistent beads, cooling models)
    # cannot bypass checks and return success on an already-running lane.
    win_exists "$name" && { echo "$name already running"; exit 0; }

    # RECONCILE STICKY MODEL FOR ROTATION (fleet-td3w, fleet-v2vo):
    # If model is empty (rotation), reconcile with any stale sticky model for this lane: if cooling down,
    # clear it so run-lane re-picks a live provider rather than reviving the cooled-down model.
    # Runs ONLY for stopped lanes about to launch; already-running lanes short-circuit above without
    # deleting the live lane's authoritative .model pointer (fleet-v2vo).
    if [ -z "$model" ] && [ -s "$LD/$name.model" ]; then
      sticky=$(tr -d '[:space:]' < "$LD/$name.model" 2>/dev/null || true)
      if [ -n "$sticky" ]; then
        until=$(model_cooldown_until "$sticky")
        if [ -n "$until" ]; then
          rm -f "$LD/$name.model"
        fi
      fi
    fi
    # Caps: implementers against FLEET_MAX_LANES, specialist lanes (review/architecture/design) against
    # FLEET_MAX_SPECIALIST_LANES. Counted over RUNNING lanes only, in one pass over the lane configs.
    # A lane with a live socket still holds its slot; age alone does not prove a dead session (fleet-ehyo).
    impl=0; spec=0
    for f in "$LD"/*.conf; do [ -f "$f" ] || continue; l=$(basename "$f" .conf)
      win_exists "$l" || continue
      r=$( ( source "$f"; printf '%s' "${ROLE:-}" ) )
      case $r in implementer) impl=$((impl+1));; reviewer|architect|designer|founder) spec=$((spec+1));; esac
    done
    case $role in
      implementer) [ "$impl" -lt "${FLEET_MAX_LANES:-8}" ] || { echo "lane cap reached ($impl/${FLEET_MAX_LANES:-8} implementer lanes running): use a background sub-agent, or retire a finished lane first" >&2; exit 1; } ;;
      *) [ "$spec" -lt "${FLEET_MAX_SPECIALIST_LANES:-4}" ] || { echo "specialist lane cap reached ($spec/${FLEET_MAX_SPECIALIST_LANES:-4} running): retire a finished reviewer/architect/designer/founder lane first" >&2; exit 1; } ;;
    esac

    # REVIEWER INDEPENDENCE AT CREATION (fleet-ccfq): a reviewer must not run the implementer's own model
    # family. The bead's assignee (or, failing that, this spawning lane) tells us the implementer's model;
    # an explicit same-family model is REFUSED, and an empty model is dry-run through pick-model with the
    # implementer's provider excluded so a rotation that cannot avoid it fails HERE, before any worktree is
    # cut. The choice itself is NOT pinned into MODEL - rotation, cooldown and failover semantics stay in
    # run-lane.sh - instead IMPL_MODEL is recorded in the conf so every later re-pick (run-lane restart,
    # lane-host failover) re-applies the same exclusion. When the implementer's model cannot be determined
    # the spawn proceeds UNGUARDED but says so - the verdict-time provenance check (fleet-ry7m) is the
    # backstop, so the gap is visible rather than silent either way.
    impl=""; impl_unresolved=""; impl_src=""
    if [ "$role" = reviewer ]; then
      # One call, three answers (fleet-idjsf): who owns the bead, which record named their model, and - when
      # nobody could be named - WHY. The reason is stated rather than inferred, because the previous shape
      # could not tell a guarded spawn from an unguarded one by looking at the result.
      impl_out=$(bash "${FLEET_IMPL_MODEL_RESOLVER:-$HOME/fleet/remote/impl-model.sh}" --explain "$bead" 2>/dev/null || true)
      if grep -q '^model=' <<<"$impl_out"; then
        impl=$(sed -n 's/^model=//p' <<<"$impl_out" | head -1)
        impl_src=$(sed -n 's/^source=//p' <<<"$impl_out" | head -1)
        impl_unresolved=$(sed -n 's/^reason=//p' <<<"$impl_out" | head -1)
      else
        # A resolver that does not know --explain (an override, or an older revision): take the model from
        # its plain answer so the guard still works, and record that the owner step is UNVERIFIED rather than
        # pretending it was checked (fleet-idjsf).
        impl=$(head -1 <<<"$impl_out")
        impl_src="unknown"
        if [ -n "$impl" ]; then impl_unresolved="resolver-has-no-explain: the owner step is unverified"
        else impl_unresolved="resolver-reported-nothing: the owner step produced no model"; fi
      fi
      if [ -n "$impl_unresolved" ]; then
        case "$impl_src" in
          owner-pointer) why="the family excluded ('$impl') comes from the MUTABLE POINTER, not a run record, so it is a guess" ;;
          spawner) why="owner unresolved, so the family excluded is the SPAWNER's ('$impl'), not the owner's" ;;
          *) why="no family that matters is excluded" ;;
        esac
        note="reviewer '$name' for bead '${bead:-<none>}' is UNGUARDED: $why [$impl_unresolved]. The verdict-time provenance check is the backstop (fleet-ry7m); the reason is recorded in this lane's conf as IMPL_UNRESOLVED so the state stays auditable, and it is written here because a spawn's stderr is journald or nowhere (run-lane.sh learned that in fleet-kf7u)."
        echo "$(date -u +%FT%TZ) lanes.sh spawn: $note" >> "$LD/$name.log"
        echo "note: $note" >&2
      fi
      if [ -n "$model" ] && [ -n "$impl" ] && [ "${model%%/*}" = "${impl%%/*}" ]; then
        echo "refusing to spawn reviewer '$name' on '$model': the implementer for bead ${bead:-<none>} runs '$impl' (same family). Pass a cross-family model (fleet-ccfq)" >&2
        exit 1
      fi
      if [ -z "$model" ] && [ -n "$impl" ]; then
        probe=$(FLEET_IMPL_MODEL="$impl" bash "${FLEET_PICK_MODEL_OVERRIDE:-$HOME/fleet/remote/pick-model.sh}" reviewer "$name" 2>/dev/null) \
          || probe=""
        if [ -z "$probe" ]; then
          echo "refusing to spawn reviewer '$name': no rotation model outside the implementer's family (implementer runs '$impl'). Pass an explicit cross-family model (fleet-ccfq)" >&2
          exit 1
        fi

      fi
    fi

    dflt=$(cat "$HOME/.fleet/default-branch" 2>/dev/null || echo main)
    wt="$HOME/worktrees/$P-$name"
    admit_worktree "$wt" || exit 1
    git -C "$R" fetch -q origin
    [ -d "$wt" ] || git -C "$R" worktree add -q -b "fleet/$name" "$wt" "refs/remotes/origin/$dflt" 2>/dev/null \
      || git -C "$R" worktree add -q "$wt" "fleet/$name" || { echo "worktree failed" >&2; exit 1; }
    # dependencies from the per-VM store (hard links, seconds) so the lane never runs npm ci itself
    ( cd "$wt" && PATH="$HOME/fleet/bin:$PATH" setsid nohup nice -n 10 fleet-deps >/dev/null 2>&1 < /dev/null & ) 9>&-
    write_conf "$name" "$role" "$model" "$wt" "$bead" "$impl" "$impl_unresolved"
    [ -n "$model" ] && echo "$model" > "$LD/$name.model"
    # Only the start/ready phase creates runtime state. On failure, stop the service BEFORE unlinking its
    # socket or registration: a late starter must not re-create state after we have reported failure.
    # Keep the worktree/branch (it may contain work from a previous stopped lane), but remove this
    # unsuccessful lane's registration and runtime pointers so the next spawn is a fresh attempt.
    spawn_failed() {
      if [ "$MODE" = sdk ]; then
        local stopped
        stopped=$(FLEET_HOST_TIMEOUT=10 host stop "$name") || { echo "error: could not stop failed lane $name; state kept for recovery" >&2; return 1; }
        [[ $stopped == "stopped $name" || $stopped == "$name not running" ]] || { echo "error: could not stop failed lane $name ($stopped); state kept for recovery" >&2; return 1; }
      else
        timeout -k 2 10 sudo systemctl disable -q --now "$(unit "$name")" || { echo "error: could not stop failed lane $name; state kept for recovery" >&2; return 1; }
      fi
      # A failed start may have read this conf already. Preserve the exact bytes for diagnosis,
      # while removing the active .conf registration so the watchdog cannot revive a failed lane.
      [ ! -f "$LD/$name.conf" ] || mv -f "$LD/$name.conf" "$LD/$name.conf.failed"
      rm -f "$LD/$name".{model,state.json,sock,started,sid,sid.prev,prompt.md,stop,reason,fresh,log,events.log,turns.jsonl}
    }
    start_rc=0
    # The listener started by systemctl must not inherit our spawn lock (nor should fleet-deps).
    start_lane "$name" 9>&- || start_rc=$?
    if [ "$start_rc" -ne 0 ]; then
      if [ "$MODE" = sdk ] && [ "$start_rc" -eq 2 ]; then
        echo "lane $name start acknowledgement was lost; registration kept, readiness unknown (retry later)" >&2
        exit 2
      fi
      echo "error: lane $name could not start (exit $start_rc)" >&2
      spawn_failed
      exit 1
    fi
    # Wait briefly for the lane to initialize so callers do not race into the startup gap (fleet-vz22, fleet-ptkd, fleet-hgew)
    waited=0
    while [ "$waited" -lt 20 ]; do
      win_exists "$name" && break
      sleep 0.25
      waited=$((waited + 1))
    done
    if ! win_exists "$name"; then
      # THREE OUTCOMES, and they are different questions (fleet-pdrj9). "Is it up YET" is not "did it
      # fail": run-lane's model preflight alone can take 180s, and on a VM running a full gate, 5s
      # without a socket is routine, not exceptional.
      #   ready     - the lane's socket is registered (checked above; exit 0).
      #   not-ready - the runtime is alive and still booting: KEEP its state and exit 2, so the caller
      #               retries later. The lane is not stopped and nothing is deleted.
      #   failed    - the runtime is gone: stop the lane, deregister it, exit 1.
      # Collapsing "not ready yet" into "failed" is exactly the regression (45b0d61) this replaces: it
      # made the grace branch unreachable on an sdk host (`MODE != sdk`, where MODE IS sdk), fell through
      # to spawn_failed, and DELETED the conf out from under the lane that was still booting. run-lane
      # then sourced a missing conf, left ROLE unset, and died with 'no roles/<unset>.md' - which is how
      # one inverted boolean became BOTH 'no new lane can spawn when the VM is busy' (fleet-pdrj9) and
      # 'every new lane dies with no roles/<unset>.md' (fleet-zsy5k). Never kill a booting lane.
      spawn_state=not-ready
      if [ "$MODE" = sdk ]; then
        # The SDK host holds every lane in ONE process, so there is no per-lane unit to ask. A live host
        # that ACCEPTED this start IS this mode's "alive and booting" signal (start_lane returned 0; a
        # refused start never reaches here). If the host itself is gone, nothing is booting: that is a
        # real failure, not a slow start.
        systemctl is-active -q fleet-sdk-host || spawn_state=failed
      else
        # RPC: an active unit means the process is up and has simply not registered its socket yet.
        systemctl is-active -q "$(unit "$name")" || spawn_state=failed
      fi
      if [ "$spawn_state" = failed ]; then
        echo "error: lane $name did not become ready within 5s and its runtime is gone" >&2
        spawn_failed
        exit 1
      fi
      echo "lane $name is still starting after 5s; registration kept, but not ready (retry later)" >&2
      exit 2
    fi ;;
  stop)
    lane=${1:?lane}; touch "$LD/$lane.stop"; lane_down "$lane"; echo "stopped $lane" ;;
  restart)
    lane=${1:?lane}; shift; echo "${*:-operator restart (fleet tooling/config update)}" > "$LD/$lane.reason"; rm -f "$LD/$lane.stop"
    lane_restart "$lane" ;;
  fresh)
    # Start the lane on a new, empty session. Its work state lives in beads/journal/branches, so a
    # fresh start is cheaper than dragging (or compacting) a huge context. Old session file is kept.
    lane=${1:?lane}; shift; [ -f "$LD/$lane.sid" ] && mv "$LD/$lane.sid" "$LD/$lane.sid.prev"
    echo "${*:-context was large}" > "$LD/$lane.fresh"; rm -f "$LD/$lane.started"
    rm -f "$LD/$lane.stop"; lane_restart "$lane" >/dev/null && echo "fresh $lane" ;;
  retire)
    lane=${1:?lane}; touch "$LD/$lane.stop"; lane_down "$lane"
    source "$LD/$lane.conf"
    # Specialist lanes (reviewer/architect/designer) are retired on the same terms as implementers: their
    # worktree goes when it is CLEAN, and the branch survives either way (`git worktree remove` never deletes a
    # branch). A reviewer lane by design commits nothing, so without this every review left a worktree behind
    # for ever. `repo_dir` (main, fleet-u3rn) is what makes this work on the hub too, where the checkout is
    # ~/fleet rather than ~/<project>.
    case ${ROLE:-} in implementer|reviewer|architect|designer|founder) ;; *) echo "stopped $lane; worktree ${WORKDIR:-} kept (unknown role)"; exit 0;; esac

    # RETIRE MEANS DEREGISTER, AND DEREGISTRATION NEVER DEPENDS ON THE CHECKOUT (fleet-cgj4). The registration
    # files are what `lanes list`, the specialist cap and the watchdog read; the directory on disk is not. The
    # rm used to be chained to `git worktree remove` with &&, so ANY ordinary refusal left the lane registered
    # and PARKED - an independent clone (whose .git is a directory, so git says "not a working tree"), a
    # checkout that was deleted, a repo that no longer registers it, a dirty tree. `lanes list` kept showing
    # that lane, and once anything restarted the leftover registration (the watchdog does exactly that for a
    # registered lane with no claimed work) it held the one specialist slot the VM has, so no
    # reviewer/architect/designer could be spawned at all - and the cap's own advice, "retire a finished lane
    # first", was the thing that did not work. Observed on chrome-platform-showcase (arch-4w9 blocked its
    # review pipeline); the hub's own merger is the same shape (fleet-jm96).
    deregister() { rm -f "$LD/$lane".conf "$LD/$lane".sid "$LD/$lane".sid.prev "$LD/$lane".started "$LD/$lane".stop \
                         "$LD/$lane".prompt.md "$LD/$lane".model "$LD/$lane".state.json "$LD/$lane".sock \
                         "$LD/$lane".reason "$LD/$lane".fresh; }
    # What happens to the checkout is best-effort and REPORTED, because the old message described neither: a
    # refusal said nothing about the lane staying registered, and the dirty case said "worktree kept" while also
    # leaving the lane registered.
    wd_note=""
    if [ -z "${WORKDIR:-}" ]; then
      wd_note="no checkout path recorded"
    elif [ ! -d "$WORKDIR" ]; then
      wd_note="checkout $WORKDIR no longer exists: nothing to remove"
    elif [ -d "$WORKDIR/.git" ]; then
      # An independent CLONE, not a linked worktree: git worktree remove refuses it (rc128, "is not a working
      # tree"), and deleting a clone can destroy commits that exist nowhere else, so it is left exactly as it
      # is and named in the message. Removing a clone is a deliberate act by whoever knows what is in it.
      wd_note="checkout $WORKDIR is an independent clone, not a linked worktree - kept"
    elif [ -n "$(git -C "$WORKDIR" status --porcelain 2>/dev/null)" ]; then
      wd_note="checkout $WORKDIR is dirty (commit or discard first) - kept"
    else
      r=$(repo_dir)
      if [ -n "$r" ] && [ -d "$r" ] && git -C "$r" worktree remove --force "$WORKDIR" 2>/dev/null; then
        : # checkout removed; the branch survives (git worktree remove never deletes a branch)
      else
        wd_note="checkout $WORKDIR could not be removed (not a worktree of $r) - kept"
      fi
    fi
    deregister
    if [ -n "$wd_note" ]; then echo "retired $lane (branch fleet/$lane kept); $wd_note; lane deregistered, its slot is free"
    else echo "retired $lane (branch fleet/$lane kept)"; fi ;;
  list)
    # The model column is the OBSERVED model (observed_model): a lane's family is a fact about the run, and the
    # pointer was wrong about it in both directions (fleet-nwjy). When the pointer disagrees it is still shown,
    # labelled - an operator needs to see THAT the ask and the run diverged, not just one of them silently.
    for f in "$LD"/*.conf; do [ -f "$f" ] || continue; l=$(basename "$f" .conf)
      ( source "$f"; st=$(lane_status "$l")
        want=$(cat "$LD/$l.model" 2>/dev/null || echo "")
        [ -z "$want" ] && want="${MODEL:-}"
        obs=$(observed_model "$l" || true)
        if [ -n "$obs" ]; then
          m="$obs"
          [ -n "$want" ] && [ "$want" != "$obs" ] && m="$obs (model file: $want)"
        elif [ -n "$want" ]; then
          m="$want (configured; no start recorded)"
        else
          m="(default)"
        fi
        cs=$(checkout_state "$l"); [ -n "$cs" ] && cs="  [$cs]"
        # A reviewer whose owner could not be resolved carries no family exclusion worth the name, and the
        # conf is where that is recorded (fleet-idjsf). Show it: an unguarded review must not look like a
        # guarded one to a reader of the state either.
        ug=""
        [ "${ROLE:-}" = reviewer ] && [ -n "${IMPL_UNRESOLVED:-}" ] && ug="  [UNGUARDED: ${IMPL_UNRESOLVED%%:*}]"
        printf '%-14s %-11s %-8s %s  %s%s%s\n' "$l" "$ROLE" "$st" "$m" "${WORKDIR:-}" "$cs" "$ug" ); done ;;
  check)
    # Sweep for lane registrations and fleet-env values that the deploy's temp directory leaked into
    # (fleet-1djm, fleet-l891). Report only: nothing here deletes a checkout, and the stale worktree is
    # evidence. Exit 1 when something is found so a hub-side sweep can see it without parsing the text.
    #   lanes.sh check
    found=0
    for f in "$LD"/*.conf; do [ -f "$f" ] || continue; l=$(basename "$f" .conf)
      cs=$(checkout_state "$l")
      [ -n "$cs" ] || continue
      wd=$( ( source "$f"; printf '%s' "${WORKDIR:-}" ) )
      case "$cs" in
        no-checkout)    why="no checkout path recorded" ;;
        checkout-missing) why="the checkout directory does not exist" ;;
        *) dg=$(dead_gitdir "$l")
           if [ -n "$dg" ]; then why=".git points at $dg, which no longer exists (a checkout that was removed, e.g. a deploy temp root)"
           else why="it exists but is not a usable git repo"; fi ;;
      esac
      case "$cs" in
        checkout-leaked) why="the checkout PATH carries the deploy's temp directory, so it works only while that directory exists (a path, not a project name, was used as the project)"
             dg=$(dead_gitdir "$l")
             [ -n "$dg" ] && why="$why; and its .git points at $dg, which no longer exists, so git fails in it too" ;;
      esac
      role=$( ( source "$f" 2>/dev/null; printf '%s' "${ROLE:-}" ) )
      case "$role" in
        implementer|reviewer|architect|designer|founder) next="lanes.sh retire $l deregisters this lane and keeps the checkout" ;;
        *) next="this is a $role lane: lanes.sh retire leaves non-role lanes alone, so repair it from the canonical checkout or re-provision" ;;
      esac
      printf '%-14s %-16s %s\n     %s\n     next: %s.\n' "$l" "$cs" "$wd" "$why" "$next"
      found=$((found+1))
    done
    # The persisted env is the other half of the same leak: FLEET_VM/FLEET_PROJECT carrying a path made the
    # relay guard refuse to load on the hub for nine hours (fleet-l891).
    # Everything the deploy persists its project name into. ~/.fleet/env is sourced by every lane (fleet-l891:
    # a temp path there broke the relay guard and the hub had no inbound channel for nine hours); project and
    # project-dir are read as the VM's identity and its checkout path.
    report_durable() {   # <label> <mode: name|path> <value> <file it came from>
      local label=$1 mode=$2 v=$3 src=$4 why
      [ -n "$v" ] || return 0
      why=$(durable_value_problem "$mode" "$v")
      [ -n "$why" ] || return 0
      printf '%-14s %-16s %s says %s (%s)\n     next: re-provision with a plain project name - this file outlives the deploy.\n' \
        "$label" "leaked-state" "$src" "$v" "$why"
      found=$((found+1))
    }
    env_value() {   # <key> <file> -> the value a lane would end up with, WITHOUT executing the file
      # Parsed, never sourced: this check exists to find a value carrying a command substitution, so it must
      # not EVALUATE the file it audits. Every assignment of the key is matched, and the LAST one wins - which
      # is what a sourced file does - so a value appended by a later deploy cannot hide behind an earlier one.
      # Matching on " KEY=" rather than "^export KEY=" is what makes the one-line form work: provision.sh writes
      # `export FLEET_VM=... FLEET_PROJECT=... ...`, so a line-anchored pattern never saw FLEET_PROJECT at all
      # (reviewer P1: a leaked FLEET_PROJECT was silently skipped while FLEET_VM was clean).
      grep -oE "(^|[[:space:]])$1=[^[:space:]]*" "$2" 2>/dev/null | tail -1 \
        | sed "s/.*$1=//; s/^[\"']//; s/[\"']$//"
    }
    envf="$HOME/.fleet/env"
    if [ -f "$envf" ]; then
      for tok in FLEET_VM FLEET_PROJECT; do
        report_durable "$tok" name "$(env_value "$tok" "$envf")" "$envf"
      done
      # These two are PATHS, so a slash is expected - but a deploy temp root in one is the same leak, and the
      # same file is sourced by every lane.
      for tok in FLEET_PROJECT_DIR FLEET_REPO_DIR; do
        report_durable "$tok" path "$(env_value "$tok" "$envf")" "$envf"
      done
    fi
    report_durable project name "$(head -1 "$HOME/.fleet/project" 2>/dev/null)" "$HOME/.fleet/project"
    report_durable project-dir path "$(head -1 "$HOME/.fleet/project-dir" 2>/dev/null)" "$HOME/.fleet/project-dir"
    if [ "$found" -eq 0 ]; then echo "check: no lane checkout or fleet-env leak found"; exit 0; fi
    echo "check: $found problem(s) found (fleet-1djm); nothing was changed"; exit 1 ;;
  tail)
    # FOLLOW ONLY FOR A HUMAN AT A TERMINAL. `tail -f` never returns, so a LANE that runs this from its
    # bash tool blocks its own turn until the tool bound - measured 2026-10-11: the mwg-train coord sat
    # on `lanes.sh tail hud` for 135 minutes while two implementers idled holding P1 beads, and Paul saw
    # exactly that on the VM UI ("working 15m" with a tool call older than two hours). A terminal is the
    # one discriminator that means a person is watching; inside a lane (FLEET_LANE set) print and exit.
    _l=${1:?lane}; _n=${2:-40}; _f="$LD/$_l.events.log"
    [ -f "$_f" ] || { echo "no such lane: $_l (have: $(ls "$LD"/*.conf 2>/dev/null | sed 's#.*/##;s#\.conf##' | tr '\n' ' '))" >&2; exit 1; }
    if [ -t 1 ] && [ -z "${FLEET_LANE:-}" ]; then
      tail -n "$_n" -f "$_f"
    else
      tail -n "$_n" "$_f"
      echo "--- (printed the last $_n lines and exited: -f would never return from here, and a lane that blocks is a lane that stops working. Follow live from a terminal, or re-run with a bigger count: lanes.sh tail $_l 200)" >&2
    fi ;;
  log) tail -n ${2:-80} "$LD/${1:?lane}.events.log" ;;   # always non-following: the safe one for lanes
  status) lane=${1:?lane}; lane_status "$lane" ;;
  running|win_exists) lane=${1:?lane}; win_exists "$lane" ;;
  send)  # lanes.sh send <lane> <text|->  -> queued as a follow-up prompt via the lane's control socket
    lane=${1:?lane}; shift
    # "-" means read the message from stdin: the same convention bin/fleet-send implements, and the form the
    # fleet prompts tell lanes to use (fleet-f60xy). Without it the lane received a LITERAL "-" as its
    # prompt, could do nothing with it, and the command still exited 0 - a delegation that reports success
    # and delivers nothing. A message that carries nothing fails loudly for the same reason.
    if [ "${1:-}" = "-" ]; then text=$(cat); else text="$*"; fi
    [ -n "$text" ] || { echo "lanes.sh send: empty message for $lane - nothing was sent (pass the text, or pipe it with '-')" >&2; exit 2; }
    jq -nc --arg m "$text" '{type:"prompt",message:$m}' | timeout 10 nc -N -U "$LD/$lane.sock" ;;
  *) sed -n 2,12p "$0" | sed 's/^# \{0,1\}//' ;;
esac

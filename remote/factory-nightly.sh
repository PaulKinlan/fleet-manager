#!/usr/bin/env bash
# factory-nightly.sh — run the software factory's project-audit line on a fresh copy of origin/<default>.
# Sink defaults to "file" (chosen while Paul's now-retired tmux fleet was primary: it may already file factory beads for the
# same repo; a second filer would duplicate them). The coord triages the report and files beads it owns.
# The sink cannot be "beads" here: the target is a `git clean -qfdx` worktree, so it has no
# initialized Beads DB; the factory's beads sink would file into (or create) an empty DB in the
# worktree, not the project's. Findings become beads through the coord triage the run messages below.
set -uo pipefail
source "$HOME/.fleet/env"; source "$HOME/fleet/fleet.conf"; [ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf"
# GitHub-issues projects (FLEET_WORK_SOURCE=github-issues; Paul 2026-12-12) have their own planned task board; a
# nightly audit only invents backlog nobody asked for and spends tokens on it.
[ "${FLEET_WORK_SOURCE:-beads}" = github-issues ] && { echo "factory-nightly: skipped (FLEET_WORK_SOURCE=github-issues)"; exit 0; }
P=$(cat "$HOME/.fleet/project"); D=$(cat "$HOME/.fleet/default-branch" 2>/dev/null || echo main)
# THE PROJECT CHECKOUT IS NOT ALWAYS ~/$P (fleet-kwn6). On the hub, ~/.fleet/project is
# fleet-manager but its checkout is ~/fleet, so every `git -C "$HOME/$P"` below failed with
# "cannot change to '/home/exedev/fleet-manager'" and the hub's own nightly could never run.
# Resolve it the same way remote/lanes.sh and remote/review-cadence.sh do: the recorded project
# dir, else ~/$P, else (on the hub) ~/fleet. Fail closed and say so rather than dying in git.
PROJDIR=$(cat "$HOME/.fleet/project-dir" 2>/dev/null)
[ -n "$PROJDIR" ] && [ -d "$PROJDIR/.git" ] || PROJDIR="$HOME/$P"
[ -d "$PROJDIR/.git" ] || { [ "$P" = "${FLEET_HUB:-}" ] && [ -d "$HOME/fleet/.git" ] && PROJDIR="$HOME/fleet"; }
if [ ! -d "$PROJDIR/.git" ]; then
  echo "[factory-nightly] no project checkout: neither $HOME/$P nor $HOME/fleet is a git repo (P=$P). Set ~/.fleet/project-dir or run fleet sync." >&2
  exit 3
fi
WT="$HOME/worktrees/$P-factory"; OUT="$HOME/.fleet/factory"; mkdir -p "$OUT"
# One file PER RUN, plus a stable `latest.log` pointer (Paul, 2026-10-09): the old
# $OUT/$(date).log was truncated with `>` by every run, so a second run on the same day
# DESTROYED the first run's evidence -- the very record Paul and the coord read to decide
# whether the fleet is clean. A re-run must never erase the previous run's log.
RUN_STAMP=$(date -u +%Y%m%dT%H%M%SZ)
LOG="$OUT/run-$RUN_STAMP.log"
ln -sfn "$(basename "$LOG")" "$OUT/latest.log"
: > "$LOG"   # this run's own file (unique name), so the header below is its first line
# Bounded: keep the run logs for 60 days, never the run still being written.
find "$OUT" -maxdepth 1 -name 'run-*.log' -type f -mtime +60 -delete 2>/dev/null || true
# The factory must be the revision the fleet currently ships. On 2026-10-09 a VM that had not
# re-provisioned since before the keyless-broker fix ran that stale factory and EVERY station
# died with pi's "No API key found for the selected model" (0 findings, 0 beads). Fast-forward
# first (bounded, never fatal) and record the revision, so the nightly cannot silently audit
# with a superseded factory the way that incident did.
# -c pull.rebase=false: a VM whose git config sets pull.rebase (agents-factory, 2026-10-09)
# otherwise fails "--ff-only" pulls with "cannot pull with rebase", silently leaving that VM 166
# commits stale -- the very drift this block exists to prevent.
# The fast-forward is bounded and non-fatal ON PURPOSE (an unreachable remote must not stop the
# audit), but "non-fatal" must not mean "silent": a VM left stale by a failed pull is exactly the
# 2026-10-09 outage (fleet-ldms). Record the outcome in the run log either way.
AGENTS_PULL="skipped (no ~/agents)"
if [ -d "$HOME/agents/.git" ]; then
  if timeout 120 git -C "$HOME/agents" -c pull.rebase=false pull --ff-only -q 2>/tmp/factory-agents-pull.err; then
    AGENTS_PULL="fast-forwarded"
  else
    AGENTS_PULL="FAILED (stale factory in use): $(head -c 200 /tmp/factory-agents-pull.err 2>/dev/null | tr '\n' ' ')"
  fi
fi
FACTORY_REV=$(git -C "$HOME/agents" rev-parse --short HEAD 2>/dev/null || echo unknown)
git -C "$PROJDIR" fetch -q origin
if [ ! -d "$WT" ] && ! df -Pk "$HOME" | awk 'NR==2 {ok=($5+0 < 85)} END {exit !ok}'; then
  echo "factory worktree paused: disk pressure" >&2
  exit 0
fi
if [ -d "$WT" ]; then git -C "$WT" checkout -q --detach "refs/remotes/origin/$D" && git -C "$WT" clean -qfdx; else git -C "$PROJDIR" worktree add -q --detach "$WT" "refs/remotes/origin/$D"; fi
sha=$(git -C "$WT" rev-parse --short HEAD)
# Declare the target's visibility so lib/embargo.py does not fail-close on every finding.
# A raw --target loads no targets/*.yaml, so high/critical findings were withheld from the
# beads sink and never became beads (fleet-clou: 37 findings -> 0 beads, then 11 including
# all the security ones). Derived from the repo, defaulting to private: the flag can never
# widen a target declared private (factory:662), but a wrong "public" could publish.
VIS=$(timeout 30 gh repo view "$(git -C "$PROJDIR" remote get-url origin)" --json visibility --jq '.visibility' 2>/dev/null | tr 'A-Z' 'a-z')
case "$VIS" in public|private) ;; *) VIS=private ;; esac
VIS_ARGS=()
# Only pass the flag if this factory revision knows it, so an older VM degrades to the
# previous behaviour instead of failing on an unknown option. WHICH degradation it is must be
# visible (fleet-jxv2): an old factory that lacks the flag loads no targets/*.yaml, so
# high/critical findings are embargoed and the run looks clean while withholding exactly the
# findings that matter. Record which way the probe went.
if grep -q -- '--visibility' <<<"$(timeout 30 factory line --help 2>/dev/null)"; then
  VIS_ARGS=(--visibility "$VIS"); VIS_SUPPORT="yes"
else
  VIS_SUPPORT="NO (this factory revision lacks --visibility: high/critical findings may be embargoed and NOT reported)"
fi
# First line of this run's own log: the factory revision and the exact target commit. The coord
# and anyone reading latest.log sees which code produced the result.
echo "[factory-nightly] factory revision: $FACTORY_REV  |  target origin/$D@$sha  |  $(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$LOG"
echo "[factory-nightly] repo: $PROJDIR  |  ~/agents pull: $AGENTS_PULL  |  visibility: $VIS  |  --visibility supported: $VIS_SUPPORT" >> "$LOG"

# Preflight: regenerate host tool pins so the nightly audit never runs against an absent or stale pin file (fleet-xh89)
mkdir -p "$HOME/.config/factory"
if [ -x "$HOME/agents/tools/generate-tool-pins.sh" ]; then
  tmp_pins=$(mktemp "$HOME/.config/factory/tools.pins.XXXXXX.yaml" 2>/dev/null || true)
  if [ -n "$tmp_pins" ]; then
    gen_out=$(timeout 300 "$HOME/agents/tools/generate-tool-pins.sh" --lookup-path "$HOME/.local/bin:$HOME/.local/pi" "$tmp_pins" 2>&1) || gen_rc=$?
    gen_rc=${gen_rc:-0}
    if [ "$gen_rc" -eq 0 ] && [ -s "$tmp_pins" ]; then
      if mv -f "$tmp_pins" "$HOME/.config/factory/tools.pins.yaml" 2>/dev/null; then
        echo "[factory-nightly] preflight: generated tool pins in $HOME/.config/factory/tools.pins.yaml" >> "$LOG"
      else
        rm -f "$tmp_pins" 2>/dev/null || true
        echo "[factory-nightly] preflight: atomic replacement of tools.pins.yaml failed" >> "$LOG"
      fi
    else
      rm -f "$tmp_pins" 2>/dev/null || true
      echo "[factory-nightly] preflight: tool-pin generation failed (exit $gen_rc): $gen_out" >> "$LOG"
    fi
  else
    echo "[factory-nightly] preflight: failed to allocate temp file in $HOME/.config/factory" >> "$LOG"
  fi
else
  echo "[factory-nightly] preflight: tools/generate-tool-pins.sh absent or non-executable" >> "$LOG"
fi

if [ ! -f "$HOME/.config/factory/tools.pins.yaml" ]; then
  echo "[factory-nightly] preflight: no tools.pins.yaml available (generation failed or generator absent); failing closed" >> "$LOG"
  echo "[factory-nightly] audit finished (exit 1): COULD NOT COMPLETE the audit (no tools.pins.yaml)" >> "$LOG"
  FLEET_LANE=factory timeout 30 "$HOME/fleet/bin/fleet-send" "$FLEET_VM" coord \
    "Nightly software-factory ${FLEET_FACTORY_LINE:-project-audit} on origin/$D@$sha (factory@$FACTORY_REV) COULD NOT COMPLETE the audit (exit 1 - no tools.pins.yaml). Log: $LOG" || true
  exit 1
fi
export FACTORY_TOOL_PINS="$HOME/.config/factory/tools.pins.yaml"

# Preflight: the factory's tool-pin check resolves each PINNED tool across the WHOLE PATH (like
# `which -a`: lib/sandbox.py _resolutions -> verify_pin) and authenticates EVERY resolution, so a
# second, different copy of a pinned tool anywhere on PATH fails every sandboxed station. The
# systemd unit passes no Environment=PATH, and on the hub /usr/bin/{node,npm,npx} came from the
# distro: /usr/bin/npm -> ../share/nodejs/npm/bin/npm-cli.js (Debian's npm, not the pin), so the
# 2026-10-10 nightly died at station 1 with
#   trusted tool 'npm' resolved to /usr/share/nodejs/npm/bin/npm-cli.js,
#   not the configured path /home/exedev/.nvm/versions/node/v26.10.0/bin/npm
# and skipped the other 10 stations (findings UNKNOWN, not zero - fleet-ugy8). NOTE: prepending
# the pin directory to PATH does NOT fix this, because the distro copy is still on PATH and is
# still authenticated; the /usr/bin path itself has to resolve to the pin, as this loop does.
# The distro copy reappears after an unrelated root install (voicebox 2026-10-09, AFTER
# provisioning had already corrected node), so re-assert every run, not only at provision time.
# Bounded and non-fatal: no pin file, no /usr/bin entry, or no sudo degrades to the previous
# behaviour rather than skipping the nightly.
for t in node npm npx; do
  if [ ! -f "$HOME/.config/factory/tools.pins.yaml" ]; then
    echo "[factory-nightly] preflight: tool '$t' is UNPINNED (no tools.pins.yaml); skipping /usr/bin/$t relink" >> "$LOG"
    continue
  fi
  pin=$(command -p awk -v t="$t:" '
    $1 == t { f = 1; next }
    /^[A-Za-z0-9_.-]+:/ { f = 0 }
    f && /^[[:space:]]+path:[[:space:]]*/ {
      sub(/^[[:space:]]+path:[[:space:]]*/, "")
      sub(/[[:space:]]+#.*$/, "")
      gsub(/^["'\''"]+|["'\''"]+$/, "")
      print $0
      exit
    }
  ' "$HOME/.config/factory/tools.pins.yaml" 2>/dev/null)
  if [ -z "$pin" ]; then
    echo "[factory-nightly] preflight: tool '$t' is UNPINNED in $HOME/.config/factory/tools.pins.yaml; skipping /usr/bin/$t relink" >> "$LOG"
    continue
  fi
  if [ ! -x "$pin" ]; then
    echo "[factory-nightly] preflight: pinned tool '$t' path '$pin' does not exist or is not executable; skipping /usr/bin/$t relink" >> "$LOG"
    continue
  fi
  pin_real=$(readlink -f "$pin" 2>/dev/null || true)
  case "$pin_real" in
    "$HOME"/.nvm/versions/node/v[0-9]*/bin/*|"$HOME"/.nvm/versions/node/v[0-9]*/lib/node_modules/npm/bin/*|/usr/*|/bin/*|/usr/local/*|/opt/*) ;;
    *)
      echo "[factory-nightly] preflight: pinned tool '$t' path '$pin_real' is outside trusted locations; skipping /usr/bin/$t relink" >> "$LOG"
      continue ;;
  esac
  case "$t" in
    node)
      case "$pin_real" in
        */node)
          if ! grep -qE '^v[0-9]+\.[0-9]+' <<<"$("$pin_real" -v 2>/dev/null)"; then
            echo "[factory-nightly] preflight: pinned tool '$t' '$pin_real' failed version check; skipping /usr/bin/$t relink" >> "$LOG"
            continue
          fi ;;
        *) echo "[factory-nightly] preflight: pinned tool '$t' basename does not match '$pin_real'; skipping /usr/bin/$t relink" >> "$LOG"; continue ;;
      esac ;;
    npm)
      case "$pin_real" in
        */npm|*/npm-cli.js)
          if ! grep -qE '^[0-9]+\.[0-9]+' <<<"$("$pin_real" -v 2>/dev/null)"; then
            echo "[factory-nightly] preflight: pinned tool '$t' '$pin_real' failed version check; skipping /usr/bin/$t relink" >> "$LOG"
            continue
          fi ;;
        *) echo "[factory-nightly] preflight: pinned tool '$t' basename does not match '$pin_real'; skipping /usr/bin/$t relink" >> "$LOG"; continue ;;
      esac ;;
    npx)
      case "$pin_real" in
        */npx|*/npx-cli.js)
          if ! grep -qE '^[0-9]+\.[0-9]+' <<<"$("$pin_real" -v 2>/dev/null)"; then
            echo "[factory-nightly] preflight: pinned tool '$t' '$pin_real' failed version check; skipping /usr/bin/$t relink" >> "$LOG"
            continue
          fi ;;
        *) echo "[factory-nightly] preflight: pinned tool '$t' basename does not match '$pin_real'; skipping /usr/bin/$t relink" >> "$LOG"; continue ;;
      esac ;;
    *)
      case "$pin_real" in
        */"$t") ;;
        *) echo "[factory-nightly] preflight: pinned tool '$t' basename does not match '$pin_real'; skipping /usr/bin/$t relink" >> "$LOG"; continue ;;
      esac ;;
  esac
  if [ -n "$pin_real" ] && [ -x "$pin_real" ]; then
    if [ "$(readlink -f "/usr/bin/$t" 2>/dev/null)" != "$pin_real" ]; then
      sudo -n ln -sf "$pin_real" "/usr/bin/$t" 2>/dev/null \
        && echo "[factory-nightly] preflight: re-pointed /usr/bin/$t at the pinned $t ($pin_real)" >> "$LOG"
    fi
  fi
done
# The engine is overridable (fleet-q4cr): a VM must be able to choose a working engine without
# editing fleet tooling. pi is the default and now authenticates with no key on the VM.
# The fleet pi shim must NOT be on PATH when the factory authenticates its engine (fleet-lqta).
# ~/.fleet/env line 5 prepends $HOME/fleet/bin, and $HOME/fleet/bin/pi is a shim (it unsets
# PI_PACKAGE_DIR for the lane harness, fleet-wb76). lib/sandbox.py authenticates EVERY PATH
# resolution of a pinned tool, so a second, differing copy anywhere on PATH fails the run closed:
#   cannot sandbox engine pi: trusted tool pi resolved to /home/exedev/fleet/bin/pi,
#   not the configured path /usr/local/bin/pi
# This is the SEQUEL to the node/npm/npx preflight above: that loop repoints /usr/bin/$t at the
# pin, which cannot help an engine, because the engine is reached through PATH and the shim is
# prepended to it. VERIFIED by two independent VMs: with $HOME/fleet/bin removed, pi resolves to
# /usr/local/bin/pi and secret-scan runs and passes cleanly (exit 0, 0 new findings, 17 fixed).
# Strip ONLY $HOME/fleet/bin: `factory` itself lives in ~/.local/bin, and the pinned node/npm/npx
# must stay resolvable. Everything else is preserved verbatim, including ordering.
FACTORY_PATH=""
_IFS="$IFS"; IFS=:
for _d in $PATH; do
  # Normalise before comparing: a PATH entry may be spelled with a trailing slash
  # ("/home/exedev/fleet/bin/"), which an exact-string case arm misses, letting the
  # shim survive and the engine still fail closed (review finding fleet-10jb).
  # Strip trailing slashes for the COMPARISON only; the original spelling is what
  # gets kept, so every entry that is not the shim is preserved byte-for-byte.
  _norm="${_d%"${_d##*[!/]}"}"   # strip ALL trailing slashes, not just one (fleet-10jb)
  case "$_norm" in
    "$HOME/fleet/bin"|"/exe.dev/bin") ;;
    "") ;;
    *) FACTORY_PATH="${FACTORY_PATH:+$FACTORY_PATH:}$_d" ;;
  esac
done
IFS="$_IFS"
[ -n "$FACTORY_PATH" ] || FACTORY_PATH="$PATH"
echo "[factory-nightly] engine PATH (fleet/bin excluded): $FACTORY_PATH" >> "$LOG"
timeout 3h env PATH="$FACTORY_PATH" FACTORY_BUDGET_MINUTES="${FLEET_FACTORY_BUDGET_MINUTES:-30}" factory line "${FLEET_FACTORY_LINE:-project-audit}" --budget-minutes "${FLEET_FACTORY_BUDGET_MINUTES:-30}" --target "$WT" --engine "${FLEET_FACTORY_ENGINE:-pi}" --sink "${FLEET_FACTORY_SINK:-file}" "${VIS_ARGS[@]}" >> "$LOG" 2>&1
rc=$?
# Distinguish 'the audit ran' from 'the audit COULD NOT RUN' (fleet-q4cr): an andon-at-station-1
# run exits non-zero and produced no findings, so telling the coord a run 'finished' and to 'file
# beads for real findings' describes a run that never happened. The triage order is only issued
# for a run that actually completed.
if [ "$rc" -eq 0 ]; then
  STATUS="COMPLETED the audit"
  ACTION="Triage (required every night, even when the audit is clean): delegate a subagent to read the delta report, file a bead for each real NEW finding (claimed by us, not duplicating existing beads), and comment their ids + a 2-line summary in your next hub report. Findings only become beads through this triage: the nightly worktree has no Beads DB."
else
  STATUS="COULD NOT COMPLETE the audit (exit $rc - check the andon/scorecard in the log; findings are UNKNOWN, not zero)"
  ACTION="Do NOT report a clean night. Read the log, find the first station that ERRORed, and either fix the environment (re-run when it is fixed) or tell the hub what is blocking the nightly."
fi
# Concluding line in this run's own log (fleet-0qso): a human or tool reading latest.log sees the
# same verdict the coord received, without parsing the raw station output above.
echo "[factory-nightly] audit finished (exit $rc): $STATUS" >> "$LOG"
# The notification is best-effort -- a failed message must never turn a good audit red -- but the
# SCRIPT's exit status must be the AUDIT's status (fleet-xox9): with `fleet-send ... || true` as the
# last statement the script always exited 0, so systemd recorded ExecMainStatus=0 for a nightly that
# halted at station 1, which is the same "could not run" reading as "clean night" this task removed
# one layer down. Nothing in the fleet reads this status today (no OnFailure=, no unit health check;
# the watchdog and inbox only look at fleet-sdk-host), so a non-zero exit now surfaces an honest
# failure in `systemctl status fleet-factory.service` without breaking the timer (Persistent=true
# reschedules regardless of the previous run's result).
FLEET_LANE=factory timeout 30 "$HOME/fleet/bin/fleet-send" "$FLEET_VM" coord \
  "Nightly software-factory ${FLEET_FACTORY_LINE:-project-audit} on origin/$D@$sha (factory@$FACTORY_REV) $STATUS. Log: $LOG (latest run: ~/.fleet/factory/latest.log); reports: ~/agents/reports and the target's delta report. $ACTION" || true
exit "$rc"

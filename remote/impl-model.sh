#!/usr/bin/env bash
# impl-model.sh <bead>            — print the model of the lane that OWNS <bead> (its assignee), falling back
#                                   to the model of the lane that is running this script (the spawner), or
#                                   print nothing when neither is determinable. Read-only, and an empty answer
#                                   is a valid answer: this is the shape lanes.sh has always called.
# impl-model.sh --explain <bead>  — the same resolution, and also WHICH step produced it and, when the owner
#                                   could not be resolved, WHY. Prints exactly three lines:
#                                     model=<model or empty>
#                                     source=<owner|owner-pointer|spawner|none>
#                                     reason=<empty when the owner resolved, else the short code below>
#                                   A caller that reads the plain form keeps its behaviour: the flag is additive
#                                   and a resolver that ignores it returns the same empty answer it does today.
#
# WHY THIS EXISTS (fleet-ccfq): a reviewer lane spawned with no explicit model resolves from a rotation
# that never consulted the implementer, so on a VM whose default equals the implementer's model the review
# was SAME-FAMILY while looking fine - observed twice (web-uplift's P2 security fix, fleet-ql8a). The
# SUBAGENT picker already enforces cross-family via its parent-provider skip (pick_subagent_model); this
# helper gives the LANE spawn path (lanes.sh spawn, run-lane.sh re-pick) the same knowledge: whose work
# will this lane review, and what model does that lane run?
#
# WHY IT NOW SAYS SO (fleet-idjsf): an UNGUARDED spawn used to be indistinguishable from a guarded one as
# soon as the caller looked at the conf - the guard resolved nothing, excluded nothing, and the lane's own
# state said `IMPL_MODEL=''` exactly as a guarded lane's would if the implementer's model was simply not
# written down. A same-family green then looked like a qualified verdict until the reviewer volunteered its
# own family. So the resolution now reports its step and its failure, and lanes.sh records that in the conf
# (IMPL_UNRESOLVED) and in the lane's log.
#
# Resolution order, each step best-effort:
#   1. the bead's assignee lane, from `bd show <bead>`, read from the lane's OWN RUN RECORDS:
#        a. ~/.fleet/lanes/<lane>.state.json .model - the runtime host's view of the model in use
#        b. the newest `start <lane> sid=... model=<X>` line in ~/.fleet/lanes/<lane>.log - what it booted with
#        c. ~/.fleet/lanes/<lane>.model - the mutable POINTER (fleet-nwjy: written with the model run-lane
#           ASKED for, rewritten on failover, absent on a rotation spawn, so it is the weakest of the three
#           and it is why this file used to guard the wrong family: measured 2026-10-15, a reviewer lane ran
#           on openai-codex/gpt-6-sol while its pointer said deepseek/deepseek-flash, the implementer's own
#           family)
#      An owner that resolves but has NO model record is NOT a fall-through to step 2: it is
#      reason=owner-not-local. Guarding against the spawner's family when the owner is known and different is
#      the same wrong-family bug in a new coat.
#   2. the spawning lane itself (~/.fleet/lanes/$FLEET_LANE.model and the same run records) - the parent,
#      like the subagent path. Used only when no owner could be named at all (bead-unassigned /
#      bead-not-visible), and the reason says so.
#   3. nothing (caller must proceed UNGUARDED and say so; the verdict-time provenance check is the
#      backstop, fleet-ry7m).
#
# bd's database is chosen by working directory (like git), and the caller's directory is NOT under our
# control: the systemd unit and the coordinator both run from ~/journal, which holds the journal master
# DB, not the project beads. So the assignee lookup walks the candidate checkouts - the caller's own
# directory first, then $FLEET_REPO_DIR, ~/$FLEET_PROJECT and ~/fleet (the hub's tooling checkout) -
# until one of them knows the bead (review round-1 P1: from ~/journal the resolver used to return empty
# and silently fall back to the SPAWNER's model, which guards the wrong family). fleet-idjsf (d): that
# walk now DISTINGUISHES "no candidate could show the bead" (bead-not-visible) from "the bead is visible
# and has no assignee" (bead-unassigned), so a broken lookup cannot silence the guard without saying so.
set -uo pipefail
explain=0
if [ "${1:-}" = "--explain" ]; then explain=1; shift; fi
bead=${1:-}
vm=${FLEET_VM:-$(hostname -s)}
LD="$HOME/.fleet/lanes"

emit() { # emit <model> <source> <reason>
  if [ "$explain" = 1 ]; then
    printf 'model=%s\nsource=%s\nreason=%s\n' "$1" "$2" "$3"
  elif [ -n "$1" ]; then
    printf '%s\n' "$1"
  fi
}

# The model a lane actually ran on, weakest source last - the same authority order `lanes.sh list` reports
# with (fleet-nwjy). Prints the model and returns 0, or prints nothing and returns 1.
run_model() { # run_model <lane>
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

who=""; seen=0
if [ -z "$bead" ]; then :
elif [[ $bead =~ ^(gh|pr)#([0-9]+)$ ]]; then
  # GitHub work (FLEET_BEADS=off VMs, or any gh#/pr# spawn): the author is the lane whose conf names this item,
  # else the lane whose worktree has the PR's head branch checked out.
  num=${BASH_REMATCH[2]}
  for c in "$LD"/*.conf; do grep -qE "^BEAD=['\"]?$bead['\"]?\$" "$c" 2>/dev/null && { who="$vm-$(basename "$c" .conf)"; break; }; done
  if [ -z "$who" ] && command -v gh >/dev/null 2>&1; then
    repo=$(cat "$HOME/.fleet/repo" 2>/dev/null)
    heads=$( { GH_HOST=github.int.exe.xyz timeout 20 gh pr view "$num" -R "$repo" --json headRefName -q .headRefName 2>/dev/null
               GH_HOST=github.int.exe.xyz timeout 20 gh pr list -R "$repo" --search "$num in:body" --json headRefName -q '.[].headRefName' 2>/dev/null; } | sort -u)
    for c in "$LD"/*.conf; do
      wd=$(sed -nE "s/^WORKDIR=['\"]?([^'\"]*)['\"]?$/\1/p" "$c"); [ -d "$wd" ] || continue
      br=$(git -C "$wd" rev-parse --abbrev-ref HEAD 2>/dev/null)
      [ -n "$br" ] && grep -qxF "$br" <<<"$heads" && { who="$vm-$(basename "$c" .conf)"; break; }
    done
  fi
  seen=1
elif command -v bd >/dev/null 2>&1; then
  for dir in "" "${FLEET_REPO_DIR:-}" "$HOME/${FLEET_PROJECT:-}" "$HOME/fleet"; do
    [ -n "$dir" ] && [ ! -d "$dir" ] && continue
    if [ -n "$dir" ]; then
      if out=$(timeout 30 bd -C "$dir" show "$bead" 2>/dev/null); then seen=1; fi
    else
      if out=$(timeout 30 bd show "$bead" 2>/dev/null); then seen=1; fi
    fi
    who=$(grep -oE 'Assignee: [a-z0-9][a-z0-9-]*' <<<"$out" | head -1 | sed 's/^Assignee: //')
    [ -n "$who" ] && break
  done
fi

if [ -n "$who" ]; then
  lane=${who#"$vm"-}
  if [ "$lane" != "$who" ]; then
    if m=$(run_model "$lane"); then
      emit "$m" owner ""
      exit 0
    fi
    if [ -s "$LD/$lane.model" ]; then
      # fleet-zkcc9 (reviewer zai/glm-5.3): a POINTER is not a record. It is the model run-lane.sh asked for,
      # the runtime rewrites it on failover, and a rotation spawn leaves it stale - which is exactly how the
      # wrong-family bug this file exists for happened in the first place. Using it is better than excluding
      # nothing (it is the only claim we have about the owner), but it is a GUESS and the caller must be able
      # to see that: the family is applied AND the reason is set, so the lane is marked unguarded rather than
      # looking verified.
      emit "$(tr -d '[:space:]' < "$LD/$lane.model")" owner-pointer "owner-pointer-only: the model is the mutable pointer, not a run record leaf on this VM"
      exit 0
    fi
  fi
  # Either the owner is on ANOTHER VM (the assignee is not '<this-vm>-<lane>', so we cannot read its model
  # here) or it is ours and has no record: both are owner-not-local, and neither is a reason to guard on the
  # SPAWNER's family and call it a guard (fleet-idjsf). Say which step failed instead.
  emit "" none "owner-not-local: assignee '$who' has no run record and no model file on this VM"
  exit 0
fi

r="bead-not-visible: no candidate checkout's bd could show bead '$bead'"
[ "$seen" = 1 ] && r="bead-unassigned: bead '$bead' names no assignee"
[ -z "$bead" ] && r="no-bead: no bead id was given"

if [ -n "${FLEET_LANE:-}" ]; then
  if m=$(run_model "$FLEET_LANE"); then
    emit "$m" spawner "$r"
    exit 0
  fi
  if [ -s "$LD/$FLEET_LANE.model" ]; then
    emit "$(tr -d '[:space:]' < "$LD/$FLEET_LANE.model")" spawner "$r"
    exit 0
  fi
fi

emit "" none "$r"
exit 0

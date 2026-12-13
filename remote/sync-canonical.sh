#!/usr/bin/env bash
# sync-canonical.sh — keep ~/<project> an exact mirror of origin/<default>.
# Repos are also pushed from OUTSIDE this fleet (Paul, other agents, GitHub UI), so origin can move,
# rewind or be force-pushed at any time. No lane writes the canonical checkout, so it is always safe to
# reset it — unless someone broke that rule, in which case we keep their work and warn instead.
set -uo pipefail
source "$HOME/.fleet/env" 2>/dev/null
# The hygiene timer cannot report being disabled; check from the independent 5-minute mirror tick.
if ! bash "$HOME/fleet/remote/disk-hygiene-health.sh"; then
  echo "$(date -u +%FT%TZ) disk-hygiene-health FAILED: fix the timer before disk pressure blocks landings" >> "$HOME/.fleet/provision-warnings"
fi
P=$(cat "$HOME/.fleet/project" 2>/dev/null || echo "${FLEET_PROJECT:-}")
D=$(cat "$HOME/.fleet/default-branch" 2>/dev/null || echo main)

HUB_VM="${FLEET_HUB:-fleet-manager}"
curr_vm="${FLEET_VM:-$(cat "$HOME/.fleet/vm" 2>/dev/null || echo "")}"

is_hub=0
if [ "$curr_vm" = "$HUB_VM" ] || [ "$P" = "fleet-manager" ]; then
  is_hub=1
fi

env_repo_dir=""
if [ "$is_hub" = 0 ] && [ -f "$HOME/fleet/remote/disk-pressure.py" ]; then
  nice -n 15 python3 "$HOME/fleet/remote/disk-pressure.py" --apply ||
    echo "$(date -u +%FT%TZ) disk-pressure sweep failed" >> "$HOME/.fleet/provision-warnings"
fi
env_proj_dir=""
if [ -f "$HOME/.fleet/env" ]; then
  env_rc=0
  env_err=$(env -i HOME="$HOME" bash -c 'set -e; . "$HOME/.fleet/env"; printf "%s\n%s\n" "${FLEET_REPO_DIR:-}" "${FLEET_PROJECT_DIR:-}"' 2>&1) || env_rc=$?
  env_rc=${env_rc:-0}
  if [ "$env_rc" -eq 0 ]; then
    read -r env_repo_dir env_proj_dir <<< "$(echo "$env_err" | tr '\n' ' ')"
  else
    echo "$(date -u +%FT%TZ) canonical sync REFUSING: cannot read ~/.fleet/env (exit $env_rc): $env_err" >> "$HOME/.fleet/provision-warnings"
    echo "sync-canonical: REFUSING: cannot read ~/.fleet/env (exit $env_rc): $env_err" >&2
    exit 1
  fi
fi

repo_dir=""
if [ -n "$env_repo_dir" ] && [ -d "$env_repo_dir/.git" ]; then
  repo_dir="$env_repo_dir"
elif [ -n "$env_proj_dir" ] && [ -d "$env_proj_dir/.git" ]; then
  repo_dir="$env_proj_dir"
elif [ -n "$P" ] && [ -d "$HOME/$P/.git" ]; then
  repo_dir="$HOME/$P"
elif [ "$is_hub" -eq 1 ] && [ -d "$HOME/fleet/.git" ]; then
  repo_dir="$HOME/fleet"
fi

if [ -n "$env_repo_dir" ] && [ ! -d "$env_repo_dir/.git" ]; then
  echo "$(date -u +%FT%TZ) canonical sync REFUSING: FLEET_REPO_DIR ($env_repo_dir) is not a git repository" >> "$HOME/.fleet/provision-warnings"
  echo "sync-canonical: REFUSING: FLEET_REPO_DIR ($env_repo_dir) is not a git repository" >&2
  exit 1
fi

[ -n "$repo_dir" ] && cd "$repo_dir" || exit 0

repo_display="${repo_dir#$HOME/}"
[ "$repo_display" != "$repo_dir" ] && repo_display="~/$repo_display" || repo_display="$repo_dir"
# Fetch the one ref this script uses, under a lock and with an EXPLICIT FORCING refspec. Several lanes
# share this .git and fetch concurrently, and on 2026-10-04 chrome-agent-platform found
# refs/remotes/origin/<default> MISSING ENTIRELY (not merely locked), which broke merge-base/diff/rebase
# for all four lanes mid-landing. Hardening against that SUSPECTED cause (a five-minute --prune fetch
# racing a lane's, with an interrupted prune deleting the ref — suspicion, not proof: prune normally
# runs after a successful fetch and I could not construct the deletion): an explicit refspec does not
# depend on prune to maintain this ref, and a lock stops this script racing a lane's fetch.
# The leading '+' is load-bearing: writing our own refspec drops the implicit force-update that
# remote.origin.fetch provides, so without it the first force-push to $D would be REJECTED as
# non-fast-forward and the checkout would silently stay behind.
# Nothing here prunes any more, so stale refs/remotes/origin/* can accumulate; that is cosmetic and
# any pruning belongs in provision.sh, which runs when no lane is mid-git — never in this job.
if ! exec 9>"$HOME/.fleet/sync-canonical.lock" 2>/dev/null; then
  echo "$(date -u +%FT%TZ) canonical sync skipped: cannot open the fetch lock" >> "$HOME/.fleet/provision-warnings"; exit 0
fi
if ! flock -w 120 9 2>/dev/null; then
  echo "$(date -u +%FT%TZ) canonical sync skipped: another sync holds the fetch lock (next tick in 5 min)" >> "$HOME/.fleet/provision-warnings"; exit 0
fi
if ! timeout 120 git fetch -q origin "+refs/heads/$D:refs/remotes/origin/$D"; then
  # Distinguish the two repairs: a missing ref is fixed by fetching it, a failed fetch is a network
  # or auth problem. Never fall through to the reset: that would reset against whatever ref exists.
  if git rev-parse --verify -q "refs/remotes/origin/$D" >/dev/null; then
    echo "$(date -u +%FT%TZ) canonical fetch of $D FAILED (ref still present, may be stale); not resetting" >> "$HOME/.fleet/provision-warnings"
  else
    echo "$(date -u +%FT%TZ) canonical fetch of $D FAILED and refs/remotes/origin/$D is MISSING; not resetting" >> "$HOME/.fleet/provision-warnings"
  fi
  exit 0
fi
rescue_branch() {
  local b_base="fleet/rescued-$(date -u +%Y%m%d%H%M%S)"
  local b="$b_base"
  local seq_num=1
  while git rev-parse --verify -q "refs/heads/$b" >/dev/null 2>&1; do
    b="$b_base-$seq_num"
    seq_num=$((seq_num + 1))
  done
  if git branch "$b" HEAD 2>/dev/null; then
    echo "$b"
    return 0
  fi
  return 1
}

# bd rewrites TRACKED files under .beads (config.yaml, .gitignore) as tracker-local state whose source
# of truth is the Dolt ref, so that churn is not lane work and must not block the mirror for ever.
beads_dirt=$(git status --porcelain --untracked-files=no -- .beads)
if [ -n "$(git status --porcelain --untracked-files=no -- . ':(exclude).beads')" ]; then
  echo "$(date -u +%FT%TZ) canonical $repo_display is dirty (uncommitted changes); not touching it" >> "$HOME/.fleet/provision-warnings"; exit 0
fi

# Check if any local file (including untracked or ignored) occupies a path tracked by origin that would be clobbered (fleet-xhi8)
collision=0
collision_file=""
# fleet-2ry8: capture the candidates FIRST, with a failure path that refuses. Run inside a process substitution
# with `|| true`, a FAILED diff-tree produced NO candidates, the loop below found nothing to protect, and the
# script reset the canonical checkout over local files - in the one file whose whole job is to refuse exactly
# that. Printing is deliberate: this file resets checkouts, so a silent failure here IS the hazard.
diff_candidates=$(mktemp "$HOME/.fleet/diff-candidates-XXXXXX")
if ! git diff-tree --no-renames -r -z --name-only --diff-filter=A "HEAD" "refs/remotes/origin/$D" > "$diff_candidates" 2>/dev/null; then
  rm -f "$diff_candidates"
  echo "$(date -u +%FT%TZ) canonical $repo_display failed to enumerate diff-tree candidates against $D; not resetting" >> "$HOME/.fleet/provision-warnings"
  echo "sync-canonical: REFUSING: could not enumerate reset candidates against $D; not resetting" >&2
  exit 0
fi
while IFS= read -r -d '' f; do
  [ -z "$f" ] && continue
  # If target file f is a directory on disk, check if it contains any untracked or ignored files (review finding)
  # NOTE (fleet-2ry8): plain `git ls-files --others` ALREADY lists ignored files - the --ignored /
  # --exclude-standard flags FILTER its output, they do not add to it. The rescued change that arrived with
  # this bead added a second, longer invocation here on the belief that ignored files were invisible;
  # measured on a scratch repo (an ignored file inside an excluded directory), BOTH forms return the same
  # path, so the extra call was dropped rather than left in a safety check as a no-op with a false comment.
  # The list above already said 'untracked or ignored', and that is accurate.
  if [ -d "$f" ] && [ -n "$(git ls-files --others -- ":(literal)$f" 2>/dev/null)" ]; then
    collision=1
    collision_file="$f"
    break
  fi
  check_path="$f"
  while [ -n "$check_path" ] && [ "$check_path" != "." ]; do
    if [ -e "$check_path" ] || [ -L "$check_path" ]; then
      # Only untracked local paths are collisions; git cleanly transitions tracked paths (review finding)
      # Use :(literal) so glob characters like [] in filenames are not matched against other tracked files
      if ! git ls-files --error-unmatch -- ":(literal)$check_path" >/dev/null 2>&1; then
        if [ "$check_path" = "$f" ]; then
          collision=1
          collision_file="$check_path"
          break 2
        elif [ ! -d "$check_path" ]; then
          collision=1
          collision_file="$check_path"
          break 2
        fi
      fi
    fi
    check_path=$(dirname "$check_path")
  done
done < "$diff_candidates"
rm -f "$diff_candidates"
if [ "$collision" -eq 1 ]; then
  echo "$(date -u +%FT%TZ) canonical $repo_display has local file colliding with reset target $D ($collision_file); not resetting" >> "$HOME/.fleet/provision-warnings"
  exit 0
fi

# fleet-xhi8: a clean checkout off $D is safe to reset back to $D (keep preserve-and-warn only for
# dirty trees with uncommitted changes). If the off-$D branch carries local unpushed commits,
# rescue them to a branch before resetting.
curr_branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")
if [ -n "$curr_branch" ] && [ "$curr_branch" != "$D" ]; then
  ahead_branch=0
  if git rev-parse --verify -q "refs/remotes/origin/$curr_branch" >/dev/null 2>&1; then
    if ! ahead_branch=$(git rev-list --count "refs/remotes/origin/$curr_branch..HEAD" 2>/dev/null); then
      echo "$(date -u +%FT%TZ) canonical $repo_display failed to count ahead commits on $curr_branch; not resetting" >> "$HOME/.fleet/provision-warnings"
      exit 0
    fi
  elif git rev-parse --verify -q "refs/remotes/origin/$D" >/dev/null 2>&1; then
    if ! ahead_branch=$(git rev-list --count "refs/remotes/origin/$D..HEAD" 2>/dev/null); then
      echo "$(date -u +%FT%TZ) canonical $repo_display failed to count ahead commits on $curr_branch against $D; not resetting" >> "$HOME/.fleet/provision-warnings"
      exit 0
    fi
  else
    ahead_branch=1
  fi
  if [ "$ahead_branch" -gt 0 ]; then
    b=$(rescue_branch) || b=""
    if [ -z "$b" ]; then
      echo "$(date -u +%FT%TZ) canonical $repo_display failed to create rescue branch for $curr_branch; not resetting" >> "$HOME/.fleet/provision-warnings"
      exit 0
    fi
    echo "$(date -u +%FT%TZ) canonical $repo_display had $ahead_branch local commit(s) on $curr_branch; saved as $b before switching to $D" >> "$HOME/.fleet/provision-warnings"
  else
    echo "$(date -u +%FT%TZ) canonical $repo_display was on clean pushed $curr_branch; switching to $D" >> "$HOME/.fleet/provision-warnings"
  fi
  # Switch to $D without resetting $D's pointer, so unpushed commits on $D are preserved for rescue below.
  # If checkout fails (e.g. untracked files colliding with tracked files on $D), stop and warn.
  # Pass --no-overwrite-ignore so untracked ignored files are not overwritten by branch checkout (review finding)
  if ! git checkout -q --no-overwrite-ignore "$D" 2>/dev/null; then
    if ! git checkout -q --no-overwrite-ignore -b "$D" "refs/remotes/origin/$D" 2>/dev/null; then
      echo "$(date -u +%FT%TZ) canonical $repo_display failed to switch to $D; not resetting" >> "$HOME/.fleet/provision-warnings"
      exit 0
    fi
  fi
  if [ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" != "$D" ]; then
    echo "$(date -u +%FT%TZ) canonical $repo_display is still off $D; not resetting" >> "$HOME/.fleet/provision-warnings"
    exit 0
  fi
fi

# Tracker churn does not block the reset, but it is still discarded, so record it and keep a patch.
if [ -n "$beads_dirt" ]; then
  patch="$HOME/.fleet/rescued-$(date -u +%Y%m%d%H%M%S).beads.patch"
  git diff HEAD --binary -- .beads > "$patch" 2>/dev/null || true
  echo "$(date -u +%FT%TZ) canonical $repo_display had tracker-local .beads changes; saved to ${patch##*/} and reset" >> "$HOME/.fleet/provision-warnings"
fi
if ! ahead=$(git rev-list --count "refs/remotes/origin/$D..HEAD" 2>/dev/null); then
  echo "$(date -u +%FT%TZ) canonical $repo_display failed to count ahead commits against refs/remotes/origin/$D; not resetting" >> "$HOME/.fleet/provision-warnings"
  exit 0
fi
if [ "$ahead" -gt 0 ]; then
  b=$(rescue_branch) || b=""
  if [ -z "$b" ]; then
    echo "$(date -u +%FT%TZ) canonical $repo_display failed to create rescue branch for $ahead local commit(s); not resetting" >> "$HOME/.fleet/provision-warnings"
    exit 0
  fi
  echo "$(date -u +%FT%TZ) canonical $repo_display had $ahead local commit(s); saved as $b before resetting" >> "$HOME/.fleet/provision-warnings"
fi
git reset -q --hard "refs/remotes/origin/$D"

# Pre-warm the dependency store for main's lockfile (fleet-deps: npm ci once per lockfile per VM; every
# worktree then hard-links it). Low priority, bounded, through the heavy queue.
[ -f package.json ] && { nice -n 15 timeout -k 30 900 fleet-heavy fleet-deps >/dev/null 2>&1 || echo "$(date -u +%FT%TZ) canonical $repo_display fleet-deps failed" >> "$HOME/.fleet/provision-warnings"; }

# Hourly: remove fleet/* branches whose content has fully landed (merge-queue noise otherwise).
st="$HOME/.fleet/prune-landed.stamp"
if [ ! -f "$st" ] || [ $(( $(date +%s) - $(stat -c %Y "$st") )) -gt 3600 ]; then
  touch "$st"; exec 9>&-; timeout 600 bash "$HOME/fleet/remote/prune-landed.sh" || true
  # daily: unmerged remote branches -> one triage bead for the coord (only when the set changed)
  bt="$HOME/.fleet/branch-triage.stamp"
  if [ ! -f "$bt" ] || [ $(( $(date +%s) - $(stat -c %Y "$bt") )) -gt 86400 ]; then touch "$bt"; timeout 600 bash "$HOME/fleet/remote/branch-triage.sh" || true; fi
fi

# THE REVIEW CADENCE (docs/reviews.md). Deterministic, bead-producing, no new scheduler: daily = landed changes
# with no `reviewed` label + findings nobody touched -> one `review-sweep` bead for the coord; weekly = a deeper
# pass over the week as a whole (`review-weekly`); monthly = an `architecture-pass` for the architect role.
# Each writes beads (and one line to coord) only when there is something to do, and its stamp keeps it off the
# 5-minute path. Deliberately OUTSIDE the hourly block above so a pass starts within ~5 minutes of its stamp
# expiring rather than up to an hour later. The escalation for anything left unreviewed is inside the script.
for cad in daily:86400 weekly:604800 monthly:2592000; do
  m=${cad%%:*}; age=${cad##*:}; st="$HOME/.fleet/review-$m.stamp"
  if [ ! -f "$st" ] || [ $(( $(date +%s) - $(stat -c %Y "$st") )) -gt "$age" ]; then
    touch "$st"; timeout 600 bash "$HOME/fleet/remote/review-cadence.sh" "--$m" || true
  fi
done

# GitHub board watcher (github-issues VMs only; the script exits at once elsewhere): wakes pr-steward / planner /
# triager only when a PR head, a next-wave task or an external issue changed. Every ~10 min, behind a stamp.
gw="$HOME/.fleet/gh-watch.stamp"
if [ ! -f "$gw" ] || [ $(( $(date +%s) - $(stat -c %Y "$gw") )) -gt 540 ]; then
  touch "$gw"; timeout 240 bash "$HOME/fleet/remote/gh-watch.sh" || true
fi

# Weekly Dolt GC (fleet-fpoh5, fleet-w8rr): weekly bd gc --full to reclaim storage generations.
gc_stamp="$HOME/.fleet/bd-gc.stamp"
if [ -d .beads ] && ! grep -qE '^[[:space:]]*(export[[:space:]]+)?FLEET_BEADS=["\x27]?off' "$HOME/.fleet/local.conf" 2>/dev/null && { [ ! -f "$gc_stamp" ] || [ $(( $(date +%s) - $(stat -c %Y "$gc_stamp" 2>/dev/null || stat -f %m "$gc_stamp" 2>/dev/null || echo 0) )) -gt 604800 ]; }; then
  touch "$gc_stamp"
  timeout 1800 bd gc --full >/dev/null 2>&1 || true
fi

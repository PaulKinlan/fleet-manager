#!/usr/bin/env bash
# prune-landed.sh — delete REMOTE branches whose every commit is already in the default branch (by patch
# content, so rebased/cherry-picked landings count), then local worktrees/branches likewise (below).
# Paul (2026-10-06): merged remote branches should be deleted, whoever made them. Rules:
#   - never the default branch, __dolt_remote_info__ (Dolt's beads data), gh-pages, release/*, or fleet/rescued-*
#   - fleet/* branches: once idle 1 h; anyone else's (Paul, his tmux fleet, claude/*, codex/*, bots): idle 24 h,
#     so a branch someone is still pushing to is left alone
#   - a branch with even one commit not in main is never deleted here (see branch-triage.sh for those)
set -uo pipefail
source "$HOME/.fleet/env" 2>/dev/null
P=$(cat "$HOME/.fleet/project" 2>/dev/null || echo "${FLEET_PROJECT:-}")
D=$(cat "$HOME/.fleet/default-branch" 2>/dev/null || echo main)

HUB_VM="${FLEET_HUB:-fleet-manager}"
curr_vm="${FLEET_VM:-$(cat "$HOME/.fleet/vm" 2>/dev/null || echo "")}"

unpark_branch() {
  local b=$1; [ -f "$HOME/.fleet/parked" ] || return 0
  jq --arg b "$b" 'del(.[$b])' "$HOME/.fleet/parked" > "$HOME/.fleet/parked.tmp" 2>/dev/null && mv "$HOME/.fleet/parked.tmp" "$HOME/.fleet/parked" || rm -f "$HOME/.fleet/parked.tmp"
}

is_hub=0
if [ "$curr_vm" = "$HUB_VM" ] || [ "$P" = "fleet-manager" ]; then
  is_hub=1
fi

repo_dir=""
if [ -n "$P" ] && [ -d "$HOME/$P/.git" ]; then
  repo_dir="$HOME/$P"
elif [ $is_hub -eq 1 ] && [ -d "$HOME/fleet/.git" ]; then
  repo_dir="$HOME/fleet"
fi
[ -n "$repo_dir" ] && cd "$repo_dir" || exit 0

exec 8>"$HOME/.fleet/sync-canonical.lock"
if ! flock -w "${FLEET_LOCK_WAIT:-30}" 8 2>/dev/null; then
  echo "$(date -u +%FT%TZ) prune-landed skipped: sync-canonical.lock is held" >> "$HOME/.fleet/prune.log"
  exit 0
fi

timeout 180 git fetch -q origin "+refs/heads/*:refs/remotes/origin/*" || { exec 8>&-; exit 0; }
now=$(date +%s)
for ref in $(git for-each-ref --format='%(refname)' refs/remotes/origin/); do
  b=${ref#refs/remotes/origin/}
  case $b in HEAD|"$D"|__dolt*|gh-pages|release/*|releases/*|fleet/rescued-*) continue;; esac
  # Rule 1: on the hub, NEVER touch branches outside fleet/* (fleet-qg74)
  if [ $is_hub -eq 1 ]; then
    case $b in fleet/*) ;; *) continue;; esac
  fi
  ct=$(git log -1 --format=%ct "$ref" 2>/dev/null); [ -n "$ct" ] || continue
  sha=$(git rev-parse -q --verify "$ref" 2>/dev/null); [ -n "$sha" ] || continue
  idle=$(( now - ct ))
  case $b in fleet/*) [ $idle -gt 3600 ] || continue;; *) [ $idle -gt 86400 ] || continue;; esac
  why=""
  # On the hub, remote branch deletion strictly requires ancestry in main (merge-base --is-ancestor)
  if git merge-base --is-ancestor "$ref" "refs/remotes/origin/$D" 2>/dev/null; then
    why="ancestor of $D"
  elif [ $is_hub -eq 0 ] && [ -z "$(git cherry "refs/remotes/origin/$D" "$ref" | grep '^+')" ]; then
    why="landed"
  # merging it would change nothing: its changes are already in main in another form (squash, re-done)
  elif [ $is_hub -eq 0 ] && [ "$(git merge-tree --write-tree "refs/remotes/origin/$D" "$ref" 2>/dev/null | head -1)" = "$(git rev-parse "refs/remotes/origin/$D^{tree}")" ]; then
    why="content already in main (no-op merge)"
  fi
  if [ -n "$why" ]; then
    # Protect against race: ensure remote branch still matches the evaluated SHA before deletion
    if timeout 60 git push -q origin --force-with-lease="refs/heads/$b:$sha" --delete "$b" 2>/dev/null; then
      git update-ref -d "$ref"
      unpark_branch "$b"
      echo "$(date -u +%FT%TZ) pruned remote $b: $why" >> "$HOME/.fleet/prune.log"
    fi
  fi
done

extract_bead_ids() {
  local commit_range=$1
  local pfx=$2
  local full_text
  full_text=$(git log --format='%s %b' "$commit_range" 2>/dev/null)
  [ -n "$full_text" ] || return 0
  local ids
  ids=$(echo "$full_text" | grep -oE "\b$pfx-[a-z0-9]+(\.[0-9]+)?\b" | sort -u)
  local bare
  bare=$(echo "$full_text" | grep -oE "\b[a-z0-9]{4,6}\b" | sort -u)
  for b in $bare; do
    case $b in
      main|test|true|null|none|from|with|this|feat|fix|perf|docs|chore) continue ;;
    esac
    if [ -n "$pfx" ] && bd show "$pfx-$b" --json 2>/dev/null | grep -q '"id"'; then
      ids=$(printf "%s\n%s-%s" "$ids" "$pfx" "$b")
    elif bd show "$b" --json 2>/dev/null | grep -q '"id"'; then
      ids=$(printf "%s\n%s" "$ids" "$b")
    fi
  done
  echo "$ids" | sort -u | grep -v '^$'
}

# ---- fleet/* branches that landed in ANOTHER form (2026-10-08, chrome-agent-platform: 8ebqf/l42d were
# re-done as a 0.3.603 release on main, so their branches never cherry-match and sat in the merge queue for
# hours). A fleet/* branch whose bead (named in its commits) is closed AND labelled merged, idle 2 h, is deleted.
# On the hub repo, skip this heuristic to preserve unmerged branches whose bead mentions closed work (fleet-qg74).
# The DB's own issue_prefix. Deriving it from the newest id broke on ids like '<prefix>-merge-slot'
# (chrome-agent-platform, 2026-10-19: pfx became 'chrome-agent-platform-merge', so no branch ever matched).
pfx=$(bd config get issue_prefix 2>/dev/null | tr -d '[:space:]')
[ -n "$pfx" ] || pfx=$(bd list --all --json --limit 1 2>/dev/null | jq -r '.[0].id // empty' | sed -E 's/-[a-z0-9.]+$//')
if [ $is_hub -eq 0 ] && [ -n "$pfx" ]; then
  for ref in $(git for-each-ref --format='%(refname)' refs/remotes/origin/fleet/); do
    b=${ref#refs/remotes/origin/}; case $b in fleet/rescued-*) continue;; esac
    ct=$(git log -1 --format=%ct "$ref" 2>/dev/null); [ -n "$ct" ] && [ $(( now - ct )) -gt 7200 ] || continue
    # Safety guard (fleet-x9rkb): NEVER prune a remote branch unless its content has actually landed
    # in main (git merge-tree produces the same tree as main). An unlanded round-2+ tip or unmerged
    # commit whose bead was closed earlier must NEVER be destroyed on the remote.
    merge_tree=$(git merge-tree --write-tree "refs/remotes/origin/$D" "$ref" 2>/dev/null | head -1)
    main_tree=$(git rev-parse "refs/remotes/origin/$D^{tree}" 2>/dev/null)
    [ -n "$merge_tree" ] && [ "$merge_tree" = "$main_tree" ] || continue

    ids=$(extract_bead_ids "refs/remotes/origin/$D..$ref" "$pfx")
    [ -n "$ids" ] || continue
    all_landed=1
    for id in $ids; do
      st=$(bd show "$id" --json 2>/dev/null | jq -r '.[0] | "\(.status) \((.labels // []) | (index("parked") != null or index("merge-blocked") != null))"')
      [ "$st" = "closed false" ] || { all_landed=0; break; }
    done
    sha=$(git rev-parse -q --verify "$ref" 2>/dev/null)
    if [ $all_landed = 1 ] && [ -n "$sha" ] && timeout 60 git push -q origin --force-with-lease="refs/heads/$b:$sha" --delete "$b" 2>/dev/null; then
      git update-ref -d "$ref"
      unpark_branch "$b"
      echo "$(date -u +%FT%TZ) pruned remote $b: bead(s) $(echo $ids | tr '\n' ' ')closed+merged (landed in another form)" >> "$HOME/.fleet/prune.log"
    fi
  done
fi

# ---- local worktrees + branches whose work has landed (2026-10-06: 221 worktrees across the fleet, most
# landed, up to 6.4 GB on one VM). A worktree is removed only when ALL hold:
#   - it is under ~/worktrees and no lane's conf uses it (lanes are retired via lanes.sh retire)
#   - no process has its cwd inside it (a sub-agent or gate may be working there)
#   - nothing uncommitted (tracked or untracked-not-ignored), untouched for 2 h
#   - its commits are all in origin/$D: branch -> every commit patch-equivalent in main (git cherry);
#     detached HEAD -> HEAD is an ancestor of main
# The local branch is deleted too (remote fleet/* landed branches are pruned above).
git worktree prune 2>/dev/null
inuse=" $(for f in "$HOME"/.fleet/lanes/*.conf; do ( source "$f" 2>/dev/null; echo "${WORKDIR:-}" ); done | tr '\n' ' ') "
cwds=$(for p in /proc/[0-9]*/cwd; do readlink "$p" 2>/dev/null; done | sort -u)
removed=0
while read -r w b; do
  case $w in "$HOME"/worktrees/*-factory|"$HOME"/worktrees/*-merger) continue;; "$HOME"/worktrees/*) ;; *) continue;; esac
  # Rule: on the hub, only remove local worktrees and branches owned by the fleet (fleet/*)
  if [ $is_hub -eq 1 ]; then
    case ${b:-} in fleet/*) ;; *) continue;; esac
  fi
  [[ "$inuse" == *" $w "* ]] && continue
  grep -qxF "$w" <<<"$cwds" && continue; grep -q "^$w/" <<<"$cwds" && continue
  dirty=$(git -C "$w" status --porcelain 2>/dev/null) || continue
  [ -z "$dirty" ] || continue
  # Under disk pressure (<3GiB free), prune landed worktrees immediately without 2h grace period
  free_k=$(df -Pk "$HOME" 2>/dev/null | awk 'NR==2{print $4}')
  if [ "${free_k:-0}" -ge 3145728 ]; then
    [ -n "$(find "$w" -maxdepth 2 -newermt '-2 hours' -not -path '*/node_modules/*' -print -quit 2>/dev/null)" ] && continue
  fi
  squash=0
  if [ -n "$b" ]; then
    patches=$(git cherry "refs/remotes/origin/$D" "$b" 2>/dev/null) || continue
    if grep -q '^+' <<<"$patches"; then
      # Squash landing: retire only the checkout. Retain the original commits on the branch.
      [[ $is_hub = 0 && $b = fleet/* ]] || continue
      tree=$(git merge-tree --write-tree "refs/remotes/origin/$D" "$b" 2>/dev/null) || continue
      [ "$tree" = "$(git rev-parse "refs/remotes/origin/$D^{tree}")" ] || continue
      squash=1
    fi
  else
    git merge-base --is-ancestor "$(git -C "$w" rev-parse HEAD 2>/dev/null)" "refs/remotes/origin/$D" 2>/dev/null || continue
  fi
  if git worktree remove "$w" 2>/dev/null; then
    [ "$squash" = 0 ] && [ -n "$b" ] && git branch -D -q "$b" 2>/dev/null
    removed=$((removed+1)); echo "$(date -u +%FT%TZ) removed landed worktree $w ${b:-(detached)}" >> "$HOME/.fleet/prune.log"
  fi
done < <(git worktree list --porcelain | awk '/^worktree /{w=$2; b=""} /^branch /{b=substr($2,12)} /^$/{print w" "b}')
# local fleet/* branches with no worktree whose commits have all landed
for b in $(git for-each-ref --format='%(refname:short)' refs/heads/fleet/); do
  case $b in fleet/rescued-*) continue;; esac
  grep -qx "branch refs/heads/$b" <<<"$(git worktree list --porcelain)" && continue
  [ -z "$(git cherry "refs/remotes/origin/$D" "$b" 2>/dev/null | grep '^+')" ] && git branch -D -q "$b" 2>/dev/null && echo "$(date -u +%FT%TZ) deleted landed local branch $b" >> "$HOME/.fleet/prune.log"
done
# local-only fleet/* branches that landed in ANOTHER form (2026-10-19, chrome-agent-platform: 14 local
# branches 4-13 days old, never pushed, whose beads were closed+merged via re-done commits; the remote rule
# above never sees them). No worktree, idle 2 days, and EVERY bead named in its commits is closed, labelled
# merged and not parked/merge-blocked. The branch is the only copy, so it is bundled to
# ~/.fleet/archive/branches/ first (restore: git fetch <bundle> <branch>:<branch>).
if [ $is_hub -eq 0 ] && [ -n "$pfx" ]; then
  for b in $(git for-each-ref --format='%(refname:short)' refs/heads/fleet/); do
    case $b in fleet/rescued-*) continue;; esac
    grep -qx "branch refs/heads/$b" <<<"$(git worktree list --porcelain)" && continue
    ct=$(git log -1 --format=%ct "$b" 2>/dev/null); [ -n "$ct" ] && [ $(( now - ct )) -gt 172800 ] || continue
    ids=$(extract_bead_ids "refs/remotes/origin/$D..$b" "$pfx")
    [ -n "$ids" ] || continue
    all_landed=1
    for id in $ids; do
      st=$(bd show "$id" --json 2>/dev/null | jq -r '.[0] | "\(.status) \((.labels // []) | (index("merged") != null and index("parked") == null and index("merge-blocked") == null))"' 2>/dev/null)
      [ "$st" = "closed true" ] || { all_landed=0; break; }
    done
    [ $all_landed = 1 ] || continue
    arch="$HOME/.fleet/archive/branches"; mkdir -p "$arch"
    bf="$arch/$(echo "$b" | tr '/' '_').bundle"
    git bundle create -q "$bf" "refs/remotes/origin/$D..$b" 2>/dev/null || git bundle create -q "$bf" "$b" 2>/dev/null || continue
    if git branch -D -q "$b" 2>/dev/null; then
      unpark_branch "$b"
      echo "$(date -u +%FT%TZ) deleted local $b: bead(s) $(echo $ids | tr '\n' ' ')closed+merged (landed in another form); bundle $bf" >> "$HOME/.fleet/prune.log"
    fi
  done
fi
exec 8>&- 2>/dev/null || true
[ $removed -gt 0 ] && echo "prune-landed: removed $removed landed worktree(s)"
exit 0

#!/usr/bin/env bash
# branch-triage.sh — every remote branch with work NOT in main gets a decision (Paul, 2026-10-06:
# "remote branches that haven't been merged should be checked to see if they should be merged").
#
# Deterministic part (this script): list unmerged remote branches with the facts a decision needs — commits
# ahead/behind, age, author, files touched, and whether it merges cleanly onto main today. Branches that are
# landed or would merge as a no-op are deleted by prune-landed.sh, so they never show up here.
# Skipped: fleet/* (the merge driver already owns those), anything pushed to in the last 48 h (someone may be
# working on it), __dolt*/gh-pages/release/*.
# The list goes into ONE bead per project (label branch-triage) and the coord gets one message, only when the
# set of branches changed since the last run. The coord decides each: land (review -> merge queue), superseded
# (delete, with the reason on the bead), or park for Paul.
#   branch-triage.sh [--print]   (--print: just show the table)
set -uo pipefail
source "$HOME/.fleet/env" 2>/dev/null
# FLEET_BEADS=off: the repo's open PRs are the branch list (the repo's own process owns them); no triage bead.
grep -qE '^[[:space:]]*(export[[:space:]]+)?FLEET_BEADS=["\x27]?off' "$HOME/.fleet/local.conf" 2>/dev/null && { echo "branch-triage: skipped (FLEET_BEADS=off)"; exit 0; }
P=$(cat "$HOME/.fleet/project"); D=$(cat "$HOME/.fleet/default-branch" 2>/dev/null || echo main)
cd "$HOME/$P" || exit 0
timeout 180 git fetch -q origin "+refs/heads/*:refs/remotes/origin/*" || exit 0
now=$(date +%s); rows=""; n=0
for ref in $(git for-each-ref --sort=-committerdate --format='%(refname)' refs/remotes/origin/); do
  b=${ref#refs/remotes/origin/}
  case $b in HEAD|"$D"|__dolt*|gh-pages|release/*|releases/*|fleet/*) continue;; esac
  # Skip branches that have already been parked with a decision (fleet-je9e)
  if [ -f "$HOME/.fleet/parked" ] && jq -e --arg b "$b" 'has($b)' "$HOME/.fleet/parked" >/dev/null 2>&1; then
    continue
  fi
  ct=$(git log -1 --format=%ct "$ref" 2>/dev/null); [ -n "$ct" ] || continue   # deleted meanwhile
  [ $(( now - ct )) -gt 172800 ] || continue
  ahead=$(git cherry "refs/remotes/origin/$D" "$ref" | grep -c '^+'); [ "$ahead" -gt 0 ] || continue
  behind=$(git rev-list --count "$ref..refs/remotes/origin/$D")
  age=$(( (now - $(git log -1 --format=%ct "$ref")) / 86400 ))
  files=$(git diff --name-only "refs/remotes/origin/$D...$ref" | wc -l)
  if git merge-tree --write-tree "refs/remotes/origin/$D" "$ref" >/dev/null 2>&1; then clean=clean; else clean=CONFLICTS; fi
  who=$(git log -1 --format=%an "$ref" | tr '[\000-\037\177]' ' ' | tr '|' '/' | tr -s ' ' | cut -c1-40)
  subj=$(git log -1 --format=%s "$ref" | tr '[\000-\037\177]' ' ' | tr '|' '/' | tr -s ' ' | cut -c1-90)
  rows+="| \`$b\` | +$ahead/-$behind | ${age}d | $files | $clean | $who | $subj |"$'\n'; n=$((n+1))
done
table="| branch | commits ahead/behind main | last push | files | merge onto main | author | last commit |"$'\n'"|---|---|---|---|---|---|---|"$'\n'"$rows"
[ "${1:-}" = --print ] && { echo "$n unmerged branch(es) needing a decision"; printf '%s' "$table"; exit 0; }

stamp="$HOME/.fleet/branch-triage.sum"; sum=$(printf '%s' "$rows" | cut -d'|' -f2 | sha1sum | cut -c1-12)
[ "$n" -eq 0 ] && { rm -f "$stamp"; exit 0; }
[ "$(cat "$stamp" 2>/dev/null)" = "$sum" ] && exit 0   # same set as last time: nothing new to ask

body="Unmerged remote branches in $P that need a decision (generated $(date -u +%FT%TZ) by branch-triage.sh; landed and no-op branches are deleted automatically, fleet/* is the merge driver's, and anything pushed in the last 48 h is left alone).

For EACH branch decide one of:
- LAND: it is wanted and not superseded -> rebase/merge onto main in a worktree, cross-family review, label the bead merge-queue (normal path; the merger lands it).
- SUPERSEDED: its intent is already in main in another form, or it was abandoned -> say why in one line here, then git push origin --delete <branch>.
- PAUL: needs a product/ownership call -> park it (fleet-park <branch> \"<question>\") and list it for Paul.
Branches from Paul's own tooling (claude/*, codex/*, Paul_Kinlan authored) may still be his: when unsure, PAUL, never delete.
Use a cheap sub-agent per batch (scout/worker on gemini-3.8-flash or deepseek-flash) to read diffs; do not run full test suites to decide.

$table"
id=$(bd list --label branch-triage --status open --json 2>/dev/null | jq -r '.[0].id // empty')
if [ -n "$id" ]; then bd comments add "$id" -f <(printf '%s' "$body") >/dev/null
else id=$(bd create -t task -p 2 -l branch-triage --silent "Branch triage: decide every unmerged remote branch in $P (land / superseded / Paul)" -d "$body"); fi
bd dolt push >/dev/null 2>&1 || { bd dolt pull >/dev/null 2>&1; bd dolt push >/dev/null 2>&1; }
echo "$sum" > "$stamp"
FLEET_LANE=branch-triage timeout 30 "$HOME/fleet/bin/fleet-send" "${FLEET_VM:-$(hostname -s)}" coord \
  "Branch triage: $n unmerged remote branch(es) in $P need a decision (land / superseded / Paul). The list with facts is on bead $id. Work through it with cheap sub-agents, record each decision on the bead, close it when every branch is decided." >/dev/null 2>&1
echo "branch-triage: $n branch(es) -> bead $id"

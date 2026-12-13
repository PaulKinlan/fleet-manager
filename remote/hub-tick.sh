#!/usr/bin/env bash
# hub-tick.sh — periodic hub upkeep (systemd timer, every 15 min).
#  * journal: pull --rebase so Paul's and others' journal edits arrive here (hub is a writer too, never force)
#  * once a day: refresh every project VM's 30-day token for the hub mailbox
set -uo pipefail
source "$HOME/.fleet/env" 2>/dev/null || true
LOG="$HOME/.fleet/hub-tick.log"; exec >> "$LOG" 2>&1; echo "--- $(date -u +%FT%TZ)"
if ! bash "$HOME/fleet/remote/disk-hygiene-health.sh"; then
  echo "$(date -u +%FT%TZ) disk-hygiene-health FAILED: fix the timer before disk pressure blocks landings" >> "$HOME/.fleet/provision-warnings"
fi
if [ -d "$HOME/journal/.git" ]; then
  cd "$HOME/journal"
  # fleet-sba6: a lane once ran a fleet-shaped `git checkout -B fleet/imp-j8pe` with cwd ~/journal (the hub coord's
  # cwd), and the next journal commit landed on that branch, silently unpushed. The journal never carries lane
  # branches, so refuse them at the ref level (reference-transaction hook, git >= 2.28) ...
  hook=.git/hooks/reference-transaction
  if ! grep -q fleet-sba6 "$hook" 2>/dev/null; then
    cat > "$hook" <<'HOOK'
#!/bin/sh
# installed by fleet remote/hub-tick.sh (fleet-sba6): the journal is never a lane worktree
[ "$1" = prepared ] || exit 0
while read -r old new ref; do
  case $ref in refs/heads/fleet/*|refs/heads/lane/*) echo "journal: refusing $ref - the journal is never a lane worktree (fleet-sba6)" >&2; exit 1;; esac
done
exit 0
HOOK
    chmod +x "$hook"
  fi
  # ... and if HEAD is off main anyway, put it back when nothing would be lost, else tell the coord.
  jbranch=$(git symbolic-ref -q --short HEAD || echo DETACHED)
  if [ "$jbranch" != main ]; then
    if [ -z "$(git status --porcelain --untracked-files=no -- . ':!.beads')" ] && [ -z "$(git log --oneline main..HEAD 2>/dev/null)" ]; then
      git checkout -q main && echo "journal: HEAD was on $jbranch with nothing unique; switched back to main (fleet-sba6)"
    else
      echo "journal: HEAD is on $jbranch with unique commits or edits; NOT moving it (fleet-sba6)"
      FLEET_LANE=hub-tick timeout 30 "$HOME/fleet/bin/fleet-send" "${FLEET_HUB:-fleet-manager}" coord "hub-tick: ~/journal HEAD is on '$jbranch', not main, and carries commits/edits main lacks - journal commits there are NOT pushed. Move them onto main (git checkout main && git cherry-pick main..$jbranch), push, delete the branch (fleet-sba6)." || true
    fi
  fi
  if ! exec 9>"$HOME/.fleet/journal.lock"; then
    echo "journal pull skipped: cannot open lock file $HOME/.fleet/journal.lock"
  elif ! flock -n 9 2>/dev/null; then
    echo "journal pull skipped: ~/.fleet/journal.lock is held (coord active? will retry next tick)"
  elif [ -d ".git/rebase-merge" ] || [ -d ".git/rebase-apply" ] || [ -f ".git/index.lock" ]; then
    echo "journal pull skipped: git rebase or index operation already active in ~/journal (coord active? will retry next tick)"
  elif [ -n "$(git status --porcelain --untracked-files=no -- . ':!.beads')" ]; then
    echo "journal has uncommitted edits; skipping pull (hub coord commits+pushes its own edits)"
  else
    git checkout -q -- .beads/issues.jsonl 2>/dev/null   # passive bd export; the Dolt DB is the source of truth
    if [ -z "$(git status --porcelain --untracked-files=no)" ]; then
      pull_err=""
      if ! pull_err=$(timeout 120 git -c rebase.autoStash=false pull -q --rebase 2>&1); then
        # Only treat as a real conflict if git halted with unmerged files or explicit conflict markers
        if [ -n "$(git ls-files -u 2>/dev/null)" ] || grep -qiE "conflict|failed to merge in the changes" <<<"$pull_err"; then
          git rebase --abort 2>/dev/null || true
          echo "journal pull --rebase failed on merge conflict; left untouched: $pull_err"
          FLEET_LANE=hub-tick timeout 30 "$HOME/fleet/bin/fleet-send" "${FLEET_HUB:-fleet-manager}" coord "hub-tick: journal pull --rebase failed (conflict with an outside edit?). Resolve in ~/journal keeping both sides." || true
        else
          # Concurrency collision, transient network, or non-conflict error: do not abort in-flight rebase or send false conflict alert
          echo "journal pull --rebase deferred ($pull_err); left untouched"
        fi
      fi
    fi
  fi
  exec 9>&-
fi
stamp="$HOME/.fleet/tokens-refreshed"
if [ ! -f "$stamp" ] || [ $(( $(date +%s) - $(stat -c %Y "$stamp") )) -gt 86400 ]; then
  timeout 300 "$HOME/fleet/bin/fleet" tokens --all && touch "$stamp"
fi

# WATCHDOG LIVENESS (2026-10-09). The watchdog is the fleet's deterministic supervisor, and NOTHING
# noticed when it died: a one-line runtime error made 32 consecutive systemd runs fail over 2h40m, and
# the only signal was Paul reading "watchdog checked 161 min ago - watchdog not running?" on the
# dashboard. A monitor cannot report its own death, so the hub tick carries the check. Alerts once an
# hour (a dead watchdog fails every 5 min; one email per incident is enough), and it says how to look.
WD_SNAP="$HOME/.fleet/watchdog/latest.json"
WD_STAMP="$HOME/.fleet/watchdog-down.alerted"
wd_age=$( [ -f "$WD_SNAP" ] && echo $(( $(date +%s) - $(stat -c %Y "$WD_SNAP") )) || echo 999999 )
if [ "$wd_age" -gt 1200 ]; then
  echo "watchdog snapshot is ${wd_age}s old (limit 1200): the watchdog is not running"
  if [ ! -f "$WD_STAMP" ] || [ $(( $(date +%s) - $(stat -c %Y "$WD_STAMP") )) -gt 3600 ]; then
    touch "$WD_STAMP"
    reasons=$(systemctl is-active fleet-watchdog.timer 2>/dev/null; systemctl is-active fleet-watchdog.service 2>/dev/null | tr '\n' ' ')
    tail_log=$(journalctl -u fleet-watchdog.service -n 3 --no-pager 2>/dev/null | tail -2 | tr '\n' ' ' | cut -c1-300)
    FLEET_LANE=hub-tick timeout 30 "$HOME/fleet/bin/fleet-send" "$FLEET_HUB" coord \
      "[watchdog] ALERT: the fleet watchdog has not completed a sweep for $((wd_age/60)) min (timer=$(systemctl is-active fleet-watchdog.timer), service=$(systemctl is-active fleet-watchdog.service)). Its last error: $tail_log . Every VM is unsupervised until this is fixed: run \`systemctl status fleet-watchdog.service\` and \`bash ~/fleet/tests/watchdog-smoke.test.sh\` (a dry run that reproduces a runtime error in seconds). Tell Paul on Telegram in one short message." || true
  fi
else
  rm -f "$WD_STAMP"
fi

# subscription logins: hub refreshes, VMs get access tokens only
timeout 600 bash "$HOME/fleet/remote/auth-broker.sh"

# RETIRE LANDED BEADS. roles/merger.md "Record" labels a bead `merged` and comments `MERGED <sha>` but does
# not close it, so every landing used to leave the bead open forever: on 2026-10-13 the hub had 467 open beads
# with 10 of them provably on main. This sweep is the missing close step (evidence-only: the recorded sha must
# be an ancestor of the default branch), and it keeps the backlog measuring work, not history.
timeout 180 bash "$HOME/fleet/bin/fleet-close-landed" --quiet \
  --repo "${FLEET_PROJECT_DIR:-$HOME/${FLEET_PROJECT:-fleet}}" || echo "fleet-close-landed failed (exit $?)"

# THE REVIEW CADENCE for the hub's own repo (~/fleet; project VMs run the same script from sync-canonical.sh,
# which is their 5-minute timer). Behind stamps so the 15-minute tick does not re-sweep, and every product of
# it is a bead: review-sweep / review-weekly / architecture-pass. See docs/reviews.md.
for cad in daily:86400 weekly:604800 monthly:2592000; do
  m=${cad%%:*}; age=${cad##*:}; st="$HOME/.fleet/review-$m.stamp"
  if [ ! -f "$st" ] || [ $(( $(date +%s) - $(stat -c %Y "$st") )) -gt "$age" ]; then
    touch "$st"; FLEET_PROJECT=fleet timeout 600 bash "$HOME/fleet/remote/review-cadence.sh" "--$m" || true
  fi
done

# Weekly Dolt GC (fleet-fpoh5, fleet-w8rr): weekly bd gc --full to reclaim storage generations.
gc_stamp="$HOME/.fleet/bd-gc.stamp"
if [ ! -f "$gc_stamp" ] || [ $(( $(date +%s) - $(stat -c %Y "$gc_stamp" 2>/dev/null || stat -f %m "$gc_stamp" 2>/dev/null || echo 0) )) -gt 604800 ]; then
  touch "$gc_stamp"
  if [ -f "$HOME/.fleet/beads-dbs" ]; then
    while read -r name dir; do
      [ -n "$name" ] && [ -n "$dir" ] || continue
      d="${dir/#\~/$HOME}"
      [ -d "$d/.beads" ] && ( cd "$d" && timeout 1800 bd gc --full >/dev/null 2>&1 || true )
    done < "$HOME/.fleet/beads-dbs"
  elif [ -d "$HOME/journal/.beads" ]; then
    ( cd "$HOME/journal" && timeout 1800 bd gc --full >/dev/null 2>&1 || true )
  fi
fi

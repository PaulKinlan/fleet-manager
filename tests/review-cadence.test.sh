#!/usr/bin/env bash
# tests/review-cadence.test.sh — regression tests for remote/review-cadence.sh.
#
# Self-contained: no network, no real beads DB, no real repo state. Each case builds a throwaway git repo, a fake
# HOME and a stub `bd` / `fleet-send`, then asserts on what the script WROTE (a log of bd calls), not only on
# what it printed. Run it directly:
#
#   bash tests/review-cadence.test.sh
#
# Why these cases: this script's whole job is to decide "is anything finished and unreviewed?", and its two
# failure modes are both quiet — reporting CLEAN when it never looked (cases 1 and 4), and reporting UNREVIEWED
# for work that is reviewed (case 3's mirror image). Both were real defects found while writing it
# (roles/lessons.md #50), and the case the coord's review brief asked about — an EMPTY beads DB — is case 2.
#
# (A directory-wide runner and CI are proposed separately — fleet-usoy; this file depends only on bash, git and
# jq so that proposal can absorb it unchanged.)
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
# CAD_OVERRIDE runs the same fixtures against another revision, which is how the before/after below was produced:
#   git show <old-sha>:remote/review-cadence.sh > /tmp/old-cad && CAD_OVERRIDE=/tmp/old-cad bash tests/review-cadence.test.sh
CAD="${CAD_OVERRIDE:-$HERE/remote/review-cadence.sh}"
PASS=0; FAIL=0
FAILED_TESTS=()
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"; mkdir -p "$HOME/.fleet" "$HOME/bin"
echo main > "$HOME/.fleet/default-branch"
export FLEET_HUB=fleet-manager FLEET_VM=test-vm FLEET_PROJECT=proj

# --- stubs -------------------------------------------------------------------
# bd: logs every call to $BD_LOG; `list --limit 0 --json` echoes $BD_DUMP; `list --label X` echoes $BD_LABEL_JSON.
# BD_FAIL=1 makes every call fail, which is how "the DB is unreadable" is simulated.
# Real bd excludes closed beads unless --status all or --all is passed.
cat > "$HOME/bin/bd" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$BD_LOG"
[ "${BD_FAIL:-0}" = 1 ] && exit 1
# fleet-lu6z: make ONLY the comments subcommand fail or hang, so the beads dump still works and the test is
# about an unreadable COMMENT LIST rather than an unreadable DB (which fleet-6fu3/4 already covers).
case "$*" in
  comments\ add*)
    # capture the -f payload so a test can assert what an EXISTING sweep bead would be told
    prev=""; for a in "$@"; do [ "$prev" = "-f" ] && cat "$a" >> "$BD_LOG" 2>/dev/null; prev="$a"; done
    printf 'tk-swp'
    exit 0
    ;;
  comments*--json*)
    [ "${BD_COMMENTS_FAIL:-0}" = 1 ] && exit 1
    # fleet-lu6z review P1-2: two top-level JSON documents, where the LAST one is a valid empty array. The old
    # validation took its status from the last document and cached this as a successful read.
    [ "${BD_COMMENTS_MULTIDOC:-0}" = 1 ] && { printf '{"error":"boom"}\n[]\n'; exit 0; }
    [ "${BD_COMMENTS_HANG:-0}" = 1 ] && sleep "${BD_COMMENTS_HANG_SECS:-3}"
    ;;
esac
case "$*" in
  list*--limit\ 0\ --json*)
    if [[ "$*" == *"--status all"* ]] || [[ "$*" == *"--all"* ]]; then
      printf '%s' "${BD_DUMP:-[]}"
    else
      if [ -n "${BD_DUMP:-}" ]; then
        jq -c '[.[] | select(.status != "closed")]' <<<"$BD_DUMP" 2>/dev/null || printf '[]'
      else
        printf '[]'
      fi
    fi
    ;;
  list*--label*)           printf '%s' "${BD_LABEL_JSON:-[]}" ;;
  comments*)
    if [ -n "${BD_COMMENTS_JSON:-}" ]; then
      if jq -e 'type=="object"' >/dev/null 2>&1 <<<"$BD_COMMENTS_JSON"; then
        jq -c --arg id "$2" '.[$id] // []' <<<"$BD_COMMENTS_JSON" 2>/dev/null || printf '[]'
      else
        printf '%s' "$BD_COMMENTS_JSON"
      fi
    else
      printf '[]'
    fi
    ;;
  create*)                 printf 'tk-n3w' ;;   # real `bd create --silent` prints just the id
  *)                       printf '[]' ;;
esac
STUB
mkdir -p "$HOME/fleet/bin"
cat > "$HOME/fleet/bin/fleet-send" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$SEND_LOG"
STUB
chmod +x "$HOME/bin/bd" "$HOME/fleet/bin/fleet-send"
export PATH="$HOME/bin:$PATH" BD_LOG="$ROOT/bd.log" SEND_LOG="$ROOT/send.log"

# The repo the script sweeps is $HOME/<FLEET_PROJECT> (on a project VM it is ~/<project>; on the hub the
# fallback is ~/fleet). Every case therefore builds its repo AT that path - a repo elsewhere is exactly the
# case the script now refuses to run in (case 7).
new_repo() {  # <days-ago> -> (re)create $HOME/proj with a `fleet/x` landing on main that many days ago
  local days=$1 d="$HOME/proj"
  rm -rf "$d"; mkdir -p "$d" && cd "$d" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
  git branch -M main
  git checkout -q -b fleet/x && echo a > a.txt && git add a.txt
  GIT_AUTHOR_DATE="$(( $(date +%s) - days*86400 )) +0000" GIT_COMMITTER_DATE="$(( $(date +%s) - days*86400 )) +0000" \
    git -c user.email=t@t -c user.name=t commit -q -m "the work"
  git checkout -q main
  GIT_AUTHOR_DATE="$(( $(date +%s) - days*86400 )) +0000" GIT_COMMITTER_DATE="$(( $(date +%s) - days*86400 )) +0000" \
    git -c user.email=t@t -c user.name=t commit -q --allow-empty -m "Merge fleet/x (tk-1a2): the work"
  echo "$d"
}
run() { : > "$BD_LOG"; : > "$SEND_LOG"; timeout 120 bash "$CAD" "$@" 2>&1; }
beads_written() { grep -qE '^(create|comments add|close)' "$BD_LOG" && echo yes || echo no; }

echo "1. a landing with no 'reviewed' label -> a sweep bead, with its id and age"
cd "$(new_repo 3)"
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"  "1a one landing found"
has "$out" "bead tk-n3w"               "1b it reports the bead id it created"
grep -q '^create' "$BD_LOG" && ok "1c a bead was created" || bad "1c a bead was created" "$(cat "$BD_LOG")"
has "$(cat "$BD_LOG")" "review-sweep" "1d labelled review-sweep"
has "$(cat "$BD_LOG")" "tk-1a2"         "1e names the bead from the landing subject"
has "$(cat "$BD_LOG")" "-a test-vm-coord" "1e2 assigned to the coord, so autopilot cannot hand it to a lane"
grep -q 'OVERDUE' "$BD_LOG" && ok "1f 3-day-old landing is called OVERDUE" || bad "1f OVERDUE marked" "expected in the bead body"
grep -q 'fleet-manager' "$SEND_LOG" && ok "1g the hub coord is told once" || bad "1g hub told" "$(cat "$SEND_LOG")"

echo "2. an EMPTY beads DB (no beads at all) still works"
cd "$(new_repo 1)"
BD_DUMP='[]'; export BD_DUMP
out=$(run --daily)
hasnt "$out" "cannot read the beads DB" "2a an empty DB is readable, not 'unreadable'"
has "$out" "1 unreviewed landing(s)"    "2b the landing is still found"
grep -q '^create' "$BD_LOG" && ok "2c bead created against an empty DB" || bad "2c bead created" "$(cat "$BD_LOG")"
grep -q 'REVIEW FINDINGS' "$BD_LOG" && ok "2d the finding section is present" || bad "2d finding section" "expected the body to carry it"

echo "3. the landing's bead carries the 'reviewed' label -> clean, and an open sweep bead is closed"
cd "$(new_repo 5)"
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":["reviewed"],"updated_at":"2026-10-09T00:00:00Z"}]'
export BD_DUMP BD_LABEL_JSON='[{"id":"tk-9b3","status":"open","created_at":"2026-10-09T00:00:00Z"}]'
out=$(run --daily)
has "$out" "clean"                    "3a reports clean"
hasnt "$out" "unreviewed landing(s)"  "3a2 does not claim unreviewed work"
grep -q '^close tk-9b3' "$BD_LOG" && ok "3b the open sweep bead is closed" || bad "3b swept bead closed" "$(cat "$BD_LOG")"
grep -q '^create' "$BD_LOG" && bad "3c no new bead for a clean repo" "$(cat "$BD_LOG")" || ok "3c no new bead created"
unset BD_LABEL_JSON

echo "4. the beads DB is UNREADABLE -> refuses to call anything unreviewed, writes nothing"
cd "$(new_repo 4)"
BD_FAIL=1; export BD_FAIL
out=$(run --daily)
has "$out" "cannot read the beads DB"  "4a says it could not look"
has "$out" "Nothing written"           "4b says it wrote nothing"
[ "$(beads_written)" = no ] && ok "4c no bead created or closed" || bad "4c nothing written" "$(cat "$BD_LOG")"
grep -q "nothing WAS MEASURED\|could not run" "$SEND_LOG" && ok "4d coord told the sweep did not run" || bad "4d coord told" "$(cat "$SEND_LOG")"
out=$(run --daily)
[ "$(wc -l < "$SEND_LOG")" -le 1 ] && ok "4e the blind warning does not repeat the same day" || bad "4e warning not repeated" "$(cat "$SEND_LOG")"
unset BD_FAIL

echo "5. no origin/main and no main -> exit 3, no bead, never a silent 'clean'"
d="$HOME/proj"; rm -rf "$d"; mkdir -p "$d" && cd "$d" && git init -q . && echo x > f && git add f \
  && git -c user.email=t@t -c user.name=t commit -q -m init && git branch -m trunk
BD_DUMP='[]'; export BD_DUMP
out=$(run --daily); rc=$?
has "$out" "neither origin/main nor main exists" "5a names the missing ref"
eq_rc=$rc; [ "$rc" = 3 ] && ok "5b exits 3 (5b got $eq_rc)" || bad "5b exit 3" "got $rc"
[ "$(beads_written)" = no ] && ok "5c wrote nothing" || bad "5c wrote nothing" "$(cat "$BD_LOG")"

echo "6. --print writes nothing at all, even with work to review"
cd "$(new_repo 3)"
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
out=$(run --print)
has "$out" "without a 'reviewed' label" "6a it reports what it would do"
[ "$(beads_written)" = no ] && ok "6b no bead written in --print" || bad "6b no bead written" "$(cat "$BD_LOG")"

echo "7. no repo anywhere -> exit 3 and say so, not a silent success"
# Both candidates are removed ($HOME/proj and the $HOME/fleet fallback, stashed and restored so the stub
# survives). With neither present the OLD revision did `cd "$REPO" || exit 0`: no output, exit 0, which reads
# as "clean" to anything that called it.
rm -rf "$HOME/proj"; mv "$HOME/fleet" "$ROOT/fleet-stash"; mkdir -p "$ROOT/elsewhere" && cd "$ROOT/elsewhere"
out=$(run --daily); rc=$?
mv "$ROOT/fleet-stash" "$HOME/fleet"
has "$out" "no git repo to sweep" "7a names what is missing"
[ "$rc" = 3 ] && ok "7b exits 3" || bad "7b exits 3" "got $rc"
[ "$(beads_written)" = no ] && ok "7c wrote nothing" || bad "7c wrote nothing" "$(cat "$BD_LOG")"

echo "8. fleet-ta7w: an OLDER open bead first in the dump must not hide a fresh one (no duplicate pass bead)"
cd "$(new_repo 3)"
old_date=$(date -u -d '20 days ago' +%Y-%m-%dT%H:%M:%SZ); fresh_date=$(date -u -d '1 hour ago' +%Y-%m-%dT%H:%M:%SZ)
BD_DUMP='[{"id":"tk-old","title":"Weekly deep review: proj, week to 2026-09-19 (5 landing(s))","status":"open","labels":["review-weekly"],"created_at":"'"$old_date"'"},
          {"id":"tk-new","title":"Weekly deep review: proj, week to 2026-10-09 (7 landing(s))","status":"open","labels":["review-weekly"],"created_at":"'"$fresh_date"'"}]'
export BD_DUMP
out=$(run --weekly)
grep -q '^create' "$BD_LOG" && bad "8a no duplicate weekly bead" "$(cat "$BD_LOG")" || ok "8a no duplicate weekly bead"
grep -q '^comments add tk-new' "$BD_LOG" && ok "8b the FRESH bead is reused, not slot 0" || bad "8b fresh bead reused" "$(cat "$BD_LOG")"
has "$out" "updating the open review-weekly bead" "8c it says it is updating an existing pass bead"

echo "9. the monthly pass is per calendar month, not a 6-day staleness window"
# (a) an open architecture-pass bead from THIS month -> comment on it, no duplicate
this_month=$(date -u +%Y-%m); last_month=$(date -u -d '2 months ago' +%Y-%m)
BD_DUMP='[{"id":"tk-mo1","title":"Monthly architecture pass: proj, '"$this_month"'","status":"open","labels":["architecture-pass"],"created_at":"'"$(date -u -d '9 days ago' +%Y-%m-%dT%H:%M:%SZ)"'"}]'
export BD_DUMP
: > "$BD_LOG"; run --monthly >/dev/null
grep -q '^create' "$BD_LOG" && bad "9a this month's open pass bead is reused (9 days old, past the old 6d window)" "$(cat "$BD_LOG")" || ok "9a this month's open pass bead is reused"
grep -q '^comments add tk-mo1' "$BD_LOG" && ok "9b the comment goes on that bead" || bad "9b comment on it" "$(cat "$BD_LOG")"
# (b) an open architecture-pass bead from a PREVIOUS month -> this month's pass is a NEW bead
BD_DUMP='[{"id":"tk-mo2","title":"Monthly architecture pass: proj, '"$last_month"'","status":"open","labels":["architecture-pass"],"created_at":"'"$(date -u -d '40 days ago' +%Y-%m-%dT%H:%M:%SZ)"'"}]'
export BD_DUMP
: > "$BD_LOG"; run --monthly >/dev/null
grep -q '^create' "$BD_LOG" && ok "9c last month's bead does not suppress this month" || bad "9c a new monthly bead is created" "$(cat "$BD_LOG")"

echo "10. an unreadable beads DB means the batch passes file nothing (no blind duplicates)"
BD_FAIL=1; export BD_FAIL
: > "$BD_LOG"; out=$(run --weekly)
has "$out" "idempotency cannot be checked" "10a says why it is not filing"
[ "$(beads_written)" = no ] && ok "10b nothing written" || bad "10b nothing written" "$(cat "$BD_LOG")"
unset BD_FAIL

echo "11. closed beads with reviewed label are loaded and recognized as clean (fleet-qfs6)"
cd "$(new_repo 2)"
BD_DUMP='[{"id":"tk-1a2","title":"Closed work","status":"closed","labels":["reviewed"],"updated_at":"2026-10-08T00:00:00Z"}]'
export BD_DUMP
out=$(run --daily)
has "$out" "clean" "11a closed reviewed bead reports clean"
hasnt "$out" "unreviewed landing(s)" "11b closed reviewed bead does not report unreviewed landings"
grep -q '^create' "$BD_LOG" && bad "11c no bead created for closed reviewed work" "$(cat "$BD_LOG")" || ok "11c no bead created for closed reviewed work"

echo "12. bead IDs with underscores are preserved and resolved (fleet-qfs6)"
d="$HOME/proj"; rm -rf "$d"; mkdir -p "$d" && cd "$d" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
git branch -M main
old_ts=$(( $(date +%s) - 2*86400 ))
git checkout -q -b fleet/showcase && echo b > b.txt && git add b.txt
GIT_AUTHOR_DATE="@$old_ts" GIT_COMMITTER_DATE="@$old_ts" git -c user.email=t@t -c user.name=t commit -q -m "work with underscores"
git checkout -q main
GIT_AUTHOR_DATE="@$old_ts" GIT_COMMITTER_DATE="@$old_ts" git merge -q --no-ff fleet/showcase -m "Merge fleet/showcase (chrome_platform_showcase-abc1)"
# When unreviewed: must appear
BD_DUMP='[{"id":"chrome_platform_showcase-abc1","title":"Underscore bead","status":"open","labels":[],"updated_at":"2026-10-09T00:00:00Z"}]'
export BD_DUMP
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "12a underscore bead detected when unreviewed"
has "$(cat "$BD_LOG")" "chrome_platform_showcase-abc1" "12b bead ID with underscores resolved without stripping"
# When reviewed: must report clean
BD_DUMP='[{"id":"chrome_platform_showcase-abc1","title":"Underscore bead","status":"closed","labels":["reviewed"],"updated_at":"2026-10-09T00:00:00Z"}]'
export BD_DUMP
out=$(run --daily)
has "$out" "clean" "12c bead ID with underscores recognized as reviewed"
hasnt "$out" "unreviewed landing(s)" "12d no false unreviewed landing for underscore bead"

echo "13. remote-tracking branch and pull request merge subjects are matched (fleet-qfs6)"
d="$HOME/proj"; rm -rf "$d"; mkdir -p "$d" && cd "$d" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
git branch -M main
git checkout -q -b fleet/remote-track && echo c > c.txt && git add c.txt
GIT_AUTHOR_DATE="@$old_ts" GIT_COMMITTER_DATE="@$old_ts" git -c user.email=t@t -c user.name=t commit -q -m "remote track work"
git checkout -q main
GIT_AUTHOR_DATE="@$old_ts" GIT_COMMITTER_DATE="@$old_ts" git merge -q --no-ff fleet/remote-track -m "Merge remote-tracking branch 'origin/fleet/remote-track' (tk-1a2)"
# Also test PR merge subject
git checkout -q -b fleet/pr-branch && echo pr > pr.txt && git add pr.txt
GIT_AUTHOR_DATE="@$old_ts" GIT_COMMITTER_DATE="@$old_ts" git -c user.email=t@t -c user.name=t commit -q -m "pr work"
git checkout -q main
GIT_AUTHOR_DATE="@$old_ts" GIT_COMMITTER_DATE="@$old_ts" git merge -q --no-ff fleet/pr-branch -m "Merge pull request #23 from PaulKinlan/fleet/pr-branch (tk-pr1)"
# When unreviewed: both appear
BD_DUMP='[{"id":"tk-1a2","title":"Remote tracked","status":"open","labels":[],"updated_at":"2026-10-09T00:00:00Z"},
          {"id":"tk-pr1","title":"PR branch","status":"open","labels":[],"updated_at":"2026-10-09T00:00:00Z"}]'
export BD_DUMP
out=$(run --daily)
has "$out" "2 unreviewed landing(s)" "13a remote-tracking and PR merges matched when unreviewed"
# When reviewed: report clean
BD_DUMP='[{"id":"tk-1a2","title":"Remote tracked","status":"closed","labels":["reviewed"],"updated_at":"2026-10-09T00:00:00Z"},
          {"id":"tk-pr1","title":"PR branch","status":"closed","labels":["reviewed"],"updated_at":"2026-10-09T00:00:00Z"}]'
export BD_DUMP
out=$(run --daily)
has "$out" "clean" "13b remote-tracking and PR merge subjects resolved and clean when reviewed"

echo "14. substantive single-commit landings with bead in parens are checked (fleet-qfs6)"
d="$HOME/proj"; rm -rf "$d"; mkdir -p "$d" && cd "$d" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
git branch -M main
echo d > d.txt && git add d.txt
old_ts=$(( $(date +%s) - 2*86400 ))
GIT_AUTHOR_DATE="@$old_ts" GIT_COMMITTER_DATE="@$old_ts" \
  git -c user.email=t@t -c user.name=t commit -q -m "substantive direct commit (tk-sub)"
BD_DUMP='[{"id":"tk-sub","title":"Direct commit","status":"open","labels":[],"updated_at":"2026-10-09T00:00:00Z"}]'
export BD_DUMP
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "14a substantive single-commit landing checked when unreviewed"
has "$(cat "$BD_LOG")" "tk-sub" "14b bead created naming the substantive unreviewed commit"

echo "15. multi-bead merge with only one covered ID must not disappear (ah9lb)"
d="$HOME/proj"; rm -rf "$d"; mkdir -p "$d" && cd "$d" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
git branch -M main
old_ts=$(( $(date +%s) - 2*86400 ))
git checkout -q -b fleet/multi && echo m > m.txt && git add m.txt
GIT_AUTHOR_DATE="@$old_ts" GIT_COMMITTER_DATE="@$old_ts" git -c user.email=t@t -c user.name=t commit -q -m "multi bead branch work"
git checkout -q main
GIT_AUTHOR_DATE="@$old_ts" GIT_COMMITTER_DATE="@$old_ts" git merge -q --no-ff fleet/multi -m "Merge fleet/multi (tk-1a2, tk-2b3): multi bead landing"
# When only tk-1a2 is reviewed, but tk-2b3 is unreviewed: landing must NOT disappear
BD_DUMP='[{"id":"tk-1a2","title":"Covered bead","status":"closed","labels":["reviewed"],"updated_at":"2026-10-09T00:00:00Z"},
          {"id":"tk-2b3","title":"Uncovered bead","status":"open","labels":[],"updated_at":"2026-10-09T00:00:00Z"}]'
export BD_DUMP
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "15a multi-bead landing with partial coverage does not disappear"
has "$(cat "$BD_LOG")" "tk-1a2,tk-2b3" "15b bead created citing both bead IDs"
# When BOTH tk-1a2 and tk-2b3 are covered: landing reports clean
BD_DUMP='[{"id":"tk-1a2","title":"Covered bead","status":"closed","labels":["reviewed"],"updated_at":"2026-10-09T00:00:00Z"},
          {"id":"tk-2b3","title":"Now covered bead","status":"closed","labels":["reviewed"],"updated_at":"2026-10-09T00:00:00Z"}]'
export BD_DUMP
out=$(run --daily)
has "$out" "clean" "15c multi-bead landing clean when all IDs are covered"
hasnt "$out" "unreviewed landing(s)" "15d no unreviewed landings when all IDs are covered"

echo "16. two landings for one bead, only second reviewed -> first is still enumerated (ah9lb)"
d="$HOME/proj"; rm -rf "$d"; mkdir -p "$d" && cd "$d" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
git branch -M main
old_ts1=$(( $(date +%s) - 5*86400 ))
git checkout -q -b fleet/first && echo f1 > f1.txt && git add f1.txt
GIT_AUTHOR_DATE="@$old_ts1" GIT_COMMITTER_DATE="@$old_ts1" git -c user.email=t@t -c user.name=t commit -q -m "first branch work"
git checkout -q main
GIT_AUTHOR_DATE="@$old_ts1" GIT_COMMITTER_DATE="@$old_ts1" git merge -q --no-ff fleet/first -m "Merge fleet/first (tk-1a2): first landing"
sha1=$(git rev-parse HEAD)

old_ts2=$(( $(date +%s) - 2*86400 ))
git checkout -q -b fleet/second && echo f2 > f2.txt && git add f2.txt
GIT_AUTHOR_DATE="@$old_ts2" GIT_COMMITTER_DATE="@$old_ts2" git -c user.email=t@t -c user.name=t commit -q -m "second branch work"
git checkout -q main
GIT_AUTHOR_DATE="@$old_ts2" GIT_COMMITTER_DATE="@$old_ts2" git merge -q --no-ff fleet/second -m "Merge fleet/second (tk-1a2): second landing"
sha2=$(git rev-parse HEAD)

# tk-1a2 has reviewed label, but only sha2 has review verdict in comments
BD_DUMP='[{"id":"tk-1a2","title":"Shared bead","status":"closed","labels":["reviewed"],"updated_at":"2026-10-09T00:00:00Z"}]'
BD_COMMENTS_JSON='[{"text":"MERGED '"${sha2:0:8}"' (merge --no-ff of ... onto ...) REVIEW: cross-family PASS"}]'
export BD_DUMP BD_COMMENTS_JSON
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "16a earlier unreviewed landing still enumerated despite bead-level reviewed label"
has "$(cat "$BD_LOG")" "${sha1:0:9}" "16b sweep bead names unreviewed first landing sha"
hasnt "$(cat "$BD_LOG")" "${sha2:0:9}" "16c sweep bead does not enumerate reviewed second landing sha"

# When sha1 has documented skip evidence (docs-only skip): both are covered -> clean
BD_COMMENTS_JSON='[{"text":"MERGED '"${sha2:0:8}"' (merge --no-ff of ... onto ...) REVIEW: cross-family PASS"},
                   {"text":"Review-label reconciliation: landing(s) '"${sha2:0:8}"','"${sha1:0:8}"'; pre-landing comment records REVIEW PASS; '"${sha1:0:8}"' first docs-only landing predated this verdict and is skipped, NOT retroactively reviewed."}]'
export BD_COMMENTS_JSON
out=$(run --daily)
has "$out" "clean" "16d reports clean once earlier landing is documented as skipped"
hasnt "$out" "unreviewed landing(s)" "16e no unreviewed landings when earlier landing is documented skip"
unset BD_COMMENTS_JSON

echo "17. earlier out-of-window landing prevents in-window landing from falsely inheriting reviewed label (ah9lb P1)"
d="$HOME/proj"; rm -rf "$d"; mkdir -p "$d" && cd "$d" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
git branch -M main
old_ts1=$(( $(date +%s) - 20*86400 ))
git checkout -q -b fleet/old && echo o > o.txt && git add o.txt
GIT_AUTHOR_DATE="@$old_ts1" GIT_COMMITTER_DATE="@$old_ts1" git -c user.email=t@t -c user.name=t commit -q -m "old branch work"
git checkout -q main
GIT_AUTHOR_DATE="@$old_ts1" GIT_COMMITTER_DATE="@$old_ts1" git merge -q --no-ff fleet/old -m "Merge fleet/old (tk-1a2): old landing"
sha_old=$(git rev-parse HEAD)

old_ts2=$(( $(date +%s) - 3*86400 ))
git checkout -q -b fleet/recent && echo r > r.txt && git add r.txt
GIT_AUTHOR_DATE="@$old_ts2" GIT_COMMITTER_DATE="@$old_ts2" git -c user.email=t@t -c user.name=t commit -q -m "recent branch work"
git checkout -q main
GIT_AUTHOR_DATE="@$old_ts2" GIT_COMMITTER_DATE="@$old_ts2" git merge -q --no-ff fleet/recent -m "Merge fleet/recent (tk-1a2): recent landing"
sha_recent=$(git rev-parse HEAD)

# tk-1a2 carries reviewed label, but review comment only covers the old landing (sha_old)
BD_DUMP='[{"id":"tk-1a2","title":"Multi landing work","status":"closed","labels":["reviewed"],"updated_at":"2026-10-09T00:00:00Z"}]'
BD_COMMENTS_JSON='[{"text":"MERGED '"${sha_old:0:8}"' (merge --no-ff of ...) REVIEW: cross-family PASS"}]'
export BD_DUMP BD_COMMENTS_JSON
# Run weekly pass (window = 7 days ago): sha_old is out of window, sha_recent is in window
out=$(run --weekly)
has "$(cat "$BD_LOG")" "${sha_recent:0:9}" "17a in-window landing not masked by out-of-window landing with shared label"
# When sha_recent is also covered: weekly pass reports clean (no unreviewed landing row)
BD_COMMENTS_JSON='[{"text":"MERGED '"${sha_old:0:8}"' REVIEW: cross-family PASS"},
                   {"text":"MERGED '"${sha_recent:0:8}"' REVIEW: cross-family PASS"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --weekly)
hasnt "$(cat "$BD_LOG")" "${sha_recent:0:9}" "17b in-window landing covered once supported by verdict"
unset BD_COMMENTS_JSON

echo "18. mixed MERGED FAIL and PASS on same comment must not falsely cover FAIL sha (fleet-qyxt P2)"
d="$HOME/proj"; rm -rf "$d"; mkdir -p "$d" && cd "$d" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
git branch -M main
old_ts1=$(( $(date +%s) - 3*86400 ))
git checkout -q -b fleet/f1 && echo f1 > f1.txt && git add f1.txt
GIT_AUTHOR_DATE="@$old_ts1" GIT_COMMITTER_DATE="@$old_ts1" git -c user.email=t@t -c user.name=t commit -q -m "f1 work"
git checkout -q main
GIT_AUTHOR_DATE="@$old_ts1" GIT_COMMITTER_DATE="@$old_ts1" git merge -q --no-ff fleet/f1 -m "Merge fleet/f1 (tk-mix): landing 1"
sha_fail=$(git rev-parse HEAD)

old_ts2=$(( $(date +%s) - 2*86400 ))
git checkout -q -b fleet/f2 && echo f2 > f2.txt && git add f2.txt
GIT_AUTHOR_DATE="@$old_ts2" GIT_COMMITTER_DATE="@$old_ts2" git -c user.email=t@t -c user.name=t commit -q -m "f2 work"
git checkout -q main
GIT_AUTHOR_DATE="@$old_ts2" GIT_COMMITTER_DATE="@$old_ts2" git merge -q --no-ff fleet/f2 -m "Merge fleet/f2 (tk-mix): landing 2"
sha_pass=$(git rev-parse HEAD)

BD_DUMP='[{"id":"tk-mix","title":"Mixed verdicts","status":"closed","labels":["reviewed"],"updated_at":"2026-10-09T00:00:00Z"}]'
# Order 1: FAIL first, PASS second in same comment text
BD_COMMENTS_JSON='[{"text":"MERGED '"${sha_fail:0:8}"' (merge ...) REVIEW: cross-family FAIL\nMERGED '"${sha_pass:0:8}"' (merge ...) REVIEW: cross-family PASS"}]'
export BD_DUMP BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "18a mixed comment (FAIL first) does not falsely cover FAIL sha"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "18b sweep bead names FAIL sha"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "18c sweep bead does not enumerate PASS sha"

# Order 2: Swapped order — PASS first, FAIL second in same comment text
BD_COMMENTS_JSON='[{"text":"MERGED '"${sha_pass:0:8}"' (merge ...) REVIEW: cross-family PASS\nMERGED '"${sha_fail:0:8}"' (merge ...) REVIEW: cross-family FAIL"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "18d mixed comment (swapped: PASS first) does not falsely cover FAIL sha"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "18e sweep bead names FAIL sha in swapped order"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "18f sweep bead does not enumerate PASS sha in swapped order"
unset BD_COMMENTS_JSON

echo "19. mixed VERDICT blocks FAIL and PASS on same comment must not falsely cover FAIL sha (fleet-qyxt P2)"
# Order 1: VERDICT: FAIL block first, VERDICT: PASS block second
BD_COMMENTS_JSON='[{"text":"VERDICT: FAIL\nDelta: mb..'"${sha_fail:0:8}"' branch fleet/f1\nGate: fleet-check FAIL\n\nVERDICT: PASS\nDelta: mb..'"${sha_pass:0:8}"' branch fleet/f2\nGate: fleet-check PASS"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "19a mixed verdict blocks (FAIL first) do not falsely cover FAIL sha"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "19b sweep bead names FAIL sha"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "19c sweep bead does not enumerate PASS sha"

# Order 2: Swapped order — VERDICT: PASS block first, VERDICT: FAIL block second
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nDelta: mb..'"${sha_pass:0:8}"' branch fleet/f2\nGate: fleet-check PASS\n\nVERDICT: FAIL\nDelta: mb..'"${sha_fail:0:8}"' branch fleet/f1\nGate: fleet-check FAIL"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "19d mixed verdict blocks (swapped: PASS first) do not falsely cover FAIL sha"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "19e sweep bead names FAIL sha in swapped order"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "19f sweep bead does not enumerate PASS sha in swapped order"
unset BD_COMMENTS_JSON

echo "20. single-line mixed notes and FAIL notes containing PASS prose (fleet-qyxt P1 hardening)"
# 20a: FAIL note that contains PASS in prose
BD_COMMENTS_JSON='[{"text":"MERGED '"${sha_fail:0:8}"' (merge ...) REVIEW: cross-family FAIL (no PASS on the gate)\nMERGED '"${sha_pass:0:8}"' (merge ...) REVIEW: cross-family PASS"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "20a FAIL note with PASS in prose does not cover FAIL sha"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "20b sweep bead names FAIL sha when prose contains PASS"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "20c sweep bead does not enumerate PASS sha"

# 20d: One line carrying two notes separated by semicolon
BD_COMMENTS_JSON='[{"text":"MERGED '"${sha_fail:0:8}"' REVIEW: cross-family FAIL; MERGED '"${sha_pass:0:8}"' REVIEW: cross-family PASS"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "20d single-line semicolon separated notes do not cover FAIL sha"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "20e sweep bead names FAIL sha on semicolon line"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "20f sweep bead does not enumerate PASS sha on semicolon line"

# 20g: Single-line VERDICT: FAIL @sha vs VERDICT: PASS @sha
BD_COMMENTS_JSON='[{"text":"VERDICT: FAIL @'"${sha_fail:0:8}"'; VERDICT: PASS @'"${sha_pass:0:8}"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "20g single-line VERDICT: FAIL does not cover FAIL sha"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "20h sweep bead names FAIL sha for single line VERDICT: FAIL"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "20i sweep bead does not enumerate PASS sha"
unset BD_COMMENTS_JSON

echo "21. PASS block mentioning FAIL sha in Notes or range base does not cover FAIL sha (fleet-qyxt P1)"
# 21a: PASS block mentioning FAIL sha in Notes
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nDelta: tk-mix mb..'"${sha_pass:0:8}"'\nGate: fleet-check PASS for '"${sha_pass:0:8}"'\nNotes: this supersedes the earlier failing landing '"${sha_fail:0:8}"'\nFindings: none"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "21a FAIL sha mentioned in Notes of PASS block is not covered"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "21b sweep bead names FAIL sha mentioned in Notes"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "21c sweep bead does not enumerate PASS sha"

# 21d: PASS block using FAIL sha as range base (sha_fail..sha_pass)
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nDelta: tk-mix '"${sha_fail:0:8}"'..'"${sha_pass:0:8}"' (1 file, +3/-0)\nGate: fleet-check PASS\nFindings: none"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "21d FAIL sha used as range base in PASS block is not covered"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "21e sweep bead names range base FAIL sha"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "21f sweep bead does not enumerate PASS sha"
unset BD_COMMENTS_JSON

echo "22. preceding Delta before VERDICT: PASS covers sha; FAIL review with skip does not (fleet-qyxt P2)"
# 22a: Preceding Delta before VERDICT: PASS covers sha_pass
BD_COMMENTS_JSON='[{"text":"Reviewer verdict\nDelta: tk-mix mb..'"${sha_pass:0:8}"' (3 files)\nVERDICT: PASS\nFindings: none"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "22a preceding Delta format recognizes covered sha_pass leaving sha_fail unreviewed"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "22b sweep bead names unreviewed sha_fail"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "22c sweep bead does not enumerate covered sha_pass"

# 22d: FAIL review that mentions skipped (e.g. browser check skipped) does not cover sha_fail
BD_COMMENTS_JSON='[{"text":"MERGED '"${sha_fail:0:8}"' (merge ...) REVIEW: cross-family FAIL - browser check skipped\nMERGED '"${sha_pass:0:8}"' REVIEW: cross-family PASS"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "22d FAIL review mentioning skipped does not cover FAIL sha"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "22e sweep bead names FAIL sha when review mentions skipped"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "22f sweep bead does not enumerate PASS sha"
unset BD_COMMENTS_JSON

echo "23. single-line range-base SHA not covered by PASS (fleet-3okn)"
# 23a-23c: Single-line Delta: sha_fail..sha_pass VERDICT: PASS does not cover range base sha_fail
BD_COMMENTS_JSON='[{"text":"Delta: '"${sha_fail:0:8}"'..'"${sha_pass:0:8}"' VERDICT: PASS"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "23a single-line Delta with range base does not cover range base sha_fail"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "23b sweep bead names range base sha_fail on single line Delta"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "23c sweep bead does not enumerate covered sha_pass on single line Delta"

# 23d-23f: Single-line VERDICT: PASS @sha_pass (previous sha_fail..sha_pass failed) does not cover sha_fail
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS @'"${sha_pass:0:8}"' (previous '"${sha_fail:0:8}"'..'"${sha_pass:0:8}"' failed)"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "23d inline PASS mentioning range base in notes does not cover sha_fail"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "23e sweep bead names sha_fail mentioned in notes"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "23f sweep bead does not enumerate covered sha_pass"

# 23g-23i: Single-line VERDICT: PASS @sha_pass (supersedes sha_fail) does not cover unqualified sha_fail
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS @'"${sha_pass:0:8}"' (supersedes '"${sha_fail:0:8}"')"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "23g inline PASS mentioning superseded sha does not cover sha_fail"
has "$(cat "$BD_LOG")" "${sha_fail:0:9}" "23h sweep bead names superseded sha_fail"
hasnt "$(cat "$BD_LOG")" "${sha_pass:0:9}" "23i sweep bead does not enumerate covered sha_pass"
unset BD_COMMENTS_JSON

echo "24. HOLDS verdicts and compound evidence comments are recognized (fleet-ao5z)"
# The tmux fleet's reviewers write VERDICT: HOLDS, and reviewer.md's evidence comment is often ONE compound
# line ("Delta a..b VERDICT: ...; gate ...; tip b") or carries the verdict and the sha pin on DIFFERENT
# synthetic lines. Both shapes are positive reviews of the branch TIP and must cover the landing.
d="$HOME/proj"; rm -rf "$d"; mkdir -p "$d" && cd "$d" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
git branch -M main
old_ts=$(( $(date +%s) - 3*86400 ))
git checkout -q -b fleet/holds && echo h > h.txt && git add h.txt
GIT_AUTHOR_DATE="@$old_ts" GIT_COMMITTER_DATE="@$old_ts" git -c user.email=t@t -c user.name=t commit -q -m "holds work"
git checkout -q main
GIT_AUTHOR_DATE="@$old_ts" GIT_COMMITTER_DATE="@$old_ts" git merge -q --no-ff fleet/holds -m "Merge fleet/holds (tk-hold): holds landing"
merge8=$(git rev-parse --short=8 HEAD)
tip8=$(git rev-parse --short=8 HEAD^2)
BD_DUMP='[{"id":"tk-hold","title":"Holds work","status":"open","labels":[],"updated_at":"2026-10-09T00:00:00Z"}]'
export BD_DUMP

# 24a/24b: reviewer.md verdict block, HOLDS form (the tmux fleet's word for a positive verdict)
BD_COMMENTS_JSON='[{"text":"VERDICT: HOLDS\nDelta: tk-hold a625fee..'"$tip8"' (1 file, +1/-0)   branch fleet/holds\nGate: fleet-check --fast PASS '"$tip8"'\nFindings: none"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                  "24a VERDICT: HOLDS block covers the landing"
hasnt "$out" "unreviewed landing(s)" "24b no unreviewed landing with a HOLDS verdict"

# 24c/24d: the compound evidence comment the bead quotes, HOLDS form, all on one line
BD_COMMENTS_JSON='[{"text":"Delta a625fee..'"$tip8"' VERDICT: HOLDS; gate PASS 6224/0/2; tip '"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                  "24c compound one-line HOLDS evidence comment covers the landing"
hasnt "$out" "unreviewed landing(s)" "24d no unreviewed landing for compound HOLDS comment"

# 24e/24f: mechanism (b) alone - PASS verdict and the sha pin on DIFFERENT synthetic lines of one comment,
# with prose before the VERDICT token so the anchored block parser cannot see it
BD_COMMENTS_JSON='[{"text":"Review complete for tk-hold: VERDICT: PASS; gate PASS 6224/0/2; tip '"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                  "24e PASS verdict covers a sha pinned on another synthetic line"
hasnt "$out" "unreviewed landing(s)" "24f no unreviewed landing for cross-line verdict+pin"

# 24g/24h: the sha as a range BASE is not a pin, even with a positive verdict in the comment
BD_COMMENTS_JSON='[{"text":"Delta '"$tip8"'..cafebabe VERDICT: HOLDS; gate PASS"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24g sha used as a range base is not covered by a positive verdict"
has "$(cat "$BD_LOG")" "tk-hold"    "24h sweep bead names the landing whose sha was only a range base"

# 24i/24j: a NEGATIVE verdict pinned to the tip never covers, in compound form
BD_COMMENTS_JSON='[{"text":"Delta a625fee..'"$tip8"' VERDICT: FAIL; gate FAIL 0/2/1; tip '"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24i compound VERDICT: FAIL does not cover the landing"
has "$(cat "$BD_LOG")" "tk-hold"     "24j sweep bead names the FAILed landing"

# 24k/24l: HOLDS is also an ordinary English verb - "REVIEW: HOLDS pending review" is not a verdict
BD_COMMENTS_JSON='[{"text":"MERGED '"$merge8"' (merge --no-ff of fleet/holds onto main) REVIEW: HOLDS pending review by a lane"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24k 'REVIEW: HOLDS pending review' (English verb) does not cover"
has "$(cat "$BD_LOG")" "tk-hold"     "24l sweep bead names the landing with only ambiguous HOLDS prose"

# 24m: a sha that is the range BASE of a passing delta is not covered, even when pinned elsewhere in the comment
BD_COMMENTS_JSON='[{"text":"Delta '"$tip8"'..cafebabe VERDICT: HOLDS; tip '"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24m range-base sha with an incidental pin is not covered"

# 24n/24o: mechanism (c) - a comment that SAYS the verdict is absent while quoting the pattern is not a verdict
BD_COMMENTS_JSON='[{"text":"No reviewer has written VERDICT: PASS for this delta yet. It would pin Delta: mb..'"$tip8"'."}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24n 'No reviewer has written VERDICT: PASS' does not cover"
has "$(cat "$BD_LOG")" "tk-hold"     "24o sweep bead names the landing whose verdict is absent-but-quoted"

# 24p/24q: mechanism (c) via the ANCHORED parser - a quoted template under an absence statement (fleet-03i shape)
BD_COMMENTS_JSON='[{"text":"VERDICT MISSING as of 21:30Z. The pattern a reviewer would paste is:\nVERDICT: PASS\nDelta: mb..'"$tip8"'\nGate: fleet-check PASS"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24p quoted VERDICT block under a MISSING statement does not cover"
has "$(cat "$BD_LOG")" "tk-hold"     "24q sweep bead names the landing with the quoted template"

# 24r/24s: a pin inside a Notes:/Findings:/Gate: line is not evidence (3b's in_notes rule, applied to 3c)
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nDelta: mb..cafebabe\nGate: fleet-check PASS for cafebabe\nNotes: this supersedes the earlier landing commit '"$tip8"'\nFindings: none"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24r sha pinned only inside a Notes: line is not covered"
has "$(cat "$BD_LOG")" "tk-hold"     "24s sweep bead names the landing whose sha sat in Notes"

# 24t/24u: the real fleet-tscz shape (mid-line verdict + pin on another line) still covers after hardening
BD_COMMENTS_JSON='[{"text":"Full gate PASS: tree 50966aec (cached for commit '"$tip8"', 50s).\nAll 200 assertions passing across 7 test suites.\nIndependent review: openai-codex/gpt-6-sol VERDICT: OK."}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                  "24t live-shape OK verdict with cross-line pin covers the landing"
hasnt "$out" "unreviewed landing(s)" "24u no unreviewed landing for the live-shape verdict"

# 24v: a BLANK line between the meta introduction and the quoted block does not re-open mechanism (c)
BD_COMMENTS_JSON='[{"text":"VERDICT MISSING as of 21:30Z. The pattern a reviewer would paste is:\n\nVERDICT: PASS\nDelta: mb..'"$tip8"'\nGate: fleet-check PASS"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24v blank line before a quoted VERDICT block does not cover"

# 24w: a non-meta intervening line does not re-open it either
BD_COMMENTS_JSON='[{"text":"The pattern a reviewer would paste is:\n(see the block below)\nVERDICT: PASS\nDelta: mb..'"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24w intervening non-meta line before a quoted block does not cover"

# 24x: a pin inside a BULLETED Notes line is not evidence
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nDelta: mb..cafebabe\nGate: fleet-check PASS for cafebabe\n- Notes: this supersedes the earlier landing commit '"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24x sha pinned only inside a bulleted - Notes: line is not covered"

# 24y: a pin after a MID-LINE Notes: mention is not evidence
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nDelta: mb..cafebabe\nReproduced: the fix (see Notes: earlier landing commit '"$tip8"')"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24y sha pinned only after a mid-line Notes: is not covered"

# 24z/24aa: lowercase verdict tokens are verdicts (mawk has no IGNORECASE; must hold under both awks)
BD_COMMENTS_JSON='[{"text":"verdict: holds\nDelta: mb..'"$tip8"'\ngate: fleet-check pass"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                  "24z lowercase verdict: holds covers the landing"
hasnt "$out" "unreviewed landing(s)" "24aa no unreviewed landing for a lowercase verdict"

# 24ab/24ac: a real verdict preceded by meta-ish prose that is NOT introducing a pattern still covers
BD_COMMENTS_JSON='[{"text":"Reproduced: ran the example in tests/review-cadence.test.sh case 24p\nVERDICT: PASS\nDelta: mb..'"$tip8"'\nGate: fleet-check PASS '"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                  "24ab real verdict after repro prose ('example') covers the landing"
hasnt "$out" "unreviewed landing(s)" "24ac no unreviewed landing for a verdict after repro prose"

# 24ad/24ae: 'no findings' negates the findings, not the verdict
BD_COMMENTS_JSON='[{"text":"Independent review: no findings -> VERDICT: PASS\nDelta: mb..'"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                  "24ad 'no findings -> VERDICT: PASS' covers the landing"
hasnt "$out" "unreviewed landing(s)" "24ae no unreviewed landing for a verdict beside negated findings"

# 24af: a quoted block introduced with 'verbatim:' is not a verdict (review round 3, F1)
BD_COMMENTS_JSON='[{"text":"The quoted block from the bead, verbatim:\nVERDICT: PASS\nDelta: mb..'"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24af 'verbatim:'-introduced quoted block does not cover"

# 24ag: a narrow verdict-absence statement flags the rest of the comment as quotation (F1)
BD_COMMENTS_JSON='[{"text":"VERDICT MISSING as of 21:30Z for tk-hold.\nVERDICT: PASS\nDelta: mb..'"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24ag 'VERDICT MISSING' line plus quoted block does not cover"

# 24ah: a single-line template (meta words and the token on ONE line) is not a verdict (F1)
BD_COMMENTS_JSON='[{"text":"The pattern a reviewer would paste is: VERDICT: PASS Delta: mb..'"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24ah single-line template does not cover"

# 24ai: 'The verdict block for X is:' introduces a quotation (F1)
BD_COMMENTS_JSON='[{"text":"The verdict block for tk-hold is:\nVERDICT: PASS\nDelta: mb..'"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24ai 'the verdict block ... is:' does not cover"

# 24aj/24ak: 'pattern' in ordinary prose (not introduction-shaped) does not eat a real verdict (F2, live fleet-03i shape)
BD_COMMENTS_JSON='[{"text":"Context: a command that targets a pattern its own invocation contains.\nVERDICT: PASS\nDelta: mb..'"$tip8"'\nGate: fleet-check PASS '"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                  "24aj real verdict after 'pattern' prose covers the landing"
hasnt "$out" "unreviewed landing(s)" "24ak no unreviewed landing for a verdict after pattern prose"

# 24al: a sha named only in a FORMATTED Gate line (- **Gate:**) is not a pin (F3)
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nDelta: mb..cafebabe\n- **Gate:** fleet-check PASS for commit '"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24al sha inside a '- **Gate:**' line is not a pin"

# 24am: a sha that is BOTH pin and range base on one line is a range base (F4, 3a prefix-aware)
BD_COMMENTS_JSON='[{"text":"Delta: mb..'"$tip8"'..cafebabe VERDICT: PASS"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24am sha as mid-range range base is not covered"
unset BD_COMMENTS_JSON

echo "24an-24aq: the verdict vocabulary is SHARED with bin/fleet-land-message (fleet-fudl)"
# Why: this script used to know PASS|OK|HOLDS while bin/fleet-land-message knew PASS|OK|FAIL|BLOCK, and
# reviewer lanes were told to write APPROVE - three answers to one question. Both tools now read
# bin/fleet-verdict-words.sh. These two cases are the half this script was missing.
BD_COMMENTS_JSON='[{"text":"VERDICT: APPROVE (openai-codex/gpt-6-sol)\nDelta: mb..'"$tip8"'\nGate: fleet-check PASS"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                   "24an VERDICT: APPROVE covers the landing"
hasnt "$out" "unreviewed landing(s)"  "24ao no unreviewed landing for an APPROVE verdict"

BD_COMMENTS_JSON='[{"text":"VERDICT: APPROVED\nDelta: mb..'"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                   "24ap VERDICT: APPROVED covers the landing"
hasnt "$out" "unreviewed landing(s)"  "24aq no unreviewed landing for an APPROVED verdict"

# 24ar/24as: a token that merely STARTS with a verdict is not a verdict - the two tools must agree on that
# (fleet-fudl review note 2: the awk path matched "pass|ok|holds" as a PREFIX, so "VERDICT: passing" covered
# here while bin/fleet-land-message refused the same comment as unparseable).
BD_COMMENTS_JSON='[{"text":"VERDICT: passing\nDelta: mb..'"$tip8"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "24ar 'VERDICT: passing' does not cover the landing"
unset BD_COMMENTS_JSON

echo "25. a bead whose COMMENTS cannot be read is UNKNOWN, not unreviewed (fleet-lu6z)"
cd "$(new_repo 3)"
u_sha=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
# The shape is the one this tool's own tests already pin as covering (24c/24t): the SHA BINDING and the
# verdict token on ONE line, binding first. Coverage here is deliberately NOT the subject of this section -
# it is the read FAILURE that is - so the comment uses a form known to cover.
# The base is a DIFFERENT sha from the tip: this tool deliberately refuses "sha.." where the sha is the range
# BASE, because that is how a reviewer names a commit it is reviewing FROM rather than a commit it reviewed.
BD_COMMENTS_JSON='[{"text":"Delta: bc00000..'"${u_sha:0:7}"' VERDICT: PASS"}]'
export BD_DUMP BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean" "25a control: a covering bead comment makes the landing clean"
hasnt "$out" "unreviewed landing(s)" "25b control: and it is not listed as unreviewed"

# The SAME bead with the comment read timing out for real - the stub hangs and the timeout bound is lowered,
# so this exercises the rc 124 path itself rather than an exit code that merely looks like it.
BD_COMMENTS_HANG=1 BD_COMMENTS_HANG_SECS=3 BEAD_COMMENTS_TIMEOUT=1
export BD_COMMENTS_HANG BD_COMMENTS_HANG_SECS BEAD_COMMENTS_TIMEOUT
: > "$BD_LOG"
out=$(run --daily)
hasnt "$out" "unreviewed landing(s)" "25c an unreadable comment list must NOT make a reviewed landing look unreviewed"
has "$out" "review state could NOT be determined" "25d and the run says so instead of guessing"
has "$out" "tk-1a2" "25e naming the bead whose state is unknown"
[ "$(grep -c 'comments' "$BD_LOG")" -ge 2 ] && ok "25f the read is RETRIED, so one transient timeout is not fatal" || bad "25f retried" "$(cat "$BD_LOG")"
[ "$(beads_written)" = no ] && ok "25g nothing is written for a bead whose state is unknown" || bad "25g nothing written" "$(cat "$BD_LOG")"

# A read that FAILS (rc 1) reaches the same UNKNOWN state, and the reason distinguishes the two cases.
BD_COMMENTS_HANG=0; export BD_COMMENTS_HANG
BD_COMMENTS_FAIL=1; export BD_COMMENTS_FAIL
: > "$BD_LOG"
out=$(run --daily)
hasnt "$out" "unreviewed landing(s)" "26a a FAILED comment read does not manufacture an unreviewed landing"
has "$out" "bd comments failed (rc=1)" "26b the failure reason is reported, not a bare 'unknown'"
hasnt "$out" "timed out" "26c a failure is not misreported as a timeout"
unset BD_COMMENTS_FAIL BD_COMMENTS_HANG BD_COMMENTS_HANG_SECS BEAD_COMMENTS_TIMEOUT BD_COMMENTS_JSON BD_DUMP

echo "27. an UNKNOWN review state must not be reported as clean and must not close the sweep bead (fleet-lu6z review P1-1)"
cd "$(new_repo 3)"
y_sha=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
BD_LABEL_JSON='[{"id":"tk-swp","title":"Review sweep: 1 landing(s) unreviewed","status":"open","labels":["review-sweep"]}]'
BD_COMMENTS_JSON='[{"text":"Delta: bc00000..'"${y_sha:0:7}"' VERDICT: PASS"}]'
export BD_DUMP BD_LABEL_JSON BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "review-cadence: clean" "27a control: readable comments make it clean"
grep -q '^close tk-swp' "$BD_LOG" && ok "27b control: the sweep bead tk-swp IS closed (exact id, not just any close)" || bad "27b tk-swp closed" "$(cat "$BD_LOG")"

# Same run with the comments unreadable. Nothing is collected, and that must NOT be read as clean.
BD_COMMENTS_FAIL=1 BEAD_COMMENTS_TIMEOUT=1; export BD_COMMENTS_FAIL BEAD_COMMENTS_TIMEOUT
: > "$BD_LOG"
out=$(run --daily)
hasnt "$out" "review-cadence: clean" "27c an unreadable bead must not be reported as clean"
hasnt "$out" "closed tk-swp" "27d and the sweep bead must not be closed on a state nobody could read"
[ "$(grep -cE '^(create|close|update|comments add)' "$BD_LOG")" = 0 ] && ok "27e no MUTATING call at all (create, close, update, comments add)" || bad "27e a mutating call happened" "$(cat "$BD_LOG")"
has "$out" "NOT clean and NOTHING WRITTEN" "27f it says plainly why it wrote nothing"
has "$out" "review state UNKNOWN for tk-1a2" "27g and reports the failure IMMEDIATELY, not only in a closing summary"
unset BD_COMMENTS_FAIL BEAD_COMMENTS_TIMEOUT

echo "28. output that is not exactly one JSON array is UNKNOWN, not a successful read (fleet-lu6z review P1-2)"
BD_COMMENTS_MULTIDOC=1; export BD_COMMENTS_MULTIDOC
: > "$BD_LOG"
out=$(run --daily)
has "$out" "review state UNKNOWN for tk-1a2" "28a an error object followed by [] is not accepted as a read"
has "$out" "not a JSON array" "28b and the reason says what was wrong with it"
unset BD_COMMENTS_MULTIDOC BD_COMMENTS_JSON BD_DUMP BD_LABEL_JSON

echo "29. a MIXED sweep must carry its UNKNOWN work in the bead and the message (fleet-lu6z review P1-B)"
cd "$(new_repo 3)"
z_sha=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"},
          {"id":"tk-fnd","title":"A stale review finding","status":"open","labels":["review-finding"],"updated_at":"2026-10-01T00:00:00Z"}]'
BD_COMMENTS_JSON='[{"text":"Delta: bc00000..'"${z_sha:0:7}"' VERDICT: PASS"}]'
BD_COMMENTS_FAIL=1; export BD_DUMP BD_COMMENTS_JSON BD_COMMENTS_FAIL
: > "$BD_LOG"; : > "$SEND_LOG"
out=$(run --daily)
has "$(cat "$BD_LOG")" "REVIEW STATE UNKNOWN" "29a the sweep bead BODY carries the unknown state, not only stderr"
has "$(cat "$BD_LOG")" "DO NOT CLOSE THIS BEAD" "29b and tells the coord not to close it on an incomplete sweep"
has "$(cat "$SEND_LOG")" "REVIEW STATE UNKNOWN" "29c the coord message carries it too, so the work item and the nudge agree"
hasnt "$out" "review-cadence: clean" "29d and nothing is called clean"
unset BD_COMMENTS_FAIL BD_COMMENTS_JSON BD_DUMP

echo "30. the UNKNOWN state travels IN-BAND with the rows, and an unnameable one fails closed (fleet-lu6z review round 3)"
cd "$(new_repo 3)"
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
BD_LABEL_JSON='[{"id":"tk-swp","title":"Review sweep","status":"open","labels":["review-sweep"]}]'
BD_COMMENTS_JSON='[{"text":"x"}]'; BD_COMMENTS_FAIL=1
export BD_DUMP BD_LABEL_JSON BD_COMMENTS_JSON BD_COMMENTS_FAIL
: > "$BD_LOG"
out=$(run --daily)
has "$out" "review state UNKNOWN for tk-1a2" "30a the unreadable bead is named as it happens"
hasnt "$out" "review-cadence: clean" "30b a bead that could not be read is NOT a clean queue"
has "$out" "NOT clean and NOTHING WRITTEN" "30c and the sweep refuses to write or close"
has "$out" "could NOT be determined for 1 bead" "30d the end-of-run warning carries the count it got from the marker"
[ "$(grep -cE '^(create|close|update|comments add)' "$BD_LOG")" = 0 ] && ok "30e no mutating call" || bad "30e a mutating call happened" "$(cat "$BD_LOG")"

# THE CROSS-CHECK (round 4). "UNKNOWN without a name" is now UNREACHABLE BY CONSTRUCTION - the marker is emitted
# only when it carries ids - so the env seam that used to drive it has been REMOVED rather than left in place: a
# seam is a production toggle, and an inherited FLEET_TEST_UNKNOWN_UNNAMED=1 could suppress the ids in a REAL run
# (review P2, round 4). What follows asserts the absence, and the mixed case below asserts the property that makes
# the unnameable state impossible.
[ "$(grep -vE '^[[:space:]]*#' "$CAD" | grep -c 'FLEET_TEST_UNKNOWN_UNNAMED')" = 0 ] \
  && ok "30f no test seam survives in the production script, so no inherited variable can suppress the ids" \
  || bad "30f seam removed" "$(grep -n 'FLEET_TEST_UNKNOWN_UNNAMED' "$CAD")"
: > "$BD_LOG"
out=$(run --daily)
marker_named=$(printf '%s' "$out" | sed -n 's/.*review state UNKNOWN for \([a-z0-9-]*\).*/\1/p' | head -1)
[ -n "$marker_named" ] && ok "30g the unreadable bead is NAMED as it happens (marker named $marker_named), which is why an unnameable marker cannot occur" \
  || bad "30g unnamed marker" "$out"
has "$out" "could NOT be determined for 1 bead" "30h and the end-of-run warning counts exactly what the marker named"
unset BD_COMMENTS_FAIL BD_COMMENTS_JSON BD_LABEL_JSON BD_DUMP

echo "32. a row must SURVIVE alongside the UNKNOWN marker (fleet-lu6z review P1, round 4)"
# The bug: landed_rows built the uncovered rows in $out and then, in the UNKNOWN branch, printed ONLY the marker
# and returned - so a landing that was demonstrably unreviewed was thrown away because a DIFFERENT bead's comments
# could not be read. Two landings: one whose bead cannot be read (UNKNOWN), and one with no resolvable bead and no
# documented verdict (genuinely unreviewed -> a row). Both facts are true at once and both must be reported.
d="$HOME/proj"; rm -rf "$d"; mkdir -p "$d" && cd "$d" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base
git branch -M main
row_ts=$(( $(date +%s) - 3*86400 ))
git checkout -q -b fleet/row && echo r > r.txt && git add r.txt
GIT_AUTHOR_DATE="@$row_ts" GIT_COMMITTER_DATE="@$row_ts" git -c user.email=t@t -c user.name=t commit -q -m "row work"
git checkout -q main
GIT_AUTHOR_DATE="@$row_ts" GIT_COMMITTER_DATE="@$row_ts" git merge -q --no-ff fleet/row -m "Merge fleet/row: work with no bead named"
row_sha=$(git rev-parse HEAD)
git checkout -q -b fleet/unk && echo u > u.txt && git add u.txt
GIT_AUTHOR_DATE="@$row_ts" GIT_COMMITTER_DATE="@$row_ts" git -c user.email=t@t -c user.name=t commit -q -m "unk work"
git checkout -q main
GIT_AUTHOR_DATE="@$row_ts" GIT_COMMITTER_DATE="@$row_ts" git merge -q --no-ff fleet/unk -m "Merge fleet/unk (tx-aaa): work whose bead cannot be read"
BD_DUMP='[{"id":"tx-aaa","title":"Unreadable","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
BD_LABEL_JSON='[{"id":"tk-swp","title":"Review sweep","status":"open","labels":["review-sweep"]}]'
BD_COMMENTS_JSON='[{"text":"x"}]'; BD_COMMENTS_FAIL=1
export BD_DUMP BD_LABEL_JSON BD_COMMENTS_JSON BD_COMMENTS_FAIL
: > "$BD_LOG"; : > "$SEND_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)" "32a the unreviewed landing is still COUNTED (1, not 0) while the other landing's bead is UNKNOWN"
has "$(cat "$BD_LOG")" "${row_sha:0:9}" "32b and its sha is in the sweep bead, so the row was not lost"
has "$(cat "$BD_LOG")" "REVIEW STATE UNKNOWN" "32c while the unreadable bead is still reported as UNKNOWN"
has "$(cat "$BD_LOG")" "tx-aaa" "32d and NAMED, so the coord knows which bead to re-read"
hasnt "$(cat "$BD_LOG")" '`UNKNOWN|' "32e the marker itself is not counted as a landing (no marker in the sha column)"
hasnt "$out" "2 unreviewed landing(s)" "32f and it is not counted twice either"

# The WEEKLY path shared the same defect: it counted the marker as a landing and never looked at the collector's
# status, so a weekly pass could look complete while a bead it could not read was invisible. THE FIXTURE STAYS
# EXACTLY AS IT IS for this run - the first version of this test unset the comment failure first, which turned the
# unreadable bead back into an ordinary unreviewed row and made the three assertions below test nothing.
: > "$BD_LOG"
wout=$(run --weekly)
has "$(cat "$BD_LOG")" "1 landing(s)" "32g the weekly pass counts 1 landing, not the marker"
hasnt "$(cat "$BD_LOG")" "2 landing(s)" "32h and not two"
has "$(cat "$BD_LOG")" "REVIEW STATE UNKNOWN" "32i the weekly bead carries the unknown state instead of silently dropping it"
has "$(cat "$BD_LOG")" "tx-aaa" "32j naming the bead that could not be read"
has "$(cat "$BD_LOG")" "${row_sha:0:9}" "32k and its sha is in the weekly pass bead, so the row was not lost (fleet-iivw)"
hasnt "$(cat "$BD_LOG")" '`UNKNOWN|' "32l the marker itself is not counted as a landing in the weekly pass (fleet-iivw)"
unset BD_COMMENTS_FAIL BD_COMMENTS_JSON BD_LABEL_JSON BD_DUMP

echo "31. an EXISTING sweep bead must be resynced with the UNKNOWN section too (fleet-lu6z review P1-B, reuse path)"
cd "$(new_repo 3)"
r_sha=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"},
          {"id":"tk-fnd","title":"A stale finding","status":"open","labels":["review-finding"],"updated_at":"2026-10-01T00:00:00Z"}]'
BD_LABEL_JSON='[{"id":"tk-swp","title":"Review sweep: 1 landing(s) unreviewed","status":"open","labels":["review-sweep"]}]'
BD_COMMENTS_JSON='[{"text":"Delta: bc00000..'"${r_sha:0:7}"' VERDICT: PASS"}]'
BD_COMMENTS_FAIL=1
export BD_DUMP BD_LABEL_JSON BD_COMMENTS_JSON BD_COMMENTS_FAIL
: > "$BD_LOG"
out=$(run --daily)
has "$(cat "$BD_LOG")" "REVIEW STATE UNKNOWN" "31a the body sent with comments add -f carries the UNKNOWN section"
has "$(cat "$BD_LOG")" "DO NOT CLOSE THIS BEAD" "31b including the instruction not to close an incomplete sweep"
[ "$(grep -c '^create' "$BD_LOG")" = 0 ] && ok "31c it reuses the existing sweep bead instead of filing a second" || bad "31c filed a duplicate" "$(cat "$BD_LOG")"
unset BD_COMMENTS_FAIL BD_COMMENTS_JSON BD_LABEL_JSON BD_DUMP

echo "33. fleet-pfiq(b): the BEAD-ID-THEN-SHA pin form - what this fleet's reviewers actually write"
# The reproduction: fleet-u3rn's landed verdicts pin as "Delta: fleet-u3rn 9cc257a3d (remote/lanes.sh: +18/-7)"
# and the sweep reported both landings unreviewed. A hyphenated id token before the sha is an attribution.
cd "$(new_repo 3)"
r33=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nDelta: tk-1a2 '"${r33:0:7}"' (remote/lanes.sh: +18/-7)\nGate: UNKNOWN"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                        "33a bead-id-then-sha PASS verdict covers the landing"
hasnt "$out" "unreviewed landing(s)"      "33b no unreviewed row for a bead-id-pinned PASS"

# 33c: prose before the sha with NO hyphenated id token still pins nothing (the floor: this must not
# become a blanket "any word before a sha is a pin")
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nthe landing of '"${r33:0:7}"' on main was verified end to end"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"      "33c prose (no id token) before the sha does not pin"

# 33d (FLOOR): the reviewed LABEL with NO verdict on a MULTI-LANDING bead must still report
git checkout -q -b fleet/y && echo b > b.txt && git add b.txt
GIT_AUTHOR_DATE="$(( $(date +%s) - 3*86400 )) +0000" GIT_COMMITTER_DATE="$(( $(date +%s) - 3*86400 )) +0000" \
  git -c user.email=t@t -c user.name=t commit -q -m "more work"
git checkout -q main
GIT_AUTHOR_DATE="$(( $(date +%s) - 3*86400 )) +0000" GIT_COMMITTER_DATE="$(( $(date +%s) - 3*86400 )) +0000" \
  git -c user.email=t@t -c user.name=t commit -q --allow-empty -m "Merge fleet/y (tk-1a2): more work"
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":["reviewed"],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP; unset BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "2 unreviewed landing(s)"      "33d label with no verdict does not cover a multi-landing bead"

# 33e (FLOOR): a verdict pinning a DIFFERENT sha must not cover this one
cd "$(new_repo 3)"
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nDelta: tk-1a2 cc99ff88e (a different landing)"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"      "33e a PASS pinning a different sha does not cover"
unset BD_COMMENTS_JSON BD_DUMP

echo "34. fleet-pfiq(c): LANDED WITH A FAIL VERDICT is its own state, not 'unreviewed'"
# The reproduction: fleet-253x #12 - "VERDICT: FAIL ... Landing sha: 0eb422ef7 ... my clearance is for that
# sha" with an explicit follow-up. Reviewed, negative, landed anyway: the row must stay, but marked.
cd "$(new_repo 3)"
r34=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[{"text":"VERDICT: FAIL\nDelta: tk-1a2 '"${r34:0:7}"' (9 files, +506/-17)\nLanding sha: '"${r34:0:7}"' - my clearance is for that sha.\nFindings: tk-f1 (P2) - follow-up, not a request to un-land"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"                      "34a a FAIL verdict does not COVER the landing"
grep -q "3!" "$BD_LOG" && ok "34b the row is marked (age!) in the table" || bad "34b age! marker in bead" "$(grep -o '| [0-9]*!\? |' "$BD_LOG" | head -2)"
has "$(cat "$BD_LOG")" "LANDED WITH A FAIL VERDICT"       "34c the bead explains the state and its routing"
has "$(cat "$BD_LOG")" "Do NOT spawn a reviewer for these" "34d it says not to re-review a verdict that exists"
grep -q "OVERDUE" "$BD_LOG" && ok "34e the marked row still escalates as OVERDUE" || bad "34e OVERDUE with marker" "expected in body"

# 34f (FLOOR): a FAIL pinning a DIFFERENT sha must not mark this landing
cd "$(new_repo 3)"
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[{"text":"VERDICT: FAIL\nDelta: tk-1a2 cc99ff88e (a different landing)"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"                      "34f a FAIL pinning a different sha does not mark"
grep -q "3!" "$BD_LOG" && bad "34f2 no age! marker for a foreign FAIL" "$(grep -o '| [0-9]*!\? |' "$BD_LOG" | head -2)" || ok "34f2 no age! marker for a foreign FAIL"

# 34g (FLOOR): a sha mentioned in prose with no verdict token is plain unreviewed, unmarked
cd "$(new_repo 3)"
r34g=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[{"text":"tk-1a2 '"${r34g:0:7}"' failed its first gate run; a re-run is queued"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"                      "34g prose FAIL word with no verdict token stays unreviewed"
grep -q "3!" "$BD_LOG" && bad "34g2 no age! marker for prose" "$(grep -o '| [0-9]*!\? |' "$BD_LOG" | head -2)" || ok "34g2 no age! marker for prose"
unset BD_COMMENTS_JSON BD_DUMP

echo "35. Notes/Findings/Gate pin cut across 3a, 3b, 3c (fleet-20s1)"
# 35a: 3a segment loop has Notes/Gate cut: sha in Gate on same segment must not pin
cd "$(new_repo 3)"
r35=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS; Gate: fleet-check PASS for commit '"${r35:0:7}"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"                      "35a sha in Gate section of 3a segment does not pin"

# 35b: 3b verdict line has Notes/Gate cut: sha in Gate on verdict line must not pin
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS; Delta: mb..cafebabe; Gate: fleet-check PASS for tip: '"${r35:0:7}"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"                      "35b sha in Gate section on 3b verdict line does not pin"

# 35c: 3c lines after Notes section: sticky cut across lines without anchored Delta line (fleet-20s1, fleet-6eu0j)
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nNotes: none\nOther landings touched: tip: '"${r35:0:7}"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"                      "35c sha on line following Notes: section does not pin in 3c"

# 35e: 3c lines after Findings section: sticky cut across lines
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nFindings: none\n- reviewed landing tip: '"${r35:0:7}"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"                      "35e sha on line following Findings: section does not pin in 3c"

# 35d: LAND-SUMMARY comment where Gate: line precedes verification bullets covering tip (fleet-mwxv6)
cd "$(new_repo 3)"
r35d=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[{"text":"LAND-SUMMARY\nWHAT: fix\nWHY: bug\nEFFECT: none\nBranch: fleet/x\nSHA: '"${r35d:0:7}"'\nTree: 1234567\nGate: PASS (full fleet-check ran on commit '"${r35d:0:7}"')\nReviewer verdict: OK (model)\n- Full fleet-check verified green on tip '"${r35d:0:7}"' (158/158 assertions)"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                                        "35d LAND-SUMMARY with Gate preceding tip verification covers landing (fleet-mwxv6)"

# 35f: an unreviewed landing appears exactly once (fleet-20s1)
cd "$(new_repo 3)"
r35f=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily --print)
row_count=$(grep -c "${r35f:0:7}" <<<"$out" || true)
[ "$row_count" -eq 1 ] && ok "35f unreviewed landing appears exactly once" || bad "35f unreviewed landing appears exactly once" "got count: $row_count"
unset BD_COMMENTS_JSON BD_DUMP

echo "36. bare meta-introduction lines (fleet-ld0p)"
# 36a: bare colon-less meta introduction phrase before VERDICT: PASS does not cover
cd "$(new_repo 3)"
r36=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[{"text":"Paste this verbatim into the bead\nVERDICT: PASS\nDelta: mb..'"${r36:0:7}"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"                      "36a bare colon-less meta-introduction line does not cover"
unset BD_COMMENTS_JSON BD_DUMP

echo "37. preamble pin before VERDICT line does not cover when block pins different sha (fleet-vhth)"
# 37a: sha mentioned before VERDICT line is not covered by a subsequent verdict for another sha
cd "$(new_repo 3)"
r37=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[{"text":"Context: the previous landing Delta: mb..'"${r37:0:7}"' was reviewed by rev-2\nVERDICT: PASS\nDelta: mb..cafebabe"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "1 unreviewed landing(s)"                      "37a preamble sha before VERDICT does not cover when block pins different sha"
unset BD_COMMENTS_JSON BD_DUMP

echo "38. negated absence statement does not suppress real verdict (fleet-7yqn)"
# 38a: 'The verdict is not missing any more' does not suppress subsequent VERDICT: PASS
cd "$(new_repo 3)"
r38=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[{"text":"The verdict is not missing any more.\nVERDICT: PASS\nDelta: mb..'"${r38:0:7}"'"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                                        "38a negated absence phrase does not suppress genuine verdict"
hasnt "$out" "unreviewed landing(s)"                      "38b no unreviewed landing when negated absence precedes verdict"
unset BD_COMMENTS_JSON BD_DUMP

echo "39. order-independent verdict and delta (fleet-5y69)"
# 39a: canonical fleet-land-message shape (line 1 VERDICT: PASS, line 2 Delta: mb..sha) covers landing
cd "$(new_repo 3)"
r39=$(git rev-parse HEAD)
BD_DUMP='[{"id":"tk-1a2","title":"The work","status":"open","labels":[],"updated_at":"2026-10-06T00:00:00Z"}]'
export BD_DUMP
BD_COMMENTS_JSON='[{"text":"VERDICT: PASS\nDelta: mb..'"${r39:0:7}"'\nGate: fleet-check PASS\nFindings: none"}]'
export BD_COMMENTS_JSON
: > "$BD_LOG"
out=$(run --daily)
has "$out" "clean"                                        "39a canonical VERDICT line first covers landing"
hasnt "$out" "unreviewed landing(s)"                      "39b no unreviewed landing for canonical VERDICT first shape"
unset BD_COMMENTS_JSON BD_DUMP

echo
if [ "$FAIL" -gt 0 ]; then
  echo "Failed tests ($FAIL):"
  for f in "${FAILED_TESTS[@]}"; do
    echo "  - $f"
  done
fi
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

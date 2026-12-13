#!/usr/bin/env bash
# Read-only gate-log retention proof. Construct old logs: the live store has no expired logs.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
# The fast selector and the independent coverage extractor must both exercise
# this Python planner through the shell fixture, not silently mark it unmapped.
jq -e '."remote/check-log-retention.py" == "tests/check-log-retention.test.sh"' "$HERE/tests/coverage-contract.json" >/dev/null
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
C="$HOME/.fleet/checks"; repo="$T/repo"; mkdir -p "$C" "$repo"
git -C "$repo" init -q -b main
git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m base
base_sha=$(git -C "$repo" rev-parse HEAD)
base_tree=$(git -C "$repo" rev-parse HEAD^{tree})
git -C "$repo" update-ref refs/remotes/origin/main HEAD
git -C "$repo" switch -q -c orphan
echo distinct > "$repo/work"
git -C "$repo" add work
git -C "$repo" -c user.name=test -c user.email=test@example.com commit -qm orphan
orphan_sha=$(git -C "$repo" rev-parse HEAD)
orphan_tree=$(git -C "$repo" rev-parse HEAD^{tree})
git -C "$repo" switch -q main

# A retrospective migration record explicitly pins an old rotated log.
cited="$C/$orphan_tree.fast.log.1"
uncited="$C/$orphan_tree.fast.log.2"
printf '=== fleet-check gate started 10:00:00\nfast-gate: PASS (1 suite(s) for 1 changed path(s))\n' > "$cited"
printf 'old obsolete attempt\n' > "$uncited"
jq -n --arg r "$repo" --arg sha "$orphan_sha" --arg tree "$orphan_tree" --arg log "$cited" \
  '{state:"PASS",kind:"fast",tree:$tree,repo:$r,sha:$sha,done:"2020-01-01T00:00:00Z",log:$log,verdict_log:$log,verdict_source:"producer-line-verified-by-retrospective-log"}' > "$C/$orphan_tree.fast.json"

# Ancestor of this repo's origin/main survives even if the rotated copy is not cited.
mainlog="$C/$base_tree.fast.log.1"; echo 'old main attempt' > "$mainlog"
main_current="$C/$base_tree.fast.log"; echo 'recent main log' > "$main_current"
jq -n --arg r "$repo" --arg sha "$base_sha" --arg tree "$base_tree" --arg log "$main_current" \
  '{state:"PASS",kind:"fast",tree:$tree,repo:$r,sha:$sha,done:"2020-01-01T00:00:00Z",log:$log}' > "$C/$base_tree.fast.json"

# An active run and an unresolved producing repo are NOT a license to delete.
active="$C/$orphan_tree.log.3"; echo 'running' > "$active"
active_current="$C/$orphan_tree.log"; echo 'still running' > "$active_current"
jq -n --arg r "$repo" --arg sha "$orphan_sha" --arg tree "$orphan_tree" --arg log "$active_current" \
  '{state:"RUNNING",kind:"full",tree:$tree,repo:$r,sha:$sha,log:$log}' > "$C/$orphan_tree.json"
unknown="$C/unknown.fast.log.4"; echo 'unattributed' > "$unknown"
jq -n --arg log "$C/unknown.fast.log" --arg r "$T/missing-repo" \
  '{state:"PASS",kind:"fast",tree:"unknown",repo:$r,sha:"not-a-sha",done:"2020-01-01T00:00:00Z",log:$log}' > "$C/unknown.fast.json"
# A record without origin/main has no ancestry proof even if its repo exists.
no_ref_repo="$T/no-ref"; mkdir -p "$no_ref_repo"; git -C "$no_ref_repo" init -q -b main
# Use a standalone repository without creating any origin/main tracking ref.
git -C "$no_ref_repo" -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m base
no_ref_sha=$(git -C "$no_ref_repo" rev-parse HEAD)
no_ref_log="$C/noref.fast.log.6"; echo 'ref absent' > "$no_ref_log"
jq -n --arg r "$no_ref_repo" --arg sha "$no_ref_sha" --arg log "$C/noref.fast.log" \
  '{state:"PASS",kind:"fast",tree:"noref",repo:$r,sha:$sha,done:"2020-01-01T00:00:00Z",log:$log}' > "$C/noref.fast.json"
# A rotated record can independently cite an old rotated log.
older_cited="$C/$orphan_tree.fast.log.7"; echo 'prior cited attempt' > "$older_cited"
jq -n --arg r "$repo" --arg sha "$orphan_sha" --arg tree "$orphan_tree" --arg log "$older_cited" \
  '{state:"FAIL",kind:"fast",tree:$tree,repo:$r,sha:$sha,log:$log,verdict_log:$log}' > "$C/$orphan_tree.fast.json.1"
# Symlink-looking log is never followed or removed even if it is old.
ln -s "$uncited" "$C/linked.fast.log.5"
touch -d '20 days ago' "$cited" "$uncited" "$mainlog" "$active" "$unknown" "$no_ref_log" "$older_cited"

# Missing CLAIMED provenance must be UNKNOWN even if a different .log still says PASS.
missing_record="$T/missing-cited.json"
jq -n --arg log "$cited" --arg missing "$T/gone.log" \
  '{state:"PASS",kind:"fast",log:$log,verdict_log:$missing,verdict_source:"producer-line-verified-by-retrospective-log"}' > "$missing_record"
proof=$(python3 "$HERE/remote/producer-verdict.py" record "$missing_record" '^fast-gate: PASS' '')
[ "$(jq -r .state <<<"$proof")" = UNKNOWN ]
[[ "$(jq -r .reason <<<"$proof")" == *'cited'*'missing'* ]]
# An undeclared producer also must not recycle a cached implied PASS if it cites a missing log.
jq '.verdict_source="implied-from-rc-so-output"' "$missing_record" > "$T/implied-missing.json"
[ "$(python3 "$HERE/remote/producer-verdict.py" record "$T/implied-missing.json" '' '' | jq -r .state)" = UNKNOWN ]
# An ordinary (uncited) legacy log can be absent, but its implied PASS is labelled summary-only.
jq -n --arg missing "$T/gone.log" '{state:"PASS",log:$missing,verdict_source:"implied-from-rc-so-output"}' > "$T/ordinary-missing.json"
ordinary=$(python3 "$HERE/remote/producer-verdict.py" record "$T/ordinary-missing.json" '' '')
[ "$(jq -r .state <<<"$ordinary")" = PASS ]
[[ "$(jq -r .reason <<<"$ordinary")" == *'log-unavailable'* ]]

# Planner has NO apply option in the pre-approval stage. Neither a cited old log,
# an active one, nor one with unknown provenance is eligible solely because it is old.
before=$(find "$C" -maxdepth 1 -type f -printf '%f %s\n' | sort)
plan=$(python3 "$HERE/remote/check-log-retention.py" --checks "$C" --dry-run)
after=$(find "$C" -maxdepth 1 -type f -printf '%f %s\n' | sort)
[ "$before" = "$after" ]
[ "$(jq -r .rotated <<<"$plan")" = 8 ]
jq -e --arg p "$cited" '.protected | any(.path == $p and .reason == "cited")' <<<"$plan" >/dev/null
jq -e --arg p "$mainlog" '.protected | any(.path == $p and .reason == "main-ancestor")' <<<"$plan" >/dev/null
jq -e --arg p "$active" '.protected | any(.path == $p and .reason == "active")' <<<"$plan" >/dev/null
jq -e --arg p "$unknown" '.protected | any(.path == $p and .reason == "unknown-repo")' <<<"$plan" >/dev/null
jq -e --arg p "$no_ref_log" '.protected | any(.path == $p and .reason == "unknown-ref")' <<<"$plan" >/dev/null
jq -e --arg p "$older_cited" '.protected | any(.path == $p and .reason == "cited")' <<<"$plan" >/dev/null
jq -e --arg p "$uncited" '.would_remove | index($p) != null' <<<"$plan" >/dev/null
[ -e "$uncited" ] && [ -e "$cited" ] && [ -e "$mainlog" ] && [ -e "$active" ] && [ -e "$unknown" ]
# A held per-tree lock changes the uncited candidate to a protected log.
exec 8>"$C/$orphan_tree.fast.lock"; flock -x 8
locked_plan=$(python3 "$HERE/remote/check-log-retention.py" --checks "$C" --dry-run)
jq -e --arg p "$uncited" '.protected | any(.path == $p and .reason == "active-lock")' <<<"$locked_plan" >/dev/null
flock -u 8; exec 8>&-
# Drive the public cached-verdict reader, not only the helper: it must say UNKNOWN.
cat > "$T/check.conf" <<EOF
CHECK_FAST_PASS_RE='^fast-gate: PASS'
CHECK_FAST_CONTRACT_OWNER='$repo/.git'
EOF
jq -n --arg tree "$base_tree" --arg r "$repo" --arg sha "$base_sha" --arg log "$cited" --arg missing "$T/gone.log" \
  '{state:"PASS",kind:"fast",tree:$tree,repo:$r,sha:$sha,log:$log,verdict_log:$missing,verdict_source:"producer-line-verified-by-retrospective-log"}' > "$C/$base_tree.fast.json"
answer=$(cd "$repo" && FLEET_CHECK_CONF="$T/check.conf" bash "$HERE/bin/fleet-check" --status --fast HEAD)
[ "$(jq -r .state <<<"$answer")" = UNKNOWN ]
[[ "$(jq -r .error <<<"$answer")" == *'cited'*'missing'* ]]
echo 'check log retention: aged cited log survives; missing cited proof UNKNOWN through fleet-check; rotated candidates, held locks and unknowns separated (fixture only)'

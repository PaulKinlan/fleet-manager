#!/usr/bin/env bash
# tests/fleet-land-message.test.sh — regression tests for bin/fleet-land-message.
#
# Self-contained: no network, no beads DB, no real repo state. It builds a throwaway git repo, a fake HOME and
# stub `bd` / `fleet-check` binaries, then asserts on the helper's OUTPUT for the fixtures below. Run it directly:
#
#   bash tests/fleet-land-message.test.sh
#
# Why these six: the helper's whole value is that the landing message says what changed and why, and every one of
# these cases is a way that silently degrades to the bead title instead - the failure mode of an unreadable
# history that looks fine in `git log --oneline`. Case 2 is a real bug found in review (fleet-e8op).
#
# (A directory-wide runner and CI are proposed separately - fleet-usoy - because the fleet repo has no test
# harness at all; this file deliberately depends on nothing but bash, git and jq so that proposal can absorb it
# unchanged.)
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
# LM_OVERRIDE lets the same fixtures be run against another revision of the helper - which is how the
# before/after for fleet-e8op was produced: `git show <old-sha>:bin/fleet-land-message > /tmp/old
# && LM_OVERRIDE=/tmp/old bash tests/fleet-land-message.test.sh`.
LM="${LM_OVERRIDE:-$HERE/bin/fleet-land-message}"
PASS=0; FAIL=0
FAILED_TESTS=()
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }
eq()   { [ "$1" = "$2" ] && ok "$3" || bad "$3" "got [$1] want [$2]"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"; mkdir -p "$HOME/.fleet" "$HOME/bin" "$ROOT/repo" "$ROOT/fix"
echo main > "$HOME/.fleet/default-branch"

# --- stubs -------------------------------------------------------------------
cat > "$HOME/bin/bd" <<'STUB'
#!/usr/bin/env bash
# dispatch on the subcommand; fixtures come from $FIX
case "${1:-}" in
  show)     cat "$FIX/show.json" ;;
  comments)
    if [ "${2:-}" = "add" ]; then
      echo "added comment: ${4:-}" >> "$FIX/bd-comments-added.log"
      exit 0
    fi
    # fleet-3dph: BD_COMMENTS_FAIL makes the READ fail the way a slow hub makes it fail (a non-zero exit from a
    # bounded call), so the assert can tell "we read the bead and there is no block" from "we never read it".
    [ -n "${BD_COMMENTS_FAIL:-}" ] && exit "${BD_COMMENTS_FAIL}"
    cat "$FIX/comments.json" ;;
  update)
    echo "bd $*" >> "$FIX/bd-updates.log"
    exit 0 ;;
  dep)      echo "${FIX_DEPS:-[]}" ;;
  *)        echo '[]' ;;
esac
STUB
cat > "$HOME/bin/fleet-check" <<'STUB'
#!/usr/bin/env bash
if [ -n "${GATE_FIXTURE:-}" ]; then cat "$GATE_FIXTURE"; else echo '{"state":"NONE"}'; fi
STUB
chmod +x "$HOME/bin/bd" "$HOME/bin/fleet-check"
if command -v gsed >/dev/null 2>&1; then ln -sf "$(command -v gsed)" "$HOME/bin/sed"; fi
export PATH="$HOME/bin:$PATH" FIX="$ROOT/fix"
export FLEET_HUB=fleet-manager FLEET_VM=test-vm FLEET_LANE=test-lane
printf '{"state":"PASS","kind":"full","tree":"tree1234567","sha":"abc1234","asked":"abc1234","lane":"test-merger","at":"2026-10-09T20:20:00Z","secs":1211,"log":"/tmp/x.log"}' > "$ROOT/fix/gate.json"

# --- a throwaway repo with a branch to land -----------------------------------
cd "$ROOT/repo"
git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m base && git branch -M main
git checkout -q -b fleet/thing
echo a > a.txt && git add a.txt && git -c user.email=t@t -c user.name=t commit -q -m "feat: a thing

Release-note: the thing works"
git checkout -q main

cat > "$ROOT/fix/show.json" <<'J'
[{"id":"tk-1","title":"Add the thing","description":"The thing was missing.","status":"open","priority":2,"labels":["merge-queue"]}]
J

B="$ROOT/fix/comments.json"
run() { GATE_FIXTURE="$ROOT/fix/gate.json" timeout 60 bash "$LM" "$@" 2>&1; }

echo "1. a well-formed block on the author's hand-off comment"
cat > "$B" <<'J'
[{"author":"proj-lane-1","created_at":"2026-10-09T10:00:00Z",
  "text":"Hand-off.\n\nLAND-SUMMARY\nWHAT: adds the thing to the widget.\nWHY: the widget had no thing.\nEFFECT: users see the thing."}]
J
out=$(run --allow-stale tk-1 fleet/thing)
has "$out" "adds the thing to the widget." "1a WHAT extracted"
has "$out" "the widget had no thing."      "1b WHY extracted"
has "$out" "users see the thing."          "1c EFFECT extracted"
has "$out" "SUMMARY from comment #0 by proj-lane-1" "1d provenance names the comment"
hasnt "$out" "NO LAND-SUMMARY BLOCK"       "1e no fallback warning (wording)"
hasnt "$out" "second-best"                 "1f no fallback warning (substance)"

echo "2. fleet-e8op: a LATER comment mentions LAND-SUMMARY in prose (the review dispatch)"
cat > "$B" <<'J'
[{"author":"proj-lane-1","created_at":"2026-10-09T10:00:00Z",
  "text":"Hand-off.\n\nLAND-SUMMARY\nWHAT: adds the thing to the widget.\nWHY: the widget had no thing.\nEFFECT: users see the thing."},
 {"author":"proj-coord","created_at":"2026-10-09T11:00:00Z",
  "text":"REVIEW DISPATCHED. Better: verify the LAND-SUMMARY's factual claims by RUNNING them, not by checking files exist."}]
J
out=$(run --allow-stale tk-1 fleet/thing)
has  "$out" "adds the thing to the widget." "2a prose mention does NOT win"
has  "$out" "SUMMARY from comment #0"       "2b the block's comment is named"
hasnt "$out" "NO LAND-SUMMARY BLOCK"        "2c no false 'no summary' (wording)"
hasnt "$out" "second-best"                  "2d ...and it did not silently degrade (fleet-e8op)"

echo "3. two real blocks: the LAST wins, the other is named as rejected"
cat > "$B" <<'J'
[{"author":"proj-lane-1","created_at":"2026-10-09T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: first statement.\nWHY: w1.\nEFFECT: e1."},
 {"author":"proj-coord","created_at":"2026-10-09T12:00:00Z",
  "text":"Restating for the record.\n\nLAND-SUMMARY\nWHAT: second statement.\nWHY: w2.\nEFFECT: e2."}]
J
out=$(run --allow-stale tk-1 fleet/thing)
has "$out" "second statement."                     "3a the last block wins"
hasnt "$out" "first statement."                    "3b the earlier block is not used"
has "$out" "#0 by proj-lane-1"                     "3c the rejected block is named"
has "$out" "other LAND-SUMMARY block(s) NOT used"  "3d and it says so"

echo "4. --from-comment overrides the choice"
out=$(run --allow-stale --from-comment 0 tk-1 fleet/thing)
has "$out" "first statement."  "4a the named block is used"
has "$out" "SUMMARY from comment #0" "4b provenance"

echo "5. a comment with a stray WHAT: but no block is NOT a block"
cat > "$B" <<'J'
[{"author":"proj-lane-1","created_at":"2026-10-09T10:00:00Z",
  "text":"Note: my earlier LAND-SUMMARY was vague - WHAT: I wrote it loosely, EFFECT: nobody knows - so I am not giving you a block."}]
J
out=$(run --allow-stale tk-1 fleet/thing)
has "$out" "NO LAND-SUMMARY BLOCK"   "5a falls back, visibly"
has "$out" "Add the thing"           "5b the title is used"
has "$out" "mention LAND-SUMMARY"    "5c it says the phrase appeared but no block did"
hasnt "$out" "SUMMARY from comment"  "5d and it does not claim a block"
# fleet-3dph (b): this wording was MEASURED FALSE on a real bead - fleet-cvc3 had a block whose token line carried
# a suffix, and the tool reported "not stated on the bead (no LAND-SUMMARY EFFECT line)" about an EFFECT line that
# was present the whole time. The tool may say it found no block; it may not say which line the author omitted.
hasnt "$out" "not stated on the bead (no LAND-SUMMARY EFFECT line)" "5e the old line-naming wording is gone"
has "$out" "not stated (no LAND-SUMMARY block was found"            "5f and the new wording claims only what was checked"

# ---- fleet-3dph: a FAILED READ must not be reported as the author's omission ---------------------------------
# The old text asserted "NO LAND-SUMMARY BLOCK on this bead" and "not stated on the bead (no LAND-SUMMARY EFFECT
# line)" from a read that had been given 60s and had its stderr thrown away, so a slow hub produced a sentence
# about the AUTHOR that the tool could not support - measured at 27.2s for one bd call, and 84.5s vs 14.0s for
# this helper on consecutive runs. These assert the FAILURE direction, and they use the SAME fixture the case above
# did with a successful read, so the only variable between them is the read itself.
export BD_COMMENTS_FAIL=124
out=$(run --allow-stale tk-1 fleet/thing)
unset BD_COMMENTS_FAIL
has   "$out" "COULD NOT READ THIS BEAD"            "3dph-1 a failed read says so"
has   "$out" "NOT EVIDENCE THAT THE"               "3dph-2 ... and refuses to blame the author"
hasnt "$out" "NO LAND-SUMMARY BLOCK on this bead"  "3dph-3 ... and does not assert that the bead has no block"
has   "$out" "bd exited 124"                       "3dph-4 ... and says how the read failed"
hasnt "$out" "no LAND-SUMMARY EFFECT line"         "3dph-5 ... and names no line the author did not omit"
out=$(run --allow-stale tk-1 fleet/thing)
has   "$out" "NO LAND-SUMMARY BLOCK on this bead"  "3dph-6 the same fixture READ SUCCESSFULLY still reports the real absence"
# fleet-fpkci: THE THIRD FACT. My own fix collapsed two of them, which is the species it was fixing one level down:
# a block that MATCHED but has no EFFECT: line is not the same fact as a bead with NO block, and the old wording
# said "no LAND-SUMMARY block was found on this bead" for both - contradicting the WHAT and WHY printed two lines
# above it in the same message. Three facts, three sentences: read failed, block found without EFFECT, no block.
cat > "$B" <<'J'
[{"author":"lane-a","created_at":"2026-10-13T10:00:00Z",
  "text":"Hand-off.\n\nLAND-SUMMARY\nWHAT: adds the thing to the widget.\nWHY: the widget had no thing."}]
J
out=$(run --allow-stale tk-1 fleet/thing)
has   "$out" "adds the thing"                    "fpkci-1 the block's WHAT is still used"
hasnt "$out" "no LAND-SUMMARY block was found"    "fpkci-2 ...and the EFFECT line does NOT claim no block was found"
has   "$out" "IN THE BLOCK"                       "fpkci-3 ...but says the EFFECT is missing from the block it found"
hasnt "$out" "COULD NOT READ"                      "3dph-7 ... so the read failure is not invented for a bead that was read"

echo "6. a WHAT: line BEFORE the block must not supply a field"
cat > "$B" <<'J'
[{"author":"proj-lane-1","created_at":"2026-10-09T10:00:00Z",
  "text":"Earlier draft said WHAT: the wrong thing.\n\nLAND-SUMMARY\nWHAT: the right thing.\nWHY: w.\nEFFECT: e."}]
J
out=$(run --allow-stale tk-1 fleet/thing)
has   "$out" "the right thing."  "6a the block's WHAT is used"
hasnt "$out" "the wrong thing."  "6b prose above the block is not"

echo "7. the gate record names the TREE (which survives the merger's --amend)"
thing_tip=$(git -C "$ROOT/repo" rev-parse 'fleet/thing^{commit}')
thing_tree=$(git -C "$ROOT/repo" rev-parse 'fleet/thing^{tree}')
jq --arg t "$thing_tree" --arg s "$thing_tip" '.tree=$t | .sha=$s' "$ROOT/fix/gate.json" > "$ROOT/fix/gate.tmp" && mv "$ROOT/fix/gate.tmp" "$ROOT/fix/gate.json"
git -C "$ROOT/repo" checkout -q fleet/thing
out=$(run --gate "$thing_tip" tk-1 fleet/thing)
git -C "$ROOT/repo" checkout -q main
has "$out" "PASS (full gate) for tree $thing_tree" "7a tree named"
has "$out" "in 1211s"                              "7b run time carried"
has "$out" "RELEASE-NOTE"                          "7c trailers carried"
has "$out" "the thing works"                       "7d trailer text carried"

echo "8. the prompt budget is MEASURED from the branch, not quoted"
# The fixture repo's branch does not carry roles/common.md, so the section is absent (no false number), and a
# branch that DOES carry it reports its real byte count. This is the fix for a hand-off whose byte count went
# stale between writing it (13590) and the review (13709).
out=$(run --allow-stale tk-1 fleet/thing)
hasnt "$out" "PROMPT BUDGET" "8a no budget line when the branch has no roles/common.md"
mkdir -p "$ROOT/repo/roles" 2>/dev/null
git -C "$ROOT/repo" checkout -q fleet/thing
printf 'x%.0s' $(seq 1 20000) > "$ROOT/repo/roles/common.md"
git -C "$ROOT/repo" add roles/common.md && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "roles: oversized common.md"
out=$(run --allow-stale tk-1 fleet/thing)
has "$out" "OVER THE 16384 LIMIT" "8b an oversized common.md is called out (fleet sync would refuse)"
head -c 12000 /dev/zero | tr '\0' 'y' > "$ROOT/repo/roles/common.md"
git -C "$ROOT/repo" add roles/common.md && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "roles: within budget"
out=$(run --allow-stale tk-1 fleet/thing)
has "$out" "roles/common.md is 12000 bytes on fleet/thing" "8c the real byte count is printed at the tip"
git -C "$ROOT/repo" checkout -q main

echo "9. --print-json exposes the same choice (for tools and for tests like this one)"
# Merge fleet/thing into main and sync fixture tree with the merged tree
git -C "$ROOT/repo" merge -q --no-ff fleet/thing -m "Merge fleet/thing"
m_tree=$(git -C "$ROOT/repo" rev-parse 'HEAD^{tree}')
jq --arg t "$m_tree" '.tree=$t' "$ROOT/fix/gate.json" > "$ROOT/fix/gate.tmp" && mv "$ROOT/fix/gate.tmp" "$ROOT/fix/gate.json"
cat > "$B" <<'J'
[{"author":"proj-lane-1","created_at":"2026-10-09T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: first.\nWHY: w1.\nEFFECT: e1."},
 {"author":"proj-coord","created_at":"2026-10-09T12:00:00Z",
  "text":"LAND-SUMMARY mentioned in prose only, no block here."}]
J
j=$(run --print-json tk-1 fleet/thing)
eq "$(jq -r '.summary.comment_index' <<<"$j")" "0"              "9a JSON names the block's index"
eq "$(jq -r '.summary.author' <<<"$j")" "proj-lane-1"           "9b JSON names its author"
eq "$(jq -r '.what' <<<"$j")" "first."                  "9c JSON carries WHAT"
eq "$(jq -r '.summary.mentions_without_a_block' <<<"$j")" "1"   "9d JSON counts the prose mentions"
eq "$(jq -r '.gate.state' <<<"$j")" "PASS (full gate)"          "9e JSON carries the gate state"

echo "10. two batch merges: pre-merge and post-merge do not quote unrelated cached PASS (fleet-agl1)"
# Create branch fleet/b1 with a distinct file
git -C "$ROOT/repo" checkout -q -b fleet/b1 main
echo b1 > "$ROOT/repo/b1.txt"
git -C "$ROOT/repo" add b1.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "feat: b1"
b1_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/b1)
b1_tree=$(git -C "$ROOT/repo" rev-parse 'fleet/b1^{tree}')
git -C "$ROOT/repo" checkout -q main
# Add a commit to main so the union merge tree differs from b1's tip tree
echo "concurrent work" > "$ROOT/repo/main_work.txt"
git -C "$ROOT/repo" add main_work.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "main: concurrent"

# 10a/10b: Before merge, fleet/b1 tip has a cached PASS, but HEAD has not merged fleet/b1.
# Pre-merge message generation MUST NOT quote the branch tip PASS.
jq --arg t "$b1_tree" --arg s "$b1_tip" '.tree=$t | .sha=$s' "$ROOT/fix/gate.json" > "$ROOT/fix/gate.tmp" && mv "$ROOT/fix/gate.tmp" "$ROOT/fix/gate.json"
out=$(run --allow-stale tk-1 fleet/b1)
hasnt "$out" "PASS (full gate)" "10a pre-merge message does NOT quote branch tip PASS"
has   "$out" "merge tree pending: NOT a pass" "10b pre-merge reports merge tree pending"

# 10c/10d: Merge fleet/b1 into main. The merge commit produces a combined tree different from b1_tree.
git -C "$ROOT/repo" merge -q --no-ff fleet/b1 -m "Merge fleet/b1"
m1_sha=$(git -C "$ROOT/repo" rev-parse --short HEAD)
m1_tree=$(git -C "$ROOT/repo" rev-parse 'HEAD^{tree}')
# Even after merging, gate.json still only has b1_tree (the branch tip verdict, not the merge tree).
out_merged=$(run --allow-stale tk-1 fleet/b1)
hasnt "$out_merged" "PASS (full gate)" "10c merge commit does not quote b1 tip PASS when merge tree differs"
has   "$out_merged" "no cached verdict for tree" "10d reports no cached verdict for merged tree"

# 10e/10f: When the merge union tree is gated and --gate is passed, it carries the verified PASS
jq --arg t "$m1_tree" --arg s "$m1_sha" '.tree=$t | .sha=$s' "$ROOT/fix/gate.json" > "$ROOT/fix/gate.tmp" && mv "$ROOT/fix/gate.tmp" "$ROOT/fix/gate.json"
out_gated=$(run --gate "$m1_sha" tk-1 fleet/b1)
has "$out_gated" "PASS (full gate)" "10e amended message with --gate carries PASS"
has "$out_gated" "$m1_tree" "10f gate record carries the merged tree"

# 10i/10j: Post-merge no-argument form carries PASS for HEAD tree and names exact tree (fleet-qscw)
out_no_arg=$(run --allow-stale tk-1 fleet/b1)
has "$out_no_arg" "PASS (full gate) for tree $m1_tree" "10i post-merge no-argument form carries PASS for HEAD tree"
eq "$(echo "$out_no_arg" | awk '/^PASS \(full gate\) for tree /{print $6}')" "$m1_tree" "10j tree in message matches HEAD tree"

# 10k: Passing --gate with pre-merge main (which does not contain fleet/b1) is refused (fleet-qscw)
pre_merge_main=$(git -C "$ROOT/repo" rev-parse --short HEAD~1)
out_wrong_gate=$(run --gate "$pre_merge_main" tk-1 fleet/b1 2>&1 || true)
has "$out_wrong_gate" "REFUSING: --gate $pre_merge_main does not contain fleet/b1" "10k --gate refusing pre-merge commit missing branch"

# 10l: Passing unresolvable --gate sha is refused as not a commit (fleet-qscw)
rc_bad_gate=0
out_bad_gate=$(run --gate "nonexistent12345" tk-1 fleet/b1 2>&1) || rc_bad_gate=$?
[ "$rc_bad_gate" = 1 ] && ok "10l unresolvable --gate exits 1" || bad "10l expected exit 1 on bad gate" "rc=$rc_bad_gate"
has "$out_bad_gate" "REFUSING: --gate nonexistent12345 is not a commit" "10l2 refusal error explains not a commit"

# 10m: --repo <dir> resolves git refs and status in specified worktree (fleet-qscw)
WT_OTHER="$ROOT/other-worktree"
git -C "$ROOT/repo" worktree add -q "$WT_OTHER" HEAD
out_wt=$(GATE_FIXTURE="$ROOT/fix/gate.json" timeout 60 bash "$LM" --repo "$WT_OTHER" --allow-stale tk-1 fleet/b1 2>&1)
has "$out_wt" "PASS (full gate) for tree $m1_tree" "10m --repo resolves gate in external worktree"
git -C "$ROOT/repo" worktree remove -f "$WT_OTHER" 2>/dev/null || true

# 10n: Passing tree-object --gate is refused as not a commit (fleet-4leo)
rc_tree_gate=0
out_tree_gate=$(run --gate "$b1_tree" tk-1 fleet/b1 2>&1) || rc_tree_gate=$?
[ "$rc_tree_gate" = 1 ] && ok "10n tree-object --gate exits 1" || bad "10n expected exit 1 on tree gate" "rc=$rc_tree_gate"
has "$out_tree_gate" "REFUSING: --gate $b1_tree is not a commit" "10n2 tree-object --gate refused as not a commit"

# 10o/10p: Passing --gate containing branch but with tree differing from HEAD tree is refused (fleet-u7ft)
diff_tree_commit=$(git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit-tree -p "$m1_sha" -m "diff tree union" "$b1_tree")
rc_diff_tree=0
out_diff_tree=$(run --gate "$diff_tree_commit" tk-1 fleet/b1 2>&1) || rc_diff_tree=$?
[ "$rc_diff_tree" = 1 ] && ok "10o differing tree --gate exits 1" || bad "10o expected exit 1 on differing tree gate" "rc=$rc_diff_tree"
has "$out_diff_tree" "does not match landing HEAD tree" "10p differing tree --gate error names tree mismatch"

# 10q/10r: Passing --gate for a pruned/unresolvable branch exits 1 and explains cannot resolve branch (fleet-u7ft)
rc_unres_branch=0
out_unres_branch=$(run --gate "$m1_sha" tk-1 fleet/pruned-branch 2>&1) || rc_unres_branch=$?
[ "$rc_unres_branch" = 1 ] && ok "10q unresolvable branch --gate exits 1" || bad "10q expected exit 1 on unresolvable branch gate" "rc=$rc_unres_branch"
has "$out_unres_branch" "REFUSING: cannot resolve branch fleet/pruned-branch" "10r unresolvable branch error explains cannot resolve branch"

# 10s/10t: Passing --gate with tree differing from HEAD tree when branch exists but is pre-merge is refused (fleet-u7ft)
git -C "$ROOT/repo" checkout -q -b fleet/premerge-branch HEAD
premerge_commit=$(git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit-tree -p HEAD -m "premerge gate commit" "$b1_tree")
rc_premerge_gate=0
out_premerge_gate=$(run --gate "$premerge_commit" tk-1 fleet/premerge-branch 2>&1) || rc_premerge_gate=$?
[ "$rc_premerge_gate" = 1 ] && ok "10s premerge branch differing tree --gate exits 1" || bad "10s expected exit 1 on premerge branch differing tree gate" "rc=$rc_premerge_gate"
has "$out_premerge_gate" "does not match landing HEAD tree" "10t premerge branch differing tree error names tree mismatch"
git -C "$ROOT/repo" checkout -q main

# 10u/10v: Passing --gate with unborn/unresolvable HEAD tree is refused (fleet-u7ft)
git -C "$ROOT/repo" checkout -q --orphan unborn-branch
rc_unborn_gate=0
out_unborn_gate=$(run --gate "$m1_sha" tk-1 fleet/b1 2>&1) || rc_unborn_gate=$?
[ "$rc_unborn_gate" = 1 ] && ok "10u unborn HEAD --gate exits 1" || bad "10u expected exit 1 on unborn HEAD gate" "rc=$rc_unborn_gate"
has "$out_unborn_gate" "REFUSING: cannot resolve HEAD tree" "10v unborn HEAD error explains cannot resolve HEAD tree"
git -C "$ROOT/repo" checkout -q main

# 10g/10h: Stale local branch test (P1): local branch is at HEAD, but origin/fleet/<x> has an unmerged commit
# The pre-merge message for origin/fleet/<x> must NOT select HEAD or quote HEAD's cached PASS
git -C "$ROOT/repo" branch fleet/b2 HEAD
b2_unmerged=$(git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit-tree -p HEAD -m "feat: b2 unmerged" "$b1_tree")
git -C "$ROOT/repo" update-ref refs/remotes/origin/fleet/b2 "$b2_unmerged"
out_stale=$(run --allow-stale tk-1 fleet/b2)
hasnt "$out_stale" "PASS (full gate)" "10g stale local branch does not select HEAD's PASS for unmerged remote"
has   "$out_stale" "merge tree pending" "10h stale local branch correctly identifies merge tree pending"

# 10w-10z: tree identity on no-op rebase, identity reporting, and deliberate failure control (agents-19jh, agents-yk6m)
# Setup: a branch fleet/rebased that has been merged into HEAD (m_rebase) with gate cached
git -C "$ROOT/repo" checkout -q -b fleet/rebased main
echo "content for rebase" > "$ROOT/repo/rebase.txt"
git -C "$ROOT/repo" add rebase.txt
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "feat: rebase test"
rebase_c1=$(git -C "$ROOT/repo" rev-parse HEAD)
rebase_t1=$(git -C "$ROOT/repo" rev-parse 'HEAD^{tree}')
git -C "$ROOT/repo" checkout -q main
echo "main addition before merge" > "$ROOT/repo/main_diverge.txt"
git -C "$ROOT/repo" add main_diverge.txt
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "feat: main diverge"
git -C "$ROOT/repo" merge -q --no-ff fleet/rebased -m "Merge fleet/rebased"
rebase_merge_sha=$(git -C "$ROOT/repo" rev-parse --short HEAD)
rebase_merge_tree=$(git -C "$ROOT/repo" rev-parse 'HEAD^{tree}')

# Gate fixture for this merged tree
jq --arg t "$rebase_merge_tree" --arg s "$rebase_merge_sha" '.tree=$t | .sha=$s' "$ROOT/fix/gate.json" > "$ROOT/fix/gate.tmp" && mv "$ROOT/fix/gate.tmp" "$ROOT/fix/gate.json"

# Now author does a no-op rebase on fleet/rebased (commit amended without changing tree)
git -C "$ROOT/repo" checkout -q fleet/rebased
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit --amend --no-edit -m "feat: rebase test amended"
rebase_c2=$(git -C "$ROOT/repo" rev-parse HEAD)
rebase_t2=$(git -C "$ROOT/repo" rev-parse 'HEAD^{tree}')
git -C "$ROOT/repo" checkout -q main

# Verify test setup: ref moved, tree unchanged
[ "$rebase_c1" != "$rebase_c2" ] && ok "10w1 branch ref moved after amend" || bad "10w1 branch ref did not move"
[ "$rebase_t1" = "$rebase_t2" ] && ok "10w2 branch tree unchanged after amend" || bad "10w2 branch tree changed"
! git -C "$ROOT/repo" merge-base --is-ancestor "$rebase_c2" "$rebase_merge_sha" 2>/dev/null && ok "10w3 new branch ref is not an ancestor of merge commit" || bad "10w3 new branch ref should not be ancestor"

# 10w4-10w6: --gate invocation with no-op rebase succeeds and accepts tree identity
rc_noop_gate=0
out_noop_gate=$(run --allow-stale --gate "$rebase_merge_sha" tk-1 fleet/rebased) || rc_noop_gate=$?
[ "$rc_noop_gate" = 0 ] && ok "10w4 no-op rebase --gate succeeds (rc 0)" || bad "10w4 no-op rebase expected rc 0" "rc=$rc_noop_gate out=$out_noop_gate"
has "$out_noop_gate" "PASS (full gate)" "10w5 no-op rebase carries PASS"
has "$out_noop_gate" "Identity tree identity: $rebase_t2 (rebased: tree unchanged" "10w6 message prints tree identity was accepted"

# 10x: JSON output carries gate.identity
j_noop=$(run --allow-stale --print-json --gate "$rebase_merge_sha" tk-1 fleet/rebased)
has "$(jq -r '.gate.identity // ""' <<<"$j_noop")" "tree identity" "10x JSON carries tree identity"

# 10y: Genuine tree mismatch (author modified files after merge)
git -C "$ROOT/repo" checkout -q fleet/rebased
echo "unmerged addition" >> "$ROOT/repo/rebase.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "feat: unmerged addition"
git -C "$ROOT/repo" checkout -q main
rc_mismatch=0
rm -f "$ROOT/fix/mismatch.out" "$ROOT/fix/mismatch.err"
# Run directly with stdout and stderr separated to files
GATE_FIXTURE="$ROOT/fix/gate.json" timeout 60 bash "$LM" --repo "$ROOT/repo" --allow-stale --gate "$rebase_merge_sha" tk-1 fleet/rebased >"$ROOT/fix/mismatch.out" 2>"$ROOT/fix/mismatch.err" || rc_mismatch=$?
out_mismatch_stderr=$(cat "$ROOT/fix/mismatch.err")
out_mismatch_bytes=$(wc -c < "$ROOT/fix/mismatch.out")
[ "$rc_mismatch" = 1 ] && ok "10y1 genuine tree mismatch exits 1" || bad "10y1 genuine tree mismatch expected exit 1" "rc=$rc_mismatch"
has "$out_mismatch_stderr" "REFUSING: --gate $rebase_merge_sha does not contain fleet/rebased" "10y2 refusal explains does not contain branch"
[ "$out_mismatch_bytes" -eq 0 ] && ok "10y3 stdout is empty on refusal (0 bytes)" || bad "10y3 stdout not empty on refusal" "bytes=$out_mismatch_bytes"

# 10z: Deliberate-failure control: failure path cannot be piped into git commit --amend
# Prove that feeding the actual failure stdout file directly into git commit --amend aborts without modifying HEAD
pre_amend_head=$(git -C "$ROOT/repo" rev-parse HEAD)
amend_rc=0
amend_err=$(git -C "$ROOT/repo" commit --amend -F "$ROOT/fix/mismatch.out" 2>&1) || amend_rc=$?
[ "$amend_rc" != 0 ] && ok "10z1 amend with empty message aborts" || bad "10z1 amend should have aborted" "rc=$amend_rc"
has "$amend_err" "Aborting commit due to empty commit message" "10z2 git aborts due to empty message"
post_amend_head=$(git -C "$ROOT/repo" rev-parse HEAD)
[ "$pre_amend_head" = "$post_amend_head" ] && ok "10z3 default branch HEAD untouched after aborted amend" || bad "10z3 HEAD was modified"

# 10za: Unrelated unmerged branch whose tip tree matches the merge union tree (but no branch-side commit) is REFUSED (review P1)
unrel_merge_c=$(git -C "$ROOT/repo" commit-tree -p HEAD~1 -m "unrelated branch with merge tree" "$rebase_merge_tree")
git -C "$ROOT/repo" branch -f fleet/unrel-merge "$unrel_merge_c"
rc_unrel_merge_gate=0
rm -f "$ROOT/fix/unrel_merge.out" "$ROOT/fix/unrel_merge.err"
GATE_FIXTURE="$ROOT/fix/gate.json" timeout 60 bash "$LM" --repo "$ROOT/repo" --allow-stale --gate "$rebase_merge_sha" tk-1 fleet/unrel-merge >"$ROOT/fix/unrel_merge.out" 2>"$ROOT/fix/unrel_merge.err" || rc_unrel_merge_gate=$?
[ "$rc_unrel_merge_gate" = 1 ] && ok "10za1 branch matching merge union tree is refused (rc 1)" || bad "10za1 branch matching merge union tree should be refused" "rc=$rc_unrel_merge_gate"
has "$(cat "$ROOT/fix/unrel_merge.err")" "REFUSING: --gate $rebase_merge_sha does not contain fleet/unrel-merge" "10za2 refusal error explains does not contain branch"
[ $(wc -c < "$ROOT/fix/unrel_merge.out") -eq 0 ] && ok "10za3 merge union tree match refusal emits 0 stdout bytes" || bad "10za3 stdout not 0 bytes"

# 10aa: Non-merge history (fast-forward merge) with no-op rebase succeeds
git -C "$ROOT/repo" checkout -q -b fleet/deep main
echo "deep file" > "$ROOT/repo/deep.txt"
git -C "$ROOT/repo" add deep.txt
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "deep target commit"
deep_target_tree=$(git -C "$ROOT/repo" rev-parse 'HEAD^{tree}')
# Add intermediate commits on the same branch
for i in $(seq 1 35); do
  echo "$i" >> "$ROOT/repo/counter.txt"
  git -C "$ROOT/repo" add counter.txt
  git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "counter $i"
done
deep_head_sha=$(git -C "$ROOT/repo" rev-parse --short HEAD)
deep_head_tree=$(git -C "$ROOT/repo" rev-parse 'HEAD^{tree}')
# Point main at this linear tip (fast-forward merge)
git -C "$ROOT/repo" checkout -q main
git -C "$ROOT/repo" merge -q --ff-only fleet/deep
# Author amended the landed tip without changing its tree, moving ref fleet/deep
git -C "$ROOT/repo" branch -f fleet/deep "$(git -C "$ROOT/repo" commit-tree -p HEAD~1 -m "amended deep tip" "$deep_head_tree")"
deep_rebased_ref=$(git -C "$ROOT/repo" rev-parse fleet/deep)
! git -C "$ROOT/repo" merge-base --is-ancestor "$deep_rebased_ref" "$deep_head_sha" 2>/dev/null && ok "10aa1 deep rebased ref is not an ancestor"
jq --arg t "$deep_head_tree" --arg s "$deep_head_sha" '.tree=$t | .sha=$s' "$ROOT/fix/gate.json" > "$ROOT/fix/gate.tmp" && mv "$ROOT/fix/gate.tmp" "$ROOT/fix/gate.json"
rc_deep_gate=0
out_deep_gate=$(run --allow-stale --gate "$deep_head_sha" tk-1 fleet/deep) || rc_deep_gate=$?
[ "$rc_deep_gate" = 0 ] && ok "10aa2 fast-forward landed branch with no-op rebase succeeds (rc 0)" || bad "10aa2 deep ancestor failed" "rc=$rc_deep_gate out=$out_deep_gate"
has "$out_deep_gate" "PASS (full gate)" "10aa3 fast-forward landed branch carries PASS"
has "$out_deep_gate" "Identity tree identity: $deep_head_tree" "10aa4 fast-forward prints tree identity"

# 10ab: Unrelated unmerged branch whose tip tree matches an old historical main commit is REFUSED (review P1)
unrel_c=$(git -C "$ROOT/repo" commit-tree -p HEAD~36 -m "unrelated branch commit" "$deep_target_tree")
git -C "$ROOT/repo" branch -f fleet/unrelated "$unrel_c"
rc_unrel_gate=0
rm -f "$ROOT/fix/unrel.out" "$ROOT/fix/unrel.err"
GATE_FIXTURE="$ROOT/fix/gate.json" timeout 60 bash "$LM" --repo "$ROOT/repo" --allow-stale --gate "$deep_head_sha" tk-1 fleet/unrelated >"$ROOT/fix/unrel.out" 2>"$ROOT/fix/unrel.err" || rc_unrel_gate=$?
[ "$rc_unrel_gate" = 1 ] && ok "10ab1 unrelated branch matching historical main tree is refused (rc 1)" || bad "10ab1 unrelated branch should be refused" "rc=$rc_unrel_gate"
has "$(cat "$ROOT/fix/unrel.err")" "REFUSING: --gate $deep_head_sha does not contain fleet/unrelated" "10ab2 refusal error explains does not contain branch"
[ $(wc -c < "$ROOT/fix/unrel.out") -eq 0 ] && ok "10ab3 unrelated refusal emits 0 stdout bytes" || bad "10ab3 stdout not 0 bytes"

echo "11. review verdict verification and tip movement invalidation (fleet-qv84)"
# Reset comments and updates log
rm -f "$FIX/bd-updates.log" "$FIX/bd-comments-added.log"
cat > "$ROOT/fix/show.json" <<'J'
[{"id":"tk-1","title":"Add the thing","description":"The thing was missing.","status":"open","priority":2,"labels":["merge-queue","cleared:abcd123"]}]
J

# Get current tip of fleet/thing
thing_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/thing)

# 11a/11b: Review verdict matching the current tip
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-09T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: thing.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-09T11:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$thing_tip branch fleet/thing\nGate: fleet-check PASS for $thing_tip"}]
J
out_rev=$(run tk-1 fleet/thing)
has "$out_rev" "REVIEW" "11a review section present in landing message"
has "$out_rev" "PASS (verdict: PASS) for commit $thing_tip" "11b review verdict matching tip is reported as PASS"

# 11c/11d: JSON output carries review state CURRENT and cleared: true
j_rev=$(run --print-json tk-1 fleet/thing)
eq "$(jq -r '.review.state' <<<"$j_rev")" "CURRENT" "11c JSON review state is CURRENT"
eq "$(jq -r '.review.cleared' <<<"$j_rev")" "true"   "11d JSON review cleared is true"
eq "$(jq -r '.review.tip_sha' <<<"$j_rev")" "$thing_tip" "11d2 JSON review tip_sha matches branch tip"
eq "$(jq -r '.review.cleared_sha' <<<"$j_rev")" "abcd123" "11d3 JSON review cleared_sha matches bead label (fleet-60zh)"

# 11d4/11d5: AN INDENTED VERDICT LINE IS A VERDICT (fleet-0pklb). Comment bodies in this fleet are posted
# indented, so a strict '^VERDICT:' anchor silently dropped BOTH the PASS and the FAIL - and the parser that
# cannot see a FAIL is the half that stops a landing. The tolerance is on main but NOTHING PINNED IT until now.
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-09T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: thing.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-09T11:00:00Z",
  "text":"   VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\n   Delta: tk-1 base..$thing_tip branch fleet/thing\n   Gate: fleet-check PASS for $thing_tip"}]
J
out_ind=$(run tk-1 fleet/thing)
has "$out_ind" "PASS (verdict: PASS) for commit $thing_tip" "11d4 an INDENTED verdict line is read as a verdict (fleet-0pklb)"
j_ind=$(run --print-json tk-1 fleet/thing)
eq "$(jq -r '.review.state' <<<"$j_ind")" "CURRENT" "11d5 indented verdict yields review state CURRENT"
eq "$(jq -r '.review.cleared' <<<"$j_ind")" "true" "11d5b indented verdict counts as cleared"

# 11d6: the FAIL direction, which is the one that matters - an indented FAIL must REFUSE, not be ignored.
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-09T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: thing.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-09T11:00:00Z",
  "text":"    VERDICT: FAIL\n    Delta: tk-1 base..$thing_tip branch fleet/thing\n    Findings: tk-2 P1"}]
J
out_indfail=$(run tk-1 fleet/thing); rc_indfail=$?
[ "$rc_indfail" = 1 ] && ok "11d6 an INDENTED VERDICT: FAIL refuses the landing (fleet-0pklb)" || bad "11d6 indented FAIL should refuse" "rc=$rc_indfail"
has "$out_indfail" "review verdict was FAIL for commit" "11d6b the refusal names the FAIL verdict it read (bin/fleet-land-message:750)"

# 11d7/11d8: quoted verdict prose must NOT clear a landing or be called a parsed candidate.
# REV_CAND contains only verdict-shaped lines, so this prose is ABSENT from the candidate set.
# The old diagnostic conflated a substring mention with a candidate and misleadingly quoted this comment.
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T11:00:00Z",
  "text":"For the record, the pattern a reviewer would paste is: VERDICT: PASS on $thing_tip - quoted here, not my verdict."}]
J
err_near=$(run tk-1 fleet/thing 2>&1); rc_near=$?
[ "$rc_near" = 1 ] && ok "11d7 a prose-quoted verdict does NOT clear the landing" || bad "11d7 quoted verdict must not clear" "rc=$rc_near"
has "$err_near" "ABSENT, not unparseable" "11d8 prose without a candidate is ABSENT"
hasnt "$err_near" "seen:" "11d8b prose is not reported as a parser candidate"
hasnt "$err_near" "comment #0" "11d8c prose-only comment is not quoted as a parsed near-miss"
has "$err_near" "NO verdict-shaped candidate found" "11d8c2 ABSENT sentence describes parser candidates, not prose words"

# 11d8d-11d8g (fleet-3wtzh): the reviewer's exact four-prose-mentions fixture.
# The fifth VERDICT: <PASS|FAIL> is a placeholder, excluded by REV_CAND; none of these five
# comments is a verdict candidate. Prose cannot fill an arbitrary near-miss window or be labelled
# "seen:" as if the parser had considered it. A refusal is still required, without mutating queue state.
cat > "$B" <<'J'
[{"author":"coord","text":"Verdict discussion only"},
 {"author":"coord","text":"Verdict discussion only"},
 {"author":"coord","text":"Verdict discussion only"},
 {"author":"coord","text":"Verdict discussion only"},
 {"author":"actual-reviewer","text":"VERDICT: <PASS|FAIL>\nDelta: tk-1 base..abc1234"}]
J
err_crowded=$(run tk-1 fleet/thing 2>&1); rc_crowded=$?
[ "$rc_crowded" = 1 ] && ok "11d8d four prose mentions and placeholder still refuse" || bad "11d8d expected refusal" "rc=$rc_crowded"
has "$err_crowded" "ABSENT, not unparseable" "11d8e no candidate is ABSENT, not prose-labelled SEEN"
has "$err_crowded" "NO verdict-shaped candidate found" "11d8e2 four prose mentions and placeholder do not become candidates"
hasnt "$err_crowded" "seen: comment #0" "11d8f prose comment #0 is not a parsed candidate"
hasnt "$err_crowded" "seen: comment #4" "11d8g placeholder is not a parsed candidate"

# 11d8h-11d8k (fleet-t8o2x): unlike the excluded placeholder, MAYBE is a real REV_CAND
# member. It reaches AMBIGUOUS, not NONE. The refusal must identify the actual rejected
# reviewer's comment, not any of four earlier coord prose mentions. These exact provenance
# assertions fail if the AMBIGUOUS comment/author annotation is removed.
cat > "$B" <<'J'
[{"author":"coord","text":"Verdict discussion only"},
 {"author":"coord","text":"Verdict discussion only"},
 {"author":"coord","text":"Verdict discussion only"},
 {"author":"coord","text":"Verdict discussion only"},
 {"author":"actual-reviewer","text":"VERDICT: MAYBE\nDelta: tk-1 base..abc1234"}]
J
err_amb=$(run tk-1 fleet/thing 2>&1); rc_amb=$?
[ "$rc_amb" = 1 ] && ok "11d8h malformed candidate still refuses" || bad "11d8h expected refusal" "rc=$rc_amb"
has "$err_amb" "comment #4 by actual-reviewer" "11d8i AMBIGUOUS names actual rejected reviewer and index"
has "$err_amb" "VERDICT: MAYBE" "11d8j AMBIGUOUS quotes the raw rejected line"
hasnt "$err_amb" "comment #0 by coord" "11d8k prose comment is never blamed"

# 11d9/11d10: and the truly absent case says so in its OWN words, which is the other half of the distinction.
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T11:00:00Z",
  "text":"Reviewed the change and it looks right. Nothing further to report."}]
J
err_abs=$(run tk-1 fleet/thing 2>&1); rc_abs=$?
[ "$rc_abs" = 1 ] && ok "11d9 comments with no verdict mention still refuse" || bad "11d9 must refuse" "rc=$rc_abs"
has "$err_abs" "ABSENT, not unparseable" "11d10 the absent case names itself as ABSENT"
has "$err_abs" "NO verdict-shaped candidate found" "11d10b and states the fact it actually observed"

# restore the 11a fixture: the cases after this point rely on a PASS verdict naming $thing_tip.
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-09T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: thing.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-09T11:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$thing_tip branch fleet/thing\nGate: fleet-check PASS for $thing_tip"}]
J

# 11e: Now commit a new change to fleet/thing AFTER the review
git -C "$ROOT/repo" checkout -q fleet/thing
echo "new work" >> a.txt && git -C "$ROOT/repo" add a.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "feat: new commit after review"
new_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/thing)
git -C "$ROOT/repo" checkout -q main

# 11f/11g: Pre-merge invocation must refuse, exit 1, and strip merge-queue label
out_stale_refuse=$(run tk-1 fleet/thing); rc_refuse=$?
[ "$rc_refuse" = 1 ] && ok "11e pre-merge invocation refuses and exits 1 when tip moved after review" || bad "11e expected exit 1 on stale review" "rc=$rc_refuse out=$out_stale_refuse"
has "$out_stale_refuse" "REFUSING: origin/fleet/thing tip $new_tip moved after review for $thing_tip" "11f refusal error explains tip moved"
has "$(cat "$FIX/bd-updates.log" 2>/dev/null)" "bd update tk-1 --remove-label merge-queue" "11g merge-queue label stripped from bead"
has "$(cat "$FIX/bd-updates.log" 2>/dev/null)" "--remove-label cleared:abcd123" "11g2 cleared label stripped from bead (fleet-60zh)"
has "$(cat "$FIX/bd-comments-added.log" 2>/dev/null)" "merge-queue clearance invalidated" "11h invalidation comment added to bead"
has "$out_stale_refuse" "merge-queue label removed from tk-1" "11h2 the refusal message NAMES the queue-label removal it performed (fleet-fudl: a tool that changes state must say so)"

# 11i/11j: JSON output reflects STALE and cleared: false
j_stale=$(run --print-json tk-1 fleet/thing)
eq "$(jq -r '.review.state' <<<"$j_stale")" "STALE" "11i JSON review state is STALE"
eq "$(jq -r '.review.cleared' <<<"$j_stale")" "false" "11j JSON review cleared is false"

# 11k: --allow-stale overrides refusal and prints STALE review section
out_allow=$(run --allow-stale tk-1 fleet/thing)
has "$out_allow" "STALE: review covered $thing_tip, but origin/fleet/thing moved to $new_tip" "11k --allow-stale allows printing STALE review"

# 11l: --gate post-merge amend does not refuse and carries review section
git -C "$ROOT/repo" checkout -q fleet/thing
out_gate_stale=$(run --gate "$new_tip" tk-1 fleet/thing)
git -C "$ROOT/repo" checkout -q main
has "$out_gate_stale" "STALE: review covered $thing_tip, but origin/fleet/thing moved to $new_tip" "11l --gate post-merge amend does not refuse"

# 11m/11n: Review verdict FAIL refuses merge and reports FAIL
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T12:00:00Z",
  "text":"VERDICT: FAIL\nDelta: tk-1 base..$new_tip branch fleet/thing\nFindings: tk-2 P1 regression"}]
J
out_fail=$(run tk-1 fleet/thing); rc_fail=$?
[ "$rc_fail" = 1 ] && ok "11m pre-merge invocation refuses on VERDICT: FAIL" || bad "11m expected exit 1 on FAIL verdict" "rc=$rc_fail out=$out_fail"
has "$out_fail" "REFUSING" "11n refusal error on FAIL verdict"

# 11o: Review verdict with @<sha> syntax matches tip
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T13:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nReviewed @$new_tip: clean\nFindings: none"}]
J
out_at_syntax=$(run tk-1 fleet/thing)
has "$out_at_syntax" "PASS (verdict: PASS) for commit $new_tip" "11o review verdict with @<sha> matches tip"

# 11p: Review verdict without any commit SHA is rejected as UNPINNED
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T14:00:00Z",
  "text":"VERDICT: PASS\nLooks good to me in general.\nFindings: none"}]
J
out_unpinned=$(run tk-1 fleet/thing); rc_unpinned=$?
[ "$rc_unpinned" = 1 ] && ok "11p pre-merge invocation refuses on UNPINNED verdict" || bad "11p expected exit 1 on UNPINNED verdict" "rc=$rc_unpinned out=$out_unpinned"
has "$out_unpinned" "REFUSING: review verdict was PASS but named no commit SHA" "11q refusal error explains unpinned verdict"

# 11r/11s: Landing command sequence halts cleanly before git merge
# Verify msg="$(run ...)" && git merge does not run git merge and leaves HEAD unchanged
rm -f "$FIX/merge-executed"
head_before=$(git -C "$ROOT/repo" rev-parse HEAD)
msg=$(run tk-1 fleet/thing) && { echo "merged" > "$FIX/merge-executed"; git -C "$ROOT/repo" merge -q --no-ff fleet/thing -m "$msg"; } || true
head_after=$(git -C "$ROOT/repo" rev-parse HEAD)
[ ! -f "$FIX/merge-executed" ] && ok "11r msg=\$(...) && git merge halts before merge on refusal" || bad "11r merge should not have run"
eq "$head_after" "$head_before" "11s HEAD remains unchanged after refusal"

# 11t: Review verdict with unresolvable SHA is rejected as UNRESOLVED
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T15:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..deadbee branch fleet/thing\nFindings: none"}]
J
out_unresolved=$(run tk-1 fleet/thing); rc_unresolved=$?
[ "$rc_unresolved" = 1 ] && ok "11t pre-merge invocation refuses on UNRESOLVED verdict" || bad "11t expected exit 1 on UNRESOLVED verdict" "rc=$rc_unresolved out=$out_unresolved"
has "$out_unresolved" "REFUSING: reviewed commit deadbee cannot be resolved" "11u refusal error explains unresolved commit"

# 11v: Review verdict with Delta text containing 'n' (e.g. main/clean) resolves correctly
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T16:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 main base..$new_tip branch fleet/thing\nFindings: none"}]
J
out_delta_n=$(run tk-1 fleet/thing)
has "$out_delta_n" "PASS (verdict: PASS) for commit $new_tip" "11v Delta text containing words with 'n' matches and pins tip"

# 11w1: Trailing prose after PASS clears landing (fleet-nxko)
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T17:00:00Z",
  "text":"Verdict: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash) - looks good\nDelta: tk-1 base..$new_tip branch fleet/thing\nFindings: none"}]
J
out_pass_prose=$(run tk-1 fleet/thing); rc_pass_prose=$?
[ "$rc_pass_prose" = 0 ] && ok "11w1 trailing prose after PASS clears landing" || bad "11w1 expected exit 0 on 'Verdict: PASS - looks good'" "rc=$rc_pass_prose out=$out_pass_prose"
has "$out_pass_prose" "PASS (verdict: PASS) for commit $new_tip" "11x1 landing message carries PASS verdict"

# 11w2: 'VERDICT: OK on branch fleet/thing @ <sha>' clears landing and extracts SHA with space (fleet-nxko)
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T17:05:00Z",
  "text":"Reviewer verdict:\nVERDICT: OK (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash) on branch fleet/thing @ $new_tip\nFindings: none"}]
J
out_ok_branch=$(run tk-1 fleet/thing); rc_ok_branch=$?
[ "$rc_ok_branch" = 0 ] && ok "11w2 VERDICT: OK on branch @ sha clears landing" || bad "11w2 expected exit 0 on 'VERDICT: OK on branch ...'" "rc=$rc_ok_branch out=$out_ok_branch"
has "$out_ok_branch" "PASS (verdict: OK) for commit $new_tip" "11x2 landing message carries OK verdict"

# 11w3: Markdown-formatted '**VERDICT:** PASS' clears landing (fleet-nxko)
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T17:10:00Z",
  "text":"**VERDICT:** PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash) - all tests pass\nDelta: tk-1 base..$new_tip branch fleet/thing\nFindings: none"}]
J
out_md_pass=$(run tk-1 fleet/thing); rc_md_pass=$?
[ "$rc_md_pass" = 0 ] && ok "11w3 markdown-formatted VERDICT: PASS clears landing" || bad "11w3 expected exit 0 on '**VERDICT:** PASS'" "rc=$rc_md_pass out=$out_md_pass"
has "$out_md_pass" "PASS (verdict: PASS) for commit $new_tip" "11x3 landing message carries PASS verdict"

# 11w4: 'VERDICT: FAIL - reason' refuses, strips merge-queue, and posts accusatory comment (fleet-nxko)
echo "dummy" > "$FIX/bd-comments-added.log"
echo "dummy" > "$FIX/bd-updates.log"
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T17:15:00Z",
  "text":"VERDICT: FAIL - broken functionality\nDelta: tk-1 base..$new_tip branch fleet/thing\nFindings: bug"}]
J
out_fail=$(run tk-1 fleet/thing); rc_fail=$?
[ "$rc_fail" = 1 ] && ok "11w4 VERDICT: FAIL refuses landing" || bad "11w4 expected exit 1 on FAIL" "rc=$rc_fail out=$out_fail"
has "$out_fail" "REFUSING: review verdict was FAIL" "11x4 refusal error names FAIL verdict"
has "$(cat "$FIX/bd-updates.log")" "--remove-label merge-queue" "11x5 FAIL strips merge-queue label"
has "$(cat "$FIX/bd-updates.log")" "--add-label review-failed" "11x5b FAIL adds review-failed label"
has "$(cat "$FIX/bd-comments-added.log")" "Fix and re-review required" "11x6 FAIL posts fix and re-review comment"

# 11w5: Unrecognized verdict token refuses as AMBIGUOUS, preserves merge-queue label, and posts no comment (fleet-nxko)
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T17:20:00Z",
  "text":"VERDICT: PENDING - still investigating\nDelta: tk-1 base..$new_tip branch fleet/thing\nFindings: pending"}]
J
out_ambig=$(run tk-1 fleet/thing); rc_ambig=$?
[ "$rc_ambig" = 1 ] && ok "11w5 unrecognized verdict refuses as AMBIGUOUS" || bad "11w5 expected exit 1 on AMBIGUOUS" "rc=$rc_ambig out=$out_ambig"
has "$out_ambig" "REFUSING: review verdict 'PENDING - still investigating' is ambiguous" "11x7 refusal error explains ambiguous verdict"
has "$out_ambig" "Merge-queue label preserved" "11x8 refusal message confirms merge-queue preserved"
[ ! -f "$FIX/bd-updates.log" ] && ok "11x9 AMBIGUOUS does NOT strip merge-queue label" || bad "11x9 merge-queue should not be stripped on ambiguous verdict"
[ ! -f "$FIX/bd-comments-added.log" ] && ok "11x10 AMBIGUOUS does NOT post accusatory comment" || bad "11x10 no comment should be posted on ambiguous verdict"

# 11w6: JSON output exposes AMBIGUOUS review state and cleared: false
out_ambig_json=$(run --print-json tk-1 fleet/thing)
has "$out_ambig_json" '"state":"AMBIGUOUS"' "11x11 JSON review state is AMBIGUOUS"
has "$out_ambig_json" '"cleared":false' "11x12 JSON review cleared is false"

# 11w7: Conflicting verdict token like 'VERDICT: PASS/FAIL' refuses as AMBIGUOUS (P1 finding)
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T17:25:00Z",
  "text":"VERDICT: PASS/FAIL\nDelta: tk-1 base..$new_tip branch fleet/thing\nFindings: conflicting"}]
J
out_conflicting=$(run tk-1 fleet/thing); rc_conflicting=$?
[ "$rc_conflicting" = 1 ] && ok "11w7 conflicting verdict PASS/FAIL refuses as AMBIGUOUS" || bad "11w7 expected exit 1 on PASS/FAIL" "rc=$rc_conflicting out=$out_conflicting"
has "$out_conflicting" "REFUSING: review verdict 'PASS/FAIL' is ambiguous" "11x13 refusal error names PASS/FAIL as ambiguous"
has "$out_conflicting" "Merge-queue label preserved" "11x14 merge-queue preserved on PASS/FAIL"
[ ! -f "$FIX/bd-updates.log" ] && ok "11x15 PASS/FAIL does NOT strip merge-queue label" || bad "11x15 merge-queue should not be stripped on PASS/FAIL"
[ ! -f "$FIX/bd-comments-added.log" ] && ok "11x16 PASS/FAIL does NOT post accusatory comment" || bad "11x16 no comment should be posted on PASS/FAIL"

# 11w8: Malformed underscore token like 'VERDICT: PASS_with_notes' refuses as AMBIGUOUS (P1 finding)
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T17:30:00Z",
  "text":"VERDICT: PASS_with_notes\nDelta: tk-1 base..$new_tip branch fleet/thing\nFindings: none"}]
J
out_underscore=$(run tk-1 fleet/thing); rc_underscore=$?
[ "$rc_underscore" = 1 ] && ok "11w8 malformed token PASS_with_notes refuses as AMBIGUOUS" || bad "11w8 expected exit 1 on PASS_with_notes" "rc=$rc_underscore out=$out_underscore"
has "$out_underscore" "REFUSING: review verdict 'PASS_with_notes' is ambiguous" "11x17 refusal error names PASS_with_notes as ambiguous"
[ ! -f "$FIX/bd-updates.log" ] && ok "11x18 PASS_with_notes does NOT strip merge-queue label" || bad "11x18 merge-queue should not be stripped on PASS_with_notes"

# 11w9: Conflicting compound token like 'VERDICT: PASS-with-notes/FAIL' refuses as AMBIGUOUS (P1 finding)
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T17:35:00Z",
  "text":"VERDICT: PASS-with-notes/FAIL\nDelta: tk-1 base..$new_tip branch fleet/thing\nFindings: conflicting compound"}]
J
out_cpd_fail=$(run tk-1 fleet/thing); rc_cpd_fail=$?
[ "$rc_cpd_fail" = 1 ] && ok "11w9 PASS-with-notes/FAIL refuses as AMBIGUOUS without falling back to PASS" || bad "11w9 expected exit 1 on PASS-with-notes/FAIL" "rc=$rc_cpd_fail out=$out_cpd_fail"
has "$out_cpd_fail" "REFUSING: review verdict 'PASS-with-notes/FAIL' is ambiguous" "11x19 refusal error names PASS-with-notes/FAIL as ambiguous"
[ ! -f "$FIX/bd-updates.log" ] && ok "11x20 PASS-with-notes/FAIL does NOT strip merge-queue label" || bad "11x20 merge-queue should not be stripped on PASS-with-notes/FAIL"
[ ! -f "$FIX/bd-comments-added.log" ] && ok "11x21 PASS-with-notes/FAIL does NOT post accusatory comment" || bad "11x21 no comment should be posted on PASS-with-notes/FAIL"

# 11w10: Hyphenated compound token like 'VERDICT: PASS-FAIL' refuses as AMBIGUOUS
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T17:40:00Z",
  "text":"VERDICT: PASS-FAIL\nDelta: tk-1 base..$new_tip branch fleet/thing\nFindings: hyphenated compound"}]
J
out_pass_fail=$(run tk-1 fleet/thing); rc_pass_fail=$?
[ "$rc_pass_fail" = 1 ] && ok "11w10 PASS-FAIL refuses as AMBIGUOUS without falling back to PASS" || bad "11w10 expected exit 1 on PASS-FAIL" "rc=$rc_pass_fail out=$out_pass_fail"
has "$out_pass_fail" "REFUSING: review verdict 'PASS-FAIL' is ambiguous" "11x22 refusal error names PASS-FAIL as ambiguous"
[ ! -f "$FIX/bd-updates.log" ] && ok "11x23 PASS-FAIL does NOT strip merge-queue label" || bad "11x23 merge-queue should not be stripped on PASS-FAIL"

# 11w11: Delimited conflicting tokens like 'VERDICT: PASS: FAIL' refuse as AMBIGUOUS (P1 finding)
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T17:45:00Z",
  "text":"VERDICT: PASS: FAIL\nDelta: tk-1 base..$new_tip branch fleet/thing\nFindings: colon conflicting"}]
J
out_colon_fail=$(run tk-1 fleet/thing); rc_colon_fail=$?
[ "$rc_colon_fail" = 1 ] && ok "11w11 PASS: FAIL refuses as AMBIGUOUS without clearing" || bad "11w11 expected exit 1 on PASS: FAIL" "rc=$rc_colon_fail out=$out_colon_fail"
has "$out_colon_fail" "REFUSING: review verdict 'PASS: FAIL' is ambiguous" "11x24 refusal error names PASS: FAIL as ambiguous"
[ ! -f "$FIX/bd-updates.log" ] && ok "11x25 PASS: FAIL does NOT strip merge-queue label" || bad "11x25 merge-queue should not be stripped on PASS: FAIL"
[ ! -f "$FIX/bd-comments-added.log" ] && ok "11x26 PASS: FAIL does NOT post accusatory comment" || bad "11x26 no comment should be posted on PASS: FAIL"

# 11y: Remote tracking ref origin/fleet/thing tip movement is detected even when local branch is unadvanced
git -C "$ROOT/repo" update-ref refs/remotes/origin/fleet/thing "$new_tip"
git -C "$ROOT/repo" branch -f fleet/thing "$thing_tip"
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-09T18:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..$thing_tip branch fleet/thing\nFindings: none"}]
J
out_remote_tip=$(run tk-1 fleet/thing); rc_remote_tip=$?
[ "$rc_remote_tip" = 1 ] && ok "11y pre-merge detects remote tip movement when local branch is stale" || bad "11y expected exit 1 on remote tip movement" "rc=$rc_remote_tip out=$out_remote_tip"
has "$out_remote_tip" "REFUSING: origin/fleet/thing tip $new_tip moved after review for $thing_tip" "11z remote tip refusal error explains remote tip moved"

echo "12. delta-identity fallback, placeholder filtering, and author-agnostic review (fleet-15b5)"
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"

# Setup branch fleet/delta1
git -C "$ROOT/repo" checkout -q -b fleet/delta1 main
echo "delta1 feat" > "$ROOT/repo/feat1.txt"
git -C "$ROOT/repo" add feat1.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "feat: delta1"
d1_rev=$(git -C "$ROOT/repo" rev-parse --short fleet/delta1)
d1_rev_full=$(git -C "$ROOT/repo" rev-parse fleet/delta1)

# Advance main
git -C "$ROOT/repo" checkout -q main
echo "main progress" > "$ROOT/repo/main_progress.txt"
git -C "$ROOT/repo" add main_progress.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "main: progress"

# Rebase fleet/delta1 onto updated main (pure rebase, byte-identical delta, new SHA)
git -C "$ROOT/repo" checkout -q fleet/delta1
git -C "$ROOT/repo" rebase -q main
d1_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/delta1)
git -C "$ROOT/repo" checkout -q main

# 12a-12e: Pure rebase delta identity fallback clears landing
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-lane-1","created_at":"2026-10-10T11:00:00Z",
  "text":"Reviewer subagent verdict:\nVERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_rev branch fleet/delta1\nRun ID: 11112222-3333-4444-5555-666677778888\nFindings: none"}]
J
out_d1=$(run tk-1 fleet/delta1); rc_d1=$?
[ "$rc_d1" = 0 ] && ok "12a pure rebase clears landing via delta identity fallback" || bad "12a expected exit 0 on rebase delta identity" "rc=$rc_d1 out=$out_d1"
has "$out_d1" "PASS (verdict: PASS) for commit $d1_rev (rebased: delta identical to tip $d1_tip)" "12b landing message explains rebase delta identity"
j_d1=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_d1")" "CURRENT" "12c JSON review state is CURRENT on delta identity"
eq "$(jq -r '.review.cleared' <<<"$j_d1")" "true" "12d JSON review cleared is true on delta identity"
eq "$(jq -r '.review.delta_identical' <<<"$j_d1")" "true" "12e JSON review delta_identical is true"
eq "$(jq -r '.review.run_id' <<<"$j_d1")" "11112222-3333-4444-5555-666677778888" "12e2 JSON review run_id extracted"
# In the delta-identical rebase case, either the reviewed SHA or the new tip
# may be the withdrawal target; a third older commit may NOT silently clear.
cp "$B" "$B.pre-retraction"
for target in "$d1_rev" "$d1_tip"; do
  jq --arg sha "$target" --arg branch 'fleet/delta1' '. + [{author:"proj-lane-1",created_at:"2026-10-10T12:00:00Z",text:("VERDICT: WITHDRAWN\nDelta: tk-1 base.."+$sha+" branch "+$branch)}]' "$B.pre-retraction" > "$B"
  j_d1_ret=$(run --print-json tk-1 fleet/delta1)
  eq "$(jq -r '.review.state' <<<"$j_d1_ret")/$(jq -r '.review.cleared' <<<"$j_d1_ret")" 'WITHDRAWN/false' "12e3 delta-identity withdrawal pinned to $target revokes"
done
mv "$B.pre-retraction" "$B"

# 12f-12h: Negative fixture 1: deltas differ after rebase (author added/changed code on branch)
git -C "$ROOT/repo" checkout -q fleet/delta1
echo "additional unreviewed change" >> "$ROOT/repo/feat1.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "feat: unreviewed addition"
d1_diverged_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/delta1)
git -C "$ROOT/repo" checkout -q main

rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
out_d1_diff=$(run tk-1 fleet/delta1); rc_d1_diff=$?
[ "$rc_d1_diff" = 1 ] && ok "12f differing delta after rebase refuses to land" || bad "12f expected exit 1 when deltas differ" "rc=$rc_d1_diff out=$out_d1_diff"
has "$out_d1_diff" "REFUSING: origin/fleet/delta1 tip $d1_diverged_tip moved after review for $d1_rev" "12g refusal error explains tip moved when deltas differ"
has "$(cat "$FIX/bd-updates.log" 2>/dev/null)" "bd update tk-1 --remove-label merge-queue" "12h merge-queue stripped when deltas differ"

# 12i: Negative fixture 2: invalid explicit base on an otherwise identical rebase fails closed (P1 finding)
# Reset fleet/delta1 back to d1_tip where delta identity holds
git -C "$ROOT/repo" branch -f fleet/delta1 "$d1_tip"
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-lane-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 deadbeef..$d1_rev branch fleet/delta1\nFindings: none"}]
J
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
out_bad_base=$(run tk-1 fleet/delta1); rc_bad_base=$?
[ "$rc_bad_base" = 1 ] && ok "12i invalid explicit delta base fails closed without falling back to inferred base" || bad "12i expected exit 1 on invalid explicit base" "rc=$rc_bad_base out=$out_bad_base"

# 12i2: Non-hex malformed explicit base fails closed without falling back to inferred base (P1 finding)
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-lane-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 invalidbase..$d1_rev branch fleet/delta1\nFindings: none"}]
J
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
out_malformed_base=$(run tk-1 fleet/delta1); rc_malformed_base=$?
[ "$rc_malformed_base" = 1 ] && ok "12i2 malformed non-hex explicit delta base fails closed" || bad "12i2 expected exit 1 on malformed base" "rc=$rc_malformed_base out=$out_malformed_base"

# 12i3: Dotted explicit base fails closed without falling back to inferred base (P1 finding)
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-lane-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 missing.base..$d1_rev branch fleet/delta1\nFindings: none"}]
J
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
out_dotted_base=$(run tk-1 fleet/delta1); rc_dotted_base=$?
[ "$rc_dotted_base" = 1 ] && ok "12i3 dotted explicit delta base fails closed" || bad "12i3 expected exit 1 on dotted base" "rc=$rc_dotted_base out=$out_dotted_base"

# 12j: Negative fixture 3: changed whitespace produces identical patch-id but differing diff; must refuse (P1 finding)
git -C "$ROOT/repo" checkout -q fleet/delta1
echo "delta1  feat" > "$ROOT/repo/feat1.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "feat: whitespace change"
d1_ws_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/delta1)
git -C "$ROOT/repo" checkout -q main

cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-lane-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..$d1_rev branch fleet/delta1\nFindings: none"}]
J
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
out_ws=$(run tk-1 fleet/delta1); rc_ws=$?
[ "$rc_ws" = 1 ] && ok "12j whitespace-only modification after rebase refuses to land" || bad "12j expected exit 1 on whitespace change" "rc=$rc_ws out=$out_ws"
has "$out_ws" "REFUSING: origin/fleet/delta1 tip $d1_ws_tip moved after review for $d1_rev" "12k whitespace change refusal error explains tip moved"

# 12l-12o: VERDICT placeholder filtering
# Reset fleet/delta1 back to d1_tip where delta identity held
git -C "$ROOT/repo" branch -f fleet/delta1 "$d1_tip"
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_rev branch fleet/delta1\nFindings: none"},
 {"author":"proj-lane-1","created_at":"2026-10-10T12:00:00Z",
  "text":"Handoff guidelines:\nVERDICT: <word>\nVERDICT: <PASS|FAIL>\nVERDICT: [verdict]\nVERDICT: TODO"}]
J
out_ph=$(run tk-1 fleet/delta1); rc_ph=$?
[ "$rc_ph" = 0 ] && ok "12l later placeholder VERDICT comment does NOT override earlier real verdict" || bad "12l expected exit 0 when later comment is placeholder" "rc=$rc_ph out=$out_ph"
has "$out_ph" "PASS (verdict: PASS) for commit $d1_rev" "12m landing message retains earlier real PASS verdict"

# 12n: Comment only having placeholder reports NONE instead of false AMBIGUOUS refusal
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"Handoff template:\nVERDICT: <word>\nDelta: tk-1 base..<sha>"}]
J
j_ph_only=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_ph_only")" "NONE" "12n comment with only placeholder is not picked as verdict (state NONE)"
eq "$(jq -r '.review.cleared' <<<"$j_ph_only")" "false" "12o comment with only placeholder is not cleared"

# 12p: 'tip: <sha>' with colon is directly extracted as reviewed SHA
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-lane-1","created_at":"2026-10-10T11:00:00Z",
  "text":"Reviewer subagent verdict:\nVERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\ntip: $d1_rev\nFindings: none"}]
J
out_tip_colon=$(run tk-1 fleet/delta1); rc_tip_colon=$?
[ "$rc_tip_colon" = 0 ] && ok "12p tip: <sha> with colon extracts reviewed SHA and clears via delta identity" || bad "12p expected exit 0 on tip: <sha>" "rc=$rc_tip_colon out=$out_tip_colon"
has "$out_tip_colon" "PASS (verdict: PASS) for commit $d1_rev" "12q landing message extracts commit from tip: <sha>"

# 12r: Subagent reviewer inheriting authoring lane's actor is NOT rejected - provided the verdict names
# its reviewer's model and that reviewer is cross-family (fleet-ry7m: same actor, no provenance = refused)
cat > "$B" <<J
[{"author":"authoring-lane","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"authoring-lane","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_rev branch fleet/delta1\nRun ID: 99998888-7777-6666-5555-444433332222\nFindings: none"}]
J
out_same_author=$(run tk-1 fleet/delta1); rc_same_author=$?
[ "$rc_same_author" = 0 ] && ok "12r review comment inheriting authoring lane actor clears without refusal" || bad "12r expected exit 0 when reviewer has authoring lane actor" "rc=$rc_same_author out=$out_same_author"
has "$out_same_author" "PASS (verdict: PASS) for commit $d1_rev" "12s landing message carries PASS for subagent reviewer"

# 12t-12v: Relayed review verdict ('Reviewer verdict: ...') clears landing (fleet-t5c0)
cat > "$B" <<J
[{"author":"authoring-lane","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"authoring-lane","created_at":"2026-10-10T11:00:00Z",
  "text":"Reviewer verdict: OK (PASS) on branch fleet/delta1 @ $d1_tip - reviewer openai-codex/gpt-6-sol, implementer zai/glm-5.3\nRun ID: aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\nFindings: none"}]
J
out_relayed=$(run tk-1 fleet/delta1); rc_relayed=$?
[ "$rc_relayed" = 0 ] && ok "12t relayed review verdict clears landing" || bad "12t expected exit 0 on relayed verdict" "rc=$rc_relayed out=$out_relayed"
has "$out_relayed" "PASS (verdict: OK) for commit $d1_tip" "12u landing message carries OK verdict for relayed review"
j_relayed=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_relayed")" "CURRENT" "12v JSON review state is CURRENT for relayed review"
eq "$(jq -r '.review.cleared' <<<"$j_relayed")" "true" "12w JSON review cleared is true for relayed review"

# 12x-12y: Relayed placeholder ('Reviewer verdict: <word>') is ignored (fleet-t5c0)
cat > "$B" <<J
[{"author":"authoring-lane","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"authoring-lane","created_at":"2026-10-10T11:00:00Z",
  "text":"Reviewer verdict: <word>\nDelta: tk-1 base..<sha>"}]
J
j_rel_ph=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_rel_ph")" "NONE" "12x relayed placeholder is not picked as verdict (state NONE)"
eq "$(jq -r '.review.cleared' <<<"$j_rel_ph")" "false" "12y relayed placeholder is not cleared"

# 12z-12z2: Missing review verdict (state NONE) refuses to land and removes merge-queue label (fleet-t5c0)
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
out_missing_refuse=$(run tk-1 fleet/delta1); rc_missing_refuse=$?
[ "$rc_missing_refuse" = 1 ] && ok "12z missing review verdict refuses to land" || bad "12z expected exit 1 on missing review verdict" "rc=$rc_missing_refuse out=$out_missing_refuse"
# fleet-3wtzh: 12z1, 12z2b, 12z2b2 move from SEEN to ABSENT for one reason: the
# near-miss population is now the parser's REV_CAND, not comments matching a substring.
# The placeholder is explicitly excluded from REV_CAND (12x above), so it cannot be "seen".
has "$out_missing_refuse" "REFUSING: no review verdict found on bead tk-1" "12z1 placeholder is ABSENT from parsed candidates"
hasnt "$(cat "$FIX/bd-updates.log" 2>/dev/null)" "--remove-label merge-queue" "12z2 missing review verdict does NOT strip the merge-queue label (fleet-fudl: a tool that cannot read the queue must not write to it)"
has "$out_missing_refuse" "ABSENT, not unparseable" "12z2b excluded placeholder is ABSENT, not SEEN-BUT-NOT-ACCEPTED"
has "$out_missing_refuse" "NO verdict-shaped candidate found" "12z2b1 ABSENT wording does not claim the comment lacks the word verdict"
hasnt "$out_missing_refuse" "seen:" "12z2b2 excluded placeholder is not quoted as a parsed candidate"
has "$out_missing_refuse" "label left as it was" "12z2c ...and says the queue state was not touched"

# 12z3-12z5: Unqueued bead without merge-queue label refuses without modifying bead (Finding 1)
cat > "$ROOT/fix/show.json" <<'J'
[{"id":"tk-unqueued","title":"Add unqueued thing","description":"Not queued.","status":"open","priority":2,"labels":[]}]
J
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
out_unqueued=$(run tk-unqueued fleet/delta1); rc_unqueued=$?
[ "$rc_unqueued" = 1 ] && ok "12z3 unqueued bead with missing review verdict refuses to land" || bad "12z3 expected exit 1 on unqueued missing verdict" "rc=$rc_unqueued out=$out_unqueued"
has "$out_unqueued" "bead tk-unqueued" "12z4 refusal message names the bead"
has "$out_unqueued" "Clearance not satisfied (bead was not queued)" "12z4b refusal message explains bead was not queued"
hasnt "$(cat "$FIX/bd-updates.log" 2>/dev/null)" "tk-unqueued" "12z5 unqueued bead does NOT strip merge-queue or run bd update"
hasnt "$(cat "$FIX/bd-comments-added.log" 2>/dev/null)" "tk-unqueued" "12z6 unqueued bead does NOT have rejection comment posted"

# Restore tk-1 in show.json for subsequent tests
cat > "$ROOT/fix/show.json" <<'J'
[{"id":"tk-1","title":"Add the thing","description":"The thing was missing.","status":"open","priority":2,"labels":["merge-queue"]}]
J

# 12z7-12z9: Nested verdict prefixes (e.g. Reviewer verdict: Merge verdict: OK) (Finding 2)
cat > "$B" <<J
[{"author":"authoring-lane","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"coord-lane","created_at":"2026-10-10T11:00:00Z",
  "text":"Reviewer verdict: Merge verdict: OK (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash) on branch fleet/delta1 @ $d1_tip\nFindings: none"}]
J
out_nested=$(run tk-1 fleet/delta1); rc_nested=$?
[ "$rc_nested" = 0 ] && ok "12z7 nested verdict prefix clears landing" || bad "12z7 expected exit 0 on nested verdict" "rc=$rc_nested out=$out_nested"
has "$out_nested" "PASS (verdict: OK) for commit $d1_tip" "12z8 landing message carries OK verdict for nested prefix"
j_nested=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_nested")" "CURRENT" "12z9 JSON review state is CURRENT for nested prefix"
eq "$(jq -r '.review.cleared' <<<"$j_nested")" "true" "12z10 JSON review cleared is true for nested prefix"

# 12z11: Coordinator relays a reviewer's verdict under a direct Merge verdict: prefix (Finding 2).
# The summary is the BRANCH AUTHOR's; coord is a different actor relaying a named cross-family reviewer -
# other-lane with comparable provenance, the shape fleet-ry7m must keep clearing (coord's guard).
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"coord-lane","created_at":"2026-10-10T11:00:00Z",
  "text":"Merge verdict: OK on branch fleet/delta1 @ $d1_tip - reviewer openai-codex/gpt-6-sol vs implementer deepseek/deepseek-flash transcribed by coord\nFindings: none"}]
J
out_coord=$(run tk-1 fleet/delta1); rc_coord=$?
[ "$rc_coord" = 0 ] && ok "12z11 Merge verdict: prefix clears landing" || bad "12z11 expected exit 0 on Merge verdict" "rc=$rc_coord out=$out_coord"
has "$out_coord" "PASS (verdict: OK) for commit $d1_tip" "12z12 landing message carries OK verdict for Merge verdict:"

# 12z13-12z14: PENDING review mentioning OK in prose does NOT clear landing (Reviewer finding P1)
cat > "$B" <<J
[{"author":"authoring-lane","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"coord-lane","created_at":"2026-10-10T11:00:00Z",
  "text":"Reviewer verdict: PENDING — awaiting OK @ $d1_tip"}]
J
out_pending=$(run tk-1 fleet/delta1); rc_pending=$?
[ "$rc_pending" = 1 ] && ok "12z13 pending review refuses as ambiguous" || bad "12z13 expected exit 1 on pending review" "rc=$rc_pending out=$out_pending"
has "$out_pending" "REFUSING: review verdict 'PENDING — awaiting OK @ $d1_tip' is ambiguous" "12z14 refusal error explains ambiguous pending verdict"

# 12z15-12z16: 'No reviewer verdict:' prefix does NOT match as a verdict line (Reviewer finding P1)
cat > "$B" <<J
[{"author":"authoring-lane","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"coord-lane","created_at":"2026-10-10T11:00:00Z",
  "text":"No reviewer verdict: OK @ $d1_tip"}]
J
j_no_rev=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_no_rev")" "NONE" "12z15 'No reviewer verdict:' does not match as verdict (state NONE)"
eq "$(jq -r '.review.cleared' <<<"$j_no_rev")" "false" "12z16 'No reviewer verdict:' is not cleared"

# 13. prose-shadow fallback and conflicting SHA detection (fleet-0hs7)
# 12ctx: fleet-6mvlg - a rebase that moves only CONTEXT must still reuse the reviewed delta.
# 12a's fixture ADDS A NEW FILE, so its rebase cannot move any context and the old byte comparison of
# `git diff --binary` survived by accident: the green agreed with expectation without testing the property.
# The defect needs a change to an EXISTING file that main already has, with main moving lines ABOVE it - then
# the context lines, the hunk header (@@ -3 +3 @@ -> @@ -4 +4 @@, because the change sits at a different
# line) and the index blob-hash line all change, while the added/removed lines do not.
printf '%s\n' '[{"id":"tk-1","title":"Add the thing","description":"The thing was missing.","status":"open","priority":2,"labels":["merge-queue"]}]' > "$FIX/show.json"
git -C "$ROOT/repo" checkout -q main
printf 'one\ntwo\nthree\nfour\nfive\n' > "$ROOT/repo/ctx.txt"
git -C "$ROOT/repo" add ctx.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "ctx: base lines on main"
git -C "$ROOT/repo" checkout -q -b fleet/ctx1 main
sed -i 's/^three$/three-EDITED/' "$ROOT/repo/ctx.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "ctx: edit the third line"
ctx_rev=$(git -C "$ROOT/repo" rev-parse --short fleet/ctx1)
# main now moves a line ABOVE the change: pure context movement for this delta
git -C "$ROOT/repo" checkout -q main
{ echo "zero"; cat "$ROOT/repo/ctx.txt"; } > "$ROOT/repo/ctx.tmp" && mv "$ROOT/repo/ctx.tmp" "$ROOT/repo/ctx.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "main: moves above the change"
git -C "$ROOT/repo" checkout -q fleet/ctx1
git -C "$ROOT/repo" rebase -q main
ctx_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/ctx1)
git -C "$ROOT/repo" checkout -q main
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: ctx.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-lane-1","created_at":"2026-10-10T11:00:00Z",
  "text":"Reviewer subagent verdict:\nVERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$ctx_rev branch fleet/ctx1\nFindings: none"}]
J
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
out_ctx=$(run tk-1 fleet/ctx1); rc_ctx=$?
[ "$rc_ctx" = 0 ] && ok "12ctx1 a rebase that moved only context still reuses the reviewed delta (fleet-6mvlg)" || bad "12ctx1 a context-moving rebase refused a valid REUSE" "rc=$rc_ctx out=$out_ctx"
j_ctx=$(run --print-json tk-1 fleet/ctx1)
eq "$(jq -r '.review.delta_identical' <<<"$j_ctx")" "true" "12ctx2 JSON review delta_identical is true across a context-moving rebase"
eq "$(jq -r '.review.state' <<<"$j_ctx")" "CURRENT" "12ctx3 JSON review state is CURRENT across a context-moving rebase"
# The control, on the SAME fixture: change the delta CONTENT and the identity must fail. The fixture's own
# edit is asserted first, so a control that changed nothing cannot pass as a control (fleet-6mvlg report).
git -C "$ROOT/repo" checkout -q fleet/ctx1
sed -i 's/^three-EDITED$/three-DIFFERENT/' "$ROOT/repo/ctx.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "ctx: change the content"
has "$(tr '\n' ' ' < "$ROOT/repo/ctx.txt")" "three-DIFFERENT" "12ctx4 the control fixture really did change the content"
ctx_div=$(git -C "$ROOT/repo" rev-parse --short fleet/ctx1)
git -C "$ROOT/repo" checkout -q main
out_ctx_div=$(run tk-1 fleet/ctx1); rc_ctx_div=$?
[ "$rc_ctx_div" = 1 ] && ok "12ctx5 the control: a re-cut whose CONTENT changed still refuses (the digest discriminates)" || bad "12ctx5 changed content was reused" "rc=$rc_ctx_div out=$out_ctx_div"
has "$out_ctx_div" "REFUSING: origin/fleet/ctx1 tip $ctx_div moved after review for $ctx_rev" "12ctx6 refusal error explains the tip moved when the content changed"

# 12ctx7-12ctx12: FALSE REUSE is the dangerous direction (the review ask on fleet-6mvlg): a digest that
# ignores a real difference lands work that was never gated. Two shapes must never digest identically - a
# delta whose changed line CONTENT begins with `--` (it renders as `---...` in the diff, which a prefix
# filter drops) and a BINARY delta (no +/- lines at all). Each arm keeps a verdict pinned to an earlier
# commit on the same branch and asserts the tool REFUSES.
printf '%s\n' '[{"id":"tk-1","title":"Add the thing","description":"The thing was missing.","status":"open","priority":2,"labels":["merge-queue"]}]' > "$FIX/show.json"
git -C "$ROOT/repo" checkout -q main
printf 'a\n---\nb\n' > "$ROOT/repo/dash.md"
git -C "$ROOT/repo" add dash.md && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "dash: base on main"
git -C "$ROOT/repo" checkout -q -b fleet/ctx2 main
sed -i 's/^---$/++X/' "$ROOT/repo/dash.md"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "ctx2: the reviewed delta"
ctx2_rev=$(git -C "$ROOT/repo" rev-parse --short fleet/ctx2)
sed -i 's/^++X$/++Y/' "$ROOT/repo/dash.md"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "ctx2: a DIFFERENT delta of the same shape"
ctx2_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/ctx2)
git -C "$ROOT/repo" checkout -q main
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: ctx2.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-lane-1","created_at":"2026-10-10T11:00:00Z",
  "text":"Reviewer subagent verdict:\nVERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$ctx2_rev branch fleet/ctx2\nFindings: none"}]
J
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
out_dash=$(run tk-1 fleet/ctx2); rc_dash=$?
[ "$rc_dash" = 1 ] && ok "12ctx7 a delta whose changed lines begin with -- is not confused with a different one" || bad "12ctx7 FALSE REUSE of a delta that only touches -- lines" "rc=$rc_dash out=$out_dash"
has "$out_dash" "REFUSING: origin/fleet/ctx2 tip $ctx2_tip moved after review for $ctx2_rev" "12ctx8 the refusal names the tip movement for the -- case"

git -C "$ROOT/repo" checkout -q main
printf 'BIN\000\001\002' > "$ROOT/repo/blob.bin"
git -C "$ROOT/repo" add blob.bin && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "bin: base on main"
git -C "$ROOT/repo" checkout -q -b fleet/ctx3 main
printf 'BIN\000\377' > "$ROOT/repo/blob.bin"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "ctx3: the reviewed delta"
ctx3_rev=$(git -C "$ROOT/repo" rev-parse --short fleet/ctx3)
printf 'BIN\000\356' > "$ROOT/repo/blob.bin"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "ctx3: a DIFFERENT binary delta"
ctx3_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/ctx3)
git -C "$ROOT/repo" checkout -q main
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: ctx3.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-lane-1","created_at":"2026-10-10T11:00:00Z",
  "text":"Reviewer subagent verdict:\nVERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$ctx3_rev branch fleet/ctx3\nFindings: none"}]
J
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
out_bin=$(run tk-1 fleet/ctx3); rc_bin=$?
[ "$rc_bin" = 1 ] && ok "12ctx9 a binary delta is not confused with a different binary delta" || bad "12ctx9 FALSE REUSE of a binary delta (no +/- lines to digest)" "rc=$rc_bin out=$out_bin"
has "$out_bin" "REFUSING: origin/fleet/ctx3 tip $ctx3_tip moved after review for $ctx3_rev" "12ctx10 the refusal names the tip movement for the binary case"

# 12ctx11-12ctx16: the four review findings ON THE DIGEST RECORD ITSELF (fleet-chyz1 mode, fleet-2bg5n
# position, fleet-qnuk6 rename-vs-copy, fleet-lczpm add-vs-delete + its empty-file twin). These call
# flm_delta_digest DIRECTLY, because that is the unit the findings name: reached end to end, some of these
# shapes are ALSO caught by the file-list gate, which would hide a digest that still conflates them. `dlm`
# evaluates the function in the fixture repo (it diffs whatever repo it is run in), so a difference here is a
# difference in the record and nothing else.
dlm() { ( cd "$ROOT/repo" && eval "$(sed -n '/^flm_delta_digest() {/,/^}/p' "$LM")" && flm_delta_digest "$1" "$2" ); }

# fleet-chyz1: a chmod +x emits `old mode`/`new mode` and NOT ONE +/- line, so a digest built from +/- lines
# alone cannot see it. Two deltas with the SAME content change, one executable and one not, must differ.
git -C "$ROOT/repo" checkout -q main
printf 'run\n' > "$ROOT/repo/mode.sh"
git -C "$ROOT/repo" add mode.sh && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "dg: mode base"
dg_m_base=$(git -C "$ROOT/repo" rev-parse main)
git -C "$ROOT/repo" checkout -q -b fleet/dgm main
printf 'run --flag\n' > "$ROOT/repo/mode.sh"; chmod 755 "$ROOT/repo/mode.sh"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "dgm: the edit + chmod +x"
dgm_rev=$(git -C "$ROOT/repo" rev-parse fleet/dgm)
git -C "$ROOT/repo" checkout -q main; git -C "$ROOT/repo" checkout -q -b fleet/dgm2 main
printf 'run --flag\n' > "$ROOT/repo/mode.sh"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "dgm2: the same edit, mode untouched"
dgm2_tip=$(git -C "$ROOT/repo" rev-parse fleet/dgm2)
[ "$(dlm "$dg_m_base" "$dgm_rev")" != "$(dlm "$dg_m_base" "$dgm2_tip")" ] && ok "12ctx11 a chmod +x is part of the delta (fleet-chyz1)" || bad "12ctx11 a mode change digested identically to no mode change"

# fleet-2bg5n: the same added line at a different position in the same file. One line of context either side
# is what makes these two different, and it is also what a context-moving rebase keeps identical (12ctx1).
git -C "$ROOT/repo" checkout -q main
printf 'one\ntwo\nthree\n' > "$ROOT/repo/pos.txt"
git -C "$ROOT/repo" add pos.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "dg: position base"
dg_p_base=$(git -C "$ROOT/repo" rev-parse main)
git -C "$ROOT/repo" checkout -q -b fleet/dgp main
sed -i '1a EXTRA' "$ROOT/repo/pos.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "dgp: EXTRA after line 1"
dgp_rev=$(git -C "$ROOT/repo" rev-parse fleet/dgp)
git -C "$ROOT/repo" checkout -q main; git -C "$ROOT/repo" checkout -q -b fleet/dgp2 main
sed -i '3a EXTRA' "$ROOT/repo/pos.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "dgp2: EXTRA after line 3"
dgp2_tip=$(git -C "$ROOT/repo" rev-parse fleet/dgp2)
[ "$(dlm "$dg_p_base" "$dgp_rev")" != "$(dlm "$dg_p_base" "$dgp2_tip")" ] && ok "12ctx12 the same line at a different position is a different delta (fleet-2bg5n)" || bad "12ctx12 identical added lines at two positions digested identically"

# fleet-qnuk6: rename DETECTION is off, so a rename is a delete plus an add and cannot be read as a copy that
# leaves the original in place. Both branches produce new.txt with identical content and one keeps old.txt.
git -C "$ROOT/repo" checkout -q main
printf 'keep\n' > "$ROOT/repo/rn.txt"
git -C "$ROOT/repo" add rn.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "dg: rename base"
dg_r_base=$(git -C "$ROOT/repo" rev-parse main)
git -C "$ROOT/repo" checkout -q -b fleet/dgr main
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t mv rn.txt renamed.txt; printf 'mod\n' >> "$ROOT/repo/renamed.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "dgr: rename + edit"
dgr_rev=$(git -C "$ROOT/repo" rev-parse fleet/dgr)
git -C "$ROOT/repo" checkout -q main; git -C "$ROOT/repo" checkout -q -b fleet/dgr2 main
cp "$ROOT/repo/rn.txt" "$ROOT/repo/renamed.txt"; printf 'mod\n' >> "$ROOT/repo/renamed.txt"
git -C "$ROOT/repo" add -A && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "dgr2: copy + edit, original kept"
dgr2_tip=$(git -C "$ROOT/repo" rev-parse fleet/dgr2)
[ "$(dlm "$dg_r_base" "$dgr_rev")" != "$(dlm "$dg_r_base" "$dgr2_tip")" ] && ok "12ctx13 a rename is not a copy (fleet-qnuk6)" || bad "12ctx13 a rename and a copy digested identically"

# fleet-lczpm: the blob fallback must carry the ACTION. An addition and a deletion of the same bytes are two
# different records; the old fallback hashed whichever blob existed and produced `f:blob:<sha>` for both. The
# two sides need different bases to be an add and a delete at once, which is exactly the seam the finding is at.
printf 'BIN\000\001' > "$ROOT/repo/blob.bin"
git -C "$ROOT/repo" checkout -q -b fleet/dgb main
dgb_add_base=$(git -C "$ROOT/repo" rev-parse main)
git -C "$ROOT/repo" add blob.bin && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "dgb: ADD blob.bin"
dgb_add=$(git -C "$ROOT/repo" rev-parse fleet/dgb)
git -C "$ROOT/repo" checkout -q main
printf 'BIN\000\001' > "$ROOT/repo/blob.bin"
git -C "$ROOT/repo" add blob.bin && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "dg: main gains blob.bin"
dgb_del_base=$(git -C "$ROOT/repo" rev-parse main)
git -C "$ROOT/repo" checkout -q -b fleet/dgbd main
git -C "$ROOT/repo" rm -q blob.bin && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "dgbd: DELETE blob.bin"
dgb_del=$(git -C "$ROOT/repo" rev-parse fleet/dgbd)
# The premise is asserted, not assumed: the add side HAS the blob, the delete side does NOT, and the bytes are
# the same on both sides. Without this an arm whose fixture silently failed to add the file compares two empty
# deltas, differs, and passes without testing anything - the exact vacuity this section exists to catch.
eq "$(git -C "$ROOT/repo" rev-parse "$dgb_add:blob.bin")" "$(git -C "$ROOT/repo" rev-parse "$dgb_del_base:blob.bin")" "12ctx14premise both sides carry the SAME blob bytes"
[ -z "$(git -C "$ROOT/repo" rev-parse -q --verify "$dgb_del:blob.bin" 2>/dev/null)" ] && ok "12ctx14premise2 the delete side really has no blob.bin left" || bad "12ctx14premise2 the delete fixture kept the file, so it tests nothing"
[ "$(dlm "$dgb_add_base" "$dgb_add")" != "$(dlm "$dgb_del_base" "$dgb_del")" ] && ok "12ctx14 an addition of a blob is not a deletion of it (fleet-lczpm)" || bad "12ctx14 an add and a delete of the same bytes digested identically"

# The empty-file twin of the same seam: an empty file has no +/- lines and no bytes to tell add from delete.
git -C "$ROOT/repo" checkout -q main
: > "$ROOT/repo/empty.txt"
git -C "$ROOT/repo" checkout -q -b fleet/dge main
dge_add_base=$(git -C "$ROOT/repo" rev-parse main)
git -C "$ROOT/repo" add empty.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "dge: ADD empty.txt"
dge_add=$(git -C "$ROOT/repo" rev-parse fleet/dge)
git -C "$ROOT/repo" checkout -q main
: > "$ROOT/repo/empty.txt"
git -C "$ROOT/repo" add empty.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "dg: main gains empty.txt"
dge_del_base=$(git -C "$ROOT/repo" rev-parse main)
git -C "$ROOT/repo" checkout -q -b fleet/dged main
git -C "$ROOT/repo" rm -q empty.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "dged: DELETE empty.txt"
dge_del=$(git -C "$ROOT/repo" rev-parse fleet/dged)
eq "$(git -C "$ROOT/repo" rev-parse "$dge_add:empty.txt")" "$(git -C "$ROOT/repo" rev-parse "$dge_del_base:empty.txt")" "12ctx15premise both sides carry the same (empty) blob"
[ -z "$(git -C "$ROOT/repo" rev-parse -q --verify "$dge_del:empty.txt" 2>/dev/null)" ] && ok "12ctx15premise2 the delete side really has no empty.txt left" || bad "12ctx15premise2 the delete fixture kept the file, so it tests nothing"
[ "$(dlm "$dge_add_base" "$dge_add")" != "$(dlm "$dge_del_base" "$dge_del")" ] && ok "12ctx15 an addition of an empty file is not a deletion of it (fleet-lczpm, empty twin)" || bad "12ctx15 an empty file's add and delete digested identically"

# 12ctx16-12ctx17: fleet-2bg5n reached END TO END, the way the finding was observed (delta_identical:true,
# cleared:true). The digest arms above prove the record; this proves the tool refuses on it.
printf '%s\n' '[{"id":"tk-1","title":"Add the thing","description":"The thing was missing.","status":"open","priority":2,"labels":["merge-queue"]}]' > "$FIX/show.json"
git -C "$ROOT/repo" checkout -q main
printf 'left\nmid\nright\n' > "$ROOT/repo/place.txt"
git -C "$ROOT/repo" add place.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "place: base on main"
git -C "$ROOT/repo" checkout -q -b fleet/place main
sed -i '1a INSERTED' "$ROOT/repo/place.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "place: the reviewed delta"
place_rev=$(git -C "$ROOT/repo" rev-parse --short fleet/place)
printf 'left\nmid\nright\nINSERTED\n' > "$ROOT/repo/place.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "place: the same line, moved to the end"
place_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/place)
git -C "$ROOT/repo" checkout -q main
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: place.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-lane-1","created_at":"2026-10-10T11:00:00Z",
  "text":"Reviewer subagent verdict:\nVERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$place_rev branch fleet/place\nFindings: none"}]
J
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
out_place=$(run tk-1 fleet/place); rc_place=$?
[ "$rc_place" = 1 ] && ok "12ctx16 a delta whose line moved is refused end to end (fleet-2bg5n)" || bad "12ctx16 the tool reused a delta whose only change was the line's position" "rc=$rc_place out=$out_place"
has "$out_place" "REFUSING: origin/fleet/place tip $place_tip moved after review for $place_rev" "12ctx17 the refusal names the tip movement for the moved-line case"


# 12ctx18-12ctx22: fleet-2bg5n, ROUND 2 (reviewer openai-codex/gpt-6-sol, 2026-10-15). 12ctx12/12ctx16 cover a
# line that moves to a DIFFERENT neighbourhood, which one line of context already catches. The hole is a move
# between two IDENTICAL neighbourhoods (A/B/C ... A/B/C): the record the digest is built from is the same for
# both trees, so the record alone would clear an unreviewed move. The fixture asserts that premise itself -
# without it these arms would pass on a fixture that never built the aliasing case.
git -C "$ROOT/repo" checkout -q main
printf 'A\nB\nC\nA\nB\nC\n' > "$ROOT/repo/twice.txt"
git -C "$ROOT/repo" add twice.txt && git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -m "twice: two identical groups on main"
twice_base=$(git -C "$ROOT/repo" rev-parse --short main)
git -C "$ROOT/repo" checkout -q -b fleet/twice main
printf 'A\nB\nNEW\nC\nA\nB\nC\n' > "$ROOT/repo/twice.txt"        # reviewed: NEW in the FIRST group
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "twice: the reviewed delta"
twice_rev=$(git -C "$ROOT/repo" rev-parse --short fleet/twice)
printf 'A\nB\nC\nA\nB\nNEW\nC\n' > "$ROOT/repo/twice.txt"        # unreviewed: NEW MOVED to the identical SECOND group
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "twice: NEW moved into the identical second group"
twice_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/twice)
git -C "$ROOT/repo" update-ref refs/remotes/origin/fleet/twice "$twice_tip"
git -C "$ROOT/repo" checkout -q main
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: twice.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-lane-1","created_at":"2026-10-10T11:00:00Z",
  "text":"Reviewer subagent verdict:\nVERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$twice_rev branch fleet/twice\nFindings: none"}]
J
rm -f "$FIX/bd-comments-added.log" "$FIX/bd-updates.log"
# The premise, in two halves: the trees really differ, and the RECORD really is the same for both (that is the
# aliasing the finding reports; if the record differed, the old digest alone would have refused and the tree
# identity would be untested).
[ "$(git -C "$ROOT/repo" rev-parse "$twice_rev:twice.txt")" != "$(git -C "$ROOT/repo" rev-parse "$twice_tip:twice.txt")" ] && ok "12ctx18premise1 the two trees carry different content (the move is real)" || bad "12ctx18premise1 the fixture's move changed nothing, so it tests nothing"
eq "$(dlm "$twice_base" "$twice_rev")" "$(dlm "$twice_base" "$twice_tip")" "12ctx18premise2 the digest record alone IS identical across the move - exactly the finding"
out_twice=$(run tk-1 fleet/twice); rc_twice=$?
[ "$rc_twice" = 1 ] && ok "12ctx19 a move between identical neighbourhoods is refused end to end (fleet-2bg5n round 2)" || bad "12ctx19 FALSE REUSE: an unreviewed move between identical neighbourhoods carried the clearance" "rc=$rc_twice out=$out_twice"
has "$out_twice" "REFUSING: origin/fleet/twice tip $twice_tip moved after review for $twice_rev" "12ctx20 the refusal names the tip movement for the identical-neighbourhood move"
j_twice=$(run --print-json tk-1 fleet/twice)
eq "$(jq -r '.review.delta_identical' <<<"$j_twice")" "false" "12ctx21 JSON review delta_identical is false when the position moved"
# CONTROL, on the SAME file and the SAME reviewed commit: a pure re-cut (main inserts a line above, the
# reviewed delta unchanged) must still REUSE. Without this arm the tree identity could have bought correctness
# by refusing every re-cut, which is the defect fleet-6mvlg was raised to fix.
git -C "$ROOT/repo" checkout -q main
{ echo "PREPENDED"; cat "$ROOT/repo/twice.txt"; } > "$ROOT/repo/twice.tmp" && mv "$ROOT/repo/twice.tmp" "$ROOT/repo/twice.txt"
git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q -am "main: moves above the change"
git -C "$ROOT/repo" checkout -q fleet/twice && git -C "$ROOT/repo" reset -q --hard "$twice_rev" && git -C "$ROOT/repo" rebase -q main
twice_rcut=$(git -C "$ROOT/repo" rev-parse --short fleet/twice)
git -C "$ROOT/repo" update-ref refs/remotes/origin/fleet/twice "$twice_rcut"
git -C "$ROOT/repo" checkout -q main
[ "$(dlm "$twice_base" "$twice_rev")" = "$(dlm main "$twice_rcut")" ] && ok "12ctx22premise the re-cut delta really is the same record (so the control tests REUSE, not sameness of digest)" || bad "12ctx22premise the control's re-cut changed the delta record, so it is not a control"
out_rcut=$(run tk-1 fleet/twice); rc_rcut=$?
[ "$rc_rcut" = 0 ] && ok "12ctx22 a pure re-cut on the same file still reuses the reviewed delta (fleet-6mvlg stands)" || bad "12ctx22 the tree identity refused a pure re-cut, undoing fleet-6mvlg" "rc=$rc_rcut out=$out_rcut"
eq "$(jq -r '.review.delta_identical' <<<"$(run --print-json tk-1 fleet/twice)")" "true" "12ctx23 ...and the JSON says the delta is identical"

echo "13. prose-shadow fallback and conflicting SHA detection (fleet-0hs7)"

# 13a-13b: Later handoff prose comment opening with VERDICT: rev-8 ... does NOT shadow earlier real verdict
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash) on branch fleet/delta1 @ $d1_tip\nFindings: none"},
 {"author":"coord-lane","created_at":"2026-10-10T12:00:00Z",
  "text":"VERDICT: rev-8 (run 1234...) returned PASS-with-notes on tree $d1_tip with clean verification"}]
J
out_prose_shadow=$(run tk-1 fleet/delta1); rc_prose_shadow=$?
[ "$rc_prose_shadow" = 0 ] && ok "13a later prose opening with VERDICT does NOT shadow earlier real verdict" || bad "13a expected exit 0 when later comment is prose" "rc=$rc_prose_shadow out=$out_prose_shadow"
has "$out_prose_shadow" "PASS (verdict: PASS) for commit $d1_tip" "13b landing message retains earlier real PASS verdict"

# 13c: Prose comment without a SHA falls back cleanly to earlier verdict
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: OK (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash) on branch fleet/delta1 @ $d1_tip\nFindings: none"},
 {"author":"coord-lane","created_at":"2026-10-10T12:00:00Z",
  "text":"VERDICT: coordinator confirmed reviewer findings addressed"}]
J
out_prose_nosha=$(run tk-1 fleet/delta1); rc_prose_nosha=$?
[ "$rc_prose_nosha" = 0 ] && ok "13c prose without SHA falls back to earlier real verdict" || bad "13c expected exit 0 on prose without SHA" "rc=$rc_prose_nosha out=$out_prose_nosha"
has "$out_prose_nosha" "PASS (verdict: OK) for commit $d1_tip" "13d landing message retains earlier real OK verdict"

# 13e: Prose referencing a CONFLICTING SHA refuses as AMBIGUOUS without clearing
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: PASS on branch fleet/delta1 @ $d1_rev\nFindings: none"},
 {"author":"coord-lane","created_at":"2026-10-10T12:00:00Z",
  "text":"VERDICT: rev-9 examined commit @$d1_tip and found issues"}]
J
out_sha_conflict=$(run tk-1 fleet/delta1); rc_sha_conflict=$?
[ "$rc_sha_conflict" = 1 ] && ok "13e conflicting SHA between prose and verdict refuses as AMBIGUOUS" || bad "13e expected exit 1 on conflicting SHA" "rc=$rc_sha_conflict out=$out_sha_conflict"
has "$out_sha_conflict" "REFUSING: review verdict" "13f refusal error indicates ambiguous verdict on conflicting SHA"

# 13g: Only unparseable prose comments refuses as AMBIGUOUS
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"coord-lane","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: rev-8 ... returned PASS-with-notes on tree $d1_tip"}]
J
out_only_prose=$(run tk-1 fleet/delta1); rc_only_prose=$?
[ "$rc_only_prose" = 1 ] && ok "13g only unparseable prose refuses as AMBIGUOUS" || bad "13g expected exit 1 when no candidate parses" "rc=$rc_only_prose out=$out_only_prose"
has "$out_only_prose" "REFUSING: review verdict 'rev-8 ... returned PASS-with-notes on tree $d1_tip' is ambiguous" "13h refusal error names raw prose"

# 13i-13j: Multiple newer prose comments with an intermediate conflicting SHA refuses as AMBIGUOUS (fleet-k1lm)
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: PASS @$d1_tip\nFindings: none"},
 {"author":"coord-lane","created_at":"2026-10-10T12:00:00Z",
  "text":"VERDICT: rev-4 assessed commit @$d1_rev and raised questions"},
 {"author":"coord-lane","created_at":"2026-10-10T13:00:00Z",
  "text":"VERDICT: rev-5 assessed commit @$d1_tip and approved"}]
J
out_multi_prose=$(run tk-1 fleet/delta1); rc_multi_prose=$?
[ "$rc_multi_prose" = 1 ] && ok "13i intermediate conflicting SHA in newer prose refuses as AMBIGUOUS" || bad "13i expected exit 1 on intermediate conflicting SHA" "rc=$rc_multi_prose out=$out_multi_prose"
has "$out_multi_prose" "REFUSING: review verdict" "13j refusal error indicates ambiguous verdict on intermediate conflicting SHA"

echo "14. fleet-fudl: one verdict vocabulary (HOLDS/APPROVE), and an unparseable verdict never changes queue state"
# Why this section exists: three components each decided what a verdict looked like (review-cadence.sh knew
# PASS|OK|HOLDS, this helper knew PASS|OK|FAIL|BLOCK, reviewer lanes were told to write APPROVE). A positive
# verdict from a real review therefore read as "no review" - and this helper's response to that was to strip
# the bead's merge-queue label, i.e. a regex miss was recorded as a human decision. Both halves are fixed here:
# the vocabulary lives once (bin/fleet-verdict-words.sh, shared with review-cadence.sh) and an unreadable
# verdict refuses to land while leaving the queue exactly as it found it.

# 14a-14e: HOLDS - the tmux fleet's positive verdict word - clears a landing
rm -f "$FIX/bd-updates.log" "$FIX/bd-comments-added.log"
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: HOLDS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"}]
J
out_holds=$(run tk-1 fleet/delta1); rc_holds=$?
[ "$rc_holds" = 0 ] && ok "14a VERDICT: HOLDS clears a landing" || bad "14a expected exit 0 on HOLDS" "rc=$rc_holds out=$out_holds"
has "$out_holds" "PASS (verdict: HOLDS) for commit $d1_tip" "14b landing message carries the HOLDS verdict and its pin"
j_holds=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.verdict' <<<"$j_holds")" "HOLDS" "14c JSON carries the HOLDS token"
eq "$(jq -r '.review.state' <<<"$j_holds")" "CURRENT" "14d HOLDS verdict is CURRENT"
eq "$(jq -r '.review.cleared' <<<"$j_holds")" "true" "14e HOLDS clears the landing"

# 14f-14i: APPROVE / APPROVED - what a reviewer in another fleet wrote - clears a landing
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: APPROVE (reviewer openai-codex/gpt-6-sol vs implementer deepseek/deepseek-flash) on tip $d1_tip"}]
J
out_appr=$(run tk-1 fleet/delta1); rc_appr=$?
[ "$rc_appr" = 0 ] && ok "14f VERDICT: APPROVE clears a landing" || bad "14f expected exit 0 on APPROVE" "rc=$rc_appr out=$out_appr"
eq "$(jq -r '.review.verdict' <<<"$(run --print-json tk-1 fleet/delta1)")" "APPROVE" "14g JSON carries APPROVE"
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: APPROVED (reviewer openai-codex/gpt-6-sol vs implementer deepseek/deepseek-flash) on branch fleet/delta1 @ $d1_tip"}]
J
out_apprd=$(run tk-1 fleet/delta1); rc_apprd=$?
[ "$rc_apprd" = 0 ] && ok "14h VERDICT: APPROVED clears a landing" || bad "14h expected exit 0 on APPROVED" "rc=$rc_apprd out=$out_apprd"
eq "$(jq -r '.review.verdict' <<<"$(run --print-json tk-1 fleet/delta1)")" "APPROVE" "14i APPROVED normalizes to the canonical APPROVE token"

# 14j: a labelled verdict line - 'Review verdict: VERDICT: PASS' - is the same record (fleet-fudl fault (d))
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-10T11:00:00Z",
  "text":"Review verdict: VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"}]
J
out_lab=$(run tk-1 fleet/delta1); rc_lab=$?
[ "$rc_lab" = 0 ] && ok "14j 'Review verdict: VERDICT: PASS' clears a landing" || bad "14j expected exit 0 on a labelled verdict line" "rc=$rc_lab out=$out_lab"
has "$out_lab" "PASS (verdict: PASS) for commit $d1_tip" "14k ...and its pin is read from the Delta line"

# 14l-14p: an unparseable verdict token refuses, names what it could not read, and changes NOTHING
rm -f "$FIX/bd-updates.log" "$FIX/bd-comments-added.log"
cat > "$B" <<J
[{"author":"proj-rev-1","created_at":"2026-10-10T11:00:00Z",
  "text":"VERDICT: MAYBE\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"}]
J
out_unp=$(run tk-1 fleet/delta1); rc_unp=$?
[ "$rc_unp" = 1 ] && ok "14l an unrecognized verdict token does not land" || bad "14l expected exit 1 on an unrecognized token" "rc=$rc_unp out=$out_unp"
has "$out_unp" "is ambiguous" "14m the refusal says the verdict could not be parsed"
has "$out_unp" "HOLDS" "14n ...and the refusal names the accepted vocabulary"
hasnt "$(cat "$FIX/bd-updates.log" 2>/dev/null)" "--remove-label merge-queue" "14o unrecognized token does NOT strip the merge-queue label"
hasnt "$(cat "$FIX/bd-comments-added.log" 2>/dev/null)" "clearance rejected" "14p unrecognized token posts no rejection comment"

# 14q-14u: NO verdict line at all refuses, and likewise changes nothing
rm -f "$FIX/bd-updates.log" "$FIX/bd-comments-added.log"
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."}]
J
out_none2=$(run tk-1 fleet/delta1); rc_none2=$?
[ "$rc_none2" = 1 ] && ok "14q no verdict line at all refuses to land" || bad "14q expected exit 1 with no verdict" "rc=$rc_none2 out=$out_none2"
has "$out_none2" "no review verdict found on bead tk-1" "14r the refusal names what is missing"
hasnt "$(cat "$FIX/bd-updates.log" 2>/dev/null)" "--remove-label merge-queue" "14s no verdict does NOT strip the merge-queue label"
hasnt "$(cat "$FIX/bd-comments-added.log" 2>/dev/null)" "clearance rejected" "14t no verdict posts no rejection comment"
has "$out_none2" "label left as it was" "14u ...and it says the queue state was not touched"

# 14v-14y: a documented multi-line WHAT: is not a missing block
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-10T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: first line of the change.\nWHAT: second line of the change.\nWHY: why.\nEFFECT: effect."}]
J
out_ml=$(run --allow-stale tk-1 fleet/thing)
has   "$out_ml" "first line of the change."  "14v a multi-line WHAT is used"
has   "$out_ml" "second line of the change." "14w ...including its second line"
hasnt "$out_ml" "NO LAND-SUMMARY BLOCK"      "14x a multi-line WHAT does not trigger the false 'no block' caveat"
hasnt "$out_ml" "second-best"                 "14y ...nor the caveat that calls the used block second-best"

# 14z-14z2: the GATE section is never a git diffstat (fleet-fudl fault (c))
cp "$ROOT/fix/gate.json" "$ROOT/fix/gate.saved"
printf '{"state":"NONE"}' > "$ROOT/fix/gate.json"
out_gate=$(run --allow-stale tk-1 fleet/thing)
gate_line=$(sed -n '/^GATE$/{n;p;}' <<<"$out_gate")
has   "$gate_line" "NOT a pass" "14z GATE says NOT a pass when no verdict is cached for the tree"
hasnt "$gate_line" "|"          "14z2 the line under GATE carries no diffstat table"
cp "$ROOT/fix/gate.saved" "$ROOT/fix/gate.json"

# 14z3-14z6 (fleet-1n2q3): a KEPT non-verdict record is not a gate for the tree being landed either. The old
# KILLED path DELETED the record, so a merger saw "no cached verdict"; now the record survives as INTERRUPTED
# and a reader that quotes any state it finds would carry 'INTERRUPTED (full gate)' into a landing message.
# THE SHAPE DECIDES WHETHER THIS TESTS ANYTHING, AND THE OBVIOUS SHAPE TESTS NOTHING. read_gate() is reached
# only when the landing target tree is known, which needs the branch to be an ancestor of HEAD - and
# `run --allow-stale tk-1 fleet/thing` (the shape 14z above uses) is NOT that: the tool prefers
# origin/$BRANCH (fleet-agl1), section 11z points origin/fleet/thing at an unmerged tip, so target_tree is
# empty and the GATE line is the "merge tree pending" text whatever the record says. Measured here: written
# that way, 14z4/14z5 passed while the reader never quoted anything at all - a vacuous test of exactly the kind
# this suite exists to catch, and 14z3 is the POSITIVE CONTROL that catches it (the same fixture with
# state=PASS IS quoted). A PRIVATE branch at main is used rather than repointing fleet/thing, so this block
# does not touch a ref another section owns.
repo_int="$ROOT/repo"
tree_int=$(git -C "$repo_int" rev-parse 'HEAD^{tree}' 2>/dev/null || echo "")
git -C "$repo_int" branch -f fleet/zn-int-14z main
printf '{"state":"PASS","kind":"full","tree":"%s","sha":"abc1234","lane":"test-merger","at":"2026-10-09T20:20:00Z","secs":1211,"log":"/tmp/x.log"}\n' "$tree_int" > "$ROOT/fix/gate.json"
out_tree_pass=$(run --allow-stale tk-1 fleet/zn-int-14z)
gate_line_ctrl=$(sed -n '/^GATE$/{n;p;}' <<<"$out_tree_pass")
has   "$gate_line_ctrl" "PASS (full gate)" "14z3 control: a PASS record for the tree being landed IS quoted (so 14z4/14z5 are not vacuous)"
printf '{"state":"INTERRUPTED","kind":"full","tree":"%s","sha":"abc1234","lane":"test-merger","at":"2026-10-14T23:00:00Z","secs":30,"log":"/tmp/x.log","interrupted_from":"KILLED","signal":"TERM","interrupted_by":"sigterm","interrupted_at":"2026-10-14T23:00:30Z","rc":143}\n' "$tree_int" > "$ROOT/fix/gate.json"
out_int=$(run --allow-stale tk-1 fleet/zn-int-14z)
gate_line_int=$(sed -n '/^GATE$/{n;p;}' <<<"$out_int")
has   "$gate_line_int" "NOT a pass" "14z4 an INTERRUPTED record is not a gate: the line says NOT a pass"
hasnt "$gate_line_int" "INTERRUPTED" "14z5 ...and the interrupted record is not quoted as a gate"
hasnt "$gate_line_int" "PASS"        "14z6 ...and never as PASS"
git -C "$repo_int" branch -D fleet/zn-int-14z >/dev/null 2>&1
cp "$ROOT/fix/gate.saved" "$ROOT/fix/gate.json"

echo

# 25. reviewer independence (fleet-ry7m): a verdict authored by the branch author's lane cannot clear
# without naming an independent reviewer, and cannot MASK another actor's verdict. Reconstruction of the
# measured fleet-1n0z shape: a reviewer-lane FAIL pinned to the tip, then a NEWER bare self-PASS by the
# branch author pinned to the same tip - the old parser took the newest and cleared.
git checkout -q main
git checkout -q -b fleet/thing2
echo b > b.txt && git add b.txt && git -c user.email=t@t -c user.name=t commit -q -m "feat: another thing"
t2=$(git rev-parse --short HEAD)
git checkout -q main
cat > "$ROOT/fix/show.json" <<'J'
[{"id":"tk-2","title":"Add the other thing","description":"Missing too.","status":"open","priority":2,"labels":[]}]
J
HANDOFF='{"author":"test-vm-imp-x","created_at":"2026-10-09T10:00:00Z","text":"done\nLAND-SUMMARY\nWHAT: the other thing\nWHY: it was missing\nEFFECT: users notice"}'
REVTXT_FAIL="VERDICT: FAIL\nDelta: tk-2 main..$t2 branch fleet/thing2\nFindings: tk-3 P1"
REVTXT_SELFPASS="VERDICT: PASS\nDelta: tk-2 main..$t2 branch fleet/thing2\nlooks good to me"

cat > "$B" <<J
[$HANDOFF,
 {"author":"test-vm-rev-x","created_at":"2026-10-09T11:00:00Z","text":"$REVTXT_FAIL"},
 {"author":"test-vm-imp-x","created_at":"2026-10-09T12:00:00Z","text":"$REVTXT_SELFPASS"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.cleared' <<<"$j")" "false" "25a newer author-lane self-PASS cannot clear over a reviewer FAIL"
eq "$(jq -r '.review.verdict' <<<"$j")" "FAIL" "25b the reviewer-lane verdict is operative, not masked"
eq "$(jq -r '.review.independence' <<<"$j")" "other-lane" "25c operative verdict classified independent by actor"
eq "$(jq -r '.review.author_lane_verdicts_ignored' <<<"$j")" "1" "25d the ignored author-lane verdict is counted"
out=$(run tk-2 fleet/thing2)
has "$out" "review verdict was FAIL" "25e the once-masked reviewer FAIL now refuses the landing"

# 26. the standard transcribed-subagent shape still clears when it names a cross-family reviewer
cat > "$B" <<J
[$HANDOFF,
 {"author":"test-vm-imp-x","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS (round-2 review, antigravity/gemini-3.8-flash, cross-family vs implementer zai/glm-5.3)\nDelta: tk-2 main..$t2 branch fleet/thing2"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.cleared' <<<"$j")" "true" "26a transcribed cross-family verdict clears (fleet-15b5 stands)"
eq "$(jq -r '.review.independence' <<<"$j")" "cross-family" "26b independence is cross-family"
eq "$(jq -r '.review.reviewer_model' <<<"$j")" "antigravity/gemini-3.8-flash" "26c reviewer model surfaced"
eq "$(jq -r '.review.author_model' <<<"$j")" "zai/glm-5.3" "26d author model read from the comment cue"
has "$(run tk-2 fleet/thing2)" "independence: cross-family" "26e landing line shows the independence"

# fleet-4fru9: 27a used to assert that another actor's nameless PASS clears (fleet-15b5);
# mandatory family provenance now refuses that verdict without changing the review's pin.
cat > "$B" <<J
[$HANDOFF,
 {"author":"test-vm-rev-x","created_at":"2026-10-09T11:00:00Z","text":"$REVTXT_FAIL"}]
J
j=$(run --print-json tk-2 fleet/thing2)
sed -i "s/VERDICT: FAIL/VERDICT: PASS/" "$B" 2>/dev/null
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.cleared' <<<"$j")" "false" "27a other-actor PASS without models cannot clear"
eq "$(jq -r '.review.independence' <<<"$j")" "unprovenanced" "27b nameless other-actor verdict is unprovenanced"
out_nameless=$(run tk-2 fleet/thing2); rc_nameless=$?
[ "$rc_nameless" = 1 ] && ok "27d nameless other-actor PASS refuses the actual landing" || bad "27d nameless PASS must refuse" "rc=$rc_nameless out=$out_nameless"
has "$out_nameless" "provenance is MANDATORY: write VERDICT: PASS (reviewer <model> vs implementer <model>)" "27c refusal names mandatory provenance and exact form"

# 28. a same-family transcribed verdict is refused, with the reason named
cat > "$B" <<J
[$HANDOFF,
 {"author":"test-vm-imp-x","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS (review, zai/glm-5.3-flash, vs implementer zai/glm-5.3)\nDelta: tk-2 main..$t2 branch fleet/thing2"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.cleared' <<<"$j")" "false" "28a same-family transcribed verdict cannot clear"
eq "$(jq -r '.review.independence' <<<"$j")" "same-family" "28b classified same-family"
has "$(run tk-2 fleet/thing2)" "fleet-ry7m" "28c refusal names the rule and the bead"

# 29. a bare self-verdict with no reviewer model named cannot clear (the fleet-1n0z shape, alone on a bead)
cat > "$B" <<J
[$HANDOFF,
 {"author":"test-vm-imp-x","created_at":"2026-10-09T11:00:00Z","text":"$REVTXT_SELFPASS"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.cleared' <<<"$j")" "false" "29a bare author-lane PASS cannot clear"
eq "$(jq -r '.review.independence' <<<"$j")" "self-certified" "29b classified self-certified"
out_self=$(run tk-2 fleet/thing2); rc_self=$?
[ "$rc_self" = 1 ] && ok "29d self-certified verdict refuses the actual landing" || bad "29d self-certified verdict must refuse" "rc=$rc_self out=$out_self"
has "$out_self" "self-certified" "29c refusal says self-certified and what to add"

# 30. reviewer named but author model not determinable: REFUSES. Absence of provenance is a failure,
# not an absence of failure (coord amendment, fleet-ry7m). The shapes that still clear without an
# author model are the other-actor ones - the coord relay, 12t/12z11.
cat > "$B" <<J
[$HANDOFF,
 {"author":"test-vm-imp-x","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS (reviewer deepseek/deepseek-flash)\nDelta: tk-2 main..$t2 branch fleet/thing2"}]
J
rm -f "$HOME/.fleet/lanes/imp-x.model"
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.cleared' <<<"$j")" "false" "30a incomplete provenance cannot clear (was: unknown-clears)"
eq "$(jq -r '.review.independence' <<<"$j")" "incomplete-provenance" "30b classified incomplete-provenance, not unknown"
has "$(run tk-2 fleet/thing2)" "name the implementer" "30c refusal says exactly what to add"

# 30d/30e: a DIFFERENT actor whose named reviewer is the author's own family also refuses - cross-family
# is the fleet's rule for every review, not only same-lane transcriptions
cat > "$B" <<J
[$HANDOFF,
 {"author":"test-vm-rev-x","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS (reviewer zai/glm-5.3, implementer zai/glm-5.3)\nDelta: tk-2 main..$t2 branch fleet/thing2"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.cleared' <<<"$j")" "false" "30d other-lane with same-family models cannot clear"
eq "$(jq -r '.review.independence' <<<"$j")" "same-family" "30e classified same-family despite the different actor"

# 31. the author model also comes from the lane record when the comment does not name it
mkdir -p "$HOME/.fleet/lanes"
printf 'zai/glm-5.3\n' > "$HOME/.fleet/lanes/imp-x.model"
cat > "$B" <<J
[$HANDOFF,
 {"author":"test-vm-imp-x","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS (reviewer deepseek/deepseek-flash)\nDelta: tk-2 main..$t2 branch fleet/thing2"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.independence' <<<"$j")" "cross-family" "31a lane record supplies the author model (cross)"
printf 'deepseek/deepseek-flash\n' > "$HOME/.fleet/lanes/imp-x.model"
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.independence' <<<"$j")" "same-family" "31b lane record supplies the author model (same -> blocked)"
eq "$(jq -r '.review.cleared' <<<"$j")" "false" "31c and the same-family case refuses to clear"
rm -f "$HOME/.fleet/lanes/imp-x.model"

# fleet-4fru9: 32a used to classify a nameless positive with no branch author as unknown;
# the unresolved source and absent model pair now produce an unprovenanced refusal.
cat > "$B" <<J
[{"author":"test-vm-imp-x","created_at":"2026-10-09T11:00:00Z","text":"$REVTXT_SELFPASS"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.independence' <<<"$j")" "unprovenanced" "32a without source or models provenance is mandatory"
eq "$(jq -r '.review.cleared' <<<"$j")" "false" "32c nameless verdict with unresolved source cannot clear"
eq "$(jq -r '.review.author_lane_verdicts_ignored' <<<"$j")" "0" "32b and nothing is demoted"

# fleet-4fru9: a missing source lane does not invalidate a family comparison that WAS made.
cat > "$B" <<J
[{"author":"test-vm-rev-x","created_at":"2026-10-09T11:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-2 main..$t2 branch fleet/thing2"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.independence' <<<"$j")" "cross-family" "32d unknown source with a named cross-family pair is classified cross-family"
eq "$(jq -r '.review.cleared' <<<"$j")" "true" "32e unknown source with a named cross-family pair clears"
out_unknown_cross=$(run tk-2 fleet/thing2); rc_unknown_cross=$?
[ "$rc_unknown_cross" = 0 ] && ok "32h named cross-family pair permits actual landing with unknown source" || bad "32h known family comparison must clear" "rc=$rc_unknown_cross out=$out_unknown_cross"
cat > "$B" <<J
[{"author":"test-vm-rev-x","created_at":"2026-10-09T11:00:00Z",
  "text":"VERDICT: PASS (reviewer deepseek/deepseek-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-2 main..$t2 branch fleet/thing2"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.independence' <<<"$j")" "same-family" "32f unknown source with a named same-family pair is classified same-family"
eq "$(jq -r '.review.cleared' <<<"$j")" "false" "32g unknown source with a named same-family pair refuses"
out_unknown_same=$(run tk-2 fleet/thing2); rc_unknown_same=$?
[ "$rc_unknown_same" = 1 ] && ok "32i named same-family pair refuses actual landing with unknown source" || bad "32i same-family must refuse" "rc=$rc_unknown_same out=$out_unknown_same"

# 33. a model named in comment PROSE cannot shadow the verdict line's own provenance (rev round-1 P1):
# the verdict line is scanned FIRST and is authoritative; body prose only fills what it leaves empty
cat > "$B" <<J
[$HANDOFF,
 {"author":"test-vm-imp-x","created_at":"2026-10-09T11:00:00Z","text":"Tested against the openai-codex/gpt-6-sol baseline first, then re-ran locally.\nVERDICT: PASS (round-2 review, antigravity/gemini-3.8-flash, cross-family vs implementer zai/glm-5.3)\nDelta: tk-2 main..$t2 branch fleet/thing2"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.reviewer_model' <<<"$j")" "antigravity/gemini-3.8-flash" "33a verdict-line reviewer wins over prose models"
eq "$(jq -r '.review.independence' <<<"$j")" "cross-family" "33b prose baseline model cannot flip the family verdict"
eq "$(jq -r '.review.cleared' <<<"$j")" "true" "33c and the genuine cross-family review still clears"
cat > "$B" <<J
[$HANDOFF,
 {"author":"test-vm-imp-x","created_at":"2026-10-09T11:00:00Z","text":"Compared to deepseek/deepseek-flash earlier.\nVERDICT: PASS (reviewer zai/glm-5.3, implementer zai/glm-5.3)\nDelta: tk-2 main..$t2 branch fleet/thing2"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.cleared' <<<"$j")" "false" "33d prose outside-family model cannot launder a same-family verdict"

# 34. sentence punctuation is not part of a model id (rev round-1 P2)
cat > "$B" <<J
[$HANDOFF,
 {"author":"test-vm-imp-x","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer zai/glm-5.3.)\nDelta: tk-2 main..$t2 branch fleet/thing2"}]
J
j=$(run --print-json tk-2 fleet/thing2)
eq "$(jq -r '.review.author_model' <<<"$j")" "zai/glm-5.3" "34a trailing period stripped from the author model"
eq "$(jq -r '.review.independence' <<<"$j")" "cross-family" "34b family compare unaffected by the stripped punctuation"

echo "35. fleet-260l: clearance is decided by PIN QUALITY, not by which verdict was posted last"
# THE DEFECT THIS SECTION PINS: the tool walked the candidates newest-first and took the first that parsed
# into a verdict, whatever it was pinned to. So a verdict pinned to an OLD sha, posted AFTER a good one,
# REVOKED the good one - and because the walk never compared pins, the same two comments in the other order
# gave the opposite answer. A verdict naming a SIBLING branch was equally operative here, which is the real
# sequence that produced this bead: one bead, two branches, and the sibling's verdict turned this branch's
# genuine clearance into DIVERGED. Neither failure is visible in the output, which is why it needs a test.

# 35a-35d: a stale verdict posted AFTER a tip-pinned one must not revoke it
rm -f "$FIX/bd-updates.log" "$FIX/bd-comments-added.log"
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-12T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-12T11:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"},
 {"author":"proj-rev-1","created_at":"2026-10-12T12:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..$d1_rev branch fleet/delta1\nFindings: none"}]
J
out=$(run tk-1 fleet/delta1); rc=$(echo "$out" >/dev/null; echo $?)
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok "35a a NEWER stale-pin verdict does not revoke the tip-pinned one" || bad "35a expected exit 0" "rc=$rc out=$out"
has "$out" "PASS (verdict: PASS) for commit $d1_tip" "35b the tip-pinned verdict is the one used"
has "$out" "newer verdict comment(s) on this bead were NOT used" "35c and the newer candidate is REPORTED, not silently ignored"
has "$out" "pinned to an older commit and was NOT used" "35d ...with the reason it was not used"

# 35e-35f: the SAME two comments in the OTHER order must give the same answer (the acceptance criterion)
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-12T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-12T11:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..$d1_rev branch fleet/delta1\nFindings: none"},
 {"author":"proj-rev-1","created_at":"2026-10-12T12:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"}]
J
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok "35e reversed order clears too (order-independence is the point)" || bad "35e expected exit 0" "rc=$rc out=$out"
has "$out" "PASS (verdict: PASS) for commit $d1_tip" "35f ...and still uses the tip-pinned verdict"

# 35g/35h are deliberately NOT here: "a stale-only pin refuses as STALE" is already pinned by 11e/11i,
# through this same changed code path, and they use the pair that actually differs - fleet/thing's older tip
# versus its later commit, whose deltas are NOT identical. A stale pin made from a PURE-REBASE pair (d1_rev vs
# d1_tip) correctly clears instead, because the delta-identity fallback (fleet-15b5) recognises it: that is
# intended behaviour, and writing the assertion against that pair is how a test ends up asserting the bug.

# 35i-35k: A SIBLING BRANCH'S VERDICT MUST NOT REVOKE THIS BRANCH'S CLEARANCE (the ya8d sequence)
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-12T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-12T11:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"},
 {"author":"proj-rev-2","created_at":"2026-10-12T12:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..deadbee branch fleet/sibling-thing\nFindings: none"}]
J
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok "35i a NEWER sibling-branch verdict does not revoke this branch's clearance" || bad "35i expected exit 0" "rc=$rc out=$out"
has "$out" "PASS (verdict: PASS) for commit $d1_tip" "35j this branch's own verdict is the one used"
has "$out" "names branch fleet/sibling-thing (not origin/fleet/delta1)" "35k and the sibling verdict is named, with its branch"

# 35l-35n: ONLY a sibling verdict -> refuse, name the branch, and change NO state
rm -f "$FIX/bd-updates.log" "$FIX/bd-comments-added.log"
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-12T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-2","created_at":"2026-10-12T12:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..deadbee branch fleet/sibling-thing\nFindings: none"}]
J
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "35l a sibling-only verdict refuses" || bad "35l expected exit 1" "rc=$rc out=$out"
# The refusal exits BEFORE the review section is printed, so the STATE is asserted where a reader actually
# reads it - the JSON that coord was reading when this defect was found - and the refusal line is asserted for
# the branch, which is what the operator needs from it.
eq "$(jq -r '.review.state' <<<"$(run --print-json tk-1 fleet/delta1)")" "OTHER-BRANCH" "35m JSON names the OTHER-BRANCH state"
has "$out" "fleet/sibling-thing" "35n ...and says which branch the verdict is about"
[ ! -f "$FIX/bd-updates.log" ] && ok "35o and it changes NO queue state (nothing here was ever this branch's)" || bad "35o must not strip labels" "$(cat "$FIX/bd-updates.log")"

# 35p-35r: two CONTRADICTORY verdicts on the SAME tip -> conservative FAIL, and said out loud
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-12T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-12T11:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"},
 {"author":"proj-rev-1","created_at":"2026-10-12T12:00:00Z",
  "text":"VERDICT: FAIL\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: one"}]
J
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "35p a newer PASS over an older FAIL on one tip is refused" || bad "35p expected exit 1" "rc=$rc out=$out"
j_dis=$(run --print-json tk-1 fleet/delta1)
has "$(jq -r '.review.disagreement' <<<"$j_dis")" "two verdicts on the SAME tip disagree" "35q ...and the disagreement is stated, not silently resolved"
has "$out" "FAIL" "35r ...and the conservative verdict is the one reported"

echo "36. fleet-vfsu3: a LATER PASS at the same pin supersedes an EARLIER FAIL at that pin"
# THE DEFECT THIS SECTION PINS: within the tip-pinned rank, flm_select correctly takes the NEWEST candidate -
# and then the disagreement rule overrode it with the NEGATIVE candidates whatever their time, because the rule
# was written for one direction only (a later PASS must not retire an earlier FAIL) and applied to both. So a
# reviewer revising its reading UP at the same sha, or a FAIL left saying that sha from an earlier round, made
# the branch unlandable: 'review verdict was FAIL for commit <tip>' with the operative verdict being a LATER PASS
# on the same commit. Measured on gendn 2026-10-14, where the only way to land was to brief a THIRD reviewer on
# the literal phrasing this parser accepts - i.e. the tool deciding and the review decoration.
# The rule is ORDER, not preference: the later of two verdicts at the same pin is operative and the disagreement
# is still stated. The conservative direction is deliberately unchanged and stays pinned by 35p-35r (a LATER
# FAIL at one tip still refuses), so this section and that one are the two halves of the same rule.
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-14T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-14T11:00:00Z",
  "text":"VERDICT: FAIL\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: one"},
 {"author":"proj-rev-2","created_at":"2026-10-14T12:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"}]
J
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok "36a a LATER PASS at the same pin is the operative verdict" || bad "36a expected exit 0" "rc=$rc out=$out"
hasnt "$out" "review verdict was FAIL for commit" "36b the superseded FAIL is not the reason given"
j_v=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_v")" "CURRENT" "36c JSON state is CURRENT (the pin is the tip)"
eq "$(jq -r '.review.cleared' <<<"$j_v")" "true" "36d JSON cleared is true"
has "$(jq -r '.review.disagreement' <<<"$j_v")" "two verdicts on the SAME tip disagree" "36e the disagreement is still REPORTED, not silently resolved"
has "$(jq -r '.review.disagreement' <<<"$j_v")" "the LATER candidate (#2)" "36f ...and the report says which candidate won and why"
# The SAME two comments in the OTHER order must refuse, which is 35p-35r re-asserted here as the control that
# this fix did not simply prefer positives: the discriminator is order, so the pair must differ.
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-14T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-14T11:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"},
 {"author":"proj-rev-1","created_at":"2026-10-14T12:00:00Z",
  "text":"VERDICT: FAIL\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: one"}]
J
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "36g CONTROL: the same pair reversed (a LATER FAIL) still refuses" || bad "36g expected exit 1" "rc=$rc out=$out"
has "$out" "review verdict was FAIL for commit" "36h ...with the later FAIL as the reason"

echo "37. fleet-xw3na: an unreadable verdict line at the pin is NOT a decision"
# THE FINDING (P3 on 79b9cd6, delta-introduced by the note rewrite in 36): the disagreement scan re-derived each
# candidate's polarity with fleet_verdict_token_of but did NOT apply flm_select's conflicting-token rejection - a
# verdict line holding BOTH a positive and a negative word is emptied by flm_select and never selectable - so the
# note could name a comment the selector had REFUSED as "the operative one" while the operative verdict was a
# different comment, and could print one index as both candidates.
# THEN THE RULE MOVED, ON PURPOSE, and the reason is here rather than in a silently edited expectation. While
# checking his own "message-only" claim the author found that fixing ONLY the message moved a DECISION: with
# '#1 FAIL, #2 PASS, #3 FAIL (was PASS)' at one pin the old tool refused (its override had reached for the
# unreadable line as if it were a negative verdict) while the message-only fix CLEARED. Coord ruled FAIL CLOSED:
# a NEWER verdict-shaped line at this pin that the selector cannot read may not be passed over. That is this
# tool's existing rule - UNPARSEABLE IS NOT A DECISION (fleet-fudl), and k1lm already turns a newer unparseable
# verdict into AMBIGUOUS - applied consistently, and the asymmetry decides it: an unwanted PASS is irreversible
# and a named refusal is recoverable.
# ROWS THAT MOVED, AND WHY, EXPLICITLY: 37f/37g used to assert that a newer unreadable line did NOT prevent
# clearance - a clean PASS followed only by 'FAIL (was PASS)' cleared in BOTH the old tool and the message-only
# fix. UNDER THE RULE THAT AN UNREADABLE VERDICT IS NOT A DECISION IT NOW REFUSES. An unreadable line OLDER
# than the verdict the tool read still only gets a note (37n/37o), because the readable verdict supersedes it.
# 37a-37e: a clean FAIL, then a NEWER unreadable line -> refuse, naming the comment and the verdict that was read.
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-14T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-14T11:00:00Z",
  "text":"VERDICT: FAIL\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: one"},
 {"author":"proj-rev-1","created_at":"2026-10-14T12:00:00Z",
  "text":"VERDICT: PASS (was FAIL)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"}]
J
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "37a a newer unreadable verdict line at the pin still refuses" || bad "37a expected exit 1" "rc=$rc out=$out"
# The operative verdict here is a clean FAIL, and the fail-closed rule is about CLEARANCE, so the FAIL path is what
# refuses (it also de-queues, which AMBIGUOUS deliberately does not do). The unreadable newer comment is therefore
# named in the JSON note rather than in the refusal line - asserted where a reader actually finds it.
j_h=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_h")" "CURRENT" "37b the state stays CURRENT: the FAIL refuses on its own"
eq "$(jq -r '.review.cleared' <<<"$j_h")" "false" "37c ...and it is not cleared"
has "$(jq -r '.review.disagreement' <<<"$j_h")" "a NEWER verdict comment on the SAME tip (#2" "37d ...while the note says a newer line could not be read"
has "$(jq -r '.review.disagreement' <<<"$j_h")" "the operative verdict is #1 FAIL" "37e ...and names the verdict the refusal rests on"
hasnt "$out" "the LATER candidate" "37e2 and nothing claims a later candidate that was never selectable"

# 37f-37i: THE CONTRACT CHANGE. A clean PASS followed only by a NEWER unreadable line used to clear; it refuses.
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-14T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-14T11:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"},
 {"author":"proj-rev-1","created_at":"2026-10-14T12:00:00Z",
  "text":"VERDICT: FAIL (was PASS)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: one"}]
J
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "37f CHANGED CONTRACT: a clean PASS before a newer unreadable line now REFUSES" || bad "37f expected exit 1 (the rule is fail-closed on a newer unreadable verdict line)" "rc=$rc out=$out"
j_i=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_i")" "AMBIGUOUS" "37g ...as AMBIGUOUS, not as a clearance"
has "$out" "comment #2 by proj-rev-1" "37h the refusal names the comment that stopped it"
has "$(jq -r '.review.disagreement' <<<"$j_i")" "The verdict this tool did read is #1 PASS" "37i ...and says which verdict it did read, without printing one index twice"

# 37j-37m: THE SHAPE THAT REFUTED THE MESSAGE-ONLY CLAIM (#1 FAIL, #2 PASS, #3 unreadable). It refused before the
# fix, cleared under the message-only fix, and now refuses again - with a message that says why. 36a-36d is its
# control: the SAME two readable verdicts without the unreadable third still clear.
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-14T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-14T11:00:00Z",
  "text":"VERDICT: FAIL\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: one"},
 {"author":"proj-rev-1","created_at":"2026-10-14T12:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"},
 {"author":"proj-rev-2","created_at":"2026-10-14T13:00:00Z",
  "text":"VERDICT: FAIL (was PASS)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: two"}]
J
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "37j the refuting shape refuses again (no landing over a comment reading FAIL)" || bad "37j expected exit 1" "rc=$rc out=$out"
has "$out" "comment #3 by proj-rev-2" "37k ...naming the NEWEST, unreadable comment"
j_j=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_j")" "AMBIGUOUS" "37l ...as AMBIGUOUS"
has "$(jq -r '.review.disagreement' <<<"$j_j")" "The verdict this tool did read is #2 PASS" "37m ...and the readable verdict is still reported"

# 37p-37r: THE OTHER KIND OF UNREADABLE LINE - one with NO readable verdict token at all ('PASS/FAIL', 'OK/FAIL',
# prose). flm_select cannot use it either, so it is the same defect in a different shape; without these rows (B)
# would only cover lines that carry both tokens.
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-14T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-14T11:00:00Z",
  "text":"VERDICT: PASS\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"},
 {"author":"proj-rev-1","created_at":"2026-10-14T12:00:00Z",
  "text":"VERDICT: PASS/FAIL\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: confused"}]
J
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "37p a newer verdict line with NO readable token refuses too" || bad "37p expected exit 1" "rc=$rc out=$out"
has "$(jq -r '.review.disagreement' <<<"$(run --print-json tk-1 fleet/delta1)")" "carries no readable verdict token" "37q ...naming that shape, not the both-token one"
eq "$(jq -r '.review.state' <<<"$(run --print-json tk-1 fleet/delta1)")" "AMBIGUOUS" "37r ...as AMBIGUOUS"

# 37n-37o: COUNTER-CONTROL for the direction of the rule: an unreadable line OLDER than the readable verdict is
# superseded, so it is a note and NOT a refusal. Without this, (B) could be "refuse whenever an unreadable line
# exists anywhere on the bead", which would strand beads whose history contains one bad comment.
cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-14T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-14T11:00:00Z",
  "text":"VERDICT: PASS/FAIL\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: confused"},
 {"author":"proj-rev-1","created_at":"2026-10-14T12:00:00Z",
  "text":"VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"}]
J
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok "37n an OLDER unreadable line does not block: the later readable verdict stands" || bad "37n expected exit 0" "rc=$rc out=$out"
has "$(jq -r '.review.disagreement' <<<"$(run --print-json tk-1 fleet/delta1)")" "an older verdict comment on the SAME tip is unreadable and was NOT used (#1" "37o ...and the note names it as not used"

echo "38. fleet-3g7jd: a reviewer's withdrawal REVOKES its pinned PASS; it is not a competing verdict"
# Prior sections switched the bead fixture to tk-2 with no queue labels; this
# section must exercise the REAL queued state rather than merely a refusal.
printf '%s\n' '[{"id":"tk-1","title":"Add the thing","description":"The thing was missing.","status":"open","priority":2,"labels":["merge-queue","cleared:abcdef1"]}]' > "$FIX/show.json"
withdraw_fixture() {
  jq -nc --arg tip "$d1_tip" '[
    {author:"proj-lane-1",created_at:"2026-10-14T10:00:00Z",text:"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
    {author:"proj-rev-1",created_at:"2026-10-14T11:00:00Z",text:("VERDICT: PASS-with-notes (reviewer openai-codex/gpt-6-sol vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base.."+$tip+" branch fleet/delta1\nFindings: none")}
  ]' > "$B"
}
append_review_comment() {
  local text
  printf -v text '%b' "$2"
  jq --arg who "$1" --arg text "$text" '. + [{author:$who,created_at:"2026-10-14T12:00:00Z",text:$text}]' "$B" > "$B.tmp" && mv "$B.tmp" "$B"
}
withdraw_fixture
append_review_comment proj-rev-1 'REVIEW HOLD / EARLIER PASS-with-notes WITHDRAWN pending explicit differential'
j_w=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_w")" "WITHDRAWN" "38a reviewer withdrawal has a revocation state"
eq "$(jq -r '.review.cleared' <<<"$j_w")" "false" "38b a stale cleared label cannot make it true"
has "$(jq -r '.review.disagreement' <<<"$j_w")" 'comment #2 by proj-rev-1' "38c the review hold names its reviewer and comment"
eq "$(jq -r '.review.withdrawal.comment_index' <<<"$j_w")" "2" "38c2 JSON pins the withdrawal comment"
has "$(jq -r '.review.withdrawal.line' <<<"$j_w")" 'REVIEW HOLD / EARLIER PASS-with-notes WITHDRAWN' "38c3 JSON carries the exact withdrawal line"
rm -f "$FIX/bd-updates.log" "$FIX/bd-comments-added.log"
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "38d a real landing message refuses the withdrawn PASS" || bad "38d expected exit 1" "rc=$rc out=$out"
has "$out" 'WITHDREW its PASS-with-notes' "38e refusal names revocation, not a competing FAIL"
has "$(cat "$FIX/bd-updates.log" 2>/dev/null)" '--remove-label merge-queue' "38f the stale merge queue is removed"
has "$(cat "$FIX/bd-updates.log" 2>/dev/null)" '--remove-label cleared:abcdef1' "38f2 the stale clearance label is removed"
has "$(cat "$FIX/bd-updates.log" 2>/dev/null)" '--add-label review-hold' "38f3 a withdrawal is a hold, not a competing FAIL"

withdraw_fixture
append_review_comment proj-rev-1 'VERDICT: DISPOSITION (no clearance; coordinator decides the next step)'
j_w=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_w")" "WITHDRAWN" "38g reviewer DISPOSITION with no clearance also revokes"
withdraw_fixture
append_review_comment proj-rev-1 "VERDICT: DISPOSITION (no clearance; coordinator decides)\nDelta: tk-1 base..$d1_tip branch fleet/delta1"
eq "$(jq -r '.review.state' <<<"$(run --print-json tk-1 fleet/delta1)")" "WITHDRAWN" "38g1 a pinned disposition is revocation too, not an unreadable competing verdict"
out=$(run --gate "$(git rev-parse main)" tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "38g2 the post-gate amend path cannot emit a message over withdrawal" || bad "38g2 expected exit 1" "rc=$rc out=$out"
out=$(run --allow-stale tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "38g3 the stale-preview override cannot bypass withdrawal" || bad "38g3 expected exit 1" "rc=$rc out=$out"

withdraw_fixture
append_review_comment proj-coord 'REVIEW HOLD / EARLIER PASS-with-notes WITHDRAWN pending explicit differential'
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok "38h a withdrawal by a DIFFERENT lane cannot revoke the reviewer's PASS" || bad "38h expected exit 0" "rc=$rc out=$out"
withdraw_fixture
append_review_comment proj-rev-2 "VERDICT: DISPOSITION (no clearance; coordinator decides)\nDelta: tk-1 base..$d1_tip branch fleet/delta1"
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok "38h1 a DIFFERENT reviewer lane's pinned disposition cannot revoke or mask the operative PASS" || bad "38h1 expected exit 0" "rc=$rc out=$out"
withdraw_fixture
append_review_comment proj-rev-1 "REVIEW HOLD / EARLIER PASS WITHDRAWN for tip: $d1_rev branch fleet/delta1"
rm -f "$FIX/bd-updates.log"
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "38h2 a same-reviewer retraction pinned to a DIFFERENT tip refuses" || bad "38h2 expected exit 1" "rc=$rc out=$out"
has "$out" "$d1_rev" "38h2a refusal names the mismatched pin"
has "$out" "$d1_tip" "38h2b refusal names the selected PASS tip"
eq "$(jq -r '.review.state' <<<"$(run --print-json tk-1 fleet/delta1)")" "AMBIGUOUS" "38h2c the mismatch is AMBIGUOUS, not WITHDRAWN"
[ ! -s "$FIX/bd-updates.log" ] && ok "38h2d ambiguity neither de-queues nor adds review-hold" || bad "38h2d state mutated" "$(tail -n 2 "$FIX/bd-updates.log")"
withdraw_fixture
append_review_comment proj-rev-1 'REVIEW HOLD / EARLIER PASS WITHDRAWN on fleet/sibling-thing'
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok "38h3 a withdrawal naming a FOREIGN branch does not revoke" || bad "38h3 expected exit 0" "rc=$rc out=$out"
withdraw_fixture
jq '.[1] as $pass | [.[0],{author:"proj-rev-1",created_at:"2026-10-14T10:30:00Z",text:"REVIEW HOLD / EARLIER PASS WITHDRAWN pending differential"},$pass]' "$B" > "$B.tmp" && mv "$B.tmp" "$B"
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok "38h4 an OLDER withdrawal cannot revoke a newer independent PASS" || bad "38h4 expected exit 0" "rc=$rc out=$out"

# Tip-first must still select the CURRENT tip when the same reviewer later
# posted a PASS for an older commit, then withdrew only that latest PASS.
withdraw_fixture
append_review_comment proj-rev-1 "VERDICT: PASS\nDelta: tk-1 base..$d1_rev branch fleet/delta1"
append_review_comment proj-rev-1 'REVIEW HOLD / EARLIER PASS WITHDRAWN pending differential'
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok "38i an UNPINNED hold after another same-reviewer verdict has an ambiguous target and refuses" || bad "38i expected exit 1" "rc=$rc out=$out"
j_stale=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_stale")/$(jq -r '.review.reviewed_sha' <<<"$j_stale")" "AMBIGUOUS/$d1_tip" "38j tip-first still SELECTS the current-tip PASS, but cannot land over the later ambiguous hold"

# A fresh independent verdict posted AFTER a hold clears; the hold does not
# ban the tip forever or outrank a newer, separately authored decision.
withdraw_fixture
append_review_comment proj-rev-1 'REVIEW HOLD / EARLIER PASS-with-notes WITHDRAWN pending differential'
append_review_comment proj-rev-2 "VERDICT: PASS (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok "38k a NEW independent PASS after the withdrawal clears" || bad "38k expected exit 0" "rc=$rc out=$out"

echo "39. fleet-8vjds: withdrawal and ordinary verdict use the SAME markdown grammar"
# Both halves of each row matter: accepting a bolded hold alone proves nothing
# if the ordinary PASS can no longer be parsed in that same format.
pass_forms=('VERDICT: PASS-with-notes' '**VERDICT:** PASS-with-notes' '_VERDICT:_ PASS-with-notes' '# VERDICT: PASS-with-notes')
withdraw_forms=('VERDICT: WITHDRAWN' '**VERDICT:** WITHDRAWN' '_VERDICT:_ WITHDRAWN' '# VERDICT: WITHDRAWN')
for i in "${!pass_forms[@]}"; do
  withdraw_fixture
  jq --arg form "${pass_forms[$i]}" '.[1].text |= sub("^VERDICT: PASS-with-notes"; $form)' "$B" > "$B.tmp" && mv "$B.tmp" "$B"
  j_fmt=$(run --print-json tk-1 fleet/delta1)
  eq "$(jq -r '.review.state' <<<"$j_fmt")/$(jq -r '.review.cleared' <<<"$j_fmt")" "CURRENT/true" "39${i}a ${pass_forms[$i]} remains an operative PASS"
  append_review_comment proj-rev-1 "${withdraw_forms[$i]}"
  j_fmt=$(run --print-json tk-1 fleet/delta1)
  eq "$(jq -r '.review.state' <<<"$j_fmt")/$(jq -r '.review.cleared' <<<"$j_fmt")" "WITHDRAWN/false" "39${i}b ${withdraw_forms[$i]} revokes that same-format PASS"
  out=$(run tk-1 fleet/delta1); rc=$?
  [ "$rc" = 1 ] && ok "39${i}c ${withdraw_forms[$i]} refuses the actual landing" || bad "39${i}c expected exit 1" "rc=$rc out=$out"
done
withdraw_fixture
append_review_comment proj-rev-1 "**VERDICT:** DISPOSITION (no clearance)\nDelta: tk-1 base..$d1_tip branch fleet/delta1"
j_fmt=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fmt")/$(jq -r '.review.cleared' <<<"$j_fmt")" "WITHDRAWN/false" "39w same reviewer’s PINNED bold disposition revokes the operative PASS"
withdraw_fixture
append_review_comment proj-rev-2 "**VERDICT:** DISPOSITION (no clearance)\nDelta: tk-1 base..$d1_tip branch fleet/delta1"
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok "39x another reviewer's PINNED bold disposition cannot mask the operative PASS" || bad "39x expected exit 0" "rc=$rc out=$out"

echo "40. fleet-1kexi: one retraction facet, three target outcomes, both entry points"
# These five measured human forms must have a recorded retraction outcome, not
# merely happen to trip the old unreadable-verdict fallback.
retraction_forms=(
  'REVIEW HOLD\nEARLIER PASS-with-notes WITHDRAWN pending explicit three-way differential'
  'VERDICT: WITHDRAW'
  'VERDICT: NO CLEARANCE'
  'VERDICT: DISPOSITION - no clearance'
  'I withdraw my earlier PASS'
)
for i in "${!retraction_forms[@]}"; do
  withdraw_fixture
  append_review_comment proj-rev-1 "${retraction_forms[$i]}"
  j_ret=$(run --print-json tk-1 fleet/delta1)
  eq "$(jq -r '.review.state' <<<"$j_ret")/$(jq -r '.review.cleared' <<<"$j_ret")" 'WITHDRAWN/false' "40${i}a human retraction form $i is first-class"
  eq "$(jq -r '.review.retractions[-1].outcome' <<<"$j_ret")" 'WITHDRAWN' "40${i}b form $i records target resolution"
  out=$(run tk-1 fleet/delta1); rc=$?
  [ "$rc" = 1 ] && ok "40${i}c form $i refuses the actual landing" || bad "40${i}c expected refusal" "rc=$rc out=$out"
done
# Quoting the verdict before an unquoted, third-paragraph first-person act is
# the natural withdrawal shape. A quoted-only or future action is NOT a hold.
withdraw_fixture
append_review_comment proj-rev-1 '> VERDICT: PASS-with-notes\n\nThe prior differential is incomplete.\n\nI withdraw this clearance.'
j_ret=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_ret")" 'WITHDRAWN' '40q a later unquoted first-person act revokes despite a quoted PASS'
withdraw_fixture
append_review_comment proj-rev-1 'Quoted from previous reviewer proj-rev-2 (not this comment author):\n> I withdraw my earlier PASS\n`I withdraw this`\nI will withdraw if a later gate fails'
j_ret=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_ret")/$(jq -r '.review.cleared' <<<"$j_ret")" 'CURRENT/true' '40q2 quoted, code and future conditional actions cannot revoke'
# A foreign reviewer with no pointer cannot revoke, but an explicit primary
# record pointer must resolve or loudly refuse. A false citation is not PASS.
withdraw_fixture
append_review_comment proj-rev-2 'VERDICT: WITHDRAWN\nReviewer comment #99 is the retraction.'
rm -f "$FIX/bd-updates.log"
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok '40p unresolved foreign reviewer comment pointer refuses' || bad '40p expected refusal' "rc=$rc out=$out"
has "$out" 'comment #99' '40p1 unresolved primary pointer is named'
eq "$(jq -r '.review.retractions[-1].outcome' <<<"$(run --print-json tk-1 fleet/delta1)")" 'AMBIGUOUS' '40p2 pointer is a classified ambiguity'
[ ! -s "$FIX/bd-updates.log" ] && ok '40p3 unresolved pointer changes no queue labels' || bad '40p3 mutation' "$(tail -n 2 "$FIX/bd-updates.log")"
withdraw_fixture
append_review_comment proj-rev-2 'VERDICT: WITHDRAWN\nReviewer comment #1 was a withdrawal.'
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok '40p4 foreign actor falsely citing the PASS as a withdrawal refuses' || bad '40p4 expected refusal' "rc=$rc out=$out"
withdraw_fixture
append_review_comment proj-rev-1 "VERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_tip branch fleet/delta1"
append_review_comment proj-coord 'VERDICT: WITHDRAWN\nThe primary record is reviewer comment #2.'
j_ret=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.retractions[-1].outcome' <<<"$j_ret")" 'WITHDRAWN' '40p5 foreign actor points to a real primary reviewer retraction, adopts its effect'
withdraw_fixture
append_review_comment proj-rev-1 "VERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nReviewer model antigravity/gemini-3.8-flash\nRun ID: 12345678-1234-1234-1234-123456789abc"
append_review_comment proj-coord 'VERDICT: WITHDRAWN\nReviewer run ID 12345678-1234-1234-1234-123456789abc'
j_ret=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.retractions[-1].outcome' <<<"$j_ret")" 'WITHDRAWN' '40p6 foreign actor resolves the primary retraction by reviewer run ID'
withdraw_fixture
append_review_comment proj-rev-1 "VERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nReviewer model antigravity/gemini-3.8-flash"
append_review_comment proj-coord 'VERDICT: WITHDRAWN\nReviewing model antigravity/gemini-3.8-flash'
j_ret=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.retractions[-1].outcome' <<<"$j_ret")" 'WITHDRAWN' '40p6m foreign actor resolves the primary retraction by reviewing model'
append_review_comment proj-coord 'VERDICT: WITHDRAWN\nReviewer run ID 99999999-9999-9999-9999-999999999999; reviewing model antigravity/gemini-3.8-flash'
j_ret=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.retractions[-1].outcome' <<<"$j_ret")" 'AMBIGUOUS' '40p6x false exact run pointer cannot fall back to a matching model'
withdraw_fixture
append_review_comment proj-rev-2 'VERDICT: WITHDRAWN\nReviewing model antigravity/gemini-3.8-flash'
j_ret=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.retractions[-1].outcome' <<<"$j_ret")" 'AMBIGUOUS' '40p7 foreign actor unresolvable model pointer refuses, not silent IGNORE'
withdraw_fixture
append_review_comment '?' 'VERDICT: WITHDRAWN'
j_ret=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_ret")/$(jq -r '.review.cleared' <<<"$j_ret")" 'AMBIGUOUS/false' '40p8 missing reviewer identity cannot silently clear'
# A mixed comment preserves BOTH independent facets. It cannot revoke its
# own PASS, nor silently discard the candidate entirely.
withdraw_fixture
jq --arg tip "$d1_tip" --arg old "$d1_rev" '.[1].text = ("VERDICT: PASS-with-notes\nDelta: tk-1 base.."+$tip+" branch fleet/delta1\nVERDICT: WITHDRAWN\nDelta: tk-1 base.."+$old+" branch fleet/delta1")' "$B" > "$B.tmp" && mv "$B.tmp" "$B"
j_ret=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_ret")/$(jq -r '.review.verdict' <<<"$j_ret")" 'AMBIGUOUS/PASS-with-notes' '40f a mixed PASS+retraction comment keeps the PASS facet, but cannot self-revoke or clear'
eq "$(jq -r '.review.reviewed_sha' <<<"$j_ret")/$(jq -r '.review.retractions[-1].pin' <<<"$j_ret")" "$d1_tip/$d1_rev" '40f1 verdict and retraction have independent pin facets'
# The ambiguous arm MUST refuse both the initial landing and the post-gate
# amend/preview paths; an ambiguity changes no queue state.
withdraw_fixture
append_review_comment proj-rev-1 "VERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_rev branch fleet/delta1"
out=$(run --gate "$(git rev-parse main)" tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok '40g mismatched-pin ambiguity refuses --gate' || bad '40g expected refusal' "rc=$rc out=$out"
has "$out" "$d1_rev" '40g1 post-gate refusal names the mismatched pin'
out=$(run --allow-stale tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok '40g2 mismatched-pin ambiguity refuses --allow-stale' || bad '40g2 expected refusal' "rc=$rc out=$out"
# Retractions have their own namespace: adding one to the positive/negative
# token lists would make review-cadence count a withdrawal as a review.
. "$HERE/bin/fleet-verdict-words.sh"
[ -z "$(fleet_verdict_token_of 'WITHDRAWN' || true)" ] && [ -z "$(fleet_verdict_token_of 'NO CLEARANCE' || true)" ] && ok '40v shared retraction words are NOT independent verdict tokens' || bad '40v retraction leaked into verdict vocabulary'

echo "41. a reviewer describing past withdrawal evidence is NOT withdrawing this clearance"
# Verbatim rev-3g7jd3 PASS comment #9 from fleet-3g7jd; only the Delta
# branch/tip line is substituted so the hermetic repo can resolve its pin.
real_review=$(jq -Rsr --arg tip "$d1_tip" 'split("\n") | map(if startswith("Delta: ") then "Delta: tk-1 base.."+$tip+" branch fleet/delta1" else . end) | join("\n")' "$HERE/tests/fixtures/fleet-3g7jd-review-comment.txt")
withdraw_fixture
jq --arg text "$real_review" '.[1].text = $text' "$B" > "$B.tmp" && mv "$B.tmp" "$B"
j_real=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_real")/$(jq -r '.review.cleared' <<<"$j_real")" 'CURRENT/true' '41a real reviewer PASS with a described hold remains live'
eq "$(jq -r '.review.retractions | length' <<<"$j_real")" '0' '41b described retractions create NO retraction facet'
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok '41c real reviewer PASS permits landing' || bad '41c falsely refused actual reviewer evidence' "rc=$rc out=$out"
append_review_comment proj-rev-1 "Reproduced cases attributed to previous reviewer proj-rev-2:\n- REVIEW HOLD / EARLIER PASS WITHDRAWN\n- 'I withdraw my earlier PASS'\n- VERDICT: WITHDRAW"
j_real=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_real")/$(jq -r '.review.cleared' <<<"$j_real")" 'CURRENT/true' '41c2 a list of tested retraction wordings is evidence, not an operative hold'
append_review_comment proj-rev-1 "Reproduced from previous reviewer proj-rev-2 (not this comment's author):\n\`\`\`text\nVERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_tip branch fleet/delta1\n\`\`\`"
j_real=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_real")/$(jq -r '.review.cleared' <<<"$j_real")" 'CURRENT/true' '41c3 fenced current-tip wording attributed to a FOREIGN reviewer is evidence, not this author’s act'
# Same quoted evidence, but this time its own reviewer acts in the first person
# after it: the operative PASS must be withdrawn and landing refused.
append_review_comment proj-rev-1 '> REVIEW HOLD / EARLIER PASS WITHDRAWN\n> VERDICT: NO CLEARANCE\nI withdraw my earlier PASS.'
j_real=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_real")/$(jq -r '.review.cleared' <<<"$j_real")" 'WITHDRAWN/false' '41d quoted evidence plus real first-person act revokes the PASS'
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok '41e real withdrawal refuses landing' || bad '41e expected refusal' "rc=$rc out=$out"

echo "42. an author's fenced current-tip act, foreign evidence and unresolved actor have DIFFERENT outcomes"
# A real merged commit containing the branch: --gate main would refuse solely
# because main does not contain the feature tip and would be a false control.
merged_for_fence=$(printf 'fixture merge\n' | git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit-tree "$(git -C "$ROOT/repo" rev-parse "$d1_tip^{tree}")" -p "$(git -C "$ROOT/repo" rev-parse main)" -p "$(git -C "$ROOT/repo" rev-parse fleet/delta1)")
withdraw_fixture
append_review_comment proj-rev-1 "\`\`\`text\nVERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_tip branch fleet/delta1\n\`\`\`"
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'WITHDRAWN/false' '42a same-reviewer FENCED current-tip withdrawal revokes'
eq "$(jq -r '.review.retractions[-1].context' <<<"$j_fence")" 'fenced' '42a2 JSON identifies the fenced context without excluding it'
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok '42b fenced current-tip withdrawal refuses initial landing' || bad '42b fail-open initial landing' "rc=$rc out=$out"
out=$(run --gate "$merged_for_fence" tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok '42c fenced current-tip withdrawal refuses --gate on a commit CONTAINING the feature' || bad '42c fail-open post-gate landing' "rc=$rc out=$out"
has "$out" 'WITHDREW' '42c1 --gate refusal is due to withdrawal, not a missing gate record or unrelated identity error'
withdraw_fixture
append_review_comment proj-rev-1 "Evidence from previous reviewer proj-rev-2 (foreign actor):\n\`\`\`text\nVERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_tip branch fleet/delta1\n\`\`\`"
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'CURRENT/true' '42d fenced current-tip wording attributed to OTHER actor is only evidence'
eq "$(jq -r '.review.retractions[-1].attributed_actor' <<<"$j_fence")" 'proj-rev-2' '42d2 JSON names the OTHER actor who supplied the example'
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 0 ] && ok '42e explicitly attributed foreign evidence permits landing' || bad '42e foreign evidence falsely refused' "rc=$rc out=$out"
withdraw_fixture
append_review_comment proj-rev-1 "Evidence from previous reviewer proj-rev-2:\n> VERDICT: WITHDRAWN\n> Delta: tk-1 base..$d1_rev branch fleet/delta1\n\n\`\`\`text\nVERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_tip branch fleet/delta1\n\`\`\`"
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'WITHDRAWN/false' '42e2 foreign evidence attribution cannot leak across a blank paragraph onto the author’s own fenced act'
withdraw_fixture
append_review_comment '?' "\`\`\`text\nVERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_tip branch fleet/delta1\n\`\`\`"
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'AMBIGUOUS/false' '42f unresolved FENCED actor refuses, never silently ignored'
has "$(jq -r '.review.disagreement' <<<"$j_fence")" 'actor cannot be attributed' '42g unresolved actor reason is named'
rm -f "$FIX/bd-updates.log"
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && ok '42h unresolved FENCED actor refuses actual landing' || bad '42h unresolved actor cleared' "rc=$rc out=$out"
[ ! -s "$FIX/bd-updates.log" ] && ok '42h2 unresolved actor does not mutate queue labels' || bad '42h2 ambiguous actor mutated labels'
withdraw_fixture
append_review_comment '' "\`\`\`text\nVERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_tip branch fleet/delta1\n\`\`\`"
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'AMBIGUOUS/false' '42i empty actor lookup also refuses, not treated as a foreign lane'
has "$(jq -r '.review.disagreement' <<<"$j_fence")" 'author lookup failed' '42i2 empty actor lookup has an explicit diagnostic'
withdraw_fixture
append_review_comment proj-rev-1 "\`\`\`text\nVERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_rev branch fleet/delta1\n\`\`\`"
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'AMBIGUOUS/false' '42j same-reviewer FENCED older pin still refuses (fleet-1kexi invariant)'
withdraw_fixture
append_review_comment proj-rev-1 "Quoted earlier example from previous reviewer proj-rev-2:\n\`\`\`text\nVERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_rev branch fleet/delta1\n\`\`\`"
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'CURRENT/true' '42j2 SAME older pin may be skipped ONLY when explicitly attributed as a prior-reviewer example'
withdraw_fixture
append_review_comment proj-rev-1 "- VERDICT: WITHDRAWN\n- Delta: tk-1 base..$d1_tip branch fleet/delta1"
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'WITHDRAWN/false' '42k a list is not an exemption for the author’s pinned withdrawal'
withdraw_fixture
append_review_comment proj-rev-1 "Cases from previous reviewer proj-rev-2:\n- VERDICT: WITHDRAWN\n- Delta: tk-1 base..$d1_tip branch fleet/delta1"
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'CURRENT/true' '42l same list and pin explicitly attributed to another reviewer is evidence'
withdraw_fixture
append_review_comment proj-rev-1 "- Reproduced: prior reviewer used the phrase 'I withdraw my earlier PASS' in the old report"
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'CURRENT/true' '42m quoted example in a list remains evidence'
eq "$(jq -r '.review.retractions | length' <<<"$j_fence")" '0' '42m2 quoted example produces no synthetic retraction facet'
withdraw_fixture
append_review_comment proj-rev-1 "VERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_tip branch fleet/delta1"
append_review_comment proj-coord 'Relaying previous reviewer proj-rev-1 via primary record reviewer comment #2:\n```text\nVERDICT: WITHDRAWN\n```'
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.retractions[-1].outcome' <<<"$j_fence")" 'WITHDRAWN' '42n a foreign actor citing a real primary reviewer retraction is a relay, NOT an example'
withdraw_fixture
append_review_comment proj-coord 'Relaying previous reviewer proj-rev-1 via primary record reviewer comment #99:\n```text\nVERDICT: WITHDRAWN\n```'
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'AMBIGUOUS/false' '42n2 a foreign actor citing a nonexistent primary record refuses, NEVER skips as evidence'
withdraw_fixture
append_review_comment proj-coord 'Relaying previous reviewer proj-rev-2 via primary record reviewer comment #99:\n```text\nVERDICT: WITHDRAWN\n```'
j_fence=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_fence")/$(jq -r '.review.cleared' <<<"$j_fence")" 'AMBIGUOUS/false' '42n3 a primary POINTER to a different reviewer must resolve or refuse, never become a quotation exemption'

echo '43. attribution applies to DIRECT prose and to contextual candidates through ONE classifier (fleet-qaxpn)'
for attributed_prose in \
  'Reproduced from previous reviewer proj-rev-2: I withdraw my earlier PASS.' \
  'Reproduced from previous reviewer proj-rev-2:\nI withdraw my earlier PASS.' \
  'Quoting previous reviewer proj-rev-2: I withdraw my earlier PASS.'; do
  withdraw_fixture
  append_review_comment proj-rev-1 "$attributed_prose"
  j_attr=$(run --print-json tk-1 fleet/delta1)
  eq "$(jq -r '.review.state' <<<"$j_attr")/$(jq -r '.review.cleared' <<<"$j_attr")" 'CURRENT/true' '43a other-reviewer direct prose is evidence, not the comment author’s withdrawal'
  eq "$(jq -r '.review.retractions[-1].attributed_actor' <<<"$j_attr")" 'proj-rev-2' '43b the DIRECT facet uses the same attribution as a fence'
  rm -f "$FIX/bd-updates.log"
  out=$(run tk-1 fleet/delta1); rc=$?
  [ "$rc" = 0 ] && [ ! -s "$FIX/bd-updates.log" ] && ok '43c direct evidence permits landing without de-queue' || bad '43c direct evidence refused or mutated labels' "rc=$rc out=$out"
done

echo '44. a foreign relay cannot inherit a NOT-APPLICABLE primary facet (fleet-k7c73)'
withdraw_fixture
append_review_comment proj-rev-1 "Evidence from previous reviewer proj-rev-2:\n\`\`\`text\nVERDICT: WITHDRAWN\nDelta: tk-1 base..$d1_tip branch fleet/delta1\n\`\`\`"
j_primary=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.retractions[-1].outcome' <<<"$j_primary")" 'NOT-APPLICABLE' '44a the referenced reviewer comment itself resolves to evidence'
append_review_comment proj-coord 'Relaying previous reviewer proj-rev-1 via primary record reviewer comment #2:\n```text\nVERDICT: WITHDRAWN\n```'
j_relay=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_relay")/$(jq -r '.review.cleared' <<<"$j_relay")" 'AMBIGUOUS/false' '44b a relay of evidence refuses, never becomes WITHDRAWN'
has "$(jq -r '.review.retractions[-1].reason' <<<"$j_relay")" 'NOT-APPLICABLE' '44c refusal names the cited primary outcome'
rm -f "$FIX/bd-updates.log"
out=$(run tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && [ ! -s "$FIX/bd-updates.log" ] && ok '44d false withdrawal refuses without changing queue/clearance labels' || bad '44d false withdrawal de-queued the bead' "rc=$rc out=$out"
out=$(run --gate "$merged_for_fence" tk-1 fleet/delta1); rc=$?
[ "$rc" = 1 ] && [ ! -s "$FIX/bd-updates.log" ] && ok '44e post-gate relay refusal also has NO label side effect' || bad '44e post-gate false withdrawal mutated labels' "rc=$rc out=$out"

echo '45. a composition review on a shared bead does not disqualify the component clearance (fleet-sm6pm)'
git -C "$ROOT/repo" checkout -q -b fleet/comp1 main
echo "comp change" > "$ROOT/repo/comp.txt"
git -C "$ROOT/repo" add comp.txt
git -C "$ROOT/repo" commit -q -m "feat: composition"
comp_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/comp1)

cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-14T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-14T11:00:00Z",
  "text":"VERDICT: PASS-with-notes @$d1_tip (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash)\nDelta: tk-1 base..$d1_tip branch fleet/delta1\nFindings: none"},
 {"author":"proj-rev-comp","created_at":"2026-10-14T12:00:00Z",
  "text":"VERDICT: FAIL @$comp_tip — merge COMPOSITION only; does not revoke the earlier component clearance @$d1_tip. Reviewer actual model openai-codex/gpt-6-sol. Delta: tk-1+tk-2 base..$comp_tip. Gate: full RUNNING. Notes: Lines 821-834 record PASS plus a note."}]
J

j_comp_comp=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_comp_comp")" "CURRENT" "45a component state remains CURRENT despite newer composition FAIL"
eq "$(jq -r '.review.cleared' <<<"$j_comp_comp")" "true" "45b component clearance holds"
eq "$(jq -r '.review.verdict' <<<"$j_comp_comp")" "PASS-with-notes" "45c component verdict is the PASS-with-notes"
eq "$(jq -r '.review.reviewed_sha' <<<"$j_comp_comp")" "$d1_tip" "45d reviewed sha matches component tip"
has "$(jq -r '.review.newer_not_used' <<<"$j_comp_comp")" "comment #2 by proj-rev-comp" "45e newer composition comment is named as not used"

j_comp_fail=$(run --print-json tk-1 fleet/comp1)
eq "$(jq -r '.review.state' <<<"$j_comp_fail")" "CURRENT" "45f composition branch evaluates its own FAIL verdict"
eq "$(jq -r '.review.cleared' <<<"$j_comp_fail")" "false" "45g composition branch is not cleared"
eq "$(jq -r '.review.verdict' <<<"$j_comp_fail")" "FAIL" "45h composition branch verdict is FAIL"
eq "$(jq -r '.review.reviewed_sha' <<<"$j_comp_fail")" "$comp_tip" "45i reviewed sha matches composition tip"

echo '46. newer unreadable verdict on a non-ancestor commit still refuses as AMBIGUOUS (fleet-zbnnc)'
git -C "$ROOT/repo" checkout -q -b tmp-rebased main
echo "old rebased change" > "$ROOT/repo/old.txt"
git -C "$ROOT/repo" add old.txt
git -C "$ROOT/repo" commit -q -m "feat: old rebased"
rebased_old_tip=$(git -C "$ROOT/repo" rev-parse --short tmp-rebased)
git -C "$ROOT/repo" tag tag-old "$rebased_old_tip"
git -C "$ROOT/repo" checkout -q main
git -C "$ROOT/repo" branch -q -D tmp-rebased

cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-14T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-14T11:00:00Z",
  "text":"VERDICT: PASS-with-notes @$d1_tip branch fleet/delta1\nFindings: none"},
 {"author":"proj-rev-2","created_at":"2026-10-14T12:00:00Z",
  "text":"VERDICT: MAYBE @$rebased_old_tip - hand-off naming the pre-rebase tip"}]
J

j_rebase_amb=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_rebase_amb")" "AMBIGUOUS" "46a newer unreadable verdict on rebased-away commit refuses as AMBIGUOUS"
eq "$(jq -r '.review.cleared' <<<"$j_rebase_amb")" "false" "46b clearance is false"

echo '47. sha->branch inference isolates a newer unreadable verdict on another fleet/* branch (fleet-f6l7r)'
git -C "$ROOT/repo" checkout -q -b fleet/other1 main
echo "other branch change" > "$ROOT/repo/other.txt"
git -C "$ROOT/repo" add other.txt
git -C "$ROOT/repo" commit -q -m "feat: other"
other_tip=$(git -C "$ROOT/repo" rev-parse --short fleet/other1)

cat > "$B" <<J
[{"author":"proj-lane-1","created_at":"2026-10-14T10:00:00Z",
  "text":"LAND-SUMMARY\nWHAT: delta1.\nWHY: why.\nEFFECT: effect."},
 {"author":"proj-rev-1","created_at":"2026-10-14T11:00:00Z",
  "text":"VERDICT: PASS-with-notes @$d1_tip (reviewer antigravity/gemini-3.8-flash vs implementer deepseek/deepseek-flash) branch fleet/delta1\nFindings: none"},
 {"author":"proj-rev-other","created_at":"2026-10-14T12:00:00Z",
  "text":"VERDICT: MAYBE @$other_tip - review on sibling branch with no explicit branch name in text"}]
J

j_other_iso=$(run --print-json tk-1 fleet/delta1)
eq "$(jq -r '.review.state' <<<"$j_other_iso")" "CURRENT" "47a component state remains CURRENT when newer unreadable review is on another fleet/* branch"
eq "$(jq -r '.review.cleared' <<<"$j_other_iso")" "true" "47b component clearance holds"
eq "$(jq -r '.review.verdict' <<<"$j_other_iso")" "PASS-with-notes" "47c component verdict is preserved"
eq "$(jq -r '.review.reviewed_sha' <<<"$j_other_iso")" "$d1_tip" "47d component tip matches"
has "$(jq -r '.review.newer_not_used' <<<"$j_other_iso")" "names branch fleet/other1 (not origin/fleet/delta1) and was NOT used" "47e newer unreadable comment on other branch is named as not used"
HANDOFF_DNA8Y='{"author":"test-vm-imp-dna8y","created_at":"2026-10-09T10:00:00Z","text":"done\nLAND-SUMMARY\nWHAT: the other thing\nWHY: it was missing\nEFFECT: users notice"}'
echo '48. the documented arrow form is read left-to-right (fleet-dna8y)'
# 48. fleet-dna8y: THE DOCUMENTED ARROW FORM IS READ LEFT TO RIGHT. Reviewer lanes are told to name the
# cross-family pair as (author -> reviewer), and the parser took the FIRST token as the reviewer and dropped the
# second, so a genuinely cross-family review was refused as same-family and the refusal de-queued the bead. No
# lane record exists here, which is the shape of the incident: the verdict comment alone must be enough.
rm -f "$HOME/.fleet/lanes/imp-dna8y.model"
cat > "$ROOT/fix/show.json" <<'J'
[{"id":"tk-8","title":"Add the other thing","description":"Missing too.","status":"open","priority":2,"labels":["merge-queue"]}]
J
rm -f "$FIX/bd-updates.log" "$FIX/bd-comments-added.log"
cat > "$B" <<J
[$HANDOFF_DNA8Y,
 {"author":"test-vm-imp-dna8y","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS\nDelta: tk-8 main..$t2 branch fleet/thing2\nIndependent cross-family review (deepseek/deepseek-flash -> antigravity/gemini-3.8-flash)"}]
J
j=$(run --print-json tk-8 fleet/thing2)
eq "$(jq -r '.review.cleared' <<<"$j")" "true" "48a the documented arrow form clears"
eq "$(jq -r '.review.independence' <<<"$j")" "cross-family" "48b it is cross-family, not the same-family verdict the tool used to invent"
eq "$(jq -r '.review.reviewer_model' <<<"$j")" "antigravity/gemini-3.8-flash" "48c the RIGHT token is the reviewer"
eq "$(jq -r '.review.author_model' <<<"$j")" "deepseek/deepseek-flash" "48d the LEFT token is the author"
# the unicode arrow is the same form written with a different character
cat > "$B" <<J
[$HANDOFF_DNA8Y,
 {"author":"test-vm-imp-dna8y","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS\nDelta: tk-8 main..$t2 branch fleet/thing2\ncross-family (deepseek/deepseek-flash → antigravity/gemini-3.8-flash)"}]
J
j=$(run --print-json tk-8 fleet/thing2)
eq "$(jq -r '.review.independence' <<<"$j")" "cross-family" "48f the unicode arrow resolves the same way"

echo '49. a provenance refusal changes no state (fleet-dna8y, P1)'
# 49. fleet-dna8y, THE P1: A PROVENANCE REFUSAL IS NOT EVIDENCE ABOUT THE ARTIFACT. The verdict here is PASS;
# what cannot clear is the reviewer's independence, which is a statement about the VERDICT COMMENT. The refusal
# used to strip merge-queue and add review-failed, recording an independence failure that had not happened -
# and the bead left the queue, where the coordinator, the dashboard and the review sweep read it.
printf 'deepseek/deepseek-flash\n' > "$HOME/.fleet/lanes/imp-dna8y.model"
cat > "$B" <<J
[$HANDOFF_DNA8Y,
 {"author":"test-vm-imp-dna8y","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS\nDelta: tk-8 main..$t2 branch fleet/thing2\nsame family here (deepseek/deepseek-flash -> deepseek/deepseek-flash)"}]
J
rm -f "$FIX/bd-updates.log" "$FIX/bd-comments-added.log"
out_ind=$(run tk-8 fleet/thing2); rc_ind=$?
j=$(run --print-json tk-8 fleet/thing2)
[ "$rc_ind" = 1 ] && ok "49a a same-family verdict still refuses the landing" || bad "49a expected exit 1" "rc=$rc_ind"
eq "$(jq -r '.review.independence' <<<"$j")" "same-family" "49b classified same-family"
[ ! -f "$FIX/bd-updates.log" ] && ok "49c the provenance refusal did NOT strip merge-queue (fleet-dna8y)" || bad "49c it mutated labels it had no judgement about" "$(cat "$FIX/bd-updates.log")"
[ ! -f "$FIX/bd-comments-added.log" ] && ok "49d ...and wrote no rejection comment" || bad "49d it wrote to the record" "$(cat "$FIX/bd-comments-added.log")"
has "$out_ind" "merge-queue label left as it was" "49e and the refusal says the queue was preserved"
has "$out_ind" "review-failed NOT written" "49f ...and that no artifact verdict was recorded"

echo '50. CONTROL: a genuine FAIL still de-queues and still labels review-failed'
# 50. THE CONTROL: a genuinely NEGATIVE verdict is a judgement about the artifact, so it must STILL de-queue and
# still label review-failed (roles/reviewer.md's FAIL path). Without this the purity fix could have disabled it.
rm -f "$FIX/bd-updates.log" "$FIX/bd-comments-added.log"
cat > "$B" <<J
[$HANDOFF_DNA8Y,
 {"author":"test-vm-rev-x","created_at":"2026-10-09T11:00:00Z","text":"$REVTXT_FAIL"}]
J
out_fail=$(run tk-8 fleet/thing2); rc_fail=$?
[ "$rc_fail" = 1 ] && ok "50premise a FAIL refuses the landing" || bad "50premise expected exit 1" "rc=$rc_fail"
has "$(cat "$FIX/bd-updates.log" 2>/dev/null)" "--remove-label merge-queue" "50a a FAIL STILL de-queues the bead"
has "$(cat "$FIX/bd-updates.log" 2>/dev/null)" "--add-label review-failed" "50b ...and still records review-failed"

echo '51. an unattributable token is reported, not repaired from the lane record'
# 51. A TOKEN THAT CANNOT BE ATTRIBUTED IS REPORTED, NOT REPAIRED. Two model tokens with no arrow and no cue
# cannot be assigned; the lane record must NOT be used to fill the author slot, because the tool would then
# compare the reviewer against a model the COMMENT never named and report a same-family verdict nobody wrote.
printf 'deepseek/deepseek-flash\n' > "$HOME/.fleet/lanes/imp-dna8y.model"
cat > "$B" <<J
[$HANDOFF_DNA8Y,
 {"author":"test-vm-imp-dna8y","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS\nDelta: tk-8 main..$t2 branch fleet/thing2\ncross-family review deepseek/deepseek-flash antigravity/gemini-3.8-flash"}]
J
rm -f "$FIX/bd-updates.log"
out_un=$(run tk-8 fleet/thing2)
j=$(run --print-json tk-8 fleet/thing2)
eq "$(jq -r '.review.independence' <<<"$j")" "incomplete-provenance" "51a an unattributable pair is not silently called same-family"
has "$out_un" "could not attribute" "51b the refusal SAYS what it could not attribute"
[ ! -f "$FIX/bd-updates.log" ] && ok "51c and it still changed no queue state" || bad "51c it mutated labels" "$(cat "$FIX/bd-updates.log")"
rm -f "$HOME/.fleet/lanes/imp-dna8y.model"
rm -f "$HOME/.fleet/lanes/imp-dna8y.model"   # no fixture state leaks forward

echo '52. the family allowlist is a default a caller may override (fleet-xfrmn)'
HANDOFF_XFRMN='{"author":"test-vm-imp-xfrmn","created_at":"2026-10-09T10:00:00Z","text":"done\nLAND-SUMMARY\nWHAT: the other thing\nWHY: it was missing\nEFFECT: users notice"}'
# 40. fleet-xfrmn: THE FAMILY ALLOWLIST IS A DEFAULT, NOT AN OVERRIDE. The library assigned it unconditionally
# when sourced, so a caller that set its own list had it discarded silently: the caller looked configured and
# the library looked as if it had read something, and neither was true. The default was also missing one family
# the model pool names (roles/common.md lists muse-msp, explicitly for harder work and reviews), so a muse
# reviewer's token was not a token at all and the verdict read as if no model had been named.
LIB="$HERE/bin/fleet-verdict-words.sh"
# NOTE: the caller list is set in a CHILD shell, not with an assignment prefixed to the source. An assignment
# prefixed to '.' reaches the sourced file but does NOT persist for the next command in bash, so the obvious
# `VAR=x . lib; echo "$VAR"` reads EMPTY - measured, and it made this row fail while the library was correct.
kept=$(FLEET_VERDICT_MODEL_FAMILIES='muse-msp' bash -c '. "$1"; printf "%s" "$FLEET_VERDICT_MODEL_FAMILIES"' _ "$LIB" 2>/dev/null)
eq "$kept" "muse-msp" "52a an explicitly-set caller list SURVIVES sourcing"
def=$( (env -u FLEET_VERDICT_MODEL_FAMILIES bash -c '. "$1"; printf "%s" "$FLEET_VERDICT_MODEL_FAMILIES"' _ "$LIB") 2>/dev/null )
has "$def" "muse-msp" "52b the default names muse-msp, which the model pool names"
missing_fam=""
for fam in deepseek zai kimi antigravity openai-codex qwen-token-plan-individual pi-claude-code-provider qwen gemini openai anthropic claude; do
  case "$def" in *"$fam"*) ;; *) missing_fam="$missing_fam $fam" ;; esac
done
[ -z "$missing_fam" ] && ok "52c the default still names every family the pool does" || bad "52c the default dropped pool families" "$missing_fam"
note=$( (FLEET_VERDICT_MODEL_FAMILIES='muse-msp' . "$LIB") 2>&1 >/dev/null )
has "$note" "keeping the caller FLEET_VERDICT_MODEL_FAMILIES" "52d an override is VISIBLE on stderr, not silent"
quietstderr=$( (env -u FLEET_VERDICT_MODEL_FAMILIES bash -c '. "$1"' _ "$LIB") 2>&1 >/dev/null )
[ -z "$quietstderr" ] && ok "52e sourcing with no caller list says nothing" || bad "52e the default path is noisy" "$quietstderr"
# ...through the real tool, in the documented arrow form dna8y fixed: a muse reviewer is now a model token.
cat > "$ROOT/fix/show.json" <<'J'
[{"id":"tk-9","title":"Add the other thing","description":"Missing too.","status":"open","priority":2,"labels":["merge-queue"]}]
J
rm -f "$FIX/bd-updates.log"
cat > "$B" <<J
[$HANDOFF_XFRMN,
 {"author":"test-vm-imp-xfrmn","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS\nDelta: tk-9 main..$t2 branch fleet/thing2\ncross-family (deepseek/deepseek-flash -> muse-msp/muse-wonder-full-1.0)"}]
J
j=$(run --print-json tk-9 fleet/thing2)
eq "$(jq -r '.review.reviewer_model' <<<"$j")" "muse-msp/muse-wonder-full-1.0" "52f a muse reviewer is a recognised model token, not silence"
eq "$(jq -r '.review.independence' <<<"$j")" "cross-family" "52g ...and the review is cross-family"
# CONTROL: the vocabulary must not have been widened to anything at all. `fireworks/llama-3-70b` is measured
# empty: it shares no substring with any pool family. (exe-dev-anthropic/... and exe-dev-openai/... are NOT
# usable as controls here - the token regex is unanchored, so they match on their anthropic/ and openai/
# substrings. That is pre-existing behaviour, unrelated to this change, and reported separately.)
. "$LIB" 2>/dev/null
out_xd=$(fleet_verdict_split_models "reviewed by fireworks/llama-3-70b" "" 2>/dev/null || true)
[ -z "$(printf '%s' "$out_xd" | sed -n 1p)" ] && ok "52h CONTROL: a pool-excluded family is still not a model token" || bad "52h the fix widened the vocabulary" "$out_xd"

echo '53. fleet-hrjsh: model family is the model, not its provider'
# These are new family-rule arms, not changes to any earlier refusal for another reason.
for pair in \
  'pi-claude-code-provider/opus antigravity/claude-opus-5-5 same-family false C' \
  'antigravity/gemini-3.8-flash antigravity/claude-opus-5-5 cross-family true D' \
  'antigravity/gemini-3.8-flash deepseek/deepseek-flash cross-family true cross-control' \
  'antigravity/gemini-3.8-flash gemini/gemini-3.1-pro same-family false same-control' \
  'deepseek/deepseek-flash deepseek/deepseek-v4-pro same-family false variant-control' \
  'pi-claude-code-provider/sonnet antigravity/claude-opus-5-5 same-family false sonnet-vs-claude' \
  'pi-claude-code-provider/opus pi-claude-code-provider/sonnet same-family false opus-vs-sonnet' \
  'pi-claude-code-provider/haiku antigravity/gemini-3.8-flash cross-family true haiku-vs-gemini'; do
  read -r reviewer implementer independence cleared label <<<"$pair"
  cat > "$B" <<J
[$HANDOFF_XFRMN,
 {"author":"test-vm-imp-xfrmn","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS (reviewer $reviewer vs implementer $implementer)\nDelta: tk-9 main..$t2 branch fleet/thing2"}]
J
  j=$(run --print-json tk-9 fleet/thing2)
  eq "$(jq -r '.review.independence' <<<"$j")" "$independence" "53-$label family classification"
  eq "$(jq -r '.review.cleared' <<<"$j")" "$cleared" "53-$label clearance"
done
# fleet-hrjsh: unfamiliar providers are not families; their model IDs are the fallback.
eq "$(fleet_verdict_model_family 'Stranger-A/Unlisted-Model@latest')" 'unlisted-model' '53-unknown-a last segment, lowercase, no suffix'
eq "$(fleet_verdict_model_family 'Stranger-B/Unlisted-Model@v2')" 'unlisted-model' '53-unknown-b same ID across providers'
eq "$(fleet_verdict_model_family 'Stranger-A/Other-Model')" 'other-model' '53-unknown-c distinct ID within provider'
eq "$(fleet_verdict_model_family 'exe-dev-fireworks/accounts/fireworks/models/GLM-5p3@latest')" 'glm' '53-nested last segment and family'
# fleet-u7zzn: the Claude entries whose model id is a VARIANT name only are still Claude. Asserted per alias, so
# adding a new alias to the pool without mapping it here fails an arm rather than quietly clearing a same-family
# review (the pair arms above cannot cover an alias nobody wrote a pair for).
for alias in opus sonnet haiku fable; do
  eq "$(fleet_verdict_model_family "pi-claude-code-provider/$alias")" 'claude' "53-claude-alias $alias"
done
for model in 'K3' 'kimi-k2' 'o3-mini' 'gpt-oss-120b' 'Grok-4' 'Muse-wonder-full-1.0' 'Inkling-1'; do
  case "$model" in K3|kimi*) family=kimi ;; o*|gpt*) family=gpt ;; Grok*) family=grok ;; Muse*) family=muse ;; Inkling*) family=inkling ;; esac
  eq "$(fleet_verdict_model_family "stranger/$model")" "$family" "53-map $model"
done

echo '54. fleet-exmof: only two resolved, differing families prove independence'
# This is the helper's own contract, including unresolved on either side and
# two different fallback IDs (not just the landing helper's interpretation).
for pair in \
  'antigravity/claude-opus-5-5 pi-claude-code-provider/sonnet 0 known-same' \
  'antigravity/claude-opus-5-5 antigravity/gemini-3.8-flash 1 known-different' \
  'openai-codex/codex-mini openai-codex/gpt-6-sol 0 a-unresolved' \
  'openai-codex/gpt-6-sol openai-codex/codex-mini 0 b-unresolved' \
  'stranger/foo stranger/bar 0 both-unresolved'; do
  read -r a b expected label <<<"$pair"
  fleet_verdict_same_family "$a" "$b"; rc=$?
  eq "$rc" "$expected" "54-helper-$label"
done

# Repro and bare tokens clearing as cross-family against a different family (fleet-tplup)
for pair in \
  'gemini/gemini antigravity/claude-opus-5-5 1 gemini-repro' \
  'kimi/kimi antigravity/claude-opus-5-5 1 kimi-cross' \
  'zai/glm antigravity/claude-opus-5-5 1 glm-cross' \
  'qwen/qwen antigravity/claude-opus-5-5 1 qwen-cross' \
  'deepseek/deepseek antigravity/claude-opus-5-5 1 deepseek-cross' \
  'muse-msp/muse antigravity/claude-opus-5-5 1 muse-cross' \
  'anthropic/claude antigravity/gemini-3.8-flash 1 claude-cross' \
  'stranger/foo antigravity/claude-opus-5-5 0 stranger-unresolved'; do
  read -r a b expected label <<<"$pair"
  fleet_verdict_same_family "$a" "$b"; rc=$?
  eq "$rc" "$expected" "54-helper-$label"
done

fleet_verdict_family_known 'kimi/k4'; rc=$?
eq "$rc" '1' '54-k4 is unresolved'
fleet_verdict_family_known 'kimi/kimi-k2'; rc=$?
eq "$rc" '0' '54-kimi-k2 has a known prefix'
fleet_verdict_family_known 'openai-codex/codex-mini'; rc=$?
eq "$rc" '1' '54-codex-mini is unresolved'
fleet_verdict_family_known 'stranger/foo'; rc=$?
eq "$rc" '1' '54-stranger-foo is unresolved'
eq "$(fleet_verdict_model_family 'kimi/k4')" 'k4' '54-k4 display contract unchanged'
eq "$(fleet_verdict_model_family 'kimi/kimi-k2')" 'kimi' '54-kimi-k2 display contract unchanged'
eq "$(fleet_verdict_model_family 'stranger/foo')" 'foo' '54-stranger-foo display contract unchanged'

# Bare tokens are reported known (inversion fix, fleet-tplup)
for bare in 'kimi/kimi' 'zai/glm' 'qwen/qwen' 'deepseek/deepseek' 'gemini/gemini' 'muse-msp/muse' 'anthropic/claude'; do
  fleet_verdict_family_known "$bare"; rc=$?
  eq "$rc" '0' "54-bare-$bare-is-known"
done

# The arithmetic that keeps the table in one place:
# Enumerate expected family tokens independently and assert each is reachable and known
expected_families='claude deepseek gemini glm gpt grok inkling kimi muse qwen'
mapped_families=$(sed -n '/_fleet_verdict_family_resolve()/,/^}/p' "$HERE/bin/fleet-verdict-words.sh" | sed -n "s/.*printf 'known \([^']*\)'.*/\1/p" | sort -u | tr '\n' ' ' | sed 's/ $//')
eq "$mapped_families" "$expected_families" '54-family-table-complete'
for fam in $expected_families; do
  fleet_verdict_family_known "provider/$fam"; rc=$?
  eq "$rc" '0' "54-family-$fam-known"
  eq "$(fleet_verdict_model_family "provider/$fam")" "$fam" "54-family-$fam-reachable"
done

for pair in \
  'kimi/k4 antigravity/claude-opus-5-5 unresolved-family false k4-vs-claude-repro' \
  'antigravity/claude-opus-5-5 kimi/k4 unresolved-family false k4-author-symmetric' \
  'kimi/k4 kimi/k3 unresolved-family false unknown-k4' \
  'kimi/k3-turbo kimi/k3 unresolved-family false unknown-k3-turbo' \
  'kimi/kimi-k2 kimi/k3 same-family false known-kimi-prefix' \
  'openai-codex/codex-mini openai-codex/gpt-6-sol unresolved-family false unknown-reviewer' \
  'openai-codex/gpt-6-sol openai-codex/codex-mini unresolved-family false unknown-author' \
  'openai-codex/codex-mini openai-codex/other-mini unresolved-family false both-unknown' \
  'gemini/gemini antigravity/claude-opus-5-5 cross-family true bare-gemini-repro' \
  'kimi/kimi antigravity/claude-opus-5-5 cross-family true bare-kimi' \
  'zai/glm antigravity/claude-opus-5-5 cross-family true bare-glm' \
  'qwen/qwen antigravity/claude-opus-5-5 cross-family true bare-qwen' \
  'deepseek/deepseek antigravity/claude-opus-5-5 cross-family true bare-deepseek' \
  'muse-msp/muse antigravity/claude-opus-5-5 cross-family true bare-muse' \
  'anthropic/claude antigravity/gemini-3.8-flash cross-family true bare-claude' \
  'antigravity/claude-opus-5-5 antigravity/gemini-3.8-flash cross-family true cross-control' \
  'antigravity/claude-opus-5-5 pi-claude-code-provider/sonnet same-family false same-control'; do
  read -r reviewer implementer independence cleared label <<<"$pair"
  cat > "$B" <<J
[$HANDOFF_XFRMN,
 {"author":"test-vm-imp-xfrmn","created_at":"2026-10-09T11:00:00Z","text":"VERDICT: PASS (reviewer $reviewer vs implementer $implementer)\nDelta: tk-9 main..$t2 branch fleet/thing2"}]
J
  j=$(run --print-json tk-9 fleet/thing2)
  eq "$(jq -r '.review.independence' <<<"$j")" "$independence" "54-$label independence"
  eq "$(jq -r '.review.cleared' <<<"$j")" "$cleared" "54-$label clearance"
  if [[ "$independence" == unresolved-family ]]; then
    : > "$FIX/bd-updates.log"
    out=$(run tk-9 fleet/thing2); rc=$?
    eq "$rc" '1' "54-$label new label has a refusal case (never clears landing)"
    has "$out" 'independence: unresolved-family' "54-$label human block names the new classification"
    hasnt "$out" 'independence: same-family' "54-$label never claims a family match"
    [ ! -s "$FIX/bd-updates.log" ] && ok "54-$label provenance refusal leaves queue unchanged" || bad "54-$label mutated queue" "$(cat "$FIX/bd-updates.log")"
    if ! fleet_verdict_family_known "$reviewer"; then
      has "$out" "reviewer model $reviewer: family could not be resolved" "54-$label names unresolved reviewer"
    fi
    if ! fleet_verdict_family_known "$implementer"; then
      has "$out" "author model $implementer: family could not be resolved" "54-$label names unresolved author"
    fi
  elif [[ "$label" == cross-control || "$label" == same-control ]]; then
    out=$(run tk-9 fleet/thing2); rc=$?
    if [[ "$label" == same-control ]]; then
      eq "$rc" '1' '54-same-control actual landing refuses'
      has "$out" 'independence: same-family' '54-same-control human block reports same-family'
    else
      eq "$rc" '0' '54-cross-control actual landing clears'
      has "$out" 'independence: cross-family' '54-cross-control human line reports cross-family'
    fi
  fi
done

if [ "$FAIL" -gt 0 ]; then
  echo "Failed tests ($FAIL):"
  for f in "${FAILED_TESTS[@]}"; do
    echo "  - $f"
  done
fi
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

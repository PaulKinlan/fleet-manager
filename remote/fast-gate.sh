#!/usr/bin/env bash
# fast-gate.sh — the fleet repo's FAST gate (fleet-1ojy.7). Changed-path -> the suites that can be affected.
#
# WHY: the hub had NO fast gate, so every change paid the full gate - median 148 s, up to 778 s, on the
# fleet's slowest and busiest VM (2 vCPU), and 85% of that time was lanes that are not the merger. This is
# the tier that lets a lane prove its own change without stealing the merger's slot.
#
# THE CONTRACT (docs/speed.md R2/R5):
#   * a changed path that maps to no suite is a FAILURE, named on stderr - never a silent no-op, because a
#     gate that runs nothing still exits 0 and reports a pass (that is the false green the standard forbids).
#     Since fleet-y2r0 this is UNCONDITIONAL: it fails even when OTHER changed paths selected suites, because a
#     partial gate that reports PASS for a path whose suite never ran is the same false green, one file wide;
#   * a suite whose own output leaks a not-found diagnostic is a FAILURE (fleet-twyga), even if it exited
#     0: an arm calling a nonexistent command/function never ran, reading as false coverage while reporting 0
#     failed. The gate fails the suite, quotes the diagnostic line, and keeps the gate red;
#   * suite output appears in the gate log when the suite finishes, not live: evidence is held in memory
#     precisely because a capture file can be truncated by a size limit or a full disk and then a diagnostic
#     past the truncation point is invisible (fleet-7lucc). Suite output is therefore bounded by the suite's
#     own SUITE_BOUND rather than by any cap the gate applies (capping would reintroduce the hole);
#   * the tiers are a strict SUBSET of the full gate: this script only ever runs suites that also run there;
#   * bounded: SUITE_BOUND per suite (default 240 s), so one hung suite cannot eat the slot;
#   * it reports how many suites it ran and why, so "0 suites" is visibly different from "all passed".
#
# Usage:  bash remote/fast-gate.sh [--base <rev>] [--all] [--list] [--suite <name>...]
#   default base: the merge-base of HEAD and origin/main (so a lane's whole branch is considered, not just
#   the last commit). --all runs every suite (equivalent to the full gate's suite loop).
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)   # the SCRIPT's repo: its own helpers, and the map fallback
# fleet-23rm: THE TREE UNDER TEST IS THE CALLER'S, NOT THIS SCRIPT'S. This used to be 'cd "$HERE"', so every
# git command below ran in the canonical ~/fleet whatever worktree asked. A lane could change bin/fleet and the
# selector would answer from a CLEAN checkout - which fleet-check then cached as a PASS against the LANE's sha.
# Measured, read-only: --list from /tmp and from a worktree with a changed file printed the SAME line,
# 'no changed files (base d29ad690) - nothing to run', and d29ad690 was the canonical's own HEAD. There is
# deliberately NO fallback to $HERE when the tree cannot be identified: a silent fallback to another repo IS
# the false green, so an unidentifiable tree is a loud exit 2 instead.
TREE=""
BASE=""; LIST=0; ALL=0; EXPLICIT=()
BOUND=${SUITE_BOUND:-240}
while [ $# -gt 0 ]; do
  case "$1" in
    --tree) TREE=${2:?--tree needs a directory}; shift 2 ;;
    --tree=*) TREE=${1#--tree=}; shift ;;
    --base) BASE=${2:?--base needs a rev}; shift 2 ;;
    --base=*) BASE=${1#--base=}; shift ;;
    --all) ALL=1; shift ;;
    --list) LIST=1; shift ;;
    --suite) EXPLICIT+=("${2:?--suite needs a name}"); shift 2 ;;
    --help|-h) echo "usage: fast-gate.sh [--tree <dir>] [--base <rev>] [--all] [--list] [--suite <name>...]"; exit 0 ;;
    *) echo "fast-gate: unknown argument $1" >&2; exit 2 ;;
  esac
done
[ -n "$TREE" ] || TREE=$PWD
cd "$TREE" 2>/dev/null || { echo "fast-gate: cannot enter the tree under test: $TREE" >&2; exit 2; }
if ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "fast-gate: the tree under test ($TREE) is not a git work tree - refusing to guess which repo to evaluate" >&2
  echo "fast-gate: pass --tree <dir>; fleet-check passes the worktree it was asked about" >&2
  exit 2
fi
# THE MAP BELONGS TO THE TREE UNDER TEST: a branch that adds a suite adds its mapping in the same commit, and a
# selector reading the canonical repo's map would silently ignore it - the same defect one layer down. $HERE's
# map stays the fallback for a tree that has none.
if [ -f remote/check-map.tsv ]; then MAP=$PWD/remote/check-map.tsv; else MAP=$HERE/remote/check-map.tsv; fi

# Check that the map is valid at load time (fleet-5vkn):
# Every suite named in check-map.tsv must exist on disk. A row that cannot resolve
# is a configuration error, not an unmapped-path gate result.
if [ -f "$MAP" ]; then
  map_load_errors=()
  while IFS=$'\t' read -r pat list _rest || [ -n "$pat" ]; do
    case "$pat" in ''|\#*) continue ;; esac
    case "$list" in
      *'#'*) map_load_errors+=("the check-map row for '$pat' has an INLINE comment; comments are whole lines beginning with '#'"); continue ;;
    esac
    list="${list#"${list%%[![:space:]]*}"}"; list="${list%"${list##*[![:space:]]}"}"
    if [ -z "$list" ]; then
      map_load_errors+=("the check-map row for '$pat' names no suite"); continue
    fi
    if [ "$list" = '<the suite itself>' ]; then
      continue
    fi
    case "$list" in
      *'<the suite itself>'*) map_load_errors+=("the check-map row for '$pat' mixes '<the suite itself>' with explicit suites; give one or the other"); continue ;;
    esac
    for n in $list; do
      if [ ! -f "tests/$n.test.sh" ]; then
        map_load_errors+=("the check-map row for '$pat' maps to '$n', but tests/$n.test.sh does not exist")
      fi
    done
  done < "$MAP"

  if [ ${#map_load_errors[@]} -gt 0 ]; then
    echo "fast-gate: FAIL - check-map configuration error in $MAP:" >&2
    printf '  %s\n' "${map_load_errors[@]}" >&2
    exit 1
  fi
fi

suites=()      # basenames (no .test.sh)
unmapped=()
map_errors=()
add() { for x in "$@"; do [ -n "$x" ] || continue; case " ${suites[*]-} " in *" $x "*) ;; *) suites+=("$x");; esac; done }

# fleet-zqyq3/etzjf: DECLARED AT TOP LEVEL so that EVERY path - --suite, --all, the clean tree, the refusal and
# the completed run - can evaluate them. Declared inside the changed-files branch they were merely UNSET
# elsewhere, which under set -u is 'unbound variable'. Note the expansion trap that made this worse once:
# "${a[@]-}" on an UNSET array yields ONE EMPTY WORD, so re-declaring an unset array that way invents a phantom
# element - the array must be DECLARED, not defaulted.
unmapped=(); unmapped_reason=(); unmapped_path=()
# fleet-rsodb: certifiable is a claim about EXECUTION, not about selection. "selected" is not "ran": a suite can be
# selected and then SKIP (its file gone at run time - the loop prints SKIP and continues without counting it) or
# the run may never have happened at all. The run's own counters are the only honest source, so the manifest
# carries them. AND WHEN THERE WAS NO RUN, certifiable IS ABSENT RATHER THAN false, because "nothing was selected"
# and "nothing ran" are two different facts and one boolean cannot hold both - the same lesson as the exclusion
# reason: when two states share a value the reader cannot tell them apart, and the reader is who this is for.
RUN_MODE=not_run; RUN_RAN=""; RUN_RC=""

# fleet-y558r: THE SELECTION MANIFEST. The gate already knows what it selected and what it refused, and
# what it refused WITH WHAT REASON - it simply never wrote it down, so every consumer downstream had to infer
# the selection from the log or guess it from file stems. This emits one JSON line on stdout (so the harness
# that captures the log persists it for free) on EVERY exit path, including the refusals, because the reasons
# matter most exactly where the gate refuses. Never fatal: a manifest that cannot be built must not break a gate.
emit_manifest() {
  local repo tree exec_json="" cert=false
  # certifiable is ALWAYS emitted, because on every exit path the answer is DETERMINATE: either the run's own
  # counters decide it, or exclusions exist, or nothing was selected. What is NOT always known is how many suites
  # executed, so 'executed' is omitted wherever it was never measured - a zero there would be an assertion.
  if [ "$RUN_MODE" = run ]; then
    if [ ${#unmapped[@]} -eq 0 ] && [ "${RUN_RAN:-0}" -gt 0 ] && [ "${RUN_RC:-1}" -eq 0 ]; then cert=true; fi
    exec_json=",\"executed\":${RUN_RAN:-0},\"certifiable\":$cert"
  else
    exec_json=",\"certifiable\":false"
  fi
  repo=$(git rev-parse --show-toplevel 2>/dev/null || printf '%s' "$PWD")
  tree=$(git rev-parse 'HEAD^{tree}' 2>/dev/null || printf '')
  printf 'fast-gate: manifest: %s\n' "$(jq -nc \
    --arg repo "$repo" --arg tree "$tree" --arg base "${BASE:-}" \
    --argjson sel "$(printf '%s\n' "${suites[@]-}" | jq -R . | jq -sc 'map(select(length>0))')" \
    --argjson exc "$(i=0; while [ $i -lt ${#unmapped[@]} ]; do printf '%s\t%s\n' "${unmapped_path[$i]:-}" "${unmapped_reason[$i]:-}"; i=$((i+1)); done | jq -Rsc 'split("\n")|map(select(length>0))|map(split("\t")|{path:.[0],reason:(.[1]//"")})')" \
    '{version:1,repo:$repo,tree:$tree,base:$base,selected:$sel,excluded:$exc'''"$exec_json"'''}')" || true
}
if [ ${#EXPLICIT[@]} -gt 0 ]; then
  add "${EXPLICIT[@]}"
elif [ "$ALL" = 1 ]; then
  for f in tests/*.test.sh; do [ -f "$f" ] || continue; add "$(basename "$f" .test.sh)"; done
else
  # Changed files: the whole branch when a base is resolvable, else the working tree.
  if [ -z "$BASE" ]; then
    BASE=$(git merge-base HEAD origin/main 2>/dev/null) || BASE=""
    [ -n "$BASE" ] || BASE=$(git rev-parse HEAD 2>/dev/null) || BASE=""
  fi
  changed=$(
    { [ -n "$BASE" ] && git diff --name-only "$BASE"..HEAD 2>/dev/null
      git diff --name-only HEAD 2>/dev/null            # uncommitted work counts too
      git ls-files --others --exclude-standard 2>/dev/null
    } | sort -u | grep -v '^$'
  )
  if [ -z "$changed" ]; then echo "fast-gate: no changed files (base ${BASE:0:8}) - nothing to run"; emit_manifest; exit 0; fi

  while IFS= read -r f; do
    [ -n "$f" ] || continue
    # A changed SUITE runs itself: it is the file under test.
    case "$f" in
      tests/*.test.sh) add "$(basename "$f" .test.sh)"; continue ;;
    esac
    # THE ROW FORMAT, DEFINED HERE AND IN remote/check-map.tsv (fleet-y2r0). TAB-separated fields:
    #   field 1   a shell glob matched against the changed path (a case pattern, so * crosses /)
    #   field 2   the suites to run, as SPACE-separated basenames - or exactly '<the suite itself>' alone,
    #             meaning 'run the changed file as its own suite'
    #   field 3+  ignored
    # Comments are WHOLE LINES beginning with '#'; an inline '#' is not part of the format.
    # THREE defects lived in this loop because the row was never defined: (1) the placeholder beat an explicit
    # row, because both match inside tests/; (2) a trailing comment became part of a suite name, because 'read'
    # takes the whole rest of the line; (3) a SPACE-separated list was concatenated into one name, because a
    # patch stripped every space. Each was patched in turn and the next appeared. So the format is DEFINED and
    # anything that does not fit it FAILS CLOSED - a malformed row is reported unmapped, and an unmapped path
    # fails the gate loudly. A fourth special case would have fixed the third symptom and hidden the class.
    hit=()
    bad=()
    while IFS=$'\t' read -r pat list _rest; do
      case "$pat" in ''|\#*) continue ;; esac
      # shellcheck disable=SC2254
      case "$f" in $pat) ;; *) continue ;; esac
      case "$list" in
        *'#'*) bad+=("$f: the check-map row for '$pat' has an INLINE comment; comments are whole lines beginning with '#'"); continue ;;
      esac
      list="${list#"${list%%[![:space:]]*}"}"; list="${list%"${list##*[![:space:]]}"}"
      if [ -z "$list" ]; then
        bad+=("$f: the check-map row for '$pat' names no suite"); continue
      fi
      if [ "$list" = '<the suite itself>' ]; then
        hit+=("$(basename "$f" .test.sh 2>/dev/null)"); continue
      fi
      case "$list" in
        *'<the suite itself>'*) bad+=("$f: the check-map row for '$pat' mixes '<the suite itself>' with explicit suites; give one or the other"); continue ;;
      esac
      for n in $list; do hit+=("$n"); done
    done < "$MAP"
    if [ ${#bad[@]} -gt 0 ]; then
      map_errors+=("${bad[@]}"); continue
    fi
    if [ ${#hit[@]} -gt 0 ]; then
      # A ROW MAY ONLY NAME SUITES THAT EXIST (fleet-y2r0). This is the keystone: it turns the concatenation
      # defect from a silent pass into a failure, and it is the very property this bead's own test asserts -
      # a gate that selects a suite which is not there SKIPS it and still reports success.
      for n in "${hit[@]}"; do
        if [ ! -f "tests/$n.test.sh" ]; then
          map_errors+=("$f: the check-map maps it to '$n', but tests/$n.test.sh does not exist")
        else
          add "$n"
        fi
      done
    else
      # tooling that has no suite yet: say so rather than pretending it is covered
      unmapped+=("$f")
      unmapped_reason+=("no row in remote/check-map.tsv matches this path"); unmapped_path+=("$f")
    fi
  done <<< "$changed"
fi


if [ "$LIST" = 1 ]; then printf '%s\n' "${suites[@]-}" | sed '/^$/d'; exit 0; fi

# A check-map row that cannot resolve or is malformed is a configuration error, not an unmapped path (fleet-5vkn).
if [ ${#map_errors[@]} -gt 0 ]; then
  echo "fast-gate: FAIL - check-map configuration error:" >&2
  printf '  %s\n' "${map_errors[@]}" >&2
  exit 1
fi

# fleet-y2r0: AN UNMAPPED PATH IS ALWAYS A FAILURE, not only when nothing else was selected. This check used
# to live INSIDE the 'suites is empty' branch below, so a change set where ONE path mapped and another did not
# exited 0 and printed PASS - measured: with alpha/beta/fleet-test-root selected and README.md unmatched, rc
# was 0 and the unmapped entry was never printed. That is the false green this script's own header forbids, and
# it is how a row can be added, be skipped, and the gate still report success. The check now runs first.
if [ ${#unmapped[@]} -gt 0 ]; then
    echo "fast-gate: FAIL - no suite maps to the changed file(s):" >&2
    printf '  %s\n' "${unmapped[@]}" >&2
    echo "fast-gate: add a line to remote/check-map.tsv (and a suite, if the behaviour is untested), or run" >&2
    echo "fast-gate: the full gate deliberately with 'fleet-check --full'. A gate that runs nothing is not a pass." >&2
    emit_manifest
    exit 1
  fi
if [ ${#suites[@]} -eq 0 ]; then
  echo "fast-gate: PASS (0 suites affected)"
  emit_manifest
  exit 0
fi

rc=0; ran=0; failed=()
# fleet-fbap: ONE ROOT TOLD RATHER THAN INFERRED. Suites learn their root by sourcing tests/lib/root.sh, and
# that file takes this value whenever it is set. $PWD is the pinned tree here (this script cd'd into $TREE
# above), and it is the same tree the selector evaluated a moment ago, so the root the suites use and the root
# this gate read are the same value BY CONSTRUCTION rather than by two derivations agreeing. Suites still
# infer when nothing sets this, which is why migrating them is a separate, opportunistic change.
export FLEET_TEST_ROOT="$PWD"
for s in "${suites[@]}"; do
  f="tests/$s.test.sh"
  if [ ! -f "$f" ]; then echo "fast-gate: SKIP $s (no such suite)"; continue; fi
  ran=$((ran+1))
  echo "== $f"
  start=$(date +%s)
  out=$(timeout -k 15 "$BOUND" bash "$f" 2>&1); suite_rc=$?
  [ -z "$out" ] || printf '%s\n' "$out"
  suite_failed=0
  if [ "$suite_rc" -ne 0 ]; then
    suite_failed=1
    rc=1
  fi
  if matched_diag=$(grep -E -m 1 "line [0-9]+: [^ ]+: (command not found|not found)|: [0-9]+: [^ ]+: not found" <<<"$out"); then
    echo "fast-gate: FAIL - $s leaked a not-found diagnostic while reporting its own result: $matched_diag"
    suite_failed=1
    rc=1
  else
    grep_rc=$?
    if [ "$grep_rc" -ne 1 ]; then
      echo "fast-gate: FAIL - $s output capture could not be scanned (grep exit $grep_rc)"
      suite_failed=1
      rc=1
    fi
  fi
  if [ "$suite_failed" -eq 1 ]; then
    failed+=("$s")
  fi
  echo "-- $s finished in $(( $(date +%s) - start ))s"
done
# The unmapped case used to be a NOTE here, after the suites ran, with rc left at 0 - so a lane could add a
# map row that was skipped and watch the gate stay green. It is now a hard failure above, before anything runs,
# and this block is gone rather than left behind a message that would never print (fleet-y2r0).
if [ $rc -eq 0 ]; then
  # Count ITEMS, not separators (fleet-lfo14): `changed` is a newline-joined list with NO trailing newline, so
  # `printf '%s' ... | wc -l` counted the gaps between paths - one changed path printed "0 changed path(s)" and
  # N paths printed "N-1". That is a number published beside a coverage block which names the changed file,
  # disagreeing with it and with nothing to arbitrate between them. awk counts non-empty lines, so the count
  # matches the list however the list happens to be terminated.
  echo "fast-gate: PASS ($ran suite(s) for $(printf '%s\n' "${changed:-explicit}" | awk 'NF{n++} END{print n+0}') changed path(s))"
else
  echo "fast-gate: FAIL (${failed[*]})"
fi
RUN_MODE=run; RUN_RAN=$ran; RUN_RC=$rc
emit_manifest
exit $rc

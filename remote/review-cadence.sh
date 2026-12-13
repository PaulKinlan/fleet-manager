#!/usr/bin/env bash
# review-cadence.sh — the MECHANICAL half of "how do we run the regular agent-factory reviews?" (Paul's ask 2).
#
# It reviews nothing itself. It finds the work that is DONE and not yet reviewed, puts it in FRONT OF SOMEBODY
# as beads, and escalates what nobody addresses. The actual review is the `reviewer` role (roles/reviewer.md):
# one lane per branch before landing, or one lane per row of the sweep bead after landing. Design work goes to
# `architect` (roles/architect.md) / `designer` (roles/designer.md).
#
#   review-cadence.sh --daily     landed changes with no `reviewed` label + findings nobody touched -> ONE bead
#                                 labelled `review-sweep` for the coord, who routes the reviewer lanes.
#   review-cadence.sh --weekly    a pass over the week's landings AS A WHOLE -> ONE bead `review-weekly`.
#   review-cadence.sh --monthly   an architecture pass -> ONE bead `architecture-pass` for the `architect` role.
#   review-cadence.sh --print     collect and print, write nothing (for a coord, a human, or a test).
#
# Installed cadence, no new scheduler: remote/sync-canonical.sh (every 5 min on project VMs) and
# remote/hub-tick.sh (every 15 min on the hub) call these behind stamps, the same pattern as branch-triage.sh.
# Every product is a BEAD, so it has an owner, an age and a place on the dashboard; the coord gets one line.
# Policy, including escalation: docs/reviews.md. History this is written against: fleet-clou - a full factory
# audit produced 37 findings and 0 beads, because a report nobody triages is not work.
set -uo pipefail
source "$HOME/.fleet/env" 2>/dev/null
FLEET_BEADS=$(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?FLEET_BEADS=["\x27]?([a-z]+).*/\2/p' "$HOME/.fleet/local.conf" 2>/dev/null | tail -1)
VM=${FLEET_VM:-$(hostname -s)}
P=$(cat "$HOME/.fleet/project" 2>/dev/null); [ -n "$P" ] || P=${FLEET_PROJECT:-$VM}
D=$(cat "$HOME/.fleet/default-branch" 2>/dev/null || echo main)
# The hub has no ~/<project> checkout: its own repo (and its own beads DB) is ~/fleet. A project VM's is
# always ~/<project>. So every bd call below runs in the repo that owns the beads DB being swept.
REPO="$HOME/$P"; git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || REPO="$HOME/fleet"

# ---------- the verdict vocabulary (fleet-fudl) ----------
# ONE home for the words that count as a review verdict, shared with bin/fleet-land-message. This file used to
# hardcode PASS|OK|HOLDS; the landing helper hardcoded PASS|OK|FAIL|BLOCK; reviewer lanes were told to write
# APPROVE. Three answers to one question is what made a real review invisible to one tool and visible to
# another. Add words in bin/fleet-verdict-words.sh, never here.
FLEET_VERDICT_LIB=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../bin/fleet-verdict-words.sh
if [ -r "$FLEET_VERDICT_LIB" ]; then . "$FLEET_VERDICT_LIB"
else echo "review-cadence: cannot read the shared verdict vocabulary at $FLEET_VERDICT_LIB - refusing to guess what a verdict is" >&2; exit 3; fi
# The landed-record line our own merger lanes write ("MERGED <sha> (<bead>) REVIEW: PASS") is narrower on
# purpose: HOLDS in that position is ordinary English ("REVIEW: HOLDS pending review"), and a false positive
# HIDES an unreviewed landing - the one error this script must never make. VERDICT:-prefixed lines, which are
# unambiguous, take the full shared vocabulary.
MERGER_NOTE_VERDICT_WORDS='PASS|OK'
# fleet-pfiq(b): the PIN PREFIXES that bind a sha to a verdict line or block - ONE home for the four sites
# below (3a single-line, 3b awk block, 3c compound fallback). New in this change: a BEAD-ID-SHAPED token
# before the sha, because "Delta: fleet-u3rn 9cc257a3d (remote/lanes.sh: +18/-7)" is what this fleet's
# reviewers actually write, and the sweep reported exactly those two LANDED, PASS-verdicted landings as
# unreviewed (fleet-pfiq reproduction, pairs 4 and 5). A hyphenated id is an attribution, not prose; plain
# prose before a sha ("landing <sha> on main") still pins nothing, because the token before the sha must
# carry a hyphen and match the id shape. The awk copy (3b) spells the 3-5 char id tail out long-hand:
# mawk cannot compile interval quantifiers.
PIN_PREFIX_RE='(\.\.|@[[:space:]]*|(commit|tip|sha):?[[:space:]]+|frozen sha[[:space:]]+|[a-z0-9][a-z0-9_-]*-[a-z0-9][a-z0-9][a-z0-9]([a-z0-9][a-z0-9])?[[:space:]]+)'
# No repo means no landings AND no beads: there is nothing to sweep, and exiting 0 with no output would read as
# "clean" to whatever called this (the third instance of the could-not-look/found-nothing confusion in this
# script; the other two are the missing ref and the unreadable beads DB below).
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || {
  echo "review-cadence: no git repo to sweep at $HOME/$P or $HOME/fleet (FLEET_PROJECT=$P on $VM): nothing measured, no sweep written" >&2
  exit 3; }
cd "$REPO" || exit 3
P=$(basename "$REPO")
MODE=${1:--daily}; [ "${2:-}" = --print ] && MODE="$MODE --print"
case "$MODE" in "--print --daily"|"--print --weekly"|"--print --monthly") MODE=${MODE#--print };; esac
[ "$MODE" = --print ] && MODE="--daily --print"   # bare --print = inspect the daily pass
STALE_DAYS=${FLEET_REVIEW_STALE_DAYS:-3}     # a LANDED change unreviewed this long is OVERDUE
FINDING_DAYS=${FLEET_FINDING_STALE_DAYS:-3}  # a review-finding bead untouched this long is unaddressed
FRESH_SECS=3600                              # a landing this recent is probably mid-review: not a defect yet
# WHICH REF the landings are read from. refs/remotes/origin/$D is the fleet-wide truth; if it is missing (a
# fresh clone with no remote, a fetch that never ran) fall back to the local branch and SAY so, because a
# missing ref reads exactly like "nothing landed" and would report a clean sweep that measured nothing.
REF="refs/remotes/origin/$D"
if ! timeout 60 git rev-parse --verify -q "$REF" >/dev/null; then
  if timeout 60 git rev-parse --verify -q "refs/heads/$D" >/dev/null; then REF="refs/heads/$D"; REF_NOTE=" (local $D: no origin/$D here)"
  else
    echo "review-cadence: neither origin/$D nor $D exists in $REPO - cannot tell what landed; no sweep written" >&2
    [ "${1:-}" = --print ] || [ "${2:-}" = --print ] || true
    exit 3
  fi
else REF_NOTE=""; fi
WINDOW=${FLEET_REVIEW_WINDOW:-14 days ago}   # how far back --daily reaches
ROW_CAP=25                                   # rows shown in the bead; the rest are counted, not hidden
now=$(date +%s)
say() { echo "$*"; }

# ---------- one beads dump, read by everything below -------------------------
# `bd show` per id costs seconds; the daily sweep needs every bead anyway. One bounded dump: labels,
# updated_at, priority, title. If it fails we still report the landings (the git half needs no beads) and say
# plainly that label/finding state is UNKNOWN rather than guessing it.
DUMP=""; dump_ok=0
declare -g -A BEAD_EXISTS_MAP
declare -g -A BEAD_LABELS_MAP

load_beads() {
  [ "$dump_ok" = 1 ] && return 0
  DUMP=$(timeout 180 bd list --status all --all --limit 0 --json 2>/dev/null) || DUMP=""
  if [ -n "$DUMP" ] && jq -e 'type=="array"' >/dev/null 2>&1 <<<"$DUMP"; then
    dump_ok=1
    BEAD_EXISTS_MAP=()
    BEAD_LABELS_MAP=()
    while IFS='|' read -r b_id b_labels; do
      [ -n "$b_id" ] || continue
      BEAD_EXISTS_MAP["$b_id"]=1
      BEAD_LABELS_MAP["$b_id"]="$b_labels"
    done < <(jq -r '.[] | "\(.id)|\((.labels // []) | join(","))"' <<<"$DUMP" 2>/dev/null || true)
  else
    DUMP=""
    dump_ok=0
  fi
}
bead_field() {  # <id> <jq field> — a SCALAR field from the dump
  load_beads; [ "$dump_ok" = 1 ] || return 1
  jq -r --arg id "$1" --arg f "$2" '.[] | select(.id==$id) | (.[$f] // empty)' <<<"$DUMP" 2>/dev/null | head -1
}
bead_exists() {
  load_beads; [ "$dump_ok" = 1 ] || return 1
  [ -n "${BEAD_EXISTS_MAP["$1"]+x}" ]
}
bead_labels() {  # <id> -> comma-joined labels
  load_beads; [ "$dump_ok" = 1 ] || return 1
  printf '%s' "${BEAD_LABELS_MAP["$1"]:-}"
}
has_reviewed_label() {  # <id...> -> 0 if ANY of them carries `reviewed`
  local id; for id in "$@"; do
    case ",$(bead_labels "$id")," in *,reviewed,*) return 0;; esac
  done
  return 1
}

# Cache for bead comments: id -> json string
declare -g -A BEAD_COMMENTS_CACHE
# Why a second map exists (fleet-lu6z): a FAILED read used to be cached in the value map as an empty list, and
# an empty list is indistinguishable there from "this bead has no comments" - the caller reads it as "no
# verdict covers this landing", so a landing that WAS reviewed is re-listed as unreviewed and a reviewer is
# spawned for it. A read failure is therefore recorded HERE, never in the value map, and never cached at all.
declare -g -A BEAD_COMMENTS_ERROR
# UNKNOWN STATE TRAVELS IN-BAND, NOT IN A FILE (fleet-lu6z review round 3). The previous rounds recorded it in a
# temp file and then tried to detect a failed recording with a sentinel plus an appendability probe. The review
# killed that design three times over, correctly: a full filesystem loses BOTH the append and the sentinel;
# `printf '' >> file` proves the file OPENS but writes no bytes, so it passes on a full disk; a file that becomes
# write-only passes the probe and then defeats the read-back; and two runs sharing an explicit path truncate each
# other. Every one of those is a SECOND write whose failure mode is the very thing being recorded - so the
# mechanism is deleted rather than patched.
# What replaces it: the collector that decides coverage already returns 2 when a bead's review state cannot be
# READ and already names the bead on stderr. It now also accumulates those ids, and `landed_rows` emits them as a
# marker line IN THE SAME STDOUT STREAM as the rows it already produces, returning non-zero as a cross-check. One
# channel: if the rows arrive the marker cannot have failed separately from them - no path, no truncation, no
# concurrency, nothing to clean up. THE ROWS GO OUT WITH THE MARKER (review P1, round 4): the marker used to
# REPLACE them, so a landing that was demonstrably unreviewed was thrown away whenever a DIFFERENT bead's comments
# could not be read, and both callers now strip the marker BEFORE counting it. The marker always names at least one
# bead, so "UNKNOWN without a name" cannot be produced by this collector; daily() keeps a fail-closed branch for it
# as defence in depth against a future edit, and there is deliberately no env seam to reach it (round 4: a seam is
# a production toggle, and an inherited variable must not be able to suppress the ids).
UNKNOWN_UNNAMED=0
UNK_IDS=""
BEAD_COMMENTS_TIMEOUT=${BEAD_COMMENTS_TIMEOUT:-15}

# fetch_bead_comments <bead> -> 0 comments are in the cache; 1 could NOT be read (state UNKNOWN, and UNKNOWN
# is not "no comments"). One bounded retry: the usual failure is transient Dolt lock contention.
fetch_bead_comments() {
  local id=$1 attempt out rc err
  [ -n "${BEAD_COMMENTS_CACHE["$id"]+x}" ] && return 0
  # A bead that already failed in THIS run is not retried for the next landing on the same bead: each attempt
  # can cost the bound twice, so a report that hits several unreadable beads would otherwise spend minutes
  # before it can report anything at all (review P2).
  [ -n "${BEAD_COMMENTS_ERROR["$id"]+x}" ] && return 1
  for attempt in 1 2; do
    out=$(timeout "$BEAD_COMMENTS_TIMEOUT" bd comments "$id" --json 2>&1); rc=$?
    # stderr is CAPTURED rather than discarded: it is the only evidence of which failure happened.
    # SLURP and count: `jq -e 'type == "array"'` takes its status from the LAST document, so an error object
    # followed by `[]` passed validation and was cached as a successful read (review P1-2). Exactly ONE
    # top-level document, and it must be an array.
    if [ "$rc" -eq 0 ] && jq -s -e 'length == 1 and (.[0] | type == "array")' >/dev/null 2>&1 <<<"$out"; then
      BEAD_COMMENTS_CACHE["$id"]="$out"
      unset 'BEAD_COMMENTS_ERROR[$id]' 2>/dev/null || true
      return 0
    fi
    err=$(printf '%s' "$out" | head -1 | cut -c1-120)
    case "$rc" in
      124|137|143) BEAD_COMMENTS_ERROR["$id"]="bd comments timed out after ${BEAD_COMMENTS_TIMEOUT}s" ;;
      0)           BEAD_COMMENTS_ERROR["$id"]="bd comments returned something that is not a JSON array: ${err}" ;;
      *)           BEAD_COMMENTS_ERROR["$id"]="bd comments failed (rc=$rc): ${err}" ;;
    esac
    [ "$attempt" = 1 ] && sleep 1
  done
  return 1
}

comment_text_covers_sha() {
  local json=$1 s7=$2
  [ -n "$s7" ] || return 1
  local count i
  count=$(jq '. | length' <<<"$json" 2>/dev/null || echo 0)
  for (( i=0; i<count; i++ )); do
    local text
    text=$(jq -r ".[$i].text // empty" <<<"$json" 2>/dev/null)
    [ -n "$text" ] || continue

    if ! grep -qiF "$s7" <<<"$text"; then
      continue
    fi

    # Meta-introduction vocabulary (one definition, used by 3a/3b/3c): a line that INTRODUCES a
    # pattern/template makes every later VERDICT line a quotation, not a verdict (fleet-ao5z mechanism c).
    # The shape qualifier is what keeps ordinary prose out: a meta word only counts on an
    # introduction-shaped line (ends with ':' - "the pattern a reviewer would paste is:" - or says
    # as follows/follows below), because fleet prose uses these words constantly ("a command that targets
    # a pattern...", "does NOT quote branch-tip PASS", "not yet merged"). A NARROW verdict-absence
    # statement also sets it ("VERDICT MISSING as of ..."), and a meta word followed by a VERDICT token on
    # the SAME line is a single-line template.
    local meta_words='pattern|template|paste|like this|as follows|expected verdict|no verdict|would (be|paste|write|print)|should (phrase|write|use)|contains the line|quote[sd]?|verbatim|copy this|verdict (block|comment|line)'
    local meta_re="($meta_words)"
    local intro_shape_re='(:[[:space:]>*_]*$|as follows|follows below|shown below)'
    # NOTE: absence_flag_re is also evaluated by awk (3b) - mawk cannot compile interval quantifiers
    # (.{0,40}), and [^\n] means different things to grep and awk -v, so both stay out of the shared regexes.
    local absence_flag_re='(verdict.*(missing|absent|unwritten)|no verdict (yet|for|on|was|has|is)|not yet (written|posted|recorded))'
    local meta_pre_verdict_re="($meta_words).{0,120}VERDICT[[:space:]*#_]*:"

    # 0. A comment that SAYS its verdict is absent is never positive evidence, even when it QUOTES the
    # verdict pattern to say so (fleet-ao5z mechanism c, demonstrated on fleet-03i). But prose in a real
    # review comment also mentions verdicts ("never print another tree's verdict" - fleet-agl1), so the
    # absence check only bites when the comment carries NO affirmative verdict line (a VERDICT: PASS|OK|HOLDS
    # token not negated on its own line).
    if grep -qiE '(no|not|never|without|absent|missing|unwritten|pending|awaiting).{0,80}verdict|verdict.{0,60}(missing|absent|not yet|unwritten|pending|awaiting)' <<<"$text"; then
      local affirmative=0 aline
      while IFS= read -r aline; do
        grep -qiE "VERDICT[[:space:]*#_]*:[[:space:]*#_]*($FLEET_VERDICT_POSITIVE_WORDS)([^a-zA-Z]|$)" <<<"$aline" || continue
        # negated/quoted on its own line - but "no findings -> VERDICT: PASS" negates the FINDINGS, not the verdict
        if grep -qiE '(no|not|never|without|absent|missing|unwritten|pending|awaiting|should|must|would|quote[sd]?|contains|example|demonstrate[sd]?).{0,80}VERDICT[[:space:]*#_]*:' <<<"$aline" \
          && ! grep -qiE '(no|not|never|without|absent|missing)[[:space:][:punct:]]+(findings?|blockers?|issues?|nits?|problems?)[^;]{0,60}VERDICT' <<<"$aline"; then
          continue
        fi
        affirmative=1; break
      done <<<"$text"
      [ "$affirmative" = 1 ] || continue
    fi

    # 1. Documented skip mentioning this SHA (e.g. "401183da8 ... is skipped", "skip 401183da8")
    # Must NOT match a failing review note that happens to mention "skipped"
    local skip_lines
    skip_lines=$(tr ';|' '\n\n' <<<"$text" | grep -iF "$s7" | grep -iE "(skip|skipped)" | grep -ivE "^[[:space:]]*MERGED:?[[:space:]]+" || true)
    if [ -n "$skip_lines" ]; then
      while IFS= read -r sline; do
        [ -n "$sline" ] || continue
        if grep -qiE '(FAIL|BLOCK|no[[:space:]]+PASS|not[[:space:]]+PASS|did[[:space:]]*n.?t[[:space:]]+PASS)' <<<"$sline"; then
          continue
        fi
        if grep -qiE "($s7.*(skip|skipped)|(skip|skipped).*$s7)" <<<"$sline"; then
          return 0
        fi
      done <<<"$skip_lines"
    fi

    # 2. Merger landing note for this SHA with positive REVIEW token and no FAIL/BLOCK
    # Handles both multi-line and single-line note separators (; or |)
    local merged_records
    merged_records=$(tr ';|\n' '\n\n\n' <<<"$text" | grep -iE "^[[:space:]]*MERGED:?[[:space:]]+.*$s7" || true)
    if [ -n "$merged_records" ]; then
      while IFS= read -r mline; do
        [ -n "$mline" ] || continue
        if grep -qiE 'REVIEW:[[:space:]*#_]*' <<<"$mline"; then
          # Extract from the FIRST REVIEW: occurrence (non-greedy)
          local rsection="${mline#*[rR][eE][vV][iI][eE][wW]:}"
          rsection=$(sed -E 's/^[[:space:]*#_]*//' <<<"$rsection")
          # The merger's own record line: PASS|OK only (see MERGER_NOTE_VERDICT_WORDS) - "REVIEW: HOLDS pending
          # review" is English, and covering it would HIDE an unreviewed landing.
          if grep -qiE "^[[:space:]]*(cross-family[[:space:]]+)?($MERGER_NOTE_VERDICT_WORDS)" <<<"$rsection" && ! grep -qiE '(FAIL|BLOCK|no[[:space:]]+PASS|not[[:space:]]+PASS)' <<<"$rsection"; then
            return 0
          fi
        fi
      done <<<"$merged_records"
    fi

    # 3a. Single line binding SHA and positive review verdict (non-MERGED)
    # e.g. "landing(s) ... $s7 ... REVIEW PASS", "VERDICT: PASS @$s7", "Delta: ... ..$s7 VERDICT: PASS"
    local sha_lines
    sha_lines=$(tr ';|' '\n\n' <<<"$text" | grep -iF "$s7" | grep -ivE "^[[:space:]]*MERGED:?[[:space:]]+" || true)
    if [ -n "$sha_lines" ]; then
      while IFS= read -r sline; do
        [ -n "$sline" ] || continue
        if grep -qiE '(FAIL|BLOCK|no[[:space:]]+PASS|not[[:space:]]+PASS|did[[:space:]]*n.?t[[:space:]]+PASS)' <<<"$sline"; then
          continue
        fi
        # a single-line template ("The pattern a reviewer would paste is: VERDICT: PASS Delta: mb..<sha>")
        # carries no review, however much it looks like one
        if grep -qiE "$meta_pre_verdict_re" <<<"$sline"; then
          continue
        fi
        if grep -qE "${s7}[0-9a-f]*\.\." <<<"$sline" && ! grep -qE "(\.\.|@[[:space:]]*)${s7}" <<<"$sline"; then
          continue
        fi
        if ! grep -qiE "(VERDICT:[[:space:]*#_]*($FLEET_VERDICT_POSITIVE_WORDS)|\"REVIEW PASS\"|REVIEW PASS|landing\(s\)[^;\n]*.*REVIEW[[:space:]]+($MERGER_NOTE_VERDICT_WORDS))" <<<"$sline"; then
          continue
        fi
        # fleet-20s1 (a): cut Notes:/Findings:/Gate: from sline before checking for pin
        local sline_cut
        sline_cut=$(sed -E 's/(Notes?|Findings?|Gate):.*//I' <<<"$sline")
        if grep -qiE "VERDICT:[[:space:]*#_]*($FLEET_VERDICT_POSITIVE_WORDS)" <<<"$sline"; then
          if grep -qE "${PIN_PREFIX_RE}${s7}" <<<"$sline_cut" && ! grep -qE "${s7}[0-9a-f]*\.\." <<<"$sline_cut"; then
            return 0
          fi
          continue
        fi
        if grep -qiE "landing\(s\)[^;\n]*.*REVIEW[[:space:]]+($MERGER_NOTE_VERDICT_WORDS)|\"REVIEW PASS\"|REVIEW PASS" <<<"$sline"; then
          if grep -qE "${PIN_PREFIX_RE}${s7}" <<<"$sline_cut" && ! grep -qE "${s7}[0-9a-f]*\.\." <<<"$sline_cut"; then
            return 0
          fi
          continue
        fi
      done <<<"$sha_lines"
    fi

    # 3b. Reviewer verdict block (record) binding positive VERDICT to this SHA in the same block
    # Pins SHA to binding line (Delta: ..sha, @sha, (commit|tip|sha): sha, frozen sha sha)
    # Rejects SHA used as range base (sha.., prefix-aware) or mentioned in a Notes/Findings/Gate line
    # (including bulleted/numbered/mid-line forms), and any VERDICT line inside a QUOTED pattern/template:
    # once a line introduces a pattern (see meta_words above), every later VERDICT line in the comment is
    # showing the pattern, not giving a verdict (fleet-ao5z mechanism c, fleet-03i). The flag is sticky and
    # never resets - the wrong direction here hides unreviewed work; a missed real verdict only re-lists
    # the landing.
    # Portable awk (POSIX / mawk / gawk): tolower() everywhere, not gawk-only IGNORECASE, and no interval
    # quantifiers (mawk panics recompiling those). The token must END at a non-letter, exactly as
    # fleet_verdict_token_of requires - without it "VERDICT: passing" (a word that merely starts with a
    # verdict) covered a landing here while bin/fleet-land-message called the same token unparseable. The two
    # tools reading one vocabulary must agree on what a token is, not just on which words exist.
    if awk -v s7="$s7" -v poswords="$FLEET_VERDICT_POSITIVE_LOWER" -v meta_re="$meta_re" -v intro_shape_re="$intro_shape_re" -v absence_flag_re="$absence_flag_re" '
      { l = tolower($0)
        p1 = ("[.][.]" s7); p2 = ("@[[:space:]]*" s7); p3 = ("(commit|tip|sha):?[[:space:]]+" s7)
        p4 = ("frozen sha[[:space:]]+" s7); pbase = (s7 "[0-9a-f]*[.][.]")
        # p5 (fleet-pfiq b): a bead-id-shaped token before the sha - "Delta: fleet-u3rn 9cc257a3d" -
        # spelled without interval quantifiers (mawk): id head, hyphen, 3-to-5 char tail, then space.
        p5 = ("[a-z0-9][a-z0-9_-]*-[a-z0-9][a-z0-9][a-z0-9]([a-z0-9][a-z0-9])?[[:space:]]+" s7)
        any_pin = "([.][.][0-9a-f]{7}|@[[:space:]]*[0-9a-f]{7}|(commit|tip|sha):?[[:space:]]+[0-9a-f]{7})"

        if (l ~ /^[ \t]*$/) {
          if (!quoted && verdict != "" && verdict ~ ("^(" poswords ")([^a-z]|$)") && block_has_sha) { found=1; exit }
          verdict = ""; block_has_sha = 0; in_notes = 0; pre_has_sha = 0
          next
        }

        if (l ~ /^[ \t*#_]*verdict[*_]*:/) {
          if (prev_meta_bare) { quoted = 1 }
          prev_meta_bare = 0
          if (!quoted) {
            if (verdict != "" && verdict ~ ("^(" poswords ")([^a-z]|$)") && block_has_sha) { found=1; exit }
            vline = l
            sub(/^[ \t*#_]*verdict[*_]*:[ \t*#_]*/, "", vline)
            split(vline, varr, /[ \t]/)
            verdict = varr[1]
            block_has_sha = 0
            in_notes = 0

            # Cut notes/findings/gate from verdict line itself (fleet-20s1 b)
            vlcut = l
            sub(/(notes?|findings?|gate):.*$/, "", vlcut)
            if ((vlcut ~ p1 || vlcut ~ p2 || vlcut ~ p3 || vlcut ~ p4 || vlcut ~ p5) && !(vlcut ~ pbase)) {
              block_has_sha = 1
            } else if (pre_has_sha) {
              block_has_sha = 1
            }
            pre_has_sha = 0
          }
          next
        }

        # Check absence flag, excluding negated absence (fleet-7yqn)
        if (l ~ absence_flag_re && l !~ /(not|no longer|never|isn.?t|wasn.?t)[[:space:]]+(missing|absent|unwritten)/) {
          quoted = 1
        }
        if ((l ~ meta_re) && (l ~ intro_shape_re)) {
          quoted = 1
        }
        # Bare meta phrase without colon (fleet-ld0p): when a line is a meta phrase and the next
        # line begins with VERDICT:. Avoid matching ordinary prose like "Context: a command that targets a pattern..."
        if (l ~ meta_re && l !~ /^[ \t*#_]*(context|reproduced|gate|delta|notes?|findings?):/ && l !~ intro_shape_re) {
          prev_meta_bare = 1
        } else {
          prev_meta_bare = 0
        }

        if (verdict == "") {
          # Only an explicit Delta: line before VERDICT can act as preceding pin (fleet-vhth)
          if (l ~ /^[ \t*#_]*delta:[ \t*#_]*/) {
            pline = l
            sub(/(notes?|findings?|gate):.*$/, "", pline)
            if ((pline ~ p1 || pline ~ p2 || pline ~ p3 || pline ~ p4 || pline ~ p5) && !(pline ~ pbase)) {
              pre_has_sha = 1
            }
          }
        } else {
          if (l ~ /^[ \t*#_]*([-*+>]|[0-9]+[.)])?[ \t*#_]*(notes?|findings?|gate):/) { in_notes = 1 }
          if (!in_notes) {
            pline = l
            sub(/(notes?|findings?|gate):.*$/, "", pline)   # a mid-line Notes:/Findings:/Gate: ends the pin-eligible part
            if ((pline ~ p1 || pline ~ p2 || pline ~ p3 || pline ~ p4 || pline ~ p5) && !(pline ~ pbase)) {
              block_has_sha = 1
            } else if (pline ~ any_pin && l ~ /^[ \t*#_]*delta:[ \t*#_]*/) {
              # If post-verdict Delta pins a DIFFERENT sha, it invalidates any preamble pin! (fleet-vhth)
              block_has_sha = 0
            }
          }
        }
      }
      END {
        if (!found && !quoted && verdict != "" && verdict ~ ("^(" poswords ")([^a-z]|$)") && block_has_sha) { found=1 }
        exit (found ? 0 : 1)
      }' <<<"$text"; then
      return 0
    fi

    # 3c. Compound evidence comment (fleet-ao5z mechanism b): a positive VERDICT and the SHA pin may sit on
    # DIFFERENT synthetic lines of one comment ("Review complete: VERDICT: PASS; gate PASS 6224/0/2; tip <sha>"),
    # or the VERDICT token may carry a prefix the anchored block parser (3b) cannot see. Match them across the
    # WHOLE comment, conservatively. A false negative only re-lists the landing for a human; a false positive
    # would hide unreviewed work. So: any FAIL/BLOCK anywhere in the comment disqualifies the fallback; a
    # VERDICT token negated or quoted in its own segment ("No reviewer has written VERDICT: PASS yet",
    # "the pattern is VERDICT: PASS") does not count (mechanism c); pins inside a Notes:/Findings:/Gate: line
    # do not count (3b's in_notes rule - a PASS for landing A must not clear landing B because B's sha is
    # mentioned in A's Notes); and the sha must be a pin, never a range base (sha..).
    if ! grep -qiE '(FAIL|BLOCK)' <<<"$text"; then
      local seg verdict_ok=0 pin_text quoted=0 prev_meta_bare=0
      while IFS= read -r seg; do
        [ -n "$seg" ] || continue
        # a line introducing a pattern/template makes every later VERDICT line a quotation (see 3b)
        # fleet-7yqn: exclude negated absence
        if { grep -qiE "$absence_flag_re" <<<"$seg" && ! grep -qiE '(not|no longer|never|isn.?t|wasn.?t)[[:space:]]+(missing|absent|unwritten)' <<<"$seg"; } \
          || { grep -qiE "$meta_re" <<<"$seg" && grep -qiE "$intro_shape_re" <<<"$seg"; } \
          || grep -qiE "$meta_pre_verdict_re" <<<"$seg"; then
          quoted=1
        fi
        # fleet-ld0p: bare meta phrase followed by VERDICT line
        if [ "$prev_meta_bare" = 1 ] && grep -qiE "VERDICT:[[:space:]*#_]*($FLEET_VERDICT_POSITIVE_WORDS)([^a-zA-Z]|$)" <<<"$seg"; then
          quoted=1
        fi
        if grep -qiE "$meta_re" <<<"$seg" && ! grep -qiE '^[[:space:]*#_]*(context|reproduced|gate|delta|notes?|findings?):' <<<"$seg" && ! grep -qiE "$intro_shape_re" <<<"$seg"; then
          prev_meta_bare=1
        else
          prev_meta_bare=0
        fi

        if [ "$quoted" = 0 ] && grep -qiE "VERDICT:[[:space:]*#_]*($FLEET_VERDICT_POSITIVE_WORDS)([^a-zA-Z]|$)" <<<"$seg"; then
          # reject a token negated on its own line ("No reviewer has written VERDICT: PASS yet") - but
          # "no findings -> VERDICT: PASS" negates the findings, not the verdict
          if ! grep -qiE '(no|not|never|without|absent|missing|unwritten|pending|awaiting|should|must|would)[[:space:][:punct:]]+[^;]{0,80}VERDICT[[:space:]*#_]*:' <<<"$seg" \
            || grep -qiE '(no|not|never|without|absent|missing)[[:space:][:punct:]]+(findings?|blockers?|issues?|nits?|problems?)[^;]{0,60}VERDICT' <<<"$seg"; then
            verdict_ok=1; break
          fi
        fi
      done < <(tr ';|' '\n\n' <<<"$text")
      # pins count only before any Notes/Findings section (3b's in_notes rule):
      # fleet-20s1 (c): sticky cut - truncate all lines from the FIRST Notes:/Findings: section to the end.
      # Gate: is NOT sticky-cut because standard LAND-SUMMARY blocks place Gate: before verification pins (fleet-mwxv6).
      # Individual Gate: lines still strip any inline Gate: prefix.
      pin_text=$(awk 'tolower($0) ~ /^[ \t*#_]*([-*+>]|[0-9]+[.)])?[ \t*#_]*(notes?|findings?):/ { exit } { print }' <<<"$text")
      pin_text=$(sed -E 's/(Notes?|Findings?|Gate):.*//I' <<<"$pin_text")
      if [ "$verdict_ok" = 1 ] \
        && grep -qiE "${PIN_PREFIX_RE}${s7}" <<<"$pin_text" \
        && ! grep -qE "${s7}[0-9a-f]*\.\." <<<"$text"; then
        # fleet-vhth: if pin_text contains an anchored Delta: line, s7 must be pinned in a Delta: line,
        # not in preamble context prose while Delta: pins a different commit.
        if grep -qiE '^[[:space:]*#_]*delta:[[:space:]]*' <<<"$pin_text"; then
          if ! grep -iE '^[[:space:]*#_]*delta:[[:space:]]*' <<<"$pin_text" | grep -qE "${PIN_PREFIX_RE}${s7}"; then
            return 1
          fi
        fi
        return 0
      fi
    fi
  done
  return 1
}

comments_cover_sha() {
  local json=$1 sha=$2
  local s7=${sha:0:7}
  if comment_text_covers_sha "$json" "$s7"; then
    return 0
  fi
  local tip
  tip=$(git rev-parse -q --verify "$sha^2" 2>/dev/null || echo "")
  if [ -n "$tip" ]; then
    local t7=${tip:0:7}
    if comment_text_covers_sha "$json" "$t7"; then
      return 0
    fi
  fi
  return 1
}

# fleet-pfiq(c): LANDED WITH A FAIL VERDICT - the third state. A landing whose bead comments bind a
# FAIL/BLOCK VERDICT token to its sha was reviewed and answered NO, which is a different and more
# actionable fact than "unreviewed": the coord response is to find out WHY a FAIL landed, not to spawn
# a reviewer. Strict on purpose, because a false hit here would move a genuinely unreviewed landing out
# of the count (the one error this script must never make) while a miss merely keeps the row listed as
# unreviewed: the FAIL token AND the sha pin must share one ';'-or-'|'-delimited record, the pin must
# use the same PIN_PREFIX_RE vocabulary as coverage, and the sha must not appear only as a range base.
comment_fail_pins_sha() {  # <json> <sha>
  local json=$1 s7=${2:0:7} para
  [ -n "$s7" ] || return 1
  # Paragraph scope (blank-line delimited), the shape verdict blocks actually take: the token and the
  # pin sit on DIFFERENT LINES of one block ("VERDICT: FAIL" then "Delta: <bead> <sha>"). The error
  # direction is safe both ways: a miss leaves the row listed as unreviewed, and a spurious mark only
  # changes the row's LABEL (still listed, still counted, still OVERDUE) - it never hides work. The
  # ';|' record split of the coverage paths is deliberately NOT used here: a semicolon inside one
  # paragraph would split token from pin.
  while IFS= read -r para; do
    grep -qiF "$s7" <<<"$para" || continue
    grep -qE "${PIN_PREFIX_RE}${s7}" <<<"$para" || continue
    grep -qiE "VERDICT[[:space:]*#_]*:[[:space:]*#_]*(FAIL|BLOCK)([^a-zA-Z]|$)" <<<"$para" || continue
    return 0
  done < <(jq -r '.[].text // empty' <<<"$json" 2>/dev/null | awk 'BEGIN{RS=""; FS="\n"; ORS="\n====\n"} {$1=$1; print}')
  return 1
}

landing_fail_verdict() {  # <sha> <ids> - any mapped bead's comments bind a FAIL verdict to this sha
  local sha=$1 ids=$2 arr id
  [ "$ids" = "-" ] && return 1
  IFS=',' read -ra arr <<<"$ids"
  for id in "${arr[@]}"; do
    fetch_bead_comments "$id"
    if [ -n "${BEAD_COMMENTS_CACHE["$id"]:-}" ] && comment_fail_pins_sha "${BEAD_COMMENTS_CACHE["$id"]}" "$sha"; then return 0; fi
  done
  return 1
}

commit_has_verdict_or_skip() {
  local sha=$1
  local body
  body=$(git log -n 1 --format='%B' "$sha" 2>/dev/null || echo "")
  [ -n "$body" ] || return 1
  if grep -qiE '(^|[[:space:]])(review-skip|review:?[[:space:]]+skip|skipped:[[:space:]]*docs-only|skipped[[:space:]]+docs-only|(docs-only|review).*skipped|skipped.*(docs-only|review))' <<<"$body"; then
    return 0
  fi
  if grep -qiE "VERDICT:[[:space:]*#_]*($FLEET_VERDICT_POSITIVE_WORDS)" <<<"$body"; then
    return 0
  fi
  if grep -qiE "^[[:space:]*#_]*($FLEET_VERDICT_POSITIVE_WORDS)" <<<"$(grep -A 2 -iE '^REVIEW$' <<<"$body")"; then
    return 0
  fi
  return 1
}

bead_covers_landing() {
  local id=$1 sha=$2 count=$3
  # 1. Fast local git commit body check
  if commit_has_verdict_or_skip "$sha"; then
    return 0
  fi

  # 2. Check comments on bead id for SHA-specific verdict or documented skip.
  # THREE outcomes, not two (fleet-lu6z): covered, not covered, and UNKNOWN because the comments could not be
  # read. UNKNOWN must not be reported as uncovered - that is precisely what re-lists a reviewed landing and
  # spawns a reviewer for work that was already reviewed, so it is returned as 2 and the caller names it.
  if ! fetch_bead_comments "$id"; then
    local why="${BEAD_COMMENTS_ERROR["$id"]:-unknown reason}"
    # IMMEDIATELY, not only in the closing summary: the callers impose a timeout, so a run failing on several
    # beads can be killed before the summary is ever printed (review P2) - and if the temp file cannot be
    # written this line is the only report there will be (review P1-3).
    printf 'review-cadence: review state UNKNOWN for %s: %s\n' "$id" "$why" >&2
    # Accumulated, not written: the id travels to the parent in the collector's own output (see the header note).
    case ",$UNK_IDS," in *",$id,"*) ;; *) UNK_IDS="${UNK_IDS:+$UNK_IDS,}$id" ;; esac
    return 2
  fi
  local comments="${BEAD_COMMENTS_CACHE["$id"]}"
  if [ -n "$comments" ] && [ "$comments" != "[]" ]; then
    if comments_cover_sha "$comments" "$sha"; then
      return 0
    fi
  fi

  # 3. If bead carries reviewed label and only has a single landing across recent history:
  if [ "$count" -le 1 ]; then
    case ",$(bead_labels "$id")," in
      *,reviewed,*) return 0 ;;
    esac
  fi

  return 1
}

landing_covered() {
  local sha=$1 ids=$2
  if [ "$ids" = "-" ]; then
    commit_has_verdict_or_skip "$sha"
    return $?
  fi
  local arr
  IFS=',' read -ra arr <<<"$ids"
  local id
  for id in "${arr[@]}"; do
    local rc=0
    bead_covers_landing "$id" "$sha" "${bead_counts["$id"]:-1}" || rc=$?
    # rc 2 = review state could not be determined. Do NOT list the landing as uncovered (fleet-lu6z): the run
    # warns about it loudly at the end instead, naming the bead and the reason the read failed.
    if [ "$rc" -eq 2 ]; then
      continue
    elif [ "$rc" -ne 0 ]; then
      return 1
    fi
  done
  return 0
}

# Bead ids in a landing subject: the convention is ids in parentheses, e.g. "Merge fleet/roles (fleet-ab12):
# ..." or "... (fleet-810, fleet-ddd, Paul 2026-10-09)". Tokens are ANCHORED against the id shape and then
# resolved against the dump, so prose like "(no-auto)" cannot become a row.
subj_ids() {
  local t ids=""
  for t in $(grep -oE '\([^)]*\)' <<<"$1" | tr -cs '[:alnum:]-_.' '\n' | grep -xE '[a-z][a-z0-9_-]*-[a-z0-9]{3,5}(\.[0-9]+)*' | sort -u); do
    [ "$dump_ok" = 1 ] && ! bead_exists "$t" && continue
    ids="${ids:+$ids,}$t"
  done
  printf '%s' "$ids"
}

# ---------- collectors -------------------------------------------------------
landed_rows() {  # <window> -> "age_days|sha|ids|subject" for landings with no review coverage
  local win=$1 out="" sha ct subj ids age
  UNK_IDS=""   # reset per call; bead_covers_landing appends the ids whose state could not be READ
  load_beads
  local raw_commits
  raw_commits=$(timeout 60 git log --first-parent --since="$win" --format='%H|%ct|%s' "$REF" 2>/dev/null \
                  | grep -E '(Merge.*fleet/|.*\([a-z][a-z0-9_-]*-[a-z0-9]{3,5}(\.[0-9]+)?[,)])' || true)
  [ -n "$raw_commits" ] || { printf '%s' ""; return 0; }

  # Count landing occurrences across bounded history without FRESH_SECS or report-window filtering
  # so older or very fresh landings on the same bead are accurately detected (ah9lb P1).
  declare -A bead_counts
  local count_commits
  count_commits=$(timeout 60 git log --first-parent --since="60 days ago" --format='%H|%ct|%s' "$REF" 2>/dev/null \
                    | grep -E '(Merge.*fleet/|.*\([a-z][a-z0-9_-]*-[a-z0-9]{3,5}(\.[0-9]+)?[,)])' || true)
  while IFS='|' read -r c_sha c_ct c_subj; do
    [ -n "${c_sha:-}" ] || continue
    local c_ids
    c_ids=$(subj_ids "$c_subj")
    [ -n "$c_ids" ] || continue
    local c_arr
    IFS=',' read -ra c_arr <<<"$c_ids"
    for b_id in "${c_arr[@]}"; do
      bead_counts["$b_id"]=$(( ${bead_counts["$b_id"]:-0} + 1 ))
    done
  done <<<"$count_commits"

  declare -A seen_landings
  while IFS='|' read -r sha ct subj; do
    [ -n "${sha:-}" ] || continue
    [ $(( now - ct )) -gt "$FRESH_SECS" ] || continue
    # fleet-20s1: deduplicate by commit SHA so a landing appears at most once
    [ -z "${seen_landings["$sha"]:-}" ] || continue
    ids=$(subj_ids "$subj")
    if [ -z "$ids" ]; then
      # No resolvable bead: only our business if it is a fleet landing, whose convention is
      # "Merge fleet/<lane> (<bead>)" or merge of a fleet/* ref. Anything else is another actor's commit.
      case $subj in *"fleet/"*) ids="-";; *) continue;; esac
    fi
    if landing_covered "$sha" "$ids"; then continue; fi
    seen_landings["$sha"]=1
    age=$(( (now - ct) / 86400 ))
    # fleet-pfiq(c): an "!" on the age marks LANDED WITH A FAIL VERDICT - reviewed, negative, landed
    # anyway. awk's numeric coercion still reads the age ("4!" -> 4), so OVERDUE escalation is unchanged.
    landing_fail_verdict "$sha" "$ids" && age="${age}!"
    out+="$age|${sha:0:9}|$ids|$subj"$'\n'
  done <<<"$raw_commits"
  # The marker goes out with the rows, in the same stream, because a second channel is what failed the three
  # previous designs. The caller strips it, and a non-zero status here is a cross-check on it.
  if [ -n "$UNK_IDS" ]; then
    # THE ROWS GO OUT FIRST (review P1, round 4). The marker used to REPLACE them, so a landing that is
    # demonstrably unreviewed disappeared whenever a DIFFERENT bead's comments could not be read - the collector
    # knew it had a row to report and threw it away to report something else. Both facts are true at once and both
    # travel in the same stream; the caller strips the marker before counting.
    printf '%s' "$out"
    # The marker ALWAYS names at least one bead. That is why there is no seam here any more: the previous
    # FLEET_TEST_UNKNOWN_UNNAMED env seam made a state reachable in production that cannot occur by construction,
    # and an inherited variable must not be able to suppress the ids (review P2, round 4).
    printf 'UNKNOWN|%s\n' "$UNK_IDS"
    return 2
  fi
  printf '%s' "$out"
  return 0
}
all_landed_rows() {  # <window> -> "age_days|sha|ids|subject" for all first-parent landings in window
  local win=$1 out="" sha ct subj ids age
  local raw_commits
  raw_commits=$(timeout 60 git log --first-parent --since="$win" --format="%H|%ct|%s" "$REF" 2>/dev/null \
                  | grep -E "(Merge.*fleet/|.*\([a-z][a-z0-9_-]*-[a-z0-9]{3,5}(\.[0-9]+)?[,)])" || true)
  [ -n "$raw_commits" ] || { printf "%s" ""; return 0; }
  declare -A seen_landings
  while IFS="|" read -r sha ct subj; do
    [ -n "${sha:-}" ] || continue
    [ -z "${seen_landings["$sha"]:-}" ] || continue
    ids=$(subj_ids "$subj")
    if [ -z "$ids" ]; then
      case $subj in *"fleet/"*) ids="-";; *) continue;; esac
    fi
    seen_landings["$sha"]=1
    age=$(( (now - ct) / 86400 ))
    out+="$age|${sha:0:9}|$ids|$subj"$"
"
  done <<<"$raw_commits"
  printf "%s" "$out"
}
finding_rows() {  # open `review-finding` beads updated more than FINDING_DAYS ago
  load_beads; [ "$dump_ok" = 1 ] || return 0
  jq -r --argjson now "$now" --argjson days "$FINDING_DAYS" \
    '.[] | select(.status=="open") | select(((.labels // [])|index("review-finding"))) as $x
     | ((($now - (.updated_at|fromdate)) / 86400)|floor) as $age | select($age >= $days)
     | "\($age)|\(.id)|\(.priority // "?")|\(.title)"' <<<"$DUMP" 2>/dev/null || true
}
rows_count() { local s=$1; [ -z "$s" ] && { echo 0; return; }; grep -c . <<<"$s"; }

# ---------- daily ------------------------------------------------------------
daily() {
  local land find overdue stamp sum body id blind_stamp today
  # FLEET_BEADS=off: every PR is reviewed (pr-steward + cross-family reviewer) BEFORE it merges, so there are no
  # unreviewed landings to sweep up and no review-finding beads to chase. Weekly and monthly still run.
  if [ "$FLEET_BEADS" = off ]; then say "review-cadence --daily: skipped (FLEET_BEADS=off: PRs are reviewed before merge)"; return 0; fi
  # Load the beads dump in THIS shell first: command substitutions run in subshells, so a load inside them
  # would not be visible here (and would re-run the query). Children inherit whatever is loaded here.
  load_beads
  land=$(landed_rows "$WINDOW"); rows_rc=$?; find=$(finding_rows)

  # UNKNOWN STATE BLOCKS A CLEAN CLAIM (review P1-1). Suppressing unknown beads from the unreviewed list stops a
  # reviewer being spawned for work that was reviewed - the point of fleet-lu6z - but it must not be read as
  # "everything is reviewed": an unreadable bead is UNKNOWN, and a sweep bead must not be CLOSED on the
  # strength of a state nobody could read.
  # STRIP AND COUNT THE MARKER FIRST (review P1, round 4): the marker now ARRIVES WITH the rows, so a count taken
  # before stripping would count the marker itself as a landing - and a count taken instead of stripping would lose
  # the rows. See the header note; rows_rc is the cross-check on the marker.
  unknown_n=0; unknown_ids=""
  unknown_ids=$(printf '%s\n' "$land" | sed -n 's/^UNKNOWN|//p' | head -1)
  land=$(printf '%s\n' "$land" | grep -v '^UNKNOWN|' || true)
  local n_land n_find; n_land=$(rows_count "$land"); n_find=$(rows_count "$find")
  # fleet-pfiq(c): how many of those rows are LANDED WITH A FAIL VERDICT (the "age!" marker) - reviewed,
  # negative, landed anyway. They are IN the count and IN the table (still needs attention), but they are
  # not "unreviewed" and the routing line must not send a reviewer to re-read a verdict that exists.
  n_fail=$(printf '%s\n' "$land" | grep -c '^[0-9][0-9]*!' || true)
  # OVERDUE = an unreviewed landing older than STALE_DAYS. This is what escalates.
  overdue=$(awk -F'|' -v d="$STALE_DAYS" 'NF && $1+0 >= d' <<<"$land" 2>/dev/null || true)

  if [ -n "$unknown_ids" ]; then
    unknown_n=$(printf '%s' "$unknown_ids" | tr ',' '\n' | grep -c . || true)
  elif [ "$rows_rc" -ne 0 ]; then
    # DEFENCE IN DEPTH for a FUTURE edit, and deliberately UNREACHABLE today: the marker is emitted only when it
    # carries ids, so "UNKNOWN without a name" cannot be produced. There is no env seam to reach it (round 4:
    # a seam is a production toggle, and an inherited variable must not be able to suppress the ids). If this ever
    # fires, it means the collector and the parser disagree - so it fails closed rather than vouching for a state
    # nobody can name.
    UNKNOWN_UNNAMED=1
    printf 'review-cadence: WARNING: the landing collector reported an unreadable review state without naming any bead, so this run cannot say WHICH landings are unknown - refusing to claim a clean queue or close a sweep bead.\n' >&2
  fi

  if [[ $MODE == *--print* ]]; then
    say "review-cadence --daily ($P @ $REF$REF_NOTE): $n_land landing(s) without a 'reviewed' label, $n_find finding(s) unaddressed$([ "${n_fail:-0}" -gt 0 ] && printf ' - %s of them LANDED WITH A FAIL VERDICT (age! in the table): reviewed, negative, landed anyway' "$n_fail")"
    [ "$dump_ok" = 1 ] || say "   WARNING: could not read the beads DB here; NO 'reviewed' label was seen, so the count above treats every landing as unreviewed"
    [ -n "$land" ] && { say "-- landings (age_days|sha|beads|subject):"; printf '   %s\n' "${land%$'\n'}" | cut -c1-200 | head -40; }
    [ -n "$find" ] && { say "-- findings (age_days|id|P|title):"; printf '   %s\n' "${find%$'\n'}" | cut -c1-200 | head -40; }
    [ -n "$overdue" ] && say "-- OVERDUE (>= ${STALE_DAYS}d): $(( $(rows_count "$overdue") )) row(s) above"
    if [ "$unknown_n" -gt 0 ] || [ "$UNKNOWN_UNNAMED" = 1 ]; then
      say "-- NOT CLEAN, AND NOT CLAIMABLE: no row was collected, but $([ "$UNKNOWN_UNNAMED" = 1 ] && printf 'the collector reported an unreadable review state but could not name the beads' || printf '%s bead(s) could not be read (%s)' "$unknown_n" "$unknown_ids"), so the review state of their landings is UNKNOWN rather than reviewed"
    else
      [ -z "$land$find" ] && say "-- nothing to review: no landing in the window is missing a 'reviewed' label, and no review-finding bead is stale"
    fi
    return 0
  fi
  command -v bd >/dev/null 2>&1 || { say "review-cadence: no bd here; nothing written"; return 0; }

  # NO BEADS, NO CLAIM. Without the beads dump the `reviewed` label cannot be read, so "unreviewed" is
  # unknowable - and a sweep bead that lists work which may already be reviewed sends the coord to spawn
  # reviewer lanes for nothing. Refuse to report rather than report a guess, and say so once (roles/lessons.md
  # #50: "I found nothing" and "I could not look" are the same sentence unless you make them different).
  if [ "$dump_ok" != 1 ]; then
    say "review-cadence: cannot read the beads DB in $REPO (bd list --limit 0 --json failed or was not JSON) - a 'reviewed' label is invisible, so NO landing can be called unreviewed. Nothing written."
    blind_stamp="$HOME/.fleet/review-blind.sum"; today=$(date -u +%F)
    if [ "$(cat "$blind_stamp" 2>/dev/null)" != "$today" ]; then
      echo "$today" > "$blind_stamp"
      timeout 30 "$HOME/fleet/bin/fleet-send" "$VM" coord \
        "Review cadence on $P could not run: its beads DB is unreadable (bd list --limit 0 --json failed), so the sweep wrote nothing - an empty review queue here means NOTHING WAS MEASURED, not clean. Fix bd on $VM." >/dev/null 2>&1 || true
    fi
    return 0
  fi

  id=$(timeout 60 bd list --label review-sweep --status open --json 2>/dev/null | jq -r '.[0].id // empty' 2>/dev/null)
  if [ -z "$land$find" ] && { [ "$unknown_n" -gt 0 ] || [ "$UNKNOWN_UNNAMED" = 1 ]; }; then
    if [ "$UNKNOWN_UNNAMED" = 1 ]; then
      say "review-cadence: NOT clean and NOTHING WRITTEN: UNKNOWN review state could not be recorded at all this run, so 'no verdict' and 'could not read' are indistinguishable. Not closing the sweep bead."
    else
      say "review-cadence: NOT clean and NOTHING WRITTEN: $unknown_n bead(s) could not be read ($unknown_ids), so their landings' review state is UNKNOWN. Not closing the sweep bead and not claiming clean on a state nobody could read."
    fi
    return 0
  fi
  if [ -z "$land$find" ]; then
    if [ -n "$id" ]; then
      bd comments add "$id" "Nothing left to review (checked $(date -u +%FT%TZ) by review-cadence --daily): every landing in the window carries the \`reviewed\` label and no \`review-finding\` bead is older than ${FINDING_DAYS}d. Closing." >/dev/null 2>&1
      bd close "$id" >/dev/null 2>&1; say "review-cadence: clean; closed $id"
    else say "review-cadence: clean (no sweep bead needed)"; fi
    bd dolt push >/dev/null 2>&1 || { bd dolt pull >/dev/null 2>&1; bd dolt push >/dev/null 2>&1; }
    return 0
  fi

  body="Review sweep for $P (generated $(date -u +%FT%TZ) by remote/review-cadence.sh --daily on $VM; landings read from $REF$REF_NOTE).
Generated, not written by a model: these are the FACTS of what is finished and unreviewed. Owner: the coord.

LANDED CHANGES WITH NO \`reviewed\` LABEL (${n_land}). Each needs a reviewer lane (roles/reviewer.md, a model
family different from the author). These are POST-LANDING, so a finding is a FOLLOW-UP bead, never a block:
\`bash ~/fleet/remote/lanes.sh spawn rev-<n> \"\" <bead> reviewer\`   (retire the lane when the verdict comment is on the bead)

| age (days) | landing sha | bead(s) | subject |
|---|---|---|---|
$(printf '%s' "$land" | sort -t'|' -k1,1n | head -"$ROW_CAP" | awk -F'|' 'NF{printf "| %s | `%s` | %s | %s |\n",$1,$2,$3,substr($4,1,90)}')
$( [ "$n_land" -gt "$ROW_CAP" ] && printf '_Showing the %s newest of %s; work newest-first and the list shrinks as reviewers add the \`reviewed\` label._\n\nThe %s row(s) the table above elided - OLDEST first, because they are closest to the %s overdue threshold this sweep reports to the hub coord. Route these first; they were previously absent from this bead entirely:\n\n| age (days) | landing sha | bead(s) | subject |\n|---|---|---|---|\n%s' "$ROW_CAP" "$n_land" "$((n_land - ROW_CAP))" "$STALE_DAYS" "$(printf '%s' "$land" | sort -t'|' -k1,1nr | head -"$((n_land - ROW_CAP))" | awk -F'|' 'NF{printf "| %s | `%s` | %s | %s |\n",$1,$2,$3,substr($4,1,90)}')" )

ROWS WITH age! ARE LANDED WITH A FAIL VERDICT (fleet-pfiq): the landing WAS reviewed, the verdict said
FAIL or BLOCK, and the change landed anyway - often with a recorded follow-up finding. That is not
"unreviewed". Do NOT spawn a reviewer for these: read the verdict comment on the bead (the pin names the
landing sha), check the follow-up findings it filed, and route the question to the owner - WHY did a FAIL
land, and is the follow-up tracked? (${n_fail:-0} such row(s) here.)

REVIEW FINDINGS NOBODY HAS TOUCHED FOR >= ${FINDING_DAYS} DAYS (${n_find}). Each needs an owner, a priority and
one next action. A finding with no owner is the fleet-clou failure - a report nobody read:
$(if [ -n "$find" ]; then printf '%s' "$find" | awk -F'|' 'NF{printf "- %sd old: **%s** (P%s) %s\n",$1,$2,$3,substr($4,1,110)}'; else echo "- none"; fi)

$(if [ "$unknown_n" -gt 0 ] || [ "$UNKNOWN_UNNAMED" = 1 ]; then printf 'REVIEW STATE UNKNOWN: %s. These are NOT counted as unreviewed and no reviewer should be spawned for them yet - their landings may already be reviewed. DO NOT CLOSE THIS BEAD until this section is resolved and the cadence has been re-run with bd readable.\n' "$([ "$UNKNOWN_UNNAMED" = 1 ] && printf 'the state could not be recorded this run at all, so treat this sweep as INCOMPLETE' || printf 'bead(s) whose comments could not be read: %s' "${unknown_ids:-unknown}")"; fi)

WHEN YOU HAVE ROUTED EVERY ROW - and the UNKNOWN section above is resolved - comment the routing here and close this bead. review-cadence opens a new one
when something new is finished and unreviewed. Anything still here after ${STALE_DAYS}d is OVERDUE and is
reported to the hub coord by this script. Policy: docs/reviews.md."
  if [ -n "$id" ]; then
    # The durable list is this comment: if the add fails, the bead still holds a STALE list while the run
    # reports success (review P1, round 3). Say so rather than let the coord act on the old body.
    bd comments add "$id" -f <(printf '%s' "$body") >/dev/null 2>&1 \
      || printf 'review-cadence: WARNING: could not update sweep bead %s with this run list - its durable body is STALE, but the coord message below reflects this run.\n' "$id" >&2
  # ASSIGNED TO THE COORD, on purpose: this bead is the coord's queue, not a work item a lane should pick up.
  # Unassigned it would be `bd ready` work, and autopilot would hand an implementer lane a task whose body says
  # "spawn a reviewer lane per row".
  else id=$(bd create -t task -p 2 -l review-sweep -a "$VM-coord" --silent "Review sweep: $n_land landing(s) unreviewed, $n_find finding(s) unaddressed in $P" -d "$body"); fi
  bd dolt push >/dev/null 2>&1 || { bd dolt pull >/dev/null 2>&1; bd dolt push >/dev/null 2>&1; }
  FLEET_LANE=review-cadence timeout 30 "$HOME/fleet/bin/fleet-send" "$VM" coord \
    "Review sweep: $n_land landing(s) in $P have no review verdict and $n_find finding(s) are unaddressed. Bead $id has the list and the spawn command. Post-landing findings are follow-ups, not blocks.$([ "$unknown_n" -gt 0 ] || [ "$UNKNOWN_UNNAMED" = 1 ] && printf ' REVIEW STATE UNKNOWN for %s: not counted as unreviewed and not listed - do not treat this sweep as complete until it is re-run with bd readable.' "$([ "$UNKNOWN_UNNAMED" = 1 ] && printf 'this run (state could not be recorded)' || printf '%s bead(s) %s' "$unknown_n" "$unknown_ids")")" >/dev/null 2>&1 || true
  say "review-cadence --daily: $n_land unreviewed landing(s), $n_find unaddressed finding(s) -> bead $id"

  # Escalation: only when the OVERDUE set changes, so the bead is the record and the message is the nudge.
  # A project VM tells the HUB coord (which owns Paul's channel); the hub does not message itself.
  stamp="$HOME/.fleet/review-overdue.sum"
  sum=$(printf '%s' "$overdue" | cut -d'|' -f2,3 | sha1sum | cut -c1-12)
  if [ -n "$overdue" ] && [ "$VM" != "${FLEET_HUB:-}" ] && [ "$(cat "$stamp" 2>/dev/null)" != "$sum" ]; then
    echo "$sum" > "$stamp"
    timeout 30 "$HOME/fleet/bin/fleet-send" "${FLEET_HUB:-$VM}" coord \
      "OVERDUE REVIEW in $P: $(( $(rows_count "$overdue") )) landing(s) have had no review verdict for ${STALE_DAYS}+ days (bead $id lists them). docs/reviews.md: coord routes a reviewer lane per row." >/dev/null 2>&1 || true
  elif [ -z "$overdue" ]; then rm -f "$stamp"; fi
  return 0
}

# ---------- weekly / monthly -------------------------------------------------
batch_bead() {  # <label> <priority> <title> <body> <max_age_days> [title-must-contain]
  local label=$1 prio=$2 title=$3 body=$4 maxage=$5 month=${6:-} id reuse=""
  if [[ $MODE == *--print* ]]; then say "-- would create/update bead [$label] P$prio: $title"; printf '%s\n' "$body" | cut -c1-160 | head -25; return 0; fi
  # FLEET_BEADS=off: the pass is a brief FILE plus a message to coord, idempotent per cycle by its file name
  # (week number / month). Its findings become GitHub issues (roles/overlays/no-beads.md), not beads.
  if [ "$FLEET_BEADS" = off ]; then
    local cyc; case $label in review-weekly) cyc=$(date -u +%G-W%V);; architecture-pass) cyc=$(date -u +%Y-%m);; *) cyc=$(date -u +%F);; esac
    local f="$HOME/.fleet/reviews/$label-$cyc.md" role=reviewer nm=rev-week
    [ "$label" = architecture-pass ] && { role=architect; nm=arch-1; }
    mkdir -p "$HOME/.fleet/reviews"
    if [ -f "$f" ]; then say "review-cadence ($label): $f already issued this cycle"; return 0; fi
    printf '# %s\n\n%s\n' "$title" "$body" > "$f"
    # FLEET_MODE=lean: remote/dispatch.mjs starts a lane for every new brief; coord does not spawn
    [ "${FLEET_MODE:-full}" = lean ] && { say "review-cadence ($label): brief $f (dispatcher picks it up)"; return 0; }
    FLEET_LANE=review-cadence timeout 30 "$HOME/fleet/bin/fleet-send" "$VM" coord \
      "Review cadence ($label, $cyc): brief at $f. Spawn: bash ~/fleet/remote/lanes.sh spawn $nm \"\" review:$cyc $role (tell it to read the brief). Findings go to GitHub as found issues; no beads on this VM." >/dev/null 2>&1 || true
    say "review-cadence ($label): brief $f"
    return 0
  fi
  command -v bd >/dev/null 2>&1 || return 0
  # IDEMPOTENCY: one open bead per pass, per cycle. An OPEN bead of this label created inside the pass's own
  # cycle IS this pass, so this run comments on it instead of filing a second one.
  #   - Match over ALL the beads, not `.[0]`. `bd list` is not newest-first (measured: fleet-wvg first, fleet-4qyb
  #     sixth), so reading slot 0 and then filtering meant an older open bead in slot 0 made the check return
  #     nothing while a fresh bead sat in the tail - and the next pass filed a duplicate (fleet-ta7w).
  #   - The window is per pass, not a hardcoded 6 days: weekly reuses for its 7-day cycle, monthly for 31 days
  #     AND only when the title carries the same YYYY-MM, so a still-open bead from a previous month can never
  #     suppress this month's pass (the old 6-day window made every monthly bead look stale after six days).
  #   - Take the NEWEST match, so if two somehow exist the report lands on the current one.
  #   - One beads dump, already loaded, instead of a second `bd list` per pass.
  load_beads
  if [ "$dump_ok" != 1 ]; then
    say "review-cadence ($label): cannot read the beads DB, so idempotency cannot be checked - NOT creating a bead (a duplicate pass bead is worse than a late one)"
    return 0
  fi
  id=$(jq -r --argjson now "$now" --argjson max "$maxage" --arg label "$label" --arg month "$month" \
        '[.[] | select(.status=="open")
              | select(((.labels // []) | index($label)))
              | select(((($now - (.created_at|fromdate)) / 86400) < $max))
              | select($month == "" or (.title | test($month)))]
         | (sort_by(.created_at) | last) | .id // empty' <<<"$DUMP" 2>/dev/null)
  if [ -n "$id" ] && [ "$id" != null ]; then
    reuse=" (updating the open $label bead from $(jq -r --arg id "$id" '[.[] | select(.id==$id) | .created_at][0]' <<<"$DUMP" 2>/dev/null))"
    bd comments add "$id" -f <(printf '%s' "$body") >/dev/null 2>&1
  else
    id=$(bd create -t task -p "$prio" -l "$label" --silent "$title" -d "$body")
  fi
  bd dolt push >/dev/null 2>&1 || { bd dolt pull >/dev/null 2>&1; bd dolt push >/dev/null 2>&1; }
  FLEET_LANE=review-cadence timeout 30 "$HOME/fleet/bin/fleet-send" "$VM" coord \
    "Review cadence ($label): bead $id is ready in $P. $title" >/dev/null 2>&1 || true
  say "review-cadence ($label): bead $id$reuse"
}

weekly() {
  local land files n unknown_ids unknown_n rows_rc unknown_note=""
  land=$(all_landed_rows "7 days ago"); rows_rc=$?
  # The SAME parsing the daily path uses (review P2, round 4): the marker is not a landing, and a weekly pass that
  # silently drops a bead it could not read looks complete while part of the week was never checked.
  unknown_ids=$(printf '%s\n' "$land" | sed -n 's/^UNKNOWN|//p' | head -1)
  land=$(printf '%s\n' "$land" | grep -v '^UNKNOWN|' || true)
  unknown_n=0
  if [ -n "$unknown_ids" ]; then
    unknown_n=$(printf '%s' "$unknown_ids" | tr ',' '\n' | grep -c . || true)
    unknown_note="REVIEW STATE UNKNOWN for this week: $unknown_n bead(s) ($unknown_ids) could not be read, so their
landings are NOT counted as unreviewed and this pass must not be treated as complete until it is re-run with bd
readable. Do not spawn a reviewer for them yet - their landings may already be reviewed."
  elif [ "$rows_rc" -ne 0 ]; then
    unknown_note="REVIEW STATE UNKNOWN for this week: the collector reported an unreadable review state without
naming the beads, so this pass cannot say which landings are affected. Treat it as INCOMPLETE."
  fi
  n=$(rows_count "$land")
  files=$(timeout 60 git log --first-parent --since="7 days ago" --name-only --format='' "$REF" 2>/dev/null | grep -v '^$' | sort | uniq -c | sort -rn | head -25)
  local body="Weekly deep review of $P (generated $(date -u +%FT%TZ) by remote/review-cadence.sh --weekly).

$( [ -n "$unknown_note" ] && printf '%s\n\n' "$unknown_note")WHAT THIS IS FOR: a per-change reviewer reads one delta at a time, so it cannot see what is a property of a WEEK
of landings - drift between similar features, three different ways to do one thing, a design that two landings
each bent, tests that accumulate with no tiers, a screen nobody ever looked at as a screen. This bead is that
pass, and it is the second look at work whose first look already passed.

WHO: a reviewer lane whose family is not the busiest author family this week
\`bash ~/fleet/remote/lanes.sh spawn rev-week \"\" <this bead> reviewer\`; hand any UI-facing part to the designer
role (roles/designer.md, Opus 5.5, \`... spawn des-week \"\" <this bead> designer\`). Findings are
\`review-finding\` beads with a reproduction, exactly as any other review (roles/reviewer.md).

THE WEEK (${n} landing(s), newest first; a landing with no bead id is itself worth a bead):
$(printf '%s' "$land" | awk -F'|' 'NF{printf "- %sd ago: %s (%s) %s\n",$1,$2,$3,substr($4,1,100)}')

FILES TOUCHED MOST THIS WEEK (this is where drift hides):
$(printf '%s' "$files" | awk 'NF>=2{printf "- %sx %s\n",$1,$2}')"
  batch_bead review-weekly 2 "Weekly deep review: $P, week to $(date -u +%F) (${n} landing(s))" "$body" 7
}

monthly() {
  local big tests gate
  big=$(timeout 90 git ls-files 2>/dev/null | grep -vE '^(\.beads|node_modules)/' | xargs -r -d'\n' ls -l 2>/dev/null | sort -k5 -rn | head -15 | awk '{printf "- %s KB  %s\n", int($5/1024), $9}')
  if [ -f deno.json ]; then tests="deno tasks: $(jq -r '.tasks|keys|join(", ")' deno.json 2>/dev/null)"
  elif [ -f package.json ]; then tests="npm scripts: $(jq -r '.scripts|keys|join(", ")' package.json 2>/dev/null)"
  else tests="no deno.json/package.json task runner at the root"; fi
  gate=$(ls -t "$HOME/.fleet/checks"/*.json 2>/dev/null | head -5 | xargs -r jq -r '"\(.state) \(.secs)s \(.sha)"' 2>/dev/null | paste -sd'; ' -)
  local body="Monthly architecture pass for $P (generated $(date -u +%FT%TZ) by remote/review-cadence.sh --monthly).

This is DESIGN work, not implementation: it belongs to the \`architect\` role (roles/architect.md), spawned as
\`bash ~/fleet/remote/lanes.sh spawn arch-1 \"\" <this bead> architect\`. It answers ONE question: is this project
shaped so that many agents can change it without colliding, and so that a change costs a gate run proportional
to its blast radius? Layout and ownership, test tiers (what the gate can skip safely), one standard toolchain,
dependency and interface boundaries, and the checkpoints that keep it true. Propose changes as beads with a
rationale and a cost - do not rewrite the project (roles/architect.md says this too).

FACTS AS THEY STAND (generated, so the architect starts from the real shape rather than an impression):
- biggest tracked files (KB / path):
$big
- test entry points: $tests
- recent gate runs on this VM (state, secs, sha): ${gate:-none cached}"
  # 31-day reuse window AND the same YYYY-MM in the title: a monthly pass is per calendar month.
  batch_bead architecture-pass 3 "Monthly architecture pass: $P, $(date -u +%Y-%m)" "$body" 31 "$(date -u +%Y-%m)"
}

case $MODE in
  --daily|"--daily --print") daily ;; --weekly|"--weekly --print") weekly ;; --monthly|"--monthly --print") monthly ;;
  *) sed -n 2,22p "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac

# LOUD, on stderr so it cannot be mistaken for report content, and only when it happened (fleet-lu6z). The
# point is that an unreadable bead is neither reviewed nor unreviewed, and the difference must be visible: a
# silent empty list is what turned a read failure into a false "unreviewed" landing.
if [ "${unknown_n:-0}" -gt 0 ]; then
  printf 'review-cadence: WARNING: review state could NOT be determined for %s bead(s) - their comments were unreadable, so they are NOT counted as unreviewed and no reviewer should be spawned for them yet:\n  %s\n' "$unknown_n" "${unknown_ids//,/, }" >&2
fi
if [ "${UNKNOWN_UNNAMED:-0}" = 1 ]; then
  printf 'review-cadence: WARNING: the landing collector reported an unreadable review state without naming the beads; treat this sweep as INCOMPLETE.\n' >&2
fi

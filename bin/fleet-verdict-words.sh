# fleet-verdict-words.sh — THE ONE HOME for the review-verdict vocabulary.
#
# Sourced (never executed) by every tool that has to decide whether a comment contains a review verdict:
#   * bin/fleet-land-message   — decides whether a landing may proceed  (fleet-fudl, fleet-0k5t)
#   * remote/review-cadence.sh — decides whether a landing was reviewed  (fleet-ao5z)
#
# WHY THIS FILE EXISTS (fleet-fudl): three components each decided independently what a verdict looks like.
# remote/review-cadence.sh knew PASS|OK|HOLDS; bin/fleet-land-message knew PASS|PASS-with-notes|OK|
# OK-with-notes|FAIL|BLOCK; and reviewer lanes were told to write APPROVE. So a reviewer's ordinary positive
# verdict could read as "no review at all" in one tool and as a review in another - the same contract written
# in three places, which can only ever disagree. Every such fault observed on 2026-10-10/11 (HOLDS invisible,
# APPROVE invisible, the merge-queue label stripped because a regex did not match) is an instance of that.
# One home is the property; a second copy can only drift. Add a word HERE, and both tools accept it.
#
# The shared verdict and retraction vocabulary:
#   positive: PASS, PASS-with-notes, OK, OK-with-notes, HOLDS, APPROVE, APPROVED
#   negative: FAIL, BLOCK
#   retractions (NOT verdicts): WITHDRAW(N), RETRACT(ED), REVOKE(D), NO CLEARANCE;
#   DISPOSITION (or -) NO CLEARANCE; REVIEW HOLD followed by an earlier PASS
#   withdrawn; first-person immediate I withdraw/retract/revoke/no longer clear/am superseding.
# HOLDS is the tmux fleet's word for a positive verdict; APPROVE is what mwg-train's reviewer wrote. Neither
# is a synonym to be "tolerated" - both are verdicts from a real, recorded review.
#
# What is NOT a verdict (do not add these): an unparseable or unknown token (AMBIGUOUS - refuse and say so,
# never guess), a placeholder (VERDICT: <word>, VERDICT: TODO), and a token negated in its own sentence
# ("no reviewer has written VERDICT: PASS yet"). Callers keep their own placeholder/negation filtering; this
# verdict-token helpers answer only "is this one of the verdict words we accept";
# retraction helpers separately identify reviewer actions without counting them
# as positive/negative reviews (remote/review-cadence.sh consumes those lists).

FLEET_VERDICT_POSITIVE_WORDS='PASS|PASS-with-notes|OK|OK-with-notes|HOLDS|APPROVE|APPROVED'
FLEET_VERDICT_NEGATIVE_WORDS='FAIL|BLOCK'
# Lowercase forms for case-insensitive matching that does NOT rely on gawk's IGNORECASE (mawk ignores it).
FLEET_VERDICT_POSITIVE_LOWER='pass|pass-with-notes|ok|ok-with-notes|holds|approve|approved'
FLEET_VERDICT_NEGATIVE_LOWER='fail|block'

# Retractions are ABOUT an earlier verdict, never positive/negative verdicts
# themselves. Keep this vocabulary separate: review-cadence reads the verdict
# word lists and must not count WITHDRAWN as an independent review.
FLEET_VERDICT_RETRACTION_WORDS='WITHDRAWN|WITHDRAW|RETRACTED|RETRACT|REVOKED|REVOKE|NO CLEARANCE'
FLEET_VERDICT_RETRACTION_LABEL_LOWER='withdraw(n)?|retract(ed)?|revoke(d)?|no[[:space:]]+clearance'
FLEET_VERDICT_RETRACTION_ACTS='withdraw|retract|revoke|no[[:space:]]+longer[[:space:]]+clear|am[[:space:]]+superseding'
# The caller strips the shared VERDICT label first. A label's disposition is
# still a retraction whether it uses parentheses, a colon or a dash.
fleet_verdict_retraction_label_of() {
  local s="${1,,}"
  if [[ $s =~ ^($FLEET_VERDICT_RETRACTION_LABEL_LOWER)([^[:alpha:]]|$) ]] ||
     [[ $s =~ ^disposition[[:space:][:punct:]]+no[[:space:]]+clearance([^[:alpha:]]|$) ]]; then
    printf 'WITHDRAWN'
    return 0
  fi
  return 1
}

# Strip examples BEFORE either the ordinary-verdict or retraction grammar sees
# them. A reviewer can report tested REVIEW HOLD/VERDICT strings as evidence;
# those are not their own acts. Keep real unquoted prose anywhere in the comment.
fleet_verdict_action_text() {
  awk '
    function unquote(s) {
      gsub(/`[^`]*`/, "", s)
      gsub(/"[^"]*"/, "", s)
      gsub(/\047[^\047]*\047/, "", s)
      return s
    }
    /^[[:space:]]*(```|~~~)/ { fence=!fence; next }
    fence || /^[[:space:]]*>/ { next }
    {
      line=unquote($0); s=tolower(line)
      if (s ~ /^[[:space:]]*(reproduced|tested|examples|test[[:space:]]+cases):/) evidence=1
      if (s ~ /^[[:space:]]*$/) evidence=0
      if (evidence && s ~ /^[[:space:]]*[-*+][[:space:]]+/) next
      print line
    }' <<<"${1:-}"
}

# One attribution classifier for DIRECT prose and formatted candidates. The
# author is still the Beads comment author; this only attributes quoted words
# to somebody OTHER than that author, never infers an author from model/role.
fleet_verdict_attributed_actor() {
  local mention
  mention=$(grep -oiE '(previous|prior|foreign|other)[[:space:]]+reviewer[[:space:]]+[A-Za-z0-9._-]+' <<<"${1:-}" | head -1 || true)
  [ -z "$mention" ] || printf '%s' "${mention##* }"
}

# Preserve formatted lines as CANDIDATES with context instead of letting the
# presentation format silently erase a reviewer act. Consumers decide whose
# claim it is using comment author, explicit attribution and target pin. The
# tab separates the context signal from the normalized line for the one parser.
fleet_verdict_context_lines() {
  awk '
    /^[[:space:]]*(```|~~~)/ { if (!fence) fence_intro=intro; fence=!fence; next }
    /^[[:space:]]*$/ { if (!fence) intro=""; next }
    {
      line=$0; context=""; source=intro
      if (fence) { context="fenced"; source=fence_intro }
      else if (line ~ /^[[:space:]]*>/) { context="blockquoted"; sub(/^[[:space:]]*>[[:space:]]?/, "", line) }
      else if (line ~ /^[[:space:]]*[-*+][[:space:]]+/) { context="listed"; sub(/^[[:space:]]*[-*+][[:space:]]+/, "", line) }
      else if (line ~ /^[[:space:]]*["\047]/) { context="quoted"; sub(/^[[:space:]]*["\047]/, "", line); sub(/["\047][[:space:]]*$/, "", line) }
      if (context != "") print context "\t" line "\t" source
      else intro=line
    }' <<<"${1:-}"
}

# A hold is an operative line, not the word REVIEW HOLD in a reproduction
# sentence. First-person acts remain visible anywhere outside excluded examples.
# Future/conditional forms ('I will withdraw') cannot match an immediate act.
fleet_verdict_retraction_prose_line() {
  awk -v acts="${FLEET_VERDICT_RETRACTION_ACTS}" '
    {
      line=$0
      gsub(/`[^`]*`/, "", line)
      gsub(/"[^"]*"/, "", line)
      gsub(/\047[^\047]*\047/, "", line)
      s=tolower(line)
      if (s ~ /^[[:space:]]*(#+[[:space:]]*)?review[[:space:]-]+hold([[:space:][:punct:]]|$)/) {
        hold=line; if (s ~ /(pass([-[:space:]]+with[-[:space:]]+notes)?|review|clearance).*(withdrawn|retracted|revoked|no[[:space:]]+clearance)/) {
          print line; exit
        }
        next
      }
      if (hold != "" && s ~ /earlier[[:space:]]+pass([-[:space:]]+with[-[:space:]]+notes)?.*(withdrawn|retracted|revoked|no[[:space:]]+clearance)/) {
        print hold " / " line; exit
      }
      if (hold != "" && s !~ /^[[:space:]]*$/) hold=""
      if (s ~ "(^|[^[:alpha:]])i[[:space:]]+(" acts ")([[:space:][:punct:]]|$)") {
        print line; exit
      }
    }' <<<"${1:-}"
}

# fleet_verdict_token_of <text-after-the-VERDICT:-label> -> canonical token on stdout, nothing if unparseable.
# Boundary rules are deliberate and each one is covered by tests/fleet-land-message.test.sh:
#   * PASS_with_notes and PASS-FAIL are NOT verdicts - a token must end at a real boundary, so a compound or
#     malformed token stays unparseable rather than being read as its first word (tests 11w8, 11w10).
#   * "OK on branch fleet/x @ <sha>" IS a verdict - trailing prose after a boundary is fine (tests 11w2).
fleet_verdict_token_of() {
  local s b='([[:space:]:,;.]|\(|--|$|[[:space:]]-)'
  s=$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')
  if [[ $s =~ ^pass[[:space:]-]+with[[:space:]-]+notes$b ]]; then printf 'PASS-with-notes'; return 0; fi
  if [[ $s =~ ^ok[[:space:]-]+with[[:space:]-]+notes$b ]]; then printf 'OK-with-notes'; return 0; fi
  if [[ $s =~ ^(approve|approved)$b ]]; then printf 'APPROVE'; return 0; fi
  if [[ $s =~ ^pass$b ]]; then printf 'PASS'; return 0; fi
  if [[ $s =~ ^ok$b ]]; then printf 'OK'; return 0; fi
  if [[ $s =~ ^holds$b ]]; then printf 'HOLDS'; return 0; fi
  if [[ $s =~ ^fail$b ]]; then printf 'FAIL'; return 0; fi
  if [[ $s =~ ^block$b ]]; then printf 'BLOCK'; return 0; fi
  return 1
}

# fleet_verdict_is_positive <canonical token> -> 0 if positive, 1 if not.
fleet_verdict_is_positive() {
  case "${1:-}" in PASS|PASS-with-notes|OK|OK-with-notes|HOLDS|APPROVE|APPROVED) return 0 ;; esac
  return 1
}

# fleet_verdict_is_negative <canonical token> -> 0 if negative, 1 if not.
fleet_verdict_is_negative() {
  case "${1:-}" in FAIL|BLOCK) return 0 ;; esac
  return 1
}

# ---------- reviewer provenance (fleet-ry7m) ----------
# WHY: a verdict's TEXT carried no independence signal whatsoever. On fleet-1n0z six VERDICT: PASS comments
# were authored by the branch author's own lane while four independent reviewer lanes had posted FAIL, and
# the clearance mechanism could not tell one from the other - the record "looked complete while the consumer
# was looking at something else". Independence is NOT expressible in the actor field (a reviewer subagent
# inherits its parent lane's actor, fleet-15b5), so it must be an EXPLICIT signal: the verdict names the
# MODEL that produced it, and the consumer compares families. The author may mark their own model with a
# cue word (author/implementer) within 40 chars before it; the first non-cued model token is the reviewer's.
#
# Known provider families on this fleet (models are provider/id). Keep in sync with the model pool; a model
# whose provider is not listed is simply not recognised as a model token - it degrades to 'unknown', never
# to a wrong claim.
# A DEFAULT THAT OVERWRITES A CALLER IS NOT A DEFAULT (fleet-xfrmn). This list is the library DEFAULT, not
# a statement that the fleet has exactly these families: a caller that sets FLEET_VERDICT_MODEL_FAMILIES
# before sourcing has configured the vocabulary deliberately - narrowing it to suppress false positives, or
# ADDING a family this default does not name - and the old unconditional assignment discarded that silently,
# leaving the caller looking configured and the library looking as if it had read something. An explicitly-set
# non-empty caller list now WINS, and the library says so once on stderr, because an override nobody can see
# is the same defect in the other direction. (stdout is untouched: callers use it for their own output.)
FLEET_VERDICT_MODEL_FAMILIES_DEFAULT='deepseek|zai|kimi|kimi-coding|antigravity|openai-codex|qwen-token-plan-individual|pi-claude-code-provider|qwen|gemini|openai|anthropic|claude|muse-msp'
if [ -n "${FLEET_VERDICT_MODEL_FAMILIES:-}" ]; then
  if [ "$FLEET_VERDICT_MODEL_FAMILIES" != "$FLEET_VERDICT_MODEL_FAMILIES_DEFAULT" ]; then
    printf 'fleet-verdict-words: keeping the caller FLEET_VERDICT_MODEL_FAMILIES - the library default no longer replaces it (fleet-xfrmn)\n' >&2
  fi
else
  FLEET_VERDICT_MODEL_FAMILIES=$FLEET_VERDICT_MODEL_FAMILIES_DEFAULT
fi

# fleet_verdict_split_models <verdict-line> <comment-text> -> THREE lines on stdout: reviewer model, author
# model, and any model token that could not be attributed (space-separated, empty when all were placed).
# The verdict line is scanned first, then the whole comment; within a line, a token cued by
# 'author'/'implementer' in the 40 chars before it is the author's, the first uncued token is the reviewer's,
# and 'A -> B' IS THE DOCUMENTED CROSS-FAMILY FORM: the LEFT token is the AUTHOR and the RIGHT the REVIEWER.
# That form is what reviewer lanes are told to write, and reading it wrong is worse than not reading it at
# all: with the first token taken as the reviewer and the second dropped, a genuinely cross-family review was
# refused as same-family (fleet-dna8y). A token that is neither cued nor placeable is REPORTED on the third
# line rather than dropped, because a caller that fills the empty slot from a lane record then compares the
# reviewer against a model the COMMENT never named - and reports a verdict nobody wrote.
# NOTE FOR EDITORS: the awk program is inside single quotes, so IT MUST CONTAIN NO QUOTE CHARACTER -
# an apostrophe in a comment there closes the shell string and the rest of the program becomes a filename.
# Measured, twice, tonight (fleet-dna8y). Keep the prose out here.
fleet_verdict_split_models() {
  printf '%s\n%s\n' "${1:-}" "${2:-}" | sed 's/→/->/g' | awk -v fam="(${FLEET_VERDICT_MODEL_FAMILIES})" '
    function scan(line,  s, tok, pre, lc, arrow, pending) {
      s = line
      while (match(s, fam "/[A-Za-z0-9._-]+")) {
        tok = substr(s, RSTART, RLENGTH); pre = substr(s, 1, RSTART-1); s = substr(s, RSTART+RLENGTH)
        sub(/[.:,;]+$/, "", tok)   # sentence punctuation is not part of a model id (fleet-ry7m rev P2)
        lc = tolower(pre); if (length(lc) > 40) lc = substr(lc, length(lc)-39)
        arrow = (pre ~ /->[[:space:]]*$/)
        if (lc ~ /(author|implementer)/) { if (author == "" && tok != "") author = tok }
        else if (arrow && tok != "") {
          if (pending != "" && reviewer == pending && author == "") author = pending
          reviewer = tok
          pending = ""
        }
        else if (reviewer == "" && tok != "") { reviewer = tok; pending = tok }
        else if (tok != "" && tok != reviewer && tok != author) { unattributed = unattributed " " tok }
      }
    }
    NR == 1 { scan($0); next }
    { scan($0) }
    END { print reviewer; print author; print unattributed }'
}

# _fleet_verdict_family_resolve <model-id> -> 'known <family>' | 'unresolved <id>'
# Normalises the model id: last path segment, @suffix dropped, lowercased, spaces removed.
# Resolves family with explicit known-ness from a SINGLE case statement (fleet-tplup).
_fleet_verdict_family_resolve() {
  local id="${1##*/}"
  id="${id%%@*}"
  id="${id,,}"
  id="${id//[[:space:]]/}"
  case "$id" in
    gemini*) printf 'known gemini' ;;
    claude*|opus*|sonnet*|haiku*|fable*) printf 'known claude' ;; # pi-claude-code-provider names Claude by VARIANT only (fleet-u7zzn): opus/sonnet/haiku/fable are all Claude, and the pool's Claude entries are in fleet.conf.
    deepseek*) printf 'known deepseek' ;;
    glm*) printf 'known glm' ;;
    qwen*) printf 'known qwen' ;;
    kimi*|k3) printf 'known kimi' ;;
    gpt*|o[0-9]*) printf 'known gpt' ;;
    grok*) printf 'known grok' ;;
    muse*) printf 'known muse' ;;
    inkling*) printf 'known inkling' ;;
    *) printf 'unresolved %s' "$id" ;;
  esac
}

# fleet_verdict_model_family <model-id> -> model family, not provider (fleet-hrjsh).
# Use the last path segment: providers can route different families and a model
# family can be served by different providers. Unknown models retain their ID.
fleet_verdict_model_family() {
  local status fam
  read -r status fam <<<"$(_fleet_verdict_family_resolve "$1")"
  printf '%s' "$fam"
}

# Return 0 only for a mapped family, determined directly by the resolver (fleet-tplup).
fleet_verdict_family_known() {
  local status _
  read -r status _ <<<"$(_fleet_verdict_family_resolve "$1")"
  [ "$status" = "known" ]
}

# Clearance must use this predicate, not unequal display strings: unresolved families count as same
# because they are no evidence of independence. The cadence's qualifying-review check must use it
# too when that work lands (remote/review-cadence.sh has no family comparison on main; its
# comparison is part of the parked fleet-9iltf redesign, and re-deriving it as string equality
# there is exactly the bug this bead fixes, one consumer over).
fleet_verdict_same_family() {
  local status1 fam1 status2 fam2
  read -r status1 fam1 <<<"$(_fleet_verdict_family_resolve "$1")"
  [ "$status1" = "known" ] || return 0
  read -r status2 fam2 <<<"$(_fleet_verdict_family_resolve "$2")"
  [ "$status2" = "known" ] || return 0
  [ "$fam1" = "$fam2" ]
}

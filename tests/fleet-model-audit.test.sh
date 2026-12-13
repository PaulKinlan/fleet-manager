#!/usr/bin/env bash
# Guards for bin/fleet-model-audit (fleet-r3j4). Plain bash, no framework.
# Run: bash tests/fleet-model-audit.test.sh
#
# The tool answers "was the model that ran the model that was asked for?" about records that CANNOT be trusted
# to hold the ask. Its most important property is not the MATCH case: it is that when it cannot ESTABLISH what
# ran it exits 3 and never 0, so a caller reading only the exit code cannot mistake "I could not tell" for
# "fine". Every UNKNOWN assertion below therefore checks the EXIT CODE, not just the message - a message alone
# is exactly how an instrument that cannot express the failure passes.
set -u
cd "$(dirname "$0")/.." || exit 2

TOOL=bin/fleet-model-audit
# HERE is defined because set -u is on and a case below has to run the tool from another directory: without it the
# expansion aborts with "unbound variable", and the first version of that case counted that abort as its pass
# (review P1, round 7).
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export FLEET_LANES_DIR="$ROOT/lanes" FLEET_RUNS_DIR="$ROOT/runs"
mkdir -p "$FLEET_LANES_DIR" "$FLEET_RUNS_DIR"

pass=0; fail=0
ok()  { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
no()  { printf '  FAIL  %s\n        %s\n' "$1" "${2:-}"; fail=$((fail + 1)); }

audit() { out=$(timeout 10 bash "$TOOL" "$@" 2>&1); rc=$?; }   # timeout: the tool must never hang on bad args

mkrun() {  # <name> <status-json>
  local d="$FLEET_RUNS_DIR/$1"; mkdir -p "$d"; printf '%s\n' "$2" > "$d/status.json"
}
status() { printf '{"runId":"%s","steps":[{"model":"%s","requestedModel":"%s"}]}' "$1" "$2" "$3"; }

echo "bin/fleet-model-audit (fleet-r3j4)"

# 1. the request was honoured; a thinking suffix is the same model, not a substitute
mkrun r-ok "$(status r-ok 'zai/glm-5.3:high' 'zai/glm-5.3')"
audit run r-ok --asked zai/glm-5.3
[ "$rc" = 0 ] && ok "1a a run served by the asked model exits 0" || no "1a honoured run exits 0" "rc=$rc out=$out"
printf '%s' "$out" | grep -qE "^MATCH " && ok "1b and says MATCH (anchored: 'MATCH' also appears inside 'MISMATCH')" || no "1b says MATCH" "$out"

# 2. THE SUBSTITUTION - the sighting this bead is named for
mkrun r-sub "$(status r-sub 'antigravity/gemini-3.8-flash:high' 'antigravity/gemini-3.8-flash')"
audit run r-sub --asked qwen-token-plan-individual/qwen3.8-max
[ "$rc" = 1 ] && ok "2a a substituted run exits 1" || no "2a substitution exits 1" "rc=$rc out=$out"
printf '%s' "$out" | grep -q "NOT attributable" && ok "2b and says the result cannot be attributed to what was asked" || no "2b says not attributable" "$out"
printf '%s' "$out" | grep -q "gemini" && ok "2c naming what actually ran" || no "2c names the substitute" "$out"

# 3. FALSE MATCH FROM AN UNOBSERVED MODEL (review P1, first version). requestedModel is the field the
#    substitution OVERWRITES, so a record carrying only that must be UNKNOWN even when it equals the ask.
d="$FLEET_RUNS_DIR/r-reqonly"; mkdir -p "$d"
printf '{"runId":"r-reqonly","steps":[{"requestedModel":"zai/glm-5.3"}]}\n' > "$d/status.json"
audit run r-reqonly --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "3a a record that names no OBSERVED model is UNKNOWN (3), not a match - requestedModel is not evidence" || no "3a observed-model required" "rc=$rc out=$out"
printf '%s' "$out" | grep -q "no observed model" && ok "3b and says which field was missing" || no "3b names the missing field" "$out"

# 4. no record of what ran at all
audit run r-absent --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "4a a missing run directory is UNKNOWN (3)" || no "4a missing run -> 3" "rc=$rc out=$out"
mkrun r-empty '{"runId":"r-empty","steps":[{}]}'
audit run r-empty --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "4b steps[0] without a model is UNKNOWN (3)" || no "4b no model -> 3" "rc=$rc out=$out"

# 5. the ask cannot be taken from the record, and a bad --asked must not hang (review P2: 'shift 2' with one
#    argument left fails, shifts nothing, and the option loop spins forever)
mkrun r-ok2 "$(status r-ok2 'zai/glm-5.3' 'zai/glm-5.3')"
audit run r-ok2
[ "$rc" = 2 ] && ok "5a run without --asked is a usage error (2)" || no "5a needs --asked" "rc=$rc out=$out"
audit run r-ok2 --asked
[ "$rc" = 2 ] && ok "5b --asked with NO value is a usage error (2) and does not hang" || no "5b --asked without a value" "rc=$rc (124 = hung) out=$out"
audit run r-ok2 --asked "   "
[ "$rc" = 2 ] && ok "5c a whitespace-only --asked is refused rather than compared to nothing" || no "5c whitespace ask" "rc=$rc out=$out"
audit run r-ok2 --asked "  zai/glm-5.3  "
[ "$rc" = 0 ] && ok "5d surrounding whitespace in the ask is trimmed, not a false mismatch" || no "5d ask trimmed" "rc=$rc out=$out"

# 6. AN OBSERVATION THAT CONTRADICTS THE RECORD IS A MISMATCH, NOT A NOTE (review P1, first version printed a
#    NOTE and then still exited 0, which is a verdict nobody can act on)
mkrun r-mid "$(status r-mid 'zai/glm-5.3' 'zai/glm-5.3')"
printf '{"type":"x","model":"zai/glm-5.3"}\n{"type":"x","model":"antigravity/gemini-3.8-flash"}\n' > "$FLEET_RUNS_DIR/r-mid/events.jsonl"
audit run r-mid --asked zai/glm-5.3
[ "$rc" = 1 ] && ok "6a a mid-run switch in the events is MISMATCH (1), not a note beside a MATCH" || no "6a mid-run switch" "rc=$rc out=$out"
printf '%s' "$out" | grep -q "events name antigravity/gemini-3.8-flash" && ok "6b and it names the model the events recorded" || no "6b names the event model" "$out"
mkrun r-midsame "$(status r-midsame 'zai/glm-5.3:high' 'zai/glm-5.3')"
printf '{"type":"x","model":"zai/glm-5.3"}\n{"type":"x","model":"zai/glm-5.3:high"}\n' > "$FLEET_RUNS_DIR/r-midsame/events.jsonl"
audit run r-midsame --asked zai/glm-5.3
[ "$rc" = 0 ] && ok "6c several events naming the SAME model are not a mismatch" || no "6c same model twice" "rc=$rc out=$out"

# 7. CASE-ONLY DIFFERENCES ARE NOT A MATCH: ids in this fleet carry mixed case, so it is a difference that
#    cannot be resolved here - UNKNOWN, neither a match nor a substitution.
mkrun r-case "$(status r-case 'zai/glm-5.3' 'zai/glm-5.3')"
audit run r-case --asked 'ZAI/GLM-5.3'
[ "$rc" = 3 ] && ok "7a a case-only difference is UNKNOWN (3), not a match" || no "7a case-only" "rc=$rc out=$out"
mkrun r-tag "$(status r-tag 'zai/glm-5.3' 'zai/glm-5.3')"
audit run r-tag --asked 'zai/glm-5.3:free'
[ "$rc" = 1 ] && ok "7b a non-thinking colon tag is NOT stripped, so ':free' is a different model" || no "7b tag not stripped" "rc=$rc out=$out"

# 8. LANES. <lane>.model is a MUTABLE POINTER, not a record of the ask (fleet-kf7u), so there are two
#    questions and the output must say which it answered.
mkturns() {  # <lane> <model>...
  local lane=$1; shift; local i=0 m
  : > "$FLEET_LANES_DIR/$lane.turns.jsonl"
  for m in "$@"; do
    i=$((i+1))
    printf '{"at":"2026-10-11T00:0%d:00Z","model":"%s","host":"sdk"}\n' "$i" "$m" >> "$FLEET_LANES_DIR/$lane.turns.jsonl"
  done
}
printf 'deepseek/deepseek-flash' > "$FLEET_LANES_DIR/pl-point.model"; mkturns pl-point deepseek/deepseek-flash
audit lane pl-point
[ "$rc" = 0 ] && printf '%s' "$out" | grep -qE "^MATCH " && ok "8a a lane whose pointer matches its most recent turn exits 0" || no "8a pointer mode" "rc=$rc out=$out"
printf '%s' "$out" | grep -q "pointer vs what its most recent turn ran" && ok "8b and SAYS it compared the pointer with the last turn, not with an ask" || no "8b names the question" "$out"
printf 'deepseek/deepseek-flash' > "$FLEET_LANES_DIR/pl-sub.model"; mkturns pl-sub kimi/k3
audit lane pl-sub
[ "$rc" = 1 ] && ok "8c a lane pointed at one model whose last turn ran another exits 1" || no "8c pointer mismatch" "rc=$rc out=$out"

# THE KF7U CASE, on a fixture shaped like the real data
printf 'deepseek/deepseek-flash' > "$FLEET_LANES_DIR/pl-hist.model"; mkturns pl-hist kimi/k3 deepseek/deepseek-flash
audit lane pl-hist
[ "$rc" = 0 ] && ok "8d pointer mode reports the most recent turn" || no "8d pointer mode" "rc=$rc out=$out"
audit lane pl-hist --asked deepseek/deepseek-flash
[ "$rc" = 1 ] && ok "8e --asked checks EVERY turn, so a historical turn on another model is MISMATCH (1)" || no "8e history mismatch" "rc=$rc out=$out"
printf '%s' "$out" | grep -q "ran a turn on kimi/k3" && ok "8f and names the turn that ran another model" || no "8f names the historical model" "$out"
audit lane pl-hist --asked kimi/k3
[ "$rc" = 1 ] && ok "8g asking for the other model is also a mismatch, because one turn ran deepseek" || no "8g both directions" "rc=$rc out=$out"
printf 'kimi/k3' > "$FLEET_LANES_DIR/pl-all.model"; mkturns pl-all kimi/k3 kimi/k3
audit lane pl-all --asked kimi/k3
[ "$rc" = 0 ] && printf '%s' "$out" | grep -qE "^MATCH " && ok "8h every turn matching the ask exits 0" || no "8h all turns match" "rc=$rc out=$out"

# 9. WHAT CANNOT BE ESTABLISHED IS UNKNOWN - exit code asserted, never just the message
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-noturns.model"
audit lane l-noturns
[ "$rc" = 3 ] && ok "9a a lane with NO turn record is UNKNOWN (3)" || no "9a no turn record" "rc=$rc out=$out"
printf '%s' "$out" | grep -q "no turn record" && ok "9b and says what is missing" || no "9b names the gap" "$out"

# AN EMPTY OR ALL-BLANK HISTORY CHECKED NOTHING, so it must not read as a pass (review P1). The old loop simply
# ran zero times, left both accumulators empty and returned 0.
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-emptyhist.model"; : > "$FLEET_LANES_DIR/l-emptyhist.turns.jsonl"
audit lane l-emptyhist --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9c an EMPTY turn record under --asked is UNKNOWN (3): zero turns verified is not a pass" || no "9c empty history" "rc=$rc out=$out"
printf '\n\n' > "$FLEET_LANES_DIR/l-blankhist.turns.jsonl"; printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-blankhist.model"
audit lane l-blankhist --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9d an all-blank turn record under --asked is UNKNOWN (3)" || no "9d blank history" "rc=$rc out=$out"

# AN UNTERMINATED FINAL LINE IS A RECORD TOO (review P1): `read` does not process a last line without a newline,
# so a final mismatching or malformed turn used to be skipped entirely.
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-unterm.model"
printf '{"at":"x","model":"zai/glm-5.3"}\n{"at":"y","model":"kimi/k3"}' > "$FLEET_LANES_DIR/l-unterm.turns.jsonl"
audit lane l-unterm --asked zai/glm-5.3
[ "$rc" = 1 ] && ok "9e an UNTERMINATED final mismatching turn is detected (1)" || no "9e unterminated last turn" "rc=$rc out=$out"
printf '{"at":"x","model":"zai/glm-5.3"}\n{"at":"y","model":' > "$FLEET_LANES_DIR/l-untermbad.turns.jsonl"; printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-untermbad.model"
audit lane l-untermbad --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9f an UNTERMINATED malformed final turn is UNKNOWN (3)" || no "9f unterminated malformed" "rc=$rc out=$out"

# A RECORD THAT ONLY LOOKS LIKE JSON IS NOT A RECORD (review P1). The old extractor matched a substring, so a
# truncated record still established a MATCH.
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-trunc.model"
printf '{"at":"x","model":"zai/glm-5.3"}\n' > "$FLEET_LANES_DIR/l-trunc.turns.jsonl"
printf '{"at":"y","model":"zai/glm-5.3"' > "$FLEET_LANES_DIR/l-trunc2.turns.jsonl"; printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-trunc2.model"
audit lane l-trunc2
[ "$rc" = 3 ] && ok "9g a truncated JSON record (no closing brace) is UNKNOWN (3), not a match" || no "9g truncated record" "rc=$rc out=$out"
audit lane l-trunc2 --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9h and under --asked it is UNKNOWN too, rather than a matched substring" || no "9h truncated under asked" "rc=$rc out=$out"
printf '{"at":"x","model":null}\n' > "$FLEET_LANES_DIR/l-null.turns.jsonl"; printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-null.model"
audit lane l-null --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9i a record whose model is null is UNKNOWN (3)" || no "9i null model" "rc=$rc out=$out"

# AN EXPLICITLY SUPPLIED EMPTY --asked IS A USAGE ERROR, not a silent fallback to pointer mode (review P1)
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-empty-ask.model"; mkturns l-empty-ask zai/glm-5.3
audit lane l-empty-ask --asked ""
[ "$rc" = 2 ] && ok "9j --asked with an EMPTY value is a usage error (2), not a silent pointer check" || no "9j empty asked" "rc=$rc out=$out"
audit lane l-empty-ask --asked "   "
[ "$rc" = 2 ] && ok "9k and whitespace-only is refused the same way" || no "9k blank asked" "rc=$rc out=$out"

# A MISMATCH AND A GAP ARE BOTH PRINTED (review P2): the mismatch decides the exit code, but returning straight
# after it hid the unreadable turn from the output.
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-mixed.model"
printf '{"at":"x","model":"kimi/k3"}\n{"at":"y","model":\n' > "$FLEET_LANES_DIR/l-mixed.turns.jsonl"
audit lane l-mixed --asked zai/glm-5.3
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q "^MISMATCH" && printf '%s' "$out" | grep -q "^UNKNOWN" && ok "9l the mismatch decides the exit code AND the unreadable turn is still printed" || no "9l both findings printed" "rc=$rc out=$out"

# A COMPLETE JSON PREFIX WITH TRAILING GARBAGE IS NOT A RECORD (review P1, round 3): jq prints the model from the
# first complete value and only THEN fails on the rest, so the line could MATCH while not being a record at all.
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-garbage.model"
printf '{"at":"x","model":"zai/glm-5.3"} garbage\n' > "$FLEET_LANES_DIR/l-garbage.turns.jsonl"
audit lane l-garbage
[ "$rc" = 3 ] && ok "9m a valid JSON object followed by trailing garbage is UNKNOWN (3), not a match" || no "9m trailing garbage" "rc=$rc out=$out"
audit lane l-garbage --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9n and under --asked too" || no "9n trailing garbage asked" "rc=$rc out=$out"

# A BLANK LINE AMONG VALID TURNS IS AN UNACCOUNTED-FOR LINE, not one to skip silently (review P1, round 3)
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-blankmid.model"
printf '{"model":"zai/glm-5.3"}\n\n{"model":"zai/glm-5.3"}\n' > "$FLEET_LANES_DIR/l-blankmid.turns.jsonl"
audit lane l-blankmid --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9o a blank line among valid matching turns is UNKNOWN (3), not a pass" || no "9o blank amid valid" "rc=$rc out=$out"

# A CONTROL CHARACTER INSIDE THE MODEL IS NOT THE MODEL (review P1, round 3): -r unescapes it and the command
# substitution strips the trailing newline, so the observed string compared equal to one without it.
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-ctl.model"
printf '{"model":"zai/glm-5.3\\n"}\n' > "$FLEET_LANES_DIR/l-ctl.turns.jsonl"
audit lane l-ctl
[ "$rc" = 3 ] && ok "9p a model value containing a newline is UNKNOWN (3) rather than compared as the same id" || no "9p control character" "rc=$rc out=$out"
audit lane l-ctl --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9q and under --asked too" || no "9q control character asked" "rc=$rc out=$out"

# TWO JSON OBJECTS ON ONE LINE IS NOT ONE RECORD (review P1, round 4): the first emitted nothing, the second
# emitted the model, so counting OUTPUT LINES read the line as a single record and it could MATCH.
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-two.model"
printf '{"at":"x"} {"model":"zai/glm-5.3"}\n' > "$FLEET_LANES_DIR/l-two.turns.jsonl"
audit lane l-two
[ "$rc" = 3 ] && ok "9r two JSON objects on one line is UNKNOWN (3), not a match on the second one" || no "9r two objects" "rc=$rc out=$out"
audit lane l-two --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9s and under --asked too" || no "9s two objects asked" "rc=$rc out=$out"
# The CLEAN TWIN, so the reason is established rather than a blanket rejection (review test note, round 4)
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-one.model"
printf '{"at":"x","model":"zai/glm-5.3"}\n' > "$FLEET_LANES_DIR/l-one.turns.jsonl"
audit lane l-one
[ "$rc" = 0 ] && ok "9t the very same line as ONE object still MATCHES, so 9r is about the extra value, not the shape" || no "9t clean twin" "rc=$rc out=$out"

# A LITERAL NUL BYTE CANNOT SURVIVE A SHELL READ (review P1, round 4): bash drops it, so the model compared as the
# id WITHOUT it. The escaped form is covered by 9p; this is the literal file byte, which is a different path.
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-nul.model"
printf '{"at":"x","model":"zai/glm-5.3\0"}\n' > "$FLEET_LANES_DIR/l-nul.turns.jsonl"
audit lane l-nul
[ "$rc" = 3 ] && ok "9u a literal NUL byte in the record is UNKNOWN (3), not read as the id without it" || no "9u literal NUL" "rc=$rc out=$out"
audit lane l-nul --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9v and under --asked too" || no "9v literal NUL asked" "rc=$rc out=$out"
audit lane l-one --asked zai/glm-5.3
[ "$rc" = 0 ] && ok "9w while the same record without the NUL matches, which is why 9u names the NUL as the reason" || no "9w NUL twin" "rc=$rc out=$out"

# INVALID UTF-8 IS NORMALISED BY jq (review P1, round 5, MEASURED): jq replaced a raw 0xFF byte with U+FFFD, so a
# record carrying the malformed byte compared EQUAL to a pointer carrying the real U+FFFD - rc 0, MATCH, between
# two different byte sequences. The NUL and control-character guards cannot see it, because the substitution
# happens inside jq before either runs.
printf 'a\xef\xbf\xbdb' > "$FLEET_LANES_DIR/l-invalid.model"
printf '{"model":"a\xffb"}\n' > "$FLEET_LANES_DIR/l-invalid.turns.jsonl"
audit lane l-invalid
[ "$rc" = 3 ] && ok "9x a record that is not valid UTF-8 is UNKNOWN (3), not normalised into a match" || no "9x invalid utf8" "rc=$rc out=$out"
audit lane l-invalid --asked a$(printf '\xef\xbf\xbd')b
[ "$rc" = 3 ] && ok "9y and under --asked too" || no "9y invalid utf8 asked" "rc=$rc out=$out"
printf 'a\xef\xbf\xbdb' > "$FLEET_LANES_DIR/l-fffd.model"
printf '{"model":"a\xef\xbf\xbdb"}\n' > "$FLEET_LANES_DIR/l-fffd.turns.jsonl"
audit lane l-fffd
[ "$rc" = 0 ] && ok "9z the PROPERLY ENCODED U+FFFD still matches, so 9x is about the malformed byte, not the character" || no "9z clean fffd" "rc=$rc out=$out"

# DUPLICATE "model" KEYS CONTRADICT THEMSELVES, AND jq SILENTLY KEEPS THE LAST (review P1, round 5, MEASURED):
# {"model":"kimi/k3","model":"zai/glm-5.3"} MATCHED a zai/glm-5.3 pointer while also naming kimi/k3, and the
# reverse order gave MISMATCH - so the verdict depended on key ORDER inside a record that contradicts itself.
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-dup1.model"
printf '{"model":"kimi/k3","model":"zai/glm-5.3"}\n' > "$FLEET_LANES_DIR/l-dup1.turns.jsonl"
audit lane l-dup1
[ "$rc" = 3 ] && ok "9A a turn carrying TWO model keys is UNKNOWN (3), not collapsed to the last one" || no "9A duplicate keys" "rc=$rc out=$out"
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-dup2.model"
printf '{"model":"zai/glm-5.3","model":"kimi/k3"}\n' > "$FLEET_LANES_DIR/l-dup2.turns.jsonl"
audit lane l-dup2
[ "$rc" = 3 ] && ok "9B and the answer does not depend on key ORDER: the reverse order is UNKNOWN too, where it used to be MISMATCH" || no "9B duplicate keys reversed" "rc=$rc out=$out"
audit lane l-dup2 --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9C under --asked too" || no "9C duplicate keys asked" "rc=$rc out=$out"

# RUN MODE: status.json must be exactly one complete object (review P1, round 5, MEASURED) - the same prefix bug
# the lane mode had, unfixed here: {"steps":[{"model":"zai/glm-5.3"}]} followed by INVALID returned rc 0 MATCH.
d="$FLEET_RUNS_DIR/r-invalid"; mkdir -p "$d"
printf '{"steps":[{"model":"zai/glm-5.3"}]}\nINVALID\n' > "$d/status.json"
audit run r-invalid --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9D a status.json that is not one complete object is UNKNOWN (3), not a match on its prefix" || no "9D invalid status" "rc=$rc out=$out"
mkrun r-twin "$(status r-twin 'zai/glm-5.3' 'zai/glm-5.3')"
audit run r-twin --asked zai/glm-5.3
[ "$rc" = 0 ] && ok "9E and the same status.json without the trailing garbage still MATCHES, so 9D is about the extra bytes" || no "9E status twin" "rc=$rc out=$out"

# AN ESCAPED DUPLICATE KEY IS STILL A DUPLICATE (review P2, round 5, MEASURED): {"model":"kimi/k3","\u006dodel":
# "zai/glm-5.3"} returned rc 0 MATCH against a zai/glm-5.3 pointer, because the textual count cannot see a key that
# only becomes "model" after jq decodes the escape. Detected with a real parser (object_pairs_hook), which sees the
# pairs before any dict collapses them.
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-esc.model"
printf '{"model":"kimi/k3","\\u006dodel":"zai/glm-5.3"}\n' > "$FLEET_LANES_DIR/l-esc.turns.jsonl"
audit lane l-esc
[ "$rc" = 3 ] && ok "9F an ESCAPED duplicate key is UNKNOWN (3), not read as the last spelling" || no "9F escaped dup" "rc=$rc out=$out"
printf '{"model":"zai/glm-5.3"}\n' > "$FLEET_LANES_DIR/l-plain.turns.jsonl"
printf 'zai/glm-5.3' > "$FLEET_LANES_DIR/l-plain.model"
audit lane l-plain
[ "$rc" = 0 ] && ok "9G and a record with ONE model key still matches, so 9F is not a blanket rejection" || no "9G plain control" "rc=$rc out=$out"

# RUN MODE MUST NOT COMPARE A COERCED VALUE (review P2, round 5, MEASURED): lane mode required a plain string with
# no control characters and run mode required neither, so a numeric steps[0].model matched an ask of "12345".
d="$FLEET_RUNS_DIR/r-num"; mkdir -p "$d"; printf '{"steps":[{"model":12345}]}\n' > "$d/status.json"
audit run r-num --asked 12345
[ "$rc" = 3 ] && ok "9H a numeric observed model is UNKNOWN (3) instead of coerced to a string and matched" || no "9H numeric model" "rc=$rc out=$out"

# AN EVENT THAT CONTRADICTS THE RECORD MUST BE SEEN (review P2, round 5, MEASURED): models_in scanned the raw bytes
# for a LITERAL "model" key, so an escaped spelling or tab whitespace made the contradiction invisible.
for variant in esc tab; do
  d="$FLEET_RUNS_DIR/r-ev-$variant"; mkdir -p "$d"
  printf '{"steps":[{"model":"zai/glm-5.3"}]}\n' > "$d/status.json"
  if [ "$variant" = esc ]; then printf '{"mod\\u0065l":"kimi/k3"}\n' > "$d/events.jsonl"
  else printf '{"model"\t:\t"kimi/k3"}\n' > "$d/events.jsonl"; fi
  audit run "r-ev-$variant" --asked zai/glm-5.3
  [ "$rc" = 1 ] && ok "9I ($variant) an event naming kimi/k3 with the key spelled differently is a MISMATCH (1), not invisible" || no "9I event $variant" "rc=$rc out=$out"
done
d="$FLEET_RUNS_DIR/r-ev-bad"; mkdir -p "$d"
printf '{"steps":[{"model":"zai/glm-5.3"}]}\n' > "$d/status.json"; printf 'not json\n' > "$d/events.jsonl"
audit run r-ev-bad --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9J an UNPARSEABLE event line is UNKNOWN (3), because its content could settle the question" || no "9J unparseable event" "rc=$rc out=$out"

# NO iconv IS NOT A LICENCE TO MATCH (review P2, round 5, MEASURED): with iconv hidden the tool warned once and
# then matched a malformed byte against the real U+FFFD. It must fail CLOSED.
BARE="$ROOT/bare-bin"; mkdir -p "$BARE"
for _t in jq grep sed head tail tr wc printf date cat awk cut; do _p=$(command -v "$_t") && ln -sf "$_p" "$BARE/$_t"; done
printf 'a\xef\xbf\xbdb' > "$FLEET_LANES_DIR/l-noiconv.model"
printf '{"model":"a\xffb"}\n' > "$FLEET_LANES_DIR/l-noiconv.turns.jsonl"
# timeout and env are invoked by ABSOLUTE path, because the point of this case is to run with a PATH that does not
# contain iconv - and the first version of it hid timeout from the test itself, collecting rc 127 instead.
_TO=$(command -v timeout); _ENV=$(command -v env); _BASH=$(command -v bash)
out=$("$_ENV" PATH="$BARE" "$_TO" 20 "$_BASH" "$TOOL" lane l-noiconv 2>&1); rc=$?
[ "$rc" = 3 ] && ok "9K with iconv unreadable, an invalid-UTF-8 record is UNKNOWN (3) - fail closed, not fail open" || no "9K no-iconv" "rc=$rc out=$out"

# A VALID NON-OBJECT EVENT IS NOT "NOTHING TO READ" (review P2, round 5, MEASURED): only a PARSE FAILURE was
# reported, so a line that parsed to an array or a number was silently skipped and a contradiction inside it was
# invisible. "I could not read it" and "there was nothing to read" must not be the same sentence.
for variant in array number; do
  d="$FLEET_RUNS_DIR/r-nonobj-$variant"; mkdir -p "$d"
  printf '{"steps":[{"model":"zai/glm-5.3"}]}\n' > "$d/status.json"
  if [ "$variant" = array ]; then printf '[{"model":"kimi/k3"}]\n' > "$d/events.jsonl"
  else printf '12345\n' > "$d/events.jsonl"; fi
  audit run "r-nonobj-$variant" --asked zai/glm-5.3
  [ "$rc" = 3 ] && ok "9L ($variant) an event that is valid JSON but not an OBJECT is UNKNOWN (3), not skipped" || no "9L nonobject $variant" "rc=$rc out=$out"
done
# The events are held to the same value rule as the records: a control-bearing model is not a fact about what ran.
d="$FLEET_RUNS_DIR/r-ev-ctl"; mkdir -p "$d"
printf '{"steps":[{"model":"zai/glm-5.3"}]}\n' > "$d/status.json"; # %s as the FORMAT-ARGUMENT, not the format: printf does not process escapes in an argument, so the file gets the
# literal \u0007 escape and the JSON is VALID - the first version of this fixture let printf emit a raw BEL byte,
# which made the JSON invalid and meant the test exercised the PARSE failure while claiming to test the control
# character. It would have passed with the control rule deleted (review P2, round 5).
printf '%s\n' '{"model":"zai/glm-5.3\u0007"}' > "$d/events.jsonl"
audit run r-ev-ctl --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9M an event model carrying a control character is UNKNOWN (3)" || no "9M control event" "rc=$rc out=$out"
# And to the same byte-level rules: an invalid-UTF-8 event must not be normalised by jq the way an invalid record was.
d="$FLEET_RUNS_DIR/r-ev-bytes"; mkdir -p "$d"
printf '{"steps":[{"model":"zai/glm-5.3"}]}\n' > "$d/status.json"; printf '{"model":"a\xffb"}\n' > "$d/events.jsonl"
audit run r-ev-bytes --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9N an event file that is not valid UTF-8 is UNKNOWN (3)" || no "9N event bytes" "rc=$rc out=$out"
# A DUPLICATE NESTED INSIDE status.json (review P2, round 5): the line-level rule only ever looked at a turn LINE.
d="$FLEET_RUNS_DIR/r-nested-dup"; mkdir -p "$d"
printf '{"steps":[{"model":"kimi/k3","model":"zai/glm-5.3"}]}\n' > "$d/status.json"
audit run r-nested-dup --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9O a duplicate key NESTED inside status.json is UNKNOWN (3), where nothing looked before" || no "9O nested dup" "rc=$rc out=$out"
# NO PARSER, NO MATCH (review P2, round 5, the reviewer's ruling): without a parser that exposes the key PAIRS the
# question cannot be answered, so it must be UNKNOWN rather than a textual heuristic that misses escaped keys.
NOPY="$ROOT/no-python-bin"; mkdir -p "$NOPY"
for _t in jq grep sed head tail tr wc printf date cat awk cut iconv; do _p=$(command -v "$_t") && ln -sf "$_p" "$NOPY/$_t"; done
out=$("$_ENV" PATH="$NOPY" "$_TO" 20 "$_BASH" "$TOOL" lane l-plain 2>&1); rc=$?
[ "$rc" = 3 ] && ok "9P without a pair-exposing parser, a lane record is UNKNOWN (3) - no heuristic is allowed to imply a match" || no "9P no python3 lane" "rc=$rc out=$out"
out=$("$_ENV" PATH="$NOPY" "$_TO" 20 "$_BASH" "$TOOL" run r-ok --asked zai/glm-5.3 2>&1); rc=$?
[ "$rc" = 3 ] && ok "9Q and so is a run status, for the same reason" || no "9Q no python3 run" "rc=$rc out=$out"

# A PRESENT-BUT-UNUSABLE EVENT FIELD IS NOT AN ABSENT ONE (review P2, round 5, MEASURED): {"model":null},
# {"model":false} and {"model":""} made `.model // empty` skip the type check entirely and the run returned
# rc 0 MATCH. An object with NO "model" property may be metadata and is still ignored - both directions are
# asserted, because a rule that rejects metadata would be a different bug.
for variant in null false empty num; do
  d="$FLEET_RUNS_DIR/r-badfield-$variant"; mkdir -p "$d"
  printf '{"steps":[{"model":"zai/glm-5.3"}]}\n' > "$d/status.json"
  case $variant in
    null)  printf '%s\n' '{"model":null}' > "$d/events.jsonl" ;;
    false) printf '%s\n' '{"model":false}' > "$d/events.jsonl" ;;
    empty) printf '%s\n' '{"model":""}' > "$d/events.jsonl" ;;
    num)   printf '%s\n' '{"model":7}' > "$d/events.jsonl" ;;
  esac
  audit run "r-badfield-$variant" --asked zai/glm-5.3
  [ "$rc" = 3 ] && ok "9R ($variant) an event whose model field is PRESENT but unusable is UNKNOWN (3), not skipped" || no "9R badfield $variant" "rc=$rc out=$out"
done
d="$FLEET_RUNS_DIR/r-metadata"; mkdir -p "$d"
printf '{"steps":[{"model":"zai/glm-5.3"}]}\n' > "$d/status.json"; printf '%s\n' '{"at":"2026-10-11T00:00:00Z","note":"no model here"}' > "$d/events.jsonl"
audit run r-metadata --asked zai/glm-5.3
[ "$rc" = 0 ] && ok "9S while an event with NO model property is metadata and is still ignored" || no "9S metadata" "rc=$rc out=$out"
# And the events file gets the SAME duplicate-key rule as the status (review P2, round 5): applying a rule in one
# place and not its sibling is the asymmetry that produced most of this round.
d="$FLEET_RUNS_DIR/r-evdup"; mkdir -p "$d"
printf '{"steps":[{"model":"zai/glm-5.3"}]}\n' > "$d/status.json"
printf '%s\n' '{"model":"kimi/k3","model":"zai/glm-5.3"}' > "$d/events.jsonl"
audit run r-evdup --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9T an event with a DUPLICATE model key is UNKNOWN (3), like the status" || no "9T event dup" "rc=$rc out=$out"
# And a DEL character, which the earlier range check missed.
d="$FLEET_RUNS_DIR/r-evdel"; mkdir -p "$d"
printf '{"steps":[{"model":"zai/glm-5.3"}]}\n' > "$d/status.json"
printf '%s\n' '{"model":"zai/glm-5.3\u007f"}' > "$d/events.jsonl"
audit run r-evdel --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9U an event model carrying DEL is UNKNOWN (3) - the range check covered C0 and not DEL" || no "9U DEL event" "rc=$rc out=$out"
# And an escaped LF in the STATUS, which is the same rule on the other side. THE FIXTURE IS VERIFIED AS JSON IN
# THE TEST: the first version of this case contained what could be a physical newline inside the quoted string, so
# its exit 3 could have come from the syntax check while claiming to test decoded-value validation - the third time
# this session a check of mine passed for a reason other than the one it names (review P2, round 5).
d="$FLEET_RUNS_DIR/r-stlf"; mkdir -p "$d"
printf '%s\n' '{"steps":[{"model":"zai/glm-5.3\nb"}]}' > "$d/status.json"
if jq -e . "$d/status.json" >/dev/null 2>&1; then ok "9V(a) the escaped-LF fixture is VALID JSON, so the case exercises the control rule and not the parser"
else no "9V(a) fixture is valid json" "$(cat -v "$d/status.json")"; fi
audit run r-stlf --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9V a status model carrying an escaped LF is UNKNOWN (3)" || no "9V status LF" "rc=$rc out=$out"
# THE TERMINAL VARIANT, which is the actual P1 the reviewer found: bash strips a TRAILING newline from a command
# substitution, so this value reached the comparison looking clean. The fixture must be valid JSON too - asserted.
d="$FLEET_RUNS_DIR/r-stlf-tail"; mkdir -p "$d"
printf '%s\n' '{"steps":[{"model":"zai/glm-5.3\n"}]}' > "$d/status.json"
if jq -e . "$d/status.json" >/dev/null 2>&1; then ok "9W(a) the TERMINAL-LF fixture is VALID JSON" ; else no "9W(a) fixture is valid json" "$(cat -v "$d/status.json")"; fi
audit run r-stlf-tail --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9W a TRAILING escaped LF is UNKNOWN (3) - bash strips it from the substitution, so the check must happen inside jq" || no "9W trailing LF" "rc=$rc out=$out"
# A DEL IN THE TURN, WITH A CLEAN POINTER (review P2, round 10): the first version of this put DEL in the POINTER
# as well, and the pointer validation refuses before the turn is ever compared - so the case returned 3 even with
# the turn's DEL check deleted, and it was not evidence of the thing it named. Split, so each guard is exercised
# on its own input: this one has a clean pointer and a DEL turn, which only the turn rule can refuse.
printf 'zai/glm-5.3\n' > "$FLEET_LANES_DIR/l-del.model"; printf '%s\n' '{"model":"zai/glm-5.3\u007f"}' > "$FLEET_LANES_DIR/l-del.turns.jsonl"
audit lane l-del
[ "$rc" = 3 ] && ok "9X a DEL at the end of a lane TURN is UNKNOWN (3) - the lane rule covered C0 and stopped there" || no "9X lane turn DEL" "rc=$rc out=$out"
# ...and the DEL in the POINTER needs its own case, with a clean turn, or the pointer guard is never isolated.
printf 'zai/glm-5.3\177' > "$FLEET_LANES_DIR/l-delptr.model"; printf '%s\n' '{"model":"zai/glm-5.3"}' > "$FLEET_LANES_DIR/l-delptr.turns.jsonl"
audit lane l-delptr
[ "$rc" = 3 ] && ok "9Xb and a DEL in the POINTER, with a clean turn, is refused by the pointer rule (3)" || no "9Xb pointer DEL" "rc=$rc out=$out"
# And ORDINARY MULTI-EVENT JSONL must NOT be read as duplicate-keyed: parsing the whole file as one JSON value made
# python raise "Extra data" on the second object, which was reported as a duplicate (review P1, round 5).
d="$FLEET_RUNS_DIR/r-ev-multi"; mkdir -p "$d"
printf '{"steps":[{"model":"zai/glm-5.3"}]}\n' > "$d/status.json"
{ printf '%s\n' '{"model":"zai/glm-5.3","at":"t1"}'; printf '%s\n' '{"model":"zai/glm-5.3","at":"t2"}'; } > "$d/events.jsonl"
audit run r-ev-multi --asked zai/glm-5.3
[ "$rc" = 0 ] && ok "9Y two ordinary events naming the asked model are a MATCH (0), not a duplicate-key report" || no "9Y multi events" "rc=$rc out=$out"
# and a duplicate on the SECOND line must still be found, so the per-line rule did not weaken it
d="$FLEET_RUNS_DIR/r-ev-multi-dup"; mkdir -p "$d"
printf '{"steps":[{"model":"zai/glm-5.3"}]}\n' > "$d/status.json"
{ printf '%s\n' '{"model":"zai/glm-5.3","at":"t1"}'; printf '%s\n' '{"model":"kimi/k3","model":"zai/glm-5.3"}'; } > "$d/events.jsonl"
audit run r-ev-multi-dup --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9Z a duplicate on a LATER event line is still UNKNOWN (3)" || no "9Z later dup" "rc=$rc out=$out"

# A SHELL GLOB MUST NOT REWRITE AN OBSERVED MODEL (review P1, round 6, MEASURED): `for m in $(...)` expands the
# observed model as a PATHNAME, so with a file named p/model in the working directory an event recording p/mod*
# was expanded into that filename and the run reported rc 0 MATCH for a model it never ran.
mkdir -p "$ROOT/globdir/p"; : > "$ROOT/globdir/p/model"
d="$FLEET_RUNS_DIR/r-glob"; mkdir -p "$d"
printf '%s\n' '{"steps":[{"model":"p/model"}]}' > "$d/status.json"
printf '%s\n' '{"model":"p/mod*"}' > "$d/events.jsonl"
# The tool is invoked by ABSOLUTE path here: this case has to run from a directory that contains the glob target,
# and the first version of it used the relative $TOOL, so the cd hid the tool and collected rc 127 - a test that
# failed for a reason unrelated to what it tests, the same shape as the fixture bugs it is meant to catch.
( cd "$ROOT/globdir" && out=$(timeout 20 bash "$HERE/bin/fleet-model-audit" run r-glob --asked p/model 2>&1); echo $? > "$ROOT/globdir/rc"; echo "$out" > "$ROOT/globdir/out" )
grc=$(cat "$ROOT/globdir/rc"); gout=$(cat "$ROOT/globdir/out")
# The ASK and the STATUS agree, so a glob-expanding implementation returns 0 here; the event says p/mod*, which is
# not p/model. Any exit that is not a mismatch or UNKNOWN is the false pass.
# SPECIFIC, not "not a MATCH": the first version accepted rc 1, and rc 1 was the UNBOUND $HERE abort, so the tool
# never ran at all. It must be a MISMATCH that NAMES the event's model, and the output must not be a shell error.
if [ "$grc" = 1 ] && printf '%s' "$gout" | grep -q 'p/mod' && ! printf '%s' "$gout" | grep -qi "no such file\|unbound"; then
  ok "9AA an event model containing a glob character is NOT expanded into a local filename - MISMATCH naming p/mod*"
else
  no "9AA glob expansion" "rc=$grc out=$(printf '%s' "$gout" | head -2)"
fi
# A model ID containing a SPACE must not be split into two words either.
d="$FLEET_RUNS_DIR/r-space"; mkdir -p "$d"
printf '%s\n' '{"steps":[{"model":"p/model"}]}' > "$d/status.json"
printf '%s\n' '{"model":"p/od d"}' > "$d/events.jsonl"
audit run r-space --asked p/model
[ "$rc" = 1 ] && ok "9AB an event model containing a space is one value and is a MISMATCH (1), not split into words" || no "9AB space model" "rc=$rc out=$out"
# 9AB ALONE WAS NOT LOAD-BEARING (review P2, round 7): splitting "p/od d" into two words ALSO produces a mismatch,
# so the case passed with the bug restored. The load-bearing direction is agreement: ask, status and event all
# naming the SAME space-containing model must be a MATCH, which splitting cannot produce.
d="$FLEET_RUNS_DIR/r-space-ctl"; mkdir -p "$d"
printf '%s\n' '{"steps":[{"model":"space/model x"}]}' > "$d/status.json"
printf '%s\n' '{"model":"space/model x"}' > "$d/events.jsonl"
audit run r-space-ctl --asked "space/model x"
[ "$rc" = 0 ] && ok "9ABc a space-containing model named by the status, the events AND the ask is a MATCH (0) - the case splitting cannot pass" || no "9ABc space control" "rc=$rc out=$out"
# and the sentinel: a real model whose text begins UNPARSEABLE| must be COMPARED, not mistaken for an error marker
d="$FLEET_RUNS_DIR/r-sentinel"; mkdir -p "$d"
printf '%s\n' '{"steps":[{"model":"p/model"}]}' > "$d/status.json"
printf '%s\n' '{"model":"UNPARSEABLE|other"}' > "$d/events.jsonl"
audit run r-sentinel --asked p/model
[ "$rc" = 1 ] && ok "9AI a model whose own text begins UNPARSEABLE| is compared as a model, so it is a MISMATCH (1), not a hidden UNKNOWN" || no "9AI sentinel collision" "rc=$rc out=$out"
# and a blank line must not hide what comes after it
d="$FLEET_RUNS_DIR/r-blanklater"; mkdir -p "$d"
printf '%s\n' '{"steps":[{"model":"p/model"}]}' > "$d/status.json"
{ printf '\n'; printf '%s\n' '{"model":"q/other"}'; } > "$d/events.jsonl"
audit run r-blanklater --asked p/model
[ "$rc" = 1 ] && ok "9AJ a contradiction AFTER a blank line is still found - MISMATCH (1) outranks the gap's UNKNOWN" || no "9AJ blank then contradiction" "rc=$rc out=$out"
# A BLANK LINE among the events is a gap, not "nothing to check": the lane history path treats it as UNKNOWN.
d="$FLEET_RUNS_DIR/r-blank"; mkdir -p "$d"
printf '%s\n' '{"steps":[{"model":"zai/glm-5.3"}]}' > "$d/status.json"
{ printf '%s\n' '{"model":"zai/glm-5.3"}'; printf '\n'; printf '%s\n' '{"model":"zai/glm-5.3"}'; } > "$d/events.jsonl"
audit run r-blank --asked zai/glm-5.3
[ "$rc" = 3 ] && ok "9AC a BLANK line among the events is UNKNOWN (3), the same policy the lane history path uses" || no "9AC blank event line" "rc=$rc out=$out"
# and a single trailing newline is NOT a blank line - the ordinary case must stay a MATCH
d="$FLEET_RUNS_DIR/r-trail"; mkdir -p "$d"
printf '%s\n' '{"steps":[{"model":"zai/glm-5.3"}]}' > "$d/status.json"; printf '%s\n' '{"model":"zai/glm-5.3"}' > "$d/events.jsonl"
audit run r-trail --asked zai/glm-5.3
[ "$rc" = 0 ] && ok "9AD and an ordinary single-trailing-newline events file is still a MATCH (0)" || no "9AD trailing newline" "rc=$rc out=$out"

# AN EVENT LINE THAT ONLY PARSES PARTWAY IS NOT AN EVENT WITH NOTHING TO READ (review P1, round 7, MEASURED):
# `jq -r 'type'` prints the first value and then fails on the trailing garbage, so an object prefix matched the
# "object" arm and the next jq call failed on `has("model")`, whose `|| continue` SKIPPED the line.
for variant in nomodel withmodel; do
  d="$FLEET_RUNS_DIR/r-pfx-$variant"; mkdir -p "$d"
  printf '%s\n' '{"steps":[{"model":"zai/glm-5.3"}]}' > "$d/status.json"
  if [ "$variant" = nomodel ]; then printf '%s\n' '{"at":"t1"} GARBAGE' > "$d/events.jsonl"
  else printf '%s\n' '{"model":"kimi/k3"} GARBAGE' > "$d/events.jsonl"; fi
  audit run "r-pfx-$variant" --asked zai/glm-5.3
  # 3 SPECIFICALLY, not "3 or 1" (review P2, round 8): the withmodel variant could reach 3 through its later
  # failed extraction even with the old prefix parser, so accepting 1 as well made half of this check pass
  # without the single-object gate it names.
  [ "$rc" = 3 ] \
    && ok "9AE ($variant) a JSON object PREFIX with trailing garbage is UNKNOWN (3) - not skipped, not a match" \
    || no "9AE prefix garbage $variant" "rc=$rc out=$out"
done
d="$FLEET_RUNS_DIR/r-pfx-ctl"; mkdir -p "$d"
printf '%s\n' '{"steps":[{"model":"zai/glm-5.3"}]}' > "$d/status.json"; printf '%s\n' '{"model":"zai/glm-5.3"}' > "$d/events.jsonl"
audit run r-pfx-ctl --asked zai/glm-5.3
[ "$rc" = 0 ] && ok "9AF and a well-formed single-object event is still a MATCH (0), so 9AE is about the extra bytes" || no "9AF event control" "rc=$rc out=$out"

# A PADDED POINTER IS NOT NORMALISED INTO A MATCH (review P1, round 7, MEASURED): the pointer was read through
# trim, which strips tabs and spaces as well as the writer's newline, so a pointer file ending in a TAB matched an
# ask without it.
printf 'zai/glm-5.3\t' > "$FLEET_LANES_DIR/l-tab.model"; printf '%s\n' '{"model":"zai/glm-5.3"}' > "$FLEET_LANES_DIR/l-tab.turns.jsonl"
audit lane l-tab
[ "$rc" = 3 ] && ok "9AG a pointer file ending in a TAB is UNKNOWN (3), not trimmed into a match" || no "9AG padded pointer" "rc=$rc out=$out"
# AND AN EXTRA BLANK LINE IS NOT A TERMINATOR (review P1, round 8): $(cat) removed every trailing newline, so
# "p/model\n\n" compared as p/model. This is the newline half of the same defect the TAB case above pins.
printf 'zai/glm-5.3\n\n' > "$FLEET_LANES_DIR/l-2nl.model"; printf '%s\n' '{"model":"zai/glm-5.3"}' > "$FLEET_LANES_DIR/l-2nl.turns.jsonl"
audit lane l-2nl
[ "$rc" = 3 ] && ok "9AK a pointer file ending in TWO newlines is UNKNOWN (3), not normalised to a single one" || no "9AK extra newline pointer" "rc=$rc out=$out"
printf 'zai/glm-5.3\n' > "$FLEET_LANES_DIR/l-nl.model"; printf '%s\n' '{"model":"zai/glm-5.3"}' > "$FLEET_LANES_DIR/l-nl.turns.jsonl"
audit lane l-nl
[ "$rc" = 0 ] && ok "9AH and the writer's own trailing newline is still a MATCH (0)" || no "9AH pointer newline" "rc=$rc out=$out"

# AN UNREADABLE EVENT MUST NOT HIDE THE ONE AFTER IT (review P2, round 8): the blank branch continued but the
# parse-failure branches returned, so the same file could still hide a contradiction behind a malformed line.
d="$FLEET_RUNS_DIR/r-unreadthencon"; mkdir -p "$d"
printf '%s\n' '{"steps":[{"model":"p/model"}]}' > "$d/status.json"
{ printf '%s\n' '{"at":"t"} GARBAGE'; printf '%s\n' '{"model":"q/other"}'; } > "$d/events.jsonl"
audit run r-unreadthencon --asked p/model
[ "$rc" = 1 ] && ok "9AL a contradiction AFTER an unreadable event line is still found - MISMATCH (1) outranks the gap" || no "9AL unreadable then contradiction" "rc=$rc out=$out"

#     and one lane's findings must not bleed into
#     another's verdict. The assertions are anchored and count-specific, because a bare 'SUMMARY' or a
#     substring match can pass without the behaviour (review test note).
A=$ROOT/all; mkdir -p "$A"
printf 'zai/glm-5.3' > "$A/l-mis.model"; printf '{"at":"x","model":"antigravity/gemini-3.8-flash"}\n' > "$A/l-mis.turns.jsonl"
printf 'zai/glm-5.3' > "$A/l-ok.model";  printf '{"at":"x","model":"zai/glm-5.3"}\n' > "$A/l-ok.turns.jsonl"
FLEET_LANES_DIR="$A" audit --all
[ "$rc" = 1 ] && ok "10a a mismatching lane plus a matching one exits 1" || no "10a aggregate" "rc=$rc out=$out"
printf '%s' "$out" | grep -qE "^SUMMARY  2 lane\(s\): 1 with an established mismatch, 0 that could not be established$" && ok "10b the SUMMARY carries the exact counts, end-anchored so trailing text cannot satisfy it" || no "10b summary counts" "$out"
printf '%s' "$out" | grep -qE "^MISMATCH .*\(lane l-mis:" && ! printf '%s' "$out" | grep -qE "^MISMATCH .*l-ok" && ok "10c the mismatch is attributed to the lane that has it, and not to the other lane" || no "10c attribution" "$out"
printf '%s' "$out" | grep -qE "^MATCH .*lane l-ok" && ok "10d and the matching lane is reported as a MATCH" || no "10d matching lane" "$out"
rm -f "$A/l-mis.model" "$A/l-mis.turns.jsonl"
FLEET_LANES_DIR="$A" audit --all
[ "$rc" = 0 ] && ok "10e with only the matching lane left, it exits 0" || no "10e clean fleet" "rc=$rc out=$out"
printf 'zai/glm-5.3' > "$A/l-unk.model"          # no turn record -> UNKNOWN
FLEET_LANES_DIR="$A" audit --all
[ "$rc" = 3 ] && ok "10f an UNKNOWN lane beside a MATCHING one is still UNKNOWN (3): a later match must not erase it" || no "10f unknown not erased" "rc=$rc out=$out"
rm -f "$A/l-unk.model"
FLEET_LANES_DIR="$ROOT/emptylanes"; mkdir -p "$FLEET_LANES_DIR"; audit --all
[ "$rc" = 0 ] && printf '%s' "$out" | grep -q "no lanes with a model pointer" && ok "10g --all with no lanes exits 0 and SAYS so" || no "10g empty fleet" "rc=$rc out=$out"
audit
[ "$rc" = 2 ] && ok "10h no arguments is a usage error (2)" || no "10h usage" "rc=$rc out=$out"

echo
printf 'fleet-model-audit.test.sh: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1

#!/usr/bin/env bash
# tests/fleet-check-worker-quoting.test.sh - the gate worker must be written via a quoted heredoc
# and invoked with intact parameters without quoting hazards (fleet-5bzu, fleet-p0sg).
#
# fleet-p0sg originally guarded against stray single quotes in a single-quoted bash -c worker string.
# fleet-5bzu replaces that fragile representation entirely: bin/fleet-check writes the worker body
# to a temporary worker script using a quoted heredoc (cat << 'WORKER_EOF' > "$worker_script"), and
# executes it with explicit `bash "$worker_script" ... &`.
#
# INVARIANT:
# 1. The worker script is written with a QUOTED heredoc delimiter ('WORKER_EOF'). Quoting the delimiter
#    ensures the outer shell performs NO expansion or parameter substitution at script-creation time.
# 2. The heredoc has an unambiguous closing delimiter line (^WORKER_EOF$).
# 3. The worker script body is valid shell syntax (passes `bash -n`).
# 4. In a quoted heredoc, arbitrary literal single quotes, apostrophes, and nested commands are
#    completely safe and cannot terminate or split the script body.
# 5. The background invocation passes parameters to the worker script with full quoting so that
#    parameters containing spaces do not word-split at runtime.
#
# Self-contained and fast: milliseconds, no git repo, no HOME games, no network, no heavy slot.
#   bash tests/fleet-check-worker-quoting.test.sh
#   CHECK_OVERRIDE=/path/to/another/bin/fleet-check bash tests/fleet-check-worker-quoting.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
CHECK="${CHECK_OVERRIDE:-$HERE/bin/fleet-check}"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; }

echo "1. the gate worker uses a quoted heredoc and intact parameters (fleet-5bzu, fleet-p0sg)"
[ -f "$CHECK" ] || { bad "bin/fleet-check exists" "not found: $CHECK"; exit 1; }

# Locate the heredoc opening delimiter line: must quote the delimiter (e.g. 'WORKER_EOF')
open=$(grep -an "^[[:space:]]*cat << ['\"]WORKER_EOF['\"]" "$CHECK" | head -1 | cut -d: -f1)
if [ -z "$open" ]; then
  bad "the worker is written using a quoted heredoc delimiter ('WORKER_EOF')" "no line matching ^cat << ['\"]WORKER_EOF['\"] in $CHECK"
  echo; echo "worker-quoting: $((pass+fail)) checks, $fail failed"; exit 1
else
  ok "worker script uses a quoted heredoc delimiter ('WORKER_EOF'), preventing write-time parameter expansion"
fi

# Locate the heredoc closing delimiter line
close=$(awk -v s="$open" 'NR>s && /^WORKER_EOF[[:space:]]*$/ {print NR}' "$CHECK" | head -1)
if [ -z "$close" ]; then
  bad "the worker heredoc has a clean closing delimiter line" "no line after $open matches ^WORKER_EOF$ in $CHECK"
  echo; echo "worker-quoting: $((pass+fail)) checks, $fail failed"; exit 1
else
  ok "worker heredoc has a clean closing delimiter line"
fi

# Locate the invocation line executing the worker script in the background
exec_line=$(awk -v s="$close" 'NR>s && /setsid nohup bash "\$worker_script"/ {print NR}' "$CHECK" | head -1)
if [ -z "$exec_line" ]; then
  bad "worker script is executed with explicit setsid nohup bash \"\$worker_script\"" "no execution line found after $close in $CHECK"
  echo; echo "worker-quoting: $((pass+fail)) checks, $fail failed"; exit 1
else
  ok "worker script is executed with explicit setsid nohup bash \"\$worker_script\""
fi

# Extract the heredoc body
sed -n "$((open+1)),$((close-1))p" "$CHECK" > "$TMP/worker_body.sh"
src_lines=$(wc -l < "$TMP/worker_body.sh")
if [ "$src_lines" -lt 1 ]; then
  bad "worker body is non-empty" "extracted body has only $src_lines lines"
else
  ok "worker body extracted intact ($src_lines lines)"
fi

# Verify worker body passes syntax check on its own
if bash -n "$TMP/worker_body.sh" 2>"$TMP/syntax.err"; then
  ok "worker body parses cleanly (bash -n)"
else
  bad "worker body parses cleanly" "$(head -1 "$TMP/syntax.err")"
fi

# Invariant: literal single quotes in heredoc body do not break syntax or quoting
cat > "$TMP/quote_test.sh" << 'QTEST'
# Test literal single quotes inside worker body
echo 'single quote inside worker body' >/dev/null
local test_quote='arbitrary single quote string'
QTEST
cat "$TMP/quote_test.sh" "$TMP/worker_body.sh" > "$TMP/worker_body_quoted.sh"
if bash -n "$TMP/worker_body_quoted.sh" 2>/dev/null; then
  ok "literal single quotes inside heredoc body do not split or break shell parsing (fleet-5bzu)"
else
  bad "literal single quotes broke heredoc parsing" ""
fi

# Parameter word-splitting test for the worker script invocation line
# Extract the parameter list from the invocation line
param_names=$({ sed -n "${exec_line}p" "$CHECK" | sed 's/.*bash "\$worker_script"[[:space:]]*//; s/[[:space:]]*[>|&].*//' | grep -oE '\$\{?[A-Za-z_][A-Za-z_0-9]*' | sed 's/[${]//g'
                sed -n "${exec_line}p" "$CHECK" | sed 's/.*bash "\$worker_script"[[:space:]]*//; s/[[:space:]]*[>|&].*//' | grep -oE '\$[0-9@*]' | sed 's/^\$//'
                sed -n "${exec_line}p" "$CHECK" | sed 's/.*bash "\$worker_script"[[:space:]]*//; s/[[:space:]]*[>|&].*//' | grep -oE '\$\{?[0-9]+\}?' | sed 's/[${}]//g'
              } | sort -u | tr '\n' ' ' | sed 's/ *$//')

# Extract exact invocation arguments
sed -n "${exec_line}p" "$CHECK" | sed 's/.*setsid nohup bash "\$worker_script"[[:space:]]*/count_params /; s/[[:space:]]*[>|&].*//' > "$TMP/params.line"

count_with_values() {
  : > "$TMP/paramc"
  : > "$TMP/echoed"
  {
    printf 'count_params() { printf "%%s" "$#" > "$PROBE_PARAMS"; }\n'
    has_pos=0
    for n in $param_names; do
      case $n in
        @|\*)     has_pos=1 ;;
        *[!0-9]*) printf '%s=%q\n' "$n" "$1" ;;
        *)        has_pos=1 ;;
      esac
    done
    if [ "$has_pos" = 1 ]; then
      _max=1
      for _n in $param_names; do case $_n in ''|*[!0-9]*) ;; *) [ "$_n" -gt "$_max" ] && _max=$_n ;; esac; done
      set_line="set --"
      _i=1
      while [ "$_i" -le "$_max" ]; do set_line="$set_line $(printf '%q' "$1")"; _i=$((_i+1)); done
      printf '%s\n' "$set_line"
    fi
    cat "$TMP/params.line"
    if grep -qE '^[^0-9@*]' <<<"$(printf '%s\n' $param_names)"; then
      printf '%s\n' $param_names | grep -vE '^[0-9@*]+$' | while IFS= read -r n; do
        [ -n "$n" ] && printf 'printf "%%s\\n" "${%s}" >> "$PROBE_ECHO"\n' "$n"
      done
    elif [ "$has_pos" = 1 ]; then
      printf 'printf "%%s\\n" "${1}" >> "$PROBE_ECHO"\n'
    fi
  } > "$TMP/params-probe.sh"
  bash -n "$TMP/params-probe.sh" 2>"$TMP/pneg.err" \
    || { bad "the word-splitting probe is a valid script" "$(head -1 "$TMP/pneg.err")"; return 0; }
  PROBE_ECHO="$TMP/echoed" PROBE_PARAMS="$TMP/paramc" \
    bash -c 'cd "$1" || exit 1; shift; exec "$@"' _ "$TMP" bash "$TMP/params-probe.sh" 2>/dev/null
}

count_with_values 'a-b'
paramc=$(cat "$TMP/paramc" 2>/dev/null || printf '')
echoed_tight=$(cat "$TMP/echoed" 2>/dev/null || printf '')
count_with_values 'a b'
paramc_spaced=$(cat "$TMP/paramc" 2>/dev/null || printf '')
echoed_spaced=$(cat "$TMP/echoed" 2>/dev/null || printf '')

if [ -n "$paramc" ] && [ -n "$paramc_spaced" ]; then
  # The producer verifier, declared PASS/manifest/no-work patterns and coverage
  # policy add six quoted worker arguments; preserve the full positional ABI.
  expected_paramc=16
  if [ "$paramc" = "$expected_paramc" ]; then
    ok "worker script invocation passes exactly $expected_paramc positional parameters"
  else
    bad "worker script invocation parameter count ($paramc)" "expected $expected_paramc parameters"
  fi
  [ "$paramc" = "$paramc_spaced" ] \
    && ok "and no parameter word-splits: count is identical with and without spaces ($paramc)" \
    || bad "parameter word-splitting detected" "tight=$paramc spaced=$paramc_spaced"
else
  bad "word-splitting probe ran" "paramc=${paramc:-none} spaced=${paramc_spaced:-none}"
fi

# 8. Negative controls: mutants the guard must reject
if [ -z "${CHECK_OVERRIDE:-}" ]; then
  echo "8. negative controls: mutants the guard MUST reject (fleet-5bzu, fleet-p0sg, fleet-ygij)"
  mutant() {
    local name=$1 script=$2 desc=$3 expected_sig=$4 out raw
    sed "$script" "$CHECK" > "$TMP/mut-$name.sh" 2>/dev/null
    if ! [ -s "$TMP/mut-$name.sh" ] || cmp -s "$CHECK" "$TMP/mut-$name.sh"; then
      bad "the $name mutant changed the worker" "mutation did not apply (script: $script)"
      return
    fi
    raw=$(CHECK_OVERRIDE="$TMP/mut-$name.sh" bash "$0" 2>&1)
    out=$(grep -oE '[0-9]+ failed' <<<"$raw" | tail -1 | grep -oE '^[0-9]+')
    case ${out:-none} in
      0|none) bad "the guard REJECTS $name" "$desc - measured ${out:-no result} failure(s): guard saw nothing wrong, FALSE GREEN" ;;
      *)
        fail_lines=$(grep -E '^[[:space:]]*FAIL[[:space:]]+' <<<"$raw" || true)
        if grep -Fq -- "$expected_sig" <<<"$fail_lines"; then
          ok "the guard rejects $name ($expected_sig): $out failed - $desc"
        else
          bad "the guard rejects $name with expected signature" "$desc - failed with count $out but missing signature '$expected_sig' in FAIL lines; output: $(grep 'FAIL' <<<"$raw" | head -2)"
        fi
        ;;
    esac
  }
  # M1: Unquoted heredoc delimiter (cat << WORKER_EOF instead of cat << 'WORKER_EOF')
  mutant M1 "${open}s/['\"]WORKER_EOF['\"]/WORKER_EOF/" "unquoted heredoc delimiter allowing write-time parameter expansion" "quoted heredoc delimiter"
  # M2: Missing closing delimiter
  mutant M2 "${close}d" "missing closing WORKER_EOF delimiter" "clean closing delimiter line"
  # M3: Syntax error in heredoc body
  mutant M3 "$((open+2))s/.*/fi then else invalid syntax/" "syntax error in worker heredoc body" "worker body parses cleanly"
  # M4: Unquoted parameter on execution line
  mutant M4 "${exec_line}s/\"\$CHECK_CMD\"/\$CHECK_CMD/" "unquoted \$CHECK_CMD on worker execution line" "parameter word-splitting detected"
  # M5: Unquoted multi-digit positional
  mutant M5 "${exec_line}s/\"\$CHECK_CMD\"/\${10}/" "unquoted multi-digit positional parameter" "parameter word-splitting detected"
  # M6: Missing argument (dropped parameter shifting positional mapping)
  mutant M6 "${exec_line}s/\"\$sha\" //" "dropped parameter on worker execution line shifting positional mapping" "parameter count"
fi

# 9. Positive controls: valid shapes the guard must accept
if [ -z "${CHECK_OVERRIDE:-}" ]; then
  echo "9. positive controls: valid shapes the guard must ACCEPT (fleet-ygij)"
  accept_control() {
    local name=$1 script=$2 desc=$3 out raw
    sed "$script" "$CHECK" > "$TMP/acc-$name.sh" 2>/dev/null
    if ! [ -s "$TMP/acc-$name.sh" ] || cmp -s "$CHECK" "$TMP/acc-$name.sh"; then
      bad "the $name mutant changed the worker" "mutation did not apply"
      return
    fi
    raw=$(CHECK_OVERRIDE="$TMP/acc-$name.sh" bash "$0" 2>&1)
    out=$(grep -oE '[0-9]+ failed' <<<"$raw" | tail -1 | grep -oE '^[0-9]+')
    case ${out:-none} in
      0) ok "the guard ACCEPTS $name - $desc" ;;
      none) bad "the guard ACCEPTS $name" "$desc - child crashed or exited without summary: $(head -2 <<<"$raw")" ;;
      *) bad "the guard ACCEPTS $name" "$desc - measured $out failure(s): $(grep 'FAIL' <<<"$raw" | head -2)" ;;
    esac
  }
  # Double quoted delimiter is also valid quoted heredoc
  accept_control P1 "${open}s/'WORKER_EOF'/\"WORKER_EOF\"/" "double-quoted heredoc delimiter"
  # Extra comments inside heredoc body
  accept_control P2 "$((open+1))i# extra comment inside body with 'apostrophe' and \"quotes\"" "embedded quotes in comment"
  # P3 (FB1): prose following worker containing ' _ ' bridge text
  accept_control P3 "$ a# note: ' _ ' is not a worker bridge" "prose following worker with literal bridge text ' _ '"
  # P4 (FB2): second full worker invocation appended to file
  accept_control P4 "$ a# second worker\\ncat << 'WORKER_EOF' > /tmp/worker2\\necho 'second'\\nWORKER_EOF\\nsetsid nohup bash \"\$worker_script\" \"\$1\" &" "second full worker invocation appended to file"
  # P5 (FB3): heredoc body containing literal ' _ ' bridge text
  accept_control P5 "$((open+1))i# heredoc body with ' _ ' bridge text" "heredoc body containing literal bridge text ' _ '"
  # P6: valid one-line body with early delimiter is accepted (fleet-skehf)
  accept_control P6 "$((open+1)),$((close-1))c\\  echo 'one-line worker body'" "valid one-line worker body between delimiters"
fi

echo
echo "worker-quoting: $((pass+fail)) checks, $fail failed"
[ "$fail" -eq 0 ]

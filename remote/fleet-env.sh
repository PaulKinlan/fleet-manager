#!/usr/bin/env bash
# fleet-env.sh — load ~/.fleet/env safely. Call `fleet_env_source`; do not expect sourcing this file to load it.
#
# Why this is a function instead of a bare `source "$HOME/.fleet/env"`: every value in that file is EVALUATED
# when a shell sources it, so a value carrying a command substitution does not merely sit there - it RUNS, on
# every lane start and in every tool that loads the file. That is fleet-xkvx: a deploy persisted a temporary
# directory named .../repo$(touch-injected) into FLEET_VM, so the substitution executed for every lane on the VM.
# It is the same missing validation behind fleet-1djm (a lane whose .git pointed at the deploy's deleted
# checkout) and fleet-l891 (nine hours with no inbound channel on the hub).
#
# The write-time guard in remote/provision.sh stops such a value being WRITTEN. This is the read side, so a VM
# that already has one can still be inspected and repaired instead of only being reported.
#
# Used by remote/lanes.sh and remote/run-lane.sh - one home for the rules, so the two cannot drift apart.
fleet_env_source() {
  local file=${1:-$HOME/.fleet/env} path_name
  [ -f "$file" ] || return 0
  # A VM name or project name is an identifier, never a path (fleet-1djm, fleet-twhg). Drop path assignments
  # to FLEET_VM or FLEET_PROJECT so consumers do not inherit a leaked path format.
  path_name='(^|[[:space:]])(export[[:space:]]+)?(FLEET_VM|FLEET_PROJECT)=["'"'"']?[^[:space:]"'"'"']*/'

  # Refuse any command or process substitution in the file (single or multi-line: fleet-xkvx, fleet-yxh8)
  if grep -qE '(\$\(|`|<\(|>\()' "$file" 2>/dev/null; then
    printf 'fleet: refusing to evaluate a command substitution in %s (fleet-xkvx) - run "lanes.sh check", then re-provision\n' \
      "$file" >&2
  fi
  if grep -qE "$path_name" "$file" 2>/dev/null; then
    printf 'fleet: refusing to load path in FLEET_VM/FLEET_PROJECT from %s (fleet-twhg) - run "lanes.sh check", then re-provision\n' \
      "$file" >&2
  fi

  # shellcheck disable=SC1090
  # fleet-yxh8, fleet-a2w1b, fleet-nrbvr, fleet-urhcb, fleet-yxtlr: evaluate ONLY affirmative safe statements.
  # Inline comments are separated first (respecting quotes). Every statement must be pure NAME=VALUE assignments.
  # Unquoted shell operators (; & | < >), unterminated parentheses/braces, continuations, and unbalanced quotes
  # are refused loudly on stderr naming the key and reason without exposing values.
  local _src
  _src=$(awk -v file="$file" '
    /^[ \t]*(#.*)?$/ { next }
    {
      raw = $0

      # 1. Strip inline comment respecting quotes and escapes (fleet-urhcb, fleet-a7fi1)
      in_sq = 0; in_dq = 0; escaped = 0; stmt = ""
      for (i = 1; i <= length(raw); i++) {
        c = substr(raw, i, 1)
        if (escaped) { escaped = 0; stmt = stmt c; continue }
        if (c == "\\" && !in_sq) { escaped = 1; stmt = stmt c; continue }
        if (c == "\x27" && !in_dq) { in_sq = !in_sq }
        else if (c == "\"" && !in_sq) { in_dq = !in_dq }
        else if (c == "#" && !in_sq && !in_dq) {
          if (i == 1 || substr(raw, i - 1, 1) ~ /[ \t]/) { break }
        }
        stmt = stmt c
      }
      sub(/^[ \t]+/, "", stmt)
      sub(/[ \t]+$/, "", stmt)
      if (stmt == "") next

      # 2. Extract variable name / key without exposing value (fleet-nrbvr)
      key = stmt
      sub(/^[ \t]*(export[ \t]+)?/, "", key)
      if (key ~ /^[A-Za-z_][A-Za-z0-9_]*/) {
        match(key, /^[A-Za-z_][A-Za-z0-9_]*/)
        key = substr(key, RSTART, RLENGTH)
      } else {
        key = "(none)"
      }

      # 3. Strip legacy provisioner nvm.sh tail if present on NVM_DIR (remote/provision.sh:117 compatibility, fleet-zlmut)
      if (key == "NVM_DIR") {
        sub(/;[ \t]*\[[ \t]+-s[ \t]+\$NVM_DIR\/nvm\.sh[ \t]+\].*$/, "", stmt)
      }

      # 4. Command substitutions are refused
      if (stmt ~ /\$\(/ || stmt ~ /`/ || stmt ~ /<\(/ || stmt ~ />\(/) next

      # 5. Trailing backslash continuations
      if (stmt ~ /\\$/) {
        printf "fleet: refusing to load line for key %s (continuation) in %s (fleet-yxh8, fleet-nrbvr) - run \"lanes.sh check\", then re-provision\n", key, file > "/dev/stderr"
        next
      }

      # 6. Check quotes, escapes, unquoted operators, and parenthesis/brace balance (fleet-a2w1b, fleet-yxtlr, fleet-a7fi1)
      in_sq = 0; in_dq = 0; escaped = 0
      parens = 0; braces = 0
      has_unquoted_op = 0
      n = length(stmt)
      for (i = 1; i <= n; i++) {
        c = substr(stmt, i, 1)
        if (escaped) { escaped = 0; continue }
        if (c == "\\" && !in_sq) { escaped = 1; continue }
        if (c == "\x27" && !in_dq) { in_sq = !in_sq }
        else if (c == "\"" && !in_sq) { in_dq = !in_dq }
        else if (!in_sq && !in_dq) {
          if (c ~ /[;&|<>]/) { has_unquoted_op = 1 }
          else if (c == "(") { parens++ }
          else if (c == ")") { parens-- }
          else if (c == "{") { braces++ }
          else if (c == "}") { braces-- }
        }
      }

      if (escaped) {
        printf "fleet: refusing to load line for key %s (continuation) in %s (fleet-yxh8, fleet-nrbvr) - run \"lanes.sh check\", then re-provision\n", key, file > "/dev/stderr"
        next
      }
      if (in_sq || in_dq) {
        printf "fleet: refusing to load line for key %s (unbalanced quotes) in %s (fleet-nrbvr) - run \"lanes.sh check\", then re-provision\n", key, file > "/dev/stderr"
        next
      }
      if (parens != 0 || braces != 0) {
        printf "fleet: refusing to load line for key %s (unterminated parentheses/braces) in %s (fleet-yxtlr) - run \"lanes.sh check\", then re-provision\n", key, file > "/dev/stderr"
        next
      }
      if (has_unquoted_op) {
        printf "fleet: refusing to load line for key %s (shell operators) in %s (fleet-a2w1b, fleet-a7fi1) - run \"lanes.sh check\", then re-provision\n", key, file > "/dev/stderr"
        next
      }

      # 7. Tokenize statement: optional leading export, then sequence of NAME=VALUE tokens
      line = stmt
      if (line ~ /^export[ \t]+/) sub(/^export[ \t]+/, "", line)

      valid = 1
      n = length(line)
      in_sq = 0; in_dq = 0; escaped = 0
      cur_token = ""
      for (i = 1; i <= n; i++) {
        c = substr(line, i, 1)
        if (escaped) { escaped = 0; cur_token = cur_token c; continue }
        if (c == "\\" && !in_sq) { escaped = 1; cur_token = cur_token c; continue }
        if (c == "\x27" && !in_dq) { in_sq = !in_sq; cur_token = cur_token c; continue }
        if (c == "\"" && !in_sq) { in_dq = !in_dq; cur_token = cur_token c; continue }
        if ((c == " " || c == "\t") && !in_sq && !in_dq) {
          if (cur_token != "") {
            if (cur_token !~ /^[A-Za-z_][A-Za-z0-9_]*=/) { valid = 0; break }
            cur_token = ""
          }
        } else {
          cur_token = cur_token c
        }
      }
      if (cur_token != "") {
        if (cur_token !~ /^[A-Za-z_][A-Za-z0-9_]*=/) valid = 0
      }

      if (!valid) {
        printf "fleet: refusing to load malformed or command statement for key %s in %s (fleet-a2w1b, fleet-nrbvr) - run \"lanes.sh check\", then re-provision\n", key, file > "/dev/stderr"
        next
      }

      # 8. Paths in FLEET_VM or FLEET_PROJECT
      if (stmt ~ /(^|[ \t])(export[ \t]+)?(FLEET_VM|FLEET_PROJECT)=["\x27]?[^ \t"\x27]*[\/]/) next

      print stmt
    }
  ' "$file")
  . /dev/stdin <<< "$_src"
}

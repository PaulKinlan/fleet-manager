#!/usr/bin/env bash
# Guards for roles/lessons.md — size ceiling, no embedded role copies, no unresolved conflict markers.
# Plain bash, no framework. Run: bash tests/lessons.test.sh
set -u
cd "$(dirname "$0")/.." || exit 2

LESSONS=roles/lessons.md
LIMIT=$((180 * 1024))

pass=0; fail=0
ok() { printf '  PASS  %s\n' "$1"; pass=$((pass + 1)); }
no() { printf '  FAIL  %s\n' "$1"; fail=$((fail + 1)); }

echo
echo "roles/lessons.md guards"

# (1) exists and within size ceiling
if [ ! -f "$LESSONS" ]; then
  no "$LESSONS exists"
else
  bytes=$(wc -c < "$LESSONS" | tr -d ' ')
  if [ "$bytes" -gt 0 ] && [ "$bytes" -le "$LIMIT" ]; then
    ok "$LESSONS is $bytes bytes (<= $LIMIT)"
  else
    no "$LESSONS is $bytes bytes (expected 1..$LIMIT)"
  fi
fi

# (2) no embedded copy of a role file
if grep -q '^# Fleet lane:' "$LESSONS"; then no "no lane-preamble copy"; else ok "no lane-preamble copy from roles/common.md"; fi
if grep -q '^## Your role: MERGER' "$LESSONS"; then no "no merger-role copy"; else ok "no merger-role copy from roles/merger.md"; fi
if grep -q '^## From roles/' "$LESSONS"; then no "no '## From roles/...' section headers"; else ok "no '## From roles/...' section headers"; fi

# (3) has section headings
if [ -f "$LESSONS" ]; then
  n=$(grep -c '^### ' "$LESSONS")
  if [ "$n" -ge 10 ]; then ok "$LESSONS has $n rule subsections"; else no "$LESSONS has only $n rule subsections (< 10)"; fi
fi

# (4) no unresolved git conflict markers
marker_re='^(<<<<<<<|>>>>>>>)([[:space:]]|$)|^=======[[:space:]]*$'
if grep -nE "$marker_re" "$LESSONS" >/dev/null 2>&1; then
  no "$LESSONS contains an unresolved git conflict marker"
else
  ok "no git conflict markers in $LESSONS"
fi

echo "lessons: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

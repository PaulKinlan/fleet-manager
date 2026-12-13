#!/usr/bin/env bash
# tests/factory-nightly-path.test.sh - regression tests for the engine-PATH sanitisation in
# remote/factory-nightly.sh (fleet-lqta).
#
# WHY: the fleet prepends $HOME/fleet/bin to PATH (~/.fleet/env line 5), and $HOME/fleet/bin/pi
# is a shim that unsets PI_PACKAGE_DIR for the lane harness (fleet-wb76). The factory's
# lib/sandbox.py authenticates EVERY PATH resolution of a pinned tool, so the shim makes the
# engine unauthenticated and every sandboxed station refuses:
#   cannot sandbox engine pi: trusted tool pi resolved to /home/exedev/fleet/bin/pi,
#   not the configured path /usr/local/bin/pi
# The nightly must therefore run the factory line with a PATH that excludes $HOME/fleet/bin.
#
# Observed failing before the fix: cases 1, 2 and the extraction in 3 all fail against the
# pre-fix script, which called `factory line` directly with an inherited PATH.
#
#   bash tests/factory-nightly-path.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
SCRIPT="$HERE/remote/factory-nightly.sh"

PASS=0; FAIL=0
FAILED_TESTS=()
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); FAILED_TESTS+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }

[ -f "$SCRIPT" ] || { printf '  FAIL script not found: %s\n' "$SCRIPT"; exit 1; }

# --- 1. the invocation must be PATH-sanitised -------------------------------------------
if grep -qE 'env PATH="\$FACTORY_PATH".*factory line' "$SCRIPT"; then
  ok "the factory line is invoked with an explicit sanitised PATH"
else
  bad "the factory line is invoked with an explicit sanitised PATH" \
      'expected: env PATH="$FACTORY_PATH" ... factory line ...'
fi

# --- 2. the sanitisation must strip exactly $HOME/fleet/bin -----------------------------
if grep -qE '"\$HOME/fleet/bin"(\||[)]|\s)' "$SCRIPT"; then
  ok 'the PATH filter names $HOME/fleet/bin as the stripped entry'
else
  bad 'the PATH filter names $HOME/fleet/bin as the stripped entry' \
      'the shim directory must be identified by name'
fi

# --- 3. BEHAVIOUR: run the script's OWN filter and check the result ---------------------
BLOCK=$(awk '/^FACTORY_PATH=""/{f=1} f{print} /^\[ -n "\$FACTORY_PATH" \] \|\| FACTORY_PATH="\$PATH"/{exit}' "$SCRIPT")
if [ -z "$BLOCK" ]; then
  bad "the PATH-filter block can be extracted from the script" "no FACTORY_PATH=... block found"
else
  ok "the PATH-filter block can be extracted from the script"
  OUT=$(HOME=/home/fake PATH="/home/fake/fleet/bin:/usr/local/bin:/usr/bin:/bin" /bin/bash -c "$BLOCK"'; printf "%s" "$FACTORY_PATH"')
  case "$OUT" in
    *"/home/fake/fleet/bin"*) bad "the filter strips the fleet bin dir" "still present: $OUT" ;;
    *) ok "the filter strips the fleet bin dir" ;;
  esac
  if [ "$OUT" = "/usr/local/bin:/usr/bin:/bin" ]; then
    ok "the filter preserves order and every other entry"
  else
    bad "the filter preserves order and every other entry" "got: $OUT"
  fi
  # Trailing-slash spellings must be stripped too (fleet-10jb, found by review).
  for _sp in "/home/fake/fleet/bin/" "/home/fake/fleet/bin//" "/home/fake/fleet/bin///"; do
    OUTS=$(HOME=/home/fake PATH="$_sp:/usr/bin" /bin/bash -c "$BLOCK"'; printf "%s" "$FACTORY_PATH"')
    case "$OUTS" in
      "/usr/bin") ok "the filter strips the shim spelled as $_sp" ;;
      *) bad "the filter strips the shim spelled as $_sp" "got: $OUTS" ;;
    esac
  done
  OUT2=$(HOME=/home/fake PATH="/home/fake/fleet/bin" /bin/bash -c "$BLOCK"'; printf "%s" "$FACTORY_PATH"')
  if [ "$OUT2" = "/home/fake/fleet/bin" ]; then
    ok "a PATH of only the shim dir degrades to the original rather than to empty"
  else
    bad "a PATH of only the shim dir degrades to the original rather than to empty" "got: $OUT2"
  fi
fi

# --- 4. the fallback must keep the original PATH ----------------------------------------
if grep -qF 'FACTORY_PATH="$PATH"' "$SCRIPT"; then
  ok "the fallback keeps the original PATH when filtering removes everything"
else
  bad "the fallback keeps the original PATH when filtering removes everything"
fi

printf '\n  nightly engine-PATH: %d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
  printf '  FAILED_TESTS: %s\n' "${FAILED_TESTS[*]}"
  exit 1
fi
exit 0

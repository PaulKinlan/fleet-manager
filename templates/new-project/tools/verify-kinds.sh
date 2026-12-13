#!/usr/bin/env bash
# tools/verify-kinds.sh — certify THIS template's behaviour in a scaffolded tree of every kind (fleet-uoac).
#
# WHY THIS EXISTS. The artefact kind is substituted by `fleet scaffold --kind`, so in the template itself
# ARTEFACT_KIND is still a placeholder and every kind-gated tier SKIPS. A green run in the template therefore
# verifies nothing about reporting, the admin view, tracing, redaction, CSP enforcement or the admin refusal.
# The suites now SAY that instead of skipping quietly, but a loud skip is still not a certification - this tool
# is, because it runs the real thing in a real scaffold, once per kind, and prints one verdict per kind.
#
# It is NOT part of tools/fast-gate.sh: docs/speed.md budgets that at 60 s and this is a thoroughness check. It
# is also INERT in a scaffolded repo (78, with a reason), which is what stops a scaffolded project's own gate
# from recursing into it.
#
# USAGE
#   bash tools/verify-kinds.sh                     # every kind, each in its own throwaway scaffold
#   bash tools/verify-kinds.sh --kinds library     # the cheap one, for a quick check
#   bash tools/verify-kinds.sh --list              # what it would run, and where; scaffolds nothing
#   bash tools/verify-kinds.sh --fleet ~/fleet     # where bin/fleet lives (default: two levels up)
#
# EXIT: 0 every requested kind certified; 1 any kind failed; 78 this is not the template, or the fleet repo (and
# therefore `bin/fleet scaffold`) cannot be found; 2 a bad argument.
#
# WHAT A KIND CERTIFIES, and why all three are needed: `web-service` is the only kind with a route, a collector,
# an admin view and a browser contract, so it is the only kind that can certify those; `non-web-service` and
# `library` certify the opposite property, that the overlay's library half works and the browser contract is
# ABSENT rather than broken. A tool that only checked the first would certify the happy path and miss the refusal.
set -uo pipefail

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
CONFIG="$ROOT/src/obs/config.ts"

ALL_KINDS="web-service non-web-service library"
KINDS="$ALL_KINDS"
HOST=deno
LIST=0
FLEET=${FLEET_ROOT:-}
BOUND=${VERIFY_KINDS_BOUND:-300}

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --kinds) KINDS=${2:?--kinds needs a comma-separated list}; shift 2 ;;
    --kinds=*) KINDS=${1#*=}; shift ;;
    --fleet) FLEET=${2:?--fleet needs a directory}; shift 2 ;;
    --fleet=*) FLEET=${1#*=}; shift ;;
    --host) HOST=${2:?--host needs a name}; shift 2 ;;
    --host=*) HOST=${1#*=}; shift ;;
    --bound) BOUND=${2:?--bound needs seconds}; shift 2 ;;
    --list) LIST=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) echo "verify-kinds: unknown argument '$1' (try --help)" >&2; exit 2 ;;
  esac
done

[ -f "$CONFIG" ] || { echo "verify-kinds: $CONFIG is missing; this is not the scaffold this tool belongs to" >&2; exit 78; }

# The kind is substituted by `fleet scaffold --kind`. An unsubstituted tree IS the template - which is exactly
# where this tool is useful - so the two situations are: placeholder (run it), or a real kind (this is a
# scaffolded repo, and the behaviour it certifies is already covered by that repo's own gate).
kind=$(sed -n 's/^export const ARTEFACT_KIND: string = "\(.*\)";$/\1/p' "$CONFIG")
[ -n "$kind" ] || { echo "verify-kinds: could not read ARTEFACT_KIND from $CONFIG" >&2; exit 78; }
# Assembled from escapes on purpose: written literally, the placeholder would be SUBSTITUTED in any scaffold, and
# a template file may not carry a doubled brace at all (the scaffold refuses the tree).
PLACEHOLDER_MARK=$'{\x7b'
case $kind in
  *"$PLACEHOLDER_MARK"*)
    : ;;   # the template: this is what we are here for
  web-service|non-web-service|library)
    echo "verify-kinds: SKIP kind=$kind is substituted - this is a scaffolded repo, not the template."
    echo "  Its behaviour is certified by its own gate: bash tools/full-gate.sh"
    exit 78 ;;
  *)
    echo "verify-kinds: unknown kind '$kind' in $CONFIG" >&2; exit 78 ;;
esac

# Where `bin/fleet scaffold` lives. The template is <fleet>/templates/new-project, so two levels up by default.
[ -n "$FLEET" ] || FLEET=$(cd "$ROOT/../.." 2>/dev/null && pwd || true)
if [ -z "$FLEET" ] || [ ! -f "$FLEET/bin/fleet" ]; then
  echo "verify-kinds: cannot find the fleet repo (looked for bin/fleet in '${FLEET:-<none>}')." >&2
  echo "  Pass it explicitly: bash tools/verify-kinds.sh --fleet <the fleet checkout>" >&2
  echo "  This tool scaffolds; without the fleet's own scaffold it would certify the wrong thing." >&2
  exit 78
fi

# fleet-4gv3: a request that resolves to NO kinds must REFUSE, not certify nothing and call it a pass.
# `--kinds=''`, `--kinds=,` and whitespace all reach the loops below as an empty word list, so both ran zero
# times and the tool printed "PASS - every requested kind certified" with rc 0. A checker that certifies the empty
# set has not run: this is the same fail-open shape the probe had for a 200 that is not a health document, and it
# matters more here, because this tool's PASS is what a release step keys on. Configuration, not a pass - so exit 2
# with the same code the unknown-kind refusal uses, and say which knobs were empty.
KIND_WORDS=0
for k in ${KINDS//,/ }; do KIND_WORDS=$((KIND_WORDS+1)); done
[ "$KIND_WORDS" -gt 0 ] || {
  echo "verify-kinds: no valid kinds requested - --kinds='$KINDS' names no kind (this template knows: $ALL_KINDS)" >&2
  exit 2
}

for k in ${KINDS//,/ }; do
  case " $ALL_KINDS " in
    *" $k "*) ;;
    *) echo "verify-kinds: '$k' is not a kind this template knows ($ALL_KINDS)" >&2; exit 2 ;;
  esac
done

if [ "$LIST" = 1 ]; then
  printf 'verify-kinds: fleet   %s\n' "$FLEET"
  printf 'verify-kinds: host    %s\n' "$HOST"
  printf 'verify-kinds: bound   %ss per kind\n' "$BOUND"
  printf 'verify-kinds: kinds   %s\n' "${KINDS//,/ }"
  printf 'verify-kinds: each kind scaffolds into a temp dir and runs ITS OWN tools/full-gate.sh:\n'
  printf '  %s\n' "web-service     -> the route, the collector, the admin view, the browser contract"
  printf '  %s\n' "non-web-service -> the overlay's library half; the browser contract must be ABSENT, not broken"
  printf '  %s\n' "library         -> the same, opt-in; no route at all"
  exit 0
fi

TMP=$(mktemp -d)
# THE CLEANUP MUST SURVIVE A KILL, NOT ONLY A NORMAL EXIT (coord, 2026-10-13): these are throwaway trees per
# kind, and today's disk incident was a lane's scratch directory with no exit trap - twice. A trap on EXIT alone
# leaves them behind on SIGTERM, which is exactly what the reaper and `timeout` send.
#
# AND THE CHILD HAS TO BE WAITED FOR, not run in the foreground: bash defers a trap until the current FOREGROUND
# command finishes, so a TERM arriving while `bash tools/full-gate.sh` runs would sit unhandled until that gate
# finished - minutes of a live scratch tree after the operator asked it to stop (measured: the directory was still
# there 2s after a TERM). `wait` is interruptible, so running the gate in the background and waiting on it lets the
# trap fire at once; the handler then stops the child and removes the tree.
child=0
cleanup() {
  [ "${child:-0}" -gt 0 ] && kill -TERM "$child" 2>/dev/null
  [ -n "${TMP:-}" ] && rm -rf "$TMP"
}
trap 'cleanup' EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP
printf 'verify-kinds: scaffolding into %s\n' "$TMP"
printf 'verify-kinds: fleet %s, host %s, bound %ss per scaffold\n\n' "$FLEET" "$HOST" "$BOUND"

rc=0
failed=()
for k in ${KINDS//,/ }; do
  dir="$TMP/$k"
  name="vk-$k"
  printf '== %s ==\n' "$k"
  out=$(cd "$FLEET" && bash bin/fleet scaffold "$name" --host "$HOST" --kind "$k" --dir "$dir" 2>&1); src=$?
  if [ "$src" != 0 ]; then
    printf 'verify-kinds: %s: SCAFFOLD FAILED (exit %s)\n' "$k" "$src"
    printf '%s\n' "$out" | tail -5 | sed 's/^/    /'
    failed+=("$k:scaffold")
    rc=1
    continue
  fi
  # The scaffolded repo's OWN full gate: the static arm, the unit and integration tiers, and the browser tier
  # (which decides for itself whether the kind has a browser contract - tools/browser-gate.sh). This is the
  # same thing the fleet's project-template suite runs, so the two agree by construction rather than by hope.
  log="$TMP/$k.gate.log"
  ( cd "$dir" && exec timeout -k 30 "$BOUND" bash tools/full-gate.sh ) > "$log" 2>&1 &
  child=$!
  wait "$child"; grc=$?
  child=0
  verdict=$(grep -E '^(full|fast) gate: ' "$log" | tail -1)
  [ -n "$verdict" ] || verdict="(the gate printed no verdict line)"
  case "$grc" in
    0) printf 'verify-kinds: %s: PASS   %s\n' "$k" "$verdict" ;;
    124|137|143) printf 'verify-kinds: %s: TIMEOUT after %ss (unknown, not a pass): %s\n' "$k" "$BOUND" "$verdict"; failed+=("$k:timeout"); rc=1 ;;
    *) printf 'verify-kinds: %s: FAIL (exit %s) %s\n' "$k" "$grc" "$verdict"
       grep -E 'FAILED|^error|FAIL ' "$log" | head -4 | sed 's/^/    /'
       failed+=("$k:gate"); rc=1 ;;
  esac
done

printf '\n'
if [ "$rc" = 0 ]; then
  printf 'verify-kinds: PASS - every requested kind certified (%s)\n' "${KINDS//,/ }"
else
  printf 'verify-kinds: FAIL - %s\n' "${failed[*]}"
  printf '  a kind that cannot scaffold or cannot gate is a claim this template makes and cannot keep.\n'
fi
exit "$rc"

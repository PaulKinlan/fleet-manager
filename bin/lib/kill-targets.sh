#!/usr/bin/env bash
# bin/lib/kill-targets.sh - the ONE place that turns a pgid read out of a FILE into a signal (fleet-53g8n).
#
# WHY THIS EXISTS: a pgid from a record or a /tmp/slotN.who file is DATA WE DID NOT WRITE, so it is never an
# identity we hold. bin/fleet-heavy's preemption read 'ps -o pgid= -p "$hp"' from a .who file and ran
# 'kill -TERM -"$pg"' with no checks at all: a file whose first field is 1 gives hp=1, which PASSES a liveness
# check (init is always alive), ps returns pgid 1, and 'kill -TERM -1' is POSIX for every process the caller
# may signal - followed by 'kill -KILL -1'. That is the same blast radius as fleet-4nm4, reached through a
# different door, in a path that runs on every heavy job whenever a merger ticket arrives.
#
# Sourced, never executed: it must not set -e, must not exit, and must not print. Idempotent, so a caller can
# source it without checking.
if [ -n "${KILL_TARGETS_SH:-}" ]; then return 0; fi
KILL_TARGETS_SH=1

# Our own process group, so no caller can signal the group it is standing in. A caller may pre-set SELF_PG (the
# gate suite does, so its probe can pretend to be another group); only default it when it is unset or empty.
SELF_PG=${SELF_PG:-$(ps -o pgid= -p $$ 2>/dev/null | tr -d ' ')}

# pgid_of <pid> -> the all-digit process group of that pid on stdout, or nothing and rc 1.
# This is deliberately as strict as kill_group_safe: a pgid that is not a number is not a pgid, and printing
# nothing is better than printing something a caller might signal.
pgid_of() {
  local pid=${1:-} pg
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  pg=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ') || return 1
  case "$pg" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$pg"
}

# kill_group_targetable <pgid> -> 0 when kill_group_safe WOULD signal that group, 1 when it would refuse.
# The SAME refusals, with no signal, so a caller can act on the decision without making it. bin/fleet-heavy
# needs the separation in exactly this order (fleet-7x57j): it must publish the preemption notice BEFORE the
# signal (a consumer checks for the notice the instant its job dies, so a notice written second is a notice a
# consumer can legitimately miss), and it must still publish NO notice for a kill it will refuse (a notice that
# outlives a refused kill makes the job re-queue for a preemption it never suffered). Validating without
# signalling is what lets one process do both, and deriving kill_group_safe from it keeps ONE implementation of
# the refusals rather than two that can drift.
kill_group_targetable() {
  local pg=${1:-}
  case "$pg" in ''|*[!0-9]*) return 1 ;; esac
  [ "$pg" -gt 1 ] || return 1
  [ -z "$SELF_PG" ] || [ "$pg" != "$SELF_PG" ] || return 1
  return 0
}

# kill_group_safe <pgid> [signal] -> 0 when it SIGNALLED, 1 when it REFUSED (silently, on purpose).
# The return value is what lets a caller tell "the kill was refused, so nothing happened" from "the kill was
# sent", which bin/fleet-heavy needs in order to report honestly instead of claiming a preemption it never
# performed. Refuses: empty, non-numeric, 0 (our own group by POSIX), 1 (everything we may signal), and our
# own group. Every refusal is a no-op rather than an error: these values are attacker-shaped data, not bugs
# in the caller.
kill_group_safe() {
  local pg=${1:-} sig=${2:-TERM}
  kill_group_targetable "$pg" || return 1
  kill -"$sig" -"$pg" 2>/dev/null || true
  return 0
}

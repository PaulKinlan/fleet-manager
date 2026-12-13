#!/usr/bin/env bash
# FLEET_BEADS=off (Paul 2026-12-12): bd refuses, the cadence writes a brief instead of a bead, daily/branch-triage skip.
set -uo pipefail
F=$(cd "$(dirname "$0")/.." && pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0; ok() { if eval "$1"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $2"; fi; }
export HOME=$T; mkdir -p "$T/.fleet" "$T/fleet/bin" "$T/.local/bin"
printf '#!/bin/sh\necho REAL-BD "$@"\n' > "$T/.local/bin/bd"; chmod +x "$T/.local/bin/bd"
printf '#!/bin/sh\necho "$@" >> %s/sent\n' "$T" > "$T/fleet/bin/fleet-send"; chmod +x "$T/fleet/bin/fleet-send"
echo 'FLEET_BEADS=off' > "$T/.fleet/local.conf"
out=$(bash "$F/bin/bd" list 2>&1); rc=$?
ok '[ $rc = 3 ] && grep -q "beads are OFF" <<<"$out"' "bd refuses when local.conf says off (rc=$rc)"
out=$(FLEET_BEADS_FORCE=1 bash "$F/bin/bd" list 2>&1)
ok 'grep -q REAL-BD <<<"$out"' "FLEET_BEADS_FORCE=1 reaches the real bd"
echo 'FLEET_BEADS=on' > "$T/.fleet/local.conf"; out=$(bash "$F/bin/bd" list 2>&1)
ok 'grep -q REAL-BD <<<"$out"' "bd runs when on"
echo 'export FLEET_BEADS="off"' > "$T/.fleet/local.conf"
out=$(bash "$F/remote/branch-triage.sh" 2>&1); ok 'grep -q "skipped (FLEET_BEADS=off)" <<<"$out"' "branch-triage skips"
# review-cadence: run the batch_bead function in isolation
fn=$(sed -n '/^batch_bead() {/,/^}/p' "$F/remote/review-cadence.sh")
run() { ( MODE=--weekly; VM=vm1; say() { echo "$*"; }; FLEET_BEADS=off; eval "$fn"; batch_bead review-weekly 2 "Weekly deep review: p" "BODY" 7 ); }
out=$(run); f=$(ls "$T/.fleet/reviews/"review-weekly-*.md 2>/dev/null | head -1)
ok '[ -n "$f" ] && grep -q BODY "$f"' "weekly writes a brief file"
ok 'grep -q "spawn rev-week" "$T/sent"' "coord is told how to spawn the reviewer"
out=$(run); ok 'grep -q "already issued" <<<"$out" && [ $(wc -l < "$T/sent") = 1 ]' "second run in the same week is a no-op"
echo "$pass passed, $fail failed"; [ $fail = 0 ]

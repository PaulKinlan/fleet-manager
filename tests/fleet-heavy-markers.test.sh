#!/usr/bin/env bash
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/queue" "$T/home/.fleet" "$T/tmp"
live_pg=$(ps -o pgid= -p $$ | tr -d ' ')
[ -n "$live_pg" ]
: > "$T/queue/preempted.$live_pg"
: > "$T/queue/preempted.99999999"
: > "$T/queue/preempted.88888888"
touch -d '2 days ago' "$T/queue/preempted.$live_pg" "$T/queue/preempted.99999999"
HOME="$T/home" FLEET_TMP_DIR="$T/tmp" FLEET_HEAVY_DIR="$T/queue" bash "$HERE/bin/fleet-disk-hygiene" --quiet >/dev/null
[ -f "$T/queue/preempted.$live_pg" ] || { echo 'FAIL: live process-group marker pruned'; exit 1; }
[ -f "$T/queue/preempted.88888888" ] || { echo 'FAIL: fresh marker pruned'; exit 1; }
[ ! -f "$T/queue/preempted.99999999" ] || { echo 'FAIL: stale dead process-group marker retained'; exit 1; }
echo 'PASS: old dead markers pruned; live group and fresh markers preserved'

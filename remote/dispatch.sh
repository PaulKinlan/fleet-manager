#!/usr/bin/env bash
# dispatch.sh [--dry-run|--status] (project VMs with FLEET_MODE=lean; fleet-dispatch.timer every 2 min).
# Loads the fleet config into the environment and runs the deterministic dispatcher (remote/dispatch.mjs).
set -uo pipefail
set -a; source "$HOME/.fleet/env"; source "$HOME/fleet/fleet.conf"; [ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf"; set +a
export PATH="$HOME/fleet/bin:$HOME/.local/bin:$PATH" GH_HOST=github.int.exe.xyz
[ "${FLEET_MODE:-full}" = lean ] || [ "${1:-}" = --status ] || exit 0
exec 9>"$HOME/.fleet/dispatch.lock"; [ "${1:-}" = --status ] || flock -n 9 || exit 0
exec node "$HOME/fleet/remote/dispatch.mjs" "$@"

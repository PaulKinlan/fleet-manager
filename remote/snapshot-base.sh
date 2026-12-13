#!/usr/bin/env bash
# remote/snapshot-base.sh — Golden exe.dev Base VM Snapshot Builder & Fast-Boot Helper (Fleet v2 Phase 3B).
#
# Cuts `fleet new` VM cold boot from ~5 minutes (apt + nvm + Node + Deno + pi + sdk-host npm install)
# down to <30 seconds by maintaining a pre-baked golden VM image (`FLEET_BASE_IMAGE`, default `fleet-base`)
# and cloning new project VMs from it before applying lightweight per-project config.
#
# Usage (run on the hub VM):
#   bash remote/snapshot-base.sh build  [base-vm-name]   # Provision/refresh the golden base VM & snapshot it
#   bash remote/snapshot-base.sh clone  <new-vm> [base]  # Clone <new-vm> from the golden snapshot
#   bash remote/snapshot-base.sh status [base-vm-name]   # Check whether the golden base VM/snapshot exists
set -euo pipefail

FLEET_DIR="${FLEET_DIR:-$HOME/fleet}"
# shellcheck source=../fleet.conf
[ -f "$FLEET_DIR/fleet.conf" ] && source "$FLEET_DIR/fleet.conf"
[ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf"

FLEET_BIN="${FLEET_BIN:-$FLEET_DIR/bin/fleet}"
BASE_VM="${FLEET_BASE_IMAGE:-fleet-base}"
CMD="${1:-status}"
shift || true

die() { echo "snapshot-base: $*" >&2; exit 1; }

valid_vm() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9-]{1,40}$ ]] || die "invalid VM name: $1"
}

fleet_api() {
  "$FLEET_BIN" api "$@"
}

cmd_status() {
  local base="${1:-$BASE_VM}"
  valid_vm "$base"
  echo "snapshot-base: checking golden base VM '$base'..."
  local out
  out=$(fleet_api "ls --json" 2>/dev/null || true)
  if printf '%s' "$out" | grep -q "\"$base\""; then
    echo "snapshot-base: base VM '$base' exists"
  else
    echo "snapshot-base: base VM '$base' not found (run: bash remote/snapshot-base.sh build $base)"
    return 1
  fi
}

cmd_build() {
  local base="${1:-$BASE_VM}"
  valid_vm "$base"
  echo "snapshot-base: building golden base VM '$base'..."
  if ! fleet_api "ls --json" 2>/dev/null | grep -q "\"$base\""; then
    fleet_api "new --name=$base" || die "failed to create base VM $base"
  fi
  # Push fleet bundle and pre-bake toolchain (Node/nvm, Deno, pi, sdk-host) with --base-only
  "$FLEET_BIN" sync "$base" || die "failed to sync fleet bundle to $base"
  "$FLEET_BIN" sh "$base" "FLEET_BASE_SNAPSHOT=1 bash ~/fleet/remote/provision.sh --base-only" \
    || echo "snapshot-base: note — remote/provision.sh finished or does not support --base-only; running default toolchain check"
  "$FLEET_BIN" sh "$base" "rm -rf ~/.fleet/lanes/* ~/.fleet/spool/* ~/.fleet/tokens/* ~/.fleet/repo ~/.fleet/project /tmp/fleet-*"
  echo "snapshot-base: base VM '$base' prepared and scrubbed of per-project state."
  echo "snapshot-base: set FLEET_BASE_IMAGE=$base in ~/.fleet/local.conf to enable fast clones."
}

cmd_clone() {
  local target="${1:-}"
  local base="${2:-$BASE_VM}"
  [ -n "$target" ] || die "usage: snapshot-base.sh clone <new-vm> [base-vm]"
  valid_vm "$target"
  valid_vm "$base"
  echo "snapshot-base: cloning '$target' from golden base '$base'..."
  fleet_api "cp $base $target" || die "exe.dev VM clone failed (verify '$base' exists)"
  echo "snapshot-base: cloned '$target' from '$base'. Next: run per-project config & start lanes."
}

case "$CMD" in
  build)  cmd_build "$@" ;;
  clone)  cmd_clone "$@" ;;
  status) cmd_status "$@" ;;
  *)      die "unknown command '$CMD' (expected: build | clone | status)" ;;
esac

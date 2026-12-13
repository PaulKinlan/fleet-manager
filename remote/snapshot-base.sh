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
  local inventory payload
  inventory=$(fleet_api "ls --json")
  if ! jq -e --arg n "$base" 'any(.vms[]; .vm_name==$n)' <<<"$inventory" >/dev/null; then
    fleet_api "new --name=$base" || die "failed to create base VM $base"
  fi
  # Never run project sync on a clone source: it sends per-VM auth and project env.
  payload=$(git -C "$FLEET_DIR" archive HEAD sdk-host/package.json sdk-host/package-lock.json | gzip | base64 -w0)
  "$FLEET_BIN" sh "$base" 'set -eo pipefail
    test ! -e ~/.fleet && test ! -e ~/.pi/agent/auth.json && test ! -e ~/.ssh/exe_dev_api || exit 1
    test ! -d ~/fleet || test -f ~/.fleet-base-managed || exit 1
    touch ~/.fleet-base-managed
    mkdir -p ~/fleet ~/.local/bin ~/.deno/bin
    if [ ! -s ~/.nvm/nvm.sh ]; then
      curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | PROFILE=/dev/null bash
    fi
    source ~/.nvm/nvm.sh
    nvm install --lts
    nvm alias default "lts/*"
    node -e "require(\"node:sqlite\")"
    for tool in node npm npx; do ln -sfn "$(command -v "$tool")" "$HOME/.local/bin/$tool"; done'
  "$FLEET_BIN" sh "$base" "set -eo pipefail
    echo '$payload' | base64 -d | tar xzf - -C ~/fleet
    source ~/.nvm/nvm.sh
    cd ~/fleet/sdk-host
    npm ci --no-audit --no-fund
    ln -sfn \"\$PWD/node_modules/.bin/pi\" ~/.local/bin/pi
    ~/.local/bin/pi --version"
  "$FLEET_BIN" sh "$base" "set -eo pipefail
    temp=\$(mktemp -d)
    curl -fsSL https://github.com/denoland/deno/releases/download/v${FLEET_DENO_VERSION}/deno-x86_64-unknown-linux-gnu.zip -o \"\$temp/deno.zip\"
    unzip -oq \"\$temp/deno.zip\" -d \"\$temp\"
    echo '${FLEET_DENO_SHA256}  '\"\$temp/deno\" | sha256sum -c -
    install -m755 \"\$temp/deno\" ~/.deno/bin/deno
    ln -sfn ~/.deno/bin/deno ~/.local/bin/deno
    ~/.local/bin/deno --version
    rm -f \"\$temp/deno.zip\" \"\$temp/deno\"
    test ! -e ~/.fleet; test ! -e ~/.pi/agent/auth.json
    touch ~/.fleet-base-ready"
  echo "snapshot-base: toolchain prepared on '$base' (VM copy source)."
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

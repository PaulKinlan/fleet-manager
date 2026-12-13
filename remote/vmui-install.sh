#!/usr/bin/env bash
# vmui-install.sh — install/refresh this VM's own UI (fleet-vmui: :8000 on project VMs, :8001 on the hub)
set -uo pipefail
[ -s "$HOME/.nvm/nvm.sh" ] && . "$HOME/.nvm/nvm.sh" >/dev/null 2>&1
NODE_RAW="$(builtin type -P node 2>/dev/null || true)"
if [ -n "$NODE_RAW" ] && [ -x "$NODE_RAW" ]; then
  NODE_BIN="$(readlink -f "$NODE_RAW" 2>/dev/null || true)"
fi
case "${NODE_BIN:-}" in
  "$HOME"/.nvm/versions/node/v[0-9]*/bin/*|/usr/*|/bin/*|/usr/local/*|/opt/*) ;;
  *) NODE_BIN="" ;;
esac
case "${NODE_BIN:-}" in
  */node) ;;
  *) NODE_BIN="" ;;
esac
if [ -n "${NODE_BIN:-}" ] && ! grep -qE '^v[0-9]+\.[0-9]+' <<<"$("$NODE_BIN" -v 2>/dev/null)"; then
  NODE_BIN=""
fi
if [ -z "${NODE_BIN:-}" ] || [ ! -x "$NODE_BIN" ]; then
  echo "vmui-install: cannot resolve executable node binary from filesystem" >&2
  exit 1
fi
NODEDIR="$(dirname "$NODE_BIN")"
sed -e "s#@HOME@#$HOME#g" -e "s#@USER@#$(id -un)#g" -e "s#@NODEDIR@#$NODEDIR#g" "$HOME/fleet/systemd/fleet-vmui.service" | sudo tee /etc/systemd/system/fleet-vmui.service >/dev/null
sudo systemctl daemon-reload && sudo systemctl enable -q fleet-vmui && sudo systemctl restart fleet-vmui

#!/usr/bin/env bash
# headless-lanes.sh — install the fleet-lane@ systemd template and move any tmux/TUI lanes onto it.
# Idempotent. Lanes keep their session ids, so they resume the same conversation.
set -uo pipefail
NODE_RAW="$(builtin type -P node 2>/dev/null || true)"
if [ -n "$NODE_RAW" ] && [ -x "$NODE_RAW" ]; then
  NODE="$(readlink -f "$NODE_RAW" 2>/dev/null || true)"
fi
case "${NODE:-}" in
  "$HOME"/.nvm/versions/node/v[0-9]*/bin/*|/usr/*|/bin/*|/usr/local/*|/opt/*) ;;
  *) NODE="" ;;
esac
case "${NODE:-}" in
  */node) ;;
  *) NODE="" ;;
esac
if [ -n "${NODE:-}" ] && ! grep -qE '^v[0-9]+\.[0-9]+' <<<"$("$NODE" -v 2>/dev/null)"; then
  NODE=""
fi
if [ -z "${NODE:-}" ] || [ ! -x "$NODE" ]; then
  echo "headless-lanes: cannot resolve executable node binary from filesystem" >&2
  exit 1
fi
sed -e "s#@HOME@#$HOME#g" -e "s#@USER@#$(id -un)#g" -e "s#@NODEDIR@#$(dirname "$NODE")#g" \
  "$HOME/fleet/systemd/fleet-lane@.service" | sudo tee /etc/systemd/system/fleet-lane@.service >/dev/null
# the old boot-time tmux starter is replaced by enabled per-lane units
sudo systemctl disable -q fleet-lanes.service 2>/dev/null; sudo rm -f /etc/systemd/system/fleet-lanes.service
sudo systemctl daemon-reload
LD="$HOME/.fleet/lanes"
if tmux has-session -t fleet 2>/dev/null; then
  for l in $(tmux list-windows -t fleet -F '#W'); do
    [ -f "$LD/$l.conf" ] && echo "moved to a headless process (no tmux, pi --mode rpc, ~3-4x less CPU); same session" > "$LD/$l.reason"
  done
  tmux kill-session -t fleet
  sleep 2
fi

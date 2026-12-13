#!/usr/bin/env bash
# lane-mode.sh sdk|rpc — choose how this VM hosts its pi lanes. Idempotent; lanes keep their sessions.
#   rpc: one systemd unit + `pi --mode rpc` process per lane (fleet-lane@<lane>, remote/lane-host.mjs)
#   sdk: ONE process for all lanes via the pi SDK (fleet-sdk-host, sdk-host/host.mjs)
set -uo pipefail
mode=${1:?sdk|rpc}; LD="$HOME/.fleet/lanes"
[ -s "$HOME/.nvm/nvm.sh" ] && . "$HOME/.nvm/nvm.sh" >/dev/null 2>&1   # the SDK needs node >= 22 (the system node may be older)
NODE=$(command -v node); NODEDIR=$(dirname "$NODE")
if [ "$mode" = sdk ]; then
  ( cd "$HOME/fleet/sdk-host" && [ -d node_modules/@earendil-works/pi-coding-agent ] || npm ci --no-audit --no-fund --prefer-offline >/dev/null 2>&1 || npm install --no-audit --no-fund >/dev/null )
  # pi-subagents' runner imports the SDK by name from the extension dir
  mkdir -p "$HOME/.pi/agent/npm/node_modules/@earendil-works"
  ln -sfn "$HOME/fleet/sdk-host/node_modules/@earendil-works/pi-coding-agent" "$HOME/.pi/agent/npm/node_modules/@earendil-works/pi-coding-agent"
  sed -e "s#@HOME@#$HOME#g" -e "s#@USER@#$(id -un)#g" -e "s#@NODEDIR@#$NODEDIR#g" "$HOME/fleet/systemd/fleet-sdk-host.service" | sudo tee /etc/systemd/system/fleet-sdk-host.service >/dev/null
  if [ -f "$HOME/fleet/systemd/fleet-sdk-host.service.d/delegate.conf" ]; then
    sudo mkdir -p /etc/systemd/system/fleet-sdk-host.service.d
    sudo cp "$HOME/fleet/systemd/fleet-sdk-host.service.d/delegate.conf" /etc/systemd/system/fleet-sdk-host.service.d/delegate.conf
  fi
  sudo systemctl daemon-reload
  running=$(systemctl list-units --plain --no-legend 'fleet-lane@*' --state=active | awk '{print $1}')
  for u in $running; do l=${u#fleet-lane@}; l=${l%.service}
    echo "moved into the single-process SDK lane host (same session, less CPU/RAM per lane)" > "$LD/$l.reason"
    sudo systemctl disable -q --now "$u"; rm -f "$LD/$l.stop"; done
  echo sdk > "$HOME/.fleet/lane-mode"
  # re-running (fleet sync) must not bounce every lane: start if down, otherwise leave it running.
  # The host picks up new code on its next restart (lanes.sh restart of any lane does NOT restart the host;
  # `sudo systemctl restart fleet-sdk-host` does).
  if [ -n "${RESTART_HOST:-}" ]; then
    sudo systemctl enable -q fleet-sdk-host; sudo systemctl restart fleet-sdk-host
  else
    sudo systemctl enable -q fleet-sdk-host; systemctl is-active -q fleet-sdk-host || sudo systemctl start fleet-sdk-host
  fi
else
  for f in "$LD"/*.conf; do l=$(basename "$f" .conf); [ -f "$LD/$l.stop" ] || echo "moved back to one process per lane (rpc)" > "$LD/$l.reason"; done
  sudo systemctl disable -q --now fleet-sdk-host 2>/dev/null
  echo rpc > "$HOME/.fleet/lane-mode"
  bash "$HOME/fleet/remote/lanes.sh" start
fi
echo "lane mode: $mode"

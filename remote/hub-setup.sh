#!/usr/bin/env bash
# hub-setup.sh — one-time (idempotent) setup of the hub VM (fleet-manager).
set -uo pipefail
source "$HOME/fleet/fleet.conf"; [ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf"
mkdir -p "$HOME/.fleet" "$HOME/.local/bin"
VM=${FLEET_HUB:-fleet-manager}

# Validate VM/FLEET_HUB identifier before persisting or interpolating (fleet-xkvx)
if ! [[ "$VM" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  mkdir -p "$HOME/.fleet" 2>/dev/null || true
  printf '%s refused entry=%q caller=%q\n' "$(date -u +%FT%TZ)" "$VM" "${FLEET_HUB_SETUP_CALLER:-$0}" \
    >> "$HOME/.fleet/provision-calls.log" 2>/dev/null || true
  {
    printf 'hub-setup: refusing invalid FLEET_HUB identifier %q\n' "$VM"
    echo "A hub identifier must be a clean name matching ^[A-Za-z0-9][A-Za-z0-9._-]*$"
    echo "Refusing to write ~/.fleet/env or interpolate into root service units."
    exit 2
  } >&2
fi

INBOX_PORT=${FLEET_INBOX_PORT:-7777}
if ! [[ "$INBOX_PORT" =~ ^[0-9]+$ ]]; then
  printf 'hub-setup: refusing invalid FLEET_INBOX_PORT %q (must be digits)\n' "$INBOX_PORT" >&2
  printf '%s %s refused invalid FLEET_INBOX_PORT: %q\n' "$(date -u +%FT%TZ)" "$0" "$INBOX_PORT" >> "$HOME/.fleet/provision-calls.log" 2>/dev/null || true
  exit 2
fi

# The hub is a project VM too: record its repo (from FLEET_REPO or ~/fleet git origin) in ~/.fleet/repo.
HUB_REPO="${FLEET_REPO:-$(git -C "$HOME/fleet" remote get-url origin 2>/dev/null | sed -E 's#^(https?://[^/]+/|git@[^:]+:)##; s#\.git$##')}"
[ -n "$HUB_REPO" ] && echo "$HUB_REPO" > "$HOME/.fleet/repo"

# Ensure ~/.fleet/check.conf sets CHECK_FAST_CMD (fast gate on the hub)
if [ ! -f "$HOME/.fleet/check.conf" ]; then
  if [ -f "$HOME/fleet/tools/check.conf" ]; then
    cp "$HOME/fleet/tools/check.conf" "$HOME/.fleet/check.conf"
  else
    cat > "$HOME/.fleet/check.conf" <<'EOF'
CHECK_FAST_CMD="bash $HOME/fleet/remote/fast-gate.sh"
CHECK_FAST_CONTRACT_OWNER="$HOME/fleet/.git"
CHECK_FAST_TIMEOUT=1500
CHECK_FAST_PASS_RE='^fast-gate: PASS \([1-9][0-9]* suite\(s\) for [0-9]+ changed path\(s\)\)$'
CHECK_FAST_NO_WORK_RE='^fast-gate: (no changed files|PASS \(0 suite)'
CHECK_FAST_COVERAGE_REQUIRED=1
EOF
  fi
fi
if ! grep -q 'CHECK_FAST_CMD="bash \$HOME/fleet/remote/fast-gate.sh"' "$HOME/.fleet/check.conf" 2>/dev/null; then
  if grep -q '^CHECK_FAST_CMD=' "$HOME/.fleet/check.conf" 2>/dev/null; then
    sed -i.bak 's|^CHECK_FAST_CMD=.*|CHECK_FAST_CMD="bash $HOME/fleet/remote/fast-gate.sh"|' "$HOME/.fleet/check.conf" 2>/dev/null && rm -f "$HOME/.fleet/check.conf.bak" || true
  else
    echo 'CHECK_FAST_CMD="bash $HOME/fleet/remote/fast-gate.sh"' >> "$HOME/.fleet/check.conf"
  fi
fi

cat > "$HOME/.fleet/env" <<EOF
export FLEET_VM=$VM FLEET_PROJECT=$VM FLEET_HUB=$VM FLEET_PROJECT_DIR=\$HOME/fleet FLEET_REPO_DIR=\$HOME/fleet
export GH_HOST=github.int.exe.xyz BD_NON_INTERACTIVE=1
export NVM_DIR=\$HOME/.nvm; [ -s \$NVM_DIR/nvm.sh ] && . \$NVM_DIR/nvm.sh >/dev/null 2>&1
export GIT_EDITOR=true GIT_SEQUENCE_EDITOR=true GIT_MERGE_AUTOEDIT=no GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat PAGER=cat EDITOR=true VISUAL=true
export PATH=\$HOME/.local/bin:\$HOME/fleet/bin:\$PATH
EOF
grep -q '.fleet/env' "$HOME/.bashrc" || echo '[ -f ~/.fleet/env ] && . ~/.fleet/env' >> "$HOME/.bashrc"
source "$HOME/.fleet/env"

echo "== pi packages"
for pkg in $FLEET_PI_PACKAGES $FLEET_HUB_EXTRA_PACKAGES; do
  grep -q "\"$pkg\"" "$HOME/.pi/agent/settings.json" 2>/dev/null || timeout 300 pi install "$pkg" </dev/null
done

# The hub is where the operator runs `muse login`, so install the CLI here if enabled.
# without it, remote/muse-cred.sh has nothing to broker and every project VM loses the model. Installed before
# pi-config.sh for the reason spelled out in provision.sh (model-windows.json decides what the picker offers).
echo "== muse (Meta agent CLI)"
[ -x "$HOME/fleet/remote/muse.sh" ] && bash "$HOME/fleet/remote/muse.sh" install || echo "  (remote/muse.sh missing; muse not installed)"
grep -q extended-keys "$HOME/.tmux.conf" 2>/dev/null || printf 'set -g extended-keys on\nset -g history-limit 50000\nset -g mouse on\n' >> "$HOME/.tmux.conf"
mkdir -p "$HOME/.pi/agent/intercom"
[ -f "$HOME/.pi/agent/intercom/config.json" ] || echo '{ "enabled": true, "inboundTrigger": "always", "busyDelivery": "steer", "confirmSend": false, "replyHint": true }' > "$HOME/.pi/agent/intercom/config.json"

bash "$HOME/fleet/remote/pi-config.sh"

for l in "journal ~/journal" "fleet ~/fleet"; do
  grep -qs "^${l%% *} " "$HOME/.fleet/beads-dbs" || echo "$l" >> "$HOME/.fleet/beads-dbs"
  p="${l#* }"
  p="${p/#\~/$HOME}"
  [ -d "$p/.beads" ] && ( cd "$p" && timeout 15 bd config set events-journal true >/dev/null 2>&1 || true )
done

echo "== fleet-inbox"
sed -e "s#@HOME@#$HOME#g" -e "s#@USER@#$(id -un)#g" -e "s#@VM@#$VM#g" -e "s#@PORT@#$INBOX_PORT#g" -e "s#@NODE@#$(command -v node)#g" \
  "$HOME/fleet/systemd/fleet-inbox.service" | sudo tee /etc/systemd/system/fleet-inbox.service >/dev/null
sudo systemctl daemon-reload && sudo systemctl enable -q fleet-inbox && sudo systemctl restart fleet-inbox
sleep 1; curl -s "http://localhost:$INBOX_PORT/health"; echo

echo "== dashboard (https://$VM.exe.xyz/)"
sed -e "s#@HOME@#$HOME#g" -e "s#@USER@#$(id -un)#g" -e "s#@NODE@#$(command -v node)#g" -e "s#@NODEDIR@#$(dirname "$(command -v node)")#g" \
  "$HOME/fleet/systemd/fleet-dashboard.service" | sudo tee /etc/systemd/system/fleet-dashboard.service >/dev/null
sudo systemctl daemon-reload && sudo systemctl enable -q fleet-dashboard && sudo systemctl restart fleet-dashboard

echo "== watchdog timer (every 5 min)"
sed -e "s#@HOME@#$HOME#g" -e "s#@USER@#$(id -un)#g" -e "s#@NODE@#$(command -v node)#g" -e "s#@NODEDIR@#$(dirname "$(command -v node)")#g" \
  "$HOME/fleet/systemd/fleet-watchdog.service" | sudo tee /etc/systemd/system/fleet-watchdog.service >/dev/null
sudo cp "$HOME/fleet/systemd/fleet-watchdog.timer" /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-watchdog.timer

echo "== reaper timer"
sed -e "s#@HOME@#$HOME#g" -e "s#@USER@#$(id -un)#g" -e "s#@NODE@#$(command -v node)#g" -e "s#@NODEDIR@#$(dirname "$(command -v node)")#g" \
  "$HOME/fleet/systemd/fleet-reaper.service" | sudo tee /etc/systemd/system/fleet-reaper.service >/dev/null
sudo cp "$HOME/fleet/systemd/fleet-reaper.timer" /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-reaper.timer

echo "== disk hygiene timer"
sed -e "s#@HOME@#$HOME#g" -e "s#@USER@#$(id -un)#g" -e "s#@GROUP@#$(id -gn)#g" -e "s#@NODEDIR@#$(dirname "$(command -v node)")#g" \
  "$HOME/fleet/systemd/fleet-disk-hygiene.service" | sudo tee /etc/systemd/system/fleet-disk-hygiene.service >/dev/null
sudo cp "$HOME/fleet/systemd/fleet-disk-hygiene.timer" /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-disk-hygiene.timer
bash "$HOME/fleet/remote/disk-hygiene-health.sh" || exit 1

echo "== prune-landed timer"
sed -e "s#@HOME@#$HOME#g" -e "s#@USER@#$(id -un)#g" "$HOME/fleet/systemd/fleet-prune-landed.service" | sudo tee /etc/systemd/system/fleet-prune-landed.service >/dev/null
sudo cp "$HOME/fleet/systemd/fleet-prune-landed.timer" /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-prune-landed.timer

echo "== hub upkeep timer"
sed -e "s#@HOME@#$HOME#g" -e "s#@USER@#$(id -un)#g" "$HOME/fleet/systemd/fleet-hub-tick.service" | sudo tee /etc/systemd/system/fleet-hub-tick.service >/dev/null
sudo cp "$HOME/fleet/systemd/fleet-hub-tick.timer" /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable -q --now fleet-hub-tick.timer
bash "$HOME/fleet/remote/migrate-lanes.sh"

bash "$HOME/fleet/remote/headless-lanes.sh"
bash "$HOME/fleet/remote/vmui-install.sh"
bash "$HOME/fleet/remote/skills.sh"   # this VM's own lane UI on :8001 (8000 is the fleet dashboard)

echo "== hub lane config"
bash "$HOME/fleet/remote/lanes.sh" list
echo "Start the hub coordinator with:  bash ~/fleet/remote/lanes.sh start coord"
echo "Watch it with:                   bash ~/fleet/remote/lanes.sh tail coord"

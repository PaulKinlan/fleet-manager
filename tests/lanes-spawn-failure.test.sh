#!/usr/bin/env bash
# Failed spawns must not leave registration/runtime files that alter the next attempt.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
LANES=${LANES_OVERRIDE:-$HERE/remote/lanes.sh}
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home" PATH="$ROOT/home/bin:/usr/bin:/bin"
mkdir -p "$HOME"/{bin,fleet-manager,.fleet/lanes} "$HOME/worktrees"
ln -s "$HERE" "$HOME/fleet"
printf 'export FLEET_VM=test-vm FLEET_PROJECT=fleet-manager FLEET_HUB=fleet-manager FLEET_REPO_DIR=%q\n' "$HOME/fleet-manager" > "$HOME/.fleet/env"
echo main > "$HOME/.fleet/default-branch"
git init -q --bare "$HOME/origin.git"
( cd "$HOME/fleet-manager" && git init -q && echo x > README && git add README && git -c user.name=t -c user.email=t@t commit -qm init && git branch -M main && git remote add origin "$HOME/origin.git" && git push -q origin main && git fetch -q origin ) || exit 1
printf '#!/usr/bin/env bash\nexec "$@"\n' > "$HOME/bin/sudo"
printf '#!/usr/bin/env bash\nexit 0\n' > "$HOME/bin/fleet-deps"
# sudo forwards to the systemctl stub. Only the first mode refuses start; the second
# reports a successful unit without a listening socket, exercising the readiness deadline.
cat > "$HOME/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *disable*--now*) echo stopped >> "$HOME/stops"; exit 0 ;;
  *enable*--now*) [ "$(cat "$HOME/failure-mode")" = start ] && exit 1; exit 0 ;;
  *is-active*fleet-sdk-host*) [ "$(cat "$HOME/failure-mode")" = sdk-hostdown ] && exit 1; exit 0 ;;
  *start*fleet-sdk-host*) [ "$(cat "$HOME/failure-mode")" = sdk-hostdown ] && exit 1; exit 0 ;;
  *is-active*) [ "$(cat "$HOME/failure-mode")" = readiness ] && exit 1; exit 0 ;;
esac
exit 0
STUB
chmod +x "$HOME/bin/"*
check_clean() {
  local name=$1 suffix
  for suffix in conf model state.json sock started sid sid.prev prompt.md stop reason fresh log events.log turns.jsonl; do
    [ ! -e "$HOME/.fleet/lanes/$name.$suffix" ] || { echo "FAIL $name.$suffix remains" >&2; exit 1; }
  done
  [ -d "$HOME/worktrees/fleet-manager-$name" ] || { echo "FAIL $name worktree lost" >&2; exit 1; }
  echo "ok $name cleaned; checkout preserved"
}
for mode in start readiness; do
  echo "$mode" > "$HOME/failure-mode"
  name="failed-$mode"
  # Simulate debris written during an attempted boot, not merely spawn's conf/model.
  # The service stub cannot race real startup, so seed it before spawn.
  for suffix in state.json sock started sid log events.log turns.jsonl; do touch "$HOME/.fleet/lanes/$name.$suffix"; done
  rc=0
  timeout -k 2 20 bash "$LANES" spawn "$name" 'kimi/k3.1-pro' none implementer > "$HOME/output" 2>&1 || rc=$?
  [ "$rc" = 1 ] || { echo "FAIL $mode returned $rc" >&2; exit 1; }
  grep -q 'could not start\|did not become ready' "$HOME/output" || { echo "FAIL $mode missing diagnostic" >&2; exit 1; }
  check_clean "$name"
  [ -f "$HOME/.fleet/lanes/$name.conf.failed" ] || { echo "FAIL $name failed conf was not preserved" >&2; exit 1; }
done
[ "$(wc -l < "$HOME/stops")" = 2 ] || { echo 'FAIL failed services not stopped' >&2; exit 1; }
echo 'ok both failed services stopped'
echo pending > "$HOME/failure-mode"
rc=0
timeout -k 2 20 bash "$LANES" spawn pending-lane 'kimi/k3.1-pro' none implementer > "$HOME/output" 2>&1 || rc=$?
[ "$rc" = 2 ] && [ -f "$HOME/.fleet/lanes/pending-lane.conf" ] && grep -q 'still starting' "$HOME/output" || { echo 'FAIL live but slow starter was cleaned or reported ready' >&2; exit 1; }
[ "$(wc -l < "$HOME/stops")" = 2 ] || { echo 'FAIL pending lane was stopped' >&2; exit 1; }
echo 'ok live but slow starter retained without false success'
# SDK host replies over its Unix control socket; no real host or lane is launched.
echo sdk > "$HOME/.fleet/lane-mode"
cat > "$HOME/sdk-stub.py" <<'PY'
import json, os, socket, sys, time
p = sys.argv[1]
s = socket.socket(socket.AF_UNIX)
s.bind(p)
s.listen(4)
for _ in range(10):
    c, _ = s.accept()
    req = json.loads(c.recv(4096))
    name = req['lane']
    if req['cmd'] == 'stop':
        out = f'stopped {name}'
    elif name == 'sdk-start':
        out = f'start {name} failed: mocked startup error'
    else:
        out = f'started {name}'
    c.sendall((json.dumps({'ok': True, 'out': out}) + '\n').encode())
    c.close()
s.close()
PY
python3 "$HOME/sdk-stub.py" "$HOME/.fleet/sdk-host.sock" & sdk_pid=$!
trap 'kill "$sdk_pid" 2>/dev/null || true; rm -rf "$ROOT"' EXIT
for _ in $(seq 1 100); do [ -S "$HOME/.fleet/sdk-host.sock" ] && break; sleep 0.02; done
# SDK: a REFUSED start is a real failure - rc 1, and the failed lane is deregistered.
name=sdk-start
rc=0
timeout -k 2 20 bash "$LANES" spawn "$name" 'kimi/k3.1-pro' none implementer > "$HOME/output" 2>&1 || rc=$?
[ "$rc" = 1 ] || { echo "FAIL $name returned $rc" >&2; exit 1; }
check_clean "$name"
[ -f "$HOME/.fleet/lanes/$name.conf.failed" ] || { echo "FAIL $name failed conf was not preserved" >&2; exit 1; }
# SDK: the host ACCEPTED the start but the lane has not registered in 5s. On a VM running a full gate that
# is a SLOW LANE, not a failed one (fleet-pdrj9): keep it - rc 2, conf present, not stopped. 45b0d61's
# inverted condition fell through to spawn_failed here, killing the lane AND deleting the conf under it,
# after which run-lane died with 'no roles/<unset>.md' (fleet-zsy5k). One cause, two beads.
name=sdk-nosock
rc=0
timeout -k 2 20 bash "$LANES" spawn "$name" 'kimi/k3.1-pro' none implementer > "$HOME/output" 2>&1 || rc=$?
[ "$rc" = 2 ] || { echo "FAIL $name returned $rc (want 2: not-ready-yet, not a failure)" >&2; exit 1; }
[ -f "$HOME/.fleet/lanes/$name.conf" ] || { echo "FAIL $name conf deleted - a booting lane was deregistered" >&2; exit 1; }
grep -q 'still starting' "$HOME/output" || { echo "FAIL $name missing the not-ready diagnostic" >&2; exit 1; }
grep -q "$name" "$HOME/stops" && { echo "FAIL $name was stopped: a slow lane must not be killed" >&2; exit 1; }
# SDK: the host itself is gone, so nothing is booting - that is a real failure, not a slow start.
echo sdk-hostdown > "$HOME/failure-mode"
name=sdk-hostdown
rc=0
timeout -k 2 20 bash "$LANES" spawn "$name" 'kimi/k3.1-pro' none implementer > "$HOME/output" 2>&1 || rc=$?
[ "$rc" = 1 ] || { echo "FAIL $name returned $rc (want 1: host down is a failure, not a slow start)" >&2; exit 1; }
check_clean "$name"
echo 'ok SDK refused start cleaned; slow lane kept; host-down cleaned'
# A real Node SDK control server replies AFTER awaited preparation. nc -N half-closes on request,
# causing Node's default socket to close BEFORE the reply; the old client treated that empty
# response as a failed start and deleted the conf under run-lane. This delayed stub makes the
# transport race deterministic without booting a real lane or host.
kill "$sdk_pid" 2>/dev/null || true
wait "$sdk_pid" 2>/dev/null || true
rm -f "$HOME/.fleet/sdk-host.sock"
cat > "$HOME/sdk-delayed.cjs" <<'JS'
const net = require('node:net');
const server = net.createServer(c => {
  let request = '';
  c.on('data', chunk => {
    request += chunk;
    if (!request.includes('\n')) return;
    const { cmd, lane } = JSON.parse(request);
    if (cmd === 'stop') c.end(JSON.stringify({ ok: true, out: `stopped ${lane}` }) + '\n');
    else setTimeout(() => c.end(JSON.stringify({ ok: true, out: `started ${lane}` }) + '\n'), 100);
  });
});
server.listen(process.argv[2]);
JS
node "$HOME/sdk-delayed.cjs" "$HOME/.fleet/sdk-host.sock" & sdk_pid=$!
for _ in $(seq 1 100); do [ -S "$HOME/.fleet/sdk-host.sock" ] && break; sleep 0.02; done
echo sdk-delayed > "$HOME/failure-mode"
rc=0
timeout -k 2 20 bash "$LANES" spawn sdk-delayed 'kimi/k3.1-pro' none implementer > "$HOME/output" 2>&1 || rc=$?
[ "$rc" = 2 ] && [ -f "$HOME/.fleet/lanes/sdk-delayed.conf" ] && grep -q 'still starting' "$HOME/output" || {
  echo 'FAIL delayed SDK reply was lost or conf removed' >&2; exit 1;
}
[ ! -f "$HOME/.fleet/lanes/sdk-delayed.conf.failed" ] || { echo 'FAIL delayed SDK conf archived despite accepted start' >&2; exit 1; }
echo 'ok delayed SDK start reply preserved its conf'
# A missing conf must name the missing file, not blame roles/<unset>.md.
rc=0
FLEET_PREPARE_JSON=1 timeout -k 2 10 bash "$HERE/remote/run-lane.sh" no-conf > "$HOME/missing-output" 2>&1 || rc=$?
[ "$rc" = 1 ] && grep -q 'no conf for lane no-conf at ' "$HOME/.fleet/lanes/no-conf.log" || {
  echo 'FAIL missing conf did not name the missing file' >&2; exit 1;
}
echo 'ok missing conf names the real missing file'

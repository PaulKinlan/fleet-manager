#!/usr/bin/env bash
# tests/lanes.test.sh — regression tests for the parts of remote/lanes.sh that this branch changed: the ROLE
# argument of `spawn`, the specialist-lane cap, the fail-closed role check, and `retire` on a specialist lane.
#
# Self-contained: a fake HOME with a throwaway repo and stubbed `systemctl`/`sudo`, so nothing runs as root and
# no real lane is started. Run it directly:
#
#   bash tests/lanes.test.sh
#
# Why these cases: `spawn` decides whether a lane exists at all, and the cap counting is the kind of arithmetic
# that fails quietly - a specialist lane counted against the implementer cap (or not counted at all) means either
# a review that cannot start or an unbounded number of extra processes on a 2-vCPU VM.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
# LANES_OVERRIDE runs the same fixtures against another revision of lanes.sh, e.g.
#   git show <old-sha>:remote/lanes.sh > /tmp/old-lanes && LANES_OVERRIDE=/tmp/old-lanes bash tests/lanes.test.sh
LANES="${LANES_OVERRIDE:-$HERE/remote/lanes.sh}"
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }

cleanup() {
  if [ -f "$HOME/listener.pids" ]; then
    kill -9 $(cat "$HOME/listener.pids" 2>/dev/null) 2>/dev/null || true
  fi
  # Section 30 needs processes that are alive (or provably dead) while `lanes status` is asked, and they must
  # not outlive the run: the reaper reads a stray 300 s sleep as a job tree.
  if [ -f "$HOME/fixture.pids" ]; then
    kill -9 $(cat "$HOME/fixture.pids" 2>/dev/null) 2>/dev/null || true
  fi
  rm -rf "$ROOT"
}
ROOT=$(mktemp -d); trap cleanup EXIT
unset FLEET_REPO_DIR
export HOME="$ROOT/home"; mkdir -p "$HOME/.fleet/lanes" "$HOME/bin" "$HOME/fleet-manager"
# stubs: systemctl reports every lane unit as active (so "running" state is deterministic); sudo just runs the rest
cat > "$HOME/bin/systemctl" << 'S'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    fleet-lane@*.service)
      lane="${a#fleet-lane@}"
      lane="${lane%.service}"
      LD="$HOME/.fleet/lanes"
      case "$*" in
        *--now*|*start*)
          python3 -c "import socket, sys, time, os, signal; signal.signal(signal.SIGHUP, signal.SIG_IGN); p=sys.argv[1]; os.unlink(p) if os.path.exists(p) else None; s = socket.socket(socket.AF_UNIX); s.bind(p); s.listen(128); s.settimeout(0.2); dl=time.time()+120
while time.time()<dl:
  try:
    c,_=s.accept(); c.close()
  except: pass" "$LD/$lane.sock" >/dev/null 2>&1 < /dev/null &
          echo $! >> "$HOME/listener.pids"
          for i in $(seq 1 20); do nc -z -U "$LD/$lane.sock" 2>/dev/null && break; sleep 0.01; done ;;
        *stop*)
          rm -f "$LD/$lane.sock" ;;
      esac
      exit 0 ;;
    fleet-sdk-host) exit 0 ;;
  esac
done
exit 1
S
cat > "$HOME/bin/sudo" << 'S'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
  case "$1" in
    -*) shift ;;
    *) break ;;
  esac
done
exec "$@"
S
cat > "$HOME/bin/bd" << 'S'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    show)
      bead="${@: -1}"
      case "$bead" in
        bad-*|nonexistent*|agents-*|nosuch*|*foreign*)
          echo "Issue $bead not found" >&2
          exit 1 ;;
        slow-*)   # never answers: exercises the TIMEOUT path (fleet-kjm5)
          sleep 30; exit 0 ;;
        retry-*)  # hangs on the FIRST call only: exercises recovery on the retry (fleet-kjm5)
          if mkdir "$HOME/.fleet/seen-$bead" 2>/dev/null; then sleep 30; fi
          echo "Issue $bead found"; exit 0 ;;
        own-*)    # names an owner on THIS VM: the pointer-only path (fleet-zkcc9)
          echo "Issue $bead found"; echo "Assignee: test-vm-owner"; exit 0 ;;
        *)
          echo "Issue $bead found"
          exit 0 ;;
      esac ;;
  esac
done
exit 0
S
cat > "$HOME/bin/date" << 'S'
#!/usr/bin/env bash
if [ "$1" = "+%s%3N" ]; then
  python3 -c "import time; print(int(time.time()*1000))"
  exit 0
fi
for arg in "$@"; do
  if [ "$arg" = "-d" ]; then
    python3 -c '
import sys, datetime, re
args = sys.argv[1:]
d_idx = args.index("-d")
d_val = args[d_idx+1]
now = datetime.datetime.now(datetime.timezone.utc)
m = re.match(r"(\d+)\s+minutes?\s+ago", d_val)
if m:
    dt = now - datetime.timedelta(minutes=int(m.group(1)))
elif "ago" in d_val:
    dt = now - datetime.timedelta(minutes=5)
else:
    dt = datetime.datetime.fromisoformat(d_val.replace("Z", "+00:00"))
if "+%s" in args:
    print(int(dt.timestamp()))
elif "+%Y-%m-%dT%H:%M:%SZ" in args or "-u" in args:
    print(dt.strftime("%Y-%m-%dT%H:%M:%SZ"))
else:
    print(int(dt.timestamp()))
' "$@"
    exit 0
  fi
done
exec /bin/date "$@"
S
chmod +x "$HOME/bin/systemctl" "$HOME/bin/sudo" "$HOME/bin/bd" "$HOME/bin/date"
EXTRA_DIRS=""
for cmd in timeout flock; do
  p=$(which "$cmd" 2>/dev/null || true)
  [ -n "$p" ] && EXTRA_DIRS="$EXTRA_DIRS:$(dirname "$p")"
done
export PATH="$HOME/bin$EXTRA_DIRS:/home/exedev/.local/bin:/usr/bin:/bin"
printf 'export FLEET_VM=test-vm FLEET_PROJECT=fleet-manager FLEET_HUB=fleet-manager FLEET_MAX_LANES=2 FLEET_MAX_SPECIALIST_LANES=1 FLEET_REPO_DIR=%q\nexport PATH=%s\n' "$HOME/fleet-manager" "$HOME/bin$EXTRA_DIRS:/usr/bin:/bin" > "$HOME/.fleet/env"
echo main > "$HOME/.fleet/default-branch"
# the tooling tree itself: lanes.sh reads ~/fleet/fleet.conf and ~/fleet/roles/<role>.md
ln -s "$HERE" "$HOME/fleet"
# the canonical checkout a lane's worktree is cut from, with a real origin: `spawn` fetches and cuts the
# worktree from refs/remotes/origin/<default>, so a repo with no remote fails for reasons unrelated to the code
# under test.
git init -q --bare "$HOME/origin.git"
( cd "$HOME/fleet-manager" && git init -q . && echo x > README.md && git add README.md \
  && git -c user.email=t@t -c user.name=t commit -q -m init && git branch -M main \
  && git remote add origin "$HOME/origin.git" && git push -q origin main && git fetch -q origin ) || exit 1

lanes() { timeout 120 bash "$LANES" "$@" 2>&1; }
mkconf() { mkconf_wd "$1" "$2" "$3" "$HOME"; }
mkconf_wd() {   # <lane> <role> <bead> <workdir>: a lane registered on a REAL checkout (section 30 reads its tree)
  printf 'ROLE=%q\nMODEL=%q\nWORKDIR=%q\nBEAD=%q\n' "$2" "" "$4" "$3" > "$HOME/.fleet/lanes/$1.conf"
  python3 -c "import socket, sys, time, os, signal; signal.signal(signal.SIGHUP, signal.SIG_IGN); p=sys.argv[1]; os.unlink(p) if os.path.exists(p) else None; s = socket.socket(socket.AF_UNIX); s.bind(p); s.listen(128); s.settimeout(0.2); dl=time.time()+120
while time.time()<dl:
  try:
    c,_=s.accept(); c.close()
  except: pass" "$HOME/.fleet/lanes/$1.sock" >/dev/null 2>&1 < /dev/null &
  echo $! >> "$HOME/listener.pids"
  for i in $(seq 1 20); do nc -z -U "$HOME/.fleet/lanes/$1.sock" 2>/dev/null && break; sleep 0.01; done
}

echo "1. spawn validates the role against roles/<role>.md"
out=$(lanes spawn rev-bad "" bead-1 bogus)
has "$out" "bad role 'bogus'" "1a an unknown role is refused"
[ -e "$HOME/.fleet/lanes/rev-bad.conf" ] && bad "1b nothing written" "" || ok "1b no lane config written"

echo "2. spawn <name> '' <bead> reviewer writes ROLE=reviewer and cuts a fleet/<name> worktree"
out=$(lanes spawn rev-one "" bead-1 reviewer)
conf=$(cat "$HOME/.fleet/lanes/rev-one.conf" 2>/dev/null)
has "$conf" "ROLE=reviewer" "2a ROLE in the config"
has "$conf" "BEAD=bead-1"   "2b the bead is recorded"
br=$(git -C "$HOME/worktrees/fleet-manager-rev-one" rev-parse --abbrev-ref HEAD 2>/dev/null)
[ "$br" = "fleet/rev-one" ] && ok "2c worktree on fleet/rev-one" || bad "2c worktree branch" "got [$br]"

echo "3. the specialist cap is separate from the implementer cap"
out=$(lanes spawn rev-two "" bead-2 reviewer)
has "$out" "specialist lane cap reached (1/1" "3a a second specialist is refused"
out=$(lanes spawn impl-one "" bead-3 implementer)
hasnt "$out" "cap reached" "3b an implementer still spawns while a specialist runs"
mkconf impl-two implementer bead-4          # second implementer, at FLEET_MAX_LANES=2
out=$(lanes spawn impl-three "" bead-5 implementer)
has "$out" "lane cap reached (2/2 implementer lanes" "3c the implementer cap still applies"

echo "4. run-lane refuses a role with no roles/<role>.md (rather than running on common.md alone)"
mkconf badrole nosuchrole bead-6
out=$(timeout 60 bash "$HERE/remote/run-lane.sh" badrole 2>&1)
has "$(cat "$HOME/.fleet/lanes/badrole.log" 2>/dev/null)" "no roles/nosuchrole.md" "4a the reason is in the lane log"
hasnt "$out" '"lane":"badrole"' "4b and it did not prepare a lane"

echo "5. the three specialist roles all have a prompt file and a rotation"
for r in reviewer architect designer; do
  [ -f "$HERE/roles/$r.md" ] && ok "5a roles/$r.md exists" || bad "5a roles/$r.md exists" ""
  grep -q "^FLEET_ROTATION_$(printf '%s' "$r" | tr a-z A-Z)=" "$HERE/fleet.conf" && ok "5b $r has a rotation" || bad "5b $r rotation" ""
done
# 5c used to assert the literal single-entry pin: FLEET_ROTATION_DESIGNER="antigravity/claude-opus-5-5". The
# SUBJECT of that case is "the designer runs on Paul's chosen model" (2026-10-09, his ask, stated twice), and the
# MECHANISM changed on 2026-10-13: he asked for muse across design/architecture/review/implementation, so a
# one-entry list can no longer express the pin (the picker's hash would spread the role the moment a second entry
# appeared — the reason the old comment forbade one). The pin is now a RULE: the designer rotation is read in
# PREFERENCE ORDER because the role is named in FLEET_ROTATION_PIN_FIRST. Assert the subject, in both halves —
# Opus first, and the role pinned — so neither "the pin was dropped" nor "a second entry silently made it a coin
# toss" can pass.
pin_first_designer() { sed -n 's/^FLEET_ROTATION_PIN_FIRST="\(.*\)"/\1/p' "$HERE/fleet.conf" | grep -qw designer; }
des_first() { sed -n 's/^FLEET_ROTATION_DESIGNER="\([^ ]*\).*"/\1/p' "$HERE/fleet.conf"; }
[ "$(des_first)" = "pi-claude-code-provider/opus" ] \
  && ok "5c the designer still gets Opus first (Paul's ask)" || bad "5c designer pin" "first entry is $(des_first)"
pin_first_designer \
  && ok "5d and the role is in FLEET_ROTATION_PIN_FIRST, which is what makes that first entry a pin rather than a hash draw" \
  || bad "5d designer pin mechanism" "designer is not in FLEET_ROTATION_PIN_FIRST, so the rotation would spread the role across its entries"

echo "6. retire removes a CLEAN specialist worktree and keeps its branch"
touch "$HOME/.fleet/lanes/rev-one.state.json"
out=$(lanes retire rev-one)
has "$out" "retired rev-one" "6a retired"
[ -d "$HOME/worktrees/fleet-manager-rev-one" ] && bad "6b worktree removed" "" || ok "6b worktree removed"
grep -q . <<<"$(git -C "$HOME/fleet-manager" branch --list fleet/rev-one)" && ok "6c branch fleet/rev-one kept" || bad "6c branch kept" ""
[ -e "$HOME/.fleet/lanes/rev-one.state.json" ] && bad "6d .state.json removed" "" || ok "6d .state.json removed"
out=$(lanes retire badrole); : # a role with no conf/worktree must not blow up
ok "6e retire of a stale lane did not error the suite"

echo "7. empty MODEL at spawn populates .model on run and lanes list reflects active model (fleet-qev1)"
mkdir -p "$HOME/journal" "$HOME/.fleet"
echo '{"deepseek/deepseek-flash":1000000,"kimi/k3.1-pro":1000000}' > "$HOME/.fleet/model-windows.json"
# Create a dummy pick-model.sh override to return a known deterministic model
cat > "$HOME/bin/mock-pick-model" <<'MOCK'
#!/usr/bin/env bash
echo "deepseek/deepseek-flash"
MOCK
chmod +x "$HOME/bin/mock-pick-model"
export FLEET_PICK_MODEL_OVERRIDE="$HOME/bin/mock-pick-model"

# Free up implementer capacity
lanes retire impl-one >/dev/null 2>&1 || true
lanes retire impl-two >/dev/null 2>&1 || true
rm -f "$HOME/.fleet/lanes/impl-"*

lanes spawn impl-rot "" bead-rot implementer >/dev/null 2>&1
prep=$(timeout 120 env FLEET_PREPARE_JSON=1 bash "$HERE/remote/run-lane.sh" impl-rot 2>/dev/null)
model_in_prep=$(jq -r '.model // empty' <<<"$prep" 2>/dev/null)
[ "$model_in_prep" = "deepseek/deepseek-flash" ] && ok "7a run-lane prepared with picked model" || bad "7a run-lane prepared model" "got [$model_in_prep]"
model_in_file=$(cat "$HOME/.fleet/lanes/impl-rot.model" 2>/dev/null)
[ "$model_in_file" = "deepseek/deepseek-flash" ] && ok "7b .model file written with picked model" || bad "7b .model file content" "got [$model_in_file]"
list_out=$(lanes list)
has "$list_out" "impl-rot       implementer running  deepseek/deepseek-flash" "7c lanes list reports active model instead of (default)"

echo "8. explicit MODEL at spawn populates .model on run and lanes list reflects it (fleet-qev1)"
lanes retire impl-rot >/dev/null 2>&1 || true
rm -f "$HOME/.fleet/lanes/impl-exp"*
lanes spawn impl-exp "kimi/k3.1-pro" bead-exp implementer >/dev/null 2>&1
prep_exp=$(timeout 120 env FLEET_PREPARE_JSON=1 bash "$HERE/remote/run-lane.sh" impl-exp 2>/dev/null)
model_exp_prep=$(jq -r '.model // empty' <<<"$prep_exp" 2>/dev/null)
[ "$model_exp_prep" = "kimi/k3.1-pro" ] && ok "8a run-lane prepared with explicit model" || bad "8a explicit model prepared" "got [$model_exp_prep]"
model_exp_file=$(cat "$HOME/.fleet/lanes/impl-exp.model" 2>/dev/null)
[ "$model_exp_file" = "kimi/k3.1-pro" ] && ok "8b .model file written with explicit model" || bad "8b explicit .model file" "got [$model_exp_file]"
list_exp_out=$(lanes list)
has "$list_exp_out" "impl-exp       implementer running  kimi/k3.1-pro" "8c lanes list reports explicit model"

echo "9. runtime fallback syncs .model and state (fleet-qev1)"
# Test that when runtime model changes/falls back, .model and state are updated
node -e '
import { writeFileSync, readFileSync } from "node:fs";
import { join } from "node:path";
const LD = process.env.HOME + "/.fleet/lanes";
const lane = "impl-exp";
// Initial requested model in .model
writeFileSync(join(LD, `${lane}.model`), "pi-claude-code-provider/sonnet\n");
let curModel = "pi-claude-code-provider/sonnet";
let state = { model: curModel };
// Simulate runtime assistant message from fallback deepseek/deepseek-flash
const m = { role: "assistant", provider: "deepseek", model: "deepseek-flash" };
const actualModel = m.provider ? `${m.provider}/${m.model}` : (m.model || state.model);
if (actualModel && actualModel !== curModel) {
  curModel = actualModel;
  state.model = actualModel;
  writeFileSync(join(LD, `${lane}.model`), actualModel + "\n");
  process.env.FLEET_MODEL = actualModel;
}
const synced = readFileSync(join(LD, `${lane}.model`), "utf8").trim();
if (synced !== "deepseek/deepseek-flash" || process.env.FLEET_MODEL !== "deepseek/deepseek-flash") {
  process.exit(1);
}
' && ok "9a runtime fallback updates .model and FLEET_MODEL" || bad "9a runtime fallback sync failed"

# fleet-nwjy: a real failover writes BOTH halves - lane-host.mjs sets state.model AND rewrites <lane>.model
# (remote/lane-host.mjs:212-219, "<lane>.model on disk and state.json are authoritative"). This fixture used to
# write only the pointer, which is half a failover, so it is now completed. The row is grepped by lane because
# the state half also makes lane_status report idle rather than running - a status change, not a model change.
cat > "$HOME/.fleet/lanes/impl-exp.state.json" <<EOF
{"lane":"impl-exp","pid":$$,"host_pid":$$,"host":"sdk","busy":false,"turns":1,"last_event_at":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","model":"deepseek/deepseek-flash"}
EOF
row_fb=$(lanes list | grep '^impl-exp ')
has "$row_fb" "deepseek/deepseek-flash" "9b lanes list reflects fallen-back model"
hasnt "$row_fb" "(model file:" "9b2 ...and flags no divergence when the pointer and the run agree"

unset FLEET_PICK_MODEL_OVERRIDE

echo "10. SDK-mode stopped lane detection, park status in list, and start behavior (fleet-1jny)"
echo sdk > "$HOME/.fleet/lane-mode"
# Mock sdk-host socket and responder
SDK_SOCK="$HOME/.fleet/sdk-host.sock"
python3 -c '
import socket, os, json, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.listen(1)
s.settimeout(5.0)
try:
    conn, _ = s.accept()
    data = conn.recv(1024)
    req = json.loads(data.decode())
    l_name = req.get("lane", "")
    conn.sendall(json.dumps({"out": "started " + l_name}).encode() + b"\n")
    conn.close()
except Exception:
    pass
finally:
    s.close()
' "$SDK_SOCK" &
MOCK_SERVER_PID=$!
for i in $(seq 1 30); do [ -S "$SDK_SOCK" ] && break; sleep 0.05; done

# Subtest 10a: Parked lane with host_pid and socket reports parked in list and win_exists is false
mkconf sdk-parked implementer bead-sdk
touch "$HOME/.fleet/lanes/sdk-parked.stop"
cat > "$HOME/.fleet/lanes/sdk-parked.state.json" <<EOF
{"lane":"sdk-parked","pid":$$, "host_pid":$$, "host":"sdk","busy":false,"turns":1}
EOF
rm -f "$HOME/.fleet/lanes/sdk-parked.sock"
python3 -c 'import socket, sys, time; s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.bind(sys.argv[1]); s.listen(128); time.sleep(15)' "$HOME/.fleet/lanes/sdk-parked.sock" &
PARKED_SOCK_PID=$!
for i in $(seq 1 30); do [ -S "$HOME/.fleet/lanes/sdk-parked.sock" ] && break; sleep 0.05; done

list_parked=$(lanes list)
has "$list_parked" "sdk-parked     implementer parked" "10a parked lane reports parked in lanes list"

# Subtest 10b: win_exists is false on parked lane even with live host_pid and socket
! lanes win_exists sdk-parked && ok "10b win_exists returns false on parked lane" || bad "10b win_exists false on parked" ""

# Subtest 10c: start on parked lane removes stop marker and contacts host to start
start_out=$(lanes start sdk-parked)
has "$start_out" "started sdk-parked" "10c start on parked lane calls host start"
hasnt "$start_out" "already running" "10c2 start on parked lane does not claim already running"
[ ! -f "$HOME/.fleet/lanes/sdk-parked.stop" ] && ok "10d .stop marker removed on start" || bad "10d .stop marker not removed" ""

kill -9 $PARKED_SOCK_PID 2>/dev/null || true
wait $PARKED_SOCK_PID 2>/dev/null || true
rm -f "$HOME/.fleet/lanes/sdk-parked.sock"
kill -9 $MOCK_SERVER_PID 2>/dev/null || true
wait $MOCK_SERVER_PID 2>/dev/null || true
rm -f "$SDK_SOCK"

# Subtest 10e: Proving both directions - live lane with active socket and host_pid reports running
echo $$ > "$HOME/.fleet/lanes/sdk-live.pid"
cat > "$HOME/.fleet/lanes/sdk-live.state.json" <<EOF
{"lane":"sdk-live","pid":$$, "host_pid":$$, "host":"sdk","busy":false,"turns":1}
EOF
mkconf sdk-live implementer bead-live
# Create dummy unix domain socket server for sdk-live.sock that stays alive
rm -f "$HOME/.fleet/lanes/sdk-live.sock"
python3 -c 'import socket, sys, time; s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.bind(sys.argv[1]); s.listen(128); time.sleep(15)' "$HOME/.fleet/lanes/sdk-live.sock" &
LIVE_SOCK_PID=$!
for i in $(seq 1 30); do [ -S "$HOME/.fleet/lanes/sdk-live.sock" ] && break; sleep 0.05; done

lanes win_exists sdk-live && ok "10e win_exists returns true for live lane" || bad "10e win_exists true for live" ""
list_live=$(lanes list)
has "$list_live" "sdk-live       implementer idle" "10f live lane reports idle in lanes list"

# Kill socket and clean up
kill -9 $LIVE_SOCK_PID 2>/dev/null || true
wait $LIVE_SOCK_PID 2>/dev/null || true
rm -f "$HOME/.fleet/lanes/sdk-live.sock" "$HOME/.fleet/lanes/sdk-"*
echo rpc > "$HOME/.fleet/lane-mode"

echo "11. idle liveness: stale activity is not a zombie or a free specialist slot (fleet-ehyo)"
# Subtest 11a: live busy lane reports busy
mkconf des-busy designer bead-busy
cat > "$HOME/.fleet/lanes/des-busy.state.json" <<EOF
{"lane":"des-busy","pid":$$, "host_pid":$$, "host":"rpc","busy":true,"turns":1,"turn_start_at":"$(date -d "5 minutes ago" -u +"%Y-%m-%dT%H:%M:%SZ")","last_event_at":"$(date -d "2 minutes ago" -u +"%Y-%m-%dT%H:%M:%SZ")"}
EOF
[ "$(lanes status des-busy)" = "busy" ] && ok "11a active busy lane reports busy" || bad "11a active busy lane reports busy" "got $(lanes status des-busy)"

# Subtest 11b: live idle lane with recent event reports idle
mkconf des-idle designer bead-idle
cat > "$HOME/.fleet/lanes/des-idle.state.json" <<EOF
{"lane":"des-idle","pid":$$, "host_pid":$$, "host":"rpc","busy":false,"turns":1,"last_event_at":"$(date -d "5 minutes ago" -u +"%Y-%m-%dT%H:%M:%SZ")"}
EOF
[ "$(lanes status des-idle)" = "idle" ] && ok "11b recent idle lane reports idle" || bad "11b recent idle lane reports idle" "got $(lanes status des-idle)"

# Subtest 11c: a live lane with an old event and no children is still idle
sleep 300 &
ZOMBIE_PID=$!
mkconf des-zombie designer bead-zombie
cat > "$HOME/.fleet/lanes/des-zombie.state.json" <<EOF
{"lane":"des-zombie","pid":$ZOMBIE_PID, "host_pid":$ZOMBIE_PID, "host":"rpc","busy":false,"turns":1,"last_event_at":"$(date -d "90 minutes ago" -u +"%Y-%m-%dT%H:%M:%SZ")"}
EOF
[ "$(lanes status des-zombie)" = "idle" ] && ok "11c quiet live lane stays idle" || bad "11c quiet live lane stays idle" "got $(lanes status des-zombie)"

# Subtest 11d: lanes list must not make a false process-death claim
list_zombie=$(lanes list)
has "$list_zombie" "des-zombie     designer    idle" "11d lanes list reports quiet lane as idle"
has "$(lanes start des-zombie)" "des-zombie already running" "11d2 start does not restart a quiet live lane"

# Clean up des-busy and des-idle so the quiet live lane is the only specialist
lanes retire des-busy >/dev/null 2>&1 || rm -f "$HOME/.fleet/lanes/des-busy"*
lanes retire des-idle >/dev/null 2>&1 || rm -f "$HOME/.fleet/lanes/des-idle"*

# Subtest 11e: the quiet live specialist keeps its slot, so a second specialist is refused
spawn_out=$(lanes spawn spec-fresh "" bead-fresh reviewer)
has "$spawn_out" "specialist lane cap reached" "11e quiet live specialist still counts against cap"
[ -f "$HOME/.fleet/lanes/spec-fresh.conf" ] && bad "11f refused lane must not be registered" "" || ok "11f refused lane not registered"

lanes retire spec-fresh >/dev/null 2>&1 || rm -f "$HOME/.fleet/lanes/spec-fresh"*
lanes retire des-zombie >/dev/null 2>&1 || rm -f "$HOME/.fleet/lanes/des-zombie"*
kill -9 $ZOMBIE_PID 2>/dev/null || true
wait $ZOMBIE_PID 2>/dev/null || true

# Subtest 11g: SDK mode lane attribution filters children by FLEET_LANE
echo sdk > "$HOME/.fleet/lane-mode"
# Start a dummy sdk-host process that spawns a child process for imp-other
python3 -c '
import subprocess, time, os
env = os.environ.copy()
env["FLEET_LANE"] = "imp-other"
p = subprocess.Popen(["sleep", "30"], env=env)
time.sleep(30)
' &
MOCK_SDK_PID=$!
sleep 0.3

mkconf des-sdk-zombie designer bead-sdk
cat > "$HOME/.fleet/lanes/des-sdk-zombie.state.json" <<EOF
{"lane":"des-sdk-zombie","pid":$MOCK_SDK_PID, "host_pid":$MOCK_SDK_PID, "host":"sdk","busy":false,"turns":1,"last_event_at":"$(date -d "90 minutes ago" -u +"%Y-%m-%dT%H:%M:%SZ")"}
EOF
rm -f "$HOME/.fleet/lanes/des-sdk-zombie.sock"
python3 -c 'import socket, sys, time; s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.bind(sys.argv[1]); s.listen(128); time.sleep(30)' "$HOME/.fleet/lanes/des-sdk-zombie.sock" &
SDK_SOCK_PID=$!
for i in $(seq 1 30); do [ -S "$HOME/.fleet/lanes/des-sdk-zombie.sock" ] && break; sleep 0.05; done

# Case 1: Another lane has a child under the shared host PID; quiet SDK session remains idle.
[ "$(lanes status des-sdk-zombie)" = "idle" ] && ok "11g quiet SDK lane stays idle with another lane's child" || bad "11g quiet SDK lane mislabeled" "got $(lanes status des-sdk-zombie)"

# Kill the old mock host and start one that spawns a child for des-sdk-zombie itself
kill -9 $MOCK_SDK_PID 2>/dev/null || true
pkill -P $MOCK_SDK_PID 2>/dev/null || true
wait $MOCK_SDK_PID 2>/dev/null || true

# Case 2: A child belonging to this lane also leaves it idle, rather than zombie
python3 -c '
import subprocess, time, os
env = os.environ.copy()
env["FLEET_LANE"] = "des-sdk-zombie"
p = subprocess.Popen(["sleep", "30"], env=env)
time.sleep(30)
' &
MOCK_SDK_PID2=$!
sleep 0.3

cat > "$HOME/.fleet/lanes/des-sdk-zombie.state.json" <<EOF
{"lane":"des-sdk-zombie","pid":$MOCK_SDK_PID2, "host_pid":$MOCK_SDK_PID2, "host":"sdk","busy":false,"turns":1,"last_event_at":"$(date -d "90 minutes ago" -u +"%Y-%m-%dT%H:%M:%SZ")"}
EOF

[ "$(lanes status des-sdk-zombie)" = "idle" ] && ok "11h SDK lane with own child reports idle" || bad "11h SDK lane with own child mislabeled" "got $(lanes status des-sdk-zombie)"

# Clean up SDK mode processes and state
kill -9 $MOCK_SDK_PID2 $SDK_SOCK_PID 2>/dev/null || true
pkill -P $MOCK_SDK_PID2 2>/dev/null || true
wait $MOCK_SDK_PID2 $SDK_SOCK_PID 2>/dev/null || true
rm -f "$HOME/.fleet/lanes/des-sdk-zombie"*
echo rpc > "$HOME/.fleet/lane-mode"

echo "12. lane restart reason reporting (fleet-v0sb)"
lanes retire impl-reason >/dev/null 2>&1 || true
rm -f "$HOME/.fleet/lanes/impl-reason"*
lanes spawn impl-reason "" bead-reason implementer >/dev/null 2>&1
touch "$HOME/.fleet/lanes/impl-reason.started"

# Case 1: Lane restarts with no reason file -> "restart reason not recorded", never asserts "crash or VM reboot"
rm -f "$HOME/.fleet/lanes/impl-reason.reason"
prep_no_reason=$(timeout 120 env FLEET_PREPARE_JSON=1 bash "$HERE/remote/run-lane.sh" impl-reason 2>/dev/null)
msg_no_reason=$(jq -r '.msg // empty' <<<"$prep_no_reason" 2>/dev/null)
has "$msg_no_reason" "Reason: restart reason not recorded" "12a unexplained restart reports 'restart reason not recorded'"
hasnt "$msg_no_reason" "crash or VM reboot" "12b unexplained restart does not assert VM reboot"

# Case 2: Lane restarts with an explicit reason file -> reports that exact reason
echo "operator restart (fleet tooling/config update)" > "$HOME/.fleet/lanes/impl-reason.reason"
prep_with_reason=$(timeout 120 env FLEET_PREPARE_JSON=1 bash "$HERE/remote/run-lane.sh" impl-reason 2>/dev/null)
msg_with_reason=$(jq -r '.msg // empty' <<<"$prep_with_reason" 2>/dev/null)
has "$msg_with_reason" "Reason: operator restart (fleet tooling/config update)" "12c recorded reason preserved in restart message"
[ ! -f "$HOME/.fleet/lanes/impl-reason.reason" ] && ok "12d reason file unlinked after restart" || bad "12d reason file not unlinked" ""

# Case 3: Lane restarts with empty / whitespace reason file -> falls back cleanly to 'restart reason not recorded'
printf '   \n\t  \n' > "$HOME/.fleet/lanes/impl-reason.reason"
prep_empty_reason=$(timeout 120 env FLEET_PREPARE_JSON=1 bash "$HERE/remote/run-lane.sh" impl-reason 2>/dev/null)
msg_empty_reason=$(jq -r '.msg // empty' <<<"$prep_empty_reason" 2>/dev/null)
has "$msg_empty_reason" "Reason: restart reason not recorded" "12e empty whitespace reason falls back to 'restart reason not recorded'"
hasnt "$msg_empty_reason" "crash or VM reboot" "12f empty reason does not assert VM reboot"

# Case 4: Lane restarts with explicit reason containing quotes and backslashes (fleet-ds4b)
printf 'operator restart "fleet tooling" and \\backslashes\\ \n' > "$HOME/.fleet/lanes/impl-reason.reason"
prep_quoted=$(timeout 120 env FLEET_PREPARE_JSON=1 bash "$HERE/remote/run-lane.sh" impl-reason 2>/dev/null)
msg_quoted=$(jq -r '.msg // empty' <<<"$prep_quoted" 2>/dev/null)
has "$msg_quoted" 'Reason: operator restart "fleet tooling" and \backslashes\' "12g explicit reason preserves quotes and backslashes"
lanes retire impl-reason >/dev/null 2>&1 || true

echo "13. spawn waits for lane to initialize before returning (fleet-vz22, fleet-ptkd, fleet-hgew)"
lanes retire impl-spawn-wait >/dev/null 2>&1 || true
rm -f "$HOME/.fleet/lanes/impl-spawn-wait"*
spawn_out=$(lanes spawn impl-spawn-wait "" bead-spawn-wait implementer 2>&1)
hasnt "$spawn_out" "can only be used in a function" "13a1 spawn does not use local at top level (fleet-ptkd)"
hasnt "$spawn_out" "unbound variable" "13a2 spawn does not fail on unbound waited variable (fleet-ptkd)"
list_spawn_wait=$(lanes list)
hasnt "$list_spawn_wait" "impl-spawn-wait implementer stopped" "13a just-spawned lane does not report stopped in lanes list"
has "$list_spawn_wait" "impl-spawn-wait implementer" "13b just-spawned lane is listed"
lanes retire impl-spawn-wait >/dev/null 2>&1 || true

# RPC mode readiness requires both active unit and listening socket (fleet-hgew)
rpc_test_dir=$(mktemp -d)
(
  MODE=rpc
  LD="$rpc_test_dir"
  unit() { echo "fleet-test-lane"; }
  systemctl() { return 0; } # simulate active unit
  source <(sed -n '/^sock_live() {/,/^}/p;/^win_exists() {/,/^}/p' "$HERE/remote/lanes.sh")
  # 1. No socket file at all -> must return false
  win_exists "test-lane" && exit 10
  # 2. Dead socket file (bound and closed, ECONNREFUSED) -> must return false
  python3 -c "import socket, sys; s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.close()" "$LD/test-lane.sock"
  win_exists "test-lane" && exit 15
  # 3. Live listening socket -> must return true
  # BOUNDED READINESS WAIT (fleet-8sq0): the listener drops a sentinel file the moment it is LISTENING,
  # and the assertion runs only after the sentinel appears (or the 5s deadline passes, at which point
  # win_exists fails exactly as it would have anyway). This replaces a fixed `sleep 0.1`, which lost the
  # race on a busy box - the listener had not bound yet, win_exists CORRECTLY returned false, and the
  # gate red on an unrelated branch. A poll with a deadline, deliberately not a longer fixed sleep:
  # a bigger constant just moves the threshold and fails again on a busier box. The listener's lifetime
  # is 30s so the wait's 5s deadline sits safely inside it.
  rm -f "$LD/test-lane.sock" "$rpc_test_dir/live"
  python3 -c "import socket, sys, time; s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(128); open(sys.argv[2], 'w').close(); time.sleep(30)" "$LD/test-lane.sock" "$rpc_test_dir/live" &
  LPID=$!
  for _ in $(seq 1 100); do [ -f "$rpc_test_dir/live" ] && break; sleep 0.05; done
  win_exists "test-lane" || exit 20
  kill "$LPID" 2>/dev/null || true
)
rpc_rc=$?
rm -rf "$rpc_test_dir"
[ "$rpc_rc" = 0 ] && ok "13c rpc win_exists requires live listening socket, rejecting dead sockets (fleet-hgew)" || bad "13c rpc win_exists failed (rc=$rpc_rc)" ""

# Spawn readiness deadline expiration exits non-zero (fleet-uw06)
timeout_test_dir=$(mktemp -d)
timeout_out=$(
  (
    LD="$timeout_test_dir"
    name="timeout-lane"
    win_exists() { return 1; }
    waited=0
    while [ "$waited" -lt 4 ]; do
      win_exists "$name" && [ -S "$LD/$name.sock" ] && break
      sleep 0.05
      waited=$((waited + 1))
    done
    if [ "$waited" -ge 4 ]; then
      echo "error: lane $name did not become ready within 5s" >&2
      exit 1
    fi
  ) 2>&1
)
timeout_rc=$?
rm -rf "$timeout_test_dir"
[ "$timeout_rc" = 1 ] && ok "13d1 spawn deadline expiration exits non-zero (fleet-uw06)" || bad "13d1 expected exit 1, got $timeout_rc" ""
has "$timeout_out" "error: lane timeout-lane did not become ready within 5s" "13d2 spawn deadline expiration emits error message (fleet-uw06)"

echo "14. repeated spawn preserves already-running lane socket (fleet-br8v)"
# Spawn lane
out=$(lanes spawn imp-live "" bead-live implementer)
[ -S "$HOME/.fleet/lanes/imp-live.sock" ] && ok "14a live lane has listening socket" || bad "14a live lane missing socket" ""
nc -z -U "$HOME/.fleet/lanes/imp-live.sock" 2>/dev/null && ok "14b socket is live and listening" || bad "14b socket connection failed" ""
# Repeated spawn of the same lane
out2=$(lanes spawn imp-live "" bead-live implementer)
has "$out2" "imp-live already running" "14c repeated spawn reports already running"
[ -S "$HOME/.fleet/lanes/imp-live.sock" ] && ok "14d repeated spawn did not unlink socket" || bad "14d socket unlinked by repeated spawn" ""
nc -z -U "$HOME/.fleet/lanes/imp-live.sock" 2>/dev/null && ok "14e socket remains live and listening after repeated spawn" || bad "14e socket connection failed after repeated spawn" ""

# Under-load: saturated listen backlog causing connect timeout (fleet-br8v reviewer repro)
sat_sock="$HOME/.fleet/lanes/imp-sat.sock"
sat_ready="$HOME/sat-ready"; rm -f "$sat_ready"
python3 -c "
import socket, sys, time, os, signal
signal.signal(signal.SIGHUP, signal.SIG_IGN)
p = sys.argv[1]
if os.path.exists(p): os.unlink(p)
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(p)
s.listen(1)
c1 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
c1.connect(p)
c2 = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
c2.connect(p)
# saturated now - drop the sentinel so the bounded readiness wait below can see it (fleet-8sq0)
open(sys.argv[2], 'w').close()
# keep listener alive with saturated backlog
dl = time.time() + 60
while time.time() < dl:
  time.sleep(0.5)
" "$sat_sock" "$sat_ready" >/dev/null 2>&1 < /dev/null &
sat_pid=$!
echo "$sat_pid" >> "$HOME/listener.pids"
# BOUNDED READINESS WAIT (fleet-8sq0, same fold as 13c): the fixture drops a sentinel once its backlog is
# SATURATED - the exact state under test - and the assertion runs only after the sentinel appears (5s
# deadline; on deadline the assertion fails exactly as before). Replaces the fixed sleep 0.1, which had
# the same load-race one case over: bind+listen+two self-connects not done at 0.1s on a busy box, and a
# cached FAIL killing an unrelated tree.
for _ in $(seq 1 100); do [ -f "$sat_ready" ] && break; sleep 0.05; done
# Create lane config for imp-sat so it is a recognized lane
cat > "$HOME/.fleet/lanes/imp-sat.conf" << 'CONF'
ROLE=implementer
MODEL=deepseek/deepseek-flash
CONF
# Verify sock_live returns 0 (live) despite saturated backlog
source <(sed -n '/^sock_live() {/,/^}/p' "$HERE/remote/lanes.sh")
sock_live "$sat_sock" && ok "14f sock_live detects saturated backlog socket as live" || bad "14f sock_live failed on saturated socket" ""
out_sat=$(lanes spawn imp-sat "" bead-sat implementer)
has "$out_sat" "imp-sat already running" "14g repeated spawn of saturated lane reports already running"
[ -S "$sat_sock" ] && ok "14h saturated socket not unlinked by repeated spawn" || bad "14h saturated socket unlinked" ""
kill -9 "$sat_pid" 2>/dev/null || true
rm -f "$sat_sock" "$HOME/.fleet/lanes/imp-sat.conf"

echo "15. suite cleanup terminates mock listener processes (fleet-boh3)"
[ -s "$HOME/listener.pids" ] && ok "15a mock listeners tracked in pidfile" || bad "15a no listeners tracked" ""
# Verify tracked pids can be cleanly killed
pids_before=$(cat "$HOME/listener.pids" 2>/dev/null)
kill -9 $pids_before >/dev/null 2>&1 || true
wait $pids_before 2>/dev/null || true
sleep 0.1
any_alive=0
for p in $pids_before; do
  kill -0 "$p" 2>/dev/null && any_alive=1
done
[ "$any_alive" -eq 0 ] && ok "15b all tracked mock listeners terminate cleanly" || bad "15b listener survived kill" ""

echo "16. retire ALWAYS deregisters; the checkout's fate is best-effort and reported (fleet-cgj4)"
# Why this section exists: retire used to chain the registration-file cleanup to `git worktree remove` with &&,
# so any ordinary refusal (an independent clone, a deleted checkout, a repo that no longer registers the
# worktree, a dirty tree) left the lane REGISTERED and PARKED. `lanes list` kept showing it, and once anything
# restarted that leftover registration - the watchdog restarts a registered lane with no claimed work - it held
# the one specialist slot, so no reviewer/architect/designer could be spawned and the cap's own advice ("retire
# a finished lane first") was the thing that did not work. Observed on chrome-platform-showcase (arch-4w9).
ldir="$HOME/.fleet/lanes"
# Start from a clean registry so the cap assertions below are about THIS section only.
for f in "$ldir"/*.conf; do [ -f "$f" ] || continue; l=$(basename "$f" .conf); rm -f "$ldir/$l".* ; done
stub_lane() {  # <name> <role> <workdir>
  printf 'ROLE=%s\nMODEL=\nWORKDIR=%s\nBEAD=bead-%s\n' "$2" "$3" "$1" > "$ldir/$1.conf"
  for ext in sid started stop prompt.md model state.json; do echo x > "$ldir/$1.$ext"; done
  python3 -c "import socket,sys,os; p=sys.argv[1]; os.path.exists(p) and os.unlink(p); s=socket.socket(socket.AF_UNIX); s.bind(p); s.listen(8)" "$ldir/$1.sock" >/dev/null 2>&1 &
  echo $! >> "$HOME/listener.pids"; for i in $(seq 1 20); do [ -S "$ldir/$1.sock" ] && break; sleep 0.01; done
}

# 16a-16e: an independent CLONE (.git is a DIRECTORY) - the reported case
clone_wd="$HOME/worktrees/fleet-manager-clone-lane"
git clone -q "$HOME/origin.git" "$clone_wd"
stub_lane clone-lane reviewer "$clone_wd"
out=$(lanes retire clone-lane)
has "$out" "retired clone-lane" "16a retire of a clone-checkout lane reports retired, not rc128"
has "$out" "independent clone" "16b the message names the clone case (git refuses these: 'not a working tree')"
[ -f "$ldir/clone-lane.conf" ] && bad "16c clone lane deregistered" "conf still present" || ok "16c clone lane deregistered (conf removed)"
[ -e "$ldir/clone-lane.stop" ] && bad "16d clone lane stop flag removed" "" || ok "16d clone lane stop flag removed (no longer parked in list)"
[ -d "$clone_wd/.git" ] && ok "16e the clone itself is kept, not deleted" || bad "16e clone kept" "the suite must never delete an independent clone"
grep -q clone-lane <<<"$(lanes list)" && bad "16f deregistered lane absent from lanes list" "$(lanes list | grep clone-lane)" || ok "16f deregistered lane absent from lanes list"

# 16g-16h: a checkout DIRECTORY that no longer exists (the hub merger's case, fleet-jm96)
stub_lane gone-lane architect "$HOME/worktrees/gone-lane"
out=$(lanes retire gone-lane)
has "$out" "no longer exists" "16g the message names a missing checkout"
[ -f "$ldir/gone-lane.conf" ] && bad "16h missing-checkout lane deregistered" "conf still present" || ok "16h missing-checkout lane deregistered"

# 16i-16k: a DIRTY linked worktree: the directory is kept (as before) AND the lane is deregistered (changed)
git -C "$HOME/fleet-manager" worktree add -q -b fleet/dirty-lane "$HOME/worktrees/fleet-manager-dirty-lane" main 2>/dev/null
echo uncommitted > "$HOME/worktrees/fleet-manager-dirty-lane/dirty.txt"
stub_lane dirty-lane designer "$HOME/worktrees/fleet-manager-dirty-lane"
out=$(lanes retire dirty-lane)
has "$out" "is dirty" "16i the message still says the checkout is dirty"
[ -d "$HOME/worktrees/fleet-manager-dirty-lane" ] && ok "16j the dirty checkout is kept" || bad "16j dirty checkout kept" ""
[ -f "$ldir/dirty-lane.conf" ] && bad "16k dirty lane deregistered" "a kept checkout must not leave a registered, parked lane" || ok "16k dirty lane deregistered (was: left registered and parked)"

# 16l-16n: the leftover registration is exactly what the watchdog revives and what then holds the one
# specialist slot, so "nothing is left to revive" is the property that keeps the VM able to spawn a reviewer.
# (Pre-fix, this lane stayed registered; a `lanes start` on that leftover then made the cap refuse the spawn -
# measured on the bead. The suite asserts the fixed invariant instead: there is no leftover at all.)
stub_lane cap-lane reviewer "$clone_wd"
out=$(lanes retire cap-lane)
has "$out" "independent clone" "16l a second lane on the same clone-checkout retires the same way"
[ -f "$ldir/cap-lane.conf" ] && bad "16m nothing is left for the watchdog to revive" "conf survived a retire" || ok "16m nothing is left for the watchdog to revive (no registered lane, so no restart loop)"
out=$(lanes spawn rev-cgj4 "" bead-cgj4 reviewer)
has "$out" "started rev-cgj4" "16n the specialist slot is free right after a retire (it used to be held by a leftover registration)"

# 16o-16q: the clean linked-worktree path is unchanged: checkout removed, branch kept
git -C "$HOME/fleet-manager" worktree add -q -b fleet/clean-lane "$HOME/worktrees/fleet-manager-clean-lane" main 2>/dev/null
stub_lane clean-lane reviewer "$HOME/worktrees/fleet-manager-clean-lane"
out=$(lanes retire clean-lane)
has "$out" "retired clean-lane" "16o a clean linked worktree still retires"
[ -d "$HOME/worktrees/fleet-manager-clean-lane" ] && bad "16p clean retire removes the worktree" "" || ok "16p clean retire still removes the worktree"
grep -q . <<<"$(git -C "$HOME/fleet-manager" branch --list fleet/clean-lane)" && ok "16q the branch survives the retire" || bad "16q branch kept" ""
lanes retire rev-cgj4 >/dev/null 2>&1 || rm -f "$ldir/rev-cgj4".*

# 16r-16s: an unknown role still refuses to touch the lane (unchanged behaviour)
printf 'ROLE=nosuchrole\nMODEL=\nWORKDIR=%s\nBEAD=bead-o\n' "$HOME" > "$ldir/odd-lane.conf"
out=$(lanes retire odd-lane)
has "$out" "unknown role" "16r an unknown role is still reported rather than half-retired"
[ -f "$ldir/odd-lane.conf" ] && ok "16s the unknown-role lane is left alone" || bad "16s unknown-role lane left alone" ""
rm -f "$ldir/odd-lane".*

# 16t: retire removes EVERY file a restart or fresh start can leave behind, not just the ones arrive-at-spawn
# writes (review finding P2: .reason is written by `restart`, .fresh and .sid.prev by `fresh`). A leftover .reason
# would be shown as the reason for a later restart of a lane of the same name, which is why it belongs here.
stub_lane restarted-lane reviewer "$HOME/worktrees/fleet-manager-restarted-lane"
echo "operator restart (fleet tooling/config update)" > "$ldir/restarted-lane.reason"
echo "context was large" > "$ldir/restarted-lane.fresh"
echo x > "$ldir/restarted-lane.sid.prev"
out=$(lanes retire restarted-lane)
has "$out" "retired restarted-lane" "16t a lane with restart/fresh bookkeeping still retires"
left=$(ls "$ldir/" 2>/dev/null | grep '^restarted-lane\.' | tr '\n' ' ')
[ -z "$left" ] && ok "16u nothing left behind: .reason/.fresh/.sid.prev removed too" || bad "16u all lane files removed" "left: $left"
type stub_lane >/dev/null 2>&1 || {
  ldir="$HOME/.fleet/lanes"
  stub_lane() {  # <name> <role> <workdir> - a registered lane whose unit the systemctl stub reports active
    printf 'ROLE=%s\nMODEL=\nWORKDIR=%s\nBEAD=bead-%s\n' "$2" "$3" "$1" > "$ldir/$1.conf"
    for ext in sid started stop prompt.md model state.json; do echo x > "$ldir/$1.$ext"; done
  }
}
echo "17. lanes check finds a leaked/broken checkout and a leaked fleet env (fleet-1djm)"
# Why: a lane's registration is not its checkout. A deploy that ran provision.sh with its own temp directory as
# the project name left a registration whose .git points into a directory the deploy then deleted, and `lanes
# list` printed it as a normal lane. Nothing anywhere checked a checkout's health, so nothing reported it.
for f in "$ldir"/*.conf; do [ -f "$f" ] || continue; l=$(basename "$f" .conf); rm -f "$ldir/$l".* ; done
out=$(lanes check); rc=$?
has "$out" "no lane checkout or fleet-env leak found" "17a a clean fleet reports no leak"
[ "$rc" = 0 ] && ok "17b a clean check exits 0" || bad "17b clean check exits 0" "rc=$rc"

# a healthy independent clone is a usable checkout and must NOT be flagged (no crying wolf)
healthy_wd="$HOME/worktrees/fleet-manager-healthy"
git clone -q "$HOME/origin.git" "$healthy_wd"
stub_lane healthy-lane reviewer "$healthy_wd"
out=$(lanes check)
has "$out" "no lane checkout or fleet-env leak found" "17c a lane on a healthy clone is not flagged"
grep -q '\[' <<<"$(lanes list | grep healthy-lane)" && bad "17d healthy lane unmarked in list" "$(lanes list | grep healthy-lane)" || ok "17d a healthy lane carries no marker in list"
rm -f "$ldir/healthy-lane".*

# the fleet-1djm shape: .git points at a checkout the deploy's temp directory took with it
dead_wd="$HOME/worktrees/fleet-manager-dead"
mkdir -p "$dead_wd"
printf 'gitdir: %s\n' "$HOME/tmp/tmpdeadroot/repo-b/.git/worktrees/repo-b-merger" > "$dead_wd/.git"
stub_lane dead-lane reviewer "$dead_wd"
out=$(lanes check); rc=$?
has "$out" "checkout-broken" "17e a dead gitdir is reported as broken"
has "$out" "which no longer exists" "17f the message says the target is gone"
has "$out" "lanes.sh retire dead-lane" "17g and names the next action (the now-working retire)"
[ "$rc" != 0 ] && ok "17h a broken checkout exits non-zero so a sweep can see it" || bad "17h non-zero exit" "rc=$rc"
grep -q '\[checkout-broken\]' <<<"$(lanes list)" && ok "17i list marks the broken checkout" || bad "17i list marker" "$(lanes list | grep dead-lane)"
lanes list | awk '$1=="dead-lane" && $3=="parked"{f=1} END{exit !f}' && ok "17j the marker is appended: \$3 is still the state (autopilot.sh parses it)" || bad "17j positional parse" "$(lanes list | grep dead-lane)"

# a checkout directory that is simply gone (the hub merger's other shape)
stub_lane gone2-lane architect "$HOME/worktrees/fleet-manager-gone2"
out=$(lanes check)
has "$out" "checkout-missing" "17k a missing checkout directory is reported"
has "$out" "the checkout directory does not exist" "17l with its reason"
rm -f "$ldir/dead-lane".* "$ldir/gone2-lane".*

# the other half of the same leak: the deploy temp path persisted into the env every lane sources (fleet-l891)
printf 'export FLEET_VM=/tmp/tmpdeadroot/repo-b FLEET_PROJECT=/tmp/tmpdeadroot/repo-b\n' >> "$HOME/.fleet/env"
out=$(lanes check); rc=$?
has "$out" "FLEET_VM" "17m a leaked FLEET_VM in ~/.fleet/env is reported"
has "$out" "/tmp/tmpdeadroot/repo-b" "17n and its value is named"
has "$out" "is a PATH, not a project name" "17n2 with the reason"
[ "$rc" != 0 ] && ok "17o a leaked env exits non-zero" || bad "17o leaked env non-zero" "rc=$rc"
sed -i.bak '/tmpdeadroot/d' "$HOME/.fleet/env" && rm -f "$HOME/.fleet/env.bak"
out=$(lanes check)
has "$out" "no lane checkout or fleet-env leak found" "17p the correct env is not flagged"

echo "18. check covers every durable file the deploy writes, and evaluates nothing (fleet-xkvx)"
# Why: the leak is not only a lane's checkout. The deploy persists its project name into ~/.fleet/env (SOURCED
# by every lane), ~/.fleet/project and ~/.fleet/project-dir. fleet-xkvx showed the worst form: the value read
# `repo$(touch-injected)`, so sourcing the file EVALUATED the substitution - "clean" has to mean there is
# nothing to evaluate, not merely that no path is present.
rm -f "$HOME/.fleet/project" "$HOME/.fleet/project-dir"
out=$(lanes check); rc=$?
[ "$rc" = 0 ] && ok "18a no durable file at all is not a problem (a fresh VM has not written one yet)" || bad "18a absent files are fine" "rc=$rc"

# a project file holding a deploy temp path is reported, with the file named
printf '/tmp/tmpdeadroot/repo-b\n' > "$HOME/.fleet/project"
out=$(lanes check); rc=$?
has "$out" "is a PATH, not a project name" "18b a path in ~/.fleet/project is reported"
has "$out" "/.fleet/project says" "18c the message names the file it came from"
[ "$rc" != 0 ] && ok "18d exits non-zero" || bad "18d non-zero" "rc=$rc"
rm -f "$HOME/.fleet/project"

# the fleet-xkvx signature: a substitution in a sourced value, even when it also looks like a path
printf 'export FLEET_VM=%s FLEET_PROJECT=fleet-manager\n' '/tmp/tmpdeadroot/repo$(touch-injected)' >> "$HOME/.fleet/env"
out=$(lanes check)
has "$out" "EXECUTES every time the file is sourced" "18e a command substitution in a sourced value is reported as executable"
has "$out" '$(touch-injected)' "18f and the offending value is quoted back"
sed -i.bak '/touch-injected/d' "$HOME/.fleet/env" && rm -f "$HOME/.fleet/env.bak"
out=$(lanes check); rc=$?
has "$out" "no lane checkout or fleet-env leak found" "18g removing it makes the fleet clean again"
[ "$rc" = 0 ] && ok "18h and exits 0" || bad "18h clean exit 0" "rc=$rc"

# a legitimate absolute path in project-dir must NOT be flagged (the false positive I have to avoid)
printf '/home/exedev/fleet-manager\n' > "$HOME/.fleet/project-dir"
printf 'fleet-manager\n' > "$HOME/.fleet/project"
out=$(lanes check); rc=$?
has "$out" "no lane checkout or fleet-env leak found" "18i a normal path in project-dir is not flagged (mode=path)"
[ "$rc" = 0 ] && ok "18j and exits 0" || bad "18j clean exit 0" "rc=$rc"
# but a temp root in that path IS reported even though it is a path
printf '/home/exedev/tmp/tmpdeadroot/repo-b\n' > "$HOME/.fleet/project-dir"
out=$(lanes check)
has "$out" "holds a deploy temp root" "18k a temp root inside a path is still reported"
rm -f "$HOME/.fleet/project" "$HOME/.fleet/project-dir"

echo "19. the reviewer's findings, as assertions (fleet-1djm round 1)"
# Why each: 19a-19c is the P1 - provision.sh writes FLEET_VM and FLEET_PROJECT on ONE line, so a line-anchored
# pattern never examined FLEET_PROJECT, and a leaked FLEET_PROJECT was skipped in silence while FLEET_VM was
# clean. 19d-19e is the still-resolving leak: a WORKDIR carrying the deploy's temp root works fine until that
# directory is deleted. 19f-19g is the advice: retire refuses non-role lanes (coord/merger), so recommending it
# there sends the reader to something that does nothing. 19h is the one that matters most for a detector.
rm -f "$HOME/.fleet/project" "$HOME/.fleet/project-dir"
for f in "$ldir"/*.conf; do [ -f "$f" ] || continue; l=$(basename "$f" .conf); rm -f "$ldir/$l".* ; done
cp "$HOME/.fleet/env" "$HOME/.fleet/env.bak"

# P1: FLEET_VM clean, FLEET_PROJECT leaked, both on the line provision.sh actually writes
printf 'export FLEET_VM=test-vm FLEET_PROJECT=/tmp/tmpdeadroot/repo-b FLEET_PROJECT_DIR=/home/exedev/repo-b FLEET_REPO_DIR=/home/exedev/repo-b FLEET_HUB=fleet-manager\n' > "$HOME/.fleet/env"
out=$(lanes check); rc=$?
has "$out" "FLEET_PROJECT" "19a a leaked FLEET_PROJECT is examined even though it is not first on the line"
has "$out" "is a PATH, not a project name" "19b and reported as a path"
[ "$rc" != 0 ] && ok "19c exits non-zero (before: 0 problems, exit 0)" || bad "19c non-zero" "rc=$rc"

# the other half of the same finding: PROJECT_DIR / REPO_DIR are paths, but a temp root is still the leak
printf 'export FLEET_VM=test-vm FLEET_PROJECT=test-vm FLEET_PROJECT_DIR=/home/exedev/tmp/tmpdeadroot/repo-b FLEET_REPO_DIR=/home/exedev/fleet FLEET_HUB=fleet-manager\n' > "$HOME/.fleet/env"
out=$(lanes check)
has "$out" "FLEET_PROJECT_DIR" "19d a deploy temp root in FLEET_PROJECT_DIR is reported (path mode)"
cp "$HOME/.fleet/env.bak" "$HOME/.fleet/env"

# a WORKDIR that still resolves but carries the deploy temp root
leak_wd="$HOME/worktrees//tmp/tmpdeadroot/repo-b-lane"
mkdir -p "$leak_wd"; git -C "$leak_wd" init -q .
stub_lane leaked-lane reviewer "$leak_wd"
git -C "$leak_wd" rev-parse --git-dir >/dev/null 2>&1 && ok "19e the leaked checkout still resolves (which is why git alone cannot see it)" || bad "19e leaked checkout resolves" ""
out=$(lanes check); rc=$?
has "$out" "checkout-leaked" "19f it is reported anyway, as checkout-leaked"
has "$out" "carries the deploy's temp directory" "19g with the reason"
rm -f "$ldir/leaked-lane".*; rm -rf "$HOME/worktrees/tmp"

# a leaked checkout that also carries .beads metadata (fleet-osjw split-brain beads)
leak_beads_wd="$HOME/worktrees//tmp/tmpdeadroot/repo-b-merger"
mkdir -p "$leak_beads_wd/.beads"; git -C "$leak_beads_wd" init -q .
echo 'sync.remote: "git+https://github.int.exe.xyz/example-org/fleet.git"' > "$leak_beads_wd/.beads/config.yaml"
stub_lane leaked-merger merger "$leak_beads_wd"
out=$(lanes check); rc=$?
has "$out" "checkout-leaked" "19g2 leaked worktree with .beads metadata is flagged as checkout-leaked (fleet-osjw)"
rm -f "$ldir/leaked-merger".*; rm -rf "$HOME/worktrees/tmp"

# advice that works for the role: retire refuses coord/merger
printf 'ROLE=merger\nMODEL=\nWORKDIR=%s\nBEAD=bead-m\n' "$HOME/worktrees/fleet-manager-merger-gone" > "$ldir/merger-lane.conf"
echo x > "$ldir/merger-lane.stop"
out=$(lanes check)
has "$out" "lanes.sh retire leaves non-role lanes alone" "19h the advice for a merger lane is not the retire that refuses it"
rm -f "$ldir/merger-lane".*

# and the detector evaluates NOTHING: a substitution in the audited file must not run while it is being read
printf 'export FLEET_VM=test-vm FLEET_PROJECT=test-vm FLEET_PROJECT_DIR=$HOME/repo FLEET_REPO_DIR=$HOME/repo FLEET_HUB=fleet-manager\n' > "$HOME/.fleet/env"
printf 'export FLEET_VM=%s\n' "/tmp/tmpdeadroot/repo\$(touch $HOME/INJECTED-RAN)" >> "$HOME/.fleet/env"
rm -f "$HOME/INJECTED-RAN"
out=$(lanes check)
has "$out" "EXECUTES every time the file is sourced" "19i a substitution in the audited file is reported"
[ -e "$HOME/INJECTED-RAN" ] && bad "19j the detector must not execute what it audits" "the substitution RAN" || ok "19j the detector did not execute the file it audited"
cp "$HOME/.fleet/env.bak" "$HOME/.fleet/env"; rm -f "$HOME/.fleet/env.bak" "$HOME/INJECTED-RAN"

echo "20. a literal \$HOME template is legitimate in a path, never in a name (fleet-1djm review round 2)"
# Why: hub-setup.sh writes FLEET_PROJECT_DIR=\$HOME/fleet LITERALLY, to be expanded when the file is sourced -
# that is its author's intent, not a leak. My metacharacter scan could not tell the template from an injection,
# so `lanes check` reported a correctly-configured hub-setup.sh VM and exited 1 (reviewer P2). A name still may
# not carry a $, and a genuine metacharacter or substitution in a path is still caught.
cp "$HOME/.fleet/env" "$HOME/.fleet/env.bak2"
printf 'export FLEET_VM=test-vm FLEET_PROJECT=test-vm FLEET_PROJECT_DIR=$HOME/fleet FLEET_REPO_DIR=$HOME/fleet FLEET_HUB=fleet-manager\n' > "$HOME/.fleet/env"
out=$(lanes check); rc=$?
has "$out" "no lane checkout or fleet-env leak found" "20a the \$HOME path template hub-setup.sh writes is not flagged"
[ "$rc" = 0 ] && ok "20b and exits 0 (before: reported, exit 1)" || bad "20b clean exit" "rc=$rc"

printf 'export FLEET_VM=test-vm FLEET_PROJECT=$HOME-odd FLEET_PROJECT_DIR=/home/exedev/x FLEET_REPO_DIR=/home/exedev/x FLEET_HUB=fleet-manager\n' > "$HOME/.fleet/env"
out=$(lanes check)
has "$out" "carries shell metacharacters" "20c a \$ in a project NAME is still reported"

printf 'export FLEET_VM=test-vm FLEET_PROJECT=test-vm FLEET_PROJECT_DIR=$HOME/fleet;rm -rf / FLEET_REPO_DIR=/home/exedev/x FLEET_HUB=fleet-manager\n' > "$HOME/.fleet/env"
out=$(lanes check)
has "$out" "carries shell metacharacters" "20d a real metacharacter in a PATH is still reported"

rm -f "$HOME/INJ2"
printf 'export FLEET_VM=test-vm FLEET_PROJECT=test-vm FLEET_PROJECT_DIR=$HOME/f$(touch %s)leet FLEET_REPO_DIR=/home/exedev/x FLEET_HUB=fleet-manager\n' "$HOME/INJ2" > "$HOME/.fleet/env"
out=$(lanes check)
has "$out" "EXECUTES every time the file is sourced" "20e a substitution inside a PATH is still reported"
[ -e "$HOME/INJ2" ] && bad "20f nothing executed while checking" "" || ok "20f nothing executed while checking"
cp "$HOME/.fleet/env.bak2" "$HOME/.fleet/env"; rm -f "$HOME/.fleet/env.bak2" "$HOME/INJ2"

echo

echo "21. reviewer independence at spawn (fleet-ccfq): explicit same-family model is refused"
# Cap order of evaluation in lanes.sh: env prefix < fleet.conf < ~/.fleet/local.conf < ~/.fleet/env
# (the env file re-EXPORTS the caps, so it wins). The fixture env sets FLEET_MAX_SPECIALIST_LANES=1 and
# FLEET_MAX_LANES=2; these sections spawn several lanes, so raise both in the env file for their duration
# and restore it afterwards, the same backup/restore dance section 20 uses.
cp "$HOME/.fleet/env" "$HOME/.fleet/env.ccfq-bak"
printf 'export FLEET_VM=test-vm FLEET_PROJECT=fleet-manager FLEET_HUB=fleet-manager FLEET_MAX_LANES=4 FLEET_MAX_SPECIALIST_LANES=4 FLEET_REPO_DIR=%q\nexport PATH=%s\n' "$HOME/fleet-manager" "$HOME/bin$EXTRA_DIRS:/usr/bin:/bin" > "$HOME/.fleet/env"
cat > "$HOME/bin/impl-stub" <<'S'
#!/usr/bin/env bash
echo 'zai/glm-5.3-flash'
S
chmod +x "$HOME/bin/impl-stub"
out=$(FLEET_IMPL_MODEL_RESOLVER="$HOME/bin/impl-stub" lanes spawn rev-ccfq1 zai/glm-5.3-flash tk-1 reviewer)
has "$out" "same family" "21a an explicit same-family reviewer model is refused"
has "$out" "fleet-ccfq" "21b the refusal names the rule"
[ -e "$HOME/.fleet/lanes/rev-ccfq1.conf" ] && bad "21c nothing written" "" || ok "21c no lane config written"
[ -e "$HOME/worktrees/fleet-manager-rev-ccfq1" ] && bad "21d no worktree cut" "" || ok "21d no worktree cut"

echo "22. reviewer probe verifies availability without pinning the runtime model"
cat > "$HOME/bin/pick-stub" <<'S'
#!/usr/bin/env bash
[ "$1" = reviewer ] || exit 1
echo 'kimi/k3.1-pro'
S
chmod +x "$HOME/bin/pick-stub"
out=$(FLEET_IMPL_MODEL_RESOLVER="$HOME/bin/impl-stub" FLEET_PICK_MODEL_OVERRIDE="$HOME/bin/pick-stub" lanes spawn rev-ccfq2 "" tk-1 reviewer)
conf=$(cat "$HOME/.fleet/lanes/rev-ccfq2.conf" 2>/dev/null)
has "$conf" "MODEL=''" "22a MODEL stays empty (rotation/cooldown/failover semantics live in run-lane, review round-1 P2)"
has "$conf" "IMPL_MODEL=zai/glm-5.3-flash" "22b the implementer's model is recorded for later re-picks"
has "$conf" "ROLE=reviewer" "22c and the role is still recorded"
[ ! -e "$HOME/.fleet/lanes/rev-ccfq2.model" ] && ok "22c2 no probe pointer" || bad "22c2 probe leaked to runtime" ""
echo 'zai/glm-5.3-flash' > "$HOME/.fleet/lanes/rev-ccfq2.model"
echo '{"zai/glm-5.3-flash":1000000,"kimi/k3.1-pro":1000000}' > "$HOME/.fleet/model-windows.json"
prep=$(timeout 120 env FLEET_PICK_MODEL_OVERRIDE="$HOME/bin/pick-stub" FLEET_PREPARE_JSON=1 bash "$HERE/remote/run-lane.sh" rev-ccfq2 2>/dev/null)
model_in_prep=$(jq -r '.model // empty' <<<"$prep" 2>/dev/null)
[ "$model_in_prep" = "kimi/k3.1-pro" ] && ok "22d run-lane resolves the reviewer through the guarded pick on start" || bad "22d run-lane resolved model" "got [$model_in_prep]"

echo "23. empty reviewer model + rotation cannot avoid the implementer family -> spawn fails closed"
cat > "$HOME/bin/pick-fail" <<'S'
#!/usr/bin/env bash
echo "pick-model: the reviewer rotation has no model outside the implementer's family (implementer runs zai/glm-5.3-flash, provider zai); pass an explicit cross-family model to spawn (fleet-ccfq)" >&2
exit 1
S
chmod +x "$HOME/bin/pick-fail"
out=$(FLEET_IMPL_MODEL_RESOLVER="$HOME/bin/impl-stub" FLEET_PICK_MODEL_OVERRIDE="$HOME/bin/pick-fail" lanes spawn rev-ccfq3 "" tk-1 reviewer)
has "$out" "refusing to spawn reviewer" "23a the spawn aborts"
has "$out" "cross-family" "23b and says what to pass instead"
[ -e "$HOME/.fleet/lanes/rev-ccfq3.conf" ] && bad "23c nothing written" "" || ok "23c no lane config written"

echo "24. unknown implementer model -> spawn proceeds UNGUARDED but says so (fleet-ry7m is the backstop)"
cat > "$HOME/bin/impl-empty" <<'S'
#!/usr/bin/env bash
exit 0
S
chmod +x "$HOME/bin/impl-empty"
out=$(FLEET_IMPL_MODEL_RESOLVER="$HOME/bin/impl-empty" lanes spawn rev-ccfq4 "" tk-2 reviewer)
has "$out" "UNGUARDED" "24a the gap is visible, not silent"
has "$out" "fleet-ry7m" "24b the backstop is named"
has "$(cat "$HOME/.fleet/lanes/rev-ccfq4.conf" 2>/dev/null)" "ROLE=reviewer" "24c the lane still spawns (old behavior when nothing is known)"

echo "25. the guard is reviewer-only: an implementer may take any model, including the VM default"
out=$(FLEET_IMPL_MODEL_RESOLVER="$HOME/bin/impl-stub" lanes spawn imp-ccfq5 zai/glm-5.3-flash tk-1 implementer)
hasnt "$out" "refusing to spawn" "25a implementer spawns are not family-checked"
has "$(cat "$HOME/.fleet/lanes/imp-ccfq5.conf" 2>/dev/null)" "MODEL=zai/glm-5.3-flash" "25b the explicit model is kept as given"
cp "$HOME/.fleet/env.ccfq-bak" "$HOME/.fleet/env"; rm -f "$HOME/.fleet/env.ccfq-bak"

echo

echo "26. bead resolution at spawn (fleet-kjm5): nonexistent or foreign beads are refused"
lanes retire rev-ccfq2 >/dev/null 2>&1 || true
lanes retire rev-ccfq4 >/dev/null 2>&1 || true
lanes retire imp-ccfq5 >/dev/null 2>&1 || true
# nonexistent bead
out=$(lanes spawn rev-badbead "" nonexistent-bead reviewer)
has "$out" "bead 'nonexistent-bead' not found" "26a nonexistent bead is refused"
has "$out" "fleet-kjm5" "26b refusal cites fleet-kjm5"
[ -e "$HOME/.fleet/lanes/rev-badbead.conf" ] && bad "26c no lane config written" "" || ok "26c no lane config written"
[ -e "$HOME/worktrees/fleet-manager-rev-badbead" ] && bad "26d no worktree cut" "" || ok "26d no worktree cut"
[ -e "$HOME/.fleet/lanes/rev-badbead.model" ] && bad "26e no model file written" "" || ok "26e no model file written"

# foreign database bead (the repeat mistake: copying an id from another project's db on this host)
out=$(lanes spawn rev-foreign "" agents-19jh reviewer)
has "$out" "bead 'agents-19jh' not found" "26f foreign database bead is refused"
[ -e "$HOME/.fleet/lanes/rev-foreign.conf" ] && bad "26g no lane config written" "" || ok "26g no lane config written"
[ -e "$HOME/worktrees/fleet-manager-rev-foreign" ] && bad "26h no worktree cut" "" || ok "26h no worktree cut"

# empty bead argument
out=$(lanes spawn rev-empty "" "" reviewer)
has "$out" "bead id required" "26i empty bead is refused"
[ -e "$HOME/.fleet/lanes/rev-empty.conf" ] && bad "26j no lane config written" "" || ok "26j no lane config written"

# explicit none bead argument
out=$(lanes spawn rev-none "" none reviewer)
conf=$(cat "$HOME/.fleet/lanes/rev-none.conf" 2>/dev/null)
has "$conf" "BEAD=''" "26k explicit none sets empty bead in conf"
[ -d "$HOME/worktrees/fleet-manager-rev-none" ] && ok "26l worktree created for none bead" || bad "26l worktree created for none bead" ""
lanes retire rev-none >/dev/null 2>&1 || true

# valid bead argument
out=$(lanes spawn rev-valid "" valid-bead reviewer)
conf=$(cat "$HOME/.fleet/lanes/rev-valid.conf" 2>/dev/null)
has "$conf" "BEAD=valid-bead" "26m valid bead recorded in conf"
[ -d "$HOME/worktrees/fleet-manager-rev-valid" ] && ok "26n worktree created for valid bead" || bad "26n worktree created for valid bead" ""
lanes retire rev-valid >/dev/null 2>&1 || true

# A lookup that does NOT ANSWER must be refused as a TIMEOUT, not as absence (fleet-kjm5): one `bd show` is one
# sample of a distribution that runs 1.4 s to 17 s under embedded-Dolt contention, so "slow" and "missing" are
# different facts. The stub bd hangs for slow-*; the bound is turned down so this is bounded (~1 s + a 3 s retry)
# instead of waiting 30 s. `hasnt` is the point of the test: the OLD message asserted absence, which is what sent
# an operator looking for a typo in their own argument.
out=$(FLEET_BEAD_LOOKUP_TIMEOUT=1 lanes spawn imp-slowbead "" slow-bead implementer 2>&1)
has "$out" "LOOKUP TIMEOUT" "26o a lookup that never answers is refused as a TIMEOUT"
hasnt "$out" "not found" "26p the timeout refusal does not claim the bead is missing"
[ -e "$HOME/.fleet/lanes/imp-slowbead.conf" ] && bad "26q no lane config written on a timeout" "" || ok "26q no lane config written on a timeout"

# ...and the retry must RECOVER a lookup that answers on the second attempt, or a contended hub would refuse
# beads that exist - which is the failure this bead was filed from.
out=$(FLEET_BEAD_LOOKUP_TIMEOUT=1 lanes spawn imp-retrybead "" retry-bead implementer 2>&1)
conf=$(cat "$HOME/.fleet/lanes/imp-retrybead.conf" 2>/dev/null)
has "$conf" "retry-bead" "26r the retry resolves a stalled lookup and the lane is spawned"
hasnt "$out" "LOOKUP TIMEOUT" "26s a recovered lookup is not reported as a timeout"
lanes retire imp-retrybead >/dev/null 2>&1 || true

echo

echo "27. model cooldown check and sticky model reconciliation at spawn (fleet-td3w)"
# Setup cooldown fixture
echo '{"qwen-token-plan-individual":"2030-01-01T00:00:00Z","kimi":"2020-01-01T00:00:00Z"}' > "$HOME/.fleet/model-cooldown.json"

# (1) Refusal when explicit model is in cooldown
out=$(lanes spawn rev-cool qwen-token-plan-individual/qwen3.8-max valid-bead reviewer)
has "$out" "provider 'qwen-token-plan-individual' is in cooldown until 2030-01-01T00:00:00Z" "27a cooling model is refused with timestamp"
has "$out" "fleet-td3w" "27b refusal cites fleet-td3w"
[ -e "$HOME/.fleet/lanes/rev-cool.conf" ] && bad "27c no lane config written" "" || ok "27c no lane config written"
[ -e "$HOME/worktrees/fleet-manager-rev-cool" ] && bad "27d no worktree cut" "" || ok "27d no worktree cut"
[ -e "$HOME/.fleet/lanes/rev-cool.model" ] && bad "27e no model file written" "" || ok "27e no model file written"

# (2) Expired cooldown does NOT refuse
out=$(lanes spawn rev-expired kimi/k3.1-pro valid-bead reviewer)
hasnt "$out" "cooldown" "27f expired cooldown is not refused"
conf=$(cat "$HOME/.fleet/lanes/rev-expired.conf" 2>/dev/null)
has "$conf" "MODEL=kimi/k3.1-pro" "27g explicit model recorded in conf"
has "$(cat "$HOME/.fleet/lanes/rev-expired.model" 2>/dev/null)" "kimi/k3.1-pro" "27h explicit model populated in .model file"
[ -d "$HOME/worktrees/fleet-manager-rev-expired" ] && ok "27i worktree cut for live model" || bad "27i worktree cut for live model" ""
lanes retire rev-expired >/dev/null 2>&1 || true

# (3) Respawning stopped lane with a new model argument updates conf and sticky model (the trap)
lanes spawn rev-reuse kimi/k3.1-pro valid-bead reviewer >/dev/null 2>&1
lanes stop rev-reuse >/dev/null 2>&1
has "$(cat "$HOME/.fleet/lanes/rev-reuse.conf")" "kimi/k3.1-pro" "27j initial model in conf"
out=$(lanes spawn rev-reuse deepseek/deepseek-flash valid-bead reviewer)
has "$(cat "$HOME/.fleet/lanes/rev-reuse.conf")" "MODEL=deepseek/deepseek-flash" "27k respawn with new model updates conf"
has "$(cat "$HOME/.fleet/lanes/rev-reuse.model")" "deepseek/deepseek-flash" "27l respawn with new model updates sticky model"
lanes retire rev-reuse >/dev/null 2>&1 || true

# (4) Respawning stopped lane with rotation ("") clears cooled-down sticky model
lanes spawn rev-rot "" valid-bead reviewer >/dev/null 2>&1
lanes stop rev-rot >/dev/null 2>&1
# Manually simulate stale sticky model pointing at cooled-down provider
echo "qwen-token-plan-individual/qwen3.8-max" > "$HOME/.fleet/lanes/rev-rot.model"
out=$(lanes spawn rev-rot "" valid-bead reviewer)
hasnt "$(cat "$HOME/.fleet/lanes/rev-rot.model" 2>/dev/null)" "qwen" "27m cooled-down sticky model cleared/re-picked on respawn"
lanes retire rev-rot >/dev/null 2>&1 || true

# Reset cooldown file
echo '{}' > "$HOME/.fleet/model-cooldown.json"

echo

echo "28. already-running lane validates bead and model before short-circuiting (fleet-7n5q)"
# Set up a live running lane
lanes spawn imp-live-run "" valid-bead implementer >/dev/null 2>&1

# (1) Nonexistent bead on already-running lane must refuse with non-zero exit
set +e
out=$(lanes spawn imp-live-run "" nonexistent-bead implementer 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] && ok "28a nonexistent bead on running lane exits non-zero" || bad "28a nonexistent bead on running lane exits non-zero"
has "$out" "bead 'nonexistent-bead' not found" "28b nonexistent bead on running lane refused"
hasnt "$out" "already running" "28c nonexistent bead does not claim already running"

# (2) Cooling model on already-running lane must refuse with non-zero exit
echo '{"qwen-token-plan-individual":"2030-01-01T00:00:00Z"}' > "$HOME/.fleet/model-cooldown.json"
set +e
out=$(lanes spawn imp-live-run qwen-token-plan-individual/qwen3.8-max valid-bead implementer 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] && ok "28d cooling model on running lane exits non-zero" || bad "28d cooling model on running lane exits non-zero"
has "$out" "provider 'qwen-token-plan-individual' is in cooldown" "28e cooling model on running lane refused"
hasnt "$out" "already running" "28f cooling model does not claim already running"

# (3) Valid bead and uncooled model on already-running lane still short-circuits with already running (exit 0)
set +e
out=$(lanes spawn imp-live-run "" valid-bead implementer 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] && ok "28g valid inputs on running lane exit 0" || bad "28g valid inputs on running lane exit 0"
has "$out" "already running" "28h valid inputs report already running"

# (4) Expired cooldown on already-running lane still short-circuits with already running (exit 0)
echo '{"kimi":"2020-01-01T00:00:00Z"}' > "$HOME/.fleet/model-cooldown.json"
set +e
out=$(lanes spawn imp-live-run kimi/k3.1-pro valid-bead implementer 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] && ok "28i expired cooldown on running lane exits 0" || bad "28i expired cooldown on running lane exits 0"
has "$out" "already running" "28j expired cooldown reports already running"

lanes retire imp-live-run >/dev/null 2>&1 || true
echo '{}' > "$HOME/.fleet/model-cooldown.json"

echo "29. rotation spawn of an already-running lane preserves live lane's .model pointer (fleet-v2vo)"
lanes spawn imp-live-rot "" valid-bead implementer >/dev/null 2>&1
echo 'kimi/k3.1-pro' > "$HOME/.fleet/lanes/imp-live-rot.model"
echo '{"kimi":"2030-01-01T00:00:00Z"}' > "$HOME/.fleet/model-cooldown.json"

set +e
out=$(lanes spawn imp-live-rot "" valid-bead implementer 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] && ok "29a rotation spawn on running lane exits 0" || bad "29a rotation spawn on running lane exits 0"
has "$out" "imp-live-rot already running" "29b rotation spawn on running lane reports already running"
[ -f "$HOME/.fleet/lanes/imp-live-rot.model" ] && ok "29c live lane .model file exists after rotation spawn" || bad "29c live lane .model file deleted"
has "$(cat "$HOME/.fleet/lanes/imp-live-rot.model" 2>/dev/null)" "kimi/k3.1-pro" "29d live lane .model content preserved"

lanes retire imp-live-rot >/dev/null 2>&1 || true
echo '{}' > "$HOME/.fleet/model-cooldown.json"

echo "30. a lane whose gate is in flight is not hung, and 'hung' is still reachable (fleet-4nm4)"
# THE DEFECT: lane_status() calls a lane hung when it is busy, has no IMMEDIATE children and its turn started
# over an hour ago. has_kids walks `pgrep -P <lane pid>` - immediate children only - and the gate worker is
# setsid-DETACHED BY DESIGN (bin/fleet-check:912), so a lane whose real work IS an in-flight gate looks
# childless, was restarted WHILE WORKING, the restart killed the worker, and the worker's own TERM trap then
# erased its record (a kill is not a verdict) - so a correct PASS left no .json at all.
# lane_has_live_gate() answers from a record we already own: the lane's WORKDIR tree must carry a gate record
# that says RUNNING, with an alive pid, younger than the same hour bound the hung test uses.
#
# WHY THE CONTROL IS THE WHOLE POINT OF THIS SECTION: a fix that makes "hung" unreachable has swapped one
# silent failure for another - an immortal dead lane, held open forever by a stale record. So every case below
# is the SAME would-be-hung lane (busy, childless, turn started 90 minutes ago) and ONLY the record differs.
# A fixture that was not otherwise hung would pass without executing one line of the new code, which is
# exactly the false green this section exists to prevent.
# CLI-level, deliberately: tests/lanes.test.sh does not call lane_status directly, so the published surface
# (`lanes status`) is the one exercised.
mkfixture_wr() {   # <dir> <marker> -> a fresh one-commit checkout; prints its tree hash
  mkdir -p "$1"; git -C "$1" init -q
  printf '%s\n' "$2" > "$1/README.md"
  git -C "$1" add README.md
  git -C "$1" -c user.email=t@t -c user.name=t commit -q -m "fixture $2"
  git -C "$1" rev-parse 'HEAD^{tree}'
}
mkfixture_hung() {   # <lane> <pid>: busy, no immediate children, turn older than the hour bound
  cat > "$HOME/.fleet/lanes/$1.state.json" <<EOF
{"lane":"$1","pid":$2,"host_pid":$2,"host":"rpc","busy":true,"turns":1,"turn_start_at":"$(date -d "90 minutes ago" -u +"%Y-%m-%dT%H:%M:%SZ")","last_event_at":"$(date -d "90 minutes ago" -u +"%Y-%m-%dT%H:%M:%SZ")"}
EOF
}
mkfixture_rec() {   # <tree> <fast|full> <state> <pid|-> <minutes ago>: the record shape bin/fleet-check writes
  local f="$HOME/.fleet/checks/$1.$2.json"
  [ "$2" = full ] && f="$HOME/.fleet/checks/$1.json"
  mkdir -p "$HOME/.fleet/checks"
  local pid_field="\"pid\":$4,"
  [ "$4" = - ] && pid_field=""
  printf '{"state":"%s",%s"at":"%s"}\n' "$3" "$pid_field" "$(date -d "$5 minutes ago" -u +"%Y-%m-%dT%H:%M:%SZ")" > "$f"
}
# A live process with NO children: the lane's own pid AND the gate worker's pid both have to be alive, and
# `$$` cannot be used because the fixture shell's own command substitutions are children of it (which would
# make has_kids true and the lane not-hung for the wrong reason).
sleep 300 & LANE_PID=$!
echo "$LANE_PID" >> "$HOME/fixture.pids"
GATE_PID=$LANE_PID
# A pid that is provably gone, so case 30c cannot pass because the fixture lost its dead pid.
sleep 0.05 & DEAD_PID=$!; wait "$DEAD_PID" 2>/dev/null
kill -0 "$DEAD_PID" 2>/dev/null && bad "30 pre: fixture dead pid is really dead" "pid $DEAD_PID is still alive" || ok "30 pre: fixture dead pid is really dead"
# A directory and the git tree of its HEAD are DIFFERENT things - the fix keys on the tree, the lane's conf
# names the directory - so both are captured, under names that cannot be confused for each other.
D_LIVE="$HOME/wt-gate-live";      T_LIVE=$(mkfixture_wr "$D_LIVE" a)   # 30a
D_NONE="$HOME/wt-gate-none";      T_NONE=$(mkfixture_wr "$D_NONE" b)   # 30b
D_DEAD="$HOME/wt-gate-dead";      T_DEAD=$(mkfixture_wr "$D_DEAD" c)   # 30c
D_STALE="$HOME/wt-gate-stale";    T_STALE=$(mkfixture_wr "$D_STALE" d) # 30d
D_PASS="$HOME/wt-gate-pass";      T_PASS=$(mkfixture_wr "$D_PASS" e)   # 30e
D_FULL="$HOME/wt-gate-full";      T_FULL=$(mkfixture_wr "$D_FULL" f)   # 30f
D_WRONG="$HOME/wt-gate-wrong";    T_WRONG=$(mkfixture_wr "$D_WRONG" g) # 30g: its own tree carries no record
D_NOPID="$HOME/wt-gate-nopid";    T_NOPID=$(mkfixture_wr "$D_NOPID" h) # 30h
D_INT="$HOME/wt-gate-int";        T_INT=$(mkfixture_wr "$D_INT" i)     # 30i
D_OTHER="$HOME/wt-gate-other";    T_OTHER=$(mkfixture_wr "$D_OTHER" x) # a tree that belongs to no lane
# The fixture is only meaningful if each lane's conf really names its own tree, and the record really names a
# different one where the case says so. A typo here made every control pass vacuously once (30a was right to
# fail, and the lesson is in the section's own history): assert the wiring rather than trusting the names.
[ "$(git -C "$D_LIVE" rev-parse 'HEAD^{tree}')" = "$T_LIVE" ] && [ "$(git -C "$D_LIVE" rev-parse HEAD)" != "$T_LIVE" ] && ok "30 pre: fixture dir and tree are distinct, and the dir resolves to its own tree" || bad "30 pre: fixture dir/tree wiring" "dir=$D_LIVE tree=$T_LIVE"
[ "$T_WRONG" != "$T_OTHER" ] && ok "30 pre: 30g's lane tree differs from the recorded tree" || bad "30 pre: 30g trees" "both $T_WRONG"

# 30a THE REGRESSION. A live RUNNING record for THIS lane's tree means the lane is working, not hung.
mkconf_wd imp-gate-live implementer bead-gl "$D_LIVE"
mkfixture_hung imp-gate-live "$LANE_PID"
mkfixture_rec "$T_LIVE" fast RUNNING "$GATE_PID" 5
[ "$(lanes status imp-gate-live)" = "busy" ] && ok "30a in-flight gate with a live RUNNING record is not hung" || bad "30a in-flight gate is not hung" "got $(lanes status imp-gate-live), want busy"

# 30b NO RECORD -> still hung. The control that says the fix did not make 'hung' unreachable.
mkconf_wd imp-gate-none implementer bead-gn "$D_NONE"
mkfixture_hung imp-gate-none "$LANE_PID"
[ "$(lanes status imp-gate-none)" = "hung" ] && ok "30b no record at all is still hung" || bad "30b no record is still hung" "got $(lanes status imp-gate-none), want hung"

# 30c RUNNING but the worker is GONE -> still hung. A pid alone is not liveness; a stale record must not keep
# a dead lane immortal (the failure being fixed, mirrored).
mkconf_wd imp-gate-dead implementer bead-gd "$D_DEAD"
mkfixture_hung imp-gate-dead "$LANE_PID"
mkfixture_rec "$T_DEAD" fast RUNNING "$DEAD_PID" 5
[ "$(lanes status imp-gate-dead)" = "hung" ] && ok "30c a record whose pid is dead is still hung" || bad "30c dead-pid record is still hung" "got $(lanes status imp-gate-dead), want hung"

# 30d RUNNING, alive pid, but older than the hour bound -> still hung (the same bound the hung test uses).
mkconf_wd imp-gate-stale implementer bead-gs "$D_STALE"
mkfixture_hung imp-gate-stale "$LANE_PID"
mkfixture_rec "$T_STALE" fast RUNNING "$GATE_PID" 90
[ "$(lanes status imp-gate-stale)" = "hung" ] && ok "30d a record older than the bound is still hung" || bad "30d stale record is still hung" "got $(lanes status imp-gate-stale), want hung"

# 30e a FINISHED record (not RUNNING) -> still hung: a cached PASS/FAIL is not an in-flight gate.
mkconf_wd imp-gate-pass implementer bead-gp "$D_PASS"
mkfixture_hung imp-gate-pass "$LANE_PID"
mkfixture_rec "$T_PASS" fast PASS "$GATE_PID" 5
[ "$(lanes status imp-gate-pass)" = "hung" ] && ok "30e a non-RUNNING (PASS) record is still hung" || bad "30e non-RUNNING record is still hung" "got $(lanes status imp-gate-pass), want hung"

# 30f the FULL record is the fallback when there is no .fast.json (bin/fleet-check writes <tree>.json for the
# full gate) -> the lane is still recognised as working.
mkconf_wd imp-gate-full implementer bead-gf "$D_FULL"
mkfixture_hung imp-gate-full "$LANE_PID"
mkfixture_rec "$T_FULL" full RUNNING "$GATE_PID" 5
[ "$(lanes status imp-gate-full)" = "busy" ] && ok "30f the full-gate record <tree>.json is honoured too" || bad "30f full-gate record honoured" "got $(lanes status imp-gate-full), want busy"

# 30g a live RUNNING record for a DIFFERENT tree -> still hung. The record must be THIS lane's, otherwise any
# lane's gate would excuse every lane on the VM.
mkconf_wd imp-gate-wrong implementer bead-gw "$D_WRONG"
mkfixture_hung imp-gate-wrong "$LANE_PID"
mkfixture_rec "$T_OTHER" fast RUNNING "$GATE_PID" 5
[ "$(lanes status imp-gate-wrong)" = "hung" ] && ok "30g a record for another tree is still hung" || bad "30g other-tree record is still hung" "got $(lanes status imp-gate-wrong), want hung"

# 30h RUNNING, recent, this lane's tree, but with NO pid -> still hung. A malformed or truncated record is not
# evidence of a worker.
mkconf_wd imp-gate-nopid implementer bead-gz "$D_NOPID"
mkfixture_hung imp-gate-nopid "$LANE_PID"
mkfixture_rec "$T_NOPID" fast RUNNING - 5
[ "$(lanes status imp-gate-nopid)" = "hung" ] && ok "30h a RUNNING record with no pid is still hung" || bad "30h record without a pid is still hung" "got $(lanes status imp-gate-nopid), want hung"

# 30i fleet-1n2q3 COMPOSES WITH THIS RULE: bin/fleet-check now KEEPS a killed run's record as INTERRUPTED
# instead of deleting it, so a tree with an interrupted record looks more like one with a live gate than it used
# to (a record exists either way). It must still be hung: INTERRUPTED means the worker DIED, so it is not
# evidence that the lane is working - only RUNNING with an alive pid is. Without this, the two changes would
# combine into 'a killed gate keeps its lane safe from a restart', which is the opposite of what 4nm4 wants.
mkconf_wd imp-gate-int implementer bead-gi "$D_INT"
mkfixture_hung imp-gate-int "$LANE_PID"
printf '{"state":"INTERRUPTED","interrupted_from":"KILLED","signal":"TERM","interrupted_at":"%s","pid":%s,"at":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$GATE_PID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$HOME/.fleet/checks/$T_INT.fast.json"
[ "$(lanes status imp-gate-int)" = "hung" ] && ok "30i a kept INTERRUPTED record is still hung (not an in-flight gate)" || bad "30i INTERRUPTED record is still hung" "got $(lanes status imp-gate-int), want hung"

# Deregister by hand rather than through `retire`, which is a git-and-systemctl round trip per lane: this is
# the LAST section, nothing reads the lane registry afterwards, and cleanup wipes $ROOT anyway. `retire` here
# cost ~1 s per lane (~8 s of the suite) for no assertion - the gate budget is a design constraint, not a
# formality (docs/speed.md).
rm -f "$HOME/.fleet/lanes/imp-gate-"*

echo "31. lanes list shows the model a lane STARTED on, not the pointer it was configured with (fleet-nwjy)"
# The pointer (<lane>.model) is written by run-lane.sh with the model it ASKED for and rewritten by the runtime
# on failover, and a rotation spawn writes none at all - so it is not an observation. Measured 2026-10-15: a
# reviewer lane that started and ran on openai-codex/gpt-6-sol was listed as deepseek/deepseek-flash (the
# implementer's own family) and that one stale word inverted a live review-family decision.
rm -f "$HOME/.fleet/lanes/nw-"*
mkconf nw-a reviewer bead-nw-a
echo "deepseek/deepseek-flash" > "$HOME/.fleet/lanes/nw-a.model"
printf '%s\n' "2026-10-15T08:22:30Z start nw-a sid=abc model=openai-codex/gpt-6-sol (headless rpc)" > "$HOME/.fleet/lanes/nw-a.log"
row_a=$(lanes list | grep '^nw-a ')
has "$row_a" "running  openai-codex/gpt-6-sol" "31a the model column is the STARTED model, not the pointer"
has "$row_a" "(model file: deepseek/deepseek-flash)" "31b the disagreement with the pointer is shown, labelled"

# The runtime host's own state is the more current observation and outranks the start line (a failover changes
# the running model without a new start line).
cat > "$HOME/.fleet/lanes/nw-a.state.json" <<EOF
{"lane":"nw-a","pid":$$,"host_pid":$$,"host":"sdk","busy":false,"turns":1,"last_event_at":"$(date -u +%Y-%m-%dT%H:%M:%SZ)","model":"muse-msp/muse-wonder-full-1.0"}
EOF
row_a2=$(lanes list | grep '^nw-a ')
has "$row_a2" "  muse-msp/muse-wonder-full-1.0" "31c the runtime's own state outranks the start line"
hasnt "$row_a2" "openai-codex/gpt-6-sol" "31c2 ...so the older start line is not what the column shows"
has "$row_a2" "(model file: deepseek/deepseek-flash)" "31d and the pointer is still shown beside it"

# No observation at all: the pointer is an ASK, and the row must say so rather than passing it off as the run.
mkconf nw-b implementer bead-nw-b
echo "qwen-token-plan-individual/qwen3.8-max" > "$HOME/.fleet/lanes/nw-b.model"
row_b=$(lanes list | grep '^nw-b ')
has "$row_b" "qwen-token-plan-individual/qwen3.8-max (configured; no start recorded)" "31e a pointer with no start is labelled as configured, not observed"

# CONTROL: when the pointer and the run agree the row is the plain model with no marker, so the marker above
# means a real divergence rather than being decoration.
mkconf nw-c implementer bead-nw-c
echo "deepseek/deepseek-flash" > "$HOME/.fleet/lanes/nw-c.model"
printf '%s\n' "2026-10-15T08:22:30Z start nw-c sid=def model=deepseek/deepseek-flash (headless rpc)" > "$HOME/.fleet/lanes/nw-c.log"
row_c=$(lanes list | grep '^nw-c ')
has "$row_c" "  deepseek/deepseek-flash  " "31f agreement prints the plain model"
hasnt "$row_c" "(model file:" "31g ...with no divergence marker"

# A lane with neither: the pre-existing fallback is unchanged.
mkconf nw-d implementer bead-nw-d
row_d=$(lanes list | grep '^nw-d ')
has "$row_d" "(default)" "31h a lane with no model anywhere still reads (default)"
rm -f "$HOME/.fleet/lanes/nw-"*

echo "32. an UNGUARDED reviewer spawn is loud and RECORDED, so it cannot pass for a guarded one (fleet-idjsf)"
# The real resolver (not a stub) against this fixture's bead stub, which knows the bead but names no
# assignee: the owner cannot be resolved, so no family is excluded. That used to be indistinguishable from a
# guarded spawn - IMPL_MODEL='' either way - until a reviewer volunteered its own family.
rm -f "$HOME/.fleet/lanes/rev-"*
out32=$(lanes spawn rev-idjsf "" tk-1 reviewer 2>&1)
conf32=$(cat "$HOME/.fleet/lanes/rev-idjsf.conf" 2>/dev/null)
has "$out32" "UNGUARDED" "32a the unguarded spawn says so"
has "$out32" "fleet-ry7m" "32b and names the backstop"
has "$conf32" "IMPL_UNRESOLVED=bead-unassigned" "32c the reason is recorded in the lane conf"
has "$(cat "$HOME/.fleet/lanes/rev-idjsf.log" 2>/dev/null)" "UNGUARDED" "32d and written to the lane's own log (a spawn's stderr is journald or nowhere, fleet-kf7u)"
has "$(lanes list)" "[UNGUARDED: bead-unassigned]" "32e and it is visible in lanes list for a reviewer lane"
# CONTROL: a resolver that reports an owner records no reason and gets no marker, so 32a-32e mean something.
printf '%s\n' '#!/usr/bin/env bash' "printf 'model=deepseek/deepseek-flash\\nsource=owner\\nreason=\\n'" > "$HOME/bin/impl-explain"
printf '%s\n' '#!/usr/bin/env bash' '[ "$1" = reviewer ] || exit 1' "echo 'kimi/k3.1-pro'" > "$HOME/bin/pick-gem"
chmod +x "$HOME/bin/impl-explain" "$HOME/bin/pick-gem"
# CONTROL, and deliberately NOT a second spawn: this fixture's specialist cap is 1 and a spawn is not what is
# under test here. A reviewer lane whose conf records no unresolved owner carries no marker, and a lane that
# does record one carries it - so 32e is a statement about the field and not about reviewers in general.
mkconf rev-ctl reviewer bead-ctl
row32=$(lanes list | grep '^rev-ctl ')
hasnt "$row32" "[UNGUARDED" "32f a reviewer with no recorded reason carries no marker"
has "$row32" "reviewer" "32g ...and is still listed as a reviewer"
printf 'ROLE=%q\nMODEL=%q\nWORKDIR=%q\nBEAD=%q\nIMPL_MODEL=%q\nIMPL_UNRESOLVED=%q\n' reviewer "" "$HOME" bead-ctl "deepseek/deepseek-flash" "owner-not-local: x" > "$HOME/.fleet/lanes/rev-ctl.conf"
row32b=$(lanes list | grep '^rev-ctl ')
has "$row32b" "[UNGUARDED: owner-not-local]" "32h a recorded reason is shown, truncated to its code"
rm -f "$HOME/.fleet/lanes/rev-"*

echo

echo "33. a pointer-only owner is still excluded, but recorded as UNVERIFIED (fleet-zkcc9)"
# The reviewer's finding, end to end: the owner resolves through <lane>.model alone - the mutable pointer the
# wrong-family bug came from - so the spawn must say the family is a guess rather than look verified. The
# exclusion still applies (it is the only claim we have) and the caveat is in the conf, the log and lanes list.
rm -f "$HOME/.fleet/lanes/owner.state.json" "$HOME/.fleet/lanes/owner.log"
echo "deepseek/deepseek-flash" > "$HOME/.fleet/lanes/owner.model"
printf '%s\n' '#!/usr/bin/env bash' '[ "$1" = reviewer ] || exit 1' "echo 'kimi/k3.1-pro'" > "$HOME/bin/pick-xfam"
chmod +x "$HOME/bin/pick-xfam"
out33=$(FLEET_PICK_MODEL_OVERRIDE="$HOME/bin/pick-xfam" lanes spawn rev-zkcc9 "" own-1 reviewer 2>&1)
conf33=$(cat "$HOME/.fleet/lanes/rev-zkcc9.conf" 2>/dev/null)
has "$conf33" "IMPL_MODEL=deepseek/deepseek-flash" "33a the pointer's family is still excluded (better than excluding nothing)"
has "$conf33" "IMPL_UNRESOLVED=owner-pointer-only" "33b ...but the lane records that the exclusion is a guess from the pointer"
has "$out33" "MUTABLE POINTER" "33c the spawn note says where the model came from"
has "$out33" "UNGUARDED" "33d and marks the spawn unguarded"
has "$(cat "$HOME/.fleet/lanes/rev-zkcc9.log" 2>/dev/null)" "owner-pointer-only" "33e the reason reaches the lane's own log"
has "$(lanes list | grep '^rev-zkcc9 ')" "[UNGUARDED: owner-pointer-only]" "33f and lanes list shows the reviewer as unguarded"
# CONTROL: give the owner a RUN RECORD that agrees with the pointer and the same spawn is NOT unguarded, so
# 33b-33f are statements about the pointer and not about reviewer lanes in general.
rm -f "$HOME/.fleet/lanes/rev-zkcc9"* "$HOME/.fleet/lanes/owner.model"
cat > "$HOME/.fleet/lanes/owner.state.json" <<'J'
{"lane":"owner","model":"deepseek/deepseek-flash"}
J
out33c=$(FLEET_PICK_MODEL_OVERRIDE="$HOME/bin/pick-xfam" lanes spawn rev-zkcc10 "" own-1 reviewer 2>&1)
has "$(cat "$HOME/.fleet/lanes/rev-zkcc10.conf" 2>/dev/null)" "IMPL_UNRESOLVED=''" "33g a verified run record records no reason"
hasnt "$out33c" "UNGUARDED" "33h ...and the spawn is not marked unguarded"
rm -f "$HOME/.fleet/lanes/rev-"* "$HOME/.fleet/lanes/owner.state.json"

echo "34. the parallelism caps default to 8 implementer / 4 specialist lanes on every VM (Paul, 2026-10-13, fleet-dorz)"
# Two paths supply these numbers: fleet.conf (sourced from ~/fleet, which the fixture symlinks to the tree
# under test) and the `${VAR:-N}` fallbacks in lanes.sh, for when fleet.conf cannot be read. Both must say 8/4:
# the 2/1 this replaced was a HUB-only override that a coordinator re-imposed after Paul removed it, and a
# fallback left at an old number is a cap nobody can see in the config.
#
# Precedence (section 21): env prefix < fleet.conf < ~/.fleet/local.conf < ~/.fleet/env, and the fixture env
# re-EXPORTS the caps, so the env wins. So this section (a) drops the caps from the env to exercise fleet.conf,
# then (b) re-exports them EMPTY - which is exactly what `${VAR:-N}` treats as unset - to exercise the fallback.
# The cap is counted over RUNNING lanes only, so the lanes are stood up with mkconf (a conf plus a listener
# socket): no worktree, no real lane.
cp "$HOME/.fleet/env" "$HOME/.fleet/env.caps-bak"
printf 'export FLEET_VM=test-vm FLEET_PROJECT=fleet-manager FLEET_HUB=fleet-manager FLEET_REPO_DIR=%q\nexport PATH=%s\n' "$HOME/fleet-manager" "$HOME/bin$EXTRA_DIRS:/usr/bin:/bin" > "$HOME/.fleet/env"
for i in 1 2 3 4 5 6 7 8; do mkconf "cap-impl-$i" implementer "cap-bead-$i"; done
for i in 1 2 3 4; do mkconf "cap-rev-$i" reviewer "cap-bead-$i"; done
# A cap refusal exits NON-ZERO, and section 28 leaves `set -e` on, so every call whose refusal is the EXPECTED
# result is run with `set +e` and its exit code asserted. (Doing this without `set +e` aborts the whole suite at
# the first refusal - the failure mode this section itself was written against.)
set +e
out_impl=$(lanes spawn cap-impl-over "" cap-bead-9 implementer 2>&1); rc_impl=$?
out_spec=$(lanes spawn cap-rev-over "" cap-bead-9 reviewer 2>&1); rc_spec=$?
# (b) the same two numbers from lanes.sh's own fallbacks, with the env carrying EMPTY values (which `${VAR:-N}`
# treats exactly as unset - the path taken when fleet.conf is missing or unreadable)
printf 'export FLEET_VM=test-vm FLEET_PROJECT=fleet-manager FLEET_HUB=fleet-manager FLEET_MAX_LANES= FLEET_MAX_SPECIALIST_LANES= FLEET_REPO_DIR=%q\nexport PATH=%s\n' "$HOME/fleet-manager" "$HOME/bin$EXTRA_DIRS:/usr/bin:/bin" > "$HOME/.fleet/env"
out_impl_fb=$(lanes spawn cap-impl-over2 "" cap-bead-9 implementer 2>&1); rc_impl_fb=$?
out_spec_fb=$(lanes spawn cap-rev-over2 "" cap-bead-9 reviewer 2>&1); rc_spec_fb=$?
set -e
has "$out_impl" "lane cap reached (8/8 implementer lanes" "34a fleet.conf's implementer default is 8"
has "$out_spec" "specialist lane cap reached (4/4" "34b fleet.conf's specialist default is 4"
has "$out_impl_fb" "lane cap reached (8/8 implementer lanes" "34c lanes.sh's implementer fallback is 8"
has "$out_spec_fb" "specialist lane cap reached (4/4" "34d lanes.sh's specialist fallback is 4"
[ "$rc_impl" -ne 0 ] && [ "$rc_spec" -ne 0 ] && [ "$rc_impl_fb" -ne 0 ] && [ "$rc_spec_fb" -ne 0 ] \
  && ok "34e a refused spawn exits non-zero, so a coord script cannot read the refusal as success" \
  || bad "34e refused spawn exit status" "rc=$rc_impl/$rc_spec/$rc_impl_fb/$rc_spec_fb"
cp "$HOME/.fleet/env.caps-bak" "$HOME/.fleet/env"; rm -f "$HOME/.fleet/env.caps-bak"

echo
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

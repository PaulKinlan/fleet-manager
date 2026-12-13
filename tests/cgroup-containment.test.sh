#!/usr/bin/env bash
# tests/cgroup-containment.test.sh — verify systemd cgroup controller delegation,
# unprivileged child cgroup ownership, and detached process cleanup via cgroup.kill (fleet-mj1s).
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PASS=0; FAIL=0

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }

echo "1. unit file and drop-in configuration validation"
unit_file="$HERE/systemd/fleet-sdk-host.service"
dropin_file="$HERE/systemd/fleet-sdk-host.service.d/delegate.conf"

[ -f "$unit_file" ] && ok "1a fleet-sdk-host.service exists" || bad "1a fleet-sdk-host.service missing"
has "$(cat "$unit_file")" "Delegate=cpu memory pids" "1b unit file configures Delegate=cpu memory pids"
has "$(cat "$unit_file")" "DelegateSubgroup=supervisor" "1c unit file configures DelegateSubgroup=supervisor"

[ -f "$dropin_file" ] && ok "1d delegate.conf drop-in exists" || bad "1d delegate.conf drop-in missing"
has "$(cat "$dropin_file")" "[Service]" "1e drop-in has [Service] section"
has "$(cat "$dropin_file")" "Delegate=cpu memory pids" "1f drop-in configures Delegate=cpu memory pids"
has "$(cat "$dropin_file")" "DelegateSubgroup=supervisor" "1g drop-in configures DelegateSubgroup=supervisor"

echo "2. provisioning and lane-mode wiring"
lane_mode_script="$HERE/remote/lane-mode.sh"
provision_script="$HERE/remote/provision.sh"

has "$(cat "$lane_mode_script")" "fleet-sdk-host.service.d/delegate.conf" "2a lane-mode.sh installs delegate.conf drop-in"
has "$(cat "$provision_script")" "fleet-sdk-host.service.d/delegate.conf" "2b provision.sh installs delegate.conf drop-in"

echo "3. cgroup controller delegation and containment semantics"
# Test requires cgroup v2 and sudo capabilities
if [ ! -d "/sys/fs/cgroup" ] || [ "$(stat -fc %T /sys/fs/cgroup 2>/dev/null)" != "cgroup2fs" ]; then
  echo "SKIP: cgroup v2 not available in this environment"
  echo "$PASS passed, $FAIL failed (skipped live cgroup assertions)"
  [ "$FAIL" -eq 0 ] && exit 0 || exit 1
fi

if ! sudo -n true 2>/dev/null; then
  echo "SKIP: passwordless sudo not available for transient systemd unit test"
  echo "$PASS passed, $FAIL failed (skipped live cgroup assertions)"
  [ "$FAIL" -eq 0 ] && exit 0 || exit 1
fi

test_unit="test-cgroup-containment-$$"
cleanup() {
  sudo systemctl stop "$test_unit.service" 2>/dev/null || true
  rm -f "/tmp/$test_unit.out" "/tmp/$test_unit.err"
}
trap cleanup EXIT

# Run transient unit configured identically to fleet-sdk-host with delegation
sudo systemd-run --unit="$test_unit" \
  --property=User="$(id -un)" \
  --property=Delegate="cpu memory pids" \
  --property=DelegateSubgroup=supervisor \
  python3 -c '
import os, sys, time, subprocess

out_file = sys.argv[1]
with open(out_file, "w") as out:
    def log(msg):
        out.write(msg + "\n")
        out.flush()

    cg_self = open("/proc/self/cgroup").read().strip().split("::")[1]
    log(f"SELF_CG={cg_self}")
    assert cg_self.endswith("/supervisor"), f"expected supervisor subgroup, got {cg_self}"

    root_cg = "/sys/fs/cgroup" + os.path.dirname(cg_self)
    log(f"ROOT_CG={root_cg}")

    # Check root cgroup ownership
    st = os.stat(root_cg)
    log(f"ROOT_OWNER_UID={st.st_uid}")
    assert st.st_uid == os.getuid(), f"expected root cg owned by {os.getuid()}, got {st.st_uid}"

    # Unprivileged user creates child cgroup (per-browser containment group)
    child_cg = os.path.join(root_cg, "browser-containment")
    os.makedirs(child_cg, exist_ok=True)
    log(f"CREATED_CHILD_CG={child_cg}")

    child_st = os.stat(child_cg)
    log(f"CHILD_OWNER_UID={child_st.st_uid}")
    assert child_st.st_uid == os.getuid(), f"expected child cg owned by {os.getuid()}, got {child_st.st_uid}"

    # Verify child cgroup.kill ownership
    kill_path = os.path.join(child_cg, "cgroup.kill")
    kill_st = os.stat(kill_path)
    log(f"KILL_OWNER_UID={kill_st.st_uid}")
    assert kill_st.st_uid == os.getuid(), f"expected cgroup.kill owned by {os.getuid()}, got {kill_st.st_uid}"

    # Spawn double-forked detached process (models detached crashpad handler with PPID 1)
    r, w = os.pipe()
    p1 = os.fork()
    if p1 == 0:
        os.setsid()
        p2 = os.fork()
        if p2 == 0:
            os.close(r)
            os.write(w, str(os.getpid()).encode())
            os.close(w)
            time.sleep(300)
            os._exit(0)
        os.close(r); os.close(w)
        os._exit(0)

    os.close(w)
    detached_pid = int(os.read(r, 64).decode())
    os.close(r)
    os.waitpid(p1, 0)
    time.sleep(0.1)

    log(f"DETACHED_PID={detached_pid}")

    # Move detached process into child cgroup
    with open(os.path.join(child_cg, "cgroup.procs"), "w") as f:
        f.write(str(detached_pid) + "\n")

    with open(os.path.join(child_cg, "cgroup.procs"), "r") as f:
        procs = f.read().split()
    log(f"PROCS_BEFORE_KILL={procs}")
    assert str(detached_pid) in procs, f"detached pid not in child cgroup: {procs}"

    # Verify process is running
    os.kill(detached_pid, 0)
    log("DETACHED_RUNNING=1")

    # Terminate the child cgroup via unprivileged cgroup.kill write
    with open(kill_path, "w") as f:
        f.write("1\n")
    log("WROTE_CGROUP_KILL=1")

    # Verify detached process was terminated
    terminated = False
    for _ in range(30):
        time.sleep(0.1)
        try:
            os.kill(detached_pid, 0)
        except OSError:
            terminated = True
            break
    log(f"TERMINATED={1 if terminated else 0}")
    assert terminated, "detached process was not killed by cgroup.kill"

    with open(os.path.join(child_cg, "cgroup.procs"), "r") as f:
        procs_after = f.read().split()
    log(f"PROCS_AFTER_KILL={procs_after}")
    assert len(procs_after) == 0, f"procs remain after kill: {procs_after}"

    # Clean up child cgroup
    os.rmdir(child_cg)
    log("CHILD_RMDIR=1")
' "/tmp/$test_unit.out" >/dev/null 2>&1

# Wait for test to finish writing output
for _ in $(seq 1 40); do
  grep -q "CHILD_RMDIR=1" "/tmp/$test_unit.out" 2>/dev/null && break || sleep 0.2
done

test_out=$(cat "/tmp/$test_unit.out" 2>/dev/null || echo "")
has "$test_out" "SELF_CG=" "3a unit process runs in supervisor subgroup"
has "$test_out" "ROOT_OWNER_UID=$(id -u)" "3b unit root cgroup is owned by service user (delegated)"
has "$test_out" "CHILD_OWNER_UID=$(id -u)" "3c unprivileged user can create child cgroup"
has "$test_out" "KILL_OWNER_UID=$(id -u)" "3d child cgroup.kill is owned by service user"
has "$test_out" "DETACHED_RUNNING=1" "3e double-forked detached process runs inside child cgroup"
has "$test_out" "WROTE_CGROUP_KILL=1" "3f unprivileged write to cgroup.kill succeeded"
has "$test_out" "TERMINATED=1" "3g detached process cleanly terminated by cgroup.kill"
has "$test_out" "PROCS_AFTER_KILL=[]" "3h child cgroup process list is empty after cgroup.kill"
has "$test_out" "CHILD_RMDIR=1" "3i child cgroup cleanly removed"

echo "4. live service upgrade and activation path"
upgrade_unit="test-cgroup-upgrade-$$"
upgrade_dropin_dir="/etc/systemd/system/$upgrade_unit.service.d"
cleanup_upgrade() {
  sudo systemctl stop "$upgrade_unit.service" 2>/dev/null || true
  sudo rm -rf "$upgrade_dropin_dir" 2>/dev/null || true
  sudo systemctl daemon-reload 2>/dev/null || true
}
trap 'cleanup; cleanup_upgrade' EXIT

# 4a: Start an un-delegated unit (identical to unupgraded fleet-sdk-host)
sudo systemd-run --unit="$upgrade_unit" --property=User="$(id -un)" sleep 300 >/dev/null
pid_initial=$(systemctl show -p MainPID --value "$upgrade_unit.service")
cg_initial=$(cat "/proc/$pid_initial/cgroup" | cut -d: -f3)

[ "$cg_initial" = "/system.slice/$upgrade_unit.service" ] && ok "4a un-delegated service runs directly in unit cgroup" || bad "4a un-delegated cgroup mismatch" "$cg_initial"

# 4b: Apply delegate drop-in and daemon-reload
sudo mkdir -p "$upgrade_dropin_dir"
sudo cp "$dropin_file" "$upgrade_dropin_dir/delegate.conf"
sudo systemctl daemon-reload

props_reloaded=$(systemctl show "$upgrade_unit.service" -p Delegate -p DelegateSubgroup)
has "$props_reloaded" "Delegate=yes" "4b daemon-reload updates configured unit Delegate property"
has "$props_reloaded" "DelegateSubgroup=supervisor" "4c daemon-reload updates configured unit DelegateSubgroup property"

cg_after_reload=$(cat "/proc/$pid_initial/cgroup" | cut -d: -f3)
[ "$cg_after_reload" = "/system.slice/$upgrade_unit.service" ] && ok "4d daemon-reload alone does NOT move existing running process" || bad "4d unexpected cgroup change before restart" "$cg_after_reload"

# 4e: Restart the service to activate delegation
sudo systemctl restart "$upgrade_unit.service"
pid_upgraded=$(systemctl show -p MainPID --value "$upgrade_unit.service")
cg_upgraded=$(cat "/proc/$pid_upgraded/cgroup" | cut -d: -f3)

[ "$cg_upgraded" = "/system.slice/$upgrade_unit.service/supervisor" ] && ok "4e restart activates delegation and moves host process into supervisor" || bad "4e upgraded process not in supervisor" "$cg_upgraded"

# 4f: Verify child cgroup creation and cgroup.kill in the upgraded service root
upgraded_root="/sys/fs/cgroup/system.slice/$upgrade_unit.service"
[ "$(stat -c %u "$upgraded_root")" = "$(id -u)" ] && ok "4f upgraded service root cgroup is owned by service user" || bad "4f root cgroup not owned by user" ""

mkdir -p "$upgraded_root/child-box"
[ "$(stat -c %u "$upgraded_root/child-box/cgroup.kill")" = "$(id -u)" ] && ok "4g child cgroup.kill in upgraded service is user-owned" || bad "4g child cgroup.kill not user owned" ""
rmdir "$upgraded_root/child-box"
ok "4h child cgroup in upgraded service cleanly removed"

echo
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]

#!/usr/bin/env bash
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d)
trap 'kill "${LIVE:-}" "${FD:-}" 2>/dev/null || true; rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/tree" "$T/home/fleet/bin"
for field in 'User=@USER@' 'Group=@GROUP@' 'Environment=HOME=@HOME@'; do
  grep -qF "$field" "$HERE/systemd/fleet-disk-hygiene.service" || { echo "FAIL: source unit missing $field"; exit 1; }
done
grep -q 'disk-hygiene-health.sh.*|| exit 1' "$HERE/remote/provision.sh" || { echo 'FAIL: provision does not fail on health check'; exit 1; }
grep -q 'disk-hygiene-health.sh.*|| exit 1' "$HERE/remote/hub-setup.sh" || { echo 'FAIL: hub setup does not fail on health check'; exit 1; }
for hook in hub-tick.sh sync-canonical.sh; do
  grep -q 'disk-hygiene-health.sh' "$HERE/remote/$hook" || { echo "FAIL: $hook has no independent health check"; exit 1; }
done
printf '#!/bin/bash\nexit 0\n' > "$T/home/fleet/bin/fleet-disk-hygiene"
chmod +x "$T/home/fleet/bin/fleet-disk-hygiene"
"$HERE/bin/fleet-path-idle.py" "$T/tree"
( cd "$T/tree"; exec sleep 20 ) & LIVE=$!
sleep 0.1
if "$HERE/bin/fleet-path-idle.py" "$T/tree" >/dev/null 2>&1; then echo 'FAIL: live cwd was not detected'; exit 1; fi
kill "$LIVE"; wait "$LIVE" 2>/dev/null || true
printf 'payload' > "$T/tree/file"
( exec 9<"$T/tree/file"; exec sleep 20 ) & FD=$!
sleep 0.1
if "$HERE/bin/fleet-path-idle.py" "$T/tree" >/dev/null 2>&1; then echo 'FAIL: open fd was not detected'; exit 1; fi
kill "$FD"; wait "$FD" 2>/dev/null || true
"$HERE/bin/fleet-path-idle.py" "$T/tree"
cat > "$T/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  show)
    if [ "${MISSING:-0}" = 1 ]; then exit 0; fi
    case "$2" in
      fleet-disk-hygiene.service)
        case "$3" in
          -p) case "$4" in
            FragmentPath) echo /etc/systemd/system/fleet-disk-hygiene.service ;;
            User) echo exedev ;;
            Group) echo exedev ;;
            Environment) echo "PATH=/bin HOME=${HOME_OVERRIDE:-$HOME}" ;;
          esac ;;
        esac ;;
      fleet-disk-hygiene.timer) echo /etc/systemd/system/fleet-disk-hygiene.timer ;;
    esac ;;
  is-enabled) [ "${DISABLED:-0}" = 0 ] ;;
  is-active) [ "${INACTIVE:-0}" = 0 ] ;;
esac
EOF
chmod +x "$T/bin/systemctl"
# Tests must not assume the current user's name/group.
sed -i "s/echo exedev/echo $(id -un)/" "$T/bin/systemctl"
# Group may differ from user on other hosts; replace only the second occurrence.
sed -i "0,/echo $(id -un)/!s/echo $(id -un)/echo $(id -gn)/" "$T/bin/systemctl"
PATH="$T/bin:$PATH" HOME="$T/home" bash "$HERE/remote/disk-hygiene-health.sh" >/dev/null
echo 'PASS: installed unit has enabled timer and valid user/group/HOME'
if PATH="$T/bin:$PATH" HOME="$T/home" MISSING=1 bash "$HERE/remote/disk-hygiene-health.sh" >/dev/null 2>&1; then echo 'FAIL: missing unit passed'; exit 1; fi
if PATH="$T/bin:$PATH" HOME="$T/home" DISABLED=1 bash "$HERE/remote/disk-hygiene-health.sh" >/dev/null 2>&1; then echo 'FAIL: disabled installed timer passed'; exit 1; fi
if PATH="$T/bin:$PATH" HOME="$T/home" HOME_OVERRIDE=/wrong bash "$HERE/remote/disk-hygiene-health.sh" >/dev/null 2>&1; then echo 'FAIL: broken HOME passed'; exit 1; fi
if PATH="$T/bin:$PATH" HOME="$T/home" INACTIVE=1 bash "$HERE/remote/disk-hygiene-health.sh" >/dev/null 2>&1; then echo 'FAIL: inactive timer passed'; exit 1; fi
echo 'PASS: disabled, inactive and HOME-broken units fail closed; cwd and FD detected'

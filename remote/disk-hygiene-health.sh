#!/usr/bin/env bash
# Independent check: a disabled hygiene timer cannot report its own failure.
set -euo pipefail
unit=fleet-disk-hygiene.service
timer=fleet-disk-hygiene.timer
# A missing unit is a failure too, including the VM that was never provisioned.
if [ -z "$(systemctl show "$unit" -p FragmentPath --value 2>/dev/null)" ] ||
   [ -z "$(systemctl show "$timer" -p FragmentPath --value 2>/dev/null)" ]; then
  echo "disk-hygiene-health: FAIL missing $unit or $timer; disk pressure will not be reclaimed" >&2
  exit 1
fi
if ! systemctl is-enabled -q "$timer" || ! systemctl is-active -q "$timer"; then
  echo "disk-hygiene-health: FAIL $timer present but disabled/inactive; fix before the disk fills, not at 100%" >&2
  exit 1
fi
# Check the effective *installed* unit, not the source template. HOME must be set for set -u,
# and the unit must run as the owning user rather than root (which cannot see the right cache).
user=$(systemctl show "$unit" -p User --value)
group=$(systemctl show "$unit" -p Group --value)
environment=$(systemctl show "$unit" -p Environment --value)
expected_user=$(id -un)
expected_group=$(id -gn)
if [ "$user" != "$expected_user" ] || [ "$group" != "$expected_group" ] ||
   [[ " $environment " != *" HOME=$HOME "* ]]; then
  echo "disk-hygiene-health: FAIL $unit missing User=$expected_user, Group=$expected_group or HOME=$HOME; script uses HOME under set -u" >&2
  exit 1
fi
script="$HOME/fleet/bin/fleet-disk-hygiene"
if [ ! -x "$script" ] || ! bash -n "$script"; then
  echo "disk-hygiene-health: FAIL missing or invalid $script" >&2
  exit 1
fi
printf 'disk-hygiene-health: PASS timer enabled/active, unit user/group/HOME valid, script executable\n'

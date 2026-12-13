#!/usr/bin/env bash
# One-off/idempotent: pin session ids, and let coord/merger/hub lanes take their model from fleet.conf.
LD="$HOME/.fleet/lanes"; VM=$(. "$HOME/.fleet/env"; echo "$FLEET_VM")
for f in "$LD"/*.conf; do [ -f "$f" ] || continue; lane=$(basename "$f" .conf)
  if [ ! -s "$LD/$lane.sid" ]; then h=$(printf '%s' "fleet:$VM:$lane:$(stat -c %Y "$f")" | md5sum); echo "${h:0:8}-${h:8:4}-${h:12:4}-${h:16:4}-${h:20:12}" > "$LD/$lane.sid"; fi
  case $lane in coord|merger) sed -i "s/^MODEL=.*/MODEL=''/" "$f";; esac
done
echo migrated

#!/usr/bin/env bash
# Hermetic system-service environment: no inherited HOME, no real cleanup.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
H=${DISK_HYGIENE_OVERRIDE:-$HERE/bin/fleet-disk-hygiene}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home/.fleet" "$T/tmp" "$T/bin"
# Resolve the caller's uid through the passwd database, but return only this
# throwaway home so an unset-HOME test can never inspect or mutate real HOME.
cat > "$T/bin/getent" <<EOF
#!/usr/bin/env bash
[ "\$1" = passwd ] && [ "\$2" = "$(id -u)" ] || exit 1
printf 'fixture:x:%s:1000::%s:/bin/bash\n' "\$2" '$T/home'
EOF
chmod +x "$T/bin/getent"
# A producer can outlive head -n25; 50,000 lines make the old sort|head
# pipeline emit the reported Broken pipe even though the overall run finishes.
cat > "$T/bin/du" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *' --max-depth=1 '*) awk 'BEGIN {for (i=0;i<50000;i++) print 50000-i "\t/mock/map/entry-" i}' ;;
  *) exec /usr/bin/du "$@" ;;
esac
EOF
chmod +x "$T/bin/du"
if ! env -u HOME PATH="$T/bin:$PATH" FLEET_TMP_DIR="$T/tmp" \
    bash "$H" --dry-run --quiet > "$T/out" 2> "$T/err"; then
  echo 'FAIL: service without HOME could not run' >&2
  tail -5 "$T/err" >&2
  exit 1
fi
[ -f "$T/home/.fleet/disk-hygiene.log" ] || { echo 'FAIL: did not use caller passwd home' >&2; exit 1; }
[ ! -s "$T/err" ] || { echo 'FAIL: unexpected stderr (e.g. sort Broken pipe)' >&2; tail -5 "$T/err" >&2; exit 1; }
[ ! -e "$T/tmp/unexpected" ]
# If passwd identity cannot be resolved, refuse explicitly instead of guessing
# or attempting cleanup in an empty/incorrect home.
cat > "$T/bin/getent" <<'EOF'
#!/usr/bin/env bash
exit 2
EOF
chmod +x "$T/bin/getent"
if env -u HOME PATH="$T/bin:$PATH" FLEET_TMP_DIR="$T/tmp" \
    bash "$H" --dry-run --quiet > "$T/missing.out" 2> "$T/missing.err"; then
  echo 'FAIL: missing passwd home was silently accepted' >&2
  exit 1
fi
grep -q 'cannot resolve HOME' "$T/missing.err"
echo 'disk hygiene systemd environment: unset HOME resolved safely; unresolved HOME refused; 50k-line map has no broken pipe'

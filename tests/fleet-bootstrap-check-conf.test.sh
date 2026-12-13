#!/usr/bin/env bash
# fleet-qe89h: drive bin/fleet's real project-VM writer through a stubbed vmsh.
# Fake HOME only; no VM or canonical checkout is modified.
set -euo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
FLEET_DIR="$HERE"
mkdir -p "$HOME/.fleet" "$HOME/fleet/remote" "$T/scaffold/tools"
cp "$HERE/remote/check-conf-atomic.sh" "$HOME/fleet/remote/check-conf-atomic.sh"
sed -n '/^install_check_conf() {/,/^}/p' "$HERE/bin/fleet" > "$T/function.sh"
grep -q '^install_check_conf()' "$T/function.sh"
# Exact shape of vmsh's remote shell, but local to this disposable HOME.
vmsh() { local vm=$1; shift; bash -c "$1"; }
source "$T/function.sh"
conf="$HOME/.fleet/check.conf"
printf 'operator pre-provision config\n' > "$conf"
printf 'CHECK_CMD="bash tools/full-gate.sh"\nCHECK_FAST_CMD="bash tools/fast-gate.sh"\n' > "$T/scaffold/tools/check.conf"
install_check_conf fixture "$T/scaffold" > "$T/install-1.log"
backup=$(awk '/^rollback backup: / {sub(/^rollback backup: /, ""); print}' "$T/install-1.log")
case "$backup" in "$HOME"/.fleet/check.conf.bak-????????T??????Z.??????) :;; *) echo "missing named rollback: $backup" >&2; exit 1;; esac
[ -f "$backup" ] && [ "$(stat -c %a "$backup")" = 600 ]
printf 'operator pre-provision config\n' | cmp - "$backup"
[ "$(grep -c '^CHECK_FAST_CONTRACT_OWNER=' "$conf")" = 1 ]
grep -qF "CHECK_FAST_CONTRACT_OWNER=\"$HOME/fixture/.git\"" "$conf"
echo '  ok   previous VM config backed up byte-for-byte before provisioning'

old=$(stat -c '%i:%Y:%s' "$conf")
install_check_conf fixture "$T/scaffold" > "$T/repeat.log"
grep -q 'unchanged: no backup or replacement needed' "$T/repeat.log"
[ "$old" = "$(stat -c '%i:%Y:%s' "$conf")" ]
[ "$(find "$HOME/.fleet" -maxdepth 1 -name 'check.conf.bak-*' | wc -l)" -eq 1 ]
[ "$(grep -c '^CHECK_FAST_CONTRACT_OWNER=' "$conf")" = 1 ]
echo '  ok   re-provision is byte-stable, one owner and no extra backup'

cp "$conf" "$T/installed-1.conf"
printf 'CHECK_CMD="bash tools/second.sh"\nCHECK_FAST_CMD="bash tools/fast-gate.sh"\n' > "$T/scaffold/tools/check.conf"
install_check_conf fixture "$T/scaffold" > "$T/install-2.log"
second=$(awk '/^rollback backup: / {sub(/^rollback backup: /, ""); print}' "$T/install-2.log")
[ -f "$second" ] && [ "$second" != "$backup" ] && [ "$(stat -c %a "$second")" = 600 ]
cmp "$T/installed-1.conf" "$second"
[ "$(grep -c '^CHECK_FAST_CONTRACT_OWNER=' "$conf")" = 1 ]
echo '  ok   replacement has a second restrictive rollback, no duplicate owner'

# A fresh VM with no prior config has no rollback yet; never invent a fake one.
rm "$conf"
install_check_conf fixture "$T/scaffold" > "$T/absent.log"
grep -q 'rollback backup: none (no previous config)' "$T/absent.log"
[ -f "$backup" ] && [ -f "$second" ]
echo '  ok   first config installed with explicit absent rollback state'

rm "$conf"; ln -s "$T/scaffold/tools/check.conf" "$conf"
if install_check_conf fixture "$T/scaffold" > "$T/refusal.log" 2>&1; then echo 'symlink target was overwritten' >&2; exit 1; fi
[ -L "$conf" ] && [ -f "$backup" ] && [ -f "$second" ]
grep -q 'symlink or not a regular file' "$T/refusal.log"
echo '  ok   symlink target refused without losing rollback copies'

# A worktree whose policy differs from the canonical bundle cannot silently
# install a stale helper onto a newly created VM.
printf '# stale policy\n' > "$HOME/fleet/remote/check-conf-atomic.sh"
if install_check_conf fixture "$T/scaffold" > "$T/skew.log" 2>&1; then echo 'stale canonical bundle was trusted' >&2; exit 1; fi
[ -L "$conf" ] && grep -q 'different check-conf writer' "$T/skew.log"
echo '  ok   canonical bundle version skew refused before remote write'
# The bundle helper is required; failure is returned rather than silently
# provisioning a VM whose first gate config is absent or stale.
rm "$HOME/fleet/remote/check-conf-atomic.sh"
if install_check_conf fixture "$T/scaffold" > "$T/missing-helper.log" 2>&1; then echo 'missing helper was treated as success' >&2; exit 1; fi
[ -L "$conf" ]
echo '  ok   missing bundle helper fails without touching existing config'

# Fault-inject a partially written backup. The error EXIT trap must preserve
# cp's rc, never expand an out-of-scope local, and remove the incomplete STAGING
# file. Most importantly, no incomplete named rollback may exist on disk.
fh="$T/failure-home"; mkdir -p "$fh/.fleet"
printf 'old before failed install\n' > "$fh/.fleet/check.conf"
printf 'new desired config\n' > "$T/new.conf"
set +e
HOME="$fh" bash -c '
  set -euo pipefail
  source "$1"
  cp() {
    if [[ "$3" == "$HOME/.fleet/.check.conf.bak-"* ]]; then
      printf "PARTIAL\n" > "$3"
      return 42
    fi
    command cp "$@"
  }
  install_global_check_conf "$2"
' sh "$HERE/remote/check-conf-atomic.sh" "$T/new.conf" > "$T/backup-failure.log" 2>&1
rc=$?
set -e
[ "$rc" -eq 42 ] && ! grep -q 'unbound variable' "$T/backup-failure.log"
printf 'old before failed install\n' | cmp - "$fh/.fleet/check.conf"
[ -z "$(find "$fh/.fleet" -maxdepth 1 -name 'check.conf.bak-*' -print -quit)" ]
[ -z "$(find "$fh/.fleet" -maxdepth 1 -name '.check.conf.bak-*' -print -quit)" ]
echo '  ok   partial backup copy cannot publish a rollback or escape cleanup trap'

# A later staging-copy failure must retain the COMPLETE committed backup but
# leave the live config unchanged; cleanup of the second local trap is pinned.
set +e
HOME="$fh" bash -c '
  set -euo pipefail
  source "$1"
  cp() {
    if [[ "$3" == "$HOME/.fleet/.check.conf."* && "$3" != "$HOME/.fleet/.check.conf.bak-"* ]]; then
      printf "PARTIAL\n" > "$3"
      return 43
    fi
    command cp "$@"
  }
  install_global_check_conf "$2"
' sh "$HERE/remote/check-conf-atomic.sh" "$T/new.conf" > "$T/staging-failure.log" 2>&1
rc=$?
set -e
[ "$rc" -eq 43 ] && ! grep -q 'unbound variable' "$T/staging-failure.log"
printf 'old before failed install\n' | cmp - "$fh/.fleet/check.conf"
[ "$(find "$fh/.fleet" -maxdepth 1 -name 'check.conf.bak-*' -type f | wc -l)" -eq 1 ]
committed=$(find "$fh/.fleet" -maxdepth 1 -name 'check.conf.bak-*' -type f -print -quit)
printf 'old before failed install\n' | cmp - "$committed"
[ "$(stat -c %a "$committed")" = 600 ]
[ -z "$(find "$fh/.fleet" -maxdepth 1 -name '.check.conf.*' -print -quit)" ]
echo '  ok   failed config stage preserves complete rollback and old live config'
echo 'fleet bootstrap check conf: passed'

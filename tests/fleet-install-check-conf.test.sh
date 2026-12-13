#!/usr/bin/env bash
# Hermetic hub config installer regression; never edits the real ~/.fleet/check.conf.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export HOME="$T/home"
repo="$HOME/fleet"
append_owner() { printf 'CHECK_FAST_CONTRACT_OWNER=%q\n' "$repo/.git" >> "$repo/tools/check.conf"; }
mkdir -p "$repo/tools" "$repo/remote" "$HOME/.fleet"
git -C "$repo" init -q -b main
printf '#!/bin/sh\necho "fast-gate: PASS (1 suite(s) for 0 changed path(s))"\n' > "$repo/remote/fast-gate.sh"
printf 'CHECK_CMD=%q\nCHECK_FAST_CMD="bash %s/remote/fast-gate.sh"\nCHECK_FAST_PASS_RE=%q\n' 'bash tests/local.test.sh' "$repo" '^fast-gate: PASS' > "$repo/tools/check.conf"
append_owner
printf 'previous config\n' > "$HOME/.fleet/check.conf"
git -C "$repo" add tools/check.conf remote/fast-gate.sh
git -C "$repo" -c user.email=t@t -c user.name=t commit -q -m contract
git -C "$repo" update-ref refs/remotes/origin/main HEAD
installer="$HERE/bin/fleet-install-check-conf"
before=$(sha256sum "$HOME/.fleet/check.conf")
(cd "$repo" && bash "$installer" > "$T/dry.log")
[ "$before" = "$(sha256sum "$HOME/.fleet/check.conf")" ]
grep -q 'dry-run: no machine-global config changed' "$T/dry.log"
(cd "$repo" && bash "$installer" --apply > "$T/apply.log")
cmp "$repo/tools/check.conf" "$HOME/.fleet/check.conf"
cp "$HOME/.fleet/check.conf" "$T/first-installed.conf"
grep -q 'previous config' "$T/apply.log"
grep -q 'installed ~/.fleet/check.conf' "$T/apply.log"
backup=$(awk '/^rollback backup: / {sub(/^rollback backup: /, ""); print}' "$T/apply.log")
case "$backup" in "$HOME"/.fleet/check.conf.bak-????????T??????Z.??????) :;; *) echo "no named rollback backup: $backup" >&2; exit 1;; esac
[ -f "$backup" ] && [ ! -L "$backup" ]
[ "$(stat -c %a "$backup")" = 600 ]
printf 'previous config\n' | cmp - "$backup"
# Repeat is byte-stable and does not update the installed inode/mtime.
old=$(stat -c '%i:%Y:%s' "$HOME/.fleet/check.conf")
(cd "$repo" && bash "$installer" --apply > "$T/repeat.log")
[ "$old" = "$(stat -c '%i:%Y:%s' "$HOME/.fleet/check.conf")" ]
grep -q 'unchanged: no backup or replacement needed' "$T/repeat.log"
[ "$(find "$HOME/.fleet" -name 'check.conf.bak-*' -type f | wc -l)" -eq 1 ]
# A script outside this repo must be rejected, even if it exists and is executable.
printf '#!/bin/sh\nexit 0\n' > "$T/outside.sh"
printf 'CHECK_CMD=%q\nCHECK_FAST_CMD="bash %s"\nCHECK_FAST_PASS_RE=%q\n' 'bash tests/local.test.sh' "$T/outside.sh" '^fast-gate: PASS' > "$repo/tools/check.conf"
append_owner
git -C "$repo" add tools/check.conf
git -C "$repo" -c user.email=t@t -c user.name=t commit -q -m external
git -C "$repo" update-ref refs/remotes/origin/main HEAD
if (cd "$repo" && bash "$installer" --apply > "$T/refusal.log" 2>&1); then echo 'outside runner was installed' >&2; exit 1; fi
grep -q 'path outside the installing repo' "$T/refusal.log"
[ "$old" = "$(stat -c '%i:%Y:%s' "$HOME/.fleet/check.conf")" ]
# The full gate must not point at an absolute external script either.
printf 'CHECK_CMD=%q\nCHECK_FAST_CMD="bash %s/remote/fast-gate.sh"\nCHECK_FAST_PASS_RE=%q\n' "bash $T/outside.sh" "$repo" '^fast-gate: PASS' > "$repo/tools/check.conf"
append_owner
git -C "$repo" add tools/check.conf
git -C "$repo" -c user.email=t@t -c user.name=t commit -q -m external-full
git -C "$repo" update-ref refs/remotes/origin/main HEAD
if (cd "$repo" && bash "$installer" --apply > "$T/full-refusal.log" 2>&1); then echo 'external full runner was installed' >&2; exit 1; fi
grep -q 'CHECK_CMD invokes a shell script path outside' "$T/full-refusal.log"
[ "$old" = "$(stat -c '%i:%Y:%s' "$HOME/.fleet/check.conf")" ]
# A feature worktree has no authority to install machine-global config.
git -C "$repo" worktree add -q -b fleet/fixture "$T/feature" HEAD
if (cd "$T/feature" && bash "$installer" --apply > "$T/worktree-refusal.log" 2>&1); then echo 'feature worktree installed config' >&2; exit 1; fi
grep -q 'canonical ~/fleet on main' "$T/worktree-refusal.log"
# A manifest-only repo has a declared producer contract without any bare PASS line.
printf 'CHECK_CMD=%q\nCHECK_FAST_CMD="bash %s/remote/fast-gate.sh"\nCHECK_FAST_MANIFEST_RE=%q\n' 'bash tests/local.test.sh' "$repo" '^GATE-COVERAGE-MANIFEST .+$' > "$repo/tools/check.conf"
append_owner
git -C "$repo" add tools/check.conf
git -C "$repo" -c user.email=t@t -c user.name=t commit -q -m manifest
git -C "$repo" update-ref refs/remotes/origin/main HEAD
# Pre-existing retention fixtures: keep the latest two, plus *all* under 30 days.
# An operator's manual backup lacks the generated suffix and is never pruned.
for stamp in 20200101T000000Z 20200102T000000Z 20200103T000000Z; do
  printf '%s\n' "$stamp" > "$HOME/.fleet/check.conf.bak-$stamp.aaaaaa"
  touch -d '45 days ago' "$HOME/.fleet/check.conf.bak-$stamp.aaaaaa"
done
recent=$(date -u -d '10 days ago' +%Y%m%dT%H%M%SZ)
echo recent > "$HOME/.fleet/check.conf.bak-$recent.bbbbbb"
touch -d '10 days ago' "$HOME/.fleet/check.conf.bak-$recent.bbbbbb"
echo manual > "$HOME/.fleet/check.conf.bak-20200101T000000Z"
touch -d '45 days ago' "$HOME/.fleet/check.conf.bak-20200101T000000Z"
(cd "$repo" && bash "$installer" --apply > "$T/manifest-install.log")
cmp "$repo/tools/check.conf" "$HOME/.fleet/check.conf"
second=$(awk '/^rollback backup: / {sub(/^rollback backup: /, ""); print}' "$T/manifest-install.log")
[ -f "$second" ] && [ "$second" != "$backup" ]
cmp "$T/first-installed.conf" "$second" # backup is exactly the pre-replace installed config
[ -f "$backup" ] && [ -f "$second" ] # latest two are kept
[ -f "$HOME/.fleet/check.conf.bak-$recent.bbbbbb" ] # recent copy retained even though it is not latest two
[ -f "$HOME/.fleet/check.conf.bak-20200101T000000Z" ] # manual copy never pruned
for stamp in 20200101T000000Z 20200102T000000Z 20200103T000000Z; do
  [ ! -e "$HOME/.fleet/check.conf.bak-$stamp.aaaaaa" ]
done
# A missing target has no new rollback copy; the existing rollback copies survive.
rm "$HOME/.fleet/check.conf"
(cd "$repo" && bash "$installer" --apply > "$T/absent-install.log")
grep -q 'rollback backup: none (no previous config)' "$T/absent-install.log"
[ -f "$backup" ] && [ -f "$second" ]
# A symlink at the target is not a regular config and must not be installed or backed up.
rm "$HOME/.fleet/check.conf"
ln -s "$repo/tools/check.conf" "$HOME/.fleet/check.conf"
if (cd "$repo" && bash "$installer" --apply > "$T/symlink-refusal.log" 2>&1); then echo 'symlink target was installed' >&2; exit 1; fi
grep -q 'symlink or not a regular file' "$T/symlink-refusal.log"
[ -L "$HOME/.fleet/check.conf" ] && [ -f "$backup" ] && [ -f "$second" ]
echo 'fleet install check conf: passed'

#!/usr/bin/env bash
# Shared machine-global check.conf writer for the hub installer and fleet new.
# The existing VM config is the only record of what provisioning is replacing;
# save it before the atomic swap, even on a newly created VM if one exists.
set -euo pipefail

prune_check_conf_backups() {
  local old seen=0
  # Keep EVERY copy younger than 30 days PLUS the latest two regardless of age.
  # Only generated names are eligible; never remove the sole rollback or manual copies.
  while IFS= read -r -d '' old; do
    seen=$((seen + 1))
    [ "$seen" -le 2 ] && continue
    [ -n "$(find "$old" -mmin +43200 -print -quit 2>/dev/null)" ] || continue
    rm -f -- "$old" || echo "warning: could not prune old backup $old" >&2
  done < <(find "$HOME/.fleet" -maxdepth 1 -type f \
    -regextype posix-extended -regex '.*/check\.conf\.bak-[0-9]{8}T[0-9]{6}Z\.[A-Za-z0-9]{6}' -print0 | sort -zr)
}

install_global_check_conf() { # <prepared file>; validates target under lock, leaves source untouched
  local source_file=$1 target="$HOME/.fleet/check.conf" backup backup_tmp tmp
  [ -f "$source_file" ] && [ ! -L "$source_file" ] || { echo 'refusing: missing or symlinked prepared check.conf' >&2; return 2; }
  [ ! -L "$HOME/.fleet" ] || { echo 'refusing: ~/.fleet is a symlink' >&2; return 2; }
  mkdir -p "$HOME/.fleet"
  exec 9>"$HOME/.fleet/check.conf.lock"
  flock -x 9
  [ ! -L "$target" ] && { [ ! -e "$target" ] || [ -f "$target" ]; } || {
    echo 'refusing: ~/.fleet/check.conf is a symlink or not a regular file' >&2; return 2;
  }
  printf '%s\n' '=== target immediately before install ==='
  if [ -f "$target" ]; then cat "$target"; else echo '(absent)'; fi
  if cmp -s "$source_file" "$target"; then
    echo 'unchanged: no backup or replacement needed'
    return 0
  fi
  if [ -f "$target" ]; then
    # A partial copy is NEVER named as a rollback. Publish the verified 0600
    # temp only after fsync, with an atomic same-directory rename. Even SIGKILL
    # mid-copy can leave only a hidden staging file, not a false backup.
    backup_tmp=$(mktemp "$HOME/.fleet/.check.conf.bak-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")
    backup="$HOME/.fleet/check.conf.bak-${backup_tmp##*/.check.conf.bak-}"
    # Capture the actual pathname NOW; an EXIT trap cannot expand a function-
    # local variable after its scope has ended on an error under set -u.
    trap "rm -f -- $(printf '%q' "$backup_tmp")" EXIT
    chmod 600 "$backup_tmp"
    cp -- "$target" "$backup_tmp"
    cmp -s -- "$target" "$backup_tmp" || { echo 'refusing: target changed while backing up' >&2; return 2; }
    sync -f "$backup_tmp"
    [ ! -e "$backup" ] && [ ! -L "$backup" ] || { echo 'refusing: rollback name already exists' >&2; return 2; }
    mv -n -- "$backup_tmp" "$backup"
    [ ! -e "$backup_tmp" ] || { echo 'refusing: rollback name raced' >&2; return 2; }
    sync -f "$HOME/.fleet"
    trap - EXIT
    printf 'rollback backup: %s\n' "$backup"
  else
    echo 'rollback backup: none (no previous config)'
  fi
  tmp=$(mktemp "$HOME/.fleet/.check.conf.XXXXXX")
  trap "rm -f -- $(printf '%q' "$tmp")" EXIT
  chmod 644 "$tmp"
  cp -- "$source_file" "$tmp"
  mv -f -- "$tmp" "$target"
  trap - EXIT
  prune_check_conf_backups
  printf '%s\n' '=== installed ~/.fleet/check.conf ==='
  cat "$target"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  # fleet new pushes the bundle BEFORE this call; the project repo is not cloned
  # yet, so the hub installer cannot run its canonical-main/source checks here.
  [ "$#" -eq 3 ] && [ "$1" = --base64 ] && [[ "$3" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
    || { echo 'usage: check-conf-atomic.sh --base64 <scaffold-conf-b64> <vm>' >&2; exit 2; }
  [ ! -L "$HOME/.fleet" ] || { echo 'refusing: ~/.fleet is a symlink' >&2; exit 2; }
  mkdir -p "$HOME/.fleet"
  prepared=$(mktemp "$HOME/.fleet/.check.conf.prepare.XXXXXX")
  trap 'rm -f -- "$prepared"' EXIT
  chmod 600 "$prepared"
  printf '%s' "$2" | base64 -d > "$prepared" || { echo 'refusing: invalid scaffold config encoding' >&2; exit 2; }
  # A re-run must leave exactly one owner stamp, not append a new line each time.
  awk '!/^CHECK_FAST_CONTRACT_OWNER=/' "$prepared" > "$prepared.clean"
  [ -s "$prepared.clean" ] || { echo 'refusing: empty scaffold gate config' >&2; exit 2; }
  chmod 600 "$prepared.clean"
  mv -f "$prepared.clean" "$prepared"
  printf '\nCHECK_FAST_CONTRACT_OWNER="%s/%s/.git"\n' "$HOME" "$3" >> "$prepared"
  install_global_check_conf "$prepared"
  trap - EXIT
  rm -f -- "$prepared"
fi

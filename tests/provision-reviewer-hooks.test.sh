#!/usr/bin/env bash
# fleet-zbr3a: drive real Git checkouts through provisioned hooks in both supported layouts.
# Everything (repos, bd recorder, HOME) is isolated; no real bead or live worktree is touched.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
mkdir -p "$ROOT/home/fleet/bin" "$ROOT/home/fleet/remote" "$ROOT/bin"
export HOME="$ROOT/home" PATH="$ROOT/bin:$PATH" HOOK_LOG="$ROOT/hook-calls" HOOK_INSTALL_LOG="$ROOT/hook-installs"
export FLEET_BEADS=on
ln -s "$HERE/bin/fleet-hook-role-guard.sh" "$HOME/fleet/bin/fleet-hook-role-guard.sh"
ln -s "$HERE/remote/install-hook-role-guard.py" "$HOME/fleet/remote/install-hook-role-guard.py"
cat > "$ROOT/bin/bd" <<'BD'
#!/usr/bin/env bash
if [ "${1:-}" = hooks ] && [ "${2:-}" = install ]; then
  printf '%s\n' "$PWD" >> "$HOOK_INSTALL_LOG"
  dir=$(git rev-parse --git-path hooks)
  mkdir -p "$dir"
  hook="$dir/post-checkout"
  if [ ! -f "$hook" ]; then
    printf '#!/bin/sh\n' > "$hook"
    chmod +x "$hook"
  fi
  if ! grep -q 'BEGIN BEADS INTEGRATION' "$hook"; then
    printf '# --- BEGIN BEADS INTEGRATION v1.3.0 ---\nbd hooks run post-checkout "$@" || exit $?\n# --- END BEADS INTEGRATION v1.3.0 ---\n' >> "$hook"
  fi
  exit 0
fi
if [ "${1:-}" = hooks ] && [ "${2:-}" = run ]; then
  printf '%s %s\n' "${FLEET_ROLE:-<unset>}" "$3" >> "$HOOK_LOG"
  [ "${FLEET_ROLE:-}" = reviewer ] && exit 2
  exit 0
fi
exit 2
BD
chmod +x "$ROOT/bin/bd"

pass=0 fail=0
ok() { echo "  ok   $1"; pass=$((pass+1)); }
bad() { echo "  FAIL $1"; fail=$((fail+1)); }
hooks_fn=$(sed -n '/^install_git_hooks() {/,/^}/p' "$HERE/remote/provision.sh")
provision() { ( eval "$hooks_fn"; install_git_hooks "$1" ); }

for layout in machine wrapped tracked; do
  repo="$ROOT/$layout"; wt="$ROOT/$layout-worktree"
  export PROJECT_LOG="$ROOT/$layout-project-calls"
  git init -q -b main "$repo"
  git -C "$repo" config user.name Fixture
  git -C "$repo" config user.email fixture@example.test
  mkdir -p "$repo/.beads"
  if [ "$layout" = wrapped ]; then
    mkdir -p "$repo/scripts/git-hooks"
    cat > "$repo/scripts/git-hooks/post-checkout" <<'PROJECT'
#!/bin/sh
printf 'project hook ran\n' >> "$PROJECT_LOG"
PROJECT
    chmod +x "$repo/scripts/git-hooks/post-checkout"
  fi
  if [ "$layout" = tracked ]; then
    mkdir -p "$repo/.beads/hooks"
    git -C "$repo" config core.hooksPath .beads/hooks
    # Model a consuming repo with committed hooks, independent of the hub's ignored state.
    for name in post-checkout post-merge pre-commit pre-push prepare-commit-msg; do
      cat > "$repo/.beads/hooks/$name" <<'HOOK'
#!/bin/sh
# fleet hook role guard (shared shell source)
if [ -r "$HOME/fleet/bin/fleet-hook-role-guard.sh" ]; then
  . "$HOME/fleet/bin/fleet-hook-role-guard.sh"
fi
# --- BEGIN BEADS INTEGRATION v1.3.0 ---
bd hooks run "${0##*/}" "$@" || exit $?
# --- END BEADS INTEGRATION v1.3.0 ---
HOOK
      chmod +x "$repo/.beads/hooks/$name"
    done
  fi
  printf 'seed\n' > "$repo/seed"
  git -C "$repo" add -A
  git -C "$repo" -c core.hooksPath=/dev/null commit -qm seed

  provision "$repo"
  calls=$(grep -Fxc -- "$repo" "$HOOK_INSTALL_LOG" 2>/dev/null || true)
  if [ "$layout" = tracked ]; then
    [ "${calls:-0}" = 0 ] && ok "tracked hooks are never rewritten by bd hooks install" || bad "tracked layout invoked bd hooks install ($calls times)"
  else
    [ "${calls:-0}" = 1 ] && ok "machine hooks are installed by bd" || bad "machine layout missed bd hooks install"
  fi
  before=$(git -C "$repo" rev-parse --git-path hooks)
  case "$before" in /*) hook="$before/post-checkout" ;; *) hook="$repo/$before/post-checkout" ;; esac
  [ -x "$hook" ] && ok "$layout active hook is executable" || bad "$layout active hook is not executable"
  grep -q 'BEGIN BEADS INTEGRATION' "$hook" && ok "$layout Beads block preserved" || bad "$layout Beads block missing"
  header=$(sed -n '2,5p' "$hook")
  if [ "$layout" = machine ]; then machine_header="$header"; fi
  [ "$header" = "$machine_header" ] && ok "$layout uses the same shared guard prelude" || bad "$layout prelude diverged from machine layout"
  : > "$HOOK_LOG"
  FLEET_ROLE=implementer git -C "$repo" worktree add -q -b feature "$wt" main
  : > "$HOOK_LOG"; : > "$PROJECT_LOG"

  # Same worktree and hook in both calls: only FLEET_ROLE changes. A post-checkout
  # failure is a real Git checkout failure, not merely a disagreeing text matcher.
  out=$(FLEET_ROLE=reviewer git -C "$wt" checkout -q -b reviewer-branch 2>&1); rc=$?
  [ "$rc" -eq 0 ] && ok "$layout reviewer checkout completes" || bad "$layout reviewer checkout failed ($rc): $out"
  [ ! -s "$HOOK_LOG" ] && ok "$layout reviewer called no bd write path" || bad "$layout reviewer called bd hooks run"
  if [ "$layout" = wrapped ]; then
    [ ! -s "$PROJECT_LOG" ] && ok "wrapped reviewer also skips project write hook" || bad "wrapped reviewer ran project hook"
  fi
  : > "$HOOK_LOG"
  out=$(FLEET_ROLE=implementer git -C "$wt" checkout -q feature 2>&1); rc=$?
  [ "$rc" -eq 0 ] && ok "$layout writer checkout completes" || bad "$layout writer checkout failed ($rc): $out"
  grep -q '^implementer post-checkout$' "$HOOK_LOG" && ok "$layout writer still runs Beads hook" || bad "$layout writer Beads hook silenced"
  if [ "$layout" = wrapped ]; then
    grep -q '^project hook ran$' "$PROJECT_LOG" && ok "wrapped writer still runs project hook" || bad "wrapped writer project hook silenced"
  fi

  before_bytes=$(sha256sum "$hook" | cut -d' ' -f1)
  provision "$repo"
  after_bytes=$(sha256sum "$hook" | cut -d' ' -f1)
  [ "$before_bytes" = "$after_bytes" ] && ok "$layout repeated provision is byte-idempotent" || bad "$layout repeated provision rewrote hook"
  if [ "$layout" = tracked ]; then
    [ -z "$(git -C "$repo" status --porcelain)" ] && ok "tracked hook stays clean across provision" || bad "tracked hook dirtied by provision"
    for name in post-checkout post-merge pre-commit pre-push prepare-commit-msg; do
      header=$(git -C "$repo" show "HEAD:.beads/hooks/$name" | sed -n '2,5p')
      [ "$header" = "$machine_header" ] && ok "tracked $name shares the generated prelude" || bad "tracked $name diverged from generated prelude"
    done
  fi
done

git init -q -b main "$ROOT/disabled"
mkdir -p "$ROOT/disabled/.beads"
: > "$HOOK_INSTALL_LOG"
FLEET_BEADS=off provision "$ROOT/disabled"
[ ! -s "$HOOK_INSTALL_LOG" ] && ok "disabled VM skips bd hooks install even with existing data" || bad "disabled VM installed Beads hooks"

printf 'provision reviewer hooks: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]

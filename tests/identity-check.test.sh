#!/usr/bin/env bash
# fleet-i8vc: the fail-closed identity check must REFUSE the identities that produce
# unattributed commits, and ACCEPT the lane's own. Both directions are required: a
# check that only accepts is a rubber stamp, and one that only refuses blocks every
# lane. Each case names the thing it would let through if it were wrong.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
CHECK="$HERE/remote/identity-check.sh"
# fleet-tr5a: the expected identity is a PARAMETER of the check, not a guess. Named once here.
EXPECT_EMAIL="${EXPECT_EMAIL:-fleet@exe.dev}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok %02d - %s\n' "$PASS" "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  NOT OK - %s\n' "$1"; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
git init -q -b main "$T/repo"
( cd "$T/repo" && echo a > f && git add . && git -c user.email=t@t -c user.name=t commit -q -m init )
cd "$T/repo"

# refuse <label> <expected-fragment> -- runs with the given env, expects non-zero
expect_refuse() {
  local label=$1; shift
  if env -u GIT_AUTHOR_NAME -u GIT_AUTHOR_EMAIL -u GIT_COMMITTER_NAME -u GIT_COMMITTER_EMAIL \
       "$@" bash "$CHECK" --lane imp-mainfix --email "${EXPECT_EMAIL:-fleet@exe.dev}" >/dev/null 2>&1; then
    bad "$label (it ACCEPTED an identity it must refuse)"
  else ok "$label"; fi
}
expect_accept() {
  local label=$1; shift
  if env "$@" bash "$CHECK" --lane imp-mainfix --email "${EXPECT_EMAIL:-fleet@exe.dev}" >/dev/null 2>&1; then ok "$label"
  else bad "$label (it REFUSED the lane's own identity)"; fi
}

# --- refusals -------------------------------------------------------------
# canonical / shared config: multiple detached worktrees sharing one personal identity
expect_refuse "a canonical personal identity is refused" \
  GIT_AUTHOR_EMAIL=operator@example.invalid GIT_AUTHOR_NAME="Fleet Operator" \
  GIT_COMMITTER_EMAIL=operator@example.invalid GIT_COMMITTER_NAME="Fleet Operator"
# the lane's email but ANOTHER lane's name: work attributed to the wrong actor
expect_refuse "the right email with the wrong lane in the name is refused" \
  GIT_AUTHOR_EMAIL=fleet@exe.dev GIT_AUTHOR_NAME="Fleet (fleet:other-lane)" \
  GIT_COMMITTER_EMAIL=fleet@exe.dev GIT_COMMITTER_NAME="Fleet (fleet:other-lane)"
# author and committer split: the commit does not name one actor
expect_refuse "a split author/committer is refused" \
  GIT_AUTHOR_EMAIL=fleet@exe.dev GIT_AUTHOR_NAME="Fleet (fleet:imp-mainfix)" \
  GIT_COMMITTER_EMAIL=someone@else GIT_COMMITTER_NAME="Someone Else"
# an env override that disagrees with config must be caught: env wins for git
git config user.email fleet@exe.dev; git config user.name "Fleet (fleet:imp-mainfix)"
expect_refuse "an env override that overrides a good config is refused" \
  GIT_AUTHOR_EMAIL=nobody@example.com GIT_AUTHOR_NAME="Nobody"
# and config alone, with no env at all, when config is canonical
git config user.email operator@example.invalid; git config user.name "Fleet Operator"
expect_refuse "config alone with no env is refused when canonical" \
  GIT_AUTHOR_EMAIL= GIT_AUTHOR_NAME=
# --- acceptance -----------------------------------------------------------
expect_accept "the lane's own identity is accepted (env)" \
  GIT_AUTHOR_EMAIL=fleet@exe.dev GIT_AUTHOR_NAME="Fleet (fleet:imp-mainfix)" \
  GIT_COMMITTER_EMAIL=fleet@exe.dev GIT_COMMITTER_NAME="Fleet (fleet:imp-mainfix)"
git config user.email fleet@exe.dev; git config user.name "Fleet (fleet:imp-mainfix)"
expect_accept "the lane's own identity is accepted from config" \
  GIT_AUTHOR_EMAIL= GIT_AUTHOR_NAME= GIT_COMMITTER_EMAIL= GIT_COMMITTER_NAME=

# --- read-only ------------------------------------------------------------
before=$(git config --get user.email)
env GIT_AUTHOR_EMAIL=nobody@example.com GIT_AUTHOR_NAME=Nobody bash "$CHECK" --lane imp-mainfix --email "${EXPECT_EMAIL:-fleet@exe.dev}" >/dev/null 2>&1 || true
after=$(git config --get user.email)
[ "$before" = "$after" ] && ok "a refusal does not rewrite git config (read-only)" \
  || bad "the check rewrote git config: $before -> $after"

echo "1..$((PASS + FAIL))"
echo "# --- summary ---"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]

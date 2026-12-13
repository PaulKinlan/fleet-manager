#!/usr/bin/env bash
# fleet-i8vc: fail-closed, READ-ONLY git identity check.
#
# WHY: an unattributed commit is the same defect class as everything else in the
# provenance work - a record that does not say who made it, or says something the
# artifact cannot support. A worktree that inherits a canonical identity can
# produce commits attributed to the wrong actor (voicebox: 13 detached worktrees
# sharing canonical git config), and the merger had to establish cross-family
# independence by hand because a branch's commits could not be mapped to a lane.
#
# CONTRACT: INSPECT AND REFUSE. Never writes config, never amends history, never
# touches the index. Read-only by construction: every command below is a `git config
# --get` or an environment read.
#
# FAIL-CLOSED: if the effective author or committer cannot be resolved to the
# expected lane identity, exit non-zero. The caller decides what refusing means;
# this returns a verdict and a reason.
#
# USAGE:
#   identity-check <expected-email> [<expected-name-fragment>]
#   identity-check --lane <lane>           # expects fleet's lane convention
# EXIT: 0 = the effective identity IS the expected one; 1 = refused (reason on stderr).

set -uo pipefail

reason=""
refuse() { printf 'identity-check: REFUSED: %s\n' "$1" >&2; exit 1; }

lane=""
# fleet-tr5a: the expected EMAIL is now a REQUIRED, CALLER-SUPPLIED value. It used to be hardcoded to
# fleet@exe.dev while provision.sh set a personal email: two halves that disagreed about the right
# identity, each internally consistent, so provision refused on every host it had just configured.
# The convention lives in ONE place (provision.sh, which sets it) and is passed here, so the halves
# agree by construction. There is deliberately NO DEFAULT: a check that guesses the expected identity
# cannot distinguish "wrong identity" from "the convention moved".
if [ "${1:-}" = "--lane" ]; then
  shift 2>/dev/null || true
  lane=""; expected_email=""; expected_name=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --email)   expected_email="${2:-}"; shift 2 || shift ;;   # fleet-mam7: shift 2 FAILS with one arg left and does NOT advance; the script is set -uo pipefail WITHOUT -e, so $# stays 1 and the loop never terminates. `|| shift` consumes the flag, the loop exits, and the refusal below becomes reachable.
      --email=*) expected_email="${1#*=}"; shift ;;
      --name)    expected_name="${2:-}";  shift 2 || shift ;;   # fleet-mam7: shift 2 FAILS with one arg left and does NOT advance; the script is set -uo pipefail WITHOUT -e, so $# stays 1 and the loop never terminates. `|| shift` consumes the flag, the loop exits, and the refusal below becomes reachable.
      --name=*)  expected_name="${1#*=}"; shift ;;
      *) lane="${lane:-$1}"; shift ;;
    esac
  done
  [ -n "$lane" ] || refuse "no lane given"
  [ -n "$expected_email" ] || refuse "no expected email: pass --email <addr> (identity-check will not guess it)"
  [ -n "$expected_name" ] || expected_name="fleet:${lane}"
elif [ -n "${1:-}" ]; then
  expected_email="$1"
  expected_name="${2:-}"
else
  refuse "usage: identity-check --lane <lane> --email <addr> [--name <name>]"
fi

# The EFFECTIVE identity is what git will actually use, not only what is configured:
# GIT_AUTHOR_* / GIT_COMMITTER_* override config, so a check that reads config alone
# would pass while the commit is written under something else.
eff_name="${GIT_AUTHOR_NAME:-$(git config --get user.name 2>/dev/null || true)}"
eff_email="${GIT_AUTHOR_EMAIL:-$(git config --get user.email 2>/dev/null || true)}"
com_name="${GIT_COMMITTER_NAME:-$(git config --get user.name 2>/dev/null || true)}"
com_email="${GIT_COMMITTER_EMAIL:-$(git config --get user.email 2>/dev/null || true)}"

# An identity that cannot be resolved at all is a refusal, not a warning: git would
# otherwise fall back to a hostname-derived identity nobody can map to a lane.
[ -n "$eff_name" ]  || refuse "no effective author name (git would derive one from the host)"
[ -n "$eff_email" ] || refuse "no effective author email (git would derive one from the host)"

[ "$eff_email" = "$expected_email" ] || refuse "effective author email is '$eff_email', expected '$expected_email' for lane '${lane:-<given>}'"
[ "$com_email" = "$eff_email" ] && [ "$com_name" = "$eff_name" ] || refuse "author and committer differ (author '$eff_name <$eff_email>' vs committer '$com_name <$com_email>'); the commit would not name one actor"

if [ -n "$expected_name" ]; then
  case "$eff_name" in
    *"$expected_name"*) ;;
    *) refuse "effective author name is '$eff_name', which does not name the lane '$expected_name'" ;;
  esac
fi

[ -z "$reason" ] || refuse "$reason"
printf 'identity-check: OK %s <%s>\n' "$eff_name" "$eff_email"

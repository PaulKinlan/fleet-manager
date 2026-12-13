#!/usr/bin/env bash
# muse-fresh.sh — is the HUB's Muse login still alive, and when did we last prove it?
#
# WHY THIS EXISTS. A Muse login has no refresh token, and its device grant cannot be repeated headlessly — so the
# fleet has exactly one login, held on the hub and copied to every VM. That makes "is the login alive?" a
# FLEET-WIDE question, and it has to be answerable WITHOUT Paul noticing: the failure mode at 17 VMs is a 401 on a
# VM, not an error on the hub, and a broker that keeps pushing a dead credential to 17 machines turns one expiry
# into seventeen confusing failures.
#
# WHAT IT DOES: one real, minimal round trip against the login with the CLI itself (`muse exec`, 3-second
# reasoning, a fixed prompt), using a throwaway HOME so the probe cannot touch — or depend on — any machine state.
# The verdict and the timestamp are recorded in ~/.fleet/muse-login.json for operators, the dashboard and any
# later alert to read; the text of a failure is kept VERBATIM (the CLI's messages are specific — "the
# authorization server rejected the refresh token; run the login command again" is a different fact from
# "not logged in: run /login" — and paraphrasing them is how a diagnosis becomes a guess).
#
#   muse-fresh.sh --check          # exit 0 when the login can complete a turn; records the result
#   muse-fresh.sh --record         # print the last record (and its age)
#   muse-fresh.sh --max-age <min>  # with --check: treat a record newer than this as evidence (do not re-probe)
#
# USED BY remote/auth-broker.sh before it pushes: a dead login is NOT pushed to 17 VMs (see the caller).
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)
RECORD="${FLEET_MUSE_LOGIN_RECORD:-$HOME/.fleet/muse-login.json}"
MODE=check; MAX_AGE=0; PROMPT="Reply with exactly: PONG"
while [ $# -gt 0 ]; do
  case "$1" in
    --check) MODE=check; shift;;
    --record) MODE=record; shift;;
    --max-age) MAX_AGE=${2:?--max-age needs minutes}; shift 2;;
    -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0;;
    *) printf 'muse-fresh: unknown argument %s\n' "$1" >&2; exit 2;;
  esac
done

AUTH_SRC=${MUSE_AUTH_PATH:-$HOME/.config/muse/auth.json}
# fleet-gfe31: a digest of the CREDENTIAL DOCUMENT, so a cached blessing can be tied to the document it blessed.
# Without it a fresh ok record blessed whatever auth.json happened to be on disk - measured before the fix: a
# record written for one token returned "login OK; not re-probing" for a DIFFERENT token, never probing it.
doc_sha() { local p="${1:-$AUTH_SRC}"; [ -r "$p" ] && sha256sum "$p" 2>/dev/null | cut -d' ' -f1 || printf ''; }

record() { # record <ok|fail> <detail> [doc_path]
  local doc_path="${3:-$AUTH_SRC}"
  mkdir -p "$(dirname "$RECORD")" 2>/dev/null || true
  jq -nc --arg at "$(date -u +%FT%TZ)" --argjson ok "$1" --arg detail "$2" --arg vm "${FLEET_VM:-$(hostname -s)}" --arg doc "$(doc_sha "$doc_path")" \
    '{at:$at, ok:$ok, detail:$detail, vm:$vm, doc_sha256:$doc, by:"remote/muse-fresh.sh"}' > "$RECORD.tmp" 2>/dev/null \
    && mv -f "$RECORD.tmp" "$RECORD" 2>/dev/null || true
}

if [ "$MODE" = record ]; then
  if [ -r "$RECORD" ]; then
    jq -r '"login " + (if .ok then "OK" else "FAILED" end) + " at " + .at + " (" + ((now - (.at|fromdateiso8601))|tostring|split(".")[0]) + "s ago, vm " + .vm + ")" + (if .ok then "" else ": " + .detail end)' "$RECORD" 2>/dev/null || cat "$RECORD"
  else
    echo "no Muse login probe recorded yet ($RECORD absent)"
  fi
  exit 0
fi

# A recent record is evidence, when the caller says how recent is recent enough: the broker runs every 15 min and
# a real round trip costs a few seconds plus a model call, so re-probing every time is waste — but a STALE record
# is not evidence, which is the whole point of --max-age.
if [ "${MAX_AGE:-0}" -gt 0 ] && [ -r "$RECORD" ]; then
  if jq -e --argjson max "$MAX_AGE" '(.at|fromdateiso8601) > (now - ($max*60))' "$RECORD" >/dev/null 2>&1; then
    # fleet-gfe31: freshness alone is not evidence. The record is evidence about THE DOCUMENT IT BLESSED, so the
    # digest must still match; on any mismatch (a token replaced, a re-login, no digest recorded at all) fall
    # through and probe the credential that is actually on disk.
    _want=$(doc_sha); _have=$(jq -r '.doc_sha256 // empty' "$RECORD" 2>/dev/null)
    if [ -n "$_want" ] && [ -n "$_have" ] && [ "$_want" = "$_have" ]; then
      jq -r 'if .ok then "muse-fresh: login OK as of " + .at + " (within " + ($max|tostring) + " min); not re-probing" else empty end' --argjson max "$MAX_AGE" "$RECORD" 2>/dev/null || true
      jq -e '.ok == true' "$RECORD" >/dev/null 2>&1 && exit 0 || exit 1
    fi
  fi
fi

MUSE_BIN=${FLEET_MUSE_BIN:-muse}
command -v "$MUSE_BIN" >/dev/null 2>&1 || [ -x "$HOME/.local/bin/muse" ] || { printf 'muse-fresh: no muse CLI on this VM\n' >&2; exit 3; }
PROBE_HOME=$(mktemp -d); trap 'rm -rf "$PROBE_HOME"' EXIT
mkdir -p "$PROBE_HOME/.config/muse"
if [ ! -r "$AUTH_SRC" ]; then record false "no credential at $AUTH_SRC"; printf 'muse-fresh: FAIL: no credential at %s\n' "$AUTH_SRC" >&2; exit 1; fi
PROBE_AUTH="$PROBE_HOME/.config/muse/auth.json"
cp "$AUTH_SRC" "$PROBE_AUTH"; chmod 600 "$PROBE_AUTH"

# 3 s of reasoning and a one-line prompt: enough to prove the credential routes a real model call, small enough
# that a fleet-wide check costs a rounding error. `--json` so the failure text can be extracted exactly.
out=$(env -u META_API_KEY HOME="$PROBE_HOME" PATH="$HOME/.local/bin:$PATH" timeout 120 "$MUSE_BIN" exec --json --reasoning-effort minimal --model "${FLEET_MUSE_MODEL:-muse-wonder-full-1.0}" "$PROMPT" 2>&1)
rc=$?
if [ $rc -eq 0 ] && grep -q PONG <<<"$out"; then
  record true "turn OK" "$PROBE_AUTH"
  printf 'muse-fresh: login OK (a real turn completed)\n'
  exit 0
fi
detail=$(grep -iE "not logged in|rejected the refresh token|unauthorized|401|expired|malformed" <<<"$out" | head -1)
[ -n "$detail" ] || detail="$(tail -1 <<<"$out")"
record false "$detail" "$PROBE_AUTH"
printf 'muse-fresh: FAIL: %s\n' "$detail" >&2
printf 'muse-fresh: the login cannot complete a turn. If it is expired or rejected, Paul must log in again ON THE HUB (muse login) — there is no refresh path to recover it here.\n' >&2
exit 1

#!/usr/bin/env bash
# muse-cred.sh — build the Muse credential document the fleet writes to a VM's ~/.config/muse/auth.json.
#
# WHERE THE SUBSCRIPTION LIVES: the HUB's `~/.config/muse/auth.json`, written by `muse login` (a Meta account
# device-code flow). The document is `{"schema_version":1,"providers":{"meta":{...}}}` with
# `mechanism:"oauth"`, `obtained_via:"device_code"`, `user_email`/`user_full_name`,
# `subs_active:true`, `api_base_url:https://api.meta.ai/v1`, an OAuth **session token** `access_token`
# ("dca:…", 286 chars) and a derived `api_key` ("LLM|…"). `META_API_KEY` in the environment overrides both.
#
# WHAT THE FLEET SHARES, AND WHY IT IS THE SESSION TOKEN:
# The first version of this file shared the `api_key`. Four measurements, each in a scratch HOME with a copy of
# the REAL login (so the credential being tested is the real one) and META_API_KEY unset:
#
#   1. a document with an api_key but a DEAD access_token:  "The authorization server rejected the refresh
#      token; run the login command again" -> ERRORS. The api_key alone cannot authenticate anything.
#   2. a document with a LIVE access_token and a BOGUS api_key ("LLM|0000…"): the turn SUCCEEDS and the CLI
#      REWRITES the file with a freshly minted key — so the api_key is a DERIVED cache of the token, not a
#      second credential, and there is nothing of the account's in it that the token does not already carry.
#   3. a document with NO api_key at all: the handshake (initialize -> initialized -> model/list) and a turn
#      both succeed, and the CLI MINTS the key itself.
#   4. `access_token` is REQUIRED by the auth schema: omitting it is "malformed auth file at …: missing field
#      `access_token`" (not "not logged in"). This file used to push a document with no token at all.
#
# So the token is the authority and the key is its cache. Pushing ONLY the key was therefore backwards twice
# over: it sent a value the CLI treats as disposable, and it sent nothing that could re-mint it — while the CLI's
# ONE-SHOT device grant cannot be repeated per VM (a second device login would need Paul in front of a browser).
# The fleet shares the same document the CLI stores, with the api_key REMOVED, so each VM mints its own key from
# the shared login and never presents a stale one.
#
# THE ONE THING TO KNOW BEFORE TURNING THIS ON: a Muse login has NO refresh token, and Paul logs in ONCE (a
# device grant is a flight that cannot be repeated headlessly). Sharing the token is what makes the fleet work at
# all, but it also means fresh-ness is a property of the WHOLE FLEET, not of one machine: if Muse rotates the
# token server-side on use, the VM that speaks next has a valid token and the one that spoke before has a stale
# one, until the hub pushes a fresh copy. `fleet auth-push` / the 15-minute broker is therefore the only thing
# keeping 17 VMs logged in, and the FAILURE MODE to expect at scale is a 401 on a VM whose copy has been left
# behind — NOT a logged-out hub. remote/muse-fresh.sh exists to keep the hub's copy the freshest (see the note
# in that script); if Paul's Mac is where he works day to day, its ~/.config/muse/auth.json is authoritative and
# the hub should be given a copy of that.
#
# usage:
#   muse-cred.sh --print            # the VM-side document (stdout), or a reason on stderr + exit 1
#   muse-cred.sh --check            # exit 0 when the hub holds a usable login, 1 otherwise
#   muse-cred.sh --hub-auth <path>  # read another auth.json (tests use this)
#
# Consumed by remote/auth-broker.sh (hub, every 15 min). Kept separate from it so the derivation is testable
# without a hub and without `fleet sh` — tests/muse.test.sh does exactly that.
set -uo pipefail
HUB_AUTH=${MUSE_AUTH_PATH:-$HOME/.config/muse/auth.json}
CHECK=0
while [ $# -gt 0 ]; do
  case "$1" in
    --print) CHECK=0; shift;;
    --check) CHECK=1; shift;;
    --hub-auth) HUB_AUTH=${2:?--hub-auth needs a path}; shift 2;;
    -h|--help) sed -n '2,42p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0;;
    *) printf 'muse-cred: unknown argument %s\n' "$1" >&2; exit 2;;
  esac
done

fail() { printf 'muse-cred: %s\n' "$*" >&2; exit 1; }

command -v jq >/dev/null 2>&1 || fail "jq is required (and is installed on every fleet VM by provision.sh)"
[ -r "$HUB_AUTH" ] || fail "no Muse login at $HUB_AUTH — log in ON THE HUB: muse login"
jq -e . "$HUB_AUTH" >/dev/null 2>&1 || fail "$HUB_AUTH is not valid JSON"

m=$(jq '.providers.meta // null' "$HUB_AUTH" 2>/dev/null)
[ "$m" != "null" ] || fail "$HUB_AUTH has no providers.meta slot: it is not a Muse login"
token=$(jq -r '.providers.meta.access_token // ""' "$HUB_AUTH")
mechanism=$(jq -r '.providers.meta.mechanism // ""' "$HUB_AUTH")
key=$(jq -r '.providers.meta.api_key // ""' "$HUB_AUTH")
if [ -z "$token" ]; then
  # A key without a token is the shape this file USED to push, so the message says so: an operator who sees a
  # key on disk may reasonably think the login is fine, and it is not (measurement 1 above).
  if [ -n "$key" ]; then
    fail "$HUB_AUTH has an api_key but NO access_token (mechanism '${mechanism:-unknown}'), and the api_key alone cannot authenticate: with a dead token the CLI says 'the authorization server rejected the refresh token; run the login command again'. Re-login ON THE HUB so a session token is stored again: muse login"
  fi
  fail "$HUB_AUTH has no providers.meta.access_token (mechanism '${mechanism:-unknown}'). A Muse login has no refresh token, so this cannot be re-minted here; log in ON THE HUB: muse login"
fi
if [ "$CHECK" = 1 ]; then
  printf 'muse login available on the hub (session token present, %s chars, mechanism %s, api_key %s)\n' "${#token}" "${mechanism:-unknown}" "$([ -n "$key" ] && echo 'present' || echo 'absent — the CLI will mint one)')"
  exit 0
fi

# The document written on the VM: the hub's login, MINUS the api_key (each VM mints its own from the token), with
# the identity and base URL carried verbatim so `muse config status`/diagnostics on a VM can answer "whose
# subscription is this?". `obtained_via` says where it came from rather than claiming this machine's own device
# flow. Fields the CLI may have added (expiry, ...) are carried through when present, so the VM's copy is the same
# SHAPE as the hub's and the CLI's own refresh logic has whatever it needs.
jq --arg via "hub:${HOSTNAME:-hub}" \
  '{schema_version: 1, providers: {meta: (.providers.meta | del(.api_key) | .obtained_via = $via)}}' "$HUB_AUTH"

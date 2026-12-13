#!/usr/bin/env bash
# push-env.sh — apply the hub's shared environment variables to this VM.
#
# Paul, 2026-10-08: "a way to add env variables to the fleet manager that would then get replicated out.
# For example I would like to add an NPM_Token".
#
# The hub is the source of truth: ~/.fleet/env-vars.json is a JSON object of NAME -> value. `fleet env push`
# sends it here, and every `fleet sync` re-sends it, so a VM that is re-created or re-provisioned ends up
# with the same variables. Values are written into ~/.fleet/env (which every lane, watchdog, check, hook
# and helper sources) inside a marked block, so hand-edited lines elsewhere in that file survive.
#
# SECRETS ARE NOT EXPORTED (fleet-eyb3, fleet-za20, fleet-zje4). A name that looks like a credential
# (TOKEN, SECRET, PASSWORD, CREDENTIAL, AUTH, *KEY) goes to ~/.fleet/secrets.env (0600) instead, which nothing
# sources by default: an exported secret is inherited by every test, browser, sub-agent and ad-hoc command a
# lane runs, and one pasted `env` dump is how NPM_TOKEN reached audio-feed's Dolt history. The ~/.fleet/env
# block keeps a `# secret: NAME` marker so listings still show it. Use it with `fleet-secret NAME` (prints
# the value) or `fleet-secret run -- <cmd>` (runs one command with the secrets exported). NPM_TOKEN is also
# written to ~/.npmrc as the registry auth token, so npm works without it in the environment.
#
# A new value only reaches NEW processes: lanes started before the push keep their old environment. The
# script says which lanes are running so the caller can decide whether to restart them. It never prints
# values.
set -uo pipefail
HOME=${HOME:-$(getent passwd "$(id -un)" | cut -d: -f6)}
FLEET_DIR="$HOME/fleet"
ENVF="$HOME/.fleet/env"
REC="$HOME/.fleet/env-vars.json"
BEGIN="# --- fleet env vars (hub-managed; edit with: fleet env set NAME=value) ---"
END="# --- end fleet env vars ---"

# stdin, or --b64 <base64> (the hub's ssh path passes commands as arguments, not stdin)
if [ "${1:-}" = --b64 ]; then json=$(printf '%s' "${2:?--b64 needs a value}" | base64 -d); else json=$(cat); fi
mkdir -p "$HOME/.fleet"
if ! printf '%s' "$json" | jq -e 'type == "object"' >/dev/null 2>&1; then
  echo "push-env: stdin must be a JSON object of NAME -> value" >&2; exit 2
fi

# Validate names before writing anything: a name that is not a shell identifier would be a syntax error in
# ~/.fleet/env, which every lane sources (that would break the whole VM, not just this variable).
bad=$(printf '%s' "$json" | jq -r 'keys[] | select(test("^[A-Za-z_][A-Za-z0-9_]*$") | not)' | head -5)
[ -z "$bad" ] || { echo "push-env: refusing non-identifier names: $bad" >&2; exit 2; }

# Serialize env file writes with an exclusive lock against concurrent provisioning (fleet-hhrd)
exec 9>> "$HOME/.fleet/env.lock"
flock 9

SECF="$HOME/.fleet/secrets.env"
SECRET_RE=${FLEET_SECRET_NAME_RE:-'(TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL|AUTH|KEY$|KEY_|APIKEY)'}
tmp=$(mktemp); [ -f "$ENVF" ] && awk -v b="$BEGIN" -v e="$END" '$0==b{skip=1} skip&&$0==e{skip=0;next} !skip' "$ENVF" > "$tmp" || : > "$tmp"
{
  cat "$tmp"
  printf '%s\n' "$BEGIN"
  printf '%s' "$json" | jq -r --arg re "$SECRET_RE" 'to_entries[] | if (.key | ascii_upcase | test($re)) then "# secret: \(.key) (not exported; use: fleet-secret \(.key))" else "export \(.key)=\(.value|@sh)" end'
  printf '%s\n' "$END"
} > "$ENVF.new"
( umask 077
  { echo "# hub-managed secrets (fleet-eyb3). NOT sourced by lanes; read with fleet-secret. Never cat this file."
    printf '%s' "$json" | jq -r --arg re "$SECRET_RE" 'to_entries[] | select(.key | ascii_upcase | test($re)) | "export \(.key)=\(.value|@sh)"'
  } > "$SECF.new" )
# keep the files readable by the owner only, and keep the durable record (names + values, 0600)
chmod 600 "$ENVF.new" "$ENVF" "$SECF.new" 2>/dev/null
mv "$ENVF.new" "$ENVF"
mv "$SECF.new" "$SECF"
# npm reads its registry token from ~/.npmrc, so NPM_TOKEN never needs to be in a process environment.
NPMRC="$HOME/.npmrc"; NB="# >>> fleet NPM_TOKEN (push-env.sh) >>>"; NE="# <<< fleet NPM_TOKEN <<<"
npm_tok=$(printf '%s' "$json" | jq -r '.NPM_TOKEN // empty')
if [ -n "$npm_tok" ] || { [ -f "$NPMRC" ] && grep -qF "$NB" "$NPMRC"; }; then
  ( umask 077
    { [ -f "$NPMRC" ] && awk -v b="$NB" -v e="$NE" '$0==b{skip=1;next} skip&&$0==e{skip=0;next} !skip' "$NPMRC"
      [ -n "$npm_tok" ] && printf '%s\n//registry.npmjs.org/:_authToken=%s\n%s\n' "$NB" "$npm_tok" "$NE"
    } > "$NPMRC.new" )
  chmod 600 "$NPMRC.new"; mv "$NPMRC.new" "$NPMRC"
fi
printf '%s' "$json" | jq -S . > "$REC.new" && chmod 600 "$REC.new" && mv "$REC.new" "$REC"
exec 9>&-   # release env.lock immediately after atomic file updates
rm -f "$tmp"

names=$(printf '%s' "$json" | jq -r 'keys | join(", ")')
running=$(ls "$HOME/.fleet/lanes" 2>/dev/null | sed -n 's/\.conf$//p' | tr '\n' ' ')
secrets=$(printf '%s' "$json" | jq -r --arg re "$SECRET_RE" '[keys[] | select(ascii_upcase | test($re))] | join(", ")')
echo "push-env: wrote $(printf '%s' "$json" | jq 'length') variable(s) to ~/.fleet/env: ${names:-none} (secrets kept out of the environment: ${secrets:-none})"
echo "push-env: running lanes keep their old environment until restarted: ${running:-none}"

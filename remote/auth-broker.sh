#!/usr/bin/env bash
# auth-broker.sh (hub) — share Paul's subscription OAuth logins with project VMs without letting
# any VM refresh them. OpenAI/Anthropic rotate refresh tokens: if two machines refresh the same
# login, one of them gets logged out. So the hub is the ONLY refresher:
#   1. refresh each shared provider on the hub if it expires within 45 min;
#   2. push ACCESS tokens only (refresh token stripped) into each VM's ~/.pi/agent/auth.json.
# Runs from hub-tick every 15 min, so VMs always hold a token with >=30 min left.
# Providers: FLEET_SHARED_OAUTH in fleet.conf. API-key providers are never pushed (exe.dev BYOK).
set -uo pipefail
source "$HOME/.fleet/env"; source "$HOME/fleet/fleet.conf"; [ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf"
AUTH="$HOME/.pi/agent/auth.json"; [ -f "$AUTH" ] || exit 0
now_ms=$(( $(date +%s) * 1000 )); soon=$(( now_ms + 45*60*1000 ))
# ---- The hub's OWN refresh tokens (2026-10-14) ----
# Every VM's copy carries the placeholder refresh "hub-brokered". The hub's must carry the real one, or nothing can
# refresh the login and it dies at its next expiry. On 2026-10-14 the hub's openai-codex entry was found holding
# "hub-brokered" (a stripped copy had been merged back over the hub) and Codex died two hours later. So:
#   - keep the last REAL credential per provider in ~/.fleet/oauth-lastgood.json (0600, never pushed anywhere);
#   - if the hub's entry has been stomped, put the last good one back (under pi's own auth.json lock) before refreshing.
LASTGOOD="$HOME/.fleet/oauth-lastgood.json"
heal_hub_oauth() {
  local p real stomped
  for p in $FLEET_SHARED_OAUTH ${FLEET_SHARED_OAUTH_FULL:-}; do
    [ "$p" = claude ] && continue
    real=$(jq -c --arg p "$p" '.[$p] | select(.type=="oauth" and (.refresh // "") != "" and .refresh != "hub-brokered")' "$AUTH" 2>/dev/null)
    if [ -n "$real" ]; then
      [ -f "$LASTGOOD" ] || (umask 077; echo '{}' > "$LASTGOOD")
      (umask 077; jq --arg p "$p" --argjson v "$real" '.[$p]=$v' "$LASTGOOD" > "$LASTGOOD.tmp" && mv "$LASTGOOD.tmp" "$LASTGOOD"); chmod 600 "$LASTGOOD"
      continue
    fi
    stomped=$(jq -r --arg p "$p" '.[$p].refresh // ""' "$AUTH" 2>/dev/null)
    [ "$stomped" = hub-brokered ] || continue
    if ! jq -e --arg p "$p" '.[$p].refresh // "" | . != "" and . != "hub-brokered"' "$LASTGOOD" >/dev/null 2>&1; then
      echo "auth-broker: $p on the HUB holds the VMs' placeholder refresh token and there is no saved good one - log in again (dashboard: Secrets & logins -> Renew login)"
      continue
    fi
    # proper-lockfile (pi's AuthStorage) locks auth.json with the directory auth.json.lock; take the same lock.
    if mkdir "$AUTH.lock" 2>/dev/null; then
      (umask 077; jq --arg p "$p" --slurpfile g "$LASTGOOD" '.[$p]=$g[0][$p]' "$AUTH" > "$AUTH.heal" && mv "$AUTH.heal" "$AUTH"); chmod 600 "$AUTH"
      rmdir "$AUTH.lock"
      echo "auth-broker: $p on the hub had lost its refresh token (\"hub-brokered\"); restored the last good one"
    fi
  done
}
heal_hub_oauth

cheap_model() { case $1 in openai-codex) echo openai-codex/gpt-5.6-luna;; *) echo "";; esac; }
for p in $FLEET_SHARED_OAUTH; do
  [ "$p" = claude ] && continue
  jq -e --arg p "$p" '.[$p].type=="oauth"' "$AUTH" >/dev/null || { echo "auth-broker: $p not logged in on hub"; continue; }
  exp=$(jq -r --arg p "$p" '.[$p].expires // 0' "$AUTH")
  [ "$exp" -gt "$soon" ] && continue
  # Built-in providers refresh via `pi auth`; extension providers (antigravity) refresh when used.
  if ! timeout -k 15 60 pi auth print-bearer-token --provider "$p" --min-expiry 45m >/dev/null 2>&1; then
    m=$(cheap_model "$p"); [ -n "$m" ] && (cd /tmp && timeout -k 15 120 pi --no-session -ns -nc -p --model "$m" "Reply OK" >/dev/null 2>&1)
  fi
  exp=$(jq -r --arg p "$p" '.[$p].expires // 0' "$AUTH")
  [ "$exp" -gt "$now_ms" ] || echo "auth-broker: $p could not be refreshed - re-login on the hub (pi, then /login $p)"
done

# Claude subscription (claude CLI login on the hub; used by pi-claude-code-provider on every VM)
CC="$HOME/.claude/.credentials.json"; ccb=""
if [[ " $FLEET_SHARED_OAUTH " == *" claude "* ]] && [ -f "$CC" ]; then
  exp=$(jq -r '.claudeAiOauth.expiresAt // 0' "$CC")
  case "$exp" in ''|*[!0-9-]*) exp=0;; esac
  probe_ok=1
  # If expiresAt is within 1h (or sentinel <=0 meaning expiry unknown), run the refresh probe
  if [ "$exp" -le $(( now_ms + 60*60*1000 )) ]; then
    (cd /tmp && timeout 120 claude -p --model haiku "Reply OK" >/dev/null 2>&1) || { echo "auth-broker: claude refresh call failed"; probe_ok=0; }
    # Re-read expiresAt in case claude CLI refreshed ~/.claude/.credentials.json
    exp=$(jq -r '.claudeAiOauth.expiresAt // 0' "$CC")
    case "$exp" in ''|*[!0-9-]*) exp=0;; esac
  fi
  rt_exp=$(jq -r '.claudeAiOauth.refreshTokenExpiresAt // 0' "$CC")
  case "$rt_exp" in ''|*[!0-9-]*) rt_exp=0;; esac
  has_access=$(jq -r 'if ((.claudeAiOauth.accessToken // "") | length) > 0 then 1 else 0 end' "$CC")

  # Alive if:
  # 1. expiresAt is in the future (> now_ms); OR
  # 2. expiresAt is the 0 sentinel / missing (unknown), probe succeeded, and refreshToken is not expired
  alive=0
  if [ "$has_access" -eq 1 ]; then
    if [ "$exp" -gt "$now_ms" ]; then
      alive=1
    elif [ "$exp" -le 0 ] && [ "$probe_ok" -eq 1 ] && ( [ "$rt_exp" -le 0 ] || [ "$rt_exp" -gt "$now_ms" ] ); then
      alive=1
    fi
  fi

  if [ "$alive" -eq 1 ]; then
    ccb=$(jq -c '.claudeAiOauth.refreshToken="hub-brokered"' "$CC" | base64 -w0)
  else
    echo "auth-broker: claude login expired on hub - run: claude auth login"
  fi
fi

# ---- Muse (Meta) ----------------------------------------------------------------------------------------
# NOT part of FLEET_SHARED_OAUTH, and the difference is the SHAPE of the credential rather than its kind: Muse
# has no refresh token at all (the device grant is a one-shot flight), so what is shared is the SESSION TOKEN
# itself, in the same document the CLI stores, with the derived api_key removed so each VM mints its own.
# The derivation and the four measurements that settled it live in remote/muse-cred.sh.
#
# THE PUSH IS GATED ON A LIVE PROBE (remote/muse-fresh.sh): with one shared login and 17 VMs, pushing a DEAD
# credential to all of them turns one expiry into seventeen confusing 401s, and nothing on a VM can tell the
# difference between "Muse is down" and "my copy is stale". A probe that fails means the login needs Paul, so
# the broker says that ONCE, in its own output, and pushes nothing.
muse_doc=""; mb=""
if [ -n "$FLEET_SHARED_MUSE" ]; then
  if [ -x "$HOME/fleet/remote/muse-cred.sh" ]; then
    # fleet-fzceg: THREE STATES, THREE SENTENCES. This used to be a single `[ -x probe ] && ! probe` test, so a
    # PROBE THAT WAS NOT THERE made the condition false and fell straight through to the push: the one state that
    # must never be permissive - the check being missing - was the permissive one. Measured before the fix: with
    # muse-fresh.sh absent the broker pushed the muse login to the VM (2 pushes, 1 of them the login), and with an
    # executable probe returning failure it pushed only the oauth bundle (1) and said MUSE LOGIN IS DEAD.
    # fleet-gfe31: SINGLE-VALUE CAPTURE. Capture the credential document ONCE.
    # The exact bytes that are probed are the exact bytes that are pushed.
    # No second read from mutable host state.
    if [ ! -x "$HOME/fleet/remote/muse-fresh.sh" ]; then
      echo "auth-broker: MUSE LOGIN CANNOT BE CHECKED - remote/muse-fresh.sh is missing or not executable in this bundle, so the login is NOT pushed to any VM. A check that cannot run is not a pass."
    elif ! muse_doc=$(bash "$HOME/fleet/remote/muse-cred.sh" --print 2>/tmp/.fleet-muse-cred.err); then
      echo "auth-broker: muse credential NOT shared: $(tail -1 /tmp/.fleet-muse-cred.err 2>/dev/null)"
    else
      _muse_snap=$(mktemp /tmp/.fleet-muse-snap.XXXXXX)
      chmod 600 "$_muse_snap"
      printf '%s' "$muse_doc" > "$_muse_snap"
      if ! MUSE_AUTH_PATH="$_muse_snap" bash "$HOME/fleet/remote/muse-fresh.sh" --check --max-age "${FLEET_MUSE_LOGIN_MAX_AGE_MIN:-60}" >/tmp/.fleet-muse-fresh.out 2>&1; then
        muse_doc=""
        echo "auth-broker: MUSE LOGIN IS DEAD - not pushing it to any VM. $(grep -v '^muse-fresh: the login' /tmp/.fleet-muse-fresh.out | tail -1)"
        echo "auth-broker: Paul must re-login ON THE HUB (muse login). Record: ~/.fleet/muse-login.json"
      else
        mb=$(printf '%s' "$muse_doc" | base64 -w0)
      fi
      rm -f "$_muse_snap"
    fi
  else
    echo "auth-broker: FLEET_SHARED_MUSE is on but remote/muse-cred.sh is not in this bundle; muse credential NOT pushed"
  fi
fi

share=$(jq -c --arg ps "$FLEET_SHARED_OAUTH" --arg full "${FLEET_SHARED_OAUTH_FULL:-}" '($ps|split(" ")) as $want | ($full|split(" ")) as $f
  | with_entries(select(.value.type=="oauth") | select(.key as $k | ($want|index($k)) or ($f|index($k))) | if (.key as $k | $f|index($k)) then . else .value.refresh="hub-brokered" end)' "$AUTH")
b=$(printf '%s' "$share" | base64 -w0)
# FLEET_AUTH_VMS: push to just these VMs (fleet sync/new call this BEFORE provisioning, so a new VM's model
# list includes the subscription providers from the start - fleet-2yo)
for vm in ${FLEET_AUTH_VMS:-$("$HOME/fleet/bin/fleet" vms)}; do
  # NEVER push to the hub itself: the bundle has the refresh tokens stripped, and merging it into the hub's own
  # auth.json replaces the one real refresh token with the placeholder (how Codex died on 2026-10-14).
  if [ "$vm" = "${FLEET_HUB:-fleet-manager}" ] || [ "$vm" = "$(hostname -s 2>/dev/null)" ]; then
    echo "auth-broker: not pushing to $vm - it is the hub, the source of these logins"; continue
  fi
  "$HOME/fleet/bin/fleet" sh "$vm" "mkdir -p ~/.pi/agent ~/.fleet; A=~/.pi/agent/auth.json; [ -f \$A ] || echo '{}' > \$A; umask 077; echo $b | base64 -d > /tmp/.fleet-auth.\$\$ && jq -s '.[0] * .[1]' \$A /tmp/.fleet-auth.\$\$ > \$A.tmp && mv \$A.tmp \$A; rm -f /tmp/.fleet-auth.\$\$; chmod 600 \$A; if [ -n '$ccb' ]; then mkdir -p ~/.claude && echo '$ccb' | base64 -d > ~/.claude/.credentials.json && chmod 600 ~/.claude/.credentials.json; fi; W=~/.fleet/model-windows.json; if [ -f ~/fleet/remote/pi-config.sh ] && ! jq -e 'has(\"openai-codex/gpt-6-sol\")' \$W >/dev/null 2>&1; then setsid nohup bash -lc 'bash ~/fleet/remote/pi-config.sh' >/dev/null 2>&1 < /dev/null & fi; echo ok" >/dev/null \
    && echo "auth-broker: pushed [$FLEET_SHARED_OAUTH ${FLEET_SHARED_OAUTH_FULL:-}] to $vm" || echo "auth-broker: push to $vm failed"
  # The Muse login: the SESSION TOKEN (plus identity), never the derived api_key, written 0600 into the CLI's
  # own credential store. Same path the CLI reads, so `muse exec`/`muse serve` on the VM need no env var and no
  # wrapper. The VM mints its own api_key from the token on first use.
  if [ -n "$mb" ]; then
    "$HOME/fleet/bin/fleet" sh "$vm" "mkdir -p ~/.config/muse; umask 077; echo $mb | base64 -d > /tmp/.fleet-muse.\$\$ && mv -f /tmp/.fleet-muse.\$\$ ~/.config/muse/auth.json && chmod 600 ~/.config/muse/auth.json && echo muse-credential-written" >/dev/null \
      && echo "auth-broker: pushed the muse login to $vm" || echo "auth-broker: muse credential push to $vm failed"
  fi
done

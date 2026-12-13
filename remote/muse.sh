#!/usr/bin/env bash
# muse.sh — install and verify the Muse Code CLI (`muse`) on a fleet VM.
#
# WHY THIS FILE EXISTS. Muse is Paul's Meta subscription: the model is `muse-wonder-full-1.0`, and the only way
# to reach it from the fleet is the CLI's session host, `muse serve` (Muse Session Protocol over stdio). A VM
# with the pi extension but no `muse` binary answers every request with "Failed to spawn `muse serve`: ENOENT. Is
# Muse Code installed?" — a model that looks broken rather than uninstalled, which is exactly the ambiguity
# provision.sh exists to remove. So the binary is installed HERE, the way deno and chrome are, and the answer to
# "what does this VM carry?" is recorded on disk instead of being a question about PATH.
#
#   muse.sh install    # idempotent; installs/updates the launcher and the pinned-channel binary, records it
#   muse.sh version    # the version this VM has, from the record (one line, no CLI start-up)
#   muse.sh check      # binary + credential + (--probe) a live MSP handshake; exit 0 only if usable
#   muse.sh record     # print the record as JSON
#
# WHY THE LAUNCHER AND NOT A PINNED BINARY. Everything else the fleet installs is pinned by version AND sha
# (see FLEET_DENO_*), because two VMs provisioned a week apart must not run different toolchains. Muse cannot be
# pinned the same way and pretending otherwise would be worse than saying so: the CLI is distributed through
# Meta's own channel service (https://api.meta.ai/muse-code/channels/muse-stable) and its launcher, which is a
# self-updating shim, verifies the artifact itself (size + sha256 from the release manifest). What the fleet pins
# is the CHANNEL (FLEET_MUSE_CHANNEL) and what it RECORDS is the version it landed, so drift is observable:
# `muse.sh version` here, and the same value in every VM's record. The 1.4.6 binary is ~344 MB — the install is
# a real download, so it is skipped when the version on disk is already the channel's.
#
# AUTH: the download is authenticated (the launcher reads the same credential the CLI uses). A VM that has not
# been given the credential yet cannot install: the hub brokers it (remote/muse-cred.sh, called from
# remote/auth-broker.sh) and provision.sh calls this script AFTER the broker has run. Without it, install warns
# and exits 0 — a missing subscription is a provisioning gap to report, not a reason to fail a whole VM.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)
[ -f "$HERE/fleet.conf" ] && source "$HERE/fleet.conf" || { [ -f "$HOME/fleet/fleet.conf" ] && source "$HOME/fleet/fleet.conf"; }
[ -f "$HOME/.fleet/local.conf" ] && source "$HOME/.fleet/local.conf" || true

CHANNEL=${FLEET_MUSE_CHANNEL:-muse-stable}
DIR=${FLEET_MUSE_DIR:-$HOME/.local/bin}
LAUNCHER="$DIR/muse"
RECORD="$HOME/.fleet/muse-record.json"
LAUNCHER_URL=https://api.meta.ai/muse-launcher.sh
warn() { printf 'muse.sh: %s\n' "$*" >&2; }
say()  { printf '  %s\n' "$*" >&2; }

auth_present() {
  [ -n "${META_API_KEY:-}" ] && return 0
  local a="${MUSE_AUTH_PATH:-$HOME/.config/muse/auth.json}"
  [ -r "$a" ] || return 1
  jq -e '(.providers.meta.api_key // "") != "" or (.providers.meta.access_token // "") != ""' "$a" >/dev/null 2>&1
}

installed_version() {
  local v=""
  [ -r "$RECORD" ] && v=$(jq -r '.version // ""' "$RECORD" 2>/dev/null)
  if [ -z "$v" ] && [ -x "$LAUNCHER" ]; then v=$(MUSE_LOGIN=0 MUSE_NO_AUTO_UPDATE=1 "$LAUNCHER" --version 2>/dev/null | awk '{print $NF; exit}'); fi
  printf '%s' "$v"
}

cmd_install() {
  mkdir -p "$DIR" "$HOME/.fleet" "$HOME/.config/muse" "$HOME/.config/muse/.locks" 2>/dev/null || true
  # The credential FIRST: without it the channel manifest 401s and the failure reads like a broken download.
  if ! auth_present; then
    warn "no Muse credential on this VM: $HOME/.config/muse/auth.json is absent/empty and META_API_KEY is unset."
    warn "The hub brokers it (remote/auth-broker.sh, remote/muse-cred.sh); on the hub run: fleet auth-push"
    warn "install skipped (re-run after the push: bash ~/fleet/remote/muse.sh install)"
    return 0
  fi

  # 1. the launcher. Re-fetched when absent or when it no longer parses — a truncated launcher is worse than
  # none, because the next run would exec it. bash -n is the same gate the launcher applies to itself.
  local need_launcher=1
  if [ -s "$LAUNCHER" ] && bash -n "$LAUNCHER" 2>/dev/null; then need_launcher=0; fi
  if [ "$need_launcher" = 1 ]; then
    local tmp; tmp=$(mktemp "$DIR/.muse-launcher.XXXXXX") || { warn "could not create a temp file in $DIR"; return 1; }
    if curl -fsSL --max-time 60 --proto '=https' --tlsv1.2 -o "$tmp" "$LAUNCHER_URL" && bash -n "$tmp" 2>/dev/null; then
      chmod 0755 "$tmp" && mv -f "$tmp" "$LAUNCHER" && say "launcher installed: $LAUNCHER"
    else
      rm -f "$tmp"; warn "could not fetch a valid launcher from $LAUNCHER_URL"; return 1
    fi
  fi

  # 2. the binary for the pinned channel. MUSE_LAUNCHER_INSTALL=1 means "install, do not exec"; MUSE_LOGIN=0
  # keeps it from opening a device-code flow on a machine with no human — it fails instead, which is the point.
  local before after; before=$(cat "$DIR/.muse-version" 2>/dev/null || echo "")
  if ! MUSE_CHANNEL="$CHANNEL" MUSE_LAUNCHER_INSTALL=1 MUSE_LOGIN=0 timeout 600 bash "$LAUNCHER" </dev/null >/dev/null 2>&1; then
    # A launcher exit is not proof the binary is absent (it may have been installed and then failed an update);
    # so report what is on disk, not what the exit code implies.
    if [ -x "$DIR/muse-bin-$(cat "$DIR/.muse-version" 2>/dev/null || echo none)" ]; then
      warn "launcher reported a failure but $DIR/muse-bin-$(cat "$DIR/.muse-version") is present; continuing"
    else
      warn "muse install failed for channel $CHANNEL (network, credential rejected, or the channel is unavailable)"
      return 1
    fi
  fi
  after=$(cat "$DIR/.muse-version" 2>/dev/null || echo "")
  [ -n "$after" ] || { warn "installed, but $DIR/.muse-version is empty: cannot record a version"; return 1; }

  # 3. record it where every fleet tool can read one file (provision.sh, the watchdog's tooling report, a lane
  # answering "what do we carry"). The sha256 of the exact binary is included because the launcher's own
  # integrity check is its business, not ours: this is what THIS VM has now.
  local bin="$DIR/muse-bin-$after" sha=""
  [ -f "$bin" ] && sha=$(sha256sum "$bin" 2>/dev/null | cut -d' ' -f1)
  jq -nc --arg v "$after" --arg ch "$CHANNEL" --arg sha "$sha" --arg bin "$bin" --arg at "$(date -u +%FT%TZ)" \
    '{version:$v, channel:$ch, sha256:$sha, binary:$bin, at:$at, by:"remote/muse.sh"}' > "$RECORD.tmp" && mv -f "$RECORD.tmp" "$RECORD"
  if [ "$before" != "$after" ]; then say "muse ${before:-none} -> $after (channel $CHANNEL)"; else say "muse $after (channel $CHANNEL) up to date"; fi
}

cmd_version() { local v; v=$(installed_version); [ -n "$v" ] && printf '%s\n' "$v" || { warn "no muse version recorded on this VM"; exit 1; }; }
cmd_record()  { if [ -r "$RECORD" ]; then cat "$RECORD"; else cmd_install >/dev/null 2>&1; if [ -r "$RECORD" ]; then cat "$RECORD"; else printf '{"version":"%s"}\n' "$(installed_version)"; fi; fi; }

cmd_check() {
  local probe=0 rc=0
  [ "${1:-}" = --probe ] && probe=1
  if ! command -v muse >/dev/null 2>&1 && [ ! -x "$LAUNCHER" ]; then warn "FAIL: no muse on PATH and no $LAUNCHER"; return 1; fi
  [ -x "$LAUNCHER" ] || warn "note: $LAUNCHER is not executable; relying on PATH"
  local v; v=$(installed_version); [ -n "$v" ] || { warn "FAIL: version undetermined"; rc=1; }
  if auth_present; then say "credential: present"; else warn "FAIL: no credential ($HOME/.config/muse/auth.json empty, META_API_KEY unset)"; rc=1; fi
  [ "$rc" = 0 ] && say "muse: ${v:-?} (channel $CHANNEL)"
  if [ "$probe" = 1 ]; then
    # The entry point is a SHELL WRAPPER over remote/muse-msp.mjs (it became one when the hub's gate turned out to
    # run `bash -n` over bin/* regardless of shebang, fleet-4t9c), so it is executed as a program: no interpreter
    # is guessed here, and the wrapper resolves node itself for a service PATH without nvm.
    if [ -x "$HERE/bin/fleet-muse-msp" ]; then
      if out=$(FLEET_MUSE_BIN="${LAUNCHER}" timeout 120 "$HERE/bin/fleet-muse-msp" check 2>&1); then say "probe: $out"
      else warn "FAIL: live MSP probe failed: $out"; rc=1; fi
    else warn "probe skipped: $HERE/bin/fleet-muse-msp not found or not executable"; fi
  fi
  return $rc
}

case "${1:-}" in
  install) shift; cmd_install "$@";;
  version) cmd_version;;
  record)  cmd_record;;
  check)   shift; cmd_check "$@";;
  *|help|-h|--help) sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0;;
esac

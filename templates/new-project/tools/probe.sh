#!/usr/bin/env bash
# tools/probe.sh — the PROJECT-OWNED PROBE. It answers, in JSON, only what this artefact can say about itself.
#
# Why this file exists rather than the monitor reading the service directly: the probe is the ONE place that
# knows how to reach this project's observability surface and which facts this artefact kind can have at all,
# so a monitor never has to guess a URL, a port or a config key, and never has to invent a vocabulary. The
# monitor owns what a fact MEANS (findings, beads, fixes); this owns what a fact IS. The two are deliberately
# separate owners (`fleet-rs5x` published the contract, `fleet-1yjt` consumes it).
#
# It REFUSES TO PRETEND, in both directions:
#   * an artefact with no HTTP surface (a library, or a non-web service) has no route and cannot have one
#     (`fleet-bopq`), so the probe reports `state: not_configured` and exits 0. That is the neutral state a
#     monitor renders as "NO PROBE CONFIGURED" - not a pass, and not a failure of the build;
#   * a probe that cannot answer says WHICH way it could not, because these are different incidents and a
#     monitor must not have to guess between them: `unreachable` (exit 69 - nothing answered at all),
#     `no-health-document` (exit 1 - something answered, but not with a health document, which for a kind that
#     MUST serve one is a failure), `not_configured` (exit 0 - this kind can never have a route), `starved`
#     (exit 75 - a deploy still in flight) and `rejected` (exit 1 - the collector did not accept the report).
#
# Usage:
#   bash tools/probe.sh                     # the /health body, VERBATIM - this project's one shaped payload
#   bash tools/probe.sh --json              # the same thing, said explicitly, for a consumer that prefers a flag
#   bash tools/probe.sh --report-check      # POST one synthetic report; the outcome is the collector's counters
#   bash tools/probe.sh --require-commit S  # what is serving RIGHT NOW - one fetch, no waiting
#   bash tools/probe.sh --wait-for-commit S # poll until S is serving (starvation is reported as such)
#   bash tools/probe.sh --list              # what it would do, and the configuration it would use
#
# Configuration (all optional; the defaults are what a scaffolded project needs):
#   OBS_PROBE_URL      the full probe URL, if it is not <base>/health
#   OBS_BASE_URL       the origin, e.g. https://my-service.example.com (falls back to PORT on 127.0.0.1)
#   OBS_REPORT_SINK    the sink the SERVICE was given; the probe reads the same variable so the path cannot
#                      drift from what the deployment configured (default path: /__reports)
#   OBS_PROBE_TIMEOUT  seconds for one HTTP request (default 10)
#   OBS_PROBE_CEILING_SECONDS / OBS_PROBE_INTERVAL_SECONDS   the wait ceiling (default 120s) and poll gap (2s)
#
# Exit codes, and they are the contract with the monitor:
#   0  a fact was produced: the probe document, `ok`, or `not_configured`
#   1  the fact is WRONG for this deployment: a report was rejected, or a different revision is serving
#   69 the probe could not be reached at all (the service is down, not slow)
#   75 STARVATION, not failure: --wait-for-commit reached its ceiling with the wanted revision not yet visible.
#      A slow deploy must never be reported as a bad build (fleet-c050).
#   78 not configured for the question asked: no HTTP surface for this kind, a sink on another origin we
#      cannot verify, or jq/curl missing. A configuration state, never a silent pass.
#   Anything but 0 is "unknown", and never a pass.
set -uo pipefail

HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
CONFIG="$ROOT/src/obs/config.ts"

EX_OK=0
EX_WRONG=1
EX_UNREACHABLE=69
EX_STARVED=75
EX_CONFIG=78

usage_fail() {
  printf 'probe: %s\n' "$*" >&2
  exit "$EX_CONFIG"
}

for bin in curl jq; do
  command -v "$bin" >/dev/null 2>&1 || usage_fail "$bin is not on PATH, so the probe cannot run"
done

[ -f "$CONFIG" ] || usage_fail "cannot find $CONFIG - run this from a scaffolded project"
kind=$(sed -n 's/^export const ARTEFACT_KIND: string = "\(.*\)";$/\1/p' "$CONFIG")
[ -n "$kind" ] || usage_fail "could not read ARTEFACT_KIND from $CONFIG"
# The scaffold's own placeholder, assembled from escapes: written literally it would be SUBSTITUTED at scaffold
# time (so this check could never fire) and it would refuse the whole tree, because a template file may not
# contain a doubled brace at all. Both reasons, one line.
PLACEHOLDER=$'\x7b\x7b'KIND$'\x7d\x7d'
case "$kind" in
  *"$PLACEHOLDER"*) usage_fail "this tree still carries the scaffold's KIND placeholder (run 'fleet scaffold --kind ...')" ;;
esac

TIMEOUT=${OBS_PROBE_TIMEOUT:-10}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# The one document. `/health` is canonical and `/__health` is the alias, both at the ROOT (Paul's directive):
# a monitor should not have to know which one this deployment answers, so the probe prefers the canonical one.
probe_url() {
  if [ -n "${OBS_PROBE_URL:-}" ]; then printf '%s' "$OBS_PROBE_URL"; return; fi
  local port=${PORT:-8000}
  local base="${OBS_BASE_URL:-http://127.0.0.1:$port}"
  printf '%s/health' "${base%/}"
}

has_http_surface() { [ "$kind" = "web-service" ]; }

# Two revisions are the same when one is a prefix of the other: a deployment commonly reports an abbreviated
# id while a pipeline holds the full sha, and a check that demanded exact equality would fail a deploy that
# landed correctly - a false alarm about the build, which is the family this file exists to stay out of.
same_revision() {
  local want=$1 have=$2
  [ -n "$want" ] && [ -n "$have" ] || return 1
  case "$have" in "$want"*) return 0 ;; esac
  case "$want" in "$have"*) return 0 ;; esac
  return 1
}

# A revision short enough to prefix-match anything is a configuration mistake, not a check.
require_revision() {
  [ "${#1}" -ge 7 ] || usage_fail "'$1' is too short to identify a revision (need at least 7 characters)"
}

not_configured() {
  jq -nc --arg kind "$kind" \
    '{state:"not_configured",kind:$kind,reason:"no-http-surface"}'
}

# 0 = the document came back; 2 = nothing answered at all; 3 = something answered, but not with the document.
# The distinction is the point: `not_configured` (a kind that can never have a route, exit 0), a web service
# whose route is broken or missing (a real failure, exit 1) and an unreachable deployment (exit 69) must never
# read the same to a monitor (coord, fleet-rs5x).
HEALTH_STATUS=""
HEALTH_WHY="http-status"   # what made the body unusable, for the document's reason token
fetch_health() {
  local sink_file=$1
  local code
  code=$(curl -sS --max-time "$TIMEOUT" -o "$sink_file" -w '%{http_code}' "$(probe_url)" 2>/dev/null)
  local crc=$?
  HEALTH_STATUS=${code:-000}
  [ "$crc" -eq 0 ] || { HEALTH_STATUS=000; return 2; }
  HEALTH_WHY="http-status"
  [ "$HEALTH_STATUS" = "200" ] || return 3
  # A 200 IS NOT A HEALTH DOCUMENT (fleet-cvc3). A single-page-app catch-all, a proxy's error page and a
  # gateway that rewrites its body ALL answer 200, and the probe used to accept any 200, hand the body straight
  # to jq and then fall through the caller with an EMPTY document and exit 0 - a green light for a service that
  # is not serving this contract at all. It is the failure family this whole tool exists to prevent: a check
  # that cannot print its negative. The shape is validated HERE, where the distinction is still available, and
  # the failure becomes the state the contract already names (no-health-document, exit 1) rather than both an
  # empty document and a pass. `status` and `kind` are the two fields every health document in this template
  # carries; requiring them is what separates a health document from any other JSON an SPA might return.
  if ! jq -e 'type == "object" and (.status | type) == "string" and (.kind | type) == "string"' "$sink_file" >/dev/null 2>&1; then
    HEALTH_WHY="not-a-health-document"
    return 3
  fi
  return 0
}


# The sink path, read from the SAME variable the service reads, so a deployment that moved the sink cannot
# leave a monitor probing a path nothing answers. Default matches the collector's own default.
sink_url() {
  if [ -n "${OBS_REPORT_SINK:-}" ]; then printf '%s' "$OBS_REPORT_SINK"; else printf '/__reports'; fi
}
origin_of() { printf '%s' "$1" | sed -n 's#^\([a-zA-Z][a-zA-Z0-9+.-]*://[^/]*\).*#\1#p'; }
path_of() {
  case "$1" in
    # A bare path is the whole answer: OBS_REPORT_SINK is commonly "/__reports" with no origin at all, and
    # treating that as "no path" posted to the origin and got a 404 the probe then blamed on the collector.
    /*) printf '%s' "${1%%\?*}" ;;
    *) printf '%s' "$1" | sed -n 's#^[a-zA-Z][a-zA-Z0-9+.-]*://[^/]*\(/.*\)$#\1#p' ;;
  esac
}

# The one report body the collector is guaranteed to accept (it requires `violated-directive` or
# `document-uri`). `document-uri` names the probe, so a human looking at the admin view can tell this report
# apart from a real violation - the probe leaves exactly one, on purpose: it IS the evidence the path works.
probe_body() {
  jq -nc '{"csp-report":{"document-uri":"https://probe.fleet.invalid/observability-probe",
                         "violated-directive":"script-src",
                         "effective-directive":"script-src",
                         "blocked-uri":"https://probe.fleet.invalid/probe.js",
                         "line-number":1 } }'
}


# -----------------------------------------------------------------------------------------------------------
# THE ADAPTER. `/health` is a document of FACTS; this turns it into a list of CHECKS with a verdict each, and
# the verdict vocabulary and the failure semantics are owned HERE so a contract change is one edit in one
# place. Rules this file will not bend, and the reason each exists:
#   * a check whose input is missing is `unknown`, never `ok` - the whole point of the shape is that a
#     consumer can refuse to overstate what was actually read (obs-loop's rule, adopted);
#   * `not_configured` is a first-class state, because a legitimate deployment can configure a check away (no
#     age bound is set) and "we did not ask" must not read as "we asked and it was fine";
#   * a check nobody ran is `skipped`, and it stays visible in the output, so nothing can imply it passed.
#   * `state: degraded` is derived from the checks, never asserted separately: one list of reasons.
# -----------------------------------------------------------------------------------------------------------
CHECKS_JQ='
def check($id; $title; $state; $observed; $reason):
  {id:$id, title:$title, state:$state, observed:$observed}
  + (if ($reason | length) > 0 then {reason:$reason} else {} end);
. as $h
| ($h.version.commit // "") as $commit
| ($h.version.commitSource // "unknown") as $src
      | ($h.version.commitKey // "unknown") as $ckey
| ($h.version.ageMs // 0) as $age
| ($h.gaps // {}) as $gaps
| ($h.readiness // {ready:true, checks:[]}) as $ready
| ([ $gaps | to_entries[] | select(.value > 0) ]) as $openGaps
| [
    check("health.answers"; "the health document answered"; "ok"; {status:$h.status, kind:$h.kind}; ""),
    check("health.status"; "the service reports itself healthy";
          (if $h.status == "ok" then "ok" else "fail" end);
          {status:$h.status, reasons:($h.reasons // [])};
          (($h.reasons // []) | join(", "))),
    check("version.commit"; "a revision is named, and the document says where it came from";
          (if ($commit | length) > 0 and $src != "unknown" then "ok" else "fail" end);
          {commit:$commit, commitSource:$src, commitKey:$ckey};
          (if ($commit | length) == 0 then "version:no-commit"
           elif $src == "unknown" then "version:unknown-source" else "" end)),
    check("version.fresh"; "the served revision is inside the configured age bound";
          (if (($h.version.boundMs // 0) <= 0) then "not_configured"
           elif $age <= ($h.version.boundMs // 0) then "ok" else "fail" end);
          {ageMs:$age, boundMs:($h.version.boundMs // 0)};
          (if (($h.version.boundMs // 0) <= 0) then "no-age-bound-configured"
           elif $age > ($h.version.boundMs // 0) then "version:stale" else "" end)),
    check("store.bounded"; "the store kept everything it was configured to keep";
          (if ($openGaps | length) == 0 then "ok" else "fail" end);
          {gaps:$gaps, events:($h.store.events // 0)};
          (($openGaps | map(.key) | join(", ")))),
    check("readiness"; "the dependency checks the app declares pass";
          (if ($ready.ready) then "ok" else "fail" end);
          {ready:$ready.ready, checks:($ready.checks // [])};
          (($ready.checks // []) | map(select(.ok | not) | .name) | join(", ")))
  ]';

# Build the whole document. $report is "skipped" unless the live check was asked for and ran.
build_document() {
  local body=$1 report=$2 state extra
  # A check the caller did not run is `skipped` and STAYS IN THE DOCUMENT. Its absence would read as "nothing to
  # report here"; a visible `skipped` says "this was not verified" - the same rule obs-loop applied when it
  # refused to imply a commit was verified.
  extra=$(jq -nc --argjson report "$report" '
    if $report == null then
      [{id:"reporting.path", title:"a report reaches the collector and is accepted", state:"skipped",
        observed:{}, reason:"not-run: pass --report-check to evaluate it"}]
    else [ $report ] end')
  jq -nc --argjson h "$body" --argjson extra "$extra" --arg kind "$kind" \
     --arg adapter "tools/probe.sh" --arg schema 1 --arg url "$(probe_url)" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    ($h | '"$CHECKS_JQ"') as $base
    | ($base + $extra) as $all
    | ($all | map(select(.state == "fail"))) as $failed
    | {
        probe:{schema:($schema|tonumber), adapter:$adapter, kind:$kind, url:$url, at:$at},
        state:(if ($failed | length) > 0 then "degraded" else "ok" end),
        checks:$all,
        reasons:($failed | map(.id + ": " + .reason))
      }'
}

not_configured_document() {
  jq -nc --arg kind "$kind" --arg adapter "tools/probe.sh" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    {probe:{schema:1, adapter:$adapter, kind:$kind, url:null, at:$at},
     state:"not_configured",
     checks:[],
     reasons:["kind:" + $kind + " has no HTTP surface, so there is nothing to probe"],
     note:"this is a legitimate state for a library or a non-web service, not a pass and not a failure"}'
}

# The transport failures are DOCUMENTS in the same top-level shape as a good run, for the same reason every
# other state is: a consumer parses one thing and reads `state`. `no-health-document` (something answered
# without a health document) and `unreachable` (nothing answered at all) stay DISTINCT, and neither is
# `not_configured`, which is a fact about the KIND rather than a failure (coord, fleet-rs5x).
transport_document() { # $1 = 2 (unreachable) or 3 (answered without a document; HEALTH_WHY names what was wrong)
  case "$1" in
    2)
      jq -nc --arg adapter "tools/probe.sh" --arg kind "$kind" --arg url "$(probe_url)" \
        '{probe:{schema:1,adapter:$adapter,kind:$kind,url:$url,at:null},state:"unreachable",checks:[],
          reasons:["probe:unreachable"],note:"the probe could not be reached at all - the service is down, not slow"}'
      exit "$EX_UNREACHABLE"
      ;;
    3)
      jq -nc --arg adapter "tools/probe.sh" --arg kind "$kind" --arg url "$(probe_url)" --arg status "$HEALTH_STATUS" --arg why "${HEALTH_WHY:-http-status}" \
        '{probe:{schema:1,adapter:$adapter,kind:$kind,url:$url,at:null},state:"no-health-document",checks:[],
          reasons:[("probe:" + $why)],httpStatus:($status|tonumber?),
          note:"something answered, but not with a health document - for a kind that must serve one that is a failure, not an absence"}'
      exit "$EX_WRONG"
      ;;
  esac
}

mode=${1:-}
case "$mode" in
  --list)
    printf 'kind:       %s\n' "$kind"
    printf 'http:       %s\n' "$(has_http_surface && printf 'yes - %s' "$(probe_url)" || printf 'no (state: not_configured)')"
    printf 'sink:       %s\n' "$(has_http_surface && sink_url || printf 'n/a')"
    printf 'document:   %s\n' "$(has_http_surface && printf '%s' 'the configured-checks document (no args, or --json to say so)' || printf 'not_configured (no HTTP surface for this kind)')"
    printf 'raw:        %s\n' "$(has_http_surface && printf '%s' '--raw prints the /health body verbatim' || printf 'n/a')"
    printf 'timeout:    %ss\n' "$TIMEOUT"
    printf 'wait:       ceiling %ss, poll every %ss\n' \
      "${OBS_PROBE_CEILING_SECONDS:-120}" "${OBS_PROBE_INTERVAL_SECONDS:-2}"
    exit "$EX_OK"
    ;;
  # ---- THE PROBE DOCUMENT: the /health body, verbatim ------------------------------------------------
  # No wrapper, no renamed fields, no per-check verdicts: the document is the ONE shaped payload this project
  # owns, and what a monitor calls a finding is the monitor's concept (coord, 2026-10-13, written on
  # fleet-rs5x and fleet-1yjt). Anything this file added on top of the body would be a second vocabulary.
  #
  # `--json` is an alias for this same mode, and it is here because a consumer asked for an explicit flag
  # rather than a bare invocation: a flag says "machine-readable" in the command line, so the day anyone wants
  # a human summary by default the contract does not move under the consumer (obs-loop, 2026-10-13).
  "" | --json)
    if ! has_http_surface; then
      # A kind with no HTTP surface gets the SAME document shape with no checks: not a pass and not a failure,
      # expressed by kind so a monitor never guesses from a missing file (coord, fleet-rs5x).
      not_configured_document
      exit "$EX_OK"
    fi
    fetch_health "$TMP/body" || transport_document $?
    body=$(cat "$TMP/body")
    doc=$(build_document "$body" null)
    printf '%s\n' "$doc"
    case "$(printf '%s' "$doc" | jq -r .state)" in
      degraded) exit "$EX_WRONG" ;;
      *) exit "$EX_OK" ;;
    esac
    ;;
  # ---- --raw: the /health body verbatim, for a human debugging a verdict ------------------------------
  # The document is the contract; this is the evidence behind it. Deliberately a separate mode rather than a
  # field inside the document, so a consumer can never mistake the raw body for the shaped one.
  --raw)
    if ! has_http_surface; then not_configured; exit "$EX_OK"; fi
    fetch_health "$TMP/raw" || transport_document $?
    cat "$TMP/raw"
    printf '\n'
    exit "$EX_OK"
    ;;
  # ---- what is serving right now ----------------------------------------------------------------------
  --require-commit)
    want=${2:-}
    [ -n "$want" ] || usage_fail "--require-commit needs a revision"
    require_revision "$want"
    if ! has_http_surface; then not_configured; exit "$EX_CONFIG"; fi
    fetch_health "$TMP/req" || transport_document $?
    body=$(cat "$TMP/req")
    serving=$(printf '%s' "$body" | jq -r '.version.commit // ""')
    source=$(printf '%s' "$body" | jq -r '.version.commitSource // "unknown"')
      ckey=$(printf '%s' "$body" | jq -r '.version.commitKey // "unknown"')
    age=$(printf '%s' "$body" | jq -r '.version.ageMs // 0')
    if same_revision "$want" "$serving"; then
      jq -nc --arg want "$want" --arg commit "$serving" --arg src "$source" --argjson age "$age" \
        '{state:"ok",want:$want,serving:{commit:$commit,commitSource:$src, commitKey:$ckey,ageMs:$age } }'
      exit "$EX_OK"
    fi
    # The SPACE before the final brace is LOAD-BEARING. `fleet scaffold` refuses any template file that
    # places two opening or two closing braces adjacently (it reads them as an unsubstituted placeholder
    # and deletes the whole tree), so a jq program here may never end with two closing braces touching.
    # Closing the missing outer brace for fleet-bxi4 re-created exactly that, and the scaffold rejected
    # the tree - measured. Do not tidy this space away.
    jq -nc --arg want "$want" --arg commit "$serving" --arg src "$source" --argjson age "$age" \
      '{state:"different-revision",want:$want,serving:{commit:$commit,commitSource:$src, commitKey:$ckey,ageMs:$age} }'
    exit "$EX_WRONG"
    ;;
  # ---- poll until the wanted revision is serving -------------------------------------------------------
  --wait-for-commit)
    want=${2:-}
    [ -n "$want" ] || usage_fail "--wait-for-commit needs a revision"
    require_revision "$want"
    if ! has_http_surface; then not_configured; exit "$EX_CONFIG"; fi
    ceiling=${OBS_PROBE_CEILING_SECONDS:-120}
    interval=${OBS_PROBE_INTERVAL_SECONDS:-2}
    started=$(date +%s)
    deadline=$((started + ceiling))
    polls=0
    serving=""
    source=""
    while :; do
      polls=$((polls + 1))
      if fetch_health "$TMP/wait"; then
        body=$(cat "$TMP/wait")
        serving=$(printf '%s' "$body" | jq -r '.version.commit // ""')
        source=$(printf '%s' "$body" | jq -r '.version.commitSource // "unknown"')
      ckey=$(printf '%s' "$body" | jq -r '.version.commitKey // "unknown"')
        if same_revision "$want" "$serving"; then
          jq -nc --arg want "$want" --arg commit "$serving" --arg src "$source" \
            --argjson polls "$polls" --argjson waited "$(( $(date +%s) - started ))" \
            '{state:"ok",want:$want,serving:{commit:$commit,commitSource:$src, commitKey:$ckey},polls:$polls,waitedSeconds:$waited}'
          exit "$EX_OK"
        fi
      else
        # Nothing answered: the revision is UNKNOWN, and the contract's name for that is the token "unknown"
        # rather than an empty string, so a consumer keying on commitSource reads the same value here as it
        # does from /health.
        serving=""
        source="unknown"
      fi
      if [ "$(date +%s)" -ge "$deadline" ]; then
        # STARVATION. Note what WAS serving: during a rollout the previous revision answering is the normal
        # state of the world, not a wrong artefact, and a monitor must be able to tell the two apart.
        jq -nc --arg want "$want" --arg commit "$serving" --arg src "$source" \
          --argjson polls "$polls" --argjson waited "$(( $(date +%s) - started ))" \
          --argjson ceiling "$ceiling" \
          '{state:"starved",want:$want,serving:{commit:$commit,commitSource:$src, commitKey:$ckey},polls:$polls,waitedSeconds:$waited,ceilingSeconds:$ceiling,reason:"the wanted revision did not become visible within the ceiling - this is a fact about the wait, not about the build"}'
        exit "$EX_STARVED"
      fi
      sleep "$interval"
    done
    ;;
  # ---- the live reporting path ------------------------------------------------------------------------
  --report-check)
    if ! has_http_surface; then not_configured; exit "$EX_CONFIG"; fi
    sink=$(sink_url)
    sink_origin=$(origin_of "$sink")
    probe_origin=$(origin_of "$(probe_url)")
    # A sink on another origin is a real configuration, and this probe cannot verify it: posting there and
    # reading OUR counters would compare two different collectors and call the result evidence.
    if [ -n "$sink_origin" ] && [ -n "$probe_origin" ] && [ "$sink_origin" != "$probe_origin" ]; then
      jq -nc --arg sink "$sink" \
        '{state:"foreign-sink",sink:$sink,reason:"the configured sink is not served by this deployment, so its counters cannot witness a report"}'
      exit "$EX_CONFIG"
    fi
    if [ -n "$sink_origin" ]; then target="$sink"; else target="${probe_origin:-$(origin_of "$(probe_url)")}$(path_of "$sink")"; fi
    [ -n "$target" ] || usage_fail "cannot derive the sink URL from '$sink'"
    fetch_health "$TMP/before" || transport_document $?
    before=$(cat "$TMP/before")
    # The live check, as a CHECK in the same document rather than a second shape: accept and reject both
    # answer 204, so the verdict is the collector's own counters.
    b_acc=$(printf '%s' "$before" | jq -r '.reports.accepted // 0')
    b_gaps=$(printf '%s' "$before" | jq -r '[.gaps // {} | to_entries[].value] | add // 0')
    post=$(curl -sS -o /dev/null -w '%{http_code}' --max-time "$TIMEOUT" -X POST \
      -H 'content-type: application/csp-report' --data "$(probe_body)" "$target" 2>/dev/null)
    fetch_health "$TMP/after" || {
      # The sink answered but the health document did not: a different fact from an unreachable deployment, and
      # a failure rather than an absence of information.
      jq -nc --argjson post "${post:-0}" --arg status "$HEALTH_STATUS" \
        '{state:"no-health-document",reason:"the sink answered but the health document did not",postStatus:$post,httpStatus:($status|tonumber?)}'
      exit "$EX_WRONG"
    }
    after=$(cat "$TMP/after")
    a_acc=$(printf '%s' "$after" | jq -r '.reports.accepted // 0')
    a_gaps=$(printf '%s' "$after" | jq -r '[.gaps // {} | to_entries[].value] | add // 0')
    tokens=$(printf '%s' "$after" | jq -c '[.gaps // {} | to_entries[] | select(.value > 0) | .key]')
    if [ "$a_acc" -gt "$b_acc" ] && [ "$a_gaps" -le "$b_gaps" ]; then
      report=$(jq -nc --arg sink "$target" --argjson post "${post:-0}" \
        --argjson b "$b_acc" --argjson a "$a_acc" --argjson bg "$b_gaps" --argjson ag "$a_gaps" \
        --argjson tokens "$tokens" '
        {id:"reporting.path", title:"a report reaches the collector and is accepted", state:"ok",
         observed:{sink:$sink, postStatus:$post, accepted:{before:$b,after:$a},
                   gaps:{before:$bg,after:$ag}, gapTokens:$tokens,
                   source:"the collector counters, not the status code" } }')
      doc=$(build_document "$after" "$report")
      printf '%s\n' "$doc"
      case "$(printf '%s' "$doc" | jq -r .state)" in
        degraded) exit "$EX_WRONG" ;;
        *) exit "$EX_OK" ;;
      esac
    fi
    # Not accepted: the evidence is the counters rather than the status code, because accept AND reject both
    # answer 204.
    report=$(jq -nc --arg sink "$target" --argjson post "${post:-0}" \
      --argjson b "$b_acc" --argjson a "$a_acc" --argjson bg "$b_gaps" --argjson ag "$a_gaps" \
      --argjson tokens "$tokens" '
      {id:"reporting.path", title:"a report reaches the collector and is accepted", state:"fail",
       observed:{sink:$sink, postStatus:$post, accepted:{before:$b,after:$a},
                 gaps:{before:$bg,after:$ag}, gapTokens:$tokens,
                 source:"the collector counters, not the status code"},
       reason:"the report was not accepted - read the counters, not the status"}')
    doc=$(build_document "$after" "$report")
    printf '%s\n' "$doc"
    exit "$EX_WRONG"
    ;;
  -h|--help)
    sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'
    exit "$EX_OK"
    ;;
  *)
    usage_fail "unknown argument '$mode' (try --help)"
    ;;
esac

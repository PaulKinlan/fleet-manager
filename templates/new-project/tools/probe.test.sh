#!/usr/bin/env bash
# tools/probe.test.sh — the probe's own suite.
#
# Why this file exists: the probe is the ONE place that turns this project's `/health` document into the
# configured-checks document a monitor consumes, and the failure it must never have is the quiet one - a check
# that reported "ok" when its input was missing, or a state that VANISHED so a consumer read nothing as "fine".
# A producer with that failure mode certifies nothing while looking healthy, so the assertions here are on STATES
# AND EXIT CODES together, and on the cases where the answer is "we could not tell".
#
# Self-contained and independent (docs/speed.md P1/P3): no browser, no real service, no machine state. A
# throwaway stub answers `/health` from a JSON file the cases rewrite, so every state in the vocabulary is
# reachable without a network and without another test's help.
#
#   bash tools/probe.test.sh
#
# Exit: 0 when every assertion held, 1 when any did not.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
PROBE="$HERE/probe.sh"

PASS=0; FAIL=0; FAILED=()
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); FAILED+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()   { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt() { grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }
eq() { [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected '$2', got '$3'"; }

WORK=$(mktemp -d); trap 'rm -rf "$WORK"; [ -n "${STUB_PID:-}" ] && kill "$STUB_PID" 2>/dev/null' EXIT

# ---- which KIND is this tree? the probe's answer depends on it -------------------------------------------
# Only `web-service` has an HTTP surface (docs/observability.md): a non-web service has the trace/store/health
# LIBRARY but no route, and a library is opt-in. For those, the probe's designed answer is `not_configured` - a
# fact about the kind, exit 0 - so the web-service assertions below would fail for a tool that is behaving
# perfectly correctly. That would make THIS suite the thing that turns a library project's gate red, and the fix is
# not to weaken the assertions but to assert what is true for the kind we are actually in. A tree that was never
# scaffolded (the KIND placeholder is still in place) is a third case, and worth naming separately because the
# remedy is different: substitute the kind, do not file a bug.
KIND=$(sed -n 's/^export const ARTEFACT_KIND: string = "\(.*\)";$/\1/p' "$ROOT/src/obs/config.ts" 2>/dev/null | head -1)
http_kind=no
[ "$KIND" = "web-service" ] && http_kind=yes
case "$KIND" in
  web-service|non-web-service|library) ;;
  *) unsubstituted=yes ;;
esac

if [ "$http_kind" = no ]; then
  # TWO DIFFERENT SITUATIONS, TWO DIFFERENT REMEDIES - and the probe tool already tells them apart, so the suite
  # asserts the tool's own contract instead of inventing one.
  if [ -n "${unsubstituted:-}" ]; then
    # Not scaffolded: probe.sh refuses in words and exits 78. That is the right behaviour (a probe that guessed a
    # kind would report facts about a deployment that does not exist yet), so the assertion is on that refusal.
    echo "tools/probe.test.sh: ARTEFACT_KIND is the UNSUBSTITUTED placeholder \"$KIND\" - this tree is a template,"
    echo "  not a deployment. remedy: bash bin/fleet scaffold <name> --kind web-service --dir <dir>"
    echo "  -> asserting that the probe REFUSES, loudly and by name."
    echo "  -> the web-service checks are NOT APPLICABLE here and were NOT run: a green summary below is not"
    echo "     evidence that the probe works against a served /health."
    OUT=$(cd "$ROOT" && bash "$PROBE" 2>&1); RC=$?
    eq "an unscaffolded tree is a configuration error, not a health answer" "78" "$RC"
    has "$OUT" "KIND placeholder" "refusing by name rather than guessing a kind"
    OUT=$(cd "$ROOT" && bash "$PROBE" --report-check 2>&1); RC=$?
    eq "--report-check refuses the same way" "78" "$RC"
    printf '\n%s passed, %s failed (web-service assertions not applicable: not scaffolded)\n' "$PASS" "$FAIL"
    [ "$FAIL" -gt 0 ] && exit 1
    exit 0
  fi
  # A real kind with no HTTP surface (non-web-service, library): not_configured is the WHOLE truth for it, so the
  # suite asserts that document rather than the served-route behaviour it can never have.
  echo "tools/probe.test.sh: kind is \"$KIND\" - no HTTP surface by design (docs/observability.md)."
  echo "  -> asserting the NOT_CONFIGURED contract, which is the truth for this kind."
  echo "  -> the web-service checks are NOT APPLICABLE here and were NOT run."
  OUT=$(cd "$ROOT" && bash "$PROBE" 2>&1); RC=$?
  eq "a tree with no HTTP surface exits 0"      "0" "$RC"
  eq "and says not_configured"                  "not_configured" "$(jq -r .state <<<"$OUT")"
  eq "with NO checks - there is no route to check" "0" "$(jq '.checks|length' <<<"$OUT")"
  has "$(jq -c .reasons <<<"$OUT")" "no HTTP surface" "naming the kind as the reason"
  eq "it is NOT the broken-route state"         "false" "$(jq -r '.state=="no-health-document"' <<<"$OUT")"
  OUT=$(cd "$ROOT" && bash "$PROBE" --report-check 2>&1); RC=$?
  eq "asking it for an HTTP fact is a configuration error" "78" "$RC"
  printf '\n%s passed, %s failed (web-service assertions not applicable: kind %s has no HTTP surface)\n' "$PASS" "$FAIL" "$KIND"
  [ "$FAIL" -gt 0 ] && exit 1
  exit 0
fi

# ---- the stub surface -------------------------------------------------------------------------------------
# Serves /health from $WORK/state.json (a case sets the state of the world by writing a file) and counts what
# arrives at its sink: a body with a `csp-report` is ACCEPTED, anything else is a REJECTION that also answers
# 204 - the collector's real behaviour, and the reason the probe reads counters rather than status codes. It
# owns its sink path and 404s elsewhere, like the real collector, or "a moved sink path" would test nothing.
cat > "$WORK/stub.ts" <<'STUB'
const dir = Deno.args[0];
const port = Number(Deno.args[1]);
const state = () => JSON.parse(Deno.readTextFileSync(`${dir}/state.json`));
let accepted = 0; const gaps: Record<string, number> = {};
Deno.serve({ port, onListen: () => {} }, async (req) => {
  const url = new URL(req.url);
  if (url.pathname.endsWith("/health")) {
    const base = state();
    if (base.broken) return new Response("no health here", { status: 404 });
    // fleet-cvc3: the two shapes that answer 200 with no health document - an SPA catch-all (HTML) and a
    // gateway that is JSON but not THIS contract. Both used to be a false green.
    if (base.html) return new Response("<html><body>the app is fine, honest</body></html>", { status: 200, headers: { "content-type": "text/html" } });
    if (base.notHealth) return Response.json({ hello: "world" });
    return Response.json({
      ...base,
      reports: { accepted, rejected: Object.values(gaps).reduce((a, b) => a + b, 0), byPayloadType: {} },
      gaps,
    });
  }
  if (req.method === "POST" && url.pathname === "/__reports") {
    const body = await req.text();
    if (body.includes("csp-report")) accepted += 1;
    else gaps["report:unrecognised-shape"] = (gaps["report:unrecognised-shape"] ?? 0) + 1;
    return new Response(null, { status: 204 });
  }
  return new Response("not found", { status: 404 });
});
STUB

PORT=$(( (RANDOM % 2000) + 35000 ))
deno run --allow-read --allow-net --allow-env "$WORK/stub.ts" "$WORK" "$PORT" > "$WORK/stub.log" 2>&1 &
STUB_PID=$!
export OBS_BASE_URL="http://127.0.0.1:$PORT"

healthy() { # commit source ageMs boundMs
  cat > "$WORK/state.json" <<JSON
{"status":"ok","kind":"web-service","reasons":[],
 "version":{"name":"probe","version":"0.0.0","commit":"$1","commitSource":"$2","ageMs":$3,"boundMs":$4},
 "store":{"events":1,"bytes":10,"maxEvents":500},
 "reports":{"accepted":0,"rejected":0,"byPayloadType":{} },"gaps":{} ,
 "readiness":{"ready":true,"checks":[]} }
JSON
}
degraded_body() { # commit source ageMs boundMs reasons-json
  healthy "$1" "$2" "$3" "$4"
  jq -c --argjson reasons "$5" '.status="degraded" | .reasons=$reasons' "$WORK/state.json" > "$WORK/t" && mv "$WORK/t" "$WORK/state.json"
}
healthy b0a7c1d2e3f405162738495a6b7c8d9e0f1a2b3c env 1000 0
ready=0
for _ in $(seq 1 40); do curl -fsS -o /dev/null "$OBS_BASE_URL/health" 2>/dev/null && { ready=1; break; }; sleep 0.25; done
[ "$ready" = 1 ] || { echo "stub did not start on port $PORT:" >&2; cat "$WORK/stub.log" >&2; exit 1; }

run() { OUT=$(cd "$ROOT" && bash "$PROBE" "$@" 2>&1); RC=$?; }

# ---- the document, and the vocabulary a consumer keys on ------------------------------------------------
run
eq "a healthy service exits 0"            "0" "$RC"
eq "the document says ok"                 "ok" "$(jq -r .state <<<"$OUT")"
eq "it names the adapter and schema"      "tools/probe.sh 1" "$(jq -r '.probe.adapter + " " + (.probe.schema|tostring)' <<<"$OUT")"
eq "it names the kind"                    "web-service" "$(jq -r .probe.kind <<<"$OUT")"
eq "no check failed"                      "0" "$(jq '[.checks[]|select(.state=="fail")]|length' <<<"$OUT")"
eq "no reasons"                           "0" "$(jq '.reasons|length' <<<"$OUT")"
eq "the fixed check ids are all present"  "health.answers health.status version.commit version.fresh store.bounded readiness reporting.path" "$(jq -r '[.checks[].id]|join(" ")' <<<"$OUT")"
eq "every check carries a title"          "0" "$(jq '[.checks[]|select((.title//"")=="")]|length' <<<"$OUT")"
eq "and an observed object"               "0" "$(jq '[.checks[]|select(.observed==null)]|length' <<<"$OUT")"

# ---- NO INFORMATION IS LOST: the intent behind the retired shape assertion, as a property of the DOCUMENT ---
# An earlier revision asserted that the probe's top-level keys EQUALED the service's own, which asserted the shape
# that was rejected and would have stopped anyone reinstating the document. The intent is worth keeping and is
# asserted here as coverage instead: every top-level fact in the service's own body is represented by a NAMED
# check, and --raw returns that body untouched - so a wrapper cannot be added that quietly drops a fact. This is
# deliberately NOT an equality between two live reads: the counters move between invocations (accepted/events grow
# as the probe posts), so comparing them across two runs would be a race. Only the STABLE facts are compared.
raw=$(cd "$ROOT" && bash "$PROBE" --raw 2>&1)
eq "the body carries no probe wrapper"   "" "$(jq -r '.probe // ""' <<<"$raw")"
eq "the body is still the service's own"  "ok" "$(jq -r .status <<<"$raw")"
for pair in status:health.answers kind:health.answers reasons:health.status version:version.commit \
            store:store.bounded gaps:store.bounded readiness:readiness reports:reporting.path; do
  key=${pair%%:*}; id=${pair##*:}
  if jq -e ".$key" >/dev/null 2>&1 <<<"$raw"; then
    has "$(jq -r '[.checks[].id]|join(" ")' <<<"$OUT")" "$id" "the body's $key is represented by the $id check"
  else
    bad "the body's $key is represented by the $id check" "the stub body had no .$key to map"
  fi
done
eq "a stable fact agrees across the document and the body" \
  "$(jq -r .version.commit <<<"$raw")" \
  "$(jq -r '.checks[]|select(.id=="version.commit")|.observed.commit' <<<"$OUT")"
eq "and reporting.path REPRESENTS the unread reports counter as skipped, not as ok" \
  "skipped" "$(jq -r '.checks[]|select(.id=="reporting.path")|.state' <<<"$OUT")"

# ---- an unevaluated check is VISIBLE, never absent ------------------------------------------------------
eq "reporting.path is present and skipped by default" "skipped" "$(jq -r '.checks[]|select(.id=="reporting.path")|.state' <<<"$OUT")"
eq "-- and skipped is not counted as ok"  "0" "$(jq '[.checks[]|select(.state=="ok" and .id=="reporting.path")]|length' <<<"$OUT")"
has "$(jq -r '.checks[]|select(.id=="reporting.path")|.reason' <<<"$OUT")" "not-run" "with the reason it was not run"

# ---- not_configured is a state, and it is NOT a pass ----------------------------------------------------
eq "no age bound is not_configured" "not_configured" "$(jq -r '.checks[]|select(.id=="version.fresh")|.state' <<<"$OUT")"
eq "and it does not fail the document" "ok" "$(jq -r .state <<<"$OUT")"
eq "not_configured is never counted as ok" "0" "$(jq '[.checks[]|select(.state=="ok" and .id=="version.fresh")]|length' <<<"$OUT")"

# ---- a deployment that cannot name its revision is a finding, not an empty field ------------------------
degraded_body "" unknown 1000 0 '["version:no-commit"]'
run
eq "a degraded service exits 1"           "1" "$RC"
eq "as a degraded document"               "degraded" "$(jq -r .state <<<"$OUT")"
has "$(jq -r '[.checks[]|select(.state=="fail")|.id]|join(" ")' <<<"$OUT")" "version.commit" "naming the check that failed"
has "$(jq -r '[.checks[]|select(.state=="fail")|.id]|join(" ")' <<<"$OUT")" "health.status" "and the status check that carries the reason too"
has "$(jq -c .reasons <<<"$OUT")" "version:no-commit" "with the reason a monitor keys on"
eq "the commit is empty, never invented"  "" "$(jq -r '.checks[]|select(.id=="version.commit")|.observed.commit' <<<"$OUT")"
eq "and the source says unknown"          "unknown" "$(jq -r '.checks[]|select(.id=="version.commit")|.observed.commitSource' <<<"$OUT")"

# ---- staleness is judged against a configured bound -----------------------------------------------------
degraded_body b0a7c1d2e3f405162738495a6b7c8d9e0f1a2b3c env 999999 1000 '["version:stale"]'
run
eq "a stale revision fails"               "1" "$RC"
has "$(jq -c .reasons <<<"$OUT")" "version:stale" "with the stale token"
eq "and the bound is what it was judged against" "1000" "$(jq -r '.checks[]|select(.id=="version.fresh")|.observed.boundMs' <<<"$OUT")"
healthy b0a7c1d2e3f405162738495a6b7c8d9e0f1a2b3c env 10 1000
run
eq "a fresh revision passes"              "0" "$RC"

# ---- the live reporting path: the counters decide, never the status ------------------------------------
run --report-check
eq "an accepted report exits 0"           "0" "$RC"
eq "reporting.path is evaluated"          "ok" "$(jq -r '.checks[]|select(.id=="reporting.path")|.state' <<<"$OUT")"
eq "and the evidence is the counter"      "1" "$(jq -r '.checks[]|select(.id=="reporting.path")|.observed.accepted.after' <<<"$OUT")"
has "$(jq -r '.checks[]|select(.id=="reporting.path")|.observed.source' <<<"$OUT")" "counters" "naming the counters as its source"
OUT=$(cd "$ROOT" && OBS_REPORT_SINK="/__nowhere" bash "$PROBE" --report-check 2>&1); RC=$?
eq "a moved sink path fails"              "1" "$RC"
eq "naming the reporting check"           "reporting.path" "$(jq -r '[.checks[]|select(.state=="fail")|.id]|join(" ")' <<<"$OUT")"
has "$(jq -c .reasons <<<"$OUT")" "reporting.path" "so a monitor routes it to the collector, not the build"
curl -sS -o /dev/null -X POST -H 'content-type: application/csp-report' --data '{"nonsense":1}' "$OBS_BASE_URL/__reports"
run --report-check
has "$(jq -c '.checks[]|select(.id=="store.bounded")|.observed.gaps' <<<"$OUT")" "report:unrecognised-shape" "a refusal is visible as a gap token"

# ---- a broken route on a kind that must serve one is a failure, not an absence -------------------------
healthy b0a7c1d2e3f405162738495a6b7c8d9e0f1a2b3c env 10 0
jq -c '.broken=true' "$WORK/state.json" > "$WORK/t" && mv "$WORK/t" "$WORK/state.json"
run
eq "a broken health route exits 1"        "1" "$RC"
eq "as no-health-document"                "no-health-document" "$(jq -r .state <<<"$OUT")"
eq "with the status it got"               "404" "$(jq -r .httpStatus <<<"$OUT")"
eq "and no checks - nothing was read"     "0" "$(jq '.checks|length' <<<"$OUT")"
has "$(jq -c .reasons <<<"$OUT")" "probe:http-status" "with a reason that is a fact about the probe"
healthy b0a7c1d2e3f405162738495a6b7c8d9e0f1a2b3c env 10 0

# ---- unreachable is its own fact, with its own code ----------------------------------------------------
OUT=$(cd "$ROOT" && OBS_BASE_URL="http://127.0.0.1:9" bash "$PROBE" 2>&1); RC=$?
eq "nothing listening exits 69"           "69" "$RC"
eq "as an unreachable document"           "unreachable" "$(jq -r .state <<<"$OUT")"
eq "with an empty checks list"            "0" "$(jq '.checks|length' <<<"$OUT")"
has "$(jq -c .reasons <<<"$OUT")" "probe:unreachable" "and a reason that distinguishes it from a broken route"

# ---- starvation is reported separately from a wrong revision ------------------------------------------
OUT=$(cd "$ROOT" && OBS_PROBE_CEILING_SECONDS=2 OBS_PROBE_INTERVAL_SECONDS=1 bash "$PROBE" --wait-for-commit deadbeef123 2>&1); RC=$?
eq "a revision that never appears starves" "75" "$RC"
eq "and says so"                          "starved" "$(jq -r .state <<<"$OUT")"
eq "with what was serving instead"        "b0a7c1d2e3f405162738495a6b7c8d9e0f1a2b3c" "$(jq -r .serving.commit <<<"$OUT")"
OUT=$(cd "$ROOT" && bash "$PROBE" --wait-for-commit b0a7c1d 2>&1); RC=$?
eq "a revision already serving exits 0"   "0" "$RC"
OUT=$(cd "$ROOT" && bash "$PROBE" --require-commit b0a7c1d 2>&1); RC=$?
eq "--require-commit matches an abbreviation" "0" "$RC"
OUT=$(cd "$ROOT" && bash "$PROBE" --require-commit 0123456789 2>&1); RC=$?
eq "--require-commit on another revision fails" "1" "$RC"
# fleet-bxi4: this assertion used to check ONLY the exit code, so a jq SYNTAX ERROR (which also exits non-zero)
# read as a pass while the document came back EMPTY. Assert the document, because the exit code is not the
# contract - a crash and a verdict are both "non-zero".
eq "and it is still a DOCUMENT, not a crash"   "different-revision" "$(jq -r .state <<<"$OUT" 2>/dev/null)"
eq "naming the revision that is serving"       "b0a7c1d2e3f405162738495a6b7c8d9e0f1a2b3c" "$(jq -r .serving.commit <<<"$OUT" 2>/dev/null)"
OUT=$(cd "$ROOT" && bash "$PROBE" --require-commit abc 2>&1); RC=$?
eq "a revision too short to identify is configuration" "78" "$RC"
has "$OUT" "too short"                    "and it says why"

# ---- fleet-cvc3: a 200 is not a health document ------------------------------------------------------
# Both of these answered HTTP 200. Before the fix the probe accepted the 200, handed the body to jq, and fell
# through with an EMPTY document and exit 0 - reporting a broken service as healthy, which is the one thing a
# probe may never do. The assertion is on the STATE and on the document being parseable, not on the message.
# The control runs BEFORE the shapes are set and again after they are cleared: this block must not be able to
# pass by making the fixture fail for some other reason, and the fixture carries state (a `broken` flag) from
# the cases above, so "healthy again" is not an assumption this block is entitled to make. Comparing the
# exit/state pair, not the whole document, because a good run stamps a time.
OUT0=$(cd "$ROOT" && bash "$PROBE" 2>&1); RC0=$?
STATE0=$(jq -r .state <<<"$OUT0" 2>/dev/null)
for shape in html notHealth; do
  jq -c ".$shape=true" "$WORK/state.json" > "$WORK/t" && mv "$WORK/t" "$WORK/state.json"
  OUT=$(cd "$ROOT" && bash "$PROBE" 2>&1); RC=$?
  eq "a 200 whose body is not a health document ($shape) fails" "1" "$RC"
  eq "and is named, not passed ($shape)"      "no-health-document" "$(jq -r .state <<<"$OUT" 2>/dev/null)"
  eq "and says the body was the problem ($shape)" "probe:not-a-health-document" "$(jq -r '.reasons[0]' <<<"$OUT" 2>/dev/null)"
  eq "with no checks invented from a body it could not read ($shape)" "0" "$(jq -r '.checks | length' <<<"$OUT" 2>/dev/null)"
  jq -c "del(.$shape)" "$WORK/state.json" > "$WORK/t" && mv "$WORK/t" "$WORK/state.json"
done
OUT=$(cd "$ROOT" && bash "$PROBE" 2>&1); RC=$?
eq "clearing the shapes restores exactly the earlier verdict" "$RC0/$STATE0" "$RC/$(jq -r .state <<<"$OUT" 2>/dev/null)"

# ---- --raw is the evidence behind the verdict, and never the contract ---------------------------------
OUT=$(cd "$ROOT" && bash "$PROBE" --raw 2>&1); RC=$?
eq "--raw exits 0"                        "0" "$RC"
has "$OUT" '"status":"ok"'                "--raw is the verbatim health body"
eq "and it carries no document wrapper"   "" "$(jq -r '.probe // ""' <<<"$OUT")"
run
eq "the document is distinguishable from --raw" "false" "$(jq 'has("probe")|not' <<<"$OUT")"
# --json is an explicit alias for the document; `at` is the run time, so equality is modulo that field.
a=$(jq -S 'del(.probe.at)' <<<"$(cd "$ROOT" && bash "$PROBE" 2>&1)")
b=$(jq -S 'del(.probe.at)' <<<"$(cd "$ROOT" && bash "$PROBE" --json 2>&1)")
eq "--json is the same document as no arguments" "$a" "$b"
eq "--list advertises the document and --raw" "2" "$(bash "$PROBE" --list 2>&1 | grep -c -e document -e '[-][-]raw')"

# ---- a kind with no HTTP surface: the neutral state, expressed by kind ---------------------------------
LIB=$(mktemp -d); mkdir -p "$LIB/tools" "$LIB/src/obs"
cp "$PROBE" "$LIB/tools/probe.sh"
sed 's/^export const ARTEFACT_KIND: string = ".*";$/export const ARTEFACT_KIND: string = "library";/' \
  "$ROOT/src/obs/config.ts" > "$LIB/src/obs/config.ts"
OUT=$(cd "$LIB" && bash tools/probe.sh 2>&1); RC=$?
eq "a library exits 0"                    "0" "$RC"
eq "with state not_configured"            "not_configured" "$(jq -r .state <<<"$OUT")"
eq "and an empty checks list"             "0" "$(jq '.checks|length' <<<"$OUT")"
has "$(jq -c .reasons <<<"$OUT")" "no HTTP surface" "with a reason naming the kind"
eq "which is NOT the broken-route state"  "false" "$(jq -r '.state=="no-health-document"' <<<"$OUT")"
OUT=$(cd "$LIB" && bash tools/probe.sh --report-check 2>&1); RC=$?
eq "asking a library for an HTTP fact is configuration" "78" "$RC"
rm -rf "$LIB"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then printf 'failed:\n'; printf '  %s\n' "${FAILED[@]}"; exit 1; fi
exit 0

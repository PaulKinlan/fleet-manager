#!/usr/bin/env bash
# tools/browser-gate.test.sh — the browser gate's own suite.
#
# Why the gate has a suite: its whole job is to decide whether the browser tier ran, and the two ways it can
# lie are exactly the failure modes `~/fleet/docs/speed.md` names. It can claim a PASS it never earned (a
# browser tier that silently does not run, or that reports success while running nothing), or it can go RED
# for a reason outside the diff (a repo that must not have a browser contract, a VM without Chrome) - and a
# gate that fails for reasons outside the diff is as serious a defect as a wrong test.
#
# Self-contained: no network, no browser, no real deno. It stubs both and asserts on the printed line and the
# EXIT CODE, because the exit code is what the full gate's `rc` depends on.
#
#   bash tools/browser-gate.test.sh
#
# Set BROWSER_GATE_OVERRIDE to run these fixtures against another revision of the script.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
GATE=${BROWSER_GATE_OVERRIDE:-$HERE/browser-gate.sh}
PASS=0; FAIL=0; FAILED=()
ok()  { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); FAILED+=("$1"); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()   { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt() { grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export CALLS="$ROOT/calls.log"; : > "$CALLS"

# --- a throwaway repo, and a PATH with a stub deno whose exit code the case chooses --------------------
mkrepo() { # $1 = dir, $2 = kind
  local dir=$1 kind=$2
  mkdir -p "$dir/src/obs" "$dir/tools" "$dir/tests/browser"
  cp "$GATE" "$dir/tools/browser-gate.sh"
  : > "$dir/tests/browser/obs-browser.test.ts"
  printf 'export const ARTEFACT_KIND: string = "%s";\n' "$kind" > "$dir/src/obs/config.ts"
}

mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/deno" <<'STUB'
#!/usr/bin/env bash
echo "deno $*" >> "$CALLS"
exit "${STUB_DENO_RC:-0}"
STUB
for b in google-chrome google-chrome-stable chromium chromium-browser; do
  cat > "$ROOT/bin/$b" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
done
cat > "$ROOT/bin/timeout" <<'STUB'
#!/usr/bin/env bash
echo "timeout $*" >> "$CALLS"
shift 3          # -k <kill-window> <bound>
"$@"
STUB
chmod +x "$ROOT/bin"/*
run() { # run <repo> [args...]   (set BG_BROWSERS to control what the gate is told to look for)
  ( cd "$1" && shift && \
    BROWSER_GATE_BROWSERS="${BG_BROWSERS:-google-chrome google-chrome-stable chromium chromium-browser}" \
    bash tools/browser-gate.sh "$@" 2>&1 )
}

echo "A. a web service runs the tier, with the permissions it needs and a hard bound"

mkrepo "$ROOT/web" web-service
: > "$CALLS"
out=$(PATH="$ROOT/bin:$PATH" run "$ROOT/web"); rc=$?
has "$out" "browser-gate: running 1 suite(s)" "A1 it runs the browser tier for a web service"
has "$out" "browser-gate: PASS" "A2 ... and reports a marker a human can grep"
[ "$rc" = 0 ] && ok "A3 ... and exits 0" || bad "A3 exits 0" "rc=$rc"
calls=$(cat "$CALLS")
has "$calls" "tests/browser" "A4 deno is pointed at the browser tier"
has "$calls" "--allow-net" "A5 net is granted (a local port and the CDP socket)"
has "$calls" "--allow-run" "A6 run is granted (the browser itself)"
has "$calls" "--allow-read" "A7 read is granted (the browser profile)"
has "$calls" "--allow-write" "A8 write is granted (DevToolsActivePort)"
has "$calls" "timeout -k 30 180" "A9 the run is bounded, with a kill window that exceeds the bound"
hasnt "$calls" "tests/unit" "A10 the cheap tiers are not re-run here (they are the fast gate's job)"

echo
echo "B. the tier does not run where it must not, and says why instead of failing"

: > "$CALLS"
out=$(PATH="$ROOT/bin:$PATH" run "$ROOT/web" --list); rc=$?
has "$out" "tests/browser/obs-browser.test.ts" "B1 --list prints the suite it would run"
[ "$(wc -c < "$CALLS")" -eq 0 ] && ok "B2 --list runs nothing" \
  || bad "B2 --list runs nothing" "$(cat "$CALLS")"

mkrepo "$ROOT/worker" non-web-service
: > "$CALLS"
out=$(PATH="$ROOT/bin:$PATH" run "$ROOT/worker"); rc=$?
has "$out" "browser-gate: SKIP kind=non-web-service" "B3 a non-web service SKIPs with its kind named"
has "$out" "fleet-bopq" "B4 ... and cites the decision it comes from"
[ "$rc" = 0 ] && ok "B5 ... and exits 0 (it must not fail outside the diff)" || bad "B5 exits 0" "rc=$rc"
[ "$(wc -c < "$CALLS")" -eq 0 ] && ok "B6 ... without running deno at all" || bad "B6 deno not run" "$(cat "$CALLS")"

mkrepo "$ROOT/lib" library
out=$(PATH="$ROOT/bin:$PATH" run "$ROOT/lib"); rc=$?
has "$out" "browser-gate: SKIP kind=library" "B7 a library SKIPs too"
[ "$rc" = 0 ] && ok "B8 ... and exits 0" || bad "B8 exits 0" "rc=$rc"

echo
echo "C. a missing browser is a FAILURE for a web service, and the operator can opt into an unverified run"

mkrepo "$ROOT/web" web-service
: > "$CALLS"
BG_BROWSERS="no-such-browser-anywhere"
out=$(PATH="$ROOT/bin:$PATH" run "$ROOT/web"); rc=$?
has "$out" "browser-gate: FAIL no chrome/chromium" "C1 no browser is a FAILURE, loudly"
has "$out" "CANNOT RUN" "C2 ... saying why, because a PASS here would certify an acceptance that never ran"
has "$out" "remote/provision.sh" "C3 ... and naming where a browser comes from"
[ "$rc" = 78 ] && ok "C4 ... and exits 78 (EX_CONFIG), not 0" || bad "C4 exits 78" "rc=$rc"
[ "$(wc -c < "$CALLS")" -eq 0 ] && ok "C5 ... without running the suite" || bad "C5 no suite run" "$(cat "$CALLS")"

# ... and the explicit opt-in keeps an unverified run possible, while saying so in the output AND in the exit
# code's meaning. This is the case a VM that genuinely has no browser needs, and it is never silent.
out=$(BROWSER_GATE_ALLOW_SKIP=1 PATH="$ROOT/bin:$PATH" run "$ROOT/web"); rc=$?
has "$out" "DID NOT RUN" "C5a the explicit skip says the tier did not run"
has "$out" "UNVERIFIED" "C5b ... and calls the acceptance unverified rather than passed"
[ "$rc" = 0 ] && ok "C5c ... and exits 0" || bad "C5c explicit skip exits 0" "rc=$rc"

# fleet-040tx: the PROSE is not enough, because the prose was already there and the bug survived it. A consumer
# reads an exit code, a log, or a record - not English - so the tier verdict needs its own machine-readable
# token, and the acceptance is that a consumer can tell the two labelled-passes APART. A PASS whose
# kind-required tier never ran must not be indistinguishable from a PASS for a kind that has no such tier.
has "$out" "gate-tier: unverified" "C5d the skip carries a machine-readable tier token, not only prose"
hasnt "$out" "gate-tier: not-applicable" "C5e ... and it is NOT the token used for a kind that has no browser tier"
out_lib=$(PATH="$ROOT/bin:$PATH" run "$ROOT/lib"); rc_lib=$?
[ "$rc_lib" = 0 ] && ok "C5f a kind with no browser contract still passes (library)" || bad "C5f library should pass" "rc=$rc_lib"
has "$out_lib" "gate-tier: not-applicable" "C5g ... and says WHY it needed no browser tier, in the same machine-readable form"
hasnt "$out_lib" "gate-tier: unverified" "C5h ... so the two labelled passes are DISTINGUISHABLE by a consumer (fleet-040tx acceptance)"

BG_BROWSERS=""   # back to the real candidate list for the remaining cases
: > "$CALLS"
out=$(STUB_DENO_RC=1 PATH="$ROOT/bin:$PATH" run "$ROOT/web"); rc=$?
has "$out" "browser-gate: FAIL" "C6 a failing suite is a FAIL"
[ "$rc" = 1 ] && ok "C7 ... and exits non-zero" || bad "C7 exits 1" "rc=$rc"

# The placeholder is built from its pieces on purpose: writing the literal braced form here would put one in
# the TEMPLATE, and the scaffold refuses to ship any surviving braced placeholder (bin/fleet, fail-closed).
UNSUBSTITUTED=$'{\x7bKIND\x7d}'
printf 'export const ARTEFACT_KIND: string = "%s";\n' "$UNSUBSTITUTED" > "$ROOT/web/src/obs/config.ts"
out=$(PATH="$ROOT/bin:$PATH" run "$ROOT/web"); rc=$?
has "$out" "placeholder" "C8 an unsubstituted template is refused, not silently skipped"
[ "$rc" = 1 ] && ok "C9 ... with a non-zero exit" || bad "C9 exits 1" "rc=$rc"

printf 'export const ARTEFACT_KIND: string = "microservice";\n' > "$ROOT/web/src/obs/config.ts"
out=$(PATH="$ROOT/bin:$PATH" run "$ROOT/web"); rc=$?
has "$out" "unknown kind" "C10 a kind the fleet does not define is refused"
[ "$rc" = 1 ] && ok "C11 ... with a non-zero exit" || bad "C11 exits 1" "rc=$rc"

echo
if [ "$FAIL" -eq 0 ]; then
  echo "browser-gate: $PASS passed, 0 failed"
  exit 0
fi
echo "browser-gate: $PASS passed, $FAIL FAILED"
for t in "${FAILED[@]}"; do echo "  FAILED: $t"; done
exit 1

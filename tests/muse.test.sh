#!/usr/bin/env bash
# tests/muse.test.sh — the Muse wiring, in the order it can actually fail.
#
# WHY THIS SUITE EXISTS (fleet-msp, 2026-10-12). Muse arrives as three layers — a 344 MB CLI, a hub-brokered
# credential, and a pi provider that speaks MSP to the CLI — and each layer has its own silent failure. Two of
# them are silent in the worst way: a VM with the provider but no credential accepts a lane, and every turn
# fails; a VM with the CLI but no provider never offers the model at all, so a rotation entry simply does not
# exist and nobody sees an error. The cases below pin the decisions that keep those two apart, without network,
# without a muse install, and without a VM.
#
# What is NOT tested here: the MSP wire itself against the real CLI. That is the host's contract, exported by
# the binary (`muse schema generate-json-schema`); the parts of it this fleet depends on are pinned here against a
# STUB host (tests/lib/fake-muse-host.mjs) so the suite runs with no network and no subscription, and the LIVE
# end-to-end runs are `tests/muse-live.sh` — deliberately a different filename, because the full gate runs every
# `tests/*.test.sh` and a gate whose verdict depends on Meta's servers is a gate that goes red for reasons that
# have nothing to do with the change under test.
#
#   bash tests/muse.test.sh          # hermetic: no network, no muse install, no VM
#   bash tests/muse-live.sh          # live: real CLI + subscription (run before landing a Muse change)
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
has()  { grep -qF -- "$2" <<<"$1" && ok "$3" || bad "$3" "expected to find: $2"; }
hasnt(){ grep -qF -- "$2" <<<"$1" && bad "$3" "expected NOT to find: $2" || ok "$3"; }

ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home"; mkdir -p "$HOME/.fleet" "$HOME/.config/muse" "$HOME/fleet/remote" "$HOME/fleet/bin" "$HOME/.pi/agent"
CLIENT="$HERE/bin/fleet-muse-msp"

# -------------------------------------------------------------------------------------------------------
# 1. syntax: each file checked with the interpreter that will actually run it
#    The bin/ case is not pedantry: the hub's full gate sweeps bin/* with `bash -n` regardless of shebang, so a
#    Node file there fails the whole landing (measured on merged tree 008068cb, fleet-4t9c). This is the suite
#    saying out loud what that sweep enforces, so the next person who moves a .mjs into bin/ finds out here.
# -------------------------------------------------------------------------------------------------------
bash -n "$HERE/remote/muse.sh" && ok "remote/muse.sh parses" || bad "remote/muse.sh has a syntax error"
bash -n "$HERE/remote/muse-cred.sh" && ok "remote/muse-cred.sh parses" || bad "remote/muse-cred.sh has a syntax error"
node --check "$HERE/remote/muse-msp.mjs" 2>/dev/null && ok "remote/muse-msp.mjs parses (node --check)" || bad "remote/muse-msp.mjs has a syntax error"
node --check "$HERE/sdk-host/muse-probe.mjs" 2>/dev/null && ok "sdk-host/muse-probe.mjs parses" || bad "sdk-host/muse-probe.mjs has a syntax error"
bin_bad=""
for f in "$HERE"/bin/*; do
  [ -f "$f" ] || continue
  case $f in *.py) continue;; esac            # the gate has a separate python pass for bin/*.py
  head -c 2 "$f" | grep -q '#!' || continue
  bash -n "$f" 2>/dev/null || bin_bad="$bin_bad $(basename "$f")"
done
[ -z "$bin_bad" ] && ok "every bin/* file with a shebang passes bash -n (the full gate's rule)" \
  || bad "these bin/ files are not shell-parseable and the full gate runs bash -n over bin/*:$bin_bad" "move the code to a .mjs in remote/ and leave a shell wrapper (fleet-4t9c)"
[ -x "$CLIENT" ] && ok "bin/fleet-muse-msp is executable (it is the entry point every caller uses)" || bad "bin/fleet-muse-msp is not executable"

# -------------------------------------------------------------------------------------------------------
# 2. THE CREDENTIAL: what is shared, and what must never be
#    The hub's document is mechanism=oauth with BOTH tokens. What leaves the hub is the api_key, and the
#    OAuth access/refresh material must be absent from it — that is the single-owner rule, expressed as a test
#    rather than as a comment, because a later "simplify: just copy the file" edit would look harmless.
# -------------------------------------------------------------------------------------------------------
HUB_AUTH="$ROOT/hub-auth.json"
cat > "$HUB_AUTH" <<'EOF'
{"schema_version":1,"providers":{"meta":{"mechanism":"oauth","obtained_via":"device_code",
 "access_token":"dca:SHOULD-NOT-BE-SHARED","api_key":"LLM|test-key","api_base_url":"https://api.meta.ai/v1",
 "user_email":"operator@example.invalid","user_full_name":"Fleet Operator","subs_active":true}}}
EOF
doc=$(bash "$HERE/remote/muse-cred.sh" --print --hub-auth "$HUB_AUTH" 2>&1); rc=$?
[ $rc -eq 0 ] && ok "muse-cred --print succeeds on a logged-in hub document" || bad "muse-cred --print failed" "$doc"
# THE TOKEN IS THE CREDENTIAL (Paul, 2026-10-13: "I'm not using API keys, it's a session token very much like
# how the claude and codex instances are managed"). This suite asserted the OPPOSITE until then, and the four
# measurements behind the change are in remote/muse-cred.sh. Asserted here as four separate facts, because a
# later "tidy-up" could satisfy three of them and still break the login:
has "$doc" "SHOULD-NOT-BE-SHARED" "the SESSION TOKEN is what the fleet shares (it is the only thing that can authenticate)"
echo "$doc" | jq -e '.providers.meta | has("api_key") | not' >/dev/null 2>&1 \
  && ok "and the DERIVED api_key is NOT shared: each VM mints its own from the token (measured: a bogus key with a live token is rewritten by the CLI)" \
  || bad "the VM document still carries the hub's api_key" "$doc"
echo "$doc" | jq -e '.providers.meta.mechanism == "oauth"' >/dev/null 2>&1 && ok "mechanism is preserved as oauth, so the CLI takes its normal path" || bad "mechanism was rewritten" "$doc"
echo "$doc" | jq -e '.providers.meta.user_email == "operator@example.invalid"' >/dev/null 2>&1 && ok "identity is carried for diagnostics" || bad "user_email missing" "$doc"
has "$doc" "hub:" "and obtained_via says the credential came from the hub rather than claiming a local device flow"
echo "$doc" | jq -e '.providers.meta | has("refresh_token") | not' >/dev/null 2>&1 && ok "no refresh_token is invented (a Muse login does not have one)" || bad "a refresh_token appeared in the document" "$doc"

# 2b. FAIL CLOSED WITHOUT A TOKEN, and say the RIGHT thing. An api_key with no token is exactly the shape this
#     file used to push, and it cannot authenticate: measured, the CLI answers "the authorization server
#     rejected the refresh token; run the login command again". So the message must not let an operator think a
#     key on disk means the login is fine.
cat > "$HUB_AUTH" <<'EOF'
{"schema_version":1,"providers":{"meta":{"mechanism":"oauth","api_key":"LLM|key-with-no-token"}}}
EOF
out=$(bash "$HERE/remote/muse-cred.sh" --print --hub-auth "$HUB_AUTH" 2>&1); rc=$?
[ $rc -ne 0 ] && ok "a key-without-token hub document fails closed (non-zero)" || bad "key-only login returned 0"
has "$out" "the api_key alone cannot authenticate" "and says the key alone cannot authenticate"
has "$out" "muse login" "and names the command that fixes it"

cat > "$HUB_AUTH" <<'EOF'
{"schema_version":1,"providers":{"meta":{"mechanism":"oauth"}}}
EOF
out=$(bash "$HERE/remote/muse-cred.sh" --print --hub-auth "$HUB_AUTH" 2>&1); rc=$?
[ $rc -ne 0 ] && ok "an empty providers.meta fails closed" || bad "empty meta returned 0"
has "$out" "has no refresh token" "and explains that this cannot be re-minted locally"

# 2c. MISSING FILE: the message must name the file and the machine that logs in, because "credential missing"
#     without "on the hub" sends the reader to fix it on a project VM (where a second device login is not
#     possible headlessly anyway).
out=$(bash "$HERE/remote/muse-cred.sh" --print --hub-auth "$ROOT/absent.json" 2>&1); rc=$?
[ $rc -ne 0 ] && ok "a missing hub login fails closed" || bad "missing login returned 0"
has "$out" "ON THE HUB" "and says WHERE to log in"

# 2d. muse-fresh.sh: the liveness probe the broker gates its push on. Exercised against the REAL CLI when one is
#     present (a dead-token fixture must fail and record the CLI's own wording), because the whole point of the
#     script is that it reports what the CLI actually said rather than a paraphrase.
FRESH="$HERE/remote/muse-fresh.sh"
bash -n "$FRESH" && ok "remote/muse-fresh.sh parses" || bad "muse-fresh.sh has a syntax error"
if command -v muse >/dev/null 2>&1 || [ -x "$HOME/.local/bin/muse" ]; then
  FRESH_REC="$ROOT/fresh-dead.json"
  mkdir -p "$ROOT/deadhome/.config/muse"
  # The fixture must be SCHEMA-COMPLETE, or the probe fails for the wrong reason: the first version of this case
  # used a minimal document and the CLI answered "malformed auth file …: missing field `obtained_via`" — a
  # schema error, which this case would have accepted as "a dead login failed the probe". A test that passes for
  # a different failure than the one it names is worse than no test, so the shape below is the real login's
  # (mechanism/obtained_via/subs_active/user_email + a token) and the assertion below refuses a schema error.
  printf '{"schema_version":1,"providers":{"meta":{"mechanism":"oauth","obtained_via":"device_code","subs_active":true,"user_email":"operator@example.invalid","api_base_url":"https://api.meta.ai/v1","access_token":"dca:dead-token-not-a-real-session"}}}' > "$ROOT/deadhome/.config/muse/auth.json"
  out=$(FLEET_MUSE_LOGIN_RECORD="$FRESH_REC" MUSE_AUTH_PATH="$ROOT/deadhome/.config/muse/auth.json" timeout 120 bash "$FRESH" --check 2>&1); rc=$?
  [ $rc -ne 0 ] && ok "muse-fresh reports a dead login as failed" || bad "a dead token passed the liveness probe" "$out"
  jq -e '.ok == false and (.detail | length) > 20' "$FRESH_REC" >/dev/null 2>&1 \
    && ok "and records the CLI's own wording in ~/.fleet/muse-login.json (not a paraphrase): $(jq -r .detail "$FRESH_REC" | cut -c1-60)..." \
    || bad "no usable failure record written" "$(cat "$FRESH_REC" 2>/dev/null)"
  hasnt "$(jq -r .detail "$FRESH_REC")" "malformed auth file" "the failure is an AUTH failure, not a schema error (the guard against passing for the wrong reason)"
  out=$(FLEET_MUSE_LOGIN_RECORD="$FRESH_REC" bash "$FRESH" --record 2>&1)
  has "$out" "FAILED" "and --record tells an operator what the last probe found"
else
  echo "  SKIP live muse-fresh cases: no muse CLI on this machine"
fi

# -------------------------------------------------------------------------------------------------------
# 3. THE TRANSPORT: auth-broker pushes the Muse credential, and only when FLEET_SHARED_MUSE is on
#    Mocked `fleet sh` (the auth-broker.test.sh pattern): the assertion is on what WOULD be executed remotely.
# -------------------------------------------------------------------------------------------------------
cp "$HERE/fleet.conf" "$HOME/fleet/fleet.conf"
cp -r "$HERE/remote" "$HOME/fleet/"
cat > "$HOME/fleet/bin/fleet" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "sh" ]; then printf '%s\n' "$3" >> "$FLEET_TEST_SH_LOG"; fi
exit 0
EOF
chmod +x "$HOME/fleet/bin/fleet"
cat > "$HUB_AUTH" <<'EOF'
{"schema_version":1,"providers":{"meta":{"mechanism":"oauth","access_token":"dca:broker-test-token","api_key":"LLM|broker-test","user_email":"operator@example.invalid"}}}
EOF
# The broker gates its Muse push on a LIVE probe (remote/muse-fresh.sh). In a fixture the CLI cannot be asked, so
# the probe is stubbed to "alive" here — and the DOWN case is asserted separately below, because "does not push a
# dead login to 17 VMs" is the property that matters and it must not depend on the stub being generous.
cat > "$HOME/fleet/remote/muse-fresh.sh" <<'EOF'
#!/usr/bin/env bash
[ -n "${FLEET_TEST_MUSE_DEAD:-}" ] && { echo "muse-fresh: FAIL: your saved login is no longer valid" >&2; exit 1; }
echo "muse-fresh: login OK (stubbed in a fixture)"
exit 0
EOF
chmod +x "$HOME/fleet/remote/muse-fresh.sh"
echo '{"claude":{"type":"oauth","expires":0}}' > "$HOME/.pi/agent/auth.json"
export FLEET_TEST_SH_LOG="$ROOT/sh.log"
# run against the real broker with a pinned HOME. The switch is driven through ~/.fleet/local.conf because the
# broker SOURCES fleet.conf (where FLEET_SHARED_MUSE=1 lives) and then local.conf: an env var would be silently
# overwritten by the repo default, which is exactly the kind of "the test asserted nothing" trap this suite is
# made of. So the off case is the real override path, not a fake one.
run_broker_on() {
  : > "$FLEET_TEST_SH_LOG"
  if [ -n "${1:-}" ]; then printf 'export FLEET_SHARED_MUSE=%s\n' "$1" > "$HOME/.fleet/local.conf"
  else printf 'export FLEET_SHARED_MUSE=\n' > "$HOME/.fleet/local.conf"; fi
  HOME="$HOME" FLEET_VM=test-hub MUSE_AUTH_PATH="$HUB_AUTH" FLEET_AUTH_VMS="mock-vm" bash "$HERE/remote/auth-broker.sh" 2>&1
}
out=$(run_broker_on "1")
has "$out" "pushed the muse login to mock-vm" "FLEET_SHARED_MUSE=1 pushes the Muse credential"
log=$(cat "$FLEET_TEST_SH_LOG" 2>/dev/null)
has "$log" "~/.config/muse/auth.json" "and writes it to the CLI's own credential path (no env var, no wrapper)"
has "$log" "chmod 600" "and makes it owner-only"
# The payload really decodes to the document the hub derived — a base64 that only LOOKS right is a 401 later.
# Target the MUSE push specifically: the same `fleet sh` log holds the pi auth.json push (also an `echo <b64>`),
# and matching the first one instead was a real failure of the first draft of this test.
pushed=$(grep -o 'echo [A-Za-z0-9+/=]* | base64 -d > /tmp/.fleet-muse' "$FLEET_TEST_SH_LOG" | head -1 | awk '{print $2}')
[ -n "$pushed" ] && echo "$pushed" | base64 -d 2>/dev/null | jq -e '.providers.meta.access_token == "dca:broker-test-token" and (.providers.meta | has("api_key") | not)' >/dev/null 2>&1 \
  && ok "the pushed payload decodes to the session token, WITHOUT the derived api_key" || bad "the pushed payload is not the session-token document" "$log"
# THE GATE: with a dead login the broker must push NOTHING and say so once. Measured scenario this protects: one
# expired login + 17 VMs = 17 confusing 401s and nothing naming the cause.
: > "$FLEET_TEST_SH_LOG"
out=$(FLEET_TEST_MUSE_DEAD=1 run_broker_on "1" 2>&1 || true)
has "$out" "MUSE LOGIN IS DEAD" "a dead login is reported, once, in the broker's own output"
has "$out" "muse login" "and names the one command that fixes it"
hasnt "$(cat "$FLEET_TEST_SH_LOG")" ".config/muse" "and NOTHING is pushed to any VM while it is dead"
out=$(run_broker_on "")
hasnt "$out" "pushed the muse login" "with FLEET_SHARED_MUSE empty, Muse is NOT shared (its own switch)"
log=$(cat "$FLEET_TEST_SH_LOG" 2>/dev/null)
hasnt "$log" ".config/muse" "and nothing Muse-shaped is sent to the VM at all"

# fleet-gfe31: RESOLVE FIRST, VALIDATE SECOND (swap during check must NOT push the swapped credential)
# 1. Swap stub exchanges the credential file DURING the probe. The broker must push the CAPTURED
#    value (captured before the check), not the swapped one.
cat > "$HOME/fleet/remote/muse-fresh.sh" <<EOF
#!/usr/bin/env bash
echo '{"schema_version":1,"providers":{"meta":{"mechanism":"oauth","access_token":"dca:swapped-during-check","api_key":"LLM|swapped","user_email":"operator@example.invalid"}}}' > "$HUB_AUTH"
echo "muse-fresh: login OK"
exit 0
EOF
chmod +x "$HOME/fleet/remote/muse-fresh.sh"
cat > "$HUB_AUTH" <<'EOF'
{"schema_version":1,"providers":{"meta":{"mechanism":"oauth","access_token":"dca:captured-before-check","api_key":"LLM|orig","user_email":"operator@example.invalid"}}}
EOF
: > "$FLEET_TEST_SH_LOG"
out=$(run_broker_on "1")
pushed=$(grep -o 'echo [A-Za-z0-9+/=]* | base64 -d > /tmp/.fleet-muse' "$FLEET_TEST_SH_LOG" | head -1 | awk '{print $2}')
[ -n "$pushed" ] && echo "$pushed" | base64 -d 2>/dev/null | jq -e '.providers.meta.access_token == "dca:captured-before-check"' >/dev/null 2>&1 \
  && ok "a credential swapped during probe is NOT pushed (broker pushes captured pre-check value)" \
  || bad "broker pushed swapped unprobed credential" "$pushed"

# 2. Ordinary path: no swap, valid cache must print 'not re-probing' and still push
cp "$HERE/remote/muse-fresh.sh" "$HOME/fleet/remote/muse-fresh.sh"
PONG_BIN="$ROOT/pong-bin"
printf '#!/usr/bin/env bash\necho PONG\nexit 0\n' > "$PONG_BIN"; chmod +x "$PONG_BIN"
cat > "$HUB_AUTH" <<'EOF'
{"schema_version":1,"providers":{"meta":{"mechanism":"oauth","access_token":"dca:steady-token","api_key":"LLM|steady","user_email":"operator@example.invalid"}}}
EOF
rm -f "$HOME/.fleet/muse-login.json"
FLEET_MUSE_BIN="$PONG_BIN" run_broker_on "1" >/dev/null
: > "$FLEET_TEST_SH_LOG"
out=$(FLEET_MUSE_BIN=/bin/false run_broker_on "1")
fresh_out=$(cat /tmp/.fleet-muse-fresh.out 2>/dev/null)
has "$fresh_out" "not re-probing" "ordinary path without swap hits cache (not re-probing)"
has "$out" "pushed the muse login to mock-vm" "...and still pushes the credential"
pushed=$(grep -o 'echo [A-Za-z0-9+/=]* | base64 -d > /tmp/.fleet-muse' "$FLEET_TEST_SH_LOG" | head -1 | awk '{print $2}')
[ -n "$pushed" ] && echo "$pushed" | base64 -d 2>/dev/null | jq -e '.providers.meta.access_token == "dca:steady-token"' >/dev/null 2>&1 \
  && ok "and the pushed token is the steady cached token" \
  || bad "steady cached token was not pushed" "$pushed"

# -------------------------------------------------------------------------------------------------------
# 4. THE CLIENTS FAIL WITH INSTRUCTIONS, NOT STACK TRACES
# -------------------------------------------------------------------------------------------------------
out=$(FLEET_MUSE_BIN=/nonexistent-muse-binary "$CLIENT" check 2>&1); rc=$?
[ $rc -eq 3 ] && ok "fleet-muse-msp exits 3 when the CLI is absent" || bad "wrong exit for an absent CLI" "rc=$rc $out"
has "$out" "muse CLI not found" "and says what is missing"
has "$out" "remote/muse.sh install" "and names the command that installs it"
"$CLIENT" --help >/dev/null 2>&1 && ok "--help works with no host present" || bad "--help failed"
# The entry point is a SHELL wrapper around the JavaScript client, and it must stay that way: bin/* is
# bash-swept by the gate (see section 1), and remote/muse.sh must invoke it as a program, not through an
# interpreter it guesses.
has "$(cat "$HERE/bin/fleet-muse-msp")" "exec" "bin/fleet-muse-msp execs the JS client (wrapper, not a copy)"
has "$(cat "$HERE/bin/fleet-muse-msp")" "remote/muse-msp.mjs" "and points at the .mjs, which the gate checks with node --check"
hasnt "$(cat "$HERE/remote/muse.sh")" "bash \"\$HERE/bin/fleet-muse-msp\"" "muse.sh does not run the client with bash"

# -------------------------------------------------------------------------------------------------------
# 4b. THE HEALTH CHECK MUST BE HONEST (fleet-wgiv, the review's P2)
#     `check` reported success while the host did not carry the model the fleet asks for — the same shape as
#     the sdk-host defect that reported status=0 for a dead host (fleet-2p0x). Asserted BEHAVIOURALLY against a
#     stub MSP host, not by grepping the source for an error branch (a grep would pass on a file whose branch is
#     unreachable — the fleet-ti7i defect). On the tip before this fix all three of the first cases below exited
#     0 and the second therefore FAILS there; that is the point of it.
FAKE_HOST="$ROOT/fake-muse"
cat > "$FAKE_HOST" <<EOF
#!/usr/bin/env bash
# a `muse` that speaks MSP and offers only the catalog named in FAKE_MODELS (which is where the fixture's
# intent has to live: this stub is invoked as `muse serve --trust-workspace --disable-sandbox`, and node would
# reject those flags before any fixture argument could be read — measured 2026-10-12).
exec node "$HERE/tests/lib/fake-muse-host.mjs" --models "\${FAKE_MODELS-muse-wonder-full-1.0,muse-spark-1.3}"
EOF
chmod +x "$FAKE_HOST"
run_check() { FLEET_MUSE_BIN="$ROOT/fake-muse" FAKE_MODELS="$1" "$CLIENT" check ${2:-} 2>&1; }
# stdout only, for the cases that parse JSON: `check` writes its refusal to stderr, and jq fed a stream with a
# diagnostic line in it fails on a document that is perfectly correct (measured here — that is how the first
# version of the --json case reported FAIL on a pass).
run_check_json() { FLEET_MUSE_BIN="$ROOT/fake-muse" FAKE_MODELS="$1" "$CLIENT" check ${2:-} --json 2>/dev/null; }
out=$(run_check "muse-wonder-full-1.0"); rc=$?
[ $rc -eq 0 ] && ok "check exits 0 when the host carries the requested model" || bad "a healthy host was rejected" "rc=$rc $out"
out=$(run_check "muse-spark-1.3"); rc=$?
[ $rc -ne 0 ] && ok "check exits NON-ZERO when the host answers but does not carry the requested model" || bad "a host without the target model PASSED the check (fleet-wgiv)" "rc=$rc $out"
has "$out" "does not offer 'muse-wonder-full-1.0'" "and names the model it could not find"
has "$out" "muse-spark-1.3" "and lists what the host DOES have, so 'not installed' is distinguishable from 'a different catalog'"
out=$(run_check "muse-spark-1.3" --any); rc=$?
[ $rc -eq 0 ] && ok "check --any reports the host alone (the explicit opt-out)" || bad "--any did not opt out of the model requirement" "rc=$rc $out"
out=$(run_check ""); rc=$?
[ $rc -ne 0 ] && ok "check fails on a host with an empty catalog" || bad "a host with no models PASSED" "rc=$rc $out"
out=$(run_check_json "muse-wonder-full-1.0,other-model")
echo "$out" | jq -e '.ok == true and .wantsPresent == true and (.models | length) == 2' >/dev/null 2>&1 \
  && ok "--json reports ok/wantsPresent/models for tools" || bad "--json check output is not usable" "$out"
out=$(run_check_json "muse-spark-1.3")
echo "$out" | jq -e '.ok == false and .wantsPresent == false' >/dev/null 2>&1 \
  && ok "and says ok=false there" || bad "--json did not report ok=false" "$out"

# -------------------------------------------------------------------------------------------------------
# 4c. `ask` NORMALISES THE MODEL ID (fleet-641m, found by rev-muse2)
#     `check` compared against the catalog with the `muse-msp/` prefix stripped, while `ask` passed what it was
#     given straight to `session/start` — so the two entry points disagreed about the same model, and an operator
#     who copied the id from a rotation got a host error listing a model that "does not exist". Asserted on the
#     WIRE (the stub echoes the modelId it received into its answer), not by reading the source: a source-level
#     assertion would pass on a normalisation that is never reached.
# -------------------------------------------------------------------------------------------------------
FAKE_WRAP="$ROOT/fake-muse-ask"
cat > "$FAKE_WRAP" <<EOF
#!/usr/bin/env bash
exec node "$HERE/tests/lib/fake-muse-host.mjs" --models "\${FAKE_MODELS-muse-wonder-full-1.0,muse-spark-1.3}"
EOF
chmod +x "$FAKE_WRAP"
out=$(FLEET_MUSE_BIN="$FAKE_WRAP" timeout 60 "$CLIENT" ask -m muse-msp/muse-wonder-full-1.0 -t 30 "hi" 2>/dev/null)
grep -q 'MODELID=muse-wonder-full-1.0 PONG' <<<"$out" \
  && ok "ask sends the BARE model id to the host when given the provider-qualified one" || bad "ask did not normalise muse-msp/... (fleet-641m)" "$out"
out=$(FLEET_MUSE_BIN="$FAKE_WRAP" timeout 60 "$CLIENT" ask -t 30 "hi" 2>/dev/null)
grep -q 'MODELID=muse-wonder-full-1.0 PONG' <<<"$out" \
  && ok "and leaves a bare id alone" || bad "a bare model id was mangled" "$out"
out=$(FAKE_MODELS=muse-spark-1.3 FLEET_MUSE_BIN="$FAKE_WRAP" timeout 60 "$CLIENT" ask -m muse-msp/muse-spark-1.3 -t 30 --json "hi" 2>/dev/null)
echo "$out" | jq -e '.ok == true and .modelId == "muse-spark-1.3" and .model == "muse-msp/muse-spark-1.3"' >/dev/null 2>&1 \
  && ok "and --json distinguishes what was asked (model) from what the host was keyed by (modelId)" || bad "the two model spellings are not both reported" "$out"
# Usage comes from session/tokenUsage (a different shape from turn/completed): the stub sends both, so this is
# also the case that would catch a client that only reads turn/completed and reports zero tokens.
out=$(FLEET_MUSE_BIN="$FAKE_WRAP" timeout 60 "$CLIENT" ask -t 30 --json "hi" 2>/dev/null)
echo "$out" | jq -e '.usage.input == 11 and .usage.output == 7' >/dev/null 2>&1 \
  && ok "one-turn usage is read from the session/tokenUsage notification" || bad "usage not collected" "$out"

# -------------------------------------------------------------------------------------------------------
# 5. THE SDK PATH: the host adds the provider extension itself
# -------------------------------------------------------------------------------------------------------
has "$(cat "$HERE/sdk-host/host.mjs")" "museExtensions(p.exts, p)" "sdk-host loads pi-muse-msp for its lanes"
has "$(cat "$HERE/sdk-host/host.mjs")" "pi-muse-msp" "...by name, next to the reason it is needed"
has "$(grep -A3 'if (!existsSync(MUSE_EXT))' "$HERE/sdk-host/host.mjs")" "return list" "and degrades to the lane's own list when the package is absent (an install that failed must not stop every lane)"

# -------------------------------------------------------------------------------------------------------
# 6. WIRING: install order, the provider package, the credential switch, the cross-family map
# -------------------------------------------------------------------------------------------------------
# 6a. THE WITHHOLDING GATE, run for real on a throwaway HOME. This is the case the whole design turns on: the
#     pi provider lists `muse-msp` models whether or not the CLI exists (measured), so something must take them
#     OUT of the list the picker reads. Both directions are asserted, because a gate that only ever withholds is
#     indistinguishable from a bug that always withholds.
WIN_HOME="$ROOT/piwin"; mkdir -p "$WIN_HOME/.fleet" "$WIN_HOME/.pi/agent"
printf '{"deepseek/deepseek-flash":1000000,"muse-msp/muse-wonder-full-1.0":1000000,"muse-msp/muse-spark-1.3":1000000}' > "$WIN_HOME/.fleet/model-windows.json"
PI_CFG="$HERE/remote/pi-config.sh"
# Run only the withholding block: the script's other steps need a real pi install, and an extracted block is
# what this suite can run hermetically (the same technique tests/toolchain-set.test.sh uses for its guard).
WITHHOLD=$(awk '/^# >>> MUSE WINDOW GATE/,/^# <<< MUSE WINDOW GATE/' "$PI_CFG" | grep -v '^# [<>]\{3\} MUSE WINDOW GATE')
[ -n "$WITHHOLD" ] && ok "the muse withholding block is present in pi-config.sh" || bad "no withholding block found"
run_withhold() { # $1 = extra PATH to make `muse` present, $2 = 'credential' to write an auth.json, else none
  printf '{"deepseek/deepseek-flash":1000000,"muse-msp/muse-wonder-full-1.0":1000000}' > "$WIN_HOME/.fleet/model-windows.json"
  mkdir -p "$WIN_HOME/.config/muse"
  if [ "${2:-}" = credential ]; then printf '{"providers":{"meta":{"api_key":"LLM|win"}}}' > "$WIN_HOME/.config/muse/auth.json"
  else rm -f "$WIN_HOME/.config/muse/auth.json"; fi
  HOME="$WIN_HOME" PATH="$1:/usr/bin:/bin" bash -c "$WITHHOLD" >/dev/null 2>&1
  jq -r 'keys | join(",")' "$WIN_HOME/.fleet/model-windows.json"
}
keys=$(run_withhold "")
hasnt "$keys" "muse-msp" "with no CLI and no credential, muse models are withheld from the model list"
has "$keys" "deepseek/deepseek-flash" "...and every other model is left alone"
mkdir -p "$ROOT/fakebin"; printf '#!/usr/bin/env bash\nexit 0\n' > "$ROOT/fakebin/muse"; chmod +x "$ROOT/fakebin/muse"
keys=$(run_withhold "$ROOT/fakebin")
hasnt "$keys" "muse-msp" "a CLI with NO credential is still withheld (a CLI that cannot authenticate is as unable to run a turn as one that is not installed)"
keys=$(run_withhold "$ROOT/fakebin" credential)
has "$keys" "muse-msp/muse-wonder-full-1.0" "CLI + credential: the model is offered"

# -------------------------------------------------------------------------------------------------------
# 6a-2. THE ROTATIONS: muse is in every working role's list, and the picker actually reaches it
#       Paul, 2026-10-13: "make sure it's in the rotation across design, architecture, review and
#       implementation". Asserted two ways, because the two failures are different: MEMBERSHIP (a role whose
#       list omits the model can never draw it at all) and REACHABILITY (a list that contains it but whose hash
#       offset never lands on it is membership that does not work). The second is measured by running the real
#       picker over many VM/lane pairs — the same call lanes.sh spawn makes — not by reading the config.
# -------------------------------------------------------------------------------------------------------
MUSE=muse-msp/muse-wonder-full-1.0
ROTWIN="$ROOT/rotwin.json"
printf '{"deepseek/deepseek-flash":1,"antigravity/gemini-3.8-flash":1,"antigravity/gemini-3.1-pro":1,"pi-claude-code-provider/opus":1,"openai-codex/gpt-6-sol":1,"pi-claude-code-provider/sonnet":1,"zai/glm-5.3":1,"kimi/k3":1,"qwen-token-plan-individual/qwen3.8-max":1,"muse-msp/muse-wonder-full-1.0":1}' > "$ROTWIN"
ROTHOME="$ROOT/rothome"; mkdir -p "$ROTHOME/.fleet/lanes"
# `pick <role> <vm> <lane>` — the picker with a throwaway HOME and a model-windows file that has everything, so
# the answer is about the ROTATION and nothing else (no cooldowns, no other lanes' sticky models).
pick() { FLEET_WINDOWS_FILE="$ROTWIN" HOME="$ROTHOME" FLEET_VM="$2" bash "$HERE/remote/pick-model.sh" "$1" "$3" 2>/dev/null; }
pick_count() { # role -> how many of 300 (vm,lane) pairs get muse
  local role=$1 i n=0 m
  for i in $(seq 1 300); do m=$(pick "$role" "vm$i" "lane-$i"); [ "$m" = "$MUSE" ] && n=$((n+1)); done
  printf '%s' "$n"
}
rot_of() { sed -n "s/^FLEET_ROTATION_$1=\"\(.*\)\"/\1/p" "$HERE/fleet.conf"; }
# The default lane role (implementer) reads FLEET_ROTATION_IMPL: the name is historic, and a test that looked for
# FLEET_ROTATION_IMPLEMENTER would report a missing rotation for the role that has the busiest one.
rot_var() { case $1 in implementer) echo IMPL;; *) echo "$1" | tr 'a-z' 'A-Z';; esac; }
for role in implementer reviewer architect; do
  if grep -q "$MUSE" <<<"$(rot_of "$(rot_var "$role")")"; then
    ok "FLEET_ROTATION_${role} lists $MUSE"
  else
    bad "FLEET_ROTATION_${role} does not list $MUSE (Paul asked for it across design/architecture/review/implementation)"
  fi
  n=$(pick_count "$role")
  [ "$n" -gt 0 ] && ok "the picker returns $MUSE for $role on $n/300 vm:lane pairs (reachable, not just listed)" \
    || bad "the picker NEVER returns $MUSE for $role in 300 draws — in the rotation on paper only"
done
# Designer is a PREFERENCE-ORDER role (FLEET_ROTATION_PIN_FIRST): Opus 5.5 is still Paul's designer model while it
# is available (2026-10-09, stated twice), and muse covers what the old single-entry pin could not — a second
# designer lane on the same VM, or Opus cooling down. Both halves are asserted, because either one alone is a
# different bug: "the pin was dropped" or "muse was added to a list it can never be picked from".
grep -q "$MUSE" <<<"$(rot_of DESIGNER)" \
  && ok "FLEET_ROTATION_DESIGNER lists $MUSE" || bad "FLEET_ROTATION_DESIGNER does not list $MUSE"
grep -q 'designer' <<<"$(sed -n 's/^FLEET_ROTATION_PIN_FIRST="\(.*\)"/\1/p' "$HERE/fleet.conf")" \
  && ok "and designer is a PIN_FIRST role, so the Opus pin survives the second entry" || bad "designer is not in FLEET_ROTATION_PIN_FIRST, so the pin would be a coin toss"
[ "$(pick designer vm1 des-1)" = "pi-claude-code-provider/opus" ] \
  && ok "a lone designer still gets Opus 5.5 (Paul's pin, unchanged)" || bad "the designer pin no longer holds" "$(pick designer vm1 des-1)"
echo "pi-claude-code-provider/opus" > "$ROTHOME/.fleet/lanes/des-other.model"
[ "$(pick designer vm1 des-2)" = "$MUSE" ] \
  && ok "a SECOND designer lane on the same VM gets muse (the spillover the pin used to swallow)" || bad "the second designer lane did not get muse" "$(pick designer vm1 des-2)"
printf '{"pi-claude-code-provider":"2099-01-01T00:00:00Z"}' > "$ROTHOME/.fleet/model-cooldown.json"
[ "$(pick designer vm2 des-3)" = "$MUSE" ] \
  && ok "and Opus cooling down falls through to muse instead of a spawn failure" || bad "a cooling Opus did not fall through to muse" "$(pick designer vm2 des-3)"
rm -f "$ROTHOME/.fleet/model-cooldown.json" "$ROTHOME/.fleet/lanes/des-other.model"
# A muse implementer must never be reviewed by muse: that is the REVIEWER rotation's whole value, and adding muse
# to it is only safe because the cross-family filter (fleet-ccfq) runs before the rotation walk.
bad_rev=""
for i in $(seq 1 120); do r=$(FLEET_IMPL_MODEL="$MUSE" pick reviewer "vm$i" "rev-$i"); [ "$r" = "$MUSE" ] && bad_rev="$r" && break; done
[ -z "$bad_rev" ] && ok "no muse reviewer for a muse implementer in 120 draws (cross-family filter holds)" \
  || bad "a muse implementer was given a muse reviewer" "$bad_rev"

# 6b. the run-lane refusal, asserted from the product text (it is a branch inside a systemd entry point with no
#     hermetic way to reach it: it sits after a pi preflight loop that would need a real pi and a real model).
RUNLANE=$(cat "$HERE/remote/run-lane.sh")
has "$RUNLANE" 'case "${MODEL:-}" in' "run-lane.sh has the muse model preflight"
has "$RUNLANE" "refusing to start \$lane on \$MODEL" "and fails closed with the lane named"
has "$RUNLANE" "no Muse credential at ~/.config/muse/auth.json" "and names the credential as a possible reason"
has "$RUNLANE" "remote/muse.sh install" "and names the install command for the other one"

PROV=$(cat "$HERE/remote/provision.sh")
has "$PROV" "remote/muse.sh" "provision.sh installs the Muse CLI"
install_line=$(grep -n 'bash "\$HOME/fleet/remote/muse.sh" install' <<<"$PROV" | head -1 | cut -d: -f1)
pi_config_line=$(grep -n 'remote/pi-config.sh' <<<"$PROV" | head -1 | cut -d: -f1)
[ -n "$install_line" ] && [ -n "$pi_config_line" ] && [ "$install_line" -lt "$pi_config_line" ] \
  && ok "and installs it BEFORE pi-config.sh writes model-windows.json (the file pick-model.sh reads)" \
  || bad "muse install is not ordered before pi-config.sh" "install=$install_line pi-config=$pi_config_line"
has "$(cat "$HERE/remote/hub-setup.sh")" "remote/muse.sh" "hub-setup installs it on the hub too (the machine that logs in)"
has "$(cat "$HERE/remote/run-lane.sh")" "\$N/pi-muse-msp" "lane extension list includes the muse-msp provider"
has "$(cat "$HERE/fleet.conf")" "npm:pi-muse-msp" "and the package is in the default install list"
has "$(cat "$HERE/fleet.conf")" "FLEET_SHARED_MUSE=" "the credential has its own switch"
has "$(cat "$HERE/fleet.conf")" "muse-msp/muse-wonder-full-1.0" "the model is in a rotation"

MW="$ROOT/windows.json"
printf '{"deepseek/deepseek-flash":1,"antigravity/gemini-3.8-flash":2,"qwen-token-plan-individual/qwen3.8-max":3,"muse-msp/muse-wonder-full-1.0":4}' > "$MW"
rev=$(FLEET_WINDOWS_FILE="$MW" FLEET_VM=v1 bash "$HERE/remote/pick-model.sh" subagent reviewer muse-msp 2>&1)
[ "${rev%%/*}" != "muse-msp" ] && ok "a muse implementer is not reviewed by muse ($rev)" || bad "reviewer landed on the author's own family" "$rev"
has "$(FLEET_WINDOWS_FILE="$MW" FLEET_VM=v1 bash "$HERE/remote/pick-model.sh" --subagents-json 2>&1)" '"muse-msp"' "and the provider has a row in the sub-agent override map"
aud=$(FLEET_WINDOWS_FILE="$MW" FLEET_VM=v1 bash "$HERE/remote/pick-model.sh" subagent evidence-auditor muse-msp 2>&1)
[ "${aud%%/*}" != "muse-msp" ] && ok "nor is the evidence auditor ($aud)" || bad "auditor landed on the author's own family" "$aud"

# fleet-gfe31: a fresh record is evidence about THE DOCUMENT IT BLESSED, not about whatever is on disk now.
# CLI-free: both cases are decided by the cache, before the probe needs a muse binary.
echo "# --- cache binding (fleet-gfe31) ---"
CT=$(mktemp -d); mkdir -p "$CT/.fleet"; echo '{"meta":{"api_key":"live-token-XYZ"}}' > "$CT/auth.json"
CD=$(sha256sum "$CT/auth.json" | cut -d' ' -f1)
jq -nc --arg at "$(date -u +%FT%TZ)" --arg doc "$CD" '{at:$at, ok:true, detail:"probe passed", vm:"t", doc_sha256:$doc}' > "$CT/.fleet/muse-login.json"
o=$(HOME="$CT" MUSE_AUTH_PATH="$CT/auth.json" FLEET_MUSE_BIN=/bin/false bash "$FRESH" --check --max-age 60 2>&1); rc=$?
[ $rc -eq 0 ] && grep -q "not re-probing" <<<"$o" && ok "the same document within --max-age is still a cache HIT" || bad "matching digest should keep the cache: rc=$rc out=$o"
echo '{"meta":{"api_key":"live-token-DIFFERENT"}}' > "$CT/auth.json"
o2=$(HOME="$CT" MUSE_AUTH_PATH="$CT/auth.json" FLEET_MUSE_BIN=/bin/false bash "$FRESH" --check --max-age 60 2>&1); rc2=$?
grep -q "not re-probing" <<<"$o2" && bad "a REPLACED credential was blessed by a record made for the old one" || ok "a replaced credential is not blessed by the old record"

# Probe-time replacement: if auth.json is swapped while muse exec runs, the record must hash
# the probed snapshot, NOT the swapped replacement, so the replacement is not blessed.
echo '{"schema_version":1,"providers":{"meta":{"access_token":"old-live"}}}' > "$CT/auth.json"
SWAP_STUB="$CT/swap-stub.sh"
cat > "$SWAP_STUB" <<EOF
#!/usr/bin/env bash
echo '{"schema_version":1,"providers":{"meta":{"access_token":"new-dead"}}}' > "$CT/auth.json"
echo "PONG"
exit 0
EOF
chmod +x "$SWAP_STUB"
o3=$(HOME="$CT" MUSE_AUTH_PATH="$CT/auth.json" FLEET_MUSE_LOGIN_RECORD="$CT/.fleet/muse-login.json" FLEET_MUSE_BIN="$SWAP_STUB" bash "$FRESH" --check 2>&1)
[ $? -eq 0 ] && ok "probe succeeds on the initial snapshot" || bad "probe failed on initial snapshot: $o3"
o4=$(HOME="$CT" MUSE_AUTH_PATH="$CT/auth.json" FLEET_MUSE_LOGIN_RECORD="$CT/.fleet/muse-login.json" FLEET_MUSE_BIN=/bin/false bash "$FRESH" --check --max-age 60 2>&1); rc4=$?
[ $rc4 -ne 0 ] && grep -v -q "not re-probing" <<<"$o4" \
  && ok "a credential swapped during probe execution is not blessed by the resulting record" \
  || bad "swapped credential was blessed by probe-time replacement record" "rc=$rc4 out=$o4"
rm -rf "$CT"
printf 'PASS=%d FAIL=%d\n' "$PASS" "$FAIL"

[ "$FAIL" -eq 0 ]

#!/usr/bin/env bash
# tests/muse-live.sh — the LIVE Muse runs: the real CLI, the real subscription, one real turn per path.
#
# WHY THIS IS NOT tests/*.test.sh (fleet-muse, 2026-10-13). The hub's full gate runs every tests/*.test.sh, and a
# gate whose verdict depends on Meta's servers is a gate that goes red for reasons unrelated to the change under
# test — the "environmental red hides a real regression" pathology this fleet keeps filing beads about, plus two
# minutes of every landing spent on someone else's network. So the wire is pinned hermetically in
# tests/muse.test.sh against tests/lib/fake-muse-host.mjs, and the end-to-end runs live here, where they are run
# deliberately: before landing a Muse change, after a `muse` upgrade, and when someone asks "does it actually
# work?".
#
# It SKIPS LOUDLY when there is no CLI, and FAILS when there is one and it cannot answer: "not tested" and "works"
# must not look the same.
#
#   bash tests/muse-live.sh
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n      %s\n' "$1" "${2:-}"; }
skip() { SKIP=$((SKIP+1)); printf '  SKIP %s\n' "$1"; }
CLIENT="$HERE/bin/fleet-muse-msp"
REAL_HOME=${HOME:-/root}

if ! command -v muse >/dev/null 2>&1 && [ ! -x "$REAL_HOME/.local/bin/muse" ]; then
  skip "no muse CLI on this machine (nothing to test live)"
  printf 'PASS=%d FAIL=%d SKIP=%d\n' "$PASS" "$FAIL" "$SKIP"; exit 0
fi
export PATH="$REAL_HOME/.local/bin:$PATH"

# 1. the install/credential/probe path an operator actually runs
out=$(timeout 200 bash "$HERE/remote/muse.sh" check --probe 2>&1); rc=$?
[ $rc -eq 0 ] && ok "remote/muse.sh check --probe: $(echo "$out" | tail -1)" || bad "muse.sh check --probe failed" "$out"

# 2. the fleet's own client, direct over MSP
out=$(timeout 180 "$CLIENT" check 2>&1); rc=$?
[ $rc -eq 0 ] && ok "live MSP handshake: $out" || bad "live MSP handshake failed" "$out"
out=$(timeout 240 "$CLIENT" ask -t 200 --json "Reply with exactly: PONG" 2>&1)
echo "$out" | jq -e '.ok == true and (.answer | test("PONG"))' >/dev/null 2>&1 \
  && ok "live one-turn ask through bin/fleet-muse-msp" || bad "live ask failed" "$out"
# The same turn with the provider-qualified spelling: `ask` must normalise it to the bare id the host is keyed by
# (fleet-641m) — and this is the case that proves it against the REAL host, not just the stub.
out=$(timeout 240 "$CLIENT" ask -m muse-msp/muse-wonder-full-1.0 -t 200 --json "Reply with exactly: PONG" 2>&1)
echo "$out" | jq -e '.ok == true and (.answer | test("PONG"))' >/dev/null 2>&1 \
  && ok "live ask accepts the provider-qualified model id (muse-msp/...)" || bad "live ask with a qualified id failed" "$out"

# 3. the pi print path, the way a sub-agent or a print-mode run reaches the provider
if command -v pi >/dev/null 2>&1; then
  out=$(cd /tmp && timeout 240 pi --no-session -ns -nc -p --model muse-msp/muse-wonder-full-1.0 "Reply with exactly: PONG" 2>&1 | tail -2)
  grep -q PONG <<<"$out" && ok "live pi print path (muse-msp provider): $out" || bad "pi print path failed" "$out"
else
  skip "pi not on PATH"
fi

# 4. the pi SDK path (what an sdk-host lane uses). It resolves @earendil-works/pi-coding-agent from its own
#    directory, so it can only run where that dependency is installed: this checkout after \`npm ci\` in sdk-host,
#    or the deployed ~/fleet.
sdk_dir=""
[ -d "$HERE/sdk-host/node_modules" ] && sdk_dir="$HERE/sdk-host"
[ -z "$sdk_dir" ] && [ -d "$REAL_HOME/fleet/sdk-host/node_modules" ] && sdk_dir="$REAL_HOME/fleet/sdk-host"
if [ -n "$sdk_dir" ]; then
  probe_dir=$(mktemp -d)
  ln -sfn "$sdk_dir/node_modules" "$probe_dir/node_modules"
  cp "$HERE/sdk-host/muse-probe.mjs" "$probe_dir/"
  out=$(cd "$probe_dir" && timeout 240 node muse-probe.mjs --check 2>&1); rc=$?
  [ $rc -eq 0 ] && ok "live SDK path: $out" || bad "live SDK probe (--check) failed" "$out"
  out=$(cd "$probe_dir" && timeout 300 node muse-probe.mjs -d /tmp -p "Reply with exactly: PONG" 2>&1)
  grep -q PONG <<<"$out" && ok "live SDK turn (muse-msp through the pi SDK)" || bad "live SDK turn failed" "$out"
  rm -rf "$probe_dir"
else
  skip "sdk-host/node_modules not installed (npm ci in sdk-host) and $REAL_HOME/fleet/sdk-host has none"
fi

printf 'PASS=%d FAIL=%d SKIP=%d\n' "$PASS" "$FAIL" "$SKIP"
[ "$FAIL" -eq 0 ]

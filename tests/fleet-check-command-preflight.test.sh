#!/usr/bin/env bash
# fleet-6y3q: a foreign machine-global gate must fail BEFORE a cache read or worker.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
ROOT=$(mktemp -d); trap 'rm -rf "$ROOT"' EXIT
export HOME="$ROOT/home" FLEET_LANE=merger
unset FLEET_CHECK_CONF
mkdir -p "$HOME/.fleet/checks" "$HOME/bin" "$ROOT/repo/tools"
# A runnable command need not succeed when executed: these stubs deliberately fail.
# The preflight must resolve their PATH names without running any of them.
for bin in deno npm npx; do
  printf '#!/bin/sh\nexit 73\n' > "$HOME/bin/$bin"
  chmod +x "$HOME/bin/$bin"
done
# gendn's task EXISTS but its suite can fail: exit 2 must not mean unrunnable.
printf '#!/bin/sh\nexit 2\n' > "$HOME/bin/deno"
export PATH="$HOME/bin:$PATH"
repo="$ROOT/repo"; conf="$HOME/.fleet/check.conf"
git -C "$repo" init -q -b main
git -C "$repo" config user.name Tester
git -C "$repo" config user.email tester@example.invalid
printf '#!/bin/sh\nexit 0\n' > "$repo/tools/valid.sh"
chmod +x "$repo/tools/valid.sh"
git -C "$repo" add tools/valid.sh
git -C "$repo" -c core.hooksPath=/dev/null commit -q -m fixture
tree=$(git -C "$repo" rev-parse 'HEAD^{tree}')
sha=$(git -C "$repo" rev-parse --short HEAD)
PASS=0; FAIL=0
ok() { printf '  ok   %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  FAIL %s: %s\n' "$1" "$2"; FAIL=$((FAIL+1)); }
run() { (cd "$repo" && timeout -k 3 10 bash "$HERE/bin/fleet-check" "$@") 2>&1; }
seed() { local suffix=""; [ "$2" = fast ] && suffix=.fast
  # Positive cached-PASS controls need a live, same-repo producer identity.
  # The preflight test is about commands, not bypassing record ownership.
  jq -nc --arg tree "$tree" --arg sha "$sha" --arg cmd "$1" --arg kind "$2" --arg repo "$repo" \
    '{state:"PASS",tree:$tree,sha:$sha,cmd:$cmd,kind:$kind,lane:"fixture",at:"fixture",secs:0,log:"/dev/null",repo:$repo}' \
    > "$HOME/.fleet/checks/$tree$suffix.json"; }

printf "CHECK_CMD='bash tools/missing-full.sh'\n" > "$conf"
seed 'bash tools/missing-full.sh' full
out=$(run --full); rc=$?
[ "$rc" -eq 2 ] && [[ "$out" == *'tools/missing-full.sh'* ]] && [[ "$out" != *'PASS (cached)'* ]] \
  && ok 'bad global full command refused by name before cached PASS' || bad 'full refusal' "rc=$rc $out"
[ "$(jq -r .state "$HOME/.fleet/checks/$tree.json")" = PASS ] \
  && ok 'preflight did not overwrite cached record' || bad 'record mutated' ''
if compgen -G "$HOME/.fleet/checks/$tree.worker.*.sh" >/dev/null; then
  bad 'worker created' 'broken command dispatched'
else
  ok 'no worker created for broken full command'
fi

printf "CHECK_CMD='bash tools/valid.sh'\nCHECK_FAST_CMD='bash tools/missing-fast.sh'\n" > "$conf"
seed 'bash tools/missing-fast.sh' fast
out=$(run --fast); rc=$?
[ "$rc" -eq 2 ] && [[ "$out" == *'tools/missing-fast.sh'* ]] && [[ "$out" != *'PASS (cached)'* ]] \
  && ok 'bad global fast command refused before cached PASS' || bad 'fast refusal' "rc=$rc $out"

# A good interpreter script is not refused. The cached PASS prevents any suite run.
printf "CHECK_CMD='bash tools/valid.sh'\n" > "$conf"
seed 'bash tools/valid.sh' full
out=$(run --full); rc=$?
[ "$rc" -eq 0 ] && [[ "$out" == *'PASS (cached)'* ]] \
  && ok 'valid script serves exact-command cached PASS' || bad 'valid command' "rc=$rc $out"
# A valid task command can itself return exit 2; preflight must never run it.
printf "CHECK_CMD='deno task check'\nCHECK_FAST_CMD='deno task check:fast'\n" > "$conf"
seed 'deno task check' full
seed 'deno task check:fast' fast
for tier in --full --fast; do
  out=$(run "$tier"); rc=$?
  [ "$rc" -eq 0 ] && [[ "$out" == *'PASS (cached)'* ]] \
    && ok "gendn-style $tier command resolves despite task exit 2" || bad "gendn $tier" "rc=$rc $out"
done

# Even with a broken config, --status and --stop retain their independent semantics.
printf "CHECK_CMD='bash tools/missing-full.sh'\n" > "$conf"
out=$(run --status); rc=$?
[ "$rc" -eq 0 ] && [[ "$out" == *'"state":"PASS"'* ]] \
  && ok 'status remains readable with broken config' || bad 'status' "rc=$rc $out"
out=$(run --stop); rc=$?
[ "$rc" -eq 0 ] && [[ "$out" == *stopped* ]] \
  && ok 'stop remains available with broken config' || bad 'stop' "rc=$rc $out"

# The check is static: shell -c, env wrappers and a runnable binary are not executed.
out=$("$HOME/bin/deno" task check 2>&1); deno_rc=$?
[ "$deno_rc" -eq 2 ] && ok 'gendn-style runnable task may itself fail with exit 2' || bad 'deno fixture' "rc=$deno_rc $out"
for cmd in 'bash -c "echo ok"' 'bash -lc "npm test"' 'bash -ec "npm test"' \
  'env FLAG=yes bash -c "echo ok"' 'env -u FACTORY_TOOL_PINS python3 -m unittest discover -s tests -v' \
  'python3 -X dev -m pytest' 'deno task check && deno task check-routes' \
  'echo ok && printf done' '/usr/bin/env bash tools/valid.sh'; do
  out=$(python3 "$HERE/remote/check-command.py" "$repo" "$cmd" 2>&1); rc=$?
  [ "$rc" -eq 0 ] && ok "accepted runnable $cmd" || bad "runnable $cmd" "$out"
done
# The observed incident is a single bare interpreter invocation. Other shell
# forms MUST proceed unevaluated: failing open is the contract, not a missed test.
out=$(python3 "$HERE/remote/check-command.py" "$repo" 'sh tools/not-here.sh' 2>&1); rc=$?
[ "$rc" -eq 2 ] && [[ "$out" == *tools/not-here.sh* ]] \
  && ok 'bare sh missing script refused by name' || bad 'bare sh missing' "rc=$rc $out"
out=$(python3 "$HERE/remote/check-command.py" "$repo" 'tools/not-here.sh --flag' 2>&1); rc=$?
[ "$rc" -eq 2 ] && [[ "$out" == *tools/not-here.sh* ]] \
  && ok 'missing path-like command head refused' || bad 'path head missing' "rc=$rc $out"
for cmd in 'env FLAG=yes bash tools/not-here.sh' '/usr/bin/env bash tools/not-here.sh' \
  'echo x && bash tools/not-here.sh' 'bash -o pipefail tools/not-here.sh' \
  $'echo x\nbash tools/not-here.sh'; do
  out=$(python3 "$HERE/remote/check-command.py" "$repo" "$cmd" 2>&1); rc=$?
  [ "$rc" -eq 0 ] && ok 'compound/flagged/multiline command proceeds unevaluated' \
    || bad 'intentional miss over-refused' "rc=$rc $out"
done
# Snapshot of known-working fleet command SHAPES from the 2026-10-14 survey and
# docs/speed-measurements-2026-10-11.md. Rows without an exact recorded command
# are marked representative, not misreported as live config. No external VM state.
mkdir -p "$repo/remote"
for script in tools/gate.sh tools/fast-gate.sh remote/fast-gate.sh; do
  printf '#!/bin/sh\nexit 73\n' > "$repo/$script"
  chmod +x "$repo/$script"
done
while IFS='|' read -r producer cmd; do
  [ -n "$producer" ] || continue
  out=$(python3 "$HERE/remote/check-command.py" "$repo" "$cmd" 2>&1); rc=$?
  [ "$rc" -eq 0 ] && ok "survey $producer resolves (not executed)" || bad "survey $producer" "rc=$rc $out"
done <<'SURVEY'
full-rss (representative bare path)|tools/fast-gate.sh
web-uplift|npm run test:fast
ua-tracer (representative deno summary)|deno test
aifocus|bash tools/gate.sh
mwg-train (representative npm)|npm test
pi-chaos-relay|npm run test:fast
chrome-agent-platform|npm run build:production && npm run test:changed
idb-vector (representative bare path)|tools/fast-gate.sh
voicebox|npm run test:unit
learnings|npm run test:changed
agents-factory|python3 -m unittest discover -s tests -v
gendn full|deno task check && deno task check-routes && deno task test-fixtures
gendn fast|deno task check:fast
fleet-manager fast|bash remote/fast-gate.sh
SURVEY
# Explicit subprocess call pins the Python CLI entrypoint too (the coverage extractor
# cannot infer Python source reachability from a shell invocation alone).
if python3 - "$HERE" "$repo" <<'PY'
import subprocess
import sys
result = subprocess.run([sys.executable, "remote/check-command.py", sys.argv[2], "bash tools/valid.sh"],
                        cwd=sys.argv[1], capture_output=True, text=True, check=False)
assert result.returncode == 0, result.stderr
PY
then ok 'Python CLI resolves a valid script without executing it'; else bad 'Python CLI' 'unexpected refusal'; fi

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]

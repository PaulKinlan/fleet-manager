#!/usr/bin/env bash
# lane-record.mjs: a failed write to an AUTHORITATIVE lane record is reported, not swallowed (fleet-htlr).
#
# The defect: remote/lane-host.mjs wrote <lane>.model and state.json inside `try { ... } catch {}` with an EMPTY
# catch, three times, while its own comment calls those two files authoritative. A failed write left the record
# disagreeing with the model the lane was running and the next start resumed on a stale one, silently.
#
# HOW THIS TEST FAILED ONCE (kept at the top because it is the reason for the shape of section 2): the probe was
# generated with `import { ... } from process.env.MOD`, which is INVALID JavaScript - a dynamic specifier must be
# `await import(...)`. Node exited on the syntax error, the probe produced nothing, the assertion loop ran in a
# PIPELINE subshell so its `bad` calls never reached the counters, and the suite reported "7 checks, 0 failed"
# while never once driving the module. It was caught by an independent reviewer, not by the test. So: the probe
# must PROVE it ran, the assertions are counted in the MAIN shell, and section 4 breaks the module on purpose and
# requires this test to notice.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
MOD="${LANE_RECORD_MOD:-$HERE/remote/lane-record.mjs}"   # seam: lets section 4 point this test at a mutant
HOST="$HERE/remote/lane-host.mjs"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; }

command -v node >/dev/null 2>&1 || { bad "node is available" "lane-host.mjs is a node script; without node this test cannot run"; echo; echo "lane-record: $((pass+fail)) checks, $fail failed"; exit 1; }

echo "1. both files parse"
node --check "$MOD" 2>"$TMP/e1" && ok "1a lane-record.mjs parses" || bad "1a syntax" "$(cat "$TMP/e1")"
node --check "$HOST" 2>"$TMP/e2" && ok "1b lane-host.mjs still parses after the rewiring" || bad "1b syntax" "$(cat "$TMP/e2")"

echo "2. the writers do what they say - this section RUNS the module"
cat > "$TMP/probe.mjs" <<'JS'
const mod = await import(process.env.MOD);        // await import: a bare `from` here does not accept a path
import { readFileSync, existsSync } from "node:fs";
import { join } from "node:path";
const d = process.env.DIR, said = [], log = (m) => said.push(m);
const out = {
  okPointer: mod.writePointer(d, "imp-x", "zai/glm-5.3", log),
  pointerFile: existsSync(join(d, "imp-x.model")) ? readFileSync(join(d, "imp-x.model"), "utf8") : null,
  badPointer: mod.writePointer("/nonexistent-dir-xyz", "imp-x", "zai/glm-5.3", log),
  badPointerSaid: said.slice(),
  okState: mod.writeStateAtomic(join(d, "state.json"), { model: "a/b" }, log),
  stateFile: existsSync(join(d, "state.json")) ? readFileSync(join(d, "state.json"), "utf8") : null,
  badState: mod.writeStateAtomic("/nonexistent-dir-xyz/state.json", { x: 1 }, log),
  saidAfterState: said.slice(),
  silent: mod.writePointer("/nonexistent-dir-xyz", "imp-y", "a/b"),   // no logger supplied at all
  exports: Object.keys(mod).sort().join(","),
};

// Atomicity test (fleet-60t4 item 1)
const atomicFile = join(d, "state-atomic.json");
const { writeFileSync, mkdirSync, rmdirSync } = await import("node:fs");
writeFileSync(atomicFile, JSON.stringify({ original: true }));
mkdirSync(`${atomicFile}.tmp`);
out.atomicFail = mod.writeStateAtomic(atomicFile, { original: false }, log);
out.atomicSurvived = existsSync(atomicFile) && readFileSync(atomicFile, "utf8") === JSON.stringify({ original: true });

// Coalescing test (fleet-60t4 item 3)
const logsBefore = said.length;
mod.writeStateAtomic(atomicFile, { original: false }, log);
mod.writeStateAtomic(atomicFile, { original: false }, log);
out.coalesced = said.length === logsBefore;
rmdirSync(`${atomicFile}.tmp`);
out.atomicRecovered = mod.writeStateAtomic(atomicFile, { recovered: true }, log);
out.recoveryLogged = said.slice(logsBefore).some((m) => m.includes("recovered writing"));

process.stdout.write(JSON.stringify(out));
JS
MOD="file://$MOD" DIR="$TMP" timeout -k 30 120 node "$TMP/probe.mjs" > "$TMP/out.json" 2>"$TMP/err"; prc=$?
if [ "$prc" != 0 ] || ! jq -e . "$TMP/out.json" >/dev/null 2>&1; then
  bad "the probe RAN and produced parseable results" "exit=$prc stderr=$(head -1 "$TMP/err") out=$(head -c 100 "$TMP/out.json"). A probe that does not run reports ZERO failures, which is exactly how this test passed while testing nothing."
else
  ok "2a the probe ran against $MOD and produced parseable results"
  cat > "$TMP/check.mjs" <<'JS'
import { readFileSync } from "node:fs";
const o = JSON.parse(readFileSync(process.argv[2], "utf8"));
const c = (name, cond, detail) => console.log(`${cond ? "ok" : "no"}\t${name}\t${detail || ""}`);
c("2b both writers are exported", o.exports === "writePointer,writeStateAtomic", o.exports);
c("2c a successful pointer write returns true", o.okPointer === true, "");
c("2d and writes the model with a trailing newline", o.pointerFile === "zai/glm-5.3\n", JSON.stringify(o.pointerFile));
c("2e a FAILED pointer write returns false rather than throwing", o.badPointer === false, "");
c("2f and it LOGS the failure, naming the lane", (o.badPointerSaid || []).some((m) => m.includes("imp-x.model")), (o.badPointerSaid || []).join(" | ").slice(0, 150));
c("2g and the message says the consequence - the pointer is STALE", (o.badPointerSaid || []).some((m) => /STALE/.test(m)), "");
c("2h the state write is atomic and round-trips", o.okState === true && o.stateFile === JSON.stringify({ model: "a/b" }), JSON.stringify(o.stateFile));
c("2i a FAILED state write returns false", o.badState === false, "");
c("2j and it LOGS, naming the file", (o.saidAfterState || []).some((m) => m.includes("state.json")), (o.saidAfterState || []).join(" | ").slice(0, 150));
c("2k a missing logger is a no-op, not a crash", o.silent === false, "");
c("2m writeStateAtomic is staged and atomic: fails when .tmp cannot be created and leaves target intact", o.atomicFail === false && o.atomicSurvived === true, "");
c("2n repeated state write failures coalesce into a single log entry", o.coalesced === true, "");
c("2o recovery after state write failures is reported", o.atomicRecovered === true && o.recoveryLogged === true, "");
JS
  node "$TMP/check.mjs" "$TMP/out.json" > "$TMP/asserts.txt" 2>"$TMP/aerr"; arc=$?
  if [ "$arc" != 0 ]; then
    bad "the assertions ran" "exit=$arc $(head -1 "$TMP/aerr")"
  else
    while IFS=$'\t' read -r v n d; do
      if [ "$v" = ok ]; then ok "$n"; else bad "$n" "$d"; fi
    done < "$TMP/asserts.txt"
    n_assert=$(grep -c . "$TMP/asserts.txt" || true)
    [ "${n_assert:-0}" -ge 10 ] && ok "2l all $n_assert assertions were produced and counted" \
      || bad "the probe produced its full set of assertions" "only ${n_assert:-0} - anything below 10 means assertions were lost, which is how a broken probe looks like a pass"
  fi
fi

echo "3. the rewiring: the swallowed writes are gone from lane-host.mjs"
[ "$(grep -c 'writePointer(LD, lane' "$HOST")" = 2 ] && ok "3a both pointer writes go through the reporting writer" || bad "3a pointer call sites" "$(grep -n 'writePointer' "$HOST")"
[ "$(grep -c 'writeStateAtomic(STATE, state, log)' "$HOST")" = 1 ] && ok "3b and so does saveState" || bad "3b saveState" "$(grep -n 'saveState =' "$HOST")"
grep -q "from './lane-record.mjs'" "$HOST" && ok "3c lane-host imports the writers" || bad "3c import" "$(grep -n 'lane-record' "$HOST")"
# The defect was an EMPTY catch on a RECORD WRITE. Other empty catches are deliberate and out of scope (killing a
# process, unlinking a socket, log rotation), so this names the pointer write; `state.model` is excluded because
# the per-turn append is its own bead (fleet-bbj2).
strays=$(grep -nE 'catch \{\}' "$HOST" | grep -E '\.model' | grep -v 'state\.model' || true)
[ -z "$strays" ] && ok "3d no pointer write is wrapped in an empty catch" || bad "3d a record write is still swallowed" "$strays"
[ "$(grep -c 'writeFileSync(join(LD' "$HOST")" = 0 ] && ok "3e and no raw pointer write is left outside the module" || bad "3e raw pointer write" "$(grep -n 'writeFileSync(join(LD' "$HOST")"
# A failed report to an event log in the SAME directory as the authoritative files is a report to nobody, so log()
# must fall back to stderr (review P1).
grep -q 'process.stderr.write' "$HOST" && ok "3f log() falls back to stderr when the event log cannot be written" || bad "3f no stderr fallback in log()" "$(sed -n '/^function log(/,/^}/p' "$HOST")"

# 3g: live execution of stderr fallback (fleet-60t4 item 2)
FAKE_HOME="$TMP/fake_home"
mkdir -p "$FAKE_HOME/.fleet/lanes" "$TMP/bin"
cat << 'PI' > "$TMP/bin/pi"
#!/bin/sh
exit 0
PI
chmod +x "$TMP/bin/pi"
mkdir -p "$FAKE_HOME/.fleet/lanes/stderr-test.events.log"
env -i HOME="$FAKE_HOME" PATH="$TMP/bin:/bin:/usr/bin" timeout 15 node "$HOST" stderr-test -- --model zai/glm-5.3 >"$TMP/host.out" 2>"$TMP/host.err" || true
grep -q 'stderr-test.events.log' "$TMP/host.err" && ok "3g1 failed event log append names the failed path on stderr" || bad "3g1 failed path on stderr" "$(cat "$TMP/host.err")"
grep -q 'could not append to' "$TMP/host.err" && ok "3g2 failed event log append explains failure on stderr" || bad "3g2 failure explanation on stderr" "$(cat "$TMP/host.err")"
grep -q 'lane stderr-test started' "$TMP/host.err" && ok "3g3 original message is delivered to stderr fallback" || bad "3g3 original message on stderr" "$(cat "$TMP/host.err")"
grep -q 'pi exited' "$TMP/host.err" && ok "3g4 cleanupAndExit runs and reports exit on stderr" || bad "3g4 exit message on stderr" "$(cat "$TMP/host.err")"

echo "4. negative controls: mutants of the module that this test MUST catch"
if [ -n "${LANE_RECORD_MOD:-}" ]; then
  echo "  (skipped: LANE_RECORD_MOD is set, so this is already a control run)"
else
  mutant() {  # <name> <sed-script> <what it breaks>
    local name=$1 script=$2 what=$3 out
    sed "$script" "$MOD" > "$TMP/mut-$name.mjs" 2>/dev/null
    if ! [ -s "$TMP/mut-$name.mjs" ] || cmp -s "$MOD" "$TMP/mut-$name.mjs"; then
      bad "the $name mutant changed the module" "the mutation did NOT apply (script: $script) - a control that mutates nothing is vacuous"
      return
    fi
    out=$(LANE_RECORD_MOD="$TMP/mut-$name.mjs" bash "$0" 2>&1 | grep -oE '[0-9]+ failed' | tail -1)
    case ${out:-none} in
      0|none) bad "this test CATCHES $name" "$what - measured ${out:-no result}, so the suite passed a module with this fault: the test cannot fail and is worthless" ;;
      *)      ok "this test catches $name: $out - $what" ;;
    esac
  }
  mutant no-false-return 's/^    return false;$/    return true;/' "a failed write reporting success"
  mutant no-log          's/[[:space:]]*log(`\\u2716/    void(`\\u2716/' "a failed write reporting nothing"
  mutant wrong-value     's/`${value}\\n`/`${value}X\\n`/'              "a write that stores the wrong bytes"
  mutant direct-write    's/writeFileSync(`${STATE}.tmp`/writeFileSync(STATE/' "a state write that bypasses tmp and writes directly"
fi

echo
echo "lane-record: $((pass+fail)) checks, $fail failed"
[ "$fail" -eq 0 ]

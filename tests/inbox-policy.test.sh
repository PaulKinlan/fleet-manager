#!/usr/bin/env bash
# inbox-policy.test.sh - the inbox decides who may wake a lane (inbox/policy.mjs) and files fleet
# defects without waking anyone (inbox/defect.mjs, bin/fleet-defect). Hermetic: throwaway HOME,
# stub lane socket, stub bd ops.
set -euo pipefail
cd "$(dirname "$0")/.."
passes=0; fails=0
pass() { echo "  ok   $1"; passes=$((passes+1)); }
fail() { echo "  FAIL $1"; fails=$((fails+1)); }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$3', got '$2')"; fi; }

T=$(mktemp -d /tmp/fleet-policy-test-XXXXXX)
PIDS=()
trap 'for p in "${PIDS[@]:-}"; do kill -9 "$p" 2>/dev/null || true; done; rm -rf "$T"' EXIT

echo "1. classify(): who wakes, who waits"
out=$(node --input-type=module -e '
import { classify, clip, looksLikeDiff, limitFor } from "./inbox/policy.mjs";
const ctx = { vm: "hub", hub: "hub", localDigestTo: new Set(["coord"]), taggedPerHour: 2, taggedLog: new Map(), now: 1e12 };
const c = (m) => classify({ to: "coord", ...m }, ctx).action;
const r = {};
r.operator = c({ from_vm: "operator", text: "x" });
r.gate = c({ from_vm: "hub", from_lane: "gate", text: "x" });
r.localUntagged = c({ from_vm: "hub", from_lane: "imp-a", text: "STATE: all fine" });
r.localToImp = classify({ from_vm: "hub", from_lane: "coord", to: "imp-a", text: "go" }, ctx).action;
r.remoteUntagged = c({ from_vm: "proj", from_lane: "coord", text: "status report" });
r.tag1 = c({ from_vm: "proj", from_lane: "coord", text: "[blocked] need a key" });
r.tag2 = c({ from_vm: "proj", from_lane: "coord", text: "[landed] x" });
r.tag3 = c({ from_vm: "proj", from_lane: "coord", text: "[done] y" });
r.diffRemote = c({ from_vm: "proj", from_lane: "coord", text: "please apply\ndiff --git a/bin/fleet-check b/bin/fleet-check\n" });
r.diffLocal = c({ from_vm: "hub", from_lane: "imp-a", text: "[done]\n--- a/x\n+++ b/x\n" });
r.hunk = looksLikeDiff("@@ -1,3 +1,4 @@\n x");
r.prose = looksLikeDiff("--- a note\nnot a diff");
r.clipShort = clip("short", 10, () => "P");
r.clipLong = clip("x".repeat(50), 10, () => "/p/full.txt");
r.limitLane = limitFor({ from_vm: "proj", from_lane: "coord" }, { laneMax: 800, automatedMax: 1500 });
r.limitGate = limitFor({ from_vm: "hub", from_lane: "gate" }, { laneMax: 800, automatedMax: 1500 });
r.limitOperator = String(limitFor({ from_vm: "operator" }, { laneMax: 800, automatedMax: 1500 }));
const lean = { ...ctx, lean: true, taggedLog: new Map() };
r.leanImpToImp = classify({ from_vm: "hub", from_lane: "gh-1", to: "gh-2", text: "[blocked] your PR conflicts" }, lean).action;
r.leanImpToCoordUntagged = classify({ from_vm: "hub", from_lane: "gh-1", to: "coord", text: "progress: 50%" }, lean).action;
r.leanImpToCoordTagged = classify({ from_vm: "hub", from_lane: "gh-1", to: "coord", text: "[blocked] no key" }, lean).action;
r.leanCoordToImp = classify({ from_vm: "hub", from_lane: "coord", to: "gh-1", text: "answer" }, lean).action;
r.leanDispatch = classify({ from_vm: "hub", from_lane: "dispatch", to: "gh-1", text: "[review] x" }, lean).action;
console.log(JSON.stringify(r));')
j() { echo "$out" | jq -r "$1"; }
check "1q lean: a lane cannot message another lane" "$(j .leanImpToImp)" reject
check "1r lean: untagged report to coord is refused" "$(j .leanImpToCoordUntagged)" reject
check "1s lean: a tagged escalation to coord goes live" "$(j .leanImpToCoordTagged)" live
check "1t lean: coord may answer a lane" "$(j .leanCoordToImp)" live
check "1u lean: the dispatcher is automated" "$(j .leanDispatch)" live
check "1a operator is always live" "$(j .operator)" live
check "1b automated senders (gate) are live" "$(j .gate)" live
check "1c a VM's own lane writing to coord untagged is digested" "$(j .localUntagged)" digest
check "1d coord's own instruction to its implementer stays live" "$(j .localToImp)" live
check "1e untagged cross-VM report is digested" "$(j .remoteUntagged)" digest
check "1f a wake tag goes live" "$(j .tag1)" live
check "1g second tag within the hour goes live (limit 2)" "$(j .tag2)" live
check "1h third tag in the hour is digested (rate limit)" "$(j .tag3)" digest
check "1i a cross-VM diff is rejected" "$(j .diffRemote)" reject
check "1j a local diff is not rejected" "$(j .diffLocal)" live
check "1k a bare hunk header counts as a diff" "$(j .hunk)" true
check "1l prose with a dash line is not a diff" "$(j .prose)" false
check "1m short text is not clipped" "$(j .clipShort)" short
echo "$out" | jq -e '.clipLong | startswith("xxxxxxxxxx\n[...clipped: 50 bytes") and contains("/p/full.txt")' >/dev/null \
  && pass "1n long text keeps its head and names the full body" || fail "1n clip: $(j .clipLong)"
check "1o lane limit" "$(j .limitLane)" 800
check "1p automated limit" "$(j .limitGate)" 1500
check "1q operator is never clipped" "$(j .limitOperator)" Infinity

echo "2. fileDefect(): one bead per defect, +1 on repeats, rate-limited"
out=$(INDEX="$T/defects.json" node --input-type=module -e '
import { fileDefect, defectKey } from "./inbox/defect.mjs";
const calls = []; let n = 0; const status = {};
const deps = { db: "fleet", indexPath: process.env.INDEX, perReporterPerDay: 3, now: 1e12,
  op: async (o, actor) => { calls.push({ ...o, actor }); if (o.op === "create") { const id = `fleet-t${++n}`; status[id] = "open"; return { ok: true, id }; } return { ok: true, id: o.id }; },
  show: async (db, id) => ({ issue: { id, status: status[id] } }) };
const r = {};
r.a = await fileDefect({ title: "fleet-check ignores X", where: "bin/fleet-check:12", reporter: "p-coord" }, deps);
r.b = await fileDefect({ title: "different words", where: "bin/fleet-check:12", reporter: "q-imp" }, deps);
status["fleet-t1"] = "closed";
r.c = await fileDefect({ title: "again after close", where: "bin/fleet-check:12", reporter: "q-imp" }, deps);
r.d = await fileDefect({ title: "  ", reporter: "q-imp" }, deps);
r.e = await fileDefect({ title: "fourth", reporter: "q-imp" }, deps);
r.f = await fileDefect({ title: "fifth", reporter: "q-imp" }, deps);
r.calls = calls; r.keyEq = defectKey({ where: "bin/fleet-check:12", title: "a" }) === defectKey({ where: "BIN/fleet-check:12", title: "b" });
console.log(JSON.stringify(r));')
check "2a a new defect creates a bead" "$(j '.a.id + " " + (.a.duplicate|tostring)')" "fleet-t1 false"
check "2b the bead is labelled fleet-defect, filed as the reporter" "$(j '.calls[0].labels + " " + .calls[0].actor')" "fleet-defect p-coord"
check "2c the same file:line from another lane is a +1 comment, not a bead" "$(j '.b.id + " " + (.b.duplicate|tostring) + " " + .calls[1].op')" "fleet-t1 true comment"
check "2d once the bead is closed, a new report opens a new bead" "$(j '.c.id')" "fleet-t2"
check "2e an empty title is refused" "$(j '.d.status')" 400
check "2f the per-reporter daily limit refuses the overflow" "$(j '.f.status')" 429
check "2g the key ignores the title and case when a location is given" "$(j .keyEq)" true

echo "3. the running inbox"
PORT=17796; H="$T/home"; mkdir -p "$H/.fleet/lanes" "$H/fleet"; cp fleet.conf "$H/fleet/"
touch "$H/.fleet/lanes/coord.conf"; LOGF="$T/delivered.log"; : > "$LOGF"
node --input-type=module -e '
import net from "node:net"; import { appendFileSync } from "node:fs";
net.createServer((c) => { let b = ""; c.on("data", (d) => { b += d; while (b.includes("\n")) { const l = b.slice(0, b.indexOf("\n")); b = b.slice(b.indexOf("\n") + 1);
  appendFileSync(process.argv[2], l + "\n"); c.write(JSON.stringify({ ok: true }) + "\n"); } }); }).listen(process.argv[1], () => console.log("READY"));
' "$H/.fleet/lanes/coord.sock" "$LOGF" > "$T/sock.out" 2>&1 & PIDS+=($!)
FLEET_LIVE_MAX=100 FLEET_INBOX_PORT=$PORT HOME="$H" FLEET_VM=proj FLEET_HUB=hub node inbox/server.mjs > "$T/inbox.out" 2>&1 & PIDS+=($!)
for _ in $(seq 1 100); do curl -s "http://127.0.0.1:$PORT/pending" >/dev/null 2>&1 && grep -q READY "$T/sock.out" && break; sleep 0.1; done
post() { curl -sS -o "$T/resp.json" -w '%{http_code}' -X POST "http://127.0.0.1:$PORT$1" -H 'content-type: application/json' "${@:3}" -d "$2"; }
code=$(post /msg '{"to":"coord","from_lane":"imp-a","text":"just a status note"}')
check "3a untagged local note to coord is accepted" "$code" 202
check "3b ... and digested, not delivered" "$(jq -r .digested "$T/resp.json")" true
long="[blocked] $(printf '0123456789%.0s' $(seq 1 30))"
code=$(post /msg "$(jq -nc --arg t "$long" '{to:"coord",from_lane:"imp-a",text:$t}')")
for _ in $(seq 1 50); do [ -s "$LOGF" ] && break; sleep 0.1; done
check "3c a tagged note is delivered now" "$(jq -r .delivered "$T/resp.json")" true
msg=$(head -1 "$LOGF" | jq -r .message)
case "$msg" in *"[...clipped: 310 bytes"*) pass "3d the long tagged note reaches the lane clipped";; *) fail "3d not clipped: ${msg:0:200}";; esac
f=$(ls "$H/.fleet/spool/bodies/" 2>/dev/null | head -1)
[ -n "$f" ] && [ "$(wc -c < "$H/.fleet/spool/bodies/$f")" -eq 310 ] && pass "3e the full text is kept on disk" || fail "3e no full body saved"
code=$(post /msg '{"to":"coord","from_lane":"coord","text":"apply this\ndiff --git a/bin/fleet-check b/bin/fleet-check"}' -H 'X-Exedev-Source-Vm: other')
check "3f a cross-VM diff is refused with 422" "$code" 422
jq -r .error "$T/resp.json" | grep -q "fleet-defect" && pass "3g ... and the refusal says to use fleet-defect" || fail "3g refusal text: $(cat "$T/resp.json")"
code=$(post /defect '{"title":"x"}')
check "3h /defect is only served by the hub" "$code" 404

echo "inbox policy: $passes passed, $fails failed"
[ "$fails" -eq 0 ]

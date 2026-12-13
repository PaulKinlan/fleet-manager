#!/usr/bin/env bash
# Usage archive (dashboard/usage-archive.mjs): the token history of VMs that have been deleted.
# Hermetic: throwaway snapshot files, no network, no hub. WHY this exists: token counts lived on the VM
# that produced them, so `fleet rm` used to delete the history too (Paul, 2026-11-23). The archive is
# the only copy, so the merge rules are worth pinning: never double-count a live VM, prefer the later
# (larger) capture of the same hour, and keep the chart series in the same shape as live /usage.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
D="$T/archive"; mkdir -p "$D"
fails=0; n=0; pass() { n=$((n+1)); printf '  ok   %s\n' "$1"; }; fail() { n=$((n+1)); fails=$((fails+1)); printf '  FAIL %s\n' "$1"; }

# Two captures of the same hour for the same lane: the later one has more tokens, so it must win.
H=1791072000000
cat > "$D/2026-10-15-all-time.json" <<J
{"at": 1792049718102, "range": "all", "bucket": "day",
 "rows": [[$H, "gone-vm", "coord", "deepseek/deepseek-flash", 1, 100, 10, 0, 0, 0.01],
          [$H, "kept-vm", "coord", "deepseek/deepseek-flash", 5, 500, 50, 0, 0, 0.5]]}
J
cat > "$D/2026-10-25-7d.json" <<J
{"at": 1792956427111, "range": "7d", "bucket": "hour",
 "rows": [[$H, "gone-vm", "coord", "deepseek/deepseek-flash", 3, 400, 40, 0, 0, 0.04],
          [$H, "gone-vm", "imp-a", "zai/glm-5.3-flash", 2, 20, 2, 30, 0, 0]]}
J
echo '{not json' > "$D/broken.json"                  # a corrupt snapshot must not sink the rest
echo '{"rows": "not a list"}' > "$D/badrows.json"      # ...nor a well-formed file with junk rows

out=$(H="$H" D="$D" node --input-type=module -e '
import * as A from "'"$ROOT"'/dashboard/usage-archive.mjs";
import assert from "node:assert/strict";
const a = A.load(process.env.D);
assert.equal(a.sources.length, 4, "four sources listed");
assert.ok(a.sources.find((s) => s.file === "broken.json").error, "the corrupt file is reported, not thrown");
assert.equal(a.sources.find((s) => s.file === "badrows.json").rows, 0, "junk rows are dropped");
assert.equal(a.rows.length, 3, "deduped to 3 rows: one per hour/lane/model");
const coord = a.rows.find((r) => r[1] === "gone-vm" && r[2] === "coord");
assert.deepEqual(coord.slice(4), [3, 400, 40, 0, 0, 0.04], "the later, larger capture of an hour wins");
assert.equal(a.rows[0][0] <= a.rows[1][0], true, "rows come back in time order");

const del = A.forDeletedVms(a, ["kept-vm"]);
assert.equal(del.length, 2, "a live VM is dropped: its own rollup is already all-time");
assert.ok(del.every((r) => r[1] === "gone-vm"), "only deleted VMs remain");

const cov = A.coverage(del);
assert.equal(cov[0].vm, "gone-vm");
assert.equal(cov[0].tokens, 400 + 40 + 20 + 2 + 30, "all four token kinds, both lanes");
assert.equal(cov[0].rows, 2);

const s = A.series(del, { bucketMs: 86400e3 });
assert.equal(s.length, 1);
assert.equal(s[0].series[0].tokens, cov[0].tokens, "series totals match coverage");
assert.deepEqual(s[0].series[0].byModel, { "deepseek/deepseek-flash": 440, "zai/glm-5.3-flash": 52 });
const H = Number(process.env.H);
assert.equal(A.series(del, { since: H + 90000e3, bucketMs: 3600e3 }).length, 0, "since filters the series");
assert.deepEqual(A.load(process.env.D + "/nope").rows, [], "a missing archive dir is empty, not fatal");
console.log("module ok");
' 2>&1) && pass "load / dedupe / forDeletedVms / coverage / series" || { fail "module assertions"; sed 's/^/       /' <<<"$out"; }

# The CLI folds a dashboard cache file (which wraps the response in {at,data}) into the archive, and is
# idempotent: adding the same capture twice must not double the numbers.
cat > "$T/cache.json" <<J
{"at": 1794000000000, "data": {"at": "2026-11-06T00:00:00.000Z", "range": "24h", "bucket": "hour",
 "rows": [[1793913600000, "other-gone", "merger", "qwen/qwen3-max", 1, 7, 3, 0, 0, 0.001]]}}
J
mkdir -p "$T/out"
node "$ROOT/dashboard/usage-archive.mjs" add "$T/cache.json" "$T/out" >/dev/null 2>&1 && pass "add writes a snapshot" || fail "add failed"
node "$ROOT/dashboard/usage-archive.mjs" add "$T/cache.json" "$T/out" >/dev/null 2>&1
if D="$T/out" node --input-type=module -e '
import * as A from "'"$ROOT"'/dashboard/usage-archive.mjs";
import assert from "node:assert/strict";
const a = A.load(process.env.D);
assert.equal(a.rows.length, 1, "re-adding the same capture stays one row");
assert.equal(a.rows[0][4], 1, "and does not double the request count");
assert.equal(A.coverage(A.forDeletedVms(a, [])).length, 1);
' 2>&1; then pass "add is idempotent (merged, not appended twice)"; else fail "add is not idempotent"; fi

grep -q 'archive/usage' "$ROOT/dashboard/server.mjs" && pass "server reads the archive" || fail "server does not reference archive/usage"
for ep in 'archived: { vms: archive.coverage' 'archive.series(arch.rows'; do
  grep -qF "$ep" "$ROOT/dashboard/server.mjs" && pass "server: ${ep}" || fail "server missing ${ep}"
done
node --check "$ROOT/dashboard/usage-archive.mjs" && pass "node --check usage-archive.mjs" || fail "syntax"

if [ -d "$ROOT/archive/usage" ]; then
  snaps=$(ls "$ROOT/archive/usage"/*.json 2>/dev/null | wc -l | tr -d ' ')
  pass "archive/usage/ present ($snaps local snapshot(s))"
fi

echo "usage-archive: $((n-fails))/$n"
[ $fails -eq 0 ]

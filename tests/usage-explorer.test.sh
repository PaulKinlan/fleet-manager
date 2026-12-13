#!/usr/bin/env bash
# Usage explorer: the per-VM rollup (inbox/rollup.mjs) and the dashboard's pure aggregation
# (dashboard/usage-explorer.mjs). Hermetic: a throwaway HOME with fake pi session files.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/.pi/agent/sessions/x" "$T/.fleet"
S="$T/.pi/agent/sessions/x/s1.jsonl"
cat > "$S" <<'J'
{"type":"session","version":3,"id":"s1"}
{"type":"message","timestamp":"2026-10-14T10:05:00Z","message":{"role":"system","content":"","addendum":"# Fleet lane: vm1-imp-abc (role: implementer)"}}
{"type":"message","timestamp":"2026-10-14T10:06:00Z","message":{"role":"assistant","provider":"deepseek","model":"flash","usage":{"input":10,"output":5,"cacheRead":100,"cacheWrite":0,"cost":{"total":0.5}}}}
{"type":"message","timestamp":"2026-10-14T11:06:00Z","message":{"role":"assistant","provider":"deepseek","model":"flash","usage":{"input":1,"output":1,"cacheRead":0,"cacheWrite":0,"cost":{"total":0.25}}}}
J
HOME="$T" node --input-type=module -e "
import { rollup } from '$ROOT/inbox/rollup.mjs';
import * as U from '$ROOT/dashboard/usage-explorer.mjs';
import assert from 'node:assert/strict';
const h = await rollup({ since: 0, bucket: 'hour', vm: 'vm1' });
assert.equal(h.rows.length, 2, 'two hourly rows');
assert.equal(h.rows[0][1], 'vm1-imp-abc', 'lane recovered from the Fleet lane header');
const d = await rollup({ since: 0, bucket: 'day', vm: 'vm1' });
assert.deepEqual(d.rows[0].slice(2), ['deepseek/flash', 2, 11, 6, 100, 0, 0.75]);
const rows = d.rows.map((r) => [r[0], 'vm1', r[1].slice(4), ...r.slice(2)]);
const a = U.aggregate(rows, { bucket: 'month', group: 'role', metric: 'tokens' });
assert.equal(a.groups[0].key, 'implementer'); assert.equal(a.grand, 117);
assert.equal(U.aggregate(rows, { bucket: 'total', filter: { model: 'zai/x' } }).groups.length, 0, 'filter excludes');
console.log('ok usage-explorer');
"
test -s "$T/.fleet/usage-rollup.json" && echo "ok rollup persisted"

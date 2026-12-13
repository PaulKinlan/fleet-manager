#!/usr/bin/env bash
# tests/fleet-worker.test.sh — Hermetic tests for Phase 3B (fleetd/db.mjs vms/cooldowns/gh_cache,
# fleetd/github-sync.mjs ETag 304 caching, and fleetd/worker.mjs telemetry & cooldown sync).
set -euo pipefail
REPO=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

node --input-type=module - "$REPO" "$TMP" <<'NODE'
import assert from "node:assert/strict";
import { writeFileSync, readFileSync } from "node:fs";
import { join } from "node:path";

const [REPO, TMP] = process.argv.slice(2);
const { openFleetDb } = await import(`file://${REPO}/fleetd/db.mjs`);
const { fetchGitHubCached } = await import(`file://${REPO}/fleetd/github-sync.mjs`);
const { collectHostTelemetry, syncCooldowns } = await import(`file://${REPO}/fleetd/worker.mjs`);

// 1. SQLite vms heartbeat upsert + listVms
const db = openFleetDb(join(TMP, "fleetd.sqlite"));
const hb1 = db.upsertVmHeartbeat({
  vm: "demo-app",
  repo: "acme/demo-app",
  pool: "pool-1",
  vcpus: 4,
  memMb: 8192,
  status: "online",
  hold: { mode: "off" },
  load1: 0.75,
  stealPct: 1.5,
  diskPct: 42,
});
assert.equal(hb1.vm, "demo-app");
assert.equal(hb1.vcpus, 4);

// Update heartbeat without repo keeps existing repo
db.upsertVmHeartbeat({ vm: "demo-app", vcpus: 8, memMb: 16384, load1: 1.25 });
const vms = db.listVms();
assert.equal(vms.length, 1);
assert.equal(vms[0].repo, "acme/demo-app");
assert.equal(vms[0].vcpus, 8);
assert.equal(vms[0].hold.mode, "off");

// 2. Provider cooldowns: monotonic horizon extension & expiry filtering
const future1 = new Date(Date.now() + 30 * 60e3).toISOString();
const future2 = new Date(Date.now() + 90 * 60e3).toISOString();
const past = new Date(Date.now() - 60e3).toISOString();

db.setProviderCooldown({ provider: "Anthropic", untilIso: future1, reason: "429", reportedByVm: "vm-a" });
db.setProviderCooldown({ provider: "anthropic", untilIso: future2, reason: "429-extended", reportedByVm: "vm-b" });
db.setProviderCooldown({ provider: "expired-prov", untilIso: past, reason: "old", reportedByVm: "vm-c" });

const activeCds = db.getActiveCooldowns();
assert.equal(activeCds.length, 1);
assert.equal(activeCds[0].provider, "anthropic");
assert.equal(activeCds[0].until_iso, future2);

// 3. GitHub ETag conditional sync (200 -> cache write, 304 -> cache hit with If-None-Match)
const seenHeaders = [];
let callCount = 0;
const fakeFetch = async (url, init) => {
  callCount++;
  seenHeaders.push(init.headers);
  if (callCount === 1) {
    return {
      status: 200,
      ok: true,
      headers: new Map([["etag", 'W/"abc123"']]),
      json: async () => [{ number: 101, title: "Feature slice" }],
    };
  }
  assert.equal(init.headers["if-none-match"], 'W/"abc123"');
  return { status: 304, ok: false, headers: new Map(), json: async () => { throw new Error("should not parse 304"); } };
};

const r1 = await fetchGitHubCached({ db, repo: "acme/demo-app", endpoint: "/pulls", token: "tok", fetchImpl: fakeFetch });
assert.equal(r1.status, 200);
assert.equal(r1.cached, false);
assert.equal(r1.data[0].number, 101);

const r2 = await fetchGitHubCached({ db, repo: "acme/demo-app", endpoint: "/pulls", token: "tok", fetchImpl: fakeFetch });
assert.equal(r2.status, 304);
assert.equal(r2.cached, true);
assert.equal(r2.data[0].number, 101);
assert.equal(seenHeaders.length, 2);

// 4. Worker host telemetry & hub cooldown bidirectional merge
const tele = collectHostTelemetry({ vm: "demo-app", repo: "acme/demo-app" });
assert.equal(tele.vm, "demo-app");
assert.equal(tele.repo, "acme/demo-app");
assert.ok(tele.vcpus >= 1);
assert.ok(tele.memMb > 0);
assert.equal(tele.status, "online");

const cdPath = join(TMP, "model-cooldown.json");
const localUntil = new Date(Date.now() + 45 * 60e3).toISOString();
const hubUntil = new Date(Date.now() + 120 * 60e3).toISOString();
writeFileSync(cdPath, JSON.stringify({ openai: localUntil, stale: past }));

const posted = [];
const fetchHub = async (path, body) => {
  if (body) {
    posted.push({ path, body });
    return { ok: true };
  }
  return {
    cooldowns: [
      { provider: "anthropic", until_iso: hubUntil },
      { provider: "openai", until_iso: past },
    ],
  };
};

const synced = await syncCooldowns({ vm: "demo-app", cooldownPath: cdPath, fetchHub });
assert.equal(synced.synced, true);
assert.equal(posted.length, 1);
assert.equal(posted[0].body.cooldowns.openai, localUntil);
assert.equal(posted[0].body.cooldowns.stale, undefined);
assert.equal(synced.merged.openai, localUntil);
assert.equal(synced.merged.anthropic, hubUntil);
assert.equal(synced.merged.stale, undefined);

const written = JSON.parse(readFileSync(cdPath, "utf8"));
assert.equal(written.anthropic, hubUntil);
assert.equal(written.openai, localUntil);

db.close();
console.log("PASS: fleetd Phase 3B (vms, cooldowns, gh_cache, ETag 304, worker telemetry & cooldown sync)");
NODE

echo "fleet-worker.test.sh: ALL PASS"

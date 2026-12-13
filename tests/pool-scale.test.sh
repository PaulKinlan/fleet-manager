#!/usr/bin/env bash
# Pool autoscaler decisions (watchdog/pool-scale.mjs) and the scale sequence against a fake exe.dev API.
set -uo pipefail
cd "$(dirname "$0")/.." && node --input-type=module -e '
import { decide, scalePools } from "./watchdog/pool-scale.mjs";
let pass = 0, fail = 0; const ok = (c, m) => { c ? pass++ : (fail++, console.log("FAIL", m)); };
const G = 1 << 30, T = { min: 4, max: 8, idleMin: 20, upLoad: 0.75, downLoad: 1.5 }, now = Date.parse("2026-12-12T15:00:00Z");
const vm = (cpu, memG) => ({ vm_name: "rw", allocated_cpus: cpu, memory_capacity_bytes: memG * G });
const h = (load1, cpus, heavy = 0) => ({ rw: { load1, cpus, heavy_held: heavy } });
let d = decide({ pool: { cpus: 4 }, vms: [vm(4, 8)], hosts: h(0.2, 4, 1), st: {}, now, T }); ok(d.act === "up" && d.to === 8, "gate running -> up " + JSON.stringify(d));
d = decide({ pool: { cpus: 4 }, vms: [vm(4, 8)], hosts: h(3.1, 4), st: {}, now, T }); ok(d.act === "up", "hot cpu -> up");
d = decide({ pool: { cpus: 4 }, vms: [vm(4, 8)], hosts: h(2.0, 4), st: {}, now, T }); ok(d.act === "none", "warm at floor -> none");
d = decide({ pool: { cpus: 8 }, vms: [vm(8, 8)], hosts: h(0.4, 8), st: { lastBusy: now - 25 * 6e4, lastChange: now - 60 * 6e4 }, now, T }); ok(d.act === "down" && d.to === 4, "quiet 25 min -> down");
d = decide({ pool: { cpus: 8 }, vms: [vm(8, 8)], hosts: h(0.4, 8), st: { lastBusy: now - 5 * 6e4, lastChange: now - 60 * 6e4 }, now, T }); ok(d.act === "none", "quiet 5 min -> wait");
d = decide({ pool: { cpus: 8 }, vms: [vm(8, 16)], hosts: h(0.1, 8), st: { lastBusy: 0, lastChange: 0 }, now, T }); ok(d.act === "none" && d.min === 8, "16 GiB VM pins the floor at 8");
d = decide({ pool: { cpus: 8 }, vms: [vm(8, 8)], hosts: {}, st: {}, now, T }); ok(d.act === "none", "no status -> never act");
d = decide({ pool: { cpus: 8 }, vms: [vm(8, 8)], hosts: h(0.2, 8, 1), st: { lastBusy: 0, lastChange: 0 }, now, T }); ok(d.act === "none", "gate at max -> stay");
// sequence: up = pool first, then VM; down = VM first, then pool
for (const [pc, load, heavy, st, want] of [[4, 0.1, 1, {}, ["pool resize fleet-1 --cpus=8", "resize rw --cpu=8"]], [8, 0.1, 0, { "fleet-1": { lastBusy: 1, lastChange: 1 } }, ["resize rw --cpu=4", "pool resize fleet-1 --cpus=4"]]]) {
  const calls = [], actions = [], notes = [];
  const api = async (c) => { if (c.startsWith("pool list")) return { pools: [{ name: "fleet-1", cpus: pc, status: "active" }] }; if (c.startsWith("ls")) return { vms: [{ ...vm(pc, 8), pool_name: "fleet-1" }] }; calls.push(c.replace(/ --json$/, "")); return { restart_required: c.includes("--cpu=4") }; };
  await scalePools({ api, results: [{ vm: "rw", host: { load1: load, cpus: pc, heavy_held: heavy } }], state: { scale: st }, dry: false, conf: { FLEET_SCALE_POOLS: "fleet-1" }, actions, notes });
  ok(JSON.stringify(calls) === JSON.stringify(want), "sequence " + JSON.stringify(calls)); ok(actions.length === 1 && !/FAILED/.test(actions[0].what), "one action");
}
{ const calls = [], notes = [], actions = [];
  await scalePools({ api: async (c) => { calls.push(c); return c.startsWith("pool list") ? { pools: [{ name: "fleet-1", cpus: 8, status: "active" }] } : { vms: [] }; }, results: [], state: {}, dry: false, conf: { FLEET_SCALE_POOLS: "" }, actions, notes });
  ok(calls.length === 0, "FLEET_SCALE_POOLS empty -> no API calls"); }
console.log(`${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0);'

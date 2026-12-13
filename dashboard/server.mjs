#!/usr/bin/env node
// fleet dashboard (hub only) — private: exe.dev proxy auth (operator only).
// Shows every fleet VM, its lanes, what they are doing right now, and what it is costing.
import http from "node:http";
import { execFile } from "node:child_process";
import { readFileSync, writeFileSync, readdirSync, mkdirSync, unlinkSync, existsSync, openSync, renameSync } from "node:fs";
import { spawn } from "node:child_process";
import * as secrets from "./secrets.mjs";
import * as logins from "./logins.mjs";
import * as relay from "./relay.mjs";
import * as archive from "./usage-archive.mjs";
import { executeHubCommand } from "../remote/hub-cmd.mjs";
import { openFleetDb } from "../fleetd/db.mjs";
import { homedir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const HOME = homedir();
const FLEET = join(HOME, "fleet/bin/fleet");
const PORT = Number(process.env.FLEET_DASHBOARD_PORT || 8000);
const INBOX = Number(process.env.FLEET_INBOX_PORT || 7777);
const HUB = process.env.FLEET_HUB || "fleet-manager";
const OPERATOR = process.env.FLEET_OPERATOR || "operator";
const dbVm = new Map();   // beads db -> VM that serves it
const HERE = dirname(fileURLToPath(import.meta.url));

const run = (args, timeout = 45000) => new Promise((resolve) =>
  execFile(FLEET, args, { timeout, maxBuffer: 8 << 20 }, (err, out) => resolve(err && !out ? "" : String(out))));
const jsonOr = (s, d) => { try { return JSON.parse(s); } catch { return d; } };

// A peer token is an exe.dev API round trip: minting one per request per VM cost ~1 s x 11 VMs on
// every page view (2026-10-08: /api/beads 15.7 s, /api/state 9 s). Tokens last 300 s; cache them.
const tokCache = new Map();
async function peerToken(vm) {
  const hit = tokCache.get(vm);
  if (hit && Date.now() - hit.at < 240e3) return hit.tok;
  const tok = (await run(["vm-token", vm, "300", JSON.stringify({ fleet_vm: HUB })])).trim();
  if (tok) tokCache.set(vm, { tok, at: Date.now() });
  return tok;
}
const LANE_NAME_RE = /^[a-z0-9][a-z0-9-]{0,62}$/;
const hubSseClients = new Set();
function broadcastHubEvent(type, payload = {}) {
  const frame = `event: ${type}\ndata: ${JSON.stringify({ at: new Date().toISOString(), ...payload })}\n\n`;
  for (const res of hubSseClients) {
    try { res.write(frame); } catch { hubSseClients.delete(res); }
  }
}
setInterval(() => {
  for (const res of hubSseClients) {
    try { res.write(": ping\n\n"); } catch { hubSseClients.delete(res); }
  }
}, 20000).unref();

// A VM's own UI is on :8000 (the hub's is :8001). Used to ask each VM what services/lanes it exposes.
async function vmui(vm, path, body = null) {
  try {
    const base = vm === HUB ? "http://localhost:8001" : `https://${vm}.exe.xyz:8000`;
    const tok = vm === HUB ? null : await peerToken(vm);
    const headers = tok ? { "X-Exedev-Authorization": `Bearer ${tok}` } : {};
    const init = { signal: AbortSignal.timeout(body ? 45000 : 20000), headers };
    if (body) { init.method = "POST"; init.body = JSON.stringify(body); headers["content-type"] = "application/json"; }
    const r = await fetch(base + path, init);
    return await r.json();
  } catch (e) { return { error: String(e) }; }
}
async function inbox(vm, path, body) {
  try {
    const init = { signal: AbortSignal.timeout(body ? 120000 : 60000), headers: {} };
    if (body) { init.method = "POST"; init.body = JSON.stringify(body); init.headers["content-type"] = "application/json"; }
    if (vm === HUB) return await (await fetch(`http://localhost:${INBOX}${path}`, init)).json();
    const tok = await peerToken(vm);
    init.headers["X-Exedev-Authorization"] = `Bearer ${tok}`;
    return await (await fetch(`https://${vm}.exe.xyz:${INBOX}${path}`, init)).json();
  } catch (e) { return { error: String(e) }; }
}
// Last good VM list survives a restart and a failed `integrations list`: falling back to [HUB] made every
// page that enumerates VMs (secrets scope, per-VM token state) show only the hub (2026-10-19).
const VM_LIST_FILE = join(HOME, ".fleet", "dashboard-vms.json");
let vmCache = { at: 0, vms: (() => { try { const v = JSON.parse(readFileSync(VM_LIST_FILE, "utf8")); return Array.isArray(v) && v.length ? v : [HUB]; } catch { return [HUB]; } })() };
async function fleetVms() {
  if (Date.now() - vmCache.at < 60000) return vmCache.vms;
  const ints = jsonOr(await run(["api", "integrations list --json"]), null);
  if (Array.isArray(ints)) {
    vmCache = { at: Date.now(), vms: [HUB, ...ints.map((i) => i.name).filter((n) => n.startsWith("fl-")).map((n) => n.slice(3)).filter((n) => n !== HUB)] };
    try { writeFileSync(VM_LIST_FILE, JSON.stringify(vmCache.vms)); } catch {}
  }
  return vmCache.vms;
}
const readBody = async (req) => { let raw = ""; for await (const c of req) { raw += c; if (raw.length > 256 * 1024) throw new Error("too large"); } return JSON.parse(raw || "{}"); };
const send = (res, code, obj) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(obj)); };

// ---- deferred dispatches (waiting for a new VM's coord to come up) ----
const PD = join(HOME, ".fleet", "pending-dispatch"); mkdirSync(PD, { recursive: true });
const creating = new Set();
function queueDispatch(vm, d) { writeFileSync(join(PD, `${vm}__${d.id}.json`), JSON.stringify({ vm, ...d, queued_at: Date.now() })); }
setInterval(async () => {
  for (const f of readdirSync(PD)) {
    let p; try { p = JSON.parse(readFileSync(join(PD, f), "utf8")); } catch { continue; }
    const h = await inbox(p.vm, "/health");
    if ((h.lanes || []).includes(`${p.vm}-coord`)) {
      const r = await inbox(p.vm, "/beads/dispatch", { db: p.db, id: p.id, mode: p.mode, note: p.note });
      if (r.ok) { unlinkSync(join(PD, f)); creating.delete(p.vm); vmCache.at = 0; console.log(`deferred dispatch ${p.id} -> ${p.vm}`); }
    } else if (Date.now() - p.queued_at > 30 * 60e3) {
      unlinkSync(join(PD, f)); creating.delete(p.vm);
      inbox(HUB, "/msg", { to: "coord", from_lane: "dashboard", text: `Creating ${p.vm} for operator dispatch of ${p.id} did not produce a running coord within 30 min. See ~/.fleet/new-${p.vm}.log and \`fleet logs ${p.vm}\`; notify the operator.` });
    }
  }
}, 30000);

// Stale-while-revalidate caches persisted to disk: the first page view after a restart, and every
// view while the expensive fan-out is recomputing, is served the last known state instantly.
const CACHE_DIR = join(HOME, ".fleet", "dashboard-cache"); mkdirSync(CACHE_DIR, { recursive: true });
function diskCache(name, ttlMs, compute) {
  const file = join(CACHE_DIR, `${name}.json`);
  let mem = null;
  try { mem = JSON.parse(readFileSync(file, "utf8")); } catch {}
  const box = { data: mem?.data || null, at: mem?.at || 0, running: null };
  const persist = () => { try { writeFileSync(file + ".tmp", JSON.stringify({ at: box.at, data: box.data })); renameSync(file + ".tmp", file); } catch {} };
  const refresh = () => box.running || (box.running = compute()
    .then((d) => { box.data = d; box.at = Date.now(); persist(); return d; })
    .catch((e) => { console.error(`cache ${name}: ${e}`); return box.data; })
    .finally(() => { box.running = null; }));
  const get = async () => {
    if (Date.now() - box.at > ttlMs) refresh();
    return box.data !== null ? box.data : await (box.running || refresh());
  };
  // A write invalidates: drop the cached copy so the next read recomputes (a token edit must be
  // visible immediately, not after the TTL).
  get.invalidate = () => { box.at = 0; box.data = null; try { unlinkSync(file); } catch {} return get; };
  return get;
}
let cache = { at: 0, data: null };
// /api/beads: fan out to every VM (beads DBs live on the VM that owns the repo). Stale-while-revalidate
// + a disk cache, and once the db -> VM map is known only the owners are asked (2026-10-08: 6.5 s, 1.2 MB
// per view; the browser showed nothing until it all arrived).
async function collectBeads(all) {
  const vms = await fleetVms();
  const owners = vms.filter((vm) => vm === HUB || [...dbVm.values()].includes(vm));
  const ask = owners.length > 1 ? owners : vms;
  const per = await Promise.all(ask.map(async (vm) => {
    const [b, h] = await Promise.all([inbox(vm, `/beads?all=${all ? 1 : 0}`), inbox(vm, "/health")]);
    return { vm, dbs: b.dbs || [], error: b.error, lanes: h.lanes || [] };
  }));
  // A hub-side mirror of a repo that now has its own VM is the same DB twice: show the VM's copy only.
  const vmDbs = new Set(per.filter((p) => p.vm !== HUB).flatMap((p) => p.dbs.map((d) => d.db)));
  for (const p of per) if (p.vm === HUB) p.dbs = p.dbs.filter((d) => !vmDbs.has(d.db));
  for (const p of per) for (const d of p.dbs) dbVm.set(d.db, p.vm);
  return { at: new Date().toISOString(), vms: per };
}
const beadsSwrMap = {
  all: diskCache("beads-all", 12e3, () => collectBeads(true)),
  open: diskCache("beads-open", 12e3, () => collectBeads(false)),
};
const beadsSwr = (all) => (all ? beadsSwrMap.all : beadsSwrMap.open);

const sseClients = new Set();
function broadcastBeadsEvent(eventPayload, eventType = "bead") {
  const payload = typeof eventPayload === "string" ? eventPayload : JSON.stringify(eventPayload);
  for (const client of sseClients) {
    try { client.write(`event: ${eventType}\ndata: ${payload}\n\n`); } catch { sseClients.delete(client); }
  }
}

function connectHubInboxSse() {
  const req = http.request(`http://localhost:${INBOX}/beads/events`, (res) => {
    let buf = "";
    res.on("data", (chunk) => {
      buf += chunk.toString();
      const parts = buf.split("\n\n");
      buf = parts.pop();
      for (const part of parts) {
        if (!part.trim()) continue;
        for (const client of sseClients) {
          try { client.write(part + "\n\n"); } catch { sseClients.delete(client); }
        }
      }
    });
    res.on("end", () => setTimeout(connectHubInboxSse, 3000));
    res.on("error", () => setTimeout(connectHubInboxSse, 3000));
  });
  req.on("error", () => setTimeout(connectHubInboxSse, 5000));
  req.end();
}
connectHubInboxSse();
// Shared env vars / CLI tokens (dashboard/secrets.mjs). The per-VM truth comes from each VM's inbox
// /env (names only); a var is "on" a VM only when that VM reports it in ~/.fleet/env.
async function collectSecrets() {
  const vms = await fleetVms();
  const rec = secrets.record(vms);
  const per = Object.fromEntries(await Promise.all(vms.map(async (vm) => {
    const e = await inbox(vm, "/env");
    return [vm, { names: e.names || [], applied: e.applied || [], pending: e.pending || [], error: e.error }];
  })));
  return { at: new Date().toISOString(), vms, ...rec, per };
}
const secretsSwr = diskCache("secrets", 15e3, collectSecrets);
async function collectServices() {
  const vms = await fleetVms();
  const per = await Promise.all(vms.map(async (vm) => ({ ...(await vmui(vm, "/api/services")), vm })));
  return { at: new Date().toISOString(), vms: per };
}
const servicesSwr = diskCache("services", 60e3, collectServices);
// Usage explorer: per day, per week, per month, all time, totals, and usage by models
// per project. Each VM serves its all-time rollup (inbox/rollup.mjs) at hour or day grain; this
// merges them into one row list and the browser filters, buckets (week/month) and pivots it.
const USAGE_RANGES = { "24h": 24, "48h": 48, "7d": 168, "30d": 720, "90d": 2160, "365d": 8760, all: 0 };
const usageCaches = new Map();
// Usage of VMs that have been deleted. Those rollups lived on the VM, so all that is left is what the
// dashboard cached; archive/usage/ holds those snapshots and every usage view mixes them in for VMs
// that are no longer in the fleet.
let archiveCache = { at: 0, data: null };
function archiveNow() {
  if (!archiveCache.data || Date.now() - archiveCache.at > 60000) archiveCache = { at: Date.now(), data: archive.load() };
  return archiveCache.data;
}
function archivedRows(vms) {
  const a = archiveNow();
  return { rows: archive.forDeletedVms(a, vms), coverage: archive.coverage(archive.forDeletedVms(a, vms)), sources: a.sources, error: a.error };
}
async function collectUsageAgg(range, bucket) {
  const vms = await fleetVms(), h = USAGE_RANGES[range];
  const since = h ? Math.floor((Date.now() - h * 3600e3) / 3600e3) * 3600e3 : 0;
  const per = await Promise.all(vms.map(async (vm) => ({ vm, r: await inbox(vm, `/usage/rollup?since=${since}&bucket=${bucket}`) })));
  const rows = [];
  for (const { vm, r } of per) for (const x of r.rows || []) {
    const lane = String(x[1]).startsWith(vm + "-") ? String(x[1]).slice(vm.length + 1) : x[1];
    rows.push([x[0], vm, lane, ...x.slice(2)]);
  }
  const arch = archivedRows(vms);
  const archRows = since ? arch.rows.filter((r) => r[0] >= since - 3600e3) : arch.rows;
  rows.push(...archRows);
  return { at: new Date().toISOString(), range, bucket, since, vms: per.map(({ vm, r }) => ({ vm, warming: !!r.warming, files: r.files, error: r.error || (r.rows ? undefined : "no rollup (inbox not updated?)") })), rows,
    archived: { vms: archive.coverage(archRows), sources: arch.sources, error: arch.error || undefined } };
}
function usageAgg(range, bucket) {
  const k = `usage-${range}-${bucket}`;
  if (!usageCaches.has(k)) usageCaches.set(k, diskCache(k, 60e3, () => collectUsageAgg(range, bucket)));
  return usageCaches.get(k)();
}
async function stateNow(hours) {
  if (cache.data && Date.now() - cache.at < 20000 && cache.hours === hours) return cache.data;
  const [ints, byModel, byBox, ls, byDay] = await Promise.all([
    run(["api", "integrations list --json"]), run(["api", "billing credits usage --group=model --json"]),
    run(["api", "billing credits usage --group=box --json"]), run(["api", "ls --json"]),
    run(["api", "billing credits usage --group=day --json"]),
  ]);
  const vms = [HUB, ...jsonOr(ints, []).map((i) => i.name).filter((n) => n.startsWith("fl-")).map((n) => n.slice(3)).filter((n) => n !== HUB)];
  const status = Object.fromEntries((jsonOr(ls, {}).vms || []).map((v) => [v.vm_name, v.status]));
  const per = await Promise.all(vms.map(async (vm) => {
    const [health, usage, trace, autopilot] = await Promise.all([inbox(vm, "/health"), inbox(vm, `/usage?hours=${hours}`), inbox(vm, "/trace?hours=6&n=60"), vm === HUB ? null : inbox(vm, "/autopilot")]);
    return { vm, status: status[vm] || "?", health, usage, trace, autopilot };
  }));
  // Same window, same bucket as the live `/usage` series, so the overview chart can stack them together.
  const since = Date.now() - hours * 3600e3, bucketMs = hours * 3600e3 <= 48 * 3600e3 ? 3600e3 : 86400e3;
  const arch = archivedRows(vms);
  const data = { at: new Date().toISOString(), hours, exe: { byModel: jsonOr(byModel, {}), byBox: jsonOr(byBox, {}), byDay: jsonOr(byDay, {}) }, vms: per,
    archived: { bucket_ms: bucketMs, since, vms: archive.series(arch.rows, { since, bucketMs }), coverage: archive.coverage(arch.rows), error: arch.error || undefined } };
  cache = { at: Date.now(), hours, data };
  return data;
}
// /api/state fans out to every VM (4 endpoints each) and to exe.dev billing: ~9 s cold. Serve the last
// known state at once and recompute behind it so page loads are instant.
const STATE_TTL = Number(process.env.FLEET_STATE_TTL_MS || 25e3);
// One cache per requested window so longer ranges (e.g. 31d) fetch and render their true span and
// include archived VM usage.
const stateCaches = new Map();
function stateSwr(hours) {
  const h = hours > 0 ? hours : Number(process.env.FLEET_STATE_HOURS || 24);
  if (!stateCaches.has(h)) stateCaches.set(h, diskCache(`state-${h}`, STATE_TTL, () => stateNow(h)));
  return stateCaches.get(h);
}
async function state(hours) {
  const get = stateSwr(hours), d = await get();
  if (d && !d.vms) return await stateNow(hours);
  return d;
}

function attestedPeer(req, owner) {
  let src = req.headers["x-exedev-source-vm"] || null;
  if (!src && req.headers["x-exedev-token-ctx"]) {
    try { src = JSON.parse(req.headers["x-exedev-token-ctx"]).fleet_vm || null; } catch {}
  }
  if (!src && owner) src = HUB;
  return src;
}

http.createServer(async (req, res) => {
  const url = new URL(req.url, "http://x");
  const owner = /^(127\.|::1|::ffff:127\.)/.test(req.socket.remoteAddress || "");
  const peer = attestedPeer(req, owner);
  if (url.pathname === "/api/state") {
    const data = await state(Math.min(Number(url.searchParams.get("hours") || 24), 24 * 62));
    res.writeHead(200, { "content-type": "application/json" }); return res.end(JSON.stringify(data));
  }
  if (url.pathname === "/api/usage-agg" && req.method === "GET") {
    const range = url.searchParams.get("range") in USAGE_RANGES ? url.searchParams.get("range") : "24h";
    const bucket = url.searchParams.get("bucket") === "day" ? "day" : "hour";
    return send(res, 200, await usageAgg(range, bucket));
  }
  // Every service every VM exposes, for one-click access from the dashboard.
  if (url.pathname === "/api/services" && req.method === "GET") return send(res, 200, await servicesSwr());
  // The hub's subscription logins, and the Claude renewal flow.
  if (url.pathname === "/api/logins" && req.method === "GET") return send(res, 200, logins.status());
  if (url.pathname === "/api/logins" && req.method === "POST") {
    if (!owner) return send(res, 403, { error: "owner only" });
    let b; try { b = await readBody(req); } catch (e) { return send(res, 400, { error: String(e) }); }
    // A refusal (no flow in progress, bad code) is a 400 so the UI can say why rather than showing success.
    const done = (r) => send(res, r && r.ok === false ? 400 : 200, r);
    if (b.op === "start") return done(logins.start(b.provider || "claude"));
    if (b.op === "code") return done(logins.submitCode(b.code));
    if (b.op === "cancel") return done(logins.cancel());
    if (b.op === "broker") return done(await logins.broker());
    return send(res, 400, { error: "unknown op" });
  }

  // Chat relay sessions + Telegram pairing. Status never carries a secret; ops are owner-only.
  if (url.pathname === "/api/relay" && req.method === "GET") return send(res, 200, await relay.status(url.searchParams.get("fresh") === "1"));
  if (url.pathname === "/api/relay" && req.method === "POST") {
    if (!owner) return send(res, 403, { error: "owner only" });
    let b; try { b = await readBody(req); } catch (e) { return send(res, 400, { error: String(e) }); }
    const r = await relay.op(b); return send(res, r && r.ok === false ? 400 : 200, r);
  }
  // Secrets / CLI tokens. Names and state only — a value is never read back.
  if (url.pathname === "/api/secrets" && req.method === "GET") return send(res, 200, await secretsSwr());
  // Fleet v2: Attention-First Decision Inbox + Economics + Deterministic Hub Commands
  if (url.pathname === "/api/inbox" && req.method === "GET") {
    const items = [];
    const dbPath = join(HOME, ".fleet", "fleetd.sqlite");
    if (existsSync(dbPath)) {
      try {
        const db = openFleetDb(dbPath);
        for (const a of db.listPendingApprovals()) {
          items.push({ kind: "approval", id: a.id, vm: a.vm, repo: a.repo, pr: a.pr_num, title: a.title, reason: a.reason, at: a.created_at });
        }
        db.close();
      } catch {}
    }
    try {
      const wd = JSON.parse(readFileSync(join(HOME, ".fleet/watchdog/latest.json"), "utf8"));
      for (const a of wd.alerts || []) items.push({ kind: "alert", id: a.key, title: a.text, at: wd.at });
      for (const v of wd.vms || []) {
        if (v.hold?.mode && v.hold.mode !== "off") {
          items.push({ kind: "hold", id: `hold:${v.vm}`, vm: v.vm, mode: v.hold.mode, title: `${v.vm} on '${v.hold.mode}' hold`, reason: v.hold.reason || "", until: v.hold.until || "" });
        }
      }
    } catch {}
    return send(res, 200, { at: new Date().toISOString(), items });
  }
  if (url.pathname === "/api/inbox/approve" && req.method === "POST") {
    if (!owner) return send(res, 403, { error: "owner only" });
    let b; try { b = await readBody(req); } catch (e) { return send(res, 400, { error: String(e) }); }
    const repo = String(b.repo || ""), pr = String(b.pr || "").replace(/^#/, "");
    if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(repo) || !/^\d+$/.test(pr)) {
      return send(res, 400, { error: "valid repo (owner/repo) and numeric pr required" });
    }
    const r = await executeHubCommand(`/approve ${repo} ${pr}`);
    const dbPath = join(HOME, ".fleet", "fleetd.sqlite");
    if (r.ok && b.approvalId && existsSync(dbPath)) {
      try { const db = openFleetDb(dbPath); db.decideApproval(b.approvalId, "approved", OPERATOR); db.close(); } catch {}
    }
    return send(res, r.ok ? 200 : 500, r);
  }
  if (url.pathname === "/api/cmd" && req.method === "POST") {
    if (!owner) return send(res, 403, { error: "owner only" });
    let b; try { b = await readBody(req); } catch (e) { return send(res, 400, { error: String(e) }); }
    const r = await executeHubCommand(String(b.command || ""), { dashBase: `http://127.0.0.1:${PORT}` });
    return send(res, r.handled ? (r.ok ? 200 : 400) : 400, r);
  }
  if (url.pathname === "/api/events" && req.method === "GET") {
    res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-store", connection: "keep-alive", "x-accel-buffering": "no" });
    res.write(`event: hello\ndata: ${JSON.stringify({ hub: HUB, at: new Date().toISOString() })}\n\n`);
    hubSseClients.add(res);
    req.on("close", () => hubSseClients.delete(res));
    return;
  }
  if (url.pathname === "/api/milestones") {
    const dbPath = join(HOME, ".fleet", "fleetd.sqlite");
    if (req.method === "POST") {
      if (!owner) return send(res, 403, { error: "owner only" });
      let b; try { b = await readBody(req); } catch (e) { return send(res, 400, { error: String(e) }); }
      const repo = String(b.repo || "").trim(), title = String(b.title || "").trim(), goal = String(b.goal || "").trim();
      if (!repo || !title) return send(res, 400, { error: "repo and title are required" });
      const db = openFleetDb(dbPath);
      const ms = db.createMilestone({ repo, title, goal });
      db.close();
      broadcastHubEvent("milestone.created", { id: ms.id, repo, title });
      return send(res, 200, { ok: true, milestone: ms });
    }
    let milestones = [], dbRuns = [];
    if (existsSync(dbPath)) {
      try {
        const db = openFleetDb(dbPath);
        milestones = db.listMilestones();
        dbRuns = db.raw.prepare("SELECT * FROM runs ORDER BY updated_at DESC LIMIT 100").all();
        db.close();
      } catch {}
    }
    const vms = (await fleetVms()).filter((v) => v !== HUB);
    const workList = await Promise.all(vms.map(async (vm) => ({ vm, ...(await inbox(vm, "/work")) })));
    return send(res, 200, { at: new Date().toISOString(), milestones, runs: dbRuns, repos: workList.filter((w) => w.repo) });
  }
  if (url.pathname === "/api/runs" && req.method === "GET") {
    const [st, workVms] = await Promise.all([
      state(24),
      Promise.all((await fleetVms()).filter((v) => v !== HUB).map(async (vm) => ({ vm, ...(await inbox(vm, "/work")) }))),
    ]);
    const workByVm = new Map(workVms.map((w) => [w.vm, w]));
    const liveRuns = [];
    for (const v of st.vms || []) {
      const w = workByVm.get(v.vm) || {};
      const wLanes = new Map((w.lanes || []).map((l) => [l.lane, l]));
      const prsByNum = new Map((w.prs || []).map((p) => [p.number, p]));
      const statusLanes = v.status?.lanes || [];
      const laneNames = [...new Set([...statusLanes.map((l) => l.lane), ...(v.health?.lanes || [])])];
      for (const name of laneNames) {
        const sl = statusLanes.find((x) => x.lane === name) || {};
        const wl = wLanes.get(name) || {};
        const pr = wl.pr ? prsByNum.get(wl.pr) : null;
        liveRuns.push({
          vm: v.vm,
          repo: w.repo || null,
          lane: name,
          role: wl.role || sl.role || (name === "coord" || name === "merger" ? name : name.startsWith("rev-") ? "reviewer" : "implementer"),
          model: wl.model || sl.model || "",
          running: sl.running ?? true,
          busy: Boolean(wl.busy || sl.busy),
          stuck: Boolean(sl.stuck),
          idle_min: sl.idle_min ?? null,
          turns: sl.turns ?? null,
          item: wl.item || "",
          branch: wl.branch || "",
          pr: pr ? { number: pr.number, title: pr.title, draft: pr.draft, checks: pr.checks, review: pr.review } : (wl.pr ? { number: wl.pr } : null),
          publish: wl.publish || "none",
          ahead: wl.ahead || 0,
        });
      }
    }
    return send(res, 200, { at: new Date().toISOString(), runs: liveRuns });
  }
  if (url.pathname === "/api/runs/detail" && req.method === "GET") {
    const vm = String(url.searchParams.get("vm") || ""), lane = String(url.searchParams.get("lane") || "");
    if (!(await fleetVms()).includes(vm) || !LANE_NAME_RE.test(lane)) return send(res, 400, { error: "invalid vm or lane" });
    if (vm === HUB) {
      const ld = join(HOME, ".fleet", "lanes");
      const st = jsonOr((() => { try { return readFileSync(join(ld, `${lane}.state.json`), "utf8"); } catch { return ""; } })(), {});
      let log = "";
      try { const raw = readFileSync(join(ld, `${lane}.events.log`), "utf8"); log = raw.slice(-24000); } catch {}
      let turns = [];
      try { turns = readFileSync(join(ld, `${lane}.turns.jsonl`), "utf8").trim().split("\n").slice(-20).map((l) => jsonOr(l, null)).filter(Boolean); } catch {}
      return send(res, 200, { vm, lane, state: st, log, turns });
    }
    const vst = await vmui(vm, "/api/state");
    const laneInfo = (vst.lanes || []).find((l) => l.lane === lane) || {};
    return send(res, 200, { vm, lane, state: laneInfo, log: (laneInfo.last || []).join("\n"), host: vst.host || null, checks: vst.checks || [] });
  }
  if (url.pathname === "/api/runs/diff" && req.method === "GET") {
    const vm = String(url.searchParams.get("vm") || ""), lane = String(url.searchParams.get("lane") || "");
    if (!(await fleetVms()).includes(vm) || !LANE_NAME_RE.test(lane)) return send(res, 400, { error: "invalid vm or lane" });
    return send(res, 200, await vmui(vm, `/api/lane/diff?lane=${encodeURIComponent(lane)}`));
  }
  if (url.pathname === "/api/heartbeat" && req.method === "POST") {
    if (!peer) return send(res, 401, { error: "unauthenticated: peer attestation required" });
    let b; try { b = await readBody(req); } catch (e) { return send(res, 400, { error: String(e) }); }
    const vm = String(peer === HUB ? (b.vm || HUB) : peer);
    if (!/^[a-z0-9][a-z0-9-]{0,62}$/.test(vm)) return send(res, 400, { error: "invalid vm" });
    const db = openFleetDb(join(HOME, ".fleet", "fleetd.sqlite"));
    const row = db.upsertVmHeartbeat({
      vm,
      repo: String(b.repo || ""),
      pool: String(b.pool || ""),
      vcpus: Number(b.vcpus || 0),
      memMb: Number(b.memMb || 0),
      status: String(b.status || "online"),
      hold: b.hold || {},
      load1: Number(b.load1 || 0),
      stealPct: Number(b.stealPct || 0),
      diskPct: Number(b.diskPct || 0),
    });
    db.close();
    broadcastHubEvent("vm.heartbeat", { vm, load1: row.load1, status: row.status });
    return send(res, 200, { ok: true, vm: row });
  }
  if (url.pathname === "/api/cooldowns") {
    const dbPath = join(HOME, ".fleet", "fleetd.sqlite");
    if (req.method === "POST") {
      if (!peer) return send(res, 401, { error: "unauthenticated: peer attestation required" });
      let b; try { b = await readBody(req); } catch (e) { return send(res, 400, { error: String(e) }); }
      const cds = b.cooldowns && typeof b.cooldowns === "object" ? b.cooldowns : {};
      const db = openFleetDb(dbPath);
      let updated = 0;
      for (const [provider, untilIso] of Object.entries(cds)) {
        if (!/^[a-z0-9_.-]{1,40}$/i.test(provider) || !Date.parse(String(untilIso))) continue;
        db.setProviderCooldown({ provider, untilIso: String(untilIso), reason: String(b.reason || "429"), reportedByVm: String(peer) });
        updated++;
      }
      const active = db.getActiveCooldowns();
      db.close();
      if (updated > 0) broadcastHubEvent("cooldown.updated", { updated, by: peer });
      return send(res, 200, { ok: true, updated, cooldowns: active });
    }
    let cooldowns = [];
    if (existsSync(dbPath)) {
      try { const db = openFleetDb(dbPath); cooldowns = db.getActiveCooldowns(); db.close(); } catch {}
    }
    return send(res, 200, { at: new Date().toISOString(), cooldowns });
  }
  if (url.pathname === "/api/runs/action" && req.method === "POST") {
    if (!owner) return send(res, 403, { error: "owner only" });
    let b; try { b = await readBody(req); } catch (e) { return send(res, 400, { error: String(e) }); }
    const vm = String(b.vm || ""), lane = String(b.lane || ""), action = String(b.action || "");
    if (!(await fleetVms()).includes(vm) || !LANE_NAME_RE.test(lane)) return send(res, 400, { error: "invalid vm or lane" });
    if (action === "steer") {
      const text = String(b.text || "").trim();
      if (!text) return send(res, 400, { error: "text required" });
      const r = await inbox(vm, "/msg", { to: lane, from_lane: "dashboard", mode: "steer", text: `[${OPERATOR} steer] ${text}` });
      broadcastHubEvent("run.updated", { vm, lane, action: "steer" });
      return send(res, r.error ? 500 : 200, { ok: !r.error, ...r });
    }
    if (action === "abort") {
      const r = await vmui(vm, "/api/lane/abort", { lane });
      broadcastHubEvent("run.updated", { vm, lane, action: "abort" });
      return send(res, r.error ? 500 : 200, r);
    }
    if (["restart", "fresh", "start", "retire"].includes(action)) {
      const r = await inbox(vm, "/lanes", { action, lane, reason: String(b.reason || `${OPERATOR} pressed ${action} in Command Center`).slice(0, 240) });
      broadcastHubEvent("run.updated", { vm, lane, action });
      return send(res, r.ok ? 200 : 500, r);
    }
    return send(res, 400, { error: "unsupported action" });
  }
  if (url.pathname === "/api/economics" && req.method === "GET") {
    const hours = Math.min(Math.max(Number(url.searchParams.get("hours") || 24), 1), 24 * 90);
    const sinceIso = new Date(Date.now() - hours * 3600e3).toISOString();
    const st = await state(hours);
    const rows = (st.vms || []).flatMap((v) => (v.usage?.rows || []).map((r) => ({ ...r, vm: v.vm })));
    const byModelMap = new Map();
    let totalCost = 0, totalTokens = 0;
    for (const r of rows) {
      const tok = (r.input || 0) + (r.output || 0) + (r.cacheRead || 0) + (r.cacheWrite || 0);
      totalCost += (r.cost || 0);
      totalTokens += tok;
      const cur = byModelMap.get(r.model || "?") || { model: r.model || "?", requests: 0, tokens: 0, cost_usd: 0 };
      cur.requests += (r.requests || 0); cur.tokens += tok; cur.cost_usd += (r.cost || 0);
      byModelMap.set(cur.model, cur);
    }
    const by_model = [...byModelMap.values()].sort((a, b) => b.tokens - a.tokens).map((m) => ({ ...m, cost_usd: Number(m.cost_usd.toFixed(4)) }));
    const dbPath = join(HOME, ".fleet", "fleetd.sqlite");
    if (existsSync(dbPath)) {
      try {
        const db = openFleetDb(dbPath);
        const eco = db.economicsSummary(sinceIso);
        const cooldowns = db.getActiveCooldowns();
        const heartbeats = db.listVms();
        db.close();
        return send(res, 200, { source: "fleetd", ...eco, live_tokens: totalTokens, live_cost_usd: Number(totalCost.toFixed(4)), by_model, cooldowns, heartbeats });
      } catch {}
    }
    return send(res, 200, { source: "usage-rollup", since: sinceIso, total_cost_usd: Number(totalCost.toFixed(4)), total_tokens: totalTokens, total_merged: null, cost_per_merged_pr: null, feature_share_pct: null, chore_share_pct: null, by_runner: [], by_model, cooldowns: [], heartbeats: [] });
  }
  if (url.pathname === "/api/secrets" && req.method === "POST") {
    // Same owner rule as the rest of the dashboard: from the local VM via loopback.
    // Network callers cannot mutate secrets or state (fleet-k55s).
    if (!owner) return send(res, 403, { error: "owner only" });
    let b; try { b = await readBody(req); } catch (e) { return send(res, 400, { error: String(e) }); }
    const r = b.op === "unset" ? await secrets.unsetVar(b.name)
      : b.op === "push" ? await secrets.pushVars(Array.isArray(b.vms) ? b.vms : [])
      : await secrets.setVar({ name: b.name, value: b.value, desc: b.desc, scope: b.scope });
    secretsSwr.invalidate();
    return send(res, r.ok ? 200 : 400, r);
  }
  if (url.pathname === "/api/beads" && req.method === "GET") {
    const all = url.searchParams.get("all") === "1";
    return send(res, 200, await beadsSwr(all)());
  }
  if (url.pathname === "/api/beads/events" && req.method === "GET") {
    res.writeHead(200, {
      "Content-Type": "text/event-stream",
      "Cache-Control": "no-cache",
      "Connection": "keep-alive",
    });
    res.write("\n");
    sseClients.add(res);
    req.on("close", () => {
      sseClients.delete(res);
    });
    return;
  }
  // stable bead URLs are /beads/<db>/<id>: which VM serves <db> today? (a hub mirror moves to its own VM)
  if (url.pathname === "/api/beads/where") {
    const db = String(url.searchParams.get("db") || "");
    if (!dbVm.has(db)) {
      const vms = await fleetVms();
      if (vms.includes(db)) dbVm.set(db, db);
      else { const per = await Promise.all(vms.map(async (vm) => ({ vm, dbs: (await inbox(vm, "/beads?all=0")).dbs || [] })));
        for (const p of per.filter((p) => p.vm === HUB)) for (const d of p.dbs) if (!dbVm.has(d.db)) dbVm.set(d.db, p.vm);
        for (const p of per.filter((p) => p.vm !== HUB)) for (const d of p.dbs) dbVm.set(d.db, p.vm); }
    }
    return send(res, dbVm.has(db) ? 200 : 404, dbVm.has(db) ? { db, vm: dbVm.get(db) } : { error: `unknown beads db '${db}'` });
  }
  if (url.pathname === "/api/beads/dispatch" && req.method === "POST") {
    if (!owner) return send(res, 403, { error: "owner only" });
    if ((req.headers["content-type"] || "").indexOf("application/json") !== 0) return send(res, 415, { error: "json only" });
    let b; try { b = await readBody(req); } catch (e) { return send(res, 400, { error: String(e) }); }
    const vms = await fleetVms();
    if (!vms.includes(b.vm)) return send(res, 400, { error: "unknown vm" });
    const d = { db: b.db, id: b.id, mode: b.mode === "restart" ? "restart" : "start", note: b.note };
    // Hub-side mirror of a repo (no project VM yet)? Operator's press authorizes creating that VM.
    const mirror = join(HOME, "mirrors", String(b.db || ""));
    if (b.vm === HUB && /^[a-z][a-z0-9-]{1,40}$/.test(b.db || "") && existsSync(join(mirror, ".git"))) {
      if (vms.includes(b.db)) return send(res, 200, { ...(await inbox(b.db, "/beads/dispatch", d)), routed_to: b.db });
      const repo = await new Promise((r) => execFile("git", ["-C", mirror, "remote", "get-url", "origin"], (e, o) => r(String(o).trim().replace(/^https:\/\/github(\.int\.exe\.xyz|\.com)\//, "").replace(/\.git$/, ""))));
      if (!/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(repo)) return send(res, 400, { error: "cannot determine repo for " + b.db });
      queueDispatch(b.db, d);
      if (!creating.has(b.db)) {
        creating.add(b.db);
        const out = openSync(join(HOME, ".fleet", `new-${b.db}.log`), "a");
        spawn(FLEET, ["new", b.db, repo], { detached: true, stdio: ["ignore", out, out] }).unref();
        await inbox(HUB, "/beads/op", { db: b.db, op: "comment", id: b.id, text: `[dashboard] ${OPERATOR} pressed ${d.mode.toUpperCase()}; ${b.db} had no fleet VM, so the hub is creating ${b.db}.exe.xyz (${repo}) now and will hand this bead to its coord once it is up (~5 min).`, actor: OPERATOR });
        inbox(HUB, "/msg", { to: "coord", from_lane: "dashboard", text: `FYI (no action needed): ${OPERATOR} pressed ${d.mode} on ${b.id} in ${b.db}, which had no VM. The dashboard is running \`fleet new ${b.db} ${repo}\` (log ~/.fleet/new-${b.db}.log) and will deliver the dispatch to ${b.db}-coord automatically. Mention it only if it fails.` });
      }
      return send(res, 200, { ok: true, id: b.id, creating_vm: b.db, delivered: false });
    }
    const resp = await inbox(b.vm, "/beads/dispatch", d);
    beadsSwr(true).invalidate();
    beadsSwr(false).invalidate();
    if (resp.ok) broadcastBeadsEvent({ op: "dispatch", id: d.id, db: d.db, vm: b.vm });
    return send(res, 200, resp);
  }
  if (url.pathname === "/api/watchdog") {
    const dir = join(HOME, ".fleet/watchdog");
    if (req.method === "POST") {
      if (!owner) return send(res, 403, { error: "owner only" });
      if ((req.headers["content-type"] || "").indexOf("application/json") !== 0) return send(res, 415, { error: "json only" });
      await new Promise((r) => execFile(process.execPath, [join(HOME, "fleet/watchdog/watchdog.mjs")], { timeout: 600000 }, () => r()));
    }
    let latest = null, events = [];
    try { latest = JSON.parse(readFileSync(join(dir, "latest.json"), "utf8")); } catch {}
    try { events = readFileSync(join(dir, "events.jsonl"), "utf8").trim().split("\n").slice(-40).map((l) => JSON.parse(l)).reverse(); } catch {}
    return send(res, 200, { latest, events });
  }
  if (url.pathname === "/api/work") {
    // Work in progress from GitHub + lanes (inbox/work.mjs), every project VM. VMs with no repo answer an empty list.
    const vms = (await fleetVms()).filter((v) => v !== HUB), fresh = url.searchParams.get("fresh") === "1" ? "?fresh=1" : "";
    return send(res, 200, { vms: await Promise.all(vms.map(async (vm) => ({ vm, ...(await inbox(vm, "/work" + fresh)) }))) });
  }
  if (url.pathname === "/api/mergequeue") {
    const vms = (await fleetVms()).filter((v) => v !== HUB);
    return send(res, 200, { vms: await Promise.all(vms.map(async (vm) => ({ vm, ...(await inbox(vm, "/mergequeue")) }))) });
  }
  if (url.pathname === "/api/park" && req.method === "POST") {
    if (!owner) return send(res, 403, { error: "owner only" });
    if ((req.headers["content-type"] || "").indexOf("application/json") !== 0) return send(res, 415, { error: "json only" });
    const b = await readBody(req);
    if (!(await fleetVms()).includes(b.vm) || b.vm === HUB) return send(res, 400, { error: "unknown vm" });
    return send(res, 200, await inbox(b.vm, "/park", { branch: b.branch, reason: b.reason, bead: b.bead, unpark: !!b.unpark, by: `${OPERATOR} (dashboard)` }));
  }
  if (url.pathname === "/api/hold" && req.method === "POST") {
    if (!owner) return send(res, 403, { error: "owner only" });
    if ((req.headers["content-type"] || "").indexOf("application/json") !== 0) return send(res, 415, { error: "json only" });
    const b = await readBody(req);
    if (!(await fleetVms()).includes(b.vm) || b.vm === HUB) return send(res, 400, { error: "unknown vm" });
    try { const dir = join(homedir(), ".fleet", "holds"); mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, `${b.vm}.json`), JSON.stringify({ mode: b.mode, reason: b.reason || "", by: `${OPERATOR} (dashboard)`, until: new Date(Date.now() + (Number(b.hours) || 8) * 3600e3).toISOString() })); } catch {}
    return send(res, 200, await inbox(b.vm, "/hold", { mode: b.mode, reason: b.reason, hours: b.hours, by: `${OPERATOR} (dashboard)` }));
  }
  if (url.pathname === "/api/autopilot") {
    if (req.method === "POST") {
      if (!owner) return send(res, 403, { error: "owner only" });
      if ((req.headers["content-type"] || "").indexOf("application/json") !== 0) return send(res, 415, { error: "json only" });
      const b = await readBody(req);
      if (!(await fleetVms()).includes(b.vm) || b.vm === HUB) return send(res, 400, { error: "unknown vm" });
      return send(res, 200, await inbox(b.vm, "/autopilot", { on: !!b.on }));
    }
    const vms = (await fleetVms()).filter((v) => v !== HUB);
    return send(res, 200, { vms: await Promise.all(vms.map((vm) => inbox(vm, "/autopilot"))) });
  }
  if (url.pathname === "/api/beads/show" && req.method === "GET") {
    const vm = url.searchParams.get("vm");
    if (!(await fleetVms()).includes(vm)) return send(res, 400, { error: "unknown vm" });
    return send(res, 200, await inbox(vm, `/beads/show?db=${encodeURIComponent(url.searchParams.get("db") || "")}&id=${encodeURIComponent(url.searchParams.get("id") || "")}`));
  }
  if (url.pathname === "/api/beads/op" && req.method === "POST") {
    if (!owner) return send(res, 403, { error: "owner only" });
    // Same-origin only: the page is behind the exe.dev proxy (operator only); reject cross-site form posts.
    if ((req.headers["content-type"] || "").indexOf("application/json") !== 0) return send(res, 415, { error: "json only" });
    let body; try { body = await readBody(req); } catch (e) { return send(res, 400, { error: String(e) }); }
    if (!(await fleetVms()).includes(body.vm)) return send(res, 400, { error: "unknown vm" });
    const { vm, ...op } = body; op.actor = OPERATOR;
    const r = await inbox(vm, "/beads/op", op);
    beadsSwr(true).invalidate();
    beadsSwr(false).invalidate();
    if (r.ok) broadcastBeadsEvent({ op: op.op, id: r.id || op.id, db: op.db, vm });
    return send(res, 200, r);
  }
  if (url.pathname === "/usage-explorer.mjs") {
    res.writeHead(200, { "content-type": "application/javascript; charset=utf-8", "cache-control": "no-store" }); return res.end(readFileSync(join(HERE, "usage-explorer.mjs")));
  }
  if (url.pathname === "/lifecycle.mjs") {
    res.writeHead(200, { "content-type": "application/javascript; charset=utf-8", "cache-control": "no-store" }); return res.end(readFileSync(join(HERE, "lifecycle.mjs")));
  }
  if (url.pathname === "/v2-views.mjs") {
    res.writeHead(200, { "content-type": "application/javascript; charset=utf-8", "cache-control": "no-store" }); return res.end(readFileSync(join(HERE, "v2-views.mjs")));
  }
  if (url.pathname === "/app.js") {
    res.writeHead(200, { "content-type": "application/javascript; charset=utf-8", "cache-control": "no-store" }); return res.end(readFileSync(join(HERE, "app.js")));
  }
  // every non-API path is a page of the app (stable, linkable URLs: /beads, /beads/<db>/<id>, /merge-queue ...)
  if (req.method === "GET" && !url.pathname.startsWith("/api/") && !/\.[a-z0-9]+$/i.test(url.pathname) || url.pathname === "/index.html") {
    res.writeHead(200, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" }); return res.end(readFileSync(join(HERE, "index.html")));
  }
  res.writeHead(404); res.end("not found");
}).listen(PORT, "0.0.0.0");

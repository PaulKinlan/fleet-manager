// rollup.mjs — all-time token usage on this VM, pre-aggregated per hour x lane x model.
//
// /usage parses whole transcripts (with message text for /trace) and is capped at 62 days; the hub
// alone has ~900 MB of sessions, so "all time" cannot be a re-parse. This keeps a per-file rollup
// on disk (~/.fleet/usage-rollup.json) keyed by path+mtime+size: only files that changed are
// re-read, and only their usage numbers are kept. Entries for files that have since been deleted
// (cleaned-up /tmp sub-agent transcripts) are kept on purpose, so all-time totals never shrink.
// Served as /usage/rollup?since=<ms>&bucket=hour|day; the dashboard's Usage explorer does the rest.
import { statSync, readFileSync, writeFileSync, renameSync, mkdirSync } from "node:fs";
import { join } from "node:path";
import { homedir } from "node:os";
import { files } from "./usage.mjs";

const HOME = homedir();
const STORE = join(HOME, ".fleet", "usage-rollup.json");
const VERSION = 2;
const H = 3600e3;
let db = load();
let running = null, dirty = false, lastRun = 0;
const state = { pending: 0, scanned: 0, done: false };

function load() {
  try { const d = JSON.parse(readFileSync(STORE, "utf8")); if (d.version === VERSION) return d; } catch {}
  return { version: VERSION, files: {} };
}
function save() {
  if (!dirty) return;
  try { mkdirSync(join(HOME, ".fleet"), { recursive: true }); writeFileSync(STORE + ".tmp", JSON.stringify(db)); renameSync(STORE + ".tmp", STORE); dirty = false; } catch {}
}

// One file -> { "hourMs|lane|provider/model": [requests, input, output, cacheRead, cacheWrite, cost] }
export function rollFile(path) {
  const agg = {};
  const isTranscript = path.includes(".pi-subagents") || path.includes("pi-subagents-uid-");
  let lane = null; const pend = [];
  let text; try { text = readFileSync(path, "utf8"); } catch { return agg; }
  for (const line of text.split("\n")) {
    if (!line) continue;
    const info = line.includes('"session_info"');
    if (!lane && !isTranscript && !info && line.includes("Fleet lane: ")) { const m = /Fleet lane: ([\w.-]+)/.exec(line); if (m) lane = m[1]; continue; }
    if (!info && !line.includes('"usage"')) continue;
    let r; try { r = JSON.parse(line); } catch { continue; }
    if (isTranscript) {
      if (r.cwd && !String(r.cwd).startsWith(HOME)) return {}; // copied from another machine
      const m = r.message;
      if (r.recordType !== "message" || !m || m.role !== "assistant") continue;
      const u = r.usage || m.usage; if (!u) continue;
      const cost = typeof r.usage?.cost === "number" ? r.usage.cost : (m.usage?.cost?.total || 0);
      add(agg, r.timestamp || r.ts, `(sub-agent) ${r.agent || "subagent"}`, m.provider, r.model || m.model, u, cost);
      continue;
    }
    if (r.type === "session_info" && r.name) lane = laneName(r.name);
    const m = r.message;
    if (r.type !== "message" || !m || m.role !== "assistant" || !m.usage) continue;
    if (lane) add(agg, r.timestamp, lane, m.provider, m.model, m.usage, m.usage.cost?.total || 0);
    else pend.push(r); // lane is named later in the file
  }
  for (const r of pend) add(agg, r.timestamp, lane || "(other pi session)", r.message.provider, r.message.model, r.message.usage, r.message.usage.cost?.total || 0);
  return agg;
}
// "subagent-reviewer-<uuid>-1" is one run of a sub-agent, not a lane: fold runs by agent type.
const laneName = (n) => { const m = /^subagent-([a-z-]+?)-[0-9a-f]{8}-/.exec(n); return m ? `(sub-agent) ${m[1]}` : n; };
function add(agg, ts, lane, provider, model, u, cost) {
  const t = typeof ts === "number" ? ts : Date.parse(ts); if (!t) return;
  const k = `${Math.floor(t / H) * H}|${lane}|${provider || "?"}/${model || "?"}`;
  const x = agg[k] || (agg[k] = [0, 0, 0, 0, 0, 0]);
  x[0]++; x[1] += u.input || 0; x[2] += u.output || 0; x[3] += u.cacheRead || 0; x[4] += u.cacheWrite || 0; x[5] += cost || 0;
}

// Re-read changed files, yielding between files so the inbox keeps answering while a cold
// rollup (first run on a VM) works through hundreds of MB.
export function refresh() {
  if (running) return running;
  if (Date.now() - lastRun < 30e3 && state.done) return Promise.resolve();
  running = (async () => {
    const list = files(); state.pending = list.length; state.scanned = 0;
    let since = Date.now();
    for (const p of list) {
      state.pending--;
      let st; try { st = statSync(p); } catch { continue; }
      const old = db.files[p];
      if (old && old.m === st.mtimeMs && old.s === st.size) continue;
      db.files[p] = { m: st.mtimeMs, s: st.size, a: rollFile(p) }; dirty = true; state.scanned++;
      await new Promise((r) => setImmediate(r));
      if (Date.now() - since > 20e3) { save(); since = Date.now(); }
    }
    save(); state.done = true; lastRun = Date.now();
  })().finally(() => { running = null; });
  return running;
}

// Rows: [bucketMs, lane, "provider/model", requests, input, output, cacheRead, cacheWrite, cost]
export async function rollup({ since = 0, bucket = "hour", vm, waitMs = 15e3 }) {
  const p = refresh();
  await Promise.race([p, new Promise((r) => setTimeout(r, waitMs))]);
  const B = bucket === "day" ? 86400e3 : H;
  const out = new Map();
  for (const f of Object.values(db.files)) for (const [k, v] of Object.entries(f.a)) {
    const i = k.indexOf("|"), t = +k.slice(0, i);
    if (t + H <= since) continue;
    const rest = k.slice(i + 1), b = Math.floor(t / B) * B, key = b + "|" + rest;
    const x = out.get(key) || out.set(key, [0, 0, 0, 0, 0, 0]).get(key);
    for (let j = 0; j < 6; j++) x[j] += v[j];
  }
  const rows = [...out].map(([k, v]) => { const [t, ...r] = k.split("|"); const model = r.pop(); return [+t, r.join("|"), model, ...v.map((n, j) => j === 5 ? +n.toFixed(6) : n)]; });
  return { vm, bucket, bucket_ms: B, since, warming: !state.done || !!running, files: Object.keys(db.files).length, rows };
}

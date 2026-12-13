// usage-archive.mjs — token usage of VMs that no longer exist (no DOM; tested in
// tests/usage-archive.test.sh).
//
// Token counts were never stored on the hub: each VM kept ~/.fleet/usage-rollup.json and served it at
// /usage/rollup, and the browser asked for it at render time. Deleting a VM therefore deleted its
// usage history, except where a dashboard response happened to be cached on disk. Paul deleted every
// project VM on 2026-11-23; the snapshots that survived are committed under archive/usage/ and shown
// alongside live data, so "all time" still includes the projects that are gone.
//
// Row shape is identical to /api/usage-agg:
//   [bucketMs, vm, lane, "provider/model", requests, input, output, cacheRead, cacheWrite, cost]
//
// Only rows for VMs that are NOT currently in the fleet are used: a live VM's rollup is already
// all-time cumulative, and at day grain a cached day-bucket row would otherwise double-count against
// the live hour-bucket rows.
import { readFileSync, readdirSync, writeFileSync, mkdirSync, statSync } from "node:fs";
import { join, basename, dirname } from "node:path";
import { fileURLToPath } from "node:url";

export const ARCHIVE_DIR = join(dirname(fileURLToPath(import.meta.url)), "..", "archive", "usage");
const tokens = (r) => r[5] + r[6] + r[7] + r[8];

export function dedupe(rows) {
  const best = new Map();
  for (const r of rows) {
    if (!Array.isArray(r) || r.length < 10 || !Number.isFinite(r[0])) continue;
    const k = `${r[0]}|${r[1]}|${r[2]}|${r[3]}`;
    const tok = tokens(r), prev = best.get(k);
    // Snapshots are cumulative: for the same hour/lane/model the later capture always has more, so
    // "most tokens wins" is both the merge rule and the guard against a partial earlier read.
    if (!prev || tok > prev.tok) best.set(k, { r, tok });
  }
  return [...best.values()].map((x) => x.r).sort((a, b) => a[0] - b[0] || String(a[1]).localeCompare(b[1]) || String(a[3]).localeCompare(b[3]));
}

// Read every snapshot in `dir` into one deduplicated row list. Missing directory is not an error.
export function load(dir = ARCHIVE_DIR) {
  const out = { rows: [], sources: [], error: null };
  let names = [];
  try { names = readdirSync(dir).filter((f) => f.endsWith(".json")).sort(); }
  catch (e) { out.error = String(e.message || e); return out; }
  const all = [];
  for (const f of names) {
    let d;
    try { d = JSON.parse(readFileSync(join(dir, f), "utf8")); } catch (e) { out.sources.push({ file: f, error: String(e.message || e) }); continue; }
    const rows = (Array.isArray(d.rows) ? d.rows : []).filter((r) => Array.isArray(r) && r.length >= 10);
    all.push(...rows);
    out.sources.push({ file: f, at: d.at || null, range: d.range || null, bucket: d.bucket || null, rows: rows.length, note: d.note || null });
  }
  out.rows = dedupe(all);
  return out;
}

// Rows the dashboard should use: only VMs the fleet no longer has. `live` is the VM list now.
export function forDeletedVms(archive, live) {
  const up = new Set(live || []);
  return archive.rows.filter((r) => !up.has(r[1]));
}

// What the archive covers, per VM: [first hour, last hour, rows, tokens, cost]. Used for the caption.
export function coverage(rows) {
  const m = new Map();
  for (const r of rows) {
    const x = m.get(r[1]) || { vm: r[1], from: r[0], to: r[0], rows: 0, tokens: 0, cost: 0 };
    x.from = Math.min(x.from, r[0]); x.to = Math.max(x.to, r[0]); x.rows++; x.tokens += tokens(r); x.cost += r[9] || 0;
    m.set(r[1], x);
  }
  return [...m.values()].sort((a, b) => b.tokens - a.tokens);
}

// Chart series for the overview graph (same shape as inbox/usage.mjs picked out of transcripts).
export function series(rows, { since = 0, bucketMs = 3600e3 } = {}) {
  const byVm = new Map();
  for (const r of rows) {
    if (since && r[0] < since - bucketMs) continue;
    const t = Math.floor(r[0] / bucketMs) * bucketMs;
    let v = byVm.get(r[1]); if (!v) byVm.set(r[1], (v = { vm: r[1], series: new Map() }));
    const pt = v.series.get(t) || v.series.set(t, { t, cost: 0, tokens: 0, output: 0, requests: 0, byModel: {} }).get(t);
    pt.cost += r[9] || 0; pt.tokens += tokens(r); pt.output += r[6]; pt.requests += r[4];
    pt.byModel[r[3]] = (pt.byModel[r[3]] || 0) + tokens(r);
  }
  return [...byVm.values()].map((v) => ({ vm: v.vm, series: [...v.series.values()].sort((a, b) => a.t - b.t) }));
}

// ---- CLI: fold a dashboard snapshot into the archive -------------------------------------------
//   node dashboard/usage-archive.mjs add <'/api/usage-agg response.json' | dashboard-cache file>
// Accepts either the raw response or the {at,data} wrapper the dashboard's disk cache writes, and
// writes archive/usage/<date>-<range>.json (idempotent: an existing file of the same name is merged).
function add(src, dir = ARCHIVE_DIR) {
  const raw = JSON.parse(readFileSync(src, "utf8"));
  const d = raw.data && raw.data.rows ? raw.data : raw;
  if (!Array.isArray(d.rows)) throw new Error(`${src}: no rows`);
  const at = d.at ? Date.parse(d.at) : statSync(src).mtimeMs;
  const range = d.range || "snapshot";
  const name = `${new Date(at).toISOString().slice(0, 10)}-${range}.json`;
  let rows = d.rows;
  const p = join(dir, name);
  try { const old = JSON.parse(readFileSync(p, "utf8")); rows = [...old.rows, ...rows]; } catch {}
  mkdirSync(dir, { recursive: true });
  rows = dedupe(rows);
  writeFileSync(p, JSON.stringify({ at, range, bucket: d.bucket || null, rows,
    note: `${d.rows.length} rows captured ${new Date(at).toISOString()}; merged with anything already here.` }));
  const cov = coverage(rows);
  console.log(`${p}: ${rows.length} rows, ${cov.length} VMs, ${(cov.reduce((s, c) => s + c.tokens, 0) / 1e9).toFixed(2)}B tokens`);
}

if (process.argv[1] && basename(process.argv[1]) === "usage-archive.mjs") {
  const [cmd, arg, dir] = process.argv.slice(2);
  if (cmd !== "add" || !arg) { console.error("usage: node dashboard/usage-archive.mjs add <snapshot.json> [dir]"); process.exit(2); }
  add(arg, dir || ARCHIVE_DIR);
}

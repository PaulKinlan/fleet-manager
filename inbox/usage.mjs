// usage.mjs — what the pi lanes (and their sub-agents) on this VM are doing, and what it costs.
//
// Sources (all local files, nothing leaves the VM except via the authenticated inbox endpoints):
//   ~/.pi/agent/sessions/**/*.jsonl                 lane sessions (pi session format v3)
//   **/.pi-subagents/artifacts/*_transcript.jsonl   foreground sub-agent transcripts (pi-subagents)
//   /tmp/pi-subagents-uid-*/**/*.jsonl              background sub-agent transcripts
// Cost is pi's own per-message cost. Models billed elsewhere show tokens only:
// exe.dev-gateway models (exe-dev-*) are billed in exe.dev credits (see `fleet cost`),
// and subscription/plan models (zai, kimi, claude-code, antigravity, chatgpt) cost 0 per token.

import { readdirSync, statSync, readFileSync, existsSync } from "node:fs";
import { join } from "node:path";
import { homedir } from "node:os";

const HOME = homedir();
const cache = new Map(); // path -> {mtimeMs,size,records}

function walk(dir, pred, out = [], depth = 0) {
  if (depth > 6 || !existsSync(dir)) return out;
  let ents; try { ents = readdirSync(dir, { withFileTypes: true }); } catch { return out; }
  for (const e of ents) {
    const p = join(dir, e.name);
    if (e.isDirectory()) { if (e.name !== "node_modules" && e.name !== ".git") walk(p, pred, out, depth + 1); }
    else if (pred(p)) out.push(p);
  }
  return out;
}

export function files() {
  const out = walk(join(HOME, ".pi/agent/sessions"), (p) => p.endsWith(".jsonl"));
  const roots = [join(HOME, "journal"), join(HOME, "worktrees")];
  try { for (const d of readdirSync(HOME)) roots.push(join(HOME, d)); } catch {}
  const seen = new Set();
  for (const r of roots) {
    const a = join(r, ".pi-subagents", "artifacts");
    if (!seen.has(a)) { seen.add(a); walk(a, (p) => p.endsWith("_transcript.jsonl"), out, 5); }
    if (r.endsWith("worktrees") && existsSync(r)) for (const w of readdirSync(r)) walk(join(r, w, ".pi-subagents", "artifacts"), (p) => p.endsWith("_transcript.jsonl"), out, 5);
  }
  try { for (const d of readdirSync("/tmp")) if (d.startsWith("pi-subagents-uid-")) walk(join("/tmp", d), (p) => p.endsWith(".jsonl") && !p.includes("retention"), out); } catch {}
  return out;
}

const short = (s, n) => { s = String(s ?? "").replace(/\s+/g, " ").trim(); return s.length > n ? s.slice(0, n - 1) + "…" : s; };

function summarizeContent(content) {
  const parts = [];
  for (const c of Array.isArray(content) ? content : [{ type: "text", text: content }]) {
    if (c.type === "text" && c.text) parts.push({ kind: "text", text: short(c.text, 400) });
    else if (c.type === "toolCall") {
      const a = c.arguments || {};
      const arg = a.command ?? a.path ?? a.action ?? a.query ?? a.task ?? a.to ?? JSON.stringify(a);
      parts.push({ kind: "tool", tool: c.name, text: short(arg, 200) });
    }
  }
  return parts;
}

// Parse one file into normalized records: {ts, lane, kind:"assistant"|"user"|"tool_result", provider, model, usage, cost, parts}
function parse(path) {
  let st; try { st = statSync(path); } catch { return []; }
  const c = cache.get(path);
  if (c && c.mtimeMs === st.mtimeMs && c.size === st.size) return c.records;
  const records = [];
  let lane = null, sub = null;
  const isTranscript = path.includes(".pi-subagents") || path.includes("pi-subagents-uid-");
  for (const line of readFileSync(path, "utf8").split("\n")) {
    if (!line) continue;
    let r; try { r = JSON.parse(line); } catch { continue; }
    if (isTranscript) {
      if (r.cwd && !String(r.cwd).startsWith(HOME)) return cache.set(path, { mtimeMs: st.mtimeMs, size: st.size, records: [] }), []; // copied from another machine
      if (r.recordType !== "message" || !r.message) continue;
      sub = `${r.agent || "subagent"}:${r.runId || "?"}`;
      const m = r.message;
      records.push({ ts: r.timestamp || new Date(r.ts).toISOString(), lane: null, sub, kind: m.role === "assistant" ? "assistant" : m.role,
        provider: m.provider || null, model: r.model || m.model || null, usage: r.usage || m.usage || null,
        cost: typeof r.usage?.cost === "number" ? r.usage.cost : (m.usage?.cost?.total || 0), parts: summarizeContent(m.content), file: path });
      continue;
    }
    if (r.type === "session_info" && r.name) lane = r.name;
    if (r.type !== "message" || !r.message) continue;
    const m = r.message;
    const kind = m.role === "assistant" ? "assistant" : m.role === "toolResult" ? "tool_result" : m.role;
    records.push({ ts: r.timestamp, lane, sub: null, kind, provider: m.provider || null, model: m.model || null,
      usage: m.usage || null, cost: m.usage?.cost?.total || 0, parts: kind === "tool_result" ? [] : summarizeContent(m.content), file: path });
  }
  // session files: lane name is known only after session_info; backfill
  if (!isTranscript && lane) for (const x of records) if (!x.lane) x.lane = lane;
  cache.set(path, { mtimeMs: st.mtimeMs, size: st.size, records });
  return records;
}

function allRecords(sinceMs) {
  const out = [];
  for (const f of files()) {
    let st; try { st = statSync(f); } catch { continue; }
    if (st.mtimeMs < sinceMs) continue;
    for (const r of parse(f)) if (Date.parse(r.ts) >= sinceMs) out.push(r);
  }
  return out.sort((a, b) => a.ts.localeCompare(b.ts));
}

export function usage({ since = Date.now() - 86400e3, vm, bucketMs }) {
  const rows = new Map();
  let total = 0;
  // time series for charts: bucket -> {cost, tokens, requests, byModel:{model: tokens}}
  const B = bucketMs || ((Date.now() - since) <= 48 * 3600e3 ? 3600e3 : 86400e3);
  const series = new Map();
  for (const r of allRecords(since)) {
    if (r.kind !== "assistant" || !r.usage) continue;
    const t = Math.floor(Date.parse(r.ts) / B) * B;
    const pt = series.get(t) || { t, cost: 0, tokens: 0, output: 0, requests: 0, byModel: {} };
    const tok = (r.usage.input || 0) + (r.usage.output || 0) + (r.usage.cacheRead || 0) + (r.usage.cacheWrite || 0);
    pt.cost += r.cost || 0; pt.tokens += tok; pt.output += r.usage.output || 0; pt.requests++;
    const mk = `${r.provider || "?"}/${r.model || "?"}`; pt.byModel[mk] = (pt.byModel[mk] || 0) + tok;
    series.set(t, pt);
    const who = r.lane || `(sub-agent) ${r.sub?.split(":")[0]}`;
    const key = `${who}|${r.provider || ""}|${r.model || ""}`;
    const x = rows.get(key) || { lane: who, provider: r.provider, model: r.model, requests: 0, input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0, last: r.ts };
    x.requests++; x.input += r.usage.input || 0; x.output += r.usage.output || 0;
    x.cacheRead += r.usage.cacheRead || 0; x.cacheWrite += r.usage.cacheWrite || 0; x.cost += r.cost || 0; x.last = r.ts;
    total += r.cost || 0; rows.set(key, x);
  }
  return { vm, since: new Date(since).toISOString(), bucket_ms: B, cost_usd: total, series: [...series.values()].sort((a, b) => a.t - b.t),
    rows: [...rows.values()].sort((a, b) => b.cost - a.cost || b.requests - a.requests) };
}

export function trace({ since = Date.now() - 3600e3, lane, n = 40, vm }) {
  let recs = allRecords(since).filter((r) => r.kind !== "tool_result" && r.parts.length);
  if (lane) recs = recs.filter((r) => (r.lane || "").endsWith(lane) || (r.sub || "").startsWith(lane));
  return { vm, events: recs.slice(-n).map((r) => ({ ts: r.ts, who: r.lane || `sub:${r.sub}`, kind: r.kind, model: r.model, cost: r.cost || 0, parts: r.parts })) };
}

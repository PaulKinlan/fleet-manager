// usage-explorer.mjs — pure aggregation for the dashboard's Usage explorer (no DOM; tested in
// tests/usage-explorer.test.sh). Input rows come from /api/usage-agg:
//   [bucketMs, vm, lane, "provider/model", requests, input, output, cacheRead, cacheWrite, cost]
export const FIELDS = { requests: 4, input: 5, output: 6, cacheRead: 7, cacheWrite: 8, cost: 9 };
export const value = (r, metric) => metric === "tokens" ? r[5] + r[6] + r[7] + r[8] : r[FIELDS[metric]] || 0;

// A lane's role, from the naming the fleet uses (remote/lanes.sh spawn): imp-* implementer,
// rev-* reviewer, arch* architect, design* designer; sub-agents are "(sub-agent) <type>".
export function role(lane) {
  const l = String(lane || "");
  if (l.startsWith("(sub-agent)")) return "sub-agent: " + l.slice(12);
  if (l.startsWith("(")) return "other";
  const m = /^(coord|merger|imp|rev|arch|design|obs|inv|scout)/.exec(l);
  return m ? ({ imp: "implementer", rev: "reviewer", arch: "architect", design: "designer", obs: "observer", inv: "investigator" }[m[1]] || m[1]) : "other";
}
export function groupKey(r, group) {
  const prov = r[3].split("/")[0];
  return group === "model" ? r[3] : group === "vm" ? r[1] : group === "vmmodel" ? `${r[1]} › ${r[3]}`
    : group === "lane" ? `${r[1]} › ${r[2]}` : group === "role" ? role(r[2]) : group === "provider" ? prov : "fleet";
}
// Bucket start (ms) for a row at hour/day grain. Days, weeks (Monday) and months are UTC.
export function bucketOf(t, bucket) {
  if (bucket === "total") return 0;
  if (bucket === "hour") return t;
  const d = new Date(t); d.setUTCHours(0, 0, 0, 0);
  if (bucket === "week") d.setUTCDate(d.getUTCDate() - ((d.getUTCDay() + 6) % 7));
  if (bucket === "month") d.setUTCDate(1);
  return d.getTime();
}
// Every bucket start from `since` to `now`, so empty periods show as gaps, not as nothing.
export function bucketRange(since, now, bucket, firstSeen) {
  if (bucket === "total") return [0];
  const from = since || firstSeen; if (!from) return [];
  const start = bucketOf(from, bucket), out = [];
  for (let t = start, i = 0; t <= now && i < 5000; i++) {
    out.push(t);
    const d = new Date(t);
    if (bucket === "hour") t += 3600e3; else if (bucket === "day") t += 86400e3; else if (bucket === "week") t += 7 * 86400e3;
    else { d.setUTCMonth(d.getUTCMonth() + 1); t = d.getTime(); }
  }
  return out;
}
export function matches(r, f) {
  return (!f.vm || r[1] === f.vm) && (!f.provider || r[3].split("/")[0] === f.provider) && (!f.model || r[3] === f.model)
    && (!f.lane || String(r[2]).toLowerCase().includes(f.lane.toLowerCase()));
}
// -> { buckets:[t], groups:[{key, total, cells:Map(t->v), detail:{requests,input,...,tokens}}], totals:Map, grand, detail }
export function aggregate(rows, { bucket = "day", group = "model", metric = "tokens", filter = {}, since = 0, now = Date.now() } = {}) {
  const G = new Map(), totals = new Map(); let first = Infinity;
  const blank = () => ({ requests: 0, input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0, tokens: 0 });
  const grandDetail = blank();
  for (const r of rows) {
    if (!matches(r, filter) || (since && r[0] < since - 3600e3)) continue;
    first = Math.min(first, r[0]);
    const k = groupKey(r, group), b = bucketOf(r[0], bucket), v = value(r, metric);
    const g = G.get(k) || G.set(k, { key: k, total: 0, cells: new Map(), detail: blank() }).get(k);
    g.total += v; g.cells.set(b, (g.cells.get(b) || 0) + v); totals.set(b, (totals.get(b) || 0) + v);
    for (const d of [g.detail, grandDetail]) { for (const [f, i] of Object.entries(FIELDS)) d[f] += r[i]; d.tokens += r[5] + r[6] + r[7] + r[8]; }
  }
  const groups = [...G.values()].sort((a, b) => b.total - a.total || b.detail.tokens - a.detail.tokens);
  const buckets = bucketRange(since, now, bucket, first === Infinity ? 0 : first);
  return { buckets, groups, totals, grand: groups.reduce((s, g) => s + g.total, 0), detail: grandDetail, first: first === Infinity ? null : first };
}
// Distinct filter options present in the rows.
export function options(rows) {
  const vm = new Set(), provider = new Set(), model = new Set();
  for (const r of rows) { vm.add(r[1]); model.add(r[3]); provider.add(r[3].split("/")[0]); }
  const s = (x) => [...x].sort();
  return { vm: s(vm), provider: s(provider), model: s(model) };
}
export function toCsv(agg, { bucket, metric, label }) {
  const q = (s) => /[",\n]/.test(String(s)) ? `"${String(s).replace(/"/g, '""')}"` : String(s);
  if (bucket === "total") {
    const h = ["group", "requests", "input", "output", "cacheRead", "cacheWrite", "tokens", "cost"];
    return [h.join(","), ...agg.groups.map((g) => [q(g.key), ...h.slice(1).map((f) => g.detail[f])].join(","))].join("\n") + "\n";
  }
  return [["group", ...agg.buckets.map(label), `total ${metric}`].map(q).join(","),
    ...agg.groups.map((g) => [q(g.key), ...agg.buckets.map((t) => g.cells.get(t) || 0), g.total].join(","))].join("\n") + "\n";
}

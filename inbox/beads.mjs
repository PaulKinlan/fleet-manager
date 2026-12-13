// beads.mjs — expose this VM's beads databases to the hub dashboard (read + Paul's edits).
//
// DBs served are listed in ~/.fleet/beads-dbs, one "name dir" per line (provision/hub-setup write it).
// Every DB syncs through its git remote (refs/dolt/data), which Paul's tmux fleet shares, so this is
// one live view of both fleets. Writes are attributed to BEADS_ACTOR "paul" and pushed right away.

import { execFile, spawn } from "node:child_process";
import { readFileSync, existsSync, writeFileSync, renameSync, unlinkSync } from "node:fs";
import { join } from "node:path";
import { homedir, hostname } from "node:os";

const HOME = homedir();
const ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,80}$/;
const STATUSES = new Set(["open", "in_progress", "blocked", "deferred", "closed", "pinned"]);
const TYPES = new Set(["bug", "feature", "task", "epic", "chore", "decision", "spike", "story", "milestone"]);

export function dbs() {
  const f = join(HOME, ".fleet", "beads-dbs");
  if (!existsSync(f)) return [];
  return readFileSync(f, "utf8").split("\n").map((l) => l.trim()).filter((l) => l && !l.startsWith("#"))
    .map((l) => { const [name, dir] = l.split(/\s+/); return { name, dir: dir.replace(/^~/, HOME) }; })
    .filter((d) => existsSync(join(d.dir, ".beads")));
}

function bd(dir, args, { timeout = 60000, actor } = {}) {
  return new Promise((resolve) => {
    const env = { ...process.env, BD_NON_INTERACTIVE: "1", PATH: `${HOME}/fleet/bin:${HOME}/.local/bin:${process.env.PATH}` };
    if (actor) env.BEADS_ACTOR = actor;
    execFile("bd", args, { cwd: dir, timeout, env, maxBuffer: 32 << 20 }, (err, stdout, stderr) =>
      resolve({ ok: !err, out: String(stdout), err: String(stderr || err || "").split("\n").filter((l) => !/permissions 0755|Warning:/.test(l)).join("\n").trim() }));
  });
}
const parse = (s, d) => { try { return JSON.parse(s); } catch { return d; } };
const db = (name) => dbs().find((d) => d.name === name);

const lastPull = new Map();
// `bd dolt pull` is a git fetch + Dolt merge (seconds of CPU). Only run it when the remote's
// refs/dolt/data actually moved: `git ls-remote` is one small HTTP request. (2026-10-06: the hub's inbox
// was the top CPU user, pulling 8 DBs every 5 min whether anything changed or not.)
const lastRemote = new Map();
function remoteSha(dir) {
  return new Promise((r) => execFile("git", ["-C", dir, "ls-remote", "origin", "refs/dolt/data"], { timeout: 6000 }, (e, o) => r(e ? null : String(o).split(/\s/)[0] || "")));
}
async function pull(d, maxAgeMs) {
  if (Date.now() - (lastPull.get(d.name) || 0) < maxAgeMs) return;
  lastPull.set(d.name, Date.now());
  const sha = await remoteSha(d.dir);
  if (sha !== null && sha === lastRemote.get(d.name)) return;
  const r = await bd(d.dir, ["dolt", "pull"], { timeout: 90000 });
  if (r.ok && sha !== null) {
    lastRemote.set(d.name, sha);
    listCache.clear();
    emitEvent({
      db: d.name,
      op: "sync",
      id: null,
      actor: "remote",
      at: new Date().toISOString(),
    });
  }
}
const pushTimers = new Map();
function pushSoon(d) { // debounce pushes so a burst of edits is one push
  clearTimeout(pushTimers.get(d.name));
  pushTimers.set(d.name, setTimeout(async () => {
    // pull first: the tmux fleet and other lanes push to the same refs/dolt/data
    await bd(d.dir, ["dolt", "pull"], { timeout: 120000 });
    let r = await bd(d.dir, ["dolt", "push"], { timeout: 180000 });
    if (!r.ok) { await bd(d.dir, ["dolt", "pull"], { timeout: 120000 }); r = await bd(d.dir, ["dolt", "push"], { timeout: 180000 }); }
    if (!r.ok) console.error(`beads push failed for ${d.name}: ${r.err.slice(0, 300)}`);
  }, 3000));
}
// background sync so the view tracks the other fleet's edits
setInterval(async () => { for (const d of dbs()) await pull(d, 4 * 60e3); }, 5 * 60e3).unref();   // sequential, not 8 at once

export const dbByName = (name) => db(name);
export { bd as runBd, pushSoon };

// Fields the boards actually render. `bd list --json` sends every bead's full description and
// close reason: 912 KB for 9 DBs on the hub, 1.2 MB through the dashboard, and the browser parses it
// all before anything appears. The detail page fetches one bead with `show`.
const LIST_FIELDS = ["id", "title", "status", "priority", "issue_type", "assignee", "labels", "created_at", "updated_at", "closed_at", "dependency_count", "dependent_count", "comment_count", "parent", "epic_status"];
const slim = (i) => Object.fromEntries(LIST_FIELDS.filter((k) => i[k] !== undefined).map((k) => [k, i[k]]));

// One list per DB, cached. Paul, 2026-10-08: "the UI takes so long to pull back the beads, yet the CLI is
// almost instant." The CLI is instant because it is ONE db; the hub read was 9 `bd list` calls in series
// (~0.7 s each = 6.5 s) plus network fan-out to every VM, and it re-did all of it on every page view.
// Now: parallel across DBs, cached, and a stale copy is served immediately while a refresh runs behind it.
const LIST_TTL = Number(process.env.FLEET_BEADS_TTL_MS || 15000);
const listCache = new Map();   // `${all}` -> { at, data, refreshing }
async function listAll(all) {
  const key = all ? "all" : "open";
  const hit = listCache.get(key);
  if (hit && Date.now() - hit.at < LIST_TTL) return hit.data;
  if (hit?.refreshing) return hit.data;          // serve stale, don't pile on
  const cur = { at: hit?.at || 0, data: hit?.data || [], refreshing: true };
  listCache.set(key, cur);
  try {
    cur.data = await Promise.all(dbs().map(async (d) => {
      // `bd ready` alongside the list: without it an open bead with unmet dependencies looks like
      // Backlog here while /status (which runs ready too) calls it Blocked. The two views must agree.
      const r = await bd(d.dir, ["list", "--json", "--limit", "0", ...(all ? ["--all"] : [])]);
      const issues = parse(r.out, []).map(slim);
      // Only ask for `bd ready` when an open bead actually has dependencies: that is the only case where
      // the list cannot say whether it is startable (the difference between Backlog and Blocked). The
      // hub serialises bd calls (one Dolt writer), so every query skipped is real time on a cold load.
      const needReady = !all && issues.some((i) => i.status === "open" && (i.dependency_count || 0) > 0);
      const rd = needReady ? await bd(d.dir, ["ready", "--json", "--limit", "0"]) : null;
      return { db: d.name, error: r.ok ? undefined : r.err.slice(0, 300), issues,
        ready: rd ? (rd.ok ? parse(rd.out, []).map((i) => i.id) : null) : undefined };
    }));
    cur.at = Date.now();
  } finally { cur.refreshing = false; }
  return cur.data;
}
export function invalidate() { listCache.clear(); }

export async function list({ all = false, fresh = false } = {}) {
  const cached = listCache.get(all ? "all" : "open");
  if (fresh || !cached || Date.now() - cached.at >= LIST_TTL) {
    // `fresh` means "the caller changed something and wants it reflected": re-read now, in parallel.
    if (fresh) listCache.delete(all ? "all" : "open");
    await listAll(all);
    if (fresh) await listAll(!all);            // the other view is stale too after an edit
  }
  return listAll(all);
}

// `bd show` + `bd comments` is ~1.4 s of CPU on the VM (and a bead page re-reads it on every auto
// refresh). Cache the result briefly; every write clears it (see op()).
const showCache = new Map();
const SHOW_TTL = Number(process.env.FLEET_BEADS_SHOW_TTL_MS || 15000);

// Cache bead verdict extracted from comments to avoid repeated bd comments overhead on merge queue polling (fleet-neo6)
const verdictCache = new Map();
const VERDICT_CACHE_TTL = 30000;

// --- Event stream & live journal tailing (PaulKinlan/beads-ui#1) ---
const MAX_EVENTS = 500;
const eventRing = [];
let globalSeq = 0;
const subscribers = new Set();

export function subscribe(fn) {
  subscribers.add(fn);
  return () => subscribers.delete(fn);
}

export function getEventsSince(sinceSeq = 0) {
  const s = Number(sinceSeq) || 0;
  return eventRing.filter((ev) => ev.seq > s);
}

export function emitEvent(ev) {
  const seq = ev.seq !== undefined ? Number(ev.seq) : ++globalSeq;
  if (seq > globalSeq) globalSeq = seq;
  const normalized = {
    db: ev.db,
    seq,
    op: ev.op,
    id: ev.id,
    actor: ev.actor || "",
    issue: ev.issue || null,
    is_blocked: ev.is_blocked ?? (ev.issue ? (ev.issue.dependency_count > 0 && ev.issue.status === "open") : false),
    at: ev.at || new Date().toISOString(),
  };
  eventRing.push(normalized);
  if (eventRing.length > MAX_EVENTS) eventRing.shift();
  for (const sub of subscribers) {
    try { sub(normalized); } catch {}
  }
}

const tailers = new Map();

// `bd events tail --follow` (bd 1.3.0) leaks: each long-lived tailer grows without
// bound (1.7-3.2 GB when the kernel OOM-killed them on 2026-10-17/18). With four
// DBs on the hub that is >8 GB on an 8 GB, swapless VM, and on 2026-10-19 07:10 the
// hub thrashed at 100% CPU until Paul rebooted it. Recycle each tailer when it
// passes an RSS ceiling or a maximum age; it resumes losslessly with --since <seq>.
const TAIL_MAX_RSS_MB = Number(process.env.FLEET_BD_TAIL_MAX_RSS_MB) || 400;
const TAIL_MAX_MIN = Number(process.env.FLEET_BD_TAIL_MAX_MIN) || 60;

export function procRssMb(pid) {
  try {
    const m = readFileSync(`/proc/${pid}/status`, "utf8").match(/^VmRSS:\s+(\d+)\s+kB/m);
    return m ? Number(m[1]) / 1024 : 0;
  } catch { return 0; }
}

export function tailerVerdict({ rssMb, ageMin }, maxRss = TAIL_MAX_RSS_MB, maxMin = TAIL_MAX_MIN) {
  if (rssMb > maxRss) return `rss ${Math.round(rssMb)} MB > ${maxRss} MB`;
  if (ageMin > maxMin) return `age ${Math.round(ageMin)} min > ${maxMin} min`;
  return null;
}

function checkTailers() {
  for (const [name, t] of tailers) {
    const p = t.proc;
    if (!p || !p.pid || t.recycling) continue;
    const why = tailerVerdict({ rssMb: procRssMb(p.pid), ageMin: (Date.now() - t.startedAt) / 60000 });
    if (!why) continue;
    console.log(`beads: recycling bd events tailer for ${name} (pid ${p.pid}, ${why}); resuming at seq ${t.seq}`);
    t.recycling = true;
    try { p.kill("SIGTERM"); } catch {}
    setTimeout(() => { if (t.proc === p) { try { p.kill("SIGKILL"); } catch {} } }, 5000).unref();
  }
}
setInterval(checkTailers, 60000).unref();

function startTailer(d) {
  if (tailers.has(d.name)) return;
  const tailer = { proc: null, seq: 0, backoff: 1000, stopped: false };
  tailers.set(d.name, tailer);

  const run = () => {
    if (tailer.stopped) return;
    const args = ["events", "tail", "--follow"];
    if (tailer.seq > 0) args.push("--since", String(tailer.seq));
    const env = { ...process.env, BD_NON_INTERACTIVE: "1", PATH: `${HOME}/fleet/bin:${HOME}/.local/bin:${process.env.PATH}` };
    const p = spawn("bd", args, { cwd: d.dir, env, stdio: ["ignore", "pipe", "pipe"] });
    tailer.proc = p;
    tailer.startedAt = Date.now();

    let buf = "";
    p.stdout.on("data", (chunk) => {
      buf += chunk.toString();
      const lines = buf.split("\n");
      buf = lines.pop();
      for (const line of lines) {
        if (!line.trim()) continue;
        let ev;
        try { ev = JSON.parse(line); } catch { continue; }
        if (ev.code === "events_journal_truncated") {
          tailer.seq = Math.max(0, (ev.floor || 1) - 1);
          try { p.kill(); } catch {}
          return;
        }
        if (!ev.seq) continue;
        tailer.seq = Number(ev.seq);
        tailer.backoff = 1000;

        if (ev.issue_id) {
          showCache.delete(`${d.name}/${ev.issue_id}`);
          verdictCache.delete(`${d.dir}/${ev.issue_id}`);
        }

        if (ev.issue || ev.op === "delete") {
          const s = ev.issue ? slim(ev.issue) : null;
          for (const key of ["all", "open"]) {
            const entry = listCache.get(key);
            if (entry?.data) {
              const dbItem = entry.data.find((x) => x.db === d.name);
              if (dbItem?.issues) {
                const idx = dbItem.issues.findIndex((i) => i.id === ev.issue_id);
                if (ev.op === "delete") {
                  if (idx !== -1) dbItem.issues.splice(idx, 1);
                  if (Array.isArray(dbItem.ready)) {
                    dbItem.ready = dbItem.ready.filter((id) => id !== ev.issue_id);
                  }
                } else if (s) {
                  const shouldKeep = key === "all" || s.status !== "closed";
                  if (idx !== -1) {
                    if (shouldKeep) dbItem.issues[idx] = s;
                    else dbItem.issues.splice(idx, 1);
                  } else if (shouldKeep) {
                    dbItem.issues.unshift(s);
                  }
                  if (Array.isArray(dbItem.ready)) {
                    const isReady = s.status === "open" && !ev.issue.is_blocked;
                    const rIdx = dbItem.ready.indexOf(s.id);
                    if (isReady && rIdx === -1) dbItem.ready.push(s.id);
                    else if (!isReady && rIdx !== -1) dbItem.ready.splice(rIdx, 1);
                  }
                }
              }
            }
          }
        }

        emitEvent({
          db: d.name,
          seq: ev.seq,
          op: ev.op,
          id: ev.issue_id,
          actor: ev.actor,
          issue: ev.issue ? slim(ev.issue) : null,
          is_blocked: ev.issue?.is_blocked,
          at: ev.ts || ev.timestamp,
        });
      }
    });

    let stderr = "";
    p.stderr.on("data", (chunk) => { stderr += chunk.toString(); });

    p.on("close", () => {
      tailer.proc = null;
      if (tailer.stopped) return;
      if (/events-journal is not enabled|unknown command "events"/i.test(stderr)) {
        tailer.stopped = true;
        return;
      }
      if (tailer.recycling) {
        // deliberate recycle: restart at once, no backoff
        tailer.recycling = false;
        tailer.backoff = 1000;
        setTimeout(run, 500);
        return;
      }
      setTimeout(run, tailer.backoff);
      tailer.backoff = Math.min(tailer.backoff * 2, 30000);
    });
  };

  run();
}

export function syncTailers() {
  if (process.env.FLEET_BEADS_TAIL === "0") return;
  // Project VMs run embedded Dolt on a single project DB. Running a persistent
  // `bd events tail --follow` holds Dolt's gate lock for the stream's lifetime,
  // blocking all local bd reads/writes on the VM (fleet-6c032900). Only the hub
  // (fleet-manager) serves the live dashboard over beads.
  const vm = process.env.FLEET_VM || hostname().split(".")[0];
  const isHub = vm === "fleet-manager";
  if (process.env.FLEET_BEADS_TAIL !== "1") return;

  for (const d of dbs()) {
    startTailer(d);
  }
}
setTimeout(syncTailers, 1000).unref();

const VPFX = "(?:(?:Review(?:er(?:'s)?)?|Verdict|Merge)(?:[*_]+)?[ \\t]+)?";
const VTOK = "VERDICT[*_]*:";
const VERDICT_LINE_RE = new RegExp(`^[ \\t*#_]*${VPFX}${VTOK}(?:[ \\t]*${VPFX}${VTOK})*[ \\t*#_]*(\\S.*)$`, "im");
const NEGATION_PRE_RE = /(?:no|not|never|without|absent|missing|unwritten|pending|awaiting|should|must|would)[ \t\S]{0,80}\bVERDICT[*_]*:/i;
const PLACEHOLDER_RE = /VERDICT[*_]*:[ \t*#_]*(?:<[^>]+>|\[[^\]]*(?:\||\bword\b|\bverdict\b|\bstatus\b|\bplaceholder\b|\btodo\b|\btbd\b)[^\]]*\]|\bTODO\b|\bTBD\b|\bplaceholder\b)/i;
const PIN_SHA_RE = /(?:^|\s|\/|@|:)(?:delta:[^\n.]*\.\.|tip:[ \t]*|@|cleared:[ \t]*|commit[ \t]*:?[ \t]*|sha[ \t]*:?[ \t]*)([0-9a-f]{7,40})\b/i;
const POSITIVE_WORDS_RE = /(?:^|[^a-z])(pass(?:-with-notes)?|ok(?:-with-notes)?|holds|approve|approved)(?:[^a-z]|$)/i;
const NEGATIVE_WORDS_RE = /(?:^|[^a-z])(fail|block)(?:[^a-z]|$)/i;

function parseVerdictToken(str) {
  const s = String(str || "").replace(/[`*]/g, "").trim().toLowerCase();
  // Reject conflicting tokens (e.g. PASS: FAIL, PASS/FAIL, PASS-FAIL, FAIL: PASS) - bin/fleet-land-message lines 234-245
  if (POSITIVE_WORDS_RE.test(s) && NEGATIVE_WORDS_RE.test(s)) return null;
  if (/^pass_with_notes\b/.test(s)) return null;

  const b = "(?:[ \\t:,;.]|\\(|--|$|[ \\t]-)";
  if (new RegExp(`^pass[ \\t-]+with[ \\t-]+notes${b}`).test(s)) return "PASS-with-notes";
  if (new RegExp(`^ok[ \\t-]+with[ \\t-]+notes${b}`).test(s)) return "OK-with-notes";
  if (new RegExp(`^pass${b}`).test(s)) return "PASS";
  if (new RegExp(`^ok${b}`).test(s)) return "OK";
  if (new RegExp(`^holds${b}`).test(s)) return "HOLDS";
  if (new RegExp(`^approved?${b}`).test(s)) return "APPROVE";
  if (new RegExp(`^fail${b}`).test(s)) return "FAIL";
  if (new RegExp(`^block${b}`).test(s)) return "BLOCK";
  return null;
}

async function getBeadVerdict(repoDir, beadId) {
  const key = `${repoDir}/${beadId}`;
  const hit = verdictCache.get(key);
  if (hit && Date.now() - hit.at < VERDICT_CACHE_TTL) return hit.data;
  try {
    const cRes = await bd(repoDir, ["comments", beadId, "--json"]);
    if (!cRes.ok) {
      return { ok: false, latestVerdict: null, verdictSha: null };
    }
    const comments = parse(cRes.out, []);
    if (!Array.isArray(comments)) {
      return { ok: false, latestVerdict: null, verdictSha: null };
    }
    let latestVerdict = null;
    let verdictSha = null;
    for (const c of comments) {
      const text = String(c.text || "");
      for (const line of text.split("\n")) {
        const trimmedLine = line.trim();
        if (!trimmedLine) continue;
        if (PLACEHOLDER_RE.test(trimmedLine)) continue;
        if (NEGATION_PRE_RE.test(trimmedLine)) continue;

        const match = trimmedLine.match(VERDICT_LINE_RE);
        if (match) {
          const token = parseVerdictToken(match[1]);
          if (token === "FAIL" || token === "BLOCK") {
            latestVerdict = "FAIL";
            verdictSha = null;
          } else if (token) {
            // Finding P1: require SHA pin from the same passing verdict comment
            const pinMatch = text.match(PIN_SHA_RE);
            if (pinMatch) {
              latestVerdict = "PASS";
              verdictSha = pinMatch[1].toLowerCase();
            } else {
              latestVerdict = "UNPINNED";
              verdictSha = null;
            }
          }
        }
      }
    }
    const data = { ok: true, hasComments: comments.length > 0, latestVerdict, verdictSha };
    verdictCache.set(key, { at: Date.now(), data });
    return data;
  } catch {
    return { ok: false, latestVerdict: null, verdictSha: null };
  }
}

export async function show(name, id) {
  const d = db(name); if (!d || !ID_RE.test(id)) return { error: "unknown db or bad id" };
  const key = `${name}/${id}`;
  const hit = showCache.get(key);
  if (hit && Date.now() - hit.at < SHOW_TTL) return hit.data;
  let [s, c] = await Promise.all([bd(d.dir, ["show", id, "--json"]), bd(d.dir, ["comments", id, "--json"])]);
  let degraded = false;
  if (!s.ok) {
    await new Promise((r) => setTimeout(r, 500));
    const [s2, c2] = await Promise.all([bd(d.dir, ["show", id, "--json"]), bd(d.dir, ["comments", id, "--json"])]);
    if (s2.ok) {
      s = s2;
      c = c2;
    } else {
      degraded = true;
    }
  }
  if (s.err && /UNVERIFIED|lock contention/i.test(s.err)) {
    degraded = true;
  }
  const data = {
    db: name,
    issue: parse(s.out, [])[0] || null,
    comments: parse(c.out, []),
    error: s.ok ? undefined : s.err,
    ...(degraded ? { degraded: true } : {}),
  };
  if (s.ok && !degraded) showCache.set(key, { at: Date.now(), data });
  return data;
}

// op: {db, op: create|update|comment|close|reopen, id?, title?, description?, priority?, type?, assignee?, status?, labels?, text?, reason?}
export async function op(o, actor = "paul") {
  const d = db(o.db); if (!d) return { ok: false, error: "unknown db" };
  const str = (v, n = 20000) => String(v ?? "").slice(0, n);
  const args = [];
  if (o.op !== "create" && !ID_RE.test(String(o.id))) return { ok: false, error: "bad id" };
  const pri = o.priority !== undefined && o.priority !== "" ? String(o.priority).replace(/^P/i, "") : null;
  if (pri !== null && !/^[0-4]$/.test(pri)) return { ok: false, error: "bad priority" };
  switch (o.op) {
    case "create":
      if (!str(o.title).trim()) return { ok: false, error: "title required" };
      args.push("create", str(o.title, 300), "--silent");
      if (o.description) args.push("-d", str(o.description));
      if (pri !== null) args.push("-p", pri);
      if (o.type) { if (!TYPES.has(o.type)) return { ok: false, error: "bad type" }; args.push("-t", o.type); }
      if (o.assignee) args.push("-a", str(o.assignee, 100));
      if (o.labels) args.push("-l", str(o.labels, 300));
      break;
    case "update":
      args.push("update", o.id);
      if (o.status) { if (!STATUSES.has(o.status)) return { ok: false, error: "bad status" }; args.push("-s", o.status); }
      if (pri !== null) args.push("-p", pri);
      if (o.assignee !== undefined) args.push("-a", str(o.assignee, 100));
      if (o.title) args.push("--title", str(o.title, 300));
      if (o.description !== undefined) args.push("-d", str(o.description));
      if (args.length === 2) return { ok: false, error: "nothing to update" };
      break;
    case "comment":
      if (!str(o.text).trim()) return { ok: false, error: "text required" };
      args.push("comments", "add", o.id, str(o.text));
      break;
    case "close": args.push("close", o.id, ...(o.reason ? ["--reason", str(o.reason, 2000)] : [])); break;
    case "reopen": args.push("reopen", o.id); break;
    default: return { ok: false, error: "bad op" };
  }
  // Paul, 2026-10-09: "updating a bead takes way too long". Measured on the hub: 2 min for one comment.
  // The write itself is ~1 s; the wait was the SYNC in front of it — a `bd dolt pull` (git fetch + Dolt
  // merge) before every edit, plus every bd call on this VM queueing on one flock. The pre-pull only needs
  // to be recent enough that the edit does not silently drop another fleet's work, and any conflict is
  // already handled after the fact by pushSoon's pull/retry. So: pull only when we have not pulled recently
  // (remoteSha check inside pull makes the common case one small ls-remote), never block the response on it,
  // and answer as soon as the local write is durable. bd itself serialises the write.
  await pull(d, 5 * 60e3);
  const r = await bd(d.dir, args, { actor });
  if (!r.ok) return { ok: false, error: r.err.slice(0, 500) };
  pushSoon(d);
  // the edited bead is now the newest thing in the list: refresh both views behind the response
  listCache.clear();
  if (o.id) {
    showCache.delete(`${d.name}/${o.id}`);
    verdictCache.delete(`${d.dir}/${o.id}`);
  }
  listAll(false).catch(() => {});
  const targetId = o.op === "create" ? r.out.trim() : o.id;
  emitEvent({
    db: d.name,
    op: o.op,
    id: targetId,
    actor,
    at: new Date().toISOString(),
  });
  return { ok: true, id: targetId, db: d.name };
}

// Merge queue: beads labelled merge-queue (lanes add it at hand-off) + the fleet/* branches on origin.
export async function mergeQueue(dflt = "main") {
  const out = [];
  let databaseList = dbs();
  if (!databaseList.length) {
    let p = ""; try { p = readFileSync(join(HOME, ".fleet", "project"), "utf8").trim(); } catch {}
    if (p && existsSync(join(HOME, p))) {
      databaseList = [{ name: p.split("/").pop() || p, dir: join(HOME, p) }];
    } else {
      let parkedFile = {}; try { parkedFile = JSON.parse(readFileSync(join(HOME, ".fleet", "parked"), "utf8")); } catch {}
      const parked = Object.entries(parkedFile).map(([pBranch, pData]) => ({
        kind: "branch",
        key: pBranch,
        branch: pBranch,
        reason: pData?.reason || "parked",
        by: pData?.by || null,
        at: pData?.at || null,
        for_bead: pData?.bead || null
      }));
      if (parked.length) out.push({ db: "default", queued: [], branches: [], parked });
      return out;
    }
  }

  let parkedFile = {}; try { parkedFile = JSON.parse(readFileSync(join(HOME, ".fleet", "parked"), "utf8")); } catch {}
  const claimedBranches = new Set();

  for (const d of databaseList) {
    const q = await bd(d.dir, ["list", "--json", "--limit", "0", "--label", "merge-queue"]);
    const fetchOk = await new Promise((r) => execFile("git", ["fetch", "--prune", "-q", "origin", `+refs/heads/${dflt}:refs/remotes/origin/${dflt}`, "+refs/heads/fleet/*:refs/remotes/origin/fleet/*"], { cwd: d.dir, timeout: 60000 }, (e) => r(!e)));
    const branches = await new Promise((resolve) => execFile("git", ["for-each-ref", "--sort=committerdate",
      "--format=%(refname:short)|%(objectname:short)|%(committerdate:iso-strict)|%(authorname)|%(subject)", "refs/remotes/origin/fleet/"],
      { cwd: d.dir, timeout: 20000 }, (e, o) => resolve(e ? [] : String(o).split("\n").filter(Boolean))));
    const rows = [];
    // Parked = a deliberate "not landing this (yet)" decision with a reason: either an explicit park
    // (~/.fleet/parked, via fleet-park / dashboard) or a bead labelled merge-blocked / parked.
    const blockedIds = new Set();
    for (const lbl of ["merge-blocked", "parked"]) {
      const r = await bd(d.dir, ["list", "--json", "--limit", "0", "--all", "--label", lbl]);
      for (const i of parse(r.out, [])) blockedIds.add(i.id);
    }
    const allQueued = parse(q.out, []);
    const queued = allQueued.filter((i) => !blockedIds.has(i.id));
    const parked = [...allQueued.filter((i) => blockedIds.has(i.id)).map((i) => ({ kind: "bead", key: i.id, title: i.title, reason: "bead labelled merge-blocked/parked" }))];
    function escapeRegex(str) {
      return String(str).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    }
    function matchBeadStem(branchName, stem) {
      if (!branchName || !stem) return false;
      return new RegExp(`(^|[-_/])${escapeRegex(stem)}([-_/]|$)`, "i").test(branchName);
    }
    function matchBeadId(text, id) {
      if (!text || !id) return false;
      return new RegExp(`(^|[^a-z0-9._-])${escapeRegex(id)}([^a-z0-9._-]|$)`, "i").test(text);
    }

    const parsedBranches = [];
    for (const line of branches) {
      const [ref, sha, date, author, subject] = line.split("|");
      // unique commits by patch content: a rebased branch whose commits all landed is NOT pending
      const cherry = await new Promise((resolve) => execFile("git", ["cherry", `origin/${dflt}`, ref], { cwd: d.dir, timeout: 20000 }, (e, o) => resolve(e ? null : String(o))));
      if (cherry === null) continue;
      const ahead = cherry.split("\n").filter((l) => l.startsWith("+")).length;
      if (!ahead) continue; // fully landed: pruned hourly by prune-landed.sh
      const behind = await new Promise((resolve) => execFile("git", ["rev-list", "--count", `${ref}..origin/${dflt}`], { cwd: d.dir, timeout: 20000 }, (e, o) => resolve(e ? 0 : +String(o).trim())));
      const branch = ref.replace(/^origin\//, "");
      const bead = queued.find((i) => matchBeadStem(branch, i.id.split("-").pop()) || matchBeadId(subject, i.id))?.id || (subject.match(new RegExp(`${d.name}-[a-z0-9.]+`)) || [])[0] || null;
      const branchCommits = await new Promise((resolve) => execFile("git", ["log", "--format=%H|%s", `origin/${dflt}..${ref}`],
        { cwd: d.dir, timeout: 20000 }, (e, o) => resolve(e ? [] : String(o).split("\n").filter(Boolean))));
      const row = { branch, sha, date, author, subject, ahead, behind, bead, commits: branchCommits, age_min: Math.round((Date.now() - Date.parse(date)) / 60000) };
      parsedBranches.push(row);
      const ids = [bead, ...(subject.match(new RegExp(`${d.name}-[a-z0-9.]+`, "g")) || [])].filter(Boolean);
      if (parkedFile[branch]) {
        if (!claimedBranches.has(branch)) {
          parked.push({ kind: "branch", key: branch, ...row, reason: parkedFile[branch].reason, by: parkedFile[branch].by, at: parkedFile[branch].at, for_bead: parkedFile[branch].bead });
          claimedBranches.add(branch);
        }
      } else if (ids.some((x) => blockedIds.has(x))) {
        parked.push({ kind: "branch", key: branch, ...row, reason: `owning bead ${ids.find((x) => blockedIds.has(x))} is labelled merge-blocked/parked` });
      } else {
        rows.push(row);
      }
    }

    async function checkRebaseDelta(repoDir, dfltBranch, clearedSha, branchSha) {
      if (!repoDir || !dfltBranch || !clearedSha || !branchSha) return "unresolved";
      if (clearedSha === branchSha) return "identical";
      try {
        const hasCleared = await new Promise((r) => execFile("git", ["cat-file", "-e", `${clearedSha}^{commit}`], { cwd: repoDir, timeout: 5000 }, (e) => r(!e)));
        if (!hasCleared) return "unresolved";

        const revBase = await new Promise((r) => execFile("git", ["merge-base", `origin/${dfltBranch}`, clearedSha], { cwd: repoDir, timeout: 5000 }, (e, o) => r(e ? "" : String(o).trim())));
        const tipBase = await new Promise((r) => execFile("git", ["merge-base", `origin/${dfltBranch}`, branchSha], { cwd: repoDir, timeout: 5000 }, (e, o) => r(e ? "" : String(o).trim())));
        if (!revBase || !tipBase) return "unresolved";

        const revOk = await new Promise((r) => execFile("git", ["merge-base", "--is-ancestor", revBase, clearedSha], { cwd: repoDir, timeout: 5000 }, (e) => r(!e)));
        const tipOk = await new Promise((r) => execFile("git", ["merge-base", "--is-ancestor", tipBase, branchSha], { cwd: repoDir, timeout: 5000 }, (e) => r(!e)));
        if (!revOk || !tipOk) return "unresolved";

        const revFilesRes = await new Promise((r) => execFile("git", ["diff", "--name-only", `${revBase}..${clearedSha}`], { cwd: repoDir, timeout: 5000 }, (e, o) => r(e ? { err: e } : { out: String(o).trim() })));
        if (revFilesRes.err) return "unresolved";
        const tipFilesRes = await new Promise((r) => execFile("git", ["diff", "--name-only", `${tipBase}..${branchSha}`], { cwd: repoDir, timeout: 5000 }, (e, o) => r(e ? { err: e } : { out: String(o).trim() })));
        if (tipFilesRes.err) return "unresolved";
        if (!revFilesRes.out || revFilesRes.out !== tipFilesRes.out) return "different";

        const revDiffRes = await new Promise((r) => execFile("git", ["diff", "--binary", `${revBase}..${clearedSha}`], { cwd: repoDir, timeout: 10000, maxBuffer: 10 * 1024 * 1024 }, (e, o) => r(e ? { err: e } : { out: String(o) })));
        if (revDiffRes.err) return "unresolved";
        const tipDiffRes = await new Promise((r) => execFile("git", ["diff", "--binary", `${tipBase}..${branchSha}`], { cwd: repoDir, timeout: 10000, maxBuffer: 10 * 1024 * 1024 }, (e, o) => r(e ? { err: e } : { out: String(o) })));
        if (tipDiffRes.err) return "unresolved";

        if (revDiffRes.out.length > 0 && revDiffRes.out === tipDiffRes.out) {
          return "identical";
        }
        return "different";
      } catch {
        return "unresolved";
      }
    }

    // Attach clearance metadata and sync state to queued beads (fleet-60zh)
    const queuedWithStatus = await Promise.all(queued.map(async (i) => {
      // Finding P2: support multiple cleared labels by preferring matching branch tip or newest pin
      const clearedLabels = (i.labels || []).filter((l) => /^cleared:[0-9a-f]{7,40}$/i.test(l) || /^reviewed:[0-9a-f]{7,40}$/i.test(l));
      const beadIdStem = i.id.split("-").pop();

      // Finding P1: match bead identity first; only evaluate SHA matches among branches attributable to this bead.
      // Selecting an unrelated branch whose tip happens to match cleared_sha would falsely report a stale branch as cleared.
      const attributableBranches = parsedBranches.filter((b) => {
        if (matchBeadId(b.branch, i.id) || matchBeadStem(b.branch, beadIdStem)) return true;
        if (matchBeadId(b.subject, i.id)) return true;
        if (b.commits && b.commits.some((c) => matchBeadId(c.split("|")[1], i.id))) return true;
        if (i.title && i.title.includes(b.branch)) return true;
        return false;
      });

      // Prefer branches whose name explicitly matches the bead over branches that only share historical commits
      const nameMatched = attributableBranches.filter((b) => matchBeadId(b.branch, i.id) || matchBeadStem(b.branch, beadIdStem) || (i.title && i.title.includes(b.branch)));
      const candidates = nameMatched.length > 0 ? nameMatched : attributableBranches;

      // Among candidate attributable branches:
      // 1. Tip match: candidate branch whose tip matches cleared SHA
      const tipMatch = clearedLabels.length > 0 ? candidates.find((b) => {
        return clearedLabels.some((l) => {
          const s = l.split(":")[1];
          return s && (b.sha.startsWith(s) || s.startsWith(b.sha));
        });
      }) : null;

      // 2. Commit history match: candidate branch whose history contains cleared SHA
      const commitHistoryMatch = clearedLabels.length > 0 ? candidates.find((b) => {
        return b.commits && clearedLabels.some((l) => {
          const s = l.split(":")[1];
          return b.commits.some((c) => {
            const fullSha = c.split("|")[0];
            return fullSha && (fullSha.startsWith(s) || s.startsWith(fullSha));
          });
        });
      }) : null;

      const matchedBranch = tipMatch || commitHistoryMatch || candidates[0] || null;

      let cleared_sha = null;
      if (clearedLabels.length > 0) {
        if (matchedBranch) {
          const match = clearedLabels.find((l) => {
            const s = l.split(":")[1];
            return matchedBranch.sha.startsWith(s) || s.startsWith(matchedBranch.sha);
          });
          cleared_sha = (match || clearedLabels[clearedLabels.length - 1]).split(":")[1];
        } else {
          cleared_sha = clearedLabels[clearedLabels.length - 1].split(":")[1];
        }
      }

      let branch_name = null;
      let branch_sha = null;
      let sync_state = "unpinned";
      let rebased = false;

      // fleet-neo6: cross-reference bead comments for verdict and pin to prevent false cleared
      const beadVerdict = await getBeadVerdict(d.dir, i.id);
      const isReviewFailed = (i.labels || []).includes("review-failed") || beadVerdict.latestVerdict === "FAIL";
      const isVerifiedPass = beadVerdict.ok && beadVerdict.latestVerdict === "PASS" && Boolean(beadVerdict.verdictSha);

      // If verdict comment pinned a specific SHA, verdict comment is authoritative over label
      if (beadVerdict.verdictSha) {
        cleared_sha = beadVerdict.verdictSha;
      }

      if (matchedBranch) {
        branch_name = matchedBranch.branch;
        branch_sha = matchedBranch.sha;
        if (isReviewFailed) {
          sync_state = "review_failed";
        } else if (!fetchOk || !beadVerdict.ok) {
          // If remote fetch failed or comments read failed, freshness is unverified: report unknown rather than false cleared
          sync_state = "unknown";
        } else if (beadVerdict.latestVerdict === "UNPINNED") {
          // Review verdict comment was positive but carried no commit SHA pin
          sync_state = "unpinned";
        } else if (cleared_sha) {
          if (!isVerifiedPass) {
            // Bead carries cleared_sha pin but lacks verified passing review verdict
            sync_state = "unreviewed";
          } else if (branch_sha.startsWith(cleared_sha) || cleared_sha.startsWith(branch_sha)) {
            sync_state = "cleared";
          } else {
            const deltaCheck = await checkRebaseDelta(d.dir, dflt, cleared_sha, branch_sha);
            if (deltaCheck === "identical") {
              sync_state = "cleared";
              rebased = true;
            } else if (deltaCheck === "unresolved") {
              sync_state = "unknown";
            } else {
              sync_state = "stale";
            }
          }
        } else {
          sync_state = "unpinned";
        }
      } else {
        // Finding P1: never report cleared when branch cannot be identified
        if (isReviewFailed) {
          sync_state = "review_failed";
        } else if (!fetchOk) {
          sync_state = "unknown";
        } else {
          sync_state = "no_branch";
        }
      }

      return {
        ...i,
        cleared_sha,
        branch: branch_name,
        branch_sha,
        sync_state,
        rebased
      };
    }));
    // Include non-fleet parked branches that match this database prefix
    for (const [pBranch, pData] of Object.entries(parkedFile)) {
      if (!claimedBranches.has(pBranch) && pData?.bead && pData.bead.startsWith(`${d.name}-`)) {
        parked.push({
          kind: "branch",
          key: pBranch,
          branch: pBranch,
          reason: pData?.reason || "parked",
          by: pData?.by || null,
          at: pData?.at || null,
          for_bead: pData?.bead || null
        });
        claimedBranches.add(pBranch);
      }
    }
    out.push({ db: d.name, fetch_ok: fetchOk, queued: queuedWithStatus.filter((i) => i.status !== "closed"), branches: rows, parked });
  }

  // Any remaining global parked branches appear exactly once in the first database (fleet-je9e)
  if (out.length > 0) {
    for (const [pBranch, pData] of Object.entries(parkedFile)) {
      if (!claimedBranches.has(pBranch)) {
        out[0].parked.push({
          kind: "branch",
          key: pBranch,
          branch: pBranch,
          reason: pData?.reason || "parked",
          by: pData?.by || null,
          at: pData?.at || null,
          for_bead: pData?.bead || null
        });
        claimedBranches.add(pBranch);
      }
    }
  }

  return out;
}

const FORBIDDEN_BRANCH_CHARS = new Set([" ", "\t", "\n", "\r", "~", "^", ":", "?", "*", "[", "\\"]);

function isValidBranch(b) {
  if (!b || typeof b !== "string") return false;
  const s = b.trim();
  if (s.length === 0 || s.length > 250) return false;
  if (s === "@" || s.startsWith("-") || s.startsWith("/") || s.endsWith("/") || s.endsWith(".")) return false;
  if (s.includes("..") || s.includes("@{") || s.includes("//")) return false;
  const parts = s.split("/");
  for (const part of parts) {
    if (!part || part.startsWith(".") || part.endsWith(".lock")) return false;
  }
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    if (code < 32 || code === 127 || FORBIDDEN_BRANCH_CHARS.has(s[i])) return false;
  }
  return true;
}

// Explicit park/unpark of a branch: a recorded decision, not a silence (fleet-je9e).
export function park({ branch, reason, bead, by, unpark }) {
  const f = join(HOME, ".fleet", "parked");
  const p = Object.create(null);
  if (existsSync(f)) {
    try {
      const content = readFileSync(f, "utf8").trim();
      if (content) {
        const raw = JSON.parse(content);
        if (raw && typeof raw === "object" && !Array.isArray(raw)) {
          for (const k of Object.getOwnPropertyNames(raw)) p[k] = raw[k];
        } else {
          return { ok: false, error: "parked ledger is corrupted (not a JSON object); refusing to overwrite" };
        }
      }
    } catch (e) {
      return { ok: false, error: `failed to parse parked ledger: ${e.message}; refusing to overwrite` };
    }
  }
  const b = String(branch || "").trim();
  if (!isValidBranch(b)) {
    return { ok: false, error: "invalid branch name" };
  }
  if (unpark) delete p[b];
  else {
    if (!String(reason || "").trim()) return { ok: false, error: "reason required" };
    p[b] = {
      reason: String(reason).slice(0, 500),
      bead: bead ? String(bead).slice(0, 80) : null,
      by: String(by || "?").slice(0, 80),
      at: new Date().toISOString()
    };
  }
  const tmp = `${f}.tmp.${process.pid}`;
  try {
    writeFileSync(tmp, JSON.stringify(p, null, 1) + "\n");
    renameSync(tmp, f);
  } catch (e) {
    try { unlinkSync(tmp); } catch {}
    return { ok: false, error: `failed to write parked ledger: ${e.message}` };
  }
  return { ok: true, branch: b, parked: !unpark, entry: p[b] || null };
}

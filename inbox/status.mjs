// status.mjs — everything the hub watchdog needs to judge this VM, gathered deterministically.
import { execFile } from "node:child_process";
import { readdirSync, readFileSync, statSync, existsSync, openSync, readSync, closeSync } from "node:fs";
import { join } from "node:path";
import net from "node:net";

// How many bin/fleet-heavy slots are held right now (gates, builds). flock is the authority, as in fleet-heavy
// itself: a slot file counts iff /proc/locks has a FLOCK on its inode. The pool scaler reads this to grow a
// pool before a gate starts crawling (watchdog/pool-scale.mjs).
function heavyHeld() {
  try {
    const locked = new Set(readFileSync("/proc/locks", "utf8").split("\n").filter((l) => / FLOCK /.test(l)).map((l) => l.trim().split(/\s+/).find((f) => /^[0-9a-f]+:[0-9a-f]+:\d+$/.test(f))?.split(":")[2]).filter(Boolean));
    let n = 0;
    for (const d of readdirSync("/tmp").filter((x) => x.startsWith("fleet-heavy"))) {
      for (const f of readdirSync(join("/tmp", d)).filter((x) => /^slot\d+$/.test(x))) {
        try { if (locked.has(String(statSync(join("/tmp", d, f)).ino))) n++; } catch {}
      }
    }
    return n;
  } catch { return null; }
}
import { stage, isCoordination } from "./lifecycle.mjs";
import { homedir, loadavg, totalmem, freemem, cpus } from "node:os";

const HOME = homedir();
const LD = join(HOME, ".fleet", "lanes");
const SDK_SOCK = join(HOME, ".fleet", "sdk-host.sock");

// fleet-74z1e: WHICH LANES THE SHARED HOST ACTUALLY HOLDS A SESSION FOR.
// The sdk host (sdk-host/host.mjs) serves EVERY lane from ONE process, so every lane's state file names the
// same pid. That makes a lane's liveness unreadable from a pid: `running` and `pi_alive` both derive from that
// one host, so a consumer asking for `running && pi_alive === false` asks a contradiction and can never fire.
// The independent fact is SESSION PRESENCE, and the host is the only thing that knows it - its own view, asked
// live, not a field it may have forgotten to update. null means THE HOST COULD NOT BE ASKED, which is not the
// same answer as "this lane has no session": an unavailable instrument must never read as a defect.
function hostSessions(timeoutMs = 1500) {
  return new Promise((resolve) => {
    if (!existsSync(SDK_SOCK)) return resolve(null);
    let sock, done = false;
    const finish = (v) => { if (done) return; done = true; try { sock?.destroy(); } catch {} resolve(v); };
    const timer = setTimeout(() => finish(null), timeoutMs);
    try { sock = net.connect(SDK_SOCK); } catch { clearTimeout(timer); return resolve(null); }
    let buf = "";
    sock.on("connect", () => { try { sock.write(JSON.stringify({ cmd: "list" }) + "\n"); } catch { clearTimeout(timer); finish(null); } });
    sock.on("data", (d) => {
      buf += d; const i = buf.indexOf("\n"); if (i < 0) return;
      clearTimeout(timer);
      try {
        const r = JSON.parse(buf.slice(0, i));
        finish(Array.isArray(r?.out) ? new Set(r.out.map((x) => x?.lane).filter(Boolean)) : null);
      } catch { finish(null); }
    });
    sock.on("error", () => { clearTimeout(timer); finish(null); });
    sock.on("close", () => { clearTimeout(timer); finish(null); });
  });
}
const sh = (cmd, args, opts = {}) => new Promise((resolve) =>
  execFile(cmd, args, { timeout: 30000, maxBuffer: 16 << 20, ...opts }, (e, o) => resolve(e ? "" : String(o))));
async function diskStatus() {
  // Measure the filesystem holding Fleet's home directory, not necessarily /.
  const df = await sh("df", ["-P", HOME], { timeout: 2000, env: { ...process.env, LC_ALL: "C" } });
  const pct = Number(df.split("\n")[1]?.match(/^\s*.+?\s+\d+\s+\d+\s+-?\d+\s+(\d+)%\s+\S/)?.[1]);
  let disk_pressure = null;
  try {
    const { at, reclaimedBytes, totalReclaimedBytes } = JSON.parse(readFileSync(join(HOME, ".fleet", "disk-pressure.json"), "utf8"));
    if (typeof at === "string" && /^\d{4}-\d{2}-\d{2}T/.test(at) && Number.isFinite(Date.parse(at))
      && [reclaimedBytes, totalReclaimedBytes].every((n) => Number.isFinite(n) && n >= 0)) {
      disk_pressure = { at, reclaimedBytes, totalReclaimedBytes };
    }
  } catch {} // Optional cleanup history never substitutes for current df usage.
  return { disk_used_pct: Number.isFinite(pct) ? pct : null, disk_pressure };
}
const readConf = (f) => Object.fromEntries(readFileSync(f, "utf8").split("\n").filter((l) => l.includes("="))
  .map((l) => { const i = l.indexOf("="); return [l.slice(0, i), l.slice(i + 1).replace(/^'|'$/g, "").replace(/^"|"$/g, "")]; }));

// Dialog/stuck-screen signatures we've seen pi lanes sit on forever.
const STUCK = [/Trust project folder\?/, /Use exe\.dev LLM integrations\?/, /↑↓ navigate\s+enter select/, /Press any key/i, /\(y\/N\)\s*$/m];
// provider errors by KIND (fleet-zxh): only money/auth need a human; overload/rate limits are transient and
// lane-host fails over by itself.
const ERR_RE = /insufficient|balance|quota|credit|payment|402|429|rate.?limit|usage limit|exceeded|overloaded|unauthori[sz]ed|401|403|invalid api key|expired/i;
const MONEY_RE = /insufficient|balance|credit|payment|\b402\b|quota|usage limit/i;
const AUTH_RE = /unauthori[sz]ed|\b401\b|\b403\b|invalid api key|expired|not logged in/i;

function sessionFileFor(sid) {
  const root = join(HOME, ".pi/agent/sessions");
  if (!existsSync(root)) return null;
  for (const d of readdirSync(root)) {
    try { const f = readdirSync(join(root, d)).find((x) => x.endsWith(`_${sid}.jsonl`)); if (f) return join(root, d, f); } catch {}
  }
  return null;
}

async function descendants(pid) {
  const ps = await sh("ps", ["-eo", "pid=,ppid=,etimes=,comm=,args="]);
  const rows = ps.split("\n").map((l) => l.trim().match(/^(\d+)\s+(\d+)\s+(\d+)\s+(\S+)\s+(.*)$/)).filter(Boolean)
    .map((m) => ({ pid: +m[1], ppid: +m[2], etimes: +m[3], comm: m[4], args: m[5] }));
  const kids = new Map(); for (const r of rows) { if (!kids.has(r.ppid)) kids.set(r.ppid, []); kids.get(r.ppid).push(r); }
  const out = []; const seen = new Set();
  const stack = [pid];
  while (stack.length > 0 && out.length < 5000) {
    const p = stack.pop();
    for (const k of kids.get(p) || []) {
      if (seen.has(k.pid) || k.pid === p) continue;
      seen.add(k.pid);
      out.push(k);
      stack.push(k.pid);
    }
  }
  return out;
}

// Current context size of a lane: the last assistant message's usage in its session file.
function contextOf(sf) {
  if (!sf) return null;
  try {
    const size = statSync(sf).size, n = Math.min(size, 400000), buf = Buffer.alloc(n), fd = openSync(sf, "r");
    readSync(fd, buf, 0, n, size - n); closeSync(fd);
    const lines = buf.toString("utf8").split("\n").reverse();
    for (const l of lines) {
      if (!l.includes('"usage"') || !l.includes('"assistant"')) continue;
      let r; try { r = JSON.parse(l); } catch { continue; }
      const m = r.message || {}, u = m.usage; if (!u || m.role !== "assistant") continue;
      const tokens = (u.input || 0) + (u.cacheRead || 0) + (u.cacheWrite || 0) + (u.output || 0);
      let windows = {}; try { windows = JSON.parse(readFileSync(join(HOME, ".fleet/model-windows.json"), "utf8")); } catch {}
      const window = windows[`${m.provider}/${m.model}`] || null;
      return { tokens, window, pct: window ? Math.round(100 * tokens / window) : null, model: `${m.provider}/${m.model}` };
    }
  } catch {}
  return null;
}

const beadsCache = { at: 0, data: null };
export async function status({ vm = "fleet-manager", intercomCli } = {}) {
  const now = Date.now();
  // Headless lanes: lane-host writes <lane>.state.json {host_pid, pid, busy, ...}; systemd owns liveness.
  const alive = (pid) => { try { process.kill(pid, 0); return true; } catch { return false; } };
  const hostState = (lane) => { try { const st = JSON.parse(readFileSync(join(LD, `${lane}.state.json`), "utf8")); return st.host_pid && alive(st.host_pid) ? st : null; } catch { return null; } };
  // asked ONCE per status call: the set of lanes the live shared host holds a session for, or null when it
  // is not an sdk host / cannot be asked (fleet-74z1e).
  const hostLanes = await hostSessions();
  let roster = [];
  // (no intercom roster: lanes are headless; lane-host state files carry busy/idle)
  const lanes = [];
  for (const f of existsSync(LD) ? readdirSync(LD).filter((x) => x.endsWith(".conf")) : []) {
    const lane = f.slice(0, -5), conf = readConf(join(LD, f));
    const stopped = existsSync(join(LD, `${lane}.stop`));
    const hs = hostState(lane); const pid = hs ? hs.host_pid : null;
    let sid = null; try { sid = readFileSync(join(LD, `${lane}.sid`), "utf8").trim(); } catch {}
    const sf = sid ? sessionFileFor(sid) : null;
    const lastEvent = sf ? statSync(sf).mtimeMs : null;
    let screen = "", stuck = hs?.stuck || null, children = [];
    if (pid) {
      // dialogs are auto-cancelled by lane-host, so a lane can't be "stuck on a dialog" any more
      // pi's own children that are real work (exclude the intercom broker / mcp helpers)
      // real work under the lane = anything except pi itself, the supervisor loop and long-lived helpers
      const laneOfPid = (p) => { try { return (readFileSync(`/proc/${p}/environ`, "utf8").split("\0").find((e) => e.startsWith("FLEET_LANE=")) || "").slice(11); } catch { return ""; } };
      children = (await descendants(pid)).filter((c) => !/--session-id|run-lane\.sh|broker|mcp|intercom|esbuild|tsx\/|cli\.mjs/.test(c.args))
        .filter((c) => hs?.host !== "sdk" || laneOfPid(c.pid) === lane)   // sdk host: one pid for all lanes
        .map((c) => ({ comm: c.comm, secs: c.etimes, args: c.args.slice(0, 120) }));
    }
    const r = roster.find((s) => s.name === `${vm}-${lane}`);
    // activity = most recent of the session file write and lane-host's last RPC event
    const hostEv = hs?.last_event_at ? Date.parse(hs.last_event_at) : null;
    const act = Math.max(lastEvent || 0, hostEv || 0) || null;
    // fleet-omee: resolve last completed turn age from state.json or tail of turns.jsonl
    let lastTurn = hs?.last_turn_at ? Date.parse(hs.last_turn_at) : null;
    if (!lastTurn) {
      const tf = join(LD, `${lane}.turns.jsonl`);
      if (existsSync(tf)) {
        try {
          const st = statSync(tf);
          if (st.size > 0) {
            const n = Math.min(st.size, 4096), buf = Buffer.alloc(n);
            const fd = openSync(tf, "r"); readSync(fd, buf, 0, n, st.size - n); closeSync(fd);
            const lines = buf.toString("utf8").trim().split("\n");
            for (let j = lines.length - 1; j >= 0; j--) {
              try {
                const rec = JSON.parse(lines[j]);
                if (rec?.at) { lastTurn = Date.parse(rec.at); break; }
              } catch {}
            }
          }
        } catch {}
      }
    }
    const lastTurnMin = lastTurn && Number.isFinite(lastTurn) ? Math.max(0, Math.round((now - lastTurn) / 60000)) : null;
    const sinceMs = hs?.since ? Date.parse(hs.since) : null;
    const sessionMin = sinceMs && Number.isFinite(sinceMs) ? Math.max(0, Math.round((now - sinceMs) / 60000)) : null;
    const turnStartMs = hs?.turn_start_at ? Date.parse(hs.turn_start_at) : null;
    const turnAgeMin = turnStartMs && Number.isFinite(turnStartMs) ? Math.max(0, Math.round((now - turnStartMs) / 60000)) : null;
    const piAlive = hs ? (hs.host === "sdk" ? true : (hs.pid ? alive(hs.pid) : false)) : false;
    // fleet-74z1e: the lane-level fact the watchdog needs. For a lane on the shared sdk host, the pid is the
    // HOST's, so the honest answer is the host's own account of whether this lane has a session (null when it
    // could not be asked). For a per-lane host the lane's own process IS the session, so its pid is the answer.
    // No live host at all means no session.
    const session = hs ? (hs.host === "sdk" ? (hostLanes ? hostLanes.has(lane) : null) : (hs.pid ? alive(hs.pid) : false)) : false;
    const isRunning = !!pid;
    // detached fleet-gate jobs this lane is waiting on (/tmp/<lane>-<name>.pid without .exit, pid alive)
    let gates = 0;
    try { for (const f of readdirSync("/tmp").filter((x) => x.startsWith(`${lane}-`) && x.endsWith(".pid"))) {
      const base = join("/tmp", f.slice(0, -4)); if (existsSync(base + ".exit")) continue;
      const gp = +readFileSync(join("/tmp", f), "utf8").trim(); if (gp && alive(gp)) gates++; } } catch {}
    const curModel = hs?.model || (() => { try { return readFileSync(join(LD, `${lane}.model`), "utf8").trim(); } catch { return null; } })() || conf.MODEL || null;
    lanes.push({ lane, role: conf.ROLE, model: curModel, bead: conf.BEAD || null, stopped, running: isRunning,
      session, pi_alive: piAlive, intercom: hs ? (hs.busy ? "busy" : "idle") : (r ? r.status : null), context: contextOf(sf),
      last_event_min: act ? Math.round((now - act) / 60000) : null,
      last_turn_min: lastTurnMin, session_min: sessionMin, turn_age_min: turnAgeMin,
      busy: hs ? !!hs.busy : null, gates, model_now: hs?.model || curModel,
      stuck, children: children.slice(0, 8) });
  }
  // pending mail age
  const pdir = join(HOME, ".fleet/spool/pending");
  const pend = existsSync(pdir) ? readdirSync(pdir).map((f) => { try { return JSON.parse(readFileSync(join(pdir, f), "utf8")); } catch { return null; } }).filter(Boolean) : [];
  // beads (project VMs)
  let project = null; try { project = readFileSync(join(HOME, ".fleet/project"), "utf8").trim(); } catch {}
  let beads = null;
  // FLEET_BEADS=off (Paul 2026-12-12): no beads queries at all; the watchdog's bead rules see beads === null.
  let beadsOff = false;
  try { beadsOff = /^\s*(?:export\s+)?FLEET_BEADS=["']?off/m.test(readFileSync(join(HOME, ".fleet/local.conf"), "utf8")); } catch {}
  if (project && !beadsOff && existsSync(join(HOME, project, ".beads"))) {
    const cwd = join(HOME, project), env = { ...process.env, BD_NON_INTERACTIVE: "1", PATH: `${HOME}/fleet/bin:${HOME}/.local/bin:${process.env.PATH}` };
    const parse = (s) => { try { return JSON.parse(s); } catch { return []; } };
    // Distinguish "this query returned nothing" from "this query could not be read"
    // (stale DB, erroring bd, bad flag): both come back as [] from parse(), which is the
    // same ambiguity class as a scorecard reading. Behaviour stays conservative either way
    // (an unreadable parked query excludes nothing), but the payload says which it was.
    const parseStrict = (s) => { try { const v = JSON.parse(s); return Array.isArray(v) ? v : null; } catch { return null; } };
    // ONE list + ONE ready, cached 5 min (fleet-jqg/c7m: four unbounded bd queries every 60 s cost
    // 55-65% of a core on 2-vCPU VMs). The watchdog sweeps every 5 min, so fresher data buys nothing.
    if (!beadsCache.data || now - beadsCache.at > 5 * 60e3) {
      beadsCache.at = now; // Prevent retry thrashing on slow/timed-out queries
      const allArr = parseStrict(await sh("bd", ["list", "--json", "--limit", "0"], { cwd, env }));
      const readyArr = parseStrict(await sh("bd", ["ready", "--json", "--limit", "0"], { cwd, env }));
      if (allArr || readyArr) {
        beadsCache.data = beadsCache.data || {};
        if (allArr) beadsCache.data.allArr = allArr;
        if (readyArr) beadsCache.data.readyArr = readyArr;
        beadsCache.updated_at = now;
      } else if (beadsCache.updated_at && (now - beadsCache.updated_at > 20 * 60e3)) {
        // Expire stale cache if queries fail continuously for >20m
        beadsCache.data = null;
      }
    }
    const allArr = beadsCache.data?.allArr || [], ready = beadsCache.data?.readyArr || [];
    const inprog = allArr.filter((i) => i.status === "in_progress");
    const parkedArr = beadsCache.data ? allArr.filter((i) => (i.labels || []).includes("no-auto")) : null;
    const parked = new Set((parkedArr || []).map((i) => i.id));
    const readyable = ready.filter((i) => !parked.has(i.id));
    const queue = allArr.filter((i) => (i.labels || []).includes("merge-queue"));
    const localLaneNames = new Set(lanes.map((l) => l.lane));
    const ours = inprog.filter((i) => {
      const a = i.assignee || "";
      return a.startsWith(`${vm}-`) || localLaneNames.has(a);
    });
    beads = {
      in_flight: ours.map((i) => ({
        id: i.id,
        assignee: (i.assignee || "").startsWith(`${vm}-`) ? i.assignee : `${vm}-${i.assignee}`,
        title: i.title.slice(0, 80),
        labels: i.labels || [],
        updated_min: Math.round((now - Date.parse(i.updated_at)) / 60000)
      })),
      ready_unassigned: readyable.filter((i) => !i.assignee && i.issue_type !== "epic" && !/merge-slot/.test(i.id) && !(i.labels || []).some((l) => /^(fleet-board|branch-triage)$/.test(l))).length,   // coordination beads aren't work (fleet-bv7q)
      ready_noauto: ready.filter((i) => parked.has(i.id) && !i.assignee && i.issue_type !== "epic").length,
      parked_query: parkedArr === null ? "unavailable" : "ok",
      merge_queue: queue.map((i) => ({ id: i.id, updated_min: Math.round((now - Date.parse(i.updated_at)) / 60000) })),
      // Work the author says is DONE and nobody has reviewed yet (label in_review/needs-review).
      // The watchdog nudges coord to route a cross-family review (Paul, 2026-10-08: a reviewer role
      // that reviews finished work and files beads for what it finds).
      in_review: allArr.filter((i) => stage(i) === "review" && !(i.labels || []).some((l) => /^(cleared:.*|reviewed|merge-queue)$/.test(l))).map((i) => ({ id: i.id, title: (i.title || "").slice(0, 70), assignee: i.assignee || null, labels: i.labels || [], updated_min: Math.round((now - Date.parse(i.updated_at)) / 60000) })),
      // counts per lifecycle stage (lifecycle.mjs); bd's "ready" = open+unblocked, which is BACKLOG
      stages: (() => { const c = {}; const readyIds = new Set(ready.map((i) => i.id));
        for (const i of allArr) { if (isCoordination(i) || i.issue_type === "epic") continue;
          let st = stage(i); if (st === "backlog" && i.status === "open" && !readyIds.has(i.id)) st = "blocked"; c[st] = (c[st] || 0) + 1; }
        return c; })(),
    };
  }
  // provider errors in the last 30 min (lane sessions + sub-agent transcripts)
  const errors = {}; const since = now - 30 * 60e3;
  const files = [];
  const root = join(HOME, ".pi/agent/sessions");
  if (existsSync(root)) for (const d of readdirSync(root)) { try { for (const f of readdirSync(join(root, d))) if (f.endsWith(".jsonl")) files.push(join(root, d, f)); } catch {} }
  for (const d of [join(HOME, "journal/.pi-subagents/artifacts"), ...(project ? [join(HOME, project, ".pi-subagents/artifacts")] : [])])
    if (existsSync(d)) for (const f of readdirSync(d)) if (f.endsWith(".jsonl")) files.push(join(d, f));
  for (const f of files) {
    let st; try { st = statSync(f); } catch { continue; } if (!st.isFile() || st.mtimeMs < since) continue;
    let txt; try { const n = Math.min(st.size, 262144), buf = Buffer.alloc(n), fd = openSync(f, "r"); readSync(fd, buf, 0, n, st.size - n); closeSync(fd); txt = buf.toString("utf8"); } catch { continue; }
    for (const line of txt.split("\n")) {
      if (!line.includes('"stopReason":"error"')) continue;
      let r; try { r = JSON.parse(line); } catch { continue; }
      const m = r.message || {}; const ts = Date.parse(r.timestamp || m.timestamp || 0); if (ts < since) continue;
      const msg = String(m.errorMessage || r.errorMessage || ""); const prov = m.provider || r.provider || (r.model ? "subagent:" + r.model : "?");
      const e = errors[prov] ||= { count: 0, quota_like: 0, money: 0, auth: 0, transient: 0, sample: "" }; e.count++;
      if (/overloaded|try again later|temporarily|\b5\d\d\b|\b429\b|rate.?limit|too many requests/i.test(msg) && !MONEY_RE.test(msg.replace(/rate.?limit/ig, ""))) e.transient++;
      else if (MONEY_RE.test(msg)) e.money++; else if (AUTH_RE.test(msg)) e.auth++;
      if (ERR_RE.test(msg)) { e.quota_like++; e.sample = msg.slice(0, 240); } else if (!e.sample) e.sample = msg.slice(0, 240);
    }
  }
  const disk = await diskStatus();
  let tools = null;
  try {
    const script = 'for t in node npm npx git; do p=$(PATH=/usr/bin:/bin command -v "$t" 2>/dev/null); ' +
      'if [ -n "$p" ]; then printf "%s\t%s\t%s\n" "$t" "$p" "$("$p" --version 2>/dev/null | head -1 | sed "s/^v//" | tr -s " ")"; ' +
      'else printf "%s\tMISSING\t\n" "$t"; fi; done; ' +
      'p=$(command -v bd 2>/dev/null); [ -n "$p" ] && printf "bd\t%s\t%s\n" "$p" "$(bd version 2>/dev/null | head -1)" || printf "bd\tMISSING\t\n"';
    const raw = await sh("bash", ["-c", script]);
    const detail = {}, missing = [];
    for (const line of raw.trim().split("\n")) {
      const [name, cmd, version] = line.split("\t");
      if (!name) continue;
      if (cmd === "MISSING" || !cmd) { missing.push(name); detail[name] = null; } else detail[name] = { path: cmd, version: version || null };
    }
    tools = { ok: missing.length === 0, missing, detail };
  } catch (e) { tools = { ok: null, missing: [], detail: {}, error: String(e).slice(0, 120) }; }
  let reaper = [];
  try { reaper = readFileSync(join(HOME, ".fleet/reaper.jsonl"), "utf8").trim().split("\n").slice(-200).map((l) => JSON.parse(l)).filter((r) => now - Date.parse(r.at) < 86400e3 && !r.dry); } catch {}
  // SDK lane host health (crash isolation is shared: one host failure stops every lane on the VM)
  let sdk = null;
  if (existsSync(join(HOME, ".fleet/lane-mode")) && readFileSync(join(HOME, ".fleet/lane-mode"), "utf8").trim() === "sdk") {
    const show = await sh("systemctl", ["show", "fleet-sdk-host", "-p", "NRestarts", "-p", "ActiveState", "-p", "MainPID"]);
    const kv = Object.fromEntries(show.trim().split("\n").map((l) => l.split("=")));
    let errs = 0; try { errs = readFileSync(join(HOME, ".fleet/sdk-host.log"), "utf8").split("\n").filter((l) => /uncaught|unhandled|failed:/.test(l) && now - Date.parse(l.slice(0, 24)) < 86400e3).length; } catch {}
    let rss = null; try { rss = Math.round(+readFileSync(`/proc/${kv.MainPID}/status`, "utf8").match(/VmRSS:\s+(\d+)/)[1] / 1024); } catch {}
    sdk = { restarts: +kv.NRestarts || 0, active: kv.ActiveState, errors_24h: errs, rss_mb: rss };
  }
  let autopilot = "on"; try { autopilot = readFileSync(join(HOME, ".fleet/autopilot"), "utf8").trim(); } catch {}
  // FLEET_WORK_SOURCE (Paul 2026-12-12): "github-issues" VMs take work from the repo's own task issues, not beads;
  // the watchdog's beads rules (under target, out of work, orphans) do not apply there. Read from local.conf only.
  let work_source = "beads";
  try { const m = readFileSync(join(HOME, ".fleet/local.conf"), "utf8").match(/^\s*(?:export\s+)?FLEET_WORK_SOURCE=["']?([a-z-]+)/m); if (m) work_source = m[1]; } catch {}
  return {
    vm, at: new Date().toISOString(), project, autopilot, work_source, beads_off: beadsOff, sdk, lanes, beads, errors, reaper, tools,
    pending: { count: pend.length, oldest_min: pend.length ? Math.round((now - Math.min(...pend.map((p) => Date.parse(p.at)))) / 60000) : 0, lanes: [...new Set(pend.map((p) => p.to))] },
    host: { load1: loadavg()[0], cpus: cpus().length, mem_used_pct: Math.round(100 * (1 - freemem() / totalmem())), ...disk, heavy_held: heavyHeld() },
    // TOOLING REVISION (fleet-crng). A VM can run a stale ~/fleet for a day and nothing reports it: on
    // 2026-10-11 every project VM had remote/lanes.sh 258 lines against main's 442, and the guard that
    // stops a lane wedging itself on `lanes.sh tail` was on NO VM - which is exactly how mwg-train's coord
    // came to be stuck 36 minutes. The stamp is written by `fleet tooling sync` and by provision.sh, so a
    // VM that has never been synced reads "unknown" rather than pretending to be current.
    tooling: (() => {
      try {
        const t = JSON.parse(readFileSync(join(HOME, ".fleet", "tooling.json"), "utf8"));
        const ageMin = Math.round((now - Date.parse(t.at)) / 60000);
        return { files: t.files ?? null, at: t.at ?? null, age_min: Number.isFinite(ageMin) ? ageMin : null, stale: t.stale ?? null };
      } catch { return { files: null, at: null, age_min: null, stale: null, never: true }; }
    })(),
  };
}

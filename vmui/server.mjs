#!/usr/bin/env node
// vmui/server.mjs — this VM's own fleet UI: lanes (live), beads, merge queue, checks, activity.
// Served on FLEET_VMUI_PORT (8000 on project VMs = https://<vm>.exe.xyz/; 8001 on the hub, whose 8000 is
// the fleet dashboard). The exe.dev proxy is private: only users with access to the VM get here.
// Reads local state files and the local inbox (localhost:7777); writes only through the inbox / lanes.sh.
import http from "node:http";
import net from "node:net";
import { execFile } from "node:child_process";
import { readFileSync, readdirSync, existsSync, statSync, openSync, readSync, closeSync, watch } from "node:fs";
import { join, dirname } from "node:path";
import { homedir, hostname, loadavg, cpus, totalmem, freemem } from "node:os";
import { fileURLToPath } from "node:url";

const HOME = homedir(), LD = join(HOME, ".fleet", "lanes"), HERE = dirname(fileURLToPath(import.meta.url));
const readEnv = (k) => { try { return readFileSync(join(HOME, ".fleet/env"), "utf8").match(new RegExp(`${k}=(\\S+)`))?.[1]; } catch { return null; } };
const VM = process.env.FLEET_VM || readEnv("FLEET_VM") || hostname();
const HUB = process.env.FLEET_HUB || readEnv("FLEET_HUB") || "fleet-manager";
const OPERATOR = process.env.FLEET_OPERATOR || readEnv("FLEET_OPERATOR") || "operator";
const PORT = Number(process.env.FLEET_VMUI_PORT || (VM === HUB ? 8001 : 8000));
const INBOX = `http://localhost:${process.env.FLEET_INBOX_PORT || 7777}`;
const LANE_RE = /^[a-z0-9][a-z0-9-]{0,40}$/;
const rd = (f, d = null) => { try { return readFileSync(f, "utf8"); } catch { return d; } };
const jr = (f, d = null) => { try { return JSON.parse(readFileSync(f, "utf8")); } catch { return d; } };
const send = (res, code, body, type = "application/json") => { res.writeHead(code, { "content-type": type, "cache-control": "no-store" }); res.end(type === "application/json" ? JSON.stringify(body) : body); };
const sh = (cmd, args, opts = {}) => new Promise((r) => execFile(cmd, args, { timeout: 60000, maxBuffer: 8 << 20, env: { ...process.env, PATH: `${HOME}/fleet/bin:${HOME}/.local/bin:${process.env.PATH}` }, ...opts }, (e, o, se) => r({ ok: !e, out: String(o || ""), err: String(se || e || "") })));
async function inbox(path, body) {
  try {
    const init = { signal: AbortSignal.timeout(body ? 70000 : 40000), headers: {} };
    if (body) { init.method = "POST"; init.body = JSON.stringify(body); init.headers["content-type"] = "application/json"; }
    return await (await fetch(INBOX + path, init)).json();
  } catch (e) { return { error: String(e) }; }
}
function tail(f, bytes = 60000) {
  try { const size = statSync(f).size, n = Math.min(size, bytes), b = Buffer.alloc(n), fd = openSync(f, "r"); readSync(fd, b, 0, n, size - n); closeSync(fd);
    const s = b.toString("utf8"); return n < size ? s.slice(s.indexOf("\n") + 1) : s; } catch { return ""; }
}
function sock(lane, cmd) {
  return new Promise((resolve) => {
    const c = net.createConnection(join(LD, `${lane}.sock`)); let b = ""; const done = (r) => { try { c.destroy(); } catch {} resolve(r); };
    const t = setTimeout(() => done({ ok: false, error: "timeout" }), 10000);
    c.on("connect", () => c.write(JSON.stringify(cmd) + "\n"));
    c.on("data", (d) => { b += d; if (b.includes("\n")) { clearTimeout(t); try { done(JSON.parse(b.split("\n")[0])); } catch { done({ ok: false }); } } });
    c.on("error", (e) => { clearTimeout(t); done({ ok: false, error: String(e) }); });
  });
}
// CPU + steal over the last ~10 s (sampled in the background so requests are instant)
let cpuNow = null; let prevStat = null;
function sampleCpu() {
  const f = (rd("/proc/stat", "").split("\n")[0] || "").split(/\s+/).slice(1, 9).map(Number);
  if (prevStat && f.length === 8) { const d = f.map((v, i) => v - prevStat[i]), t = d.reduce((a, b) => a + b, 0) || 1;
    cpuNow = { user: Math.round(100 * (d[0] + d[1]) / t), sys: Math.round(100 * (d[2] + d[5] + d[6]) / t), idle: Math.round(100 * (d[3] + d[4]) / t), steal: Math.round(100 * d[7] / t) }; }
  prevStat = f;
}
sampleCpu(); setInterval(sampleCpu, 10000).unref();

function turnsSummary(hours = 24) {
  const since = Date.now() - hours * 3600e3, per = {}, byModel = {};
  for (const f of existsSync(LD) ? readdirSync(LD).filter((x) => x.endsWith(".turns.jsonl")) : []) {
    const lane = f.slice(0, -12);
    for (const l of tail(join(LD, f), 400000).split("\n")) {
      if (!l) continue; let r; try { r = JSON.parse(l); } catch { continue; } if (Date.parse(r.at) < since) continue;
      const p = per[lane] ||= { runs: 0, llm: 0, tools: 0, out: 0, cpu: 0, ctx: 0 };
      p.runs++; p.llm += r.llm_calls || 0; p.tools += r.tool_calls || 0; p.out += r.out_tokens || 0; p.cpu += r.pi_cpu_s || 0; p.ctx = r.ctx_tokens || p.ctx;
      const m = byModel[r.model || "?"] ||= { llm: 0, out: 0 }; m.llm += r.llm_calls || 0; m.out += r.out_tokens || 0;
    }
  }
  return { per, byModel };
}

async function state() {
  const s = await inbox("/status");
  const lanes = (s.lanes || []).map((l) => {
    const st = jr(join(LD, `${l.lane}.state.json`), {});
    const conf = Object.fromEntries((rd(join(LD, `${l.lane}.conf`), "") || "").split("\n").filter((x) => x.includes("=")).map((x) => { const i = x.indexOf("="); return [x.slice(0, i), x.slice(i + 1).replace(/^['"]|['"]$/g, "")]; }));
    const last = tail(join(LD, `${l.lane}.events.log`), 6000).trim().split("\n").slice(-3);
    return { ...l, model_pick: (rd(join(LD, `${l.lane}.model`), "") || "").trim() || conf.MODEL || null, since: st.since || null, host: st.host || "rpc",
      held: (s.beads?.in_flight || []).filter((b) => b.assignee === `${VM}-${l.lane}`).map((b) => ({ id: b.id, title: b.title })), last, workdir: conf.WORKDIR };
  });
  const checks = (existsSync(join(HOME, ".fleet/checks")) ? readdirSync(join(HOME, ".fleet/checks")).filter((f) => f.endsWith(".json")) : [])
    .map((f) => jr(join(HOME, ".fleet/checks", f))).filter(Boolean).sort((a, b) => String(b.done || b.at).localeCompare(String(a.done || a.at))).slice(0, 15);
  const heavy = (await sh("fleet-heavy", ["--status"], { timeout: 8000 })).out.trim().split("\n").filter(Boolean);
  const cooldown = jr(join(HOME, ".fleet/model-cooldown.json"), {});
  const reaper = (rd(join(HOME, ".fleet/reaper.jsonl"), "") || "").trim().split("\n").slice(-8).map((l) => { try { return JSON.parse(l); } catch { return null; } }).filter(Boolean).reverse();
  return {
    vm: VM, hub: HUB, project: s.project || null, repo: (rd(join(HOME, ".fleet/repo"), "") || "").trim() || null, at: new Date().toISOString(),
    hold: s.hold || { mode: "off" }, autopilot: s.autopilot, mode: (rd(join(HOME, ".fleet/lane-mode"), "rpc") || "rpc").trim(), sdk: s.sdk || null,
    host: { ...(s.host || {}), load1: loadavg()[0], cpus: cpus().length, mem_used_pct: Math.round(100 * (1 - freemem() / totalmem())), cpu: cpuNow },
    lanes, beads: s.beads || null, merge: s.merge || null, pending: s.pending || null, errors: s.errors || {},
    checks, heavy, cooldown: Object.fromEntries(Object.entries(cooldown || {}).filter(([, u]) => Date.parse(u) > Date.now())),
    reaper, activity: turnsSummary(24),
  };
}

// ---- services this VM exposes (operator request: "quick access to all the services that are exposed
// by all of the fleet"). Registry: <repo>/services/<project>.json, plus the two defaults, plus whatever
// is actually listening on a public port (so an unregistered service is still visible, not invisible).
async function services() {
  const project = rd(join(HOME, ".fleet", "project"), "")?.trim() || "";
  let reg = [];
  for (const f of [join(HOME, "fleet", "services", `${project}.json`), join(HOME, "fleet", "services", `${VM}.json`)]) {
    const j = jr(f, null); if (Array.isArray(j)) { reg = reg.concat(j); break; }
  }
  const url = (port, path) => {
    const base = `https://${VM}.exe.xyz`;
    const rootish = port === 8000;   // 8000 is the VM's default: https://<vm>.exe.xyz/
    return `${base}${rootish ? "" : `:${port}`}${path || "/"}`;
  };
  const items = new Map();
  // The registry wins over the defaults: a project that owns :8000 ("relay UI") keeps its name.
  const add = (port, name, path, desc, force = false) => {
    if (!Number.isInteger(port) || port < 1 || port > 65535) return;
    const prev = items.get(port);
    if (prev && !force && prev.name && prev.name !== "unknown") return;
    items.set(port, { port, name, path: path || "/", desc: desc || "", url: url(port, path), listening: null });
  };
  for (const x of reg) add(Number(x.port), x.name, x.path, x.desc, true);
  add(PORT, PORT === 8000 ? "VM UI" : "VM UI (hub :8001)", "/", "lanes, beads, checks, activity for this VM");
  if (VM === HUB) add(8000, "fleet dashboard", "/", "every VM, lane, bead, merge queue and cost — the hub view");
  add(Number(process.env.FLEET_INBOX_PORT || 7777), "fleet inbox", "/health", "cross-VM mailbox (internal)");
  const ss = await sh("ss", ["-ltn"], { timeout: 8000 });
  const listening = new Set();
  for (const line of (ss.out || "").split("\n").slice(1)) {
    // only sockets the exe.dev proxy can reach: a 127.0.0.1-only listener (an internal tool) is not a service
    const local = line.trim().split(/\s+/)[3] || "";
    if (/^(127\.|\[::1\]:|::1:)/.test(local)) continue;
    const m = local.match(/:(\d+)$/); if (m) listening.add(Number(m[1]));
  }
  for (const p of listening) if (p >= 1024 && p < 40000) add(p, p === 8000 ? "VM UI" : "unknown", "/", "");
  for (const it of items.values()) it.listening = listening.has(it.port);
  const out = [...items.values()].filter((x) => x.listening || !/unknown/.test(x.name));
  out.sort((a, b) => a.port - b.port);
  return { vm: VM, project, at: new Date().toISOString(), services: out };
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, "http://x");
  const owner = /^(127\.|::1|::ffff:127\.)/.test(req.socket.remoteAddress || "");
  try {
    // every non-API path is a page of the app: /lanes/<lane>, /beads, /beads/<id>, /activity, /checks/<tree>
    if (req.method === "GET" && !url.pathname.startsWith("/api/") && !/\.[a-z0-9]+$/i.test(url.pathname) || url.pathname === "/index.html") return send(res, 200, readFileSync(join(HERE, "index.html"), "utf8"), "text/html; charset=utf-8");
    if (url.pathname === "/lifecycle.mjs") return send(res, 200, readFileSync(join(HERE, "lifecycle.mjs"), "utf8"), "application/javascript; charset=utf-8");
    if (url.pathname === "/api/state") return send(res, 200, await state());
    if (url.pathname === "/api/services") return send(res, 200, await services());
    if (url.pathname === "/api/beads") return send(res, 200, await inbox(`/beads${url.search}`));
    if (url.pathname === "/api/beads/show") return send(res, 200, await inbox(`/beads/show${url.search}`));
    if (url.pathname === "/api/check") {
      const t = String(url.searchParams.get("tree") || ""); if (!/^[0-9a-f]{40}(\.fast)?$/.test(t)) return send(res, 400, { error: "bad tree" });
      return send(res, 200, { log: tail(join(HOME, ".fleet/checks", `${t}.log`), 40000) });
    }
    // bounded git diff for a lane's worktree (used by the hub Run Inspector Drawer)
    if (url.pathname === "/api/lane/diff" && req.method === "GET") {
      const lane = String(url.searchParams.get("lane") || "");
      if (!LANE_RE.test(lane)) return send(res, 400, { error: "bad lane" });
      const conf = Object.fromEntries((rd(join(LD, `${lane}.conf`), "") || "").split("\n").filter((x) => x.includes("=")).map((x) => { const i = x.indexOf("="); return [x.slice(0, i), x.slice(i + 1).replace(/^['"]|['"]$/g, "")]; }));
      const wd = conf.WORKDIR || "";
      if (!wd || !existsSync(wd)) return send(res, 200, { vm: VM, lane, branch: "", stat: "", diff: "(no worktree found for this lane)" });
      const [br, st, df] = await Promise.all([
        sh("git", ["-C", wd, "rev-parse", "--abbrev-ref", "HEAD"], { timeout: 10000 }),
        sh("git", ["-C", wd, "status", "--short"], { timeout: 10000 }),
        sh("git", ["-C", wd, "diff", "--stat", "origin/main...HEAD"], { timeout: 15000 }),
      ]);
      let patch = await sh("git", ["-C", wd, "diff", "origin/main...HEAD"], { timeout: 15000 });
      if (!patch.ok || !patch.out.trim()) patch = await sh("git", ["-C", wd, "diff"], { timeout: 15000 });
      const raw = patch.out || "";
      const clipped = raw.length > 32768 ? raw.slice(0, 32768) + "\n\n… (diff truncated at 32 KB)" : raw;
      return send(res, 200, { vm: VM, lane, branch: (br.out || "").trim(), status: (st.out || "").trim(), stat: (df.out || "").trim(), diff: clipped || "(working tree clean / no diff against origin/main)" });
    }
    // live lane log: Server-Sent Events, initial tail then appended lines
    if (url.pathname === "/api/lane/stream") {
      const lane = String(url.searchParams.get("lane") || ""); if (!LANE_RE.test(lane)) return send(res, 400, { error: "bad lane" });
      const f = join(LD, `${lane}.events.log`);
      res.writeHead(200, { "content-type": "text/event-stream", "cache-control": "no-store", connection: "keep-alive", "x-accel-buffering": "no" });
      const emit = (txt) => { for (const line of txt.split("\n")) if (line) res.write(`data: ${JSON.stringify(line)}\n\n`); };
      emit(tail(f, 80000));
      let pos = existsSync(f) ? statSync(f).size : 0;
      const poll = () => {
        let size = 0; try { size = statSync(f).size; } catch { return; }
        if (size < pos) pos = 0;   // rotated
        if (size > pos) { const n = size - pos, b = Buffer.alloc(n), fd = openSync(f, "r"); readSync(fd, b, 0, n, pos); closeSync(fd); pos = size; emit(b.toString("utf8")); }
      };
      let w = null; try { w = watch(LD, (ev, name) => { if (name === `${lane}.events.log`) poll(); }); } catch {}
      const iv = setInterval(() => { poll(); res.write(": ping\n\n"); }, 15000);
      req.on("close", () => { clearInterval(iv); try { w?.close(); } catch {} });
      return;
    }
    if (req.method === "POST") {
      if (!owner) return send(res, 403, { error: "owner only" });
      let raw = ""; for await (const c of req) { raw += c; if (raw.length > 100000) return send(res, 413, { error: "too large" }); }
      let b; try { b = JSON.parse(raw || "{}"); } catch { return send(res, 400, { error: "invalid json" }); }
      const lane = String(b.lane || "");
      if (url.pathname === "/api/lane/msg") {
        if (!LANE_RE.test(lane) || !String(b.text || "").trim()) return send(res, 400, { error: "lane and text required" });
        const text = `[${OPERATOR} via ${VM} UI] ${String(b.text).trim()}`;
        // straight onto the lane's socket: steer = after the current tool calls; prompt = when it's free
        const r = await sock(lane, { type: b.steer ? "steer" : "prompt", message: text });
        return send(res, r.ok ? 200 : 502, r);
      }
      if (url.pathname === "/api/lane/abort") { if (!LANE_RE.test(lane)) return send(res, 400, { error: "bad lane" }); return send(res, 200, await sock(lane, { type: "abort" })); }
      if (url.pathname === "/api/lane/action") {
        const action = ["restart", "fresh", "stop", "start"].includes(b.action) ? b.action : null;
        if (!action || !LANE_RE.test(lane)) return send(res, 400, { error: "bad request" });
        const reason = String(b.reason || `${OPERATOR} pressed ${action} in the ${VM} UI`).slice(0, 300);
        const r = await sh("bash", [join(HOME, "fleet/remote/lanes.sh"), action, lane, ...(action === "restart" || action === "fresh" ? [reason] : [])], { timeout: 120000 });
        return send(res, r.ok ? 200 : 500, { ok: r.ok, out: (r.out + r.err).trim().slice(0, 500) });
      }
      if (url.pathname === "/api/beads/op") return send(res, 200, await inbox("/beads/op", { ...b, actor: OPERATOR }));
      if (url.pathname === "/api/park") return send(res, 200, await inbox("/park", { ...b, by: OPERATOR }));
      if (url.pathname === "/api/hold") return send(res, 200, await inbox("/hold", { mode: b.mode, hours: b.hours, reason: b.reason, by: `${OPERATOR} (${VM} UI)` }));
      return send(res, 404, { error: "not found" });
    }
    send(res, 404, { error: "not found" });
  } catch (e) { send(res, 500, { error: String(e) }); }
});
server.listen(PORT, () => console.log(`fleet vmui ${VM} on :${PORT}`));

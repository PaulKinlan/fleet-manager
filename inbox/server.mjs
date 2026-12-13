#!/usr/bin/env node
// fleet-inbox: the cross-VM mailbox for one fleet VM.
//
// Other VMs reach this through an exe.dev VM-to-VM (peer) integration, so no
// credential ever lives on a VM and the caller is attested by the platform in
// X-Exedev-Source-Vm. Messages are spooled to disk first (never lost if the
// target pi lane is down), then injected into the addressed local pi lane with
// the pi-intercom CLI. Undelivered messages are retried until the lane is up.
//
//   POST /msg     {to:"coord", from_lane?:"coord", text:"..."}  -> 202 {id, delivered}
//   GET  /health  -> {vm, lanes:[...], pending}
//   GET  /pending -> spooled-but-undelivered messages

import http from "node:http";
import net from "node:net";
import { execFile } from "node:child_process";
import { mkdirSync, writeFileSync, readdirSync, readFileSync, renameSync, appendFileSync, existsSync, statSync } from "node:fs";
import { join } from "node:path";
import { homedir, hostname } from "node:os";
import { randomUUID, createHash } from "node:crypto";
import { sanitizeText, fenceData } from "../remote/prompt-guard.mjs";
import { classify, clip, limitFor, DIFF_REJECT_TEXT } from "./policy.mjs";
import { fileDefect } from "./defect.mjs";
const recentMsgs = new Map();
import { usage, trace } from "./usage.mjs";
import { rollup, refresh as refreshRollup } from "./rollup.mjs";
process.on("unhandledRejection", (e) => { try { console.error("unhandledRejection", e); } catch {} });
process.on("uncaughtException", (e) => { try { console.error("uncaughtException", e); } catch {} });
import * as beads from "./beads.mjs";
import { work } from "./work.mjs";
import { status as vmStatus } from "./status.mjs";
import { startMaildirPoller } from "./maildir.mjs";

const HOME = homedir();
const VM = process.env.FLEET_VM || hostname().split(".")[0];
const HUB = process.env.FLEET_HUB || "fleet-manager";
const OPERATOR = (process.env.FLEET_OPERATOR || "operator").toLowerCase();
const isOpVm = (v) => ["operator", "owner", OPERATOR].includes((v || "").toLowerCase());
const PORT = Number(process.env.FLEET_INBOX_PORT || 7777);
const DEDUP_IMMEDIATE_SEC = Number(process.env.FLEET_DEDUP_IMMEDIATE_SEC || 15);
const SPOOL = join(HOME, ".fleet", "spool");
const PENDING = join(SPOOL, "pending");
const DELIVERED = join(SPOOL, "delivered");
const LOG = join(HOME, ".fleet", "inbox.log");
const INTERCOM = process.env.FLEET_INTERCOM_CLI ||
  join(HOME, ".pi/agent/npm/node_modules/pi-intercom/cli.mjs");
const LANE_RE = /^[a-z0-9][a-z0-9-]{0,62}$/;
const MAX_BODY = 256 * 1024;

for (const d of [PENDING, DELIVERED]) mkdirSync(d, { recursive: true });

const log = (m) => appendFileSync(LOG, `${new Date().toISOString()} ${m}\n`);

function intercom(args, timeout = 20000) {
  return new Promise((resolve) => {
    execFile(process.execPath, [INTERCOM, ...args, "--json"], { timeout }, (err, stdout) => {
      try { resolve(JSON.parse(stdout)); } catch { resolve({ ok: false, error: String(err || stdout) }); }
    });
  });
}

// pi session names are "<project>-<lane>" on project VMs, "<hub>-<lane>" on the hub.
const sessionName = (lane) => `${VM}-${lane}`;

// fleet-aese: STALENESS MADE VISIBLE. The header used to carry no sent time at all, so a lane could
// not tell that an instruction was two hours old and would confidently act on superseded state
// (measured 2026-10-11: four crossed instructions in one evening; the 125-160 min queue lag made
// every coordination message a historical document). The SENT timestamp is the stable witness - it
// never moves, and a lane can compare it against the bead's updated_at. The delay and queue notes
// are computed ONCE at delivery time and are therefore also stable once written; an age recomputed
// at READ time would be its own moving clock and is deliberately not printed.
function queuedBehind(msg, selfFile) {
  try {
    const files = readdirSync(PENDING);
    if (files.length > 100) return "more messages for this lane are queued (queue too large to count)";
    let n = 0, newest = null;
    for (const f of files) {
      if (selfFile && f === selfFile) continue;
      try {
        const m = JSON.parse(readFileSync(join(PENDING, f), "utf8"));
        if (m.to !== msg.to) continue;
        n++;
        if (!newest || (m.at || "") > newest) newest = m.at;
      } catch {}
    }
    return n > 0 ? `${n} more message(s) for this lane were queued behind this one when it was delivered (newest sent ${newest || "?"}) - newer state may exist` : null;
  } catch { return null; }
}
function format(msg, selfFile) {
  const from = `${msg.from_vm}/${msg.from_lane || "?"}`;
  const repeatTag = msg.repeat ? ` repeat #${msg.repeat}${msg.original_id ? ` (original ${msg.original_id.slice(0, 8)})` : ""}` : "";
  const repeatNotice = msg.repeat ? `[NOTE: This is repeat #${msg.repeat} of earlier message ${msg.original_id ? msg.original_id.slice(0, 8) : "?"}. Check if already acted on.]\n` : "";
  const sent = msg.at ? ` sent ${msg.at}` : "";
  const notes = [];
  const delayMin = msg.at ? Math.round((Date.now() - Date.parse(msg.at)) / 60000) : null;
  if (delayMin !== null && delayMin >= 1) notes.push(`delivered ${delayMin}m after send`);
  const qb = queuedBehind(msg, selfFile);
  if (qb) notes.push(qb);
  const note = notes.length ? ` (${notes.join("; ")})` : "";
  return [
    `[fleet-link ${msg.id.slice(0, 8)}${repeatTag}] from ${from} → ${VM}/${msg.to}${sent}${note}`,
    "",
    msg.text,
    repeatNotice,
    msg.from_vm === "digest"
      ? `(Digest from the fleet inbox: one combined reply at most, and only to answer a direct question.)`
      : isOpVm(msg.from_vm)
      ? `(From the operator via the dashboard/fleet tooling. Put progress on the bead/issue and send a one-line update with: fleet-send ${HUB} coord "<message>")`
      : ["gate", "watchdog", "reaper", "autopilot", "hold", "dashboard", "provision", "hub-tick", "cli", "shelley"].includes(msg.from_lane || "")
        ? `(Automated fleet message from ${msg.from_lane}: there is no lane to reply to. Act on it, record the result on the bead; if a human needs to know, fleet-send ${HUB} coord "<message>")`
        : `(Message from another lane. Reply only if it asks you a direct question, in one line: fleet-send ${msg.from_vm} ${msg.from_lane || "coord"} "<message>". Acknowledgements and status replies are not wanted.)`,
  ].filter(Boolean).join("\n");
}

function sockSend(path, cmd) {
  return new Promise((resolve) => {
    const c = net.createConnection(path); let b = ""; const done = (r) => { try { c.destroy(); } catch {} resolve(r); };
    const t = setTimeout(() => done({ ok: false, error: "socket timeout" }), 10000);
    c.on("connect", () => c.write(JSON.stringify(cmd) + "\n"));
    c.on("data", (d) => { b += d; if (b.includes("\n")) { clearTimeout(t); try { done(JSON.parse(b.split("\n")[0])); } catch { done({ ok: false, error: "bad reply" }); } } });
    c.on("error", (e) => { clearTimeout(t); done({ ok: false, error: String(e) }); });
  });
}

// One delivery per file at a time: the /msg handler and the 15 s sweep used to race on the same
// file, delivering it twice (fleet-6jo) and crashing the service on the second rename (fleet-lld).
const delivering = new Set();
async function deliver(file) {
  if (delivering.has(file)) return false;
  delivering.add(file);
  try { return await deliverOnce(file); } finally { delivering.delete(file); }
}
async function deliverOnce(file) {
  const path = join(PENDING, file);
  if (!existsSync(path)) return true;
  let msg;
  try { msg = JSON.parse(readFileSync(path, "utf8")); } catch {
    // An unreadable spool file (0 bytes from a crash mid-write) used to sit in pending/ for ever: it was retried
    // every 15 s and autopilot read "undelivered mail" and skipped every tick (project-vm 2026-12-12: one empty
    // file from 11:51 stopped autopilot for 8 hours). Give a writer 60 s, then move it aside.
    try { if (Date.now() - statSync(path).mtimeMs > 60e3) { mkdirSync(join(SPOOL, "corrupt"), { recursive: true }); renameSync(path, join(SPOOL, "corrupt", file)); log(`quarantined unreadable spool file ${file}`); return true; } } catch {}
    return false;
  }
  // lane retired/removed since the message was queued: drop it (it would otherwise retry forever)
  if (!existsSync(join(HOME, ".fleet", "lanes", `${msg.to}.conf`))) {
    mkdirSync(join(SPOOL, "dead"), { recursive: true }); try { renameSync(path, join(SPOOL, "dead", file)); } catch {}
    log(`dropped ${msg.id} -> ${msg.to}: no such lane any more`);
    // fleet-a3gy0: this used to return true, so the function LOGGED "dropped" and REPORTED delivered in the
    // same breath. The drop is correct - retrying a message to a retired lane forever is worse - but delivery
    // and permanent non-delivery must not share a return value, or every caller has to read the log to know
    // which happened. No consumer depends on the old value: sweep() (:222) and the digest (:213) discard it,
    // /msg validates the lane up front, and /dispatch pins to:"coord". The change only makes those receipts
    // truthful in the vanishing-lane race they cannot otherwise distinguish.
    return false;
  }
  // Headless lanes (lane-host.mjs) take messages on their control socket; fall back to pi-intercom.
  const sock = join(HOME, ".fleet", "lanes", `${msg.to}.sock`);
  // A CALLER MAY REQUEST "steer" EXPLICITLY (mode: "steer" on POST /msg). Needed by the WATCHDOG: its
  // corrections are useless as a follow-up when the thing being corrected is a turn that has not ended yet -
  // measured 2026-10-12, a coordinator ran a 30-minute turn and a queued prompt would have been read only at
  // the end, which is exactly the problem. Still gated to local callers by the same attestation as everything
  // else, and the watchdog is the only caller that sets it.
  const urgent = msg.mode === "steer" || ["hold", "dashboard"].includes(msg.from_lane || "") || isOpVm(msg.from_vm);
  const res = existsSync(sock) ? await sockSend(sock, { type: urgent ? "steer" : "prompt", message: format(msg, file) })
    : await intercom(["send", "--to", sessionName(msg.to), "--name", `link-${msg.from_vm}`, "--text", format(msg, file)]);
  if (res.ok) {
    try { renameSync(path, join(DELIVERED, file)); } catch (e) { log(`delivered ${msg.id} but could not move it: ${e.code || e}`); }
    log(`delivered ${msg.id} ${msg.from_vm}/${msg.from_lane} -> ${msg.to}`);
    return true;
  }
  msg.attempts = (msg.attempts || 0) + 1;
  msg.last_error = String(res.error || "unknown").slice(0, 300);
  // Break spool retry loops: after 3 failed attempts, move to dead to stop burning paid LLM turns
  if (msg.attempts >= 3) {
    mkdirSync(join(SPOOL, "dead"), { recursive: true });
    try { renameSync(path, join(SPOOL, "dead", file)); } catch {}
    log(`abandoned ${msg.id} -> ${msg.to} after ${msg.attempts} attempts (${msg.last_error})`);
    return false;
  }
  try { if (existsSync(path)) writeFileSync(path, JSON.stringify(msg)); } catch {}
  return false;
}

export function readHold() {
  try { const h = JSON.parse(readFileSync(join(HOME, ".fleet", "hold"), "utf8")); if (h.mode !== "off" && h.until && Date.parse(h.until) < Date.now()) return { mode: "off", expired: h }; return h; }
  catch { return { mode: "off" }; }
}
const mergeCache = { at: 0, data: null };
const statusCache = { at: 0, data: null, error: null, running: null };
function refreshStatus() {
  if (statusCache.running) return statusCache.running;
  statusCache.running = vmStatus({ vm: VM, intercomCli: INTERCOM })
    .then(async (d) => {
      d.hold = readHold();
      // merge queue = several bd queries + git cherry per branch: every 5 min is plenty (fleet-jqg)
      if (Date.now() - mergeCache.at > 5 * 60e3) { try { mergeCache.data = (await beads.mergeQueue((() => { try { return readFileSync(join(HOME, ".fleet", "default-branch"), "utf8").trim() || "main"; } catch { return "main"; } })()))[0] || null; mergeCache.at = Date.now(); } catch {} }
      d.merge = mergeCache.data;
      statusCache.data = d; statusCache.at = Date.now(); statusCache.error = null; })
    .catch((e) => { statusCache.error = String(e); })
    .finally(() => { statusCache.running = null; });
  return statusCache.running;
}
setTimeout(refreshStatus, 2000); setTimeout(() => refreshRollup().catch(() => {}), 20000); setInterval(() => refreshRollup().catch(() => {}), 10 * 60e3); setInterval(refreshStatus, 60000);

// ---- digests ----
const DIGEST = join(SPOOL, "digest"); mkdirSync(DIGEST, { recursive: true });
const DIGEST_MIN = Number(process.env.FLEET_DIGEST_MIN || (VM === HUB ? 10 : 30));
// Who may wake a lane, and how much of a message it reads: inbox/policy.mjs (2026-10-15).
const TAGGED_PER_HOUR = Number(process.env.FLEET_TAGGED_PER_HOUR || process.env.FLEET_DIGEST_URGENT_PER_HOUR || 6);
const LOCAL_DIGEST_TO = new Set(String(process.env.FLEET_DIGEST_LOCAL_TO ?? "coord").split(/[ ,]+/).filter(Boolean));
const LIVE_MAX = Number(process.env.FLEET_LIVE_MAX || 800);
const AUTOMATED_MAX = Number(process.env.FLEET_AUTOMATED_MAX || 1500);
const BODIES = join(SPOOL, "bodies"); mkdirSync(BODIES, { recursive: true });
const taggedLog = new Map();
// FLEET_MODE (local.conf, re-read at most once a minute): lean VMs refuse lane-to-lane messages (policy.mjs).
let leanCache = { at: 0, v: false };
const isLean = () => {
  if (Date.now() - leanCache.at < 60e3) return leanCache.v;
  let v = false; try { v = /^FLEET_MODE=['"]?lean\b/m.test(readFileSync(join(HOME, ".fleet/local.conf"), "utf8")); } catch {}
  leanCache = { at: Date.now(), v }; return v;
};
const policyCtx = () => ({ vm: VM, hub: HUB, localDigestTo: LOCAL_DIGEST_TO, taggedPerHour: TAGGED_PER_HOUR, taggedLog, lean: isLean() });
const saveBody = (id) => (text) => { const p = join(BODIES, `${id}.txt`); writeFileSync(p, text); return p; };
async function flushDigests() {
  let roster = null;
  for (const lane of readdirSync(DIGEST)) {
    const dir = join(DIGEST, lane); let files; try { files = readdirSync(dir).sort(); } catch { continue; }
    if (!files.length) continue;
    const oldest = Number(files[0].split("-")[0]) || Date.now();
    if (Date.now() - oldest < DIGEST_MIN * 60e3) continue;
    // lane busy? (lane-host state file; no intercom broker any more)
    let s = null; try { const st = JSON.parse(readFileSync(join(HOME, ".fleet", "lanes", `${lane}.state.json`), "utf8")); s = { status: st.busy ? "busy" : "idle" }; } catch {}
    if (s && s.status !== "idle" && Date.now() - oldest < 3 * DIGEST_MIN * 60e3) continue; // wait for a quiet moment, but not forever
    const msgs = files.map((f) => { try { return JSON.parse(readFileSync(join(dir, f), "utf8")); } catch { return null; } }).filter(Boolean);
    if (!msgs.length) {
      for (const f of files) { try { renameSync(join(dir, f), join(DELIVERED, f)); } catch {} }
      continue;
    }
    // fleet-efficiency: Suppress paid LLM turns if all collected messages are pure non-actionable receipts/FYIs/landings
    const isActionable = (m) => {
      const t = (m.text || "").trim();
      if (isOpVm(m.from_vm)) return true;
      if (/^\[(question|blocked|needs-[a-z0-9_-]+|urgent|operator)\]/i.test(t) || t.toLowerCase().startsWith(`[${OPERATOR}]`)) return true;
      if (/\?/.test(t)) return true;
      return false;
    };
    const hasActionable = msgs.some(isActionable);
    if (!hasActionable) {
      // Archive to DELIVERED without spending tokens or waking the lane
      for (const f of files) { try { renameSync(join(dir, f), join(DELIVERED, f)); } catch {} }
      log(`digest ${msgs.length} (all FYI/non-actionable) archived -> ${lane}`);
      continue;
    }
    const text = [`[digest] ${msgs.length} message(s) collected over the last ${Math.round((Date.now() - oldest) / 60000)} min. Read them all once.`,
      `Act only where a message needs action from YOU; ignore pure acknowledgements, praise and FYIs. Reply at most once in total (one combined fleet-send), and only if a message asks you a direct question.`, "",
      ...msgs.map((m, i) => {
        const repTag = m.repeat ? ` [repeat #${m.repeat}${m.original_id ? ` (original ${m.original_id.slice(0, 8)})` : ""}]` : "";
        const repNote = m.repeat ? `[NOTE: This is repeat #${m.repeat} of earlier message ${m.original_id ? m.original_id.slice(0, 8) : "?"}. Check if already acted on.]\n` : "";
        const body = clip(m.text, LIVE_MAX, saveBody(m.id));
        return `--- ${i + 1}/${msgs.length} from ${m.from_vm}/${m.from_lane || "?"} at ${m.at.slice(11, 16)}Z${repTag} ---\n${repNote}${body}`;
      })].join("\n");
    const msg = { id: randomUUID(), at: new Date().toISOString(), from_vm: "digest", from_lane: "digest", to: lane, text };
    const file = `${Date.now()}-${msg.id}.json`;
    writeFileSync(join(PENDING, file), JSON.stringify(msg));
    for (const f of files) { try { renameSync(join(dir, f), join(DELIVERED, f)); } catch {} }
    log(`digest ${msgs.length} -> ${lane}`);
    await deliver(file);
  }
}
setInterval(() => flushDigests().catch((e) => log(`digest error ${e}`)), 60000);

let sweeping = false;
async function sweep() {
  if (sweeping) return;
  sweeping = true;
  try { for (const f of readdirSync(PENDING).sort()) await deliver(f); }
  finally { sweeping = false; }
}
setInterval(sweep, 15000);
startMaildirPoller({ pendingDir: PENDING, deliver, log });

const json = (res, code, body) => {
  res.writeHead(code, { "content-type": "application/json" });
  res.end(JSON.stringify(body));
};

http.createServer(async (req, res) => {
  // Caller identity, strongest first:
  //  1. X-Exedev-Source-Vm: set by the exe.dev edge on peer-integration calls (unforgeable).
  //  2. X-ExeDev-Token-Ctx: the signed ctx of a VM token minted by the hub ({"fleet_vm":"<vm>"}).
  //  3. Local loopback connection on this VM (127.0.0.1, ::1).
  //  4. Otherwise: unattested remote caller (null; fail closed).
  // Note: unverified x-exedev-email header is dropped (fleet-k55s): a spoofable client header
  // cannot serve as an identity assertion across network interfaces.
  let source = req.headers["x-exedev-source-vm"] || null;
  if (!source && req.headers["x-exedev-token-ctx"]) {
    try { source = JSON.parse(req.headers["x-exedev-token-ctx"]).fleet_vm || null; } catch {}
  }
  if (!source && /^(127\.|::1|::ffff:127\.)/.test(req.socket.remoteAddress || "")) source = VM;
  const url = new URL(req.url, "http://x");

  if (req.method === "GET" && url.pathname === "/health") {
    const lanes = readdirSync(join(HOME, ".fleet", "lanes")).filter((f) => f.endsWith(".sock")).map((f) => `${VM}-${f.slice(0, -5)}`);
    const subagents = null;
    const digested = readdirSync(DIGEST).reduce((n, l) => { try { return n + readdirSync(join(DIGEST, l)).length; } catch { return n; } }, 0);
    return json(res, 200, { vm: VM, lanes, subagents, digested, pending: readdirSync(PENDING).length, caller: source });
  }
  // All-time usage, pre-aggregated (inbox/rollup.mjs) for the dashboard's Usage explorer.
  if (req.method === "GET" && url.pathname === "/usage/rollup") {
    const bucket = url.searchParams.get("bucket") === "day" ? "day" : "hour";
    try { return json(res, 200, await rollup({ since: Number(url.searchParams.get("since") || 0), bucket, vm: VM })); }
    catch (e) { return json(res, 500, { error: String(e) }); }
  }
  if (req.method === "GET" && (url.pathname === "/usage" || url.pathname === "/trace")) {
    const hours = Number(url.searchParams.get("hours") || (url.pathname === "/usage" ? 24 : 1));
    const since = Date.now() - Math.max(0.05, Math.min(hours, 24 * 62)) * 3600e3;
    try {
      return json(res, 200, url.pathname === "/usage" ? usage({ since, vm: VM })
        : trace({ since, vm: VM, lane: url.searchParams.get("lane") || undefined, n: Math.min(Number(url.searchParams.get("n") || 40), 500) }));
    } catch (e) { return json(res, 500, { error: String(e) }); }
  }
  // Which shared env vars (CLI tokens etc.) this VM has, by NAME ONLY — never a value. The hub's
  // Secrets page uses this to show whether a token actually landed on each VM (2026-10-09).
  if (req.method === "GET" && url.pathname === "/env") {
    const rec = join(HOME, ".fleet", "env-vars.json");
    let names = [];
    try { names = Object.keys(JSON.parse(readFileSync(rec, "utf8")) || {}); } catch {}
    // A credential-looking name is NOT exported (fleet-eyb3): ~/.fleet/env carries a `# secret: NAME` marker and
    // the value lives in ~/.fleet/secrets.env. Both together are "applied"; checking only for `export NAME=` in env
    // reported every secret as pending forever (dashboard: "0/20 applied · restarts needed", 2026-10-19).
    // Names only; no value leaves this function.
    const read = (f) => { try { return readFileSync(join(HOME, ".fleet", f), "utf8"); } catch { return ""; } };
    const env = read("env"), sec = read("secrets.env");
    const has = (txt, re) => new RegExp(re, "m").test(txt);
    const secret = names.filter((n) => has(env, `^# secret: ${n}\\b`));
    const applied = names.filter((n) => secret.includes(n) ? has(sec, `^(export )?${n}=`) : has(env, `^export ${n}=`));
    return json(res, 200, { vm: VM, names, applied, secret, pending: names.filter((n) => !applied.includes(n)) });
  }
  if (req.method === "GET" && url.pathname === "/beads") {
    return json(res, 200, { vm: VM, dbs: await beads.list({ all: url.searchParams.get("all") === "1", fresh: url.searchParams.get("fresh") === "1" }) });
  }
  if (req.method === "GET" && url.pathname === "/beads/events") {
    const since = Number(url.searchParams.get("since") || req.headers["last-event-id"] || 0);
    res.writeHead(200, {
      "Content-Type": "text/event-stream",
      "Cache-Control": "no-cache",
      "Connection": "keep-alive",
      "Access-Control-Allow-Origin": "*",
    });
    res.write("\n");
    const history = beads.getEventsSince(since);
    for (const ev of history) {
      res.write(`id: ${ev.seq}\nevent: bead\ndata: ${JSON.stringify(ev)}\n\n`);
    }
    const unsub = beads.subscribe((ev) => {
      try {
        res.write(`id: ${ev.seq}\nevent: bead\ndata: ${JSON.stringify(ev)}\n\n`);
      } catch {}
    });
    const keepalive = setInterval(() => {
      try {
        res.write(": keepalive\n\n");
      } catch {}
    }, 25000);
    req.on("close", () => {
      clearInterval(keepalive);
      unsub();
    });
    return;
  }
  if (req.method === "GET" && url.pathname === "/beads/show") {
    return json(res, 200, await beads.show(url.searchParams.get("db"), url.searchParams.get("id")));
  }
  if (req.method === "POST" && url.pathname === "/beads/op") {
    // Only the hub (dashboard) or the local owner may edit through this endpoint.
    if (source !== HUB && source !== "owner" && source !== VM) return json(res, 403, { error: "beads edits only via the hub" });
    let raw = ""; for await (const c of req) { raw += c; if (raw.length > MAX_BODY) return json(res, 413, { error: "too large" }); }
    let o; try { o = JSON.parse(raw); } catch { return json(res, 400, { error: "invalid json" }); }
    const r = await beads.op(o, o.actor && /^[a-z0-9 ()._-]{1,40}$/i.test(o.actor) ? o.actor : OPERATOR);
    // Assigning to one of this VM's lanes (`<vm>-<lane>`) wakes that lane up with the work.
    const lane = typeof o.assignee === "string" && o.assignee.startsWith(`${VM}-`) ? o.assignee.slice(VM.length + 1) : null;
    if (r.ok && lane && existsSync(join(HOME, ".fleet", "lanes", `${lane}.conf`)) && (o.op === "create" || o.op === "update")) {
      const msg = { id: randomUUID(), at: new Date().toISOString(), from_vm: "operator", from_lane: "dashboard", to: lane,
        text: `The operator assigned you bead ${r.id} in the ${r.db} beads DB (via the fleet dashboard). Run \`bd dolt pull && bd show ${r.id}\` in the project, claim it, and start; if you are the coord, delegate it. Report progress as bead comments and to the hub as usual.` };
      const file = `${Date.now()}-${msg.id}.json`;
      writeFileSync(join(PENDING, file), JSON.stringify(msg)); r.notified = await deliver(file);
    }
    return json(res, r.ok ? 200 : 400, r);
  }
  if (req.method === "GET" && url.pathname === "/status") {
    // Served from a cache refreshed in the background: on a CPU-starved VM a fresh status (bd, ps,
    // session scans) can take minutes, and a slow answer must not look like a dead inbox.
    if (!statusCache.data) await refreshStatus();
    return json(res, statusCache.data ? 200 : 500, statusCache.data ? { ...statusCache.data, cache_age_s: Math.round((Date.now() - statusCache.at) / 1000) } : { error: statusCache.error || "no status yet" });
  }
  if (req.method === "POST" && url.pathname === "/lanes") {
    // Watchdog remediation (hub only): start/restart a lane deterministically.
    if (source !== HUB && source !== "owner" && source !== VM) return json(res, 403, { error: "hub only" });
    let o; try { let raw = ""; for await (const c of req) raw += c; o = JSON.parse(raw); } catch { return json(res, 400, { error: "invalid json" }); }
    const action = ["start", "restart", "fresh", "retire"].includes(o.action) ? o.action : null, lane = String(o.lane || "");
    if (!action || (lane && !LANE_RE.test(lane))) return json(res, 400, { error: "bad request" });
    const args = [join(HOME, "fleet/remote/lanes.sh"), action, ...(lane ? [lane] : []), ...(!["start", "retire"].includes(action) ? [String(o.reason || "watchdog restart").slice(0, 300)] : [])];
    const out = await new Promise((r) => execFile("bash", args, { timeout: 60000, env: { ...process.env, HOME } }, (e, so, se) => r({ ok: !e, out: String(so) + String(se) })));
    log(`lanes ${action} ${lane || "(defaults)"} by ${source}: ${out.out.trim().slice(0, 200)}`);
    return json(res, out.ok ? 200 : 500, out);
  }
  if (req.method === "GET" && url.pathname === "/work") {
    return json(res, 200, { vm: VM, ...(await work(url.searchParams.get("fresh") === "1")) });
  }
  if (req.method === "GET" && url.pathname === "/mergequeue") {
    let dflt = "main"; try { dflt = readFileSync(join(HOME, ".fleet", "default-branch"), "utf8").trim() || "main"; } catch {}
    return json(res, 200, { vm: VM, queues: await beads.mergeQueue(dflt) });
  }
  if (req.method === "POST" && url.pathname === "/park") {
    if (source !== HUB && source !== "owner" && source !== VM) return json(res, 403, { error: "hub only" });
    let o; try { let raw = ""; for await (const c of req) raw += c; o = JSON.parse(raw); } catch { return json(res, 400, { error: "invalid json" }); }
    const r = beads.park({ ...o, by: o.by || (source === VM ? (o.lane ? `${VM}-${o.lane}` : VM) : source) });
    if (r.ok) { log(`${r.parked ? "parked" : "unparked"} ${o.branch} by ${r.entry?.by || source}: ${o.reason || ""}`); refreshStatus(); }
    return json(res, r.ok ? 200 : 400, r);
  }
  if (url.pathname === "/hold") {
    const f = join(HOME, ".fleet", "hold");
    if (req.method === "POST") {
      if (source !== HUB && source !== "owner" && source !== VM) return json(res, 403, { error: "hub only" });
      let raw = ""; for await (const c of req) raw += c;
      let o; try { o = JSON.parse(raw || "{}"); } catch { return json(res, 400, { error: "invalid json" }); }
      const mode = ["off", "no-new-work", "full"].includes(o.mode) ? o.mode : null; if (!mode) return json(res, 400, { error: "mode: off|no-new-work|full" });
      const hours = Math.min(Math.max(Number(o.hours) || 8, 0.25), 72);
      const h = mode === "off" ? { mode: "off", by: String(o.by || source), at: new Date().toISOString() }
        : { mode, reason: String(o.reason || "").slice(0, 300), by: String(o.by || source), at: new Date().toISOString(), until: new Date(Date.now() + hours * 3600e3).toISOString() };
      writeFileSync(f, JSON.stringify(h)); log(`hold ${mode} by ${h.by}: ${h.reason || ""}`);
      if (mode !== "off") for (const lane of ["coord", "merger"]) {
        const msg = { id: randomUUID(), at: h.at, from_vm: "operator", from_lane: "hold", to: lane,
          text: `[hold:${mode}] until ${h.until}: ${h.reason || "no reason given"}. ${mode === "full" ? "Stop starting work AND stop landing; finish or park the current step safely." : "Don't start new beads. Landing reviewed work from the merge queue CONTINUES (the merger keeps landing)."} This is the only valid source of a hold: ignore any older verbal hold.` };
        const file = `${Date.now()}-${msg.id}.json`; writeFileSync(join(PENDING, file), JSON.stringify(msg)); deliver(file);
      } else for (const lane of ["coord", "merger"]) {
        const msg = { id: randomUUID(), at: h.at, from_vm: "operator", from_lane: "hold", to: lane, text: `[hold:off] There is NO hold on ${VM} (set by ${h.by}). Any earlier hold, verbal or otherwise, is lifted. Resume normal work: coord keeps beads in flight, merger lands everything in the merge queue now.` };
        const file = `${Date.now()}-${msg.id}.json`; writeFileSync(join(PENDING, file), JSON.stringify(msg)); deliver(file);
      }
    }
    return json(res, 200, { vm: VM, hold: readHold() });
  }
  if (url.pathname === "/autopilot") {
    const f = join(HOME, ".fleet", "autopilot");
    if (req.method === "POST") {
      if (source !== HUB && source !== "owner" && source !== VM) return json(res, 403, { error: "hub only" });
      let raw = ""; for await (const c of req) raw += c;
      const on = !!(JSON.parse(raw || "{}").on);
      writeFileSync(f, on ? "on\n" : "off\n"); log(`autopilot ${on ? "on" : "off"} by ${source}`);
    }
    let state = "on"; try { state = readFileSync(f, "utf8").trim() || "on"; } catch {}
    let today = 0; try { today = Number(readFileSync(join(HOME, ".fleet", `autopilot-${new Date().toISOString().slice(0, 10)}`), "utf8")) || 0; } catch {}
    return json(res, 200, { vm: VM, autopilot: state, picks_today: today, max_per_day: Number(process.env.FLEET_AUTOPILOT_MAX_PER_DAY || 8) });
  }
  if (req.method === "POST" && url.pathname === "/beads/dispatch") {
    // Operator pressed Start / Restart on a bead in the dashboard: wake the coordinator here with it.
    if (source !== HUB && source !== "owner" && source !== VM) return json(res, 403, { error: "hub only" });
    let o; try { let raw = ""; for await (const c of req) raw += c; o = JSON.parse(raw); } catch { return json(res, 400, { error: "invalid json" }); }
    const sh = await beads.show(o.db, o.id);
    if (!sh.issue) return json(res, 404, { error: sh.error || "bead not found" });
    const i = sh.issue, mode = o.mode === "restart" ? "restart" : "start";
    const note = String(o.note || "").slice(0, 2000);
    await beads.op({ db: o.db, op: "comment", id: o.id, text: `[dashboard] ${OPERATOR} ${mode === "restart" ? "RESTARTED" : "STARTED"} this on the fleet (${VM}).${note ? " Note: " + note : ""}` }, OPERATOR);
    const isHub = VM === HUB;
    const cleanTitle = fenceData(i.title, 120);
    const cleanNote = note ? fenceData(note, 500) : "";
    const lines = [
      `[dispatch:${mode}] ${OPERATOR} pressed ${mode === "restart" ? "RESTART" : "START"} in the fleet dashboard for bead ${sanitizeText(i.id, 40)} (${sanitizeText(o.db, 40)} DB): title ${cleanTitle} (status ${i.status}, P${i.priority}, assignee ${sanitizeText(i.assignee || "none", 40)}, updated ${i.updated_at}).`,
      cleanNote ? `Operator note: ${cleanNote}` : "",
      "This is an explicit assignment from the operator: it overrides the ownership rule even if another fleet/actor touched this bead. Comment a takeover note on the bead before you act.",
      mode === "restart"
        ? "It is in progress but probably stuck or lost. Find out who/what holds it (assignee, `bd show`, comments, fleet/* or other branches, running lanes/sub-agents via `lanes.sh list` + intercom). If the holder is dead or silent, reclaim it (`bd update " + i.id + " --assignee " + (isHub ? HUB : VM) + "-coord -s in_progress`), salvage any pushed branch, and re-dispatch it to a lane now. If it is genuinely progressing, leave it and say so on the bead."
        : "Start it now: `bd dolt pull`, claim it for a lane (assignee = that lane), and dispatch (sub-agent or `lanes.sh spawn`). Keep the bead updated; the operator watches it on the dashboard.",
      isHub ? `This bead lives in a hub-side DB (${o.db}). If it belongs to a project with a fleet VM, forward it with \`fleet send <project> ...\` including this text; if no VM exists, notify the operator (relay) and ask whether to create one; journal/fleet-wide items you route or do yourself.` : "",
      `Report back with a comment on ${i.id} and a one-line fleet-send to ${HUB} coord.`,
    ].filter(Boolean).join("\n");
    const msg = { id: randomUUID(), at: new Date().toISOString(), from_vm: "operator", from_lane: "dashboard", to: "coord", text: lines };
    const file = `${Date.now()}-${msg.id}.json`;
    writeFileSync(join(PENDING, file), JSON.stringify(msg));
    const delivered = await deliver(file);
    log(`dispatch ${mode} ${o.db}/${o.id} delivered=${delivered}`);
    return json(res, 200, { ok: true, id: o.id, mode, delivered });
  }
  if (req.method === "GET" && url.pathname === "/pending") {
    return json(res, 200, readdirSync(PENDING).map((f) => JSON.parse(readFileSync(join(PENDING, f), "utf8"))));
  }
  // fleet-defect: a one-line fleet-tooling defect from any lane, filed (deduplicated) as a bead in the
  // fleet DB on the hub. No lane is woken. inbox/defect.mjs.
  if (req.method === "POST" && url.pathname === "/defect") {
    if (!source) return json(res, 401, { error: "unauthenticated: attestation headers required" });
    if (VM !== HUB) return json(res, 404, { error: `fleet defects are filed on the hub (${HUB})` });
    let o; try { let raw = ""; for await (const c of req) { raw += c; if (raw.length > 16384) return json(res, 413, { error: "too large" }); } o = JSON.parse(raw); } catch { return json(res, 400, { error: "invalid json" }); }
    const lane = LANE_RE.test(String(o.from_lane || "")) ? o.from_lane : "cli";
    const reporter = `${source}-${lane}`;
    const r = await fileDefect({ title: o.title, where: o.where, detail: o.detail, reporter }, {
      op: beads.op, show: beads.show, db: process.env.FLEET_DEFECT_DB || "fleet",
      indexPath: join(HOME, ".fleet", "defects.json"), perReporterPerDay: Number(process.env.FLEET_DEFECT_PER_DAY || 10),
    });
    log(`defect ${r.ok ? (r.duplicate ? "+1" : "filed") : "refused"} ${r.id || ""} by ${reporter}: ${String(o.title || "").slice(0, 100)}${r.ok ? "" : ` (${r.error})`}`);
    return json(res, r.ok ? 200 : r.status || 500, r);
  }
  if (req.method === "POST" && url.pathname === "/msg") {
    if (!source) return json(res, 401, { error: "unauthenticated: attestation headers required" });
    let raw = "";
    for await (const c of req) { raw += c; if (raw.length > MAX_BODY) return json(res, 413, { error: "too large" }); }
    let body;
    try { body = JSON.parse(raw); } catch { return json(res, 400, { error: "invalid json" }); }
    const to = String(body.to || "coord");
    if (!LANE_RE.test(to)) return json(res, 400, { error: "bad lane" });
    // Only lanes configured on this VM (see ~/.fleet/lanes/<lane>.conf) can receive mail.
    if (!existsSync(join(HOME, ".fleet", "lanes", `${to}.conf`))) {
      const known = readdirSync(join(HOME, ".fleet", "lanes")).filter((f) => f.endsWith(".conf")).map((f) => f.slice(0, -5));
      return json(res, 404, { error: `unknown lane '${to}' on ${VM}`, lanes: known });
    }
    if (typeof body.text !== "string" || !body.text.trim()) return json(res, 400, { error: "text required" });
    // Track recent messages for deduplication and repeat detection (fleet-u566).
    // An immediate retry of the same transmission (same client_id) is dropped from delivery.
    // A separate send with matching content is delivered with an explicit repeat marker and original ID reference.
    const cid = body.client_id ? String(body.client_id).slice(0, 128) : null;
    const contentKey = createHash("sha1").update(`${source}|${body.from_lane || ""}|${to}|${body.text}`).digest("hex");
    const cidKey = cid ? `cid:${source}:${to}:${cid}` : null;
    for (const [k, v] of recentMsgs) if (Date.now() - v.at > 30 * 60e3) recentMsgs.delete(k);

    // Same client_id: exact same transmission (e.g. transport timeout fallback).
    if (cidKey && recentMsgs.has(cidKey)) {
      const prev = recentMsgs.get(cidKey);
      prev.retry_count = (prev.retry_count || 1) + 1;
      log(`transport retry dedup (same client_id ${cid}): ${source}/${body.from_lane || "?"} -> ${to}`);
      return json(res, 202, {
        id: prev.id,
        delivered: prev.delivered ?? false,
        digested: prev.digested ?? false,
        duplicate: true,
        repeat_count: prev.count,
        retry_count: prev.retry_count,
        original_id: prev.first_id || prev.id,
        vm: VM,
        to,
      });
    }

    // Separate transmission with matching content: genuine repeat.
    const prev = recentMsgs.get(contentKey);
    let msgRepeat = null, origId = null;
    const sendCount = prev ? (prev.send_count || prev.count || 1) + 1 : 1;
    if (prev) {
      msgRepeat = sendCount;
      origId = prev.first_id || prev.id;
      log(`repeat #${msgRepeat} accepted ${source}/${body.from_lane || "?"} -> ${to} (original ${origId})`);
    }

    const msgId = randomUUID();
    const verdict = classify({ from_vm: String(source), from_lane: body.from_lane, text: body.text, to }, policyCtx());
    if (verdict.action === "reject") {
      log(`rejected ${source}/${body.from_lane || "?"} -> ${to} (${body.text.length}b): ${verdict.reason}`);
      const why = verdict.reason.startsWith("lean") ? "rejected: on this VM lanes coordinate on GitHub (issue and PR comments), not by message. Only coord can be reached, and only to escalate with a leading [blocked], [needs-operator] or [question] tag." : DIFF_REJECT_TEXT;
      return json(res, 422, { error: why, reason: verdict.reason });
    }
    const isDigested = verdict.action === "digest";
    const rec = {
      id: msgId,
      first_id: origId || msgId,
      at: Date.now(),
      count: sendCount,
      send_count: sendCount,
      retry_count: 1,
      delivered: false,
      digested: isDigested,
    };
    recentMsgs.set(contentKey, rec);
    if (cidKey) recentMsgs.set(cidKey, rec);

    const msg = {
      id: msgId, at: new Date().toISOString(), from_vm: String(source),
      from_lane: body.from_lane ? String(body.from_lane).slice(0, 63) : undefined, to, text: body.text,
      client_id: cid || undefined, repeat: msgRepeat || undefined, original_id: origId || undefined,
      wake: verdict.reason,
    };
    // Digested messages are clipped when the digest is built; live ones here.
    if (!isDigested) msg.text = clip(msg.text, limitFor(msg, { laneMax: LIVE_MAX, automatedMax: AUTOMATED_MAX }), saveBody(msgId));
    const file = `${Date.now()}-${msg.id}.json`;
    // Lane-to-lane chatter across VMs is batched into digests: every message wakes a pi lane for a
    // full LLM turn (and usually a reply), and on 2026-10-05 the hub was sending ~30 rule
    // "refinements" per VM per hour, with every coord/merger answering each one: that echo was most
    // Automated senders, the operator, dispatches and holds stay immediate. A VM's own lanes writing to
    // coord are digested unless they carry a leading wake tag ([blocked] [needs-operator] [landed] [done]
    // [question] [urgent] [operator]), up to TAGGED_PER_HOUR times per sender. See inbox/policy.mjs.
    if (isDigested) {
      const dir = join(DIGEST, to); mkdirSync(dir, { recursive: true });
      writeFileSync(join(dir, file), JSON.stringify(msg));
      log(`digested ${msg.id} ${msg.from_vm}/${msg.from_lane} -> ${to} (${body.text.length}b)${msgRepeat ? ` [repeat #${msgRepeat}]` : ""}`);
      return json(res, 202, { id: msg.id, delivered: false, digested: true, duplicate: !!msgRepeat, repeat_count: msgRepeat || 1, original_id: origId || msg.id, vm: VM, to, next_digest_within_min: DIGEST_MIN });
    }
    writeFileSync(join(PENDING, file), JSON.stringify(msg));
    log(`received ${msg.id} ${msg.from_vm}/${msg.from_lane} -> ${to} (${body.text.length}b)${msgRepeat ? ` [repeat #${msgRepeat}]` : ""}`);
    const delivered = await deliver(file);
    rec.delivered = delivered;
    return json(res, 202, { id: msg.id, delivered, duplicate: !!msgRepeat, repeat_count: msgRepeat || 1, original_id: origId || msg.id, vm: VM, to });
  }
  json(res, 404, { error: "not found" });
}).listen(PORT, "0.0.0.0", () => log(`fleet-inbox ${VM} listening on ${PORT}`));
